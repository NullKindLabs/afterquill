import Dispatch
import Foundation

/// Safe, non-PII classification of an audio input device's transport.
/// Never records raw device UIDs, device names, audio samples, or transcript text.
enum AudioInputTransport: String, Codable, Equatable, Sendable {
    case systemDefault
    case builtIn
    case bluetooth
    case usb
    case aggregate
    case virtual
    case other
    case unknown
}

/// Whether a device can replace a Bluetooth system default microphone.
enum AudioStandInClass: Equatable, Sendable {
    /// The Mac's own microphone. It records only silence while the lid is closed.
    case appleBuiltIn
    /// Another physical microphone, such as a USB one or a webcam.
    case external
    /// Bluetooth, virtual, aggregate, headphone jack, iPhone, or a driver that only claims to be built in.
    case ineligible

    static func classify(
        uid: String,
        transport: AudioInputTransport,
        isJackInput: Bool = false,
        isWiredExternal: Bool = false
    ) -> AudioStandInClass {
        guard !isJackInput, !uid.lowercased().contains("headphone") else { return .ineligible }
        switch transport {
        case .builtIn:
            // Some third-party drivers report the built-in transport, so check Apple's own UIDs too.
            let isApple = (uid.hasPrefix("BuiltIn") && uid.hasSuffix("Device"))
                || uid.hasPrefix("AppleHDAEngineInput:")
            return isApple ? .appleBuiltIn : .ineligible
        case .usb:
            return .external
        case .other:
            return isWiredExternal ? .external : .ineligible
        case .bluetooth, .aggregate, .virtual, .systemDefault, .unknown:
            return .ineligible
        }
    }

    /// Picks the replacement for a Bluetooth default, or `nil` when Bluetooth is the only real input.
    static func pick(from devices: [AudioResolvedDevice], lidClosed: Bool) -> AudioResolvedDevice? {
        let usable = devices.filter(\.hasInputChannels)
        if !lidClosed, let builtIn = usable.first(where: { $0.standIn == .appleBuiltIn }) {
            return builtIn
        }
        return usable.first { $0.standIn == .external }
    }
}

/// Platform-independent description of a resolved audio input device.
struct AudioResolvedDevice: Equatable, Sendable {
    let deviceID: UInt32
    let transport: AudioInputTransport
    let hasInputChannels: Bool
    let isDefaultInput: Bool
    var standIn: AudioStandInClass = .ineligible
}

/// Hardware or buffer stream specification validated before installing a tap or retaining audio.
struct AudioStreamSpec: Equatable, Sendable {
    let sampleRate: Double
    let channelCount: Int

    var isValid: Bool {
        sampleRate.isFinite && sampleRate > 0 && channelCount > 0
    }

    func matches(_ other: AudioStreamSpec) -> Bool {
        abs(sampleRate - other.sampleRate) < 1.0 && channelCount == other.channelCount
    }
}

/// Initial tuning values for startup, route-change coalescing, recovery, and stall detection.
struct AudioCaptureConfig: Equatable, Sendable {
    var targetSampleRate: Double = 16_000.0
    var maxDurationSeconds: Double = 120.0
    /// Coalesces back-to-back configuration notifications before inspecting/rebuilding the route.
    var routeStabilitySeconds: TimeInterval = 0.15
    /// Start errors retried on a settled route (2 retries = 3 total attempts). A route that is still
    /// changing, or a Bluetooth route, retries until the start or recovery deadline instead.
    var maxRetries: Int = 2
    /// Safety limit on rebuilds inside one deadline. `routeStabilitySeconds` and
    /// `retryDelaySeconds` already space them, so the deadline normally comes first.
    var maxRouteRebuilds: Int = 40
    /// How long after a route change start errors still count as part of that change.
    var routeSettleSeconds: TimeInterval = 1.0
    /// Longest wait for the first buffer from a stand-in before using the Bluetooth default instead.
    var standInFirstBufferSeconds: TimeInterval = 1.5
    /// Total wall-clock budget from start request until the first valid nonempty buffer.
    var startDeadlineSeconds: TimeInterval = 5.0
    /// Total wall-clock budget for a mid-capture recovery sequence.
    var recoveryDeadlineSeconds: TimeInterval = 5.0
    /// Longest wait for real sound on a Bluetooth route before `.firstBuffer` is reported anyway.
    var bluetoothSilenceCapSeconds: TimeInterval = 0.6
    /// Continuous healthy audio required before resetting the mid-capture retry budget.
    var steadyAudioResetSeconds: TimeInterval = 3.0
    /// Delay between consecutive retry attempts after a recoverable start error.
    var retryDelaySeconds: TimeInterval = 0.2
    /// Recommended stall watchdog threshold once audio buffers have begun arriving.
    var stallTimeoutSeconds: TimeInterval = 2.0
}

enum AudioCaptureFailureReason: String, Codable, Equatable, Sendable {
    case deviceUnavailable
    case noInputChannels
    case deviceSelectionFailed
    case deviceMismatch
    case invalidFormat
    case tapInstallFailed
    case engineStartFailed
    case startDeadlineExpired
    case previousTeardownPending
    case retriesExhausted
    case noAudioReceived
    case streamInterrupted
    case engineStopped
}

struct AudioCaptureFailure: Equatable, Sendable {
    let reason: AudioCaptureFailureReason
    let message: String
    let errorDomain: String?
    let errorCode: Int?
    let suggestBuiltInMic: Bool
    let isRecoverable: Bool
}

enum AudioCaptureCancelReason: String, Codable, Equatable, Sendable {
    case releasedDuringStartup
    case cancelled
    case superseded
}

enum AudioRetryReason: String, Codable, Equatable, Sendable {
    case formatNegotiation
    case configurationChange
    case engineStopped
    case startError
    case missingBuffers
}

enum AudioCapturePhase: String, Codable, Equatable, Sendable {
    case idle
    case starting
    case listening
    case recovering
    case finished
    case interrupted
    case failed
    case cancelled

    var isActive: Bool {
        switch self {
        case .starting, .listening, .recovering:
            return true
        case .idle, .finished, .interrupted, .failed, .cancelled:
            return false
        }
    }

    var isTerminal: Bool {
        switch self {
        case .finished, .interrupted, .failed, .cancelled:
            return true
        case .idle, .starting, .listening, .recovering:
            return false
        }
    }

    var allowsBuffers: Bool {
        switch self {
        case .starting, .listening, .recovering:
            return true
        case .idle, .finished, .interrupted, .failed, .cancelled:
            return false
        }
    }
}

struct AudioFormatChangeRecord: Codable, Equatable, Sendable {
    let at: TimeInterval
    let generation: UInt64
    let sampleRate: Double
    let channelCount: Int
}

struct AudioRetryRecord: Codable, Equatable, Sendable {
    let at: TimeInterval
    let generation: UInt64
    let attempt: Int
    let reason: AudioRetryReason
    let errorDomain: String?
    let errorCode: Int?
}

struct AudioDiagnosticEntry: Codable, Equatable, Sendable {
    let at: TimeInterval
    let kind: String
    let generation: UInt64
    let threadIsMain: Bool
    let retryReason: AudioRetryReason?
    let errorDomain: String?
    let errorCode: Int?
}

/// Safe monotonic diagnostics for a single capture session. Contains no audio, transcript,
/// clipboard contents, or raw device identifiers.
struct AudioCaptureDiagnostics: Codable, Equatable, Sendable {
    static let maxEvents = 64
    static let maxFormatChanges = 32

    let sessionID: UInt64
    let gestureID: String?
    let generation: UInt64
    var requestedTransport: AudioInputTransport
    var actualTransport: AudioInputTransport
    let startRequestedAt: TimeInterval
    var engineCreatedAt: TimeInterval?
    var startReturnedAt: TimeInterval?
    var firstBufferAt: TimeInterval?
    /// First sample above digital silence; `nil` when the whole recording was silent.
    var firstNonZeroAt: TimeInterval? = nil
    var lastBufferAt: TimeInterval?
    var stoppedAt: TimeInterval?
    var frameCount: Int
    var retryCount: Int
    var lastRouteIssue: String? = nil
    var maxBufferGap: TimeInterval? = nil
    var formatChanges: [AudioFormatChangeRecord]
    var retries: [AudioRetryRecord]
    var events: [AudioDiagnosticEntry]
    var errorDomain: String?
    var errorCode: Int?

    mutating func appendEvent(
        at time: TimeInterval,
        kind: String,
        generation: UInt64,
        retryReason: AudioRetryReason? = nil,
        errorDomain: String? = nil,
        errorCode: Int? = nil
    ) {
        if events.count >= Self.maxEvents {
            events.removeFirst(events.count - Self.maxEvents + 1)
        }
        events.append(AudioDiagnosticEntry(
            at: time,
            kind: kind,
            generation: generation,
            threadIsMain: Thread.isMainThread,
            retryReason: retryReason,
            errorDomain: errorDomain,
            errorCode: errorCode
        ))
    }

    mutating func appendFormatChange(at time: TimeInterval, generation: UInt64, spec: AudioStreamSpec) {
        if formatChanges.count >= Self.maxFormatChanges {
            formatChanges.removeFirst(formatChanges.count - Self.maxFormatChanges + 1)
        }
        formatChanges.append(AudioFormatChangeRecord(
            at: time,
            generation: generation,
            sampleRate: spec.sampleRate,
            channelCount: spec.channelCount
        ))
    }
}

struct AudioCaptureSessionHandle: Equatable, Sendable {
    let sessionID: UInt64
    let gestureID: String?
    let generation: UInt64
}

struct AudioCaptureSnapshot: Equatable, Sendable {
    let sessionID: UInt64?
    let gestureID: String?
    let generation: UInt64
    let phase: AudioCapturePhase
    let hasReceivedBuffer: Bool
    let frameCount: Int
    let lastBufferTime: TimeInterval
    let requestedTransport: AudioInputTransport
    let actualTransport: AudioInputTransport
    let activeFormat: AudioStreamSpec?
    let retryCount: Int
    let isEngineInFlight: Bool
    let lastFailure: AudioCaptureFailure?
    let recommendedWatchdogTimeout: TimeInterval
}

struct AudioCaptureResult: Equatable, Sendable {
    let sessionID: UInt64
    let chunks: AudioChunkSlice
    var samples: [Float] { chunks.toArray() }
    let frameCount: Int
    let requestedTransport: AudioInputTransport
    let actualTransport: AudioInputTransport
    let reachedMaxDuration: Bool
    let diagnostics: AudioCaptureDiagnostics
    /// False when every captured sample was digital silence, for example from a muted microphone.
    var hasNonZeroAudio: Bool = true
    /// Set only for an all-silent recording that the built-in microphone could have avoided.
    var suggestBuiltInMic: Bool = false
    /// Recorded from another microphone in place of the Bluetooth system default.
    var skippedBluetoothDefault: Bool = false

    var hasUsableAudio: Bool {
        frameCount > 0 && !chunks.isEmpty
    }

    /// What to tell the user when there is nothing to transcribe.
    var missingAudioMessage: String {
        guard hasUsableAudio else { return "Microphone didn’t start" }
        if skippedBluetoothDefault {
            return "Afterquill skipped your Bluetooth microphone, and the one it used recorded only silence. Check that it isn’t muted, or choose your Bluetooth microphone in Dictation settings."
        }
        return suggestBuiltInMic
            ? "The microphone recorded only silence. Check that it isn’t muted, or switch to the built-in microphone."
            : "The microphone recorded only silence. Check that it isn’t muted, or choose another microphone."
    }
}

enum AudioCaptureOutcome: Equatable, Sendable {
    case finished(AudioCaptureResult)
    case interrupted(
        sessionID: UInt64,
        failure: AudioCaptureFailure,
        partialSamples: [Float],
        diagnostics: AudioCaptureDiagnostics
    )
    case failed(
        sessionID: UInt64,
        failure: AudioCaptureFailure,
        diagnostics: AudioCaptureDiagnostics
    )
    case cancelled(
        sessionID: UInt64,
        reason: AudioCaptureCancelReason,
        diagnostics: AudioCaptureDiagnostics
    )
}

enum AudioCaptureEvent: Equatable, Sendable {
    case starting(
        sessionID: UInt64,
        gestureID: String?,
        requestedTransport: AudioInputTransport,
        at: TimeInterval
    )
    /// The microphone is listening. Sent with the first buffer, except on a Bluetooth route, where it
    /// waits for the first non-zero sample or `bluetoothSilenceCapSeconds`.
    case firstBuffer(
        sessionID: UInt64,
        gestureID: String?,
        actualTransport: AudioInputTransport,
        format: AudioStreamSpec,
        frameCount: Int,
        at: TimeInterval
    )
    case recovering(
        sessionID: UInt64,
        attempt: Int,
        reason: AudioRetryReason,
        at: TimeInterval
    )
    case recovered(
        sessionID: UInt64,
        actualTransport: AudioInputTransport,
        format: AudioStreamSpec,
        at: TimeInterval
    )
    case maxDurationReached(sessionID: UInt64, at: TimeInterval)
    case interrupted(
        sessionID: UInt64,
        failure: AudioCaptureFailure,
        partialFrameCount: Int,
        partialSamples: [Float],
        diagnostics: AudioCaptureDiagnostics
    )
    case finished(AudioCaptureResult)
    case failed(
        sessionID: UInt64,
        failure: AudioCaptureFailure,
        diagnostics: AudioCaptureDiagnostics
    )
    case cancelled(
        sessionID: UInt64,
        reason: AudioCaptureCancelReason,
        diagnostics: AudioCaptureDiagnostics
    )
}

/// Testable session interface implemented by `AudioRecorder` and fake recorders in AppState tests.
protocol AudioSessionRecording: AnyObject, Sendable {
    var onSessionEvent: (@Sendable (AudioCaptureEvent) -> Void)? { get set }

    @discardableResult
    func startSession(gestureID: String?, requestedUID: String?) -> AudioCaptureSessionHandle

    @discardableResult
    func stopSession(reason: AudioCaptureCancelReason, waitForTeardown: Bool) -> AudioCaptureOutcome?

    @discardableResult
    func cancelSession(waitForTeardown: Bool) -> AudioCaptureOutcome?

    func sessionSnapshot() -> AudioCaptureSnapshot
}

enum AudioBackendError: Error, Sendable {
    case failure(
        reason: AudioCaptureFailureReason,
        message: String,
        domain: String?,
        code: Int?,
        recoverable: Bool
    )
}

protocol AudioCaptureClock: Sendable {
    func now() -> TimeInterval
}

struct SystemAudioCaptureClock: AudioCaptureClock {
    func now() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }
}

protocol AudioCaptureCancellable: AnyObject, Sendable {
    func cancel()
}

protocol AudioCaptureScheduler: Sendable {
    @discardableResult
    func schedule(after delay: TimeInterval, _ action: @escaping @Sendable () -> Void) -> any AudioCaptureCancellable
}

private final class DispatchWorkItemCancellable: AudioCaptureCancellable, @unchecked Sendable {
    private let lock = NSLock()
    private var item: DispatchWorkItem?

    init(_ item: DispatchWorkItem) {
        self.item = item
    }

    func cancel() {
        lock.lock()
        let work = item
        item = nil
        lock.unlock()
        work?.cancel()
    }
}

final class DispatchAudioCaptureScheduler: AudioCaptureScheduler, @unchecked Sendable {
    private let queue: DispatchQueue

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    @discardableResult
    func schedule(after delay: TimeInterval, _ action: @escaping @Sendable () -> Void) -> any AudioCaptureCancellable {
        let item = DispatchWorkItem(block: action)
        if delay <= 0 {
            queue.async(execute: item)
        } else {
            queue.asyncAfter(deadline: .now() + delay, execute: item)
        }
        return DispatchWorkItemCancellable(item)
    }
}

protocol AudioCaptureEngine: AnyObject, Sendable {
    func setConfigurationChangeHandler(_ handler: @escaping @Sendable () -> Void)
    func removeConfigurationChangeHandler()
    func applyInputDevice(deviceID: UInt32) -> Int32
    func effectiveInputDeviceID() -> UInt32?
    func effectiveInputTransport() -> AudioInputTransport
    func inputFormat() -> AudioStreamSpec?
    func isRunning() -> Bool
    func installTap(
        format: AudioStreamSpec,
        bufferHandler: @escaping @Sendable (_ samples: UnsafeBufferPointer<Float>, _ format: AudioStreamSpec) -> Void
    ) throws
    func removeTap()
    func prepare()
    func start() throws
    func stop()
    func prepareForRebuild()
}

extension AudioCaptureEngine {
    func prepareForRebuild() { stop() }
}

protocol AudioCaptureBackend: Sendable {
    func availableDevices() -> [AudioResolvedDevice]
    func defaultInputDevice() -> AudioResolvedDevice?
    func resolveDevice(uid: String) -> AudioResolvedDevice?
    /// True only when the MacBook lid is known to be closed.
    func isLidClosed() -> Bool
    func makeEngine() -> any AudioCaptureEngine
}

extension AudioCaptureBackend {
    func isLidClosed() -> Bool { false }
}

/// Single serialized owner for capture session identity, route validation, configuration-change
/// coalescing, startup/recovery deadlines, buffer retention, and exact-once teardown.
final class AudioCaptureSessionController: @unchecked Sendable {
    typealias EventDispatcher = @Sendable (@escaping @Sendable () -> Void) -> Void

    // A stop may undo the headset profile switch. Distinguish that cycle from
    // a connecting device making progress through different input formats.
    private struct RouteMismatch: Equatable {
        let installed: AudioStreamSpec?
        let observed: AudioStreamSpec?
        let deviceID: UInt32?
        let running: Bool
    }

    private final class EngineRecord: @unchecked Sendable {
        let engine: any AudioCaptureEngine
        var expectedDeviceID: UInt32?
        var observerAttached = false
        var tapInstalled = false
        var activeFormat: AudioStreamSpec?
        var lastMismatch: RouteMismatch?
        var identicalMismatches = 0
        var actualTransport: AudioInputTransport = .unknown
        /// Last known transport of the system default. Used only without `expectedDeviceID`.
        var defaultTransport: AudioInputTransport
        var defaultDeviceID: UInt32?

        init(engine: any AudioCaptureEngine, expectedDeviceID: UInt32?, defaultTransport: AudioInputTransport) {
            self.engine = engine
            self.expectedDeviceID = expectedDeviceID
            self.defaultTransport = defaultTransport
        }
    }

    private struct StartWaiter {
        let signal: @Sendable (Result<Void, Error>) -> Void
        var completed = false
    }

    private final class SessionState: @unchecked Sendable {
        let sessionID: UInt64
        let gestureID: String?
        let generation: UInt64
        let requestedUID: String?
        let requestedTransport: AudioInputTransport
        let deadlineAt: TimeInterval
        /// End of the current recovery budget. The first `maxRetries` recoveries renew it. Later ones
        /// share it, so a route that keeps dropping still ends. Steady audio clears both.
        var recoveryDeadlineAt: TimeInterval?
        var recoveryCount = 0
        // A brief burst of audio between aggregate resets is not a stable route.
        var deviceResets = 0
        /// Whether a Bluetooth system default may be replaced by another microphone.
        var avoidsBluetoothDefault: Bool
        /// Recording from a replacement that the user did not choose.
        var usesStandIn = false
        /// When a stand-in that started must have sent its first buffer.
        var standInDeadlineAt: TimeInterval?
        var phase: AudioCapturePhase = .starting
        var tapToken: UInt64 = 0
        var hasReceivedBuffer = false
        var hasNonZeroAudio = false
        /// `.firstBuffer` was sent. See `AudioCaptureConfig.bluetoothSilenceCapSeconds`.
        var listeningReported = false
        var silenceCapExpired = false
        var hasBuiltInInput = false
        var steadyAudioStart: TimeInterval?
        var lastBufferUptime: TimeInterval
        var lastBufferFormat: AudioStreamSpec?
        var lastLevelEmit: TimeInterval = 0
        var currentLevel: Float = 0
        var maxDurationNotified = false
        var samples = CaptureSampleBuffer()
        var retryCount = 0
        var startFailures = 0
        var routeChangedAt: TimeInterval?
        var debounceToken: UInt64 = 0
        var pendingConfigChange = false
        var engineRecord: EngineRecord?
        var deadlineTimer: (any AudioCaptureCancellable)?
        var debounceTimer: (any AudioCaptureCancellable)?
        var retryTimer: (any AudioCaptureCancellable)?
        var silenceCapTimer: (any AudioCaptureCancellable)?
        var standInTimer: (any AudioCaptureCancellable)?
        var diagnostics: AudioCaptureDiagnostics
        var startWaiter: StartWaiter?
        var finalized = false

        init(
            sessionID: UInt64,
            gestureID: String?,
            generation: UInt64,
            requestedUID: String?,
            requestedTransport: AudioInputTransport,
            avoidsBluetoothDefault: Bool,
            startedAt: TimeInterval,
            deadlineAt: TimeInterval,
            reserveCapacity: Int,
            startWaiter: StartWaiter?
        ) {
            self.sessionID = sessionID
            self.gestureID = gestureID
            self.generation = generation
            self.requestedUID = requestedUID
            self.requestedTransport = requestedTransport
            self.avoidsBluetoothDefault = avoidsBluetoothDefault
            self.lastBufferUptime = startedAt
            self.deadlineAt = deadlineAt
            self.startWaiter = startWaiter
            self.diagnostics = AudioCaptureDiagnostics(
                sessionID: sessionID,
                gestureID: gestureID,
                generation: generation,
                requestedTransport: requestedTransport,
                actualTransport: .unknown,
                startRequestedAt: startedAt,
                engineCreatedAt: nil,
                startReturnedAt: nil,
                firstBufferAt: nil,
                lastBufferAt: nil,
                stoppedAt: nil,
                frameCount: 0,
                retryCount: 0,
                formatChanges: [],
                retries: [],
                events: [],
                errorDomain: nil,
                errorCode: nil
            )
            self.samples.reset(reserveFirstChunk: true, maxSamples: reserveCapacity)
        }
    }

    private let backend: any AudioCaptureBackend
    private let config: AudioCaptureConfig
    private let clock: any AudioCaptureClock
    private let lifecycleScheduler: any AudioCaptureScheduler
    private let deadlineScheduler: any AudioCaptureScheduler
    private let eventDispatcher: EventDispatcher
    private let emitLock = NSLock()

    private let lock = NSLock()
    private let engineGroup = DispatchGroup()
    private var nextSessionID: UInt64 = 0
    private var nextGeneration: UInt64 = 0
    private var nextTapToken: UInt64 = 0
    private var active: SessionState?
    private var engineInFlight = false
    private var pendingStartSessionID: UInt64?
    private var lastFailure: AudioCaptureFailure?
    private var lastSessionID: UInt64?
    private var lastGestureID: String?
    private var lastGeneration: UInt64 = 0

    var onLevel: (@Sendable (Float) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onLevel }
        set { lock.lock(); _onLevel = newValue; lock.unlock() }
    }
    var onCaptureLost: (@Sendable () -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onCaptureLost }
        set { lock.lock(); _onCaptureLost = newValue; lock.unlock() }
    }
    var onMaxDurationReached: (@Sendable () -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onMaxDurationReached }
        set { lock.lock(); _onMaxDurationReached = newValue; lock.unlock() }
    }
    var onSessionEvent: (@Sendable (AudioCaptureEvent) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onSessionEvent }
        set { lock.lock(); _onSessionEvent = newValue; lock.unlock() }
    }

    private var _onLevel: (@Sendable (Float) -> Void)?
    private var _onCaptureLost: (@Sendable () -> Void)?
    private var _onMaxDurationReached: (@Sendable () -> Void)?
    private var _onSessionEvent: (@Sendable (AudioCaptureEvent) -> Void)?

    init(
        backend: any AudioCaptureBackend,
        config: AudioCaptureConfig = AudioCaptureConfig(),
        clock: any AudioCaptureClock = SystemAudioCaptureClock(),
        lifecycleScheduler: any AudioCaptureScheduler = DispatchAudioCaptureScheduler(
            queue: DispatchQueue(label: "dev.nullkind.hewn.audio.lifecycle")
        ),
        deadlineScheduler: any AudioCaptureScheduler = DispatchAudioCaptureScheduler(
            queue: DispatchQueue(label: "dev.nullkind.hewn.audio.deadline")
        ),
        eventDispatcher: EventDispatcher? = nil
    ) {
        self.backend = backend
        self.config = config
        self.clock = clock
        self.lifecycleScheduler = lifecycleScheduler
        self.deadlineScheduler = deadlineScheduler
        if let eventDispatcher {
            self.eventDispatcher = eventDispatcher
        } else {
            let eventQueue = DispatchQueue(label: "dev.nullkind.hewn.audio.events")
            self.eventDispatcher = { block in
                eventQueue.async(execute: block)
            }
        }
    }

    // MARK: - Public query API

    func isRecording() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return active?.phase.isActive ?? false
    }

    func latestLevel() -> Float {
        lock.lock()
        defer { lock.unlock() }
        guard let active, active.phase.isActive else { return 0 }
        return active.currentLevel
    }

    func lastBufferTime() -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return active?.lastBufferUptime ?? 0
    }

    func audio(from offset: Int) -> [Float] {
        sampleSlice(from: max(0, offset))?.toArray() ?? []
    }

    func sampleSlice(from offset: Int) -> AudioChunkSlice? {
        lock.lock()
        defer { lock.unlock() }
        guard let active, offset >= 0, offset < active.samples.count else { return nil }
        return active.samples.slice(in: offset..<active.samples.count)
    }

    func sampleSlice(in range: Range<Int>) -> AudioChunkSlice? {
        lock.lock()
        defer { lock.unlock() }
        guard let active, range.lowerBound >= 0, range.upperBound <= active.samples.count else { return nil }
        return active.samples.slice(in: range)
    }

    func snapshot() -> AudioCaptureSnapshot {
        lock.lock()
        defer { lock.unlock() }
        if let active {
            let watchdog: TimeInterval
            switch active.phase {
            case .recovering:
                watchdog = config.recoveryDeadlineSeconds
            case .listening:
                watchdog = config.stallTimeoutSeconds
            default:
                watchdog = config.startDeadlineSeconds
            }
            return AudioCaptureSnapshot(
                sessionID: active.sessionID,
                gestureID: active.gestureID,
                generation: active.generation,
                phase: active.phase,
                hasReceivedBuffer: active.hasReceivedBuffer,
                frameCount: active.samples.count,
                lastBufferTime: active.lastBufferUptime,
                requestedTransport: active.diagnostics.requestedTransport,
                actualTransport: active.diagnostics.actualTransport,
                activeFormat: active.lastBufferFormat ?? active.engineRecord?.activeFormat,
                retryCount: active.retryCount,
                isEngineInFlight: engineInFlight,
                lastFailure: lastFailure,
                recommendedWatchdogTimeout: watchdog
            )
        }
        return AudioCaptureSnapshot(
            sessionID: lastSessionID,
            gestureID: lastGestureID,
            generation: lastGeneration,
            phase: .idle,
            hasReceivedBuffer: false,
            frameCount: 0,
            lastBufferTime: 0,
            requestedTransport: .systemDefault,
            actualTransport: .unknown,
            activeFormat: nil,
            retryCount: 0,
            isEngineInFlight: engineInFlight,
            lastFailure: lastFailure,
            recommendedWatchdogTimeout: config.startDeadlineSeconds
        )
    }

    // MARK: - Session lifecycle API

    @discardableResult
    func startSession(
        gestureID: String? = nil,
        requestedUID: String? = nil,
        avoidBluetoothDefault: Bool = false
    ) -> AudioCaptureSessionHandle {
        beginSession(
            gestureID: gestureID,
            requestedUID: requestedUID,
            avoidBluetoothDefault: avoidBluetoothDefault,
            startWaiter: nil
        )
    }

    /// Synchronous legacy wrapper matching `AudioRecorder.start() throws`.
    /// Waits until `engine.start()` returns, fails, or hits `startDeadlineSeconds`.
    /// Does not wait for the first audio buffer.
    func startSynchronously(
        gestureID: String? = nil,
        requestedUID: String? = nil,
        avoidBluetoothDefault: Bool = false
    ) throws {
        lock.lock()
        if let active, active.phase.isActive {
            lock.unlock()
            return
        }
        lock.unlock()

        let semaphore = DispatchSemaphore(value: 0)
        final class OutcomeBox: @unchecked Sendable {
            let lock = NSLock()
            var result: Result<Void, Error>?
            func store(_ value: Result<Void, Error>) {
                lock.lock()
                if result == nil { result = value }
                lock.unlock()
            }
            func load() -> Result<Void, Error>? {
                lock.lock()
                defer { lock.unlock() }
                return result
            }
        }
        let box = OutcomeBox()
        let waiter = StartWaiter(signal: { result in
            box.store(result)
            semaphore.signal()
        })
        let handle = beginSession(
            gestureID: gestureID,
            requestedUID: requestedUID,
            avoidBluetoothDefault: avoidBluetoothDefault,
            startWaiter: waiter
        )

        let waitResult = semaphore.wait(timeout: .now() + max(0.05, config.startDeadlineSeconds + 1.0))
        if waitResult == .timedOut {
            handleDeadline(sessionID: handle.sessionID, generation: handle.generation, isRecovery: false)
            throw NSError(
                domain: "HewnAudio",
                code: 6,
                userInfo: [NSLocalizedDescriptionKey: "Microphone startup timed out."]
            )
        }
        if let result = box.load() {
            try result.get()
        }
    }

    @discardableResult
    func stopSession(
        reason: AudioCaptureCancelReason = .releasedDuringStartup,
        waitForTeardown: Bool = false
    ) -> AudioCaptureOutcome? {
        let now = clock.now()
        var timersToCancel: [any AudioCaptureCancellable] = []
        var engineToTearDown: EngineRecord?
        var shouldRunSyncTeardown = false
        var shouldRunAsyncTeardown = false
        var outcome: AudioCaptureOutcome?
        var eventToEmit: AudioCaptureEvent?
        var waiterToSignal: StartWaiter?

        lock.lock()
        guard let session = active, !session.finalized, session.phase.isActive else {
            lock.unlock()
            return nil
        }

        let captured = session.samples.drain()
        session.currentLevel = 0
        session.finalized = true
        session.tapToken &+= 1
        session.debounceToken &+= 1
        session.diagnostics.stoppedAt = now
        session.diagnostics.frameCount = captured.count
        timersToCancel = drainTimers(of: session)

        if session.hasReceivedBuffer && !captured.isEmpty {
            session.phase = .finished
            session.diagnostics.appendEvent(at: now, kind: "finished", generation: session.generation)
            let result = AudioCaptureResult(
                sessionID: session.sessionID,
                chunks: captured,
                frameCount: captured.count,
                requestedTransport: session.diagnostics.requestedTransport,
                actualTransport: session.diagnostics.actualTransport,
                reachedMaxDuration: session.maxDurationNotified,
                diagnostics: session.diagnostics,
                hasNonZeroAudio: session.hasNonZeroAudio,
                suggestBuiltInMic: !session.hasNonZeroAudio && shouldSuggestBuiltInMic(
                    requestedTransport: session.diagnostics.requestedTransport,
                    actualTransport: session.diagnostics.actualTransport,
                    hasBuiltInInput: session.hasBuiltInInput
                ),
                skippedBluetoothDefault: session.usesStandIn
            )
            outcome = .finished(result)
            eventToEmit = .finished(result)
            lastFailure = nil
        } else {
            session.phase = .cancelled
            session.diagnostics.appendEvent(at: now, kind: "cancelled:\(reason.rawValue)", generation: session.generation)
            outcome = .cancelled(sessionID: session.sessionID, reason: reason, diagnostics: session.diagnostics)
            eventToEmit = .cancelled(sessionID: session.sessionID, reason: reason, diagnostics: session.diagnostics)
            waiterToSignal = takeStartWaiter(from: session)
        }

        if pendingStartSessionID == session.sessionID {
            pendingStartSessionID = nil
        }
        nextGeneration &+= 1
        active = nil

        if !engineInFlight, let record = session.engineRecord {
            session.engineRecord = nil
            engineToTearDown = record
            engineInFlight = true
            engineGroup.enter()
            shouldRunSyncTeardown = waitForTeardown
            shouldRunAsyncTeardown = !waitForTeardown
        } else {
            session.engineRecord = nil
        }
        let shouldWaitForExistingInFlight = waitForTeardown && !shouldRunSyncTeardown && engineInFlight
        lock.unlock()

        for timer in timersToCancel { timer.cancel() }

        if shouldRunSyncTeardown, let record = engineToTearDown {
            Self.tearDownEngine(record)
            finishEngineOperationAndKickPending()
        } else if shouldRunAsyncTeardown, let record = engineToTearDown {
            lifecycleScheduler.schedule(after: 0) { [weak self] in
                Self.tearDownEngine(record)
                self?.finishEngineOperationAndKickPending()
            }
        } else if shouldWaitForExistingInFlight {
            _ = engineGroup.wait(timeout: .now() + 0.5)
        }

        if let waiter = waiterToSignal {
            waiter.signal(.failure(Self.makeNSError(
                reason: .noAudioReceived,
                message: "Microphone capture was cancelled before audio started.",
                domain: "HewnAudio",
                code: 2
            )))
        }
        if let eventToEmit {
            emit(eventToEmit)
        }
        return outcome
    }

    func shutdown() {
        _ = cancelSession(waitForTeardown: false)
        // Never enter a blocking CoreAudio stop on the main thread during quit.
        _ = engineGroup.wait(timeout: .now() + 0.5)
    }

    @discardableResult
    func cancelSession(waitForTeardown: Bool = false) -> AudioCaptureOutcome? {
        let now = clock.now()
        var timersToCancel: [any AudioCaptureCancellable] = []
        var engineToTearDown: EngineRecord?
        var shouldRunSyncTeardown = false
        var shouldRunAsyncTeardown = false
        var outcome: AudioCaptureOutcome?
        var eventToEmit: AudioCaptureEvent?
        var waiterToSignal: StartWaiter?

        lock.lock()
        guard let session = active, !session.finalized, session.phase.isActive else {
            lock.unlock()
            return nil
        }
        session.samples = CaptureSampleBuffer()
        session.currentLevel = 0
        session.finalized = true
        session.tapToken &+= 1
        session.debounceToken &+= 1
        session.phase = .cancelled
        session.diagnostics.stoppedAt = now
        session.diagnostics.frameCount = 0
        session.diagnostics.appendEvent(at: now, kind: "cancelled:cancelled", generation: session.generation)
        timersToCancel = drainTimers(of: session)
        waiterToSignal = takeStartWaiter(from: session)
        outcome = .cancelled(sessionID: session.sessionID, reason: .cancelled, diagnostics: session.diagnostics)
        eventToEmit = .cancelled(sessionID: session.sessionID, reason: .cancelled, diagnostics: session.diagnostics)

        if pendingStartSessionID == session.sessionID {
            pendingStartSessionID = nil
        }
        nextGeneration &+= 1
        active = nil

        if !engineInFlight, let record = session.engineRecord {
            session.engineRecord = nil
            engineToTearDown = record
            engineInFlight = true
            engineGroup.enter()
            shouldRunSyncTeardown = waitForTeardown
            shouldRunAsyncTeardown = !waitForTeardown
        } else {
            session.engineRecord = nil
        }
        let shouldWaitForExistingInFlight = waitForTeardown && !shouldRunSyncTeardown && engineInFlight
        lock.unlock()

        for timer in timersToCancel { timer.cancel() }

        if shouldRunSyncTeardown, let record = engineToTearDown {
            Self.tearDownEngine(record)
            finishEngineOperationAndKickPending()
        } else if shouldRunAsyncTeardown, let record = engineToTearDown {
            lifecycleScheduler.schedule(after: 0) { [weak self] in
                Self.tearDownEngine(record)
                self?.finishEngineOperationAndKickPending()
            }
        } else if shouldWaitForExistingInFlight {
            _ = engineGroup.wait(timeout: .now() + 0.5)
        }

        if let waiter = waiterToSignal {
            waiter.signal(.failure(Self.makeNSError(
                reason: .noAudioReceived,
                message: "Microphone capture was cancelled.",
                domain: "HewnAudio",
                code: 2
            )))
        }
        if let eventToEmit {
            emit(eventToEmit)
        }
        return outcome
    }

    func stopCapture(waitForTeardown: Bool = false) -> [Float] {
        guard let outcome = stopSession(reason: .releasedDuringStartup, waitForTeardown: waitForTeardown) else {
            return []
        }
        switch outcome {
        case .finished(let result):
            return result.samples
        case .interrupted(_, _, let partialSamples, _):
            return partialSamples
        case .failed, .cancelled:
            return []
        }
    }

    // MARK: - Internal lifecycle

    private func beginSession(
        gestureID: String?,
        requestedUID: String?,
        avoidBluetoothDefault: Bool,
        startWaiter: StartWaiter?
    ) -> AudioCaptureSessionHandle {
        let normalizedUID = (requestedUID?.isEmpty == true) ? nil : requestedUID
        let now = clock.now()
        var supersededOutcome: (
            timers: [any AudioCaptureCancellable],
            waiter: StartWaiter?,
            event: AudioCaptureEvent,
            engineToTearDown: EngineRecord?
        )?

        let requestedTransport: AudioInputTransport
        if normalizedUID == nil {
            requestedTransport = .systemDefault
        } else {
            // Avoid mutating global audio state or opening an engine here; transport is finalized on lifecycleQueue.
            requestedTransport = .unknown
        }

        lock.lock()
        if let existing = active, !existing.finalized, existing.phase.isActive {
            existing.samples = CaptureSampleBuffer()
            existing.currentLevel = 0
            existing.finalized = true
            existing.tapToken &+= 1
            existing.debounceToken &+= 1
            existing.phase = .cancelled
            existing.diagnostics.stoppedAt = now
            existing.diagnostics.frameCount = 0
            existing.diagnostics.appendEvent(at: now, kind: "cancelled:superseded", generation: existing.generation)
            let timers = drainTimers(of: existing)
            let waiter = takeStartWaiter(from: existing)
            let event = AudioCaptureEvent.cancelled(
                sessionID: existing.sessionID,
                reason: .superseded,
                diagnostics: existing.diagnostics
            )
            var record: EngineRecord?
            if !engineInFlight, let existingRecord = existing.engineRecord {
                existing.engineRecord = nil
                record = existingRecord
                engineInFlight = true
                engineGroup.enter()
            } else {
                existing.engineRecord = nil
            }
            if pendingStartSessionID == existing.sessionID {
                pendingStartSessionID = nil
            }
            supersededOutcome = (timers, waiter, event, record)
        }

        nextSessionID &+= 1
        nextGeneration &+= 1
        let sessionID = nextSessionID
        let generation = nextGeneration
        let reserve = max(0, Int(config.targetSampleRate * 15.0))
        let session = SessionState(
            sessionID: sessionID,
            gestureID: gestureID,
            generation: generation,
            requestedUID: normalizedUID,
            requestedTransport: requestedTransport,
            avoidsBluetoothDefault: avoidBluetoothDefault,
            startedAt: now,
            deadlineAt: now + config.startDeadlineSeconds,
            reserveCapacity: reserve,
            startWaiter: startWaiter
        )
        session.diagnostics.appendEvent(at: now, kind: "starting", generation: generation)
        active = session
        lastSessionID = sessionID
        lastGestureID = gestureID
        lastGeneration = generation
        lastFailure = nil

        let shouldStartNow: Bool
        if engineInFlight {
            pendingStartSessionID = sessionID
            shouldStartNow = false
        } else {
            shouldStartNow = true
        }
        lock.unlock()

        if let superseded = supersededOutcome {
            for timer in superseded.timers { timer.cancel() }
            if let waiter = superseded.waiter {
                waiter.signal(.failure(Self.makeNSError(
                    reason: .noAudioReceived,
                    message: "Microphone capture was replaced by a new session.",
                    domain: "HewnAudio",
                    code: 2
                )))
            }
            emit(superseded.event)
            if let record = superseded.engineToTearDown {
                lifecycleScheduler.schedule(after: 0) { [weak self] in
                    Self.tearDownEngine(record)
                    self?.finishEngineOperationAndKickPending()
                }
            }
        }

        let deadlineTimer = deadlineScheduler.schedule(after: config.startDeadlineSeconds) { [weak self] in
            self?.handleDeadline(sessionID: sessionID, generation: generation, isRecovery: false)
        }
        var cancelLateDeadline = false
        lock.lock()
        if active?.sessionID == sessionID && active?.generation == generation && !session.finalized && !session.hasReceivedBuffer {
            session.deadlineTimer = deadlineTimer
        } else {
            cancelLateDeadline = true
        }
        lock.unlock()
        if cancelLateDeadline { deadlineTimer.cancel() }

        emit(.starting(
            sessionID: sessionID,
            gestureID: gestureID,
            requestedTransport: requestedTransport,
            at: now
        ))

        if shouldStartNow {
            lifecycleScheduler.schedule(after: 0) { [weak self] in
                self?.openAndStartEngine(sessionID: sessionID, generation: generation)
            }
        }

        return AudioCaptureSessionHandle(
            sessionID: sessionID,
            gestureID: gestureID,
            generation: generation
        )
    }

    private func openAndStartEngine(sessionID: UInt64, generation: UInt64) {
        let requestedUID: String?
        let requestedTransport: AudioInputTransport
        let avoidsBluetoothDefault: Bool
        lock.lock()
        guard let session = active,
              session.sessionID == sessionID,
              session.generation == generation,
              !session.finalized,
              session.phase == .starting,
              !engineInFlight else {
            lock.unlock()
            return
        }
        requestedUID = session.requestedUID
        requestedTransport = session.requestedTransport
        avoidsBluetoothDefault = session.avoidsBluetoothDefault
        engineInFlight = true
        engineGroup.enter()
        lock.unlock()

        // Resolve and validate input once per session (serialized on lifecycleQueue, off UI/audio/deadline)
        // BEFORE creating any AVAudioEngine or accessing inputNode.
        let devices = backend.availableDevices()
        // With the lid closed the built-in microphone is off, so never pick it or suggest it.
        let lidClosed = backend.isLidClosed()
        let hasBuiltInInput = !lidClosed && devices.contains { $0.standIn == .appleBuiltIn && $0.hasInputChannels }

        // Cache hasBuiltInInput immediately and bail out if the session ended while enumerating.
        lock.lock()
        guard let sessionAfterEnum = active,
              sessionAfterEnum.sessionID == sessionID,
              sessionAfterEnum.generation == generation,
              !sessionAfterEnum.finalized,
              sessionAfterEnum.phase == .starting else {
            lock.unlock()
            finishEngineOperationAndKickPending()
            return
        }
        sessionAfterEnum.hasBuiltInInput = hasBuiltInInput
        lock.unlock()

        let selectedDevice: AudioResolvedDevice?
        let resolvedRequestedTransport: AudioInputTransport
        var defaultTransport: AudioInputTransport = .unknown
        var defaultDeviceID: UInt32?
        if let uid = requestedUID {
            guard let resolved = backend.resolveDevice(uid: uid) else {
                finishEngineOperationAndKickPending()
                failOrInterrupt(
                    sessionID: sessionID,
                    generation: generation,
                    failure: AudioCaptureFailure(
                        reason: .deviceUnavailable,
                        message: "Selected microphone is unavailable.",
                        errorDomain: "HewnAudio",
                        errorCode: 1,
                        suggestBuiltInMic: shouldSuggestBuiltInMic(
                            requestedTransport: .unknown,
                            actualTransport: .unknown,
                            hasBuiltInInput: hasBuiltInInput
                        ),
                        isRecoverable: false
                    )
                )
                return
            }
            guard resolved.hasInputChannels else {
                finishEngineOperationAndKickPending()
                failOrInterrupt(
                    sessionID: sessionID,
                    generation: generation,
                    failure: AudioCaptureFailure(
                        reason: .noInputChannels,
                        message: "Selected audio device has no microphone input channels.",
                        errorDomain: "HewnAudio",
                        errorCode: 1,
                        suggestBuiltInMic: shouldSuggestBuiltInMic(
                            requestedTransport: resolved.transport,
                            actualTransport: resolved.transport,
                            hasBuiltInInput: hasBuiltInInput
                        ),
                        isRecoverable: false
                    )
                )
                return
            }
            selectedDevice = resolved
            resolvedRequestedTransport = resolved.transport
        } else {
            guard let def = backend.defaultInputDevice() else {
                finishEngineOperationAndKickPending()
                failOrInterrupt(
                    sessionID: sessionID,
                    generation: generation,
                    failure: AudioCaptureFailure(
                        reason: .deviceUnavailable,
                        message: "No microphone input device is available.",
                        errorDomain: "HewnAudio",
                        errorCode: 1,
                        suggestBuiltInMic: shouldSuggestBuiltInMic(
                            requestedTransport: .systemDefault,
                            actualTransport: .unknown,
                            hasBuiltInInput: hasBuiltInInput
                        ),
                        isRecoverable: false
                    )
                )
                return
            }
            guard def.hasInputChannels else {
                finishEngineOperationAndKickPending()
                failOrInterrupt(
                    sessionID: sessionID,
                    generation: generation,
                    failure: AudioCaptureFailure(
                        reason: .noInputChannels,
                        message: "System default input device has no microphone channels.",
                        errorDomain: "HewnAudio",
                        errorCode: 1,
                        suggestBuiltInMic: shouldSuggestBuiltInMic(
                            requestedTransport: .systemDefault,
                            actualTransport: def.transport,
                            hasBuiltInInput: hasBuiltInInput
                        ),
                        isRecoverable: false
                    )
                )
                return
            }
            defaultDeviceID = def.deviceID
            defaultTransport = def.transport
            selectedDevice = avoidsBluetoothDefault && def.transport == .bluetooth
                ? AudioStandInClass.pick(from: devices, lidClosed: lidClosed)
                : nil
            resolvedRequestedTransport = requestedTransport
        }
        let usesStandIn = requestedUID == nil && selectedDevice != nil

        // Check that session wasn't cancelled or expired before creating an engine.
        lock.lock()
        guard let currentSession = active,
              currentSession.sessionID == sessionID,
              currentSession.generation == generation,
              !currentSession.finalized,
              currentSession.phase == .starting else {
            lock.unlock()
            finishEngineOperationAndKickPending()
            return
        }
        let expectedDeviceID = selectedDevice?.deviceID
        currentSession.usesStandIn = usesStandIn
        currentSession.diagnostics.requestedTransport = resolvedRequestedTransport
        currentSession.diagnostics.engineCreatedAt = clock.now()
        if usesStandIn {
            currentSession.diagnostics.appendEvent(at: clock.now(), kind: "bluetoothDefaultSkipped", generation: generation)
        }
        lock.unlock()

        let engine = backend.makeEngine()
        let record = EngineRecord(
            engine: engine,
            expectedDeviceID: expectedDeviceID,
            defaultTransport: defaultTransport
        )

        record.defaultDeviceID = defaultDeviceID

        // Register configuration-change observer BEFORE applying device or starting engine.
        engine.setConfigurationChangeHandler { [weak self] in
            self?.handleConfigurationChange(sessionID: sessionID, generation: generation)
        }
        record.observerAttached = true

        if let device = selectedDevice {
            let status = engine.applyInputDevice(deviceID: device.deviceID)
            if status != 0 {
                Self.tearDownEngine(record)
                finishEngineOperationAndKickPending()
                failAttempt(
                    sessionID: sessionID,
                    generation: generation,
                    failure: AudioCaptureFailure(
                        reason: .deviceSelectionFailed,
                        message: "Could not select the requested microphone (OSStatus \(status)).",
                        errorDomain: "NSOSStatusErrorDomain",
                        errorCode: Int(status),
                        suggestBuiltInMic: shouldSuggestBuiltInMic(
                            requestedTransport: resolvedRequestedTransport,
                            actualTransport: engine.effectiveInputTransport(),
                            hasBuiltInInput: hasBuiltInInput
                        ),
                        isRecoverable: false
                    )
                )
                return
            }
            if let effectiveID = engine.effectiveInputDeviceID(), effectiveID != device.deviceID {
                let actualTransport = engine.effectiveInputTransport()
                Self.tearDownEngine(record)
                finishEngineOperationAndKickPending()
                failAttempt(
                    sessionID: sessionID,
                    generation: generation,
                    failure: AudioCaptureFailure(
                        reason: .deviceMismatch,
                        message: "Audio input bound to a different microphone than selected.",
                        errorDomain: "HewnAudio",
                        errorCode: 7,
                        suggestBuiltInMic: shouldSuggestBuiltInMic(
                            requestedTransport: resolvedRequestedTransport,
                            actualTransport: actualTransport,
                            hasBuiltInInput: hasBuiltInInput
                        ),
                        isRecoverable: false
                    )
                )
                return
            }
        }
        record.actualTransport = resolvedTransport(of: record)

        // Update actualTransport before installing tap so early firstBuffer reports accurate route.
        lock.lock()
        guard let stillActive = active,
              stillActive.sessionID == sessionID,
              stillActive.generation == generation,
              !stillActive.finalized,
              stillActive.phase == .starting else {
            lock.unlock()
            Self.tearDownEngine(record)
            finishEngineOperationAndKickPending()
            return
        }
        stillActive.engineRecord = record
        stillActive.diagnostics.actualTransport = record.actualTransport
        lock.unlock()

        attemptInstallAndStart(
            record: record,
            sessionID: sessionID,
            generation: generation,
            requestedTransport: resolvedRequestedTransport,
            isInitialStart: true,
            retryReason: nil
        )
    }

    private func attemptInstallAndStart(
        record: EngineRecord,
        sessionID: UInt64,
        generation: UInt64,
        requestedTransport: AudioInputTransport,
        isInitialStart: Bool,
        retryReason: AudioRetryReason?
    ) {
        // Note: caller already holds engineInFlight == true (engineGroup entered).
        let hasBuiltInInput = cachedHasBuiltInInput(sessionID: sessionID, generation: generation)

        if let expectedID = record.expectedDeviceID {
            let currentID = record.engine.effectiveInputDeviceID()
            if currentID != expectedID {
                let status = record.engine.applyInputDevice(deviceID: expectedID)
                if status != 0 {
                    let actualTransport = record.engine.effectiveInputTransport()
                    detachRecordFromActiveIfSame(record: record, sessionID: sessionID, generation: generation)
                    Self.tearDownEngine(record)
                    finishEngineOperationAndKickPending()
                    failAttempt(
                        sessionID: sessionID,
                        generation: generation,
                        failure: AudioCaptureFailure(
                            reason: .deviceSelectionFailed,
                            message: "Could not re-bind the selected microphone (OSStatus \(status)).",
                            errorDomain: "NSOSStatusErrorDomain",
                            errorCode: Int(status),
                            suggestBuiltInMic: shouldSuggestBuiltInMic(
                                requestedTransport: requestedTransport,
                                actualTransport: actualTransport,
                                hasBuiltInInput: hasBuiltInInput
                            ),
                            isRecoverable: false
                        )
                    )
                    return
                }
                if let reboundID = record.engine.effectiveInputDeviceID(), reboundID != expectedID {
                    let actualTransport = record.engine.effectiveInputTransport()
                    detachRecordFromActiveIfSame(record: record, sessionID: sessionID, generation: generation)
                    Self.tearDownEngine(record)
                    finishEngineOperationAndKickPending()
                    failAttempt(
                        sessionID: sessionID,
                        generation: generation,
                        failure: AudioCaptureFailure(
                            reason: .deviceMismatch,
                            message: "Microphone route changed away from the selected device.",
                            errorDomain: "HewnAudio",
                            errorCode: 7,
                            suggestBuiltInMic: shouldSuggestBuiltInMic(
                                requestedTransport: requestedTransport,
                                actualTransport: actualTransport,
                                hasBuiltInInput: hasBuiltInInput
                            ),
                            isRecoverable: false
                        )
                    )
                    return
                }
            }
        }

        record.actualTransport = resolvedTransport(of: record)

        guard let liveFormat = record.engine.inputFormat(), liveFormat.isValid else {
            handleAttemptFailure(
                record: record,
                sessionID: sessionID,
                generation: generation,
                requestedTransport: requestedTransport,
                actualTransport: record.actualTransport,
                reason: .invalidFormat,
                retryReason: .formatNegotiation,
                message: "No valid microphone format is available.",
                domain: "HewnAudio",
                code: 5,
                recoverable: true,
                hasBuiltInInput: hasBuiltInInput
            )
            return
        }

        let tapToken: UInt64
        lock.lock()
        guard let session = active,
              session.sessionID == sessionID,
              session.generation == generation,
              !session.finalized,
              session.phase.isActive else {
            lock.unlock()
            detachRecordFromActiveIfSame(record: record, sessionID: sessionID, generation: generation)
            Self.tearDownEngine(record)
            finishEngineOperationAndKickPending()
            return
        }
        nextTapToken &+= 1
        session.tapToken = nextTapToken
        tapToken = nextTapToken
        session.diagnostics.actualTransport = record.actualTransport
        let previousFormat = record.activeFormat
        if let previousFormat, !previousFormat.matches(liveFormat) {
            session.diagnostics.appendFormatChange(at: clock.now(), generation: generation, spec: liveFormat)
        } else if previousFormat == nil {
            session.diagnostics.appendFormatChange(at: clock.now(), generation: generation, spec: liveFormat)
        }
        record.activeFormat = liveFormat
        lock.unlock()

        if record.tapInstalled {
            record.engine.removeTap()
            record.tapInstalled = false
        }

        do {
            try record.engine.installTap(format: liveFormat) { [weak self] samples, format in
                self?.handleIncomingBuffer(
                    samples: samples,
                    format: format,
                    sessionID: sessionID,
                    generation: generation,
                    tapToken: tapToken
                )
            }
            record.tapInstalled = true

            record.engine.prepare()
            try record.engine.start()
        } catch {
            if record.tapInstalled {
                record.engine.removeTap()
                record.tapInstalled = false
            }
            let failureInfo = Self.classifyBackendError(error)
            handleAttemptFailure(
                record: record,
                sessionID: sessionID,
                generation: generation,
                requestedTransport: requestedTransport,
                actualTransport: record.actualTransport,
                reason: failureInfo.reason,
                retryReason: retryReason ?? (failureInfo.code == 5 ? .formatNegotiation : .startError),
                message: failureInfo.message,
                domain: failureInfo.domain,
                code: failureInfo.code,
                recoverable: failureInfo.recoverable,
                hasBuiltInInput: hasBuiltInInput
            )
            return
        }

        let returnedAt = clock.now()
        var schedulePendingConfig = false
        var debounceToken: UInt64 = 0
        var waiterToSignal: StartWaiter?

        lock.lock()
        guard let session = active,
              session.sessionID == sessionID,
              session.generation == generation,
              !session.finalized,
              session.phase.isActive else {
            lock.unlock()
            Self.tearDownEngine(record)
            finishEngineOperationAndKickPending()
            return
        }
        session.engineRecord = record
        session.diagnostics.startReturnedAt = returnedAt
        session.diagnostics.actualTransport = record.actualTransport
        session.diagnostics.appendEvent(
            at: returnedAt,
            kind: isInitialStart ? "startReturned" : "restartReturned",
            generation: generation
        )
        waiterToSignal = takeStartWaiter(from: session)
        var standInDelay: TimeInterval?
        if session.usesStandIn && !session.hasReceivedBuffer {
            let deadlineAt = session.standInDeadlineAt ?? (returnedAt + config.standInFirstBufferSeconds)
            session.standInDeadlineAt = deadlineAt
            standInDelay = max(0, deadlineAt - returnedAt)
        }
        if session.pendingConfigChange {
            session.pendingConfigChange = false
            session.debounceToken &+= 1
            debounceToken = session.debounceToken
            schedulePendingConfig = true
        }
        lock.unlock()

        finishEngineOperationAndKickPending()

        if let waiter = waiterToSignal {
            waiter.signal(.success(()))
        }
        if let standInDelay {
            armStandInTimeout(sessionID: sessionID, generation: generation, after: standInDelay)
        }
        if schedulePendingConfig {
            scheduleDebouncedConfigCheck(sessionID: sessionID, generation: generation, token: debounceToken)
        }
    }

    private func handleAttemptFailure(
        record: EngineRecord,
        sessionID: UInt64,
        generation: UInt64,
        requestedTransport: AudioInputTransport,
        actualTransport: AudioInputTransport,
        reason: AudioCaptureFailureReason,
        retryReason: AudioRetryReason,
        message: String,
        domain: String?,
        code: Int?,
        recoverable: Bool,
        hasBuiltInInput: Bool
    ) {
        let now = clock.now()
        var shouldRetry = false
        var nextAttempt = 0
        var staleRetryTimer: (any AudioCaptureCancellable)?
        var retryEvent: AudioCaptureEvent?

        lock.lock()
        guard let session = active,
              session.sessionID == sessionID,
              session.generation == generation,
              !session.finalized,
              session.phase.isActive else {
            lock.unlock()
            detachRecordFromActiveIfSame(record: record, sessionID: sessionID, generation: generation)
            Self.tearDownEngine(record)
            finishEngineOperationAndKickPending()
            return
        }

        session.diagnostics.errorDomain = domain
        session.diagnostics.errorCode = code
        session.diagnostics.appendEvent(
            at: now,
            kind: "attemptFailed",
            generation: generation,
            retryReason: retryReason,
            errorDomain: domain,
            errorCode: code
        )

        session.startFailures += 1
        // A Bluetooth link can take 1–2 s to connect and fails to start until then. A stand-in must not
        // use up the deadline, because the Bluetooth default is still there to fall back on.
        let routeSettling = actualTransport == .bluetooth
            || session.routeChangedAt.map { now - $0 < config.routeSettleSeconds } ?? false
        let isStartingStandIn = session.usesStandIn && !session.hasReceivedBuffer
        let limitsStartFailures = !routeSettling || isStartingStandIn
        if recoverable,
           !(limitsStartFailures && session.startFailures > config.maxRetries),
           hasRebuildBudget(session, at: now) {
            session.retryCount += 1
            nextAttempt = session.retryCount
            session.diagnostics.retryCount = nextAttempt
            session.diagnostics.retries.append(AudioRetryRecord(
                at: now,
                generation: generation,
                attempt: nextAttempt,
                reason: retryReason,
                errorDomain: domain,
                errorCode: code
            ))
            staleRetryTimer = session.retryTimer
            session.retryTimer = nil
            shouldRetry = true
            retryEvent = .recovering(sessionID: sessionID, attempt: nextAttempt, reason: retryReason, at: now)
        }
        let retriesUsed = session.retryCount
        lock.unlock()

        staleRetryTimer?.cancel()

        if shouldRetry {
            record.engine.stop()
            finishEngineOperationAndKickPending()
            if let retryEvent { emit(retryEvent) }

            let attemptToRun = nextAttempt
            let delay = max(0, config.retryDelaySeconds)
            let timer = deadlineScheduler.schedule(after: delay) { [weak self] in
                self?.runScheduledRetry(
                    sessionID: sessionID,
                    generation: generation,
                    attempt: attemptToRun,
                    retryReason: retryReason
                )
            }
            var cancelTimer = false
            lock.lock()
            if let session = active,
               session.sessionID == sessionID,
               session.generation == generation,
               !session.finalized,
               session.phase.isActive {
                session.retryTimer = timer
            } else {
                cancelTimer = true
            }
            lock.unlock()
            if cancelTimer { timer.cancel() }
            return
        }

        detachRecordFromActiveIfSame(record: record, sessionID: sessionID, generation: generation)
        Self.tearDownEngine(record)
        finishEngineOperationAndKickPending()

        let finalReason: AudioCaptureFailureReason = recoverable ? .retriesExhausted : reason
        let suggestBuiltIn = shouldSuggestBuiltInMic(
            requestedTransport: requestedTransport,
            actualTransport: actualTransport,
            hasBuiltInInput: hasBuiltInInput
        )
        failAttempt(
            sessionID: sessionID,
            generation: generation,
            failure: AudioCaptureFailure(
                reason: finalReason,
                message: finalReason == .retriesExhausted
                    ? "Microphone didn't start after \(retriesUsed) retries."
                    : message,
                errorDomain: domain,
                errorCode: code,
                suggestBuiltInMic: suggestBuiltIn,
                isRecoverable: false
            )
        )
    }

    /// Whether another rebuild fits in the start deadline, or in the recovery deadline once audio has
    /// arrived. Call with `lock` held.
    private func hasRebuildBudget(_ session: SessionState, at now: TimeInterval) -> Bool {
        let deadlineAt = session.hasReceivedBuffer
            ? (session.recoveryDeadlineAt ?? .infinity)
            : session.deadlineAt
        return now < deadlineAt && session.retryCount < config.maxRouteRebuilds
    }

    private func runScheduledRetry(
        sessionID: UInt64,
        generation: UInt64,
        attempt: Int,
        retryReason: AudioRetryReason
    ) {
        lifecycleScheduler.schedule(after: 0) { [weak self] in
            guard let self else { return }
            let record: EngineRecord
            let requestedTransport: AudioInputTransport
            self.lock.lock()
            guard let session = self.active,
                  session.sessionID == sessionID,
                  session.generation == generation,
                  !session.finalized,
                  session.phase.isActive else {
                self.lock.unlock()
                return
            }
            session.retryTimer = nil
            if self.engineInFlight {
                session.pendingConfigChange = true
                self.lock.unlock()
                return
            }
            guard let existing = session.engineRecord else {
                self.lock.unlock()
                self.openAndStartEngine(sessionID: sessionID, generation: generation)
                return
            }
            record = existing
            requestedTransport = session.diagnostics.requestedTransport
            self.engineInFlight = true
            self.engineGroup.enter()
            self.lock.unlock()

            _ = attempt
            if record.tapInstalled {
                record.engine.removeTap()
                record.tapInstalled = false
            }
            record.engine.stop()
            self.attemptInstallAndStart(
                record: record,
                sessionID: sessionID,
                generation: generation,
                requestedTransport: requestedTransport,
                isInitialStart: false,
                retryReason: retryReason
            )
        }
    }

    // MARK: - Configuration change coalescing & recovery

    private func handleConfigurationChange(sessionID: UInt64, generation: UInt64) {
        var oldTimer: (any AudioCaptureCancellable)?
        var token: UInt64 = 0
        var shouldSchedule = false

        lock.lock()
        guard let session = active,
              session.sessionID == sessionID,
              session.generation == generation,
              !session.finalized,
              session.phase.isActive else {
            lock.unlock()
            return
        }
        session.diagnostics.appendEvent(at: clock.now(), kind: "configChange", generation: generation)
        session.routeChangedAt = clock.now()
        if engineInFlight {
            session.pendingConfigChange = true
        } else if session.retryTimer == nil {
            oldTimer = session.debounceTimer
            session.debounceTimer = nil
            session.debounceToken &+= 1
            token = session.debounceToken
            shouldSchedule = true
        }
        lock.unlock()

        oldTimer?.cancel()
        if shouldSchedule {
            scheduleDebouncedConfigCheck(sessionID: sessionID, generation: generation, token: token)
        }
    }

    private func scheduleDebouncedConfigCheck(sessionID: UInt64, generation: UInt64, token: UInt64) {
        let timer = deadlineScheduler.schedule(after: config.routeStabilitySeconds) { [weak self] in
            self?.handleDebouncedConfigFire(sessionID: sessionID, generation: generation, token: token)
        }
        var cancelTimer = false
        lock.lock()
        if let session = active,
           session.sessionID == sessionID,
           session.generation == generation,
           !session.finalized,
           session.phase.isActive,
           session.debounceToken == token {
            session.debounceTimer = timer
        } else {
            cancelTimer = true
        }
        lock.unlock()
        if cancelTimer { timer.cancel() }
    }

    private func handleDebouncedConfigFire(sessionID: UInt64, generation: UInt64, token: UInt64) {
        lock.lock()
        guard let session = active,
              session.sessionID == sessionID,
              session.generation == generation,
              !session.finalized,
              session.phase.isActive,
              session.debounceToken == token else {
            lock.unlock()
            return
        }
        session.debounceTimer = nil
        lock.unlock()

        lifecycleScheduler.schedule(after: 0) { [weak self] in
            self?.performConfigurationInspection(sessionID: sessionID, generation: generation, token: token)
        }
    }

    private func performConfigurationInspection(sessionID: UInt64, generation: UInt64, token: UInt64) {
        let record: EngineRecord
        let requestedTransport: AudioInputTransport
        lock.lock()
        guard let session = active,
              session.sessionID == sessionID,
              session.generation == generation,
              !session.finalized,
              session.phase.isActive,
              session.debounceToken == token,
              session.retryTimer == nil else {
            lock.unlock()
            return
        }
        if engineInFlight {
            session.pendingConfigChange = true
            lock.unlock()
            return
        }
        guard let existing = session.engineRecord else {
            lock.unlock()
            return
        }
        record = existing
        requestedTransport = session.diagnostics.requestedTransport
        let avoidNewBluetoothDefault = session.avoidsBluetoothDefault && record.expectedDeviceID == nil
        engineInFlight = true
        engineGroup.enter()
        lock.unlock()

        // Inspect engine & CoreAudio state outside the lock.
        // The default can become a headset while recording. Reuse the start
        // policy on this route change only, without scanning on a normal press.
        if avoidNewBluetoothDefault, let current = backend.defaultInputDevice() {
            if current.transport == .bluetooth {
                let inputs = backend.availableDevices()
                let closed = backend.isLidClosed()
                let existing = inputs.first {
                    $0.deviceID == record.defaultDeviceID && $0.hasInputChannels &&
                    ($0.standIn == .external || ($0.standIn == .appleBuiltIn && !closed))
                }
                record.expectedDeviceID = (existing ?? AudioStandInClass.pick(from: inputs, lidClosed: closed))?.deviceID
            } else if current.transport != .unknown {
                record.defaultDeviceID = current.deviceID
            }
        }
        let isRunning = record.engine.isRunning()
        let hwFormat = record.engine.inputFormat()
        let effectiveID = record.engine.effectiveInputDeviceID()
        let actualTransport = resolvedTransport(of: record)
        let deviceOK: Bool = {
            guard let expectedID = record.expectedDeviceID else { return true }
            return effectiveID == expectedID
        }()
        let formatOK: Bool = {
            guard let hwFormat, let activeFormat = record.activeFormat else {
                return hwFormat == nil && record.activeFormat == nil
            }
            return hwFormat.matches(activeFormat)
        }()

        if isRunning && deviceOK && formatOK {
            lock.lock()
            if let session = active,
               session.sessionID == sessionID,
               session.generation == generation,
               !session.finalized {
                session.routeChangedAt = nil
                session.diagnostics.actualTransport = actualTransport
                record.lastMismatch = nil
                record.identicalMismatches = 0
                session.diagnostics.appendEvent(at: clock.now(), kind: "configNoOp", generation: generation)
            }
            lock.unlock()
            finishEngineOperationAndKickPending()
            return
        }

        let now = clock.now()
        let reason: AudioRetryReason = !isRunning ? .engineStopped : .configurationChange
        var exhausted = false
        var attempt = 0
        var hasBuiltInInput = false
        var recoveryDeadlineDelay: TimeInterval?
        var eventToEmit: AudioCaptureEvent?

        lock.lock()
        guard let session = active,
              session.sessionID == sessionID,
              session.generation == generation,
              !session.finalized,
              session.phase.isActive else {
            lock.unlock()
            finishEngineOperationAndKickPending()
            return
        }
        hasBuiltInInput = session.hasBuiltInInput

        if session.hasReceivedBuffer && session.phase == .listening {
            session.recoveryCount += 1
            if session.recoveryDeadlineAt == nil || session.recoveryCount <= config.maxRetries {
                session.recoveryDeadlineAt = now + config.recoveryDeadlineSeconds
            }
        }
        // A stopped engine alone can still recover while Bluetooth connects.
        // Count device resets until steady audio. Count identical format changes only during startup.
        let mismatch = RouteMismatch(installed: record.activeFormat, observed: hwFormat,
                                     deviceID: effectiveID, running: isRunning)
        if !deviceOK { session.deviceResets += 1 }
        if !session.hasReceivedBuffer && !formatOK {
            record.identicalMismatches = record.lastMismatch == mismatch ? record.identicalMismatches + 1 : 1
            record.lastMismatch = mismatch
        } else {
            record.lastMismatch = nil
            record.identicalMismatches = 0
        }
        session.diagnostics.lastRouteIssue = !deviceOK ? "deviceMismatch" : !formatOK ? "formatMismatch" : "engineStopped"
        let routeLoop = session.deviceResets > config.maxRetries || record.identicalMismatches > config.maxRetries
        if routeLoop || !hasRebuildBudget(session, at: now) {
            exhausted = true
        } else {
            session.retryCount += 1
            attempt = session.retryCount
            session.diagnostics.retryCount = attempt
            session.diagnostics.retries.append(AudioRetryRecord(
                at: now,
                generation: generation,
                attempt: attempt,
                reason: reason,
                errorDomain: nil,
                errorCode: nil
            ))
            session.tapToken &+= 1
            session.steadyAudioStart = nil
            session.lastBufferUptime = now
            session.pendingConfigChange = false
            if session.hasReceivedBuffer {
                session.phase = .recovering
                if session.deadlineTimer == nil, let deadlineAt = session.recoveryDeadlineAt {
                    recoveryDeadlineDelay = deadlineAt - now
                }
            }
            eventToEmit = .recovering(sessionID: sessionID, attempt: attempt, reason: reason, at: now)
        }
        lock.unlock()

        if exhausted {
            detachRecordFromActiveIfSame(record: record, sessionID: sessionID, generation: generation)
            Self.tearDownEngine(record)
            finishEngineOperationAndKickPending()
            let failureReason: AudioCaptureFailureReason = !deviceOK ? .deviceMismatch : .retriesExhausted
            // A loop can affect both the stand-in and the Bluetooth default.
            // Retrying on the default would start the same cycle a second time.
            let finish = routeLoop ? failOrInterrupt : failAttempt
            finish(
                sessionID,
                generation,
                AudioCaptureFailure(
                    reason: failureReason,
                    message: failureReason == .deviceMismatch
                        ? "Microphone route changed away from the selected device."
                        : "Microphone stopped delivering audio after repeated route changes.",
                    errorDomain: "HewnAudio",
                    errorCode: failureReason == .deviceMismatch ? 7 : 5,
                    suggestBuiltInMic: shouldSuggestBuiltInMic(
                        requestedTransport: requestedTransport,
                        actualTransport: actualTransport,
                        hasBuiltInInput: hasBuiltInInput
                    ),
                    isRecoverable: false
                )
            )
            return
        }

        if let recoveryDeadlineDelay {
            let recTimer = deadlineScheduler.schedule(after: recoveryDeadlineDelay) { [weak self] in
                self?.handleDeadline(sessionID: sessionID, generation: generation, isRecovery: true)
            }
            var cancelRec = false
            lock.lock()
            if let session = active,
               session.sessionID == sessionID,
               session.generation == generation,
               !session.finalized,
               session.phase == .recovering,
               session.deadlineTimer == nil {
                session.deadlineTimer = recTimer
            } else {
                cancelRec = true
            }
            lock.unlock()
            if cancelRec { recTimer.cancel() }
        }

        if let eventToEmit { emit(eventToEmit) }

        if record.tapInstalled {
            record.engine.removeTap()
            record.tapInstalled = false
        }
        record.engine.prepareForRebuild()

        attemptInstallAndStart(
            record: record,
            sessionID: sessionID,
            generation: generation,
            requestedTransport: requestedTransport,
            isInitialStart: false,
            retryReason: reason
        )
    }

    // MARK: - Buffer ingestion (called from real-time audio callback)

    private func handleIncomingBuffer(
        samples: UnsafeBufferPointer<Float>,
        format: AudioStreamSpec,
        sessionID: UInt64,
        generation: UInt64,
        tapToken: UInt64
    ) {
        guard !samples.isEmpty, format.isValid else { return }

        let now = clock.now()
        let maxSamples = max(0, Int(config.targetSampleRate * config.maxDurationSeconds))
        let hasLevelCallback: Bool
        let isSilentSoFar: Bool
        lock.lock()
        hasLevelCallback = _onLevel != nil
        isSilentSoFar = active?.hasNonZeroAudio == false
        lock.unlock()

        // -120 dBFS: far below any live microphone's own noise, but above converter rounding dust.
        let foundSound = isSilentSoFar && samples.contains { abs($0) > 1e-6 }

        var normalizedLevel: Float = 0
        if hasLevelCallback {
            var sumSq: Float = 0
            for s in samples { sumSq += s * s }
            let rms = sqrt(sumSq / Float(samples.count))
            normalizedLevel = min(1.0, max(0.0, rms * 6.5))
        }

        var timersToCancel: [any AudioCaptureCancellable] = []
        var eventsToEmit: [AudioCaptureEvent] = []
        var emitLevelValue: Float?
        var notifyMaxDurationCallback: (@Sendable () -> Void)?
        var levelCallback: (@Sendable (Float) -> Void)?
        var shouldArmSilenceCap = false

        lock.lock()
        guard let session = active,
              session.sessionID == sessionID,
              session.generation == generation,
              session.tapToken == tapToken,
              !session.finalized,
              session.phase.allowsBuffers else {
            lock.unlock()
            return
        }

        session.lastBufferUptime = now
        if let previous = session.diagnostics.lastBufferAt {
            session.diagnostics.maxBufferGap = max(session.diagnostics.maxBufferGap ?? 0, now - previous)
        }
        session.diagnostics.lastBufferAt = now
        if let prevFormat = session.lastBufferFormat {
            if !prevFormat.matches(format) {
                session.diagnostics.appendFormatChange(at: now, generation: generation, spec: format)
            }
            session.lastBufferFormat = format
        } else {
            session.lastBufferFormat = format
        }

        session.samples.append(samples, limit: maxSamples)
        session.diagnostics.frameCount = session.samples.count
        if foundSound && !session.hasNonZeroAudio {
            session.hasNonZeroAudio = true
            session.diagnostics.firstNonZeroAt = now
        }

        if !session.hasReceivedBuffer {
            session.hasReceivedBuffer = true
            session.phase = .listening
            session.steadyAudioStart = now
            session.diagnostics.firstBufferAt = now
            session.diagnostics.appendEvent(at: now, kind: "firstBuffer", generation: generation)
            if let timer = session.deadlineTimer {
                session.deadlineTimer = nil
                timersToCancel.append(timer)
            }
            if let timer = session.standInTimer {
                session.standInTimer = nil
                timersToCancel.append(timer)
            }
            shouldArmSilenceCap = true
        } else if session.phase == .recovering {
            session.phase = .listening
            session.steadyAudioStart = now
            session.diagnostics.appendEvent(at: now, kind: "recovered", generation: generation)
            if let timer = session.deadlineTimer {
                session.deadlineTimer = nil
                timersToCancel.append(timer)
            }
            eventsToEmit.append(.recovered(
                sessionID: sessionID,
                actualTransport: session.diagnostics.actualTransport,
                format: format,
                at: now
            ))
        } else if session.phase == .listening {
            if let steadyStart = session.steadyAudioStart {
                if session.retryCount > 0 && now - steadyStart >= config.steadyAudioResetSeconds {
                    session.retryCount = 0
                    session.startFailures = 0
                    session.routeChangedAt = nil
                    session.recoveryDeadlineAt = nil
                    session.recoveryCount = 0
                    session.deviceResets = 0
                    session.diagnostics.appendEvent(at: now, kind: "retryBudgetReset", generation: generation)
                }
            } else {
                session.steadyAudioStart = now
            }
        }

        // A Bluetooth microphone sends zeros while its link opens. Speech in that time is lost, so do
        // not tell the user to talk yet.
        if !session.listeningReported,
           session.hasNonZeroAudio || session.silenceCapExpired || session.diagnostics.actualTransport != .bluetooth {
            eventsToEmit.append(reportListening(session, format: format, at: now))
            shouldArmSilenceCap = false
            if let timer = session.silenceCapTimer {
                session.silenceCapTimer = nil
                timersToCancel.append(timer)
            }
        }

        if maxSamples > 0 && session.samples.count >= maxSamples && !session.maxDurationNotified {
            session.maxDurationNotified = true
            session.diagnostics.appendEvent(at: now, kind: "maxDurationReached", generation: generation)
            eventsToEmit.append(.maxDurationReached(sessionID: sessionID, at: now))
            notifyMaxDurationCallback = _onMaxDurationReached
        }

        if hasLevelCallback {
            session.currentLevel = normalizedLevel
            if now - session.lastLevelEmit >= 0.05 {
                session.lastLevelEmit = now
                emitLevelValue = normalizedLevel
                levelCallback = _onLevel
            }
        }
        lock.unlock()

        for timer in timersToCancel { timer.cancel() }
        for event in eventsToEmit { emit(event) }
        if shouldArmSilenceCap {
            armSilenceCap(sessionID: sessionID, generation: generation)
        }
        if let emitLevelValue, let levelCallback {
            levelCallback(emitLevelValue)
        }
        if let notifyMaxDurationCallback {
            DispatchQueue.main.async {
                notifyMaxDurationCallback()
            }
        }
    }

    /// Call with `lock` held.
    private func reportListening(_ session: SessionState, format: AudioStreamSpec, at now: TimeInterval) -> AudioCaptureEvent {
        session.listeningReported = true
        return .firstBuffer(
            sessionID: session.sessionID,
            gestureID: session.gestureID,
            actualTransport: session.diagnostics.actualTransport,
            format: format,
            frameCount: session.samples.count,
            at: now
        )
    }

    private func armSilenceCap(sessionID: UInt64, generation: UInt64) {
        let timer = deadlineScheduler.schedule(after: config.bluetoothSilenceCapSeconds) { [weak self] in
            self?.handleSilenceCap(sessionID: sessionID, generation: generation)
        }
        var cancelTimer = false
        lock.lock()
        if let session = active,
           session.sessionID == sessionID,
           session.generation == generation,
           !session.finalized,
           !session.listeningReported {
            session.silenceCapTimer = timer
        } else {
            cancelTimer = true
        }
        lock.unlock()
        if cancelTimer { timer.cancel() }
    }

    private func handleSilenceCap(sessionID: UInt64, generation: UInt64) {
        var event: AudioCaptureEvent?
        lock.lock()
        if let session = active,
           session.sessionID == sessionID,
           session.generation == generation,
           !session.finalized,
           !session.listeningReported {
            session.silenceCapTimer = nil
            session.silenceCapExpired = true
            // While the route is being rebuilt nothing records, so the next buffer reports instead.
            if session.phase == .listening, let format = session.lastBufferFormat {
                event = reportListening(session, format: format, at: clock.now())
            }
        }
        lock.unlock()
        if let event { emit(event) }
    }

    // MARK: - Deadlines & terminal failure/interruption

    private func handleDeadline(sessionID: UInt64, generation: UInt64, isRecovery: Bool) {
        // Never query CoreAudio/backend devices on the deadline path: enumeration itself can hang
        // while engine startup is blocked, which would defeat the deadline (including stale timers).
        var pendingBlocked = false
        var requestedTransport: AudioInputTransport = .systemDefault
        var actualTransport: AudioInputTransport = .unknown
        var hasBuffer = false
        var hasBuiltInInput = false

        lock.lock()
        guard let session = active,
              session.sessionID == sessionID,
              session.generation == generation,
              !session.finalized,
              session.phase.isActive else {
            lock.unlock()
            return
        }
        if isRecovery && session.phase != .recovering {
            lock.unlock()
            return
        }
        if !isRecovery && session.hasReceivedBuffer {
            lock.unlock()
            return
        }
        pendingBlocked = (pendingStartSessionID == sessionID && engineInFlight)
        requestedTransport = session.diagnostics.requestedTransport
        actualTransport = session.diagnostics.actualTransport
        hasBuffer = session.hasReceivedBuffer
        hasBuiltInInput = session.hasBuiltInInput
        lock.unlock()

        let reason: AudioCaptureFailureReason
        let message: String
        if pendingBlocked {
            reason = .previousTeardownPending
            message = "Previous microphone session is still shutting down."
        } else if isRecovery || hasBuffer {
            reason = .streamInterrupted
            message = "Microphone stopped responding during capture."
        } else {
            reason = .startDeadlineExpired
            message = "Microphone startup timed out."
        }

        failOrInterrupt(
            sessionID: sessionID,
            generation: generation,
            failure: AudioCaptureFailure(
                reason: reason,
                message: message,
                errorDomain: "HewnAudio",
                errorCode: 6,
                suggestBuiltInMic: shouldSuggestBuiltInMic(
                    requestedTransport: requestedTransport,
                    actualTransport: actualTransport,
                    hasBuiltInInput: hasBuiltInInput
                ),
                isRecoverable: false
            )
        )
    }

    /// Handles a failed start on `lifecycleQueue`, after its engine is torn down. When the failed
    /// microphone was a stand-in, starts the Bluetooth default that the user really has selected.
    private func failAttempt(
        sessionID: UInt64,
        generation: UInt64,
        failure: AudioCaptureFailure
    ) {
        var fallsBack = false
        var staleTimers: [any AudioCaptureCancellable] = []
        lock.lock()
        if let session = active,
           session.sessionID == sessionID,
           session.generation == generation,
           !session.finalized,
           session.phase == .starting,
           session.usesStandIn {
            staleTimers = [session.retryTimer, session.debounceTimer, session.standInTimer].compactMap { $0 }
            session.retryTimer = nil
            session.debounceTimer = nil
            session.standInTimer = nil
            session.debounceToken &+= 1
            session.tapToken &+= 1
            session.usesStandIn = false
            session.avoidsBluetoothDefault = false
            session.retryCount = 0
            session.startFailures = 0
            session.pendingConfigChange = false
            session.diagnostics.appendEvent(
                at: clock.now(),
                kind: "standInFailed:\(failure.reason.rawValue)",
                generation: generation,
                errorDomain: failure.errorDomain,
                errorCode: failure.errorCode
            )
            fallsBack = true
        }
        lock.unlock()
        for timer in staleTimers { timer.cancel() }
        if fallsBack {
            openAndStartEngine(sessionID: sessionID, generation: generation)
        } else {
            failOrInterrupt(sessionID: sessionID, generation: generation, failure: failure)
        }
    }

    private func armStandInTimeout(sessionID: UInt64, generation: UInt64, after delay: TimeInterval) {
        let timer = deadlineScheduler.schedule(after: delay) { [weak self] in
            self?.lifecycleScheduler.schedule(after: 0) { [weak self] in
                self?.handleStandInTimeout(sessionID: sessionID, generation: generation)
            }
        }
        var staleTimer: (any AudioCaptureCancellable)? = timer
        lock.lock()
        if let session = active,
           session.sessionID == sessionID,
           session.generation == generation,
           !session.finalized,
           session.usesStandIn,
           !session.hasReceivedBuffer {
            staleTimer = session.standInTimer
            session.standInTimer = timer
        }
        lock.unlock()
        staleTimer?.cancel()
    }

    /// The stand-in started but sent nothing. Runs on `lifecycleQueue`.
    private func handleStandInTimeout(sessionID: UInt64, generation: UInt64) {
        lock.lock()
        // A rebuild in flight arms the timeout again when it returns.
        guard let session = active,
              session.sessionID == sessionID,
              session.generation == generation,
              !session.finalized,
              session.phase == .starting,
              session.usesStandIn,
              !engineInFlight,
              let record = session.engineRecord else {
            lock.unlock()
            return
        }
        session.standInTimer = nil
        // Drops a buffer that arrives during the teardown, so the session stays in `.starting`.
        session.tapToken &+= 1
        session.engineRecord = nil
        engineInFlight = true
        engineGroup.enter()
        lock.unlock()

        Self.tearDownEngine(record)
        finishEngineOperationAndKickPending()
        failAttempt(
            sessionID: sessionID,
            generation: generation,
            failure: AudioCaptureFailure(
                reason: .noAudioReceived,
                message: "Microphone didn’t send any audio.",
                errorDomain: "HewnAudio",
                errorCode: 2,
                suggestBuiltInMic: false,
                isRecoverable: false
            )
        )
    }

    private func failOrInterrupt(
        sessionID: UInt64,
        generation: UInt64,
        failure: AudioCaptureFailure
    ) {
        let now = clock.now()
        var timersToCancel: [any AudioCaptureCancellable] = []
        var engineToTearDown: EngineRecord?
        var eventToEmit: AudioCaptureEvent?
        var waiterToSignal: StartWaiter?
        var legacyCaptureLost: (@Sendable () -> Void)?

        lock.lock()
        guard let session = active,
              session.sessionID == sessionID,
              session.generation == generation,
              !session.finalized,
              session.phase.isActive else {
            lock.unlock()
            return
        }

        let captured = session.samples.drain()
        session.currentLevel = 0
        session.finalized = true
        session.tapToken &+= 1
        session.debounceToken &+= 1
        session.diagnostics.stoppedAt = now
        session.diagnostics.frameCount = captured.count
        session.diagnostics.errorDomain = failure.errorDomain
        session.diagnostics.errorCode = failure.errorCode
        timersToCancel = drainTimers(of: session)
        waiterToSignal = takeStartWaiter(from: session)
        lastFailure = failure

        if pendingStartSessionID == sessionID {
            pendingStartSessionID = nil
        }

        if session.hasReceivedBuffer && !captured.isEmpty {
            session.phase = .interrupted
            session.diagnostics.appendEvent(
                at: now,
                kind: "interrupted:\(failure.reason.rawValue)",
                generation: generation,
                errorDomain: failure.errorDomain,
                errorCode: failure.errorCode
            )
            eventToEmit = .interrupted(
                sessionID: sessionID,
                failure: failure,
                partialFrameCount: captured.count,
                partialSamples: captured.toArray(),
                diagnostics: session.diagnostics
            )
            legacyCaptureLost = _onCaptureLost
        } else {
            session.phase = .failed
            session.diagnostics.appendEvent(
                at: now,
                kind: "failed:\(failure.reason.rawValue)",
                generation: generation,
                errorDomain: failure.errorDomain,
                errorCode: failure.errorCode
            )
            eventToEmit = .failed(
                sessionID: sessionID,
                failure: failure,
                diagnostics: session.diagnostics
            )
            if session.diagnostics.startReturnedAt != nil {
                legacyCaptureLost = _onCaptureLost
            }
        }

        nextGeneration &+= 1
        active = nil

        if !engineInFlight, let record = session.engineRecord {
            session.engineRecord = nil
            engineToTearDown = record
            engineInFlight = true
            engineGroup.enter()
        } else {
            session.engineRecord = nil
        }
        lock.unlock()

        for timer in timersToCancel { timer.cancel() }

        if let record = engineToTearDown {
            lifecycleScheduler.schedule(after: 0) { [weak self] in
                Self.tearDownEngine(record)
                self?.finishEngineOperationAndKickPending()
            }
        }

        if let waiter = waiterToSignal {
            waiter.signal(.failure(Self.makeNSError(
                reason: failure.reason,
                message: failure.message,
                domain: failure.errorDomain ?? "HewnAudio",
                code: failure.errorCode ?? 6
            )))
        }
        if let eventToEmit {
            emit(eventToEmit)
        }
        if let legacyCaptureLost {
            legacyCaptureLost()
        }
    }

    // MARK: - Helpers

    /// The transport of the microphone that is really recording. Without a selected device,
    /// `AVAudioEngine` binds to its own private aggregate, so ask what the system default is instead.
    /// Runs on `lifecycleQueue`, never on the deadline path.
    private func resolvedTransport(of record: EngineRecord) -> AudioInputTransport {
        let reported = record.engine.effectiveInputTransport()
        guard record.expectedDeviceID == nil, reported == .aggregate || reported == .unknown else { return reported }
        // The default can be missing for a moment while a route changes; keep the last one then.
        if let current = backend.defaultInputDevice()?.transport, current != .unknown {
            record.defaultTransport = current
        }
        return record.defaultTransport
    }

    private func detachRecordFromActiveIfSame(record: EngineRecord, sessionID: UInt64, generation: UInt64) {
        lock.lock()
        if let session = active,
           session.sessionID == sessionID,
           session.generation == generation,
           session.engineRecord === record {
            session.engineRecord = nil
        }
        lock.unlock()
    }

    private static func tearDownEngine(_ record: EngineRecord) {
        if record.observerAttached {
            record.observerAttached = false
            record.engine.removeConfigurationChangeHandler()
        }
        if record.tapInstalled {
            record.tapInstalled = false
            record.engine.removeTap()
        }
        record.engine.stop()
    }

    private func finishEngineOperationAndKickPending() {
        var nextToStart: (sessionID: UInt64, generation: UInt64)?
        lock.lock()
        engineInFlight = false
        if let pendingID = pendingStartSessionID,
           let session = active,
           session.sessionID == pendingID,
           !session.finalized,
           session.phase == .starting {
            pendingStartSessionID = nil
            nextToStart = (session.sessionID, session.generation)
        } else {
            pendingStartSessionID = nil
        }
        engineGroup.leave()
        lock.unlock()

        if let next = nextToStart {
            lifecycleScheduler.schedule(after: 0) { [weak self] in
                self?.openAndStartEngine(sessionID: next.sessionID, generation: next.generation)
            }
        }
    }

    private func drainTimers(of session: SessionState) -> [any AudioCaptureCancellable] {
        var timers: [any AudioCaptureCancellable] = []
        if let t = session.deadlineTimer {
            session.deadlineTimer = nil
            timers.append(t)
        }
        if let t = session.debounceTimer {
            session.debounceTimer = nil
            timers.append(t)
        }
        if let t = session.retryTimer {
            session.retryTimer = nil
            timers.append(t)
        }
        if let t = session.silenceCapTimer {
            session.silenceCapTimer = nil
            timers.append(t)
        }
        if let t = session.standInTimer {
            session.standInTimer = nil
            timers.append(t)
        }
        return timers
    }

    private func takeStartWaiter(from session: SessionState) -> StartWaiter? {
        guard var waiter = session.startWaiter, !waiter.completed else { return nil }
        waiter.completed = true
        session.startWaiter = nil
        return waiter
    }

    private func emit(_ event: AudioCaptureEvent) {
        let handler: (@Sendable (AudioCaptureEvent) -> Void)?
        lock.lock()
        handler = _onSessionEvent
        lock.unlock()
        guard let handler else { return }
        eventDispatcher { [emitLock] in
            emitLock.lock()
            defer { emitLock.unlock() }
            handler(event)
        }
    }

    private func cachedHasBuiltInInput(sessionID: UInt64, generation: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let session = active,
              session.sessionID == sessionID,
              session.generation == generation else {
            return false
        }
        return session.hasBuiltInInput
    }

    private func shouldSuggestBuiltInMic(
        requestedTransport: AudioInputTransport,
        actualTransport: AudioInputTransport,
        hasBuiltInInput: Bool
    ) -> Bool {
        guard hasBuiltInInput else { return false }
        if requestedTransport == .builtIn || actualTransport == .builtIn {
            return false
        }
        return true
    }

    private static func classifyBackendError(_ error: Error) -> (
        reason: AudioCaptureFailureReason,
        message: String,
        domain: String?,
        code: Int?,
        recoverable: Bool
    ) {
        if case let AudioBackendError.failure(reason, message, domain, code, recoverable) = error {
            return (reason, message, domain, code, recoverable)
        }
        let ns = error as NSError
        let reason: AudioCaptureFailureReason = (ns.domain == "HewnAudio" && ns.code == 5)
            ? .tapInstallFailed
            : .engineStartFailed
        return (reason, ns.localizedDescription, ns.domain, ns.code, true)
    }

    private static func makeNSError(
        reason: AudioCaptureFailureReason,
        message: String,
        domain: String,
        code: Int
    ) -> NSError {
        NSError(
            domain: domain,
            code: code,
            userInfo: [
                NSLocalizedDescriptionKey: message,
                "HewnCaptureFailureReason": reason.rawValue
            ]
        )
    }
}
