import Foundation

var passed = 0
var failed = 0

@MainActor
func expect(_ condition: @autoclosure () -> Bool, _ label: String, _ detail: String = "") {
    if condition() {
        passed += 1
    } else {
        failed += 1
        let suffix = detail.isEmpty ? "" : " (\(detail))"
        print("FAIL: \(label)\(suffix)")
    }
}

func makeDiagnostics(sessionID: UInt64, gestureID: String? = "1") -> AudioCaptureDiagnostics {
    AudioCaptureDiagnostics(
        sessionID: sessionID,
        gestureID: gestureID,
        generation: sessionID,
        requestedTransport: .builtIn,
        actualTransport: .builtIn,
        startRequestedAt: 1.0,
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
}

func makeSampleResult(sessionID: UInt64, samples: [Float] = [0.1, 0.2]) -> AudioCaptureResult {
    AudioCaptureResult(
        sessionID: sessionID,
        chunks: AudioChunkSlice(samples),
        frameCount: samples.count,
        requestedTransport: .builtIn,
        actualTransport: .builtIn,
        reachedMaxDuration: false,
        diagnostics: makeDiagnostics(sessionID: sessionID)
    )
}

let sampleFailure = AudioCaptureFailure(
    reason: .startDeadlineExpired,
    message: "Microphone didn’t start",
    errorDomain: "HewnAudio",
    errorCode: 1,
    suggestBuiltInMic: true,
    isRecoverable: false
)
let sampleDiag = makeDiagnostics(sessionID: 1)
let sampleSpec = AudioStreamSpec(sampleRate: 16_000, channelCount: 1)

// MARK: - 1. Stale firstBuffer & cross-session identity gating (real AppSessionWiring types)

do {
    var sessionGate = CaptureSessionGate()
    var cueGate = SessionCueGate()

    // Session 1 starts (gesture 1), then session 2 starts (gesture 2) before session 1's late firstBuffer arrives.
    sessionGate.activate(appSessionID: "app-1", recorderSessionID: 1, gestureID: 1, triggerMode: "hold")
    cueGate.arm(sessionID: 1, gestureID: "1")

    sessionGate.activate(appSessionID: "app-2", recorderSessionID: 2, gestureID: 2, triggerMode: "hold")
    cueGate.arm(sessionID: 2, gestureID: "2")

    // Stale firstBuffer from session 1 must be ignored completely (0 cues, still starting, no notifyCaptureReady).
    let staleAction = CaptureSessionEventRouter.route(
        .firstBuffer(sessionID: 1, gestureID: "1", actualTransport: .bluetooth, format: sampleSpec, frameCount: 512, at: 1.5),
        sessionGate: &sessionGate,
        cueGate: &cueGate,
        soundEnabled: true
    )
    expect(staleAction == .ignore, "stale session-1 firstBuffer ignored after session-2 starts")
    expect(sessionGate.isStarting, "stale session-1 firstBuffer does not mark session-2 listening")
    expect(sessionGate.hasReceivedFirstBuffer == false, "session-2 hasReceivedFirstBuffer stays false")
    expect(cueGate.armedSessionID == 2, "session-2 cue arm stays intact")

    // Mismatched gesture ID on session 2 also ignored.
    let wrongGesture = CaptureSessionEventRouter.route(
        .firstBuffer(sessionID: 2, gestureID: "1", actualTransport: .builtIn, format: sampleSpec, frameCount: 512, at: 1.6),
        sessionGate: &sessionGate,
        cueGate: &cueGate,
        soundEnabled: true
    )
    expect(wrongGesture == .ignore, "mismatched gestureID firstBuffer ignored")

    // Zero-frame firstBuffer ignored.
    let emptyBuffer = CaptureSessionEventRouter.route(
        .firstBuffer(sessionID: 2, gestureID: "2", actualTransport: .builtIn, format: sampleSpec, frameCount: 0, at: 1.65),
        sessionGate: &sessionGate,
        cueGate: &cueGate,
        soundEnabled: true
    )
    expect(emptyBuffer == .ignore, "empty firstBuffer ignored")

    // Stale recovering/recovered/failed/interrupted/cancelled/finished/maxDuration from session 1 ignored.
    expect(
        CaptureSessionEventRouter.route(.recovering(sessionID: 1, attempt: 1, reason: .configurationChange, at: 1.7),
                                        sessionGate: &sessionGate, cueGate: &cueGate, soundEnabled: true) == .ignore,
        "stale recovering ignored"
    )
    expect(
        CaptureSessionEventRouter.route(.recovered(sessionID: 1, actualTransport: .builtIn, format: sampleSpec, at: 1.8),
                                        sessionGate: &sessionGate, cueGate: &cueGate, soundEnabled: true) == .ignore,
        "stale recovered ignored"
    )
    expect(
        CaptureSessionEventRouter.route(.failed(sessionID: 1, failure: sampleFailure, diagnostics: sampleDiag),
                                        sessionGate: &sessionGate, cueGate: &cueGate, soundEnabled: true) == .ignore,
        "stale failed ignored"
    )
    expect(
        CaptureSessionEventRouter.route(.interrupted(sessionID: 1, failure: sampleFailure, partialFrameCount: 4, partialSamples: [0.1, 0.2, 0.3, 0.4], diagnostics: sampleDiag),
                                        sessionGate: &sessionGate, cueGate: &cueGate, soundEnabled: true) == .ignore,
        "stale interrupted ignored"
    )
    expect(
        CaptureSessionEventRouter.route(.cancelled(sessionID: 1, reason: .cancelled, diagnostics: sampleDiag),
                                        sessionGate: &sessionGate, cueGate: &cueGate, soundEnabled: true) == .ignore,
        "stale cancelled ignored"
    )
    expect(
        CaptureSessionEventRouter.route(.maxDurationReached(sessionID: 1, at: 1.9),
                                        sessionGate: &sessionGate, cueGate: &cueGate, soundEnabled: true) == .ignore,
        "stale maxDurationReached ignored"
    )
    expect(
        CaptureSessionEventRouter.route(.finished(makeSampleResult(sessionID: 1)),
                                        sessionGate: &sessionGate, cueGate: &cueGate, soundEnabled: true) == .ignore,
        "stale finished ignored"
    )

    // Real firstBuffer for session 2 fires cue once and notifies gesture 2.
    let validAction = CaptureSessionEventRouter.route(
        .firstBuffer(sessionID: 2, gestureID: "2", actualTransport: .builtIn, format: sampleSpec, frameCount: 256, at: 2.0),
        sessionGate: &sessionGate,
        cueGate: &cueGate,
        soundEnabled: true
    )
    expect(validAction == .firstBufferAccepted(playCue: true, notifyGestureID: 2), "session-2 firstBuffer accepted with cue=true and gesture=2")
    expect(!sessionGate.isStarting, "session-2 transitions out of starting on firstBuffer")

    // Duplicate firstBuffer and recovery for session 2 never replay the cue.
    let dup = CaptureSessionEventRouter.route(
        .firstBuffer(sessionID: 2, gestureID: "2", actualTransport: .builtIn, format: sampleSpec, frameCount: 256, at: 2.1),
        sessionGate: &sessionGate,
        cueGate: &cueGate,
        soundEnabled: true
    )
    expect(dup == .ignore, "duplicate firstBuffer for same session ignored")
    // Late .starting arriving after firstBuffer must be ignored and must not flip back to starting.
    let lateStarting = CaptureSessionEventRouter.route(
        .starting(sessionID: 2, gestureID: "2", requestedTransport: .builtIn, at: 2.15),
        sessionGate: &sessionGate,
        cueGate: &cueGate,
        soundEnabled: true
    )
    expect(lateStarting == .ignore, "late .starting after firstBuffer ignored")
    expect(!sessionGate.isStarting, "late .starting does not revert session to starting")
    expect(
        CaptureSessionEventRouter.route(.recovering(sessionID: 2, attempt: 1, reason: .configurationChange, at: 2.2),
                                        sessionGate: &sessionGate, cueGate: &cueGate, soundEnabled: true) == .markRecovering,
        "active session recovering marks recovering"
    )
    expect(sessionGate.isRecovering, "sessionGate reflects recovering")
    expect(
        CaptureSessionEventRouter.route(.recovered(sessionID: 2, actualTransport: .builtIn, format: sampleSpec, at: 2.3),
                                        sessionGate: &sessionGate, cueGate: &cueGate, soundEnabled: true) == .markRecovered,
        "active session recovered clears recovering"
    )
    expect(!sessionGate.isRecovering, "sessionGate clears recovering")
    expect(cueGate.armedSessionID == nil, "cue stays disarmed across recovery")

    // Direct cue-gate test: sound disabled still consumes arm so toggling sound on mid-session never fires late.
    var disabledCue = SessionCueGate()
    disabledCue.arm(sessionID: 9, gestureID: "9")
    expect(disabledCue.consumeFirstBuffer(sessionID: 9, gestureID: "9", soundEnabled: false) == false, "disabled sound suppresses cue")
    expect(disabledCue.consumeFirstBuffer(sessionID: 9, gestureID: "9", soundEnabled: true) == false, "enabling sound later cannot replay cue")

    // Cancel before firstBuffer disarms cue so late firstBuffer is rejected.
    var cancelGate = CaptureSessionGate()
    var cancelCue = SessionCueGate()
    cancelGate.activate(appSessionID: "app-3", recorderSessionID: 3, gestureID: 3, triggerMode: "hold")
    cancelCue.arm(sessionID: 3, gestureID: "3")
    cancelCue.cancel(sessionID: 3)
    cancelGate.clear(recorderSessionID: 3)
    expect(
        CaptureSessionEventRouter.route(
            .firstBuffer(sessionID: 3, gestureID: "3", actualTransport: .builtIn, format: sampleSpec, frameCount: 256, at: 3.0),
            sessionGate: &cancelGate,
            cueGate: &cancelCue,
            soundEnabled: true
        ) == .ignore,
        "late firstBuffer after cancel produces no cue or ready state"
    )
    // Queued terminal .interrupted event stays deliverable when stopSession returns nil (already finalized).
    var interruptGate = CaptureSessionGate()
    var interruptCue = SessionCueGate()
    interruptGate.activate(appSessionID: "app-4", recorderSessionID: 4, gestureID: 4, triggerMode: "hands-free")
    interruptCue.arm(sessionID: 4, gestureID: "4")
    let queuedInterrupt = CaptureSessionEventRouter.route(
        .interrupted(sessionID: 4, failure: sampleFailure, partialFrameCount: 3, partialSamples: [0.25, 0.5, 0.75], diagnostics: makeDiagnostics(sessionID: 4, gestureID: "4")),
        sessionGate: &interruptGate,
        cueGate: &interruptCue,
        soundEnabled: true
    )
    expect(
        queuedInterrupt == .interrupted(failure: sampleFailure, partialSamples: [0.25, 0.5, 0.75], notifyGestureID: 4, diagnostics: makeDiagnostics(sessionID: 4, gestureID: "4")),
        "queued interrupted event delivers partialSamples and notifies gesture 4"
    )
    expect(interruptGate.activeRecorderSessionID == nil && interruptCue.armedSessionID == nil,
           "interrupted event clears gate and cue arm cleanly")
}

// MARK: - 2. A1 HotkeyGestureCoordinator + A2 AudioCaptureSessionController end-to-end (no duplicate Escape)

private final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var ms: Int = 1000
    func now() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return ms
    }
    func set(_ value: Int) {
        lock.lock()
        ms = value
        lock.unlock()
    }
}

do {
    let clock = ManualClock()
    let coordinator = HotkeyGestureCoordinator(config: .default, clockMs: { clock.now() })
    var sessionGate = CaptureSessionGate()
    var cueGate = SessionCueGate()
    var startCount = 0
    var cancelCount = 0
    var cueCount = 0
    var nextRecorderID: UInt64 = 0

    func handleTransition(_ transition: DictationGestureTransition?) {
        guard let transition, transition.effect != .none else { return }
        switch transition.effect {
        case .startShortcutCapture, .latchHandsFree:
            startCount += 1
            nextRecorderID += 1
            let mode = transition.effect == .latchHandsFree ? "hands-free" : "hold"
            sessionGate.activate(
                appSessionID: "app-\(nextRecorderID)",
                recorderSessionID: nextRecorderID,
                gestureID: transition.gestureId,
                triggerMode: mode
            )
            cueGate.arm(sessionID: nextRecorderID, gestureID: transition.gestureId.map(String.init))
        case .cancelCapture:
            if sessionGate.matches(gestureID: transition.gestureId) {
                cancelCount += 1
                cueGate.cancel()
                sessionGate.clear()
            }
        case .finishCapture:
            if sessionGate.matches(gestureID: transition.gestureId) {
                cueGate.cancel()
                sessionGate.clear()
            }
        case .clearPending, .discardFirstTap, .none:
            break
        }
    }

    func handleEscapeCallback() {
        if CaptureSessionGate.shouldCancelOnEscape(
            activeStage: sessionGate.activeRecorderSessionID != nil ? .recording : nil,
            activeTriggerMode: sessionGate.activeTriggerMode,
            activeGestureID: sessionGate.activeGestureID,
            recorderRecording: sessionGate.activeRecorderSessionID != nil,
            pipelineBusy: false
        ) {
            cancelCount += 1
            cueGate.cancel()
            sessionGate.clear()
        }
    }

    // Isolated short tap + expiry -> 0 starts, 0 cues.
    handleTransition(coordinator.handleFlagsChanged(isOption: true, hasOtherMods: false, atMs: 1000, canAcceptNewGesture: { true }).gestureTransition)
    handleTransition(coordinator.handleFlagsChanged(isOption: false, hasOtherMods: false, atMs: 1100, canAcceptNewGesture: { true }).gestureTransition)
    handleTransition(coordinator.handleTick(atMs: 1421, canAcceptNewGesture: { true }).gestureTransition)
    expect(startCount == 0 && cueCount == 0, "short Option tap opens no session and plays no cue")

    // Option combination -> 0 starts, 0 cues.
    handleTransition(coordinator.handleFlagsChanged(isOption: true, hasOtherMods: false, atMs: 2000, canAcceptNewGesture: { true }).gestureTransition)
    handleTransition(coordinator.handleKeyDown(atMs: 2030, canAcceptNewGesture: { true }).gestureTransition)
    handleTransition(coordinator.handleFlagsChanged(isOption: false, hasOtherMods: false, atMs: 2080, canAcceptNewGesture: { true }).gestureTransition)
    expect(startCount == 0 && cueCount == 0, "Option chord opens no session and plays no cue")

    // Hold -> 1 start -> Escape triggers transition cancel ONCE, follow-up onEscapeCancel is NO-OP.
    handleTransition(coordinator.handleFlagsChanged(isOption: true, hasOtherMods: false, atMs: 3000, canAcceptNewGesture: { true }).gestureTransition)
    handleTransition(coordinator.handleTick(atMs: 3251, canAcceptNewGesture: { true }).gestureTransition)
    expect(startCount == 1, "hold opens exactly one session")
    let escapeDispatch = coordinator.handleEscape(atMs: 3300)
    handleTransition(escapeDispatch.gestureTransition)
    handleEscapeCallback() // Simulates HotkeyMonitor invoking onEscapeCancel right after onGestureTransition
    expect(cancelCount == 1, "Escape during shortcut hold cancels exactly once (no duplicate)")
    // Physical Option release after Escape must emit no transition and leave no sticky modifier state.
    let releaseAfterEscape = coordinator.handleFlagsChanged(isOption: false, hasOtherMods: false, atMs: 3350, canAcceptNewGesture: { true }).gestureTransition
    expect(releaseAfterEscape == nil || releaseAfterEscape?.effect == DictationGestureEffect.none, "Option release after Escape emits no spurious transition")
    handleTransition(releaseAfterEscape)
    expect(startCount == 1 && cancelCount == 1, "Option release after Escape leaves start/cancel counts unchanged")

    // Also test shouldCancelOnEscape when transition has not cleared activeGestureID yet.
    expect(
        CaptureSessionGate.shouldCancelOnEscape(
            activeStage: .recording,
            activeTriggerMode: "hold",
            activeGestureID: 42,
            recorderRecording: true,
            pipelineBusy: false
        ) == false,
        "onEscapeCancel suppresses duplicate cancel while shortcut gesture owns capture"
    )
    expect(
        CaptureSessionGate.shouldCancelOnEscape(
            activeStage: .recording,
            activeTriggerMode: "toggle",
            activeGestureID: nil,
            recorderRecording: true,
            pipelineBusy: false
        ) == true,
        "onEscapeCancel cancels click-started toggle recording"
    )
    expect(
        CaptureSessionGate.shouldCancelOnEscape(
            activeStage: .transcribing,
            activeTriggerMode: "hold",
            activeGestureID: nil,
            recorderRecording: false,
            pipelineBusy: true
        ) == true,
        "onEscapeCancel cancels busy transcription pipeline"
    )
    expect(
        CaptureSessionGate.shouldCancelOnEscape(
            activeStage: .review,
            activeTriggerMode: "hold",
            activeGestureID: nil,
            recorderRecording: false,
            pipelineBusy: false
        ) == false,
        "onEscapeCancel leaves restored Review draft intact"
    )

    // Double-tap hands-free -> single start -> single cue on firstBuffer -> clean stop tap finishes.
    handleTransition(coordinator.handleFlagsChanged(isOption: true, hasOtherMods: false, atMs: 4000, canAcceptNewGesture: { true }).gestureTransition)
    handleTransition(coordinator.handleFlagsChanged(isOption: false, hasOtherMods: false, atMs: 4080, canAcceptNewGesture: { true }).gestureTransition)
    expect(startCount == 1, "first tap of double-tap opens no session")
    handleTransition(coordinator.handleFlagsChanged(isOption: true, hasOtherMods: false, atMs: 4200, canAcceptNewGesture: { true }).gestureTransition)
    handleTransition(coordinator.handleFlagsChanged(isOption: false, hasOtherMods: false, atMs: 4280, canAcceptNewGesture: { true }).gestureTransition)
    expect(startCount == 2 && sessionGate.isHandsFree, "second tap latches hands-free with exactly one start")
    if let recID = sessionGate.activeRecorderSessionID {
        let gidStr = sessionGate.activeGestureID.map(String.init)
        if case .firstBufferAccepted(let playCue, let notifyID) = CaptureSessionEventRouter.route(
            .firstBuffer(sessionID: recID, gestureID: gidStr, actualTransport: .bluetooth, format: sampleSpec, frameCount: 320, at: 4.5),
            sessionGate: &sessionGate,
            cueGate: &cueGate,
            soundEnabled: true
        ) {
            if playCue { cueCount += 1 }
            if let notifyID { _ = coordinator.notifyCaptureReady(gestureId: notifyID, atMs: 4500) }
        }
        expect(cueCount == 1, "hands-free plays start cue exactly once on firstBuffer")
        handleTransition(coordinator.handleFlagsChanged(isOption: true, hasOtherMods: false, atMs: 5000, canAcceptNewGesture: { false }).gestureTransition)
        handleTransition(coordinator.handleFlagsChanged(isOption: false, hasOtherMods: false, atMs: 5080, canAcceptNewGesture: { false }).gestureTransition)
        expect(sessionGate.activeRecorderSessionID == nil, "stop tap finishes hands-free cleanly")
    } else {
        expect(false, "activeRecorderSessionID present after hands-free latch")
    }
    let idleForceFinish = coordinator.forceFinish(atMs: 5100).gestureTransition
    expect(idleForceFinish?.effect == DictationGestureEffect.none, "forceFinish when idle returns transition with effect .none")
    clock.set(6000)
}

// MARK: - 3. A6 DeliveryReceipt adapter & PromptOfferPolicy

do {
    let directOff = DirectDeliveryResult(
        outcome: .inserted,
        insertionStatus: .confirmed,
        insertionMethod: .axSelectedText,
        clipboardStatus: .notRequested,
        draftMayBePartial: false,
        recoverableDraftAvailable: true,
        manualPasteRequired: false,
        targetAppName: "Notes",
        headline: "Inserted in Notes",
        detail: "Clipboard was left unchanged."
    )
    let receiptOff = DeliveryReceipt(from: directOff)
    expect(receiptOff.outcome == .inserted, "AX direct insertion maps to .inserted")
    expect(receiptOff.insertionSucceeded && !receiptOff.copiedToClipboard, "direct insertion succeeds without clipboard copy")
    expect(receiptOff.insertionMethod == .axSelectedText && receiptOff.clipboardStatus == .notRequested, "preserves A6 enums via raw fields")
    expect(
        PromptOfferPolicy.shouldOffer(
            receipt: receiptOff, text: "hello", targetIsSecure: false, targetIsSelfApp: false, promptEnabledStoredValue: nil
        ) == false,
        "Prompt stays hidden when afterquill.promptButton key is missing even after confirmed direct insert"
    )
    expect(
        PromptOfferPolicy.shouldOffer(
            receipt: receiptOff, text: "hello", targetIsSecure: false, targetIsSelfApp: false, promptEnabledStoredValue: true
        ) == true,
        "Prompt is offered on confirmed direct insert when copyToClipboard is off and promptButton is true"
    )

    let copyFailed = DirectDeliveryResult(
        outcome: .inserted,
        insertionStatus: .confirmed,
        insertionMethod: .axSelectedText,
        clipboardStatus: .failed,
        draftMayBePartial: false,
        recoverableDraftAvailable: true,
        manualPasteRequired: false,
        targetAppName: "Notes",
        headline: "Inserted in Notes — could not copy",
        detail: "The text was inserted, but copying it to your clipboard failed."
    )
    let copyFailedReceipt = DeliveryReceipt(from: copyFailed)
    expect(copyFailedReceipt.insertionSucceeded && copyFailedReceipt.clipboardWriteFailed, "copy failure keeps insertionSucceeded true")

    let preservedNewer = DirectDeliveryResult(
        outcome: .inserted,
        insertionStatus: .confirmed,
        insertionMethod: .axSelectedText,
        clipboardStatus: .overwrittenByUser,
        draftMayBePartial: false,
        recoverableDraftAvailable: true,
        manualPasteRequired: false,
        targetAppName: "Notes",
        headline: "Inserted in Notes",
        detail: "Your clipboard changed during dictation, so Afterquill kept your newer copy."
    )
    let preservedReceipt = DeliveryReceipt(from: preservedNewer)
    expect(preservedReceipt.insertionSucceeded && preservedReceipt.clipboardPreservedExternalCopy, "preserved external copy surfaces without losing insertionSucceeded")

    let cmdV = DirectDeliveryResult(
        outcome: .inserted,
        insertionStatus: .confirmed,
        insertionMethod: .commandV,
        clipboardStatus: .written,
        draftMayBePartial: false,
        recoverableDraftAvailable: true,
        manualPasteRequired: false,
        targetAppName: "TextEdit",
        headline: "Inserted in TextEdit",
        detail: "Transcript was also copied to your clipboard."
    )
    let cmdVReceipt = DeliveryReceipt(from: cmdV)
    expect(cmdVReceipt.outcome == .pasted && cmdVReceipt.copiedToClipboard, "commandV maps to .pasted with copiedToClipboard true")
    expect(
        PromptOfferPolicy.shouldOffer(
            receipt: cmdVReceipt, text: "hi", targetIsSecure: true, targetIsSelfApp: false, promptEnabledStoredValue: true
        ) == false,
        "Prompt never offered for secure target"
    )
    expect(
        PromptOfferPolicy.shouldOffer(
            receipt: cmdVReceipt, text: "hi", targetIsSecure: false, targetIsSelfApp: true, promptEnabledStoredValue: true
        ) == false,
        "Prompt never offered for self app"
    )
    expect(
        PromptOfferPolicy.shouldOffer(
            receipt: DeliveryReceipt(outcome: .manualOnly, pasted: false, copiedToClipboard: false, manualPasteRequired: true, targetAppName: "Notes", headline: "Not inserted", detail: "Draft saved"),
            text: "hi", targetIsSecure: false, targetIsSelfApp: false, promptEnabledStoredValue: true
        ) == false,
        "Prompt never offered for manualOnly failure"
    )
}

// MARK: - 4. Review copy promises, final approved draft Copy, and renderFailureNote

do {
    // A paste that was sent as intended is not a problem to report, unlike an uncertain direct write.
    let sentPaste = DeliveryReceipt(
        outcome: .unconfirmed, pasted: false, copiedToClipboard: false, manualPasteRequired: false,
        targetAppName: "T3 Code", headline: "", detail: "",
        insertionStatusRaw: "unconfirmed", insertionMethodRaw: "commandV", clipboardStatusRaw: "temporary"
    )
    var uncertainWrite = sentPaste
    uncertainWrite.insertionMethodRaw = "axSelectedText"
    expect(sentPaste.pasteWasSent && !uncertainWrite.pasteWasSent, "only a sent Command-V counts as a sent paste")
    expect(sentPaste.clipboardStatus == .temporary && !sentPaste.clipboardWriteFailed && !sentPaste.clipboardPreservedExternalCopy, "temporary clipboard use is not reported as a problem")

    // Accessibility readiness copy must not promise automatic copying when copyToClipboard is off.
    let deniedCopyOff = AccessibilityReadinessCopy.make(accessibilityGranted: false, copyToClipboard: false)
    expect(deniedCopyOff.status == "Manual copy", "Accessibility denied + copy off says Manual copy")
    expect(deniedCopyOff.readySummary == "Ready · Manual copy", "setup summary says Ready · Manual copy when copy off")
    expect(deniedCopyOff.detail.lowercased().contains("unchanged"), "detail states clipboard stays unchanged when copy off")
    expect(!deniedCopyOff.detail.lowercased().contains("text is copied"), "detail does not promise automatic copy when copy off")
    expect(!deniedCopyOff.detail.lowercased().contains("copies the transcript"), "detail does not promise copying transcript when copy off")

    let deniedCopyOn = AccessibilityReadinessCopy.make(accessibilityGranted: false, copyToClipboard: true)
    expect(deniedCopyOn.status == "Copy only", "Accessibility denied + copy on says Copy only")
    expect(deniedCopyOn.readySummary == "Ready · Copy only", "setup summary says Ready · Copy only when copy on")
    expect(deniedCopyOn.detail.contains("unless your clipboard changed"), "copy-on detail acknowledges newer-copy guard")

    let grantedCopyOff = AccessibilityReadinessCopy.make(accessibilityGranted: true, copyToClipboard: false)
    expect(grantedCopyOff.status == "On", "Accessibility granted says On")
    expect(grantedCopyOff.detail.contains("briefly, then restores it"), "granted + copy off notes the temporary clipboard use")

    let grantedCopyOn = AccessibilityReadinessCopy.make(accessibilityGranted: true, copyToClipboard: true)
    expect(grantedCopyOn.status == "On", "Accessibility granted + copy on says On")
    expect(grantedCopyOn.detail.lowercased().contains("leaves a copy"), "granted + copy on notes clipboard copy")

    // DraftCopyText prefers finalText (edited/approved Review) over renderResult.renderedText and rawTranscript.
    let samplePrefs = ResolvedPreferences(
        schemaVersion: 1,
        spokenLanguage: .en,
        hiScript: .native,
        knScript: .native,
        resolvedFromApp: nil,
        spokenLanguageOverridden: false,
        hiScriptOverridden: false,
        knScriptOverridden: false,
        outputMode: .plain,
        outputModeOverridden: false
    )
    let sampleRender = RenderResult(
        status: "rendered",
        original: "raw draft",
        rendered: "rendered draft",
        warnings: [],
        errors: [],
        automaticInsertAllowed: true,
        fallbackAvailable: false
    )
    let editedFailedReview = ActiveSession(
        id: "s1",
        stage: .error,
        triggerMode: "hold",
        sourceAppId: "com.apple.Notes",
        sourceAppName: "Notes",
        preferences: samplePrefs,
        rawTranscript: "raw draft",
        detectedLanguage: "en",
        elapsedMs: 120,
        renderResult: sampleRender,
        rewriteReview: nil,
        acceptedHunkIds: [],
        rewriteRunning: false,
        rewriteError: nil,
        receipt: DeliveryReceipt(outcome: .manualOnly, pasted: false, copiedToClipboard: false, manualPasteRequired: true, targetAppName: "Notes", headline: "Not inserted", detail: "Draft available"),
        finalText: "approved rewrite draft",
        errorMessage: "Not inserted"
    )
    expect(DraftCopyText.bestCopyableText(for: editedFailedReview) == "approved rewrite draft", "failed Review Copy uses finalText instead of stale renderedText")

    var empty = editedFailedReview
    empty.preferences.removeHesitations = true
    empty.preferences.hesitationWords = ["ah"]
    empty.rawTranscript = "Um, ah."
    empty.renderResult?.rendered = " "
    empty.rewriteError = "old error"
    empty.rewriteRunning = true
    empty.stage = .transcribing
    var partial = empty
    partial.renderResult?.warnings = [RenderWarning(code: "incompleteTranscript", message: "Missing words")]
    expect(!partial.finishIfOnlyHesitations(), "incomplete speech still opens Review")
    var rerender = empty
    expect(empty.finishIfOnlyHesitations(), "empty speech stops before automatic delivery or rewrite")
    expect(empty.stage == .idle && empty.rawTranscript == "Um, ah.", "original remains available in quiet session")
    expect(DraftCopyText.bestCopyableText(for: empty) == nil, "empty speech never falls back to a copyable draft")
    rerender.stage = .review
    rerender.preferences.hiScript = .romanized
    let snapshot = try JSONDecoder().decode(ResolvedPreferences.self, from: JSONEncoder().encode(rerender.preferences))
    expect(snapshot.removeHesitations && snapshot.hesitationWords == ["ah"], "script rerender retains the speech snapshot")
    expect(rerender.finishIfOnlyHesitations(), "empty rerender also stops quietly")
    expect(rerender.receipt == nil && rerender.finalText == nil && rerender.errorMessage == nil &&
           !rerender.rewriteRunning && rerender.rewriteError == nil, "empty rerender clears stale delivery and rewrite state")
    empty.triggerMode = "typed"
    expect(!empty.finishIfOnlyHesitations(), "typed preview bypasses cleanup")
    empty.triggerMode = "hold"
    empty.preferences.outputMode = .translateToEnglish
    expect(!empty.finishIfOnlyHesitations(), "translation bypasses cleanup")
    empty.preferences.outputMode = .plain
    empty.renderResult?.rendered = "Hello."
    expect(!empty.finishIfOnlyHesitations(), "nonempty renders continue to delivery")

    var errorNoReceipt = editedFailedReview
    errorNoReceipt.receipt = nil
    errorNoReceipt.finalText = nil
    expect(DraftCopyText.bestCopyableText(for: errorNoReceipt) == "rendered draft", "error-stage draft without finalText falls back to renderedText")

    var errorRawOnly = errorNoReceipt
    errorRawOnly.renderResult = nil
    expect(DraftCopyText.bestCopyableText(for: errorRawOnly) == "raw draft", "error-stage draft without renderResult falls back to rawTranscript")

    var emptySession = errorRawOnly
    emptySession.rawTranscript = ""
    expect(DraftCopyText.bestCopyableText(for: emptySession) == nil, "empty session exposes no copyable text")

    // DeliveryMessagePolicy never promises a copy on failed, skipped, or off clipboard writes,
    // including when legacy DeliveryPolicy passes "Transcript copied".
    let legacyReason = "Rendering failed. Transcript copied; review in Afterquill if needed."
    let receiptNotRequested = DeliveryReceipt(
        outcome: .manualOnly, pasted: false, copiedToClipboard: false, manualPasteRequired: true,
        targetAppName: "Notes", headline: "Not inserted", detail: "", clipboardStatusRaw: "notRequested"
    )
    let noteOff = DeliveryMessagePolicy.renderFailureNote(errorMessage: legacyReason, receipt: receiptNotRequested)
    expect(noteOff.lowercased().contains("unchanged"), "copy-off renderFailureNote states clipboard unchanged", noteOff)
    expect(!noteOff.lowercased().contains("transcript copied"), "copy-off renderFailureNote strips legacy copy promise", noteOff)

    let receiptFailed = DeliveryReceipt(
        outcome: .manualOnly, pasted: false, copiedToClipboard: false, manualPasteRequired: true,
        targetAppName: "Notes", headline: "Not inserted", detail: "", clipboardStatusRaw: "failed"
    )
    let noteFailed = DeliveryMessagePolicy.renderFailureNote(errorMessage: nil, receipt: receiptFailed)
    expect(noteFailed.lowercased().contains("failed"), "failed copy renderFailureNote reports copy failure", noteFailed)
    expect(!noteFailed.lowercased().contains("will be copied"), "failed copy renderFailureNote never promises a copy", noteFailed)

    let receiptSkipped = DeliveryReceipt(
        outcome: .manualOnly, pasted: false, copiedToClipboard: false, manualPasteRequired: true,
        targetAppName: "Notes", headline: "Not inserted", detail: "", clipboardStatusRaw: "overwrittenByUser"
    )
    let noteSkipped = DeliveryMessagePolicy.renderFailureNote(errorMessage: legacyReason, receipt: receiptSkipped)
    expect(noteSkipped.lowercased().contains("newer copy"), "skipped copy renderFailureNote explains newer copy kept", noteSkipped)
    expect(!noteSkipped.lowercased().contains("transcript copied"), "skipped copy renderFailureNote strips legacy copy promise", noteSkipped)

    let receiptWritten = DeliveryReceipt(
        outcome: .copied, pasted: false, copiedToClipboard: true, manualPasteRequired: true,
        targetAppName: "Notes", headline: "Copied", detail: "", clipboardStatusRaw: "written"
    )
    let noteWritten = DeliveryMessagePolicy.renderFailureNote(errorMessage: nil, receipt: receiptWritten)
    expect(noteWritten.lowercased().contains("was copied"), "written copy renderFailureNote reports confirmed copy", noteWritten)

    let specificErr = "Language pack missing."
    expect(DeliveryMessagePolicy.renderFailureNote(errorMessage: specificErr, receipt: receiptFailed) == specificErr,
           "specific non-copy-promising error reason is preserved verbatim")
}

// MARK: - 5. Overlay indicator phases and privacy-safe latency correlation

do {
    expect(OverlayIndicatorPhase.resolve(indicatorVisible: false, isCaptureStarting: true, isCaptureRecovering: false) == .hidden,
           "hidden overlay stays hidden (no idle/completion UI)")
    expect(OverlayIndicatorPhase.resolve(indicatorVisible: true, isCaptureStarting: true, isCaptureRecovering: false) == .starting,
           "visible startup shows Starting microphone… instead of live waveform")
    expect(OverlayIndicatorPhase.resolve(indicatorVisible: true, isCaptureStarting: false, isCaptureRecovering: true) == .reconnecting,
           "visible recovery shows Reconnecting… instead of live waveform")
    expect(OverlayIndicatorPhase.resolve(indicatorVisible: true, isCaptureStarting: false, isCaptureRecovering: false) == .listening,
           "visible ready capture shows live dot and waveform")

    // Correlator and redaction checks: keeps monotonic timings/labels, rejects raw paths/UIDs/text.
    var traceBuffer: [GestureTraceEvent] = []
    let startTrace = GestureTraceEvent(
        monitorGeneration: 1,
        gestureId: 7,
        eventName: "tick",
        transitionKind: .start,
        effect: .startShortcutCapture,
        mode: .hold,
        reason: .holdThresholdReached,
        eventAtMs: 1251,
        recognizedAtMs: 1252,
        pressStartedAtMs: 1000,
        nextDeadlineMs: nil,
        threadName: "dev.nullkind.hewn.hotkey"
    )
    SessionDiagnosticsCorrelator.append(startTrace, into: &traceBuffer)
    var diag = makeDiagnostics(sessionID: 9, gestureID: "7")
    diag.requestedTransport = .bluetooth
    diag.actualTransport = .bluetooth
    diag.engineCreatedAt = 1.05
    diag.startReturnedAt = 1.18
    diag.firstBufferAt = 1.42
    diag.stoppedAt = 3.42
    diag.frameCount = 32_000
    diag.retryCount = 1
    diag.lastRouteIssue = "formatMismatch"
    diag.maxBufferGap = 0.125
    diag.appendFormatChange(at: 1.2, generation: 9, spec: sampleSpec)
    diag.errorDomain = "/Users/secret/raw path or UID"
    diag.errorCode = 35
    var summary = SessionDiagnosticsCorrelator.summarize(
        gestureID: 7,
        gestureEvents: traceBuffer,
        diagnostics: diag,
        outcome: "finished"
    )
    summary.maxLevelQueueDelay = 0.012
    var latencyTrace = LatencyTrace(trigger: "hold", releaseAt: 3.42)
    latencyTrace.applyCapture(summary)
    latencyTrace.applyDeliveryOutcome(method: "axSelectedText", clipboardStatus: "notRequested")
    let record = latencyTrace.record(outcome: "inserted", createdAtUnix: 1_766_566_800)
    expect(record.gestureId == 7 && record.captureSessionId == 9 && record.captureGeneration == 9,
           "latency record correlates gestureId, captureSessionId, and generation")
    expect(record.gestureDownToAcceptedMs == 252, "latency record computes down-to-accepted ms")
    expect(record.startToEngineCreatedMs == 50 && record.startToEngineReturnMs == 180 && record.startToFirstBufferMs == 420,
           "latency record computes audio startup stage timings")
    expect(record.maxBufferGapMs == 125 && record.maxLevelQueueDelayMs == 12 && record.captureLastRouteIssue == "formatMismatch",
           "separate input delivery gaps from main actor queue delay")
    expect(record.captureDurationMs == 2420 && record.captureFrameCount == 32_000 && record.captureRetryCount == 1 && record.captureFormatChangeCount == 1,
           "latency record records capture duration, frames, retries, and format changes")
    expect(record.requestedTransport == "bluetooth" && record.actualTransport == "bluetooth",
           "latency record preserves fixed transport labels")
    expect(record.captureErrorDomain == nil, "raw path/space/UID error domain is redacted")
    expect(record.captureErrorCode == 35 && record.deliveryMethod == "axSelectedText" && record.clipboardStatus == "notRequested",
           "latency record preserves numeric error code and fixed delivery/clipboard labels")

    let encoded = String(data: try JSONEncoder().encode(record), encoding: .utf8) ?? ""
    expect(!encoded.contains("/Users/secret") && !encoded.contains("UID"), "encoded latency JSON contains no raw identifiers or paths", encoded)
    expect(CaptureLatencySummary.sanitizeTransport("AppleUSBAudioEngine:1234") == nil, "raw device UID rejected as transport")
    expect(CaptureLatencySummary.sanitizeDomain("HewnAudio") == "HewnAudio", "safe error domain preserved")
} catch {
    expect(false, "overlay/latency tests did not throw", "\(error)")
}

print("AppIntegrationWiringTests: \(passed) passed, \(failed) failed")
if failed > 0 { exit(1) }
