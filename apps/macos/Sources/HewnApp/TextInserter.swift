import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import os

struct CapturedTarget: @unchecked Sendable {
    let bundleId: String?
    let appName: String?
    let pid: pid_t
    let element: AXUIElement?
    let selectedRange: CFRange?
    let isSecure: Bool
    let isSelfApp: Bool
    /// The element is Electron's window or page standing in for a field it has not exposed yet.
    let elementIsPlaceholder: Bool
    /// Read only when no real field was exposed, so a paste can still notice a window change.
    let focusedWindow: AXUIElement?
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
        elementIsPlaceholder: Bool = false,
        focusedWindow: AXUIElement? = nil,
        initialPasteboardChangeCount: Int? = nil
    ) {
        self.bundleId = bundleId
        self.appName = appName
        self.pid = pid
        self.element = element
        self.selectedRange = selectedRange
        self.isSecure = isSecure
        self.isSelfApp = isSelfApp
        self.elementIsPlaceholder = elementIsPlaceholder
        self.focusedWindow = focusedWindow
        self.initialPasteboardChangeCount = initialPasteboardChangeCount
    }

    /// True when Accessibility identified the field itself, not only its app or window.
    var hasIdentifiedField: Bool { element != nil && !elementIsPlaceholder }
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

        // Runs before the microphone starts, so an app that does not answer ends the inspection early.
        let probe = probeFocusedElement(for: pid)
        var element: AXUIElement?
        var isSecure = false
        var isPlaceholder = false
        var range: CFRange?
        if case .found(let found) = probe {
            element = found
            let security = readSecurity(found)
            isSecure = security == .secure
            if security != .unknown {
                isPlaceholder = DirectDeliveryEngine.isPlaceholder(
                    role: readString(found, attribute: kAXRoleAttribute as CFString),
                    isEditable: readBool(found, attribute: axEditableAttribute)
                )
                range = readSelectedRange(found)
            }
        }
        let needsWindow = probe == .noElement || isPlaceholder
        return CapturedTarget(
            bundleId: bundleId,
            appName: appName,
            pid: pid,
            element: element,
            selectedRange: range,
            isSecure: isSecure,
            isSelfApp: isSelf,
            elementIsPlaceholder: isPlaceholder,
            focusedWindow: needsWindow ? focusedWindow(for: pid) : nil,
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
        return GeneralPasteboard.exclusive {
            let pb = NSPasteboard.general
            // This count belongs to our write even if another app copies right after it.
            let changeCount = pb.clearContents()
            let ok = pb.setString(text, forType: .string)
            return (ok, changeCount)
        }
    }

    /// For text Afterquill copies on its own, so the write is not taken for a user copy later.
    static func copyOwnTextOnce(_ text: String) -> (success: Bool, changeCount: Int) {
        let copy = copyTextOnce(text)
        ClipboardLease.shared.recordOwnWrite(copy.changeCount)
        return copy
    }

    /// Saves the clipboard while the user speaks when delivery will probably paste. Reads nothing for
    /// native fields, whose delivery does not need the clipboard. Call off the main thread.
    static func saveClipboardIfPasteIsLikely(for target: CapturedTarget, ticket: UInt64) {
        guard !target.isSelfApp, !target.isSecure, AXIsProcessTrusted() else { return }
        if target.hasIdentifiedField, let element = target.element, !ignoresSelectedTextWrites(element) { return }
        ClipboardLease.shared.prefetchSnapshot(ticket: ticket)
    }

    static func clipboardHasText(_ changeCount: Int) -> Bool {
        GeneralPasteboard.exclusive {
            let pb = NSPasteboard.general
            return pb.changeCount == changeCount && pb.string(forType: .string) != nil
        }
    }

    /// Detects secure text fields whether the app exposes the secure marker as a subrole or a role.
    static func isSecureElement(_ element: AXUIElement) -> Bool {
        readSecurity(element) == .secure
    }

    private enum FieldSecurity {
        case secure
        case notSecure
        /// The app did not answer in time. Never treat this as "not secure" before sending text.
        case unknown
    }

    private static func readSecurity(_ element: AXUIElement) -> FieldSecurity {
        for attribute in [kAXSubroleAttribute, kAXRoleAttribute] {
            var ref: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &ref)
            if status == .cannotComplete { return .unknown }
            if status == .success, ref as? String == "AXSecureTextField" { return .secure }
        }
        return .notSecure
    }

    /// Chromium web content fields return `.success` for `AXSelectedText` writes but never apply
    /// them. `ChromeAXNodeId` alone is also present on Chrome's native text fields (address bar and
    /// similar) whose AX write works; `AXStartTextMarker` is only exposed by web content nodes.
    /// Either read can fail in a busy browser, so the field's ancestors decide when one is missing.
    static func ignoresSelectedTextWrites(_ element: AXUIElement, isTextField: Bool = true) -> Bool {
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
        return DirectDeliveryEngine.ignoresSelectedTextWrites(
            hasChromeAXNodeId: hasNodeId,
            hasStartTextMarker: hasStartTextMarker,
            isTextField: isTextField,
            isChromiumBrowser: {
                var pid: pid_t = 0
                guard AXUIElementGetPid(element, &pid) == .success else { return false }
                return DirectDeliveryEngine.isChromiumBrowser(
                    NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
                )
            },
            searchWebArea: { searchWebArea(from: element) }
        )
    }

    /// Reads only roles and parents, never text. Stop starting new reads after `axTimeout`. An in-flight read can finish later.
    private static func searchWebArea(from element: AXUIElement) -> DirectDeliveryEngine.WebAreaSearch {
        let deadline = ProcessInfo.processInfo.systemUptime + TimeInterval(axTimeout)
        func remaining() -> TimeInterval { deadline - ProcessInfo.processInfo.systemUptime }
        return DirectDeliveryEngine.searchWebArea(
            from: element,
            isExpired: { remaining() <= 0 },
            role: { readString($0, attribute: kAXRoleAttribute as CFString) },
            parent: { node in
                var ref: CFTypeRef?
                guard AXUIElementCopyAttributeValue(node, kAXParentAttribute as CFString, &ref) == .success,
                      let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
                let parent = unsafeDowncast(ref, to: AXUIElement.self)
                // Zero would mean the system default of several seconds.
                AXUIElementSetMessagingTimeout(parent, Float(max(remaining(), 0.01)))
                return parent
            }
        )
    }

    /// Delivers text once with separate insertion and clipboard status. See `DirectDeliveryEngine`
    /// for the order of attempts and the safety rules. Call off the main thread.
    ///
    /// Sample `secureInputActive` with `isSecureInputActive()` on the main thread just before.
    static func deliverDetailed(
        text: String,
        target: CapturedTarget?,
        bridge: HewnBridge,
        allowAutoPaste: Bool,
        clipboardPolicy: ClipboardPolicy,
        secureInputActive: Bool = false,
        isCancelled: @escaping @Sendable () -> Bool = { false },
        timing: (@Sendable (DeliveryTimingMark) -> Void)? = nil
    ) -> DirectDeliveryResult {
        defer { ClipboardLease.shared.discardPrefetchedSnapshot() }
        let snapshot = target.map {
            DirectTargetSnapshot(
                appName: $0.appName,
                pid: $0.pid,
                bundleId: $0.bundleId,
                isSelfApp: $0.isSelfApp,
                isSecure: $0.isSecure,
                hadElement: $0.hasIdentifiedField,
                hadSelectedRange: $0.hasIdentifiedField && $0.selectedRange != nil
            )
        }
        let request = DirectDeliveryRequest(
            text: text,
            target: snapshot,
            allowAutoInsert: allowAutoPaste,
            clipboardPolicy: clipboardPolicy,
            initialClipboardChangeCount: target?.initialPasteboardChangeCount,
            secureInputActive: secureInputActive
        )
        let env = makeLiveEnvironment(target: target, bridge: bridge, timing: timing, isCancelled: isCancelled)
        return DirectDeliveryEngine.deliver(request: request, env: env)
    }

    /// A password field anywhere turns this on. `IsSecureEventInputEnabled` is not thread safe.
    @MainActor
    static func isSecureInputActive() -> Bool {
        IsSecureEventInputEnabled()
    }

    private static func makeLiveEnvironment(
        target: CapturedTarget?,
        bridge: HewnBridge,
        timing: (@Sendable (DeliveryTimingMark) -> Void)?,
        isCancelled: @escaping @Sendable () -> Bool
    ) -> DirectDeliveryEnvironment {
        var verifiedElement: AXUIElement? = target?.element
        /// Typing inspects the field many times, and a web field stays one.
        var knownWebField: AXUIElement?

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
                      (target.bundleId == nil || frontmostBundleId == target.bundleId) else {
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

                let windowMatch: DirectMatch = target.focusedWindow.map { captured in
                    guard let window = focusedWindow(for: target.pid) else { return .unreadable }
                    return CFEqual(window, captured) ? .same : .different
                } ?? .unreadable
                let probe = probeFocusedElement(for: target.pid)
                let security: FieldSecurity
                if case .found(let found) = probe { security = readSecurity(found) } else { security = .unknown }
                guard case .found(let nowElement) = probe, security != .unknown else {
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
                        baselineText: nil,
                        windowMatch: windowMatch,
                        accessibilityTimedOut: probe != .noElement
                    )
                }

                let currentIsSecure = security == .secure
                let enabled = readBool(nowElement, attribute: kAXEnabledAttribute as CFString)
                let editable = readBool(nowElement, attribute: axEditableAttribute)
                let role = readString(nowElement, attribute: kAXRoleAttribute as CFString)

                let elementMatch: DirectMatch
                if let originalElement = target.element {
                    if CFEqual(nowElement, originalElement) {
                        elementMatch = .same
                    } else {
                        // The real field may replace Electron's placeholder at any time.
                        elementMatch = target.elementIsPlaceholder ? .unreadable : .different
                    }
                } else {
                    elementMatch = .unreadable
                }

                let nowRange = readSelectedRange(nowElement)
                let rangeMatch: DirectMatch
                if target.hasIdentifiedField, let originalRange = target.selectedRange, let nowRange {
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

                var selectedTextSettable: DarwinBoolean = false
                if role == "AXGroup", editable == nil, !currentIsSecure,
                   elementMatch == .same, rangeMatch == .same,
                   AXUIElementIsAttributeSettable(nowElement, kAXSelectedTextAttribute as CFString,
                                                  &selectedTextSettable) != .success {
                    selectedTextSettable = false
                }
                let isTextField = !currentIsSecure && (selectedTextSettable.boolValue ||
                    DirectDeliveryEngine.isRoleEditable(role, isEditable: editable))
                let isKnownWebField = isTextField && knownWebField.map { CFEqual($0, nowElement) } == true
                let ignoresWrites = isKnownWebField || ignoresSelectedTextWrites(nowElement, isTextField: isTextField)
                if isTextField, ignoresWrites { knownWebField = nowElement }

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
                    ignoresSelectedTextWrites: ignoresWrites,
                    windowMatch: windowMatch,
                    selectedTextSettable: selectedTextSettable.boolValue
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
                switch readSecurity(nowElement) {
                case .secure:
                    return .failedBeforeWrite(reason: "Secure field detected. Afterquill never auto-inserts into password fields.")
                case .unknown:
                    return .failedBeforeWrite(reason: "The app did not answer Accessibility in time.")
                case .notSecure:
                    break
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
                // The write itself may take a slow app longer. Giving up on it early would report an
                // uncertain result for text that still lands, so go back to the system default.
                AXUIElementSetMessagingTimeout(nowElement, 0)
                timing?(.axWriteDispatch)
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
                switch readSecurity(nowElement) {
                case .secure:
                    return .failedBeforeWrite(reason: "Secure field detected. Afterquill never types into password fields.")
                case .unknown:
                    return .failedBeforeWrite(reason: "The app did not answer Accessibility in time.")
                case .notSecure:
                    break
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
                timing?(.unicodeDispatch)
                down.postToPid(target.pid)
                Thread.sleep(forTimeInterval: 0.002)
                up.postToPid(target.pid)
                Thread.sleep(forTimeInterval: 0.002)
                return .succeeded
            },
            readValue: {
                guard let element = verifiedElement else { return nil }
                return readValueIfNotSecure(element)
            },
            currentClipboardChangeCount: { NSPasteboard.general.changeCount },
            copyTextOnce: { copyTextOnce($0) },
            clipboardHasText: { clipboardHasText($0) },
            postCommandV: {
                guard let pid = target?.pid else { return false }
                return postCommandV(to: pid)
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
            },
            clipboardLease: .shared,
            confirmPasteInBackground: { expected, token in
                guard let element = verifiedElement else { return }
                confirmPaste(of: expected, in: SendableElement(element), token: token)
            }
        )
    }

    // MARK: - Paste confirmation

    private struct SendableElement: @unchecked Sendable {
        let element: AXUIElement
        init(_ element: AXUIElement) { self.element = element }
    }

    /// Only lets the clipboard go back early. Delivery has already returned, and the lease restores
    /// on its own when the text never shows up here.
    private static func confirmPaste(of expected: String, in field: SendableElement, token: ClipboardLease.Token) {
        let lease = ClipboardLease.shared
        DispatchQueue.global(qos: .utility).async {
            let deadline = Date().addingTimeInterval(lease.timing.restoreDelay)
            while Date() < deadline, lease.hasPendingRestore {
                if readValueIfNotSecure(field.element) == expected {
                    lease.pasteConfirmed(token)
                    return
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
    }

    // MARK: - Electron Accessibility

    private static let wokenApps = OSAllocatedUnfairLock(initialState: Set<pid_t>())

    /// Asks an app that exposed no field to build its Accessibility tree, so that the next dictation
    /// can identify the field. Building the tree is slow in Electron, so call this only after
    /// delivery, never before capture or microphone start. It then waits until the clipboard was given
    /// back, because a busy app could otherwise read it too late. Works once per process.
    static func wakeAccessibilityTreeIfNeeded(for target: CapturedTarget?) {
        guard let target, target.pid > 0, !target.isSelfApp, !target.isSecure, !target.hasIdentifiedField,
              AXIsProcessTrusted(),
              wokenApps.withLock({ $0.insert(target.pid).inserted }) else { return }
        let pid = target.pid
        Task.detached(priority: .utility) {
            await ClipboardLease.shared.waitUntilReturned()
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, axTimeout)
            let status = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            // Other apps do not know this attribute. Only a busy app is worth asking again.
            if status == .cannotComplete { wokenApps.withLock { _ = $0.remove(pid) } }
        }
    }

    // MARK: - Focus

    /// The system default is six seconds, which would hold up the microphone or the delivery.
    static let axTimeout: Float = 0.25

    private enum FocusProbe: Equatable {
        case found(AXUIElement)
        case noElement
        case timedOut
    }

    private static func probeFocusedElement(for pid: pid_t) -> FocusProbe {
        probe(kAXFocusedUIElementAttribute, for: pid)
    }

    private static func focusedElement(for pid: pid_t) -> AXUIElement? {
        guard case .found(let element) = probeFocusedElement(for: pid) else { return nil }
        return element
    }

    private static func focusedWindow(for pid: pid_t) -> AXUIElement? {
        guard case .found(let window) = probe(kAXFocusedWindowAttribute, for: pid) else { return nil }
        return window
    }

    private static func probe(_ attribute: String, for pid: pid_t) -> FocusProbe {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, axTimeout)
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(app, attribute as CFString, &ref)
        if status == .cannotComplete { return .timedOut }
        guard status == .success, let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return .noElement }
        let element = unsafeDowncast(ref, to: AXUIElement.self)
        // A timeout applies to one object only, so the app's does not carry over.
        AXUIElementSetMessagingTimeout(element, axTimeout)
        return .found(element)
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

    private static func readValueIfNotSecure(_ element: AXUIElement) -> String? {
        readSecurity(element) == .notSecure ? readValue(element) : nil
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

    /// Returns false when the key press could not be created, so nothing was sent.
    @discardableResult
    static func postCommandV(to pid: pid_t? = nil) -> Bool {
        postCommand(key: 9, to: pid)
    }

    @discardableResult
    private static func postCommand(key: CGKeyCode, to pid: pid_t?) -> Bool {
        guard let source = CGEventSource(stateID: .hidSystemState)
            ?? CGEventSource(stateID: .combinedSessionState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else { return false }
        // Explicitly set only Command so any lingering Option modifier bit from releasing ⌥ is cleared.
        down.flags = .maskCommand
        up.flags = .maskCommand
        if let pid { down.postToPid(pid) } else { down.post(tap: .cghidEventTap) }
        Thread.sleep(forTimeInterval: 0.005)
        if let pid { up.postToPid(pid) } else { up.post(tap: .cghidEventTap) }
        return true
    }
}

// MARK: - Live clipboard lease

extension ClipboardLease {
    /// The one lease on the general pasteboard.
    static let shared = ClipboardLease(io: GeneralPasteboard.leaseIO)
}

/// General pasteboard access for `ClipboardLease`.
private enum GeneralPasteboard {
    /// Concurrent, so that a read stuck on another device does not hold up later ones.
    private static let readQueue = DispatchQueue(
        label: "afterquill.clipboard-snapshot", qos: .userInitiated, attributes: .concurrent
    )
    private static let restoreQueue = DispatchQueue(label: "afterquill.clipboard-restore", qos: .userInitiated)
    private static let pasteboardLock = NSLock()

    /// `NSPasteboard.general` is one shared object that crashes when a read and a write overlap.
    /// Never wrap `data(forType:)`, which can block on another device. The wait is bounded so that
    /// a stalled call cannot hang delivery.
    static func exclusive<T>(_ body: () -> T) -> T {
        let locked = pasteboardLock.lock(before: Date(timeIntervalSinceNow: 0.5))
        defer { if locked { pasteboardLock.unlock() } }
        return body()
    }

    static let leaseIO = ClipboardLeaseIO(
        changeCount: { exclusive { NSPasteboard.general.changeCount } },
        captureSnapshot: captureSnapshot,
        writeTemporary: writeTemporary,
        restore: restore,
        schedule: { delay, work in
            // Without this, App Nap can hold the timer back while Afterquill is in the background.
            let activity = SendableActivity(ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep,
                reason: "Restoring the clipboard"
            ))
            restoreQueue.asyncAfter(deadline: .now() + delay) {
                work()
                ProcessInfo.processInfo.endActivity(activity.token)
            }
        },
        now: { ProcessInfo.processInfo.systemUptime },
        sleep: { Thread.sleep(forTimeInterval: $0) }
    )

    private struct SendableActivity: @unchecked Sendable {
        let token: NSObjectProtocol
        init(_ token: NSObjectProtocol) { self.token = token }
    }

    /// Bounded even when the clipboard's owner provides its data late or macOS shows a prompt.
    private static func captureSnapshot(_ limits: ClipboardSnapshotLimits) -> ClipboardSnapshotResult {
        ClipboardSnapshotReader.readBounded(limits: limits, on: readQueue) { foundRemote in
            autoreleasepool { read(limits, foundRemote: foundRemote) }
        }
    }

    /// macOS 15.4 and later can ask the user about each programmatic read, or refuse it. Do not read
    /// when it is set to ask or to deny. `default` is still read: macOS currently allows that without a
    /// prompt, but where it enforces this privacy setting, the first read can ask the user once and
    /// then changes `default` to `ask`. Read by name so this builds with SDKs without the property.
    private static func mayRead() -> Bool {
        guard #available(macOS 15.4, *) else { return true }
        let key = "accessBehavior"
        let pasteboard = NSPasteboard.general
        guard pasteboard.responds(to: Selector((key))),
              let behavior = pasteboard.value(forKey: key) as? Int else { return true }
        // NSPasteboard.AccessBehavior: 0 default, 1 ask, 2 always allow, 3 always deny.
        return behavior != 1 && behavior != 3
    }

    private static func read(
        _ limits: ClipboardSnapshotLimits,
        foundRemote: (Int) -> Void
    ) -> ClipboardSnapshotResult {
        let pasteboard = NSPasteboard.general
        var items: [NSPasteboardItem] = []
        return ClipboardSnapshotReader.read(
            limits: limits,
            mayReadData: mayRead(),
            foundRemote: foundRemote,
            changeCount: { exclusive { pasteboard.changeCount } },
            allTypes: { exclusive { pasteboard.types?.map(\.rawValue) ?? [] } },
            itemTypes: {
                exclusive {
                    guard let current = pasteboard.pasteboardItems else { return nil }
                    items = current
                    return current.map { $0.types.map(\.rawValue) }
                }
            },
            data: { items[$0].data(forType: NSPasteboard.PasteboardType($1)) },
            now: { ProcessInfo.processInfo.systemUptime }
        )
    }

    /// The markers ask clipboard managers to skip this text, and `currentHostOnly` keeps it off
    /// Universal Clipboard.
    private static func writeTemporary(_ text: String) -> (success: Bool, changeCount: Int) {
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        for marker in [ClipboardFlavors.transient, ClipboardFlavors.autoGenerated] {
            item.setData(Data(), forType: NSPasteboard.PasteboardType(marker))
        }
        return exclusive {
            let pasteboard = NSPasteboard.general
            let changeCount = pasteboard.prepareForNewContents(with: .currentHostOnly)
            return (pasteboard.writeObjects([item]), changeCount)
        }
    }

    /// Stays on this Mac too: whether the original was shared with other devices cannot be read back.
    private static func restore(_ snapshot: ClipboardSnapshot) -> (success: Bool, changeCount: Int) {
        let items = snapshot.items.map { representations in
            let item = NSPasteboardItem()
            for representation in representations {
                item.setData(representation.data, forType: NSPasteboard.PasteboardType(representation.type))
            }
            return item
        }
        return exclusive {
            let pasteboard = NSPasteboard.general
            let changeCount = pasteboard.prepareForNewContents(with: .currentHostOnly)
            return (items.isEmpty || pasteboard.writeObjects(items), changeCount)
        }
    }
}
