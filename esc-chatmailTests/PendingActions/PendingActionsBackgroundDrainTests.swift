import XCTest
import CoreData
@testable import esc_chatmail

/// A background task's drain of the pending-action queue
/// (`PendingActionsManager.drainForBackgroundTask(limit:)`; architecture review 2026-11,
/// background-energy#3 step 2; Kevin, 2026-11-30). Fixtures go through a main-queue context,
/// as in `PendingActionsManagerTests`; the manager works on contexts of its own stack.
@MainActor
final class PendingActionsBackgroundDrainTests: XCTestCase {
    private var testStack: TestCoreDataStack!
    private var context: NSManagedObjectContext!
    private var coordinator: SyncRunCoordinator!
    private var monitor: StartCountingNetworkMonitor!

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
        testStack = TestCoreDataStack()
        context = testStack.makeMainQueueViewContext()
        coordinator = SyncRunCoordinator()
        monitor = StartCountingNetworkMonitor()
    }

    override func tearDown() {
        StubURLProtocol.reset()
        monitor = nil
        coordinator = nil
        context = nil
        testStack = nil
        super.tearDown()
    }

    /// It sends the oldest actions first, at most `limit` of them, and never starts the
    /// network monitor or the recovery task a scheduled run's first use starts
    /// (`ensureInitialized`), which would take the run the background sync needs.
    ///
    /// Revert-check: dropping the `guard attempted < limit` from
    /// `PendingActionsManager.performBackgroundDrainRun` fails the first half; calling
    /// `ensureInitialized()` at the top of `drainForBackgroundTask` fails the monitor check.
    func testDrain_sendsTheOldestUpToTheLimit_andStartsNoMonitor() async throws {
        let executor = DrainRecordingExecutor()
        let manager = makeManager(executor: executor)
        for (index, id) in ["first", "second", "third"].enumerated() {
            _ = PendingActionBuilder().markAsRead().forMessage(id).pending().createdMinutesAgo(3 - index).build(in: context)
        }
        try context.save()

        let limited = await manager.drainForBackgroundTask(limit: 2, timeLimit: .seconds(60))

        XCTAssertEqual(limited, .ran(attempted: 2, stop: .limitReached))
        XCTAssertEqual(executor.executedMessageIds, ["first", "second"])
        XCTAssertEqual(monitor.startCount, 0)
        let rest = await manager.drainForBackgroundTask(limit: 2, timeLimit: .seconds(60))
        XCTAssertEqual(rest, .ran(attempted: 1, stop: nil))
        XCTAssertEqual(executor.executedMessageIds, ["first", "second", "third"])
        let boundaryIsFree = await coordinator.beginRun(kind: .pendingActions)
        XCTAssertNotNil(boundaryIsFree, "The drain ended its run")
    }

    /// A retryable failure puts the action back with its budget untouched and ends the drain,
    /// arming no wait: the next drain sends it again.
    ///
    /// Revert-check: `transientFailureSpendsBudget: true` in
    /// `PendingActionsManager.performBackgroundDrainRun` fails this: the row's retry count
    /// moves.
    func testDrain_transientFailure_spendsNothing_andArmsNoWait() async throws {
        let executor = DrainRecordingExecutor(failures: ["head": APIError.serverError(503)])
        let manager = makeManager(executor: executor)
        _ = PendingActionBuilder().markAsRead().forMessage("head").pending().createdMinutesAgo(2).build(in: context)
        _ = PendingActionBuilder().markAsUnread().forMessage("behind").pending().createdMinutesAgo(1).build(in: context)
        try context.save()

        let outcome = await manager.drainForBackgroundTask(limit: 10, timeLimit: .seconds(60))

        XCTAssertEqual(outcome, .ran(attempted: 1, stop: .transientFailure))
        XCTAssertEqual(executor.executedMessageIds, ["head"], "Oldest first: the row behind waits")
        let head = try fetchAction(messageId: "head")
        XCTAssertEqual(head.retryCountValue, 0)
        XCTAssertEqual(head.value(forKey: "status") as? String, "pending")

        executor.failures = [:]
        let again = await manager.drainForBackgroundTask(limit: 10, timeLimit: .seconds(60))
        XCTAssertEqual(again, .ran(attempted: 2, stop: nil), "No wait was armed")
    }

    /// A refusal that is not retryable abandons the action, as in any run, and the drain goes on.
    func testDrain_nonRetryableRefusal_abandonsAndGoesOn() async throws {
        let executor = DrainRecordingExecutor(failures: ["gone": APIError.notFound("gone")])
        let manager = makeManager(executor: executor)
        _ = PendingActionBuilder().markAsRead().forMessage("gone").pending().createdMinutesAgo(2).build(in: context)
        _ = PendingActionBuilder().markAsRead().forMessage("next").pending().createdMinutesAgo(1).build(in: context)
        try context.save()

        let outcome = await manager.drainForBackgroundTask(limit: 10, timeLimit: .seconds(60))

        XCTAssertEqual(outcome, .ran(attempted: 2, stop: nil))
        XCTAssertEqual(try fetchAction(messageId: "gone").value(forKey: "status") as? String, "abandoned")
    }

    /// An account-scoped failure puts the action back untouched and ends the drain, arming no
    /// retry and no park: the next drain, its credentials good again, sends it.
    func testDrain_accountScopedFailure_putsBack_andArmsNothing() async throws {
        let executor = DrainRecordingExecutor(failures: ["head": APIError.credentialsRevoked])
        let manager = makeManager(executor: executor)
        _ = PendingActionBuilder().markAsRead().forMessage("head").pending().build(in: context)
        try context.save()

        let outcome = await manager.drainForBackgroundTask(limit: 10, timeLimit: .seconds(60))

        XCTAssertEqual(outcome, .ran(attempted: 1, stop: .accountUnavailable))
        XCTAssertEqual(try fetchAction(messageId: "head").retryCountValue, 0)
        executor.failures = [:]
        let again = await manager.drainForBackgroundTask(limit: 10, timeLimit: .seconds(60))
        XCTAssertEqual(again, .ran(attempted: 1, stop: nil))
    }

    /// The gates a scheduled run observes hold the drain too: here the credential park a
    /// scheduled run's revoked credentials set.
    ///
    /// Revert-check: dropping the `isWaitingForCredentialRecovery` line from
    /// `closedProcessingGate`, or the drain's guard on it, fails this.
    func testDrain_whileTheQueueIsParked_sendsNothing() async throws {
        let executor = DrainRecordingExecutor(failures: ["head": APIError.credentialsRevoked])
        let manager = makeManager(executor: executor)
        _ = PendingActionBuilder().markAsRead().forMessage("head").pending().build(in: context)
        try context.save()
        await manager.processAllPendingActions()
        XCTAssertEqual(executor.executedMessageIds, ["head"], "Positive control: the scheduled run parked")
        executor.failures = [:]

        let outcome = await manager.drainForBackgroundTask(limit: 10, timeLimit: .seconds(60))

        XCTAssertEqual(outcome, .gated)
        XCTAssertEqual(executor.executedMessageIds, ["head"])
    }

    /// Offline, nothing is sent: a request would wait for connectivity for the read session's
    /// whole timeout. With the run boundary held, nothing is waited for.
    ///
    /// Revert-check: dropping `guard syncPathIsUsable()` fails the first half.
    ///
    /// HONEST SCOPE: the second half pins the busy answer; a drain that waited for the
    /// boundary instead would hang here rather than fail.
    func testDrain_offlineOrBoundaryHeld_sendsNothing_andWaitsForNothing() async throws {
        let executor = DrainRecordingExecutor()
        _ = PendingActionBuilder().markAsRead().forMessage("head").pending().build(in: context)
        try context.save()

        let offline = await makeManager(executor: executor, pathIsUsable: false).drainForBackgroundTask(limit: 10, timeLimit: .seconds(60))
        XCTAssertEqual(offline, .offline)

        let maybeHeld = await coordinator.beginRun(kind: .foregroundIncremental)
        let held = try XCTUnwrap(maybeHeld)
        let busy = await makeManager(executor: executor).drainForBackgroundTask(limit: 10, timeLimit: .seconds(60))
        XCTAssertEqual(busy, .boundaryBusy)
        await coordinator.endRun(held)
        XCTAssertEqual(executor.executedMessageIds, [])
    }

    /// The task's expiry cancels the request in flight: the action goes back untouched, the run
    /// is ended, and the drain answers at once.
    ///
    /// Revert-check: dropping the `onCancel` that cancels the run's task in
    /// `drainForBackgroundTask` fails this: the request never ends.
    func testDrain_cancelledMidRequest_putsTheActionBack_andEndsTheRun() async throws {
        let executor = DrainRecordingExecutor(suspendsUntilCancelled: ["head"])
        let manager = makeManager(executor: executor)
        _ = PendingActionBuilder().markAsRead().forMessage("head").pending().build(in: context)
        try context.save()

        let answer = DrainAnswer()
        let drain = Task {
            let outcome = await manager.drainForBackgroundTask(limit: 10, timeLimit: .seconds(60))
            await MainActor.run { answer.outcome = outcome }
        }
        try await waitUntil { executor.executedMessageIds == ["head"] }
        drain.cancel()
        // Bounded, so a drain that never ends its request fails here instead of hanging.
        try await waitUntil { answer.outcome != nil }

        XCTAssertEqual(answer.outcome, .ran(attempted: 1, stop: .cancelled))
        let head = try fetchAction(messageId: "head")
        XCTAssertEqual(head.retryCountValue, 0)
        XCTAssertEqual(head.value(forKey: "status") as? String, "pending")
        let boundaryIsFree = await coordinator.beginRun(kind: .pendingActions)
        XCTAssertNotNil(boundaryIsFree)
    }

    // MARK: - One attempt and a time limit (background-energy#3 review, P2)

    /// Each request of the drain makes one attempt on the real client: a 429's Retry-After and
    /// a 5xx's backoff are not slept inside it, and the action goes back untouched. Through
    /// the real `GmailAPIClient` (`StubURLProtocol`), as retry behaviour is tested here.
    ///
    /// Revert-check: dropping `GmailRequestAttemptLimit.$current.withValue(1)` around the
    /// drain's run in `PendingActionsManager.drainForBackgroundTask` fails this: the client
    /// sleeps the 45 s (on its clock) and sends again, and the 503 costs three requests and
    /// two sleeps.
    func testDrain_onTheRealClient_makesOneAttempt_andSleepsNothing() async throws {
        let clock = FakeSyncClock()
        let client = GmailAPIClient(
            tokenManager: MockTokenManager(),
            session: StubURLProtocol.makeSession(),
            retryClock: clock,
            retryJitter: .none
        )
        let manager = makeManager(executor: GmailActionExecutor(apiClientProvider: { client }))
        _ = PendingActionBuilder().markAsRead().forMessage("m1").pending().build(in: context)
        try context.save()

        StubURLProtocol.script = [
            .dataWithHeaders(429, Data(), ["Retry-After": "45"]),
            .data(200, Data(#"{"id":"m1","threadId":"t1"}"#.utf8))
        ]
        let limited = await manager.drainForBackgroundTask(limit: 10, timeLimit: .seconds(60))
        XCTAssertEqual(limited, .ran(attempted: 1, stop: .transientFailure))
        XCTAssertEqual(StubURLProtocol.requestCount, 1)
        XCTAssertEqual(clock.sleeps, [])
        XCTAssertEqual(try fetchAction(messageId: "m1").retryCountValue, 0)

        StubURLProtocol.reset()
        StubURLProtocol.script = [.status(503)]
        let failing = await manager.drainForBackgroundTask(limit: 10, timeLimit: .seconds(60))
        XCTAssertEqual(failing, .ran(attempted: 1, stop: .transientFailure))
        XCTAssertEqual(StubURLProtocol.requestCount, 1)
        XCTAssertEqual(clock.sleeps, [])
    }

    /// The time limit is asked before each action: here every request answers on the real
    /// client but takes 9 s of the drain's clock, so the second action is left for later.
    ///
    /// Revert-check: dropping `guard monotonicNow() < deadline` from
    /// `PendingActionsManager.performBackgroundDrainRun` fails this.
    func testDrain_onTheRealClient_stopsAtItsTimeLimit_betweenActions() async throws {
        let drainClock = DrainClock()
        StubURLProtocol.responder = { request in
            drainClock.advance(by: .seconds(9))
            return .data(200, Data(#"{"id":"x","threadId":"t"}"#.utf8))
        }
        let client = GmailAPIClient(
            tokenManager: MockTokenManager(),
            session: StubURLProtocol.makeSession(),
            retryClock: FakeSyncClock(),
            retryJitter: .none
        )
        let manager = makeManager(
            executor: GmailActionExecutor(apiClientProvider: { client }),
            monotonicNow: { drainClock.now }
        )
        _ = PendingActionBuilder().markAsRead().forMessage("first").pending().createdMinutesAgo(2).build(in: context)
        _ = PendingActionBuilder().markAsRead().forMessage("second").pending().createdMinutesAgo(1).build(in: context)
        try context.save()

        let outcome = await manager.drainForBackgroundTask(limit: 10, timeLimit: .seconds(8))

        XCTAssertEqual(outcome, .ran(attempted: 1, stop: .deadlineReached))
        XCTAssertEqual(StubURLProtocol.requestCount, 1)
        XCTAssertEqual(try fetchAction(messageId: "second").value(forKey: "status") as? String, "pending")
    }

    /// The time limit ends a request in flight too: the action goes back untouched and the
    /// drain says why.
    ///
    /// Revert-check: dropping the `deadlineTimer` that cancels the run's task in
    /// `drainForBackgroundTask` fails this (bounded: the request never ends).
    func testDrain_timeLimit_endsARequestInFlight() async throws {
        let executor = DrainRecordingExecutor(suspendsUntilCancelled: ["head"])
        let manager = makeManager(executor: executor)
        _ = PendingActionBuilder().markAsRead().forMessage("head").pending().build(in: context)
        try context.save()

        let answer = DrainAnswer()
        Task {
            let outcome = await manager.drainForBackgroundTask(limit: 10, timeLimit: .milliseconds(200))
            await MainActor.run { answer.outcome = outcome }
        }
        try await waitUntil { answer.outcome != nil }

        XCTAssertEqual(answer.outcome, .ran(attempted: 1, stop: .deadlineReached))
        let head = try fetchAction(messageId: "head")
        XCTAssertEqual(head.retryCountValue, 0)
        XCTAssertEqual(head.value(forKey: "status") as? String, "pending")
    }

    /// A run the queue schedules for itself from inside a limited scope (here an enqueue awaited
    /// under the drain's one-attempt limit) is the foreground's, with the client's full
    /// retries: an unstructured task inherits its creator's task-locals.
    ///
    /// Revert-check: dropping both `withoutAttemptLimit` wraps on the scheduled path (around
    /// `pendingProcessTask`'s task in `scheduleProcessing` and the run's task in
    /// `acquirePendingActionRunTask`) fails this: the run makes one request.
    ///
    /// HONEST SCOPE: either wrap alone covers the other here, and the retry timers' and the
    /// first use's wraps are pinned by no test.
    func testRunScheduledInsideALimitedScope_keepsTheClientsFullRetries() async throws {
        StubURLProtocol.script = [.status(503)]
        let client = GmailAPIClient(
            tokenManager: MockTokenManager(),
            session: StubURLProtocol.makeSession(),
            retryClock: FakeSyncClock(),
            retryJitter: .none
        )
        let manager = makeManager(executor: GmailActionExecutor(apiClientProvider: { client }))

        await GmailRequestAttemptLimit.$current.withValue(1) {
            _ = await manager.queueStagedAction(type: .markRead, messageId: "m1")
        }
        await manager.waitUntilScheduledProcessingIsIdle()

        XCTAssertEqual(StubURLProtocol.requestCount, 3)
    }

    // MARK: - The review's P3s

    /// A head a killed process left `processing` seconds ago is sent again first, then the
    /// rows behind it: passing it, a later mark-unread reached Gmail before the earlier
    /// mark-read was sent again. Both runs recover it the same way; the scheduled run's case is
    /// `PendingActionInterruptedHeadTests`.
    ///
    /// Revert-check: an age test back in `PendingActionsManager.stuckProcessingPredicate`
    /// fails this: the drain's head check stops at the row and sends nothing.
    func testDrain_sendsAnInterruptedHeadFirst_thenTheRowsBehind() async throws {
        let executor = DrainRecordingExecutor()
        let manager = makeManager(executor: executor)
        _ = PendingActionBuilder().markAsRead().forMessage("killed-mid-send")
            .withStatus("processing").withLastAttempt(Date().addingTimeInterval(-5)).createdMinutesAgo(2).build(in: context)
        _ = PendingActionBuilder().markAsUnread().forMessage("behind").pending().createdMinutesAgo(1).build(in: context)
        try context.save()

        let outcome = await manager.drainForBackgroundTask(limit: 10, timeLimit: .seconds(60))

        XCTAssertEqual(outcome, .ran(attempted: 2, stop: nil))
        XCTAssertEqual(executor.executedMessageIds, ["killed-mid-send", "behind"])
    }

    /// A recovery whose save fails leaves the interrupted row the head: the drain sends nothing
    /// and says why, arming nothing.
    ///
    /// Revert-check: dropping both the drain's `if case .failed = await
    /// recoverStuckProcessingActions(within:)` and the `processing` clause of `fetchDrainHead`'s
    /// predicate fails this: the drain sends the mark-unread behind.
    ///
    /// HONEST SCOPE: either alone covers the other here, which is the point of the second
    /// guard; the head check alone is reached by no other test.
    func testDrain_whoseRecoveryFails_sendsNothing() async throws {
        let executor = DrainRecordingExecutor()
        var hooks = PendingActionLifecycleHooks()
        hooks.processingRecoveryWillSave = { throw DrainRecoverySaveRefused() }
        let manager = makeManager(executor: executor, hooks: hooks)
        _ = PendingActionBuilder().markAsRead().forMessage("killed-mid-send")
            .withStatus("processing").withLastAttempt(Date().addingTimeInterval(-5)).createdMinutesAgo(2).build(in: context)
        _ = PendingActionBuilder().markAsUnread().forMessage("behind").pending().createdMinutesAgo(1).build(in: context)
        try context.save()

        let outcome = await manager.drainForBackgroundTask(limit: 10, timeLimit: .seconds(60))

        XCTAssertEqual(outcome, .ran(attempted: 0, stop: .unfinishedAction))
        XCTAssertEqual(executor.executedMessageIds, [])
    }

    /// A drain reads the transient wait without retiring it: an expired timer whose sleep has
    /// not returned (the device slept) still resumes the queue when it does, after a drain that
    /// found the boundary busy.
    ///
    /// Revert-check: `retiringAnExpiredTransientWait: true` in `drainForBackgroundTask`'s call of
    /// `closedProcessingGate` (so `transientRetryGateIsClosed()` in place of
    /// `transientRetryWaitIsPending()`) fails this: the timer's wake-up is lost.
    func testDrain_leavesAnExpiredTransientTimer_toResumeTheQueue() async throws {
        let executor = DrainRecordingExecutor(failures: ["head": APIError.serverError(503)])
        let gate = DrainTestGate()
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            actionExecutor: executor,
            networkMonitor: monitor,
            syncPathIsUsable: { true },
            syncRunCoordinator: coordinator,
            transientRetryBaseDelay: 0.05,
            transientRetryMaximumDelay: 0.05,
            transientRetrySleeper: { _ in
                // A sleep that did not advance while the device slept, then returns.
                await gate.wait()
                return true
            }
        )
        _ = PendingActionBuilder().markAsRead().forMessage("head").pending().build(in: context)
        try context.save()
        await manager.processAllPendingActions()
        XCTAssertEqual(executor.executedMessageIds, ["head"], "Positive control: the scheduled run armed the wait")
        executor.failures = [:]
        try await Task.sleep(nanoseconds: 200_000_000) // past the wait's deadline

        let maybeHeld = await coordinator.beginRun(kind: .foregroundIncremental)
        let held = try XCTUnwrap(maybeHeld)
        let outcome = await manager.drainForBackgroundTask(limit: 10, timeLimit: .seconds(60))
        await coordinator.endRun(held)
        XCTAssertEqual(outcome, .boundaryBusy)
        await gate.open()

        try await waitUntil { executor.executedMessageIds == ["head", "head"] }
    }

    // MARK: - Helpers

    private func makeManager(
        executor: ActionExecutorProtocol,
        pathIsUsable: Bool = true,
        monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        hooks: PendingActionLifecycleHooks = PendingActionLifecycleHooks()
    ) -> PendingActionsManager {
        PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            actionExecutor: executor,
            networkMonitor: monitor,
            syncPathIsUsable: { pathIsUsable },
            monotonicNow: monotonicNow,
            syncRunCoordinator: coordinator,
            lifecycleHooks: hooks,
            // A scheduled run's waits never end in these tests.
            authenticationRetrySleeper: { _ in await Task.sleepUnlessCancelled(nanoseconds: .max) },
            quotaRetrySleeper: { _ in await Task.sleepUnlessCancelled(nanoseconds: .max) },
            transientRetrySleeper: { _ in await Task.sleepUnlessCancelled(nanoseconds: .max) }
        )
    }

    private func fetchAction(messageId: String) throws -> PendingAction {
        context.refreshAllObjects()
        let request = PendingAction.fetchRequest()
        request.predicate = NSPredicate(format: "messageId == %@", messageId)
        return try XCTUnwrap(context.fetch(request).first)
    }

    private func waitUntil(
        timeout: TimeInterval = 5,
        pollIntervalNanoseconds: UInt64 = 10_000_000,
        _ condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for condition")
                return
            }
            try await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
    }
}

/// Records each execution's message ID, throws the error set for a message, and holds a
/// listed message's request until its task is cancelled. `lock` guards every mutable property.
private final class DrainRecordingExecutor: ActionExecutorProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var _executedMessageIds: [String] = []
    private var _failures: [String: Error]
    private let suspendsUntilCancelled: Set<String>

    init(failures: [String: Error] = [:], suspendsUntilCancelled: Set<String> = []) {
        _failures = failures
        self.suspendsUntilCancelled = suspendsUntilCancelled
    }

    var executedMessageIds: [String] {
        lock.withLock { _executedMessageIds }
    }

    var failures: [String: Error] {
        get { lock.withLock { _failures } }
        set { lock.withLock { _failures = newValue } }
    }

    func execute(
        type: PendingAction.ActionType,
        messageId: String?,
        sourceConversationId: UUID?,
        payload: PendingActionPayload?
    ) async throws {
        let id = messageId ?? ""
        let failure = lock.withLock { () -> Error? in
            _executedMessageIds.append(id)
            return _failures[id]
        }
        if suspendsUntilCancelled.contains(id) {
            _ = await Task.sleepUnlessCancelled(nanoseconds: .max)
            throw CancellationError()
        }
        if let failure { throw failure }
    }
}

/// The drain's clock, moved by the stub's responder. `lock` guards `_now`.
private final class DrainClock: @unchecked Sendable {
    private let lock = NSLock()
    private var _now = ContinuousClock.now
    var now: ContinuousClock.Instant { lock.withLock { _now } }
    func advance(by duration: Duration) { lock.withLock { _now += duration } }
}

/// A gate a test opens once.
private actor DrainTestGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

private struct DrainRecoverySaveRefused: Error {}

/// What a drain run in a task of its own answered.
@MainActor
private final class DrainAnswer {
    var outcome: BackgroundPendingActionDrainOutcome?
}

/// Always connected; counts `start()`, which only a scheduled run's first use makes.
private final class StartCountingNetworkMonitor: NetworkMonitorProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var _startCount = 0
    var isConnected: Bool { true }
    var onConnectivityChange: ((Bool) -> Void)?
    var startCount: Int { lock.withLock { _startCount } }
    func start() { lock.withLock { _startCount += 1 } }
    func stop() {}
}
