import AppKit
import SwiftUI

@main
struct HewnMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    static let mainWindowID = "main"

    var body: some Scene {
        // Keep WindowGroup so SwiftUI does not apply single-instance Window scene termination on
        // close/orderOut; AppDelegate reuses the single main window and opts out of last-window quit.
        WindowGroup("Afterquill", id: Self.mainWindowID) {
            RootView(state: delegate.state, updates: delegate.updates)
                .frame(minWidth: 820, minHeight: 580)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1020, height: 700)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    delegate.openSettings()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
        }
    }
}

private final class WeakWindowDelegate: @unchecked Sendable {
    private let lock = NSLock()
    private weak var storage: AnyObject?

    init(_ delegate: (any NSWindowDelegate)?) {
        storage = delegate
    }

    func delegate() -> (any NSWindowDelegate)? {
        lock.lock()
        defer { lock.unlock() }
        return storage as? any NSWindowDelegate
    }

    func responds(to selector: Selector) -> Bool {
        lock.lock()
        let target = storage as? NSObject
        lock.unlock()
        return target?.responds(to: selector) ?? false
    }

    func forwardingTarget(for selector: Selector) -> Any? {
        lock.lock()
        let target = storage as? NSObject
        lock.unlock()
        guard let target, target.responds(to: selector) else { return nil }
        return target
    }
}

/// Preserves SwiftUI's internal NSWindowDelegate while intercepting close and fullscreen failure
/// callbacks on the main window.
@MainActor
private final class MainWindowDelegateProxy: NSObject, NSWindowDelegate {
    enum FullScreenFailure {
        case enter
        case exit
    }

    private nonisolated let forwarded: WeakWindowDelegate
    private let shouldCloseHandler: @MainActor (NSWindow) -> Bool
    private let fullScreenFailureHandler: @MainActor (NSWindow, FullScreenFailure) -> Void

    init(
        forwarding original: (any NSWindowDelegate)?,
        shouldClose: @escaping @MainActor (NSWindow) -> Bool,
        onFullScreenFailure: @escaping @MainActor (NSWindow, FullScreenFailure) -> Void
    ) {
        self.forwarded = WeakWindowDelegate(original)
        self.shouldCloseHandler = shouldClose
        self.fullScreenFailureHandler = onFullScreenFailure
        super.init()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if shouldCloseHandler(sender) {
            if let original = forwarded.delegate(),
               original.responds(to: #selector(NSWindowDelegate.windowShouldClose(_:))) {
                return original.windowShouldClose?(sender) ?? true
            }
            return true
        }
        return false
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        fullScreenFailureHandler(window, .enter)
        if let original = forwarded.delegate(),
           original.responds(to: #selector(NSWindowDelegate.windowDidFailToEnterFullScreen(_:))) {
            original.windowDidFailToEnterFullScreen?(window)
        }
    }

    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        fullScreenFailureHandler(window, .exit)
        if let original = forwarded.delegate(),
           original.responds(to: #selector(NSWindowDelegate.windowDidFailToExitFullScreen(_:))) {
            original.windowDidFailToExitFullScreen?(window)
        }
    }

    nonisolated override func responds(to aSelector: Selector!) -> Bool {
        if super.responds(to: aSelector) {
            return true
        }
        guard let aSelector else { return false }
        return forwarded.responds(to: aSelector)
    }

    nonisolated override func forwardingTarget(for aSelector: Selector!) -> Any? {
        guard let aSelector,
              !super.responds(to: aSelector),
              let target = forwarded.forwardingTarget(for: aSelector) else {
            return super.forwardingTarget(for: aSelector)
        }
        return target
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let state = AppState()
    lazy var updates = UpdateController(
        isAppBusy: { [weak self] in
            self?.state.hasActiveWorkForUpdate ?? true
        },
        engageInstallInterlock: { [weak self] in
            self?.state.engageInstallRestartInterlock() ?? false
        },
        releaseInstallInterlock: { [weak self] in
            self?.state.releaseInstallRestartInterlock()
        }
    )
    private var overlayController: OverlayPanelController?
    private var statusItem: NSStatusItem?
    private var dictateMenuItem: NSMenuItem?
    private var reviewMenuItem: NSMenuItem?
    private var openItem: NSMenuItem?
    private weak var mainWindow: NSWindow?
    private var mainWindowDelegateProxy: MainWindowDelegateProxy?
    private var lifecycle = MainWindowLifecycle(mainWindowID: HewnMacApp.mainWindowID)

    override init() {
        super.init()
        // Run before SwiftUI evaluates RootView so @AppStorage reads migrated defaults on frame 1.
        AppearanceDefaultsMigration.migrateIfNeeded(
            in: .standard,
            legacyAccent: state.appSettings.accent,
            settingsReadFailed: state.settingsReadFailed
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)

        overlayController = OverlayPanelController(state: state)
        state.onOverlayChanged = { [weak self] visible in
            self?.overlayController?.setVisible(visible)
        }
        state.onRecordingChanged = { [weak self] recording in
            self?.updateRecordingPresentation(recording: recording)
        }
        state.onAppearanceChanged = { [weak self] appearance in
            self?.applyAppearance(appearance)
        }
        state.onShowMainWindow = { [weak self] in
            self?.showMainWindow()
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWindowDidBecomeMain(_:)),
            name: NSWindow.didBecomeMainNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWindowWillEnterFullScreen(_:)),
            name: NSWindow.willEnterFullScreenNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWindowDidEnterFullScreen(_:)),
            name: NSWindow.didEnterFullScreenNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWindowWillExitFullScreen(_:)),
            name: NSWindow.willExitFullScreenNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWindowDidExitFullScreen(_:)),
            name: NSWindow.didExitFullScreenNotification,
            object: nil
        )

        setupTrayIcon()
        updateRecordingPresentation(recording: state.isRecording)
        applyAppearance(state.effectiveNSAppearance)
        state.refreshIndicatorVisibility()
        updates.start()

        DispatchQueue.main.async { [weak self] in
            self?.configureMainWindow()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        lifecycle.shouldTerminateAfterLastWindowClosed
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let foundExisting = showMainWindow()
        switch lifecycle.decideReopen(hasExistingMainWindow: foundExisting) {
        case .reusedExisting, .alreadyReopening, .suppressDuringTermination:
            return false
        case .recreateScene(let token):
            DispatchQueue.main.async { [weak self] in
                self?.finishReopenCheck(token: token)
            }
            return true
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        updates.prepareForTermination()
    }

    func applicationWillTerminate(_ notification: Notification) {
        lifecycle.markTerminating()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didBecomeMainNotification, object: nil)
        center.removeObserver(self, name: NSWindow.willEnterFullScreenNotification, object: nil)
        center.removeObserver(self, name: NSWindow.didEnterFullScreenNotification, object: nil)
        center.removeObserver(self, name: NSWindow.willExitFullScreenNotification, object: nil)
        center.removeObserver(self, name: NSWindow.didExitFullScreenNotification, object: nil)
        updates.stop()
        state.shutdown()
    }

    @objc private func handleWindowDidBecomeMain(_ notification: Notification) {
        guard mainWindow == nil, let window = notification.object as? NSWindow else { return }
        let descriptor = Self.descriptor(for: window)
        guard MainWindowLifecycle.selectMainWindowIndex(
            in: [descriptor],
            trackedID: nil,
            preferredID: HewnMacApp.mainWindowID
        ) == 0 else {
            return
        }
        configureMainWindowIfNeeded(window)
    }

    @objc private func handleWindowWillEnterFullScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, mainWindow === window else { return }
        lifecycle.windowWillEnterFullScreen(windowID: ObjectIdentifier(window))
    }

    @objc private func handleWindowDidEnterFullScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, mainWindow === window else { return }
        scheduleDeferredHide(
            window,
            token: lifecycle.windowDidEnterFullScreen(windowID: ObjectIdentifier(window))
        )
    }

    @objc private func handleWindowWillExitFullScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, mainWindow === window else { return }
        lifecycle.windowWillExitFullScreen(windowID: ObjectIdentifier(window))
    }

    @objc private func handleWindowDidExitFullScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, mainWindow === window else { return }
        scheduleDeferredHide(
            window,
            token: lifecycle.windowDidExitFullScreen(
                windowID: ObjectIdentifier(window),
                isFullScreen: window.styleMask.contains(.fullScreen)
            )
        )
    }

    private func handleFullScreenFailure(_ window: NSWindow, kind: MainWindowDelegateProxy.FullScreenFailure) {
        guard mainWindow === window else { return }
        let isFullScreen = window.styleMask.contains(.fullScreen)
        switch kind {
        case .enter:
            scheduleDeferredHide(
                window,
                token: lifecycle.windowDidFailToEnterFullScreen(
                    windowID: ObjectIdentifier(window),
                    isFullScreen: isFullScreen
                )
            )
        case .exit:
            lifecycle.windowDidFailToExitFullScreen(
                windowID: ObjectIdentifier(window),
                isFullScreen: isFullScreen
            )
        }
    }

    private func scheduleDeferredHide(_ window: NSWindow, token: UInt64?) {
        guard let token else { return }
        // Defer visibility/fullscreen mutations until AppKit finishes unwinding the current
        // close or notification callback; requestShow/markTerminating cancels stale hides.
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window else { return }
            self.performDeferredHide(window, token: token)
        }
    }

    private func handleWindowShouldClose(_ sender: NSWindow) -> Bool {
        guard mainWindow === sender else { return true }
        switch lifecycle.requestClose(
            windowID: ObjectIdentifier(sender),
            isFullScreen: sender.styleMask.contains(.fullScreen)
        ) {
        case .deferHide(let token):
            scheduleDeferredHide(sender, token: token)
            return false
        case .alreadyPendingHide:
            return false
        case .forwardClose:
            return true
        }
    }

    private func performDeferredHide(_ sender: NSWindow, token: UInt64) {
        guard mainWindow === sender else { return }
        switch lifecycle.resolveDeferredHide(
            token: token,
            windowID: ObjectIdentifier(sender),
            isFullScreen: sender.styleMask.contains(.fullScreen)
        ) {
        case .hideNow:
            sender.orderOut(nil)
            WindowVisibilityMonitor.notifyWindowChanged(sender)
        case .exitFullScreen:
            sender.toggleFullScreen(nil)
        case .waitForFullScreenExit, .ignore:
            break
        }
    }

    private func finishReopenCheck(token: UInt64) {
        configureMainWindow()
        lifecycle.finishReopenAttempt(token: token)
    }

    private func applyAppearance(_ appearance: NSAppearance?) {
        NSApp.appearance = appearance
        mainWindow?.appearance = appearance
        mainWindow?.contentView?.needsDisplay = true
        overlayController?.updateAppearance(appearance)
    }

    private static func descriptor(for window: NSWindow) -> MainWindowDescriptor {
        MainWindowDescriptor(
            objectID: ObjectIdentifier(window),
            identifier: window.identifier?.rawValue,
            isPanel: window is NSPanel,
            isNormalLevel: window.level == .normal,
            isTitled: window.styleMask.contains(.titled),
            isSheet: window.sheetParent != nil,
            isVisible: window.isVisible,
            isMiniaturized: window.isMiniaturized
        )
    }

    private func findMainWindow() -> NSWindow? {
        let windows = NSApp.windows
        let descriptors = windows.map(Self.descriptor(for:))
        guard let index = MainWindowLifecycle.selectMainWindowIndex(
            in: descriptors,
            trackedID: mainWindow.map(ObjectIdentifier.init),
            preferredID: HewnMacApp.mainWindowID
        ) else {
            return nil
        }
        return windows[index]
    }

    private func configureMainWindow() {
        guard mainWindow == nil, let window = findMainWindow() else { return }
        configureMainWindowIfNeeded(window)
        window.makeKeyAndOrderFront(nil)
        WindowVisibilityMonitor.notifyWindowChanged(window)
    }

    private func installWindowDelegateProxy(on window: NSWindow) {
        if let existingProxy = window.delegate as? MainWindowDelegateProxy {
            mainWindowDelegateProxy = existingProxy
            return
        }
        let original = window.delegate
        let proxy = MainWindowDelegateProxy(
            forwarding: original,
            shouldClose: { [weak self] sender in
                guard let self else { return true }
                return self.handleWindowShouldClose(sender)
            },
            onFullScreenFailure: { [weak self] window, kind in
                self?.handleFullScreenFailure(window, kind: kind)
            }
        )
        mainWindowDelegateProxy = proxy
        window.delegate = proxy
    }

    private func configureMainWindowIfNeeded(_ window: NSWindow) {
        guard mainWindow !== window else { return }
        mainWindow = window
        let shouldCenter = lifecycle.registerMainWindow(
            ObjectIdentifier(window),
            isFullScreen: window.styleMask.contains(.fullScreen)
        )
        installWindowDelegateProxy(on: window)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.styleMask.insert(.fullSizeContentView)
        window.isMovableByWindowBackground = true
        window.appearance = state.effectiveNSAppearance
        if shouldCenter {
            window.center()
        }
    }

    @discardableResult
    private func showMainWindow() -> Bool {
        _ = lifecycle.requestShow()
        guard let window = findMainWindow() else {
            NSApp.activate(ignoringOtherApps: true)
            return false
        }
        configureMainWindowIfNeeded(window)
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
        WindowVisibilityMonitor.notifyWindowChanged(window)
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    private func setupTrayIcon() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            let img = makeTemplateIcon(size: NSSize(width: 18, height: 18))
            img.isTemplate = true
            button.image = img
            button.imagePosition = .imageLeft
            button.toolTip = "Afterquill — Local Dictation"
        }

        let menu = NSMenu()
        let dictateItem = NSMenuItem(title: "Start / Stop Dictation", action: #selector(toggleDictation), keyEquivalent: "")
        dictateItem.target = self
        menu.addItem(dictateItem)
        dictateMenuItem = dictateItem

        let openItem = NSMenuItem(title: "Open Afterquill", action: #selector(openHewn), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)
        self.openItem = openItem

        let historyItem = NSMenuItem(title: "Open History", action: #selector(openHistory), keyEquivalent: "")
        historyItem.target = self
        menu.addItem(historyItem)

        let reviewItem = NSMenuItem(title: "Open Review", action: #selector(openReview), keyEquivalent: "")
        reviewItem.target = self
        menu.addItem(reviewItem)
        self.reviewMenuItem = reviewItem

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "Quit Afterquill", action: #selector(quitHewn), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
        statusItem = item
    }

    private func updateRecordingPresentation(recording: Bool) {
        guard let button = statusItem?.button else { return }
        if recording {
            let title = state.isHandsFreeRecording ? " ●●" : " ●"
            button.attributedTitle = NSAttributedString(
                string: title,
                attributes: [
                    .foregroundColor: NSColor.systemRed,
                    .font: NSFont.systemFont(ofSize: 9, weight: .bold),
                ]
            )
            button.toolTip = state.isHandsFreeRecording
                ? "Afterquill — Recording hands-free"
                : "Afterquill — Recording"
        } else {
            button.attributedTitle = NSAttributedString(string: "")
            button.toolTip = "Afterquill — Local Dictation"
        }
        dictateMenuItem?.title = recording ? "Stop Dictation & Transcribe" : "Start Dictation"
    }

    @objc private func toggleDictation() {
        state.startDictation(triggerMode: "toggle")
    }

    @objc func openSettings() {
        state.applyMenuCommand(.openSettings)
        showMainWindow()
    }

    @objc private func openHewn() {
        showMainWindow()
    }

    @objc private func openHistory() {
        state.applyMenuCommand(.openHistory)
        showMainWindow()
    }

    @objc private func openReview() {
        state.applyMenuCommand(.openReview)
        showMainWindow()
    }

    @objc private func quitHewn() {
        NSApp.terminate(nil)
    }

    private func makeTemplateIcon(size: NSSize) -> NSImage {
        let image = NSImage(size: size)
        image.lockFocus()
        if let ctx = NSGraphicsContext.current?.cgContext {
            ctx.translateBy(x: 0, y: size.height)
            ctx.scaleBy(x: 1, y: -1)
            let rect = CGRect(origin: .zero, size: size).insetBy(dx: 0.4, dy: 1.4)
            ctx.addPath(AfterquillMark.artPath(in: rect).cgPath)
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.fillPath(using: .evenOdd)
            ctx.addPath(AfterquillMark.dotPath(in: rect).cgPath)
            ctx.fillPath()
        }
        image.unlockFocus()
        return image
    }
}

struct RootView: View {
    @AppStorage(StudioTheme.key) private var raw = ""
    @AppStorage(StudioTheme.overrideKey) private var custom = false
    @AppStorage(LogoFinish.key) private var logo = LogoFinish.standard
    private var theme: StudioTheme { .resolve(raw) }

    private func refreshIcon() {
        if !logo.applyToDock(theme.iconPalette) {
            NSLog("Afterquill: failed to render runtime Dock icon (%@)", logo.rawValue)
        }
    }

    @ObservedObject var state: AppState
    @ObservedObject var updates: UpdateController

    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var focusedDestination: SidebarDestination?

    var body: some View {
        let isDark = (state.effectiveColorScheme ?? colorScheme) == .dark
        ZStack(alignment: .bottomTrailing) {
            if state.destination == .setup {
                SetupView(state: state)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(HewnPalette.contentBackground(isDark: isDark).ignoresSafeArea())
            } else {
                HStack(spacing: 0) {
                    sidebar
                    Divider()
                        .overlay(isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.08))
                    detailContent
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background {
                            theme.base(isDark).overlay(theme.background(isDark))
                        }
                }
            }

            if let toast = state.toast {
                // Setup keeps its Continue button bottom-trailing, so its toasts sit at the top.
                let inSetup = state.destination == .setup
                toastView(toast, isDark: isDark)
                    .padding(20)
                    .padding(.top, inSetup ? 40 : 0)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: inSetup ? .topTrailing : .bottomTrailing)
                    .allowsHitTesting(false)
                    .transition(.move(edge: inSetup ? .top : .bottom).combined(with: .opacity))
            }
        }
        .buttonStyle(GlassButtonStyle())
        .glassTracking()
        .trackWindowVisibility()
        .background(Color.clear)
        .ignoresSafeArea(.container, edges: .top)
        .environment(
            \.hewnAccent,
            StudioInk(
                theme: theme,
                override: StudioTheme.resolvedAccentOverride(
                    storedTheme: raw,
                    useOverride: custom,
                    accent: state.appSettings.accent
                )
            )
        )
        .onAppear { refreshIcon() }
        .onChange(of: logo) { _ in refreshIcon() }
        .onChange(of: theme) { _ in refreshIcon() }
        .environment(\.hewnReduceMotion, state.effectiveReduceMotion)
        .preferredColorScheme(state.effectiveColorScheme)
        .animation(state.effectiveReduceMotion ? nil : .easeOut(duration: 0.18), value: state.toast)
    }

    private var sidebar: some View {
        let sections = SidebarLayoutModel.mainSections(hasActiveSession: state.activeSession != nil)
        return VStack(alignment: .leading, spacing: 0) {
            // Clears native macOS traffic lights cleanly.
            Spacer().frame(height: 30)

            Button {
                state.selectBrandHome()
            } label: {
                HStack(spacing: 9) {
                    BrandMark(size: 24, finish: logo, palette: theme.iconPalette)
                    Text("Afterquill")
                        .font(.system(size: 15, weight: .semibold))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
            .buttonStyle(QuillControlStyle())
            .padding(.bottom, 12)

            GeometryReader { proxy in
                ScrollViewReader { scrollProxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(sections.enumerated()), id: \.offset) { index, section in
                                if let heading = section.heading {
                                    Text(heading)
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .tracking(0.8)
                                        .quietInk()
                                        .padding(.horizontal, 10)
                                        .padding(.top, index == 0 ? 4 : 16)
                                        .padding(.bottom, 4)
                                        .allowsHitTesting(false)
                                        .accessibilityAddTraits(.isHeader)
                                }
                                ForEach(section.destinations) { target in
                                    navButton(target)
                                }
                            }
                            Spacer(minLength: 16)
                            navButton(SidebarLayoutModel.footerDestination)
                        }
                        .frame(minHeight: proxy.size.height, alignment: .top)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Navigation")
                    .onChange(of: focusedDestination) { target in
                        guard let target else { return }
                        withAnimation(state.effectiveReduceMotion ? nil : .easeOut(duration: 0.16)) {
                            scrollProxy.scrollTo(target, anchor: .center)
                        }
                    }
                }
            }

            UpdateSidebarFooter(
                updates: updates,
                isAppWorkBusy: state.hasActiveWorkForUpdate,
                modelReady: state.speechModelInstalled != nil
            )
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .padding(.bottom, 14)
        }
        .padding(.horizontal, 10)
        .frame(width: 210)
        .background(
            ZStack {
                VisualEffectView(
                    material: .sidebar,
                    blendingMode: .behindWindow,
                    state: .active,
                    appearance: state.effectiveNSAppearance
                )
                theme.base((state.effectiveColorScheme ?? colorScheme) == .dark).opacity(0.89)
            }
            .ignoresSafeArea()
        )
        .onChange(of: state.activeSession != nil) { hasActiveSession in
            if !hasActiveSession && focusedDestination == .review {
                focusedDestination = nil
            }
        }
    }

    private func navButton(_ target: SidebarDestination) -> some View {
        let selected = state.isDestinationSelected(target)
        let focused = focusedDestination == target
        return Button {
            state.selectDestination(target)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: target.systemImage)
                    .font(.system(size: 13))
                    .frame(width: 18)
                    .accessibilityHidden(true)
                Text(target.title)
                    .font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background { if selected { GlassLens() } }
            .overlay {
                if focused {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: 2)
                        .padding(1)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(QuillControlStyle())
        .id(target)
        .focused($focusedDestination, equals: target)
        .onMoveCommand { direction in
            moveNavigationFocus(from: target, direction: direction)
        }
        .accessibilityLabel(target.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func moveNavigationFocus(from target: SidebarDestination, direction: MoveCommandDirection) {
        let rows = SidebarLayoutModel.allVisibleDestinations(
            hasActiveSession: state.activeSession != nil
        )
        guard let index = rows.firstIndex(of: target) else { return }
        let delta: Int
        switch direction {
        case .up: delta = -1
        case .down: delta = 1
        default: return
        }
        let nextIndex = min(max(index + delta, 0), rows.count - 1)
        let next = rows[nextIndex]
        focusedDestination = next
        state.selectDestination(next)
    }

    @ViewBuilder
    private var detailContent: some View {
        if let err = state.bootstrapError {
            VStack(spacing: 12) {
                Text("Could not start Afterquill runtime")
                    .font(.system(size: 18, weight: .semibold))
                Text(err).quietInk()
            }
            .padding(32)
        } else {
            switch state.destination {
            case .dictation:
                DictationView(state: state)
            case .history:
                HistoryView(state: state)
            case .languages, .models, .appearance, .privacy:
                SettingsView(state: state)
            case .review:
                ReviewView(state: state)
            case .setup:
                SetupView(state: state)
            }
        }
    }

    private func toastView(_ toast: ToastMessage, isDark: Bool) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(toast.headline)
                    .font(.system(size: 12.5, weight: .semibold))
                if let detail = toast.detail {
                    Text(detail)
                        .font(.system(size: 11.5))
                        .quietInk()
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(HewnPalette.cardBackground(isDark: isDark))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(HewnPalette.cardBorder(isDark: isDark), lineWidth: 0.8)
        )
        .shadow(color: .black.opacity(isDark ? 0.40 : 0.14), radius: 14, y: 6)
        .frame(maxWidth: 360)
    }
}
