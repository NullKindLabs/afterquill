import Foundation

/// Pure, deterministic gesture state machine for the single Option dictation shortcut.
///
/// Gestures:
/// - Single short Option tap (duration <= `tapMaxHoldMs`): enters a pending double-tap window
///   for `doubleTapGapMs` without starting capture, emitting a cue, or opening the microphone.
/// - Option combined with another key/modifier/mouse before hold recognition: clears the
///   tentative gesture without starting capture so the shortcut passes through untouched.
/// - Hold Option longer than `tapMaxHoldMs` (via `.tick(atMs:)` crossing the threshold): emits
///   one `.startShortcutCapture` transition with a unique `gestureId`. Releasing before valid
///   frames arrive (`.captureReady`) cancels once; releasing after `.captureReady` finishes once.
/// - Two clean taps (each <= `tapMaxHoldMs`, second press within `doubleTapGapMs` of the first
///   release): emits one locked `.latchHandsFree` start on the second release with a unique
///   `gestureId`. The second release does not stop capture; the next clean tap/release finishes
///   once if ready, or cancels once if still starting.
/// - Escape always cancels an active capture (or clears a tentative/pending gesture). Chords and
///   other input during a hands-free stop tap keep hands-free capture alive.
struct DictationGestureConfig: Equatable, Sendable {
    /// Maximum press duration that counts as a quick tap (inclusive).
    let tapMaxHoldMs: Int
    /// Maximum delay from the first release to the second press (inclusive).
    let doubleTapGapMs: Int

    static let `default` = DictationGestureConfig(tapMaxHoldMs: 250, doubleTapGapMs: 320)

    init(tapMaxHoldMs: Int = 250, doubleTapGapMs: Int = 320) {
        self.tapMaxHoldMs = max(0, tapMaxHoldMs)
        self.doubleTapGapMs = max(0, doubleTapGapMs)
    }
}

enum DictationGestureEffect: Equatable, Sendable {
    case none
    case startShortcutCapture
    /// Retained for source compatibility; deferred gesture resolution never opens capture on a
    /// first tap, so this effect is no longer emitted.
    case discardFirstTap
    case finishCapture
    case latchHandsFree
    case cancelCapture
    case clearPending
}

enum DictationGestureMode: String, Equatable, Sendable {
    case hold
    case handsFree
}

enum DictationGestureTransitionKind: String, Equatable, Sendable {
    case none
    case start
    case finish
    case cancel
    case clearPending
}

enum DictationGestureTransitionReason: String, Equatable, Sendable {
    case ignored
    case ignoredStaleCallback
    case blockedByActiveSession
    case tentativePressStarted
    case firstTapPending
    case secondTapStarted
    case doubleTapExpired
    case releasedBeforeHoldStart
    case holdThresholdReached
    case doubleTapCompleted
    case captureReady
    case holdReleased
    case releasedWhileStarting
    case handsFreeStopPressStarted
    case handsFreeStopTap
    case stoppedWhileStarting
    case dirtyHandsFreeChord
    case optionCombination
    case otherInput
    case escape
    case monitorInterrupted
    case captureFailed
    case forceFinished
    case reset
}

struct DictationGestureTransition: Equatable, Sendable {
    let effect: DictationGestureEffect
    let kind: DictationGestureTransitionKind
    let mode: DictationGestureMode?
    let gestureId: UInt64?
    let reason: DictationGestureTransitionReason
    let eventAtMs: Int
    let recognizedAtMs: Int
    let pressStartedAtMs: Int?
    let nextDeadlineMs: Int?
}

enum DictationGestureEvent: Equatable, Sendable {
    case optionDown(atMs: Int)
    case optionUp(atMs: Int)
    case optionCombination(atMs: Int)
    case otherInput(atMs: Int)
    case escape(atMs: Int)
    case tick(atMs: Int)
    case captureReady(gestureId: UInt64, atMs: Int)
    case captureFailed(gestureId: UInt64, atMs: Int)
    case interrupt(atMs: Int)
    case forceFinish(atMs: Int)
    case reset
}

struct DictationGesture: Equatable, Sendable {
    enum PressIndex: Equatable, Sendable {
        case first
        case second
    }

    enum Phase: Equatable, Sendable {
        case idle
        case pendingDoubleTap(deadlineMs: Int)
        case pressing(startedAtMs: Int, pressIndex: PressIndex)
        case holding(gestureId: UInt64, startedAtMs: Int, ready: Bool)
        case handsFree(gestureId: UInt64, ready: Bool)
        case handsFreePressing(gestureId: UInt64, startedAtMs: Int, ready: Bool)
    }

    let config: DictationGestureConfig
    private(set) var phase: Phase = .idle
    private var nextGestureId: UInt64 = 1

    init(config: DictationGestureConfig = .default) {
        self.config = config
    }

    /// True while Option is held tentatively before hold recognition or second-tap release.
    var isPressing: Bool {
        if case .pressing = phase { return true }
        return false
    }

    /// True after a hold press crossed `tapMaxHoldMs` and emitted its start transition.
    var isHolding: Bool {
        if case .holding = phase { return true }
        return false
    }

    var isCapturingShortcut: Bool {
        isHolding
    }

    var isHandsFree: Bool {
        switch phase {
        case .handsFree, .handsFreePressing: return true
        default: return false
        }
    }

    var isHandsFreePressing: Bool {
        if case .handsFreePressing = phase { return true }
        return false
    }

    var isPendingDoubleTap: Bool {
        if case .pendingDoubleTap = phase { return true }
        return false
    }

    var isCapturing: Bool {
        isHolding || isHandsFree
    }

    var isCaptureReady: Bool {
        switch phase {
        case .holding(_, _, let ready),
             .handsFree(_, let ready),
             .handsFreePressing(_, _, let ready):
            return ready
        case .idle, .pendingDoubleTap, .pressing:
            return false
        }
    }

    var activeGestureId: UInt64? {
        switch phase {
        case .holding(let id, _, _),
             .handsFree(let id, _),
             .handsFreePressing(let id, _, _):
            return id
        case .idle, .pendingDoubleTap, .pressing:
            return nil
        }
    }

    var activeMode: DictationGestureMode? {
        switch phase {
        case .holding: return .hold
        case .handsFree, .handsFreePressing: return .handsFree
        case .idle, .pendingDoubleTap, .pressing: return nil
        }
    }

    /// Only accepted captures (hold after threshold or locked hands-free) may show the
    /// recording indicator. Tentative presses and first-tap gaps stay silent and hidden.
    var indicatorAllowed: Bool {
        isCapturing
    }

    /// Next monotonic millisecond timestamp that requires a `.tick(atMs:)` call to advance the
    /// state machine (hold recognition or double-tap expiry), or `nil` when no timer is needed.
    var nextDeadlineMs: Int? {
        switch phase {
        case .pressing(let start, _):
            return Self.saturatingAdd(start, config.tapMaxHoldMs, 1)
        case .pendingDoubleTap(let deadline):
            return deadline < Int.max ? deadline + 1 : nil
        case .idle, .holding, .handsFree, .handsFreePressing:
            return nil
        }
    }

    /// True if processing `event` from the current phase would emit an accepted capture start.
    func wouldStartCapture(for event: DictationGestureEvent) -> Bool {
        switch (phase, event) {
        case (.pressing(let start, _), .tick(let at)):
            return Self.exceedsHoldThreshold(startedAtMs: start, atMs: at, thresholdMs: config.tapMaxHoldMs)
        case (.pressing(let start, .second), .optionUp(let at)):
            let duration = Self.nonNegativeDelta(from: start, to: at)
            return duration <= config.tapMaxHoldMs
        default:
            return false
        }
    }

    mutating func handle(_ event: DictationGestureEvent) -> DictationGestureEffect {
        process(event).effect
    }

    mutating func process(
        _ event: DictationGestureEvent,
        recognizedAtMs: Int? = nil
    ) -> DictationGestureTransition {
        let eventAt = Self.eventTimestamp(event)
        let recognizedAt = recognizedAtMs ?? eventAt
        switch event {
        case .optionDown(let at):
            return handleOptionDown(atMs: at, recognizedAtMs: recognizedAt)
        case .optionUp(let at):
            return handleOptionUp(atMs: at, recognizedAtMs: recognizedAt)
        case .optionCombination(let at):
            return handleChordOrOther(reason: .optionCombination, atMs: at, recognizedAtMs: recognizedAt)
        case .otherInput(let at):
            return handleChordOrOther(reason: .otherInput, atMs: at, recognizedAtMs: recognizedAt)
        case .escape(let at):
            return handleCancelLike(reason: .escape, atMs: at, recognizedAtMs: recognizedAt)
        case .tick(let at):
            return handleTick(atMs: at, recognizedAtMs: recognizedAt)
        case .captureReady(let gestureId, let at):
            return handleCaptureReady(gestureId: gestureId, atMs: at, recognizedAtMs: recognizedAt)
        case .captureFailed(let gestureId, let at):
            return handleCaptureFailed(gestureId: gestureId, atMs: at, recognizedAtMs: recognizedAt)
        case .interrupt(let at):
            return handleCancelLike(reason: .monitorInterrupted, atMs: at, recognizedAtMs: recognizedAt)
        case .forceFinish(let at):
            return handleForceFinish(atMs: at, recognizedAtMs: recognizedAt)
        case .reset:
            return handleCancelLike(reason: .reset, atMs: 0, recognizedAtMs: recognizedAtMs ?? 0)
        }
    }

    private mutating func allocateGestureId() -> UInt64 {
        let id = nextGestureId
        nextGestureId = nextGestureId == UInt64.max ? 1 : nextGestureId + 1
        return id
    }

    private func makeTransition(
        effect: DictationGestureEffect,
        kind: DictationGestureTransitionKind,
        mode: DictationGestureMode? = nil,
        gestureId: UInt64? = nil,
        reason: DictationGestureTransitionReason,
        eventAtMs: Int,
        recognizedAtMs: Int,
        pressStartedAtMs: Int? = nil
    ) -> DictationGestureTransition {
        DictationGestureTransition(
            effect: effect,
            kind: kind,
            mode: mode,
            gestureId: gestureId,
            reason: reason,
            eventAtMs: eventAtMs,
            recognizedAtMs: recognizedAtMs,
            pressStartedAtMs: pressStartedAtMs,
            nextDeadlineMs: nextDeadlineMs
        )
    }

    private mutating func handleOptionDown(atMs at: Int, recognizedAtMs: Int) -> DictationGestureTransition {
        switch phase {
        case .idle:
            phase = .pressing(startedAtMs: at, pressIndex: .first)
            return makeTransition(
                effect: .none,
                kind: .none,
                reason: .tentativePressStarted,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs,
                pressStartedAtMs: at
            )
        case .pendingDoubleTap(let deadline):
            if at <= deadline {
                phase = .pressing(startedAtMs: at, pressIndex: .second)
                return makeTransition(
                    effect: .none,
                    kind: .none,
                    reason: .secondTapStarted,
                    eventAtMs: at,
                    recognizedAtMs: recognizedAtMs,
                    pressStartedAtMs: at
                )
            }
            phase = .pressing(startedAtMs: at, pressIndex: .first)
            return makeTransition(
                effect: .none,
                kind: .none,
                reason: .tentativePressStarted,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs,
                pressStartedAtMs: at
            )
        case .handsFree(let id, let ready):
            phase = .handsFreePressing(gestureId: id, startedAtMs: at, ready: ready)
            return makeTransition(
                effect: .none,
                kind: .none,
                mode: .handsFree,
                gestureId: id,
                reason: .handsFreeStopPressStarted,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs,
                pressStartedAtMs: at
            )
        case .pressing, .holding, .handsFreePressing:
            return makeTransition(
                effect: .none,
                kind: .none,
                mode: activeMode,
                gestureId: activeGestureId,
                reason: .ignored,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs
            )
        }
    }

    private mutating func handleOptionUp(atMs at: Int, recognizedAtMs: Int) -> DictationGestureTransition {
        switch phase {
        case .pressing(let start, let pressIndex):
            let duration = Self.nonNegativeDelta(from: start, to: at)
            if duration > config.tapMaxHoldMs {
                // Release arrived before any hold tick accepted capture; do not open the mic after
                // the key is already up.
                phase = .idle
                return makeTransition(
                    effect: .none,
                    kind: .none,
                    reason: .releasedBeforeHoldStart,
                    eventAtMs: at,
                    recognizedAtMs: recognizedAtMs,
                    pressStartedAtMs: start
                )
            }
            switch pressIndex {
            case .first:
                let deadline = Self.saturatingAdd(at, config.doubleTapGapMs) ?? Int.max
                phase = .pendingDoubleTap(deadlineMs: deadline)
                return makeTransition(
                    effect: .none,
                    kind: .none,
                    reason: .firstTapPending,
                    eventAtMs: at,
                    recognizedAtMs: recognizedAtMs,
                    pressStartedAtMs: start
                )
            case .second:
                let id = allocateGestureId()
                phase = .handsFree(gestureId: id, ready: false)
                return makeTransition(
                    effect: .latchHandsFree,
                    kind: .start,
                    mode: .handsFree,
                    gestureId: id,
                    reason: .doubleTapCompleted,
                    eventAtMs: at,
                    recognizedAtMs: recognizedAtMs,
                    pressStartedAtMs: start
                )
            }
        case .holding(let id, let start, let ready):
            phase = .idle
            if ready {
                return makeTransition(
                    effect: .finishCapture,
                    kind: .finish,
                    mode: .hold,
                    gestureId: id,
                    reason: .holdReleased,
                    eventAtMs: at,
                    recognizedAtMs: recognizedAtMs,
                    pressStartedAtMs: start
                )
            }
            return makeTransition(
                effect: .cancelCapture,
                kind: .cancel,
                mode: .hold,
                gestureId: id,
                reason: .releasedWhileStarting,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs,
                pressStartedAtMs: start
            )
        case .handsFreePressing(let id, let start, let ready):
            phase = .idle
            if ready {
                return makeTransition(
                    effect: .finishCapture,
                    kind: .finish,
                    mode: .handsFree,
                    gestureId: id,
                    reason: .handsFreeStopTap,
                    eventAtMs: at,
                    recognizedAtMs: recognizedAtMs,
                    pressStartedAtMs: start
                )
            }
            return makeTransition(
                effect: .cancelCapture,
                kind: .cancel,
                mode: .handsFree,
                gestureId: id,
                reason: .stoppedWhileStarting,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs,
                pressStartedAtMs: start
            )
        case .idle, .pendingDoubleTap, .handsFree:
            return makeTransition(
                effect: .none,
                kind: .none,
                mode: activeMode,
                gestureId: activeGestureId,
                reason: .ignored,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs
            )
        }
    }

    private mutating func handleChordOrOther(
        reason: DictationGestureTransitionReason,
        atMs at: Int,
        recognizedAtMs: Int
    ) -> DictationGestureTransition {
        switch phase {
        case .pressing(let start, _):
            phase = .idle
            return makeTransition(
                effect: .clearPending,
                kind: .clearPending,
                reason: reason,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs,
                pressStartedAtMs: start
            )
        case .pendingDoubleTap:
            phase = .idle
            return makeTransition(
                effect: .clearPending,
                kind: .clearPending,
                reason: reason,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs
            )
        case .holding(let id, let start, _):
            phase = .idle
            return makeTransition(
                effect: .cancelCapture,
                kind: .cancel,
                mode: .hold,
                gestureId: id,
                reason: reason,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs,
                pressStartedAtMs: start
            )
        case .handsFreePressing(let id, let start, let ready):
            // Dirty chord/input during hands-free stop press: preserve hands-free recording and
            // suppress the eventual release.
            phase = .handsFree(gestureId: id, ready: ready)
            return makeTransition(
                effect: .none,
                kind: .none,
                mode: .handsFree,
                gestureId: id,
                reason: .dirtyHandsFreeChord,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs,
                pressStartedAtMs: start
            )
        case .handsFree, .idle:
            return makeTransition(
                effect: .none,
                kind: .none,
                mode: activeMode,
                gestureId: activeGestureId,
                reason: .ignored,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs
            )
        }
    }

    private mutating func handleTick(atMs at: Int, recognizedAtMs: Int) -> DictationGestureTransition {
        switch phase {
        case .pressing(let start, _):
            guard Self.exceedsHoldThreshold(startedAtMs: start, atMs: at, thresholdMs: config.tapMaxHoldMs) else {
                return makeTransition(
                    effect: .none,
                    kind: .none,
                    reason: .ignored,
                    eventAtMs: at,
                    recognizedAtMs: recognizedAtMs,
                    pressStartedAtMs: start
                )
            }
            let id = allocateGestureId()
            phase = .holding(gestureId: id, startedAtMs: start, ready: false)
            return makeTransition(
                effect: .startShortcutCapture,
                kind: .start,
                mode: .hold,
                gestureId: id,
                reason: .holdThresholdReached,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs,
                pressStartedAtMs: start
            )
        case .pendingDoubleTap(let deadline):
            guard at > deadline else {
                return makeTransition(
                    effect: .none,
                    kind: .none,
                    reason: .ignored,
                    eventAtMs: at,
                    recognizedAtMs: recognizedAtMs
                )
            }
            phase = .idle
            return makeTransition(
                effect: .clearPending,
                kind: .clearPending,
                reason: .doubleTapExpired,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs
            )
        case .idle, .holding, .handsFree, .handsFreePressing:
            return makeTransition(
                effect: .none,
                kind: .none,
                mode: activeMode,
                gestureId: activeGestureId,
                reason: .ignored,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs
            )
        }
    }

    private mutating func handleCaptureReady(
        gestureId: UInt64,
        atMs at: Int,
        recognizedAtMs: Int
    ) -> DictationGestureTransition {
        switch phase {
        case .holding(let activeId, let start, let ready) where activeId == gestureId && !ready:
            phase = .holding(gestureId: activeId, startedAtMs: start, ready: true)
            return makeTransition(
                effect: .none,
                kind: .none,
                mode: .hold,
                gestureId: activeId,
                reason: .captureReady,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs,
                pressStartedAtMs: start
            )
        case .handsFree(let activeId, let ready) where activeId == gestureId && !ready:
            phase = .handsFree(gestureId: activeId, ready: true)
            return makeTransition(
                effect: .none,
                kind: .none,
                mode: .handsFree,
                gestureId: activeId,
                reason: .captureReady,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs
            )
        case .handsFreePressing(let activeId, let start, let ready) where activeId == gestureId && !ready:
            phase = .handsFreePressing(gestureId: activeId, startedAtMs: start, ready: true)
            return makeTransition(
                effect: .none,
                kind: .none,
                mode: .handsFree,
                gestureId: activeId,
                reason: .captureReady,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs,
                pressStartedAtMs: start
            )
        default:
            return makeTransition(
                effect: .none,
                kind: .none,
                mode: activeMode,
                gestureId: activeGestureId,
                reason: .ignoredStaleCallback,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs
            )
        }
    }

    private mutating func handleCaptureFailed(
        gestureId: UInt64,
        atMs at: Int,
        recognizedAtMs: Int
    ) -> DictationGestureTransition {
        switch phase {
        case .holding(let activeId, let start, _) where activeId == gestureId:
            phase = .idle
            return makeTransition(
                effect: .cancelCapture,
                kind: .cancel,
                mode: .hold,
                gestureId: activeId,
                reason: .captureFailed,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs,
                pressStartedAtMs: start
            )
        case .handsFree(let activeId, _) where activeId == gestureId:
            phase = .idle
            return makeTransition(
                effect: .cancelCapture,
                kind: .cancel,
                mode: .handsFree,
                gestureId: activeId,
                reason: .captureFailed,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs
            )
        case .handsFreePressing(let activeId, let start, _) where activeId == gestureId:
            phase = .idle
            return makeTransition(
                effect: .cancelCapture,
                kind: .cancel,
                mode: .handsFree,
                gestureId: activeId,
                reason: .captureFailed,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs,
                pressStartedAtMs: start
            )
        default:
            return makeTransition(
                effect: .none,
                kind: .none,
                mode: activeMode,
                gestureId: activeGestureId,
                reason: .ignoredStaleCallback,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs
            )
        }
    }

    private mutating func handleCancelLike(
        reason: DictationGestureTransitionReason,
        atMs at: Int,
        recognizedAtMs: Int
    ) -> DictationGestureTransition {
        switch phase {
        case .idle:
            return makeTransition(
                effect: .none,
                kind: .none,
                reason: .ignored,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs
            )
        case .pressing(let start, _):
            phase = .idle
            return makeTransition(
                effect: .clearPending,
                kind: .clearPending,
                reason: reason,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs,
                pressStartedAtMs: start
            )
        case .pendingDoubleTap:
            phase = .idle
            return makeTransition(
                effect: .clearPending,
                kind: .clearPending,
                reason: reason,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs
            )
        case .holding(let id, let start, _):
            phase = .idle
            return makeTransition(
                effect: .cancelCapture,
                kind: .cancel,
                mode: .hold,
                gestureId: id,
                reason: reason,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs,
                pressStartedAtMs: start
            )
        case .handsFree(let id, _):
            phase = .idle
            return makeTransition(
                effect: .cancelCapture,
                kind: .cancel,
                mode: .handsFree,
                gestureId: id,
                reason: reason,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs
            )
        case .handsFreePressing(let id, let start, _):
            phase = .idle
            return makeTransition(
                effect: .cancelCapture,
                kind: .cancel,
                mode: .handsFree,
                gestureId: id,
                reason: reason,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs,
                pressStartedAtMs: start
            )
        }
    }

    private mutating func handleForceFinish(atMs at: Int, recognizedAtMs: Int) -> DictationGestureTransition {
        switch phase {
        case .holding(let id, let start, let ready):
            phase = .idle
            return makeTransition(
                effect: ready ? .finishCapture : .cancelCapture,
                kind: ready ? .finish : .cancel,
                mode: .hold,
                gestureId: id,
                reason: ready ? .forceFinished : .stoppedWhileStarting,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs,
                pressStartedAtMs: start
            )
        case .handsFree(let id, let ready):
            phase = .idle
            return makeTransition(
                effect: ready ? .finishCapture : .cancelCapture,
                kind: ready ? .finish : .cancel,
                mode: .handsFree,
                gestureId: id,
                reason: ready ? .forceFinished : .stoppedWhileStarting,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs
            )
        case .handsFreePressing(let id, let start, let ready):
            phase = .idle
            return makeTransition(
                effect: ready ? .finishCapture : .cancelCapture,
                kind: ready ? .finish : .cancel,
                mode: .handsFree,
                gestureId: id,
                reason: ready ? .forceFinished : .stoppedWhileStarting,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs,
                pressStartedAtMs: start
            )
        case .pressing(let start, _):
            phase = .idle
            return makeTransition(
                effect: .clearPending,
                kind: .clearPending,
                reason: .forceFinished,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs,
                pressStartedAtMs: start
            )
        case .pendingDoubleTap:
            phase = .idle
            return makeTransition(
                effect: .clearPending,
                kind: .clearPending,
                reason: .forceFinished,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs
            )
        case .idle:
            return makeTransition(
                effect: .none,
                kind: .none,
                reason: .ignored,
                eventAtMs: at,
                recognizedAtMs: recognizedAtMs
            )
        }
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

    private static func nonNegativeDelta(from start: Int, to end: Int) -> Int {
        guard end > start else { return 0 }
        let (delta, overflow) = end.subtractingReportingOverflow(start)
        return overflow ? Int.max : delta
    }

    private static func exceedsHoldThreshold(startedAtMs: Int, atMs: Int, thresholdMs: Int) -> Bool {
        nonNegativeDelta(from: startedAtMs, to: atMs) > thresholdMs
    }

    private static func saturatingAdd(_ a: Int, _ b: Int, _ c: Int = 0) -> Int? {
        let (ab, o1) = a.addingReportingOverflow(b)
        if o1 { return nil }
        let (abc, o2) = ab.addingReportingOverflow(c)
        return o2 ? nil : abc
    }
}

/// Monotonic millisecond clock for gesture timing. Tests inject deterministic timestamps.
enum DictationClock {
    /// Default bounds for trusting `CGEvent.timestamp` (nanoseconds since startup) relative to
    /// `ProcessInfo.processInfo.systemUptime` milliseconds.
    static let maxFutureSkewMs = 50
    static let maxPastAgeMs = 10_000

    static func nowMs() -> Int {
        Int((ProcessInfo.processInfo.systemUptime * 1000.0).rounded(.down))
    }

    /// Converts a physical `CGEvent.timestamp` (nanoseconds since system startup) into the same
    /// monotonic millisecond epoch as `nowMs()`. Falls back to `callbackNowMs` when the value is
    /// zero, overflows `Int`, is ahead of `callbackNowMs` by more than `maxFutureSkewMs`, or is
    /// older than `maxPastAgeMs`. Small positive skew within `maxFutureSkewMs` is clamped to
    /// `callbackNowMs` so deadlines and ordering remain monotonic.
    static func resolveEventTimestampMs(
        eventTimestampNs: UInt64,
        callbackNowMs: Int,
        maxFutureSkewMs: Int = DictationClock.maxFutureSkewMs,
        maxPastAgeMs: Int = DictationClock.maxPastAgeMs
    ) -> Int {
        guard eventTimestampNs > 0 else { return callbackNowMs }
        let rawMs = eventTimestampNs / 1_000_000
        guard rawMs <= UInt64(Int.max) else { return callbackNowMs }
        let eventMs = Int(rawMs)
        let allowedFuture = max(0, maxFutureSkewMs)
        let allowedPast = max(0, maxPastAgeMs)
        if eventMs > callbackNowMs {
            let (skew, overflow) = eventMs.subtractingReportingOverflow(callbackNowMs)
            guard !overflow, skew <= allowedFuture else { return callbackNowMs }
            return callbackNowMs
        }
        let (age, overflow) = callbackNowMs.subtractingReportingOverflow(eventMs)
        guard !overflow, age <= allowedPast else { return callbackNowMs }
        return eventMs
    }
}

/// Shortcut release hides the panel before the recorder finishes closing.
func dictationIndicatorVisible(activeCapture: Bool, gesture: DictationGesture, clickStarted: Bool = false) -> Bool {
    activeCapture && (clickStarted || gesture.indicatorAllowed)
}

/// Consume the cue once, on a real audio buffer for an accepted capture. Tentative Option
/// presses and discarded first taps are never accepted captures and stay silent.
struct RecordingCueGate {
    private var armedAt: TimeInterval?

    mutating func arm(at time: TimeInterval) { armedAt = time }
    mutating func cancel() { armedAt = nil }

    mutating func consume(sampleTime: TimeInterval, gesture: DictationGesture, clickStarted: Bool) -> Bool {
        guard let armedAt, sampleTime >= armedAt else { return false }
        if !clickStarted && !gesture.isCapturing {
            return false
        }
        cancel()
        return true
    }
}

/// Shortcut events may advance the gesture only when no unrelated click/toggle recording owns
/// the microphone and no transcription/render/delivery pipeline (or its worker unwind) is active.
/// A tentative press or active shortcut gesture always receives its own events so release,
/// Escape, or chords can finish or clear it cleanly.
func shortcutGestureEventsAllowed(
    gesture: DictationGesture,
    recorderRecording: Bool,
    pipelineBusy: Bool
) -> Bool {
    if gesture.isCapturing || gesture.isPressing { return true }
    if pipelineBusy || recorderRecording { return false }
    return true
}

/// Starting a capture requires the microphone to be free and no in-flight pipeline or worker
/// unwind to protect. This prevents Option chords or click actions from replacing the session
/// that owns an in-flight transcript.
func canBeginCapture(recorderRecording: Bool, pipelineBusy: Bool) -> Bool {
    !recorderRecording && !pipelineBusy
}

/// Escape must cancel click-started recordings and busy processing/delivery pipelines too, not
/// just shortcut-held captures.
func escapeShouldCancelCapture(recorderRecording: Bool, pipelineBusy: Bool) -> Bool {
    recorderRecording || pipelineBusy
}
