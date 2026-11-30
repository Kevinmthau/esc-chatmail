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
/// `assertionFailure` once the suite has run clean with it; that switch is a change of its own,
/// and must leave out the by-task-identity lease record below, which can misattribute.
///
/// What is held is a task-local (`current`), and each holding names the task it was bound for
/// (`currentTaskKey`): it counts only in that task. A `Task {}` made inside a turn inherits the
/// task-local but is another task, so one that outlives the turn and then asks for the gate is
/// not reported, nor is the pending-action processing a turn schedules, which legally waits for
/// the boundary. An operation a holder awaits in another task is still the holder's: the
/// serializer's `perform` runs its operation in a task it makes and awaits, and hands the
/// caller's holdings over to it (`handedOver(from:to:holdingTurn:)`).
///
/// A turn is bound around the operation in the serializer. A lease is bound where its scope is
/// a closure (`withLeaseScope`, `MessageActions.performAccountWork`). The other leases are taken
/// and released by separate calls at a dozen sites, with no scope to bind, and are recorded by
/// the identity of the task that took them (`SyncRunCoordinator`). Task identities are reused
/// as soon as a task ends, so a lease leaked by an ended task, the bug this exists to name,
/// can be reported against an unrelated later task: a report's error, never an order's, and the
/// reason that record must stay out of an assertion.
enum GateHoldRecord {
    /// What the current task holds.
    struct Holds: Sendable, Equatable {
        /// The task the held conversation turn was bound for.
        var conversationTurnTaskKey: Int?
        /// The account-work lease held, by its run's ID, and the task it was bound for.
        var lease: LeaseHold?
    }

    struct LeaseHold: Sendable, Equatable {
        let runID: UUID
        let kind: String
        let taskKey: Int
    }

    @TaskLocal static var current = Holds()

    /// The current task's identity, nil outside a task. Stable while the task lives, and reused
    /// once it has ended.
    static func currentTaskKey() -> Int? {
        withUnsafeCurrentTask { $0?.hashValue }
    }

    /// Whether the current task holds a conversation's turn.
    static var holdsConversationTurn: Bool {
        guard let key = current.conversationTurnTaskKey else { return false }
        return key == currentTaskKey()
    }

    /// The lease bound for the current task, if any.
    static var heldLease: LeaseHold? {
        guard let lease = current.lease, lease.taskKey == currentTaskKey() else { return nil }
        return lease
    }

    /// The holdings an operation run in `operationKey`'s task on behalf of the caller in
    /// `callerKey`'s, which awaits it, starts with: what the caller held for itself, moved to
    /// the operation's task, and a turn where the operation holds one. Holdings bound for
    /// another task (inherited by a task that outlived the scope that bound them) are dropped.
    static func handedOver(
        _ callerHolds: Holds,
        from callerKey: Int?,
        to operationKey: Int?,
        holdingTurn: Bool
    ) -> Holds {
        var holds = Holds()
        guard let operationKey else { return holds }
        let callerHeldTurn = callerKey != nil && callerHolds.conversationTurnTaskKey == callerKey
        if holdingTurn || callerHeldTurn {
            holds.conversationTurnTaskKey = operationKey
        }
        if let lease = callerHolds.lease, lease.taskKey == callerKey {
            holds.lease = LeaseHold(runID: lease.runID, kind: lease.kind, taskKey: operationKey)
        }
        return holds
    }

    /// Where a violation goes: one warning line, unless a test injected its own. Converted to a
    /// `LogMessage` when `claude/log-redaction-rest` lands, as every `Log.warning` of a String.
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
