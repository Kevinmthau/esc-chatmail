import XCTest
import CoreData
@testable import esc_chatmail

/// Bounds on a re-initial sync over a long-lived install: the listed window
/// is capped and frozen across attempts, and each saved page is released
/// from the run's single sync context instead of staying resident.
final class InitialSyncScaleBoundTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var testStack: TestCoreDataStack!
    private var coreDataStack: CoreDataStack!
    private var apiClient: MockGmailAPIClient!
    /// `SyncTimeCalculator` reads the install time from the standard
    /// defaults; snapshot and restore it so other suites see their own.
    private var savedInstallTimestamp: Any?

    private static let myEmail = "me@example.com"

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "InitialSyncScaleBoundTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        savedInstallTimestamp = UserDefaults.standard.object(forKey: "installTimestamp")
        testStack = TestCoreDataStack(storeKind: .sqlite)
        coreDataStack = CoreDataStack(persistentContainerForTesting: testStack.persistentContainer)
        apiClient = MockGmailAPIClient()
        await ModificationTracker.shared.reset()
    }

    override func tearDown() async throws {
        await ModificationTracker.shared.reset()
        if let savedInstallTimestamp {
            UserDefaults.standard.set(savedInstallTimestamp, forKey: "installTimestamp")
        } else {
            UserDefaults.standard.removeObject(forKey: "installTimestamp")
        }
        savedInstallTimestamp = nil
        defaults?.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        apiClient = nil
        coreDataStack = nil
        testStack = nil
        try await super.tearDown()
    }

    /// A held attempt freezes its capped window; the retry lists the same
    /// window even though a fresh computation would now differ; the
    /// advancing attempt deletes the frozen row with the cursor.
    ///
    /// Revert-check: remove the `windowCheckpointStore.load` branch from
    /// `InitialSyncOrchestrator.resolveInitialSyncListing` and the second
    /// attempt lists from the new install time instead of the frozen start.
    @MainActor
    func testPerformSync_oldInstall_listsCappedWindowFrozenAcrossAttempts() async throws {
        let now = Date().timeIntervalSince1970
        UserDefaults.standard.set(now - 400 * 86_400, forKey: "installTimestamp")
        configureMailbox(pages: [["m1"]])
        apiClient.getMessageErrors["m1"] = APIError.timeout

        let firstResult = try await makeOrchestrator().performSync { _, _ in }

        XCTAssertTrue(firstResult.hadWarnings, "Positive control: the first attempt is held")
        let firstStart = try XCTUnwrap(listedStart())
        XCTAssertEqual(
            firstStart, now - SyncConfig.initialSyncMaxWindow, accuracy: 5,
            "A 400-day-old install must not re-list more than the capped window"
        )
        let frozen = try await frozenWindowStart()
        XCTAssertEqual(frozen.map { Int($0) }, Int(firstStart), "The held attempt commits its window")

        // A fresh computation would now start an hour ago; the retry must not.
        UserDefaults.standard.set(now - 3600, forKey: "installTimestamp")
        apiClient.getMessageErrors["m1"] = nil
        await ModificationTracker.shared.reset()

        let secondResult = try await makeOrchestrator().performSync { _, _ in }

        XCTAssertFalse(secondResult.hadWarnings)
        XCTAssertEqual(listedStart(), firstStart, "The retry lists the frozen window")
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "history-500")
        let cleared = try await frozenWindowStart()
        XCTAssertNil(cleared, "The advancing save deletes the frozen window")
    }

    /// A kept store can hold deferred ledger rows older than the capped
    /// window; the clean advance deletes every deferred row, so the initial
    /// sync must re-fetch them explicitly before advancing.
    ///
    /// Revert-check: drop `deferredLedgerIds` from the retry set in
    /// `InitialSyncOrchestrator.decideSyncCompletion` and "old-deferred" is
    /// never stored while its row is deleted.
    @MainActor
    func testPerformSync_fetchesDeferredLedgerRowsOutsideTheCappedWindow() async throws {
        UserDefaults.standard.set(Date().timeIntervalSince1970 - 400 * 86_400, forKey: "installTimestamp")
        configureMailbox(pages: [["m1"]])
        apiClient.getMessageResponses["old-deferred"] = GmailMessageBuilder()
            .withId("old-deferred")
            .withThreadId("t-old-deferred")
            .withLabels(["INBOX"])
            .withFrom("old@example.com", name: "Old Sender")
            .withTo([Self.myEmail])
            .build()
        try await seedDeferredLedgerRow(id: "old-deferred")

        let result = try await makeOrchestrator().performSync { _, _ in }

        XCTAssertFalse(result.hadWarnings)
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "history-500")
        let context = coreDataStack.newBackgroundContext()
        let (stored, ledgerRows): (Bool, Int) = await context.perform {
            let messages = Message.fetchRequest()
            messages.predicate = NSPredicate(format: "id == %@", "old-deferred")
            let ledger = NSFetchRequest<NSManagedObject>(entityName: "AbandonedSyncMessage")
            return (
                ((try? context.count(for: messages)) ?? 0) == 1,
                (try? context.count(for: ledger)) ?? -1
            )
        }
        XCTAssertTrue(stored, "The deferred message must be fetched, not just forgotten")
        XCTAssertEqual(ledgerRows, 0)
    }

    /// A deferred ID that the initial listing itself stores must not be
    /// fetched again by the completion retry: a transient failure on that
    /// redundant fetch would hold the run for a message already on disk.
    ///
    /// Revert-check: drop the `resolvedTrackedIds` filter from
    /// `InitialSyncOrchestrator.decideSyncCompletion` and the second full
    /// fetch times out, leaving historyId unset.
    @MainActor
    func testPerformSync_doesNotRefetchADeferredIdItsListingAlreadyStored() async throws {
        UserDefaults.standard.set(Date().timeIntervalSince1970 - 3600, forKey: "installTimestamp")
        configureMailbox(pages: [["m1"]])
        try await seedDeferredLedgerRow(id: "m1")
        let message = try XCTUnwrap(apiClient.getMessageResponses["m1"])
        let fullFetches = FullFetchCounter()
        apiClient.getMessageOperation = { id, format in
            guard format == "full" else { return message }
            guard await fullFetches.increment(id) == 1 else { throw APIError.timeout }
            return message
        }

        let result = try await makeOrchestrator().performSync { _, _ in }

        let fetchCount = await fullFetches.count(for: "m1")
        XCTAssertEqual(fetchCount, 1, "The listing's fetch resolved the deferred ID")
        XCTAssertFalse(result.hadWarnings)
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "history-500")
    }

    /// An unreadable ledger aborts the initial sync before it lists the
    /// window, rather than after re-listing and persisting all of it.
    ///
    /// Revert-check: read `(try? await failureTracker.deferredMessageIds(in: context)) ?? []`
    /// up front in `InitialSyncOrchestrator.performSync` and the listing runs.
    /// HONEST SCOPE: the cursor assertion also holds on that revert, because
    /// `decideSyncCompletion`'s own ledger read throws; only the listing
    /// assertion pins the early abort.
    @MainActor
    func testPerformSync_unreadableDeferredLedger_abortsBeforeListing() async throws {
        UserDefaults.standard.set(Date().timeIntervalSince1970 - 3600, forKey: "installTimestamp")
        configureMailbox(pages: [["m1"]])
        try await seedDeferredLedgerRow(id: "old-deferred")
        let ledgerFailingContext = EntityFetchFailingContext(
            failingEntityName: "AbandonedSyncMessage",
            coordinator: testStack.persistentContainer.persistentStoreCoordinator
        )

        do {
            _ = try await makeOrchestrator(makeSyncContext: { ledgerFailingContext }).performSync { _, _ in }
            XCTFail("An unreadable ledger must abort the initial sync")
        } catch {
            // Expected.
        }

        XCTAssertGreaterThan(ledgerFailingContext.failedFetches, 0, "Positive control: the ledger read failed")
        XCTAssertEqual(apiClient.listMessagesCallCount, 0, "Initial sync must not list after an unreadable ledger")
        let historyId = await fetchAccountHistoryId()
        XCTAssertNil(historyId)
    }

    /// Each page's saved rows are turned back into faults after the page
    /// save, so the run's context holds at most about one page of realized
    /// messages rather than every message of the run.
    ///
    /// Revert-check: remove `SyncContextPageObjectRelease.release` from a
    /// page's save (`SyncRunCommit.saveIntermediate(.pageRollups)`, which the
    /// page completion of `PagedSyncListingAttempt.listRemainingPages` asks
    /// for) and every message of the run stays realized in the context.
    @MainActor
    func testPerformSync_releasesEachSavedPageFromTheSyncContext() async throws {
        UserDefaults.standard.set(Date().timeIntervalSince1970 - 3600, forKey: "installTimestamp")
        let pages = (0..<4).map { page in (0..<5).map { "p\(page)-m\($0)" } }
        configureMailbox(pages: pages)
        let syncContext = coreDataStack.newBackgroundContext()

        let result = try await makeOrchestrator(makeSyncContext: { syncContext }).performSync { _, _ in }

        XCTAssertFalse(result.hadWarnings)
        XCTAssertEqual(result.messagesProcessed, 20, "Positive control: every page persisted")
        let realizedMessages = await syncContext.perform {
            syncContext.registeredObjects.filter { $0 is Message && !$0.isFault }.count
        }
        XCTAssertLessThanOrEqual(
            realizedMessages, 5,
            "The sync context must not keep every saved message of the run realized"
        )
    }

    /// A run killed after its second page resumes at its third: the next
    /// attempt fetches only what it had not saved, and advances to the
    /// watermark the first attempt took before listing, not its own.
    ///
    /// Revert-check: drop the `windowCheckpointStore.stageFreeze` call from
    /// the page completion of `PagedSyncListingAttempt.listRemainingPages`
    /// and the second attempt lists and fetches "m1" and "m2" again.
    /// Revert-check: advance to `profile.historyId` in place of
    /// `cursorHistoryId` in `performSync` and the cursor is "history-900".
    @MainActor
    func testPerformSync_interruptedRun_resumesAtItsNextPageAndAdvancesToTheFirstWatermark() async throws {
        UserDefaults.standard.set(Date().timeIntervalSince1970 - 3600, forKey: "installTimestamp")
        configureMailbox(pages: [["m1"], ["m2"], ["m3"]])
        apiClient.listMessagesErrorsByPageToken["page-3"] = CancellationError()

        do {
            _ = try await makeOrchestrator().performSync { _, _ in }
            XCTFail("Positive control: the first attempt dies before its third page")
        } catch is CancellationError {
            // Expected.
        }

        let progress = try await frozenProgress()
        XCTAssertEqual(progress?.nextPageToken, "page-3", "Each saved page commits the page to list next")
        XCTAssertEqual(progress?.watermarkHistoryId, "history-500")
        let historyAfterKill = await fetchAccountHistoryId()
        XCTAssertNil(historyAfterKill)

        apiClient.profileResponse = GmailProfile(
            emailAddress: Self.myEmail,
            messagesTotal: 3,
            threadsTotal: 3,
            historyId: "history-900"
        )
        let fetchedBefore = apiClient.getMessageCalledIds.count
        let listedBefore = apiClient.listMessagesCallCount
        await ModificationTracker.shared.reset()

        let result = try await makeOrchestrator().performSync { _, _ in }

        XCTAssertFalse(result.hadWarnings)
        XCTAssertEqual(Array(apiClient.getMessageCalledIds.dropFirst(fetchedBefore)), ["m3"])
        XCTAssertEqual(apiClient.listMessagesCallCount - listedBefore, 1, "Only the third page is listed")
        XCTAssertEqual(apiClient.listMessagesLastPageToken, "page-3")
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(
            historyId, "history-500",
            "The history from the first watermark covers what changed on the pages saved before the kill"
        )
        let cleared = try await frozenWindowStart()
        XCTAssertNil(cleared, "The advancing save deletes the window and its progress")
    }

    /// Cancellation after the first 50-ID batch must replay the unfinished page.
    @MainActor
    func testPerformSync_cancelWithinPage_resumesWithoutAdvancingCheckpoint() async throws {
        UserDefaults.standard.set(Date().timeIntervalSince1970 - 3600, forKey: "installTimestamp")
        let middle = (0..<100).map { "middle-\($0)" }
        configureMailbox(pages: [["first"], middle, ["last"]])
        let task = Task { @MainActor in
            try await makeOrchestrator().performSync { _, status in
                if status.contains("51/101") {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }
        do {
            _ = try await task.value
            XCTFail("The run must be cancelled within its second page")
        } catch is CancellationError {
            // Expected after the first batch of the second page.
        }
        let interrupted = try await frozenProgress()
        XCTAssertEqual(interrupted?.nextPageToken, "page-2")
        let before = try await durableMessageIDs()
        XCTAssertTrue(before.contains("first"))
        XCTAssertFalse(before.contains("last"))
        let cursor = await fetchAccountHistoryId()
        XCTAssertNil(cursor)
        let calls = apiClient.listMessagesCallCount
        _ = try await makeOrchestrator().performSync { _, _ in }
        XCTAssertEqual(apiClient.listMessagesCallCount - calls, 2)
        let after = try await durableMessageIDs()
        XCTAssertEqual(Set(after), Set(["first", "last"] + middle))
        let finalCursor = await fetchAccountHistoryId()
        XCTAssertEqual(finalCursor, "history-500")
    }

    /// A failed page save cannot publish its staged next-page token.
    @MainActor
    func testPerformSync_pageSaveFails_replaysPageAndAdvancesCursor() async throws {
        UserDefaults.standard.set(Date().timeIntervalSince1970 - 3600, forKey: "installTimestamp")
        let middle = (0..<100).map { "middle-\($0)" }
        configureMailbox(pages: [["first"], middle, ["last"]])
        let context = PageCheckpointFailingContext(
            coordinator: testStack.persistentContainer.persistentStoreCoordinator
        )
        do {
            _ = try await makeOrchestrator(makeSyncContext: { context }).performSync { _, _ in }
            XCTFail("The second page save must fail")
        } catch {
            // Expected: the save carrying page 3's token was refused.
        }
        XCTAssertEqual(context.failedSaves, 1)
        let interrupted = try await frozenProgress()
        XCTAssertEqual(interrupted?.nextPageToken, "page-2")
        let before = try await durableMessageIDs()
        XCTAssertTrue(before.contains("first"))
        XCTAssertFalse(before.contains("last"))
        let cursor = await fetchAccountHistoryId()
        XCTAssertNil(cursor)
        let calls = apiClient.listMessagesCallCount
        _ = try await makeOrchestrator().performSync { _, _ in }
        XCTAssertEqual(apiClient.listMessagesCallCount - calls, 2)
        let after = try await durableMessageIDs()
        XCTAssertEqual(Set(after), Set(["first", "last"] + middle))
        let finalCursor = await fetchAccountHistoryId()
        XCTAssertEqual(finalCursor, "history-500")
    }

    private func durableMessageIDs() async throws -> [String] {
        let context = coreDataStack.newBackgroundContext()
        return try await context.perform {
            let request = Message.fetchRequest()
            request.includesPendingChanges = false
            return try context.fetch(request).map(\.id)
        }
    }

    /// A fetch failure on page 1, a kill on page 2, and a resumed attempt
    /// whose own page is clean: the cursor must stay unset, because page 1's
    /// failure rode in the progress, and the completion retry fetches it.
    /// The held completion keeps the listing, ended, so the next attempt
    /// lists nothing, fetches the ledger's message alone and advances to the
    /// first attempt's watermark (sync-engine#5).
    ///
    /// Revert-check: use `listedResult` alone in place of
    /// `prior?.merging(into: listedResult)` in
    /// `PagedSyncListingAttempt.listRemainingPages` and the resumed attempt
    /// advances the cursor past "m1", which was never stored. Drop the
    /// `progress: .heldCompletion(…)` of
    /// `PagedSyncListingAttempt.stageHeldCompletion` and the held window has
    /// no progress and the third attempt lists both pages again; so it does
    /// with `listRemainingPages`' early return for an ended listing removed.
    @MainActor
    func testPerformSync_failureOnFirstPageKillResume_cursorStaysFrozen() async throws {
        UserDefaults.standard.set(Date().timeIntervalSince1970 - 3600, forKey: "installTimestamp")
        configureMailbox(pages: [["m1"], ["m2"]])
        apiClient.getMessageErrors["m1"] = APIError.timeout
        apiClient.listMessagesErrorsByPageToken["page-2"] = CancellationError()

        do {
            _ = try await makeOrchestrator().performSync { _, _ in }
            XCTFail("Positive control: the first attempt dies before its second page")
        } catch is CancellationError {
            // Expected.
        }
        let progress = try await frozenProgress()
        XCTAssertEqual(progress?.fetchFailedIds, ["m1"])
        let firstListing = try XCTUnwrap(progress)

        await ModificationTracker.shared.reset()
        let fetchedBefore = apiClient.getMessageCalledIds.count
        let result = try await makeOrchestrator().performSync { _, _ in }

        XCTAssertTrue(result.hadWarnings)
        XCTAssertTrue(
            apiClient.getMessageCalledIds.dropFirst(fetchedBefore).contains("m1"),
            "The completion retry fetches the earlier page's failure"
        )
        let historyId = await fetchAccountHistoryId()
        XCTAssertNil(historyId, "A resumed run must not advance past a failure an earlier page recorded")
        let held = try await SyncWindowCheckpointStore.initialSync.load(
            accountEmail: Self.myEmail,
            in: coreDataStack.newBackgroundContext()
        )
        XCTAssertNotNil(held?.windowStart, "A held completion keeps its window")
        XCTAssertEqual(
            held?.progress,
            .heldCompletion(
                watermarkHistoryId: firstListing.watermarkHistoryId,
                listingStartedAt: firstListing.listingStartedAt
            ),
            "and its listing, ended, with the first attempt's watermark and start and no failure carried"
        )

        // Once "m1" can be fetched the retry stores it and the cursor moves,
        // with nothing listed: its failure is in the ledger.
        apiClient.getMessageErrors["m1"] = nil
        await ModificationTracker.shared.reset()
        let listedBefore = apiClient.listMessagesCallCount
        let fetchedBeforeRecovery = apiClient.getMessageCalledIds.count
        let recovered = try await makeOrchestrator().performSync { _, _ in }
        XCTAssertFalse(recovered.hadWarnings)
        XCTAssertEqual(apiClient.listMessagesCallCount - listedBefore, 0, "The held listing had ended")
        XCTAssertEqual(Array(apiClient.getMessageCalledIds.dropFirst(fetchedBeforeRecovery)), ["m1"])
        let advanced = await fetchAccountHistoryId()
        XCTAssertEqual(advanced, "history-500")
    }

    /// A held completion whose failing set could not be staged (the ledger read in
    /// `recordFailure` failed) freezes the window alone, and the next attempt, in a new
    /// orchestrator and tracker as after a relaunch (no in-memory latch), lists the window
    /// again and asks for the failed message again. Kept as an ended listing, that attempt
    /// listed nothing, found no ledger row and advanced past "m1", which was never stored.
    ///
    /// Revert-check: stage `.heldCompletion` whatever `failuresReachedTheLedger` says in
    /// `PagedSyncListingAttempt.stageHeldCompletion` (the second attempt lists nothing
    /// and advances to "history-500").
    @MainActor
    func testPerformSync_heldCompletionWhoseFailuresWereNotStaged_listsTheWindowAgain() async throws {
        UserDefaults.standard.set(Date().timeIntervalSince1970 - 3600, forKey: "installTimestamp")
        configureMailbox(pages: [["m1"], ["m2"]])
        apiClient.getMessageErrors["m1"] = APIError.timeout
        // The up-front ledger read and the completion's go through; `recordFailure`'s fails.
        let ledgerFailingContext = EntityFetchFailingContext(
            failingEntityName: "AbandonedSyncMessage",
            coordinator: testStack.persistentContainer.persistentStoreCoordinator,
            succeedingFirst: 2
        )

        let held = try await makeOrchestrator(makeSyncContext: { ledgerFailingContext }).performSync { _, _ in }

        XCTAssertTrue(held.hadWarnings)
        XCTAssertGreaterThan(ledgerFailingContext.failedFetches, 0, "Positive control: the staging read failed")
        let heldHistoryId = await fetchAccountHistoryId()
        XCTAssertNil(heldHistoryId)
        let frozen = try await SyncWindowCheckpointStore.initialSync.load(
            accountEmail: Self.myEmail,
            in: coreDataStack.newBackgroundContext()
        )
        XCTAssertNotNil(frozen?.windowStart, "Positive control: the window is frozen")
        XCTAssertNil(frozen?.progress, "Nothing durable names the failure, so the listing is not kept")

        await ModificationTracker.shared.reset()
        let listedBefore = apiClient.listMessagesCallCount
        let fetchedBefore = apiClient.getMessageCalledIds.count
        let retry = try await makeOrchestrator().performSync { _, _ in }

        XCTAssertGreaterThan(apiClient.listMessagesCallCount - listedBefore, 0, "The window is listed again")
        XCTAssertTrue(apiClient.getMessageCalledIds.dropFirst(fetchedBefore).contains("m1"))
        XCTAssertTrue(retry.hadWarnings)
        let historyId = await fetchAccountHistoryId()
        XCTAssertNil(historyId, "Still failing, so still held")
    }

    /// A resumed initial sync advances to its first attempt's watermark, so
    /// the last-sync time it records is that listing's start, not the time
    /// it finished: recovery's and reconciliation's windows are measured
    /// back from it, and the mail between the attempts was never listed.
    ///
    /// Revert-check: call `failureTracker.commit(advancePlan)` without
    /// `listingStartedAt` in `InitialSyncOrchestrator.performSync` and the
    /// recorded time is now.
    @MainActor
    func testPerformSync_resumedListing_recordsTheFirstAttemptsStartAsTheLastSync() async throws {
        let now = Date().timeIntervalSince1970
        UserDefaults.standard.set(now - 3 * 3600, forKey: "installTimestamp")
        configureMailbox(pages: [["m1"], ["m2"]])
        let listingStartedAt = now - 2 * 3600
        let context = coreDataStack.newBackgroundContext()
        try await SyncWindowCheckpointStore.initialSync.stageFreeze(
            windowStart: now - 3 * 3600,
            progress: PagedSyncProgress(
                watermarkHistoryId: "history-100",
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

        _ = try await makeOrchestrator().performSync { _, _ in }

        XCTAssertEqual(apiClient.getMessageCalledIds, ["m2"], "Positive control: the run resumed at page 2")
        let historyId = await fetchAccountHistoryId()
        XCTAssertEqual(historyId, "history-100")
        XCTAssertEqual(
            defaults.double(forKey: SyncConfig.lastSuccessfulSyncTimeKey), listingStartedAt,
            accuracy: 0.001
        )
    }

    // MARK: - Fixture

    private func configureMailbox(pages: [[String]]) {
        apiClient.profileResponse = GmailProfile(
            emailAddress: Self.myEmail,
            messagesTotal: pages.joined().count,
            threadsTotal: pages.joined().count,
            historyId: "history-500"
        )
        apiClient.labelsResponse = [
            GmailLabel(
                id: "INBOX",
                name: "Inbox",
                messageListVisibility: nil,
                labelListVisibility: nil,
                type: "system"
            )
        ]

        var responses: [String: MessagesListResponse] = [:]
        for (index, ids) in pages.enumerated() {
            let key = index == 0 ? "__first_page__" : "page-\(index + 1)"
            responses[key] = MessagesListResponse(
                messages: ids.map { MessageListItem(id: $0, threadId: "t-\($0)") },
                nextPageToken: index == pages.count - 1 ? nil : "page-\(index + 2)",
                resultSizeEstimate: pages.joined().count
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
                .withSubject("Subject \(id)")
                .withSnippet("Snippet \(id)")
                .build()
        }
    }

    @MainActor
    private func makeOrchestrator(
        makeSyncContext: (() -> NSManagedObjectContext)? = nil
    ) -> InitialSyncOrchestrator {
        let conversationManager = ConversationManager(
            currentUserEmail: { Self.myEmail }
        )
        let messagePersister = MessagePersister(
            coreDataStack: coreDataStack,
            saveHTML: { _, messageId in .savedWithoutWriting(messageId: messageId) },
            conversationManager: conversationManager
        )
        return InitialSyncOrchestrator(
            messageFetcher: MessageFetcher(apiClient: apiClient, clock: FakeSyncClock()),
            messagePersister: messagePersister,
            conversationManager: conversationManager,
            dataCleanupService: DataCleanupService(
                coreDataStack: coreDataStack,
                conversationManager: conversationManager,
                migrationFlags: InMemoryMigrationFlagStore(),
                identityAliasProvider: { _ in [normalizedEmail(Self.myEmail)] }
            ),
            coreDataStack: coreDataStack,
            failureTracker: SyncFailureTracker(defaults: defaults, coreDataStack: coreDataStack),
            performanceLogger: .shared,
            makeSyncContext: makeSyncContext
        )
    }

    private func seedDeferredLedgerRow(id: String) async throws {
        let context = coreDataStack.newBackgroundContext()
        try await context.perform {
            let row = AbandonedSyncMessage(context: context)
            row.setValue(UUID(), forKey: "id")
            row.setValue(id, forKey: "gmailMessageId")
            row.setValue(Date(timeIntervalSinceNow: -3600), forKey: "abandonedAt")
            row.setValue(Int16(0), forKey: "retryCount")
            row.setValue(AbandonedSyncMessage.State.deferred.rawValue, forKey: "state")
            try context.save()
        }
    }

    /// The `after:` bound of the most recent message-list query.
    private func listedStart() -> TimeInterval? {
        guard let query = apiClient.listMessagesLastQuery,
              let token = query.split(separator: " ").first,
              token.hasPrefix("after:") else {
            return nil
        }
        return TimeInterval(token.dropFirst("after:".count))
    }

    private func frozenWindowStart() async throws -> TimeInterval? {
        try await SyncWindowCheckpointStore.initialSync.load(
            accountEmail: Self.myEmail,
            in: coreDataStack.newBackgroundContext()
        )?.windowStart
    }

    private func frozenProgress() async throws -> PagedSyncProgress? {
        try await SyncWindowCheckpointStore.initialSync.load(
            accountEmail: Self.myEmail,
            in: coreDataStack.newBackgroundContext()
        )?.progress
    }

    private func fetchAccountHistoryId() async -> String? {
        let context = coreDataStack.newBackgroundContext()
        return await context.perform {
            let request = Account.fetchRequest()
            request.fetchLimit = 1
            return (try? context.fetch(request).first)?.historyId
        }
    }
}

/// Refuses only the save carrying the second page's staged progress.
private final class PageCheckpointFailingContext: NSManagedObjectContext, @unchecked Sendable {
    private(set) var failedSaves = 0

    init(coordinator: NSPersistentStoreCoordinator) {
        super.init(concurrencyType: .privateQueueConcurrencyType)
        persistentStoreCoordinator = coordinator
        mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
    }

    required init?(coder: NSCoder) { fatalError("not supported in tests") }

    override func save() throws {
        let carriesToken = insertedObjects.union(updatedObjects).contains { object in
            guard let checkpoint = object as? SyncCheckpoint,
                  let json = checkpoint.pendingMessageIdsJSON,
                  let data = json.data(using: .utf8),
                  let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let progress = payload["progress"] as? [String: Any] else { return false }
            return progress["nextPageToken"] as? String == "page-3"
        }
        if carriesToken {
            failedSaves += 1
            throw NSError(domain: NSCocoaErrorDomain, code: NSManagedObjectContextLockingError)
        }
        try super.save()
    }
}
