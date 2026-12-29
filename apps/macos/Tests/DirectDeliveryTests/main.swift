import Foundation

// Portable, non-interactive unit tests for A6 direct insertion and optional clipboard copying.
// Uses deterministic in-memory fakes for Accessibility, Unicode typing, Command-V, and NSPasteboard.
// Never touches the real clipboard, Accessibility tree, hardware, or user files.

var passed = 0
var failures = 0

@MainActor func expect(_ condition: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
    if condition {
        passed += 1
        print("PASS  \(name)")
    } else {
        failures += 1
        print("FAIL  \(name) \(detail())")
    }
}

@MainActor func assertNoClipboardPromise(_ result: DirectDeliveryResult, _ name: String) {
    let combined = (result.headline + " " + result.detail).lowercased()
    expect(
        !combined.contains("remains on your clipboard")
            && !combined.contains("copied to your clipboard")
            && !combined.contains("press ⌘v"),
        "\(name): no misleading clipboard promise",
        combined
    )
}

// MARK: - Test doubles

enum FakeClipboardPayload: Equatable {
    case plainText(String)
    case richText(Data)
    case image(Data)
    case fileURL(String)
    case empty
}

final class FakePasteboard: @unchecked Sendable {
    var payload: FakeClipboardPayload
    var changeCount: Int
    /// Counts every write attempt, including any write that is later restored or overwritten.
    private(set) var writeCount = 0
    /// Records every value written to the pasteboard in order.
    private(set) var writtenValues: [String] = []
    var failNextWrite = false
    /// Optional hook run immediately after a write (to simulate a newer user copy).
    var onAfterWrite: ((FakePasteboard) -> Void)?

    init(payload: FakeClipboardPayload, changeCount: Int = 10) {
        self.payload = payload
        self.changeCount = changeCount
    }

    func writeOnce(_ text: String) -> (success: Bool, changeCount: Int) {
        writeCount += 1
        writtenValues.append(text)
        if failNextWrite {
            failNextWrite = false
            return (false, changeCount)
        }
        payload = .plainText(text)
        changeCount += 1
        let writtenCount = changeCount
        onAfterWrite?(self)
        return (true, writtenCount)
    }

    /// Set to make the current contents impossible to save.
    var snapshotRefusal: ClipboardSnapshotUnavailableReason?
    /// The contents are on another device that does not answer, so their snapshot is empty.
    var isUnreadableRemote = false
    private(set) var captureCount = 0
    private(set) var restoreCount = 0
    private var saved: [Int: FakeClipboardPayload] = [:]
    private var time: TimeInterval = 0
    private var timers: [(due: TimeInterval, work: @Sendable () -> Void)] = []

    lazy var lease = ClipboardLease(io: ClipboardLeaseIO(
        changeCount: { [unowned self] in changeCount },
        captureSnapshot: { [unowned self] _ in
            captureCount += 1
            if let snapshotRefusal { return .unavailable(snapshotRefusal) }
            saved[changeCount] = isUnreadableRemote ? .empty : payload
            return .available(ClipboardSnapshot(changeCount: changeCount, items: []))
        },
        writeTemporary: { [unowned self] in writeOnce($0) },
        restore: { [unowned self] snapshot in
            restoreCount += 1
            payload = saved[snapshot.changeCount]!
            changeCount += 1
            return (true, changeCount)
        },
        schedule: { [unowned self] delay, work in timers.append((time + delay, work)) },
        now: { [unowned self] in time },
        sleep: { [unowned self] in time += $0 }
    ))

    func advance(by seconds: TimeInterval) {
        time += seconds
        let due = timers.filter { $0.due <= time }
        timers.removeAll { $0.due <= time }
        due.forEach { $0.work() }
    }

    func hasText(changeCount expected: Int) -> Bool {
        guard self.changeCount == expected else { return false }
        if case .plainText = payload { return true }
        return false
    }

    func simulateExternalCopy(_ text: String) {
        payload = .plainText(text)
        changeCount += 1
    }
}

struct StyleRun: Equatable {
    var text: String
    var style: String
}

final class FakeField {
    var text: String
    var runs: [StyleRun]
    var selection: UTF16Selection?
    var undoStack: [(String, [StyleRun], UTF16Selection?)] = []

    var accessibilityTrusted = true
    var frontmostPid: Int32? = 42
    var frontmostBundleId: String? = "com.example.editor"
    var hasFocusedElement = true
    var isSecure = false
    var isEnabled: Bool? = true
    var isEditable: Bool? = true
    var selectedTextSettable = false
    var role: String? = "AXTextArea"
    var elementTokenMatch: DirectMatch = .same
    var rangeMatch: DirectMatch = .same
    var exposeBaselineText = true

    var axSelectedTextResult: DirectWriteAttempt? = nil
    var unicodeResult: DirectWriteAttempt? = nil
    var unicodeFailOnChunkIndex: Int? = nil
    var unicodeFailResult: DirectWriteAttempt = .failedBeforeWrite(reason: "Event rejected.")
    var dropAXValueMutation = false
    var partialAXValueOverride: String? = nil
    var dropCommandVMutation = false
    var ignoresSelectedTextWrites = false
    var windowMatch: DirectMatch = .unreadable
    var failCommandV = false
    var accessibilityTimedOut = false
    /// Expected text of each paste handed over for background confirmation.
    private(set) var backgroundConfirmations: [String] = []
    /// Values returned by the first readbacks, before the real field text.
    var readbackOverrides: [String] = []
    /// Sleeps that must pass before Accessibility shows an edit (Chromium batches its updates).
    var axLagSleeps = 0
    private var staleSnapshot: (text: String, selection: UTF16Selection?)?
    private var staleUntilSleep = 0

    /// What Accessibility reports, which can be older than the real field contents.
    private var visible: (text: String, selection: UTF16Selection?) {
        if let staleSnapshot, sleepCount < staleUntilSleep { return staleSnapshot }
        return (text, selection)
    }

    private func beginLag() {
        guard axLagSleeps > 0 else { return }
        staleSnapshot = visible
        staleUntilSleep = sleepCount + axLagSleeps
    }

    func clearLag() { staleSnapshot = nil }

    private(set) var axWriteCount = 0
    private(set) var unicodeChunksReceived: [String] = []
    private(set) var unicodeExpectedSelections: [UTF16Selection] = []
    private(set) var readValueCount = 0
    private(set) var readValueWhileSecure = false
    private(set) var commandVCount = 0
    private(set) var events: [DirectDeliveryEvent] = []
    private(set) var sleepCalls: [TimeInterval] = []

    var onBeforeInspect: ((Int) -> Void)?
    var inspectCount = 0
    var onBeforeSleep: ((FakeField, FakePasteboard, Int) -> Void)?
    var sleepCount = 0
    var onAfterAXWrite: ((FakeField, FakePasteboard) -> Void)?
    var onAfterUnicodeChunk: ((FakeField, FakePasteboard, Int) -> Void)?

    init(
        text: String,
        selection: UTF16Selection?,
        runs: [StyleRun]? = nil
    ) {
        self.text = text
        self.selection = selection
        self.runs = runs ?? [StyleRun(text: text, style: "plain")]
    }

    static func styledFixture() -> FakeField {
        FakeField(
            text: "left OLD right",
            selection: UTF16Selection(location: 5, length: 3),
            runs: [
                StyleRun(text: "left ", style: "bold"),
                StyleRun(text: "OLD", style: "italic"),
                StyleRun(text: " right", style: "underline"),
            ]
        )
    }

    func pushUndo() {
        undoStack.append((text, runs, selection))
    }

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        text = previous.0
        runs = previous.1
        selection = previous.2
    }

    /// Replaces UTF-16 selection range in `runs` preserving adjacent run styles untouched.
    private func replaceInRuns(range: UTF16Selection, with inserted: String) {
        let start = range.location
        let end = range.location + range.length
        var cursor = 0
        var updated: [StyleRun] = []
        var insertedDone = false
        for run in runs {
            let runLen = run.text.utf16.count
            let runStart = cursor
            let runEnd = cursor + runLen
            cursor = runEnd

            if runEnd <= start {
                updated.append(run)
                continue
            }
            if runStart >= end {
                if !insertedDone {
                    updated.append(StyleRun(text: inserted, style: "typing"))
                    insertedDone = true
                }
                updated.append(run)
                continue
            }
            let units = Array(run.text.utf16)
            let localStart = max(0, start - runStart)
            let localEnd = min(runLen, end - runStart)
            if localStart > 0 {
                let prefix = String(utf16CodeUnits: Array(units[0..<localStart]), count: localStart)
                updated.append(StyleRun(text: prefix, style: run.style))
            }
            if !insertedDone {
                updated.append(StyleRun(text: inserted, style: run.style))
                insertedDone = true
            }
            if localEnd < runLen {
                let suffixUnits = Array(units[localEnd..<runLen])
                let suffix = String(utf16CodeUnits: suffixUnits, count: suffixUnits.count)
                updated.append(StyleRun(text: suffix, style: run.style))
            }
        }
        if !insertedDone {
            updated.append(StyleRun(text: inserted, style: "typing"))
        }
        runs = updated
    }

    func applyReplacement(_ replacement: String, recordUndo: Bool) -> Bool {
        guard let selection,
              let next = DirectDeliveryEngine.expectedTextAfterInsertion(
                  baseline: text,
                  selectionStart: selection.location,
                  selectionLength: selection.length,
                  inserted: replacement
              ) else {
            return false
        }
        if recordUndo { pushUndo() }
        replaceInRuns(range: selection, with: replacement)
        text = next
        self.selection = UTF16Selection(location: selection.location + replacement.utf16.count, length: 0)
        return true
    }

    func makeEnvironment(pasteboard: FakePasteboard) -> DirectDeliveryEnvironment {
        DirectDeliveryEnvironment(
            inspectLiveField: { [self] in
                inspectCount += 1
                onBeforeInspect?(inspectCount)
                return LiveFieldCheck(
                    accessibilityTrusted: accessibilityTrusted,
                    frontmostPid: frontmostPid,
                    frontmostBundleId: frontmostBundleId,
                    hasFocusedElement: hasFocusedElement,
                    isSecure: isSecure,
                    isEnabled: isEnabled,
                    isEditable: isEditable,
                    role: role,
                    elementTokenMatch: elementTokenMatch,
                    rangeMatch: rangeMatch,
                    currentRange: visible.selection,
                    baselineText: exposeBaselineText ? visible.text : nil,
                    ignoresSelectedTextWrites: ignoresSelectedTextWrites,
                    windowMatch: windowMatch,
                    accessibilityTimedOut: accessibilityTimedOut,
                    selectedTextSettable: selectedTextSettable
                )
            },
            expectedText: { baseline, sel, inserted in
                DirectDeliveryEngine.expectedTextAfterInsertion(
                    baseline: baseline,
                    selectionStart: sel.location,
                    selectionLength: sel.length,
                    inserted: inserted
                )
            },
            writeSelectedText: { [self] inserted in
                axWriteCount += 1
                if let forced = axSelectedTextResult {
                    return forced
                }
                events.append(.axWriteDispatch)
                if let partial = partialAXValueOverride {
                    pushUndo()
                    text = partial
                    return .succeeded
                }
                if !dropAXValueMutation {
                    guard applyReplacement(inserted, recordUndo: true) else {
                        return .failedBeforeWrite(reason: "Invalid range.")
                    }
                }
                onAfterAXWrite?(self, pasteboard)
                return .succeeded
            },
            writeUnicodeChunk: { [self] chunk, expectedSelection in
                let idx = unicodeChunksReceived.count
                unicodeChunksReceived.append(chunk)
                unicodeExpectedSelections.append(expectedSelection)
                if let failIdx = unicodeFailOnChunkIndex, failIdx == idx {
                    return unicodeFailResult
                }
                if let forced = unicodeResult {
                    return forced
                }
                // The live adapter types only while Accessibility reports the expected caret.
                guard visible.selection == expectedSelection else {
                    return .failedBeforeWrite(reason: "Caret position changed before typing.")
                }
                events.append(.unicodeDispatch)
                beginLag()
                // Group contiguous chunks into one undo step only when single chunk.
                let startUndoGroup = (idx == 0)
                guard applyReplacement(chunk, recordUndo: startUndoGroup) else {
                    return .uncertainAfterAttempt(reason: "Chunk range failed.", mayBePartial: true)
                }
                onAfterUnicodeChunk?(self, pasteboard, idx)
                return .succeeded
            },
            readValue: { [self] in
                readValueCount += 1
                if isSecure { readValueWhileSecure = true }
                guard !isSecure else { return nil }
                if !readbackOverrides.isEmpty { return readbackOverrides.removeFirst() }
                return exposeBaselineText ? visible.text : nil
            },
            currentClipboardChangeCount: {
                pasteboard.changeCount
            },
            copyTextOnce: { pbText in
                pasteboard.writeOnce(pbText)
            },
            clipboardHasText: { count in
                pasteboard.hasText(changeCount: count)
            },
            postCommandV: { [self] in
                guard !failCommandV else { return false }
                commandVCount += 1
                beginLag()
                if !dropCommandVMutation, case .plainText(let pbText) = pasteboard.payload {
                    _ = applyReplacement(pbText, recordUndo: true)
                }
                return true
            },
            sleep: { [self] seconds in
                sleepCount += 1
                sleepCalls.append(seconds)
                onBeforeSleep?(self, pasteboard, sleepCount)
            },
            onEvent: { [self] event in
                events.append(event)
            },
            clipboardLease: pasteboard.lease,
            confirmPasteInBackground: { [self] expected, _ in backgroundConfirmations.append(expected) }
        )
    }
}

func makeTarget(
    appName: String? = "TextEdit",
    pid: Int32 = 42,
    bundleId: String? = "com.example.editor",
    isSelfApp: Bool = false,
    isSecure: Bool = false,
    hadElement: Bool = true,
    hadSelectedRange: Bool = true
) -> DirectTargetSnapshot {
    DirectTargetSnapshot(
        appName: appName,
        pid: pid,
        bundleId: bundleId,
        isSelfApp: isSelfApp,
        isSecure: isSecure,
        hadElement: hadElement,
        hadSelectedRange: hadSelectedRange
    )
}

func deliver(
    _ text: String,
    into field: FakeField,
    pasteboard: FakePasteboard,
    target: DirectTargetSnapshot? = makeTarget(),
    allowAutoInsert: Bool = true,
    copyToClipboard: Bool = false,
    initialClipboardChangeCount: Int? = nil
) -> DirectDeliveryResult {
    DirectDeliveryEngine.deliver(
        request: DirectDeliveryRequest(
            text: text,
            target: target,
            allowAutoInsert: allowAutoInsert,
            copyToClipboard: copyToClipboard,
            initialClipboardChangeCount: initialClipboardChangeCount
        ),
        env: field.makeEnvironment(pasteboard: pasteboard)
    )
}

func deliver(
    _ text: String,
    into field: FakeField,
    pasteboard: FakePasteboard,
    target: DirectTargetSnapshot? = makeTarget(),
    allowAutoInsert: Bool = true,
    policy: ClipboardPolicy,
    initialClipboardChangeCount: Int? = nil,
    secureInputActive: Bool = false
) -> DirectDeliveryResult {
    DirectDeliveryEngine.deliver(
        request: DirectDeliveryRequest(
            text: text,
            target: target,
            allowAutoInsert: allowAutoInsert,
            clipboardPolicy: policy,
            initialClipboardChangeCount: initialClipboardChangeCount,
            secureInputActive: secureInputActive
        ),
        env: field.makeEnvironment(pasteboard: pasteboard)
    )
}

// MARK: - 1. Safe direct insertion with copy off across all 4 clipboard seed types

let seedPayloads: [(String, FakeClipboardPayload)] = [
    ("plain text", .plainText("KEEP-ME")),
    ("rich text", .richText(Data("{\\rtf1\\ansi KEEP-RICH}".utf8))),
    ("image", .image(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))),
    ("file reference", .fileURL("file:///tmp/keep-me.pdf")),
]

for (label, seed) in seedPayloads {
    let field = FakeField.styledFixture()
    let pb = FakePasteboard(payload: seed, changeCount: 77)
    let res = deliver("blue seven", into: field, pasteboard: pb, copyToClipboard: false)

    expect(res.outcome == .inserted, "copy off (\(label)): outcome is inserted", "\(res)")
    expect(res.inserted, "copy off (\(label)): inserted is true")
    expect(res.insertionStatus == .confirmed, "copy off (\(label)): insertionStatus is confirmed")
    expect(res.insertionMethod == .axSelectedText, "copy off (\(label)): used AX selected text")
    expect(res.clipboardStatus == .notRequested, "copy off (\(label)): clipboardStatus is notRequested")
    expect(!res.copiedToClipboard, "copy off (\(label)): copiedToClipboard is false")
    expect(!res.manualPasteRequired, "copy off (\(label)): manualPasteRequired is false")
    expect(!res.draftMayBePartial, "copy off (\(label)): draftMayBePartial is false")
    expect(field.text == "left blue seven right", "copy off (\(label)): exact replacement text", field.text)
    expect(field.runs.first == StyleRun(text: "left ", style: "bold"), "copy off (\(label)): left formatting untouched")
    expect(field.runs.last == StyleRun(text: " right", style: "underline"), "copy off (\(label)): right formatting untouched")
    expect(pb.writeCount == 0, "copy off (\(label)): zero pasteboard writes", "\(pb.writeCount)")
    expect(pb.changeCount == 77, "copy off (\(label)): pasteboard changeCount unchanged")
    expect(pb.payload == seed, "copy off (\(label)): pasteboard contents unchanged")
    expect(field.commandVCount == 0, "copy off (\(label)): zero Command-V")
    expect(field.axWriteCount == 1, "copy off (\(label)): exactly one AX write")
    expect(field.unicodeChunksReceived.isEmpty, "copy off (\(label)): zero Unicode fallback")
    assertNoClipboardPromise(res, "copy off (\(label))")

    field.undo()
    expect(field.text == "left OLD right", "copy off (\(label)): one undo restores original", field.text)
    expect(field.runs == FakeField.styledFixture().runs, "copy off (\(label)): one undo restores exact formatting")
}

// MARK: - 2. Empty selection, non-ASCII, emoji, multilingual, multiline, long transcript

do {
    let field = FakeField(
        text: "left  right",
        selection: UTF16Selection(location: 5, length: 0),
        runs: [StyleRun(text: "left  right", style: "plain")]
    )
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    let res = deliver("blue seven", into: field, pasteboard: pb, copyToClipboard: false)
    expect(res.inserted && field.text == "left blue seven right", "empty selection inserts cleanly", field.text)
    expect(pb.writeCount == 0 && field.commandVCount == 0, "empty selection leaves clipboard untouched")
    field.undo()
    expect(field.text == "left  right", "empty selection single undo restores original")
}

do {
    let phrase = "नमस्ते 🙂 café ನಮಸ್ಕಾರ"
    let field = FakeField.styledFixture()
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    let res = deliver(phrase, into: field, pasteboard: pb, copyToClipboard: false)
    expect(res.inserted && field.text == "left \(phrase) right", "non-ASCII phrase inserts cleanly", field.text)
    expect(pb.writeCount == 0 && field.commandVCount == 0, "non-ASCII leaves clipboard untouched")
    field.undo()
    expect(field.text == "left OLD right", "non-ASCII single undo restores original")
}

do {
    let multiline = "first line\nsecond line\nthird line"
    let field = FakeField.styledFixture()
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    let res = deliver(multiline, into: field, pasteboard: pb, copyToClipboard: false)
    expect(res.inserted && field.text == "left \(multiline) right", "multiline AX insertion succeeds atomically")
    expect(pb.writeCount == 0 && field.commandVCount == 0, "multiline AX leaves clipboard untouched")
}

do {
    let longText = String(repeating: "blue seven green nine ", count: 70)
    let field = FakeField.styledFixture()
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    let res = deliver(longText, into: field, pasteboard: pb, copyToClipboard: false)
    expect(res.inserted && field.text == "left \(longText) right", "long transcript AX insertion succeeds")
    expect(pb.writeCount == 0 && field.commandVCount == 0, "long transcript AX leaves clipboard untouched")
}

// MARK: - 3. UTF-16 offset math

expect(
    DirectDeliveryEngine.expectedTextAfterInsertion(baseline: "left OLD right", selectionStart: 5, selectionLength: 3, inserted: "blue seven")
        == "left blue seven right",
    "UTF-16 splice replaces selected ASCII"
)
expect(
    DirectDeliveryEngine.expectedTextAfterInsertion(baseline: "🙂 नमस्ते ok", selectionStart: 9, selectionLength: 0, inserted: "!")
        == "🙂 नमस्ते! ok",
    "UTF-16 splice counts non-BMP emoji and Devanagari"
)
expect(
    DirectDeliveryEngine.expectedTextAfterInsertion(baseline: "🙂 ok", selectionStart: 1, selectionLength: 0, inserted: "x") == nil,
    "UTF-16 splice rejects surrogate-pair interior"
)
expect(
    DirectDeliveryEngine.expectedTextAfterInsertion(baseline: "short", selectionStart: -1, selectionLength: 0, inserted: "x") == nil
        && DirectDeliveryEngine.expectedTextAfterInsertion(baseline: "short", selectionStart: 2, selectionLength: 9, inserted: "x") == nil
        && DirectDeliveryEngine.expectedTextAfterInsertion(baseline: "short", selectionStart: 0, selectionLength: -1, inserted: "x") == nil,
    "UTF-16 splice rejects negative and out-of-bounds ranges"
)

// MARK: - 4. Unicode keyboard fallback when AX is demonstrably unsupported before writing

do {
    let field = FakeField.styledFixture()
    field.axSelectedTextResult = .unsupportedBeforeWrite(reason: "AXSelectedText unsupported.")
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"), changeCount: 33)
    let res = deliver("blue seven", into: field, pasteboard: pb, copyToClipboard: false)

    expect(res.inserted && res.insertionMethod == .unicodeKeyboard, "AX unsupported -> Unicode fallback succeeds", "\(res)")
    expect(field.text == "left blue seven right", "Unicode fallback produces exact result", field.text)
    expect(field.commandVCount == 0, "Unicode fallback never sends Command-V")
    expect(pb.writeCount == 0 && pb.changeCount == 33, "Unicode fallback leaves clipboard untouched")
    assertNoClipboardPromise(res, "Unicode fallback copy off")
    field.undo()
    expect(field.text == "left OLD right", "Unicode single-event undo restores original")
}

do {
    let nonAscii = "café नमस्ते 🙂🚀 hello world"
    let chunks = DirectDeliveryEngine.unicodeChunks(for: nonAscii)
    expect(chunks != nil && !chunks!.isEmpty, "Unicode chunker accepts multilingual + emoji text")
    expect(chunks?.joined() == nonAscii, "Unicode chunks reassemble losslessly")
    expect(chunks?.allSatisfy { $0.utf16.count <= DirectDeliveryEngine.defaultUnicodeChunkMaxUTF16 } == true, "all Unicode chunks fit max UTF-16 limit")

    let field = FakeField.styledFixture()
    field.axSelectedTextResult = .unsupportedBeforeWrite(reason: "AXSelectedText unsupported.")
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    let res = deliver(nonAscii, into: field, pasteboard: pb, copyToClipboard: false)
    expect(res.inserted && res.insertionMethod == .unicodeKeyboard, "Unicode fallback handles multi-chunk non-ASCII")
    expect(field.text == "left \(nonAscii) right", "multi-chunk Unicode text matches exactly", field.text)
    expect(field.unicodeChunksReceived.count == chunks?.count, "sent exact chunk count")
    expect(pb.writeCount == 0 && field.commandVCount == 0, "multi-chunk Unicode never touches clipboard")
}

for unsafe in ["", "line1\nline2", "a\rb", "a\tb", "a\u{2028}b", "a\u{2029}b", "a\u{FFFC}b", "a\u{001B}b", String(repeating: "x", count: 201)] {
    expect(DirectDeliveryEngine.unicodeChunks(for: unsafe) == nil, "Unicode chunker rejects unsafe text (\(unsafe.debugDescription))")
}

do {
    let field = FakeField.styledFixture()
    field.axSelectedTextResult = .unsupportedBeforeWrite(reason: "AXSelectedText unsupported.")
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    let res = deliver("line1\nline2", into: field, pasteboard: pb, copyToClipboard: false)
    expect(res.outcome == .manualOnly && res.recoverableDraftAvailable, "multiline without AX + copy off -> recoverable manualOnly")
    expect(field.unicodeChunksReceived.isEmpty && field.commandVCount == 0 && pb.writeCount == 0, "multiline without AX posts nothing and copies nothing")
    assertNoClipboardPromise(res, "multiline unsupported copy off")
}

do {
    // Target loses focus right after AX returns unsupportedBeforeWrite.
    let field = FakeField.styledFixture()
    field.axSelectedTextResult = .unsupportedBeforeWrite(reason: "AXSelectedText unsupported.")
    field.onBeforeInspect = { count in
        if count == 2 { field.frontmostPid = 999 }
    }
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    let res = deliver("blue seven", into: field, pasteboard: pb, copyToClipboard: false)
    expect(res.outcome == .manualOnly, "focus lost before Unicode fallback -> manualOnly")
    expect(field.unicodeChunksReceived.isEmpty && pb.writeCount == 0 && field.commandVCount == 0, "focus lost before Unicode posts nothing")
}

do {
    // Focus moves after chunk 0 -> partial write! Stop immediately, no copy, no retry, no ⌘V.
    let field = FakeField.styledFixture()
    field.axSelectedTextResult = .unsupportedBeforeWrite(reason: "AXSelectedText unsupported.")
    field.onAfterUnicodeChunk = { f, _, idx in
        if idx == 0 { f.frontmostPid = 999 }
    }
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    let res = deliver("0123456789abcdefXYZ", into: field, pasteboard: pb, copyToClipboard: false)
    expect(res.outcome == .unconfirmed && res.draftMayBePartial, "focus lost mid-Unicode -> unconfirmed partial")
    expect(field.unicodeChunksReceived.count == 1, "stopped after chunk 0")
    expect(pb.writeCount == 0 && field.commandVCount == 0, "mid-Unicode failure never copies or sends Command-V")
    assertNoClipboardPromise(res, "mid-Unicode partial")
}

do {
    // Chunk 1 fails after chunk 0 landed -> partial write even with copyToClipboard == true!
    // (With copying on, typing is used only when a newer user copy rules out the paste.)
    let field = FakeField.styledFixture()
    field.axSelectedTextResult = .unsupportedBeforeWrite(reason: "AXSelectedText unsupported.")
    field.unicodeFailOnChunkIndex = 1
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    let res = deliver("0123456789abcdefXYZ", into: field, pasteboard: pb, copyToClipboard: true, initialClipboardChangeCount: 9)
    expect(res.outcome == .unconfirmed && res.draftMayBePartial, "chunk 1 failure -> unconfirmed partial")
    expect(field.unicodeChunksReceived.count == 2, "stopped at failing chunk 1")
    expect(
        field.unicodeExpectedSelections == [
            UTF16Selection(location: 5, length: 3),
            UTF16Selection(location: 21, length: 0),
        ],
        "Unicode chunks receive exact expected selections",
        "\(field.unicodeExpectedSelections)"
    )
    expect(pb.writeCount == 0 && field.commandVCount == 0, "chunk 1 failure never auto-copies or sends Command-V")
}

do {
    // Caret moves within the same field after chunk 0 -> stop immediately, do NOT type chunk 1!
    let field = FakeField.styledFixture()
    field.axSelectedTextResult = .unsupportedBeforeWrite(reason: "AXSelectedText unsupported.")
    field.onAfterUnicodeChunk = { f, _, idx in
        if idx == 0 { f.selection = UTF16Selection(location: 0, length: 0) }
    }
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    let res = deliver("0123456789abcdefXYZ", into: field, pasteboard: pb, copyToClipboard: false)
    expect(res.outcome == .unconfirmed && res.draftMayBePartial, "caret moved within same field -> unconfirmed partial")
    expect(field.unicodeChunksReceived.count == 1, "stopped typing after caret moved inside same field")
    expect(res.detail.lowercased().contains("cursor moved"), "reports cursor moved", res.detail)
    expect(pb.writeCount == 0 && field.commandVCount == 0, "caret move mid-Unicode never copies or sends Command-V")
    assertNoClipboardPromise(res, "caret moved mid-Unicode")
}

do {
    // Caret becomes non-empty selection after chunk 0 -> stop immediately!
    let field = FakeField.styledFixture()
    field.axSelectedTextResult = .unsupportedBeforeWrite(reason: "AXSelectedText unsupported.")
    field.onAfterUnicodeChunk = { f, _, idx in
        if idx == 0 { f.selection = UTF16Selection(location: 21, length: 2) }
    }
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    let res = deliver("0123456789abcdefXYZ", into: field, pasteboard: pb, copyToClipboard: false)
    expect(res.outcome == .unconfirmed && res.draftMayBePartial && field.unicodeChunksReceived.count == 1, "unexpected non-empty selection stops mid-Unicode")
}

do {
    // Caret fails to advance after chunk 0 (still at startSelection) -> unverified progress, stop!
    let field = FakeField.styledFixture()
    field.axSelectedTextResult = .unsupportedBeforeWrite(reason: "AXSelectedText unsupported.")
    field.onAfterUnicodeChunk = { f, _, idx in
        if idx == 0 { f.selection = UTF16Selection(location: 5, length: 3) }
    }
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    let res = deliver("0123456789abcdefXYZ", into: field, pasteboard: pb, copyToClipboard: true, initialClipboardChangeCount: 9)
    expect(res.outcome == .unconfirmed && res.draftMayBePartial && field.unicodeChunksReceived.count == 1, "unadvanced caret stops mid-Unicode")
    expect(res.detail.lowercased().contains("did not advance"), "reports caret did not advance", res.detail)
    expect(pb.writeCount == 0 && field.commandVCount == 0, "unadvanced caret never copies or sends Command-V")
}

do {
    // Caret becomes unreadable (nil) after chunk 0 -> unverified progress, stop!
    let field = FakeField.styledFixture()
    field.axSelectedTextResult = .unsupportedBeforeWrite(reason: "AXSelectedText unsupported.")
    field.onAfterUnicodeChunk = { f, _, idx in
        if idx == 0 { f.selection = nil }
    }
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    let res = deliver("0123456789abcdefXYZ", into: field, pasteboard: pb, copyToClipboard: false)
    expect(res.outcome == .unconfirmed && res.draftMayBePartial && field.unicodeChunksReceived.count == 1, "unreadable caret stops mid-Unicode")
    expect(pb.writeCount == 0 && field.commandVCount == 0, "unreadable caret never copies or sends Command-V")
}

do {
    // Live secure field never reads AXValue even if element and range match.
    let field = FakeField.styledFixture()
    field.isSecure = true
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    let res = deliver("blue seven", into: field, pasteboard: pb, copyToClipboard: false)
    expect(res.outcome == .manualOnly && !field.readValueWhileSecure && field.readValueCount == 0, "live secure field never reads AXValue")
}

// MARK: - 5. Hard safety blocks (copy off)

let blocks: [(String, DirectTargetSnapshot?, Bool, (FakeField) -> Void)] = [
    ("allowAutoInsert false", makeTarget(), false, { _ in }),
    ("no target", nil, true, { _ in }),
    ("self app", makeTarget(isSelfApp: true), true, { _ in }),
    ("target secure", makeTarget(isSecure: true), true, { _ in }),
    ("live secure", makeTarget(), true, { $0.isSecure = true }),
    ("AX untrusted", makeTarget(), true, { $0.accessibilityTrusted = false }),
    ("PID changed", makeTarget(), true, { $0.frontmostPid = 999 }),
    ("bundle ID changed", makeTarget(), true, { $0.frontmostBundleId = "com.other.app" }),
    ("element different", makeTarget(), true, { $0.elementTokenMatch = .different }),
    ("range different", makeTarget(), true, { $0.rangeMatch = .different }),
    ("element unreadable", makeTarget(), true, { $0.elementTokenMatch = .unreadable }),
    ("range unreadable", makeTarget(), true, { $0.rangeMatch = .unreadable }),
    ("no focused element", makeTarget(), true, { $0.hasFocusedElement = false }),
    ("disabled field", makeTarget(), true, { $0.isEnabled = false }),
    ("non-editable field", makeTarget(), true, { $0.isEditable = false }),
    ("static text role", makeTarget(), true, { $0.role = "AXStaticText" }),
    ("AXGroup without isEditable", makeTarget(), true, { $0.role = "AXGroup"; $0.isEditable = nil }),
]

for (name, target, allow, mutate) in blocks {
    let field = FakeField.styledFixture()
    mutate(field)
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"), changeCount: 55)
    let res = deliver("blue seven", into: field, pasteboard: pb, target: target, allowAutoInsert: allow, copyToClipboard: false)
    expect(res.outcome == .manualOnly, "block (\(name)): manualOnly", "\(res)")
    expect(!res.inserted && !res.copiedToClipboard, "block (\(name)): not inserted and not copied")
    expect(field.axWriteCount == 0 && field.unicodeChunksReceived.isEmpty && field.commandVCount == 0, "block (\(name)): zero writes/events")
    expect(pb.writeCount == 0 && pb.changeCount == 55, "block (\(name)): clipboard untouched")
    expect(res.recoverableDraftAvailable, "block (\(name)): draft remains recoverable")
    assertNoClipboardPromise(res, "block (\(name))")
}

do {
    // Editable AXGroup (web contenteditable) IS allowed when isEditable == true.
    let field = FakeField.styledFixture()
    field.role = "AXGroup"
    field.isEditable = true
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    let res = deliver("blue seven", into: field, pasteboard: pb, copyToClipboard: false)
    expect(res.inserted && pb.writeCount == 0, "editable AXGroup inserts directly without clipboard")
}

do {
    // Empty text and no-op replacement make no writes.
    let field = FakeField.styledFixture()
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    let emptyRes = deliver("", into: field, pasteboard: pb, copyToClipboard: false)
    expect(emptyRes.outcome == .manualOnly && field.axWriteCount == 0 && pb.writeCount == 0, "empty transcript writes nothing")

    let noopRes = deliver("OLD", into: field, pasteboard: pb, copyToClipboard: false)
    expect(noopRes.outcome == .manualOnly && field.axWriteCount == 0 && pb.writeCount == 0, "no-op replacement writes nothing")
}

do {
    // Invalid selection range stops before writing.
    let field = FakeField.styledFixture()
    field.selection = UTF16Selection(location: 99, length: 3)
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    let res = deliver("blue seven", into: field, pasteboard: pb, copyToClipboard: false)
    expect(res.outcome == .manualOnly && field.axWriteCount == 0 && pb.writeCount == 0 && field.commandVCount == 0, "out-of-bounds range stops before writing")
}

// MARK: - 6. Uncertain / partial AX outcomes stop immediately (even when copyToClipboard == true)

do {
    let field = FakeField.styledFixture()
    field.axSelectedTextResult = .uncertainAfterAttempt(reason: "AX timed out.", mayBePartial: true)
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    let res = deliver("blue seven", into: field, pasteboard: pb, copyToClipboard: true)
    expect(res.outcome == .unconfirmed && res.draftMayBePartial, "uncertain AX error -> unconfirmed partial")
    expect(field.unicodeChunksReceived.isEmpty && field.commandVCount == 0 && pb.writeCount == 0, "uncertain AX error never retries, copies, or pastes")
}

do {
    let field = FakeField.styledFixture()
    field.partialAXValueOverride = "left blue right"
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    let res = deliver("blue seven", into: field, pasteboard: pb, copyToClipboard: true)
    expect(res.outcome == .unconfirmed && res.draftMayBePartial, "unexpected readback -> unconfirmed partial")
    expect(field.axWriteCount == 1 && field.unicodeChunksReceived.isEmpty && field.commandVCount == 0 && pb.writeCount == 0, "partial write never retries, copies, or pastes")
}

do {
    let field = FakeField.styledFixture()
    field.dropAXValueMutation = true
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    let res = deliver("blue seven", into: field, pasteboard: pb, copyToClipboard: true)
    expect(res.outcome == .unconfirmed && !res.draftMayBePartial, "unchanged readback after AX .success outside Chromium -> unconfirmed")
    expect(field.axWriteCount == 1 && field.unicodeChunksReceived.isEmpty && field.commandVCount == 0 && pb.writeCount == 0, "unchanged AX .success never falls back or copies")
}

do {
    let field = FakeField.styledFixture()
    field.exposeBaselineText = false
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    let res = deliver("blue seven", into: field, pasteboard: pb, copyToClipboard: false)
    expect(res.outcome == .unconfirmed && res.insertionMethod == .axSelectedText, "unreadable baseline -> honest unconfirmed")
    expect(pb.writeCount == 0 && field.commandVCount == 0, "unreadable baseline never copies or sends Command-V")
    assertNoClipboardPromise(res, "unreadable baseline copy off")
}

// MARK: - 6b. Chromium/Electron fields: AX selected-text writes are accepted but never applied

// Only Chromium web content exposes both markers; Chrome's native fields don't drop the AX write.
expect(DirectDeliveryEngine.isChromiumWebContent(hasChromeAXNodeId: true, hasStartTextMarker: true),
       "both Chromium web markers -> skip AX selected-text write")
for (hasNodeId, hasStartMarker) in [(true, false), (false, true), (false, false)] {
    expect(!DirectDeliveryEngine.isChromiumWebContent(hasChromeAXNodeId: hasNodeId, hasStartTextMarker: hasStartMarker),
           "Chrome marker combination (\(hasNodeId), \(hasStartMarker)) -> keep direct AX write")
}

for id in ["com.brave.Browser", "com.brave.Browser.nightly", "com.brave.Browser.app.abcdef", "com.google.Chrome", "com.microsoft.edgemac.Beta"] {
    expect(DirectDeliveryEngine.isChromiumBrowser(id), "\(id) is a Chromium browser")
}
for id in [nil, "com.apple.Safari", "org.mozilla.firefox", "com.google.chromeremotedesktop", "com.apple.TextEdit"] as [String?] {
    expect(!DirectDeliveryEngine.isChromiumBrowser(id), "\(id ?? "no bundle") is not a Chromium browser")
}

/// Walks a list of roles, field first. A nil role is an ancestor that did not answer.
func searchRoles(_ roles: [String?], maxDepth: Int = 100, readsBeforeExpiry: Int = .max) -> (result: DirectDeliveryEngine.WebAreaSearch, roleReads: Int) {
    var reads = 0
    let result = DirectDeliveryEngine.searchWebArea(
        from: 0,
        maxDepth: maxDepth,
        isExpired: { reads >= readsBeforeExpiry },
        role: { reads += 1; return roles[$0] },
        parent: { $0 + 1 < roles.count ? $0 + 1 : nil }
    )
    return (result, reads)
}
let deepGroups = [String?](repeating: "AXGroup", count: 60)
expect(searchRoles(["AXTextArea"] + deepGroups + ["AXWebArea", "AXWindow"]).result == .inside, "deeply nested contenteditable -> inside a page")
expect(searchRoles(["AXTextArea", "AXToolbar", "AXGroup", "AXWebArea"]).result == .inside, "toolbar inside a page -> inside a page")
expect(searchRoles(["AXWebArea", "AXWindow"]).result == .inside, "editable page itself -> inside a page")
expect(searchRoles(["AXTextField", "AXGroup", "AXToolbar", "AXGroup", "AXWindow", "AXApplication"]).result == .outside, "address bar -> outside any page")
expect(searchRoles(["AXTextArea", nil, "AXWebArea"]).result == .unknown, "ancestor without an answer -> unknown")
expect(searchRoles(["AXTextArea", "AXGroup"]).result == .unknown, "chain ends before a window -> unknown")
do {
    let endless = searchRoles([String?](repeating: "AXGroup", count: 500), maxDepth: 100)
    expect(endless.result == .unknown && endless.roleReads == 100, "very deep tree -> bounded", "\(endless)")
    let slow = searchRoles(["AXTextArea"] + deepGroups + ["AXWebArea"], readsBeforeExpiry: 3)
    expect(slow.result == .unknown && slow.roleReads == 3, "time budget used up -> stops", "\(slow)")
}

/// (node ID, start marker, text field, Chromium browser, search result) -> ignores AX writes, searched
typealias WebFieldCase = (String, Bool, Bool, Bool, Bool, DirectDeliveryEngine.WebAreaSearch, Bool, Bool)
let webFieldCases: [WebFieldCase] = [
    ("both markers", true, true, true, true, .outside, true, false),
    ("web field, start marker unread", true, false, true, true, .inside, true, true),
    ("web field, node ID unread", false, false, true, true, .inside, true, true),
    ("Electron web field, start marker unread", true, false, true, false, .inside, true, true),
    ("native address bar", true, false, true, true, .outside, false, true),
    ("native file panel in a browser", false, false, true, true, .outside, false, true),
    ("browser did not answer", false, false, true, true, .unknown, true, true),
    ("native app", false, false, true, false, .inside, false, false),
    ("browser control that is not a text field", true, false, false, true, .inside, false, false),
]
for (label, nodeId, marker, isTextField, isBrowser, search, ignores, searches) in webFieldCases {
    var searchCount = 0
    let result = DirectDeliveryEngine.ignoresSelectedTextWrites(
        hasChromeAXNodeId: nodeId,
        hasStartTextMarker: marker,
        isTextField: isTextField,
        isChromiumBrowser: { isBrowser },
        searchWebArea: { searchCount += 1; return search }
    )
    expect(result == ignores && searchCount == (searches ? 1 : 0), "\(label) -> \(ignores ? "no" : "keep") direct AX write", "\(result), \(searchCount) searches")
}

/// A web field that would drop an AX write and shows edits in Accessibility late.
func webField(axLagSleeps: Int = 7) -> FakeField {
    let field = FakeField.styledFixture()
    field.ignoresSelectedTextWrites = true
    field.dropAXValueMutation = true
    field.axLagSleeps = axLagSleeps
    return field
}

let webShort = "blue seven"
let webChunked = "blue seven green, then 🙂🚀 cafe\u{0301} नमस्ते and a few more words"
let webLong = String(repeating: "blue seven green nine ", count: 70)
let webMultiline = "first line\nsecond line"
expect((DirectDeliveryEngine.unicodeChunks(for: webChunked)?.count ?? 0) >= 4, "web chunked fixture spans several chunks")

for (label, text) in [("short", webShort), ("chunked", webChunked)] {
    let name = "web \(label), copy off"
    let field = webField()
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"), changeCount: 10)
    let res = deliver(text, into: field, pasteboard: pb, copyToClipboard: false, initialClipboardChangeCount: 10)
    expect(res.outcome == .inserted && res.insertionMethod == .unicodeKeyboard, "\(name): typed and confirmed", "\(res)")
    expect(field.text == "left \(text) right", "\(name): selection replaced exactly once", field.text)
    expect(field.axWriteCount == 0, "\(name): zero AX setter calls")
    expect(!res.detail.contains("Check the field") && !res.manualPasteRequired && !res.draftMayBePartial, "\(name): no misleading warning", res.detail)
    expect(pb.writeCount == 0 && pb.changeCount == 10 && field.commandVCount == 0, "\(name): clipboard untouched and zero Command-V")
    assertNoClipboardPromise(res, name)
}

for (label, text) in [("long", webLong), ("multiline", webMultiline)] {
    let name = "web \(label), copy off"
    let field = webField()
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"), changeCount: 10)
    let res = deliver(text, into: field, pasteboard: pb, copyToClipboard: false, initialClipboardChangeCount: 10)
    expect(res.outcome == .manualOnly && res.manualPasteRequired && res.recoverableDraftAvailable, "\(name): ready to copy", "\(res)")
    expect(res.headline == "Not inserted — ready to copy" && res.detail.contains("cannot be typed safely"), "\(name): says why it was not typed", res.detail)
    expect(field.text == "left OLD right" && field.axWriteCount == 0 && field.unicodeChunksReceived.isEmpty && field.commandVCount == 0, "\(name): field untouched")
    expect(pb.writeCount == 0 && pb.changeCount == 10, "\(name): clipboard never written")
    assertNoClipboardPromise(res, name)
}

for (label, text) in [("short", webShort), ("chunked", webChunked), ("long", webLong), ("multiline", webMultiline)] {
    let name = "web \(label), copy on"
    let field = webField()
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"), changeCount: 10)
    let res = deliver(text, into: field, pasteboard: pb, copyToClipboard: true, initialClipboardChangeCount: 10)
    expect(res.outcome == .unconfirmed && res.insertionMethod == .commandV && res.copiedToClipboard, "\(name): pasted, not waiting for confirmation", "\(res)")
    expect(field.readValueCount == 0 && field.sleepCount == 1 && field.backgroundConfirmations.isEmpty, "\(name): returns right after Command-V")
    expect(pb.captureCount == 0 && pb.restoreCount == 0 && pb.payload == .plainText(text), "\(name): text stays on the clipboard")
    expect(field.text == "left \(text) right", "\(name): selection replaced exactly once")
    expect(pb.writeCount == 1 && field.commandVCount == 1, "\(name): one clipboard write and one Command-V")
    expect(field.axWriteCount == 0 && field.unicodeChunksReceived.isEmpty, "\(name): zero AX setter calls and zero typing")
}

do {
    // A newer user copy rules out pasting, but short text can still be typed.
    let field = webField()
    let pb = FakePasteboard(payload: .plainText("OLD-CLIP"), changeCount: 10)
    pb.simulateExternalCopy("NEWER-USER-COPY")
    let res = deliver(webShort, into: field, pasteboard: pb, copyToClipboard: true, initialClipboardChangeCount: 10)
    expect(res.inserted && res.insertionMethod == .unicodeKeyboard && res.clipboardStatus == .overwrittenByUser, "web short + newer user copy: typed instead of pasted", "\(res)")
    expect(pb.writeCount == 0 && pb.payload == .plainText("NEWER-USER-COPY") && field.commandVCount == 0, "web short + newer user copy: clipboard kept")

    let longField = webField()
    let longRes = deliver(webMultiline, into: longField, pasteboard: pb, copyToClipboard: true, initialClipboardChangeCount: 10)
    expect(longRes.outcome == .manualOnly && pb.writeCount == 0 && longField.commandVCount == 0 && longField.text == "left OLD right", "web multiline + newer user copy: nothing pasted", "\(longRes)")
}

do {
    let field = webField()
    field.dropCommandVMutation = true
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    let res = deliver(webShort, into: field, pasteboard: pb, copyToClipboard: true)
    expect(res.outcome == .unconfirmed && res.insertionMethod == .commandV, "web ignored Command-V: unconfirmed", "\(res)")
    expect(field.commandVCount == 1 && pb.writeCount == 1 && field.unicodeChunksReceived.isEmpty && field.axWriteCount == 0, "web ignored Command-V: no retry by any method")
}

// The target changes while the clipboard settles, right before Command-V.
let webPasteStops: [(String, (FakeField, FakePasteboard) -> Void)] = [
    ("app switched", { f, _ in f.frontmostPid = 999 }),
    ("field switched", { f, _ in f.elementTokenMatch = .different }),
    ("caret moved", { f, _ in f.rangeMatch = .different }),
    ("became secure", { f, _ in f.isSecure = true }),
    ("clipboard replaced", { _, pb in pb.simulateExternalCopy("USER-COPY") }),
]
for (label, change) in webPasteStops {
    let field = webField()
    field.onBeforeSleep = { f, pb, count in if count == 1 { change(f, pb) } }
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    let res = deliver(webShort, into: field, pasteboard: pb, copyToClipboard: true)
    expect(!res.inserted && field.text == "left OLD right" && field.commandVCount == 0 && field.unicodeChunksReceived.isEmpty && pb.writeCount == 1,
           "web paste stop (\(label)): nothing inserted", "\(res)")
}

// The target changes while waiting for the caret after the first typed chunk.
let webTypingStops: [(String, (FakeField) -> Void)] = [
    ("app switched", { $0.frontmostPid = 999 }),
    ("field switched", { $0.elementTokenMatch = .different }),
    ("became secure", { $0.isSecure = true }),
    ("caret jumped", { $0.axLagSleeps = 0; $0.clearLag(); $0.selection = UTF16Selection(location: 0, length: 0) }),
    ("caret unreadable", { $0.axLagSleeps = 0; $0.clearLag(); $0.selection = nil }),
]
for (label, change) in webTypingStops {
    let field = webField()
    field.onBeforeSleep = { f, _, count in if count == 3 { change(f) } }
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    let res = deliver(webChunked, into: field, pasteboard: pb, copyToClipboard: false)
    expect(res.outcome == .unconfirmed && res.draftMayBePartial, "web typing stop (\(label)): unconfirmed partial", "\(res)")
    expect(field.unicodeChunksReceived.count == 1 && field.sleepCount == 3 && pb.writeCount == 0 && field.commandVCount == 0,
           "web typing stop (\(label)): stops at once after chunk 0", "\(field.sleepCount)")
}

do {
    let field = webField(axLagSleeps: 1_000)
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    let res = deliver(webChunked, into: field, pasteboard: pb, copyToClipboard: false)
    expect(res.outcome == .unconfirmed && res.draftMayBePartial && res.detail.contains("did not advance"), "web caret never advances: unconfirmed partial", "\(res)")
    expect(field.unicodeChunksReceived.count == 1 && field.sleepCount == 40 && pb.writeCount == 0 && field.commandVCount == 0, "web caret never advances: bounded wait, one chunk")
}

for copy in [false, true] {
    let field = webField()
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    var env = field.makeEnvironment(pasteboard: pb)
    env.isCancelled = { field.sleepCount >= 1 }
    let res = DirectDeliveryEngine.deliver(
        request: DirectDeliveryRequest(text: webChunked, target: makeTarget(), allowAutoInsert: true, copyToClipboard: copy),
        env: env
    )
    expect(!res.inserted && field.unicodeChunksReceived.count == (copy ? 0 : 1) && field.commandVCount == 0 && field.sleepCount == 1,
           "web cancel, copy \(copy ? "on" : "off"): stops at once", "\(res)")
}

do {
    // The caret is current but the text lags, so readback first shows only the start of the text.
    let field = webField(axLagSleeps: 0)
    field.readbackOverrides = ["left blue seven green, right", "left blue seven green, then right"]
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    let res = deliver("blue seven green, then more", into: field, pasteboard: pb, copyToClipboard: false)
    expect(res.inserted && res.insertionMethod == .unicodeKeyboard, "typed text read back in part, then in full: confirmed", "\(res)")

    let wrong = webField(axLagSleeps: 0)
    wrong.readbackOverrides = ["left blue SEVEN right"]
    let wrongRes = deliver("blue seven green, then more", into: wrong, pasteboard: pb, copyToClipboard: false)
    expect(wrongRes.outcome == .unconfirmed && wrongRes.draftMayBePartial && wrong.readValueCount == 1, "unexpected text after typing: stops at once", "\(wrongRes)")

    let stuck = webField(axLagSleeps: 0)
    stuck.readbackOverrides = Array(repeating: "left blue seven right", count: 100)
    let stuckRes = deliver("blue seven green, then more", into: stuck, pasteboard: pb, copyToClipboard: false)
    expect(stuckRes.outcome == .unconfirmed && stuckRes.draftMayBePartial, "typed text stays incomplete: reported as partial", "\(stuckRes)")
}

// MARK: - 7. Newer user copy during transcription + copying ON semantics

do {
    let field = FakeField.styledFixture()
    let pb = FakePasteboard(payload: .plainText("OLD-CLIP"), changeCount: 10)
    // User copies newer text while transcription runs.
    pb.simulateExternalCopy("NEWER-USER-COPY")
    let res = deliver("blue seven", into: field, pasteboard: pb, copyToClipboard: false)
    expect(res.inserted && pb.writeCount == 0 && pb.payload == .plainText("NEWER-USER-COPY"), "copy off preserves newer user copy made during transcription")
}

do {
    // Copy ON + direct AX succeeds: exactly 1 clipboard write, 0 Command-V when changeCount unchanged.
    let field = FakeField.styledFixture()
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"), changeCount: 10)
    let res = deliver("blue seven", into: field, pasteboard: pb, copyToClipboard: true, initialClipboardChangeCount: 10)
    expect(res.inserted && res.insertionMethod == .axSelectedText, "copy on + AX: confirmed direct insert")
    expect(res.clipboardStatus == .written && res.copiedToClipboard, "copy on + AX: clipboard written")
    expect(pb.writeCount == 1 && pb.payload == .plainText("blue seven"), "copy on + AX: exactly one write")
    expect(field.commandVCount == 0, "copy on + AX: zero Command-V")
}

do {
    // Copy ON + user copied NEWER text during transcription (changeCount 10 -> 11) + AX succeeds:
    // Insertion succeeds, ZERO clipboard writes, newer user copy preserved!
    let field = FakeField.styledFixture()
    let pb = FakePasteboard(payload: .plainText("OLD-CLIP"), changeCount: 10)
    pb.simulateExternalCopy("NEWER-USER-COPY")
    let res = deliver("blue seven", into: field, pasteboard: pb, copyToClipboard: true, initialClipboardChangeCount: 10)
    expect(res.inserted && res.insertionMethod == .axSelectedText, "copy on + pre-existing newer copy + AX: insertion succeeds")
    expect(res.clipboardStatus == .overwrittenByUser && !res.copiedToClipboard, "copy on + pre-existing newer copy + AX: reports kept newer copy")
    expect(pb.writeCount == 0 && pb.payload == .plainText("NEWER-USER-COPY") && pb.changeCount == 11, "copy on + pre-existing newer copy + AX: zero writes")
}

do {
    // Copy ON + user copied NEWER text during transcription + focus moved / fallbackBeforeWrite:
    // ZERO clipboard writes, ZERO Command-V, newer user copy preserved!
    let field = FakeField.styledFixture()
    field.frontmostPid = 999
    let pb = FakePasteboard(payload: .plainText("OLD-CLIP"), changeCount: 10)
    pb.simulateExternalCopy("NEWER-USER-COPY")
    let res = deliver("blue seven", into: field, pasteboard: pb, copyToClipboard: true, initialClipboardChangeCount: 10)
    expect(res.outcome == .manualOnly && res.clipboardStatus == .overwrittenByUser && !res.copiedToClipboard, "copy on + pre-existing newer copy + fallback: manualOnly")
    expect(pb.writeCount == 0 && field.commandVCount == 0 && pb.payload == .plainText("NEWER-USER-COPY"), "copy on + pre-existing newer copy + fallback: zero writes and zero Command-V")
}

do {
    // Copy ON + user copied NEWER text during transcription + Command-V fallback branch:
    // ZERO clipboard writes, ZERO Command-V, newer user copy preserved!
    let field = FakeField.styledFixture()
    field.axSelectedTextResult = .unsupportedBeforeWrite(reason: "unsupported")
    let pb = FakePasteboard(payload: .plainText("OLD-CLIP"), changeCount: 10)
    pb.simulateExternalCopy("NEWER-USER-COPY")
    let res = deliver("line1\nline2", into: field, pasteboard: pb, copyToClipboard: true, initialClipboardChangeCount: 10)
    expect(res.outcome == .manualOnly && res.clipboardStatus == .overwrittenByUser && !res.copiedToClipboard, "copy on + pre-existing newer copy + Command-V branch: manualOnly")
    expect(pb.writeCount == 0 && field.commandVCount == 0 && pb.payload == .plainText("NEWER-USER-COPY"), "copy on + pre-existing newer copy + Command-V branch: zero writes and zero Command-V")
}

do {
    // Copy ON + user copied NEWER text during transcription + allowAutoInsert == false:
    let field = FakeField.styledFixture()
    let pb = FakePasteboard(payload: .plainText("OLD-CLIP"), changeCount: 10)
    pb.simulateExternalCopy("NEWER-USER-COPY")
    let res = deliver("blue seven", into: field, pasteboard: pb, allowAutoInsert: false, copyToClipboard: true, initialClipboardChangeCount: 10)
    expect(res.outcome == .manualOnly && res.clipboardStatus == .overwrittenByUser && pb.writeCount == 0 && pb.payload == .plainText("NEWER-USER-COPY"), "copy on + allowAutoInsert false preserves newer copy")
}

do {
    // Explicit Copy ignores prior clipboard change and always writes once.
    let field = FakeField.styledFixture()
    let pb = FakePasteboard(payload: .plainText("OLD-CLIP"), changeCount: 10)
    pb.simulateExternalCopy("NEWER-USER-COPY")
    let res = DirectDeliveryEngine.explicitCopy(text: "manual phrase", env: field.makeEnvironment(pasteboard: pb))
    expect(res.outcome == .copied && res.copiedToClipboard && pb.writeCount == 1 && pb.payload == .plainText("manual phrase"), "explicitCopy writes once even after external copy")
}

do {
    // Copy ON + direct AX succeeds + clipboard write FAILS: report only copy failure, never insert twice.
    let field = FakeField.styledFixture()
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"), changeCount: 10)
    pb.failNextWrite = true
    let res = deliver("blue seven", into: field, pasteboard: pb, copyToClipboard: true)
    expect(res.inserted && res.insertionStatus == .confirmed, "copy fail after AX insert: insertion stays confirmed")
    expect(res.clipboardStatus == .failed && !res.copiedToClipboard, "copy fail after AX insert: clipboardStatus is failed")
    expect(field.axWriteCount == 1 && field.unicodeChunksReceived.isEmpty && field.commandVCount == 0, "copy fail never inserts twice")
    expect(pb.writeCount == 1, "copy fail never retries clipboard write")
    expect(res.headline.lowercased().contains("could not copy"), "copy fail reports copy failure in headline", res.headline)
}

do {
    // Copy ON + direct AX succeeds + another app overwrites clipboard immediately after our single write.
    let field = FakeField.styledFixture()
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"), changeCount: 10)
    pb.onAfterWrite = { $0.simulateExternalCopy("USER-NEW-COPY") }
    let res = deliver("blue seven", into: field, pasteboard: pb, copyToClipboard: true)
    expect(res.inserted && res.clipboardStatus == .overwrittenByUser && !res.copiedToClipboard, "newer copy after write preserved and reported")
    expect(pb.writeCount == 1 && pb.payload == .plainText("USER-NEW-COPY"), "never retries over newer user copy")
}

do {
    // Copy ON + AX unsupported + multiline (Unicode unsafe) -> single write + single Command-V.
    let field = FakeField.styledFixture()
    field.axSelectedTextResult = .unsupportedBeforeWrite(reason: "unsupported")
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"), changeCount: 10)
    let res = deliver("line1\nline2", into: field, pasteboard: pb, copyToClipboard: true)
    expect(res.outcome == .unconfirmed && res.insertionMethod == .commandV && res.clipboardStatus == .written, "copy on + unsupported direct -> Command-V")
    expect(pb.writeCount == 1 && field.commandVCount == 1, "exactly one clipboard write and one Command-V")
    expect(field.text == "left line1\nline2 right", "Command-V replaced selection")
}

do {
    let field = FakeField.styledFixture()
    field.axSelectedTextResult = .unsupportedBeforeWrite(reason: "unsupported")
    let pb = FakePasteboard(payload: .plainText("before"))
    var env = field.makeEnvironment(pasteboard: pb)
    env.isCancelled = { field.sleepCount > 0 }
    let result = DirectDeliveryEngine.deliver(
        request: DirectDeliveryRequest(text: "line1\nline2", target: makeTarget(), allowAutoInsert: true, copyToClipboard: true),
        env: env
    )
    expect(pb.writeCount == 1 && field.commandVCount == 0 && result.insertionStatus == .notAttempted,
           "Escape during clipboard settle prevents Command-V")
}

do {
    // Copy ON + Command-V fallback + user overwrites clipboard during 30ms settle -> DO NOT paste wrong content!
    let field = FakeField.styledFixture()
    field.axSelectedTextResult = .unsupportedBeforeWrite(reason: "unsupported")
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"), changeCount: 10)
    field.onBeforeSleep = { _, board, count in
        if count == 1 { board.simulateExternalCopy("SECRET-USER-COPY") }
    }
    let res = deliver("line1\nline2", into: field, pasteboard: pb, copyToClipboard: true)
    expect(res.outcome == .manualOnly && res.clipboardStatus == .overwrittenByUser, "lost clipboard ownership cancels Command-V")
    expect(field.commandVCount == 0, "never pastes someone else's clipboard")
    expect(pb.writeCount == 1 && pb.payload == .plainText("SECRET-USER-COPY"), "preserves newer user copy without rewriting")
}

do {
    let field = FakeField.styledFixture()
    let pb = FakePasteboard(payload: .plainText("before"))
    var env = field.makeEnvironment(pasteboard: pb)
    env.isCancelled = { true }
    let result = DirectDeliveryEngine.deliver(
        request: DirectDeliveryRequest(text: "private", target: makeTarget(), allowAutoInsert: true, copyToClipboard: true),
        env: env
    )
    expect(pb.writeCount == 0 && field.commandVCount == 0 && !result.inserted && field.unicodeChunksReceived.isEmpty,
           "Cancellation before delivery prevents automatic writes")
}

do {
    // Copy ON + Command-V fallback + user overwrites clipboard DURING prePaste AX inspection ->
    // DO NOT post Command-V and preserve the newer copy without rewriting!
    let field = FakeField.styledFixture()
    field.axSelectedTextResult = .unsupportedBeforeWrite(reason: "unsupported")
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"), changeCount: 10)
    field.onBeforeInspect = { count in
        // Inspect 1 = initial, Inspect 2 = Unicode eligibility recheck,
        // Inspect 3 = prePaste (after clipboard write and settle sleep).
        if count == 3 { pb.simulateExternalCopy("COPIED-DURING-PREPASTE") }
    }
    let res = deliver("line1\nline2", into: field, pasteboard: pb, copyToClipboard: true, initialClipboardChangeCount: 10)
    expect(field.inspectCount == 3, "prePaste inspection actually ran", "\(field.inspectCount)")
    expect(res.outcome == .manualOnly && res.clipboardStatus == .overwrittenByUser && !res.copiedToClipboard, "newer copy during prePaste inspection cancels Command-V")
    expect(field.commandVCount == 0, "never posts Command-V after copy during prePaste inspection")
    expect(pb.writeCount == 1 && pb.payload == .plainText("COPIED-DURING-PREPASTE"), "preserves copy made during prePaste inspection without rewriting")
}

do {
    // Copy ON + Command-V fallback + app switches or becomes secure during settle -> cancel Command-V, keep single copy.
    let field = FakeField.styledFixture()
    field.axSelectedTextResult = .unsupportedBeforeWrite(reason: "unsupported")
    field.onBeforeSleep = { f, _, count in
        if count == 1 { f.isSecure = true }
    }
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    let res = deliver("line1\nline2", into: field, pasteboard: pb, copyToClipboard: true)
    expect(res.outcome == .copied && res.clipboardStatus == .written && res.manualPasteRequired, "secure during settle cancels Command-V and keeps copy")
    expect(field.commandVCount == 0 && pb.writeCount == 1, "zero Command-V and single write")
}

do {
    // Copy ON + Command-V fallback + clipboard write fails -> zero Command-V.
    let field = FakeField.styledFixture()
    field.axSelectedTextResult = .unsupportedBeforeWrite(reason: "unsupported")
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    pb.failNextWrite = true
    let res = deliver("line1\nline2", into: field, pasteboard: pb, copyToClipboard: true)
    expect(res.outcome == .manualOnly && res.clipboardStatus == .failed, "copy fail before Command-V -> manualOnly")
    expect(field.commandVCount == 0 && pb.writeCount == 1, "never sends Command-V after failed copy")
}

do {
    // Focus moved with copyToClipboard == true -> single copy, zero Command-V.
    let field = FakeField.styledFixture()
    field.frontmostPid = 999
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    let res = deliver("blue seven", into: field, pasteboard: pb, copyToClipboard: true)
    expect(res.outcome == .copied && res.copiedToClipboard && res.manualPasteRequired, "focus moved + copy on -> copied manualOnly")
    expect(pb.writeCount == 1 && field.commandVCount == 0 && field.axWriteCount == 0, "focus moved + copy on never inserts or sends Command-V")
}

do {
    // Unreadable element: when captured element existed (hadElement == true), block Command-V even with copy on.
    let field = FakeField.styledFixture()
    field.elementTokenMatch = .unreadable
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    let res = deliver("blue seven", into: field, pasteboard: pb, target: makeTarget(hadElement: true), copyToClipboard: true)
    expect(res.outcome == .copied && field.commandVCount == 0 && pb.writeCount == 1, "lost previously readable element blocks Command-V")

    // When element was never readable (Electron/web), copy on allows best-effort Command-V once -> unconfirmed.
    let webField = FakeField.styledFixture()
    webField.elementTokenMatch = .unreadable
    webField.rangeMatch = .unreadable
    webField.exposeBaselineText = false
    let webPB = FakePasteboard(payload: .plainText("KEEP-ME"))
    let webRes = deliver("blue seven", into: webField, pasteboard: webPB, target: makeTarget(hadElement: false, hadSelectedRange: false), copyToClipboard: true)
    expect(webRes.outcome == .unconfirmed && webRes.insertionMethod == .commandV && webRes.copiedToClipboard, "never-readable web field + copy on -> best-effort Command-V")
    expect(webField.commandVCount == 1 && webPB.writeCount == 1, "best-effort posts Command-V once with one copy")

    // Same never-readable web field with copy OFF -> zero writes, zero Command-V!
    let webOffPB = FakePasteboard(payload: .plainText("KEEP-ME"), changeCount: 88)
    let webOffRes = deliver("blue seven", into: webField, pasteboard: webOffPB, target: makeTarget(hadElement: false, hadSelectedRange: false), copyToClipboard: false)
    expect(webOffRes.outcome == .manualOnly && webOffPB.writeCount == 0 && webOffPB.changeCount == 88 && webField.commandVCount == 1, "never-readable web field + copy off -> zero writes and zero extra Command-V")
}

// MARK: - 8. Explicit Copy independent of automatic switch

do {
    let field = FakeField.styledFixture()
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"), changeCount: 40)
    let res = DirectDeliveryEngine.explicitCopy(text: "manual phrase", env: field.makeEnvironment(pasteboard: pb))
    expect(res.outcome == .copied && res.copiedToClipboard && res.clipboardStatus == .written, "explicitCopy succeeds")
    expect(pb.writeCount == 1 && pb.payload == .plainText("manual phrase"), "explicitCopy writes exactly once")
    expect(field.axWriteCount == 0 && field.unicodeChunksReceived.isEmpty && field.commandVCount == 0, "explicitCopy never inserts")

    pb.failNextWrite = true
    let failRes = DirectDeliveryEngine.explicitCopy(text: "manual phrase", env: field.makeEnvironment(pasteboard: pb))
    expect(failRes.outcome == .manualOnly && failRes.clipboardStatus == .failed && pb.writeCount == 2, "explicitCopy failure does not retry")
}

do {
    // Chunk 0 failedBeforeWrite (e.g., focus/secure change inside adapter) stops without Command-V even with copy ON.
    let field = FakeField.styledFixture()
    field.axSelectedTextResult = .unsupportedBeforeWrite(reason: "unsupported")
    field.unicodeFailOnChunkIndex = 0
    field.unicodeFailResult = .failedBeforeWrite(reason: "Secure field detected.")
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    let res = deliver("blue seven", into: field, pasteboard: pb, copyToClipboard: true, initialClipboardChangeCount: 9)
    expect(res.outcome == .manualOnly && res.clipboardStatus == .overwrittenByUser && res.manualPasteRequired, "chunk 0 failedBeforeWrite + newer user copy -> manual copy")
    expect(field.commandVCount == 0 && pb.writeCount == 0, "chunk 0 failedBeforeWrite never posts Command-V")
}

do {
    // Copy ON + AX unsupported -> one paste instead of typing, even for short text.
    let field = FakeField.styledFixture()
    field.axSelectedTextResult = .unsupportedBeforeWrite(reason: "unsupported")
    let pb = FakePasteboard(payload: .plainText("KEEP-ME"))
    let res = deliver("blue seven", into: field, pasteboard: pb, copyToClipboard: true)
    expect(res.insertionMethod == .commandV && res.copiedToClipboard && field.text == "left blue seven right", "copy on + unsupported AX pastes short text")
    expect(pb.writeCount == 1 && field.commandVCount == 1 && field.unicodeChunksReceived.isEmpty, "copy on + unsupported AX writes and pastes once without typing")
}

// Single grapheme cluster exceeding 16 UTF-16 code units (family emoji ZWJ sequence with skin tones / repeated modifiers).
do {
    let oversizedGrapheme = "e" + String(repeating: "\u{0301}", count: 16)
    expect(oversizedGrapheme.count == 1 && oversizedGrapheme.utf16.count == 17, "fixture is one grapheme > 16 UTF-16 units")
    expect(DirectDeliveryEngine.unicodeChunks(for: oversizedGrapheme) == nil, "Unicode chunker rejects oversized single grapheme")
}

// MARK: - 8b. Restore policy (Keep dictation on clipboard is off)

let richSeed = FakeClipboardPayload.richText(Data("{\\rtf1 KEEP}".utf8))
let neverReadable = makeTarget(appName: "T3 Code", hadElement: false, hadSelectedRange: false)

/// Electron before its Accessibility tree exists: nothing is focused as far as macOS can tell.
func unreadableField() -> FakeField {
    let field = FakeField.styledFixture()
    field.hasFocusedElement = false
    field.isEnabled = nil
    field.isEditable = nil
    field.role = nil
    field.elementTokenMatch = .unreadable
    field.rangeMatch = .unreadable
    field.exposeBaselineText = false
    return field
}

/// Electron reporting its window or page as focused instead of the field.
func placeholderField(_ role: String) -> FakeField {
    let field = unreadableField()
    field.hasFocusedElement = true
    field.role = role
    return field
}

expect(ClipboardPolicy.dictation(keepOnClipboard: true) == .keep && ClipboardPolicy.dictation(keepOnClipboard: false) == .restore,
       "the saved setting maps to keep or restore")

for (label, seed) in seedPayloads {
    let field = FakeField.styledFixture()
    let pb = FakePasteboard(payload: seed, changeCount: 77)
    let res = deliver("blue seven", into: field, pasteboard: pb, policy: .restore, initialClipboardChangeCount: 77)
    expect(res.inserted && res.insertionMethod == .axSelectedText && res.clipboardStatus == .notRequested && field.text == "left blue seven right",
           "restore, native field (\(label)): direct insertion", "\(res)")
    expect(pb.writeCount == 0 && pb.captureCount == 0 && pb.changeCount == 77 && pb.payload == seed && field.commandVCount == 0,
           "restore, native field (\(label)): clipboard neither read nor written")
}

for (label, text) in [("short", webShort), ("long", webLong), ("multiline", webMultiline)] {
    // The reported regression: T3 Code and Brave expose no field, and the setting is off.
    let field = unreadableField()
    let pb = FakePasteboard(payload: richSeed)
    let res = deliver(text, into: field, pasteboard: pb, target: neverReadable, policy: .restore)
    expect(res.outcome == .unconfirmed && res.insertionMethod == .commandV && res.clipboardStatus == .temporary && !res.manualPasteRequired,
           "restore, never-readable \(label): paste sent", "\(res)")
    expect(field.text == "left \(text) right" && field.commandVCount == 1 && pb.writeCount == 1, "restore, never-readable \(label): inserted once")
    expect(field.readValueCount == 0 && field.sleepCalls == [0.03] && field.backgroundConfirmations.isEmpty,
           "restore, never-readable \(label): returns without waiting for readback")
    expect(res.detail == "If text is missing, copy it from Dictation.", "restore, never-readable \(label): tells what to do", res.detail)
    assertNoClipboardPromise(res, "restore, never-readable \(label)")
    expect(pb.payload == .plainText(text), "restore, never-readable \(label): text stays until the app read it")
    pb.advance(by: 0.95)
    expect(pb.restoreCount == 0, "restore, never-readable \(label): slow apps get a full second")
    pb.advance(by: 0.1)
    expect(pb.payload == richSeed && pb.restoreCount == 1, "restore, never-readable \(label): clipboard put back")
}

for (label, text) in [("short", webShort), ("chunked", webChunked), ("long", webLong), ("multiline", webMultiline)] {
    let field = webField()
    let pb = FakePasteboard(payload: richSeed)
    let res = deliver(text, into: field, pasteboard: pb, policy: .restore, initialClipboardChangeCount: 10)
    expect(res.insertionMethod == .commandV && res.clipboardStatus == .temporary && field.text == "left \(text) right", "restore, web \(label): pasted", "\(res)")
    expect(field.unicodeChunksReceived.isEmpty && field.axWriteCount == 0 && field.commandVCount == 1 && pb.writeCount == 1, "restore, web \(label): one paste, no typing")
    expect(field.readValueCount == 0 && field.sleepCount == 1 && field.backgroundConfirmations == ["left \(text) right"], "restore, web \(label): confirmation runs in the background")
    pb.advance(by: 0.6)
    expect(pb.restoreCount == 0, "restore, web \(label): readable field gets the longer delay")
    pb.advance(by: 0.4)
    expect(pb.payload == richSeed && pb.restoreCount == 1, "restore, web \(label): clipboard put back")
}

do {
    let field = FakeField.styledFixture()
    field.axSelectedTextResult = .unsupportedBeforeWrite(reason: "unsupported")
    let pb = FakePasteboard(payload: richSeed)
    let res = deliver("blue seven", into: field, pasteboard: pb, policy: .restore)
    expect(res.insertionMethod == .commandV && field.commandVCount == 1 && field.unicodeChunksReceived.isEmpty, "restore, native without AX write: pasted")
}

do {
    // The caret offset of a web editor does not fit its value: no readback, but still one paste.
    let field = webField()
    field.exposeBaselineText = true
    let pb = FakePasteboard(payload: richSeed)
    var env = field.makeEnvironment(pasteboard: pb)
    env.expectedText = { _, _, _ in nil }
    let res = DirectDeliveryEngine.deliver(
        request: DirectDeliveryRequest(text: webShort, target: makeTarget(), allowAutoInsert: true, clipboardPolicy: .restore), env: env
    )
    expect(res.insertionMethod == .commandV && field.commandVCount == 1 && field.backgroundConfirmations.isEmpty, "restore, web with odd offsets: pasted without readback", "\(res)")
}

do {
    // A copy made while transcribing must not stop the paste, and must survive it.
    let field = unreadableField()
    let pb = FakePasteboard(payload: .plainText("OLD-CLIP"), changeCount: 10)
    pb.simulateExternalCopy("NEWER-USER-COPY")
    let res = deliver(webShort, into: field, pasteboard: pb, target: neverReadable, policy: .restore, initialClipboardChangeCount: 10)
    pb.advance(by: 1)
    expect(res.insertionMethod == .commandV && field.commandVCount == 1 && pb.payload == .plainText("NEWER-USER-COPY"), "restore + newer user copy: pasted, newer copy put back", "\(res)")
}

// Hard blocks: nothing is written, not even for a moment.
let restoreBlocks: [(String, DirectTargetSnapshot?, Bool, () -> FakeField, (FakeField) -> Void)] = [
    ("allowAutoInsert false", makeTarget(), false, { webField() }, { _ in }),
    ("no target", nil, true, { webField() }, { _ in }),
    ("self app", makeTarget(isSelfApp: true), true, { webField() }, { _ in }),
    ("target secure", makeTarget(isSecure: true), true, { webField() }, { _ in }),
    ("live secure", makeTarget(), true, { webField() }, { $0.isSecure = true }),
    ("AX untrusted", neverReadable, true, unreadableField, { $0.accessibilityTrusted = false }),
    ("PID changed", neverReadable, true, unreadableField, { $0.frontmostPid = 999 }),
    ("bundle ID changed", neverReadable, true, unreadableField, { $0.frontmostBundleId = "com.other.app" }),
    ("window changed", neverReadable, true, unreadableField, { $0.windowMatch = .different }),
    ("field changed", makeTarget(), true, { webField() }, { $0.elementTokenMatch = .different }),
    ("caret moved", makeTarget(), true, { webField() }, { $0.rangeMatch = .different }),
    ("identified field lost", makeTarget(), true, unreadableField, { _ in }),
    ("identified field timed out", makeTarget(), true, unreadableField, { $0.accessibilityTimedOut = true }),
    ("disabled field", makeTarget(), true, { webField() }, { $0.isEnabled = false }),
    ("non-editable field", makeTarget(), true, { webField() }, { $0.isEditable = false }),
    ("password manager without a field", makeTarget(bundleId: "com.1password.1password", hadElement: false, hadSelectedRange: false), true,
     unreadableField, { $0.frontmostBundleId = "com.1password.1password" }),
    ("password manager showing its window", makeTarget(bundleId: "com.1password.1password", hadElement: false, hadSelectedRange: false), true,
     { placeholderField("AXWindow") }, { $0.frontmostBundleId = "com.1password.1password" }),
    ("password manager showing its page", makeTarget(bundleId: "com.1password.1password", hadElement: false, hadSelectedRange: false), true,
     { placeholderField("AXWebArea") }, { $0.frontmostBundleId = "com.1password.1password" }),
    ("button", neverReadable, true, { placeholderField("AXButton") }, { _ in }),
    ("outline", neverReadable, true, { placeholderField("AXOutline") }, { _ in }),
    ("list", neverReadable, true, { placeholderField("AXList") }, { _ in }),
]
for (name, target, allow, makeField, mutate) in restoreBlocks {
    let field = makeField()
    mutate(field)
    let pb = FakePasteboard(payload: richSeed, changeCount: 55)
    let res = deliver(webShort, into: field, pasteboard: pb, target: target, allowAutoInsert: allow, policy: .restore)
    expect(res.outcome == .manualOnly && res.headline == "Not inserted — ready to copy" && res.recoverableDraftAvailable, "restore block (\(name)): ready to copy", "\(res)")
    expect(field.axWriteCount == 0 && field.unicodeChunksReceived.isEmpty && field.commandVCount == 0 && pb.writeCount == 0 && pb.changeCount == 55 && pb.payload == richSeed,
           "restore block (\(name)): zero writes")
}

do {
    let pb = FakePasteboard(payload: richSeed)
    for (label, blocked) in [("no field", unreadableField()), ("window", placeholderField("AXWindow")), ("page", placeholderField("AXWebArea"))] {
        let res = deliver(webShort, into: blocked, pasteboard: pb, target: neverReadable, policy: .restore, secureInputActive: true)
        expect(res.outcome == .manualOnly && blocked.commandVCount == 0 && pb.writeCount == 0, "secure keyboard entry, \(label) readable: nothing sent", res.detail)
    }
    for role in ["AXWindow", "AXWebArea", "AXTable"] {
        let field = placeholderField(role)
        let res = deliver(webShort, into: field, pasteboard: pb, target: neverReadable, policy: .restore)
        expect(res.insertionMethod == .commandV && field.commandVCount == 1, "\(role) focused without secure entry: pasted", res.detail)
        pb.advance(by: 2)
    }
    let webButton = webField()
    webButton.role = "AXButton"
    webButton.isEditable = nil
    expect(deliver(webShort, into: webButton, pasteboard: pb, policy: .restore).insertionMethod == .commandV, "web content roles are not trusted to rule out text")

    // Some apps leave secure entry on. A field known not to be secure is still fine.
    let readable = webField()
    let ok = deliver(webShort, into: readable, pasteboard: pb, policy: .restore, secureInputActive: true)
    expect(ok.insertionMethod == .commandV && readable.commandVCount == 1, "secure keyboard entry with a readable plain field: pasted")

    // Timeouts say nothing about focus, so a field that was never readable still gets its paste.
    let slow = unreadableField()
    slow.accessibilityTimedOut = true
    expect(deliver(webShort, into: slow, pasteboard: pb, target: neverReadable, policy: .restore).insertionMethod == .commandV, "never-readable and slow app: pasted")
}

// Every stop between the clipboard write and Command-V puts the clipboard back at once.
let restoreStops: [(String, (FakeField, FakePasteboard) -> Void)] = [
    ("app switched", { f, _ in f.frontmostPid = 999 }),
    ("window switched", { f, _ in f.windowMatch = .different }),
    ("field switched", { f, _ in f.elementTokenMatch = .different }),
    ("field lost", { f, _ in f.elementTokenMatch = .unreadable }),
    ("caret moved", { f, _ in f.rangeMatch = .different }),
    ("became secure", { f, _ in f.isSecure = true }),
    ("became disabled", { f, _ in f.isEnabled = false }),
]
for (label, change) in restoreStops {
    let field = webField()
    field.onBeforeSleep = { f, pb, _ in change(f, pb) }
    let pb = FakePasteboard(payload: richSeed)
    let res = deliver(webShort, into: field, pasteboard: pb, policy: .restore)
    expect(res.outcome == .manualOnly && res.clipboardStatus == .notRequested && field.commandVCount == 0 && field.text == "left OLD right", "restore stop (\(label)): nothing pasted", "\(res)")
    expect(pb.payload == richSeed && pb.restoreCount == 1 && !pb.lease.hasPendingRestore, "restore stop (\(label)): clipboard put back at once")
    assertNoClipboardPromise(res, "restore stop (\(label))")
}

do {
    let field = webField()
    let pb = FakePasteboard(payload: richSeed)
    var env = field.makeEnvironment(pasteboard: pb)
    env.isCancelled = { field.sleepCount > 0 }
    let request = DirectDeliveryRequest(text: webShort, target: makeTarget(), allowAutoInsert: true, clipboardPolicy: .restore)
    let res = DirectDeliveryEngine.deliver(request: request, env: env)
    expect(!res.inserted && field.commandVCount == 0 && pb.payload == richSeed && pb.restoreCount == 1, "restore + cancel before Command-V: clipboard put back", "\(res)")

    for policy in [ClipboardPolicy.restore, .keep] {
        let noKey = webField()
        noKey.failCommandV = true
        let board = FakePasteboard(payload: richSeed)
        let noKeyRes = deliver(webShort, into: noKey, pasteboard: board, policy: policy)
        expect(noKeyRes.insertionStatus == .notAttempted && noKeyRes.manualPasteRequired && !noKey.events.contains(.pasteDispatch), "\(policy), no key press: not reported as sent", "\(noKeyRes)")
        expect(board.payload == (policy == .keep ? .plainText(webShort) : richSeed), "\(policy), no key press: clipboard as the policy says")
    }

    let copied = webField()
    copied.onBeforeSleep = { _, pb, _ in pb.simulateExternalCopy("USER-COPY") }
    let copiedRes = deliver(webShort, into: copied, pasteboard: pb, policy: .restore)
    expect(copiedRes.clipboardStatus == .overwrittenByUser && copied.commandVCount == 0 && pb.payload == .plainText("USER-COPY"), "restore + user copy before Command-V: kept and not pasted", "\(copiedRes)")
}

for refused in [false, true] {
    let pb = FakePasteboard(payload: richSeed)
    if refused { pb.snapshotRefusal = .tooLarge }
    let editor = webField()
    editor.role = "AXGroup"
    editor.isEditable = nil
    editor.selectedTextSettable = true
    editor.onBeforeInspect = { [weak editor] n in
        if n == 2 { editor?.selectedTextSettable = false }
    }
    let result = deliver(webShort, into: editor, pasteboard: pb, policy: .restore)
    expect(editor.commandVCount == (refused ? 0 : 1) && editor.unicodeChunksReceived.isEmpty,
           "lost setter does not block normal paste or enable unverified typing", "\(result)")
}

// Only a verified editable Chromium group can type around a clipboard that cannot be saved.
for (web, settable, editable, shouldType) in [
    (true, true, nil as Bool?, true), (true, true, false, false),
    (true, false, nil, false), (false, true, nil, false)
] {
    let pb = FakePasteboard(payload: richSeed)
    pb.snapshotRefusal = .tooLarge
    let editor = webField()
    editor.role = "AXGroup"
    editor.isEditable = editable
    editor.ignoresSelectedTextWrites = web
    editor.selectedTextSettable = settable
    let result = deliver(webChunked, into: editor, pasteboard: pb, policy: .restore)
    expect(result.inserted == shouldType && editor.text == (shouldType ? "left \(webChunked) right" : "left OLD right"),
           "unsaved clipboard, web group \(web), setter \(settable), editable \(String(describing: editable))", "\(result)")
    expect(pb.writeCount == 0 && editor.axWriteCount == 0 && editor.commandVCount == 0, "unsaved clipboard preserved")
}

do {
    // Contenteditable group whose text is readable but whose result cannot be computed: only paste works.
    let pb = FakePasteboard(payload: richSeed)
    pb.isUnreadableRemote = true
    let editor = webField()
    editor.role = "AXGroup"
    editor.isEditable = nil
    editor.selection = UTF16Selection(location: 999, length: 0)
    let res = deliver(webShort, into: editor, pasteboard: pb, policy: .restore)
    expect(res.insertionMethod == .commandV && editor.commandVCount == 1 && editor.unicodeChunksReceived.isEmpty, "unreadable remote clipboard: pasted", "\(res)")
    assertNoClipboardPromise(res, "unreadable remote clipboard")
    pb.advance(by: 2)
    expect(pb.payload == .empty && !pb.lease.hasPendingRestore, "unreadable remote clipboard: transcript does not stay on it")

    let copied = FakePasteboard(payload: richSeed)
    copied.isUnreadableRemote = true
    _ = deliver(webShort, into: webField(), pasteboard: copied, policy: .restore)
    copied.simulateExternalCopy("USER-COPY")
    copied.advance(by: 2)
    expect(copied.payload == .plainText("USER-COPY"), "unreadable remote clipboard: a newer copy is not cleared")

    let stopped = webField()
    stopped.failCommandV = true
    let board = FakePasteboard(payload: richSeed)
    board.isUnreadableRemote = true
    let stoppedRes = deliver(webShort, into: stopped, pasteboard: board, policy: .restore)
    expect(board.payload == .empty && !stoppedRes.detail.contains("put back"), "unreadable remote clipboard, no key press: not reported as put back", "\(stoppedRes)")
}

for reason: ClipboardSnapshotUnavailableReason in [.concealed, .filePromise, .tooLarge, .denied] {
    let pb = FakePasteboard(payload: richSeed)
    pb.snapshotRefusal = reason
    let unreadable = unreadableField()
    let res = deliver(webShort, into: unreadable, pasteboard: pb, target: neverReadable, policy: .restore)
    expect(res.outcome == .manualOnly && res.headline == "Not inserted — ready to copy" && unreadable.commandVCount == 0, "restore, clipboard not saved (\(reason.rawValue)): ready to copy", "\(res)")
    let typed = webField()
    let typedRes = deliver(webShort, into: typed, pasteboard: pb, policy: .restore)
    expect(typedRes.inserted && typedRes.insertionMethod == .unicodeKeyboard && typed.commandVCount == 0, "restore, clipboard not saved (\(reason.rawValue)): verified field is typed into", "\(typedRes)")
    expect(pb.writeCount == 0 && pb.payload == richSeed, "restore, clipboard not saved (\(reason.rawValue)): clipboard untouched")
}

do {
    // Never-touch types short text and otherwise leaves the text ready to copy.
    let pb = FakePasteboard(payload: richSeed)
    let typed = webField()
    let typedRes = deliver(webShort, into: typed, pasteboard: pb, policy: .neverTouch)
    let unreadable = unreadableField()
    let unreadableRes = deliver(webShort, into: unreadable, pasteboard: pb, target: neverReadable, policy: .neverTouch)
    expect(typedRes.insertionMethod == .unicodeKeyboard && typed.commandVCount == 0, "never touch: short text is typed")
    expect(unreadableRes.headline == "Not inserted — ready to copy" && unreadable.commandVCount == 0, "never touch: unreadable field is ready to copy")
    expect(pb.writeCount == 0 && pb.captureCount == 0, "never touch: clipboard neither read nor written")
}

do {
    // Two quick dictations, the second one captured inside the first one's restore window.
    let pb = FakePasteboard(payload: richSeed)
    _ = deliver("first", into: unreadableField(), pasteboard: pb, target: neverReadable, policy: .restore, initialClipboardChangeCount: 10)
    let secondCapture = pb.changeCount
    pb.advance(by: 0.3)
    _ = deliver("second", into: unreadableField(), pasteboard: pb, target: neverReadable, policy: .restore, initialClipboardChangeCount: secondCapture)
    pb.advance(by: 1)
    expect(pb.payload == richSeed && pb.restoreCount == 1, "back-to-back pastes put the first original back")

    // A keep-on-clipboard delivery captured before that restore does not take it for a user copy.
    let kept = deliver("third", into: webField(), pasteboard: pb, policy: .keep, initialClipboardChangeCount: secondCapture)
    expect(kept.copiedToClipboard && pb.payload == .plainText("third"), "own restore does not block a kept dictation", "\(kept)")
}

for (role, editable, isPlaceholder) in [("AXWindow", nil, true), ("AXWebArea", nil, true), ("AXWebArea", true, false), ("AXTextArea", nil, false), ("AXGroup", nil, false)] as [(String, Bool?, Bool)] {
    expect(DirectDeliveryEngine.isPlaceholder(role: role, isEditable: editable) == isPlaceholder, "placeholder check: \(role), editable \(String(describing: editable))")
}

// MARK: - 9. Render failure message helper

expect(
    !DirectDeliveryEngine.renderFailureDetail(errorMessage: nil, copyToClipboard: false).lowercased().contains("copied"),
    "renderFailureDetail with copy off does not claim copied"
)
expect(
    DirectDeliveryEngine.renderFailureDetail(errorMessage: nil, copyToClipboard: true).lowercased().contains("copied"),
    "renderFailureDetail with copy on reflects copy behavior"
)

print("DirectDeliveryTests: \(passed) passed, \(failures) failed")
if failures > 0 { exit(1) }
