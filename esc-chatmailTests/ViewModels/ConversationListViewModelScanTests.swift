import XCTest
import CoreData
@testable import esc_chatmail

/// The list's off-main scan of a search's or a contact filter's rows
/// (`ConversationListViewModel.startScan`, `finishScan`; architecture review 2026-11,
/// conversation-list-ui#2): what happens to a scan's answer when something changes while it
/// runs. The scan runs on a context the test gives the view model (`makeScanContext`), which
/// stops a fetch at a gate (`FetchGatingContext`) or fails it (`EntityFetchFailingContext`), so
/// each test holds the scan where the change has to land. A test knows that a scan has landed,
/// or been dropped, by awaiting its task (`latestScanTask`).
///
/// Fixtures, saves and assertions go through a main-queue context, as in
/// `ConversationListViewModelTests`.
@MainActor
final class ConversationListViewModelScanTests: XCTestCase {
    private var stack: TestCoreDataStack!
    private var viewContext: NSManagedObjectContext!

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack(storeKind: .sqlite)
        viewContext = stack.makeMainQueueViewContext()
    }

    override func tearDown() {
        viewContext = nil
        stack = nil
        super.tearDown()
    }

    /// A search typed while the scan of the one before it is still reading: the old scan's
    /// answer is for a query the list no longer shows, and it must never be published, not
    /// even for the moment before the new one lands. Its rows are checked again against the
    /// new search when they land, so the old search is one whose rows the new one also
    /// matches ("alpha", then "al"): published, its answer would show Alpha alone, and as the
    /// whole of the new search's rows.
    // Revert-check: `generation == self.scanGeneration` in `startScan`'s task (as `|| true`,
    // the superseded scan publishes Alpha's window before the new one replaces it).
    func testScanSupersededByANewSearch_itsAnswerIsNeverPublished() async throws {
        let alpha = makeConversation(name: "Alpha", date: 300)
        let alfred = makeConversation(name: "Alfred", date: 250)
        let beta = makeConversation(name: "Beta", date: 200)
        try viewContext.save()
        let gate = FetchGatingContext(gatedEntityName: "Conversation", coordinator: coordinator)
        let viewModel = makeViewModel(scanContext: gate)
        viewModel.onAppear(in: viewContext)
        var published: [[NSManagedObjectID]] = []
        let subscription = viewModel.$filteredConversationItems.sink { published.append($0.map(\.id)) }
        defer { subscription.cancel() }

        viewModel.searchText = "alpha"
        await gate.waitUntilFetchIsReached()
        let supersededScan = try XCTUnwrap(viewModel.latestScanTask)
        viewModel.searchText = "al"
        await waitUntil { viewModel.latestScanTask != supersededScan }
        gate.releaseFetch()
        await supersededScan.value
        await viewModel.latestScanTask?.value

        XCTAssertEqual(
            published,
            [[alpha.objectID, alfred.objectID, beta.objectID], [alpha.objectID, alfred.objectID]],
            "Only the list before the searches and the new search's window are published"
        )
    }

    /// A row saved while the scan runs, after its read: the scan's answer does not hold it, and
    /// the live change that brought it is applied again to the answer when it lands.
    // Revert-check: `replayLiveChanges(liveChanges, matchesVisibility: …)` in `finishScan`'s
    // success path (Alpha two is missing once the scan lands).
    func testRowSavedWhileTheScanRuns_isReplayedOntoItsAnswer() async throws {
        let alphaOne = makeConversation(name: "Alpha one", date: 300)
        _ = makeConversation(name: "Beta", date: 200)
        try viewContext.save()
        let gate = FetchGatingContext(gatedEntityName: "Conversation", coordinator: coordinator, gatesAfterReading: true)
        let viewModel = makeViewModel(scanContext: gate)
        viewModel.onAppear(in: viewContext)

        viewModel.searchText = "alpha"
        await gate.waitUntilFetchIsReached()
        let alphaTwo = makeConversation(name: "Alpha two", date: 400)
        try viewContext.save()
        // The live pipeline hears of the insert through the main queue.
        await drainMainQueue()
        gate.releaseFetch()
        await viewModel.latestScanTask?.value

        XCTAssertEqual(ids(in: viewModel), [alphaTwo.objectID, alphaOne.objectID])
    }

    /// The list's context is reset wholesale while a scan runs: the scan's answer is of rows
    /// the reset let go, and possibly of a store that is gone, so it is dropped and the window
    /// stays empty until it is read again.
    // Revert-check: `cancelScan()` in `noteWindowInvalidated` (the scan lands and the emptied
    // window shows Alpha again).
    func testInvalidateAllWhileTheScanRuns_dropsItsAnswer() async throws {
        _ = makeConversation(name: "Alpha", date: 300)
        _ = makeConversation(name: "Beta", date: 200)
        try viewContext.save()
        let gate = FetchGatingContext(gatedEntityName: "Conversation", coordinator: coordinator)
        let viewModel = makeViewModel(scanContext: gate)
        viewModel.onAppear(in: viewContext)

        viewModel.searchText = "alpha"
        await gate.waitUntilFetchIsReached()
        let scan = try XCTUnwrap(viewModel.latestScanTask)
        viewContext.reset()
        XCTAssertEqual(ids(in: viewModel), [], "Precondition: the invalidate-all emptied the window")
        gate.releaseFetch()
        await scan.value

        XCTAssertEqual(ids(in: viewModel), [])
    }

    /// The scan of a search just typed fails. The window on screen answers the query before
    /// it, so it is cleared, never kept (a failed read is never an empty window, and never the
    /// old query's rows either), and the next sync's end makes the reload the failure owes.
    // Revert-check: `listStore.replaceAll(with: [], isComplete: false)` in `finishScan`'s
    // `.window(afterQueryChange: true)` failure branch (Beta, which the search excludes, stays
    // on screen).
    // HONEST SCOPE: a scripted fetch error, not real SQLite I/O.
    func testFailedScanOfASearchJustTyped_clearsTheWindow_andTheNextSyncFillsIt() async throws {
        let alpha = makeConversation(name: "Alpha", date: 300)
        let beta = makeConversation(name: "Beta", date: 200)
        try viewContext.save()
        let failing = EntityFetchFailingContext(failingEntityName: "Conversation", coordinator: coordinator)
        let notificationCenter = NotificationCenter()
        let viewModel = makeViewModel(scanContext: failing, notificationCenter: notificationCenter)
        viewModel.onAppear(in: viewContext)
        XCTAssertEqual(ids(in: viewModel), [alpha.objectID, beta.objectID])

        viewModel.searchText = "alpha"
        await waitUntil { failing.failedFetches > 0 }
        await viewModel.latestScanTask?.value
        XCTAssertEqual(ids(in: viewModel), [], "A failed scan of a new query shows none of the old query's rows")

        failing.failsFetches = false
        notificationCenter.post(name: .syncCompleted, object: nil)
        await waitUntil { failing.succeededFetches > 0 }
        await viewModel.latestScanTask?.value

        XCTAssertEqual(ids(in: viewModel), [alpha.objectID])
    }

    /// A row the list's context holds an unsaved edit to when the scan starts, saved while the
    /// scan runs. The scan leaves it out, the composition merges only rows still unsaved when
    /// it lands, and a context's own save posts no `objectsDidChange`: the window lost Alpha
    /// and read as complete (the off-main scan's review, probe A1).
    // Revert-check: the loop that puts the context's unsaved rows into `liveChangesDuringScan`
    // in `startScan` (the window is empty, and complete).
    func testRowEditedUnsavedAtScanStart_andSavedWhileTheScanRuns_isInItsAnswer() async throws {
        let alpha = makeConversation(name: "Alpha one", date: 300)
        _ = makeConversation(name: "Beta", date: 200)
        try viewContext.save()
        let gate = FetchGatingContext(gatedEntityName: "Conversation", coordinator: coordinator)
        let viewModel = makeViewModel(scanContext: gate)
        viewModel.onAppear(in: viewContext)
        alpha.snippet = "edited"
        viewContext.processPendingChanges()
        await drainMainQueue()
        XCTAssertTrue(viewContext.updatedObjects.contains(alpha), "Precondition: Alpha's edit is unsaved")

        viewModel.searchText = "alpha"
        await gate.waitUntilFetchIsReached()
        try viewContext.save()
        await drainMainQueue()
        gate.releaseFetch()
        await viewModel.latestScanTask?.value

        XCTAssertEqual(ids(in: viewModel), [alpha.objectID])
    }

    /// The same for a row inserted on the list's context and unsaved when the scan starts,
    /// saved after the scan's listing read the store (probe A2).
    // Revert-check: the same loop in `startScan` (the window is empty, and complete).
    func testRowInsertedUnsavedAtScanStart_andSavedAfterTheListing_isInItsAnswer() async throws {
        _ = makeConversation(name: "Beta", date: 200)
        try viewContext.save()
        let gate = FetchGatingContext(gatedEntityName: "Conversation", coordinator: coordinator, gatesAfterReading: true)
        let viewModel = makeViewModel(scanContext: gate)
        viewModel.onAppear(in: viewContext)
        let alpha = makeConversation(name: "Alpha new", date: 400)
        viewContext.processPendingChanges()
        await drainMainQueue()

        viewModel.searchText = "alpha"
        await gate.waitUntilFetchIsReached()
        try viewContext.save()
        await drainMainQueue()
        gate.releaseFetch()
        await viewModel.latestScanTask?.value

        XCTAssertEqual(ids(in: viewModel), [alpha.objectID])
    }

    /// A Contacts scan, whose matches are sparse and checked in memory, so it lists the store in
    /// growing segments (2, 4, then the end), held in its first listing while two searches are
    /// typed. The list's scans share one context, so a stale scan that ran on queued the newest
    /// behind it: the Contacts scan listed every segment, and so did the first search's, seven
    /// listings in all. The Contacts scan now stops before its second segment and the first
    /// search's before it starts, so only the newest lists the store (the off-main scan's
    /// review, probe B).
    // Revert-check: `try cancellation.check()` before each segment in
    // `ConversationWindowProvider.scanStoredRows` (four listings: the Contacts scan lists all
    // three of its segments).
    func testSupersededScans_stopBeforeTheirNextSegment() async throws {
        for index in 0..<10 {
            _ = makeConversation(name: "Beta \(index)", date: TimeInterval(1_000 - index))
        }
        let alex = PersonBuilder().withEmail("alex@example.com").withDisplayName("Alex").build(in: viewContext)
        let alexChat = ConversationBuilder()
            .withDisplayName("Alex")
            .withSnippet("snippet")
            .visible()
            .withLastMessageDate(Date(timeIntervalSince1970: 100))
            .withCreatedAt(Date())
            .withParticipant(alex)
            .build(in: viewContext)
        try viewContext.save()
        let gate = ListingCountingGateContext(coordinator: coordinator)
        let filterService = ConversationFilterService(contactEmailLoader: { _ in ["alex@example.com"] })
        let viewModel = makeViewModel(scanContext: gate, filterService: filterService, windowProvider: smallSegmentsProvider)
        viewModel.onAppear(in: viewContext)

        viewModel.currentFilter = .contacts
        await gate.waitUntilFirstListing()
        let contactsScan = try XCTUnwrap(viewModel.latestScanTask)
        viewModel.searchText = "a"
        await waitUntil { viewModel.latestScanTask != contactsScan }
        let firstSearch = try XCTUnwrap(viewModel.latestScanTask)
        viewModel.searchText = "al"
        await waitUntil { viewModel.latestScanTask != firstSearch }
        gate.release()
        await contactsScan.value
        await firstSearch.value
        await viewModel.latestScanTask?.value

        XCTAssertEqual(gate.listings, 2, "One listing of the Contacts scan, none of the first search's, one of the newest")
        XCTAssertEqual(ids(in: viewModel), [alexChat.objectID])
    }

    /// A search's scan in flight when the filter switches to Contacts, whose set is not read
    /// yet: the switch waits for it, and the list shows the search under All meanwhile.
    /// Checked with the new filter's visibility, the scan's answer emptied the window and
    /// latched it complete (the off-main scan's review, probe C).
    // Revert-check: `matchesVisibility: { rule.matches($0) }` in `finishScan`'s composition, as
    // `matchesVisibleConversation(_:)` (the window is empty, and complete).
    func testScanLandingWhileAContactsSwitchWaitsForTheSet_showsTheSearchUnderAll() async throws {
        let alpha = makeConversation(name: "Alpha", date: 300)
        let alfred = makeConversation(name: "Alfred", date: 250)
        _ = makeConversation(name: "Beta", date: 200)
        try viewContext.save()
        let gate = FetchGatingContext(gatedEntityName: "Conversation", coordinator: coordinator)
        let heldSet = HeldContactSet()
        let filterService = ConversationFilterService(contactEmailLoader: { _ in await heldSet.load() })
        let viewModel = makeViewModel(scanContext: gate, filterService: filterService)
        viewModel.onAppear(in: viewContext)

        viewModel.searchText = "al"
        await gate.waitUntilFetchIsReached()
        viewModel.currentFilter = .contacts
        await waitUntil { heldSet.isAsked }
        XCTAssertTrue(filterService.filterChangeAwaitsContactSet, "Precondition: the switch waits for the set")
        gate.releaseFetch()
        await viewModel.latestScanTask?.value

        XCTAssertEqual(ids(in: viewModel), [alpha.objectID, alfred.objectID])
        XCTAssertTrue(viewModel.listStore.isComplete, "Every row of the search under All is read")

        heldSet.answer([])
        await waitUntil { !filterService.filterChangeAwaitsContactSet }
        await viewModel.latestScanTask?.value
    }

    /// A scan that lands short of its limit, while a switch to Contacts waits for the set,
    /// reads nothing more: the refill would page the new filter's rows past the old filter's
    /// window, and under Contacts with no set yet answer an empty, complete page that latched
    /// the window as final. The switch reloads the window when the set is read.
    // Revert-check: `!filterService.filterChangeAwaitsContactSet` in `finishScan`'s refill
    // (the window is complete).
    func testScanLandingShortWhileAContactsSwitchWaits_readsNothingMore() async throws {
        let alpha = makeConversation(name: "Alpha", date: 300)
        let alfred = makeConversation(name: "Alfred", date: 250)
        _ = makeConversation(name: "Albert", date: 200)
        try viewContext.save()
        let gate = FetchGatingContext(gatedEntityName: "Conversation", coordinator: coordinator)
        let heldSet = HeldContactSet()
        let filterService = ConversationFilterService(contactEmailLoader: { _ in await heldSet.load() })
        let viewModel = makeViewModel(scanContext: gate, filterService: filterService, windowProvider: smallSegmentsProvider)
        viewModel.onAppear(in: viewContext)

        viewModel.searchText = "al"
        await gate.waitUntilFetchIsReached()
        viewModel.currentFilter = .contacts
        await waitUntil { heldSet.isAsked }
        // A row of the scan's answer is archived, unsaved, while it runs: the scan reads it
        // from the store and counts it, and the window lands one short.
        alpha.archivedAt = Date()
        viewContext.processPendingChanges()
        await drainMainQueue()
        gate.releaseFetch()
        await viewModel.latestScanTask?.value

        XCTAssertEqual(ids(in: viewModel), [alfred.objectID])
        XCTAssertFalse(viewModel.listStore.isComplete, "The window stays open for the switch's reload")

        heldSet.answer([])
        await waitUntil { !filterService.filterChangeAwaitsContactSet }
        await viewModel.latestScanTask?.value
    }

    /// A live change the list could not read while a window's scan ran owes a reload the scan
    /// does not make: it read the store before that change. Landing, the scan cleared it.
    // Revert-check: `windowReloadOwed = liveChanges.reloadOwed` in `finishScan`'s window case,
    // as `= false` (the reload is no longer owed).
    func testLiveChangeNotReadWhileAWindowScanRuns_staysOwedAfterItLands() async throws {
        _ = makeConversation(name: "Alpha", date: 300)
        try viewContext.save()
        let gate = FetchGatingContext(gatedEntityName: "Conversation", coordinator: coordinator)
        let viewModel = makeViewModel(scanContext: gate)
        viewModel.onAppear(in: viewContext)

        viewModel.searchText = "alpha"
        await gate.waitUntilFetchIsReached()
        viewModel.noteLiveChangeNotRead()
        gate.releaseFetch()
        await viewModel.latestScanTask?.value

        XCTAssertTrue(viewModel.windowReloadOwed)
    }

    func testSearch_cardLookupAnsweringAtOnce_listsTheStoreOnce() async throws {
        _ = makeConversation(name: "Other", date: 300)
        try viewContext.save()
        let gate = ListingCountingGateContext(coordinator: coordinator)
        let search = ConversationSearchService(debounceInterval: 10_000_000,
            cardAddressLookup: { _ in ["person@example.com"] })
        let viewModel = makeViewModel(scanContext: gate, searchService: search)
        viewModel.onAppear(in: viewContext)
        viewModel.searchText = "person"
        await gate.waitUntilFirstListing()
        gate.release()
        await viewModel.latestScanTask?.value
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(gate.listings, 1)
    }

    // MARK: - Helpers

    private var coordinator: NSPersistentStoreCoordinator {
        stack.persistentContainer.persistentStoreCoordinator
    }

    private func makeViewModel(
        scanContext: NSManagedObjectContext,
        notificationCenter: NotificationCenter = NotificationCenter(),
        filterService: ConversationFilterService? = nil,
        searchService: ConversationSearchService? = nil,
        windowProvider: ConversationWindowProvider = ConversationWindowProvider()
    ) -> ConversationListViewModel {
        ConversationListViewModel(
            dependencies: .forTesting(
                stack: stack,
                viewContext: viewContext,
                migrationFlags: InMemoryMigrationFlagStore.withConversationListLaunchPassesDone(),
                contactEmailLoader: { _ in [] },
                notificationCenter: notificationCenter,
                searchService: searchService ?? ConversationSearchService(debounceInterval: 10_000_000),
                filterService: filterService
            ),
            windowProvider: windowProvider,
            makeScanContext: { scanContext }
        )
    }

    /// A window of two rows whose scan lists 2 candidates, then 4, then 8.
    private var smallSegmentsProvider: ConversationWindowProvider {
        ConversationWindowProvider(
            configuration: ConversationListWindowConfiguration(
                initialLimit: 2,
                pageSize: 2,
                preloadThreshold: 1,
                contactFilterCandidateMultiplier: 1
            )
        )
    }

    /// createdAt keeps these message-less fixtures inside the stranded-shell grace period, as
    /// in `ConversationListViewModelTests`.
    private func makeConversation(name: String, date: TimeInterval) -> Conversation {
        ConversationBuilder()
            .withDisplayName(name)
            .withSnippet("snippet")
            .visible()
            .withLastMessageDate(Date(timeIntervalSince1970: date))
            .withCreatedAt(Date())
            .build(in: viewContext)
    }

    private func ids(in viewModel: ConversationListViewModel) -> [NSManagedObjectID] {
        viewModel.filteredConversationItems.map(\.id)
    }

    /// Waits for the main queue to run what is already enqueued on it: the view model's
    /// notification sinks deliver through `receive(on: DispatchQueue.main)`, which enqueues at
    /// the post, so a block enqueued after the post runs after them.
    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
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

/// A private-queue context that holds the scan's first listing (the dictionary fetch of
/// Conversation candidates) at a gate and counts every listing.
///
/// `@unchecked Sendable`: its counters and waiters are guarded by `lock`, the gate is a
/// semaphore, and Core Data's own state stays on the context's private queue.
private final class ListingCountingGateContext: NSManagedObjectContext, @unchecked Sendable {
    private let lock = NSLock()
    private var listingCount = 0
    private var reached = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private let gate = DispatchSemaphore(value: 0)

    init(coordinator: NSPersistentStoreCoordinator) {
        super.init(concurrencyType: .privateQueueConcurrencyType)
        persistentStoreCoordinator = coordinator
    }

    required init?(coder: NSCoder) {
        fatalError("not supported in tests")
    }

    var listings: Int {
        lock.withLock { listingCount }
    }

    func waitUntilFirstListing() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if reached {
                lock.unlock()
                continuation.resume()
                return
            }
            waiters.append(continuation)
            lock.unlock()
        }
    }

    func release() {
        gate.signal()
    }

    override func __execute(_ request: NSFetchRequest<NSFetchRequestResult>) throws -> [Any] {
        guard request.entityName == "Conversation", request.resultType == .dictionaryResultType else {
            return try super.__execute(request)
        }
        lock.lock()
        listingCount += 1
        let isFirst = !reached
        reached = true
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        pending.forEach { $0.resume() }
        if isFirst {
            gate.wait()
        }
        return try super.__execute(request)
    }
}

/// A contact set whose read the test answers: the filter's switch waits on it (as in
/// `ConversationListViewModelPagingTests`).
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
