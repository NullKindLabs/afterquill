import SwiftUI

/// Dictation home. The quill sits above the current status and primary action.
struct DictationView: View {
    @ObservedObject var state: AppState

    @Environment(\.hewnAccent) private var accent
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    @Environment(\.accessibilityReduceTransparency) private var solidSurfaces
    @Environment(\.hewnWindowVisible) private var windowVisible
    @State private var scrollProgress: CGFloat = 0
    private var scrolled: Bool { scrollProgress > 0.01 }
    @State private var page: Page = .more
    @FocusState private var focusedPage: Page?
    @State private var detailHeight: CGFloat = 360
    @State private var openedAt = Date.distantPast
    @State private var workEndedAt = Date.distantPast
    /// The last result the user already had on screen when a card opened or closed for it.
    @State private var seenOutcome: String?
    @AppStorage("afterquill.reviewBeforeInsert") private var reviewBeforeInsert = false
    @AppStorage(PromptButtonPreference.enabledKey) private var promptEnabled = PromptButtonPreference.defaultEnabled
    @AppStorage("hewn.recordingStartSound") private var recordingStartSound = true
    @AppStorage(AudioInputDevices.defaultsKey) private var preferredMicrophoneUID = ""
    private var inputDevices: [AudioInputDevice] { inputSnapshot?.devices ?? [] }
    @State private var inputSnapshot: AudioInputDeviceSnapshot?
    @State private var microphoneDiscovery = MicrophoneDiscoveryState()
    @State private var settingsPresentation = DictationSettingsPresentationState()
    @FocusState private var focusedControl: DictationHomeFocus?

    var body: some View {
        GeometryReader { proxy in
            let layout = HomeLayout(paneWidth: proxy.size.width, paneHeight: proxy.size.height)
            let readiness = readinessItems

            ScrollViewReader { scrollProxy in
                ScrollView {
                    Group {
                        if layout.wide {
                            HStack(alignment: .top, spacing: HomeLayout.gap) {
                                primary(layout)
                                controls(layout, readiness, scrollProxy: scrollProxy)
                                    .padding(22)
                                    .frame(width: layout.panelWidth)
                                    .background { panelSurface(.thinMaterial) }
                                    .padding(.top, layout.panelTopOffset)
                            }
                        } else {
                            VStack(alignment: .leading, spacing: 22) {
                                primary(layout)
                                hairline
                                tiles(layout, readiness, scrollProxy: nil)
                            }
                        }
                    }
                    .frame(width: layout.totalWidth, alignment: .leading)
                    .padding(.top, layout.topPadding)
                    .padding(.bottom, 28)
                    .frame(maxWidth: .infinity)
                    .id(DictationSettingsIDs.workspaceTop)
                    .background(GeometryReader { content in
                        Color.clear.preference(key: HomeScrollKey.self,
                            value: min(1, max(0, -content.frame(in: .named("homePane")).minY / max(1, content.size.height - proxy.size.height))))
                    })
                }
                .coordinateSpace(name: "homePane")
                .disabled(!layout.wide && showsFloatingDetail)
                .accessibilityHidden(!layout.wide && showsFloatingDetail)
                .onPreferenceChange(HomeScrollKey.self) { scrollProgress = $0 }
                .overlay(alignment: .topTrailing) {
                    if !solidSurfaces && !state.effectiveReduceMotion {
                        LinearGradient(colors: [.clear, accent.theme.ink(colorScheme == .dark).opacity(0.7), .clear], startPoint: .top, endPoint: .bottom)
                            .frame(width: 2, height: 98)
                            .shadow(color: accent.theme.ink(colorScheme == .dark).opacity(0.5), radius: 7)
                            .offset(x: -13, y: 58 + (0.18 + 0.82 * scrollProgress) * max(0, proxy.size.height - 162))
                            .animation(.easeOut(duration: 0.16), value: scrollProgress)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .overlay(alignment: .top) {
                    if state.activeSession != nil {
                        navigation
                            .padding(.horizontal, layout.navMargin)
                            .frame(maxWidth: .infinity)
                            .frame(height: 46)
                            .background {
                                if scrolled {
                                    if solidSurfaces { Color(nsColor: .windowBackgroundColor) }
                                    else { Rectangle().fill(.ultraThinMaterial) }
                                }
                            }
                            .overlay(alignment: .bottom) { if scrolled { hairline } }
                            .animation(state.effectiveReduceMotion ? nil : .easeOut(duration: 0.18), value: scrolled)
                    }
                }
                .overlay {
                    // The container scopes the fade to the card. The recorder behind it never animates.
                    ZStack {
                        if !layout.wide && settingsPresentation.isExpanded {
                            floatingDetail(readiness, paneHeight: proxy.size.height)
                                // Recording hides the card instead of closing it, so typing in it is kept.
                                .opacity(showsFloatingDetail ? 1 : 0)
                                .disabled(!showsFloatingDetail)
                                .allowsHitTesting(showsFloatingDetail)
                                .accessibilityHidden(!showsFloatingDetail)
                                .transition(.opacity)
                        }
                    }
                    .animation(state.effectiveReduceMotion ? nil : .easeOut(duration: 0.16), value: settingsPresentation.isExpanded)
                    .animation(state.effectiveReduceMotion ? nil : .easeOut(duration: 0.12), value: showsFloatingDetail)
                }
                .onChange(of: isRecording || isWriting) { if !$0 { workEndedAt = Date() } }
                .onChange(of: outcomeID) { id in
                    guard let id, id != seenOutcome else { return }
                    seenOutcome = id
                    // Never cover the result: it can offer Copy, Retry or Recover speech.
                    if !layout.wide { closeDetail(nil) }
                }
                .onAppear {
                    refreshInputDevices()
                    let token = state.dictationSettingsRevealRequest?.token
                    let update = settingsPresentation.handleAppear(revealToken: token)
                    applySettingsUpdate(update, scrollProxy: scrollProxy)
                }
                .onChange(of: state.dictationSettingsRevealRequest) { request in
                    guard let request else { return }
                    let update = settingsPresentation.applyRevealRequest(token: request.token)
                    applySettingsUpdate(update, scrollProxy: scrollProxy)
                }
                .onDisappear {
                    microphoneDiscovery.invalidate()
                    settingsPresentation.handleDisappear()
                }
            }
        }
    }

    private func primary(_ layout: HomeLayout) -> some View {
        VStack(spacing: 0) {
            hero(layout)
            actionRow.padding(.top, 20)
            notice
        }
        .frame(width: layout.contentWidth)
    }

    private enum Page: String, Hashable {
        case microphone = "Microphone", speech = "Speech", cleanup = "Cleanup", output = "Output"
        case setup = "Setup", more = "More settings"

        var symbol: String {
            switch self {
            case .microphone: "mic"
            case .speech: "waveform"
            case .cleanup: "wand.and.stars"
            case .output: "text.cursor"
            case .setup: "checkmark.circle"
            case .more: "slider.horizontal.3"
            }
        }
    }

    private func controls(
        _ layout: HomeLayout,
        _ readiness: ReadinessSummary,
        scrollProxy: ScrollViewProxy
    ) -> some View {
        Group {
            if settingsPresentation.isExpanded {
                detail(readiness, scrollProxy: scrollProxy)
            } else {
                tiles(layout, readiness, scrollProxy: scrollProxy)
            }
        }
    }

    private var showsFloatingDetail: Bool {
        settingsPresentation.isExpanded && !isRecording && !isWriting
    }

    private func panelSurface(_ material: Material) -> some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        return ZStack {
            if solidSurfaces { shape.fill(Color(nsColor: .controlBackgroundColor)) }
            else {
                // Carries the chosen theme, so the panel belongs to the page behind it.
                shape.fill(material)
                shape.fill(accent.theme.base(colorScheme == .dark).opacity(0.62))
                shape.fill(accent.theme.ink(colorScheme == .dark).opacity(0.05))
            }
            shape.strokeBorder(Color.primary.opacity(contrast == .increased ? 0.5 : 0.13))
        }
    }

    /// Without room for a side panel, one setting floats above the still quill.
    private func floatingDetail(
        _ readiness: ReadinessSummary,
        paneHeight: CGFloat
    ) -> some View {
        ZStack {
            Color.black.opacity(colorScheme == .dark ? 0.55 : 0.2)
                .contentShape(Rectangle())
                .onTapGesture {
                    // The second click of a double-click on a tile lands here.
                    guard Date().timeIntervalSince(openedAt) > 0.35 else { return }
                    closeDetail(nil)
                }
                .accessibilityHidden(true)
            // One scroll view that follows its content. Swapping layouts would drop typed text and focus.
            let limit = max(240, paneHeight - 56)
            ScrollView {
                detail(readiness, scrollProxy: nil)
                    .padding(22)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { detailHeight = $0 }
            }
            .scrollDisabled(detailHeight <= limit)
            .frame(width: 440, height: min(detailHeight, limit))
            .background { panelSurface(.regularMaterial) }
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.45 : 0.18), radius: 30, y: 12)
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isModal)
        }
    }

    private func closeDetail(_ scrollProxy: ScrollViewProxy?) {
        guard settingsPresentation.isExpanded else { return }
        applySettingsUpdate(settingsPresentation.toggle(), scrollProxy: scrollProxy)
    }

    /// Identifies a finished dictation whose notice has something to act on.
    private var outcomeID: String? {
        guard let session = state.activeSession, session.receipt != nil || session.stage == .error else { return nil }
        return session.id
    }

    private func detail(_ readiness: ReadinessSummary, scrollProxy: ScrollViewProxy?) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            ZStack {
                Text(page.rawValue)
                    .font(.system(size: 14, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                HStack {
                    Button {
                        // The Escape that cancels a recording must not close the page too.
                        guard Date().timeIntervalSince(workEndedAt) > 0.3 else { return }
                        closeDetail(scrollProxy)
                    } label: {
                        Label("Back", systemImage: "chevron.left")
                    }
                    // Escape cancels a recording first.
                    .keyboardShortcut(isRecording || isWriting ? nil : .cancelAction)
                    .focused($focusedControl, equals: .dictationSettingsDisclosure)
                    .accessibilityLabel("Back to dictation settings")
                    Spacer()
                }
            }
            .id(DictationSettingsIDs.disclosure)
            hairline.id(DictationSettingsIDs.firstPreference)
            pageBody(readiness)
                .toggleStyle(.switch)
                .controlSize(.small)
                // The deeper ink keeps the white knob distinct in Dark, where the accent is pale.
                .tint(accent.palette(isDark: false).primaryFill)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func tiles(
        _ layout: HomeLayout,
        _ readiness: ReadinessSummary,
        scrollProxy: ScrollViewProxy?
    ) -> some View {
        func open(_ target: Page) {
            page = target
            guard !settingsPresentation.isExpanded else { return }
            openedAt = Date()
            seenOutcome = outcomeID
            applySettingsUpdate(settingsPresentation.toggle(), scrollProxy: scrollProxy)
        }

        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                let issue = readiness.attention.first
                Button { open(.setup) } label: {
                    Group {
                        if let issue, !layout.wide {
                            // One line keeps the tiles above the fold.
                            let more = readiness.attention.count - 1
                            Label("\(issue.title): \(issue.status.lowercased())" + (more > 0 ? "  +\(more)" : ""),
                                  systemImage: "exclamationmark.triangle")
                                .foregroundStyle(HewnPalette.cautionInk(isDark: colorScheme == .dark))
                        } else if readiness.attention.isEmpty {
                            Label(readiness.copyOnly ? accessibilityCopy.status : "Setup ready",
                                  systemImage: readiness.copyOnly ? "doc.on.doc" : Page.setup.symbol)
                                .foregroundStyle(readiness.copyOnly ? Color.secondary : HewnPalette.positiveInk(isDark: colorScheme == .dark))
                        } else {
                            Label("Setup (\(readiness.attention.count))", systemImage: "exclamationmark.triangle")
                                .foregroundStyle(HewnPalette.cautionInk(isDark: colorScheme == .dark))
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                }
                .focused($focusedPage, equals: .setup)
                .help("Check setup and permissions")
                if let issue, !layout.wide, let title = issue.actionTitle {
                    Button(title, action: issue.action)
                        .buttonStyle(GlassButtonStyle())
                        .controlSize(.small)
                        .accessibilityLabel(issue.actionLabel)
                }
                Spacer()
                Button { open(.more) } label: {
                    Label("More", systemImage: Page.more.symbol)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                }
                .focused($focusedPage, equals: .more)
                .help("Shortcut, model memory and typed test")
            }
            .buttonStyle(QuillControlStyle())
            .font(.system(size: 13, weight: .medium))
            .padding(.horizontal, -4)
            if layout.wide, let issue = readiness.attention.first {
                readinessRow(issue, prominent: true)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: layout.tileColumns), spacing: 10) {
                tile(.microphone, microphoneSummary, open)
                tile(.speech, speechSummary, open)
                tile(.cleanup, cleanupSummary, open)
                tile(.output, outputSummary(readiness), open)
            }
        }
    }

    private var accessibilityCopy: AccessibilityReadinessCopy {
        AccessibilityReadinessCopy.make(
            accessibilityGranted: state.permissions.accessibility,
            copyToClipboard: state.appSettings.copyDictationToClipboard
        )
    }

    private var speechSummary: String {
        guard state.speechModelInstalled != nil else { return "Choose a model" }
        let spoken = state.activePreferences.spokenLanguage.displayName
        switch effectiveOutputMode(for: state.activePreferences) {
        case .plain:
            switch state.speechStatus.engine {
            case .tinyASR: return "TinyASR · \(spoken)"
            case .parakeet: return "Parakeet · English"
            case .whisper: return "Whisper · \(spoken)"
            case nil: return "Choose a model"
            }
        case .translateToEnglish: return "\(spoken) → English"
        case .hinglish: return "\(spoken) → Hinglish"
        }
    }

    private var cleanupSummary: String {
        guard state.removesHesitations else { return "Off" }
        let prefs = state.activePreferences
        return prefs.spokenLanguage == .en && effectiveOutputMode(for: prefs) == .plain
            ? "Remove fillers" : "English only"
    }

    /// Suggested edits open Review whatever the saved choice is. Same condition as `wantsRewrite`
    /// in `AppState`: translated and Hinglish text gets no edits, so it follows the choice.
    private var editsForceReview: Bool {
        state.appSettings.rewriteEnabled && state.rewriteModelInstalled != nil
            && state.workerStatus.llamaAvailable
            && effectiveOutputMode(for: state.activePreferences) == .plain
    }

    private var reviewsFirst: Bool { reviewBeforeInsert || editsForceReview }

    private func outputSummary(_ readiness: ReadinessSummary) -> String {
        if reviewsFirst { return "Review first" }
        if readiness.copyOnly { return accessibilityCopy.status }
        return state.appSettings.copyDictationToClipboard ? "Insert + copy" : "Insert text"
    }

    private func tile(_ target: Page, _ value: String, _ open: @escaping (Page) -> Void) -> some View {
        let tint = accent.theme.ink(colorScheme == .dark)
        return Button { open(target) } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Image(systemName: target.symbol)
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(tint)
                        .frame(height: 21)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .quietInk()
                }
                .padding(.bottom, 7)
                Text(target.rawValue).font(.system(size: 14, weight: .semibold))
                Text(value).font(.system(size: 12)).quietInk().lineLimit(1).truncationMode(.middle)
            }
            .padding(12)
            .settingsWater(accent: tint, reduceMotion: state.effectiveReduceMotion,
                           enabled: windowVisible && !isRecording && !isWriting)
        }
        .buttonStyle(.plain)
        .focused($focusedPage, equals: target)
        .accessibilityLabel(target.rawValue)
        .accessibilityValue(value)
        .help(value)
    }

    @ViewBuilder private func pageBody(_ readiness: ReadinessSummary) -> some View {
        switch page {
        case .microphone:
            microphoneList
            hairline
            bluetoothMicrophoneRow
            recordingSoundRow
        case .speech:
            speechControls
        case .cleanup:
            HesitationSettings(state: state)
        case .output:
            outputControls(readiness)
        case .setup:
            ForEach(readiness.all) { item in
                readinessRow(item, prominent: item.level == .attention)
            }
        case .more:
            pushToTalkRow
            hairline
            warmSpeechHelperRow
            hairline
            Text("Try it by typing").font(.system(size: 13, weight: .medium))
            HStack {
                TextField("Type a sentence…", text: $state.typedInput)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { if !typedInputIsEmpty { state.runTypedPreview() } }
                    .accessibilityLabel("Test sentence")
                Button("Preview") { state.runTypedPreview() }.disabled(typedInputIsEmpty)
            }
        }
    }

    @ViewBuilder private var speechControls: some View {
        let status = state.speechStatus
        let packs = state.installedModels.filter { $0.isTinyASR }
        if [status.parakeet != nil, status.hasWhisper, !packs.isEmpty].filter({ $0 }).count > 1 {
            HStack(spacing: 10) {
                if !packs.isEmpty {
                    choice("waveform", "TinyASR", "Fast dictation", selected: status.tinyASRSelected) {
                        let language = state.preferences.spokenLanguage
                        if tinyASRModel(for: language, models: packs, catalog: state.catalog?.models ?? []) != nil {
                            state.selectTinyASR(language)
                        } else {
                            openModels()
                        }
                    }
                }
                if status.parakeet != nil {
                    choice("bolt", "Parakeet", "Fast English", selected: state.isEnglishOnly) { state.selectParakeet(true) }
                }
                if status.hasWhisper {
                    choice("globe", "Whisper", "Many languages", selected: status.engine == .whisper && !status.tinyASRSelected) {
                        state.selectParakeet(false)
                    }
                }
            }
            .disabled(isRecording || isWriting || state.isBusyModelOp)
        }
        if !state.isEnglishOnly && (state.speechModelInstalled != nil || status.tinyASRSelected) {
            LanguagePicker(label: "You speak", selection: spokenLanguage, choices: SpokenLanguage.allCases) {
                $0.pickerLabel(withLargeModel: state.hasLargeSpeechModel && !state.usesTinyASR($0))
            }
        }
        HStack {
            Text(state.speechModelInstalled?.displayName ?? "No model installed")
                .font(.system(size: 12))
                .quietInk()
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            if state.speechModelInstalled != nil {
                Button("Languages") { state.selectDestination(.languages) }
            }
            Button("Models") { openModels() }
        }
    }

    @ViewBuilder private func outputControls(_ readiness: ReadinessSummary) -> some View {
        HStack(spacing: 10) {
            choice(readiness.copyOnly ? "doc.on.doc" : "text.cursor",
                   readiness.copyOnly ? accessibilityCopy.status : "Insert",
                   readiness.copyOnly ? "Needs Accessibility" : "At your cursor",
                   selected: !reviewsFirst) { reviewBeforeInsert = false }
                .disabled(editsForceReview)
            choice("text.magnifyingglass", "Review", "Check it first", selected: reviewsFirst) { reviewBeforeInsert = true }
        }
        if readiness.copyOnly {
            Button(accessibilityCopy.allowButtonTitle) { state.requestAccessibilityPermission() }
                .accessibilityLabel(accessibilityCopy.allowButtonLabel)
        }
        hairline
        copyToClipboardRow
        promptsRow
        rewritesRow
    }

    /// One of the mutually exclusive options, shown side by side.
    private func choice(
        _ symbol: String, _ title: String, _ caption: String,
        selected: Bool, action: @escaping () -> Void
    ) -> some View {
        let tint = accent.theme.ink(colorScheme == .dark)
        return Button(action: action) {
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Image(systemName: symbol)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(tint)
                        .frame(height: 20)
                    Spacer()
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 14))
                        .foregroundStyle(selected ? tint : Color.primary.opacity(0.35))
                }
                .padding(.bottom, 5)
                Text(title).font(.system(size: 13.5, weight: .semibold)).lineLimit(1)
                Text(caption).font(.system(size: 12)).quietInk().lineLimit(1)
            }
            .padding(12)
            .settingsWater(accent: tint, reduceMotion: state.effectiveReduceMotion,
                           enabled: windowVisible && !isRecording && !isWriting, selected: selected)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title), \(caption)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var microphoneSummaryItems: [DictationMicrophoneSummaryItem] {
        inputDevices.map {
            DictationMicrophoneSummaryItem(
                uid: $0.uid,
                displayLabel: $0.displayLabel,
                isBuiltIn: $0.isBuiltIn
            )
        }
    }

    private var microphoneSummary: String {
        DictationSettingsSummary.microphoneLabel(
            preferredUID: preferredMicrophoneUID,
            devices: microphoneSummaryItems,
            devicesLoaded: microphoneDiscovery.hasResult
        )
    }

    /// Coalesced off-main discovery. Never writes the preferred microphone UID.
    private func refreshInputDevices() {
        guard let generation = microphoneDiscovery.requestRefresh() else { return }
        discoverInputDevices(generation: generation)
    }

    private func discoverInputDevices(generation: UInt64) {
        Task { @MainActor in
            let snapshot = await Task.detached(priority: .userInitiated) {
                AudioInputDeviceSnapshot.discover()
            }.value
            switch microphoneDiscovery.complete(generation: generation) {
            case .stale:
                return
            case .accepted(let nextGeneration):
                inputSnapshot = snapshot
                if let nextGeneration {
                    discoverInputDevices(generation: nextGeneration)
                }
            }
        }
    }

    private func applySettingsUpdate(
        _ update: DictationSettingsUpdate,
        scrollProxy: ScrollViewProxy?
    ) {
        if let token = update.consumedRevealToken {
            page = .more
            state.consumeDictationSettingsReveal(token: token)
        }
        if update.isExpanded && page == .microphone {
            refreshInputDevices()
        }
        if update.shouldFocusDisclosure {
            DispatchQueue.main.async {
                if update.isExpanded { focusedControl = .dictationSettingsDisclosure }
                else { focusedPage = page }
            }
        }
        guard let scrollProxy, let command = update.scrollCommand else { return }
        let reduceMotion = state.effectiveReduceMotion
        DispatchQueue.main.async {
            guard self.settingsPresentation.shouldExecuteScroll(command: command) else { return }
            let scrollBlock = {
                switch command.anchor {
                case .top:
                    scrollProxy.scrollTo(command.targetID, anchor: .top)
                case .minimum:
                    scrollProxy.scrollTo(command.targetID, anchor: nil)
                case .belowTopOverlay:
                    scrollProxy.scrollTo(command.targetID, anchor: UnitPoint(x: 0.5, y: 0.14))
                }
            }
            if reduceMotion {
                scrollBlock()
            } else {
                withAnimation(.easeOut(duration: 0.18), scrollBlock)
            }
        }
    }

    private var pushToTalkRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                KeyCap(text: "⌥ Option").fixedSize()
                VStack(alignment: .leading, spacing: 1) {
                    Text("Hold to talk").font(.system(size: 13, weight: .medium))
                    Text("Double-tap for hands-free · Esc cancels")
                        .font(.system(size: 12))
                        .quietInk()
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if state.hotkeyActive { StatusBadge(text: "Active", tone: .ok).fixedSize() }
            }
            if !state.hotkeyActive {
                HewnPrimaryButton("Enable Option shortcut") { state.enableOptionShortcut() }
                    .controlSize(.small)
            }
        }
    }

    /// Icon, name and one short line, with every switch on the same right edge.
    private func switchRow(_ symbol: String, _ title: String, _ caption: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            HStack(spacing: 11) {
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(accent.theme.ink(colorScheme == .dark))
                    .frame(width: 20)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 13, weight: .medium))
                    Text(caption)
                        .font(.system(size: 12))
                        .quietInk()
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var promptsRow: some View {
        switchRow("sparkles", "Offer Prompt", "Sharpen a draft after inserting", isOn: $promptEnabled)
            .onChange(of: promptEnabled) { if !$0 { state.promptPanel.dismiss() } }
    }

    private var recordingSoundRow: some View {
        switchRow("speaker.wave.2", "Start sound", "Hear when recording begins", isOn: $recordingStartSound)
    }

    private var bluetoothMicrophoneRow: some View {
        let row = BluetoothMicrophoneToggle.resolve(
            isOn: state.appSettings.avoidBluetoothMicrophone,
            preferredUID: preferredMicrophoneUID
        )
        return switchRow(
            "headphones", BluetoothMicrophoneToggle.title,
            row.isEnabled ? "Prefer another mic when there is one" : "Only with System default",
            isOn: Binding(
                get: { state.appSettings.avoidBluetoothMicrophone },
                set: { state.setAvoidBluetoothMicrophone($0) }
            )
        )
        .help(row.detail)
        .disabled(!row.isEnabled)
    }

    /// The microphone System default records from right now.
    private var systemDefaultDetail: String {
        guard microphoneDiscovery.hasResult else { return "Checking…" }
        if state.appSettings.avoidBluetoothMicrophone, let standIn = inputSnapshot?.standIn {
            return standIn.displayLabel
        }
        return inputSnapshot?.defaultInput?.displayLabel ?? "No microphone found"
    }

    private var microphoneList: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text("Record from")
                    .font(.system(size: 12, weight: .medium))
                    .quietInk()
                Spacer()
                if microphoneDiscovery.isDiscovering {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Checking microphones")
                }
                Button { refreshInputDevices() } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Refresh microphones")
                .accessibilityLabel("Refresh microphones")
            }
            microphoneOption("", "desktopcomputer", DictationSettingsSummary.systemDefaultLabel, systemDefaultDetail)
            ForEach(inputDevices) { device in
                microphoneOption(
                    device.uid,
                    device.isBuiltIn ? "laptopcomputer" : device.isBluetooth ? "headphones" : "mic",
                    device.name,
                    device.isBuiltIn ? "Built-in" : device.isBluetooth ? "Bluetooth" : nil
                )
            }
            // A pinned microphone that is gone stays selected until the user picks another.
            if !preferredMicrophoneUID.isEmpty && !inputDevices.contains(where: { $0.uid == preferredMicrophoneUID }) {
                microphoneOption(
                    preferredMicrophoneUID, "mic.slash",
                    DictationSettingsSummary.pickerFallbackLabel(devicesLoaded: microphoneDiscovery.hasResult),
                    microphoneDiscovery.hasResult ? "Reconnect it or choose another" : nil
                )
            }
        }
    }

    private func microphoneOption(_ uid: String, _ symbol: String, _ name: String, _ caption: String?) -> some View {
        let selected = preferredMicrophoneUID == uid
        let tint = accent.theme.ink(colorScheme == .dark)
        return Button {
            preferredMicrophoneUID = uid
            state.setPreferredMicrophoneUID(uid)
        } label: {
            HStack(spacing: 11) {
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(tint)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).font(.system(size: 13, weight: selected ? .semibold : .regular))
                    if let caption { Text(caption).font(.system(size: 12)).quietInk() }
                }
                .lineLimit(1)
                .truncationMode(.middle)
                Spacer(minLength: 8)
                Image(systemName: "checkmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(tint)
                    .opacity(selected ? 1 : 0)
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 42)
            .background(tint.opacity(selected ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(QuillControlStyle())
        .padding(.horizontal, -10)
        .accessibilityLabel([name, caption].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var rewritesRow: some View {
        switchRow("pencil.and.outline", "Suggested edits",
                  state.rewriteModelInstalled == nil ? "Needs a local edit model" : "Opens Review for same-language text",
                  isOn: Binding(
                      get: { state.appSettings.rewriteEnabled },
                      set: { enabled in
                          var next = state.appSettings
                          next.rewriteEnabled = enabled
                          state.saveAppSettings(next)
                      }
                  ))
    }

    private var copyToClipboardRow: some View {
        switchRow("doc.on.clipboard", "Keep on clipboard", "Off restores what you had copied",
                  isOn: Binding(
                      get: { state.appSettings.copyDictationToClipboard },
                      set: { state.setCopyDictationToClipboard($0) }
                  ))
            .disabled(state.settingsReadFailed)
    }

    private var warmSpeechHelperRow: some View {
        VStack(alignment: .leading, spacing: 14) {
            switchRow("bolt", "Fast start", "Keeps the model in memory (experimental)", isOn: Binding(
                get: { state.appSettings.warmSpeechHelper },
                set: { state.setWarmSpeechHelper($0) }
            ))
            if state.appSettings.warmSpeechHelper {
                HStack(spacing: 11) {
                    Image(systemName: "timer")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(accent.theme.ink(colorScheme == .dark))
                        .frame(width: 20)
                        .accessibilityHidden(true)
                    Text("Unload model").font(.system(size: 13, weight: .medium))
                    Spacer(minLength: 8)
                    Picker("Unload model", selection: Binding(
                        get: { state.appSettings.effectiveWarmHelperIdleSecs },
                        set: { state.setWarmHelperIdleSecs($0) }
                    )) {
                        Text("When memory is low").tag(0)
                        Text("After 30 seconds").tag(30)
                        Text("After 90 seconds").tag(90)
                        Text("After 5 minutes").tag(300)
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
        }
        .disabled(state.speechModelInstalled == nil)
    }

    // MARK: - Top navigation

    private var navigation: some View {
        HStack(spacing: 18) {
            Spacer(minLength: 0)
            if state.activeSession != nil {
                Button("Open Review") { state.selectDestination(.review) }
            }
        }
        .buttonStyle(QuillControlStyle())
        .font(.system(size: 13))
    }

    // MARK: - Hero

    private func hero(_ layout: HomeLayout) -> some View {
        VStack(spacing: 16) {
            QuillWaveform(
                pose: pose,
                ink: accent.theme.ink(colorScheme == .dark),
                reduceMotion: state.effectiveReduceMotion,
                voiceLevel: { state.indicatorSample(at: $0).current }
            )
            .animation(
                windowVisible && !state.effectiveReduceMotion ? .spring(response: 0.55, dampingFraction: 0.82) : nil,
                value: pose
            )
            .frame(width: layout.quillWidth, height: layout.quillHeight)
            .shadow(color: accent.theme.ink(colorScheme == .dark).opacity(0.15), radius: 15)
            .accessibilityHidden(true)

            Text(headlineLines.joined(separator: " "))
                .font(HewnTypography.display(layout.headlineSize))
                .tracking(-0.7)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
        }
    }

    // MARK: - Primary action & shortcut

    @ViewBuilder
    private var actionRow: some View {
        VStack(spacing: 14) {
            actionButtons
            shortcutSummary
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        HStack(spacing: 10) {
            if isRecording {
                if state.isCaptureStarting {
                    Button("Cancel") {
                        state.cancelActiveDictation()
                    }
                    .controlSize(.large)
                    .fixedSize()
                } else {
                    Button("Stop & transcribe") {
                        state.stopAndProcessDictation()
                    }
                    .buttonStyle(GlassButtonStyle(recording: true))
                    .tint(.red)
                    .controlSize(.large)
                    .fixedSize()
                }
            } else {
                let needsModel = state.speechModelInstalled == nil
                HewnPrimaryButton(needsModel ? "Choose a model" : "Start dictation") {
                    if needsModel { openModels() } else { state.startDictation(triggerMode: "toggle") }
                }
                .controlSize(.large)
                .disabled(isWriting)
                .fixedSize()
                // Esc needs a permission that some people do not give, and the large speech
                // model can take minutes on a slow Mac.
                if state.activeSession?.stage == .transcribing {
                    Button("Cancel") { state.cancelActiveDictation() }
                        .controlSize(.large)
                        .fixedSize()
                }
            }
        }
    }

    @ViewBuilder
    private var shortcutSummary: some View {
        if !isRecording && !isWriting && state.hotkeyActive && state.speechModelInstalled != nil {
            HStack(spacing: 8) {
                KeyCap(text: "Option")
                Text("Hold to speak · Double-tap for hands-free")
                    .font(.system(size: 13))
                    .quietInk()
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Hold Option to speak, release to finish. Double-tap for hands-free. Escape cancels.")
            .help("Release Option to finish. Press Escape to cancel.")
        } else {
            Text(guidance)
                .font(.system(size: 13))
                .lineSpacing(2)
                .quietInk()
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 420)
        }
    }

    // MARK: - Session state

    private var isRecording: Bool {
        state.activeSession?.stage == .recording
    }

    private var isWriting: Bool {
        switch state.activeSession?.stage {
        case .transcribing, .rendering, .inserting: return true
        default: return false
        }
    }

    private var pose: QuillWaveform.Pose {
        if isRecording { return .listening }
        if isWriting { return .writing }
        if let receipt = state.activeSession?.receipt {
            return receipt.outcome == .manualOnly ? .folded : .open
        }
        switch state.activeSession?.stage {
        case .error, .cancelled: return .folded
        default: return .open
        }
    }

    private var headlineLines: [String] {
        if isRecording {
            if state.isCaptureStarting { return ["Starting", "microphone…"] }
            return state.isHandsFreeRecording ? ["Listening,", "hands-free."] : ["Listening."]
        }
        if isWriting { return ["Writing", "it down."] }
        if let receipt = state.activeSession?.receipt {
            if receipt.insertionSucceeded {
                if receipt.clipboardWriteFailed { return ["Inserted,", "not copied."] }
                return ["Inserted."]
            }
            if receipt.pasteWasSent { return ["Paste sent."] }
            if receipt.outcome == .unconfirmed { return ["Check", "the field."] }
            return receipt.copiedToClipboard ? ["Copied."] : ["Not inserted."]
        }
        switch state.activeSession?.stage {
        case .error: return ["Dictation", "stopped."]
        case .cancelled: return ["Cancelled."]
        default: return [state.speechModelInstalled == nil ? "Add a speech model." : "Ready to listen."]
        }
    }

    private var guidance: String {
        if isRecording {
            if state.isCaptureStarting {
                return "Waiting for audio from your microphone · Esc cancels."
            }
            guard state.hotkeyActive else { return "Click Stop when you finish speaking." }
            if state.isHandsFreeRecording {
                return "Tap Option once to finish · Esc cancels."
            }
            if state.activeSession?.triggerMode == "hold" {
                return "Release Option to finish · Esc cancels."
            }
            return "Click Stop when you finish speaking · Esc cancels."
        }
        if isWriting { return "Working on this Mac." }
        if state.speechModelInstalled == nil { return "Your voice stays on this Mac." }
        return "Turn on the Option shortcut in Setup to dictate in any app."
    }

    // MARK: - Receipts and errors

    @ViewBuilder
    private var notice: some View {
        let isDark = colorScheme == .dark
        if let receipt = state.activeSession?.receipt {
            // Keep a renderer warning visible after delivery instead of hiding it in Review.
            let warning = state.activeSession?.renderResult?.warnings.first?.message
            let message = [receipt.detail, warning].compactMap { $0 }.joined(separator: " ")
            let tone: Color = {
                if warning != nil
                    || (receipt.outcome == .unconfirmed && !receipt.pasteWasSent)
                    || (receipt.insertionSucceeded && (receipt.clipboardWriteFailed || receipt.clipboardPreservedExternalCopy)) {
                    return HewnPalette.cautionInk(isDark: isDark)
                }
                if receipt.insertionSucceeded {
                    return HewnPalette.positiveInk(isDark: isDark)
                }
                return Color.secondary
            }()
            noticeRow(title: receipt.headline, message: message, stripe: tone) {
                if let text = DraftCopyText.bestCopyableText(for: state.activeSession) {
                    Button("Copy") { state.copyTextExplicit(text) }
                        .accessibilityLabel("Copy transcript")
                }
            }
        } else if let session = state.activeSession,
                  session.stage == .error,
                  let message = session.errorMessage,
                  !message.isEmpty {
            noticeRow(title: nil, message: message, stripe: HewnPalette.errorInk(isDark: isDark)) {
                HStack(spacing: 8) {
                    if let text = DraftCopyText.bestCopyableText(for: session) {
                        Button("Copy") { state.copyTextExplicit(text) }
                            .accessibilityLabel("Copy transcript")
                    }
                    if state.hasInterruptedPartialSpeech {
                        Button("Recover speech") { state.recoverInterruptedSpeech() }
                    }
                    Button("Retry") { state.startDictation(triggerMode: "toggle") }
                    if state.lastFailureSuggestsBuiltInMic {
                        Button("Use MacBook Microphone") { state.useBuiltInMicrophone() }
                    }
                    privacyButton
                }
            }
        } else if state.activeSession?.stage == .cancelled {
            noticeRow(title: nil, message: "Nothing was inserted or saved.", stripe: Color.secondary) {
                privacyButton
            }
        }
    }

    private var privacyButton: some View {
        Button("Open Privacy") {
            state.selectDestination(.privacy)
        }
    }

    private func noticeRow<Action: View>(
        title: String?,
        message: String,
        stripe: Color,
        @ViewBuilder action: () -> Action
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                if let title {
                    Text(title)
                        .font(.system(size: 13.5, weight: .semibold))
                }
                Text(message)
                    .font(.system(size: 13))
                    .quietInk(title != nil)
            }
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            action()
                .controlSize(.small)
                .fixedSize()
        }
        .padding(.leading, 12)
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 1)
                .fill(stripe)
                .frame(width: 2.5)
                .padding(.vertical, 2)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: HomeLayout.maxNoticeWidth)
        .padding(.top, 18)
    }

    // MARK: - Language

    private var spokenLanguage: Binding<SpokenLanguage> {
        Binding(
            get: { state.activePreferences.spokenLanguage },
            set: { language in
                state.selectSpokenLanguage(language)
            }
        )
    }

    // MARK: - Setup readiness

    private struct ReadinessItem: Identifiable {
        let id: String
        let title: String
        let status: String
        let level: ReadinessLevel
        let detail: String
        let actionTitle: String?
        let actionLabel: String
        let action: () -> Void
    }

    private struct ReadinessSummary {
        let all: [ReadinessItem]
        let attention: [ReadinessItem]
        let copyOnly: Bool
    }

    private var readinessItems: ReadinessSummary {
        let speechModel = state.speechModelInstalled
        let rewriteEnabled = state.appSettings.rewriteEnabled
        let rewriteMissing = rewriteEnabled && state.rewriteModelInstalled == nil
        let microphoneGranted = state.permissions.microphone == .granted
        let accessibilityGranted = state.permissions.accessibility

        let all: [ReadinessItem] = [
            ReadinessItem(
                id: "speech",
                title: "Speech model",
                status: speechModel != nil ? "Ready offline" : "Missing",
                level: speechModel != nil ? .ready : .attention,
                detail: speechModel?.displayName ?? "Download a speech model to start dictating.",
                actionTitle: "Models",
                actionLabel: "Open local models for speech",
                action: { openModels() }
            ),
            ReadinessItem(
                id: "microphone",
                title: "Microphone",
                status: microphoneGranted ? "Allowed" : "Needed",
                level: microphoneGranted ? .ready : .attention,
                detail: "Afterquill deletes the temporary recording after transcription.",
                actionTitle: microphoneGranted ? nil : "Allow",
                actionLabel: "Allow microphone",
                action: { Task { await state.requestMicrophonePermission() } }
            ),
            ReadinessItem(
                id: "shortcut",
                title: "Option shortcut",
                status: state.hotkeyActive ? "On" : "Off",
                level: state.hotkeyActive ? .ready : .attention,
                detail: state.hotkeyActive
                    ? "Hold or double-tap Option from any app."
                    : "Turn on to dictate in any app (needs Input Monitoring).",
                actionTitle: state.hotkeyActive ? nil : "Enable",
                actionLabel: "Enable Option shortcut",
                action: { state.enableOptionShortcut() }
            ),
            ReadinessItem(
                id: "accessibility",
                title: accessibilityCopy.title,
                status: accessibilityCopy.status,
                level: accessibilityGranted ? .ready : .optional,
                detail: accessibilityCopy.detail,
                actionTitle: accessibilityGranted ? nil : "Allow",
                actionLabel: accessibilityCopy.allowButtonLabel,
                action: { state.requestAccessibilityPermission() }
            ),
            ReadinessItem(
                id: "rewrites",
                title: "Suggested edits",
                status: rewriteMissing ? "Missing model" : (rewriteEnabled ? "Reviewed before insert" : "Off"),
                level: rewriteMissing ? .attention : (rewriteEnabled ? .ready : .optional),
                detail: rewriteEnabled
                    ? (state.rewriteModelInstalled?.displayName ?? "Turned on, but no edit model is installed.")
                    : "Optional. Suggests edits for you to review.",
                actionTitle: rewriteMissing ? "Models" : "Settings",
                actionLabel: "Configure suggested edits",
                action: {
                    if rewriteMissing { state.selectDestination(.models) }
                    else {
                        page = .output
                        DispatchQueue.main.async { focusedControl = .dictationSettingsDisclosure }
                    }
                }
            )
        ]

        let attention = all.filter { $0.level == .attention }
        return ReadinessSummary(all: all, attention: attention, copyOnly: !accessibilityGranted)
    }

    private func openModels() {
        state.selectDestination(.models)
    }

    private enum ReadinessLevel {
        case ready, attention, optional

        var symbol: String {
            switch self {
            case .ready: return "checkmark"
            case .attention: return "exclamationmark.triangle.fill"
            case .optional: return "minus"
            }
        }
    }

    private func readinessRow(_ item: ReadinessItem, prominent: Bool) -> some View {
        let isDark = colorScheme == .dark
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: item.level.symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(
                    item.level == .attention
                        ? HewnPalette.cautionInk(isDark: isDark)
                        : (item.level == .ready ? HewnPalette.positiveInk(isDark: isDark) : Color.secondary)
                )
                .frame(width: 14)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(item.title)
                        .font(.system(size: 13, weight: .semibold))
                    Text(item.status)
                        .font(.system(size: 12.5, weight: prominent ? .semibold : .regular))
                        .foregroundStyle(
                            prominent
                                ? HewnPalette.cautionInk(isDark: isDark)
                                : HewnPalette.secondaryInk(isDark: isDark, increasedContrast: contrast == .increased)
                        )
                }
                if prominent || item.id == "accessibility" && item.level != .ready {
                    Text(item.detail)
                    .font(.system(size: 12.5))
                    .quietInk()
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 12)
            if let actionTitle = item.actionTitle {
                Button(actionTitle, action: item.action)
                    .controlSize(.small)
                    .fixedSize()
                    .accessibilityLabel(item.actionLabel)
            }
        }
    }

    private var typedInputIsEmpty: Bool {
        state.typedInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - Helpers

    private var hairline: some View {
        Rectangle()
            .fill(HewnPalette.rule(isDark: colorScheme == .dark, increasedContrast: contrast == .increased))
            .frame(height: contrast == .increased ? 1 : 0.5)
            .accessibilityHidden(true)
    }
}

private struct HomeScrollKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

private struct HomeLayout {
    static let quillAspect: CGFloat = 2.5
    static let gap: CGFloat = 56
    static let maxPrimaryWidth: CGFloat = 600
    // Wide begins once the primary column has at least 544 pt beside the panel and gap.
    static let wideBreakpoint: CGFloat = 960
    static let maxNoticeWidth: CGFloat = 520
    static let nominalPanelHeight: CGFloat = 274

    let panelWidth: CGFloat
    let tileColumns: Int
    let navMargin: CGFloat
    let totalWidth: CGFloat
    let wide: Bool
    let contentWidth: CGFloat
    let quillWidth: CGFloat
    let quillHeight: CGFloat
    let headlineSize: CGFloat
    let topPadding: CGFloat
    let panelTopOffset: CGFloat

    init(paneWidth: CGFloat, paneHeight: CGFloat) {
        let margin: CGFloat = paneWidth < 680 ? 26 : 44
        navMargin = paneWidth < 680 ? 26 : 32
        let available = max(280, paneWidth - margin * 2)
        wide = available >= Self.wideBreakpoint
        // Large displays get a roomier panel without moving the recorder off center.
        panelWidth = available >= 1200 ? 440 : 360
        totalWidth = wide
            ? min(Self.maxPrimaryWidth + Self.gap + panelWidth, available)
            : min(760, available)
        contentWidth = wide ? totalWidth - Self.gap - panelWidth : totalWidth
        // Four across keeps every tile above the fold in the smallest window.
        tileColumns = wide || contentWidth < 500 ? 2 : 4
        let maxQuillWidth: CGFloat = wide ? 520 : 460
        quillWidth = min(maxQuillWidth, contentWidth * 0.88)
        quillHeight = quillWidth / Self.quillAspect
        headlineSize = available >= 1200 ? 48 : min(44, max(28, contentWidth * 0.068))

        // Fixed nominal heights keep the quill, headline, and button stationary
        // when notices appear or disclosures expand.
        let headlineHeight = ceil(headlineSize * 1.18)
        let nominalPrimaryHeight = quillHeight + 16 + headlineHeight + 20 + 44 + 14 + 26
        panelTopOffset = max(0, (nominalPrimaryHeight - Self.nominalPanelHeight) / 2)
        if wide {
            topPadding = max(64, paneHeight * 0.46 - nominalPrimaryHeight / 2)
        } else {
            topPadding = 54
        }
    }
}

// MARK: - Quill waveform

/// A feather whose barbs are a waveform. While listening, the voice enters at the nib and
/// travels up the vane, so the feather shows roughly the last half second of speech.
private struct QuillWaveform: View, Animatable {
    enum Pose: Equatable {
        case open, listening, writing, folded

        var spread: Double {
            switch self {
            case .open, .listening: return 1
            case .writing: return 0.62
            case .folded: return 0.45
            }
        }
    }

    private static let voiceTaps = 24
    private static let voiceTravelSeconds = 0.6

    let pose: Pose
    let ink: Color
    let reduceMotion: Bool
    let voiceLevel: (TimeInterval) -> Double
    @Environment(\.hewnWindowVisible) private var windowVisible
    private var spread: Double

    init(
        pose: Pose,
        ink: Color,
        reduceMotion: Bool,
        voiceLevel: @escaping (TimeInterval) -> Double
    ) {
        self.pose = pose
        self.ink = ink
        self.reduceMotion = reduceMotion
        self.voiceLevel = voiceLevel
        self.spread = pose.spread
    }

    nonisolated var animatableData: Double {
        get { spread }
        set { spread = newValue }
    }

    private var isMoving: Bool {
        windowVisible && !reduceMotion && (pose == .listening || pose == .writing)
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !isMoving)) { timeline in
            let gains = barbGains(at: timeline.date)
            Canvas { context, size in
                let feather = FeatherGeometry(size: size, spread: spread, gains: gains)
                context.fill(feather.vane(.leading), with: .color(ink))
                context.fill(feather.vane(.trailing), with: .color(ink.opacity(0.62)))
                context.fill(feather.shaft(), with: .color(ink))
                feather.drawNib(in: &context, ink: ink)
            }
        }
    }

    /// Length multipliers from nib to tip. Empty means the resting contour.
    private func barbGains(at date: Date) -> [Double] {
        guard isMoving else { return [] }
        let last = Double(Self.voiceTaps - 1)
        if pose == .listening {
            let now = ProcessInfo.processInfo.systemUptime
            return (0..<Self.voiceTaps).map { tap in
                let lag = Double(tap) / last * Self.voiceTravelSeconds
                let level = min(1, max(0, voiceLevel(now - lag)))
                return 0.28 + 0.82 * level
            }
        }
        let time = date.timeIntervalSinceReferenceDate
        return (0..<Self.voiceTaps).map { tap in
            let position = Double(tap) / last
            return 0.84 + 0.16 * sin(position * 7 - time * 3.4)
        }
    }
}

/// Pure feather geometry in canvas coordinates, with the nib lower left and the tip upper right.
private struct FeatherGeometry {
    enum Side {
        case leading, trailing
    }

    let size: CGSize
    let spread: Double
    let gains: [Double]

    /// Share of the shaft left bare below the vane.
    private static let quillLength = 0.26

    private var controlPoints: (CGPoint, CGPoint, CGPoint, CGPoint) {
        let w = size.width
        let h = size.height
        return (
            CGPoint(x: 0.02 * w, y: 0.90 * h),
            CGPoint(x: 0.30 * w, y: 0.82 * h),
            CGPoint(x: 0.64 * w, y: 0.62 * h),
            CGPoint(x: 0.98 * w, y: 0.08 * h)
        )
    }

    private func point(_ t: CGFloat) -> CGPoint {
        let (p0, p1, p2, p3) = controlPoints
        let s: CGFloat = 1 - t
        let a: CGFloat = s * s * s
        let b: CGFloat = 3 * s * s * t
        let c: CGFloat = 3 * s * t * t
        let d: CGFloat = t * t * t
        let x: CGFloat = a * p0.x + b * p1.x + c * p2.x + d * p3.x
        let y: CGFloat = a * p0.y + b * p1.y + c * p2.y + d * p3.y
        return CGPoint(x: x, y: y)
    }

    /// Unit direction toward the tip.
    private func tangent(_ t: CGFloat) -> CGVector {
        let (p0, p1, p2, p3) = controlPoints
        let s: CGFloat = 1 - t
        let a: CGFloat = 3 * s * s
        let b: CGFloat = 6 * s * t
        let c: CGFloat = 3 * t * t
        let dx: CGFloat = a * (p1.x - p0.x) + b * (p2.x - p1.x) + c * (p3.x - p2.x)
        let dy: CGFloat = a * (p1.y - p0.y) + b * (p2.y - p1.y) + c * (p3.y - p2.y)
        let length: CGFloat = max(0.0001, hypot(dx, dy))
        return CGVector(dx: dx / length, dy: dy / length)
    }

    private func gain(at u: Double) -> Double {
        guard gains.count > 1 else { return gains.first ?? 1 }
        let position = min(1, max(0, u)) * Double(gains.count - 1)
        let lower = min(gains.count - 2, Int(position))
        let fraction = position - Double(lower)
        return gains[lower] + (gains[lower + 1] - gains[lower]) * fraction
    }

    func vane(_ side: Side) -> Path {
        let sign: CGFloat = side == .leading ? 1 : -1
        let phase: Double = side == .leading ? 0 : 1.7
        let reach: Double = side == .leading ? 0.21 : 0.26
        let count = Int(min(130, max(64, size.width / 6.2)))
        let halfWidth: CGFloat = max(0.65, size.width / CGFloat(count) * 0.28)

        var path = Path()
        for index in 0..<count {
            let u = (Double(index) + 0.5) / Double(count)
            let t = CGFloat(Self.quillLength + (1 - Self.quillLength) * u * 0.985)
            let base = point(t)
            let along = tangent(t)

            // Full near the quill, drawn out to a fine point at the tip.
            let taper = pow(max(0, sin(Double.pi * pow(u, 0.62))), 0.7)
            let ripple = 0.5 + 0.5 * sin(u * 31 + phase) * sin(u * 11.5 + 0.6 + phase)
            let contour = 0.62 + 0.38 * ripple
            let extent = Double(size.height) * reach * taper * contour * gain(at: u) * spread

            let degrees = (64 - 40 * u) * (0.45 + 0.55 * spread)
            let angle = degrees * Double.pi / 180
            let length = CGFloat(extent / max(sin(angle), 0.42))
            let cosine = CGFloat(cos(angle))
            let sine = CGFloat(sin(angle)) * sign
            let dx: CGFloat = along.dx * cosine + along.dy * sine
            let dy: CGFloat = along.dy * cosine - along.dx * sine

            // The end bends toward the tip, as a real barb does.
            let end = CGPoint(
                x: base.x + (dx + along.dx * 0.16) * length,
                y: base.y + (dy + along.dy * 0.16) * length
            )
            let middle = CGPoint(x: base.x + dx * length * 0.55, y: base.y + dy * length * 0.55)
            let ox: CGFloat = -dy * halfWidth
            let oy: CGFloat = dx * halfWidth

            path.move(to: CGPoint(x: base.x - ox * 0.6, y: base.y - oy * 0.6))
            path.addQuadCurve(to: end, control: CGPoint(x: middle.x - ox, y: middle.y - oy))
            path.addQuadCurve(
                to: CGPoint(x: base.x + ox * 0.6, y: base.y + oy * 0.6),
                control: CGPoint(x: middle.x + ox, y: middle.y + oy)
            )
            path.closeSubpath()
        }
        return path
    }

    // Split metal nib with a breather hole, fitted along the shaft tangent.
    func drawNib(in context: inout GraphicsContext, ink: Color) {
        let tip = point(0), collar = point(0.115)
        let length = hypot(collar.x - tip.x, collar.y - tip.y)
        var pen = context
        pen.translateBy(x: tip.x, y: tip.y)
        pen.rotate(by: .radians(atan2(collar.y - tip.y, collar.x - tip.x)))
        pen.scaleBy(x: length / 64, y: min(1.18, length / 55))
        var nib = Path()
        nib.move(to: .zero)
        nib.addQuadCurve(to: CGPoint(x: 33, y: -12), control: CGPoint(x: 18, y: -3))
        nib.addLine(to: CGPoint(x: 54, y: -5))
        nib.addLine(to: CGPoint(x: 54, y: 5))
        nib.addLine(to: CGPoint(x: 33, y: 12))
        nib.addQuadCurve(to: .zero, control: CGPoint(x: 18, y: 3))
        nib.closeSubpath()
        nib.addEllipse(in: CGRect(x: 28, y: -3.4, width: 6.8, height: 6.8))
        nib.addRect(CGRect(x: 3, y: -0.85, width: 25.1, height: 1.7))
        pen.fill(nib, with: .linearGradient(Gradient(colors: [ink, ink.opacity(0.65), ink]),
            startPoint: CGPoint(x: 0, y: -10), endPoint: CGPoint(x: 0, y: 10)), style: FillStyle(eoFill: true))
        for x in [56, 62] {
            pen.fill(Path(roundedRect: CGRect(x: x, y: -6, width: 4, height: 12), cornerRadius: 1.5), with: .color(ink))
        }
    }

    /// Start inside the collar and taper toward the end of the vane.
    func shaft() -> Path {
        let steps = 60
        var upper: [CGPoint] = []
        var lower: [CGPoint] = []
        for step in 0...steps {
            let t = 0.112 + 0.888 * CGFloat(step) / CGFloat(steps)
            let center = point(t)
            let along = tangent(t)
            let nib: CGFloat = min(1, t / 0.10 + 0.06)
            let half: CGFloat = size.height * 0.0125 * pow(1 - t, 0.8) * nib + 0.35
            upper.append(CGPoint(x: center.x + along.dy * half, y: center.y - along.dx * half))
            lower.append(CGPoint(x: center.x - along.dy * half, y: center.y + along.dx * half))
        }
        var path = Path()
        path.addLines(upper + Array(lower.reversed()))
        path.closeSubpath()
        return path
    }
}
