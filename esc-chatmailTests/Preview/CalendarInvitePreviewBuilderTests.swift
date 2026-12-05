import XCTest
@testable import esc_chatmail

final class CalendarInvitePreviewBuilderTests: XCTestCase {
    private let sut = CalendarInvitePreviewBuilder()

    func testBuildPreview_extractsGoogleCalendarInvitationSummary() {
        let html = """
        <!DOCTYPE html>
        <html>
        <body>
            <div>Invitation from Google Calendar</div>
            <div>SAB Class observation</div>
            <div>When</div>
            <div>Friday Apr 24, 2026 • 5:30pm – 6:30pm (Eastern Time - New York)</div>
            <div>Guests</div>
            <div>kmthau@gmail.com</div>
            <div>Reply for kmthau@gmail.com</div>
        </body>
        </html>
        """

        let result = sut.buildPreview(
            canonicalHTML: html,
            bodyText: """
            Invitation from Google Calendar
            SAB Class observation
            When
            Friday Apr 24, 2026 • 5:30pm – 6:30pm (Eastern Time - New York)
            Guests
            kmthau@gmail.com
            Reply for kmthau@gmail.com
            """,
            cleanedSnippet: "Invitation: SAB Class observation @ Fri Apr 24, 2026 5:30pm - 6:30pm (EDT)",
            senderName: "Google Calendar",
            senderEmail: "calendar-notification@google.com",
            subject: "Invitation: SAB Class observation @ Fri Apr 24, 2026 5:30pm - 6:30pm (EDT)"
        )

        XCTAssertEqual(result?.title, "SAB Class observation")
        XCTAssertEqual(result?.monthSymbol, "APR")
        XCTAssertEqual(result?.dayNumber, "24")
        XCTAssertEqual(result?.weekdaySymbol, "FRI")
        XCTAssertEqual(result?.status, "Invitation")
        XCTAssertEqual(result?.sourceLabel, "Google Calendar")
        XCTAssertEqual(result?.actionLabel, "Open invite")
        XCTAssertNil(result?.locationLine)
    }

    func testBuildPreview_extractsMeetLocationAndOrganizer() {
        let html = """
        <!DOCTYPE html>
        <html>
        <body>
            <div>Invitation from Google Calendar</div>
            <div>Board sync</div>
            <div>When</div>
            <div>Monday May 5, 2026 • 9:00am – 9:30am (Eastern Time - New York)</div>
            <div>Where</div>
            <div>https://meet.google.com/abc-defg-hij</div>
        </body>
        </html>
        """

        let result = sut.buildPreview(
            canonicalHTML: html,
            bodyText: """
            Invitation from Google Calendar
            Board sync
            When
            Monday May 5, 2026 • 9:00am – 9:30am (Eastern Time - New York)
            Where
            https://meet.google.com/abc-defg-hij
            """,
            cleanedSnippet: nil,
            senderName: "Brynn",
            senderEmail: "brynn@example.com",
            subject: "Updated invitation: Board sync @ Mon May 5, 2026 9:00am - 9:30am (EDT)"
        )

        XCTAssertEqual(result?.title, "Board sync")
        XCTAssertEqual(result?.status, "Updated")
        XCTAssertEqual(result?.locationLine, "Google Meet")
        XCTAssertEqual(result?.organizerLine, "Hosted by Brynn")
    }

    /// The organizer's "Email guests" mail puts a note above the event block, and the note's
    /// lines come first. The card's time and date tile are the event's, not a line of the note a
    /// date was found in: it showed "Hi, A gentle reminder of our sc…" as the time, on a tile of
    /// the day the card was built.
    ///
    /// Revert-check: removing the `CalendarInviteSignals.startsWithEventDate` pass in
    /// `CalendarInvitePreviewBuilder.resolvedWhenLine` fails this: the note's second line holds
    /// a weekday and a time (`CalendarInviteSignals.containsDateTimeSignal`), so it is taken
    /// whatever the data detector reads in "this afternoon".
    func testBuildPreview_noteAboveEventBlock_takesTheEventsOwnDateLine() {
        let html = """
        <!DOCTYPE html>
        <html>
        <body>
            <div>Hi,<br>A gentle reminder of our scheduled meeting this afternoon.</div>
            <div>Moved from Wednesday at 3:00pm, as agreed.</div>
            <div>rgds<br>Sam</div>
            <table><tr><td>
                <a href="https://meet.google.com/abc-defg-hij">Join with Google Meet</a>
                <div>Meeting link</div>
                <div>meet.google.com/abc-defg-hij</div>
                <div>Steering Committee - Weekly Update</div>
                <div>Thursday Dec 3, 2026 ⋅ 4:30pm – 4:55pm (Central European Time - Berlin)</div>
                <div>Guests</div>
                <div>guest@example.com</div>
            </td></tr></table>
        </body>
        </html>
        """

        let result = sut.buildPreview(
            canonicalHTML: html,
            bodyText: """
            Hi,
            A gentle reminder of our scheduled meeting this afternoon.
            Moved from Wednesday at 3:00pm, as agreed.

            rgds
            Sam

            Join with Google Meet
            https://meet.google.com/abc-defg-hij
            Steering Committee - Weekly Update
            Thursday Dec 3, 2026 ⋅ 4:30pm – 4:55pm (Central European Time - Berlin)
            Guests
            guest@example.com
            """,
            cleanedSnippet: "Hi, A gentle reminder of our scheduled meeting this afternoon. Moved from Wednesday at 3:00pm, as agreed.",
            senderName: "Sam Organizer",
            senderEmail: "sam@example.com",
            subject: "Steering Committee - Weekly Update"
        )

        XCTAssertEqual(result?.title, "Steering Committee - Weekly Update")
        XCTAssertEqual(
            result?.dateTimeLine,
            "Thursday Dec 3, 2026 • 4:30pm – 4:55pm (Central European Time - Berlin)"
        )
        XCTAssertEqual(result?.monthSymbol, "DEC")
        XCTAssertEqual(result?.dayNumber, "3")
        XCTAssertEqual(result?.weekdaySymbol, "THU")
        XCTAssertEqual(result?.locationLine, "Google Meet")
        XCTAssertEqual(result?.organizerLine, "Hosted by Sam Organizer")
    }

    func testBuildPreview_markerWithoutInviteStructure_isNil() {
        for body in [
            "Google Calendar product update. Tuesday at 11am.",
            "Meet tomorrow at 3pm: https://meet.google.com/abc-defg-hij",
            "Offer ends Friday. Please reply for details."
        ] {
            XCTAssertNil(sut.buildPreview(canonicalHTML: "<p>\(body)</p>", bodyText: body,
                                          senderEmail: nil, subject: "Update"), body)
        }
    }

    func testBuildPreview_inviteDatedBySubjectOnly_keepsCard() {
        let result = sut.buildPreview(canonicalHTML: "<p>Google Calendar</p><p>Besprechung</p>",
                                      bodyText: "Google Calendar\nBesprechung", senderEmail: nil,
                                      subject: "Einladung: Besprechung @ Friday Apr 24, 2026 5:30pm")
        XCTAssertEqual(result?.dayNumber, "24")
    }

    // Output identity only: the deduplication optimization does not change the card.
    func testBuildPreview_longRepeatedBodyAboveInviteBlock_buildsSameCard() {
        let event = "Google Calendar\nMeeting\nWhen\nFriday Apr 24, 2026 5:30pm\nGuests\nguest@example.com"
        let repeated = (0..<2000).map { "Note \($0 % 1000) it’s synthetic" }.joined(separator: "\n")
        let subject = "Invitation: Meeting @ Friday Apr 24, 2026 5:30pm"
        let expected = sut.buildPreview(canonicalHTML: "", bodyText: event, senderEmail: nil, subject: subject)
        let actual = sut.buildPreview(canonicalHTML: "", bodyText: repeated + "\n" + event, senderEmail: nil, subject: subject)
        XCTAssertNotNil(actual)
        XCTAssertEqual(actual, expected)
    }

    func testCanBuildPreview_matchesBuildPreviewAvailability() {
        let inviteHTML = """
        <!DOCTYPE html>
        <html>
        <body>
            <div>Invitation from Google Calendar</div>
            <div>SAB Class observation</div>
            <div>When</div>
            <div>Friday Apr 24, 2026 • 5:30pm – 6:30pm (Eastern Time - New York)</div>
            <div>Guests</div>
            <div>kmthau@gmail.com</div>
            <div>Reply for kmthau@gmail.com</div>
        </body>
        </html>
        """
        let plainHTML = """
        <html><body><p>Lunch tomorrow?</p></body></html>
        """

        for (html, subject) in [
            (inviteHTML, "Invitation: SAB Class observation @ Fri Apr 24, 2026 5:30pm - 6:30pm (EDT)"),
            (plainHTML, "Lunch"),
            ("<p>Meet tomorrow at 3pm: https://meet.google.com/abc-defg-hij</p>", "Meeting")
        ] {
            let canBuild = sut.canBuildPreview(
                canonicalHTML: html,
                bodyText: nil,
                cleanedSnippet: nil,
                subject: subject
            )
            let built = sut.buildPreview(
                canonicalHTML: html,
                bodyText: nil,
                cleanedSnippet: nil,
                senderName: nil,
                senderEmail: nil,
                subject: subject
            )

            XCTAssertEqual(canBuild, built != nil, "canBuildPreview must mirror buildPreview for subject: \(subject)")
        }
    }
}
