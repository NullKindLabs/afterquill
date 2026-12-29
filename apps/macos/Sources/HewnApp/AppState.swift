import AppKit
import Combine
import Dispatch
import Foundation
import os
import SwiftUI
import UniformTypeIdentifiers

private enum DictationPipelineWork: Sendable {
    case success(TranscriptionResponse, RenderResult, TranscriptionMetrics)
    case failure(Error, TranscriptionMetrics)
}

/// Creates the sendable timing callback without relying on nested closure inference through
/// `Optional.map`, which Swift 6 fails to diagnose at the enclosing `Task` expression.
private func makeDeliveryTimingHandler(
    _ capture: DeliveryTimingCapture?
) -> (@Sendable (DeliveryTimingMark) -> Void)? {
    guard let capture else { return nil }
    return { @Sendable mark in
        capture.mark(mark)
    }
}

@MainActor
final class AppState: ObservableObject {
    @Published private(set) var navigation = NavigationState()
    @Published var preferences: GlobalPreferences = .default
    @Published var appSettings: AppSettings = .default
    @Published private(set) var appSettingsMigration: AppSettingsMigration? = nil
    @Published private(set) var settingsReadFailed = false
    @Published var overrides: [String: AppOverride] = [:]
    @Published var glossary: Glossary = .empty
    @Published var history: [HistoryEntry] = []
    @Published var catalog: CatalogPayload?
    @Published var installedModels: [InstalledModel] = [] {
        didSet { promptModels.refresh(installedModels) }
    }
    @Published var workerStatus = WorkerStatus(whisperCliPath: nil, llamaCliPath: nil, whisperAvailable: false, llamaAvailable: false)
    @Published var permissions = Permissions.current()
    @Published var dataDir = ""
    @Published var tmpDir = ""
    @Published var version = "0.1.0"
    @Published var bootstrapError: String?

    @Published var activeSession: ActiveSession? {
        didSet {
            if activeSession == nil {
                navigation.ensureValidDestination(hasActiveSession: false)
            }
            // No paste can follow in the other stages, so do not keep clipboard contents in memory.
            switch activeSession?.stage {
            case .recording, .transcribing, .rendering, .inserting: break
            default: ClipboardLease.shared.discardPrefetchedSnapshot()
            }
        }
    }
    var audioLevel: Double = 0
    @Published private(set) var indicatorVisible = false
    @Published var hotkeyActive = false
    @Published var reduceMotionPref: Bool = UserDefaults.standard.bool(forKey: "hewn.reduceMotion")
    @Published var osReduceMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    @Published var activeDownloads: [String: DownloadProgressEvent] = [:]
    @Published var toast: ToastMessage?
    @Published var isBusyModelOp = false
    @Published var typedInput = "क्या कर रहे हो?"
    @Published var systemIsDark: Bool = AppState.detectSystemDark()

    var destination: SidebarDestination { navigation.destination }
    var settingsSection: SettingsContentSection? { navigation.settingsSection }
    var dictationSettingsRevealRequest: DictationSettingsRevealRequest? {
        navigation.dictationSettingsRevealRequest
    }

    func isDestinationSelected(_ target: SidebarDestination) -> Bool {
        navigation.isSelected(target)
    }

    func selectDestination(_ target: SidebarDestination) {
        navigation.select(target, hasActiveSession: activeSession != nil)
    }

    func selectBrandHome() {
        navigation.selectBrandHome()
    }

    func openDictationSettings() {
        navigation.openDictationSettings()
    }

    @discardableResult
    func consumeDictationSettingsReveal(token: UInt64) -> Bool {
        navigation.consumeDictationSettingsReveal(token: token)
    }

    func dismissSetup() {
        navigation.dismissSetup(hasActiveSession: activeSession != nil)
    }

    func applyMenuCommand(_ command: AppMenuCommand) {
        navigation.applyMenuCommand(
            command,
            hasActiveSession: activeSession != nil,
            requiredOnboarding: !appSettings.onboardingComplete
        )
    }

    var effectiveReduceMotion: Bool {
        reduceMotionPref || osReduceMotion
    }

    var effectiveColorScheme: ColorScheme? {
        switch appSettings.theme {
        case .dark: return .dark
        case .light: return .light
        case .system: return systemIsDark ? .dark : .light
        }
    }

    var effectiveNSAppearance: NSAppearance? {
        switch appSettings.theme {
        case .dark: return NSAppearance(named: .darkAqua)
        case .light: return NSAppearance(named: .aqua)
        case .system: return nil
        }
    }

    var speechModelInstalled: InstalledModel? {
        speechModel(language: preferences.spokenLanguage, mode: effectiveOutputMode(for: preferences))
    }

    private func speechModel(language: SpokenLanguage, mode: OutputMode) -> InstalledModel? {
        tinyASRInUse(
            models: installedModels,
            catalog: catalog?.models ?? [],
            settings: appSettings,
            language: language,
            task: mode == .translateToEnglish ? .translateToEnglish : .transcribe
        ) ?? englishParakeet(
            models: installedModels, settings: appSettings, language: language,
            task: mode == .translateToEnglish ? .translateToEnglish : .transcribe
        ) ?? whisperModel(in: installedModels)
    }

    var speechStatus: SpeechModelStatus {
        speechModelStatus(
            models: installedModels,
            catalog: catalog?.models ?? [],
            settings: appSettings,
            preferences: preferences
        )
    }

    /// Whether the speech model writes only English. The saved languages stay as they are, for the
    /// return to Whisper.
    var isEnglishOnly: Bool { parakeetInUse(models: installedModels, settings: appSettings) != nil }

    func usesTinyASR(_ language: SpokenLanguage) -> Bool {
        tinyASRInUse(models: installedModels, catalog: catalog?.models ?? [], settings: appSettings,
                     language: language, task: .transcribe) != nil
    }

    var removesHesitations: Bool {
        speechStatus.engine == .parakeet ? appSettings.removeParakeetHesitations : appSettings.removeHesitations
    }

    /// The language and output that dictation really uses.
    var activePreferences: GlobalPreferences {
        isEnglishOnly ? preferences.selectingLanguage(.en) : preferences
    }

    /// `false` chooses Whisper.
    func selectParakeet(_ selected: Bool) {
        var next = appSettings
        next.useParakeet = selected
        next.useTinyAsr = false
        guard next != appSettings else { return }
        saveAppSettings(next)
        // The other model is not needed any more.
        bridge?.releaseSpeechHelper()
    }

    /// Dictate in `language` with its installed TinyASR pack.
    func selectTinyASR(_ language: SpokenLanguage) {
        guard tinyASRModel(for: language, models: installedModels, catalog: catalog?.models ?? []) != nil else {
            showToast("TinyASR is not ready", detail: "Download the \(language.displayName) pack first.", tone: .warn)
            return
        }
        var next = appSettings
        next.useTinyAsr = true
        next.useParakeet = false
        if next != appSettings {
            saveAppSettings(next)
            // The save can fail. Keep the language of the engine that is still in use.
            guard appSettings.useTinyAsr, !appSettings.useParakeet else { return }
        }
        let languages = preferences.selectingTinyASR(language)
        if languages != preferences { savePreferences(languages) }
        // The other model is not needed any more.
        bridge?.releaseSpeechHelper()
    }

    var hasLargeSpeechModel: Bool {
        installedModels.contains { $0.id == largeSpeechModelId }
    }

    var hasTranslationModel: Bool {
        workerStatus.llamaAvailable && installedModels.contains { $0.kind == "translate" }
    }

    var rewriteModelInstalled: InstalledModel? {
        installedModels.first(where: { $0.kind == "rewrite" })
    }

    private let bridge: HewnBridge?
    private let recorder = AudioRecorder()
    private var liveTranscription: LiveTranscription?
    private let recordingCue = RecordingCue()
    private var sessionCueGate = SessionCueGate()
    private var sessionGate = CaptureSessionGate()
    private let hotkey = HotkeyMonitor()
    private var deliveryCancelled = OSAllocatedUnfairLock(initialState: false)

    /// Set only by an explicit cancel. `deliveryCancelled` is also set when a newer delivery begins.
    private var lastCancelledSessionId: String?

    private var clipboardPolicy: ClipboardPolicy {
        .dictation(keepOnClipboard: appSettings.copyDictationToClipboard)
    }

    private func beginDelivery() -> OSAllocatedUnfairLock<Bool> {
        deliveryCancelled.withLock { $0 = true }
        deliveryCancelled = OSAllocatedUnfairLock(initialState: false)
        return deliveryCancelled
    }

    private let processingActive = OSAllocatedUnfairLock(initialState: false)
    private(set) var capturedTarget: CapturedTarget?
    let promptModels = PromptModels()
    lazy var promptPanel = PromptPanel(
        models: promptModels,
        copyToClipboard: { [weak self] in self?.appSettings.copyDictationToClipboard ?? false }
    ) { [weak self] in
        self?.selectDestination(.models)
        self?.onShowMainWindow?()
    }
    private var currentSessionId: String?
    private var microphoneSelectionRevision: UInt64 = 0
    private var isResolvingBuiltInMicrophone = false
    private var indicatorSampler = IndicatorSampler()
    private var captureWatchdogTimer: Timer?
    private var recordedHistorySessionId: String?
    @Published private(set) var isCaptureStarting = false
    @Published private(set) var isCaptureRecovering = false
    @Published private(set) var lastFailureSuggestsBuiltInMic = false
    @Published private(set) var interruptedPartialSamples: [Float] = []
    var hasInterruptedPartialSpeech: Bool { !interruptedPartialSamples.isEmpty }
    private var gestureTraceEvents: [GestureTraceEvent] = []
    private var activeCaptureSummary: CaptureLatencySummary?
    private var maxLevelQueueDelay: TimeInterval?
    /// A Review draft set aside while an Option press is still ambiguous or starting.
    private var setAsideDraft: SetAsideDraft?

    private struct SetAsideDraft {
        let session: ActiveSession
        let target: CapturedTarget?
        let recordedHistorySessionId: String?
    }
    private var historyRevisionGate = HistoryRevisionGate()
    private var lastReportedRecording: Bool?
    private var permissionTimer: Timer?
    private var permissionRefresh: PermissionRefreshController?
    private var toastTask: Task<Void, Never>?
    private var appearanceObserver: NSObjectProtocol?
    private var motionObserver: NSObjectProtocol?
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    var onAppearanceChanged: ((NSAppearance?) -> Void)?
    var onShowMainWindow: (() -> Void)?
    var onOverlayChanged: ((Bool) -> Void)?
    var onRecordingChanged: ((Bool) -> Void)?
    var isRecording: Bool {
        activeSession?.stage == .recording && !isCaptureStarting && sessionGate.activeRecorderSessionID != nil
    }
    var isHandsFreeRecording: Bool {
        isRecording && sessionGate.isHandsFree
    }

    /// True while recording, transcribing, rendering, inserting, or another active task
    /// owns the app. The updater never starts a download/install or restarts while this is true.
    var hasActiveWorkForUpdate: Bool {
        !UpdateSafetyPolicy.isSafeForUpdate(updateWorkSnapshot)
    }

    @Published private(set) var isInstallRestartInterlocked = false
    private let installInterlock = OSAllocatedUnfairLock(initialState: InstallInterlockState())

    private var updateWorkSnapshot: UpdateWorkState {
        let stage = activeSession?.stage
        return UpdateWorkState(
            isRecording: isRecording || stage == .recording || recorder.isRecording(),
            isCaptureStarting: isCaptureStarting,
            isTranscribing: stage == .transcribing,
            isRendering: stage == .rendering,
            isInserting: stage == .inserting,
            isPipelineBusy: processingActive.withLock { $0 },
            isRewriteRunning: activeSession?.rewriteRunning == true,
            isReviewActive: stage == .review,
            isInterruptedRecoveryPending: !interruptedPartialSamples.isEmpty,
            isModelOperationActive: isBusyModelOp || !activeDownloads.isEmpty,
            isPromptWorkActive: promptPanel.hasActiveWork
        )
    }

    private var isInstallRestartInterlockedNow: Bool {
        installInterlock.withLock { $0.isEngaged }
    }

    /// Engage only from an idle snapshot; this never cancels or clears existing processing
    /// locks or interrupted partial speech. New capture/work paths check this lock.
    @discardableResult
    func engageInstallRestartInterlock() -> Bool {
        let current = installInterlock.withLock { $0 }
        guard InstallInterlockPolicy.canEngage(current, work: updateWorkSnapshot) else {
            return false
        }
        let engaged = installInterlock.withLock { $0.engage() }
        guard engaged else { return false }
        isInstallRestartInterlocked = true
        // A visible Prompt chip could start local rewrite work; dismiss only the offer,
        // never an in-flight prompt task (which would have blocked engagement above).
        promptPanel.dismiss()
        return true
    }

    func releaseInstallRestartInterlock() {
        let released = installInterlock.withLock { $0.release() }
        if released {
            isInstallRestartInterlocked = false
        }
    }

    init() {
        let workerDir = Self.resolvePackagedWorkerDir()
        var initBridge: HewnBridge?
        do {
            initBridge = try HewnBridge(dataDir: nil, workerDir: workerDir)
        } catch {
            if let dec = error as? DecodingError {
                bootstrapError = "\(dec)"
            } else {
                bootstrapError = error.localizedDescription
            }
        }
        self.bridge = initBridge
        self.permissionRefresh = PermissionRefreshController(
            query: { Permissions.current() },
            onApply: { [weak self] next, retryShortcut in
                self?.applyPermissions(next, retryShortcut: retryShortcut)
            }
        )
        recorder.setPreferredDeviceUID(UserDefaults.standard.string(forKey: AudioInputDevices.defaultsKey))

        wireCallbacks()
        loadBootstrap()
        startObservers()
        startHotkeyIfPossible()
    }

    func shutdown() {
        // Stop a delivery before it borrows the clipboard, then return it if one already did.
        deliveryCancelled.withLock { $0 = true }
        ClipboardLease.shared.flush()
        promptPanel.dismiss()
        permissionTimer?.invalidate()
        permissionTimer = nil
        permissionRefresh?.stop()
        stopCaptureWatchdog()
        toastTask?.cancel()
        hotkey.stop()
        sessionGate.clear()
        sessionCueGate.cancel()
        recordingCue.stop()
        liveTranscription?.cancel()
        liveTranscription = nil
        recorder.shutdown()
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
        if let obs = appearanceObserver {
            DistributedNotificationCenter.default().removeObserver(obs)
        }
        if let obs = motionObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
    }

    private static func resolvePackagedWorkerDir() -> String? {
        if let res = Bundle.main.resourceURL?.appendingPathComponent("worker"),
           FileManager.default.fileExists(atPath: res.path) {
            return res.path
        }
        // Fallback during `swift run` from repo root.
        let dev = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("apps/desktop/src-tauri/resources/worker")
        if FileManager.default.fileExists(atPath: dev.path) {
            return dev.path
        }
        return nil
    }

    private static func detectSystemDark() -> Bool {
        let style = UserDefaults.standard.string(forKey: "AppleInterfaceStyle")
        return style?.lowercased() == "dark"
    }

    private func wireCallbacks() {
        bridge?.setDownloadProgressHandler { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if event.state == "completed" || event.state == "cancelled" || event.state == "failed" {
                    self.activeDownloads.removeValue(forKey: event.modelId)
                } else {
                    self.activeDownloads[event.modelId] = event
                }
            }
        }

        recorder.onLevel = { [weak self] level in
            let sampleTime = ProcessInfo.processInfo.systemUptime
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.activeSession?.stage == .recording,
                      !self.isCaptureStarting,
                      self.sessionGate.activeRecorderSessionID != nil else { return }
                guard !self.effectiveReduceMotion else {
                    if self.audioLevel != 0 { self.audioLevel = 0 }
                    return
                }
                if self.appSettings.latencyDiagnostics {
                    let delay = ProcessInfo.processInfo.systemUptime - sampleTime
                    self.maxLevelQueueDelay = max(self.maxLevelQueueDelay ?? 0, delay)
                }
                let smoothed = self.indicatorSampler.ingest(level: Double(level), at: sampleTime)
                self.audioLevel = smoothed
            }
        }
        recorder.onSessionEvent = { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleCaptureEvent(event)
            }
        }
        // Obsolete legacy recorder callbacks stay cleared; `onSessionEvent` owns every outcome.
        recorder.onCaptureLost = nil
        recorder.onMaxDurationReached = nil

        let recorderRef = self.recorder
        let processingRef = self.processingActive
        let interlockRef = self.installInterlock
        hotkey.canAcceptNewGesture = {
            let interlock = interlockRef.withLock { $0 }
            return InstallInterlockPolicy.allowsNewCapture(
                interlock,
                recorderRecording: recorderRef.isRecording(),
                pipelineBusy: processingRef.withLock { $0 }
            )
        }
        hotkey.onGestureTransition = { [weak self] transition in
            Task { @MainActor [weak self] in
                self?.handleGestureTransition(transition)
            }
        }
        hotkey.onTraceEvent = { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self, self.appSettings.latencyDiagnostics else { return }
                SessionDiagnosticsCorrelator.append(event, into: &self.gestureTraceEvents)
            }
        }
        // Obsolete raw Option callbacks and duplicate interruption callbacks stay unset while
        // `onGestureTransition` owns gesture transitions; `onEscapeCancel` only handles
        // non-shortcut click captures and busy transcription/rendering/insertion pipelines.
        hotkey.isSessionActive = nil
        hotkey.onOptionDown = nil
        hotkey.onOptionUp = nil
        hotkey.onOptionComboCancel = nil
        hotkey.onOtherInput = nil
        hotkey.onMonitorInterrupted = nil
        hotkey.onEscapeCancel = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleEscape()
            }
        }
    }

    private func startObservers() {
        appearanceObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.systemIsDark = Self.detectSystemDark()
                self.onAppearanceChanged?(self.effectiveNSAppearance)
            }
        }

        motionObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.osReduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                if self.effectiveReduceMotion {
                    self.audioLevel = 0
                }
            }
        }

        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1.8, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.permissionRefresh?.requestPeriodicRefresh()
            }
        }

        // Memory pressure invalidates the optional warm speech helper promptly.
        let pressure = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: DispatchQueue.global(qos: .utility)
        )
        // `@Sendable` keeps this closure off the main actor: it runs on a utility queue, and Swift 6
        // traps when a main-actor closure runs anywhere else.
        pressure.setEventHandler { @Sendable [weak self] in
            Task { @MainActor [weak self] in
                self?.bridge?.releaseSpeechHelper()
            }
        }
        pressure.resume()
        memoryPressureSource = pressure
    }

    func loadBootstrap() {
        guard let bridge else { return }
        do {
            let payload = try bridge.bootstrap()
            version = payload.version
            dataDir = payload.dataDir
            tmpDir = payload.tmpDir
            let repaired = payload.preferences.selectingLanguage(payload.preferences.spokenLanguage)
            preferences = repaired
            if repaired != payload.preferences { savePreferences(repaired) }
            overrides = payload.overrides
            appSettingsMigration = payload.appSettingsMigration
            settingsReadFailed = AppSettingsPersistenceGuard.isReadFailure(payload.appSettingsMigration)
            if settingsReadFailed {
                appSettings = AppSettingsPersistenceGuard.sanitizeAfterReadFailure(payload.appSettings)
                history = []
            } else {
                appSettings = payload.appSettings
                history = payload.history
            }
            glossary = payload.glossary
            historyRevisionGate.reset()
            catalog = payload.catalog
            installedModels = payload.installedModels
            workerStatus = payload.workerStatus
            if !payload.appSettings.onboardingComplete {
                selectDestination(.setup)
            }
            onAppearanceChanged?(effectiveNSAppearance)
            refreshIndicatorVisibility()
        } catch {
            if let dec = error as? DecodingError {
                bootstrapError = "\(dec)"
            } else {
                bootstrapError = error.localizedDescription
            }
        }
    }

    /// The timer queries off the main thread and only reacts to changes. An explicit re-check runs
    /// immediately and also retries a shortcut that failed to start while its permission was
    /// already granted.
    func refreshPermissions(retryShortcut: Bool = false) {
        permissionRefresh?.refreshNow(retryShortcut: retryShortcut)
    }

    private func applyPermissions(_ next: PermissionStatus, retryShortcut: Bool) {
        let previous = permissions
        if next != previous { permissions = next }
        switch PermissionRefreshGate.hotkeyAction(
            previous: previous,
            next: next,
            hotkeyActive: hotkeyActive,
            retryShortcut: retryShortcut
        ) {
        case .stop:
            hotkey.stop()
            hotkeyActive = false
        case .start:
            startHotkeyIfPossible()
        case .none:
            break
        }
    }

    func startHotkeyIfPossible() {
        if hotkey.start() {
            hotkeyActive = true
        } else {
            hotkeyActive = false
        }
    }

    func requestMicrophonePermission() async {
        _ = await Permissions.requestMicrophone()
        refreshPermissions()
    }

    func requestAccessibilityPermission() {
        _ = Permissions.promptAccessibility()
        refreshPermissions()
    }

    func enableOptionShortcut() {
        let granted = Permissions.requestInputMonitoring()
        refreshPermissions()
        if granted {
            startHotkeyIfPossible()
            if hotkeyActive {
                showToast("Option shortcut enabled", detail: "Hold ⌥ Option to talk, double-tap for hands-free, or press Esc to cancel.", tone: .ok)
            } else {
                showToast(
                    "Option shortcut did not start",
                    detail: "macOS allowed Input Monitoring but refused the shortcut. Quit and reopen Afterquill, then try again.",
                    tone: .error
                )
            }
        } else {
            Permissions.openInputMonitoringSettings()
            showToast(
                "Allow Input Monitoring",
                detail: "Enable Afterquill in System Settings → Privacy & Security → Input Monitoring, then re-check.",
                tone: .info
            )
        }
    }

    // MARK: - Persistence

    func selectSpokenLanguage(_ language: SpokenLanguage) {
        guard !isEnglishOnly else { return }
        let next = preferences.selectingLanguage(language)
        guard next != preferences else { return }
        savePreferences(next)
    }

    func savePreferences(_ next: GlobalPreferences) {
        guard let bridge else { return }
        do {
            preferences = try bridge.savePreferences(next.selectingLanguage(next.spokenLanguage))
        } catch {
            showToast("Could not save languages", detail: error.localizedDescription, tone: .error)
        }
    }

    private func showSettingsReadFailedToast() {
        showToast(
            "Settings file can’t be changed",
            detail: "Afterquill could not read your existing settings file, so it left the file and saved history unchanged.",
            tone: .error
        )
    }

    func saveAppSettings(_ next: AppSettings, historyChoiceExplicitlyResolved: Bool = false) {
        guard let bridge else { return }
        guard AppSettingsPersistenceGuard.canSave(settingsReadFailed: settingsReadFailed) else {
            showSettingsReadFailedToast()
            return
        }
        let previous = appSettings
        let historyTouches = next.saveHistory != previous.saveHistory
            || next.historyRetention != previous.historyRetention
        do {
            let saved = try bridge.saveAppSettings(next)
            appSettings = saved
            appSettingsMigration = AppSettingsPersistenceGuard.migrationAfterSave(
                current: appSettingsMigration,
                previous: previous,
                saved: saved,
                historyChoiceExplicitlyResolved: historyChoiceExplicitlyResolved
            )
            onAppearanceChanged?(effectiveNSAppearance)
            if historyTouches {
                // History cleanup/pruning already ran atomically with the settings save in FFI;
                // read the revisioned snapshot after it and let the gate ignore stale replies.
                if let state = try? bridge.historyState() {
                    applyHistoryState(state)
                } else if !appSettings.saveHistory {
                    history = []
                }
            }
        } catch {
            showToast("Could not save settings", detail: error.localizedDescription, tone: .error)
        }
    }

    func setReduceMotion(_ enabled: Bool) {
        reduceMotionPref = enabled
        UserDefaults.standard.set(enabled, forKey: "hewn.reduceMotion")
        if effectiveReduceMotion {
            audioLevel = 0
        }
    }

    /// Applies immediately across primary buttons and the held indicator; persists locally.
    func setAccent(_ accent: AccentPreference) {
        guard appSettings.accent != accent else { return }
        guard AppSettingsPersistenceGuard.canSave(settingsReadFailed: settingsReadFailed) else {
            showSettingsReadFailedToast()
            return
        }
        let previous = appSettings
        var next = appSettings
        next.accent = accent
        appSettings = next
        guard let bridge else { return }
        do {
            let saved = try bridge.saveAppSettings(next)
            appSettings = saved
            appSettingsMigration = AppSettingsPersistenceGuard.migrationAfterSave(
                current: appSettingsMigration,
                previous: previous,
                saved: saved,
                historyChoiceExplicitlyResolved: false
            )
        } catch {
            appSettings = previous
            showToast("Could not save accent", detail: error.localizedDescription, tone: .error)
        }
    }

    func setWarmSpeechHelper(_ enabled: Bool) {
        guard appSettings.warmSpeechHelper != enabled else { return }
        var next = appSettings
        next.warmSpeechHelper = enabled
        saveAppSettings(next)
    }

    func setWarmHelperIdleSecs(_ secs: Int) {
        guard appSettings.effectiveWarmHelperIdleSecs != secs else { return }
        var next = appSettings
        next.warmHelperIdleSecs = secs
        saveAppSettings(next)
    }

    func setPreferredMicrophoneUID(_ uid: String) {
        microphoneSelectionRevision &+= 1
        if uid.isEmpty {
            UserDefaults.standard.removeObject(forKey: AudioInputDevices.defaultsKey)
            recorder.setPreferredDeviceUID(nil)
        } else {
            UserDefaults.standard.set(uid, forKey: AudioInputDevices.defaultsKey)
            recorder.setPreferredDeviceUID(uid)
        }
    }

    func setAvoidBluetoothMicrophone(_ enabled: Bool) {
        guard appSettings.avoidBluetoothMicrophone != enabled else { return }
        var next = appSettings
        next.avoidBluetoothMicrophone = enabled
        saveAppSettings(next)
    }

    func setLatencyDiagnostics(_ enabled: Bool) {
        guard appSettings.latencyDiagnostics != enabled else { return }
        var next = appSettings
        next.latencyDiagnostics = enabled
        saveAppSettings(next)
    }

    func clearLatencyLog() {
        gestureTraceEvents.removeAll()
        activeCaptureSummary = nil
        LatencyLogWriter.clear(dataDir: dataDir)
    }

    private func recordCaptureOnlyLatency(
        trigger: String,
        gestureID: UInt64?,
        diagnostics: AudioCaptureDiagnostics,
        outcome: String,
        errorDomain: String? = nil,
        errorCode: Int? = nil
    ) {
        guard appSettings.latencyDiagnostics else { return }
        var summary = SessionDiagnosticsCorrelator.summarize(
            gestureID: gestureID,
            gestureEvents: gestureTraceEvents,
            diagnostics: diagnostics,
            outcome: outcome,
            fallbackErrorDomain: errorDomain,
            fallbackErrorCode: errorCode
        )
        summary.maxLevelQueueDelay = maxLevelQueueDelay
        var trace = LatencyTrace(trigger: trigger, releaseAt: diagnostics.stoppedAt ?? diagnostics.startRequestedAt)
        trace.applyCapture(summary)
        trace.confirmationAt = ProcessInfo.processInfo.systemUptime
        LatencyLogWriter.append(trace.record(outcome: outcome), dataDir: dataDir)
    }

    func setAppOverride(_ ov: AppOverride) {
        guard let bridge else { return }
        do {
            overrides = try bridge.setAppOverride(ov)
            showToast("Saved app override", detail: ov.appName ?? ov.appId, tone: .ok)
        } catch {
            showToast("Could not save override", detail: error.localizedDescription, tone: .error)
        }
    }

    func resetAppOverride(appId: String) {
        guard let bridge else { return }
        do {
            overrides = try bridge.resetAppOverride(appId: appId)
        } catch {
            showToast("Could not remove override", detail: error.localizedDescription, tone: .error)
        }
    }

    func saveGlossary(_ next: Glossary) {
        guard let bridge else { return }
        do {
            glossary = try bridge.saveGlossary(next)
            showToast("Glossary saved", tone: .ok)
        } catch {
            showToast("Glossary error", detail: error.localizedDescription, tone: .error)
        }
    }

    private func applyHistoryState(_ state: HistoryStateResponse) {
        guard historyRevisionGate.accept(revision: state.revision) else { return }
        history = appSettings.saveHistory ? state.entries : []
    }

    func refreshHistory() {
        guard let bridge, appSettings.saveHistory else {
            history = []
            return
        }
        if let state = try? bridge.historyState() {
            applyHistoryState(state)
        }
    }

    func setSaveHistory(_ enabled: Bool) {
        guard appSettings.saveHistory != enabled else { return }
        let next = AppSettingsPersistenceGuard.applyingSaveHistory(enabled, to: appSettings)
        saveAppSettings(next, historyChoiceExplicitlyResolved: true)
    }

    /// Explicitly keeps history off for an older profile missing `saveHistory`, dismissing the
    /// migration disclosure without enabling history or deleting any files.
    func acknowledgeLegacyHistoryOff() {
        guard appSettingsMigration?.saveHistoryNeedsChoice == true, !appSettings.saveHistory else { return }
        let next = AppSettingsPersistenceGuard.applyingSaveHistory(false, to: appSettings)
        saveAppSettings(next, historyChoiceExplicitlyResolved: true)
    }

    func setCopyDictationToClipboard(_ enabled: Bool) {
        guard appSettings.copyDictationToClipboard != enabled else { return }
        let next = AppSettingsPersistenceGuard.applyingCopyDictationToClipboard(enabled, to: appSettings)
        saveAppSettings(next)
    }

    func setHistoryRetention(_ retention: HistoryRetention) {
        guard appSettings.historyRetention != retention else { return }
        var next = appSettings
        next.historyRetention = retention
        saveAppSettings(next)
    }

    func deleteHistoryEntry(_ id: String) {
        guard let bridge else { return }
        do {
            _ = try bridge.deleteHistoryEntry(id: id)
            if let state = try? bridge.historyState() {
                applyHistoryState(state)
            } else {
                refreshHistory()
            }
        } catch {
            showToast("Could not delete history entry", detail: error.localizedDescription, tone: .error)
        }
    }

    func clearHistory() {
        guard let bridge else { return }
        do {
            _ = try bridge.clearHistory()
            if let state = try? bridge.historyState() {
                applyHistoryState(state)
            } else {
                history = []
            }
            showToast("History cleared", tone: .ok)
        } catch {
            showToast("Could not clear history", detail: error.localizedDescription, tone: .error)
        }
    }

    func completeOnboarding() {
        var next = appSettings
        next.onboardingComplete = true
        saveAppSettings(next)
        dismissSetup()
    }

    // MARK: - Models

    func downloadModel(
        _ modelId: String,
        thenUseParakeet: Bool = false,
        thenUseTinyASR: SpokenLanguage? = nil
    ) {
        guard !isInstallRestartInterlockedNow, let bridge, !isBusyModelOp else { return }
        isBusyModelOp = true
        activeDownloads[modelId] = DownloadProgressEvent(
            jobId: nil,
            modelId: modelId,
            fileName: nil,
            fileIndex: nil,
            fileCount: nil,
            bytesDone: 0,
            bytesTotal: nil,
            overallDone: 0,
            overallTotal: nil,
            state: "starting",
            message: "Connecting…"
        )
        Task { [weak self] in
            let result = await Task.detached { () -> Result<[InstalledModel], Error> in
                Result { try bridge.downloadModel(modelId: modelId) }
            }.value
            guard let self else { return }
            switch result {
            case .success(let updated):
                let next = speechSettingsAfterInstall(
                    before: self.installedModels,
                    after: updated,
                    settings: self.appSettings,
                    thenUseParakeet: thenUseParakeet
                )
                if next != self.appSettings { self.saveAppSettings(next) }
                self.installedModels = updated
                if let thenUseTinyASR { self.selectTinyASR(thenUseTinyASR) }
                self.activeDownloads.removeValue(forKey: modelId)
                self.isBusyModelOp = false
                bridge.releaseSpeechHelper()
                self.showToast("Model ready", detail: "Verified and stored locally for offline use.", tone: .ok)
            case .failure(let error):
                self.activeDownloads.removeValue(forKey: modelId)
                self.isBusyModelOp = false
                let msg = error.localizedDescription
                if !msg.lowercased().contains("cancel") {
                    self.showToast("Download failed", detail: msg, tone: .error)
                } else {
                    self.showToast("Download cancelled", tone: .info)
                }
            }
        }
    }

    func cancelDownload() {
        bridge?.cancelDownload()
    }

    func importModelPrompt(kind: String) {
        guard !isInstallRestartInterlockedNow else { return }
        let panel = NSOpenPanel()
        panel.title = kind == "speech" ? "Import local speech model (.bin)" : "Import local rewrite model (.gguf)"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url, let bridge else { return }
        let name = url.deletingPathExtension().lastPathComponent
        isBusyModelOp = true
        Task { [weak self] in
            let result = await Task.detached { () -> Result<[InstalledModel], Error> in
                Result { try bridge.importModel(kind: kind, path: url.path, name: name) }
            }.value
            guard let self else { return }
            switch result {
            case .success(let updated):
                let next = speechSettingsAfterInstall(
                    before: self.installedModels,
                    after: updated,
                    settings: self.appSettings
                )
                if next != self.appSettings { self.saveAppSettings(next) }
                self.installedModels = updated
                self.isBusyModelOp = false
                bridge.releaseSpeechHelper()
                self.showToast("Model imported", detail: name, tone: .ok)
            case .failure(let error):
                self.isBusyModelOp = false
                self.showToast("Import failed", detail: error.localizedDescription, tone: .error)
            }
        }
    }

    func verifyModel(_ modelId: String) {
        guard !isInstallRestartInterlockedNow, let bridge else { return }
        isBusyModelOp = true
        Task { [weak self] in
            let result = await Task.detached { () -> Result<[InstalledModel], Error> in
                Result { try bridge.verifyModel(modelId: modelId) }
            }.value
            guard let self else { return }
            switch result {
            case .success(let updated):
                self.installedModels = updated
                self.isBusyModelOp = false
                self.showToast("Model checksum verified", tone: .ok)
            case .failure(let error):
                self.isBusyModelOp = false
                self.showToast("Verification failed", detail: error.localizedDescription, tone: .error)
            }
        }
    }

    func rollbackModel(_ modelId: String) {
        guard !isInstallRestartInterlockedNow, let bridge else { return }
        do {
            installedModels = try bridge.rollbackModel(modelId: modelId)
            bridge.releaseSpeechHelper()
            showToast("Rolled back model", tone: .ok)
        } catch {
            showToast("Rollback unavailable", detail: error.localizedDescription, tone: .warn)
        }
    }

    func removeModel(_ modelId: String) {
        guard !isInstallRestartInterlockedNow, let bridge else { return }
        do {
            installedModels = try bridge.removeModel(modelId: modelId)
            bridge.releaseSpeechHelper()
            showToast("Model removed", tone: .info)
        } catch {
            showToast("Could not remove model", detail: error.localizedDescription, tone: .error)
        }
    }

    // MARK: - Dictation flow

    /// Click/tray entry point. Hold and hands-free shortcut gestures go through
    /// `HotkeyMonitor.onGestureTransition`; click-started sessions remain controllable here.
    func startDictation(triggerMode: String) {
        guard !isInstallRestartInterlockedNow else { return }
        if triggerMode == "hold" {
            guard canBeginCapture(
                recorderRecording: recorder.isRecording() || sessionGate.activeRecorderSessionID != nil,
                pipelineBusy: isPipelineBusy
            ) else { return }
            beginCapture(triggerMode: triggerMode, gestureId: nil)
            return
        }
        let isActiveCapture = sessionGate.activeRecorderSessionID != nil || recorder.isRecording()
        if !isActiveCapture && isPipelineBusy {
            // Never let a click/toggle action replace an in-flight transcript or worker unwind.
            return
        }
        let wasHandsFree = sessionGate.isHandsFree
        let wasStarting = isCaptureStarting
        let previousTriggerMode = activeSession?.triggerMode
        _ = hotkey.resetGesture(atMs: DictationClock.nowMs())
        if isActiveCapture {
            if wasStarting {
                cancelActiveDictation(silent: true)
            } else if wasHandsFree || previousTriggerMode == "toggle" {
                stopAndProcessDictation()
            } else {
                cancelActiveDictation(silent: true)
            }
            return
        }
        beginCapture(triggerMode: "toggle", gestureId: nil)
    }

    func useBuiltInMicrophone() {
        guard !isResolvingBuiltInMicrophone else { return }
        isResolvingBuiltInMicrophone = true
        let selectionRevision = microphoneSelectionRevision
        Task { [weak self] in
            let snapshot = await Task.detached(priority: .userInitiated) {
                AudioInputDeviceSnapshot.discover()
            }.value
            guard let self else { return }
            self.isResolvingBuiltInMicrophone = false
            // A microphone selection made while enumerating wins over this action.
            guard self.microphoneSelectionRevision == selectionRevision else { return }
            guard let builtIn = AudioInputDevices.builtInDevice(in: snapshot.devices) else {
                self.showToast("Built-in microphone unavailable", tone: .warn)
                return
            }
            self.setPreferredMicrophoneUID(builtIn.uid)
            self.lastFailureSuggestsBuiltInMic = false
            self.showToast(
                "Switched to \(builtIn.displayLabel)",
                detail: "Your system input and headphone playback were left unchanged.",
                tone: .ok
            )
        }
    }

    func recoverInterruptedSpeech() {
        guard !isInstallRestartInterlockedNow,
              !interruptedPartialSamples.isEmpty,
              let session = activeSession,
              !isPipelineBusy,
              sessionGate.activeRecorderSessionID == nil else { return }
        let samples = interruptedPartialSamples
        interruptedPartialSamples = []
        lastFailureSuggestsBuiltInMic = false
        let target = capturedTarget
        runTranscriptionPipeline(
            captured: AudioChunkSlice(samples),
            session: session,
            target: target,
            live: nil,
            releaseAt: ProcessInfo.processInfo.systemUptime
        )
    }

    private func beginCapture(triggerMode: String, gestureId: UInt64?) {
        guard let bridge,
              !isInstallRestartInterlockedNow,
              canBeginCapture(
                recorderRecording: recorder.isRecording() || sessionGate.activeRecorderSessionID != nil,
                pipelineBusy: isPipelineBusy
              ) else {
            if let gestureId {
                _ = hotkey.notifyCaptureFailed(gestureId: gestureId, atMs: DictationClock.nowMs())
            }
            return
        }
        audioLevel = 0
        indicatorSampler.reset()
        stopCaptureWatchdog()
        lastFailureSuggestsBuiltInMic = false
        interruptedPartialSamples = []
        activeCaptureSummary = nil
        maxLevelQueueDelay = nil
        if let gestureId {
            gestureTraceEvents.removeAll { $0.gestureId != gestureId }
        } else {
            gestureTraceEvents.removeAll()
        }

        if let session = activeSession, session.stage == .review {
            setAsideDraft = SetAsideDraft(
                session: session,
                target: capturedTarget,
                recordedHistorySessionId: recordedHistorySessionId
            )
        }
        promptPanel.dismiss()
        let target = TextInserter.captureCurrentTarget()
        capturedTarget = target
        let resolved = (try? bridge.resolvePreferences(appId: target?.bundleId)) ?? ResolvedPreferences(
            schemaVersion: 1,
            spokenLanguage: activePreferences.spokenLanguage,
            hiScript: activePreferences.hiScript,
            knScript: activePreferences.knScript,
            resolvedFromApp: nil,
            spokenLanguageOverridden: false,
            hiScriptOverridden: false,
            knScriptOverridden: false,
            outputMode: activePreferences.outputMode,
            outputModeOverridden: false,
            removeHesitations: removesHesitations,
            hesitationWords: appSettings.hesitationWords
        )
        // Capture one immutable preference snapshot and derived speech task for the whole
        // session. Changing settings mid-recording only applies to the next session.
        let task = speechTask(for: resolved)
        let sessionId = UUID().uuidString
        currentSessionId = sessionId
        recordedHistorySessionId = nil

        func errorSession(_ message: String) -> ActiveSession {
            ActiveSession(
                id: sessionId,
                stage: .error,
                triggerMode: triggerMode,
                sourceAppId: target?.bundleId,
                sourceAppName: target?.appName,
                preferences: resolved,
                rawTranscript: "",
                detectedLanguage: nil,
                elapsedMs: nil,
                renderResult: nil,
                rewriteReview: nil,
                acceptedHunkIds: [],
                rewriteRunning: false,
                rewriteError: nil,
                receipt: nil,
                errorMessage: message,
                task: task
            )
        }

        if permissions.microphone != .granted {
            if let gestureId {
                _ = hotkey.notifyCaptureFailed(gestureId: gestureId, atMs: DictationClock.nowMs())
            }
            activeSession = errorSession("Allow Microphone access in Setup or System Settings.")
            isCaptureStarting = false
            isCaptureRecovering = false
            refreshIndicatorVisibility()
            return
        }
        // An app can have its own language, so check the model for this dictation.
        guard speechModel(language: resolved.spokenLanguage, mode: effectiveOutputMode(for: resolved)) != nil else {
            if let gestureId {
                _ = hotkey.notifyCaptureFailed(gestureId: gestureId, atMs: DictationClock.nowMs())
            }
            activeSession = errorSession(
                tinyASRSelected(models: installedModels, settings: appSettings)
                    ? (tinyPackHint(resolved.spokenLanguage, mode: effectiveOutputMode(for: resolved), catalog: catalog?.models ?? [])
                       ?? "Choose an installed TinyASR language or download Whisper in Local models.")
                    : "No local speech model installed. Download one in Local models."
            )
            isCaptureStarting = false
            isCaptureRecovering = false
            refreshIndicatorVisibility()
            return
        }

        let gestureToken = gestureId.map(String.init)
        recorder.setAvoidBluetoothMicrophone(appSettings.avoidBluetoothMicrophone)
        let handle = recorder.startSession(gestureID: gestureToken)
        sessionGate.activate(
            appSessionID: sessionId,
            recorderSessionID: handle.sessionID,
            gestureID: gestureId,
            triggerMode: triggerMode
        )
        sessionCueGate.arm(sessionID: handle.sessionID, gestureID: gestureToken)
        isCaptureStarting = true
        isCaptureRecovering = false
        activeSession = ActiveSession(
            id: sessionId,
            stage: .recording,
            triggerMode: triggerMode,
            sourceAppId: target?.bundleId,
            sourceAppName: target?.appName,
            preferences: resolved,
            rawTranscript: "",
            detectedLanguage: nil,
            elapsedMs: nil,
            renderResult: nil,
            rewriteReview: nil,
            acceptedHunkIds: [],
            rewriteRunning: false,
            rewriteError: nil,
            receipt: nil,
            errorMessage: nil,
            task: task
        )
        refreshIndicatorVisibility()
        if appSettings.warmSpeechHelper {
            bridge.setSpeechHelperIdlePaused(true)
        }
        prepareSpeechHelperIfEnabled(language: resolved.spokenLanguage, task: task)
    }

    private func startLiveTranscriptionIfEnabled(session: ActiveSession) {
        guard appSettings.warmSpeechHelper, let bridge, liveTranscription == nil else { return }
        let language = session.preferences.spokenLanguage
        let task = session.task ?? speechTask(for: session.preferences)
        liveTranscription = LiveTranscription(
            recorder: recorder,
            directory: URL(fileURLWithPath: tmpDir.isEmpty ? NSTemporaryDirectory() : tmpDir),
            // Automatic detection, translation and scripts without word spaces need the full
            // context. Start with the measured English path.
            joinsParts: language == .en && task == .transcribe,
            transcribe: { try bridge.transcribeWav(path: $0.path, language: language, task: task, ahead: true) },
            stopRequest: { bridge.cancelAhead() }
        )
    }

    private func prepareSpeechHelperIfEnabled(language: SpokenLanguage, task: SpeechTask) {
        guard appSettings.warmSpeechHelper, let bridge else { return }
        Task.detached {
            _ = try? bridge.prepareTranscription(language: language, task: task)
        }
    }

    func stopAndProcessDictation(releaseAt: TimeInterval? = nil, expectedGestureId: UInt64? = nil) {
        if let expectedGestureId, sessionGate.activeGestureID != expectedGestureId {
            return
        }
        guard let session = activeSession, session.stage == .recording else { return }
        guard let outcome = recorder.stopSession(reason: .releasedDuringStartup, waitForTeardown: false) else {
            // The recorder already finalized this session (its terminal event is already queued on
            // MainActor). Keep `sessionGate`, `sessionCueGate`, and `liveTranscription` intact so
            // `handleCaptureEvent` delivers the failure/interruption and preserves partial audio.
            return
        }
        if expectedGestureId == nil, sessionGate.activeGestureID != nil {
            _ = hotkey.resetGesture(atMs: DictationClock.nowMs())
        }
        let gestureID = sessionGate.activeGestureID
        let triggerMode = session.triggerMode
        let target = capturedTarget
        let live = liveTranscription
        liveTranscription = nil
        sessionGate.clear()
        sessionCueGate.cancel()
        isCaptureStarting = false
        isCaptureRecovering = false
        audioLevel = 0
        indicatorSampler.reset()
        stopCaptureWatchdog()
        refreshIndicatorVisibility()

        switch outcome {
        case .finished(let result):
            if appSettings.latencyDiagnostics {
                activeCaptureSummary = SessionDiagnosticsCorrelator.summarize(
                    gestureID: gestureID,
                    gestureEvents: gestureTraceEvents,
                    diagnostics: result.diagnostics,
                    outcome: "finished"
                )
            }
            guard result.hasUsableAudio, result.hasNonZeroAudio else {
                live?.cancel()
                bridge?.setSpeechHelperIdlePaused(false)
                recordCaptureOnlyLatency(
                    trigger: triggerMode,
                    gestureID: gestureID,
                    diagnostics: result.diagnostics,
                    outcome: "no_audio"
                )
                activeCaptureSummary = nil
                handleZeroFrameFailure(message: result.missingAudioMessage, suggestBuiltInMic: result.suggestBuiltInMic)
                return
            }
            runTranscriptionPipeline(
                captured: result.chunks,
                session: session,
                target: target,
                live: live,
                releaseAt: releaseAt ?? ProcessInfo.processInfo.systemUptime
            )
        case .cancelled(_, _, let diagnostics):
            live?.cancel()
            bridge?.setSpeechHelperIdlePaused(false)
            recordCaptureOnlyLatency(
                trigger: triggerMode,
                gestureID: gestureID,
                diagnostics: diagnostics,
                outcome: "cancelled"
            )
            activeCaptureSummary = nil
            if !restoreSetAsideDraft() {
                activeSession?.stage = .cancelled
                activeSession?.errorMessage = nil
            }
            refreshIndicatorVisibility()
        case .interrupted(_, let failure, let partialSamples, let diagnostics):
            live?.cancel()
            bridge?.setSpeechHelperIdlePaused(false)
            if appSettings.latencyDiagnostics {
                activeCaptureSummary = SessionDiagnosticsCorrelator.summarize(
                    gestureID: gestureID,
                    gestureEvents: gestureTraceEvents,
                    diagnostics: diagnostics,
                    outcome: "interrupted",
                    fallbackErrorDomain: failure.errorDomain,
                    fallbackErrorCode: failure.errorCode
                )
                recordCaptureOnlyLatency(
                    trigger: triggerMode,
                    gestureID: gestureID,
                    diagnostics: diagnostics,
                    outcome: "interrupted",
                    errorDomain: failure.errorDomain,
                    errorCode: failure.errorCode
                )
            }
            lastFailureSuggestsBuiltInMic = failure.suggestBuiltInMic
            interruptedPartialSamples = partialSamples
            activeSession?.stage = .error
            activeSession?.errorMessage = failure.message
            refreshIndicatorVisibility()
        case .failed(_, let failure, let diagnostics):
            live?.cancel()
            bridge?.setSpeechHelperIdlePaused(false)
            recordCaptureOnlyLatency(
                trigger: triggerMode,
                gestureID: gestureID,
                diagnostics: diagnostics,
                outcome: "failed",
                errorDomain: failure.errorDomain,
                errorCode: failure.errorCode
            )
            activeCaptureSummary = nil
            handleZeroFrameFailure(
                message: failure.message.isEmpty ? "Microphone didn’t start" : failure.message,
                suggestBuiltInMic: failure.suggestBuiltInMic
            )
        }
    }

    private func handleZeroFrameFailure(message: String, suggestBuiltInMic: Bool) {
        lastFailureSuggestsBuiltInMic = suggestBuiltInMic
        interruptedPartialSamples = []
        activeSession?.stage = .error
        activeSession?.errorMessage = message
        refreshIndicatorVisibility()
    }

    private func runTranscriptionPipeline(
        captured: AudioChunkSlice,
        session initialSession: ActiveSession,
        target: CapturedTarget?,
        live: LiveTranscription?,
        releaseAt: TimeInterval
    ) {
        guard let bridge else { return }
        var session = initialSession
        let sessionId = session.id
        let tmpDirURL = URL(fileURLWithPath: tmpDir.isEmpty ? NSTemporaryDirectory() : tmpDir)
        let reviewBeforeInsert = UserDefaults.standard.bool(forKey: "afterquill.reviewBeforeInsert")
        let language = session.preferences.spokenLanguage
        let prefs = session.preferences
        let task = session.task ?? speechTask(for: prefs)
        let outputMode = task == .translateToEnglish ? OutputMode.translateToEnglish : effectiveOutputMode(for: prefs)
        let wantsRewrite = appSettings.rewriteEnabled
            && rewriteModelInstalled != nil
            && workerStatus.llamaAvailable
            && outputMode == .plain
        let latencyEnabled = appSettings.latencyDiagnostics
        let triggerMode = session.triggerMode

        // This press became a real dictation, so it replaces the earlier draft.
        setAsideDraft = nil
        session.stage = .transcribing
        session.errorMessage = nil
        activeSession = session
        processingActive.withLock { $0 = true }
        refreshIndicatorVisibility()

        let recorder = self.recorder
        let processingActive = self.processingActive
        let pending = PendingRecording(captured)
        Task { [weak self] in
            defer {
                self?.liveTranscription = nil
                bridge.setSpeechHelperIdlePaused(false)
                processingActive.withLock { $0 = false }
            }
            let work = await Task.detached { () -> DictationPipelineWork in
                var metrics = TranscriptionMetrics()
                do {
                    let ready = try await live?.finish(pending.snapshot()) ?? LiveTranscription.Ready()
                    func transcribe(from offset: Int) throws -> TranscriptionResponse {
                        try live?.checkCancellation()
                        if let tail = ready.tail, tail.start == offset {
                            if offset == 0 { pending.release() }
                            metrics.wavDoneAt = ProcessInfo.processInfo.systemUptime
                            metrics.workerStartAt = metrics.wavDoneAt
                            return tail.response
                        }
                        let url = try pending.write(from: offset) { audio in
                            try recorder.writeRecording(audio, in: tmpDirURL, droppingFirst: offset)
                        }
                        defer { try? FileManager.default.removeItem(at: url) }
                        metrics.wavDoneAt = ProcessInfo.processInfo.systemUptime
                        metrics.workerStartAt = metrics.wavDoneAt
                        try live?.checkCancellation()
                        return try bridge.transcribeWav(path: url.path, language: language, task: task)
                    }
                    let transcription = try ready.prefix.finalize(transcribe: transcribe)
                    pending.release()
                    metrics.workerDoneAt = ProcessInfo.processInfo.systemUptime
                    metrics.timings = transcription.timings
                    // A failed translation is a plain transcript, and must be rendered as one.
                    var renderPrefs = prefs
                    if transcription.translationError != nil { renderPrefs.outputMode = .plain }
                    // Keep partial results intact so a missing-words warning always reaches Review.
                    if transcription.reviewReason != nil || transcription.translationError != nil {
                        renderPrefs.removeHesitations = false
                    }
                    var renderResult = try bridge.render(
                        text: transcription.text,
                        detectedLanguage: transcription.detectedLanguage,
                        modelId: transcription.modelId,
                        textTranslated: transcription.sourceText != nil,
                        preferences: renderPrefs,
                        task: transcription.task ?? task,
                        speech: true
                    )
                    if let reason = transcription.reviewReason {
                        renderResult.warnings.insert(incompleteTranscriptWarning(reason), at: 0)
                    }
                    if let reason = transcription.translationError {
                        renderResult.warnings.insert(translationFailedWarning(reason), at: 0)
                    }
                    metrics.renderDoneAt = ProcessInfo.processInfo.systemUptime
                    return .success(transcription, renderResult, metrics)
                } catch {
                    if metrics.workerStartAt != nil && metrics.workerDoneAt == nil {
                        metrics.workerDoneAt = ProcessInfo.processInfo.systemUptime
                    }
                    return .failure(error, metrics)
                }
            }.value

            guard let self, self.currentSessionId == sessionId else { return }
            if self.activeSession?.stage == .cancelled { return }

            self.activeCaptureSummary?.maxLevelQueueDelay = self.maxLevelQueueDelay
            let captureSummary = self.activeCaptureSummary
            self.activeCaptureSummary = nil
            var trace: LatencyTrace? = latencyEnabled
                ? LatencyTrace(trigger: triggerMode, releaseAt: releaseAt)
                : nil
            trace?.applyCapture(captureSummary)
            func applyMetrics(_ metrics: TranscriptionMetrics) {
                trace?.apply(metrics)
            }
            var latencyOutcome: String?
            // Written as the pipeline unwinds, so the record also has the time of the next accepted press.
            defer {
                if let latencyOutcome, self.appSettings.latencyDiagnostics, var done = trace {
                    done.readyForNextPressAt = ProcessInfo.processInfo.systemUptime
                    LatencyLogWriter.append(done.record(outcome: latencyOutcome), dataDir: self.dataDir)
                }
            }
            @MainActor func finishLatency(outcome: String, confirmationAt: TimeInterval) {
                guard trace != nil else { return }
                if trace?.confirmationAt == nil {
                    trace?.confirmationAt = confirmationAt
                }
                latencyOutcome = outcome
            }

            switch work {
            case .failure(let error, let metrics):
                applyMetrics(metrics)
                self.activeSession?.stage = .error
                self.activeSession?.errorMessage = error.localizedDescription
                finishLatency(outcome: "error", confirmationAt: ProcessInfo.processInfo.systemUptime)
                self.refreshIndicatorVisibility()

            case .success(let transcription, let renderResult, let metrics):
                applyMetrics(metrics)
                self.activeSession?.rawTranscript = transcription.sourceText ?? transcription.text
                self.activeSession?.task = transcription.task ?? task
                self.activeSession?.modelId = transcription.modelId
                if transcription.translationError != nil {
                    self.activeSession?.preferences.outputMode = .plain
                }
                if transcription.reviewReason != nil || transcription.translationError != nil {
                    self.activeSession?.preferences.removeHesitations = false
                }
                self.activeSession?.detectedLanguage = transcription.detectedLanguage
                self.activeSession?.elapsedMs = transcription.elapsedMs
                self.activeSession?.renderResult = renderResult
                if self.activeSession?.finishIfOnlyHesitations() == true {
                    finishLatency(outcome: "empty", confirmationAt: ProcessInfo.processInfo.systemUptime)
                    self.refreshIndicatorVisibility()
                    return
                }

                let clipboardPolicy = self.clipboardPolicy
                let route = decideDeliveryRoute(
                    wantsRewrite: wantsRewrite,
                    renderResult: renderResult,
                    outputMode: outputMode,
                    reviewBeforeInsert: reviewBeforeInsert
                )
                switch route {
                case .openReview(let runRewrite):
                    self.activeSession?.stage = .review
                    finishLatency(outcome: "review", confirmationAt: ProcessInfo.processInfo.systemUptime)
                    self.selectDestination(.review)
                    self.onShowMainWindow?()
                    self.refreshIndicatorVisibility()
                    if runRewrite {
                        await self.runRewrite(sessionId: sessionId, renderedText: renderResult.renderedText, prefs: prefs)
                    }
                    return

                case .copyOnlyNoFocusSteal(let text, let reason):
                    // Never activate Afterquill or jump to Review. Do not write the clipboard
                    // when automatic copying is off; keep the draft recoverable in Dictation.
                    self.activeSession?.stage = .inserting
                    let capture = latencyEnabled ? DeliveryTimingCapture() : nil
                    let timing = makeDeliveryTimingHandler(capture)
                    let cancelled = self.beginDelivery()
                    let secureInputActive = TextInserter.isSecureInputActive()
                    let delivery = await Task.detached { () -> (DeliveryReceipt, DeliveryTimingCapture?) in
                        let result = TextInserter.deliverDetailed(
                            text: text,
                            target: target,
                            bridge: bridge,
                            allowAutoPaste: false,
                            clipboardPolicy: clipboardPolicy,
                            secureInputActive: secureInputActive,
                            isCancelled: { cancelled.withLock { $0 } },
                            timing: timing
                        )
                        capture?.mark(.completed)
                        return (DeliveryReceipt(from: result), capture)
                    }.value

                    // Both belong to the finished delivery, even if a newer session has started.
                    self.recordHistoryOnce(
                        sessionId: sessionId, triggerMode: triggerMode, text: text, appName: target?.appName
                    )
                    TextInserter.wakeAccessibilityTreeIfNeeded(for: target)
                    guard self.currentSessionId == sessionId,
                          self.activeSession?.stage != .cancelled else { return }
                    trace?.applyDelivery(delivery.1)
                    var receipt = delivery.0
                    trace?.applyDeliveryOutcome(
                        method: receipt.insertionMethod.rawValue,
                        clipboardStatus: receipt.clipboardStatus.rawValue
                    )
                    self.activeSession?.finalText = text
                    let failureNote = DeliveryMessagePolicy.renderFailureNote(
                        errorMessage: reason,
                        receipt: receipt
                    )
                    if receipt.outcome == .manualOnly {
                        self.activeSession?.errorMessage = failureNote.isEmpty ? receipt.detail : failureNote
                    } else if !failureNote.isEmpty {
                        receipt.detail = "\(receipt.detail) \(failureNote)"
                        self.activeSession?.errorMessage = failureNote
                    }
                    self.activeSession?.receipt = receipt
                    self.activeSession?.stage = (receipt.outcome == .manualOnly && !receipt.insertionSucceeded) ? .error : .ready
                    finishLatency(outcome: receipt.outcome.rawValue, confirmationAt: ProcessInfo.processInfo.systemUptime)
                    self.refreshIndicatorVisibility()

                case .directDeliver(let text, let hasWarning):
                    // Never activate Afterquill or switch destination to Review automatically.
                    self.activeSession?.stage = .inserting
                    let capture = latencyEnabled ? DeliveryTimingCapture() : nil
                    let timing = makeDeliveryTimingHandler(capture)
                    let cancelled = self.beginDelivery()
                    let secureInputActive = TextInserter.isSecureInputActive()
                    let delivery = await Task.detached { () -> (DeliveryReceipt, DeliveryTimingCapture?) in
                        let result = TextInserter.deliverDetailed(
                            text: text,
                            target: target,
                            bridge: bridge,
                            allowAutoPaste: true,
                            clipboardPolicy: clipboardPolicy,
                            secureInputActive: secureInputActive,
                            isCancelled: { cancelled.withLock { $0 } },
                            timing: timing
                        )
                        capture?.mark(.completed)
                        return (DeliveryReceipt(from: result), capture)
                    }.value

                    // Both belong to the finished delivery, even if a newer session has started.
                    self.recordHistoryOnce(
                        sessionId: sessionId, triggerMode: triggerMode, text: text, appName: target?.appName
                    )
                    TextInserter.wakeAccessibilityTreeIfNeeded(for: target)
                    guard self.currentSessionId == sessionId,
                          self.activeSession?.stage != .cancelled else { return }
                    let receipt = delivery.0
                    trace?.applyDelivery(delivery.1)
                    trace?.applyDeliveryOutcome(
                        method: receipt.insertionMethod.rawValue,
                        clipboardStatus: receipt.clipboardStatus.rawValue
                    )
                    if hasWarning {
                        // renderResult warnings stay attached so Review remains available on demand.
                        self.activeSession?.errorMessage = renderResult.warnings.first?.message
                            ?? "Review note available in Afterquill."
                    }
                    self.activeSession?.finalText = text
                    self.activeSession?.receipt = receipt
                    // Keep stage .ready when insertion succeeded even if clipboard copying failed.
                    self.activeSession?.stage = (receipt.outcome == .manualOnly && !receipt.insertionSucceeded) ? .error : .ready
                    if (receipt.outcome == .unconfirmed && !receipt.pasteWasSent)
                        || (receipt.outcome == .manualOnly && !receipt.insertionSucceeded) {
                        self.activeSession?.errorMessage = receipt.detail
                    }
                    finishLatency(outcome: receipt.outcome.rawValue, confirmationAt: ProcessInfo.processInfo.systemUptime)
                    self.offerPrompt(receipt, text: text, target: target)
                    self.refreshIndicatorVisibility()
                }
            }
        }
    }

    func cancelActiveDictation(silent _: Bool = true, expectedGestureId: UInt64? = nil) {
        if let expectedGestureId, sessionGate.activeGestureID != expectedGestureId {
            return
        }
        deliveryCancelled.withLock { $0 = true }
        let stage = activeSession?.stage
        let wasActive = sessionGate.activeRecorderSessionID != nil
            || recorder.isRecording()
            || processingActive.withLock { $0 }
            || stage == .recording
            || stage == .transcribing
            || stage == .rendering
            || stage == .inserting
        // Do not clear processingActive here: the owning pipeline clears it in its defer once
        // the cancelled worker/delivery has actually unwound, keeping new captures blocked.
        stopCaptureWatchdog()
        liveTranscription?.cancel()
        liveTranscription = nil
        let activeGesture = sessionGate.activeGestureID
        sessionGate.clear()
        sessionCueGate.cancel()
        isCaptureStarting = false
        isCaptureRecovering = false
        let triggerMode = activeSession?.triggerMode ?? "hold"
        let outcome = recorder.cancelSession(waitForTeardown: false)
        if case .cancelled(_, _, let diagnostics) = outcome {
            recordCaptureOnlyLatency(
                trigger: triggerMode,
                gestureID: activeGesture,
                diagnostics: diagnostics,
                outcome: "cancelled"
            )
        }
        activeCaptureSummary = nil
        bridge?.cancelWorker()
        bridge?.setSpeechHelperIdlePaused(false)
        audioLevel = 0
        indicatorSampler.reset()
        if stage == .recording, restoreSetAsideDraft() {
            // Cancelled before any speech was processed: go back to the draft.
        } else if wasActive, activeSession?.stage != .cancelled {
            lastCancelledSessionId = activeSession?.id
            activeSession?.stage = .cancelled
            activeSession?.errorMessage = nil
        }
        refreshIndicatorVisibility()
    }

    private var isPipelineBusy: Bool {
        if processingActive.withLock({ $0 }) { return true }
        switch activeSession?.stage {
        case .transcribing, .rendering, .inserting:
            return true
        default:
            return false
        }
    }

    /// Puts back the draft that the current tentative capture replaced. Returns false when none was.
    private func restoreSetAsideDraft() -> Bool {
        guard let draft = setAsideDraft else { return false }
        setAsideDraft = nil
        var session = draft.session
        // A rewrite that finished meanwhile was dropped as stale; let the user run it again.
        session.rewriteRunning = false
        activeSession = session
        currentSessionId = session.id
        capturedTarget = draft.target
        recordedHistorySessionId = draft.recordedHistorySessionId
        return true
    }

    private func handleGestureTransition(_ transition: DictationGestureTransition) {
        guard transition.effect != .none else { return }
        let releaseAt = Double(transition.eventAtMs) / 1000.0
        switch transition.effect {
        case .startShortcutCapture:
            beginCapture(triggerMode: "hold", gestureId: transition.gestureId)
        case .latchHandsFree:
            beginCapture(triggerMode: "hands-free", gestureId: transition.gestureId)
        case .finishCapture:
            stopAndProcessDictation(releaseAt: releaseAt, expectedGestureId: transition.gestureId)
        case .cancelCapture:
            cancelActiveDictation(silent: true, expectedGestureId: transition.gestureId)
        case .clearPending, .discardFirstTap, .none:
            // Tentative taps and combos never open a microphone session.
            break
        }
    }

    private func handleCaptureEvent(_ event: AudioCaptureEvent) {
        let soundEnabled = UserDefaults.standard.object(forKey: "hewn.recordingStartSound") as? Bool ?? true
        let action = CaptureSessionEventRouter.route(
            event,
            sessionGate: &sessionGate,
            cueGate: &sessionCueGate,
            soundEnabled: soundEnabled
        )
        switch action {
        case .ignore:
            return
        case .markStarting:
            isCaptureStarting = true
            isCaptureRecovering = false
            refreshIndicatorVisibility()
        case .firstBufferAccepted(let playCue, let notifyGestureID):
            isCaptureStarting = false
            isCaptureRecovering = false
            if let notifyGestureID {
                _ = hotkey.notifyCaptureReady(gestureId: notifyGestureID, atMs: DictationClock.nowMs())
            }
            if playCue {
                recordingCue.play()
            }
            if let session = activeSession, session.stage == .recording {
                startLiveTranscriptionIfEnabled(session: session)
            }
            if clipboardPolicy == .restore, let target = capturedTarget {
                // The microphone is running, so this can no longer delay it.
                let ticket = ClipboardLease.shared.prefetchTicket()
                Task.detached(priority: .utility) {
                    TextInserter.saveClipboardIfPasteIsLikely(for: target, ticket: ticket)
                }
            }
            refreshIndicatorVisibility()
        case .markRecovering:
            isCaptureRecovering = true
            refreshIndicatorVisibility()
        case .markRecovered:
            isCaptureRecovering = false
            refreshIndicatorVisibility()
        case .maxDurationReached(let gestureID):
            if gestureID != nil {
                if let transition = hotkey.forceFinishGesture(atMs: DictationClock.nowMs()) {
                    handleGestureTransition(transition)
                }
            } else if sessionGate.hasReceivedFirstBuffer {
                stopAndProcessDictation()
            } else {
                cancelActiveDictation(silent: true)
            }
        case .finished(let result):
            guard let session = activeSession, session.stage == .recording else { return }
            let live = liveTranscription
            liveTranscription = nil
            isCaptureStarting = false
            isCaptureRecovering = false
            audioLevel = 0
            indicatorSampler.reset()
            stopCaptureWatchdog()
            refreshIndicatorVisibility()
            if appSettings.latencyDiagnostics {
                activeCaptureSummary = SessionDiagnosticsCorrelator.summarize(
                    gestureID: result.diagnostics.gestureID.flatMap(UInt64.init),
                    gestureEvents: gestureTraceEvents,
                    diagnostics: result.diagnostics,
                    outcome: "finished"
                )
            }
            if result.hasUsableAudio, result.hasNonZeroAudio {
                runTranscriptionPipeline(
                    captured: result.chunks,
                    session: session,
                    target: capturedTarget,
                    live: live,
                    releaseAt: ProcessInfo.processInfo.systemUptime
                )
            } else {
                live?.cancel()
                bridge?.setSpeechHelperIdlePaused(false)
                recordCaptureOnlyLatency(
                    trigger: session.triggerMode,
                    gestureID: result.diagnostics.gestureID.flatMap(UInt64.init),
                    diagnostics: result.diagnostics,
                    outcome: "no_audio"
                )
                activeCaptureSummary = nil
                handleZeroFrameFailure(message: result.missingAudioMessage, suggestBuiltInMic: result.suggestBuiltInMic)
            }
        case .interrupted(let failure, let partialSamples, let notifyGestureID, let diagnostics):
            if let notifyGestureID {
                _ = hotkey.notifyCaptureFailed(gestureId: notifyGestureID, atMs: DictationClock.nowMs())
            }
            let triggerMode = activeSession?.triggerMode ?? "hold"
            if appSettings.latencyDiagnostics {
                activeCaptureSummary = SessionDiagnosticsCorrelator.summarize(
                    gestureID: notifyGestureID,
                    gestureEvents: gestureTraceEvents,
                    diagnostics: diagnostics,
                    outcome: "interrupted",
                    fallbackErrorDomain: failure.errorDomain,
                    fallbackErrorCode: failure.errorCode
                )
                recordCaptureOnlyLatency(
                    trigger: triggerMode,
                    gestureID: notifyGestureID,
                    diagnostics: diagnostics,
                    outcome: "interrupted",
                    errorDomain: failure.errorDomain,
                    errorCode: failure.errorCode
                )
            }
            stopCaptureWatchdog()
            liveTranscription?.cancel()
            liveTranscription = nil
            bridge?.cancelWorker()
            bridge?.setSpeechHelperIdlePaused(false)
            isCaptureStarting = false
            isCaptureRecovering = false
            audioLevel = 0
            indicatorSampler.reset()
            lastFailureSuggestsBuiltInMic = failure.suggestBuiltInMic
            interruptedPartialSamples = partialSamples
            activeSession?.stage = .error
            activeSession?.errorMessage = failure.message
            refreshIndicatorVisibility()
        case .failed(let failure, let notifyGestureID, let diagnostics):
            if let notifyGestureID {
                _ = hotkey.notifyCaptureFailed(gestureId: notifyGestureID, atMs: DictationClock.nowMs())
            }
            let triggerMode = activeSession?.triggerMode ?? "hold"
            recordCaptureOnlyLatency(
                trigger: triggerMode,
                gestureID: notifyGestureID,
                diagnostics: diagnostics,
                outcome: "failed",
                errorDomain: failure.errorDomain,
                errorCode: failure.errorCode
            )
            activeCaptureSummary = nil
            stopCaptureWatchdog()
            liveTranscription?.cancel()
            liveTranscription = nil
            bridge?.cancelWorker()
            bridge?.setSpeechHelperIdlePaused(false)
            isCaptureStarting = false
            isCaptureRecovering = false
            audioLevel = 0
            indicatorSampler.reset()
            handleZeroFrameFailure(
                message: failure.message.isEmpty ? "Microphone didn’t start" : failure.message,
                suggestBuiltInMic: failure.suggestBuiltInMic
            )
        case .cancelled(_, let diagnostics):
            let triggerMode = activeSession?.triggerMode ?? "hold"
            recordCaptureOnlyLatency(
                trigger: triggerMode,
                gestureID: diagnostics.gestureID.flatMap(UInt64.init),
                diagnostics: diagnostics,
                outcome: "cancelled"
            )
            activeCaptureSummary = nil
            stopCaptureWatchdog()
            liveTranscription?.cancel()
            liveTranscription = nil
            bridge?.cancelWorker()
            bridge?.setSpeechHelperIdlePaused(false)
            isCaptureStarting = false
            isCaptureRecovering = false
            audioLevel = 0
            indicatorSampler.reset()
            if !restoreSetAsideDraft() {
                activeSession?.stage = .cancelled
                activeSession?.errorMessage = nil
            }
            refreshIndicatorVisibility()
        }
    }

    private func handleEscape() {
        // Shortcut-owned captures are cancelled exclusively via `onGestureTransition(.cancelCapture,
        // reason: .escape)` to prevent duplicate cancellation.
        guard CaptureSessionGate.shouldCancelOnEscape(
            activeStage: activeSession?.stage,
            activeTriggerMode: activeSession?.triggerMode,
            activeGestureID: sessionGate.activeGestureID,
            recorderRecording: recorder.isRecording(),
            pipelineBusy: isPipelineBusy
        ) else { return }
        cancelActiveDictation(silent: true)
    }

    // MARK: - Recording presentation, watchdog and history persistence

    func refreshIndicatorVisibility() {
        let activeCapture = activeSession?.stage == .recording && sessionGate.activeRecorderSessionID != nil
        let visible = activeCapture && !sessionGate.isClickStarted
        if indicatorVisible != visible {
            indicatorVisible = visible
            onOverlayChanged?(visible)
        }
        if lastReportedRecording != activeCapture {
            if !activeCapture {
                sessionCueGate.cancel()
                recordingCue.stop()
            }
            lastReportedRecording = activeCapture
            onRecordingChanged?(activeCapture)
        }
        if activeCapture {
            if captureWatchdogTimer == nil {
                startCaptureWatchdog()
            }
        } else {
            stopCaptureWatchdog()
        }
    }

    func indicatorSample(at time: TimeInterval) -> IndicatorSample {
        indicatorSampler.animationSample(at: time)
    }

    private func startCaptureWatchdog() {
        guard captureWatchdogTimer == nil else { return }
        let timer = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.checkCaptureHealth()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        captureWatchdogTimer = timer
    }

    private func stopCaptureWatchdog() {
        captureWatchdogTimer?.invalidate()
        captureWatchdogTimer = nil
    }

    private func checkCaptureHealth() {
        let snap = recorder.sessionSnapshot()
        guard activeSession?.stage == .recording,
              let activeID = sessionGate.activeRecorderSessionID,
              snap.sessionID == activeID,
              snap.phase.isActive else {
            stopCaptureWatchdog()
            return
        }
        // `AudioCaptureSessionController` owns the authoritative 5s startup/recovery deadlines
        // even when `lifecycleQueue` is blocked; keep the UI watchdog aligned with its snapshot.
        let now = ProcessInfo.processInfo.systemUptime
        if snap.hasReceivedBuffer, now - snap.lastBufferTime > snap.recommendedWatchdogTimeout {
            guard let outcome = recorder.stopSession(reason: .cancelled, waitForTeardown: false) else {
                // Terminal event is already queued on MainActor; keep gate intact so it lands.
                return
            }
            if let gid = sessionGate.activeGestureID {
                _ = hotkey.notifyCaptureFailed(gestureId: gid, atMs: DictationClock.nowMs())
            }
            stopCaptureWatchdog()
            liveTranscription?.cancel()
            liveTranscription = nil
            sessionGate.clear(recorderSessionID: activeID)
            sessionCueGate.cancel(sessionID: activeID)
            isCaptureStarting = false
            isCaptureRecovering = false
            audioLevel = 0
            indicatorSampler.reset()
            switch outcome {
            case .finished(let result) where result.hasUsableAudio:
                interruptedPartialSamples = result.samples
            case .interrupted(_, _, let partialSamples, _):
                interruptedPartialSamples = partialSamples
            default:
                break
            }
            activeSession?.stage = .error
            activeSession?.errorMessage = "Microphone stopped delivering audio."
            refreshIndicatorVisibility()
        }
    }

    /// Does not need `sessionId` to be the current session: a quick second dictation must not lose
    /// the entry of the first one. Cancelled and typed sessions are never stored.
    private func recordHistoryOnce(sessionId: String, triggerMode: String, text: String, appName: String?) {
        guard appSettings.saveHistory, triggerMode != "typed", lastCancelledSessionId != sessionId else { return }
        guard recordedHistorySessionId != sessionId else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let bridge else { return }
        // Capture the whole-history epoch synchronously in call order (atomic, no file I/O),
        // then perform the blocking append/snapshot off the paste path. Clear/disable bumps
        // the epoch under the FFI lock, so this queued append can never resurrect deleted data.
        guard let epoch = try? bridge.historyEpoch() else { return }
        if currentSessionId == sessionId { recordedHistorySessionId = sessionId }
        Task.detached { [weak self] in
            _ = try? bridge.appendHistory(text: trimmed, appName: appName, epoch: epoch)
            let state = try? bridge.historyState()
            await MainActor.run { [weak self] in
                guard let self, self.appSettings.saveHistory, let state else { return }
                self.applyHistoryState(state)
            }
        }
    }

    func runTypedPreview() {
        guard !isInstallRestartInterlockedNow, let bridge else { return }
        guard !recorder.isRecording(), !isPipelineBusy else {
            showToast("Finish your dictation first", detail: "A typed test would replace it.", tone: .warn)
            return
        }
        let input = typedInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else {
            showToast("Enter a sample sentence first", tone: .info)
            return
        }
        do {
            let resolved = try bridge.resolvePreferences(appId: nil)
            let plan = typedPreviewPlan(for: resolved)
            let result = try bridge.render(
                text: input,
                preferences: plan.preferences,
                task: plan.task
            )
            let id = UUID().uuidString
            currentSessionId = id
            recordedHistorySessionId = nil
            capturedTarget = nil
            setAsideDraft = nil
            _ = hotkey.resetGesture(atMs: DictationClock.nowMs())
            sessionGate.clear()
            sessionCueGate.cancel()
            isCaptureStarting = false
            isCaptureRecovering = false
            activeSession = ActiveSession(
                id: id,
                stage: .review,
                triggerMode: "typed",
                sourceAppId: nil,
                sourceAppName: "Typed test",
                preferences: plan.preferences,
                rawTranscript: input,
                detectedLanguage: result.detectedLanguage,
                elapsedMs: nil,
                renderResult: result,
                rewriteReview: nil,
                acceptedHunkIds: [],
                rewriteRunning: false,
                rewriteError: nil,
                receipt: nil,
                errorMessage: nil,
                task: plan.task
            )
            selectDestination(.review)
            refreshIndicatorVisibility()
        } catch {
            showToast("Render failed", detail: error.localizedDescription, tone: .error)
        }
    }

    func reRenderSessionScripts(hi: ScriptPreference, kn: ScriptPreference) {
        guard let bridge, var session = activeSession else { return }
        do {
            session.preferences.hiScript = hi
            session.preferences.knScript = kn
            let task = session.task ?? speechTask(for: session.preferences)
            let result = try bridge.render(
                text: session.rawTranscript,
                hiScript: hi,
                knScript: kn,
                detectedLanguage: session.detectedLanguage,
                modelId: session.modelId,
                preferences: session.preferences,
                task: task,
                speech: session.triggerMode != "typed"
            )
            let aboutDictation = session.renderResult?.warnings.filter { dictationWarningCodes.contains($0.code) } ?? []
            session.renderResult = result
            session.renderResult?.warnings.insert(contentsOf: aboutDictation, at: 0)
            if session.finishIfOnlyHesitations() {
                activeSession = session
                refreshIndicatorVisibility()
                return
            }
            session.rewriteReview = nil
            session.rewriteRunning = false
            session.acceptedHunkIds = []
            activeSession = session
        } catch {
            showToast("Could not re-render", detail: error.localizedDescription, tone: .error)
        }
    }

    /// Translate a Review draft with the local translation model.
    func translateDraft(_ text: String, source: SpokenLanguage, target: SpokenLanguage) async throws -> String {
        guard let bridge else { throw HewnBridgeError(message: "The local runtime is not available.") }
        return try await Task.detached { try bridge.translateText(text, source: source, target: target) }.value
    }

    func cancelDraftTranslation() {
        bridge?.cancelWorker()
    }

    func requestRewriteForSession() {
        guard let session = activeSession,
              let rendered = session.renderResult?.renderedText,
              !rendered.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        Task.detached { [weak self] in
            await self?.runRewrite(sessionId: session.id, renderedText: rendered, prefs: session.preferences)
        }
    }

    private func runRewrite(sessionId: String, renderedText: String, prefs: ResolvedPreferences) async {
        guard let bridge, currentSessionId == sessionId,
              activeSession?.renderResult?.renderedText == renderedText else { return }
        activeSession?.rewriteRunning = true
        activeSession?.rewriteError = nil
        do {
            let review = try bridge.rewriteText(renderedText: renderedText, preferences: prefs)
            await MainActor.run {
                guard self.currentSessionId == sessionId,
                      self.activeSession?.renderResult?.renderedText == renderedText else { return }
                self.activeSession?.rewriteReview = review
                self.activeSession?.acceptedHunkIds = Set(review.hunks.map(\.id))
                self.activeSession?.rewriteRunning = false
            }
        } catch {
            await MainActor.run {
                guard self.currentSessionId == sessionId,
                      self.activeSession?.renderResult?.renderedText == renderedText else { return }
                self.activeSession?.rewriteRunning = false
                self.activeSession?.rewriteError = error.localizedDescription
            }
        }
    }

    func assembledSessionText(useRewrite: Bool) -> String {
        guard let session = activeSession else { return "" }
        let rendered = session.renderResult?.renderedText ?? session.rawTranscript
        if useRewrite, let review = session.rewriteReview, let bridge {
            if let assembled = try? bridge.assembleRewrite(review: review, acceptedHunkIds: Array(session.acceptedHunkIds)) {
                return assembled
            }
            return review.rewriteText
        }
        return rendered
    }

    /// Review may deliver or copy only while its session is still the reviewed one. A live recording
    /// or running pipeline owns the session instead, and ending it here would leave the mic on.
    func canCommitReview(_ text: String) -> Bool {
        guard !isInstallRestartInterlockedNow else { return false }
        return reviewCommitAllowed(
            text: text,
            stage: activeSession?.stage,
            recorderRecording: recorder.isRecording(),
            pipelineBusy: isPipelineBusy
        )
    }

    func commitReviewText(_ text: String) {
        guard let bridge, let sessionId = activeSession?.id, canCommitReview(text) else { return }
        let target = capturedTarget
        let clipboardPolicy = clipboardPolicy
        let triggerMode = activeSession?.triggerMode ?? "typed"
        let sourceAppName = activeSession?.sourceAppName
        activeSession?.stage = .inserting
        Task { [weak self] in
            // Review made Afterquill frontmost. Return to the app the user dictated into so direct
            // insertion or paste can verify the original target.
            await TextInserter.reactivate(target)
            guard let self, self.currentSessionId == sessionId,
                  self.activeSession?.stage == .inserting else { return }
            let cancelled = self.beginDelivery()
            let secureInputActive = TextInserter.isSecureInputActive()
            let receipt = await Task.detached {
                let result = TextInserter.deliverDetailed(
                    text: text,
                    target: target,
                    bridge: bridge,
                    allowAutoPaste: true,
                    clipboardPolicy: clipboardPolicy,
                    secureInputActive: secureInputActive,
                    isCancelled: { cancelled.withLock { $0 } }
                )
                return DeliveryReceipt(from: result)
            }.value
            if receipt.insertionSucceeded || receipt.outcome == .copied || receipt.outcome == .unconfirmed {
                self.recordHistoryOnce(
                    sessionId: sessionId, triggerMode: triggerMode, text: text, appName: sourceAppName
                )
            }
            TextInserter.wakeAccessibilityTreeIfNeeded(for: target)
            guard self.currentSessionId == sessionId,
                  self.activeSession?.stage == .inserting else { return }
            self.finishReviewCommit(receipt, text: text)
        }
    }

    private func offerPrompt(_ receipt: DeliveryReceipt, text: String, target: CapturedTarget?) {
        guard PromptOfferPolicy.shouldOffer(
            receipt: receipt,
            text: text,
            targetIsSecure: target?.isSecure ?? false,
            targetIsSelfApp: target?.isSelfApp ?? false,
            promptEnabledStoredValue: UserDefaults.standard.object(forKey: PromptButtonPreference.enabledKey)
        ), let target else { return }
        promptPanel.offer(target: target, pasted: text)
    }

    private func finishReviewCommit(_ receipt: DeliveryReceipt, text: String) {
        offerPrompt(receipt, text: text, target: capturedTarget)
        activeSession?.finalText = text
        activeSession?.receipt = receipt
        activeSession?.stage = (receipt.outcome == .manualOnly && !receipt.insertionSucceeded) ? .error : .ready
        let tone: ToastMessage.Tone
        if receipt.insertionSucceeded && (receipt.clipboardWriteFailed || receipt.clipboardPreservedExternalCopy) {
            tone = .warn
        } else if receipt.insertionSucceeded {
            tone = .ok
        } else if receipt.outcome == .unconfirmed && !receipt.pasteWasSent {
            tone = .warn
        } else {
            tone = .info
        }
        showToast(receipt.headline, detail: receipt.detail, tone: tone)
    }

    /// Explicit Copy in Review also counts as once-only approval for the completed dictation.
    func copyReviewText(_ text: String) {
        guard canCommitReview(text) else { return }
        activeSession?.finalText = text
        let (ok, _) = TextInserter.copyTextOnce(text)
        if ok {
            if let session = activeSession {
                recordHistoryOnce(
                    sessionId: session.id, triggerMode: session.triggerMode, text: text, appName: session.sourceAppName
                )
            }
            showToast("Copied to clipboard", detail: "Press ⌘V to paste.", tone: .ok)
        } else {
            showToast("Clipboard write failed", tone: .error)
        }
    }

    func copyTextExplicit(_ text: String) {
        let (ok, _) = TextInserter.copyTextOnce(text)
        if ok {
            showToast("Copied to clipboard", detail: "Press ⌘V to paste.", tone: .ok)
        } else {
            showToast("Clipboard write failed", tone: .error)
        }
    }

    // MARK: - Toast

    func showToast(_ headline: String, detail: String? = nil, tone: ToastMessage.Tone = .info) {
        toastTask?.cancel()
        toast = ToastMessage(headline: headline, detail: detail, tone: tone)
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: [headline, detail].compactMap { $0 }.joined(separator: ". "),
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_600_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.toast = nil
            }
        }
    }
}
