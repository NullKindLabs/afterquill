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
            RootView(state: delegate.state)
                .frame(minWidth: 820, minHeight: 580)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1020, height: 700)
        .commands {
            CommandGroup(replacing: .newItem) {}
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

/// Preserves SwiftUI's internal NSWindowDelegate while intercepting close on the main window.
@MainActor
private final class MainWindowDelegateProxy: NSObject, NSWindowDelegate {
    private nonisolated let forwarded: WeakWindowDelegate
    private let shouldCloseHandler: @MainActor (NSWindow) -> Bool

    init(
        forwarding original: (any NSWindowDelegate)?,
        shouldClose: @escaping @MainActor (NSWindow) -> Bool
    ) {
        self.forwarded = WeakWindowDelegate(original)
        self.shouldCloseHandler = shouldClose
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
    private var overlayController: OverlayPanelController?
    private var statusItem: NSStatusItem?
    private var dictateMenuItem: NSMenuItem?
    private var reviewMenuItem: NSMenuItem?
    private var openItem: NSMenuItem?
    private weak var mainWindow: NSWindow?
    private var mainWindowDelegateProxy: MainWindowDelegateProxy?
    private var lifecycle = MainWindowLifecycle(mainWindowID: HewnMacApp.mainWindowID)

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

        setupTrayIcon()
        updateRecordingPresentation(recording: state.isRecording)
        applyAppearance(state.effectiveNSAppearance)
        state.refreshIndicatorVisibility()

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

    func applicationWillTerminate(_ notification: Notification) {
        lifecycle.markTerminating()
        NotificationCenter.default.removeObserver(
            self,
            name: NSWindow.didBecomeMainNotification,
            object: nil
        )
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

    private func handleWindowShouldClose(_ sender: NSWindow) -> Bool {
        guard mainWindow === sender else { return true }
        switch lifecycle.requestClose(windowID: ObjectIdentifier(sender)) {
        case .hideAndPreventClose(let token):
            // Defer orderOut until AppKit finishes unwinding the close action so window visibility
            // is not mutated mid-close; requestShow/markTerminating cancels stale hides.
            DispatchQueue.main.async { [weak self, weak sender] in
                guard let self, let sender else { return }
                self.performDeferredHide(sender, token: token)
            }
            return false
        case .alreadyPendingHide:
            return false
        case .forwardClose:
            return true
        }
    }

    private func performDeferredHide(_ sender: NSWindow, token: UInt64) {
        guard mainWindow === sender else { return }
        guard lifecycle.consumePendingHide(token: token, windowID: ObjectIdentifier(sender)) else { return }
        sender.orderOut(nil)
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
    }

    private func installWindowDelegateProxy(on window: NSWindow) {
        if let existingProxy = window.delegate as? MainWindowDelegateProxy {
            mainWindowDelegateProxy = existingProxy
            return
        }
        let original: (any NSWindowDelegate)?
        if let existing = window.delegate, !(existing is AppDelegate) {
            original = existing
        } else {
            original = nil
        }
        let proxy = MainWindowDelegateProxy(forwarding: original) { [weak self] sender in
            guard let self else { return true }
            return self.handleWindowShouldClose(sender)
        }
        mainWindowDelegateProxy = proxy
        window.delegate = proxy
    }

    private func configureMainWindowIfNeeded(_ window: NSWindow) {
        guard mainWindow !== window else { return }
        mainWindow = window
        let shouldCenter = lifecycle.registerMainWindow(ObjectIdentifier(window))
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

    @objc private func openHewn() {
        showMainWindow()
    }

    @objc private func openHistory() {
        state.destination = .history
        showMainWindow()
    }

    @objc private func openReview() {
        state.destination = .review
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

    @Environment(\.colorScheme) private var colorScheme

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
        .background(Color.clear)
        .ignoresSafeArea(.container, edges: .top)
        .environment(\.hewnAccent, StudioInk(theme: theme, override: custom || raw.isEmpty ? state.appSettings.accent : nil))
        .onAppear { refreshIcon() }
        .onChange(of: logo) { _ in refreshIcon() }
        .onChange(of: theme) { _ in refreshIcon() }
        .environment(\.hewnReduceMotion, state.effectiveReduceMotion)
        .preferredColorScheme(state.effectiveColorScheme)
        .animation(state.effectiveReduceMotion ? nil : .easeOut(duration: 0.18), value: state.toast)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Clears native macOS traffic lights cleanly.
            Spacer().frame(height: 30)

            Button {
                state.destination = .dictation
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
            .padding(.bottom, 10)

            navButton(.dictation, title: "Dictation", icon: "waveform")
            navButton(.history, title: "History", icon: "clock.arrow.circlepath")
            navButton(.languages, title: "Languages", icon: "globe")
            navButton(.models, title: "Local models", icon: "shippingbox")
            navButton(.settings, title: "Settings", icon: "gearshape")

            if state.activeSession != nil {
                navButton(.review, title: "Review", icon: "doc.text.magnifyingglass")
            }

            Spacer()

            navButton(.setup, title: "Setup", icon: "sparkles")

            HStack(spacing: 6) {
                Circle()
                    .fill(state.speechModelInstalled != nil ? Color(red: 0.30, green: 0.80, blue: 0.58) : Color(red: 0.94, green: 0.68, blue: 0.24))
                    .frame(width: 7, height: 7)
                Text(state.speechModelInstalled != nil ? "Offline ready" : "Model needed")
                    .font(.system(size: 11.5))
                    .quietInk()
            }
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
    }

    private func navButton(_ target: SidebarDestination, title: String, icon: String) -> some View {
        let selected: Bool = {
            if target == .languages { return state.destination == .settings && state.settingsTab == .languages }
            if target == .models { return state.destination == .settings && state.settingsTab == .models }
            if target == .settings { return state.destination == .settings && state.settingsTab != .languages && state.settingsTab != .models }
            return state.destination == target
        }()

        return Button {
            switch target {
            case .languages:
                state.settingsTab = .languages
                state.destination = .settings
            case .models:
                state.settingsTab = .models
                state.destination = .settings
            case .settings:
                if state.settingsTab == .languages || state.settingsTab == .models {
                    state.settingsTab = .dictation
                }
                state.destination = .settings
            default:
                state.destination = target
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 13))
                    .frame(width: 18)
                Text(title)
                    .font(.system(size: 13, weight: selected ? .semibold : .regular))
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background { if selected { GlassLens() } }
            .contentShape(Rectangle())
        }
        .buttonStyle(QuillControlStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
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
            case .settings, .languages, .models:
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
