import Dispatch
import Foundation

private enum Tally {
    static let lock = NSLock()
    static nonisolated(unsafe) var passed = 0
    static nonisolated(unsafe) var failed = 0

    static func record(_ condition: Bool, _ message: String, line: Int) {
        lock.lock()
        if condition {
            passed += 1
        } else {
            failed += 1
            print("FAIL [line \(line)]: \(message)")
        }
        lock.unlock()
    }
}

private func expect(_ condition: Bool, _ message: String, line: Int = #line) {
    Tally.record(condition, message, line: line)
}

private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

// MARK: - Deterministic virtual clock & scheduler

private final class FakeClock: AudioCaptureClock, @unchecked Sendable {
    private let state = Locked<TimeInterval>(100.0)

    func now() -> TimeInterval {
        state.withLock { $0 }
    }

    func advance(by delta: TimeInterval) {
        state.withLock { $0 += delta }
    }
}

private final class FakeCancellable: AudioCaptureCancellable, @unchecked Sendable {
    private let cancelled = Locked<Bool>(false)

    var isCancelled: Bool {
        cancelled.withLock { $0 }
    }

    func cancel() {
        cancelled.withLock { $0 = true }
    }
}

private final class FakeScheduler: AudioCaptureScheduler, @unchecked Sendable {
    struct Entry: Sendable {
        let fireAt: TimeInterval
        let sequence: UInt64
        let token: FakeCancellable
        let action: @Sendable () -> Void
    }

    private let clock: FakeClock
    private let state = Locked<(nextSeq: UInt64, entries: [Entry])>((0, []))

    init(clock: FakeClock) {
        self.clock = clock
    }

    @discardableResult
    func schedule(after delay: TimeInterval, _ action: @escaping @Sendable () -> Void) -> any AudioCaptureCancellable {
        let token = FakeCancellable()
        let fireAt = clock.now() + max(0, delay)
        state.withLock { s in
            s.nextSeq += 1
            s.entries.append(Entry(fireAt: fireAt, sequence: s.nextSeq, token: token, action: action))
        }
        return token
    }

    var pendingCount: Int {
        state.withLock { s in
            s.entries.filter { !$0.token.isCancelled }.count
        }
    }

    func runReady() {
        while true {
            let now = clock.now()
            let next: Entry? = state.withLock { s in
                let ready = s.entries
                    .enumerated()
                    .filter { !$0.element.token.isCancelled && $0.element.fireAt <= now + 1e-9 }
                    .min { lhs, rhs in
                        if lhs.element.fireAt != rhs.element.fireAt {
                            return lhs.element.fireAt < rhs.element.fireAt
                        }
                        return lhs.element.sequence < rhs.element.sequence
                    }
                guard let chosen = ready else { return nil }
                s.entries.remove(at: chosen.offset)
                return chosen.element
            }
            guard let entry = next else { break }
            if !entry.token.isCancelled {
                entry.action()
            }
        }
    }

    func advance(by delta: TimeInterval) {
        let target = clock.now() + delta
        while true {
            let nextTime: TimeInterval? = state.withLock { s in
                s.entries
                    .filter { !$0.token.isCancelled && $0.fireAt <= target + 1e-9 }
                    .map(\.fireAt)
                    .min()
            }
            guard let fireAt = nextTime else { break }
            let current = clock.now()
            if fireAt > current {
                clock.advance(by: fireAt - current)
            }
            runReady()
        }
        let current = clock.now()
        if target > current {
            clock.advance(by: target - current)
        }
        runReady()
    }

    /// Fires a copy of the first uncancelled entry even if it was already cancelled in the controller,
    /// simulating a timer callback racing with cancellation.
    func captureFirstPendingAction() -> (@Sendable () -> Void)? {
        state.withLock { s in
            s.entries.first { !$0.token.isCancelled }?.action
        }
    }
}

// MARK: - Fake Audio Backend & Engine

private final class FakeAudioEngine: AudioCaptureEngine, @unchecked Sendable {
    struct Metrics: Equatable, Sendable {
        var registerObserverCalls = 0
        var removeObserverCalls = 0
        var applyDeviceCalls: [UInt32] = []
        var installTapCalls = 0
        var removeTapCalls = 0
        var activeTaps = 0
        var maxActiveTaps = 0
        var prepareCalls = 0
        var startCalls = 0
        var stopCalls = 0
    }

    private let backend: FakeAudioBackend
    let engineNumber: Int
    private let state: Locked<EngineState>

    private struct EngineState: Sendable {
        var metrics = Metrics()
        var configHandler: (@Sendable () -> Void)?
        var bufferHandler: (@Sendable (UnsafeBufferPointer<Float>, AudioStreamSpec) -> Void)?
        var running = false
        var effectiveDeviceID: UInt32?
        var effectiveTransport: AudioInputTransport
        var format: AudioStreamSpec?
        var applyStatus: Int32
        var effectiveDeviceAfterApply: UInt32?
        var installTapError: Error?
        var startError: Error?
        var startHook: (@Sendable (FakeAudioEngine) -> Void)?
        var stopHook: (@Sendable (FakeAudioEngine) -> Void)?
        var autoEmitBufferOnStart: ([Float], AudioStreamSpec)?
        var isCountedActive = false
    }

    init(
        backend: FakeAudioBackend,
        engineNumber: Int,
        defaultDevice: AudioResolvedDevice?,
        format: AudioStreamSpec?,
        applyStatus: Int32 = 0,
        effectiveDeviceAfterApply: UInt32? = nil,
        installTapError: Error? = nil,
        startError: Error? = nil,
        startHook: (@Sendable (FakeAudioEngine) -> Void)? = nil,
        stopHook: (@Sendable (FakeAudioEngine) -> Void)? = nil,
        autoEmitBufferOnStart: ([Float], AudioStreamSpec)? = nil,
        reportsAggregate: Bool = false
    ) {
        self.backend = backend
        self.engineNumber = engineNumber
        self.state = Locked(EngineState(
            // Like AVAudioEngine, which wraps an unselected default in a private aggregate device.
            effectiveDeviceID: reportsAggregate ? 999 : defaultDevice?.deviceID,
            effectiveTransport: reportsAggregate ? .aggregate : defaultDevice?.transport ?? .unknown,
            format: format,
            applyStatus: applyStatus,
            effectiveDeviceAfterApply: effectiveDeviceAfterApply,
            installTapError: installTapError,
            startError: startError,
            startHook: startHook,
            stopHook: stopHook,
            autoEmitBufferOnStart: autoEmitBufferOnStart
        ))
    }

    var metrics: Metrics {
        state.withLock { $0.metrics }
    }

    var running: Bool {
        get { state.withLock { $0.running } }
        set { state.withLock { $0.running = newValue } }
    }

    func setFormat(_ spec: AudioStreamSpec?) {
        state.withLock { $0.format = spec }
    }

    func setEffectiveDevice(id: UInt32?, transport: AudioInputTransport) {
        state.withLock {
            $0.effectiveDeviceID = id
            $0.effectiveTransport = transport
        }
    }

    func setApplyOverride(status: Int32, effectiveDeviceAfterApply: UInt32? = nil) {
        state.withLock {
            $0.applyStatus = status
            $0.effectiveDeviceAfterApply = effectiveDeviceAfterApply
        }
    }

    func setStartError(_ error: Error?) {
        state.withLock { $0.startError = error }
    }

    func setInstallTapError(_ error: Error?) {
        state.withLock { $0.installTapError = error }
    }

    func setConfigurationChangeHandler(_ handler: @escaping @Sendable () -> Void) {
        state.withLock { s in
            s.metrics.registerObserverCalls += 1
            s.configHandler = handler
        }
    }

    func removeConfigurationChangeHandler() {
        state.withLock { s in
            if s.configHandler != nil {
                s.metrics.removeObserverCalls += 1
                s.configHandler = nil
            }
        }
    }

    func applyInputDevice(deviceID: UInt32) -> Int32 {
        return state.withLock { s in
            s.metrics.applyDeviceCalls.append(deviceID)
            guard s.applyStatus == 0 else { return s.applyStatus }
            let boundID = s.effectiveDeviceAfterApply ?? deviceID
            s.effectiveDeviceID = boundID
            s.effectiveTransport = backend.transportWithoutEnumerating(for: boundID)
            return 0
        }
    }

    func effectiveInputDeviceID() -> UInt32? {
        state.withLock { $0.effectiveDeviceID }
    }

    func effectiveInputTransport() -> AudioInputTransport {
        state.withLock { $0.effectiveTransport }
    }

    func inputFormat() -> AudioStreamSpec? {
        state.withLock { $0.format }
    }

    func isRunning() -> Bool {
        state.withLock { $0.running }
    }

    func installTap(
        format: AudioStreamSpec,
        bufferHandler: @escaping @Sendable (UnsafeBufferPointer<Float>, AudioStreamSpec) -> Void
    ) throws {
        let err = state.withLock { s -> Error? in
            if let err = s.installTapError {
                return err
            }
            s.metrics.installTapCalls += 1
            s.metrics.activeTaps += 1
            s.metrics.maxActiveTaps = max(s.metrics.maxActiveTaps, s.metrics.activeTaps)
            s.bufferHandler = bufferHandler
            return nil
        }
        if let err { throw err }
    }

    func removeTap() {
        state.withLock { s in
            if s.bufferHandler != nil {
                s.metrics.removeTapCalls += 1
                s.metrics.activeTaps = max(0, s.metrics.activeTaps - 1)
                s.bufferHandler = nil
            }
        }
    }

    func prepare() {
        state.withLock { $0.metrics.prepareCalls += 1 }
    }

    func start() throws {
        let (hook, err, autoBuffer) = state.withLock { s -> ((@Sendable (FakeAudioEngine) -> Void)?, Error?, ([Float], AudioStreamSpec)?) in
            s.metrics.startCalls += 1
            return (s.startHook, s.startError, s.autoEmitBufferOnStart)
        }
        hook?(self)
        if let err { throw err }
        let shouldMarkActive = state.withLock { s -> Bool in
            s.running = true
            if !s.isCountedActive {
                s.isCountedActive = true
                return true
            }
            return false
        }
        if shouldMarkActive {
            backend.markEngineActive()
        }
        if let (samples, format) = autoBuffer {
            emitBuffer(samples, format: format)
        }
    }

    func stop() {
        let (hook, wasActive) = state.withLock { s -> ((@Sendable (FakeAudioEngine) -> Void)?, Bool) in
            s.metrics.stopCalls += 1
            s.running = false
            let was = s.isCountedActive
            s.isCountedActive = false
            return (s.stopHook, was)
        }
        if wasActive {
            backend.markEngineInactive()
        }
        hook?(self)
    }

    func emitConfigChange() {
        let handler = state.withLock { $0.configHandler }
        handler?()
    }

    func captureConfigHandler() -> (@Sendable () -> Void)? {
        state.withLock { $0.configHandler }
    }

    func emitBuffer(_ samples: [Float], format: AudioStreamSpec = AudioStreamSpec(sampleRate: 16_000, channelCount: 1)) {
        let handler = state.withLock { $0.bufferHandler }
        samples.withUnsafeBufferPointer { handler?($0, format) }
    }

    func captureBufferHandler() -> (@Sendable (UnsafeBufferPointer<Float>, AudioStreamSpec) -> Void)? {
        state.withLock { $0.bufferHandler }
    }
}

private final class FakeAudioBackend: AudioCaptureBackend, @unchecked Sendable {
    struct Behavior: Sendable {
        var format: AudioStreamSpec? = AudioStreamSpec(sampleRate: 16_000, channelCount: 1)
        var applyStatus: Int32 = 0
        var effectiveDeviceAfterApply: UInt32? = nil
        var installTapError: Error? = nil
        var startError: Error? = nil
        var startHook: (@Sendable (FakeAudioEngine) -> Void)? = nil
        var stopHook: (@Sendable (FakeAudioEngine) -> Void)? = nil
        var autoEmitBufferOnStart: ([Float], AudioStreamSpec)? = nil
        var reportsAggregate = false
    }

    private struct BackendState: Sendable {
        var devices: [String: AudioResolvedDevice] = [:]
        var defaultUID: String?
        var createdEngines: [FakeAudioEngine] = []
        var activeEngines = 0
        var maxConcurrentEngines = 0
        var nextBehavior: [Behavior] = []
        var defaultBehavior = Behavior()
        var availableDevicesCalls = 0
        var lidClosed = false
        var availableDevicesHook: (@Sendable () -> Void)? = nil
    }

    private let state = Locked(BackendState())

    func configureDevices(_ devices: [(uid: String, device: AudioResolvedDevice)], defaultUID: String?) {
        state.withLock { s in
            s.devices = Dictionary(uniqueKeysWithValues: devices.map { ($0.uid, $0.device) })
            s.defaultUID = defaultUID
        }
    }

    func enqueueBehavior(_ behavior: Behavior) {
        state.withLock { $0.nextBehavior.append(behavior) }
    }

    func setDefaultBehavior(_ behavior: Behavior) {
        state.withLock { $0.defaultBehavior = behavior }
    }

    func setLidClosed(_ closed: Bool) {
        state.withLock { $0.lidClosed = closed }
    }

    func isLidClosed() -> Bool {
        state.withLock { $0.lidClosed }
    }

    var createdEngines: [FakeAudioEngine] {
        state.withLock { $0.createdEngines }
    }

    var activeEngines: Int {
        state.withLock { $0.activeEngines }
    }

    var maxConcurrentEngines: Int {
        state.withLock { $0.maxConcurrentEngines }
    }

    func markEngineActive() {
        state.withLock { s in
            s.activeEngines += 1
            s.maxConcurrentEngines = max(s.maxConcurrentEngines, s.activeEngines)
        }
    }

    func markEngineInactive() {
        state.withLock { s in
            s.activeEngines = max(0, s.activeEngines - 1)
        }
    }

    func setAvailableDevicesHook(_ hook: (@Sendable () -> Void)?) {
        state.withLock { $0.availableDevicesHook = hook }
    }

    var availableDevicesCalls: Int {
        state.withLock { $0.availableDevicesCalls }
    }

    func transportWithoutEnumerating(for deviceID: UInt32) -> AudioInputTransport {
        state.withLock { s in
            s.devices.values.first(where: { $0.deviceID == deviceID })?.transport ?? .unknown
        }
    }

    func availableDevices() -> [AudioResolvedDevice] {
        let (hook, devices) = state.withLock { s -> ((@Sendable () -> Void)?, [AudioResolvedDevice]) in
            s.availableDevicesCalls += 1
            return (s.availableDevicesHook, Array(s.devices.values))
        }
        hook?()
        return devices
    }

    func defaultInputDevice() -> AudioResolvedDevice? {
        state.withLock { s in
            guard let uid = s.defaultUID else { return nil }
            return s.devices[uid]
        }
    }

    func resolveDevice(uid: String) -> AudioResolvedDevice? {
        state.withLock { $0.devices[uid] }
    }

    func makeEngine() -> any AudioCaptureEngine {
        let def = defaultInputDevice()
        return state.withLock { s in
            let behavior = s.nextBehavior.isEmpty ? s.defaultBehavior : s.nextBehavior.removeFirst()
            let engine = FakeAudioEngine(
                backend: self,
                engineNumber: s.createdEngines.count + 1,
                defaultDevice: def,
                format: behavior.format,
                applyStatus: behavior.applyStatus,
                effectiveDeviceAfterApply: behavior.effectiveDeviceAfterApply,
                installTapError: behavior.installTapError,
                startError: behavior.startError,
                startHook: behavior.startHook,
                stopHook: behavior.stopHook,
                autoEmitBufferOnStart: behavior.autoEmitBufferOnStart,
                reportsAggregate: behavior.reportsAggregate
            )
            s.createdEngines.append(engine)
            return engine
        }
    }
}

private let builtInMic = AudioResolvedDevice(deviceID: 10, transport: .builtIn, hasInputChannels: true, isDefaultInput: false, standIn: .classify(uid: "BuiltInMicrophoneDevice", transport: .builtIn))
private let budsMic = AudioResolvedDevice(deviceID: 20, transport: .bluetooth, hasInputChannels: true, isDefaultInput: true)
private let outputOnly = AudioResolvedDevice(deviceID: 30, transport: .usb, hasInputChannels: false, isDefaultInput: false)
private let stdFormat = AudioStreamSpec(sampleRate: 16_000, channelCount: 1)
private let widebandFormat = AudioStreamSpec(sampleRate: 48_000, channelCount: 1)

private struct Harness {
    let clock: FakeClock
    let scheduler: FakeScheduler
    let backend: FakeAudioBackend
    let controller: AudioCaptureSessionController
    let events: Locked<[AudioCaptureEvent]>

    init(config: AudioCaptureConfig = AudioCaptureConfig()) {
        let clock = FakeClock()
        let scheduler = FakeScheduler(clock: clock)
        let backend = FakeAudioBackend()
        backend.configureDevices([("builtin", builtInMic), ("buds", budsMic), ("out-only", outputOnly)], defaultUID: "buds")
        let events = Locked<[AudioCaptureEvent]>([])
        let controller = AudioCaptureSessionController(
            backend: backend,
            config: config,
            clock: clock,
            lifecycleScheduler: scheduler,
            deadlineScheduler: scheduler,
            eventDispatcher: { block in block() }
        )
        controller.onSessionEvent = { event in
            // Calling snapshot inside the callback verifies no lock recursion / deadlock.
            _ = controller.snapshot()
            events.withLock { $0.append(event) }
        }
        self.clock = clock
        self.scheduler = scheduler
        self.backend = backend
        self.controller = controller
        self.events = events
    }

    func assertCleanTeardown(line: Int = #line) {
        expect(backend.activeEngines == 0, "Expected 0 active engines when idle, got \(backend.activeEngines)", line: line)
        expect(backend.maxConcurrentEngines <= 1, "Expected <= 1 concurrent engine, got \(backend.maxConcurrentEngines)", line: line)
        for engine in backend.createdEngines {
            let m = engine.metrics
            expect(m.maxActiveTaps <= 1, "Engine \(engine.engineNumber) had >1 active taps (\(m.maxActiveTaps))", line: line)
            expect(m.installTapCalls == m.removeTapCalls, "Engine \(engine.engineNumber) tap install/remove mismatch (\(m.installTapCalls) vs \(m.removeTapCalls))", line: line)
            expect(m.registerObserverCalls == m.removeObserverCalls, "Engine \(engine.engineNumber) observer register/remove mismatch (\(m.registerObserverCalls) vs \(m.removeObserverCalls))", line: line)
        }
    }
}

private func isTerminal(_ event: AudioCaptureEvent) -> Bool {
    switch event {
    case .finished, .interrupted, .failed, .cancelled: return true
    case .starting, .firstBuffer, .recovering, .recovered, .maxDurationReached: return false
    }
}

private func sessionID(of event: AudioCaptureEvent) -> UInt64 {
    switch event {
    case .starting(let id, _, _, _): return id
    case .firstBuffer(let id, _, _, _, _, _): return id
    case .recovering(let id, _, _, _): return id
    case .recovered(let id, _, _, _): return id
    case .maxDurationReached(let id, _): return id
    case .interrupted(let id, _, _, _, _): return id
    case .finished(let result): return result.sessionID
    case .failed(let id, _, _): return id
    case .cancelled(let id, _, _): return id
    }
}

// 1. Hold flow: starting -> silent first valid buffer -> listening -> additional buffers -> finish once.
do {
    let h = Harness()
    let handle = h.controller.startSession(gestureID: "g-1", requestedUID: nil)
    expect(h.controller.snapshot().phase == .starting, "Immediately enters starting phase")
    expect(h.controller.isRecording(), "isRecording is true while starting")
    h.scheduler.runReady()
    expect(h.backend.createdEngines.count == 1, "One engine created")
    let engine = h.backend.createdEngines[0]
    expect(h.controller.snapshot().phase == .starting, "Still starting before first buffer arrives")

    // Invalid buffers must NOT transition to listening.
    engine.emitBuffer([], format: stdFormat)
    engine.emitBuffer([0.1, 0.2], format: AudioStreamSpec(sampleRate: 0, channelCount: 1))
    engine.emitBuffer([0.1, 0.2], format: AudioStreamSpec(sampleRate: .nan, channelCount: 1))
    engine.emitBuffer([0.1, 0.2], format: AudioStreamSpec(sampleRate: .infinity, channelCount: 1))
    engine.emitBuffer([0.1, 0.2], format: AudioStreamSpec(sampleRate: 16_000, channelCount: 0))
    expect(h.controller.snapshot().phase == .starting, "Invalid buffers keep phase starting")
    expect(h.controller.snapshot().frameCount == 0, "Invalid buffers append zero frames")

    // First valid buffer is pure silence — must still transition and retain samples.
    let silence = [Float](repeating: 0, count: 320)
    engine.emitBuffer(silence, format: stdFormat)
    expect(h.controller.snapshot().phase == .listening, "Silent valid buffer transitions to listening")
    expect(h.controller.snapshot().hasReceivedBuffer, "hasReceivedBuffer set on first buffer")
    expect(h.controller.snapshot().frameCount == 320, "Silent first buffer is retained")

    engine.emitBuffer([0.1, 0.2, 0.3], format: stdFormat)
    expect(h.controller.snapshot().frameCount == 323, "Subsequent buffer appended")

    let outcome = h.controller.stopSession(waitForTeardown: true)
    h.scheduler.runReady()
    if case .finished(let result)? = outcome {
        expect(result.sessionID == handle.sessionID, "Outcome carries sessionID")
        expect(result.frameCount == 323 && result.samples.count == 323, "Result keeps silent prefix + speech")
        expect(result.samples[0] == 0 && result.samples[320] == 0.1, "Sample order preserved")
        expect(result.hasUsableAudio, "Result reports usable audio")
    } else {
        expect(false, "Expected finished outcome, got \(String(describing: outcome))")
    }
    expect(h.controller.stopSession(waitForTeardown: true) == nil, "Second stop is a no-op")
    let evs = h.events.withLock { $0 }
    expect(evs.count == 3, "Expected starting, firstBuffer, finished; got \(evs.count)")
    if case .starting(let id, let gid, let req, _)? = evs.first {
        expect(id == handle.sessionID && gid == "g-1" && req == .systemDefault, "Starting event payload")
    } else {
        expect(false, "Missing starting event")
    }
    if evs.count == 3, case .firstBuffer(let id, let gid, let act, let fmt, let fc, _) = evs[1] {
        expect(id == handle.sessionID && gid == "g-1" && act == .bluetooth && fmt == stdFormat && fc == 323, "First buffer reported at the first sound on Bluetooth")
    } else {
        expect(false, "Missing firstBuffer event")
    }
    expect(evs.filter(isTerminal).count == 1, "Exactly one terminal event")
    h.assertCleanTeardown()
}

// 2. Release during startup cancels cleanly with zero frames.
do {
    let h = Harness()
    let handle = h.controller.startSession(gestureID: "g-release", requestedUID: nil)
    h.scheduler.runReady()
    let outcome = h.controller.stopSession(reason: .releasedDuringStartup, waitForTeardown: true)
    h.scheduler.advance(by: 10.0) // Deadline must not fire after cancel.
    if case .cancelled(let id, let reason, let diag)? = outcome {
        expect(id == handle.sessionID && reason == .releasedDuringStartup && diag.frameCount == 0, "Cancelled during startup")
    } else {
        expect(false, "Expected cancelled(.releasedDuringStartup), got \(String(describing: outcome))")
    }
    let evs = h.events.withLock { $0 }
    expect(evs.filter(isTerminal).count == 1, "Single terminal event on release during startup")
    expect(h.controller.audio(from: 0).isEmpty, "Zero retained frames after release during startup")
    h.assertCleanTeardown()
}

// 3. Escape always cancels in starting, listening, and recovering.
do {
    let h = Harness()
    _ = h.controller.startSession(gestureID: "esc-1", requestedUID: nil)
    h.scheduler.runReady()
    let c1 = h.controller.cancelSession(waitForTeardown: true)
    if case .cancelled(_, .cancelled, _)? = c1 {} else { expect(false, "Escape cancels in starting") }

    _ = h.controller.startSession(gestureID: "esc-2", requestedUID: nil)
    h.scheduler.runReady()
    h.backend.createdEngines.last!.emitBuffer([0.2, 0.3], format: stdFormat)
    let c2 = h.controller.cancelSession(waitForTeardown: true)
    if case .cancelled(_, .cancelled, _)? = c2 {} else { expect(false, "Escape cancels in listening") }
    expect(h.controller.audio(from: 0).isEmpty, "Cancel discards samples")

    _ = h.controller.startSession(gestureID: "esc-3", requestedUID: nil)
    h.scheduler.runReady()
    let eng3 = h.backend.createdEngines.last!
    eng3.emitBuffer([0.4, 0.5], format: stdFormat)
    eng3.running = false
    eng3.emitConfigChange()
    h.scheduler.advance(by: 0.15)
    let c3 = h.controller.cancelSession(waitForTeardown: true)
    if case .cancelled(_, .cancelled, _)? = c3 {} else { expect(false, "Escape cancels in recovering") }
    h.scheduler.advance(by: 10.0)
    expect(h.backend.createdEngines.count == 3, "No extra engine after cancel during recovery")
    h.assertCleanTeardown()
}

// 4. Duplicate configuration notifications coalesce; healthy stream does NOT restart.
do {
    let h = Harness()
    _ = h.controller.startSession(gestureID: "dup-cfg", requestedUID: nil)
    h.scheduler.runReady()
    let engine = h.backend.createdEngines[0]
    engine.emitBuffer([0.1, 0.2], format: stdFormat)

    engine.emitConfigChange()
    h.scheduler.advance(by: 0.10)
    // Second config change resets 150 ms stability debounce.
    engine.emitConfigChange()
    h.scheduler.advance(by: 0.10)
    expect(h.controller.snapshot().phase == .listening, "Still listening during coalesced debounce")
    h.scheduler.advance(by: 0.06)
    expect(engine.metrics.installTapCalls == 1 && engine.metrics.startCalls == 1, "Healthy stream did not restart on duplicate config notifications")
    expect(h.controller.snapshot().retryCount == 0, "Zero retries on healthy stream")

    _ = h.controller.stopSession(waitForTeardown: true)
    h.assertCleanTeardown()
}

// 5. Old callbacks after a new session starts cannot affect the new session.
do {
    let h = Harness()
    let s1 = h.controller.startSession(gestureID: "s1", requestedUID: nil)
    h.scheduler.runReady()
    let eng1 = h.backend.createdEngines[0]
    let staleBuf = eng1.captureBufferHandler()
    let staleCfg = eng1.captureConfigHandler()
    eng1.emitBuffer([0.1, 0.1], format: stdFormat)
    eng1.emitConfigChange()
    eng1.emitConfigChange()
    let staleTimer = h.scheduler.captureFirstPendingAction()
    _ = h.controller.stopSession(waitForTeardown: true)

    let s2 = h.controller.startSession(gestureID: "s2", requestedUID: "builtin")
    h.scheduler.runReady()
    let eng2 = h.backend.createdEngines[1]

    // Fire EVERY stale callback from session 1.
    [Float](repeating: 0.9, count: 3).withUnsafeBufferPointer { staleBuf?($0, stdFormat) }
    staleCfg?()
    staleCfg?()
    staleTimer?()
    h.scheduler.advance(by: 0.20)

    expect(h.controller.snapshot().sessionID == s2.sessionID, "Session 2 remains active")
    expect(h.controller.snapshot().phase == .starting, "Stale buffer did not transition session 2 to listening")
    expect(h.controller.snapshot().frameCount == 0, "Stale buffer did not pollute session 2")
    expect(eng2.running, "Stale callbacks did not stop session 2 engine")
    expect(eng2.metrics.installTapCalls == 1 && eng2.metrics.startCalls == 1, "Stale callbacks did not restart session 2")

    eng2.emitBuffer([0.2, 0.3], format: widebandFormat)
    let out2 = h.controller.stopSession(waitForTeardown: true)
    if case .finished(let r)? = out2 {
        expect(r.sessionID == s2.sessionID && r.samples == [0.2, 0.3], "Session 2 output clean")
    } else {
        expect(false, "Session 2 expected finished")
    }
    let s1Events = h.events.withLock { $0.filter { sessionID(of: $0) == s1.sessionID } }
    let s2Events = h.events.withLock { $0.filter { sessionID(of: $0) == s2.sessionID } }
    expect(s1Events.filter(isTerminal).count == 1 && s2Events.filter(isTerminal).count == 1, "One terminal event per session")
    h.assertCleanTeardown()
}

// 6. Start deadline expires while device setup is blocked; late success ignored; no overlapping engines.
do {
    let h = Harness()
    let startEntered = Locked(false)
    var releaseBlocked: (() -> Void)?
    let sem = DispatchSemaphore(value: 0)
    h.backend.enqueueBehavior(.init(startHook: { _ in
        startEntered.withLock { $0 = true }
        sem.wait()
    }))

    let lifecycleQ = DispatchQueue(label: "test.blocked.lifecycle")
    let deadlineQ = DispatchQueue(label: "test.blocked.deadline")
    let clock = SystemAudioCaptureClock()
    var cfg = AudioCaptureConfig()
    cfg.startDeadlineSeconds = 0.15
    let blockedBackend = FakeAudioBackend()
    blockedBackend.configureDevices([("builtin", builtInMic), ("buds", budsMic)], defaultUID: "buds")
    let blockedGate = DispatchSemaphore(value: 0)
    let enteredStart = DispatchSemaphore(value: 0)
    let lateReturned = DispatchSemaphore(value: 0)
    blockedBackend.enqueueBehavior(.init(startHook: { _ in
        enteredStart.signal()
        blockedGate.wait()
    }, stopHook: { eng in
        if eng.engineNumber == 1 {
            lateReturned.signal()
        }
    }))

    let realEvents = Locked<[AudioCaptureEvent]>([])
    let realController = AudioCaptureSessionController(
        backend: blockedBackend,
        config: cfg,
        clock: clock,
        lifecycleScheduler: DispatchAudioCaptureScheduler(queue: lifecycleQ),
        deadlineScheduler: DispatchAudioCaptureScheduler(queue: deadlineQ),
        eventDispatcher: { block in block() }
    )
    let s1FailedAt = DispatchSemaphore(value: 0)
    realController.onSessionEvent = { ev in
        realEvents.withLock { $0.append(ev) }
        if case .failed(let id, let failure, _) = ev, id == 1, failure.reason == .startDeadlineExpired {
            s1FailedAt.signal()
        }
    }

    let s1 = realController.startSession(gestureID: "blocked-1", requestedUID: nil)
    expect(enteredStart.wait(timeout: .now() + 2.0) == .success, "Session 1 entered blocked start()")
    expect(s1FailedAt.wait(timeout: .now() + 2.0) == .success, "Deadline fired immediately even while lifecycleQueue was blocked")
    expect(realController.snapshot().isEngineInFlight, "engineInFlight stays true until blocked call returns")

    // Start session 2 while session 1 is STILL blocked! Must NOT open a second engine.
    let s2 = realController.startSession(gestureID: "blocked-2", requestedUID: "builtin")
    usleep(30_000)
    expect(blockedBackend.createdEngines.count == 1, "No overlapping engine created while session 1 is blocked")

    // Unblock session 1 — it succeeds late, must be ignored and torn down, then session 2 starts.
    releaseBlocked = { blockedGate.signal() }
    releaseBlocked?()
    expect(lateReturned.wait(timeout: .now() + 2.0) == .success, "Late session 1 engine was torn down")

    // Wait for session 2 engine to start.
    var s2Started = false
    for _ in 0..<100 {
        if blockedBackend.createdEngines.count == 2 && blockedBackend.createdEngines[1].running {
            s2Started = true
            break
        }
        usleep(10_000)
    }
    expect(s2Started, "Session 2 started cleanly after session 1 drained")
    expect(blockedBackend.maxConcurrentEngines <= 1, "Zero overlapping active engines")
    blockedBackend.createdEngines[1].emitBuffer([0.5, 0.6], format: stdFormat)
    let out2 = realController.stopSession(waitForTeardown: true)
    if case .finished(let r)? = out2 {
        expect(r.sessionID == s2.sessionID && r.samples == [0.5, 0.6] && r.actualTransport == .builtIn, "Session 2 succeeded cleanly")
    } else {
        expect(false, "Expected session 2 finished, got \(String(describing: out2))")
    }
    let s1Evs = realEvents.withLock { $0.filter { sessionID(of: $0) == s1.sessionID } }
    expect(s1Evs.filter(isTerminal).count == 1, "Session 1 emitted exactly one terminal failure")
    expect(blockedBackend.createdEngines[0].metrics.installTapCalls == blockedBackend.createdEngines[0].metrics.removeTapCalls, "Late engine tap removed once")
    expect(blockedBackend.createdEngines[0].metrics.registerObserverCalls == blockedBackend.createdEngines[0].metrics.removeObserverCalls, "Late engine observer removed once")
    expect(blockedBackend.activeEngines == 0, "No active engines remain")
    _ = h
    _ = startEntered
    _ = sem
}

// 6b. Second session expiring while first engine is still stuck reports previousTeardownPending.
do {
    let lifecycleQ = DispatchQueue(label: "test.stuck2.lifecycle")
    let deadlineQ = DispatchQueue(label: "test.stuck2.deadline")
    var cfg = AudioCaptureConfig()
    cfg.startDeadlineSeconds = 0.08
    let backend = FakeAudioBackend()
    backend.configureDevices([("builtin", builtInMic), ("buds", budsMic)], defaultUID: "buds")
    let gate = DispatchSemaphore(value: 0)
    let entered = DispatchSemaphore(value: 0)
    backend.enqueueBehavior(.init(startHook: { _ in
        entered.signal()
        gate.wait()
    }))
    let controller = AudioCaptureSessionController(
        backend: backend,
        config: cfg,
        clock: SystemAudioCaptureClock(),
        lifecycleScheduler: DispatchAudioCaptureScheduler(queue: lifecycleQ),
        deadlineScheduler: DispatchAudioCaptureScheduler(queue: deadlineQ),
        eventDispatcher: { $0() }
    )
    let s1Done = DispatchSemaphore(value: 0)
    let s2Done = DispatchSemaphore(value: 0)
    let s2Reason = Locked<AudioCaptureFailureReason?>(nil)
    controller.onSessionEvent = { ev in
        if case .failed(let id, let f, _) = ev {
            if id == 1 { s1Done.signal() }
            if id == 2 {
                s2Reason.withLock { $0 = f.reason }
                s2Done.signal()
            }
        }
    }
    _ = controller.startSession(gestureID: "stuck-1", requestedUID: nil)
    expect(entered.wait(timeout: .now() + 1.0) == .success, "Stuck-1 entered start")
    expect(s1Done.wait(timeout: .now() + 1.0) == .success, "Stuck-1 timed out")
    _ = controller.startSession(gestureID: "stuck-2", requestedUID: nil)
    expect(s2Done.wait(timeout: .now() + 1.0) == .success, "Stuck-2 timed out cleanly")
    expect(s2Reason.withLock { $0 } == .previousTeardownPending, "Stuck-2 reports previousTeardownPending")
    expect(backend.createdEngines.count == 1, "Never opened a second engine while stuck")
    gate.signal()
    // Drain teardown on lifecycleQ.
    let drained = DispatchSemaphore(value: 0)
    lifecycleQ.async { drained.signal() }
    expect(drained.wait(timeout: .now() + 1.0) == .success, "Teardown drained")
    expect(backend.activeEngines == 0, "Zero active engines after drain")
}

// 7. Stop and recovery occur together: stop wins, finalize once, no new engine after stop.
do {
    let h = Harness()
    _ = h.controller.startSession(gestureID: "stop-race", requestedUID: nil)
    h.scheduler.runReady()
    let eng = h.backend.createdEngines[0]
    eng.emitBuffer([0.1, 0.2, 0.3], format: stdFormat)
    eng.running = false
    eng.setStartError(NSError(domain: "HewnAudio", code: 5))
    eng.emitConfigChange()
    h.scheduler.advance(by: 0.15)
    expect(h.controller.snapshot().phase == .recovering, "Session entered recovering with queued retry")
    let startsBeforeStop = eng.metrics.startCalls
    let outcome = h.controller.stopSession(waitForTeardown: true)
    h.scheduler.advance(by: 10.0)
    if case .finished(let result)? = outcome {
        expect(result.samples == [0.1, 0.2, 0.3], "Stop wins and returns already-captured frames")
    } else {
        expect(false, "Expected finished when stopping during recovery")
    }
    expect(eng.metrics.startCalls == startsBeforeStop, "No restart after stop")
    expect(h.backend.createdEngines.count == 1, "No new engine after stop")
    expect(h.events.withLock { $0 }.filter(isTerminal).count == 1, "Finalized exactly once")
    h.assertCleanTeardown()
}

// 8. Start errors on a settled route are capped at maxRetries (2) = 3 total attempts; zero frames fails with suggestBuiltInMic.
do {
    let h = Harness()
    h.backend.configureDevices([
        ("builtin", builtInMic),
        ("usb", AudioResolvedDevice(deviceID: 40, transport: .usb, hasInputChannels: true, isDefaultInput: true))
    ], defaultUID: "usb")
    h.backend.setDefaultBehavior(.init(startError: NSError(domain: "HewnAudio", code: 5, userInfo: [NSLocalizedDescriptionKey: "Format timeout"])))
    let handle = h.controller.startSession(gestureID: "retry-fail", requestedUID: nil)
    h.scheduler.runReady()
    // Attempt 0 fails -> retry 1 at +0.2s -> retry 2 at +0.4s -> failed.
    h.scheduler.advance(by: 0.19)
    expect(h.controller.snapshot().phase == .starting, "Still retrying before 0.2s delay")
    h.scheduler.advance(by: 0.50)
    let evs = h.events.withLock { $0 }
    if case .failed(let id, let failure, let diag)? = evs.last {
        expect(id == handle.sessionID, "Failure has sessionID")
        expect(failure.reason == .retriesExhausted, "Failure reason is retriesExhausted, got \(failure.reason)")
        expect(failure.suggestBuiltInMic, "Suggests built-in mic when the default failed")
        expect(diag.frameCount == 0, "Zero frames recorded")
        expect(diag.retryCount == 2, "At most 2 retries, got \(diag.retryCount)")
        expect(diag.errorDomain == "HewnAudio" && diag.errorCode == 5, "Error domain/code captured")
    } else {
        expect(false, "Expected failed event, got \(String(describing: evs.last))")
    }
    expect(h.backend.createdEngines[0].metrics.startCalls == 3, "Initial + 2 retries = 3 start calls")
    h.assertCleanTeardown()
}

// 9. Irrecoverable mid-capture drop (even well past startup deadline) preserves partial frames and emits .interrupted once.
do {
    let h = Harness()
    let handle = h.controller.startSession(gestureID: "mid-drop", requestedUID: nil)
    h.scheduler.runReady()
    let eng = h.backend.createdEngines[0]
    eng.emitBuffer([0.2, 0.4, 0.6], format: stdFormat)
    // Advance past startup deadline (5s) so recovery must use recoveryDeadlineAt, not startup deadlineAt.
    h.clock.advance(by: 10.0)
    eng.emitBuffer([0.8], format: stdFormat)
    eng.running = false
    eng.setStartError(NSError(domain: "NSOSStatusErrorDomain", code: 35))
    eng.emitConfigChange()
    h.scheduler.advance(by: 1.0)
    expect(h.controller.snapshot().phase == .recovering, "Still recovering inside the recovery deadline")
    h.scheduler.advance(by: 5.0)
    let evs = h.events.withLock { $0 }
    if case .interrupted(let id, let failure, let partialCount, let partialSamples, let diag)? = evs.last {
        expect(id == handle.sessionID, "Interrupted carries sessionID")
        expect(partialCount == 4 && partialSamples == [0.2, 0.4, 0.6, 0.8], "Partial samples preserved without duplication")
        expect(failure.suggestBuiltInMic, "Suggests built-in mic on Bluetooth interruption")
        expect(diag.retryCount > 2, "Recovery retries until the recovery deadline, got \(diag.retryCount)")
    } else {
        expect(false, "Expected interrupted event, got \(String(describing: evs.last))")
    }
    expect(h.controller.stopSession(waitForTeardown: true) == nil, "Already finalized on interrupted")
    expect(evs.filter(isTerminal).count == 1, "Single terminal interrupted event")
    h.assertCleanTeardown()
}

// 9b. Recovery deadline expires while recovering with partial frames preserved.
do {
    var cfg = AudioCaptureConfig()
    cfg.recoveryDeadlineSeconds = 0.5
    cfg.retryDelaySeconds = 1.0
    let h = Harness(config: cfg)
    _ = h.controller.startSession(gestureID: "rec-deadline", requestedUID: nil)
    h.scheduler.runReady()
    let eng = h.backend.createdEngines[0]
    eng.emitBuffer([0.1, 0.2], format: stdFormat)
    eng.running = false
    eng.setStartError(NSError(domain: "HewnAudio", code: 5))
    eng.emitConfigChange()
    h.scheduler.advance(by: 0.15) // enters recovering, retry queued at +1.0s
    h.scheduler.advance(by: 0.50) // recovery deadline fires before retry
    let evs = h.events.withLock { $0 }
    if case .interrupted(_, let f, let count, let samples, _)? = evs.last {
        expect(f.reason == .streamInterrupted && count == 2 && samples == [0.1, 0.2], "Recovery deadline interrupts with partial frames")
    } else {
        expect(false, "Expected interrupted(.streamInterrupted), got \(String(describing: evs.last))")
    }
    h.assertCleanTeardown()
}

// 10. Recoverable mid-capture route switch preserves frames, does not duplicate firstBuffer, resets budget after 3s steady audio.
do {
    let h = Harness()
    _ = h.controller.startSession(gestureID: "recover-ok", requestedUID: nil)
    h.scheduler.runReady()
    let eng = h.backend.createdEngines[0]
    eng.emitBuffer([0.1, 0.2], format: stdFormat)

    // First config change with new format.
    eng.setFormat(widebandFormat)
    eng.emitConfigChange()
    h.scheduler.advance(by: 0.15)
    expect(eng.metrics.installTapCalls == 2, "Reinstalled tap once on format change")
    expect(eng.metrics.maxActiveTaps == 1, "Never had 2 active taps")
    // Emit buffer after recovery — must NOT emit second firstBuffer.
    eng.emitBuffer([0.3, 0.4], format: widebandFormat)
    expect(h.controller.snapshot().phase == .listening, "Recovered to listening")
    let evsMid = h.events.withLock { $0 }
    expect(evsMid.filter { if case .firstBuffer = $0 { return true }; return false }.count == 1, "firstBuffer emitted exactly once")
    expect(evsMid.filter { if case .recovered = $0 { return true }; return false }.count == 1, "recovered emitted")

    // Advance >= 3s with healthy audio to reset retry budget, then drop again (2 more times).
    h.clock.advance(by: 3.1)
    eng.emitBuffer([0.5], format: widebandFormat)
    expect(h.controller.snapshot().retryCount == 0, "Steady audio reset retry budget")

    eng.setFormat(stdFormat)
    eng.emitConfigChange()
    h.scheduler.advance(by: 0.15)
    eng.emitBuffer([0.6], format: stdFormat)

    let out = h.controller.stopSession(waitForTeardown: true)
    if case .finished(let r)? = out {
        expect(r.samples == [0.1, 0.2, 0.3, 0.4, 0.5, 0.6], "No lost or duplicated samples across recoveries")
        expect(r.diagnostics.formatChanges.count >= 2, "Recorded format changes")
    } else {
        expect(false, "Expected finished")
    }
    h.assertCleanTeardown()
}

// 11. Explicit device validation: no silent fallback!
do {
    // 11a. Unavailable explicit UID
    let h1 = Harness()
    _ = h1.controller.startSession(gestureID: "missing-uid", requestedUID: "disconnected-usb")
    h1.scheduler.runReady()
    expect(h1.backend.createdEngines.isEmpty, "Never opens engine when explicit UID missing")
    if case .failed(_, let f, _)? = h1.events.withLock({ $0.last }) {
        expect(f.reason == .deviceUnavailable && f.suggestBuiltInMic, "Reports deviceUnavailable and offers built-in")
    } else {
        expect(false, "Expected deviceUnavailable")
    }

    // 11b. Output-only device
    let h2 = Harness()
    _ = h2.controller.startSession(gestureID: "no-ch", requestedUID: "out-only")
    h2.scheduler.runReady()
    expect(h2.backend.createdEngines.isEmpty, "Never opens engine for output-only device")
    if case .failed(_, let f, _)? = h2.events.withLock({ $0.last }) {
        expect(f.reason == .noInputChannels, "Reports noInputChannels")
    } else {
        expect(false, "Expected noInputChannels")
    }

    // 11c. applyInputDevice failure
    let h3 = Harness()
    h3.backend.enqueueBehavior(.init(applyStatus: -50))
    _ = h3.controller.startSession(gestureID: "apply-fail", requestedUID: "builtin")
    h3.scheduler.runReady()
    expect(h3.backend.createdEngines[0].metrics.startCalls == 0, "Never calls start() if applyInputDevice failed")
    if case .failed(_, let f, _)? = h3.events.withLock({ $0.last }) {
        expect(f.reason == .deviceSelectionFailed && f.errorCode == -50, "Reports deviceSelectionFailed with OSStatus")
    } else {
        expect(false, "Expected deviceSelectionFailed")
    }
    h3.assertCleanTeardown()

    // 11d. Post-bind device mismatch
    let h4 = Harness()
    h4.backend.enqueueBehavior(.init(effectiveDeviceAfterApply: budsMic.deviceID))
    _ = h4.controller.startSession(gestureID: "mismatch", requestedUID: "builtin")
    h4.scheduler.runReady()
    expect(h4.backend.createdEngines[0].metrics.startCalls == 0, "Never calls start() on post-bind mismatch")
    if case .failed(_, let f, _)? = h4.events.withLock({ $0.last }) {
        expect(f.reason == .deviceMismatch, "Reports deviceMismatch")
    } else {
        expect(false, "Expected deviceMismatch")
    }
    h4.assertCleanTeardown()

    // 11e. Explicit built-in while Buds are system default binds built-in cleanly.
    let h5 = Harness()
    _ = h5.controller.startSession(gestureID: "explicit-builtin", requestedUID: "builtin")
    h5.scheduler.runReady()
    let eng5 = h5.backend.createdEngines[0]
    expect(eng5.metrics.applyDeviceCalls == [builtInMic.deviceID], "Applied explicit built-in deviceID")
    eng5.emitBuffer([0.1], format: widebandFormat)
    if case .finished(let r)? = h5.controller.stopSession(waitForTeardown: true) {
        expect(r.requestedTransport == .builtIn && r.actualTransport == .builtIn, "Reports built-in requested & actual transport")
    } else {
        expect(false, "Expected finished")
    }
    h5.assertCleanTeardown()

    // 11f. Post-rebuild device drift fails with deviceMismatch if re-apply doesn't stick.
    let h6 = Harness()
    _ = h6.controller.startSession(gestureID: "rebuild-drift", requestedUID: "builtin")
    h6.scheduler.runReady()
    let eng6 = h6.backend.createdEngines[0]
    eng6.emitBuffer([0.1, 0.2], format: widebandFormat)
    eng6.setEffectiveDevice(id: budsMic.deviceID, transport: .bluetooth)
    eng6.setApplyOverride(status: 0, effectiveDeviceAfterApply: budsMic.deviceID)
    eng6.emitConfigChange()
    h6.scheduler.advance(by: 0.15)
    if case .interrupted(_, let f, let count, let samples, _)? = h6.events.withLock({ $0.last }) {
        expect(f.reason == .deviceMismatch && count == 2 && samples == [0.1, 0.2], "Post-rebuild mismatch interrupts instead of silently capturing wrong mic")
    } else {
        expect(false, "Expected interrupted(.deviceMismatch), got \(String(describing: h6.events.withLock({ $0.last })))")
    }
    h6.assertCleanTeardown()
}

// 12. No system default device fails cleanly without opening engine.
do {
    let h = Harness()
    h.backend.configureDevices([("builtin", builtInMic)], defaultUID: nil)
    _ = h.controller.startSession(gestureID: "no-default", requestedUID: nil)
    h.scheduler.runReady()
    expect(h.backend.createdEngines.isEmpty, "No engine opened when system default missing")
    if case .failed(_, let f, _)? = h.events.withLock({ $0.last }) {
        expect(f.reason == .deviceUnavailable, "Reports deviceUnavailable")
    } else {
        expect(false, "Expected deviceUnavailable")
    }
}

// 13. Config change arriving during engine.start() is not lost.
do {
    let h = Harness()
    h.backend.enqueueBehavior(.init(startHook: { eng in
        eng.emitConfigChange()
    }))
    _ = h.controller.startSession(gestureID: "cfg-in-start", requestedUID: nil)
    h.scheduler.runReady()
    let eng = h.backend.createdEngines[0]
    // Simulate Bluetooth engine dying 5 ms after start returned (like macOS log 21:40:59.935-.970).
    eng.running = false
    h.scheduler.advance(by: 0.15)
    expect(eng.metrics.startCalls == 2, "Recovered after config change arrived during engine.start()")
    eng.emitBuffer([0.7], format: stdFormat)
    expect(h.controller.snapshot().phase == .listening, "Listening after recovery")
    _ = h.controller.stopSession(waitForTeardown: true)
    h.assertCleanTeardown()
}

// 14. Max duration caps samples and notifies once.
do {
    var cfg = AudioCaptureConfig()
    cfg.targetSampleRate = 100.0
    cfg.maxDurationSeconds = 0.05 // 5 samples
    let h = Harness(config: cfg)
    _ = h.controller.startSession(gestureID: "max-dur", requestedUID: nil)
    h.scheduler.runReady()
    let eng = h.backend.createdEngines[0]
    eng.emitBuffer([1, 2, 3], format: stdFormat)
    eng.emitBuffer([4, 5, 6, 7], format: stdFormat)
    eng.emitBuffer([8, 9], format: stdFormat)
    let out = h.controller.stopSession(waitForTeardown: true)
    if case .finished(let r)? = out {
        expect(r.frameCount == 5 && r.samples == [1, 2, 3, 4, 5], "Samples capped at max duration")
        expect(r.reachedMaxDuration, "reachedMaxDuration flag set")
    } else {
        expect(false, "Expected finished")
    }
    let maxEvents = h.events.withLock { $0.filter { if case .maxDurationReached = $0 { return true }; return false } }
    expect(maxEvents.count == 1, "maxDurationReached emitted once")
    h.assertCleanTeardown()
}

// 15. Diagnostics JSON omits raw UIDs, device names, and audio; encodes cleanly.
do {
    let h = Harness()
    _ = h.controller.startSession(gestureID: "diag-1", requestedUID: "builtin")
    h.scheduler.runReady()
    let eng = h.backend.createdEngines[0]
    eng.emitBuffer([0.12345, -0.54321], format: widebandFormat)
    if case .finished(let r)? = h.controller.stopSession(waitForTeardown: true) {
        let data = try JSONEncoder().encode(r.diagnostics)
        let json = String(decoding: data, as: UTF8.self)
        expect(!json.contains("builtin"), "Diagnostics must not include raw requested UID")
        expect(!json.contains("0.12345"), "Diagnostics must not include audio samples")
        expect(r.diagnostics.requestedTransport == .builtIn, "Diagnostics records requested transport")
        expect(r.diagnostics.actualTransport == .builtIn, "Diagnostics records actual transport")
        expect(r.diagnostics.frameCount == 2, "Diagnostics records frame count")
        expect(r.diagnostics.firstBufferAt != nil && r.diagnostics.stoppedAt != nil, "Diagnostics records timestamps")
    } else {
        expect(false, "Expected finished")
    }
    h.assertCleanTeardown()
}

// 16. Rapid stop (async teardown) then immediate start never overlaps engines.
do {
    let h = Harness()
    _ = h.controller.startSession(gestureID: "rapid-1", requestedUID: nil)
    h.scheduler.runReady()
    h.backend.createdEngines[0].emitBuffer([0.1], format: stdFormat)
    // Async teardown (does not wait).
    _ = h.controller.stopSession(waitForTeardown: false)
    // Immediate start before teardown task runs.
    _ = h.controller.startSession(gestureID: "rapid-2", requestedUID: "builtin")
    expect(h.backend.createdEngines.count == 1, "Session 2 waits for async teardown of session 1")
    h.scheduler.runReady()
    expect(h.backend.createdEngines.count == 2, "Session 2 opened after teardown finished")
    h.backend.createdEngines[1].emitBuffer([0.2], format: widebandFormat)
    _ = h.controller.stopSession(waitForTeardown: true)
    h.assertCleanTeardown()
}

// 17. Synchronous wrapper (legacy start() compatibility): returns once engine started, throws on deadline.
do {
    var cfg = AudioCaptureConfig()
    cfg.startDeadlineSeconds = 0.12
    let lifecycleQ = DispatchQueue(label: "test.sync.lifecycle")
    let deadlineQ = DispatchQueue(label: "test.sync.deadline")
    let backend = FakeAudioBackend()
    backend.configureDevices([("builtin", builtInMic), ("buds", budsMic)], defaultUID: "buds")
    let controller = AudioCaptureSessionController(
        backend: backend,
        config: cfg,
        clock: SystemAudioCaptureClock(),
        lifecycleScheduler: DispatchAudioCaptureScheduler(queue: lifecycleQ),
        deadlineScheduler: DispatchAudioCaptureScheduler(queue: deadlineQ),
        eventDispatcher: { $0() }
    )
    // 17a. Success returns once engine.start() returns, even before first buffer.
    try controller.startSynchronously(requestedUID: "builtin")
    expect(controller.isRecording(), "Sync start succeeded")
    expect(controller.snapshot().phase == .starting, "Still starting before buffer")
    backend.createdEngines[0].emitBuffer([0.3, 0.4], format: widebandFormat)
    expect(controller.stopCapture(waitForTeardown: true) == [0.3, 0.4], "stopCapture returns frames")

    // 17b. Hanging start() throws at deadline and cleans up later.
    let gate = DispatchSemaphore(value: 0)
    let cleaned = DispatchSemaphore(value: 0)
    backend.enqueueBehavior(.init(
        startHook: { _ in gate.wait() },
        stopHook: { _ in cleaned.signal() }
    ))
    var threwDeadline = false
    do {
        try controller.startSynchronously(requestedUID: nil)
    } catch let err as NSError {
        threwDeadline = err.domain == "HewnAudio" && err.localizedDescription.lowercased().contains("timed out")
    }
    expect(threwDeadline, "Sync start threw deadline error while backend blocked")
    gate.signal()
    expect(cleaned.wait(timeout: .now() + 1.0) == .success, "Late engine cleaned up after sync start threw")
    expect(backend.activeEngines == 0, "Zero active engines")
}

// 18. Deadline path never calls availableDevices() (even when blocked or stale), and caches suggestBuiltInMic.
do {
    let clock = FakeClock()
    let scheduler = FakeScheduler(clock: clock)
    let backend = FakeAudioBackend()
    backend.configureDevices([("builtin", builtInMic), ("buds", budsMic)], defaultUID: "buds")
    let events = Locked<[AudioCaptureEvent]>([])
    let controller = AudioCaptureSessionController(
        backend: backend,
        config: AudioCaptureConfig(),
        clock: clock,
        lifecycleScheduler: scheduler,
        deadlineScheduler: scheduler,
        eventDispatcher: { $0() }
    )
    controller.onSessionEvent = { ev in events.withLock { $0.append(ev) } }

    _ = controller.startSession(gestureID: "no-enum-deadline", requestedUID: nil)
    // Capture the deadline timer before advancing so we can also fire it as a stale callback later.
    let staleDeadline = scheduler.captureFirstPendingAction()
    scheduler.runReady()
    let callsAfterStart = backend.availableDevicesCalls
    expect(callsAfterStart == 1, "openAndStartEngine enumerated devices exactly once, got \(callsAfterStart)")

    // Any availableDevices() call from here on (e.g. from handleDeadline or stale callback) must fail/block.
    let blockedEnumAttempted = Locked(false)
    let blockGate = DispatchSemaphore(value: 0)
    backend.setAvailableDevicesHook {
        blockedEnumAttempted.withLock { $0 = true }
        _ = blockGate.wait(timeout: .now() + 0.25)
    }

    // Fire deadline on a background check with a short timeout so a blocking call would be caught fast.
    let deadlineDone = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        scheduler.advance(by: 5.0)
        deadlineDone.signal()
    }
    expect(deadlineDone.wait(timeout: .now() + 1.0) == .success, "Deadline completed without blocking")
    expect(!blockedEnumAttempted.withLock { $0 }, "handleDeadline must not call availableDevices()")
    expect(backend.availableDevicesCalls == callsAfterStart, "No extra availableDevices() call on deadline expiry")
    if case .failed(_, let failure, _)? = events.withLock({ $0.last }) {
        expect(failure.reason == .startDeadlineExpired, "Deadline reports startDeadlineExpired")
        expect(failure.suggestBuiltInMic, "Cached built-in hint preserved without re-enumerating devices")
    } else {
        expect(false, "Expected startDeadlineExpired failure")
    }

    // Fire the stale deadline callback directly while availableDevices() is blocked.
    staleDeadline?()
    expect(!blockedEnumAttempted.withLock { $0 }, "Stale deadline must not call availableDevices()")
    expect(backend.availableDevicesCalls == callsAfterStart, "Stale deadline caused zero device queries")
    blockGate.signal()
}

// 19. Blocked availableDevices() during openAndStartEngine does not defeat the startup deadline.
do {
    let lifecycleQ = DispatchQueue(label: "test.enum-hang.lifecycle")
    let deadlineQ = DispatchQueue(label: "test.enum-hang.deadline")
    var cfg = AudioCaptureConfig()
    cfg.startDeadlineSeconds = 0.12
    let backend = FakeAudioBackend()
    backend.configureDevices([("builtin", builtInMic), ("buds", budsMic)], defaultUID: "buds")

    let enumEntered = DispatchSemaphore(value: 0)
    let enumGate = DispatchSemaphore(value: 0)
    let enumCalls = Locked(0)
    backend.setAvailableDevicesHook {
        let count = enumCalls.withLock { n -> Int in
            n += 1
            return n
        }
        if count == 1 {
            enumEntered.signal()
            enumGate.wait()
        }
    }

    let controller = AudioCaptureSessionController(
        backend: backend,
        config: cfg,
        clock: SystemAudioCaptureClock(),
        lifecycleScheduler: DispatchAudioCaptureScheduler(queue: lifecycleQ),
        deadlineScheduler: DispatchAudioCaptureScheduler(queue: deadlineQ),
        eventDispatcher: { $0() }
    )
    let s1Failed = DispatchSemaphore(value: 0)
    let s1Failure = Locked<AudioCaptureFailure?>(nil)
    controller.onSessionEvent = { ev in
        if case .failed(let id, let f, _) = ev, id == 1 {
            s1Failure.withLock { $0 = f }
            s1Failed.signal()
        }
    }

    _ = controller.startSession(gestureID: "enum-hang-1", requestedUID: nil)
    expect(enumEntered.wait(timeout: .now() + 1.0) == .success, "Session 1 blocked inside availableDevices()")
    expect(s1Failed.wait(timeout: .now() + 1.0) == .success, "Deadline fired while availableDevices() was blocked")
    expect(enumCalls.withLock { $0 } == 1, "Deadline did not trigger a second blocked availableDevices() call")
    expect(s1Failure.withLock { $0 }?.reason == .startDeadlineExpired, "Reported startDeadlineExpired")
    expect(s1Failure.withLock { $0 }?.suggestBuiltInMic == false, "No unverified built-in hint before enumeration completed")

    // Start session 2 while session 1 is still stuck in enumeration; no engine may be created yet.
    let s2 = controller.startSession(gestureID: "enum-hang-2", requestedUID: "builtin")
    usleep(30_000)
    expect(backend.createdEngines.isEmpty, "Session 2 waited without creating an engine while session 1 was stuck")

    // Unblock session 1 enumeration; session 1 must abort without creating an engine, then session 2 starts.
    enumGate.signal()
    var s2Started = false
    for _ in 0..<100 {
        if backend.createdEngines.count == 1 && backend.createdEngines[0].running {
            s2Started = true
            break
        }
        usleep(10_000)
    }
    expect(s2Started, "Session 2 started cleanly after session 1 enumeration returned")
    expect(enumCalls.withLock { $0 } == 2, "Only one enumeration per session")
    backend.createdEngines[0].emitBuffer([0.4, 0.5], format: widebandFormat)
    if case .finished(let r)? = controller.stopSession(waitForTeardown: true) {
        expect(r.sessionID == s2.sessionID && r.actualTransport == .builtIn, "Session 2 succeeded cleanly")
    } else {
        expect(false, "Expected session 2 finished")
    }
    expect(backend.activeEngines == 0, "Zero active engines")
}

// MARK: - Bluetooth default, rebuild budget, listening cue, silent recordings

private let usbMic = AudioResolvedDevice(deviceID: 40, transport: .usb, hasInputChannels: true, isDefaultInput: false, standIn: .external)
private let fakeBuiltIn = AudioResolvedDevice(
    deviceID: 50, transport: .builtIn, hasInputChannels: true, isDefaultInput: false,
    standIn: .classify(uid: "com.vendor.BuiltInDriver", transport: .builtIn)
)
private let jackInput = AudioResolvedDevice(
    deviceID: 60, transport: .builtIn, hasInputChannels: true, isDefaultInput: false,
    standIn: .classify(uid: "BuiltInHeadphoneInputDevice", transport: .builtIn)
)

private func firstBufferCount(_ h: Harness) -> Int {
    h.events.withLock { $0.filter { if case .firstBuffer = $0 { return true }; return false }.count }
}

// 20. Device classification.
do {
    typealias C = AudioStandInClass
    expect(C.classify(uid: "BuiltInMicrophoneDevice", transport: .builtIn) == .appleBuiltIn, "Apple silicon built-in mic")
    expect(C.classify(uid: "AppleHDAEngineInput:1B,0,1,0:1", transport: .builtIn) == .appleBuiltIn, "Intel built-in mic")
    expect(C.classify(uid: "AppleHDAEngineInput:1B,0,1,0:1", transport: .builtIn, isJackInput: true) == .ineligible, "Intel jack input excluded")
    expect(jackInput.standIn == .ineligible, "Headphone jack input excluded")
    expect(fakeBuiltIn.standIn == .ineligible, "Third-party driver claiming built-in excluded")
    expect(C.classify(uid: "BuiltInMicrophoneDevice", transport: .virtual) == .ineligible, "Apple UID alone is not enough")
    expect(C.classify(uid: "usb", transport: .usb) == .external, "USB mic is external")
    expect(C.classify(uid: "tb", transport: .other, isWiredExternal: true) == .external, "Thunderbolt mic is external")
    for t in [AudioInputTransport.bluetooth, .aggregate, .virtual, .other, .unknown, .systemDefault] {
        expect(C.classify(uid: "x", transport: t) == .ineligible, "\(t) is never a stand-in")
    }
}

// 21. Which microphone records for a Bluetooth system default.
do {
    func deviceUsed(
        _ devices: [(uid: String, device: AudioResolvedDevice)],
        defaultUID: String = "buds",
        requested: String? = nil,
        avoid: Bool = true,
        lidClosed: Bool = false,
        _ label: String
    ) -> UInt32? {
        let h = Harness()
        h.backend.configureDevices(devices, defaultUID: defaultUID)
        h.backend.setLidClosed(lidClosed)
        _ = h.controller.startSession(gestureID: "pick", requestedUID: requested, avoidBluetoothDefault: avoid)
        h.scheduler.runReady()
        expect(h.backend.availableDevicesCalls == 1, "\(label): devices enumerated once")
        guard let eng = h.backend.createdEngines.first else { return nil }
        let used = eng.effectiveInputDeviceID()
        eng.emitBuffer([0.1], format: stdFormat)
        if case .finished(let r)? = h.controller.stopSession(waitForTeardown: true) {
            if requested == nil {
                expect(r.requestedTransport == .systemDefault, "\(label): request stays system default")
            }
        } else {
            expect(false, "\(label): expected finished")
        }
        h.assertCleanTeardown()
        return used
    }
    let buds = (uid: "buds", device: budsMic), builtIn = (uid: "builtin", device: builtInMic)
    let usb = (uid: "usb", device: usbMic)
    let aggregate = (uid: "agg", device: AudioResolvedDevice(deviceID: 70, transport: .aggregate, hasInputChannels: true, isDefaultInput: false))
    let virtual = (uid: "virt", device: AudioResolvedDevice(deviceID: 71, transport: .virtual, hasInputChannels: true, isDefaultInput: false))
    let fakes = [(uid: "fake", device: fakeBuiltIn), (uid: "jack", device: jackInput), aggregate, virtual, (uid: "out", device: outputOnly)]

    expect(deviceUsed([buds, builtIn, usb], "lid open") == builtInMic.deviceID, "Lid open: built-in replaces Bluetooth")
    expect(deviceUsed([buds, builtIn, usb], lidClosed: true, "lid closed + USB") == usbMic.deviceID, "Lid closed: USB replaces Bluetooth")
    expect(deviceUsed([buds, builtIn], lidClosed: true, "lid closed") == budsMic.deviceID, "Lid closed with no other mic keeps Bluetooth")
    expect(deviceUsed([buds], "sole input") == budsMic.deviceID, "Sole Bluetooth input is kept")
    expect(deviceUsed([buds] + fakes, "fakes only") == budsMic.deviceID, "Fake, jack, virtual, aggregate and output-only devices never replace Bluetooth")
    expect(deviceUsed([buds, usb] + fakes, "fakes + USB") == usbMic.deviceID, "USB is chosen over fake built-in devices")
    expect(deviceUsed([buds, builtIn], requested: "buds", "pinned") == budsMic.deviceID, "Pinned Bluetooth is kept")
    expect(deviceUsed([buds, builtIn], avoid: false, "setting off") == budsMic.deviceID, "Setting off follows System default")
    expect(deviceUsed([buds, builtIn, usb], defaultUID: "usb", "USB default") == usbMic.deviceID, "Non-Bluetooth default is unchanged")
}

// 22. A stand-in that cannot start falls back to the Bluetooth default.
do {
    let failures: [(String, FakeAudioBackend.Behavior)] = [
        ("cannot be selected", .init(applyStatus: -50)),
        ("does not stay selected", .init(effectiveDeviceAfterApply: budsMic.deviceID)),
        ("does not start", .init(startError: NSError(domain: "HewnAudio", code: 5)))
    ]
    for (label, behavior) in failures {
        let h = Harness()
        h.backend.enqueueBehavior(behavior)
        _ = h.controller.startSession(gestureID: "fallback", requestedUID: nil, avoidBluetoothDefault: true)
        h.scheduler.runReady()
        h.scheduler.advance(by: 0.5)
        expect(h.backend.createdEngines.count == 2, "Stand-in that \(label): one fallback engine")
        guard let eng = h.backend.createdEngines.last else { continue }
        expect(eng.effectiveInputDeviceID() == budsMic.deviceID, "Stand-in that \(label): falls back to Bluetooth")
        eng.emitBuffer([0.3], format: stdFormat)
        if case .finished(let r)? = h.controller.stopSession(waitForTeardown: true) {
            expect(r.actualTransport == .bluetooth && r.samples == [0.3], "Stand-in that \(label): Bluetooth recorded")
        } else {
            expect(false, "Stand-in that \(label): expected finished")
        }
        h.assertCleanTeardown()
    }
}

// 23. A Bluetooth connect burst needs more than 2 rebuilds and still succeeds.
do {
    let h = Harness()
    _ = h.controller.startSession(gestureID: "burst", requestedUID: nil)
    h.scheduler.runReady()
    let eng = h.backend.createdEngines[0]
    for i in 0..<8 {
        eng.setFormat(i.isMultiple(of: 2) ? widebandFormat : stdFormat)
        eng.emitConfigChange()
        h.scheduler.advance(by: 0.2)
    }
    expect(eng.metrics.startCalls == 9, "Eight rebuilds ran, got \(eng.metrics.startCalls - 1)")
    eng.emitBuffer([0.5], format: stdFormat)
    if case .finished(let r)? = h.controller.stopSession(waitForTeardown: true) {
        expect(r.samples == [0.5] && r.diagnostics.retryCount == 8, "Burst recorded after 8 rebuilds")
    } else {
        expect(false, "Expected finished after burst")
    }
    h.assertCleanTeardown()
}

// A headset switches profiles on start and reverts on stop. Each rebuild
// therefore installs exactly the same stale format and never sees a buffer.
do {
    let h = Harness()
    h.backend.enqueueBehavior(.init(
        format: widebandFormat,
        startHook: { engine in
            engine.setFormat(AudioStreamSpec(sampleRate: 16_000, channelCount: 1))
            engine.emitConfigChange()
        },
        stopHook: { engine in
            engine.setFormat(AudioStreamSpec(sampleRate: 48_000, channelCount: 1))
        }
    ))
    _ = h.controller.startSession(gestureID: "profile-loop", requestedUID: nil)
    h.scheduler.runReady()
    let engine = h.backend.createdEngines[0]
    h.scheduler.advance(by: 5.1)
    expect(engine.metrics.startCalls == 3, "Stop a repeated no-audio profile loop after two retries, got \(engine.metrics.startCalls) starts")
    if case .failed(_, let failure, _)? = h.events.withLock({ $0.last }) {
        expect(failure.reason == .retriesExhausted, "Report a repeated route failure")
    } else {
        expect(false, "Expected profile-loop failure")
    }
    h.assertCleanTeardown()
}

// The default aggregate takes over after the pin. Running state can change
// between resets and a few buffers may get through before the next reset.
for receivedAudio in [false, true] {
    let h = Harness()
    _ = h.controller.startSession(gestureID: "aggregate-reset", requestedUID: nil, avoidBluetoothDefault: true)
    h.scheduler.runReady()
    let engine = h.backend.createdEngines[0]
    for index in 0..<3 {
        if receivedAudio { engine.emitBuffer([0.5], format: stdFormat) }
        engine.running = index != 1
        engine.setEffectiveDevice(id: 999, transport: .aggregate)
        engine.emitConfigChange()
        h.scheduler.advance(by: 0.2)
    }
    expect(h.backend.createdEngines.count == 1, "Repeated resets must not open the Bluetooth default")
    expect(engine.metrics.startCalls == 3, "Stop re-pinning after two unsuccessful recoveries")
    switch h.events.withLock({ $0.last }) {
    case .interrupted(_, let f, let count, _, let d) where receivedAudio:
        expect(f.reason == .deviceMismatch && count == 3 && d.lastRouteIssue == "deviceMismatch", "Keep partial samples after input drift")
    case .failed(_, let f, let d) where !receivedAudio:
        expect(f.reason == .deviceMismatch && d.lastRouteIssue == "deviceMismatch", "Report route drift before audio")
    default:
        expect(false, "Expected a terminal event for repeated aggregate resets")
    }
    h.assertCleanTeardown()
}

// Connecting a headset can change the default input while recording.
for skip in [true, false] {
    let h = Harness()
    h.backend.configureDevices([("builtin", builtInMic)], defaultUID: "builtin")
    _ = h.controller.startSession(gestureID: "connect", requestedUID: nil, avoidBluetoothDefault: skip)
    h.scheduler.runReady()
    let engine = h.backend.createdEngines[0]
    engine.emitBuffer([0.4], format: stdFormat)
    h.backend.configureDevices([("builtin", builtInMic), ("buds", budsMic)], defaultUID: "buds")
    engine.setEffectiveDevice(id: budsMic.deviceID, transport: .bluetooth)
    engine.emitConfigChange()
    h.scheduler.advance(by: 0.2)
    expect(engine.effectiveInputDeviceID() == (skip ? builtInMic.deviceID : budsMic.deviceID),
           "Respect Bluetooth preference when default changes during capture")
    engine.emitBuffer([0.6], format: stdFormat)
    if case .finished(let result)? = h.controller.stopSession(waitForTeardown: true) {
        expect(result.samples == [0.4, 0.6], "Retain audio across the default change")
    } else {
        expect(false, "Expected a complete recording after the default changed")
    }
    h.assertCleanTeardown()
}

do {
    let h = Harness()
    let devices = [("builtin", builtInMic), ("usb", usbMic), ("buds", budsMic)]
    h.backend.configureDevices(devices, defaultUID: "usb")
    _ = h.controller.startSession(gestureID: "keep-usb", requestedUID: nil, avoidBluetoothDefault: true)
    h.scheduler.runReady()
    let engine = h.backend.createdEngines[0]
    engine.emitBuffer([0.4], format: stdFormat)
    h.backend.configureDevices(devices, defaultUID: "buds")
    engine.setEffectiveDevice(id: budsMic.deviceID, transport: .bluetooth)
    engine.emitConfigChange()
    h.scheduler.advance(by: 0.2)
    expect(engine.effectiveInputDeviceID() == usbMic.deviceID, "Keep the active USB mic instead of preferring built-in")
    engine.emitBuffer([0.5], format: stdFormat)
    engine.setFormat(widebandFormat)
    engine.emitConfigChange()
    h.scheduler.advance(by: 2.5)
    let recovering = h.controller.snapshot()
    expect(recovering.phase == .recovering && recovering.recommendedWatchdogTimeout == 5,
           "A slow format change keeps the recovery budget past the listening watchdog")
    engine.emitBuffer([0.6], format: widebandFormat)
    expect(h.controller.snapshot().phase == .listening, "Audio resumes after a slow format change")
    _ = h.controller.stopSession(waitForTeardown: true)
    h.assertCleanTeardown()
}

// 23b. A Bluetooth link that fails to start for 1.5 s is retried until it connects.
do {
    let h = Harness()
    h.backend.setDefaultBehavior(.init(startError: NSError(domain: "HewnAudio", code: 5)))
    _ = h.controller.startSession(gestureID: "slow-link", requestedUID: nil)
    h.scheduler.runReady()
    h.scheduler.advance(by: 1.5)
    let eng = h.backend.createdEngines[0]
    expect(h.controller.snapshot().phase == .starting, "Still retrying at 1.5 s")
    eng.setStartError(nil)
    h.scheduler.advance(by: 0.2)
    eng.emitBuffer([0.5], format: stdFormat)
    expect(h.controller.snapshot().phase == .listening, "Slow Bluetooth link recovered")
    _ = h.controller.stopSession(waitForTeardown: true)
    h.assertCleanTeardown()
}

// 23c. The budget is bounded: by the deadline, and by the rebuild limit.
do {
    // Dropping after every buffer must not renew the recovery deadline.
    let h = Harness()
    _ = h.controller.startSession(gestureID: "flap", requestedUID: nil)
    h.scheduler.runReady()
    let eng = h.backend.createdEngines[0]
    eng.emitBuffer([0.1], format: stdFormat)
    let startedAt = h.clock.now()
    while h.controller.isRecording(), h.clock.now() - startedAt < 20 {
        eng.running = false
        eng.emitConfigChange()
        h.scheduler.advance(by: 0.5)
        eng.emitBuffer([0.1], format: stdFormat)
    }
    let elapsed = h.clock.now() - startedAt
    expect(elapsed >= 4.5 && elapsed <= 6.0, "Flapping route ends near the 5 s recovery deadline, got \(elapsed)")
    if case .interrupted(_, _, let count, _, _)? = h.events.withLock({ $0.last }) {
        expect(count > 1, "Flapping route keeps partial audio")
    } else {
        expect(false, "Expected interrupted")
    }
    h.assertCleanTeardown()

    var cfg = AudioCaptureConfig()
    cfg.maxRouteRebuilds = 4
    let limited = Harness(config: cfg)
    _ = limited.controller.startSession(gestureID: "limit", requestedUID: nil)
    limited.scheduler.runReady()
    let eng2 = limited.backend.createdEngines[0]
    for _ in 0..<6 {
        eng2.running = false
        eng2.emitConfigChange()
        limited.scheduler.advance(by: 0.2)
    }
    expect(eng2.metrics.startCalls == 5, "Rebuild limit stops a tight loop")
    if case .failed(_, let f, _)? = limited.events.withLock({ $0.last }) {
        expect(f.reason == .retriesExhausted, "Rebuild limit reports retriesExhausted")
    } else {
        expect(false, "Expected failed at rebuild limit")
    }
    limited.assertCleanTeardown()
}

// 24. The listening cue.
do {
    let zeros = [Float](repeating: 0, count: 160)
    // Bluetooth: waits for sound.
    let bt = Harness()
    _ = bt.controller.startSession(gestureID: "cue-bt", requestedUID: nil)
    bt.scheduler.runReady()
    let eng = bt.backend.createdEngines[0]
    let t0 = bt.clock.now()
    eng.emitBuffer(zeros, format: stdFormat)
    bt.scheduler.advance(by: 0.3)
    eng.emitBuffer(zeros, format: stdFormat)
    expect(firstBufferCount(bt) == 0, "Bluetooth zeros do not report listening")
    expect(bt.controller.snapshot().hasReceivedBuffer, "Zeros still count as buffers for the watchdog")
    eng.emitBuffer([0, 0.2], format: stdFormat)
    expect(firstBufferCount(bt) == 1, "First non-zero sample reports listening")
    bt.scheduler.advance(by: 1.0)
    expect(firstBufferCount(bt) == 1, "Silence cap does not report twice")
    if case .finished(let r)? = bt.controller.stopSession(waitForTeardown: true) {
        expect(r.hasNonZeroAudio && !r.suggestBuiltInMic, "Speech after zeros is not a silent recording")
        expect(r.diagnostics.firstBufferAt == t0, "First buffer time is the zeros")
        expect(abs((r.diagnostics.firstNonZeroAt ?? 0) - (t0 + 0.3)) < 1e-6, "First non-zero time is separate")
    } else {
        expect(false, "Expected finished")
    }
    bt.assertCleanTeardown()

    // Bluetooth: the cap reports without another buffer.
    let capped = Harness()
    _ = capped.controller.startSession(gestureID: "cue-cap", requestedUID: nil)
    capped.scheduler.runReady()
    capped.backend.createdEngines[0].emitBuffer(zeros, format: stdFormat)
    capped.scheduler.advance(by: 0.59)
    expect(firstBufferCount(capped) == 0, "Still waiting before the cap")
    capped.scheduler.advance(by: 0.02)
    expect(firstBufferCount(capped) == 1, "Cap reports listening")
    _ = capped.controller.stopSession(waitForTeardown: true)
    capped.assertCleanTeardown()

    // Bluetooth: the cap expires during a rebuild, so the next buffer reports.
    let rebuilding = Harness()
    _ = rebuilding.controller.startSession(gestureID: "cue-rebuild", requestedUID: nil)
    rebuilding.scheduler.runReady()
    let eng3 = rebuilding.backend.createdEngines[0]
    eng3.emitBuffer(zeros, format: stdFormat)
    eng3.running = false
    eng3.emitConfigChange()
    rebuilding.scheduler.advance(by: 0.7)
    expect(firstBufferCount(rebuilding) == 0, "Never reports listening during a rebuild")
    eng3.emitBuffer(zeros, format: stdFormat)
    expect(firstBufferCount(rebuilding) == 1, "Reports with the first buffer after the rebuild")
    _ = rebuilding.controller.stopSession(waitForTeardown: true)
    rebuilding.assertCleanTeardown()

    // Release before the cue: no late report.
    let released = Harness()
    _ = released.controller.startSession(gestureID: "cue-release", requestedUID: nil)
    released.scheduler.runReady()
    released.backend.createdEngines[0].emitBuffer(zeros, format: stdFormat)
    _ = released.controller.stopSession(waitForTeardown: true)
    released.scheduler.advance(by: 2.0)
    expect(firstBufferCount(released) == 0, "Cap does not fire after release")
    released.assertCleanTeardown()

    // Built-in: no wait, even for zeros.
    let builtIn = Harness()
    _ = builtIn.controller.startSession(gestureID: "cue-builtin", requestedUID: nil, avoidBluetoothDefault: true)
    builtIn.scheduler.runReady()
    let before = builtIn.clock.now()
    builtIn.backend.createdEngines[0].emitBuffer(zeros, format: stdFormat)
    expect(firstBufferCount(builtIn) == 1 && builtIn.clock.now() == before, "Built-in reports with the first buffer")
    _ = builtIn.controller.stopSession(waitForTeardown: true)
    builtIn.assertCleanTeardown()
}

// 25. All-silent recordings.
do {
    func silentResult(requested: String?, lidClosed: Bool = false) -> AudioCaptureResult? {
        let h = Harness()
        h.backend.setLidClosed(lidClosed)
        _ = h.controller.startSession(gestureID: "silent", requestedUID: requested)
        h.scheduler.runReady()
        h.backend.createdEngines[0].emitBuffer([Float](repeating: 0, count: 1600), format: stdFormat)
        guard case .finished(let r)? = h.controller.stopSession(waitForTeardown: true) else { return nil }
        h.assertCleanTeardown()
        return r
    }
    let bt = silentResult(requested: nil)
    expect(bt?.hasUsableAudio == true && bt?.hasNonZeroAudio == false, "All-zero recording is flagged")
    expect(bt?.diagnostics.firstNonZeroAt == nil, "All-zero recording has no first sound time")
    expect(bt?.suggestBuiltInMic == true, "Silent Bluetooth suggests the built-in mic")
    expect(bt?.missingAudioMessage.contains("muted") == true && bt?.missingAudioMessage.contains("built-in") == true, "Hint names mute and built-in mic")
    let closed = silentResult(requested: nil, lidClosed: true)
    expect(closed?.suggestBuiltInMic == false && closed?.missingAudioMessage.contains("another microphone") == true, "Closed lid never suggests the built-in mic")
    let builtIn = silentResult(requested: "builtin")
    expect(builtIn?.suggestBuiltInMic == false && builtIn?.missingAudioMessage.contains("muted") == true, "Silent built-in mic does not suggest itself")
}

// MARK: - Unpinned default behind AVAudioEngine's private aggregate

private let builtInDefault = AudioResolvedDevice(
    deviceID: 10, transport: .builtIn, hasInputChannels: true, isDefaultInput: true,
    standIn: .classify(uid: "BuiltInMicrophoneDevice", transport: .builtIn)
)
private let usbDefault = AudioResolvedDevice(deviceID: 40, transport: .usb, hasInputChannels: true, isDefaultInput: true, standIn: .external)
private let startError = NSError(domain: "HewnAudio", code: 5)

// 26. Policies use the real default microphone, not the aggregate that the engine reports.
do {
    let zeros = [Float](repeating: 0, count: 160)

    // 26a. Listening cue.
    let cue = Harness()
    cue.backend.setDefaultBehavior(.init(reportsAggregate: true))
    _ = cue.controller.startSession(gestureID: "agg-cue", requestedUID: nil)
    cue.scheduler.runReady()
    let cueEngine = cue.backend.createdEngines[0]
    expect(cueEngine.effectiveInputTransport() == .aggregate, "Fake engine reports its private aggregate")
    cueEngine.emitBuffer(zeros, format: stdFormat)
    cue.scheduler.advance(by: 0.59)
    expect(firstBufferCount(cue) == 0, "Aggregate over Bluetooth waits for sound")
    cue.scheduler.advance(by: 0.02)
    expect(firstBufferCount(cue) == 1, "Aggregate over Bluetooth reports at the cap")
    if case .finished(let r)? = cue.controller.stopSession(waitForTeardown: true) {
        expect(r.actualTransport == .bluetooth, "Result names the real transport")
        expect(r.suggestBuiltInMic, "Silent aggregate over Bluetooth suggests the built-in mic")
    } else {
        expect(false, "Expected finished")
    }
    cue.assertCleanTeardown()

    // 26b. Slow Bluetooth link.
    let slow = Harness()
    slow.backend.setDefaultBehavior(.init(startError: startError, reportsAggregate: true))
    _ = slow.controller.startSession(gestureID: "agg-slow", requestedUID: nil)
    slow.scheduler.runReady()
    slow.scheduler.advance(by: 2.0)
    expect(slow.controller.snapshot().phase == .starting, "Aggregate over Bluetooth still retries at 2 s")
    slow.backend.createdEngines[0].setStartError(nil)
    slow.scheduler.advance(by: 0.2)
    slow.backend.createdEngines[0].emitBuffer([0.5], format: stdFormat)
    expect(slow.controller.snapshot().phase == .listening, "Aggregate over slow Bluetooth connects")
    _ = slow.controller.stopSession(waitForTeardown: true)
    slow.assertCleanTeardown()

    // 26c. Muted built-in default.
    let muted = Harness()
    muted.backend.configureDevices([("builtin", builtInDefault)], defaultUID: "builtin")
    muted.backend.setDefaultBehavior(.init(reportsAggregate: true))
    _ = muted.controller.startSession(gestureID: "agg-muted", requestedUID: nil)
    muted.scheduler.runReady()
    muted.backend.createdEngines[0].emitBuffer(zeros, format: stdFormat)
    expect(firstBufferCount(muted) == 1, "Aggregate over built-in reports at once")
    if case .finished(let r)? = muted.controller.stopSession(waitForTeardown: true) {
        expect(r.actualTransport == .builtIn && !r.suggestBuiltInMic, "Muted built-in does not suggest itself")
        expect(!r.missingAudioMessage.contains("built-in"), "Muted built-in hint does not say to switch to it")
    } else {
        expect(false, "Expected finished")
    }
    muted.assertCleanTeardown()

    // 26d. The default becomes Bluetooth while recording, and is briefly missing.
    let moved = Harness()
    moved.backend.configureDevices([("builtin", builtInDefault), ("buds", budsMic)], defaultUID: "builtin")
    moved.backend.setDefaultBehavior(.init(reportsAggregate: true))
    _ = moved.controller.startSession(gestureID: "agg-moved", requestedUID: nil)
    moved.scheduler.runReady()
    let movedEngine = moved.backend.createdEngines[0]
    movedEngine.emitBuffer([0.1], format: stdFormat)
    moved.backend.configureDevices([("builtin", builtInDefault), ("buds", budsMic)], defaultUID: "buds")
    movedEngine.setFormat(widebandFormat)
    movedEngine.emitConfigChange()
    moved.scheduler.advance(by: 0.2)
    expect(moved.controller.snapshot().actualTransport == .bluetooth, "A new default is noticed on rebuild")
    moved.backend.configureDevices([("builtin", builtInDefault)], defaultUID: nil)
    movedEngine.emitConfigChange()
    moved.scheduler.advance(by: 0.2)
    expect(moved.controller.snapshot().actualTransport == .bluetooth, "A missing default keeps the last known one")
    _ = moved.controller.stopSession(waitForTeardown: true)
    moved.assertCleanTeardown()
}

// 27. Two slow recoveries less than 3 s of steady audio apart both succeed.
for gap in [4.0, 4.5, 4.9] {
    let h = Harness()
    _ = h.controller.startSession(gestureID: "two-recoveries", requestedUID: nil)
    h.scheduler.runReady()
    let eng = h.backend.createdEngines[0]
    eng.emitBuffer([0.1], format: stdFormat)
    for round in 0..<2 {
        let startedAt = h.clock.now()
        eng.running = false
        eng.setStartError(startError)
        eng.emitConfigChange()
        h.scheduler.advance(by: 2.0)
        expect(h.controller.snapshot().phase == .recovering, "gap \(gap) round \(round): still recovering at 2 s")
        eng.setStartError(nil)
        h.scheduler.advance(by: 0.2)
        eng.emitBuffer([0.2], format: stdFormat)
        expect(h.controller.snapshot().phase == .listening, "gap \(gap) round \(round): recovered")
        if round == 0 { h.scheduler.advance(by: gap - (h.clock.now() - startedAt)) }
    }
    h.scheduler.advance(by: 6.0)
    if case .finished(let r)? = h.controller.stopSession(waitForTeardown: true) {
        expect(r.samples == [0.1, 0.2, 0.2], "gap \(gap): nothing lost, no late deadline")
    } else {
        expect(false, "gap \(gap): expected finished")
    }
    h.assertCleanTeardown()
}

// 28. A stand-in that starts but sends nothing falls back to Bluetooth.
do {
    let h = Harness()
    _ = h.controller.startSession(gestureID: "mute-stand-in", requestedUID: nil, avoidBluetoothDefault: true)
    h.scheduler.runReady()
    h.scheduler.advance(by: 1.4)
    let standIn = h.backend.createdEngines[0]
    let lateTap = standIn.captureBufferHandler()
    expect(h.backend.createdEngines.count == 1, "Stand-in gets 1.5 s for its first buffer")
    h.scheduler.advance(by: 0.2)
    expect(h.backend.createdEngines.count == 2, "Then the Bluetooth default starts")
    [Float](repeating: 0.9, count: 2).withUnsafeBufferPointer { lateTap?($0, stdFormat) }
    expect(h.controller.snapshot().frameCount == 0, "A late stand-in buffer is dropped")
    let eng = h.backend.createdEngines[1]
    expect(eng.running && eng.effectiveInputDeviceID() == budsMic.deviceID, "Bluetooth is recording")
    eng.emitBuffer([0.3], format: stdFormat)
    h.scheduler.advance(by: 6.0)
    if case .finished(let r)? = h.controller.stopSession(waitForTeardown: true) {
        expect(r.samples == [0.3] && !r.skippedBluetoothDefault, "Fallback recorded and is not a skipped Bluetooth mic")
    } else {
        expect(false, "Expected finished after fallback")
    }
    h.assertCleanTeardown()

    // Route changes during that time do not extend it.
    let busy = Harness()
    _ = busy.controller.startSession(gestureID: "busy-stand-in", requestedUID: nil, avoidBluetoothDefault: true)
    busy.scheduler.runReady()
    for _ in 0..<10 where busy.backend.createdEngines.count == 1 {
        busy.backend.createdEngines[0].running = false
        busy.backend.createdEngines[0].emitConfigChange()
        busy.scheduler.advance(by: 0.2)
    }
    expect(busy.backend.createdEngines.count == 2, "Rebuilds do not renew the stand-in timeout")
    _ = busy.controller.stopSession(waitForTeardown: true)
    busy.assertCleanTeardown()

    // A stand-in that works is left alone.
    let ok = Harness()
    _ = ok.controller.startSession(gestureID: "ok-stand-in", requestedUID: nil, avoidBluetoothDefault: true)
    ok.scheduler.runReady()
    ok.backend.createdEngines[0].emitBuffer([Float](repeating: 0, count: 160), format: stdFormat)
    ok.scheduler.advance(by: 3.0)
    expect(ok.backend.createdEngines.count == 1, "Working stand-in is not replaced")
    if case .finished(let r)? = ok.controller.stopSession(waitForTeardown: true) {
        expect(r.skippedBluetoothDefault && r.missingAudioMessage.contains("skipped your Bluetooth microphone"), "Silent stand-in hint says Bluetooth was skipped")
    } else {
        expect(false, "Expected finished")
    }
    ok.assertCleanTeardown()
}

// 29. One harmless route change does not slow down a USB microphone's failure.
do {
    // The change arrives while the failing start is still running.
    let h = Harness()
    h.backend.configureDevices([("usb", usbDefault)], defaultUID: "usb")
    let isFirst = Locked(true)
    h.backend.setDefaultBehavior(.init(startError: startError, startHook: { eng in
        if isFirst.withLock({ first in defer { first = false }; return first }) { eng.emitConfigChange() }
    }, reportsAggregate: true))
    let t0 = h.clock.now()
    _ = h.controller.startSession(gestureID: "usb-one-change", requestedUID: nil)
    h.scheduler.runReady()
    while h.controller.isRecording(), h.clock.now() - t0 < 10 { h.scheduler.advance(by: 0.05) }
    expect(h.clock.now() - t0 < 1.3, "USB failure is reported in about 1 s, got \(h.clock.now() - t0)")
    if case .failed(_, let f, let d)? = h.events.withLock({ $0.last }) {
        expect(f.reason == .retriesExhausted && d.retryCount <= 6, "USB failure uses few retries, got \(d.retryCount)")
    } else {
        expect(false, "Expected failed")
    }
    h.assertCleanTeardown()
}

print("AudioRecorderSessionTests: \(Tally.passed) passed, \(Tally.failed) failed")
if Tally.failed > 0 {
    exit(1)
}
