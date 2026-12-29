import SwiftUI

struct LocalModelsSections: View {
    @ObservedObject var state: AppState

    private var catalogModels: [ModelEntry] { state.catalog?.models ?? [] }

    private var parakeetEntry: ModelEntry? {
        catalogModels.first { $0.runtime == parakeetRuntime }
    }

    private var tinyASREntries: [ModelEntry] {
        catalogModels.filter { $0.kind == "speech" && $0.runtime == "tinyasr" }
    }

    /// The TinyASR packs run only on Apple silicon.
    private var showTinyASR: Bool {
        #if arch(arm64)
        return !tinyASREntries.isEmpty || state.installedModels.contains { $0.isTinyASR }
        #else
        return false
        #endif
    }

    private var whisperSmallEntry: ModelEntry? {
        catalogModels.first { $0.id == defaultSpeechModelId }
    }

    private var whisperLargeEntry: ModelEntry? {
        catalogModels.first { $0.id == largeSpeechModelId }
    }

    private var rewriteEntry: ModelEntry? {
        catalogModels.first { $0.kind == "rewrite" }
    }

    private var translateEntry: ModelEntry? {
        catalogModels.first { $0.kind == "translate" }
    }

    private var showParakeet: Bool {
        parakeetEntry != nil || state.speechStatus.parakeet != nil
    }

    private var hasExtras: Bool {
        rewriteEntry != nil || translateEntry != nil
            || state.installedModels.contains { $0.kind == "rewrite" || $0.kind == "translate" }
    }

    var body: some View {
        let status = state.speechStatus
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 9) {
                sectionHeading("Speech")
                if showTinyASR {
                    TinyASRModelCard(
                        state: state,
                        entries: tinyASREntries,
                        hasWhisper: status.hasWhisper,
                        isLit: status.engine == .tinyASR
                    )
                    .padding(.bottom, 3)
                }
                responsivePair(
                    showFirst: showParakeet,
                    first: {
                        ParakeetModelCard(
                            state: state,
                            entry: parakeetEntry,
                            installed: status.parakeet,
                            isLit: status.engine == .parakeet
                        )
                    },
                    second: {
                        WhisperModelCard(
                            state: state,
                            smallEntry: whisperSmallEntry,
                            largeEntry: whisperLargeEntry,
                            status: status,
                            isLit: status.engine == .whisper
                        )
                    }
                )
            }

            if hasExtras {
                VStack(alignment: .leading, spacing: 9) {
                    sectionHeading("Extras")
                    let rewriteInstalled = state.installedModels.first { $0.kind == "rewrite" }
                    let translateInstalled = state.installedModels.first { $0.kind == "translate" }
                    let showRewrite = rewriteEntry != nil || rewriteInstalled != nil
                    let showTranslate = translateEntry != nil || translateInstalled != nil
                    responsivePair(
                        showFirst: showRewrite,
                        showSecond: showTranslate,
                        first: {
                            ExtraModelCard(
                                state: state,
                                title: "Prompt helper",
                                detail: "Improves a draft when you click Prompt.",
                                entry: rewriteEntry,
                                installed: rewriteInstalled,
                                allowImport: true
                            )
                        },
                        second: {
                            ExtraModelCard(
                                state: state,
                                title: "Translation",
                                detail: "Turns Kannada and other hard languages into English.",
                                entry: translateEntry,
                                installed: translateInstalled,
                                allowImport: false
                            )
                        }
                    )
                }
            }
        }
    }

    private func sectionHeading(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 14, weight: .semibold))
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private func responsivePair<First: View, Second: View>(
        showFirst: Bool = true,
        showSecond: Bool = true,
        @ViewBuilder first: () -> First,
        @ViewBuilder second: () -> Second
    ) -> some View {
        if showFirst && showSecond {
            TwoColumnCardLayout(minColumnWidth: 250, spacing: 12) {
                first()
                second()
            }
        } else if showFirst {
            first().frame(maxWidth: .infinity, alignment: .leading)
        } else if showSecond {
            second().frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct SpeechSummaryText: View {
    let markdown: String
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Text(styled)
            .font(.system(size: 13.5))
            .fixedSize(horizontal: false, vertical: true)
    }

    private var styled: AttributedString {
        guard var attributed = try? AttributedString(markdown: markdown) else {
            return AttributedString(markdown)
        }
        let isDark = colorScheme == .dark
        let quiet = HewnPalette.secondaryInk(isDark: isDark, increasedContrast: contrast == .increased)
        attributed.foregroundColor = quiet
        for run in attributed.runs {
            if run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true {
                attributed[run.range].foregroundColor = .primary
                attributed[run.range].font = .system(size: 13.5, weight: .semibold)
            }
        }
        return attributed
    }
}

// MARK: - Speech cards

private struct TinyASRModelCard: View {
    @ObservedObject var state: AppState
    let entries: [ModelEntry]
    let hasWhisper: Bool
    let isLit: Bool

    /// A language picked here but not used yet. Nil follows the saved language.
    @State private var picked: SpokenLanguage?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var languages: [SpokenLanguage] {
        let codes = Set(entries.flatMap { $0.languages ?? [] })
        return SpokenLanguage.allCases.filter { $0 != .auto && codes.contains($0.rawValue) }
    }

    private var language: SpokenLanguage? {
        let available = languages
        for candidate in [picked, state.preferences.spokenLanguage, .hi] {
            if let candidate, available.contains(candidate) { return candidate }
        }
        return available.first
    }

    private var installedPacks: [InstalledModel] {
        state.installedModels.filter { $0.isTinyASR }
    }

    /// Any pack in progress, so that the row stays visible after the card is closed and opened again.
    private var downloading: (entry: ModelEntry, progress: DownloadProgressEvent)? {
        for entry in entries {
            if let progress = state.activeDownloads[entry.id] { return (entry, progress) }
        }
        return nil
    }

    private func entry(for language: SpokenLanguage) -> ModelEntry? {
        entries.first { $0.languages?.contains(language.rawValue) == true }
    }

    private func packName(_ entry: ModelEntry) -> String {
        SpokenLanguage.allCases
            .filter { entry.languages?.contains($0.rawValue) == true }
            .map(\.displayName)
            .joined(separator: ", ")
    }

    private func menuName(_ model: InstalledModel) -> String {
        guard let entry = entries.first(where: { $0.id == model.id }) else { return model.displayName }
        return packName(entry)
    }

    var body: some View {
        let palette = ModelCardPalette(isLit: isLit, isDark: colorScheme == .dark, increasedContrast: contrast == .increased)
        let installedPacks = installedPacks
        SpeechCardShell(isLit: isLit, isExtra: false) {
            ZStack(alignment: .topTrailing) {
                VStack(alignment: .leading, spacing: 8) {
                    FlowTitleRow(trailingClearance: installedPacks.isEmpty ? 0 : 32) {
                        Text("TinyASR")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(palette.primary)
                        if state.workerStatus.speechHelperAvailable == false {
                            StatusBadge(text: "Worker missing", tone: .warn)
                        } else {
                            StatusBadge(text: "Recommended for fast dictation", tone: .warn)
                        }
                    }

                    Text("Choose this over Whisper for fast dictation in the languages listed here. Each download is small and works offline.")
                        .font(.system(size: 13))
                        .foregroundStyle(palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if let language, let entry = entry(for: language) {
                        if language.isExperimental {
                            Text("Experimental · Check the text in Review before insertion.")
                                .font(.system(size: 12.5))
                                .foregroundStyle(palette.secondary)
                        }
                        packRow(language: language, entry: entry, palette: palette)
                            .padding(.top, 2)
                    }

                    actionRow(palette: palette)
                        .padding(.top, 2)

                    Text(hasWhisper
                        ? "Auto and translation to English still use Whisper."
                        : "Auto and translation to English need Whisper. You can add it below.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)

                if !installedPacks.isEmpty {
                    ModelOverflowMenu(
                        accessibilityName: "TinyASR",
                        primaryColor: palette.primary
                    ) {
                        if installedPacks.count == 1 {
                            singleModelMenuItems(installedPacks[0], state: state)
                        } else {
                            ForEach(installedPacks) { pack in
                                Menu(menuName(pack)) {
                                    singleModelMenuItems(pack, state: state)
                                }
                            }
                        }
                    }
                    .offset(x: 6, y: -4)
                }
            }
        }
        .onChange(of: state.preferences.spokenLanguage) { _ in picked = nil }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(isLit ? .isSelected : [])
    }

    private func packRow(language: SpokenLanguage, entry: ModelEntry, palette: ModelCardPalette) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                languageMenu(language, palette: palette)
                packInfo(entry, palette: palette)
                    .fixedSize()
            }
            VStack(alignment: .leading, spacing: 6) {
                languageMenu(language, palette: palette)
                packInfo(entry, palette: palette)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// A native menu, because a popover would inherit the inverted colors of the lit card.
    private func languageMenu(_ language: SpokenLanguage, palette: ModelCardPalette) -> some View {
        Menu {
            Picker("Language", selection: Binding(
                get: { language },
                set: { picked = $0 }
            )) {
                ForEach(languages) { Text($0.displayName).tag($0) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: 6) {
                Text(language.displayName)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .accessibilityHidden(true)
            }
        }
        .menuStyle(.button)
        .buttonStyle(LitCardButtonStyle(primaryColor: palette.primary))
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(downloading != nil)
        .help("Choose a TinyASR language")
        .accessibilityLabel("TinyASR language")
        .accessibilityValue(language.displayName)
    }

    private func packInfo(_ entry: ModelEntry, palette: ModelCardPalette) -> some View {
        let shared = (entry.languages?.count ?? 0) > 1
        return VStack(alignment: .leading, spacing: 2) {
            Text(shared ? "One pack: \(packName(entry))" : "\(packName(entry)) pack")
                .font(.system(size: 12.5))
            Text(formatBytes(entry.downloadSizeBytes))
                .font(.system(size: 12.5).monospacedDigit())
        }
        .foregroundStyle(palette.secondary)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func actionRow(palette: ModelCardPalette) -> some View {
        if let downloading {
            VStack(alignment: .leading, spacing: 5) {
                Text("Downloading \(packName(downloading.entry))")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(palette.primary)
                DownloadProgressRow(
                    progress: downloading.progress,
                    fallbackTotal: downloading.entry.downloadSizeBytes,
                    isLit: isLit,
                    primaryColor: palette.primary,
                    secondaryColor: palette.secondary,
                    onCancel: { state.cancelDownload() }
                )
            }
        } else if let language, let entry = entry(for: language) {
            let installed = installedPacks.first { $0.id == entry.id }
            HStack(spacing: 8) {
                if tinyASRModel(for: language, models: installedPacks, catalog: entries) != nil {
                    if isLit && language == state.preferences.spokenLanguage {
                        InUseBadge(isDark: colorScheme == .dark, primaryColor: palette.primary)
                    } else {
                        modelActionButton("Use for \(language.displayName)", isLit: isLit, palette: palette) {
                            state.selectTinyASR(language)
                        }
                        .disabled(state.isBusyModelOp)
                    }
                } else {
                    // An older pack no longer matches the signed catalog, so it needs a new download.
                    let title = installed == nil ? "Download and use" : "Update and use"
                    if isLit {
                        modelActionButton(title, isLit: true, palette: palette) {
                            state.downloadModel(entry.id, thenUseTinyASR: language)
                        }
                        .disabled(state.isBusyModelOp)
                    } else {
                        HewnPrimaryButton(title) {
                            state.downloadModel(entry.id, thenUseTinyASR: language)
                        }
                        .disabled(state.isBusyModelOp)
                    }
                }
            }
            .frame(minHeight: 34, alignment: .leading)
        } else if isLit {
            InUseBadge(isDark: colorScheme == .dark, primaryColor: palette.primary)
                .frame(minHeight: 34, alignment: .leading)
        }
    }
}

private struct ParakeetModelCard: View {
    @ObservedObject var state: AppState
    let entry: ModelEntry?
    let installed: InstalledModel?
    let isLit: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var progress: DownloadProgressEvent? {
        guard let entry else { return nil }
        return state.activeDownloads[entry.id]
    }

    private var sizeBytes: UInt64? {
        installed?.downloadSizeBytes ?? entry?.downloadSizeBytes
    }

    var body: some View {
        let palette = ModelCardPalette(isLit: isLit, isDark: colorScheme == .dark, increasedContrast: contrast == .increased)
        SpeechCardShell(isLit: isLit, isExtra: false) {
            ZStack(alignment: .topTrailing) {
                VStack(alignment: .leading, spacing: 8) {
                    FlowTitleRow(trailingClearance: 32) {
                        Text("Parakeet")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(palette.primary)
                        if installed != nil && !state.workerStatus.whisperAvailable {
                            StatusBadge(text: "Worker missing", tone: .warn)
                        } else {
                            StatusBadge(text: "Recommended for English", tone: .warn)
                        }
                    }

                    Text("The fastest choice. Text appears almost as soon as you stop.")
                        .font(.system(size: 13))
                        .foregroundStyle(palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Text("English only. While it is in use, language settings are off.")
                        .font(.system(size: 13))
                        .foregroundStyle(palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if let sizeBytes {
                        Text(formatBytes(sizeBytes))
                            .font(.system(size: 12.5).monospacedDigit())
                            .foregroundStyle(palette.secondary)
                    }

                    Spacer(minLength: 0)

                    actionRow(palette: palette)
                        .padding(.top, 6)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

                ModelOverflowMenu(
                    accessibilityName: "Parakeet",
                    primaryColor: palette.primary
                ) {
                    if let installed {
                        singleModelMenuItems(installed, state: state)
                        Divider()
                    }
                    Button("Import a file…") {
                        state.importModelPrompt(kind: "speech")
                    }
                    .disabled(state.isBusyModelOp)
                }
                .offset(x: 6, y: -4)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(isLit ? .isSelected : [])
    }

    @ViewBuilder
    private func actionRow(palette: ModelCardPalette) -> some View {
        HStack(spacing: 8) {
            if let progress, let entry {
                DownloadProgressRow(
                    progress: progress,
                    fallbackTotal: entry.downloadSizeBytes,
                    isLit: isLit,
                    primaryColor: palette.primary,
                    secondaryColor: palette.secondary,
                    onCancel: { state.cancelDownload() }
                )
            } else if isLit {
                InUseBadge(isDark: colorScheme == .dark, primaryColor: palette.primary)
            } else if installed != nil {
                Button("Use Parakeet") {
                    state.selectParakeet(true)
                }
            } else if let entry {
                HewnPrimaryButton("Download and use") {
                    state.downloadModel(entry.id, thenUseParakeet: true)
                }
                .disabled(state.isBusyModelOp)
            }
        }
        .frame(minHeight: 34, alignment: .leading)
    }
}

private struct WhisperModelCard: View {
    @ObservedObject var state: AppState
    let smallEntry: ModelEntry?
    let largeEntry: ModelEntry?
    let status: SpeechModelStatus
    let isLit: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var largeDescription: String {
        if status.small == nil && status.large != nil {
            return "Every language, until you add Small"
        }
        return "Hindi, Kannada, Tamil and similar"
    }

    private var installedWhisperModels: [(label: String, model: InstalledModel)] {
        var items: [(String, InstalledModel)] = []
        if let small = status.small { items.append(("Small", small)) }
        if let large = status.large { items.append(("Large", large)) }
        if let imported = status.importedWhisper { items.append((imported.displayName, imported)) }
        return items
    }

    var body: some View {
        let palette = ModelCardPalette(isLit: isLit, isDark: colorScheme == .dark, increasedContrast: contrast == .increased)
        SpeechCardShell(isLit: isLit, isExtra: false) {
            ZStack(alignment: .topTrailing) {
                VStack(alignment: .leading, spacing: 8) {
                    FlowTitleRow(trailingClearance: 32) {
                        Text("Whisper")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(palette.primary)
                    }

                    Text("22 languages, and Hindi to English. Slower than Parakeet.")
                        .font(.system(size: 13))
                        .foregroundStyle(palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    VStack(spacing: 0) {
                        rowDivider(palette)
                        whisperRow(
                            title: "Small",
                            detail: "English, Spanish, French and most others",
                            entry: smallEntry,
                            installed: status.small,
                            palette: palette
                        )
                        rowDivider(palette)
                        whisperRow(
                            title: "Large",
                            detail: largeDescription,
                            entry: largeEntry,
                            installed: status.large,
                            palette: palette
                        )
                        if let imported = status.importedWhisper {
                            rowDivider(palette)
                            whisperRow(
                                title: imported.displayName,
                                detail: "Imported speech model",
                                entry: nil,
                                installed: imported,
                                palette: palette
                            )
                        }
                    }
                    .padding(.top, 2)

                    Spacer(minLength: 0)

                    actionRow(palette: palette)
                        .padding(.top, 6)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

                ModelOverflowMenu(
                    accessibilityName: "Whisper",
                    primaryColor: palette.primary
                ) {
                    let installed = installedWhisperModels
                    if installed.count == 1 {
                        singleModelMenuItems(installed[0].model, state: state)
                        Divider()
                    } else if installed.count > 1 {
                        // Submenus keep per-size actions unambiguous on macOS 13 as well.
                        ForEach(installed, id: \.model.id) { item in
                            Menu(item.label) {
                                singleModelMenuItems(item.model, state: state)
                            }
                        }
                        Divider()
                    }
                    Button("Import a file…") {
                        state.importModelPrompt(kind: "speech")
                    }
                    .disabled(state.isBusyModelOp)
                }
                .offset(x: 6, y: -4)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(isLit ? .isSelected : [])
    }

    private func rowDivider(_ palette: ModelCardPalette) -> some View {
        Rectangle()
            .fill(palette.rule)
            .frame(height: contrast == .increased ? 1 : 0.5)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func whisperRow(
        title: String,
        detail: String,
        entry: ModelEntry?,
        installed: InstalledModel?,
        palette: ModelCardPalette
    ) -> some View {
        let modelId = installed?.id ?? entry?.id
        let progress = modelId.flatMap { state.activeDownloads[$0] }
        let sizeBytes = installed?.downloadSizeBytes ?? entry?.downloadSizeBytes
        let isActive = isLit && installed != nil && status.activeWhisperId == installed?.id

        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(title)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(palette.primary)
                        if let sizeBytes {
                            Text(formatBytes(sizeBytes))
                                .font(.system(size: 12.5).monospacedDigit())
                                .foregroundStyle(palette.secondary)
                        }
                    }
                    Text(detail)
                        .font(.system(size: 12.5))
                        .foregroundStyle(palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if progress == nil {
                    if installed != nil {
                        if !state.workerStatus.whisperAvailable {
                            StatusBadge(text: "Worker missing", tone: .warn)
                        } else if isActive {
                            StatusBadge(text: "In use", tone: .ok)
                                .accessibilityAddTraits(.isSelected)
                        } else {
                            StatusBadge(text: "Ready", tone: .ok)
                        }
                    } else if let entry {
                        modelActionButton("Download", isLit: isLit, palette: palette) {
                            state.downloadModel(entry.id)
                        }
                        .disabled(state.isBusyModelOp)
                    }
                }
            }

            if let progress {
                DownloadProgressRow(
                    progress: progress,
                    fallbackTotal: entry?.downloadSizeBytes ?? 0,
                    isLit: isLit,
                    primaryColor: palette.primary,
                    secondaryColor: palette.secondary,
                    onCancel: { state.cancelDownload() }
                )
            }
        }
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func actionRow(palette: ModelCardPalette) -> some View {
        if isLit && !status.tinyASRSelected {
            HStack {
                InUseBadge(isDark: colorScheme == .dark, primaryColor: palette.primary)
            }
            .frame(minHeight: 34, alignment: .leading)
        } else if status.hasWhisper {
            HStack {
                Button("Use Whisper") {
                    state.selectParakeet(false)
                }
            }
            .frame(minHeight: 34, alignment: .leading)
        }
    }
}

// MARK: - Extras cards

private struct ExtraModelCard: View {
    @ObservedObject var state: AppState
    let title: String
    let detail: String
    let entry: ModelEntry?
    let installed: InstalledModel?
    let allowImport: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var progress: DownloadProgressEvent? {
        guard let entry else { return nil }
        return state.activeDownloads[entry.id]
    }

    private var metaText: String? {
        let bytes = installed?.downloadSizeBytes ?? entry?.downloadSizeBytes
        let rawName = entry?.displayName ?? installed?.displayName
        let shortName = rawName.map(shortModelName)
        switch (bytes, shortName) {
        case let (b?, n?) where !n.isEmpty:
            return "\(formatBytes(b)), \(n)"
        case let (b?, _):
            return formatBytes(b)
        case let (_, n?) where !n.isEmpty:
            return n
        default:
            return nil
        }
    }

    private var showMenu: Bool { installed != nil || allowImport }

    var body: some View {
        let palette = ModelCardPalette(isLit: false, isDark: colorScheme == .dark, increasedContrast: contrast == .increased)
        SpeechCardShell(isLit: false, isExtra: true) {
            ZStack(alignment: .topTrailing) {
                VStack(alignment: .leading, spacing: 8) {
                    FlowTitleRow(trailingClearance: showMenu ? 32 : 0) {
                        Text(title)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(palette.primary)
                        if installed != nil {
                            StatusBadge(
                                text: state.workerStatus.llamaAvailable ? "Ready" : "Worker missing",
                                tone: state.workerStatus.llamaAvailable ? .ok : .warn
                            )
                        }
                    }

                    Text(detail)
                        .font(.system(size: 13))
                        .foregroundStyle(palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Spacer(minLength: 0)

                    if let progress, let entry {
                        DownloadProgressRow(
                            progress: progress,
                            fallbackTotal: entry.downloadSizeBytes,
                            isLit: false,
                            primaryColor: palette.primary,
                            secondaryColor: palette.secondary,
                            onCancel: { state.cancelDownload() }
                        )
                        .padding(.top, 2)
                    } else {
                        HStack(spacing: 8) {
                            if let metaText {
                                Text(metaText)
                                    .font(.system(size: 12.5).monospacedDigit())
                                    .foregroundStyle(palette.secondary)
                            }
                            if installed == nil, let entry {
                                Button("Download") {
                                    state.downloadModel(entry.id)
                                }
                                .disabled(state.isBusyModelOp)
                            }
                        }
                        .frame(minHeight: 30, alignment: .leading)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

                if showMenu {
                    ModelOverflowMenu(
                        accessibilityName: title,
                        primaryColor: palette.primary
                    ) {
                        if let installed {
                            singleModelMenuItems(installed, state: state)
                            if allowImport { Divider() }
                        }
                        if allowImport {
                            Button("Import a file…") {
                                state.importModelPrompt(kind: "rewrite")
                            }
                            .disabled(state.isBusyModelOp)
                        }
                    }
                    .offset(x: 6, y: -4)
                }
            }
        }
    }
}

// MARK: - Shared card styling and helpers

/// Neutral inverted fills (#E1E5EB on dark, #191B20 on light) keep every text and status ink
/// above 5.4:1 contrast in all five themes, where several theme inks drop below 4.5:1.
private struct ModelCardPalette {
    let primary: Color
    let secondary: Color
    let rule: Color

    init(isLit: Bool, isDark: Bool, increasedContrast: Bool) {
        if isLit {
            if isDark {
                primary = Color(red: 0.067, green: 0.071, blue: 0.086)   // #111216
                secondary = increasedContrast
                    ? primary.opacity(0.88)
                    : Color(red: 0.278, green: 0.298, blue: 0.337)       // #474C56
                rule = Color.black.opacity(increasedContrast ? 0.38 : 0.17)
            } else {
                primary = Color(red: 0.945, green: 0.953, blue: 0.965)   // #F1F3F6
                secondary = increasedContrast
                    ? primary.opacity(0.88)
                    : Color(red: 0.706, green: 0.725, blue: 0.761)       // #B4B9C2
                rule = Color.white.opacity(increasedContrast ? 0.40 : 0.17)
            }
        } else {
            primary = Color.primary
            secondary = HewnPalette.secondaryInk(isDark: isDark, increasedContrast: increasedContrast)
            rule = HewnPalette.rule(isDark: isDark, increasedContrast: increasedContrast)
        }
    }

    static func litFill(isDark: Bool) -> Color {
        isDark
            ? Color(red: 0.882, green: 0.898, blue: 0.922)               // #E1E5EB
            : Color(red: 0.098, green: 0.106, blue: 0.125)               // #191B20
    }
}

private struct SpeechCardShell<Content: View>: View {
    let isLit: Bool
    let isExtra: Bool
    @ViewBuilder var content: () -> Content

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let isDark = colorScheme == .dark
        let increased = contrast == .increased
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let fill: Color = {
            if isExtra { return .clear }
            if isLit { return ModelCardPalette.litFill(isDark: isDark) }
            if reduceTransparency { return HewnPalette.cardBackground(isDark: isDark) }
            return isDark ? Color.white.opacity(0.05) : Color.white.opacity(0.62)
        }()
        let border: Color = {
            if isLit { return ModelCardPalette.litFill(isDark: isDark) }
            return HewnPalette.rule(isDark: isDark, increasedContrast: increased)
        }()

        content()
            .padding(.horizontal, 16)
            .padding(.vertical, isExtra ? 13 : 16)
            .background(fill, in: shape)
            .overlay(
                shape.strokeBorder(border, lineWidth: isLit || increased ? 1 : 0.75)
                    .allowsHitTesting(false)
            )
            // Flip colorScheme for nested StatusBadge and controls on the inverted card.
            .environment(\.colorScheme, isLit ? (isDark ? .light : .dark) : colorScheme)
    }
}

/// Places two cards side by side at equal height when both fit at `minColumnWidth`,
/// otherwise stacks them vertically. Uses exact proposed width on the first pass.
private struct TwoColumnCardLayout: Layout {
    let minColumnWidth: CGFloat
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let width = proposal.width ?? (minColumnWidth * CGFloat(subviews.count) + spacing * CGFloat(subviews.count - 1))
        if subviews.count == 2 && width >= minColumnWidth * 2 + spacing {
            let colWidth = (width - spacing) / 2
            let height = subviews
                .map { $0.sizeThatFits(ProposedViewSize(width: colWidth, height: nil)).height }
                .max() ?? 0
            return CGSize(width: width, height: height)
        }
        var totalHeight: CGFloat = 0
        for (idx, subview) in subviews.enumerated() {
            if idx > 0 { totalHeight += spacing }
            totalHeight += subview.sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        }
        return CGSize(width: width, height: totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        if subviews.count == 2 && bounds.width >= minColumnWidth * 2 + spacing {
            let colWidth = (bounds.width - spacing) / 2
            let rowHeight = subviews
                .map { $0.sizeThatFits(ProposedViewSize(width: colWidth, height: nil)).height }
                .max() ?? bounds.height
            let cellProposal = ProposedViewSize(width: colWidth, height: rowHeight)
            for (idx, subview) in subviews.enumerated() {
                let x = bounds.minX + CGFloat(idx) * (colWidth + spacing)
                subview.place(at: CGPoint(x: x, y: bounds.minY), proposal: cellProposal)
            }
            return
        }
        var y = bounds.minY
        for (idx, subview) in subviews.enumerated() {
            if idx > 0 { y += spacing }
            let h = subview.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil)).height
            subview.place(at: CGPoint(x: bounds.minX, y: y), proposal: ProposedViewSize(width: bounds.width, height: h))
            y += h
        }
    }
}

private struct FlowTitleRow<Content: View>: View {
    var trailingClearance: CGFloat = 0
    @ViewBuilder var content: () -> Content

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                content()
            }
            .fixedSize(horizontal: true, vertical: false)

            VStack(alignment: .leading, spacing: 3) {
                content()
            }
        }
        .padding(.trailing, trailingClearance)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct InUseBadge: View {
    let isDark: Bool
    let primaryColor: Color

    var body: some View {
        HStack(spacing: 7) {
            ZStack {
                Circle()
                    .fill(HewnPalette.positiveInk(isDark: !isDark))
                    .frame(width: 16, height: 16)
                Image(systemName: "checkmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(isDark ? Color.white : Color(red: 0.067, green: 0.071, blue: 0.086))
            }
            .accessibilityHidden(true)
            Text("In use")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(primaryColor)
        }
    }
}

private struct ModelOverflowMenu<MenuContent: View>: View {
    let accessibilityName: String
    let primaryColor: Color
    @ViewBuilder var content: () -> MenuContent

    var body: some View {
        Menu {
            content()
        } label: {
            Text("•••")
                .font(.system(size: 11.5, weight: .semibold))
                .tracking(1)
                .foregroundColor(primaryColor.opacity(0.82))
                .frame(width: 28, height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .tint(primaryColor.opacity(0.82))
        .fixedSize()
        .help("Manage \(accessibilityName)")
        .accessibilityLabel("Manage \(accessibilityName)")
    }
}

private struct DownloadProgressRow: View {
    let progress: DownloadProgressEvent
    let fallbackTotal: UInt64
    let isLit: Bool
    let primaryColor: Color
    let secondaryColor: Color
    let onCancel: () -> Void

    var body: some View {
        let total = progress.totalBytes ?? fallbackTotal
        let done = progress.bytesDownloaded ?? 0
        let fraction = total > 0 ? min(1.0, Double(done) / Double(total)) : 0
        VStack(alignment: .leading, spacing: 5) {
            ProgressView(value: fraction)
                .tint(primaryColor)
            HStack(spacing: 8) {
                Text("\(progress.state.capitalized): \(formatBytes(done)) / \(formatBytes(total))")
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(secondaryColor)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if isLit {
                    Button("Cancel", action: onCancel)
                        .buttonStyle(LitCardButtonStyle(primaryColor: primaryColor))
                        .controlSize(.small)
                } else {
                    Button("Cancel", action: onCancel)
                        .controlSize(.small)
                }
            }
        }
    }
}

@ViewBuilder
private func modelActionButton(
    _ title: String,
    isLit: Bool,
    palette: ModelCardPalette,
    action: @escaping () -> Void
) -> some View {
    if isLit {
        Button(title, action: action)
            .buttonStyle(LitCardButtonStyle(primaryColor: palette.primary))
    } else {
        Button(title, action: action)
    }
}

/// Secondary button styled against an explicit lit-card foreground so dynamic NSColors cannot
/// invert against the window appearance.
private struct LitCardButtonStyle: ButtonStyle {
    let primaryColor: Color
    @Environment(\.controlSize) private var size
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        configuration.label
            .font(.system(size: size == .small ? 11.5 : 13, weight: .semibold))
            .padding(.horizontal, size == .small ? 9 : 12)
            .padding(.vertical, size == .small ? 4 : 5)
            .foregroundStyle(primaryColor)
            .background(primaryColor.opacity(0.06), in: shape)
            .overlay(shape.strokeBorder(primaryColor.opacity(0.28), lineWidth: 1))
            .opacity(!enabled ? 0.45 : configuration.isPressed ? 0.76 : 1)
            .contentShape(Rectangle())
            .modifier(ControlMotion(pressed: configuration.isPressed))
    }
}

@MainActor
@ViewBuilder
private func singleModelMenuItems(_ model: InstalledModel, state: AppState) -> some View {
    Button("Check file") {
        state.verifyModel(model.id)
    }
    .disabled(state.isBusyModelOp)

    Button("Restore last version") {
        state.rollbackModel(model.id)
    }
    .disabled(state.isBusyModelOp)

    Divider()

    Button("Remove", role: .destructive) {
        state.removeModel(model.id)
    }
    .disabled(state.isBusyModelOp)
}

private func shortModelName(_ displayName: String) -> String {
    let withoutParens = displayName.split(separator: "(", maxSplits: 1).first
        .map { $0.trimmingCharacters(in: .whitespaces) } ?? displayName
    let words = withoutParens.split(separator: " ").map(String.init)
    var kept: [String] = []
    for word in words {
        if word.range(of: #"^E?\d+(?:\.\d+)?[MB]$"#, options: [.regularExpression, .caseInsensitive]) != nil {
            break
        }
        kept.append(word)
    }
    return kept.isEmpty ? withoutParens : kept.joined(separator: " ")
}
