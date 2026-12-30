import XCTest
@testable import esc_chatmail

/// What the sender's own name must leave in the message: what an author or a business types under
/// it, beside it or above it, and what the shape rules removed before it was asked.
///
/// Each case is an email the second review of PR 773 (2026-12-30) found read wrongly by a rule that
/// was wider than the two signatures it was written for (`OutlookSignatureShapeTests`). All names,
/// addresses and numbers are invented.
final class OwnNameSignatureLimitsTests: XCTestCase {

    private static let jane = SignatureSender(displayName: "Jane Smith", address: "jane@example.com")
    private static let harbor = SignatureSender(displayName: "Harbor Dental", address: "office@harbordental.example.com")
    private static let sandy = SignatureSender(displayName: "Sandy1 Lin(林小明_Example)", address: "sandy1_lin@example.com")
    private static let rule = String(repeating: "-", count: 46)

    // MARK: - Under the name and a line of dashes

    /// A business sets off what it writes for with the same line. A figure, a link to a page, an
    /// address that is not the sender's, a postscript and a long row are the message.
    ///
    /// The sender's own address among the contact rows changes nothing, in the list line either.
    ///
    /// Revert-check: `isFieldUnderOwnName` in `EmailDOMQuoteRemover+Signatures.swift` answering true
    /// fails the rows with a figure, `isSenderBracketField` answering true the others, and
    /// `removeSignatureForListLine` asking `removeSignature` with the sender the list line.
    func testRowUnderTheNameAndALineOfDashes_thatIsTheMessage_stays() {
        let rows = [
            "Appointment: Dr. Lee, January 5, 10 AM", "Order 4821 - 12 Elm Street", "Invoice 20418, Suite 200",
            "St. Mary's Hall, January 5", "Pickup: 12 Elm Street, Friday 3 PM", "Deposit 450 USD, 12 Elm Street",
            "訂單4821號", "1月5號 上午10點", "請到3樓報到",
            "Driver: Bob Jones, 212-555-0143", "Driver Mobile: 212-555-0143",
            "Pay online: https://pay.example.com/inv/4821", "Reach Bob at bob@example.com", "P.P.S. Bring ID",
            "PLEASE ARRIVE FIFTEEN MINUTES EARLY AND BRING YOUR INSURANCE CARD AND A PHOTO ID",
            "내일 오후 회의 장소가 본사 대회의실로 변경되었으니 참석하시는 분들은 모두 정문 안내 데스크에서 방문증을 받아 주시기 바랍니다"
        ]
        for row in rows {
            for contacts in [["12 Oak Street", "212-555-0142"], ["212-555-0142", "office@harbordental.example.com"]] {
                assertKept(["Your visit is booked.", "Harbor Dental", Self.rule, row] + contacts, Self.harbor)
            }
        }
    }

    /// A row the author links to a page, where the extracted text no longer says so: the mail holds a
    /// picture, so the DOM scan alone decides.
    ///
    /// Revert-check: the test of `links` in `isSenderBracketField`.
    func testLinkedRowUnderTheNameAndALineOfDashes_stays() {
        let rows = ["Your lease is ready.", "Harbor Dental", Self.rule,
                    #"<a href="https://sign.example.com/d/8841">Review and sign</a>"#, "12 Oak Street", "212-555-0142"]
        let picture = #"<img src="cid:photo" width="800" height="600">"#
        let preview = MessageProcessor.deriveHTMLChatPreview(from: html([picture] + rows), sender: Self.harbor)
        XCTAssertEqual(preview?.contains("Review and sign"), true, preview ?? "nil")
        XCTAssertEqual(preview?.contains("212-555-0142"), true, preview ?? "nil")
    }

    /// More rows than a signature holds that no rule places: a menu, a class list.
    ///
    /// Revert-check: `takesBracketRow` without its count of the rows no rule places.
    func testManyRowsUnderTheNameAndALineOfDashes_stay() {
        let dishes = ["Roast chicken", "Garden salad", "Lemon tart", "Sparkling water", "Cheese board", "Fruit platter"]
        assertKept(["Here is the menu.", "Harbor Dental", Self.rule] + dishes + ["12 Oak Street", "212-555-0142"], Self.harbor)
    }

    /// A table with column headings is a record the author sets out, under dashes or not.
    ///
    /// Revert-check: `shouldPreserveContactTable` in `removeTrailingContactSignature`.
    func testContactTableUnderTheNameAndALineOfDashes_stays() {
        for cell in ["th", "td"] {
            let headings = ["Name", "Email", "Phone"].map { "<\(cell)>\($0)</\(cell)>" }.joined()
            let record = ["Bob Jones", "bob@example.com", "212-555-0142"].map { "<td>\($0)</td>" }.joined()
            let body = "<p>New patient request.</p><p>Harbor Dental</p><p>\(Self.rule)</p>"
                + "<table><tr>\(headings)</tr><tr>\(record)</tr></table>"
            let preview = MessageProcessor.deriveHTMLChatPreview(from: body, sender: Self.harbor)
            for kept in ["Harbor Dental", "Bob Jones", "bob@example.com", "212-555-0142"] {
                XCTAssertEqual(preview?.contains(kept), true, "\(cell): \(preview ?? "nil")")
            }
        }
    }

    /// Two people's records, where the first person's number stands in a row only the name places.
    ///
    /// Revert-check: `isFieldUnderOwnName` left out of what `hasRepeatedContactRecords` is told, in the
    /// DOM scan for HTML.
    func testTwoPeoplesRecords_theFirstWithADirectLine_stay() {
        let rows = ["Both of us can sign.", "Jane Smith", "DID: +886.2.5555.5002", "Bob Jones", "Research Fellow",
                    "bob@example.com", "212-555-0143"]
        assertKept(rows, Self.jane)
        assertKeptInPlainText(rows, Self.jane)
    }

    // MARK: - Another person of the same name

    /// Someone who shares the surname and the start of the first name is another person of the family
    /// as often as the sender. The card they pass on holds that person's address, not the sender's.
    ///
    /// Revert-check: `asSigned(over:)` taking a short first name without the sender's own address
    /// under it.
    func testCardOfSomeoneWhoseNameStartsAlike_stays() {
        for (sender, name) in [
            ("Don Smith", "Donna Smith"), ("Donna Smith", "Don Smith"), ("Daniel Miller", "Danielle Miller"),
            ("Paul Palmer", "Pauline Palmer"), ("Wei Zhang", "Weimin Zhang")
        ] {
            let from = SignatureSender(displayName: sender, address: "sender@example.com")
            assertKept(["My wife can take you on Friday.", name, "Registered Nurse", "212-555-0143", "other@example.com"], from)
            // No address at all says no more.
            assertKept(["My wife can take you on Friday.", name, "Registered Nurse", "212-555-0143", "917-555-0143"], from)
            let text = ["My wife can take you on Friday.", "", name, "Email: other@example.com", "Cell: 212-555-0143"]
            assertKeptInPlainText(text, from)
        }
    }

    /// The card stands over the author's own signature, whose address is not under the card's name.
    ///
    /// HONEST SCOPE: the scan keeps the card by itself too, starting at the lower name or ending at the
    /// sign-off, so what ends `asSigned`'s look fails `OutlookSignatureShapeTests` and not this.
    func testCardOfSomeoneWhoseNameStartsAlike_overTheSendersSignature_stays() {
        let sender = SignatureSender(displayName: "Don Smith", address: "don@example.com")
        let card = ["My wife can help.", "Donna Smith", "Registered Nurse", "212-555-0143"]
        for signature in [["Don Smith", "Director", "212-555-0142", "don@example.com"], ["Thanks,", "Don", "212-555-0142", "don@example.com"]] {
            let preview = MessageProcessor.deriveHTMLChatPreview(from: html(card + signature), sender: sender)
            for row in card { XCTAssertEqual(preview?.contains(row), true, "\(row): \(preview ?? "nil")") }
            XCTAssertEqual(preview?.contains("don@example.com"), false, preview ?? "nil")
        }
    }

    // MARK: - What stands before a bar

    /// A form's label, or what the author typed, before the sender's name.
    ///
    /// Revert-check: `rowAfterItsBar` answering for any words before the bar.
    func testRowWithTheNameAfterABar_thatIsAFormOrTheMessage_stays() {
        for label in ["Guest", "Attendee", "Contact", "Ship To", "Not approved", "姓名：", "姓名"] {
            let rows = ["Please book the room.", "\(label) | Jane Smith", "Email | jane@example.com", "Phone | 212-555-0142"]
            assertKept(rows, Self.jane)
            assertKeptInPlainText(rows, Self.jane)
        }
        assertKept(
            ["Your booking is confirmed.", "Teeth cleaning | Harbor Dental", "12 Oak Street", "Springfield, IL 62704", "212-555-0142"],
            Self.harbor
        )
    }

    /// A row of the signature's own that names its sender after a bar is no second name row: read as
    /// one, it made the signature stay.
    ///
    /// Revert-check: as above.
    func testSignatureWithABarredRowUnderTheName_goes() {
        let rows = ["See you then.", "Jane Smith", "Director", "212-555-0142", "jane@example.com", "Skype | Jane Smith", "www.example.com"]
        XCTAssertEqual(MessageProcessor.deriveHTMLChatPreview(from: html(rows), sender: Self.jane), "See you then.")
    }

    /// Unwrapping plain text joins the author's last line to a row that starts with a letter that has
    /// no case, unless the line ends a sentence as English writes it.
    ///
    /// Revert-check: `rowAfterItsBar` asking only for a word that is in the header.
    func testPlainText_authorsLastLineJoinedToTheNameRow_stays() {
        let rows = ["林小明 | Sandy Lin", Self.rule, "Tel: +886.2.5555.9001 EXT:35002", "DID: +886.2.5555.5002", "www.example.com"]
        for last in ["Approved", "See attached", "Best regards,", "請查收附件。"] {
            let text = (["Hi Kevin,", "", "The draft is attached.", "", last, ""] + rows).joined(separator: "\n")
            let result = ChatBubbleTextProcessor.plainTextOnlyFallback(from: text, sender: Self.sandy)
            XCTAssertEqual(result.mainText?.contains(last), true, "\(last): \(result.mainText ?? "nil")")
            XCTAssertEqual(result.listLine?.contains(last), true, "\(last): \(result.listLine ?? "nil")")
        }
    }

    // MARK: - Addresses the author typed

    /// A place typed above a signature with no sign-off, over its city.
    ///
    /// Revert-check: `isFieldUnderOwnName` taken without the sender's own name above the row.
    func testPlaceTypedAboveTheSignature_stays() {
        let signature = ["Jane Smith", "Director", "212-555-0142", "jane@example.com"]
        for place in ["Example Hall, Room 204", "One Example Park, Floor 47", "Monday at 3pm, Room 204", "Meet at Example Tower, Floor 12"] {
            for between in [[], [""]] {
                let rows = ["Let's meet Tuesday.", place, "Sonoma, CA 95476"] + between + signature
                for sender in [Self.jane, .unknown] {
                    let preview = MessageProcessor.deriveHTMLChatPreview(from: html(rows), sender: sender)
                    XCTAssertEqual(preview?.contains(place), true, preview ?? "nil")
                    XCTAssertEqual(preview?.contains("jane@example.com"), false, preview ?? "nil")
                }
            }
        }
        // Under a business's own name, where the row says when.
        assertKept(["See you there.", "Harbor Dental", "Monday at 3pm, Room 204", "Sonoma, CA 95476", "212-555-0142"], Self.harbor)
    }

    /// Someone else's address: nothing in the rows says they are the sender's.
    ///
    /// Revert-check: as above.
    func testSomeoneElsesAddressInTwoRows_stays() {
        let rows = ["Please ship the samples to", "Bob Jones", "One Example Park, Floor 47", "New York, NY 10036", "212-555-0142"]
        assertKept(rows, Self.jane)
        assertKept(rows, .unknown)
    }

    /// A job's or an order's number before its address is written much as a bank's mail code is.
    ///
    /// HONEST SCOPE: the list line leaves the business's block out, name and all, as it did before
    /// this suite: the scorer takes it by its shape, and it opens at the sender's own name.
    ///
    /// Revert-check: `signatureMailCodeAddressPattern` with a shorter code, or asked of a contact row.
    func testWorkOrderBeforeItsAddress_stays() {
        for code in ["WO26-0412", "PO12-4821", "INV26-118", "SO24-1187", "NY5-529"] {
            let job = "\(code), 12 Elm Street, Sonoma, CA 95476"
            let preview = MessageProcessor.deriveHTMLChatPreview(
                from: html(["Your next job is below.", job, "Jane Smith", "Manager", "707-555-0142", "jane@example.com"]), sender: Self.jane
            )
            XCTAssertEqual(preview?.contains(job), true, preview ?? "nil")
            let visit = MessageProcessor.deriveHTMLChatPreview(
                from: html(["Your technician is on the way.", "Harbor Dental", job, "707-555-0142"]), sender: Self.harbor
            )
            XCTAssertEqual(visit?.contains(job), true, visit ?? "nil")
        }
    }

    /// A numbered street with its suite was a contact row and is one: a signature whose only contact
    /// rows are its address still goes, whoever sent it.
    ///
    /// HONEST SCOPE: a building's number is a word in `signatureBuildingRowPattern`, so no row is both.
    /// It takes a pattern that reads a numbered street too, asked before the contact test, to fail this.
    func testSignatureOfAStreetWithASuiteOverItsCity_goes() {
        for sender in [Self.jane, .unknown, SignatureSender(displayName: "Example Realty", address: "info@realty.example.com")] {
            let table = "<p>The lease is attached.</p><p>Thanks,</p><table><tr><td>Jane Smith<br>Example Realty LLC<br>"
                + "100 Example Street, Suite 500<br>New York, NY 10001</td></tr></table>"
            let inTable = MessageProcessor.deriveHTMLChatPreview(from: table, sender: sender)
            XCTAssertEqual(inTable?.hasSuffix("Jane Smith"), true, inTable ?? "nil")

            let rows = ["The lease is attached.", "Jane Smith", "Director", "100 Example Street, Suite 500", "New York, NY 10001"]
            XCTAssertEqual(MessageProcessor.deriveHTMLChatPreview(from: html(rows), sender: sender), "The lease is attached.")
        }
    }

    // MARK: - Plain text

    /// What the text scorer keeps on purpose, the sender's own name does not take: hotline numbers, page
    /// links, a list of people, a postal address given as the answer, an address under a lead-in.
    ///
    /// Revert-check: `holdsOnlyTheSendersDetails` answering true fails most of these, its test of the
    /// links alone the draft, `signatureTopAtOwnName` without its test of the name's own row the list
    /// with one address in it, and without its test of the row above the block the last.
    func testPlainText_rowsUnderTheNameThatAreTheMessage_stay() {
        let support = SignatureSender(displayName: "Support Team", address: "support@building.example.com")
        assertKeptInPlainText(
            ["Please keep these numbers handy.", "", "Support Team", "Emergency line: 212-555-1234", "Customer service line: 212-555-5678"],
            support
        )
        assertKeptInPlainText(
            ["Both drafts are up.", "", "Jane Smith", "https://docs.example.com/plan", "https://docs.example.com/budget"], Self.jane
        )
        assertKeptInPlainText(
            ["The three of us will be there on Friday.", "", "Jane Smith, jane@example.com", "Bob Jones, bob@example.com",
             "Ann Lee, ann@example.com"], Self.jane
        )
        assertKeptInPlainText(
            ["The three of us will be there on Friday.", "", "Jane Smith | jane@example.com", "Bob Jones | 212-555-0143",
             "Ann Lee | 212-555-0144"], Self.jane
        )
        assertKeptInPlainText(
            ["The draft is up.", "", "Jane Smith", "Research Fellow, Dept. of Physics", "https://docs.example.com/plan",
             "Email: jane@example.com"], Self.jane
        )
        assertKeptInPlainText(["Here is our new address.", "", "Harbor Dental", "Suite 5, 12 Oak Street", "Sonoma, CA 95476"], Self.harbor)
        assertKeptInPlainText(["Sure, send it here.", "", "Jane Smith", "12 Oak Street", "Sonoma, CA 95476"], Self.jane)
        assertKeptInPlainText(
            ["Please send the check to:", "", "Acme Holdings", "Jane Smith", "Suite 400, 123 Main Street", "Springfield, IL 62701",
             "Email: jane@example.com"], Self.jane
        )
    }

    /// Unwrapping joins rows, and a joined row hides what is in it: the author's own phone in the name's
    /// row, so a list of people reads as one person's details, and a typed line in an address's row.
    ///
    /// HONEST SCOPE: the list line reads the rows as they came, and leaves the first block out by its
    /// shape, as it did before.
    ///
    /// Revert-check: `signatureTopAtOwnName` without its test of the name's own row for the first, and
    /// `readsAsTypedText` out of `trailingContactSignature` for the second.
    func testPlainText_whatJoinedRowsHold_stays() {
        let people = ["Either of us can come.", "", "Jane Smith", "212-555-0142", "Bob Jones | 212-555-0143", "Email: jane@example.com"]
        let list = ChatBubbleTextProcessor.plainTextOnlyFallback(from: people.joined(separator: "\n"), sender: Self.jane).mainText
        XCTAssertEqual(list?.contains("Bob Jones | 212-555-0143"), true, list ?? "nil")

        let typed = ["See you Friday.", "", "Jane Smith", "Research Fellow, Dept. of Physics", "Suite 400, 123 Main Street",
                     "jane@example.com", "please bring the blue folder", "Springfield, IL 62704"]
        let note = ChatBubbleTextProcessor.plainTextOnlyFallback(from: typed.joined(separator: "\n"), sender: Self.jane).mainText
        XCTAssertEqual(note?.contains("please bring the blue folder"), true, note ?? "nil")
    }

    /// The author's name twice, with what they typed between, and signed again below.
    ///
    /// Revert-check: `trailingContactSignature` moving up to every own name row.
    func testPlainText_whatIsTypedBetweenTwoOwnNames_stays() {
        let signature = ["Jane Smith", "Director", "Example Corp", "Tel: 212-555-0142", "Email: jane@example.com"]
        let typed = ["Please add me to the dinner list.", "", "Jane Smith", "Vegetarian meal", ""]
        let result = ChatBubbleTextProcessor.plainTextOnlyFallback(from: (typed + signature).joined(separator: "\n"), sender: Self.jane)
        XCTAssertEqual(result.mainText?.hasSuffix("Vegetarian meal"), true, result.mainText ?? "nil")
        XCTAssertEqual(result.listLine, "Please add me to the dinner list. Jane Smith Vegetarian meal")

        // Two name rows with nothing between are both the signature's.
        let twice = ChatBubbleTextProcessor.plainTextOnlyFallback(
            from: (["See you then.", "", "Jane Smith", ""] + ["Jane Smith", "Research Fellow, Dept. of Physics", "Tel: 212-555-0142",
                                                              "Email: jane@example.com"]).joined(separator: "\n"),
            sender: Self.jane
        )
        XCTAssertEqual(twice.mainText, "See you then.")
    }

    /// A name under a sign-off stays, with what follows it on its row, as it does in HTML.
    ///
    /// Revert-check: `signatureTopAtOwnName` without its test for a sign-off above the name.
    func testPlainText_nameWithACredentialUnderASignOff_stays() {
        for dashes in [[Self.rule], []] {
            let text = (["The forms are attached.", "", "Regards,", "Jane Smith, CFA"] + dashes
                + ["Director", "Tel: 212-555-0142", "Email: jane@example.com"]).joined(separator: "\n")
            let result = ChatBubbleTextProcessor.plainTextOnlyFallback(from: text, sender: Self.jane)
            XCTAssertEqual(result.mainText?.hasSuffix("Jane Smith, CFA"), true, result.mainText ?? "nil")
        }
    }

    // MARK: - Text extracted from HTML

    /// Two people's records under a sign-off, which the DOM scan keeps on purpose: the pass over the
    /// extracted text must too, where the first is written in one row.
    ///
    /// Revert-check: the test for a joined row in `trailingContactSignature` asked of text whose
    /// rows were not joined.
    func testHTML_secondPersonsRecordUnderASignOff_stays() {
        let rows = ["Both of us can help with the permits.", "Thanks,", "Jane Smith", "T: 212-555-0127 M: 917-555-0177 jane@example.com",
                    "Bob Jones", "212-555-0128", "bob@example.com"]
        let preview = MessageProcessor.deriveHTMLChatPreview(from: html(rows), sender: Self.jane)
        for row in ["Bob Jones", "212-555-0128", "bob@example.com"] {
            XCTAssertEqual(preview?.contains(row), true, preview ?? "nil")
        }
    }

    // MARK: - The logo above the name

    /// A picture above the name is the author's unless it is a logo linked to a site.
    ///
    /// Revert-check: the logo's test in `removeLogo(above:in:)` asking `isSignatureOwnedMedia`.
    func testPictureAboveTheName_thatIsNoLogo_stays() {
        let pictures = [
            #"<a href="https://pay.example.com/inv/4821"><img src="https://cdn.example.com/kept.png" width="96" height="32" alt="Pay now"></a>"#,
            #"<img src="https://cdn.example.com/kept.png" width="700" height="300" aria-hidden="true">"#,
            #"<img src="https://cdn.example.com/kept.png" width="640" height="480">"#
        ]
        for picture in pictures {
            let rows = ["Your invoice is ready.", picture, "Harbor Dental", Self.rule, "212-555-0142", "office@harbordental.example.com"]
            let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html(rows), sender: Self.harbor)
            XCTAssertEqual(cleaned?.contains("kept.png"), true, picture)
            XCTAssertEqual(cleaned?.contains("212-555-0142"), false, picture)
        }
    }

    // MARK: - Cost

    /// A row of plain text keeps its runs of spaces, where the DOM's rows hold single ones. The bound is
    /// far above a linear pass and far below a quadratic one.
    ///
    /// Revert-check: `rows` in `trailingContactSignature` holding the lines as they came.
    func testPlainText_longRunOfSpaces_isReadInLinearTime() {
        let run = String(repeating: " ", count: 60_000)
        for row in ["See\(run)you", "T 212\(run)555 / 0142", "Call 212-555-0142 ext\(run)y", "212-555-0142 ext\(run)y", "MVPN\(run)y"] {
            let start = Date()
            let result = ChatBubbleTextProcessor.plainTextOnlyFallback(from: "Hi Kevin,\n\n" + row, sender: Self.jane)
            XCTAssertLessThan(Date().timeIntervalSince(start), 5, String(row.prefix(8)))
            XCTAssertEqual(result.mainText?.hasPrefix("Hi Kevin,"), true)
        }
    }

    /// Revert-check: the logo step asking each picture of a line about the link they share.
    func testManyPicturesInOneLinkAboveTheName_areReadInLinearTime() {
        let pictures = String(repeating: #"<img width="99" height="60">"#, count: 20_000)
        let rows = ["Hello.", "<a href=\"https://www.example.com/\">\(pictures)</a>", "Jane Smith", Self.rule, "212-555-0142", "jane@example.com"]
        let start = Date()
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html(rows), sender: Self.jane)
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
        XCTAssertEqual(cleaned?.contains("212-555-0142"), false)
    }

    // MARK: - Helpers

    private func html(_ rows: [String]) -> String {
        "<html><body>" + rows.map { "<p>\($0.isEmpty ? "&nbsp;" : $0)</p>" }.joined() + "</body></html>"
    }

    private func onOneLine(_ text: String?) -> String {
        (text ?? "nil").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Every row is in the bubble and in the list line, which both read as the whole message does.
    private func assertKept(_ rows: [String], _ sender: SignatureSender, file: StaticString = #filePath, line: UInt = #line) {
        let whole = rows.filter { !$0.isEmpty }.joined(separator: " ")
        let body = html(rows)
        XCTAssertEqual(onOneLine(MessageProcessor.deriveHTMLChatPreview(from: body, sender: sender)), whole, "bubble", file: file, line: line)
        XCTAssertEqual(onOneLine(MessageProcessor.deriveHTMLCleanedSnippet(from: body, sender: sender)), whole, "list", file: file, line: line)
    }

    private func assertKeptInPlainText(
        _ rows: [String], _ sender: SignatureSender, file: StaticString = #filePath, line: UInt = #line
    ) {
        let whole = rows.filter { !$0.isEmpty }.joined(separator: " ")
        let result = ChatBubbleTextProcessor.plainTextOnlyFallback(from: rows.joined(separator: "\n"), sender: sender)
        XCTAssertEqual(onOneLine(result.mainText), whole, "bubble", file: file, line: line)
        XCTAssertEqual(onOneLine(result.listLine), whole, "list", file: file, line: line)
    }
}
