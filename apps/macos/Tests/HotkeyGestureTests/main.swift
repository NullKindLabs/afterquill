import Foundation

struct TestRunner {
    var passed = 0
    var failures = 0

    mutating func expect(_ condition: @autoclosure () -> Bool, _ name: String, _ detail: String = "") {
        if condition() {
            passed += 1
        } else {
            failures += 1
            print("FAIL: \(name)\(detail.isEmpty ? "" : " — \(detail)")")
        }
    }
}

final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var ms: Int = 0

    func set(_ value: Int) {
        lock.lock()
        ms = value
        lock.unlock()
    }

    func advance(by delta: Int) {
        lock.lock()
        ms += delta
        lock.unlock()
    }

    func now() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return ms
    }
}

var t = TestRunner()
let cfg = DictationGestureConfig(tapMaxHoldMs: 250, doubleTapGapMs: 320)

// 1. Single short Option tap (below, at, and after double-tap deadline): zero starts.
do {
    var g = DictationGesture(config: cfg)
    let r1 = g.process(.optionDown(atMs: 1000))
    t.expect(r1.effect == .none && r1.kind == .none && r1.gestureId == nil && r1.nextDeadlineMs == 1251,
             "single tap down is tentative with deadline 1251", "\(r1)")
    let r2 = g.process(.optionUp(atMs: 1250)) // exact 250ms inclusive tap threshold
    t.expect(r2.effect == .none && r2.reason == .firstTapPending && r2.nextDeadlineMs == 1571,
             "250ms release enters pending double-tap with deadline 1571", "\(r2)")
    let r3 = g.process(.tick(atMs: 1569))     // 319ms: just below double-tap deadline
    t.expect(r3.effect == .none && g.isPendingDoubleTap, "319ms gap keeps pending window")
    let r4 = g.process(.tick(atMs: 1570))     // 320ms: exact double-tap deadline
    t.expect(r4.effect == .none && g.isPendingDoubleTap, "320ms gap keeps pending window (inclusive)")
    let r5 = g.process(.tick(atMs: 1571))     // 321ms: just above double-tap deadline
    t.expect(r5.effect == .clearPending && r5.kind == .clearPending && r5.reason == .doubleTapExpired && r5.nextDeadlineMs == nil,
             "321ms gap clears pending window", "\(r5)")
    t.expect(![r1, r2, r3, r4, r5].contains { $0.kind == .start }, "single tap emits zero starts")
    t.expect(![r1, r2, r3, r4, r5].contains { $0.effect == .discardFirstTap }, "single tap never discards an engine open")
    t.expect(g.phase == .idle, "single tap expires to idle")
}

// 2. Option combined with another key/modifier/mouse before hold threshold: zero starts.
do {
    var g = DictationGesture(config: cfg)
    let down = g.process(.optionDown(atMs: 500))
    let combo = g.process(.optionCombination(atMs: 750)) // right at 250ms before hold starts
    let up = g.process(.optionUp(atMs: 900))
    t.expect(down.effect == .none, "combo down is tentative")
    t.expect(combo.effect == .clearPending && combo.kind == .clearPending && combo.gestureId == nil && combo.nextDeadlineMs == nil,
             "combo before hold clears tentative without cancelCapture", "\(combo)")
    t.expect(up.effect == .none && g.phase == .idle, "combo release ignored")

    // Chord after stray first tap within 320ms also emits zero starts and clears pending.
    _ = g.process(.optionDown(atMs: 1000))
    _ = g.process(.optionUp(atMs: 1080))
    _ = g.process(.optionDown(atMs: 1200))
    let secondCombo = g.process(.optionCombination(atMs: 1220))
    let secondUp = g.process(.optionUp(atMs: 1260))
    let afterComboDown = g.process(.optionDown(atMs: 1300))
    let afterComboUp = g.process(.optionUp(atMs: 1360))
    t.expect(secondCombo.effect == .clearPending && secondUp.effect == .none, "second-tap chord clears without start")
    t.expect(afterComboDown.effect == .none && afterComboUp.effect == .none && g.isPendingDoubleTap,
             "tap after second-tap chord is a fresh first tap, not a latch")
}

// 3. Hold threshold boundaries (249 / 250 / 251), release while starting vs release after valid frames.
do {
    var g = DictationGesture(config: cfg)
    _ = g.process(.optionDown(atMs: 2000))
    t.expect(g.process(.tick(atMs: 2249)).effect == .none, "249ms stays tentative")
    t.expect(g.process(.tick(atMs: 2250)).effect == .none, "250ms stays tentative")
    let start = g.process(.tick(atMs: 2251))
    t.expect(start.effect == .startShortcutCapture && start.kind == .start && start.mode == .hold,
             "251ms emits single hold start", "\(start)")
    t.expect(start.pressStartedAtMs == 2000 && start.eventAtMs == 2251 && start.nextDeadlineMs == nil,
             "hold start preserves Option-down and recognition timestamps", "\(start)")
    let id = start.gestureId ?? 0
    t.expect(id > 0, "hold start allocates positive gesture ID")
    t.expect(g.process(.tick(atMs: 2500)).effect == .none, "subsequent tick never emits duplicate start")
    t.expect(g.process(.optionDown(atMs: 2600)).effect == .none, "duplicate optionDown ignored")

    // Release while starting cancels once.
    let cancel = g.process(.optionUp(atMs: 2700))
    t.expect(cancel.effect == .cancelCapture && cancel.kind == .cancel && cancel.gestureId == id && cancel.reason == .releasedWhileStarting,
             "release while starting cancels once", "\(cancel)")
    t.expect(g.process(.optionUp(atMs: 2750)).effect == .none, "duplicate release emits nothing")
    t.expect(g.process(.captureReady(gestureId: id, atMs: 2800)).reason == .ignoredStaleCallback,
             "late captureReady after cancel is ignored")

    // Hold with valid frames finishes once.
    _ = g.process(.optionDown(atMs: 3000))
    let start2 = g.process(.tick(atMs: 3251))
    let id2 = start2.gestureId ?? 0
    t.expect(id2 != id && id2 > id, "next hold gets strictly newer gesture ID")
    let ready = g.process(.captureReady(gestureId: id2, atMs: 3400))
    t.expect(ready.reason == .captureReady && ready.gestureId == id2 && g.isCaptureReady, "captureReady marks hold ready")
    t.expect(g.process(.captureReady(gestureId: id2, atMs: 3450)).reason == .ignoredStaleCallback,
             "duplicate captureReady ignored")
    let finish = g.process(.optionUp(atMs: 3900))
    t.expect(finish.effect == .finishCapture && finish.kind == .finish && finish.mode == .hold && finish.gestureId == id2 && finish.reason == .holdReleased,
             "release after valid frames finishes once", "\(finish)")
    t.expect(g.process(.optionUp(atMs: 3950)).effect == .none, "duplicate release after finish ignored")

    // Release past hold threshold before any tick arrived never opens mic.
    _ = g.process(.optionDown(atMs: 4000))
    let missed = g.process(.optionUp(atMs: 4251))
    t.expect(missed.effect == .none && missed.reason == .releasedBeforeHoldStart && g.phase == .idle,
             "missed-tick release returns idle without starting capture", "\(missed)")
}

// 4. Double-tap gap boundaries (319 / 320 / 321), second-tap hold boundaries (250 / 251), stop-while-starting, Escape.
do {
    // 319ms gap qualifies.
    var g319 = DictationGesture(config: cfg)
    _ = g319.process(.optionDown(atMs: 0))
    _ = g319.process(.optionUp(atMs: 100))
    _ = g319.process(.optionDown(atMs: 419))
    let s319 = g319.process(.optionUp(atMs: 519))
    t.expect(s319.effect == .latchHandsFree && s319.kind == .start && s319.mode == .handsFree, "319ms gap latches")

    // 320ms gap qualifies (inclusive), 250ms second hold qualifies (inclusive).
    var g320 = DictationGesture(config: cfg)
    let e1 = g320.process(.optionDown(atMs: 0))
    let e2 = g320.process(.optionUp(atMs: 250))
    let e3 = g320.process(.optionDown(atMs: 570))
    let e4 = g320.process(.optionUp(atMs: 820))
    t.expect(e1.kind == .none && e2.kind == .none && e3.kind == .none && e4.kind == .start && e4.effect == .latchHandsFree,
             "320ms gap + 250ms taps emit exactly one locked start", "\([e1.effect, e2.effect, e3.effect, e4.effect])")

    // 321ms gap does not latch; treats second press as first.
    var g321 = DictationGesture(config: cfg)
    _ = g321.process(.optionDown(atMs: 0))
    _ = g321.process(.optionUp(atMs: 100))
    _ = g321.process(.optionDown(atMs: 421))
    let s321 = g321.process(.optionUp(atMs: 500))
    t.expect(s321.effect == .none && g321.isPendingDoubleTap, "321ms gap starts new first tap")

    // Second tap held 251ms becomes a hold start, not hands-free.
    var gSecondHold = DictationGesture(config: cfg)
    _ = gSecondHold.process(.optionDown(atMs: 0))
    _ = gSecondHold.process(.optionUp(atMs: 100))
    _ = gSecondHold.process(.optionDown(atMs: 300))
    t.expect(gSecondHold.process(.tick(atMs: 550)).effect == .none, "second tap 250ms stays tentative")
    let secondStart = gSecondHold.process(.tick(atMs: 551))
    t.expect(secondStart.effect == .startShortcutCapture && secondStart.mode == .hold, "second tap 251ms starts hold")

    // Stop tap while hands-free is still starting cancels instead of finishing zero frames.
    var gStopStarting = DictationGesture(config: cfg)
    _ = gStopStarting.process(.optionDown(atMs: 0))
    _ = gStopStarting.process(.optionUp(atMs: 80))
    _ = gStopStarting.process(.optionDown(atMs: 200))
    let hfId = gStopStarting.process(.optionUp(atMs: 280)).gestureId ?? 0
    _ = gStopStarting.process(.optionDown(atMs: 400))
    let stopped = gStopStarting.process(.optionUp(atMs: 450))
    t.expect(stopped.effect == .cancelCapture && stopped.gestureId == hfId && stopped.reason == .stoppedWhileStarting,
             "stop tap while starting cancels", "\(stopped)")
    t.expect(gStopStarting.process(.captureReady(gestureId: hfId, atMs: 900)).reason == .ignoredStaleCallback,
             "late ready after hands-free stop-while-starting ignored")

    // Escape cancels ready hands-free and unready hands-free.
    var gEsc = DictationGesture(config: cfg)
    _ = gEsc.process(.optionDown(atMs: 0))
    _ = gEsc.process(.optionUp(atMs: 80))
    _ = gEsc.process(.optionDown(atMs: 200))
    let escId = gEsc.process(.optionUp(atMs: 280)).gestureId ?? 0
    _ = gEsc.process(.captureReady(gestureId: escId, atMs: 350))
    let esc = gEsc.process(.escape(atMs: 500))
    t.expect(esc.effect == .cancelCapture && esc.gestureId == escId && esc.reason == .escape && gEsc.phase == .idle,
             "Escape cancels active hands-free")
}

// 5. Stale captureReady / captureFailed from an old session cannot affect a new session.
do {
    var g = DictationGesture(config: cfg)
    _ = g.process(.optionDown(atMs: 0))
    let id1 = g.process(.tick(atMs: 251)).gestureId ?? 0
    let failed1 = g.process(.captureFailed(gestureId: id1, atMs: 5251))
    t.expect(failed1.effect == .cancelCapture && failed1.gestureId == id1 && failed1.reason == .captureFailed,
             "startup deadline failure cancels gesture 1")
    t.expect(g.phase == .idle, "gesture 1 failure returns idle")

    // Start gesture 2.
    _ = g.process(.optionDown(atMs: 6000))
    let id2 = g.process(.tick(atMs: 6251)).gestureId ?? 0
    t.expect(id2 != id1, "gesture 2 has distinct ID")

    // Stale callbacks for gesture 1 must be ignored.
    let staleReady = g.process(.captureReady(gestureId: id1, atMs: 6300))
    let staleFail = g.process(.captureFailed(gestureId: id1, atMs: 6310))
    t.expect(staleReady.reason == .ignoredStaleCallback && !g.isCaptureReady, "stale ready cannot mark gesture 2 ready")
    t.expect(staleFail.reason == .ignoredStaleCallback && g.activeGestureId == id2, "stale fail cannot cancel gesture 2")

    // Stop and recovery race: stop wins, finalized at most once.
    _ = g.process(.captureReady(gestureId: id2, atMs: 6400))
    let stop = g.process(.optionUp(atMs: 6800))
    let lateFail = g.process(.captureFailed(gestureId: id2, atMs: 6805))
    let lateForce = g.process(.forceFinish(atMs: 6810))
    t.expect(stop.effect == .finishCapture && stop.gestureId == id2, "stop wins and finishes once")
    t.expect(lateFail.effect == .none && lateFail.reason == .ignoredStaleCallback, "late failure after stop ignored")
    t.expect(lateForce.effect == .none && g.phase == .idle, "late forceFinish after stop ignored")

    // Unready forceFinish cancels (zero frames -> no transcription).
    _ = g.process(.optionDown(atMs: 7000))
    let id3 = g.process(.tick(atMs: 7251)).gestureId ?? 0
    let unreadyForce = g.process(.forceFinish(atMs: 127_000))
    t.expect(unreadyForce.effect == .cancelCapture && unreadyForce.gestureId == id3 && unreadyForce.reason == .stoppedWhileStarting,
             "forceFinish with zero frames cancels")
}

// 6. HotkeyGestureCoordinator end-to-end with controllable clock and modifier state.
do {
    let clock = FakeClock()
    let coord = HotkeyGestureCoordinator(
        config: cfg,
        clockMs: { clock.now() },
        threadNameProvider: { "test-hotkey" }
    )
    coord.setMonitorGeneration(7)

    // Cmd -> Option -> release Cmd -> release Option: zero gesture events, zero starts.
    clock.set(100)
    let c1 = coord.handleFlagsChanged(isOption: false, hasOtherMods: true)
    clock.set(120)
    let c2 = coord.handleFlagsChanged(isOption: true, hasOtherMods: true)
    clock.set(140)
    let c3 = coord.handleFlagsChanged(isOption: true, hasOtherMods: false)
    clock.set(500)
    let c4 = coord.handleFlagsChanged(isOption: false, hasOtherMods: false)
    t.expect(c1.rawTransition == .otherInput && c2.rawTransition == .none && c3.rawTransition == .none && c4.rawTransition == .none,
             "chord-first Option never emits optionDown or optionUp")
    t.expect(coord.currentPhase == .idle && coord.nextDeadlineMs == nil, "chord-first leaves coordinator idle")

    // Clean single short tap -> zero starts, trace captures thread & generation.
    clock.set(1000)
    let t1 = coord.handleFlagsChanged(isOption: true, hasOtherMods: false)
    clock.set(1100)
    let t2 = coord.handleFlagsChanged(isOption: false, hasOtherMods: false)
    clock.set(1421)
    let t3 = coord.handleTick()
    t.expect(t1.gestureTransition?.effect == DictationGestureEffect.none && t1.nextDeadlineMs == 1251, "coordinator tap down schedules 1251")
    t.expect(t1.traceEvent?.monitorGeneration == 7 && t1.traceEvent?.threadName == "test-hotkey" && t1.traceEvent?.eventName == "optionDown",
             "trace records generation, thread name, and event name")
    t.expect(t2.gestureTransition?.effect == DictationGestureEffect.none && t2.nextDeadlineMs == 1421, "coordinator tap up schedules 1421")
    t.expect(t3.gestureTransition?.effect == .clearPending && t3.nextDeadlineMs == nil, "coordinator expiry clears deadline")

    // Option+C before hold threshold -> zero starts.
    clock.set(2000)
    _ = coord.handleFlagsChanged(isOption: true, hasOtherMods: false)
    clock.set(2050)
    let keyCancel = coord.handleKeyDown()
    clock.set(2100)
    let keyUp = coord.handleFlagsChanged(isOption: false, hasOtherMods: false)
    t.expect(keyCancel.gestureTransition?.effect == .clearPending && keyUp.rawTransition == .none && coord.currentPhase == .idle,
             "coordinator Option+C clears tentative press without start or cancelCapture")

    // Hold blocked right as tick arrives (e.g. user clicked Start at 3250ms).
    clock.set(3000)
    _ = coord.handleFlagsChanged(isOption: true, hasOtherMods: false)
    clock.set(3251)
    let blocked = coord.handleTick(canAcceptNewGesture: { false })
    t.expect(blocked.gestureTransition?.effect == .clearPending && blocked.gestureTransition?.reason == .blockedByActiveSession && coord.currentPhase == .idle,
             "coordinator blocks hold start when session became busy", "\(blocked)")
    clock.set(3300)
    _ = coord.handleFlagsChanged(isOption: false, hasOtherMods: false)

    // Double-tap blocked right as second tap releases.
    clock.set(4000)
    _ = coord.handleFlagsChanged(isOption: true, hasOtherMods: false)
    clock.set(4080)
    _ = coord.handleFlagsChanged(isOption: false, hasOtherMods: false)
    clock.set(4200)
    _ = coord.handleFlagsChanged(isOption: true, hasOtherMods: false)
    clock.set(4280)
    let blockedHf = coord.handleFlagsChanged(isOption: false, hasOtherMods: false, canAcceptNewGesture: { false })
    t.expect(blockedHf.gestureTransition?.effect == .clearPending && blockedHf.gestureTransition?.reason == .blockedByActiveSession,
             "coordinator blocks hands-free latch when session became busy", "\(blockedHf)")

    // Full hold -> ready -> finish cycle with Escape check afterwards.
    clock.set(5000)
    _ = coord.handleFlagsChanged(isOption: true, hasOtherMods: false)
    clock.set(5251)
    let holdStart = coord.handleTick(canAcceptNewGesture: { true })
    let holdId = holdStart.gestureTransition?.gestureId ?? 0
    t.expect(holdStart.gestureTransition?.effect == .startShortcutCapture && holdId > 0, "coordinator emits one hold start")
    clock.set(5330)
    let readyRes = coord.notifyCaptureReady(gestureId: holdId)
    t.expect(readyRes.gestureTransition?.reason == .captureReady && readyRes.traceEvent?.gestureId == holdId,
             "coordinator records captureReady")
    clock.set(5900)
    let holdEnd = coord.handleFlagsChanged(isOption: false, hasOtherMods: false)
    t.expect(holdEnd.gestureTransition?.effect == .finishCapture && holdEnd.gestureTransition?.gestureId == holdId,
             "coordinator finishes ready hold once")

    // Escape invalidates physical press so subsequent Option release emits nothing.
    clock.set(6000)
    _ = coord.handleFlagsChanged(isOption: true, hasOtherMods: false)
    clock.set(6251)
    let escHold = coord.handleTick()
    let escId = escHold.gestureTransition?.gestureId ?? 0
    clock.set(6300)
    let escRes = coord.handleEscape()
    clock.set(6400)
    let postEscUp = coord.handleFlagsChanged(isOption: false, hasOtherMods: false)
    t.expect(escRes.gestureTransition?.effect == .cancelCapture && escRes.gestureTransition?.gestureId == escId,
             "coordinator Escape cancels active hold")
    t.expect(postEscUp.rawTransition == .none && postEscUp.gestureTransition == nil,
             "coordinator suppresses Option release after Escape")

    // Monitor interruption resets physical Option and active capture cleanly.
    clock.set(7000)
    _ = coord.handleFlagsChanged(isOption: true, hasOtherMods: false)
    clock.set(7251)
    _ = coord.handleTick()
    clock.set(7300)
    let interrupted = coord.handleMonitorInterrupted()
    clock.set(7350)
    let postIntUp = coord.handleFlagsChanged(isOption: false, hasOtherMods: false)
    t.expect(interrupted.gestureTransition?.effect == .cancelCapture && coord.currentPhase == .idle,
             "monitor interruption cancels active hold")
    t.expect(postIntUp.rawTransition == .otherInput && postIntUp.gestureTransition?.effect == DictationGestureEffect.none,
             "release after monitor interruption cannot synthesize optionUp")

    // Busy pipeline blocks new Option down, then allows after pipeline clears; pending tick still expires while busy.
    clock.set(8000)
    let ignoredDown = coord.handleFlagsChanged(isOption: true, hasOtherMods: false, canAcceptNewGesture: { false })
    t.expect(ignoredDown.gestureTransition == nil && coord.currentPhase == .idle, "new Option down ignored while busy")
    clock.set(8100)
    _ = coord.handleFlagsChanged(isOption: false, hasOtherMods: false, canAcceptNewGesture: { false })
    clock.set(9000)
    _ = coord.handleFlagsChanged(isOption: true, hasOtherMods: false, canAcceptNewGesture: { true })
    clock.set(9080)
    _ = coord.handleFlagsChanged(isOption: false, hasOtherMods: false, canAcceptNewGesture: { true })
    clock.set(9401)
    let expiredWhileBusy = coord.handleTick(canAcceptNewGesture: { false })
    t.expect(expiredWhileBusy.gestureTransition?.effect == .clearPending && coord.currentPhase == .idle,
             "pending double-tap expires cleanly even if pipeline becomes busy")

    // Reset increments state cleanly and blocks stale callbacks.
    clock.set(10_000)
    _ = coord.handleFlagsChanged(isOption: true, hasOtherMods: false)
    clock.set(10_251)
    let preResetId = coord.handleTick().gestureTransition?.gestureId ?? 0
    clock.set(10_300)
    let resetRes = coord.resetAll()
    t.expect(resetRes.gestureTransition?.effect == .cancelCapture && resetRes.gestureTransition?.gestureId == preResetId,
             "resetAll cancels active capture")
    let staleReadyRes = coord.notifyCaptureReady(gestureId: preResetId)
    t.expect(staleReadyRes.gestureTransition?.reason == .ignoredStaleCallback && staleReadyRes.traceEvent?.reason == .ignoredStaleCallback,
             "stale captureReady after resetAll is traced and ignored")
}

// 7. RecordingCueGate and indicator visibility align with accepted captures only.
do {
    var gate = RecordingCueGate()
    var g = DictationGesture(config: cfg)
    gate.arm(at: 1.0)
    _ = g.process(.optionDown(atMs: 1000))
    t.expect(!dictationIndicatorVisible(activeCapture: true, gesture: g), "indicator hidden during tentative press")
    t.expect(!gate.consume(sampleTime: 1.25, gesture: g, clickStarted: false), "cue silent during tentative press")
    _ = g.process(.tick(atMs: 1251))
    t.expect(dictationIndicatorVisible(activeCapture: true, gesture: g), "indicator visible once hold accepted")
    t.expect(gate.consume(sampleTime: 1.26, gesture: g, clickStarted: false), "cue plays once on first valid buffer of accepted hold")
    t.expect(!gate.consume(sampleTime: 1.30, gesture: g, clickStarted: false), "cue does not repeat")

    // shortcutGestureEventsAllowed allows tentative press events to finish/clear cleanly.
    var pressing = DictationGesture(config: cfg)
    _ = pressing.process(.optionDown(atMs: 0))
    t.expect(shortcutGestureEventsAllowed(gesture: pressing, recorderRecording: true, pipelineBusy: true),
             "tentative press receives its own release/chord even if another recording starts")
    _ = pressing.process(.optionUp(atMs: 80))
    t.expect(!shortcutGestureEventsAllowed(gesture: pressing, recorderRecording: true, pipelineBusy: false),
             "pending double-tap blocked while unrelated recording active")
}

// 8. Physical CGEvent.timestamp alignment, defensive fallback, and delayed/bunched delivery regressions.
do {
    // Valid physical timestamps convert ns -> ms and preserve lag relative to callbackNowMs.
    t.expect(DictationClock.resolveEventTimestampMs(eventTimestampNs: 4_850_999_999, callbackNowMs: 5000) == 4850,
             "valid physical ns timestamp truncates to ms matching nowMs()")
    t.expect(DictationClock.resolveEventTimestampMs(eventTimestampNs: 10_000_000_000, callbackNowMs: 20_000) == 10_000,
             "exact maxPastAgeMs boundary is accepted")
    t.expect(DictationClock.resolveEventTimestampMs(eventTimestampNs: 9_999_000_000, callbackNowMs: 20_000) == 20_000,
             "timestamp older than maxPastAgeMs falls back to callbackNowMs")
    t.expect(DictationClock.resolveEventTimestampMs(eventTimestampNs: 0, callbackNowMs: 5000) == 5000,
             "zero synthetic timestamp falls back to callbackNowMs")
    t.expect(DictationClock.resolveEventTimestampMs(eventTimestampNs: UInt64.max, callbackNowMs: 5000) == 5000,
             "overflowing timestamp falls back to callbackNowMs")
    t.expect(DictationClock.resolveEventTimestampMs(eventTimestampNs: 5_003_000_000, callbackNowMs: 5000) == 5000,
             "small future skew within maxFutureSkewMs clamps to callbackNowMs")
    t.expect(DictationClock.resolveEventTimestampMs(eventTimestampNs: 5_050_000_000, callbackNowMs: 5000) == 5000,
             "exact maxFutureSkewMs boundary clamps to callbackNowMs")
    t.expect(DictationClock.resolveEventTimestampMs(eventTimestampNs: 5_051_000_000, callbackNowMs: 5000) == 5000,
             "large future skew beyond maxFutureSkewMs falls back to callbackNowMs")
    t.expect(DictationClock.resolveEventTimestampMs(eventTimestampNs: 4_500_000_000, callbackNowMs: Int.min) == Int.min,
             "negative callbackNowMs handles overflow without trapping")

    // Delayed second tap still latches when physical gap <= 320ms even though callback arrived late (> 320ms).
    let clock = FakeClock()
    let coord = HotkeyGestureCoordinator(
        config: cfg,
        clockMs: { clock.now() },
        threadNameProvider: { "test-hotkey" }
    )
    let down1Ns: UInt64 = 1_000_000_000
    let up1Ns: UInt64 = 1_100_000_000
    let down2Ns: UInt64 = 1_350_000_000 // physical gap 250ms <= 320ms
    let up2Ns: UInt64 = 1_450_000_000   // physical hold 100ms <= 250ms

    let d1 = coord.handleFlagsChanged(
        isOption: true,
        hasOtherMods: false,
        atMs: DictationClock.resolveEventTimestampMs(eventTimestampNs: down1Ns, callbackNowMs: 1300),
        recognizedAtMs: 1300
    )
    let u1 = coord.handleFlagsChanged(
        isOption: false,
        hasOtherMods: false,
        atMs: DictationClock.resolveEventTimestampMs(eventTimestampNs: up1Ns, callbackNowMs: 1302),
        recognizedAtMs: 1302
    )
    let d2 = coord.handleFlagsChanged(
        isOption: true,
        hasOtherMods: false,
        atMs: DictationClock.resolveEventTimestampMs(eventTimestampNs: down2Ns, callbackNowMs: 1500),
        recognizedAtMs: 1500
    )
    let u2 = coord.handleFlagsChanged(
        isOption: false,
        hasOtherMods: false,
        atMs: DictationClock.resolveEventTimestampMs(eventTimestampNs: up2Ns, callbackNowMs: 1502),
        recognizedAtMs: 1502
    )
    t.expect(d1.nextDeadlineMs == 1251 && d1.gestureTransition?.eventAtMs == 1000 && d1.gestureTransition?.recognizedAtMs == 1300,
             "delayed optionDown anchors deadline to physical timestamp and preserves recognizedAtMs", "\(d1)")
    t.expect(u1.nextDeadlineMs == 1421 && u1.gestureTransition?.eventAtMs == 1100 && u1.gestureTransition?.recognizedAtMs == 1302,
             "delayed optionUp anchors double-tap expiry to physical release")
    t.expect(d2.gestureTransition?.reason == .secondTapStarted && d2.gestureTransition?.eventAtMs == 1350 && d2.gestureTransition?.recognizedAtMs == 1500,
             "late-delivered second tap within physical gap still qualifies as second tap", "\(d2)")
    t.expect(u2.gestureTransition?.effect == .latchHandsFree && u2.gestureTransition?.recognizedAtMs == 1502,
             "delayed qualifying double-tap latches once", "\(u2)")

    // Slow double-tap delivered bunched 1ms apart must NOT falsely latch.
    _ = coord.resetAll(atMs: 2000)
    _ = coord.handleFlagsChanged(
        isOption: true,
        hasOtherMods: false,
        atMs: DictationClock.resolveEventTimestampMs(eventTimestampNs: 2_000_000_000, callbackNowMs: 2600),
        recognizedAtMs: 2600
    )
    _ = coord.handleFlagsChanged(
        isOption: false,
        hasOtherMods: false,
        atMs: DictationClock.resolveEventTimestampMs(eventTimestampNs: 2_100_000_000, callbackNowMs: 2601),
        recognizedAtMs: 2601
    )
    let slowDown2 = coord.handleFlagsChanged(
        isOption: true,
        hasOtherMods: false,
        atMs: DictationClock.resolveEventTimestampMs(eventTimestampNs: 2_500_000_000, callbackNowMs: 2602),
        recognizedAtMs: 2602
    )
    let slowUp2 = coord.handleFlagsChanged(
        isOption: false,
        hasOtherMods: false,
        atMs: DictationClock.resolveEventTimestampMs(eventTimestampNs: 2_580_000_000, callbackNowMs: 2603),
        recognizedAtMs: 2603
    )
    t.expect(slowDown2.gestureTransition?.reason == .tentativePressStarted,
             "bunched slow second tap is treated as fresh first tap, not second", "\(slowDown2)")
    t.expect(slowUp2.gestureTransition?.effect == DictationGestureEffect.none && coord.currentPhase == .pendingDoubleTap(deadlineMs: 2900),
             "bunched slow second tap does not falsely latch", "\(slowUp2)")

    // Bunched long hold (down 3000, up 3350, callbacks at 3400/3401) must NOT become a quick tap.
    _ = coord.resetAll(atMs: 3000)
    _ = coord.handleFlagsChanged(
        isOption: true,
        hasOtherMods: false,
        atMs: DictationClock.resolveEventTimestampMs(eventTimestampNs: 3_000_000_000, callbackNowMs: 3400),
        recognizedAtMs: 3400
    )
    let bunchedHoldUp = coord.handleFlagsChanged(
        isOption: false,
        hasOtherMods: false,
        atMs: DictationClock.resolveEventTimestampMs(eventTimestampNs: 3_350_000_000, callbackNowMs: 3401),
        recognizedAtMs: 3401
    )
    t.expect(bunchedHoldUp.gestureTransition?.reason == .releasedBeforeHoldStart && coord.currentPhase == .idle,
             "bunched long hold release is not misclassified as a quick tap", "\(bunchedHoldUp)")
}

print("\n\(t.passed) passed, \(t.failures) failed")
exit(t.failures == 0 ? 0 : 1)
