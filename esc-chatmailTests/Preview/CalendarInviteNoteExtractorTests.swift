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
    /// and `eventBlockPhrases` fails the first case, "you have been invited to" from
    /// `eventBlockPhrases` the third, and "has accepted this invitation" the fourth.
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
    /// Revert-check: removing the event-title comparison in `isEventBlockLine` fails the first
    /// case (its note then runs on to the date line, "Team offsite" included);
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
}
