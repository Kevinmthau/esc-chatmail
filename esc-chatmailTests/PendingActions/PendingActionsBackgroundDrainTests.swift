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
        testStack = TestCoreDataStack()
        context = testStack.makeMainQueueViewContext()
        coordinator = SyncRunCoordinator()
        monitor = StartCountingNetworkMonitor()
    }

    override func tearDown() {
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

        let limited = await manager.drainForBackgroundTask(limit: 2)

        XCTAssertEqual(limited, .ran(attempted: 2, stop: .limitReached))
        XCTAssertEqual(executor.executedMessageIds, ["first", "second"])
        XCTAssertEqual(monitor.startCount, 0)
        let rest = await manager.drainForBackgroundTask(limit: 2)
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

        let outcome = await manager.drainForBackgroundTask(limit: 10)

        XCTAssertEqual(outcome, .ran(attempted: 1, stop: .transientFailure))
        XCTAssertEqual(executor.executedMessageIds, ["head"], "Oldest first: the row behind waits")
        let head = try fetchAction(messageId: "head")
        XCTAssertEqual(head.retryCountValue, 0)
        XCTAssertEqual(head.value(forKey: "status") as? String, "pending")

        executor.failures = [:]
        let again = await manager.drainForBackgroundTask(limit: 10)
        XCTAssertEqual(again, .ran(attempted: 2, stop: nil), "No wait was armed")
    }

    /// A refusal that is not retryable abandons the action, as in any run, and the drain goes on.
    func testDrain_nonRetryableRefusal_abandonsAndGoesOn() async throws {
        let executor = DrainRecordingExecutor(failures: ["gone": APIError.notFound("gone")])
        let manager = makeManager(executor: executor)
        _ = PendingActionBuilder().markAsRead().forMessage("gone").pending().createdMinutesAgo(2).build(in: context)
        _ = PendingActionBuilder().markAsRead().forMessage("next").pending().createdMinutesAgo(1).build(in: context)
        try context.save()

        let outcome = await manager.drainForBackgroundTask(limit: 10)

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

        let outcome = await manager.drainForBackgroundTask(limit: 10)

        XCTAssertEqual(outcome, .ran(attempted: 1, stop: .accountUnavailable))
        XCTAssertEqual(try fetchAction(messageId: "head").retryCountValue, 0)
        executor.failures = [:]
        let again = await manager.drainForBackgroundTask(limit: 10)
        XCTAssertEqual(again, .ran(attempted: 1, stop: nil))
    }

    /// The gates a scheduled run observes hold the drain too: here the credential park a
    /// scheduled run's revoked credentials set.
    ///
    /// Revert-check: dropping `!isWaitingForCredentialRecovery` from the drain's guard fails
    /// this.
    func testDrain_whileTheQueueIsParked_sendsNothing() async throws {
        let executor = DrainRecordingExecutor(failures: ["head": APIError.credentialsRevoked])
        let manager = makeManager(executor: executor)
        _ = PendingActionBuilder().markAsRead().forMessage("head").pending().build(in: context)
        try context.save()
        await manager.processAllPendingActions()
        XCTAssertEqual(executor.executedMessageIds, ["head"], "Positive control: the scheduled run parked")
        executor.failures = [:]

        let outcome = await manager.drainForBackgroundTask(limit: 10)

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

        let offline = await makeManager(executor: executor, pathIsUsable: false).drainForBackgroundTask(limit: 10)
        XCTAssertEqual(offline, .offline)

        let maybeHeld = await coordinator.beginRun(kind: .foregroundIncremental)
        let held = try XCTUnwrap(maybeHeld)
        let busy = await makeManager(executor: executor).drainForBackgroundTask(limit: 10)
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
            let outcome = await manager.drainForBackgroundTask(limit: 10)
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

    // MARK: - Helpers

    private func makeManager(
        executor: DrainRecordingExecutor,
        pathIsUsable: Bool = true
    ) -> PendingActionsManager {
        PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            actionExecutor: executor,
            networkMonitor: monitor,
            syncPathIsUsable: { pathIsUsable },
            syncRunCoordinator: coordinator,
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
