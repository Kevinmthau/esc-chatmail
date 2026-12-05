import Foundation
import CoreData

/// Handles processing Gmail history records for incremental sync
actor HistoryProcessor {
    let coreDataStack: CoreDataStack

    init(coreDataStack: CoreDataStack = .shared) {
        self.coreDataStack = coreDataStack
    }

    /// Processes a history record for lightweight operations (label changes and deletions)
    /// - Parameters:
    ///   - record: The history record to process
    ///   - context: The Core Data context
    ///   - syncStartTime: When the sync started (for conflict resolution)
    func processLightweightOperations(
        _ record: HistoryRecord,
        in context: NSManagedObjectContext,
        syncStartTime: Date? = nil,
        modificationTransaction: ModificationTracker.Transaction?
    ) async throws {
        // Handle message deletions - always apply, deletions are authoritative
        try await processMessageDeletions(
            record.messagesDeleted,
            modificationTransaction: modificationTransaction,
            in: context
        )

        // Handle label additions with conflict resolution
        try await processLabelAdditions(
            record.labelsAdded,
            in: context,
            syncStartTime: syncStartTime,
            modificationTransaction: modificationTransaction
        )

        // Handle label removals with conflict resolution
        try await processLabelRemovals(
            record.labelsRemoved,
            in: context,
            syncStartTime: syncStartTime,
            modificationTransaction: modificationTransaction
        )
    }

    /// Extracts message IDs that need to be fetched from history records
    /// - Parameter records: Array of history records
    /// - Returns: The IDs (excluding spam) in history order, each once, across records too
    /// The new messages' IDs in history order, each once (the first time it is added). An order, not
    /// a set: the fetch phase chunks these by 50, and a chunk decides, among other things, which
    /// conversation epoch a participant set's new mail joins, so hash order made that choice
    /// differ from process to process (architecture review 2026-11, sync-persist-path#5).
    nonisolated func extractNewMessageIds(
        from records: [HistoryRecord],
        includingExcludedMessageIDs: Set<String> = []
    ) -> [String] {
        var messageIds: [String] = []
        var seen: Set<String> = []

        for record in records {
            if let messagesAdded = record.messagesAdded {
                Log.debug("History record \(record.id): \(messagesAdded.count) new messages", category: .sync)
                for added in messagesAdded {
                    if let labelIds = added.message.labelIds,
                       let excludedMailboxLabel = labelIds.first(
                           where: MessagePersister.excludedMailboxLabelIDs.contains
                       ),
                       !includingExcludedMessageIDs.contains(added.message.id) {
                        Log.debug(
                            "Skipping \(excludedMailboxLabel.lowercased()): \(added.message.id)",
                            category: .sync
                        )
                        continue
                    }
                    Log.debug("Will fetch: \(added.message.id)", category: .sync)
                    if seen.insert(added.message.id).inserted {
                        messageIds.append(added.message.id)
                    }
                }
            }
        }

        Log.debug("Total unique messages to fetch: \(messageIds.count)", category: .sync)
        return messageIds
    }

    /// Excludes deletions in this slice while preserving the additions' order.
    nonisolated static func newMessageIds(_ ids: [String], excludingDeletedIn records: [HistoryRecord]) -> [String] {
        let deletedIDs = Set(records.flatMap { ($0.messagesDeleted ?? []).map { $0.message.id } })
        return ids.filter { !deletedIDs.contains($0) }
    }

    /// Selects excluded-mailbox arrivals that still need a full fetch to
    /// converge an optimistic send. Exact Gmail IDs are cheap to recognize.
    /// A retained local marker has no Gmail ID yet, so its deterministic RFC
    /// Message-ID must be inspected by MessagePersister; only while such a
    /// marker exists do we admit the page's other excluded candidates.
    nonisolated static func excludedRemoteSendEchoMessageIDs(
        from records: [HistoryRecord],
        in context: NSManagedObjectContext
    ) async throws -> Set<String> {
        let excludedMessageIDs = Set(records.flatMap { record in
            (record.messagesAdded ?? []).compactMap { added -> String? in
                guard let labelIDs = added.message.labelIds,
                      labelIDs.contains(where: MessagePersister.excludedMailboxLabelIDs.contains) else {
                    return nil
                }
                return added.message.id
            }
        })
        guard !excludedMessageIDs.isEmpty else { return [] }

        return try await context.perform {
            // In-flight and ambiguous markers only, whatever the thread
            // column holds: a Not-sent record admits nothing here.
            let markers: [OutboundSendRecordState.Marker] = [.inFlight, .ambiguous]
            let request = OutboundSendMutationRecord.fetchRequest()
            request.predicate = NSCompoundPredicate(
                orPredicateWithSubpredicates: [
                    OutboundSendRecordState.predicate(committedToAnyOf: Array(excludedMessageIDs)),
                    OutboundSendRecordState.predicate(messageIDColumnHoldsAnyOf: markers)
                ]
            )
            request.includesPendingChanges = true

            let mutationRecords = try context.fetch(request)
            let exactRemoteMessageIDs = Set<String>(mutationRecords.compactMap { record in
                guard let remoteMessageID = record.remoteCommittedGmailMessageID,
                      excludedMessageIDs.contains(remoteMessageID) else {
                    return nil
                }
                return remoteMessageID
            })
            guard mutationRecords.contains(where: {
                guard let marker = $0.localMarker else { return false }
                return markers.contains(marker)
            }) else {
                return exactRemoteMessageIDs
            }

            return excludedMessageIDs
        }
    }

    /// Clear localModifiedAt for messages whose pending actions have been processed
    func clearLocalModifications(for messageIds: [String]) async {
        guard !messageIds.isEmpty else { return }

        let context = coreDataStack.newBackgroundContext()
        await context.perform {
            // Batch fetch all messages at once to avoid N+1 queries
            let request = Message.fetchRequest()
            request.predicate = NSPredicate(format: "id IN %@", messageIds)
            request.fetchBatchSize = 100

            do {
                let messages = try context.fetch(request)
                for message in messages {
                    message.setValue(nil, forKey: "localModifiedAt")
                }

                if context.hasChanges {
                    try context.save()
                    Log.debug("Cleared local modifications for \(messages.count) messages", category: .sync)
                }
            } catch {
                Log.error("Failed to clear local modifications for \(messageIds.count) messages", category: .sync, error: error)
            }
        }
    }
}
