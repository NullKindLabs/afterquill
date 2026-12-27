import AppKit
// Isolate the editor adapter. Tests must never send keystrokes to a live app.
struct CapturedTarget {
    let bundleId: String?
    let pid: pid_t
    let element: AXUIElement?
    var isSecure = false
    var isSelfApp = false
}
@MainActor
enum TextInserter {
    static var copied: [String] = []
    static var commandVCount = 0
    static var onCommandV: () -> Void = {}
    static func selectEditorText(in pid: pid_t) { fatalError() }
    static func postCommandV(to pid: pid_t) { commandVCount += 1; onCommandV() }
    static func copyOwnTextOnce(_ text: String) -> (success: Bool, changeCount: Int) {
        copied.append(text)
        return (true, copied.count)
    }
    static func clipboardHasText(_ count: Int) -> Bool { count == copied.count }
    static func isSecureElement(_ element: AXUIElement) -> Bool { false }
    static func ignoresSelectedTextWrites(_ element: AXUIElement) -> Bool { fatalError() }
}
let placeholder = AXUIElementCreateApplication(111)
let editor = AXUIElementCreateApplication(222)
let bundle = DraftField.t3Bundle
let original = "I think I found another bug. It's unable to edit."
let target = CapturedTarget(bundleId: bundle, pid: 222, element: placeholder)
var io = DraftField.IO.live
io.isTrusted = { true }
io.selfPid = { 333 }
io.frontmostApp = { .init(pid: 222, bundleId: bundle) }
io.focusedElement = { _ in editor }
io.role = { CFEqual($0, placeholder) ? .value("AXWindow") : .value("AXTextArea") }
io.subrole = { _ in .value("AXTextEntryArea") }
io.isFocused = { _ in .value(true) }
io.isEnabled = { _ in .value(true) }
io.isEditable = { _ in .absent }
io.value = { _ in .value(original) }
io.numberOfCharacters = { _ in .value(original.utf16.count) }
io.selectedRange = { _ in .value(CFRange(location: original.utf16.count, length: 0)) }
io.attributedString = { _,_ in .failed }
io.isValueSettable = { _ in false }
@MainActor func accepts(_ io: DraftField.IO, _ text: String = original) -> Bool {
    DraftField.capture(target: target, pasted: text, io: io) != nil
}
precondition(accepts(io))
precondition(accepts(io, original + " "))
precondition(!accepts(io, "another bug"))
precondition(!accepts(io, "something else"))
var bad = io
bad.role = { _ in .value("AXTextArea") }
precondition(!accepts(bad))
bad = io
bad.subrole = { _ in .value("AXSecureTextField") }
precondition(!accepts(bad))
bad = io
bad.isFocused = { _ in .value(false) }
precondition(!accepts(bad))
bad = io
bad.selectedRange = { _ in .value(CFRange(location: 1000, length: 0)) }
precondition(!accepts(bad))
bad = io
bad.frontmostApp = { nil }
precondition(!accepts(bad))

// Prompt replacement in a Chromium editor: AX selected-text writes report success but do nothing.
@MainActor
final class WebEditor {
    var text = original
    var range = CFRange(location: original.utf16.count, length: 0)
    /// Caret reads that still return the old caret after each typed chunk (Chromium lags).
    var staleReads = 0
    /// Value reads that still return the pre-edit text after an insertion (Chromium batches
    /// Accessibility updates, so final confirmation must poll).
    var valueStaleReads = 0
    var ignoresWrites = true
    var caretStuck = false
    private var staleRange: CFRange?
    private var staleLeft = 0
    private var staleText: String?
    private var staleTextLeft = 0
    var setterCalls = 0
    var chunks = 0

    func insert(_ new: String) {
        if staleText == nil { staleText = text }
        staleTextLeft = valueStaleReads
        staleRange = range
        staleLeft = caretStuck ? .max : staleReads
        text = (text as NSString).replacingCharacters(in: NSRange(location: range.location, length: range.length), with: new)
        range = CFRange(location: range.location + new.utf16.count, length: 0)
    }

    func io(from base: DraftField.IO) -> DraftField.IO {
        var io = base
        io.value = { _ in
            if self.staleTextLeft > 0, let stale = self.staleText {
                self.staleTextLeft -= 1
                return .value(stale)
            }
            self.staleText = nil
            return .value(self.text)
        }
        io.numberOfCharacters = { _ in .value(self.text.utf16.count) }
        io.selectedRange = { _ in
            if self.staleLeft > 0, let stale = self.staleRange {
                self.staleLeft -= 1
                return .value(stale)
            }
            return .value(self.range)
        }
        io.setSelectedRange = { _, range in self.range = range; return true }
        io.isSelectedTextSettable = { _ in true }
        io.ignoresSelectedTextWrites = { _ in self.ignoresWrites }
        io.setSelectedText = { _, new in
            self.setterCalls += 1
            if !self.ignoresWrites { self.insert(new) }
            return true
        }
        io.typeUnicodeChunk = { chunk, _ in self.chunks += 1; self.insert(chunk); return true }
        io.clipboardChangeCount = { 0 }
        return io
    }
}

let improved = "I found another bug: the text cannot be edited."
let applied = DraftField.ApplyOutcome.applied(
    copiedToClipboard: false, clipboardWriteFailed: false, clipboardPreservedExternalCopy: false
)

do {
    let web = WebEditor()
    web.staleReads = 5
    let draft = DraftField.capture(target: target, pasted: original, io: web.io(from: io))!
    let outcome = await draft.applyDetailed(improved)
    precondition(outcome == applied && web.text == improved, "Chromium replacement types all chunks: \(outcome) \(web.text)")
    precondition(web.setterCalls == 0 && web.chunks > 1 && TextInserter.copied.isEmpty && TextInserter.commandVCount == 0)
}
do {
    // Chromium batches AXValue updates; a landed paste/typing must wait long enough to confirm.
    let web = WebEditor()
    web.valueStaleReads = 20
    let draft = DraftField.capture(target: target, pasted: original, io: web.io(from: io))!
    let outcome = await draft.applyDetailed(improved)
    precondition(outcome == applied && web.text == improved && web.chunks > 1,
                 "A lagging value readback still confirms the replacement: \(outcome) \(web.text)")
}
do {
    let web = WebEditor()
    web.caretStuck = true
    let draft = DraftField.capture(target: target, pasted: original, io: web.io(from: io))!
    let outcome = await draft.applyDetailed(improved)
    precondition(outcome == .unconfirmed(mayBePartial: true) && web.chunks == 1, "A stuck caret stops after one chunk: \(outcome)")
}
do {
    let web = WebEditor()
    let draft = DraftField.capture(target: target, pasted: original, io: web.io(from: io))!
    let outcome = await draft.applyDetailed("line one\nline two")
    precondition(outcome == .unsupportedWithoutCopy && web.text == original && web.setterCalls == 0 && web.chunks == 0,
                 "Multiline text without copying leaves the draft alone: \(outcome)")
    precondition(web.range.location == original.utf16.count && web.range.length == 0, "The caret is restored")
}
do {
    let web = WebEditor()
    TextInserter.onCommandV = { web.insert(TextInserter.copied.last!) }
    let draft = DraftField.capture(target: target, pasted: original, io: web.io(from: io))!
    let outcome = await draft.applyDetailed("line one\nline two", copyToClipboard: true)
    guard case .applied(copiedToClipboard: true, _, _) = outcome else { preconditionFailure("\(outcome)") }
    precondition(web.text == "line one\nline two" && web.setterCalls == 0 && web.chunks == 0)
    precondition(TextInserter.copied.count == 1 && TextInserter.commandVCount == 1)
}
do {
    let native = WebEditor()
    native.ignoresWrites = false
    let draft = DraftField.capture(target: target, pasted: original, io: native.io(from: io))!
    let outcome = await draft.applyDetailed(improved)
    precondition(outcome == applied && native.text == improved && native.setterCalls == 1 && native.chunks == 0,
                 "Other editors still use the direct write: \(outcome)")
}
print("DraftFieldTests: 14 passed")
