import Foundation
import CoreData

// MARK: - Merges Made a Hold at a Time

extension DataCleanupService {

    /// How one deferred merge's hold ended (`mergeConversationsSharingHash`).
    enum DeferredMergeOutcome: Equatable, Sendable {
        /// The unprotected active conversations that belong on the hash are one now, and no
        /// protected one is left beside them.
        case merged
        /// A conversation a pending send, a saved reply draft or a chat-preview retry anchors
        /// is on the hash beside another: the free ones were merged, it was not, and the merge
        /// is owed until it is released. `unfinishedAddresses`: what the rows of the
        /// conversations on the hash name, normalized.
        case blockedByProtectedConversation(unfinishedAddresses: Set<String>)
        /// Nothing was committed: a fetch or the save failed, or the caller was cancelled while
        /// it waited for the gate.
        case failed
    }

    /// Merges the active conversations that a contact unification's repair gave one hash
    /// (`ParticipantHashRepair.DeferredMerge`), in a cleanup-sensitive hold of its own, after
    /// the hold the repair ran in has ended. Each merge read every message of both
    /// conversations, and their labels one message at a time, and every merge of a pass was
    /// made in the one hold every send and draft save waits on (architecture review 2026-11,
    /// contacts-person#3). Now each merge is a hold, and the caller checks for cancellation
    /// between two; one still waiting for the gate when its caller is cancelled is not made.
    ///
    /// Nothing read before the hold is trusted in it. A send may have anchored to one of the
    /// conversations since the repair's hold ended, a merge been made by another pass, or a
    /// conversation be on the hash for a stored value only (a chat-preview retry's anchor kept
    /// one on an old hash until contacts-person#3's near-miss, and a store an earlier build
    /// left can still hold one): it is someone else's chat. So the hold reads the
    /// conversations on the hash again, keeps only those whose rows give them that hash with
    /// what the repair hashed with (`ParticipantHashRepair.Hashing`: taken for identity, the
    /// stored hash let a released anchor's chat be merged into another person's, as this
    /// change's review found by a probe), reads the protections the repair reads (the pending send
    /// records and saved reply drafts, the chat-preview retry anchors, the pending actions to
    /// retarget), and leaves a protected conversation as the repair does. The winner is chosen
    /// by the messages the store counts (`count(for:)`), never by reading each conversation's
    /// messages, and the messages the merge moves are read once, with their labels, before it.
    /// The context is rolled back and refreshed first: the hold before this one may have left
    /// changes a failed save did not commit, and values read before the gate was released. The
    /// hold saves through the cleanup's own save (`saveCleanupHold`), or rolls back what it
    /// changed.
    ///
    /// Gate first and no conversation's turn, like every cleanup-sensitive pass. Never call it
    /// from inside a hold, a lease or the maintenance boundary: it takes the gate.
    func mergeConversationsSharingHash(
        _ merge: ParticipantHashRepair.DeferredMerge,
        hashedWith hashing: ParticipantHashRepair.Hashing,
        in context: NSManagedObjectContext
    ) async -> DeferredMergeOutcome {
        do {
            return try await conversationMutationSerializer.performThrowingCleanupSensitiveMutation {
                [self] () async throws -> DeferredMergeOutcome in
                try Task.checkCancellation()
                let staged = await context.perform { [self] () -> StagedMerge in
                    context.rollback()
                    context.refreshAllObjects()
                    return stageMerge(onHash: merge.participantHash, hashedWith: hashing, in: context)
                }
                guard staged.outcome != .failed else {
                    await context.perform { context.rollback() }
                    return .failed
                }
                do {
                    try await saveCleanupHold(context)
                } catch {
                    Log.error("Failed to save a deferred merge; rolling it back", category: .coreData, error: error)
                    await context.perform {
                        context.rollback()
                        context.refreshAllObjects()
                    }
                    return .failed
                }
                await context.perform { [coreDataStack] in
                    if !staged.deletedObjectIDs.isEmpty {
                        NSManagedObjectContext.mergeChanges(
                            fromRemoteContextSave: [NSDeletedObjectsKey: staged.deletedObjectIDs],
                            into: [coreDataStack.viewContext]
                        )
                        Log.info(
                            "Merged \(staged.deletedObjectIDs.count) conversation(s) a contact link gave one hash",
                            category: .coreData
                        )
                    }
                    // As every cleanup hold leaves its context: nothing kept from this hold's reads.
                    context.refreshAllObjects()
                }
                return staged.outcome
            }
        } catch {
            // Cancelled while it waited for the gate, or in it before it read anything.
            return .failed
        }
    }

    /// What a merge hold changed, before its save.
    private struct StagedMerge: Sendable {
        let outcome: DeferredMergeOutcome
        let deletedObjectIDs: [NSManagedObjectID]
    }

    /// The hold's work up to its save, on `context`'s queue.
    private func stageMerge(
        onHash hash: String,
        hashedWith hashing: ParticipantHashRepair.Hashing,
        in context: NSManagedObjectContext
    ) -> StagedMerge {
        let failed = StagedMerge(outcome: .failed, deletedObjectIDs: [])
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
            // leaves it alone, and so does its merge. Nor is a conversation whose rows give
            // it another hash one of this merge's: a chat on this hash for a stored value only.
            group = try context.fetch(request).filter { conversation in
                conversation.conversationType != .list
                    && participantRowIdentity(
                        of: conversation,
                        myAliases: hashing.myAliases,
                        contactLinks: hashing.contactLinks
                    )?.identity.participantHash == hash
            }
            pendingSendConversationIds = try pendingSendConversationIDs(in: context)
            pendingActionsByConversationID = try PendingAction.referencesByConversationID(in: context)
            chatPreviewRetryAnchors = try self.chatPreviewRetryAnchors(in: context)
        } catch {
            Log.error("Failed to read a deferred merge's conversations", category: .coreData, error: error)
            return failed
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
                    return failed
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
                Log.error("Failed to merge the conversations a contact link gave one hash", category: .coreData, error: error)
                return failed
            }
        }

        // Done when nothing protected is left beside another conversation on the hash.
        guard let owedAddresses else { return StagedMerge(outcome: .merged, deletedObjectIDs: deletedObjectIDs) }
        return StagedMerge(
            outcome: .blockedByProtectedConversation(unfinishedAddresses: owedAddresses),
            deletedObjectIDs: deletedObjectIDs
        )
    }
}
