import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

struct CapturedTarget: @unchecked Sendable {
    let bundleId: String?
    let appName: String?
    let pid: pid_t
    let element: AXUIElement?
    let selectedRange: CFRange?
    let isSecure: Bool
    let isSelfApp: Bool
    /// General pasteboard `changeCount` sampled when the target was captured.
    /// Used to avoid overwriting a newer user clipboard copy during automatic delivery.
    let initialPasteboardChangeCount: Int?

    init(
        bundleId: String?,
        appName: String?,
        pid: pid_t,
        element: AXUIElement?,
        selectedRange: CFRange?,
        isSecure: Bool,
        isSelfApp: Bool,
        initialPasteboardChangeCount: Int? = nil
    ) {
        self.bundleId = bundleId
        self.appName = appName
        self.pid = pid
        self.element = element
        self.selectedRange = selectedRange
        self.isSecure = isSecure
        self.isSelfApp = isSelfApp
        self.initialPasteboardChangeCount = initialPasteboardChangeCount
    }
}

enum TextInserter {
    /// Portable optional Accessibility attribute string (avoids legacy/deprecated `kAXIsEditableAttribute`
    /// and avoids a non-Sendable static `CFString` stored property under Swift 6).
    private static var axEditableAttribute: CFString { "AXEditable" as CFString }

    static func captureCurrentTarget() -> CapturedTarget? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let bundleId = app.bundleIdentifier
        let appName = app.localizedName
        let pid = app.processIdentifier
        let isSelf = pid == ProcessInfo.processInfo.processIdentifier
        let pasteboardChangeCount = NSPasteboard.general.changeCount

        guard AXIsProcessTrusted() else {
            return CapturedTarget(
                bundleId: bundleId,
                appName: appName,
                pid: pid,
                element: nil,
                selectedRange: nil,
                isSecure: false,
                isSelfApp: isSelf,
                initialPasteboardChangeCount: pasteboardChangeCount
            )
        }

        let appEl = AXUIElementCreateApplication(pid)
        var focusedRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &focusedRef)
        guard status == .success, let focusedRef else {
            return CapturedTarget(
                bundleId: bundleId,
                appName: appName,
                pid: pid,
                element: nil,
                selectedRange: nil,
                isSecure: false,
                isSelfApp: isSelf,
                initialPasteboardChangeCount: pasteboardChangeCount
            )
        }
        let element = unsafeDowncast(focusedRef, to: AXUIElement.self)
        let isSecure = isSecureElement(element)
        let range = readSelectedRange(element)
        return CapturedTarget(
            bundleId: bundleId,
            appName: appName,
            pid: pid,
            element: element,
            selectedRange: range,
            isSecure: isSecure,
            isSelfApp: isSelf,
            initialPasteboardChangeCount: pasteboardChangeCount
        )
    }

    /// Brings the dictation target back to the front and waits briefly for macOS to do it. Skipped
    /// when a paste could not follow anyway, so the user is not pulled out of Review for a copy.
    @MainActor
    static func reactivate(_ target: CapturedTarget?) async {
        guard let target, !target.isSelfApp, !target.isSecure, AXIsProcessTrusted(),
              let app = NSRunningApplication(processIdentifier: target.pid), !app.isTerminated else { return }
        if #available(macOS 14, *) {
            NSApp.yieldActivation(to: app)
            app.activate()
        } else {
            app.activate(options: [.activateIgnoringOtherApps])
        }
        for _ in 0..<20 {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid {
                // Let the app restore its focused field before the caret check reads it.
                try? await Task.sleep(nanoseconds: 120_000_000)
                return
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    static func copyTextOnce(_ text: String) -> (success: Bool, changeCount: Int) {
        let pb = NSPasteboard.general
        pb.clearContents()
        let ok = pb.setString(text, forType: .string)
        return (ok, pb.changeCount)
    }

    static func clipboardHasText(_ changeCount: Int) -> Bool {
        let pb = NSPasteboard.general
        return pb.changeCount == changeCount && pb.string(forType: .string) != nil
    }

    /// Detects secure text fields whether the app exposes the secure marker as a subrole or a role.
    static func isSecureElement(_ element: AXUIElement) -> Bool {
        var subroleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef) == .success,
           let subrole = subroleRef as? String,
           subrole == "AXSecureTextField" {
            return true
        }
        var roleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success,
           let role = roleRef as? String,
           role == "AXSecureTextField" {
            return true
        }
        return false
    }

    /// Chromium web content fields return `.success` for `AXSelectedText` writes but never apply
    /// them. `ChromeAXNodeId` alone is also present on Chrome's native text fields (address bar and
    /// similar) whose AX write works; `AXStartTextMarker` is only exposed by web content nodes.
    static func ignoresSelectedTextWrites(_ element: AXUIElement) -> Bool {
        var nodeId: CFTypeRef?
        var startTextMarker: CFTypeRef?
        let hasNodeId = AXUIElementCopyAttributeValue(
            element,
            "ChromeAXNodeId" as CFString,
            &nodeId
        ) == .success
        let hasStartTextMarker = hasNodeId && AXUIElementCopyAttributeValue(
            element,
            "AXStartTextMarker" as CFString,
            &startTextMarker
        ) == .success
        return DirectDeliveryEngine.isChromiumWebContent(
            hasChromeAXNodeId: hasNodeId,
            hasStartTextMarker: hasStartTextMarker
        )
    }

    /// Safely delivers text once using the portable `DirectDeliveryEngine`:
    /// - Keeps existing `DeliveryReceipt` callers buildable during integration while defaulting
    ///   `copyToClipboard` to `false` (no pasteboard writes, no Command-V).
    /// - Prefer `deliverDetailed(...)` for separated insertion vs clipboard status.
    static func deliver(
        text: String,
        target: CapturedTarget?,
        bridge: HewnBridge,
        allowAutoPaste: Bool,
        copyToClipboard: Bool = false,
        expectedClipboardChangeCount: Int? = nil,
        timing: (@Sendable (DeliveryTimingMark) -> Void)? = nil
    ) -> DeliveryReceipt {
        let result = deliverDetailed(
            text: text,
            target: target,
            bridge: bridge,
            allowAutoPaste: allowAutoPaste,
            copyToClipboard: copyToClipboard,
            expectedClipboardChangeCount: expectedClipboardChangeCount,
            timing: timing
        )
        let outcome: DeliveryOutcome
        switch result.outcome {
        case .inserted:
            outcome = .pasted
        case .copied:
            outcome = .copied
        case .unconfirmed:
            outcome = .unconfirmed
        case .manualOnly:
            outcome = .manualOnly
        }
        return DeliveryReceipt(
            outcome: outcome,
            pasted: result.inserted,
            copiedToClipboard: result.copiedToClipboard,
            manualPasteRequired: result.manualPasteRequired,
            targetAppName: result.targetAppName,
            headline: result.headline,
            detail: result.detail
        )
    }

    /// Safely delivers text once with separated insertion, clipboard, and partial-write status:
    /// - When `copyToClipboard` is `false`, never writes to `NSPasteboard` (even temporarily) and
    ///   never posts Command-V. Inserts via AX `kAXSelectedTextAttribute`, falling back to safe
    ///   Unicode keyboard input only when AX is demonstrably unsupported before writing and the
    ///   same editable target remains valid.
    /// - When `copyToClipboard` is `true`, writes the clipboard at most once, preserves newer user
    ///   copies, verifies clipboard ownership before Command-V, and never inserts twice if copying
    ///   fails after a confirmed direct insertion.
    static func deliverDetailed(
        text: String,
        target: CapturedTarget?,
        bridge: HewnBridge,
        allowAutoPaste: Bool,
        copyToClipboard: Bool = false,
        expectedClipboardChangeCount: Int? = nil,
        isCancelled: @escaping @Sendable () -> Bool = { false },
        timing: (@Sendable (DeliveryTimingMark) -> Void)? = nil
    ) -> DirectDeliveryResult {
        let snapshot = target.map {
            DirectTargetSnapshot(
                appName: $0.appName,
                pid: $0.pid,
                bundleId: $0.bundleId,
                isSelfApp: $0.isSelfApp,
                isSecure: $0.isSecure,
                hadElement: $0.element != nil,
                hadSelectedRange: $0.selectedRange != nil
            )
        }
        let request = DirectDeliveryRequest(
            text: text,
            target: snapshot,
            allowAutoInsert: allowAutoPaste,
            copyToClipboard: copyToClipboard,
            initialClipboardChangeCount: expectedClipboardChangeCount ?? target?.initialPasteboardChangeCount
        )
        let env = makeLiveEnvironment(target: target, bridge: bridge, timing: timing, isCancelled: isCancelled)
        return DirectDeliveryEngine.deliver(request: request, env: env)
    }

    private static func makeLiveEnvironment(
        target: CapturedTarget?,
        bridge: HewnBridge,
        timing: (@Sendable (DeliveryTimingMark) -> Void)?,
        isCancelled: @escaping @Sendable () -> Bool
    ) -> DirectDeliveryEnvironment {
        var verifiedElement: AXUIElement? = target?.element

        return DirectDeliveryEnvironment(
            isCancelled: isCancelled,
            inspectLiveField: {
                let accessibilityTrusted = AXIsProcessTrusted()
                let frontmostApp = NSWorkspace.shared.frontmostApplication
                let frontmostPid = frontmostApp?.processIdentifier
                let frontmostBundleId = frontmostApp?.bundleIdentifier

                guard let target,
                      accessibilityTrusted,
                      frontmostPid == target.pid,
                      (target.bundleId == nil || frontmostBundleId == target.bundleId),
                      let nowElement = focusedElement(for: target.pid) else {
                    return LiveFieldCheck(
                        accessibilityTrusted: accessibilityTrusted,
                        frontmostPid: frontmostPid,
                        frontmostBundleId: frontmostBundleId,
                        hasFocusedElement: false,
                        isSecure: false,
                        isEnabled: nil,
                        isEditable: nil,
                        role: nil,
                        elementTokenMatch: .unreadable,
                        rangeMatch: .unreadable,
                        currentRange: nil,
                        baselineText: nil
                    )
                }

                let currentIsSecure = isSecureElement(nowElement)
                let enabled = readBool(nowElement, attribute: kAXEnabledAttribute as CFString)
                let editable = readBool(nowElement, attribute: axEditableAttribute)
                let role = readString(nowElement, attribute: kAXRoleAttribute as CFString)

                let elementMatch: DirectMatch
                if let originalElement = target.element {
                    elementMatch = CFEqual(nowElement, originalElement) ? .same : .different
                } else {
                    elementMatch = .unreadable
                }

                let nowRange = readSelectedRange(nowElement)
                let rangeMatch: DirectMatch
                if let originalRange = target.selectedRange, let nowRange {
                    rangeMatch = (nowRange.location == originalRange.location &&
                                  nowRange.length == originalRange.length) ? .same : .different
                } else {
                    rangeMatch = .unreadable
                }

                let currentRange = nowRange.map {
                    UTF16Selection(location: $0.location, length: $0.length)
                }
                // The caret moves while typing in chunks, so readback needs only the same field.
                verifiedElement = !currentIsSecure && elementMatch == .same ? nowElement : nil
                let baseline = rangeMatch == .same ? verifiedElement.flatMap { readValue($0) } : nil

                return LiveFieldCheck(
                    accessibilityTrusted: accessibilityTrusted,
                    frontmostPid: frontmostPid,
                    frontmostBundleId: frontmostBundleId,
                    hasFocusedElement: true,
                    isSecure: currentIsSecure,
                    isEnabled: enabled,
                    isEditable: editable,
                    role: role,
                    elementTokenMatch: elementMatch,
                    rangeMatch: rangeMatch,
                    currentRange: currentRange,
                    baselineText: baseline,
                    ignoresSelectedTextWrites: ignoresSelectedTextWrites(nowElement)
                )
            },
            expectedText: { baseline, selection, inserted in
                do {
                    return try bridge.insertionExpectedText(
                        baseline: baseline,
                        selectionStart: selection.location,
                        selectionLength: selection.length,
                        inserted: inserted
                    )
                } catch {
                    return DirectDeliveryEngine.expectedTextAfterInsertion(
                        baseline: baseline,
                        selectionStart: selection.location,
                        selectionLength: selection.length,
                        inserted: inserted
                    )
                }
            },
            writeSelectedText: { inserted in
                guard let target, let originalElement = target.element else {
                    return .unsupportedBeforeWrite(reason: "The original text field was not exposed to Accessibility.")
                }
                guard AXIsProcessTrusted() else {
                    return .failedBeforeWrite(reason: "Accessibility is off. Enable it in Settings to insert automatically.")
                }
                guard let frontmost = NSWorkspace.shared.frontmostApplication,
                      frontmost.processIdentifier == target.pid,
                      (target.bundleId == nil || frontmost.bundleIdentifier == target.bundleId) else {
                    return .failedBeforeWrite(reason: "Active app changed before insertion.")
                }
                guard let nowElement = focusedElement(for: target.pid),
                      CFEqual(nowElement, originalElement) else {
                    return .failedBeforeWrite(reason: "Cursor moved to a different field.")
                }
                guard !isSecureElement(nowElement) else {
                    return .failedBeforeWrite(reason: "Secure field detected. Afterquill never auto-inserts into password fields.")
                }
                if let enabled = readBool(nowElement, attribute: kAXEnabledAttribute as CFString), !enabled {
                    return .failedBeforeWrite(reason: "The target field is disabled.")
                }
                if let editable = readBool(nowElement, attribute: axEditableAttribute), !editable {
                    return .failedBeforeWrite(reason: "The target field is not editable.")
                }
                guard let originalRange = target.selectedRange,
                      let nowRange = readSelectedRange(nowElement),
                      nowRange.location == originalRange.location,
                      nowRange.length == originalRange.length else {
                    return .failedBeforeWrite(reason: "Caret position changed before insertion.")
                }

                var settable: DarwinBoolean = false
                let settableStatus = AXUIElementIsAttributeSettable(
                    nowElement,
                    kAXSelectedTextAttribute as CFString,
                    &settable
                )
                guard settableStatus == .success else {
                    return classifyAXSettableError(settableStatus)
                }
                guard settable.boolValue else {
                    return .unsupportedBeforeWrite(reason: "This field does not support direct selected-text replacement.")
                }
                guard !isCancelled() else { return .failedBeforeWrite(reason: "Dictation cancelled.") }
                let writeStatus = AXUIElementSetAttributeValue(
                    nowElement,
                    kAXSelectedTextAttribute as CFString,
                    inserted as CFString
                )
                return classifyAXWriteError(writeStatus)
            },
            writeUnicodeChunk: { chunk, expectedSelection in
                guard let target, let originalElement = target.element else {
                    return .failedBeforeWrite(reason: "The original text field was not exposed to Accessibility.")
                }
                guard AXIsProcessTrusted() else {
                    return .failedBeforeWrite(reason: "Accessibility is off. Enable it in Settings to insert automatically.")
                }
                guard let frontmost = NSWorkspace.shared.frontmostApplication,
                      frontmost.processIdentifier == target.pid,
                      (target.bundleId == nil || frontmost.bundleIdentifier == target.bundleId) else {
                    return .failedBeforeWrite(reason: "Active app changed before typing.")
                }
                guard let nowElement = focusedElement(for: target.pid),
                      CFEqual(nowElement, originalElement) else {
                    return .failedBeforeWrite(reason: "Cursor moved to a different field.")
                }
                guard !isSecureElement(nowElement) else {
                    return .failedBeforeWrite(reason: "Secure field detected. Afterquill never types into password fields.")
                }
                guard let nowRange = readSelectedRange(nowElement),
                      nowRange.location == expectedSelection.location,
                      nowRange.length == expectedSelection.length else {
                    return .failedBeforeWrite(reason: "Caret position changed before typing.")
                }
                guard let source = CGEventSource(stateID: .hidSystemState)
                    ?? CGEventSource(stateID: .combinedSessionState),
                      let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                      let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
                    return .unsupportedBeforeWrite(reason: "Unicode keyboard input is unavailable.")
                }
                let utf16 = Array(chunk.utf16)
                down.flags = []
                up.flags = []
                utf16.withUnsafeBufferPointer { buffer in
                    down.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: buffer.baseAddress)
                    up.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: buffer.baseAddress)
                }
                // Target the verified PID directly so a racing focus change cannot deliver into another app.
                guard !isCancelled() else { return .failedBeforeWrite(reason: "Dictation cancelled.") }
                down.postToPid(target.pid)
                Thread.sleep(forTimeInterval: 0.002)
                up.postToPid(target.pid)
                Thread.sleep(forTimeInterval: 0.002)
                return .succeeded
            },
            readValue: {
                guard let element = verifiedElement, !isSecureElement(element) else { return nil }
                return readValue(element)
            },
            currentClipboardChangeCount: { NSPasteboard.general.changeCount },
            copyTextOnce: { copyTextOnce($0) },
            clipboardHasText: { clipboardHasText($0) },
            postCommandV: {
                guard let pid = target?.pid else { return }
                postCommandV(to: pid)
            },
            sleep: { Thread.sleep(forTimeInterval: $0) },
            onEvent: { event in
                switch event {
                case .clipboardWrite:
                    timing?(.clipboardWrite)
                case .pasteDispatch:
                    timing?(.pasteDispatch)
                case .axWriteDispatch, .unicodeDispatch, .completed:
                    break
                }
            }
        )
    }

    private static func focusedElement(for pid: pid_t) -> AXUIElement? {
        let appEl = AXUIElementCreateApplication(pid)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedRef,
              CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeDowncast(focusedRef, to: AXUIElement.self)
    }

    private static func classifyAXSettableError(_ error: AXError) -> DirectWriteAttempt {
        switch error {
        case .attributeUnsupported, .actionUnsupported, .noValue, .notImplemented:
            return .unsupportedBeforeWrite(reason: "This field does not support direct Accessibility text replacement.")
        case .apiDisabled:
            return .failedBeforeWrite(reason: "Accessibility is off. Enable it in Settings to insert automatically.")
        case .invalidUIElement:
            return .failedBeforeWrite(reason: "The original text field is no longer available.")
        default:
            return .failedBeforeWrite(reason: "Could not inspect this field for direct text replacement.")
        }
    }

    private static func classifyAXWriteError(_ error: AXError) -> DirectWriteAttempt {
        switch error {
        case .success:
            return .succeeded
        case .attributeUnsupported, .actionUnsupported, .notImplemented:
            return .unsupportedBeforeWrite(reason: "This field does not support direct Accessibility text replacement.")
        case .apiDisabled:
            return .failedBeforeWrite(reason: "Accessibility is off. Enable it in Settings to insert automatically.")
        case .invalidUIElement:
            return .failedBeforeWrite(reason: "The original text field is no longer available.")
        case .cannotComplete, .failure, .illegalArgument:
            return .uncertainAfterAttempt(
                reason: "The target app did not confirm direct text insertion.",
                mayBePartial: true
            )
        default:
            return .uncertainAfterAttempt(
                reason: "Direct text insertion returned an uncertain status (\(error.rawValue)).",
                mayBePartial: true
            )
        }
    }

    private static func readBool(_ element: AXUIElement, attribute: CFString) -> Bool? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &ref) == .success,
              let ref,
              CFGetTypeID(ref) == CFBooleanGetTypeID() else {
            return nil
        }
        return CFBooleanGetValue(unsafeDowncast(ref, to: CFBoolean.self))
    }

    private static func readString(_ element: AXUIElement, attribute: CFString) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &ref) == .success,
              let ref,
              CFGetTypeID(ref) == CFStringGetTypeID() else {
            return nil
        }
        return unsafeDowncast(ref, to: CFString.self) as String
    }

    private static func readSelectedRange(_ element: AXUIElement) -> CFRange? {
        var valueRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &valueRef) == .success,
              let valueRef else {
            return nil
        }
        let axValue = unsafeDowncast(valueRef, to: AXValue.self)
        guard AXValueGetType(axValue) == .cfRange else { return nil }
        var range = CFRange()
        guard AXValueGetValue(axValue, .cfRange, &range) else { return nil }
        return range
    }

    private static func readValue(_ element: AXUIElement) -> String? {
        var valueRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valueRef) == .success else {
            return nil
        }
        return valueRef as? String
    }

    static func selectEditorText(in pid: pid_t) {
        postCommand(key: 0, to: pid)
    }

    static func postCommandV(to pid: pid_t? = nil) {
        postCommand(key: 9, to: pid)
    }

    private static func postCommand(key: CGKeyCode, to pid: pid_t?) {
        guard let source = CGEventSource(stateID: .hidSystemState)
            ?? CGEventSource(stateID: .combinedSessionState) else { return }
        let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false)
        // Explicitly set only Command so any lingering Option modifier bit from releasing ⌥ is cleared.
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        if let pid { down?.postToPid(pid) } else { down?.post(tap: .cghidEventTap) }
        Thread.sleep(forTimeInterval: 0.005)
        if let pid { up?.postToPid(pid) } else { up?.post(tap: .cghidEventTap) }
    }
}
