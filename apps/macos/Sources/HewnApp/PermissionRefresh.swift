import Dispatch
import Foundation

enum PermissionHotkeyAction: Equatable, Sendable {
    case none
    case stop
    case start
}

/// Tracks periodic permission query ownership so background polls cannot overlap, overwrite a
/// newer explicit refresh, or apply after shutdown.
struct PermissionRefreshGate: Equatable, Sendable {
    private(set) var generation: UInt64 = 0
    private(set) var activePeriodicToken: UInt64?
    private(set) var isStopped = false

    var isPeriodicInFlight: Bool {
        activePeriodicToken != nil
    }

    /// Starts a periodic poll unless shutdown has occurred or one is already running.
    mutating func beginPeriodic() -> UInt64? {
        guard !isStopped, activePeriodicToken == nil else { return nil }
        generation &+= 1
        activePeriodicToken = generation
        return generation
    }

    /// Advances the generation for an explicit refresh without clearing `activePeriodicToken`,
    /// so an already-running worker still blocks overlapping periodic polls until it returns.
    mutating func recordExplicitRefresh() {
        guard !isStopped else { return }
        generation &+= 1
    }

    /// Marks the matching periodic poll finished and reports whether its snapshot is still fresh.
    mutating func completePeriodic(token: UInt64) -> Bool {
        if activePeriodicToken == token {
            activePeriodicToken = nil
        }
        return !isStopped && token == generation
    }

    mutating func stop() {
        isStopped = true
        generation &+= 1
    }

    static func hotkeyAction(
        previous: PermissionStatus,
        next: PermissionStatus,
        hotkeyActive: Bool,
        retryShortcut: Bool
    ) -> PermissionHotkeyAction {
        let changed = next != previous
        if !next.inputMonitoring {
            return hotkeyActive ? .stop : .none
        }
        if !hotkeyActive && (changed || retryShortcut) {
            return .start
        }
        return .none
    }
}

/// Runs periodic read-only permission queries on a dedicated serial utility queue while keeping
/// explicit refreshes synchronous for callers that immediately react to the updated state.
@MainActor
final class PermissionRefreshController {
    private let queue: DispatchQueue
    private let query: @Sendable () -> PermissionStatus
    private let onApply: @MainActor (PermissionStatus, Bool) -> Void
    private var gate = PermissionRefreshGate()

    init(
        queue: DispatchQueue = DispatchQueue(
            label: "dev.nullkind.hewn.permissions",
            qos: .utility
        ),
        query: @escaping @Sendable () -> PermissionStatus,
        onApply: @escaping @MainActor (PermissionStatus, Bool) -> Void
    ) {
        self.queue = queue
        self.query = query
        self.onApply = onApply
    }

    var isStopped: Bool { gate.isStopped }
    var isPeriodicInFlight: Bool { gate.isPeriodicInFlight }

    func refreshNow(retryShortcut: Bool = false) {
        guard !gate.isStopped else { return }
        gate.recordExplicitRefresh()
        let next = query()
        onApply(next, retryShortcut)
    }

    @discardableResult
    func requestPeriodicRefresh() -> Bool {
        guard let token = gate.beginPeriodic() else { return false }
        let query = self.query
        queue.async { [weak self] in
            guard self != nil else { return }
            let next = query()
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.gate.completePeriodic(token: token) else { return }
                self.onApply(next, false)
            }
        }
        return true
    }

    func stop() {
        gate.stop()
    }
}
