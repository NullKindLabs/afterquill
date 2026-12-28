import SwiftUI

/// Dictation home. The quill sits above the current status and primary action.
/// Language stays directly at hand; healthy setup details and typed testing tuck quietly
/// below, while problems, errors, receipts, and copy fallback stay in plain view.
struct DictationView: View {
    @ObservedObject var state: AppState

    @Environment(\.hewnAccent) private var accent
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    @Environment(\.accessibilityReduceTransparency) private var solidSurfaces
    @Environment(\.hewnWindowVisible) private var windowVisible
    @State private var scrollProgress: CGFloat = 0
    private var scrolled: Bool { scrollProgress > 0.01 }
    @State private var showSetupDetails = false
    @State private var showTypedTest = false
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
                                    .frame(width: HomeLayout.panelWidth)
                                    .background {
                                        if solidSurfaces {
                                            RoundedRectangle(cornerRadius: 20).fill(Color(nsColor: .controlBackgroundColor))
                                        } else {
                                            RoundedRectangle(cornerRadius: 20).fill(.thinMaterial)
                                        }
                                    }
                                    .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(Color.primary.opacity(0.13)))
                                    .padding(.top, layout.panelTopOffset)
                            }
                        } else {
                            VStack(alignment: .leading, spacing: 22) {
                                primary(layout)
                                hairline
                                controls(layout, readiness, scrollProxy: scrollProxy)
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

    private func controls(
        _ layout: HomeLayout,
        _ readiness: ReadinessSummary,
        scrollProxy: ScrollViewProxy
    ) -> some View {
        let settingsLayout = DictationSettingsLayoutPolicy.resolve(
            wide: layout.wide,
            contentWidth: Double(layout.contentWidth)
        )
        return VStack(alignment: .leading, spacing: 0) {
            languageRow(layout)
            if !showSetupDetails && !readiness.attention.isEmpty {
                attentionSection(readiness.attention).padding(.top, 20)
            }
            hairline.padding(.top, 20)
            DictationSettingsDisclosure(
                isExpanded: settingsPresentation.isExpanded,
                microphoneSummary: microphoneSummary,
                layout: settingsLayout,
                reduceMotion: state.effectiveReduceMotion,
                focusedControl: $focusedControl,
                onToggle: {
                    let update = settingsPresentation.toggle()
                    applySettingsUpdate(update, scrollProxy: scrollProxy)
                }
            ) {
                DictationSettingsSection(layout: settingsLayout) { stacked in
                    VStack(alignment: .leading, spacing: 0) {
                        settingsRow(pushToTalkRow(stacked: stacked))
                            .id(DictationSettingsIDs.firstPreference)
                        hairline
                        settingsRow(promptsRow)
                        hairline
                        settingsRow(recordingSoundRow)
                        hairline
                        settingsRow(microphoneRow(stacked: stacked))
                        hairline
                        settingsRow(bluetoothMicrophoneRow)
                        hairline
                        settingsRow(HesitationSettings(state: state))
                        hairline
                        settingsRow(rewritesRow)
                        hairline
                        settingsRow(copyToClipboardRow)
                        hairline
                        settingsRow(warmSpeechHelperRow(stacked: stacked))
                    }
                }
            }
            hairline
            setupDisclosure(readiness)
            hairline
            typedTestDisclosure
        }
    }

    private func settingsRow<Content: View>(_ content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 12)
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

    private var microphoneHelpText: String {
        DictationSettingsSummary.helpText(
            preferredUID: preferredMicrophoneUID,
            devices: microphoneSummaryItems,
            devicesLoaded: microphoneDiscovery.hasResult,
            bluetoothDefaultMic: inputSnapshot?.bluetoothDefaultMic ?? false,
            defaultLabel: inputSnapshot?.defaultInput?.displayLabel,
            replacementLabel: inputSnapshot?.standIn?.displayLabel,
            avoidsBluetoothMicrophone: state.appSettings.avoidBluetoothMicrophone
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
        scrollProxy: ScrollViewProxy
    ) {
        if let token = update.consumedRevealToken {
            state.consumeDictationSettingsReveal(token: token)
        }
        if update.isExpanded {
            refreshInputDevices()
        }
        if update.shouldFocusDisclosure {
            DispatchQueue.main.async {
                focusedControl = .dictationSettingsDisclosure
            }
        }
        guard let command = update.scrollCommand else { return }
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

    private func pushToTalkRow(stacked: Bool) -> some View {
        DictationSettingsRowLayout(stacked: stacked) {
            HStack(alignment: .top, spacing: 12) {
                KeyCap(text: "⌥ Option")
                VStack(alignment: .leading, spacing: 3) {
                    Text("Push-to-talk shortcut")
                        .font(.system(size: 14, weight: .semibold))
                    Text("Hold Option on its own to talk and release to paste once. Two quick clean taps lock hands-free recording until one more clean tap finishes or Esc cancels. Option combinations pass through.")
                        .font(.system(size: 12.5))
                        .quietInk()
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } control: {
            if state.hotkeyActive {
                StatusBadge(text: "Active", tone: .ok)
            } else {
                HewnPrimaryButton("Enable Option shortcut") {
                    state.enableOptionShortcut()
                }
                .controlSize(.small)
            }
        }
    }

    private var promptsRow: some View {
        Toggle(isOn: $promptEnabled) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Make your prompts ambitious")
                    .font(.system(size: 13.5, weight: .semibold))
                Text("Show Prompt after inserting. Click it to sharpen your draft before you send it.")
                    .font(.system(size: 12))
                    .quietInk()
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: promptEnabled) { if !$0 { state.promptPanel.dismiss() } }
    }

    private var recordingSoundRow: some View {
        Toggle(isOn: $recordingStartSound) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Recording start sound")
                    .font(.system(size: 13.5, weight: .semibold))
                Text("Play a short sound when dictation starts so you know Afterquill is listening.")
                    .font(.system(size: 12))
                    .quietInk()
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var bluetoothMicrophoneRow: some View {
        let row = BluetoothMicrophoneToggle.resolve(
            isOn: state.appSettings.avoidBluetoothMicrophone,
            preferredUID: preferredMicrophoneUID
        )
        return Toggle(isOn: Binding(
            get: { state.appSettings.avoidBluetoothMicrophone },
            set: { state.setAvoidBluetoothMicrophone($0) }
        )) {
            VStack(alignment: .leading, spacing: 2) {
                Text(BluetoothMicrophoneToggle.title)
                    .font(.system(size: 13.5, weight: .semibold))
                Text(row.detail)
                    .font(.system(size: 12))
                    .quietInk()
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(!row.isEnabled)
    }

    private func microphoneRow(stacked: Bool) -> some View {
        DictationSettingsRowLayout(stacked: stacked) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Microphone")
                    .font(.system(size: 13.5, weight: .semibold))
                Text(microphoneHelpText)
                    .font(.system(size: 12))
                    .quietInk()
                    .fixedSize(horizontal: false, vertical: true)
            }
        } control: {
            HStack(spacing: 6) {
                Picker("Microphone", selection: Binding(
                    get: { preferredMicrophoneUID },
                    set: { uid in
                        preferredMicrophoneUID = uid
                        state.setPreferredMicrophoneUID(uid)
                    }
                )) {
                    Text("System default").tag("")
                    ForEach(inputDevices) { device in
                        Text(device.displayLabel).tag(device.uid)
                    }
                    if !preferredMicrophoneUID.isEmpty && !inputDevices.contains(where: { $0.uid == preferredMicrophoneUID }) {
                        Text(
                            DictationSettingsSummary.pickerFallbackLabel(
                                devicesLoaded: microphoneDiscovery.hasResult
                            )
                        )
                        .tag(preferredMicrophoneUID)
                    }
                }
                .labelsHidden()
                .frame(
                    minWidth: stacked ? nil : 190,
                    maxWidth: stacked ? .infinity : 260,
                    alignment: .leading
                )

                if microphoneDiscovery.isDiscovering {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Checking microphones")
                }

                Button {
                    refreshInputDevices()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Refresh microphones")
                .accessibilityLabel("Refresh microphones")
            }
        }
    }

    private var rewritesRow: some View {
        Toggle(isOn: Binding(
            get: { state.appSettings.rewriteEnabled },
            set: { enabled in
                var next = state.appSettings
                next.rewriteEnabled = enabled
                state.saveAppSettings(next)
            }
        )) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Optional local rewrites")
                    .font(.system(size: 13.5, weight: .semibold))
                Text("When enabled with a local rewrite model, Review always opens so you can inspect changes before inserting.")
                    .font(.system(size: 12))
                    .quietInk()
            }
        }
    }

    private var copyToClipboardRow: some View {
        Toggle(isOn: Binding(
            get: { state.appSettings.copyDictationToClipboard },
            set: { state.setCopyDictationToClipboard($0) }
        )) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Keep dictation on clipboard")
                    .font(.system(size: 13.5, weight: .semibold))
                Text("Off by default. When on, the final text stays on your clipboard for pasting elsewhere. When off, Afterquill uses the clipboard only for apps that need a paste, such as browsers and Electron apps, and then restores what you had. Manual Copy in Dictation, Review, and History always works.")
                    .font(.system(size: 12))
                    .quietInk()
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(state.settingsReadFailed)
    }

    private func warmSpeechHelperRow(stacked: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle(isOn: Binding(
                get: { state.appSettings.warmSpeechHelper },
                set: { state.setWarmSpeechHelper($0) }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Warm speech helper (experimental)")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text("Keeps the local speech model loaded between dictations to reduce release-to-text time. On by default. It uses the same pinned whisper.cpp build and weights and falls back once to whisper-cli on failure.")
                        .font(.system(size: 12))
                        .quietInk()
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .disabled(state.speechModelInstalled == nil)

            if state.appSettings.warmSpeechHelper {
                hairline
                DictationSettingsRowLayout(stacked: stacked) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Keep model loaded")
                            .font(.system(size: 13, weight: .medium))
                        Text("By default, the model stays loaded after dictation until memory pressure, a model change, or quit. Choose a timer to free memory sooner.")
                            .font(.system(size: 11.5))
                            .quietInk()
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } control: {
                    Picker("Keep model loaded", selection: Binding(
                        get: { state.appSettings.effectiveWarmHelperIdleSecs },
                        set: { state.setWarmHelperIdleSecs($0) }
                    )) {
                        Text("Until memory pressure").tag(0)
                        Text("30 seconds").tag(30)
                        Text("90 seconds").tag(90)
                        Text("5 minutes").tag(300)
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                .disabled(state.speechModelInstalled == nil)
            }
        }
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
                HewnPrimaryButton("Start dictation") {
                    state.startDictation(triggerMode: "toggle")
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
        if !isRecording && !isWriting && state.hotkeyActive {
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
        default: return ["Ready to listen."]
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
        return "Turn on the Option shortcut below to dictate in any app."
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

    @ViewBuilder
    private func languageRow(_ layout: HomeLayout) -> some View {
        let mode = effectiveOutputMode(for: state.activePreferences)
        let outputNote = Text(state.isEnglishOnly ? "Only English with Parakeet" : mode == .plain ? "Same language" : mode.displayName)
            .font(.system(size: 12.5))
            .quietInk()
        let picker = LanguagePicker(
            label: "Spoken language",
            selection: spokenLanguage,
            choices: SpokenLanguage.allCases
        ) { language in
            language.pickerLabel(withLargeModel: state.hasLargeSpeechModel)
        }
        .font(.system(size: 13))
        .frame(maxWidth: 310, alignment: .leading)
        .disabled(state.isEnglishOnly)

        let languagesHint = Text("More options in Languages")
            .font(.system(size: 12))
            .quietInk()
            .fixedSize()

        if layout.isCompact || layout.wide {
            VStack(alignment: .leading, spacing: 8) {
                picker
                HStack(spacing: 12) {
                    outputNote
                    Spacer(minLength: 0)
                    languagesHint
                }
            }
        } else {
            HStack(alignment: .center, spacing: 16) {
                picker
                outputNote
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                languagesHint
            }
        }
    }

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

        let accessibilityCopy = AccessibilityReadinessCopy.make(
            accessibilityGranted: accessibilityGranted,
            copyToClipboard: state.appSettings.copyDictationToClipboard
        )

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
                    else { state.openDictationSettings() }
                }
            )
        ]

        let attention = all.filter { $0.level == .attention }
        return ReadinessSummary(all: all, attention: attention, copyOnly: !accessibilityGranted)
    }

    private func attentionSection(_ items: [ReadinessItem]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(items) { item in
                readinessRow(item, prominent: true)
            }
        }
    }

    private func setupDisclosure(_ readiness: ReadinessSummary) -> some View {
        let isDark = colorScheme == .dark
        let accessibilityCopy = AccessibilityReadinessCopy.make(
            accessibilityGranted: !readiness.copyOnly,
            copyToClipboard: state.appSettings.copyDictationToClipboard
        )
        let summary: String = {
            if !readiness.attention.isEmpty {
                let count = readiness.attention.count
                return count == 1 ? "1 item needs attention" : "\(count) items need attention"
            }
            return accessibilityCopy.readySummary
        }()

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Button {
                    withAnimation(state.effectiveReduceMotion ? nil : .easeOut(duration: 0.16)) {
                        showSetupDetails.toggle()
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .rotationEffect(.degrees(showSetupDetails ? 90 : 0))
                            .frame(width: 12)
                            .quietInk()
                            .accessibilityHidden(true)
                        Text("Setup")
                            .font(.system(size: 13, weight: .medium))
                        Text(summary)
                            .font(.system(size: 12.5))
                            .foregroundStyle(
                                readiness.attention.isEmpty
                                    ? HewnPalette.secondaryInk(isDark: isDark, increasedContrast: contrast == .increased)
                                    : HewnPalette.cautionInk(isDark: isDark)
                            )
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(QuillControlStyle())
                .accessibilityLabel("Setup details, \(summary)")
                .accessibilityValue(showSetupDetails ? "Expanded" : "Collapsed")

                if readiness.copyOnly && !showSetupDetails {
                    Button(accessibilityCopy.allowButtonTitle) {
                        state.requestAccessibilityPermission()
                    }
                    .controlSize(.small)
                    .fixedSize()
                    .accessibilityLabel(accessibilityCopy.allowButtonLabel)
                }
            }

            if showSetupDetails {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(readiness.all) { item in
                        readinessRow(item, prominent: false)
                    }
                }
                .padding(.leading, 20)
                .padding(.top, 2)
                .padding(.bottom, 16)
            }
        }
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
                Text(item.detail)
                    .font(.system(size: 12.5))
                    .quietInk()
                    .fixedSize(horizontal: false, vertical: true)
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

    // MARK: - Typed test (progressive disclosure)

    private var typedTestDisclosure: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(state.effectiveReduceMotion ? nil : .easeOut(duration: 0.16)) {
                    showTypedTest.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(showTypedTest ? 90 : 0))
                        .frame(width: 12)
                        .quietInk()
                        .accessibilityHidden(true)
                    Text("Test with typed text")
                        .font(.system(size: 13, weight: .medium))
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(QuillControlStyle())
            .accessibilityLabel("Test with typed text")
            .accessibilityValue(showTypedTest ? "Expanded" : "Collapsed")

            if showTypedTest {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Type a sentence to see how Afterquill formats it, without the microphone.")
                        .font(.system(size: 12.5))
                        .quietInk()
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 10) {
                        TextField("Type a sentence…", text: $state.typedInput)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { state.runTypedPreview() }
                            .accessibilityLabel("Test sentence")
                        Button("Preview") { state.runTypedPreview() }
                            .fixedSize()
                            .disabled(typedInputIsEmpty)
                            .accessibilityLabel("Preview and review typed sentence")
                    }
                }
                .padding(.leading, 20)
                .padding(.top, 2)
                .padding(.bottom, 16)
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
    static let panelWidth: CGFloat = 360
    static let maxPrimaryWidth: CGFloat = 600
    static let maxGroupWidth: CGFloat = maxPrimaryWidth + gap + panelWidth
    // Wide begins once the primary column has at least 544 pt beside the panel and gap.
    static let wideBreakpoint: CGFloat = 960
    static let maxNoticeWidth: CGFloat = 520
    static let nominalPanelHeight: CGFloat = 196

    let navMargin: CGFloat
    let totalWidth: CGFloat
    let wide: Bool
    let contentWidth: CGFloat
    let isCompact: Bool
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
        totalWidth = wide
            ? min(Self.maxGroupWidth, available)
            : min(760, available)
        contentWidth = wide ? totalWidth - Self.gap - Self.panelWidth : totalWidth
        isCompact = contentWidth < 600
        let maxQuillWidth: CGFloat = wide ? 520 : 460
        quillWidth = min(maxQuillWidth, contentWidth * 0.88)
        quillHeight = quillWidth / Self.quillAspect
        headlineSize = min(44, max(28, contentWidth * 0.068))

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
