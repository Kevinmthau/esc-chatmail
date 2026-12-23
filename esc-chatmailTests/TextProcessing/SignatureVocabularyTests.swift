import SwiftSoup
import XCTest
@testable import esc_chatmail

/// Three readings the signature passes share: which words are a title, how much a delimiter line
/// may cut, and which styles hide an element. All names, addresses and numbers are invented.
final class SignatureVocabularyTests: XCTestCase {

    // MARK: - Titles

    private static let contacts = "\njane@acme.example.com\n415-555-0142"

    /// "cto" is in "October", "coo" in "Cool", "vp" in "RSVP". Each made a title of the author's
    /// own line above two contact rows, and it went with them.
    ///
    /// Revert-check: `containsTitleKeyword` matching a substring of the line fails each.
    func testPlainScorer_wordsThatHoldATitle_areNoTitle() {
        for line in ["See you in October", "Cool with me", "RSVP by Friday", "The contractor confirmed"] {
            let text = "Lunch works for me\n\(line)" + Self.contacts
            let kept = PlainTextSignatureRemover.removeSignature(from: text, sender: .unknown)
            XCTAssertTrue(kept.contains(line), "\(line): \(kept.debugDescription)")
        }
        let alone = "Cool with me" + Self.contacts
        XCTAssertTrue(PlainTextSignatureRemover.removeSignature(from: alone, sender: .unknown).contains("Cool with me"))
    }

    /// Titles the substring read by accident, and plurals, are still titles.
    ///
    /// Revert-check: each word taken out of `titleKeywords`, or the plural `s`, fails its line.
    func testPlainScorer_titlesAndTheirPlurals_areTitles() {
        for title in [
            "EVP, Operations", "SVP - Lending", "AVP, Risk", "Project coordinator, Acme", "Cofounder, Acme",
            "Co-founder, Acme", "Vice President, Sales", "Smith & Associates, attorneys", "Board of directors, Acme"
        ] {
            let text = "See attached.\n\nJane Doe\n\(title)" + Self.contacts
            XCTAssertEqual(PlainTextSignatureRemover.removeSignature(from: text, sender: .unknown), "See attached.", title)
        }
    }

    // MARK: - Delimiters

    private static let sections = (0..<30).map {
        "Section \($0). The committee reviewed the figures for the quarter and approved the next step without changes."
    }
    private static let longSignature = ["Jane Doe", "Acme GmbH", "Example Street 12", "jane@acme.example.com"]
        + (0..<14).map { "Diese Nachricht ist vertraulich und nur für den Empfänger bestimmt; Absatz \($0) der Erklärung folgt hier in voller Länge ohne Kürzung, damit nichts fehlt." }

    /// Revert-check: `SignatureDelimiterPolicy.cuts` answering true fails both.
    func testDelimiter_overSectionsTheAuthorTyped_cutsNothing() {
        let text = "Summary first.\n\n--\n\n" + Self.sections.joined(separator: "\n\n")
        XCTAssertEqual(PlainTextSignatureRemover.removeSignature(from: text, sender: .unknown), text)

        let html = "<p>Summary first.</p><p>--</p>" + Self.sections.map { "<p>\($0)</p>" }.joined()
        let bubble = MessageProcessor.deriveHTMLChatPreview(from: html, sender: .unknown)
        XCTAssertEqual(bubble?.contains("Section 0."), true)
        XCTAssertEqual(bubble?.contains("Section 29."), true)
    }

    /// As long as the sections above, but it opens with a name.
    ///
    /// Revert-check: `cuts` asking `firstWithinTypedBound` alone fails both.
    func testDelimiter_overASignatureWithALongDisclaimer_cutsIt() {
        XCTAssertGreaterThan(Self.longSignature.joined().count, 2_000, "Fixture: longer than a typed passage may be")
        for delimiter in ["-- ", "--", "---", "___"] {
            let text = "Viele Grüße\n\n\(delimiter)\n" + Self.longSignature.joined(separator: "\n")
            XCTAssertEqual(PlainTextSignatureRemover.removeSignature(from: text, sender: .unknown), "Viele Grüße", delimiter)
        }
        let html = "<p>Viele Grüße</p><p>-- </p>" + Self.longSignature.map { "<p>\($0)</p>" }.joined()
        XCTAssertEqual(MessageProcessor.deriveHTMLChatPreview(from: html, sender: .unknown), "Viele Grüße")
    }

    /// Revert-check: `maximumTypedCharacters` at zero fails this.
    func testDelimiter_overAShortTypedLine_cutsIt() {
        for tail in ["Sent from my phone", "Please think of the trees before you print this."] {
            XCTAssertEqual(PlainTextSignatureRemover.removeSignature(from: "See you at noon.\n\n--\n\(tail)", sender: .unknown), "See you at noon.")
            XCTAssertEqual(
                MessageProcessor.deriveHTMLChatPreview(from: "<p>See you at noon.</p><p>--</p><p>\(tail)</p>", sender: .unknown),
                "See you at noon."
            )
        }
    }

    /// Revert-check: `maximumSignatureCharacters` at a million fails this.
    func testDelimiter_policy_bounds() {
        let row = String(repeating: "x", count: 500)
        func cuts(_ first: String, rows: Int) -> Bool {
            SignatureDelimiterPolicy(rows: ["Body", "--", "", first] + Array(repeating: row, count: rows)).cuts(at: 1)
        }
        XCTAssertTrue(cuts("Jane Doe", rows: 7))
        XCTAssertFalse(cuts("Jane Doe", rows: 8))
        XCTAssertTrue(cuts("please see below", rows: 1))
        XCTAssertFalse(cuts("please see below", rows: 2))
        XCTAssertTrue(SignatureDelimiterPolicy(rows: ["Body", "--"]).cuts(at: 1))
    }

    /// Text that is nothing but delimiters is measured once.
    func testDelimiter_textOfNothingElse_isReadOnce() {
        let started = Date()
        _ = PlainTextSignatureRemover.removeSignature(from: String(repeating: "--\nplease see below\n", count: 60_000), sender: .unknown)
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    // MARK: - Hidden styles

    private static let drawn = [
        "backface-visibility:hidden", "-webkit-backface-visibility: hidden", "/* display:none */color:red",
        "display:none;display:block", "visibility:hidden;visibility:visible", "display:block !important;display:none",
        "--note:display:none"
    ]
    private static let notDrawn = ["display:none", "DISPLAY : NONE", "display:none!important", "visibility:hidden", "display:/**/none"]

    private func element(style: String) throws -> Element {
        let document = try XCTUnwrap(try? EmailDOMParseAdmission.parseDocument("<div id=\"x\" style=\"\(style)\">Text</div>"))
        return try XCTUnwrap(try document.select("#x").first())
    }

    /// The line model the quote and signature scans read.
    ///
    /// Revert-check: `isHiddenFromVisibleText` reading the style by substring fails the first
    /// loop. It keeps its own list: a style that only makes the element clear or flat hides no line.
    func testLineModel_readsAStyleByItsDeclarations() throws {
        for style in Self.drawn + ["opacity:0", "mso-hide:all", "max-height:0;overflow:hidden"] {
            XCTAssertFalse(EmailDOMQuoteRemover.isHiddenFromVisibleText(try element(style: style)), style)
        }
        for style in Self.notDrawn {
            XCTAssertTrue(EmailDOMQuoteRemover.isHiddenFromVisibleText(try element(style: style)), style)
        }
    }

    /// The renderable text the reader's choice between HTML and plain text is made from, and its
    /// count of hidden calls to action.
    ///
    /// Revert-check: `styleDeclarationRemovesRenderableContent` or `styleDeclarationHidesContent`
    /// reading by substring fails the first loop.
    func testReadersFacts_readAStyleByItsDeclarations() throws {
        for style in Self.drawn {
            let document = try XCTUnwrap(EmailDocument.tryParse("<a class=\"cta\" style=\"\(style)\">Pay now</a>"))
            XCTAssertEqual(document.renderablePlainText(), "Pay now", style)
            XCTAssertEqual(document.hiddenPrimaryContentCount(primaryContentHints: ["cta"]), 0, style)
        }
        for style in Self.notDrawn {
            let document = try XCTUnwrap(EmailDocument.tryParse("<a class=\"cta\" style=\"\(style)\">Pay now</a>"))
            XCTAssertEqual(document.renderablePlainText(), "", style)
            XCTAssertGreaterThan(document.hiddenPrimaryContentCount(primaryContentHints: ["cta"]), 0, style)
        }
        for style in ["mso-hide:all", "opacity:0", "opacity:0%"] {
            let document = try XCTUnwrap(EmailDocument.tryParse("<a class=\"cta\" style=\"\(style)\">Pay now</a>"))
            XCTAssertEqual(document.renderablePlainText(), "", style)
            XCTAssertEqual(document.hiddenPrimaryContentCount(primaryContentHints: ["cta"]), 0, style)
        }
    }

    /// A letter's greeting in a wrapper that is drawn is its greeting, and in one that is not it
    /// is no greeting: the article is then a card.
    ///
    /// Revert-check: `tagHidesContents` reading the style by substring fails the first loop.
    func testLetterTest_readsAStyleByItsDeclarations() {
        func isCard(_ style: String) -> Bool {
            RichContentClassifier.hasGenuineRichContent("""
                <article><div style="\(style)">Dear Kevin,</div>
                <p>Please let us know if you have any questions.</p></article>
                """)
        }
        for style in Self.drawn { XCTAssertFalse(isCard(style), style) }
        for style in Self.notDrawn + ["mso-hide:all"] { XCTAssertTrue(isCard(style), style) }
    }
}
