import XCTest
import CoreData
@testable import esc_chatmail

/// Runs the chat visibility and unread-INBOX predicates against a real SQLite
/// store. The in-memory store every other chat suite uses evaluates
/// predicates in memory. Until model 10 the exclusion was over `labels`, and
/// the SQLite store compiled `conversation.id == %@ AND NONE labels.id IN %@`
/// to a label join that both dropped messages with no labels and kept
/// excluded ones that also carried an allowed label (SPAM + INBOX). The
/// just-sent (optimistic) reply has no labels until its sync echo arrives, so
/// on device the transcript could not publish or anchor to it: the sent
/// bubble appeared only when the echo landed, often under the keyboard. Since
/// model 10 the system labels are flags (`SystemLabel`), and these pin that a
/// row with none set is kept and an excluded one dropped, on SQLite.
final class MessagePredicatesSQLiteTests: XCTestCase {
    @discardableResult
    private func message(
        _ id: String,
        labels: Set<String> = [],
        unread: Bool = false,
        in conversation: Conversation,
        context: NSManagedObjectContext
    ) -> Message {
        let builder = MessageBuilder().withId(id).inConversation(conversation)
        let message = (unread ? builder.unread() : builder.read()).build(in: context)
        message.setSystemLabels(fromGmailLabelIDs: labels)
        return message
    }

    private func makeThread(
        in context: NSManagedObjectContext
    ) -> Conversation {
        let conversation = ConversationBuilder().build(in: context)
        message("optimistic-reply", in: conversation, context: context)
        message("inbox-message", labels: ["INBOX"], in: conversation, context: context)
        message("spam-message", labels: ["SPAM", "INBOX"], in: conversation, context: context)
        message("trash-message", labels: ["TRASH"], in: conversation, context: context)
        message("draft-message", labels: ["DRAFT"], in: conversation, context: context)
        return conversation
    }

    /// Revert-check: dropping the SPAM term from
    /// `MessagePredicates.notInExcludedMailbox` fetches "spam-message" here
    /// too, and dropping the TRASH or DRAFT term the other.
    func testVisibleInChatByConversationId_sqliteStore_keepsUnlabeledMessageAndExcludesSpam() throws {
        let stack = TestCoreDataStack(storeKind: .sqlite)
        let context = stack.viewContext

        try context.performAndWait {
            let conversationUUID = makeThread(in: context).id
            try context.save()
            context.reset()

            let request = NSFetchRequest<Message>(entityName: "Message")
            request.predicate = MessagePredicates.visibleInChat(conversationId: conversationUUID)
            let ids = Set(try context.fetch(request).map(\.id))

            XCTAssertEqual(ids, ["optimistic-reply", "inbox-message"])
        }
    }

    /// Revert-check: `visibleInChat(conversation:)` without
    /// `notInExcludedMailbox` fetches every message of the thread.
    func testVisibleInChatByConversation_sqliteStore_keepsUnlabeledMessageAndExcludesSpam() throws {
        let stack = TestCoreDataStack(storeKind: .sqlite)
        let context = stack.viewContext

        try context.performAndWait {
            let conversation = makeThread(in: context)
            try context.save()
            let conversationID = conversation.objectID
            context.reset()
            let reloadedConversation = try XCTUnwrap(
                context.existingObject(with: conversationID) as? Conversation
            )

            let request = NSFetchRequest<Message>(entityName: "Message")
            request.predicate = MessagePredicates.visibleInChat(conversation: reloadedConversation)

            XCTAssertEqual(Set(try context.fetch(request).map(\.id)), ["optimistic-reply", "inbox-message"])
            XCTAssertEqual(try context.count(for: request), 2)
        }
    }

    /// Revert-check: `visibleInChat(conversationObjectID:)` without
    /// `notInExcludedMailbox` fetches the excluded messages too, and dropping
    /// its `conversation == %@` adds "other-chat-message".
    func testVisibleInChatByConversationObjectID_sqliteStore_matchesTheOtherForms() throws {
        let stack = TestCoreDataStack(storeKind: .sqlite)
        let context = stack.viewContext

        try context.performAndWait {
            let conversation = makeThread(in: context)
            message("other-chat-message", in: ConversationBuilder().build(in: context), context: context)
            try context.save()
            let conversationID = conversation.objectID
            XCTAssertFalse(conversationID.isTemporaryID)
            context.reset()

            let request = NSFetchRequest<Message>(entityName: "Message")
            request.predicate = MessagePredicates.visibleInChat(conversationObjectID: conversationID)

            XCTAssertEqual(Set(try context.fetch(request).map(\.id)), ["optimistic-reply", "inbox-message"])
            XCTAssertEqual(try context.count(for: request), 2)
        }
    }

    /// The unread INBOX messages of one conversation, on a real SQLite store.
    ///
    /// Revert-check: dropping `conversation == %@` from
    /// `MessagePredicates.unreadInInbox` adds "other-chat-unread", dropping
    /// `isUnread != NO` adds "read-inbox", and dropping the INBOX flag term
    /// adds "unread-not-in-inbox".
    ///
    /// HONEST SCOPE: `isUnread == YES` in place of `isUnread != NO` selects
    /// the same rows and passes this test. What that spelling costs is the
    /// query plan, which `ScaleQueryPlanTests` pins.
    func testUnreadInInbox_sqliteStore_selectsOnlyTheConversationsUnreadInboxMessages() throws {
        let stack = TestCoreDataStack(storeKind: .sqlite)
        let context = stack.viewContext

        try context.performAndWait {
            let conversation = ConversationBuilder().build(in: context)
            let otherConversation = ConversationBuilder().build(in: context)

            message("unread-inbox", labels: ["INBOX"], unread: true, in: conversation, context: context)
            message("unread-inbox-and-starred", labels: ["INBOX", "STARRED"], unread: true, in: conversation, context: context)
            message("read-inbox", labels: ["INBOX"], in: conversation, context: context)
            message("unread-not-in-inbox", labels: ["STARRED"], unread: true, in: conversation, context: context)
            message("other-chat-unread", labels: ["INBOX"], unread: true, in: otherConversation, context: context)
            try context.save()
            let conversationID = conversation.objectID
            context.reset()

            let request = NSFetchRequest<Message>(entityName: "Message")
            request.predicate = MessagePredicates.unreadInInbox(conversationObjectID: conversationID)

            XCTAssertEqual(
                try context.fetch(request).map(\.id).sorted(),
                ["unread-inbox", "unread-inbox-and-starred"]
            )
            XCTAssertEqual(try context.count(for: request), 2)
        }
    }
}
