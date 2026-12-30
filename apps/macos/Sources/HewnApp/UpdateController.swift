import AppKit
import Combine
import Foundation
import AfterquillUpdaterSupport

/// Owns update metadata scheduling, manual fallback, and the Sparkle install lifecycle.
/// All UI state changes happen on the main actor; networking is limited to static release
/// metadata and Sparkle's verified update flow.
@MainActor
final class UpdateController: NSObject, ObservableObject, HewnSparkleBridgeDelegate {
    private enum MetadataFetchResult {
        case success(UpdateCheckOutcome)
        case failure(UpdateFailure)
    }

    private enum ErrorOperation {
        case check
        case update
    }

    private struct PendingUpdate {
        let attemptID: UInt64
        let update: AvailableUpdate
        let feedURL: URL
        let enclosureURL: URL

        var identity: InstallAttemptIdentity {
            InstallAttemptIdentity(
                attemptID: attemptID,
                version: update.version,
                tag: update.tag,
                enclosureURL: enclosureURL
            )
        }
    }

    let configuration: UpdateConfiguration
    private let endpoints: UpdateEndpoints
    private let service: UpdateMetadataService
    private let defaults: UserDefaults
    private let isAppBusy: @MainActor () -> Bool
    private let engageInstallInterlock: @MainActor () -> Bool
    private let releaseInstallInterlock: @MainActor () -> Void
    private let clock: () -> TimeInterval

    @Published private(set) var phase: UpdatePhase = .idle
    @Published private(set) var availableUpdate: AvailableUpdate?
    @Published private(set) var progress: UpdateProgressState?
    @Published private(set) var errorMessage: String?
    @Published private(set) var deferredInstallWaitingForIdle = false
    @Published private(set) var waitingForSparkleAvailability = false
    @Published var isPopoverPresented = false

    private var started = false
    private var isAwake = true
    private var scheduler = BackgroundUpdateScheduler()
    private var fallbackState = GitHubFallbackState()
    private var timer: Timer?
    private var deferredInstallTimer: Timer?
    private var metadataTask: Task<Void, Never>?
    private var pendingManualCheck = false
    private var errorOperation: ErrorOperation?
    private var downloadReceivedBytes: UInt64 = 0
    private var downloadExpectedBytes: UInt64?

    private var sparkleBridge: HewnSparkleBridge?
    @Published private var sparkleStartupFailed = false
    private var pendingApprovedUpdate: PendingUpdate?
    private var nextInstallAttemptID: UInt64 = 0
    private var sparkleBusyRetries = 0
    private var autoRestartAfterPrepare = false
    private var installInterlocked = false
    private var installApproved = false
    private var postponedRelaunch = false
    private var terminationPending = false
    private var terminationReplyScheduled = false
    private var terminationWatchdog: DispatchWorkItem?

    private var notificationObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []

    var currentVersion: String {
        configuration.currentVersion.fullVersion
    }

    var isUpdaterAvailable: Bool {
        configuration.isSparkleConfigured && !sparkleStartupFailed
    }

    var isDeferredInstallActive: Bool {
        deferredInstallWaitingForIdle
    }

    var willAutoRestartWhenReady: Bool {
        autoRestartAfterPrepare
    }

    var showsUpdateAndRestartAffordance: Bool {
        UpdateActionPolicy.showsUpdateAndRestartAffordance(
            phase: phase,
            update: availableUpdate,
            updaterAvailable: isUpdaterAvailable
        )
    }

    func primaryAvailableAction(for update: AvailableUpdate) -> UpdateAvailableAction {
        UpdateActionPolicy.primaryAction(for: update, updaterAvailable: isUpdaterAvailable)
    }

    private var backgroundChecksEnabled: Bool {
        UpdatePreferences.isBackgroundEnabled(in: defaults)
    }

    private var isUpdateInstallInProgress: Bool {
        switch phase {
        case .downloading, .extracting, .readyToRestart, .installing:
            return true
        case .idle, .checking, .upToDate, .available, .error:
            return false
        }
    }

    init(
        configuration: UpdateConfiguration? = nil,
        defaults: UserDefaults = .standard,
        isAppBusy: @escaping @MainActor () -> Bool = { false },
        engageInstallInterlock: @escaping @MainActor () -> Bool = { true },
        releaseInstallInterlock: @escaping @MainActor () -> Void = {},
        clock: @escaping () -> TimeInterval = { Date().timeIntervalSince1970 }
    ) {
        let info = Bundle.main.infoDictionary ?? [:]
        let packaged = PackagedVersion.resolve(infoDictionary: info)
        let resolved = configuration ?? UpdateConfiguration(
            endpoints: .standard,
            currentVersion: packaged,
            sparklePublicKey: info["SUPublicEDKey"] as? String
        )
        self.configuration = resolved
        self.endpoints = resolved.endpoints
        self.defaults = defaults
        self.isAppBusy = isAppBusy
        self.engageInstallInterlock = engageInstallInterlock
        self.releaseInstallInterlock = releaseInstallInterlock
        self.clock = clock
        self.service = UpdateMetadataService(
            endpoints: resolved.endpoints,
            currentVersion: resolved.currentVersion.fullVersion
        )
    }

    // MARK: - Lifecycle

    func start() {
        guard !started else { return }
        started = true

        if configuration.isSparkleConfigured {
            _ = setupSparkleIfNeeded()
        }
        observeEnvironment()

        // Metadata checks run in-app independently of Sparkle availability.
        guard backgroundChecksEnabled else {
            scheduleNextTimer()
            return
        }
        attemptBackgroundCheck(trigger: .launch)
    }

    func stop() {
        guard started else { return }
        started = false
        timer?.invalidate()
        timer = nil
        cancelDeferredInstall()
        terminationWatchdog?.cancel()
        terminationWatchdog = nil
        metadataTask?.cancel()
        metadataTask = nil
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()
        for observer in notificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        notificationObservers.removeAll()
    }

    private func observeEnvironment() {
        workspaceObservers.append(
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleWake()
                }
            }
        )
        workspaceObservers.append(
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.willSleepNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleSleep()
                }
            }
        )
        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: UpdatePreferences.preferenceChangedNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.backgroundPreferenceChanged()
                }
            }
        )
    }

    private func handleSleep() {
        isAwake = false
        timer?.invalidate()
        timer = nil
    }

    private func handleWake() {
        isAwake = true
        guard started, backgroundChecksEnabled else { return }
        guard !isAppBusy(), !isUpdateInstallInProgress else {
            scheduleNextTimer()
            return
        }
        let now = clock()
        if scheduler.beginCheck(
            trigger: .wake,
            now: now,
            backgroundEnabled: true,
            isAwake: isAwake
        ) {
            runMetadataCheck(manual: false, startedAt: now)
        } else {
            scheduleNextTimer()
        }
    }

    private func backgroundPreferenceChanged() {
        guard started else { return }
        if backgroundChecksEnabled {
            guard !scheduler.isInFlight else { return }
            attemptBackgroundCheck(trigger: .launch)
        } else {
            timer?.invalidate()
            timer = nil
            if phase == .checking(manual: false) {
                phase = .idle
            }
        }
    }

    // MARK: - Sparkle setup

    @discardableResult
    private func setupSparkleIfNeeded() -> Bool {
        if sparkleBridge != nil { return true }
        guard configuration.isSparkleConfigured, !sparkleStartupFailed else { return false }
        let bundle = Bundle.main
        let bridge = HewnSparkleBridge(
            hostBundle: bundle,
            applicationBundle: bundle,
            delegate: self
        )
        guard bridge.startUpdating() else {
            sparkleStartupFailed = true
            sparkleBridge = nil
            return false
        }
        sparkleBridge = bridge
        return true
    }

    // MARK: - Presentation and user actions

    func presentation(safe: Bool) -> UpdatePresentation {
        UpdatePresentation.make(
            phase: phase,
            update: availableUpdate,
            currentVersion: currentVersion,
            progress: progress,
            safe: safe,
            configured: isUpdaterAvailable,
            deferred: deferredInstallWaitingForIdle
        )
    }

    func handleIconClick() {
        switch phase {
        case .idle, .upToDate:
            if isPopoverPresented {
                isPopoverPresented = false
                if phase == .upToDate { phase = .idle }
                return
            }
            triggerManualCheck()
        case .checking(let manual):
            if manual {
                isPopoverPresented.toggle()
            } else {
                triggerManualCheck()
            }
        case .available, .downloading, .extracting, .readyToRestart, .installing, .error:
            isPopoverPresented.toggle()
        }
    }

    func popoverDidDismiss() {
        if phase == .upToDate {
            phase = .idle
        }
    }

    func later() {
        isPopoverPresented = false
        if phase == .upToDate {
            phase = .idle
        }
    }

    func triggerManualCheck() {
        if scheduler.isInFlight {
            pendingManualCheck = true
            errorMessage = nil
            phase = .checking(manual: true)
            isPopoverPresented = true
            return
        }
        let now = clock()
        guard scheduler.beginCheck(
            trigger: .manual,
            now: now,
            backgroundEnabled: backgroundChecksEnabled,
            isAwake: isAwake
        ) else {
            return
        }
        errorMessage = nil
        errorOperation = nil
        progress = nil
        phase = .checking(manual: true)
        isPopoverPresented = true
        runMetadataCheck(manual: true, startedAt: now)
    }

    func triggerUpdateAndRestartAffordance() {
        switch phase {
        case .available:
            beginUpdateAndRestart()
        case .readyToRestart:
            restartToUpdate()
        default:
            isPopoverPresented = true
        }
    }

    func beginUpdateAndRestart() {
        guard phase == .available, let update = availableUpdate else {
            isPopoverPresented = true
            return
        }
        guard update.canInstallWithSparkle(updaterAvailable: isUpdaterAvailable),
              let feedURL = update.appcastFeedURL,
              let enclosureURL = update.enclosureURL else {
            isPopoverPresented = true
            return
        }
        if deferredInstallWaitingForIdle {
            isPopoverPresented = true
            return
        }
        autoRestartAfterPrepare = true
        errorMessage = nil
        errorOperation = nil
        if isAppBusy() {
            waitingForSparkleAvailability = false
            sparkleBusyRetries = 0
            deferredInstallWaitingForIdle = true
            isPopoverPresented = true
            scheduleDeferredInstallCheck()
            return
        }
        startSparkleInstall(update: update, feedURL: feedURL, enclosureURL: enclosureURL)
    }

    private func startSparkleInstall(
        update: AvailableUpdate,
        feedURL: URL,
        enclosureURL: URL
    ) {
        guard !isUpdateInstallInProgress, pendingApprovedUpdate == nil else {
            isPopoverPresented = true
            return
        }
        guard let bridge = sparkleBridge ?? (setupSparkleIfNeeded() ? sparkleBridge : nil) else {
            cancelDeferredInstall()
            isPopoverPresented = true
            return
        }
        switch UpdateSparkleStartPolicy.decision(
            canCheckForUpdates: bridge.canCheckForUpdates,
            isUpdateSessionActive: isUpdateInstallInProgress || pendingApprovedUpdate != nil,
            busyRetries: sparkleBusyRetries
        ) {
        case .startNow:
            break
        case .retryLater:
            sparkleBusyRetries += 1
            waitingForSparkleAvailability = true
            deferredInstallWaitingForIdle = true
            isPopoverPresented = true
            scheduleDeferredInstallCheck()
            return
        case .failBusy:
            cancelDeferredInstall()
            errorMessage = "The updater is still busy with a previous attempt. Try again in a moment or download the DMG manually."
            errorOperation = .update
            phase = .error
            isPopoverPresented = true
            return
        }

        let previousPhase = phase
        let previousFeedURLString = bridge.feedURLString
        nextInstallAttemptID &+= 1
        let attempt = PendingUpdate(
            attemptID: nextInstallAttemptID,
            update: update,
            feedURL: feedURL,
            enclosureURL: enclosureURL
        )
        bridge.feedURLString = feedURL.absoluteString
        pendingApprovedUpdate = attempt
        phase = .downloading
        guard bridge.checkForUpdates() else {
            bridge.feedURLString = previousFeedURLString
            pendingApprovedUpdate = nil
            phase = previousPhase
            switch UpdateSparkleStartPolicy.decision(
                canCheckForUpdates: false,
                isUpdateSessionActive: false,
                busyRetries: sparkleBusyRetries
            ) {
            case .retryLater:
                sparkleBusyRetries += 1
                waitingForSparkleAvailability = true
                deferredInstallWaitingForIdle = true
                isPopoverPresented = true
                scheduleDeferredInstallCheck()
            case .failBusy, .startNow:
                cancelDeferredInstall()
                errorMessage = "The updater is still busy with a previous attempt. Try again in a moment or download the DMG manually."
                errorOperation = .update
                phase = .error
                isPopoverPresented = true
            }
            return
        }

        deferredInstallTimer?.invalidate()
        deferredInstallTimer = nil
        deferredInstallWaitingForIdle = false
        waitingForSparkleAvailability = false
        sparkleBusyRetries = 0
        errorMessage = nil
        errorOperation = nil
        progress = nil
        downloadReceivedBytes = 0
        downloadExpectedBytes = nil
        isPopoverPresented = true
    }

    func cancelDeferredInstall() {
        deferredInstallTimer?.invalidate()
        deferredInstallTimer = nil
        deferredInstallWaitingForIdle = false
        waitingForSparkleAvailability = false
        sparkleBusyRetries = 0
        autoRestartAfterPrepare = false
    }

    private func scheduleDeferredInstallCheck() {
        deferredInstallTimer?.invalidate()
        deferredInstallTimer = nil
        guard started, deferredInstallWaitingForIdle, !terminationPending else { return }
        let next = Timer(timeInterval: 1.0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.attemptDeferredInstallIfIdle()
            }
        }
        RunLoop.main.add(next, forMode: .common)
        deferredInstallTimer = next
    }

    private func attemptDeferredInstallIfIdle() {
        deferredInstallTimer = nil
        guard started else {
            cancelDeferredInstall()
            return
        }
        guard deferredInstallWaitingForIdle, !terminationPending else {
            return
        }
        guard UpdateOneClickPolicy.shouldResumeDeferred(
            deferredWaitingForIdle: deferredInstallWaitingForIdle,
            terminationPending: terminationPending,
            isSafeToRestart: !isAppBusy()
        ) else {
            // Do not burn Sparkle-busy retries while waiting for active app work to finish.
            waitingForSparkleAvailability = false
            scheduleDeferredInstallCheck()
            return
        }
        if phase == .readyToRestart, let pending = pendingApprovedUpdate {
            attemptApprovedRestartIfIdle(
                expectedIdentity: pending.identity,
                requireAutoRestartIntent: true
            )
            return
        }
        if phase == .available,
           let update = availableUpdate,
           update.canInstallWithSparkle(updaterAvailable: isUpdaterAvailable),
           let feedURL = update.appcastFeedURL,
           let enclosureURL = update.enclosureURL {
            startSparkleInstall(update: update, feedURL: feedURL, enclosureURL: enclosureURL)
            return
        }
        cancelDeferredInstall()
    }

    func cancelDownload() {
        guard phase == .downloading else { return }
        cancelDeferredInstall()
        pendingApprovedUpdate = nil
        progress = nil
        downloadReceivedBytes = 0
        downloadExpectedBytes = nil
        phase = availableUpdate == nil ? .idle : .available
        sparkleBridge?.cancelActiveCheck()
        sparkleBridge?.cancelDownload()
    }

    func restartToUpdate() {
        guard phase == .readyToRestart,
              let pending = pendingApprovedUpdate,
              sparkleBridge != nil else {
            isPopoverPresented = true
            return
        }
        autoRestartAfterPrepare = true
        if isAppBusy() {
            waitingForSparkleAvailability = false
            deferredInstallWaitingForIdle = true
            isPopoverPresented = true
            scheduleDeferredInstallCheck()
            return
        }
        attemptApprovedRestartIfIdle(
            expectedIdentity: pending.identity,
            requireAutoRestartIntent: true
        )
    }

    private func attemptApprovedRestartIfIdle(
        expectedIdentity: InstallAttemptIdentity,
        requireAutoRestartIntent: Bool
    ) {
        guard started,
              !terminationPending,
              phase == .readyToRestart,
              let pending = pendingApprovedUpdate,
              let bridge = sparkleBridge else {
            return
        }
        if requireAutoRestartIntent && !autoRestartAfterPrepare {
            return
        }
        guard expectedIdentity == pending.identity else {
            return
        }
        guard !isAppBusy() else {
            waitingForSparkleAvailability = false
            deferredInstallWaitingForIdle = true
            scheduleDeferredInstallCheck()
            return
        }
        guard UpdateOneClickPolicy.shouldExecuteAutoRestart(
            expected: expectedIdentity,
            current: pending.identity,
            autoRestartRequested: requireAutoRestartIntent ? autoRestartAfterPrepare : true,
            terminationPending: terminationPending,
            isSafeToRestart: true
        ) else {
            return
        }
        if !installInterlocked {
            guard engageInstallInterlock() else {
                waitingForSparkleAvailability = false
                deferredInstallWaitingForIdle = true
                scheduleDeferredInstallCheck()
                return
            }
            installInterlocked = true
        }
        deferredInstallTimer?.invalidate()
        deferredInstallTimer = nil
        deferredInstallWaitingForIdle = false
        waitingForSparkleAvailability = false
        sparkleBusyRetries = 0
        errorMessage = nil
        errorOperation = nil
        phase = .installing
        installApproved = true
        if postponedRelaunch {
            postponedRelaunch = false
            bridge.resumePostponedRelaunch()
        } else {
            bridge.confirmReadyInstall()
        }
    }

    func cancelStagedUpdate() {
        guard phase == .readyToRestart else { return }
        cancelDeferredInstall()
        sparkleBridge?.skipReadyInstall()
        postponedRelaunch = false
        releaseInstallInterlockIfNeeded()
        pendingApprovedUpdate = nil
        progress = nil
        phase = availableUpdate == nil ? .idle : .available
    }

    private func releaseInstallInterlockIfNeeded() {
        installApproved = false
        guard installInterlocked else { return }
        installInterlocked = false
        releaseInstallInterlock()
    }

    /// Called from `applicationShouldTerminate`. Sparkle's prepared installer can otherwise
    /// finish on app exit, so cancel any staged update that the user did not choose to restart.
    func prepareForTermination() -> NSApplication.TerminateReply {
        cancelDeferredInstall()
        switch phase {
        case .readyToRestart:
            if postponedRelaunch {
                // Sparkle has a staged installer waiting for the postponed handler;
                // terminating now could let it install on quit without a fresh Restart.
                return .terminateCancel
            }
            terminationPending = true
            sparkleBridge?.skipReadyInstall()
            scheduleDelayedTerminationReply(after: 0.5)
            return .terminateLater
        case .downloading, .extracting:
            terminationPending = true
            if phase == .downloading {
                sparkleBridge?.cancelActiveCheck()
                sparkleBridge?.cancelDownload()
            }
            scheduleTerminationWatchdog()
            return .terminateLater
        case .installing:
            // Never terminate while active work exists or without the explicit restart
            // interlock, even from a resumed/relaunch path.
            return (installInterlocked && !isAppBusy()) ? .terminateNow : .terminateCancel
        case .idle, .checking, .upToDate, .available, .error:
            return .terminateNow
        }
    }

    private func scheduleDelayedTerminationReply(after delay: TimeInterval) {
        guard !terminationReplyScheduled else { return }
        terminationReplyScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            Task { @MainActor [weak self] in
                self?.finishTerminationReply()
            }
        }
    }

    private func scheduleTerminationWatchdog() {
        terminationWatchdog?.cancel()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.finishTerminationReply()
            }
        }
        terminationWatchdog = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: item)
    }

    private func finishTerminationReply() {
        guard terminationPending || terminationReplyScheduled else { return }
        terminationPending = false
        terminationReplyScheduled = false
        terminationWatchdog?.cancel()
        terminationWatchdog = nil
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    func retry() {
        if phase == .error,
           errorOperation == .update,
           !isUpdateInstallInProgress,
           pendingApprovedUpdate == nil,
           let update = availableUpdate,
           update.canInstallWithSparkle(updaterAvailable: isUpdaterAvailable) {
            errorMessage = nil
            errorOperation = nil
            phase = .available
            beginUpdateAndRestart()
        } else {
            triggerManualCheck()
        }
    }

    func downloadCurrentDMG() {
        guard let update = availableUpdate,
              let dmgURL = update.validatedDMGURL else {
            openCurrentReleasePage()
            return
        }
        if !NSWorkspace.shared.open(dmgURL) {
            openCurrentReleasePage()
        }
    }

    func openOfficialReleasesPage() {
        _ = NSWorkspace.shared.open(endpoints.officialReleasesPageURL)
    }

    func openCurrentReleasePage() {
        if let url = availableUpdate?.releasePageURL,
           TrustedUpdateSource.isTrustedReleasePage(url) {
            _ = NSWorkspace.shared.open(url)
        } else {
            openOfficialReleasesPage()
        }
    }

    // MARK: - Background scheduling

    private func attemptBackgroundCheck(trigger: UpdateCheckTrigger) {
        guard started, backgroundChecksEnabled else {
            scheduleNextTimer()
            return
        }
        if isAppBusy() || isUpdateInstallInProgress {
            scheduleNextTimer()
            return
        }
        let now = clock()
        guard scheduler.beginCheck(
            trigger: trigger,
            now: now,
            backgroundEnabled: backgroundChecksEnabled,
            isAwake: isAwake
        ) else {
            scheduleNextTimer()
            return
        }
        runMetadataCheck(manual: false, startedAt: now)
    }

    private func scheduleNextTimer() {
        timer?.invalidate()
        timer = nil
        guard started, backgroundChecksEnabled, isAwake else { return }
        guard !scheduler.isInFlight else { return }

        let now = clock()
        let busy = isAppBusy() || isUpdateInstallInProgress
        let delay: TimeInterval
        if let due = scheduler.nextDueAt {
            if due <= now + 0.5 {
                delay = busy ? 60 : 0.5
            } else {
                delay = due - now
            }
        } else {
            delay = busy ? 60 : 0.5
        }

        let next = Timer(timeInterval: max(0.5, delay), repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.timerFired()
            }
        }
        RunLoop.main.add(next, forMode: .common)
        timer = next
    }

    private func timerFired() {
        timer = nil
        guard started, backgroundChecksEnabled, isAwake else { return }
        if isAppBusy() || isUpdateInstallInProgress {
            scheduleNextTimer()
            return
        }
        let now = clock()
        if scheduler.beginCheck(
            trigger: .timer,
            now: now,
            backgroundEnabled: true,
            isAwake: isAwake
        ) {
            runMetadataCheck(manual: false, startedAt: now)
        } else {
            scheduleNextTimer()
        }
    }

    private func runMetadataCheck(manual: Bool, startedAt: TimeInterval) {
        metadataTask?.cancel()
        metadataTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.fetchOutcome(manual: manual, now: startedAt)
            self.finishMetadataCheck(manual: manual, result: result)
        }
    }

    private func finishMetadataCheck(manual: Bool, result: MetadataFetchResult) {
        metadataTask = nil
        guard started else { return }
        let treatAsManual = manual || pendingManualCheck
        pendingManualCheck = false
        let now = clock()

        switch result {
        case .success(let outcome):
            scheduler.complete(outcome: .success, now: now)
            guard started, treatAsManual || backgroundChecksEnabled else {
                scheduleNextTimer()
                return
            }
            guard !isUpdateInstallInProgress else {
                scheduleNextTimer()
                return
            }
            switch outcome {
            case .upToDate:
                cancelDeferredInstall()
                availableUpdate = nil
                progress = nil
                errorMessage = nil
                errorOperation = nil
                phase = treatAsManual ? .upToDate : .idle
                if treatAsManual {
                    isPopoverPresented = true
                }
            case .available(let update):
                if deferredInstallWaitingForIdle,
                   (availableUpdate?.version != update.version
                        || !update.canInstallWithSparkle(updaterAvailable: isUpdaterAvailable)) {
                    cancelDeferredInstall()
                }
                availableUpdate = update
                progress = nil
                errorMessage = nil
                errorOperation = nil
                phase = .available
                if treatAsManual {
                    // Never open a browser during a version check; present choices in-place.
                    isPopoverPresented = true
                }
            }
        case .failure(let failure):
            scheduler.complete(
                outcome: .failure(isNetworkError: failure.isNetworkError),
                now: now
            )
            if treatAsManual {
                errorMessage = failure.message
                progress = nil
                errorOperation = .check
                phase = .error
                isPopoverPresented = true
            }
            // Background failures are silent and keep the existing indicator state.
        }
        scheduleNextTimer()
    }

    // MARK: - Metadata fetching

    private func fetchOutcome(manual: Bool, now: TimeInterval) async -> MetadataFetchResult {
        do {
            let release = try await service.fetchWorkerRelease()
            let validated = try UpdateReleaseValidator.validate(release)
            let candidates = appcastCandidates(for: validated, workerAvailable: true)
            let outcome = await evaluate(validated: validated, appcastCandidates: candidates)
            return .success(outcome)
        } catch is CancellationError {
            return .failure(.network)
        } catch let failure as UpdateFailure {
            return await fetchGitHubFallback(manual: manual, now: now, workerFailure: failure)
        } catch {
            return await fetchGitHubFallback(manual: manual, now: now, workerFailure: .network)
        }
    }

    private func fetchGitHubFallback(
        manual: Bool,
        now: TimeInterval,
        workerFailure: UpdateFailure
    ) async -> MetadataFetchResult {
        if fallbackState.shouldAttemptNetwork(now: now, manual: manual) {
            fallbackState.recordAttempt(now: now)
            do {
                let response = try await service.fetchGitHubReleases(
                    conditionalHeaders: fallbackState.conditionalHeaders()
                )
                let responseTime = clock()
                if response.statusCode == 304 {
                    guard fallbackState.hasCache else {
                        fallbackState.recordFailure(now: responseTime)
                        return .failure(.invalidResponse)
                    }
                    fallbackState.applyNotModified(now: responseTime)
                    return await evaluateGitHubReleases(fallbackState.cachedReleases)
                }
                let releases: [GitHubRelease]
                do {
                    releases = try JSONDecoder().decode([GitHubRelease].self, from: response.data)
                } catch {
                    fallbackState.recordFailure(now: responseTime)
                    return .failure(.invalidResponse)
                }
                fallbackState.applySuccess(
                    releases: releases,
                    etag: response.etag,
                    lastModified: response.lastModified,
                    now: responseTime
                )
                return await evaluateGitHubReleases(releases)
            } catch is CancellationError {
                fallbackState.recordFailure(now: clock())
                return .failure(.network)
            } catch let failure as UpdateFailure {
                fallbackState.recordFailure(now: clock())
                return .failure(failure)
            } catch {
                fallbackState.recordFailure(now: clock())
                return .failure(.network)
            }
        }
        if fallbackState.hasCache {
            return await evaluateGitHubReleases(fallbackState.cachedReleases)
        }
        return .failure(workerFailure)
    }

    private func evaluateGitHubReleases(_ releases: [GitHubRelease]) async -> MetadataFetchResult {
        do {
            guard let validated = try UpdateReleaseValidator.latest(in: releases) else {
                return .success(.upToDate)
            }
            let candidates = appcastCandidates(for: validated, workerAvailable: false)
            let outcome = await evaluate(validated: validated, appcastCandidates: candidates)
            return .success(outcome)
        } catch let failure as UpdateFailure {
            return .failure(failure)
        } catch {
            return .failure(.untrustedSource)
        }
    }

    private func appcastCandidates(
        for validated: ValidatedRelease,
        workerAvailable: Bool
    ) -> [URL] {
        guard let assetURL = validated.trustedAssetURL(named: "appcast.xml") else {
            // No signed manifest asset exists for this release (for example, an
            // unsigned/old release or a release built without signing keys).
            return []
        }
        var candidates: [URL] = []
        if workerAvailable {
            candidates.append(endpoints.workerAppcastURL)
        }
        if !candidates.contains(assetURL) {
            candidates.append(assetURL)
        }
        return candidates
    }

    private func isTrustedAppcastURL(_ url: URL, tag: String) -> Bool {
        if url == endpoints.workerAppcastURL { return true }
        return TrustedUpdateSource.isTrustedAssetURL(url, tag: tag, assetName: "appcast.xml")
    }

    private func evaluate(
        validated: ValidatedRelease,
        appcastCandidates: [URL]
    ) async -> UpdateCheckOutcome {
        guard let current = configuration.currentVersion.semanticVersion else {
            return .upToDate
        }
        guard validated.version.compare(current) == .orderedDescending else {
            return .upToDate
        }

        var parsed: AppcastDocument?
        if isUpdaterAvailable {
            for candidate in appcastCandidates where isTrustedAppcastURL(candidate, tag: validated.tag) {
                do {
                    let data: Data
                    if candidate == endpoints.workerAppcastURL {
                        data = try await service.fetchWorkerAppcast()
                    } else {
                        data = try await service.fetchAppcast(url: candidate)
                    }
                    parsed = try AppcastParser.parse(data: data)
                    break
                } catch {
                    continue
                }
            }
        }
        return UpdatePlanner.evaluate(
            release: validated,
            appcast: parsed,
            // Sparkle downloads the feed again when the user chooses Update. Give it the release
            // asset, so that step needs only GitHub, which also hosts the update itself.
            appcastFeedURL: isUpdaterAvailable ? validated.trustedAssetURL(named: "appcast.xml") : nil,
            currentVersion: current,
            currentMacOSVersion: configuration.currentMacOSVersion
        )
    }

    // MARK: - HewnSparkleBridgeDelegate

    func allowedChannels() -> Set<String> {
        ["prerelease", "beta", "alpha", "preview"]
    }

    func feedURLStringForUpdater() -> String? {
        pendingApprovedUpdate?.feedURL.absoluteString
            ?? availableUpdate?.appcastFeedURL?.absoluteString
    }

    func shouldAcceptUpdate(version: String, fileURL: URL?) -> Bool {
        guard let pending = pendingApprovedUpdate, let fileURL else { return false }
        guard let parsedVersion = SemanticVersion(version),
              let expectedVersion = SemanticVersion(pending.update.version),
              parsedVersion.compare(expectedVersion) == .orderedSame else {
            return false
        }
        guard TrustedUpdateSource.isTrustedAssetURL(
            fileURL,
            tag: pending.update.tag,
            assetName: pending.update.assetName
        ) else {
            return false
        }
        return fileURL.absoluteString == pending.enclosureURL.absoluteString
    }

    func didStartUpdateCheck() {
        guard pendingApprovedUpdate != nil else { return }
        phase = .downloading
        progress = UpdateProgressState(kind: .download(received: 0, expected: nil))
    }

    func didFindUpdate(version: String, displayVersion: String?) {
        if terminationPending {
            pendingApprovedUpdate = nil
            sparkleBridge?.dismissFoundUpdate()
            scheduleDelayedTerminationReply(after: 0.2)
            return
        }
        guard let pending = pendingApprovedUpdate else {
            sparkleBridge?.dismissFoundUpdate()
            return
        }
        guard let parsed = SemanticVersion(version),
              let expected = SemanticVersion(pending.update.version),
              parsed.compare(expected) == .orderedSame else {
            pendingApprovedUpdate = nil
            sparkleBridge?.dismissFoundUpdate()
            progress = nil
            errorMessage = "The available update changed. Check for updates again."
            errorOperation = .check
            phase = .error
            isPopoverPresented = true
            return
        }
        guard !isAppBusy() else {
            pendingApprovedUpdate = nil
            progress = nil
            if autoRestartAfterPrepare && !terminationPending {
                deferredInstallWaitingForIdle = true
                phase = availableUpdate == nil ? .idle : .available
                sparkleBridge?.dismissFoundUpdate()
                scheduleDeferredInstallCheck()
            } else {
                phase = availableUpdate == nil ? .idle : .available
                sparkleBridge?.dismissFoundUpdate()
            }
            isPopoverPresented = true
            return
        }
        sparkleBridge?.confirmInstallFoundUpdate()
    }

    func didStartDownload() {
        downloadReceivedBytes = 0
        downloadExpectedBytes = nil
        progress = UpdateProgressState(kind: .download(received: 0, expected: nil))
        phase = .downloading
    }

    func didReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
        downloadExpectedBytes = expectedContentLength > 0 ? expectedContentLength : nil
        progress = UpdateProgressState(
            kind: .download(received: downloadReceivedBytes, expected: downloadExpectedBytes)
        )
    }

    func didReceiveDataOfLength(_ length: UInt64) {
        let (sum, overflow) = downloadReceivedBytes.addingReportingOverflow(length)
        downloadReceivedBytes = overflow ? UInt64.max : sum
        progress = UpdateProgressState(
            kind: .download(received: downloadReceivedBytes, expected: downloadExpectedBytes)
        )
        phase = .downloading
    }

    func didStartExtractingUpdate() {
        progress = UpdateProgressState(kind: .extraction(progress: 0))
        phase = .extracting
    }

    func didReceiveExtractionProgress(_ value: Double) {
        progress = UpdateProgressState(kind: .extraction(progress: min(1, max(0, value))))
        phase = .extracting
    }

    func didFinishPreparingUpdateForRestart() {
        if terminationPending {
            cancelDeferredInstall()
            sparkleBridge?.skipReadyInstall()
            pendingApprovedUpdate = nil
            progress = nil
            phase = availableUpdate == nil ? .idle : .available
            scheduleDelayedTerminationReply(after: 0.35)
            return
        }
        installApproved = false
        postponedRelaunch = false
        progress = nil
        phase = .readyToRestart

        switch UpdateOneClickPolicy.decisionOnPrepared(
            autoRestartRequested: autoRestartAfterPrepare,
            terminationPending: terminationPending,
            isSafeToRestart: !isAppBusy()
        ) {
        case .installNow:
            guard let expectedIdentity = pendingApprovedUpdate?.identity else {
                presentUpdatePopoverIfIdle()
                return
            }
            Task { @MainActor [weak self] in
                self?.attemptApprovedRestartIfIdle(
                    expectedIdentity: expectedIdentity,
                    requireAutoRestartIntent: true
                )
            }
        case .deferUntilIdle:
            waitingForSparkleAvailability = false
            deferredInstallWaitingForIdle = true
            scheduleDeferredInstallCheck()
            presentUpdatePopoverIfIdle()
        case .waitForUserRestart:
            presentUpdatePopoverIfIdle()
        }
    }

    private func presentUpdatePopoverIfIdle() {
        isPopoverPresented = !isAppBusy()
    }

    func shouldPostponeRelaunch() -> Bool {
        !installApproved || !installInterlocked || isAppBusy()
    }

    func didPostponeRelaunch() {
        postponedRelaunch = true
        releaseInstallInterlockIfNeeded()
        progress = nil
        phase = .readyToRestart
        if autoRestartAfterPrepare && !terminationPending {
            deferredInstallWaitingForIdle = true
            scheduleDeferredInstallCheck()
        }
        presentUpdatePopoverIfIdle()
    }

    func shouldRelaunchApplication() -> Bool {
        installApproved && installInterlocked && !isAppBusy()
    }

    func didStartInstalling(applicationTerminated: Bool) {
        progress = nil
        guard installApproved, installInterlocked else {
            // Defensive handling for any resumed/unapproved installation path:
            // never treat it as a user-approved restart.
            installApproved = false
            phase = .readyToRestart
            presentUpdatePopoverIfIdle()
            return
        }
        deferredInstallTimer?.invalidate()
        deferredInstallTimer = nil
        deferredInstallWaitingForIdle = false
        phase = .installing
    }

    func didFinishInstallation(relaunched: Bool) {
        cancelDeferredInstall()
        releaseInstallInterlockIfNeeded()
        postponedRelaunch = false
        pendingApprovedUpdate = nil
        availableUpdate = nil
        progress = nil
        errorMessage = nil
        errorOperation = nil
        phase = .idle
        isPopoverPresented = false
    }

    func didFail(error: Error) {
        let wasUpdate = pendingApprovedUpdate != nil || isUpdateInstallInProgress
        cancelDeferredInstall()
        releaseInstallInterlockIfNeeded()
        postponedRelaunch = false
        pendingApprovedUpdate = nil
        progress = nil
        errorMessage = Self.friendlyUpdateMessage(for: error, wasUpdate: wasUpdate)
        errorOperation = wasUpdate ? .update : .check
        phase = .error
        presentUpdatePopoverIfIdle()
        if terminationPending && !terminationReplyScheduled {
            finishTerminationReply()
        }
    }

    func didNotFindUpdate(error: Error) {
        cancelDeferredInstall()
        releaseInstallInterlockIfNeeded()
        postponedRelaunch = false
        pendingApprovedUpdate = nil
        progress = nil
        errorMessage = "No verified update is available right now. Check again or open GitHub Releases."
        errorOperation = .check
        phase = .error
        presentUpdatePopoverIfIdle()
        if terminationPending && !terminationReplyScheduled {
            finishTerminationReply()
        }
    }

    func didDismissInstallation() {
        releaseInstallInterlockIfNeeded()
        postponedRelaunch = false
        pendingApprovedUpdate = nil
        if phase == .downloading || phase == .extracting || phase == .readyToRestart {
            cancelDeferredInstall()
        }
        if phase == .downloading || phase == .extracting {
            progress = nil
            phase = availableUpdate == nil ? .idle : .available
        } else if case .checking = phase {
            progress = nil
            phase = availableUpdate == nil ? .idle : .available
        }
        if terminationPending {
            scheduleDelayedTerminationReply(after: 0.35)
        }
    }

    private static func friendlyUpdateMessage(for error: Error, wasUpdate: Bool) -> String {
        let text = error.localizedDescription.lowercased()
        if text.contains("signature") || text.contains("signed") || text.contains("validat") || text.contains("verify") || text.contains("tamper") {
            return "The update signature could not be verified, so nothing was installed. Open GitHub Releases to download manually."
        }
        if !wasUpdate {
            return "Could not check for updates. Check your connection and try again."
        }
        if text.contains("network") || text.contains("connect") || text.contains("timed out")
            || text.contains("offline") || text.contains("download") {
            return "The update could not be downloaded safely. Nothing was installed. Check your connection and try again."
        }
        return "Could not install the update. Nothing was installed. Retry or open GitHub Releases to download manually."
    }
}
