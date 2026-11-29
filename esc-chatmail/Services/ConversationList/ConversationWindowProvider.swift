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

        let request = windowRequest(
            predicate: predicate(
                searchText: searchText,
                conversationsOfCards: try conversationIDs(withParticipantAddresses: searchCardAddresses, in: context),
                filter: filter
            ),
            limit: limit
        )

        let hasSearchText = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        // Why some fetches must page past SQL-invisible candidates is
        // documented on ConversationFilter.needsInMemoryCandidateScan(hasSearchText:).
        let shouldFetchPastInvisibleCandidates = filter.needsInMemoryCandidateScan(hasSearchText: hasSearchText)

        if shouldFetchPastInvisibleCandidates {
            return try fetchFilteredWindow(
                request: request,
                after: nil,
                in: context,
                limit: limit,
                matchesVisibility: matchesVisibility
            )
        }

        request.fetchLimit = limit
        let candidates = try context.fetch(request)
        return Window(
            rows: Array(candidates.filter { Self.isListable($0) && matchesVisibility($0) }.prefix(limit)),
            isComplete: candidates.count < limit
        )
    }

    /// The next `limit` rows of the window after `edge` (the sort key of the window's last
    /// row, `ConversationListStore.pageStartKey`), in the window's order: one fetch of
    /// `limit` rows, where a page or a backfill used to reload the whole window from its
    /// first row on the main thread (architecture review 2026-11, conversation-list-ui#3).
    ///
    /// A search and the contact filters re-check rows in memory
    /// (`ConversationFilter.needsInMemoryCandidateScan`), so their page is that scan begun
    /// after the edge: the rows after it are read in candidate batches until `limit` pass
    /// the check, as the window's first rows are. Until 2026-11-29 each of their pages, and
    /// the backfill after a removal, reloaded the whole window and scanned it again from its
    /// first row on the main thread, a longer scan each page (architecture review 2026-11,
    /// conversation-list-ui#2). The window ends at its edge whatever the query, because every
    /// row at or before the edge that the query matches is in it (`ConversationListStore`).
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

        let hasSearchText = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if filter.needsInMemoryCandidateScan(hasSearchText: hasSearchText) {
            return try fetchFilteredWindow(
                request: request,
                after: edge,
                in: context,
                limit: limit,
                matchesVisibility: matchesVisibility
            )
        }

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

    /// The window's request: its order, its prefetch, and pending changes included.
    private func windowRequest(predicate: NSPredicate, limit: Int) -> NSFetchRequest<Conversation> {
        let request = NSFetchRequest<Conversation>(entityName: "Conversation")
        // SQL mirror of ConversationListItem.SortKey's `<` — the CANONICAL
        // chat-list order. SQLite cannot call the Swift comparator, so these
        // descriptors must stay in exact agreement with it: pinned desc,
        // lastMessageDate desc (nil/NULL last on both sides), conversation
        // UUID asc. A page's keyset term (`SortKey.storePredicateForRowsAfter`)
        // is the same order's predicate.
        request.sortDescriptors = [
            NSSortDescriptor(keyPath: \Conversation.pinned, ascending: false),
            NSSortDescriptor(keyPath: \Conversation.lastMessageDate, ascending: false),
            NSSortDescriptor(keyPath: \Conversation.id, ascending: true)
        ]
        request.predicate = predicate
        request.fetchBatchSize = min(pageSize, max(limit, 1))
        request.relationshipKeyPathsForPrefetching = ["participants", "participants.person"]
        request.includesPendingChanges = true
        return request
    }

    /// Complete when the scan ran out of the store's rows before it found `limit`
    /// visible ones (the loop below leaves early only on reaching `limit`) and the
    /// context's pending visible rows, all of them, still fit beside them: a dropped
    /// tombstone is not counted, so it keeps the scan going instead of ending it.
    ///
    /// With an `edge`, a page's scan: `request` already holds the edge's keyset term, which
    /// the stored rows are read through, and a pending row is in the page only where it
    /// sorts after the edge, as that term would have it. The batches inside one scan still
    /// go by offset past the edge: a cursor read off the context's objects can be older than
    /// the store's order (a registered row another context changed and no merge has reached),
    /// and a scan after a stale key passes over the rows between.
    private func fetchFilteredWindow(
        request: NSFetchRequest<Conversation>,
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
        let allPendingVisibleConversations = pendingConversations
            .filter { conversation in
                Self.isListable(conversation) &&
                    conversation.archivedAt == nil &&
                    (edge.map { $0 < ConversationListItem.SortKey(conversation: conversation) } ?? true) &&
                    matchesVisibility(conversation)
            }
            .sorted(by: sortsBefore(_:_:))
        let pendingVisibleConversations = allPendingVisibleConversations.prefix(limit)

        // Core Data reapplies pending inserts and updates to every offset page
        // when includesPendingChanges is true. Page only persisted rows, then
        // merge the context's pending conversations once below.
        request.includesPendingChanges = false

        var persistedVisibleConversations: [Conversation] = []
        var persistedVisibleIDs = Set<NSManagedObjectID>()
        var fetchOffset = 0
        let candidateBatchSize = max(limit * contactFilterCandidateMultiplier, limit, pageSize)

        while persistedVisibleConversations.count < limit {
            request.fetchOffset = fetchOffset
            request.fetchLimit = candidateBatchSize

            let candidates = try context.fetch(request)
            guard !candidates.isEmpty else { break }

            for conversation in candidates {
                guard !pendingIDs.contains(conversation.objectID),
                      persistedVisibleIDs.insert(conversation.objectID).inserted,
                      Self.isListable(conversation),
                      matchesVisibility(conversation) else {
                    continue
                }

                persistedVisibleConversations.append(conversation)
                guard persistedVisibleConversations.count < limit else { break }
            }

            fetchOffset += candidates.count
            guard candidates.count == candidateBatchSize else { break }
        }

        var conversationsByID = Dictionary(
            uniqueKeysWithValues: pendingVisibleConversations.map { ($0.objectID, $0) }
        )
        for conversation in persistedVisibleConversations {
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
            // re-review). Pending IDs are left out of the stored scan, so the two counts
            // are of different rows.
            isComplete: persistedVisibleConversations.count < limit
                && allPendingVisibleConversations.count + persistedVisibleConversations.count <= limit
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
