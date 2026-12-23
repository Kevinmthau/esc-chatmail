import CoreData
import XCTest
@testable import esc_chatmail

/// An optimistic send's stamp (`OptimisticSendStampPolicy`) on the send path: the message's
/// `internalDate`, the conversation's `lastMessageDate` and the record's `createdAt` are one
/// date: Gmail's estimated time where it is within 15 minutes of the device's, the device's
/// otherwise, and after the chat's last message where that is later (architecture review
/// 2026-11, gap-wall-clock-time#6). Both readings are the test's (`OptimisticSendClock`).
///
/// The suite's context is a main-queue one (`makeMainQueueViewContext()`), as in
/// `GmailSendServiceOptimisticFailureTests`: `GmailSendService` touches it directly.
@MainActor
final class GmailSendServiceOptimisticStampTests: XCTestCase {
    private var coreDataStack: TestCoreDataStack!
    private var viewContext: NSManagedObjectContext!
    private var clock: ClockReadings!
    private var sendService: GmailSendService!

    override func setUp() {
        super.setUp()
        coreDataStack = TestCoreDataStack()
        viewContext = coreDataStack.makeMainQueueViewContext()
        clock = ClockReadings(device: Date(timeIntervalSinceReferenceDate: 816_000_000))
        let clock = self.clock!
        sendService = GmailSendService(
            viewContext: viewContext,
            stampClock: OptimisticSendClock(
                deviceNow: { clock.device },
                estimatedServerNow: { clock.server }
            )
        )
    }

    override func tearDown() {
        sendService = nil
        clock = nil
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

        sendService.rollbackOptimisticMessageBeforeTransmission(
            byID: handle.optimisticMessageID,
            fallbackAttachmentReferences: []
        )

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

        sendService.rollbackOptimisticMessageBeforeTransmission(
            byID: handle.optimisticMessageID,
            fallbackAttachmentReferences: []
        )

        // Revert-check: the snapshot's `createdAt = Date()` again counts the received message,
        // dated by Gmail two minutes ahead, as newer than the send, and the chat the user
        // archived stays unarchived.
        XCTAssertEqual(fixture.conversation.archivedAt, fixture.archivedAt)
        XCTAssertTrue(fixture.conversation.hidden)
    }

    /// The device's clock five minutes fast: the send is stamped with Gmail's time.
    ///
    /// Revert-check: stamping from `stampClock.deviceNow()` alone, in place of
    /// `startingNow(device:estimatedServer:)`, puts this five minutes later.
    func testSendFromAFastClock_isStampedWithGmailsTime() async throws {
        clock.server = clock.device.addingTimeInterval(-300)

        let message = try await sendToANewChat("fast-clock@example.com")

        XCTAssertEqual(message.internalDate, clock.device.addingTimeInterval(-300))
        XCTAssertEqual(try mutationRecord(id: message.id)?.createdAt, message.internalDate)
        XCTAssertEqual(message.conversation?.lastMessageDate, message.internalDate)
    }

    /// The device's clock five minutes slow: Gmail's time corrects it too, which the earlier of
    /// the two clocks (`conservativeNow()`) never did.
    func testSendFromASlowClock_isStampedWithGmailsTime() async throws {
        clock.server = clock.device.addingTimeInterval(300)

        let message = try await sendToANewChat("slow-clock-new@example.com")

        XCTAssertEqual(message.internalDate, clock.device.addingTimeInterval(300))
    }

    /// A `Date` header three days slow (a TLS-intercepting proxy with a wrong clock) is believed
    /// by the estimate, which accepts 30 days, and would have stamped every reply three days back.
    ///
    /// Revert-check: dropping the `maximumServerSkew` bound from `startingNow` stamps this three
    /// days back.
    func testSendBehindAProxyThreeDaysSlow_isStampedWithTheDevicesTime() async throws {
        clock.server = clock.device.addingTimeInterval(-3 * 86_400)

        let message = try await sendToANewChat("slow-proxy@example.com")

        XCTAssertEqual(message.internalDate, clock.device)
    }

    /// No response has been heard from Gmail in this process yet.
    func testSendWithNoEstimate_isStampedWithTheDevicesTime() async throws {
        let message = try await sendToANewChat("no-estimate@example.com")

        XCTAssertEqual(message.internalDate, clock.device)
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
        clock.device = clock.device.addingTimeInterval(-60)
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
        let archivedAt = clock.device.addingTimeInterval(-3600)
        let lastMessageDate = clock.device.addingTimeInterval(120)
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

    private func sendToANewChat(_ recipient: String) async throws -> Message {
        let handle = try await sendService.createOptimisticMessage(
            to: [recipient],
            body: "A send",
            optimisticConversation: .participantHash(
                calculateParticipantHash(from: [normalizedEmail(recipient)])
            )
        )
        return try XCTUnwrap(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
    }

    private func mutationRecord(id: String) throws -> OutboundSendMutationRecord? {
        let request = OutboundSendMutationRecord.fetchRequest()
        request.predicate = NSPredicate(format: "id == %@", id)
        request.fetchLimit = 1
        request.includesPendingChanges = true
        return try viewContext.fetch(request).first
    }
}

/// The device's time and Gmail's estimated time as a test sets them.
///
/// `@unchecked Sendable`: read and written only under `lock`.
private final class ClockReadings: @unchecked Sendable {
    private let lock = NSLock()
    private var _device: Date
    private var _server: Date?

    init(device: Date) {
        _device = device
    }

    var device: Date {
        get { lock.withLock { _device } }
        set { lock.withLock { _device = newValue } }
    }

    var server: Date? {
        get { lock.withLock { _server } }
        set { lock.withLock { _server = newValue } }
    }
}
