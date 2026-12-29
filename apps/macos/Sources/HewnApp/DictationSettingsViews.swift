import SwiftUI

enum DictationHomeFocus: Hashable {
    case dictationSettingsDisclosure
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

/// Cleanup detail. The caller supplies the title, back control and scrolling.
/// Lays out from 280 pt wide; everything here is static text and native controls.
struct HesitationSettings: View {
    @ObservedObject var state: AppState
    @State private var input = ""
    /// Last sound switched on or off here, so the example shows what that choice does.
    @State private var exampleWord: String?
    @State private var showsAllCustom = false
    @FocusState private var inputFocused: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.hewnAccent) private var accent
    @Environment(\.hewnReduceMotion) private var reduceMotion

    private static let collapsedCount = 12

    private var words: [String] { state.appSettings.hesitationWords }
    /// Newest first, so an added word is visible even when the list is collapsed.
    private var custom: [String] {
        words.reversed().filter { !HesitationWords.suggestions.contains($0) }
    }
    private var isDark: Bool { colorScheme == .dark }
    private var increasedContrast: Bool { contrast == .increased }
    private var tint: Color { accent.palette(isDark: isDark).primaryFill }
    private var line: Color { HewnPalette.rule(isDark: isDark, increasedContrast: increasedContrast) }
    private var language: SpokenLanguage { state.activePreferences.spokenLanguage }

    /// Same condition as `ResolvedPreferences::cleans_english_speech` in hewn-core.
    private var canClean: Bool {
        language == .en && effectiveOutputMode(for: state.activePreferences) == .plain
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            mainToggle
            if !canClean { languageHint }
            example
            if state.removesHesitations {
                optionalSounds
                dictionary
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: state.removesHesitations)
    }

    // MARK: Switch

    private var mainToggle: some View {
        Toggle(isOn: Binding(
            get: { state.removesHesitations },
            set: { enabled in
                var next = state.appSettings
                if state.speechStatus.engine == .parakeet {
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
                Text("Uh, um, erm and longer ones like “ummm”.")
                    .font(.system(size: 12))
                    .quietInk()
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch)
        // The deeper ink keeps the white knob distinct in Dark, where the accent is pale.
        .tint(accent.palette(isDark: false).primaryFill)
    }

    // MARK: Language hint

    private var languageHint: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle")
                .font(.system(size: 12))
                .foregroundStyle(HewnPalette.cautionInk(isDark: isDark))
                .padding(.top, 1)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                Text(hintText)
                    .font(.system(size: 12))
                    .fixedSize(horizontal: false, vertical: true)
                Button("Use English") { state.selectSpokenLanguage(.en) }
                    .buttonStyle(GlassButtonStyle())
                    .controlSize(.small)
                    .accessibilityHint("Changes the spoken language to English")
            }
        }
    }

    private var hintText: String {
        switch language {
        case .auto: return "Cleanup needs English selected. Whisper is set to Auto, so every word stays."
        case .en: return "Cleanup works on English text. Your current output keeps every word."
        default: return "Cleanup works only in English. You have \(language.displayName) selected, so every word stays."
        }
    }

    // MARK: Example

    private var example: some View {
        let sample = HesitationExample(
            extra: exampleWord ?? words.last,
            skipped: state.removesHesitations && canClean ? words : nil
        )
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return VStack(alignment: .leading, spacing: 10) {
            exampleLine("You say", spoken(sample))
            Rectangle().fill(line).frame(height: 0.5)
            exampleLine("You get", Text(sample.result))
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04), in: shape)
        .overlay(shape.strokeBorder(line, lineWidth: 0.5))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Example")
        .accessibilityValue("You say: \(sample.original) You get: \(sample.result)")
    }

    private func exampleLine(_ label: String, _ text: Text) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .quietInk()
            text
                .font(.system(size: 13.5))
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func spoken(_ sample: HesitationExample) -> Text {
        sample.tokens.enumerated().reduce(Text("")) { text, item in
            let token = item.element
            let word = token.isRemoved
                ? Text(token.text).strikethrough().foregroundColor(tint)
                : Text(token.text)
            return item.offset == 0 ? word : text + Text(" ") + word
        }
    }

    // MARK: Optional sounds

    private var optionalSounds: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Also remove")
            HesitationFlow(spacing: 6) {
                ForEach(HesitationWords.suggestions, id: \.self) { word in
                    soundChip(word)
                }
            }
        }
    }

    private func soundChip(_ word: String) -> some View {
        let isOn = words.contains(word)
        return Button { setWord(word, enabled: !isOn) } label: {
            HStack(spacing: 5) {
                Image(systemName: isOn ? "checkmark" : "plus")
                    .font(.system(size: 9, weight: .bold))
                    .frame(width: 10)
                    .foregroundStyle(isOn ? tint : Color.primary.opacity(0.68))
                    .accessibilityHidden(true)
                Text(word)
                    .font(.system(size: 12.5, weight: .medium))
            }
            .modifier(HesitationChip(
                fill: isOn ? tint.opacity(0.14) : .clear,
                border: isOn ? tint.opacity(increasedContrast ? 1 : 0.6) : line
            ))
        }
        .buttonStyle(QuillControlStyle())
        .disabled(!isOn && words.count >= HesitationWords.limit)
        .opacity(!isOn && words.count >= HesitationWords.limit ? 0.45 : 1)
        .accessibilityLabel("Remove “\(word)”")
        .accessibilityValue(isOn ? "On" : "Off")
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    // MARK: Dictionary

    private var dictionary: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                sectionTitle("Your words")
                Spacer(minLength: 8)
                Text("\(words.count) of \(HesitationWords.limit)")
                    .font(.system(size: 11.5).monospacedDigit())
                    .quietInk()
                    .accessibilityLabel("\(words.count) of \(HesitationWords.limit) optional sounds and words used")
            }
            HStack(spacing: 8) {
                TextField(
                    "Word to remove",
                    text: $input,
                    prompt: Text("Add a word").foregroundColor(
                        HewnPalette.secondaryInk(isDark: isDark, increasedContrast: increasedContrast)
                    )
                )
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .focused($inputFocused)
                    .onSubmit(addWord)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(
                        Color.primary.opacity(0.04),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(inputFocused ? tint : line, lineWidth: inputFocused ? 1.5 : 0.5)
                    )
                    .accessibilityLabel("Word to remove from dictation")
                    .accessibilityHint(inputNote.text)
                Button("Add", action: addWord)
                    .buttonStyle(GlassButtonStyle())
                    .disabled(HesitationWords.addition(input, to: words) == nil)
            }
            Text(inputNote.text)
                .font(.system(size: 12))
                .foregroundStyle(inputNote.isProblem
                    ? HewnPalette.cautionInk(isDark: isDark)
                    : HewnPalette.secondaryInk(isDark: isDark, increasedContrast: increasedContrast))
                .fixedSize(horizontal: false, vertical: true)
            if !custom.isEmpty { customWords }
        }
    }

    private var customWords: some View {
        let all = custom
        let visible = showsAllCustom ? all : Array(all.prefix(Self.collapsedCount))
        return VStack(alignment: .leading, spacing: 8) {
            HesitationFlow(spacing: 6) {
                ForEach(visible, id: \.self) { word in
                    Button { setWord(word, enabled: false) } label: {
                        HStack(spacing: 6) {
                            Text(word)
                                .font(.system(size: 12.5, weight: .medium))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Image(systemName: "xmark")
                                .font(.system(size: 8.5, weight: .bold))
                                .quietInk()
                                .accessibilityHidden(true)
                        }
                        .modifier(HesitationChip(fill: Color.primary.opacity(0.06), border: line))
                    }
                    .buttonStyle(QuillControlStyle())
                    .help("Stop removing “\(word)”")
                    .accessibilityLabel(word)
                    .accessibilityHint("Deletes this word from your list")
                }
            }
            if all.count > Self.collapsedCount {
                Button(showsAllCustom ? "Show fewer" : "Show all \(all.count)") {
                    showsAllCustom.toggle()
                }
                .buttonStyle(GlassButtonStyle())
                .controlSize(.small)
            }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 12.5, weight: .semibold))
            .accessibilityAddTraits(.isHeader)
    }

    /// Says why a word can't be added, following the rules in `HesitationWords.addition`.
    private var inputNote: (text: String, isProblem: Bool) {
        if words.count >= HesitationWords.limit {
            return ("Your list is full. Delete a word to add another.", true)
        }
        let word = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if words.contains(word) { return ("“\(word)” is already on.", true) }
        if HesitationExample.builtIn.contains(word) { return ("“\(word)” is always included.", true) }
        // A single letter is usually the start of a word, not a mistake.
        if word.utf8.count > 1, HesitationWords.addition(word, to: words) == nil {
            return ("Use one word, 2–32 letters from A to Z.", true)
        }
        return ("Removed every time you say it, so avoid words you need.", false)
    }

    // MARK: Changes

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
        // A deleted custom word has no control left to explain, so the example moves on.
        exampleWord = enabled || HesitationWords.suggestions.contains(word) ? word : nil
    }
}

/// One fixed sentence with the current choices applied. Real dictation is cleaned in hewn-core.
private struct HesitationExample {
    struct Token {
        let text: String
        let isRemoved: Bool
    }

    static let builtIn = ["uh", "um", "erm"]

    let tokens: [Token]
    let original: String
    let result: String

    /// Pass nil for `skipped` when cleanup does not run.
    init(extra: String?, skipped: [String]?) {
        let spoken = ["Um,", "send", "the", "uh", "report", extra, "tomorrow."].compactMap { $0 }
        tokens = spoken.map { text in
            let word = text.trimmingCharacters(in: .punctuationCharacters).lowercased()
            return Token(
                text: text,
                isRemoved: skipped.map { Self.builtIn.contains(word) || $0.contains(word) } ?? false
            )
        }
        original = spoken.joined(separator: " ")
        var kept = tokens.filter { !$0.isRemoved }.map(\.text).joined(separator: " ")
        if !kept.isEmpty, !kept.hasSuffix(".") { kept += "." }
        result = kept.prefix(1).uppercased() + kept.dropFirst()
    }
}

private struct HesitationChip: ViewModifier {
    let fill: Color
    let border: Color

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        content
            .padding(.horizontal, 10)
            .frame(minHeight: 26)
            .background(fill, in: shape)
            .overlay(shape.strokeBorder(border, lineWidth: 1))
            .contentShape(shape)
            .contentShape(.focusEffect, shape)
    }
}

/// Wraps chips onto as many lines as the width needs. A chip never exceeds the full width.
private struct HesitationFlow: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, width: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, arrange(subviews, width: bounds.width).frames) {
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                proposal: ProposedViewSize(frame.size)
            )
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> (frames: [CGRect], size: CGSize) {
        var frames: [CGRect] = []
        var origin = CGPoint.zero
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0
        for subview in subviews {
            var size = subview.sizeThatFits(.unspecified)
            if size.width > width {
                size = subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
            }
            // Half a point absorbs rounding between measuring and placing.
            if origin.x > 0, origin.x + size.width > width + 0.5 {
                origin = CGPoint(x: 0, y: origin.y + rowHeight + spacing)
                rowHeight = 0
            }
            frames.append(CGRect(origin: origin, size: size))
            origin.x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            usedWidth = max(usedWidth, frames[frames.count - 1].maxX)
        }
        return (frames, CGSize(width: usedWidth, height: origin.y + rowHeight))
    }
}
