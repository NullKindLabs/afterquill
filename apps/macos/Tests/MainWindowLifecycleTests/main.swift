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
    guard case .deferHide(let token1) = firstClose else {
        Tally.expect(false, "main window close must return .deferHide, got \(firstClose)")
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
        lifecycle.resolveDeferredHide(token: token1 &+ 99, windowID: mainID) == .ignore,
        "mismatched hide token is rejected"
    )
    Tally.expect(
        lifecycle.resolveDeferredHide(token: token1, windowID: otherID) == .ignore,
        "hide token for wrong window is rejected"
    )
    Tally.expect(
        lifecycle.resolveDeferredHide(token: token1, windowID: mainID) == .hideNow,
        "matching pending hide token is consumed once"
    )
    Tally.expect(
        lifecycle.resolveDeferredHide(token: token1, windowID: mainID) == .ignore,
        "consumed hide token cannot hide window twice"
    )

    // 3. Reopen/show race cancels a queued hide so the window stays visible.
    guard case .deferHide(let token2) = lifecycle.requestClose(windowID: mainID) else {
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
        lifecycle.resolveDeferredHide(token: token2, windowID: mainID) == .ignore,
        "stale hide queued before show/reopen is dropped"
    )

    // 4. Ten close/reopen cycles stay non-terminating and deterministic.
    var cycleOK = true
    for _ in 0..<10 {
        guard case .deferHide(let hideToken) = lifecycle.requestClose(windowID: mainID) else {
            cycleOK = false
            break
        }
        guard lifecycle.resolveDeferredHide(token: hideToken, windowID: mainID) == .hideNow else {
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
    guard case .deferHide(let token3) = lifecycle.requestClose(windowID: mainID) else {
        Tally.expect(false, "close before terminate should schedule hide")
        return
    }
    lifecycle.markTerminating()
    Tally.expect(lifecycle.isTerminating, "markTerminating transitions lifecycle to terminating")
    Tally.expect(
        lifecycle.resolveDeferredHide(token: token3, windowID: mainID) == .ignore,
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
    guard case .deferHide(let pendingToken) = lifecycle.requestClose(windowID: mainID) else {
        Tally.expect(false, "expected pending hide before reopen")
        return
    }
    Tally.expect(
        lifecycle.decideReopen(hasExistingMainWindow: true) == .reusedExisting,
        "reopen while hide is queued reuses window"
    )
    Tally.expect(
        lifecycle.resolveDeferredHide(token: pendingToken, windowID: mainID) == .ignore,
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

@MainActor
private func runFullScreenCloseAndTransitionTests() {
    let mainAnchor = TokenAnchor()
    let otherAnchor = TokenAnchor()
    let mainID = ObjectIdentifier(mainAnchor)
    let otherID = ObjectIdentifier(otherAnchor)

    // 1. Closing in native full screen exits fullscreen first, waits for completion, then hides.
    var lifecycle = MainWindowLifecycle(mainWindowID: "main")
    _ = lifecycle.registerMainWindow(mainID, isFullScreen: false)
    lifecycle.windowWillEnterFullScreen(windowID: mainID)
    Tally.expect(lifecycle.fullScreenState == .entering, "willEnterFullScreen transitions to entering")
    Tally.expect(
        lifecycle.windowDidEnterFullScreen(windowID: mainID) == nil,
        "normal fullscreen entry without pending close triggers no follow-up"
    )
    Tally.expect(lifecycle.fullScreenState == .fullScreen, "didEnterFullScreen transitions to fullScreen")

    let fsClose = lifecycle.requestClose(windowID: mainID, isFullScreen: true)
    guard case .deferHide(let token1) = fsClose else {
        Tally.expect(false, "fullscreen close must defer hide, got \(fsClose)")
        return
    }
    Tally.expect(
        lifecycle.requestClose(windowID: mainID, isFullScreen: true) == .alreadyPendingHide,
        "repeated close while fullscreen exit is pending does not enqueue duplicate hide"
    )
    Tally.expect(
        lifecycle.resolveDeferredHide(token: token1, windowID: mainID, isFullScreen: true) == .exitFullScreen,
        "deferred close in fullScreen issues exactly one exit toggle"
    )
    Tally.expect(
        lifecycle.resolveDeferredHide(token: token1, windowID: mainID, isFullScreen: true) == .waitForFullScreenExit,
        "duplicate deferred resolution does not call toggleFullScreen twice"
    )
    lifecycle.windowWillExitFullScreen(windowID: mainID)
    Tally.expect(lifecycle.fullScreenState == .exiting, "willExitFullScreen transitions to exiting")

    // Case 1a: didExitFullScreen reports stale fullScreen mask, cleared by the next main-loop turn -> hides cleanly.
    Tally.expect(
        lifecycle.windowDidExitFullScreen(windowID: mainID, isFullScreen: true) == token1,
        "didExitFullScreen defers live styleMask check to next main-loop turn"
    )
    Tally.expect(
        lifecycle.resolveDeferredHide(token: token1, windowID: mainID, isFullScreen: false) == .hideNow,
        "post-exit deferred check hides once live styleMask clears"
    )
    Tally.expect(
        lifecycle.fullScreenState == .windowed && lifecycle.pendingHideToken == nil,
        "completed fullscreen close leaves lifecycle windowed with no pending hide"
    )
    // Reopening afterward reuses the now-windowed main window.
    Tally.expect(
        lifecycle.decideReopen(hasExistingMainWindow: true) == .reusedExisting,
        "reopen after fullscreen close reuses the main window on the desktop"
    )

    // Case 1b (regression): didExitFullScreen sees fullScreen STILL true on the next main-loop turn ->
    // cancels without hiding or looping, leaving subsequent closes immediately retryable.
    lifecycle.windowWillEnterFullScreen(windowID: mainID)
    _ = lifecycle.windowDidEnterFullScreen(windowID: mainID)
    guard case .deferHide(let stuckToken) = lifecycle.requestClose(windowID: mainID, isFullScreen: true) else {
        Tally.expect(false, "expected deferHide before stuck-mask regression test")
        return
    }
    Tally.expect(
        lifecycle.resolveDeferredHide(token: stuckToken, windowID: mainID, isFullScreen: true) == .exitFullScreen,
        "stuck-mask test dispatches exit toggle"
    )
    lifecycle.windowWillExitFullScreen(windowID: mainID)
    Tally.expect(
        lifecycle.windowDidExitFullScreen(windowID: mainID, isFullScreen: true) == stuckToken,
        "didExitFullScreen with live fullScreen mask schedules deferred check instead of wedging"
    )
    Tally.expect(
        lifecycle.resolveDeferredHide(token: stuckToken, windowID: mainID, isFullScreen: true) == .ignore,
        "post-exit check refuses to hide or re-toggle when styleMask stays fullScreen"
    )
    Tally.expect(
        lifecycle.fullScreenState == .fullScreen && lifecycle.pendingHideToken == nil && !lifecycle.exitToggleDispatched,
        "post-exit stuck mask clears pendingHideToken and exit guard so close stays retryable"
    )
    guard case .deferHide(let retryAfterStuckToken) = lifecycle.requestClose(windowID: mainID, isFullScreen: true) else {
        Tally.expect(false, "close retry after stuck fullScreen mask must not wedge as alreadyPendingHide")
        return
    }
    Tally.expect(
        lifecycle.resolveDeferredHide(token: retryAfterStuckToken, windowID: mainID, isFullScreen: true) == .exitFullScreen,
        "retried close after stuck fullScreen mask dispatches a fresh exit toggle"
    )
    Tally.expect(
        lifecycle.windowDidExitFullScreen(windowID: mainID, isFullScreen: false) == retryAfterStuckToken,
        "normal didExitFullScreen schedules post-exit hide"
    )
    Tally.expect(
        lifecycle.resolveDeferredHide(token: retryAfterStuckToken, windowID: mainID, isFullScreen: false) == .hideNow,
        "retried fullscreen close hides once exit completes"
    )

    // 2. Normal fullscreen exit without close request never hides the window.
    lifecycle.windowWillEnterFullScreen(windowID: mainID)
    _ = lifecycle.windowDidEnterFullScreen(windowID: mainID)
    lifecycle.windowWillExitFullScreen(windowID: mainID)
    Tally.expect(
        lifecycle.windowDidExitFullScreen(windowID: mainID, isFullScreen: false) == nil,
        "manual fullscreen exit leaves window visible"
    )

    // 3. Reopen before deferred exit runs cancels both toggle and hide.
    lifecycle.windowWillEnterFullScreen(windowID: mainID)
    _ = lifecycle.windowDidEnterFullScreen(windowID: mainID)
    guard case .deferHide(let token2) = lifecycle.requestClose(windowID: mainID, isFullScreen: true) else {
        Tally.expect(false, "expected deferHide for reopen cancellation test")
        return
    }
    Tally.expect(lifecycle.requestShow(), "reopen before exit toggle cancels pending hide")
    Tally.expect(
        lifecycle.resolveDeferredHide(token: token2, windowID: mainID, isFullScreen: true) == .ignore,
        "cancelled fullscreen close does not exit fullscreen"
    )
    Tally.expect(lifecycle.fullScreenState == .fullScreen, "window remains in fullScreen after early reopen")

    // 4. Rapid close -> reopen -> close after exit toggle was dispatched waits without double-toggling.
    guard case .deferHide(let token3) = lifecycle.requestClose(windowID: mainID, isFullScreen: true) else {
        Tally.expect(false, "expected deferHide before rapid reopen/close")
        return
    }
    Tally.expect(
        lifecycle.resolveDeferredHide(token: token3, windowID: mainID, isFullScreen: true) == .exitFullScreen,
        "first close dispatches exit toggle"
    )
    Tally.expect(lifecycle.requestShow(), "reopen cancels hide while exit toggle is already in flight")
    Tally.expect(lifecycle.exitToggleDispatched, "reopen preserves exitToggleDispatched guard")
    guard case .deferHide(let token4) = lifecycle.requestClose(windowID: mainID, isFullScreen: true) else {
        Tally.expect(false, "second close while exit is in flight re-arms pending hide")
        return
    }
    Tally.expect(
        lifecycle.resolveDeferredHide(token: token4, windowID: mainID, isFullScreen: true) == .waitForFullScreenExit,
        "second close waits on the in-flight exit instead of toggling fullscreen back on"
    )
    Tally.expect(
        lifecycle.windowDidExitFullScreen(windowID: mainID, isFullScreen: false) == token4,
        "second close hides when exit finishes"
    )
    // Reopen arriving in the gap between didExitFullScreen and deferred hide still wins.
    Tally.expect(lifecycle.requestShow(), "reopen after didExitFullScreen cancels deferred hide")
    Tally.expect(
        lifecycle.resolveDeferredHide(token: token4, windowID: mainID, isFullScreen: false) == .ignore,
        "cancelled post-exit hide leaves window visible on desktop"
    )

    // 5. Close while entering fullscreen waits for entry, then exits, then hides.
    lifecycle.windowWillEnterFullScreen(windowID: mainID)
    guard case .deferHide(let token5) = lifecycle.requestClose(windowID: mainID, isFullScreen: false) else {
        Tally.expect(false, "close while entering fullscreen must defer hide")
        return
    }
    Tally.expect(
        lifecycle.resolveDeferredHide(token: token5, windowID: mainID, isFullScreen: false) == .waitForFullScreenExit,
        "deferred close during enter animation does not hide or toggle prematurely"
    )
    Tally.expect(
        lifecycle.windowDidEnterFullScreen(windowID: mainID) == token5,
        "didEnterFullScreen triggers deferred exit when close arrived during entry"
    )
    Tally.expect(
        lifecycle.resolveDeferredHide(token: token5, windowID: mainID, isFullScreen: true) == .exitFullScreen,
        "deferred exit after entry invokes toggleFullScreen once"
    )
    Tally.expect(
        lifecycle.windowDidExitFullScreen(windowID: mainID, isFullScreen: false) == token5,
        "exit completion after enter-then-exit hides the window"
    )
    Tally.expect(
        lifecycle.resolveDeferredHide(token: token5, windowID: mainID, isFullScreen: false) == .hideNow,
        "post-exit deferred hide completes enter-then-close sequence"
    )

    // 6. Failed fullscreen entry when close is pending hides safely only if confirmed windowed.
    lifecycle.windowWillEnterFullScreen(windowID: mainID)
    guard case .deferHide(let token6) = lifecycle.requestClose(windowID: mainID, isFullScreen: false) else {
        Tally.expect(false, "expected pending close during failed fullscreen entry")
        return
    }
    Tally.expect(
        lifecycle.windowDidFailToEnterFullScreen(windowID: mainID, isFullScreen: false) == token6,
        "failed fullscreen entry in windowed state completes pending hide"
    )
    Tally.expect(
        lifecycle.resolveDeferredHide(token: token6, windowID: mainID, isFullScreen: false) == .hideNow,
        "failed entry deferred hide runs once windowed"
    )

    // 6b. Failed fullscreen entry where window is still fullScreen exits fullscreen instead of hiding.
    lifecycle.windowWillEnterFullScreen(windowID: mainID)
    guard case .deferHide(let token6b) = lifecycle.requestClose(windowID: mainID, isFullScreen: false) else {
        Tally.expect(false, "expected pending close during still-fullscreen failed entry")
        return
    }
    Tally.expect(
        lifecycle.windowDidFailToEnterFullScreen(windowID: mainID, isFullScreen: true) == token6b,
        "failed fullscreen entry still reporting fullScreen schedules deferred resolution"
    )
    Tally.expect(
        lifecycle.resolveDeferredHide(token: token6b, windowID: mainID, isFullScreen: true) == .exitFullScreen,
        "failed entry still in fullScreen exits fullscreen rather than hiding"
    )
    lifecycle.windowDidFailToExitFullScreen(windowID: mainID, isFullScreen: true)

    // 7. Failed fullscreen exit aborts pending hide so a fullscreen window is never ordered out.
    lifecycle.windowWillEnterFullScreen(windowID: mainID)
    _ = lifecycle.windowDidEnterFullScreen(windowID: mainID)
    guard case .deferHide(let token7) = lifecycle.requestClose(windowID: mainID, isFullScreen: true) else {
        Tally.expect(false, "expected deferHide before failed exit")
        return
    }
    _ = lifecycle.resolveDeferredHide(token: token7, windowID: mainID, isFullScreen: true)
    lifecycle.windowDidFailToExitFullScreen(windowID: mainID, isFullScreen: true)
    Tally.expect(
        lifecycle.fullScreenState == .fullScreen && lifecycle.pendingHideToken == nil && !lifecycle.exitToggleDispatched,
        "failed fullscreen exit clears pending hide and exit guard while staying fullScreen"
    )
    // Subsequent close can retry cleanly.
    guard case .deferHide(let token8) = lifecycle.requestClose(windowID: mainID, isFullScreen: true) else {
        Tally.expect(false, "close retry after failed fullscreen exit must work")
        return
    }
    Tally.expect(
        lifecycle.resolveDeferredHide(token: token8, windowID: mainID, isFullScreen: true) == .exitFullScreen,
        "retried close dispatches a fresh exit toggle"
    )

    // 8. Windowed close raced by green-button fullscreen entry does not hide mid-transition,
    // and re-entering fullscreen cancels a stale post-exit style check without dropping the hide.
    lifecycle = MainWindowLifecycle(mainWindowID: "main")
    _ = lifecycle.registerMainWindow(mainID)
    guard case .deferHide(let raceToken) = lifecycle.requestClose(windowID: mainID, isFullScreen: false) else {
        Tally.expect(false, "expected windowed close before race")
        return
    }
    lifecycle.windowWillEnterFullScreen(windowID: mainID)
    Tally.expect(
        lifecycle.resolveDeferredHide(token: raceToken, windowID: mainID, isFullScreen: false) == .waitForFullScreenExit,
        "resolveDeferredHide waits for fullscreen transition instead of ordering out"
    )
    Tally.expect(
        lifecycle.windowDidEnterFullScreen(windowID: mainID) == raceToken,
        "raced windowed close triggers exit once fullscreen entry completes"
    )

    // 8b. Re-entry right after didExitFullScreen clears post-exit cancel flag and keeps hide waiting.
    lifecycle.windowWillExitFullScreen(windowID: mainID)
    Tally.expect(
        lifecycle.windowDidExitFullScreen(windowID: mainID, isFullScreen: false) == raceToken,
        "didExitFullScreen queues post-exit hide"
    )
    lifecycle.windowWillEnterFullScreen(windowID: mainID)
    Tally.expect(
        lifecycle.resolveDeferredHide(token: raceToken, windowID: mainID, isFullScreen: false) == .waitForFullScreenExit,
        "re-entering fullscreen before post-exit hide waits instead of hiding"
    )

    // 9. Termination during fullscreen exit drops pending hide.
    lifecycle.markTerminating()
    Tally.expect(
        lifecycle.windowDidExitFullScreen(windowID: mainID, isFullScreen: false) == nil,
        "termination drops pending fullscreen hide"
    )

    // 10. Events for non-main windows are ignored.
    lifecycle = MainWindowLifecycle(mainWindowID: "main")
    _ = lifecycle.registerMainWindow(mainID)
    lifecycle.windowWillEnterFullScreen(windowID: otherID)
    Tally.expect(lifecycle.fullScreenState == .windowed, "non-main fullscreen event is ignored")
    _ = lifecycle.windowDidEnterFullScreen(windowID: otherID)
    Tally.expect(lifecycle.fullScreenState == .windowed, "non-main didEnterFullScreen is ignored")

    // 11. Re-registering a recreated main window resets stale fullscreen transition state.
    lifecycle.windowWillEnterFullScreen(windowID: mainID)
    _ = lifecycle.registerMainWindow(otherID, isFullScreen: false)
    Tally.expect(
        lifecycle.fullScreenState == .windowed && !lifecycle.exitToggleDispatched && lifecycle.pendingHideToken == nil,
        "new main window registration resets fullscreen and pending hide state"
    )
}

runTerminationPolicyTests()
runCloseAndHideTests()
runReopenTests()
runWindowSelectionAndVisibilityTests()
runFullScreenCloseAndTransitionTests()

print("\nMainWindowLifecycleTests: \(Tally.passed) passed, \(Tally.failed) failed")
if Tally.failed > 0 {
    exit(1)
}
