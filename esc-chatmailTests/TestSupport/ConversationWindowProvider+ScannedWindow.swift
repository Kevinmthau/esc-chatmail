import CoreData
@testable import esc_chatmail

extension ConversationWindowProvider {
    /// A window, or the page after `edge`, of a query the list re-checks in memory, read as the
    /// list reads it: the stored rows scanned off the main thread on a private context of
    /// `context`'s store (`scanStoredRows`), then composed on `context` with its unsaved rows
    /// (`composeScannedWindow`). The list runs the two steps apart
    /// (`ConversationListViewModel.startScan`, `finishScan`).
    ///
    /// `scanMatches` is the check the scan applies, on the private context's queue;
    /// `matchesVisibility` the one the composition applies again on `context`, the same one
    /// unless given. Main-actor: `context` is a test's main-queue context, whose unsaved rows are
    /// read here.
    @MainActor
    func scannedWindow(
        in context: NSManagedObjectContext,
        limit: Int,
        searchText: String = "",
        searchCardAddresses: Set<String> = [],
        filter: ConversationFilter,
        after edge: ConversationListItem.SortKey? = nil,
        scanMatches: @escaping @Sendable (Conversation) -> Bool,
        matchesVisibility: ((Conversation) -> Bool)? = nil
    ) async throws -> Window {
        let scanContext = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        scanContext.persistentStoreCoordinator = context.persistentStoreCoordinator
        scanContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        let excludedIDs = Set(
            context.insertedObjects
                .union(context.updatedObjects)
                .union(context.deletedObjects)
                .compactMap { ($0 as? Conversation)?.objectID }
                .filter { !$0.isTemporaryID }
        )

        let scan = try await scanStoredRows(
            in: scanContext,
            searchText: searchText,
            searchCardAddresses: searchCardAddresses,
            filter: filter,
            after: edge,
            limit: limit,
            excluding: excludedIDs,
            matches: scanMatches
        )
        return try composeScannedWindow(
            scan,
            in: context,
            after: edge,
            limit: limit,
            matchesVisibility: matchesVisibility ?? scanMatches
        )
    }
}
