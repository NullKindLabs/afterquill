import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation
#if canImport(HewnAudioShim)
import HewnAudioShim
#endif

/// Connected macOS audio input device exposed to the Microphone picker in Settings → Dictation.
struct AudioInputDevice: Identifiable, Equatable, Sendable {
    let uid: String
    let deviceID: AudioDeviceID
    let name: String
    let isBuiltIn: Bool
    let isBluetooth: Bool

    var id: String { uid }

    var displayLabel: String {
        if isBuiltIn { return "\(name) (Built-in)" }
        if isBluetooth { return "\(name) (Bluetooth)" }
        return name
    }
}

enum AudioInputDevices {
    static let defaultsKey = "hewn.preferredMicrophoneUID"

    static func available() -> [AudioInputDevice] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size
        ) == noErr, size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = Array(repeating: AudioDeviceID(0), count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids
        ) == noErr else {
            return []
        }
        var result: [AudioInputDevice] = []
        for id in ids where hasInputChannels(id) {
            guard let uid = stringProperty(id, selector: kAudioDevicePropertyDeviceUID),
                  !uid.isEmpty,
                  let name = stringProperty(id, selector: kAudioObjectPropertyName),
                  !name.isEmpty,
                  !uid.hasPrefix("CADefaultDeviceAggregate"),
                  !name.hasPrefix("CADefaultDeviceAggregate") else {
                continue
            }
            let transport = transportType(id)
            result.append(AudioInputDevice(
                uid: uid,
                deviceID: id,
                name: name,
                isBuiltIn: transport == kAudioDeviceTransportTypeBuiltIn,
                isBluetooth: transport == kAudioDeviceTransportTypeBluetooth
                    || transport == kAudioDeviceTransportTypeBluetoothLE
            ))
        }
        return result.sorted { lhs, rhs in
            if lhs.isBuiltIn != rhs.isBuiltIn { return lhs.isBuiltIn }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    static func defaultInputDeviceID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID
        ) == noErr, deviceID != kAudioObjectUnknown else {
            return nil
        }
        return deviceID
    }

    static func resolve(preferredUID: String?) -> AudioInputDevice? {
        guard let preferredUID, !preferredUID.isEmpty else { return nil }
        return resolve(preferredUID: preferredUID, in: available())
    }

    static func resolve(preferredUID: String?, in devices: [AudioInputDevice]) -> AudioInputDevice? {
        guard let preferredUID, !preferredUID.isEmpty else { return nil }
        return devices.first { $0.uid == preferredUID }
    }

    static func isBluetoothDefault(in devices: [AudioInputDevice] = available()) -> Bool {
        guard let defaultID = defaultInputDeviceID() else { return false }
        return devices.first { $0.deviceID == defaultID }?.isBluetooth ?? false
    }

    /// Reads the live hardware input stream format directly from the AudioUnit because
    /// `AVAudioInputNode.outputFormat(forBus: 0)` can stay stale after switching devices.
    static func inputHardwareFormat(for inputNode: AVAudioInputNode) -> AVAudioFormat? {
        guard let audioUnit = inputNode.audioUnit else { return nil }
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioUnitGetProperty(
            audioUnit,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input,
            1,
            &asbd,
            &size
        )
        guard status == noErr,
              asbd.mSampleRate > 0,
              asbd.mChannelsPerFrame > 0 else {
            return nil
        }
        return AVAudioFormat(streamDescription: &asbd)
    }

    @discardableResult
    static func apply(deviceID: AudioDeviceID, to inputNode: AVAudioInputNode) -> OSStatus {
        guard let audioUnit = inputNode.audioUnit else { return kAudioUnitErr_NoConnection }
        var id = deviceID
        return AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &id,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
    }

    private static func hasInputChannels(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr,
              size >= MemoryLayout<AudioBufferList>.size else {
            return false
        }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, raw) == noErr else {
            return false
        }
        let list = raw.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(list)
        return buffers.contains { $0.mNumberChannels > 0 }
    }

    private static func transportType(_ deviceID: AudioDeviceID) -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value)
        return status == noErr ? value : 0
    }

    private static func stringProperty(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var unmanaged: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &unmanaged) { ptr in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, ptr)
        }
        guard status == noErr, let cf = unmanaged else { return nil }
        return cf.takeRetainedValue() as String
    }
}

/// Runs slow audio engine teardown away from the caller.
final class EngineTeardown: Sendable {
    private let pending = DispatchGroup()

    func run(on queue: DispatchQueue, _ work: @escaping () -> Void) {
        queue.async(group: pending, execute: DispatchWorkItem(block: work))
    }

    /// Returns false when teardown is still running after `seconds`. The limit keeps a stuck audio
    /// driver from blocking the caller, which can be the main thread.
    @discardableResult
    func wait(atMost seconds: TimeInterval) -> Bool {
        pending.wait(timeout: .now() + seconds) == .success
    }
}

/// Captures microphone audio into a bounded 120-second 16 kHz mono Float32 buffer and writes
/// a private 0600 temporary WAV file when stopped. RMS amplitude is emitted only while recording.
final class AudioRecorder: @unchecked Sendable {
    struct CaptureHealth: Sendable {
        let isRecording: Bool
        let isRestarting: Bool
        let hasReceivedBuffer: Bool
        let lastBufferTime: TimeInterval
    }

    /// Fixed 1 s (64 KB) immutable chunks prevent full-buffer CoW copies on the audio tap thread
    /// and avoid doubling allocations as a recording grows up to 120 s.
    struct SampleBuffer {
        static let chunkSamples = 16_000
        private var sealed: [[Float]] = []
        private var tail: [Float] = []
        private(set) var count = 0

        mutating func reset(reserveFirstChunk: Bool, maxSamples: Int) {
            sealed.removeAll(keepingCapacity: false)
            tail.removeAll(keepingCapacity: false)
            count = 0
            if reserveFirstChunk {
                let maxChunks = max(1, (maxSamples + Self.chunkSamples - 1) / Self.chunkSamples)
                sealed.reserveCapacity(maxChunks)
                tail.reserveCapacity(Self.chunkSamples)
            }
        }

        mutating func append(_ buffer: UnsafeBufferPointer<Float>, limit: Int) {
            let remaining = limit - count
            guard remaining > 0, let base = buffer.baseAddress else { return }
            var copied = 0
            let toCopy = min(buffer.count, remaining)
            while copied < toCopy {
                if tail.isEmpty && tail.capacity < Self.chunkSamples {
                    tail.reserveCapacity(Self.chunkSamples)
                }
                let space = Self.chunkSamples - tail.count
                let take = min(space, toCopy - copied)
                tail.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: copied), count: take))
                copied += take
                count += take
                if tail.count == Self.chunkSamples {
                    let full = tail
                    tail = []
                    sealed.append(full)
                }
            }
        }

        /// Returns immutable references to full chunks plus a copy of only the overlapping active
        /// tail (<= 64 KB), so callers never share a CoW reference with the tap thread.
        func slice(in range: Range<Int>) -> AudioChunkSlice {
            let lo = max(0, min(count, range.lowerBound))
            let hi = max(lo, min(count, range.upperBound))
            guard lo < hi else { return .empty }

            let firstChunk = lo / Self.chunkSamples
            let lastChunk = (hi - 1) / Self.chunkSamples
            var pieces: [ArraySlice<Float>] = []
            pieces.reserveCapacity(lastChunk - firstChunk + 1)

            var chunkIdx = firstChunk
            while chunkIdx < sealed.count {
                let chunkStart = chunkIdx * Self.chunkSamples
                if chunkStart >= hi { break }
                let localStart = max(0, lo - chunkStart)
                let localEnd = min(Self.chunkSamples, hi - chunkStart)
                if localStart < localEnd {
                    pieces.append(sealed[chunkIdx][localStart..<localEnd])
                }
                chunkIdx += 1
            }

            let tailStart = sealed.count * Self.chunkSamples
            if hi > tailStart {
                let localStart = max(0, lo - tailStart)
                let localEnd = min(tail.count, hi - tailStart)
                if localStart < localEnd {
                    var tailCopy: [Float] = []
                    tailCopy.reserveCapacity(localEnd - localStart)
                    tailCopy.append(contentsOf: tail[localStart..<localEnd])
                    pieces.append(tailCopy[...])
                }
            }
            return AudioChunkSlice(pieces: pieces)
        }

        mutating func drain() -> AudioChunkSlice {
            let oldSealed = sealed
            let oldTail = tail
            sealed = []
            tail = []
            count = 0
            guard !oldSealed.isEmpty || !oldTail.isEmpty else { return .empty }
            var pieces: [ArraySlice<Float>] = []
            pieces.reserveCapacity(oldSealed.count + (oldTail.isEmpty ? 0 : 1))
            for chunk in oldSealed {
                pieces.append(chunk[...])
            }
            if !oldTail.isEmpty {
                pieces.append(oldTail[...])
            }
            return AudioChunkSlice(pieces: pieces)
        }
    }

    private let maxDurationSeconds = 120.0
    private let targetSampleRate = 16_000.0
    private let maxConfigRestarts = 3
    private let configRestartDelaySeconds = 0.2
    private let configResetSeconds = 3.0
    private let lock = NSLock()
    private let lifecycleQueue = DispatchQueue(label: "dev.nullkind.hewn.audio.lifecycle")
    private let teardown = EngineTeardown()
    private var engine: AVAudioEngine?
    private var tapInstalled = false
    private var samples = SampleBuffer()
    private var recording = false
    private var isRestarting = false
    private var hasReceivedBuffer = false
    private var steadyAudioStart: TimeInterval?
    private var captureGeneration: UInt64 = 0
    private var configRestarts = 0
    private var lastLevelEmit: TimeInterval = 0
    private var currentLevel: Float = 0
    private var lastBufferUptime: TimeInterval = 0
    private var maxDurationNotified = false
    private var configObserver: NSObjectProtocol?
    private var activeHardwareFormat: AVAudioFormat?
    private var preferredDeviceUID: String?

    var onLevel: (@Sendable (Float) -> Void)?
    var onCaptureLost: (@Sendable () -> Void)?
    var onMaxDurationReached: (@Sendable () -> Void)?

    func setPreferredDeviceUID(_ uid: String?) {
        lock.lock()
        preferredDeviceUID = (uid?.isEmpty == true) ? nil : uid
        lock.unlock()
    }

    private let targetFormat: AVAudioFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16_000.0,
        channels: 1,
        interleaved: false
    )!

    func isRecording() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return recording
    }

    func latestLevel() -> Float {
        lock.lock()
        defer { lock.unlock() }
        return recording ? currentLevel : 0
    }

    /// Monotonic uptime of the most recent audio buffer (or recording start before the first
    /// buffer). Used by AppState to detect a stalled capture safely.
    func lastBufferTime() -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return lastBufferUptime
    }

    /// Atomic snapshot of capture state for the stall watchdog.
    func captureHealth() -> CaptureHealth {
        lock.lock()
        defer { lock.unlock() }
        return CaptureHealth(
            isRecording: recording,
            isRestarting: isRestarting,
            hasReceivedBuffer: hasReceivedBuffer,
            lastBufferTime: lastBufferUptime
        )
    }

    func start() throws {
        lock.lock()
        if recording {
            lock.unlock()
            return
        }
        samples.reset(reserveFirstChunk: true, maxSamples: Int(targetSampleRate * maxDurationSeconds))
        currentLevel = 0
        lastLevelEmit = 0
        maxDurationNotified = false
        configRestarts = 0
        isRestarting = false
        hasReceivedBuffer = false
        steadyAudioStart = nil
        activeHardwareFormat = nil
        tapInstalled = false
        captureGeneration &+= 1
        let generation = captureGeneration
        let requestedUID = preferredDeviceUID
        lock.unlock()

        // The previous engine must let go of the microphone first. It almost always has by now.
        teardown.wait(atMost: 0.5)
        let engine = AVAudioEngine()
        // Register before applying a device or starting so self-triggered or fast
        // configuration-change notifications are never missed.
        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.lifecycleQueue.async { [weak self] in
                self?.handleConfigurationChange(for: engine, generation: generation)
            }
        }

        lock.lock()
        if captureGeneration != generation {
            lock.unlock()
            NotificationCenter.default.removeObserver(observer)
            return
        }
        self.engine = engine
        self.configObserver = observer
        lock.unlock()

        if let device = AudioInputDevices.resolve(preferredUID: requestedUID),
           device.deviceID != AudioInputDevices.defaultInputDeviceID() {
            let status = AudioInputDevices.apply(deviceID: device.deviceID, to: engine.inputNode)
            if status != noErr {
                NSLog("Afterquill: failed to select microphone %@ (OSStatus %d); falling back to system default", device.name, status)
            }
        }

        do {
            try installTapAndStart(engine: engine, generation: generation)
            let started = ProcessInfo.processInfo.systemUptime
            var aborted = false
            lock.lock()
            if captureGeneration != generation || self.engine !== engine {
                aborted = true
            } else {
                self.lastBufferUptime = started
                self.recording = true
            }
            lock.unlock()
            if aborted {
                tearDown(engine: engine, observer: observer)
            } else {
                // Re-check once in case a Bluetooth config change fired while engine.start() was
                // blocking (before `recording` became true). No-op when the engine is healthy.
                lifecycleQueue.async { [weak self] in
                    self?.handleConfigurationChange(for: engine, generation: generation)
                }
            }
        } catch let error as NSError where error.domain == "HewnAudio" && error.code == 5 {
            // Device sample rate is mid-switch right after selecting a non-default microphone.
            // Keep the session active and let the lifecycle retry loop attach once formats align.
            let started = ProcessInfo.processInfo.systemUptime
            var aborted = false
            lock.lock()
            if captureGeneration != generation || self.engine !== engine {
                aborted = true
            } else {
                self.lastBufferUptime = started
                self.recording = true
                self.isRestarting = true
                self.configRestarts = 1
            }
            lock.unlock()
            if aborted {
                tearDown(engine: engine, observer: observer)
                return
            }
            lifecycleQueue.asyncAfter(deadline: .now() + configRestartDelaySeconds) { [weak self] in
                self?.attemptRestart(engine: engine, generation: generation, attempt: 1)
            }
        } catch {
            lock.lock()
            if captureGeneration == generation && self.engine === engine {
                recording = false
                isRestarting = false
                samples.reset(reserveFirstChunk: false, maxSamples: 0)
                self.engine = nil
                self.configObserver = nil
                self.tapInstalled = false
                self.activeHardwareFormat = nil
            }
            lock.unlock()
            tearDown(engine: engine, observer: observer)
            throw error
        }
    }

    private func installTapAndStart(engine: AVAudioEngine, generation: UInt64) throws {
        lock.lock()
        let stillCurrent = captureGeneration == generation && self.engine === engine
        lock.unlock()
        guard stillCurrent else { return }

        let input = engine.inputNode
        let hwFormat = AudioInputDevices.inputHardwareFormat(for: input)
        let busFormat = input.outputFormat(forBus: 0)
        if let hwFormat,
           abs(hwFormat.sampleRate - busFormat.sampleRate) >= 1.0 || hwFormat.channelCount != busFormat.channelCount {
            NSLog(
                "Afterquill: input format hw=%.0fHz/%uch bus=%.0fHz/%uch",
                hwFormat.sampleRate,
                hwFormat.channelCount,
                busFormat.sampleRate,
                busFormat.channelCount
            )
        }
        // Build the tap from the live hardware format (not the potentially stale bus format)
        // because installing the tap is what updates AVAudioInputNode's bus format after a switch.
        let source = hwFormat ?? busFormat
        guard source.sampleRate > 0 && source.channelCount > 0 else {
            throw NSError(
                domain: "HewnAudio",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "No microphone input device is available."]
            )
        }

        // Cap at stereo so 3/4/8-channel interfaces produce a valid standard PCM format.
        guard let tapFormat = AVAudioFormat(
            standardFormatWithSampleRate: source.sampleRate,
            channels: min(source.channelCount, 2)
        ) else {
            throw NSError(
                domain: "HewnAudio",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "Could not negotiate microphone format."]
            )
        }

        let targetFormat = self.targetFormat
        let maxSamples = Int(targetSampleRate * maxDurationSeconds)
        let tapConverter = TapConverter(targetFormat: targetFormat)

        input.removeTap(onBus: 0)
        var tapError: NSError?
        let installed = HewnInstallTapSafely(input, 0, 1024, tapFormat, { [weak self] buffer, _ in
            guard let self else { return }
            var emitLevel: Float?
            var notifyMaxDuration = false
            tapConverter.withConvertedSamples(from: buffer) { monoSamples in
                guard !monoSamples.isEmpty else { return }

                // Compute RMS amplitude.
                var sumSq: Float = 0
                for s in monoSamples {
                    sumSq += s * s
                }
                let rms = sqrt(sumSq / Float(monoSamples.count))
                let normalized = min(1.0, max(0.0, rms * 6.5))

                let now = ProcessInfo.processInfo.systemUptime
                self.lock.lock()
                if self.recording && self.captureGeneration == generation {
                    self.lastBufferUptime = now
                    self.hasReceivedBuffer = true
                    if let steadyStart = self.steadyAudioStart {
                        if self.configRestarts > 0 && now - steadyStart >= self.configResetSeconds {
                            self.configRestarts = 0
                        }
                    } else {
                        self.steadyAudioStart = now
                    }
                    if self.samples.count < maxSamples {
                        self.samples.append(monoSamples, limit: maxSamples)
                    }
                    if self.samples.count >= maxSamples && !self.maxDurationNotified {
                        self.maxDurationNotified = true
                        notifyMaxDuration = true
                    }
                    self.currentLevel = normalized
                    if now - self.lastLevelEmit >= 0.05 {
                        self.lastLevelEmit = now
                        emitLevel = normalized
                    }
                }
                self.lock.unlock()
            }

            if let emitLevel {
                self.onLevel?(emitLevel)
            }
            if notifyMaxDuration {
                DispatchQueue.main.async { [weak self] in
                    self?.onMaxDurationReached?()
                }
            }
        }, &tapError)
        guard installed else {
            throw tapError ?? NSError(
                domain: "HewnAudio",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "Audio device format changed while starting capture."]
            )
        }

        lock.lock()
        if captureGeneration == generation && self.engine === engine {
            self.tapInstalled = true
            self.activeHardwareFormat = hwFormat ?? tapFormat
        }
        lock.unlock()

        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            lock.lock()
            if captureGeneration == generation && self.engine === engine {
                self.tapInstalled = false
            }
            lock.unlock()
            throw error
        }
    }

    /// Bluetooth headphones routinely trigger a configuration change while switching from A2DP to
    /// HFP/SCO, and `AudioUnitSetProperty` itself posts one ~120 ms later. Ignore no-op
    /// notifications and otherwise reinstall the tap on the same engine without re-applying the
    /// device property.
    private func handleConfigurationChange(for changedEngine: AVAudioEngine, generation: UInt64) {
        lock.lock()
        guard recording, captureGeneration == generation, engine === changedEngine, !isRestarting else {
            lock.unlock()
            return
        }
        lock.unlock()

        // Read CoreAudio/engine state outside the lock so slow audio calls cannot block the tap
        // callback or main-thread status checks.
        let isRunning = changedEngine.isRunning
        let hwFormat = AudioInputDevices.inputHardwareFormat(for: changedEngine.inputNode)

        lock.lock()
        guard recording, captureGeneration == generation, engine === changedEngine, !isRestarting else {
            lock.unlock()
            return
        }
        if isRunning, Self.hardwareFormatsMatch(hwFormat, activeHardwareFormat) {
            lock.unlock()
            return
        }
        guard configRestarts < maxConfigRestarts else {
            recording = false
            isRestarting = false
            currentLevel = 0
            let oldObserver = configObserver
            let hadTap = tapInstalled
            configObserver = nil
            engine = nil
            tapInstalled = false
            activeHardwareFormat = nil
            lock.unlock()
            tearDown(engine: changedEngine, observer: oldObserver, removeTap: hadTap)
            onCaptureLost?()
            return
        }
        configRestarts += 1
        let attempt = configRestarts
        isRestarting = true
        hasReceivedBuffer = false
        steadyAudioStart = nil
        lastBufferUptime = ProcessInfo.processInfo.systemUptime
        lock.unlock()

        attemptRestart(engine: changedEngine, generation: generation, attempt: attempt)
    }

    private func attemptRestart(engine changedEngine: AVAudioEngine, generation: UInt64, attempt: Int) {
        lock.lock()
        guard recording, captureGeneration == generation, engine === changedEngine else {
            lock.unlock()
            return
        }
        let hadTap = tapInstalled
        tapInstalled = false
        lock.unlock()

        if hadTap {
            changedEngine.inputNode.removeTap(onBus: 0)
        }
        changedEngine.stop()

        do {
            try installTapAndStart(engine: changedEngine, generation: generation)
            let now = ProcessInfo.processInfo.systemUptime
            var shouldTearDown = false
            var orphanObserver: NSObjectProtocol?
            lock.lock()
            if captureGeneration == generation && engine === changedEngine && recording {
                isRestarting = false
                hasReceivedBuffer = false
                steadyAudioStart = nil
                lastBufferUptime = now
            } else {
                shouldTearDown = true
                orphanObserver = (engine === changedEngine) ? configObserver : nil
            }
            lock.unlock()
            if shouldTearDown {
                tearDown(engine: changedEngine, observer: orphanObserver)
            }
        } catch {
            lock.lock()
            guard recording, captureGeneration == generation, engine === changedEngine else {
                lock.unlock()
                return
            }
            if attempt < maxConfigRestarts {
                let nextAttempt = attempt + 1
                configRestarts = nextAttempt
                lock.unlock()
                lifecycleQueue.asyncAfter(deadline: .now() + configRestartDelaySeconds) { [weak self] in
                    self?.attemptRestart(engine: changedEngine, generation: generation, attempt: nextAttempt)
                }
                return
            }
            recording = false
            isRestarting = false
            currentLevel = 0
            let oldObserver = configObserver
            let removeTap = tapInstalled
            configObserver = nil
            engine = nil
            tapInstalled = false
            activeHardwareFormat = nil
            lock.unlock()
            tearDown(engine: changedEngine, observer: oldObserver, removeTap: removeTap)
            onCaptureLost?()
        }
    }

    private func tearDown(engine: AVAudioEngine, observer: NSObjectProtocol?, removeTap: Bool = true) {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
        if removeTap {
            engine.inputNode.removeTap(onBus: 0)
        }
        engine.stop()
    }

    /// Polls for the next stable audio chunk ending inside a natural speech pause, leaving
    /// a trailing reserve in the live buffer. `offset` is the sum of previously consumed
    /// sample counts. Performs no I/O and never touches the audio callback path.
    func nextStableSegmentEnd(after offset: Int) -> Int? {
        guard offset >= 0 else { return nil }
        lock.lock()
        let snapshot = (recording && offset < samples.count) ? samples.slice(in: offset..<samples.count) : .empty
        lock.unlock()
        guard let relEnd = RecordingSegments.findStableSegmentEnd(in: snapshot, after: 0),
              snapshot.contains(from: relEnd, where: { abs($0) > 0.025 }) else { return nil }
        return offset + relEnd
    }

    func nextStableSegment(after offset: Int) -> [Float]? {
        guard offset >= 0 else { return nil }
        lock.lock()
        let snapshot = (recording && offset < samples.count) ? samples.slice(in: offset..<samples.count) : .empty
        lock.unlock()
        guard let relEnd = RecordingSegments.findStableSegmentEnd(in: snapshot, after: 0),
              snapshot.contains(from: relEnd, where: { abs($0) > 0.025 }) else { return nil }
        let segment = snapshot.dropFirst(0)
        var out: [Float] = []
        out.reserveCapacity(relEnd)
        var remaining = relEnd
        for piece in segment.pieces where remaining > 0 {
            let take = min(remaining, piece.count)
            out.append(contentsOf: piece.prefix(take))
            remaining -= take
        }
        return out
    }

    /// A copy of the live recording from `offset` on.
    func audio(from offset: Int) -> [Float] {
        let start = max(0, offset)
        lock.lock()
        let snapshot = start < samples.count ? samples.slice(in: start..<samples.count) : .empty
        lock.unlock()
        return snapshot.toArray()
    }

    /// Immutable chunked snapshot covering `range` without flattening or holding a CoW reference
    /// to the active tail.
    func sampleSlice(in range: Range<Int>) -> AudioChunkSlice? {
        lock.lock()
        let snapshot = recording ? samples.slice(in: range) : nil
        lock.unlock()
        return snapshot
    }

    /// Writes a segment of 16 kHz mono Float32 samples as a private 0600 temporary WAV file.
    func writeSegment(_ samples: [Float], in directory: URL) throws -> URL {
        try writeSegment(AudioChunkSlice(samples), in: directory)
    }

    func writeSegment(_ samples: AudioChunkSlice, in directory: URL) throws -> URL {
        guard !samples.isEmpty else {
            throw NSError(
                domain: "HewnAudio",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Recording segment was empty."]
            )
        }
        return try writeWav(samples: samples, in: directory, prefix: "hewn-rec")
    }

    func writeRecording(_ captured: [Float], in directory: URL, droppingFirst: Int = 0) throws -> URL {
        try writeRecording(AudioChunkSlice(captured), in: directory, droppingFirst: droppingFirst)
    }

    func writeRecording(_ captured: AudioChunkSlice, in directory: URL, droppingFirst: Int = 0) throws -> URL {
        let start = min(captured.count, max(0, droppingFirst))
        let slice = captured.dropFirst(start)
        guard slice.count >= Int(targetSampleRate * 0.15) else {
            throw NSError(
                domain: "HewnAudio",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Recording was too short to transcribe."]
            )
        }
        return try writeWav(samples: slice, in: directory, prefix: "hewn-rec")
    }

    func cancel() {
        _ = stopCapture(waitForTeardown: true)
    }

    private func writeWav(samples: AudioChunkSlice, in directory: URL, prefix: String) throws -> URL {
        let numSamples = samples.count
        let sampleRate = Int(targetSampleRate)
        precondition(sampleRate > 0 && sampleRate <= Int(UInt32.max / 2), "Invalid WAV sample rate")
        precondition(numSamples <= Int((UInt32.max - 36) / 2), "WAV sample count exceeds RIFF size limit")

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let filename = "\(prefix)-\(UUID().uuidString).wav"
        let url = directory.appendingPathComponent(filename)

        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else {
            throw NSError(
                domain: "HewnAudio",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Could not create temporary local audio file."]
            )
        }
        defer { close(fd) }

        func writeAll(_ base: UnsafeRawPointer, count: Int) throws {
            var written = 0
            while written < count {
                let n = write(fd, base.advanced(by: written), count - written)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 {
                    throw NSError(
                        domain: "HewnAudio",
                        code: 4,
                        userInfo: [NSLocalizedDescriptionKey: "Failed writing temporary local audio file."]
                    )
                }
                written += n
            }
        }

        // Stream PCM16 bytes through a fixed 64 KB buffer so long recordings avoid allocating a
        // second multi-MB contiguous WAV buffer on the heap.
        let maxChunkSamples = 32_768
        let chunkCap = max(1, min(numSamples, maxChunkSamples))
        let bufBytes = (numSamples <= maxChunkSamples) ? (44 + chunkCap * 2) : (chunkCap * 2)
        guard let raw = malloc(bufBytes) else {
            preconditionFailure("Failed to allocate WAV encode buffer")
        }
        defer { free(raw) }
        let base = raw.bindMemory(to: UInt8.self, capacity: bufBytes)

        do {
            Self.writeWavHeader(to: base, numSamples: numSamples, sampleRate: sampleRate)
            if numSamples <= maxChunkSamples {
                var out = base + 44
                for piece in samples.pieces {
                    piece.withUnsafeBufferPointer { src in
                        Self.encodePCM16Samples(src: src, to: out)
                        out += src.count * 2
                    }
                }
                try writeAll(raw, count: 44 + numSamples * 2)
            } else {
                try writeAll(raw, count: 44)
                var buffered = 0
                for piece in samples.pieces {
                    try piece.withUnsafeBufferPointer { src in
                        guard let srcBase = src.baseAddress else { return }
                        var offset = 0
                        while offset < src.count {
                            let take = min(src.count - offset, chunkCap - buffered)
                            let slice = UnsafeBufferPointer(start: srcBase.advanced(by: offset), count: take)
                            Self.encodePCM16Samples(src: slice, to: base + buffered * 2)
                            buffered += take
                            offset += take
                            if buffered == chunkCap {
                                try writeAll(raw, count: buffered * 2)
                                buffered = 0
                            }
                        }
                    }
                }
                if buffered > 0 {
                    try writeAll(raw, count: buffered * 2)
                }
            }
        } catch {
            unlink(url.path)
            throw error
        }
        return url
    }

    /// Returns the audio at once without flattening chunks. Stopping and releasing the engine
    /// takes tens of milliseconds and adds no audio, so by default it runs in the background while
    /// transcription starts.
    func stopCaptureChunks(waitForTeardown: Bool = false) -> AudioChunkSlice {
        lock.lock()
        captureGeneration &+= 1
        let eng = engine
        let hadTap = tapInstalled
        engine = nil
        tapInstalled = false
        let obs = configObserver
        configObserver = nil
        activeHardwareFormat = nil
        recording = false
        isRestarting = false
        hasReceivedBuffer = false
        steadyAudioStart = nil
        currentLevel = 0
        let captured = samples.drain()
        lock.unlock()

        if let eng {
            if waitForTeardown {
                tearDown(engine: eng, observer: obs, removeTap: hadTap)
            } else {
                teardown.run(on: lifecycleQueue) { self.tearDown(engine: eng, observer: obs, removeTap: hadTap) }
            }
        } else if let obs {
            NotificationCenter.default.removeObserver(obs)
        }
        return captured
    }

    func stopCapture(waitForTeardown: Bool = false) -> [Float] {
        stopCaptureChunks(waitForTeardown: waitForTeardown).toArray()
    }

    /// Per-tap converter so a late callback from a removed tap can never share mutable state
    /// with a newly installed tap.
    final class TapConverter: @unchecked Sendable {
        private let targetFormat: AVAudioFormat
        private var converter: AVAudioConverter?
        private var inputFormat: AVAudioFormat?
        private var outBuffer: AVAudioPCMBuffer?

        init(targetFormat: AVAudioFormat) {
            self.targetFormat = targetFormat
        }

        /// Scopes the borrowed sample pointer to `body` while explicitly extending the owning
        /// `AVAudioPCMBuffer`'s lifetime (either `buffer` on passthrough or the reused `outBuffer`
        /// on conversion), avoiding per-callback `[Float]` allocations on the audio tap thread.
        func withConvertedSamples(
            from buffer: AVAudioPCMBuffer,
            _ body: (UnsafeBufferPointer<Float>) -> Void
        ) {
            let format = buffer.format
            guard buffer.frameLength > 0, format.sampleRate > 0, format.channelCount > 0 else {
                return
            }
            if format.commonFormat == .pcmFormatFloat32,
               format.channelCount == 1,
               format.sampleRate == targetFormat.sampleRate,
               let ch = buffer.floatChannelData?[0] {
                withExtendedLifetime(buffer) {
                    body(UnsafeBufferPointer(start: ch, count: Int(buffer.frameLength)))
                }
                return
            }

            let activeConverter: AVAudioConverter?
            if let existing = converter,
               let cachedFormat = inputFormat,
               AudioRecorder.formatsMatch(cachedFormat, format) {
                activeConverter = existing
            } else {
                let created = AVAudioConverter(from: format, to: targetFormat)
                converter = created
                inputFormat = created == nil ? nil : format
                activeConverter = created
            }

            guard let activeConverter else { return }
            let ratio = targetFormat.sampleRate / format.sampleRate
            guard ratio.isFinite, ratio > 0 else { return }
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 32)
            guard capacity > 0 else { return }
            let out: AVAudioPCMBuffer
            if let existing = outBuffer, existing.frameCapacity >= capacity {
                out = existing
            } else {
                guard let created = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: max(capacity, 1024)) else {
                    return
                }
                outBuffer = created
                out = created
            }
            out.frameLength = 0
            var provided = false
            var error: NSError?
            activeConverter.convert(to: out, error: &error) { _, outStatus in
                if provided {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                provided = true
                outStatus.pointee = .haveData
                return buffer
            }
            if error != nil || out.frameLength == 0 {
                return
            }
            guard let ch = out.floatChannelData?[0] else { return }
            withExtendedLifetime(out) {
                body(UnsafeBufferPointer(start: ch, count: Int(out.frameLength)))
            }
        }
    }

    private static func hardwareFormatsMatch(_ a: AVAudioFormat?, _ b: AVAudioFormat?) -> Bool {
        guard let a, let b else { return false }
        return abs(a.sampleRate - b.sampleRate) < 1.0 && a.channelCount == b.channelCount
    }

    private static func formatsMatch(_ a: AVAudioFormat, _ b: AVAudioFormat) -> Bool {
        a.sampleRate == b.sampleRate &&
        a.channelCount == b.channelCount &&
        a.commonFormat == b.commonFormat &&
        a.isInterleaved == b.isInterleaved
    }

    @inline(__always)
    private static func writeWavHeader(to base: UnsafeMutablePointer<UInt8>, numSamples: Int, sampleRate: Int) {
        let dataSize = UInt32(numSamples * 2)
        let fileSize = UInt32(36) + dataSize

        @inline(__always) func putU32(_ offset: Int, _ value: UInt32) {
            base[offset] = UInt8(truncatingIfNeeded: value)
            base[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
            base[offset + 2] = UInt8(truncatingIfNeeded: value >> 16)
            base[offset + 3] = UInt8(truncatingIfNeeded: value >> 24)
        }
        @inline(__always) func putU16(_ offset: Int, _ value: UInt16) {
            base[offset] = UInt8(truncatingIfNeeded: value)
            base[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
        }

        // Write header as explicit little-endian bytes to stay alignment-safe and endian-independent.
        base[0] = 0x52; base[1] = 0x49; base[2] = 0x46; base[3] = 0x46 // "RIFF"
        putU32(4, fileSize)
        base[8] = 0x57; base[9] = 0x41; base[10] = 0x56; base[11] = 0x45 // "WAVE"
        base[12] = 0x66; base[13] = 0x6D; base[14] = 0x74; base[15] = 0x20 // "fmt "
        putU32(16, 16)
        putU16(20, 1) // PCM
        putU16(22, 1) // mono
        putU32(24, UInt32(sampleRate))
        putU32(28, UInt32(sampleRate * 2))
        putU16(32, 2) // block align
        putU16(34, 16) // bits per sample
        base[36] = 0x64; base[37] = 0x61; base[38] = 0x74; base[39] = 0x61 // "data"
        putU32(40, dataSize)
    }

    @inline(__always)
    private static func encodePCM16Samples(src: UnsafeBufferPointer<Float>, to dst: UnsafeMutablePointer<UInt8>) {
        guard let srcBase = src.baseAddress else { return }
        var out = dst
        for i in 0..<src.count {
            let clamped = max(-1.0, min(1.0, srcBase[i]))
            let bits = UInt16(bitPattern: Int16(clamped * 32767.0))
            out[0] = UInt8(truncatingIfNeeded: bits)
            out[1] = UInt8(truncatingIfNeeded: bits >> 8)
            out += 2
        }
    }

    static func encodePCM16Wav(samples: ArraySlice<Float>, sampleRate: Int) -> Data {
        let numSamples = samples.count
        precondition(sampleRate > 0 && sampleRate <= Int(UInt32.max / 2), "Invalid WAV sample rate")
        precondition(numSamples <= Int((UInt32.max - 36) / 2), "WAV sample count exceeds RIFF size limit")

        let totalBytes = 44 + numSamples * 2
        guard let raw = malloc(totalBytes) else {
            preconditionFailure("Failed to allocate WAV buffer")
        }
        let base = raw.bindMemory(to: UInt8.self, capacity: totalBytes)
        writeWavHeader(to: base, numSamples: numSamples, sampleRate: sampleRate)
        samples.withUnsafeBufferPointer { src in
            encodePCM16Samples(src: src, to: base + 44)
        }
        return Data(bytesNoCopy: raw, count: totalBytes, deallocator: .free)
    }
}
