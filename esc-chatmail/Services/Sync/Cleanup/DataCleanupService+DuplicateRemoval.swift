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

    /// Merges active conversation duplicates by delegating to ConversationManager, leaving
    /// out two kinds of conversation the participant-hash repair also leaves alone: one a
    /// chat-preview retry anchors, and one whose rows give it another hash than the one it is
    /// stored under, hashed as the repair hashes (`participantRowIdentity`, with
    /// `identityAliasProvider` and `contactLinkStore.snapshot()`). The second is what makes a
    /// stored hash the conversation's identity here: a conversation a retry anchored keeps an
    /// old hash until a contact pass gives it its own, which under the links adopted since can
    /// be another person's, and released before that pass it was merged into that person's
    /// chat (contacts-person#3's review, by a probe). A list conversation is keyed by its
    /// List-Id, and one with no row to derive an identity from keeps its stored hash, as
    /// before; while the account's aliases are not known no hash is asked about.
    ///
    /// - Parameter checksRowHashes: False only for the participant-set split migration,
    ///   which gave the conversations it merges their hashes from the messages it re-homed
    ///   and repairs their rows after the merge (`rebuildParticipantRowsForRehomedConversations`):
    ///   their rows are stale by design when this runs. The chat-preview anchors are left out
    ///   either way.
    @discardableResult
    func mergeActiveConversationDuplicates(
        in context: NSManagedObjectContext,
        checksRowHashes: Bool = true
    ) async -> Set<NSManagedObjectID>? {
        let myAliases = checksRowHashes ? await identityAliasProvider(context) : []
        let contactLinks = contactLinkStore.snapshot()
        return await conversationManager.mergeActiveConversationDuplicates(in: context) { [self] context in
            let anchors = try chatPreviewRetryAnchors(in: context)
            return { conversation in
                if anchors.anchors(conversation) { return true }
                guard !myAliases.isEmpty,
                      conversation.conversationType != .list,
                      let rowIdentity = participantRowIdentity(
                          of: conversation,
                          myAliases: myAliases,
                          contactLinks: contactLinks
                      ) else {
                    return false
                }
                return rowIdentity.identity.participantHash != conversation.participantHash
            }
        }
    }
}
