import XCTest
import CoreData
import Combine
@testable import esc_chatmail

/// Pins the view model's registration-independent didSaveObjectIDs delivery:
/// background-context saves must reach the conversation list even when the
/// displayed `Conversation` objects are NOT registered in the observed
/// context.
///
/// Production shape: sync saves rollups on a background context, and the view
/// context's automerge only *refreshes* objects still registered there (per
/// the documented contract; some OS versions deliver more). The list holds
/// objectIDs + value snapshots (never the managed objects), so once a row's
/// `Conversation` deallocates, a merge that updates it can produce no
/// `Conversation` in `objectsDidChange` and the row goes stale until relaunch —
/// the missing unread blue dot.
///
/// Automerge is deliberately OFF here: the simulator's automerge can deliver
/// updates for unregistered objects too, which would mask a broken
/// didSaveObjectIDs subscription. With no merge, that subscription is the
/// only possible delivery path, so these tests fail if it regresses.
///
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
final class ConversationListViewModelBackgroundSaveTests: XCTestCase {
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

    // Revert-check: ConversationListViewModel.handleSiblingContextSave — automerge is off, so the didSaveObjectIDs subscription is the only path that can refresh this deallocated row.
    func testBackgroundSaveUpdatesUnreadForUnregisteredConversation() async throws {
        let viewModel = makeViewModel()
        var conversationID: NSManagedObjectID!

        try autoreleasepool {
            // createdAt: see makeConversation — shields message-less fixtures
            // from the launch repair's stranded-shell sweep.
            let conversation = ConversationBuilder()
                .withDisplayName("Alice")
                .withSnippet("old snippet")
                .visible()
                .withLastMessageDate(Date(timeIntervalSince1970: 300))
                .withCreatedAt(Date())
                .build(in: viewContext)
            try viewContext.save()
            conversationID = conversation.objectID
            viewModel.onAppear(in: viewContext)
        }

        XCTAssertEqual(viewModel.filteredConversationItems.first?.snapshot.inboxUnreadCount, 0)
        // Bug precondition: the row's Conversation must have deallocated, or
        // the registered-object merge path would mask the delivery gap.
        XCTAssertFalse(
            viewContext.registeredObjects.contains { $0.objectID == conversationID },
            "displayed conversation must be unregistered to exercise the delivery gap"
        )

        let backgroundContext = stack.newBackgroundContext()
        try await backgroundContext.perform {
            let conversation = try XCTUnwrap(
                backgroundContext.existingObject(with: conversationID) as? Conversation
            )
            conversation.inboxUnreadCount = 3
            conversation.snippet = "new mail"
            conversation.lastMessageDate = Date(timeIntervalSince1970: 400)
            try backgroundContext.save()
        }

        await waitUntil {
            viewModel.filteredConversationItems.first?.snapshot.inboxUnreadCount == 3
        }
        XCTAssertEqual(viewModel.filteredConversationItems.first?.snapshot.snippet, "new mail")
    }

    // Revert-check: ConversationListViewModel.handleSiblingContextSave — Carol is outside the loaded window, so only the didSaveObjectIDs pipeline can bring her save into the list.
    func testBackgroundSaveBringsOutsideWindowConversationIntoWindow() async throws {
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
        var aliceID: NSManagedObjectID!
        var bobID: NSManagedObjectID!
        var carolID: NSManagedObjectID!

        try autoreleasepool {
            let alice = makeConversation(name: "Alice", snippet: "alpha", date: 300)
            let bob = makeConversation(name: "Bob", snippet: "beta", date: 200)
            let carol = makeConversation(name: "Carol", snippet: "gamma", date: 100)
            try viewContext.save()
            aliceID = alice.objectID
            bobID = bob.objectID
            carolID = carol.objectID
            viewModel.onAppear(in: viewContext)
        }

        XCTAssertEqual(filteredConversationIDs(in: viewModel), [aliceID, bobID])

        // Carol sits outside the loaded window, so she is certainly not
        // registered in the observed context when new mail arrives for her.
        let backgroundContext = stack.newBackgroundContext()
        try await backgroundContext.perform {
            let carol = try XCTUnwrap(
                backgroundContext.existingObject(with: carolID) as? Conversation
            )
            carol.lastMessageDate = Date(timeIntervalSince1970: 400)
            carol.snippet = "newest"
            carol.inboxUnreadCount = 1
            try backgroundContext.save()
        }

        await waitForFilteredConversationIDs([carolID, aliceID], in: viewModel)
        XCTAssertEqual(viewModel.filteredConversationItems.first?.snapshot.inboxUnreadCount, 1)
    }

    // Revert-check: ConversationListViewModel.handleSiblingContextSave — a background delete of an unregistered row reaches the list only through the didSaveObjectIDs pipeline's deleted-ID set.
    func testBackgroundDeleteRemovesRowForUnregisteredConversation() async throws {
        let viewModel = makeViewModel()
        var aliceID: NSManagedObjectID!
        var bobID: NSManagedObjectID!

        try autoreleasepool {
            let alice = makeConversation(name: "Alice", snippet: "alpha", date: 300)
            let bob = makeConversation(name: "Bob", snippet: "beta", date: 200)
            try viewContext.save()
            aliceID = alice.objectID
            bobID = bob.objectID
            viewModel.onAppear(in: viewContext)
        }

        XCTAssertEqual(filteredConversationIDs(in: viewModel), [aliceID, bobID])

        let backgroundContext = stack.newBackgroundContext()
        try await backgroundContext.perform {
            let bob = try backgroundContext.existingObject(with: bobID)
            backgroundContext.delete(bob)
            try backgroundContext.save()
        }

        await waitForFilteredConversationIDs([aliceID], in: viewModel)
    }

    // Revert-check: ConversationListViewModel.handleSiblingContextSave — with automerge off, only the didSaveObjectIDs pipeline can update the two live rows and drop the row a second save deleted before delivery.
    // HONEST SCOPE: this test pins the deleted-row/live-row contract of the delivery, not how it reads the rows: any read of the saved IDs that drops a row the store no longer has passes it (the reads are `conversationsToApply`'s, by key). The tombstone hazard of a read that returns faults is pinned by ConversationListStoreTests' tombstone tests (testListItem_tombstone_isNil, testReplaceAll_tombstone_isSkipped, testApplyChanges_rowBecameATombstone_isRemoved) and ConversationWindowProviderTests.testWindow_aRowTombstonedDuringTheFetch_isNotTheEndOfTheStore; testBackgroundSave_rowDeletedRightAfterTheSavesFirstRead_convergesWithoutTrapping below exercises it through this pipeline, and no revert fails it.
    func testBackgroundSave_rowDeletedBySecondSaveBeforeDelivery_updatesLiveRowsAndDropsDeleted() async throws {
        let viewModel = makeViewModel()
        var aliceID: NSManagedObjectID!
        var bobID: NSManagedObjectID!
        var carolID: NSManagedObjectID!

        try autoreleasepool {
            let alice = makeConversation(name: "Alice", snippet: "alpha", date: 300)
            let bob = makeConversation(name: "Bob", snippet: "beta", date: 200)
            let carol = makeConversation(name: "Carol", snippet: "gamma", date: 100)
            try viewContext.save()
            aliceID = alice.objectID
            bobID = bob.objectID
            carolID = carol.objectID
            viewModel.onAppear(in: viewContext)
        }

        XCTAssertEqual(filteredConversationIDs(in: viewModel), [aliceID, bobID, carolID])

        // performAndWait blocks this (main) thread, so the main queue cannot
        // run either .receive(on: .main) delivery until BOTH saves committed —
        // deterministically pinning the window where Carol's row is already
        // gone from the store when the first save's notification is handled.
        let backgroundContext = stack.newBackgroundContext()
        try backgroundContext.performAndWait {
            let alice = try XCTUnwrap(
                backgroundContext.existingObject(with: aliceID) as? Conversation
            )
            let bob = try XCTUnwrap(
                backgroundContext.existingObject(with: bobID) as? Conversation
            )
            let carol = try XCTUnwrap(
                backgroundContext.existingObject(with: carolID) as? Conversation
            )
            alice.inboxUnreadCount = 2
            alice.snippet = "alpha updated"
            bob.inboxUnreadCount = 1
            bob.snippet = "beta updated"
            carol.snippet = "gamma updated"
            try backgroundContext.save()

            backgroundContext.delete(carol)
            try backgroundContext.save()
        }

        await waitForFilteredConversationIDs([aliceID, bobID], in: viewModel)
        XCTAssertEqual(viewModel.filteredConversationItems.first?.snapshot.snippet, "alpha updated")
        XCTAssertEqual(viewModel.filteredConversationItems.first?.snapshot.inboxUnreadCount, 2)
        XCTAssertEqual(viewModel.filteredConversationItems.last?.snapshot.snippet, "beta updated")
        XCTAssertEqual(viewModel.filteredConversationItems.last?.snapshot.inboxUnreadCount, 1)
    }

    /// A sibling save updates three rows, and one of them is deleted from the store right
    /// after the list's first read of that save (`DeletingAfterFetchContext`): the moment
    /// that used to race, when a returned fault could become a tombstone before the
    /// snapshot build fired it. The list must converge to the two live rows, with their
    /// new snippets, and drop the deleted one.
    // HONEST SCOPE: no one production line was found whose revert fails this test; it pins
    // convergence at that moment. Tried (2026-11-28): applying none of the sibling save's
    // `deletedIDs` (Carol still leaves, through `objectsDidChange`, which Core Data posts
    // when it finds her fault gone), and, measured on the iOS 27.0 simulator, both
    // tombstone guards reverted together (`returnsObjectsAsFaults = false` in
    // `ConversationListChangeFetch.savedConversationsForAdmission` and the KVC read in
    // `ConversationListItem.listableID(of:)`): it still passes. The fault the first
    // read hands back for Carol is filled from the coordinator's row cache, which still
    // holds her row, so no tombstone reaches `admittance`; later reads see her as deleted
    // (`isDeleted`, which `listableID` asks first). The guards are pinned where a real
    // tombstone is made: `ConversationListStoreTests`' tombstone tests (the list item's) and
    // `ConversationWindowProviderTests.testWindow_aRowTombstonedDuringTheFetch_…` (the
    // window fetch's).
    func testBackgroundSave_rowDeletedRightAfterTheSavesFirstRead_convergesWithoutTrapping() async throws {
        let observed = DeletingAfterFetchContext(
            entityName: "Conversation",
            coordinator: stack.persistentContainer.persistentStoreCoordinator
        )
        let viewModel = makeViewModel()
        var aliceID: NSManagedObjectID!
        var bobID: NSManagedObjectID!
        var carolID: NSManagedObjectID!
        // The rows' objects are let go after the first window, so the save's first read
        // hands back fresh rows (or faults, with its guard reverted), not objects the
        // window fetch left materialized.
        try autoreleasepool {
            let alice = makeConversation(name: "Alice", snippet: "alpha", date: 300)
            let bob = makeConversation(name: "Bob", snippet: "beta", date: 200)
            let carol = makeConversation(name: "Carol", snippet: "gamma", date: 100)
            try viewContext.save()
            aliceID = alice.objectID
            bobID = bob.objectID
            carolID = carol.objectID
            viewModel.onAppear(in: observed)
        }
        XCTAssertEqual(filteredConversationIDs(in: viewModel), [aliceID, bobID, carolID])
        XCTAssertNil(observed.registeredObject(for: carolID), "Precondition: Carol's object was let go")
        let changedIDs: [NSManagedObjectID] = [aliceID, bobID, carolID]

        observed.deleteAfterNextFetch(carolID, through: stack.newBackgroundContext())
        let backgroundContext = stack.newBackgroundContext()
        try await backgroundContext.perform {
            for objectID in changedIDs {
                let row = try XCTUnwrap(backgroundContext.existingObject(with: objectID) as? Conversation)
                row.snippet = (row.snippet ?? "") + " updated"
            }
            try backgroundContext.save()
        }

        await waitForFilteredConversationIDs([aliceID, bobID], in: viewModel)
        XCTAssertEqual(viewModel.filteredConversationItems.first?.snapshot.snippet, "alpha updated")
        XCTAssertEqual(viewModel.filteredConversationItems.last?.snapshot.snippet, "beta updated")
    }

    /// A catch-up save touches 50 conversations far past a full window of 3, and one that
    /// now sorts first: only that one enters, the 50 have none of their participants read
    /// into the view context, and paging still reaches them with their new snippets. A
    /// prefetch leaves no trace in the context (it registers no participant, and the
    /// relationship still reads as a fault), so the witness is the requests themselves
    /// (`FetchRecordingContext`): no request carrying the participant prefetch names a row
    /// past the window.
    /// Before, every changed row was fetched with its participants and persons and
    /// snapshotted on the main thread before the trim dropped it (architecture review
    /// 2026-11, conversation-list-ui#5).
    // Revert-check: `conversationsToApply`'s first read (fetching every saved ID with
    // `ConversationListChangeFetch.savedConversations`, the prefetching request, names the
    // 50 rows).
    func testCatchUpSave_rowsPastTheWindow_haveNoParticipantsRead_andPagingStillReachesThem() async throws {
        var windowIDs: [NSManagedObjectID] = []
        var farIDs: [NSManagedObjectID] = []
        var risingID: NSManagedObjectID!
        try autoreleasepool {
            let window = (0..<3).map { index in
                makeConversation(name: "Window \(index)", snippet: "window", date: TimeInterval(1_000 - index))
            }
            let far = (0..<50).map { index -> Conversation in
                let person = PersonBuilder().withEmail("far\(index)@example.com").withDisplayName("Far \(index)").build(in: viewContext)
                return ConversationBuilder()
                    .withDisplayName("Far \(index)")
                    .withSnippet("old")
                    .visible()
                    .withLastMessageDate(Date(timeIntervalSince1970: TimeInterval(500 - index)))
                    .withCreatedAt(Date())
                    .withParticipant(person)
                    .build(in: viewContext)
            }
            let rising = makeConversation(name: "Rising", snippet: "old", date: 100)
            try viewContext.save()
            windowIDs = window.map(\.objectID)
            farIDs = far.map(\.objectID)
            risingID = rising.objectID
            viewContext.reset()
        }
        let observed = FetchRecordingContext(
            recordedEntityName: "Conversation",
            coordinator: stack.persistentContainer.persistentStoreCoordinator
        )

        let viewModel = ConversationListViewModel(
            dependencies: .forTesting(
                stack: stack,
                viewContext: viewContext,
                migrationFlags: InMemoryMigrationFlagStore.withConversationListLaunchPassesDone(),
                contactEmailLoader: { _ in [] }
            ),
            windowProvider: ConversationWindowProvider(
                configuration: ConversationListWindowConfiguration(
                    initialLimit: 3,
                    pageSize: 20,
                    preloadThreshold: 1,
                    contactFilterCandidateMultiplier: 5
                )
            )
        )
        viewModel.onAppear(in: observed)
        XCTAssertEqual(filteredConversationIDs(in: viewModel), windowIDs)

        let changedFarIDs = farIDs
        let changedRisingID: NSManagedObjectID = risingID
        let backgroundContext = stack.newBackgroundContext()
        try await backgroundContext.perform {
            for objectID in changedFarIDs {
                let conversation = try XCTUnwrap(backgroundContext.existingObject(with: objectID) as? Conversation)
                conversation.snippet = "updated"
            }
            let rising = try XCTUnwrap(backgroundContext.existingObject(with: changedRisingID) as? Conversation)
            rising.lastMessageDate = Date(timeIntervalSince1970: 2_000)
            try backgroundContext.save()
        }

        await waitForFilteredConversationIDs([risingID, windowIDs[0], windowIDs[1]], in: viewModel)
        let namedForParticipants = observed.objectIDsNamed(byRequestsPrefetching: "participants")
        XCTAssertTrue(
            namedForParticipants.contains(risingID),
            "Precondition: the recording sees the admitted row's prefetching read"
        )
        XCTAssertTrue(
            namedForParticipants.isDisjoint(with: farIDs),
            "No participant of a row past the window is read"
        )

        for _ in 0..<5 {
            guard let last = viewModel.filteredConversationItems.last else { break }
            viewModel.loadMoreIfNeeded(currentItem: last)
        }
        let shownFar = viewModel.filteredConversationItems.filter { farIDs.contains($0.id) }
        XCTAssertEqual(shownFar.map(\.id), farIDs, "Paging reaches every skipped row, in order")
        XCTAssertEqual(Set(shownFar.map(\.snapshot.snippet)), ["updated"])
    }

    // MARK: - didSaveObjectIDs relevance guard

    func testSaveRelevanceGuard_messageOnlyObjectIDs_areIrrelevant() throws {
        let conversation = ConversationBuilder().visible().build(in: viewContext)
        let message = MessageBuilder().inConversation(conversation).build(in: viewContext)
        try viewContext.save()

        let userInfo: [AnyHashable: Any] = [NSUpdatedObjectIDsKey: Set([message.objectID])]
        XCTAssertFalse(ConversationListViewModel.isRelevantConversationSave(userInfo))
    }

    func testSaveRelevanceGuard_conversationObjectIDs_areRelevantInEverySet() throws {
        let conversation = ConversationBuilder().visible().build(in: viewContext)
        try viewContext.save()

        for key in [NSInsertedObjectIDsKey, NSUpdatedObjectIDsKey, NSDeletedObjectIDsKey] {
            let userInfo: [AnyHashable: Any] = [key: Set([conversation.objectID])]
            XCTAssertTrue(
                ConversationListViewModel.isRelevantConversationSave(userInfo),
                "conversation objectID in \(key) must be relevant"
            )
        }
    }

    func testSaveRelevanceGuard_emptyOrNilUserInfo_isIrrelevant() {
        XCTAssertFalse(ConversationListViewModel.isRelevantConversationSave(nil))
        XCTAssertFalse(ConversationListViewModel.isRelevantConversationSave([:]))
    }

    // MARK: - Helpers

    /// onAppear schedules a deferred contacts-cache load whose filter
    /// callback refetches the whole window from the store — which would
    /// deliver the background save regardless of the didSaveObjectIDs
    /// subscription and mask a regression in it. An empty contact loader
    /// leaves the cache unchanged, so no refetch fires and that
    /// subscription is the only delivery path.
    private func makeViewModel(
        windowProvider: ConversationWindowProvider = ConversationWindowProvider()
    ) -> ConversationListViewModel {
        ConversationListViewModel(
            dependencies: .forTesting(
                stack: stack,
                viewContext: viewContext,
                contactEmailLoader: { _ in [] }
            ),
            windowProvider: windowProvider
        )
    }

    /// createdAt keeps these message-less fixtures inside the stranded-shell
    /// grace period: with test-owned storage the launch repair scheduled by
    /// onAppear(in:) sweeps THIS suite's store, and without createdAt it
    /// would archive every saved conversation that has a lastMessageDate but
    /// no Message rows mid-test.
    private func makeConversation(name: String, snippet: String, date: TimeInterval) -> Conversation {
        ConversationBuilder()
            .withDisplayName(name)
            .withSnippet(snippet)
            .visible()
            .withLastMessageDate(Date(timeIntervalSince1970: date))
            .withCreatedAt(Date())
            .build(in: viewContext)
    }

    private func filteredConversationIDs(in viewModel: ConversationListViewModel) -> [NSManagedObjectID] {
        viewModel.filteredConversationItems.map(\.id)
    }

    /// Polls `condition` until it holds or `timeout` elapses. The condition is
    /// checked before the deadline on every pass, so a main-thread stall longer
    /// than the timeout cannot fail a condition that came true during the stall.
    private func waitUntil(
        timeout: TimeInterval = 10.0,
        pollIntervalNanoseconds: UInt64 = 50_000_000,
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

    private func waitForFilteredConversationIDs(
        _ expectedIDs: [NSManagedObjectID],
        in viewModel: ConversationListViewModel,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await waitUntil(file: file, line: line) {
            self.filteredConversationIDs(in: viewModel) == expectedIDs
        }
        XCTAssertEqual(filteredConversationIDs(in: viewModel), expectedIDs, file: file, line: line)
    }
}
