import XCTest
@testable import esc_chatmail

/// Two signatures from Outlook with no sign-off that the bubble kept whole (reported 2026-12-30,
/// build 863; names and numbers changed), as HTML, as plain text and in the list line.
final class OutlookSignatureShapeTests: XCTestCase {

    private static let jeffrey = SignatureSender(displayName: "\"Palmer, Jeffrey\"", address: "jeffrey.palmer@example.com")
    private static let sandy = SignatureSender(displayName: "Sandy1 Lin(林小明_Example)", address: "sandy1_lin@example.com")
    private static let jane = SignatureSender(displayName: "Jane Smith", address: "jane@example.com")
    private static let rule = String(repeating: "-", count: 46)
    private static let logo =
        #"<a href="https://www.example.com/"><img src="cid:image001" width="90" height="30"></a>"#

    private static let bank = [
        "Jeff Palmer, CFA", "Senior Vice President", "Private Client Manager", "",
        "Example Bank Private Bank", "One Example Park, Floor 47", "New York, NY 10036",
        "T: 212-555-0127 | M: 917.555.0177 | F: 704.555.0165", "jeffrey.palmer@example.com", "",
        "Office of Supervisory Jurisdiction", "Example Lynch, Pierce, Rowe & Smith Incorporated",
        "NY5-529-04-10, 300 Example Road, Melville, NY 11747", "T: 212-555-0176"
    ]

    private static let taipei = [
        "林小明 | Sandy Lin", rule, "Tel: +886.2.5555.9001 EXT:35002", "DID: +886.2.5555.5002",
        "Taiwan M: +886.955.555.002", "5F, No. 76, Example St.,Beitou District, Taipei City, Taiwan 112",
        "台北巿北投區範例街76號", "www.example.com"
    ]

    // MARK: - The two reports

    /// Revert-check: `isFirstName(_:theSameAs:)` answering plain equality,
    /// `isBuildingRow(_:overCityRow:)` answering false, or `signatureMailCodeAddressPattern` out of
    /// `isSignaturePostalLine` each fails this.
    func testBankSignature_shortFirstNameAndTwoAddresses_goes() {
        let disclaimer = "<hr><p>This message, and any attachments, is for the intended recipient(s) only, may contain "
            + "information that is privileged, confidential and/or proprietary. If you are not the intended "
            + "recipient, please delete this message.</p>"
        assertBubble(html(["Hi Kevin,", "Happy New Year!", ""] + Self.bank) + disclaimer, Self.jeffrey, "Happy New Year!")
        assertBubble(html(["Hi Kevin,", "Happy New Year!", ""] + Self.bank), Self.jeffrey, "Happy New Year!")
    }

    /// Revert-check: `signatureTopOverRule` answering nil fails this.
    func testRuleUnderTheOwnName_endsTheMessageAtTheName_withItsLogo() throws {
        let body = html(["Hi Kevin,", "Happy New Year to you too.", "", Self.logo] + Self.taipei)
        assertBubble(body, Self.sandy, "Happy New Year to you too.")
        let cleaned = try XCTUnwrap(EmailDOMQuoteRemover.removeQuotes(from: body, sender: Self.sandy))
        XCTAssertFalse(cleaned.contains("<img"), cleaned)
    }

    func testPlainText_bothSignatures_go() {
        for (sender, last, rows) in [
            (Self.jeffrey, "Happy New Year!", Self.bank), (Self.sandy, "Happy New Year to you too.", Self.taipei)
        ] {
            let text = (["Hi Kevin,", "", last, ""] + rows).joined(separator: "\n")
            let result = ChatBubbleTextProcessor.plainTextOnlyFallback(from: text, sender: sender)
            XCTAssertEqual(result.mainText?.hasSuffix(last), true, result.mainText ?? "nil")
            XCTAssertEqual(result.listLine, "Hi Kevin, " + last)
        }
    }

    // MARK: - What the new evidence does not take

    /// Revert-check: the two-letter floor in `isFirstName(_:theSameAs:)` fails "Paula", and
    /// `rowAfterItsOneBar` without its label test fails "Name |".
    func testOwnNameRow_shortNumberedAndBarredForms() {
        func isOwn(_ row: String, _ header: String) -> Bool {
            SignatureSender(displayName: header, address: nil).isOwnNameRow(row)
        }
        for (row, header) in [
            ("Jeff Palmer, CFA", "Palmer, Jeffrey"), ("Jeffrey Palmer", "Jeff Palmer"), ("Sandy Lin", "Sandy1 Lin"),
            ("林小明 | Sandy Lin", "Sandy1 Lin(林小明_Example)"), ("Sandy Lin | 林小明", "Sandy1 Lin")
        ] {
            XCTAssertTrue(isOwn(row, header), row)
        }
        for (row, header) in [
            ("Paula Palmer", "Paul Palmer"), ("Bill Palmer", "William Palmer"), ("Jeff Parker", "Jeffrey Palmer"),
            ("Je Palmer", "Jeffrey Palmer"), ("Name | Jane Smith", "Jane Smith"), ("Attendee: | Jane Smith", "Jane Smith"),
            ("Call me | Jane Smith", "Jane Smith"), ("Lunch | Dinner | Jane Smith", "Jane Smith"), ("Smith", "Jane Smith")
        ] {
            XCTAssertFalse(isOwn(row, header), row)
        }
    }

    /// A line of dashes also parts what an author or a business writes from the name over it.
    ///
    /// Revert-check: in `signatureTopOverRule`, `isRowUnderRule` answering true fails the order and
    /// the typed note, no `hasRepeatedContactRecords` the two people, and no lead-in test the card.
    func testRuleUnderTheOwnName_overAnythingButASignature_changesNothing() throws {
        let contacts = ["jane@example.com", "212-555-0142"]
        let kept: [[String]] = [
            ["Thank you.", "Jane Smith", Self.rule, "12 Elm Street", "Order #4821", "Total: $38.50"] + contacts,
            ["Thank you.", "Jane Smith", Self.rule, "Order #4821 - 12 Elm Street"] + contacts,
            ["See you soon.", "Jane Smith", Self.rule, "Appointment: Dr. Lee, January 5, 10:30 AM"] + contacts,
            ["Thank you.", "Jane Smith", Self.rule, "#4821", "$38.50"] + contacts,
            ["謝謝。", "Jane Smith", Self.rule, "訂單 4821"] + contacts,
            ["See below.", "Jane Smith", Self.rule, "jane@example.com", "please bring the blue folder", "212-555-0142"],
            ["Both can sign.", "Jane Smith", Self.rule] + contacts + ["Bob Jones", "bob@example.com", "212-555-0143"],
            ["My card:", "Jane Smith", Self.rule] + contacts
        ]
        for rows in kept {
            let body = html(rows)
            XCTAssertEqual(
                EmailDOMQuoteRemover.removeQuotes(from: body, sender: Self.jane),
                EmailDOMQuoteRemover.removeQuotes(from: body, sender: .unknown), rows.joined(separator: " / ")
            )
            XCTAssertTrue(
                MessageProcessor.deriveHTMLChatPreview(from: body, sender: Self.jane)?.contains("Jane Smith") == true, rows[0]
            )
        }
    }

    /// Under a sign-off the name stays, as it does with no line of dashes, and a photo stays.
    ///
    /// Revert-check: `signatureTopOverRule` answering the name's row under a sign-off fails the first.
    func testRuleUnderTheOwnName_keepsASignedNameAndAPhoto() throws {
        let signature = ["Jane Smith", Self.rule, "jane@example.com", "212-555-0142"]
        let signed = MessageProcessor.deriveHTMLChatPreview(from: html(["Hi Kevin,", "Done.", "Thanks,"] + signature), sender: Self.jane)
        XCTAssertEqual(signed?.hasSuffix("Jane Smith"), true, signed ?? "nil")

        let photo = #"<img src="cid:photo" width="800" height="600">"#
        for rows in [["See the photo.", photo] + signature, ["See the photo."] + signature + [photo]] {
            let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html(rows), sender: Self.jane)
            XCTAssertEqual(cleaned?.contains("cid:photo"), true, cleaned ?? "nil")
        }
    }

    /// The sender only adds a removal: what the scorer cuts above the name with no sender still goes
    /// (code review of PR 773, where a "-- " over the name stayed in the bubble).
    ///
    /// Revert-check: `removeSignature` answering the cut at the name without comparing the two.
    func testPlainText_whatStandsBetweenTheMessageAndTheName_stillGoes() {
        let signature = ["Jane Smith", "Director", "Example Corp", "Tel: 212-555-0142", "Email: jane@example.com"]
        for above in ["-- ", "_______________", Self.rule, "[cid:image001.png@01D]", "Sent from my iPhone", "Example Partners LLC"] {
            let text = (["Hi Kevin,", "", "The report is attached.", "", above] + signature).joined(separator: "\n")
            for sender in [Self.jane, .unknown] {
                let result = ChatBubbleTextProcessor.plainTextOnlyFallback(from: text, sender: sender)
                XCTAssertEqual(result.mainText?.hasSuffix("The report is attached."), true, "\(above): \(result.mainText ?? "nil")")
                XCTAssertEqual(result.listLine, "Hi Kevin, The report is attached.", above)
            }
        }
    }

    /// The same in HTML: a firm's row over the name goes as it does with no line of dashes.
    ///
    /// Revert-check: `truncateTrailingContactSignature` taking the line of dashes without asking
    /// where the sender's own scan starts the signature.
    func testRuleUnderTheOwnName_withAFirmOverTheName_goesFromTheFirm() {
        let rows = ["Hi Kevin,", "Done.", "Thanks,", "Jane", "Example Partners LLC", "Jane Smith", Self.rule, "Director",
                    "Tel: 212-555-0142", "jane@example.com"]
        let preview = MessageProcessor.deriveHTMLChatPreview(from: html(rows), sender: Self.jane)
        XCTAssertEqual(preview?.contains("Example Partners"), false, preview ?? "nil")
        XCTAssertEqual(preview?.contains("Jane"), true, preview ?? "nil")
    }

    /// The name is looked for no further up than the scan reads, so the range it hands on is bounded
    /// however many blank rows a sender puts between the two.
    ///
    /// Revert-check: `signatureTopOverRule` looking for the name up to the first row.
    func testRuleUnderTheOwnName_nameFarAboveTheRule_isNotIt() {
        func top(blankRows: Int) -> Int? {
            let rows = ["Jane Smith"] + Array(repeating: "", count: blankRows) + [Self.rule, "jane@example.com", "212-555-0142"]
            return EmailDOMQuoteRemover.signatureTopOverRule(
                lastNonEmpty: rows.count - 1, sender: Self.jane, text: { rows[$0] },
                isContact: { EmailDOMQuoteRemover.isTrailingSignatureContactLine(rows[$0]) }
            )
        }
        XCTAssertEqual(top(blankRows: 2), 0)
        XCTAssertNil(top(blankRows: 200))
    }

    /// Revert-check: `isBuildingRow(_:overCityRow:)` without its row below fails the third, and
    /// `signatureMailCodeAddressPattern` out of `isSignaturePostalLine` the mail code's row.
    func testAddressRows_readOnlyAsWholeRows() {
        func isBuilding(_ rows: [String]) -> Bool {
            EmailDOMQuoteRemover.isBuildingRow(rows[0], overCityRow: rows[1])
        }
        XCTAssertTrue(isBuilding(["One Example Park, Floor 47", "New York, NY 10036"]))
        XCTAssertTrue(isBuilding(["Example Tower, 5th Floor", "Sonoma, CA 95476"]))
        XCTAssertFalse(isBuilding(["Example Hall, Room 204", "See you there"]))
        XCTAssertFalse(isBuilding(["meet at Example Park, Floor 47", "New York, NY 10036"]))
        XCTAssertTrue(EmailDOMQuoteRemover.isTrailingSignatureContactLine("NY5-529-04-10, 300 Example Road, Melville, NY 11747"))
        XCTAssertFalse(EmailDOMQuoteRemover.isTrailingSignatureContactLine("Send NY5-529-04-10, 300 Example Road, Melville, NY 11747"))
    }

    // MARK: - Helpers

    private func html(_ rows: [String]) -> String {
        #"<html><body><div class="WordSection1">"#
            + rows.map { "<p class=\"MsoNormal\">\($0.isEmpty ? "&nbsp;" : $0)</p>" }.joined() + "</div></body></html>"
    }

    private func assertBubble(
        _ html: String, _ sender: SignatureSender, _ last: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        let preview = MessageProcessor.deriveHTMLChatPreview(from: html, sender: sender)
        XCTAssertEqual(preview?.hasSuffix(last), true, preview ?? "nil", file: file, line: line)
        let listLine = MessageProcessor.deriveHTMLCleanedSnippet(from: html, sender: sender)
        XCTAssertEqual(listLine, "Hi Kevin, " + last, file: file, line: line)
    }
}
