import SwiftSoup
import XCTest
@testable import esc_chatmail

/// What the message's sender adds to the two passes that decide a contact signature from its
/// rows: the DOM scan (`EmailDOMQuoteRemover.truncateTrailingContactSignature`) and the contact
/// pass over extracted text (`PlainTextSignatureRemover.removeTrailingContactSignature`).
///
/// Each body is one `<div>` a line unless a test needs a table. Every case gives both answers,
/// with the sender and with `.unknown`: a case whose two answers are the same pins a guard, one
/// whose answers differ pins the evidence. All names, addresses and numbers are invented.
final class SignatureSenderEvidenceTests: XCTestCase {

    private static let jane = SignatureSender(displayName: "Jane Smith", address: "jane@acme.example.com")
    private static let diane = SignatureSender(displayName: "Diane Lane", address: "diane@acme.example.com")

    // MARK: - The sender's own name row (S1)

    /// Two rows shaped like names are no strong signal, and "Vice Chairman" is in no title list.
    ///
    /// Revert-check: the own-name branch of `removeTrailingContactSignature` in
    /// `EmailDOMQuoteRemover+Signatures.swift` counting no strong row fails this.
    func testDOMScan_ownNameOverATitleNoListHolds_isRemovedOnlyWithTheSender() throws {
        let lines = ["See you then.", "Jane Smith", "Vice Chairman", "jane@acme.example.com", "555-123-4567"]

        try assertKept(lines, sender: Self.jane, ["See you then."])
        try assertKept(lines, sender: .unknown, lines)
    }

    /// The contact test reads "Lane" as a street's and the scan stopped there, below the
    /// sign-off. With the sender the scan goes on to the sign-off, which keeps the name.
    ///
    /// Revert-check: asking `isOwnNameRow` after the contact test, or the hoist without
    /// `isOwnNameAlone`, fails this.
    func testDOMScan_ownNameThatReadsAsAStreet_isKeptUnderItsSignOff() throws {
        let lines = ["See you then.", "Thanks,", "Diane Lane", "jane at reception", "diane@acme.example.com", "555-123-4567"]
        let kept = ["See you then.", "Thanks,", "Diane Lane"]

        try assertKept(["See you then.", "Thanks,", "Diane Lane", "Acme Corp", "diane@acme.example.com", "555-123-4567"],
                       sender: Self.diane, kept)
        try assertKept(["See you then.", "Thanks,", "Diane Lane", "Acme Corp", "diane@acme.example.com", "555-123-4567"],
                       sender: .unknown, kept)
        try assertKept(["See you then.", "Diane Lane", "Acme Billing Office", "diane@acme.example.com", "555-123-4567"],
                       sender: Self.diane, ["See you then."])
        // A typed line between the name and the contact rows still ends the scan.
        try assertKept(lines, sender: Self.diane, lines)
    }

    /// A row the narrow contact test takes stays a contact row. Taken as the name instead, it
    /// left one contact row, and a signature shape alone removes stayed whole.
    ///
    /// Revert-check: taking an own name row without asking `isTrailingSignatureContactLine`
    /// fails this.
    func testDOMScan_ownNameOnAContactRow_isStillCountedAsAContactRow() throws {
        let lines = ["See you then.", "Thanks,", "Acme Corp", "Jane Smith | jane@acme.example.com", "555-123-4567"]

        try assertKept(lines, sender: Self.jane, ["See you then.", "Thanks,"])
        try assertKept(lines, sender: .unknown, ["See you then.", "Thanks,"])

        // The body above goes either way: the second scan, with no sender, takes it. Here only the
        // sender's row reaches the second contact row.
        let titled = ["See you then.", "Jane Smith | jane@acme.example.com", "Research Fellow, Dept. of Physics", "555-123-4567"]
        try assertKept(titled, sender: Self.jane, ["See you then."])
        try assertKept(titled, sender: .unknown, titled)
    }

    /// The forms a name takes in a signature, against the header that names it.
    func testDOMScan_formsOfTheOwnName_eachHeadASignature() throws {
        let forms: [(header: String, row: String)] = [
            ("Jane Smith", "JANE SMITH"),
            ("Jane Smith", "Jane Q. Smith (she/her)"),
            ("Smith, Jane", "Jane Smith"),
            ("Jane Smith (Acme)", "Jane Smith, PMP"),
            ("Jane Smith via Example Docs", "Jane Smith • Research Fellow")
        ]
        for (header, row) in forms {
            let sender = SignatureSender(displayName: header, address: nil)
            let lines = ["See you then.", row, "Vice Chairman", "jane@acme.example.com", "555-123-4567"]
            try assertKept(lines, sender: sender, ["See you then."], "\(header) / \(row)")
        }
    }

    /// An organisation's name in the header and a first name under the sign-off: no row is the
    /// header's name, so shape alone decides, as before.
    func testDOMScan_organisationInTheHeader_decidesNothing() throws {
        let sender = SignatureSender(displayName: "Harbor Club Courts", address: "courts@example.org")
        let lines = ["See you Saturday.", "Best regards,", "Dana", "Courts are closed on Friday.",
                     "The Harbor Club of Springfield", "12 Elm St", "217-555-0100", "courts@example.org", "harborclub.example.org"]

        XCTAssertEqual(try kept(lines, sender: sender), try kept(lines, sender: .unknown))
    }

    // MARK: - Rows no rule places, under the sender's name (S2)

    /// Revert-check: `takesBracketRow` answering false at the non-support exit fails this.
    func testDOMScan_unplacedTitleUnderTheOwnName_isTheSignatures() throws {
        let lines = ["See you then.", "Jane Smith", "Research Fellow, Dept. of Physics", "jane@acme.example.com", "555-123-4567"]

        try assertKept(lines, sender: Self.jane, ["See you then."])
        try assertKept(lines, sender: .unknown, lines)
    }

    /// Revert-check: `takesBracketRow` left out of the blank-line gate fails this.
    func testDOMScan_unplacedTitleOverABlankLine_isTheSignatures() throws {
        let html = "<div>See you then.</div><div>Jane Smith</div><div>Research Fellow, Dept. of Physics</div>"
            + "<div><br></div><div>jane@acme.example.com</div><div>555-123-4567</div>"

        XCTAssertEqual(try kept(html: html, sender: Self.jane), ["See you then."])
        XCTAssertEqual(try kept(html: html, sender: .unknown).count, 5)
    }

    /// A label and its number in two cells: the numbers between the labels are still counted as
    /// the contact rows they are, and a label with its colon is a field and no lead-in.
    ///
    /// Revert-check: `isContactRowLabel` answering false fails the second table; a bracket that
    /// takes every row up to the name uncounted fails both.
    func testDOMScan_labelAndNumberInTwoCells_areRemovedUnderTheSignOff() throws {
        for labels in [["Office", "Mobile"], ["Office:", "Mobile:"], ["Office", "Mobile", "Fax"]] {
            let rows = labels.enumerated().map { "<tr><td>\($1)</td><td>212-555-019\($0)</td></tr>" }.joined()
            let html = "<div>See you then.</div><div>Thanks,</div><div>Jane Smith</div><table><tbody>\(rows)</tbody></table>"

            XCTAssertEqual(try kept(html: html, sender: Self.jane), ["See you then.", "Thanks,", "Jane Smith"], "\(labels)")
            // Extraction writes a row's two cells on one line.
            XCTAssertEqual(try kept(html: html, sender: .unknown).count, 3 + labels.count, "\(labels)")
        }
    }

    /// Revert-check: raising `maximumSenderBracketRows` to five fails this.
    func testDOMScan_moreUnplacedRowsThanASignatureHolds_stay() throws {
        let unplaced = ["Research Fellow, Physics", "Reader, Optics", "Curator, Maps", "Steward, Archive", "Proctor, East Hall"]
        let contacts = ["jane@acme.example.com", "555-123-4567"]
        let five = ["See you then.", "Jane Smith"] + unplaced + contacts

        try assertKept(five, sender: Self.jane, five)
        try assertKept(["See you then.", "Jane Smith"] + unplaced.dropLast() + contacts, sender: Self.jane, ["See you then."])
    }

    /// A row taken on the name above it is the signature's only once the scan has got there. Here
    /// a list of products above a title ends the scan in between.
    ///
    /// Revert-check: the `awaitsOwnName` guard in `removeSignature` fails this.
    func testDOMScan_scanThatEndsBelowTheName_givesBackWhatItTookOnItsWord() throws {
        let lines = ["See you then.", "Jane Smith", "Loans | Cards | Savings", "Senior Partner", "Research Fellow, Physics",
                     "jane@acme.example.com", "555-123-4567"]

        try assertKept(lines, sender: Self.jane, lines)
    }

    /// A firm's name is a banner line, which stands only under a sign-off; dropping it gave back
    /// the sender's own name row above it too, and the signature stayed.
    ///
    /// Revert-check: `standsUnderOwnName` answering false fails this.
    func testDOMScan_firmNameUnderTheOwnNameWithNoSignOff_isTheSignatures() throws {
        let sender = SignatureSender(displayName: "Jane Smith", address: "jane@elsewhere.example.com")
        let lines = ["See you then.", "Jane Smith", "The Harbor Club of Springfield", "12 Elm St", "217-555-0100",
                     "www.harborclub.example.com"]

        try assertKept(lines, sender: sender, ["See you then."])
        try assertKept(lines, sender: .unknown, lines)
    }

    /// What the author typed between the name and the contact rows.
    ///
    /// Revert-check: `isSenderBracketField` answering true for each of its tests in turn (typed
    /// text, the author's voice, an address that is not the sender's, a sign-off) fails a line.
    func testDOMScan_typedLineBetweenTheNameAndTheContactRows_keepsTheBlock() throws {
        let typed = [
            "please use the side door",
            "Call me",
            "Reach Bob at bob@acme.example.com",
            "Deck at portal.example.com/deck",
            "P.S. Bring ID"
        ]
        for line in typed {
            let lines = ["See you then.", "Jane Smith", line, "555-123-4567", "www.acme.example.com"]
            try assertKept(lines, sender: Self.jane, lines, line)
        }
    }

    // MARK: - The sender's own address (S3)

    /// "Northwind" is a row shaped like a name: one such row and one phone is the weak rule, two
    /// are nothing. The sender's address beside them decides.
    ///
    /// Revert-check: `hasStrongSignatureSignal` without `holdsOwnAddress` fails this.
    func testDOMScan_ownAddressBesideNameShapedRows_isAStrongSignal() throws {
        let lines = ["See you then.", "Jay", "Northwind Traders", "jane@acme.example.com", "555-123-4567"]
        let sender = SignatureSender(displayName: "Jane Smith", address: "Jane@Acme.example.com")

        try assertKept(lines, sender: sender, ["See you then."])
        try assertKept(lines, sender: .unknown, lines)
        try assertKept(lines, sender: SignatureSender(displayName: nil, address: "bob@acme.example.com"), lines)
    }

    /// Contact rows with no name or title beside them answer "how do I reach you?".
    ///
    /// Revert-check: `holdsOwnAddress` counting without `signatureSupportLineCount > 0` fails
    /// both.
    func testDOMScan_ownContactRowsAsAnAnswer_stay() throws {
        for lines in [
            ["Sure, here is how to reach us", "jane@acme.example.com", "415-555-0100 (cell)", "212-555-0199 (office)"],
            ["Sure, here you go", "Name: Jane Smith", "Email: jane@acme.example.com", "Phone: 555-123-4567", "Mobile: 555-999-0000"]
        ] {
            try assertKept(lines, sender: Self.jane, lines)
        }
    }

    /// The sender's address lies above a firm's name that is then given back, so it is not in
    /// the range that is judged.
    ///
    /// Revert-check: keeping the address flag outside `ScanState` fails this.
    func testDOMScan_ownAddressAboveARowGivenBack_isNoLongerASignal() throws {
        let lines = ["See you then.", "jane@acme.example.com", "The Harbor Club of Springfield", "Northwind Traders",
                     "Elm House", "217-555-0100", "www.harborclub.example.com"]

        try assertKept(lines, sender: Self.jane, lines)
    }

    // MARK: - Guards the sender does not loosen

    /// Two people's records, the author's first under a name of an odd shape.
    ///
    /// Revert-check: `hasRepeatedContactRecords` without its `isOwnNameRow` term fails this.
    func testDOMScan_twoPeoplesRecords_stay() throws {
        let odd = ["Both of us can sign.", "Jane Smith, PMP", "jane@acme.example.com", "555-123-4567",
                   "Bob Jones", "Project Lead", "bob@acme.example.com", "555-987-6543"]
        let ordinary = ["Both of us can sign.", "Jane Smith", "jane@acme.example.com", "555-123-4567",
                        "Bob Jones", "bob@acme.example.com", "555-987-6543"]

        try assertKept(odd, sender: Self.jane, odd)
        try assertKept(ordinary, sender: Self.jane, ordinary)
    }

    /// What stands above the sender's own name is not the signature's: an answer of a word or two,
    /// which is shaped like a name, or a colleague's card.
    ///
    /// Revert-check: the rewind to `atOwnName` fails each.
    func testDOMScan_rowsAboveTheOwnName_stay() throws {
        for answer in ["Approved", "Monday Works", "Grilled Salmon", "Congratulations"] {
            let lines = ["Hi Bob,", answer, "Jane Smith", "Research Fellow", "555-123-4567", "jane@acme.example.com"]
            try assertKept(lines, sender: Self.jane, ["Hi Bob,", answer])
        }
        let colleague = ["Bob can help.", "Bob Jones", "bob@acme.example.com", "555-987-6543",
                         "Jane Smith, CPA", "Acme Corp", "jane@acme.example.com", "555-123-4567"]
        try assertKept(colleague, sender: Self.jane, Array(colleague.prefix(4)))
        try assertKept(colleague, sender: .unknown, Array(colleague.prefix(5)))
    }

    // MARK: - An address that opens with a building's name

    private static let bank = ["Example Bank – Private Bank", "One Example Plaza, New York, NY 10001",
                               "212-555-0142", "jane@acme.example.com", "www.example.com"]

    /// A bank's signature (reported 2026-12-23, names and numbers changed): the firm's row is in no
    /// list and the address has no street word, so the scan took three contact rows and stopped
    /// short of "Regards.". The firm goes on the sender's name above it, the address by its shape.
    ///
    /// Revert-check: `signatureNamedAddressPattern` out of `isSignaturePostalLine` fails each, and
    /// so does `takesBracketRow` answering false.
    func testDOMScan_firmAndNamedBuildingUnderTheOwnName_go() throws {
        for signOff in ["Regards.", "Best regards,"] {
            for title in [[], ["Vice President"]] {
                let body = ["The forms are attached.", signOff, "Jane Smith"]
                let lines = body + title + Self.bank
                try assertKept(lines, sender: Self.jane, body)
                let oneBlock = "<div>" + lines.joined(separator: "<br>") + "</div>"
                XCTAssertEqual(
                    MessageProcessor.deriveHTMLCleanedSnippet(from: oneBlock, sender: Self.jane), body.joined(separator: " ")
                )
            }
        }
    }

    /// The same signature where no row is the sender's full name: a first name, no name, or a From
    /// header that says more than the row. The closing above and the sender's own address below say
    /// whose it is.
    ///
    /// Revert-check: `standsOverOwnAddress` answering false fails each.
    func testDOMScan_firmBetweenSignOffAndOwnAddress_goes() throws {
        let body = ["The forms are attached.", "Regards."]
        let withBank = SignatureSender(displayName: "Jane Smith - Example Bank", address: "jane@acme.example.com")
        let noName = SignatureSender(displayName: nil, address: "jane@acme.example.com")
        try assertKept(body + ["Jane"] + Self.bank, sender: Self.jane, body + ["Jane"])
        try assertKept(body + ["Jane Smith"] + Self.bank, sender: withBank, body + ["Jane Smith"])
        try assertKept(body + ["Jane Smith"] + Self.bank, sender: noName, body + ["Jane Smith"])
        XCTAssertFalse(try kept(body + Self.bank, sender: Self.jane).contains("212-555-0142"))
    }

    /// HONEST SCOPE: in an email with no HTML the firm's row still stops the text scorer, whose passes
    /// read no sender, and the signature stays: a name under a sign-off opens no cut of its own
    /// (`PlainTextSignatureRemover.signatureTopAtOwnName`).
    func testPlainText_firmUnderTheOwnName_stays() {
        let text = (["The forms are attached.", "", "Regards.", "Jane Smith"] + Self.bank).joined(separator: "\n")
        let bubble = ChatBubbleTextProcessor.plainTextOnlyFallback(from: text, sender: Self.jane).mainText
        XCTAssertTrue(bubble?.contains("Example Bank") == true, bubble ?? "nil")
    }

    /// Someone else's address says nothing about whose rows these are, and a note typed after the
    /// closing is not a firm, in bold or not.
    ///
    /// Revert-check: `standsOverOwnAddress` without `holdsOwnAddress` fails the first, and without
    /// `bannerLinesAreNames` the bold note.
    func testDOMScan_rowsUnderASignOff_thatAreNotTheSendersFirm_stay() throws {
        let someoneElse = ["Here is the bank.", "Thanks,", "Example Bank – Private Bank", "One Example Plaza, New York, NY 10001",
                           "212-555-0142", "bob@bank.example.com"]
        try assertKept(someoneElse, sender: Self.jane, someoneElse)
        for note in ["See you Monday", "Vegetarian", "Room 204", "Bring the blue folder"] {
            let lines = ["The forms are attached.", "Thanks,", note, "212-555-0142", "jane@acme.example.com", "www.example.com"]
            XCTAssertTrue(try kept(lines, sender: Self.jane).contains(note), note)
        }
        // A row of its own, which is what makes bold text a banner line.
        let bold = ["The forms are attached.", "Thanks,", "<b>See you Monday at noon</b>", "212-555-0142",
                    "jane@acme.example.com", "www.example.com"].map { "<div>\($0)</div>" }.joined()
        let snippet = MessageProcessor.deriveHTMLCleanedSnippet(from: bold, sender: Self.jane)
        XCTAssertTrue(snippet?.contains("See you Monday at noon") == true, snippet ?? "nil")
    }

    /// An amount beside a business's name, over its phone and address, stays in the message with
    /// the rows below it, as it did before the sender was asked (review comment on PR 771).
    ///
    /// Revert-check: `!Self.holdsFigureOfItsOwn(row)` in `SignatureSender.isOwnNameRow(_:)`.
    func testDOMScan_figureBesideTheOwnName_stays() throws {
        let harbor = SignatureSender(displayName: "Harbor Dental", address: "billing@harbor.example.com")
        for row in ["Harbor Dental $450.00", "Harbor Dental #20418", "Harbor Dental - 12/29/2026"] {
            let lines = ["Your invoice is ready.", row, "212-555-0142", "billing@harbor.example.com"]
            XCTAssertTrue(try kept(lines, sender: harbor).contains(row), row)
        }
        let named = ["Your invoice is ready.", "Harbor Dental 212-555-0142", "www.harbor.example.com", "billing@harbor.example.com"]
        XCTAssertEqual(try kept(named, sender: harbor), ["Your invoice is ready."])
    }

    /// A bold row with a figure under a business's name is what the email is about, and stays as it
    /// did before the sender was asked. A firm's name in bold there still goes, also under a bold
    /// line with a figure that stands above the name and stays.
    ///
    /// Revert-check: `!bannerLinesHoldFigure` in `standsUnderOwnName()` for the figures, and
    /// `bannerLinesHoldFigure = before.bannerFigure` in `rewind(to:)` for the last.
    func testDOMScan_boldFigureUnderTheOwnName_stays() throws {
        let harbor = SignatureSender(displayName: "Harbor Dental", address: "billing@harbor.example.com")
        func rows(_ bold: String) -> [String] {
            ["Your invoice is ready.", "Harbor Dental", "<b>\(bold)</b>", "212-555-0142", "billing@harbor.example.com"]
        }
        for bold in ["Amount Due $450.00", "Friday, January 5"] {
            XCTAssertTrue(try kept(rows(bold), sender: harbor).contains(bold), bold)
        }
        try assertKept(rows("The Harbor Club of Springfield"), sender: harbor, ["Your invoice is ready."])

        let jane = SignatureSender(displayName: "Jane Smith", address: "jane@harborclub.example.com")
        try assertKept(
            ["The courts are booked.", "<b>RSVP by January 5</b>", "Jane Smith", "The Harbor Club of Springfield",
             "212-555-0142", "jane@harborclub.example.com"],
            sender: jane, ["The courts are booked.", "RSVP by January 5"]
        )
    }

    /// The address row by itself, with a floor and with a ZIP+4.
    ///
    /// Revert-check: the unit term of `signatureNamedAddressPattern` fails the second.
    func testNamedAddress_isAContactRow() {
        for row in ["One Example Plaza, New York, NY 10001", "One Example Plaza, 5th Floor, New York, NY 10001",
                    "The Mills at Example Park, Suite 400, St. Louis, MO 63101-1234", "Example Tower, Sonoma, CA 95476"] {
            XCTAssertTrue(EmailDOMQuoteRemover.isTrailingSignatureContactLine(row), row)
        }
    }

    /// What an author writes about a place is no row of a signature.
    ///
    /// Revert-check: `signatureNamedAddressPattern` made case-insensitive fails the first two.
    func testNamedAddress_inASentence_isNoContactRow() {
        for row in ["Please mail it to One Example Plaza, New York, NY 10001", "it is at example tower, sonoma, ca 95476",
                    "One Example Plaza, New York, ZZ 10036", "One Example Plaza, New York, NY 10001 is where we meet",
                    "Example Tower, Sonoma, CA", "Invoice, Paid, OK 1234"] {
            XCTAssertFalse(EmailDOMQuoteRemover.isTrailingSignatureContactLine(row), row)
        }
    }

    /// The author's name twice, with what they typed between: an order, a list, the text of a card.
    /// Two name rows with nothing between are both the signature's.
    ///
    /// Revert-check: `tookOwnName` moving to every own name row fails the first two; never moving
    /// fails the last.
    func testDOMScan_rowsBetweenTwoOwnNames_stay() throws {
        let signature = ["Jane Smith", "Research Fellow", "555-123-4567", "jane@acme.example.com"]
        for typed in [["Count us in for Saturday.", "Jane Smith", "Bob Jones"], ["My order for the lunch", "Jane Smith", "Vegetarian"]] {
            try assertKept(typed + signature, sender: Self.jane, typed)
        }
        try assertKept(["See you then.", "Jane Smith"] + signature, sender: Self.jane, ["See you then."])
    }

    /// Where shape alone starts the signature above the sender's name, it still starts there: a
    /// firm's name over the person's.
    ///
    /// Revert-check: the rewind to `atOwnName` without its `topOfShape` term fails this.
    func testDOMScan_firmOverTheOwnName_goesAsItDidWithNoSender() throws {
        let lines = ["See you then.", "Acme Corp", "Jane Smith", "Director of Sales", "jane@acme.example.com", "555-123-4567"]

        try assertKept(lines, sender: Self.jane, ["See you then."])
        try assertKept(lines, sender: .unknown, ["See you then."])
    }

    /// A business's From name heads the details it writes for.
    ///
    /// Revert-check: `isSenderBracketField` without its test for a figure fails each.
    func testDOMScan_detailsUnderABusinesssOwnName_stay() throws {
        let sender = SignatureSender(displayName: "Harbor Dental", address: "office@harbordental.example.com")
        for details in [
            ["Friday, January 5", "10:30 AM"], ["Invoice 1042", "Amount Due $450.00"], ["Order #4821", "Total: $38.50"],
            ["Check-in: Jan 5", "Confirmation 88213"], ["Ankunft Freitag, 18 Uhr"], ["IBAN: GB33 BUKB 2020 1555 5555 55"]
        ] {
            let lines = ["Hi Kevin,", "Thank you for booking.", "Harbor Dental"] + details
                + ["123 Main Street", "(555) 123-4567", "office@harbordental.example.com"]
            let kept = try kept(lines, sender: sender)
            for detail in details { XCTAssertTrue(kept.contains(detail), "\(detail): \(kept)") }
        }
    }

    /// The range from the sender's name is refused under a lead-in, and then shape alone decides:
    /// without that scan the rows it removes stayed.
    ///
    /// Revert-check: `truncateTrailingContactSignature` without its last scan fails this.
    func testDOMScan_rangeFromTheNameRefused_removesWhatShapeAloneRemoves() throws {
        let underALeadIn = ["New contact details:", "Jane Smith", "Research Fellow, Dept. of Physics", "Northwind Corp",
                            "jane@acme.example.com", "555-123-4567"]
        try assertKept(underALeadIn, sender: Self.jane, Array(underALeadIn.prefix(3)))
        try assertKept(underALeadIn, sender: .unknown, Array(underALeadIn.prefix(3)))
    }

    /// Revert-check: the lead-in veto on `precedingBodyLine` fails this without its row.
    func testDOMScan_ownCardUnderALeadIn_stays() throws {
        let lines = ["Here is my card:", "Jane Smith", "Northwind Traders", "jane@acme.example.com", "555-123-4567"]

        try assertKept(lines, sender: Self.jane, lines)
    }

    /// Revert-check: `isUnderNameHeading` answering false fails this.
    func testDOMScan_formTheAuthorFilledIn_stays() throws {
        let html = "<div>Here you go</div><table><tbody><tr><td>Name</td><td>Jane Smith</td></tr>"
            + "<tr><td>Email</td><td>jane@acme.example.com</td></tr><tr><td>Phone</td><td>555-123-4567</td></tr></tbody></table>"

        XCTAssertEqual(
            try kept(html: html, sender: Self.jane),
            ["Here you go", "Name Jane Smith", "Email jane@acme.example.com", "Phone 555-123-4567"]
        )
    }

    /// A sentence that opens with the sender's name is no name row, nor is one that holds a name
    /// made of ordinary words.
    func testDOMScan_sentencesThatHoldTheName_headNoSignature() throws {
        let sentence = ["You can always ask for", "Jane Smith, our CFO, will join us on Thursday",
                        "jane@acme.example.com", "jane@home.example.com"]
        try assertKept(sentence, sender: Self.jane, sentence)

        let grant = ["Hi Tom,", "Will grant access tomorrow", "portal.example.com/login", "support@example.com", "800-555-0100"]
        try assertKept(grant, sender: SignatureSender(displayName: "Will Grant", address: "will@example.com"), grant)
    }

    /// A third party's card, typed by the author, is decided by its shape as before: the sender
    /// adds removals and keeps nothing.
    func testDOMScan_someoneElsesCard_isDecidedAsWithNoSender() throws {
        for lines in [
            ["Ask Priya.", "Priya Shah", "Director", "priya@example.com", "555-222-3333"],
            ["Ask Priya.", "Priya Shah", "Research Fellow", "priya@example.com", "555-222-3333"]
        ] {
            XCTAssertEqual(try kept(lines, sender: Self.jane), try kept(lines, sender: .unknown))
        }
    }

    /// The user's own mail is never read for its sender, whatever the header says.
    func testSender_ofOwnMail_isUnknown() {
        XCTAssertEqual(
            SignatureSender.of(senderName: "Jane Smith", senderEmail: "jane@acme.example.com", isFromMe: true), .unknown
        )
    }

    // MARK: - Text extracted from cleaned HTML

    /// The pass asked for a sign-off, so a block the DOM scan's line model did not see stayed.
    ///
    /// Revert-check: `removeTrailingContactSignature` in `PlainTextSignatureRemover` answering
    /// `trimmed` where `signOffIndex` is nil fails the first; its bracket fails the second.
    func testPlainPass_blockUnderTheOwnNameWithNoSignOff_isRemovedFromTheName() {
        for title in ["Vice Chairman", "Research Fellow, Dept. of Physics"] {
            let text = "See you then.\nJane Smith\n\(title)\njane@acme.example.com\n555-123-4567"

            for sender in [Self.jane, SignatureSender(displayName: "Jane Smith", address: nil)] {
                XCTAssertEqual(PlainTextSignatureRemover.removeTrailingContactSignature(from: text, sender: sender), "See you then.")
            }
            XCTAssertEqual(PlainTextSignatureRemover.removeTrailingContactSignature(from: text, sender: .unknown), text)
        }
    }

    /// Revert-check: asking for the own name after the contact test fails this.
    func testPlainPass_ownNameThatReadsAsAStreet_isKeptUnderItsSignOff() {
        let text = "See you then.\nThanks,\nDiane Lane\ndiane@acme.example.com\n555-123-4567"

        XCTAssertEqual(
            PlainTextSignatureRemover.removeTrailingContactSignature(from: text, sender: Self.diane),
            "See you then.\nThanks,\nDiane Lane"
        )
        XCTAssertEqual(PlainTextSignatureRemover.removeTrailingContactSignature(from: text, sender: .unknown), text)
    }

    /// What the DOM scan keeps, this pass keeps on the sender's word too.
    ///
    /// Revert-check: each of the lead-in, repeated-record and support-row terms of the route
    /// with no sign-off fails one of these.
    func testPlainPass_whatTheDOMScanKeeps_stays() {
        let kept = [
            "My details:\nJane Smith\nVice Chairman\njane@acme.example.com\n555-123-4567",
            "Both of us can sign.\nJane Smith\njane@acme.example.com\n555-123-4567\nBob Jones\nbob@acme.example.com\n555-987-6543",
            "Here is how to reach us\njane@acme.example.com\n415-555-0100\n212-555-0199"
        ]
        for text in kept {
            XCTAssertEqual(PlainTextSignatureRemover.removeTrailingContactSignature(from: text, sender: Self.jane), text)
        }
    }

    /// Rows above the sender's name are not the signature's, whatever they look like.
    ///
    /// Revert-check: removing from `start` in place of `ownNameIndex` fails this.
    func testPlainPass_rowsAboveTheOwnName_stay() {
        let text = "Bring these two:\nBlue Folder\nJane Smith\nVice Chairman\njane@acme.example.com\n555-123-4567"

        XCTAssertEqual(
            PlainTextSignatureRemover.removeTrailingContactSignature(from: text, sender: Self.jane),
            "Bring these two:\nBlue Folder"
        )
    }

    /// The block is the whole message: a bubble with nothing in it says less than the block.
    func testPlainPass_blockThatIsTheWholeMessage_stays() {
        let text = "Jane Smith\nVice Chairman\njane@acme.example.com\n555-123-4567"

        XCTAssertEqual(PlainTextSignatureRemover.removeTrailingContactSignature(from: text, sender: Self.jane), text)
    }

    // MARK: - Helpers

    private func kept(html: String, sender: SignatureSender) throws -> [String] {
        let cleaned = try XCTUnwrap(EmailDOMQuoteRemover.removeQuotes(from: html, sender: sender))
        return TextProcessing.extractPlainText(from: cleaned)
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private func kept(_ lines: [String], sender: SignatureSender) throws -> [String] {
        try kept(html: lines.map { "<div>\($0)</div>" }.joined(), sender: sender)
    }

    private func assertKept(
        _ lines: [String], sender: SignatureSender, _ expected: [String], _ message: String = "",
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        XCTAssertEqual(try kept(lines, sender: sender), expected, message, file: file, line: line)
    }
}
