import Foundation

#if DEBUG
/// A DEBUG-only record of what the current task holds at the app's hand-rolled gates, which
/// reports the three orders that hang with nothing to see (architecture review 2026-11,
/// invariant-enforcement#2, step 4):
///
/// - a holder of a conversation's turn asking for the cleanup-sensitive gate
///   (`ConversationRollupMutationSerializer`: the order is the gate, then the turn, and a send
///   that holds the gate and waits for that turn is then waited on by the holder);
/// - a holder of an account-work lease asking for the exclusive run boundary (`acquireRun`,
///   `acquireRunWithTask`, `waitUntilIdle`; `SyncRunCoordinator`: teardown drains leases while
///   it holds the boundary closed, so the lease is never released);
/// - an auth transition started inside one (`AuthSession`: the transition gate has no
///   reentrancy and its wait cannot be cancelled).
///
/// It only reports, through `report`, which logs a warning unless a test replaced it; nothing
/// it does reaches a gate, and a release build has none of it. The review's step 4 makes it an
/// `assertionFailure` once the suite has run clean with it; that switch is a change of its own.
///
/// The turn is recorded as a task-local, bound around the operation alone (the serializer's
/// `perform` runs it in a task of its own and `performThrowing` in the caller's; the binding is
/// in both places). A `Task {}` made inside a turn inherits it, so a task that outlives the turn
/// and then asks for the gate is reported too, which is a report's error only. Leases and
/// transitions have no scope to bind to (each is taken and released by separate calls, at a
/// dozen sites), so they are recorded by the identity of the task that took them
/// (`currentTaskKey`): a child task is another task and is not recorded as a holder.
enum GateHoldRecord {
    /// True inside an operation that holds a conversation's turn.
    @TaskLocal static var holdsConversationTurn = false

    /// The current task's identity, nil outside a task. Stable while the task lives; a task
    /// that ended and left a lease or a transition behind could have its identity reused,
    /// which a report could then name wrongly, never a gate's order.
    static func currentTaskKey() -> Int? {
        withUnsafeCurrentTask { $0?.hashValue }
    }

    /// Where a violation goes: one warning line, unless a test injected its own.
    static func report(_ message: String) {
        reporter.current(message)
    }

    /// Replaces the reporter for a test and gives back a restore to call at its end.
    static func replaceReporter(_ reporter: @escaping @Sendable (String) -> Void) -> @Sendable () -> Void {
        let previous = Self.reporter.swap(reporter)
        return { _ = Self.reporter.swap(previous) }
    }

    private static let reporter = Reporter()

    /// The lock guards `stored`.
    private final class Reporter: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: @Sendable (String) -> Void = { message in
            Log.warning(message, category: .performance)
        }

        var current: @Sendable (String) -> Void {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }

        func swap(_ new: @escaping @Sendable (String) -> Void) -> @Sendable (String) -> Void {
            lock.lock()
            defer { lock.unlock() }
            let old = stored
            stored = new
            return old
        }
    }
}
#endif
