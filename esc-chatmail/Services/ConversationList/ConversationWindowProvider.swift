import Foundation
import CoreData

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

        let windowPredicate = predicate(
            searchText: searchText,
            conversationsOfCards: try conversationIDs(withParticipantAddresses: searchCardAddresses, in: context),
            filter: filter
        )

        let hasSearchText = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        // Why some fetches must read past SQL-invisible candidates is
        // documented on ConversationFilter.needsInMemoryCandidateScan(hasSearchText:).
        if filter.needsInMemoryCandidateScan(hasSearchText: hasSearchText) {
            return try fetchFilteredWindow(
                predicate: windowPredicate,
                after: nil,
                in: context,
                limit: limit,
                matchesVisibility: matchesVisibility
            )
        }

        let request = windowRequest(predicate: windowPredicate, limit: limit)
        request.fetchLimit = limit
        let candidates = try context.fetch(request)
        return Window(
            rows: Array(candidates.filter { Self.isListable($0) && matchesVisibility($0) }.prefix(limit)),
            isComplete: candidates.count < limit
        )
    }

    /// The next `limit` rows of the window after `edge` (the sort key of the window's last
    /// row, `ConversationListStore.pageStartKey`), in the window's order, where a page or a
    /// backfill used to reload the whole window from its first row on the main thread
    /// (architecture review 2026-11, conversation-list-ui#3). For a query the store answers
    /// exactly, one fetch of `limit` rows.
    ///
    /// A search and the contact filters re-check rows in memory
    /// (`ConversationFilter.needsInMemoryCandidateScan`), so their page is that scan begun
    /// after the edge: the candidates after it are listed in one statement and checked until
    /// `limit` pass, as the window's first rows are (`fetchFilteredWindow`). Until 2026-11-29
    /// each of their pages, and the backfill after a removal, reloaded the whole window and
    /// scanned it again from its first row on the main thread, a longer scan each page
    /// (architecture review 2026-11, conversation-list-ui#2). The window ends at its edge
    /// whatever the query, because every row at or before the edge that the query matches is
    /// in it (`ConversationListStore`).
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

        let basePredicate = predicate(
            searchText: searchText,
            conversationsOfCards: try conversationIDs(withParticipantAddresses: searchCardAddresses, in: context),
            filter: filter
        )
        let pagePredicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            basePredicate,
            edge.storePredicateForRowsAfter
        ])

        let hasSearchText = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if filter.needsInMemoryCandidateScan(hasSearchText: hasSearchText) {
            return try fetchFilteredWindow(
                predicate: basePredicate,
                after: edge,
                in: context,
                limit: limit,
                matchesVisibility: matchesVisibility
            )
        }

        let request = windowRequest(predicate: pagePredicate, limit: limit)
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

    /// The stored rows of a query the list re-checks in memory, after `edge` where it is a
    /// page, checked until `limit` pass, with the context's own unsaved visible rows merged in.
    ///
    /// The candidates are listed in segments, in the window's order: each stored row's ID
    /// and its place as the store holds it (`storedCandidates`), at most the segment's size
    /// a statement (the first a few pages' worth, each later one twice the one before), each
    /// segment the rows after the last candidate the one before listed, at
    /// that candidate's place as the store gave it. Their rows are then read a segment at a
    /// time as the check reaches them. A save that lands while the check runs shifts nothing:
    /// the batches read by OFFSET that this replaced passed over an unchanged row whenever a
    /// save moved one they had read out of the rows past the edge, and a page after it started
    /// past the row for good (architecture review 2026-11, conversation-list-ui#2; found in
    /// this change's review), and a cursor read off the context's copies can be older than the
    /// store's order. Each of those batches also sorted every row past the edge again; one
    /// statement listing every candidate past the edge (this change's first fix) cost a whole
    /// listing of a dense search's or Contacts' rows at every keystroke and page.
    ///
    /// A stored row read with a place before the edge (a save moved it there after its
    /// segment was listed) is left out, as an unsaved one is: appended, it sat past rows that
    /// sort after it, and its merge, which finds the same key there, never moved it. Left out,
    /// its merge places it. A row listed twice (a save moved it later between two segments)
    /// is kept once (`conversationsByID` below), and one already in the window from an earlier
    /// page is dropped by `ConversationListStore.appendPage`.
    ///
    /// Where the check stopped before the store's end (at `limit`), the window ends at the
    /// last candidate it read, at that candidate's place in its segment: past it are stored
    /// rows nothing read, and a row whose copy on `context` now sorts after that place (a
    /// change not merged into the listing's answer, or one that landed after it) would end
    /// the window past them. Such a row comes with a later page, or with its merge.
    ///
    /// Complete when the check ran out of candidates before `limit` passed it and the
    /// context's pending visible rows, all of them, still fit beside the stored ones: a
    /// candidate whose row is gone, or a tombstone, is not counted, so it keeps the check
    /// going instead of ending it. A pending row is in a page only where it sorts after the
    /// edge, as the keyset term would have it.
    private func fetchFilteredWindow(
        predicate: NSPredicate,
        after edge: ConversationListItem.SortKey?,
        in context: NSManagedObjectContext,
        limit: Int,
        matchesVisibility: (Conversation) -> Bool
    ) throws -> Window {
        let pendingObjects = context.insertedObjects
            .union(context.updatedObjects)
            .union(context.deletedObjects)
        let pendingConversations = pendingObjects.compactMap { $0 as? Conversation }
        let pendingIDs = Set(pendingConversations.map(\.objectID))

        // The first segment is what a dense query needs; each one after a full segment lists
        // twice as many. A segment's statement reads every row past its cursor to keep its
        // top, so segments of one size made a sparse scan's cost the square of the rows it
        // passed (200 statements and about 6 s for a page of Contacts at 1 in 500 among 50,000
        // conversations, the keyset pages' third review); doubled, a sparse scan takes about
        // log2(rows / first segment) statements and lists at most about twice what it needs.
        var segmentSize = max(limit * contactFilterCandidateMultiplier, limit, pageSize)
        let isPastTheEdge: (Conversation) -> Bool = { conversation in
            edge.map { $0 < ConversationListItem.SortKey(conversation: conversation) } ?? true
        }
        var persistedVisibleConversations: [Conversation] = []
        var lastReadKey = edge
        var reachedTheEnd = false

        read: while true {
            let (segment, listedCount) = try storedCandidates(
                matching: lastReadKey.map {
                    NSCompoundPredicate(andPredicateWithSubpredicates: [predicate, $0.storePredicateForRowsAfter])
                } ?? predicate,
                limit: segmentSize,
                in: context
            )
            // Rows the context holds unsaved changes to are its own: merged below.
            let rows = try materialized(
                segment.map(\.objectID).filter { !pendingIDs.contains($0) },
                in: context
            )
            for candidate in segment {
                lastReadKey = candidate.key
                // A row a save moved before the edge since the segment was listed is read
                // with its new place: left out, its merge places it (this change's second
                // review), where appended it sat past rows that sort after it.
                guard let conversation = rows[candidate.objectID],
                      Self.isListable(conversation),
                      isPastTheEdge(conversation),
                      matchesVisibility(conversation) else {
                    continue
                }
                persistedVisibleConversations.append(conversation)
                if persistedVisibleConversations.count == limit { break read }
            }
            // Counted as listed, a row with no UUID among them: a short segment is the end.
            guard listedCount == segmentSize else {
                reachedTheEnd = true
                break
            }
            // A full segment of rows with no UUID gives no place to go on from.
            guard !segment.isEmpty else { break }
            segmentSize *= 2
        }

        let isWithinWhatWasRead: (Conversation) -> Bool = { conversation in
            guard !reachedTheEnd else { return true }
            guard let lastReadKey else { return false }
            return !(lastReadKey < ConversationListItem.SortKey(conversation: conversation))
        }
        let allPendingVisibleConversations = pendingConversations
            .filter { conversation in
                Self.isListable(conversation) &&
                    conversation.archivedAt == nil &&
                    isPastTheEdge(conversation) &&
                    matchesVisibility(conversation)
            }
            .sorted(by: sortsBefore(_:_:))

        var conversationsByID: [NSManagedObjectID: Conversation] = [:]
        for conversation in allPendingVisibleConversations.prefix(limit) where isWithinWhatWasRead(conversation) {
            conversationsByID[conversation.objectID] = conversation
        }
        for conversation in persistedVisibleConversations where isWithinWhatWasRead(conversation) {
            conversationsByID[conversation.objectID] = conversation
        }

        return Window(
            rows: Array(
                conversationsByID.values
                    .sorted(by: sortsBefore(_:_:))
                    .prefix(limit)
            ),
            // Counted before the pending rows are cut to `limit`: cut first, more than
            // `limit` unsaved visible rows and no stored match read as complete (PR 527's
            // re-review). Pending IDs are left out of the stored rows, so the two counts
            // are of different rows.
            isComplete: reachedTheEnd
                && allPendingVisibleConversations.count + persistedVisibleConversations.count <= limit
        )
    }

    /// One stored candidate of a scan: its row, and its place in the window's order as the
    /// statement that listed it read it.
    private struct StoredCandidate {
        let objectID: NSManagedObjectID
        let key: ConversationListItem.SortKey
    }

    /// The first `limit` stored rows `predicate` matches, in the window's order, read in one
    /// statement as IDs with the sort values the store holds: never the context's copies, and
    /// no pending change, which a dictionary result cannot carry (the caller merges those).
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

    /// The conversations with these IDs on `context`, read with their participants in one
    /// fetch; an ID whose row is gone is left out.
    private func materialized(
        _ objectIDs: [NSManagedObjectID],
        in context: NSManagedObjectContext
    ) throws -> [NSManagedObjectID: Conversation] {
        guard !objectIDs.isEmpty else { return [:] }
        let request = NSFetchRequest<Conversation>(entityName: "Conversation")
        request.predicate = NSPredicate(format: "self IN %@", objectIDs)
        request.relationshipKeyPathsForPrefetching = ["participants", "participants.person"]
        request.returnsObjectsAsFaults = false
        return Dictionary(
            try context.fetch(request).map { ($0.objectID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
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
