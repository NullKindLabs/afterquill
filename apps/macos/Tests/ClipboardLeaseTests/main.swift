import Foundation

// Portable tests for the temporary clipboard lease. Uses an in-memory pasteboard with a manual clock
// and scheduler. Never touches the real clipboard.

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

typealias Item = [ClipboardRepresentation]

func text(_ value: String) -> [Item] {
    [[ClipboardRepresentation(type: "public.utf8-plain-text", data: Data(value.utf8))]]
}

/// Behaves like the general pasteboard: every replacement moves `changeCount` by one.
final class FakeBoard: @unchecked Sendable {
    var items: [Item]
    var changeCount: Int
    var time: TimeInterval = 100
    var temporaryWrites = 0
    var restores = 0
    var captures = 0
    var refusal: ClipboardSnapshotUnavailableReason?
    /// Write outcomes to use before succeeding: `clears` says whether the old contents are gone.
    var failedWrites: [(clears: Bool, Void)] = []
    var failedRestores = 0
    var onCapture: (() -> Void)?
    var onRead: (() -> ClipboardSnapshotResult)?
    private var timers: [(due: TimeInterval, work: @Sendable () -> Void)] = []

    init(_ items: [Item], changeCount: Int = 10) {
        self.items = items
        self.changeCount = changeCount
    }

    func userCopies(_ value: String) {
        items = text(value)
        changeCount += 1
    }

    func advance(by seconds: TimeInterval) {
        let end = time + seconds
        while let next = timers.indices.filter({ timers[$0].due <= end + 1e-9 }).min(by: { timers[$0].due < timers[$1].due }) {
            let timer = timers.remove(at: next)
            time = max(time, timer.due)
            timer.work()
        }
        time = end
    }

    func makeLease() -> ClipboardLease {
        ClipboardLease(io: ClipboardLeaseIO(
            changeCount: { self.changeCount },
            captureSnapshot: { _ in
                self.captures += 1
                if let refusal = self.refusal { return .unavailable(refusal) }
                if let onRead = self.onRead { return onRead() }
                let snapshot = ClipboardSnapshot(changeCount: self.changeCount, items: self.items)
                self.onCapture?()
                return .available(snapshot)
            },
            writeTemporary: { value in
                if !self.failedWrites.isEmpty {
                    if self.failedWrites.removeFirst().clears {
                        self.items = []
                        self.changeCount += 1
                    }
                    return (false, self.changeCount)
                }
                self.temporaryWrites += 1
                self.items = text(value)
                self.changeCount += 1
                return (true, self.changeCount)
            },
            restore: { snapshot in
                self.restores += 1
                self.changeCount += 1
                if self.failedRestores > 0 {
                    self.failedRestores -= 1
                    self.items = []
                    return (false, self.changeCount)
                }
                self.items = snapshot.items
                return (true, self.changeCount)
            },
            schedule: { delay, work in self.timers.append((self.time + delay, work)) },
            now: { self.time },
            sleep: { self.time += $0 }
        ))
    }
}

@MainActor func acquire(_ lease: ClipboardLease, _ value: String, _ name: String) -> ClipboardLease.Token {
    let result = lease.acquire(value)
    guard case .acquired(let token) = result else {
        expect(false, "\(name): acquired", "\(result)")
        exit(1)
    }
    return token
}

func finishes(_ work: DispatchSemaphore) -> Bool { work.wait(timeout: .now() + 5) == .success }

@MainActor func send(_ token: ClipboardLease.Token, on lease: ClipboardLease, canReadBack: Bool) {
    _ = lease.dispatchPaste(token, canReadBack: canReadBack) { true }
}

let rich: [Item] = [
    [
        ClipboardRepresentation(type: "public.rtf", data: Data("{\\rtf1 KEEP}".utf8)),
        ClipboardRepresentation(type: "public.utf8-plain-text", data: Data("KEEP".utf8)),
    ],
    [ClipboardRepresentation(type: "public.file-url", data: Data("file:///tmp/keep.pdf".utf8))],
]

// MARK: - One paste

do {
    let board = FakeBoard(rich)
    let lease = board.makeLease()
    let token = acquire(lease, "dictated", "one paste")
    expect(board.items == text("dictated") && token.changeCount == 11 && lease.hasPendingRestore, "text is on the clipboard for the paste")
    send(token, on: lease, canReadBack: true)
    board.advance(by: 0.85)
    expect(board.items == text("dictated"), "target app has time to read the clipboard")
    board.advance(by: 0.1)
    expect(board.items == rich && !lease.hasPendingRestore, "all items and formats are restored after the delay")
    expect(board.temporaryWrites == 1 && board.restores == 1, "one write and one restore")
}

do {
    let board = FakeBoard(rich)
    let lease = board.makeLease()
    send(acquire(lease, "dictated", "unreadable"), on: lease, canReadBack: false)
    board.advance(by: 0.95)
    expect(board.items == text("dictated"), "unreadable field: text stays for a full second")
    board.advance(by: 0.1)
    expect(board.items == rich, "unreadable field: restored after one second")
}

do {
    let board = FakeBoard([])
    let lease = board.makeLease()
    lease.abort(acquire(lease, "dictated", "empty clipboard"))
    expect(board.items.isEmpty && board.restores == 1, "an empty clipboard is emptied again")
}

// MARK: - User copies

do {
    let board = FakeBoard(rich)
    let lease = board.makeLease()
    let token = acquire(lease, "dictated", "copy before paste")
    board.userCopies("USER")
    expect(!lease.abort(token) && board.items == text("USER") && board.restores == 0, "user copy before Command-V is never overwritten")
}

do {
    let board = FakeBoard(rich)
    let lease = board.makeLease()
    let token = acquire(lease, "dictated", "copy after paste")
    send(token, on: lease, canReadBack: true)
    board.advance(by: 0.2)
    board.userCopies("USER")
    lease.pasteConfirmed(token)
    board.advance(by: 5)
    expect(board.items == text("USER") && board.restores == 0 && !lease.hasPendingRestore, "user copy after Command-V is never overwritten")

    // The next paste must save that copy instead of the older original.
    send(acquire(lease, "second", "after user copy"), on: lease, canReadBack: true)
    board.advance(by: 1)
    expect(board.items == text("USER") && board.restores == 1, "a user copy replaces the saved original")
}

// MARK: - Back-to-back pastes

do {
    let board = FakeBoard(rich)
    let lease = board.makeLease()
    let first = acquire(lease, "first", "back to back")
    send(first, on: lease, canReadBack: true)
    board.advance(by: 0.6)
    let second = acquire(lease, "second", "back to back")
    expect(board.captures == 1, "second paste does not save the first dictation as the original")
    send(second, on: lease, canReadBack: true)
    board.advance(by: 0.5)
    expect(board.items == text("second") && board.restores == 0, "the first timer does not cut the second paste short")
    expect(!lease.abort(first), "the first token no longer controls the clipboard")
    board.advance(by: 0.5)
    expect(board.items == rich && board.restores == 1, "the first original comes back once")
}

// MARK: - Own writes

do {
    let board = FakeBoard(rich)
    let lease = board.makeLease()
    lease.abort(acquire(lease, "dictated", "own writes"))
    expect(board.changeCount == 12 && lease.isOwnWrite(11) && lease.isOwnWrite(12), "write and restore are both recorded")
    expect(lease.isUnchangedByOthers(since: 10) && lease.isUnchangedByOthers(since: 11) && lease.isUnchangedByOthers(since: 12),
           "own writes do not look like a user copy")
    expect(lease.currentBaseline(from: 11) == 12, "a baseline from the restore window moves forward")

    board.userCopies("USER")
    expect(!lease.isOwnWrite(13) && !lease.isUnchangedByOthers(since: 10) && lease.currentBaseline(from: 11) == 11, "a user copy is still noticed")

    lease.abort(acquire(lease, "again", "own writes"))
    expect(lease.isOwnWrite(board.changeCount) && !lease.isUnchangedByOthers(since: 12), "a user copy between own writes is still noticed")
    expect(lease.isUnchangedByOthers(since: 13), "own writes after a user copy are recognized")
    expect(!lease.isUnchangedByOthers(since: 99), "a baseline from the future is not trusted")

    lease.recordOwnWrite(16)
    board.changeCount = 16
    expect(lease.isUnchangedByOthers(since: 13), "a recorded keep-on-clipboard write counts as own")
}

// MARK: - Abort, flush, early restore

do {
    let board = FakeBoard(rich)
    let lease = board.makeLease()
    let token = acquire(lease, "dictated", "abort")
    expect(lease.abort(token) && board.items == rich && !lease.hasPendingRestore, "stopping before Command-V restores at once")
    expect(!lease.abort(token) && board.restores == 1, "a second abort does nothing")
    send(token, on: lease, canReadBack: true)
    board.advance(by: 5)
    expect(board.restores == 1, "a finished lease schedules nothing")
}

do {
    let board = FakeBoard(rich)
    let lease = board.makeLease()
    send(acquire(lease, "dictated", "flush"), on: lease, canReadBack: true)
    board.advance(by: 0.3)
    lease.flush()
    expect(board.items == rich && board.restores == 1 && board.time == 100.3, "flush restores synchronously")
    board.advance(by: 5)
    lease.flush()
    expect(board.restores == 1, "nothing runs again after flush")

    expect(lease.acquire("late") == .unavailable(.closed) && board.items == rich, "nothing is borrowed after flush")
    let captures = board.captures
    lease.prefetchSnapshot(ticket: lease.prefetchTicket())
    expect(board.captures == captures, "nothing is saved after flush")
}

do {
    let board = FakeBoard(rich)
    let lease = board.makeLease()
    send(acquire(lease, "dictated", "quick quit"), on: lease, canReadBack: false)
    board.advance(by: 0.04)
    lease.flush()
    expect(board.items == rich && abs(board.time - 100.1) < 1e-6, "quitting right after Command-V waits for the 100 ms floor only")
}

do {
    // Quitting between the last ownership check and Command-V.
    let board = FakeBoard(rich)
    let lease = board.makeLease()
    let token = acquire(lease, "dictated", "flush before paste")
    lease.flush()
    var posted = false
    let result = lease.dispatchPaste(token, canReadBack: true) { posted = true; return true }
    expect(result == .notOwned && !posted && board.items == rich && board.time == 100, "no Command-V after flush gave the clipboard back")
}

do {
    // A quit that arrives while Command-V is being posted waits for it.
    let board = FakeBoard(rich)
    let lease = board.makeLease()
    let token = acquire(lease, "dictated", "flush during paste")
    let flushed = DispatchSemaphore(value: 0)
    var stillThere = false
    _ = lease.dispatchPaste(token, canReadBack: true) {
        DispatchQueue.global().async { lease.flush(); flushed.signal() }
        Thread.sleep(forTimeInterval: 0.05)
        stillThere = board.items == text("dictated")
        return true
    }
    expect(finishes(flushed) && stillThere && board.items == rich, "flush cannot swap the clipboard while Command-V is posted")
}

do {
    let board = FakeBoard(rich)
    let lease = board.makeLease()
    let failed = acquire(lease, "dictated", "post failed")
    expect(lease.dispatchPaste(failed, canReadBack: true) { false } == .postFailed && lease.abort(failed) && board.items == rich, "a key press that failed leaves the clipboard to abort")
    let copied = acquire(lease, "dictated", "copied before post")
    board.userCopies("USER")
    expect(lease.dispatchPaste(copied, canReadBack: true) { true } == .notOwned, "a user copy just before Command-V is not pasted")
}

do {
    let board = FakeBoard(rich)
    let lease = board.makeLease()
    let token = acquire(lease, "dictated", "wait")
    let waiter = Task { await lease.waitUntilReturned(); return board.items == rich }
    try? await Task.sleep(nanoseconds: 80_000_000)
    lease.abort(token)
    let sawOriginal = await waiter.value
    expect(sawOriginal, "waiting ends only after the clipboard was given back")
}

do {
    let board = FakeBoard(rich)
    let lease = board.makeLease()
    let token = acquire(lease, "dictated", "early restore")
    send(token, on: lease, canReadBack: true)
    board.advance(by: 0.03)
    lease.pasteConfirmed(token)
    board.advance(by: 0.06)
    expect(board.items == text("dictated"), "early restore waits for the 100 ms floor")
    board.advance(by: 0.02)
    expect(board.items == rich, "early restore runs at the floor")
    board.advance(by: 5)
    expect(board.restores == 1, "the regular timer does not restore again")

    let late = acquire(lease, "dictated", "late confirmation")
    lease.pasteConfirmed(late)
    expect(board.items == text("dictated"), "confirmation without a paste is ignored")
    send(late, on: lease, canReadBack: true)
    board.advance(by: 0.3)
    lease.pasteConfirmed(late)
    expect(board.items == rich, "confirmation after the floor restores at once")
}

// MARK: - Clipboards that must not be touched

for reason: ClipboardSnapshotUnavailableReason in [.concealed, .filePromise, .tooLarge, .tooSlow, .incomplete, .denied] {
    let board = FakeBoard(rich)
    board.refusal = reason
    let lease = board.makeLease()
    lease.prefetchSnapshot(ticket: lease.prefetchTicket())
    expect(lease.acquire("dictated") == .unavailable(reason) && board.changeCount == 10 && board.items == rich && !lease.hasPendingRestore,
           "unsaved clipboard (\(reason.rawValue)) is left alone")
}

do {
    let board = FakeBoard(rich)
    board.onCapture = { board.userCopies("USER \(board.captures)") }
    let lease = board.makeLease()
    expect(lease.acquire("dictated") == .unavailable(.changedDuringRead) && board.temporaryWrites == 0, "a clipboard that keeps changing is left alone")

    board.captures = 0
    board.onCapture = { if board.captures == 1 { board.userCopies("USER") } }
    lease.abort(acquire(lease, "dictated", "changed once"))
    expect(board.items == text("USER"), "one change while saving: the newer copy is saved")
}

// MARK: - Failed writes

do {
    let board = FakeBoard(rich)
    board.failedWrites = [(clears: true, ()), (clears: false, ())]
    let lease = board.makeLease()
    expect(lease.acquire("dictated") == .writeFailed && board.items == rich && board.restores == 1, "a write that cleared the clipboard is undone")
    expect(lease.acquire("dictated") == .writeFailed && board.items == rich && board.restores == 1, "a write that changed nothing needs no restore")
    expect(!lease.hasPendingRestore, "failed writes leave no lease behind")

    board.failedRestores = 1
    lease.abort(acquire(lease, "dictated", "failed restore"))
    expect(board.items == rich, "a failed restore is tried once more")
}

// MARK: - Saving ahead of time

do {
    let board = FakeBoard(rich)
    let lease = board.makeLease()
    lease.prefetchSnapshot(ticket: lease.prefetchTicket())
    let token = acquire(lease, "dictated", "prefetched")
    expect(board.captures == 1, "a snapshot saved while recording is reused")
    lease.prefetchSnapshot(ticket: lease.prefetchTicket())
    expect(board.captures == 1, "own temporary text is never saved as an original")
    lease.abort(token)

    lease.prefetchSnapshot(ticket: lease.prefetchTicket())
    board.userCopies("USER")
    lease.abort(acquire(lease, "dictated", "stale prefetch"))
    expect(board.items == text("USER") && board.captures == 3, "a stale snapshot is taken again")

    lease.prefetchSnapshot(ticket: lease.prefetchTicket())
    lease.discardPrefetchedSnapshot()
    lease.abort(acquire(lease, "dictated", "discarded prefetch"))
    expect(board.captures == 5, "a discarded snapshot is not used")

    // The dictation is cancelled while its clipboard read is still running.
    board.onCapture = { board.onCapture = nil; lease.discardPrefetchedSnapshot() }
    lease.prefetchSnapshot(ticket: lease.prefetchTicket())
    lease.abort(acquire(lease, "dictated", "late prefetch"))
    expect(board.captures == 7, "a read that ends after the discard is not stored")

    let ticket = lease.prefetchTicket()
    lease.discardPrefetchedSnapshot()
    lease.prefetchSnapshot(ticket: ticket)
    expect(board.captures == 7, "a read that had not started before the discard never starts")
}

// MARK: - Reading a snapshot

/// Reads `items`, and reports how many representations had their data read.
func readSnapshot(
    _ items: [[(type: String, data: Data?)]],
    extraTypes: [String] = [],
    secondsPerRead: TimeInterval = 0,
    changesDuringRead: Bool = false,
    mayReadData: Bool = true,
    limits: ClipboardSnapshotLimits = .delivery
) -> (result: ClipboardSnapshotResult, reads: Int) {
    var time: TimeInterval = 0
    var reads = 0
    let result = ClipboardSnapshotReader.read(
        limits: limits,
        mayReadData: mayReadData,
        changeCount: { changesDuringRead && reads > 0 ? 8 : 7 },
        allTypes: { items.flatMap { $0.map(\.type) } + extraTypes },
        itemTypes: { items.map { $0.map(\.type) } },
        data: { item, type in
            reads += 1
            time += secondsPerRead
            return items[item].first { $0.type == type }?.data
        },
        now: { time }
    )
    return (result, reads)
}

let plain = (type: "public.utf8-plain-text", data: Data("KEEP".utf8) as Data?)

do {
    let (result, _) = readSnapshot(rich.map { $0.map { ($0.type, $0.data) } })
    expect(result == .available(ClipboardSnapshot(changeCount: 7, items: rich)), "every item and format is saved", "\(result)")
    expect(readSnapshot([]).result == .available(ClipboardSnapshot(changeCount: 7, items: [])), "an empty clipboard can be saved")
    expect(readSnapshot([[plain, ("public.utf16-external-plain-text", nil)]]).result == .available(ClipboardSnapshot(changeCount: 7, items: text("KEEP"))),
           "text formats that macOS derives are skipped")
}

let refused: [(String, ClipboardSnapshotUnavailableReason)] = [
    ("org.nspasteboard.ConcealedType", .concealed),
    ("org.nspasteboard.TransientType", .concealed),
    ("org.nspasteboard.AutoGeneratedType", .concealed),
    ("com.agilebits.onepassword", .concealed),
    ("com.apple.pasteboard.promised-file-url", .filePromise),
    ("com.apple.pasteboard.promised-file-content-type", .filePromise),
    ("com.apple.NSFilePromiseItemMetaData", .filePromise),
]
for (type, reason) in refused {
    let inItem = readSnapshot([[plain], [(type, Data())]])
    let onBoardOnly = readSnapshot([[plain]], extraTypes: [type])
    expect(inItem.result == .unavailable(reason) && onBoardOnly.result == .unavailable(reason) && inItem.reads + onBoardOnly.reads == 0,
           "\(type) is refused without reading any data")
}

expect(readSnapshot([[plain, ("com.example.lazy", nil)]]).result == .unavailable(.incomplete), "missing data makes the snapshot incomplete")
expect(readSnapshot([[plain]], changesDuringRead: true).result == .unavailable(.changedDuringRead), "a change during the read is noticed")
expect(readSnapshot([[plain], [plain], [plain]], secondsPerRead: 0.04).result == .unavailable(.tooSlow), "the 50 ms budget is enforced")
do {
    expect(ClipboardSnapshotLimits.delivery.maxTotalBytes == 64 * 1_024 * 1_024, "large copied images fit")
    let half = Data(count: ClipboardSnapshotLimits.delivery.maxTotalBytes / 2)
    expect(readSnapshot([[("public.png", half)], [("public.tiff", half)]]).result != .unavailable(.tooLarge), "exactly 64 MiB can be saved")
    expect(readSnapshot([[("public.png", half)], [("public.tiff", half + Data([1]))]]).result == .unavailable(.tooLarge), "more than 64 MiB in total is refused")
}

// MARK: - Clipboards from another device

let remoteType = "com.apple.is-remote-clipboard"
do {
    let marker = (type: remoteType, data: nil as Data?)
    let cleared = ClipboardSnapshotResult.available(ClipboardSnapshot(changeCount: 7, items: []))
    let kept = ClipboardSnapshotResult.available(ClipboardSnapshot(changeCount: 7, items: text("KEEP")))
    expect(readSnapshot([[plain, marker]]).result == kept, "remote contents are saved without the marker")
    expect(readSnapshot([[plain]], extraTypes: [remoteType], secondsPerRead: 0.25).result == kept, "remote contents get a longer limit")
    expect(readSnapshot([[plain, marker]], secondsPerRead: 0.35).result == cleared, "slow remote contents are given up")
    expect(readSnapshot([[("public.png", nil), marker]]).result == cleared, "missing remote contents are given up")
    expect(readSnapshot([[plain, marker]], changesDuringRead: true).result == .unavailable(.changedDuringRead), "a newer copy during a remote read is noticed")
    expect(readSnapshot([[("public.png", Data(count: ClipboardSnapshotLimits.delivery.maxTotalBytes + 1)), marker]]).result == cleared, "too large remote contents are given up")

    let promise = readSnapshot([[plain, marker, ("com.apple.pasteboard.promised-file-url", Data())]])
    expect(promise.result == cleared && promise.reads == 0, "a remote file promise is not read")
    let denied = readSnapshot([[plain, marker]], mayReadData: false)
    expect(denied.result == cleared && denied.reads == 0, "remote contents that macOS does not let us read are not read")
    let localDenied = readSnapshot([[plain]], mayReadData: false)
    expect(localDenied.result == .unavailable(.denied) && localDenied.reads == 0, "a denied local clipboard is still refused")
    for mayRead in [true, false] {
        let concealed = readSnapshot([[plain, marker], [("org.nspasteboard.ConcealedType", Data())]], mayReadData: mayRead)
        expect(concealed.result == .unavailable(.concealed) && concealed.reads == 0, "concealed remote contents are still refused (may read: \(mayRead))")
    }
}

do {
    // The other device never answers.
    let queue = DispatchQueue(label: "test.reads", attributes: .concurrent)
    let release = DispatchSemaphore(value: 0)
    let limits = ClipboardSnapshotLimits.delivery
    @Sendable func read(_ types: [String], blocks: Bool) -> ClipboardSnapshotResult {
        ClipboardSnapshotReader.readBounded(limits: limits, on: queue) { foundRemote in
            ClipboardSnapshotReader.read(
                limits: limits,
                foundRemote: foundRemote,
                changeCount: { 10 },
                allTypes: { types },
                itemTypes: { [types] },
                data: { _, _ in
                    if blocks { release.wait() }
                    return Data("KEEP".utf8)
                },
                now: { ProcessInfo.processInfo.systemUptime }
            )
        }
    }
    let remote = ["public.utf8-plain-text", remoteType]
    let startedAt = ProcessInfo.processInfo.systemUptime
    let stuck = read(remote, blocks: true)
    let seconds = ProcessInfo.processInfo.systemUptime - startedAt
    expect(stuck == .available(ClipboardSnapshot(changeCount: 10, items: [])) && seconds < 1, "a stuck remote read is given up in time", "\(stuck) \(seconds)")
    expect(read(["public.utf8-plain-text"], blocks: true) == .unavailable(.tooSlow), "a stuck local read is still refused")
    expect(read(remote, blocks: false) == .available(ClipboardSnapshot(changeCount: 10, items: text("KEEP"))), "a stuck read does not hold up the next one")
    release.signal()
    release.signal()

    // What the lease then does with that empty snapshot.
    let board = FakeBoard(rich)
    board.onRead = { stuck }
    let lease = board.makeLease()
    lease.prefetchSnapshot(ticket: lease.prefetchTicket())
    let token = acquire(lease, "dictated", "stuck remote")
    expect(board.captures == 2, "a remote read given up while recording is tried again at delivery")
    send(token, on: lease, canReadBack: false)
    board.advance(by: 1.1)
    expect(board.items.isEmpty && board.restores == 1, "the clipboard is empty after the paste")

    let late = FakeBoard(rich)
    late.onRead = { stuck }
    let lateLease = late.makeLease()
    lateLease.prefetchSnapshot(ticket: lateLease.prefetchTicket())
    late.onRead = nil
    let lateToken = acquire(lateLease, "dictated", "late remote")
    send(lateToken, on: lateLease, canReadBack: false)
    late.advance(by: 1.1)
    expect(late.items == rich, "content that arrives before delivery is put back")
}

print("ClipboardLeaseTests: \(passed) passed, \(failures) failed")
if failures > 0 { exit(1) }
