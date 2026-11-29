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
    // Revert-check: `replayLiveChanges(liveChanges)` in `finishScan`'s success path (Alpha two
    // is missing once the scan lands).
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

    // MARK: - Helpers

    private var coordinator: NSPersistentStoreCoordinator {
        stack.persistentContainer.persistentStoreCoordinator
    }

    private func makeViewModel(
        scanContext: NSManagedObjectContext,
        notificationCenter: NotificationCenter = NotificationCenter()
    ) -> ConversationListViewModel {
        ConversationListViewModel(
            dependencies: .forTesting(
                stack: stack,
                viewContext: viewContext,
                migrationFlags: InMemoryMigrationFlagStore.withConversationListLaunchPassesDone(),
                contactEmailLoader: { _ in [] },
                notificationCenter: notificationCenter,
                searchService: ConversationSearchService(debounceInterval: 10_000_000)
            ),
            makeScanContext: { scanContext }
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
