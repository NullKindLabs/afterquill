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

enum MainWindowCloseAction: Equatable, Sendable {
    case hideAndPreventClose(token: UInt64)
    case alreadyPendingHide
    case forwardClose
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
    private(set) var pendingHideToken: UInt64?
    private(set) var pendingReopenToken: UInt64?
    private var hideGeneration: UInt64 = 0
    private var reopenGeneration: UInt64 = 0

    /// Opts out of last-window termination for the lifetime of the app process.
    var shouldTerminateAfterLastWindowClosed: Bool { false }

    init(mainWindowID: String) {
        self.mainWindowID = mainWindowID
    }

    /// Records the configured main window and returns whether it should be centered (initial setup only).
    mutating func registerMainWindow(_ windowID: ObjectIdentifier) -> Bool {
        trackedWindowID = windowID
        pendingReopenToken = nil
        let shouldCenter = !hasConfiguredInitialWindow
        hasConfiguredInitialWindow = true
        return shouldCenter
    }

    /// Decides how to handle a close request (red close button or Cmd-W).
    mutating func requestClose(windowID: ObjectIdentifier) -> MainWindowCloseAction {
        guard !isTerminating, trackedWindowID == windowID else {
            return .forwardClose
        }
        if pendingHideToken != nil {
            return .alreadyPendingHide
        }
        hideGeneration &+= 1
        pendingHideToken = hideGeneration
        return .hideAndPreventClose(token: hideGeneration)
    }

    /// Consumes a queued deferred hide only if no show/reopen/termination superseded it.
    mutating func consumePendingHide(token: UInt64, windowID: ObjectIdentifier) -> Bool {
        guard !isTerminating, pendingHideToken == token, trackedWindowID == windowID else {
            return false
        }
        pendingHideToken = nil
        return true
    }

    /// Cancels any queued hide so showing or reopening the window always wins the race.
    @discardableResult
    mutating func requestShow() -> Bool {
        let hadPendingHide = pendingHideToken != nil
        pendingHideToken = nil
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
        pendingReopenToken = nil
        hideGeneration &+= 1
        reopenGeneration &+= 1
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
