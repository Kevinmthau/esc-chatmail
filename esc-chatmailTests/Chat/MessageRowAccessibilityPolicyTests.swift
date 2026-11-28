import XCTest
@testable import esc_chatmail

/// What a transcript row says on its lead element before that element's label (architecture
/// review 2026-11, gap-accessibility-architecture#1). In the default plan and in
/// `Mac.xctestplan`: the Mac's one-to-one rows have no avatar and no name, so the prefix is their
/// only direction cue.
///
/// HONEST SCOPE: these pin the policy. Where the prefix lands, and that every control stays its
/// own element, is read from the iOS accessibility tree in `MessageRowAccessibilityHostedTests`;
/// the Mac's tree cannot be read in its test host, and VoiceOver has not been heard.
final class MessageRowAccessibilityPolicyTests: XCTestCase {
    /// A row of someone else's names them whether or not the row draws a name or an avatar:
    /// a mid-run row of a Mac one-to-one chat draws neither.
    ///
    /// Revert-check: returning nil for a row that is not the user's in
    /// `MessageRowAccessibilityPolicy.speaker` fails this.
    func testSpeaker_someoneElsesRow_namesTheSender() {
        XCTAssertEqual(
            MessageRowAccessibilityPolicy.speaker(
                isFromMe: false,
                loadedSenderName: "Alice Smith",
                headerSenderName: "Alice",
                senderEmail: "alice@example.com"
            ),
            "Alice Smith"
        )
    }

    /// The sender load answers the resolver's placeholder when it knows no name; that is no
    /// name, and the row says what it does know.
    ///
    /// Revert-check: dropping the `fallbackSenderName()` comparison in
    /// `MessageRowAccessibilityPolicy.speaker` fails this ("Unknown Sender").
    func testSpeaker_loadedPlaceholderName_isNoName() {
        XCTAssertEqual(
            MessageRowAccessibilityPolicy.speaker(
                isFromMe: false,
                loadedSenderName: PersonDisplayNameResolver.fallbackSenderName(),
                headerSenderName: nil,
                senderEmail: "noreply@service.example"
            ),
            "noreply@service.example"
        )
    }

    /// Before the sender load lands the row has the header's name, cleaned as the resolver
    /// cleans it, else the address.
    ///
    /// Revert-check: dropping `headerSenderName` from `MessageRowAccessibilityPolicy.speaker`
    /// fails the first assertion.
    func testSpeaker_beforeTheSenderLoad_fallsBackToTheHeaderNameThenTheAddress() {
        XCTAssertEqual(
            MessageRowAccessibilityPolicy.speaker(
                isFromMe: false,
                loadedSenderName: nil,
                headerSenderName: "Alice",
                senderEmail: "alice@example.com"
            ),
            "Alice"
        )
        XCTAssertEqual(
            MessageRowAccessibilityPolicy.speaker(
                isFromMe: false,
                loadedSenderName: "  ",
                headerSenderName: nil,
                senderEmail: "alice@example.com"
            ),
            "alice@example.com"
        )
        XCTAssertNil(
            MessageRowAccessibilityPolicy.speaker(
                isFromMe: false,
                loadedSenderName: nil,
                headerSenderName: nil,
                senderEmail: nil
            )
        )
    }

    /// A header name shaped like someone else's address is the sender's to choose and the app
    /// never shows it: the row says the real address instead.
    ///
    /// Revert-check: the trimmed `headerSenderName` in place of
    /// `PersonDisplayNameResolver.sanitizedExplicitDisplayName` in
    /// `MessageRowAccessibilityPolicy.speaker` fails this.
    func testSpeaker_addressShapedHeaderName_isNotSaid() {
        for header in ["security@chase.example", "Boss <boss@corp.example>"] {
            XCTAssertEqual(
                MessageRowAccessibilityPolicy.speaker(
                    isFromMe: false,
                    loadedSenderName: nil,
                    headerSenderName: header,
                    senderEmail: "x@phish.example"
                ),
                "x@phish.example",
                header
            )
        }
    }

    /// The user's own row says "You" and its send state, then the time and the subject.
    ///
    /// Revert-check: the sender's name in place of "You" in
    /// `MessageRowAccessibilityPolicy.speaker`, or dropping `statusLabel` from
    /// `labelPrefix`, fails this.
    func testLabelPrefix_ownUnsentRow_saysYouNotSentTheTimeAndTheSubject() {
        let speaker = MessageRowAccessibilityPolicy.speaker(
            isFromMe: true,
            loadedSenderName: "Me Myself",
            headerSenderName: nil,
            senderEmail: "me@example.com"
        )

        XCTAssertEqual(
            MessageRowAccessibilityPolicy.labelPrefix(
                speaker: speaker,
                statusLabel: MessageSendStatusLinePolicy.Line.notSent.label,
                time: "2:41 PM",
                subject: "Re: Plans"
            ),
            "You, Not sent, 2:41 PM, Re: Plans"
        )
    }

    /// A part the row does not have, or has blank, is left out, never said as an empty part
    /// between commas.
    ///
    /// Revert-check: deleting `.filter { !$0.isEmpty }` from
    /// `MessageRowAccessibilityPolicy.labelPrefix` fails the blank cases.
    func testLabelPrefix_leavesOutMissingAndBlankParts() {
        XCTAssertEqual(
            MessageRowAccessibilityPolicy.labelPrefix(speaker: "Alice", statusLabel: nil, time: "Yesterday", subject: nil),
            "Alice, Yesterday"
        )
        XCTAssertEqual(
            MessageRowAccessibilityPolicy.labelPrefix(speaker: nil, statusLabel: nil, time: nil, subject: "Plans"),
            "Plans"
        )
        XCTAssertEqual(
            MessageRowAccessibilityPolicy.labelPrefix(speaker: "Alice", statusLabel: "", time: "Yesterday", subject: "  "),
            "Alice, Yesterday"
        )
        XCTAssertEqual(
            MessageRowAccessibilityPolicy.labelPrefix(speaker: "", statusLabel: nil, time: nil, subject: nil),
            ""
        )
    }
}
