import CoreData
import XCTest
@testable import esc_chatmail

/// An optimistic send's stamp (`OptimisticSendStampPolicy`) on the send path: the message's
/// `internalDate`, the conversation's `lastMessageDate` and the record's `createdAt` are one
/// date, Gmail's time where the device's clock is ahead and after the chat's last message where
/// it is behind (architecture review 2026-11, gap-wall-clock-time#6).
///
/// The suite's context is a main-queue one (`makeMainQueueViewContext()`), as in
/// `GmailSendServiceOptimisticFailureTests`: `GmailSendService` touches it directly.
@MainActor
final class GmailSendServiceOptimisticStampTests: XCTestCase {
    private var coreDataStack: TestCoreDataStack!
    private var viewContext: NSManagedObjectContext!
    private var serverTime: FakeServerTimeSource!
    private var sendService: GmailSendService!

    override func setUp() {
        super.setUp()
        coreDataStack = TestCoreDataStack()
        viewContext = coreDataStack.makeMainQueueViewContext()
        serverTime = FakeServerTimeSource(serverOffsetFromDevice: 0)
        sendService = GmailSendService(viewContext: viewContext, serverTime: serverTime)
    }

    override func tearDown() {
        sendService = nil
        serverTime = nil
        viewContext = nil
        coreDataStack = nil
        super.tearDown()
    }

    /// The device's clock two minutes slow: the chat's last message, dated by Gmail, reads two
    /// minutes ahead of it.
    func testReplyFromASlowClock_sortsAfterTheLastMessage_andItsRollbackRestoresTheArchive() async throws {
        let fixture = try makeArchivedChatWithAMessageAheadOfTheDevice(recipient: "slow-clock@example.com")

        let handle = try await sendService.createOptimisticMessage(
            to: [fixture.recipient],
            body: "Reply from a slow clock",
            optimisticConversation: .participantHash(fixture.participantHash)
        )
        let message = try XCTUnwrap(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        let record = try XCTUnwrap(mutationRecord(id: handle.optimisticMessageID))

        // Revert-check: stamping `message.internalDate` with `now` again puts the reply two
        // minutes before the message it answers, and the rollback below then finds that
        // message newer than the reply (`hasRemainingMessageSupersedingOptimisticMessage`) and
        // leaves the chat the user archived unarchived.
        XCTAssertEqual(message.internalDate, fixture.lastMessageDate.addingTimeInterval(0.001))
        XCTAssertEqual(record.createdAt, message.internalDate)
        XCTAssertEqual(fixture.conversation.lastMessageDate, message.internalDate)
        XCTAssertNil(fixture.conversation.archivedAt, "Precondition: the send unarchived the chat")

        sendService.handleFailedOptimisticMessage(message)

        XCTAssertEqual(fixture.conversation.archivedAt, fixture.archivedAt)
        XCTAssertTrue(fixture.conversation.hidden)
    }

    /// The same chat, rolled back after its optimistic message is already gone, which compares
    /// the remaining messages with the snapshot's `createdAt`.
    func testRollbackOfAReplyAlreadyGone_fromASlowClock_restoresTheArchive() async throws {
        let fixture = try makeArchivedChatWithAMessageAheadOfTheDevice(recipient: "slow-clock-gone@example.com")
        let handle = try await sendService.createOptimisticMessage(
            to: [fixture.recipient],
            body: "Reply from a slow clock",
            optimisticConversation: .participantHash(fixture.participantHash)
        )
        let message = try XCTUnwrap(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        viewContext.delete(message)
        try viewContext.save()
        XCTAssertNil(fixture.conversation.archivedAt, "Precondition: the send unarchived the chat")

        sendService.handleFailedOptimisticMessage(
            byID: handle.optimisticMessageID,
            fallbackAttachmentReferences: []
        )

        // Revert-check: the snapshot's `createdAt = Date()` again counts the received message,
        // dated by Gmail two minutes ahead, as newer than the send, and the chat the user
        // archived stays unarchived.
        XCTAssertEqual(fixture.conversation.archivedAt, fixture.archivedAt)
        XCTAssertTrue(fixture.conversation.hidden)
    }

    /// The device's clock ten minutes fast: the send is stamped with Gmail's time.
    func testSendFromAFastClock_isStampedWithGmailsTime() async throws {
        serverTime.serverOffsetFromDevice = -600
        let recipient = "fast-clock@example.com"
        let before = Date()

        let handle = try await sendService.createOptimisticMessage(
            to: [recipient],
            body: "Send from a fast clock",
            optimisticConversation: .participantHash(
                calculateParticipantHash(from: [normalizedEmail(recipient)])
            )
        )
        let after = Date()
        let message = try XCTUnwrap(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        let record = try XCTUnwrap(mutationRecord(id: handle.optimisticMessageID))

        // Revert-check: stamping from `Date()` in place of `serverTime.conservativeNow()` puts
        // this ten minutes later.
        XCTAssertGreaterThanOrEqual(message.internalDate, before.addingTimeInterval(-600))
        XCTAssertLessThanOrEqual(message.internalDate, after.addingTimeInterval(-600))
        XCTAssertEqual(record.createdAt, message.internalDate)
        XCTAssertEqual(message.conversation?.lastMessageDate, message.internalDate)
    }

    /// The clock set back a minute between two replies to one chat: the second still sorts
    /// after the first.
    func testTwoReplies_clockSetBackBetweenThem_keepTheirTapOrder() async throws {
        let recipient = "set-back@example.com"
        let participantHash = calculateParticipantHash(from: [normalizedEmail(recipient)])

        let first = try await sendService.createOptimisticMessage(
            to: [recipient],
            body: "First",
            optimisticConversation: .participantHash(participantHash)
        )
        serverTime.serverOffsetFromDevice = -60
        let second = try await sendService.createOptimisticMessage(
            to: [recipient],
            body: "Second",
            optimisticConversation: .participantHash(participantHash)
        )

        let firstMessage = try XCTUnwrap(sendService.fetchMessageSync(byID: first.optimisticMessageID))
        let secondMessage = try XCTUnwrap(sendService.fetchMessageSync(byID: second.optimisticMessageID))
        XCTAssertEqual(firstMessage.conversation?.objectID, secondMessage.conversation?.objectID, "Precondition")
        // Revert-check: stamping with `lastMessageDate: nil` (no clamp to the chat's last
        // message) puts the second a minute before the first.
        XCTAssertEqual(secondMessage.internalDate, firstMessage.internalDate.addingTimeInterval(0.001))
        XCTAssertEqual(try mutationRecord(id: second.optimisticMessageID)?.createdAt, secondMessage.internalDate)
    }

    // MARK: - Helpers

    private struct ArchivedChatFixture {
        let recipient: String
        let participantHash: String
        let conversation: Conversation
        let archivedAt: Date
        let lastMessageDate: Date
    }

    /// An archived chat with no INBOX mail whose last message, received, is dated two minutes
    /// after the device's now.
    private func makeArchivedChatWithAMessageAheadOfTheDevice(recipient: String) throws -> ArchivedChatFixture {
        let participantHash = calculateParticipantHash(from: [normalizedEmail(recipient)])
        let archivedAt = Date().addingTimeInterval(-3600)
        let lastMessageDate = Date().addingTimeInterval(120)
        let conversation = ConversationBuilder()
            .withParticipantHash(participantHash)
            .withLastMessageDate(lastMessageDate)
            .hasInboxMessages(false)
            .archivedOn(archivedAt)
            .setHidden()
            .build(in: viewContext)
        let nonInboxLabel = LabelBuilder()
            .withId("CATEGORY_PERSONAL")
            .withName("Personal")
            .build(in: viewContext)
        MessageBuilder()
            .withId("received-ahead-of-the-device-\(recipient)")
            .withDate(lastMessageDate)
            .inConversation(conversation)
            .build(in: viewContext)
            .addToLabels(nonInboxLabel)
        try viewContext.save()
        return ArchivedChatFixture(
            recipient: recipient,
            participantHash: participantHash,
            conversation: conversation,
            archivedAt: archivedAt,
            lastMessageDate: lastMessageDate
        )
    }

    private func mutationRecord(id: String) throws -> OutboundSendMutationRecord? {
        let request = OutboundSendMutationRecord.fetchRequest()
        request.predicate = NSPredicate(format: "id == %@", id)
        request.fetchLimit = 1
        request.includesPendingChanges = true
        return try viewContext.fetch(request).first
    }
}
