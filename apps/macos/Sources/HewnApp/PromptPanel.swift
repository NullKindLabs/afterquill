import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct PromptModelPicker: View {
    @ObservedObject var models: PromptModels
    @AppStorage(PromptButtonPreference.enabledKey) private var enabled = PromptButtonPreference.defaultEnabled
    @State private var error: String?

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Toggle("Make your prompts ambitious", isOn: $enabled)
                    .font(.headline)
                Text("Click Prompt after pasting to improve your draft with the selected local model.")
                    .font(.callout).quietInk().fixedSize(horizontal: false, vertical: true)
                HStack {
                    if !models.choices.isEmpty {
                        Picker("Prompt model", selection: Binding(
                            get: { models.selected?.id ?? "" }, set: { models.select($0) }
                        )) {
                            if models.selected == nil { Text("Choose a model").tag("") }
                            ForEach(models.choices) { choice in Text(choice.name).tag(choice.id) }
                        }.frame(maxWidth: 360)
                    }
                    Button("Add GGUF…") {
                        let picker = NSOpenPanel()
                        picker.title = "Choose a trusted local instruction model"
                        picker.allowedContentTypes = [UTType(filenameExtension: "gguf") ?? .data]
                        picker.canChooseDirectories = false
                        guard picker.runModal() == .OK, let url = picker.url else { return }
                        do { try models.add(url); error = nil } catch let failure { error = failure.localizedDescription }
                    }
                    if let chosen = models.selected, chosen.isCustom {
                        Button("Forget") { models.forget(chosen.id); error = nil }
                            .help("Remove from this list and keep the file on disk")
                    }
                }
                if let error { Text(error).foregroundStyle(.red) }
                if models.choices.isEmpty {
                    Text("Download a text model above or add a trusted GGUF file.").font(.caption).quietInk()
                } else {
                    Text(models.selected?.name.lowercased().contains("smollm2") == true ? "SmolLM2 works best with short requests. Check the result before sending." : "Use a chat or instruction model. Larger models may take longer.").font(.caption).quietInk()
                }
            }
        }
    }
}

private final class DraftPanelWindow: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class PromptPanel {
    static let enabledKey = PromptButtonPreference.enabledKey
    static let defaultEnabled = PromptButtonPreference.defaultEnabled
    private let models: PromptModels
    private let copyToClipboard: () -> Bool
    private let settings: () -> Void
    private var panel: NSPanel?
    private var inputMonitor: Any?
    private var lifetime: Task<Void, Never>?
    private var outsideClick = false
    private var timer: Task<Void, Never>?
    private var work: Task<Void, Never>?
    private var workActive = false
    private var position = CGPoint.zero
    private var generation = 0

    var hasActiveWork: Bool { workActive }

    init(
        models: PromptModels,
        copyToClipboard: @escaping () -> Bool = { false },
        settings: @escaping () -> Void
    ) {
        self.models = models
        self.copyToClipboard = copyToClipboard
        self.settings = settings
    }

    func dismiss() {
        generation &+= 1
        if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
        inputMonitor = nil
        lifetime?.cancel()
        lifetime = nil
        outsideClick = false
        work?.cancel()
        work = nil
        workActive = false
        timer?.cancel()
        timer = nil
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
    }

    // Global events exclude clicks inside our own nonactivating panel.
    // Keep this monitor only for the current offer, including its Undo state.
    private func trackDraft(_ target: CapturedTarget) {
        let ticket = generation
        inputMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .leftMouseUp]) { [weak self] event in
            let click = event.type == .leftMouseUp
            guard click || PromptLifetime.endsOnKey(event.keyCode, modifiers: event.modifierFlags) else { return }
            Task { @MainActor [weak self] in
                guard let self, self.generation == ticket else { return }
                if click { self.outsideClick = true } else { self.dismiss() }
            }
        }
        lifetime = Task { [weak self] in
            // Let an asynchronous paste land before checking for an empty composer.
            try? await Task.sleep(for: .milliseconds(350))
            while !Task.isCancelled {
                guard let self, self.generation == ticket else { return }
                let sameApp = NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid
                let count = sameApp ? DraftField.focusedLength(target) : nil
                if PromptLifetime.shouldDismiss(sameApp: sameApp, characterCount: count, outsideClick: self.outsideClick) {
                    self.dismiss()
                    return
                }
                self.outsideClick = false
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    func offer(target: CapturedTarget, pasted: String) {
        dismiss()
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid else { return }
        let ticket = generation
        Task { [weak self] in
            // Building Electron's tree while it still has to paste could delay the paste too long.
            await ClipboardLease.shared.waitUntilReturned()
            guard let self, self.generation == ticket else { return }
            DraftField.prepareEditor(target)
        }
        let rect = TargetDisplay.fieldFrame(for: target)
        guard let screen = TargetDisplay.screen(near: rect) else { return }
        let area = screen.visibleFrame.insetBy(dx: 10, dy: 10)
        let field = rect?.insetBy(dx: -1, dy: 0).intersection(area)
        position = CGPoint(x: area.midX, y: area.minY + 24)
        if let field, !field.isEmpty, field.height < area.height * 0.65 {
            position.x = min(area.maxX - 118, max(area.minX + 118, field.maxX - 105))
            position.y = field.minY - 46 >= area.minY ? field.minY - 46 : min(field.maxY + 8, area.maxY - 40)
        }
        trackDraft(target)
        show("Prompt", symbol: "sparkles", seconds: 12, compact: true,
             help: "This makes your prompt ambitious.") { [weak self] in
            self?.begin(target: target, pasted: pasted)
        }
    }

    private func begin(target: CapturedTarget, pasted: String) {
        guard let model = models.selected else {
            dismiss()
            settings()
            return
        }
        guard AXIsProcessTrusted() else {
            show("Enable Accessibility", symbol: "lock", seconds: 6)
            return
        }
        guard let draft = DraftField.capture(target: target, pasted: pasted) else {
            show("Can’t edit this field", symbol: "lock", seconds: 6,
                 help: "Keep the original draft focused. Some editors don’t expose editable text to macOS.")
            return
        }
        let clickClipboardCount = NSPasteboard.general.changeCount
        improve(target: target, draft: draft, model: model.url, clickClipboardCount: clickClipboardCount)
    }

    /// The dictation's own paste may still be borrowing the clipboard when the user clicks. Wait for
    /// it to be returned, and do not mistake that for a newer user copy.
    private static func settledClipboardCount(since baseline: Int) async -> Int {
        let lease = ClipboardLease.shared
        await lease.waitUntilReturned()
        return lease.currentBaseline(from: baseline)
    }

    private func improve(target: CapturedTarget, draft: DraftField, model: URL, clickClipboardCount: Int) {
        let original = draft.text
        let ticket = generation
        workActive = true
        show("Improving draft…", symbol: "sparkles", seconds: nil)
        work = Task { [weak self] in
            defer {
                if self?.generation == ticket { self?.workActive = false }
            }
            do {
                let improved = try await PromptEngine.enhance(original, model: model)
                guard let self, self.generation == ticket, !Task.isCancelled else { return }
                guard improved != original else {
                    self.show("No rewrite suggested", symbol: "info.circle", seconds: 5)
                    return
                }
                let clipboardCount = await Self.settledClipboardCount(since: clickClipboardCount)
                guard self.generation == ticket, !Task.isCancelled else { return }
                let outcome = await draft.applyDetailed(
                    improved,
                    copyToClipboard: self.copyToClipboard(),
                    expectedClipboardChangeCount: clipboardCount
                )
                guard self.generation == ticket, !Task.isCancelled else { return }
                switch outcome {
                case .applied(_, let clipboardWriteFailed, let preservedExternalCopy):
                    let label: String
                    let help: String
                    if clipboardWriteFailed {
                        label = "Improved — could not copy"
                        help = "Your improved draft was inserted, but copying it to the clipboard failed. Afterquill did not insert again."
                    } else if preservedExternalCopy {
                        label = "Improved — kept newer copy"
                        help = "Your improved draft was inserted. Your clipboard changed meanwhile, so Afterquill kept your newer copy."
                    } else {
                        label = "Undo improvement"
                        help = "Restore the original draft locally."
                    }
                    self.show(label, symbol: "arrow.uturn.backward", seconds: 20, help: help) { [weak self] in
                        let undoClipboardCount = NSPasteboard.general.changeCount
                        self?.show("Undoing…", symbol: "arrow.uturn.backward", seconds: nil)
                        self?.work = Task { [weak self] in
                            let clipboardCount = await Self.settledClipboardCount(since: undoClipboardCount)
                            guard let self, self.generation == ticket, !Task.isCancelled else { return }
                            guard let current = DraftField.capture(target: target, pasted: improved),
                                  current.text.utf16.elementsEqual(improved.utf16) else {
                                if self.generation == ticket { self.show("Couldn’t undo edit", symbol: "lock", seconds: 4) }
                                return
                            }
                            let undoOutcome = await current.applyDetailed(
                                draft.text,
                                copyToClipboard: self.copyToClipboard(),
                                expectedClipboardChangeCount: clipboardCount
                            )
                            guard self.generation == ticket, !Task.isCancelled else { return }
                            switch undoOutcome {
                            case .applied:
                                self.dismiss()
                            case .skippedClipboardChanged:
                                self.show("Kept your newer copy", symbol: "lock", seconds: 5,
                                          help: "Your clipboard changed, so Afterquill didn’t overwrite it or paste.")
                            case .unsupportedWithoutCopy:
                                self.show("Can’t edit without copy", symbol: "lock", seconds: 5,
                                          help: "This field does not support direct replacement with automatic copying off.")
                            case .unconfirmed(let mayBePartial):
                                self.show("Check the field", symbol: "lock", seconds: 5,
                                          help: mayBePartial
                                            ? "Check the draft before retrying; the edit may be partial."
                                            : "Check the draft before retrying. Afterquill didn’t retry or overwrite a changed field.")
                            case .failed:
                                self.show("Couldn’t undo edit", symbol: "lock", seconds: 4)
                            }
                        }
                    }
                case .unsupportedWithoutCopy:
                    self.show("Can’t edit without copy", symbol: "lock", seconds: 6,
                              help: "This field doesn’t support direct replacement while Keep dictation on clipboard is off.")
                case .skippedClipboardChanged:
                    self.show("Kept your newer copy", symbol: "lock", seconds: 6,
                              help: "Your clipboard changed, so Afterquill didn’t overwrite it or paste.")
                case .unconfirmed(let mayBePartial):
                    self.show("Check the field", symbol: "lock", seconds: 6,
                              help: mayBePartial
                                ? "Check the draft before retrying; the edit may be partial. Afterquill didn’t retry."
                                : "Check the draft before retrying. Afterquill didn’t retry or overwrite a changed field.")
                case .failed:
                    self.show("Couldn’t verify edit", symbol: "lock", seconds: 5,
                              help: "Check the draft. Afterquill won’t retry or overwrite a changed field.")
                }
            } catch {
                guard let self, self.generation == ticket, !Task.isCancelled else { return }
                self.show("Check prompt model", symbol: "exclamationmark.circle", seconds: 8,
                          help: error.localizedDescription) { [weak self] in self?.dismiss(); self?.settings() }
            }
        }
    }

    private func show(_ text: String, symbol: String, seconds: Int?,
                      compact: Bool = false, help: String = "Improve this draft locally without sending it", action: (() -> Void)? = nil) {
        timer?.cancel()
        let size = NSSize(width: compact ? 102 : 226, height: 36)
        let frame = NSRect(x: position.x - size.width / 2, y: position.y, width: size.width, height: size.height)
        let window = panel ?? DraftPanelWindow(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                              backing: .buffered, defer: false)
        window.level = .statusBar
        window.collectionBehavior = [.fullScreenAuxiliary, .transient, .ignoresCycle]
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.hasShadow = true
        window.animationBehavior = .none
        let chip = PromptChip(compact: compact, text: text, symbol: symbol, action: action, help: help) { [weak self] in self?.dismiss() }
        window.contentView = NSHostingView(rootView: chip.frame(width: size.width, height: size.height))
        window.setFrame(frame, display: true)
        panel = window
        window.orderFrontRegardless()
        if let seconds {
            timer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(seconds))
                if !Task.isCancelled { self?.dismiss() }
            }
        }
    }
}

private struct PromptChip: View {
    let compact: Bool
    let text: String
    let symbol: String
    let action: (() -> Void)?
    let help: String
    let close: () -> Void
    @AppStorage(StudioTheme.key) private var raw = ""
    @State private var over = false
    var body: some View {
        let theme = StudioTheme.resolve(raw)
        let ink = theme.ink(true)
        HStack(spacing: 0) {
            Button { action?() } label: {
                HStack(spacing: 7) {
                    if symbol == "sparkles" && action == nil { ProgressView().controlSize(.small) }
                    else { Image(systemName: symbol).foregroundStyle(ink) }
                    Text(text).lineLimit(1).minimumScaleFactor(0.82)
                }.frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
            }.help(help).onHover { over = $0 && action != nil }
            if !compact {
                Rectangle().fill(ink.opacity(0.24)).frame(width: 1, height: 14)
                Button(action: close) {
                    Image(systemName: "xmark").font(.caption).frame(width: 34, height: 34).contentShape(Rectangle())
                }.accessibilityLabel("Dismiss or cancel")
            }
        }
        .font(.system(size: 12.5, weight: .medium)).buttonStyle(.plain).foregroundStyle(.white)
        .background(theme.base(true), in: Capsule())
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().fill(ink.opacity(over ? 0.16 : 0.055)).allowsHitTesting(false))
        .overlay(Capsule().strokeBorder(ink.opacity(0.53)).allowsHitTesting(false))
    }
}
