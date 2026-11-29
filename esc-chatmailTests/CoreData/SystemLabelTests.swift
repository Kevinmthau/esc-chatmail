import CoreData
import XCTest
@testable import esc_chatmail

/// The seam that keeps Gmail's system labels off `Message.labels` (model 10,
/// `SystemLabel`): `addToLabels(_:)` and `removeFromLabels(_:)` turn a system
/// label into its flag and join nothing, a flag is written only where it
/// changes, and `LabelPersister.saveLabels` stores no system label row. Any
/// one of them broken puts a system label back on the relationship, whose
/// inverse is mailbox-sized for it, and nothing says so but the scale harness
/// (`ScaleHubFaultTests`).
final class SystemLabelTests: XCTestCase {
    private var stack: TestCoreDataStack!

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack()
    }

    override func tearDown() {
        stack = nil
        super.tearDown()
    }

    /// Revert-check: the `SystemLabel(rawValue:)` arm of
    /// `Message.addToLabels(_:)`. Without it INBOX is joined and its flag
    /// stays NO.
    func testAddToLabels_systemLabel_setsItsFlag_andJoinsNothing() throws {
        let context = stack.newBackgroundContext()
        try context.performAndWait {
            let inbox = LabelBuilder().inbox().build(in: context)
            let message = MessageBuilder().build(in: context)

            message.addToLabels(inbox)

            XCTAssertTrue(message.hasInboxLabel)
            XCTAssertEqual(message.labels ?? [], [])
            XCTAssertEqual(message.storedLabelIDs, ["INBOX"])

            message.removeFromLabels(inbox)

            XCTAssertFalse(message.hasInboxLabel)
            XCTAssertEqual(message.storedLabelIDs, [])
            try context.save()
        }
    }

    /// Revert-check: the `isReserved` guard in `Message.addToLabels(_:)`.
    /// Without it UNREAD and IMPORTANT are joined.
    func testAddToLabels_reservedLabelWithNoFlag_changesNothing() throws {
        let context = stack.newBackgroundContext()
        context.performAndWait {
            let message = MessageBuilder().build(in: context)
            for id in ["UNREAD", "IMPORTANT", "CATEGORY_UPDATES", "CHAT"] {
                message.addToLabels(LabelBuilder().withId(id).withName(id).build(in: context))
            }

            XCTAssertEqual(message.labels ?? [], [])
            XCTAssertFalse(message.isUnread)
            XCTAssertEqual(message.storedLabelIDs, [])
        }
    }

    func testAddToLabels_userLabel_isJoined() throws {
        let context = stack.newBackgroundContext()
        context.performAndWait {
            let receipts = LabelBuilder().withId("Label_7").withName("Receipts").build(in: context)
            let message = MessageBuilder().unread().build(in: context)

            message.addToLabels(receipts)

            XCTAssertEqual((message.labels ?? []).map(\.id), ["Label_7"])
            XCTAssertEqual(message.storedLabelIDs, ["Label_7", "UNREAD"])
        }
    }

    /// An equal assignment still marks a row updated, which a refetch that
    /// changed nothing must not do (`ExistingMessageLabelDiff`).
    ///
    /// Revert-check: the `guard` in `Message.setSystemLabel(_:present:)`.
    func testSetSystemLabels_sameLabels_leaveTheRowUnchanged() throws {
        let context = stack.newBackgroundContext()
        try context.performAndWait {
            let message = MessageBuilder().build(in: context)
            message.setSystemLabels(fromGmailLabelIDs: ["INBOX", "SENT", "UNREAD", "Label_7"])
            try context.save()
            XCTAssertTrue(message.hasInboxLabel)
            XCTAssertTrue(message.hasSentLabel)
            XCTAssertFalse(message.isUnread, "UNREAD is `isUnread`'s writers' to set")

            message.setSystemLabels(fromGmailLabelIDs: ["INBOX", "SENT"])

            XCTAssertFalse(message.hasChanges)
            XCTAssertTrue(context.updatedObjects.isEmpty)

            message.setSystemLabels(fromGmailLabelIDs: ["INBOX", "SPAM"])

            XCTAssertEqual(message.systemLabelIDs, ["INBOX", "SPAM"])
            XCTAssertEqual(Set(message.changedValues().keys), ["hasSentLabel", "hasSpamLabel"])
        }
    }

    /// Revert-check: the `isReserved` filter in `MessagePersister.saveLabels`.
    func testSaveLabels_storesUserLabelsOnly() async throws {
        let persister = MessagePersister(
            coreDataStack: CoreDataStack(persistentContainerForTesting: stack.persistentContainer),
            saveHTML: { _, messageId in .savedWithoutWriting(messageId: messageId) },
            photoPrefetcher: { _ in }
        )
        let context = stack.newBackgroundContext()
        let gmailLabels = ["INBOX", "SENT", "UNREAD", "CATEGORY_SOCIAL", "Label_7"].map {
            GmailLabel(id: $0, name: $0, messageListVisibility: nil, labelListVisibility: nil, type: nil)
        }

        await persister.saveLabels(gmailLabels, in: context)

        let stored = try await context.perform {
            try context.fetch(NSFetchRequest<Label>(entityName: "Label")).map(\.id)
        }
        XCTAssertEqual(stored, ["Label_7"])
    }

    func testReservedIDs_coverEveryFlagAndTheUnflaggedSystemLabels() {
        for label in SystemLabel.allCases {
            XCTAssertTrue(SystemLabel.isReserved(label.rawValue), label.rawValue)
        }
        for id in ["UNREAD", "IMPORTANT", "CHAT", "CATEGORY_PERSONAL", "CATEGORY_SOCIAL",
                   "CATEGORY_PROMOTIONS", "CATEGORY_UPDATES", "CATEGORY_FORUMS"] {
            XCTAssertTrue(SystemLabel.isReserved(id), id)
        }
        XCTAssertFalse(SystemLabel.isReserved("Label_7"))
        XCTAssertEqual(Set(SystemLabel.chatExcluded.map(\.rawValue)), MessagePersister.excludedMailboxLabelIDs)
    }
}
