import SwiftUI

/// One compact dynamic update control in the sidebar footer, adjacent to offline status.
struct UpdateStatusButton: View {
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
        .popover(isPresented: $updates.isPopoverPresented, arrowEdge: .bottom) {
            UpdatePopover(updates: updates, isAppWorkBusy: isAppWorkBusy)
                .frame(width: 320)
        }
        .onAppear { syncSpin() }
        .onChange(of: presentation.animates) { _ in syncSpin() }
        .onChange(of: reduceMotion) { _ in syncSpin() }
        .onChange(of: updates.isPopoverPresented) { presented in
            if !presented {
                updates.popoverDidDismiss()
            }
        }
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
                    if !update.isInstallable {
                        Text("This release can’t be installed automatically. Open the official GitHub release page to download it manually.")
                            .font(.system(size: 11.5))
                            .quietInk()
                            .fixedSize(horizontal: false, vertical: true)
                    } else if !safe {
                        Text("Finish recording, transcribing, recovering or reviewing before updating.")
                            .font(.system(size: 11.5))
                            .quietInk()
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 10) {
                        if update.isInstallable {
                            HewnPrimaryButton("Update") {
                                updates.beginUpdate()
                            }
                            .controlSize(.small)
                            .disabled(!safe)
                        } else {
                            HewnPrimaryButton("Open GitHub Release") {
                                updates.openCurrentReleasePage()
                            }
                            .controlSize(.small)
                        }
                        Button("Later") { updates.later() }
                            .controlSize(.small)
                        Spacer(minLength: 0)
                    }
                }
            case .downloading:
                Text("Downloading update…")
                    .font(.system(size: 14, weight: .semibold))
                progressView
                Text("You can keep working. Afterquill won’t install or restart until you choose.")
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
                Text("Afterquill will ask before restarting.")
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
                if !safe {
                    Text("Finish recording, transcribing, recovering or reviewing before restarting.")
                        .font(.system(size: 11.5))
                        .quietInk()
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 10) {
                    HewnPrimaryButton("Restart to Update") {
                        updates.restartToUpdate()
                    }
                    .controlSize(.small)
                    .disabled(!safe || updates.availableUpdate == nil)
                    Button("Later") { updates.later() }
                        .controlSize(.small)
                    Button("Cancel Update") { updates.cancelStagedUpdate() }
                        .controlSize(.small)
                    Spacer(minLength: 0)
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
                    Button("Open GitHub Releases") {
                        updates.openOfficialReleasesPage()
                    }
                    .controlSize(.small)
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
