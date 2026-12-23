import XCTest
import CoreData
@testable import esc_chatmail

/// End-to-end coverage of incremental sync's durable history executor:
///
/// - a clean run advances the cursor to Gmail's latest historyId,
/// - fetch failures freeze the cursor (below the 3-strikes threshold),
/// - bounded history slices resume from model-v3 checkpoints across fresh
///   orchestrators, and
/// - the strike count commits in a dedicated model-v3 counter row with the
///   deferred ledger and cursor/progress transition.
final class IncrementalSyncCursorTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var testStack: TestCoreDataStack!
    private var coreDataStack: CoreDataStack!
    private var apiClient: MockGmailAPIClient!
    private var failureTracker: SyncFailureTracker!
    /// Gmail's time as the run sees it; the same device time unless a test moves it.
    private var serverTime: FakeServerTimeSource!
    /// The orchestrator's clock, which spaces the escape hatch's strikes
    /// (`SyncFailureStrikePolicy`). It stands still unless a test moves it, so
    /// failing runs back to back fall within one spacing.
    private var strikeClock: FakeSyncClock!

    private static let myEmail = "me@example.com"
    private static let startingHistoryId = "1000"

    override func setUp() async throws {
        try await super.setUp()
        // Every defaults-backed dependency of the orchestrator gets this suite
        // (`makeOrchestrator`), so a run here never reads or writes
        // `UserDefaults.standard`: in a Mac test host that is the preferences
        // of the Mac app the user runs. Each test starts with it empty.
        suiteName = "IncrementalSyncCursorTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        // SQLite store: the post-sync cleanup issues NSBatchDeleteRequests,
        // which the in-memory store type rejects.
        testStack = TestCoreDataStack(storeKind: .sqlite)
        coreDataStack = CoreDataStack(persistentContainerForTesting: testStack.persistentContainer)
        apiClient = MockGmailAPIClient()
        serverTime = FakeServerTimeSource(serverOffsetFromDevice: 0)
        strikeClock = FakeSyncClock()
        failureTracker = SyncFailureTracker(defaults: defaults, coreDataStack: coreDataStack, serverTime: serverTime)
        await ModificationTracker.shared.reset()
        try await seedAccount()
    }

    override func tearDown() async throws {
        await ModificationTracker.shared.reset()
        defaults?.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        failureTracker = nil
        serverTime = nil
        strikeClock = nil
        apiClient = nil
        coreDataStack = nil
        testStack = nil
        try await super.tearDown()
    }

    // MARK: - Scenarios

    @MainActor
    func testCleanRunAdvancesCursorToLatestHistoryId() async throws {
        apiClient.setHistoryResponsesByPageToken([
            (
                pageToken: nil,
                response: HistoryResponse(
                    history: [
                        HistoryRecord(
                            id: "5000",
                            messages: nil,
                            messagesAdded: [HistoryMessageAdded(message: makeHistoryStub(id: "m-new"))],
                            messagesDeleted: nil,
                            labelsAdded: nil,
                            labelsRemoved: nil
                        )
                    ],
                    nextPageToken: nil,
                    historyId: "2000"
                )
            )
        ])
        apiClient.getMessageResponses["m-new"] = makeFullMessage(id: "m-new")

        let sut = makeOrchestrator()
        let result = try await sut.performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertEqual(result.newMessagesCount, 1)
        XCTAssertFalse(result.needsFollowUp)
        XCTAssertFalse(result.hasDurableContinuation)
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "2000")
        let lastSuccess = await failureTracker.lastSuccessfulSyncTime
        XCTAssertNotNil(lastSuccess)
    }

    /// A run keeps its defaults-backed state in the store it was given: the reconciliation
    /// time, the last-success time and the alias-refresh time.
    /// `UserDefaults.standard` is only read here, never written: in a Mac test host it is the
    /// preferences of the Mac app the user runs, and this suite is in `Mac.xctestplan`.
    ///
    /// The cleanup schedule is written by neither: the 6-hour store-wide passes that mark it
    /// are a run of their own, asked for after the sync's run has ended
    /// (`DataCleanupService.runStoreMaintenanceIfDue`), and no longer part of this one.
    ///
    /// Revert-check: writing `UserDefaults.standard` from
    /// `IncrementalSyncOrchestrator.recordReconciliationTime` fails this twice over: the
    /// suite's `lastReconciliationTime` stays unset and the standard one changes.
    ///
    /// HONEST SCOPE: this pins the writes. The reads are pinned by the recovery tests below,
    /// which set `lastSuccessfulSyncTime` and `installTimestamp` only in the suite, and only
    /// where the standard defaults do not hold those keys already.
    @MainActor
    func testCleanRunKeepsItsDefaultsStateInTheInjectedStore() async throws {
        let standardKeys = [
            SyncConfig.lastReconciliationTimeKey,
            SyncConfig.lastSuccessfulSyncTimeKey,
            SyncConfig.missedMessageReconciliationCursorKey,
            DataCleanupService.IncrementalCleanupSchedule.lastRunTimeKey,
            "installTimestamp",
            "sendAsAliasesLastRefresh.\(Self.myEmail)"
        ]
        func standardSnapshot() -> [String] {
            standardKeys.map { "\($0)=\(String(describing: UserDefaults.standard.object(forKey: $0)))" }
        }
        let standardBefore = standardSnapshot()
        apiClient.setHistoryResponsesByPageToken([
            (
                pageToken: nil,
                response: HistoryResponse(
                    history: [
                        HistoryRecord(
                            id: "5000",
                            messages: nil,
                            messagesAdded: [HistoryMessageAdded(message: makeHistoryStub(id: "m-new"))],
                            messagesDeleted: nil,
                            labelsAdded: nil,
                            labelsRemoved: nil
                        )
                    ],
                    nextPageToken: nil,
                    historyId: "2000"
                )
            )
        ])
        apiClient.getMessageResponses["m-new"] = makeFullMessage(id: "m-new")

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertGreaterThan(defaults.double(forKey: SyncConfig.lastReconciliationTimeKey), 0)
        XCTAssertGreaterThan(defaults.double(forKey: SyncConfig.lastSuccessfulSyncTimeKey), 0)
        XCTAssertGreaterThan(defaults.double(forKey: "sendAsAliasesLastRefresh.\(Self.myEmail)"), 0)
        XCTAssertNil(
            defaults.object(forKey: DataCleanupService.IncrementalCleanupSchedule.lastRunTimeKey),
            "The store-wide passes, and their cadence, are not part of a sync's run"
        )
        XCTAssertEqual(standardSnapshot(), standardBefore, "The run must not write the standard defaults")
    }

    /// The test above cannot see a read of the standard defaults, or a `removeObject` of a key
    /// they do not hold, so the five files on the incremental path are also pinned from their
    /// source: none may name `UserDefaults.standard` in code. A default argument spelled
    /// `.standard` is how production gets it and is not matched.
    ///
    /// Revert-check: reading `UserDefaults.standard` in
    /// `IncrementalSyncOrchestrator.resolveHistoryRecoveryListing`, or writing it in
    /// `recordReconciliationTime`, fails this.
    ///
    /// HONEST SCOPE: this reads source text. It does not catch a call that leaves out its
    /// `defaults:` argument and so gets the `.standard` default; the recovery tests below pin
    /// that for `SyncTimeCalculator.calculateStartTime` only.
    func testIncrementalPathSources_neverNameTheStandardDefaults() throws {
        // This file is esc-chatmailTests/Sync/, so the repo root is three directories up.
        let syncRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("esc-chatmail/Services/Sync", isDirectory: true)
        // `PagedSyncListingAttempt.swift` is the page loop history recovery shares with
        // initial sync: it reads no defaults, and must not start to.
        let files = [
            "IncrementalSyncOrchestrator.swift",
            "PagedSyncListingAttempt.swift",
            "SyncReconciliation.swift",
            "SyncTimeCalculator.swift",
            "Phases/ReconciliationPhase.swift"
        ]

        for file in files {
            let source = try String(contentsOf: syncRoot.appendingPathComponent(file), encoding: .utf8)
            let offendingLines = source.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.hasPrefix("//") && $0.contains("UserDefaults.standard") }
            XCTAssertEqual(offendingLines, [], "\(file) must use its injected defaults store")
        }
    }

    // Revert-check: `hasDurableContinuation: historyResult.wasTruncated && advancePlan.shouldAdvance`
    // in `IncrementalSyncOrchestrator` set to `needsFollowUp`'s expression
    // (`wasTruncated || !advancePlan.shouldAdvance`). The foreground then
    // queues a held run's follow-up at once, three times, and the three
    // strikes are spent in one chain of runs (sync-engine#2).
    @MainActor
    func testFetchFailuresFreezeCursorBelowEscapeThreshold() async throws {
        apiClient.setHistoryResponsesByPageToken([
            (
                pageToken: nil,
                response: HistoryResponse(
                    history: [
                        HistoryRecord(
                            id: "5000",
                            messages: nil,
                            messagesAdded: [HistoryMessageAdded(message: makeHistoryStub(id: "m-bad"))],
                            messagesDeleted: nil,
                            labelsAdded: nil,
                            labelsRemoved: nil
                        )
                    ],
                    nextPageToken: nil,
                    historyId: "2000"
                )
            )
        ])
        // Persistent transient error: every fetch attempt fails, exhausting retries.
        apiClient.getMessageErrors["m-bad"] = APIError.timeout

        let sut = makeOrchestrator()
        let result = try await sut.performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertTrue(result.needsFollowUp, "A background task still schedules its catch-up on a held run")
        XCTAssertFalse(
            result.hasDurableContinuation,
            "A held run staged no continuation: the periodic loop follows it, never an immediate run"
        )
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(
            historyId, Self.startingHistoryId,
            "A run with unfetched messages must not advance the cursor past them"
        )
        let checkpoint = try await fetchHistoryCheckpoint()
        XCTAssertNil(checkpoint, "The first history slice retries from the frozen cursor")
        let durableFailureCount = try await fetchFailureCounter()
        XCTAssertEqual(durableFailureCount, 1)
        let legacyConsecutive = await failureTracker.consecutiveFailureCount
        XCTAssertEqual(legacyConsecutive, 0, "Production strikes must not live in UserDefaults")
        let lastSuccess = await failureTracker.lastSuccessfulSyncTime
        XCTAssertNil(lastSuccess)
    }

    /// A message deleted server-side between the history record and the fetch
    /// has a terminal outcome (gone) — it must not freeze the cursor the way
    /// a real fetch failure does.
    @MainActor
    func testGoneMessageDoesNotFreezeCursor() async throws {
        apiClient.setHistoryResponsesByPageToken([
            (
                pageToken: nil,
                response: HistoryResponse(
                    history: [
                        HistoryRecord(
                            id: "5000",
                            messages: nil,
                            messagesAdded: [HistoryMessageAdded(message: makeHistoryStub(id: "m-gone"))],
                            messagesDeleted: nil,
                            labelsAdded: nil,
                            labelsRemoved: nil
                        )
                    ],
                    nextPageToken: nil,
                    historyId: "2000"
                )
            )
        ])
        apiClient.getMessageErrors["m-gone"] = APIError.notFound("m-gone")

        let sut = makeOrchestrator()
        _ = try await sut.performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "2000", "A 404'd message is resolved, not a blocking failure")
        let consecutive = await failureTracker.consecutiveFailureCount
        XCTAssertEqual(consecutive, 0)
        XCTAssertGreaterThanOrEqual(
            apiClient.getMessageCallCount, 1,
            "Positive control: the message must actually have been requested"
        )
    }

    /// The core truthfulness contract: a message that FETCHES successfully
    /// but fails to PERSIST must freeze the cursor exactly like a fetch
    /// failure — previously it was counted successful and skipped forever.
    @MainActor
    func testPersistenceFailureFreezesCursor() async throws {
        apiClient.setHistoryResponsesByPageToken([
            (
                pageToken: nil,
                response: HistoryResponse(
                    history: [
                        HistoryRecord(
                            id: "5000",
                            messages: nil,
                            messagesAdded: [HistoryMessageAdded(message: makeHistoryStub(id: "m-new"))],
                            messagesDeleted: nil,
                            labelsAdded: nil,
                            labelsRemoved: nil
                        )
                    ],
                    nextPageToken: nil,
                    historyId: "2000"
                )
            )
        ])
        apiClient.getMessageResponses["m-new"] = makeFullMessage(id: "m-new")

        struct RoutingFailure: Error {}
        let sut = makeOrchestrator(conversationCreationError: RoutingFailure())
        _ = try await sut.performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertGreaterThanOrEqual(
            apiClient.getMessageCallCount, 1,
            "Positive control: the fetch must have succeeded before persistence failed"
        )
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(
            historyId, Self.startingHistoryId,
            "A fetched-but-unpersisted message must freeze the cursor"
        )
        let checkpoint = try await fetchHistoryCheckpoint()
        XCTAssertNil(checkpoint)
        let durableFailureCount = try await fetchFailureCounter()
        XCTAssertEqual(durableFailureCount, 1)
    }

    /// A full disk is a run-level resource abort, like an account-scoped API error: the run
    /// rethrows, nothing it staged commits, and it is not a strike. As a `.failed` message the
    /// cursor would freeze too, but every message in the backlog would count toward the escape
    /// hatch for a fault that was never theirs.
    /// Revert-check: return `.failed` for `.outOfSpace` in
    /// `MessagePersister.dispositionAfterBodyWriteFailure` and the run returns normally with the
    /// failure counter at 1 and a deferred ledger row.
    @MainActor
    func testOutOfSpaceBodyWriteAbortsTheRunWithCursorAndCounterFrozen() async throws {
        apiClient.setHistoryResponsesByPageToken([
            (
                pageToken: nil,
                response: HistoryResponse(
                    history: [
                        HistoryRecord(
                            id: "5000",
                            messages: nil,
                            messagesAdded: [HistoryMessageAdded(message: makeHistoryStub(id: "m-enospc"))],
                            messagesDeleted: nil,
                            labelsAdded: nil,
                            labelsRemoved: nil
                        )
                    ],
                    nextPageToken: nil,
                    historyId: "2000"
                )
            )
        ])
        apiClient.getMessageResponses["m-enospc"] = GmailMessageBuilder()
            .withId("m-enospc")
            .withFrom("alice@example.com", name: "Alice")
            .withTo([Self.myEmail])
            .withSubject("Newsletter")
            .withBodyHtml("<table><tr><td>Weekly digest</td></tr></table>")
            .build()

        do {
            _ = try await makeOrchestrator(saveHTML: { _, _ in .outOfSpace }).performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )
            XCTFail("A full disk must abort the run")
        } catch let abort as SyncResourceAbort {
            XCTAssertEqual(abort, .insufficientStorage)
        }

        XCTAssertGreaterThanOrEqual(apiClient.getMessageCallCount, 1, "Positive control: the fetch succeeded")
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, Self.startingHistoryId)
        let checkpoint = try await fetchHistoryCheckpoint()
        XCTAssertNil(checkpoint)
        let durableFailureCount = try await fetchFailureCounter()
        XCTAssertEqual(durableFailureCount ?? 0, 0, "A full disk is not a strike")
        let rows = await fetchLedgerRows()
        XCTAssertTrue(rows.isEmpty, "No message may be recorded as failed")
        let persisted = await messageExists(id: "m-enospc")
        XCTAssertFalse(persisted, "No body-less row may be committed")
    }

    /// The abandoned-message drain swallows its own persistence failures ("proves nothing about
    /// the fetched messages") so a drain hiccup never holds the history window. A full disk is
    /// not drain-local: every later write fails too, so it ends the run like the main fetch does.
    /// Revert-check: drop the `catch let abort as SyncResourceAbort` rethrow in
    /// `IncrementalSyncOrchestrator.retryAbandonedMessages` and the run returns normally,
    /// advancing the cursor to "2000" over a disk that cannot hold the run's writes.
    @MainActor
    func testOutOfSpaceDuringTheAbandonedDrainAbortsTheRun() async throws {
        try await seedLedgerRow(id: "m-drain", state: .abandoned)
        apiClient.setHistoryResponsesByPageToken([
            (
                pageToken: nil,
                response: HistoryResponse(history: [], nextPageToken: nil, historyId: "2000")
            )
        ])
        apiClient.getMessageResponses["m-drain"] = GmailMessageBuilder()
            .withId("m-drain")
            .withFrom("alice@example.com", name: "Alice")
            .withTo([Self.myEmail])
            .withSubject("Abandoned newsletter")
            .withBodyHtml("<table><tr><td>Digest</td></tr></table>")
            .build()

        do {
            _ = try await makeOrchestrator(saveHTML: { _, _ in .outOfSpace }).performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )
            XCTFail("A full disk during the drain must abort the run")
        } catch let abort as SyncResourceAbort {
            XCTAssertEqual(abort, .insufficientStorage)
        }

        XCTAssertGreaterThanOrEqual(apiClient.getMessageCallCount, 1, "Positive control: the drain fetched")
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, Self.startingHistoryId)
        let rows = await fetchLedgerRows()
        XCTAssertEqual(rows.map(\.gmailMessageId), ["m-drain"])
        XCTAssertEqual(rows.first?.state, AbandonedSyncMessage.State.abandoned.rawValue)
    }

    /// A deterministically malformed payload (no payload/headers) can never
    /// succeed on retry; treating it as a failure would freeze the cursor
    /// forever, so it must be recorded as unprocessable and released.
    @MainActor
    func testUnprocessableMessageDoesNotFreezeCursor() async throws {
        apiClient.setHistoryResponsesByPageToken([
            (
                pageToken: nil,
                response: HistoryResponse(
                    history: [
                        HistoryRecord(
                            id: "5000",
                            messages: nil,
                            messagesAdded: [HistoryMessageAdded(message: makeHistoryStub(id: "m-raw"))],
                            messagesDeleted: nil,
                            labelsAdded: nil,
                            labelsRemoved: nil
                        )
                    ],
                    nextPageToken: nil,
                    historyId: "2000"
                )
            )
        ])
        // Fetch succeeds but the payload is malformed (no payload/headers).
        apiClient.getMessageResponses["m-raw"] = makeHistoryStub(id: "m-raw")

        let sut = makeOrchestrator()
        _ = try await sut.performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "2000", "Retrying a deterministically malformed payload can never succeed")
        let consecutive = await failureTracker.consecutiveFailureCount
        XCTAssertEqual(consecutive, 0)
        XCTAssertGreaterThanOrEqual(
            apiClient.getMessageCallCount, 1,
            "Positive control: the message must actually have been fetched and classified"
        )
    }

    // Revert-check: `hasDurableContinuation: false` at the slice path's return
    // in `IncrementalSyncOrchestrator`. The truncated first slice then queues
    // no continuation, and the rest of the new mail waits for the periodic loop.
    @MainActor
    func testCheckpointedHistoryResumesAcrossFreshOrchestrators() async throws {
        apiClient.setHistoryResponsesByPageToken(makeHistoryPages(pageCount: 3))
        for index in 0..<3 {
            apiClient.getMessageResponses["m\(index)"] = makeFullMessage(id: "m\(index)")
        }

        let first = makeOrchestrator(historyPageLimit: 2)
        let firstResult = try await first.performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertTrue(firstResult.hadWarnings, "A continuation is incomplete, not terminal success")
        XCTAssertTrue(firstResult.needsFollowUp)
        XCTAssertTrue(
            firstResult.hasDurableContinuation,
            "A truncated slice that advanced staged the next page's token: the foreground continues at once"
        )
        let firstHistoryId = await fetchAccountHistoryId()
        XCTAssertEqual(firstHistoryId, Self.startingHistoryId)
        let firstCheckpoint = try await fetchHistoryCheckpoint()
        XCTAssertEqual(firstCheckpoint?.pageToken, "p2")
        let firstDurableFailureCount = try await fetchFailureCounter()
        XCTAssertEqual(firstDurableFailureCount, 0)
        XCTAssertEqual(apiClient.listHistoryCalls.map(\.pageToken), [nil, "p1"])
        let firstLastSuccess = await failureTracker.lastSuccessfulSyncTime
        XCTAssertNil(firstLastSuccess)

        // Simulate a process-style restart of every in-memory executor/tracker
        // object. Core Data is the only progress source that survives.
        failureTracker = SyncFailureTracker(defaults: defaults, coreDataStack: coreDataStack)
        let second = makeOrchestrator(historyPageLimit: 2)
        let secondResult = try await second.performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertFalse(secondResult.hadWarnings)
        XCTAssertFalse(secondResult.needsFollowUp)
        XCTAssertFalse(secondResult.hasDurableContinuation)
        let terminalHistoryId = await fetchAccountHistoryId()
        XCTAssertEqual(terminalHistoryId, "4002")
        let terminalCheckpoint = try await fetchHistoryCheckpoint()
        XCTAssertNil(terminalCheckpoint)
        XCTAssertEqual(apiClient.listHistoryCalls.map(\.pageToken), [nil, "p1", "p2"])
        let savedMessage0 = await messageExists(id: "m0")
        let savedMessage1 = await messageExists(id: "m1")
        let savedMessage2 = await messageExists(id: "m2")
        XCTAssertTrue(savedMessage0)
        XCTAssertTrue(savedMessage1)
        XCTAssertTrue(savedMessage2)
        let terminalLastSuccess = await failureTracker.lastSuccessfulSyncTime
        XCTAssertNotNil(terminalLastSuccess)
    }

    /// A truncated slice whose run holds stages no continuation, so it is not
    /// queued at once: its next page waits behind the failure, and the slice
    /// is retried by the periodic loop.
    ///
    /// Revert-check: `hasDurableContinuation: historyResult.wasTruncated && advancePlan.shouldAdvance`
    /// set to `historyResult.wasTruncated`.
    @MainActor
    func testTruncatedSliceThatHolds_hasNoDurableContinuation() async throws {
        apiClient.setHistoryResponsesByPageToken(makeHistoryPages(pageCount: 3))
        apiClient.getMessageErrors["m0"] = APIError.timeout
        apiClient.getMessageResponses["m1"] = makeFullMessage(id: "m1")

        let result = try await makeOrchestrator(historyPageLimit: 2).performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertTrue(result.needsFollowUp)
        XCTAssertFalse(result.hasDurableContinuation)
        let checkpoint = try await fetchHistoryCheckpoint()
        XCTAssertNil(checkpoint, "The held first slice staged no next-page token")
    }

    // Revert-check: fails if `IncrementalSyncOrchestrator.performSync` drops its
    // `historyPageLimit`/`historyPageSize` parameters and goes back to the `lazy var
    // historyCollectionPhase` built from the instance-wide 10-page/500-result
    // defaults. All four pages would then be fetched at maxResults 500, the run
    // would end terminal (no checkpoint, no needsFollowUp) and advance the cursor.
    @MainActor
    func testRunSpecificHistoryPageLimitOverridesForegroundDefault() async throws {
        apiClient.setHistoryResponsesByPageToken(makeHistoryPages(pageCount: 4))
        for index in 0..<4 {
            apiClient.getMessageResponses["m\(index)"] = makeFullMessage(id: "m\(index)")
        }

        let result = try await makeOrchestrator().performSync(
            historyPageLimit: BackgroundMailboxSyncBudget.appRefresh.historyPageLimit,
            historyPageSize: BackgroundMailboxSyncBudget.appRefresh.historyPageSize,
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertTrue(result.needsFollowUp)
        XCTAssertEqual(apiClient.listHistoryCalls.map(\.pageToken), [nil, "p1", "p2"])
        XCTAssertEqual(apiClient.listHistoryCalls.map(\.maxResults), [100, 100, 100])
        let checkpoint = try await fetchHistoryCheckpoint()
        XCTAssertEqual(checkpoint?.pageToken, "p3")
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, Self.startingHistoryId)
    }

    // Revert-check: fails if the `guard allowsExpensiveRecovery` that precedes the
    // "No account/historyId found" initial-sync fallback in `performSync` is removed.
    // The injected `initialSyncFallback` would then run inside a BGAppRefreshTask
    // window instead of returning `needsFollowUp` for a processing task to pick up.
    @MainActor
    func testAppRefreshBudgetDefersInitialSyncFallback() async throws {
        try await setAccountHistoryId(nil)
        let fallbackCalled = LockedFlag()

        let result = try await makeOrchestrator().performSync(
            historyPageLimit: BackgroundMailboxSyncBudget.appRefresh.historyPageLimit,
            historyPageSize: BackgroundMailboxSyncBudget.appRefresh.historyPageSize,
            allowsExpensiveRecovery: BackgroundMailboxSyncBudget.appRefresh.allowsExpensiveRecovery,
            progressHandler: { _, _ in },
            initialSyncFallback: { fallbackCalled.set() }
        )

        XCTAssertFalse(fallbackCalled.value)
        XCTAssertTrue(result.hadWarnings)
        XCTAssertTrue(result.needsFollowUp)
        XCTAssertEqual(apiClient.listHistoryCallCount, 0)
        XCTAssertEqual(apiClient.getMessageCallCount, 0)
    }

    @MainActor
    func testFiftyOneHistoryPagesCompleteAcrossFreshOrchestrators() async throws {
        let pageCount = 51
        apiClient.setHistoryResponsesByPageToken(makeHistoryPages(pageCount: pageCount))
        for index in 0..<pageCount {
            apiClient.getMessageResponses["m\(index)"] = makeFullMessage(id: "m\(index)")
        }

        for sliceIndex in 0..<5 {
            failureTracker = SyncFailureTracker(defaults: defaults, coreDataStack: coreDataStack)
            let result = try await makeOrchestrator().performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )

            XCTAssertTrue(result.hadWarnings)
            let frozenHistoryId = await fetchAccountHistoryId()
            XCTAssertEqual(frozenHistoryId, Self.startingHistoryId)
            let checkpoint = try await fetchHistoryCheckpoint()
            XCTAssertEqual(checkpoint?.pageToken, "p\((sliceIndex + 1) * 10)")
            let durableFailureCount = try await fetchFailureCounter()
            XCTAssertEqual(durableFailureCount, 0)
        }

        failureTracker = SyncFailureTracker(defaults: defaults, coreDataStack: coreDataStack)
        let terminalResult = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertFalse(terminalResult.hadWarnings)
        let terminalHistoryId = await fetchAccountHistoryId()
        XCTAssertEqual(terminalHistoryId, "4050")
        let terminalCheckpoint = try await fetchHistoryCheckpoint()
        XCTAssertNil(terminalCheckpoint)
        XCTAssertEqual(apiClient.listHistoryCalls.count, pageCount)
        XCTAssertEqual(
            [0, 10, 20, 30, 40, 50].map { apiClient.listHistoryCalls[$0].pageToken },
            [nil, "p10", "p20", "p30", "p40", "p50"]
        )
        let lastPageMessageExists = await messageExists(id: "m50")
        XCTAssertTrue(lastPageMessageExists, "The page beyond the former 50-page cap must be durable")
    }

    @MainActor
    func testRejectedStoredPageTokenReplaysExactlyOnceFromFrozenCursor() async throws {
        try await seedHistoryCheckpoint(pageToken: "stale-token")
        try await seedFailureCounter(1)
        apiClient.listHistoryErrorsByPageToken["stale-token"] = APIError.invalidHistoryPageToken
        apiClient.setHistoryResponsesByPageToken([
            (
                pageToken: nil,
                response: HistoryResponse(
                    history: [],
                    nextPageToken: nil,
                    historyId: "2000"
                )
            )
        ])

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertEqual(apiClient.listHistoryCalls.map(\.pageToken), ["stale-token", nil])
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "2000")
        let checkpoint = try await fetchHistoryCheckpoint()
        XCTAssertNil(checkpoint)
    }

    @MainActor
    func testRepeatedInvalidPageTokenStopsAfterOneReplay() async throws {
        try await seedHistoryCheckpoint(pageToken: "stale-token")
        try await seedFailureCounter(1)
        apiClient.listHistoryErrorsByPageToken["stale-token"] = APIError.invalidHistoryPageToken
        // The stored-token request consumes the keyed error first; the one
        // allowed replay from nil then consumes this global error.
        apiClient.listHistoryError = APIError.invalidHistoryPageToken

        do {
            _ = try await makeOrchestrator().performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )
            XCTFail("The failed replay must propagate")
        } catch APIError.invalidHistoryPageToken {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(apiClient.listHistoryCalls.map(\.pageToken), ["stale-token", nil])
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, Self.startingHistoryId)
        let checkpoint = try await fetchHistoryCheckpoint()
        XCTAssertNil(checkpoint, "The rejected persisted token is durably discarded before replay")
        let durableFailureCount = try await fetchFailureCounter()
        XCTAssertEqual(durableFailureCount, 1)
    }

    @MainActor
    func testUnrelatedInvalidDataOnStoredTokenDoesNotReplay() async throws {
        try await seedHistoryCheckpoint(pageToken: "stored-token")
        try await seedFailureCounter(1)
        apiClient.listHistoryErrorsByPageToken["stored-token"] = APIError.invalidData(
            "unrelated invalid request"
        )

        do {
            _ = try await makeOrchestrator().performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )
            XCTFail("Unrelated invalidData must abort")
        } catch let APIError.invalidData(message) {
            XCTAssertTrue(message.contains("unrelated"))
        }

        XCTAssertEqual(apiClient.listHistoryCalls.map(\.pageToken), ["stored-token"])
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, Self.startingHistoryId)
        let checkpoint = try await fetchHistoryCheckpoint()
        XCTAssertEqual(checkpoint?.pageToken, "stored-token")
        let durableFailureCount = try await fetchFailureCounter()
        XCTAssertEqual(durableFailureCount, 1)
    }

    @MainActor
    func testAuthenticatedAccountMismatchAbortsBeforeAnyGmailRequest() async throws {
        let sut = makeOrchestrator(authenticatedAccountEmail: { "other@example.com" })

        do {
            _ = try await sut.performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )
            XCTFail("Cross-account sync must abort")
        } catch let error as IncrementalSyncAccountError {
            guard case .authenticatedAccountMismatch = error else {
                return XCTFail("Unexpected account error: \(error)")
            }
        }

        XCTAssertEqual(apiClient.listHistoryCallCount, 0)
        XCTAssertEqual(apiClient.getMessageCallCount, 0)
    }

    @MainActor
    func testAuthenticatedAccountMismatchWithNilCursorAbortsBeforeInitialFallback() async throws {
        try await setAccountHistoryId(nil)
        let fallbackCalled = LockedFlag()
        let sut = makeOrchestrator(authenticatedAccountEmail: { "other@example.com" })

        do {
            _ = try await sut.performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { fallbackCalled.set() }
            )
            XCTFail("A surviving row for another account must not trigger initial sync")
        } catch let error as IncrementalSyncAccountError {
            guard case .authenticatedAccountMismatch = error else {
                return XCTFail("Unexpected account error: \(error)")
            }
        }

        XCTAssertFalse(fallbackCalled.value)
        XCTAssertEqual(apiClient.listHistoryCallCount, 0)
        XCTAssertEqual(apiClient.getMessageCallCount, 0)
    }

    // Revert-check: fails if `IncrementalSyncOrchestrator.fetchValidatedAccountData()`
    // drops back to the fetchLimit-1 `fetchAccountData` lookup — a stale second
    // Account row would then abort only when SQLite happened to return it first.
    // NOTE: revert detection relies on seeding order — the suite's setUp inserts
    // the MATCHING account before this test adds the stale row, so under rowid
    // order the limit-1 fetch returns the matching row and the revert reliably
    // flips this abort into a clean run.
    @MainActor
    func testMismatchedAccountRowAbortsEvenWhenFirstAccountMatchesAuthentication() async throws {
        let context = coreDataStack.newBackgroundContext()
        await context.perform {
            _ = AccountBuilder()
                .withId("stale-account")
                .withEmail("stale@example.com")
                .withHistoryId("stale-history")
                .build(in: context)
        }
        try await coreDataStack.saveAsync(context: context)

        let fallbackCalled = LockedFlag()
        let sut = makeOrchestrator(authenticatedAccountEmail: { Self.myEmail })

        do {
            _ = try await sut.performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { fallbackCalled.set() }
            )
            XCTFail("A stale account row must abort before selecting the matching account cursor")
        } catch let error as IncrementalSyncAccountError {
            guard case .authenticatedAccountMismatch(let authenticated, let stored) = error else {
                return XCTFail("Unexpected account error: \(error)")
            }
            XCTAssertEqual(authenticated, Self.myEmail)
            XCTAssertEqual(stored, "stale@example.com")
        }

        XCTAssertFalse(fallbackCalled.value)
        XCTAssertEqual(apiClient.listHistoryCallCount, 0)
        XCTAssertEqual(apiClient.getMessageCallCount, 0)
    }

    // Revert-check: `hasDurableContinuation: false` at the initial-sync
    // fallback's return in `IncrementalSyncOrchestrator` set to
    // `initialSyncIncomplete`. A held initial sync re-lists its whole window,
    // and it would be rerun at once, three times.
    @MainActor
    func testInitialSyncFallbackWithoutDurableHistoryNeedsFollowUpButNoContinuation() async throws {
        try await setAccountHistoryId(nil)
        let sut = makeOrchestrator()

        let result = try await sut.performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: {}
        )

        XCTAssertTrue(result.hadWarnings)
        XCTAssertTrue(
            result.needsFollowUp,
            "An incomplete initial fallback must retain prompt-retry intent"
        )
        XCTAssertFalse(
            result.hasDurableContinuation,
            "An incomplete initial sync is held, and the periodic loop retries it"
        )
    }

    @MainActor
    func testInitialSyncFallbackWithDurableHistoryCompletesCleanly() async throws {
        try await setAccountHistoryId(nil)
        let sut = makeOrchestrator()

        let result = try await sut.performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: {
                try await self.setAccountHistoryId("fresh-history")
            }
        )

        XCTAssertFalse(result.hadWarnings)
        XCTAssertFalse(result.needsFollowUp)
    }

    // MARK: - Durable ledger scenarios

    /// The durable-deferral contract: a held run commits the failing IDs as
    /// deferred ledger rows in the SAME save that keeps the cursor frozen — a
    /// crash after the run leaves the tracked set durable, not in UserDefaults.
    @MainActor
    func testFailingRunCommitsDeferredLedgerRowsWithFrozenCursor() async throws {
        apiClient.setHistoryResponsesByPageToken(makeSinglePageHistory(messageId: "m-bad"))
        apiClient.getMessageErrors["m-bad"] = APIError.timeout

        let sut = makeOrchestrator()
        _ = try await sut.performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, Self.startingHistoryId)

        let rows = await fetchLedgerRows()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.gmailMessageId, "m-bad")
        XCTAssertEqual(rows.first?.state, AbandonedSyncMessage.State.deferred.rawValue)
        XCTAssertEqual(rows.first?.failureClass, AbandonedSyncMessage.FailureClass.fetchFailed.rawValue)
        XCTAssertEqual(
            rows.first?.sourceHistoryId, Self.startingHistoryId,
            "The row must record the frozen cursor position that produced it"
        )
        let checkpoint = try await fetchHistoryCheckpoint()
        XCTAssertNil(checkpoint)
        let durableFailureCount = try await fetchFailureCounter()
        XCTAssertEqual(durableFailureCount, 1)
    }

    /// PR #143's accepted gap, closed by the makeSyncContext seam: through a
    /// REAL orchestrator run, a failed final save must commit nothing — the
    /// cursor stays at its stored value and the tracker's success state is
    /// untouched, because `commit(plan)` only runs after a successful save.
    /// The deletion record forces the atomic (no-intermediate-saves) mode so
    /// the final save is the run's only save attempt.
    @MainActor
    func testFailedFinalSaveLeavesCursorAndTrackerSuccessStateUntouched() async throws {
        apiClient.setHistoryResponsesByPageToken([
            (
                pageToken: nil,
                response: HistoryResponse(
                    history: [
                        HistoryRecord(
                            id: "5000",
                            messages: nil,
                            messagesAdded: nil,
                            messagesDeleted: [
                                HistoryMessageDeleted(
                                    message: MessageListItem(id: "m-unknown", threadId: "t-unknown")
                                )
                            ],
                            labelsAdded: nil,
                            labelsRemoved: nil
                        )
                    ],
                    nextPageToken: nil,
                    historyId: "2000"
                )
            )
        ])
        let failingContext = makeFailingSaveContext()
        // Pin the atomic-mode premise itself: the failing save must be the
        // FINAL save — the only one carrying the staged cursor. If the
        // deletion policy ever stops forcing whole-run atomicity, an earlier
        // intermediate save (no Account change staged) would fail first and
        // this flag stays false.
        let sawStagedCursorAtSaveTime = LockedFlag()
        failingContext.onSaveAttempt = { [weak failingContext] _ in
            guard let failingContext else { return }
            let staged = failingContext.updatedObjects.contains { object in
                (object as? Account)?.changedValues().keys.contains("historyId") == true
            }
            if staged {
                sawStagedCursorAtSaveTime.set()
            }
        }

        let sut = makeOrchestrator(makeSyncContext: { failingContext })
        do {
            _ = try await sut.performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )
            XCTFail("A failed final save must abort the run")
        } catch {
            // Expected: the scripted save failure surfaces as a thrown error.
        }

        XCTAssertGreaterThanOrEqual(failingContext.saveAttempts, 1, "Positive control: the final save must have been attempted")
        XCTAssertTrue(
            sawStagedCursorAtSaveTime.value,
            "The failing save must be the final save — the one carrying the staged cursor"
        )
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(
            historyId, Self.startingHistoryId,
            "A cursor staged into a context whose save failed must not reach the store"
        )
        let lastSuccess = await failureTracker.lastSuccessfulSyncTime
        XCTAssertNil(lastSuccess, "commit(plan) must not run after a failed save")
        let consecutive = await failureTracker.consecutiveFailureCount
        XCTAssertEqual(consecutive, 0, "A clean run records no failure even when its save fails")
        let failedSaveCheckpoint = try await fetchHistoryCheckpoint()
        XCTAssertNil(failedSaveCheckpoint)
    }

    /// The send-as list a run fetched is only staged in its context, so the refresh is
    /// recorded only once the save carrying it has succeeded. A run whose final save
    /// fails leaves the refresh due, and the next run fetches the list again and records
    /// it. Until 2026-11-29 the time was recorded at the refresh: the failed run kept it
    /// and lost the list, and for 24 hours every run read the stored list Gmail had
    /// replaced (architecture review 2026-11, data-model#6).
    ///
    /// Revert-check: the `recordSuccessfulRefresh` in the run's `postSaveWrites` closure
    /// (`SyncRunCommit.finalize` in `IncrementalSyncOrchestrator.performSync`) moved back to `refreshSendAsAliases`
    /// (the refresh is recorded though the save failed).
    @MainActor
    func testFailedFinalSave_leavesTheSendAsRefreshDue_andTheNextRunRecordsIt() async throws {
        let alias = "alias.\(UUID().uuidString.prefix(8).lowercased())@example.com"
        addTeardownBlock {
            // The run hands its list to the process's alias managers.
            await AliasManager.shared.invalidate()
            await SendAsAliasManager.shared.invalidate()
        }
        // A deletion keeps the run whole: its final save is its only save.
        let slice = HistoryResponse(
            history: [
                HistoryRecord(
                    id: "5000",
                    messages: nil,
                    messagesAdded: nil,
                    messagesDeleted: [
                        HistoryMessageDeleted(message: MessageListItem(id: "m-unknown", threadId: "t-unknown"))
                    ],
                    labelsAdded: nil,
                    labelsRemoved: nil
                )
            ],
            nextPageToken: nil,
            historyId: "2000"
        )
        apiClient.setHistoryResponsesByPageToken([(pageToken: nil, response: slice)])
        apiClient.sendAsResponse = [
            SendAs(
                sendAsEmail: alias,
                displayName: nil,
                replyToAddress: nil,
                signature: nil,
                isPrimary: false,
                isDefault: false,
                treatAsAlias: true,
                verificationStatus: "accepted"
            )
        ]
        let refreshKey = "sendAsAliasesLastRefresh.\(Self.myEmail)"
        let failingContext = makeFailingSaveContext()
        let sawStagedListAtSaveTime = LockedFlag()
        failingContext.onSaveAttempt = { [weak failingContext] _ in
            guard let failingContext else { return }
            if failingContext.updatedObjects.contains(where: { ($0 as? Account)?.aliasesArray.contains(alias) == true }) {
                sawStagedListAtSaveTime.set()
            }
        }

        do {
            _ = try await makeOrchestrator(makeSyncContext: { failingContext }).performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )
            XCTFail("A failed final save must abort the run")
        } catch {
            // Expected: the scripted save failure surfaces as a thrown error.
        }

        XCTAssertEqual(apiClient.listSendAsCallCount, 1, "Positive control: the run fetched the list")
        XCTAssertTrue(sawStagedListAtSaveTime.value, "Positive control: the failed save is the one carrying the list")
        XCTAssertNil(defaults.object(forKey: refreshKey), "A list the save did not carry is no refresh")
        XCTAssertTrue(SendAsAliasRefreshPolicy(userDefaults: defaults).shouldRefresh(accountEmail: Self.myEmail))

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertEqual(apiClient.listSendAsCallCount, 2, "The next run fetches the list again")
        XCTAssertGreaterThan(defaults.double(forKey: refreshKey), 0)
        let storedAliases = try await fetchAccountAliases()
        XCTAssertTrue(storedAliases.contains(alias))
    }

    /// The missed-message check's resume cursor is written with the save that holds what
    /// its listing found, never at list time (architecture review 2026-11, sync-engine#6). A
    /// run that listed a capped page and then failed its final save leaves the cursor as it
    /// was, and the next run lists the window again from its newest page and then keeps a
    /// cursor at the page it did not reach.
    ///
    /// Revert-check: the `applyMissedMessageCursorUpdate` call in the run's `postSaveWrites`
    /// closure of `IncrementalSyncOrchestrator.performSync`, moved back to list time (applied in
    /// `SyncReconciliation.checkForMissedMessagesWithDiagnostics` as it returns): the failed
    /// run leaves a cursor at the second page.
    @MainActor
    func testFailedFinalSave_leavesTheMissedMessageCursorAsItWas_andTheNextRunListsTheWindowAgain() async throws {
        // A last sync just now: the check lists one capped page of 100. And label
        // reconciliation, which lists too, is not due.
        defaults.set(Date().timeIntervalSince1970, forKey: SyncConfig.lastSuccessfulSyncTimeKey)
        defaults.set(Date().timeIntervalSince1970, forKey: SyncConfig.lastReconciliationTimeKey)
        apiClient.paginatedListMessagesResponses = [
            "__first_page__": MessagesListResponse(
                messages: (1...100).map { MessageListItem(id: "listed-\($0)", threadId: "t-listed-\($0)") },
                nextPageToken: "listed-page-2",
                resultSizeEstimate: 200
            )
        ]
        // A deletion keeps the run whole: its final save is its only save.
        let slice = HistoryResponse(
            history: [
                HistoryRecord(
                    id: "5000",
                    messages: nil,
                    messagesAdded: nil,
                    messagesDeleted: [
                        HistoryMessageDeleted(message: MessageListItem(id: "m-unknown", threadId: "t-unknown"))
                    ],
                    labelsAdded: nil,
                    labelsRemoved: nil
                )
            ],
            nextPageToken: nil,
            historyId: "2000"
        )
        apiClient.setHistoryResponsesByPageToken([(pageToken: nil, response: slice)])
        let failingContext = makeFailingSaveContext()

        do {
            _ = try await makeOrchestrator(makeSyncContext: { failingContext }).performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )
            XCTFail("A failed final save must abort the run")
        } catch {
            // Expected: the scripted save failure surfaces as a thrown error.
        }

        XCTAssertEqual(apiClient.listMessagesCallCount, 1, "Positive control: the run listed the capped page")
        XCTAssertGreaterThanOrEqual(failingContext.saveAttempts, 1)
        XCTAssertNil(
            defaults.data(forKey: SyncConfig.missedMessageReconciliationCursorKey),
            "A listing the failed save did not carry moved the cursor"
        )

        apiClient.setHistoryResponsesByPageToken([(pageToken: nil, response: slice)])
        await ModificationTracker.shared.reset()
        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertEqual(apiClient.listMessagesCallCount, 2)
        XCTAssertNil(apiClient.listMessagesLastPageToken, "The next run lists the window from its newest page")
        let cursorData = try XCTUnwrap(defaults.data(forKey: SyncConfig.missedMessageReconciliationCursorKey))
        let cursors = try XCTUnwrap(JSONSerialization.jsonObject(with: cursorData) as? [[String: Any]])
        XCTAssertEqual(cursors.compactMap { $0["pageToken"] as? String }, ["listed-page-2"])
    }

    /// An app refresh's missed-message check is one list call of at most 100 IDs that
    /// resumes no stored cursor (architecture review 2026-11, background-energy#1): the up
    /// to five pages a capped window lists cannot fit the refresh's half minute. The page
    /// after its newest is kept beside the stored cursor, and the next larger sync lists
    /// both: the refresh recorded the sync, so that sync's own window starts at it, and
    /// nothing else would ever list the older page again.
    ///
    /// Revert-check: `listsNewestPageOnly: input.defersMissedMessageFetches` in
    /// `ReconciliationPhase.execute`, dropped: the refresh resumes the stored cursor (a
    /// second list call, at its page). Return `cursorUpdate: .unchanged` from
    /// `SyncReconciliation.fetchNewestPageOnly`'s capped page: the foreground sync never
    /// lists "listed-page-2" and "older-1" is never fetched.
    @MainActor
    func testAppRefresh_listsTheNewestPageOnly_andTheNextSyncListsItsOlderPages() async throws {
        defaults.set(Date().timeIntervalSince1970, forKey: SyncConfig.lastSuccessfulSyncTimeKey)
        let storedCursor = try JSONSerialization.data(withJSONObject: [[
            "query": "after:0 -label:spam -label:drafts -label:trash",
            "pageToken": "stored-page",
            "startedAt": Date().timeIntervalSince1970
        ]])
        defaults.set(storedCursor, forKey: SyncConfig.missedMessageReconciliationCursorKey)
        apiClient.paginatedListMessagesResponses = [
            "__first_page__": MessagesListResponse(
                messages: (1...100).map { MessageListItem(id: "listed-\($0)", threadId: "t-listed-\($0)") },
                nextPageToken: "listed-page-2",
                resultSizeEstimate: 300
            ),
            "stored-page": MessagesListResponse(
                messages: [MessageListItem(id: "resumed-1", threadId: "t-resumed-1")],
                nextPageToken: nil,
                resultSizeEstimate: 1
            ),
            "listed-page-2": MessagesListResponse(
                messages: [MessageListItem(id: "older-1", threadId: "t-older-1")],
                nextPageToken: nil,
                resultSizeEstimate: 1
            )
        ]
        apiClient.setHistoryResponsesByPageToken(makeSinglePageHistory(messageId: "m-new"))
        apiClient.getMessageResponses["m-new"] = makeFullMessage(id: "m-new")
        apiClient.getMessageResponses["older-1"] = makeFullMessage(id: "older-1")

        _ = try await makeOrchestrator().performSync(
            allowsExpensiveRecovery: false,
            allowsDeferrableWork: false,
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertEqual(apiClient.listMessagesCallCount, 1)
        XCTAssertNil(apiClient.listMessagesLastPageToken)
        XCTAssertLessThanOrEqual(apiClient.listMessagesLastMaxResults ?? .max, SyncConfig.reconciliationPageSize)
        XCTAssertEqual(deferredMissedIds()?.count, 100, "Positive control: the refresh deferred what it listed")
        let cursorData = try XCTUnwrap(defaults.data(forKey: SyncConfig.missedMessageReconciliationCursorKey))
        let cursors = try XCTUnwrap(JSONSerialization.jsonObject(with: cursorData) as? [[String: Any]])
        XCTAssertEqual(cursors.compactMap { $0["pageToken"] as? String }, ["stored-page", "listed-page-2"])

        // The next foreground sync, with label reconciliation not due, so the list calls
        // are the missed-message check's alone.
        defaults.set(Date().timeIntervalSince1970, forKey: SyncConfig.lastReconciliationTimeKey)
        await ModificationTracker.shared.reset()
        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertTrue(apiClient.listMessagesPageTokens.contains("listed-page-2"))
        XCTAssertTrue(apiClient.getMessageCalledIds.contains("older-1"), "The older page's missing message is fetched")
    }

    /// A run inside the send-as list's 24-hour interval fetches no list, so its commit
    /// records no refresh. Re-stamped by every run that saves, the interval would never
    /// end while the app syncs every minute, and the list would never be fetched again.
    ///
    /// Revert-check: the `if sendAsRefresh.stagedFetchedList` guard in the run's
    /// `postSaveWrites` closure of `IncrementalSyncOrchestrator.performSync` (made always true, the run
    /// re-stamps a refresh it did not make).
    @MainActor
    func testRunInsideTheSendAsInterval_recordsNoRefresh() async throws {
        addTeardownBlock {
            await AliasManager.shared.invalidate()
            await SendAsAliasManager.shared.invalidate()
        }
        apiClient.setHistoryResponsesByPageToken([(pageToken: nil, response: makeDeletionOnlySlice())])
        let refreshKey = "sendAsAliasesLastRefresh.\(Self.myEmail)"
        let lastRefresh = Date().addingTimeInterval(-60 * 60).timeIntervalSince1970
        defaults.set(lastRefresh, forKey: refreshKey)

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertEqual(apiClient.listSendAsCallCount, 0, "Positive control: inside the interval no list is fetched")
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "2000", "Positive control: the run saved and committed")
        XCTAssertEqual(
            defaults.double(forKey: refreshKey), lastRefresh,
            "A run that fetched no list must not move the refresh's time"
        )
    }

    /// A run whose `listSendAs` throws keeps the stored list, which it did not refresh,
    /// and records no refresh: the next run asks Gmail again.
    ///
    /// Revert-check: the `if sendAsRefresh.stagedFetchedList` guard in the run's
    /// `postSaveWrites` closure of `IncrementalSyncOrchestrator.performSync` (made always true, the failed
    /// fetch is recorded as a refresh and the list waits 24 hours).
    @MainActor
    func testRunWhoseSendAsFetchFails_recordsNoRefresh() async throws {
        addTeardownBlock {
            await AliasManager.shared.invalidate()
            await SendAsAliasManager.shared.invalidate()
        }
        apiClient.setHistoryResponsesByPageToken([(pageToken: nil, response: makeDeletionOnlySlice())])
        apiClient.listSendAsError = APIError.timeout
        let refreshKey = "sendAsAliasesLastRefresh.\(Self.myEmail)"
        XCTAssertNil(defaults.object(forKey: refreshKey), "Precondition: the refresh is due")

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertEqual(apiClient.listSendAsCallCount, 1, "Positive control: the run asked for the list")
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "2000", "Positive control: the run saved and committed")
        XCTAssertNil(defaults.object(forKey: refreshKey), "A failed fetch is no refresh")
        XCTAssertTrue(SendAsAliasRefreshPolicy(userDefaults: defaults).shouldRefresh(accountEmail: Self.myEmail))
    }

    /// A slice whose one record deletes a message the store never had: the run saves and
    /// advances, and its final save is its only save.
    private func makeDeletionOnlySlice() -> HistoryResponse {
        HistoryResponse(
            history: [
                HistoryRecord(
                    id: "5000",
                    messages: nil,
                    messagesAdded: nil,
                    messagesDeleted: [
                        HistoryMessageDeleted(message: MessageListItem(id: "m-unknown", threadId: "t-unknown"))
                    ],
                    labelsAdded: nil,
                    labelsRemoved: nil
                )
            ],
            nextPageToken: nil,
            historyId: "2000"
        )
    }

    /// A final save that fails commits nothing through the run's `SyncRunCommit`:
    /// not the cursor, not the failure tracker's success, and the run's
    /// `ModificationTracker` transaction is rolled back rather than left open
    /// (architecture review 2026-11, sync-engine#6, step 3).
    ///
    /// Revert-check: the `runCommit.rollBackUnlessCommitted()` in the last `catch`
    /// of `IncrementalSyncOrchestrator.performSyncWithinWaitBudget`: the run's
    /// transaction is left open.
    @MainActor
    func testIncrementalRunCommit_finalSaveFails_commitsNothingAndRollsTheRunBack() async throws {
        apiClient.setHistoryResponsesByPageToken([(pageToken: nil, response: makeDeletionOnlySlice())])
        let failingContext = CursorSaveFailingContext(
            coordinator: testStack.persistentContainer.persistentStoreCoordinator
        )

        let sut = makeOrchestrator(makeSyncContext: { failingContext })
        do {
            _ = try await sut.performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )
            XCTFail("A failed final save must abort the run")
        } catch {
            // Expected: the final save, carrying the cursor, failed.
        }

        XCTAssertEqual(failingContext.failedSaves, 1, "Positive control: the save carrying the cursor was attempted")
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, Self.startingHistoryId, "The cursor staged into the failed save reached the store")
        let lastSuccess = await failureTracker.lastSuccessfulSyncTime
        XCTAssertNil(lastSuccess, "The tracker's success ran after a failed save")
        let transactions = await ModificationTracker.shared.transactionCount
        XCTAssertEqual(transactions, 0, "The run's transaction was not rolled back")
    }

    /// History recovery's final save that fails commits nothing through its
    /// `SyncRunCommit` (sync-engine#6, step 3): the page it saved stays, and the
    /// cursor, the window's clearing, the owed repair and the tracker's success
    /// do not land; its transaction is rolled back.
    ///
    /// Revert-check: the `runCommit.rollBackUnlessCommitted()` in the `catch` of
    /// `IncrementalSyncOrchestrator.performHistoryRecoverySync`: the recovery's
    /// transaction is left open.
    @MainActor
    func testHistoryRecoveryRunCommit_finalSaveFails_commitsNothingAndRollsTheRunBack() async throws {
        apiClient.listHistoryError = APIError.historyIdExpired
        apiClient.listMessagesResponse = MessagesListResponse(
            messages: [MessageListItem(id: "m-rec", threadId: "t-m-rec")],
            nextPageToken: nil,
            resultSizeEstimate: 1
        )
        apiClient.getMessageResponses["m-rec"] = makeFullMessage(id: "m-rec")
        apiClient.profileResponse = GmailProfile(
            emailAddress: Self.myEmail,
            messagesTotal: 1,
            threadsTotal: 1,
            historyId: "7777"
        )
        let failingContext = CursorSaveFailingContext(
            coordinator: testStack.persistentContainer.persistentStoreCoordinator
        )

        let sut = makeOrchestrator(makeSyncContext: { failingContext })
        do {
            _ = try await sut.performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )
            XCTFail("A failed recovery final save must abort the run")
        } catch {
            // Expected: the final save, carrying the cursor, failed.
        }

        XCTAssertEqual(failingContext.failedSaves, 1, "Positive control: the save carrying the cursor was attempted")
        let recovered = await messageExists(id: "m-rec")
        XCTAssertTrue(recovered, "Positive control: the page's save landed before the final save failed")
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, Self.startingHistoryId, "The watermark staged into the failed save reached the store")
        let lastSuccess = await failureTracker.lastSuccessfulSyncTime
        XCTAssertNil(lastSuccess, "The tracker's success ran after a failed save")
        let readContext = coreDataStack.newBackgroundContext()
        let window = try await SyncWindowCheckpointStore.historyRecovery.load(
            accountEmail: Self.myEmail,
            in: readContext
        )
        XCTAssertNotNil(window, "The window's clearing staged into the failed save reached the store")
        let owedRepair = try await HistoryRecoveryRepairCheckpointStore().load(
            accountEmail: Self.myEmail,
            in: readContext
        )
        XCTAssertNil(owedRepair, "The repair staged into the failed save is owed")
        let transactions = await ModificationTracker.shared.transactionCount
        XCTAssertEqual(transactions, 0, "The recovery's transaction was not rolled back")
    }

    /// The failure-side mirror of testFailingRunCommitsDeferredLedgerRowsWithFrozenCursor:
    /// when the final save fails, the staged deferred rows die with the
    /// context (nothing reaches the store), including its checkpointed strike.
    @MainActor
    func testFailedFinalSaveDiscardsStagedDeferredRows() async throws {
        apiClient.setHistoryResponsesByPageToken([
            (
                pageToken: nil,
                response: HistoryResponse(
                    history: [
                        HistoryRecord(
                            id: "5000",
                            messages: nil,
                            messagesAdded: [HistoryMessageAdded(message: makeHistoryStub(id: "m-bad"))],
                            messagesDeleted: [
                                HistoryMessageDeleted(
                                    message: MessageListItem(id: "m-unknown", threadId: "t-unknown")
                                )
                            ],
                            labelsAdded: nil,
                            labelsRemoved: nil
                        )
                    ],
                    nextPageToken: nil,
                    historyId: "2000"
                )
            )
        ])
        apiClient.getMessageErrors["m-bad"] = APIError.timeout
        let failingContext = makeFailingSaveContext()

        let sut = makeOrchestrator(makeSyncContext: { failingContext })
        do {
            _ = try await sut.performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )
            XCTFail("A failed final save must abort the run")
        } catch {
            // Expected: the scripted save failure surfaces as a thrown error.
        }

        XCTAssertGreaterThanOrEqual(failingContext.saveAttempts, 1, "Positive control: the final save must have been attempted")
        let rows = await fetchLedgerRows()
        XCTAssertTrue(
            rows.isEmpty,
            "Deferred rows staged into a failed save must die with the context"
        )
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, Self.startingHistoryId)
        let consecutive = await failureTracker.consecutiveFailureCount
        XCTAssertEqual(
            consecutive, 0,
            "The retired UserDefaults counter must not change before a failed save"
        )
        let failedStrikeCheckpoint = try await fetchHistoryCheckpoint()
        XCTAssertNil(failedStrikeCheckpoint)
        let failedDurableFailureCount = try await fetchFailureCounter()
        XCTAssertNil(failedDurableFailureCount, "The durable strike dies with the failed save")
        let lastSuccess = await failureTracker.lastSuccessfulSyncTime
        XCTAssertNil(lastSuccess)
    }

    /// A run whose slice admits the intermediate flush rolls each touched
    /// conversation up there, and the final save rolls up only what was
    /// tracked after the flush (architecture review 2026-11, data-model#4).
    /// Until 2026-11-28 the flush read the tracker without claiming, and the
    /// final save fetched the same conversations again with every message and
    /// its labels prefetched.
    ///
    /// Revert-check: `claimPendingConversationUpdates` at the intermediate
    /// flush (`SyncRunCommit.saveIntermediate(.rollupsAndNames)`, which
    /// `IncrementalSyncOrchestrator.performSync` asks for). Put back the reads
    /// (`modifiedConversations`, `displayNameOnlyConversations`) and the
    /// conversation is fetched for a rollup twice.
    @MainActor
    func testIntermediateFlush_rollsEachConversationUpOnce_notAgainAtTheFinalSave() async throws {
        apiClient.setHistoryResponsesByPageToken([
            (
                pageToken: nil,
                response: HistoryResponse(
                    history: [Self.flushRecord(adding: "m-flush")],
                    nextPageToken: nil,
                    historyId: "2000"
                )
            )
        ])
        apiClient.getMessageResponses["m-flush"] = makeFullMessage(id: "m-flush")
        XCTAssertTrue(
            IncrementalSyncOrchestrator.allowsIntermediateContextSaves(for: [Self.flushRecord(adding: "m-flush")]),
            "The fixture's slice no longer admits the flush, so the count below proves nothing"
        )
        let context = RollupFetchRecordingContext(
            coordinator: testStack.persistentContainer.persistentStoreCoordinator
        )

        _ = try await makeOrchestrator(makeSyncContext: { context }).performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "2000")
        let conversationID = try await context.perform {
            let request = Message.fetchRequest()
            request.predicate = MessagePredicates.id("m-flush")
            return try XCTUnwrap(try context.fetch(request).first?.conversation?.objectID)
        }
        XCTAssertEqual(
            context.walkCount(naming: conversationID),
            1,
            "The conversation was rolled up at the flush and again at the final save"
        )
        XCTAssertGreaterThanOrEqual(context.saveCount, 2, "The flush's save and the final save")
    }

    private static func flushRecord(adding messageID: String) -> HistoryRecord {
        HistoryRecord(
            id: "5000",
            messages: nil,
            messagesAdded: [HistoryMessageAdded(message: GmailMessage(
                id: messageID,
                threadId: "t-\(messageID)",
                labelIds: ["INBOX"],
                snippet: nil,
                historyId: nil,
                internalDate: nil,
                payload: nil,
                sizeEstimate: nil
            ))],
            messagesDeleted: nil,
            labelsAdded: nil,
            labelsRemoved: nil
        )
    }

    /// A rollup at the flush that cannot read its conversations applies
    /// nothing, and what the flush claimed is tracked again, so the final save
    /// rolls it up. Here Gmail archived a chat's only INBOX message elsewhere:
    /// label processing moves only the unread count, so without the final
    /// save's rollup the chat stayed in the inbox with no INBOX message.
    ///
    /// Revert-check: the re-tracking after a failed
    /// `updateRollupsForModifiedConversations` at the intermediate flush
    /// (`SyncRunCommit.saveIntermediate(.rollupsAndNames)`). Without it the
    /// final save skips the conversation and `hasInbox` stays true.
    @MainActor
    func testIntermediateFlush_rollupReadFails_theFinalSaveRollsTheConversationUp() async throws {
        let conversationID = try await seedInboxConversation(messageID: "m-archived-elsewhere")
        let record = HistoryRecord(
            id: "5000",
            messages: nil,
            messagesAdded: nil,
            messagesDeleted: nil,
            labelsAdded: nil,
            labelsRemoved: [HistoryLabelRemoved(
                message: MessageListItem(id: "m-archived-elsewhere", threadId: nil),
                labelIds: ["INBOX"]
            )]
        )
        XCTAssertTrue(IncrementalSyncOrchestrator.allowsIntermediateContextSaves(for: [record]))
        apiClient.setHistoryResponsesByPageToken([
            (pageToken: nil, response: HistoryResponse(history: [record], nextPageToken: nil, historyId: "2000"))
        ])
        let context = RollupFetchRecordingContext(
            coordinator: testStack.persistentContainer.persistentStoreCoordinator,
            failsFirstWalkNaming: conversationID
        )

        _ = try await makeOrchestrator(makeSyncContext: { context }).performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertEqual(context.failedWalkCount, 1, "The flush's rollup read did not fail")
        XCTAssertEqual(context.walkCount(naming: conversationID), 1, "The final save did not roll it up")
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "2000")
        let readContext = coreDataStack.newBackgroundContext()
        let hasInbox = try await readContext.perform {
            try XCTUnwrap(readContext.existingObject(with: conversationID) as? Conversation).hasInbox
        }
        XCTAssertFalse(hasInbox, "The chat is still in the inbox with no INBOX message")
    }

    /// A name refresh at the flush that cannot read its conversations applies
    /// nothing, and what the flush claimed is tracked again, so the final save
    /// renames it. Here a refetch names Bob, whose stored Person had no name,
    /// and the group he is in is a name refresh of its own.
    ///
    /// Revert-check: the re-tracking after a failed
    /// `updateConversationDisplayNames` at the intermediate flush
    /// (`SyncRunCommit.saveIntermediate(.rollupsAndNames)`,
    /// `trackDisplayNameOnlyConversations`). Without it the final save
    /// skips the group and its title stays stale.
    @MainActor
    func testIntermediateFlush_nameRefreshReadFails_theFinalSaveRenamesTheConversation() async throws {
        let groupID = try await seedGroupWithAnUnnamedMember()
        let record = Self.flushRecord(adding: "m-from-bob")
        XCTAssertTrue(IncrementalSyncOrchestrator.allowsIntermediateContextSaves(for: [record]))
        apiClient.setHistoryResponsesByPageToken([
            (pageToken: nil, response: HistoryResponse(history: [record], nextPageToken: nil, historyId: "2000"))
        ])
        apiClient.getMessageResponses["m-from-bob"] = GmailMessageBuilder()
            .withId("m-from-bob")
            .withThreadId("t-m-from-bob")
            .withLabels(["INBOX"])
            .withFrom("bob@example.com", name: "Bob Jones")
            .withTo([Self.myEmail])
            .withSubject("Subject m-from-bob")
            .withSnippet("Snippet m-from-bob")
            .build()
        let context = RollupFetchRecordingContext(
            coordinator: testStack.persistentContainer.persistentStoreCoordinator,
            failsFirstWalkNaming: groupID
        )

        _ = try await makeOrchestrator(makeSyncContext: { context }).performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertEqual(context.failedWalkCount, 1, "The flush's name refresh did not fail")
        XCTAssertEqual(context.walkCount(naming: groupID), 1, "The final save did not rename it")
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "2000")
        let readContext = coreDataStack.newBackgroundContext()
        let title = try await readContext.perform {
            try XCTUnwrap(readContext.existingObject(with: groupID) as? Conversation).displayName
        }
        XCTAssertNotEqual(title, Self.staleGroupTitle, "The group kept its stale title")
        XCTAssertTrue(title?.contains("Bob") == true, "The group's title does not name Bob: \(title ?? "nil")")
    }

    private static let staleGroupTitle = "A stale group title"

    /// A stored message from Bob in a chat of its own, Bob's Person with no
    /// name, and a group of Bob and Carol with a stale stored title. A refetch
    /// of the message that names Bob makes the group a name refresh of its
    /// own. The message has no participant rows, so the refetch does not
    /// re-home it. Returns the group's objectID.
    private func seedGroupWithAnUnnamedMember() async throws -> NSManagedObjectID {
        let context = coreDataStack.newBackgroundContext()
        let groupID = try await context.perform {
            let inbox = LabelBuilder.inboxLabel(in: context)
            let bob = PersonBuilder().withEmail("bob@example.com").noDisplayName().build(in: context)
            let carol = PersonBuilder().withEmail("carol@example.com").withDisplayName("Carol King").build(in: context)
            let direct = ConversationBuilder()
                .withParticipantHash("p|bob-direct")
                .hasInboxMessages(true)
                .visible()
                .build(in: context)
            let message = MessageBuilder()
                .withId("m-from-bob")
                .withDate(Date().addingTimeInterval(-60 * 86_400))
                .withSender(email: "bob@example.com")
                .inConversation(direct)
                .build(in: context)
            message.addToLabels(inbox)
            let group = ConversationBuilder().withParticipantHash("p|bob-carol").visible().build(in: context)
            for person in [bob, carol] {
                let participant = context.insertTestObject(ConversationParticipant.self)
                participant.id = UUID()
                participant.participantRole = .normal
                participant.person = person
                participant.conversation = group
            }
            // A message keeps the group from the cleanup of empty
            // conversations.
            let groupMessage = MessageBuilder()
                .withId("m-in-group")
                .withDate(Date().addingTimeInterval(-60 * 86_400))
                .withSender(email: "carol@example.com", name: "Carol King")
                .inConversation(group)
                .build(in: context)
            groupMessage.addToLabels(inbox)
            group.displayName = Self.staleGroupTitle
            try context.obtainPermanentIDs(for: [group])
            return group.objectID
        }
        try await coreDataStack.saveAsync(context: context)
        return groupID
    }

    /// A history recovery whose page rollup cannot read its conversations
    /// applies nothing, and what the page claimed is tracked again, so the
    /// recovery's final save rolls it up. Here the recovery refetches a stored
    /// INBOX message that Gmail now has archived: the update path moves only
    /// the unread count, so without the final save's rollup the chat stayed in
    /// the inbox with no INBOX message.
    ///
    /// Revert-check: the re-tracking after a failed
    /// `updateRollupsForModifiedConversations` in a page's save
    /// (`SyncRunCommit.saveIntermediate(.pageRollups)`, which the page
    /// completion of `PagedSyncListingAttempt.listRemainingPages` asks for,
    /// for the recovery as for initial sync).
    /// Without it the final save skips the conversation and `hasInbox` stays
    /// true.
    @MainActor
    func testRecoveryPageRollupReadFails_theFinalSaveRollsTheConversationUp() async throws {
        let conversationID = try await seedInboxConversation(messageID: "m-rec")
        apiClient.listHistoryError = APIError.historyIdExpired
        apiClient.listMessagesResponse = MessagesListResponse(
            messages: [MessageListItem(id: "m-rec", threadId: "t-m-rec")],
            nextPageToken: nil,
            resultSizeEstimate: 1
        )
        apiClient.getMessageResponses["m-rec"] = GmailMessageBuilder()
            .withId("m-rec")
            .withThreadId("t-m-rec")
            .withLabels([])
            .withFrom("alice@example.com", name: "Alice Smith")
            .withTo([Self.myEmail])
            .withSubject("Subject m-rec")
            .withSnippet("Snippet m-rec")
            .build()
        apiClient.profileResponse = GmailProfile(
            emailAddress: Self.myEmail,
            messagesTotal: 1,
            threadsTotal: 1,
            historyId: "7777"
        )
        let context = RollupFetchRecordingContext(
            coordinator: testStack.persistentContainer.persistentStoreCoordinator,
            failsFirstWalkNaming: conversationID
        )

        _ = try await makeOrchestrator(makeSyncContext: { context }).performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertEqual(context.failedWalkCount, 1, "The page's rollup read did not fail")
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "7777")
        XCTAssertEqual(context.walkCount(naming: conversationID), 1, "The final save did not roll it up")
        let readContext = coreDataStack.newBackgroundContext()
        let (hasInbox, messageConversationID) = try await readContext.perform {
            let request = Message.fetchRequest()
            request.predicate = MessagePredicates.id("m-rec")
            let message = try XCTUnwrap(try readContext.fetch(request).first)
            let conversation = try XCTUnwrap(readContext.existingObject(with: conversationID) as? Conversation)
            return (conversation.hasInbox, message.conversation?.objectID)
        }
        XCTAssertEqual(messageConversationID, conversationID, "The refetch moved the message")
        XCTAssertFalse(hasInbox, "The chat is still in the inbox with no INBOX message")
    }

    /// A stored conversation whose rollup still says it is in the inbox though its only message
    /// carries no INBOX label: what a held run that threw after its batch save leaves.
    private func seedConversationLeftInTheInbox(messageID: String) async throws -> NSManagedObjectID {
        let context = coreDataStack.newBackgroundContext()
        let conversationID = try await context.perform {
            let conversation = ConversationBuilder()
                .withParticipantHash("p|left-in-the-inbox")
                .hasInboxMessages(true)
                .visible()
                .build(in: context)
            let message = MessageBuilder()
                .withId(messageID)
                .withDate(Date().addingTimeInterval(-60 * 86_400))
                .inConversation(conversation)
                .build(in: context)
            message.hasInboxLabel = false
            conversation.lastMessageDate = message.internalDate
            conversation.latestInboxDate = message.internalDate
            try context.obtainPermanentIDs(for: [conversation])
            return conversation.objectID
        }
        try await coreDataStack.saveAsync(context: context)
        return conversationID
    }

    /// A stored conversation in the inbox whose only message carries INBOX,
    /// dated well before any reconciliation window.
    private func seedInboxConversation(messageID: String) async throws -> NSManagedObjectID {
        let context = coreDataStack.newBackgroundContext()
        let conversationID = try await context.perform {
            let inbox = LabelBuilder.inboxLabel(in: context)
            let conversation = ConversationBuilder()
                .withParticipantHash("p|archived-elsewhere")
                .hasInboxMessages(true)
                .visible()
                .build(in: context)
            let message = MessageBuilder()
                .withId(messageID)
                .withDate(Date().addingTimeInterval(-60 * 86_400))
                .inConversation(conversation)
                .build(in: context)
            message.addToLabels(inbox)
            conversation.lastMessageDate = message.internalDate
            conversation.latestInboxDate = message.internalDate
            try context.obtainPermanentIDs(for: [conversation])
            return conversation.objectID
        }
        try await coreDataStack.saveAsync(context: context)
        return conversationID
    }

    @MainActor
    func testFailedContinuationSaveRetainsPriorTokenCounterAndCursor() async throws {
        try await seedHistoryCheckpoint(pageToken: "p-old")
        try await seedFailureCounter(2)
        apiClient.setHistoryResponsesByPageToken([
            (
                pageToken: "p-old",
                response: makeDeletionHistoryResponse(
                    nextPageToken: "p-new",
                    historyId: "2000"
                )
            )
        ])
        let failingContext = makeFailingSaveContext()

        do {
            _ = try await makeOrchestrator(makeSyncContext: { failingContext }).performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )
            XCTFail("Expected the final save to fail")
        } catch {
            // Expected.
        }

        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, Self.startingHistoryId)
        let checkpoint = try await fetchHistoryCheckpoint()
        XCTAssertEqual(checkpoint?.pageToken, "p-old")
        let durableFailureCount = try await fetchFailureCounter()
        XCTAssertEqual(durableFailureCount, 2)
    }

    @MainActor
    func testFailedTerminalSaveRetainsPriorTokenCounterAndCursor() async throws {
        try await seedHistoryCheckpoint(pageToken: "p-old")
        try await seedFailureCounter(2)
        apiClient.setHistoryResponsesByPageToken([
            (
                pageToken: "p-old",
                response: makeDeletionHistoryResponse(
                    nextPageToken: nil,
                    historyId: "2000"
                )
            )
        ])
        let failingContext = makeFailingSaveContext()

        do {
            _ = try await makeOrchestrator(makeSyncContext: { failingContext }).performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )
            XCTFail("Expected the final save to fail")
        } catch {
            // Expected.
        }

        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, Self.startingHistoryId)
        let checkpoint = try await fetchHistoryCheckpoint()
        XCTAssertEqual(checkpoint?.pageToken, "p-old")
        let durableFailureCount = try await fetchFailureCounter()
        XCTAssertEqual(durableFailureCount, 2)
    }

    @MainActor
    func testFailedSaveKeepsLegacyCounterAvailableForMigrationRetry() async throws {
        defaults.set(
            SyncConfig.maxConsecutiveSyncFailures - 1,
            forKey: SyncConfig.consecutiveFailuresKey
        )
        apiClient.setHistoryResponsesByPageToken([
            (
                pageToken: nil,
                response: HistoryResponse(
                    history: [
                        HistoryRecord(
                            id: "5000",
                            messages: nil,
                            messagesAdded: [HistoryMessageAdded(message: makeHistoryStub(id: "m-bad"))],
                            messagesDeleted: [
                                HistoryMessageDeleted(
                                    message: MessageListItem(id: "m-unknown", threadId: "t-unknown")
                                )
                            ],
                            labelsAdded: nil,
                            labelsRemoved: nil
                        )
                    ],
                    nextPageToken: nil,
                    historyId: "2000"
                )
            )
        ])
        apiClient.getMessageErrors["m-bad"] = APIError.timeout
        let failingContext = makeFailingSaveContext()

        do {
            _ = try await makeOrchestrator(makeSyncContext: { failingContext }).performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )
            XCTFail("Expected the final save to fail")
        } catch {
            // Expected.
        }

        XCTAssertEqual(
            defaults.integer(forKey: SyncConfig.consecutiveFailuresKey),
            SyncConfig.maxConsecutiveSyncFailures - 1
        )
        let durableFailureCount = try await fetchFailureCounter()
        XCTAssertNil(durableFailureCount, "The unsaved migration row must roll back")
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, Self.startingHistoryId)
        let ledgerRows = await fetchLedgerRows()
        XCTAssertTrue(ledgerRows.isEmpty)
    }

    @MainActor
    func testCancellationDuringMessageFetchRetainsCheckpointAndFreshRunResumes() async throws {
        try await seedHistoryCheckpoint(pageToken: "p-old")
        try await seedFailureCounter(1)
        apiClient.setHistoryResponsesByPageToken([
            (
                pageToken: "p-old",
                response: HistoryResponse(
                    history: [
                        HistoryRecord(
                            id: "5000",
                            messages: nil,
                            messagesAdded: [HistoryMessageAdded(message: makeHistoryStub(id: "m-slow"))],
                            messagesDeleted: nil,
                            labelsAdded: nil,
                            labelsRemoved: nil
                        )
                    ],
                    nextPageToken: nil,
                    historyId: "2000"
                )
            )
        ])
        apiClient.getMessageResponses["m-slow"] = makeFullMessage(id: "m-slow")
        apiClient.artificialDelay = 0.25

        let task = Task {
            try await makeOrchestrator().performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )
        }
        for _ in 0..<100 where apiClient.getMessageCallCountSnapshot() == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertGreaterThan(
            apiClient.getMessageCallCountSnapshot(),
            0,
            "The cancellation must occur during message fan-out"
        )
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        var checkpoint = try await fetchHistoryCheckpoint()
        XCTAssertEqual(checkpoint?.pageToken, "p-old")
        var durableFailureCount = try await fetchFailureCounter()
        XCTAssertEqual(durableFailureCount, 1)
        var historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, Self.startingHistoryId)

        apiClient.artificialDelay = 0
        failureTracker = SyncFailureTracker(defaults: defaults, coreDataStack: coreDataStack)
        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertEqual(apiClient.listHistoryCalls.last?.pageToken, "p-old")
        checkpoint = try await fetchHistoryCheckpoint()
        XCTAssertNil(checkpoint)
        durableFailureCount = try await fetchFailureCounter()
        XCTAssertEqual(durableFailureCount, 0)
        historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "2000")
    }

    /// The escape hatch's atomicity contract: at the threshold, the cursor
    /// advance and the deferred→abandoned transition commit in one save, and
    /// the counters reset only afterwards.
    @MainActor
    func testEscapeHatchCommitsAbandonmentWithAdvancedCursor() async throws {
        try await seedFailureCounter(SyncConfig.maxConsecutiveSyncFailures - 1)
        apiClient.setHistoryResponsesByPageToken(makeSinglePageHistory(messageId: "m-stuck"))
        apiClient.getMessageErrors["m-stuck"] = APIError.timeout

        let abandonedNotification = expectation(forNotification: .syncMessagesAbandoned, object: nil) { note in
            (note.userInfo?["count"] as? Int) == 1
        }

        let sut = makeOrchestrator()
        _ = try await sut.performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        await fulfillment(of: [abandonedNotification], timeout: 5)

        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "2000", "The escape hatch must advance at the threshold")
        let rows = await fetchLedgerRows()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.gmailMessageId, "m-stuck")
        XCTAssertEqual(
            rows.first?.state, AbandonedSyncMessage.State.abandoned.rawValue,
            "The skipped ID must be durably abandoned in the same run that advanced past it"
        )
        let consecutive = await failureTracker.consecutiveFailureCount
        XCTAssertEqual(consecutive, 0)
        let escapedCheckpoint = try await fetchHistoryCheckpoint()
        XCTAssertNil(escapedCheckpoint)
        let escapedFailureCount = try await fetchFailureCounter()
        XCTAssertEqual(escapedFailureCount, 0)
    }

    /// The runs are a strike spacing apart (`SyncFailureStrikePolicy`): the
    /// strikes counted here are the ones `testBackToBackFailingRuns_withinTheStrikeSpacing_holdAtOneStrike`
    /// shows a chain of runs does not spend.
    @MainActor
    func testFailureCounterSurvivesFreshTrackersAndAdvancesOnlyAtThreshold() async throws {
        apiClient.setHistoryResponsesByPageToken(makeSinglePageHistory(messageId: "m-stuck"))
        apiClient.getMessageErrors["m-stuck"] = APIError.timeout
        for expectedCount in 1..<SyncConfig.maxConsecutiveSyncFailures {
            strikeClock.advance(by: SyncConfig.minimumSyncFailureStrikeSpacing)
            failureTracker = SyncFailureTracker(defaults: defaults, coreDataStack: coreDataStack)
            _ = try await makeOrchestrator().performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )

            let checkpoint = try await fetchHistoryCheckpoint()
            XCTAssertNil(checkpoint)
            let durableFailureCount = try await fetchFailureCounter()
            XCTAssertEqual(durableFailureCount, expectedCount)
            let historyId = await fetchAccountHistoryId()
            XCTAssertEqual(historyId, Self.startingHistoryId)
            let legacyCount = await failureTracker.consecutiveFailureCount
            XCTAssertEqual(legacyCount, 0, "The pre-v3 counter is retired after the first durable save")
        }

        let abandonedNotification = expectation(
            forNotification: .syncMessagesAbandoned,
            object: nil
        ) { note in
            (note.userInfo?["count"] as? Int) == 1
        }
        strikeClock.advance(by: SyncConfig.minimumSyncFailureStrikeSpacing)
        failureTracker = SyncFailureTracker(defaults: defaults, coreDataStack: coreDataStack)
        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )
        await fulfillment(of: [abandonedNotification], timeout: 5)

        let terminalHistoryId = await fetchAccountHistoryId()
        XCTAssertEqual(terminalHistoryId, "2000")
        let terminalCheckpoint = try await fetchHistoryCheckpoint()
        XCTAssertNil(terminalCheckpoint)
        let terminalFailureCount = try await fetchFailureCounter()
        XCTAssertEqual(terminalFailureCount, 0)
        let rows = await fetchLedgerRows()
        XCTAssertEqual(rows.first?.state, AbandonedSyncMessage.State.abandoned.rawValue)
    }

    /// A chain of failing runs inside one strike spacing spends one strike, not
    /// three (architecture review 2026-11, sync-engine#2): the cursor holds, the
    /// IDs stay deferred and nothing is abandoned. Once the spacing has passed,
    /// each failing run is a strike again, with transient errors not exempted,
    /// and the third reaches the escape hatch.
    ///
    /// Revert-check: `return elapsed >= minimum` in
    /// `SyncFailureStrikePolicy.countsAsStrike` set to `return true`. The third
    /// back-to-back run then abandons `m-stuck` and advances the cursor.
    @MainActor
    func testBackToBackFailingRuns_withinTheStrikeSpacing_holdAtOneStrike() async throws {
        apiClient.setHistoryResponsesByPageToken(makeSinglePageHistory(messageId: "m-stuck"))
        apiClient.getMessageErrors["m-stuck"] = APIError.timeout
        let firstStrikeAt = strikeClock.now()

        for run in 1...SyncConfig.maxConsecutiveSyncFailures {
            let result = try await makeOrchestrator().performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )
            XCTAssertTrue(result.needsFollowUp, "run \(run)")
            let strikes = try await fetchFailureStrikes()
            XCTAssertEqual(strikes?.count, 1, "Runs within the spacing spend no further strike (run \(run))")
            XCTAssertEqual(strikes?.lastStrikeAt, firstStrikeAt, "run \(run)")
            let historyId = await fetchAccountHistoryId()
            XCTAssertEqual(historyId, Self.startingHistoryId, "run \(run)")
            let rows = await fetchLedgerRows()
            XCTAssertEqual(rows.map(\.state), [AbandonedSyncMessage.State.deferred.rawValue], "run \(run)")
            strikeClock.advance(by: SyncConfig.minimumSyncFailureStrikeSpacing / 4)
        }

        // Three quarters of the spacing have passed since the first strike.
        strikeClock.advance(by: SyncConfig.minimumSyncFailureStrikeSpacing / 4)
        let secondStrikeAt = strikeClock.now()
        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )
        let secondStrikes = try await fetchFailureStrikes()
        XCTAssertEqual(secondStrikes?.count, 2)
        XCTAssertEqual(secondStrikes?.lastStrikeAt, secondStrikeAt)

        let abandonedNotification = expectation(forNotification: .syncMessagesAbandoned, object: nil) { note in
            (note.userInfo?["count"] as? Int) == 1
        }
        strikeClock.advance(by: SyncConfig.minimumSyncFailureStrikeSpacing)
        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )
        await fulfillment(of: [abandonedNotification], timeout: 5)

        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "2000", "The third spaced strike reaches the escape hatch")
        let terminalStrikes = try await fetchFailureStrikes()
        XCTAssertEqual(terminalStrikes, SyncFailureStrikes.cleared, "An advance clears the count and its time")
        let rows = await fetchLedgerRows()
        XCTAssertEqual(rows.map(\.state), [AbandonedSyncMessage.State.abandoned.rawValue])
    }

    /// A clock that reads earlier than the last strike counts a strike: a
    /// device clock set back by hours would otherwise keep every failing run
    /// "too soon" until it caught up, and the hold would be the wedge the
    /// escape hatch exists to prevent.
    ///
    /// Revert-check: the `elapsed >= 0` term in
    /// `SyncFailureStrikePolicy.countsAsStrike`. The count then stays at 1.
    @MainActor
    func testFailingRun_withTheClockBehindTheLastStrike_countsAStrike() async throws {
        try await seedFailureCounter(1, lastStrikeAt: strikeClock.now().addingTimeInterval(3_600))
        apiClient.setHistoryResponsesByPageToken(makeSinglePageHistory(messageId: "m-stuck"))
        apiClient.getMessageErrors["m-stuck"] = APIError.timeout

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        let strikes = try await fetchFailureStrikes()
        XCTAssertEqual(strikes, SyncFailureStrikes(count: 2, lastStrikeAt: strikeClock.now()))
    }

    /// A counter an earlier build wrote has no strike time, and the next
    /// failing run counts: here it is the third and abandons.
    ///
    /// Revert-check: `guard let lastStrikeAt else { return true }` in
    /// `SyncFailureStrikePolicy.countsAsStrike` set to return false. The run
    /// then holds at two strikes.
    @MainActor
    func testFailingRun_afterACounterWithNoStrikeTime_countsAStrike() async throws {
        try await seedFailureCounter(SyncConfig.maxConsecutiveSyncFailures - 1)
        apiClient.setHistoryResponsesByPageToken(makeSinglePageHistory(messageId: "m-stuck"))
        apiClient.getMessageErrors["m-stuck"] = APIError.serverError(503)

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "2000", "A 5xx is a strike like any other failure")
        let rows = await fetchLedgerRows()
        XCTAssertEqual(rows.map(\.state), [AbandonedSyncMessage.State.abandoned.rawValue])
    }

    @MainActor
    func testLegacyCounterImportsOnceAndParticipatesInAtomicEscape() async throws {
        defaults.set(
            SyncConfig.maxConsecutiveSyncFailures - 1,
            forKey: SyncConfig.consecutiveFailuresKey
        )
        apiClient.setHistoryResponsesByPageToken(makeSinglePageHistory(messageId: "m-legacy-stuck"))
        apiClient.getMessageErrors["m-legacy-stuck"] = APIError.timeout

        let abandonedNotification = expectation(
            forNotification: .syncMessagesAbandoned,
            object: nil
        ) { note in
            (note.userInfo?["count"] as? Int) == 1
        }
        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )
        await fulfillment(of: [abandonedNotification], timeout: 5)

        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "2000")
        let durableFailureCount = try await fetchFailureCounter()
        XCTAssertEqual(durableFailureCount, 0)
        XCTAssertNil(
            defaults.object(forKey: SyncConfig.consecutiveFailuresKey),
            "Legacy state is removed only after the durable counter transaction saves"
        )
        let rows = await fetchLedgerRows()
        XCTAssertEqual(rows.first?.state, AbandonedSyncMessage.State.abandoned.rawValue)
    }

    /// Deferred rows from an earlier failing run are removed by the next clean
    /// run — the frozen-cursor re-scan recovered their messages.
    @MainActor
    func testCleanRunClearsPreviouslyDeferredRows() async throws {
        try await seedLedgerRow(id: "previously-failing", state: .deferred)
        try await seedFailureCounter(1)
        apiClient.setHistoryResponsesByPageToken(makeSinglePageHistory(messageId: "m-new"))
        apiClient.getMessageResponses["m-new"] = makeFullMessage(id: "m-new")

        let sut = makeOrchestrator()
        _ = try await sut.performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        let rows = await fetchLedgerRows()
        XCTAssertTrue(rows.isEmpty, "A clean run must clear recovered deferred rows")
        let consecutive = await failureTracker.consecutiveFailureCount
        XCTAssertEqual(consecutive, 0)
        let cleanCheckpoint = try await fetchHistoryCheckpoint()
        XCTAssertNil(cleanCheckpoint)
        let cleanFailureCount = try await fetchFailureCounter()
        XCTAssertEqual(cleanFailureCount, 0)
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "2000")
    }

    /// The drain must skip deferred rows: their messages are retried by the
    /// normal re-scan of the frozen window, and a drain fetch would both
    /// double-fetch them and burn their retry budget before abandonment.
    @MainActor
    func testDrainSkipsDeferredRows() async throws {
        try await seedLedgerRow(id: "deferred-not-drained", state: .deferred)
        apiClient.setHistoryResponsesByPageToken(makeSinglePageHistory(messageId: "m-new"))
        apiClient.getMessageResponses["m-new"] = makeFullMessage(id: "m-new")

        let sut = makeOrchestrator()
        _ = try await sut.performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertFalse(
            apiClient.getMessageCalledIds.contains("deferred-not-drained"),
            "The drain must not fetch rows that are still covered by the frozen cursor"
        )
        XCTAssertGreaterThanOrEqual(
            apiClient.getMessageCallCount, 1,
            "Positive control: the run did fetch the history message"
        )
    }

    /// Drain resolution is atomic with the recovered message: the ledger row's
    /// deletion and the persisted Message row commit in the same final save.
    @MainActor
    func testDrainRecoveryCommitsRowDeletionWithPersistedMessage() async throws {
        try await seedLedgerRow(id: "was-abandoned", state: .abandoned)
        apiClient.setHistoryResponsesByPageToken(makeSinglePageHistory(messageId: "m-new"))
        apiClient.getMessageResponses["m-new"] = makeFullMessage(id: "m-new")
        apiClient.getMessageResponses["was-abandoned"] = makeFullMessage(id: "was-abandoned")

        let sut = makeOrchestrator()
        _ = try await sut.performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        let rows = await fetchLedgerRows()
        XCTAssertTrue(rows.isEmpty, "A recovered abandoned row must leave the ledger")
        let recovered = await messageExists(id: "was-abandoned")
        XCTAssertTrue(recovered, "The recovered message must be durably persisted")
    }

    /// A drain attempt that meets a 5xx spends none of the row's retries: it
    /// says nothing about the message (architecture review 2026-11,
    /// sync-persist-path#6). It waits out the backoff instead.
    ///
    /// Revert-check: `MessageFetcher.fetchAbandonedMessages` putting
    /// `exhaustedRetryIds` back in `failedIds`. The row then spends a retry.
    @MainActor
    func testDrainTransientFailure_stampsTheBackoffWithoutSpendingARetry() async throws {
        try await seedLedgerRow(id: "abandoned-503", state: .abandoned)
        apiClient.setHistoryResponsesByPageToken(makeSinglePageHistory(messageId: "m-new"))
        apiClient.getMessageResponses["m-new"] = makeFullMessage(id: "m-new")
        apiClient.getMessageErrors["abandoned-503"] = APIError.serverError(503)

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertTrue(apiClient.getMessageCalledIds.contains("abandoned-503"), "Positive control: the drain asked")
        let row = await fetchLedgerRows().first { $0.gmailMessageId == "abandoned-503" }
        XCTAssertEqual(row?.retryCount, 0)
        XCTAssertNotNil(row?.nextRetryAt, "It waits as a spent attempt would")
        XCTAssertEqual(row?.state, AbandonedSyncMessage.State.abandoned.rawValue)
    }

    /// A message-scoped failure on the drain's last try keeps the row,
    /// exhausted at the cap, where it used to be deleted.
    ///
    /// Revert-check: `MessageFetcher.fetchAbandonedMessages` putting
    /// `permanentlyFailedIds` in `transientlyFailedIds`. The row then only
    /// waits, and is never exhausted.
    @MainActor
    func testDrainMessageScopedFailureOnTheLastTry_keepsTheRowExhausted() async throws {
        // The one-time reset of pre-drain retry counts has run on this device.
        defaults.set(true, forKey: SyncConfig.abandonedRetryCountResetKey)
        let cap = Int16(SyncConfig.maxAbandonedMessageRetries)
        try await seedLedgerRow(id: "abandoned-undecodable", state: .abandoned, retryCount: cap - 1)
        apiClient.setHistoryResponsesByPageToken(makeSinglePageHistory(messageId: "m-new"))
        apiClient.getMessageResponses["m-new"] = makeFullMessage(id: "m-new")
        apiClient.getMessageErrors["abandoned-undecodable"] = APIError.decodingError(
            NSError(domain: "IncrementalSyncCursorTests", code: 2)
        )

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        let row = await fetchLedgerRows().first { $0.gmailMessageId == "abandoned-undecodable" }
        XCTAssertEqual(row?.state, AbandonedSyncMessage.State.exhausted.rawValue)
        XCTAssertEqual(row?.retryCount, cap)
        let exhausted = await failureTracker.fetchUndownloadableMessageIds()
        XCTAssertEqual(exhausted, ["abandoned-undecodable"])
    }

    /// An exhausted row leaves the ledger in the save of the run that stores
    /// its message, here from the run's own history.
    ///
    /// Revert-check: the orchestrator's `stageClearingStoredExhaustedMessages`
    /// call (its `if allowsDeferrableWork` block) removed. The row then stays
    /// beside the stored message and the banner keeps counting it.
    @MainActor
    func testExhaustedRow_isClearedInTheSaveThatStoresItsMessage() async throws {
        try await seedLedgerRow(
            id: "m-new",
            state: .exhausted,
            retryCount: Int16(SyncConfig.maxAbandonedMessageRetries)
        )
        apiClient.setHistoryResponsesByPageToken(makeSinglePageHistory(messageId: "m-new"))
        apiClient.getMessageResponses["m-new"] = makeFullMessage(id: "m-new")

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        let stored = await messageExists(id: "m-new")
        XCTAssertTrue(stored)
        let rows = await fetchLedgerRows()
        XCTAssertTrue(rows.isEmpty, "The row went with the save that stored its message")
    }

    /// An abandoned-message retry runs after this history slice's messages
    /// are staged. An account-wide auth failure there must abort the entire
    /// run before any cursor/counter/ledger movement. A history message saved
    /// by the executor's earlier, explicitly durable intermediate flush may
    /// remain; the frozen cursor safely replays that idempotent upsert.
    @MainActor
    func testAbandonedDrainAuthenticationFailureAbortsWithoutSpendingRecoveryState() async throws {
        try await seedLedgerRow(id: "blocked-by-auth", state: .abandoned)
        try await seedFailureCounter(2)
        apiClient.setHistoryResponsesByPageToken(makeSinglePageHistory(messageId: "m-new"))
        apiClient.getMessageResponses["m-new"] = makeFullMessage(id: "m-new")
        apiClient.getMessageResponses["blocked-by-auth"] = makeLargeBodyMessage(id: "blocked-by-auth")

        let sut = makeOrchestrator(
            messageProcessor: MessageProcessor(fetchAttachmentData: { _, _ in
                throw APIError.authenticationError
            })
        )
        do {
            _ = try await sut.performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )
            XCTFail("The account-wide authentication error must abort the run")
        } catch let error as APIError {
            guard case .authenticationError = error else {
                return XCTFail("Expected authenticationError, got \(error)")
            }
        }

        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, Self.startingHistoryId)
        let checkpoint = try await fetchHistoryCheckpoint()
        XCTAssertNil(checkpoint)
        let failureCount = try await fetchFailureCounter()
        XCTAssertEqual(failureCount, 2, "The aborted run must not spend or reset the durable strike count")
        let rows = await fetchLedgerRows()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.gmailMessageId, "blocked-by-auth")
        XCTAssertEqual(rows.first?.state, AbandonedSyncMessage.State.abandoned.rawValue)
        let durablySavedSubset = await messageExists(id: "m-new")
        XCTAssertTrue(
            durablySavedSubset,
            "The earlier committed subset remains safe because the frozen cursor will replay it idempotently"
        )
    }

    /// An app refresh syncs its history slice and leaves what does not move
    /// the cursor to a sync with a larger budget: no abandoned-message drain,
    /// no label reconciliation (and no reconciliation time recorded, so it
    /// stays due), and the missed messages its one list call finds are kept,
    /// not fetched. The next foreground sync fetches them and forgets them.
    ///
    /// Revert-check: pass `.empty` only when `allowsDeferrableWork` is true
    /// (i.e. always drain) in `IncrementalSyncOrchestrator.performSync` and
    /// the refresh fetches "was-abandoned".
    /// Revert-check: drop `!allowsDeferrableWork ||` from
    /// `shouldSkipReconciliation` and the refresh lists messages twice and
    /// records a reconciliation time.
    /// Revert-check: pass `defersMissedMessageFetches: false` there and the
    /// refresh fetches "missed-1".
    /// Revert-check: drop `deferred.stillMissing` from `missedIds` in
    /// `ReconciliationPhase.execute` and the foreground sync never fetches
    /// "missed-1", which its own check no longer lists.
    @MainActor
    func testAppRefreshBudgetLeavesDrainLabelReconciliationAndMissedFetchesForLater() async throws {
        try await seedLedgerRow(id: "was-abandoned", state: .abandoned)
        apiClient.setHistoryResponsesByPageToken(makeSinglePageHistory(messageId: "m-new"))
        apiClient.getMessageResponses["m-new"] = makeFullMessage(id: "m-new")
        apiClient.getMessageResponses["was-abandoned"] = makeFullMessage(id: "was-abandoned")
        apiClient.getMessageResponses["missed-1"] = makeFullMessage(id: "missed-1")
        apiClient.listMessagesResponse = MessagesListResponse(
            messages: [MessageListItem(id: "missed-1", threadId: "t-missed-1")],
            nextPageToken: nil,
            resultSizeEstimate: 1
        )

        let budget = BackgroundMailboxSyncBudget.appRefresh
        _ = try await makeOrchestrator().performSync(
            historyPageLimit: budget.historyPageLimit,
            historyPageSize: budget.historyPageSize,
            allowsExpensiveRecovery: budget.allowsExpensiveRecovery,
            allowsDeferrableWork: budget.allowsDeferrableWork,
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertTrue(apiClient.getMessageCalledIds.contains("m-new"), "Positive control: the slice ran")
        XCTAssertFalse(apiClient.getMessageCalledIds.contains("was-abandoned"), "No drain in an app refresh")
        XCTAssertFalse(apiClient.getMessageCalledIds.contains("missed-1"), "Missed fetches wait")
        XCTAssertEqual(apiClient.listMessagesCallCount, 1, "Only the missed-message list call runs")
        XCTAssertEqual(deferredMissedIds(), ["missed-1"], "The missed message is kept for a later sync")
        XCTAssertEqual(
            defaults.double(forKey: SyncConfig.lastReconciliationTimeKey), 0,
            "Label reconciliation stays due"
        )
        let rows = await fetchLedgerRows()
        XCTAssertEqual(rows.map(\.gmailMessageId), ["was-abandoned"])
        let historyId = await fetchAccountHistoryId()
        XCTAssertNotEqual(historyId, Self.startingHistoryId, "The cursor still moves in an app refresh")

        // The next foreground sync's own check no longer lists "missed-1".
        apiClient.listMessagesResponse = MessagesListResponse(messages: [], nextPageToken: nil, resultSizeEstimate: 0)
        apiClient.setHistoryResponsesByPageToken(makeSinglePageHistory(messageId: "m-new"))
        await ModificationTracker.shared.reset()
        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        let missedStored = await messageExists(id: "missed-1")
        XCTAssertTrue(missedStored, "The foreground sync fetches the deferred missed message")
        XCTAssertNil(defaults.object(forKey: SyncConfig.deferredMissedMessageIdsKey))
        let drained = await messageExists(id: "was-abandoned")
        XCTAssertTrue(drained, "The foreground sync drains")
        XCTAssertGreaterThan(defaults.double(forKey: SyncConfig.lastReconciliationTimeKey), 0)
    }

    /// A deferred missed message whose fetch fails in the foreground sync is
    /// kept, not forgotten: that sync's own check lists after its last sync
    /// less five minutes and no longer holds it, nor does any later one. The
    /// next sync fetches it.
    ///
    /// Revert-check: forget every attempted deferred ID in
    /// `SyncReconciliation.settleMissedMessageFetches` (drop the
    /// `keepFailure(entry)` branch for a stored entry) and "missed-1" is
    /// never stored.
    /// Revert-check: settle with `failedIds: []` in
    /// `IncrementalSyncOrchestrator`'s commit and the same.
    @MainActor
    func testDeferredMissedMessageWhoseFetchFailsIsKeptUntilItIsStored() async throws {
        apiClient.setHistoryResponsesByPageToken(makeSinglePageHistory(messageId: "m-new"))
        apiClient.getMessageResponses["m-new"] = makeFullMessage(id: "m-new")
        apiClient.getMessageResponses["missed-1"] = makeFullMessage(id: "missed-1")
        apiClient.listMessagesResponse = MessagesListResponse(
            messages: [MessageListItem(id: "missed-1", threadId: "t-missed-1")],
            nextPageToken: nil,
            resultSizeEstimate: 1
        )
        _ = try await makeOrchestrator().performSync(
            allowsExpensiveRecovery: false,
            allowsDeferrableWork: false,
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )
        XCTAssertEqual(deferredMissedIds(), ["missed-1"], "Positive control: the app refresh deferred it")

        // The foreground sync's own check no longer lists it, and its fetch fails.
        apiClient.listMessagesResponse = MessagesListResponse(messages: [], nextPageToken: nil, resultSizeEstimate: 0)
        apiClient.getMessageErrors["missed-1"] = APIError.serverError(503)
        apiClient.setHistoryResponsesByPageToken(makeSinglePageHistory(messageId: "m-new"))
        await ModificationTracker.shared.reset()
        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )
        XCTAssertTrue(
            apiClient.getMessageCalledIds.contains("missed-1"),
            "Positive control: the foreground sync tried the deferred fetch"
        )
        let storedAfterFailure = await messageExists(id: "missed-1")
        XCTAssertFalse(storedAfterFailure)
        XCTAssertEqual(deferredMissedIds(), ["missed-1"], "A failed fetch is kept for the next sync")

        apiClient.getMessageErrors["missed-1"] = nil
        apiClient.setHistoryResponsesByPageToken(makeSinglePageHistory(messageId: "m-new"))
        await ModificationTracker.shared.reset()
        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )
        let stored = await messageExists(id: "missed-1")
        XCTAssertTrue(stored, "The next sync fetches it")
        XCTAssertNil(defaults.object(forKey: SyncConfig.deferredMissedMessageIdsKey))
    }

    /// An app refresh whose fetch is rate limited does not wait the limit
    /// out (50 seconds of ladder, or the server's Retry-After, against a
    /// half-minute task): it saves what it fetched and holds the cursor for
    /// the refused message.
    ///
    /// Revert-check: run `performSync` under `MessageFetchWaitBudget.standard`
    /// whatever `allowsDeferrableWork` says and the fetcher sleeps a minute
    /// and more.
    @MainActor
    func testRateLimitedAppRefreshSavesWhatItFetchedAndHoldsTheCursorWithoutWaiting() async throws {
        apiClient.setHistoryResponsesByPageToken([
            (
                pageToken: nil,
                response: HistoryResponse(
                    history: [
                        HistoryRecord(
                            id: "5000",
                            messages: nil,
                            messagesAdded: [
                                HistoryMessageAdded(message: makeHistoryStub(id: "m-ok")),
                                HistoryMessageAdded(message: makeHistoryStub(id: "m-limited"))
                            ],
                            messagesDeleted: nil,
                            labelsAdded: nil,
                            labelsRemoved: nil
                        )
                    ],
                    nextPageToken: nil,
                    historyId: "2000"
                )
            )
        ])
        // "m-limited" is refused only once "m-ok" has been sent: refused
        // first, its pause would keep "m-ok" from being sent at all.
        apiClient.getMessageOperation = OkSentBeforeLimited.operation(
            ok: ("m-ok", makeFullMessage(id: "m-ok"))
        )
        let clock = FakeSyncClock()

        let budget = BackgroundMailboxSyncBudget.appRefresh
        let result = try await makeOrchestrator(fetcherClock: clock).performSync(
            historyPageLimit: budget.historyPageLimit,
            historyPageSize: budget.historyPageSize,
            allowsExpensiveRecovery: budget.allowsExpensiveRecovery,
            allowsDeferrableWork: budget.allowsDeferrableWork,
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        let slept = Double(clock.sleeps.reduce(0, +)) / 1_000_000_000
        XCTAssertLessThan(slept, 5, "An app refresh must not wait out a rate limit")
        XCTAssertTrue(result.needsFollowUp)
        let okStored = await messageExists(id: "m-ok")
        XCTAssertTrue(okStored, "What the slice fetched is saved")
        let limitedStored = await messageExists(id: "m-limited")
        XCTAssertFalse(limitedStored)
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, Self.startingHistoryId, "The refused message holds the cursor")
        let rows = await fetchLedgerRows()
        XCTAssertEqual(rows.map(\.gmailMessageId), ["m-limited"])
    }

    // MARK: - History-recovery scenarios

    // Revert-check: fails if the `guard allowsExpensiveRecovery` inside `performSync`'s
    // `.historyIdExpired` branch (after the `syncRecoveryEnabled` remote-config gate)
    // is removed. Recovery would issue the profile/list calls this test pins at zero,
    // and the frozen `startingHistoryId` cursor would advance inside a refresh slice.
    @MainActor
    func testAppRefreshBudgetDefersExpiredHistoryRecovery() async throws {
        apiClient.listHistoryError = APIError.historyIdExpired

        let result = try await makeOrchestrator().performSync(
            historyPageLimit: BackgroundMailboxSyncBudget.appRefresh.historyPageLimit,
            historyPageSize: BackgroundMailboxSyncBudget.appRefresh.historyPageSize,
            allowsExpensiveRecovery: BackgroundMailboxSyncBudget.appRefresh.allowsExpensiveRecovery,
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertTrue(result.hadWarnings)
        XCTAssertTrue(result.needsFollowUp)
        XCTAssertEqual(apiClient.listHistoryCallCount, 1)
        XCTAssertEqual(apiClient.getProfileCallCount, 0)
        XCTAssertEqual(apiClient.listMessagesCallCount, 0)
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, Self.startingHistoryId)
    }

    /// A clean recovery run advances the cursor to the profile's historyId,
    /// clears previously deferred rows (the re-scan recovered them), and
    /// resets the failure counter — success state committed only after the
    /// recovery's durable save.
    @MainActor
    func testCleanRecoveryAdvancesCursorAndCommitsSuccess() async throws {
        try await seedLedgerRow(id: "previously-failing", state: .deferred)
        try await seedFailureCounter(1)

        apiClient.listHistoryError = APIError.historyIdExpired
        apiClient.listMessagesResponse = MessagesListResponse(
            messages: [MessageListItem(id: "m-rec", threadId: "t-m-rec")],
            nextPageToken: nil,
            resultSizeEstimate: 1
        )
        apiClient.getMessageResponses["m-rec"] = makeFullMessage(id: "m-rec")
        apiClient.profileResponse = GmailProfile(
            emailAddress: Self.myEmail,
            messagesTotal: 1,
            threadsTotal: 1,
            historyId: "7777"
        )

        let sut = makeOrchestrator()
        let result = try await sut.performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertTrue(result.hadWarnings, "Recovery runs report warnings")
        XCTAssertFalse(
            result.needsFollowUp,
            "A recovery warning is terminal when its replacement cursor advanced"
        )
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "7777", "A clean recovery advances to the profile historyId")
        let recovered = await messageExists(id: "m-rec")
        XCTAssertTrue(recovered)
        let rows = await fetchLedgerRows()
        XCTAssertTrue(rows.isEmpty, "A clean recovery clears recovered deferred rows")
        let consecutive = await failureTracker.consecutiveFailureCount
        XCTAssertEqual(consecutive, 0, "Recovery success must reset the counter after the save")
        let recoveryCheckpoint = try await fetchHistoryCheckpoint()
        XCTAssertNil(recoveryCheckpoint)
        let recoveryFailureCount = try await fetchFailureCounter()
        XCTAssertEqual(recoveryFailureCount, 0)
        let lastSuccess = await failureTracker.lastSuccessfulSyncTime
        XCTAssertNotNil(lastSuccess)
    }

    /// The pre-scan watermark: recovery must capture the profile cursor
    /// BEFORE enumerating the mailbox. Messages arriving mid-scan sort after
    /// a pre-scan watermark and stay covered by the next incremental sync; a
    /// post-scan capture stamps the cursor past arrivals the enumeration
    /// never saw, permanently skipping their deletions and label changes.
    @MainActor
    func testRecoveryCapturesProfileWatermarkBeforeEnumerating() async throws {
        apiClient.listHistoryError = APIError.historyIdExpired
        apiClient.listMessagesResponse = MessagesListResponse(
            messages: [MessageListItem(id: "m-rec", threadId: "t-m-rec")],
            nextPageToken: nil,
            resultSizeEstimate: 1
        )
        apiClient.getMessageResponses["m-rec"] = makeFullMessage(id: "m-rec")
        apiClient.profileResponse = GmailProfile(
            emailAddress: Self.myEmail,
            messagesTotal: 1,
            threadsTotal: 1,
            historyId: "7777"
        )

        // Sequenced profiles: only a capture made BEFORE the enumeration can
        // observe "7777" — any later capture sees "8888", so the cursor value
        // itself discriminates which capture was stamped.
        apiClient.profileResponses = [
            GmailProfile(
                emailAddress: Self.myEmail,
                messagesTotal: 1,
                threadsTotal: 1,
                historyId: "7777"
            )
        ]
        apiClient.profileResponse = GmailProfile(
            emailAddress: Self.myEmail,
            messagesTotal: 1,
            threadsTotal: 1,
            historyId: "8888"
        )

        let sut = makeOrchestrator()
        _ = try await sut.performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        let order = apiClient.endpointCallOrder
        guard let profileIndex = order.firstIndex(of: "getProfile"),
              let firstListIndex = order.firstIndex(of: "listMessages") else {
            XCTFail("Recovery must call both getProfile and listMessages; saw \(order)")
            return
        }
        XCTAssertLessThan(
            profileIndex, firstListIndex,
            "The watermark must be captured before the enumeration begins"
        )
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "7777", "The cursor advances to the FIRST (pre-scan) profile capture")
    }

    /// The chosen tradeoff of the pre-scan watermark: a profile outage now
    /// aborts recovery before any enumeration work instead of after saving
    /// pages — zero progress, cursor frozen, retried on the next trigger.
    @MainActor
    func testRecoveryProfileFailureAbortsBeforeEnumeration() async throws {
        apiClient.listHistoryError = APIError.historyIdExpired
        apiClient.getProfileError = APIError.timeout
        apiClient.listMessagesResponse = MessagesListResponse(
            messages: [MessageListItem(id: "m-rec", threadId: "t-m-rec")],
            nextPageToken: nil,
            resultSizeEstimate: 1
        )

        let sut = makeOrchestrator()
        do {
            _ = try await sut.performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )
            XCTFail("A watermark failure must abort the recovery")
        } catch {
            // Expected.
        }

        XCTAssertEqual(
            apiClient.listMessagesCallCount, 0,
            "The enumeration must not start without a watermark"
        )
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, Self.startingHistoryId)
        let lastSuccess = await failureTracker.lastSuccessfulSyncTime
        XCTAssertNil(lastSuccess)
    }

    /// The recovery-path mirror of the incremental failed-final-save tests:
    /// per-page saves land durably (attempt 1 succeeds — the recovered
    /// message survives), but the failing FINAL save must keep the cursor
    /// frozen and the tracker's success state untouched.
    @MainActor
    func testFailedRecoveryFinalSaveKeepsCursorFrozenAfterDurablePages() async throws {
        apiClient.listHistoryError = APIError.historyIdExpired
        apiClient.listMessagesResponse = MessagesListResponse(
            messages: [MessageListItem(id: "m-rec", threadId: "t-m-rec")],
            nextPageToken: nil,
            resultSizeEstimate: 1
        )
        apiClient.getMessageResponses["m-rec"] = makeFullMessage(id: "m-rec")
        apiClient.profileResponse = GmailProfile(
            emailAddress: Self.myEmail,
            messagesTotal: 1,
            threadsTotal: 1,
            historyId: "7777"
        )
        let failingContext = ScriptedSaveContext(
            error: NSError(domain: NSCocoaErrorDomain, code: NSManagedObjectContextLockingError),
            failingFromAttempt: 2
        )
        failingContext.persistentStoreCoordinator = testStack.persistentContainer.persistentStoreCoordinator
        failingContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy

        let sut = makeOrchestrator(makeSyncContext: { failingContext })
        do {
            _ = try await sut.performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )
            XCTFail("A failed recovery final save must abort the run")
        } catch {
            // Expected.
        }

        XCTAssertGreaterThanOrEqual(failingContext.saveAttempts, 2, "Positive control: page save then final save")
        let recovered = await messageExists(id: "m-rec")
        XCTAssertTrue(recovered, "The per-page save landed durably before the final save failed")
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(
            historyId, Self.startingHistoryId,
            "The pre-scan watermark staged into a failed save must not reach the store"
        )
        let lastSuccess = await failureTracker.lastSuccessfulSyncTime
        XCTAssertNil(lastSuccess, "commit(plan) must not run after a failed recovery save")
    }

    /// History recovery is not spaced: each failing recovery is a strike, so a
    /// recovery that keeps failing still reaches the escape hatch on its third
    /// rerun, each of which re-lists its whole window. Its strikes are stamped.
    ///
    /// Revert-check: `spacing: .everyFailingRun` in
    /// `IncrementalSyncOrchestrator.performHistoryRecoverySync` set to
    /// `SyncFailureStrikePolicy.slice`. The second recovery then holds at one.
    @MainActor
    func testFailingRecoveries_backToBack_eachCountAStrike() async throws {
        apiClient.listMessagesResponse = MessagesListResponse(
            messages: [MessageListItem(id: "m-rec-bad", threadId: "t-m-rec-bad")],
            nextPageToken: nil,
            resultSizeEstimate: 1
        )
        apiClient.getMessageErrors["m-rec-bad"] = APIError.timeout
        apiClient.profileResponse = GmailProfile(
            emailAddress: Self.myEmail,
            messagesTotal: 1,
            threadsTotal: 1,
            historyId: "7777"
        )

        for expectedCount in 1...2 {
            // The mock throws it once; each run's history fails as expired.
            apiClient.listHistoryError = APIError.historyIdExpired
            _ = try await makeOrchestrator().performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )
            let strikes = try await fetchFailureStrikes()
            XCTAssertEqual(strikes, SyncFailureStrikes(count: expectedCount, lastStrikeAt: strikeClock.now()))
        }
    }

    /// A recovery run with fetch failures freezes the cursor at its prior
    /// value and commits the failing IDs as durable deferred rows in the same
    /// save — no success state leaks.
    @MainActor
    func testFailingRecoveryFreezesCursorAndCommitsDeferredRows() async throws {
        apiClient.listHistoryError = APIError.historyIdExpired
        apiClient.listMessagesResponse = MessagesListResponse(
            messages: [MessageListItem(id: "m-rec-bad", threadId: "t-m-rec-bad")],
            nextPageToken: nil,
            resultSizeEstimate: 1
        )
        // Persistent per-id transient error: every attempt fails, exhausting retries.
        apiClient.getMessageErrors["m-rec-bad"] = APIError.timeout
        apiClient.profileResponse = GmailProfile(
            emailAddress: Self.myEmail,
            messagesTotal: 1,
            threadsTotal: 1,
            historyId: "7777"
        )

        let sut = makeOrchestrator()
        let result = try await sut.performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertTrue(result.needsFollowUp)
        // Revert-check: `hasDurableContinuation: false` at the history
        // recovery's return set to `recoveryNeedsFollowUp`.
        XCTAssertFalse(result.hasDurableContinuation, "A held recovery waits for the periodic loop")
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(
            historyId, Self.startingHistoryId,
            "A recovery with unfetched messages must not advance the cursor past them"
        )
        let rows = await fetchLedgerRows()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.gmailMessageId, "m-rec-bad")
        XCTAssertEqual(rows.first?.state, AbandonedSyncMessage.State.deferred.rawValue)
        XCTAssertEqual(rows.first?.failureClass, AbandonedSyncMessage.FailureClass.fetchFailed.rawValue)
        XCTAssertNil(rows.first?.sourceHistoryId, "The expired cursor is not a meaningful source position")
        let checkpoint = try await fetchHistoryCheckpoint()
        XCTAssertNil(checkpoint)
        let durableFailureCount = try await fetchFailureCounter()
        XCTAssertEqual(durableFailureCount, 1)
        let consecutive = await failureTracker.consecutiveFailureCount
        XCTAssertEqual(consecutive, 0, "Recovery strikes are checkpointed, not stored in UserDefaults")
        let lastSuccess = await failureTracker.lastSuccessfulSyncTime
        XCTAssertNil(lastSuccess)
    }

    /// Without `lastSuccessfulSyncTime` (teardown cleared it but kept the
    /// store and the expired cursor), recovery starts just before the newest
    /// RECEIVED row instead of re-listing everything since install, and
    /// freezes that bound: a held retry reuses it even though the store now
    /// holds a newer received row. The advancing run deletes it.
    ///
    /// Revert-check: remove the `recoveryWindowCheckpointStore.load` branch
    /// from `resolveHistoryRecoveryListing` and the second run starts after
    /// the newer row. Revert-check: pass `newestReceivedInternalDate: nil`
    /// there and the first run lists from the 400-day-old install time.
    @MainActor
    func testRecoveryWithoutLastSuccessfulSyncStartsAtNewestReceivedRowAndFreezesIt() async throws {
        let now = Date().timeIntervalSince1970
        defaults.set(now - 400 * 86_400, forKey: "installTimestamp")
        defaults.removeObject(forKey: SyncConfig.lastSuccessfulSyncTimeKey)

        let newestReceived = Date(timeIntervalSince1970: TimeInterval(Int(now - 2 * 86_400)))
        try await seedStoredMessage(id: "stored-received", internalDate: newestReceived, isFromMe: false)
        // A future-dated received row (skewed sender clock) must not anchor
        // the window at now and skip the whole gap.
        // Revert-check: drop `internalDate <= %@` from
        // `newestReceivedInternalDate` and the first run starts at now.
        try await seedStoredMessage(
            id: "stored-future-received",
            internalDate: Date(timeIntervalSince1970: now + 30 * 86_400),
            isFromMe: false
        )
        // An optimistic send stamps a local `now`; it must not anchor the bound.
        try await seedStoredMessage(
            id: "stored-sent",
            internalDate: Date(timeIntervalSince1970: now - 3600),
            isFromMe: true
        )

        apiClient.listHistoryError = APIError.historyIdExpired
        apiClient.listMessagesResponse = MessagesListResponse(
            messages: [MessageListItem(id: "m-rec", threadId: "t-m-rec")],
            nextPageToken: nil,
            resultSizeEstimate: 1
        )
        apiClient.getMessageErrors["m-rec"] = APIError.timeout
        apiClient.profileResponse = GmailProfile(
            emailAddress: Self.myEmail,
            messagesTotal: 1,
            threadsTotal: 1,
            historyId: "7777"
        )

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        let expectedStart = Int(newestReceived.timeIntervalSince1970 - SyncConfig.recoveryBufferSeconds)
        let firstRecoveryQuery = apiClient.listMessagesQueries.first ?? nil
        XCTAssertEqual(firstRecoveryQuery?.hasPrefix("after:\(expectedStart) "), true,
                       "Recovery must start before the newest received row; got \(firstRecoveryQuery ?? "nil")")
        let heldHistoryId = await fetchAccountHistoryId()
        XCTAssertEqual(heldHistoryId, Self.startingHistoryId, "Positive control: the first attempt is held")

        try await seedStoredMessage(
            id: "stored-newer-received",
            internalDate: Date(timeIntervalSince1970: now - 600),
            isFromMe: false
        )
        // A held recovery is retried without listing while its listing is young
        // (`PagedSyncProgress.heldCompletion`); one past the resume age lists its
        // window again, and that window is the frozen one.
        try await ageHeldRecoveryListing()
        apiClient.listHistoryError = APIError.historyIdExpired
        apiClient.getMessageErrors["m-rec"] = nil
        apiClient.getMessageResponses["m-rec"] = makeFullMessage(id: "m-rec")
        apiClient.listMessagesQueries = []
        await ModificationTracker.shared.reset()

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        let retryRecoveryQuery = apiClient.listMessagesQueries.first ?? nil
        XCTAssertEqual(retryRecoveryQuery?.hasPrefix("after:\(expectedStart) "), true,
                       "The retry must reuse the frozen bound; got \(retryRecoveryQuery ?? "nil")")
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "7777")
        let frozen = try await SyncWindowCheckpointStore.historyRecovery.load(
            accountEmail: Self.myEmail,
            in: coreDataStack.newBackgroundContext()
        )
        XCTAssertNil(frozen, "The advancing recovery deletes its frozen window")
    }

    /// A deferred ledger row older than the bounded recovery window is not
    /// re-listed, yet a clean advance deletes every deferred row on the
    /// assumption that the re-scan covered it. Recovery must re-fetch those
    /// IDs explicitly: one that still fails holds the cursor and keeps its row.
    ///
    /// Revert-check: remove the `deferredMessageIds` retry from
    /// `performHistoryRecoverySync` and the run advances to "7777" with the
    /// deferred row deleted unfetched.
    @MainActor
    func testRecoveryHoldsForAnUnfetchableDeferredRowOlderThanItsWindow() async throws {
        try await withRecoveryInstallBranch(newestReceivedAgo: 2 * 86_400) {
            try await seedLedgerRow(id: "old-deferred", state: .deferred)
            configureCleanRecoveryListing()
            apiClient.getMessageErrors["old-deferred"] = APIError.timeout

            _ = try await makeOrchestrator().performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )

            let historyId = await fetchAccountHistoryId()
            XCTAssertEqual(historyId, Self.startingHistoryId, "An unfetched deferred ID must hold the cursor")
            let rows = await fetchLedgerRows()
            XCTAssertEqual(rows.map(\.gmailMessageId), ["old-deferred"])
            XCTAssertEqual(rows.first?.state, AbandonedSyncMessage.State.deferred.rawValue)
        }
    }

    /// The fetchable counterpart: the deferred ID is persisted before the
    /// clean advance deletes its row.
    ///
    /// Revert-check: remove the `deferredMessageIds` retry from
    /// `performHistoryRecoverySync` and "old-deferred" is never stored.
    @MainActor
    func testRecoveryFetchesADeferredRowOlderThanItsWindowBeforeAdvancing() async throws {
        try await withRecoveryInstallBranch(newestReceivedAgo: 2 * 86_400) {
            try await seedLedgerRow(id: "old-deferred", state: .deferred)
            configureCleanRecoveryListing()
            apiClient.getMessageResponses["old-deferred"] = makeFullMessage(id: "old-deferred")

            _ = try await makeOrchestrator().performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )

            let historyId = await fetchAccountHistoryId()
            XCTAssertEqual(historyId, "7777")
            let stored = await messageExists(id: "old-deferred")
            XCTAssertTrue(stored, "The deferred message must be fetched, not just forgotten")
            let rows = await fetchLedgerRows()
            XCTAssertTrue(rows.isEmpty)
        }
    }

    /// A deferred ID that the recovery listing itself re-lists and stores
    /// must not be fetched a second time: a transient failure on that
    /// redundant fetch would hold the run for a message already on disk.
    ///
    /// Revert-check: drop the `resolvedTrackedIds` filter from the deferred
    /// retry in `performHistoryRecoverySync` and the second full fetch times
    /// out, holding the cursor at the starting history ID.
    @MainActor
    func testRecoveryDoesNotRefetchADeferredIdItsListingAlreadyStored() async throws {
        try await withRecoveryInstallBranch(newestReceivedAgo: 2 * 86_400) {
            try await seedLedgerRow(id: "m-rec", state: .deferred)
            configureCleanRecoveryListing()
            let message = makeFullMessage(id: "m-rec")
            let fullFetches = FullFetchCounter()
            apiClient.getMessageOperation = { id, format in
                guard format == "full" else { return message }
                let count = await fullFetches.increment(id)
                guard count == 1 else { throw APIError.timeout }
                return message
            }

            _ = try await makeOrchestrator().performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )

            let fetchCount = await fullFetches.count(for: "m-rec")
            XCTAssertEqual(fetchCount, 1, "The listing's fetch resolved the deferred ID")
            let historyId = await fetchAccountHistoryId()
            XCTAssertEqual(historyId, "7777")
            let rows = await fetchLedgerRows()
            XCTAssertTrue(rows.isEmpty)
        }
    }

    /// An unreadable ledger aborts recovery before it lists anything, with
    /// the expired cursor, the counter and the ledger untouched.
    ///
    /// Revert-check: read `(try? await failureTracker.deferredMessageIds(in: context)) ?? []`
    /// in `performHistoryRecoverySync` and the listing runs.
    /// HONEST SCOPE: the cursor, counter and ledger assertions also hold on
    /// that revert, because `planHistoryAdvance` independently holds on an
    /// unreadable ledger; only the listing assertion pins the early abort.
    @MainActor
    func testRecoveryAbortsWhenTheDeferredLedgerCannotBeRead() async throws {
        try await withRecoveryInstallBranch(newestReceivedAgo: 2 * 86_400) {
            try await seedLedgerRow(id: "old-deferred", state: .deferred)
            try await seedFailureCounter(1)
            configureCleanRecoveryListing()
            let coordinator = testStack.persistentContainer.persistentStoreCoordinator
            let ledgerFailingContext = EntityFetchFailingContext(
                failingEntityName: "AbandonedSyncMessage",
                coordinator: coordinator
            )
            var contextCount = 0
            // The incremental run's own context first; recovery builds the second.
            let sut = makeOrchestrator(makeSyncContext: { [coreDataStack] in
                contextCount += 1
                return contextCount == 1 ? coreDataStack!.newBackgroundContext() : ledgerFailingContext
            })

            do {
                _ = try await sut.performSync(
                    progressHandler: { _, _ in },
                    initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
                )
                XCTFail("An unreadable ledger must abort the recovery")
            } catch {
                // Expected.
            }

            XCTAssertGreaterThan(ledgerFailingContext.failedFetches, 0, "Positive control: the ledger read failed")
            XCTAssertEqual(apiClient.listMessagesCallCount, 0, "Recovery must not list after an unreadable ledger")
            let historyId = await fetchAccountHistoryId()
            XCTAssertEqual(historyId, Self.startingHistoryId)
            let counter = try await fetchFailureCounter()
            XCTAssertEqual(counter, 1)
            let rows = await fetchLedgerRows()
            XCTAssertEqual(rows.map(\.gmailMessageId), ["old-deferred"])
            XCTAssertEqual(rows.first?.state, AbandonedSyncMessage.State.deferred.rawValue)
        }
    }

    /// A quota abort while re-fetching a deferred ID is account-scoped: the
    /// run rethrows and stages nothing, so the row stays deferred and the
    /// cursor and counter are untouched. The listing's page save stands.
    ///
    /// Revert-check: treat the deferred `retryFailedMessages` call as
    /// `(try? await ...) ?? .empty` in `performHistoryRecoverySync` and the
    /// run advances to "7777" with the deferred row deleted.
    @MainActor
    func testRecoveryQuotaAbortOnADeferredIdStagesNothing() async throws {
        try await withRecoveryInstallBranch(newestReceivedAgo: 2 * 86_400) {
            try await seedLedgerRow(id: "old-deferred", state: .deferred)
            try await seedFailureCounter(1)
            configureCleanRecoveryListing()
            apiClient.getMessageErrors["old-deferred"] = APIError.quotaExhausted("daily limit")

            do {
                _ = try await makeOrchestrator().performSync(
                    progressHandler: { _, _ in },
                    initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
                )
                XCTFail("A quota abort must propagate out of the recovery")
            } catch {
                // Expected.
            }

            let pageSaved = await messageExists(id: "m-rec")
            XCTAssertTrue(pageSaved, "Positive control: the listing's page save landed")
            let historyId = await fetchAccountHistoryId()
            XCTAssertEqual(historyId, Self.startingHistoryId)
            let counter = try await fetchFailureCounter()
            XCTAssertEqual(counter, 1)
            let rows = await fetchLedgerRows()
            XCTAssertEqual(rows.map(\.gmailMessageId), ["old-deferred"])
            XCTAssertEqual(rows.first?.state, AbandonedSyncMessage.State.deferred.rawValue)
        }
    }

    /// The `lastSuccessfulSyncTime` branch is frozen too: a store-preserving
    /// teardown between attempts clears that time, and the retry would
    /// otherwise anchor on the newest page the first attempt saved.
    ///
    /// Revert-check: return the `.historyRecovery` query directly from the
    /// last-sync branch of `resolveHistoryRecoveryListing` (no freeze) and the
    /// second run starts at the newest received row.
    @MainActor
    func testRecoveryFreezesTheLastSuccessfulSyncBranchAcrossATeardown() async throws {
        let now = Date().timeIntervalSince1970
        let lastSuccess = TimeInterval(Int(now - 10 * 86_400))
        try await withRecoveryInstallBranch(newestReceivedAgo: 3600) {
            defaults.set(lastSuccess, forKey: SyncConfig.lastSuccessfulSyncTimeKey)
            configureCleanRecoveryListing()
            apiClient.getMessageErrors["m-rec"] = APIError.timeout

            _ = try await makeOrchestrator().performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )
            let expected = "after:\(Int(lastSuccess - SyncConfig.recoveryBufferSeconds)) "
            XCTAssertEqual(apiClient.listMessagesQueries.first??.hasPrefix(expected), true)

            defaults.removeObject(forKey: SyncConfig.lastSuccessfulSyncTimeKey)
            // Past the resume age, so the retry lists its window again (as above).
            try await ageHeldRecoveryListing()
            apiClient.listHistoryError = APIError.historyIdExpired
            apiClient.listMessagesQueries = []
            await ModificationTracker.shared.reset()

            _ = try await makeOrchestrator().performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )
            let retryQuery = apiClient.listMessagesQueries.first ?? nil
            XCTAssertEqual(retryQuery?.hasPrefix(expected), true,
                           "The retry must reuse the frozen last-sync bound; got \(retryQuery ?? "nil")")
        }
    }

    /// A device clock set two hours ahead of Gmail's at a clean run, then a history expiry:
    /// recovery must list from Gmail's time of that run, less its buffer. Stamped with the
    /// device's time, the window started two hours past the last sync, and the mail Gmail
    /// received in those two hours was skipped for good once the recovered cursor
    /// committed (architecture review, gap-wall-clock-time#1).
    ///
    /// Revert-check: stamp `Date()` again in `SyncFailureTracker.recordResolvedProgress`
    /// in place of `serverTime.conservativeNow()`; the read-time clamp alone does not
    /// catch it, because the stamp is still behind the device's own time.
    @MainActor
    func testRecoveryAfterACleanRunWithTheDeviceClockAhead_listsFromGmailsTimeOfThatRun() async throws {
        serverTime.serverOffsetFromDevice = -2 * 3600
        apiClient.setHistoryResponsesByPageToken([
            (
                pageToken: nil,
                response: HistoryResponse(history: nil, nextPageToken: nil, historyId: "2000")
            )
        ])

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )
        let gmailTimeAfterTheRun = Date().timeIntervalSince1970 - 2 * 3600
        XCTAssertLessThanOrEqual(
            defaults.double(forKey: SyncConfig.lastSuccessfulSyncTimeKey),
            gmailTimeAfterTheRun
        )

        configureCleanRecoveryListing()
        apiClient.listMessagesQueries = []
        await ModificationTracker.shared.reset()
        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        let query = try XCTUnwrap(apiClient.listMessagesQueries.first ?? nil)
        let floor = try XCTUnwrap(Self.afterFloor(of: query), query)
        XCTAssertLessThanOrEqual(
            TimeInterval(floor),
            gmailTimeAfterTheRun - SyncConfig.recoveryBufferSeconds,
            "Recovery must list from Gmail's time of the last sync; got \(query)"
        )
    }

    /// A last-sync time an earlier build stamped with a device clock that is still two
    /// hours ahead: recovery, days later, must list from two hours before it. A clamp to
    /// now does not reach a stamp now has passed.
    ///
    /// Revert-check: pass no `deviceClockLead` from
    /// `IncrementalSyncOrchestrator.resolveHistoryRecoveryQuery`.
    @MainActor
    func testRecoveryOverAStampTheDeviceClockWroteAhead_listsTheLeadEarlier() async throws {
        serverTime.serverOffsetFromDevice = -2 * 3600
        let legacyStamp = TimeInterval(Int(Date().timeIntervalSince1970 - 10 * 86_400))
        defaults.set(legacyStamp, forKey: SyncConfig.lastSuccessfulSyncTimeKey)
        configureCleanRecoveryListing()

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        let query = try XCTUnwrap(apiClient.listMessagesQueries.first ?? nil)
        let floor = try XCTUnwrap(Self.afterFloor(of: query), query)
        XCTAssertLessThanOrEqual(
            TimeInterval(floor),
            legacyStamp - 2 * 3600 - SyncConfig.recoveryBufferSeconds,
            query
        )
    }

    /// With no last-sync time, recovery starts at the newest received row no later than
    /// Gmail's now. A row dated between Gmail's now and the device's (a sender's clock
    /// ahead) must not be that anchor while the device clock is ahead too.
    ///
    /// Revert-check: pass the device's `Date()` again to the `internalDate <= %@` predicate
    /// of `IncrementalSyncOrchestrator.newestReceivedInternalDate`.
    @MainActor
    func testRecoveryInstallBranch_withTheDeviceClockAhead_skipsARowAheadOfGmail() async throws {
        serverTime.serverOffsetFromDevice = -2 * 3600
        let now = Date().timeIntervalSince1970
        let olderRow = TimeInterval(Int(now - 5 * 3600))
        try await withRecoveryInstallBranch(newestReceivedAgo: now - olderRow) {
            try await seedStoredMessage(
                id: "future-dated",
                internalDate: Date(timeIntervalSince1970: now - 3600),
                isFromMe: false
            )
            configureCleanRecoveryListing()

            _ = try await makeOrchestrator().performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )

            let query = try XCTUnwrap(apiClient.listMessagesQueries.first ?? nil)
            let floor = try XCTUnwrap(Self.afterFloor(of: query), query)
            XCTAssertLessThanOrEqual(TimeInterval(floor), olderRow - SyncConfig.recoveryBufferSeconds + 1, query)
        }
    }

    /// The `after:` seconds of a Gmail query.
    private static func afterFloor(of query: String) -> Int? {
        guard let range = query.range(of: "after:") else { return nil }
        return Int(query[range.upperBound...].prefix { $0.isNumber })
    }

    // MARK: - History-recovery repair

    /// A recovery that advances the cursor owes the rows it did not visit a repair; one
    /// that holds has moved nothing past them yet.
    ///
    /// Revert-check: the `recoveryRepairStore.stageOwed` call in
    /// `IncrementalSyncOrchestrator.performHistoryRecoverySync`.
    @MainActor
    func testRecoveryThatAdvances_owesARepair_andOneThatHolds_doesNot() async throws {
        configureCleanRecoveryListing()
        apiClient.getMessageErrors["m-rec"] = APIError.timeout
        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )
        let afterHeld = try await fetchOwedRepair()
        XCTAssertNil(afterHeld, "A held recovery owes nothing yet")

        apiClient.getMessageErrors = [:]
        configureCleanRecoveryListing()
        await ModificationTracker.shared.reset()
        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "7777")
        let owedAfterAdvance = try await fetchOwedRepair()
        let owed = try XCTUnwrap(owedAfterAdvance, "The advancing save must owe a repair")
        XCTAssertEqual(owed.upperBound, .distantFuture, "Owed from the end of time, never the device's clock")
    }

    /// A slice that has not reached history's last page plans no repair batch: the
    /// batch's requests come before the final save, and the slice commits its own mail
    /// first. The repair stays owed as it was.
    ///
    /// Revert-check: drop `historyResult.nextPageToken == nil` from the repair's gate in
    /// `IncrementalSyncOrchestrator` and the run lists the repair's span.
    @MainActor
    func testOwedRepair_truncatedHistorySlice_plansNoBatch() async throws {
        let base = Date().addingTimeInterval(-3 * 86_400)
        try await seedRepairRow(id: "archived-elsewhere", date: base, inbox: true, unread: true)
        let owedBound = Date()
        try await seedOwedRepair(upperBound: owedBound)
        apiClient.listHistoryError = nil
        apiClient.setHistoryResponsesByPageToken([
            (pageToken: nil, response: HistoryResponse(history: nil, nextPageToken: "p-next", historyId: "2000"))
        ])
        apiClient.listMessagesQueries = []

        _ = try await makeOrchestrator().performSync(
            historyPageLimit: 1,
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertFalse(
            apiClient.listMessagesQueries.contains { $0?.hasPrefix("-in:spam -in:trash after:") == true },
            "A truncated slice must not list the repair's span"
        )
        let owedNow = try await fetchOwedRepair()
        let owed = try XCTUnwrap(owedNow)
        XCTAssertEqual(owed.upperBound.timeIntervalSince(owedBound), 0, accuracy: 0.001)
    }

    /// The run after a recovery repairs the rows stored before its window: archived and
    /// read elsewhere, deleted, trashed. It never asks about, or changes, the user's own
    /// unsent row, and a row the listings agree with is not asked about. A row a queued
    /// conversation archive names in its payload waits: it is not asked about while the
    /// action is live, and the bound stays above it, so once the action has gone the next
    /// run repairs it. The run after that finds nothing left and clears the record.
    ///
    /// Revert-check: the `HistoryRecoveryRepair.apply` call in the final save's rollup
    /// block of `IncrementalSyncOrchestrator.performSync` (nothing changes); the
    /// `localOptimisticMessageID` term of `HistoryRecoveryRepair.Exclusions` (the unsent
    /// row is asked about and removed); its `liveTargetMessageIDs` term (the queued
    /// archive is asked about and changed); the `batch.deferredRows` term of
    /// `planNextBatch`'s bound (the first run's bound passes the queued row, which is then
    /// never repaired). The first run's bound and the second run's
    /// clear also pin the batch bound kept as a `Date`: as seconds since 1970 it came back
    /// a hair later and the second run compared the cut row again for ever.
    @MainActor
    func testOwedRepair_bringsStoredRowsInLineWithGmail_andLeavesLocalIntentAlone() async throws {
        let base = Date().addingTimeInterval(-3 * 86_400)
        try await seedRepairRow(id: "archived-elsewhere", date: base.addingTimeInterval(50), inbox: true, unread: true)
        try await seedRepairRow(id: "deleted-elsewhere", date: base.addingTimeInterval(40), inbox: true, unread: false)
        try await seedRepairRow(id: "trashed-elsewhere", date: base.addingTimeInterval(30), inbox: true, unread: false)
        try await seedRepairRow(id: "queued-archive", date: base.addingTimeInterval(20), inbox: true, unread: false)
        try await seedRepairRow(id: "agrees", date: base.addingTimeInterval(10), inbox: true, unread: true)
        let optimisticID = UUID().uuidString
        try await seedRepairRow(
            id: optimisticID,
            date: base.addingTimeInterval(60),
            inbox: false,
            unread: false,
            optimistic: true
        )
        try await seedConversationArchive(naming: ["queued-archive"])
        try await seedOwedRepair(upperBound: Date())
        configureQuietHistory()
        apiClient.listMessagesResponder = { query in
            let ids: [String]
            if query.hasPrefix("-in:spam -in:trash after:") {
                ids = ["archived-elsewhere", "queued-archive", "agrees"]
            } else if query.hasPrefix("in:inbox after:") || query.hasPrefix("is:unread after:") {
                ids = ["agrees"]
            } else {
                return nil
            }
            return MessagesListResponse(
                messages: ids.map { MessageListItem(id: $0, threadId: "t-\($0)") },
                nextPageToken: nil,
                resultSizeEstimate: ids.count
            )
        }
        let asked = AskedIds()
        apiClient.getMessageOperation = { id, format in
            asked.insert(id, format: format)
            switch id {
            case "archived-elsewhere":
                return GmailMessage(id: id, threadId: "t-\(id)", labelIds: ["IMPORTANT"], snippet: nil, historyId: nil, internalDate: nil, payload: nil, sizeEstimate: nil)
            case "trashed-elsewhere":
                return GmailMessage(id: id, threadId: "t-\(id)", labelIds: ["TRASH"], snippet: nil, historyId: nil, internalDate: nil, payload: nil, sizeEstimate: nil)
            default:
                throw APIError.notFound(id)
            }
        }

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertEqual(asked.ids, ["archived-elsewhere", "deleted-elsewhere", "trashed-elsewhere"])
        XCTAssertEqual(asked.formats, ["minimal"])
        let archived = try await fetchRepairRowState(id: "archived-elsewhere")
        XCTAssertEqual(archived?.inbox, false)
        XCTAssertEqual(archived?.unread, false)
        let deletedExists = await messageExists(id: "deleted-elsewhere")
        XCTAssertFalse(deletedExists)
        let trashedExists = await messageExists(id: "trashed-elsewhere")
        XCTAssertFalse(trashedExists)
        let queued = try await fetchRepairRowState(id: "queued-archive")
        XCTAssertEqual(queued?.inbox, true, "A pending action's row keeps the user's intent")
        let optimisticExists = await messageExists(id: optimisticID)
        XCTAssertTrue(optimisticExists, "The user's own unsent row is never removed")
        let owedNow = try await fetchOwedRepair()
        let owed = try XCTUnwrap(owedNow)
        XCTAssertEqual(
            owed.upperBound.timeIntervalSince(base.addingTimeInterval(20)),
            0.001,
            accuracy: 0.0005,
            "The bound stays just above the row that waits"
        )

        try await completePendingActions()
        apiClient.getMessageOperation = { id, format in
            asked.insert(id, format: format)
            guard id == "queued-archive" else { throw APIError.notFound(id) }
            return GmailMessage(id: id, threadId: "t-\(id)", labelIds: [], snippet: nil, historyId: nil, internalDate: nil, payload: nil, sizeEstimate: nil)
        }
        await ModificationTracker.shared.reset()
        configureQuietHistory()
        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )
        let queuedAfter = try await fetchRepairRowState(id: "queued-archive")
        XCTAssertEqual(queuedAfter?.inbox, false, "Once its action has gone, the waiting row is repaired")

        await ModificationTracker.shared.reset()
        configureQuietHistory()
        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )
        let afterSecondRun = try await fetchOwedRepair()
        XCTAssertNil(afterSecondRun, "No stored row is left to compare")
    }

    /// A row whose answer cannot be read gets the same answer on every retry: it is left
    /// as it is and the repair moves past it, never held at it for good.
    ///
    /// Revert-check: the `APIError.decodingError` case in `HistoryRecoveryRepair.askGmail`
    /// (the row is then unanswered and the bound stays just above it).
    @MainActor
    func testOwedRepair_unreadableAnswer_movesPastTheRow() async throws {
        let base = Date().addingTimeInterval(-3 * 86_400)
        try await seedRepairRow(id: "unreadable", date: base.addingTimeInterval(50), inbox: true, unread: false)
        try await seedRepairRow(id: "older", date: base.addingTimeInterval(10), inbox: false, unread: false)
        try await seedOwedRepair(upperBound: Date())
        configureQuietHistory()
        apiClient.listMessagesResponder = { query in
            guard query.hasPrefix("-in:spam -in:trash after:") else { return nil }
            return MessagesListResponse(
                messages: [MessageListItem(id: "older", threadId: "t-older")],
                nextPageToken: nil,
                resultSizeEstimate: 1
            )
        }
        apiClient.getMessageOperation = { id, _ in
            throw APIError.decodingError(CocoaError(.coderReadCorrupt))
        }

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        let unreadableExists = await messageExists(id: "unreadable")
        XCTAssertTrue(unreadableExists)
        let owedNow = try await fetchOwedRepair()
        let owed = try XCTUnwrap(owedNow)
        XCTAssertEqual(owed.upperBound, base.addingTimeInterval(10), "The bound moves to the batch's oldest row")
    }

    /// A user's action queued while the repair plans (here, while it asks Gmail) makes
    /// `apply` leave that row alone; the bound must stay above it, or the gap's deletion
    /// of it is never applied.
    ///
    /// Revert-check: pass `[]` as `skippedDates` to `progressAfterApply` in
    /// `IncrementalSyncOrchestrator.applyHistoryRecoveryRepair`.
    @MainActor
    func testOwedRepair_actionQueuedWhileItPlans_keepsTheRowOwed() async throws {
        let base = Date().addingTimeInterval(-3 * 86_400)
        try await seedRepairRow(id: "deleted-elsewhere", date: base.addingTimeInterval(50), inbox: true, unread: true)
        try await seedRepairRow(id: "older", date: base.addingTimeInterval(10), inbox: false, unread: false)
        try await seedOwedRepair(upperBound: Date())
        configureQuietHistory()
        apiClient.listMessagesResponder = { query in
            guard query.hasPrefix("-in:spam -in:trash after:") else { return nil }
            return MessagesListResponse(
                messages: [MessageListItem(id: "older", threadId: "t-older")],
                nextPageToken: nil,
                resultSizeEstimate: 1
            )
        }
        let stack = coreDataStack!
        apiClient.getMessageOperation = { id, _ in
            let context = stack.newBackgroundContext()
            await context.perform {
                _ = PendingActionBuilder().markAsRead().forMessage(id).pending().build(in: context)
            }
            try await stack.saveAsync(context: context)
            throw APIError.notFound(id)
        }

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        let stillThere = await messageExists(id: "deleted-elsewhere")
        XCTAssertTrue(stillThere, "The row a queued action names is left alone")
        let owedNow = try await fetchOwedRepair()
        let owed = try XCTUnwrap(owedNow)
        XCTAssertEqual(
            owed.upperBound.timeIntervalSince(base.addingTimeInterval(50)),
            0.001,
            accuracy: 0.0005,
            "The bound stays just above the row left alone"
        )
    }

    /// A full batch is compared newest first, so the request budget goes to its newest
    /// candidates and the bound moves to just above the newest one not asked.
    ///
    /// Revert-check: the `sortDescriptors` of the tie fetch in
    /// `HistoryRecoveryRepair.storedBatch`.
    @MainActor
    func testOwedRepair_fullBatch_asksTheNewestCandidatesFirst() async throws {
        let base = Date().addingTimeInterval(-3 * 86_400)
        let count = HistoryRecoveryRepair.batchRowLimit + 10
        let context = coreDataStack.newBackgroundContext()
        await context.perform {
            for index in 0..<count {
                _ = MessageBuilder()
                    .withId(String(format: "row-%04d", index))
                    .withDate(base.addingTimeInterval(TimeInterval(index)))
                    .read()
                    .build(in: context)
            }
        }
        try await coreDataStack.saveAsync(context: context)
        try await seedOwedRepair(upperBound: Date())
        configureQuietHistory()
        let asked = AskedIds()
        apiClient.getMessageOperation = { id, format in
            asked.insert(id, format: format)
            return GmailMessage(id: id, threadId: "t-\(id)", labelIds: [], snippet: nil, historyId: nil, internalDate: nil, payload: nil, sizeEstimate: nil)
        }

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        let newest = Set((count - HistoryRecoveryRepair.metadataRequestBudget..<count).map { String(format: "row-%04d", $0) })
        XCTAssertEqual(asked.ids, newest)
        let owedNow = try await fetchOwedRepair()
        let owed = try XCTUnwrap(owedNow)
        let firstUnasked = base.addingTimeInterval(TimeInterval(count - HistoryRecoveryRepair.metadataRequestBudget - 1))
        XCTAssertEqual(owed.upperBound.timeIntervalSince(firstUnasked), 0.001, accuracy: 0.0005)
    }

    /// A row Gmail fails on every time holds the bound only for a few runs; then the repair
    /// steps past it, so it cannot stop the repair, and every older row, for good.
    ///
    /// Revert-check: the `progressAfterStall` call in
    /// `IncrementalSyncOrchestrator.applyHistoryRecoveryRepair` (stage the applied
    /// progress as it is).
    @MainActor
    func testOwedRepair_rowGmailAlwaysFailsOn_isSteppedPastAfterTheLimit() async throws {
        let base = Date().addingTimeInterval(-3 * 86_400)
        let failingDate = base.addingTimeInterval(50)
        try await seedRepairRow(id: "failing", date: failingDate, inbox: true, unread: false)
        try await seedRepairRow(id: "older", date: base.addingTimeInterval(10), inbox: false, unread: false)
        try await seedOwedRepair(upperBound: Date())
        apiClient.listMessagesResponder = { query in
            guard query.hasPrefix("-in:spam -in:trash after:") else { return nil }
            return MessagesListResponse(
                messages: [MessageListItem(id: "older", threadId: "t-older")],
                nextPageToken: nil,
                resultSizeEstimate: 1
            )
        }
        apiClient.getMessageOperation = { _, _ in throw APIError.serverError(503) }

        // The first run moves the bound to just above the failing row; the next
        // `maximumRunsWithoutProgress` leave it there, and the last of them steps past it.
        let lastRun = HistoryRecoveryRepairPolicy.maximumRunsWithoutProgress + 1
        for run in 1...lastRun {
            await ModificationTracker.shared.reset()
            configureQuietHistory()
            _ = try await makeOrchestrator().performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )
            let owedNow = try await fetchOwedRepair()
            let owed = try XCTUnwrap(owedNow, "run \(run)")
            if run < lastRun {
                XCTAssertEqual(owed.upperBound.timeIntervalSince(failingDate), 0.001, accuracy: 0.0005, "run \(run)")
            } else {
                XCTAssertEqual(owed.upperBound, failingDate, "The bound steps past the failing row")
            }
        }
        let failingExists = await messageExists(id: "failing")
        XCTAssertTrue(failingExists, "A row given up on is left as it is")
    }

    /// An account-scoped failure ends the run, and nothing of the repair commits.
    ///
    /// Revert-check: the `rethrowIfRunAborting` call in `HistoryRecoveryRepair.askGmail`.
    @MainActor
    func testOwedRepair_accountScopedFailure_endsTheRunAndCommitsNothing() async throws {
        let date = Date().addingTimeInterval(-3 * 86_400)
        try await seedRepairRow(id: "archived-elsewhere", date: date, inbox: true, unread: true)
        try await seedRepairRow(id: "deleted-elsewhere", date: date.addingTimeInterval(1), inbox: true, unread: false)
        let upperBound = Date()
        try await seedOwedRepair(upperBound: upperBound)
        configureQuietHistory()
        apiClient.getMessageOperation = { id, _ in
            if id == "deleted-elsewhere" { throw APIError.notFound(id) }
            throw APIError.authenticationError
        }

        do {
            _ = try await makeOrchestrator().performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )
            XCTFail("An account-scoped failure must end the run")
        } catch {}

        let deletedExists = await messageExists(id: "deleted-elsewhere")
        XCTAssertTrue(deletedExists, "Nothing of the repair may commit")
        let owedNow = try await fetchOwedRepair()
        let owed = try XCTUnwrap(owedNow)
        XCTAssertEqual(owed.upperBound, upperBound)
    }

    private final class AskedIds: @unchecked Sendable {
        /// `@unchecked Sendable`: `lock` guards both sets.
        private let lock = NSLock()
        private var _ids: Set<String> = []
        private var _formats: Set<String> = []

        func insert(_ id: String, format: String) {
            lock.withLock {
                _ids.insert(id)
                _formats.insert(format)
            }
        }

        var ids: Set<String> { lock.withLock { _ids } }
        var formats: Set<String> { lock.withLock { _formats } }
    }

    private func configureQuietHistory() {
        apiClient.listHistoryError = nil
        apiClient.setHistoryResponsesByPageToken([
            (pageToken: nil, response: HistoryResponse(history: nil, nextPageToken: nil, historyId: "2000"))
        ])
    }

    private func seedOwedRepair(upperBound: Date) async throws {
        let context = coreDataStack.newBackgroundContext()
        try await HistoryRecoveryRepairCheckpointStore().stageOwed(
            upperBound: upperBound,
            accountEmail: Self.myEmail,
            in: context
        )
        try await coreDataStack.saveAsync(context: context)
    }

    private func fetchOwedRepair() async throws -> HistoryRecoveryRepairCheckpoint? {
        try await HistoryRecoveryRepairCheckpointStore().load(
            accountEmail: Self.myEmail,
            in: coreDataStack.newBackgroundContext()
        )
    }

    private func seedRepairRow(
        id: String,
        date: Date,
        inbox: Bool,
        unread: Bool,
        optimistic: Bool = false
    ) async throws {
        let context = coreDataStack.newBackgroundContext()
        await context.perform {
            var builder = MessageBuilder().withId(id).withDate(date)
            builder = unread ? builder.unread() : builder.read()
            if optimistic { builder = builder.fromMe() }
            let message = builder.build(in: context)
            if optimistic {
                message.messageId = MimeBuilder.messageId(forOptimisticMessageID: id)
            }
            message.hasInboxLabel = inbox
        }
        try await coreDataStack.saveAsync(context: context)
    }

    /// A queued conversation archive that names its messages in its payload, as
    /// `PendingActionsManager` writes one, under a conversation none of them is in.
    private func seedConversationArchive(naming messageIds: [String]) async throws {
        let context = coreDataStack.newBackgroundContext()
        await context.perform {
            _ = PendingActionBuilder()
                .withActionType(PendingAction.ActionType.archiveConversation.rawValue)
                .forConversation(UUID())
                .withPayload(["messageIds": messageIds])
                .pending()
                .build(in: context)
        }
        try await coreDataStack.saveAsync(context: context)
    }

    private func completePendingActions() async throws {
        let context = coreDataStack.newBackgroundContext()
        try await context.perform {
            for action in try context.fetch(PendingAction.fetchRequest()) {
                action.setValue("completed", forKey: "status")
            }
        }
        try await coreDataStack.saveAsync(context: context)
    }

    private func fetchRepairRowState(id: String) async throws -> (inbox: Bool, unread: Bool)? {
        let context = coreDataStack.newBackgroundContext()
        return try await context.perform {
            let request = Message.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", id)
            guard let message = try context.fetch(request).first else { return nil }
            return (message.hasInboxLabel, message.isUnread)
        }
    }

    /// Runs `body` with a 400-day-old install time, no
    /// `lastSuccessfulSyncTime`, and one stored received row
    /// `newestReceivedAgo` seconds old, in the suite's own defaults.
    @MainActor
    private func withRecoveryInstallBranch(
        newestReceivedAgo: TimeInterval,
        _ body: () async throws -> Void
    ) async throws {
        let now = Date().timeIntervalSince1970
        defaults.set(now - 400 * 86_400, forKey: "installTimestamp")
        defaults.removeObject(forKey: SyncConfig.lastSuccessfulSyncTimeKey)
        try await seedStoredMessage(
            id: "stored-received",
            internalDate: Date(timeIntervalSince1970: now - newestReceivedAgo),
            isFromMe: false
        )
        try await body()
    }

    /// A recovery killed after its second page resumes at its third when the
    /// expired cursor sends the next sync back to recovery: it fetches only
    /// what it had not saved and advances, in the save that clears the
    /// window and its progress, to the first attempt's pre-scan watermark.
    ///
    /// Revert-check: drop the `windowCheckpointStore.stageFreeze` call from
    /// the page completion of `PagedSyncListingAttempt.listRemainingPages`
    /// and the second run lists and fetches "r1" and "r2" again.
    /// Revert-check: advance to `profile.historyId` in place of
    /// `cursorHistoryId` in
    /// `IncrementalSyncOrchestrator.performHistoryRecoverySync` and the
    /// cursor is "8888".
    @MainActor
    func testCancelledRecoveryResumesFromStagedPageTokenWithoutRefetchingSavedPages() async throws {
        apiClient.listHistoryError = APIError.historyIdExpired
        apiClient.setMessageListWithPagination(
            [["r1"], ["r2"], ["r3"]],
            pageTokens: ["page-2", "page-3", nil]
        )
        for id in ["r1", "r2", "r3"] {
            apiClient.getMessageResponses[id] = makeFullMessage(id: id)
        }
        apiClient.listMessagesErrorsByPageToken["page-3"] = CancellationError()
        apiClient.profileResponse = GmailProfile(
            emailAddress: Self.myEmail,
            messagesTotal: 3,
            threadsTotal: 3,
            historyId: "7777"
        )

        do {
            _ = try await makeOrchestrator().performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )
            XCTFail("Positive control: the first recovery dies before its third page")
        } catch is CancellationError {
            // Expected.
        }
        let historyAfterKill = await fetchAccountHistoryId()
        XCTAssertEqual(historyAfterKill, Self.startingHistoryId)
        let progress = try await SyncWindowCheckpointStore.historyRecovery.load(
            accountEmail: Self.myEmail,
            in: coreDataStack.newBackgroundContext()
        )?.progress
        XCTAssertEqual(progress?.nextPageToken, "page-3")
        XCTAssertEqual(progress?.watermarkHistoryId, "7777")

        apiClient.listHistoryError = APIError.historyIdExpired
        apiClient.profileResponse = GmailProfile(
            emailAddress: Self.myEmail,
            messagesTotal: 3,
            threadsTotal: 3,
            historyId: "8888"
        )
        let fetchedBefore = apiClient.getMessageCalledIds.count
        let listedBefore = apiClient.listMessagesCallCount
        await ModificationTracker.shared.reset()

        let result = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertFalse(result.needsFollowUp)
        XCTAssertEqual(Array(apiClient.getMessageCalledIds.dropFirst(fetchedBefore)), ["r3"])
        XCTAssertEqual(apiClient.listMessagesCallCount - listedBefore, 1)
        XCTAssertEqual(apiClient.listMessagesLastPageToken, "page-3")
        for id in ["r1", "r2", "r3"] {
            let stored = await messageExists(id: id)
            XCTAssertTrue(stored, "\(id) is stored")
        }
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "7777")
        let cleared = try await SyncWindowCheckpointStore.historyRecovery.load(
            accountEmail: Self.myEmail,
            in: coreDataStack.newBackgroundContext()
        )
        XCTAssertNil(cleared, "The advancing save clears the recovery window and its progress")
    }

    /// A recovery page failure, a kill, and a resumed attempt whose own page
    /// is clean: the failure rode in the progress, so it is recorded in the
    /// ledger and the cursor stays at the expired value. The held completion
    /// keeps the listing, ended, so the next attempt lists nothing, fetches
    /// the ledger's message alone and advances to the first attempt's
    /// watermark (sync-engine#5).
    ///
    /// Revert-check: use `listedResult` alone in place of
    /// `prior?.merging(into: listedResult)` in
    /// `PagedSyncListingAttempt.listRemainingPages` and the resumed recovery
    /// advances to "7777" with "r1" never stored. Drop the
    /// `progress: .heldCompletion(…)` of
    /// `PagedSyncListingAttempt.stageHeldCompletion` and the held window has
    /// no progress and the third attempt lists both pages again; so it does
    /// with `listRemainingPages`' early return for an ended listing removed.
    @MainActor
    func testRecoveryFailureBeforeAKillHoldsTheResumedRecovery() async throws {
        apiClient.listHistoryError = APIError.historyIdExpired
        apiClient.setMessageListWithPagination([["r1"], ["r2"]], pageTokens: ["page-2", nil])
        apiClient.getMessageResponses["r2"] = makeFullMessage(id: "r2")
        apiClient.getMessageErrors["r1"] = APIError.timeout
        apiClient.listMessagesErrorsByPageToken["page-2"] = CancellationError()
        apiClient.profileResponse = GmailProfile(
            emailAddress: Self.myEmail,
            messagesTotal: 2,
            threadsTotal: 2,
            historyId: "7777"
        )

        do {
            _ = try await makeOrchestrator().performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )
            XCTFail("Positive control: the first recovery dies before its second page")
        } catch is CancellationError {
            // Expected.
        }
        let killedListing = try await SyncWindowCheckpointStore.historyRecovery.load(
            accountEmail: Self.myEmail,
            in: coreDataStack.newBackgroundContext()
        )
        let firstListing = try XCTUnwrap(killedListing?.progress)

        apiClient.listHistoryError = APIError.historyIdExpired
        await ModificationTracker.shared.reset()
        let result = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertTrue(result.needsFollowUp)
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, Self.startingHistoryId)
        let rows = await fetchLedgerRows()
        XCTAssertEqual(rows.map(\.gmailMessageId), ["r1"])
        let held = try await SyncWindowCheckpointStore.historyRecovery.load(
            accountEmail: Self.myEmail,
            in: coreDataStack.newBackgroundContext()
        )
        XCTAssertNotNil(held, "A held recovery keeps its window")
        XCTAssertEqual(
            held?.progress,
            .heldCompletion(watermarkHistoryId: "7777", listingStartedAt: firstListing.listingStartedAt),
            "and its listing, ended, with the first attempt's watermark and start and no failure carried"
        )

        // Once "r1" can be fetched the retry stores it and the cursor moves
        // to the first attempt's watermark, with nothing listed.
        apiClient.getMessageErrors["r1"] = nil
        apiClient.getMessageResponses["r1"] = makeFullMessage(id: "r1")
        apiClient.listHistoryError = APIError.historyIdExpired
        apiClient.profileResponse = GmailProfile(
            emailAddress: Self.myEmail,
            messagesTotal: 2,
            threadsTotal: 2,
            historyId: "8888"
        )
        await ModificationTracker.shared.reset()
        let listedBefore = apiClient.listMessagesCallCount
        let fetchedBefore = apiClient.getMessageCalledIds.count
        let recovered = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertFalse(recovered.needsFollowUp)
        XCTAssertEqual(apiClient.listMessagesCallCount - listedBefore, 0, "The held listing had ended")
        XCTAssertEqual(Array(apiClient.getMessageCalledIds.dropFirst(fetchedBefore)), ["r1"])
        let advanced = await fetchAccountHistoryId()
        XCTAssertEqual(advanced, "7777")
    }

    /// A held recovery whose failing set could not be staged (the ledger read in
    /// `recordFailure` failed) freezes its window alone, so the next attempt lists the
    /// window again and asks for the failed message again, and holds while it still fails.
    /// Kept as an ended listing, that attempt listed nothing, found no ledger row and
    /// advanced past "r1", which was never stored (the review of sync-engine#5).
    ///
    /// Revert-check: stage `.heldCompletion` whatever `failuresReachedTheLedger` says in
    /// `PagedSyncListingAttempt.stageHeldCompletion` (the second attempt lists nothing
    /// and advances to "7777").
    @MainActor
    func testHeldRecoveryWhoseFailuresWereNotStaged_listsItsWindowAgain() async throws {
        apiClient.listHistoryError = APIError.historyIdExpired
        apiClient.setMessageListWithPagination([["r1"]], pageTokens: [nil])
        apiClient.getMessageErrors["r1"] = APIError.timeout
        apiClient.profileResponse = GmailProfile(
            emailAddress: Self.myEmail,
            messagesTotal: 1,
            threadsTotal: 1,
            historyId: "7777"
        )
        // Recovery's up-front ledger read goes through; `recordFailure`'s fails.
        let ledgerFailingContext = EntityFetchFailingContext(
            failingEntityName: "AbandonedSyncMessage",
            coordinator: testStack.persistentContainer.persistentStoreCoordinator,
            succeedingFirst: 1
        )
        var contextCount = 0
        // The incremental run's own context first; recovery builds the second.
        let sut = makeOrchestrator(makeSyncContext: { [coreDataStack] in
            contextCount += 1
            return contextCount == 1 ? coreDataStack!.newBackgroundContext() : ledgerFailingContext
        })

        let held = try await sut.performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertTrue(held.needsFollowUp)
        XCTAssertGreaterThan(ledgerFailingContext.failedFetches, 0, "Positive control: the staging read failed")
        let latched = await failureTracker.hasUnstagedFailingSet
        XCTAssertTrue(latched, "Positive control: the failing set never reached the ledger")
        let heldHistoryId = await fetchAccountHistoryId()
        XCTAssertEqual(heldHistoryId, Self.startingHistoryId)
        let frozen = try await SyncWindowCheckpointStore.historyRecovery.load(
            accountEmail: Self.myEmail,
            in: coreDataStack.newBackgroundContext()
        )
        XCTAssertNotNil(frozen, "Positive control: the window is frozen")
        XCTAssertNil(frozen?.progress, "Nothing durable names the failure, so the listing is not kept")

        apiClient.listHistoryError = APIError.historyIdExpired
        await ModificationTracker.shared.reset()
        let listedBefore = apiClient.listMessagesCallCount
        let fetchedBefore = apiClient.getMessageCalledIds.count
        let retry = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertGreaterThan(apiClient.listMessagesCallCount - listedBefore, 0, "The window is listed again")
        XCTAssertTrue(apiClient.getMessageCalledIds.dropFirst(fetchedBefore).contains("r1"))
        XCTAssertTrue(retry.needsFollowUp)
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, Self.startingHistoryId, "Still failing, so still held")
        let rows = await fetchLedgerRows()
        XCTAssertEqual(rows.map(\.gmailMessageId), ["r1"], "The retry staged what the first could not")
    }

    /// A resumed recovery advances to its first attempt's watermark, so the
    /// last-sync time it records is that listing's start. Recorded as the
    /// time it finished, a recovery after the watermark's history expired
    /// listed from then (less 10 minutes) and never listed the mail that
    /// arrived between the attempts.
    ///
    /// Revert-check: call `failureTracker.commit(advancePlan)` without
    /// `listingStartedAt` in `IncrementalSyncOrchestrator.performHistoryRecoverySync`
    /// and the recorded time is now.
    @MainActor
    func testResumedRecoveryRecordsItsFirstAttemptsListingStartAsTheLastSync() async throws {
        let now = Date().timeIntervalSince1970
        let listingStartedAt = now - 2 * 3600
        let context = coreDataStack.newBackgroundContext()
        try await SyncWindowCheckpointStore.historyRecovery.stageFreeze(
            windowStart: now - 3 * 3600,
            progress: PagedSyncProgress(
                watermarkHistoryId: "7777",
                listingStartedAt: listingStartedAt,
                nextPageToken: "page-2",
                fetchFailedIds: [],
                persistenceFailedIds: [],
                resolvedTrackedIds: []
            ),
            accountEmail: Self.myEmail,
            in: context
        )
        try await context.perform { try context.save() }
        apiClient.listHistoryError = APIError.historyIdExpired
        apiClient.setMessageListWithPagination([["r1"], ["r2"]], pageTokens: ["page-2", nil])
        apiClient.getMessageResponses["r2"] = makeFullMessage(id: "r2")
        apiClient.profileResponse = GmailProfile(
            emailAddress: Self.myEmail,
            messagesTotal: 2,
            threadsTotal: 2,
            historyId: "8888"
        )

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertEqual(apiClient.listMessagesLastPageToken, "page-2", "Positive control: the recovery resumed")
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "7777")
        XCTAssertEqual(
            defaults.double(forKey: SyncConfig.lastSuccessfulSyncTimeKey), listingStartedAt,
            accuracy: 0.001
        )
    }

    /// A resumed listing's start was read from the device's clock. With that clock
    /// ahead of Gmail's, the recorded last-sync time is that start moved by the
    /// clock's lead, never the start as read: recorded as read, it is a time Gmail
    /// had not reached when the listing began.
    ///
    /// Revert-check: drop `- serverTime.deviceClockLead()` from
    /// `SyncFailureTracker.recordResolvedProgress` and the recorded time is the
    /// start as read.
    @MainActor
    func testResumedRecovery_withTheDeviceClockAhead_recordsItsListingStartMovedByTheLead() async throws {
        let lead: TimeInterval = 3600
        serverTime.serverOffsetFromDevice = -lead
        let now = Date().timeIntervalSince1970
        let listingStartedAt = now - 2 * 3600
        let context = coreDataStack.newBackgroundContext()
        try await SyncWindowCheckpointStore.historyRecovery.stageFreeze(
            windowStart: now - 3 * 3600,
            progress: PagedSyncProgress(
                watermarkHistoryId: "7777",
                listingStartedAt: listingStartedAt,
                nextPageToken: "page-2",
                fetchFailedIds: [],
                persistenceFailedIds: [],
                resolvedTrackedIds: []
            ),
            accountEmail: Self.myEmail,
            in: context
        )
        try await context.perform { try context.save() }
        apiClient.listHistoryError = APIError.historyIdExpired
        apiClient.setMessageListWithPagination([["r1"], ["r2"]], pageTokens: ["page-2", nil])
        apiClient.getMessageResponses["r2"] = makeFullMessage(id: "r2")
        apiClient.profileResponse = GmailProfile(
            emailAddress: Self.myEmail,
            messagesTotal: 2,
            threadsTotal: 2,
            historyId: "8888"
        )

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertEqual(apiClient.listMessagesLastPageToken, "page-2", "Positive control: the recovery resumed")
        XCTAssertEqual(
            defaults.double(forKey: SyncConfig.lastSuccessfulSyncTimeKey), listingStartedAt - lead,
            accuracy: 0.001
        )
    }

    /// History has expired and recovery lists one fetchable message, "m-rec".
    private func configureCleanRecoveryListing() {
        apiClient.listHistoryError = APIError.historyIdExpired
        apiClient.listMessagesResponse = MessagesListResponse(
            messages: [MessageListItem(id: "m-rec", threadId: "t-m-rec")],
            nextPageToken: nil,
            resultSizeEstimate: 1
        )
        apiClient.getMessageResponses["m-rec"] = makeFullMessage(id: "m-rec")
        apiClient.profileResponse = GmailProfile(
            emailAddress: Self.myEmail,
            messagesTotal: 1,
            threadsTotal: 1,
            historyId: "7777"
        )
    }

    /// History recovery reuses one sync context for every listed page, like
    /// initial sync; each saved page must be turned back into faults so the
    /// context does not keep every recovered message realized.
    ///
    /// Revert-check: remove `SyncContextPageObjectRelease.release` from a
    /// page's save (`SyncRunCommit.saveIntermediate(.pageRollups)`, which the
    /// page completion of `PagedSyncListingAttempt.listRemainingPages` asks
    /// for) and all 12 recovered messages stay realized.
    @MainActor
    func testRecoveryReleasesEachSavedPageFromTheSyncContext() async throws {
        apiClient.listHistoryError = APIError.historyIdExpired
        let pages = (0..<3).map { page in (0..<4).map { "rec-p\(page)-m\($0)" } }
        var responses: [String: MessagesListResponse] = [:]
        for (index, ids) in pages.enumerated() {
            let key = index == 0 ? "__first_page__" : "page-\(index + 1)"
            responses[key] = MessagesListResponse(
                messages: ids.map { MessageListItem(id: $0, threadId: "t-\($0)") },
                nextPageToken: index == pages.count - 1 ? nil : "page-\(index + 2)",
                resultSizeEstimate: 12
            )
        }
        apiClient.paginatedListMessagesResponses = responses
        for (offset, id) in pages.joined().enumerated() {
            apiClient.getMessageResponses[id] = GmailMessageBuilder()
                .withId(id)
                .withThreadId("t-\(id)")
                .withLabels(["INBOX"])
                .withFrom("sender\(offset)@example.com", name: "Sender \(offset)")
                .withTo([Self.myEmail])
                .build()
        }
        apiClient.profileResponse = GmailProfile(
            emailAddress: Self.myEmail,
            messagesTotal: 12,
            threadsTotal: 12,
            historyId: "7777"
        )
        let syncContext = coreDataStack.newBackgroundContext()

        _ = try await makeOrchestrator(makeSyncContext: { syncContext }).performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "7777", "Positive control: the recovery completed")
        let recovered = await messageExists(id: "rec-p2-m3")
        XCTAssertTrue(recovered)
        let realizedMessages = await syncContext.perform {
            syncContext.registeredObjects.filter { $0 is Message && !$0.isFault }.count
        }
        XCTAssertLessThanOrEqual(
            realizedMessages, 4,
            "The recovery context must not keep every saved message of the run realized"
        )
    }

    // MARK: - A quiet run commits nothing (background-energy#4)

    /// A run that finds no change after a clean run stages only values the
    /// store already holds, so its sync context has nothing to save: no store
    /// commit and no persistent-history transaction for an idle minute. It
    /// still records the sync, whose time is history recovery's floor and the
    /// start of the missed-message window, and still posts the two
    /// notifications other screens refresh on (architecture review 2026-11,
    /// background-energy#4, first step).
    ///
    /// Revert-check: the `alreadyHolds` skip in
    /// `SyncFailureCounterCheckpointStore.stage` (the counter's `updatedAt`
    /// is restamped), and the `account.historyId != historyId` check in
    /// `AccountPersister.setAccountHistoryId` (the equal cursor marks the
    /// row updated). Either alone makes the second run save its context.
    @MainActor
    func testQuietRun_afterACleanRun_savesNothingYetRecordsTheSync() async throws {
        configureQuietHistory()
        let contexts = SyncContextRecorder(coreDataStack: coreDataStack)
        _ = try await makeOrchestrator(makeSyncContext: contexts.make).performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )
        let firstRunHistoryId = await fetchAccountHistoryId()
        XCTAssertEqual(firstRunHistoryId, "2000", "The first run moved the cursor and saved")
        let counterAfterFirstRun = try await fetchFailureCounter()
        XCTAssertEqual(counterAfterFirstRun, 0)
        let earlierSync = Date().addingTimeInterval(-10 * 60)
        defaults.set(earlierSync.timeIntervalSince1970, forKey: SyncConfig.lastSuccessfulSyncTimeKey)

        let syncCompleted = expectation(forNotification: .syncCompleted, object: nil)
        let cleanupFinished = expectation(forNotification: .conversationCleanupFinished, object: nil)
        let saves = contexts.startRecordingSaves()
        _ = try await makeOrchestrator(makeSyncContext: contexts.make).performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )
        contexts.stopRecordingSaves()
        await fulfillment(of: [syncCompleted, cleanupFinished], timeout: 5)

        XCTAssertGreaterThan(contexts.madeSinceRecordingStarted, 0, "The run made its context through the seam")
        XCTAssertEqual(saves.count, 0, "Nothing changed, so the sync context saved nothing: \(saves.summaries)")
        let lastSync = await failureTracker.lastSuccessfulSyncTime
        let recordedSync = try XCTUnwrap(lastSync)
        XCTAssertGreaterThan(recordedSync, earlierSync.addingTimeInterval(60), "The sync is still recorded")
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "2000")
        let counter = try await fetchFailureCounter()
        XCTAssertEqual(counter, 0)
    }

    /// A run whose history slice found nothing but whose missed-message check
    /// failed to fetch mail Gmail has and the device lacks is no quiet run:
    /// the foreground's periodic loop asks again at the base interval rather
    /// than lengthening it (`SyncCadencePolicy`; adaptive cadence review P2).
    /// The control: the same run with the fetch succeeding reads as quiet.
    ///
    /// Revert-check: dropping `missedMessageFetchFailed:` from the result the
    /// success path of `IncrementalSyncOrchestrator.performSync` builds fails
    /// this.
    @MainActor
    func testQuietSliceWithAFailedMissedFetch_isNotAQuietRun() async throws {
        configureQuietHistory()
        apiClient.listMessagesResponse = MessagesListResponse(
            messages: [MessageListItem(id: "missed-1", threadId: "t-missed-1")],
            nextPageToken: nil,
            resultSizeEstimate: 1
        )
        apiClient.getMessageErrors["missed-1"] = APIError.serverError(503)

        let failed = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertTrue(apiClient.getMessageCalledIds.contains("missed-1"), "Positive control: the check tried it")
        XCTAssertEqual(failed.newMessagesCount, 0)
        XCTAssertEqual(failed.labelChangesProcessed, 0)
        XCTAssertFalse(failed.hadWarnings, "Not a warning: a term of its own")
        XCTAssertTrue(failed.missedMessageFetchFailed)
        XCTAssertFalse(failed.foundNothing)

        apiClient.getMessageErrors["missed-1"] = nil
        apiClient.getMessageResponses["missed-1"] = makeFullMessage(id: "missed-1")
        configureQuietHistory()
        await ModificationTracker.shared.reset()
        let fetched = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )
        XCTAssertFalse(fetched.missedMessageFetchFailed)
        XCTAssertTrue(fetched.foundNothing, "The control: the fetch succeeded")
    }

    /// The skip is for an unchanged row only: a clean run after a held one
    /// still resets the counter, and saves to do it.
    ///
    /// Revert-check: the payload comparison in
    /// `SyncFailureCounterCheckpointStore.alreadyHolds` (made to compare the
    /// account alone, the reset is skipped and the count stays 1).
    @MainActor
    func testCleanRun_afterAHeldRun_stillResetsTheCounter() async throws {
        try await seedFailureCounter(1, lastStrikeAt: strikeClock.now())
        configureQuietHistory()

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        let strikes = try await fetchFailureStrikes()
        XCTAssertEqual(strikes?.count, 0)
        XCTAssertNil(strikes?.lastStrikeAt)
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "2000")
    }

    // MARK: - Rate limits and held replays (sync-engine#3)

    /// A run whose message GET was still refused for a rate limit when its fetches ended
    /// says so, and `SyncEngine` waits before the next run (`SyncRateLimitBackoff`). A run
    /// held by a timeout does not.
    ///
    /// Revert-check: the `rateLimitEvidence:` argument of the slice path's result in
    /// `IncrementalSyncOrchestrator` (the first run reports `.none`).
    @MainActor
    func testHeldRun_rateLimitedToTheEnd_reportsItsFetchesEndedRateLimited() async throws {
        apiClient.setHistoryResponsesByPageToken(makeSinglePageHistory(messageId: "m-stuck"))
        apiClient.getMessageErrors["m-stuck"] = APIError.rateLimited(retryAfter: nil)

        let limited = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertTrue(limited.needsFollowUp)
        XCTAssertEqual(limited.rateLimitEvidence, .limited)

        apiClient.getMessageErrors["m-stuck"] = APIError.timeout
        let timedOut = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertTrue(timedOut.needsFollowUp)
        XCTAssertEqual(timedOut.rateLimitEvidence, .unlimited)
    }

    /// A replay of a held slice does not fetch again what the held run already stored
    /// (`SliceReplayFilter`): it fetches the rest, and the stored ID is not counted as
    /// persisted, so it ends no storage backoff.
    ///
    /// Revert-check: pass `historyResult.newMessageIds` to the fetch phase in place of
    /// `replayPartition.idsToFetch` (`m-stored` is fetched again).
    @MainActor
    func testReplayOfAHeldSlice_doesNotFetchWhatTheHeldRunStored() async throws {
        try await seedFailureCounter(1, lastStrikeAt: strikeClock.now())
        try await seedStoredMessage(id: "m-stored", internalDate: Date(timeIntervalSince1970: 1_699_000_000), isFromMe: false)
        apiClient.setHistoryResponsesByPageToken(makeSinglePageHistory(messageIds: ["m-stored", "m-stuck"]))
        apiClient.getMessageResponses["m-stored"] = makeFullMessage(id: "m-stored")
        apiClient.getMessageErrors["m-stuck"] = APIError.timeout

        let result = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertFalse(apiClient.getMessageCalledIds.contains("m-stored"))
        XCTAssertTrue(apiClient.getMessageCalledIds.contains("m-stuck"))
        XCTAssertEqual(result.newMessagesCount, 0)
        XCTAssertTrue(result.needsFollowUp)
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, Self.startingHistoryId)
        let rows = await fetchLedgerRows()
        XCTAssertEqual(rows.map(\.gmailMessageId), ["m-stuck"], "Only the failure is deferred")
    }

    /// Once the rest of a held slice succeeds the cursor advances: the stored ID it did not
    /// fetch is stored, not a message passed unfetched, and is still not counted.
    ///
    /// HONEST SCOPE: pins the advance with an ID skipped; the skip itself is the test above's.
    @MainActor
    func testReplayOfAHeldSlice_whoseRestSucceeds_advancesTheCursor() async throws {
        try await seedFailureCounter(1, lastStrikeAt: strikeClock.now())
        try await seedStoredMessage(id: "m-stored", internalDate: Date(timeIntervalSince1970: 1_699_000_000), isFromMe: false)
        apiClient.setHistoryResponsesByPageToken(makeSinglePageHistory(messageIds: ["m-stored", "m-late"]))
        apiClient.getMessageResponses["m-stored"] = makeFullMessage(id: "m-stored")
        apiClient.getMessageResponses["m-late"] = makeFullMessage(id: "m-late")

        let result = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertEqual(apiClient.getMessageCalledIds, ["m-late"])
        XCTAssertEqual(result.newMessagesCount, 1, "Only the message this run stored is counted")
        XCTAssertFalse(result.needsFollowUp)
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "2000")
        let strikes = try await fetchFailureStrikes()
        XCTAssertEqual(strikes?.count, 0)
    }

    /// A slice's first run fetches every ID, stored or not, as before: only a replay of a
    /// slice an earlier run attempted leaves stored ones out.
    ///
    /// Revert-check: `isReplay` in `IncrementalSyncOrchestrator` set to `true` (`m-stored` is
    /// not fetched).
    @MainActor
    func testFirstRunOnASlice_fetchesAStoredMessage() async throws {
        try await seedStoredMessage(id: "m-stored", internalDate: Date(timeIntervalSince1970: 1_699_000_000), isFromMe: false)
        apiClient.setHistoryResponsesByPageToken(makeSinglePageHistory(messageIds: ["m-stored"]))
        apiClient.getMessageResponses["m-stored"] = makeFullMessage(id: "m-stored")

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertEqual(apiClient.getMessageCalledIds, ["m-stored"])
    }

    /// A run that stored a batch and then ended before its final save (here a quota abort,
    /// which stages no strike; a kill, an expiry or a cancellation leave the same state) left
    /// the next run its slice to list again. That run does not fetch again what the first
    /// one's batch save stored: it fetches the rest, and advances (sync-persist-path#3).
    ///
    /// Revert-check: `sliceAttempts.wasAttempted(slicePosition)` dropped from `isReplay` in
    /// `IncrementalSyncOrchestrator` (the second run fetches all 51 messages again).
    @MainActor
    func testReplayOfASliceWhoseRunEndedBeforeItsSave_doesNotFetchWhatItsBatchSaveStored() async throws {
        let ids = (0...SyncConfig.messageBatchSize).map { String(format: "m-%03d", $0) }
        let last = try XCTUnwrap(ids.last)
        apiClient.setHistoryResponsesByPageToken(makeSinglePageHistory(messageIds: ids))
        for id in ids {
            apiClient.getMessageResponses[id] = makeFullMessage(id: id)
        }
        apiClient.getMessageErrors[last] = APIError.quotaExhausted("daily limit")

        do {
            _ = try await makeOrchestrator().performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )
            XCTFail("Positive control: the first run aborts in its second batch")
        } catch let error as APIError {
            guard case .quotaExhausted = error else { return XCTFail("Unexpected error: \(error)") }
        }
        let firstRunFetched = apiClient.getMessageCalledIds.count
        XCTAssertEqual(firstRunFetched, ids.count, "Positive control: the first run fetched every ID")
        let strikes = try await fetchFailureStrikes()
        XCTAssertEqual(strikes?.count ?? 0, 0, "Positive control: the abort staged no strike")
        let storedAfterAbort = try await storedMessageCount(ids: ids)
        XCTAssertEqual(storedAfterAbort, SyncConfig.messageBatchSize, "Positive control: the first batch was saved")
        let cursorAfterAbort = await fetchAccountHistoryId()
        XCTAssertEqual(cursorAfterAbort, Self.startingHistoryId)

        apiClient.getMessageErrors[last] = nil
        await ModificationTracker.shared.reset()
        let result = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertEqual(Array(apiClient.getMessageCalledIds.dropFirst(firstRunFetched)), [last])
        XCTAssertEqual(result.newMessagesCount, 1, "Only the message this run stored is counted")
        XCTAssertFalse(result.needsFollowUp)
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "2000")
        XCTAssertNil(
            defaults.string(forKey: SyncConfig.lastAttemptedHistorySliceKey),
            "The advancing run removes the attempt"
        )
    }

    /// A slice with nothing to fetch records no attempt and removes none: a quiet run
    /// writes nothing for the marker (background-energy#4's rule, from the review of
    /// sync-persist-path#3).
    ///
    /// Revert-check: record the attempt whatever the slice holds in
    /// `IncrementalSyncOrchestrator` (a write and a removal), or drop the guard in
    /// `HistorySliceAttemptMarker.forgetAttempt` (a removal).
    @MainActor
    func testQuietSlice_writesNoAttempt() async throws {
        let recording = try XCTUnwrap(KeyWriteRecordingDefaults(suiteName: suiteName))
        defaults = recording
        configureQuietHistory()

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "2000", "Positive control: the run advanced")
        XCTAssertEqual(recording.writes(of: SyncConfig.lastAttemptedHistorySliceKey), 0)
    }

    /// An attempt is of one position: the cursor and the continuation token it listed from.
    /// A run from the same cursor and a staged continuation lists a part of history no run
    /// attempted yet, so it fetches every ID, stored or not.
    ///
    /// Revert-check: `pageToken:` passed `nil` in `IncrementalSyncOrchestrator`'s
    /// `HistorySliceAttemptMarker.position(…)` (`m-stored` is not fetched).
    @MainActor
    func testRunFromAContinuationOfAnAttemptedCursor_fetchesAStoredMessage() async throws {
        HistorySliceAttemptMarker(defaults: defaults).recordAttempt(
            HistorySliceAttemptMarker.position(
                accountEmail: Self.myEmail,
                historyId: Self.startingHistoryId,
                pageToken: nil
            )
        )
        try await seedHistoryCheckpoint(pageToken: "page-2")
        try await seedStoredMessage(id: "m-stored", internalDate: Date(timeIntervalSince1970: 1_699_000_000), isFromMe: false)
        apiClient.setHistoryResponsesByPageToken(
            makeSinglePageHistory(messageIds: ["m-stored"]).map { (pageToken: "page-2", response: $0.response) }
        )
        apiClient.getMessageResponses["m-stored"] = makeFullMessage(id: "m-stored")

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertEqual(apiClient.getMessageCalledIds, ["m-stored"])
    }

    /// A stored row a sync ledger row names is fetched again on a replay: a deferred row can
    /// stand beside a stored row whose body write failed.
    ///
    /// Revert-check: drop `ledgerIds` from `SliceReplayFilter.storedIdsSafeToSkip`'s
    /// candidates (`m-stored` is not fetched).
    @MainActor
    func testReplayOfAHeldSlice_fetchesAStoredMessageTheLedgerNames() async throws {
        try await seedFailureCounter(1, lastStrikeAt: strikeClock.now())
        try await seedStoredMessage(id: "m-stored", internalDate: Date(timeIntervalSince1970: 1_699_000_000), isFromMe: false)
        try await seedLedgerRow(id: "m-stored", state: .deferred)
        apiClient.setHistoryResponsesByPageToken(makeSinglePageHistory(messageIds: ["m-stored"]))
        apiClient.getMessageResponses["m-stored"] = makeFullMessage(id: "m-stored")

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertEqual(apiClient.getMessageCalledIds, ["m-stored"])
    }

    /// A stored row an abandoned or an exhausted ledger row names is fetched again on a replay,
    /// as a deferred one's is: the ledger is read in any state.
    ///
    /// Revert-check: `gmailMessageId IN %@` in `SliceReplayFilter`'s ledger read narrowed
    /// with `AND state == "deferred"` (neither is fetched).
    @MainActor
    func testReplayOfAHeldSlice_fetchesStoredMessagesAbandonedOrExhaustedRowsName() async throws {
        try await seedFailureCounter(1, lastStrikeAt: strikeClock.now())
        for id in ["m-abandoned", "m-exhausted"] {
            try await seedStoredMessage(id: id, internalDate: Date(timeIntervalSince1970: 1_699_000_000), isFromMe: false)
            apiClient.getMessageResponses[id] = makeFullMessage(id: id)
        }
        // Not due for the drain, which would fetch it whatever the replay does.
        try await seedLedgerRow(id: "m-abandoned", state: .abandoned, nextRetryAt: Date(timeIntervalSinceNow: 86_400))
        try await seedLedgerRow(
            id: "m-exhausted",
            state: .exhausted,
            retryCount: Int16(SyncConfig.maxAbandonedMessageRetries)
        )
        apiClient.setHistoryResponsesByPageToken(makeSinglePageHistory(messageIds: ["m-abandoned", "m-exhausted"]))

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertEqual(Set(apiClient.getMessageCalledIds.filter { $0.hasPrefix("m-") }), ["m-abandoned", "m-exhausted"])
    }

    /// While the failure tracker holds its staging latch (the last failing set never reached
    /// the ledger) a replay fetches everything: a stored row whose update failed then has no
    /// ledger row to say so, and skipped it would be dropped without a trace.
    ///
    /// Revert-check: `lastFailingSetIsStaged:` passed `true` in `IncrementalSyncOrchestrator`
    /// (`m-stored` is not fetched).
    @MainActor
    func testReplayOfAHeldSlice_whileTheStagingLatchIsSet_fetchesEverything() async throws {
        try await seedFailureCounter(1, lastStrikeAt: strikeClock.now())
        try await seedStoredMessage(id: "m-stored", internalDate: Date(timeIntervalSince1970: 1_699_000_000), isFromMe: false)
        await failureTracker.recordFailure(fetchFailedIds: ["m-stored"], in: try FailingReadStore.makeFailingContext())
        let latched = await failureTracker.hasUnstagedFailingSet
        XCTAssertTrue(latched, "The failing set was not staged")
        apiClient.setHistoryResponsesByPageToken(makeSinglePageHistory(messageIds: ["m-stored"]))
        apiClient.getMessageResponses["m-stored"] = makeFullMessage(id: "m-stored")

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertEqual(apiClient.getMessageCalledIds, ["m-stored"])
    }

    /// A replay rolls up the conversations of the rows it does not fetch. A held run that threw
    /// after a batch save rolled its tracker back, so what that batch saved was never rolled up;
    /// the replay's refetch used to track those conversations again, and a skipped row does not.
    ///
    /// Revert-check: the `trackModifiedConversations(replayPartition.skippedConversationIDs…)`
    /// in `IncrementalSyncOrchestrator` (the conversation stays in the inbox with no INBOX
    /// message).
    @MainActor
    func testReplayOfAHeldSlice_rollsUpTheConversationsOfTheRowsItSkips() async throws {
        try await seedFailureCounter(1, lastStrikeAt: strikeClock.now())
        let conversationID = try await seedConversationLeftInTheInbox(messageID: "m-stored")
        apiClient.setHistoryResponsesByPageToken(makeSinglePageHistory(messageIds: ["m-stored", "m-stuck"]))
        apiClient.getMessageErrors["m-stuck"] = APIError.timeout

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertFalse(apiClient.getMessageCalledIds.contains("m-stored"))
        let readContext = coreDataStack.newBackgroundContext()
        let hasInbox = try await readContext.perform {
            let conversation = try XCTUnwrap(readContext.existingObject(with: conversationID) as? Conversation)
            return conversation.hasInbox
        }
        XCTAssertFalse(hasInbox, "The skipped row's conversation was rolled up")
    }

    /// A history recovery's result says nothing about a rate limit, so it cannot end a wait
    /// Gmail may still hold the account to: only a slice's fetches are read for it.
    ///
    /// Revert-check: `rateLimitEvidence`'s default in `IncrementalSyncResult` set to
    /// `.unlimited`.
    @MainActor
    func testHistoryRecovery_reportsNoRateLimitEvidence() async throws {
        configureCleanRecoveryListing()

        let result = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertEqual(result.rateLimitEvidence, .none)
    }

    /// While any outbound send record exists the replay fetches everything: a record whose
    /// message ID is still a marker is matched to its echo by the RFC Message-ID in the full
    /// payload, which only a fetch reads.
    ///
    /// Revert-check: the record count's `guard` in `SliceReplayFilter.storedIdsSafeToSkip`
    /// (`m-stored` is not fetched).
    @MainActor
    func testReplayOfAHeldSlice_whileASendRecordExists_fetchesEverything() async throws {
        try await seedFailureCounter(1, lastStrikeAt: strikeClock.now())
        try await seedStoredMessage(id: "m-stored", internalDate: Date(timeIntervalSince1970: 1_699_000_000), isFromMe: false)
        let context = coreDataStack.newBackgroundContext()
        try await context.perform {
            let record = OutboundSendMutationRecord(context: context)
            record.id = "local-send"
            record.createdAt = Date(timeIntervalSince1970: 1_699_000_000)
            record.remoteCommittedMessageId = OutboundSendRemoteState.notSentMessageID
            try context.save()
        }
        apiClient.setHistoryResponsesByPageToken(makeSinglePageHistory(messageIds: ["m-stored"]))
        apiClient.getMessageResponses["m-stored"] = makeFullMessage(id: "m-stored")

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertEqual(apiClient.getMessageCalledIds, ["m-stored"])
    }

    // MARK: - Damaged body repair (gap-mime-decoding-i18n#5)

    /// A queued message whose stored body shows a wrong decode is fetched again and its row
    /// rewritten by the run, which still saves and advances as before, and leaves the queue.
    /// No ledger row is written for it.
    ///
    /// Revert-check: the Phase 2c `repairDamagedBodies` call in
    /// `IncrementalSyncOrchestrator.performSync` (made `.empty`, the row keeps U+FFFD and the
    /// ID stays queued).
    @MainActor
    func testRun_refetchesAQueuedDamagedBody_andSettlesTheQueue() async throws {
        try await seedStoredMessage(id: "m-damaged", internalDate: Date(timeIntervalSince1970: 1_700_000_000), isFromMe: false)
        try await setBodyText("Caf\u{FFFD} cr\u{FFFD}me", forMessage: "m-damaged")
        let queue = BodyDamageRepairQueue(defaults: defaults)
        queue.enqueue(["m-damaged"])
        apiClient.setHistoryResponsesByPageToken([(pageToken: nil, response: makeDeletionOnlySlice())])
        apiClient.getMessageResponses["m-damaged"] = GmailMessageBuilder()
            .withId("m-damaged")
            .withThreadId("t-m-damaged")
            .withLabels(["INBOX"])
            .withFrom("alice@example.com", name: "Alice Smith")
            .withTo([Self.myEmail])
            .withSubject("Menu")
            .withInternalDate(Date(timeIntervalSince1970: 1_700_000_000))
            .withBodyText("Café crème")
            .build()

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertEqual(apiClient.getMessageCalledIds, ["m-damaged"])
        let bodyText = try await storedBodyText(ofMessage: "m-damaged")
        let isDamaged = bodyText.map { $0.contains(BodyDamage.replacementCharacter) || $0.contains(BodyDamage.escape) }
        XCTAssertEqual(isDamaged, false, "The row was rewritten: \(String(describing: bodyText))")
        XCTAssertTrue(bodyText?.contains("Café crème") == true)
        XCTAssertEqual(queue.count, 0, "A rewritten row leaves the queue")
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "2000", "The run saved and advanced as before")
        let ledgerRows = try await abandonedRowCount()
        XCTAssertEqual(ledgerRows, 0, "The repair writes nothing to the failure ledger")
    }

    /// A queued message that is no longer stored is not created: the repair is update-only,
    /// and the mailbox starts at sign-in.
    ///
    /// Revert-check: the `createsMissingMessages` guard in `MessagePersister.persist`
    /// (dropped, the message is created).
    @MainActor
    func testRun_queuedMessageNoLongerStored_isNotCreated() async throws {
        let queue = BodyDamageRepairQueue(defaults: defaults)
        queue.enqueue(["m-deleted"])
        apiClient.setHistoryResponsesByPageToken([(pageToken: nil, response: makeDeletionOnlySlice())])
        apiClient.getMessageResponses["m-deleted"] = makeFullMessage(id: "m-deleted")

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertEqual(apiClient.getMessageCalledIds, ["m-deleted"], "Positive control: it was fetched")
        let bodyText = try await storedBodyText(ofMessage: "m-deleted")
        XCTAssertNil(bodyText)
        let stored = try await storedMessageExists("m-deleted")
        XCTAssertFalse(stored, "An update-only refetch never creates a row")
        XCTAssertEqual(queue.count, 0, "It leaves the queue")
    }

    /// An app refresh leaves the queue alone, as it leaves the abandoned drain.
    ///
    /// Revert-check: the `allowsDeferrableWork` term of Phase 2c (dropped, the refresh fetches).
    @MainActor
    func testAppRefresh_leavesTheDamagedBodyQueueAlone() async throws {
        try await seedStoredMessage(id: "m-damaged", internalDate: Date(timeIntervalSince1970: 1_700_000_000), isFromMe: false)
        let queue = BodyDamageRepairQueue(defaults: defaults)
        queue.enqueue(["m-damaged"])
        apiClient.setHistoryResponsesByPageToken([(pageToken: nil, response: makeDeletionOnlySlice())])
        apiClient.getMessageResponses["m-damaged"] = makeFullMessage(id: "m-damaged")

        _ = try await makeOrchestrator().performSync(
            allowsDeferrableWork: false,
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertEqual(apiClient.getMessageCalledIds, [])
        XCTAssertEqual(queue.next(limit: 10), ["m-damaged"])
    }

    /// A transient refetch failure (here a timeout) spends none of the entry's attempts and
    /// moves it behind the others: the queue hands out its first entries every run, so three
    /// minutes of 5xx would otherwise drop them for good behind a latched scan
    /// (gap-mime-decoding-i18n#5's review). The run takes ten: the timed-out first entry ends
    /// behind the eleventh, which this run did not reach.
    ///
    /// Revert-check: add `result.transientlyFailedIds` back to `failedIds` in
    /// `repairDamagedBodies`' outcome (the entry spends an attempt and keeps its place).
    @MainActor
    func testRun_transientRepairFailure_spendsNoAttempt_andMovesTheEntryBehindTheOthers() async throws {
        let gone = (0..<9).map { "m-gone-\($0)" }
        let queue = BodyDamageRepairQueue(defaults: defaults)
        queue.enqueue(["m-timeout"] + gone + ["m-next"])
        apiClient.setHistoryResponsesByPageToken([(pageToken: nil, response: makeDeletionOnlySlice())])
        apiClient.getMessageErrors["m-timeout"] = APIError.timeout
        for id in gone {
            apiClient.getMessageErrors[id] = APIError.notFound(id)
        }

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertEqual(Set(apiClient.getMessageCalledIds), Set(["m-timeout"] + gone), "Positive control: ten were fetched")
        XCTAssertEqual(queue.storedEntries().map(\.id), ["m-next", "m-timeout"])
        XCTAssertEqual(queue.storedEntries().map(\.failedAttempts), [0, 0])
        XCTAssertNotNil(queue.storedEntries().last?.notBefore, "The timed-out entry waits")
    }

    /// An entry whose refetch fails transiently on every run is not fetched again before its wait
    /// has passed: before the wait, the only queued entry timed out on three runs in a row and was
    /// fetched by each, which is about a GET a minute in the foreground for good, ahead of each
    /// run's final save (gap-mime-decoding-i18n#5's second review). The wait is the abandoned
    /// drain's, 15 minutes at first; `BodyDamageRepairQueueTests` pins it ending and growing.
    ///
    /// Revert-check: dropping the `waitHasPassed` term from `BodyDamageRepairQueue.next` fails
    /// this (the second run fetches it again).
    @MainActor
    func testRun_entryThatTimesOutOnEveryRun_isNotFetchedAgainBeforeItsWait() async throws {
        let queue = BodyDamageRepairQueue(defaults: defaults)
        queue.enqueue(["m-timeout"])
        apiClient.getMessageErrors["m-timeout"] = APIError.timeout

        for _ in 0..<2 {
            apiClient.setHistoryResponsesByPageToken([(pageToken: nil, response: makeDeletionOnlySlice())])
            _ = try await makeOrchestrator().performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )
        }

        XCTAssertEqual(apiClient.getMessageCalledIds, ["m-timeout"], "Fetched by the first run alone")
        XCTAssertEqual(queue.storedEntries().map(\.id), ["m-timeout"], "Still queued")
        XCTAssertEqual(queue.storedEntries().first?.failedAttempts, 0)
        let notBefore = try XCTUnwrap(queue.storedEntries().first?.notBefore)
        XCTAssertGreaterThan(notBefore.timeIntervalSinceNow, 10 * 60, "It waits about 15 minutes")
    }

    /// A repair GET refused for a rate limit is the run's rate-limit evidence, as a refused
    /// slice GET is, so a run in which Gmail limited the app does not end the engine's wait
    /// (`SyncRateLimitBackoff`); the entry spends no attempt.
    ///
    /// Revert-check: drop `bodyDamageOutcome.rateLimitedIds.isEmpty` from the result's
    /// `rateLimitEvidence` in `IncrementalSyncOrchestrator` (the run reports `.unlimited`).
    @MainActor
    func testRun_rateLimitedRepair_reportsItsFetchesEndedRateLimited() async throws {
        let queue = BodyDamageRepairQueue(defaults: defaults)
        queue.enqueue(["m-limited"])
        apiClient.setHistoryResponsesByPageToken([(pageToken: nil, response: makeDeletionOnlySlice())])
        apiClient.getMessageErrors["m-limited"] = APIError.rateLimited(retryAfter: nil)

        let result = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertEqual(apiClient.getMessageCalledIds, ["m-limited"], "Positive control: the repair asked")
        XCTAssertEqual(result.rateLimitEvidence, .limited)
        XCTAssertEqual(queue.storedEntries().map(\.id), ["m-limited"])
        XCTAssertEqual(queue.storedEntries().first?.failedAttempts, 0)
    }

    /// A queued message a live pending action still has to change in Gmail waits, queued:
    /// the refetch would write Gmail's state from before the action, and the update path keeps
    /// the local state only while the row's 30-minute marker is fresh. Here a mark read whose
    /// marker lapsed two hours ago, and a conversation archive that names its message in its
    /// payload; a queued message no action names is fetched as before.
    ///
    /// Revert-check: drop `.union(waitingOnActions)` from `repairDamagedBodies`' `excluding:`
    /// in `IncrementalSyncOrchestrator` (both are fetched: the read row comes back unread and
    /// the archived one back in the inbox).
    @MainActor
    func testRun_queuedMessagesALiveActionNames_waitQueued() async throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try await seedRepairRow(id: "m-read", date: date, inbox: true, unread: false)
        try await setLocalModifiedAt(Date().addingTimeInterval(-2 * 3_600), forMessage: "m-read")
        try await seedRepairRow(id: "m-archived", date: date, inbox: false, unread: false)
        try await seedRepairRow(id: "m-free", date: date, inbox: true, unread: false)
        let context = coreDataStack.newBackgroundContext()
        await context.perform {
            _ = PendingActionBuilder().markAsRead().forMessage("m-read").pending().build(in: context)
        }
        try await coreDataStack.saveAsync(context: context)
        try await seedConversationArchive(naming: ["m-archived"])
        let queue = BodyDamageRepairQueue(defaults: defaults)
        queue.enqueue(["m-read", "m-archived", "m-free"])
        apiClient.setHistoryResponsesByPageToken([(pageToken: nil, response: makeDeletionOnlySlice())])
        for id in ["m-read", "m-archived", "m-free"] {
            apiClient.getMessageResponses[id] = makeRefetchedMessage(id: id, labels: ["INBOX", "UNREAD"])
        }

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertEqual(apiClient.getMessageCalledIds, ["m-free"], "Positive control: a message no action names is fetched")
        let read = try await fetchRepairRowState(id: "m-read")
        XCTAssertEqual(read?.unread, false, "The queued mark read keeps the row read")
        let archived = try await fetchRepairRowState(id: "m-archived")
        XCTAssertEqual(archived?.inbox, false, "The queued archive keeps the row out of the inbox")
        XCTAssertEqual(queue.storedEntries(), [
            .init(id: "m-read", failedAttempts: 0),
            .init(id: "m-archived", failedAttempts: 0)
        ], "They wait, queued, with no attempt spent")
    }

    /// A queued star waits too: a star changes neither INBOX nor UNREAD, so label
    /// reconciliation's read of the live actions leaves it out, but the refetch writes every
    /// label, and would take off the STARRED label Gmail has not had yet.
    ///
    /// Revert-check: read `PendingActionTargets.liveTargetMessageIDs` in place of
    /// `everyLiveTargetMessageID` in `repairDamagedBodies` (the row is fetched).
    @MainActor
    func testRun_queuedMessageWithAPendingStar_waitsQueued() async throws {
        try await seedRepairRow(id: "m-starred", date: Date(timeIntervalSince1970: 1_700_000_000), inbox: true, unread: false)
        try await addLabel("STARRED", toMessage: "m-starred")
        let context = coreDataStack.newBackgroundContext()
        await context.perform {
            _ = PendingActionBuilder()
                .withActionType(PendingAction.ActionType.star.rawValue)
                .forMessage("m-starred")
                .pending()
                .build(in: context)
        }
        try await coreDataStack.saveAsync(context: context)
        let queue = BodyDamageRepairQueue(defaults: defaults)
        queue.enqueue(["m-starred"])
        apiClient.setHistoryResponsesByPageToken([(pageToken: nil, response: makeDeletionOnlySlice())])
        apiClient.getMessageResponses["m-starred"] = makeRefetchedMessage(id: "m-starred", labels: ["INBOX"])

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertEqual(apiClient.getMessageCalledIds, [])
        let labels = try await storedLabelIDs(ofMessage: "m-starred")
        XCTAssertTrue(labels.contains("STARRED"), "The queued star stays: \(labels.sorted())")
        XCTAssertEqual(queue.storedEntries(), [.init(id: "m-starred", failedAttempts: 0)])
    }

    /// The queue is settled only once the run has saved: a run whose save fails leaves it as
    /// it was, so a later run fetches the same rows again. The code was right; nothing pinned
    /// it (gap-mime-decoding-i18n#5's review).
    ///
    /// Revert-check: settle the queue at the end of `repairDamagedBodies`, before the run's
    /// save, in place of the `postSaveWrites` closure (the entry leaves though its rewrite died).
    @MainActor
    func testFailedSave_leavesTheDamagedBodyQueueAsItWas() async throws {
        try await seedStoredMessage(id: "m-damaged", internalDate: Date(timeIntervalSince1970: 1_700_000_000), isFromMe: false)
        try await setBodyText("Caf\u{FFFD} cr\u{FFFD}me", forMessage: "m-damaged")
        let queue = BodyDamageRepairQueue(defaults: defaults)
        queue.enqueue(["m-damaged"])
        apiClient.setHistoryResponsesByPageToken([(pageToken: nil, response: makeDeletionOnlySlice())])
        apiClient.getMessageResponses["m-damaged"] = makeRefetchedMessage(id: "m-damaged", labels: ["INBOX"])
        let failingContext = makeFailingSaveContext()

        do {
            _ = try await makeOrchestrator(makeSyncContext: { failingContext }).performSync(
                progressHandler: { _, _ in },
                initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
            )
            XCTFail("A failed save must abort the run")
        } catch {
            // Expected: the scripted save failure surfaces as a thrown error.
        }

        XCTAssertEqual(apiClient.getMessageCalledIds, ["m-damaged"], "Positive control: the repair fetched it")
        XCTAssertEqual(queue.storedEntries(), [.init(id: "m-damaged", failedAttempts: 0)])
        let bodyText = try await storedBodyText(ofMessage: "m-damaged")
        XCTAssertEqual(bodyText, "Caf\u{FFFD} cr\u{FFFD}me", "The rewrite died with the save")
    }

    /// The repair waits for a terminal slice, as the history-recovery repair does: a slice
    /// still catching up commits its own mail first, and the queue is left as it was.
    ///
    /// Revert-check: drop `historyResult.nextPageToken == nil` from Phase 2c's gate in
    /// `IncrementalSyncOrchestrator` (the queued message is fetched).
    @MainActor
    func testTruncatedHistorySlice_leavesTheDamagedBodyQueueAlone() async throws {
        try await seedStoredMessage(id: "m-damaged", internalDate: Date(timeIntervalSince1970: 1_700_000_000), isFromMe: false)
        let queue = BodyDamageRepairQueue(defaults: defaults)
        queue.enqueue(["m-damaged"])
        apiClient.setHistoryResponsesByPageToken([
            (pageToken: nil, response: HistoryResponse(history: nil, nextPageToken: "p-next", historyId: "2000"))
        ])
        apiClient.getMessageResponses["m-damaged"] = makeFullMessage(id: "m-damaged")

        _ = try await makeOrchestrator().performSync(
            historyPageLimit: 1,
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertFalse(apiClient.getMessageCalledIds.contains("m-damaged"))
        XCTAssertEqual(queue.storedEntries(), [.init(id: "m-damaged", failedAttempts: 0)])
    }

    /// Nor does it run on a slice that will retry a failed fetch, whose cursor is held.
    ///
    /// Revert-check: drop `!fetchResult.hasFailures` from Phase 2c's gate in
    /// `IncrementalSyncOrchestrator` (the queued message is fetched).
    @MainActor
    func testSliceWithAFailedFetch_leavesTheDamagedBodyQueueAlone() async throws {
        try await seedStoredMessage(id: "m-damaged", internalDate: Date(timeIntervalSince1970: 1_700_000_000), isFromMe: false)
        let queue = BodyDamageRepairQueue(defaults: defaults)
        queue.enqueue(["m-damaged"])
        apiClient.setHistoryResponsesByPageToken(makeSinglePageHistory(messageId: "m-stuck"))
        apiClient.getMessageErrors["m-stuck"] = APIError.timeout
        apiClient.getMessageResponses["m-damaged"] = makeFullMessage(id: "m-damaged")

        _ = try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("Account has a cursor; initial fallback must not run") }
        )

        XCTAssertTrue(apiClient.getMessageCalledIds.contains("m-stuck"), "Positive control: the slice's fetch failed")
        XCTAssertFalse(apiClient.getMessageCalledIds.contains("m-damaged"))
        XCTAssertEqual(queue.storedEntries(), [.init(id: "m-damaged", failedAttempts: 0)])
    }

    /// A stored message as Gmail serves it again, its body read right this time.
    private func makeRefetchedMessage(id: String, labels: [String]) -> GmailMessage {
        GmailMessageBuilder()
            .withId(id)
            .withThreadId("t-\(id)")
            .withLabels(labels)
            .withFrom("alice@example.com", name: "Alice Smith")
            .withTo([Self.myEmail])
            .withSubject("Menu")
            .withInternalDate(Date(timeIntervalSince1970: 1_700_000_000))
            .withBodyText("Café crème")
            .build()
    }

    private func setLocalModifiedAt(_ date: Date, forMessage id: String) async throws {
        let context = coreDataStack.newBackgroundContext()
        try await context.perform {
            let request = Message.fetchRequest()
            request.predicate = MessagePredicates.id(id)
            let message = try XCTUnwrap(context.fetch(request).first)
            message.localModifiedAt = date
            try context.save()
        }
    }

    private func addLabel(_ labelID: String, toMessage id: String) async throws {
        let context = coreDataStack.newBackgroundContext()
        try await context.perform {
            let request = Message.fetchRequest()
            request.predicate = MessagePredicates.id(id)
            let message = try XCTUnwrap(context.fetch(request).first)
            let labels = Label.fetchRequest()
            labels.predicate = NSPredicate(format: "id == %@", labelID)
            let label = try context.fetch(labels).first ?? {
                let label = context.insertTestObject(Label.self)
                label.id = labelID
                label.name = labelID
                return label
            }()
            message.addToLabels(label)
            try context.save()
        }
    }

    /// Every label the row holds: its system labels' flags (model 10, `SystemLabel`) and its
    /// user labels.
    private func storedLabelIDs(ofMessage id: String) async throws -> Set<String> {
        let context = coreDataStack.newBackgroundContext()
        return try await context.perform {
            let request = Message.fetchRequest()
            request.predicate = MessagePredicates.id(id)
            let message = try XCTUnwrap(context.fetch(request).first)
            return message.storedLabelIDs
        }
    }

    private func setBodyText(_ text: String, forMessage id: String) async throws {
        let context = coreDataStack.newBackgroundContext()
        try await context.perform {
            let request = Message.fetchRequest()
            request.predicate = MessagePredicates.id(id)
            let message = try XCTUnwrap(context.fetch(request).first)
            message.bodyText = text
            try context.save()
        }
    }

    private func storedBodyText(ofMessage id: String) async throws -> String? {
        let context = coreDataStack.newBackgroundContext()
        return try await context.perform {
            let request = Message.fetchRequest()
            request.predicate = MessagePredicates.id(id)
            return try context.fetch(request).first?.bodyText
        }
    }

    private func storedMessageExists(_ id: String) async throws -> Bool {
        let context = coreDataStack.newBackgroundContext()
        return try await context.perform {
            let request = Message.fetchRequest()
            request.predicate = MessagePredicates.id(id)
            return try context.count(for: request) > 0
        }
    }

    private func abandonedRowCount() async throws -> Int {
        let context = coreDataStack.newBackgroundContext()
        return try await context.perform {
            try context.count(for: AbandonedSyncMessage.fetchRequest())
        }
    }

    // MARK: - Fixture

    /// Moves a held recovery's listing start back past `SyncConfig.pagedSyncResumeMaxAge`,
    /// so the next attempt lists its frozen window again from the first page instead of
    /// retrying the ledger alone.
    private func ageHeldRecoveryListing() async throws {
        let context = coreDataStack.newBackgroundContext()
        let held = try await SyncWindowCheckpointStore.historyRecovery.load(accountEmail: Self.myEmail, in: context)
        let window = try XCTUnwrap(held, "Positive control: the recovery was held")
        let progress = try XCTUnwrap(window.progress, "Positive control: its listing ended")
        try await SyncWindowCheckpointStore.historyRecovery.stageFreeze(
            windowStart: window.windowStart,
            progress: .heldCompletion(
                watermarkHistoryId: progress.watermarkHistoryId,
                listingStartedAt: Date().timeIntervalSince1970 - SyncConfig.pagedSyncResumeMaxAge - 3600
            ),
            accountEmail: Self.myEmail,
            in: context
        )
        try await coreDataStack.saveAsync(context: context)
    }

    private func storedMessageCount(ids: [String]) async throws -> Int {
        let context = coreDataStack.newBackgroundContext()
        return try await context.perform {
            let request = NSFetchRequest<Message>(entityName: "Message")
            request.predicate = NSPredicate(format: "id IN %@", ids)
            return try context.count(for: request)
        }
    }

    private func seedStoredMessage(id: String, internalDate: Date, isFromMe: Bool) async throws {
        let context = coreDataStack.newBackgroundContext()
        await context.perform {
            let builder = MessageBuilder()
                .withId(id)
                .withDate(internalDate)
            _ = (isFromMe ? builder.fromMe() : builder).build(in: context)
        }
        try await coreDataStack.saveAsync(context: context)
    }

    private func seedAccount() async throws {
        let context = coreDataStack.newBackgroundContext()
        await context.perform {
            _ = AccountBuilder()
                .withEmail(Self.myEmail)
                .withHistoryId(Self.startingHistoryId)
                .build(in: context)
        }
        try await coreDataStack.saveAsync(context: context)
    }

    private func setAccountHistoryId(_ historyId: String?) async throws {
        let context = coreDataStack.newBackgroundContext()
        try await context.perform {
            let request = Account.fetchRequest()
            request.fetchLimit = 1
            guard let account = try context.fetch(request).first else {
                throw NSError(
                    domain: "IncrementalSyncCursorTests",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Missing test account"]
                )
            }
            account.historyId = historyId
        }
        try await coreDataStack.saveAsync(context: context)
    }

    private func fetchAccountAliases() async throws -> [String] {
        let context = coreDataStack.newBackgroundContext()
        return try await context.perform {
            let request = Account.fetchRequest()
            request.fetchLimit = 1
            return try context.fetch(request).first?.aliasesArray ?? []
        }
    }

    @MainActor
    private func makeOrchestrator(
        conversationCreationError: Error? = nil,
        historyPageLimit: Int = SyncConfig.maxHistoryPagesPerForegroundSlice,
        authenticatedAccountEmail: (() -> String?)? = nil,
        messageProcessor: MessageProcessor = MessageProcessor(),
        saveHTML: @escaping (String, String) -> HTMLSaveResult = { _, messageId in
            .savedWithoutWriting(messageId: messageId)
        },
        makeSyncContext: (() -> NSManagedObjectContext)? = nil,
        fetcherClock: FakeSyncClock = FakeSyncClock()
    ) -> IncrementalSyncOrchestrator {
        let conversationManager: ConversationManager
        if let conversationCreationError {
            conversationManager = ConversationManager(
                findOrCreateConversationHandler: { _, _, _, _, _, _ in
                    throw conversationCreationError
                },
                currentUserEmail: { Self.myEmail }
            )
        } else {
            conversationManager = ConversationManager(
                currentUserEmail: { Self.myEmail }
            )
        }
        let messagePersister = MessagePersister(
            coreDataStack: coreDataStack,
            messageProcessor: messageProcessor,
            saveHTML: saveHTML,
            conversationManager: conversationManager
        )
        let messageFetcher = MessageFetcher(apiClient: apiClient, clock: fetcherClock)
        return IncrementalSyncOrchestrator(
            messageFetcher: messageFetcher,
            messagePersister: messagePersister,
            historyProcessor: HistoryProcessor(coreDataStack: coreDataStack),
            conversationManager: conversationManager,
            dataCleanupService: DataCleanupService(
                coreDataStack: coreDataStack,
                conversationManager: conversationManager,
                migrationFlags: InMemoryMigrationFlagStore(),
                identityAliasProvider: { _ in [normalizedEmail(Self.myEmail)] },
                maintenanceScheduleDefaults: defaults
            ),
            reconciliation: SyncReconciliation(
                messageFetcher: messageFetcher,
                failureTracker: failureTracker,
                defaults: defaults,
                serverTime: serverTime
            ),
            coreDataStack: coreDataStack,
            failureTracker: failureTracker,
            aliasRefreshPolicy: SendAsAliasRefreshPolicy(userDefaults: defaults),
            defaults: defaults,
            serverTime: serverTime,
            historyPageLimit: historyPageLimit,
            authenticatedAccountEmail: authenticatedAccountEmail,
            makeSyncContext: makeSyncContext,
            clock: strikeClock
        )
    }

    /// A save-scripted sync context attached to the test store, so a full
    /// orchestrator run stages real work and then fails at `context.save()`.
    private func makeFailingSaveContext() -> ScriptedSaveContext {
        let context = ScriptedSaveContext(
            error: NSError(domain: NSCocoaErrorDomain, code: NSManagedObjectContextLockingError)
        )
        context.persistentStoreCoordinator = testStack.persistentContainer.persistentStoreCoordinator
        context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        return context
    }

    /// Minimal message stub as it appears inside a history record (id + labels
    /// are all the collection phase reads).
    private func makeHistoryStub(id: String) -> GmailMessage {
        GmailMessage(
            id: id,
            threadId: "t-\(id)",
            labelIds: ["INBOX"],
            snippet: nil,
            historyId: nil,
            internalDate: nil,
            payload: nil,
            sizeEstimate: nil
        )
    }

    /// Full message for the fetch phase so the persister can store it.
    private func makeFullMessage(id: String) -> GmailMessage {
        GmailMessageBuilder()
            .withId(id)
            .withThreadId("t-\(id)")
            .withLabels(["INBOX"])
            .withFrom("alice@example.com", name: "Alice Smith")
            .withTo([Self.myEmail])
            .withSubject("Subject \(id)")
            .withSnippet("Snippet \(id)")
            .build()
    }

    /// Forces the persister to make an account-scoped attachment API request
    /// after the abandoned ID itself was fetched successfully.
    private func makeLargeBodyMessage(id: String) -> GmailMessage {
        GmailMessage(
            id: id,
            threadId: "t-\(id)",
            labelIds: ["INBOX"],
            snippet: "Snippet \(id)",
            historyId: nil,
            internalDate: "1700000000000",
            payload: MessagePart(
                partId: "",
                mimeType: "text/plain",
                filename: nil,
                headers: [
                    MessageHeader(name: "From", value: "Alice Smith <alice@example.com>"),
                    MessageHeader(name: "To", value: Self.myEmail),
                    MessageHeader(name: "Subject", value: "Subject \(id)"),
                    MessageHeader(name: "Content-Type", value: "text/plain; charset=UTF-8"),
                ],
                body: MessageBody(size: 30_000, data: nil, attachmentId: "att-\(id)"),
                parts: nil
            ),
            sizeEstimate: 30_000
        )
    }

    /// A complete history chain whose last page is terminal.
    private func makeHistoryPages(pageCount: Int) -> [(pageToken: String?, response: HistoryResponse)] {
        (0..<pageCount).map { index in
            let requestPageToken: String? = index == 0 ? nil : "p\(index)"
            let record = HistoryRecord(
                id: "\(3000 + index)",
                messages: nil,
                messagesAdded: [HistoryMessageAdded(message: makeHistoryStub(id: "m\(index)"))],
                messagesDeleted: nil,
                labelsAdded: nil,
                labelsRemoved: nil
            )
            let response = HistoryResponse(
                history: [record],
                nextPageToken: index == pageCount - 1 ? nil : "p\(index + 1)",
                historyId: "\(4000 + index)"
            )
            return (pageToken: requestPageToken, response: response)
        }
    }

    private func makeDeletionHistoryResponse(
        nextPageToken: String?,
        historyId: String
    ) -> HistoryResponse {
        HistoryResponse(
            history: [
                HistoryRecord(
                    id: "5000",
                    messages: nil,
                    messagesAdded: nil,
                    messagesDeleted: [
                        HistoryMessageDeleted(
                            message: MessageListItem(
                                id: "m-unknown",
                                threadId: "t-unknown"
                            )
                        )
                    ],
                    labelsAdded: nil,
                    labelsRemoved: nil
                )
            ],
            nextPageToken: nextPageToken,
            historyId: historyId
        )
    }

    private func fetchAccountHistoryId() async -> String? {
        let context = coreDataStack.newBackgroundContext()
        return await context.perform {
            let request = Account.fetchRequest()
            request.fetchLimit = 1
            request.includesPendingChanges = false
            return (try? context.fetch(request).first)?.historyId
        }
    }

    private func fetchHistoryCheckpoint() async throws -> ForegroundHistoryCheckpoint? {
        try await ForegroundHistoryCheckpointStore().loadCompatible(
            accountEmail: Self.myEmail,
            startHistoryId: await fetchAccountHistoryId() ?? Self.startingHistoryId,
            in: coreDataStack.newBackgroundContext()
        )
    }

    private func seedHistoryCheckpoint(pageToken: String) async throws {
        let context = coreDataStack.newBackgroundContext()
        try await ForegroundHistoryCheckpointStore().stageProgress(
            accountEmail: Self.myEmail,
            startHistoryId: Self.startingHistoryId,
            pageToken: pageToken,
            in: context
        )
        try await coreDataStack.saveAsync(context: context)
    }

    private func seedFailureCounter(_ count: Int, lastStrikeAt: Date? = nil) async throws {
        let context = coreDataStack.newBackgroundContext()
        try await SyncFailureCounterCheckpointStore().stage(
            consecutiveFailureCount: count,
            lastStrikeAt: lastStrikeAt,
            accountEmail: Self.myEmail,
            in: context
        )
        try await coreDataStack.saveAsync(context: context)
    }

    /// The committed counter row as the store reads it, strike time included.
    private func fetchFailureStrikes() async throws -> SyncFailureStrikes? {
        let context = coreDataStack.newBackgroundContext()
        let checkpoint = try await SyncFailureCounterCheckpointStore().load(
            accountEmail: Self.myEmail,
            in: context
        )
        context.performAndWait { context.rollback() }
        return checkpoint.strikes
    }

    private func fetchFailureCounter() async throws -> Int? {
        struct Payload: Decodable {
            let version: Int
            let consecutiveFailureCount: Int
        }

        let context = coreDataStack.newBackgroundContext()
        return try await context.perform {
            let request = SyncCheckpoint.fetchRequest()
            request.predicate = NSPredicate(
                format: "kind == %@",
                SyncFailureCounterCheckpoint.kind
            )
            guard let row = try context.fetch(request).first,
                  let json = row.pendingMessageIdsJSON,
                  let data = json.data(using: .utf8) else {
                return nil
            }
            let payload = try JSONDecoder().decode(Payload.self, from: data)
            guard payload.version == 1 else { return nil }
            return payload.consecutiveFailureCount
        }
    }

    /// One history page adding each of `messageIds`, in order, with latestHistoryId "2000".
    private func makeSinglePageHistory(messageIds: [String]) -> [(pageToken: String?, response: HistoryResponse)] {
        [
            (
                pageToken: nil,
                response: HistoryResponse(
                    history: [
                        HistoryRecord(
                            id: "5000",
                            messages: nil,
                            messagesAdded: messageIds.map { HistoryMessageAdded(message: makeHistoryStub(id: $0)) },
                            messagesDeleted: nil,
                            labelsAdded: nil,
                            labelsRemoved: nil
                        )
                    ],
                    nextPageToken: nil,
                    historyId: "2000"
                )
            )
        ]
    }

    /// One history page delivering a single new message and latestHistoryId "2000".
    private func makeSinglePageHistory(messageId: String) -> [(pageToken: String?, response: HistoryResponse)] {
        [
            (
                pageToken: nil,
                response: HistoryResponse(
                    history: [
                        HistoryRecord(
                            id: "5000",
                            messages: nil,
                            messagesAdded: [HistoryMessageAdded(message: makeHistoryStub(id: messageId))],
                            messagesDeleted: nil,
                            labelsAdded: nil,
                            labelsRemoved: nil
                        )
                    ],
                    nextPageToken: nil,
                    historyId: "2000"
                )
            )
        ]
    }

    /// Thread-safe latch settable from a @Sendable save callback running on a
    /// Core Data context queue.
    private final class LockedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var _value = false

        var value: Bool {
            lock.lock()
            defer { lock.unlock() }
            return _value
        }

        func set() {
            lock.lock()
            defer { lock.unlock() }
            _value = true
        }
    }

    private struct LedgerRow {
        let gmailMessageId: String?
        let state: String?
        let failureClass: String?
        let sourceHistoryId: String?
        let retryCount: Int16
        let nextRetryAt: Date?
    }

    private func seedLedgerRow(
        id: String,
        state: AbandonedSyncMessage.State,
        retryCount: Int16 = 0,
        nextRetryAt: Date? = nil
    ) async throws {
        let context = coreDataStack.newBackgroundContext()
        try await context.perform {
            let record = AbandonedSyncMessage(context: context)
            record.setValue(UUID(), forKey: "id")
            record.setValue(id, forKey: "gmailMessageId")
            record.setValue(Date(timeIntervalSinceNow: -3600), forKey: "abandonedAt")
            record.setValue(retryCount, forKey: "retryCount")
            record.setValue(state.rawValue, forKey: "state")
            record.setValue(nextRetryAt, forKey: "nextRetryAt")
            try context.save()
        }
    }

    private func fetchLedgerRows() async -> [LedgerRow] {
        let context = coreDataStack.newBackgroundContext()
        return await context.perform {
            let request = NSFetchRequest<NSManagedObject>(entityName: "AbandonedSyncMessage")
            request.includesPendingChanges = false
            let records = (try? context.fetch(request)) ?? []
            return records.map {
                LedgerRow(
                    gmailMessageId: $0.value(forKey: "gmailMessageId") as? String,
                    state: $0.value(forKey: "state") as? String,
                    failureClass: $0.value(forKey: "failureClass") as? String,
                    sourceHistoryId: $0.value(forKey: "sourceHistoryId") as? String,
                    retryCount: $0.value(forKey: "retryCount") as? Int16 ?? -1,
                    nextRetryAt: $0.value(forKey: "nextRetryAt") as? Date
                )
            }
        }
    }

    /// The missed-message IDs kept for a later sync, oldest first.
    private func deferredMissedIds() -> [String]? {
        guard let data = defaults.data(forKey: SyncConfig.deferredMissedMessageIdsKey) else { return nil }
        return try? JSONDecoder()
            .decode([SyncReconciliation.DeferredMissedMessage].self, from: data)
            .map(\.id)
    }

    private func messageExists(id: String) async -> Bool {
        let context = coreDataStack.newBackgroundContext()
        return await context.perform {
            let request = Message.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", id)
            request.includesPendingChanges = false
            return ((try? context.count(for: request)) ?? 0) > 0
        }
    }
}

/// Makes each sync context as production does (`CoreDataStack.newBackgroundContext()`)
/// and records the saves of the contexts made after recording starts.
///
/// `@unchecked Sendable`: `lock` guards `isRecording`, `recordedContexts` and
/// `madeWhileRecording`, and each `Saves` its own entries; a context's save
/// notification arrives on that context's queue.
private final class SyncContextRecorder: @unchecked Sendable {
    final class Saves: @unchecked Sendable {
        fileprivate let lock = NSLock()
        fileprivate var entries: [String] = []

        var count: Int { lock.withLock { entries.count } }
        var summaries: String { lock.withLock { entries.joined(separator: "; ") } }
    }

    private let coreDataStack: CoreDataStack
    private let lock = NSLock()
    private var isRecording = false
    private var recordedContexts: [NSManagedObjectContext] = []
    private var madeWhileRecording = 0
    private var observer: NSObjectProtocol?

    init(coreDataStack: CoreDataStack) {
        self.coreDataStack = coreDataStack
    }

    var madeSinceRecordingStarted: Int { lock.withLock { madeWhileRecording } }

    func make() -> NSManagedObjectContext {
        let context = coreDataStack.newBackgroundContext()
        lock.withLock {
            if isRecording {
                recordedContexts.append(context)
                madeWhileRecording += 1
            }
        }
        return context
    }

    func startRecordingSaves() -> Saves {
        let saves = Saves()
        lock.withLock { isRecording = true }
        observer = NotificationCenter.default.addObserver(
            forName: .NSManagedObjectContextDidSave,
            object: nil,
            queue: nil
        ) { [weak self] note in
            guard let self, let context = note.object as? NSManagedObjectContext else { return }
            let isSyncContext = self.lock.withLock {
                self.recordedContexts.contains { $0 === context }
            }
            guard isSyncContext else { return }
            let changed = [NSInsertedObjectsKey, NSUpdatedObjectsKey, NSDeletedObjectsKey]
                .flatMap { key in
                    ((note.userInfo?[key] as? Set<NSManagedObject>) ?? []).map {
                        "\(key):\($0.entity.name ?? "?")"
                    }
                }
            saves.lock.withLock { saves.entries.append(changed.sorted().joined(separator: ",")) }
        }
        return saves
    }

    func stopRecordingSaves() {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
        observer = nil
        lock.withLock { isRecording = false }
    }
}

/// A defaults suite that counts the writes and removals of each key.
///
/// `@unchecked Sendable`: `lock` guards `counts`; `UserDefaults` is thread-safe.
private final class KeyWriteRecordingDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]

    func writes(of key: String) -> Int {
        lock.withLock { counts[key, default: 0] }
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        lock.withLock { counts[defaultName, default: 0] += 1 }
        super.set(value, forKey: defaultName)
    }

    override func removeObject(forKey defaultName: String) {
        lock.withLock { counts[defaultName, default: 0] += 1 }
        super.removeObject(forKey: defaultName)
    }
}
