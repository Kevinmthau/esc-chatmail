import XCTest
import CoreData
import Combine
@testable import esc_chatmail

/// Every fixture, save, and assertion goes through the suite's `viewContext`, a
/// main-queue context from `TestCoreDataStack.makeMainQueueViewContext()`,
/// never `stack.viewContext`, which is private-queue. `ConversationListViewModel`
/// is `@MainActor` and fetches its window and resolves rows on the observed
/// context directly (`ConversationWindowProvider.fetchWindow`,
/// `existingObject(with:)`), which is on-queue only for a main-queue context.
/// See that helper for what the private-queue shape races. Background contexts
/// stay private-queue and are only touched inside `perform`/`performAndWait`.
///
/// HONEST SCOPE: no test here can reproduce that race on demand. With
/// `-com.apple.CoreData.ConcurrencyDebug 1` the old shape traps and this shape
/// runs clean.
@MainActor
final class ConversationListViewModelTests: XCTestCase {
    private var stack: TestCoreDataStack!
    private var viewContext: NSManagedObjectContext!

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack()
        viewContext = stack.makeMainQueueViewContext()
    }

    override func tearDown() {
        viewContext = nil
        stack = nil
        super.tearDown()
    }

    func testFirstWindow_rowsLoadedTogether_areCached() async throws {
        let tracker = ParticipantRollupDependencyTracker(notificationCenter: NotificationCenter())
        let aliases = AliasManager(contactSelfAddresses: { _ in [] }, rollupDependencyTracker: tracker)
        _ = AccountBuilder().withEmail("me@example.com").build(in: viewContext)
        for index in 0..<20 {
            let email = "person\(index)@example.com"
            let person = PersonBuilder().withEmail(email).withDisplayName("Person \(index)").build(in: viewContext)
            _ = ConversationBuilder().withParticipant(person).withParticipantHash(calculateParticipantHash(from: [email]))
                .withDisplayName("Stored").visible().recentlyActive().build(in: viewContext)
        }
        try viewContext.save()
        let viewModel = makeViewModel()
        var warmed = false
        let publishes = viewModel.$filteredConversationItems.sink { items in
            if !items.isEmpty { XCTAssertTrue(warmed, "Rows published before the first alias read finished") }
        }
        defer { publishes.cancel() }
        await viewModel.appearAfterPreparingAliases(in: viewContext) { context in
            let result = await aliases.getAliases(from: context)
            warmed = true
            return result
        }
        let rows = viewModel.filteredConversationItems
        XCTAssertEqual(rows.count, 20)
        let context = try XCTUnwrap(viewContext)
        let loader = ParticipantLoader(
            contactsResolver: NobodyContactsResolver(),
            currentUserAliasesProvider: { _, _ in await aliases.getAliases(from: context) },
            prefetchDisplayNames: { _ in }, cachedDisplayNameProvider: { _ in nil }, photoLoader: { _ in [] },
            rollupDependencyTracker: tracker
        )
        let loads = rows.map { row in
            Task { @MainActor in
                await loader.loadParticipants(
                    from: row.id, in: context, currentUserEmail: "me@example.com",
                    participantHash: row.snapshot.participantHash, fallbackDisplayName: row.snapshot.displayNameHint,
                    participantDisplayNameFingerprint: row.snapshot.participantDisplayNameFingerprint
                )
            }
        }
        for load in loads { _ = await load.value }
        let cached = rows.filter { row in
            loader.cachedParticipantInfo(
                conversationObjectID: row.id, participantHash: row.snapshot.participantHash,
                currentUserEmail: "me@example.com", fallbackDisplayName: row.snapshot.displayNameHint,
                participantDisplayNameFingerprint: row.snapshot.participantDisplayNameFingerprint
            ) != nil
        }
        XCTAssertEqual(cached.count, 20)
        await viewModel.appearAfterPreparingAliases(in: context) { _ in
            XCTFail("A pop back to the list repeated the warm-up")
            return []
        }
    }

    func testOnAppear_recomputesWhenDebouncedSearchUpdates() async throws {
        // createdAt: see makeConversation — shields message-less fixtures
        // from the launch repair's stranded-shell sweep.
        let alice = ConversationBuilder()
            .withDisplayName("Alice")
            .withSnippet("hello")
            .visible()
            .withLastMessageDate(Date(timeIntervalSince1970: 300))
            .withCreatedAt(Date())
            .build(in: viewContext)
        let bob = ConversationBuilder()
            .withDisplayName("Bob")
            .withSnippet("project update")
            .visible()
            .withLastMessageDate(Date(timeIntervalSince1970: 200))
            .withCreatedAt(Date())
            .build(in: viewContext)
        try viewContext.save()

        let viewModel = makeViewModel(
            searchService: ConversationSearchService(debounceInterval: 10_000_000)
        )

        viewModel.onAppear(in: viewContext)
        XCTAssertEqual(filteredConversationIDs(in: viewModel), [alice.objectID, bob.objectID])

        viewModel.searchText = "bob"
        XCTAssertEqual(filteredConversationIDs(in: viewModel), [alice.objectID, bob.objectID])

        await waitForFilteredConversationIDs([bob.objectID], in: viewModel)

        viewModel.searchText = ""
        await waitForFilteredConversationIDs([alice.objectID, bob.objectID], in: viewModel)
    }

    // A window fetch that fails on a paging step keeps the window on screen, puts the page
    // limit back and owes a reload, which the next sync's end makes with paging open again.
    // Before, `fetchWindow` answered `[]` for the error, the view model latched "all
    // loaded" on it and replaced the two rows with nothing, and only a search, a filter or
    // a Contacts change fetched again (architecture review 2026-11, conversation-list-ui#6).
    // The page under `.all` is a keyset page, so the failed step is `fillWindowFromStore`'s
    // catch; the full reload's failure branch is pinned by
    // `testFailedOwedRetry_overAPopulatedWindow_keepsTheWindow` below.
    // Revert-check: `fillWindowFromStore`'s catch setting `windowReloadOwed` and the
    // `.syncCompleted` retry while it is set (the owed retry never runs, so the next page is
    // asked of the same limit and only then reaches Carol), and the limit put back in
    // `loadMoreIfNeeded` (the retry would show three rows at once instead of two with paging
    // open).
    // HONEST SCOPE: a scripted fetch error, not real SQLite I/O.
    func testFailedPagingFetch_keepsTheWindow_andPagesAgainAfterTheNextSync() async throws {
        let alice = makeConversation(name: "Alice", snippet: "alpha", date: 300)
        let bob = makeConversation(name: "Bob", snippet: "beta", date: 200)
        let carol = makeConversation(name: "Carol", snippet: "gamma", date: 100)
        try viewContext.save()
        let failing = EntityFetchFailingContext(
            failingEntityName: "Conversation",
            coordinator: stack.persistentContainer.persistentStoreCoordinator,
            concurrencyType: .mainQueueConcurrencyType
        )
        failing.failsFetches = false
        let notificationCenter = NotificationCenter()
        let viewModel = ConversationListViewModel(
            dependencies: .forTesting(stack: stack, viewContext: viewContext, notificationCenter: notificationCenter),
            windowProvider: ConversationWindowProvider(
                configuration: ConversationListWindowConfiguration(
                    initialLimit: 2,
                    pageSize: 1,
                    preloadThreshold: 1,
                    contactFilterCandidateMultiplier: 5
                )
            )
        )
        viewModel.onAppear(in: failing)
        XCTAssertEqual(filteredConversationIDs(in: viewModel), [alice.objectID, bob.objectID])

        failing.failsFetches = true
        viewModel.loadMoreIfNeeded(currentItem: viewModel.filteredConversationItems[1])

        XCTAssertEqual(
            filteredConversationIDs(in: viewModel),
            [alice.objectID, bob.objectID],
            "A failed page keeps the window on screen"
        )
        XCTAssertEqual(failing.failedFetches, 1)

        failing.failsFetches = false
        let fetchesBeforeTheRetry = failing.succeededFetches
        notificationCenter.post(name: .syncCompleted, object: nil)
        // The retry is received on the main queue, so it runs after this turn: wait for
        // its fetch, or the assertions below would read the window from before it.
        await waitUntil { failing.succeededFetches > fetchesBeforeTheRetry }

        // The owed reload read the window again at the limit the failed page put back.
        XCTAssertEqual(filteredConversationIDs(in: viewModel), [alice.objectID, bob.objectID])
        viewModel.loadMoreIfNeeded(currentItem: viewModel.filteredConversationItems[1])
        XCTAssertEqual(
            filteredConversationIDs(in: viewModel),
            [alice.objectID, bob.objectID, carol.objectID],
            "Paging is open again after the owed reload"
        )
    }

    // A live deletion that opens a slot in a full window asks for a backfill; when that
    // fetch fails, the deletion already applied to the window is still published, so the
    // row leaves the screen, and the reload stays owed for the next sync. Codex's review of
    // the first version of this change found the branch returning before the publish.
    // The backfill under `.all` fetches by keyset (`fillWindowFromStore`), so the fetch that
    // fails is the page's.
    // Revert-check: fails if `backfillConversationWindowIfNeeded` answers true for a fill
    // that failed (`applyConversationChanges` then skips its publish and Bob stays visible
    // and selectable).
    func testFailedBackfillAfterALiveDeletion_stillPublishesTheDeletion() async throws {
        let alice = makeConversation(name: "Alice", snippet: "alpha", date: 300)
        let bob = makeConversation(name: "Bob", snippet: "beta", date: 200)
        let carol = makeConversation(name: "Carol", snippet: "gamma", date: 100)
        try viewContext.save()
        let failing = EntityFetchFailingContext(
            failingEntityName: "Conversation",
            coordinator: stack.persistentContainer.persistentStoreCoordinator,
            concurrencyType: .mainQueueConcurrencyType
        )
        failing.failsFetches = false
        let notificationCenter = NotificationCenter()
        let viewModel = ConversationListViewModel(
            dependencies: .forTesting(stack: stack, viewContext: viewContext, notificationCenter: notificationCenter),
            windowProvider: ConversationWindowProvider(
                configuration: ConversationListWindowConfiguration(
                    initialLimit: 2,
                    pageSize: 1,
                    preloadThreshold: 1,
                    contactFilterCandidateMultiplier: 5
                )
            )
        )
        viewModel.onAppear(in: failing)
        XCTAssertEqual(filteredConversationIDs(in: viewModel), [alice.objectID, bob.objectID])

        failing.failsFetches = true
        failing.delete(failing.object(with: bob.objectID))
        failing.processPendingChanges()

        XCTAssertEqual(
            filteredConversationIDs(in: viewModel),
            [alice.objectID],
            "The deletion is published although the backfill's fetch failed"
        )
        // At least one: the deletion's own delete-propagation prefetch fetches Conversation
        // on this context too, and fails the same way.
        XCTAssertGreaterThanOrEqual(failing.failedFetches, 1, "The backfill was asked for and failed")

        failing.failsFetches = false
        notificationCenter.post(name: .syncCompleted, object: nil)

        await waitForFilteredConversationIDs([alice.objectID, carol.objectID], in: viewModel)
    }

    /// A reload owed by a failed page is retried at a sync's end, and that full reload fails
    /// too, over a window that is on screen: the window stays, paging stays open, and the
    /// reload stays owed. This is the full reload's failure branch outside a query change,
    /// which a page under `.all` no longer reaches (PR 545's review).
    // Revert-check: `listStore.markOpen()` in `reloadConversationWindowFromStore`'s failure
    // branch (answering with `replaceAll(with: [], isComplete: true)` and a publish, the
    // conversation-list-ui#6 bug, blanks the list and latches it).
    func testFailedOwedRetry_overAPopulatedWindow_keepsTheWindow() async throws {
        let alice = makeConversation(name: "Alice", snippet: "alpha", date: 300)
        let bob = makeConversation(name: "Bob", snippet: "beta", date: 200)
        let carol = makeConversation(name: "Carol", snippet: "gamma", date: 100)
        try viewContext.save()
        let failing = EntityFetchFailingContext(
            failingEntityName: "Conversation",
            coordinator: stack.persistentContainer.persistentStoreCoordinator,
            concurrencyType: .mainQueueConcurrencyType
        )
        failing.failsFetches = false
        let notificationCenter = NotificationCenter()
        let viewModel = ConversationListViewModel(
            dependencies: .forTesting(stack: stack, viewContext: viewContext, notificationCenter: notificationCenter),
            windowProvider: ConversationWindowProvider(
                configuration: ConversationListWindowConfiguration(
                    initialLimit: 2,
                    pageSize: 1,
                    preloadThreshold: 1,
                    contactFilterCandidateMultiplier: 5
                )
            )
        )
        viewModel.onAppear(in: failing)
        failing.failsFetches = true
        viewModel.loadMoreIfNeeded(currentItem: viewModel.filteredConversationItems[1])
        XCTAssertEqual(failing.failedFetches, 1, "Precondition: the page failed and owes a reload")

        notificationCenter.post(name: .syncCompleted, object: nil)
        await waitUntil { failing.failedFetches >= 2 }

        XCTAssertEqual(filteredConversationIDs(in: viewModel), [alice.objectID, bob.objectID])
        failing.failsFetches = false
        let last = try XCTUnwrap(viewModel.filteredConversationItems.last, "The window is gone")
        viewModel.loadMoreIfNeeded(currentItem: last)
        XCTAssertEqual(
            filteredConversationIDs(in: viewModel),
            [alice.objectID, bob.objectID, carol.objectID],
            "Paging is still open"
        )
    }

    /// A page under a search fails. The page is the search's in-memory scan begun after the
    /// edge, off the main thread on the list's scan context (conversation-list-ui#2), and its
    /// failure is the page's, outside a query change. The search's rows stay on screen, the
    /// limit is put back, and the next sync's end owes and makes the reload with paging open
    /// (architecture review 2026-11, conversation-list-ui#6; PR 545's review).
    // Revert-check: `windowReloadOwed = true` in `finishScan`'s failure branch (the failed
    // page owes no reload, which the assertion after it reads, and the sync's end reads
    // nothing). The last assertion alone would not catch it: a failed page never closes the
    // edge, so paging is open again either way (the keyset pages' review).
    // HONEST SCOPE: a scripted fetch error, not real SQLite I/O.
    func testFailedPagingFetchUnderASearch_keepsTheSearchsRows_andPagesAgainAfterTheNextSync() async throws {
        let first = makeConversation(name: "Alice", snippet: "project one", date: 400)
        _ = makeConversation(name: "Bob", snippet: "lunch", date: 300)
        let second = makeConversation(name: "Carol", snippet: "project two", date: 200)
        let third = makeConversation(name: "Dave", snippet: "project three", date: 100)
        try viewContext.save()
        let failingScan = EntityFetchFailingContext(
            failingEntityName: "Conversation",
            coordinator: stack.persistentContainer.persistentStoreCoordinator
        )
        failingScan.failsFetches = false
        let notificationCenter = NotificationCenter()
        let viewModel = ConversationListViewModel(
            dependencies: .forTesting(
                stack: stack,
                viewContext: viewContext,
                notificationCenter: notificationCenter,
                searchService: ConversationSearchService(debounceInterval: 10_000_000)
            ),
            windowProvider: ConversationWindowProvider(
                configuration: ConversationListWindowConfiguration(
                    initialLimit: 2,
                    pageSize: 1,
                    preloadThreshold: 1,
                    contactFilterCandidateMultiplier: 5
                )
            ),
            makeScanContext: { failingScan }
        )
        viewModel.onAppear(in: viewContext)
        viewModel.searchText = "project"
        await waitForFilteredConversationIDs([first.objectID, second.objectID], in: viewModel)

        failingScan.failsFetches = true
        let failuresBeforeThePage = failingScan.failedFetches
        viewModel.loadMoreIfNeeded(currentItem: viewModel.filteredConversationItems[1])
        await viewModel.latestScanTask?.value

        XCTAssertEqual(failingScan.failedFetches, failuresBeforeThePage + 1, "Precondition: the page's scan failed")
        XCTAssertEqual(
            filteredConversationIDs(in: viewModel),
            [first.objectID, second.objectID],
            "A failed page under a search keeps the search's rows on screen"
        )
        XCTAssertTrue(viewModel.windowReloadOwed, "The failed page owes a reload")

        failingScan.failsFetches = false
        let fetchesBeforeTheRetry = failingScan.succeededFetches
        notificationCenter.post(name: .syncCompleted, object: nil)
        await waitUntil { failingScan.succeededFetches > fetchesBeforeTheRetry }
        await viewModel.latestScanTask?.value

        XCTAssertFalse(viewModel.windowReloadOwed, "The sync's end made the owed reload")
        XCTAssertEqual(filteredConversationIDs(in: viewModel), [first.objectID, second.objectID])
        let last = try XCTUnwrap(viewModel.filteredConversationItems.last, "The search's rows are gone")
        viewModel.loadMoreIfNeeded(currentItem: last)
        await waitForFilteredConversationIDs([first.objectID, second.objectID, third.objectID], in: viewModel)
    }

    /// A sibling save moves a row from outside the window to the top, and the list's read
    /// of that save fails. Pages read only past the edge, so nothing would bring the row in
    /// before it changed again; the failed read owes a reload, which the sync's end makes
    /// (PR 545's review).
    // Revert-check: `noteLiveChangeNotRead()` in `conversationsToApply`'s first-read catch
    // (the row stays missing after the sync's end).
    func testFailedReadOfASiblingSave_owesAReload_thatBringsTheMovedRowIn() async throws {
        let alice = makeConversation(name: "Alice", snippet: "alpha", date: 300)
        let bob = makeConversation(name: "Bob", snippet: "beta", date: 200)
        let carol = makeConversation(name: "Carol", snippet: "gamma", date: 100)
        try viewContext.save()
        let failing = EntityFetchFailingContext(
            failingEntityName: "Conversation",
            coordinator: stack.persistentContainer.persistentStoreCoordinator,
            concurrencyType: .mainQueueConcurrencyType
        )
        failing.failsFetches = false
        let notificationCenter = NotificationCenter()
        let viewModel = ConversationListViewModel(
            // Launch passes settled: the `.syncCompleted` posted below re-arms them, and
            // their saves would refresh the row with no reload owed.
            dependencies: .forTesting(
                stack: stack,
                viewContext: viewContext,
                migrationFlags: InMemoryMigrationFlagStore.withConversationListLaunchPassesDone(),
                notificationCenter: notificationCenter
            ),
            windowProvider: ConversationWindowProvider(
                configuration: ConversationListWindowConfiguration(
                    initialLimit: 2,
                    pageSize: 1,
                    preloadThreshold: 1,
                    contactFilterCandidateMultiplier: 5
                )
            )
        )
        viewModel.onAppear(in: failing)
        XCTAssertEqual(filteredConversationIDs(in: viewModel), [alice.objectID, bob.objectID])

        failing.failsFetches = true
        let carolID = carol.objectID
        let background = stack.newBackgroundContext()
        try await background.perform {
            let row = try XCTUnwrap(background.existingObject(with: carolID) as? Conversation)
            row.lastMessageDate = Date(timeIntervalSince1970: 400)
            try background.save()
        }
        await waitUntil { failing.failedFetches >= 1 }
        XCTAssertEqual(filteredConversationIDs(in: viewModel), [alice.objectID, bob.objectID])

        failing.failsFetches = false
        notificationCenter.post(name: .syncCompleted, object: nil)
        await waitForFilteredConversationIDs([carol.objectID, alice.objectID], in: viewModel)
    }

    /// A window Person is renamed and the list's fetch of the rows that show the name fails:
    /// the reload that failure owes shows the new name at the sync's end.
    // Revert-check: `noteLiveChangeNotRead()` in `conversationsAffectedByPersonChanges`'
    // catch (the row keeps the old name after the sync's end).
    // HONEST SCOPE: the third catch, after `conversationsToApply`'s participant prefetch,
    // has no test of its own: a failing context fails the first read before it.
    func testFailedFetchForAPersonChange_owesAReload_thatShowsTheNewName() async throws {
        let person = PersonBuilder().withEmail("pat@example.com").withDisplayName("Pat").build(in: viewContext)
        let row = makeConversation(name: "Pat", snippet: "alpha", date: 300, participant: person)
        try viewContext.save()
        let failing = EntityFetchFailingContext(
            failingEntityName: "Conversation",
            coordinator: stack.persistentContainer.persistentStoreCoordinator,
            concurrencyType: .mainQueueConcurrencyType
        )
        failing.failsFetches = false
        let notificationCenter = NotificationCenter()
        let viewModel = ConversationListViewModel(
            // Launch passes settled: the `.syncCompleted` posted below re-arms them, and
            // their saves would refresh the row with no reload owed.
            dependencies: .forTesting(
                stack: stack,
                viewContext: viewContext,
                migrationFlags: InMemoryMigrationFlagStore.withConversationListLaunchPassesDone(),
                notificationCenter: notificationCenter
            )
        )
        viewModel.onAppear(in: failing)
        XCTAssertEqual(filteredConversationIDs(in: viewModel), [row.objectID])

        failing.failsFetches = true
        let observedPerson = try XCTUnwrap(failing.existingObject(with: person.objectID) as? Person)
        observedPerson.displayName = "Pat Smith"
        failing.processPendingChanges()
        XCTAssertEqual(failing.failedFetches, 1, "Precondition: the rows' fetch failed")
        XCTAssertEqual(viewModel.filteredConversationItems.first?.snapshot.participantDisplayNames.map(\.displayName), ["Pat"])

        failing.failsFetches = false
        notificationCenter.post(name: .syncCompleted, object: nil)
        await waitUntil {
            viewModel.filteredConversationItems.first?.snapshot.participantDisplayNames.map(\.displayName) == ["Pat Smith"]
        }
    }

    // The first fetch failing leaves the list empty but not final: no latch, and the next
    // sync's end fills it.
    // Revert-check: as above; with `[]` for the error the latch closed on the empty first
    // window and the sync's end reloaded nothing.
    func testFailedFirstFetch_isNotFinal_andTheNextSyncFillsTheList() async throws {
        let alice = makeConversation(name: "Alice", snippet: "alpha", date: 300)
        let bob = makeConversation(name: "Bob", snippet: "beta", date: 200)
        try viewContext.save()
        let failing = EntityFetchFailingContext(
            failingEntityName: "Conversation",
            coordinator: stack.persistentContainer.persistentStoreCoordinator,
            concurrencyType: .mainQueueConcurrencyType
        )
        let notificationCenter = NotificationCenter()
        let viewModel = ConversationListViewModel(
            dependencies: .forTesting(stack: stack, viewContext: viewContext, notificationCenter: notificationCenter)
        )

        viewModel.onAppear(in: failing)

        XCTAssertEqual(filteredConversationIDs(in: viewModel), [])
        XCTAssertGreaterThanOrEqual(failing.failedFetches, 1)

        failing.failsFetches = false
        notificationCenter.post(name: .syncCompleted, object: nil)

        await waitForFilteredConversationIDs([alice.objectID, bob.objectID], in: viewModel)
    }

    /// After a failed first fetch the window is blank and knows no prefix, so it admits no
    /// row; a sibling save of rows it cannot admit must still ask the owed backfill again,
    /// as every merged save that touches the list does, rather than leave the list blank
    /// through a long sync's page saves until the sync ends (PR 537's review).
    // Revert-check: `.outside` rows going to the store in `conversationsToApply` (answered
    // as nothing, the apply returns at once and the list stays blank).
    func testFailedFirstFetch_aSiblingSaveOfRowsOutsideTheWindow_stillFillsTheList() async throws {
        let alice = makeConversation(name: "Alice", snippet: "alpha", date: 300)
        let bob = makeConversation(name: "Bob", snippet: "beta", date: 200)
        try viewContext.save()
        let failing = EntityFetchFailingContext(
            failingEntityName: "Conversation",
            coordinator: stack.persistentContainer.persistentStoreCoordinator,
            concurrencyType: .mainQueueConcurrencyType
        )
        let viewModel = ConversationListViewModel(
            dependencies: .forTesting(stack: stack, viewContext: viewContext, notificationCenter: NotificationCenter())
        )
        viewModel.onAppear(in: failing)
        XCTAssertEqual(filteredConversationIDs(in: viewModel), [])
        failing.failsFetches = false

        let bobID = bob.objectID
        let background = stack.newBackgroundContext()
        try await background.perform {
            let row = try XCTUnwrap(background.existingObject(with: bobID) as? Conversation)
            row.snippet = "beta, again"
            try background.save()
        }

        await waitForFilteredConversationIDs([alice.objectID, bob.objectID], in: viewModel)
    }

    func testApplyConversationChanges_updatesSnippetAndUnreadWithoutDisturbingUnrelatedItems() throws {
        let alice = makeConversation(name: "Alice", snippet: "alpha", date: 300)
        let bob = makeConversation(name: "Bob", snippet: "beta", date: 200)
        let carol = makeConversation(name: "Carol", snippet: "gamma", date: 100)
        try viewContext.save()

        let viewModel = makeViewModel()
        viewModel.onAppear(in: viewContext)
        let initialItems = viewModel.filteredConversationItems

        bob.snippet = "updated beta"
        bob.inboxUnreadCount = 3
        viewModel.applyConversationChanges(updatedConversations: [bob])

        XCTAssertEqual(filteredConversationIDs(in: viewModel), [alice.objectID, bob.objectID, carol.objectID])
        XCTAssertEqual(viewModel.filteredConversationItems[1].snapshot.snippet, "updated beta")
        XCTAssertEqual(viewModel.filteredConversationItems[1].snapshot.inboxUnreadCount, 3)
        XCTAssertEqual(viewModel.filteredConversationItems[0], initialItems[0])
        XCTAssertEqual(viewModel.filteredConversationItems[2], initialItems[2])
        XCTAssertNotEqual(viewModel.filteredConversationItems[1], initialItems[1])
    }

    func testApplyConversationChanges_movesConversationToTopAfterNewMessage() throws {
        let alice = makeConversation(name: "Alice", snippet: "alpha", date: 300)
        let bob = makeConversation(name: "Bob", snippet: "beta", date: 200)
        let carol = makeConversation(name: "Carol", snippet: "gamma", date: 100)
        try viewContext.save()

        let viewModel = makeViewModel()
        viewModel.onAppear(in: viewContext)

        bob.lastMessageDate = Date(timeIntervalSince1970: 400)
        bob.snippet = "newest message"
        viewModel.applyConversationChanges(updatedConversations: [bob])

        XCTAssertEqual(filteredConversationIDs(in: viewModel), [bob.objectID, alice.objectID, carol.objectID])
    }

    func testApplyConversationChanges_reordersForPinAndUnpin() throws {
        let alice = makeConversation(name: "Alice", snippet: "alpha", date: 300)
        let bob = makeConversation(name: "Bob", snippet: "beta", date: 200)
        try viewContext.save()

        let viewModel = makeViewModel()
        viewModel.onAppear(in: viewContext)

        bob.pinned = true
        viewModel.applyConversationChanges(updatedConversations: [bob])
        XCTAssertEqual(filteredConversationIDs(in: viewModel), [bob.objectID, alice.objectID])

        bob.pinned = false
        viewModel.applyConversationChanges(updatedConversations: [bob])
        XCTAssertEqual(filteredConversationIDs(in: viewModel), [alice.objectID, bob.objectID])
    }

    func testApplyConversationChanges_handlesArchiveAndUnarchive() throws {
        let alice = makeConversation(name: "Alice", snippet: "alpha", date: 300)
        let bob = makeConversation(name: "Bob", snippet: "beta", date: 200)
        try viewContext.save()

        let viewModel = makeViewModel()
        viewModel.onAppear(in: viewContext)
        viewModel.toggleSelection(for: bob.objectID)

        bob.archivedAt = Date(timeIntervalSince1970: 500)
        viewModel.applyConversationChanges(updatedConversations: [bob])
        XCTAssertEqual(filteredConversationIDs(in: viewModel), [alice.objectID])
        // An archived row leaves the selection with the window.
        XCTAssertTrue(viewModel.selectedConversationIDs.isEmpty)

        bob.archivedAt = nil
        bob.lastMessageDate = Date(timeIntervalSince1970: 400)
        viewModel.applyConversationChanges(updatedConversations: [bob])
        XCTAssertEqual(filteredConversationIDs(in: viewModel), [bob.objectID, alice.objectID])
    }

    func testApplyConversationChanges_handlesDeleteWithoutDisturbingUnrelatedRows() throws {
        let alice = makeConversation(name: "Alice", snippet: "alpha", date: 300)
        let bob = makeConversation(name: "Bob", snippet: "beta", date: 200)
        let carol = makeConversation(name: "Carol", snippet: "gamma", date: 100)
        try viewContext.save()

        let viewModel = makeViewModel()
        viewModel.onAppear(in: viewContext)
        let initialItems = viewModel.filteredConversationItems
        viewModel.toggleSelection(for: bob.objectID)

        viewModel.applyConversationChanges(deletedIDs: [bob.objectID])

        XCTAssertEqual(filteredConversationIDs(in: viewModel), [alice.objectID, carol.objectID])
        XCTAssertEqual(viewModel.filteredConversationItems[0], initialItems[0])
        XCTAssertEqual(viewModel.filteredConversationItems[1], initialItems[2])
        // A deleted row leaves the selection with the window.
        XCTAssertTrue(viewModel.selectedConversationIDs.isEmpty)
    }

    func testOnAppearFetchesBoundedInitialWindowFromStoreAndExpandsNearEnd() throws {
        let carol = makeConversation(name: "Carol", snippet: "gamma", date: 100)
        let alice = makeConversation(name: "Alice", snippet: "alpha", date: 300)
        let bob = makeConversation(name: "Bob", snippet: "beta", date: 200)
        try viewContext.save()

        let viewModel = makeViewModel(
            windowProvider: ConversationWindowProvider(
                configuration: ConversationListWindowConfiguration(
                    initialLimit: 2,
                    pageSize: 1,
                    preloadThreshold: 1,
                    contactFilterCandidateMultiplier: 5
                )
            )
        )

        viewModel.onAppear(in: viewContext)
        XCTAssertEqual(filteredConversationIDs(in: viewModel), [alice.objectID, bob.objectID])

        let lastVisibleItem = try XCTUnwrap(viewModel.filteredConversationItems.last)
        viewModel.loadMoreIfNeeded(currentItem: lastVisibleItem)

        XCTAssertEqual(filteredConversationIDs(in: viewModel), [alice.objectID, bob.objectID, carol.objectID])

        viewModel.onAppear(in: viewContext)
        XCTAssertEqual(filteredConversationIDs(in: viewModel), [alice.objectID, bob.objectID, carol.objectID])
    }

    func testEqualTimestampWindowUsesStableIDAcrossExpansionLiveInsertAndReappearance() throws {
        let earliestID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000000"))
        let firstSavedID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000004"))
        let secondSavedID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000008"))
        let lastSavedID = try XCTUnwrap(UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF"))
        let sharedDate = Date(timeIntervalSince1970: 300)

        // createdAt: see makeConversation — shields message-less fixtures
        // from the launch repair's stranded-shell sweep.
        let lastSaved = ConversationBuilder()
            .withId(lastSavedID)
            .withDisplayName("Last")
            .withLastMessageDate(sharedDate)
            .withCreatedAt(Date())
            .visible()
            .build(in: viewContext)
        let firstSaved = ConversationBuilder()
            .withId(firstSavedID)
            .withDisplayName("First")
            .withLastMessageDate(sharedDate)
            .withCreatedAt(Date())
            .visible()
            .build(in: viewContext)
        let secondSaved = ConversationBuilder()
            .withId(secondSavedID)
            .withDisplayName("Second")
            .withLastMessageDate(sharedDate)
            .withCreatedAt(Date())
            .visible()
            .build(in: viewContext)
        try viewContext.save()

        let viewModel = makeViewModel(
            windowProvider: ConversationWindowProvider(
                configuration: ConversationListWindowConfiguration(
                    initialLimit: 2,
                    pageSize: 1,
                    preloadThreshold: 1,
                    contactFilterCandidateMultiplier: 5
                )
            )
        )

        viewModel.onAppear(in: viewContext)
        XCTAssertEqual(
            filteredConversationIDs(in: viewModel),
            [firstSaved.objectID, secondSaved.objectID]
        )

        let lastVisibleItem = try XCTUnwrap(viewModel.filteredConversationItems.last)
        viewModel.loadMoreIfNeeded(currentItem: lastVisibleItem)
        XCTAssertEqual(
            filteredConversationIDs(in: viewModel),
            [firstSaved.objectID, secondSaved.objectID, lastSaved.objectID]
        )

        // Appearing again keeps the window and reads nothing (conversation-list-ui#3); the
        // read a re-appearance used to make is asked of the provider beside it, so the SQL
        // order's tie-break is still checked against the window's.
        viewModel.onAppear(in: viewContext)
        XCTAssertEqual(
            filteredConversationIDs(in: viewModel),
            [firstSaved.objectID, secondSaved.objectID, lastSaved.objectID]
        )
        XCTAssertEqual(try freshWindowIDs(limit: 3), [firstSaved.objectID, secondSaved.objectID, lastSaved.objectID])

        let pendingFirst = ConversationBuilder()
            .withId(earliestID)
            .withDisplayName("Pending first")
            .withLastMessageDate(sharedDate)
            .visible()
            .build(in: viewContext)
        viewModel.applyConversationChanges(updatedConversations: [pendingFirst])
        XCTAssertEqual(
            filteredConversationIDs(in: viewModel),
            [pendingFirst.objectID, firstSaved.objectID, secondSaved.objectID]
        )

        viewModel.onAppear(in: viewContext)
        XCTAssertEqual(
            filteredConversationIDs(in: viewModel),
            [pendingFirst.objectID, firstSaved.objectID, secondSaved.objectID]
        )
        XCTAssertEqual(try freshWindowIDs(limit: 3), [pendingFirst.objectID, firstSaved.objectID, secondSaved.objectID])
    }

    /// A row whose sender is known to the list only by their Contacts card's name is found
    /// by that name: the stored title is the sender's header name, here the bare address,
    /// and a Contacts lookup writes no card name into it (architecture review 2026-11,
    /// contacts-person#4). The search asks Contacts for the cards whose name contains the
    /// text and matches their conversations too.
    // Revert-check: the `ANY participants.person.email IN %@` term in
    // `ConversationWindowProvider`'s search predicate (the row never reaches the
    // candidates), the `hasParticipant(of:in:)` term in `ConversationVisibilityRule.matchesSearch`
    // (the candidate is refused in memory), and `onCardAddressesChange` in `bindFiltering`
    // (the list is not read again once the card lookup answers).
    func testSearch_findsARowByItsContactCardName() async throws {
        let bob = PersonBuilder().withEmail("bob@x.example").build(in: viewContext)
        let bobChat = makeConversation(name: "bob@x.example", snippet: "lunch?", date: 300, participant: bob)
        _ = makeConversation(name: "Alice", snippet: "hello", date: 200)
        try viewContext.save()
        let viewModel = makeViewModel(
            searchService: ConversationSearchService(
                debounceInterval: 10_000_000,
                cardAddressLookup: { query in
                    query.localizedCaseInsensitiveContains("smith") ? ["bob@x.example"] : []
                }
            )
        )
        viewModel.onAppear(in: viewContext)

        viewModel.searchText = "Smith"

        await waitForFilteredConversationIDs([bobChat.objectID], in: viewModel)
    }

    /// A conversation a search matches through a Contacts card's name alone, past the first
    /// window: the page under the search must ask for the card's conversations too, as the
    /// window does, or paging never reaches it (this change's review: dropping the card
    /// addresses from the page left every test passing).
    // Revert-check: `searchCardAddresses: cardAddresses` in `startScan`'s call of the scan
    // (the pages end after the title matches).
    func testSearchPages_reachACardsConversationPastTheFirstWindow() async throws {
        let bob = PersonBuilder().withEmail("bob@x.example").build(in: viewContext)
        let titleMatches = (0..<3).map { index in
            makeConversation(name: "Smith report \(index)", snippet: "weekly", date: TimeInterval(500 - index))
        }
        let bobChat = makeConversation(name: "bob@x.example", snippet: "lunch?", date: 300, participant: bob)
        _ = makeConversation(name: "Alice", snippet: "hello", date: 200)
        try viewContext.save()
        let viewModel = makeViewModel(
            searchService: ConversationSearchService(
                debounceInterval: 10_000_000,
                cardAddressLookup: { query in
                    query.localizedCaseInsensitiveContains("smith") ? ["bob@x.example"] : []
                }
            ),
            windowProvider: ConversationWindowProvider(
                configuration: ConversationListWindowConfiguration(
                    initialLimit: 2,
                    pageSize: 1,
                    preloadThreshold: 1,
                    contactFilterCandidateMultiplier: 5
                )
            )
        )
        viewModel.onAppear(in: viewContext)
        viewModel.searchText = "Smith"
        await waitForFilteredConversationIDs([titleMatches[0].objectID, titleMatches[1].objectID], in: viewModel)
        // The card lookup answers after the first reload; its second reload is the same window.
        await waitUntil { viewModel.searchService.cardAddresses == ["bob@x.example"] }
        await viewModel.latestScanTask?.value

        // Each page is scanned off the main thread, and lands before the next is asked for.
        for _ in 0..<3 {
            let last = try XCTUnwrap(viewModel.filteredConversationItems.last)
            viewModel.loadMoreIfNeeded(currentItem: last)
            await viewModel.latestScanTask?.value
        }

        XCTAssertEqual(
            filteredConversationIDs(in: viewModel),
            titleMatches.map(\.objectID) + [bobChat.objectID]
        )
    }

    func testSearchFetchesMatchingConversationOutsideCurrentWindow() async throws {
        let alice = makeConversation(name: "Alice", snippet: "alpha", date: 300)
        let bob = makeConversation(name: "Bob", snippet: "beta", date: 200)
        let carol = makeConversation(name: "Carol", snippet: "needle", date: 100)
        try viewContext.save()

        let viewModel = makeViewModel(
            searchService: ConversationSearchService(debounceInterval: 10_000_000),
            windowProvider: ConversationWindowProvider(
                configuration: ConversationListWindowConfiguration(
                    initialLimit: 2,
                    pageSize: 1,
                    preloadThreshold: 1,
                    contactFilterCandidateMultiplier: 5
                )
            )
        )

        viewModel.onAppear(in: viewContext)
        XCTAssertEqual(filteredConversationIDs(in: viewModel), [alice.objectID, bob.objectID])

        viewModel.searchText = "needle"
        await waitForFilteredConversationIDs([carol.objectID], in: viewModel)
    }

    // Revert-check: the `matches(conversation)` check in `scanStoredRows`' candidate loop —
    // without it the scan's limit fills with the SQL-only fullwidth candidates (CONTAINS[cd]
    // matches them; the in-memory match rejects them), the composition's second check drops
    // them, and the José variants are never reached (run 2026-11-29). The routing that sends
    // a search to the scan (`ConversationFilter.needsInMemoryCandidateScan(hasSearchText:)`
    // returning true under search) is no longer this test's revert: since the off-main scan,
    // a search sent to the synchronous fetch is refused there (`requireExactQuery`, an
    // assertion that traps a Debug test host; not run).
    func testSearchVariantsSurviveBoundedCandidatePagingReappearanceAndExpansion() async throws {
        stack = TestCoreDataStack(storeKind: .sqlite)
        viewContext = stack.makeMainQueueViewContext()

        for index in 0..<10 {
            let compatibilityMatch = makeConversation(
                name: "ＪＯＳＥ Compatibility \(index)",
                snippet: "SQL-only candidate",
                date: TimeInterval(1_000 - index)
            )
            compatibilityMatch.inboxUnreadCount = 1
        }

        let newestVariant = makeConversation(name: "José Newest", snippet: "variant", date: 300)
        let olderVariant = makeConversation(name: "José Older", snippet: "variant", date: 200)
        let exactMatch = makeConversation(name: "Jose Exact", snippet: "exact", date: 100)
        newestVariant.inboxUnreadCount = 1
        olderVariant.inboxUnreadCount = 1
        exactMatch.inboxUnreadCount = 1
        try viewContext.save()

        let rawCandidateRequest = Conversation.fetchRequest()
        rawCandidateRequest.predicate = NSPredicate(format: "displayName CONTAINS[cd] %@", "Jose")
        rawCandidateRequest.sortDescriptors = [
            NSSortDescriptor(keyPath: \Conversation.lastMessageDate, ascending: false)
        ]
        rawCandidateRequest.fetchLimit = 2
        let rawCandidates = try viewContext.fetch(rawCandidateRequest)
        XCTAssertEqual(
            rawCandidates.compactMap(\.displayName),
            ["ＪＯＳＥ Compatibility 0", "ＪＯＳＥ Compatibility 1"]
        )

        let viewModel = makeViewModel(
            searchService: ConversationSearchService(debounceInterval: 10_000_000),
            windowProvider: ConversationWindowProvider(
                configuration: ConversationListWindowConfiguration(
                    initialLimit: 2,
                    pageSize: 1,
                    preloadThreshold: 1,
                    contactFilterCandidateMultiplier: 5
                )
            )
        )

        viewModel.onAppear(in: viewContext)
        viewModel.searchText = "Jose"

        await waitForFilteredConversationIDs(
            [newestVariant.objectID, olderVariant.objectID],
            in: viewModel
        )

        // Appearing again keeps the window and reads nothing (conversation-list-ui#3), so
        // the bounded candidate paging is checked by the read a re-appearance used to make:
        // the same search, fetched again.
        viewModel.onDisappear()
        viewModel.onAppear(in: viewContext)
        XCTAssertEqual(
            filteredConversationIDs(in: viewModel),
            [newestVariant.objectID, olderVariant.objectID]
        )
        let rule = viewModel.filterService.visibilityRule(searchText: "Jose")
        let freshRead = try await ConversationWindowProvider(
            configuration: ConversationListWindowConfiguration(
                initialLimit: 2,
                pageSize: 1,
                preloadThreshold: 1,
                contactFilterCandidateMultiplier: 5
            )
        ).scannedWindow(
            in: viewContext,
            limit: 2,
            searchText: "Jose",
            filter: .all,
            scanMatches: { rule.matches($0) }
        ).rows
        XCTAssertEqual(freshRead.map(\.objectID), [newestVariant.objectID, olderVariant.objectID])

        // A search's page is scanned off the main thread, and lands later.
        let lastVisibleItem = try XCTUnwrap(viewModel.filteredConversationItems.last)
        viewModel.loadMoreIfNeeded(currentItem: lastVisibleItem)
        await waitForFilteredConversationIDs(
            [newestVariant.objectID, olderVariant.objectID, exactMatch.objectID],
            in: viewModel
        )

        viewModel.currentFilter = .unread
        await waitForFilteredConversationIDs(
            [newestVariant.objectID, olderVariant.objectID],
            in: viewModel
        )

        let lastUnreadItem = try XCTUnwrap(viewModel.filteredConversationItems.last)
        viewModel.loadMoreIfNeeded(currentItem: lastUnreadItem)
        await waitForFilteredConversationIDs(
            [newestVariant.objectID, olderVariant.objectID, exactMatch.objectID],
            in: viewModel
        )
    }

    /// Under All the contact set is read by nothing, so a list that appears (on iPhone,
    /// each pop back from a chat) walks no address book; the switch to the Contacts
    /// filter reads it then (architecture review 2026-11, contacts-person#5).
    // Revert-check: `guard self.filterService.currentFilter.requiresContactCache` in
    // `onAppear`'s deferred setup (the first appearance reads the set: one read in total,
    // as the second finds it loaded).
    func testOnAppear_underAll_readsNoContactSet() async throws {
        _ = makeConversation(name: "Alice", snippet: "hello", date: 300)
        try viewContext.save()
        let reads = ContactSetReadCounter()
        let filterService = ConversationFilterService(contactEmailLoader: { _ in
            reads.increment()
            return []
        })
        let viewModel = makeViewModel(filterService: filterService)

        viewModel.onAppear(in: viewContext)
        // The deferred setup runs 0.5 s after the appearance; wait past it.
        try await Task.sleep(nanoseconds: 900_000_000)
        viewModel.onAppear(in: viewContext)
        try await Task.sleep(nanoseconds: 900_000_000)

        XCTAssertEqual(viewModel.currentFilter, .all)
        XCTAssertEqual(reads.count, 0)
    }

    // Revert-check: ConversationWindowProvider.scanStoredRows' reading past its first chunk
    // (returning after the first chunk in place of reading the next) — the contact match
    // sits in the second chunk of candidates, so stopping after the first leaves it unfound.
    func testContactFilterFetchesPastFirstCandidateBatch() async throws {
        let contactEmail = "contact@example.com"

        for index in 0..<10 {
            let person = PersonBuilder()
                .withEmail("other\(index)@example.com")
                .build(in: viewContext)
            _ = makeConversation(
                name: "Other \(index)",
                snippet: "not a contact",
                date: TimeInterval(300 - index),
                participant: person
            )
        }

        let contactPerson = PersonBuilder()
            .withEmail(contactEmail)
            .build(in: viewContext)
        let contactConversation = makeConversation(
            name: "Contact",
            snippet: "older match",
            date: 100,
            participant: contactPerson
        )
        try viewContext.save()

        let filterService = ConversationFilterService(
            contactEmailLoader: { _ in [EmailNormalizer.normalize(contactEmail)] }
        )
        filterService.loadContactsCache()
        await waitUntil {
            filterService.contactEmailsCache.contains(EmailNormalizer.normalize(contactEmail))
        }

        let viewModel = makeViewModel(
            filterService: filterService,
            windowProvider: ConversationWindowProvider(
                configuration: ConversationListWindowConfiguration(
                    initialLimit: 2,
                    pageSize: 1,
                    preloadThreshold: 1,
                    contactFilterCandidateMultiplier: 5
                )
            )
        )

        viewModel.onAppear(in: viewContext)
        viewModel.currentFilter = .contacts

        // The contact filter's window is scanned off the main thread, and lands later.
        await waitForFilteredConversationIDs([contactConversation.objectID], in: viewModel)
    }

    func testUnreadFilterFetchesMatchingConversationOutsideInitialWindow() throws {
        for index in 0..<10 {
            _ = makeConversation(
                name: "Read \(index)",
                snippet: "already read",
                date: TimeInterval(300 - index)
            )
        }

        let unreadConversation = makeConversation(name: "Unread", snippet: "needs attention", date: 100)
        unreadConversation.inboxUnreadCount = 2
        try viewContext.save()

        let viewModel = makeViewModel(
            windowProvider: ConversationWindowProvider(
                configuration: ConversationListWindowConfiguration(
                    initialLimit: 2,
                    pageSize: 1,
                    preloadThreshold: 1,
                    contactFilterCandidateMultiplier: 5
                )
            )
        )

        viewModel.onAppear(in: viewContext)
        XCTAssertFalse(filteredConversationIDs(in: viewModel).contains(unreadConversation.objectID))

        viewModel.currentFilter = .unread

        XCTAssertEqual(filteredConversationIDs(in: viewModel), [unreadConversation.objectID])
    }

    func testApplyConversationChangesBackfillsAfterVisibleWindowIsArchived() throws {
        let alice = makeConversation(name: "Alice", snippet: "alpha", date: 300)
        let bob = makeConversation(name: "Bob", snippet: "beta", date: 200)
        let carol = makeConversation(name: "Carol", snippet: "gamma", date: 100)
        try viewContext.save()

        let viewModel = makeViewModel(
            windowProvider: ConversationWindowProvider(
                configuration: ConversationListWindowConfiguration(
                    initialLimit: 2,
                    pageSize: 1,
                    preloadThreshold: 1,
                    contactFilterCandidateMultiplier: 5
                )
            )
        )

        viewModel.onAppear(in: viewContext)
        XCTAssertEqual(filteredConversationIDs(in: viewModel), [alice.objectID, bob.objectID])

        alice.archivedAt = Date(timeIntervalSince1970: 400)
        bob.archivedAt = Date(timeIntervalSince1970: 400)
        viewModel.applyConversationChanges(updatedConversations: [alice, bob])

        XCTAssertEqual(filteredConversationIDs(in: viewModel), [carol.objectID])
    }

    // Revert-check: `edge = .open(after: visibleItems.last?.sortKey)` in
    // `ConversationListStore.trimVisibleItems(to:)`. Without it the short initial window
    // stays complete and loadMoreIfNeeded bails at its first guard, leaving the list
    // stuck at 2 rows even though the store now holds 3. The selection assertion
    // additionally pins that a trimmed row leaves the selection
    // (publishVisibleItems → ConversationSelectionService.retainSelection(within:)).
    func testApplyConversationChanges_trimAfterShortInitialWindow_reopensPaging() throws {
        // Initial limit 2; one saved row makes the initial window short.
        let carol = makeConversation(name: "Carol", snippet: "gamma", date: 100)
        try viewContext.save()

        let viewModel = makeViewModel(
            windowProvider: ConversationWindowProvider(
                configuration: ConversationListWindowConfiguration(
                    initialLimit: 2,
                    pageSize: 1,
                    preloadThreshold: 1,
                    contactFilterCandidateMultiplier: 5
                )
            )
        )

        viewModel.onAppear(in: viewContext)
        XCTAssertEqual(filteredConversationIDs(in: viewModel), [carol.objectID])
        viewModel.toggleSelection(for: carol.objectID)

        // Two newer live inserts on the observed context (pending, not saved, so
        // their objectIDs stay stable for the assertions below): objectsDidChange
        // drives applyConversationChanges, which upserts both and trims the
        // window back to the limit, dropping Carol off the tail.
        let alice = makeConversation(name: "Alice", snippet: "alpha", date: 300)
        let bob = makeConversation(name: "Bob", snippet: "beta", date: 200)
        viewContext.processPendingChanges()
        XCTAssertEqual(filteredConversationIDs(in: viewModel), [alice.objectID, bob.objectID])
        // The trimmed row leaves the selection with the window.
        XCTAssertTrue(viewModel.selectedConversationIDs.isEmpty)

        // Pre-fix this stopped at [alice, bob]: the flag still claimed the whole
        // window was loaded, so the trimmed row was unreachable until a re-appear.
        let lastVisibleItem = try XCTUnwrap(viewModel.filteredConversationItems.last)
        viewModel.loadMoreIfNeeded(currentItem: lastVisibleItem)
        XCTAssertEqual(
            filteredConversationIDs(in: viewModel),
            [alice.objectID, bob.objectID, carol.objectID]
        )
    }

    /// An old pinned row at the top of a full, incomplete window is unpinned, so it sorts by
    /// its old date, past rows the window never loaded. The window must still be what a
    /// fresh fetch would show. Before, the row stayed at the window's end ahead of those
    /// rows, and only a later full reload healed the gap (architecture review 2026-11,
    /// conversation-list-ui#3).
    // Revert-check: `.leaves` in `ConversationListStore.admittance(of:isSourceConversation:)`
    // for a row the window holds (answering `.admitted` shows [Alice, Bob, Old]).
    func testUnpinningAnOldRow_pastTheWindow_keepsTheWindowAFreshFetchsPrefix() throws {
        let old = ConversationBuilder()
            .withDisplayName("Old")
            .withSnippet("pinned long ago")
            .visible()
            .setPinned()
            .withLastMessageDate(Date(timeIntervalSince1970: 1))
            .withCreatedAt(Date())
            .build(in: viewContext)
        let alice = makeConversation(name: "Alice", snippet: "alpha", date: 300)
        let bob = makeConversation(name: "Bob", snippet: "beta", date: 200)
        let carol = makeConversation(name: "Carol", snippet: "gamma", date: 100)
        try viewContext.save()
        let windowProvider = ConversationWindowProvider(
            configuration: ConversationListWindowConfiguration(
                initialLimit: 3,
                pageSize: 1,
                preloadThreshold: 1,
                contactFilterCandidateMultiplier: 5
            )
        )
        let viewModel = makeViewModel(windowProvider: windowProvider)
        viewModel.onAppear(in: viewContext)
        XCTAssertEqual(filteredConversationIDs(in: viewModel), [old.objectID, alice.objectID, bob.objectID])

        old.pinned = false
        viewContext.processPendingChanges()

        let freshPrefix = try windowProvider.fetchWindow(
            in: viewContext,
            limit: 3,
            searchText: "",
            filter: .all,
            matchesVisibility: { _ in true }
        ).map(\.objectID)
        XCTAssertEqual(freshPrefix, [alice.objectID, bob.objectID, carol.objectID])
        XCTAssertEqual(filteredConversationIDs(in: viewModel), freshPrefix)

        let last = try XCTUnwrap(viewModel.filteredConversationItems.last)
        viewModel.loadMoreIfNeeded(currentItem: last)
        XCTAssertEqual(
            filteredConversationIDs(in: viewModel),
            [alice.objectID, bob.objectID, carol.objectID, old.objectID]
        )
    }

    // Revert-check: publishVisibleItems must call
    // ConversationSelectionService.retainSelection(within:). A row that stops
    // matching the filter leaves the store through upsertConversation, which
    // reports nothing to applyConversationChanges — only the publish-time
    // reconciliation drops it from the selection.
    func testApplyConversationChanges_selectedRowLeavesUnreadFilter_dropsItFromSelection() throws {
        let alice = makeConversation(name: "Alice", snippet: "alpha", date: 300)
        let bob = makeConversation(name: "Bob", snippet: "beta", date: 200)
        alice.inboxUnreadCount = 1
        bob.inboxUnreadCount = 1
        try viewContext.save()

        let viewModel = makeViewModel()
        viewModel.onAppear(in: viewContext)
        viewModel.currentFilter = .unread
        XCTAssertEqual(filteredConversationIDs(in: viewModel), [alice.objectID, bob.objectID])

        viewModel.toggleSelection(for: alice.objectID)
        viewModel.toggleSelection(for: bob.objectID)
        XCTAssertEqual(viewModel.selectedConversationIDs, [alice.objectID, bob.objectID])

        // A remote mark-read lands on the observed context: objectsDidChange
        // drives applyConversationChanges, whose upsert hides Bob from the
        // unread window. Pre-fix Bob stayed selected ("2 Selected" with one
        // checkmark) and the batch archive/spam actions acted on the hidden row.
        bob.inboxUnreadCount = 0
        viewContext.processPendingChanges()

        XCTAssertEqual(filteredConversationIDs(in: viewModel), [alice.objectID])
        XCTAssertEqual(viewModel.selectedConversationIDs, [alice.objectID])
        XCTAssertEqual(viewModel.selectedConversationIDs.count, 1)
    }

    // Revert-check: conversationsAffectedByPersonChanges in
    // ConversationListViewModel+ChangeObservation — a Person rename surfaces
    // as a Person update with no Conversation in the payload, so only that
    // fan-out re-snapshots the affected row; without it the fingerprint never
    // refreshes and this wait times out.
    func testPersonDisplayNameChangeRefreshesAffectedConversationItem() async throws {
        let person = PersonBuilder()
            .withEmail("info@bonbonwhims.com")
            .withDisplayName("Info")
            .build(in: viewContext)
        let conversation = makeConversation(name: "Info", snippet: "alpha", date: 300, participant: person)
        try viewContext.save()

        let viewModel = makeViewModel()
        viewModel.onAppear(in: viewContext)
        let initialItem = try XCTUnwrap(viewModel.filteredConversationItems.first)

        person.displayName = "BONBONWHIMS"
        viewContext.processPendingChanges()

        await waitUntil {
            viewModel.filteredConversationItems.first != initialItem
        }

        let updatedItem = try XCTUnwrap(viewModel.filteredConversationItems.first)
        XCTAssertEqual(updatedItem.id, conversation.objectID)
        XCTAssertNotEqual(
            updatedItem.snapshot.participantDisplayNameFingerprint,
            initialItem.snapshot.participantDisplayNameFingerprint
        )
    }

    /// A row tombstoned during the first window fetch leaves the window one row short of
    /// the limit, and paging must still reach the rows past it. Before (PR 527's review),
    /// the view model latched "all loaded" from the short count, and neither the delete's
    /// own notification nor the backfill reopened paging.
    // Revert-check: `isComplete: window.isComplete` in `reloadConversationWindowFromStore`'s
    // `replaceAll` (deciding it from `window.rows.count` leaves the list at [Alice]).
    func testRowTombstonedDuringTheWindowFetch_pagingStillReachesTheRowsPastIt() throws {
        stack = TestCoreDataStack(storeKind: .sqlite)
        viewContext = stack.makeMainQueueViewContext()
        let alice = makeConversation(name: "Alice", snippet: "alpha", date: 400)
        let bob = makeConversation(name: "Bob", snippet: "beta", date: 300)
        let carol = makeConversation(name: "Carol", snippet: "gamma", date: 200)
        let dave = makeConversation(name: "Dave", snippet: "delta", date: 100)
        try viewContext.save()
        let observed = DeletingAfterFetchContext(
            entityName: "Conversation",
            coordinator: stack.persistentContainer.persistentStoreCoordinator
        )
        observed.deleteAfterNextFetch(bob.objectID, through: stack.newBackgroundContext())
        let viewModel = makeViewModel(
            windowProvider: ConversationWindowProvider(
                configuration: ConversationListWindowConfiguration(
                    initialLimit: 2,
                    pageSize: 1,
                    preloadThreshold: 1,
                    contactFilterCandidateMultiplier: 5
                )
            )
        )

        viewModel.onAppear(in: observed)
        XCTAssertEqual(filteredConversationIDs(in: viewModel), [alice.objectID], "Precondition: Bob was dropped")

        let last = try XCTUnwrap(viewModel.filteredConversationItems.last)
        viewModel.loadMoreIfNeeded(currentItem: last)
        XCTAssertEqual(filteredConversationIDs(in: viewModel), [alice.objectID, carol.objectID, dave.objectID])
    }

    // Revert-check: `request.includesPendingChanges = true` in
    // `ConversationWindowProvider.windowRequest`, set to false (it is the
    // default, so deleting the line changes nothing) — this .all/no-search
    // window read takes the plain fetchLimit fetch, and only that flag lets it
    // see the unsaved optimistic row instead of reading persisted
    // conversations only. Appearing again on the same context no
    // longer reads the window (it is current; conversation-list-ui#3), so the
    // read here is a new list's first one, which is what every re-appearance
    // made until then.
    func testOptimisticUnsavedConversation_survivesReAppear() async throws {
        let alice = makeConversation(name: "Alice", snippet: "alpha", date: 300)
        let bob = makeConversation(name: "Bob", snippet: "beta", date: 200)
        try viewContext.save()

        let viewModel = makeViewModel()
        viewModel.onAppear(in: viewContext)
        XCTAssertEqual(filteredConversationIDs(in: viewModel), [alice.objectID, bob.objectID])

        // Optimistic insert: a brand-new Conversation created in the view context but
        // intentionally NOT saved (matches GmailSendService.createOptimisticMessage which
        // calls processPendingChanges() without save() to keep the main thread responsive).
        let carol = ConversationBuilder()
            .withDisplayName("Carol")
            .withSnippet("newest optimistic")
            .visible()
            .withLastMessageDate(Date(timeIntervalSince1970: 400))
            .hasInboxMessages(false)
            .build(in: viewContext)
        viewContext.processPendingChanges()

        await waitForFilteredConversationIDs(
            [carol.objectID, alice.objectID, bob.objectID],
            in: viewModel
        )

        // The View re-appearing (a pop from ChatView, a sheet dismissed) keeps the
        // window, the optimistic row included.
        viewModel.onAppear(in: viewContext)
        XCTAssertEqual(
            filteredConversationIDs(in: viewModel),
            [carol.objectID, alice.objectID, bob.objectID]
        )

        // A window read from the store must include the unsaved optimistic row instead
        // of persisted conversations only.
        let freshViewModel = makeViewModel()
        freshViewModel.onAppear(in: viewContext)
        XCTAssertEqual(
            filteredConversationIDs(in: freshViewModel),
            [carol.objectID, alice.objectID, bob.objectID]
        )
        XCTAssertEqual(freshViewModel.filteredConversationItems.first?.snapshot.snippet, "newest optimistic")
    }

    // Revert-check: onDisappear's deliberate omission of
    // conversationChangesCancellable — cancelling the objectsDidChange
    // subscription on a transient disappear would drop the post-disappear
    // update and this wait would time out.
    func testOnDisappear_keepsObservingConversationChangesForTransientNavigation() async throws {
        let alice = makeConversation(name: "Alice", snippet: "alpha", date: 300)
        let bob = makeConversation(name: "Bob", snippet: "beta", date: 200)
        try viewContext.save()

        let viewModel = makeViewModel()
        viewModel.onAppear(in: viewContext)
        XCTAssertEqual(filteredConversationIDs(in: viewModel), [alice.objectID, bob.objectID])

        viewModel.onDisappear()

        bob.lastMessageDate = Date(timeIntervalSince1970: 400)
        bob.snippet = "newest message"
        viewContext.processPendingChanges()

        await waitForFilteredConversationIDs([bob.objectID, alice.objectID], in: viewModel)
        XCTAssertEqual(viewModel.filteredConversationItems.first?.snapshot.snippet, "newest message")
    }

    // Revert-check: the `if !preservePreviewRepair` guard keeping
    // searchService.cleanup() out of a transient onDisappear — cleanup
    // cancels the pending debounce task, so the "bob" search would never
    // apply and this wait would time out.
    func testOnDisappear_preservesPendingDebouncedSearchForTransientNavigation() async throws {
        let alice = makeConversation(name: "Alice", snippet: "alpha", date: 300)
        let bob = makeConversation(name: "Bob", snippet: "beta", date: 200)
        try viewContext.save()

        let viewModel = makeViewModel(
            searchService: ConversationSearchService(debounceInterval: 50_000_000)
        )
        viewModel.onAppear(in: viewContext)
        XCTAssertEqual(filteredConversationIDs(in: viewModel), [alice.objectID, bob.objectID])

        viewModel.searchText = "bob"
        viewModel.onDisappear()

        await waitForFilteredConversationIDs([bob.objectID], in: viewModel)
        XCTAssertEqual(viewModel.searchText, "bob")
    }

    private func waitForFilteredConversationIDs(
        _ expectedIDs: [NSManagedObjectID],
        in viewModel: ConversationListViewModel,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        if filteredConversationIDs(in: viewModel) == expectedIDs {
            return
        }

        let expectation = expectation(description: "filtered conversations updated")
        var cancellable: AnyCancellable?
        cancellable = viewModel.$filteredConversationItems
            .sink { items in
                guard items.map(\.id) == expectedIDs else { return }
                expectation.fulfill()
                cancellable?.cancel()
            }

        await fulfillment(of: [expectation], timeout: 1.0)
        XCTAssertEqual(filteredConversationIDs(in: viewModel), expectedIDs, file: file, line: line)
    }

    /// Builds the view model against this suite's stack via
    /// `ConversationListDependencies.forTesting`, so storage, migration
    /// flags, and the contact loader never fall back to `Dependencies.shared`
    /// / `CoreDataStack.shared` / `UserDefaults.standard`.
    // MARK: - Mark as Read / Mark as Unread (the Mac's Command-Shift-U)

    /// The command's `perform` records what it was asked to do, so nothing here reaches
    /// `MessageActions`, which the test bundle still takes from `Dependencies.shared`.
    ///
    /// HONEST SCOPE: the change itself (`runReadStateChange`, the calls the row's toggle makes)
    /// is not run by any test here.
    private func recordedReadStateChanges(
        of conversations: [Conversation],
        in viewModel: ConversationListViewModel
    ) -> [NSManagedObjectID: MailboxMenuPolicy.ReadStateCommand] {
        var changes: [NSManagedObjectID: MailboxMenuPolicy.ReadStateCommand] = [:]
        viewModel.changeReadState(
            ofConversationsWithIDs: Set(conversations.map(\.objectID)),
            perform: { command, conversation in
                XCTAssertNil(changes[conversation.objectID], "One conversation was changed twice")
                changes[conversation.objectID] = command
            }
        )
        return changes
    }

    private func makeConversation(name: String, unreadCount: Int32) -> Conversation {
        let conversation = makeConversation(name: name, snippet: name, date: 100)
        conversation.inboxUnreadCount = unreadCount
        return conversation
    }

    /// Revert-check: deleting the `where MailboxMenuPolicy.changesReadState(...)` clause from
    /// `ConversationListViewModel.changeReadState` makes this fail: the two read conversations
    /// would be asked to be marked read as well.
    func testChangeReadState_someUnread_marksOnlyThoseRead() throws {
        let alice = makeConversation(name: "Alice", unreadCount: 0)
        let bob = makeConversation(name: "Bob", unreadCount: 2)
        let carol = makeConversation(name: "Carol", unreadCount: 0)
        try viewContext.save()
        let viewModel = makeViewModel()
        viewModel.onAppear(in: viewContext)

        XCTAssertEqual(
            viewModel.readStateCommand(forConversationsWithIDs: [alice.objectID, bob.objectID, carol.objectID]),
            .markRead
        )
        XCTAssertEqual(
            recordedReadStateChanges(of: [alice, bob, carol], in: viewModel),
            [bob.objectID: .markRead]
        )
    }

    /// Revert-check: swapping the two cases `MailboxMenuPolicy.readStateCommand` returns makes
    /// this fail, and `testChangeReadState_someUnread_marksOnlyThoseRead` with it.
    func testChangeReadState_allRead_marksEachUnread() throws {
        let alice = makeConversation(name: "Alice", unreadCount: 0)
        let bob = makeConversation(name: "Bob", unreadCount: 0)
        try viewContext.save()
        let viewModel = makeViewModel()
        viewModel.onAppear(in: viewContext)

        XCTAssertEqual(
            viewModel.readStateCommand(forConversationsWithIDs: [alice.objectID, bob.objectID]),
            .markUnread
        )
        XCTAssertEqual(
            recordedReadStateChanges(of: [alice, bob], in: viewModel),
            [alice.objectID: .markUnread, bob.objectID: .markUnread]
        )
    }

    /// The title is drawn at the sidebar's last update, and a sync can change a count before
    /// the key is pressed. The count at the press decides.
    ///
    /// HONEST SCOPE: there is nothing to revert here. `changeReadState` takes no command, so
    /// it can only read the counts itself; this fails if one is ever passed in from the title.
    func testChangeReadState_decidesFromTheCountsAtThatMoment() throws {
        let alice = makeConversation(name: "Alice", unreadCount: 0)
        try viewContext.save()
        let viewModel = makeViewModel()
        viewModel.onAppear(in: viewContext)
        XCTAssertEqual(viewModel.readStateCommand(forConversationsWithIDs: [alice.objectID]), .markUnread)

        alice.inboxUnreadCount = 1

        XCTAssertEqual(recordedReadStateChanges(of: [alice], in: viewModel), [alice.objectID: .markRead])
    }

    /// Revert-check: deleting `!conversation.isDeleted` from
    /// `ConversationListViewModel.liveConversations` makes this fail: a conversation a sync
    /// deleted would be counted, and handed on to be changed.
    func testChangeReadState_conversationDeletedMeanwhile_isLeftOut() throws {
        let alice = makeConversation(name: "Alice", unreadCount: 0)
        let bob = makeConversation(name: "Bob", unreadCount: 4)
        try viewContext.save()
        let viewModel = makeViewModel()
        viewModel.onAppear(in: viewContext)

        viewContext.delete(bob)

        XCTAssertEqual(
            viewModel.readStateCommand(forConversationsWithIDs: [alice.objectID, bob.objectID]),
            .markUnread
        )
        XCTAssertEqual(
            recordedReadStateChanges(of: [alice, bob], in: viewModel),
            [alice.objectID: .markUnread]
        )
        XCTAssertNil(viewModel.readStateCommand(forConversationsWithIDs: [bob.objectID]))
        XCTAssertEqual(recordedReadStateChanges(of: [bob], in: viewModel), [:])
    }

    func testReadStateCommand_nothingNamed_isNil() {
        let viewModel = makeViewModel()
        viewModel.onAppear(in: viewContext)

        XCTAssertNil(viewModel.readStateCommand(forConversationsWithIDs: []))
    }

    private func makeViewModel(
        searchService: ConversationSearchService? = nil,
        filterService: ConversationFilterService? = nil,
        windowProvider: ConversationWindowProvider = ConversationWindowProvider()
    ) -> ConversationListViewModel {
        ConversationListViewModel(
            dependencies: .forTesting(
                stack: stack,
                viewContext: viewContext,
                searchService: searchService,
                filterService: filterService
            ),
            windowProvider: windowProvider
        )
    }

    /// createdAt keeps these message-less fixtures inside the stranded-shell
    /// grace period: with test-owned storage the launch repair scheduled by
    /// onAppear(in:) sweeps THIS suite's store, and without createdAt it
    /// would archive every saved conversation that has a lastMessageDate but
    /// no Message rows mid-test.
    private func makeConversation(
        name: String,
        snippet: String,
        date: TimeInterval,
        participant: Person? = nil
    ) -> Conversation {
        let builder = ConversationBuilder()
            .withDisplayName(name)
            .withSnippet(snippet)
            .visible()
            .withLastMessageDate(Date(timeIntervalSince1970: date))
            .withCreatedAt(Date())
        if let participant {
            _ = builder.withParticipant(participant)
        }
        return builder.build(in: viewContext)
    }

    /// Polls `condition` until it holds or `timeout` elapses. The condition is
    /// checked before the deadline on every pass, so a main-thread stall longer
    /// than the timeout cannot fail a condition that came true during the stall.
    private func waitUntil(
        timeout: TimeInterval = 1.0,
        pollIntervalNanoseconds: UInt64 = 20_000_000,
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

    /// What a full window read of `limit` rows returns on the suite's context, pending
    /// changes included: the read a re-appearance made before it kept the window.
    private func freshWindowIDs(limit: Int) throws -> [NSManagedObjectID] {
        try ConversationWindowProvider().fetchWindow(
            in: viewContext,
            limit: limit,
            searchText: "",
            filter: .all,
            matchesVisibility: { _ in true }
        ).map(\.objectID)
    }

    private func filteredConversationIDs(in viewModel: ConversationListViewModel) -> [NSManagedObjectID] {
        viewModel.filteredConversationItems.map(\.id)
    }

    // MARK: - objectsDidChange relevance guard

    func testRelevanceGuard_messageOnlyChanges_areIrrelevant() throws {
        let conversation = ConversationBuilder().visible().build(in: viewContext)
        let message = MessageBuilder().inConversation(conversation).build(in: viewContext)
        try viewContext.save()

        let userInfo: [AnyHashable: Any] = [NSUpdatedObjectsKey: Set<NSManagedObject>([message])]
        XCTAssertFalse(ConversationListViewModel.isRelevantConversationListChange(userInfo))
    }

    func testRelevanceGuard_conversationChanges_areRelevantInEverySet() throws {
        let conversation = ConversationBuilder().visible().build(in: viewContext)
        try viewContext.save()

        for key in [NSInsertedObjectsKey, NSUpdatedObjectsKey, NSRefreshedObjectsKey, NSDeletedObjectsKey, NSInvalidatedObjectsKey] {
            let userInfo: [AnyHashable: Any] = [key: Set<NSManagedObject>([conversation])]
            XCTAssertTrue(
                ConversationListViewModel.isRelevantConversationListChange(userInfo),
                "conversation change in \(key) must be relevant"
            )
        }
    }

    func testRelevanceGuard_personChanges_relevantOnlyWhenUpdatedOrRefreshed() throws {
        let person = PersonBuilder().build(in: viewContext)
        try viewContext.save()

        XCTAssertTrue(ConversationListViewModel.isRelevantConversationListChange(
            [NSUpdatedObjectsKey: Set<NSManagedObject>([person])]
        ))
        XCTAssertTrue(ConversationListViewModel.isRelevantConversationListChange(
            [NSRefreshedObjectsKey: Set<NSManagedObject>([person])]
        ))
        XCTAssertFalse(ConversationListViewModel.isRelevantConversationListChange(
            [NSInsertedObjectsKey: Set<NSManagedObject>([person])]
        ))
    }

    func testRelevanceGuard_emptyOrNilUserInfo_isIrrelevant() {
        XCTAssertFalse(ConversationListViewModel.isRelevantConversationListChange(nil))
        XCTAssertFalse(ConversationListViewModel.isRelevantConversationListChange([:]))
    }
}

/// Counts the contact set's reads; `lock` guards the count.
private final class ContactSetReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storedCount = 0

    var count: Int { lock.withLock { storedCount } }

    func increment() {
        lock.withLock { storedCount += 1 }
    }
}
