import Foundation

/// Pure Foundation session-identity gates and delivery/outcome adapters used by `AppState`.
/// Keeping this logic free of AppKit/SwiftUI allows deterministic integration tests on both
/// Linux and macOS against the exact production gating types.

struct SessionCueGate: Equatable, Sendable {
    private(set) var armedSessionID: UInt64?
    private(set) var armedGestureID: String?
    private var lastConsumedSessionID: UInt64?

    mutating func arm(sessionID: UInt64, gestureID: String?) {
        armedSessionID = sessionID
        armedGestureID = gestureID
        if lastConsumedSessionID == sessionID {
            lastConsumedSessionID = nil
        }
    }

    mutating func cancel(sessionID: UInt64? = nil) {
        if let sessionID, armedSessionID != sessionID { return }
        armedSessionID = nil
        armedGestureID = nil
    }

    /// Disarms and allows cue playback at most once for the exact armed `(sessionID, gestureID)`.
    /// Always consumes the arm even when `soundEnabled` is `false`, so enabling sound mid-utterance
    /// never triggers a late cue.
    mutating func consumeFirstBuffer(
        sessionID: UInt64,
        gestureID: String?,
        soundEnabled: Bool
    ) -> Bool {
        guard lastConsumedSessionID != sessionID,
              armedSessionID == sessionID,
              armedGestureID == gestureID else {
            return false
        }
        armedSessionID = nil
        armedGestureID = nil
        lastConsumedSessionID = sessionID
        return soundEnabled
    }
}

struct CaptureSessionGate: Equatable, Sendable {
    private(set) var activeAppSessionID: String?
    private(set) var activeRecorderSessionID: UInt64?
    private(set) var activeGestureID: UInt64?
    private(set) var activeTriggerMode: String?
    private(set) var hasReceivedFirstBuffer = false
    private(set) var isRecovering = false

    mutating func activate(
        appSessionID: String,
        recorderSessionID: UInt64,
        gestureID: UInt64?,
        triggerMode: String
    ) {
        activeAppSessionID = appSessionID
        activeRecorderSessionID = recorderSessionID
        activeGestureID = gestureID
        activeTriggerMode = triggerMode
        hasReceivedFirstBuffer = false
        isRecovering = false
    }

    mutating func clear(recorderSessionID: UInt64? = nil) {
        if let recorderSessionID, activeRecorderSessionID != recorderSessionID { return }
        activeAppSessionID = nil
        activeRecorderSessionID = nil
        activeGestureID = nil
        activeTriggerMode = nil
        hasReceivedFirstBuffer = false
        isRecovering = false
    }

    func matches(recorderSessionID: UInt64) -> Bool {
        activeRecorderSessionID == recorderSessionID
    }

    func matches(recorderSessionID: UInt64, gestureID: String?) -> Bool {
        guard activeRecorderSessionID == recorderSessionID else { return false }
        return activeGestureID.map(String.init) == gestureID
    }

    func matches(gestureID: UInt64?) -> Bool {
        guard activeRecorderSessionID != nil else { return false }
        guard let gestureID else { return true }
        return activeGestureID == gestureID
    }

    mutating func acceptFirstBuffer(
        recorderSessionID: UInt64,
        gestureID: String?,
        frameCount: Int
    ) -> Bool {
        guard frameCount > 0,
              matches(recorderSessionID: recorderSessionID, gestureID: gestureID),
              !hasReceivedFirstBuffer else {
            return false
        }
        hasReceivedFirstBuffer = true
        isRecovering = false
        return true
    }

    mutating func markRecovering(recorderSessionID: UInt64) -> Bool {
        guard matches(recorderSessionID: recorderSessionID) else { return false }
        isRecovering = true
        return true
    }

    mutating func markRecovered(recorderSessionID: UInt64) -> Bool {
        guard matches(recorderSessionID: recorderSessionID) else { return false }
        isRecovering = false
        return true
    }

    var isStarting: Bool {
        activeRecorderSessionID != nil && !hasReceivedFirstBuffer
    }

    var isHandsFree: Bool {
        activeRecorderSessionID != nil && activeTriggerMode == "hands-free"
    }

    var isClickStarted: Bool {
        activeRecorderSessionID != nil && activeTriggerMode == "toggle"
    }

    /// Shortcut-owned captures are cancelled exclusively via `HotkeyMonitor.onGestureTransition`
    /// (`reason == .escape`), so `onEscapeCancel` only cancels click-started captures or busy
    /// transcription/rendering/insertion pipelines.
    static func shouldCancelOnEscape(
        activeStage: SessionStage?,
        activeTriggerMode: String?,
        activeGestureID: UInt64?,
        recorderRecording: Bool,
        pipelineBusy: Bool
    ) -> Bool {
        if activeGestureID != nil {
            return false
        }
        let toggleRecording = (activeStage == .recording || recorderRecording) && activeTriggerMode == "toggle"
        return toggleRecording || pipelineBusy
    }
}

enum SessionEventAction: Equatable, Sendable {
    case ignore
    case markStarting
    case firstBufferAccepted(playCue: Bool, notifyGestureID: UInt64?)
    case markRecovering
    case markRecovered
    case maxDurationReached(gestureID: UInt64?)
    case finished(AudioCaptureResult)
    case interrupted(failure: AudioCaptureFailure, partialSamples: [Float], notifyGestureID: UInt64?, diagnostics: AudioCaptureDiagnostics)
    case failed(failure: AudioCaptureFailure, notifyGestureID: UInt64?, diagnostics: AudioCaptureDiagnostics)
    case cancelled(reason: AudioCaptureCancelReason, diagnostics: AudioCaptureDiagnostics)
}

/// Applies A2 `AudioCaptureEvent` strictly through `CaptureSessionGate` and `SessionCueGate`.
/// Rejects stale sessions, mismatched gesture IDs, empty first buffers, and duplicate cues.
enum CaptureSessionEventRouter {
    static func route(
        _ event: AudioCaptureEvent,
        sessionGate: inout CaptureSessionGate,
        cueGate: inout SessionCueGate,
        soundEnabled: Bool
    ) -> SessionEventAction {
        switch event {
        case .starting(let sessionID, let gestureID, _, _):
            guard sessionGate.matches(recorderSessionID: sessionID, gestureID: gestureID),
                  !sessionGate.hasReceivedFirstBuffer else {
                return .ignore
            }
            return .markStarting

        case .firstBuffer(let sessionID, let gestureID, _, _, let frameCount, _):
            guard sessionGate.acceptFirstBuffer(
                recorderSessionID: sessionID,
                gestureID: gestureID,
                frameCount: frameCount
            ) else {
                return .ignore
            }
            let playCue = cueGate.consumeFirstBuffer(
                sessionID: sessionID,
                gestureID: gestureID,
                soundEnabled: soundEnabled
            )
            return .firstBufferAccepted(
                playCue: playCue,
                notifyGestureID: sessionGate.activeGestureID
            )

        case .recovering(let sessionID, _, _, _):
            return sessionGate.markRecovering(recorderSessionID: sessionID) ? .markRecovering : .ignore

        case .recovered(let sessionID, _, _, _):
            return sessionGate.markRecovered(recorderSessionID: sessionID) ? .markRecovered : .ignore

        case .maxDurationReached(let sessionID, _):
            guard sessionGate.matches(recorderSessionID: sessionID) else { return .ignore }
            return .maxDurationReached(gestureID: sessionGate.activeGestureID)

        case .finished(let result):
            guard sessionGate.matches(recorderSessionID: result.sessionID) else { return .ignore }
            cueGate.cancel(sessionID: result.sessionID)
            sessionGate.clear(recorderSessionID: result.sessionID)
            return .finished(result)

        case .interrupted(let sessionID, let failure, let partialFrameCount, let partialSamples, let diagnostics):
            guard sessionGate.matches(recorderSessionID: sessionID) else { return .ignore }
            let gestureID = sessionGate.activeGestureID
            cueGate.cancel(sessionID: sessionID)
            sessionGate.clear(recorderSessionID: sessionID)
            let samples = partialFrameCount > 0 ? partialSamples : []
            return .interrupted(
                failure: failure,
                partialSamples: samples,
                notifyGestureID: gestureID,
                diagnostics: diagnostics
            )

        case .failed(let sessionID, let failure, let diagnostics):
            guard sessionGate.matches(recorderSessionID: sessionID) else { return .ignore }
            let gestureID = sessionGate.activeGestureID
            cueGate.cancel(sessionID: sessionID)
            sessionGate.clear(recorderSessionID: sessionID)
            return .failed(failure: failure, notifyGestureID: gestureID, diagnostics: diagnostics)

        case .cancelled(let sessionID, let reason, let diagnostics):
            guard sessionGate.matches(recorderSessionID: sessionID) else { return .ignore }
            cueGate.cancel(sessionID: sessionID)
            sessionGate.clear(recorderSessionID: sessionID)
            return .cancelled(reason: reason, diagnostics: diagnostics)
        }
    }
}

extension DeliveryReceipt {
    var insertionStatus: InsertionStatus {
        InsertionStatus(rawValue: insertionStatusRaw) ?? .notAttempted
    }

    var insertionMethod: InsertionMethod {
        InsertionMethod(rawValue: insertionMethodRaw) ?? .none
    }

    var clipboardStatus: ClipboardWriteStatus {
        ClipboardWriteStatus(rawValue: clipboardStatusRaw) ?? .notRequested
    }

    /// Command-V was sent as intended. Nothing went wrong; the field just was not read back.
    var pasteWasSent: Bool {
        outcome == .unconfirmed && insertionMethod == .commandV
    }

    init(from result: DirectDeliveryResult) {
        let mappedOutcome: DeliveryOutcome
        switch result.outcome {
        case .inserted:
            mappedOutcome = result.insertionMethod == .commandV ? .pasted : .inserted
        case .copied:
            mappedOutcome = .copied
        case .unconfirmed:
            mappedOutcome = .unconfirmed
        case .manualOnly:
            mappedOutcome = .manualOnly
        }
        self.init(
            outcome: mappedOutcome,
            pasted: result.inserted,
            copiedToClipboard: result.copiedToClipboard,
            manualPasteRequired: result.manualPasteRequired,
            targetAppName: result.targetAppName,
            headline: result.headline,
            detail: result.detail,
            insertionStatusRaw: result.insertionStatus.rawValue,
            insertionMethodRaw: result.insertionMethod.rawValue,
            clipboardStatusRaw: result.clipboardStatus.rawValue,
            draftMayBePartial: result.draftMayBePartial,
            recoverableDraftAvailable: result.recoverableDraftAvailable
        )
    }
}

enum PromptOfferPolicy {
    static func shouldOffer(
        receipt: DeliveryReceipt,
        text: String,
        targetIsSecure: Bool,
        targetIsSelfApp: Bool,
        promptEnabledStoredValue: Any?
    ) -> Bool {
        guard receipt.insertionSucceeded || receipt.outcome == .unconfirmed,
              !targetIsSecure,
              !targetIsSelfApp,
              !text.isEmpty else {
            return false
        }
        return PromptButtonPreference.isEnabled(storedValue: promptEnabledStoredValue)
    }
}

enum DraftCopyText {
    /// Returns the exact text manual Copy should place on the clipboard for a session:
    /// final approved/delivered text first (covers edited Review / accepted rewrites),
    /// then rendered draft, then raw transcript for error-stage drafts.
    static func bestCopyableText(for session: ActiveSession?) -> String? {
        guard let session, session.stage != .idle else { return nil }
        for candidate in [session.finalText, session.renderResult?.renderedText, session.rawTranscript] {
            if let candidate, !candidate.isEmpty {
                return candidate
            }
        }
        return nil
    }
}

enum DeliveryMessagePolicy {
    /// Produces a render-failure note consistent with the actual `DeliveryReceipt`, preventing
    /// any promise that the transcript was copied when copying was off, failed, or skipped to
    /// preserve a newer user clipboard copy (including legacy `DeliveryPolicy.swift:66` text).
    static func renderFailureNote(errorMessage: String?, receipt: DeliveryReceipt) -> String {
        let trimmed = errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lower = trimmed.lowercased()
        let promisesCopy = lower.contains("transcript copied")
            || lower.contains("will be copied")
            || lower.contains("copied to your clipboard")
        if !trimmed.isEmpty && (receipt.clipboardStatus == .written || !promisesCopy) {
            return trimmed
        }
        switch receipt.clipboardStatus {
        case .written:
            return "Rendering failed. Transcript was copied for manual paste; review in Afterquill if needed."
        case .failed:
            return "Rendering failed. Copying to your clipboard failed; copy or review in Afterquill if needed."
        case .overwrittenByUser:
            return "Rendering failed. Your clipboard changed during dictation, so your newer copy was kept; copy or review in Afterquill if needed."
        case .notRequested, .temporary:
            return "Rendering failed. Clipboard was left unchanged; copy or review in Afterquill if needed."
        }
    }
}

struct AccessibilityReadinessCopy: Equatable, Sendable {
    let title: String
    let status: String
    let detail: String
    let readySummary: String
    let allowButtonTitle: String
    let allowButtonLabel: String

    static func make(accessibilityGranted: Bool, copyToClipboard: Bool) -> AccessibilityReadinessCopy {
        let status: String
        let detail: String
        let readySummary: String
        if accessibilityGranted {
            status = "On"
            detail = copyToClipboard
                ? "Inserts where your cursor is and leaves a copy on your clipboard."
                : "Inserts where your cursor is. If an app only accepts a paste, Afterquill uses your clipboard briefly, then restores it."
            readySummary = "All ready"
        } else if copyToClipboard {
            status = "Copy only"
            detail = "Allow Accessibility to insert directly. Until then, Afterquill copies the transcript once for manual ⌘V unless your clipboard changed."
            readySummary = "Ready · Copy only"
        } else {
            status = "Manual copy"
            detail = "Allow Accessibility to insert directly. Until then, your clipboard stays unchanged and you can copy drafts from Dictation or Review."
            readySummary = "Ready · Manual copy"
        }
        return AccessibilityReadinessCopy(
            title: "Auto-insert",
            status: status,
            detail: detail,
            readySummary: readySummary,
            allowButtonTitle: "Allow auto-insert",
            allowButtonLabel: "Allow Accessibility for automatic insertion"
        )
    }
}

enum OverlayIndicatorPhase: Equatable, Sendable {
    case hidden
    case starting
    case reconnecting
    case listening

    static func resolve(
        indicatorVisible: Bool,
        isCaptureStarting: Bool,
        isCaptureRecovering: Bool
    ) -> OverlayIndicatorPhase {
        guard indicatorVisible else { return .hidden }
        if isCaptureStarting { return .starting }
        if isCaptureRecovering { return .reconnecting }
        return .listening
    }
}

/// Builds a redacted, numeric-only correlation summary from A1 gesture trace events and A2
/// session diagnostics for opt-in `LatencyLogWriter` output (never called on audio callbacks).
enum SessionDiagnosticsCorrelator {
    static let maxBufferedGestureEvents = 32

    static func append(_ event: GestureTraceEvent, into buffer: inout [GestureTraceEvent]) {
        if buffer.count >= maxBufferedGestureEvents {
            buffer.removeFirst(buffer.count - maxBufferedGestureEvents + 1)
        }
        buffer.append(event)
    }

    static func summarize(
        gestureID: UInt64?,
        gestureEvents: [GestureTraceEvent],
        diagnostics: AudioCaptureDiagnostics,
        outcome: String,
        fallbackErrorDomain: String? = nil,
        fallbackErrorCode: Int? = nil
    ) -> CaptureLatencySummary {
        let matchedStart = gestureID.flatMap { gid in
            gestureEvents.last { $0.gestureId == gid && $0.transitionKind == .start }
        }
        let parsedGestureID = gestureID ?? diagnostics.gestureID.flatMap(UInt64.init)
        return CaptureLatencySummary(
            gestureId: parsedGestureID,
            captureSessionId: diagnostics.sessionID,
            captureGeneration: diagnostics.generation,
            gestureMode: matchedStart?.mode?.rawValue,
            gestureDownAtMs: matchedStart?.pressStartedAtMs,
            gestureAcceptedAtMs: matchedStart?.recognizedAtMs,
            startRequestedAt: diagnostics.startRequestedAt,
            engineCreatedAt: diagnostics.engineCreatedAt,
            startReturnedAt: diagnostics.startReturnedAt,
            firstBufferAt: diagnostics.firstBufferAt,
            firstNonZeroAt: diagnostics.firstNonZeroAt,
            stoppedAt: diagnostics.stoppedAt,
            frameCount: diagnostics.frameCount,
            retryCount: diagnostics.retryCount,
            lastRouteIssue: diagnostics.lastRouteIssue,
            maxBufferGap: diagnostics.maxBufferGap,
            formatChangeCount: diagnostics.formatChanges.count,
            requestedTransport: CaptureLatencySummary.sanitizeTransport(diagnostics.requestedTransport.rawValue),
            actualTransport: CaptureLatencySummary.sanitizeTransport(diagnostics.actualTransport.rawValue),
            errorDomain: CaptureLatencySummary.sanitizeDomain(diagnostics.errorDomain ?? fallbackErrorDomain),
            errorCode: diagnostics.errorCode ?? fallbackErrorCode,
            captureOutcome: outcome
        )
    }
}
