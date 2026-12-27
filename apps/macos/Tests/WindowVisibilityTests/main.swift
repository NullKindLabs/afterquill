import AppKit
import Foundation

private func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

@MainActor
private func pumpRunLoop() {
    // Wait for the observer's deferred main-queue refresh, even on a busy CI runner.
    var drained = false
    DispatchQueue.main.async { drained = true }
    let deadline = Date().addingTimeInterval(3)
    while !drained && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    check(drained, "main queue did not drain")
}

@MainActor
private func makeHiddenWindow() -> NSWindow {
    let window = NSWindow(
        contentRect: NSRect(x: 100, y: 100, width: 200, height: 120),
        styleMask: [.titled, .miniaturizable, .closable],
        backing: .buffered,
        defer: false
    )
    window.isReleasedWhenClosed = false
    return window
}

@MainActor
private func runSnapshotTests() {
    // Detached views (ImageRenderer, previews, tests without an NSWindow) stay visible.
    let detached = WindowVisibilitySnapshot(
        hasWindow: false,
        windowVisible: false,
        isMiniaturized: true,
        occlusionVisible: false,
        appHidden: true,
        screenAsleep: true
    )
    check(detached.isShowing, "detached snapshot should default to showing")

    let showing = WindowVisibilitySnapshot(
        hasWindow: true,
        windowVisible: true,
        isMiniaturized: false,
        occlusionVisible: true,
        appHidden: false,
        screenAsleep: false
    )
    check(showing.isShowing, "fully visible window snapshot should show")

    var orderedOut = showing
    orderedOut.windowVisible = false
    check(!orderedOut.isShowing, "ordered-out window must pause")

    var minimized = showing
    minimized.isMiniaturized = true
    check(!minimized.isShowing, "minimized window must pause")

    var occluded = showing
    occluded.occlusionVisible = false
    check(!occluded.isShowing, "fully occluded / inactive-space / locked window must pause")

    var hiddenApp = showing
    hiddenApp.appHidden = true
    check(!hiddenApp.isShowing, "hidden app must pause")

    var sleeping = showing
    sleeping.screenAsleep = true
    check(!sleeping.isShowing, "sleeping display must pause")

    var recovered = sleeping
    recovered.screenAsleep = false
    check(recovered.isShowing, "waking display should resume when all other flags allow")

    // Snapshot helper with nil window preserves detached default.
    let nilSnap = WindowVisibilityMonitor.snapshot(for: nil, appHidden: true, screenAsleep: true)
    check(nilSnap.isShowing, "snapshot(for: nil) should stay showing")

    // Never show a window: verify a freshly created / ordered-out window reports hidden.
    let hiddenWindow = makeHiddenWindow()
    let initialSnap = WindowVisibilityMonitor.snapshot(for: hiddenWindow)
    check(initialSnap.hasWindow && !initialSnap.windowVisible && !initialSnap.isShowing,
          "unshown window snapshot must have hasWindow=true, windowVisible=false, isShowing=false")
    hiddenWindow.orderOut(nil)
    let outSnap = WindowVisibilityMonitor.snapshot(for: hiddenWindow)
    check(!outSnap.windowVisible && !outSnap.isShowing, "ordered-out window snapshot must have isShowing=false")
}

@MainActor
private final class FakeWindowState {
    var visible = false
    var occluded = false
    var miniaturized = false
    var appHidden = false

    func snapshot(for window: NSWindow?, screenAsleep: Bool, forceHidden: Bool) -> WindowVisibilitySnapshot {
        guard window != nil else {
            return WindowVisibilitySnapshot(
                hasWindow: false,
                windowVisible: true,
                isMiniaturized: false,
                occlusionVisible: true,
                appHidden: false,
                screenAsleep: false
            )
        }
        return WindowVisibilitySnapshot(
            hasWindow: true,
            windowVisible: !forceHidden && visible,
            isMiniaturized: miniaturized,
            occlusionVisible: !occluded,
            appHidden: appHidden,
            screenAsleep: screenAsleep
        )
    }
}

@MainActor
private func runObserverTests() {
    let window = makeHiddenWindow()
    let container = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 120))
    let observer = WindowVisibilityObserverView(frame: .zero)
    var events: [Bool] = []
    observer.onVisibilityChange = { events.append($0) }

    // Detached explicit refresh defaults to true.
    observer.refresh()
    check(events == [true], "detached observer refresh must default to true, got \(events)")
    events.removeAll()

    // Drive window state deterministically via snapshotProvider without showing any window.
    let fake = FakeWindowState()
    observer.snapshotProvider = { win, screenAsleep, forceHidden in
        fake.snapshot(for: win, screenAsleep: screenAsleep, forceHidden: forceHidden)
    }

    // Attaching resets stale detached lastReported=true, so hidden window emits false.
    container.addSubview(observer)
    window.contentView = container
    pumpRunLoop()
    check(events == [false], "initial attach to hidden window must emit false despite prior detached true, got \(events)")

    // Redundant notify with same state must deduplicate.
    WindowVisibilityMonitor.notifyWindowChanged(window)
    check(events == [false], "duplicate false notifications must be ignored, got \(events)")

    // Sleep/wake notifications stay paused while window is not shown.
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
    check(events == [false], "sleep/wake on hidden window must not spuriously emit true, got \(events)")

    // Transition false -> true -> duplicate true -> false (occluded) -> true -> false (minimized) -> true -> false (app hidden) -> true.
    fake.visible = true
    WindowVisibilityMonitor.notifyWindowChanged(window)
    check(events == [false, true], "notify with visible window must emit true, got \(events)")

    WindowVisibilityMonitor.notifyWindowChanged(window)
    check(events == [false, true], "duplicate true notification must deduplicate, got \(events)")

    fake.occluded = true
    NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
    check(events == [false, true, false], "occlusion must pause animation, got \(events)")

    fake.occluded = false
    NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
    check(events == [false, true, false, true], "clearing occlusion must resume animation, got \(events)")

    fake.miniaturized = true
    NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: window)
    check(events == [false, true, false, true, false], "miniaturize must pause animation, got \(events)")

    fake.miniaturized = false
    NotificationCenter.default.post(name: NSWindow.didDeminiaturizeNotification, object: window)
    check(events == [false, true, false, true, false, true], "deminiaturize must resume animation, got \(events)")

    fake.appHidden = true
    let app = NSApplication.shared
    NotificationCenter.default.post(name: NSApplication.didHideNotification, object: app)
    check(events == [false, true, false, true, false, true, false], "app hide must pause animation, got \(events)")

    fake.appHidden = false
    NotificationCenter.default.post(name: NSApplication.didUnhideNotification, object: app)
    check(events == [false, true, false, true, false, true, false, true], "app unhide must resume animation, got \(events)")

    // Sleep pauses, wake resumes while attached.
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
    check(events.last == false, "screensDidSleep must pause visible window, got \(events)")
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
    check(events.last == true, "screensDidWake must resume visible window, got \(events)")

    // Regression: wake missed while detached must not leave screenAsleep stuck at true after reattach.
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
    check(events.last == false, "screensDidSleep before detach must pause, got \(events)")
    events.removeAll()
    observer.removeFromSuperview()
    // Wake arrives while detached (no observers installed).
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
    pumpRunLoop()
    check(events == [true], "detaching from window must emit detached default true, got \(events)")
    events.removeAll()
    container.addSubview(observer)
    pumpRunLoop()
    check(events == [true], "reattaching after wake-while-detached must resume true (not stay asleep), got \(events)")

    // Regression: switching directly from sleeping window1 to visible window2 without nil stop.
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
    check(events == [true, false], "sleep before window switch must emit false, got \(events)")
    events.removeAll()
    let secondWindow = makeHiddenWindow()
    secondWindow.contentView = container
    pumpRunLoop()
    check(events == [true], "reattaching directly to a new window must clear screenAsleep and lastReported, got \(events)")

    // Regression: stale lastReported must not swallow identical state after stopObserving + reattach.
    events.removeAll()
    fake.visible = false
    WindowVisibilityMonitor.notifyWindowChanged(secondWindow)
    check(events == [false], "hiding secondWindow must emit false, got \(events)")
    events.removeAll()
    observer.stopObserving()
    // Ensure a stopped observer ignores notifications and teardown removal does not emit.
    WindowVisibilityMonitor.notifyWindowChanged(secondWindow)
    observer.removeFromSuperview()
    pumpRunLoop()
    check(events.isEmpty, "stopped observer must ignore notifications and removal, got \(events)")
    // Reattach to hidden window; stale false must not suppress the fresh false emit.
    container.addSubview(observer)
    pumpRunLoop()
    check(events == [false], "reattach to hidden window must emit fresh false (not stale), got \(events)")
    // Detached refresh defaults to true even when prior state was false; reattach to visible emits fresh true.
    events.removeAll()
    observer.stopObserving()
    observer.refresh()
    check(events == [true], "detached refresh after stopObserving must emit default true, got \(events)")
    events.removeAll()
    observer.removeFromSuperview()
    fake.visible = true
    container.addSubview(observer)
    pumpRunLoop()
    check(events == [true], "reattach to visible window must emit fresh true (not stale), got \(events)")
    // Also confirm natural detach (without stopObserving) emits detached default true and reattach resets.
    events.removeAll()
    fake.visible = false
    WindowVisibilityMonitor.notifyWindowChanged(secondWindow)
    check(events == [false], "hiding secondWindow again must emit false, got \(events)")
    events.removeAll()
    observer.removeFromSuperview()
    pumpRunLoop()
    check(events == [true], "natural detach without stopObserving must emit detached default true, got \(events)")
    events.removeAll()
    container.addSubview(observer)
    pumpRunLoop()
    check(events == [false], "reattach after natural detach must emit fresh false, got \(events)")

    // Transition back to visible, then ensure final hidden state via willCloseNotification before stop.
    fake.visible = true
    WindowVisibilityMonitor.notifyWindowChanged(secondWindow)
    check(events == [false, true], "re-showing secondWindow must emit true, got \(events)")
    NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: secondWindow)
    check(events == [false, true, false], "willClose must force hidden state, got \(events)")
    check(events.last == false, "final state before stop must be hidden (false)")

    // Capture events before stopObserving and confirm notifications after stop do not change it.
    let eventsBeforeStop = events
    observer.stopObserving()
    WindowVisibilityMonitor.notifyWindowChanged(secondWindow)
    NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: secondWindow)
    NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: secondWindow)
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
    pumpRunLoop()
    check(events == eventsBeforeStop, "stopped observer must not mutate events after notifications: before=\(eventsBeforeStop) after=\(events)")
    check(events.last == false, "final state after stop must remain hidden (false)")

    // Regression: stopObserving while screenAsleep=true followed by wake-while-stopped and direct reattach resumes.
    let thirdWindow = makeHiddenWindow()
    let thirdContainer = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 120))
    let sleepObserver = WindowVisibilityObserverView(frame: .zero)
    var sleepEvents: [Bool] = []
    sleepObserver.onVisibilityChange = { sleepEvents.append($0) }
    sleepObserver.snapshotProvider = observer.snapshotProvider
    thirdContainer.addSubview(sleepObserver)
    thirdWindow.contentView = thirdContainer
    pumpRunLoop()
    check(sleepEvents == [true], "thirdWindow starts visible, got \(sleepEvents)")
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
    check(sleepEvents == [true, false], "sleep pauses thirdWindow, got \(sleepEvents)")
    sleepObserver.stopObserving()
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
    // Detach and reattach via fresh container move to reset viewDidMoveToWindow cleanly.
    sleepEvents.removeAll()
    let fourthWindow = makeHiddenWindow()
    fourthWindow.contentView = thirdContainer
    pumpRunLoop()
    check(sleepEvents == [true], "reattaching after stopObserving + missed wake must resume true, got \(sleepEvents)")
    let sleepEventsBeforeStop = sleepEvents
    sleepObserver.stopObserving()
    WindowVisibilityMonitor.notifyWindowChanged(fourthWindow)
    check(sleepEvents == sleepEventsBeforeStop, "stopped sleepObserver must ignore further notifications")

    // Confirm real orderOut window snapshot remains hidden at the end (no window was ever shown).
    window.orderOut(nil)
    secondWindow.orderOut(nil)
    thirdWindow.orderOut(nil)
    fourthWindow.orderOut(nil)
    check(!WindowVisibilityMonitor.snapshot(for: window).isShowing, "final real window snapshot must be hidden")
}

MainActor.assumeIsolated {
    NSApplication.shared.setActivationPolicy(.prohibited)
    runSnapshotTests()
    runObserverTests()
    print("WindowVisibilityTests: all passed")
}
