import Foundation

/// Portable, AppKit-free direct insertion and optional clipboard delivery engine.
///
/// Separation of concerns:
/// - `insertionStatus` reports whether text landed in the target field (and via `insertionMethod`).
/// - `clipboardStatus` reports whether Afterquill wrote to the general pasteboard.
/// - History persistence is intentionally NOT represented here; `AppState` owns history separately.
///
/// Safety rules:
/// - When `copyToClipboard` is `false`, the pasteboard is NEVER written (not even temporarily) and
///   Command-V is NEVER dispatched.
/// - When `copyToClipboard` is `true`, the pasteboard is written AT MOST ONCE. A failed copy never
///   repeats insertion, and a newer user copy is never overwritten or restored over.
/// - Direct AX selected-text replacement is preferred. Unicode keyboard input is tried ONLY when
///   AX replacement is demonstrably unsupported BEFORE writing and the same editable target is still
///   valid. Any uncertain or partial write stops immediately without retry, Command-V, or auto-copy.
/// - Chromium web content (browsers and Electron) reports success for AX selected-text writes it
///   never applies, so that write is skipped for those fields. With copying on they get one
///   verified Command-V instead of chunked typing; with copying off, only text that is safe to type
///   is inserted.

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
    var copyToClipboard: Bool
    /// Pasteboard `changeCount` captured when dictation started (or before delivery).
    /// When set, any automatic clipboard write is skipped if the clipboard changed since capture.
    var initialClipboardChangeCount: Int? = nil
    var unicodeMaxUTF16Length: Int = DirectDeliveryEngine.defaultUnicodeMaxUTF16Length
    var unicodeChunkMaxUTF16: Int = DirectDeliveryEngine.defaultUnicodeChunkMaxUTF16
    var pollAttempts: Int = 12
    var pollIntervalSeconds: TimeInterval = 0.025
    /// Polls allowed for typed text to show up in Accessibility. Chromium batches those updates
    /// (150 ms or more), and giving up early would leave a partly typed transcript.
    var typingPollAttempts: Int = 40
    var commandVSettleSeconds: TimeInterval = 0.03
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
    var postCommandV: () -> Void
    var sleep: (_ seconds: TimeInterval) -> Void
    var onEvent: ((DirectDeliveryEvent) -> Void)?
}

enum DirectDeliveryEngine {
    static let defaultUnicodeMaxUTF16Length = 200
    static let defaultUnicodeChunkMaxUTF16 = 16
    static let allowedRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox"]
    static let editableContainerRoles: Set<String> = ["AXGroup", "AXWebArea"]

    /// Chromium web nodes expose both markers; Chrome's native text fields expose only
    /// `ChromeAXNodeId` and do support direct AX selected-text replacement. This assumes Chromium's
    /// `kAccessibilityTreeForViews` stays off; if enabled, native fields could expose both markers.
    static func isChromiumWebContent(hasChromeAXNodeId: Bool, hasStartTextMarker: Bool) -> Bool {
        hasChromeAXNodeId && hasStartTextMarker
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
                copyToClipboard: request.copyToClipboard,
                expectedClipboardChangeCount: request.initialClipboardChangeCount,
                reason: "Automatic insertion was skipped.",
                env: env
            )
        }

        guard let target = request.target else {
            return fallbackBeforeWrite(
                text: request.text,
                appName: appName,
                copyToClipboard: request.copyToClipboard,
                expectedClipboardChangeCount: request.initialClipboardChangeCount,
                reason: "No target field was captured.",
                env: env
            )
        }

        if target.isSelfApp {
            return fallbackBeforeWrite(
                text: request.text,
                appName: appName,
                copyToClipboard: request.copyToClipboard,
                expectedClipboardChangeCount: request.initialClipboardChangeCount,
                reason: "Started inside Afterquill. Switch to your destination app to insert.",
                env: env
            )
        }

        if target.isSecure {
            return fallbackBeforeWrite(
                text: request.text,
                appName: appName,
                copyToClipboard: request.copyToClipboard,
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
                copyToClipboard: request.copyToClipboard,
                expectedClipboardChangeCount: request.initialClipboardChangeCount,
                reason: hardBlock,
                env: env
            )
        }

        // Compute expected text when baseline and range are readable (never on secure fields).
        let baseline = initial.isSecure ? nil : initial.baselineText
        let expected: String?
        if let baseline, let range = initial.currentRange {
            guard let computed = env.expectedText(baseline, range, request.text) else {
                return fallbackBeforeWrite(
                    text: request.text,
                    appName: appName,
                    copyToClipboard: request.copyToClipboard,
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
        var directUnsupportedReason: String?
        if let directBlock = directInsertBlockReason(initial, target: target) {
            directUnsupportedReason = directBlock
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
                    copyToClipboard: request.copyToClipboard,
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
            case .unsupportedBeforeWrite(let reason):
                directUnsupportedReason = reason
                // Re-verify the target is still valid before trying Unicode keyboard input.
                let recheck = env.inspectLiveField()
                if let recheckBlock = hardSafetyBlockReason(recheck, target: target)
                    ?? directInsertBlockReason(recheck, target: target) {
                    return fallbackBeforeWrite(
                        text: request.text,
                        appName: appName,
                        copyToClipboard: request.copyToClipboard,
                        expectedClipboardChangeCount: request.initialClipboardChangeCount,
                        reason: recheckBlock,
                        env: env
                    )
                }

                // One paste is safer than typing in chunks where Accessibility updates lag. Keep
                // typing if the user copied something newer, because pasting would then be refused.
                let prefersPaste = initial.ignoresSelectedTextWrites
                    && request.copyToClipboard
                    && (request.initialClipboardChangeCount.map { $0 == env.currentClipboardChangeCount() } ?? true)

                if !prefersPaste,
                   let startSelection = recheck.currentRange,
                   let chunks = unicodeChunks(
                       for: request.text,
                       maxTotalUTF16: request.unicodeMaxUTF16Length,
                       maxChunkUTF16: request.unicodeChunkMaxUTF16
                   ) {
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
                                copyToClipboard: request.copyToClipboard,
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
                    if let fallbackReason {
                        directUnsupportedReason = fallbackReason
                    }
                } else if initial.ignoresSelectedTextWrites, !request.copyToClipboard {
                    directUnsupportedReason = "This transcript cannot be typed safely into this web field. Turn on “Copy dictation to clipboard” to let Afterquill paste it."
                }
            }
        }

        // Neither AX direct nor Unicode typing wrote anything.
        let reason = directUnsupportedReason ?? "This field does not support direct insertion."
        guard request.copyToClipboard else {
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

        // Copying is explicitly ON: ensure we only post Command-V when the target was not
        // previously readable-and-lost, is still non-secure, enabled, editable, and unchanged.
        if !canUseCommandVFallback(initial, target: target) {
            return fallbackBeforeWrite(
                text: request.text,
                appName: appName,
                copyToClipboard: true,
                expectedClipboardChangeCount: request.initialClipboardChangeCount,
                reason: reason,
                env: env
            )
        }

        // Single clipboard write before Command-V; never overwrite a newer user copy, never retry,
        // and never restore over another app's write.
        let clipAttempt = writeClipboardIfUnchanged(
            text: request.text,
            expectedChangeCount: request.initialClipboardChangeCount,
            env: env
        )
        let changeCount: Int
        switch clipAttempt {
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
                detail: "Your clipboard changed during dictation, so Afterquill kept your newer copy and did not paste. Copy manually from Dictation or Review."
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
                headline: "Could not write to clipboard",
                detail: "Clipboard write failed. Afterquill did not paste or retry automatically; copy manually from Dictation or Review."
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
                headline: "Paste cancelled — clipboard changed",
                detail: "Another app changed your clipboard before paste, so Afterquill kept that clipboard and did not paste. Copy manually from Dictation or Review."
            )
        case .written(let writtenCount):
            changeCount = writtenCount
        }

        env.sleep(request.commandVSettleSeconds)

        // Verify we still own the clipboard before dispatching Command-V so we never paste a
        // newer user copy into the target field.
        guard env.clipboardHasText(changeCount) else {
            return DirectDeliveryResult(
                outcome: .manualOnly,
                insertionStatus: .notAttempted,
                insertionMethod: .none,
                clipboardStatus: .overwrittenByUser,
                draftMayBePartial: false,
                recoverableDraftAvailable: true,
                manualPasteRequired: true,
                targetAppName: appName,
                headline: "Paste cancelled — clipboard changed",
                detail: "Another app changed your clipboard before paste, so Afterquill kept that clipboard and did not paste. Copy manually from Dictation or Review."
            )
        }

        let prePaste = env.inspectLiveField()
        if let block = hardSafetyBlockReason(prePaste, target: target)
            ?? (!canUseCommandVFallback(prePaste, target: target)
                ? "Target field could not be verified before paste."
                : nil) {
            let stillOnClipboard = env.clipboardHasText(changeCount)
            return DirectDeliveryResult(
                outcome: stillOnClipboard ? .copied : .manualOnly,
                insertionStatus: .notAttempted,
                insertionMethod: .none,
                clipboardStatus: stillOnClipboard ? .written : .overwrittenByUser,
                draftMayBePartial: false,
                recoverableDraftAvailable: true,
                manualPasteRequired: true,
                targetAppName: appName,
                headline: stillOnClipboard ? "Copied — press ⌘V to paste" : "Not inserted — clipboard changed",
                detail: stillOnClipboard
                    ? block
                    : "\(block) Another app changed your clipboard; copy manually from Dictation or Review."
            )
        }

        // Revalidate clipboard ownership immediately after pre-paste AX inspection and directly
        // before Command-V so a newer user copy made during inspection is never pasted.
        guard env.clipboardHasText(changeCount) else {
            return DirectDeliveryResult(
                outcome: .manualOnly,
                insertionStatus: .notAttempted,
                insertionMethod: .none,
                clipboardStatus: .overwrittenByUser,
                draftMayBePartial: false,
                recoverableDraftAvailable: true,
                manualPasteRequired: true,
                targetAppName: appName,
                headline: "Paste cancelled — clipboard changed",
                detail: "Another app changed your clipboard before paste, so Afterquill kept that clipboard and did not paste. Copy manually from Dictation or Review."
            )
        }

        guard !env.isCancelled() else {
            return DirectDeliveryResult(
                outcome: .copied, insertionStatus: .notAttempted, insertionMethod: .none,
                clipboardStatus: .written, draftMayBePartial: false, recoverableDraftAvailable: true,
                manualPasteRequired: true, targetAppName: appName,
                headline: "Paste cancelled", detail: "Your text remains on the clipboard."
            )
        }
        env.onEvent?(.pasteDispatch)
        env.postCommandV()

        let canVerifyReadback = baseline != nil
            && expected != nil
            && initial.elementTokenMatch == .same
            && initial.rangeMatch == .same

        if canVerifyReadback, let baseline, let expected {
            let verification = pollReadback(
                baseline: baseline,
                expected: expected,
                attempts: initial.ignoresSelectedTextWrites
                    ? request.typingPollAttempts
                    : request.pollAttempts,
                interval: request.pollIntervalSeconds,
                env: env
            )
            let stillOnClipboard = env.clipboardHasText(changeCount)
            let clipStatus: ClipboardWriteStatus = stillOnClipboard ? .written : .overwrittenByUser
            switch verification {
            case .matched:
                return DirectDeliveryResult(
                    outcome: .inserted,
                    insertionStatus: .confirmed,
                    insertionMethod: .commandV,
                    clipboardStatus: clipStatus,
                    draftMayBePartial: false,
                    recoverableDraftAvailable: true,
                    manualPasteRequired: false,
                    targetAppName: appName,
                    headline: appName.map { "Inserted in \($0)" } ?? "Inserted at cursor",
                    detail: stillOnClipboard
                        ? "Transcript remains on your clipboard."
                        : "Inserted, and another app changed your clipboard afterwards. Your newer clipboard was kept."
                )
            case .unexpectedMutation:
                return DirectDeliveryResult(
                    outcome: .unconfirmed,
                    insertionStatus: .unconfirmed,
                    insertionMethod: .commandV,
                    clipboardStatus: clipStatus,
                    draftMayBePartial: true,
                    recoverableDraftAvailable: true,
                    manualPasteRequired: false,
                    targetAppName: appName,
                    headline: "Check the field",
                    detail: stillOnClipboard
                        ? "The field changed unexpectedly after paste. Check the field before retrying; paste only if missing."
                        : "The field changed unexpectedly after paste, and another app changed your clipboard."
                )
            case .notConfirmed:
                return DirectDeliveryResult(
                    outcome: .unconfirmed,
                    insertionStatus: .unconfirmed,
                    insertionMethod: .commandV,
                    clipboardStatus: clipStatus,
                    draftMayBePartial: false,
                    recoverableDraftAvailable: true,
                    manualPasteRequired: false,
                    targetAppName: appName,
                    headline: "Paste not confirmed",
                    detail: stillOnClipboard
                        ? "Check the field. Paste only if text is missing."
                        : "Check the field. Another app changed your clipboard, so copy from Dictation or Review if missing."
                )
            }
        }

        let stillOnClipboard = env.clipboardHasText(changeCount)
        return DirectDeliveryResult(
            outcome: .unconfirmed,
            insertionStatus: .unconfirmed,
            insertionMethod: .commandV,
            clipboardStatus: stillOnClipboard ? .written : .overwrittenByUser,
            draftMayBePartial: false,
            recoverableDraftAvailable: true,
            manualPasteRequired: false,
            targetAppName: appName,
            headline: appName.map { "Sent paste to \($0)" } ?? "Sent paste",
            detail: stillOnClipboard
                ? "Check the field. Paste only if text is missing."
                : "Check the field. Another app changed your clipboard."
        )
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
            return "No editable field is focused."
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

    private static func canUseCommandVFallback(
        _ check: LiveFieldCheck,
        target: DirectTargetSnapshot
    ) -> Bool {
        if check.isEnabled == false || check.isEditable == false { return false }
        // If we had an element or range at capture and lost it, refuse to guess with Command-V.
        if target.hadElement && check.elementTokenMatch == .unreadable { return false }
        if target.hadSelectedRange && check.rangeMatch == .unreadable { return false }
        return true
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
        guard request.copyToClipboard else {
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
        case overwrittenAfterWrite
        case failed
    }

    /// Guards every automatic clipboard write against newer user copies made since capture
    /// (e.g., during transcription) and immediately after the single write.
    private static func writeClipboardIfUnchanged(
        text: String,
        expectedChangeCount: Int?,
        env: DirectDeliveryEnvironment
    ) -> ClipboardAutoWriteOutcome {
        if let expectedChangeCount, env.currentClipboardChangeCount() != expectedChangeCount {
            return .preservedBeforeWrite
        }
        guard !env.isCancelled() else { return .failed }
        let (ok, changeCount) = env.copyTextOnce(text)
        guard ok else { return .failed }
        env.onEvent?(.clipboardWrite)
        return env.clipboardHasText(changeCount)
            ? .written(changeCount: changeCount)
            : .overwrittenAfterWrite
    }

    private static func fallbackBeforeWrite(
        text: String,
        appName: String?,
        copyToClipboard: Bool,
        expectedClipboardChangeCount: Int?,
        reason: String,
        env: DirectDeliveryEnvironment
    ) -> DirectDeliveryResult {
        guard copyToClipboard else {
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
