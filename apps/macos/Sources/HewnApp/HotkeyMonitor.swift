import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Global Option (⌥) monitor using a listen-only CGEventTap with deferred gesture resolution.
/// - Hold/double-tap deadlines run on this monitor's `.userInteractive` run loop so single short
///   taps and Option shortcuts never emit capture starts or block on the main thread.
/// - Genuine physical input events use `CGEvent.timestamp` (nanoseconds since startup) aligned
///   with `DictationClock.nowMs()` (with defensive fallback for invalid timestamps), while
///   `recognizedAtMs` records callback execution time.
/// - Wire `onGestureTransition` (recommended) to receive one accepted start, finish, cancel, or
///   clearPending transition per gesture change, with stable `gestureId` and monotonic timestamps.
///   When `onGestureTransition` is set, legacy raw Option callbacks (`onOptionDown`, `onOptionUp`,
///   `onOptionComboCancel`, `onOtherInput`) are suppressed to avoid duplicate handling.
///   `onEscapeCancel` and `onMonitorInterrupted` continue to fire so callers can cancel unrelated
///   click-started recordings or busy pipelines when the shortcut gesture is idle.
final class HotkeyMonitor: @unchecked Sendable {
    /// Kept alive by the tap thread for the full lifetime of `CFRunLoopRun()`, so a timed-out
    /// `stop()` followed by `deinit` cannot cause a use-after-free in the CGEventTap callback.
    private final class EventTapBox: @unchecked Sendable {
        weak var monitor: HotkeyMonitor?
        let generation: UInt64

        init(monitor: HotkeyMonitor, generation: UInt64) {
            self.monitor = monitor
            self.generation = generation
        }
    }

    private static let stopWaitTimeout: DispatchTimeInterval = .milliseconds(250)

    var onGestureTransition: (@Sendable (DictationGestureTransition) -> Void)?
    var onTraceEvent: (@Sendable (GestureTraceEvent) -> Void)?
    var canAcceptNewGesture: (@Sendable () -> Bool)?

    // Legacy raw callbacks (suppressed when `onGestureTransition` is set, except Escape and
    // monitor interruption notifications which still run after any gesture transition).
    var onOptionDown: (@Sendable () -> Void)?
    var onOptionUp: (@Sendable () -> Void)?
    var onOptionComboCancel: (@Sendable () -> Void)?
    var onEscapeCancel: (@Sendable () -> Void)?
    var onOtherInput: (@Sendable () -> Void)?
    var onMonitorInterrupted: (@Sendable () -> Void)?
    var isSessionActive: (@Sendable () -> Bool)?

    private let coordinator: HotkeyGestureCoordinator
    private let clockMs: @Sendable () -> Int
    private let stateLock = NSLock()
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var deadlineTimer: CFRunLoopTimer?
    private var thread: Thread?
    private var runLoop: CFRunLoop?
    private var threadExited: DispatchSemaphore?
    private var generation: UInt64 = 0
    private var isRunning = false

    init(
        config: DictationGestureConfig = .default,
        clockMs: @escaping @Sendable () -> Int = { DictationClock.nowMs() }
    ) {
        self.clockMs = clockMs
        self.coordinator = HotkeyGestureCoordinator(config: config, clockMs: clockMs)
    }

    var currentGesturePhase: DictationGesture.Phase {
        coordinator.currentPhase
    }

    var activeGestureId: UInt64? {
        coordinator.activeGestureId
    }

    func start() -> Bool {
        stateLock.lock()
        if isRunning {
            stateLock.unlock()
            return true
        }
        generation += 1
        let myGeneration = generation
        stateLock.unlock()

        guard CGPreflightListenEventAccess() else {
            return false
        }

        let mask: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.otherMouseDown.rawValue) |
            (1 << CGEventType.tapDisabledByTimeout.rawValue) |
            (1 << CGEventType.tapDisabledByUserInput.rawValue)

        let tapBox = EventTapBox(monitor: self, generation: myGeneration)
        let refcon = Unmanaged.passUnretained(tapBox).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo -> Unmanaged<CGEvent>? in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let box = Unmanaged<EventTapBox>.fromOpaque(userInfo).takeUnretainedValue()
                box.monitor?.handle(type: type, event: event, expectedGeneration: box.generation)
                return Unmanaged.passUnretained(event)
            },
            userInfo: refcon
        ) else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        let exited = DispatchSemaphore(value: 0)
        stateLock.lock()
        guard !isRunning, generation == myGeneration else {
            stateLock.unlock()
            CFMachPortInvalidate(tap)
            return false
        }
        eventTap = tap
        runLoopSource = source
        threadExited = exited
        isRunning = true
        coordinator.setMonitorGeneration(myGeneration)
        stateLock.unlock()

        let t = Thread { [tapBox] in
            defer { exited.signal() }
            let rl = CFRunLoopGetCurrent()
            let setup: (CFRunLoopSource, CFMachPort)? = {
                guard let monitor = tapBox.monitor else { return nil }
                monitor.stateLock.lock()
                defer { monitor.stateLock.unlock() }
                guard monitor.isRunning, monitor.generation == myGeneration,
                      let src = monitor.runLoopSource, let activeTap = monitor.eventTap else {
                    return nil
                }
                monitor.runLoop = rl
                return (src, activeTap)
            }()
            guard let (src, activeTap) = setup else { return }

            CFRunLoopAddSource(rl, src, .commonModes)
            CGEvent.tapEnable(tap: activeTap, enable: true)
            CFRunLoopRun()

            if let monitor = tapBox.monitor {
                monitor.stateLock.lock()
                if monitor.generation == myGeneration {
                    if let timer = monitor.deadlineTimer {
                        CFRunLoopTimerInvalidate(timer)
                        monitor.deadlineTimer = nil
                    }
                    monitor.runLoop = nil
                }
                monitor.stateLock.unlock()
            }
        }
        t.name = "dev.nullkind.hewn.hotkey"
        t.qualityOfService = .userInteractive
        stateLock.lock()
        if generation == myGeneration && isRunning {
            thread = t
            stateLock.unlock()
            t.start()
        } else {
            stateLock.unlock()
            exited.signal()
            CFMachPortInvalidate(tap)
            return false
        }
        return true
    }

    func stop() {
        let stopAtMs = clockMs()
        stateLock.lock()
        let tap = eventTap
        let src = runLoopSource
        let rl = runLoop
        let timer = deadlineTimer
        let activeThread = thread
        let exited = threadExited
        generation += 1
        let nextGeneration = generation
        eventTap = nil
        runLoopSource = nil
        deadlineTimer = nil
        runLoop = nil
        thread = nil
        threadExited = nil
        isRunning = false
        coordinator.setMonitorGeneration(nextGeneration)
        stateLock.unlock()

        let resetResult = coordinator.resetAll(atMs: stopAtMs)

        if let timer {
            CFRunLoopTimerInvalidate(timer)
        }
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let src {
            CFRunLoopSourceInvalidate(src)
        }
        if let rl {
            let mode = CFRunLoopMode.commonModes.rawValue
            CFRunLoopPerformBlock(rl, mode) {
                CFRunLoopStop(CFRunLoopGetCurrent())
            }
            CFRunLoopWakeUp(rl)
        }
        var timedOut = false
        if let exited, let activeThread, activeThread != Thread.current {
            if exited.wait(timeout: .now() + Self.stopWaitTimeout) == .timedOut {
                timedOut = true
            }
        }
        emitTraceIfPresent(resetResult.traceEvent)
        if timedOut {
            emitTraceIfPresent(
                GestureTraceEvent(
                    monitorGeneration: nextGeneration,
                    gestureId: nil,
                    eventName: "monitorStopTimedOut",
                    transitionKind: .none,
                    effect: .none,
                    mode: nil,
                    reason: .monitorInterrupted,
                    eventAtMs: stopAtMs,
                    recognizedAtMs: clockMs(),
                    pressStartedAtMs: nil,
                    nextDeadlineMs: nil,
                    threadName: HotkeyGestureCoordinator.defaultThreadName()
                )
            )
        }
        if let transition = resetResult.gestureTransition, transition.effect != .none {
            onGestureTransition?(transition)
        }
    }

    deinit {
        stop()
    }

    @discardableResult
    func notifyCaptureReady(gestureId: UInt64, atMs: Int? = nil) -> DictationGestureTransition? {
        let result = coordinator.notifyCaptureReady(gestureId: gestureId, atMs: atMs)
        emitTraceIfPresent(result.traceEvent)
        return result.gestureTransition
    }

    @discardableResult
    func notifyCaptureFailed(gestureId: UInt64, atMs: Int? = nil) -> DictationGestureTransition? {
        let result = coordinator.notifyCaptureFailed(gestureId: gestureId, atMs: atMs)
        scheduleDeadline(result.nextDeadlineMs)
        emitTraceIfPresent(result.traceEvent)
        return result.gestureTransition
    }

    @discardableResult
    func forceFinishGesture(atMs: Int? = nil) -> DictationGestureTransition? {
        let result = coordinator.forceFinish(atMs: atMs)
        scheduleDeadline(result.nextDeadlineMs)
        emitTraceIfPresent(result.traceEvent)
        return result.gestureTransition
    }

    @discardableResult
    func interruptGesture(atMs: Int? = nil) -> DictationGestureTransition? {
        let result = coordinator.interrupt(atMs: atMs)
        scheduleDeadline(result.nextDeadlineMs)
        emitTraceIfPresent(result.traceEvent)
        return result.gestureTransition
    }

    @discardableResult
    func resetGesture(atMs: Int? = nil) -> DictationGestureTransition? {
        let result = coordinator.resetAll(atMs: atMs)
        scheduleDeadline(result.nextDeadlineMs)
        emitTraceIfPresent(result.traceEvent)
        return result.gestureTransition
    }

    private func evaluateCanAcceptNewGesture() -> Bool {
        if let canAcceptNewGesture {
            return canAcceptNewGesture()
        }
        return !(isSessionActive?() ?? false)
    }

    private func emitTraceIfPresent(_ event: GestureTraceEvent?) {
        guard let event else { return }
        onTraceEvent?(event)
    }

    private func emitDispatch(_ result: HotkeyDispatchResult) {
        scheduleDeadline(result.nextDeadlineMs)
        emitTraceIfPresent(result.traceEvent)
        if let onGestureTransition {
            if let transition = result.gestureTransition, transition.effect != .none {
                onGestureTransition(transition)
            }
            return
        }
        switch result.rawTransition {
        case .optionDown: onOptionDown?()
        case .optionUp: onOptionUp?()
        case .optionComboCancel: onOptionComboCancel?()
        case .otherInput: onOtherInput?()
        case .none: break
        }
    }

    private func scheduleDeadline(_ deadlineMs: Int?) {
        stateLock.lock()
        guard isRunning, let rl = runLoop, let activeThread = thread else {
            stateLock.unlock()
            return
        }
        let expectedGeneration = generation
        stateLock.unlock()

        if activeThread == Thread.current {
            applyDeadlineOnRunLoop(deadlineMs, runLoop: rl, expectedGeneration: expectedGeneration)
            return
        }
        let mode = CFRunLoopMode.commonModes.rawValue
        CFRunLoopPerformBlock(rl, mode) { [weak self] in
            guard let self else { return }
            guard let currentRL = CFRunLoopGetCurrent() else { return }
            self.applyDeadlineOnRunLoop(
                self.coordinator.nextDeadlineMs,
                runLoop: currentRL,
                expectedGeneration: expectedGeneration
            )
        }
        CFRunLoopWakeUp(rl)
    }

    private func applyDeadlineOnRunLoop(
        _ deadlineMs: Int?,
        runLoop rl: CFRunLoop,
        expectedGeneration: UInt64
    ) {
        stateLock.lock()
        guard isRunning, generation == expectedGeneration else {
            stateLock.unlock()
            return
        }
        if let existing = deadlineTimer {
            CFRunLoopTimerInvalidate(existing)
            deadlineTimer = nil
        }
        guard let deadlineMs else {
            stateLock.unlock()
            return
        }
        let delayMs = max(0, deadlineMs - clockMs())
        let fireDate = CFAbsoluteTimeGetCurrent() + Double(delayMs) / 1000.0
        let timer = CFRunLoopTimerCreateWithHandler(
            kCFAllocatorDefault,
            fireDate,
            0,
            0,
            0
        ) { [weak self] _ in
            self?.handleDeadlineTimer(expectedGeneration: expectedGeneration)
        }
        deadlineTimer = timer
        stateLock.unlock()
        if let timer {
            CFRunLoopAddTimer(rl, timer, .commonModes)
        }
    }

    private func handleDeadlineTimer(expectedGeneration: UInt64) {
        stateLock.lock()
        guard isRunning, generation == expectedGeneration else {
            stateLock.unlock()
            return
        }
        deadlineTimer = nil
        stateLock.unlock()

        let result = coordinator.handleTick(
            atMs: clockMs(),
            canAcceptNewGesture: { [weak self] in
                self?.evaluateCanAcceptNewGesture() ?? false
            }
        )
        emitDispatch(result)
    }

    private func handle(type: CGEventType, event: CGEvent, expectedGeneration: UInt64) {
        stateLock.lock()
        let active = isRunning && generation == expectedGeneration
        let tap = active ? eventTap : nil
        stateLock.unlock()
        guard active else { return }

        let callbackNowMs = clockMs()
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap, CFMachPortIsValid(tap) {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            let result = coordinator.handleMonitorInterrupted(atMs: callbackNowMs)
            scheduleDeadline(result.nextDeadlineMs)
            emitTraceIfPresent(result.traceEvent)
            if let transition = result.gestureTransition, transition.effect != .none {
                onGestureTransition?(transition)
            }
            onMonitorInterrupted?()
            return
        }

        let eventAtMs = DictationClock.resolveEventTimestampMs(
            eventTimestampNs: event.timestamp,
            callbackNowMs: callbackNowMs
        )

        if type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown {
            let result = coordinator.handleOtherInput(
                atMs: eventAtMs,
                recognizedAtMs: callbackNowMs,
                canAcceptNewGesture: { [weak self] in
                    self?.evaluateCanAcceptNewGesture() ?? false
                }
            )
            emitDispatch(result)
            return
        }

        let flags = event.flags
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)

        if type == .flagsChanged {
            let isOption = flags.contains(.maskAlternate)
            let hasOtherMods =
                flags.contains(.maskCommand) ||
                flags.contains(.maskControl) ||
                flags.contains(.maskShift)
            let result = coordinator.handleFlagsChanged(
                isOption: isOption,
                hasOtherMods: hasOtherMods,
                atMs: eventAtMs,
                recognizedAtMs: callbackNowMs,
                canAcceptNewGesture: { [weak self] in
                    self?.evaluateCanAcceptNewGesture() ?? false
                }
            )
            emitDispatch(result)
            return
        }

        if type == .keyDown {
            // Escape always reaches the coordinator and caller so it can cancel capture, stop
            // hands-free, clear a pending gesture, and cancel active transcription/click capture.
            if keyCode == 53 {
                let result = coordinator.handleEscape(
                    atMs: eventAtMs,
                    recognizedAtMs: callbackNowMs
                )
                scheduleDeadline(result.nextDeadlineMs)
                emitTraceIfPresent(result.traceEvent)
                if let transition = result.gestureTransition, transition.effect != .none {
                    onGestureTransition?(transition)
                }
                onEscapeCancel?()
                return
            }
            // Pure modifier keyDowns are represented by flagsChanged.
            let modifierOnly: Set<Int64> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]
            if modifierOnly.contains(keyCode) {
                return
            }
            let result = coordinator.handleKeyDown(
                atMs: eventAtMs,
                recognizedAtMs: callbackNowMs,
                canAcceptNewGesture: { [weak self] in
                    self?.evaluateCanAcceptNewGesture() ?? false
                }
            )
            emitDispatch(result)
        }
    }
}
