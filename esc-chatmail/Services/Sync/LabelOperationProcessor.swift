import Foundation
import CoreData

/// Protocol for label change items (additions or removals)
///
/// Both `HistoryLabelAdded` and `HistoryLabelRemoved` conform to this protocol.
protocol LabelChangeItem {
    /// The message affected by this label change
    var message: MessageListItem { get }
    /// The label IDs being added or removed
    var labelIds: [String] { get }
}

extension HistoryLabelAdded: LabelChangeItem {}
extension HistoryLabelRemoved: LabelChangeItem {}

/// Unified processor for label additions and removals
///
/// Eliminates ~100 lines of duplicate code between:
/// - `HistoryProcessor.processLabelAdditions()`
/// - `HistoryProcessor.processLabelRemovals()`
///
/// Both methods share 70%+ identical code for:
/// - Collecting message/label IDs
/// - Batch fetching messages and labels
/// - Creating dictionaries for O(1) lookup
/// - Processing with conflict resolution
struct LabelOperationProcessor {

    /// The type of label operation to perform
    enum Operation {
        case add
        case remove
    }

    /// Processes label changes (additions or removals) for history records
    ///
    /// - Parameters:
    ///   - items: Array of label change items (HistoryLabelAdded or HistoryLabelRemoved)
    ///   - operation: Whether to add or remove labels
    ///   - context: Core Data context for database operations
    ///   - syncStartTime: When sync started (for conflict resolution)
    /// - Returns: Array of modified conversation ObjectIDs for rollup updates
    /// Throws on Core Data failure: a swallowed fetch error here would drop
    /// every label mutation in the record (including the excluded-mailbox
    /// delete branch) while looking identical to "nothing to do", letting the
    /// cursor advance past unapplied changes.
    static func process<T: LabelChangeItem>(
        items: [T]?,
        operation: Operation,
        in context: NSManagedObjectContext,
        syncStartTime: Date?
    ) async throws -> [NSManagedObjectID] {
        guard let items = items, !items.isEmpty else { return [] }

        if operation == .remove {
            Log.debug("Processing \(items.count) label removals", category: .sync)
        }

        // Collect all message IDs and label IDs upfront for batch fetching.
        // System labels are flags (`SystemLabel`) and have no rows to read.
        let allMessageIds = Set(items.map { $0.message.id })
        let allUserLabelIds = Set(items.flatMap { $0.labelIds }.filter { !SystemLabel.isReserved($0) })

        return try await context.perform {
            // Batch fetch all messages
            let messageRequest = Message.fetchRequest()
            messageRequest.predicate = NSPredicate(format: "id IN %@", allMessageIds)
            messageRequest.relationshipKeyPathsForPrefetching = allUserLabelIds.isEmpty
                ? ["conversation"]
                : ["labels", "conversation"]

            let messages = try context.fetch(messageRequest)

            // Create dictionary for O(1) lookup (use uniquingKeysWith to handle potential duplicates)
            let messageDict = Dictionary(messages.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })

            // Batch fetch all labels
            let labels: [Label]
            if allUserLabelIds.isEmpty {
                labels = []
            } else {
                let labelRequest = Label.fetchRequest()
                labelRequest.predicate = NSPredicate(format: "id IN %@", allUserLabelIds)
                labels = try context.fetch(labelRequest)
            }

            // A corrupted store can contain multiple Label rows for the same Gmail id.
            // Apply mutations to every matching row so we don't depend on fetch order.
            let labelsById = Dictionary(grouping: labels, by: \.id)

            // Process each item using pre-fetched objects
            var modifiedIDs: [NSManagedObjectID] = []

            for item in items {
                let messageId = item.message.id
                let labelIds = item.labelIds

                guard let message = messageDict[messageId] else {
                    // Message not found locally - this is normal for messages we haven't synced
                    if operation == .remove {
                        Log.debug("Message \(messageId) not found locally - skipping", category: .sync)
                    }
                    continue
                }

                if operation == .remove {
                    Log.debug("Found local message \(messageId), applying label removal", category: .sync)
                }

                // Conflict resolution: skip if message has pending local changes
                if HistoryProcessor.hasConflict(message: message, syncStartTime: syncStartTime) {
                    Log.debug("Skipping server label \(operation) for message \(messageId) - local changes pending", category: .sync)
                    continue
                }

                if operation == .add,
                   labelIds.contains(where: MessagePersister.excludedMailboxLabelIDs.contains) {
                    if let conversation = message.conversation {
                        modifiedIDs.append(conversation.objectID)
                    }
                    context.delete(message)
                    continue
                }

                let previousHasInboxLabel = message.hasInboxLabel
                let previousUnread = message.isUnread

                // Apply label changes: a system label's flag, else every row
                // of the pre-fetched user label.
                var foundLabels = 0
                var changed = false
                let present = operation == .add
                for labelId in labelIds {
                    if SystemLabel.isReserved(labelId) {
                        if let systemLabel = SystemLabel(rawValue: labelId),
                           message.hasSystemLabel(systemLabel) != present {
                            message.setSystemLabel(systemLabel, present: present)
                            changed = true
                        }
                        foundLabels += 1
                    } else if let labels = labelsById[labelId], !labels.isEmpty {
                        switch operation {
                        case .add:
                            for label in labels where !(message.labels ?? []).contains(label) {
                                message.addToLabels(label)
                                changed = true
                            }
                        case .remove:
                            for label in labels where (message.labels ?? []).contains(label) {
                                message.removeFromLabels(label)
                                changed = true
                            }
                            Log.debug("Removed label '\(labelId)' from message \(messageId)", category: .sync)
                        }
                        foundLabels += 1
                    }
                }

                if operation == .add && foundLabels != labelIds.count {
                    Log.warning("Only found \(foundLabels) of \(labelIds.count) labels for message \(hashed: messageId)", category: .sync)
                }

                // Handle UNREAD label specially
                let hasUnreadLabel = labelIds.contains("UNREAD")
                if hasUnreadLabel && message.isUnread != present {
                    message.isUnread = present
                    changed = true
                }

                guard changed else { continue }
                if let conversation = message.conversation {
                    let currentHasInboxLabel = message.hasInboxLabel
                    applyFastInboxIndicators(
                        for: conversation,
                        message: message,
                        previousHasInboxLabel: previousHasInboxLabel,
                        previousUnread: previousUnread,
                        currentHasInboxLabel: currentHasInboxLabel,
                        currentUnread: message.isUnread
                    )

                    if operation == .remove {
                        Log.debug("Tracked conversation \(conversation.id.uuidString) for rollup update", category: .sync)
                    }
                    modifiedIDs.append(conversation.objectID)
                }
            }

            return modifiedIDs
        }
    }

    // MARK: - Fast Conversation Indicators

    private static func applyFastInboxIndicators(
        for conversation: Conversation,
        message: Message,
        previousHasInboxLabel: Bool,
        previousUnread: Bool,
        currentHasInboxLabel: Bool,
        currentUnread: Bool
    ) {
        let previousUnreadInInbox = previousHasInboxLabel && previousUnread
        let currentUnreadInInbox = currentHasInboxLabel && currentUnread

        if previousUnreadInInbox != currentUnreadInInbox {
            if currentUnreadInInbox {
                conversation.inboxUnreadCount = min(Int32.max, conversation.inboxUnreadCount + 1)
            } else {
                conversation.inboxUnreadCount = max(0, conversation.inboxUnreadCount - 1)
            }
        }

        if currentHasInboxLabel {
            if !conversation.hasInbox {
                conversation.hasInbox = true
            }
            if let latestInboxDate = conversation.latestInboxDate {
                if message.internalDate > latestInboxDate {
                    conversation.latestInboxDate = message.internalDate
                }
            } else {
                conversation.latestInboxDate = message.internalDate
            }

            if conversation.archivedAt != nil {
                conversation.archivedAt = nil
            }
            if conversation.hidden {
                conversation.hidden = false
            }
        }
        // A message that left INBOX changes nothing more here: `hasInbox` and
        // `latestInboxDate` come from the rollup that runs, inside the
        // conversations' turns, before every save that persists this change
        // (the conversation is returned, and tracked, for exactly that).
        // Until 2026-11-28 each such record walked every message of the
        // conversation and read each one's labels, which the rollup then
        // overwrote: a bulk archive in another client, k removals in a chat
        // of n messages, cost k walks of n (architecture review 2026-11,
        // sync-persist-path#2). No reader in the run routes on these two
        // fields before that rollup.
    }

}
