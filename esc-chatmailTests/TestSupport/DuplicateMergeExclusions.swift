import CoreData
@testable import esc_chatmail

/// What a test hands `ConversationMerger.mergeActiveConversationDuplicates(in:loadExcluded:)`
/// where its store holds nothing the merge must leave out.
///
/// The argument is required in the app, so that a caller cannot merge on the stored
/// `participantHash` alone by leaving it out: `DataCleanupService` passes the chat-preview retry
/// anchors and the conversations whose rows give them another hash. A test of the merger itself
/// builds a store with neither, and says so with this value.
enum DuplicateMergeExclusions {
    static let none: @Sendable (NSManagedObjectContext) throws -> (Conversation) -> Bool = { _ in { _ in false } }
}
