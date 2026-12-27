import Foundation

@MainActor
private enum Tally {
    static var passed = 0
    static var failed = 0

    static func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
        if condition() {
            passed += 1
            print("PASS  \(message)")
        } else {
            failed += 1
            print("FAIL [line \(line)]: \(message)")
        }
    }
}

private final class TokenAnchor {}

private func makeDescriptor(
    _ anchor: TokenAnchor,
    identifier: String? = nil,
    isPanel: Bool = false,
    isNormalLevel: Bool = true,
    isTitled: Bool = true,
    isSheet: Bool = false,
    isVisible: Bool = true,
    isMiniaturized: Bool = false
) -> MainWindowDescriptor {
    MainWindowDescriptor(
        objectID: ObjectIdentifier(anchor),
        identifier: identifier,
        isPanel: isPanel,
        isNormalLevel: isNormalLevel,
        isTitled: isTitled,
        isSheet: isSheet,
        isVisible: isVisible,
        isMiniaturized: isMiniaturized
    )
}

@MainActor
private func runTerminationPolicyTests() {
    let lifecycle = MainWindowLifecycle(mainWindowID: "main")
    Tally.expect(
        !lifecycle.shouldTerminateAfterLastWindowClosed,
        "closing or hiding the last window must never request app termination"
    )
}

@MainActor
private func runCloseAndHideTests() {
    let mainAnchor = TokenAnchor()
    let otherAnchor = TokenAnchor()
    let mainID = ObjectIdentifier(mainAnchor)
    let otherID = ObjectIdentifier(otherAnchor)

    // 1. Registering main window centers only on initial configuration.
    var lifecycle = MainWindowLifecycle(mainWindowID: "main")
    Tally.expect(
        lifecycle.registerMainWindow(mainID),
        "first main window registration requests initial centering"
    )
    Tally.expect(
        lifecycle.hasConfiguredInitialWindow,
        "initial configuration flag is set after registration"
    )
    Tally.expect(
        !lifecycle.registerMainWindow(otherID),
        "subsequent window registration does not re-center"
    )
    Tally.expect(
        lifecycle.trackedWindowID == otherID,
        "subsequent registration updates tracked main window ID"
    )

    // Reset with mainID for close/reopen sequence.
    lifecycle = MainWindowLifecycle(mainWindowID: "main")
    _ = lifecycle.registerMainWindow(mainID)

    // 2. Red close / Cmd-W on main window prevents close and schedules one deferred hide.
    let firstClose = lifecycle.requestClose(windowID: mainID)
    guard case .hideAndPreventClose(let token1) = firstClose else {
        Tally.expect(false, "main window close must return .hideAndPreventClose, got \(firstClose)")
        return
    }
    Tally.expect(true, "main window close prevents close and returns hide token")
    Tally.expect(
        lifecycle.requestClose(windowID: mainID) == .alreadyPendingHide,
        "repeated close while hide is pending does not enqueue duplicate hide"
    )
    Tally.expect(
        lifecycle.requestClose(windowID: otherID) == .forwardClose,
        "non-main window close forwards to original delegate"
    )
    Tally.expect(
        !lifecycle.consumePendingHide(token: token1 &+ 99, windowID: mainID),
        "mismatched hide token is rejected"
    )
    Tally.expect(
        !lifecycle.consumePendingHide(token: token1, windowID: otherID),
        "hide token for wrong window is rejected"
    )
    Tally.expect(
        lifecycle.consumePendingHide(token: token1, windowID: mainID),
        "matching pending hide token is consumed once"
    )
    Tally.expect(
        !lifecycle.consumePendingHide(token: token1, windowID: mainID),
        "consumed hide token cannot hide window twice"
    )

    // 3. Reopen/show race cancels a queued hide so the window stays visible.
    guard case .hideAndPreventClose(let token2) = lifecycle.requestClose(windowID: mainID) else {
        Tally.expect(false, "second close should schedule a new hide")
        return
    }
    Tally.expect(
        lifecycle.requestShow(),
        "requestShow reports that it cancelled a pending hide"
    )
    Tally.expect(
        !lifecycle.requestShow(),
        "requestShow with no pending hide is a no-op"
    )
    Tally.expect(
        !lifecycle.consumePendingHide(token: token2, windowID: mainID),
        "stale hide queued before show/reopen is dropped"
    )

    // 4. Ten close/reopen cycles stay non-terminating and deterministic.
    var cycleOK = true
    for _ in 0..<10 {
        guard case .hideAndPreventClose(let hideToken) = lifecycle.requestClose(windowID: mainID) else {
            cycleOK = false
            break
        }
        guard lifecycle.consumePendingHide(token: hideToken, windowID: mainID) else {
            cycleOK = false
            break
        }
        guard lifecycle.decideReopen(hasExistingMainWindow: true) == .reusedExisting else {
            cycleOK = false
            break
        }
        guard !lifecycle.shouldTerminateAfterLastWindowClosed, !lifecycle.isTerminating else {
            cycleOK = false
            break
        }
    }
    Tally.expect(cycleOK, "10 red-close/Cmd-W hide and reopen cycles reuse the main window without quitting")

    // 5. Explicit termination cancels pending hides and forwards close checks.
    guard case .hideAndPreventClose(let token3) = lifecycle.requestClose(windowID: mainID) else {
        Tally.expect(false, "close before terminate should schedule hide")
        return
    }
    lifecycle.markTerminating()
    Tally.expect(lifecycle.isTerminating, "markTerminating transitions lifecycle to terminating")
    Tally.expect(
        !lifecycle.consumePendingHide(token: token3, windowID: mainID),
        "pending hide is dropped once termination starts"
    )
    Tally.expect(
        lifecycle.requestClose(windowID: mainID) == .forwardClose,
        "close during termination forwards instead of hiding"
    )
    Tally.expect(
        !lifecycle.shouldTerminateAfterLastWindowClosed,
        "explicit termination does not depend on last-window quit policy"
    )
}

@MainActor
private func runReopenTests() {
    let mainAnchor = TokenAnchor()
    let mainID = ObjectIdentifier(mainAnchor)
    var lifecycle = MainWindowLifecycle(mainWindowID: "main")
    _ = lifecycle.registerMainWindow(mainID)

    // Reopen when existing main window is hidden/minimized reuses it without recreating scene.
    Tally.expect(
        lifecycle.decideReopen(hasExistingMainWindow: true) == .reusedExisting,
        "reopen with existing main window returns .reusedExisting"
    )

    // Reopen cancels pending hide immediately.
    guard case .hideAndPreventClose(let pendingToken) = lifecycle.requestClose(windowID: mainID) else {
        Tally.expect(false, "expected pending hide before reopen")
        return
    }
    Tally.expect(
        lifecycle.decideReopen(hasExistingMainWindow: true) == .reusedExisting,
        "reopen while hide is queued reuses window"
    )
    Tally.expect(
        !lifecycle.consumePendingHide(token: pendingToken, windowID: mainID),
        "reopen cancels queued hide"
    )

    // Reopen when main window was released requests scene recreation exactly once while pending.
    let firstReopen = lifecycle.decideReopen(hasExistingMainWindow: false)
    guard case .recreateScene(let reopenToken1) = firstReopen else {
        Tally.expect(false, "first reopen with missing window must recreate scene, got \(firstReopen)")
        return
    }
    Tally.expect(true, "missing main window requests scene recreation once")
    Tally.expect(
        lifecycle.decideReopen(hasExistingMainWindow: false) == .alreadyReopening,
        "duplicate reopen while recreation is pending does not spawn a second window"
    )

    // Stale reopen completion does not clear a newer attempt.
    lifecycle.finishReopenAttempt(token: reopenToken1 &+ 1)
    Tally.expect(
        lifecycle.decideReopen(hasExistingMainWindow: false) == .alreadyReopening,
        "unknown reopen token does not clear pending recreation"
    )

    // Clearing after check finishes allows a later retry if scene creation failed.
    lifecycle.finishReopenAttempt(token: reopenToken1)
    let secondReopen = lifecycle.decideReopen(hasExistingMainWindow: false)
    guard case .recreateScene(let reopenToken2) = secondReopen else {
        Tally.expect(false, "reopen after completed attempt must retry, got \(secondReopen)")
        return
    }
    Tally.expect(reopenToken2 != reopenToken1, "retry reopen receives a fresh token")

    // Registering recreated window clears pending reopen.
    let newMainAnchor = TokenAnchor()
    Tally.expect(
        !lifecycle.registerMainWindow(ObjectIdentifier(newMainAnchor)),
        "recreated main window does not re-center after initial setup"
    )
    Tally.expect(
        lifecycle.decideReopen(hasExistingMainWindow: true) == .reusedExisting,
        "subsequent reopen after recreation reuses the new main window"
    )

    // Termination suppresses scene recreation.
    lifecycle.markTerminating()
    Tally.expect(
        lifecycle.decideReopen(hasExistingMainWindow: false) == .suppressDuringTermination,
        "reopen during termination does not recreate a scene"
    )
}

@MainActor
private func runWindowSelectionAndVisibilityTests() {
    let overlayAnchor = TokenAnchor()
    let promptAnchor = TokenAnchor()
    let sheetAnchor = TokenAnchor()
    let floatingAnchor = TokenAnchor()
    let untitledAnchor = TokenAnchor()
    let fallbackAnchor = TokenAnchor()
    let exactMainAnchor = TokenAnchor()
    let prefixedMainAnchor = TokenAnchor()

    let overlay = makeDescriptor(overlayAnchor, identifier: "overlay", isPanel: true, isNormalLevel: false, isTitled: false, isVisible: true)
    let prompt = makeDescriptor(promptAnchor, identifier: "prompt", isPanel: true, isNormalLevel: false, isTitled: false, isVisible: true)
    let sheet = makeDescriptor(sheetAnchor, identifier: "main-sheet", isPanel: false, isNormalLevel: true, isTitled: true, isSheet: true, isVisible: true)
    let floating = makeDescriptor(floatingAnchor, identifier: "floating", isPanel: false, isNormalLevel: false, isTitled: true, isVisible: true)
    let untitled = makeDescriptor(untitledAnchor, identifier: nil, isPanel: false, isNormalLevel: true, isTitled: false, isVisible: true)
    let fallback = makeDescriptor(fallbackAnchor, identifier: "other", isPanel: false, isNormalLevel: true, isTitled: true, isVisible: false)
    let exactMain = makeDescriptor(exactMainAnchor, identifier: "main", isPanel: false, isNormalLevel: true, isTitled: true, isVisible: false)
    let prefixedMain = makeDescriptor(prefixedMainAnchor, identifier: "main-AppWindow-1", isPanel: false, isNormalLevel: true, isTitled: true, isVisible: true)

    // Auxiliary panels, sheets, and floating windows are ignored for both selection and visibility.
    let auxOnly = [overlay, prompt, sheet, floating]
    Tally.expect(
        MainWindowLifecycle.selectMainWindowIndex(in: auxOnly, trackedID: nil, preferredID: "main") == nil,
        "auxiliary panels, sheets, and non-normal windows are never selected as main"
    )
    Tally.expect(
        !MainWindowLifecycle.hasVisibleMainWindow(in: auxOnly),
        "visible auxiliary panels, sheets, and non-normal windows do not count as visible main window"
    )

    // Hidden main window is still preferred over fallback windows.
    let mixed = [overlay, prompt, sheet, fallback, exactMain]
    Tally.expect(
        MainWindowLifecycle.selectMainWindowIndex(in: mixed, trackedID: nil, preferredID: "main") == 4,
        "hidden exact-ID main window is preferred over auxiliary and fallback windows"
    )
    Tally.expect(
        !MainWindowLifecycle.hasVisibleMainWindow(in: mixed),
        "hidden main window is not reported visible even when panels and sheets are visible"
    )

    // SwiftUI WindowGroup/Window prefixed identifiers match when exact ID is absent.
    let prefixedList = [overlay, fallback, prefixedMain]
    Tally.expect(
        MainWindowLifecycle.selectMainWindowIndex(in: prefixedList, trackedID: nil, preferredID: "main") == 2,
        "SwiftUI prefixed main window identifier (main-AppWindow-1) is matched"
    )
    Tally.expect(
        MainWindowLifecycle.hasVisibleMainWindow(in: prefixedList),
        "visible non-minimized main window is reported visible"
    )

    // Minimized main window is still selectable for deminiaturize, but not reported visible.
    let minimizedMain = makeDescriptor(
        exactMainAnchor,
        identifier: "main",
        isPanel: false,
        isNormalLevel: true,
        isTitled: true,
        isVisible: true,
        isMiniaturized: true
    )
    Tally.expect(
        MainWindowLifecycle.selectMainWindowIndex(in: [overlay, minimizedMain], trackedID: nil, preferredID: "main") == 1,
        "minimized main window is selected so reopen can deminiaturize it"
    )
    Tally.expect(
        !MainWindowLifecycle.hasVisibleMainWindow(in: [overlay, minimizedMain]),
        "minimized main window does not count as visible"
    )

    // Tracked main window takes priority even if its identifier is absent or changed.
    let trackedUntitled = makeDescriptor(untitledAnchor, identifier: nil, isPanel: false, isNormalLevel: true, isTitled: false, isVisible: false)
    Tally.expect(
        MainWindowLifecycle.selectMainWindowIndex(in: [fallback, trackedUntitled], trackedID: ObjectIdentifier(untitledAnchor), preferredID: "main") == 1,
        "tracked main window remains preferred across hide/reopen"
    )

    // Fallback selects first titled non-panel normal non-sheet window when no ID matches.
    Tally.expect(
        MainWindowLifecycle.selectMainWindowIndex(in: [overlay, untitled, fallback], trackedID: nil, preferredID: "main") == 2,
        "fallback selects titled normal non-panel non-sheet window and ignores untitled helpers"
    )
    Tally.expect(
        !MainWindowLifecycle.matchesWindowID("maintenance", preferredID: "main"),
        "identifier prefix matching requires hyphen boundary"
    )
    Tally.expect(
        MainWindowLifecycle.matchesWindowID("main-AppWindow-1", preferredID: "main"),
        "identifier prefix matching accepts hyphenated SwiftUI window IDs"
    )
}

runTerminationPolicyTests()
runCloseAndHideTests()
runReopenTests()
runWindowSelectionAndVisibilityTests()

print("\nMainWindowLifecycleTests: \(Tally.passed) passed, \(Tally.failed) failed")
if Tally.failed > 0 {
    exit(1)
}
