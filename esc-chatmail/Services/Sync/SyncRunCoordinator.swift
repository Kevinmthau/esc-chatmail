import Foundation

enum SyncRunKind: String, Sendable, Equatable {
    case foregroundInitial
    case foregroundIncremental
    case background
    case pendingActions
    case maintenance
    /// A chat composer's draft save written off the main actor, leased so that account
    /// teardown waits for it (`ChatViewModel.saveReplyDraftWithoutCleanupInterleaving`).
    case replyDraft

    var isForeground: Bool {
        switch self {
        case .foregroundInitial, .foregroundIncremental:
            return true
        case .background, .pendingActions, .maintenance, .replyDraft:
            return false
        }
    }
}

struct SyncRun: Sendable, Equatable {
    fileprivate let id: UUID
    let kind: SyncRunKind
}

struct SyncRunTask: Sendable {
    let run: SyncRun
    let task: Task<Void, Error>
}

/// Identifies the account epoch in which a piece of account-scoped work was
/// requested. A request remains valid while waiting behind ordinary sync work,
/// but any account transition invalidates it before the persistent store can be
/// replaced.
struct AccountWorkRequest: Sendable, Equatable {
    fileprivate let generation: UInt64
}

actor SyncRunCoordinator {
    static let shared = SyncRunCoordinator()

    private struct ActiveRun {
        let run: SyncRun
        let task: Task<Void, Error>?
    }

    private var activeRun: ActiveRun?
    /// Non-exclusive account-scoped leases. They run concurrently with an
    /// active sync run so an interactive local mutation is never serialized
    /// behind minutes of sync, but they still sit inside the account
    /// transition boundary: they are refused once teardown starts, and
    /// `beginQuiescence()` drains them before destructive cleanup runs.
    private var accountWorkLeases: [UUID: AccountWorkLease] = [:]
#if DEBUG
    /// The task that took each lease (`GateHoldRecord.currentTaskKey`), for the report of a
    /// lease holder asking for the exclusive run boundary.
    private var leaseHolderTaskKeys: [UUID: Int] = [:]
#endif

    /// What a lease was granted for and when, which account teardown's stall report names.
    private struct AccountWorkLease {
        let kind: SyncRunKind
        let grantedAt: ContinuousClock.Instant
    }

    /// Reports a teardown whose drain of the boundary outlasts its threshold (architecture
    /// review 2026-11, concurrency-model#2, step 3). It only logs: the drain must never go
    /// ahead while a lease is held.
    private let stallWatch: GateStallWatch
    /// The watch on a call parked for the run boundary: a line at info after a minute and a
    /// warning after five (`GateStallWatch.parkedRun`), not the drain's 5 s, because waits of
    /// seconds for the exclusive run are routine (the launch repair behind an initial sync,
    /// pending actions behind a long one) and of minutes behind a long sync, which its own
    /// over-budget line names; at warning they would be noise in Release.
    private let parkedRunStallWatch: GateStallWatch

    init(stallWatch: GateStallWatch = .standard, parkedRunStallWatch: GateStallWatch = .parkedRun) {
        self.stallWatch = stallWatch
        self.parkedRunStallWatch = parkedRunStallWatch
    }
    private var accountGeneration: UInt64 = 0
    /// While true, account teardown owns the single-flight boundary. New
    /// sync/pending-action/background runs stay parked until teardown has
    /// finished resetting account-scoped storage.
    private var isQuiescing = false
    private var quiescenceAcquisitionWaiters: [CheckedContinuation<Void, Never>] = []
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    /// Waiters of `acquireRunWithTask`, keyed so that the cancellation of one
    /// can resume it alone (`parkUntilIdleOrCancelled()`).
    private var cancellableIdleWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var workWaitingObservers: [CheckedContinuation<Void, Never>] = []
    /// Resumed only once the exclusive run and every non-exclusive lease have
    /// been released, so account teardown waits for both.
    private var boundaryDrainWaiters: [CheckedContinuation<Void, Never>] = []

    func beginRun(kind: SyncRunKind) -> SyncRun? {
        guard activeRun == nil, !isQuiescing else {
            return nil
        }

        let run = SyncRun(id: UUID(), kind: kind)
        activeRun = ActiveRun(run: run, task: nil)
        return run
    }

    func beginRunWithTask(
        kind: SyncRunKind,
        taskBuilder: () -> Task<Void, Error>
    ) -> SyncRunTask? {
        guard activeRun == nil, !isQuiescing else {
            return nil
        }

        let run = SyncRun(id: UUID(), kind: kind)
        let task = taskBuilder()
        activeRun = ActiveRun(run: run, task: task)
        return SyncRunTask(run: run, task: task)
    }

    /// Run-aware task construction lets work validate the exact lease that
    /// owns it while registering cancellation atomically with acquisition.
    func beginRunWithTask(
        kind: SyncRunKind,
        taskBuilder: (SyncRun) -> Task<Void, Error>
    ) -> SyncRunTask? {
        guard activeRun == nil, !isQuiescing else {
            return nil
        }

        let run = SyncRun(id: UUID(), kind: kind)
        let task = taskBuilder(run)
        activeRun = ActiveRun(run: run, task: task)
        return SyncRunTask(run: run, task: task)
    }

    /// Captures the current account epoch for work that may need to wait behind
    /// an active run. Work requested during teardown is rejected immediately.
    func makeAccountWorkRequest() -> AccountWorkRequest? {
        guard !isQuiescing else { return nil }
        return AccountWorkRequest(generation: accountGeneration)
    }

    /// Waits for the single-flight boundary and acquires it only if no account
    /// transition has started since `request` was created. This prevents work
    /// queued for the old account from resuming into a freshly reset store.
    func acquireRun(kind: SyncRunKind, for request: AccountWorkRequest) async -> SyncRun? {
#if DEBUG
        recordBoundaryAskedForByALeaseHolder("acquireRun")
#endif
        var parkedWaitWatch: Task<Void, Never>?
        defer { parkedWaitWatch?.cancel() }
        while true {
            guard !Task.isCancelled,
                  !isQuiescing,
                  request.generation == accountGeneration else {
                return nil
            }

            if activeRun == nil {
                let run = SyncRun(id: UUID(), kind: kind)
                activeRun = ActiveRun(run: run, task: nil)
                return run
            }

            if parkedWaitWatch == nil {
                parkedWaitWatch = watchParkedWait(waiter: "A \(kind.rawValue) run")
            }
            await parkUntilIdle()
        }
    }

    /// `acquireRun(kind:for:)` for work that can be cancelled: the task
    /// `taskBuilder` makes is registered with the run in the turn the run is
    /// taken, so `beginQuiescence()` finds either no run or a run it can
    /// cancel. Store maintenance takes its run this way. Taken through
    /// `acquireRun`, with no task, a sign-out waited for the whole of a
    /// maintenance operation before it could start.
    ///
    /// Cancelling shortens the drain and does not replace it: the caller
    /// still awaits the task and ends the run, and quiescence still waits
    /// for that.
    ///
    /// The wait for the boundary ends when the calling task is cancelled,
    /// and the answer is then nil with no task built. `acquireRun` waits for
    /// the run ahead of it to end before it looks at the cancellation. Here
    /// the caller can be a fired background task's handler, and the task is
    /// completed only once that handler has returned
    /// (`BackgroundTaskRegistry.runTaskOperation`): parked behind a sync, an
    /// expired maintenance task stayed uncompleted for as long as the sync
    /// ran.
    func acquireRunWithTask(
        kind: SyncRunKind,
        for request: AccountWorkRequest,
        taskBuilder: (SyncRun) -> Task<Void, Error>
    ) async -> SyncRunTask? {
#if DEBUG
        recordBoundaryAskedForByALeaseHolder("acquireRunWithTask")
#endif
        var parkedWaitWatch: Task<Void, Never>?
        defer { parkedWaitWatch?.cancel() }
        while true {
            guard !Task.isCancelled,
                  !isQuiescing,
                  request.generation == accountGeneration else {
                return nil
            }

            if activeRun == nil {
                let run = SyncRun(id: UUID(), kind: kind)
                let task = taskBuilder(run)
                activeRun = ActiveRun(run: run, task: task)
                return SyncRunTask(run: run, task: task)
            }

            if parkedWaitWatch == nil {
                parkedWaitWatch = watchParkedWait(waiter: "A \(kind.rawValue) run with a task")
            }
            await parkUntilIdleOrCancelled()
        }
    }

    /// Grants a non-exclusive, account-scoped lease. Unlike `acquireRun`, this
    /// never waits for the single-flight boundary, so an optimistic local
    /// mutation and its durable enqueue are not serialized behind an unrelated
    /// sync run. The account-transition contract is unchanged: the lease is
    /// refused during teardown or after any transition since `request` was
    /// made, `isActiveRun(_:)` validates it, and `beginQuiescence()` waits for
    /// it to be released before the persistent store can be replaced.
    ///
    /// Deliberately does NOT check `Task.isCancelled` (unlike `acquireRun`): a
    /// UI action from a cancelled SwiftUI task must still apply its optimistic
    /// mutation, so cancellation is not a silent-drop path here.
    ///
    /// A lease holder must never wait on the exclusive boundary
    /// (`waitUntilIdle`/`beginRun`/`acquireRun`) before releasing its lease:
    /// teardown drains leases, so that would deadlock quiescence.
    func acquireAccountWorkLease(
        kind: SyncRunKind,
        for request: AccountWorkRequest
    ) -> SyncRun? {
        guard !isQuiescing, request.generation == accountGeneration else {
            return nil
        }

        let run = SyncRun(id: UUID(), kind: kind)
        accountWorkLeases[run.id] = AccountWorkLease(kind: kind, grantedAt: stallWatch.now())
#if DEBUG
        if let taskKey = GateHoldRecord.currentTaskKey() {
            leaseHolderTaskKeys[run.id] = taskKey
        }
#endif
        return run
    }

    func endRun(_ run: SyncRun) {
#if DEBUG
        leaseHolderTaskKeys[run.id] = nil
#endif
        if accountWorkLeases.removeValue(forKey: run.id) != nil {
            // Releasing a lease does not open the single-flight boundary, so
            // idle waiters must stay parked behind `activeRun`/`isQuiescing`.
            resumeBoundaryDrainWaitersIfDrained()
            return
        }

        guard activeRun?.run.id == run.id else {
            return
        }

        activeRun = nil
        resumeBoundaryDrainWaitersIfDrained()
        resumeIdleWaitersIfAvailable()
    }

    @discardableResult
    func cancelForegroundRun() -> Bool {
        guard let activeRun, activeRun.run.kind.isForeground else {
            return false
        }

        activeRun.task?.cancel()
        return true
    }

    func waitUntilIdle() async {
#if DEBUG
        recordBoundaryAskedForByALeaseHolder("waitUntilIdle")
#endif
        guard activeRun != nil || isQuiescing else {
            return
        }

        let parkedWaitWatch = watchParkedWait(waiter: "An idle wait")
        await parkUntilIdle()
        parkedWaitWatch.cancel()
    }

    /// Watches a wait for the exclusive run boundary (`acquireRun`, `acquireRunWithTask`,
    /// `waitUntilIdle`; architecture review 2026-11, invariant-enforcement#2): once it has lasted
    /// the watch's threshold, one warning names the waiter and what holds the boundary, the
    /// exclusive run's kind or an account transition. It only reports: the wait goes on until
    /// the boundary opens. Started once a call has to park, and cancelled when the call returns.
    private func watchParkedWait(waiter: String) -> Task<Void, Never> {
        let parkedAt = parkedRunStallWatch.now()
        return parkedRunStallWatch.watch { [weak self] in
            await self?.parkedWaitStallReport(waiter: waiter, since: parkedAt)
        }
    }

    /// Nil once the boundary has opened: the waiter is about to run.
    private func parkedWaitStallReport(waiter: String, since parkedAt: ContinuousClock.Instant) -> String? {
        let holder: String
        if let activeRun {
            holder = "the \(activeRun.run.kind.rawValue) run"
        } else if isQuiescing {
            holder = "an account transition"
        } else {
            return nil
        }
        return "\(waiter) has waited \(parkedRunStallWatch.secondsSince(parkedAt)) s for the run boundary, held by \(holder)"
    }

#if DEBUG
    /// Reports a holder of an account-work lease asking for the exclusive run boundary, which
    /// an account transition's drain would wait on for good (`GateHoldRecord`).
    /// A lease bound for this task's scope (`GateHoldRecord.withLeaseScope`, which an awaited
    /// conversation turn hands over to its operation's task) is asked first, by its run's ID;
    /// then a lease this task took by hand, by the task's identity, which a lease leaked by an
    /// ended task can misattribute (`GateHoldRecord`).
    private func recordBoundaryAskedForByALeaseHolder(_ entry: String) {
        let kind: String
        if let scoped = GateHoldRecord.heldLease, accountWorkLeases[scoped.runID] != nil {
            kind = scoped.kind
        } else if let taskKey = GateHoldRecord.currentTaskKey(),
                  let heldRunID = leaseHolderTaskKeys.first(where: { $0.value == taskKey })?.key,
                  let lease = accountWorkLeases[heldRunID] {
            kind = lease.kind.rawValue
        } else {
            return
        }
        GateHoldRecord.report(
            "Gate order: \(entry) was asked for by the holder of a \(kind) lease, which an account transition's drain would wait on for good"
        )
    }
#endif

    /// Observable synchronization point for callers/tests that must know work
    /// has actually parked behind the account boundary before transitioning it.
    func waitUntilWorkIsWaiting() async {
        guard idleWaiters.isEmpty, cancellableIdleWaiters.isEmpty else { return }

        await withCheckedContinuation { continuation in
            workWaitingObservers.append(continuation)
        }
    }

    func isRunning() -> Bool {
        activeRun != nil
    }

    /// True when `beginRun` / `beginRunWithTask` would refuse right now: a run is active, or an
    /// account transition owns the boundary. A snapshot; the answer can change before the caller
    /// acts on it.
    func isBoundaryHeld() -> Bool {
        activeRun != nil || isQuiescing
    }

    func activeRunKind() -> SyncRunKind? {
        activeRun?.run.kind
    }

    func isActiveRun(_ run: SyncRun) -> Bool {
        activeRun?.run.id == run.id || accountWorkLeases[run.id] != nil
    }

    /// Whether work captured under `request` may still write: no account transition has
    /// started since it was made (`beginQuiescence`), and none has finished. A held lease
    /// stays active (`isActiveRun`) while `beginQuiescence` waits for it to be released, so
    /// a lease holder that asks this too, before each write, stops at once instead of
    /// finishing its batch while a sign-out waits (architecture review 2026-11,
    /// concurrency-model#2). A snapshot that never waits, so a lease holder may ask it: it
    /// is not the exclusive boundary.
    func isAccountWorkRequestCurrent(_ request: AccountWorkRequest) -> Bool {
        !isQuiescing && request.generation == accountGeneration
    }

    /// Prevents new account-scoped work, cancels a cancellable active run, and
    /// waits for the current owner to release the boundary. Callers must pair
    /// this with `endQuiescence()` after destructive account cleanup.
    func beginQuiescence() async {
        if isQuiescing {
            // Account teardowns are destructive and must not overlap each
            // other. Transfer the lease directly from the current owner when
            // it ends, keeping normal run acquisition blocked between them.
            await withCheckedContinuation { continuation in
                quiescenceAcquisitionWaiters.append(continuation)
            }
        } else {
            isQuiescing = true
            accountGeneration &+= 1
        }

        activeRun?.task?.cancel()

        // Drain the exclusive run and every non-exclusive account-work lease.
        // Leases are short, local, and uncancellable, and no new one can be
        // granted while `isQuiescing` stays true, so `accountWorkLeases` only
        // shrinks from here and this loop terminates.
        //
        // A drain that outlasts the watch's threshold logs what still holds the
        // boundary, and nothing more: the loop runs until it is drained. The
        // report names no waiter, which is always this teardown. The wait for an
        // earlier teardown above (`quiescenceAcquisitionWaiters`) is not watched:
        // every teardown runs inside an auth transition, so a second one is
        // already waiting at the auth-transition gate, whose wait is.
        let drainStartedAt = stallWatch.now()
        let watch = activeRun != nil || !accountWorkLeases.isEmpty
            ? stallWatch.watch { [weak self] in await self?.drainStallReport(since: drainStartedAt) }
            : nil
        while activeRun != nil || !accountWorkLeases.isEmpty {
            await withCheckedContinuation { continuation in
                boundaryDrainWaiters.append(continuation)
            }
        }
        watch?.cancel()
    }

    /// What account teardown still waits for: the exclusive run's kind, and the leases by
    /// kind with the oldest one's age. Nil once the boundary has drained.
    private func drainStallReport(since drainStartedAt: ContinuousClock.Instant) -> String? {
        guard activeRun != nil || !accountWorkLeases.isEmpty else { return nil }
        var holders: [String] = []
        if let activeRun {
            holders.append("the \(activeRun.run.kind.rawValue) run")
        }
        let leasesByKind = Dictionary(grouping: accountWorkLeases.values, by: \.kind)
        for (kind, leases) in leasesByKind.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            let oldest = leases.map(\.grantedAt).min() ?? drainStartedAt
            holders.append("\(leases.count) \(kind.rawValue) lease(s), the oldest held \(stallWatch.secondsSince(oldest)) s")
        }
        return "Account transition has waited \(stallWatch.secondsSince(drainStartedAt)) s to drain the run boundary: "
            + holders.joined(separator: "; ")
    }

    func endQuiescence() {
        guard isQuiescing else { return }
        if !quiescenceAcquisitionWaiters.isEmpty {
            let nextOwner = quiescenceAcquisitionWaiters.removeFirst()
            nextOwner.resume()
            return
        }

        isQuiescing = false
        resumeIdleWaitersIfAvailable()
    }

    private func resumeBoundaryDrainWaitersIfDrained() {
        guard activeRun == nil,
              accountWorkLeases.isEmpty,
              !boundaryDrainWaiters.isEmpty else { return }

        let waiters = boundaryDrainWaiters
        boundaryDrainWaiters.removeAll(keepingCapacity: false)
        waiters.forEach { $0.resume() }
    }

    private func parkUntilIdle() async {
        await withCheckedContinuation { continuation in
            idleWaiters.append(continuation)
            resumeWorkWaitingObservers()
        }
    }

    /// `parkUntilIdle()` for a caller that gives up when its task is
    /// cancelled. It returns when the boundary opens or the task is
    /// cancelled, whichever is first, and the caller looks at
    /// `Task.isCancelled` to tell which.
    private func parkUntilIdleOrCancelled() async {
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // Runs synchronously on this actor, so the cancellation hop
                // below can only arrive after this has installed the waiter.
                // A cancellation from before it is seen here.
                guard !Task.isCancelled else {
                    continuation.resume()
                    return
                }
                cancellableIdleWaiters[waiterID] = continuation
                resumeWorkWaitingObservers()
            }
        } onCancel: {
            Task { await self.resumeCancelledIdleWaiter(waiterID) }
        }
    }

    /// Removes the waiter as it resumes it: the boundary opening later must
    /// not resume the same continuation again.
    private func resumeCancelledIdleWaiter(_ waiterID: UUID) {
        cancellableIdleWaiters.removeValue(forKey: waiterID)?.resume()
    }

    private func resumeWorkWaitingObservers() {
        let observers = workWaitingObservers
        workWaitingObservers.removeAll(keepingCapacity: false)
        observers.forEach { $0.resume() }
    }

    private func resumeIdleWaitersIfAvailable() {
        guard activeRun == nil, !isQuiescing else { return }
        guard !idleWaiters.isEmpty || !cancellableIdleWaiters.isEmpty else { return }

        let waiters = idleWaiters + cancellableIdleWaiters.values
        idleWaiters.removeAll(keepingCapacity: false)
        cancellableIdleWaiters.removeAll(keepingCapacity: false)
        waiters.forEach { $0.resume() }
    }
}

#if DEBUG
extension GateHoldRecord {
    /// Runs `operation` with `lease` recorded as held by the current task, for as long as it
    /// runs (`GateHoldRecord`). Here, beside `SyncRun`, whose ID is this file's. It runs on its
    /// caller's actor, so a DEBUG build schedules `operation` as a release build does.
    static func withLeaseScope<Value>(
        _ lease: SyncRun,
        isolation: isolated (any Actor)? = #isolation,
        operation: () async throws -> Value
    ) async rethrows -> Value {
        guard let key = currentTaskKey() else { return try await operation() }
        let token = Token()
        var holds = current
        holds.lease = LeaseHold(
            runID: lease.id,
            kind: lease.kind.rawValue,
            binding: Binding(taskKey: key, token: token)
        )
        return try await withHolds(holds, token: token) {
            try await operation()
        }
    }
}
#endif
