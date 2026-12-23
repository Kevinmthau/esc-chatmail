import XCTest
@testable import esc_chatmail

/// The conversation list's line of a message (`Message.cleanedSnippet`) is the bubble's text on
/// one line, from the same derivation (`ChatBubbleTextProcessingResult.listLine`), less a
/// signature the bubble was not sure of. It had a cleanup of its own until 2026-12-23, and the two
/// disagreed both ways.
final class ListLineDerivationTests: XCTestCase {

    private struct Corpus: Decodable {
        struct HTMLCase: Decodable { let id: String; let inputHTML: String }
        struct PlainCase: Decodable { let id: String; let input: String }
        let htmlToBubbleTextCases: [HTMLCase]
        let richHTMLDetectionCases: [HTMLCase]
        let plainTextQuoteCleanupCases: [PlainCase]
    }

    private func corpus() throws -> Corpus {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "golden_message_corpus", withExtension: "json"))
        return try JSONDecoder().decode(Corpus.self, from: Data(contentsOf: url))
    }

    private func onOneLine(_ text: String?) -> String? {
        text.map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    }

    /// What ingest stores for each corpus body, against the preview it derives with no sign-off
    /// formatting: the same line, or how it begins. Every body is under the cap.
    ///
    /// Revert-check: `cleanedSnippet` in `MessageProcessor.processGmailMessage` taken from any
    /// other derivation (the plain-text scorer over the cleaned HTML, as it was) fails this.
    func testIngest_storesHowTheBubblesTextBegins_forEveryCorpusBody() async throws {
        var shorter = Set<String>()
        let corpus = try corpus()
        let bodies = (corpus.htmlToBubbleTextCases + corpus.richHTMLDetectionCases).map { ($0.id, $0.inputHTML, "text/html") }
            + corpus.plainTextQuoteCleanupCases.map { ($0.id, $0.input, "text/plain") }
        var compared = 0
        for (id, body, mimeType) in bodies {
            let ingested = try await MessageProcessor().processGmailMessage(message(body, mimeType: mimeType), myAliases: ["me@example.com"])
            let processed = try XCTUnwrap(ingested, id)
            // From the body ingest stored, as the repair and the bubble read it: a raw source sent as
            // a plain part is unwrapped there, and can hold an HTML part of its own.
            let bubble = processed.storedHTML.map {
                ChatBubbleTextProcessor.htmlCompatibilityFallback(
                    from: $0, classifyRichContent: false, formatSignOffLineBreaks: false, sender: .unknown
                ).mainText
            } ?? ChatBubbleTextProcessor.plainTextOnlyFallback(
                from: processed.plainTextBody, formatSignOffLineBreaks: false, sender: .unknown
            ).mainText
            guard let bubble else { continue }
            compared += 1
            let line = try XCTUnwrap(processed.cleanedSnippet, id), whole = try XCTUnwrap(onOneLine(bubble))
            XCTAssertTrue(whole.hasPrefix(line), "\(id): \(line.debugDescription) is not how \(whole.debugDescription) begins")
            if line != whole { shorter.insert(id) }
        }
        XCTAssertGreaterThan(compared, 180)
        // The two bodies whose bubble keeps rows under a sign-off that the list leaves out.
        XCTAssertEqual(shorter, [
            "html_sender_named_signature_with_label_cells_removed",
            "html_video_linked_image_after_signature_same_block_preserved"
        ])
    }

    // MARK: - Hidden text

    /// A preheader is written for a client's own list and drawn nowhere in the message. The list
    /// line left it out and the bubble showed it.
    ///
    /// Revert-check: `skippingHidden: true` in `extractPlainTextFromHTML` fails this.
    func testBubbleAndListLine_leaveOutWhatTheEmailHides() {
        for hidden in [
            "<div style=\"display:none;max-height:0\">Preheader text</div>",
            "<p hidden>Preheader text</p>",
            "<div style=\"max-height:0;overflow:hidden\">Preheader text</div>"
        ] {
            let derived = derive("<html><body>\(hidden)<div>Your table is booked.</div></body></html>")
            XCTAssertEqual(derived.mainText, "Your table is booked.", hidden)
            XCTAssertEqual(derived.listLine, "Your table is booked.", hidden)
        }
    }

    /// Outlook for Windows alone reads `mso-hide`: every other client draws this wrapper, and
    /// Outlook its own copy in the comment.
    ///
    /// Revert-check: `.outlookHidden` in `HiddenElementStyle.Declarations.drawnByWebKit` fails
    /// this.
    func testBubble_readsAWrapperHiddenFromOutlookAlone() {
        let derived = derive(
            "<!--[if mso]><p>The meeting moved to 3pm.</p><![endif]--><div style=\"mso-hide:all\"><p>The meeting moved to 3pm.</p></div>"
        )

        XCTAssertEqual(derived.mainText, "The meeting moved to 3pm.")
    }

    /// A body whose every word is hidden has no HTML text, and ingest takes the plain part. The
    /// recovery for malformed HTML has no test for a hidden element and would give it back.
    ///
    /// Revert-check: `skippingHidden ? "" : text` in `TextProcessing.extractPlainText` fails this.
    func testIngest_bodyHiddenWhole_takesThePlainPart() async throws {
        let html = "<html><body><div style=\"display:none\">Tracking text nobody sees</div></body></html>"
        XCTAssertNil(derive(html).mainText)
        XCTAssertNil(derive(html).listLine)

        let ingested = try await MessageProcessor().processGmailMessage(
            message(html, mimeType: "text/html", plainText: "Your order has shipped."), myAliases: ["me@example.com"]
        )
        let processed = try XCTUnwrap(ingested)
        XCTAssertEqual(processed.chatPreviewText, "Your order has shipped.")
        XCTAssertEqual(processed.cleanedSnippet, "Your order has shipped.")
    }

    /// The repeated-signature rule compares the text with quoted history word for word, so both
    /// must be read without what the email hides.
    ///
    /// Revert-check: `skippingHidden: true` in `processHTML`'s history projection fails this.
    func testRepeatedSignature_thatHoldsAHiddenElement_stillMatchesItsQuotedCopy() {
        let plain = RepeatedCorporateSignatureFixture.html()
        let withHidden = plain.replacingOccurrences(
            of: RepeatedCorporateSignatureFixture.contactLines[0],
            with: RepeatedCorporateSignatureFixture.contactLines[0] + "<span style=\"display:none\">tracking</span>"
        )
        XCTAssertNotEqual(plain, withHidden, "Fixture: the signature is in the body and in its quote")

        XCTAssertEqual(derive(withHidden).mainText, derive(plain).mainText)
        XCTAssertEqual(derive(withHidden).listLine, onOneLine(RepeatedCorporateSignatureFixture.expectedChatText))
    }

    // MARK: - Never capped

    private static let longLines = (1...1_600).map { "Line \($0) of the log the author pasted here" }

    /// The bubble ends at the cap and the list's search still reads the last line.
    ///
    /// Revert-check: `listLine(of:capped:remainder:)` leaving out the remainder fails both.
    func testListLine_ofABodyPastTheCap_holdsItsLastLine() {
        let html = derive(Self.longLines.map { "<p>\($0).</p>" }.joined())
        XCTAssertGreaterThan(Self.longLines.joined().utf16.count, 65_536, "Fixture: past the cap")
        XCTAssertEqual(html.mainText?.contains("Line 1600 "), false)
        XCTAssertEqual(html.listLine, Self.longLines.map { $0 + "." }.joined(separator: " "))

        let text = Self.longLines.map { $0 + "." }.joined(separator: "\n")
        let plain = ChatBubbleTextProcessor.plainTextOnlyFallback(from: text, sender: .unknown)
        XCTAssertEqual(plain.mainText?.contains("Line 1600 "), false)
        XCTAssertEqual(plain.listLine, Self.longLines.map { $0 + "." }.joined(separator: " "))
    }

    /// A digest of signed entries, longer than the cap. Wherever the cap falls, the end of the
    /// capped text is no message's end, and the entries after it stay in the line.
    ///
    /// Revert-check: `listLine(of:capped:remainder:)` asking for a signature whatever the
    /// remainder fails this.
    func testListLine_ofADigestPastTheCap_holdsItsLastEntry() {
        let entry = "The meeting moved to a later date.\n\nThanks,\nJane\n555-123-4567\njane@example.com\n\n"
        for shift in stride(from: 0, to: entry.count, by: 6) {
            let text = String(repeating: "x", count: shift) + "\n\n" + String(repeating: entry, count: 900) + "The very last line."
            XCTAssertGreaterThan(text.utf16.count, 65_536, "Fixture: past the cap")
            let derived = ChatBubbleTextProcessor.plainTextOnlyFallback(from: text, sender: .unknown)
            XCTAssertEqual(derived.listLine?.hasSuffix("The very last line."), true, "shift \(shift)")
        }
    }

    /// Where a quote was cut ahead of the cap, what lies past it is quote too.
    ///
    /// Revert-check: `isWhole` in `listLine(of:capped:remainder:)` answering true fails both.
    func testListLine_ofABodyWhoseQuoteRunsPastTheCap_endsWhereTheBubbleDoes() {
        let quote = Self.longLines.map { "&gt; \($0)" }.joined(separator: "<br>")
        let html = derive("<div>That works for me.</div><div>\(quote)</div>")
        XCTAssertEqual(html.mainText, "That works for me.")
        XCTAssertEqual(html.listLine, "That works for me.")

        let forward = "See the log below.\n\n---------- Forwarded message ---------\n" + Self.longLines.joined(separator: "\n")
        let plain = ChatBubbleTextProcessor.plainTextOnlyFallback(from: forward, sender: .unknown)
        XCTAssertEqual(plain.listLine, onOneLine(plain.mainText))
        XCTAssertEqual(plain.listLine?.contains("Line 1600 "), false)
    }

    // MARK: - Sign-offs

    /// The formatter writes a comma after a closing that has none, and is off for the user's own
    /// mail: the list line would have differed by who sent the message.
    ///
    /// Revert-check: `listLine` read from the formatted text in `extractPlainTextFromHTML` fails
    /// this.
    func testListLine_isReadBeforeSignOffFormatting() {
        let html = "<div>That works for me. Thanks</div>"
        let formatted = ChatBubbleTextProcessor.htmlCompatibilityFallback(from: html, classifyRichContent: false, sender: .unknown)
        let own = ChatBubbleTextProcessor.htmlCompatibilityFallback(
            from: html, classifyRichContent: false, formatSignOffLineBreaks: false, sender: .unknown
        )

        XCTAssertEqual(formatted.mainText, "That works for me.\n\nThanks,", "Fixture: the formatter adds a comma")
        XCTAssertEqual(formatted.listLine, "That works for me. Thanks")
        XCTAssertEqual(formatted.listLine, own.listLine)
    }

    /// The user's own reply, typed with a signature the bubble shows: the conversation's line does
    /// not change when Gmail's copy replaces the optimistic row.
    ///
    /// Revert-check: `removeSignatureForListLine` answering nil fails this.
    ///
    /// HONEST SCOPE: only for a signature under a sign-off. Contact details the user typed with
    /// none ("Here is my info", a name, a phone) are all in the echo's line, and the optimistic
    /// row's still leaves them out, so there the line grows when the copy arrives. That one is the
    /// plain-text scorer's (`EmailTextProcessor.createCleanSnippet`), and deriving it as the echo's
    /// is a change to the send path.
    func testOwnMail_signedReply_echoesListLineIsTheOptimisticRows() {
        let typed = ["I can do Tuesday.", "Best regards,", "Kevin Example", "Managing Partner | Example Capital", "www.example.com"]
        let optimistic = EmailTextProcessor.createCleanSnippet(from: typed.joined(separator: "\n"), maxLength: Int.max, sender: .unknown)
        let echo = ChatBubbleTextProcessor.htmlCompatibilityFallback(
            from: typed.map { "<div>\($0)</div>" }.joined(), classifyRichContent: false,
            formatSignOffLineBreaks: false, sender: .unknown
        )

        XCTAssertEqual(optimistic, "I can do Tuesday. Best regards, Kevin Example")
        XCTAssertEqual(echo.listLine, optimistic)
        XCTAssertEqual(onOneLine(echo.mainText), typed.joined(separator: " "), "Fixture: the bubble keeps the rows")
    }

    /// The difference the test above names, pinned so that a change to either side is seen.
    func testOwnMail_contactDetailsWithNoSignOff_echoesListLineHoldsThemAll() {
        let typed = "Here is my info\nKevin Example\n555-123-4567\nkevin@example.com"
        let echo = ChatBubbleTextProcessor.plainTextOnlyFallback(from: typed, formatSignOffLineBreaks: false, sender: .unknown)

        XCTAssertEqual(EmailTextProcessor.createCleanSnippet(from: typed, maxLength: Int.max, sender: .unknown), "Here is my info")
        XCTAssertEqual(echo.listLine, onOneLine(typed))
    }

    // MARK: - Signatures the bubble keeps

    private static let jane = SignatureSender(displayName: "Jane Smith", address: "jane@acme.example.com")

    /// One phone under a closing, or a signature in plain text whose rows the bubble joins.
    ///
    /// Revert-check: `removeSignatureForListLine` answering nil fails each; reading it from the
    /// unwrapped text in `processPlainText` fails the last.
    func testListLine_leavesOutASignatureTheBubbleIsNotSureOf() {
        func html(_ lines: [String], _ sender: SignatureSender) -> String? {
            MessageProcessor.deriveHTMLCleanedSnippet(from: lines.map { "<div>\($0)</div>" }.joined(), sender: sender)
        }
        XCTAssertEqual(html(["See you then.", "Best,", "Jane Smith", "555-123-4567"], .unknown), "See you then. Best, Jane Smith")
        XCTAssertEqual(html(["See you then.", "Thanks,", "Jane", "c: 555-123-4567"], .unknown), "See you then. Thanks, Jane")

        let plain = "See you then.\n\nJane Smith\nDirector of Sales\n555-123-4567\njane@acme.example.com"
        XCTAssertEqual(ChatBubbleTextProcessor.plainTextOnlyFallback(from: plain, sender: Self.jane).listLine, "See you then.")
    }

    /// People the author recommends are what the message says, and the scorer takes them for a
    /// signature: no closing above them, and the first is not the sender.
    ///
    /// Revert-check: `removeSignatureForListLine` returning `kept` whatever opens it fails this.
    func testListLine_keepsSomeoneElsesDetails() {
        let body = "Here is the plumber I recommend.\n\nJohn Rivera\nMaster Plumber, Owner\njohn@plumbing.example.com\n415-555-1212"
        let derived = ChatBubbleTextProcessor.plainTextOnlyFallback(from: body, sender: Self.jane)

        XCTAssertEqual(derived.listLine, onOneLine(derived.mainText))
        XCTAssertEqual(derived.listLine?.contains("John Rivera"), true)
    }

    /// Some templates draw the text a preheader's class is on, and a class hides nothing.
    ///
    /// Revert-check: a class test in `EmailDocument.isKeptFromTheEye` fails this.
    func testBubble_readsTextWhoseClassAloneSaysPreheader() {
        let derived = derive("<table><tr><td class=\"preheader\">Your package arrives Tuesday.</td></tr></table><p>Thanks for shopping.</p>")

        XCTAssertEqual(derived.mainText?.contains("Your package arrives Tuesday."), true)
    }

    // MARK: - Helpers

    private func derive(_ html: String) -> ChatBubbleTextProcessingResult {
        MessageProcessor.deriveHTMLChatPreviewAndVerdict(from: html, classifiesRichContent: false, sender: .unknown)
    }

    private func message(_ body: String, mimeType: String, plainText: String? = nil) -> GmailMessage {
        let parts = [(mimeType, body), ("text/plain", plainText)].enumerated().compactMap { index, item -> MessagePart? in
            guard let content = item.1 else { return nil }
            return MessagePart(
                partId: "0.\(index)", mimeType: item.0, filename: nil, headers: nil,
                body: MessageBody(size: content.utf8.count, data: Data(content.utf8).base64EncodedString(), attachmentId: nil),
                parts: nil
            )
        }
        return GmailMessage(
            id: "list-line", threadId: "t-list-line", labelIds: ["INBOX"], snippet: nil, historyId: nil,
            internalDate: "1704067200000",
            payload: MessagePart(
                partId: "0", mimeType: "multipart/alternative", filename: nil,
                headers: [MessageHeader(name: "From", value: "sender@nowhere.invalid"), MessageHeader(name: "To", value: "me@example.com")],
                body: nil, parts: parts
            ),
            sizeEstimate: nil
        )
    }
}
