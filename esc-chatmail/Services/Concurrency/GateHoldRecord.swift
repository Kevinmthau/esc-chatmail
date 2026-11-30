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
/// What is held is a task-local (`current`), and each holding is a `Binding`: the task it was
/// bound for (`currentTaskKey`) and a token its scope owns. It counts only in that task, and
/// only while its scope runs (`Binding.isLive`). A `Task {}` made inside a turn inherits the
/// task-local but is another task, so one that outlives the turn and then asks for the gate is
/// not reported, nor is the pending-action processing a turn schedules, which legally waits for
/// the boundary. The token is what keeps the tasks such a task makes later from counting: a
/// task identity is reused as soon as its task ends, and a fresh task is routinely given the
/// ended operation's, so the key alone matched them (a review probe: 500 of 500 such tasks read
/// as holding the turn). An operation a holder awaits in another task is still the holder's:
/// the serializer's `perform` runs its operation in a task it makes and awaits, and hands the
/// caller's live holdings over to it (`handedOver(_:from:to:holdingTurn:token:)`).
///
/// A turn is bound around the operation in the serializer. A lease is bound where its scope is
/// a closure (`withLeaseScope`, `MessageActions.performAccountWork`). The other leases are taken
/// and released by separate calls at a dozen sites, with no scope to bind, and are recorded by
/// the identity of the task that took them (`SyncRunCoordinator`). Such a lease is not handed
/// over: an operation of a non-throwing turn or gate (`perform`) runs in a task of its own, so
/// a hand-taken lease's holder that awaits one and has it ask for the run boundary is not
/// reported. No app site does that today. Task identities are reused as soon as a task ends,
/// so a lease leaked by an ended task, the bug this exists to name, can be reported against an
/// unrelated later task: a report's error, never an order's, and the reason that record must
/// stay out of an assertion.
enum GateHoldRecord {
    /// What the current task holds.
    struct Holds: Sendable, Equatable {
        /// The held conversation turn's binding.
        var conversationTurn: Binding?
        /// The account-work lease held, by its run's ID, and its binding.
        var lease: LeaseHold?
    }

    struct LeaseHold: Sendable, Equatable {
        let runID: UUID
        let kind: String
        let binding: Binding
    }

    /// The task a holding was bound for, and the token of the scope that bound it.
    struct Binding: Sendable, Equatable {
        let taskKey: Int
        /// Weak: the binding scope owns the token, and a task-local copied into a task that
        /// outlives the scope must not keep it.
        private(set) weak var token: Token?

        init(taskKey: Int, token: Token) {
            self.taskKey = taskKey
            self.token = token
        }

        /// Whether the scope that bound it is still running.
        var isLive: Bool { token != nil }

        /// Whether it holds for the current task: bound for it, and still in force.
        var holdsForCurrentTask: Bool {
            isLive && taskKey == GateHoldRecord.currentTaskKey()
        }

        static func == (lhs: Binding, rhs: Binding) -> Bool {
            lhs.taskKey == rhs.taskKey && lhs.token === rhs.token
        }
    }

    /// Owned by a binding scope for as long as it runs (`withHolds`).
    final class Token: Sendable {}

    @TaskLocal static var current = Holds()

    /// The current task's identity, nil outside a task. Stable while the task lives, and reused
    /// once it has ended.
    static func currentTaskKey() -> Int? {
        withUnsafeCurrentTask { $0?.hashValue }
    }

    /// Whether the current task holds a conversation's turn.
    static var holdsConversationTurn: Bool {
        current.conversationTurn?.holdsForCurrentTask ?? false
    }

    /// The lease bound for the current task and still in force, if any.
    static var heldLease: LeaseHold? {
        guard let lease = current.lease, lease.binding.holdsForCurrentTask else { return nil }
        return lease
    }

    /// The holdings an operation run in `operationKey`'s task on behalf of the caller in
    /// `callerKey`'s, which awaits it, starts with, bound to `token`, which the operation's
    /// scope owns (`withHolds`): what the caller held for itself and still holds, moved to the
    /// operation's task, and a turn where the operation holds one. Holdings bound for another
    /// task, or whose scope has ended (inherited by a task that outlived it), are dropped.
    static func handedOver(
        _ callerHolds: Holds,
        from callerKey: Int?,
        to operationKey: Int?,
        holdingTurn: Bool,
        token: Token
    ) -> Holds {
        var holds = Holds()
        guard let operationKey else { return holds }
        func heldByCaller(_ binding: Binding?) -> Bool {
            guard let binding, let callerKey else { return false }
            return binding.isLive && binding.taskKey == callerKey
        }
        if holdingTurn || heldByCaller(callerHolds.conversationTurn) {
            holds.conversationTurn = Binding(taskKey: operationKey, token: token)
        }
        if let lease = callerHolds.lease, heldByCaller(lease.binding) {
            holds.lease = LeaseHold(
                runID: lease.runID,
                kind: lease.kind,
                binding: Binding(taskKey: operationKey, token: token)
            )
        }
        return holds
    }

    /// Runs `operation` with `holds` as the current task's holdings, keeping `token`, which
    /// they are bound to, alive until it returns and no longer.
    static func withHolds<Value>(
        _ holds: Holds,
        token: Token,
        isolation: isolated (any Actor)? = #isolation,
        operation: () async throws -> Value
    ) async rethrows -> Value {
        defer { withExtendedLifetime(token) {} }
        return try await $current.withValue(holds) {
            try await operation()
        }
    }

    /// Where a violation goes: one warning line, unless a test injected its own. Unredacted: a
    /// report names call sites, run and lease kinds and transition paths, which the app makes,
    /// and nothing of the mailbox's.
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
            Log.warning(LogMessage(unredacted: message), category: .performance)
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
