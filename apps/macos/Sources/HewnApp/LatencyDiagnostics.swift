import Foundation

/// Pure, opt-in local latency diagnostics. Records only numeric monotonic intervals and fixed
/// outcome/worker labels; never audio, transcript text, target contents, app names or file paths.
enum DeliveryTimingMark: Hashable, Sendable {
    case clipboardWrite
    case axWriteDispatch
    case unicodeDispatch
    case pasteDispatch
    case completed
}

/// Thread-safe timing marks collected on the delivery thread.
final class DeliveryTimingCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var marks: [DeliveryTimingMark: TimeInterval] = [:]

    func mark(_ mark: DeliveryTimingMark, at time: TimeInterval? = nil) {
        let stamp = time ?? ProcessInfo.processInfo.systemUptime
        lock.lock()
        defer { lock.unlock() }
        if marks[mark] == nil {
            marks[mark] = stamp
        }
    }

    func time(for mark: DeliveryTimingMark) -> TimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        return marks[mark]
    }
}

/// Monotonic timestamps captured around WAV finalization, worker call and rendering.
struct TranscriptionMetrics: Equatable, Sendable {
    var wavDoneAt: TimeInterval?
    var workerStartAt: TimeInterval?
    var workerDoneAt: TimeInterval?
    var renderDoneAt: TimeInterval?
    var timings: TranscriptionTimings?
}

/// Redacted numeric summary of gesture timing and audio-capture diagnostics.
/// Contains only monotonic intervals, counts, and fixed enum labels — never audio, transcript
/// text, clipboard contents, app names, keycodes, raw device identifiers, or file paths.
struct CaptureLatencySummary: Equatable, Sendable {
    var gestureId: UInt64? = nil
    var captureSessionId: UInt64? = nil
    var captureGeneration: UInt64? = nil
    var gestureMode: String? = nil
    var gestureDownAtMs: Int? = nil
    var gestureAcceptedAtMs: Int? = nil
    var startRequestedAt: TimeInterval? = nil
    var engineCreatedAt: TimeInterval? = nil
    var startReturnedAt: TimeInterval? = nil
    var firstBufferAt: TimeInterval? = nil
    /// First sample above digital silence. A Bluetooth link can deliver zeros before this.
    var firstNonZeroAt: TimeInterval? = nil
    var stoppedAt: TimeInterval? = nil
    var frameCount: Int? = nil
    var retryCount: Int? = nil
    var lastRouteIssue: String? = nil
    var maxBufferGap: TimeInterval? = nil
    var maxLevelQueueDelay: TimeInterval? = nil
    var formatChangeCount: Int? = nil
    var requestedTransport: String? = nil
    var actualTransport: String? = nil
    var errorDomain: String? = nil
    var errorCode: Int? = nil
    var captureOutcome: String? = nil

    static let allowedTransportLabels: Set<String> = [
        "builtIn", "bluetooth", "usb", "aggregate", "virtual", "wired", "systemDefault", "other", "unknown"
    ]

    static func sanitizeTransport(_ raw: String?) -> String? {
        guard let raw, allowedTransportLabels.contains(raw) else { return nil }
        return raw
    }

    static func sanitizeDomain(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty, raw.count <= 48 else { return nil }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        guard raw.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return raw
    }
}

struct LatencyRecord: Codable, Equatable, Sendable {
    var schemaVersion: Int = 1
    var createdAtUnix: UInt64
    var trigger: String
    var outcome: String
    var pasteDispatched: Bool
    var worker: String?
    var coldStart: Bool?
    var fallbackFromHelper: Bool?
    var releaseToWavMs: UInt64?
    var releaseToDispatchMs: UInt64?
    var releaseToPasteMs: UInt64?
    var releaseToConfirmationMs: UInt64?
    var dispatchToConfirmationMs: UInt64?
    var workerCallMs: UInt64?
    var renderMs: UInt64?
    var queueMs: UInt64?
    var launchMs: UInt64?
    var modelLoadMs: UInt64?
    var inferenceMs: UInt64?
    var encodeMs: UInt64?
    var decodeMs: UInt64?
    var workerMs: UInt64?
    var gestureId: UInt64? = nil
    var captureSessionId: UInt64? = nil
    var captureGeneration: UInt64? = nil
    var gestureMode: String? = nil
    var gestureDownToAcceptedMs: UInt64? = nil
    var startToEngineCreatedMs: UInt64? = nil
    var startToEngineReturnMs: UInt64? = nil
    var startToFirstBufferMs: UInt64? = nil
    var captureDurationMs: UInt64? = nil
    var captureFrameCount: Int? = nil
    var captureRetryCount: Int? = nil
    var captureLastRouteIssue: String? = nil
    var maxBufferGapMs: UInt64? = nil
    var maxLevelQueueDelayMs: UInt64? = nil
    var captureFormatChangeCount: Int? = nil
    var requestedTransport: String? = nil
    var actualTransport: String? = nil
    var captureErrorDomain: String? = nil
    var captureErrorCode: Int? = nil
    var captureOutcome: String? = nil
    var deliveryMethod: String? = nil
    var clipboardStatus: String? = nil
    // Added after schema 1 shipped. All optional, so older lines still decode.
    var startToFirstNonZeroMs: UInt64? = nil
    var insertDispatchKind: String? = nil
    var releaseToInsertDispatchMs: UInt64? = nil
    var releaseToReadyMs: UInt64? = nil
}

struct LatencyTrace: Equatable, Sendable {
    let trigger: String
    let releaseAt: TimeInterval
    var wavDoneAt: TimeInterval?
    var workerStartAt: TimeInterval?
    var workerDoneAt: TimeInterval?
    var renderDoneAt: TimeInterval?
    var dispatchAt: TimeInterval?
    var confirmationAt: TimeInterval?
    /// When the text was sent to the target app, by whichever method was tried last.
    var insertDispatchAt: TimeInterval?
    var insertDispatchKind: String?
    /// When the pipeline finished and the next press is accepted.
    var readyForNextPressAt: TimeInterval?
    var pasteDispatched = false
    var timings: TranscriptionTimings?
    var captureSummary: CaptureLatencySummary?
    var deliveryMethod: String?
    var clipboardStatus: String?

    init(trigger: String, releaseAt: TimeInterval) {
        self.trigger = trigger
        self.releaseAt = releaseAt
    }

    mutating func apply(_ metrics: TranscriptionMetrics) {
        if let wavDoneAt = metrics.wavDoneAt { self.wavDoneAt = wavDoneAt }
        if let workerStartAt = metrics.workerStartAt { self.workerStartAt = workerStartAt }
        if let workerDoneAt = metrics.workerDoneAt { self.workerDoneAt = workerDoneAt }
        if let renderDoneAt = metrics.renderDoneAt { self.renderDoneAt = renderDoneAt }
        if let timings = metrics.timings { self.timings = timings }
    }

    mutating func applyCapture(_ summary: CaptureLatencySummary?) {
        self.captureSummary = summary
    }

    mutating func applyDeliveryOutcome(method: String?, clipboardStatus: String?) {
        self.deliveryMethod = method
        self.clipboardStatus = clipboardStatus
    }

    mutating func applyDelivery(_ capture: DeliveryTimingCapture?) {
        guard let capture else { return }
        if let completed = capture.time(for: .completed) {
            confirmationAt = completed
        }
        // A method that a field rejects is followed by the next one, so the latest dispatch is the
        // one that delivered the text.
        let dispatches: [(kind: String, mark: DeliveryTimingMark)] = [
            ("accessibility", .axWriteDispatch), ("unicode", .unicodeDispatch), ("paste", .pasteDispatch)
        ]
        for (kind, mark) in dispatches {
            guard let at = capture.time(for: mark), at >= insertDispatchAt ?? at else { continue }
            insertDispatchAt = at
            insertDispatchKind = kind
        }
        if let paste = capture.time(for: .pasteDispatch) {
            pasteDispatched = true
            dispatchAt = paste
        } else if let insertDispatchAt {
            dispatchAt = insertDispatchAt
        } else if let copy = capture.time(for: .clipboardWrite) {
            dispatchAt = copy
        }
    }

    func record(outcome: String, createdAtUnix: UInt64 = UInt64(Date().timeIntervalSince1970)) -> LatencyRecord {
        func milliseconds(from start: TimeInterval?, to end: TimeInterval?) -> UInt64? {
            guard let start, let end else { return nil }
            let delta = end - start
            guard delta.isFinite, delta >= 0 else { return nil }
            return UInt64((delta * 1000.0).rounded())
        }
        func milliseconds(fromMs start: Int?, toMs end: Int?) -> UInt64? {
            guard let start, let end, end >= start else { return nil }
            return UInt64(end - start)
        }
        let releaseToWav = milliseconds(from: releaseAt, to: wavDoneAt)
        let releaseToDispatch = milliseconds(from: releaseAt, to: dispatchAt)
        let releaseToPaste = pasteDispatched ? releaseToDispatch : nil
        let releaseToConfirmation = milliseconds(from: releaseAt, to: confirmationAt)
        let dispatchToConfirmation = milliseconds(from: dispatchAt, to: confirmationAt)
        let workerCall = milliseconds(from: workerStartAt, to: workerDoneAt)
        let render = milliseconds(from: workerDoneAt, to: renderDoneAt)
        let cap = captureSummary
        return LatencyRecord(
            createdAtUnix: createdAtUnix,
            trigger: trigger,
            outcome: outcome,
            pasteDispatched: pasteDispatched,
            worker: timings?.worker,
            coldStart: timings?.coldStart,
            fallbackFromHelper: timings?.fallbackFromHelper,
            releaseToWavMs: releaseToWav,
            releaseToDispatchMs: releaseToDispatch,
            releaseToPasteMs: releaseToPaste,
            releaseToConfirmationMs: releaseToConfirmation,
            dispatchToConfirmationMs: dispatchToConfirmation,
            workerCallMs: workerCall,
            renderMs: render,
            queueMs: timings?.queueMs,
            launchMs: timings?.launchMs,
            modelLoadMs: timings?.modelLoadMs,
            inferenceMs: timings?.inferenceMs,
            encodeMs: timings?.encodeMs,
            decodeMs: timings?.decodeMs,
            workerMs: timings?.workerMs,
            gestureId: cap?.gestureId,
            captureSessionId: cap?.captureSessionId,
            captureGeneration: cap?.captureGeneration,
            gestureMode: cap?.gestureMode,
            gestureDownToAcceptedMs: milliseconds(fromMs: cap?.gestureDownAtMs, toMs: cap?.gestureAcceptedAtMs),
            startToEngineCreatedMs: milliseconds(from: cap?.startRequestedAt, to: cap?.engineCreatedAt),
            startToEngineReturnMs: milliseconds(from: cap?.startRequestedAt, to: cap?.startReturnedAt),
            startToFirstBufferMs: milliseconds(from: cap?.startRequestedAt, to: cap?.firstBufferAt),
            captureDurationMs: milliseconds(from: cap?.startRequestedAt, to: cap?.stoppedAt),
            captureFrameCount: cap?.frameCount,
            captureRetryCount: cap?.retryCount,
            captureLastRouteIssue: cap?.lastRouteIssue.flatMap {
                ["deviceMismatch", "formatMismatch", "engineStopped"].contains($0) ? $0 : nil
            },
            maxBufferGapMs: milliseconds(from: 0, to: cap?.maxBufferGap),
            maxLevelQueueDelayMs: milliseconds(from: 0, to: cap?.maxLevelQueueDelay),
            captureFormatChangeCount: cap?.formatChangeCount,
            requestedTransport: CaptureLatencySummary.sanitizeTransport(cap?.requestedTransport),
            actualTransport: CaptureLatencySummary.sanitizeTransport(cap?.actualTransport),
            captureErrorDomain: CaptureLatencySummary.sanitizeDomain(cap?.errorDomain),
            captureErrorCode: cap?.errorCode,
            captureOutcome: cap?.captureOutcome,
            deliveryMethod: deliveryMethod,
            clipboardStatus: clipboardStatus,
            startToFirstNonZeroMs: milliseconds(from: cap?.startRequestedAt, to: cap?.firstNonZeroAt),
            insertDispatchKind: insertDispatchKind,
            releaseToInsertDispatchMs: milliseconds(from: releaseAt, to: insertDispatchAt),
            releaseToReadyMs: milliseconds(from: releaseAt, to: readyForNextPressAt)
        )
    }
}

enum LatencyLogWriter {
    /// Append one JSON line to `<dataDir>/logs/latency.jsonl` with owner-only permissions.
    /// Only called when the local, opt-in latency diagnostics setting is enabled.
    static func append(_ record: LatencyRecord, dataDir: String) {
        guard !dataDir.isEmpty else { return }
        guard let data = try? JSONEncoder().encode(record) else { return }
        let directory = URL(fileURLWithPath: dataDir).appendingPathComponent("logs", isDirectory: true)
        let file = directory.appendingPathComponent("latency.jsonl")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: file.path) {
                _ = FileManager.default.createFile(
                    atPath: file.path,
                    contents: nil,
                    attributes: [.posixPermissions: 0o600]
                )
            }
            var line = data
            line.append(0x0A)
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            _ = try handle.seekToEnd()
            try handle.write(contentsOf: line)
        } catch {
            // Diagnostics never interfere with dictation.
        }
    }

    static func clear(dataDir: String) {
        guard !dataDir.isEmpty else { return }
        let file = URL(fileURLWithPath: dataDir)
            .appendingPathComponent("logs", isDirectory: true)
            .appendingPathComponent("latency.jsonl")
        try? FileManager.default.removeItem(at: file)
    }
}
