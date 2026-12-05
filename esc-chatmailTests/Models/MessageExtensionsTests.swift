import XCTest
import CoreData
@testable import esc_chatmail

/// Fixtures, saves, and assertions go through a main-queue context from
/// `TestCoreDataStack.makeMainQueueViewContext()`, never
/// `testStack.viewContext`, which is private-queue. The test bodies use it
/// directly, so `@MainActor` on the class is what puts those accesses on-queue;
/// see that helper for what the private-queue shape races.
///
/// HONEST SCOPE: no test here can reproduce that race on demand. With
/// `-com.apple.CoreData.ConcurrencyDebug 1` the old shape traps and this shape
/// runs clean.
@MainActor
final class MessageExtensionsTests: XCTestCase {
    private var testStack: TestCoreDataStack!
    private var context: NSManagedObjectContext!

    override func setUp() {
        super.setUp()
        testStack = TestCoreDataStack()
        context = testStack.makeMainQueueViewContext()
    }

    override func tearDown() {
        context = nil
        testStack = nil
        super.tearDown()
    }

    private func saveViewContext() throws {
        guard context.hasChanges else { return }
        try context.save()
    }

    func testConversationPreviewSkipsCompactionWhenCleanedSnippetWins() {
        var calls = 0
        let result = MessagePreviewText.conversationPreview(
            isForwarded: false, isNewsletter: false, subject: "Subject",
            cleanedSnippet: "  Clean  ", chatPreviewText: "Line one\nLine two", snippet: "Raw",
            compact: { text in calls += 1; return MessagePreviewText.compactListText(text) }
        )
        XCTAssertEqual(result, "Clean")
        XCTAssertEqual(calls, 0)
    }

    func testConversationPreviewPreservesPrecedenceAndBlankFallbacks() {
        let values: [String?] = [nil, " \n ", " Value "]
        for forwarded in [false, true] {
            for newsletter in [false, true] {
                for subject in values {
                    for cleaned in values {
                        for chat in values {
                            for snippet in values {
                                let expected: String?
                                if forwarded, let subject = MessagePreviewText.nonEmpty(subject) {
                                    expected = "Fwd: \"\(MessagePreviewText.normalizedForwardSubject(from: subject))\""
                                } else if newsletter, let subject = MessagePreviewText.nonEmpty(subject) {
                                    expected = subject
                                } else {
                                    expected = MessagePreviewText.firstNonEmpty(cleaned, MessagePreviewText.compactListText(chat), snippet, subject)
                                }
                                XCTAssertEqual(MessagePreviewText.conversationPreview(isForwarded: forwarded, isNewsletter: newsletter, subject: subject, cleanedSnippet: cleaned, chatPreviewText: chat, snippet: snippet), expected)
                            }
                        }
                    }
                }
            }
        }
    }

    func testConversationPreviewText_forwardedMessage_usesQuotedOriginalSubject() {
        let message = MessageBuilder()
            .withSubject("Fwd: An exceptional chalet in Val d'Isere")
            .withSnippet("Body snippet")
            .build(in: context)
        message.chatPreviewText = "Chat preview should not win"

        XCTAssertEqual(message.conversationPreviewText, "Fwd: \"An exceptional chalet in Val d'Isere\"")
    }

    func testConversationPreviewText_forwardedMessage_stripsMultipleForwardPrefixes() {
        let message = MessageBuilder()
            .withSubject("FW: Fwd: Weekly update")
            .build(in: context)

        XCTAssertEqual(message.conversationPreviewText, "Fwd: \"Weekly update\"")
    }

    func testConversationPreviewText_newsletter_usesSubject() {
        let message = MessageBuilder()
            .asNewsletter()
            .withSubject("Big sale this weekend")
            .withSnippet("Snippet")
            .build(in: context)
        message.chatPreviewText = "Chat preview should not win"

        XCTAssertEqual(message.conversationPreviewText, "Big sale this weekend")
    }

    func testConversationPreviewText_regularMessage_prefersCleanedSnippet() {
        let message = MessageBuilder()
            .withSubject("Hello")
            .withSnippet("Raw snippet")
            .build(in: context)
        message.cleanedSnippet = "Clean snippet"

        XCTAssertEqual(message.conversationPreviewText, "Clean snippet")
    }

    func testConversationPreviewText_regularMessage_fallsBackToChatPreviewText() {
        let message = MessageBuilder()
            .withSubject("Subject fallback")
            .withSnippet(" \n\t ")
            .build(in: context)
        message.cleanedSnippet = nil
        message.chatPreviewText = "Canonical chat preview"

        XCTAssertEqual(message.conversationPreviewText, "Canonical chat preview")
    }

    func testConversationPreviewText_regularMessage_compactsMultilineChatPreviewText() {
        let message = MessageBuilder()
            .withSubject("Subject fallback")
            .withSnippet(" \n\t ")
            .build(in: context)
        message.cleanedSnippet = nil
        message.chatPreviewText = "Line one.\n\nLine two."

        XCTAssertEqual(message.conversationPreviewText, "Line one. Line two.")
    }

    func testConversationPreviewText_regularMessage_fallsBackToSubject() {
        let message = MessageBuilder()
            .withSubject("Subject fallback")
            .withSnippet(" \n\t ")
            .build(in: context)
        message.cleanedSnippet = nil
        message.chatPreviewText = " \n\t "

        XCTAssertEqual(message.conversationPreviewText, "Subject fallback")
    }

    func testConversationPreviewText_processedMessageParity() {
        // The conversation-shell seed derives its preview from ProcessedMessage
        // before the Message exists; the two selectors must agree or the seeded
        // row preview will differ from what the persisted message shows.
        struct Fixture {
            var subject: String?
            var snippet: String?
            var cleanedSnippet: String?
            var chatPreviewText: String?
            var isNewsletter = false
        }

        let fixtures: [Fixture] = [
            Fixture(subject: "FW: Fwd: Weekly update", snippet: "Quoted body"),
            Fixture(subject: "Big sale this weekend", snippet: "Snippet", isNewsletter: true),
            Fixture(subject: "Hello", snippet: "Raw snippet", cleanedSnippet: "Clean snippet"),
            Fixture(subject: "Hello", snippet: nil, chatPreviewText: "Chat line one.\n\nLine two."),
            Fixture(subject: "Subject only", snippet: "  \n ", cleanedSnippet: nil),
            Fixture(subject: nil, snippet: nil)
        ]

        for (index, fixture) in fixtures.enumerated() {
            // Assign fields directly: MessageBuilder seeds default subject and
            // snippet values, which would break nil-field parity fixtures.
            let message = MessageBuilder()
                .withId("parity-\(index)")
                .build(in: context)
            message.subject = fixture.subject
            message.snippet = fixture.snippet
            message.cleanedSnippet = fixture.cleanedSnippet
            message.chatPreviewText = fixture.chatPreviewText
            message.isNewsletter = fixture.isNewsletter

            var processed = ProcessedMessage()
            processed.headers.subject = fixture.subject
            processed.snippet = fixture.snippet
            processed.cleanedSnippet = fixture.cleanedSnippet
            processed.chatPreviewText = fixture.chatPreviewText
            processed.isNewsletter = fixture.isNewsletter

            XCTAssertEqual(
                processed.conversationPreviewText,
                message.conversationPreviewText,
                "Fixture \(index) diverged between ProcessedMessage and Message"
            )
        }
    }

    func testHTMLDisplayCleanupMode_forwardedMessage_defaultsToNone() {
        let message = MessageBuilder()
            .withSubject("Fwd: Proposal")
            .build(in: context)

        XCTAssertEqual(message.htmlDisplayCleanupMode, .none)
    }

    func testHTMLDisplayCleanupMode_newsletter_defaultsToNone() {
        let message = MessageBuilder()
            .asNewsletter()
            .withSubject("Weekly digest")
            .build(in: context)

        XCTAssertEqual(message.htmlDisplayCleanupMode, .none)
    }

    func testHTMLDisplayCleanupMode_regularMessage_usesQuotedAndSignature() {
        let message = MessageBuilder()
            .withSubject("Re: Plans")
            .build(in: context)

        XCTAssertEqual(message.htmlDisplayCleanupMode, .quotedAndSignature)
    }

    func testHTMLDisplayCleanupMode_sentMessage_defaultsToNone() {
        let message = MessageBuilder()
            .fromMe()
            .withSubject("Re: Plans")
            .build(in: context)

        XCTAssertEqual(message.htmlDisplayCleanupMode, .none)
    }

    func testForwardedDisplaySubject_stripsForwardPrefix() {
        let message = MessageBuilder()
            .withSubject("FW: Fwd: Weekly update")
            .build(in: context)

        XCTAssertEqual(message.forwardedDisplaySubject, "Weekly update")
    }

    func testOutgoingForwardedDisplayContent_parsesStructuredSummary() {
        let message = MessageBuilder()
            .fromMe()
            .withSubject("Fwd: Spring plans")
            .withBody(
                """
                FYI

                ---------- Forwarded message ---------
                From: Jane Example &lt;jane@example.com&gt;
                Date: Mon, Feb 16, 2026 at 5:56 PM
                Subject: Spring plans
                To: me@example.com

                Looking forward to seeing you there.
                """
            )
            .build(in: context)

        XCTAssertEqual(ChatMessageRowModelMapper.map(message).outgoingForwardedDisplayContent?.leadInText, "FYI")
        XCTAssertEqual(ChatMessageRowModelMapper.map(message).outgoingForwardedDisplayContent?.senderDisplayName, "Jane Example")
        XCTAssertEqual(ChatMessageRowModelMapper.map(message).outgoingForwardedDisplayContent?.subject, "Spring plans")
        XCTAssertEqual(ChatMessageRowModelMapper.map(message).outgoingForwardedDisplayContent?.recipientSummary, "me@example.com")
        XCTAssertEqual(
            ChatMessageRowModelMapper.map(message).outgoingForwardedDisplayContent?.previewSnippet,
            "Looking forward to seeing you there."
        )
    }

    func testOutgoingForwardedDisplayContent_snippetFallback_parsesFlattenedHeaders() {
        let message = MessageBuilder()
            .fromMe()
            .withSubject("Fwd: Spring plans")
            .withSnippet(
                "FYI ---------- Forwarded message --------- From: Jane Example <jane@example.com> Date: Mon, Feb 16, 2026 at 5:56 PM Subject: Spring plans To: me@example.com, friend@example.com Looking forward to seeing you there."
            )
            .build(in: context)
        message.bodyText = nil

        XCTAssertEqual(ChatMessageRowModelMapper.map(message).outgoingForwardedDisplayContent?.leadInText, "FYI")
        XCTAssertEqual(ChatMessageRowModelMapper.map(message).outgoingForwardedDisplayContent?.senderDisplayName, "Jane Example")
        XCTAssertEqual(ChatMessageRowModelMapper.map(message).outgoingForwardedDisplayContent?.subject, "Spring plans")
        XCTAssertEqual(ChatMessageRowModelMapper.map(message).outgoingForwardedDisplayContent?.recipientSummary, "me@example.com +1")
        XCTAssertEqual(
            ChatMessageRowModelMapper.map(message).outgoingForwardedDisplayContent?.previewSnippet,
            "Looking forward to seeing you there."
        )
    }

    // MARK: - isLikelyCalendarInvite memoization

    func testIsLikelyCalendarInvite_signalCombinations() {
        for mask in 0..<64 {
            let prefix = mask & 1 != 0
            let marker = mask & 2 != 0
            let structure = mask & 4 != 0
            let date = mask & 8 != 0
            let attachment = mask & 16 != 0
            let reservation = mask & 32 != 0
            var lines = ["Hello"]
            if marker { lines.append("Invitation from Google Calendar") }
            if structure { lines += ["When", "Details", "Where", "Room"] }
            if date { lines.append("Monday 9:00am") }
            if reservation {
                lines += ["Reservation on 11/01/2026 confirmed for 01:00 PM - 02:00 PM.", "Court: East"]
            }
            let message = MessageBuilder()
                .withSubject(prefix ? "Invitation: Meeting" : "News")
                .withBody(lines.joined(separator: "\n"))
                .build(in: context)
            if attachment {
                AttachmentBuilder().withFilename("event.ics").withMimeType("text/calendar")
                    .forMessage(message).build(in: context)
            }
            let expected = marker || (attachment && (prefix || structure || date || reservation)) ||
                (prefix && structure && date)
            XCTAssertEqual(message.isLikelyCalendarInvite, expected, "signal mask \(mask)")
        }
    }

    func testIsLikelyCalendarInvite_memoRecomputesWhenContentBecomesInvite() throws {
        let message = MessageBuilder()
            .withId("memo-invite-\(UUID().uuidString)")
            .withSubject("Lunch?")
            .withBody("Want to grab food later?")
            .build(in: context)
        try saveViewContext()

        // Prime the memo with the non-invite result.
        XCTAssertFalse(message.isLikelyCalendarInvite)

        // Changing the signal inputs must invalidate the memo (fingerprint),
        // not return the stale cached value.
        message.subject = "Invitation: Board sync @ Mon May 5, 2026 9:00am - 9:30am (EDT)"
        message.bodyText = """
        Invitation from Google Calendar
        Board sync
        When
        Monday May 5, 2026 • 9:00am – 9:30am (Eastern Time - New York)
        Guests
        brynn@example.com
        """
        XCTAssertTrue(message.isLikelyCalendarInvite)
    }

    func testIsLikelyCalendarInvite_memoIsStableAcrossRepeatedReads() throws {
        let message = MessageBuilder()
            .withId("memo-stable-\(UUID().uuidString)")
            .withSubject("Invitation: Standup @ Tue May 6, 2026 10:00am - 10:15am (EDT)")
            .withBody("Invitation from Google Calendar\nStandup\nWhen\nTuesday May 6, 2026 10:00am")
            .build(in: context)
        try saveViewContext()

        let first = message.isLikelyCalendarInvite
        let second = message.isLikelyCalendarInvite
        XCTAssertEqual(first, second)
        XCTAssertTrue(first)
    }

    // MARK: - isLikelyCalendarInvite: booking-system reservations

    /// The River Club court reminder: an .ics plus a numeric date ("Sunday, 11/01/2026"),
    /// which `CalendarInviteSignals.containsDateTimeSignal` never matches, so the row stayed
    /// a long text bubble instead of routing to a card.
    ///
    /// Revert-check: the `ReservationSummaryParser.parse` branch in
    /// `Message.computeIsLikelyCalendarInvite`.
    func testIsLikelyCalendarInvite_reservationWithCalendarAttachment_isTrue() throws {
        let message = MessageBuilder()
            .withId("reservation-ics-\(UUID().uuidString)")
            .withSubject(ReservationEmailFixture.subject)
            .withBody(ReservationEmailFixture.bodyText)
            .withAttachments()
            .build(in: context)
        AttachmentBuilder()
            .withFilename(ReservationEmailFixture.calendarAttachmentFilename)
            .withMimeType(ReservationEmailFixture.calendarAttachmentMimeType)
            .forMessage(message)
            .build(in: context)
        try saveViewContext()

        XCTAssertTrue(message.isLikelyCalendarInvite)
    }

    /// Without the .ics the same mail keeps whatever card or bubble it had: the reservation
    /// parse alone never routes a row.
    func testIsLikelyCalendarInvite_reservationWithoutCalendarAttachment_isFalse() throws {
        let message = MessageBuilder()
            .withId("reservation-no-ics-\(UUID().uuidString)")
            .withSubject(ReservationEmailFixture.subject)
            .withBody(ReservationEmailFixture.bodyText)
            .build(in: context)
        try saveViewContext()

        XCTAssertFalse(message.isLikelyCalendarInvite)
    }
}
