import CoreData
import XCTest
@testable import esc_chatmail

/// Labels that Gmail's history adds to a stored message (`LabelOperationProcessor.process`
/// with `.add`): a system label sets its flag (model 10, `SystemLabel`), a user label joins its
/// row, and one history item that carries both does both. Only the removal side was pinned
/// before: an add that wrote every system flag off, which would drop a "Move to Inbox" or a
/// star made in Gmail without a word, passed every history and sync suite.
final class HistoryLabelAdditionTests: XCTestCase {
    private var stack: TestCoreDataStack!

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack(storeKind: .sqlite)
    }

    override func tearDown() {
        stack = nil
        super.tearDown()
    }

    /// Revert-check: `present: operation == .add` in `LabelOperationProcessor.process`,
    /// replaced by `present: false` (the INBOX flag stays NO).
    func testAdd_inbox_setsTheInboxFlag_andTracksTheConversation() async throws {
        let context = stack.newBackgroundContext()
        let seeded = try await seedMessage(in: context)

        let modified = try await LabelOperationProcessor.process(
            items: [added(["INBOX"])],
            operation: .add,
            in: context,
            syncStartTime: nil
        )

        XCTAssertEqual(modified, [seeded.conversationID])
        try await context.perform {
            let message = try XCTUnwrap(try context.existingObject(with: seeded.messageID) as? Message)
            XCTAssertTrue(message.hasInboxLabel)
            XCTAssertEqual(message.storedLabelIDs, ["INBOX"])
            XCTAssertEqual(message.labels ?? [], [])
        }
    }

    /// Revert-check: `present: operation == .add` in `LabelOperationProcessor.process`,
    /// replaced by `present: false` (the star is lost).
    func testAdd_starred_setsTheStarredFlag() async throws {
        let context = stack.newBackgroundContext()
        let seeded = try await seedMessage(in: context)

        _ = try await LabelOperationProcessor.process(
            items: [added(["STARRED"])],
            operation: .add,
            in: context,
            syncStartTime: nil
        )

        try await context.perform {
            let message = try XCTUnwrap(try context.existingObject(with: seeded.messageID) as? Message)
            XCTAssertTrue(message.hasStarredLabel)
            XCTAssertEqual(message.storedLabelIDs, ["STARRED"])
        }
    }

    /// One item with a system label and a user label: the flag is set and the user label's row
    /// joined, neither in place of the other.
    ///
    /// Revert-check: `present: operation == .add` in `LabelOperationProcessor.process`,
    /// replaced by `present: false` (INBOX is lost, Label_7 still joined); and the user-label
    /// arm's `message.addToLabels(label)` removed (Label_7 is lost, INBOX still set).
    func testAdd_inboxAndAUserLabelInOneItem_setsTheFlag_andJoinsTheUserLabel() async throws {
        let context = stack.newBackgroundContext()
        let seeded = try await seedMessage(in: context, userLabelID: "Label_7")

        _ = try await LabelOperationProcessor.process(
            items: [added(["INBOX", "Label_7"])],
            operation: .add,
            in: context,
            syncStartTime: nil
        )

        try await context.perform {
            let message = try XCTUnwrap(try context.existingObject(with: seeded.messageID) as? Message)
            XCTAssertTrue(message.hasInboxLabel)
            XCTAssertEqual((message.labels ?? []).map(\.id), ["Label_7"])
            XCTAssertEqual(message.storedLabelIDs, ["INBOX", "Label_7"])
        }
    }

    func testEchoesLeaveRowsCleanAndDoNotTrackConversation() async throws {
        let context = stack.newBackgroundContext()
        let seeded = try await seedMessage(in: context, userLabelID: "Label_7")
        try await context.perform {
            let message = try XCTUnwrap(try context.existingObject(with: seeded.messageID) as? Message)
            let request = Label.fetchRequest()
            let label = try XCTUnwrap(try context.fetch(request).first)
            message.addToLabels(label)
            try context.save()
        }
        let removed = HistoryLabelRemoved(message: MessageListItem(id: "m-1", threadId: "thread-1"), labelIds: ["UNREAD", "INBOX"])
        let removals = try await LabelOperationProcessor.process(items: [removed], operation: .remove, in: context, syncStartTime: nil)
        let additions = try await LabelOperationProcessor.process(items: [added(["Label_7"])], operation: .add, in: context, syncStartTime: nil)
        XCTAssertTrue(removals.isEmpty)
        XCTAssertTrue(additions.isEmpty)
        await context.perform { XCTAssertTrue(context.updatedObjects.isEmpty) }
    }

    func testRealChangesTrackAndDoNotDirtyUnchangedInboxIndicator() async throws {
        let context = stack.newBackgroundContext()
        let seeded = try await seedMessage(in: context, userLabelID: "Label_7")
        try await context.perform {
            let message = try XCTUnwrap(try context.existingObject(with: seeded.messageID) as? Message)
            let conversation = try XCTUnwrap(message.conversation)
            message.hasInboxLabel = true
            conversation.hasInbox = true
            conversation.latestInboxDate = message.internalDate
            try context.save()
        }
        let result = try await LabelOperationProcessor.process(items: [added(["INBOX", "STARRED", "Label_7"])], operation: .add, in: context, syncStartTime: nil)
        XCTAssertEqual(result, [seeded.conversationID])
        try await context.perform {
            let message = try XCTUnwrap(try context.existingObject(with: seeded.messageID) as? Message)
            let conversation = try XCTUnwrap(message.conversation)
            XCTAssertTrue(message.hasStarredLabel)
            XCTAssertEqual(message.labels?.count, 1)
            XCTAssertFalse(context.updatedObjects.contains(conversation))
        }
    }

    func testExcludedMailboxAdditionDeletesAndTracks() async throws {
        let context = stack.newBackgroundContext()
        let seeded = try await seedMessage(in: context)
        let result = try await LabelOperationProcessor.process(items: [added(["TRASH"])], operation: .add, in: context, syncStartTime: nil)
        XCTAssertEqual(result, [seeded.conversationID])
        await context.perform { XCTAssertTrue(context.deletedObjects.contains { $0.objectID == seeded.messageID }) }
    }

    func testOppositeUnreadRespectsMarkerAge() async throws {
        let context = stack.newBackgroundContext()
        let seeded = try await seedMessage(in: context)
        try await context.perform {
            let message = try XCTUnwrap(try context.existingObject(with: seeded.messageID) as? Message)
            message.localModifiedAt = Date().addingTimeInterval(-20 * 60)
            try context.save()
        }
        let fresh = try await LabelOperationProcessor.process(items: [added(["UNREAD"])], operation: .add, in: context, syncStartTime: nil)
        XCTAssertTrue(fresh.isEmpty)
        try await context.perform {
            let message = try XCTUnwrap(try context.existingObject(with: seeded.messageID) as? Message)
            XCTAssertFalse(message.isUnread)
            message.localModifiedAt = Date().addingTimeInterval(-31 * 60)
            try context.save()
        }
        let stale = try await LabelOperationProcessor.process(items: [added(["UNREAD"])], operation: .add, in: context, syncStartTime: nil)
        XCTAssertEqual(stale, [seeded.conversationID])
        try await context.perform {
            let message = try XCTUnwrap(try context.existingObject(with: seeded.messageID) as? Message)
            XCTAssertTrue(message.isUnread)
        }
    }

    // MARK: - Helpers

    private struct Seeded {
        let messageID: NSManagedObjectID
        let conversationID: NSManagedObjectID
    }

    private func added(_ labelIDs: [String]) -> HistoryLabelAdded {
        HistoryLabelAdded(message: MessageListItem(id: "m-1", threadId: "thread-1"), labelIds: labelIDs)
    }

    /// A saved message "m-1" with no label, in a conversation, and a user label's row when
    /// `userLabelID` names one.
    private func seedMessage(in context: NSManagedObjectContext, userLabelID: String? = nil) async throws -> Seeded {
        try await context.perform {
            let conversation = ConversationBuilder().build(in: context)
            let message = MessageBuilder()
                .withId("m-1")
                .withThreadId("thread-1")
                .inConversation(conversation)
                .build(in: context)
            if let userLabelID {
                LabelBuilder().withId(userLabelID).withName("Receipts").build(in: context)
            }
            try context.save()
            XCTAssertFalse(message.hasInboxLabel)
            XCTAssertFalse(message.hasStarredLabel)
            return Seeded(messageID: message.objectID, conversationID: conversation.objectID)
        }
    }
}
