import Dispatch
import Foundation

@MainActor
private enum Tally {
    static var passed = 0
    static var failed = 0

    static func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
        if condition() {
            passed += 1
            print("PASS  \(message)")
        } else {
            failed += 1
            print("FAIL [line \(line)]: \(message)")
        }
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        storage = value
    }

    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&storage)
    }
}

private let deniedStatus = PermissionStatus(microphone: .denied, accessibility: false, inputMonitoring: false)
private let grantedStatus = PermissionStatus(microphone: .granted, accessibility: true, inputMonitoring: true)
private let micOnlyStatus = PermissionStatus(microphone: .granted, accessibility: false, inputMonitoring: true)
private let axRevokedStatus = PermissionStatus(microphone: .granted, accessibility: false, inputMonitoring: false)

@MainActor
private func waitUntil(timeoutSec: TimeInterval = 2.0, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeoutSec)
    while !condition() {
        if Date() >= deadline { return false }
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
    }
    return true
}

@MainActor
private func drainMainRunLoop(seconds: TimeInterval = 0.05) {
    RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(seconds))
}

@MainActor
private func runGateTests() {
    var gate = PermissionRefreshGate()
    let t1 = gate.beginPeriodic()
    Tally.expect(t1 == 1, "first periodic token is 1")
    Tally.expect(gate.isPeriodicInFlight, "gate reports periodic poll in flight")
    Tally.expect(gate.beginPeriodic() == nil, "overlapping periodic poll is rejected")

    Tally.expect(
        !gate.completePeriodic(token: 99),
        "unknown token completion is rejected"
    )
    Tally.expect(
        gate.isPeriodicInFlight,
        "unknown token does not clear active periodic poll"
    )

    gate.recordExplicitRefresh()
    Tally.expect(
        gate.beginPeriodic() == nil,
        "explicit refresh does not allow overlapping with still-running periodic poll"
    )
    Tally.expect(
        !gate.completePeriodic(token: 1),
        "stale periodic poll after explicit refresh is discarded"
    )
    Tally.expect(
        !gate.isPeriodicInFlight,
        "stale periodic completion clears in-flight state"
    )

    let t2 = gate.beginPeriodic()
    Tally.expect(t2 == 3, "next periodic poll gets fresh generation token")
    Tally.expect(
        gate.completePeriodic(token: 3),
        "uninterrupted periodic poll is accepted"
    )
    Tally.expect(!gate.isPeriodicInFlight, "accepted periodic poll clears in-flight state")

    let t3 = gate.beginPeriodic()
    Tally.expect(t3 == 4, "periodic poll before stop starts normally")
    gate.stop()
    Tally.expect(gate.isStopped, "stop marks gate stopped")
    Tally.expect(gate.beginPeriodic() == nil, "periodic poll rejected after stop")
    Tally.expect(!gate.completePeriodic(token: 4), "in-flight poll rejected after stop")
    Tally.expect(!gate.isPeriodicInFlight, "post-stop completion still clears in-flight state")

    Tally.expect(
        PermissionRefreshGate.hotkeyAction(
            previous: grantedStatus,
            next: axRevokedStatus,
            hotkeyActive: true,
            retryShortcut: false
        ) == .stop,
        "revoking input monitoring stops active hotkey"
    )
    Tally.expect(
        PermissionRefreshGate.hotkeyAction(
            previous: deniedStatus,
            next: deniedStatus,
            hotkeyActive: false,
            retryShortcut: true
        ) == .none,
        "missing input monitoring never starts hotkey even on retry"
    )
    Tally.expect(
        PermissionRefreshGate.hotkeyAction(
            previous: deniedStatus,
            next: grantedStatus,
            hotkeyActive: false,
            retryShortcut: false
        ) == .start,
        "granting input monitoring starts inactive hotkey without retry"
    )
    Tally.expect(
        PermissionRefreshGate.hotkeyAction(
            previous: grantedStatus,
            next: grantedStatus,
            hotkeyActive: false,
            retryShortcut: false
        ) == .none,
        "periodic poll does not retry unchanged granted permission"
    )
    Tally.expect(
        PermissionRefreshGate.hotkeyAction(
            previous: grantedStatus,
            next: grantedStatus,
            hotkeyActive: false,
            retryShortcut: true
        ) == .start,
        "explicit refresh retries unchanged granted permission"
    )
    Tally.expect(
        PermissionRefreshGate.hotkeyAction(
            previous: micOnlyStatus,
            next: grantedStatus,
            hotkeyActive: false,
            retryShortcut: false
        ) == .start,
        "change in permission snapshot while input monitoring granted matches existing start behavior"
    )
    Tally.expect(
        PermissionRefreshGate.hotkeyAction(
            previous: grantedStatus,
            next: grantedStatus,
            hotkeyActive: true,
            retryShortcut: true
        ) == .none,
        "already active hotkey stays running"
    )
}

@MainActor
private func runControllerTests() {
    // 1. Periodic poll executes off main, applies on main with retryShortcut == false.
    do {
        let queryWasOffMain = LockedBox<Bool?>(nil)
        var applied: [(PermissionStatus, Bool, Bool)] = []
        let controller = PermissionRefreshController(
            queue: DispatchQueue(label: "test.perm.offmain", qos: .utility),
            query: {
                queryWasOffMain.withLock { $0 = !Thread.isMainThread }
                return grantedStatus
            },
            onApply: { status, retry in
                applied.append((status, retry, Thread.isMainThread))
            }
        )
        Tally.expect(controller.requestPeriodicRefresh(), "periodic refresh starts")
        Tally.expect(
            waitUntil { applied.count == 1 },
            "periodic refresh delivers result on main"
        )
        Tally.expect(queryWasOffMain.withLock { $0 } == true, "periodic query ran off main thread")
        Tally.expect(
            applied.first.map { $0.0 == grantedStatus && $0.1 == false && $0.2 == true } == true,
            "periodic apply ran on main with retryShortcut=false"
        )
        Tally.expect(!controller.isPeriodicInFlight, "in-flight clears after periodic apply")
    }

    // 2. Overlap prevention, stale periodic suppression after explicit refresh, and later revocation.
    do {
        let enteredFirst = DispatchSemaphore(value: 0)
        let releaseFirst = DispatchSemaphore(value: 0)
        let queryCount = LockedBox(0)
        let nextPeriodicStatus = LockedBox(deniedStatus)
        var applied: [(PermissionStatus, Bool)] = []

        let controller = PermissionRefreshController(
            queue: DispatchQueue(label: "test.perm.stale", qos: .utility),
            query: {
                let n = queryCount.withLock { value -> Int in
                    value += 1
                    return value
                }
                if n == 1 {
                    enteredFirst.signal()
                    _ = releaseFirst.wait(timeout: .now() + 2)
                    return deniedStatus
                }
                if Thread.isMainThread {
                    return grantedStatus
                }
                return nextPeriodicStatus.withLock { $0 }
            },
            onApply: { status, retry in
                applied.append((status, retry))
            }
        )

        Tally.expect(controller.requestPeriodicRefresh(), "first periodic poll starts")
        Tally.expect(
            enteredFirst.wait(timeout: .now() + 2) == .success,
            "first periodic poll entered worker"
        )
        Tally.expect(!controller.requestPeriodicRefresh(), "overlapping periodic poll skipped")

        controller.refreshNow(retryShortcut: true)
        Tally.expect(
            applied.count == 1 && applied[0].0 == grantedStatus && applied[0].1 == true,
            "explicit refresh runs synchronously with retryShortcut=true"
        )
        Tally.expect(
            !controller.requestPeriodicRefresh(),
            "periodic poll still skipped while superseded worker is executing"
        )

        releaseFirst.signal()
        Tally.expect(
            waitUntil { !controller.isPeriodicInFlight },
            "superseded worker clears in-flight flag"
        )
        drainMainRunLoop()
        Tally.expect(
            applied.count == 1,
            "stale periodic result does not overwrite newer explicit refresh"
        )

        nextPeriodicStatus.withLock { $0 = axRevokedStatus }
        Tally.expect(
            controller.requestPeriodicRefresh(),
            "periodic poll resumes after stale worker completes"
        )
        Tally.expect(
            waitUntil { applied.count == 2 },
            "subsequent revocation poll delivers result"
        )
        Tally.expect(
            applied[1].0 == axRevokedStatus && applied[1].1 == false,
            "revocation snapshot delivered cleanly"
        )
    }

    // 3. Shutdown race: in-flight periodic result and post-stop calls are ignored.
    do {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let queryCount = LockedBox(0)
        var appliedCount = 0

        let controller = PermissionRefreshController(
            queue: DispatchQueue(label: "test.perm.shutdown", qos: .utility),
            query: {
                queryCount.withLock { $0 += 1 }
                entered.signal()
                _ = release.wait(timeout: .now() + 2)
                return grantedStatus
            },
            onApply: { _, _ in
                appliedCount += 1
            }
        )

        Tally.expect(controller.requestPeriodicRefresh(), "pre-shutdown periodic poll starts")
        Tally.expect(
            entered.wait(timeout: .now() + 2) == .success,
            "pre-shutdown periodic poll entered worker"
        )
        controller.stop()
        release.signal()
        Tally.expect(
            waitUntil { !controller.isPeriodicInFlight },
            "in-flight poll finishes cleanly after stop"
        )
        drainMainRunLoop()
        Tally.expect(appliedCount == 0, "in-flight poll result ignored after stop")
        Tally.expect(!controller.requestPeriodicRefresh(), "periodic poll ignored after stop")
        controller.refreshNow(retryShortcut: true)
        Tally.expect(queryCount.withLock { $0 } == 1, "explicit refresh ignored after stop")
        Tally.expect(appliedCount == 0, "explicit refresh does not apply after stop")
    }

    // 4. Deallocation race: worker does not retain controller while blocked.
    do {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let appliedCount = LockedBox(0)
        weak var weakController: PermissionRefreshController?

        do {
            let controller = PermissionRefreshController(
                queue: DispatchQueue(label: "test.perm.deinit", qos: .utility),
                query: {
                    entered.signal()
                    _ = release.wait(timeout: .now() + 2)
                    finished.signal()
                    return grantedStatus
                },
                onApply: { _, _ in
                    appliedCount.withLock { $0 += 1 }
                }
            )
            weakController = controller
            Tally.expect(controller.requestPeriodicRefresh(), "deinit test periodic poll starts")
            Tally.expect(
                entered.wait(timeout: .now() + 2) == .success,
                "deinit test worker entered query"
            )
        }

        Tally.expect(weakController == nil, "controller deallocates while query is in flight")
        release.signal()
        Tally.expect(
            finished.wait(timeout: .now() + 2) == .success,
            "deinit test worker finished cleanly"
        )
        drainMainRunLoop()
        Tally.expect(appliedCount.withLock { $0 } == 0, "deallocated controller never applies result")
    }
}

runGateTests()
runControllerTests()
print("\nPermissionRefreshTests: \(Tally.passed) passed, \(Tally.failed) failed")
if Tally.failed > 0 {
    exit(1)
}
