import Combine
import XCTest
@testable import esc_chatmail

/// `SyncEngine` keeps `MailboxHealth` for the account signed in and publishes the policy's
/// verdict only when it changes (architecture review 2026-11, observability-errors#2).
@MainActor
final class MailboxHealthEngineTests: XCTestCase {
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
        // The initial sync's one-time duplicate cleanup reads and writes the standard
        // defaults; marked done, it is skipped, and put back after.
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

    /// A real run that fails at its first request is recorded before its run ends.
    ///
    /// Revert-check: dropping `recordRunFailed(error)` from `runSyncTask`'s failure arm leaves
    /// the count at 0.
    func testAFailedRun_isRecordedInTheEnginesHealth() async {
        let engine = makeEngine()
        apiClient.getProfileError = APIError.serverError(503)

        _ = await engine.performIncrementalSyncForBackground(budget: .processing)

        XCTAssertEqual(engine.mailboxHealth.consecutiveFailedRuns, 1)
        XCTAssertEqual(engine.mailboxHealth.lastFailureClass, .server)
        XCTAssertEqual(engine.mailboxHealthVerdict, .healthy, "One failed run says nothing")
    }

    /// Three failed runs over ten minutes publish the verdict once; a finished run publishes
    /// it back once. Runs that leave the verdict as it was publish nothing.
    func testVerdict_isPublishedOnlyWhenItChanges() {
        let engine = makeEngine()
        var published: [MailboxHealthPolicy.Verdict] = []
        let subscription = engine.$mailboxHealthVerdict.dropFirst().sink { published.append($0) }
        defer { subscription.cancel() }

        for _ in 0..<4 {
            engine.recordRunFailed(APIError.serverError(500))
            clock.advance(by: 300)
        }
        engine.recordRunFinished()
        engine.recordRunFinished()

        // Revert-check: dropping the `guard mailboxHealthVerdict != verdict` from
        // `publishMailboxHealthVerdict` publishes on every recorded run.
        XCTAssertEqual(published, [.syncFailing(.server), .healthy])
    }

    /// `SyncEngine.shared` outlives a sign-out: the previous account's failing runs must not
    /// greet the next account.
    ///
    /// Revert-check: dropping `mailboxHealth = MailboxHealth()` from
    /// `resetStorageStateForAccountTransition()` fails this test.
    func testAccountTransition_forgetsTheFailingRuns() {
        let engine = makeEngine()
        for _ in 0..<3 {
            engine.recordRunFailed(APIError.serverError(500))
            clock.advance(by: 600)
        }
        engine.recordRunFailed(APIError.serverError(500))
        XCTAssertEqual(engine.mailboxHealthVerdict, .syncFailing(.server), "Precondition")

        engine.resetStorageStateForAccountTransition()

        XCTAssertEqual(engine.mailboxHealth, MailboxHealth())
        XCTAssertEqual(engine.mailboxHealthVerdict, .healthy)
    }

    /// A run whose request was cancelled in flight fails with `URLError(.cancelled)`, not
    /// `CancellationError`; it is no failure of the mailbox, as an expired background grant's
    /// cancellation is not.
    ///
    /// Revert-check: dropping `!MailboxHealthPolicy.isCancellation(error)` from `runSyncTask`'s
    /// failure arm records it as a network failure.
    /// HONEST SCOPE: the arm's `syncRunTask.task.isCancelled` term is not reached here: a run
    /// whose task was cancelled reaches the mock as `CancellationError`.
    func testARunCancelledInFlight_isNoFailure() async {
        let engine = makeEngine()
        apiClient.getProfileError = APIError.networkError(URLError(.cancelled))

        _ = await engine.performIncrementalSyncForBackground(budget: .processing)

        XCTAssertEqual(engine.mailboxHealth.consecutiveFailedRuns, 0)
        XCTAssertNil(engine.mailboxHealth.lastFailureClass)
    }

    /// Held runs between failures neither reset the streak nor count: failing, held, failing,
    /// failing over ten minutes is failing; a run that advanced resets it.
    func testHeldRuns_neitherResetNorCount_anAdvancedRunResets() {
        let engine = makeEngine()
        engine.recordRunFailed(APIError.serverError(500))
        clock.advance(by: 300)
        engine.recordRunFinished(wasHeld: true)
        engine.recordRunFailed(APIError.serverError(500))
        clock.advance(by: 300)
        engine.recordRunFailed(APIError.serverError(500))

        XCTAssertEqual(engine.mailboxHealthVerdict, .syncFailing(.server))

        engine.recordRunFinished()
        XCTAssertEqual(engine.mailboxHealthVerdict, .healthy)
    }

    /// A held run asks for a follow-up with no continuation staged; a truncated slice whose plan
    /// advanced (a continuation staged) and a run that needs nothing more both advanced.
    ///
    /// Revert-check: `SyncEngine.wasHeld` reading `needsFollowUp` alone fails this.
    func testWasHeld_isAFollowUpWithNoContinuation() {
        func result(needsFollowUp: Bool, continuation: Bool) -> IncrementalSyncResult {
            IncrementalSyncResult(
                newMessagesCount: 0,
                labelChangesProcessed: 0,
                hadWarnings: false,
                needsFollowUp: needsFollowUp,
                hasDurableContinuation: continuation
            )
        }

        XCTAssertTrue(SyncEngine.wasHeld(result(needsFollowUp: true, continuation: false)))
        XCTAssertFalse(SyncEngine.wasHeld(result(needsFollowUp: true, continuation: true)))
        XCTAssertFalse(SyncEngine.wasHeld(result(needsFollowUp: false, continuation: false)))
    }

    /// The success arm asks the run's result whether it was held before it records.
    ///
    /// HONEST SCOPE: from source; no test here drives a real held run through the engine, which
    /// needs a scripted Gmail account. Revert-check: the arm calling `recordRunFinished()` with no
    /// argument fails this.
    func testSuccessArm_recordsAHeldRunAsHeld() throws {
        let engine = try repositorySource("esc-chatmail/Services/Sync/SyncEngine.swift")
        XCTAssertTrue(engine.contains("recordRunFinished(wasHeld: result.map(Self.wasHeld) ?? false)"))
    }

    /// Abandoned messages are counted from `.syncMessagesAbandoned`, which the failure tracker
    /// posts after the save that abandoned them.
    ///
    /// Revert-check: dropping the engine's `.syncMessagesAbandoned` observation fails this.
    func testAbandonedMessages_areCountedFromTheNotification() {
        let engine = makeEngine()

        NotificationCenter.default.post(name: .syncMessagesAbandoned, object: nil, userInfo: ["count": 4])

        XCTAssertGreaterThanOrEqual(engine.mailboxHealth.abandonmentCount, 4)
    }

    // MARK: - Helpers

    private func makeEngine() -> SyncEngine {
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
            syncRunCoordinator: SyncRunCoordinator(),
            clock: clock,
            // The disk this test runs on is no part of it.
            availableStorageBytes: { StoreVolumeFreeSpace.lowStorageThresholdBytes * 100 }
        )
    }
}
