import XCTest
@testable import esc_chatmail

/// The engine's wait after a run Gmail limited (`SyncRateLimitBackoff`, architecture review
/// 2026-11, sync-engine#3, step 3), through real runs: an empty store's run falls back to the
/// initial sync, whose first request is `getProfile`, and the mock fails it with the error each
/// test names.
///
/// HONEST SCOPE: a run that finishes with its fetches rate limited cannot be driven through
/// the engine here (a successful incremental run needs `AuthSession`'s account). That arm is
/// pinned through `recordRateLimitOutcome(_:)`, and the evidence it reads in
/// `IncrementalSyncCursorTests` and `MessageFetcherTests`.
@MainActor
final class SyncEngineRateLimitBackoffTests: XCTestCase {
    private static let cleanupKey = "hasDoneDuplicateCleanupV1"

    private var testStack: TestCoreDataStack!
    private var apiClient: MockGmailAPIClient!
    private var clock: FakeSyncClock!
    private var previousCleanupFlag: Any?

    override func setUp() async throws {
        try await super.setUp()
        testStack = TestCoreDataStack()
        apiClient = MockGmailAPIClient()
        clock = FakeSyncClock()
        // The one-time duplicate cleanup reads and writes the standard defaults; marked
        // done, it is skipped, and put back after.
        previousCleanupFlag = UserDefaults.standard.object(forKey: Self.cleanupKey)
        UserDefaults.standard.set(true, forKey: Self.cleanupKey)
    }

    override func tearDown() async throws {
        if let previousCleanupFlag {
            UserDefaults.standard.set(previousCleanupFlag, forKey: Self.cleanupKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.cleanupKey)
        }
        previousCleanupFlag = nil
        clock = nil
        apiClient = nil
        testStack = nil
        try await super.tearDown()
    }

    /// A run Gmail refused for quota opens the wait: until it is over no run starts, in the
    /// foreground or a background task, and no request is made.
    ///
    /// Revert-check: the `rateLimitAdmission()` switch in `SyncEngine.prepareIncrementalSync`
    /// (both later runs start, and `getProfile` is asked again).
    func testQuotaRefusedRun_refusesTheNextRunsUntilTheWaitIsOver() async throws {
        let coordinator = SyncRunCoordinator()
        let engine = makeEngine(coordinator: coordinator)
        try await runToFailure(engine, coordinator: coordinator, with: APIError.quotaExhausted("dailyLimitExceeded"))
        XCTAssertEqual(apiClient.getProfileCallCount, 1)

        let foreground = await engine.triggerIncrementalSyncIfPossible(completion: { _ in
            XCTFail("A refused run must not complete")
            return false
        })
        let background = await engine.performIncrementalSyncForBackground(budget: .appRefresh)

        guard case .skippedRateLimitBackoff = foreground else {
            return XCTFail("Expected the run to be refused, got \(foreground)")
        }
        XCTAssertEqual(background, .deferredForRateLimit)
        XCTAssertEqual(apiClient.getProfileCallCount, 1, "No request may follow a refusal")

        clock.advance(by: SyncRateLimitBackoff.initialDelay)
        apiClient.getProfileError = APIError.timeout
        let afterTheWait = await engine.triggerIncrementalSyncIfPossible(completion: { _ in false })
        guard case .started = afterTheWait else {
            return XCTFail("Once the wait is over a run starts, got \(afterTheWait)")
        }
        let ended = await waitUntil { await !coordinator.isRunning() }
        XCTAssertTrue(ended)
    }

    /// A run whose request Gmail refused for a rate limit, after the client's own retries,
    /// opens the wait too. Its Retry-After is the longest the client hands on
    /// (`NetworkConfig.maxRetryAfterSeconds`), which is no longer than the first wait: the
    /// Retry-After floor moves no wait today and is a guard for a later change of that cap.
    ///
    /// Revert-check: the `SyncRateLimitBackoff.limit(namedBy:)` recording in
    /// `SyncEngine.runSyncTask`'s failure arm (the next run starts).
    func testRateLimitedRun_opensTheWait() async throws {
        let coordinator = SyncRunCoordinator()
        let engine = makeEngine(coordinator: coordinator)
        try await runToFailure(
            engine,
            coordinator: coordinator,
            with: APIError.rateLimited(retryAfter: NetworkConfig.maxRetryAfterSeconds)
        )
        XCTAssertLessThanOrEqual(NetworkConfig.maxRetryAfterSeconds, SyncRateLimitBackoff.initialDelay)

        clock.advance(by: SyncRateLimitBackoff.initialDelay - 1)
        let beforeTheWait = await engine.triggerIncrementalSyncIfPossible(completion: { _ in false })
        guard case .skippedRateLimitBackoff = beforeTheWait else {
            return XCTFail("Expected the run to be refused, got \(beforeTheWait)")
        }

        clock.advance(by: 1)
        XCTAssertTrue(engine.rateLimitBackoff.admitsRun(now: clock.now()))
    }

    /// A failure that names no limit proves nothing about one, and leaves no wait.
    ///
    /// Revert-check: `SyncRateLimitBackoff.limit(namedBy:)` answering a limit for every error
    /// (the second run is refused).
    func testTimedOutRun_opensNoWait() async throws {
        let coordinator = SyncRunCoordinator()
        let engine = makeEngine(coordinator: coordinator)
        try await runToFailure(engine, coordinator: coordinator, with: APIError.timeout)

        apiClient.getProfileError = APIError.timeout
        let next = await engine.triggerIncrementalSyncIfPossible(completion: { _ in false })

        guard case .started = next else {
            return XCTFail("Expected the run to start, got \(next)")
        }
        let ended = await waitUntil { await !coordinator.isRunning() }
        XCTAssertTrue(ended)
    }

    /// While another run holds the boundary the refusal is the boundary's own answer, so a
    /// request queued behind that run asks again once it ends; with the boundary idle it is
    /// never that answer, or `ForegroundSyncCoordinator.triggerSyncAfterCurrent`, which waits for
    /// an idle boundary and asks again, would ask without end.
    ///
    /// Revert-check: `SyncEngine.rateLimitAdmission` answering `.boundaryBusy` with the boundary
    /// idle (the coordinator then asks the engine thousands of times).
    func testRefusal_isInProgressOnlyWhileTheBoundaryIsHeld_andQueuedRequestsDoNotSpin() async throws {
        let coordinator = SyncRunCoordinator()
        let engine = makeEngine(coordinator: coordinator)
        try await runToFailure(engine, coordinator: coordinator, with: APIError.quotaExhausted("quotaExceeded"))

        let beganMaintenance = await coordinator.beginRun(kind: .maintenance)
        let maintenance = try XCTUnwrap(beganMaintenance)
        let whileHeld = await engine.triggerIncrementalSyncIfPossible(completion: { _ in false })
        guard case .alreadyInProgress = whileHeld else {
            return XCTFail("Expected the boundary's answer while a run is active, got \(whileHeld)")
        }

        let spy = CountingForegroundSync(engine: engine)
        let foreground = ForegroundSyncCoordinator(
            syncEngine: spy,
            authSession: SignedInSession(),
            networkPath: NetworkMonitorService(manualStatus: nil)
        )
        foreground.triggerSyncAfterCurrent(reason: "test", force: true)
        await coordinator.endRun(maintenance)

        let asked = await waitUntil { spy.requestCount >= 1 }
        XCTAssertTrue(asked)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(spy.requestCount, 1, "A refusal with the boundary idle ends the queued request")
        XCTAssertEqual(spy.lastResult, .skippedRateLimitBackoff)
        foreground.stop(reason: "test")
    }

    /// A pull-to-refresh during the wait is refused like every other run (Kevin, 2026-11-29: the
    /// wait has no bypass for the user's own request). It asks the engine once, sends nothing,
    /// leaves the wait as it was and returns, which is what ends the list's spinner.
    ///
    /// Revert-check: the coordinator's `.skippedRateLimitBackoff` arm in
    /// `ForegroundSyncCoordinator.requestSyncIfNeeded` answering `.alreadyInProgress` (the
    /// refresh waits for the idle boundary and asks the engine a second time).
    func testPullToRefresh_duringTheWait_isRefused_andAsksOnce() async throws {
        let coordinator = SyncRunCoordinator()
        let engine = makeEngine(coordinator: coordinator)
        try await runToFailure(engine, coordinator: coordinator, with: APIError.quotaExhausted("dailyLimitExceeded"))
        let waitBefore = engine.rateLimitBackoff

        let spy = CountingForegroundSync(engine: engine)
        let foreground = ForegroundSyncCoordinator(
            syncEngine: spy,
            authSession: SignedInSession(),
            networkPath: NetworkMonitorService(manualStatus: nil)
        )
        await foreground.performUserInitiatedSync(reason: "pullToRefresh")

        XCTAssertEqual(spy.requestCount, 1, "A refused pull-to-refresh asks once and returns")
        XCTAssertEqual(spy.lastResult, .skippedRateLimitBackoff)
        XCTAssertEqual(apiClient.getProfileCallCount, 1, "No request may follow a refusal")
        XCTAssertEqual(engine.rateLimitBackoff, waitBefore, "The user's request does not end the wait")
        XCTAssertFalse(engine.rateLimitBackoff.admitsRun(now: clock.now()))
        foreground.stop(reason: "test")
    }

    /// The previous account's limit is not the next account's.
    ///
    /// Revert-check: the reset in `SyncEngine.resetStorageStateForAccountTransition`.
    func testAccountTransition_endsTheWait() async throws {
        let coordinator = SyncRunCoordinator()
        let engine = makeEngine(coordinator: coordinator)
        try await runToFailure(engine, coordinator: coordinator, with: APIError.quotaExhausted("dailyLimitExceeded"))
        XCTAssertFalse(engine.rateLimitBackoff.admitsRun(now: clock.now()))

        engine.resetStorageStateForAccountTransition()

        XCTAssertTrue(engine.rateLimitBackoff.admitsRun(now: clock.now()))
        XCTAssertEqual(engine.rateLimitBackoff, SyncRateLimitBackoff())
    }

    /// A run whose slice's fetches ended rate limited waits; one whose fetches ended with none
    /// ends the wait, because the limit has lifted; and a run that fetched no slice (a history
    /// recovery, the initial-sync fallback) leaves it as it was.
    ///
    /// Revert-check: each arm of `SyncEngine.recordRateLimitOutcome`, the `.none` one made
    /// `recordUnlimitedRun()` (the wait ends after the recovery).
    func testFinishedRun_rateLimitedFetchesWait_unlimitedOnesEndIt_andOthersLeaveIt() {
        let engine = makeEngine(coordinator: SyncRunCoordinator())

        engine.recordRateLimitOutcome(.limited)
        XCTAssertFalse(engine.rateLimitBackoff.admitsRun(now: clock.now()))
        XCTAssertEqual(engine.rateLimitBackoff.consecutiveLimitedRuns, 1)

        engine.recordRateLimitOutcome(.none)
        XCTAssertFalse(engine.rateLimitBackoff.admitsRun(now: clock.now()), "A run that fetched no slice proves nothing")
        XCTAssertEqual(engine.rateLimitBackoff.consecutiveLimitedRuns, 1)

        engine.recordRateLimitOutcome(.unlimited)
        XCTAssertTrue(engine.rateLimitBackoff.admitsRun(now: clock.now()))
        XCTAssertEqual(engine.rateLimitBackoff.consecutiveLimitedRuns, 0)
    }

    /// Both recordings come before the run's `endRun`: an account transition's
    /// `beginQuiescence()` waits for that `endRun` and then resets the wait, so a write after
    /// it could land in the next account. Pinned from source because no successful incremental
    /// run can be driven through the engine here (the suite's HONEST SCOPE).
    ///
    /// Revert-check: move `recordRateLimitOutcome(…)` below the success arm's `endRun`, or delete
    /// it (the first assertion fails); the same for the failure arm's `limit(namedBy:)` recording.
    func testRunSyncTask_recordsTheWaitBeforeEndRun_inBothArms() throws {
        let source = try repositorySource("esc-chatmail/Services/Sync/SyncEngine.swift")
        let start = try XCTUnwrap(source.range(of: "private func runSyncTask("))
        let end = try XCTUnwrap(source.range(of: "/// A run finished without error.", range: start.upperBound..<source.endIndex))
        let body = String(source[start.upperBound..<end.lowerBound])
        let endRuns = body.ranges(of: "await syncRunCoordinator.endRun(syncRunTask.run)")
        XCTAssertEqual(endRuns.count, 4, "One endRun in each arm")

        let success = try XCTUnwrap(body.range(of: "recordRateLimitOutcome(result?.rateLimitEvidence"))
        XCTAssertLessThan(success.lowerBound, endRuns[0].lowerBound, "Recorded before the success arm's endRun")
        let failure = try XCTUnwrap(body.range(of: "SyncRateLimitBackoff.limit(namedBy: error)"))
        XCTAssertGreaterThan(failure.lowerBound, endRuns[2].lowerBound, "In the failure arm")
        XCTAssertLessThan(failure.lowerBound, endRuns[3].lowerBound, "Recorded before the failure arm's endRun")
    }

    // MARK: - Helpers

    /// Starts a run that fails at its first request with `error`, and waits for it to end.
    private func runToFailure(
        _ engine: SyncEngine,
        coordinator: SyncRunCoordinator,
        with error: Error
    ) async throws {
        apiClient.getProfileError = error
        let started = await engine.triggerIncrementalSyncIfPossible(completion: { _ in
            XCTFail("A failed run must not complete")
            return false
        })
        guard case .started = started else {
            XCTFail("Expected the first run to start, got \(started)")
            throw RunDidNotStart()
        }
        let ended = await waitUntil { await !coordinator.isRunning() }
        XCTAssertTrue(ended, "The failing run ended")
    }

    private func makeEngine(coordinator: SyncRunCoordinator) -> SyncEngine {
        let coreDataStack = CoreDataStack(persistentContainerForTesting: testStack.persistentContainer)
        let conversationManager = ConversationManager(currentUserEmail: { "me@example.com" })
        return SyncEngine(
            messageFetcher: MessageFetcher(apiClient: apiClient, clock: FakeSyncClock()),
            messagePersister: MessagePersister(
                coreDataStack: coreDataStack,
                saveHTML: { _, messageId in .savedWithoutWriting(messageId: messageId) },
                conversationManager: conversationManager
            ),
            historyProcessor: HistoryProcessor(),
            dataCleanupService: DataCleanupService(),
            conversationManager: conversationManager,
            coreDataStack: coreDataStack,
            networkMonitor: NetworkMonitorService(manualStatus: nil),
            syncRunCoordinator: coordinator,
            clock: clock,
            // The disk this test runs on is no part of it.
            availableStorageBytes: { StoreVolumeFreeSpace.lowStorageThresholdBytes * 100 }
        )
    }

    private func waitUntil(
        timeout: TimeInterval = 5,
        pollIntervalNanoseconds: UInt64 = 5_000_000,
        condition: () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
        return await condition()
    }
}

private struct RunDidNotStart: Error {}

/// Forwards to the engine and counts what the coordinator asks of it.
@MainActor
private final class CountingForegroundSync: ForegroundSyncPerforming {
    private let engine: SyncEngine
    private(set) var requestCount = 0
    private(set) var lastResult: ForegroundSyncRequestResult?

    init(engine: SyncEngine) {
        self.engine = engine
    }

    func triggerIncrementalSyncIfPossible(
        completion: @escaping @MainActor @Sendable (ForegroundSyncRunSummary) -> Bool
    ) async -> ForegroundSyncRequestResult {
        requestCount += 1
        let result = await engine.triggerIncrementalSyncIfPossible(completion: completion)
        lastResult = result
        return result
    }

    func waitForCurrentSyncToComplete() async {
        await engine.waitForCurrentSyncToComplete()
    }
}

@MainActor
private final class SignedInSession: ForegroundSyncAuthenticationProviding {
    var canAccessMailbox: Bool { true }
}
