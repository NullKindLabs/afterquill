import AppKit
import SwiftUI

/// Pure visibility snapshot for the main macOS window.
/// Defaults to visible when detached from a window (`hasWindow == false`) so headless renders,
/// previews, and tests without an `NSWindow` keep their normal appearance.
struct WindowVisibilitySnapshot: Equatable, Sendable {
    var hasWindow: Bool
    var windowVisible: Bool
    var isMiniaturized: Bool
    var occlusionVisible: Bool
    var appHidden: Bool
    var screenAsleep: Bool

    var isShowing: Bool {
        guard hasWindow else { return true }
        return windowVisible
            && !isMiniaturized
            && occlusionVisible
            && !appHidden
            && !screenAsleep
    }
}

private struct HewnWindowVisibleKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var hewnWindowVisible: Bool {
        get { self[HewnWindowVisibleKey.self] }
        set { self[HewnWindowVisibleKey.self] = newValue }
    }
}

enum WindowVisibilityMonitor {
    static let visibilityDidChangeNotification = Notification.Name("afterquill.windowVisibilityDidChange")

    @MainActor
    static func notifyWindowChanged(_ window: NSWindow) {
        NotificationCenter.default.post(name: visibilityDidChangeNotification, object: window)
    }

    @MainActor
    static func snapshot(
        for window: NSWindow?,
        appHidden: Bool = NSApp?.isHidden ?? false,
        screenAsleep: Bool = false,
        forceHidden: Bool = false
    ) -> WindowVisibilitySnapshot {
        guard let window else {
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
            windowVisible: !forceHidden && window.isVisible,
            isMiniaturized: window.isMiniaturized,
            occlusionVisible: window.occlusionState.contains(.visible),
            appHidden: appHidden,
            screenAsleep: screenAsleep
        )
    }
}

private final class ObserverTokenBag: @unchecked Sendable {
    private let lock = NSLock()
    private var defaultTokens: [NSObjectProtocol] = []
    private var workspaceTokens: [NSObjectProtocol] = []

    func store(defaultCenter: [NSObjectProtocol], workspaceCenter: [NSObjectProtocol]) {
        removeAll()
        lock.lock()
        defaultTokens = defaultCenter
        workspaceTokens = workspaceCenter
        lock.unlock()
    }

    func removeAll() {
        lock.lock()
        let defaults = defaultTokens
        let workspace = workspaceTokens
        defaultTokens.removeAll()
        workspaceTokens.removeAll()
        lock.unlock()
        for token in defaults {
            NotificationCenter.default.removeObserver(token)
        }
        for token in workspace {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
    }

    deinit {
        removeAll()
    }
}

@MainActor
final class WindowVisibilityObserverView: NSView {
    var onVisibilityChange: ((Bool) -> Void)?
    var snapshotProvider: @MainActor (NSWindow?, Bool, Bool) -> WindowVisibilitySnapshot = { window, screenAsleep, forceHidden in
        WindowVisibilityMonitor.snapshot(
            for: window,
            screenAsleep: screenAsleep,
            forceHidden: forceHidden
        )
    }
    private weak var observedWindow: NSWindow?
    private var screenAsleep = false
    private var lastReported: Bool?
    private var observationGeneration: UInt64 = 0
    private let tokens = ObserverTokenBag()

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard observedWindow !== window else { return }
        resetObservation()
        observedWindow = window

        let generation = observationGeneration
        guard let window else {
            // Detached views (no NSWindow) default to visible; defer so teardown/reparenting
            // never mutates SwiftUI @State inline, and reparenting cancels this emit.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.observationGeneration == generation, self.observedWindow == nil else { return }
                self.refresh()
            }
            return
        }

        let center = NotificationCenter.default
        let workspace = NSWorkspace.shared.notificationCenter

        let refreshHandler: @Sendable (Notification) -> Void = { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                guard let self, let window, self.observedWindow === window else { return }
                self.refresh()
            }
        }
        let closeHandler: @Sendable (Notification) -> Void = { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                guard let self, let window, self.observedWindow === window else { return }
                self.refresh(forceHidden: true)
            }
        }
        let sleepHandler: @Sendable (Notification) -> Void = { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                guard let self, let window, self.observedWindow === window else { return }
                self.screenAsleep = true
                self.refresh()
            }
        }
        let wakeHandler: @Sendable (Notification) -> Void = { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                guard let self, let window, self.observedWindow === window else { return }
                self.screenAsleep = false
                self.refresh()
            }
        }

        var defaultTokens: [NSObjectProtocol] = []
        let windowNames: [Notification.Name] = [
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.didBecomeKeyNotification,
            NSWindow.didBecomeMainNotification,
            NSWindow.didExposeNotification,
            WindowVisibilityMonitor.visibilityDidChangeNotification
        ]
        for name in windowNames {
            defaultTokens.append(center.addObserver(forName: name, object: window, queue: .main, using: refreshHandler))
        }
        defaultTokens.append(
            center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main, using: closeHandler)
        )
        if let app = NSApp {
            defaultTokens.append(
                center.addObserver(forName: NSApplication.didHideNotification, object: app, queue: .main, using: refreshHandler)
            )
            defaultTokens.append(
                center.addObserver(forName: NSApplication.didUnhideNotification, object: app, queue: .main, using: refreshHandler)
            )
        }
        defaultTokens.append(
            center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main, using: refreshHandler)
        )

        let workspaceTokens: [NSObjectProtocol] = [
            workspace.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main, using: sleepHandler),
            workspace.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main, using: wakeHandler),
            workspace.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main, using: refreshHandler)
        ]

        tokens.store(defaultCenter: defaultTokens, workspaceCenter: workspaceTokens)

        // Defer the initial emit so attaching inside a SwiftUI update never mutates @State inline.
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, self.observationGeneration == generation, let window, self.observedWindow === window else { return }
            self.refresh()
        }
    }

    func stopObserving() {
        resetObservation()
    }

    private func resetObservation() {
        observationGeneration &+= 1
        tokens.removeAll()
        observedWindow = nil
        screenAsleep = false
        lastReported = nil
    }

    func refresh(forceHidden: Bool = false) {
        let showing = snapshotProvider(observedWindow, screenAsleep, forceHidden).isShowing
        guard lastReported != showing else { return }
        lastReported = showing
        onVisibilityChange?(showing)
    }
}

private struct WindowVisibilityProbe: NSViewRepresentable {
    let onVisibilityChange: (Bool) -> Void

    func makeNSView(context: Context) -> WindowVisibilityObserverView {
        let view = WindowVisibilityObserverView(frame: .zero)
        view.onVisibilityChange = onVisibilityChange
        return view
    }

    func updateNSView(_ nsView: WindowVisibilityObserverView, context: Context) {
        nsView.onVisibilityChange = onVisibilityChange
    }

    static func dismantleNSView(_ nsView: WindowVisibilityObserverView, coordinator: ()) {
        nsView.stopObserving()
    }
}

private struct WindowVisibilityModifier: ViewModifier {
    @State private var windowVisible = true

    func body(content: Content) -> some View {
        content
            .environment(\.hewnWindowVisible, windowVisible)
            .background(
                WindowVisibilityProbe { showing in
                    if windowVisible != showing {
                        windowVisible = showing
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            )
    }
}

extension View {
    func trackWindowVisibility() -> some View {
        modifier(WindowVisibilityModifier())
    }
}
