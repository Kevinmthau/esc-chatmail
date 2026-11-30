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
    /// the conversations a chat-preview retry anchors alone as the participant-hash repair
    /// does: such a conversation keeps an old hash until the retry has run, which can be
    /// another person's under the links adopted since.
    @discardableResult
    func mergeActiveConversationDuplicates(
        in context: NSManagedObjectContext
    ) async -> Set<NSManagedObjectID>? {
        await conversationManager.mergeActiveConversationDuplicates(in: context) { [self] context in
            let anchors = try chatPreviewRetryAnchors(in: context)
            return { anchors.anchors($0) }
        }
    }
}
