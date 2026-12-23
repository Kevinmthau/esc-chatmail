import XCTest
import CoreData
import os
@testable import esc_chatmail

/// Every fixture, save, and assertion goes through the suite's `viewContext`, a
/// main-queue context from `TestCoreDataStack.makeMainQueueViewContext()`,
/// never `stack.viewContext`, which is private-queue.
/// `ChatMessageRowModelMapper.map` is `@MainActor` and fetches the
/// optimistic-send records on each message's `managedObjectContext` directly,
/// which is on-queue only for a main-queue context. See that helper for what
/// the private-queue shape races.
///
/// HONEST SCOPE: no test here can reproduce that race on demand. With
/// `-com.apple.CoreData.ConcurrencyDebug 1` the old shape traps and this shape
/// runs clean.
@MainActor
final class ChatMessageRowModelTests: XCTestCase {
    func testBatchSenderMapping_avoidsRegisteringRecipientsAndMatchesSingleRows() throws {
        stack = TestCoreDataStack(storeKind: .sqlite)
        viewContext = stack.makeMainQueueViewContext()
        var ids: [NSManagedObjectID] = []
        for index in 0..<40 {
            let message = MessageBuilder().withId("synthetic-\(index)").build(in: viewContext)
            let person = PersonBuilder().withEmail("sender\(index)@example.test").withDisplayName("Sender \(index)").build(in: viewContext)
            for recipient in 0..<21 {
                let edge = viewContext.insertTestObject(MessageParticipant.self)
                edge.id = UUID()
                edge.kind = recipient == 0 ? "from" : "cc"
                edge.message = message
                edge.person = person
            }
            try viewContext.obtainPermanentIDs(for: [message])
            ids.append(message.objectID)
        }
        try viewContext.save()
        viewContext.reset()
        viewContext.retainsRegisteredObjects = true
        let messages = try ids.map { try XCTUnwrap(viewContext.existingObject(with: $0) as? Message) }
        let batch = ChatMessageRowModelMapper.map(messages)
        let count = viewContext.registeredObjects.filter { $0 is MessageParticipant }.count
        XCTAssertEqual(count, 40)
        XCTAssertEqual(batch, messages.map { ChatMessageRowModelMapper.map($0) })
    }

    func testBatchSenderMapping_matchesSingleRowsForAmbiguousAndPendingEdges() throws {
        let messages = (0..<5).map { MessageBuilder().withId("synthetic-control-\($0)").build(in: viewContext) }
        func add(_ message: Message, _ kind: String, _ name: String?) -> MessageParticipant {
            let edge = viewContext.insertTestObject(MessageParticipant.self)
            edge.id = UUID()
            edge.kind = kind
            edge.message = message
            if let name {
                edge.person = PersonBuilder().withEmail("\(name)@example.test").withDisplayName(name).build(in: viewContext)
            }
            return edge
        }
        _ = add(messages[0], "legacy-kind", "legacy")
        _ = add(messages[1], "from", "first")
        _ = add(messages[1], "from", "second")
        _ = add(messages[2], "from", nil)
        let changed = add(messages[3], "cc", "changed")
        try viewContext.save()
        XCTAssertEqual(ChatMessageRowModelMapper.map(messages), messages.map { ChatMessageRowModelMapper.map($0) })
        changed.kind = "from"
        let inserted = add(messages[4], "from", "inserted")
        try viewContext.obtainPermanentIDs(for: [inserted])
        XCTAssertEqual(ChatMessageRowModelMapper.map(messages), messages.map { ChatMessageRowModelMapper.map($0) })
    }

    func testAttachmentIdentity_echoKeepsUniquePhotosAndSeparatesDuplicates() {
        func photo(_ name: String) -> ChatMessageAttachmentModel {
            let attachment = viewContext.insertTestObject(Attachment.self)
            return ChatMessageAttachmentModel(
                objectID: attachment.objectID, attachmentID: nil, contentId: nil,
                filename: name, mimeType: "image/jpeg", stateRaw: "uploaded",
                localURL: nil, previewURL: nil, byteSize: 100, pageCount: 0, width: 0, height: 0
            )
        }
        let first = photo("a.jpg"), second = photo("b.jpg")
        let echoFirst = photo("a.jpg"), echoSecond = photo("b.jpg")
        let message = ChatMessageDisplayIdentity.outboundSend(optimisticMessageID: "synthetic")
        let before = ChatAttachmentDisplayIdentity.identities(for: [first, second], message: message)
        let after = ChatAttachmentDisplayIdentity.identities(for: [echoSecond, echoFirst], message: message)
        XCTAssertEqual(before[first.objectID], after[echoFirst.objectID])
        XCTAssertEqual(before[second.objectID], after[echoSecond.objectID])
        let duplicate = photo("a.jpg")
        let collisions = ChatAttachmentDisplayIdentity.identities(for: [first, duplicate], message: message)
        XCTAssertNotEqual(collisions[first.objectID], collisions[duplicate.objectID])
        XCTAssertEqual(collisions[first.objectID], .attachment(first.objectID))
        let incoming = ChatAttachmentDisplayIdentity.identities(for: [first], message: .message(first.objectID))
        XCTAssertEqual(incoming[first.objectID], .attachment(first.objectID))
        let otherSend = ChatAttachmentDisplayIdentity.identities(
            for: [echoFirst], message: .outboundSend(optimisticMessageID: "other-synthetic-send")
        )
        XCTAssertNotEqual(before[first.objectID], otherSend[echoFirst.objectID])
    }

    func testMap_incomingRow_seedsHeaderNameNotAddressShapedStoredName() {
        let message = MessageBuilder().build(in: viewContext)
        message.senderEmail = "person@example.com"
        message.senderName = "Header Name"
        let person = PersonBuilder().withEmail("person@example.com").withDisplayName("person@example.com").build(in: viewContext)
        let participant = viewContext.insertTestObject(MessageParticipant.self)
        participant.id = UUID()
        participant.participantKind = .from
        participant.message = message
        participant.person = person
        XCTAssertEqual(ChatMessageRowModelMapper.map(message).prefetchedSenderName, "Header Name")
        message.senderName = nil
        XCTAssertEqual(ChatMessageRowModelMapper.map(message).prefetchedSenderName, "Unknown Sender")
        message.isFromMe = true
        XCTAssertNil(ChatMessageRowModelMapper.map(message).prefetchedSenderName)
    }

    func testMap_googleInviteStoredText_setsInviteCardFlag() {
        let message = MessageBuilder().withSubject("Invitation: Synthetic planning").withBody("""
            Invitation from Google Calendar
            Synthetic planning
            When
            Friday Apr 24, 2026 • 5:30pm – 6:30pm (Eastern Time - New York)
            Guests
            person@example.test
            """).build(in: viewContext)
        XCTAssertFalse(ChatMessageRowModelMapper.map(message).storedTextBuildsInviteCard)
        message.warmCalendarInviteDetails(isLikelyCalendarInvite: message.isLikelyCalendarInvite)
        XCTAssertTrue(ChatMessageRowModelMapper.map(message).storedTextBuildsInviteCard)
        message.bodyText = "Please see meet.google.com/abc-defg-hij"
        XCTAssertFalse(ChatMessageRowModelMapper.map(message).storedTextBuildsInviteCard)
    }

    func testMap_longLikelyInvite_coldMappingBoundsCardEligibility() {
        let lines = (0..<1000).map { "Synthetic line \($0)" }.joined(separator: "\n")
        let message = MessageBuilder().withSubject("Invitation: Synthetic planning").withBody(
            "Invitation from Google Calendar\n" + lines + "\nWhen\nFriday Apr 24, 2026 • 5:30pm – 6:30pm"
        ).build(in: viewContext)
        XCTAssertFalse(ChatMessageRowModelMapper.map(message).storedTextBuildsInviteCard)
        message.warmCalendarInviteDetails(isLikelyCalendarInvite: message.isLikelyCalendarInvite)
        XCTAssertTrue(ChatMessageRowModelMapper.map(message).storedTextBuildsInviteCard)
    }

    func testMap_receivedForwardMemoMiss_carriesNilWithoutParsing() {
        let message = MessageBuilder().withSubject("Fwd: Synthetic").withBody("""
        ---------- Forwarded message ---------
        From: Jamie <jamie@example.test>
        Subject: Synthetic

        Hello there
        """).build(in: viewContext)
        let count = OSAllocatedUnfairLock(initialState: 0)
        let observer = NotificationCenter.default.addObserver(forName: ForwardedRowSummary.didParse, object: nil, queue: nil) { _ in
            count.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        XCTAssertNil(ChatMessageRowModelMapper.map(message).forwardedRowSummary)
        XCTAssertEqual(count.withLock { $0 }, 0)
    }

    func testMap_receivedForwardMemoInvalidatesWhenAnyStoredTextChanges() {
        let message = MessageBuilder().withSubject("Fwd: Synthetic").withBody("""
        ---------- Forwarded message ---------
        From: Jamie <jamie@example.test>
        Subject: Synthetic

        Details.
        """).build(in: viewContext)
        XCTAssertNotNil(message.forwardedRowSummary(computeOnMiss: true))
        XCTAssertNotNil(ChatMessageRowModelMapper.map(message).forwardedRowSummary)
        message.chatPreviewText = "New lead"
        XCTAssertNil(ChatMessageRowModelMapper.map(message).forwardedRowSummary)
        XCTAssertEqual(message.forwardedRowSummary(computeOnMiss: true)?.leadInText, "New lead")
        message.cleanedSnippet = "changed"
        XCTAssertNil(ChatMessageRowModelMapper.map(message).forwardedRowSummary)
        _ = message.forwardedRowSummary(computeOnMiss: true)
        message.snippet = "changed"
        XCTAssertNil(ChatMessageRowModelMapper.map(message).forwardedRowSummary)
        _ = message.forwardedRowSummary(computeOnMiss: true)
        message.bodyText = "changed"
        XCTAssertNil(ChatMessageRowModelMapper.map(message).forwardedRowSummary)
    }

    func testForwardSummary_accountCloseClearsAndRejectsCacheAccess() {
        let message = MessageBuilder().withSubject("Fwd: Synthetic").withBody("""
        ---------- Forwarded message ---------
        From: Jamie <jamie@example.test>
        Subject: Private synthetic subject

        Private synthetic excerpt.
        """).build(in: viewContext)
        defer { ForwardSummaryMemo.reopenAccountWork() }
        XCTAssertNotNil(message.forwardedRowSummary(computeOnMiss: true))
        XCTAssertTrue(ForwardSummaryMemo.current.containsCachedEntry(for: message.objectID))
        ForwardSummaryMemo.closeAccountWorkAndClear()
        XCTAssertFalse(ForwardSummaryMemo.current.containsCachedEntry(for: message.objectID))
        XCTAssertNil(message.forwardedRowSummary(computeOnMiss: false))
        XCTAssertNil(message.forwardedRowSummary(computeOnMiss: true))
        ForwardSummaryMemo.reopenAccountWork()
        XCTAssertNil(message.forwardedRowSummary(computeOnMiss: false))
        XCTAssertNotNil(message.forwardedRowSummary(computeOnMiss: true))
    }

    func testOldLoaderCannotPopulateNewAccountForwardMemo() {
        let message = MessageBuilder().withSubject("Fwd: Synthetic").withBody("""
        ---------- Forwarded message ---------
        From: Jamie <jamie@example.test>
        Subject: Synthetic

        Synthetic body.
        """).build(in: viewContext)
        let request = ChatMessageRowModelMapper.map(message).makeContentRequest()
        let oldLoader = MessageBubbleLoader()
        ForwardSummaryMemo.closeAccountWorkAndClear()
        ForwardSummaryMemo.reopenAccountWork()
        defer { ForwardSummaryMemo.reopenAccountWork() }
        XCTAssertNil(oldLoader.forwardedDisplayContent(from: request))
        XCTAssertFalse(ForwardSummaryMemo.current.containsCachedEntry(for: message.objectID))
        XCTAssertEqual(MessageBubbleLoader().forwardedDisplayContent(from: request)?.subject, "Synthetic")
    }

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

    /// A just-sent row its sync echo has not replaced is flagged, so the
    /// context menu does not offer a Reply that `isValidReplyTarget` refuses.
    ///
    /// Revert-check: mapping `isAwaitingSyncEcho` to a constant false in
    /// `ChatMessageRowModelMapper.map` fails the optimistic row's assertion.
    func testMap_optimisticRowAwaitingEcho_isFlaggedAndDurableRowIsNot() throws {
        let optimisticID = UUID().uuidString
        let optimistic = MessageBuilder().withId(optimisticID).fromMe().build(in: viewContext)
        optimistic.messageId = MimeBuilder.messageId(forOptimisticMessageID: optimisticID)
        let echo = MessageBuilder().withId("gmail-echo-id").fromMe().build(in: viewContext)
        echo.messageId = MimeBuilder.messageId(forOptimisticMessageID: optimisticID)
        try viewContext.save()

        XCTAssertTrue(ChatMessageRowModelMapper.map(optimistic).isAwaitingSyncEcho)
        XCTAssertFalse(ChatMessageRowModelMapper.map(echo).isAwaitingSyncEcho)
    }

    /// Sync replaces an optimistic reply with Gmail's echo: a new `Message` with a new object ID.
    /// Both carry the deterministic RFC Message-ID, so they map to one display identity and the
    /// transcript updates the bubble in place instead of remounting it. Incoming mail never
    /// shares it, even with a Message-ID in the app's own format.
    ///
    /// Revert-check: mapping `displayIdentity` to `.message(message.objectID)` in
    /// `ChatMessageRowModelMapper.map` fails the optimistic/echo equality.
    func testMap_echoReplacingOptimisticRow_keepsDisplayIdentity() throws {
        let optimisticID = UUID().uuidString
        let rfcMessageID = MimeBuilder.messageId(forOptimisticMessageID: optimisticID)
        let optimistic = MessageBuilder().withId(optimisticID).fromMe().build(in: viewContext)
        optimistic.messageId = rfcMessageID
        let echo = MessageBuilder().withId("gmail-echo-id").fromMe().build(in: viewContext)
        echo.messageId = rfcMessageID
        let forgedIncoming = MessageBuilder().withId("incoming-id").build(in: viewContext)
        forgedIncoming.messageId = rfcMessageID
        let unrelated = MessageBuilder().withId("unrelated-id").fromMe().build(in: viewContext)
        unrelated.messageId = "<CAF+external@mail.gmail.com>"
        try viewContext.save()

        let optimisticRow = ChatMessageRowModelMapper.map(optimistic)
        let echoRow = ChatMessageRowModelMapper.map(echo)

        XCTAssertNotEqual(optimisticRow.objectID, echoRow.objectID)
        XCTAssertEqual(
            optimisticRow.displayIdentity,
            .outboundSend(optimisticMessageID: optimisticID)
        )
        XCTAssertEqual(echoRow.displayIdentity, optimisticRow.displayIdentity)
        XCTAssertEqual(echoRow.bubbleContentIdentityKey, optimisticRow.bubbleContentIdentityKey)
        XCTAssertEqual(
            ChatMessageRowModelMapper.map(forgedIncoming).displayIdentity,
            .message(forgedIncoming.objectID)
        )
        XCTAssertEqual(
            ChatMessageRowModelMapper.map(unrelated).displayIdentity,
            .message(unrelated.objectID)
        )
    }

    func testMap_attachmentDimensionsChangeReloadsBubbleContent() async throws {
        let message = MessageBuilder().withId(UUID().uuidString).withAttachments().build(in: viewContext)
        let attachment = viewContext.insertTestObject(Attachment.self)
        attachment.id = UUID().uuidString
        attachment.contentId = "image001"
        attachment.filename = "image001.png"
        attachment.mimeType = "image/png"
        attachment.stateRaw = Attachment.State.downloaded.rawValue
        attachment.message = message
        try viewContext.obtainPermanentIDs(for: [message, attachment])

        let loader = AttachmentRefreshBubbleLoader()
        let viewModel = MessageBubbleViewModel(loader: loader)
        func loadContext() -> MessageBubbleLoadContext {
            let row = ChatMessageRowModelMapper.map(message)
            return MessageBubbleLoadContext(
                messageID: row.id,
                contentSignature: row.loadSignatureComponents.signature(
                    sourceRevision: 0, contactRefreshToken: 0
                ),
                prefetchedSenderName: nil, senderRequest: nil,
                contentRequest: row.makeContentRequest()
            )
        }
        await viewModel.loadIfNeeded(using: loadContext())
        await viewModel.loadIfNeeded(using: loadContext())
        let initialLoads = await loader.loadCount
        XCTAssertEqual(initialLoads, 1)

        attachment.width = 160
        attachment.height = 40
        // Revert-check: omitting attachment metadata from the mapper's load
        // signature leaves the view model's signature unchanged and skips load 2.
        await viewModel.loadIfNeeded(using: loadContext())
        let refreshedLoads = await loader.loadCount
        XCTAssertEqual(refreshedLoads, 2)
    }

    func testMap_usesParticipantFallbacksAndAttachmentSnapshots() throws {
        let conversation = ConversationBuilder()
            .visible()
            .recentlyActive()
            .build(in: viewContext)
        let sender = PersonBuilder()
            .withEmail("participant@example.com")
            .withDisplayName("Participant Person")
            .withAvatarURL("file:///avatar.png")
            .build(in: viewContext)
        let message = MessageBuilder()
            .withId("row-model-participant-fallback")
            .withSender(email: "", name: "Header Sender")
            .withSubject("Subject")
            .withSnippet("Snippet")
            .withAttachments()
            .inConversation(conversation)
            .build(in: viewContext)
        message.cleanedSnippet = "Cleaned Snippet"
        message.chatPreviewText = "Chat preview\n\nText"

        let participant = viewContext.insertTestObject(MessageParticipant.self)
        participant.id = UUID()
        participant.participantKind = .from
        participant.message = message
        participant.person = sender

        let attachment = viewContext.insertTestObject(Attachment.self)
        attachment.id = "attachment-1"
        attachment.contentId = "cid-attachment-1"
        attachment.filename = "photo.png"
        attachment.mimeType = "image/png"
        attachment.stateRaw = Attachment.State.downloaded.rawValue
        attachment.localURL = "Attachments/photo.png"
        attachment.previewURL = "Previews/photo.png"
        attachment.byteSize = 1_024
        attachment.width = 200
        attachment.height = 180
        attachment.message = message

        try viewContext.obtainPermanentIDs(for: [message, participant, attachment])
        try viewContext.save()

        let row = ChatMessageRowModelMapper.map(message)

        XCTAssertEqual(row.id, "row-model-participant-fallback")
        XCTAssertEqual(row.messageObjectID, message.objectID)
        XCTAssertEqual(row.conversationObjectID, conversation.objectID)
        XCTAssertNil(row.senderEmail)
        XCTAssertEqual(row.effectiveSenderEmail, "participant@example.com")
        XCTAssertEqual(row.senderGroupingKeyInput, "participant@example.com")
        XCTAssertEqual(row.senderInfoEmail, "participant@example.com")
        XCTAssertEqual(row.senderInfoDisplayName, "Participant Person")
        XCTAssertEqual(row.fallbackPreviewText, "Cleaned Snippet")
        XCTAssertEqual(row.chatPreviewText, "Chat preview\n\nText")
        XCTAssertEqual(row.attachments.count, 1)
        XCTAssertEqual(row.attachments.first?.objectID, attachment.objectID)
        XCTAssertEqual(row.attachments.first?.previewURL, "Previews/photo.png")
        let contentRequest = row.makeContentRequest()
        XCTAssertEqual(contentRequest.chatPreviewText, "Chat preview\n\nText")
        XCTAssertEqual(contentRequest.attachmentSnapshots.count, 1)
    }

    func testMap_suppressesQuoteOnlyFallbackForOutgoingAttachmentOnlyMessage() throws {
        let quoteOnlySnippet = "On Aug 24, 2026 at 5:47 PM, Kelsey Conroy wrote: Yes, I can&#39;t view the PDF though."
        let message = MessageBuilder()
            .withId("row-model-attachment-only-reply")
            .withSnippet(quoteOnlySnippet)
            .withAttachments()
            .fromMe()
            .build(in: viewContext)
        message.cleanedSnippet = quoteOnlySnippet

        let row = ChatMessageRowModelMapper.map(message)

        XCTAssertNil(row.chatPreviewText)
        XCTAssertNil(row.fallbackPreviewText)
    }

    func testMap_preservesAuthoredFallbackForOutgoingMessageWithAttachments() throws {
        let message = MessageBuilder()
            .withId("row-model-attachment-reply-with-text")
            .withSnippet("Here are the two PDFs.")
            .withAttachments()
            .fromMe()
            .build(in: viewContext)
        message.cleanedSnippet = "Here are the two PDFs."

        let row = ChatMessageRowModelMapper.map(message)

        XCTAssertEqual(row.fallbackPreviewText, "Here are the two PDFs.")
    }

    // MARK: - Calendar invite note

    /// An incoming calendar invite with a note from its sender carries the note, so its bubble
    /// mounts with the note's text bubble above the card. The user's own invite and a forward
    /// carry none (the routing never cards an own row, and a forward has its own card), and
    /// neither does a row that is no invite, whatever its body says.
    ///
    /// Revert-check: mapping `calendarInviteNote: nil` in `ChatMessageRowModelMapper.map` fails
    /// the incoming row's note assertion; dropping the `isFromMe` or `isForwardedEmail` guard in
    /// `Message.calendarInviteNote(isLikelyCalendarInvite:)` fails the own or the forwarded row's.
    ///
    /// HONEST SCOPE: the row that is no invite (its body has a line that opens an event block,
    /// so the extractor alone would find a note) gets none whether or not
    /// `Message.calendarInviteNote(isLikelyCalendarInvite:)` asks the flag. The flag gates the
    /// cost: nearly every row is no invite, and it keeps them from hashing their bodies again.
    /// The card check (`CalendarInviteNoteExtractor.noteBesideInviteCard`) refuses such a row
    /// too, and is pinned in `CalendarInviteNoteExtractorTests`.
    func testMap_incomingCalendarInviteWithNote_carriesTheNote() throws {
        let body = """
        Please read the memo before we meet.

        Join with Google Meet
        https://meet.google.com/abc-defg-hij
        Board sync
        Monday May 5, 2026 ⋅ 9:00am – 9:30am (Eastern Time - New York)
        """
        let incoming = MessageBuilder()
            .withId("row-model-invite-note-\(UUID().uuidString)")
            .withSubject("Board sync")
            .withBody(body)
            .withSnippet("Please read the memo before we meet.")
            .build(in: viewContext)
        let own = MessageBuilder()
            .withId("row-model-invite-note-own-\(UUID().uuidString)")
            .withSubject("Board sync")
            .withBody(body)
            .fromMe()
            .build(in: viewContext)
        let forwarded = MessageBuilder()
            .withId("row-model-invite-note-forwarded-\(UUID().uuidString)")
            .withSubject("Fwd: Board sync")
            .withBody(body)
            .build(in: viewContext)
        let notAnInvite = MessageBuilder()
            .withId("row-model-invite-note-plain-\(UUID().uuidString)")
            .withSubject("Lunch")
            .withBody("Lunch tomorrow?\n\nJoin with Google Meet")
            .build(in: viewContext)
        try viewContext.obtainPermanentIDs(for: [incoming, own, forwarded, notAnInvite])
        try viewContext.save()

        let incomingRow = ChatMessageRowModelMapper.map(incoming)
        XCTAssertTrue(incomingRow.isLikelyCalendarInvite)
        XCTAssertEqual(incomingRow.calendarInviteNote, "Please read the memo before we meet.")
        XCTAssertNil(ChatMessageRowModelMapper.map(own).calendarInviteNote)
        XCTAssertNil(ChatMessageRowModelMapper.map(forwarded).calendarInviteNote)
        let notAnInviteRow = ChatMessageRowModelMapper.map(notAnInvite)
        XCTAssertFalse(notAnInviteRow.isLikelyCalendarInvite)
        XCTAssertNil(notAnInviteRow.calendarInviteNote)
    }

    // MARK: - Stored shared-document links

    /// A row whose stored fields decide its shared-document links carries them, so its bubble
    /// mounts with the links' URLs stripped and their cards shown instead of rendering the raw
    /// URL until the load publishes. Own rows and incoming rows alike; the link may sit in any
    /// of the three fields the load searches.
    ///
    /// Revert-check: mapping `storedSharedDocumentLinks: []` in `ChatMessageRowModelMapper.map`
    /// fails every assertion but the last; returning `[]` from
    /// `Message.storedSharedDocumentLinks` does the same.
    func testMap_storedPreviewRow_carriesTheSharedDocumentLinksItsLoadPublishes() throws {
        let incoming = MessageBuilder()
            .withId("row-model-links-incoming-\(UUID().uuidString)")
            .withSubject("Re: Plan")
            .withBody("See the plan\n\nhttps://docs.google.com/spreadsheets/d/rowsheet1/edit")
            .withSnippet("See the plan")
            .build(in: viewContext)
        incoming.chatPreviewText = "See the plan https://docs.google.com/document/d/rowdoc1/edit"
        let own = MessageBuilder()
            .withId("row-model-links-own-\(UUID().uuidString)")
            .withSubject("Re: Plan")
            .withBody("Sharing the deck")
            .withSnippet("Sharing the deck https://DOCS.GOOGLE.COM/presentation/d/rowdeck1/edit")
            .fromMe()
            .build(in: viewContext)
        own.chatPreviewText = "Sharing the deck"
        let plain = MessageBuilder()
            .withId("row-model-links-plain-\(UUID().uuidString)")
            .build(in: viewContext)
        plain.chatPreviewText = "Lunch tomorrow?"
        try viewContext.obtainPermanentIDs(for: [incoming, own, plain])
        try viewContext.save()

        let incomingRow = ChatMessageRowModelMapper.map(incoming)
        let ownRow = ChatMessageRowModelMapper.map(own)

        XCTAssertEqual(
            incomingRow.storedSharedDocumentLinks.map(\.id),
            ["googleDoc|rowdoc1", "googleSheet|rowsheet1"]
        )
        XCTAssertEqual(
            incomingRow.storedSharedDocumentLinks.first?.url.absoluteString,
            "https://docs.google.com/document/d/rowdoc1/edit"
        )
        XCTAssertEqual(ownRow.storedSharedDocumentLinks.map(\.id), ["googleSlides|rowdeck1"])
        XCTAssertEqual(
            incomingRow.storedSharedDocumentLinks,
            SharedDocumentLinkExtractor.storedRowLinks(
                chatPreviewText: incomingRow.chatPreviewText,
                bodyText: incomingRow.bodyText,
                snippet: incomingRow.snippet,
                isForwardedEmail: incomingRow.isForwardedEmail
            )
        )
        XCTAssertTrue(ChatMessageRowModelMapper.map(plain).storedSharedDocumentLinks.isEmpty)
    }

    /// A forward, and a row with no stored preview, carry no links whatever their stored text
    /// holds: their loads search other text (`SharedDocumentLinkExtractor.storedRowMayCarryLinks`),
    /// so links computed from stored fields would not be the load's.
    ///
    /// Revert-check: `Message.storedSharedDocumentLinks` calling
    /// `SharedDocumentLinkExtractor.bubbleLinks` without the `storedRowMayCarryLinks` guard
    /// fails both assertions.
    func testMap_forwardedOrBlankPreviewRow_carriesNoSharedDocumentLinks() throws {
        let linkText = "Plan: https://docs.google.com/document/d/rowdoc2/edit"
        let forwarded = MessageBuilder()
            .withId("row-model-links-forwarded-\(UUID().uuidString)")
            .withSubject("Fwd: Plan")
            .withBody(linkText)
            .withSnippet(linkText)
            .build(in: viewContext)
        forwarded.chatPreviewText = linkText
        let blankPreview = MessageBuilder()
            .withId("row-model-links-blank-\(UUID().uuidString)")
            .withSubject("Re: Plan")
            .withBody(linkText)
            .withSnippet(linkText)
            .build(in: viewContext)
        blankPreview.chatPreviewText = " \n "
        try viewContext.obtainPermanentIDs(for: [forwarded, blankPreview])
        try viewContext.save()

        XCTAssertTrue(ChatMessageRowModelMapper.map(forwarded).storedSharedDocumentLinks.isEmpty)
        XCTAssertTrue(ChatMessageRowModelMapper.map(blankPreview).storedSharedDocumentLinks.isEmpty)
    }

    /// The links are memoized per message (`Message.storedSharedDocumentLinks`), and a re-map
    /// after any of their inputs changed must not serve the earlier answer: the bubble would
    /// strip a URL its text no longer holds, or keep a card for a link that is gone, until its
    /// load published.
    ///
    /// Revert-check: each step changes one input. Dropping `hasher.combine(chatPreviewText)`,
    /// `hasher.combine(bodyText)` or `hasher.combine(snippet)` from the fingerprint in
    /// `Message.storedSharedDocumentLinks` fails the step that changes that field, and moving
    /// the `storedRowMayCarryLinks` guard behind the memo lookup fails the forwarded step.
    ///
    /// HONEST SCOPE: pins that the memo is never stale, not that it saves anything. Nothing
    /// here can observe that a re-map with unchanged inputs skipped the data-detector pass;
    /// with the memo removed every assertion still passes.
    func testMap_storedSharedDocumentLinks_followEveryInputChangeOnTheSameMessage() throws {
        let message = MessageBuilder()
            .withId("row-model-links-memo-\(UUID().uuidString)")
            .withSubject("Re: Plan")
            .withBody("Plain body")
            .withSnippet("Plain snippet")
            .build(in: viewContext)
        message.chatPreviewText = "First https://docs.google.com/document/d/memo1/edit"
        try viewContext.obtainPermanentIDs(for: [message])
        try viewContext.save()
        func mappedLinkIDs() -> [String] {
            ChatMessageRowModelMapper.map(message).storedSharedDocumentLinks.map(\.id)
        }

        XCTAssertEqual(mappedLinkIDs(), ["googleDoc|memo1"])
        XCTAssertEqual(mappedLinkIDs(), ["googleDoc|memo1"], "A re-map with unchanged inputs")

        message.chatPreviewText = "Second https://docs.google.com/document/d/memo2/edit"
        XCTAssertEqual(mappedLinkIDs(), ["googleDoc|memo2"])

        message.bodyText = "Body https://docs.google.com/spreadsheets/d/memo3/edit"
        XCTAssertEqual(mappedLinkIDs(), ["googleDoc|memo2", "googleSheet|memo3"])

        message.snippet = "Snippet https://docs.google.com/presentation/d/memo4/edit"
        XCTAssertEqual(mappedLinkIDs(), ["googleDoc|memo2", "googleSheet|memo3", "googleSlides|memo4"])

        message.subject = "Fwd: Plan"
        XCTAssertEqual(mappedLinkIDs(), [], "A forward's stored fields do not decide its links")

        message.subject = "Re: Plan"
        message.chatPreviewText = "No link any more"
        message.bodyText = "Plain body"
        message.snippet = "Plain snippet"
        XCTAssertEqual(mappedLinkIDs(), [])
    }

    func testTranscriptFingerprintsPreserveFieldBoundariesAndExactScalars() {
        func fingerprint(_ strings: String?...) -> Int {
            var hasher = Hasher()
            for text in strings { hasher.combineTranscriptText(text) }
            return hasher.finalize()
        }

        XCTAssertNotEqual(fingerprint("ab", "c"), fingerprint("a", "bc"))
        XCTAssertNotEqual(fingerprint(nil, ""), fingerprint("", nil))
        func signature(_ body: String?) -> MessageBubbleLoadSignatureComponents {
            .init(bodyStorageURI: nil, bodyText: body, cleanedSnippet: nil, snippet: nil, hasHTMLSource: false)
        }
        let prefix = String(repeating: "a", count: 1023) + "📨\0"
        let native = prefix + "é"
        let bridged = NSString(string: native) as String
        XCTAssertEqual(signature(native), signature(bridged))
        XCTAssertNotEqual(signature(nil), signature(""))
        XCTAssertNotEqual(signature(native), signature(prefix + "e\u{301}"))
        XCTAssertNotEqual(signature(native), signature(prefix + "x"))
    }

    #if DEBUG
    /// Revert-check: dropping the memo hit re-parses the body on the second
    /// map. Omitting the body from its key leaves the replacement subject stale.
    func testMap_reusesOwnForwardParseUntilBodyChanges() throws {
        let body = """
        ---------- Forwarded message ---------
        From: Jamie <jamie@example.test>
        Subject: First

        Body.
        """
        let message = MessageBuilder().fromMe().withSubject("Fwd: Update")
            .withBody(body).build(in: viewContext)
        try viewContext.save()
        let parses = expectation(description: "one parse per distinct body")
        parses.expectedFulfillmentCount = 2
        parses.assertForOverFulfill = true
        let token = NotificationCenter.default.addObserver(
            forName: ForwardedRowSummary.didParse, object: message.objectID, queue: nil
        ) { _ in parses.fulfill() }
        defer { NotificationCenter.default.removeObserver(token) }

        let first = ChatMessageRowModelMapper.map(message).outgoingForwardedDisplayContent
        XCTAssertEqual(first?.subject, "First")
        XCTAssertEqual(ChatMessageRowModelMapper.map(message).outgoingForwardedDisplayContent, first)
        message.bodyText = body.replacingOccurrences(of: "First", with: "Second")
        XCTAssertEqual(ChatMessageRowModelMapper.map(message).outgoingForwardedDisplayContent?.subject, "Second")
        wait(for: [parses], timeout: 1)
    }

    func testForwardDateMemoReparsesForEnvironmentChanges() throws {
        let message = MessageBuilder().fromMe().withSubject("Fwd: Plan")
            .withBody("---------- Forwarded message ---------\nFrom: J <j@example.test>\nDate: Tue, Jun 16, 2026 22:15:00 GMT\nSubject: Plan").build(in: viewContext)
        try viewContext.save()
        let counts = OSAllocatedUnfairLock(initialState: 0)
        let token = NotificationCenter.default.addObserver(forName: ForwardedRowSummary.didParse, object: message.objectID, queue: nil) { _ in counts.withLock { $0 += 1 } }
        defer { NotificationCenter.default.removeObserver(token) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 31, hour: 12)))
        let environment = OSAllocatedUnfairLock(initialState: ForwardDateDetectionEnvironment(calendar: calendar, locale: Locale(identifier: "en_US"), now: now))
        let memo = ForwardSummaryMemo(environmentProvider: { environment.withLock { $0 } })
        func read(_ calendar: Calendar, _ now: Date, _ locale: String) -> String? {
            let next = ForwardDateDetectionEnvironment(calendar: calendar, locale: Locale(identifier: locale), now: now)
            environment.withLock { $0 = next }
            return ChatMessageRowModelMapper.map(message, forwardMemo: memo).forwardedRowSummary?.timestampText
        }
        let first = try XCTUnwrap(read(calendar, now, "en_US"))
        XCTAssertEqual(read(calendar, now.addingTimeInterval(3600), "en_US"), first)
        let next = try XCTUnwrap(read(calendar, now.addingTimeInterval(86400), "en_US"))
        XCTAssertNotEqual(first, next)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 3 * 3600))
        let shifted = try XCTUnwrap(read(calendar, now.addingTimeInterval(86400), "en_US"))
        XCTAssertNotEqual(next, shifted)
        let french = try XCTUnwrap(read(calendar, now.addingTimeInterval(86400), "fr_FR"))
        XCTAssertNotEqual(shifted, french)
        var buddhist = Calendar(identifier: .buddhist)
        buddhist.timeZone = calendar.timeZone
        _ = read(buddhist, now.addingTimeInterval(86400), "fr_FR")
        XCTAssertEqual(counts.withLock { $0 }, 5)
    }
    #endif

    func testCachedForwardTimestampFollowsYearLocaleTimeZoneAndHourPreference() throws {
        let message = MessageBuilder().fromMe().withSubject("Fwd: Schedule").withBody("""
        ---------- Forwarded message ---------
        From: Jamie <jamie@example.test>
        Date: Tue, Jun 16, 2026 22:15:00 GMT
        Subject: Meeting

        Join us.
        """).build(in: viewContext)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 31, hour: 12)))
        let environment = OSAllocatedUnfairLock(initialState: ForwardDateDetectionEnvironment(calendar: calendar, locale: Locale(identifier: "en_US"), now: now))
        let memo = ForwardSummaryMemo(environmentProvider: { environment.withLock { $0 } })
        let parses = OSAllocatedUnfairLock(initialState: 0)
        let observer = NotificationCenter.default.addObserver(forName: ForwardedRowSummary.didParse, object: message.objectID, queue: nil) { _ in parses.withLock { $0 += 1 } }
        defer { NotificationCenter.default.removeObserver(observer) }
        func timestamp() throws -> String {
            try XCTUnwrap(ChatMessageRowModelMapper.map(message, forwardMemo: memo).forwardedRowSummary?.timestampText)
        }
        let first = try timestamp()
        XCTAssertEqual(try timestamp(), first)
        let yearEnvironment = ForwardDateDetectionEnvironment(calendar: calendar, locale: Locale(identifier: "en_US"), now: now.addingTimeInterval(86400))
        environment.withLock { $0 = yearEnvironment }
        let nextYear = try timestamp()
        XCTAssertNotEqual(first, nextYear)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 3 * 3600))
        let shiftedEnvironment = ForwardDateDetectionEnvironment(calendar: calendar, locale: Locale(identifier: "en_US"), now: now.addingTimeInterval(86400))
        environment.withLock { $0 = shiftedEnvironment }
        let shifted = try timestamp()
        XCTAssertNotEqual(nextYear, shifted)
        let frenchEnvironment = ForwardDateDetectionEnvironment(calendar: calendar, locale: Locale(identifier: "fr_FR"), now: now.addingTimeInterval(86400))
        environment.withLock { $0 = frenchEnvironment }
        let french = try timestamp()
        XCTAssertNotEqual(shifted, french)
        let hourEnvironment = ForwardDateDetectionEnvironment(calendar: calendar, locale: Locale(identifier: "en_US"), now: now.addingTimeInterval(86400), hourCycle: .zeroToTwentyThree)
        environment.withLock { $0 = hourEnvironment }
        let twentyFourHour = try timestamp()
        XCTAssertNotEqual(shifted, twentyFourHour)
        XCTAssertEqual(parses.withLock { $0 }, 5)
    }

    func testMap_preservesOutgoingForwardedAffordances() throws {
        let conversation = ConversationBuilder()
            .visible()
            .recentlyActive()
            .build(in: viewContext)
        let message = MessageBuilder()
            .withId("row-model-forwarded")
            .withSender(email: "me@example.com", name: "Me")
            .withSubject("Fwd: Spring plans")
            .withSnippet("FYI ---------- Forwarded message --------- From: Jane Example")
            .withBody(
                """
                FYI

                ---------- Forwarded message ---------
                From: Jane Example <jane@example.com>
                Date: Mon, Feb 16, 2026 at 5:56 PM
                Subject: Spring plans
                To: me@example.com

                Looking forward to seeing you there.
                """
            )
            .withAttachments()
            .fromMe()
            .inConversation(conversation)
            .build(in: viewContext)

        let failedAttachment = viewContext.insertTestObject(Attachment.self)
        failedAttachment.id = "local_failed_attachment"
        failedAttachment.filename = "agenda.pdf"
        failedAttachment.mimeType = "application/pdf"
        failedAttachment.stateRaw = Attachment.State.failed.rawValue
        failedAttachment.message = message

        try viewContext.obtainPermanentIDs(for: [message, failedAttachment])
        try viewContext.save()

        let row = ChatMessageRowModelMapper.map(message)

        XCTAssertTrue(row.isFromMe)
        XCTAssertTrue(row.isForwardedEmail)
        XCTAssertEqual(row.forwardedDisplaySubject, "Spring plans")
        XCTAssertEqual(row.outgoingForwardedDisplayContent?.subject, "Spring plans")
        XCTAssertEqual(
            row.outgoingForwardedDisplayContent?.previewSnippet,
            "Looking forward to seeing you there."
        )
        XCTAssertTrue(row.hasFailedLocalAttachmentUploads)
        XCTAssertFalse(row.isSendingLocalAttachments)
        XCTAssertNil(row.makeSenderRequest())
    }

    func testMap_buildsSenderRequestFromHeaderWhenFromParticipantIsMissing() throws {
        let message = MessageBuilder()
            .withId("row-model-header-sender")
            .withSender(email: "sender@example.com", name: "Header Sender")
            .build(in: viewContext)
        try viewContext.obtainPermanentIDs(for: [message])
        try viewContext.save()

        let row = ChatMessageRowModelMapper.map(message)
        let request = try XCTUnwrap(row.makeSenderRequest())

        XCTAssertEqual(request.email, "sender@example.com")
        XCTAssertEqual(request.headerDisplayName, "Header Sender")
        XCTAssertNil(request.personDisplayName)
    }

    func testMap_surfacesDurableOutboundDeliveryStates() throws {
        let optimisticID = UUID().uuidString
        let conversation = ConversationBuilder()
            .visible()
            .recentlyActive()
            .build(in: viewContext)
        let message = MessageBuilder()
            .withId(optimisticID)
            .withBody("Preserved user-authored text")
            .fromMe()
            .inConversation(conversation)
            .build(in: viewContext)
        message.messageId = MimeBuilder.messageId(
            forOptimisticMessageID: optimisticID
        )
        let record = viewContext.insertTestObject(OutboundSendMutationRecord.self)
        record.id = optimisticID
        record.createdAt = Date()
        try viewContext.save()

        XCTAssertEqual(
            ChatMessageRowModelMapper.map(message).outboundSendDeliveryState,
            .sending
        )

        record.remoteCommittedMessageId = OutboundSendRemoteState.inFlightMessageID
        try viewContext.save()
        XCTAssertEqual(
            ChatMessageRowModelMapper.map(message).outboundSendDeliveryState,
            .sending
        )

        record.remoteCommittedMessageId = OutboundSendRemoteState.notSentMessageID
        try viewContext.save()
        XCTAssertEqual(
            ChatMessageRowModelMapper.map(message).outboundSendDeliveryState,
            .notSent
        )

        record.remoteCommittedMessageId = OutboundSendRemoteState.ambiguousMessageID
        try viewContext.save()
        XCTAssertEqual(
            ChatMessageRowModelMapper.map(message).outboundSendDeliveryState,
            .deliveryUnknown
        )
    }

    func testMapMessages_batchFetchesOutboundDeliveryStateOnceForMultipleRows() throws {
        let conversation = ConversationBuilder()
            .visible()
            .recentlyActive()
            .build(in: viewContext)
        let stateMarkers: [String?] = [
            nil,
            OutboundSendRemoteState.notSentMessageID,
            OutboundSendRemoteState.ambiguousMessageID
        ]
        var messages: [Message] = []
        var optimisticIDs = Set<String>()

        for marker in stateMarkers {
            let optimisticID = UUID().uuidString
            optimisticIDs.insert(optimisticID)
            let message = MessageBuilder()
                .withId(optimisticID)
                .withBody("Preserved body \(optimisticID)")
                .fromMe()
                .inConversation(conversation)
                .build(in: viewContext)
            message.messageId = MimeBuilder.messageId(
                forOptimisticMessageID: optimisticID
            )
            let record = viewContext.insertTestObject(OutboundSendMutationRecord.self)
            record.id = optimisticID
            record.createdAt = Date()
            record.remoteCommittedMessageId = marker
            messages.append(message)
        }

        let ordinaryMessage = MessageBuilder()
            .withId("gmail-ordinary-sent-row")
            .fromMe()
            .inConversation(conversation)
            .build(in: viewContext)
        ordinaryMessage.messageId = "<ordinary@example.com>"
        messages.append(ordinaryMessage)
        try viewContext.save()

        var fetchCount = 0
        var requestedIDs = Set<String>()
        let rows = ChatMessageRowModelMapper.map(
            messages,
            fetchOutboundSendMutationRecords: { context, ids in
                fetchCount += 1
                requestedIDs.formUnion(ids)
                let request = OutboundSendMutationRecord.fetchRequest()
                request.predicate = NSPredicate(format: "id IN %@", Array(ids))
                request.includesPendingChanges = true
                return try context.fetch(request)
            }
        )

        XCTAssertEqual(fetchCount, 1)
        XCTAssertEqual(requestedIDs, optimisticIDs)
        XCTAssertEqual(
            rows.map(\.outboundSendDeliveryState),
            [.sending, .notSent, .deliveryUnknown, .none]
        )
    }

    func testMessageSendStatusPresentation_pinsLabelsAndPrioritizesDurableState() {
        XCTAssertEqual(
            MessageSendStatusPresentation.resolve(
                deliveryState: .sending,
                isSendingLocalAttachments: false,
                hasFailedLocalAttachmentUploads: false
            ),
            .sending
        )

        let notSent = MessageSendStatusPresentation.resolve(
            deliveryState: .notSent,
            isSendingLocalAttachments: true,
            hasFailedLocalAttachmentUploads: true
        )
        XCTAssertEqual(notSent, .notSent)
        XCTAssertEqual(notSent.label, "Not sent")

        let deliveryUnknown = MessageSendStatusPresentation.resolve(
            deliveryState: .deliveryUnknown,
            isSendingLocalAttachments: true,
            hasFailedLocalAttachmentUploads: false
        )
        XCTAssertEqual(deliveryUnknown, .deliveryUnknown)
        XCTAssertEqual(deliveryUnknown.label, "Delivery unknown")

        XCTAssertEqual(
            MessageSendStatusPresentation.resolve(
                deliveryState: .none,
                isSendingLocalAttachments: false,
                hasFailedLocalAttachmentUploads: true
            ).label,
            "Send failed"
        )
    }

    /// From the durable send record to the caption under the newest row: "Sent" appears only once
    /// Gmail accepted the reply (record carries Gmail's thread ID) or for a row sync brought from
    /// Gmail, and never for an in-flight, ambiguous, or definitely-unsent record.
    ///
    /// Revert-check: in `MessageSendStatusLinePolicy.line`, returning `.sent` for every own newest
    /// row regardless of presentation fails the in-flight, ambiguous, and not-sent assertions.
    func testMapThenStatusLine_newestOwnRow_showsSentOnlyOnceGmailAccepted() throws {
        let conversation = ConversationBuilder().visible().recentlyActive().build(in: viewContext)
        func optimisticRow(messageID: String?, threadID: String?) -> Message {
            let optimisticID = UUID().uuidString
            let message = MessageBuilder()
                .withId(optimisticID)
                .withBody("Reply \(optimisticID)")
                .fromMe()
                .inConversation(conversation)
                .build(in: viewContext)
            message.messageId = MimeBuilder.messageId(forOptimisticMessageID: optimisticID)
            let record = viewContext.insertTestObject(OutboundSendMutationRecord.self)
            record.id = optimisticID
            record.createdAt = Date()
            record.remoteCommittedMessageId = messageID
            record.remoteCommittedThreadId = threadID
            return message
        }
        let preAdmission = optimisticRow(messageID: nil, threadID: nil)
        let inFlight = optimisticRow(messageID: OutboundSendRemoteState.inFlightMessageID, threadID: nil)
        let ambiguous = optimisticRow(messageID: OutboundSendRemoteState.ambiguousMessageID, threadID: nil)
        let notSent = optimisticRow(messageID: OutboundSendRemoteState.notSentMessageID, threadID: nil)
        let accepted = optimisticRow(messageID: "gmail-message-id", threadID: "gmail-thread-id")
        let synced = MessageBuilder()
            .withId("gmail-synced-sent-row")
            .fromMe()
            .inConversation(conversation)
            .build(in: viewContext)
        synced.messageId = "<synced@example.com>"
        try viewContext.save()

        func newestLine(_ message: Message, isSendingRevealDue: Bool) -> MessageSendStatusLinePolicy.Line? {
            let row = ChatMessageRowModelMapper.map(message)
            return MessageSendStatusLinePolicy.line(
                presentation: MessageSendStatusPresentation.resolve(
                    deliveryState: row.outboundSendDeliveryState,
                    isSendingLocalAttachments: row.isSendingLocalAttachments,
                    hasFailedLocalAttachmentUploads: row.hasFailedLocalAttachmentUploads
                ),
                isSendingRevealDue: isSendingRevealDue,
                isFromMe: row.isFromMe,
                isConfirmedInGmail: row.isConfirmedInGmail,
                isNewestInTranscript: true
            )
        }

        for isSendingRevealDue in [false, true] {
            let pendingLine: MessageSendStatusLinePolicy.Line? = isSendingRevealDue ? .sending : nil
            XCTAssertEqual(newestLine(preAdmission, isSendingRevealDue: isSendingRevealDue), pendingLine)
            XCTAssertEqual(newestLine(inFlight, isSendingRevealDue: isSendingRevealDue), pendingLine)
            XCTAssertEqual(newestLine(ambiguous, isSendingRevealDue: isSendingRevealDue), .deliveryUnknown)
            XCTAssertEqual(newestLine(notSent, isSendingRevealDue: isSendingRevealDue), .notSent)
            XCTAssertEqual(newestLine(accepted, isSendingRevealDue: isSendingRevealDue), .sent)
            XCTAssertEqual(newestLine(synced, isSendingRevealDue: isSendingRevealDue), .sent)
        }
    }

    /// A transient fetch failure while mapping must not turn an optimistic row into a "Sent"
    /// receipt. The mapper logs and falls back to `.none` (it cannot know the record's real
    /// marker, here the ambiguous one), so the row carries no Gmail evidence and the newest-row
    /// caption stays empty, as it did before receipts existed. A synced row in the same batch
    /// keeps its evidence: it does not depend on the record fetch.
    ///
    /// Revert-check: in `ChatMessageRowModelMapper.map(_:fetchOutboundSendMutationRecords:)`,
    /// confirming every row that resolves to `.none` (instead of only rows whose fetched record
    /// resolved to `.none`) fails the optimistic row's assertions.
    func testMapMessages_recordFetchFails_optimisticRowNeverReadsSent() throws {
        struct FetchFailure: Error {}
        let conversation = ConversationBuilder().visible().recentlyActive().build(in: viewContext)
        let optimisticID = UUID().uuidString
        let optimistic = MessageBuilder()
            .withId(optimisticID)
            .withBody("Reply \(optimisticID)")
            .fromMe()
            .inConversation(conversation)
            .build(in: viewContext)
        optimistic.messageId = MimeBuilder.messageId(forOptimisticMessageID: optimisticID)
        let record = viewContext.insertTestObject(OutboundSendMutationRecord.self)
        record.id = optimisticID
        record.createdAt = Date()
        record.remoteCommittedMessageId = OutboundSendRemoteState.ambiguousMessageID
        let synced = MessageBuilder()
            .withId("gmail-synced-row-\(UUID().uuidString)")
            .fromMe()
            .inConversation(conversation)
            .build(in: viewContext)
        synced.messageId = "<synced-\(UUID().uuidString)@example.com>"
        try viewContext.save()

        let rows = ChatMessageRowModelMapper.map(
            [synced, optimistic],
            fetchOutboundSendMutationRecords: { _, _ in throw FetchFailure() }
        )
        let optimisticRow = try XCTUnwrap(rows.last)

        // The fallback the receipt must not trust.
        XCTAssertEqual(optimisticRow.outboundSendDeliveryState, .none)
        XCTAssertFalse(optimisticRow.isConfirmedInGmail)
        XCTAssertNil(MessageSendStatusLinePolicy.line(
            presentation: .none,
            isSendingRevealDue: true,
            isFromMe: optimisticRow.isFromMe,
            isConfirmedInGmail: optimisticRow.isConfirmedInGmail,
            isNewestInTranscript: true
        ))
        XCTAssertTrue(try XCTUnwrap(rows.first).isConfirmedInGmail)
    }

    /// An optimistic row with no record (the lookup found nothing) is equally unproven. The
    /// single-row path resolves through the batch path, so it fails closed the same way.
    ///
    /// Revert-check: treating an optimistic row with no fetched record as confirmed in
    /// `ChatMessageRowModelMapper.map(_:fetchOutboundSendMutationRecords:)` fails the first
    /// assertion; the committed-record assertion pins that real evidence still confirms.
    func testMap_optimisticRowEvidence_requiresRecordWithGmailCommittedIDs() throws {
        let optimisticID = UUID().uuidString
        let optimistic = MessageBuilder().withId(optimisticID).fromMe().build(in: viewContext)
        optimistic.messageId = MimeBuilder.messageId(forOptimisticMessageID: optimisticID)
        try viewContext.save()

        XCTAssertFalse(ChatMessageRowModelMapper.map(optimistic).isConfirmedInGmail)

        let record = viewContext.insertTestObject(OutboundSendMutationRecord.self)
        record.id = optimisticID
        record.createdAt = Date()
        try viewContext.save()
        XCTAssertFalse(ChatMessageRowModelMapper.map(optimistic).isConfirmedInGmail)

        record.remoteCommittedMessageId = "gmail-message-id"
        record.remoteCommittedThreadId = "gmail-thread-id"
        try viewContext.save()
        XCTAssertTrue(ChatMessageRowModelMapper.map(optimistic).isConfirmedInGmail)
    }

    // MARK: - Stored rich-content verdict

    /// A blank stored preview sends the load down the compatibility path, whose verdict is a
    /// different expression from the stored rule's, so the stored verdict predicts nothing
    /// and the bubble must not route on it.
    ///
    /// Revert-check: the `MessagePreviewText.nonEmpty(chatPreviewText) != nil` guard in
    /// `ChatMessageRowModelMapper.knownRichContentVerdict`.
    func testKnownRichContentVerdict_blankOrWhitespacePreview_isNil() {
        let blankPreviews: [String?] = [nil, "", "   ", "\n\t "]
        for preview in blankPreviews {
            for stored in [RichContentVerdict.notRich, .rich] {
                XCTAssertNil(
                    ChatMessageRowModelMapper.knownRichContentVerdict(
                        stored: stored,
                        chatPreviewText: preview,
                        isFromMe: false,
                        isForwardedEmail: false
                    ),
                    "preview \(String(describing: preview)), stored \(stored)"
                )
            }
        }
    }

    /// The load publishes not-rich for own rows, and a rich verdict left behind by an
    /// `isFromMe` that flipped since the stamp must not card one.
    ///
    /// Revert-check: the `!isFromMe` guard in
    /// `ChatMessageRowModelMapper.knownRichContentVerdict`.
    func testKnownRichContentVerdict_ownRow_isNil() {
        for stored in [RichContentVerdict.notRich, .rich] {
            XCTAssertNil(
                ChatMessageRowModelMapper.knownRichContentVerdict(
                    stored: stored,
                    chatPreviewText: "Stored preview",
                    isFromMe: true,
                    isForwardedEmail: false
                ),
                "stored \(stored)"
            )
        }
    }

    /// A forward whose block parses publishes not-rich whatever the stored rule says, and the
    /// bubble holds a forward off the card until its load has published.
    ///
    /// Revert-check: the `!isForwardedEmail` guard in
    /// `ChatMessageRowModelMapper.knownRichContentVerdict`.
    func testKnownRichContentVerdict_forwardedRow_isNil() {
        for stored in [RichContentVerdict.notRich, .rich] {
            XCTAssertNil(
                ChatMessageRowModelMapper.knownRichContentVerdict(
                    stored: stored,
                    chatPreviewText: "Stored preview",
                    isFromMe: false,
                    isForwardedEmail: true
                ),
                "stored \(stored)"
            )
        }
    }

    /// An unstamped row has nothing to route on and shows the loading pill, as every row did
    /// before verdicts were stored.
    ///
    /// Revert-check: `ChatMessageRowModelMapper.knownRichContentVerdict` returning
    /// `stored.isRich`. Defaulting unknown to false renders the row as text at mount, and
    /// its load then swaps a rich one for a card.
    func testKnownRichContentVerdict_unknownStoredVerdict_isNil() {
        XCTAssertNil(
            ChatMessageRowModelMapper.knownRichContentVerdict(
                stored: .unknown,
                chatPreviewText: "Stored preview",
                isFromMe: false,
                isForwardedEmail: false
            )
        )
    }

    /// Revert-check: `ChatMessageRowModelMapper.knownRichContentVerdict` returning
    /// `stored.isRich` once its guards pass.
    func testKnownRichContentVerdict_receivedRowWithPreview_isTheStoredVerdict() {
        XCTAssertEqual(
            ChatMessageRowModelMapper.knownRichContentVerdict(
                stored: .notRich,
                chatPreviewText: "Stored preview",
                isFromMe: false,
                isForwardedEmail: false
            ),
            false
        )
        XCTAssertEqual(
            ChatMessageRowModelMapper.knownRichContentVerdict(
                stored: .rich,
                chatPreviewText: "Stored preview",
                isFromMe: false,
                isForwardedEmail: false
            ),
            true
        )
    }

    /// A received row whose stored text carries a shared-document link routes on its stored
    /// verdict like any other, and carries the links its load will publish. It used to be
    /// reported as unknown (a `SharedDocumentLinkExtractor.mayContainLinks` guard) so that it
    /// waited behind the pill instead of rendering the raw URL and then swapping to text plus
    /// a card. With the links on the row there is no swap left to hide, and the pill only
    /// delayed a rendering that was already known.
    ///
    /// Revert-check: restoring a `!SharedDocumentLinkExtractor.mayContainLinks(in:)` guard to
    /// `ChatMessageRowModelMapper.knownRichContentVerdict` (over the preview alone, or over
    /// all three fields again) fails the verdict assertion for the carriers it sees. Mapping
    /// `storedSharedDocumentLinks: []` in `ChatMessageRowModelMapper.map` fails the link
    /// assertion: the known verdict without the links is the swap the old guard prevented.
    func testMap_receivedRowCarryingSharedDocumentLink_hasKnownVerdictAndItsLinks() throws {
        let link = "https://docs.google.com/document/d/abc123/edit"
        let carriers: [(name: String, preview: String, body: String, snippet: String, expectedIDs: [String])] = [
            ("preview", "Here is the doc \(link)", "Plain body", "Plain snippet", ["googleDoc|abc123"]),
            ("body", "Here is the doc", "Plan: \(link)", "Plain snippet", ["googleDoc|abc123"]),
            ("snippet", "Here is the doc", "Plain body", "Plan: \(link)", ["googleDoc|abc123"]),
            (
                "upper-case host",
                "Folder https://DRIVE.GOOGLE.COM/drive/folders/xyz",
                "Plain body",
                "Plain snippet",
                ["googleDriveFolder|xyz"]
            )
        ]
        for carrier in carriers {
            for stored in [RichContentVerdict.notRich, .rich] {
                let message = MessageBuilder()
                    .withId("verdict-link-\(UUID().uuidString)")
                    .withSubject("Re: Plan")
                    .withBody(carrier.body)
                    .withSnippet(carrier.snippet)
                    .build(in: viewContext)
                message.chatPreviewText = carrier.preview
                message.storedRichContentVerdict = stored

                let row = ChatMessageRowModelMapper.map(message)

                XCTAssertEqual(row.knownRichContentVerdict, stored.isRich, "\(carrier.name), stored \(stored)")
                XCTAssertEqual(
                    row.storedSharedDocumentLinks.map(\.id),
                    carrier.expectedIDs,
                    "\(carrier.name), stored \(stored)"
                )
            }
        }
    }

    /// The row carries the verdict as stored, for the load to compare its own answer
    /// against, beside the gated one the view routes on. An own row, a forward and a
    /// blank-preview row keep the first while the second is nil.
    ///
    /// Revert-check: `storedRichContentVerdict: storedRichContentVerdict` in
    /// `ChatMessageRowModelMapper.map` (passing the gated value loses it on those three rows)
    /// and in `ChatMessageRowModel.makeContentRequest()` (dropping the argument leaves the
    /// request's default `.unknown`).
    func testMap_storedRichContentVerdict_isCarriedUngatedIntoRowAndContentRequest() {
        let own = MessageBuilder()
            .withId("verdict-own-\(UUID().uuidString)")
            .fromMe()
            .build(in: viewContext)
        own.chatPreviewText = "Own reply"
        let forwarded = MessageBuilder()
            .withId("verdict-forwarded-\(UUID().uuidString)")
            .withSubject("Fwd: Spring plans")
            .build(in: viewContext)
        forwarded.chatPreviewText = "FYI"
        let blankPreview = MessageBuilder()
            .withId("verdict-blank-preview-\(UUID().uuidString)")
            .build(in: viewContext)
        let received = MessageBuilder()
            .withId("verdict-received-\(UUID().uuidString)")
            .build(in: viewContext)
        received.chatPreviewText = "Stored preview"
        let messages = [own, forwarded, blankPreview, received]
        for message in messages {
            message.storedRichContentVerdict = .rich
        }

        let rows = ChatMessageRowModelMapper.map(messages)

        XCTAssertEqual(rows.map(\.storedRichContentVerdict), [.rich, .rich, .rich, .rich])
        XCTAssertEqual(
            rows.map { $0.makeContentRequest().storedRichContentVerdict },
            [.rich, .rich, .rich, .rich]
        )
        XCTAssertEqual(rows.map(\.knownRichContentVerdict), [nil, nil, nil, true])
    }

    /// The bubble load and the verdict's writers must evaluate the resolver over the same
    /// stored state, or a stored verdict and the load disagree with nothing stale: the raw
    /// body and snippet, not the cleaned or trimmed ones the row also carries.
    ///
    /// Revert-check: `MessageBubbleContentRequest.richContentVerdictInputs` reading the
    /// request's raw `bodyText` and `snippet` (substituting `cleanedSnippet` breaks the
    /// equality with `Message.richContentVerdictInputs`).
    func testMakeContentRequest_richContentVerdictInputs_matchTheMessagesOwn() {
        let messageID = "verdict-inputs-\(UUID().uuidString)"
        let bodyStorageURI = "/tmp/\(messageID).html"
        let message = MessageBuilder()
            .withId(messageID)
            .withSnippet("Raw snippet")
            .withBody("  Raw body, untrimmed \n")
            .build(in: viewContext)
        message.cleanedSnippet = "Cleaned snippet"
        message.chatPreviewText = "Stored preview"
        message.bodyStorageURI = bodyStorageURI

        let request = ChatMessageRowModelMapper.map(message).makeContentRequest()

        XCTAssertEqual(request.richContentVerdictInputs, message.richContentVerdictInputs)
        XCTAssertEqual(
            request.richContentVerdictInputs,
            RichContentVerdictInputs(
                messageID: messageID,
                isFromMe: false,
                bodyStorageURI: bodyStorageURI,
                bodyText: "  Raw body, untrimmed \n",
                snippet: "Raw snippet",
                // The row's own sender, `MessageBuilder`'s default.
                sender: SignatureSender(displayName: "Test Sender", address: "sender@example.com")
            )
        )
    }

    /// The request's sender is the row's own header name and address, the fields the
    /// verdict's writers read off the stored row, and never the effective address: where the
    /// header named no address that one is the From participant's, and a load that cleaned
    /// with it would disagree with the verdict the writers stored.
    ///
    /// Revert-check: `signatureSender: signatureSender` in
    /// `ChatMessageRowModel.makeContentRequest` built from `effectiveSenderEmail` (the
    /// request then carries the participant's address); `ChatMessageRowModel.signatureSender`
    /// dropping `isFromMe` (the own row then carries its header's sender).
    func testMakeContentRequest_signatureSender_isTheRowsHeaderSender_andUnknownForAnOwnRow() throws {
        let person = PersonBuilder()
            .withEmail("participant@example.com")
            .withDisplayName("Participant Person")
            .build(in: viewContext)
        let received = MessageBuilder()
            .withId("sender-request-\(UUID().uuidString)")
            .withSender(email: "", name: "Header Sender")
            .build(in: viewContext)
        let participant = viewContext.insertTestObject(MessageParticipant.self)
        participant.id = UUID()
        participant.participantKind = .from
        participant.message = received
        participant.person = person
        let own = MessageBuilder()
            .withId("sender-request-own-\(UUID().uuidString)")
            .withSender(email: "me@example.com", name: "Morgan Example")
            .fromMe()
            .build(in: viewContext)
        try viewContext.obtainPermanentIDs(for: [received, participant, own])
        try viewContext.save()

        let request = ChatMessageRowModelMapper.map(received).makeContentRequest()
        XCTAssertEqual(request.effectiveSenderEmail, "participant@example.com", "Fixture: the effective address is the participant's")
        XCTAssertEqual(request.signatureSender, SignatureSender(displayName: "Header Sender", address: nil))
        XCTAssertEqual(request.signatureSender, received.signatureSender)
        XCTAssertEqual(request.richContentVerdictInputs.sender, request.signatureSender)

        let ownRequest = ChatMessageRowModelMapper.map(own).makeContentRequest()
        XCTAssertEqual(ownRequest.signatureSender, .unknown)
        XCTAssertEqual(own.signatureSender, .unknown)
    }

    /// A verdict write (sync, the launch backfill, the refresher) must re-render the row but
    /// not restart its load: the verdict is an output of the load, not an input.
    ///
    /// Revert-check: the verdict fields staying out of `MessageBubbleLoadSignatureComponents`
    /// (adding either one fails the two signature equalities). Dropping them from
    /// `ChatMessageRowModel`'s equality fails the inequality.
    func testMap_storedVerdictChange_changesRowButNotLoadSignature() {
        let message = MessageBuilder()
            .withId("verdict-signature-\(UUID().uuidString)")
            .build(in: viewContext)
        message.chatPreviewText = "Stored preview"
        message.storedRichContentVerdict = .notRich
        let notRichRow = ChatMessageRowModelMapper.map(message)
        // Nothing else about the row varies between two mappings.
        XCTAssertEqual(ChatMessageRowModelMapper.map(message), notRichRow)

        message.storedRichContentVerdict = .rich
        let richRow = ChatMessageRowModelMapper.map(message)

        XCTAssertNotEqual(richRow, notRichRow)
        XCTAssertEqual(notRichRow.knownRichContentVerdict, false)
        XCTAssertEqual(richRow.knownRichContentVerdict, true)
        XCTAssertEqual(richRow.loadSignatureComponents, notRichRow.loadSignatureComponents)
        XCTAssertEqual(
            richRow.loadSignatureComponents.signature(
                sourceRevision: 0, contactRefreshToken: 0
            ),
            notRichRow.loadSignatureComponents.signature(
                sourceRevision: 0, contactRefreshToken: 0
            )
        )
    }

    /// What the signature exclusion buys: a bubble whose row's verdict was just written
    /// keeps its published load instead of starting another.
    ///
    /// Revert-check: adding `storedRichContentVerdict` or `knownRichContentVerdict` to
    /// `MessageBubbleLoadSignatureComponents` changes the view model's signature and starts
    /// load 2.
    func testMap_storedVerdictWrite_doesNotRestartBubbleLoad() async throws {
        let message = MessageBuilder()
            .withId("verdict-load-\(UUID().uuidString)")
            .build(in: viewContext)
        message.chatPreviewText = "Stored preview"
        try viewContext.obtainPermanentIDs(for: [message])

        let loader = AttachmentRefreshBubbleLoader()
        let viewModel = MessageBubbleViewModel(loader: loader)
        func loadContext() -> MessageBubbleLoadContext {
            let row = ChatMessageRowModelMapper.map(message)
            return MessageBubbleLoadContext(
                messageID: row.id,
                contentSignature: row.loadSignatureComponents.signature(
                    sourceRevision: 0, contactRefreshToken: 0
                ),
                prefetchedSenderName: nil, senderRequest: nil,
                contentRequest: row.makeContentRequest()
            )
        }
        await viewModel.loadIfNeeded(using: loadContext())
        let initialLoads = await loader.loadCount
        XCTAssertEqual(initialLoads, 1)

        message.storedRichContentVerdict = .rich
        await viewModel.loadIfNeeded(using: loadContext())

        let loadsAfterVerdictWrite = await loader.loadCount
        XCTAssertEqual(loadsAfterVerdictWrite, 1)
    }

    /// Re-stamping a row with the verdict it already holds (sync's update path, the launch
    /// backfill, the refresher) must not mark it dirty, or every pass would save untouched
    /// rows and could conflict with a fresher writer over nothing.
    ///
    /// Revert-check: the `richContentVerdict != storedValue` guard in
    /// `Message.storedRichContentVerdict`'s setter. The raw write below shows what the
    /// unguarded setter does: Core Data marks an object updated on any attribute write,
    /// equal value or not.
    func testStoredRichContentVerdictSetter_unchangedValue_doesNotDirtyMessage() throws {
        let message = MessageBuilder()
            .withId("verdict-setter-\(UUID().uuidString)")
            .build(in: viewContext)
        message.storedRichContentVerdict = .rich
        try viewContext.save()
        XCTAssertFalse(message.isUpdated)

        message.storedRichContentVerdict = .rich

        XCTAssertFalse(message.isUpdated)
        XCTAssertFalse(viewContext.hasChanges)

        let unchangedRawValue = message.richContentVerdict
        message.richContentVerdict = unchangedRawValue
        XCTAssertTrue(message.isUpdated)
        try viewContext.save()

        // The guard skips equal values only.
        message.storedRichContentVerdict = .notRich
        XCTAssertTrue(message.isUpdated)
        XCTAssertEqual(message.richContentVerdict, RichContentVerdict.notRich.storedValue())
        message.storedRichContentVerdict = .unknown
        XCTAssertEqual(message.richContentVerdict, 0)
    }

    /// A raw value stamped under another epoch is no verdict: the row maps as unknown and
    /// the view gets nothing to route on, so the bubble shows the loading pill rather than
    /// older classifier code's answer.
    ///
    /// Revert-check: the epoch comparison in `RichContentVerdict.init(storedValue:epoch:)`,
    /// which `Message.storedRichContentVerdict`'s getter decodes through.
    func testStoredRichContentVerdict_rawValueFromAnotherEpoch_readsUnknown() {
        let currentEpoch = CacheVersioning.richContentVerdictEpoch
        let otherEpoch: Int16 = currentEpoch == 1 ? 2 : currentEpoch - 1
        let message = MessageBuilder()
            .withId("verdict-epoch-\(UUID().uuidString)")
            .build(in: viewContext)
        message.chatPreviewText = "Stored preview"
        // Never stamped.
        XCTAssertEqual(message.storedRichContentVerdict, .unknown)

        message.richContentVerdict = RichContentVerdict.rich.storedValue(epoch: otherEpoch)

        XCTAssertEqual(message.storedRichContentVerdict, .unknown)
        let otherEpochRow = ChatMessageRowModelMapper.map(message)
        XCTAssertEqual(otherEpochRow.storedRichContentVerdict, .unknown)
        XCTAssertNil(otherEpochRow.knownRichContentVerdict)

        message.richContentVerdict = RichContentVerdict.rich.storedValue(epoch: currentEpoch)

        XCTAssertEqual(message.storedRichContentVerdict, .rich)
        XCTAssertEqual(ChatMessageRowModelMapper.map(message).knownRichContentVerdict, true)
    }
}

private actor AttachmentRefreshBubbleLoader: MessageBubbleLoading {
    private(set) var loadCount = 0

    func loadSenderInfo(from request: MessageBubbleSenderRequest) async -> MessageBubbleSenderResult {
        MessageBubbleSenderResult(name: nil, avatarURL: nil, imageData: nil)
    }

    func loadContent(from request: MessageBubbleContentRequest) async -> MessageBubbleContentResult {
        loadCount += 1
        return MessageBubbleContentResult(
            fullTextContent: nil, hasRichHTMLContent: false, sharedDocumentLinks: [],
            forwardedDisplayContent: nil, htmlAnalysis: .empty
        )
    }
}
