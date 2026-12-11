import XCTest
@testable import esc_chatmail

final class SharedLinkPreviewBuilderTests: XCTestCase {
    private let builder = SharedLinkPreviewBuilder()

    /// A page shared from Safari's reader view becomes a link card from the mail alone: the
    /// reader's headline, the article's lead picture and opening paragraph, and the site.
    ///
    /// Revert-check: `SharedLinkPreviewBuilder.model(from:subject:)`.
    func testBuildPreview_safariReaderShare_readsHeadlinePictureParagraphAndSite() throws {
        let model = try XCTUnwrap(builder.buildPreview(
            canonicalHTML: SharedLinkFixture.html(),
            subject: SharedLinkFixture.subject
        ))

        XCTAssertEqual(model.title, SharedLinkFixture.headline)
        XCTAssertEqual(model.pageURL, SharedLinkFixture.pageURL)
        XCTAssertEqual(model.sourceLabel, "example-times.com")
        XCTAssertEqual(model.excerpt, SharedLinkFixture.openingParagraph)
        XCTAssertEqual(model.imageURL, SharedLinkFixture.imageURL)
        XCTAssertNil(model.note, "Mail's zero-width mark ahead of the page is no note")
    }

    /// What the sender typed above the page is the card's note; a "Sent from my iPhone" line is
    /// not.
    ///
    /// Revert-check: the `hasPrefix("sent from my ")` filter in `SharedLinkPreviewBuilder.note`.
    func testBuildPreview_noteAboveShare_keepsNoteWithoutDeviceSignature() throws {
        let model = try XCTUnwrap(builder.buildPreview(
            canonicalHTML: SharedLinkFixture.html(
                note: "<div dir=\"ltr\">Worth a read.</div><div dir=\"ltr\"><br></div><div dir=\"ltr\">Sent from my iPhone</div>"
            ),
            subject: SharedLinkFixture.subject
        ))

        XCTAssertEqual(model.note, "Worth a read.")
        XCTAssertEqual(model.title, SharedLinkFixture.headline)
    }

    /// A reply is a conversation about the page, whatever it quotes.
    ///
    /// Revert-check: the `isReplyOrForwardSubject` guard in `SharedLinkPreviewBuilder.buildPreview`.
    func testBuildPreview_replySubject_buildsNothing() {
        XCTAssertNil(builder.buildPreview(
            canonicalHTML: SharedLinkFixture.html(),
            subject: "Re: \(SharedLinkFixture.subject)"
        ))
    }

    /// A share quoted under a reply (here with its subject changed, so only the quote tells)
    /// is history, not a page this mail shares.
    ///
    /// Revert-check: `SharedLinkPreviewBuilder.isInsideQuotedHistory`.
    func testBuildPreview_shareInsideQuotedHistory_buildsNothing() {
        let html = SharedLinkFixture.html(
            note: "<div>Agreed, a good one.</div><div>On Dec 10, 2026, at 8:41 PM, A Sender wrote:</div>",
            wrapperPrefix: "<blockquote type=\"cite\">",
            wrapperSuffix: "</blockquote>"
        )

        XCTAssertNil(builder.buildPreview(canonicalHTML: html, subject: "Bridge"))
    }

    func testBuildPreview_gmailQuotedShare_buildsNothing() {
        let html = SharedLinkFixture.html(
            wrapperPrefix: "<div class=\"gmail_quote\">",
            wrapperSuffix: "</div>"
        )

        XCTAssertNil(builder.buildPreview(canonicalHTML: html, subject: "Bridge"))
    }

    func testBuildPreview_mailWithoutShareWrapper_buildsNothing() {
        XCTAssertNil(builder.buildPreview(
            canonicalHTML: "<html><body><p>See https://www.example-times.com/story.html</p></body></html>",
            subject: "A story"
        ))
    }

    /// Two shared pages in one mail have no one card.
    func testBuildPreview_twoShareWrappers_buildsNothing() {
        let wrapper = "<div class=\"Apple-Mail-URLShareWrapperClass\"><div class=\"original-url\"><a href=\"https://a.example/x\">https://a.example/x</a></div></div>"
        XCTAssertNil(builder.buildPreview(
            canonicalHTML: "<html><body>\(wrapper)\(wrapper)</body></html>",
            subject: "Two"
        ))
    }

    /// A page Safari had no reader copy of still gets a card from what it states of itself.
    ///
    /// Revert-check: the `og:` reads in `SharedLinkPreviewBuilder.title`, `excerpt`, `imageURL`
    /// and the `og:site_name` source label.
    func testBuildPreview_pageWithoutReaderCopy_readsOpenGraphMetadata() throws {
        let html = """
        <html><body><div class="Apple-Mail-URLShareWrapperClass"><blockquote type="cite"><div class="original-url"><a href="https://blog.example.org/posts/ferry">https://blog.example.org/posts/ferry</a></div>\
        <meta property="og:site_name" content="Example Blog"><meta property="og:title" content="Riding the  night ferry">\
        <meta property="og:description" content="Notes from a crossing."><meta property="og:image" content="/images/ferry.jpg">\
        <h1>Example Blog</h1><img src="/logo.png" width="32" height="32"><p>Short.</p></blockquote></div></body></html>
        """

        let model = try XCTUnwrap(builder.buildPreview(canonicalHTML: html, subject: "Riding the night ferry | Example Blog"))

        XCTAssertEqual(model.title, "Riding the night ferry")
        XCTAssertEqual(model.sourceLabel, "Example Blog")
        XCTAssertEqual(model.excerpt, "Notes from a crossing.")
        XCTAssertEqual(model.imageURL, "https://blog.example.org/images/ferry.jpg", "a relative picture is the page's")
    }

    /// With no reader copy and no metadata, the title is the subject Safari filled in and the
    /// picture the first one that is not an icon.
    ///
    /// Revert-check: `SharedLinkPreviewBuilder.isTinyImage`.
    func testBuildPreview_bareShare_titleFromSubjectAndSkipsIconImages() throws {
        let html = """
        <html><body><div class="Apple-Mail-URLShareWrapperClass"><div class="original-url"><a href="https://shop.example.com/item/42">https://shop.example.com/item/42</a></div>\
        <img src="https://shop.example.com/icon.png" width="16" height="16"><img src="https://shop.example.com/item42.jpg" width="400" height="300">\
        <p>A sturdy folding chair for the garden, in three colors and two sizes.</p></div></body></html>
        """

        let model = try XCTUnwrap(builder.buildPreview(canonicalHTML: html, subject: "Folding chair"))

        XCTAssertEqual(model.title, "Folding chair")
        XCTAssertEqual(model.sourceLabel, "shop.example.com")
        XCTAssertEqual(model.imageURL, "https://shop.example.com/item42.jpg")
        XCTAssertEqual(model.excerpt, "A sturdy folding chair for the garden, in three colors and two sizes.")
    }

    /// The card links nowhere but the web: an address that is not http(s) is no shared page.
    func testBuildPreview_nonWebAddress_buildsNothing() {
        let html = """
        <html><body><div class="Apple-Mail-URLShareWrapperClass"><div class="original-url"><a href="javascript:alert(1)">x</a></div><p>Some text that is long enough to be an excerpt here.</p></div></body></html>
        """

        XCTAssertNil(builder.buildPreview(canonicalHTML: html, subject: "Odd"))
    }

    func testBuildPreview_longParagraph_isCutAtAWord() throws {
        let paragraph = String(repeating: "word ", count: 120)
        let html = """
        <html><body><div class="Apple-Mail-URLShareWrapperClass"><div class="original-url"><a href="https://a.example/p">https://a.example/p</a></div><p>\(paragraph)</p></div></body></html>
        """

        let excerpt = try XCTUnwrap(builder.buildPreview(canonicalHTML: html, subject: "Long")?.excerpt)

        XCTAssertLessThanOrEqual(excerpt.count, 281)
        XCTAssertTrue(excerpt.hasSuffix("word…"), excerpt)
    }

    // MARK: - The rich-content rule

    /// A share of a plain page: Safari's reader copy with no picture, header or section,
    /// which the rule's counts read as a letter.
    private static let plainPageShare = """
    <html><body><div dir="ltr"><div class="Apple-Mail-URLShareWrapperClass" style="position: relative !important;"><blockquote type="cite" style="border-left-style: none;"><div><div class="original-url"><a href="https://blog.example.org/p">https://blog.example.org/p</a><br><br></div><div id="article" role="article" class="system exported"><div class="page"><h1 class="title">A plain post</h1><p>One paragraph of a plain blog post with nothing else in it at all, long enough.</p><p>Another paragraph.</p></div></div></div></blockquote></div><br><br></div></body></html>
    """

    /// A shared plain page is rich, so its bubble routes to the card rather than holding the
    /// whole article as text.
    ///
    /// Revert-check: the `SharedLinkPreviewBuilder.isSharedPage` branch in
    /// `RichContentClassifier.hasGenuineRichContent`.
    func testRichContentRule_plainPageShare_isRich() {
        XCTAssertTrue(RichContentClassifier.hasGenuineRichContentAfterCleanup(Self.plainPageShare))
        XCTAssertTrue(SharedLinkPreviewBuilder.isSharedPage(Self.plainPageShare))
    }

    /// A reply quoting that share is the sender's letter: the rule does not make it rich.
    ///
    /// Revert-check: `SharedLinkPreviewBuilder.isInsideQuotedHistory`.
    func testRichContentRule_replyQuotingPlainPageShare_isNotRich() {
        let reply = Self.plainPageShare
            .replacingOccurrences(of: "<body>", with: "<body><div>Thanks, I liked it.</div><blockquote type=\"cite\">")
            .replacingOccurrences(of: "</body>", with: "</blockquote></body>")

        XCTAssertFalse(SharedLinkPreviewBuilder.isSharedPage(reply))
        XCTAssertFalse(RichContentClassifier.hasGenuineRichContentAfterCleanup(reply))
    }
}
