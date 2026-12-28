import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation
import os

// Microphone capture for routes with a Bluetooth device in them.
//
// `AVAudioEngine` joins the default input and output into one device, so a headset changing between
// music and call quality stops the engine, and restarting the engine can change the headset again.
// The Audio HAL unit here opens the microphone alone and never touches the output.

/// Chooses the engine for the current route. Without Bluetooth it uses the standard engine, so the
/// built-in microphone starts exactly as before.
enum CaptureRoutePolicy {
    /// The default input counts even when another microphone is selected, because `AVAudioEngine`
    /// attaches to it before the selection applies.
    static func needsInputOnly(
        selectedInput: AudioInputTransport?,
        defaultInput: AudioInputTransport?,
        defaultOutput: AudioInputTransport?
    ) -> Bool {
        [selectedInput, defaultInput, defaultOutput].contains(.bluetooth)
    }
}

/// Holds the engine for one session and picks it when the selected microphone is known. A headset
/// that connects during a recording moves the session to input-only capture at the next rebuild. The
/// session never moves back. Used from the session's lifecycle queue.
final class RoutedCaptureEngine: AudioCaptureEngine, @unchecked Sendable {
    typealias Factory = @Sendable () -> any AudioCaptureEngine

    private let makeStandard: Factory
    private let makeInputOnly: Factory
    private let needsInputOnly: @Sendable (_ selectedDeviceID: UInt32?) -> Bool

    private let lock = NSRecursiveLock()
    private var current: (any AudioCaptureEngine)?
    private var isInputOnly = false
    private var shouldCheckRoute = false
    private var selectedDeviceID: UInt32?
    private var changeHandler: (@Sendable () -> Void)?

    init(
        makeStandard: @escaping Factory,
        makeInputOnly: @escaping Factory,
        needsInputOnly: @escaping @Sendable (_ selectedDeviceID: UInt32?) -> Bool
    ) {
        self.makeStandard = makeStandard
        self.makeInputOnly = makeInputOnly
        self.needsInputOnly = needsInputOnly
    }

    private func engine() -> any AudioCaptureEngine {
        lock.lock()
        defer { lock.unlock() }
        if let current, isInputOnly || !shouldCheckRoute { return current }
        shouldCheckRoute = false
        let inputOnly = needsInputOnly(selectedDeviceID)
        if let current, !inputOnly { return current }

        if let previous = current {
            previous.removeConfigurationChangeHandler()
            previous.removeTap()
            previous.stop()
        }
        let next = inputOnly ? makeInputOnly() : makeStandard()
        if let changeHandler { next.setConfigurationChangeHandler(changeHandler) }
        // The session applies the selection to a new engine itself, but not to one swapped in here.
        if current != nil, let selectedDeviceID { _ = next.applyInputDevice(deviceID: selectedDeviceID) }
        current = next
        isInputOnly = inputOnly
        return next
    }

    /// The engine if there is one. Teardown must not create one.
    private func existing() -> (any AudioCaptureEngine)? {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func setConfigurationChangeHandler(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        changeHandler = handler
        lock.unlock()
        existing()?.setConfigurationChangeHandler(handler)
    }

    func removeConfigurationChangeHandler() {
        lock.lock()
        changeHandler = nil
        lock.unlock()
        existing()?.removeConfigurationChangeHandler()
    }

    func applyInputDevice(deviceID: UInt32) -> Int32 {
        lock.lock()
        selectedDeviceID = deviceID
        lock.unlock()
        return engine().applyInputDevice(deviceID: deviceID)
    }

    func effectiveInputDeviceID() -> UInt32? { engine().effectiveInputDeviceID() }
    func effectiveInputTransport() -> AudioInputTransport { engine().effectiveInputTransport() }
    func inputFormat() -> AudioStreamSpec? { engine().inputFormat() }
    func isRunning() -> Bool { existing()?.isRunning() ?? false }

    func installTap(
        format: AudioStreamSpec,
        bufferHandler: @escaping @Sendable (UnsafeBufferPointer<Float>, AudioStreamSpec) -> Void
    ) throws {
        try engine().installTap(format: format, bufferHandler: bufferHandler)
    }

    func removeTap() { existing()?.removeTap() }
    func prepare() { engine().prepare() }
    func start() throws { try engine().start() }

    func prepareForRebuild() {
        existing()?.prepareForRebuild()
        lock.lock()
        shouldCheckRoute = true
        lock.unlock()
    }

    func stop() {
        existing()?.stop()
        lock.lock()
        shouldCheckRoute = true
        lock.unlock()
    }
}

// MARK: - Real-time to worker handoff

/// Moves audio from the CoreAudio I/O thread to a worker thread. The I/O thread never allocates and
/// never waits: it only tries the lock, and when that fails the frames go out with the next callback.
final class CaptureRing: @unchecked Sendable {
    static let maxChannels = 2

    /// Plain memory, so the I/O thread touches no Swift objects except the wake semaphore.
    /// The parts have separate allocations because Swift treats two threads that use different fields
    /// of one struct as a conflict.
    struct State {
        let channels: Int
        let capacity: Int
        let maxFrames: Int
        let storage: UnsafeMutablePointer<Float>
        let scratch: UnsafeMutablePointer<Float>
        let buffers: UnsafeMutablePointer<AudioBufferList>
        let wake: Unmanaged<DispatchSemaphore>
        let io: UnsafeMutablePointer<IOState>
        let lock: UnsafeMutablePointer<os_unfair_lock_s>
        let shared: UnsafeMutablePointer<SharedState>
        /// Set before the I/O thread starts.
        var unit: AudioUnit?
    }

    /// Used by the I/O thread only, until it can no longer run.
    struct IOState {
        var written = 0
        var knownRead = 0
        var failuresInARow = 0
    }

    /// Protected by `lock`.
    struct SharedState {
        var published = 0
        var read = 0
        var publishedFailures = 0
        var closed = false
    }

    let state: UnsafeMutablePointer<State>
    private let wake = DispatchSemaphore(value: 0)

    init(channels: Int, capacity: Int, maxFrames: Int) {
        let channels = min(max(channels, 1), Self.maxChannels)
        let capacity = max(capacity, maxFrames)
        let storage = UnsafeMutablePointer<Float>.allocate(capacity: capacity * channels)
        storage.initialize(repeating: 0, count: capacity * channels)
        let scratch = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames * channels)
        scratch.initialize(repeating: 0, count: maxFrames * channels)
        let lock = UnsafeMutablePointer<os_unfair_lock_s>.allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock_s())
        let io = UnsafeMutablePointer<IOState>.allocate(capacity: 1)
        io.initialize(to: IOState())
        let shared = UnsafeMutablePointer<SharedState>.allocate(capacity: 1)
        shared.initialize(to: SharedState())
        state = .allocate(capacity: 1)
        state.initialize(to: State(
            channels: channels,
            capacity: capacity,
            maxFrames: maxFrames,
            storage: storage,
            scratch: scratch,
            buffers: AudioBufferList.allocate(maximumBuffers: channels).unsafeMutablePointer,
            wake: .passUnretained(wake),
            io: io,
            lock: lock,
            shared: shared
        ))
    }

    deinit {
        state.pointee.storage.deallocate()
        state.pointee.scratch.deallocate()
        free(state.pointee.buffers)
        state.pointee.io.deallocate()
        state.pointee.lock.deallocate()
        state.pointee.shared.deallocate()
        state.deallocate()
    }

    // MARK: I/O thread

    /// Points the buffer list at the scratch memory. Rendering changes the sizes, so call it every time.
    static func scratchBuffers(_ state: UnsafeMutablePointer<State>, frames: Int) -> UnsafeMutablePointer<AudioBufferList> {
        let list = UnsafeMutableAudioBufferListPointer(state.pointee.buffers)
        for channel in 0..<state.pointee.channels {
            list[channel] = AudioBuffer(
                mNumberChannels: 1,
                mDataByteSize: UInt32(frames * MemoryLayout<Float>.size),
                mData: UnsafeMutableRawPointer(state.pointee.scratch + channel * state.pointee.maxFrames)
            )
        }
        return state.pointee.buffers
    }

    /// Queues `frames` frames from the scratch memory, or drops them when the worker is a full buffer behind.
    static func commitScratch(_ state: UnsafeMutablePointer<State>, frames: Int) {
        let capacity = state.pointee.capacity
        if state.pointee.io.pointee.written - state.pointee.io.pointee.knownRead + frames <= capacity {
            let start = state.pointee.io.pointee.written % capacity
            let head = min(frames, capacity - start)
            for channel in 0..<state.pointee.channels {
                let source = state.pointee.scratch + channel * state.pointee.maxFrames
                let target = state.pointee.storage + channel * capacity
                (target + start).update(from: source, count: head)
                if head < frames { target.update(from: source + head, count: frames - head) }
            }
            state.pointee.io.pointee.written += frames
        }
        state.pointee.io.pointee.failuresInARow = 0
        publish(state)
    }

    static func recordFailure(_ state: UnsafeMutablePointer<State>) {
        state.pointee.io.pointee.failuresInARow += 1
        publish(state)
    }

    private static func publish(_ state: UnsafeMutablePointer<State>) {
        if os_unfair_lock_trylock(state.pointee.lock) {
            state.pointee.shared.pointee.published = state.pointee.io.pointee.written
            state.pointee.shared.pointee.publishedFailures = state.pointee.io.pointee.failuresInARow
            state.pointee.io.pointee.knownRead = state.pointee.shared.pointee.read
            os_unfair_lock_unlock(state.pointee.lock)
        }
        _ = state.pointee.wake._withUnsafeGuaranteedRef { $0.signal() }
    }

    // MARK: Worker and control threads

    /// Call only when the I/O thread can no longer run.
    func close() {
        os_unfair_lock_lock(state.pointee.lock)
        state.pointee.shared.pointee.published = state.pointee.io.pointee.written
        state.pointee.shared.pointee.closed = true
        os_unfair_lock_unlock(state.pointee.lock)
        wake.signal()
    }

    func waitForChange() { wake.wait() }

    var publishedFrames: Int {
        os_unfair_lock_lock(state.pointee.lock)
        defer { os_unfair_lock_unlock(state.pointee.lock) }
        return state.pointee.shared.pointee.published
    }

    func status() -> (failuresInARow: Int, closed: Bool) {
        os_unfair_lock_lock(state.pointee.lock)
        defer { os_unfair_lock_unlock(state.pointee.lock) }
        return (state.pointee.shared.pointee.publishedFailures, state.pointee.shared.pointee.closed)
    }

    /// Fills `buffer` with the oldest queued frames. Returns false when there are none.
    func read(into buffer: AVAudioPCMBuffer) -> Bool {
        guard let output = buffer.floatChannelData else { return false }
        let capacity = state.pointee.capacity
        os_unfair_lock_lock(state.pointee.lock)
        let position = state.pointee.shared.pointee.read
        let available = state.pointee.shared.pointee.published - position
        os_unfair_lock_unlock(state.pointee.lock)

        let count = min(available, Int(buffer.frameCapacity))
        guard count > 0 else { return false }
        let start = position % capacity
        let head = min(count, capacity - start)
        for channel in 0..<state.pointee.channels {
            let source = state.pointee.storage + channel * capacity
            output[channel].update(from: source + start, count: head)
            if head < count { (output[channel] + head).update(from: source, count: count - head) }
        }
        buffer.frameLength = AVAudioFrameCount(count)

        os_unfair_lock_lock(state.pointee.lock)
        state.pointee.shared.pointee.read = position + count
        os_unfair_lock_unlock(state.pointee.lock)
        return true
    }
}

/// Converts and delivers the audio of one hardware format on its own thread. The next run waits for
/// this one, so audio stays in order when the sample rate changes.
final class CaptureRun: @unchecked Sendable {
    typealias Handler = @Sendable (UnsafeBufferPointer<Float>, AudioStreamSpec) -> Void
    static let failureLimit = 3

    let ring: CaptureRing
    let spec: AudioStreamSpec
    private let format: AVAudioFormat
    private let converter: AudioRecorder.TapConverter
    private let handler: Handler
    private let finished = DispatchGroup()
    private let lock = NSLock()
    private var discarded = false

    init?(spec: AudioStreamSpec, maxFrames: Int, targetFormat: AVAudioFormat, handler: @escaping Handler) {
        let channels = min(spec.channelCount, CaptureRing.maxChannels)
        guard spec.isValid, maxFrames > 0, let format = AVAudioFormat(
            standardFormatWithSampleRate: spec.sampleRate,
            channels: AVAudioChannelCount(channels)
        ) else { return nil }
        self.spec = AudioStreamSpec(sampleRate: spec.sampleRate, channelCount: channels)
        self.format = format
        self.handler = handler
        converter = AudioRecorder.TapConverter(targetFormat: targetFormat)
        // One second covers a busy worker without using much memory.
        ring = CaptureRing(channels: channels, capacity: Int(spec.sampleRate), maxFrames: maxFrames)
    }

    /// `onTrouble` runs at most once, when the hardware keeps refusing to hand over audio.
    func startDelivery(after previous: CaptureRun?, onTrouble: @escaping @Sendable (CaptureRun) -> Void) {
        finished.enter()
        let thread = Thread { [self] in
            previous?.finished.wait()
            deliver(onTrouble: onTrouble)
            finished.leave()
        }
        thread.name = "dev.nullkind.hewn.audio.capture"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// Call only when the I/O thread can no longer run. Does not wait for the worker.
    func finish(discardingRest: Bool) {
        if discardingRest { discard() }
        ring.close()
    }

    func discard() {
        lock.lock()
        discarded = true
        lock.unlock()
    }

    @discardableResult
    func waitUntilFinished(atMost seconds: TimeInterval) -> Bool {
        finished.wait(timeout: .now() + seconds) == .success
    }

    private var isDiscarded: Bool {
        lock.lock()
        defer { lock.unlock() }
        return discarded
    }

    private func deliver(onTrouble: @Sendable (CaptureRun) -> Void) {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else { return }
        var reportedTrouble = false
        while true {
            ring.waitForChange()
            // Read `closed` before the audio: nothing is queued after it is set.
            let status = ring.status()
            autoreleasepool {
                while !isDiscarded, ring.read(into: buffer) {
                    converter.withConvertedSamples(from: buffer) { samples in
                        guard !samples.isEmpty, !isDiscarded else { return }
                        handler(samples, spec)
                    }
                }
            }
            if status.closed { return }
            if status.failuresInARow >= Self.failureLimit, !reportedTrouble {
                reportedTrouble = true
                onTrouble(self)
            }
        }
    }
}

// MARK: - Property listeners

/// CoreAudio property listener that is safe to remove at any time. CoreAudio only gets a number, so a
/// late notification finds nothing instead of freed memory. (The block API is not used because Swift
/// wraps the block again on each call, which can leave the listener attached.)
private final class HALPropertyListener: @unchecked Sendable {
    private final class Registry: @unchecked Sendable {
        private let lock = NSLock()
        private var next = 1
        private var handlers: [Int: @Sendable () -> Void] = [:]

        func add(_ handler: @escaping @Sendable () -> Void) -> Int {
            lock.lock()
            defer { lock.unlock() }
            let token = next
            next += 1
            handlers[token] = handler
            return token
        }

        func remove(_ token: Int) {
            lock.lock()
            handlers[token] = nil
            lock.unlock()
        }

        func handler(_ token: Int) -> (@Sendable () -> Void)? {
            lock.lock()
            defer { lock.unlock() }
            return handlers[token]
        }
    }

    private static let registry = Registry()
    private static let callback: AudioObjectPropertyListenerProc = { _, _, _, clientData in
        if let handler = HALPropertyListener.registry.handler(Int(bitPattern: clientData)) { handler() }
        return noErr
    }

    private let objectID: AudioObjectID
    private let token: Int
    private var addresses: [AudioObjectPropertyAddress] = []

    /// `handler` runs on a CoreAudio thread and must return quickly.
    init(
        objectID: AudioObjectID,
        selectors: [(AudioObjectPropertySelector, AudioObjectPropertyScope)],
        handler: @escaping @Sendable () -> Void
    ) {
        self.objectID = objectID
        token = Self.registry.add(handler)
        for (selector, scope) in selectors {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: scope,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectAddPropertyListener(
                objectID, &address, Self.callback, UnsafeMutableRawPointer(bitPattern: token)
            ) == noErr {
                addresses.append(address)
            }
        }
    }

    deinit {
        Self.registry.remove(token)
        for var address in addresses {
            AudioObjectRemovePropertyListener(
                objectID, &address, Self.callback, UnsafeMutableRawPointer(bitPattern: token)
            )
        }
    }
}

// MARK: - Input-only engine

/// Check half-second intervals. Initial Bluetooth negotiation gets two seconds.
/// Once callbacks start, allow one second of no progress before recovery.
struct InputProgress {
    private var previous = 0
    private var quiet = 0

    mutating func stalled(frames: Int) -> Bool {
        quiet = frames == previous ? quiet + 1 : 0
        previous = frames
        return quiet >= (frames == 0 ? 4 : 2)
    }
}

/// One budget per capture engine. Handing recovery back to the session must
/// not renew it, or a single rate-change loop can multiply the session retries.
struct InputRestartBudget {
    private var lastChange: TimeInterval?
    private var attempts = 0
    var exhausted: Bool { attempts > 3 }

    mutating func allowChange(at now: TimeInterval) -> Bool {
        if let lastChange, now - lastChange >= 3 { attempts = 0 }
        lastChange = now
        attempts += 1
        return !exhausted
    }
}

/// Records from one microphone through an Audio HAL unit with its output side turned off.
///
/// The session owns recovery and deadlines. During a profile change the old
/// unit keeps the microphone active until the replacement starts.
final class InputOnlyCaptureEngine: AudioCaptureEngine, @unchecked Sendable {
    private let targetFormat: AVAudioFormat
    /// Inspect notifications away from the CoreAudio thread.
    private let control = DispatchQueue(label: "dev.nullkind.hewn.audio.input-only", qos: .userInteractive)

    private let handlerLock = NSLock()
    private var changeHandler: (@Sendable () -> Void)?

    /// Held during CoreAudio calls. Listeners and the worker never take it, so those calls cannot deadlock.
    private let lock = NSLock()
    private var selectedDeviceID: AudioDeviceID?
    private var boundDeviceID: AudioDeviceID?
    private var unit: AudioUnit?
    private var run: CaptureRun?
    private var hardwareSpec: AudioStreamSpec?
    private var stalled = false
    private var replacing = false
    private var tapHandler: CaptureRun.Handler?
    private var listeners: [HALPropertyListener] = []
    private var started = false
    private var serviceRestarted = false
    private var restartBudget = InputRestartBudget()

    init(targetSampleRate: Double) {
        targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: 1,
            interleaved: false
        )!
    }

    deinit {
        closeUnit(discardingRest: true)
    }

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    // MARK: AudioCaptureEngine

    func setConfigurationChangeHandler(_ handler: @escaping @Sendable () -> Void) {
        handlerLock.lock()
        changeHandler = handler
        handlerLock.unlock()
    }

    func removeConfigurationChangeHandler() {
        handlerLock.lock()
        changeHandler = nil
        handlerLock.unlock()
    }

    func applyInputDevice(deviceID: UInt32) -> Int32 {
        withLock {
            closeUnit(discardingRest: true)
            started = false
            selectedDeviceID = deviceID
            return bindUnit()
        }
    }

    func effectiveInputDeviceID() -> UInt32? {
        withLock {
            if unit == nil { _ = bindUnit() }
            return unit.flatMap(AudioInputDevices.effectiveDeviceID(of:))
        }
    }

    func effectiveInputTransport() -> AudioInputTransport {
        let deviceID = withLock { boundDeviceID ?? selectedDeviceID ?? AudioInputDevices.defaultInputDeviceID() }
        return deviceID.map(AudioInputDevices.transport(forDeviceID:)) ?? .unknown
    }

    func inputFormat() -> AudioStreamSpec? {
        withLock {
            if unit == nil { _ = bindUnit() }
            return liveSpec()
        }
    }

    func isRunning() -> Bool {
        withLock { isHealthy() }
    }

    func installTap(format: AudioStreamSpec, bufferHandler: @escaping CaptureRun.Handler) throws {
        guard format.isValid else {
            throw Self.failure(.invalidFormat, "No microphone input device is available.", domain: "HewnAudio", code: 1)
        }
        withLock {
            tapHandler = bufferHandler
        }
    }

    func removeTap() {
        withLock {
            tapHandler = nil
            run?.discard()
        }
    }

    func prepare() {}

    func start() throws {
        try withLock {
            // The session invalidated the old tap. Hold its unit open through
            // AudioOutputUnitStart so the headset stays in call mode.
            let retiringUnit = replacing ? unit : nil
            let retiringRun = replacing ? run : nil
            if replacing {
                unit = nil
                run = nil
                boundDeviceID = nil
                hardwareSpec = nil
                listeners = []
                replacing = false
            } else if run != nil {
                closeUnit(discardingRest: true)
            }
            defer {
                if let retiringUnit {
                    Self.dispose(retiringUnit, run: retiringRun, discardingRest: true)
                }
            }
            stalled = false
            guard !restartBudget.exhausted else {
                throw AudioBackendError.failure(
                    reason: .retriesExhausted, message: "The microphone format kept changing.",
                    domain: "HewnAudio", code: 5, recoverable: false
                )
            }
            serviceRestarted = false
            try openUnit(after: nil)
            if let run { monitorProgress(of: run, progress: InputProgress()) }
            started = true
            // The device can go away, or the default can move, between binding and listening.
            if !isHealthy() {
                control.async { [weak self] in self?.reconcile(troubled: nil) }
            }
        }
    }

    func stop() {
        withLock {
            started = false
            closeUnit(discardingRest: true)
        }
    }

    // MARK: Unit lifecycle (call with `lock` held)

    /// Creates the unit for the selected microphone, or for the system default. Does not open the microphone.
    private func bindUnit() -> OSStatus {
        closeUnit(discardingRest: true)
        guard let deviceID = selectedDeviceID ?? AudioInputDevices.defaultInputDeviceID() else {
            return kAudioHardwareBadDeviceError
        }
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        var created: AudioUnit?
        guard let component = AudioComponentFindNext(nil, &description) else { return kAudioUnitErr_NoConnection }
        var status = AudioComponentInstanceNew(component, &created)
        guard status == noErr, let created else { return status == noErr ? kAudioUnitErr_NoConnection : status }

        // The output side must be off before the device is set, or a microphone without outputs is refused.
        status = Self.set(created, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, UInt32(1))
        if status == noErr {
            status = Self.set(created, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, UInt32(0))
        }
        if status == noErr {
            status = AudioInputDevices.apply(deviceID: deviceID, to: created)
        }
        guard status == noErr else {
            AudioComponentInstanceDispose(created)
            return status
        }
        unit = created
        boundDeviceID = deviceID
        return noErr
    }

    private func openUnit(after previous: CaptureRun?) throws {
        guard let tapHandler else {
            throw Self.failure(.tapInstallFailed, "No audio tap is installed.", domain: "HewnAudio", code: 5)
        }
        if unit == nil { try Self.check(bindUnit()) }
        guard let unit, let boundDeviceID else {
            throw Self.failure(.engineStartFailed, "Could not open the microphone.", domain: "HewnAudio", code: 5)
        }
        do {
            // Listen before reading the format, so a change in between is not missed.
            if listeners.isEmpty { addListeners(deviceID: boundDeviceID) }

            let maxFrames = max(4096, Self.bufferFrameSize(boundDeviceID))
            guard let spec = liveSpec(),
                  let run = CaptureRun(
                      spec: spec, maxFrames: maxFrames, targetFormat: targetFormat, handler: tapHandler
                  ) else {
                throw Self.failure(.invalidFormat, "No valid microphone format is available.", domain: "HewnAudio", code: 5)
            }
            // The unit does not resample input, so its client side must use the hardware rate.
            let format = AudioStreamBasicDescription(
                mSampleRate: run.spec.sampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
                mBytesPerPacket: 4,
                mFramesPerPacket: 1,
                mBytesPerFrame: 4,
                mChannelsPerFrame: UInt32(run.spec.channelCount),
                mBitsPerChannel: 32,
                mReserved: 0
            )
            try Self.check(Self.set(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, format))
            try Self.check(Self.set(
                unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, UInt32(maxFrames)
            ))
            run.ring.state.pointee.unit = unit
            try Self.check(Self.set(
                unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                AURenderCallbackStruct(inputProc: Self.inputCallback, inputProcRefCon: run.ring.state)
            ))
            try Self.check(AudioUnitInitialize(unit))
            // Set first: the callbacks can start before `AudioOutputUnitStart` returns.
            self.run = run
            hardwareSpec = spec
            run.startDelivery(after: previous) { [weak self] run in
                self?.control.async { [weak self] in self?.reconcile(troubled: run) }
            }
            try Self.check(AudioOutputUnitStart(unit))
        } catch {
            closeUnit(discardingRest: true)
            throw error
        }
    }

    func prepareForRebuild() {
        withLock {
            if let live = liveSpec(), let hardwareSpec, !live.matches(hardwareSpec),
               let boundDeviceID, started, run != nil, !serviceRestarted,
               selectedDeviceID == boundDeviceID || (selectedDeviceID == nil && AudioInputDevices.defaultInputDeviceID() == boundDeviceID) {
                replacing = restartBudget.allowChange(at: ProcessInfo.processInfo.systemUptime)
            }
            started = false
            if !replacing { closeUnit(discardingRest: true) }
        }
    }

    private static func dispose(_ unit: AudioUnit, run: CaptureRun?, discardingRest: Bool) {
        if run != nil { AudioOutputUnitStop(unit) }
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        run?.finish(discardingRest: discardingRest)
    }

    private func closeUnit(discardingRest: Bool) {
        replacing = false
        if let unit { Self.dispose(unit, run: run, discardingRest: discardingRest) }
        unit = nil
        run = nil
        hardwareSpec = nil
        boundDeviceID = nil
        listeners = []
    }

    // MARK: Route changes

    private func addListeners(deviceID: AudioDeviceID) {
        let changed: @Sendable () -> Void = { [weak self] in
            self?.control.async { [weak self] in self?.reconcile(troubled: nil) }
        }
        listeners.append(HALPropertyListener(objectID: deviceID, selectors: [
            (kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal),
            (kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeInput),
            (kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal),
            (kAudioDevicePropertyIOStoppedAbnormally, kAudioObjectPropertyScopeGlobal)
        ], handler: changed))
        let system = AudioObjectID(kAudioObjectSystemObject)
        if selectedDeviceID == nil {
            listeners.append(HALPropertyListener(objectID: system, selectors: [
                (kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal)
            ], handler: changed))
        }
        listeners.append(HALPropertyListener(objectID: system, selectors: [
            (kAudioHardwarePropertyServiceRestarted, kAudioObjectPropertyScopeGlobal)
        ], handler: { [weak self] in
            self?.control.async { [weak self] in
                guard let self else { return }
                self.withLock { self.serviceRestarted = true }
                self.reconcile(troubled: nil)
            }
        }))
    }

    // Catch a driver that stops callbacks without removing the device, including before buffer one.
    private func monitorProgress(of observed: CaptureRun, progress: InputProgress) {
        control.asyncAfter(deadline: .now() + 0.5) { [weak self, weak observed] in
            guard let self, let observed,
                  self.withLock({ self.started && self.run === observed }) else { return }
            var next = progress
            if next.stalled(frames: observed.ring.publishedFrames) {
                self.reconcile(troubled: observed)
            } else {
                self.monitorProgress(of: observed, progress: next)
            }
        }
    }

    private func reconcile(troubled: CaptureRun?) {
        let needsSession: Bool = withLock {
            guard started, let run else { return false }
            if let troubled {
                guard troubled === run else { return false }
                stalled = true
            }
            guard isHealthy(), let live = liveSpec(), let hardwareSpec else { return true }
            return !live.matches(hardwareSpec)
        }
        guard needsSession else { return }
        handlerLock.lock()
        let handler = changeHandler
        handlerLock.unlock()
        handler?()
    }

    private func isHealthy() -> Bool {
        guard started, run != nil, !stalled, !serviceRestarted, let unit, let boundDeviceID,
              Self.isAlive(boundDeviceID) else { return false }
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        if AudioUnitGetProperty(unit, kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0,
                                &running, &size) == noErr, running == 0 { return false }
        // Without a selection, follow the system default. It can be missing for a moment during a change.
        if selectedDeviceID == nil, let current = AudioInputDevices.defaultInputDeviceID(), current != boundDeviceID {
            return false
        }
        return true
    }

    // MARK: CoreAudio helpers

    /// Runs on the CoreAudio I/O thread: never waits, never allocates.
    private static let inputCallback: AURenderCallback = { context, flags, time, _, frameCount, _ in
        let state = context.assumingMemoryBound(to: CaptureRing.State.self)
        let frames = Int(frameCount)
        guard let unit = state.pointee.unit, frames > 0, frames <= state.pointee.maxFrames else {
            CaptureRing.recordFailure(state)
            return noErr
        }
        let status = AudioUnitRender(
            unit, flags, time, 1, frameCount, CaptureRing.scratchBuffers(state, frames: frames)
        )
        if status == noErr {
            CaptureRing.commitScratch(state, frames: frames)
        } else {
            CaptureRing.recordFailure(state)
        }
        return noErr
    }

    /// The device's own rate wins, because the unit can still report the old one just after a change.
    private func liveSpec() -> AudioStreamSpec? {
        guard let unit, let boundDeviceID,
              let format = AudioInputDevices.inputHardwareFormat(of: unit) else { return nil }
        let rate = Self.property(boundDeviceID, kAudioDevicePropertyNominalSampleRate, initial: Float64(0)) ?? 0
        let spec = AudioStreamSpec(
            sampleRate: rate.isFinite && rate > 0 ? rate : format.mSampleRate,
            channelCount: Int(format.mChannelsPerFrame)
        )
        return spec.isValid ? spec : nil
    }

    private static func isAlive(_ deviceID: AudioDeviceID) -> Bool {
        property(deviceID, kAudioDevicePropertyDeviceIsAlive, initial: UInt32(0)) == 1
    }

    private static func bufferFrameSize(_ deviceID: AudioDeviceID) -> Int {
        Int(property(deviceID, kAudioDevicePropertyBufferFrameSize, initial: UInt32(0)) ?? 0)
    }

    private static func property<T: BitwiseCopyable>(
        _ deviceID: AudioDeviceID, _ selector: AudioObjectPropertySelector, initial: T
    ) -> T? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func set<T: BitwiseCopyable>(
        _ unit: AudioUnit, _ property: AudioUnitPropertyID, _ scope: AudioUnitScope, _ element: AudioUnitElement, _ value: T
    ) -> OSStatus {
        var value = value
        return AudioUnitSetProperty(unit, property, scope, element, &value, UInt32(MemoryLayout<T>.size))
    }

    private static func check(_ status: OSStatus) throws {
        guard status != noErr else { return }
        throw failure(
            .engineStartFailed,
            "Could not start the microphone (OSStatus \(status)).",
            domain: NSOSStatusErrorDomain,
            code: Int(status)
        )
    }

    private static func failure(
        _ reason: AudioCaptureFailureReason, _ message: String, domain: String, code: Int
    ) -> AudioBackendError {
        .failure(reason: reason, message: message, domain: domain, code: code, recoverable: true)
    }
}
