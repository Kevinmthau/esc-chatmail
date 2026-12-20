import XCTest
@testable import esc_chatmail

/// Focused unit tests for the DOM wrapper used by the new HTML processing
/// pipeline. These verify the public surface that downstream callers depend
/// on without coupling tests to SwiftSoup internals.
final class EmailDocumentTests: XCTestCase {

    // MARK: - Parsing

    func testParse_nilInput_returnsNil() throws {
        XCTAssertNil(try EmailDocument.parse(nil))
    }

    func testTryParse_validHTML_returnsDocument() {
        let doc = EmailDocument.tryParse("<p>Hello, world.</p>")
        XCTAssertNotNil(doc)
    }

    func testTryParse_emptyString_returnsDocument() {
        // SwiftSoup parses empty into an empty document; this should not crash.
        let doc = EmailDocument.tryParse("")
        XCTAssertNotNil(doc)
        XCTAssertEqual(doc?.plainText(preserveParagraphs: true), "")
    }

    // MARK: - Plain text extraction

    func testPlainText_simpleParagraph() {
        let doc = EmailDocument.tryParse("<p>Hello, world.</p>")
        XCTAssertEqual(doc?.plainText(preserveParagraphs: true), "Hello, world.")
    }

    func testPlainText_multipleParagraphs_separatedByParagraphBreak() {
        let html = "<p>First.</p><p>Second.</p>"
        let text = EmailDocument.tryParse(html)?.plainText(preserveParagraphs: true) ?? ""
        XCTAssertTrue(text.contains("First."))
        XCTAssertTrue(text.contains("Second."))
        XCTAssertTrue(text.contains("\n\n"), "Paragraph break should be preserved between blocks: \(text)")
    }

    func testPlainText_divsAsLineBreaks_usesSingleLineBoundariesForAdjacentDivs() {
        let html = """
        <div>Upon approval, we will charge the card on file.</div>
        <div>Best,</div>
        <div>Janet</div>
        """
        let text = EmailDocument.tryParse(html)?.plainText(
            preserveParagraphs: true,
            divsAsLineBreaks: true
        ) ?? ""

        XCTAssertEqual(text, "Upon approval, we will charge the card on file.\nBest,\nJanet")
    }

    func testPlainText_brTag_producesNewline() {
        let html = "<div>Line one<br>Line two</div>"
        let text = EmailDocument.tryParse(html)?.plainText(preserveParagraphs: true) ?? ""
        XCTAssertEqual(text, "Line one\nLine two")
    }

    func testPlainText_scriptAndStyle_excluded() {
        let html = """
        <div>Visible<script>alert('hi');</script><style>p { color: red; }</style></div>
        """
        let text = EmailDocument.tryParse(html)?.plainText(preserveParagraphs: true) ?? ""
        XCTAssertFalse(text.contains("alert"))
        XCTAssertFalse(text.contains("color"))
        XCTAssertTrue(text.contains("Visible"))
    }

    func testPlainText_decodesHTMLEntities() {
        let html = "<p>&amp; &lt;tag&gt; &nbsp;end</p>"
        let text = EmailDocument.tryParse(html)?.plainText(preserveParagraphs: true) ?? ""
        XCTAssertTrue(text.contains("&"))
        XCTAssertTrue(text.contains("<tag>"))
    }

    func testPlainText_stripsZeroWidthCharacters() {
        let html = "<p>Hello\u{200B}\u{200C}\u{200D}, world\u{FEFF}!</p>"
        let text = EmailDocument.tryParse(html)?.plainText(preserveParagraphs: true) ?? ""
        XCTAssertEqual(text, "Hello, world!")
    }

    func testPlainText_emojiZWJSequences_keepsJoiners() {
        for joiner in ["\u{200D}", "&#8205;", "&zwj;"] {
            let html = "<p>🤦\(joiner)♀️ 👨\(joiner)👩\(joiner)👧 🏳️\(joiner)🌈</p>"
            XCTAssertEqual(EmailDocument.tryParse(html)?.plainText(preserveParagraphs: true), "🤦‍♀️ 👨‍👩‍👧 🏳️‍🌈")
        }
    }

    func testPlainText_persianWordWithZWNJ_keepsJoiner() {
        XCTAssertEqual(EmailDocument.tryParse("<p>می‌خواهم</p>")?.plainText(preserveParagraphs: true), "می‌خواهم")
    }

    func testPlainText_joinersAcrossInlineMarkup_keepVisibleNeighbours() {
        let html = "<p>🤦<span>&zwj;</span>♀️ 🏳<b>&#xFE0F;&zwj;</b>🌈 <i>می</i>&zwnj;<b>خواهم</b></p>"
        XCTAssertEqual(EmailDocument.tryParse(html)?.plainText(preserveParagraphs: true), "🤦‍♀️ 🏳️‍🌈 می‌خواهم")
    }

    func testPlainText_joinersAcrossWhitespaceOrBlockBoundaries_dropPadding() {
        let cases = [
            ("<p>🤦<span> </span>&zwj;♀️ 🤦&zwj;<b> </b>♀️</p>", "🤦 ♀️ 🤦 ♀️"),
            ("<p>می&zwnj;</p><p>&zwnj;خواهم</p>", "می\n\nخواهم"),
            ("<p>می<br>&zwnj;خواهم</p>", "می\nخواهم"),
            ("<table><tr><td>می</td><td>&zwnj;خواهم</td></tr></table>", "می خواهم")
        ]
        for (html, expected) in cases {
            XCTAssertEqual(EmailDocument.tryParse(html)?.plainText(preserveParagraphs: true), expected)
        }
    }

    func testPlainText_combiningMarkAfterWhitespaceInAnotherNode_preservesMark() {
        let html = "<p>See <span>&#x0301;</span> here</p>"
        XCTAssertEqual(EmailDocument.tryParse(html)?.plainText(preserveParagraphs: true), "See \u{301} here")
    }

    func testPlainText_joinerPadding_dropsJoiners() {
        let padding = String(repeating: "&zwnj;&nbsp;", count: 40)
        XCTAssertEqual(EmailDocument.tryParse("<div>\(padding)</div><div>Body</div>")?.plainText(preserveParagraphs: true), "Body")
        XCTAssertEqual(EmailDocument.tryParse("<p><span>&zwnj;</span>Hi</p>")?.plainText(preserveParagraphs: true), "Hi")
    }

    // MARK: - Inline content IDs

    func testReferencedInlineContentIDs_imgSrc() {
        let html = """
        <p>Inline image:</p>
        <img src="cid:logo@example.com">
        <img src="cid:Header.png">
        <img src="https://example.com/external.png">
        """
        let ids = EmailDocument.tryParse(html)?.referencedInlineContentIDs() ?? []
        XCTAssertTrue(ids.contains("logo@example.com"))
        XCTAssertTrue(ids.contains("header.png"))
        XCTAssertFalse(ids.contains { $0.hasPrefix("https") })
    }

    func testReferencedInlineContentIDs_handlesAngleBracketsAndCasing() {
        let html = #"<img src="CID:&lt;abc-DEF&gt;">"#
        // Note: SwiftSoup decodes &lt; and &gt; in the attribute value.
        let ids = EmailDocument.tryParse(html)?.referencedInlineContentIDs() ?? []
        XCTAssertTrue(ids.contains("abc-def"), "Expected normalized id; got \(ids)")
    }

    func testReferencedInlineContentIDs_handlesLeadingSlashesAndPercentEncodedAngles() {
        let html = #"<img src="cid:///%3CLogo%40Example.COM%3E">"#
        let ids = EmailDocument.tryParse(html)?.referencedInlineContentIDs() ?? []

        XCTAssertEqual(ids, ["logo@example.com"])
    }

    func testReferencedInlineContentIDs_findsBackgroundAttribute() {
        let html = #"<table background="cid:bg.png"><tr><td>Cell</td></tr></table>"#
        let ids = EmailDocument.tryParse(html)?.referencedInlineContentIDs() ?? []
        XCTAssertTrue(ids.contains("bg.png"))
    }

    func testReferencedInlineContentIDs_findsSrcsetCandidates() {
        let html = """
        <picture>
          <source srcset="cid:Hero-Image 1x, cid:Hero-Image-2x 2x">
          <img srcset="cid:Fallback-Image, https://example.com/external.png 2x" alt="">
        </picture>
        """
        let ids = EmailDocument.tryParse(html)?.referencedInlineContentIDs() ?? []

        XCTAssertEqual(ids, ["hero-image", "hero-image-2x", "fallback-image"])
    }

    // MARK: - Render quality metrics

    func testRenderQualityMetrics_countsRenderableDOMElements() throws {
        let html = """
        <body>
          <p>Visible statement ready. <a href="https://example.com/open">Open</a></p>
          <table><tr><td>Invoice total</td></tr></table>
          <img src="https://example.com/logo.png" alt="">
          <p>Privacy Policy</p>
        </body>
        """

        let metrics = try XCTUnwrap(EmailDocument.tryParse(html)).renderQualityMetrics(
            footerLineHints: ["privacy policy"],
            primaryContentHints: ["action", "button", "cta", "primary"]
        )

        XCTAssertEqual(metrics.imageCount, 1)
        XCTAssertEqual(metrics.tableCount, 1)
        XCTAssertEqual(metrics.linkCount, 1)
        XCTAssertEqual(metrics.semanticElementCount, 2)
        XCTAssertGreaterThanOrEqual(metrics.elementCount, 7)
        XCTAssertEqual(metrics.footerLineRatio, 1.0 / 3.0, accuracy: 0.001)
    }

    func testRenderQualityMetrics_detectsSpacerAndHiddenPrimarySignals() throws {
        let html = """
        <html>
        <head>
          <style>
            .primaryCTA { display: none; }
            @media screen { .actionButton table { visibility: hidden; } }
          </style>
        </head>
        <body>
          <table class="primaryCTA"><tr><td><a href="https://example.com/verify">Verify</a></td></tr></table>
          <table class="actionButton"><tr><td>Open account</td></tr></table>
          <table><tr><td height="72">&nbsp;</td></tr></table>
          <div style="min-height: 50px"></div>
          <p>&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;</p>
          <a href="https://example.com/hidden" style="display: none">Hidden link</a>
        </body>
        </html>
        """

        let metrics = try XCTUnwrap(EmailDocument.tryParse(html)).renderQualityMetrics(
            footerLineHints: [],
            primaryContentHints: ["action", "button", "cta", "primary"]
        )

        XCTAssertGreaterThanOrEqual(metrics.largeSpacerSignalCount, 3)
        XCTAssertGreaterThanOrEqual(metrics.hiddenPrimaryContentCount, 3)
    }

    func testRenderableText_excludesOpacityImportantHiddenContent() throws {
        let html = """
        <body>
          <div style="opacity:0!important">Hidden preview copy.</div>
          <p>Visible statement ready.</p>
        </body>
        """

        let text = try XCTUnwrap(EmailDocument.tryParse(html)).renderablePlainText(
            preserveParagraphs: true
        )

        XCTAssertFalse(text.contains("Hidden preview copy."))
        XCTAssertTrue(text.contains("Visible statement ready."))
    }

    // MARK: - Normalization helper

    /// The remainder is read from the document as it is written out, and a container removed
    /// from below an element SwiftSoup held to be unchanged was still in that output: the
    /// image its style referenced read as referenced outside it, and was not hidden with the
    /// quoted history. The first shape was always right, and pins what the answer is.
    /// Revert-check: `invalidateSerializedAncestors` in
    /// EmailDocument.inlineContentIDsReferencedOnlyInside (the last two shapes answer nothing).
    func testInlineContentIDsReferencedOnlyInside_containerBelowAnElementTheParserClosed_isStillCounted() {
        let style = "style=\"background:url(cid:quoted@x)\""
        let shapes = [
            "<html><body><div>hi</div><div class=\"gmail_quote\" \(style)>old words</div></body></html>",
            "<html><body><ul><li>item <div class=\"gmail_quote\" \(style)>old words</div><li>next</ul></body></html>",
            "<html><body><table><tr><td><p>cell <span id=\"x-mail-editor-reference-message-container\" \(style)>old</span></p></td></tr></table></body></html>"
        ]
        for html in shapes {
            let document = EmailDocument.tryParse(html)
            XCTAssertEqual(
                document?.inlineContentIDsReferencedOnlyInside(
                    subtreesMatching: ["div.gmail_quote", "[id*=mail-editor-reference-message-container]"]
                ),
                ["quoted@x"],
                html
            )
        }
    }

    func testNormalizedContentID_strips_angle_brackets_and_lowercases() {
        XCTAssertEqual(EmailDocument.normalizedContentID("<ABC.JPG>"), "abc.jpg")
    }

    func testNormalizedContentID_handlesCIDPrefixLeadingSlashesAndPercentEncodedAngles() {
        XCTAssertEqual(
            EmailDocument.normalizedContentID("cid:///%3CLogo%40Example.COM%3E"),
            "logo@example.com"
        )
    }

    func testNormalizedContentID_returnsNilForEmpty() {
        XCTAssertNil(EmailDocument.normalizedContentID(nil))
        XCTAssertNil(EmailDocument.normalizedContentID(""))
        XCTAssertNil(EmailDocument.normalizedContentID("   "))
    }
}
