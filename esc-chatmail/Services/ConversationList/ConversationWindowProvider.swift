import Foundation
import CoreData
import os

struct ConversationWindowProvider {
    let initialLimit: Int
    let pageSize: Int
    let preloadThreshold: Int
    let contactFilterCandidateMultiplier: Int

    init(configuration: ConversationListWindowConfiguration = .default) {
        self.initialLimit = configuration.initialLimit
        self.pageSize = configuration.pageSize
        self.preloadThreshold = configuration.preloadThreshold
        self.contactFilterCandidateMultiplier = configuration.contactFilterCandidateMultiplier
    }

    /// A window read from the store: its rows, and whether they are every row that
    /// matches the query.
    struct Window {
        let rows: [Conversation]
        /// Read from what the store returned, never from `rows.count`: a row the list
        /// cannot show (a tombstone, `ConversationListItem.listableID(of:)`) is dropped
        /// from `rows` after the fetch, and a window one row short of the limit for it
        /// is not the end of the store's rows (PR 527's review: counted from `rows`, a
        /// tombstone closed paging for good, and on the Mac nothing reloads).
        let isComplete: Bool
    }

    /// The window's rows (`fetchWindowReportingCompleteness(...).rows`).
    func fetchWindow(
        in context: NSManagedObjectContext,
        limit: Int,
        searchText: String,
        searchCardAddresses: Set<String> = [],
        filter: ConversationFilter,
        canMatchCurrentFilter: Bool = true,
        matchesVisibility: (Conversation) -> Bool
    ) throws -> [Conversation] {
        try fetchWindowReportingCompleteness(
            in: context,
            limit: limit,
            searchText: searchText,
            searchCardAddresses: searchCardAddresses,
            filter: filter,
            canMatchCurrentFilter: canMatchCurrentFilter,
            matchesVisibility: matchesVisibility
        ).rows
    }

    /// Throws when the store cannot be read. A failed read is not an empty mailbox
    /// (CLAUDE.md): answered as `[]`, as until 2026-11-27, it was the same value as a
    /// genuinely empty store, so the list latched "all loaded" on it, replaced a
    /// populated window with nothing and paged no more (architecture review 2026-11,
    /// conversation-list-ui#6). The two empty answers that stay are deliberate: nothing
    /// asked for (not complete, as before: `0 < 0` never latched), and a filter that can
    /// match nothing (complete).
    ///
    /// Only for a query whose store predicate is exact (`scansInMemory` false): a search and
    /// the contact filters read their window off the main thread (`scanStoredRows`,
    /// `composeScannedWindow`), and asked here they throw.
    ///
    /// - Parameter searchCardAddresses: Under a search, the addresses of the Contacts
    ///   cards whose name contains the text (`ConversationSearchService.cardAddresses`): a
    ///   conversation with one of them matches as one whose title contains the text does.
    func fetchWindowReportingCompleteness(
        in context: NSManagedObjectContext,
        limit: Int,
        searchText: String,
        searchCardAddresses: Set<String> = [],
        filter: ConversationFilter,
        canMatchCurrentFilter: Bool = true,
        matchesVisibility: (Conversation) -> Bool
    ) throws -> Window {
        guard limit > 0 else { return Window(rows: [], isComplete: false) }
        guard canMatchCurrentFilter else { return Window(rows: [], isComplete: true) }

        try requireExactQuery(searchText: searchText, filter: filter)

        let request = windowRequest(
            predicate: predicate(
                searchText: searchText,
                conversationsOfCards: try conversationIDs(withParticipantAddresses: searchCardAddresses, in: context),
                filter: filter
            ),
            limit: limit
        )
        request.fetchLimit = limit
        let candidates = try context.fetch(request)
        return Window(
            rows: Array(candidates.filter { Self.isListable($0) && matchesVisibility($0) }.prefix(limit)),
            isComplete: candidates.count < limit
        )
    }

    /// The next `limit` rows of the window after `edge` (the sort key of the window's last
    /// row, `ConversationListStore.pageStartKey`), in the window's order: one fetch of
    /// `limit` rows, for a query the store answers exactly, where a page or a backfill used
    /// to reload the whole window from its first row on the main thread (architecture review
    /// 2026-11, conversation-list-ui#3).
    ///
    /// Only for a query whose store predicate is exact: a search and the contact filters, which
    /// re-check rows in memory, read their window and their pages off the main thread
    /// (`scanStoredRows`, `composeScannedWindow`), and asked here they throw.
    ///
    /// `isComplete` is read from what the store returned, before a row the list cannot
    /// show is dropped (as for `fetchWindowReportingCompleteness`): a short page is the end
    /// of the store's rows, a dropped tombstone is not. Pending changes are included, as in `fetchWindow`'s plain path, so an
    /// unsaved optimistic row past the edge is in the page; the keyset term gives the
    /// same answer in memory as in SQLite (`SortKey.storePredicateForRowsAfter`). Throws
    /// when the store cannot be read, like `fetchWindow`.
    func fetchPage(
        in context: NSManagedObjectContext,
        after edge: ConversationListItem.SortKey,
        limit: Int,
        searchText: String = "",
        searchCardAddresses: Set<String> = [],
        filter: ConversationFilter,
        canMatchCurrentFilter: Bool = true,
        matchesVisibility: (Conversation) -> Bool
    ) throws -> Window {
        guard limit > 0 else { return Window(rows: [], isComplete: false) }
        guard canMatchCurrentFilter else { return Window(rows: [], isComplete: true) }

        let request = windowRequest(
            predicate: NSCompoundPredicate(andPredicateWithSubpredicates: [
                predicate(
                    searchText: searchText,
                    conversationsOfCards: try conversationIDs(withParticipantAddresses: searchCardAddresses, in: context),
                    filter: filter
                ),
                edge.storePredicateForRowsAfter
            ]),
            limit: limit
        )

        try requireExactQuery(searchText: searchText, filter: filter)
        request.fetchLimit = limit
        // Every row of a page is snapshotted at once, so batching it only adds Core Data's
        // own `SELF IN $batch` fetch after the page's (measured 2026-11-28).
        request.fetchBatchSize = 0
        let fetched = try context.fetch(request)
        return Window(
            rows: fetched.filter { Self.isListable($0) && matchesVisibility($0) },
            isComplete: fetched.count < limit
        )
    }

    /// SQL mirror of ConversationListItem.SortKey's `<` — the CANONICAL
    /// chat-list order. SQLite cannot call the Swift comparator, so these
    /// descriptors must stay in exact agreement with it: pinned desc,
    /// lastMessageDate desc (nil/NULL last on both sides), conversation
    /// UUID asc. A page's keyset term (`SortKey.storePredicateForRowsAfter`)
    /// is the same order's predicate.
    private static var windowSortDescriptors: [NSSortDescriptor] {
        [
            NSSortDescriptor(keyPath: \Conversation.pinned, ascending: false),
            NSSortDescriptor(keyPath: \Conversation.lastMessageDate, ascending: false),
            NSSortDescriptor(keyPath: \Conversation.id, ascending: true)
        ]
    }

    /// The window's request: its order, its prefetch, and pending changes included.
    private func windowRequest(predicate: NSPredicate, limit: Int) -> NSFetchRequest<Conversation> {
        let request = NSFetchRequest<Conversation>(entityName: "Conversation")
        request.sortDescriptors = Self.windowSortDescriptors
        request.predicate = predicate
        request.fetchBatchSize = min(pageSize, max(limit, 1))
        request.relationshipKeyPathsForPrefetching = ["participants", "participants.person"]
        request.includesPendingChanges = true
        return request
    }

    /// Whether the query's rows are re-checked in memory, so that its window and pages are read
    /// off the main thread (`scanStoredRows`, `composeScannedWindow`): a search, whose SQL
    /// `CONTAINS[cd]` is only a superset of Foundation's match (fullwidth "ＪＯＳＥ"), and the
    /// contact filters, which the store cannot express
    /// (`ConversationFilter.needsInMemoryCandidateScan`).
    func scansInMemory(searchText: String, filter: ConversationFilter) -> Bool {
        let hasSearchText = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return filter.needsInMemoryCandidateScan(hasSearchText: hasSearchText)
    }

    /// A query the list re-checks in memory, asked of a synchronous fetch.
    enum WindowFetchError: Error {
        case scansInMemory
    }

    private func requireExactQuery(searchText: String, filter: ConversationFilter) throws {
        guard !scansInMemory(searchText: searchText, filter: filter) else {
            assertionFailure("A query the list re-checks in memory is read off the main thread (scanStoredRows)")
            throw WindowFetchError.scansInMemory
        }
    }

    /// What an off-main scan found (`scanStoredRows`): the stored rows the check passed, by ID,
    /// in the window's order and at most the limit, and whether the scan ran out of the store's
    /// rows before it found that many. `lastReadKey`: the place, in the store's order, of the
    /// last row the scan read, its edge where it read none, and nil for a window's scan that
    /// read none.
    struct StoredScan: Sendable {
        let objectIDs: [NSManagedObjectID]
        let reachedEnd: Bool
        let lastReadKey: ConversationListItem.SortKey?
    }

    /// The stored rows of a query the list re-checks in memory (`scansInMemory`), read on
    /// `context`, a private-queue context of the list's own, off the main thread: the rows after
    /// `edge` (all of them for a window, nil) that `matches` passes, in the window's order,
    /// until `limit` have, as IDs. Until 2026-11-29 the list read them on the view context,
    /// synchronously on the main thread after every debounced keystroke, every switch to
    /// Contacts or Other and every page under them, a scan of every unarchived conversation
    /// where matches were sparse (architecture review 2026-11, conversation-list-ui#2).
    ///
    /// The candidates are listed in bounded segments, in the window's order, as IDs with the
    /// sort values the store holds (`storedCandidates`, at most the segment's size a
    /// statement: the first a few pages' worth, each later one twice the one before), each
    /// segment the rows after the last candidate the one before listed, at
    /// the place the store gave it, and their rows read a segment at a time as the check
    /// reaches them. A save that lands while the check runs shifts no row it has not reached:
    /// batches by OFFSET passed over an unchanged row whenever a save moved one they had read
    /// out of the rows past the edge (the keyset pages' review, reproduced by a probe), a
    /// cursor read off the view context's objects can be older than the store's order, and
    /// one statement listing every candidate past the edge listed the whole of a dense set at
    /// every keystroke and page (the keyset pages' second review). A row a save moved before
    /// the edge since its segment was listed is left out, for its merge to place. `context`
    /// is reset first, so the rows it reads are the store's as they are now. Rows the view
    /// context holds unsaved changes to (`excludedIDs`) are left out: `composeScannedWindow`
    /// merges them from that context.
    ///
    /// A cancelled caller's scan stops: it does not start, and it stops before each segment,
    /// throwing `CancellationError`. The list's scans share one context, so a scan a newer one
    /// made stale and that still ran in full held the newer one behind it (the off-main scan's
    /// review: of three scans, two superseded, all three listed).
    ///
    /// `matches` is called on `context`'s queue with `context`'s objects; it is the list's
    /// `ConversationVisibilityRule`, and a test's own check. Throws when the store cannot be read,
    /// a coordinator with no store attached included, whose fetch answers no rows and no error
    /// (`CoreDataStack.requireAttachedStore`): a failed read is never an empty window.
    func scanStoredRows(
        in context: NSManagedObjectContext,
        searchText: String,
        searchCardAddresses: Set<String>,
        filter: ConversationFilter,
        after edge: ConversationListItem.SortKey?,
        limit: Int,
        excluding excludedIDs: Set<NSManagedObjectID>,
        matches: @escaping @Sendable (Conversation) -> Bool
    ) async throws -> StoredScan {
        guard limit > 0 else { return StoredScan(objectIDs: [], reachedEnd: false, lastReadKey: edge) }
        let cancellation = ScanCancellation()
        return try await withTaskCancellationHandler {
            try await scanStoredRows(
                on: context,
                searchText: searchText,
                searchCardAddresses: searchCardAddresses,
                filter: filter,
                after: edge,
                limit: limit,
                excluding: excludedIDs,
                cancellation: cancellation,
                matches: matches
            )
        } onCancel: {
            cancellation.cancel()
        }
    }

    /// The calling task's cancellation, in a form a `context.perform` block can read: the block
    /// runs on the context's queue with no current Swift task, where `Task.isCancelled` is
    /// always false (as `ChatPreviewRepair`'s batches found).
    private final class ScanCancellation: Sendable {
        private let isCancelled = OSAllocatedUnfairLock(initialState: false)

        func cancel() {
            isCancelled.withLock { $0 = true }
        }

        func check() throws {
            if isCancelled.withLock({ $0 }) {
                throw CancellationError()
            }
        }
    }

    /// `scanStoredRows`, on `context`'s queue, asking `cancellation` before it starts and
    /// before each segment.
    private func scanStoredRows(
        on context: NSManagedObjectContext,
        searchText: String,
        searchCardAddresses: Set<String>,
        filter: ConversationFilter,
        after edge: ConversationListItem.SortKey?,
        limit: Int,
        excluding excludedIDs: Set<NSManagedObjectID>,
        cancellation: ScanCancellation,
        matches: @escaping @Sendable (Conversation) -> Bool
    ) async throws -> StoredScan {
        try await context.perform { [self] in
            try cancellation.check()
            context.reset()
            // What it registered is let go once the IDs are read.
            defer { context.reset() }
            try CoreDataStack.requireAttachedStore(in: context)

            let basePredicate = predicate(
                searchText: searchText,
                conversationsOfCards: try conversationIDs(withParticipantAddresses: searchCardAddresses, in: context),
                filter: filter
            )
            // The first segment is what a dense query needs; each one after a full segment
            // lists twice as many, as the keyset pages' third review measured: a segment's
            // statement reads every row past its cursor to keep its top, so segments of one
            // size made a sparse scan's cost the square of the rows it passed (5.6 s for a
            // page of Contacts at 1 in 500 among 50,000 conversations, 0.42 s doubled).
            var segmentSize = max(limit * contactFilterCandidateMultiplier, limit, pageSize)
            var found: [NSManagedObjectID] = []
            var lastReadKey = edge

            while true {
                try cancellation.check()
                let (segment, listedCount) = try storedCandidates(
                    matching: lastReadKey.map {
                        NSCompoundPredicate(andPredicateWithSubpredicates: [basePredicate, $0.storePredicateForRowsAfter])
                    } ?? basePredicate,
                    limit: segmentSize,
                    in: context
                )
                let rows = Dictionary(
                    try materialized(segment.map(\.objectID).filter { !excludedIDs.contains($0) }, in: context)
                        .map { ($0.objectID, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                for candidate in segment {
                    lastReadKey = candidate.key
                    // A row a save moved before the edge since its segment was listed is read
                    // with its new place: left out, for its merge to place (the keyset pages'
                    // second review). The composition asks again of the view context's copy.
                    guard let conversation = rows[candidate.objectID],
                          Self.isListable(conversation),
                          edge.map({ $0 < ConversationListItem.SortKey(conversation: conversation) }) ?? true,
                          matches(conversation) else {
                        continue
                    }
                    found.append(candidate.objectID)
                    if found.count == limit {
                        return StoredScan(objectIDs: found, reachedEnd: false, lastReadKey: candidate.key)
                    }
                }
                // Counted as listed, a row with no UUID among them: a short segment is the end.
                guard listedCount == segmentSize else {
                    return StoredScan(objectIDs: found, reachedEnd: true, lastReadKey: lastReadKey)
                }
                // A full segment of rows with no UUID gives no place to go on from.
                guard !segment.isEmpty else {
                    return StoredScan(objectIDs: found, reachedEnd: false, lastReadKey: lastReadKey)
                }
                segmentSize *= 2
            }
        }
    }

    /// One stored candidate of a scan: its row, and its place in the window's order as the
    /// statement that listed it read it.
    private struct StoredCandidate {
        let objectID: NSManagedObjectID
        let key: ConversationListItem.SortKey
    }

    /// The first `limit` stored rows `predicate` matches, in the window's order, read in one
    /// statement as IDs with the sort values the store holds: no pending change, which a
    /// dictionary result cannot carry (the composition merges those). `listedCount` counts
    /// every row listed, one with no UUID among them.
    private func storedCandidates(
        matching predicate: NSPredicate,
        limit: Int,
        in context: NSManagedObjectContext
    ) throws -> (candidates: [StoredCandidate], listedCount: Int) {
        let objectID = NSExpressionDescription()
        objectID.name = "objectID"
        objectID.expression = NSExpression.expressionForEvaluatedObject()
        objectID.expressionResultType = .objectIDAttributeType

        let request = NSFetchRequest<NSDictionary>(entityName: "Conversation")
        request.resultType = .dictionaryResultType
        request.propertiesToFetch = [objectID, "pinned", "lastMessageDate", "id"]
        request.sortDescriptors = Self.windowSortDescriptors
        request.predicate = predicate
        request.fetchLimit = limit
        request.includesPendingChanges = false
        let rows = try context.fetch(request)
        let candidates = rows.compactMap { row -> StoredCandidate? in
            // A row with no UUID is not one the list can show (`isListable`).
            guard let objectID = row["objectID"] as? NSManagedObjectID,
                  let stableID = row["id"] as? UUID else {
                return nil
            }
            return StoredCandidate(
                objectID: objectID,
                key: ConversationListItem.SortKey(
                    pinned: (row["pinned"] as? Bool) ?? false,
                    lastMessageDate: row["lastMessageDate"] as? Date,
                    stableID: stableID
                )
            )
        }
        return (candidates, rows.count)
    }

    /// The window, or the page after `edge`, a scan found, on `context`, the list's: the scan's
    /// rows materialized there and checked again with `matchesVisibility` (the view context's
    /// copy of a row can have changed since the scan read it), and the context's own unsaved
    /// visible rows merged in where they sort after `edge`, then cut to `limit`.
    ///
    /// Where the scan stopped short of the store's end, the window ends at the last row it read
    /// (`lastReadKey`): past it are stored rows it did not read, which could sort before an
    /// unsaved row, or before a stored row where the second check, on the view context's copy,
    /// dropped one the scan had counted toward the limit. A row past that place comes with a
    /// later page. Complete only where the scan ran out of the store's rows and the unsaved
    /// visible rows, all of them, still fit beside the stored ones. A stored row the second
    /// check drops does not make the window complete: the scan did not look past it. Throws
    /// when the rows cannot be read.
    func composeScannedWindow(
        _ scan: StoredScan,
        in context: NSManagedObjectContext,
        after edge: ConversationListItem.SortKey?,
        limit: Int,
        matchesVisibility: (Conversation) -> Bool
    ) throws -> Window {
        guard limit > 0 else { return Window(rows: [], isComplete: false) }

        let isWithinWhatTheScanRead: (Conversation) -> Bool = { conversation in
            guard !scan.reachedEnd else { return true }
            guard let lastRead = scan.lastReadKey else { return false }
            return !(lastRead < ConversationListItem.SortKey(conversation: conversation))
        }

        let pendingConversations = context.insertedObjects
            .union(context.updatedObjects)
            .union(context.deletedObjects)
            .compactMap { $0 as? Conversation }
        let pendingIDs = Set(pendingConversations.map(\.objectID))
        let allPendingVisibleConversations = pendingConversations
            .filter { conversation in
                Self.isListable(conversation) &&
                    conversation.archivedAt == nil &&
                    (edge.map { $0 < ConversationListItem.SortKey(conversation: conversation) } ?? true) &&
                    isWithinWhatTheScanRead(conversation) &&
                    matchesVisibility(conversation)
            }

        let storedVisibleConversations = try materialized(scan.objectIDs, in: context).filter { conversation in
            !pendingIDs.contains(conversation.objectID) &&
                Self.isListable(conversation) &&
                conversation.archivedAt == nil &&
                // As for an unsaved row: a stored row whose copy here now sorts before the
                // edge is left to its merge, which places it (the keyset pages' second review).
                (edge.map { $0 < ConversationListItem.SortKey(conversation: conversation) } ?? true) &&
                isWithinWhatTheScanRead(conversation) &&
                matchesVisibility(conversation)
        }

        var conversationsByID: [NSManagedObjectID: Conversation] = [:]
        for conversation in allPendingVisibleConversations.sorted(by: sortsBefore(_:_:)).prefix(limit) {
            conversationsByID[conversation.objectID] = conversation
        }
        for conversation in storedVisibleConversations {
            conversationsByID[conversation.objectID] = conversation
        }

        return Window(
            rows: Array(conversationsByID.values.sorted(by: sortsBefore(_:_:)).prefix(limit)),
            // Counted before the unsaved rows are cut to `limit`: cut first, more than `limit`
            // unsaved visible rows and no stored match read as complete (PR 527's re-review).
            isComplete: scan.reachedEnd
                && allPendingVisibleConversations.count + storedVisibleConversations.count <= limit
        )
    }

    /// The conversations with these IDs on `context`, in the IDs' order, read with their
    /// participants in one fetch; an ID whose row is gone is left out.
    private func materialized(
        _ objectIDs: [NSManagedObjectID],
        in context: NSManagedObjectContext
    ) throws -> [Conversation] {
        guard !objectIDs.isEmpty else { return [] }
        let request = NSFetchRequest<Conversation>(entityName: "Conversation")
        request.predicate = NSPredicate(format: "self IN %@", objectIDs)
        request.relationshipKeyPathsForPrefetching = ["participants", "participants.person"]
        request.includesPendingChanges = true
        let byID = Dictionary(
            try context.fetch(request).map { ($0.objectID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return objectIDs.compactMap { byID[$0] }
    }

    /// Whether the list can show the row (`ConversationListItem.listableID(of:)`): a
    /// returned fault whose row another context deleted before it fired is a tombstone,
    /// and `SortKey(conversation:)` below and the list item would trap on its nil `id`.
    /// Asked before the sort and the visibility check, so neither reads one.
    private static func isListable(_ conversation: Conversation) -> Bool {
        ConversationListItem.listableID(of: conversation) != nil
    }

    /// Delegates to `ConversationListItem.SortKey` (the CANONICAL chat-list
    /// order) so the pending/persisted merge sorts pending rows exactly where
    /// a refetch would put them.
    private func sortsBefore(_ lhs: Conversation, _ rhs: Conversation) -> Bool {
        ConversationListItem.SortKey(conversation: lhs) < ConversationListItem.SortKey(conversation: rhs)
    }

    /// The conversations, stored, with a participant whose address is one of `addresses`:
    /// one read of the participant rows by their person's email index, so the window's
    /// own query matches them by key (`self IN`). As an `ANY participants.person.email IN`
    /// term in that query, Core Data joined every unarchived conversation to all its
    /// participant rows on every search (measured on the scale store, 2026-11-28).
    /// Unsaved conversations are matched in memory (`ConversationFilterService`).
    private func conversationIDs(
        withParticipantAddresses addresses: Set<String>,
        in context: NSManagedObjectContext
    ) throws -> [NSManagedObjectID] {
        guard !addresses.isEmpty else { return [] }
        let request = NSFetchRequest<NSDictionary>(entityName: "ConversationParticipant")
        request.resultType = .dictionaryResultType
        request.predicate = NSPredicate(format: "person.email IN %@", Array(addresses))
        request.propertiesToFetch = ["conversation"]
        request.returnsDistinctResults = true
        request.includesPendingChanges = false
        return try context.fetch(request).compactMap { $0["conversation"] as? NSManagedObjectID }
    }

    private func predicate(
        searchText: String,
        conversationsOfCards: [NSManagedObjectID] = [],
        filter: ConversationFilter
    ) -> NSPredicate {
        var predicates = [NSPredicate(format: "archivedAt == nil")]

        if let filterPredicate = filter.storePredicate {
            predicates.append(filterPredicate)
        }

        let trimmedSearchText = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSearchText.isEmpty, conversationsOfCards.isEmpty {
            predicates.append(
                NSPredicate(
                    format: "(displayName CONTAINS[cd] %@) OR (snippet CONTAINS[cd] %@)",
                    trimmedSearchText,
                    trimmedSearchText
                )
            )
        } else if !trimmedSearchText.isEmpty {
            // A conversation with someone whose Contacts card's name contains the text
            // matches too: its stored title is the senders' header names, which may be an
            // address the row shows as the card's name (architecture review 2026-11,
            // contacts-person#4).
            predicates.append(
                NSPredicate(
                    format: "(displayName CONTAINS[cd] %@) OR (snippet CONTAINS[cd] %@) OR (self IN %@)",
                    trimmedSearchText,
                    trimmedSearchText,
                    conversationsOfCards
                )
            )
        }

        return NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
    }
}
