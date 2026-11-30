import XCTest
import CoreData
@testable import esc_chatmail

/// Direct tests for `ConversationWindowProvider` — no view model.
/// F31: a query the list re-checks in memory is scanned off the main thread on a
/// private context (`scanStoredRows`, persisted rows only) and composed on the
/// list's context (`composeScannedWindow`), which merges the context's pending
/// conversations exactly once; these tests pin that merge's insert / update /
/// archive / delete handling and the scan's limit stop, through
/// `scannedWindow`, which runs the two steps as the list does. The two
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

    // Revert-check: `composeScannedWindow`'s single pending merge, beside the scan's
    // persisted-only read that leaves the pending IDs out (`excluding:`): together they keep
    // the pending row deduplicated without skipping saved candidates.
    func testFilteredPagingMergesPendingConversationOnceWithoutSkippingSavedCandidates() async throws {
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

        let window = try await makeProvider().scannedWindow(
            in: viewContext,
            limit: 2,
            filter: .contacts,
            scanMatches: { matchingIDs.contains($0.objectID) }
        ).rows

        XCTAssertEqual(window.map(\.objectID), [pendingMatch.objectID, savedMatch.objectID])
        XCTAssertEqual(Set(window.map(\.objectID)).count, window.count)
    }

    // Revert-check: ConversationWindowProvider.fetchWindow's canMatchCurrentFilter early return — without it the empty contact filter would scan (and page through) every fetched candidate. The list asks the same before it scans (`ConversationListViewModel.startScan`).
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

    // Revert-check: `composeScannedWindow`'s pending merge (the
    // allPendingVisibleConversations union) — the scan reads persisted rows
    // only and leaves Carol, a pending row, out, so only the merge can deliver
    // her pending re-sort; dropping it loses the row.
    func testFetchWindow_pendingUpdateMovesRowToTop_mergesRowOnceAtNewPosition() async throws {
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
        let window = try await makeProvider().scannedWindow(
            in: viewContext,
            limit: 2,
            filter: .contacts,
            scanMatches: { _ in true }
        ).rows

        XCTAssertEqual(window.map(\.objectID), [carol.objectID, newestSaved.objectID])
        XCTAssertEqual(Set(window.map(\.objectID)).count, window.count)
    }

    // Revert-check: the archivedAt == nil filter on `composeScannedWindow`'s
    // pending rows — the store still holds Bob's archivedAt == nil, and only
    // the pending-merge filter keeps his unsaved archive out of the window.
    func testFetchWindow_pendingArchive_excludesRowFromFilteredWindow() async throws {
        let alice = makeConversation(name: "Alice", date: 300)
        let bob = makeConversation(name: "Bob", date: 200)
        try saveViewContext()

        // Unsaved archive: SQLite still holds archivedAt == nil for Bob, so
        // the store predicate alone cannot exclude him.
        bob.archivedAt = Date(timeIntervalSince1970: 500)
        viewContext.processPendingChanges()

        let window = try await makeProvider().scannedWindow(
            in: viewContext,
            limit: 2,
            filter: .contacts,
            scanMatches: { _ in true }
        ).rows

        XCTAssertEqual(window.map(\.objectID), [alice.objectID])
    }

    // Revert-check: the listable check on `composeScannedWindow`'s pending rows (Bob's
    // unsaved delete is merged back into the window).
    // HONEST SCOPE: the other halves are not caught here. The scan leaves Bob's row out
    // because the deleted objects are among the IDs it is handed (`startScan`'s, and this
    // suite's helper's), and dropping `context.deletedObjects` from the composition's pending
    // set changes nothing in this test (run 2026-11-29): Bob, left out by the scan, is
    // never among the stored rows, and as a pending row he fails the listable check first.
    func testFetchWindow_pendingDelete_excludesRowFromFilteredWindow() async throws {
        let alice = makeConversation(name: "Alice", date: 300)
        let bob = makeConversation(name: "Bob", date: 200)
        try saveViewContext()

        // Unsaved delete: SQLite still returns Bob's row until save.
        viewContext.delete(bob)
        viewContext.processPendingChanges()

        let window = try await makeProvider().scannedWindow(
            in: viewContext,
            limit: 2,
            filter: .contacts,
            scanMatches: { _ in true }
        ).rows

        XCTAssertEqual(window.map(\.objectID), [alice.objectID])
    }

    // Revert-check: `scanStoredRows`' mid-chunk limit stop (the
    // `found.count == limit` return). Without it the scan reads to the end of
    // the store and the composition still cuts the window to the limit, so
    // this pins the scan's cost instead: reaching the limit mid-chunk must stop
    // evaluating candidates, observed through the scan's check count.
    func testFetchWindow_limitReachedMidCandidateBatch_stopsScanningCandidates() async throws {
        var savedConversations: [Conversation] = []
        for index in 0..<10 {
            savedConversations.append(
                makeConversation(name: "Saved \(index)", date: TimeInterval(1_000 - index))
            )
        }
        try saveViewContext()

        let visibilityChecks = CheckCounter()
        let window = try await makeProvider().scannedWindow(
            in: viewContext,
            limit: 2,
            filter: .contacts,
            scanMatches: { _ in
                visibilityChecks.increment()
                return true
            },
            matchesVisibility: { _ in true }
        ).rows

        XCTAssertEqual(
            window.map(\.objectID),
            [savedConversations[0].objectID, savedConversations[1].objectID]
        )
        // limit 2 < the chunk of 10: the third through tenth candidates of
        // the first chunk must never be evaluated.
        XCTAssertEqual(visibilityChecks.count, 2)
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
    // Revert-check: the `scan.reachedEnd` term of `composeScannedWindow`'s completeness
    // (without it a full filtered window reads as final).
    func testFilteredWindow_completeOnlyWhenTheScanRanOutOfTheStore() async throws {
        _ = makeConversation(name: "Alice", snippet: "match", date: 300)
        _ = makeConversation(name: "Bob", snippet: "other", date: 200)
        try saveViewContext()

        let short = try await makeProvider().scannedWindow(
            in: viewContext,
            limit: 2,
            searchText: "match",
            filter: .all,
            scanMatches: { $0.snippet == "match" }
        )
        XCTAssertEqual(short.rows.count, 1)
        XCTAssertTrue(short.isComplete)

        _ = makeConversation(name: "Carol", snippet: "match", date: 100)
        try saveViewContext()
        let full = try await makeProvider().scannedWindow(
            in: viewContext,
            limit: 2,
            searchText: "match",
            filter: .all,
            scanMatches: { $0.snippet == "match" }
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
    // Revert-check (one at a time): `scanStoredRows` listing its candidates without the edge's
    // keyset term (each page scans from the first row again and repeats it); and the edge test on
    // the pending rows in `composeScannedWindow` (an unsaved row before the edge is in every
    // page).
    func testScanPages_searchAndContactFilter_addUpToAFullFetch() async throws {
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
        let searchMatches: @Sendable (Conversation) -> Bool = { conversation in
            [conversation.displayName, conversation.snippet].contains { text in
                text?.range(of: "bob", options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
        }
        let cases: [(name: String, searchText: String, filter: ConversationFilter, visible: @Sendable (Conversation) -> Bool)] = [
            ("search", "bob", .all, searchMatches),
            ("contacts", "", .contacts, { ($0.displayName ?? "").contains("o") })
        ]
        for testCase in cases {
            let full = try await provider.scannedWindow(
                in: context, limit: 100, searchText: testCase.searchText, filter: testCase.filter,
                scanMatches: testCase.visible
            )
            XCTAssertTrue(full.isComplete, testCase.name)
            XCTAssertGreaterThan(full.rows.count, 6, "\(testCase.name): precondition, several pages")

            for pageSize in 1...3 {
                var paged = try await provider.scannedWindow(
                    in: context, limit: pageSize, searchText: testCase.searchText, filter: testCase.filter,
                    scanMatches: testCase.visible
                ).rows
                var isComplete = false
                var pages = 0
                while !isComplete, let last = paged.last, pages < 30 {
                    let page = try await provider.scannedWindow(
                        in: context,
                        limit: pageSize,
                        searchText: testCase.searchText,
                        filter: testCase.filter,
                        after: ConversationListItem.SortKey(conversation: last),
                        scanMatches: testCase.visible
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

    /// Another context's save lands while the scan's check runs, after it has read the first
    /// chunk of candidates: it archives a row that chunk read, which takes the row out of the
    /// rows the query lists. The candidates were listed in one statement before the check
    /// began, so no row after it is passed over. The batches read by OFFSET that the keyset
    /// pages first had listed the second batch after the save, one row further on than the
    /// first batch had read, and passed over the first match there for good: the next page
    /// starts after the window's last row (the keyset pages' review, reproduced by a probe
    /// under Contacts).
    // Revert-check: candidate batches read by OFFSET in `scanStoredRows` (each a fetch of the
    // chunk's count at an offset of the rows read so far): Ruth, the first row of the second
    // batch, is passed over and the window is Quinn and Sam.
    func testScannedWindow_aSaveWhileTheCheckRuns_passesOverNoRow() async throws {
        let sqliteStack = TestCoreDataStack(storeKind: .sqlite)
        let context = sqliteStack.makeMainQueueViewContext()
        // A chunk is 10 candidates at limit 2. Quinn matches in the first; the save comes when
        // the check reaches its last row; Ruth and Sam match in the second.
        let quinn = savedRow("Quinn match", date: 1_000, in: context)
        let firstChunk = (1...9).map { savedRow("Other \($0)", date: TimeInterval(1_000 - $0), in: context) }
        let ruth = savedRow("Ruth match", date: 900, in: context)
        _ = savedRow("Sam match", date: 899, in: context)
        _ = savedRow("Other late", date: 898, in: context)
        try context.save()
        let archivedID = firstChunk[2].objectID
        let lastOfTheFirstChunk = try XCTUnwrap(firstChunk.last?.displayName)
        let saved = SaveOnce()

        let window = try await makeProvider().scannedWindow(
            in: context,
            limit: 2,
            filter: .contacts,
            scanMatches: { conversation in
                if conversation.displayName == lastOfTheFirstChunk, saved.claim() {
                    Self.archiveStoredRow(archivedID, in: sqliteStack)
                }
                return conversation.displayName?.hasSuffix("match") == true
            }
        )

        XCTAssertTrue(saved.isClaimed, "Precondition: the save landed while the check ran")
        XCTAssertEqual(window.rows.map(\.objectID), [quinn.objectID, ruth.objectID])
        XCTAssertFalse(window.isComplete)
    }

    /// Archives a stored row from another context and saves it there; nothing merges the
    /// change into the test's context. Called from a scan's check, on its context's queue.
    private nonisolated static func archiveStoredRow(_ objectID: NSManagedObjectID, in stack: TestCoreDataStack) {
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
    // Revert-check: counting the unsaved rows after their cut to `limit` in place of
    // `allPendingVisibleConversations` in `composeScannedWindow`'s completeness.
    func testFilteredWindow_moreUnsavedMatchesThanTheLimit_isNotComplete() async throws {
        _ = makeConversation(name: "Stored", snippet: "other", date: 50)
        try saveViewContext()
        for index in 0..<3 {
            _ = makeConversation(name: "Unsaved \(index)", snippet: "match", date: TimeInterval(100 + index))
        }
        viewContext.processPendingChanges()

        let window = try await makeProvider().scannedWindow(
            in: viewContext,
            limit: 2,
            searchText: "match",
            filter: .all,
            scanMatches: { $0.snippet == "match" }
        )

        XCTAssertEqual(window.rows.count, 2)
        XCTAssertFalse(window.isComplete)
    }

    // MARK: - Off-main scan

    /// A scan lists its candidates in bounded segments (conversation-list-ui#2), as IDs with
    /// the sort values the store holds, each segment after the last candidate the one before
    /// listed, at its stored place and never by an offset, and reads each segment's rows by
    /// key: 10 here at limit 2, then twice that for the 15 left. One statement listing every
    /// candidate past the edge listed the whole of a dense set at every keystroke and page (the
    /// keyset pages' second review), and segments of one size made a sparse scan's cost the
    /// square of the rows it passed (their third). On a SQLite store, with the requests
    /// recorded on the scan's own private context.
    // Revert-check (one at a time): `request.fetchLimit = limit` in `storedCandidates` (one
    // listing of all 25); and `segmentSize *= 2` in `scanStoredRows` (three listings of 10).
    func testScan_listsItsCandidatesInBoundedSegments_andReadsTheirRowsByKey() async throws {
        let sqliteStack = TestCoreDataStack(storeKind: .sqlite)
        let context = sqliteStack.makeMainQueueViewContext()
        for index in 0..<25 {
            _ = ConversationBuilder()
                .withDisplayName("Row \(index)")
                .visible()
                .withLastMessageDate(Date(timeIntervalSince1970: TimeInterval(1_000 - index)))
                .build(in: context)
        }
        try context.save()
        let scanContext = FetchRecordingContext(
            recordedEntityName: "Conversation",
            coordinator: sqliteStack.persistentContainer.persistentStoreCoordinator,
            concurrencyType: .privateQueueConcurrencyType
        )

        let scan = try await makeProvider().scanStoredRows(
            in: scanContext,
            searchText: "",
            searchCardAddresses: [],
            filter: .contacts,
            after: nil,
            limit: 2,
            excluding: [],
            matches: { $0.displayName == "Row 22" }
        )

        XCTAssertEqual(scan.objectIDs.count, 1)
        XCTAssertTrue(scan.reachedEnd)
        let requests = scanContext.executedRequests
        let listings = requests.filter { $0.resultType == .dictionaryResultType }
        let readsByKey = requests.filter {
            $0.resultType != .dictionaryResultType && ($0.predicate?.predicateFormat.hasPrefix("SELF IN ") ?? false)
        }
        let formats = listings.map { $0.predicate?.predicateFormat ?? "" }
        XCTAssertEqual(listings.map(\.fetchLimit), [10, 20], "\(formats)")
        XCTAssertTrue(listings.allSatisfy { $0.fetchOffset == 0 })
        XCTAssertFalse(formats.first?.contains("id > ") ?? true, "The window's first segment starts at the first row")
        XCTAssertTrue(formats.dropFirst().allSatisfy { $0.contains("id > ") }, "\(formats)")
        XCTAssertEqual(readsByKey.count, 2, "A read by key for each segment")
        XCTAssertEqual(listings.count + readsByKey.count, requests.count, "Nothing else is read")
    }

    /// The scan reads the store, and the composition checks its rows again on the list's
    /// context, whose copy of a row can be older. Where that second check drops a row the scan
    /// counted toward its limit, the scan has read no further than the row it stopped at, so an
    /// unsaved row sorting after that one must not come into the window ahead of stored rows
    /// nothing read: the window ends at the last row the scan read, and a later page reads on.
    // Revert-check: `isWithinWhatTheScanRead(conversation)` on `composeScannedWindow`'s pending
    // rows (the unsaved row comes into the window, and into the page after it, past Carol, a
    // stored match the scan did not read).
    func testScannedWindow_aStaleCopyTheSecondCheckDrops_endsTheWindowAtTheLastRowRead() async throws {
        let sqliteStack = TestCoreDataStack(storeKind: .sqlite)
        let context = sqliteStack.makeMainQueueViewContext()
        let alice = savedRow("Alice match", date: 300, in: context)
        let bob = savedRow("Bob", date: 250, in: context)
        let carol = savedRow("Carol match", date: 200, in: context)
        try context.save()
        try Self.changeStoredRow(bob.objectID, in: sqliteStack) { $0.displayName = "Bob match" }
        XCTAssertEqual(bob.displayName, "Bob", "Precondition: the list's copy of Bob is stale")
        _ = savedRow("Unsaved match", date: 100, in: context)
        context.processPendingChanges()
        let provider = makeProvider()
        let matches: @Sendable (Conversation) -> Bool = { $0.displayName?.contains("match") == true }

        let window = try await provider.scannedWindow(
            in: context, limit: 2, searchText: "match", filter: .all, scanMatches: matches
        )
        XCTAssertEqual(window.rows.map(\.objectID), [alice.objectID])
        XCTAssertFalse(window.isComplete)

        let page = try await provider.scannedWindow(
            in: context,
            limit: 2,
            searchText: "match",
            filter: .all,
            after: ConversationListItem.SortKey(conversation: alice),
            scanMatches: matches
        )
        XCTAssertEqual(page.rows.map(\.objectID), [carol.objectID])
    }

    /// The same for a stored row whose copy on the list's context sorts later than the store
    /// has it: placed by that copy, the row would end the window past stored rows the scan did
    /// not read, so it waits for its merge, which brings it in at its place.
    // Revert-check: `isWithinWhatTheScanRead(conversation)` on `composeScannedWindow`'s stored
    // rows (Bob ends the window at his stale date, past Carol).
    func testScannedWindow_aStaleCopySortingPastTheLastRowRead_isLeftOut() async throws {
        let sqliteStack = TestCoreDataStack(storeKind: .sqlite)
        let context = sqliteStack.makeMainQueueViewContext()
        let alice = savedRow("Alice match", date: 300, in: context)
        let bob = savedRow("Bob match", date: 50, in: context)
        _ = savedRow("Carol match", date: 200, in: context)
        try context.save()
        try Self.changeStoredRow(bob.objectID, in: sqliteStack) {
            $0.lastMessageDate = Date(timeIntervalSince1970: 250)
        }
        XCTAssertEqual(bob.lastMessageDate, Date(timeIntervalSince1970: 50), "Precondition: the list's copy of Bob is stale")

        let window = try await makeProvider().scannedWindow(
            in: context,
            limit: 2,
            searchText: "match",
            filter: .all,
            scanMatches: { $0.displayName?.contains("match") == true }
        )

        XCTAssertEqual(window.rows.map(\.objectID), [alice.objectID])
        XCTAssertFalse(window.isComplete)
    }

    /// A save moves a candidate the scan has listed and not yet read to the top. Read with its
    /// new place it sorts before the edge; appended, it sat past rows that sort after it, and
    /// its merge, which finds the same key there, never moved it (the keyset pages' second
    /// review, reproduced by a probe). The scan leaves it out, and its merge places it.
    // Revert-check: the edge test in `scanStoredRows`' check (Sam is among the scan's rows).
    func testScanPage_aRowASaveMovesBeforeTheEdge_isLeftOutOfTheScan() async throws {
        let (sqliteStack, edge, samID) = try storeWithSamAfterTheEdge()
        // The scan's context, which has read none of the rows yet.
        let scanContext = ChangingAfterFetchContext(
            entityName: "Conversation",
            coordinator: sqliteStack.persistentContainer.persistentStoreCoordinator,
            concurrencyType: .privateQueueConcurrencyType
        )
        scanContext.changeAfterNextFetch(through: sqliteStack.newBackgroundContext()) { other in
            let storedSam = try other.existingObject(with: samID) as? Conversation
            storedSam?.lastMessageDate = Date(timeIntervalSince1970: 50_000)
        }

        let scan = try await makeProvider().scanStoredRows(
            in: scanContext,
            searchText: "",
            searchCardAddresses: [],
            filter: .contacts,
            after: edge,
            limit: 2,
            excluding: [],
            matches: { $0.displayName?.hasSuffix("match") == true }
        )

        XCTAssertFalse(scan.objectIDs.contains(samID), "Sam, now before the edge, is left to his merge")
        XCTAssertEqual(scan.objectIDs.count, 2)
    }

    /// The same for the composition: a scan that read Sam before a save moved him to the top
    /// hands him in its answer, and the list's copy of him now sorts before the edge. He is
    /// left out of the page, as an unsaved row there is.
    // Revert-check: the edge test on `composeScannedWindow`'s stored rows (Sam is in the page,
    // before Xena).
    func testComposedPage_aStoredRowNowBeforeTheEdge_isLeftOut() throws {
        let (sqliteStack, edge, samID) = try storeWithSamAfterTheEdge()
        let mover = sqliteStack.newBackgroundContext()
        try mover.performAndWait {
            let storedSam = try mover.existingObject(with: samID) as? Conversation
            storedSam?.lastMessageDate = Date(timeIntervalSince1970: 50_000)
            try mover.save()
        }
        let listContext = sqliteStack.makeMainQueueViewContext()
        let stored = try listContext.fetch(Conversation.fetchRequest())
        let xenaID = try XCTUnwrap(stored.first { $0.displayName == "Xena match" }?.objectID)
        let samsUUID = try XCTUnwrap(stored.first { $0.objectID == samID }?.id)
        // What a scan made before the save found: Xena, then Sam at his place then.
        let scan = ConversationWindowProvider.StoredScan(
            objectIDs: [xenaID, samID],
            reachedEnd: false,
            lastReadKey: ConversationListItem.SortKey(
                pinned: false,
                lastMessageDate: Date(timeIntervalSince1970: 997),
                stableID: samsUUID
            )
        )

        let page = try makeProvider().composeScannedWindow(
            scan,
            in: listContext,
            after: edge,
            limit: 2,
            matchesVisibility: { $0.displayName?.hasSuffix("match") == true }
        )

        XCTAssertEqual(page.rows.compactMap(\.displayName), ["Xena match"])
    }

    /// W0 (1000) and W1 (999), the window, whose last row is the returned edge; then Xena
    /// (998), Sam (997) and Yan (996): every one a match, saved on a context the caller does
    /// not keep, so no context reading them later holds a copy.
    private func storeWithSamAfterTheEdge() throws -> (
        stack: TestCoreDataStack,
        edge: ConversationListItem.SortKey,
        samID: NSManagedObjectID
    ) {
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
        return (sqliteStack, ConversationListItem.SortKey(conversation: lastOfTheWindow), sam.objectID)
    }

    /// A scan on a coordinator with no store attached throws: such a coordinator answers a
    /// fetch with no rows and no error, which the scan would take for the end of the store and
    /// the list for an empty, complete window.
    // Revert-check: `try CoreDataStack.requireAttachedStore(in: context)` in `scanStoredRows`
    // (the scan answers no rows, at the end of the store).
    func testScan_onACoordinatorWithNoStore_throws() async {
        let (container, _) = TestCoreDataStack.makeStorelessContainer()
        let context = container.newBackgroundContext()

        do {
            let scan = try await makeProvider().scanStoredRows(
                in: context,
                searchText: "alpha",
                searchCardAddresses: [],
                filter: .all,
                after: nil,
                limit: 2,
                excluding: [],
                matches: { _ in true }
            )
            XCTFail("Expected storeNotAttached, got \(scan.objectIDs.count) rows, reachedEnd \(scan.reachedEnd)")
        } catch {
            guard case CoreDataError.storeNotAttached = error else {
                return XCTFail("Expected storeNotAttached, got \(error)")
            }
        }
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

    private func savedRow(_ name: String, date: TimeInterval, in context: NSManagedObjectContext) -> Conversation {
        ConversationBuilder()
            .withDisplayName(name)
            .withSnippet("snippet")
            .visible()
            .withLastMessageDate(Date(timeIntervalSince1970: date))
            .build(in: context)
    }

    /// Changes a stored row from another context and saves it there; nothing merges the change
    /// into the test's own context, whose copy of the row stays as it was.
    private static func changeStoredRow(
        _ objectID: NSManagedObjectID,
        in stack: TestCoreDataStack,
        _ change: @escaping @Sendable (Conversation) -> Void
    ) throws {
        let other = stack.newBackgroundContext()
        try other.performAndWait {
            guard let row = try other.existingObject(with: objectID) as? Conversation else {
                throw CocoaError(.coderValueNotFound)
            }
            change(row)
            try other.save()
        }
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

/// Counts the calls of a check that runs on a scan's private context.
///
/// `@unchecked Sendable`: `value` is guarded by `lock`.
private final class CheckCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int {
        lock.withLock { value }
    }

    func increment() {
        lock.withLock { value += 1 }
    }
}

/// Claimed once, by the first caller, from whatever queue a scan's check runs on.
///
/// `@unchecked Sendable`: `claimed` is guarded by `lock`.
private final class SaveOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    var isClaimed: Bool {
        lock.withLock { claimed }
    }

    func claim() -> Bool {
        lock.withLock {
            guard !claimed else { return false }
            claimed = true
            return true
        }
    }
}
