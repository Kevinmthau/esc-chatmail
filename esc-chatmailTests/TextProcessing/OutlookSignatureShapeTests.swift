import XCTest
@testable import esc_chatmail

/// Two signatures from Outlook with no sign-off that the bubble kept whole (reported 2026-12-30,
/// build 863; names and numbers changed), as HTML, as plain text and in the list line. What the same
/// evidence must leave in a message is in `OwnNameSignatureLimitsTests`.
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

    /// Revert-check: `SignatureSender.asSigned` answering the sender as it is, or
    /// `signatureBuildingRowPattern` or `signatureMailCodeAddressPattern` out of `isFieldUnderOwnName`,
    /// each fails this.
    func testBankSignature_shortFirstNameAndTwoAddresses_goes() {
        let disclaimer = "<hr><p>This message, and any attachments, is for the intended recipient(s) only, may contain "
            + "information that is privileged, confidential and/or proprietary. If you are not the intended "
            + "recipient, please delete this message.</p>"
        assertBubble(html(["Hi Kevin,", "Happy New Year!", ""] + Self.bank) + disclaimer, Self.jeffrey, "Happy New Year!")
        assertBubble(html(["Hi Kevin,", "Happy New Year!", ""] + Self.bank), Self.jeffrey, "Happy New Year!")
    }

    /// Revert-check: `signatureChineseAddressPattern` or `signatureNamedPhoneLabelPattern` out of
    /// `isFieldUnderOwnName`, `SignatureSender.rowAfterItsBar` answering nil, or, for the logo,
    /// `removeLogo(above:in:body:sender:)` doing nothing, each fails this.
    func testRuleUnderTheOwnName_endsTheMessageAtTheName_withItsLogo() throws {
        let body = html(["Hi Kevin,", "Happy New Year to you too.", "", Self.logo] + Self.taipei)
        assertBubble(body, Self.sandy, "Happy New Year to you too.")
        let cleaned = try XCTUnwrap(EmailDOMQuoteRemover.removeQuotes(from: body, sender: Self.sandy))
        XCTAssertFalse(cleaned.contains("<img"), cleaned)
    }

    /// The bank's goes by the sender's own address under the name, the other by the line of dashes.
    ///
    /// Revert-check: `PlainTextSignatureRemover.signatureTopAtOwnName` answering nil fails both, its
    /// `ownNameOverDashes` answering nil the second, and `rowsAreJoined` false there the first.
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

    // MARK: - The forms of the name

    /// The header's number is left out, and a bar parts the name from what the header has in brackets.
    ///
    /// Revert-check: `tokens[0] = unnumbered` in `SignatureSender.nameEvidence(from:)` for the first,
    /// and `rowAfterItsBar` answering nil for the two after it.
    func testIsOwnNameRow_numberedAndBracketedHeader_namesTheRow() {
        for (row, header) in [
            ("Sandy Lin", "Sandy1 Lin"), ("林小明 | Sandy Lin", "Sandy1 Lin(林小明_Example)"),
            ("EXAMPLE | Sandy Lin", "Sandy Lin [Example]"), ("Sandy Lin | 林小明", "Sandy1 Lin")
        ] {
            XCTAssertTrue(SignatureSender(displayName: header, address: nil).isOwnNameRow(row), row)
        }
        for (row, header) in [
            ("林小明 | Sandy Lin", "Sandy1 Lin"), ("Guest | Jane Smith", "Jane Smith"), ("Name | Jane Smith", "Jane Smith (Example)"),
            ("Approved 林小明 | Sandy Lin", "Sandy1 Lin(林小明_Example)"), ("林小明 | Example | Sandy Lin", "Sandy1 Lin(林小明_Example)"),
            (" | Sandy Lin", "Sandy1 Lin(林小明_Example)"), ("Jeff Palmer", "Palmer, Jeffrey"), ("Smith", "Jane Smith")
        ] {
            XCTAssertFalse(SignatureSender(displayName: header, address: nil).isOwnNameRow(row), row)
        }
    }

    /// Two headers that differ in their brackets alone read a row differently, so no cache may take one
    /// for the other.
    ///
    /// Revert-check: `bracketedWords` left out of `cacheKeyComponent`.
    func testBracketedWords_areInEqualityAndTheCacheKey() {
        let plain = SignatureSender(displayName: "Sandy Lin", address: "sandy@example.com")
        let bracketed = SignatureSender(displayName: "Sandy Lin(林小明_Example)", address: "sandy@example.com")
        XCTAssertEqual(bracketed.bracketedWords, ["林小明", "example"])
        XCTAssertNotEqual(plain, bracketed)
        XCTAssertNotEqual(plain.cacheKeyComponent, bracketed.cacheKeyComponent)
        XCTAssertEqual(bracketed, SignatureSender(displayName: "Sandy Lin [EXAMPLE] (林小明)", address: "sandy@example.com"))
        // No name, no brackets: the sender is still no evidence.
        XCTAssertEqual(SignatureSender(displayName: "Sandy (Example)", address: nil), .unknown)
    }

    /// A shortened first name, either way round, over the sender's own address.
    ///
    /// Revert-check: each guard of `SignatureSender.isShortForm` fails a row of the second list,
    /// `standsOverOwnAddress` left out of `asSigned` the two after it, and each of the two tests that
    /// end its look one of the last two.
    func testAsSigned_shortFirstNameOverTheOwnAddress_isTheSender() {
        func signs(_ rows: [String], _ header: String) -> Bool {
            let sender = SignatureSender(displayName: header, address: "own@example.com")
            let signed = sender.asSigned(in: 0...(rows.count - 1), text: { rows[$0] }, holdsOwnAddress: {
                rows[$0].contains("@") ? sender.holdsOwnAddress(rows[$0]) : nil
            })
            return signed.isOwnNameRow(rows[0])
        }
        for (row, header) in [
            ("Jeff Palmer, CFA", "Palmer, Jeffrey"), ("Jeffrey Palmer", "Jeff Palmer"), ("Jeff A. Palmer | own@example.com", "Jeffrey Palmer")
        ] {
            XCTAssertTrue(signs([row, "Director", "212-555-0142", "own@example.com"], header), row)
        }
        for (row, header) in [
            ("Paula Palmer", "Paul Palmer"), ("Bill Palmer", "William Palmer"), ("Jeff Parker", "Jeffrey Palmer"),
            ("Je Palmer", "Jeffrey Palmer"), ("Mary Palmer", "Mary-Jane Palmer")
        ] {
            XCTAssertFalse(signs([row, "Director", "212-555-0142", "own@example.com"], header), row)
        }
        // The header's own form still names a row.
        let sender = SignatureSender(displayName: "Jeffrey Palmer", address: "own@example.com")
        let rows = ["Jeff Palmer", "own@example.com"]
        let signed = sender.asSigned(in: 0...1, text: { rows[$0] }, holdsOwnAddress: { $0 == 1 ? true : nil })
        XCTAssertTrue(signed.isOwnNameRow("Jeffrey Palmer") && signed.isOwnNameRow("Jeff Palmer"))
        XCTAssertFalse(sender.isOwnNameRow("Jeff Palmer"))

        XCTAssertFalse(signs(["Jeff Palmer", "212-555-0142", "other@example.com", "own@example.com"], "Jeffrey Palmer"))
        XCTAssertFalse(signs(["Jeff Palmer", "Director", "212-555-0142"], "Jeffrey Palmer"))
        // Another block, signed below: by the whole name, or under a closing.
        XCTAssertFalse(signs(["Jeff Palmer", "212-555-0142", "Jeffrey Palmer", "own@example.com"], "Jeffrey Palmer"))
        XCTAssertFalse(signs(["Jeff Palmer", "212-555-0142", "Thanks,", "own@example.com"], "Jeffrey Palmer"))
    }

    // MARK: - The rows only the name places

    /// Each kind of row as the two signatures write it, and what is written almost so.
    ///
    /// Revert-check: each pattern of `isFieldUnderOwnName`, made wider, fails a row of the second list.
    func testIsFieldUnderOwnName_readsEachRowExactly() {
        func isField(_ row: String, over below: String? = nil) -> Bool {
            EmailDOMQuoteRemover.isFieldUnderOwnName(row, links: [], over: below)
        }
        for row in [
            "NY5-529-04-10, 300 Example Road, Melville, NY 11747", "CA5-705-08-10, 12 Broadway, Los Angeles, CA 90001-1234",
            "DID: +886.2.5555.5002", "DDI: 020 7946 0958", "Taiwan M: +886.955.555.002", "US T: 212-555-0142",
            "台北巿北投區範例街76號", "台北市北投區範例路二段5巷3弄76號5樓", "新北市板橋區範例大道12-1號"
        ] {
            XCTAssertTrue(isField(row), row)
        }
        for row in [
            "WO26-0412, 12 Elm Street, Sonoma, CA 95476", "NY5-529-04, 300 Example Road, Melville, NY 11747",
            "Send NY5-529-04-10, 300 Example Road, Melville, NY 11747", "Bob M: +886.955.555.002", "Driver Mobile: 212-555-0143",
            "DID: 4821", "DID: +886.2.5555.5002, ask for Bob", "1月5號", "訂單4821號", "請送到台北市北投區範例街76號", "範例街76號見",
            "Appointment: Dr. Lee, January 5, 10 AM"
        ] {
            XCTAssertFalse(isField(row), row)
        }

        let city = "New York, NY 10036"
        XCTAssertTrue(isField("One Example Park, Floor 47", over: city))
        XCTAssertTrue(isField("Three Example Center, 5th Floor", over: "Sonoma, CA 95476"))
        for row in ["Example Hall, Room 204", "Monday at 3pm, Room 204", "100 Example Street, Suite 500", "One Example Park"] {
            XCTAssertFalse(isField(row, over: city), row)
        }
        XCTAssertFalse(isField("One Example Park, Floor 47", over: "See you there"))
        XCTAssertFalse(isField("One Example Park, Floor 47"))
    }

    /// A phone row that dials its number is the phone row it is; a row that links to a page is the author's.
    ///
    /// Revert-check: the two tests of `targets` in `isFieldUnderOwnName`.
    func testIsFieldUnderOwnName_linkedRow_isAFieldOnlyWhereItDials() {
        func isField(_ row: String, _ target: String) -> Bool {
            EmailDOMQuoteRemover.isFieldUnderOwnName(row, links: [EmailDOMQuoteRemover.VisibleLineLink(rawTarget: target, text: row)], over: nil)
        }
        XCTAssertTrue(isField("DID: +886.2.5555.5002", "tel:+886255555002"))
        XCTAssertFalse(isField("DID: +886.2.5555.5002", "https://pay.example.com/inv/4821"))
        XCTAssertFalse(isField("台北市北投區範例街76號", "https://maps.example.com/q/76"))
    }

    // MARK: - Around the signature

    /// Under a sign-off the name stays, as it does with no line of dashes, and a photo stays.
    ///
    /// Revert-check: `removeLogo` without its tests of the picture fails the photo above the name.
    /// HONEST SCOPE: the signed name and the photo below pin what the scan does by itself.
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
    /// HONEST SCOPE: a line of dashes has no route of its own here, so this pins the scan alone; it
    /// failed while there was one (commit c765fe13).
    func testRuleUnderTheOwnName_withAFirmOverTheName_goesFromTheFirm() {
        let rows = ["Hi Kevin,", "Done.", "Thanks,", "Jane", "Example Partners LLC", "Jane Smith", Self.rule, "Director",
                    "Tel: 212-555-0142", "jane@example.com"]
        let preview = MessageProcessor.deriveHTMLChatPreview(from: html(rows), sender: Self.jane)
        XCTAssertEqual(preview?.contains("Example Partners"), false, preview ?? "nil")
        XCTAssertEqual(preview?.contains("Jane"), true, preview ?? "nil")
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
