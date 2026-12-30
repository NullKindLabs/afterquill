import Foundation

/// Platform-independent snapshot of a window used to identify the single main Afterquill window
/// while ignoring auxiliary panels (`OverlayPanel`, `PromptPanel`), sheets, and floating windows.
struct MainWindowDescriptor: Equatable, Sendable {
    let objectID: ObjectIdentifier
    let identifier: String?
    let isPanel: Bool
    let isNormalLevel: Bool
    let isTitled: Bool
    let isSheet: Bool
    let isVisible: Bool
    let isMiniaturized: Bool
}

enum MainWindowFullScreenState: Equatable, Sendable {
    case windowed
    case entering
    case fullScreen
    case exiting
}

enum MainWindowCloseAction: Equatable, Sendable {
    case deferHide(token: UInt64)
    case alreadyPendingHide
    case forwardClose
}

enum MainWindowDeferredHideAction: Equatable, Sendable {
    case hideNow
    case exitFullScreen
    case waitForFullScreenExit
    case ignore
}

enum MainWindowReopenAction: Equatable, Sendable {
    case reusedExisting
    case alreadyReopening
    case recreateScene(token: UInt64)
    case suppressDuringTermination
}

/// Pure lifecycle policy for Afterquill's main macOS window.
///
/// Closing the main window hides it instead of terminating the app so global shortcuts, active
/// capture, and Dock presence continue uninterrupted. Explicit termination (Cmd-Q, menu Quit,
/// Dock Quit, logout, shutdown) proceeds through AppKit's normal quit flow.
struct MainWindowLifecycle: Equatable, Sendable {
    let mainWindowID: String
    private(set) var trackedWindowID: ObjectIdentifier?
    private(set) var hasConfiguredInitialWindow = false
    private(set) var isTerminating = false
    private(set) var fullScreenState: MainWindowFullScreenState = .windowed
    private(set) var pendingHideToken: UInt64?
    private(set) var exitToggleDispatched = false
    private var awaitingPostExitStyleCheck = false
    private(set) var pendingReopenToken: UInt64?
    private var hideGeneration: UInt64 = 0
    private var reopenGeneration: UInt64 = 0

    /// Opts out of last-window termination for the lifetime of the app process.
    var shouldTerminateAfterLastWindowClosed: Bool { false }

    init(mainWindowID: String) {
        self.mainWindowID = mainWindowID
    }

    /// Records the configured main window and returns whether it should be centered (initial setup only).
    mutating func registerMainWindow(_ windowID: ObjectIdentifier, isFullScreen: Bool = false) -> Bool {
        if trackedWindowID != windowID {
            trackedWindowID = windowID
            pendingHideToken = nil
            exitToggleDispatched = false
            awaitingPostExitStyleCheck = false
            fullScreenState = isFullScreen ? .fullScreen : .windowed
        } else {
            syncFullScreenFlag(isFullScreen, windowID: windowID)
        }
        pendingReopenToken = nil
        let shouldCenter = !hasConfiguredInitialWindow
        hasConfiguredInitialWindow = true
        return shouldCenter
    }

    /// Decides how to handle a close request (red close button or Cmd-W).
    mutating func requestClose(windowID: ObjectIdentifier, isFullScreen: Bool = false) -> MainWindowCloseAction {
        guard !isTerminating, trackedWindowID == windowID else {
            return .forwardClose
        }
        syncFullScreenFlag(isFullScreen, windowID: windowID)
        if pendingHideToken != nil {
            return .alreadyPendingHide
        }
        hideGeneration &+= 1
        pendingHideToken = hideGeneration
        awaitingPostExitStyleCheck = false
        return .deferHide(token: hideGeneration)
    }

    /// Resolves a deferred close/hide action on the next main-loop turn using live AppKit state.
    /// Guarantees we never call `orderOut` on a window that is in or transitioning through full screen.
    mutating func resolveDeferredHide(
        token: UInt64,
        windowID: ObjectIdentifier,
        isFullScreen: Bool = false
    ) -> MainWindowDeferredHideAction {
        guard !isTerminating, pendingHideToken == token, trackedWindowID == windowID else {
            return .ignore
        }
        let wasPostExitCheck = awaitingPostExitStyleCheck
        awaitingPostExitStyleCheck = false
        syncFullScreenFlag(isFullScreen, windowID: windowID)
        switch fullScreenState {
        case .windowed:
            pendingHideToken = nil
            exitToggleDispatched = false
            return .hideNow
        case .entering, .exiting:
            return .waitForFullScreenExit
        case .fullScreen:
            if wasPostExitCheck {
                // Exit notification fired, yet live styleMask is still `.fullScreen` on the next
                // main-loop turn. Cancel instead of looping toggles or leaving close wedged.
                pendingHideToken = nil
                exitToggleDispatched = false
                return .ignore
            }
            if exitToggleDispatched {
                return .waitForFullScreenExit
            }
            exitToggleDispatched = true
            return .exitFullScreen
        }
    }

    mutating func windowWillEnterFullScreen(windowID: ObjectIdentifier) {
        guard trackedWindowID == windowID else { return }
        fullScreenState = .entering
        exitToggleDispatched = false
        awaitingPostExitStyleCheck = false
    }

    mutating func windowDidEnterFullScreen(windowID: ObjectIdentifier) -> UInt64? {
        guard trackedWindowID == windowID else { return nil }
        fullScreenState = .fullScreen
        exitToggleDispatched = false
        awaitingPostExitStyleCheck = false
        return isTerminating ? nil : pendingHideToken
    }

    mutating func windowDidFailToEnterFullScreen(
        windowID: ObjectIdentifier,
        isFullScreen: Bool = false
    ) -> UInt64? {
        guard trackedWindowID == windowID else { return nil }
        exitToggleDispatched = false
        awaitingPostExitStyleCheck = false
        fullScreenState = isFullScreen ? .fullScreen : .windowed
        return isTerminating ? nil : pendingHideToken
    }

    mutating func windowWillExitFullScreen(windowID: ObjectIdentifier) {
        guard trackedWindowID == windowID else { return }
        fullScreenState = .exiting
        exitToggleDispatched = true
        awaitingPostExitStyleCheck = false
    }

    mutating func windowDidExitFullScreen(
        windowID: ObjectIdentifier,
        isFullScreen: Bool = false
    ) -> UInt64? {
        guard trackedWindowID == windowID else { return nil }
        exitToggleDispatched = false
        fullScreenState = isFullScreen ? .fullScreen : .windowed
        guard !isTerminating, let token = pendingHideToken else {
            return nil
        }
        // Defer live styleMask verification to the next main-loop turn: hides if cleared, or
        // cancels safely if still `.fullScreen` so subsequent closes can retry cleanly.
        awaitingPostExitStyleCheck = true
        return token
    }

    mutating func windowDidFailToExitFullScreen(windowID: ObjectIdentifier, isFullScreen: Bool = true) {
        guard trackedWindowID == windowID else { return }
        exitToggleDispatched = false
        awaitingPostExitStyleCheck = false
        fullScreenState = isFullScreen ? .fullScreen : .windowed
        // Never hide after a failed fullscreen exit; cancel so the user isn't left with a black Space.
        pendingHideToken = nil
    }

    /// Cancels any queued hide so showing or reopening the window always wins the race.
    /// Does not clear `exitToggleDispatched` so rapid close-reopen-close cannot double-toggle AppKit.
    @discardableResult
    mutating func requestShow() -> Bool {
        let hadPendingHide = pendingHideToken != nil
        pendingHideToken = nil
        awaitingPostExitStyleCheck = false
        hideGeneration &+= 1
        return hadPendingHide
    }

    /// Decides whether Dock reopen reuses the existing main window or requests one scene recreation.
    mutating func decideReopen(hasExistingMainWindow: Bool) -> MainWindowReopenAction {
        _ = requestShow()
        guard !isTerminating else {
            return .suppressDuringTermination
        }
        if hasExistingMainWindow {
            pendingReopenToken = nil
            return .reusedExisting
        }
        if pendingReopenToken != nil {
            return .alreadyReopening
        }
        reopenGeneration &+= 1
        pendingReopenToken = reopenGeneration
        return .recreateScene(token: reopenGeneration)
    }

    /// Releases a pending reopen guard once the scheduled recreation check finishes.
    mutating func finishReopenAttempt(token: UInt64) {
        if pendingReopenToken == token {
            pendingReopenToken = nil
        }
    }

    /// Marks the app as genuinely terminating so late hide/reopen events are ignored and closes forward.
    mutating func markTerminating() {
        isTerminating = true
        pendingHideToken = nil
        awaitingPostExitStyleCheck = false
        pendingReopenToken = nil
        hideGeneration &+= 1
        reopenGeneration &+= 1
    }

    private mutating func syncFullScreenFlag(_ isFullScreen: Bool, windowID: ObjectIdentifier) {
        guard trackedWindowID == windowID else { return }
        if isFullScreen && fullScreenState == .windowed {
            fullScreenState = .fullScreen
        } else if !isFullScreen && fullScreenState == .fullScreen {
            fullScreenState = .windowed
            exitToggleDispatched = false
        }
    }

    static func isMainWindowCandidate(_ descriptor: MainWindowDescriptor) -> Bool {
        !descriptor.isPanel && descriptor.isNormalLevel && !descriptor.isSheet
    }

    static func matchesWindowID(_ identifier: String?, preferredID: String) -> Bool {
        guard let identifier, !preferredID.isEmpty else { return false }
        return identifier == preferredID || identifier.hasPrefix("\(preferredID)-")
    }

    static func selectMainWindowIndex(
        in windows: [MainWindowDescriptor],
        trackedID: ObjectIdentifier?,
        preferredID: String
    ) -> Int? {
        if let trackedID,
           let index = windows.firstIndex(where: { $0.objectID == trackedID && isMainWindowCandidate($0) }) {
            return index
        }
        if let index = windows.firstIndex(where: {
            isMainWindowCandidate($0) && matchesWindowID($0.identifier, preferredID: preferredID)
        }) {
            return index
        }
        return windows.firstIndex(where: { isMainWindowCandidate($0) && $0.isTitled })
    }

    static func hasVisibleMainWindow(in windows: [MainWindowDescriptor]) -> Bool {
        windows.contains {
            isMainWindowCandidate($0)
                && ($0.isTitled || $0.identifier != nil)
                && $0.isVisible
                && !$0.isMiniaturized
        }
    }
}
