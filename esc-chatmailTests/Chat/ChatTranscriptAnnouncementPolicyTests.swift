import CoreData
import XCTest
@testable import esc_chatmail

/// What the open chat announces (architecture review 2026-11,
/// gap-accessibility-architecture#2). In the default plan and in `Mac.xctestplan`. Rows come
/// from an in-memory store on this suite's main-queue context, as the mapper reads them.
///
/// HONEST SCOPE: the policy only. That the coordinator announces what the mark marked, and only
/// while uncovered, is `ChatMessagesCoordinatorTests`'; how it is posted is `ChatAnnouncerTests`'.
/// No announcement has been heard with VoiceOver on either platform.
@MainActor
final class ChatTranscriptAnnouncementPolicyTests: XCTestCase {
    private var stack: TestCoreDataStack!
    private var viewContext: NSManagedObjectContext!

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack()
        viewContext = stack.makeMainQueueViewContext()
    }

    override func tearDown() {
        viewContext = nil
        stack = nil
        super.tearDown()
    }

    // MARK: - Send outcomes

    /// Replies leaving `.sending` for failed or uncertain states are announced in one text, so
    /// that none cuts another off; where they had several outcomes each is counted, and two of
    /// one kind are counted.
    ///
    /// Revert-check: returning nothing for `.deliveryUnknown` in `countedSendOutcomeText` fails
    /// the first assertion; `"Your message was not sent"` for any count in
    /// `yourSendOutcomeText` fails the second.
    func testSendOutcome_failedReplies_areOneAnnouncement() {
        let a = Self.reply("a")
        let b = Self.reply("b")
        let c = Self.reply("c")
        let d = Self.reply("d")

        XCTAssertEqual(
            ChatTranscriptAnnouncementPolicy.sendOutcomeAnnouncement(
                old: [a: .sending, b: .sending, c: .sending],
                new: [a: .notSent, b: .deliveryUnknown, c: .sendFailed]
            ),
            "1 message was not sent. Delivery of 1 message is unknown. 1 message failed to send"
        )
        XCTAssertEqual(
            ChatTranscriptAnnouncementPolicy.sendOutcomeAnnouncement(
                old: [a: .sending, d: .sending],
                new: [a: .notSent, d: .notSent]
            ),
            "2 of your messages were not sent"
        )
    }

    /// "Your message" is said only where the replies had one outcome; mixed outcomes are each
    /// counted, so two replies are never heard as one reply with two outcomes.
    ///
    /// Revert-check: `if true` in place of `if counts.count == 1` in
    /// `ChatTranscriptAnnouncementPolicy.sendOutcomeAnnouncement` fails the mixed assertions
    /// (it said "Your message was not sent" alone); `"\(messages) were not sent"` for any count in
    /// `countedSendOutcomeText` fails the first.
    func testSendOutcome_mixedOutcomes_countEachKind_andOneReplyIsYourMessage() {
        let a = Self.reply("a")
        let b = Self.reply("b")
        let c = Self.reply("c")

        XCTAssertEqual(
            ChatTranscriptAnnouncementPolicy.sendOutcomeAnnouncement(
                old: [a: .sending, b: .sending],
                new: [a: .notSent, b: .deliveryUnknown]
            ),
            "1 message was not sent. Delivery of 1 message is unknown"
        )
        XCTAssertEqual(
            ChatTranscriptAnnouncementPolicy.sendOutcomeAnnouncement(
                old: [a: .sending, b: .sending, c: .sending],
                new: [a: .notSent, b: .notSent, c: .sendFailed]
            ),
            "2 messages were not sent. 1 message failed to send"
        )
        XCTAssertEqual(
            ChatTranscriptAnnouncementPolicy.sendOutcomeAnnouncement(old: [a: .sending], new: [a: .sendFailed]),
            "Your message failed to send"
        )
        XCTAssertEqual(
            ChatTranscriptAnnouncementPolicy.sendOutcomeAnnouncement(
                old: [a: .sending, b: .sending],
                new: [a: .deliveryUnknown, b: .deliveryUnknown]
            ),
            "Delivery of 2 of your messages is unknown"
        )
    }

    /// A row that arrives already failed (a window load, a chat opened on a failed reply), a
    /// row that was already failed, and the echo replacing a sent reply announce nothing.
    ///
    /// Revert-check: dropping `old[$0.key] == .sending` in
    /// `ChatTranscriptAnnouncementPolicy.sendOutcomeAnnouncement` announces the first two.
    func testSendOutcome_noTransitionOutOfSending_announcesNothing() {
        let reply = Self.reply("a")

        XCTAssertNil(ChatTranscriptAnnouncementPolicy.sendOutcomeAnnouncement(old: [:], new: [reply: .notSent]))
        XCTAssertNil(ChatTranscriptAnnouncementPolicy.sendOutcomeAnnouncement(old: [reply: .notSent], new: [reply: .notSent]))
        XCTAssertNil(ChatTranscriptAnnouncementPolicy.sendOutcomeAnnouncement(old: [reply: .sending], new: [:]))
    }

    /// The user's optimistic reply is keyed by its send's identity, `.sending` while its record
    /// has no marker and `.notSent` once the record says so; once the record is gone (the echo
    /// consumed it) the row has no status and is left out.
    ///
    /// Revert-check: `return [:]` at the top of `ChatTranscriptAnnouncementPolicy.ownSendStatuses`
    /// fails the first two assertions.
    func testOwnSendStatuses_optimisticReply_isSendingThenNotSentThenGone() throws {
        let optimisticID = UUID().uuidString
        let conversation = ConversationBuilder().visible().recentlyActive().build(in: viewContext)
        let message = MessageBuilder()
            .withId(optimisticID)
            .withBody("On my way")
            .fromMe()
            .inConversation(conversation)
            .build(in: viewContext)
        message.messageId = MimeBuilder.messageId(forOptimisticMessageID: optimisticID)
        let record = viewContext.insertTestObject(OutboundSendMutationRecord.self)
        record.id = optimisticID
        record.createdAt = Date()
        try viewContext.save()
        let identity = ChatMessageRowModelMapper.map(message).displayIdentity

        XCTAssertEqual(
            ChatTranscriptAnnouncementPolicy.ownSendStatuses(rows: [ChatMessageRowModelMapper.map(message)]),
            [identity: .sending]
        )

        record.remoteCommittedMessageId = OutboundSendRemoteState.notSentMessageID
        try viewContext.save()
        XCTAssertEqual(
            ChatTranscriptAnnouncementPolicy.ownSendStatuses(rows: [ChatMessageRowModelMapper.map(message)]),
            [identity: .notSent]
        )

        viewContext.delete(record)
        try viewContext.save()
        XCTAssertEqual(ChatTranscriptAnnouncementPolicy.ownSendStatuses(rows: [ChatMessageRowModelMapper.map(message)]), [:])
    }

    /// Only the user's own rows with a status are keyed: someone else's row and an own row
    /// with no status are left out.
    ///
    /// Revert-check: keeping rows whose status is `.none` (dropping `if status != .none` in
    /// `ChatTranscriptAnnouncementPolicy.ownSendStatuses`) fails this.
    ///
    /// HONEST SCOPE: an incoming row's status is always `.none`, so no fixture tells the
    /// `where row.isFromMe` filter from the `.none` one; it is there for a row the mapper
    /// someday gives one.
    func testOwnSendStatuses_leaveOutOthersRowsAndRowsWithNoStatus() {
        let incoming = makeRow(id: "incoming", fromMe: false)
        let sentAndDone = makeRow(id: "sent", fromMe: true)

        XCTAssertEqual(ChatTranscriptAnnouncementPolicy.ownSendStatuses(rows: [incoming, sentAndDone]), [:])
    }

    // MARK: - Arrivals

    /// One arrival names its sender; several from one sender count them; several from more
    /// than one say how many. No content is said.
    ///
    /// Revert-check: "New message" for a named single arrival in
    /// `ChatTranscriptAnnouncementPolicy.arrivalAnnouncement` fails the first assertion.
    func testArrivalAnnouncement_namesTheSenderOrCountsTheMessages() {
        let alice1 = makeRow(id: "alice-1", fromMe: false, senderName: "Alice Smith", body: "the secret plan")
        let alice2 = makeRow(id: "alice-2", fromMe: false, senderName: "Alice Smith")
        let bob = makeRow(id: "bob", fromMe: false, senderName: "Bob Jones")

        XCTAssertEqual(ChatTranscriptAnnouncementPolicy.arrivalAnnouncement(rows: [alice1]), "New message from Alice Smith")
        XCTAssertEqual(ChatTranscriptAnnouncementPolicy.arrivalAnnouncement(rows: [alice1, alice2]), "2 new messages from Alice Smith")
        XCTAssertEqual(ChatTranscriptAnnouncementPolicy.arrivalAnnouncement(rows: [alice1, bob]), "2 new messages")
        XCTAssertFalse(ChatTranscriptAnnouncementPolicy.arrivalAnnouncement(rows: [alice1])?.contains("secret") ?? true)
    }

    /// A display name is the sender's to choose: one shaped like an address is never said, and
    /// neither is the address itself (architecture review 2026-11, the review of this line's P1).
    ///
    /// Revert-check: the trimmed `row.senderName` in place of
    /// `PersonDisplayNameResolver.sanitizedExplicitDisplayName` in
    /// `ChatTranscriptAnnouncementPolicy.senderName` fails the first two; adding the address as
    /// a last candidate fails the third.
    func testArrivalAnnouncement_neverSaysAnAddressOrAnAddressShapedName() {
        let spoofedBank = makeRow(id: "bank", fromMe: false, senderName: "security@chase.example", email: "x@phish.example")
        let spoofedBoss = makeRow(id: "boss", fromMe: false, senderName: "Boss <boss@corp.example>", email: "x@phish.example")
        let nameless = makeRow(id: "nameless", fromMe: false, senderName: nil, email: "noreply@service.example")

        XCTAssertEqual(ChatTranscriptAnnouncementPolicy.arrivalAnnouncement(rows: [spoofedBank]), "New message")
        XCTAssertEqual(ChatTranscriptAnnouncementPolicy.arrivalAnnouncement(rows: [spoofedBoss]), "New message")
        XCTAssertEqual(ChatTranscriptAnnouncementPolicy.arrivalAnnouncement(rows: [nameless]), "New message")
    }

    /// Without a header name the sender's stored name is said, cleaned as a real name.
    ///
    /// Revert-check: deleting the `sanitizedRealDisplayName(row.senderInfoDisplayName, …)`
    /// fallback from `ChatTranscriptAnnouncementPolicy.senderName` fails this.
    func testArrivalAnnouncement_noHeaderName_saysTheStoredName() throws {
        let person = PersonBuilder()
            .withEmail("participant@example.com")
            .withDisplayName("Participant Person")
            .build(in: viewContext)
        let message = MessageBuilder()
            .withId("stored-name-\(UUID().uuidString)")
            .withSender(email: "participant@example.com", name: nil)
            .build(in: viewContext)
        let participant = viewContext.insertTestObject(MessageParticipant.self)
        participant.id = UUID()
        participant.participantKind = .from
        participant.message = message
        participant.person = person
        try viewContext.save()

        XCTAssertEqual(
            ChatTranscriptAnnouncementPolicy.arrivalAnnouncement(rows: [ChatMessageRowModelMapper.map(message)]),
            "New message from Participant Person"
        )
    }

    /// The user's own rows are never an arrival.
    ///
    /// Revert-check: dropping the `!$0.isFromMe` filter in
    /// `ChatTranscriptAnnouncementPolicy.arrivalAnnouncement` fails this.
    func testArrivalAnnouncement_ownRowsOnly_isNil() {
        XCTAssertNil(ChatTranscriptAnnouncementPolicy.arrivalAnnouncement(rows: [makeRow(id: "mine", fromMe: true)]))
        XCTAssertNil(ChatTranscriptAnnouncementPolicy.arrivalAnnouncement(rows: []))
    }

    // MARK: - Helpers

    private static func reply(_ suffix: String) -> ChatMessageDisplayIdentity {
        .outboundSend(optimisticMessageID: "announce-\(suffix)-\(UUID().uuidString)")
    }

    private func makeRow(
        id: String,
        fromMe: Bool,
        senderName: String? = "Someone Else",
        email: String = "sender@example.com",
        body: String = "Hello"
    ) -> ChatMessageRowModel {
        var builder = MessageBuilder()
            .withId("\(id)-\(UUID().uuidString)")
            .withSender(email: email, name: senderName)
            .withBody(body)
        if fromMe {
            builder = builder.fromMe()
        }
        return ChatMessageRowModelMapper.map(builder.build(in: viewContext))
    }
}
