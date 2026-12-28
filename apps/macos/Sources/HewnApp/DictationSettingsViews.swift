import SwiftUI

// Reusable inline Dictation settings views. Live preference controls and bindings live once in
// `DictationView`/`DictationSettingsSection`; this file owns only presentation and layout.
// macOS 13+ compatible SwiftUI APIs only (single-argument `.onChange`, `ScrollViewReader`,
// `@FocusState`, `.accessibilityLabel`/`.accessibilityValue`/`.accessibilityHint`).

enum DictationHomeFocus: Hashable {
    case dictationSettingsDisclosure
}

/// Disclosure row matching `setupDisclosure` and `typedTestDisclosure` in `DictationView`.
/// Keeps the "Dictation settings" title untruncated and shows the current microphone as quiet
/// read-only summary text when space permits.
struct DictationSettingsDisclosure<Content: View>: View {
    let isExpanded: Bool
    let microphoneSummary: String
    let layout: DictationSettingsLayoutPolicy
    let reduceMotion: Bool
    let focusedControl: FocusState<DictationHomeFocus?>.Binding
    let onToggle: () -> Void
    @ViewBuilder var content: () -> Content

    init(
        isExpanded: Bool,
        microphoneSummary: String,
        layout: DictationSettingsLayoutPolicy,
        reduceMotion: Bool,
        focusedControl: FocusState<DictationHomeFocus?>.Binding,
        onToggle: @escaping () -> Void,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.isExpanded = isExpanded
        self.microphoneSummary = microphoneSummary
        self.layout = layout
        self.reduceMotion = reduceMotion
        self.focusedControl = focusedControl
        self.onToggle = onToggle
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onToggle) {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 12)
                        .quietInk()
                        .accessibilityHidden(true)

                    Text("Dictation settings")
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)

                    Spacer(minLength: 8)

                    if layout.showsMicrophoneSummary {
                        Text(microphoneSummary)
                            .font(.system(size: 12.5))
                            .quietInk()
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(QuillControlStyle())
            .focused(focusedControl, equals: .dictationSettingsDisclosure)
            .id(DictationSettingsIDs.disclosure)
            .accessibilityLabel(
                DictationSettingsPresentationState.accessibilityLabel(
                    microphoneSummary: microphoneSummary
                )
            )
            .accessibilityValue(
                DictationSettingsPresentationState.accessibilityValue(isExpanded: isExpanded)
            )
            .accessibilityHint(
                DictationSettingsPresentationState.accessibilityHint(isExpanded: isExpanded)
            )

            if isExpanded {
                content()
                    .padding(.leading, layout.leadingInset)
                    .padding(.top, 2)
                    .padding(.bottom, 16)
                    .id(DictationSettingsIDs.section)
                    .transition(reduceMotion ? .identity : .opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: isExpanded)
    }
}

/// Container for the former `SettingsView.dictationTab` controls. Has no page title, outer
/// scroll view, or tab state.
struct DictationSettingsSection<Rows: View>: View {
    let layout: DictationSettingsLayoutPolicy
    @ViewBuilder var rows: (Bool) -> Rows

    init(layout: DictationSettingsLayoutPolicy, @ViewBuilder rows: @escaping (Bool) -> Rows) {
        self.layout = layout
        self.rows = rows
    }

    var body: some View {
        VStack(alignment: .leading, spacing: layout.stackedControls ? 14 : 16) {
            rows(layout.stackedControls)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Responsive row wrapper for individual inline Dictation preferences.
/// Stacked mode (wide two-column panel or narrow single-column) places the label and help text
/// above the control so pickers and buttons never clip. Medium single-column keeps side-by-side.
struct DictationSettingsRowLayout<Label: View, Control: View>: View {
    let stacked: Bool
    let spacing: CGFloat
    @ViewBuilder var label: () -> Label
    @ViewBuilder var control: () -> Control

    init(
        stacked: Bool,
        spacing: CGFloat = 12,
        @ViewBuilder label: @escaping () -> Label,
        @ViewBuilder control: @escaping () -> Control
    ) {
        self.stacked = stacked
        self.spacing = spacing
        self.label = label
        self.control = control
    }

    @ViewBuilder
    var body: some View {
        if stacked {
            VStack(alignment: .leading, spacing: 8) {
                label()
                    .frame(maxWidth: .infinity, alignment: .leading)
                control()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            HStack(alignment: .center, spacing: spacing) {
                label()
                Spacer(minLength: 8)
                control()
            }
        }
    }
}

/// Shared title/subtitle header for the four standalone Settings destinations so titles align
/// to the same content inset and top spacing.
struct SettingsPageHeader<Subtitle: View>: View {
    let title: String
    @ViewBuilder var subtitle: () -> Subtitle

    init(_ title: String, @ViewBuilder subtitle: @escaping () -> Subtitle) {
        self.title = title
        self.subtitle = subtitle
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 24, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            subtitle()
        }
    }
}

extension SettingsPageHeader where Subtitle == EmptyView {
    init(_ title: String) {
        self.init(title) { EmptyView() }
    }
}

struct HesitationSettings: View {
    @ObservedObject var state: AppState
    @State private var input = ""

    private var words: [String] { state.appSettings.hesitationWords }
    private var custom: [String] { words.filter { !HesitationWords.suggestions.contains($0) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: Binding(
                get: { state.removesHesitations },
                set: { enabled in
                    var next = state.appSettings
                    if state.isEnglishOnly {
                        next.removeParakeetHesitations = enabled
                    } else {
                        next.removeHesitations = enabled
                    }
                    state.saveAppSettings(next)
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Remove hesitation sounds")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text(state.isEnglishOnly
                        ? "Parakeet removes “uh”, “um”, “erm” and longer sounds like “ummm” by default."
                        : "For Whisper, select English instead of Auto to remove “uh”, “um”, “erm” and longer sounds like “ummm”.")
                        .font(.system(size: 12))
                        .quietInk()
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if state.removesHesitations {
                HStack {
                    Text("Also skip")
                    ForEach(HesitationWords.suggestions, id: \.self) { word in
                        Toggle(word, isOn: Binding(
                            get: { words.contains(word) },
                            set: { setWord(word, enabled: $0) }
                        ))
                        .toggleStyle(.button)
                        .disabled(words.count >= HesitationWords.limit && !words.contains(word))
                    }
                }
                HStack {
                    TextField("Extra word", text: $input)
                        .onSubmit(addWord)
                    Button("Add", action: addWord)
                        .disabled(HesitationWords.addition(input, to: words) == nil)
                }
                Text("Use 2–32 letters (A–Z) per word. Each word is removed every time you say it. \(words.count)/\(HesitationWords.limit) extras.")
                    .font(.system(size: 12))
                    .quietInk()
                    .fixedSize(horizontal: false, vertical: true)
                if !custom.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(custom, id: \.self) { word in
                                HStack {
                                    Text(word)
                                    Spacer()
                                    Button("Remove") { setWord(word, enabled: false) }
                                        .accessibilityLabel("Remove \(word) from skipped words")
                                }
                            }
                        }
                    }
                    .frame(height: min(CGFloat(custom.count) * 30, 120))
                }
            }
        }
    }

    private func addWord() {
        guard let word = HesitationWords.addition(input, to: words) else { return }
        setWord(word, enabled: true)
        if words.contains(word) { input = "" }
    }

    private func setWord(_ word: String, enabled: Bool) {
        var next = state.appSettings
        if enabled {
            guard let addition = HesitationWords.addition(word, to: words) else { return }
            next.hesitationWords.append(addition)
        } else {
            next.hesitationWords.removeAll { $0 == word }
        }
        state.saveAppSettings(next)
    }
}
