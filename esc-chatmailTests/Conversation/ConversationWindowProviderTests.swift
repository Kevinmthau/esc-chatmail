import XCTest
import CoreData
@testable import esc_chatmail

/// Direct tests for `ConversationWindowProvider.fetchWindow` — no view model.
/// F31: the filtered-paging path (`fetchFilteredWindow`) pages persisted rows
/// with `includesPendingChanges = false` and hand-merges the context's pending
/// conversations exactly once; these tests pin that merge's insert / update /
/// archive / delete handling and the paging loop's limit stop. The two
/// pending-insert tests moved here from `ConversationListViewModelTests`,
/// which now covers only view-model-routed windowing.
///
/// Every fixture, save, and assertion goes through the suite's `viewContext`, a
/// main-queue context from `TestCoreDataStack.makeMainQueueViewContext()`,
/// never `stack.viewContext`, which is private-queue.
/// `ConversationWindowProvider` is not actor-isolated itself, but it fetches
/// and reads pending objects on whatever context it is given
/// (`ConversationWindowProvider.swift:60`) on the caller's thread — here this
/// `@MainActor` test body, and in production `ConversationListViewModel` on
/// the main-queue view context. Either way the context must be main-queue for
/// those accesses to be on-queue. See that helper for what the private-queue
/// shape races.
///
/// HONEST SCOPE: no test here can reproduce that race on demand. With
/// `-com.apple.CoreData.ConcurrencyDebug 1` the old shape traps and this shape
/// runs clean.
@MainActor
final class ConversationWindowProviderTests: XCTestCase {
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

    // Revert-check: ConversationWindowProvider.fetchFilteredWindow — its persisted-only paging plus single pending-merge is what keeps the pending row deduplicated without skipping saved candidates.
    func testFilteredPagingMergesPendingConversationOnceWithoutSkippingSavedCandidates() throws {
        var savedMatchCandidate: Conversation?
        for index in 0..<11 {
            let conversation = makeConversation(
                name: "Saved \(index)",
                snippet: "candidate",
                date: TimeInterval(1_000 - index)
            )
            if index == 9 {
                savedMatchCandidate = conversation
            }
        }
        try saveViewContext()

        let pendingMatch = makeConversation(
            name: "Pending",
            snippet: "optimistic",
            date: 2_000
        )
        viewContext.processPendingChanges()
        let savedMatch = try XCTUnwrap(savedMatchCandidate)
        let matchingIDs = Set([pendingMatch.objectID, savedMatch.objectID])

        let window = try makeProvider().fetchWindow(
            in: viewContext,
            limit: 2,
            searchText: "",
            filter: .contacts,
            matchesVisibility: { matchingIDs.contains($0.objectID) }
        )

        XCTAssertEqual(window.map(\.objectID), [pendingMatch.objectID, savedMatch.objectID])
        XCTAssertEqual(Set(window.map(\.objectID)).count, window.count)
    }

    // Revert-check: ConversationWindowProvider.fetchWindow's canMatchCurrentFilter early return — without it the empty contact filter would scan (and page through) every fetched candidate.
    func testContactFilterWithEmptyCacheSkipsCandidateScan() throws {
        for index in 0..<10 {
            _ = makeConversation(
                name: "Other \(index)",
                snippet: "not a contact",
                date: TimeInterval(300 - index)
            )
        }
        try saveViewContext()

        let window = try makeProvider().fetchWindow(
            in: viewContext,
            limit: 2,
            searchText: "",
            filter: .contacts,
            canMatchCurrentFilter: false,
            matchesVisibility: { _ in
                XCTFail("Empty contact filters should not scan fetched candidates")
                return false
            }
        )

        XCTAssertTrue(window.isEmpty)
    }

    // Revert-check: fetchFilteredWindow's pending merge (the
    // pendingVisibleConversations union) — persisted-only paging
    // (includesPendingChanges = false) leaves Carol at her stale persisted
    // position, beyond the rows a limit-2 scan ever reaches, so only the
    // merge can deliver her pending re-sort; dropping it loses the row.
    func testFetchWindow_pendingUpdateMovesRowToTop_mergesRowOnceAtNewPosition() throws {
        var newestSavedCandidate: Conversation?
        for index in 0..<10 {
            let conversation = makeConversation(
                name: "Saved \(index)",
                date: TimeInterval(1_000 - index)
            )
            if index == 0 {
                newestSavedCandidate = conversation
            }
        }
        let carol = makeConversation(name: "Carol", date: 100)
        try saveViewContext()

        // Pending re-sort: the update is deliberately unsaved, so the
        // persisted pages still hold Carol at date 100 while her in-memory
        // sort key says she now leads the list.
        carol.lastMessageDate = Date(timeIntervalSince1970: 2_000)
        viewContext.processPendingChanges()

        let newestSaved = try XCTUnwrap(newestSavedCandidate)
        let window = try makeProvider().fetchWindow(
            in: viewContext,
            limit: 2,
            searchText: "",
            filter: .contacts,
            matchesVisibility: { _ in true }
        )

        XCTAssertEqual(window.map(\.objectID), [carol.objectID, newestSaved.objectID])
        XCTAssertEqual(Set(window.map(\.objectID)).count, window.count)
    }

    // Revert-check: the archivedAt == nil filter on fetchFilteredWindow's
    // pendingVisibleConversations — the persisted page still matches Bob's
    // saved archivedAt == nil state, and only the pending-merge filter keeps
    // his unsaved archive out of the window.
    func testFetchWindow_pendingArchive_excludesRowFromFilteredWindow() throws {
        let alice = makeConversation(name: "Alice", date: 300)
        let bob = makeConversation(name: "Bob", date: 200)
        try saveViewContext()

        // Unsaved archive: SQLite still holds archivedAt == nil for Bob, so
        // the store predicate alone cannot exclude him.
        bob.archivedAt = Date(timeIntervalSince1970: 500)
        viewContext.processPendingChanges()

        let window = try makeProvider().fetchWindow(
            in: viewContext,
            limit: 2,
            searchText: "",
            filter: .contacts,
            matchesVisibility: { _ in true }
        )

        XCTAssertEqual(window.map(\.objectID), [alice.objectID])
    }

    // Revert-check: fetchFilteredWindow's pending deletion handling —
    // context.deletedObjects joins the pending set (excluding Bob from the
    // persisted page SQLite still returns until save) and the !isDeleted
    // filter keeps him out of the merge; reverting either half resurrects
    // the deleted row.
    func testFetchWindow_pendingDelete_excludesRowFromFilteredWindow() throws {
        let alice = makeConversation(name: "Alice", date: 300)
        let bob = makeConversation(name: "Bob", date: 200)
        try saveViewContext()

        // Unsaved delete: SQLite still returns Bob's row until save.
        viewContext.delete(bob)
        viewContext.processPendingChanges()

        let window = try makeProvider().fetchWindow(
            in: viewContext,
            limit: 2,
            searchText: "",
            filter: .contacts,
            matchesVisibility: { _ in true }
        )

        XCTAssertEqual(window.map(\.objectID), [alice.objectID])
    }

    // Revert-check: fetchFilteredWindow's mid-chunk limit stop (the
    // `persistedVisibleConversations.count < limit` guard). The returned
    // window survives the guard's removal — the final prefix(limit) still
    // trims — so this pins the scan cost instead: reaching the limit
    // mid-batch must stop evaluating candidates, observed through the
    // matchesVisibility call count.
    func testFetchWindow_limitReachedMidCandidateBatch_stopsScanningCandidates() throws {
        var savedConversations: [Conversation] = []
        for index in 0..<10 {
            savedConversations.append(
                makeConversation(name: "Saved \(index)", date: TimeInterval(1_000 - index))
            )
        }
        try saveViewContext()

        var visibilityChecks = 0
        let window = try makeProvider().fetchWindow(
            in: viewContext,
            limit: 2,
            searchText: "",
            filter: .contacts,
            matchesVisibility: { _ in
                visibilityChecks += 1
                return true
            }
        )

        XCTAssertEqual(
            window.map(\.objectID),
            [savedConversations[0].objectID, savedConversations[1].objectID]
        )
        // limit 2 < the chunk of 10: the third through tenth candidates of
        // the first chunk must never be evaluated.
        XCTAssertEqual(visibilityChecks, 2)
    }

    // MARK: - Completeness

    /// A row another context deletes between the window fetch's ID query and the faulting
    /// of its rows is a tombstone, which the window drops, so it comes back one row short
    /// of the limit. That is not the end of the store's rows, and the window must not say
    /// it is: counted from the rows, the list latched "all loaded" and paged no more, and
    /// on the Mac nothing reloads (PR 527's review). The race is made deterministic by
    /// deleting right after the fetch returns (`DeletingAfterFetchContext`), on a SQLite
    /// store, where a deleted row is really gone.
    // Revert-check: `isComplete: candidates.count < limit` in
    // `fetchWindowReportingCompleteness` (counted from the returned rows, the window reads
    // as complete).
    func testWindow_aRowTombstonedDuringTheFetch_isNotTheEndOfTheStore() throws {
        let sqliteStack = TestCoreDataStack(storeKind: .sqlite)
        let setup = sqliteStack.makeMainQueueViewContext()
        let alice = ConversationBuilder().withDisplayName("Alice").visible()
            .withLastMessageDate(Date(timeIntervalSince1970: 300)).build(in: setup)
        let bob = ConversationBuilder().withDisplayName("Bob").visible()
            .withLastMessageDate(Date(timeIntervalSince1970: 200)).build(in: setup)
        _ = ConversationBuilder().withDisplayName("Carol").visible()
            .withLastMessageDate(Date(timeIntervalSince1970: 100)).build(in: setup)
        try setup.save()
        let context = DeletingAfterFetchContext(
            entityName: "Conversation",
            coordinator: sqliteStack.persistentContainer.persistentStoreCoordinator
        )
        context.deleteAfterNextFetch(bob.objectID, through: sqliteStack.newBackgroundContext())

        let window = try ConversationWindowProvider().fetchWindowReportingCompleteness(
            in: context,
            limit: 2,
            searchText: "",
            filter: .all,
            matchesVisibility: { _ in true }
        )

        XCTAssertEqual(window.rows.map(\.objectID), [alice.objectID], "Precondition: Bob came back a tombstone and was dropped")
        XCTAssertFalse(window.isComplete)
    }

    func testWindow_storeShorterThanTheLimit_isComplete() throws {
        let alice = makeConversation(name: "Alice", date: 300)
        try saveViewContext()

        let window = try makeProvider().fetchWindowReportingCompleteness(
            in: viewContext,
            limit: 2,
            searchText: "",
            filter: .all,
            matchesVisibility: { _ in true }
        )

        XCTAssertEqual(window.rows.map(\.objectID), [alice.objectID])
        XCTAssertTrue(window.isComplete)
    }

    /// The filtered scan is complete when it ran out of the store before finding the
    /// limit's worth of visible rows, and not when it found them.
    // Revert-check: the `persistedVisibleConversations.count < limit` term of
    // `fetchFilteredWindow`'s completeness (without it a full filtered window reads as
    // final).
    func testFilteredWindow_completeOnlyWhenTheScanRanOutOfTheStore() throws {
        _ = makeConversation(name: "Alice", snippet: "match", date: 300)
        _ = makeConversation(name: "Bob", snippet: "other", date: 200)
        try saveViewContext()

        let short = try makeProvider().fetchWindowReportingCompleteness(
            in: viewContext,
            limit: 2,
            searchText: "match",
            filter: .all,
            matchesVisibility: { $0.snippet == "match" }
        )
        XCTAssertEqual(short.rows.count, 1)
        XCTAssertTrue(short.isComplete)

        _ = makeConversation(name: "Carol", snippet: "match", date: 100)
        try saveViewContext()
        let full = try makeProvider().fetchWindowReportingCompleteness(
            in: viewContext,
            limit: 2,
            searchText: "match",
            filter: .all,
            matchesVisibility: { $0.snippet == "match" }
        )
        XCTAssertEqual(full.rows.count, 2)
        XCTAssertFalse(full.isComplete)
    }

    // MARK: - Keyset pages

    /// Keyset pages, each started after the previous one's last row, must add up to the
    /// window a full fetch reads, in its order: on a SQLite store, where the keyset term is
    /// SQL for stored rows and is evaluated in memory for the context's pending ones, with
    /// pinned rows, rows sharing a date (ordered by UUID), rows with no date, an unsaved row
    /// that ties with stored ones, and unsaved changes to stored rows: one moved earlier into
    /// a tie, one moved later, a pinned row unpinned, and unread state flipped both ways.
    /// Both filters that page by keyset.
    // Revert-check (one at a time, in `SortKey.storePredicateForRowsAfter`): dropping
    // `OR lastMessageDate == nil` loses the dateless rows; `id > %@` as `id >= %@` repeats
    // each page's last row; dropping the `pinned == NO` disjunct stops after the pinned rows.
    func testKeysetPages_addUpToAFullFetch_withPinsDateTiesAndNoDates() throws {
        let sqliteStack = TestCoreDataStack(storeKind: .sqlite)
        let context = sqliteStack.makeMainQueueViewContext()
        func row(_ name: String, date: TimeInterval?, pinned: Bool = false, unread: Int32 = 0) -> Conversation {
            let builder = ConversationBuilder().withDisplayName(name).visible().withUnreadCount(unread)
            if let date { _ = builder.withLastMessageDate(Date(timeIntervalSince1970: date)) }
            if pinned { _ = builder.setPinned() }
            let conversation = builder.build(in: context)
            if date == nil { conversation.lastMessageDate = nil }
            return conversation
        }
        _ = row("Pinned new", date: 500, pinned: true, unread: 1)
        let pinnedUndated = row("Pinned undated", date: nil, pinned: true)
        let newest = row("Newest", date: 400, unread: 2)
        let ties = (0..<5).map { index in
            row("Tie \(index)", date: 300, unread: index.isMultiple(of: 2) ? 1 : 0)
        }
        let moved = row("Moved", date: 200, unread: 1)
        let older = row("Older", date: 100)
        _ = row("Undated a", date: nil, unread: 1)
        _ = row("Undated b", date: nil)
        _ = row("Archived", date: 450)
        let archived = try XCTUnwrap(
            context.registeredObjects.compactMap { $0 as? Conversation }.first { $0.displayName == "Archived" }
        )
        archived.archivedAt = Date()
        try context.save()
        _ = row("Unsaved tie", date: 300, unread: 1)
        moved.lastMessageDate = Date(timeIntervalSince1970: 300)
        newest.lastMessageDate = Date(timeIntervalSince1970: 150)
        pinnedUndated.pinned = false
        ties[0].inboxUnreadCount = 0
        older.inboxUnreadCount = 1
        context.processPendingChanges()

        let provider = ConversationWindowProvider()
        for filter in [ConversationFilter.all, .unread] {
            let visible: (Conversation) -> Bool = { filter == .unread ? $0.inboxUnreadCount > 0 : true }
            let full = try provider.fetchWindowReportingCompleteness(
                in: context, limit: 100, searchText: "", filter: filter, matchesVisibility: visible
            )
            XCTAssertTrue(full.isComplete, "\(filter)")

            // Several page sizes, so that a page boundary falls on a pinned row, inside a
            // run of equal dates, and between dated and dateless rows.
            for pageSize in 1...3 {
                var paged = try provider.fetchWindowReportingCompleteness(
                    in: context, limit: pageSize, searchText: "", filter: filter, matchesVisibility: visible
                ).rows
                var isComplete = false
                var pages = 0
                while !isComplete, let last = paged.last, pages < 30 {
                    let page = try provider.fetchPage(
                        in: context,
                        after: ConversationListItem.SortKey(conversation: last),
                        limit: pageSize,
                        filter: filter,
                        matchesVisibility: visible
                    )
                    paged += page.rows
                    isComplete = page.isComplete
                    pages += 1
                }

                XCTAssertTrue(isComplete, "\(filter), pages of \(pageSize): the pages reached the end")
                XCTAssertEqual(
                    paged.map { $0.displayName ?? "" },
                    full.rows.map { $0.displayName ?? "" },
                    "\(filter), pages of \(pageSize)"
                )
            }
        }
    }

    /// A search and the contact filters re-check rows in memory, and their page is that scan
    /// begun after the edge (architecture review 2026-11, conversation-list-ui#2): pages of any
    /// size add up to one fetch of the whole window, with candidates the check rejects, a run
    /// of equal dates, a pinned row, and unsaved rows on both sides of an edge (an insert
    /// ahead, an insert in the tie, a stored row edited to match).
    // Revert-check (one at a time): dropping `edge.storePredicateForRowsAfter` from
    // `fetchPage`'s request (each page scans from the first row again and repeats it); and
    // the edge test on the pending rows in `fetchFilteredWindow` (an unsaved row before the
    // edge is in every page).
    func testScanPages_searchAndContactFilter_addUpToAFullFetch() throws {
        let sqliteStack = TestCoreDataStack(storeKind: .sqlite)
        let context = sqliteStack.makeMainQueueViewContext()
        func row(_ name: String, date: TimeInterval, snippet: String = "nothing", pinned: Bool = false) -> Conversation {
            let builder = ConversationBuilder()
                .withDisplayName(name)
                .withSnippet(snippet)
                .visible()
                .withLastMessageDate(Date(timeIntervalSince1970: date))
            if pinned { _ = builder.setPinned() }
            return builder.build(in: context)
        }
        _ = row("Bob Pinned", date: 100, pinned: true)
        _ = row("Alice", date: 900, snippet: "lunch with bob?")
        _ = row("Carol", date: 800)
        _ = row("Bobby", date: 700)
        _ = row("Dave", date: 600)
        for index in 0..<4 {
            _ = row("Bob tie \(index)", date: 500)
        }
        _ = row("Erin", date: 400)
        let edited = row("Frank", date: 300)
        _ = row("Bob old", date: 200)
        try context.save()
        _ = row("Bob unsaved new", date: 850)
        _ = row("Bob unsaved tie", date: 500)
        edited.displayName = "Frank (bob)"
        context.processPendingChanges()

        let provider = ConversationWindowProvider()
        let searchMatches: (Conversation) -> Bool = { conversation in
            [conversation.displayName, conversation.snippet].contains { text in
                text?.range(of: "bob", options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
        }
        let cases: [(name: String, searchText: String, filter: ConversationFilter, visible: (Conversation) -> Bool)] = [
            ("search", "bob", .all, searchMatches),
            ("contacts", "", .contacts, { ($0.displayName ?? "").contains("o") })
        ]
        for testCase in cases {
            let full = try provider.fetchWindowReportingCompleteness(
                in: context, limit: 100, searchText: testCase.searchText, filter: testCase.filter,
                matchesVisibility: testCase.visible
            )
            XCTAssertTrue(full.isComplete, testCase.name)
            XCTAssertGreaterThan(full.rows.count, 6, "\(testCase.name): precondition, several pages")

            for pageSize in 1...3 {
                var paged = try provider.fetchWindowReportingCompleteness(
                    in: context, limit: pageSize, searchText: testCase.searchText, filter: testCase.filter,
                    matchesVisibility: testCase.visible
                ).rows
                var isComplete = false
                var pages = 0
                while !isComplete, let last = paged.last, pages < 30 {
                    let page = try provider.fetchPage(
                        in: context,
                        after: ConversationListItem.SortKey(conversation: last),
                        limit: pageSize,
                        searchText: testCase.searchText,
                        filter: testCase.filter,
                        matchesVisibility: testCase.visible
                    )
                    paged += page.rows
                    isComplete = page.isComplete
                    pages += 1
                }

                XCTAssertTrue(isComplete, "\(testCase.name), pages of \(pageSize): the pages reached the end")
                XCTAssertEqual(
                    paged.map { $0.displayName ?? "" },
                    full.rows.map { $0.displayName ?? "" },
                    "\(testCase.name), pages of \(pageSize)"
                )
            }
        }
    }

    /// Another context's save lands while the check runs, after it has read the first chunk
    /// of candidates: it archives a row that chunk read, which takes the row out of the rows
    /// the query lists. The candidates were listed in one statement before the check began,
    /// so no row after it is passed over. The batches read by OFFSET that this replaced
    /// listed the second batch after the save, one row further on than the first batch had
    /// read, and passed over the first match there for good: the next page starts after the
    /// window's last row (this change's review, reproduced by a probe under Contacts).
    // Revert-check: the OFFSET batches `fetchFilteredWindow` read before (each batch a fetch
    // of the candidate count at an offset of the rows read so far): Ruth, the first row of
    // the second batch, is passed over and the window is Quinn and Sam.
    func testFilteredWindow_aSaveWhileTheCheckRuns_passesOverNoRow() throws {
        let sqliteStack = TestCoreDataStack(storeKind: .sqlite)
        let context = sqliteStack.makeMainQueueViewContext()
        func row(_ name: String, date: TimeInterval) -> Conversation {
            ConversationBuilder()
                .withDisplayName(name)
                .withSnippet("snippet")
                .visible()
                .withLastMessageDate(Date(timeIntervalSince1970: date))
                .build(in: context)
        }
        // A chunk is 10 candidates at limit 2. Quinn matches in the first; the save comes when
        // the check reaches its last row; Ruth and Sam match in the second.
        let quinn = row("Quinn match", date: 1_000)
        let firstChunk = (1...9).map { row("Other \($0)", date: TimeInterval(1_000 - $0)) }
        let ruth = row("Ruth match", date: 900)
        _ = row("Sam match", date: 899)
        _ = row("Other late", date: 898)
        try context.save()
        let archivedID = firstChunk[2].objectID
        let lastOfTheFirstChunk = try XCTUnwrap(firstChunk.last?.displayName)
        var savedWhileChecking = false

        let window = try makeProvider().fetchWindowReportingCompleteness(
            in: context,
            limit: 2,
            searchText: "",
            filter: .contacts,
            matchesVisibility: { conversation in
                if conversation.displayName == lastOfTheFirstChunk, !savedWhileChecking {
                    savedWhileChecking = true
                    Self.archiveStoredRow(archivedID, in: sqliteStack)
                }
                return conversation.displayName?.hasSuffix("match") == true
            }
        )

        XCTAssertTrue(savedWhileChecking, "Precondition: the save landed while the check ran")
        XCTAssertEqual(window.rows.map(\.objectID), [quinn.objectID, ruth.objectID])
        XCTAssertFalse(window.isComplete)
    }

    /// A save moves a candidate the page has listed and not yet read to the top. Read with its
    /// new place it sorts before the edge; appended, it sat past rows that sort after it, and
    /// its merge, which finds the same key there, never moved it (this change's second
    /// review, reproduced by a probe). It is left out of the page, and its merge places it.
    // Revert-check: `isPastTheEdge(conversation)` in `fetchFilteredWindow`'s check (Sam is in
    // the page, before Xena).
    func testFilteredPage_aRowASaveMovesBeforeTheEdge_isLeftToItsMerge() throws {
        let sqliteStack = TestCoreDataStack(storeKind: .sqlite)
        let setup = sqliteStack.makeMainQueueViewContext()
        func row(_ name: String, date: TimeInterval) -> Conversation {
            ConversationBuilder()
                .withDisplayName(name)
                .withSnippet("snippet")
                .visible()
                .withLastMessageDate(Date(timeIntervalSince1970: date))
                .build(in: setup)
        }
        _ = row("W0 match", date: 1_000)
        let lastOfTheWindow = row("W1 match", date: 999)
        _ = row("Xena match", date: 998)
        let sam = row("Sam match", date: 997)
        _ = row("Yan match", date: 996)
        try setup.save()
        let edge = ConversationListItem.SortKey(conversation: lastOfTheWindow)
        let samID = sam.objectID
        // The list's context, which has read none of the rows yet.
        let context = ChangingAfterFetchContext(
            entityName: "Conversation",
            coordinator: sqliteStack.persistentContainer.persistentStoreCoordinator
        )
        context.changeAfterNextFetch(through: sqliteStack.newBackgroundContext()) { other in
            let storedSam = try other.existingObject(with: samID) as? Conversation
            storedSam?.lastMessageDate = Date(timeIntervalSince1970: 50_000)
        }

        let page = try makeProvider().fetchPage(
            in: context,
            after: edge,
            limit: 2,
            filter: .contacts,
            matchesVisibility: { $0.displayName?.hasSuffix("match") == true }
        )

        XCTAssertEqual(page.rows.compactMap(\.displayName), ["Xena match", "Yan match"])
    }

    /// The candidates are listed a bounded segment at a time, each after the last candidate
    /// the one before listed, at its stored place, and never an offset: 10 here at limit 2,
    /// then twice that for the 15 left. One statement listing every candidate past the edge
    /// cost a whole listing of a dense search's or Contacts' rows at every keystroke and page
    /// (this change's second review: 49,900 rows in about 100 ms for a dense Contacts set of
    /// 50,000), and segments of one size made a sparse scan's cost the square of the rows it
    /// passed (its third review: 200 statements and about 6 s for a sparse Contacts page).
    // Revert-check (one at a time): `request.fetchLimit = limit` in `storedCandidates` (one
    // listing of all 25); and `segmentSize *= 2` in `fetchFilteredWindow` (three listings of 10).
    func testFilteredWindow_listsItsCandidatesInBoundedSegments() throws {
        let sqliteStack = TestCoreDataStack(storeKind: .sqlite)
        let setup = sqliteStack.makeMainQueueViewContext()
        for index in 0..<25 {
            _ = ConversationBuilder()
                .withDisplayName("Row \(index)")
                .visible()
                .withLastMessageDate(Date(timeIntervalSince1970: TimeInterval(1_000 - index)))
                .build(in: setup)
        }
        try setup.save()
        let context = FetchRecordingContext(
            recordedEntityName: "Conversation",
            coordinator: sqliteStack.persistentContainer.persistentStoreCoordinator
        )

        let window = try makeProvider().fetchWindowReportingCompleteness(
            in: context,
            limit: 2,
            searchText: "",
            filter: .contacts,
            matchesVisibility: { $0.displayName == "Row 22" }
        )

        XCTAssertEqual(window.rows.compactMap(\.displayName), ["Row 22"])
        XCTAssertTrue(window.isComplete)
        let listings = context.executedRequests.filter { $0.resultType == .dictionaryResultType }
        let formats = listings.map { $0.predicate?.predicateFormat ?? "" }
        XCTAssertEqual(listings.map(\.fetchLimit), [10, 20], "\(formats)")
        XCTAssertTrue(listings.allSatisfy { $0.fetchOffset == 0 })
        XCTAssertFalse(formats.first?.contains("id > ") ?? true, "The window's first segment starts at the first row")
        XCTAssertTrue(formats.dropFirst().allSatisfy { $0.contains("id > ") }, "\(formats)")
    }

    /// The check reads the list's context, whose copy of a stored row can be older than the
    /// statement that listed it: here Bob's copy is dated earlier than the store has him, so
    /// it sorts after Carol, a match the check stopped before reading. Placed by that copy, he
    /// would end the window past her; the window ends at the last candidate read, at its
    /// place in the statement, and Bob waits for his merge, which brings him in at his place.
    // Revert-check: `isWithinWhatWasRead` on `fetchFilteredWindow`'s stored rows (Bob ends
    // the window, past Carol).
    func testFilteredWindow_aStaleCopySortingPastTheLastCandidateRead_isLeftOut() throws {
        let (sqliteStack, context, bob) = try staleBobStore(bobsStoredDate: 250, bobsCopyDate: 50)

        let window = try makeProvider().fetchWindowReportingCompleteness(
            in: context,
            limit: 2,
            searchText: "",
            filter: .contacts,
            matchesVisibility: { $0.displayName?.hasSuffix("match") == true }
        )

        XCTAssertEqual(bob.lastMessageDate, Date(timeIntervalSince1970: 50), "Precondition: the copy of Bob stayed stale")
        XCTAssertEqual(window.rows.compactMap(\.displayName), ["Alice match"])
        XCTAssertFalse(window.isComplete)
        withExtendedLifetime(sqliteStack) {}
    }

    /// The same with an unsaved match sorting between Carol and Bob's copy: with Bob left out,
    /// it would fill his place and end the window past Carol, whom nothing read.
    // Revert-check: `isWithinWhatWasRead` on `fetchFilteredWindow`'s pending rows (the
    // unsaved row ends the window, past Carol).
    func testFilteredWindow_anUnsavedRowPastTheLastCandidateRead_isLeftOut() throws {
        let (sqliteStack, context, bob) = try staleBobStore(bobsStoredDate: 250, bobsCopyDate: 50)
        _ = ConversationBuilder()
            .withDisplayName("Unsaved match")
            .withSnippet("snippet")
            .visible()
            .withLastMessageDate(Date(timeIntervalSince1970: 100))
            .build(in: context)
        context.processPendingChanges()

        let window = try makeProvider().fetchWindowReportingCompleteness(
            in: context,
            limit: 2,
            searchText: "",
            filter: .contacts,
            matchesVisibility: { $0.displayName?.hasSuffix("match") == true }
        )

        XCTAssertEqual(bob.lastMessageDate, Date(timeIntervalSince1970: 50), "Precondition: the copy of Bob stayed stale")
        XCTAssertEqual(window.rows.compactMap(\.displayName), ["Alice match"])
        XCTAssertFalse(window.isComplete)
        withExtendedLifetime(sqliteStack) {}
    }

    /// Alice (300), Bob and Carol (200), all matches, saved; then Bob's date changed from
    /// another context to `bobsStoredDate`, which nothing merges into the returned context,
    /// whose copy of Bob stays at `bobsCopyDate` for as long as the caller holds `bob`: the
    /// context holds its objects weakly, and a copy let go is read again from the store.
    private func staleBobStore(
        bobsStoredDate: TimeInterval,
        bobsCopyDate: TimeInterval
    ) throws -> (stack: TestCoreDataStack, context: NSManagedObjectContext, bob: Conversation) {
        let sqliteStack = TestCoreDataStack(storeKind: .sqlite)
        let context = sqliteStack.makeMainQueueViewContext()
        func row(_ name: String, date: TimeInterval) -> Conversation {
            ConversationBuilder()
                .withDisplayName(name)
                .withSnippet("snippet")
                .visible()
                .withLastMessageDate(Date(timeIntervalSince1970: date))
                .build(in: context)
        }
        _ = row("Alice match", date: 300)
        let bob = row("Bob match", date: bobsCopyDate)
        _ = row("Carol match", date: 200)
        try context.save()
        let other = sqliteStack.newBackgroundContext()
        let bobID = bob.objectID
        try other.performAndWait {
            let storedBob = try other.existingObject(with: bobID) as? Conversation
            storedBob?.lastMessageDate = Date(timeIntervalSince1970: bobsStoredDate)
            try other.save()
        }
        XCTAssertEqual(bob.lastMessageDate, Date(timeIntervalSince1970: bobsCopyDate), "Precondition: the copy of Bob is stale")
        return (sqliteStack, context, bob)
    }

    /// Archives a stored row from another context and saves it there; nothing merges the
    /// change into the test's context.
    private static func archiveStoredRow(_ objectID: NSManagedObjectID, in stack: TestCoreDataStack) {
        let other = stack.newBackgroundContext()
        other.performAndWait {
            do {
                let row = try other.existingObject(with: objectID) as? Conversation
                row?.archivedAt = Date()
                try other.save()
            } catch {
                XCTFail("The save from another context failed: \(error)")
            }
        }
    }

    /// More unsaved visible rows than the limit, and no stored match: the window is cut to
    /// the limit, so it is not complete.
    // Revert-check: counting `pendingVisibleConversations` (already cut to `limit`) in
    // place of `allPendingVisibleConversations` in `fetchFilteredWindow`'s completeness.
    func testFilteredWindow_moreUnsavedMatchesThanTheLimit_isNotComplete() throws {
        _ = makeConversation(name: "Stored", snippet: "other", date: 50)
        try saveViewContext()
        for index in 0..<3 {
            _ = makeConversation(name: "Unsaved \(index)", snippet: "match", date: TimeInterval(100 + index))
        }
        viewContext.processPendingChanges()

        let window = try makeProvider().fetchWindowReportingCompleteness(
            in: viewContext,
            limit: 2,
            searchText: "match",
            filter: .all,
            matchesVisibility: { $0.snippet == "match" }
        )

        XCTAssertEqual(window.rows.count, 2)
        XCTAssertFalse(window.isComplete)
    }

    // MARK: - Helpers

    /// Small window: `limit * contactFilterCandidateMultiplier` yields a
    /// chunk of 10 candidates at limit 2, so ten-and-eleven-row fixtures
    /// exercise chunk boundaries without hundreds of rows.
    /// Saves the suite's main-queue context directly; the test body is
    /// already on its queue. `TestCoreDataStack.saveViewContext()` would save
    /// the stack's private-queue context instead (see the type comment).
    private func saveViewContext() throws {
        guard viewContext.hasChanges else { return }
        try viewContext.save()
    }

    private func makeProvider() -> ConversationWindowProvider {
        ConversationWindowProvider(
            configuration: ConversationListWindowConfiguration(
                initialLimit: 2,
                pageSize: 1,
                preloadThreshold: 1,
                contactFilterCandidateMultiplier: 5
            )
        )
    }

    private func makeConversation(
        name: String,
        snippet: String = "snippet",
        date: TimeInterval
    ) -> Conversation {
        ConversationBuilder()
            .withDisplayName(name)
            .withSnippet(snippet)
            .visible()
            .withLastMessageDate(Date(timeIntervalSince1970: date))
            .build(in: viewContext)
    }
}
