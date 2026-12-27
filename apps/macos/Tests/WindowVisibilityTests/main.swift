import AppKit
import Foundation

private func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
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
}

@MainActor
private func runObserverTests() {
    let window = NSWindow(
        contentRect: NSRect(x: 100, y: 100, width: 200, height: 120),
        styleMask: [.titled, .miniaturizable, .closable],
        backing: .buffered,
        defer: false
    )
    window.isReleasedWhenClosed = false
    let container = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 120))
    let observer = WindowVisibilityObserverView(frame: .zero)
    var events: [Bool] = []
    observer.onVisibilityChange = { events.append($0) }

    container.addSubview(observer)
    window.contentView = container

    // Pump async initial emit.
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    check(events == [false], "unshown window should report false once, got \(events)")

    // Redundant notify with same state must deduplicate.
    WindowVisibilityMonitor.notifyWindowChanged(window)
    check(events == [false], "duplicate false notifications must be ignored, got \(events)")

    // Sleep/wake notifications stay paused while window is not shown.
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
    check(events == [false], "sleep/wake on hidden window must not spuriously emit true, got \(events)")

    // willClose forces hidden even if called before AppKit clears isVisible.
    observer.refresh(forceHidden: true)
    check(events == [false], "forced hidden while already false must deduplicate, got \(events)")

    // Direct snapshot reflects orderOut / orderFront state even on a locked/occluded display.
    window.orderFrontRegardless()
    let frontSnap = WindowVisibilityMonitor.snapshot(for: window)
    check(frontSnap.windowVisible && !frontSnap.isMiniaturized, "orderFront window must have windowVisible=true")
    window.orderOut(nil)
    let outSnap = WindowVisibilityMonitor.snapshot(for: window)
    check(!outSnap.windowVisible && !outSnap.isShowing, "orderOut window must have isShowing=false")

    // Stopping observer detaches cleanly and ignores further notifications.
    observer.stopObserving()
    WindowVisibilityMonitor.notifyWindowChanged(window)
    check(events == [false], "stopped observer must not receive notifications, got \(events)")
}

MainActor.assumeIsolated {
    runSnapshotTests()
    runObserverTests()
    print("WindowVisibilityTests: all passed")
}
