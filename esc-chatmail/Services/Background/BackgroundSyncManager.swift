#if os(iOS)
import Foundation
import BackgroundTasks

/// Main orchestrator for background sync operations.
///
/// iOS only, like the rest of the BGTask layer: every `BG*` type is
/// unavailable on macOS, where the foreground sync session runs for as long
/// as the app does instead (`AppLifecyclePolicy`).
final class BackgroundSyncManager {
    static let shared = BackgroundSyncManager()

    static let catchUpRetryDelay: TimeInterval = 5 * 60

    // MARK: - Components

    private let taskScheduler: any BackgroundTaskScheduling
    private let stateManager: BackgroundSyncStateManager
    private let defaults: UserDefaults
    private let authoritativeSyncExecutorProvider: @MainActor @Sendable () -> any BackgroundMailboxSyncExecuting
    private let authoritativeSyncReadiness: @Sendable () async -> BackgroundLaunchReadiness
    private let authoritativeSyncIsAuthenticated: @MainActor @Sendable () -> Bool
    private let authoritativeSyncIsDurablySignedOut: @MainActor @Sendable () -> Bool
    /// Sends queued actions before the sync, as many and for as long as the budget allows
    /// (`PendingActionsManager.drainForBackgroundTask(limit:timeLimit:)`). What it answers is
    /// journaled and nothing else: never the task's success, its backoff or the cursor.
    private let drainPendingActions: @Sendable (BackgroundMailboxSyncBudget) async -> BackgroundPendingActionDrainOutcome
    /// Where each run's outcome is recorded (`BackgroundRunJournal`).
    private let runJournal: BackgroundRunJournal
    private let now: @Sendable () -> Date
    /// Where an expired run's warning goes (`BackgroundTaskExpiryReport`).
    private let reportExpiry: @Sendable (String) -> Void
    /// Takes a background-execution assertion and returns the closure that
    /// releases it. `armBackgroundTasksForSceneBackground()`'s pending checks
    /// are async, so without the assertion iOS could suspend the process
    /// between the scene transition and the deferred submits, silently losing
    /// the arm for that backgrounding. The default cancels that arm and
    /// releases on UIKit's expiration handler too
    /// (`SceneBackgroundAssertionLatch`) — an unended assertion past its grant
    /// is a watchdog kill, not a suspension.
    private let beginSceneBackgroundAssertion: @MainActor @Sendable (
        _ onExpiration: @escaping @MainActor @Sendable () -> Void
    ) -> (@MainActor @Sendable () -> Void)

    init(
        taskScheduler: any BackgroundTaskScheduling = BackgroundTaskScheduler.shared,
        defaults: UserDefaults = .standard,
        authoritativeSyncExecutorProvider: @escaping @MainActor @Sendable () -> any BackgroundMailboxSyncExecuting = {
            SyncEngine.shared
        },
        authoritativeSyncReadiness: @escaping @Sendable () async -> BackgroundLaunchReadiness = {
            await AppStartupBootstrap.shared.prepareForBackgroundSync()
        },
        authoritativeSyncIsAuthenticated: @escaping @MainActor @Sendable () -> Bool = {
            AuthSession.shared.canAccessMailbox
        },
        authoritativeSyncIsDurablySignedOut: @escaping @MainActor @Sendable () -> Bool = {
            AuthSession.shared.isDurablySignedOut()
        },
        drainPendingActions: @escaping @Sendable (BackgroundMailboxSyncBudget) async -> BackgroundPendingActionDrainOutcome = { budget in
            // The unit-test host's shared queue and run boundary are the tests' own: a suite
            // that drives the worker passes a drain of its own.
            guard !RuntimeEnvironment.isRunningUnitTests else { return .gated }
            return await PendingActionsManager.shared.drainForBackgroundTask(
                limit: budget.pendingActionDrainLimit,
                timeLimit: budget.pendingActionDrainTimeLimit
            )
        },
        beginSceneBackgroundAssertion: @escaping @MainActor @Sendable (
            _ onExpiration: @escaping @MainActor @Sendable () -> Void
        ) -> (@MainActor @Sendable () -> Void) = { onExpiration in
            let latch = SceneBackgroundAssertionLatch()
            latch.begin(
                name: "BackgroundSyncManager.armBackgroundTasksForSceneBackground",
                onExpiration: onExpiration
            )
            return { latch.end() }
        },
        runJournal: BackgroundRunJournal = .shared,
        now: @escaping @Sendable () -> Date = { Date() },
        reportExpiry: @escaping @Sendable (String) -> Void = BackgroundTaskExpiryReport.warning
    ) {
        self.reportExpiry = reportExpiry
        self.taskScheduler = taskScheduler
        self.stateManager = BackgroundSyncStateManager()
        self.defaults = defaults
        self.authoritativeSyncExecutorProvider = authoritativeSyncExecutorProvider
        self.authoritativeSyncReadiness = authoritativeSyncReadiness
        self.authoritativeSyncIsAuthenticated = authoritativeSyncIsAuthenticated
        self.authoritativeSyncIsDurablySignedOut = authoritativeSyncIsDurablySignedOut
        self.drainPendingActions = drainPendingActions
        self.beginSceneBackgroundAssertion = beginSceneBackgroundAssertion
        self.runJournal = runJournal
        self.now = now

        setupTaskHandlers()
    }

    private func setupTaskHandlers() {
        taskScheduler.onAppRefresh = { [weak self] task in
            self?.handleAppRefresh(task: task)
        }
        taskScheduler.onProcessing = { [weak self] task in
            self?.handleProcessing(task: task)
        }
    }

    // MARK: - Public API

    func registerBackgroundTasks() {
        taskScheduler.registerBackgroundTasks()
    }

    /// Arms both background-task requests when the scene enters the background.
    ///
    /// The policy lives here rather than in the scene handler so it stays
    /// spy-testable (the App struct runs under no test plan). Both submits are
    /// guarded because a `BGTaskScheduler` re-submit with a pending identifier
    /// REPLACES the pending request: unguarded scheduling on every
    /// backgrounding postponed the processing task indefinitely (the scene
    /// handler's original bug), and an unguarded refresh re-arm resets a
    /// sooner-dated backoff/catch-up retry sharing the refresh identifier to
    /// the plain 15-minute cadence. Skipping the refresh re-arm never
    /// postpones it: every refresh submit path uses a delay of at most
    /// 15 minutes, so a pending request always begins no later than a fresh
    /// submit would.
    ///
    /// The pending checks are async (`getPendingTaskRequests`), so the submits
    /// no longer complete synchronously inside the scene callback; the
    /// background-execution assertion taken here, before the transition
    /// completes, keeps the process runnable until the arm finishes —
    /// restoring the schedule-before-suspend guarantee the synchronous calls
    /// had.
    @MainActor
    func armBackgroundTasksForSceneBackground() {
        guard canScheduleAuthoritativeSync() else {
            Log.debug("Scene-background arm skipped: cannot access mailbox", category: .background)
            return
        }
        let cancellationLatch = BackgroundTaskCancellationLatch()
        let endAssertion = beginSceneBackgroundAssertion {
            cancellationLatch.expire()
        }
        let armTask = Task {
            defer { endAssertion() }
            guard !Task.isCancelled else { return }
            let refreshPending = await taskScheduler.isAppRefreshTaskPending()
            guard !Task.isCancelled else { return }
            let processingPending = await taskScheduler.isProcessingTaskPending()
            // Re-checked in the same MainActor slice as the submits: sign-out
            // drops the gate and then sweeps pending requests
            // (cancelPendingTaskRequests) while this Task is suspended in the
            // pending fetches, so a submit behind a stale gate would re-arm
            // the wakes that sweep just disarmed. With gate and submits in
            // one suspension-free slice, an arm either wholly precedes the
            // sweep (its submits get swept) or observes the dropped gate and
            // submits nothing.
            guard !Task.isCancelled, canScheduleAuthoritativeSync() else {
                Log.debug("Scene-background arm abandoned during pending checks", category: .background)
                return
            }
            if refreshPending {
                Log.debug("Skipping still-pending refresh request", category: .background)
            } else {
                taskScheduler.scheduleAppRefresh()
            }
            if processingPending {
                Log.debug("Skipping still-pending processing request", category: .background)
            } else {
                taskScheduler.scheduleProcessingTask()
            }
        }
        // The Task inherits MainActor isolation and cannot begin until this
        // synchronous method returns. Installation therefore precedes work;
        // the latch also remembers a test/system expiration delivered while
        // the assertion itself is being created.
        cancellationLatch.install {
            armTask.cancel()
        }
    }

    /// Submits a processing-task request only when none is already pending.
    /// A `BGTaskScheduler` re-submit with the same identifier REPLACES the
    /// pending request and pushes its `earliestBeginDate` another hour out,
    /// so a caller that fires on every scene-background transition would
    /// otherwise postpone the processing task indefinitely.
    ///
    /// Best-effort, not atomic: the pending check and the submit straddle an
    /// await, so concurrent arm attempts can race. A racing re-submit shifts
    /// `earliestBeginDate` only by the race window (each submit re-anchors to
    /// its own "now"), never by the pending request's full interval.
    func scheduleProcessingTaskIfNotPending(
        schedulingGate: BackgroundTaskSchedulingGate? = nil
    ) async {
        guard !Task.isCancelled else { return }
        if await !taskScheduler.isProcessingTaskPending() {
            // Pair the post-await auth/cancellation re-check and submit in one
            // MainActor slice. If sign-out wins first, this submits nothing;
            // if this wins first, sign-out's subsequent cancellation sweeps it.
            // The cancellation check also covers expiration while the pending
            // query or actor hop was suspended.
            await MainActor.run {
                guard !Task.isCancelled, canScheduleAuthoritativeSync() else { return }
                submitIfSchedulingActive(schedulingGate) {
                    taskScheduler.scheduleProcessingTask()
                }
            }
        }
    }

    // MARK: - Task Handlers

    private func handleAppRefresh(task: BGAppRefreshTask) {
        taskScheduler.scheduleAppRefresh()
        let budget = nextAppRefreshBudget()
        if budget == .shortenedAppRefresh {
            // A warning, so a Release build says it: a refresh that keeps taking the
            // shortened slice is otherwise silent.
            Log.warning(
                "App refresh takes the shortened slice: the last one expired or ran \(Int(AppRefreshSlicePolicy.overlongRunDuration)) s or more",
                category: .background
            )
        }
        runBackgroundTask(task, budget: budget)
    }

    /// The next app refresh's budget: shortened after one that expired or ran
    /// long (`AppRefreshSlicePolicy`), whose outcome
    /// `runBackgroundTaskOperation` records.
    func nextAppRefreshBudget() -> BackgroundMailboxSyncBudget {
        AppRefreshSlicePolicy.budget(lastRefreshOverran: defaults.bool(forKey: SyncConfig.lastAppRefreshOverranKey))
    }

    private func handleProcessing(task: BGProcessingTask) {
        taskScheduler.scheduleProcessingTask()
        runBackgroundTask(task, budget: .processing)
    }

    /// Shared implementation for both app-refresh and processing background
    /// tasks. Completion is exactly once and waits for cancellation cleanup.
    private func runBackgroundTask(_ task: BGTask, budget: BackgroundMailboxSyncBudget) {
        runBackgroundTaskOperation(
            budget: budget,
            journalName: Self.journalName(for: budget),
            installExpirationHandler: { handler in
                task.expirationHandler = handler
            },
            onComplete: { success in
                task.setTaskCompleted(success: success)
            }
        )
    }

    /// The run's name in `BackgroundRunJournal`: a shortened refresh is named apart, so
    /// Share Diagnostics shows a device stuck on it.
    static func journalName(for budget: BackgroundMailboxSyncBudget) -> String {
        switch budget {
        case .shortenedAppRefresh: return "appRefreshShortened"
        case .appRefresh: return "appRefresh"
        case .processing: return "processing"
        }
    }

    /// Closure-based core keeps the BGTask-only lifecycle ordering directly
    /// testable; Apple exposes no public initializer for its task subclasses.
    func runBackgroundTaskOperation(
        budget: BackgroundMailboxSyncBudget,
        journalName: String,
        installExpirationHandler: (@escaping () -> Void) -> Void,
        onComplete: @escaping (Bool) -> Void
    ) {
        let startedAt = now()
        let journal = runJournal
        let now = self.now
        journal.recordStart(task: journalName, startedAt: startedAt)
        let lifecycleState = BackgroundTaskLifecycleState()
        let latch = BackgroundTaskCompletionLatch(
            lifecycleState: lifecycleState,
            onComplete: onComplete
        )
        let schedulingGate = BackgroundTaskSchedulingGate(
            lifecycleState: lifecycleState
        )
        let cancellationLatch = BackgroundTaskCancellationLatch()
        let workerStartGate = BackgroundTaskWorkerStartGate()

        let reportExpiryOnce = BackgroundTaskExpiryReport.Once(report: reportExpiry)
        let durationBudget: SyncRunDurationPolicy.Budget = budget == .appRefresh ? .appRefreshSync : .processingSync

        // Install expiration before launching the worker. The cancellation
        // latch remembers an expiration that beats worker creation, while the
        // scheduling gate closes immediately on the system callback's thread.
        installExpirationHandler {
            // One atomic transition both rejects later scheduling and forces
            // the worker's eventual completion result to failure.
            lifecycleState.expire()
            cancellationLatch.expire()
            // After the latches, from the start taken before this was installed.
            reportExpiryOnce(BackgroundTaskExpiryReport.message(
                task: journalName,
                elapsed: now().timeIntervalSince(startedAt),
                budget: durationBudget
            ))
        }

        let backgroundTask = Task { [weak self] in
            // `Task` starts eagerly. Do not inspect auth or touch the sync
            // engine until expiration can cancel this exact worker.
            await workerStartGate.waitUntilOpen()
            guard let self = self else {
                return RunResult(outcome: .cancelled, storeDeferralReason: nil, pendingActionDrain: nil)
            }
            return await self.performAuthoritativeSyncRun(
                budget: budget,
                schedulingGate: schedulingGate
            )
        }
        cancellationLatch.install {
            backgroundTask.cancel()
        }
        workerStartGate.open()

        // Completion is owned by a separate waiter so it runs only after the
        // cancelled worker (including its durable-sign-out sweep and sync
        // engine cleanup) has actually returned.
        Task {
            let result = await backgroundTask.value
            latch.complete(success: result.outcome.reportsSuccess) { reported, didExpire in
                // Before `setTaskCompleted`, after which iOS may suspend the process.
                journal.record(
                    task: journalName,
                    startedAt: startedAt,
                    endedAt: now(),
                    outcome: result.outcome,
                    storeDeferralReason: result.storeDeferralReason,
                    pendingActionDrain: result.pendingActionDrain,
                    reported: reported,
                    expired: didExpire
                )
            }
        }
    }

    /// Records how an app refresh ended (`AppRefreshSlicePolicy`). A slice's verdict is
    /// timed on `now`, the wall clock, from the slice's start, so the readiness wait is not
    /// counted; an answer the executor gave with no slice (`ranASlice`) puts back the
    /// verdict the start replaced, so a refresh blocked, offline, out of disk or waiting out
    /// a rate limit decides nothing, as one signed out or cancelled first never wrote. Not
    /// written once the session the refresh ran in has lost the mailbox: a sign-out
    /// meanwhile removed the key with that account's sync defaults, and the verdict was that
    /// account's. HONEST SCOPE: a sign-out and a sign-in to another account inside one
    /// refresh would still hand the verdict on, which shortens one refresh.
    private func recordAppRefreshEnd(
        ranASlice: Bool,
        verdictBefore: Bool?,
        startedAt: Date,
        expired: Bool
    ) async {
        let duration = now().timeIntervalSince(startedAt)
        let sessionStillHasTheMailbox = await MainActor.run { authoritativeSyncIsAuthenticated() }
        guard sessionStillHasTheMailbox else { return }
        guard ranASlice else {
            if let verdictBefore {
                defaults.set(verdictBefore, forKey: SyncConfig.lastAppRefreshOverranKey)
            } else {
                defaults.removeObject(forKey: SyncConfig.lastAppRefreshOverranKey)
            }
            return
        }
        defaults.set(
            AppRefreshSlicePolicy.overran(expired: expired, duration: duration),
            forKey: SyncConfig.lastAppRefreshOverranKey
        )
    }

    /// Executes the authoritative model-v3 sync and preserves structured task
    /// cancellation so a `BGTask` expiration reaches the exact underlying run.
    func performAuthoritativeSync(
        budget: BackgroundMailboxSyncBudget = .processing,
        schedulingGate: BackgroundTaskSchedulingGate? = nil
    ) async -> Bool {
        await performAuthoritativeSyncOutcome(budget: budget, schedulingGate: schedulingGate).reportsSuccess
    }

    /// How a run ended, as its journal entry says it.
    struct RunResult: Equatable, Sendable {
        let outcome: BackgroundRunOutcome
        /// Why the store was left closed, for a `storeMigrationDeferred` run.
        let storeDeferralReason: BackgroundStoreAdmission.DeclineReason?
        /// What the drain of the pending-action queue did, for a run that reached it.
        let pendingActionDrain: BackgroundPendingActionDrainRecord?
    }

    /// `performAuthoritativeSyncOutcome`, with the reason a run that left the store closed
    /// gives its journal entry.
    func performAuthoritativeSyncRun(
        budget: BackgroundMailboxSyncBudget = .processing,
        schedulingGate: BackgroundTaskSchedulingGate? = nil
    ) async -> RunResult {
        var storeDeferralReason: BackgroundStoreAdmission.DeclineReason?
        var pendingActionDrain: BackgroundPendingActionDrainRecord?
        let outcome = await performAuthoritativeSyncOutcome(
            budget: budget,
            schedulingGate: schedulingGate,
            onStoreDeferral: { storeDeferralReason = $0 },
            onPendingActionDrain: { pendingActionDrain = BackgroundPendingActionDrainRecord($0) }
        )
        return RunResult(
            outcome: outcome,
            storeDeferralReason: storeDeferralReason,
            pendingActionDrain: pendingActionDrain
        )
    }

    /// `performAuthoritativeSync`, saying how the run ended (`BackgroundRunJournal`). Its
    /// `reportsSuccess` is exactly the Bool the run used to return.
    func performAuthoritativeSyncOutcome(
        budget: BackgroundMailboxSyncBudget = .processing,
        schedulingGate: BackgroundTaskSchedulingGate? = nil,
        onStoreDeferral: (BackgroundStoreAdmission.DeclineReason) -> Void = { _ in },
        onPendingActionDrain: (BackgroundPendingActionDrainOutcome) -> Void = { _ in }
    ) async -> BackgroundRunOutcome {
        if Task.isCancelled {
            // Handlers re-arm their ordinary cadence before launching the
            // worker. Expiration can cancel that worker before it starts, but
            // a definitively signed-out stale delivery must still sweep the
            // request the handler just submitted.
            await cancelPendingRequestsIfDurablySignedOut()
            return .cancelled
        }
        switch await authoritativeSyncReadiness() {
        case .ready:
            break
        case .storeMigrationDeferred(let reason):
            onStoreDeferral(reason)
            // The store was left closed for the next foreground launch
            // (`BackgroundStoreAdmission`). Not a failure: no backoff, and the
            // handler already queued the ordinary cadence. A definitively
            // signed-out device still sweeps the request its handler re-armed,
            // as a cancelled run does, or its wakes would decline for good.
            await cancelPendingRequestsIfDurablySignedOut()
            return .storeMigrationDeferred
        case .notReady:
            // Bootstrap failure is a real failure, not a verdict on the mailbox,
            // so it takes the same bounded backoff as any other failed run. An
            // expired or definitively signed-out task must not queue more work.
            await scheduleReadinessFailureRetryIfRunnable(schedulingGate: schedulingGate)
            return .notReady
        }
        if Task.isCancelled {
            // Readiness can finish after expiration. As at entry, a stale
            // signed-out delivery must still remove the cadence its handler
            // re-armed before launching this worker.
            await cancelPendingRequestsIfDurablySignedOut()
            return .cancelled
        }
        // `UserDefaults` is thread-safe but not `Sendable`; the session check below writes
        // one key with it.
        nonisolated(unsafe) let defaults = self.defaults
        let (canAccessMailbox, wasDurablySignedOut, verdictBefore) = await MainActor.run { () -> (Bool, Bool, Bool?) in
            let isDurablySignedOut = authoritativeSyncIsDurablySignedOut()
            guard authoritativeSyncIsAuthenticated(), !isDurablySignedOut else {
                // A stale request delivered after logout is a successful no-op.
                // Devices that signed out before #171 are otherwise stuck in a
                // perpetual re-arm chain because handlers re-arm at entry.
                // Only a definitive verdict may self-heal the old request: a
                // transient restore failure must preserve a live cadence.
                if isDurablySignedOut {
                    taskScheduler.cancelPendingTaskRequests()
                }
                return (false, isDurablySignedOut, nil)
            }
            // An app refresh is an overrun until its slice's end says otherwise: one killed
            // after its expiry, or by the watchdog, reaches no line below and must still
            // shorten the next. Written here, in the turn that found the session, so a
            // sign-out cannot clear the key between the check and the write.
            var verdictBefore: Bool?
            if budget.isAppRefresh {
                verdictBefore = defaults.object(forKey: SyncConfig.lastAppRefreshOverranKey) as? Bool
                defaults.set(true, forKey: SyncConfig.lastAppRefreshOverranKey)
            }
            return (true, false, verdictBefore)
        }
        guard !Task.isCancelled else { return .cancelled }
        guard canAccessMailbox else {
            // Both report success, as before; the journal tells a signed-out device from
            // one whose restore keeps failing with the account still held.
            return wasDurablySignedOut ? .signedOut : .noSessionYet
        }

        // The refresh's time is judged from here, the drain's included: a drain that took
        // most of the window and left the sync too little is an overrun like any other
        // (`AppRefreshSlicePolicy`; background-energy#3 review, P2).
        let sliceStartedAt = now()
        // Queued actions first, with the session the check above found (architecture
        // review 2026-11, background-energy#3; Kevin, 2026-11-30), so Gmail and the user's
        // other devices see them at this wake. Before the sync, whose run would hold the
        // boundary the drain will not wait for, and whose history then carries their echoes.
        // Bounded by the budget's count and time, one attempt a request, and stopped by this
        // task's expiry; what it answers is journaled and changes nothing below.
        let drained = await drainPendingActions(budget)
        onPendingActionDrain(drained)
        Log.info("Background pending-action drain: \(drained)", category: .background)
        guard !Task.isCancelled else { return .cancelled }

        BackgroundSyncStateManager.clearContinuationState(in: defaults)
        let executor = await MainActor.run { authoritativeSyncExecutorProvider() }
        guard !Task.isCancelled else { return .cancelled }
        let result = await executor.performIncrementalSyncForBackground(budget: budget)
        if budget.isAppRefresh {
            // Only an expiration cancels the worker. An answer given with no slice (blocked by
            // another run, no network, a full disk, the rate-limit wait) puts back the
            // verdict the start replaced.
            await recordAppRefreshEnd(
                ranASlice: result.ranASlice,
                verdictBefore: verdictBefore,
                startedAt: sliceStartedAt,
                expired: Task.isCancelled
            )
        }
        // The system asked an expired task to stop: the handlers already queued
        // the next ordinary cycle before this run started, so schedule nothing.
        guard !Task.isCancelled else { return .cancelled }

        switch result {
        case .completed:
            // A clean run returns the shared backoff to its initial delay so
            // the next failure does not inherit a spent retry budget.
            stateManager.resetRetryCount()
            return .completed
        case .needsFollowUp:
            if budget.isAppRefresh {
                // A short refresh slice should not grow into initial sync or a
                // long catch-up run. Ensure the processing queue has an
                // opportunity to take over while refresh retries remain small.
                // The guarded helper skips the submit while a request is
                // pending — an unguarded re-submit would REPLACE it and push
                // its earliestBeginDate another hour out, so frequent refresh
                // slices would starve the very task this escalation exists
                // to arm.
                await scheduleProcessingTaskIfNotPending(schedulingGate: schedulingGate)
            }
            await scheduleCatchUpRetryIfRunnable(schedulingGate: schedulingGate)
            return .needsFollowUp
        case .blocked(let activeKind):
            guard Self.shouldScheduleRetryWhenBlocked(by: activeKind) else {
                return .blockedNoRetry
            }
            await scheduleCatchUpRetryIfRunnable(schedulingGate: schedulingGate)
            return .blockedRetrying
        case .failed, .skippedNoNetwork:
            // Without this the run reported failure and scheduled nothing, so a
            // transient failure waited out the ordinary 15-minute refresh cadence
            // instead of the bounded exponential backoff every other failure
            // path uses.
            await scheduleFailureBackoffRetryIfRunnable(schedulingGate: schedulingGate)
            return .failed
        case .deferredForInsufficientStorage, .skippedInsufficientStorage:
            // The handlers already queued the next ordinary cycle (15 minutes for refresh, an
            // hour for processing), which is the right pace for a disk the user has to clear.
            // Neither retries early nor spends the shared failure backoff.
            return .deferredForInsufficientStorage
        case .deferredForRateLimit:
            // As for a full disk: the ordinary cycle the handlers queued is the retry. The
            // engine's wait is 15 minutes at most, so it is over by the next app refresh.
            return .deferredForRateLimit
        }
    }

    // MARK: - Retry Scheduling

    /// Exponential backoff shared by every genuinely failed run.
    ///
    /// `incrementRetryAndGetBackoff()` is a rolling three-failure window, not a
    /// terminal budget: it returns 60s, then 120s, then nil while resetting the
    /// counter and backoff to their initial values. So a permanently-failing
    /// account settles into a 60s / 120s / skip cycle rather than escalating
    /// without bound or giving up. The skipped third retry is deliberate — the
    /// app-refresh and processing handlers already queued the next ordinary
    /// cycle before this run began, so that slot is covered by normal cadence.
    private func scheduleFailureBackoffRetry() {
        if let backoff = stateManager.incrementRetryAndGetBackoff() {
            taskScheduler.scheduleRetryAfterBackoff(backoff)
        }
    }

    /// Schedules a bootstrap-failure retry unless expiration or a definitive
    /// sign-out won while readiness was suspended. A transient restore failure
    /// remains retryable even though it has no published authenticated session.
    @MainActor
    private func scheduleReadinessFailureRetryIfRunnable(
        schedulingGate: BackgroundTaskSchedulingGate?
    ) {
        if cancelPendingRequestsIfDurablySignedOut() {
            return
        }
        guard !Task.isCancelled else { return }
        // A transient restore/bootstrap failure remains retryable even without
        // a currently published authenticated session.
        submitIfSchedulingActive(schedulingGate) {
            scheduleFailureBackoffRetry()
        }
    }

    /// Serializes the post-executor auth/cancellation verdict with its submit
    /// against sign-out's MainActor-isolated gate drop and cancellation sweep.
    @MainActor
    private func scheduleFailureBackoffRetryIfRunnable(
        schedulingGate: BackgroundTaskSchedulingGate?
    ) {
        guard !Task.isCancelled, canScheduleAuthoritativeSync() else { return }
        submitIfSchedulingActive(schedulingGate) {
            scheduleFailureBackoffRetry()
        }
    }

    private func scheduleCatchUpRetry() {
        // Catch-up is progress, not failure, so bypass the exponential-backoff
        // retry counter and reschedule on a short fixed delay instead.
        taskScheduler.scheduleRetryAfterBackoff(Self.catchUpRetryDelay)
    }

    /// See `scheduleFailureBackoffRetryIfRunnable(schedulingGate:)`.
    @MainActor
    private func scheduleCatchUpRetryIfRunnable(
        schedulingGate: BackgroundTaskSchedulingGate?
    ) {
        guard !Task.isCancelled, canScheduleAuthoritativeSync() else { return }
        submitIfSchedulingActive(schedulingGate) {
            scheduleCatchUpRetry()
        }
    }

    @MainActor
    private func canScheduleAuthoritativeSync() -> Bool {
        authoritativeSyncIsAuthenticated() && !authoritativeSyncIsDurablySignedOut()
    }

    @MainActor
    @discardableResult
    private func cancelPendingRequestsIfDurablySignedOut() -> Bool {
        guard authoritativeSyncIsDurablySignedOut() else { return false }
        taskScheduler.cancelPendingTaskRequests()
        return true
    }

    @MainActor
    private func submitIfSchedulingActive(
        _ schedulingGate: BackgroundTaskSchedulingGate?,
        submission: () -> Void
    ) {
        if let schedulingGate {
            schedulingGate.submitIfActive(submission)
        } else {
            submission()
        }
    }

    /// Whether a wake that found the run boundary held schedules the 5-minute
    /// catch-up and reports failure. Only another background task's mailbox
    /// sync (`.background`) satisfies the wake: it runs its own budgeted slice
    /// and schedules its own retry.
    ///
    /// A foreground holder satisfied it too while background runs were also
    /// `.foregroundIncremental`. Now that they are `.background`
    /// (`SyncEngine.performIncrementalSyncForBackground`), a foreground holder
    /// at a background wake is a run the app started in the foreground: one
    /// its background lease's expiration cancelled and that is still
    /// unwinding, or one that froze at suspension without a grant. It syncs
    /// nothing for this wake, which reported success and scheduled no
    /// catch-up (architecture review 2026-11, background-energy#2,
    /// startup-lifecycle#3).
    ///
    /// Nothing cancels that holder from here. With the lease, a foreground run
    /// met at a wake has almost always been cancelled already, and the wake
    /// cannot tell a stale holder from a live one: a foreground run started by
    /// an activation that raced the wake would be cancelled under the user.
    static func shouldScheduleRetryWhenBlocked(by activeRunKind: SyncRunKind?) -> Bool {
        switch activeRunKind {
        case .background:
            return false
        case nil, .foregroundInitial, .foregroundIncremental, .pendingActions, .maintenance, .replyDraft:
            return true
        }
    }
}
#endif
