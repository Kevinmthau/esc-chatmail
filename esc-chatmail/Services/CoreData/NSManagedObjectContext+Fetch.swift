import Foundation
import CoreData

// MARK: - Predicate Builders

/// Type-safe predicates for Message entity
enum MessagePredicates {
    /// Not in Drafts, Spam or Trash: flags since model 10 (`SystemLabel`).
    /// Until then a SUBQUERY over `labels`, because the SQLite store compiled
    /// `NONE labels.id IN %@` to a label join, which dropped messages with no
    /// labels at all and kept excluded ones that also carried an allowed label
    /// (SPAM + INBOX). In-memory stores (and so every unit test) evaluated
    /// `NONE` correctly, hiding the bug. The dropped messages included every
    /// just-sent reply: the optimistic row has no labels until its sync echo
    /// arrives, so the transcript could not publish or scroll to it, and the
    /// sent bubble appeared only with the echo, often under the keyboard. Flags
    /// carry none of that: a row with no labels holds NO in each.
    /// `MessagePredicatesSQLiteTests` pins the overloads against a real SQLite
    /// store.
    static let notInExcludedMailbox = NSCompoundPredicate(
        andPredicateWithSubpredicates: SystemLabel.chatExcluded.map { $0.predicate(present: false) }
    )

    static func id(_ id: String) -> NSPredicate {
        NSPredicate(format: "id == %@", id)
    }

    static func ids(_ ids: [String]) -> NSPredicate {
        NSPredicate(format: "id IN %@", ids)
    }

    static func inConversation(_ conversation: Conversation) -> NSPredicate {
        NSPredicate(format: "conversation == %@", conversation)
    }

    /// Messages shown in a chat transcript: everything in the conversation
    /// except drafts, spam and trash (`notInExcludedMailbox`).
    static func visibleInChat(conversation: Conversation) -> NSPredicate {
        NSCompoundPredicate(andPredicateWithSubpredicates: [
            NSPredicate(format: "conversation == %@", conversation),
            notInExcludedMailbox
        ])
    }

    /// `visibleInChat(conversation:)` for a caller that holds the
    /// conversation's objectID and not the object, such as a page load on a
    /// background context. The ID must be permanent: a temporary ID names a
    /// conversation the store has no row for yet, so SQLite cannot find its
    /// messages by it. `visibleInChat(conversationId:)` is the form for those.
    static func visibleInChat(conversationObjectID: NSManagedObjectID) -> NSPredicate {
        NSCompoundPredicate(andPredicateWithSubpredicates: [
            NSPredicate(format: "conversation == %@", conversationObjectID),
            notInExcludedMailbox
        ])
    }

    /// See `visibleInChat(conversation:)`. This form joins every message to
    /// its conversation to compare a UUID. Before model 8 no index covered
    /// that UUID, and on a store without SQLite statistics the join walked
    /// the whole message table (`docs/scalability-review.md`,
    /// `chat-transcript-uuid-join-offset-paging`); model 8's
    /// `byConversationIdIndex` lets SQLite find the conversation first, but
    /// which side it starts from is still its cost choice, and the objectID
    /// form needs no join at all.
    /// Use it only where the conversation has no permanent objectID yet.
    static func visibleInChat(conversationId: UUID) -> NSPredicate {
        NSCompoundPredicate(andPredicateWithSubpredicates: [
            NSPredicate(format: "conversation.id == %@", conversationId as CVarArg),
            notInExcludedMailbox
        ])
    }

    /// The unread INBOX messages of one conversation, which is what opening a
    /// chat marks read and what the conversation's unread count counts.
    ///
    /// `isUnread != NO`, not `isUnread == YES`, was deliberate while model 7
    /// had the store-wide `byIsUnreadIndex`: with the equality SQLite drove
    /// the fetch from it, with or without statistics, visiting every unread
    /// message in the mailbox to find the few in this conversation
    /// (`docs/scalability-review.md`, `chat-open-unread-snapshot`). SQLite
    /// never drives a search from an inequality, so this spelling left it the
    /// conversation's own index. Model 8 drops that index and adds
    /// (conversation, isUnread), so either spelling is now driven by the
    /// conversation; this one stays because it is the one the plan tests have
    /// measured. `isUnread` is not optional, so the two select the same rows.
    /// `ScaleQueryPlanTests` pins the plan. INBOX is a flag since model 10
    /// (`SystemLabel`), so the fetch joins no label.
    static func unreadInInbox(conversationObjectID: NSManagedObjectID) -> NSPredicate {
        NSPredicate(
            format: "conversation == %@ AND isUnread != NO AND hasInboxLabel == YES",
            conversationObjectID
        )
    }
}

/// Type-safe predicates for Conversation entity
enum ConversationPredicates {
    static func id(_ id: UUID) -> NSPredicate {
        NSPredicate(format: "id == %@", id as CVarArg)
    }

    static let active = NSPredicate(format: "archivedAt == nil")
    static let empty = NSPredicate(format: "messages.@count == 0 AND participants.@count == 0")
    /// List conversations, exactly. `listId` is set if and only if the row was
    /// created for a List-Id identity; rows predating the attribute have nil
    /// and are useless to title repair anyway (the heuristic needs the id).
    static let hasListId = NSPredicate(format: "listId != nil")
}

/// Type-safe predicates for PendingAction entity
enum PendingActionPredicates {
    static let completed = NSPredicate(format: "status == %@", "completed")
}

/// Type-safe predicates for Attachment entity
enum AttachmentPredicates {
    static let orphaned = NSPredicate(format: "message == nil AND replyDraft == nil AND composeDraft == nil")
}
