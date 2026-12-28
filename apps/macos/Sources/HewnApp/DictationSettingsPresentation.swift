import Foundation

/// Stable SwiftUI scroll and accessibility identifiers for inline Dictation settings inside
/// `DictationView`. Kept in pure `Foundation` so presentation logic is testable without AppKit.
enum DictationSettingsIDs {
    static let workspaceTop = "dictation-workspace-top"
    static let disclosure = "dictation-settings-disclosure"
    static let firstPreference = "dictation-settings-first-preference"
    static let section = "dictation-settings-section"
}

/// Scroll target emitted when expanding, collapsing, or honoring an explicit reveal request.
enum DictationSettingsScrollAnchor: Equatable, Sendable {
    /// Return the top of the workspace to view.
    case top
    /// Scroll only enough to reveal the target (`ScrollViewProxy.scrollTo(..., anchor: nil)`).
    case minimum
    /// Place the disclosure below the conditional 46 pt top overlay.
    case belowTopOverlay
}

struct DictationSettingsScrollCommand: Equatable, Sendable {
    let targetID: String
    let anchor: DictationSettingsScrollAnchor
    let generation: UInt64
}

/// Result of a presentation-state transition, consumed by `DictationView`.
struct DictationSettingsUpdate: Equatable, Sendable {
    let isExpanded: Bool
    let shouldFocusDisclosure: Bool
    let consumedRevealToken: UInt64?
    let scrollCommand: DictationSettingsScrollCommand?
}

/// Responsive layout policy aligned with `HomeLayout` in `DictationView.swift`.
/// Wide two-column mode puts controls inside the 360 pt card (~316 pt inner width), so
/// preference rows stack vertically; narrow single-column mode also stacks; medium
/// single-column mode keeps side-by-side rows.
struct DictationSettingsLayoutPolicy: Equatable, Sendable {
    let stackedControls: Bool
    let showsMicrophoneSummary: Bool
    let leadingInset: Double

    static func resolve(wide: Bool, contentWidth: Double) -> DictationSettingsLayoutPolicy {
        let innerWidth: Double = wide ? (360.0 - 44.0) : max(0.0, contentWidth)
        let stacked = wide || contentWidth < 560.0
        return DictationSettingsLayoutPolicy(
            stackedControls: stacked,
            showsMicrophoneSummary: innerWidth >= 240.0,
            leadingInset: stacked ? 16.0 : 20.0
        )
    }
}

/// Minimal device descriptor decoupling microphone presentation from CoreAudio.
struct DictationMicrophoneSummaryItem: Equatable, Sendable {
    let uid: String
    let displayLabel: String
    let isBuiltIn: Bool

    init(uid: String, displayLabel: String, isBuiltIn: Bool = false) {
        self.uid = uid
        self.displayLabel = displayLabel
        self.isBuiltIn = isBuiltIn
    }
}

enum DictationSettingsSummary {
    static let systemDefaultLabel = "System default"
    static let loadingCustomLabel = "Checking microphone…"
    static let unavailableLabel = "Mic unavailable"
    static let pickerLoadingLabel = "Checking selected microphone…"
    static let pickerUnavailableLabel = "Selected microphone unavailable"

    /// Read-only summary shown on the `Dictation settings` disclosure row. Loading and an
    /// unavailable pinned device are distinct states; discovery never silently rewrites the pin.
    static func microphoneLabel(
        preferredUID: String,
        devices: [DictationMicrophoneSummaryItem],
        devicesLoaded: Bool
    ) -> String {
        guard !preferredUID.isEmpty else {
            return systemDefaultLabel
        }
        if let matched = devices.first(where: { $0.uid == preferredUID }) {
            return matched.displayLabel
        }
        return devicesLoaded ? unavailableLabel : loadingCustomLabel
    }

    /// Label for the synthetic picker item that keeps a pinned-but-missing UID selected until
    /// the user explicitly chooses another microphone or System default.
    static func pickerFallbackLabel(devicesLoaded: Bool) -> String {
        devicesLoaded ? pickerUnavailableLabel : pickerLoadingLabel
    }

    /// Microphone help copy. A missing pinned UID fails dictation rather than falling back to the
    /// system default, so never claim an automatic switch or promise hardware behavior.
    static func helpText(
        preferredUID: String,
        devices: [DictationMicrophoneSummaryItem],
        devicesLoaded: Bool,
        bluetoothDefaultMic: Bool,
        defaultLabel: String? = nil,
        replacementLabel: String? = nil,
        avoidsBluetoothMicrophone: Bool = true
    ) -> String {
        if !preferredUID.isEmpty {
            if let selected = devices.first(where: { $0.uid == preferredUID }) {
                return "Using \(selected.displayLabel)."
            }
            if !devicesLoaded {
                return "Checking the selected microphone…"
            }
            return "Selected microphone is unavailable. Afterquill will not switch automatically — choose System default or another microphone, or reconnect it."
        }
        if !devicesLoaded {
            return "Checking available microphones…"
        }
        if devices.isEmpty {
            return "No input microphones were found. Connect one to choose it here."
        }
        if let defaultLabel {
            if bluetoothDefaultMic && avoidsBluetoothMicrophone, let replacementLabel {
                return "Afterquill will try \(replacementLabel) first. Select \(defaultLabel) to use its microphone."
            }
            return "System default currently selects \(defaultLabel)."
        }
        if bluetoothDefaultMic && avoidsBluetoothMicrophone {
            return "Bluetooth is your current system microphone. Afterquill records from another microphone when one is available. To use Bluetooth, pin it here."
        }
        if bluetoothDefaultMic {
            return "Bluetooth is your current system microphone. Choose a specific microphone to pin it instead of following the system default."
        }
        return "Leave System default to follow macOS, or choose a specific microphone to pin it."
    }
}

/// Copy and state for the toggle that skips a Bluetooth system default microphone.
struct BluetoothMicrophoneToggle: Equatable, Sendable {
    static let title = "Skip Bluetooth microphones"

    let detail: String
    /// A pinned microphone is always used, so the toggle has no effect then.
    let isEnabled: Bool

    static func resolve(isOn: Bool, preferredUID: String) -> BluetoothMicrophoneToggle {
        guard preferredUID.isEmpty else {
            return BluetoothMicrophoneToggle(
                detail: "Applies only when Microphone is set to System default.",
                isEnabled: false
            )
        }
        return BluetoothMicrophoneToggle(
            detail: isOn
                ? "When System default is a Bluetooth microphone, record from another microphone. Bluetooth is still used if it is the only one."
                : "Afterquill follows System default, even when it is a Bluetooth microphone.",
            isEnabled: true
        )
    }
}

/// Coalescing/stale-result guard for off-main microphone discovery. Discovery only reads
/// hardware; it never changes the preferred microphone.
struct MicrophoneDiscoveryState: Equatable, Sendable {
    enum Completion: Equatable, Sendable {
        case stale
        case accepted(nextGeneration: UInt64?)
    }

    private(set) var isDiscovering = false
    private(set) var hasResult = false
    private var nextGeneration: UInt64 = 0
    private var activeGeneration: UInt64?
    private var pendingRefresh = false

    /// Starts discovery when idle, or coalesces into at most one follow-up refresh.
    mutating func requestRefresh() -> UInt64? {
        if activeGeneration != nil {
            pendingRefresh = true
            return nil
        }
        nextGeneration &+= 1
        activeGeneration = nextGeneration
        isDiscovering = true
        return activeGeneration
    }

    /// Accepts only the current generation. A stale completion leaves state untouched.
    mutating func complete(generation: UInt64) -> Completion {
        guard activeGeneration == generation else { return .stale }
        activeGeneration = nil
        isDiscovering = false
        hasResult = true
        if pendingRefresh {
            pendingRefresh = false
            nextGeneration &+= 1
            activeGeneration = nextGeneration
            isDiscovering = true
            return .accepted(nextGeneration: nextGeneration)
        }
        return .accepted(nextGeneration: nil)
    }

    /// Drops in-flight and coalesced work, for example when the home view disappears.
    mutating func invalidate() {
        activeGeneration = nil
        pendingRefresh = false
        isDiscovering = false
    }
}

/// Local presentation state for the `Dictation settings` disclosure inside `DictationView`.
///
/// - Ordinary launch and sidebar return start collapsed (`isExpanded == false`).
/// - Recording changes and redraws never alter `isExpanded`.
/// - Manual collapse returns focus to the disclosure and scrolls the workspace back into view.
/// - Manual expand reveals the first preference with minimum scrolling.
/// - Explicit reveal requests always expand, keep expanded on repeats, consume the token once,
///   focus the disclosure, and scroll it below the top overlay.
/// - Stale deferred scroll callbacks are rejected via `scrollGeneration`.
struct DictationSettingsPresentationState: Equatable, Sendable {
    private(set) var isExpanded = false
    private(set) var scrollGeneration: UInt64 = 0
    private var lastHandledRevealToken: UInt64?

    mutating func handleAppear(revealToken: UInt64?) -> DictationSettingsUpdate {
        if let revealToken {
            return applyRevealRequest(token: revealToken)
        }
        // Returning through the sidebar without an explicit request shows the collapsed home.
        isExpanded = false
        lastHandledRevealToken = nil
        scrollGeneration &+= 1
        return DictationSettingsUpdate(
            isExpanded: false,
            shouldFocusDisclosure: false,
            consumedRevealToken: nil,
            scrollCommand: nil
        )
    }

    mutating func handleDisappear() {
        // Invalidate in-flight async scrolls so they cannot run after leaving Dictation.
        scrollGeneration &+= 1
        isExpanded = false
        lastHandledRevealToken = nil
    }

    /// Invoked by disclosure click or Space/Return activation.
    mutating func toggle() -> DictationSettingsUpdate {
        isExpanded.toggle()
        scrollGeneration &+= 1
        if isExpanded {
            return DictationSettingsUpdate(
                isExpanded: true,
                shouldFocusDisclosure: true,
                consumedRevealToken: nil,
                scrollCommand: DictationSettingsScrollCommand(
                    targetID: DictationSettingsIDs.firstPreference,
                    anchor: .minimum,
                    generation: scrollGeneration
                )
            )
        }
        return DictationSettingsUpdate(
            isExpanded: false,
            shouldFocusDisclosure: true,
            consumedRevealToken: nil,
            scrollCommand: DictationSettingsScrollCommand(
                targetID: DictationSettingsIDs.workspaceTop,
                anchor: .top,
                generation: scrollGeneration
            )
        )
    }

    /// Invoked when `state.dictationSettingsRevealRequest` arrives or changes. Never toggles
    /// closed, even when already expanded or repeated.
    mutating func applyRevealRequest(token: UInt64) -> DictationSettingsUpdate {
        guard lastHandledRevealToken != token else {
            return DictationSettingsUpdate(
                isExpanded: isExpanded,
                shouldFocusDisclosure: false,
                consumedRevealToken: token,
                scrollCommand: nil
            )
        }
        lastHandledRevealToken = token
        isExpanded = true
        scrollGeneration &+= 1
        return DictationSettingsUpdate(
            isExpanded: true,
            shouldFocusDisclosure: true,
            consumedRevealToken: token,
            scrollCommand: DictationSettingsScrollCommand(
                targetID: DictationSettingsIDs.disclosure,
                anchor: .belowTopOverlay,
                generation: scrollGeneration
            )
        )
    }

    /// Guards a deferred scroll so a stale scroll from before a collapse, second request, or
    /// disappear is ignored.
    func shouldExecuteScroll(command: DictationSettingsScrollCommand) -> Bool {
        command.generation == scrollGeneration
    }

    static func accessibilityLabel(microphoneSummary: String) -> String {
        "Dictation settings, \(microphoneSummary)"
    }

    static func accessibilityValue(isExpanded: Bool) -> String {
        isExpanded ? "Expanded" : "Collapsed"
    }

    static func accessibilityHint(isExpanded: Bool) -> String {
        isExpanded
            ? "Collapses inline dictation preferences and returns to the workspace."
            : "Expands inline dictation preferences below this row."
    }
}
