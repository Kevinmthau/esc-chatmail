#if os(iOS)
import XCTest
import BackgroundTasks
import Security
@testable import esc_chatmail

final class BackgroundSyncManagerTests: XCTestCase {
    private var defaults: UserDefaults!
    private var defaultsSuiteName: String!
    private var taskScheduler: BackgroundTaskSchedulerSpy!
    private var sceneAssertions: SceneBackgroundAssertionSpy!

    override func setUp() {
        super.setUp()
        defaultsSuiteName = "BackgroundSyncManagerTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuiteName)!
        taskScheduler = BackgroundTaskSchedulerSpy()
        sceneAssertions = SceneBackgroundAssertionSpy()
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: defaultsSuiteName)
        sceneAssertions = nil
        taskScheduler = nil
        defaults = nil
        defaultsSuiteName = nil
        super.tearDown()
    }

    /// Only another background task's mailbox sync satisfies a wake. A foreground holder used
    /// to, while background runs were `.foregroundIncremental` too; now a foreground run met by
    /// a wake is one the app started before it was suspended, and the wake schedules its
    /// catch-up (architecture review 2026-11, background-energy#2).
    ///
    /// Revert-check: the `.foregroundInitial, .foregroundIncremental` arm of
    /// `BackgroundSyncManager.shouldScheduleRetryWhenBlocked` (moved to the `.background` arm,
    /// the two foreground assertions fail).
    func testBlockedBackgroundSync_schedulesRetryForEveryHolderButABackgroundSync() {
        XCTAssertTrue(
            BackgroundSyncManager.shouldScheduleRetryWhenBlocked(by: .pendingActions)
        )
        XCTAssertTrue(
            BackgroundSyncManager.shouldScheduleRetryWhenBlocked(by: .maintenance)
        )
        XCTAssertTrue(
            BackgroundSyncManager.shouldScheduleRetryWhenBlocked(by: .foregroundIncremental)
        )
        XCTAssertTrue(
            BackgroundSyncManager.shouldScheduleRetryWhenBlocked(by: .foregroundInitial)
        )
        XCTAssertFalse(
            BackgroundSyncManager.shouldScheduleRetryWhenBlocked(by: .background)
        )
        XCTAssertTrue(
            BackgroundSyncManager.shouldScheduleRetryWhenBlocked(by: nil)
        )
    }

    func testModelV3Executor_registersHandlersAndSchedulesBackgroundWork() async {
        let manager = makeManager()

        manager.registerBackgroundTasks()
        await MainActor.run { manager.armBackgroundTasksForSceneBackground() }
        await waitUntil { self.sceneAssertions.endCount == 1 }

        XCTAssertEqual(taskScheduler.registrationCount, 1)
        XCTAssertEqual(taskScheduler.appRefreshScheduleCount, 1)
        XCTAssertEqual(taskScheduler.processingScheduleCount, 1)
        XCTAssertNotNil(taskScheduler.onAppRefresh)
        XCTAssertNotNil(taskScheduler.onProcessing)
    }

    func testModelV3Executor_performsAuthoritativeIncrementalSync() async {
        let executor = await MainActor.run {
            BackgroundMailboxSyncExecutorSpy(result: .completed)
        }
        let manager = makeManager(
            authoritativeSyncExecutor: executor
        )

        let success = await manager.performAuthoritativeSync()

        XCTAssertTrue(success)
        let callCount = await MainActor.run { executor.callCount }
        XCTAssertEqual(callCount, 1)
    }

    /// Queued actions go out before the sync, with the budget's count (ten in an app refresh,
    /// fifty in a processing task; Kevin, 2026-11-30), and what the drain answers changes
    /// nothing: a drain stopped by a failure still leaves a clean sync reporting success. A
    /// device with no usable session drains nothing.
    ///
    /// Revert-check: dropping the `drainPendingActions` call from
    /// `BackgroundSyncManager.performAuthoritativeSyncOutcome` fails this, and so does moving
    /// it after the executor's sync (the order) or above the session check (the signed-out
    /// run drains).
    func testWorker_drainsQueuedActionsBeforeTheSync_withTheBudgetsCount() async {
        let events = DrainOrderRecorder()
        let executor = await MainActor.run {
            BackgroundMailboxSyncExecutorSpy(result: .completed, onPerform: { events.append("sync") })
        }
        let manager = makeManager(
            authoritativeSyncExecutor: executor,
            drainPendingActions: { budget in
                events.append("drain \(budget.pendingActionDrainLimit)")
                return .ran(attempted: 1, stop: .transientFailure)
            }
        )

        let refresh = await manager.performAuthoritativeSync(budget: .appRefresh)
        let processing = await manager.performAuthoritativeSync(budget: .processing)

        XCTAssertTrue(refresh)
        XCTAssertTrue(processing)
        XCTAssertEqual(events.values, ["drain 10", "sync", "drain 50", "sync"])

        let signedOut = makeManager(
            authoritativeSyncExecutor: executor,
            authoritativeSyncIsAuthenticated: { false },
            drainPendingActions: { budget in
                events.append("drain \(budget.pendingActionDrainLimit)")
                return .gated
            }
        )
        _ = await signedOut.performAuthoritativeSync(budget: .processing)
        XCTAssertEqual(events.values.count, 4, "No session, no drain")
    }

    /// The drain's time counts in the refresh's verdict: a drain that takes most of the window
    /// and leaves the sync a short slice is an overrun, which shortens the next refresh, and
    /// the journal entry says what the drain did (background-energy#3 review, P2 and P3-3).
    ///
    /// Revert-check: `let sliceStartedAt = now()` back below the drain in
    /// `BackgroundSyncManager.performAuthoritativeSyncOutcome` fails the verdict, and dropping
    /// `onPendingActionDrain(drained)` the journal's record.
    func testAppRefreshWhoseDrainRanLong_isAnOverrun_andIsJournaled() async {
        let clock = LockedClock(start: Date(timeIntervalSince1970: 1_800_000_000))
        let journal = BackgroundRunJournal(defaults: defaults)
        let executor = await MainActor.run {
            ClosureBackgroundMailboxSyncExecutorSpy { _, _ in
                clock.advance(by: 5)
                return .completed
            }
        }
        let manager = makeManager(
            authoritativeSyncExecutor: executor,
            drainPendingActions: { _ in
                clock.advance(by: AppRefreshSlicePolicy.overlongRunDuration)
                return .ran(attempted: 3, stop: .deadlineReached)
            },
            runJournal: journal,
            now: { clock.now }
        )

        let probe = BackgroundTaskCompletionProbe()
        manager.runBackgroundTaskOperation(
            budget: .appRefresh,
            journalName: "appRefresh",
            installExpirationHandler: { _ in },
            onComplete: { probe.record($0) }
        )
        await waitUntil { probe.outcomes.count == 1 }

        XCTAssertEqual(probe.outcomes, [true], "The drain's answer changes nothing reported")
        XCTAssertEqual(manager.nextAppRefreshBudget(), .shortenedAppRefresh)
        XCTAssertEqual(
            journal.entries().last?.pendingActionDrain,
            BackgroundPendingActionDrainRecord(result: .ran, attempted: 3, stop: .deadlineReached)
        )
    }

    // Revert-check: fails if authoritative handoff stops clearing the retired
    // checkpoint or moves cleanup until after the executor has started.
    func testModelV3Executor_clearsLegacyContinuationBeforeSyncing() async {
        let suiteName = defaultsSuiteName!
        let legacyContinuation = #"{"mode":"history","startHistoryId":"old-history","pageToken":"old-page","accountEmail":"old@example.com"}"#
        defaults.set(Data(legacyContinuation.utf8), forKey: "backgroundSync.continuationState")
        let executor = await MainActor.run {
            BackgroundMailboxSyncExecutorSpy(result: .completed, onPerform: {
                guard let defaults = UserDefaults(suiteName: suiteName) else {
                    return XCTFail("Expected the isolated defaults suite to exist")
                }
                XCTAssertNil(defaults.object(forKey: "backgroundSync.continuationState"))
            })
        }
        let manager = makeManager(authoritativeSyncExecutor: executor)

        let success = await manager.performAuthoritativeSync()

        XCTAssertTrue(success)
        let callCount = await MainActor.run { executor.callCount }
        XCTAssertEqual(callCount, 1)
    }

    // Revert-check: fails if `performAuthoritativeSync(budget:)` stops forwarding its
    // budget into `performIncrementalSyncForBackground(budget:)` (the recorded pair
    // collapses to one value), or if `BackgroundMailboxSyncBudget.appRefresh` stops
    // mapping to the short-slice constants and returns the processing/foreground
    // 10/500/allowsExpensiveRecovery values instead.
    func testModelV3Executor_passesDistinctAppRefreshAndProcessingBudgets() async {
        let executor = await MainActor.run {
            BackgroundMailboxSyncExecutorSpy(result: .completed)
        }
        let manager = makeManager(
            authoritativeSyncExecutor: executor
        )

        _ = await manager.performAuthoritativeSync(budget: .appRefresh)
        _ = await manager.performAuthoritativeSync(budget: .processing)

        let budgets = await MainActor.run { executor.budgets }
        XCTAssertEqual(budgets, [.appRefresh, .processing])
        XCTAssertEqual(budgets.map(\.historyPageLimit), [3, 10])
        XCTAssertEqual(budgets.map(\.historyPageSize), [100, 500])
        XCTAssertFalse(BackgroundMailboxSyncBudget.appRefresh.allowsExpensiveRecovery)
        XCTAssertTrue(BackgroundMailboxSyncBudget.processing.allowsExpensiveRecovery)
        // The 6-hour store-wide passes follow a processing task's sync and
        // never an app refresh's, which has about half a minute.
        XCTAssertFalse(BackgroundMailboxSyncBudget.appRefresh.allowsStoreMaintenance)
        XCTAssertTrue(BackgroundMailboxSyncBudget.processing.allowsStoreMaintenance)
        XCTAssertFalse(BackgroundMailboxSyncBudget.appRefresh.allowsDeferrableWork)
        XCTAssertTrue(BackgroundMailboxSyncBudget.processing.allowsDeferrableWork)
    }

    func testModelV3Executor_incompleteHistorySchedulesCatchUpAndFailsTask() async {
        let executor = await MainActor.run {
            BackgroundMailboxSyncExecutorSpy(result: .needsFollowUp)
        }
        let manager = makeManager(
            authoritativeSyncExecutor: executor
        )

        let success = await manager.performAuthoritativeSync()

        XCTAssertFalse(success)
        XCTAssertEqual(taskScheduler.retryBackoffs, [BackgroundSyncManager.catchUpRetryDelay])
    }

    // Revert-check: fails if the `budget == .appRefresh` branch that calls
    // `scheduleProcessingTaskIfNotPending()` is dropped from the `.needsFollowUp`
    // case of `performAuthoritativeSync()`. A deferred short slice would then only
    // re-arm the catch-up retry and never hand the backlog to a processing task,
    // so an app-refresh-only device could never drain a deferred initial sync.
    func testModelV3Executor_appRefreshFollowUpEscalatesToProcessingTask() async {
        let executor = await MainActor.run {
            BackgroundMailboxSyncExecutorSpy(result: .needsFollowUp)
        }
        let manager = makeManager(
            authoritativeSyncExecutor: executor
        )

        let success = await manager.performAuthoritativeSync(budget: .appRefresh)

        XCTAssertFalse(success)
        XCTAssertEqual(taskScheduler.processingScheduleCount, 1)
        XCTAssertEqual(taskScheduler.retryBackoffs, [BackgroundSyncManager.catchUpRetryDelay])
    }

    // Revert-check: fails if the escalation branch's guarded helper
    // (`scheduleProcessingTaskIfNotPending()`) stops consulting
    // `taskScheduler.isProcessingTaskPending()` before re-submitting. A BGTask
    // re-submit with the same identifier REPLACES the pending request and
    // pushes its earliestBeginDate another hour out, so app-refresh slices
    // arriving more often than hourly would starve the processing task forever.
    func testModelV3Executor_appRefreshFollowUpDoesNotReplacePendingProcessingTask() async {
        let executor = await MainActor.run {
            BackgroundMailboxSyncExecutorSpy(result: .needsFollowUp)
        }
        let manager = makeManager(
            authoritativeSyncExecutor: executor
        )
        taskScheduler.processingTaskPending = true

        let success = await manager.performAuthoritativeSync(budget: .appRefresh)

        XCTAssertFalse(success)
        XCTAssertEqual(
            taskScheduler.processingScheduleCount,
            0,
            "A pending processing request must not be replaced (and thereby postponed)"
        )
        XCTAssertEqual(taskScheduler.retryBackoffs, [BackgroundSyncManager.catchUpRetryDelay])
    }

    // Revert-check: fails if `BackgroundSyncManager.scheduleProcessingTaskIfNotPending()`
    // stops consulting `taskScheduler.isProcessingTaskPending()` and submits
    // unconditionally — the regression the scene-background call site in
    // `esc_chatmailApp.handleScenePhaseChange` had before it was guarded. A
    // BGTask re-submit with the same identifier REPLACES the pending request
    // and pushes its earliestBeginDate another hour out, so backgrounding the
    // app more often than hourly postponed the processing task indefinitely.
    // (The unguarded manager-level pass-through no longer exists, so reverting
    // the call site itself fails to compile rather than silently regressing.)
    func testScheduleProcessingTaskIfNotPending_doesNotReplacePendingRequest() async {
        let manager = makeManager()
        taskScheduler.processingTaskPending = true

        await manager.scheduleProcessingTaskIfNotPending()

        XCTAssertEqual(
            taskScheduler.processingScheduleCount,
            0,
            "A pending processing request must not be replaced (and thereby postponed)"
        )
    }

    // Revert-check: fails if the `taskScheduler.scheduleProcessingTask()` submit
    // is dropped from `BackgroundSyncManager.scheduleProcessingTaskIfNotPending()`.
    // Companion to the pending-request test above: proves the guard is a guard,
    // not a no-op, so the pair together pins both sides of the branch.
    func testScheduleProcessingTaskIfNotPending_submitsWhenNoRequestIsPending() async {
        let manager = makeManager()

        await manager.scheduleProcessingTaskIfNotPending()

        XCTAssertEqual(taskScheduler.processingScheduleCount, 1)
    }

    // The pending lookup suspends, so sign-out can cancel requests while this
    // helper is waiting. Its post-await auth re-check must share one MainActor
    // slice with the submit or it can re-arm behind that cancellation sweep.
    func testScheduleProcessingTaskIfNotPending_signOutDuringPendingCheck_submitsNothing() async {
        let authenticated = AuthGateBox(value: true)
        taskScheduler.onPendingCheck = {
            await MainActor.run { authenticated.value = false }
        }
        let manager = makeManager(
            authoritativeSyncIsAuthenticated: { authenticated.value }
        )

        await manager.scheduleProcessingTaskIfNotPending()

        XCTAssertEqual(taskScheduler.processingScheduleCount, 0)
    }

    // Revert-check: fails if `armBackgroundTasksForSceneBackground()` stops
    // consulting `taskScheduler.isAppRefreshTaskPending()` before re-arming the
    // refresh identifier. An unconditional re-submit REPLACES the pending
    // request — including a sooner-dated failure-backoff or catch-up retry that
    // shares the identifier — postponing it to the plain 15-minute cadence.
    // Skipping never postpones: every refresh submit path uses a delay of at
    // most 15 minutes, so a pending request always begins no later than a
    // fresh re-submit would.
    func testArmBackgroundTasksForSceneBackground_doesNotReplacePendingRefreshRequest() async {
        let manager = makeManager()
        taskScheduler.appRefreshTaskPending = true

        await MainActor.run { manager.armBackgroundTasksForSceneBackground() }
        await waitUntil { self.sceneAssertions.endCount == 1 }

        XCTAssertEqual(
            taskScheduler.appRefreshScheduleCount,
            0,
            "A pending refresh request (possibly a sooner-dated retry) must not be replaced"
        )
        XCTAssertEqual(
            taskScheduler.processingScheduleCount,
            1,
            "Skipping the refresh re-arm must not skip the processing arm"
        )
    }

    // Revert-check: fails if `armBackgroundTasksForSceneBackground()` stops
    // consulting the processing identifier's pending state before its submit —
    // the unguarded scene-background submit is the exact regression this arm
    // exists to prevent, pinned at the entry point the scene handler uses.
    // (The submit is deliberately direct rather than routed through
    // `scheduleProcessingTaskIfNotPending()`: it must share one MainActor
    // slice with the sign-out gate re-check below.)
    func testArmBackgroundTasksForSceneBackground_doesNotReplacePendingProcessingRequest() async {
        let manager = makeManager()
        taskScheduler.processingTaskPending = true

        await MainActor.run { manager.armBackgroundTasksForSceneBackground() }
        await waitUntil { self.sceneAssertions.endCount == 1 }

        XCTAssertEqual(taskScheduler.appRefreshScheduleCount, 1)
        XCTAssertEqual(
            taskScheduler.processingScheduleCount,
            0,
            "A pending processing request must not be replaced (and thereby postponed)"
        )
    }

    // Revert-check: fails if `armBackgroundTasksForSceneBackground()` stops
    // consulting `authoritativeSyncIsAuthenticated` — the auth gate that
    // previously lived at the scene call site. A signed-out backgrounding must
    // arm nothing and take no background-execution assertion. (The assertion
    // is taken synchronously when the gate passes, so a dropped gate shows up
    // in `beginCount` immediately, with no async wait.)
    func testArmBackgroundTasksForSceneBackground_whenUnauthenticated_armsNothing() async {
        let manager = makeManager(
            authoritativeSyncIsAuthenticated: { false }
        )

        await MainActor.run { manager.armBackgroundTasksForSceneBackground() }

        XCTAssertEqual(sceneAssertions.beginCount, 0)
        XCTAssertEqual(taskScheduler.appRefreshScheduleCount, 0)
        XCTAssertEqual(taskScheduler.processingScheduleCount, 0)
    }

    // Revert-check: fails if `armBackgroundTasksForSceneBackground()` stops
    // re-checking `authoritativeSyncIsAuthenticated` in the same MainActor
    // slice as its submits. The entry gate alone is insufficient: sign-out
    // drops the gate and then sweeps pending requests
    // (`cancelPendingTaskRequests`) while the arm is suspended in its pending
    // fetches, and a submit behind that stale gate re-arms the very wakes the
    // sweep just disarmed — the signed-out device then wakes on the sync
    // cadence indefinitely, the exact failure #171's disarm exists to prevent.
    func testArmBackgroundTasksForSceneBackground_signOutDuringPendingChecks_armsNothing() async {
        let authenticated = AuthGateBox(value: true)
        taskScheduler.onPendingCheck = {
            await MainActor.run { authenticated.value = false }
        }
        let manager = makeManager(
            authoritativeSyncIsAuthenticated: { authenticated.value }
        )

        await MainActor.run { manager.armBackgroundTasksForSceneBackground() }
        await waitUntil { self.sceneAssertions.endCount == 1 }

        XCTAssertEqual(
            sceneAssertions.beginCount,
            1,
            "The gate passed at entry, so the assertion was taken"
        )
        XCTAssertEqual(
            taskScheduler.appRefreshScheduleCount,
            0,
            "A sign-out during the pending checks must abandon the refresh submit"
        )
        XCTAssertEqual(
            taskScheduler.processingScheduleCount,
            0,
            "A sign-out during the pending checks must abandon the processing submit"
        )
    }

    // Revert-check: fails if `armBackgroundTasksForSceneBackground()` stops
    // taking the background-execution assertion synchronously before its async
    // pending checks, or stops releasing it when the arm completes. Without
    // the assertion iOS may suspend the process between the scene transition
    // and the deferred submits, silently losing the arm for that backgrounding
    // — the guarantee the old synchronous submit provided by construction.
    // The begin count is read inside the same MainActor slice that called the
    // method: the arm's MainActor Task cannot have started yet, so a begin
    // moved inside the Task reads 0 here deterministically instead of racing
    // the Task's completion.
    func testArmBackgroundTasksForSceneBackground_holdsAssertionUntilArmCompletes() async {
        let manager = makeManager()

        let beginCountAtReturn = await MainActor.run { () -> Int in
            manager.armBackgroundTasksForSceneBackground()
            return sceneAssertions.beginCount
        }

        XCTAssertEqual(
            beginCountAtReturn,
            1,
            "The assertion must be taken synchronously, before the scene transition completes"
        )
        await waitUntil { self.sceneAssertions.endCount == 1 }
        XCTAssertEqual(taskScheduler.appRefreshScheduleCount, 1)
        XCTAssertEqual(taskScheduler.processingScheduleCount, 1)
    }

    // UIKit can expire the short scene-background assertion while the system's
    // pending-request callback is withheld. Expiration must cancel the arm and
    // end its assertion without waiting for that callback; a late callback is
    // ignored by the scheduler's one-shot bridge.
    func testArmBackgroundTasksForSceneBackground_expirationUnblocksHungPendingQuery() async {
        let callbackProbe = BackgroundPendingRequestsCallbackProbe()
        let scheduler = BackgroundTaskScheduler(
            pendingTaskRequestsProvider: { callbackProbe.install($0) }
        )
        let manager = makeManager(
            taskSchedulerOverride: scheduler
        )

        await MainActor.run { manager.armBackgroundTasksForSceneBackground() }
        await waitUntil { callbackProbe.hasCallback }

        await MainActor.run { self.sceneAssertions.expire() }
        await waitUntil { self.sceneAssertions.endInvocationCount == 2 }

        XCTAssertEqual(sceneAssertions.beginCount, 1)
        XCTAssertEqual(sceneAssertions.endCount, 1)
        XCTAssertEqual(sceneAssertions.endInvocationCount, 2)
        callbackProbe.fire(requests: [])
        await Task.yield()
        XCTAssertEqual(sceneAssertions.endCount, 1)
        XCTAssertEqual(sceneAssertions.endInvocationCount, 2)
    }

    // UIKit may decline the short assertion by returning `.invalid`; in that
    // case it never delivers an expiration callback. The failed grant is
    // treated as immediate expiration so no pending lookup starts unprotected.
    func testArmBackgroundTasksForSceneBackground_deniedAssertionStartsNoPendingQuery() async {
        let pendingChecks = BackgroundPendingCheckCounter()
        sceneAssertions.shouldGrant = false
        taskScheduler.onPendingCheck = { pendingChecks.increment() }
        let manager = makeManager()

        await MainActor.run { manager.armBackgroundTasksForSceneBackground() }
        await waitUntil { self.sceneAssertions.endInvocationCount == 1 }

        XCTAssertEqual(sceneAssertions.beginCount, 1)
        XCTAssertEqual(sceneAssertions.endCount, 0)
        XCTAssertEqual(pendingChecks.value, 0)
        XCTAssertEqual(taskScheduler.appRefreshScheduleCount, 0)
        XCTAssertEqual(taskScheduler.processingScheduleCount, 0)
    }

    // Revert-check: fails if `BackgroundSyncManager.scheduleFailureBackoffRetry()`
    // is removed from the `.failed` case of `performAuthoritativeSync()`.
    // A failed background run must take the same bounded exponential backoff the
    // legacy delta path took via `.failureBackoff`, not silently wait out the
    // ordinary 15-minute refresh cadence.
    func testModelV3Executor_failedSyncSchedulesFailureBackoffRetry() async {
        let executor = await MainActor.run {
            BackgroundMailboxSyncExecutorSpy(result: .failed)
        }
        let manager = makeManager(
            authoritativeSyncExecutor: executor
        )

        let success = await manager.performAuthoritativeSync()

        XCTAssertFalse(success)
        // First strike doubles the 30s initial backoff.
        XCTAssertEqual(taskScheduler.retryBackoffs, [60])
    }

    // A full disk is not a retryable failure: the 60s/120s failure backoff would only start
    // another run against the same disk. The ordinary cadence the handlers queued is the retry,
    // and the shared failure backoff stays unspent for the next real failure. So for a run the
    // full disk refused before its slice.
    // Revert-check: fails if `.deferredForInsufficientStorage` or `.skippedInsufficientStorage`
    // routes through `scheduleFailureBackoffRetryIfRunnable` like `.failed`.
    func testModelV3Executor_insufficientStorageSchedulesNoEarlyRetryAndSpendsNoBackoff() async {
        let executor = await MainActor.run {
            SequencedBackgroundMailboxSyncExecutorSpy(
                results: [.deferredForInsufficientStorage, .skippedInsufficientStorage, .failed]
            )
        }
        let manager = makeManager(
            authoritativeSyncExecutor: executor
        )

        let firstSuccess = await manager.performAuthoritativeSync()
        _ = await manager.performAuthoritativeSync()

        XCTAssertFalse(firstSuccess)
        XCTAssertTrue(taskScheduler.retryBackoffs.isEmpty)
        XCTAssertEqual(taskScheduler.processingScheduleCount, 0)

        _ = await manager.performAuthoritativeSync()
        // Still the first strike's delay: the storage deferrals counted for nothing.
        XCTAssertEqual(taskScheduler.retryBackoffs, [60])
    }

    // A run refused while the engine waits out a Gmail limit is no retryable failure either:
    // the failure backoff's first retry, a minute out, would only meet the same wait.
    // Revert-check: fails if `.deferredForRateLimit` routes through
    // `scheduleFailureBackoffRetryIfRunnable` like `.failed`.
    func testModelV3Executor_rateLimitDeferralSchedulesNoEarlyRetryAndSpendsNoBackoff() async {
        let executor = await MainActor.run {
            SequencedBackgroundMailboxSyncExecutorSpy(
                results: [.deferredForRateLimit, .failed]
            )
        }
        let manager = makeManager(
            authoritativeSyncExecutor: executor
        )

        let firstSuccess = await manager.performAuthoritativeSync()

        XCTAssertFalse(firstSuccess)
        XCTAssertTrue(taskScheduler.retryBackoffs.isEmpty)
        XCTAssertEqual(taskScheduler.processingScheduleCount, 0)

        _ = await manager.performAuthoritativeSync()
        XCTAssertEqual(taskScheduler.retryBackoffs, [60], "The deferral spent nothing")
    }

    // Revert-check: fails if `scheduleFailureBackoffRetry()` stops routing through
    // `BackgroundSyncStateManager.incrementRetryAndGetBackoff()` (e.g. is replaced
    // by a fixed delay), which would lose the escalation and the skipped slot.
    // Pins the rolling three-failure window: 60s, 120s, skip, and repeat — the
    // counter resets on the skipped slot rather than terminating.
    func testModelV3Executor_failureBackoffCyclesEveryThirdConsecutiveRetry() async {
        let executor = await MainActor.run {
            BackgroundMailboxSyncExecutorSpy(result: .failed)
        }
        let manager = makeManager(
            authoritativeSyncExecutor: executor
        )

        for _ in 0..<6 {
            _ = await manager.performAuthoritativeSync()
        }

        // 30s initial backoff doubles twice; the third consecutive strike skips
        // scheduling and resets, so the cycle restarts rather than escalating.
        XCTAssertEqual(taskScheduler.retryBackoffs, [60, 120, 60, 120])
    }

    // Revert-check: fails if `stateManager.resetRetryCount()` is removed from the
    // `.completed` case of `performAuthoritativeSync()`. Without it the trailing
    // failure below exhausts the retry budget and schedules nothing.
    func testModelV3Executor_completedSyncResetsFailureBackoff() async {
        let executor = await MainActor.run {
            SequencedBackgroundMailboxSyncExecutorSpy(
                results: [.failed, .failed, .completed, .failed]
            )
        }
        let manager = makeManager(
            authoritativeSyncExecutor: executor
        )

        for _ in 0..<4 {
            _ = await manager.performAuthoritativeSync()
        }

        // The clean run returns the backoff to its initial delay, so the trailing
        // failure starts over at 60 instead of falling off the exhausted budget.
        XCTAssertEqual(taskScheduler.retryBackoffs, [60, 120, 60])
    }

    // Revert-check: fails if the readiness-failure branch of
    // `performAuthoritativeSync()` stops calling `scheduleFailureBackoffRetry()`.
    func testModelV3Executor_bootstrapFailureSchedulesFailureBackoffRetry() async {
        let executor = await MainActor.run {
            BackgroundMailboxSyncExecutorSpy(result: .completed)
        }
        let manager = makeManager(
            authoritativeSyncExecutor: executor,
            authoritativeSyncReadiness: { false }
        )

        let success = await manager.performAuthoritativeSync()

        XCTAssertFalse(success)
        XCTAssertEqual(taskScheduler.retryBackoffs, [60])
        let callCount = await MainActor.run { executor.callCount }
        XCTAssertEqual(callCount, 0)
    }

    // A sign-out can land while cold-launch readiness is suspended. Its gate
    // drop and first sweep must not be followed by the readiness-failure retry.
    func testModelV3Executor_signOutDuringBootstrapFailureDoesNotRearmRetry() async {
        let readinessGate = BackgroundSyncReadinessGate()
        let authenticated = AuthGateBox(value: true)
        taskScheduler.appRefreshTaskPending = true
        taskScheduler.processingTaskPending = true
        let manager = makeManager(
            authoritativeSyncReadiness: {
                await readinessGate.waitUntilReleased()
            },
            authoritativeSyncIsAuthenticated: { authenticated.value },
            authoritativeSyncIsDurablySignedOut: { !authenticated.value }
        )
        let syncTask = Task {
            await manager.performAuthoritativeSync()
        }
        await readinessGate.waitUntilStarted()

        await MainActor.run {
            authenticated.value = false
            taskScheduler.cancelPendingTaskRequests()
        }
        await readinessGate.release(succeeded: false)
        let success = await syncTask.value

        XCTAssertFalse(success)
        XCTAssertTrue(taskScheduler.retryBackoffs.isEmpty)
        XCTAssertFalse(taskScheduler.appRefreshTaskPending)
        XCTAssertFalse(taskScheduler.processingTaskPending)
        XCTAssertEqual(
            taskScheduler.cancelPendingTaskRequestsCount,
            2,
            "The post-readiness verdict should repeat the sign-out sweep, not submit"
        )
    }

    func testModelV3Executor_waitsForPersistenceBootstrapBeforeSyncing() async {
        let executor = await MainActor.run {
            BackgroundMailboxSyncExecutorSpy(result: .completed)
        }
        let readinessGate = BackgroundSyncReadinessGate()
        let manager = makeManager(
            authoritativeSyncExecutor: executor,
            authoritativeSyncReadiness: {
                await readinessGate.waitUntilReleased()
            }
        )
        let syncTask = Task {
            await manager.performAuthoritativeSync()
        }
        await readinessGate.waitUntilStarted()

        let callCountBeforeReadiness = await MainActor.run { executor.callCount }
        XCTAssertEqual(callCountBeforeReadiness, 0)

        await readinessGate.release(succeeded: true)
        let success = await syncTask.value
        XCTAssertTrue(success)
        let finalCallCount = await MainActor.run { executor.callCount }
        XCTAssertEqual(finalCallCount, 1)
    }

    // Expiration may arrive while cold-launch readiness is suspended. Even
    // when readiness ultimately succeeds, the cancelled worker must still
    // sweep the cadence its handler re-armed for a durable sign-out.
    func testModelV3Executor_cancelledDuringReadinessDurableSignOutSweepsHandlerRearm() async {
        taskScheduler.appRefreshTaskPending = true
        taskScheduler.processingTaskPending = true
        let readinessGate = BackgroundSyncReadinessGate()
        let manager = makeManager(
            authoritativeSyncReadiness: {
                await readinessGate.waitUntilReleased()
            },
            authoritativeSyncIsAuthenticated: { false },
            authoritativeSyncIsDurablySignedOut: { true }
        )
        let syncTask = Task {
            await manager.performAuthoritativeSync()
        }
        await readinessGate.waitUntilStarted()

        syncTask.cancel()
        await readinessGate.release(succeeded: true)
        let success = await syncTask.value

        XCTAssertFalse(success)
        XCTAssertEqual(taskScheduler.cancelPendingTaskRequestsCount, 1)
        XCTAssertFalse(taskScheduler.appRefreshTaskPending)
        XCTAssertFalse(taskScheduler.processingTaskPending)
    }

    func testModelV3Executor_bootstrapFailureDoesNotTouchSyncEngine() async {
        let executor = await MainActor.run {
            BackgroundMailboxSyncExecutorSpy(result: .completed)
        }
        let manager = makeManager(
            authoritativeSyncExecutor: executor,
            authoritativeSyncReadiness: { false }
        )

        let success = await manager.performAuthoritativeSync()

        XCTAssertFalse(success)
        let callCount = await MainActor.run { executor.callCount }
        XCTAssertEqual(callCount, 0)
    }

    func testModelV3Executor_unauthenticatedAfterBootstrapSkipsSyncAsSuccessfulNoOp() async {
        let executor = await MainActor.run {
            BackgroundMailboxSyncExecutorSpy(result: .completed)
        }
        let manager = makeManager(
            authoritativeSyncExecutor: executor,
            authoritativeSyncIsAuthenticated: { false }
        )

        let success = await manager.performAuthoritativeSync()

        XCTAssertTrue(success)
        let callCount = await MainActor.run { executor.callCount }
        XCTAssertEqual(callCount, 0)
    }

    // Sign-out drops the auth gate and cancels requests contiguously on the
    // MainActor. Every executor-completion submit must pair a fresh gate check
    // with its submit in another MainActor slice: whichever slice wins, no
    // request can survive behind the sign-out sweep.
    func testModelV3Executor_signOutBeforeRetryingResult_doesNotRearmBackgroundWork() async {
        let retryingResults: [(String, BackgroundMailboxSyncExecutionResult)] = [
            ("failed", .failed),
            ("quiescence-blocked", .blocked(by: nil)),
            ("pending-actions-blocked", .blocked(by: .pendingActions)),
            ("foreground-blocked", .blocked(by: .foregroundIncremental)),
            ("needs-follow-up", .needsFollowUp)
        ]

        for (label, result) in retryingResults {
            let scheduler = BackgroundTaskSchedulerSpy()
            taskScheduler = scheduler
            let authenticated = AuthGateBox(value: true)
            let executor = await MainActor.run {
                BackgroundMailboxSyncExecutorSpy(result: result) {
                    authenticated.value = false
                    scheduler.cancelPendingTaskRequests()
                }
            }
            let manager = makeManager(
                authoritativeSyncExecutor: executor,
                authoritativeSyncIsAuthenticated: { authenticated.value }
            )

            let success = await manager.performAuthoritativeSync(budget: .appRefresh)

            XCTAssertFalse(success, label)
            XCTAssertEqual(scheduler.cancelPendingTaskRequestsCount, 1, label)
            XCTAssertTrue(scheduler.retryBackoffs.isEmpty, label)
            XCTAssertEqual(scheduler.processingScheduleCount, 0, label)
        }
    }

    // Sign-out intent becomes durable before the published auth fields are
    // cleared. Post-executor scheduling must reject that intent even while the
    // old `canAccessMailbox` value is still true during account drains.
    func testModelV3Executor_durableSignOutIntentBeforeFailure_doesNotRearmRetry() async {
        let scheduler = taskScheduler!
        let authenticated = AuthGateBox(value: true)
        let durablySignedOut = AuthGateBox(value: false)
        let executor = await MainActor.run {
            BackgroundMailboxSyncExecutorSpy(result: .failed) {
                durablySignedOut.value = true
                scheduler.cancelPendingTaskRequests()
            }
        }
        let manager = makeManager(
            authoritativeSyncExecutor: executor,
            authoritativeSyncIsAuthenticated: { authenticated.value },
            authoritativeSyncIsDurablySignedOut: { durablySignedOut.value }
        )

        let success = await manager.performAuthoritativeSync()

        XCTAssertFalse(success)
        XCTAssertEqual(scheduler.cancelPendingTaskRequestsCount, 1)
        XCTAssertTrue(scheduler.retryBackoffs.isEmpty)
    }

    // Expiration can arrive after the cooperative Task cancellation check.
    // The per-BGTask scheduling gate is expired from the auth-check hook, at
    // the final boundary before submission, so the retry and its counter update
    // must still be rejected atomically.
    func testModelV3Executor_cancellationAtFailureSubmitGateDoesNotConsumeRetry() async {
        let readinessGate = BackgroundSyncReadinessGate()
        let schedulingGate = BackgroundTaskSchedulingGate()
        let authenticated = AuthCancellationCheckBox(cancelOnCheck: 2)
        let executor = await MainActor.run {
            BackgroundMailboxSyncExecutorSpy(result: .failed)
        }
        let manager = makeManager(
            authoritativeSyncExecutor: executor,
            authoritativeSyncReadiness: {
                await readinessGate.waitUntilReleased()
            },
            authoritativeSyncIsAuthenticated: { authenticated.check() }
        )
        let cancelledRun = Task {
            await manager.performAuthoritativeSync(schedulingGate: schedulingGate)
        }
        await MainActor.run {
            authenticated.cancel = {
                schedulingGate.expire()
                cancelledRun.cancel()
            }
        }
        await readinessGate.release(succeeded: true)

        let cancelledRunSucceeded = await cancelledRun.value
        XCTAssertFalse(cancelledRunSucceeded)
        XCTAssertTrue(taskScheduler.retryBackoffs.isEmpty)

        let nextRunSucceeded = await manager.performAuthoritativeSync()
        XCTAssertFalse(nextRunSucceeded)
        XCTAssertEqual(
            taskScheduler.retryBackoffs,
            [60],
            "The expired run must not spend the first retry-counter slot"
        )
    }

    func testModelV3Executor_cancellationAtFollowUpSubmitGateSchedulesNothing() async {
        let readinessGate = BackgroundSyncReadinessGate()
        let schedulingGate = BackgroundTaskSchedulingGate()
        let authenticated = AuthCancellationCheckBox(cancelOnCheck: 2)
        let executor = await MainActor.run {
            BackgroundMailboxSyncExecutorSpy(result: .needsFollowUp)
        }
        let manager = makeManager(
            authoritativeSyncExecutor: executor,
            authoritativeSyncReadiness: {
                await readinessGate.waitUntilReleased()
            },
            authoritativeSyncIsAuthenticated: { authenticated.check() }
        )
        let cancelledRun = Task {
            await manager.performAuthoritativeSync(
                budget: .appRefresh,
                schedulingGate: schedulingGate
            )
        }
        await MainActor.run {
            authenticated.cancel = {
                schedulingGate.expire()
                cancelledRun.cancel()
            }
        }
        await readinessGate.release(succeeded: true)

        let cancelledRunSucceeded = await cancelledRun.value
        XCTAssertFalse(cancelledRunSucceeded)
        XCTAssertEqual(taskScheduler.processingScheduleCount, 0)
        XCTAssertTrue(taskScheduler.retryBackoffs.isEmpty)
    }

    /// An app refresh whose slice expired leaves the next refresh a one-page slice, and one
    /// that ended in time gives the next the full slice again (`AppRefreshSlicePolicy`;
    /// architecture review 2026-11, background-energy#1). A processing task changes
    /// neither.
    ///
    /// Revert-check: the `recordAppRefreshEnd` call in
    /// `BackgroundSyncManager.performAuthoritativeSyncOutcome` dropped, with the true written
    /// before the slice: the in-time refresh leaves the next one shortened.
    func testAppRefreshWhoseSliceExpired_shortensTheNextSlice_andOneInTimeRestoresIt() async {
        let executor = await MainActor.run {
            ClosureBackgroundMailboxSyncExecutorSpy { call, _ in
                guard call == 0 else { return .completed }
                // The first slice runs until the expiration cancels it.
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 5_000_000)
                }
                return .failed
            }
        }
        let manager = makeManager(authoritativeSyncExecutor: executor)
        XCTAssertEqual(manager.nextAppRefreshBudget(), .appRefresh)

        let expiration = ExpirationHandlerBox()
        let expired = BackgroundTaskCompletionProbe()
        manager.runBackgroundTaskOperation(
            budget: .appRefresh,
            journalName: "appRefresh",
            installExpirationHandler: { expiration.store($0) },
            onComplete: { expired.record($0) }
        )
        await waitUntil { executor.budgetCount == 1 }
        expiration.fire()
        await waitUntil { expired.outcomes.count == 1 }
        XCTAssertEqual(manager.nextAppRefreshBudget(), .shortenedAppRefresh)

        let processing = BackgroundTaskCompletionProbe()
        manager.runBackgroundTaskOperation(
            budget: .processing,
            journalName: "processing",
            installExpirationHandler: { _ in },
            onComplete: { processing.record($0) }
        )
        await waitUntil { processing.outcomes.count == 1 }
        XCTAssertEqual(manager.nextAppRefreshBudget(), .shortenedAppRefresh, "A processing task decides nothing")

        let inTime = BackgroundTaskCompletionProbe()
        manager.runBackgroundTaskOperation(
            budget: manager.nextAppRefreshBudget(),
            journalName: "appRefresh",
            installExpirationHandler: { _ in },
            onComplete: { inTime.record($0) }
        )
        await waitUntil { inTime.outcomes.count == 1 }
        XCTAssertEqual(inTime.outcomes, [true])
        XCTAssertEqual(manager.nextAppRefreshBudget(), .appRefresh)

        let budgets = await MainActor.run { executor.budgets }
        XCTAssertEqual(budgets, [.appRefresh, .processing, .shortenedAppRefresh])
        XCTAssertEqual(budgets.map(\.historyPageLimit), [3, 10, 1])
    }

    /// A slice that ran 20 s or more is an overrun, timed on the manager's clock from the
    /// slice's start, and a shorter one is not.
    ///
    /// Revert-check: the duration passed to `AppRefreshSlicePolicy.overran` in
    /// `BackgroundSyncManager.recordAppRefreshEnd` made 0 (the long slice reads as in
    /// time).
    func testAppRefreshWhoseSliceRanLong_shortensTheNext_andAShortOneDoesNot() async {
        let clock = LockedClock(start: Date(timeIntervalSince1970: 1_800_000_000))
        let executor = await MainActor.run {
            ClosureBackgroundMailboxSyncExecutorSpy { call, _ in
                clock.advance(by: call == 0 ? AppRefreshSlicePolicy.overlongRunDuration + 5 : 5)
                return .completed
            }
        }
        let manager = makeManager(authoritativeSyncExecutor: executor, now: { clock.now })

        let long = BackgroundTaskCompletionProbe()
        manager.runBackgroundTaskOperation(
            budget: .appRefresh,
            journalName: "appRefresh",
            installExpirationHandler: { _ in },
            onComplete: { long.record($0) }
        )
        await waitUntil { long.outcomes.count == 1 }
        XCTAssertEqual(manager.nextAppRefreshBudget(), .shortenedAppRefresh)

        let short = BackgroundTaskCompletionProbe()
        manager.runBackgroundTaskOperation(
            budget: manager.nextAppRefreshBudget(),
            journalName: "appRefreshShortened",
            installExpirationHandler: { _ in },
            onComplete: { short.record($0) }
        )
        await waitUntil { short.outcomes.count == 1 }
        XCTAssertEqual(manager.nextAppRefreshBudget(), .appRefresh)
    }

    /// The flag reads overrun while the slice runs, so a refresh killed after its
    /// expiration, or by the watchdog, which reaches no completion, still shortens the
    /// next one.
    ///
    /// Revert-check: the `defaults.set(true, …)` in
    /// `BackgroundSyncManager.performAuthoritativeSyncOutcome`'s session check (the flag
    /// reads in time).
    func testAppRefresh_readsAsOverrunWhileItsSliceRuns() async {
        let suite = defaultsSuiteName!
        let observed = await MainActor.run { ObservedFlag() }
        let executor = await MainActor.run {
            ClosureBackgroundMailboxSyncExecutorSpy { _, _ in
                observed.value = UserDefaults(suiteName: suite)?.bool(forKey: SyncConfig.lastAppRefreshOverranKey)
                return .completed
            }
        }
        let manager = makeManager(authoritativeSyncExecutor: executor)

        let probe = BackgroundTaskCompletionProbe()
        manager.runBackgroundTaskOperation(
            budget: .appRefresh,
            journalName: "appRefresh",
            installExpirationHandler: { _ in },
            onComplete: { probe.record($0) }
        )
        await waitUntil { probe.outcomes.count == 1 }

        let duringSlice = await MainActor.run { observed.value }
        XCTAssertEqual(duringSlice, true)
        XCTAssertEqual(manager.nextAppRefreshBudget(), .appRefresh, "Its end said in time")
    }

    /// A refresh that ran no slice decides nothing: a signed-out delivery and one that
    /// expired before its worker started leave the last verdict as it was.
    ///
    /// Revert-check: the verdict written in `runBackgroundTaskOperation`'s completion hook
    /// again (both deliveries overwrite it).
    func testAppRefreshThatRanNoSlice_leavesTheLastVerdict() async {
        let executor = await MainActor.run {
            ClosureBackgroundMailboxSyncExecutorSpy { _, _ in .completed }
        }
        defaults.set(true, forKey: SyncConfig.lastAppRefreshOverranKey)
        let signedOut = makeManager(
            authoritativeSyncExecutor: executor,
            authoritativeSyncIsAuthenticated: { false },
            authoritativeSyncIsDurablySignedOut: { true }
        )
        let signedOutProbe = BackgroundTaskCompletionProbe()
        signedOut.runBackgroundTaskOperation(
            budget: .shortenedAppRefresh,
            journalName: "appRefreshShortened",
            installExpirationHandler: { _ in },
            onComplete: { signedOutProbe.record($0) }
        )
        await waitUntil { signedOutProbe.outcomes.count == 1 }
        XCTAssertTrue(defaults.bool(forKey: SyncConfig.lastAppRefreshOverranKey))

        defaults.set(false, forKey: SyncConfig.lastAppRefreshOverranKey)
        let manager = makeManager(authoritativeSyncExecutor: executor)
        let preExpired = BackgroundTaskCompletionProbe()
        manager.runBackgroundTaskOperation(
            budget: .appRefresh,
            journalName: "appRefresh",
            installExpirationHandler: { handler in handler() },
            onComplete: { preExpired.record($0) }
        )
        await waitUntil { preExpired.outcomes.count == 1 }
        XCTAssertFalse(defaults.bool(forKey: SyncConfig.lastAppRefreshOverranKey))
        let calls = await MainActor.run { executor.budgetCount }
        XCTAssertEqual(calls, 0, "Positive control: neither ran a slice")
    }

    /// An answer the executor gave without a slice (another run held the boundary, no
    /// network, a full disk, the rate-limit wait) leaves the last verdict as it was, an
    /// overrun or not, and a refresh refused for no network still takes the failure backoff.
    ///
    /// Revert-check: the `guard ranASlice` in `BackgroundSyncManager.recordAppRefreshEnd`
    /// (each refusal writes an in-time verdict over the overrun).
    func testAppRefreshTheExecutorAnsweredWithoutASlice_leavesTheLastVerdict() async {
        let refusals: [BackgroundMailboxSyncExecutionResult] = [
            .blocked(by: .foregroundIncremental),
            .skippedNoNetwork,
            .skippedInsufficientStorage,
            .deferredForRateLimit
        ]
        for refusal in refusals {
            for verdictBefore in [true, false] {
                defaults.set(verdictBefore, forKey: SyncConfig.lastAppRefreshOverranKey)
                let executor = await MainActor.run { BackgroundMailboxSyncExecutorSpy(result: refusal) }
                let manager = makeManager(authoritativeSyncExecutor: executor)

                let probe = BackgroundTaskCompletionProbe()
                manager.runBackgroundTaskOperation(
                    budget: .appRefresh,
                    journalName: "appRefresh",
                    installExpirationHandler: { _ in },
                    onComplete: { probe.record($0) }
                )
                await waitUntil { probe.outcomes.count == 1 }

                let calls = await MainActor.run { executor.callCount }
                XCTAssertEqual(calls, 1, "Positive control: the executor answered \(refusal)")
                XCTAssertEqual(
                    defaults.bool(forKey: SyncConfig.lastAppRefreshOverranKey), verdictBefore,
                    "\(refusal) after \(verdictBefore)"
                )
            }
        }
        XCTAssertFalse(taskScheduler.retryBackoffs.isEmpty, "Positive control: no network took the failure backoff")
    }

    /// A sign-out during the slice removed the flag with the account's sync defaults, and
    /// the slice's end writes nothing back for an account that is gone.
    ///
    /// Revert-check: the `sessionStillHasTheMailbox` guard in
    /// `BackgroundSyncManager.recordAppRefreshEnd` (the flag is written again).
    func testAppRefreshWhoseSessionEndedDuringTheSlice_writesNoVerdict() async {
        let suite = defaultsSuiteName!
        let session = await MainActor.run { ObservedFlag(value: true) }
        let executor = await MainActor.run {
            ClosureBackgroundMailboxSyncExecutorSpy { _, _ in
                // What a sign-out's `clearAccountScopedSyncDefaults` does to the key.
                UserDefaults(suiteName: suite)?.removeObject(forKey: SyncConfig.lastAppRefreshOverranKey)
                session.value = false
                return .completed
            }
        }
        let manager = makeManager(
            authoritativeSyncExecutor: executor,
            authoritativeSyncIsAuthenticated: { session.value ?? false }
        )

        let probe = BackgroundTaskCompletionProbe()
        manager.runBackgroundTaskOperation(
            budget: .appRefresh,
            journalName: "appRefresh",
            installExpirationHandler: { _ in },
            onComplete: { probe.record($0) }
        )
        await waitUntil { probe.outcomes.count == 1 }

        XCTAssertNil(defaults.object(forKey: SyncConfig.lastAppRefreshOverranKey))
    }

    /// A shortened refresh is journaled under a name of its own.
    func testJournalName_namesAShortenedRefreshApart() {
        XCTAssertEqual(BackgroundSyncManager.journalName(for: .appRefresh), "appRefresh")
        XCTAssertEqual(BackgroundSyncManager.journalName(for: .shortenedAppRefresh), "appRefreshShortened")
        XCTAssertEqual(BackgroundSyncManager.journalName(for: .processing), "processing")
    }

    // A BGTask handler re-arms before its Swift worker is installed. If system
    // expiration wins that installation race, the pre-cancelled worker must
    // still remove the just-submitted cadence for a durable sign-out.
    func testModelV3Executor_preCancelledDurableSignOutSweepsHandlerRearm() async {
        taskScheduler.appRefreshTaskPending = true
        taskScheduler.processingTaskPending = true
        let manager = makeManager(
            authoritativeSyncIsAuthenticated: { false },
            authoritativeSyncIsDurablySignedOut: { true }
        )
        let workerStartGate = BackgroundSyncReadinessGate()
        let cancellationLatch = BackgroundTaskCancellationLatch()
        let worker = Task {
            _ = await workerStartGate.waitUntilReleased()
            return await manager.performAuthoritativeSync()
        }
        await workerStartGate.waitUntilStarted()

        cancellationLatch.expire()
        cancellationLatch.install { worker.cancel() }
        await workerStartGate.release(succeeded: true)
        let success = await worker.value

        XCTAssertFalse(success)
        XCTAssertEqual(taskScheduler.cancelPendingTaskRequestsCount, 1)
        XCTAssertFalse(taskScheduler.appRefreshTaskPending)
        XCTAssertFalse(taskScheduler.processingTaskPending)
    }

    // The system can expire a delivered BGTask synchronously while its handler
    // is still creating the Swift worker. Both handler budgets must apply that
    // remembered cancellation before work starts, run the signed-out sweep,
    // and only then report completion.
    func testTaskRunner_expirationBeforeWorkerCreationSweepsBeforeCompletion() async {
        let executor = await MainActor.run {
            BackgroundMailboxSyncExecutorSpy(result: .completed)
        }
        let manager = makeManager(
            authoritativeSyncExecutor: executor,
            authoritativeSyncIsAuthenticated: { false },
            authoritativeSyncIsDurablySignedOut: { true }
        )

        for (index, budget) in [
            BackgroundMailboxSyncBudget.appRefresh,
            .processing
        ].enumerated() {
            taskScheduler.appRefreshTaskPending = true
            taskScheduler.processingTaskPending = true
            let completion = BackgroundTaskCompletionProbe()

            manager.runBackgroundTaskOperation(
                budget: budget,
                journalName: "test",
                installExpirationHandler: { handler in handler() },
                onComplete: { completion.record($0) }
            )
            await waitUntil { completion.outcomes.count == 1 }

            XCTAssertEqual(completion.outcomes, [false], "Budget: \(budget)")
            XCTAssertEqual(
                taskScheduler.cancelPendingTaskRequestsCount,
                index + 1,
                "Completion must observe the durable sweep for budget: \(budget)"
            )
            XCTAssertFalse(taskScheduler.appRefreshTaskPending)
            XCTAssertFalse(taskScheduler.processingTaskPending)
        }

        let callCount = await MainActor.run { executor.callCount }
        XCTAssertEqual(callCount, 0)
    }

    // Expiration requests cancellation while readiness is suspended, but must
    // retain the BG execution grant until the cancelled worker resumes, runs
    // its durable sweep, and returns. This pins the ordering shared by both
    // real BGTask handlers without constructing Apple's private task classes.
    func testTaskRunner_expirationDefersCompletionUntilCancelledWorkerUnwinds() async {
        for budget in [BackgroundMailboxSyncBudget.appRefresh, .processing] {
            taskScheduler.appRefreshTaskPending = true
            taskScheduler.processingTaskPending = true
            let readinessGate = BackgroundSyncReadinessGate()
            let expiration = BackgroundTaskExpirationHandlerProbe()
            let completion = BackgroundTaskCompletionProbe()
            let manager = makeManager(
                authoritativeSyncReadiness: {
                    await readinessGate.waitUntilReleased()
                },
                authoritativeSyncIsAuthenticated: { false },
                authoritativeSyncIsDurablySignedOut: { true }
            )

            manager.runBackgroundTaskOperation(
                budget: budget,
                journalName: "test",
                installExpirationHandler: { expiration.install($0) },
                onComplete: { completion.record($0) }
            )
            await readinessGate.waitUntilStarted()

            expiration.fire()
            XCTAssertTrue(completion.outcomes.isEmpty)
            XCTAssertTrue(taskScheduler.appRefreshTaskPending)
            XCTAssertTrue(taskScheduler.processingTaskPending)

            await readinessGate.release(succeeded: true)
            await waitUntil { completion.outcomes.count == 1 }

            XCTAssertEqual(completion.outcomes, [false], "Budget: \(budget)")
            XCTAssertFalse(taskScheduler.appRefreshTaskPending)
            XCTAssertFalse(taskScheduler.processingTaskPending)
        }
    }

    // The journal entry is written before the task is reported: iOS may suspend the
    // process as soon as `setTaskCompleted` returns (architecture review 2026-11,
    // observability-errors#3).
    // Revert-check: fails if `runBackgroundTaskOperation` records the run after
    // `latch.complete` (or not at all): `onComplete` then finds no entry.
    func testTaskRunner_expiredRun_isJournaledAsExpiredBeforeItIsReported() async {
        let readinessGate = BackgroundSyncReadinessGate()
        let expiration = BackgroundTaskExpirationHandlerProbe()
        let journal = BackgroundRunJournal(defaults: defaults)
        let entriesAtReport = BackgroundJournalSnapshotProbe()
        let manager = makeManager(
            authoritativeSyncReadiness: { await readinessGate.waitUntilReleased() },
            runJournal: journal
        )

        manager.runBackgroundTaskOperation(
            budget: .appRefresh,
            journalName: "appRefresh",
            installExpirationHandler: { expiration.install($0) },
            onComplete: { reported in entriesAtReport.record(journal.entries(), reported: reported) }
        )
        await readinessGate.waitUntilStarted()
        expiration.fire()
        await readinessGate.release(succeeded: true)
        await waitUntil { entriesAtReport.reported != nil }

        XCTAssertEqual(entriesAtReport.reported, false)
        let entry = try? XCTUnwrap(entriesAtReport.entries.last)
        XCTAssertEqual(entriesAtReport.entries.count, 1)
        XCTAssertEqual(entry?.task, "appRefresh")
        XCTAssertEqual(entry?.outcome, .cancelled)
        XCTAssertEqual(entry?.expired, true)
        XCTAssertEqual(entry?.reportedSuccess, false)
    }

    // An expired run leaves one warning naming the task and its sync's budget, however often
    // the system calls the handler (architecture review 2026-11, observability-errors#5).
    // Revert-check: dropping the `reportExpiryOnce(…)` call from
    // `BackgroundSyncManager.runBackgroundTaskOperation`'s expiration handler reports
    // nothing; reporting through `reportExpiry` directly, not `Once`, reports twice.
    func testTaskRunner_expiry_isReportedOnceWithItsBudget() async {
        let readinessGate = BackgroundSyncReadinessGate()
        let expiration = BackgroundTaskExpirationHandlerProbe()
        let reports = ExpiryReports()
        let completion = BackgroundTaskCompletionProbe()
        let manager = makeManager(
            authoritativeSyncReadiness: { await readinessGate.waitUntilReleased() },
            reportExpiry: { reports.append($0) }
        )

        manager.runBackgroundTaskOperation(
            budget: .appRefresh,
            journalName: "appRefresh",
            installExpirationHandler: { expiration.install($0) },
            onComplete: { completion.record($0) }
        )
        await readinessGate.waitUntilStarted()
        expiration.fire()
        expiration.fire()
        await readinessGate.release(succeeded: true)
        await waitUntil { completion.outcomes.count == 1 }

        XCTAssertEqual(reports.all.count, 1, "\(reports.all)")
        let report = reports.all.first ?? ""
        XCTAssertTrue(report.hasPrefix("Background task appRefresh expired after "), report)
        XCTAssertTrue(report.hasSuffix(" (budget appRefreshSync 25s)"), report)
    }

    // Revert-check: fails if a run with no session is journaled the same whether the
    // account was signed out for good or is only held after a failed restore.
    func testTaskRunner_noSession_tellsSignedOutFromHeld() async {
        for (isDurablySignedOut, expected) in [(true, BackgroundRunOutcome.signedOut), (false, .noSessionYet)] {
            defaults.removeObject(forKey: BackgroundRunJournal.defaultsKey)
            let journal = BackgroundRunJournal(defaults: defaults)
            let completion = BackgroundTaskCompletionProbe()
            let manager = makeManager(
                authoritativeSyncIsAuthenticated: { false },
                authoritativeSyncIsDurablySignedOut: { isDurablySignedOut },
                runJournal: journal
            )

            manager.runBackgroundTaskOperation(
                budget: .appRefresh,
                journalName: "appRefresh",
                installExpirationHandler: { _ in },
                onComplete: { completion.record($0) }
            )
            await waitUntil { completion.outcomes.count == 1 }

            XCTAssertEqual(completion.outcomes, [true], "Reported as success either way, as before")
            XCTAssertEqual(journal.entries().map(\.outcome), [expected])
        }
    }

    // Revert-check: fails if any executor result maps to another outcome, even one with
    // the same reported Bool (the journal and its warning line would then be wrong).
    func testOutcome_eachExecutorResult_mapsToItsOwnOutcome() async {
        let cases: [(BackgroundMailboxSyncExecutionResult, BackgroundRunOutcome)] = [
            (.completed, .completed),
            (.needsFollowUp, .needsFollowUp),
            (.failed, .failed),
            (.deferredForInsufficientStorage, .deferredForInsufficientStorage),
            (.skippedNoNetwork, .failed),
            (.skippedInsufficientStorage, .deferredForInsufficientStorage),
            (.deferredForRateLimit, .deferredForRateLimit),
            (.blocked(by: nil), .blockedRetrying),
            (.blocked(by: .foregroundIncremental), .blockedRetrying),
            (.blocked(by: .background), .blockedNoRetry)
        ]
        for (result, expected) in cases {
            let executor = await MainActor.run { BackgroundMailboxSyncExecutorSpy(result: result) }
            let manager = makeManager(authoritativeSyncExecutor: executor)

            let outcome = await manager.performAuthoritativeSyncOutcome(budget: .processing)

            XCTAssertEqual(outcome, expected, "\(result)")
        }
        let notReady = makeManager(authoritativeSyncReadiness: { false })
        let notReadyOutcome = await notReady.performAuthoritativeSyncOutcome()
        XCTAssertEqual(notReadyOutcome, .notReady)
    }

    func testTaskRunner_completedRun_isJournaledWithItsOutcome() async {
        let executor = await MainActor.run { BackgroundMailboxSyncExecutorSpy(result: .completed) }
        let journal = BackgroundRunJournal(defaults: defaults)
        let completion = BackgroundTaskCompletionProbe()
        let manager = makeManager(authoritativeSyncExecutor: executor, runJournal: journal)

        manager.runBackgroundTaskOperation(
            budget: .processing,
            journalName: "processing",
            installExpirationHandler: { _ in },
            onComplete: { completion.record($0) }
        )
        await waitUntil { completion.outcomes.count == 1 }

        XCTAssertEqual(completion.outcomes, [true])
        XCTAssertEqual(journal.entries().map(\.outcome), [.completed])
        XCTAssertEqual(journal.entries().first?.expired, false)
        XCTAssertEqual(journal.entries().first?.reportedSuccess, true)
    }

    // A store left closed for the next foreground launch (`BackgroundStoreAdmission`) is a
    // deliberate "nothing to do": success is reported, as for a signed-out device, the
    // journal keeps the truth, and no retry or backoff is scheduled.
    // Revert-check: the `.storeMigrationDeferred` arm of `performAuthoritativeSyncOutcome`
    // (send it down the `.notReady` arm and the run reports failure and schedules the
    // readiness backoff), `.storeMigrationDeferred` in `BackgroundRunOutcome.reportsSuccess`,
    // and the `storeDeferralReason:` passed to `journal.record` in `runBackgroundTaskOperation`
    // (the journal then says a run deferred but not why).
    func testTaskRunner_storeLeftClosedForTheForeground_reportsSuccessAndIsJournaledAsDeferred() async {
        let executor = await MainActor.run { BackgroundMailboxSyncExecutorSpy(result: .completed) }
        let journal = BackgroundRunJournal(defaults: defaults)
        let completion = BackgroundTaskCompletionProbe()
        let manager = makeManager(
            authoritativeSyncExecutor: executor,
            launchReadiness: { .storeMigrationDeferred(.unreadable) },
            runJournal: journal
        )

        manager.runBackgroundTaskOperation(
            budget: .appRefresh,
            journalName: "appRefresh",
            installExpirationHandler: { _ in },
            onComplete: { completion.record($0) }
        )
        await waitUntil { completion.outcomes.count == 1 }

        XCTAssertEqual(completion.outcomes, [true])
        XCTAssertEqual(journal.entries().map(\.outcome), [.storeMigrationDeferred])
        XCTAssertEqual(journal.entries().first?.storeDeferralReason, .unreadable, "The reason is journaled with the run")
        XCTAssertEqual(journal.entries().first?.reportedSuccess, true)
        XCTAssertEqual(taskScheduler.retryBackoffs, [], "No backoff and no catch-up")
        XCTAssertEqual(taskScheduler.cancelPendingTaskRequestsCount, 0, "A signed-in device keeps its cadence")
        let callCount = await MainActor.run { executor.callCount }
        XCTAssertEqual(callCount, 0)
    }

    // Revert-check: the `cancelPendingRequestsIfDurablySignedOut()` call in the
    // `.storeMigrationDeferred` arm of `performAuthoritativeSyncOutcome` (without it a
    // signed-out device's re-armed requests decline at every wake, for good).
    func testStoreLeftClosed_durablySignedOutDevice_sweepsItsRequests() async {
        let manager = makeManager(
            launchReadiness: { .storeMigrationDeferred(.needsMigration) },
            authoritativeSyncIsAuthenticated: { false },
            authoritativeSyncIsDurablySignedOut: { true }
        )

        let outcome = await manager.performAuthoritativeSyncOutcome(budget: .processing)

        XCTAssertEqual(outcome, .storeMigrationDeferred)
        XCTAssertEqual(taskScheduler.cancelPendingTaskRequestsCount, 1)
    }

    func testStoreMigrationDeferred_reportsSuccess_andIsNotAbnormal() {
        XCTAssertTrue(BackgroundRunOutcome.storeMigrationDeferred.reportsSuccess)
        XCTAssertFalse(BackgroundRunOutcome.storeMigrationDeferred.isAbnormal, "The bootstrap's warning names the ordinals")
    }

    // `BGTaskScheduler.getPendingTaskRequests` is callback-based and the system
    // does not promise when that callback arrives. Expiration must still unwind
    // a refresh worker that is waiting to decide whether processing escalation
    // is already pending; a late system callback must be harmless.
    func testTaskRunner_expirationUnblocksHungPendingRequestQuery() async {
        let callbackProbe = BackgroundPendingRequestsCallbackProbe()
        let scheduler = BackgroundTaskScheduler(
            pendingTaskRequestsProvider: { callbackProbe.install($0) }
        )
        let executor = await MainActor.run {
            BackgroundMailboxSyncExecutorSpy(result: .needsFollowUp)
        }
        let expiration = BackgroundTaskExpirationHandlerProbe()
        let completion = BackgroundTaskCompletionProbe()
        let manager = makeManager(
            taskSchedulerOverride: scheduler,
            authoritativeSyncExecutor: executor
        )

        manager.runBackgroundTaskOperation(
            budget: .appRefresh,
            journalName: "test",
            installExpirationHandler: { expiration.install($0) },
            onComplete: { completion.record($0) }
        )
        await waitUntil { callbackProbe.hasCallback }

        expiration.fire()
        await waitUntil(timeout: 1.0) { completion.outcomes.count == 1 }

        XCTAssertEqual(completion.outcomes, [false])
        callbackProbe.fire(requests: [])
        await waitUntil { completion.outcomes.count == 1 }
        XCTAssertEqual(completion.outcomes, [false])
    }

    // Revert-check: fails if the unauthenticated branch of
    // `performAuthoritativeSync()` drops its self-heal call to
    // `taskScheduler.cancelPendingTaskRequests()`. Devices that signed out
    // before sign-out learned to cancel its pending BGTask requests are stuck
    // in a perpetual re-arm chain — the handlers re-arm at entry, then the
    // unauthenticated guard turns the run into a no-op — so this call is the
    // only thing that ever removes their requests.
    func testModelV3Executor_unauthenticatedDurablySignedOut_cancelsPendingTaskRequests() async {
        let executor = await MainActor.run {
            BackgroundMailboxSyncExecutorSpy(result: .completed)
        }
        let manager = makeManager(
            authoritativeSyncExecutor: executor,
            authoritativeSyncIsAuthenticated: { false },
            authoritativeSyncIsDurablySignedOut: { true }
        )
        taskScheduler.appRefreshTaskPending = true
        taskScheduler.processingTaskPending = true

        let success = await manager.performAuthoritativeSync()

        XCTAssertTrue(success, "The stale request itself is still a successful no-op")
        XCTAssertEqual(taskScheduler.cancelPendingTaskRequestsCount, 1)
        XCTAssertFalse(taskScheduler.appRefreshTaskPending)
        XCTAssertFalse(taskScheduler.processingTaskPending)
        XCTAssertEqual(
            taskScheduler.retryBackoffs,
            [],
            "A durably signed-out device must not queue any follow-up work"
        )
        let callCount = await MainActor.run { executor.callCount }
        XCTAssertEqual(callCount, 0)
    }

    // Revert-check: fails if the self-heal stops consulting
    // `authoritativeSyncIsDurablySignedOut` and cancels on the unauthenticated
    // guard alone. Bootstrap "success" also covers a cold-launch restore that
    // failed transiently (e.g. network down) with the keychain-persisted
    // session intact; cancelling then would disarm a signed-in user's
    // background cadence until their next foreground backgrounding re-arms it.
    func testModelV3Executor_unauthenticatedTransientRestoreFailure_keepsPendingTaskRequests() async {
        let executor = await MainActor.run {
            BackgroundMailboxSyncExecutorSpy(result: .completed)
        }
        let manager = makeManager(
            authoritativeSyncExecutor: executor,
            authoritativeSyncIsAuthenticated: { false },
            authoritativeSyncIsDurablySignedOut: { false }
        )

        let success = await manager.performAuthoritativeSync()

        XCTAssertTrue(success)
        XCTAssertEqual(
            taskScheduler.cancelPendingTaskRequestsCount,
            0,
            "An indeterminate or possibly-live session must keep its pending requests"
        )
        let callCount = await MainActor.run { executor.callCount }
        XCTAssertEqual(callCount, 0)
    }

    // A registered removal is definitive before sign-out clears the published
    // auth state. That positive verdict must close execution immediately.
    func testModelV3Executor_authenticatedRemovalIntent_cancelsPendingTaskRequests() async {
        let executor = await MainActor.run {
            BackgroundMailboxSyncExecutorSpy(result: .completed)
        }
        let manager = makeManager(
            authoritativeSyncExecutor: executor,
            authoritativeSyncIsAuthenticated: { true },
            authoritativeSyncIsDurablySignedOut: { true }
        )

        let success = await manager.performAuthoritativeSync()

        XCTAssertTrue(success)
        XCTAssertEqual(taskScheduler.cancelPendingTaskRequestsCount, 1)
        let callCount = await MainActor.run { executor.callCount }
        XCTAssertEqual(callCount, 0)
    }

    // Revert-check: fails if `AuthSession.isDurablySignedOut()` stops treating
    // a definitive keychain `.itemNotFound` as the signed-out verdict — a
    // completed sign-out deletes the persisted email inside its durable
    // credential transaction, so absence is exactly the pre-fix population the
    // background self-heal exists to disarm.
    func testDurableSignOutVerdict_persistedEmailAbsent_reportsSignedOut() async {
        let keychain = MockKeychainService()

        let verdict = await MainActor.run {
            makeDurableSignOutProbeSession(keychain: keychain).isDurablySignedOut()
        }

        XCTAssertTrue(verdict)
    }

    // Older builds could leave a valid Google SDK session without ever
    // persisting this app's email key. That SDK marker makes a missing email
    // indeterminate during a transient cold-launch restore failure.
    func testDurableSignOutVerdict_legacySDKSessionWithoutPersistedEmail_reportsPossiblyLive() async {
        let keychain = MockKeychainService()

        let verdict = await MainActor.run {
            makeDurableSignOutProbeSession(
                keychain: keychain,
                hasPreviousGoogleSignIn: { true }
            ).isDurablySignedOut()
        }

        XCTAssertFalse(verdict)
    }

    // GoogleSignIn's Boolean probe suppresses keychain and decode errors. The
    // raw item still being present must therefore override a false Boolean.
    func testDurableSignOutVerdict_rawLegacySDKItemPresent_reportsPossiblyLive() async {
        let keychain = MockKeychainService()

        let verdict = await MainActor.run {
            makeDurableSignOutProbeSession(
                keychain: keychain,
                hasPreviousGoogleSignIn: { false },
                googleSignInKeychainPresence: { .present }
            ).isDurablySignedOut()
        }

        XCTAssertFalse(verdict)
    }

    func testDurableSignOutVerdict_sdkKeychainReadIndeterminate_reportsPossiblyLive() async {
        let keychain = MockKeychainService()

        let verdict = await MainActor.run {
            makeDurableSignOutProbeSession(
                keychain: keychain,
                googleSignInKeychainPresence: { .indeterminate }
            ).isDurablySignedOut()
        }

        XCTAssertFalse(verdict)
    }

    func testDurableSignOutVerdict_liveAuthenticatedStateOverridesMissingCredentials() async {
        let keychain = MockKeychainService()

        let verdict = await MainActor.run { () -> Bool in
            let session = makeDurableSignOutProbeSession(keychain: keychain)
            session.isAuthenticated = true
            return session.isDurablySignedOut()
        }

        XCTAssertFalse(verdict)
    }

    func testDurableSignOutVerdict_cleanupIntentOverridesSurvivingEmail() async throws {
        let keychain = MockKeychainService()
        keychain.preloadStrings([
            KeychainService.Key.googleUserEmail.rawValue: "old@example.com"
        ])
        try keychain.save(
            Data([1]),
            for: KeychainService.Key.localStoreResetRequired.rawValue,
            withAccess: .afterFirstUnlockThisDeviceOnly
        )

        let verdict = await MainActor.run {
            makeDurableSignOutProbeSession(keychain: keychain).isDurablySignedOut()
        }

        XCTAssertTrue(verdict)
    }

    func testDurableSignOutVerdict_durableMarkerOverridesSurvivingSDKAndEmail() async throws {
        let keychain = MockKeychainService()
        keychain.preloadStrings([
            KeychainService.Key.googleUserEmail.rawValue: "old@example.com"
        ])
        try keychain.save(
            Data([1]),
            for: KeychainService.Key.durableSignedOut.rawValue,
            withAccess: .afterFirstUnlockThisDeviceOnly
        )

        let verdict = await MainActor.run {
            makeDurableSignOutProbeSession(
                keychain: keychain,
                hasPreviousGoogleSignIn: { true },
                googleSignInKeychainPresence: { .present }
            ).isDurablySignedOut()
        }

        XCTAssertTrue(
            verdict,
            "App-owned sign-out intent must outlive a failed SDK keychain delete"
        )
    }

    // A persisted app email plus an unreadable SDK source remains possibly
    // live. The app-owned key cannot authenticate by itself, but neither may a
    // transient SDK keychain failure be collapsed into definitive absence.
    func testDurableSignOutVerdict_persistedEmailWithIndeterminateSDK_reportsPossiblyLive() async {
        let keychain = MockKeychainService()
        keychain.preloadStrings([
            KeychainService.Key.googleUserEmail.rawValue: "user@example.com"
        ])

        let verdict = await MainActor.run {
            makeDurableSignOutProbeSession(
                keychain: keychain,
                googleSignInKeychainPresence: { .indeterminate }
            ).isDurablySignedOut()
        }

        XCTAssertFalse(verdict)
    }

    // The SDK session is the restorable authority. A readable orphaned app
    // email must not preserve the perpetual handler re-arm when both Google
    // probes definitively report no session.
    func testDurableSignOutVerdict_persistedEmailWithDefinitiveSDKAbsence_reportsSignedOut() async {
        let keychain = MockKeychainService()
        keychain.preloadStrings([
            KeychainService.Key.googleUserEmail.rawValue: "orphaned@example.com"
        ])

        let verdict = await MainActor.run {
            makeDurableSignOutProbeSession(
                keychain: keychain,
                hasPreviousGoogleSignIn: { false },
                googleSignInKeychainPresence: { .absent }
            ).isDurablySignedOut()
        }

        XCTAssertTrue(verdict)
    }

    // Revert-check: fails if `isDurablySignedOut()` collapses an indeterminate
    // keychain failure into "signed out" — e.g. if reimplemented on top of
    // `currentOrPersistedUserEmail() == nil`, which returns nil for *any*
    // keychain error. A read rejected before first unlock says nothing about
    // the session, and cancelling on it would disarm a signed-in user's
    // background cadence, so an unreadable keychain must fail safe.
    func testDurableSignOutVerdict_indeterminateKeychainRead_failsSafeAsPossiblyLive() async {
        let keychain = MockKeychainService()
        keychain.errorToThrow = KeychainError.unhandledError(status: errSecInteractionNotAllowed)

        let verdict = await MainActor.run {
            makeDurableSignOutProbeSession(keychain: keychain).isDurablySignedOut()
        }

        XCTAssertFalse(verdict)
    }

    func testStartupBootstrap_coalescesConcurrentPersistencePreparation() async {
        let readinessGate = BackgroundSyncReadinessGate()
        let bootstrap = AppStartupBootstrap(
            preparePersistenceOperation: {
                await readinessGate.waitUntilReleased()
            }
        )
        let first = Task { await bootstrap.preparePersistenceIfNeeded() }
        await readinessGate.waitUntilStarted()
        let second = Task { await bootstrap.preparePersistenceIfNeeded() }

        for _ in 0..<20 {
            await Task.yield()
        }
        let invocationCountWhileBlocked = await readinessGate.invocationCount()
        XCTAssertEqual(invocationCountWhileBlocked, 1)

        await readinessGate.release(succeeded: true)
        let firstResult = await first.value
        let secondResult = await second.value
        XCTAssertTrue(firstResult)
        XCTAssertTrue(secondResult)

        let cachedResult = await bootstrap.preparePersistenceIfNeeded()
        XCTAssertTrue(cachedResult)
        let finalInvocationCount = await readinessGate.invocationCount()
        XCTAssertEqual(finalInvocationCount, 1)
    }

    // The process services (the tombstone sweep, CacheCoordinator's start) run inside the
    // persistence single flight, after persistence is ready and before the restore, so a
    // background task's cold launch has them too: until 2026-11-27 they ran only from
    // `initializeApp`, which only the loading view's task runs (architecture review
    // 2026-11, di-modularity#4).
    // Revert-check: fails if `preparePersistenceIfNeeded`'s task stops calling
    // `startProcessServicesOperation` (no "services"), or runs it before the preparation or
    // after the restore (the order changes).
    func testStartupBootstrap_backgroundAloneStartsProcessServicesBetweenPersistenceAndRestore() async {
        let recorder = BootstrapStepRecorder()
        let bootstrap = AppStartupBootstrap(
            preparePersistenceOperation: {
                await recorder.record("persist")
                return true
            },
            restoreAuthenticationOperation: {
                await recorder.record("restore")
                return .authenticated
            },
            startProcessServicesOperation: { await recorder.record("services") }
        )

        let ready = await bootstrap.prepareForBackgroundSync() == .ready

        XCTAssertTrue(ready)
        let steps = await recorder.steps
        XCTAssertEqual(steps, ["persist", "services", "restore"])
    }

    // Revert-check: fails if the services start after a failed preparation (a "services"
    // before the second "persist"), or more than once.
    func testStartupBootstrap_processServicesStartOnceAfterTheFirstSuccessfulPreparation() async {
        let recorder = BootstrapStepRecorder()
        let script = BackgroundPersistencePreparationScript(outcomes: [false, true])
        let bootstrap = AppStartupBootstrap(
            preparePersistenceOperation: {
                await recorder.record("persist")
                return await script.prepare()
            },
            startProcessServicesOperation: { await recorder.record("services") }
        )

        let first = await bootstrap.preparePersistenceIfNeeded()
        let second = await bootstrap.preparePersistenceIfNeeded()
        let third = await bootstrap.preparePersistenceIfNeeded()

        XCTAssertFalse(first)
        XCTAssertTrue(second)
        XCTAssertTrue(third)
        let steps = await recorder.steps
        XCTAssertEqual(steps, ["persist", "persist", "services"])
    }

    // Revert-check: fails if the services leave the single flight: a foreground launch
    // joining a background one would start them a second time.
    func testStartupBootstrap_joinedPreparationsStartProcessServicesOnce() async {
        let readinessGate = BackgroundSyncReadinessGate()
        let recorder = BootstrapStepRecorder()
        let bootstrap = AppStartupBootstrap(
            preparePersistenceOperation: {
                await readinessGate.waitUntilReleased()
            },
            startProcessServicesOperation: { await recorder.record("services") }
        )
        let background = Task { await bootstrap.prepareForBackgroundSync() == .ready }
        await readinessGate.waitUntilStarted()
        let foreground = Task { await bootstrap.preparePersistenceIfNeeded() }

        await readinessGate.release(succeeded: true)
        let backgroundResult = await background.value
        let foregroundResult = await foreground.value

        XCTAssertTrue(backgroundResult)
        XCTAssertTrue(foregroundResult)
        let steps = await recorder.steps
        XCTAssertEqual(steps, ["services"])
    }

    func testStartupBootstrap_failedPersistencePreparationRetries() async {
        let preparationScript = BackgroundPersistencePreparationScript(
            outcomes: [false, true]
        )
        let bootstrap = AppStartupBootstrap(
            preparePersistenceOperation: {
                await preparationScript.prepare()
            }
        )

        let firstResult = await bootstrap.preparePersistenceIfNeeded()
        let retryResult = await bootstrap.preparePersistenceIfNeeded()
        let cachedResult = await bootstrap.preparePersistenceIfNeeded()

        XCTAssertFalse(firstResult)
        XCTAssertTrue(retryResult)
        XCTAssertTrue(cachedResult)
        let invocationCount = await preparationScript.invocationCount()
        XCTAssertEqual(invocationCount, 2)
    }

    func testStartupBootstrap_foregroundRetriesAfterJoinedBackgroundPreparationFails() async {
        let firstAttemptGate = BackgroundSyncReadinessGate()
        let preparationScript = BackgroundPersistencePreparationScript(
            outcomes: [false, true]
        )
        let bootstrap = AppStartupBootstrap(
            preparePersistenceOperation: {
                let result = await preparationScript.prepare()
                if result == false {
                    return await firstAttemptGate.waitUntilReleased()
                }
                return result
            }
        )

        let background = Task { await bootstrap.preparePersistenceIfNeeded() }
        await firstAttemptGate.waitUntilStarted()
        let foreground = Task {
            await bootstrap.preparePersistenceUntilReady(retryDelayNanoseconds: 0)
        }

        for _ in 0..<20 {
            await Task.yield()
        }
        let invocationCountWhileJoined = await preparationScript.invocationCount()
        XCTAssertEqual(
            invocationCountWhileJoined,
            1,
            "Foreground startup should join the in-flight background preparation"
        )

        await firstAttemptGate.release(succeeded: false)

        let backgroundResult = await background.value
        let foregroundResult = await foreground.value
        XCTAssertFalse(backgroundResult)
        XCTAssertTrue(
            foregroundResult,
            "Foreground startup must retry instead of leaving AppLoadingView stuck"
        )
        let finalInvocationCount = await preparationScript.invocationCount()
        XCTAssertEqual(finalInvocationCount, 2)
    }

    /// The launch screen's Try Again must start the next attempt at once,
    /// not after the loop's backoff (up to a minute) runs out.
    ///
    /// Revert-check: making `AppStartupBootstrap.requestPersistenceRetry` a
    /// no-op leaves the second attempt an hour away and fails the count.
    func testStartupBootstrap_retryRequestEndsBackoffWait() async {
        let preparationScript = BackgroundPersistencePreparationScript(outcomes: [false, true])
        let bootstrap = AppStartupBootstrap(
            preparePersistenceOperation: { await preparationScript.prepare() }
        )
        let foreground = Task {
            await bootstrap.preparePersistenceUntilReady(
                retryDelayNanoseconds: 3_600_000_000_000,
                maximumRetryDelayNanoseconds: 3_600_000_000_000
            )
        }

        let deadline = Date().addingTimeInterval(5)
        while await preparationScript.invocationCount() < 1, Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        await bootstrap.requestPersistenceRetry()
        while await preparationScript.invocationCount() < 2, Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        let invocationCount = await preparationScript.invocationCount()
        XCTAssertEqual(invocationCount, 2, "Try Again must not wait out the backoff")
        guard invocationCount == 2 else {
            foreground.cancel()
            _ = await foreground.value
            return
        }
        let foregroundResult = await foreground.value
        XCTAssertTrue(foregroundResult)
    }

    func testStartupBootstrap_cancelledPersistenceWaiterReleasesWithoutCancellingSharedPreparation() async {
        let readinessGate = BackgroundSyncReadinessGate()
        let bootstrap = AppStartupBootstrap(
            preparePersistenceOperation: {
                await readinessGate.waitUntilReleased()
            }
        )
        let background = Task { await bootstrap.preparePersistenceIfNeeded() }
        await readinessGate.waitUntilStarted()

        background.cancel()
        let cancelledResult: Bool? = await withSoftTimeout(seconds: 1) {
            await background.value
        }

        XCTAssertEqual(
            cancelledResult,
            false,
            "An expired background caller must stop waiting before shared preparation finishes"
        )

        let foreground = Task { await bootstrap.preparePersistenceIfNeeded() }
        for _ in 0..<20 {
            await Task.yield()
        }
        let invocationCountWhileBlocked = await readinessGate.invocationCount()
        XCTAssertEqual(
            invocationCountWhileBlocked,
            1,
            "The foreground caller must join the preparation left running by cancellation"
        )

        await readinessGate.release(succeeded: true)
        let foregroundResult = await foreground.value
        XCTAssertTrue(foregroundResult)
        let finalInvocationCount = await readinessGate.invocationCount()
        XCTAssertEqual(finalInvocationCount, 1)
    }

    func testStartupBootstrap_coalescesForegroundAndBackgroundAuthenticationRestore() async {
        let authenticationGate = BackgroundSyncReadinessGate()
        let bootstrap = AppStartupBootstrap(
            preparePersistenceOperation: { true },
            restoreAuthenticationOperation: {
                _ = await authenticationGate.waitUntilReleased()
                return .authenticated
            }
        )
        let background = Task { await bootstrap.prepareForBackgroundSync() == .ready }
        await authenticationGate.waitUntilStarted()
        let foreground = Task { await bootstrap.restoreAuthenticationIfNeeded() }

        for _ in 0..<20 {
            await Task.yield()
        }
        let invocationCountWhileBlocked = await authenticationGate.invocationCount()
        XCTAssertEqual(invocationCountWhileBlocked, 1)

        await authenticationGate.release(succeeded: true)
        let backgroundResult = await background.value
        let foregroundResult = await foreground.value
        XCTAssertTrue(backgroundResult)
        XCTAssertTrue(foregroundResult)
        let finalInvocationCount = await authenticationGate.invocationCount()
        XCTAssertEqual(finalInvocationCount, 1)
    }

    func testStartupBootstrap_cancelledBackgroundWaiterPreservesSharedRestoreForForeground() async {
        let authenticationGate = BackgroundSyncReadinessGate()
        let bootstrap = AppStartupBootstrap(
            preparePersistenceOperation: { true },
            restoreAuthenticationOperation: {
                _ = await authenticationGate.waitUntilReleased()
                return .authenticated
            }
        )
        let background = Task { await bootstrap.prepareForBackgroundSync() == .ready }
        await authenticationGate.waitUntilStarted()

        background.cancel()
        let cancelledResult: Bool? = await withSoftTimeout(seconds: 1) {
            await background.value
        }

        XCTAssertEqual(
            cancelledResult,
            false,
            "An expired BGTask caller must stop waiting before shared auth restore finishes"
        )

        let foreground = Task { await bootstrap.restoreAuthenticationIfNeeded() }
        for _ in 0..<20 {
            await Task.yield()
        }
        let invocationCountWhileBlocked = await authenticationGate.invocationCount()
        XCTAssertEqual(
            invocationCountWhileBlocked,
            1,
            "Foreground startup must join, rather than restart, the shared auth restore"
        )

        await authenticationGate.release(succeeded: true)
        let foregroundResult = await foreground.value
        XCTAssertTrue(foregroundResult)
        let finalInvocationCount = await authenticationGate.invocationCount()
        XCTAssertEqual(finalInvocationCount, 1)
    }

    func testStartupBootstrap_backgroundTransientRestoreRemainsReadyAndForegroundRetries() async {
        let restoreScript = BackgroundAuthenticationRestoreScript(
            outcomes: [.retryableFailure, .authenticated]
        )
        let bootstrap = AppStartupBootstrap(
            preparePersistenceOperation: { true },
            restoreAuthenticationOperation: {
                await restoreScript.restore()
            }
        )

        let backgroundResult = await bootstrap.prepareForBackgroundSync() == .ready

        XCTAssertTrue(
            backgroundResult,
            "A transient auth restore must not turn persistence readiness into a loading-screen failure"
        )
        let callsAfterBackground = await restoreScript.invocationCount()
        XCTAssertEqual(callsAfterBackground, 1)

        let foregroundResult = await bootstrap.restoreAuthenticationIfNeeded()

        XCTAssertTrue(foregroundResult)
        let callsAfterForeground = await restoreScript.invocationCount()
        XCTAssertEqual(
            callsAfterForeground,
            2,
            "The background attempt's retryable result must not be memoized"
        )

        let cachedResult = await bootstrap.restoreAuthenticationIfNeeded()
        XCTAssertTrue(cachedResult)
        let finalInvocationCount = await restoreScript.invocationCount()
        XCTAssertEqual(finalInvocationCount, 2)
    }

    func testModelV3Executor_propagatesFailureToBackgroundCompletion() async {
        let executor = await MainActor.run {
            BackgroundMailboxSyncExecutorSpy(result: .failed)
        }
        let manager = makeManager(
            authoritativeSyncExecutor: executor
        )

        let success = await manager.performAuthoritativeSync()

        XCTAssertFalse(success)
    }

    func testModelV3Executor_pendingActionsBlockSchedulesCatchUpAndFailsTask() async {
        let executor = await MainActor.run {
            BackgroundMailboxSyncExecutorSpy(result: .blocked(by: .pendingActions))
        }
        let manager = makeManager(
            authoritativeSyncExecutor: executor
        )

        let success = await manager.performAuthoritativeSync()

        XCTAssertFalse(success)
        XCTAssertEqual(taskScheduler.retryBackoffs, [BackgroundSyncManager.catchUpRetryDelay])
    }

    func testModelV3Executor_maintenanceBlockSchedulesCatchUpAndFailsTask() async {
        let executor = await MainActor.run {
            BackgroundMailboxSyncExecutorSpy(result: .blocked(by: .maintenance))
        }
        let manager = makeManager(
            authoritativeSyncExecutor: executor
        )

        let success = await manager.performAuthoritativeSync()

        XCTAssertFalse(success)
        XCTAssertEqual(taskScheduler.retryBackoffs, [BackgroundSyncManager.catchUpRetryDelay])
    }

    func testModelV3Executor_quiescenceBlockSchedulesCatchUpAndFailsTask() async {
        let executor = await MainActor.run {
            BackgroundMailboxSyncExecutorSpy(result: .blocked(by: nil))
        }
        let manager = makeManager(
            authoritativeSyncExecutor: executor
        )

        let success = await manager.performAuthoritativeSync()

        XCTAssertFalse(success)
        XCTAssertEqual(taskScheduler.retryBackoffs, [BackgroundSyncManager.catchUpRetryDelay])
    }

    // Revert-check: `BackgroundSyncManager.shouldScheduleRetryWhenBlocked` answering false
    // for `.background` (made true, the task fails and schedules a catch-up).
    func testModelV3Executor_activeBackgroundMailboxSyncSatisfiesTaskWithoutCatchUp() async {
        let executor = await MainActor.run {
            BackgroundMailboxSyncExecutorSpy(result: .blocked(by: .background))
        }
        let manager = makeManager(
            authoritativeSyncExecutor: executor
        )

        let success = await manager.performAuthoritativeSync()

        XCTAssertTrue(success, "Another background task's mailbox sync satisfies this one")
        XCTAssertTrue(taskScheduler.retryBackoffs.isEmpty)
    }

    /// A foreground run that holds the boundary at a background wake was started before the
    /// app was suspended: cancelled by its lease's expiration and still unwinding, or frozen
    /// with no grant. It syncs nothing for this wake, which used to report success with no
    /// catch-up (architecture review 2026-11, background-energy#2, startup-lifecycle#3).
    ///
    /// Revert-check: the `.foregroundInitial, .foregroundIncremental` arm of
    /// `BackgroundSyncManager.shouldScheduleRetryWhenBlocked` (moved to the `.background` arm,
    /// the task reports success and schedules nothing).
    func testModelV3Executor_foregroundRunHoldingTheBoundary_schedulesCatchUpAndFailsTask() async {
        for activeKind in [SyncRunKind.foregroundInitial, .foregroundIncremental] {
            taskScheduler = BackgroundTaskSchedulerSpy()
            let executor = await MainActor.run {
                BackgroundMailboxSyncExecutorSpy(result: .blocked(by: activeKind))
            }
            let manager = makeManager(
                authoritativeSyncExecutor: executor
            )

            let outcome = await manager.performAuthoritativeSyncOutcome()

            XCTAssertEqual(outcome, .blockedRetrying, activeKind.rawValue)
            XCTAssertFalse(outcome.reportsSuccess, activeKind.rawValue)
            XCTAssertEqual(
                taskScheduler.retryBackoffs,
                [BackgroundSyncManager.catchUpRetryDelay],
                activeKind.rawValue
            )
        }
    }

    func testModelV3Executor_cancellationPropagatesToAuthoritativeRun() async {
        let executor = await MainActor.run {
            CancellableBackgroundMailboxSyncExecutorSpy()
        }
        let manager = makeManager(
            authoritativeSyncExecutor: executor
        )
        let task = Task {
            await manager.performAuthoritativeSync()
        }
        await executor.waitUntilStarted()

        task.cancel()
        let success = await task.value

        XCTAssertFalse(success)
        let wasCancelled = await MainActor.run { executor.wasCancelled }
        XCTAssertTrue(wasCancelled)
        // Revert-check: fails if the `guard !Task.isCancelled` that precedes the
        // result switch in `performAuthoritativeSync()` is removed. That guard
        // became load-bearing once `.failed` started scheduling a retry: an
        // expired BGTask maps cancellation to `.failed`, so without it the run
        // would submit a BGTaskRequest after `setTaskCompleted` already fired.
        XCTAssertTrue(
            taskScheduler.retryBackoffs.isEmpty,
            "An expired BGTask must not submit a new BGTaskRequest"
        )
    }

    // Revert-check: fails if the `if !Task.isCancelled` wrapper around
    // `scheduleFailureBackoffRetry()` in the readiness-failure branch of
    // `performAuthoritativeSync()` is removed. Cancellation arriving *during* the
    // readiness suspension is not reachable from the leading cancellation guard.
    func testModelV3Executor_cancelledBootstrapDoesNotScheduleFailureBackoffRetry() async {
        let executor = await MainActor.run {
            BackgroundMailboxSyncExecutorSpy(result: .completed)
        }
        let readinessGate = BackgroundSyncReadinessGate()
        let manager = makeManager(
            authoritativeSyncExecutor: executor,
            authoritativeSyncReadiness: {
                await readinessGate.waitUntilReleased()
            }
        )
        let task = Task {
            await manager.performAuthoritativeSync()
        }
        await readinessGate.waitUntilStarted()

        task.cancel()
        await readinessGate.release(succeeded: false)
        let success = await task.value

        XCTAssertFalse(success)
        XCTAssertTrue(
            taskScheduler.retryBackoffs.isEmpty,
            "A bootstrap abandoned by task expiry must not queue more work"
        )
        let callCount = await MainActor.run { executor.callCount }
        XCTAssertEqual(callCount, 0)
    }

    private func makeManager(
        taskSchedulerOverride: (any BackgroundTaskScheduling)? = nil,
        authoritativeSyncExecutor: (any BackgroundMailboxSyncExecuting)? = nil,
        authoritativeSyncReadiness: @escaping @Sendable () async -> Bool = { true },
        launchReadiness: (@Sendable () async -> BackgroundLaunchReadiness)? = nil,
        authoritativeSyncIsAuthenticated: @escaping @MainActor @Sendable () -> Bool = { true },
        authoritativeSyncIsDurablySignedOut: @escaping @MainActor @Sendable () -> Bool = { false },
        drainPendingActions: @escaping @Sendable (BackgroundMailboxSyncBudget) async -> BackgroundPendingActionDrainOutcome = { _ in .gated },
        runJournal: BackgroundRunJournal? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        reportExpiry: @escaping @Sendable (String) -> Void = { _ in }
    ) -> BackgroundSyncManager {
        let executor = authoritativeSyncExecutor
        let assertions = sceneAssertions!
        // Most tests say only ready or not; a test of the store's decline passes the
        // three-way answer itself.
        let readiness: @Sendable () async -> BackgroundLaunchReadiness = launchReadiness ?? {
            await authoritativeSyncReadiness() ? .ready : .notReady
        }
        return BackgroundSyncManager(
            taskScheduler: taskSchedulerOverride ?? taskScheduler,
            defaults: defaults,
            authoritativeSyncExecutorProvider: {
                executor ?? SyncEngine.shared
            },
            authoritativeSyncReadiness: readiness,
            authoritativeSyncIsAuthenticated: authoritativeSyncIsAuthenticated,
            authoritativeSyncIsDurablySignedOut: authoritativeSyncIsDurablySignedOut,
            drainPendingActions: drainPendingActions,
            beginSceneBackgroundAssertion: { onExpiration in
                assertions.begin(onExpiration: onExpiration)
                return { assertions.end() }
            },
            runJournal: runJournal ?? BackgroundRunJournal(defaults: defaults),
            now: now,
            reportExpiry: reportExpiry
        )
    }

    /// Polls `condition` until it holds or `timeout` elapses. The condition is
    /// checked before the deadline on every pass, so a stall longer than the
    /// timeout cannot fail a condition that came true during the stall.
    private func waitUntil(
        timeout: TimeInterval = 5.0,
        pollIntervalNanoseconds: UInt64 = 10_000_000,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @escaping () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for condition", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
    }

    /// A fully isolated `AuthSession` for probing `isDurablySignedOut()`:
    /// every singleton-typed collaborator is a fresh instance, so the verdict
    /// comes only from the injected keychain and SDK-session signal.
    @MainActor
    private func makeDurableSignOutProbeSession(
        keychain: MockKeychainService,
        hasPreviousGoogleSignIn: @escaping @MainActor @Sendable () -> Bool = { false },
        googleSignInKeychainPresence: @escaping @Sendable () -> GoogleSignInKeychainPresence = { .absent }
    ) -> AuthSession {
        AuthSession(
            tokenManagerProvider: { MockTokenManager() },
            keychainService: keychain,
            hasPreviousGoogleSignIn: hasPreviousGoogleSignIn,
            googleSignInKeychainPresence: googleSignInKeychainPresence,
            userDefaults: UserDefaults(
                suiteName: "BackgroundSyncManagerTests-auth-\(UUID().uuidString)"
            )!,
            syncRunCoordinator: SyncRunCoordinator(),
            outboundTaskRegistry: OutboundTaskRegistry()
        )
    }
}

/// The order of the drain and the sync. `lock` guards `_values`.
private final class DrainOrderRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _values: [String] = []
    var values: [String] { lock.withLock { _values } }
    func append(_ value: String) { lock.withLock { _values.append(value) } }
}

@MainActor
private final class BackgroundMailboxSyncExecutorSpy: BackgroundMailboxSyncExecuting {
    private let result: BackgroundMailboxSyncExecutionResult
    private let onPerform: @MainActor () -> Void
    private(set) var callCount = 0
    private(set) var budgets: [BackgroundMailboxSyncBudget] = []

    init(
        result: BackgroundMailboxSyncExecutionResult,
        onPerform: @escaping @MainActor () -> Void = {}
    ) {
        self.result = result
        self.onPerform = onPerform
    }

    func performIncrementalSyncForBackground(
        budget: BackgroundMailboxSyncBudget
    ) async -> BackgroundMailboxSyncExecutionResult {
        callCount += 1
        budgets.append(budget)
        onPerform()
        return result
    }
}

/// Runs each slice through a closure, given its call index and budget.
@MainActor
private final class ClosureBackgroundMailboxSyncExecutorSpy: BackgroundMailboxSyncExecuting {
    private let perform: @MainActor (Int, BackgroundMailboxSyncBudget) async -> BackgroundMailboxSyncExecutionResult
    private(set) var budgets: [BackgroundMailboxSyncBudget] = []
    /// Read by a test's poll off the main actor.
    private nonisolated let started = StartedSliceCount()

    nonisolated var budgetCount: Int {
        started.count
    }

    init(perform: @escaping @MainActor (Int, BackgroundMailboxSyncBudget) async -> BackgroundMailboxSyncExecutionResult) {
        self.perform = perform
    }

    func performIncrementalSyncForBackground(
        budget: BackgroundMailboxSyncBudget
    ) async -> BackgroundMailboxSyncExecutionResult {
        budgets.append(budget)
        started.increment()
        return await perform(budgets.count - 1, budget)
    }
}

/// How many slices began.
private final class StartedSliceCount: @unchecked Sendable {
    /// `lock` guards `value`.
    private let lock = NSLock()
    private var value = 0

    var count: Int {
        lock.withLock { value }
    }

    func increment() {
        lock.withLock { value += 1 }
    }
}

/// A value a test's closures write on the main actor and the test reads back.
@MainActor
private final class ObservedFlag {
    var value: Bool?

    init(value: Bool? = nil) {
        self.value = value
    }
}

/// The expiration handler a run installed, fired when the test says.
private final class ExpirationHandlerBox: @unchecked Sendable {
    /// `lock` guards `handler`.
    private let lock = NSLock()
    private var handler: (() -> Void)?

    func store(_ handler: @escaping () -> Void) {
        lock.withLock { self.handler = handler }
    }

    func fire() {
        let handler = lock.withLock { self.handler }
        handler?()
    }
}

/// A clock a test advances.
private final class LockedClock: @unchecked Sendable {
    /// `lock` guards `current`.
    private let lock = NSLock()
    private var current: Date

    init(start: Date) {
        current = start
    }

    var now: Date {
        lock.withLock { current }
    }

    func advance(by interval: TimeInterval) {
        lock.withLock { current = current.addingTimeInterval(interval) }
    }
}

/// Returns a different outcome per call so one manager (and therefore one
/// retry-state counter) can be driven across a failure/recovery sequence.
private final class SequencedBackgroundMailboxSyncExecutorSpy: BackgroundMailboxSyncExecuting {
    private let results: [BackgroundMailboxSyncExecutionResult]
    private(set) var callCount = 0

    init(results: [BackgroundMailboxSyncExecutionResult]) {
        self.results = results
    }

    func performIncrementalSyncForBackground(
        budget: BackgroundMailboxSyncBudget
    ) async -> BackgroundMailboxSyncExecutionResult {
        defer { callCount += 1 }
        guard callCount < results.count else {
            // Name an over-run rather than silently substituting an outcome the
            // test never scripted, which would quietly change what it asserts.
            XCTFail("Executor called \(callCount + 1) times but only \(results.count) outcomes were scripted")
            return .failed
        }
        return results[callCount]
    }
}

@MainActor
private final class CancellableBackgroundMailboxSyncExecutorSpy: BackgroundMailboxSyncExecuting {
    private var didStart = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var wasCancelled = false

    func waitUntilStarted() async {
        guard !didStart else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func performIncrementalSyncForBackground(
        budget: BackgroundMailboxSyncBudget
    ) async -> BackgroundMailboxSyncExecutionResult {
        didStart = true
        let waiters = startWaiters
        startWaiters.removeAll(keepingCapacity: false)
        waiters.forEach { $0.resume() }

        do {
            try await Task.sleep(nanoseconds: 60_000_000_000)
            return .completed
        } catch is CancellationError {
            wasCancelled = true
            return .failed
        } catch {
            return .failed
        }
    }
}

private actor BackgroundSyncReadinessGate {
    private var didStart = false
    private var waitInvocationCount = 0
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var result: Bool?
    private var readinessWaiters: [CheckedContinuation<Bool, Never>] = []

    func waitUntilReleased() async -> Bool {
        waitInvocationCount += 1
        didStart = true
        let waiters = startWaiters
        startWaiters.removeAll(keepingCapacity: false)
        waiters.forEach { $0.resume() }

        if let result {
            return result
        }
        return await withCheckedContinuation { continuation in
            readinessWaiters.append(continuation)
        }
    }

    func waitUntilStarted() async {
        guard !didStart else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func invocationCount() -> Int {
        waitInvocationCount
    }

    func release(succeeded: Bool) {
        guard result == nil else { return }
        result = succeeded
        let waiters = readinessWaiters
        readinessWaiters.removeAll(keepingCapacity: false)
        waiters.forEach { $0.resume(returning: succeeded) }
    }
}

private actor BackgroundAuthenticationRestoreScript {
    private var outcomes: [AuthRestoreOutcome]
    private var calls = 0

    init(outcomes: [AuthRestoreOutcome]) {
        self.outcomes = outcomes
    }

    func restore() -> AuthRestoreOutcome {
        calls += 1
        guard !outcomes.isEmpty else {
            return .terminalNoSession
        }
        return outcomes.removeFirst()
    }

    func invocationCount() -> Int {
        calls
    }
}

private actor BootstrapStepRecorder {
    private(set) var steps: [String] = []

    func record(_ step: String) {
        steps.append(step)
    }
}

private actor BackgroundPersistencePreparationScript {
    private var outcomes: [Bool]
    private var calls = 0

    init(outcomes: [Bool]) {
        self.outcomes = outcomes
    }

    func prepare() -> Bool {
        calls += 1
        guard !outcomes.isEmpty else {
            return false
        }
        return outcomes.removeFirst()
    }

    func invocationCount() -> Int {
        calls
    }
}

private final class BackgroundTaskSchedulerSpy: BackgroundTaskScheduling {
    var onAppRefresh: ((BGAppRefreshTask) -> Void)?
    var onProcessing: ((BGProcessingTask) -> Void)?

    private(set) var retryBackoffs: [TimeInterval] = []
    private(set) var registrationCount = 0
    private(set) var appRefreshScheduleCount = 0
    private(set) var processingScheduleCount = 0
    private(set) var cancelPendingTaskRequestsCount = 0
    var processingTaskPending = false
    var appRefreshTaskPending = false

    func registerBackgroundTasks() { registrationCount += 1 }

    // Submits mirror the real scheduler's read-your-write coupling: a
    // synchronous `BGTaskScheduler.submit` is immediately visible to a
    // subsequent `getPendingTaskRequests`, so the guarded arms are idempotent
    // across sequential calls in production — the spy must not model the
    // pending state as absent or a double-submit regression would look normal
    // here while production submits once.
    func scheduleAppRefresh() {
        appRefreshScheduleCount += 1
        appRefreshTaskPending = true
    }

    func scheduleProcessingTask() {
        processingScheduleCount += 1
        processingTaskPending = true
    }

    /// Runs inside the arm's suspension points, letting tests mutate state
    /// (e.g. drop the auth gate) exactly where a concurrent sign-out could.
    var onPendingCheck: (@Sendable () async -> Void)?

    func isProcessingTaskPending() async -> Bool {
        await onPendingCheck?()
        return processingTaskPending
    }

    func isAppRefreshTaskPending() async -> Bool {
        await onPendingCheck?()
        return appRefreshTaskPending
    }

    func cancelPendingTaskRequests() {
        cancelPendingTaskRequestsCount += 1
        appRefreshTaskPending = false
        processingTaskPending = false
    }

    func scheduleRetryAfterBackoff(_ backoff: TimeInterval) {
        retryBackoffs.append(backoff)
        // Backoff retries submit the refresh identifier.
        appRefreshTaskPending = true
    }
}

private final class BackgroundTaskCompletionProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var storedOutcomes: [Bool] = []

    var outcomes: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return storedOutcomes
    }

    func record(_ outcome: Bool) {
        lock.lock()
        storedOutcomes.append(outcome)
        lock.unlock()
    }
}

private final class BackgroundTaskExpirationHandlerProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (() -> Void)?

    func install(_ handler: @escaping () -> Void) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    func fire() {
        lock.lock()
        let handler = self.handler
        lock.unlock()
        handler?()
    }
}

private final class BackgroundPendingRequestsCallbackProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var callback: (([BGTaskRequest]) -> Void)?

    var hasCallback: Bool {
        lock.lock()
        defer { lock.unlock() }
        return callback != nil
    }

    func install(_ callback: @escaping ([BGTaskRequest]) -> Void) {
        lock.lock()
        self.callback = callback
        lock.unlock()
    }

    func fire(requests: [BGTaskRequest]) {
        lock.lock()
        let callback = self.callback
        self.callback = nil
        lock.unlock()
        callback?(requests)
    }
}

/// MainActor-isolated mutable authentication gate: tests flip it at a precise
/// suspension point inside the arm (via the scheduler spy's `onPendingCheck`
/// hook) to model a sign-out landing while the arm is suspended. All access —
/// the manager's `@MainActor` gate closure and the hook's flip — goes through
/// the MainActor, so reads and writes cannot race.
@MainActor
private final class AuthGateBox {
    var value: Bool
    /// Nonisolated so nonisolated async test bodies can construct the box;
    /// a nonisolated init may initialize isolated stored properties directly.
    nonisolated init(value: Bool) { self.value = value }
}

@MainActor
private final class AuthCancellationCheckBox {
    private let cancelOnCheck: Int
    private var checkCount = 0
    var cancel: @MainActor () -> Void = {}

    nonisolated init(cancelOnCheck: Int) {
        self.cancelOnCheck = cancelOnCheck
    }

    func check() -> Bool {
        checkCount += 1
        if checkCount == cancelOnCheck {
            cancel()
        }
        return true
    }
}

/// Records the background-execution assertion pairing around
/// `armBackgroundTasksForSceneBackground()`. Counters are mutated on the
/// MainActor (begin in the arm method, end in its MainActor-inherited Task)
/// and only polled read-only by tests.
private final class SceneBackgroundAssertionSpy {
    private(set) var beginCount = 0
    private(set) var endCount = 0
    private(set) var endInvocationCount = 0
    var shouldGrant = true
    private var isActive = false
    private var onExpiration: (@MainActor @Sendable () -> Void)?

    @MainActor
    func begin(onExpiration: @escaping @MainActor @Sendable () -> Void) {
        guard !isActive else { return }
        beginCount += 1
        guard shouldGrant else {
            onExpiration()
            return
        }
        isActive = true
        self.onExpiration = onExpiration
    }

    @MainActor
    func end() {
        endInvocationCount += 1
        guard isActive else { return }
        isActive = false
        onExpiration = nil
        endCount += 1
    }

    @MainActor
    func expire() {
        guard isActive else { return }
        onExpiration?()
        end()
    }
}

private final class BackgroundPendingCheckCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}
/// What the journal held when the task was reported. `@unchecked Sendable`: `lock`
/// guards both fields.
private final class BackgroundJournalSnapshotProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var storedEntries: [BackgroundRunJournal.Entry] = []
    private var storedReported: Bool?

    var entries: [BackgroundRunJournal.Entry] { lock.withLock { storedEntries } }
    var reported: Bool? { lock.withLock { storedReported } }

    func record(_ entries: [BackgroundRunJournal.Entry], reported: Bool) {
        lock.withLock {
            storedEntries = entries
            storedReported = reported
        }
    }
}


/// The expiry reports a runner was handed. The lock guards `stored`.
final class ExpiryReports: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []

    func append(_ report: String) {
        lock.lock()
        stored.append(report)
        lock.unlock()
    }

    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}
#endif
