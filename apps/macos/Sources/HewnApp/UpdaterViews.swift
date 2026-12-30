import SwiftUI

/// Persistent sidebar footer showing local model readiness alongside the single
/// context-appropriate update control and its anchored popover.
struct UpdateSidebarFooter: View {
    @ObservedObject var updates: UpdateController
    let isAppWorkBusy: Bool
    let modelReady: Bool

    @Environment(\.hewnAccent) private var accent
    @Environment(\.colorScheme) private var colorScheme

    private var accentColor: Color {
        accent.palette(isDark: colorScheme == .dark).primaryFill
    }

    private var showsOneClickAction: Bool {
        updates.showsUpdateAndRestartAffordance
    }

    var body: some View {
        let presentation = updates.presentation(safe: !isAppWorkBusy)
        VStack(alignment: .leading, spacing: 6) {
            if showsOneClickAction {
                Button {
                    updates.triggerUpdateAndRestartAffordance()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.clockwise.circle.fill")
                            .font(.system(size: 12.5, weight: .semibold))
                            .accessibilityHidden(true)
                        Text(updates.isDeferredInstallActive ? "Queued · Restart" : "Update and Restart")
                            .font(.system(size: 11.5, weight: .semibold))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(accentColor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(accentColor.opacity(colorScheme == .dark ? 0.16 : 0.11))
                    )
                }
                .buttonStyle(.plain)
                .help(presentation.tooltip)
                .accessibilityLabel(Text(presentation.accessibilityLabel))
                .accessibilityHint(Text(presentation.tooltip))
            }

            HStack(spacing: 6) {
                Circle()
                    .fill(modelReady ? Color(red: 0.30, green: 0.80, blue: 0.58) : Color(red: 0.94, green: 0.68, blue: 0.24))
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(modelReady ? "Offline ready" : "Model needed")
                    .font(.system(size: 11.5))
                    .quietInk()
                    .lineLimit(1)
                if !showsOneClickAction {
                    UpdateStatusButton(
                        updates: updates,
                        isAppWorkBusy: isAppWorkBusy
                    )
                }
                Spacer(minLength: 0)
            }
        }
        .popover(isPresented: $updates.isPopoverPresented, arrowEdge: .bottom) {
            UpdatePopover(updates: updates, isAppWorkBusy: isAppWorkBusy)
                .frame(width: 340)
        }
        .onChange(of: updates.isPopoverPresented) { presented in
            if !presented {
                updates.popoverDidDismiss()
            }
        }
    }
}

/// Compact inline update status/refresh icon control inside the sidebar footer.
private struct UpdateStatusButton: View {
    @ObservedObject var updates: UpdateController
    let isAppWorkBusy: Bool

    @Environment(\.hewnAccent) private var accent
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.hewnReduceMotion) private var reduceMotion
    @State private var spinning = false

    private var presentation: UpdatePresentation {
        updates.presentation(safe: !isAppWorkBusy)
    }

    private var accentColor: Color {
        accent.palette(isDark: colorScheme == .dark).primaryFill
    }

    var body: some View {
        Button {
            updates.handleIconClick()
        } label: {
            UpdateStatusIcon(
                icon: presentation.icon,
                accentColor: accentColor,
                spinning: spinning && !reduceMotion,
                isDark: colorScheme == .dark
            )
            .frame(width: 18, height: 18)
            .contentShape(Rectangle())
        }
        .buttonStyle(QuillControlStyle())
        .help(presentation.tooltip)
        .accessibilityLabel(Text(presentation.accessibilityLabel))
        .accessibilityValue(Text(presentation.accessibilityValue ?? ""))
        .accessibilityHint(Text(presentation.tooltip))
        .onAppear { syncSpin() }
        .onChange(of: presentation.animates) { _ in syncSpin() }
        .onChange(of: reduceMotion) { _ in syncSpin() }
    }

    private func syncSpin() {
        let shouldSpin = presentation.animates && !reduceMotion
        if shouldSpin {
            spinning = false
            withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) {
                spinning = true
            }
        } else {
            withAnimation(nil) {
                spinning = false
            }
        }
    }
}

private struct UpdateStatusIcon: View {
    let icon: UpdateIconStyle
    let accentColor: Color
    let spinning: Bool
    let isDark: Bool

    var body: some View {
        switch icon {
        case .idleRefresh:
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.secondary.opacity(0.72))
                .accessibilityHidden(true)
        case .manualChecking:
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.secondary.opacity(0.85))
                .rotationEffect(.degrees(spinning ? 360 : 0))
                .accessibilityHidden(true)
        case .downloadAvailable:
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(accentColor)
                .accessibilityHidden(true)
        case .readyToRestart:
            Image(systemName: "arrow.clockwise.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(accentColor)
                .accessibilityHidden(true)
        case .progress:
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.72)
                .accessibilityHidden(true)
        case .error:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(HewnPalette.cautionInk(isDark: isDark))
                .accessibilityHidden(true)
        case .upToDate:
            Image(systemName: "checkmark.circle")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.secondary.opacity(0.75))
                .accessibilityHidden(true)
        }
    }
}

private struct UpdatePopover: View {
    @ObservedObject var updates: UpdateController
    let isAppWorkBusy: Bool

    private var safe: Bool { !isAppWorkBusy }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch updates.phase {
            case .idle:
                Text("Afterquill \(updates.currentVersion)")
                    .font(.system(size: 14, weight: .semibold))
                Text("Check the official release feed for a newer version.")
                    .font(.system(size: 12))
                    .quietInk()
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    HewnPrimaryButton("Check for Updates") {
                        updates.triggerManualCheck()
                    }
                    .controlSize(.small)
                    Button("Later") { updates.later() }
                        .controlSize(.small)
                }
            case .checking(let manual):
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(manual ? "Checking for updates…" : "Checking quietly…")
                        .font(.system(size: 13, weight: .semibold))
                }
                Text("Afterquill \(updates.currentVersion)")
                    .font(.system(size: 12))
                    .quietInk()
            case .upToDate:
                Text("You’re up to date")
                    .font(.system(size: 14, weight: .semibold))
                Text("Afterquill \(updates.currentVersion) is the latest available version.")
                    .font(.system(size: 12))
                    .quietInk()
                    .fixedSize(horizontal: false, vertical: true)
                Button("Done") { updates.later() }
                    .controlSize(.small)
            case .available:
                if let update = updates.availableUpdate {
                    let action = updates.primaryAvailableAction(for: update)
                    Text("Afterquill \(update.version)")
                        .font(.system(size: 14, weight: .semibold))
                    Text("You have \(updates.currentVersion).")
                        .font(.system(size: 12))
                        .quietInk()
                    Divider().opacity(0.45)
                    ScrollView {
                        Text(update.notes)
                            .font(.system(size: 12.5))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxHeight: 180)
                    switch action {
                    case .sparkleUpdateAndRestart:
                        if updates.isDeferredInstallActive {
                            Text(updates.waitingForSparkleAvailability
                                 ? "Finishing the previous update attempt. Update and Restart will start automatically in a moment."
                                 : "Update and Restart is queued and will begin automatically once recording, transcribing, recovering or reviewing finishes.")
                                .font(.system(size: 11.5))
                                .quietInk()
                                .fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: 10) {
                                Button("Cancel") { updates.cancelDeferredInstall() }
                                    .controlSize(.small)
                                Button("Later") { updates.later() }
                                    .controlSize(.small)
                                Spacer(minLength: 0)
                            }
                        } else {
                            if !safe {
                                Text("Work is in progress. Selecting Update and Restart will wait safely until recording, transcribing, recovering or reviewing finishes.")
                                    .font(.system(size: 11.5))
                                    .quietInk()
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            HStack(spacing: 10) {
                                HewnPrimaryButton("Update and Restart") {
                                    updates.beginUpdateAndRestart()
                                }
                                .controlSize(.small)
                                Button("Later") { updates.later() }
                                    .controlSize(.small)
                                Spacer(minLength: 0)
                            }
                        }
                    case .downloadDMG:
                        Text(updates.isUpdaterAvailable
                             ? "This release can’t be installed automatically. Download the official macOS DMG to install manually."
                             : "This build doesn’t support automatic updates. Download the official macOS DMG to install manually.")
                            .font(.system(size: 11.5))
                            .quietInk()
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 8) {
                            HewnPrimaryButton("Download DMG") {
                                updates.downloadCurrentDMG()
                            }
                            .controlSize(.small)
                            Button("Release Page") {
                                updates.openCurrentReleasePage()
                            }
                            .controlSize(.small)
                            Button("Later") { updates.later() }
                                .controlSize(.small)
                            Spacer(minLength: 0)
                        }
                    case .openReleasePage:
                        Text("This release can’t be installed automatically. Open the official GitHub release page to download it manually.")
                            .font(.system(size: 11.5))
                            .quietInk()
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 10) {
                            HewnPrimaryButton("Open GitHub Release") {
                                updates.openCurrentReleasePage()
                            }
                            .controlSize(.small)
                            Button("Later") { updates.later() }
                                .controlSize(.small)
                            Spacer(minLength: 0)
                        }
                    }
                }
            case .downloading:
                Text("Downloading update…")
                    .font(.system(size: 14, weight: .semibold))
                progressView
                Text(updates.willAutoRestartWhenReady
                     ? "Afterquill will verify the update and restart once ready and idle."
                     : "You can keep working. Afterquill won’t install or restart until you choose.")
                    .font(.system(size: 11.5))
                    .quietInk()
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("Cancel") { updates.cancelDownload() }
                        .controlSize(.small)
                }
            case .extracting:
                Text("Preparing update…")
                    .font(.system(size: 14, weight: .semibold))
                progressView
                Text(updates.willAutoRestartWhenReady
                     ? "Afterquill will restart once verified and idle."
                     : "Afterquill will ask before restarting.")
                    .font(.system(size: 11.5))
                    .quietInk()
            case .readyToRestart:
                Text("Update ready")
                    .font(.system(size: 14, weight: .semibold))
                if let version = updates.availableUpdate?.version {
                    Text("Afterquill \(version) is verified and ready to install.")
                        .font(.system(size: 12))
                        .quietInk()
                        .fixedSize(horizontal: false, vertical: true)
                }
                if updates.isDeferredInstallActive {
                    Text("Afterquill will restart automatically once recording, transcribing, recovering or reviewing finishes.")
                        .font(.system(size: 11.5))
                        .quietInk()
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 10) {
                        Button("Cancel Update") { updates.cancelStagedUpdate() }
                            .controlSize(.small)
                        Button("Later") { updates.later() }
                            .controlSize(.small)
                        Spacer(minLength: 0)
                    }
                } else {
                    if !safe {
                        Text("Work is in progress. Selecting Update and Restart will restart automatically once idle.")
                            .font(.system(size: 11.5))
                            .quietInk()
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 8) {
                        HewnPrimaryButton("Update and Restart") {
                            updates.restartToUpdate()
                        }
                        .controlSize(.small)
                        .disabled(updates.availableUpdate == nil)
                        Button("Later") { updates.later() }
                            .controlSize(.small)
                        Button("Cancel Update") { updates.cancelStagedUpdate() }
                            .controlSize(.small)
                        Spacer(minLength: 0)
                    }
                }
            case .installing:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Installing update…")
                        .font(.system(size: 14, weight: .semibold))
                }
                Text("Afterquill will relaunch when installation finishes.")
                    .font(.system(size: 12))
                    .quietInk()
            case .error:
                Text("Update couldn’t continue")
                    .font(.system(size: 14, weight: .semibold))
                Text(updates.errorMessage ?? "Try again in a moment.")
                    .font(.system(size: 12))
                    .quietInk()
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("Retry") { updates.retry() }
                        .controlSize(.small)
                    if let update = updates.availableUpdate, update.hasValidatedDMG {
                        Button("Download DMG") {
                            updates.downloadCurrentDMG()
                        }
                        .controlSize(.small)
                    } else if updates.availableUpdate != nil {
                        Button("Release Page") {
                            updates.openCurrentReleasePage()
                        }
                        .controlSize(.small)
                    } else {
                        Button("Open GitHub Releases") {
                            updates.openOfficialReleasesPage()
                        }
                        .controlSize(.small)
                    }
                    Button("Later") { updates.later() }
                        .controlSize(.small)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var progressView: some View {
        if let progress = updates.progress {
            if let fraction = progress.fraction {
                ProgressView(value: fraction)
            } else {
                ProgressView()
            }
            Text(progress.label)
                .font(.system(size: 11.5))
                .quietInk()
                .monospacedDigit()
        } else {
            ProgressView()
        }
    }
}
