import XCTest
import CoreData
@testable import esc_chatmail

/// How the conversation list fills its window past the first fetch: by keyset pages of the
/// missing rows (`ConversationListViewModel.fillWindowFromStore`), never a reload from the
/// first row, and how it keeps a current window when it appears again. Architecture review
/// 2026-11, conversation-list-ui#3 (scalability step 11).
///
/// What the list asked the store is read from the requests themselves
/// (`FetchRecordingContext`): a page asks for exactly the rows missing, a full reload for
/// the whole window. Every suite store is SQLite, where the keyset term is SQL. Fixtures,
/// saves and assertions go through main-queue contexts, as in
/// `ConversationListViewModelTests`.
@MainActor
final class ConversationListViewModelPagingTests: XCTestCase {
    private var stack: TestCoreDataStack!
    private var viewContext: NSManagedObjectContext!
    private var observed: FetchRecordingContext!

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack(storeKind: .sqlite)
        viewContext = stack.makeMainQueueViewContext()
        observed = FetchRecordingContext(
            recordedEntityName: "Conversation",
            coordinator: stack.persistentContainer.persistentStoreCoordinator
        )
    }

    override func tearDown() {
        observed = nil
        viewContext = nil
        stack = nil
        super.tearDown()
    }

    // MARK: - Pages

    /// Each page asks for the page's rows and no more, after the window's last row, and the
    /// window stays what a fresh fetch would read. Before, each page raised the limit and
    /// reloaded and re-snapshotted the whole window from its first row.
    // Revert-check: `loadMoreIfNeeded` calling `reloadConversationWindowFromStore()` in
    // place of `fillWindowFromStore()` (the pages ask for 5, 7 and 9 rows).
    func testLoadMore_asksOnlyForThePage_andKeepsAFreshFetchsOrder() throws {
        try makeConversations(count: 10)
        let viewModel = makeViewModel(initialLimit: 3, pageSize: 2)
        viewModel.onAppear(in: observed)
        XCTAssertEqual(viewModel.filteredConversationItems.count, 3)

        for expectedCount in [5, 7, 9] {
            let requestsBefore = observed.executedRequests.count
            let last = try XCTUnwrap(viewModel.filteredConversationItems.last)
            viewModel.loadMoreIfNeeded(currentItem: last)

            let pageRequests = observed.executedRequests.dropFirst(requestsBefore)
            XCTAssertEqual(pageRequests.map(\.fetchLimit), [2], "One request for the page's two rows")
            XCTAssertEqual(viewModel.filteredConversationItems.count, expectedCount)
        }
        XCTAssertEqual(
            viewModel.filteredConversationItems.map(\.id),
            try freshWindow(limit: 9),
            "The paged window is a fresh fetch's prefix"
        )
    }

    /// Under a search, whose rows are re-checked in memory, a page asks only for the rows past
    /// the window's last one (its request holds the keyset term) and the window stays what a
    /// fresh fetch of the search would read. Before, each page raised the limit and reloaded
    /// and scanned the whole window from its first row (architecture review 2026-11,
    /// conversation-list-ui#2).
    // Revert-check: `fillWindowFromStore` taking the full reload for a query that re-checks
    // its rows in memory (the guard on `needsInMemoryCandidateScan` it had as `pagesByKeyset`).
    func testLoadMoreUnderASearch_asksOnlyForRowsPastTheEdge() async throws {
        try makeConversations(count: 10)
        // Rows the search leaves out, between the ones it finds.
        for index in 0..<10 {
            _ = ConversationBuilder()
                .withDisplayName("Other \(index)")
                .withSnippet("unrelated")
                .visible()
                .withLastMessageDate(Date(timeIntervalSince1970: TimeInterval(1_000 - index) - 0.5))
                .withCreatedAt(Date())
                .build(in: viewContext)
        }
        try viewContext.save()
        let scanContext = FetchRecordingContext(
            recordedEntityName: "Conversation",
            coordinator: stack.persistentContainer.persistentStoreCoordinator,
            concurrencyType: .privateQueueConcurrencyType
        )
        let viewModel = makeViewModel(
            initialLimit: 3,
            pageSize: 2,
            searchService: ConversationSearchService(debounceInterval: 10_000_000),
            makeScanContext: { scanContext }
        )
        viewModel.onAppear(in: observed)
        let searchWindow = try await freshSearchWindow(limit: 3, searchText: "row")
        XCTAssertNotEqual(
            viewModel.filteredConversationItems.map(\.id),
            searchWindow,
            "Precondition: the search's window is not the list's"
        )
        viewModel.searchText = "row"
        await waitUntil { viewModel.filteredConversationItems.map(\.id) == searchWindow }

        for expectedCount in [5, 7] {
            let requestsBefore = scanContext.executedRequests.count
            let last = try XCTUnwrap(viewModel.filteredConversationItems.last)
            viewModel.loadMoreIfNeeded(currentItem: last)
            await waitUntil { viewModel.filteredConversationItems.count == expectedCount }

            // A read by key chooses no row: Core Data's own `SELF IN $batch`, which fills a
            // batched fetch's rows, and the scan's reads of the rows it listed.
            let scanRequests = scanContext.executedRequests.dropFirst(requestsBefore).filter {
                !($0.predicate?.predicateFormat.hasPrefix("SELF IN ") ?? false)
            }
            XCTAssertFalse(scanRequests.isEmpty)
            XCTAssertTrue(
                scanRequests.allSatisfy { $0.predicate?.predicateFormat.contains("id > ") == true },
                "Every request of the page reads past the edge: \(scanRequests.map { $0.predicate?.predicateFormat ?? "" })"
            )
        }
        let freshScan = try await freshSearchWindow(limit: 7, searchText: "row")
        XCTAssertEqual(viewModel.filteredConversationItems.map(\.id), freshScan, "The paged window is a fresh scan's prefix")
    }

    /// A switch to Other, which reads the contact set, waits for the set to be read
    /// (`ConversationFilterService.filterChangeAwaitsContactSet`), and meanwhile
    /// `currentFilter` already names Other while the window is still Unread's. A page then
    /// would read Other's rows past Unread's edge into Unread's window, read rows among the
    /// unread ones, and under Contacts with no set yet it answers an empty, complete page that
    /// latched the old window as final (this change's review). So nothing pages until the
    /// switch reaches the list, which reloads the window then.
    // Revert-check (one at a time): `guard !filterService.filterChangeAwaitsContactSet` in
    // `loadMoreIfNeeded` (Other's next rows, Read 0 among them, are paged into the Unread
    // window), and its term in `backfillConversationWindowIfNeeded` (the archive's backfill
    // pages Read 0 in).
    func testLoadMore_whileAFilterSwitchWaitsForTheContactSet_pagesNothing() async throws {
        func row(_ name: String, date: TimeInterval, unread: Bool) -> Conversation {
            let conversation = ConversationBuilder()
                .withDisplayName(name)
                .withSnippet("snippet")
                .visible()
                .withLastMessageDate(Date(timeIntervalSince1970: date))
                .withCreatedAt(Date())
                .build(in: viewContext)
            conversation.inboxUnreadCount = unread ? 1 : 0
            return conversation
        }
        let unread0 = row("Unread 0", date: 1_000, unread: true)
        let unread1 = row("Unread 1", date: 999, unread: true)
        _ = row("Read 0", date: 998, unread: false)
        _ = row("Unread 2", date: 997, unread: true)
        _ = row("Read 1", date: 996, unread: false)
        try viewContext.save()
        let heldSet = HeldContactSet()
        let filterService = ConversationFilterService(contactEmailLoader: { _ in await heldSet.load() })
        // Other's rows are scanned off the main thread, on this context.
        let scanContext = FetchRecordingContext(
            recordedEntityName: "Conversation",
            coordinator: stack.persistentContainer.persistentStoreCoordinator,
            concurrencyType: .privateQueueConcurrencyType
        )
        let viewModel = makeViewModel(
            initialLimit: 2,
            pageSize: 2,
            filterService: filterService,
            makeScanContext: { scanContext }
        )
        viewModel.onAppear(in: observed)
        viewModel.currentFilter = .unread
        XCTAssertEqual(viewModel.filteredConversationItems.map(\.id), [unread0.objectID, unread1.objectID])

        viewModel.currentFilter = .other
        await waitUntil { heldSet.isAsked }
        XCTAssertTrue(filterService.filterChangeAwaitsContactSet, "Precondition: the switch waits for the set")
        let requestsBefore = observed.executedRequests.count
        let scanRequestsBefore = scanContext.executedRequests.count
        let last = try XCTUnwrap(viewModel.filteredConversationItems.last)
        viewModel.loadMoreIfNeeded(currentItem: last)
        // Other's page would be scanned off the main thread: had one started, it lands here.
        await viewModel.latestScanTask?.value

        XCTAssertEqual(viewModel.filteredConversationItems.map(\.id), [unread0.objectID, unread1.objectID])
        XCTAssertEqual(observed.executedRequests.count, requestsBefore, "Nothing is read while the switch waits")
        XCTAssertEqual(scanContext.executedRequests.count, scanRequestsBefore, "Nothing is scanned while the switch waits")

        // A row leaving the window owes a backfill, which waits for the switch too.
        let archived = try XCTUnwrap(observed.existingObject(with: unread0.objectID) as? Conversation)
        archived.archivedAt = Date()
        observed.processPendingChanges()
        await viewModel.latestScanTask?.value
        XCTAssertEqual(viewModel.filteredConversationItems.map(\.id), [unread1.objectID])
        XCTAssertEqual(observed.executedRequests.count, requestsBefore, "No backfill is read while the switch waits")
        XCTAssertEqual(scanContext.executedRequests.count, scanRequestsBefore, "No backfill is scanned while the switch waits")

        heldSet.answer([])
        await waitUntil { !filterService.filterChangeAwaitsContactSet }
        // Other's window is scanned off the main thread.
        await waitUntil { viewModel.latestScanTask != nil }
        await viewModel.latestScanTask?.value
        XCTAssertEqual(viewModel.filteredConversationItems.map(\.id), try freshWindow(limit: 2, in: observed))
    }

    /// A page that reaches the store's end completes the window, so paging stops.
    func testLoadMore_lastPage_completesTheWindow() throws {
        try makeConversations(count: 4)
        let viewModel = makeViewModel(initialLimit: 3, pageSize: 2)
        viewModel.onAppear(in: observed)

        let last = try XCTUnwrap(viewModel.filteredConversationItems.last)
        viewModel.loadMoreIfNeeded(currentItem: last)
        XCTAssertEqual(viewModel.filteredConversationItems.count, 4)

        let requestsBefore = observed.executedRequests.count
        let newLast = try XCTUnwrap(viewModel.filteredConversationItems.last)
        viewModel.loadMoreIfNeeded(currentItem: newLast)
        XCTAssertEqual(observed.executedRequests.count, requestsBefore, "A complete window pages no more")
    }

    /// An archive deep in a full window opens one slot, and the backfill asks for that one
    /// row past the window's last, not the whole window again.
    // Revert-check: `backfillConversationWindowIfNeeded` calling
    // `reloadConversationWindowFromStore()` in place of `fillWindowFromStore()` (the
    // backfill asks for the whole window of 4).
    func testBackfillAfterAnArchive_asksOnlyForTheMissingRow() throws {
        try makeConversations(count: 6)
        let viewModel = makeViewModel(initialLimit: 4, pageSize: 2)
        viewModel.onAppear(in: observed)
        let archivedID = viewModel.filteredConversationItems[2].id

        let requestsBefore = observed.executedRequests.count
        let archived = try XCTUnwrap(observed.existingObject(with: archivedID) as? Conversation)
        archived.archivedAt = Date()
        observed.processPendingChanges()

        let backfillRequests = observed.executedRequests.dropFirst(requestsBefore)
        XCTAssertEqual(backfillRequests.map(\.fetchLimit), [1])
        // A full fetch on the list's own context, which sees the unsaved archive.
        XCTAssertEqual(viewModel.filteredConversationItems.map(\.id), try freshWindow(limit: 4, in: observed))
        XCTAssertFalse(viewModel.filteredConversationItems.contains { $0.id == archivedID })
    }

    // MARK: - Appearing again

    /// The iOS list appears again on every pop from a chat. The window it shows is current
    /// (the view model observed every change while hidden), so appearing again reads
    /// nothing; an invalidate-all leaves a reload owed, which the next appearance makes.
    // Revert-check: the `observesAnotherContext || windowReloadOwed` guard in `onAppear`
    // (reloading every time asks for the window again on the second appearance).
    func testOnAppear_againOnTheSameContext_readsNothing_untilAReloadIsOwed() throws {
        try makeConversations(count: 4)
        let viewModel = makeViewModel(initialLimit: 3, pageSize: 2)
        viewModel.onAppear(in: observed)
        let window = viewModel.filteredConversationItems.map(\.id)

        let requestsBefore = observed.executedRequests.count
        viewModel.onAppear(in: observed)
        XCTAssertEqual(observed.executedRequests.count, requestsBefore)
        XCTAssertEqual(viewModel.filteredConversationItems.map(\.id), window)

        observed.reset()
        XCTAssertEqual(viewModel.filteredConversationItems, [], "Precondition: the invalidate-all emptied the window")
        viewModel.onAppear(in: observed)
        XCTAssertEqual(viewModel.filteredConversationItems.map(\.id), window)
    }

    // MARK: - Rows a batch delete removed

    /// The empty-conversation pass removes rows with a batch delete, merged into the list's
    /// context, which reports only the rows the context has registered. A window row whose
    /// object was let go stays on screen; the full reload of every iOS appearance was what
    /// healed it, and the Mac never had that. Now the end of a cleanup run checks the
    /// window against the store.
    // Revert-check: the body of `pruneWindowRowsGoneFromStore` (an empty one leaves the
    // deleted row on screen).
    func testBatchDeletedWindowRow_leavesTheWindowWhenACleanupRunEnds() async throws {
        let notificationCenter = NotificationCenter()
        var ids: [NSManagedObjectID] = []
        let viewModel = makeViewModel(initialLimit: 3, pageSize: 2, notificationCenter: notificationCenter)
        try autoreleasepool {
            ids = try makeConversations(count: 3)
            viewContext.reset()
            viewModel.onAppear(in: viewContext)
        }
        XCTAssertEqual(viewModel.filteredConversationItems.map(\.id), ids)
        let doomedID = ids[1]
        XCTAssertNil(viewContext.registeredObject(for: doomedID), "Precondition: the row's object was let go")

        let background = stack.newBackgroundContext()
        let target = viewContext!
        try background.performAndWait {
            let request = NSBatchDeleteRequest(objectIDs: [doomedID])
            request.resultType = .resultTypeObjectIDs
            let result = try background.execute(request) as? NSBatchDeleteResult
            let deleted = result?.result as? [NSManagedObjectID] ?? []
            XCTAssertEqual(deleted, [doomedID])
            NSManagedObjectContext.mergeChanges(fromRemoteContextSave: [NSDeletedObjectsKey: deleted], into: [target])
        }
        XCTAssertTrue(
            viewModel.filteredConversationItems.contains { $0.id == doomedID },
            "Precondition: the merge did not reach the row"
        )

        notificationCenter.post(name: .conversationCleanupFinished, object: nil)
        await waitUntil { !viewModel.filteredConversationItems.contains { $0.id == doomedID } }
        XCTAssertEqual(viewModel.filteredConversationItems.map(\.id), [ids[0], ids[2]])
    }

    /// The check runs after every incremental sync (a cleanup run's end), so it must never
    /// take out an optimistic send's conversation: unsaved, in the window, and given a
    /// permanent ID before the list saw it, which no store fetch finds.
    // Revert-check: `isInserted != true` in `pruneWindowRowsGoneFromStore` (answering true
    // asks the store about the unsaved row, and it leaves the list).
    func testPrune_leavesAnUnsavedWindowRowWithAPermanentID() async throws {
        let notificationCenter = NotificationCenter()
        try makeConversations(count: 2)
        let viewModel = makeViewModel(initialLimit: 3, pageSize: 2, notificationCenter: notificationCenter)
        viewModel.onAppear(in: viewContext)
        let optimistic = ConversationBuilder()
            .withDisplayName("Sending")
            .withSnippet("optimistic")
            .visible()
            .withLastMessageDate(Date(timeIntervalSince1970: 5_000))
            .withCreatedAt(Date())
            .build(in: viewContext)
        try viewContext.obtainPermanentIDs(for: [optimistic])
        viewContext.processPendingChanges()
        XCTAssertFalse(optimistic.objectID.isTemporaryID, "Precondition: a permanent ID, as an optimistic send has")
        XCTAssertEqual(viewModel.filteredConversationItems.first?.id, optimistic.objectID)

        notificationCenter.post(name: .conversationCleanupFinished, object: nil)
        await drainMainQueue()

        XCTAssertEqual(viewModel.filteredConversationItems.count, 3)
        XCTAssertEqual(viewModel.filteredConversationItems.first?.id, optimistic.objectID)
    }

    /// Waits for the main queue to run what is already enqueued on it: the view model's
    /// notification sinks deliver through `receive(on: DispatchQueue.main)`, which enqueues
    /// at the post, so a block enqueued after the post runs after them.
    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    // MARK: - Helpers

    /// `count` saved conversations, newest first in the returned order (the window's).
    @discardableResult
    private func makeConversations(count: Int) throws -> [NSManagedObjectID] {
        let conversations = (0..<count).map { index in
            ConversationBuilder()
                .withDisplayName("Row \(index)")
                .withSnippet("snippet")
                .visible()
                .withLastMessageDate(Date(timeIntervalSince1970: TimeInterval(1_000 - index)))
                .withCreatedAt(Date())
                .build(in: viewContext)
        }
        try viewContext.save()
        return conversations.map(\.objectID)
    }

    /// What a full window fetch reads, on a new context unless one is given.
    private func freshWindow(limit: Int, in context: NSManagedObjectContext? = nil) throws -> [NSManagedObjectID] {
        let fetchContext = context ?? stack.makeMainQueueViewContext()
        return try ConversationWindowProvider().fetchWindow(
            in: fetchContext,
            limit: limit,
            searchText: "",
            filter: .all,
            matchesVisibility: { _ in true }
        ).map(\.objectID)
    }

    /// What a search's window reads, scanned as the list scans it, on a new context.
    private func freshSearchWindow(limit: Int, searchText: String) async throws -> [NSManagedObjectID] {
        let rule = ConversationVisibilityRule(
            searchText: searchText,
            searchCardAddresses: [],
            filter: .all,
            contactEmails: []
        )
        return try await ConversationWindowProvider().scannedWindow(
            in: stack.makeMainQueueViewContext(),
            limit: limit,
            searchText: searchText,
            filter: .all,
            scanMatches: { rule.matches($0) }
        ).rows.map(\.objectID)
    }

    private func makeViewModel(
        initialLimit: Int,
        pageSize: Int,
        notificationCenter: NotificationCenter = NotificationCenter(),
        searchService: ConversationSearchService? = nil,
        filterService: ConversationFilterService? = nil,
        makeScanContext: (() -> NSManagedObjectContext)? = nil
    ) -> ConversationListViewModel {
        ConversationListViewModel(
            dependencies: .forTesting(
                stack: stack,
                viewContext: viewContext,
                migrationFlags: InMemoryMigrationFlagStore.withConversationListLaunchPassesDone(),
                contactEmailLoader: { _ in [] },
                notificationCenter: notificationCenter,
                searchService: searchService,
                filterService: filterService
            ),
            windowProvider: ConversationWindowProvider(
                configuration: ConversationListWindowConfiguration(
                    initialLimit: initialLimit,
                    pageSize: pageSize,
                    preloadThreshold: 1,
                    contactFilterCandidateMultiplier: 5
                )
            ),
            makeScanContext: makeScanContext
        )
    }

    /// Polls `condition` until it holds or `timeout` elapses (copied from
    /// `ConversationListViewModelTests`).
    private func waitUntil(
        timeout: TimeInterval = 2.0,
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
}

/// A contact set whose read the test answers: the filter's switch waits on it.
@MainActor
private final class HeldContactSet {
    private var continuation: CheckedContinuation<Set<String>?, Never>?

    var isAsked: Bool {
        continuation != nil
    }

    func load() async -> Set<String>? {
        await withCheckedContinuation { continuation = $0 }
    }

    func answer(_ addresses: Set<String>) {
        continuation?.resume(returning: addresses)
        continuation = nil
    }
}
