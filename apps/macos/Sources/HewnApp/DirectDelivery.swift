import Foundation

/// Portable, AppKit-free direct insertion and clipboard delivery engine.
///
/// Separation of concerns:
/// - `insertionStatus` reports whether text landed in the target field (and via `insertionMethod`).
/// - `clipboardStatus` reports what Afterquill did with the general pasteboard.
/// - History persistence is intentionally NOT represented here; `AppState` owns history separately.
///
/// Order of attempts:
/// 1. Accessibility selected-text replacement in a verified native field. Never touches the clipboard
///    unless the user keeps dictations on it. Chromium web content reports success for this write but
///    never applies it, so those fields skip straight to step 2.
/// 2. One Command-V, under `.keep` or `.restore`. Delivery returns as soon as it is posted.
/// 3. Unicode typing into a verified field, only when the clipboard may not or cannot be used.
///
/// Safety rules:
/// - Text is sent at most once. An uncertain or partial write stops without retry or another method.
/// - `.restore` borrows the clipboard through `ClipboardLease`: no write without a saved snapshot, and
///   every stop between that write and Command-V puts the snapshot back.
/// - A newer user copy is never kept from the user: `.keep` does not write over it, and `.restore`
///   puts back whatever was on the clipboard at paste time.

/// What Afterquill may do with the clipboard to deliver one text.
enum ClipboardPolicy: String, Equatable, Sendable {
    /// Leave the delivered text on the clipboard.
    case keep
    /// Use the clipboard for one paste if needed, then put the previous contents back.
    case restore
    /// Never write to the clipboard, not even for a moment.
    case neverTouch

    /// Policy for the persisted `copyDictationToClipboard` setting.
    static func dictation(keepOnClipboard: Bool) -> ClipboardPolicy {
        keepOnClipboard ? .keep : .restore
    }
}

enum InsertionStatus: String, Equatable, Sendable {
    case confirmed
    case unconfirmed
    case notAttempted
    case failed
}

enum InsertionMethod: String, Equatable, Sendable {
    case none
    case axSelectedText
    case unicodeKeyboard
    case commandV
}

enum ClipboardWriteStatus: String, Equatable, Sendable {
    case notRequested
    case written
    /// Written for one paste only. The previous clipboard is put back right after.
    case temporary
    case overwrittenByUser
    case failed
}

enum DirectDeliveryOutcome: String, Equatable, Sendable {
    case inserted
    case copied
    case unconfirmed
    case manualOnly
}

enum DirectMatch: Equatable, Sendable {
    case same
    case different
    case unreadable
}

struct UTF16Selection: Equatable, Sendable {
    var location: Int
    var length: Int
}

struct DirectTargetSnapshot: Equatable, Sendable {
    var appName: String?
    var pid: Int32
    var bundleId: String?
    var isSelfApp: Bool
    var isSecure: Bool
    var hadElement: Bool
    var hadSelectedRange: Bool
}

struct LiveFieldCheck: Equatable, Sendable {
    var accessibilityTrusted: Bool
    var frontmostPid: Int32?
    var frontmostBundleId: String?
    var hasFocusedElement: Bool
    var isSecure: Bool
    /// `nil` means the attribute is absent on this element.
    var isEnabled: Bool?
    /// `nil` means the attribute is absent on this element.
    var isEditable: Bool?
    var role: String?
    var elementTokenMatch: DirectMatch
    var rangeMatch: DirectMatch
    var currentRange: UTF16Selection?
    var baselineText: String?
    /// The field is Chromium web content, which accepts AX selected-text writes but never applies them.
    var ignoresSelectedTextWrites = false
    /// Compares the focused window with the one captured when no field could be identified.
    var windowMatch: DirectMatch = .unreadable
    /// The app did not answer Accessibility in time, so a missing field says nothing about focus.
    var accessibilityTimedOut = false
    /// Some contenteditable groups omit AXEditable but advertise editable selected text.
    var selectedTextSettable = false
}

enum DirectWriteAttempt: Equatable, Sendable {
    case succeeded
    case unsupportedBeforeWrite(reason: String)
    case failedBeforeWrite(reason: String)
    case uncertainAfterAttempt(reason: String, mayBePartial: Bool)
}

enum DirectDeliveryEvent: Equatable, Sendable {
    case clipboardWrite
    case axWriteDispatch
    case unicodeDispatch
    case pasteDispatch
    case completed
}

struct DirectDeliveryRequest: Equatable, Sendable {
    var text: String
    var target: DirectTargetSnapshot?
    var allowAutoInsert: Bool
    var clipboardPolicy: ClipboardPolicy
    /// Pasteboard `changeCount` captured when dictation started (or before delivery).
    /// When set, a `.keep` write is skipped if someone else changed the clipboard since capture.
    /// Never blocks a `.restore` paste, which puts the newer contents back.
    var initialClipboardChangeCount: Int? = nil
    /// macOS secure keyboard entry was on just before delivery. Only matters when no field is
    /// readable, because the focused control could then be a password field.
    var secureInputActive = false
    var unicodeMaxUTF16Length: Int = DirectDeliveryEngine.defaultUnicodeMaxUTF16Length
    var unicodeChunkMaxUTF16: Int = DirectDeliveryEngine.defaultUnicodeChunkMaxUTF16
    var pollAttempts: Int = 12
    var pollIntervalSeconds: TimeInterval = 0.025
    /// Polls allowed for typed text to show up in Accessibility. Chromium batches those updates
    /// (150 ms or more), and giving up early would leave a partly typed transcript.
    var typingPollAttempts: Int = 40
    /// Pause between the clipboard write and Command-V. The write is synchronous, so this may not be
    /// needed; keep it until pasting without it was tried live in T3 Code, Brave and native apps.
    var commandVSettleSeconds: TimeInterval = 0.03
}

extension DirectDeliveryRequest {
    /// Before `ClipboardPolicy`, `false` meant that the clipboard is never written.
    init(
        text: String,
        target: DirectTargetSnapshot?,
        allowAutoInsert: Bool,
        copyToClipboard: Bool,
        initialClipboardChangeCount: Int? = nil
    ) {
        self.init(
            text: text,
            target: target,
            allowAutoInsert: allowAutoInsert,
            clipboardPolicy: copyToClipboard ? .keep : .neverTouch,
            initialClipboardChangeCount: initialClipboardChangeCount
        )
    }
}

struct DirectDeliveryResult: Equatable, Sendable {
    var outcome: DirectDeliveryOutcome
    var insertionStatus: InsertionStatus
    var insertionMethod: InsertionMethod
    var clipboardStatus: ClipboardWriteStatus
    var draftMayBePartial: Bool
    var recoverableDraftAvailable: Bool
    var manualPasteRequired: Bool
    var targetAppName: String?
    var headline: String
    var detail: String

    /// True only when insertion into the target field was confirmed by readback.
    var inserted: Bool { insertionStatus == .confirmed }

    /// True only when Afterquill wrote the transcript and confirmed it was not immediately replaced.
    var copiedToClipboard: Bool { clipboardStatus == .written }

    /// Prompt offers make sense after a confirmed insertion (A7 may also allow `.unconfirmed` if
    /// `DraftField.capture` verifies the text is actually present in the target field).
    var shouldOfferPrompt: Bool { insertionStatus == .confirmed }
}

struct DirectDeliveryEnvironment {
    var isCancelled: () -> Bool = { false }
    var inspectLiveField: () -> LiveFieldCheck
    var expectedText: (_ baseline: String, _ selection: UTF16Selection, _ inserted: String) -> String?
    var writeSelectedText: (_ text: String) -> DirectWriteAttempt
    var writeUnicodeChunk: (_ chunk: String, _ expectedSelection: UTF16Selection) -> DirectWriteAttempt
    var readValue: () -> String?
    var currentClipboardChangeCount: () -> Int
    var copyTextOnce: (_ text: String) -> (success: Bool, changeCount: Int)
    var clipboardHasText: (_ changeCount: Int) -> Bool
    /// Returns false when the key press could not be created, so nothing was sent.
    var postCommandV: () -> Bool
    var sleep: (_ seconds: TimeInterval) -> Void
    var onEvent: ((DirectDeliveryEvent) -> Void)?
    /// Required for `.restore`; without it that policy never writes to the clipboard.
    var clipboardLease: ClipboardLease? = nil
    /// Watches the field after a `.restore` paste and calls `ClipboardLease.pasteConfirmed` when
    /// the text shows up. Must return at once.
    var confirmPasteInBackground: ((_ expected: String, _ token: ClipboardLease.Token) -> Void)? = nil
}

enum DirectDeliveryEngine {
    static let defaultUnicodeMaxUTF16Length = 200
    static let defaultUnicodeChunkMaxUTF16 = 16
    static let allowedRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox"]
    static let editableContainerRoles: Set<String> = ["AXGroup", "AXWebArea"]
    static let placeholderRoles: Set<String> = ["AXWindow", "AXWebArea", "AXApplication"]
    /// Native controls that never take text. Tables and custom roles are left out on purpose, because
    /// spreadsheets and custom editors do accept a paste there.
    static let nonTextRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXRadioGroup", "AXPopUpButton", "AXMenuButton",
        "AXMenu", "AXMenuBar", "AXMenuBarItem", "AXMenuItem", "AXSlider", "AXIncrementor", "AXColorWell",
        "AXDisclosureTriangle", "AXImage", "AXLink", "AXList", "AXOutline", "AXBrowser", "AXTabGroup", "AXToolbar",
    ]

    /// Apps whose unreadable focus is most likely a password field.
    private static let passwordManagerBundlePrefixes = [
        "com.1password.", "com.agilebits.onepassword", "com.bitwarden.", "com.lastpass.",
        "com.dashlane.", "org.keepassxc.", "com.apple.passwords", "com.apple.keychainaccess",
        "com.apple.securityagent", "in.sinew.enpass", "me.proton.pass", "com.nordpass.",
        "com.nordsec.nordpass", "com.markmcguill.strongbox", "com.callpod.keeper", "com.keepersecurity.",
    ]

    static func isPasswordManager(_ bundleId: String?) -> Bool {
        guard let id = bundleId?.lowercased() else { return false }
        return passwordManagerBundlePrefixes.contains { id.hasPrefix($0) }
    }

    /// Electron reports its window or page as focused until it builds its Accessibility tree. That
    /// element stands in for the real field and must not count as an identified one.
    static func isPlaceholder(role: String?, isEditable: Bool?) -> Bool {
        guard let role, isEditable != true else { return false }
        return placeholderRoles.contains(role)
    }

    /// Chromium web nodes expose both markers; Chrome's native text fields expose only
    /// `ChromeAXNodeId` and do support direct AX selected-text replacement. This assumes Chromium's
    /// `kAccessibilityTreeForViews` stays off; if enabled, native fields could expose both markers.
    static func isChromiumWebContent(hasChromeAXNodeId: Bool, hasStartTextMarker: Bool) -> Bool {
        hasChromeAXNodeId && hasStartTextMarker
    }

    /// Browsers built on Chromium. Installed web apps and beta channels add a suffix after a dot.
    private static let chromiumBrowserBundleIds = [
        "com.brave.browser", "com.google.chrome", "org.chromium.chromium", "com.microsoft.edgemac",
        "com.vivaldi.vivaldi", "com.operasoftware.opera", "com.operasoftware.operagx",
        "company.thebrowser.browser", "company.thebrowser.dia", "ai.perplexity.comet",
    ]

    static func isChromiumBrowser(_ bundleId: String?) -> Bool {
        guard let id = bundleId?.lowercased() else { return false }
        return chromiumBrowserBundleIds.contains { id == $0 || id.hasPrefix($0 + ".") }
    }

    enum WebAreaSearch: Equatable, Sendable {
        case inside
        case outside
        /// The app did not answer, or the tree was deeper than the limits allow.
        case unknown
    }

    /// Walks up from a field until its page (inside) or its window (outside). Toolbars and groups
    /// prove nothing, because pages contain them too.
    static func searchWebArea<Node>(
        from start: Node,
        maxDepth: Int = 100,
        isExpired: () -> Bool,
        role: (Node) -> String?,
        parent: (Node) -> Node?
    ) -> WebAreaSearch {
        var node = start
        for _ in 0..<maxDepth {
            guard !isExpired(), let nodeRole = role(node) else { return .unknown }
            if nodeRole == "AXWebArea" { return .inside }
            if nodeRole == "AXWindow" || nodeRole == "AXApplication" { return .outside }
            guard !isExpired(), let next = parent(node) else { return .unknown }
            node = next
        }
        return .unknown
    }

    /// Decides whether a direct AX write would be lost. A marker read can fail while the browser is
    /// busy, so a missing marker alone does not prove a native field: the write would report success
    /// and the text would be gone. When the ancestors cannot tell either, the answer is `true`,
    /// because a paste or typing works in both kinds of field.
    ///
    /// Without both markers, only text fields are searched. Other elements never get a direct write,
    /// and calling them web content would relax the paste checks for them.
    static func ignoresSelectedTextWrites(
        hasChromeAXNodeId: Bool,
        hasStartTextMarker: Bool,
        isTextField: Bool,
        isChromiumBrowser: () -> Bool,
        searchWebArea: () -> WebAreaSearch
    ) -> Bool {
        if isChromiumWebContent(hasChromeAXNodeId: hasChromeAXNodeId, hasStartTextMarker: hasStartTextMarker) {
            return true
        }
        guard isTextField, hasChromeAXNodeId || isChromiumBrowser() else { return false }
        return searchWebArea() != .outside
    }

    static func isRoleEditable(_ role: String?, isEditable: Bool?) -> Bool {
        if isEditable == false { return false }
        if role == "AXSecureTextField" { return false }
        guard let role else { return isEditable == true }
        if allowedRoles.contains(role) { return true }
        if editableContainerRoles.contains(role) { return isEditable == true }
        return false
    }

    /// Pure UTF-16 splice matching `crates/hewn-core/src/insertion.rs::expected_text_after_paste`.
    /// Returns `nil` for negative, overflowed, out-of-bounds, or mid-surrogate ranges.
    static func expectedTextAfterInsertion(
        baseline: String,
        selectionStart: Int,
        selectionLength: Int,
        inserted: String
    ) -> String? {
        guard selectionStart >= 0, selectionLength >= 0 else { return nil }
        let (end, overflow) = selectionStart.addingReportingOverflow(selectionLength)
        guard !overflow else { return nil }
        var units = Array(baseline.utf16)
        guard end <= units.count else { return nil }
        units.replaceSubrange(selectionStart..<end, with: inserted.utf16)
        // Reject ranges that split a UTF-16 surrogate pair.
        var decoder = UTF16()
        var iterator = units.makeIterator()
        var scalars: [UnicodeScalar] = []
        scalars.reserveCapacity(units.count)
        loop: while true {
            switch decoder.decode(&iterator) {
            case .scalarValue(let scalar):
                scalars.append(scalar)
            case .emptyInput:
                break loop
            case .error:
                return nil
            }
        }
        var result = String.UnicodeScalarView()
        result.append(contentsOf: scalars)
        return String(result)
    }

    /// Splits text into grapheme-cluster-aligned chunks safe for `CGEventKeyboardSetUnicodeString`.
    /// Returns `nil` when empty, containing layout/control characters (newline, tab, escape, etc.),
    /// exceeding `maxTotalUTF16`, or containing a single grapheme cluster larger than `maxChunkUTF16`.
    static func unicodeChunks(
        for text: String,
        maxTotalUTF16: Int = defaultUnicodeMaxUTF16Length,
        maxChunkUTF16: Int = defaultUnicodeChunkMaxUTF16
    ) -> [String]? {
        guard !text.isEmpty, maxTotalUTF16 > 0, maxChunkUTF16 > 0 else { return nil }
        guard text.utf16.count <= maxTotalUTF16 else { return nil }

        for scalar in text.unicodeScalars {
            let v = scalar.value
            // Reject ASCII controls (including \n, \r, \t, \u{1B}, \u{08}, \u{7F}),
            // Unicode line/paragraph separators, and object replacement characters.
            if v < 0x20 || v == 0x7F || v == 0x2028 || v == 0x2029 || v == 0xFFFC {
                return nil
            }
        }

        var chunks: [String] = []
        var current = ""
        var currentLen = 0
        for character in text {
            let charLen = character.utf16.count
            guard charLen <= maxChunkUTF16 else { return nil }
            if currentLen + charLen > maxChunkUTF16, !current.isEmpty {
                chunks.append(current)
                current = ""
                currentLen = 0
            }
            current.append(character)
            currentLen += charLen
        }
        if !current.isEmpty {
            chunks.append(current)
        }
        return chunks.isEmpty ? nil : chunks
    }

    static func renderFailureDetail(errorMessage: String?, copyToClipboard: Bool) -> String {
        if let errorMessage, !errorMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return errorMessage
        }
        if copyToClipboard {
            return "Rendering failed. Transcript will be copied for manual paste; review in Afterquill if needed."
        }
        return "Rendering failed. Clipboard was left unchanged; copy or review in Afterquill if needed."
    }

    /// Explicit user-triggered Copy (History, Dictation, Review). Always writes once regardless of
    /// the automatic copy setting, never inserts, and never retries on failure.
    static func explicitCopy(
        text: String,
        targetAppName: String? = nil,
        env: DirectDeliveryEnvironment
    ) -> DirectDeliveryResult {
        defer { env.onEvent?(.completed) }
        let (ok, changeCount) = env.copyTextOnce(text)
        guard ok else {
            return DirectDeliveryResult(
                outcome: .manualOnly,
                insertionStatus: .notAttempted,
                insertionMethod: .none,
                clipboardStatus: .failed,
                draftMayBePartial: false,
                recoverableDraftAvailable: true,
                manualPasteRequired: true,
                targetAppName: targetAppName,
                headline: "Could not copy transcript",
                detail: "Clipboard write failed. Afterquill did not retry automatically."
            )
        }
        env.onEvent?(.clipboardWrite)
        let stillThere = env.clipboardHasText(changeCount)
        return DirectDeliveryResult(
            outcome: stillThere ? .copied : .manualOnly,
            insertionStatus: .notAttempted,
            insertionMethod: .none,
            clipboardStatus: stillThere ? .written : .overwrittenByUser,
            draftMayBePartial: false,
            recoverableDraftAvailable: true,
            manualPasteRequired: true,
            targetAppName: targetAppName,
            headline: stillThere ? "Copied to clipboard" : "Clipboard changed",
            detail: stillThere
                ? "Press ⌘V to paste."
                : "Another app changed your clipboard right after copying. Your newer clipboard was kept."
        )
    }

    /// Main entry point for automated dictation and approved Review delivery.
    static func deliver(
        request: DirectDeliveryRequest,
        env: DirectDeliveryEnvironment
    ) -> DirectDeliveryResult {
        defer { env.onEvent?(.completed) }
        let appName = request.target?.appName

        guard !request.text.isEmpty else {
            return DirectDeliveryResult(
                outcome: .manualOnly,
                insertionStatus: .notAttempted,
                insertionMethod: .none,
                clipboardStatus: .notRequested,
                draftMayBePartial: false,
                recoverableDraftAvailable: false,
                manualPasteRequired: false,
                targetAppName: appName,
                headline: "Nothing to insert",
                detail: "The transcript was empty. Clipboard was left unchanged."
            )
        }

        if !request.allowAutoInsert {
            return fallbackBeforeWrite(
                text: request.text,
                appName: appName,
                policy: request.clipboardPolicy,
                expectedClipboardChangeCount: request.initialClipboardChangeCount,
                reason: "Automatic insertion was skipped.",
                env: env
            )
        }

        guard let target = request.target else {
            return fallbackBeforeWrite(
                text: request.text,
                appName: appName,
                policy: request.clipboardPolicy,
                expectedClipboardChangeCount: request.initialClipboardChangeCount,
                reason: "No target field was captured.",
                env: env
            )
        }

        if target.isSelfApp {
            return fallbackBeforeWrite(
                text: request.text,
                appName: appName,
                policy: request.clipboardPolicy,
                expectedClipboardChangeCount: request.initialClipboardChangeCount,
                reason: "Started inside Afterquill. Switch to your destination app to insert.",
                env: env
            )
        }

        if target.isSecure {
            return fallbackBeforeWrite(
                text: request.text,
                appName: appName,
                policy: request.clipboardPolicy,
                expectedClipboardChangeCount: request.initialClipboardChangeCount,
                reason: "Secure field detected. Afterquill never auto-inserts into password fields.",
                env: env
            )
        }

        let initial = env.inspectLiveField()
        if let hardBlock = hardSafetyBlockReason(initial, target: target) {
            return fallbackBeforeWrite(
                text: request.text,
                appName: appName,
                policy: request.clipboardPolicy,
                expectedClipboardChangeCount: request.initialClipboardChangeCount,
                reason: hardBlock,
                env: env
            )
        }

        // Compute expected text when baseline and range are readable (never on secure fields).
        let baseline = initial.isSecure ? nil : initial.baselineText
        let expected: String?
        if let baseline, let range = initial.currentRange {
            let computed = env.expectedText(baseline, range, request.text)
            // Web editors can count their caret differently from their value. That only costs the
            // readback of a paste, while typing and direct writes need the exact range.
            let canPasteUnread = initial.ignoresSelectedTextWrites && request.clipboardPolicy != .neverTouch
            guard computed != nil || canPasteUnread else {
                return fallbackBeforeWrite(
                    text: request.text,
                    appName: appName,
                    policy: request.clipboardPolicy,
                    expectedClipboardChangeCount: request.initialClipboardChangeCount,
                    reason: "The selected range could not be verified safely.",
                    env: env
                )
            }
            if computed == baseline {
                return DirectDeliveryResult(
                    outcome: .manualOnly,
                    insertionStatus: .notAttempted,
                    insertionMethod: .none,
                    clipboardStatus: .notRequested,
                    draftMayBePartial: false,
                    recoverableDraftAvailable: true,
                    manualPasteRequired: false,
                    targetAppName: appName,
                    headline: "No change needed",
                    detail: "The selected text already matches the transcript. Clipboard was left unchanged."
                )
            }
            expected = computed
        } else {
            expected = nil
        }

        // Primary path: direct AX selected-text replacement when target identity and range are verified.
        var reason = "This field does not support direct insertion."
        /// Set only after the field and its caret were verified twice.
        var typingStart: UTF16Selection?
        if let directBlock = directInsertBlockReason(initial, target: target) {
            reason = directBlock
        } else {
            let axAttempt: DirectWriteAttempt
            if env.isCancelled() {
                axAttempt = .failedBeforeWrite(reason: "Dictation cancelled.")
            } else if initial.ignoresSelectedTextWrites {
                axAttempt = .unsupportedBeforeWrite(reason: "This web field does not support direct text insertion.")
            } else {
                axAttempt = env.writeSelectedText(request.text)
            }
            switch axAttempt {
            case .succeeded:
                return verifyAfterDirectWrite(
                    method: .axSelectedText,
                    baseline: baseline,
                    expected: expected,
                    request: request,
                    appName: appName,
                    env: env
                )
            case .failedBeforeWrite(let reason):
                return fallbackBeforeWrite(
                    text: request.text,
                    appName: appName,
                    policy: request.clipboardPolicy,
                    expectedClipboardChangeCount: request.initialClipboardChangeCount,
                    reason: reason,
                    env: env
                )
            case .uncertainAfterAttempt(let reason, let mayBePartial):
                return DirectDeliveryResult(
                    outcome: .unconfirmed,
                    insertionStatus: .unconfirmed,
                    insertionMethod: .axSelectedText,
                    clipboardStatus: .notRequested,
                    draftMayBePartial: mayBePartial,
                    recoverableDraftAvailable: true,
                    manualPasteRequired: false,
                    targetAppName: appName,
                    headline: "Check the field",
                    detail: "\(reason) Check the field before retrying; Afterquill did not retry or copy automatically."
                )
            case .unsupportedBeforeWrite(let unsupported):
                reason = unsupported
                // Re-verify the target is still valid before trying another method.
                let recheck = env.inspectLiveField()
                if let recheckBlock = hardSafetyBlockReason(recheck, target: target)
                    ?? directInsertBlockReason(recheck, target: target) {
                    return fallbackBeforeWrite(
                        text: request.text,
                        appName: appName,
                        policy: request.clipboardPolicy,
                        expectedClipboardChangeCount: request.initialClipboardChangeCount,
                        reason: recheckBlock,
                        env: env
                    )
                }

                typingStart = recheck.currentRange
            }
        }

        // One paste is faster and safer than typing in chunks where Accessibility updates lag.
        if request.clipboardPolicy != .neverTouch {
            if let pasteBlock = pasteBlockReason(initial, target: target, request: request) {
                return fallbackBeforeWrite(
                    text: request.text,
                    appName: appName,
                    policy: request.clipboardPolicy,
                    expectedClipboardChangeCount: request.initialClipboardChangeCount,
                    reason: pasteBlock,
                    env: env
                )
            }
            let canReadBack = expected != nil
                && initial.elementTokenMatch == .same
                && initial.rangeMatch == .same
            switch pasteOnce(
                request: request,
                target: target,
                expected: canReadBack ? expected : nil,
                appName: appName,
                env: env
            ) {
            case .finished(let result):
                return result
            case .clipboardUnavailable(let why):
                if let why { reason = why }
            }
        }

        // A group may expose a writable selection without AXEditable. Only probe
        // this fallback after paste was unavailable, so a transient setter read
        // cannot prevent normal Command-V. Require the same verified caret twice.
        func verifiedWebGroup(_ field: LiveFieldCheck) -> Bool {
            !request.secureInputActive && field.role == "AXGroup" && field.isEditable == nil
                && field.ignoresSelectedTextWrites && field.selectedTextSettable
                && field.hasFocusedElement && field.isEnabled != false
                && field.elementTokenMatch == .same && field.rangeMatch == .same
                && hardSafetyBlockReason(field, target: target) == nil
        }
        if typingStart == nil, verifiedWebGroup(initial), let start = initial.currentRange {
            let live = env.inspectLiveField()
            if verifiedWebGroup(live), live.currentRange == start { typingStart = start }
        }
        if baseline == nil || expected != nil, let typingStart, let typed = typeText(
            from: typingStart,
            request: request,
            target: target,
            baseline: baseline,
            expected: expected,
            appName: appName,
            reason: &reason,
            env: env
        ) {
            return typed
        }

        return fallbackBeforeWrite(
            text: request.text,
            appName: appName,
            policy: request.clipboardPolicy,
            expectedClipboardChangeCount: request.initialClipboardChangeCount,
            reason: reason,
            env: env
        )
    }

    // MARK: - Paste

    private enum PasteAttempt {
        case finished(DirectDeliveryResult)
        /// Nothing was written or sent. The reason is nil when the final fallback explains it.
        case clipboardUnavailable(reason: String?)
    }

    /// Writes the clipboard once and posts one Command-V, without waiting for the text to appear.
    private static func pasteOnce(
        request: DirectDeliveryRequest,
        target: DirectTargetSnapshot,
        expected: String?,
        appName: String?,
        env: DirectDeliveryEnvironment
    ) -> PasteAttempt {
        let borrowed: (lease: ClipboardLease, token: ClipboardLease.Token)?
        let changeCount: Int

        /// Every stop after the clipboard write goes through here, so a borrowed one is always returned.
        func stop(_ reason: String?) -> PasteAttempt {
            let returned = borrowed.map { $0.lease.abort($0.token) }
            let kept = borrowed == nil && env.clipboardHasText(changeCount)
            let lost = !(returned ?? kept)
            let advice: String
            if lost {
                advice = "Another app changed your clipboard before paste, so Afterquill kept that clipboard and did not paste. Copy manually from Dictation or Review."
            } else if kept {
                advice = "Your text remains on the clipboard."
            } else {
                advice = "Your clipboard was put back; copy manually from Dictation or Review."
            }
            return .finished(DirectDeliveryResult(
                outcome: kept ? .copied : .manualOnly,
                insertionStatus: .notAttempted,
                insertionMethod: .none,
                clipboardStatus: lost ? .overwrittenByUser : (kept ? .written : .notRequested),
                draftMayBePartial: false,
                recoverableDraftAvailable: true,
                manualPasteRequired: true,
                targetAppName: appName,
                headline: lost
                    ? "Paste cancelled — clipboard changed"
                    : (kept ? "Copied — press ⌘V to paste" : "Not inserted — ready to copy"),
                detail: [reason, advice].compactMap { $0 }.joined(separator: " ")
            ))
        }

        func couldNotWrite() -> PasteAttempt {
            .finished(DirectDeliveryResult(
                outcome: .manualOnly,
                insertionStatus: .notAttempted,
                insertionMethod: .none,
                clipboardStatus: .failed,
                draftMayBePartial: false,
                recoverableDraftAvailable: true,
                manualPasteRequired: true,
                targetAppName: appName,
                headline: "Could not write to clipboard",
                detail: "Clipboard write failed. Afterquill did not paste or retry automatically; copy manually from Dictation or Review."
            ))
        }

        switch request.clipboardPolicy {
        case .neverTouch:
            return .clipboardUnavailable(reason: nil)
        case .keep:
            borrowed = nil
            switch writeClipboardIfUnchanged(
                text: request.text,
                expectedChangeCount: request.initialClipboardChangeCount,
                env: env
            ) {
            case .preservedBeforeWrite:
                return .clipboardUnavailable(reason: nil)
            case .failed:
                return couldNotWrite()
            case .written(let count), .overwrittenAfterWrite(let count):
                changeCount = count
            }
        case .restore:
            guard let lease = env.clipboardLease else {
                return .clipboardUnavailable(reason: "Afterquill could not use the clipboard to paste.")
            }
            guard !env.isCancelled() else {
                return .clipboardUnavailable(reason: "Dictation cancelled.")
            }
            switch lease.acquire(request.text) {
            case .acquired(let token):
                borrowed = (lease, token)
                changeCount = token.changeCount
                env.onEvent?(.clipboardWrite)
            case .unavailable(let why):
                return .clipboardUnavailable(reason: snapshotReason(why))
            case .writeFailed:
                return couldNotWrite()
            }
        }

        // Never paste a newer user copy into the field.
        guard env.clipboardHasText(changeCount) else { return stop(nil) }
        env.sleep(request.commandVSettleSeconds)
        guard env.clipboardHasText(changeCount) else { return stop(nil) }

        let prePaste = env.inspectLiveField()
        if let block = hardSafetyBlockReason(prePaste, target: target)
            ?? pasteBlockReason(prePaste, target: target, request: request) {
            return stop(block)
        }
        // The inspection takes time, so check ownership again directly before Command-V.
        guard env.clipboardHasText(changeCount) else { return stop(nil) }
        guard !env.isCancelled() else { return stop("Dictation cancelled.") }

        let couldNotPost = "macOS could not create the ⌘V key press."
        if let borrowed {
            switch borrowed.lease.dispatchPaste(borrowed.token, canReadBack: expected != nil, post: env.postCommandV) {
            case .sent:
                break
            case .notOwned:
                return stop(nil)
            case .postFailed:
                return stop(couldNotPost)
            }
        } else {
            guard env.postCommandV() else { return stop(couldNotPost) }
        }
        env.onEvent?(.pasteDispatch)
        if let borrowed, let expected { env.confirmPasteInBackground?(expected, borrowed.token) }
        let ifMissing = "If text is missing, copy it from Dictation."
        let clipboardStatus: ClipboardWriteStatus = borrowed != nil
            ? .temporary
            : (env.clipboardHasText(changeCount) ? .written : .overwrittenByUser)
        return .finished(DirectDeliveryResult(
            outcome: .unconfirmed,
            insertionStatus: .unconfirmed,
            insertionMethod: .commandV,
            clipboardStatus: clipboardStatus,
            draftMayBePartial: false,
            recoverableDraftAvailable: true,
            manualPasteRequired: false,
            targetAppName: appName,
            headline: appName.map { "Sent paste to \($0)" } ?? "Sent paste",
            detail: clipboardStatus == .written
                ? "Transcript remains on your clipboard. \(ifMissing)"
                : ifMissing
        ))
    }

    private static func snapshotReason(_ reason: ClipboardSnapshotUnavailableReason) -> String {
        switch reason {
        case .concealed:
            return "Your clipboard holds private or temporary content that Afterquill does not read, so it did not paste."
        case .remote:
            return "Afterquill preserved your Universal Clipboard and could not safely type into this field."
        case .filePromise, .incomplete, .tooSlow, .changedDuringRead, .closed:
            return "Afterquill could not save your current clipboard, so it did not paste."
        case .tooLarge:
            return "Your clipboard is too large to save and put back, so Afterquill did not paste."
        case .denied:
            return "macOS does not let Afterquill read the clipboard, so it could not save it and did not paste. You can allow this in System Settings › Privacy & Security."
        }
    }

    // MARK: - Typing

    /// Types text in verified chunks. Returns nil, with `reason` updated, when nothing was typed.
    private static func typeText(
        from startSelection: UTF16Selection,
        request: DirectDeliveryRequest,
        target: DirectTargetSnapshot,
        baseline: String?,
        expected: String?,
        appName: String?,
        reason: inout String,
        env: DirectDeliveryEnvironment
    ) -> DirectDeliveryResult? {
        guard let chunks = unicodeChunks(
            for: request.text,
            maxTotalUTF16: request.unicodeMaxUTF16Length,
            maxChunkUTF16: request.unicodeChunkMaxUTF16
        ) else {
            if request.clipboardPolicy == .neverTouch {
                reason = "This transcript cannot be typed safely into this field."
            }
            return nil
        }
        var sentAny = false
        var cumulativeUTF16 = 0
        var fallbackReason: String?
        var previousSelection = startSelection
        for (index, chunk) in chunks.enumerated() {
            let expectedSelection: UTF16Selection
            if index == 0 {
                expectedSelection = startSelection
            } else {
                let (nextLoc, overflow) = startSelection.location.addingReportingOverflow(cumulativeUTF16)
                guard !overflow else {
                    return DirectDeliveryResult(
                        outcome: .unconfirmed,
                        insertionStatus: .unconfirmed,
                        insertionMethod: .unicodeKeyboard,
                        clipboardStatus: .notRequested,
                        draftMayBePartial: true,
                        recoverableDraftAvailable: true,
                        manualPasteRequired: false,
                        targetAppName: appName,
                        headline: "Check the field",
                        detail: "Caret offset could not be verified during insertion. Only part of the transcript may have been typed; check the field before retrying."
                    )
                }
                expectedSelection = UTF16Selection(location: nextLoc, length: 0)
                // Wait only while the caret is still where the last chunk started.
                // Anywhere else is either the expected position or a reason to stop.
                var stepCheck = env.inspectLiveField()
                var pollsLeft = max(0, request.typingPollAttempts)
                while pollsLeft > 0,
                      !env.isCancelled(),
                      stepCheck.currentRange == previousSelection,
                      midStreamFocusBlockReason(stepCheck, target: target) == nil {
                    env.sleep(request.pollIntervalSeconds)
                    stepCheck = env.inspectLiveField()
                    pollsLeft -= 1
                }
                if let stepBlock = midStreamFocusBlockReason(stepCheck, target: target) {
                    return DirectDeliveryResult(
                        outcome: .unconfirmed,
                        insertionStatus: .unconfirmed,
                        insertionMethod: .unicodeKeyboard,
                        clipboardStatus: .notRequested,
                        draftMayBePartial: true,
                        recoverableDraftAvailable: true,
                        manualPasteRequired: false,
                        targetAppName: appName,
                        headline: "Check the field",
                        detail: "\(stepBlock) Only part of the transcript may have been typed; check the field before retrying."
                    )
                }
                guard let actualRange = stepCheck.currentRange else {
                    return DirectDeliveryResult(
                        outcome: .unconfirmed,
                        insertionStatus: .unconfirmed,
                        insertionMethod: .unicodeKeyboard,
                        clipboardStatus: .notRequested,
                        draftMayBePartial: true,
                        recoverableDraftAvailable: true,
                        manualPasteRequired: false,
                        targetAppName: appName,
                        headline: "Check the field",
                        detail: "Afterquill could not verify caret progress during insertion. Only part of the transcript may have been typed; check the field before retrying."
                    )
                }
                guard actualRange == expectedSelection else {
                    let detail = actualRange == previousSelection
                        ? "The cursor did not advance as expected during insertion. Only part of the transcript may have been typed; check the field before retrying."
                        : "The cursor moved during insertion. Only part of the transcript may have been typed; check the field before retrying."
                    return DirectDeliveryResult(
                        outcome: .unconfirmed,
                        insertionStatus: .unconfirmed,
                        insertionMethod: .unicodeKeyboard,
                        clipboardStatus: .notRequested,
                        draftMayBePartial: true,
                        recoverableDraftAvailable: true,
                        manualPasteRequired: false,
                        targetAppName: appName,
                        headline: "Check the field",
                        detail: detail
                    )
                }
            }

            let attempt: DirectWriteAttempt = env.isCancelled() ? .failedBeforeWrite(reason: "Dictation cancelled.") : env.writeUnicodeChunk(chunk, expectedSelection)
            switch attempt {
            case .succeeded:
                sentAny = true
                previousSelection = expectedSelection
                cumulativeUTF16 += chunk.utf16.count
            case .uncertainAfterAttempt(let reason, let mayBePartial):
                return DirectDeliveryResult(
                    outcome: .unconfirmed,
                    insertionStatus: .unconfirmed,
                    insertionMethod: .unicodeKeyboard,
                    clipboardStatus: .notRequested,
                    draftMayBePartial: sentAny || mayBePartial,
                    recoverableDraftAvailable: true,
                    manualPasteRequired: false,
                    targetAppName: appName,
                    headline: "Check the field",
                    detail: "\(reason) Check the field before retrying; Afterquill did not retry or copy automatically."
                )
            case .failedBeforeWrite(let chunkReason):
                if sentAny {
                    return DirectDeliveryResult(
                        outcome: .unconfirmed,
                        insertionStatus: .unconfirmed,
                        insertionMethod: .unicodeKeyboard,
                        clipboardStatus: .notRequested,
                        draftMayBePartial: true,
                        recoverableDraftAvailable: true,
                        manualPasteRequired: false,
                        targetAppName: appName,
                        headline: "Check the field",
                        detail: "Insertion stopped partway through. Check the field before retrying; Afterquill did not retry or copy automatically."
                    )
                }
                return fallbackBeforeWrite(
                    text: request.text,
                    appName: appName,
                    policy: request.clipboardPolicy,
                    expectedClipboardChangeCount: request.initialClipboardChangeCount,
                    reason: chunkReason,
                    env: env
                )
            case .unsupportedBeforeWrite(let chunkReason):
                if sentAny {
                    return DirectDeliveryResult(
                        outcome: .unconfirmed,
                        insertionStatus: .unconfirmed,
                        insertionMethod: .unicodeKeyboard,
                        clipboardStatus: .notRequested,
                        draftMayBePartial: true,
                        recoverableDraftAvailable: true,
                        manualPasteRequired: false,
                        targetAppName: appName,
                        headline: "Check the field",
                        detail: "Insertion stopped partway through. Check the field before retrying; Afterquill did not retry or copy automatically."
                    )
                }
                fallbackReason = chunkReason
            }
            if fallbackReason != nil { break }
        }

        if sentAny {
            return verifyAfterDirectWrite(
                method: .unicodeKeyboard,
                baseline: baseline,
                expected: expected,
                typedAt: startSelection,
                request: request,
                appName: appName,
                env: env
            )
        }
        if let fallbackReason { reason = fallbackReason }
        return nil
    }

    // MARK: - Validation helpers

    private static func hardSafetyBlockReason(
        _ check: LiveFieldCheck,
        target: DirectTargetSnapshot
    ) -> String? {
        if check.isSecure {
            return "Secure field detected. Afterquill never auto-inserts into password fields."
        }
        if !check.accessibilityTrusted {
            return "Accessibility is off. Enable it in Settings to insert automatically."
        }
        if check.frontmostPid != target.pid {
            return "Active app changed before insertion."
        }
        if let expectedBundle = target.bundleId, check.frontmostBundleId != expectedBundle {
            return "Active app changed before insertion."
        }
        if check.windowMatch == .different {
            return "Active window changed before insertion."
        }
        if check.elementTokenMatch == .different {
            return "Cursor moved to a different field."
        }
        if check.rangeMatch == .different {
            return "Caret position changed before insertion."
        }
        return nil
    }

    private static func directInsertBlockReason(
        _ check: LiveFieldCheck,
        target: DirectTargetSnapshot
    ) -> String? {
        if let hard = hardSafetyBlockReason(check, target: target) {
            return hard
        }
        if !check.hasFocusedElement {
            return check.accessibilityTimedOut
                ? "The app did not answer Accessibility in time."
                : "No editable field is focused."
        }
        if check.isEnabled == false {
            return "The target field is disabled."
        }
        if check.isEditable == false {
            return "The target field is not editable."
        }
        if !isRoleEditable(check.role, isEditable: check.isEditable) {
            return "The focused control does not advertise an editable text role."
        }
        if check.elementTokenMatch != .same {
            return "Afterquill could not verify the original field."
        }
        if check.rangeMatch != .same {
            return "Afterquill could not verify the original selection."
        }
        return nil
    }

    /// Lighter check between consecutive Unicode chunks: caret naturally advances, so `rangeMatch`
    /// is intentionally omitted while identity, bundle, trust, non-secure, enabled, and editable remain enforced.
    private static func midStreamFocusBlockReason(
        _ check: LiveFieldCheck,
        target: DirectTargetSnapshot
    ) -> String? {
        if check.isSecure { return "Focus moved into a secure field." }
        if !check.accessibilityTrusted { return "Accessibility permission was turned off." }
        if check.frontmostPid != target.pid { return "Active app changed during insertion." }
        if let expectedBundle = target.bundleId, check.frontmostBundleId != expectedBundle {
            return "Active app changed during insertion."
        }
        if !check.hasFocusedElement || check.elementTokenMatch != .same {
            return "Focus moved to a different field during insertion."
        }
        if check.isEnabled == false || check.isEditable == false {
            return "The field stopped accepting edits during insertion."
        }
        return nil
    }

    /// Reason a paste must not be sent, or nil. A field that was never readable is allowed, because
    /// Electron apps and some browsers expose nothing until their Accessibility tree is built.
    private static func pasteBlockReason(
        _ check: LiveFieldCheck,
        target: DirectTargetSnapshot,
        request: DirectDeliveryRequest
    ) -> String? {
        if check.isEnabled == false { return "The target field is disabled." }
        if check.isEditable == false { return "The target field is not editable." }
        if let role = check.role, nonTextRoles.contains(role), check.isEditable != true, !check.ignoresSelectedTextWrites {
            return "The focused control does not take text."
        }
        // Electron's window/page or any non-editable non-web element says too little about whether
        // a password field holds focus.
        if !check.hasFocusedElement || !(isRoleEditable(check.role, isEditable: check.isEditable) || check.ignoresSelectedTextWrites) {
            if request.secureInputActive {
                return "Secure keyboard entry is on, so a password field may be focused."
            }
            if isPasswordManager(target.bundleId) {
                return "Afterquill never pastes into a password manager without a readable field."
            }
        }
        // If a field or caret was identified at capture and then lost, refuse to guess.
        if target.hadElement && check.elementTokenMatch == .unreadable {
            return check.accessibilityTimedOut
                ? "The app did not answer Accessibility in time."
                : "Afterquill could not verify the original field."
        }
        if target.hadSelectedRange && check.rangeMatch == .unreadable {
            return "Afterquill could not verify the original selection."
        }
        return nil
    }

    // MARK: - Verification and result helpers

    private enum ReadbackOutcome {
        case matched
        case unexpectedMutation
        case notConfirmed
    }

    /// `typed` describes text sent in chunks, whose partial progress may be read back on the way.
    private static func pollReadback(
        baseline: String,
        expected: String,
        typed: (text: String, selection: UTF16Selection)? = nil,
        attempts: Int,
        interval: TimeInterval,
        env: DirectDeliveryEnvironment
    ) -> ReadbackOutcome {
        var partlyTyped = false
        for poll in 0...max(0, attempts) {
            // Check once before sleeping so fast AX writes confirm without added latency.
            if poll > 0 { env.sleep(interval) }
            guard let after = env.readValue() else { continue }
            if after == expected { return .matched }
            if after == baseline { continue }
            guard let typed, isPartlyTyped(after, typed: typed, baseline: baseline) else {
                return .unexpectedMutation
            }
            partlyTyped = true
        }
        return partlyTyped ? .unexpectedMutation : .notConfirmed
    }

    /// True when `value` is the baseline with only the start of the typed text over the selection.
    private static func isPartlyTyped(
        _ value: String,
        typed: (text: String, selection: UTF16Selection),
        baseline: String
    ) -> Bool {
        let value = Array(value.utf16)
        let baseline = Array(baseline.utf16)
        let text = Array(typed.text.utf16)
        let start = typed.selection.location
        let typedCount = value.count - (baseline.count - typed.selection.length)
        guard typedCount > 0, typedCount < text.count else { return false }
        return value[..<start] == baseline[..<start]
            && value[start..<(start + typedCount)] == text[..<typedCount]
            && value[(start + typedCount)...] == baseline[(start + typed.selection.length)...]
    }

    private static func verifyAfterDirectWrite(
        method: InsertionMethod,
        baseline: String?,
        expected: String?,
        typedAt typedSelection: UTF16Selection? = nil,
        request: DirectDeliveryRequest,
        appName: String?,
        env: DirectDeliveryEnvironment
    ) -> DirectDeliveryResult {
        guard let baseline, let expected else {
            return DirectDeliveryResult(
                outcome: .unconfirmed,
                insertionStatus: .unconfirmed,
                insertionMethod: method,
                clipboardStatus: .notRequested,
                draftMayBePartial: false,
                recoverableDraftAvailable: true,
                manualPasteRequired: false,
                targetAppName: appName,
                headline: appName.map { "Sent to \($0)" } ?? "Sent text",
                detail: "Check the field before retrying. Afterquill could not read back this field and did not retry or copy automatically."
            )
        }

        switch pollReadback(
            baseline: baseline,
            expected: expected,
            typed: typedSelection.map { (text: request.text, selection: $0) },
            attempts: typedSelection == nil ? request.pollAttempts : request.typingPollAttempts,
            interval: request.pollIntervalSeconds,
            env: env
        ) {
        case .matched:
            return finishConfirmedDirectInsertion(
                method: method,
                request: request,
                appName: appName,
                env: env
            )
        case .unexpectedMutation:
            return DirectDeliveryResult(
                outcome: .unconfirmed,
                insertionStatus: .unconfirmed,
                insertionMethod: method,
                clipboardStatus: .notRequested,
                draftMayBePartial: true,
                recoverableDraftAvailable: true,
                manualPasteRequired: false,
                targetAppName: appName,
                headline: "Check the field",
                detail: "The field changed unexpectedly during insertion. Check the field before retrying; Afterquill did not retry or copy automatically."
            )
        case .notConfirmed:
            return DirectDeliveryResult(
                outcome: .unconfirmed,
                insertionStatus: .unconfirmed,
                insertionMethod: method,
                clipboardStatus: .notRequested,
                draftMayBePartial: false,
                recoverableDraftAvailable: true,
                manualPasteRequired: false,
                targetAppName: appName,
                headline: "Insertion not confirmed",
                detail: "Check the field before retrying. Afterquill did not retry so your text won't be duplicated."
            )
        }
    }

    private static func finishConfirmedDirectInsertion(
        method: InsertionMethod,
        request: DirectDeliveryRequest,
        appName: String?,
        env: DirectDeliveryEnvironment
    ) -> DirectDeliveryResult {
        guard request.clipboardPolicy == .keep else {
            return DirectDeliveryResult(
                outcome: .inserted,
                insertionStatus: .confirmed,
                insertionMethod: method,
                clipboardStatus: .notRequested,
                draftMayBePartial: false,
                recoverableDraftAvailable: true,
                manualPasteRequired: false,
                targetAppName: appName,
                headline: appName.map { "Inserted in \($0)" } ?? "Inserted at cursor",
                detail: "Clipboard was left unchanged."
            )
        }

        // Insertion succeeded; write the clipboard at most once if unchanged since capture,
        // and never re-insert if copying fails or a newer user copy must be preserved.
        switch writeClipboardIfUnchanged(
            text: request.text,
            expectedChangeCount: request.initialClipboardChangeCount,
            env: env
        ) {
        case .preservedBeforeWrite:
            return DirectDeliveryResult(
                outcome: .inserted,
                insertionStatus: .confirmed,
                insertionMethod: method,
                clipboardStatus: .overwrittenByUser,
                draftMayBePartial: false,
                recoverableDraftAvailable: true,
                manualPasteRequired: false,
                targetAppName: appName,
                headline: appName.map { "Inserted in \($0)" } ?? "Inserted at cursor",
                detail: "Your clipboard changed during dictation, so Afterquill kept your newer copy."
            )
        case .failed:
            return DirectDeliveryResult(
                outcome: .inserted,
                insertionStatus: .confirmed,
                insertionMethod: method,
                clipboardStatus: .failed,
                draftMayBePartial: false,
                recoverableDraftAvailable: true,
                manualPasteRequired: false,
                targetAppName: appName,
                headline: appName.map { "Inserted in \($0) — could not copy" } ?? "Inserted — could not copy",
                detail: "The text was inserted, but copying it to your clipboard failed. Afterquill did not insert again or retry the copy."
            )
        case .overwrittenAfterWrite:
            return DirectDeliveryResult(
                outcome: .inserted,
                insertionStatus: .confirmed,
                insertionMethod: method,
                clipboardStatus: .overwrittenByUser,
                draftMayBePartial: false,
                recoverableDraftAvailable: true,
                manualPasteRequired: false,
                targetAppName: appName,
                headline: appName.map { "Inserted in \($0)" } ?? "Inserted at cursor",
                detail: "Inserted, and another app changed your clipboard afterwards. Your newer clipboard was kept."
            )
        case .written:
            return DirectDeliveryResult(
                outcome: .inserted,
                insertionStatus: .confirmed,
                insertionMethod: method,
                clipboardStatus: .written,
                draftMayBePartial: false,
                recoverableDraftAvailable: true,
                manualPasteRequired: false,
                targetAppName: appName,
                headline: appName.map { "Inserted in \($0)" } ?? "Inserted at cursor",
                detail: "Transcript was also copied to your clipboard."
            )
        }
    }

    private enum ClipboardAutoWriteOutcome {
        case written(changeCount: Int)
        case preservedBeforeWrite
        case overwrittenAfterWrite(changeCount: Int)
        case failed
    }

    /// Guards every automatic clipboard write against newer user copies made since capture
    /// (e.g., during transcription) and immediately after the single write.
    private static func writeClipboardIfUnchanged(
        text: String,
        expectedChangeCount: Int?,
        env: DirectDeliveryEnvironment
    ) -> ClipboardAutoWriteOutcome {
        if let expectedChangeCount {
            // Restoring after an earlier dictation is Afterquill's own change, not a user copy.
            let unchanged = env.clipboardLease?.isUnchangedByOthers(since: expectedChangeCount)
                ?? (env.currentClipboardChangeCount() == expectedChangeCount)
            guard unchanged else { return .preservedBeforeWrite }
        }
        guard !env.isCancelled() else { return .failed }
        let (ok, changeCount) = env.copyTextOnce(text)
        guard ok else { return .failed }
        env.clipboardLease?.recordOwnWrite(changeCount)
        env.onEvent?(.clipboardWrite)
        return env.clipboardHasText(changeCount)
            ? .written(changeCount: changeCount)
            : .overwrittenAfterWrite(changeCount: changeCount)
    }

    private static func fallbackBeforeWrite(
        text: String,
        appName: String?,
        policy: ClipboardPolicy,
        expectedClipboardChangeCount: Int?,
        reason: String,
        env: DirectDeliveryEnvironment
    ) -> DirectDeliveryResult {
        guard policy == .keep else {
            return DirectDeliveryResult(
                outcome: .manualOnly,
                insertionStatus: .notAttempted,
                insertionMethod: .none,
                clipboardStatus: .notRequested,
                draftMayBePartial: false,
                recoverableDraftAvailable: true,
                manualPasteRequired: true,
                targetAppName: appName,
                headline: "Not inserted — ready to copy",
                detail: "\(reason) Clipboard was left unchanged; copy manually from Dictation or Review."
            )
        }

        switch writeClipboardIfUnchanged(
            text: text,
            expectedChangeCount: expectedClipboardChangeCount,
            env: env
        ) {
        case .preservedBeforeWrite:
            return DirectDeliveryResult(
                outcome: .manualOnly,
                insertionStatus: .notAttempted,
                insertionMethod: .none,
                clipboardStatus: .overwrittenByUser,
                draftMayBePartial: false,
                recoverableDraftAvailable: true,
                manualPasteRequired: true,
                targetAppName: appName,
                headline: "Not inserted — clipboard changed",
                detail: "\(reason) Your clipboard changed during dictation, so Afterquill kept your newer copy. Copy manually from Dictation or Review."
            )
        case .failed:
            return DirectDeliveryResult(
                outcome: .manualOnly,
                insertionStatus: .notAttempted,
                insertionMethod: .none,
                clipboardStatus: .failed,
                draftMayBePartial: false,
                recoverableDraftAvailable: true,
                manualPasteRequired: true,
                targetAppName: appName,
                headline: "Could not copy transcript",
                detail: "Clipboard write failed. Afterquill did not retry automatically; copy manually from Dictation or Review."
            )
        case .overwrittenAfterWrite:
            return DirectDeliveryResult(
                outcome: .manualOnly,
                insertionStatus: .notAttempted,
                insertionMethod: .none,
                clipboardStatus: .overwrittenByUser,
                draftMayBePartial: false,
                recoverableDraftAvailable: true,
                manualPasteRequired: true,
                targetAppName: appName,
                headline: "Not inserted — clipboard changed",
                detail: "\(reason) Another app changed your clipboard; copy manually from Dictation or Review."
            )
        case .written:
            return DirectDeliveryResult(
                outcome: .copied,
                insertionStatus: .notAttempted,
                insertionMethod: .none,
                clipboardStatus: .written,
                draftMayBePartial: false,
                recoverableDraftAvailable: true,
                manualPasteRequired: true,
                targetAppName: appName,
                headline: "Copied — press ⌘V to paste",
                detail: "\(reason) Press ⌘V to paste."
            )
        }
    }
}
