import XCTest
@testable import esc_chatmail

/// `CalendarInviteNoteExtractor` finds the note a sender wrote above a Google Calendar invite's
/// event block, which the chat draws as a text bubble above the invite's card. The note is the
/// text before the first line that opens the block, and there is none where no line does or
/// where the body opens with the block.
final class CalendarInviteNoteExtractorTests: XCTestCase {
    /// The organizer's "Email guests" mail: the note, then Google's Meet and event block. The
    /// shape of the message that showed the note's first line as the card's time.
    private static let emailGuestsBody = """
    Hi,
    A gentle reminder of our scheduled meeting this afternoon.

    We are working on sending you the updated presentation and a memo describing the round prior to our meeting.

    rgds
    Sam

    Join with Google Meet
    https://meet.google.com/abc-defg-hij
    Meeting link
    meet.google.com/abc-defg-hij
    Join by phone
    (NO) +47 00 00 00 00
    PIN: 123456789
    More phone numbers
    Steering Committee - Weekly Update
    Thursday Dec 3, 2026 ⋅ 4:30pm – 4:55pm (Central European Time - Berlin)
    Guests
    Sam Organizer - organizer
    guest@example.com
    """

    /// Revert-check: `CalendarInviteNoteExtractor.note` returning nil fails this; dropping
    /// "join with google meet" from `eventBlockLinePrefixes` fails it too, the note then taking
    /// the "Join with Google Meet" line and ending at the link below it.
    func testNote_emailGuestsMail_isTheTextAboveTheMeetBlock() {
        let note = CalendarInviteNoteExtractor.note(
            bodyText: Self.emailGuestsBody,
            subject: "Steering Committee - Weekly Update"
        )

        XCTAssertNotNil(note)
        XCTAssertTrue(note?.hasPrefix("Hi,") == true, note ?? "nil")
        XCTAssertTrue(note?.contains("A gentle reminder of our scheduled meeting this afternoon.") == true)
        XCTAssertTrue(note?.contains("Sam") == true)
        XCTAssertFalse(note?.contains("Join with Google Meet") == true)
        XCTAssertFalse(note?.contains("meet.google.com") == true)
        XCTAssertFalse(note?.contains("Thursday Dec 3, 2026") == true)
    }

    /// The invite Google sends with no note opens with its event block, in each of the forms
    /// Google has used, so it has no note: the card stands alone, as it always did.
    ///
    /// Revert-check: removing "invitation from google calendar" from both `eventBlockLabels`
    /// and `eventBlockSentenceOpenings` fails the first case, "you have been invited to" from
    /// `eventBlockSentenceOpenings` the third (its "Title:" field then opens the block), and
    /// "has accepted this invitation" from `eventBlockSentencePhrases` the fourth (the title
    /// above the date line then does).
    func testNote_inviteOpeningWithItsEventBlock_isNil() {
        let cases: [(body: String, subject: String)] = [
            (
                """
                Invitation from Google Calendar
                SAB Class observation
                When
                Friday Apr 24, 2026 • 5:30pm – 6:30pm (Eastern Time - New York)
                Guests
                guest@example.com
                Reply for guest@example.com
                """,
                "Invitation: SAB Class observation @ Fri Apr 24, 2026 5:30pm - 6:30pm (EDT)"
            ),
            (
                """
                Board sync
                Monday May 5, 2026 ⋅ 9:00am – 9:30am
                Eastern Time - New York

                Join with Google Meet
                https://meet.google.com/abc-defg-hij
                """,
                "Invitation: Board sync @ Mon May 5, 2026 9am - 9:30am (EDT)"
            ),
            (
                """
                You have been invited to the following event.

                Title: Board sync
                When: Mon May 5, 2026 9am – 9:30am Eastern Time - New York
                Calendar: guest@example.com
                Who:
                * Sam Organizer - organizer
                """,
                "Invitation: Board sync @ Mon May 5, 2026 9am - 9:30am (EDT)"
            ),
            (
                """
                Alex Guest has accepted this invitation.

                Board sync
                Monday May 5, 2026 ⋅ 9:00am – 9:30am
                """,
                "Accepted: Board sync @ Mon May 5, 2026 9am - 9:30am (EDT)"
            )
        ]

        for (body, subject) in cases {
            XCTAssertNil(
                CalendarInviteNoteExtractor.note(bodyText: body, subject: subject),
                "No note expected for subject: \(subject)"
            )
        }
    }

    /// A note above an event block that opens with the event's title or its date line, in
    /// either order Google's locales write the date, ends there.
    ///
    /// Revert-check: removing the event-title comparison in
    /// `CalendarInviteNoteExtractor.lineSignal` fails the first case (its title stands apart
    /// from the date line, so its note then runs on to the date line, "Team offsite" included);
    /// `CalendarInviteSignals.startsWithEventDate` answering false fails the second.
    func testNote_noteAboveTitleOrDateLine_endsAtThatLine() {
        XCTAssertEqual(
            CalendarInviteNoteExtractor.note(
                bodyText: """
                Looking forward to seeing everyone!

                Team offsite

                Friday Apr 24, 2026 ⋅ 5:30pm – 6:30pm
                """,
                subject: "Invitation: Team offsite @ Fri Apr 24, 2026 5:30pm - 6:30pm (EDT)"
            ),
            "Looking forward to seeing everyone!"
        )
        XCTAssertEqual(
            CalendarInviteNoteExtractor.note(
                bodyText: """
                Agenda to follow.

                Thursday 3 Dec 2026 ⋅ 16:30 – 16:55 (Central European Time - Berlin)
                """,
                subject: "Weekly"
            ),
            "Agenda to follow."
        )
    }

    /// A body in which no line opens the event block has no note: the note is never a guess at
    /// where the event begins, and a date mid-sentence does not open the block.
    ///
    /// Revert-check: returning the whole scanned text from `CalendarInviteNoteExtractor.note`
    /// when no boundary is found fails this.
    func testNote_noLineOpensTheEventBlock_isNil() {
        XCTAssertNil(CalendarInviteNoteExtractor.note(
            bodyText: "Can we move this to Thursday Dec 3, 2026 at 3:00pm? It is on my Google Calendar.",
            subject: "Lunch"
        ))
        XCTAssertNil(CalendarInviteNoteExtractor.note(bodyText: nil, subject: "Lunch"))
        XCTAssertNil(CalendarInviteNoteExtractor.note(bodyText: "", subject: "Lunch"))
    }

    /// The rule Google draws in a plain-text invite ends a note above it.
    ///
    /// Revert-check: `isSeparatorLine` answering false fails this (the note then runs on to
    /// the "Join with Google Meet" line, the rule included).
    func testNote_separatorRuleBelowNote_endsTheNote() {
        XCTAssertEqual(
            CalendarInviteNoteExtractor.note(
                bodyText: """
                Please read the doc first.
                -::~:~::~:~:~:~:~:~:~:~:~:~::-
                Join with Google Meet: https://meet.google.com/abc-defg-hij
                """,
                subject: "Prep"
            ),
            "Please read the doc first."
        )
    }

    /// An event block past the characters the extractor reads has no note, so a long body
    /// costs the main actor no more than the limit.
    ///
    /// Revert-check: removing the `prefix(scannedCharacterLimit)` in
    /// `CalendarInviteNoteExtractor.note` fails this.
    func testNote_eventBlockPastTheScanLimit_isNil() {
        let longNote = String(
            repeating: "A line of the note that goes on.\n",
            count: CalendarInviteNoteExtractor.scannedCharacterLimit / 30 + 10
        )
        XCTAssertNil(CalendarInviteNoteExtractor.note(
            bodyText: longNote + "Join with Google Meet\nhttps://meet.google.com/abc-defg-hij",
            subject: "Long"
        ))
    }

    /// The line right above the event's date line is the event's title, however the subject
    /// names it: a title holding " @ " is cut at its first " @ " in the subject
    /// (`CalendarInviteSignals.eventTitle(fromSubject:)`), and an "Email guests" subject is the
    /// organizer's to edit. The title is never the note, nor its last line.
    ///
    /// Revert-check: returning the date line's own index for `.eventDate` in
    /// `CalendarInviteNoteExtractor.eventBlockStart` fails both: the first note then ends with
    /// "Lunch @ Nobu", and the second, a row with no note, gets the title as its note.
    func testNote_titleTheSubjectDoesNotName_isNotTheNote() {
        let subject = "Invitation: Lunch @ Nobu @ Fri Apr 24, 2026 12pm - 1pm (EDT)"

        XCTAssertEqual(
            CalendarInviteNoteExtractor.note(
                bodyText: """
                See you all there.

                Lunch @ Nobu
                Friday Apr 24, 2026 ⋅ 12pm – 1pm (Eastern Time - New York)
                """,
                subject: subject
            ),
            "See you all there."
        )
        XCTAssertNil(CalendarInviteNoteExtractor.note(
            bodyText: """
            Lunch @ Nobu
            Friday Apr 24, 2026 ⋅ 12pm – 1pm (Eastern Time - New York)
            """,
            subject: subject
        ))
    }

    /// A line of the note that only reads like Google's ("This event has been moved…", a field
    /// written with its value) does not end the note: such lines open the event block only
    /// where the lines after them reach one only the block writes.
    ///
    /// Revert-check: returning `index` for every `.opensBlockIfFollowed` line in
    /// `CalendarInviteNoteExtractor.eventBlockStart`, without `runOfTypableLines`, fails this
    /// (the note is then "Hi all,").
    func testNote_noteLineThatReadsLikeTheBlock_doesNotEndTheNote() {
        let note = CalendarInviteNoteExtractor.note(
            bodyText: """
            Hi all,
            This event has been moved to Room 4, see the deck first.
            Where: the lobby, then upstairs.
            Thanks, Sam

            Join with Google Meet
            https://meet.google.com/abc-defg-hij
            """,
            subject: "Board sync"
        )

        XCTAssertTrue(note?.hasPrefix("Hi all,") == true, note ?? "nil")
        XCTAssertTrue(note?.contains("moved to Room 4") == true, note ?? "nil")
        XCTAssertTrue(note?.contains("the lobby, then upstairs.") == true, note ?? "nil")
        XCTAssertTrue(note?.contains("Sam") == true, note ?? "nil")
        XCTAssertFalse(note?.contains("Join with Google Meet") == true, note ?? "nil")
    }

    // MARK: - Beside the invite's card

    /// The bubble draws a note only where the stored text alone builds the invite's card. A
    /// mail that names meet.google.com is likely an invite and routes to a card, but with no
    /// event date its card is another card or the email's snapshot, which shows the text above
    /// the "event" already.
    ///
    /// Revert-check: removing the `CalendarInvitePreviewBuilder.canBuildPreview` gate in
    /// `CalendarInviteNoteExtractor.noteBesideInviteCard` fails the second assertion.
    func testNoteBesideInviteCard_onlyWhereTheStoredTextBuildsTheCard() {
        XCTAssertEqual(
            CalendarInviteNoteExtractor.noteBesideInviteCard(
                bodyText: """
                Please read the memo before we meet.

                Join with Google Meet
                https://meet.google.com/abc-defg-hij
                Board sync
                Monday May 5, 2026 ⋅ 9:00am – 9:30am (Eastern Time - New York)
                """,
                subject: "Board sync"
            ),
            "Please read the memo before we meet."
        )

        let noEvent = """
        Here is the link for our chat.

        Join with Google Meet
        https://meet.google.com/abc-defg-hij
        """
        XCTAssertEqual(
            CalendarInviteNoteExtractor.note(bodyText: noEvent, subject: "Quick chat"),
            "Here is the link for our chat.",
            "The extractor finds the note; only the card gate leaves it out"
        )
        XCTAssertNil(CalendarInviteNoteExtractor.noteBesideInviteCard(bodyText: noEvent, subject: "Quick chat"))
    }
}
