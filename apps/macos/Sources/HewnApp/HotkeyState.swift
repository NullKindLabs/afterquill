import Foundation

/// Pure modifier tracker for the global Option push-to-talk monitor.
///
/// Tracks **physical** Option transitions separately from whether the press is still a clean
/// stand-alone dictation tap. A press that begins with Command/Control/Shift held is dirty from
/// the start and never becomes a clean Option press when those modifiers are released while
/// Option remains down. Any chord/key while a clean press is down invalidates it until the
/// physical Option key is fully released.
enum HotkeyTransition: Equatable, Sendable {
    case none
    case optionDown
    case optionUp
    case optionComboCancel
    case otherInput
}

struct HotkeyModifierState: Equatable, Sendable {
    private(set) var optionPhysicalDown = false
    private var optionPressAccepted = false
    private var chordNotified = false

    mutating func handleFlagsChanged(isOption: Bool, hasOtherMods: Bool) -> HotkeyTransition {
        if isOption && !optionPhysicalDown {
            optionPhysicalDown = true
            if hasOtherMods {
                // Option was pressed as part of a chord (for example Cmd→Option→release Cmd
                // while Option stays down). It must stay dirty until Option is fully released.
                optionPressAccepted = false
                chordNotified = true
                return .none
            }
            optionPressAccepted = true
            chordNotified = false
            return .optionDown
        }
        if isOption && optionPhysicalDown {
            if hasOtherMods && optionPressAccepted && !chordNotified {
                optionPressAccepted = false
                chordNotified = true
                return .optionComboCancel
            }
            return .none
        }
        if !isOption && optionPhysicalDown {
            let accepted = optionPressAccepted && !chordNotified
            optionPhysicalDown = false
            optionPressAccepted = false
            chordNotified = false
            return accepted ? .optionUp : .none
        }
        // Non-Option modifier FlagsChanged while Option is not physically down.
        return .otherInput
    }

    /// Non-modifier key pressed. While Option is physically down this is an Option chord; when
    /// the press was already dirty/cancelled, no duplicate callback is emitted.
    mutating func handleKeyDown() -> HotkeyTransition {
        if optionPhysicalDown {
            if optionPressAccepted && !chordNotified {
                optionPressAccepted = false
                chordNotified = true
                return .optionComboCancel
            }
            return .none
        }
        return .otherInput
    }

    /// Mouse/other input while Option may be held. Dirties an accepted press like a chord.
    mutating func handleOtherInput() -> HotkeyTransition {
        if optionPhysicalDown {
            if optionPressAccepted && !chordNotified {
                optionPressAccepted = false
                chordNotified = true
                return .optionComboCancel
            }
            return .none
        }
        return .otherInput
    }

    /// Escape cancels the active session; suppress the eventual Option release callback for the
    /// press that was in progress when Escape was pressed.
    mutating func invalidatePressForEscape() {
        if optionPhysicalDown {
            optionPressAccepted = false
            chordNotified = true
        }
    }

    mutating func reset() {
        optionPhysicalDown = false
        optionPressAccepted = false
        chordNotified = false
    }
}

/// Privacy-safe monotonic event record for latency diagnostics and gesture tracing.
/// Contains only fixed event/reason labels, numeric IDs, timestamps, and thread name — never
/// audio, transcript text, clipboard contents, keycodes, or device identifiers.
struct GestureTraceEvent: Equatable, Sendable {
    let monitorGeneration: UInt64
    let gestureId: UInt64?
    let eventName: String
    let transitionKind: DictationGestureTransitionKind
    let effect: DictationGestureEffect
    let mode: DictationGestureMode?
    let reason: DictationGestureTransitionReason
    let eventAtMs: Int
    let recognizedAtMs: Int
    let pressStartedAtMs: Int?
    let nextDeadlineMs: Int?
    let threadName: String
}

struct HotkeyDispatchResult: Equatable, Sendable {
    let rawTransition: HotkeyTransition
    let gestureTransition: DictationGestureTransition?
    let traceEvent: GestureTraceEvent?
    let nextDeadlineMs: Int?
}

/// Thread-safe, Foundation-only coordinator joining `HotkeyModifierState` and
/// `DictationGesture`. `HotkeyMonitor` wraps this with a `CGEventTap` and a run-loop timer;
/// tests drive it directly with a controllable monotonic clock.
final class HotkeyGestureCoordinator: @unchecked Sendable {
    private let stateLock = NSLock()
    private var keyState = HotkeyModifierState()
    private var gesture: DictationGesture
    private var monitorGeneration: UInt64 = 0
    private let clockMs: @Sendable () -> Int
    private let threadNameProvider: @Sendable () -> String

    init(
        config: DictationGestureConfig = .default,
        clockMs: @escaping @Sendable () -> Int = { DictationClock.nowMs() },
        threadNameProvider: @escaping @Sendable () -> String = { HotkeyGestureCoordinator.defaultThreadName() }
    ) {
        self.gesture = DictationGesture(config: config)
        self.clockMs = clockMs
        self.threadNameProvider = threadNameProvider
    }

    static func defaultThreadName() -> String {
        if let name = Thread.current.name, !name.isEmpty {
            return name
        }
        return Thread.isMainThread ? "main" : "background"
    }

    var currentPhase: DictationGesture.Phase {
        stateLock.lock()
        defer { stateLock.unlock() }
        return gesture.phase
    }

    var nextDeadlineMs: Int? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return gesture.nextDeadlineMs
    }

    var activeGestureId: UInt64? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return gesture.activeGestureId
    }

    func setMonitorGeneration(_ generation: UInt64) {
        stateLock.lock()
        monitorGeneration = generation
        stateLock.unlock()
    }

    func handleFlagsChanged(
        isOption: Bool,
        hasOtherMods: Bool,
        atMs: Int? = nil,
        recognizedAtMs: Int? = nil,
        canAcceptNewGesture: (() -> Bool)? = nil
    ) -> HotkeyDispatchResult {
        let eventAt = atMs ?? clockMs()
        let recognizedAt = recognizedAtMs ?? eventAt
        stateLock.lock()
        let raw = keyState.handleFlagsChanged(isOption: isOption, hasOtherMods: hasOtherMods)
        stateLock.unlock()
        return dispatchRaw(
            raw,
            atMs: eventAt,
            recognizedAtMs: recognizedAt,
            canAcceptNewGesture: canAcceptNewGesture
        )
    }

    func handleKeyDown(
        atMs: Int? = nil,
        recognizedAtMs: Int? = nil,
        canAcceptNewGesture: (() -> Bool)? = nil
    ) -> HotkeyDispatchResult {
        let eventAt = atMs ?? clockMs()
        let recognizedAt = recognizedAtMs ?? eventAt
        stateLock.lock()
        let raw = keyState.handleKeyDown()
        stateLock.unlock()
        return dispatchRaw(
            raw,
            atMs: eventAt,
            recognizedAtMs: recognizedAt,
            canAcceptNewGesture: canAcceptNewGesture
        )
    }

    func handleOtherInput(
        atMs: Int? = nil,
        recognizedAtMs: Int? = nil,
        canAcceptNewGesture: (() -> Bool)? = nil
    ) -> HotkeyDispatchResult {
        let eventAt = atMs ?? clockMs()
        let recognizedAt = recognizedAtMs ?? eventAt
        stateLock.lock()
        let raw = keyState.handleOtherInput()
        stateLock.unlock()
        return dispatchRaw(
            raw,
            atMs: eventAt,
            recognizedAtMs: recognizedAt,
            canAcceptNewGesture: canAcceptNewGesture
        )
    }

    func handleEscape(atMs: Int? = nil, recognizedAtMs: Int? = nil) -> HotkeyDispatchResult {
        let eventAt = atMs ?? clockMs()
        let recognizedAt = recognizedAtMs ?? eventAt
        stateLock.lock()
        keyState.invalidatePressForEscape()
        let generation = monitorGeneration
        let transition = gesture.process(.escape(atMs: eventAt), recognizedAtMs: recognizedAt)
        let nextDeadline = gesture.nextDeadlineMs
        stateLock.unlock()
        return HotkeyDispatchResult(
            rawTransition: .none,
            gestureTransition: transition,
            traceEvent: makeTrace(
                eventName: "escape",
                generation: generation,
                transition: transition,
                alwaysEmit: true
            ),
            nextDeadlineMs: nextDeadline
        )
    }

    func handleMonitorInterrupted(atMs: Int? = nil, recognizedAtMs: Int? = nil) -> HotkeyDispatchResult {
        let eventAt = atMs ?? clockMs()
        let recognizedAt = recognizedAtMs ?? eventAt
        stateLock.lock()
        keyState.reset()
        let generation = monitorGeneration
        let transition = gesture.process(.interrupt(atMs: eventAt), recognizedAtMs: recognizedAt)
        let nextDeadline = gesture.nextDeadlineMs
        stateLock.unlock()
        return HotkeyDispatchResult(
            rawTransition: .none,
            gestureTransition: transition,
            traceEvent: makeTrace(
                eventName: "monitorInterrupted",
                generation: generation,
                transition: transition,
                alwaysEmit: true
            ),
            nextDeadlineMs: nextDeadline
        )
    }

    func handleTick(
        atMs: Int? = nil,
        canAcceptNewGesture: (() -> Bool)? = nil
    ) -> HotkeyDispatchResult {
        let now = atMs ?? clockMs()
        return dispatchGestureEvent(
            .tick(atMs: now),
            eventName: "tick",
            raw: .none,
            recognizedAtMs: now,
            canAcceptNewGesture: canAcceptNewGesture
        )
    }

    func notifyCaptureReady(gestureId: UInt64, atMs: Int? = nil) -> HotkeyDispatchResult {
        let now = atMs ?? clockMs()
        stateLock.lock()
        let generation = monitorGeneration
        let transition = gesture.process(.captureReady(gestureId: gestureId, atMs: now), recognizedAtMs: now)
        let nextDeadline = gesture.nextDeadlineMs
        stateLock.unlock()
        return HotkeyDispatchResult(
            rawTransition: .none,
            gestureTransition: transition,
            traceEvent: makeTrace(
                eventName: "captureReady",
                generation: generation,
                transition: transition,
                alwaysEmit: true
            ),
            nextDeadlineMs: nextDeadline
        )
    }

    func notifyCaptureFailed(gestureId: UInt64, atMs: Int? = nil) -> HotkeyDispatchResult {
        let now = atMs ?? clockMs()
        stateLock.lock()
        let generation = monitorGeneration
        let transition = gesture.process(.captureFailed(gestureId: gestureId, atMs: now), recognizedAtMs: now)
        let nextDeadline = gesture.nextDeadlineMs
        stateLock.unlock()
        return HotkeyDispatchResult(
            rawTransition: .none,
            gestureTransition: transition,
            traceEvent: makeTrace(
                eventName: "captureFailed",
                generation: generation,
                transition: transition,
                alwaysEmit: true
            ),
            nextDeadlineMs: nextDeadline
        )
    }

    func forceFinish(atMs: Int? = nil) -> HotkeyDispatchResult {
        let now = atMs ?? clockMs()
        stateLock.lock()
        let generation = monitorGeneration
        let transition = gesture.process(.forceFinish(atMs: now), recognizedAtMs: now)
        let nextDeadline = gesture.nextDeadlineMs
        stateLock.unlock()
        return HotkeyDispatchResult(
            rawTransition: .none,
            gestureTransition: transition,
            traceEvent: makeTrace(
                eventName: "forceFinish",
                generation: generation,
                transition: transition,
                alwaysEmit: transition.effect != .none
            ),
            nextDeadlineMs: nextDeadline
        )
    }

    func interrupt(atMs: Int? = nil) -> HotkeyDispatchResult {
        let now = atMs ?? clockMs()
        stateLock.lock()
        let generation = monitorGeneration
        let transition = gesture.process(.interrupt(atMs: now), recognizedAtMs: now)
        let nextDeadline = gesture.nextDeadlineMs
        stateLock.unlock()
        return HotkeyDispatchResult(
            rawTransition: .none,
            gestureTransition: transition,
            traceEvent: makeTrace(
                eventName: "interrupt",
                generation: generation,
                transition: transition,
                alwaysEmit: transition.effect != .none
            ),
            nextDeadlineMs: nextDeadline
        )
    }

    func resetAll(atMs: Int? = nil) -> HotkeyDispatchResult {
        let now = atMs ?? clockMs()
        stateLock.lock()
        keyState.reset()
        let generation = monitorGeneration
        let transition = gesture.process(.reset, recognizedAtMs: now)
        let nextDeadline = gesture.nextDeadlineMs
        stateLock.unlock()
        return HotkeyDispatchResult(
            rawTransition: .none,
            gestureTransition: transition,
            traceEvent: makeTrace(
                eventName: "reset",
                generation: generation,
                transition: transition,
                alwaysEmit: transition.effect != .none
            ),
            nextDeadlineMs: nextDeadline
        )
    }

    private func dispatchRaw(
        _ raw: HotkeyTransition,
        atMs: Int,
        recognizedAtMs: Int,
        canAcceptNewGesture: (() -> Bool)?
    ) -> HotkeyDispatchResult {
        switch raw {
        case .optionDown:
            return dispatchGestureEvent(
                .optionDown(atMs: atMs),
                eventName: "optionDown",
                raw: raw,
                recognizedAtMs: recognizedAtMs,
                canAcceptNewGesture: canAcceptNewGesture
            )
        case .optionUp:
            return dispatchGestureEvent(
                .optionUp(atMs: atMs),
                eventName: "optionUp",
                raw: raw,
                recognizedAtMs: recognizedAtMs,
                canAcceptNewGesture: canAcceptNewGesture
            )
        case .optionComboCancel:
            return dispatchGestureEvent(
                .optionCombination(atMs: atMs),
                eventName: "optionCombination",
                raw: raw,
                recognizedAtMs: recognizedAtMs,
                canAcceptNewGesture: canAcceptNewGesture
            )
        case .otherInput:
            return dispatchGestureEvent(
                .otherInput(atMs: atMs),
                eventName: "otherInput",
                raw: raw,
                recognizedAtMs: recognizedAtMs,
                canAcceptNewGesture: canAcceptNewGesture
            )
        case .none:
            stateLock.lock()
            let nextDeadline = gesture.nextDeadlineMs
            stateLock.unlock()
            return HotkeyDispatchResult(
                rawTransition: .none,
                gestureTransition: nil,
                traceEvent: nil,
                nextDeadlineMs: nextDeadline
            )
        }
    }

    private func dispatchGestureEvent(
        _ event: DictationGestureEvent,
        eventName: String,
        raw: HotkeyTransition,
        recognizedAtMs: Int,
        canAcceptNewGesture: (() -> Bool)?
    ) -> HotkeyDispatchResult {
        // Query external availability outside stateLock to prevent lock inversion.
        stateLock.lock()
        let needsGate = gesture.phase == .idle
            || gesture.isPendingDoubleTap
            || gesture.wouldStartCapture(for: event)
        stateLock.unlock()

        let allowed = needsGate ? (canAcceptNewGesture?() ?? true) : true

        stateLock.lock()
        let generation = monitorGeneration
        let eventAt = Self.eventTimestamp(event)
        let isTick = {
            if case .tick = event { return true }
            return false
        }()

        if !allowed {
            if isTick && gesture.isPendingDoubleTap {
                let transition = gesture.process(event, recognizedAtMs: recognizedAtMs)
                let nextDeadline = gesture.nextDeadlineMs
                stateLock.unlock()
                return HotkeyDispatchResult(
                    rawTransition: raw,
                    gestureTransition: transition,
                    traceEvent: makeTrace(
                        eventName: eventName,
                        generation: generation,
                        transition: transition,
                        alwaysEmit: false
                    ),
                    nextDeadlineMs: nextDeadline
                )
            }
            if gesture.wouldStartCapture(for: event) {
                let cleared = gesture.process(.reset, recognizedAtMs: recognizedAtMs)
                let blocked = DictationGestureTransition(
                    effect: .clearPending,
                    kind: .clearPending,
                    mode: nil,
                    gestureId: nil,
                    reason: .blockedByActiveSession,
                    eventAtMs: eventAt,
                    recognizedAtMs: recognizedAtMs,
                    pressStartedAtMs: cleared.pressStartedAtMs,
                    nextDeadlineMs: gesture.nextDeadlineMs
                )
                let nextDeadline = gesture.nextDeadlineMs
                stateLock.unlock()
                return HotkeyDispatchResult(
                    rawTransition: raw,
                    gestureTransition: blocked,
                    traceEvent: makeTrace(
                        eventName: eventName,
                        generation: generation,
                        transition: blocked,
                        alwaysEmit: true
                    ),
                    nextDeadlineMs: nextDeadline
                )
            }
            if gesture.phase == .idle || gesture.isPendingDoubleTap {
                let nextDeadline = gesture.nextDeadlineMs
                stateLock.unlock()
                return HotkeyDispatchResult(
                    rawTransition: raw,
                    gestureTransition: nil,
                    traceEvent: nil,
                    nextDeadlineMs: nextDeadline
                )
            }
        }

        let transition = gesture.process(event, recognizedAtMs: recognizedAtMs)
        let nextDeadline = gesture.nextDeadlineMs
        stateLock.unlock()
        return HotkeyDispatchResult(
            rawTransition: raw,
            gestureTransition: transition,
            traceEvent: makeTrace(
                eventName: eventName,
                generation: generation,
                transition: transition,
                alwaysEmit: false
            ),
            nextDeadlineMs: nextDeadline
        )
    }

    private func makeTrace(
        eventName: String,
        generation: UInt64,
        transition: DictationGestureTransition,
        alwaysEmit: Bool
    ) -> GestureTraceEvent? {
        if !alwaysEmit && transition.reason == .ignored {
            return nil
        }
        return GestureTraceEvent(
            monitorGeneration: generation,
            gestureId: transition.gestureId,
            eventName: eventName,
            transitionKind: transition.kind,
            effect: transition.effect,
            mode: transition.mode,
            reason: transition.reason,
            eventAtMs: transition.eventAtMs,
            recognizedAtMs: transition.recognizedAtMs,
            pressStartedAtMs: transition.pressStartedAtMs,
            nextDeadlineMs: transition.nextDeadlineMs,
            threadName: threadNameProvider()
        )
    }

    private static func eventTimestamp(_ event: DictationGestureEvent) -> Int {
        switch event {
        case .optionDown(let at),
             .optionUp(let at),
             .optionCombination(let at),
             .otherInput(let at),
             .escape(let at),
             .tick(let at),
             .captureReady(_, let at),
             .captureFailed(_, let at),
             .interrupt(let at),
             .forceFinish(let at):
            return at
        case .reset:
            return 0
        }
    }
}
