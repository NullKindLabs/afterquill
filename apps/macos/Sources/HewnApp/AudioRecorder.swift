import AudioToolbox
import AVFoundation
import CoreAudio
import Dispatch
import Foundation
import IOKit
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
    let transport: AudioInputTransport
    let standIn: AudioStandInClass

    var id: String { uid }

    var displayLabel: String {
        if isBuiltIn { return "\(name) (Built-in)" }
        if isBluetooth { return "\(name) (Bluetooth)" }
        return name
    }

    init(
        uid: String,
        deviceID: AudioDeviceID,
        name: String,
        isBuiltIn: Bool,
        isBluetooth: Bool,
        transport: AudioInputTransport? = nil,
        standIn: AudioStandInClass = .ineligible
    ) {
        self.uid = uid
        self.deviceID = deviceID
        self.name = name
        self.isBuiltIn = isBuiltIn
        self.isBluetooth = isBluetooth
        self.standIn = standIn
        if let transport {
            self.transport = transport
        } else if isBuiltIn {
            self.transport = .builtIn
        } else if isBluetooth {
            self.transport = .bluetooth
        } else {
            self.transport = .unknown
        }
    }
}

enum AudioInputDevices {
    static let defaultsKey = "hewn.preferredMicrophoneUID"

    static func available() -> [AudioInputDevice] {
        var result: [AudioInputDevice] = []
        for id in allDeviceIDs() where hasInputChannels(id) {
            guard let uid = stringProperty(id, selector: kAudioDevicePropertyDeviceUID),
                  !uid.isEmpty,
                  let name = stringProperty(id, selector: kAudioObjectPropertyName),
                  !name.isEmpty,
                  !uid.hasPrefix("CADefaultDeviceAggregate"),
                  !name.hasPrefix("CADefaultDeviceAggregate") else {
                continue
            }
            let rawTransport = transportType(id)
            let transport = transport(forRawType: rawTransport)
            result.append(AudioInputDevice(
                uid: uid,
                deviceID: id,
                name: name,
                isBuiltIn: transport == .builtIn,
                isBluetooth: transport == .bluetooth,
                transport: transport,
                standIn: AudioStandInClass.classify(
                    uid: uid,
                    transport: transport,
                    isJackInput: transport == .builtIn && isJackInput(id),
                    isWiredExternal: isWiredExternal(rawTransport)
                )
            ))
        }
        return result.sorted { lhs, rhs in
            if lhs.isBuiltIn != rhs.isBuiltIn { return lhs.isBuiltIn }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    static func builtInDevice(in devices: [AudioInputDevice] = available()) -> AudioInputDevice? {
        devices.first { $0.standIn == .appleBuiltIn }
    }

    static func resolvedDevices() -> [AudioResolvedDevice] {
        resolvedDevices(in: available(), defaultID: defaultInputDeviceID())
    }

    static func resolvedDevices(in devices: [AudioInputDevice], defaultID: AudioDeviceID?) -> [AudioResolvedDevice] {
        devices.map { device in
            AudioResolvedDevice(
                deviceID: device.deviceID,
                transport: device.transport,
                hasInputChannels: true,
                isDefaultInput: device.deviceID == defaultID,
                standIn: device.standIn
            )
        }
    }

    static func defaultResolvedInputDevice() -> AudioResolvedDevice? {
        guard let id = defaultInputDeviceID() else { return nil }
        return AudioResolvedDevice(
            deviceID: id,
            transport: transport(forRawType: transportType(id)),
            hasInputChannels: hasInputChannels(id),
            isDefaultInput: true
        )
    }

    /// Resolves a device UID even if it has zero input channels so the session controller can
    /// distinguish `.noInputChannels` from `.deviceUnavailable`.
    static func resolvedDevice(uid: String) -> AudioResolvedDevice? {
        guard !uid.isEmpty else { return nil }
        let defaultID = defaultInputDeviceID()
        for id in allDeviceIDs() {
            guard let deviceUID = stringProperty(id, selector: kAudioDevicePropertyDeviceUID),
                  deviceUID == uid else {
                continue
            }
            return AudioResolvedDevice(
                deviceID: id,
                transport: transport(forRawType: transportType(id)),
                hasInputChannels: hasInputChannels(id),
                isDefaultInput: id == defaultID
            )
        }
        return nil
    }

    static func defaultInputDeviceID() -> AudioDeviceID? {
        defaultDeviceID(kAudioHardwarePropertyDefaultInputDevice)
    }

    /// True when `AVAudioEngine` would touch a Bluetooth device while recording from `selected`
    /// (`nil` means System default). Reads only a few cached properties.
    static func routeNeedsInputOnlyCapture(selected: AudioDeviceID?) -> Bool {
        CaptureRoutePolicy.needsInputOnly(
            selectedInput: selected.map(transport(forDeviceID:)),
            defaultInput: defaultInputDeviceID().map(transport(forDeviceID:)),
            defaultOutput: defaultDeviceID(kAudioHardwarePropertyDefaultOutputDevice).map(transport(forDeviceID:))
        )
    }

    private static func defaultDeviceID(_ selector: AudioObjectPropertySelector) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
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

    static func transport(forDeviceID deviceID: AudioDeviceID) -> AudioInputTransport {
        transport(forRawType: transportType(deviceID))
    }

    static func transport(forRawType value: UInt32) -> AudioInputTransport {
        switch value {
        case kAudioDeviceTransportTypeBuiltIn:
            return .builtIn
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return .bluetooth
        case kAudioDeviceTransportTypeUSB:
            return .usb
        case kAudioDeviceTransportTypeAggregate:
            return .aggregate
        case kAudioDeviceTransportTypeVirtual:
            return .virtual
        case 0:
            return .unknown
        default:
            return .other
        }
    }

    /// Wired transports that carry a real microphone. Leaves out AirPlay and an iPhone's microphone,
    /// which would wake another device.
    private static func isWiredExternal(_ value: UInt32) -> Bool {
        switch value {
        case kAudioDeviceTransportTypeThunderbolt, kAudioDeviceTransportTypeFireWire,
             kAudioDeviceTransportTypePCI, kAudioDeviceTransportTypeAVB:
            return true
        default:
            return false
        }
    }

    /// Older Macs report the headphone jack as a data source of a built-in device.
    private static func isJackInput(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var source: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &source) == noErr else { return false }
        return source == 0x656D_6963 /* 'emic' */ || source == 0x6C69_6E65 /* 'line' */
    }

    /// Reads the live hardware input stream format directly from the AudioUnit because
    /// `AVAudioInputNode.outputFormat(forBus: 0)` can stay stale after switching devices.
    static func inputHardwareFormat(for inputNode: AVAudioInputNode) -> AVAudioFormat? {
        guard let audioUnit = inputNode.audioUnit, var asbd = inputHardwareFormat(of: audioUnit) else { return nil }
        return AVAudioFormat(streamDescription: &asbd)
    }

    static func inputHardwareFormat(of audioUnit: AudioUnit) -> AudioStreamBasicDescription? {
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
              asbd.mSampleRate.isFinite,
              asbd.mSampleRate > 0,
              asbd.mChannelsPerFrame > 0 else {
            return nil
        }
        return asbd
    }

    /// Reads back the AudioDeviceID currently bound to the input AudioUnit.
    static func effectiveDeviceID(for inputNode: AVAudioInputNode) -> AudioDeviceID? {
        inputNode.audioUnit.flatMap(effectiveDeviceID(of:))
    }

    static func effectiveDeviceID(of audioUnit: AudioUnit) -> AudioDeviceID? {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioUnitGetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &deviceID,
            &size
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    @discardableResult
    static func apply(deviceID: AudioDeviceID, to inputNode: AVAudioInputNode) -> OSStatus {
        guard let audioUnit = inputNode.audioUnit else { return kAudioUnitErr_NoConnection }
        return apply(deviceID: deviceID, to: audioUnit)
    }

    static func apply(deviceID: AudioDeviceID, to audioUnit: AudioUnit) -> OSStatus {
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

    private static func allDeviceIDs() -> [AudioDeviceID] {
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
        return ids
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

/// Read-only CoreAudio enumeration snapshot. Run `discover()` off the main actor.
struct AudioInputDeviceSnapshot: Equatable, Sendable {
    let devices: [AudioInputDevice]
    let defaultInput: AudioInputDevice?
    let standIn: AudioInputDevice?
    var bluetoothDefaultMic: Bool { defaultInput?.isBluetooth == true }

    static func discover() -> AudioInputDeviceSnapshot {
        let devices = AudioInputDevices.available()
        let defaultID = AudioInputDevices.defaultInputDeviceID()
        let current = devices.first { $0.deviceID == defaultID }
        var replacement: AudioInputDevice?
        if current?.isBluetooth == true {
            let inputs = AudioInputDevices.resolvedDevices(in: devices, defaultID: defaultID)
            let choice = AudioStandInClass.pick(from: inputs, lidClosed: LaptopLid.isClosed())
            replacement = devices.first { $0.deviceID == choice?.deviceID }
        }
        return AudioInputDeviceSnapshot(devices: devices, defaultInput: current, standIn: replacement)
    }
}

/// Runs slow audio engine teardown away from the caller.
/// Retained for existing `RecordingSegmentsTests` compatibility.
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

enum LaptopLid {
    /// Reads the clamshell state. A desktop Mac has none, so an unreadable state means not closed.
    static func isClosed() -> Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != IO_OBJECT_NULL else { return false }
        defer { IOObjectRelease(root) }
        let state = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)
        return state?.takeRetainedValue() as? Bool ?? false
    }
}

/// AVAudioEngine-backed engine adapter for `AudioCaptureSessionController`. Used while no Bluetooth
/// device is in the route; otherwise see `InputOnlyCaptureEngine`.
private final class AVAudioCaptureEngine: AudioCaptureEngine, @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let targetFormat: AVAudioFormat
    private let lock = NSLock()
    private var observer: NSObjectProtocol?
    private var tapInstalled = false

    init(targetSampleRate: Double) {
        self.targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: 1,
            interleaved: false
        )!
    }

    func setConfigurationChangeHandler(_ handler: @escaping @Sendable () -> Void) {
        removeConfigurationChangeHandler()
        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { _ in
            handler()
        }
        lock.lock()
        self.observer = observer
        lock.unlock()
    }

    func removeConfigurationChangeHandler() {
        lock.lock()
        let existing = observer
        observer = nil
        lock.unlock()
        if let existing {
            NotificationCenter.default.removeObserver(existing)
        }
    }

    func applyInputDevice(deviceID: UInt32) -> Int32 {
        AudioInputDevices.apply(deviceID: deviceID, to: engine.inputNode)
    }

    func effectiveInputDeviceID() -> UInt32? {
        AudioInputDevices.effectiveDeviceID(for: engine.inputNode)
    }

    func effectiveInputTransport() -> AudioInputTransport {
        guard let deviceID = effectiveInputDeviceID() else { return .unknown }
        return AudioInputDevices.transport(forDeviceID: deviceID)
    }

    func inputFormat() -> AudioStreamSpec? {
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
        let spec = AudioStreamSpec(sampleRate: source.sampleRate, channelCount: Int(source.channelCount))
        return spec.isValid ? spec : nil
    }

    func isRunning() -> Bool {
        engine.isRunning
    }

    func installTap(
        format: AudioStreamSpec,
        bufferHandler: @escaping @Sendable (UnsafeBufferPointer<Float>, AudioStreamSpec) -> Void
    ) throws {
        guard format.isValid else {
            throw AudioBackendError.failure(
                reason: .invalidFormat,
                message: "No microphone input device is available.",
                domain: "HewnAudio",
                code: 1,
                recoverable: true
            )
        }
        // Cap at stereo so 3/4/8-channel interfaces produce a valid standard PCM format.
        guard let tapFormat = AVAudioFormat(
            standardFormatWithSampleRate: format.sampleRate,
            channels: AVAudioChannelCount(min(format.channelCount, 2))
        ) else {
            throw AudioBackendError.failure(
                reason: .invalidFormat,
                message: "Could not negotiate microphone format.",
                domain: "HewnAudio",
                code: 5,
                recoverable: true
            )
        }

        // Remove any prior tap exactly once before installing a replacement.
        removeTap()

        let input = engine.inputNode
        let tapConverter = AudioRecorder.TapConverter(targetFormat: targetFormat)
        var tapError: NSError?
        let installed = HewnInstallTapSafely(input, 0, 1024, tapFormat, { buffer, _ in
            let bufFormat = buffer.format
            guard buffer.frameLength > 0,
                  bufFormat.sampleRate.isFinite,
                  bufFormat.sampleRate > 0,
                  bufFormat.channelCount > 0 else {
                return
            }
            let spec = AudioStreamSpec(
                sampleRate: bufFormat.sampleRate,
                channelCount: Int(bufFormat.channelCount)
            )
            guard spec.isValid else { return }
            tapConverter.withConvertedSamples(from: buffer) { bufferHandler($0, spec) }
        }, &tapError)
        guard installed else {
            let ns = tapError ?? NSError(
                domain: "HewnAudio",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "Audio device format changed while starting capture."]
            )
            throw AudioBackendError.failure(
                reason: .tapInstallFailed,
                message: ns.localizedDescription,
                domain: ns.domain,
                code: ns.code,
                recoverable: ns.domain == "HewnAudio" && ns.code == 5
            )
        }

        lock.lock()
        tapInstalled = true
        lock.unlock()
    }

    func removeTap() {
        lock.lock()
        let hadTap = tapInstalled
        tapInstalled = false
        lock.unlock()
        if hadTap {
            engine.inputNode.removeTap(onBus: 0)
        }
    }

    func prepare() {
        engine.prepare()
    }

    func start() throws {
        do {
            try engine.start()
        } catch {
            let ns = error as NSError
            throw AudioBackendError.failure(
                reason: .engineStartFailed,
                message: ns.localizedDescription,
                domain: ns.domain,
                code: ns.code,
                recoverable: true
            )
        }
    }

    func stop() {
        engine.stop()
    }
}

private struct SystemCaptureBackend: AudioCaptureBackend {
    let targetSampleRate: Double

    func availableDevices() -> [AudioResolvedDevice] {
        AudioInputDevices.resolvedDevices()
    }

    func defaultInputDevice() -> AudioResolvedDevice? {
        AudioInputDevices.defaultResolvedInputDevice()
    }

    func resolveDevice(uid: String) -> AudioResolvedDevice? {
        AudioInputDevices.resolvedDevice(uid: uid)
    }

    func isLidClosed() -> Bool {
        LaptopLid.isClosed()
    }

    func makeEngine() -> any AudioCaptureEngine {
        RoutedCaptureEngine(
            makeStandard: { [targetSampleRate] in AVAudioCaptureEngine(targetSampleRate: targetSampleRate) },
            makeInputOnly: { [targetSampleRate] in InputOnlyCaptureEngine(targetSampleRate: targetSampleRate) },
            needsInputOnly: { AudioInputDevices.routeNeedsInputOnlyCapture(selected: $0) }
        )
    }
}

/// Captures microphone audio into a bounded 120-second 16 kHz mono Float32 buffer and writes
/// a private 0600 temporary WAV file when stopped. RMS amplitude is emitted only while recording.
///
/// All session identity, route validation, configuration-change coalescing, startup/recovery
/// deadlines, and exact-once teardown are owned by `AudioCaptureSessionController`.
final class AudioRecorder: AudioSessionRecording, @unchecked Sendable {
    struct CaptureHealth: Sendable {
        let isRecording: Bool
        let isRestarting: Bool
        let hasReceivedBuffer: Bool
        let lastBufferTime: TimeInterval
    }

    private let targetSampleRate = 16_000.0
    private let lock = NSLock()
    private let sessionController: AudioCaptureSessionController
    private var preferredDeviceUID: String?
    private var avoidsBluetoothDefault = true

    var onLevel: (@Sendable (Float) -> Void)? {
        get { sessionController.onLevel }
        set { sessionController.onLevel = newValue }
    }

    var onCaptureLost: (@Sendable () -> Void)? {
        get { sessionController.onCaptureLost }
        set { sessionController.onCaptureLost = newValue }
    }

    var onMaxDurationReached: (@Sendable () -> Void)? {
        get { sessionController.onMaxDurationReached }
        set { sessionController.onMaxDurationReached = newValue }
    }

    var onSessionEvent: (@Sendable (AudioCaptureEvent) -> Void)? {
        get { sessionController.onSessionEvent }
        set { sessionController.onSessionEvent = newValue }
    }

    init(
        backend: (any AudioCaptureBackend)? = nil,
        config: AudioCaptureConfig = AudioCaptureConfig(),
        clock: any AudioCaptureClock = SystemAudioCaptureClock(),
        lifecycleScheduler: any AudioCaptureScheduler = DispatchAudioCaptureScheduler(
            queue: DispatchQueue(label: "dev.nullkind.hewn.audio.lifecycle")
        ),
        deadlineScheduler: any AudioCaptureScheduler = DispatchAudioCaptureScheduler(
            queue: DispatchQueue(label: "dev.nullkind.hewn.audio.deadline")
        ),
        eventDispatcher: AudioCaptureSessionController.EventDispatcher? = nil
    ) {
        let resolvedBackend = backend ?? SystemCaptureBackend(targetSampleRate: config.targetSampleRate)
        self.sessionController = AudioCaptureSessionController(
            backend: resolvedBackend,
            config: config,
            clock: clock,
            lifecycleScheduler: lifecycleScheduler,
            deadlineScheduler: deadlineScheduler,
            eventDispatcher: eventDispatcher
        )
    }

    func setPreferredDeviceUID(_ uid: String?) {
        lock.lock()
        preferredDeviceUID = (uid?.isEmpty == true) ? nil : uid
        lock.unlock()
    }

    /// Applies to the next session, and only while no microphone is pinned.
    func setAvoidBluetoothMicrophone(_ avoid: Bool) {
        lock.lock()
        avoidsBluetoothDefault = avoid
        lock.unlock()
    }

    private func currentAvoidsBluetoothDefault() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return avoidsBluetoothDefault
    }

    private func currentPreferredDeviceUID() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return preferredDeviceUID
    }

    func isRecording() -> Bool {
        sessionController.isRecording()
    }

    func latestLevel() -> Float {
        sessionController.latestLevel()
    }

    /// Monotonic uptime of the most recent audio buffer (or recording start before the first
    /// buffer). Used by AppState to detect a stalled capture safely.
    func lastBufferTime() -> TimeInterval {
        sessionController.lastBufferTime()
    }

    /// Atomic snapshot of capture state for the stall watchdog.
    func captureHealth() -> CaptureHealth {
        let snap = sessionController.snapshot()
        return CaptureHealth(
            isRecording: snap.phase.isActive,
            isRestarting: snap.phase == .recovering || (snap.phase == .starting && snap.retryCount > 0),
            hasReceivedBuffer: snap.hasReceivedBuffer,
            lastBufferTime: snap.lastBufferTime
        )
    }

    func sessionSnapshot() -> AudioCaptureSnapshot {
        sessionController.snapshot()
    }

    /// Non-blocking session start using the currently configured preferred microphone UID.
    @discardableResult
    func startSession(gestureID: String? = nil) -> AudioCaptureSessionHandle {
        startSession(gestureID: gestureID, requestedUID: currentPreferredDeviceUID())
    }

    /// Non-blocking session start with an explicit requested UID (`nil` or `""` means System default).
    @discardableResult
    func startSession(gestureID: String?, requestedUID: String?) -> AudioCaptureSessionHandle {
        sessionController.startSession(
            gestureID: gestureID,
            requestedUID: requestedUID,
            avoidBluetoothDefault: currentAvoidsBluetoothDefault()
        )
    }

    @discardableResult
    func stopSession(
        reason: AudioCaptureCancelReason = .releasedDuringStartup,
        waitForTeardown: Bool = false
    ) -> AudioCaptureOutcome? {
        sessionController.stopSession(reason: reason, waitForTeardown: waitForTeardown)
    }

    func shutdown() { sessionController.shutdown() }

    @discardableResult
    func cancelSession(waitForTeardown: Bool = false) -> AudioCaptureOutcome? {
        sessionController.cancelSession(waitForTeardown: waitForTeardown)
    }

    /// Legacy synchronous start wrapper kept build-compatible with callers not yet migrated to
    /// `startSession(...)`. Runs device binding and engine startup on `lifecycleQueue` and enforces
    /// the startup deadline even if `AVAudioEngine.start()` blocks.
    func start() throws {
        try sessionController.startSynchronously(
            gestureID: nil,
            requestedUID: currentPreferredDeviceUID(),
            avoidBluetoothDefault: currentAvoidsBluetoothDefault()
        )
    }

    /// Polls for the next stable audio chunk ending inside a natural speech pause, leaving
    /// a trailing reserve in the live buffer. `offset` is the sum of previously consumed
    /// sample counts. Performs no I/O and never touches the audio callback path.
    func nextStableSegment(after offset: Int) -> [Float]? {
        let snapshot = isRecording() ? sessionController.audio(from: 0) : []
        guard let end = RecordingSegments.findStableSegmentEnd(in: snapshot, after: offset),
              snapshot[end...].contains(where: { abs($0) > 0.025 }) else { return nil }
        return Array(snapshot[offset..<end])
    }

    /// A copy of the live recording from `offset` on.
    func audio(from offset: Int) -> [Float] {
        sessionController.audio(from: offset)
    }

    typealias SampleBuffer = CaptureSampleBuffer

    func sampleSlice(in range: Range<Int>) -> AudioChunkSlice? {
        sessionController.sampleSlice(in: range)
    }

    func nextStableSegmentEnd(after offset: Int) -> Int? {
        guard offset >= 0, let snapshot = sessionController.sampleSlice(from: offset),
              let end = RecordingSegments.findStableSegmentEnd(in: snapshot, after: 0),
              snapshot.contains(from: end, where: { abs($0) > 0.025 }) else { return nil }
        return offset + end
    }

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
        _ = sessionController.cancelSession(waitForTeardown: true)
    }

    /// Returns the audio at once. Stopping and releasing the engine runs in the background by
    /// default while transcription starts, serialized behind the single session controller.
    func stopCapture(waitForTeardown: Bool = false) -> [Float] {
        sessionController.stopCapture(waitForTeardown: waitForTeardown)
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
            guard buffer.frameLength > 0, format.sampleRate.isFinite, format.sampleRate > 0, format.channelCount > 0 else {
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
