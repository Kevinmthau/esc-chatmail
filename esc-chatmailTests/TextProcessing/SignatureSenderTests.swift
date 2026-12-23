import XCTest
@testable import esc_chatmail

/// The matching rules of `SignatureSender`: what of a From header is evidence, which rows name
/// the sender, and which text holds the sender's address. No scan reads the sender yet, so
/// these are the rules' only pins until one does.
final class SignatureSenderTests: XCTestCase {
    private let jane = SignatureSender(displayName: "Jane Smith", address: "jane@example.com")

    private func sender(named displayName: String) -> SignatureSender {
        SignatureSender(displayName: displayName, address: nil)
    }

    private func assertRows(
        _ rows: [String],
        areOwnNameRows expected: Bool,
        of sender: SignatureSender,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for row in rows {
            XCTAssertEqual(sender.isOwnNameRow(row), expected, row.debugDescription, file: file, line: line)
        }
    }

    // MARK: - Name evidence

    /// Revert-check: `SignatureSender.nameEvidence(from:)` (returning no tokens, no row is a
    /// name row).
    func testNameEvidence_twoNameWords_areTheFoldedWordsInOrder() {
        XCTAssertEqual(sender(named: "Jane Smith").nameTokens, ["jane", "smith"])
        XCTAssertEqual(sender(named: "  JANE   SMITH ").nameTokens, ["jane", "smith"])
        XCTAssertEqual(sender(named: "Ludwig van Beethoven").nameTokens, ["ludwig", "van", "beethoven"])
        XCTAssertEqual(sender(named: "山田 太郎").nameTokens, ["山田", "太郎"])
    }

    /// One word names too many rows to be evidence ("Jane", "Billing"), and a name written
    /// with no space, or whose words are a letter each, is one word or none.
    /// Revert-check: `tokens.count >= 2` in `SignatureSender.nameEvidence(from:)`.
    func testNameEvidence_fewerThanTwoNameWords_isNoEvidence() {
        for displayName in ["Jane", "", "   ", "山田太郎", "김 철수", "J. S.", "Dr. Smith"] {
            XCTAssertEqual(sender(named: displayName).nameTokens, [], displayName.debugDescription)
            XCTAssertTrue(sender(named: displayName).isUnknown, displayName.debugDescription)
        }
        XCTAssertEqual(SignatureSender(displayName: nil, address: nil).nameTokens, [])
        XCTAssertFalse(sender(named: "Jane").isOwnNameRow("Jane"))
    }

    /// Revert-check: `SignatureSender.givenNameFirst(_:)` (without it "Smith, Jane" is
    /// "smith" then "jane", and the row "Jane Smith" does not close with the sender's last
    /// word).
    func testNameEvidence_familyNameBeforeAComma_isReadGivenNameFirst() {
        XCTAssertEqual(sender(named: "Smith, Jane").nameTokens, ["jane", "smith"])
        XCTAssertEqual(sender(named: "Doe, John Q.").nameTokens, ["john", "doe"])
        XCTAssertTrue(sender(named: "Smith, Jane").isOwnNameRow("Jane Smith"))
        XCTAssertTrue(sender(named: "Smith, Jane").isOwnNameRow("Jane M. Smith"))
        // The row is cut at its comma, so the header's own order names no row.
        XCTAssertFalse(sender(named: "Smith, Jane").isOwnNameRow("Smith, Jane"))
    }

    /// Revert-check: `withoutBracketedParts`, the " via " cut and the pronoun pass
    /// (`nameLineForNameTest`) in `SignatureSender.nameEvidence(from:)`: each form then
    /// keeps a word no row holds.
    /// HONEST SCOPE: the two quoted forms pin no step of their own. Quotes are punctuation
    /// at a word's edge, which the word rule trims with or without them.
    func testNameEvidence_bracketedPartViaPronounsAndQuotes_areLeftOut() {
        for displayName in [
            "Jane Smith (Example Corp)", "Jane Smith [Sales]", "Jane (JS) Smith", "Jane Smith via Example Docs",
            "\"Jane Smith\"", "\u{201C}Jane Smith\u{201D}", "Jane Smith (she/her)", "Jane Smith she/her",
        ] {
            XCTAssertEqual(sender(named: displayName).nameTokens, ["jane", "smith"], displayName)
        }
        // A part that is never closed stays, as words.
        XCTAssertEqual(sender(named: "Jane Smith (Example").nameTokens, ["jane", "smith", "example"])
        // Only brackets: read once, and nothing is left.
        XCTAssertEqual(sender(named: String(repeating: "(", count: 300)).nameTokens, [])
    }

    /// Revert-check: the `honorifics` and `nameSuffixes` test, and the two-letter rule, in
    /// `SignatureSender.nameTokens(in:)`.
    func testNameEvidence_honorificsSuffixesAndInitials_areNoNameWords() {
        XCTAssertEqual(sender(named: "Dr. Jane Q. Smith, PhD").nameTokens, ["jane", "smith"])
        XCTAssertEqual(sender(named: "Prof Jane Smith Jr.").nameTokens, ["jane", "smith"])
        XCTAssertEqual(sender(named: "Jane Smith, CPA").nameTokens, ["jane", "smith"])
        XCTAssertEqual(sender(named: "Mrs. Jane Smith Ph.D.").nameTokens, ["jane", "smith"])
        XCTAssertEqual(sender(named: "Jane Smith III").nameTokens, ["jane", "smith"])
    }

    /// Revert-check: the `isEmailAddressShapedDisplayName` guard, and the
    /// `maximumNameLength` and `maximumRowUTF16Count` guards, in
    /// `SignatureSender.nameEvidence(from:)`.
    func testNameEvidence_addressShapedOrOverlongName_isNoEvidence() {
        XCTAssertEqual(sender(named: "jane.smith@example.com").nameTokens, [])
        XCTAssertEqual(sender(named: "Jane Smith jane@example.com").nameTokens, [])
        let eightyOne = "Jane " + String(repeating: "a", count: 76)
        XCTAssertEqual(eightyOne.count, 81)
        XCTAssertEqual(sender(named: eightyOne).nameTokens, [])
        XCTAssertEqual(sender(named: String(eightyOne.dropLast())).nameTokens.count, 2)
        // Short once its bracketed part is gone, and still too long to read.
        let padded = "Jane Smith (" + String(repeating: "x", count: 400) + ")"
        XCTAssertEqual(sender(named: padded).nameTokens, [])
    }

    /// A bidi control inside a word is not punctuation at its edge, so unstripped it stays
    /// in the word and the word matches no row.
    /// Revert-check: `EmailNormalizer.strippingBidiControls` in
    /// `SignatureSender.nameEvidence(from:)`.
    func testNameEvidence_bidiControls_areStripped() {
        let wrapped = SignatureSender(displayName: "\u{202E}Jane\u{202C} \u{2066}Smith\u{2069}", address: nil)
        XCTAssertEqual(wrapped.nameTokens, ["jane", "smith"])
        XCTAssertTrue(wrapped.isOwnNameRow("Jane Smith"))
    }

    /// The limit the type's comment admits: what follows a comma in the header and is no
    /// listed suffix is read as more name words, in an order no row has.
    /// HONEST SCOPE: this pins a miss, not a rule; it holds with `givenNameFirst` reverted
    /// too (the words are then in the header's order, and still no row is all four).
    func testNameEvidence_firmOrUnlistedCredentialAfterAComma_matchesNoRow() {
        let withFirm = sender(named: "Jane Smith, Example Corp")
        XCTAssertEqual(withFirm.nameTokens, ["example", "corp", "jane", "smith"])
        XCTAssertFalse(withFirm.isOwnNameRow("Jane Smith"))
        XCTAssertFalse(withFirm.isOwnNameRow("Jane Smith, Example Corp"))
        XCTAssertFalse(sender(named: "Jane Smith, RN").isOwnNameRow("Jane Smith, RN"))
    }

    // MARK: - Name rows

    /// Revert-check: `SignatureSender.isOwnNameRow(_:)` (answering false, none is a name
    /// row); the `namePartSeparators` cut in `namePart(of:)` (the rows with a title then
    /// hold words the header lacks after the name).
    func testIsOwnNameRow_theNameAloneOrBeforeASeparator_isANameRow() {
        assertRows([
            "Jane Smith", "JANE SMITH", "  Jane Smith  ", "Jane Q. Smith (she/her)", "Jane Smith, Director",
            "Jane Smith \u{2022} Director", "Jane Smith \u{00B7} Director", "Jane Smith | jane@example.com | 555-123-4567",
            "Jane Smith - Director", "Jane Smith \u{2013} Director", "Jane Smith \u{2014} Director",
            "Jane Smith [Sales]", "Jane Smith / Sales", "Dr. Jane Smith, PhD", "Jane Smith Jr.",
        ], areOwnNameRows: true, of: jane)
        // A number after the name is no word; an organisation's name is evidence like a
        // person's, for a row that is that name.
        assertRows(["Example Billing", "Example Billing: 800-555-0100"], areOwnNameRows: true, of: sender(named: "Example Billing"))
    }

    /// A word before the name, or after it with no separator, makes the row no name row. A
    /// set of the name's words anywhere in the row took every one of these, and with them
    /// the lines of a message whose sender's name is made of common words.
    /// Revert-check: the first-and-last guard in `SignatureSender.holdsOwnName(_:)`.
    func testIsOwnNameRow_wordsAroundTheNameWithNoSeparator_isNoNameRow() {
        assertRows([
            "Jane Smith will call you", "Jane Smith will call", "Call Jane Smith", "Ask for Jane Smith",
            "Name: Jane Smith", "Attendees: Jane Smith, Bob Jones", "This is Jane Smith", "Jane Smith here",
            "Smith Jane", "Jane", "Smith", "Jane Smithson", "Bob Jones", "",
        ], areOwnNameRows: false, of: jane)
        assertRows(
            ["Will Grant access tomorrow?", "Will grant access tomorrow", "Grant will follow up"],
            areOwnNameRows: false, of: sender(named: "Will Grant")
        )
        assertRows(["Please mark price changes", "Price mark-up attached"], areOwnNameRows: false, of: sender(named: "Mark Price"))
        assertRows(["Rose gardener wanted"], areOwnNameRows: false, of: sender(named: "Rose Gardener"))
        assertRows(["Example billing questions", "Billing at Example"], areOwnNameRows: false, of: sender(named: "Example Billing"))
        assertRows(
            ["The Harbor Club of Springfield", "See you at the harbor club"],
            areOwnNameRows: false, of: sender(named: "The Harbor Club")
        )
        assertRows(["The Harbor Club of Springfield", "Dana"], areOwnNameRows: false, of: sender(named: "Harbor Club Courts"))
        assertRows(["Sender test"], areOwnNameRows: false, of: sender(named: "Test Sender"))
    }

    /// The text after the separator is not compared, but the row as a whole must be a field:
    /// a sentence that opens with the sender's name and a comma is the author's.
    /// Revert-check: `!EmailDOMQuoteRemover.readsAsTypedText(row)` in
    /// `SignatureSender.isOwnNameRow(_:)`.
    func testIsOwnNameRow_sentenceThatOpensWithTheName_isNoNameRow() {
        assertRows([
            "Jane Smith, our CFO, will join us on Thursday",
            "Jane Smith - see the attached notes below",
            "Jane Smith (please call before noon tomorrow)",
            "Jane Smith | Senior Vice President of Global Sales Operations and Regional Field Marketing Enablement Programs",
        ], areOwnNameRows: false, of: jane)
        // The same test refuses a name typed all in lowercase, which is two typed words: a
        // miss the field test accepts.
        XCTAssertFalse(jane.isOwnNameRow("jane smith"))
    }

    /// A figure beside the name is what the row was typed for: an amount, an order's number, an
    /// appointment (review comment on PR 771). A phone number's, an address's and a link's are not.
    /// Revert-check: `!Self.holdsFigureOfItsOwn(row)` in `SignatureSender.isOwnNameRow(_:)` for the
    /// first list, and either pattern `holdsFigureOfItsOwn(_:)` takes out for the second.
    func testIsOwnNameRow_figureBesideTheName_isNoNameRowUnlessAContactDetails() {
        let harbor = sender(named: "Harbor Dental")
        assertRows([
            "Harbor Dental $450.00", "Harbor Dental 450.00", "Harbor Dental \u{20AC}450", "Harbor Dental #20418",
            "Harbor Dental - 12/29/2026", "Harbor Dental 2026-12-29", "Harbor Dental 24/7", "Harbor Dental, Suite 400",
            "Harbor Dental #212-555-0142", "Harbor Dental 5550142", "Harbor Dental | 212-555-0142 | $450.00",
            "Harbor Dental \u{0664}\u{0665}\u{0660}",
        ], areOwnNameRows: false, of: harbor)
        assertRows([
            "Harbor Dental 212-555-0142", "Harbor Dental | (212) 555-0142", "Harbor Dental | +1 212.555.0142 ext. 12",
            "Harbor Dental | +44 20 7946 0958", "Harbor Dental | front2@harbor.example.com",
            "Harbor Dental | www.harbor24.example.com", "Harbor Dental | https://harbor.example.com/24",
        ], areOwnNameRows: true, of: harbor)
    }

    /// A row that is no typed text by its words and is still the author speaking: a question,
    /// or the first person.
    /// Revert-check: `!EmailDOMQuoteRemover.isInTheAuthorsVoice(row)` in
    /// `SignatureSender.isOwnNameRow(_:)`.
    func testIsOwnNameRow_rowInTheAuthorsVoice_isNoNameRow() {
        for row in ["Jane Smith?", "Jane Smith | Me", "Jane Smith, I"] {
            XCTAssertFalse(EmailDOMQuoteRemover.readsAsTypedText(row), "Fixture: \(row) must not read as typed text")
            XCTAssertFalse(jane.isOwnNameRow(row), row)
        }
    }

    /// Revert-check: `maximumMiddleTokenCount` in `SignatureSender.holdsOwnName(_:)` (the
    /// row with three other words passes), and the in-order match there (dropped, "Ludwig
    /// Beethoven" names a sender whose header holds "van").
    func testIsOwnNameRow_middleNames_atMostTwoAndTheHeadersWordsAllPresent() {
        assertRows(["Jane Marie Smith", "Jane Marie Louise Smith", "Jane M. Smith"], areOwnNameRows: true, of: jane)
        assertRows(["Jane Marie Louise Anne Smith"], areOwnNameRows: false, of: jane)

        let ludwig = sender(named: "Ludwig van Beethoven")
        assertRows(["Ludwig van Beethoven", "LUDWIG VAN BEETHOVEN"], areOwnNameRows: true, of: ludwig)
        assertRows(["Ludwig Beethoven", "L. van Beethoven", "Ludwig Beethoven van"], areOwnNameRows: false, of: ludwig)

        let mary = sender(named: "Mary de la Cruz")
        assertRows(["Mary de la Cruz", "Mary De La Cruz, CPA"], areOwnNameRows: true, of: mary)
        assertRows(["Mary Cruz", "Mary la de Cruz"], areOwnNameRows: false, of: mary)
    }

    /// Revert-check: the fold, and the two apostrophe replacements, in
    /// `SignatureSender.nameTokens(in:)`.
    func testIsOwnNameRow_caseDiacriticsAndApostrophes_areFolded() {
        let mary = sender(named: "Mary-Jane O'Neil")
        assertRows(
            ["Mary-Jane O'Neil", "Mary-Jane O\u{2019}Neil", "Mary-Jane O\u{02BC}Neil", "MARY-JANE O'NEIL", "Mary-Jane O'Neil - Partner"],
            areOwnNameRows: true, of: mary
        )
        assertRows(["Mary Jane O'Neil", "Mary-Jane ONeil"], areOwnNameRows: false, of: mary)
        assertRows(["JOSE ALVAREZ", "José Álvarez", "Jose\u{301} A\u{301}lvarez"], areOwnNameRows: true, of: sender(named: "José Álvarez"))
        assertRows(["Jose Alvarez"], areOwnNameRows: true, of: sender(named: "JOSÉ ÁLVAREZ"))
    }

    /// A name with no space between its words is one word, in the header and in the row.
    /// HONEST SCOPE: a miss the rule accepts; it pins that such a name is never matched by
    /// a part of it.
    func testIsOwnNameRow_namesWrittenWithoutASpace_matchOnlyAsWritten() {
        let yamada = sender(named: "山田 太郎")
        XCTAssertTrue(yamada.isOwnNameRow("山田 太郎"))
        XCTAssertFalse(yamada.isOwnNameRow("山田太郎"))
        XCTAssertFalse(yamada.isOwnNameRow("山田"))
    }

    /// The pronouns come off before the row is cut at its first separator: their own "/" is
    /// one, and cut there the name part ends "she".
    /// Revert-check: `SignatureSignOffPolicy.nameLineForNameTest(row)` ahead of
    /// `namePart(of:)` in `SignatureSender.isOwnNameRow(_:)`.
    func testIsOwnNameRow_trailingPronounsWithNoBrackets_areRemovedBeforeTheCut() {
        let avery = sender(named: "Avery Fenwick")
        assertRows(["Avery R. Fenwick she/her/hers", "Avery Fenwick they/them", "Avery Fenwick (he/him)"], areOwnNameRows: true, of: avery)
    }

    /// Each of these is a name row by its words; it is refused for its size alone, before
    /// anything is folded.
    /// Revert-check: the `maximumRowUTF16Count` guard in `SignatureSender.isOwnNameRow(_:)`
    /// (first row), and the `maximumNameLength` guard in `namePart(of:)` (second row).
    func testIsOwnNameRow_overlongRowOrNamePart_isRefused() {
        let longTitle = "Jane Smith, " + String(repeating: "A", count: 400)
        XCTAssertFalse(jane.isOwnNameRow(longTitle))
        XCTAssertTrue(jane.isOwnNameRow("Jane Smith, " + String(repeating: "A", count: 300)))

        let spacedOut = "Jane" + String(repeating: " ", count: 80) + "Smith"
        XCTAssertFalse(jane.isOwnNameRow(spacedOut))
        XCTAssertTrue(jane.isOwnNameRow("Jane" + String(repeating: " ", count: 60) + "Smith"))
    }

    /// Revert-check: `maximumNamePartWordCount` in `SignatureSender.isOwnNameRow(_:)`.
    func testIsOwnNameRow_moreThanSixWordsInTheNamePart_isRefused() {
        XCTAssertTrue(jane.isOwnNameRow("Dr. Prof. J. Q. Jane Smith"))
        XCTAssertFalse(jane.isOwnNameRow("Dr. Prof. J. Q. R. Jane Smith"))
    }

    /// A hyphen ends the name part only between two spaces.
    /// Revert-check: the white-space test around "-" in `SignatureSender.namePart(of:)`
    /// (cut at any hyphen, "Mary-Jane O'Neil" is the one word "Mary").
    func testIsOwnNameRow_hyphenInsideAName_isNoSeparator() {
        XCTAssertTrue(sender(named: "Mary-Jane O'Neil").isOwnNameRow("Mary-Jane O'Neil"))
        XCTAssertTrue(sender(named: "Anne Smith-Jones").isOwnNameRow("Anne Smith-Jones - Director"))
        XCTAssertFalse(sender(named: "Anne Smith").isOwnNameRow("Anne Smith-Jones"))
    }

    // MARK: - Address

    /// Revert-check: `SignatureSender.addressEvidence(from:)` (its trim, its lowercasing, its
    /// one-"@" rule and its length bound).
    func testAddressEvidence_isTrimmedLowercasedAndHoldsOneAt() {
        XCTAssertEqual(SignatureSender(displayName: nil, address: "  Jane@Example.COM \n").address, "jane@example.com")
        for address in ["", "   ", "jane", "jane@example.com@example.org", String(repeating: "a", count: 250) + "@example.com"] {
            XCTAssertNil(SignatureSender(displayName: nil, address: address).address, address.debugDescription)
        }
        XCTAssertNil(SignatureSender(displayName: nil, address: nil).address)
    }

    /// Revert-check: `SignatureSender.holdsOwnAddress(_:)` (answering false).
    func testHoldsOwnAddress_theWholeAddressInAnyCase_isFound() {
        for text in [
            "jane@example.com", "Email: Jane@Example.com", "<jane@example.com>", "Reach me at jane@example.com.",
            "jane@example.com, 555-1212", "E: JANE@EXAMPLE.COM | M: 555-1212", "bob@example.com / jane@example.com",
            "(jane@example.com)", "mailto:jane@example.com",
        ] {
            XCTAssertTrue(jane.holdsOwnAddress(text), text)
        }
    }

    /// Revert-check: the tests of the scalar before and after a match in
    /// `SignatureSender.holdsOwnAddress(_:)` (each of the first six is then found).
    func testHoldsOwnAddress_insideALongerAddress_isNotFound() {
        for text in [
            "x.jane@example.com", "mary-jane@example.com", "maryjane@example.com", "jane@example.com.au",
            "jane@example.community", "jane@example.com-archive.example", "bob@example.com", "jane at example.com", "",
        ] {
            XCTAssertFalse(jane.holdsOwnAddress(text), text)
        }
        // An address longer than the text is not searched for.
        XCTAssertFalse(jane.holdsOwnAddress("jane@"))
    }

    /// Revert-check: `SignatureSender.holdsOwnAddress(inLinkTarget:)` (answering false; and
    /// its scheme test, answering for any target).
    func testHoldsOwnAddressInLinkTarget_mailtoToTheAddress_isFound() {
        for target in [
            "mailto:jane@example.com", "MAILTO:Jane@Example.com?subject=Hi%20there", " mailto:jane@example.com ",
            "mailto:bob@example.com,jane@example.com", "mailto:jane%40example.com", "mailto:%20jane@example.com",
        ] {
            XCTAssertTrue(jane.holdsOwnAddress(inLinkTarget: target), target)
        }
        for target in [
            "https://example.com/jane@example.com", "jane@example.com", "mailto:bob@example.com",
            "mailto:x.jane@example.com", "tel:5551212", "callto:jane@example.com",
            "mailto:?subject=jane@example.com", "mailto:", "",
        ] {
            XCTAssertFalse(jane.holdsOwnAddress(inLinkTarget: target), target)
        }
    }

    // MARK: - Unknown, own mail, equality and the cache key

    /// Revert-check: the `nameTokens.isEmpty` and `address` guards that open
    /// `isOwnNameRow`, `holdsOwnAddress(_:)` and `holdsOwnAddress(inLinkTarget:)`.
    func testUnknown_answersFalseToEverything() {
        let unknown = SignatureSender.unknown
        XCTAssertTrue(unknown.isUnknown)
        XCTAssertFalse(unknown.isOwnNameRow("Jane Smith"))
        XCTAssertFalse(unknown.isOwnNameRow(""))
        // A row with no name word in it holds every one of no words: without the guard it
        // would name a sender that has no name.
        XCTAssertFalse(unknown.isOwnNameRow("555-123-4567"))
        XCTAssertFalse(SignatureSender(displayName: "Jane", address: "jane@example.com").isOwnNameRow("555-123-4567"))
        XCTAssertFalse(unknown.holdsOwnAddress("jane@example.com"))
        XCTAssertFalse(unknown.holdsOwnAddress(""))
        XCTAssertFalse(unknown.holdsOwnAddress(inLinkTarget: "mailto:jane@example.com"))
        XCTAssertFalse(unknown.holdsOwnAddress(inLinkTarget: "mailto:"))

        // Each kind of evidence answers for itself alone.
        let nameOnly = SignatureSender(displayName: "Jane Smith", address: nil)
        XCTAssertFalse(nameOnly.isUnknown)
        XCTAssertFalse(nameOnly.holdsOwnAddress("jane@example.com"))
        let addressOnly = SignatureSender(displayName: nil, address: "jane@example.com")
        XCTAssertFalse(addressOnly.isUnknown)
        XCTAssertFalse(addressOnly.isOwnNameRow("Jane Smith"))
    }

    /// Own mail is the user's text and derives as it did when it was typed, so its sender is
    /// no evidence whatever its header says.
    /// Revert-check: `isFromMe ? .unknown` in `SignatureSender.of(senderName:senderEmail:isFromMe:)`.
    func testOf_ownMail_isUnknown_andReceivedMailIsItsHeader() {
        XCTAssertEqual(SignatureSender.of(senderName: "Jane Smith", senderEmail: "jane@example.com", isFromMe: true), .unknown)
        XCTAssertEqual(SignatureSender.of(senderName: "Jane Smith", senderEmail: "jane@example.com", isFromMe: false), jane)
        XCTAssertEqual(SignatureSender.of(senderName: nil, senderEmail: nil, isFromMe: false), .unknown)
    }

    /// Two spellings of one header are one sender: the bubble's row model trims the address
    /// and `Message` does not, and the verdict's writers and the loader must still compare
    /// equal for the same row.
    /// Revert-check: the trim and lowercasing in `addressEvidence(from:)`, and the fold in
    /// `nameTokens(in:)`, which the synthesized `==` compares.
    func testEquality_sameEvidenceInAnotherSpelling_isTheSameSender() {
        XCTAssertEqual(
            SignatureSender(displayName: "Test Sender", address: " Sender@Example.com "),
            SignatureSender(displayName: "test  sender", address: "sender@example.com")
        )
        XCTAssertEqual(SignatureSender(displayName: " ", address: " "), .unknown)
        XCTAssertEqual(SignatureSender(displayName: "Jane", address: "not an address"), .unknown)
        XCTAssertNotEqual(jane, SignatureSender(displayName: "Jane Smith", address: "jane@example.org"))
        XCTAssertNotEqual(jane, SignatureSender(displayName: "Jane Smyth", address: "jane@example.com"))
        XCTAssertEqual(Set([jane, SignatureSender(displayName: "JANE SMITH", address: "JANE@EXAMPLE.COM")]).count, 1)
    }

    /// Revert-check: `SignatureSender.cacheKeyComponent` (a constant, every sender shares one
    /// cache entry; the text, a key holds a name and an address).
    func testCacheKeyComponent_isUnknownForNoEvidence_andADigestThatDiffersBySender() {
        XCTAssertEqual(SignatureSender.unknown.cacheKeyComponent, "unknown")
        XCTAssertEqual(SignatureSender(displayName: "Jane", address: nil).cacheKeyComponent, "unknown")

        let component = jane.cacheKeyComponent
        XCTAssertEqual(component.count, 16)
        XCTAssertFalse(component.contains("jane"))
        XCTAssertFalse(component.contains("example"))
        XCTAssertEqual(component, SignatureSender(displayName: "JANE SMITH", address: " Jane@Example.com").cacheKeyComponent)

        let others = [
            SignatureSender(displayName: "Jane Smith", address: nil),
            SignatureSender(displayName: nil, address: "jane@example.com"),
            SignatureSender(displayName: "Jane Smith", address: "jane@example.org"),
            SignatureSender(displayName: "Jane Smyth", address: "jane@example.com"),
            SignatureSender(displayName: "Janes Mith", address: "jane@example.com"),
        ]
        XCTAssertEqual(Set(others.map(\.cacheKeyComponent) + [component, "unknown"]).count, others.count + 2)
    }

    // MARK: - Where a sender is read from

    /// Ingest's sender is the From header's name and address by the readers the persister
    /// stores the row's with, so the row's own sender is ingest's.
    /// Revert-check: `ProcessedHeaders.signatureSender` (reading another header, or dropping
    /// `isFromMe`).
    func testProcessedHeadersSignatureSender_isTheFromHeaderAsThePersisterStoresIt() {
        var headers = ProcessedHeaders()
        XCTAssertEqual(headers.signatureSender, .unknown)

        headers.from = "\"Smith, Jane\" <Jane@Example.com>"
        headers.replyTo = "Bob Jones <bob@example.com>"
        XCTAssertEqual(headers.signatureSender, jane)
        XCTAssertEqual(
            headers.signatureSender,
            SignatureSender(
                displayName: EmailNormalizer.extractDisplayName(from: "\"Smith, Jane\" <Jane@Example.com>"),
                address: EmailNormalizer.extractEmail(from: "\"Smith, Jane\" <Jane@Example.com>")
            )
        )

        headers.isFromMe = true
        XCTAssertEqual(headers.signatureSender, .unknown)
    }
}
