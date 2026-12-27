import Foundation

/// Single writable destination for the Afterquill main window.
///
/// There is one `.dictation` destination (the feather workspace with inline Dictation
/// settings), four direct settings pages, `.history`, conditional `.review` while a session
/// exists, and full-window `.setup`. There is intentionally no clickable `.settings` case.
enum SidebarDestination: String, CaseIterable, Equatable, Hashable, Identifiable, Sendable {
    case dictation
    case history
    case languages
    case models
    case appearance
    case privacy
    case setup
    case review

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dictation: return "Dictation"
        case .history: return "History"
        case .languages: return "Languages"
        case .models: return "Local models"
        case .appearance: return "Appearance"
        case .privacy: return "Privacy"
        case .setup: return "Setup"
        case .review: return "Review"
        }
    }

    var systemImage: String {
        switch self {
        case .dictation: return "waveform"
        case .history: return "clock.arrow.circlepath"
        case .languages: return "globe"
        case .models: return "shippingbox"
        case .appearance: return "circle.lefthalf.filled"
        case .privacy: return "lock.shield"
        case .setup: return "sparkles"
        case .review: return "doc.text.magnifyingglass"
        }
    }

    /// One-way derivation for settings-backed rows. Non-settings destinations return `nil`.
    var settingsSection: SettingsContentSection? {
        switch self {
        case .languages: return .languages
        case .models: return .models
        case .appearance: return .appearance
        case .privacy: return .privacy
        case .dictation, .history, .setup, .review: return nil
        }
    }
}

/// Read-only settings page identifier derived from `SidebarDestination.settingsSection`.
/// Never stored or mutated independently.
enum SettingsContentSection: String, Equatable, Hashable, Sendable {
    case languages
    case models
    case appearance
    case privacy

    var title: String {
        switch self {
        case .languages: return "Languages"
        case .models: return "Local models"
        case .appearance: return "Appearance"
        case .privacy: return "Privacy"
        }
    }
}

/// One-time request telling `DictationView` to expand and reveal its inline Dictation settings.
/// Repeating an explicit Settings command advances `token` so the disclosure stays open and
/// scrolls into view even when already on `.dictation`.
struct DictationSettingsRevealRequest: Equatable, Sendable {
    let token: UInt64
}

/// External menu commands that navigate the main window.
enum AppMenuCommand: Equatable, Sendable {
    case openSettings
    case openHistory
    case openReview
}

/// Pure sidebar structure in target order: workspace rows, a static SETTINGS group, and a
/// footer Setup row. `Review` appears only while a session exists.
struct SidebarSectionModel: Equatable, Sendable {
    let heading: String?
    let destinations: [SidebarDestination]
}

enum SidebarLayoutModel {
    static let settingsHeading = "SETTINGS"
    static let footerDestination: SidebarDestination = .setup

    static func mainSections(hasActiveSession: Bool) -> [SidebarSectionModel] {
        var workspace: [SidebarDestination] = [.dictation, .history]
        if hasActiveSession {
            workspace.append(.review)
        }
        return [
            SidebarSectionModel(heading: nil, destinations: workspace),
            SidebarSectionModel(
                heading: settingsHeading,
                destinations: [.languages, .models, .appearance, .privacy]
            )
        ]
    }

    /// Visual and keyboard order for every row, including the footer Setup row.
    static func allVisibleDestinations(hasActiveSession: Bool) -> [SidebarDestination] {
        mainSections(hasActiveSession: hasActiveSession).flatMap(\.destinations) + [footerDestination]
    }
}

/// Single authoritative navigation state for the main window.
/// Holds no recording, draft, download, or preference state so switching rows never resets them.
struct NavigationState: Equatable, Sendable {
    private(set) var destination: SidebarDestination
    private(set) var dictationSettingsRevealRequest: DictationSettingsRevealRequest?
    private(set) var setupReturnDestination: SidebarDestination?
    private var nextRevealToken: UInt64 = 0

    init(destination: SidebarDestination = .dictation) {
        self.destination = destination
    }

    /// Derived one-way settings page identifier for `SettingsView`.
    var settingsSection: SettingsContentSection? {
        destination.settingsSection
    }

    /// Single selection predicate used by both sidebar rendering and page routing.
    func isSelected(_ row: SidebarDestination) -> Bool {
        destination == row
    }

    /// Selects a visible destination. A hidden Review selection falls back to Dictation.
    /// Entering Setup remembers the previous page; re-entering Setup preserves that target.
    @discardableResult
    mutating func select(_ target: SidebarDestination, hasActiveSession: Bool) -> SidebarDestination {
        let resolved: SidebarDestination = (target == .review && !hasActiveSession) ? .dictation : target
        if resolved == .setup {
            if destination != .setup {
                setupReturnDestination = destination
            }
        } else {
            setupReturnDestination = nil
        }
        // Leaving Dictation discards any pending reveal so returning through the sidebar shows
        // the collapsed feather home page.
        if resolved != .dictation {
            dictationSettingsRevealRequest = nil
        }
        destination = resolved
        return destination
    }

    /// Navigates to `.dictation` and emits a fresh one-time reveal token to expand and scroll to
    /// inline Dictation settings, even when already on `.dictation`. A Settings command cannot
    /// bypass required onboarding.
    @discardableResult
    mutating func openDictationSettings(
        blockedByRequiredOnboarding: Bool = false
    ) -> DictationSettingsRevealRequest? {
        guard !blockedByRequiredOnboarding else { return nil }
        if destination != .dictation {
            setupReturnDestination = nil
            destination = .dictation
        }
        nextRevealToken &+= 1
        let request = DictationSettingsRevealRequest(token: nextRevealToken)
        dictationSettingsRevealRequest = request
        return request
    }

    /// Marks a reveal request consumed once `DictationView` expands and scrolls to it.
    @discardableResult
    mutating func consumeDictationSettingsReveal(token: UInt64) -> Bool {
        guard dictationSettingsRevealRequest?.token == token else { return false }
        dictationSettingsRevealRequest = nil
        return true
    }

    /// Dismisses full-window Setup and restores the previous valid destination, else Dictation.
    @discardableResult
    mutating func dismissSetup(hasActiveSession: Bool) -> SidebarDestination {
        var target = setupReturnDestination.flatMap { $0 == .setup ? nil : $0 } ?? .dictation
        if target == .review && !hasActiveSession {
            target = .dictation
        }
        setupReturnDestination = nil
        if target != .dictation {
            dictationSettingsRevealRequest = nil
        }
        destination = target
        return destination
    }

    /// Brand header returns to the collapsed feather home page.
    mutating func selectBrandHome() {
        dictationSettingsRevealRequest = nil
        setupReturnDestination = nil
        destination = .dictation
    }

    /// Routes menu commands through the same single destination and reveal action.
    mutating func applyMenuCommand(
        _ command: AppMenuCommand,
        hasActiveSession: Bool,
        requiredOnboarding: Bool
    ) {
        switch command {
        case .openSettings:
            guard !requiredOnboarding else { return }
            _ = openDictationSettings()
        case .openHistory:
            _ = select(.history, hasActiveSession: hasActiveSession)
        case .openReview:
            _ = select(.review, hasActiveSession: hasActiveSession)
        }
    }

    /// Enforces that a Review destination (current or remembered for Setup return) is only used
    /// while a session exists, avoiding a stale or hidden selected page.
    @discardableResult
    mutating func ensureValidDestination(hasActiveSession: Bool) -> Bool {
        guard !hasActiveSession else { return false }
        var changed = false
        if setupReturnDestination == .review {
            setupReturnDestination = nil
            changed = true
        }
        if destination == .review {
            _ = select(.dictation, hasActiveSession: false)
            changed = true
        }
        return changed
    }
}
