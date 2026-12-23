import XCTest
import CoreData
@testable import esc_chatmail

/// Every fixture, save, and assertion goes through the suite's `viewContext`, a
/// main-queue context from `TestCoreDataStack.makeMainQueueViewContext()`,
/// never `stack.viewContext`, which is private-queue. `ConversationListViewModel`
/// and `ConversationLaunchRepairCoordinator` are `@MainActor` and fetch and
/// count on that context directly, which is on-queue only for a main-queue
/// context. See that helper for what the private-queue shape races. Background
/// contexts stay private-queue.
///
/// HONEST SCOPE: no test here can reproduce that race on demand. With
/// `-com.apple.CoreData.ConcurrencyDebug 1` the old shape traps and this shape
/// runs clean.
@MainActor
final class ConversationNameRefreshMigrationTests: XCTestCase {
    private static let legacyConversationNameRefreshMigrationKey = "hasRefreshedConversationNamesV5"
    private static let legacyConversationPreviewRepairMigrationKey = "hasRepairedMissingConversationPreviewsV1"

    private var stack: TestCoreDataStack!
    private var viewContext: NSManagedObjectContext!
    private var migrationFlags: InMemoryMigrationFlagStore!

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack()
        viewContext = stack.makeMainQueueViewContext()
        migrationFlags = InMemoryMigrationFlagStore()
    }

    override func tearDown() {
        migrationFlags = nil
        viewContext = nil
        stack = nil
        super.tearDown()
    }

    /// The list's appearance and the session's start, as the app makes them: the list runs the
    /// per-launch passes, and the app's runner the mailbox-wide ones, the name refresh among them
    /// (`MailboxLaunchPassService`).
    func testSessionStart_refreshesNamesWithoutRecomputingRollupsOrReorderingConversations() async throws {
        // This test verifies merge-driven behavior: the view model's row
        // snapshots refresh when the background migration's save merges into
        // the view context, so it opts that context into automerge. On a
        // main-queue context the merge runs on the main queue, so it lands
        // only while this test is suspended in the polls below.
        viewContext.automaticallyMergesChangesFromParent = true

        let aliceDate = Date(timeIntervalSince1970: 100)
        let bobDate = Date(timeIntervalSince1970: 200)

        let alice = ConversationBuilder()
            .withDisplayName("alice")
            .withSnippet("Old Alice preview")
            .withLastMessageDate(aliceDate)
            .withUnreadCount(7)
            .visible()
            .withParticipant(makePerson(email: "alice@example.com"))
            .build(in: viewContext)
        let bob = ConversationBuilder()
            .withDisplayName("bob")
            .withSnippet("Bob preview")
            .withLastMessageDate(bobDate)
            .visible()
            .withParticipant(makePerson(email: "bob@example.com"))
            .build(in: viewContext)

        _ = MessageBuilder()
            .withSnippet("Newest Alice message")
            .withDate(Date(timeIntervalSince1970: 300))
            .inConversation(alice)
            .build(in: viewContext)
        // Bob needs a persisted message: the per-launch repair archives stale
        // message-less conversation shells, and this test asserts bob stays active.
        _ = MessageBuilder()
            .withSnippet("Newest Bob message")
            .withDate(bobDate)
            .inConversation(bob)
            .build(in: viewContext)

        try viewContext.save()

        let viewModel = makeViewModel()
        let mailboxPasses = makeMailboxLaunchPassService()
        viewModel.onAppear(in: viewContext)
        mailboxPasses.start()

        XCTAssertEqual(filteredConversationIDs(in: viewModel), [bob.objectID, alice.objectID])

        await waitUntil {
            self.migrationFlags.bool(
                forKey: ConversationLaunchRepairCoordinator.conversationNameRefreshMigrationKey
            )
        }
        await waitUntil {
            self.displayNameHints(in: viewModel) == ["bob@example.com", "alice@example.com"]
        }

        let refreshedAlice = try fetchConversation(alice.objectID)
        let refreshedBob = try fetchConversation(bob.objectID)

        XCTAssertEqual(filteredConversationIDs(in: viewModel), [bob.objectID, alice.objectID])
        XCTAssertEqual(viewModel.filteredConversationItems.map(\.snapshot.snippet), ["Bob preview", "Old Alice preview"])
        XCTAssertEqual(displayNameHints(in: viewModel), ["bob@example.com", "alice@example.com"])

        XCTAssertEqual(refreshedAlice.displayName, "alice@example.com")
        XCTAssertEqual(refreshedAlice.lastMessageDate, aliceDate)
        XCTAssertEqual(refreshedAlice.snippet, "Old Alice preview")
        XCTAssertEqual(refreshedAlice.inboxUnreadCount, 7)
        XCTAssertNil(refreshedAlice.archivedAt)

        XCTAssertEqual(refreshedBob.displayName, "bob@example.com")
        XCTAssertEqual(refreshedBob.lastMessageDate, bobDate)
        XCTAssertEqual(refreshedBob.snippet, "Bob preview")
        XCTAssertNil(refreshedBob.archivedAt)
    }

    func testRefreshConversationNames_runsWhenLegacyV5MigrationCompleted() async throws {
        migrationFlags.set(
            true,
            forKey: Self.legacyConversationNameRefreshMigrationKey
        )
        let conversation = ConversationBuilder()
            .withDisplayName("Unknown Contact")
            .visible()
            .withParticipant(makePerson(email: "alice@example.com"))
            .build(in: viewContext)
        try viewContext.save()

        let coordinator = makeMailboxWideCoordinator()
        coordinator.refreshConversationNames()

        await waitUntil {
            self.migrationFlags.bool(
                forKey: ConversationLaunchRepairCoordinator.conversationNameRefreshMigrationKey
            )
        }
        await waitUntil {
            (try? self.fetchConversation(conversation.objectID).displayName) == "alice@example.com"
        }

        let refreshed = try fetchConversation(conversation.objectID)
        XCTAssertEqual(refreshed.displayName, "alice@example.com")
    }

    func testRefreshConversationNames_leavesMigrationArmedWhenStoreIsEmpty() async throws {
        // A fresh install runs this before the initial sync lands anything;
        // burning the flag on an empty store would skip the refresh forever.
        let coordinator = makeMailboxWideCoordinator()

        coordinator.refreshConversationNames()

        XCTAssertFalse(
            migrationFlags.bool(
                forKey: ConversationLaunchRepairCoordinator.conversationNameRefreshMigrationKey
            )
        )

        // Once conversations exist, the same launch can still run the refresh.
        let conversation = ConversationBuilder()
            .withDisplayName("Unknown Contact")
            .visible()
            .withParticipant(makePerson(email: "alice@example.com"))
            .build(in: viewContext)
        try viewContext.save()

        coordinator.refreshConversationNames()

        await waitUntil {
            self.migrationFlags.bool(
                forKey: ConversationLaunchRepairCoordinator.conversationNameRefreshMigrationKey
            )
        }
        let refreshed = try fetchConversation(conversation.objectID)
        XCTAssertEqual(refreshed.displayName, "alice@example.com")
    }

    // Revert-check: ConversationLaunchRepairCoordinator.repairListConversationTitles (driven through the view model forwarder) — the per-launch pass, not the one-shot name refresh, owns healing list titles stored under an older ParsedListId heuristic, so it must rewrite the token even though the refresh flag was consumed long ago.
    func testRepairListConversationTitles_healsMachineTitleWhenNameRefreshFlagAlreadyConsumed() async throws {
        migrationFlags.set(
            true,
            forKey: ConversationLaunchRepairCoordinator.conversationNameRefreshMigrationKey
        )

        let conversation = ConversationBuilder()
            .asList()
            .withListId("mtaymjywmtutmjm1odc3lta=.list-id.email-newsletters.timeout.com")
            .withDisplayName("MTAyMjYwMTUtMjM1ODc3LTA=")
            .visible()
            .withParticipant(makePerson(email: "news@email-newsletters.timeout.com"))
            .build(in: viewContext)
        MessageBuilder()
            .withId("list-title-repair-launch-pass")
            .withSender(email: "news@email-newsletters.timeout.com", name: "Time Out")
            .withDate(Date(timeIntervalSince1970: 100))
            .inConversation(conversation)
            .build(in: viewContext)
        try viewContext.save()

        let viewModel = makeViewModel()
        viewModel.repairListConversationTitles()

        await waitUntil {
            (try? self.fetchConversation(conversation.objectID).displayName) == "Time Out"
        }

        let repaired = try fetchConversation(conversation.objectID)
        XCTAssertEqual(repaired.displayName, "Time Out")
    }

    // Revert-check: ConversationLaunchRepairCoordinator.repairMissingConversationPreviews' `storeHadConversations || hasObservedSyncCompletionThisLaunch` guard on the didDrain branch (driven through the view model forwarder) — without it an empty-store drain marks the repair complete.
    func testRepairMissingConversationPreviews_emptyStoreDrainDoesNotMarkComplete() async throws {
        // On a fresh install the repair can drain before the first sync run
        // registers; that empty drain must not count as completion.
        let viewModel = makeViewModel()

        viewModel.repairMissingConversationPreviews()

        // Give the background drain time to finish; the flag must stay unset.
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertFalse(
            migrationFlags.bool(
                forKey: ConversationLaunchRepairCoordinator.conversationPreviewRepairMigrationKey
            )
        )
    }

    // Revert-check: ConversationLaunchRepairCoordinator.bindSyncCompletionRepairRearm plus the didDrain gate's hasObservedSyncCompletionThisLaunch arm (driven through the view model forwarder) — dropping either leaves the first completed sync unswept.
    func testRepairMissingConversationPreviews_rearmsOnSyncCompletedNotification() async throws {
        // First pass drains an empty store and stays armed.
        let viewModel = makeViewModel()
        viewModel.repairMissingConversationPreviews()
        try await Task.sleep(nanoseconds: 200_000_000)

        // Sync lands a broken conversation (date set, snippet missing).
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let conversation = ConversationBuilder()
            .withLastMessageDate(date)
            .visible()
            .build(in: viewContext)
        MessageBuilder()
            .withId("preview-repair-rearm")
            .withDate(date)
            .withSnippet("Recovered after sync")
            .inConversation(conversation)
            .build(in: viewContext)
        try viewContext.save()

        NotificationCenter.default.post(name: .syncCompleted, object: nil)

        await waitUntil {
            try self.fetchConversation(conversation.objectID).snippet == "Recovered after sync"
        }
        await waitUntil {
            self.migrationFlags.bool(
                forKey: ConversationLaunchRepairCoordinator.conversationPreviewRepairMigrationKey
            )
        }
    }

    func testRepairMissingConversationPreviews_completedRepairIgnoresLaterSyncCompletions() async throws {
        // Incremental syncs post .syncCompleted on every run; once the launch
        // repair has completed against real data, those must not re-trigger
        // the sweep. Self-healing is once per launch — per-page rollups keep
        // synced data presentable in between.
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let repaired = ConversationBuilder()
            .withLastMessageDate(date)
            .visible()
            .build(in: viewContext)
        MessageBuilder()
            .withId("preview-repair-completed-launch")
            .withDate(date)
            .withSnippet("Repaired at launch")
            .inConversation(repaired)
            .build(in: viewContext)
        try viewContext.save()

        let viewModel = makeViewModel()
        viewModel.repairMissingConversationPreviews()

        await waitUntil {
            try self.fetchConversation(repaired.objectID).snippet == "Repaired at launch"
        }
        await waitUntil {
            self.migrationFlags.bool(
                forKey: ConversationLaunchRepairCoordinator.conversationPreviewRepairMigrationKey
            )
        }

        // Breakage that lands after the completed pass waits for next launch.
        let brokenLater = ConversationBuilder()
            .withLastMessageDate(date)
            .visible()
            .build(in: viewContext)
        MessageBuilder()
            .withId("preview-repair-post-completion")
            .withDate(date)
            .withSnippet("Landed after completion")
            .inConversation(brokenLater)
            .build(in: viewContext)
        try viewContext.save()

        NotificationCenter.default.post(name: .syncCompleted, object: nil)

        // Give a would-be sweep time to run; the row must stay untouched.
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertNil(try fetchConversation(brokenLater.objectID).snippet)
    }

    func testRepairMissingConversationPreviewsContinuesBatchesUntilDrained() async throws {
        var createdConversations: [(conversation: Conversation, expectedSnippet: String)] = []

        for index in 0..<201 {
            let date = Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + index))
            let conversation = ConversationBuilder()
                .withLastMessageDate(date)
                .visible()
                .build(in: viewContext)
            MessageBuilder()
                .withId("preview-repair-batch-\(index)")
                .withDate(date)
                .withSnippet("Repair preview \(index)")
                .inConversation(conversation)
                .build(in: viewContext)

            createdConversations.append((conversation, "Repair preview \(index)"))
        }

        try viewContext.save()
        let expectedSnippets = createdConversations.map { ($0.conversation.objectID, $0.expectedSnippet) }
        let viewModel = makeViewModel()

        viewModel.repairMissingConversationPreviews()

        // Wait on this store's data first: it proves all repair batches landed
        // before observing the test-local completion flag.
        await waitUntil {
            try expectedSnippets.allSatisfy { objectID, expectedSnippet in
                try self.fetchConversation(objectID).snippet == expectedSnippet
            }
        }

        for (objectID, expectedSnippet) in expectedSnippets {
            let repaired = try fetchConversation(objectID)
            XCTAssertEqual(repaired.snippet, expectedSnippet)
        }

        // Draining is what flips the flag; ours is the only repair started
        // with this store, and foreign writers only ever set it to true.
        await waitUntil {
            self.migrationFlags.bool(
                forKey: ConversationLaunchRepairCoordinator.conversationPreviewRepairMigrationKey
            )
        }
    }

    func testRepairMissingConversationPreviewsRunsV2WhenLegacyV1Completed() async throws {
        migrationFlags.set(
            true,
            forKey: Self.legacyConversationPreviewRepairMigrationKey
        )

        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let conversation = ConversationBuilder()
            .withLastMessageDate(date)
            .visible()
            .build(in: viewContext)
        let message = MessageBuilder()
            .withId("preview-repair-v2-chat-preview")
            .withDate(date)
            .withSubject("Subject fallback")
            .withSnippet(" \n\t ")
            .inConversation(conversation)
            .build(in: viewContext)
        message.cleanedSnippet = nil
        message.chatPreviewText = "Recovered chat preview.\n\nSecond line."

        try viewContext.save()

        let viewModel = makeViewModel()
        viewModel.repairMissingConversationPreviews()

        await waitUntil {
            try self.fetchConversation(conversation.objectID).snippet == "Recovered chat preview. Second line."
        }
        await waitUntil {
            self.migrationFlags.bool(
                forKey: ConversationLaunchRepairCoordinator.conversationPreviewRepairMigrationKey
            )
        }

        XCTAssertTrue(
            migrationFlags.bool(forKey: Self.legacyConversationPreviewRepairMigrationKey)
        )
    }

    func testRepairMissingConversationPreviewsRunsAgainWhenCompletionFlagAlreadySet() async throws {
        // The repair used to be a one-shot migration gated on this flag, which left
        // previews broken forever once the flag was consumed. It now re-runs every launch.
        migrationFlags.set(
            true,
            forKey: ConversationLaunchRepairCoordinator.conversationPreviewRepairMigrationKey
        )

        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let conversation = ConversationBuilder()
            .withLastMessageDate(date)
            .visible()
            .build(in: viewContext)
        MessageBuilder()
            .withId("preview-repair-reruns-after-flag")
            .withDate(date)
            .withSnippet("Recovered preview")
            .inConversation(conversation)
            .build(in: viewContext)

        try viewContext.save()

        let viewModel = makeViewModel()
        viewModel.repairMissingConversationPreviews()

        await waitUntil {
            try self.fetchConversation(conversation.objectID).snippet == "Recovered preview"
        }

        let repaired = try fetchConversation(conversation.objectID)
        XCTAssertEqual(repaired.snippet, "Recovered preview")
        XCTAssertNil(repaired.archivedAt)
    }

    func testRepairMissingConversationPreviewsArchivesStrandedMessagelessConversation() async throws {
        // A conversation saved for a message that never persisted: it advertises a
        // date but has no messages, so it renders as a timestamp with "No messages"
        // and nothing else ever heals it.
        let staleDate = Date(timeIntervalSince1970: 1_700_000_000)
        let shell = ConversationBuilder()
            .withLastMessageDate(staleDate)
            .visible()
            .build(in: viewContext)

        try viewContext.save()

        let viewModel = makeViewModel()
        viewModel.repairMissingConversationPreviews()

        await waitUntil {
            try self.fetchConversation(shell.objectID).archivedAt != nil
        }

        let archived = try fetchConversation(shell.objectID)
        XCTAssertNotNil(archived.archivedAt)
        XCTAssertTrue(archived.hidden)
        XCTAssertNil(archived.lastMessageDate)
        XCTAssertNil(archived.snippet)
    }

    func testUpdateConversationDisplayNames_onlyTouchesDisplayNameFields() async throws {
        let lastMessageDate = Date(timeIntervalSince1970: 123)
        let latestInboxDate = Date(timeIntervalSince1970: 120)

        let conversation = ConversationBuilder()
            .withDisplayName("alice")
            .withSnippet("Stable preview")
            .withLastMessageDate(lastMessageDate)
            .withUnreadCount(3)
            .visible()
            .withParticipant(makePerson(email: "alice@example.com"))
            .build(in: viewContext)
        conversation.latestInboxDate = latestInboxDate
        conversation.pinned = true
        try viewContext.save()

        let manager = makeConversationManager()
        let backgroundContext = stack.newBackgroundContext()

        // The launch refresh's call, made for each chunk.
        let didRead = await manager.updateConversationDisplayNames(
            conversationIDs: [conversation.objectID],
            in: backgroundContext
        )
        XCTAssertTrue(didRead)
        XCTAssertTrue(stack.saveIfNeeded(context: backgroundContext))

        await waitUntil {
            (try? self.fetchConversation(conversation.objectID).displayName) == "alice@example.com"
        }

        let refreshed = try fetchConversation(conversation.objectID)
        XCTAssertEqual(refreshed.displayName, "alice@example.com")
        XCTAssertEqual(refreshed.snippet, "Stable preview")
        XCTAssertEqual(refreshed.lastMessageDate, lastMessageDate)
        XCTAssertEqual(refreshed.inboxUnreadCount, 3)
        XCTAssertEqual(refreshed.latestInboxDate, latestInboxDate)
        XCTAssertTrue(refreshed.pinned)
        XCTAssertNil(refreshed.archivedAt)
    }

    func testUpdateDisplayNameOnly_doesNotOverwriteNewerSyncMetadataFromStaleBackgroundContext() async throws {
        let initialDate = Date(timeIntervalSince1970: 100)
        let syncedDate = Date(timeIntervalSince1970: 500)
        let archivedDate = Date(timeIntervalSince1970: 480)

        let conversation = ConversationBuilder()
            .withDisplayName("friend")
            .withSnippet("Old preview")
            .withLastMessageDate(initialDate)
            .withUnreadCount(1)
            .visible()
            .withParticipant(makePerson(email: "friend@example.com"))
            .build(in: viewContext)
        try viewContext.save()

        let updater = ConversationRollupUpdater()
        let backgroundContext = stack.newBackgroundContext()
        let conversationObjectID = conversation.objectID
        backgroundContext.performAndWait {
            XCTAssertNotNil(try? backgroundContext.existingObject(with: conversationObjectID) as? Conversation)
        }

        conversation.snippet = "Newest synced preview"
        conversation.lastMessageDate = syncedDate
        conversation.inboxUnreadCount = 9
        conversation.latestInboxDate = syncedDate
        conversation.archivedAt = archivedDate
        try viewContext.save()

        backgroundContext.performAndWait {
            guard let staleConversation = try? backgroundContext.existingObject(with: conversationObjectID) as? Conversation else {
                XCTFail("Expected stale conversation in background context")
                return
            }
            updater.updateDisplayNameOnly(for: staleConversation, myEmail: "me@example.com")
        }
        XCTAssertTrue(stack.saveIfNeeded(context: backgroundContext))

        await waitUntil {
            (try? self.fetchConversation(conversationObjectID).displayName) == "friend@example.com"
        }

        let refreshed = try fetchConversation(conversationObjectID)
        XCTAssertEqual(refreshed.displayName, "friend@example.com")
        XCTAssertEqual(refreshed.snippet, "Newest synced preview")
        XCTAssertEqual(refreshed.lastMessageDate, syncedDate)
        XCTAssertEqual(refreshed.inboxUnreadCount, 9)
        XCTAssertEqual(refreshed.latestInboxDate, syncedDate)
        XCTAssertEqual(refreshed.archivedAt, archivedDate)
    }

    /// The list runs none of the mailbox-wide passes: the app's runner owns them, so each has
    /// one runner (`ConversationLaunchRepairCoordinator.Passes`).
    ///
    /// Revert-check: giving `ConversationListViewModel`'s coordinator `passes: .all` fails this.
    ///
    /// HONEST SCOPE: that no pass ran is read after a fixed 300 ms wait, not awaited: a pass that
    /// starts late enough would be missed.
    func testListAppearance_runsNoMailboxWidePass() async throws {
        _ = ConversationBuilder()
            .withDisplayName("Unknown Contact")
            .visible()
            .withParticipant(makePerson(email: "alice@example.com"))
            .build(in: viewContext)
        try viewContext.save()

        let viewModel = makeViewModel()
        viewModel.onAppear(in: viewContext)
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertFalse(migrationFlags.bool(forKey: ConversationLaunchRepairCoordinator.conversationNameRefreshMigrationKey))
        XCTAssertFalse(migrationFlags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        XCTAssertFalse(migrationFlags.bool(forKey: ConversationLaunchRepairCoordinator.richContentVerdictBackfillMigrationKey))
    }

    private func makeListDependencies(currentUserEmail: String = "me@example.com") -> ConversationListDependencies {
        .forTesting(
            stack: stack,
            viewContext: viewContext,
            migrationFlags: migrationFlags,
            contactEmailLoader: { _ in [] },
            conversationManager: makeConversationManager(currentUserEmail: currentUserEmail),
            searchService: ConversationSearchService(debounceInterval: 10_000_000)
        )
    }

    /// The app's runner of the mailbox-wide passes, over this suite's store and flags.
    private func makeMailboxLaunchPassService() -> MailboxLaunchPassService {
        MailboxLaunchPassService(dependencies: makeListDependencies(), backgroundContinuation: nil)
    }

    /// The name refresh alone, on a coordinator of the mailbox-wide passes.
    private func makeMailboxWideCoordinator() -> ConversationLaunchRepairCoordinator {
        let dependencies = makeListDependencies()
        return ConversationLaunchRepairCoordinator(
            storage: dependencies.storage,
            conversationManager: dependencies.conversationManager,
            syncWaiter: dependencies.syncWaiter,
            notificationCenter: dependencies.notificationCenter,
            repairTaskPriority: dependencies.launchRepairTaskPriority,
            deviceIsConstrained: dependencies.launchRepairDeviceIsConstrained,
            passes: .mailboxWide
        )
    }

    private func makeViewModel(currentUserEmail: String = "me@example.com") -> ConversationListViewModel {
        ConversationListViewModel(
            dependencies: .forTesting(
                stack: stack,
                viewContext: viewContext,
                migrationFlags: migrationFlags,
                contactEmailLoader: { _ in [] },
                conversationManager: makeConversationManager(currentUserEmail: currentUserEmail),
                searchService: ConversationSearchService(debounceInterval: 10_000_000)
            )
        )
    }

    private func makeConversationManager(
        currentUserEmail: String = "me@example.com"
    ) -> ConversationManager {
        ConversationManager(currentUserEmail: { currentUserEmail })
    }

    private func makePerson(email: String, displayName: String? = nil) -> Person {
        PersonBuilder()
            .withEmail(email)
            .withDisplayName(displayName)
            .build(in: viewContext)
    }

    private func filteredConversationIDs(
        in viewModel: ConversationListViewModel
    ) -> [NSManagedObjectID] {
        viewModel.filteredConversationItems.map(\.id)
    }

    private func displayNameHints(
        in viewModel: ConversationListViewModel
    ) -> [String?] {
        viewModel.filteredConversationItems.map(\.snapshot.displayNameHint)
    }

    private func fetchConversation(
        _ objectID: NSManagedObjectID
    ) throws -> Conversation {
        // The suite's context does not auto-merge sibling saves by default;
        // refresh so reads reflect background-context changes persisted to
        // the store. The automerge-enabled test only calls this after its
        // polls confirm the merge has landed.
        let conversation = try XCTUnwrap(viewContext.existingObject(with: objectID) as? Conversation)
        viewContext.refresh(conversation, mergeChanges: false)
        return conversation
    }

    /// Production runs the launch repairs at .background priority (and they
    /// historically awaited the shared SyncEngine going idle; forTesting now
    /// injects an immediate waiter). Raising this deadline never fixed the
    /// resulting flakes: 15s timed out, and then 60s lost
    /// testRepairMissingConversationPreviewsRunsV2WhenLegacyV1Completed on
    /// PR #236's merge run, whose worker logged its save 0.6s after the
    /// deadline — a loaded CI VM can leave .background jobs unscheduled for
    /// over a minute, and polling never raises their priority. forTesting now
    /// defaults `launchRepairTaskPriority` to nil, so the repairs inherit the
    /// test's priority; the deadline is only a liveness bound, and a green run
    /// exits at the first successful poll. The 50ms interval keeps this
    /// MainActor fetch-and-refresh poll from contending with the repair task's
    /// own MainActor hops.
    /// The condition is checked before the deadline on every pass, so a
    /// main-thread stall longer than the timeout cannot fail a condition that
    /// came true during the stall.
    private func waitUntil(
        timeout: TimeInterval = 60.0,
        pollIntervalNanoseconds: UInt64 = 50_000_000,
        condition: @escaping @MainActor () throws -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let deadline = Date().addingTimeInterval(timeout)

        while (try? condition()) != true {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for condition", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
    }
}
