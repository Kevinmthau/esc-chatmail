import Foundation
import CoreData

// MARK: - Merges Made a Hold at a Time

extension DataCleanupService {

    /// How one deferred merge's hold ended (`mergeConversationsSharingHash`).
    enum DeferredMergeOutcome: Equatable, Sendable {
        /// The unprotected active conversations on the hash are one now, and no protected one
        /// is left beside them.
        case merged
        /// A conversation a pending send, a saved reply draft or a chat-preview retry anchors
        /// is on the hash beside another: the free ones were merged, it was not, and the merge
        /// is owed until it is released. `unfinishedAddresses`: what the rows of the
        /// conversations on the hash name, normalized.
        case blockedByProtectedConversation(unfinishedAddresses: Set<String>)
        /// Nothing was committed: a fetch or the save failed.
        case failed
    }

    /// Merges the active conversations that a contact unification's repair gave one hash
    /// (`ParticipantHashRepair.DeferredMerge`), in a cleanup-sensitive hold of its own, after
    /// the hold the repair ran in has ended. Each merge read every message of both
    /// conversations, and their labels one message at a time, and every merge of a pass was
    /// made in the one hold every send and draft save waits on (architecture review 2026-11,
    /// contacts-person#3). Now each merge is a hold, and the caller checks for cancellation
    /// between two.
    ///
    /// Nothing read before the hold is trusted in it: a send may have anchored to one of the
    /// conversations since the repair's hold ended, or a merge been made by another pass. So
    /// the hold reads the conversations on the hash again, and the protections the repair
    /// reads (the pending send records and saved reply drafts, the chat-preview retry anchors,
    /// the pending actions to retarget), and leaves a protected conversation as the repair
    /// does. The winner is chosen by the messages the store counts (`count(for:)`), never by
    /// reading each conversation's messages, and the messages the merge moves are read once,
    /// with their labels, before it. The hold saves, or rolls back what it changed.
    ///
    /// Gate first and no conversation's turn, like every cleanup-sensitive pass. Never call it
    /// from inside a hold, a lease or the maintenance boundary: it takes the gate.
    func mergeConversationsSharingHash(
        _ merge: ParticipantHashRepair.DeferredMerge,
        in context: NSManagedObjectContext
    ) async -> DeferredMergeOutcome {
        await conversationMutationSerializer.performCleanupSensitiveMutation { [self] () async -> DeferredMergeOutcome in
            await context.perform { [self] () -> DeferredMergeOutcome in
                let outcome = mergeConversations(onHash: merge.participantHash, in: context)
                // As every cleanup hold leaves its context: nothing kept from this hold's reads.
                context.refreshAllObjects()
                return outcome
            }
        }
    }

    /// The hold's work, on `context`'s queue.
    private func mergeConversations(onHash hash: String, in context: NSManagedObjectContext) -> DeferredMergeOutcome {
        let group: [Conversation]
        let pendingSendConversationIds: Set<UUID>
        let pendingActionsByConversationID: [UUID: [PendingAction]]
        let chatPreviewRetryAnchors: ChatPreviewRepair.DeferredRetryAnchors
        do {
            let request = Conversation.fetchRequest()
            request.returnsObjectsAsFaults = false
            request.relationshipKeyPathsForPrefetching = ["participants", "participants.person"]
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                ConversationPredicates.active,
                NSPredicate(format: "participantHash == %@", hash),
            ])
            // A list conversation is keyed by its List-Id, never by its rows: the repair
            // leaves it alone, and so does its merge.
            group = try context.fetch(request).filter { $0.conversationType != .list }
            pendingSendConversationIds = try pendingSendConversationIDs(in: context)
            pendingActionsByConversationID = try PendingAction.referencesByConversationID(in: context)
            chatPreviewRetryAnchors = try self.chatPreviewRetryAnchors(in: context)
        } catch {
            Log.error("Failed to read a deferred merge's conversations", category: .coreData, error: error)
            return .failed
        }

        let isProtected: (Conversation) -> Bool = { conversation in
            pendingSendConversationIds.contains(conversation.id) || chatPreviewRetryAnchors.anchors(conversation)
        }
        let free = group.filter { !isProtected($0) }
        let protectedCount = group.count - free.count
        // Read before the merge deletes any of them; owed only while a protected
        // conversation is left beside another.
        let owedAddresses: Set<String>? = protectedCount > 0 && group.count > 1
            ? group.reduce(into: Set<String>()) { addresses, conversation in
                for (_, email) in ConversationParticipantExtractor.displayOrderedParticipants(conversation.participants ?? [])
                where !email.isEmpty {
                    addresses.insert(email)
                }
            }
            : nil

        var deletedObjectIDs: [NSManagedObjectID] = []
        if free.count > 1 {
            do {
                var counts: [NSManagedObjectID: Int] = [:]
                for conversation in free {
                    let countRequest = NSFetchRequest<Message>(entityName: "Message")
                    countRequest.predicate = NSPredicate(format: "conversation == %@", conversation)
                    counts[conversation.objectID] = try context.count(for: countRequest)
                }
                guard let winner = conversationManager.selectWinnerConversation(
                    from: free,
                    messageCount: { counts[$0.objectID] ?? 0 }
                ) else {
                    return .failed
                }
                // Read once, with their labels, which the merge's rollup reads for each.
                let messagesRequest = NSFetchRequest<Message>(entityName: "Message")
                messagesRequest.predicate = NSPredicate(format: "conversation IN %@", free)
                messagesRequest.relationshipKeyPathsForPrefetching = ["labels"]
                messagesRequest.returnsObjectsAsFaults = false
                let movedMessages = try context.fetch(messagesRequest)
                withExtendedLifetime(movedMessages) {
                    for loser in free where loser != winner {
                        for action in pendingActionsByConversationID[loser.id] ?? [] {
                            action.conversationId = winner.id
                        }
                        conversationManager.mergeConversation(from: loser, into: winner)
                        deletedObjectIDs.append(loser.objectID)
                        context.delete(loser)
                    }
                }
            } catch {
                context.rollback()
                Log.error("Failed to merge the conversations a contact link gave one hash", category: .coreData, error: error)
                return .failed
            }
        }

        if context.hasChanges {
            guard coreDataStack.saveIfNeeded(
                context: context,
                caller: "DataCleanupService.mergeConversationsSharingHash"
            ) else {
                context.rollback()
                return .failed
            }
            if !deletedObjectIDs.isEmpty {
                NSManagedObjectContext.mergeChanges(
                    fromRemoteContextSave: [NSDeletedObjectsKey: deletedObjectIDs],
                    into: [coreDataStack.viewContext]
                )
            }
            Log.info("Merged \(deletedObjectIDs.count) conversation(s) a contact link gave one hash", category: .coreData)
        }

        // Done when nothing protected is left beside another conversation on the hash.
        guard let owedAddresses else { return .merged }
        return .blockedByProtectedConversation(unfinishedAddresses: owedAddresses)
    }
}
