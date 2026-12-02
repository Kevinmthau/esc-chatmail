import Foundation
import CoreData

// MARK: - Duplicate Removal

extension DataCleanupService {

    // There is no duplicate-message pass. `Message.id` has had a uniqueness
    // constraint since the first model version, so the store cannot hold two
    // rows with one ID, and the pass that looked for them read every message's
    // ID on each maintenance run to find nothing (`docs/scalability-review.md`,
    // `six-hour-maintenance-inside-sync-run`).

    /// Removes duplicate conversations by delegating to ConversationManager.
    func removeDuplicateConversations(in context: NSManagedObjectContext) async {
        await conversationManager.removeDuplicateConversations(in: context)
    }

    /// Which conversations whose rows give them another hash than the one they are stored
    /// under the duplicate merge leaves out (`mergeActiveConversationDuplicates`).
    enum DuplicateMergeRowCheck: Sendable {
        /// Every one, hashed with the account's aliases (`identityAliasProvider`) and the
        /// adopted links. While the aliases are not known nothing is merged: grouped by stored
        /// hash alone, a conversation a contact pass left on another person's hash was merged
        /// into that person's chat (contacts-person#3's third review, probe 7).
        case everyConversation
        /// Only one whose rows name an address a contact pass still owes a repair
        /// (`ContactUnificationOwedAddresses`), hashed with the split's own aliases and links:
        /// the participant-set split's. It gives the conversations it merges their hashes from
        /// the messages it re-homed and repairs their rows after the merge
        /// (`rebuildParticipantRowsForRehomedConversations`), so their rows are stale by design
        /// then, and a stale row alone says nothing. A conversation a contact pass could not
        /// finish is what the owed addresses name, and it was left on another person's hash
        /// (contacts-person#3's third review, probe 8). Nothing is owed in steady state.
        case owedConversations(owed: Set<String>, hashedWith: ParticipantHashRepair.Hashing)
    }

    /// Merges active conversation duplicates by delegating to ConversationManager, leaving
    /// out two kinds of conversation the participant-hash repair also leaves alone: one a
    /// chat-preview retry anchors, and one whose rows give it another hash than the one it is
    /// stored under, hashed as the repair hashes (`participantRowIdentity`), as `rowCheck`
    /// says. The second is what makes a stored hash the conversation's identity here: a
    /// conversation a retry anchored kept an old hash until a contact pass gave it its own,
    /// which under the links adopted since can be another person's, and released before that
    /// pass it was merged into that person's chat (contacts-person#3's review, by a probe). A
    /// contact pass gives such a conversation its hash in place now (contacts-person#3's
    /// near-miss), but a store an earlier build left can hold one until a pass reaches it. A
    /// list conversation is keyed by its List-Id, and one with no row to derive an identity
    /// from keeps its stored hash, as before.
    ///
    /// - Returns: The winners that absorbed a conversation, or nil where nothing was merged
    ///   because the merge failed or (`.everyConversation`) the account's aliases are not known.
    @discardableResult
    func mergeActiveConversationDuplicates(
        in context: NSManagedObjectContext,
        rowCheck: DuplicateMergeRowCheck = .everyConversation
    ) async -> Set<NSManagedObjectID>? {
        let hashing: ParticipantHashRepair.Hashing
        let owed: Set<String>?
        switch rowCheck {
        case .everyConversation:
            let myAliases = await identityAliasProvider(context)
            guard !myAliases.isEmpty else {
                Log.debug("Active duplicate merge skipped: the account's aliases are not known", category: .coreData)
                return nil
            }
            hashing = ParticipantHashRepair.Hashing(myAliases: myAliases, contactLinks: contactLinkStore.snapshot())
            owed = nil
        case let .owedConversations(owedAddresses, hashedWith):
            hashing = hashedWith
            owed = owedAddresses
        }
        return await conversationManager.mergeActiveConversationDuplicates(in: context) { [self] context in
            let anchors = try chatPreviewRetryAnchors(in: context)
            return { conversation in
                if anchors.anchors(conversation) { return true }
                // Nothing owed: no row is asked about (the split's steady state).
                guard owed?.isEmpty != true,
                      conversation.conversationType != .list,
                      let rowIdentity = participantRowIdentity(
                          of: conversation,
                          myAliases: hashing.myAliases,
                          contactLinks: hashing.contactLinks
                      ) else {
                    return false
                }
                if let owed, rowIdentity.rowAddresses.isDisjoint(with: owed) { return false }
                return rowIdentity.identity.participantHash != conversation.participantHash
            }
        }
    }
}
