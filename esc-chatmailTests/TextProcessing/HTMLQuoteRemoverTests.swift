import XCTest
@testable import esc_chatmail

final class HTMLQuoteRemoverTests: XCTestCase {

    // MARK: - Basic Functionality

    func testRemoveQuotes_nilInput_returnsNil() {
        let result = HTMLQuoteRemover.removeQuotes(from: nil)
        XCTAssertNil(result)
    }

    func testRemoveQuotes_emptyString_returnsEmptyString() {
        let result = HTMLQuoteRemover.removeQuotes(from: "")
        XCTAssertEqual(result, "")
    }

    func testRemoveQuotes_noQuotes_returnsOriginal() {
        let html = "<p>Hello, this is a simple message without any quotes.</p>"
        let result = HTMLQuoteRemover.removeQuotes(from: html)
        XCTAssertEqual(result, html)
    }

    // MARK: - Gmail Quote Patterns

    func testRemoveQuotes_gmailExactClass_removesQuote() {
        let html = """
        <p>My response here.</p>
        <div class="gmail_quote">
            <p>Original quoted content</p>
        </div>
        """
        let result = HTMLQuoteRemover.removeQuotes(from: html)
        XCTAssertTrue(result?.contains("My response here.") ?? false)
        XCTAssertFalse(result?.contains("Original quoted content") ?? true)
        XCTAssertFalse(result?.contains("gmail_quote") ?? true)
    }

    func testRemoveQuotes_gmailMultipleClasses_removesQuote() {
        // This tests the fix for Brynn Putnam's email being cut off
        // Gmail uses class="gmail_quote gmail_quote_container" for some quotes
        let html = """
        <p>Thank you for indulging us with the option to review.</p>
        <p>It turns out the art that we have doesn't work.</p>
        <div class="gmail_quote gmail_quote_container">
            <p>Previous email content here</p>
        </div>
        """
        let result = HTMLQuoteRemover.removeQuotes(from: html)
        XCTAssertTrue(result?.contains("Thank you for indulging us") ?? false)
        XCTAssertTrue(result?.contains("It turns out the art") ?? false)
        XCTAssertFalse(result?.contains("Previous email content") ?? true)
    }

    func testRemoveQuotes_gmailQuoteContainerFirst_removesQuote() {
        // Test with gmail_quote_container appearing first
        let html = """
        <p>Main content.</p>
        <div class="gmail_quote_container gmail_quote">
            <p>Quoted text</p>
        </div>
        """
        let result = HTMLQuoteRemover.removeQuotes(from: html)
        XCTAssertTrue(result?.contains("Main content.") ?? false)
        XCTAssertFalse(result?.contains("Quoted text") ?? true)
    }

    func testRemoveQuotes_gmailQuoteWithAttributes_removesQuote() {
        // Test with additional attributes on the div
        let html = """
        <p>Response text.</p>
        <div dir="ltr" class="gmail_quote" style="padding:0">
            <p>Original message</p>
        </div>
        """
        let result = HTMLQuoteRemover.removeQuotes(from: html)
        XCTAssertTrue(result?.contains("Response text.") ?? false)
        XCTAssertFalse(result?.contains("Original message") ?? true)
    }

    func testRemoveQuotes_gmailAttr_removesAttribution() {
        // Gmail attribution container
        let html = """
        <p>My reply.</p>
        <div class="gmail_attr">On Mon, Jan 15, 2024 at 10:30 AM John wrote:</div>
        <div class="gmail_quote">
            <p>Quoted content</p>
        </div>
        """
        let result = HTMLQuoteRemover.removeQuotes(from: html)
        XCTAssertTrue(result?.contains("My reply.") ?? false)
        XCTAssertFalse(result?.contains("John wrote:") ?? true)
        XCTAssertFalse(result?.contains("Quoted content") ?? true)
    }

    func testRemoveQuotes_gmailAttrWithMultipleClasses_removesAttribution() {
        let html = """
        <p>Thanks!</p>
        <div class="gmail_attr gmail_attr_default">On Jan 15, Jane wrote:</div>
        """
        let result = HTMLQuoteRemover.removeQuotes(from: html)
        XCTAssertTrue(result?.contains("Thanks!") ?? false)
        XCTAssertFalse(result?.contains("Jane wrote:") ?? true)
    }

    // MARK: - Outlook Quote Patterns (Truncation-based)
    // These patterns use truncation rather than removal to handle nested divs correctly

    func testRemoveQuotes_outlookReferenceContainerById_truncatesAtQuote() {
        // This tests the fix for Steven Gambrel's email showing quoted text
        // Outlook uses id="mail-editor-reference-message-container"
        let html = """
        <p>Well, gee, thanks....</p>
        <div id="mail-editor-reference-message-container">
            <p>Previous conversation content</p>
        </div>
        """
        let result = HTMLQuoteRemover.removeQuotes(from: html)
        XCTAssertTrue(result?.contains("Well, gee, thanks....") ?? false)
        XCTAssertFalse(result?.contains("Previous conversation content") ?? true)
    }

    func testRemoveQuotes_outlookReferenceContainerWithPrefix_truncatesAtQuote() {
        // Outlook sometimes adds prefixes like "x_" to IDs
        let html = """
        <p>Main content here.</p>
        <div id="x_mail-editor-reference-message-container">
            <p>Quoted reply chain</p>
        </div>
        """
        let result = HTMLQuoteRemover.removeQuotes(from: html)
        XCTAssertTrue(result?.contains("Main content here.") ?? false)
        XCTAssertFalse(result?.contains("Quoted reply chain") ?? true)
    }

    func testRemoveQuotes_outlookReferenceContainerWithAttributes_truncatesAtQuote() {
        let html = """
        <p>Response.</p>
        <div class="some-class" id="mail-editor-reference-message-container" style="margin-top:20px">
            <p>Original email</p>
        </div>
        """
        let result = HTMLQuoteRemover.removeQuotes(from: html)
        XCTAssertTrue(result?.contains("Response.") ?? false)
        XCTAssertFalse(result?.contains("Original email") ?? true)
    }

    func testRemoveQuotes_outlookWordSection_preservesMainContent() {
        // WordSection1 is Outlook's MAIN CONTENT container, not quoted content
        // It should NOT cause truncation
        let html = """
        <div class="WordSection1">
            <p>Well, gee, thanks....</p>
            <p>This is the actual email content that should be preserved.</p>
        </div>
        """
        let result = HTMLQuoteRemover.removeQuotes(from: html)
        XCTAssertTrue(result?.contains("Well, gee, thanks....") ?? false)
        XCTAssertTrue(result?.contains("This is the actual email content") ?? false)
    }

    func testRemoveQuotes_outlookWordSectionWithQuotedContent_preservesMainTruncatesQuote() {
        // Real Outlook email structure: WordSection1 contains both main content AND quoted content
        // The quote is identified by mail-editor-reference-message-container, not WordSection
        let html = """
        <div class="WordSection1">
            <p>Well, gee, thanks....</p>
            <div id="mail-editor-reference-message-container">
                <div style="border-top:solid #B5C4DF 1.0pt">
                    <p><b>From:</b> Someone</p>
                </div>
                <p>This is quoted content that should be removed</p>
            </div>
        </div>
        """
        let result = HTMLQuoteRemover.removeQuotes(from: html)
        XCTAssertTrue(result?.contains("Well, gee, thanks....") ?? false)
        XCTAssertFalse(result?.contains("This is quoted content") ?? true)
    }

    func testRemoveQuotes_outlookBlueBorderSeparator_preservesContent() {
        // Outlook blue border (#b5c4df) is used for layout throughout emails,
        // not just for quote boundaries. This was causing legitimate content truncation.
        // Quoted content should be detected via mail-editor-reference-message-container instead.
        let html = """
        <p>My response.</p>
        <div style="border-top:solid #B5C4DF 1.0pt;padding:3.0pt 0in 0in 0in">
            <p>From: John</p>
            <p>Additional content</p>
        </div>
        """
        let result = HTMLQuoteRemover.removeQuotes(from: html)
        XCTAssertTrue(result?.contains("My response.") ?? false)
        // Blue border alone should NOT cause truncation
        XCTAssertTrue(result?.contains("Additional content") ?? false)
    }

    func testRemoveQuotes_outlookBlueBorderWithReferenceContainer_truncatesAtContainer() {
        // When blue border is inside a mail-editor-reference-message-container,
        // the container ID (not the border) should trigger truncation
        let html = """
        <p>Reply.</p>
        <div id="mail-editor-reference-message-container">
            <div style="border-top:solid #b5c4df 1pt">
                <p>Quoted</p>
            </div>
        </div>
        """
        let result = HTMLQuoteRemover.removeQuotes(from: html)
        XCTAssertTrue(result?.contains("Reply.") ?? false)
        XCTAssertFalse(result?.contains("Quoted") ?? true)
    }

    func testRemoveQuotes_outlookMessageHeader_removesQuote() {
        let html = """
        <p>Got it, thanks.</p>
        <div class="OutlookMessageHeader">
            <p>From: sender@example.com</p>
        </div>
        """
        let result = HTMLQuoteRemover.removeQuotes(from: html)
        XCTAssertTrue(result?.contains("Got it, thanks.") ?? false)
        XCTAssertFalse(result?.contains("sender@example.com") ?? true)
    }

    func testRemoveQuotes_outlookGrayDividerHeaderWithoutContainer_truncatesQuotedThread() {
        // Real-world Outlook structure: no mail-editor-reference-message-container ID.
        // Quoted thread starts after a gray top-border header with From/Sent/To/Cc/Subject.
        let html = """
        <div class="WordSection1">
            <p>I have a wake to attend tomorrow evening unfortunately</p>
            <div style="border:none;border-top:solid #E1E1E1 1.0pt;padding:3.0pt 0in 0in 0in">
                <p><b>From:</b> Dominic Cozzetto</p>
                <p><b>Sent:</b> Wednesday, February 11, 2026 12:18 PM</p>
                <p><b>To:</b> Flock, Kathleen; Rory Gildea</p>
                <p><b>Cc:</b> Brynn Putnam; Kevin Thau</p>
                <p><b>Subject:</b> BofA Intro &amp; Next Steps</p>
            </div>
            <p>Hello Kathy &amp; Rory,</p>
            <p>Kevin and Brynn would like to move forward with a call.</p>
        </div>
        """
        let result = HTMLQuoteRemover.removeQuotes(from: html)
        XCTAssertTrue(result?.contains("I have a wake to attend tomorrow evening unfortunately") ?? false)
        XCTAssertFalse(result?.contains("Hello Kathy &amp; Rory,") ?? true)
        XCTAssertFalse(result?.contains("Kevin and Brynn would like to move forward with a call.") ?? true)
    }

    /// An Outlook desktop reply quoting an Outlook mobile reply (debug package 2026-12-18):
    /// the gray header opens the quote, and the mobile reply's own reference container sits
    /// further down, inside it.
    ///
    /// Revert-check: `EmailDOMQuoteRemover.firstInDocumentOrder` in
    /// `truncateAtStructuralBoundaries`. Asking the container first truncates there and keeps
    /// the gray header and the quoted reply above it.
    func testRemoveQuotes_outlookGrayHeaderBeforeNestedReferenceContainer_truncatesAtGrayHeader() {
        let html = """
        <div class="WordSection1">
            <p>The report has not come in yet.</p>
            <div>
            <div style="border:none;border-top:solid #E1E1E1 1.0pt;padding:3.0pt 0in 0in 0in">
                <p><b>From:</b> Jordan Example &lt;jordan@example.test&gt;<br>
                <b>Sent:</b> Friday, December 18, 2026 7:23 AM<br>
                <b>To:</b> Avery Example &lt;avery@example.com&gt;<br>
                <b>Subject:</b> Re: Inspection</p>
            </div>
            </div>
            <p>Did the inspection report come in?</p>
            <div id="mail-editor-reference-message-container">
                <p>Older quoted history.</p>
            </div>
        </div>
        """

        for mode in [HTMLQuoteRemover.RemovalMode.quotedOnly, .quotedAndSignatures] {
            let result = HTMLQuoteRemover.removeQuotes(from: html, mode: mode)
            XCTAssertTrue(result?.contains("The report has not come in yet.") ?? false, "\(mode)")
            XCTAssertFalse(result?.contains("jordan@example.test") ?? true, "\(mode)")
            XCTAssertFalse(result?.contains("Did the inspection report come in?") ?? true, "\(mode)")
            XCTAssertFalse(result?.contains("Older quoted history.") ?? true, "\(mode)")
        }
    }

    /// The other order: a reference container that opens the quote wins over a gray header
    /// further down, the one inside it included.
    ///
    /// HONEST SCOPE: passes with the container-first order the 2026-12-18 change replaced, so
    /// reverting that change cannot fail it. It guards the container branch of
    /// `EmailDOMQuoteRemover.firstInDocumentOrder`: preferring the gray header wherever it is
    /// makes it fail on "Quoted reply above the older header."
    func testRemoveQuotes_referenceContainerBeforeGrayHeader_truncatesAtContainer() {
        let html = """
        <div class="WordSection1">
            <p>Reply.</p>
            <div id="mail-editor-reference-message-container">
                <p>Quoted reply above the older header.</p>
                <div style="border:none;border-top:solid #E1E1E1 1.0pt;padding:3.0pt 0in 0in 0in">
                    <p><b>From:</b> Avery Example<br><b>To:</b> Jordan Example<br><b>Subject:</b> Inspection</p>
                </div>
                <p>Older quoted history.</p>
            </div>
        </div>
        """

        let result = HTMLQuoteRemover.removeQuotes(from: html, mode: .quotedOnly)
        XCTAssertTrue(result?.contains("Reply.") ?? false)
        XCTAssertFalse(result?.contains("Quoted reply above the older header.") ?? true)
        XCTAssertFalse(result?.contains("Older quoted history.") ?? true)
    }

    /// A bordered `div` around the whole reply passes the gray header's style and text tests
    /// on the reference container's own header lines, and as the container's ancestor opens
    /// first in the document. It is no gray header: the cut is at the container, and the
    /// reply's own text above it stays (review of PR 757).
    ///
    /// Revert-check: the reference container left out of a block's own text
    /// (`excludingSubtreeOf:` in `EmailDOMQuoteRemover.ownText`). Counting it makes the outer
    /// `div` the boundary, and both modes remove "Thanks, see below." with the quote.
    func testRemoveQuotes_borderedWrapperHoldingReferenceContainer_truncatesAtContainer() {
        let html = """
        <div style="border-top:1px solid #e1e1e1;padding-top:4px">
            <p>Thanks, see below.</p>
            <div id="mail-editor-reference-message-container">
                <p>From: Avery Example</p>
                <p>To: Jordan Example</p>
                <p>Subject: Inspection</p>
                <p>Older quoted history.</p>
            </div>
        </div>
        """

        for mode in [HTMLQuoteRemover.RemovalMode.quotedOnly, .quotedAndSignatures] {
            let result = HTMLQuoteRemover.removeQuotes(from: html, mode: mode)
            XCTAssertTrue(result?.contains("Thanks, see below.") ?? false, "\(mode)")
            XCTAssertFalse(result?.contains("Older quoted history.") ?? true, "\(mode)")
        }
    }

    /// A bordered `div` around the reply's own text and Outlook's real gray header, with the
    /// reference container after it: the outer `div` passes the text test on the header it
    /// holds and opens first, but a block that holds another bordered block is a wrapper. The
    /// cut is at the real header, and the reply's text stays (second review of PR 757).
    ///
    /// Revert-check: a held block's text left out of the block around it
    /// (`EmailDOMQuoteRemover.ownText`). Counting it toward the outer `div` too makes that the
    /// boundary, and both modes remove "My answer is yes." with the quote.
    func testRemoveQuotes_borderedWrapperHoldingGrayHeader_truncatesAtInnerGrayHeader() {
        let html = """
        <div class="WordSection1">
            <div style="border-top:solid #E1E1E1 1.0pt;padding-top:4px">
                <p>My answer is yes.</p>
                <div style="border:none;border-top:solid #E1E1E1 1.0pt;padding:3.0pt 0in 0in 0in">
                    <p><b>From:</b> Avery Example<br><b>To:</b> Jordan Example<br><b>Subject:</b> Inspection</p>
                </div>
                <p>Quoted reply above the older history.</p>
            </div>
            <div id="mail-editor-reference-message-container">
                <p>Older quoted history.</p>
            </div>
        </div>
        """

        for mode in [HTMLQuoteRemover.RemovalMode.quotedOnly, .quotedAndSignatures] {
            let result = HTMLQuoteRemover.removeQuotes(from: html, mode: mode)
            XCTAssertTrue(result?.contains("My answer is yes.") ?? false, "\(mode)")
            XCTAssertFalse(result?.contains("Avery Example") ?? true, "\(mode)")
            XCTAssertFalse(result?.contains("Quoted reply above the older history.") ?? true, "\(mode)")
            XCTAssertFalse(result?.contains("Older quoted history.") ?? true, "\(mode)")
        }
    }

    /// A gray header whose quote holds the next quote's gray header, as a nested thread can:
    /// the outer block passes on its own header lines, so the cut is there and the first
    /// quote goes with it (third review of PR 757).
    ///
    /// HONEST SCOPE: passes on `main`, so no revert of this PR fails it. It fails on the rule the
    /// second review's fix first used, passing over every bordered `div` that holds another,
    /// which cut at the inner header and left "From: Avery Example" and "Quoted level one."
    /// in the bubble; it guards `EmailDOMQuoteRemover.ownText` judging a block by its own lines.
    func testRemoveQuotes_grayHeaderHoldingNextQuotesGrayHeader_truncatesAtOuterGrayHeader() {
        let html = """
        <div class="WordSection1">
            <p>Reply.</p>
            <div style="border:none;border-top:solid #E1E1E1 1.0pt;padding:3.0pt 0in 0in 0in">
                <p><b>From:</b> Avery Example<br><b>To:</b> Jordan Example<br><b>Subject:</b> Inspection</p>
                <p>Quoted level one.</p>
                <div style="border:none;border-top:solid #E1E1E1 1.0pt;padding:3.0pt 0in 0in 0in">
                    <p><b>From:</b> Jordan Example<br><b>To:</b> Avery Example<br><b>Subject:</b> Inspection</p>
                </div>
                <p>Quoted level two.</p>
            </div>
        </div>
        """

        for mode in [HTMLQuoteRemover.RemovalMode.quotedOnly, .quotedAndSignatures] {
            let result = HTMLQuoteRemover.removeQuotes(from: html, mode: mode)
            XCTAssertTrue(result?.contains("Reply.") ?? false, "\(mode)")
            XCTAssertFalse(result?.contains("Avery Example") ?? true, "\(mode)")
            XCTAssertFalse(result?.contains("Quoted level one.") ?? true, "\(mode)")
            XCTAssertFalse(result?.contains("Quoted level two.") ?? true, "\(mode)")
        }
    }

    /// A bordered `div` in the reply's own text whose lines read "from:", "Subject:" and
    /// "Photo:": "photo:" is no To label, so the block is no gray header, and the quote starts
    /// at the reference container below it (fourth review of PR 757).
    ///
    /// Revert-check: the look-behind in `EmailDOMQuoteRemover.headerLabelPatterns`. A plain
    /// substring test reads "photo:" as a To label and cuts at the block, removing its lines.
    func testRemoveQuotes_borderedBlockWithLabelInsideAWord_truncatesAtContainer() {
        let html = """
        <div class="WordSection1">
            <p>Reply.</p>
            <div style="border-top:solid #E1E1E1 1.0pt;padding-top:4px">
                <p>Notes from: the site visit</p>
                <p>Subject: roof</p>
                <p>Photo: attached below</p>
            </div>
            <div id="mail-editor-reference-message-container">
                <p>Older quoted history.</p>
            </div>
        </div>
        """

        let result = HTMLQuoteRemover.removeQuotes(from: html, mode: .quotedOnly)
        XCTAssertTrue(result?.contains("Reply.") ?? false)
        XCTAssertTrue(result?.contains("Photo: attached below") ?? false)
        XCTAssertFalse(result?.contains("Older quoted history.") ?? true)
    }

    /// A bordered `div` whose "to" ends one paragraph and whose ":" starts the next: a block
    /// edge is a space in a block's own text, as in `text()`, so there is no To label and the
    /// quote starts at the reference container (fourth review of PR 757).
    ///
    /// Revert-check: the space a block element or `<br>` adds in `EmailDOMQuoteRemover.ownText`.
    /// Joining the text with nothing reads "to:" and cuts at the block, removing its lines.
    func testRemoveQuotes_borderedBlockWithLabelSplitAcrossParagraphs_truncatesAtContainer() {
        let html = """
        <div class="WordSection1">
            <p>Reply.</p>
            <div style="border-top:solid #E1E1E1 1.0pt;padding-top:4px">
                <p>From: the site visit</p>
                <p>Subject: roof</p>
                <p>Forwarded to</p><p>: the crew, see the list</p>
            </div>
            <div id="mail-editor-reference-message-container">
                <p>Older quoted history.</p>
            </div>
        </div>
        """

        let result = HTMLQuoteRemover.removeQuotes(from: html, mode: .quotedOnly)
        XCTAssertTrue(result?.contains("Reply.") ?? false)
        XCTAssertTrue(result?.contains("Forwarded to") ?? false)
        XCTAssertFalse(result?.contains("Older quoted history.") ?? true)
    }

    func testRemoveQuotes_strongFromSubjectHeaderWithoutContainer_truncatesQuotedThread() {
        let html = """
        <div>Current reply.</div>
        <div><strong>From:</strong> Alice Example</div>
        <div><strong>Sent:</strong> Monday, January 1, 2026 9:00 AM</div>
        <div><strong>To:</strong> Bob Example</div>
        <div><strong>Subject:</strong> Re: Planning</div>
        <div>Older thread should be hidden.</div>
        """

        let result = HTMLQuoteRemover.removeQuotes(from: html)

        XCTAssertTrue(result?.contains("Current reply.") ?? false)
        XCTAssertFalse(result?.contains("Alice Example") ?? true)
        XCTAssertFalse(result?.contains("Older thread should be hidden.") ?? true)
    }

    // MARK: - Blockquote Patterns

    func testRemoveQuotes_blockquote_removesQuote() {
        let html = """
        <p>My thoughts on this.</p>
        <blockquote>
            <p>Previous message content</p>
        </blockquote>
        """
        let result = HTMLQuoteRemover.removeQuotes(from: html)
        XCTAssertTrue(result?.contains("My thoughts on this.") ?? false)
        XCTAssertFalse(result?.contains("Previous message content") ?? true)
    }

    func testRemoveQuotes_blockquoteWithAttributes_removesQuote() {
        let html = """
        <p>Response.</p>
        <blockquote type="cite" style="border-left:2px solid gray">
            <p>Cited content</p>
        </blockquote>
        """
        let result = HTMLQuoteRemover.removeQuotes(from: html)
        XCTAssertTrue(result?.contains("Response.") ?? false)
        XCTAssertFalse(result?.contains("Cited content") ?? true)
    }

    // MARK: - Main Content Preservation

    func testRemoveQuotes_preservesMainContent() {
        let html = """
        <div>
            <p>First paragraph of response.</p>
            <p>Second paragraph with important info.</p>
            <p>Third paragraph concluding.</p>
        </div>
        <div class="gmail_quote">
            <p>Quoted text to remove</p>
        </div>
        """
        let result = HTMLQuoteRemover.removeQuotes(from: html)
        XCTAssertTrue(result?.contains("First paragraph of response.") ?? false)
        XCTAssertTrue(result?.contains("Second paragraph with important info.") ?? false)
        XCTAssertTrue(result?.contains("Third paragraph concluding.") ?? false)
        XCTAssertFalse(result?.contains("Quoted text to remove") ?? true)
    }

    func testRemoveQuotes_preservesFormattingInMainContent() {
        let html = """
        <p>Here is my <strong>important</strong> response with <em>formatting</em>.</p>
        <div class="gmail_quote">
            <p>Quoted</p>
        </div>
        """
        let result = HTMLQuoteRemover.removeQuotes(from: html)
        XCTAssertTrue(result?.contains("<strong>important</strong>") ?? false)
        XCTAssertTrue(result?.contains("<em>formatting</em>") ?? false)
    }

    // MARK: - Multiple Quote Blocks

    func testRemoveQuotes_multipleQuoteBlocks_removesAll() {
        let html = """
        <p>My response.</p>
        <div class="gmail_quote">
            <p>First quote</p>
        </div>
        <p>More content.</p>
        <blockquote>
            <p>Second quote</p>
        </blockquote>
        """
        let result = HTMLQuoteRemover.removeQuotes(from: html)
        XCTAssertTrue(result?.contains("My response.") ?? false)
        XCTAssertTrue(result?.contains("More content.") ?? false)
        XCTAssertFalse(result?.contains("First quote") ?? true)
        XCTAssertFalse(result?.contains("Second quote") ?? true)
    }

    // MARK: - "On ... wrote:" Truncation Pattern

    func testRemoveQuotes_onWrotePattern_truncates() {
        let html = """
        <p>Sounds good!</p>
        <p>On Monday, January 15, 2024, John Doe wrote:</p>
        <p>Original message here</p>
        """
        let result = HTMLQuoteRemover.removeQuotes(from: html)
        XCTAssertTrue(result?.contains("Sounds good!") ?? false)
        XCTAssertFalse(result?.contains("Original message here") ?? true)
    }

    func testRemoveQuotes_onWroteSplitAcrossInlineNodesAfterBR_truncates() {
        let html = """
        <div>Current reply.<br>On Jan 1 <b>John</b> wrote:</div>
        <div>Original message here</div>
        """

        let result = HTMLQuoteRemover.removeQuotes(from: html)

        XCTAssertTrue(result?.contains("Current reply.") ?? false)
        XCTAssertFalse(result?.contains("John") ?? true)
        XCTAssertFalse(result?.contains("Original message here") ?? true)
    }

    // MARK: - Real-World Scenario Tests

    func testRemoveQuotes_stevenGambrelScenario_showsOnlyResponse() {
        // Simulates the Steven Gambrel email scenario
        let html = """
        <html>
        <body>
        <p>Well, gee, thanks....</p>
        <div id="mail-editor-reference-message-container">
            <div style="border-top:solid #B5C4DF 1.0pt">
                <p><b>From:</b> Brynn Putnam</p>
                <p><b>Subject:</b> Re: 1040 Fifth Ave - Proposed Artworks</p>
            </div>
            <div>
                <p>Previous email chain content here</p>
            </div>
        </div>
        </body>
        </html>
        """
        let result = HTMLQuoteRemover.removeQuotes(from: html)
        XCTAssertTrue(result?.contains("Well, gee, thanks....") ?? false)
        XCTAssertFalse(result?.contains("Previous email chain content") ?? true)
    }

    func testRemoveQuotes_brynnPutnamScenario_showsFullResponse() {
        // Simulates the Brynn Putnam email scenario with gmail_quote gmail_quote_container
        let html = """
        <html>
        <body>
        <div dir="ltr">
            <p>Thank you for indulging us with the option to review.</p>
            <br>
            <p>It turns out the art that we have doesn't work for the space.</p>
        </div>
        <div class="gmail_quote gmail_quote_container">
            <div class="gmail_attr">On Wed, Jan 15, 2024 Steven wrote:</div>
            <blockquote>
                <p>Previous message about artworks</p>
            </blockquote>
        </div>
        </body>
        </html>
        """
        let result = HTMLQuoteRemover.removeQuotes(from: html)
        XCTAssertTrue(result?.contains("Thank you for indulging us") ?? false)
        XCTAssertTrue(result?.contains("It turns out the art") ?? false)
        XCTAssertFalse(result?.contains("Previous message about artworks") ?? true)
    }

    // MARK: - Pattern Ordering Tests

    func testRemoveQuotes_onWroteInContentWithOutlookContainer_preservesContent() {
        // "On ... wrote:" in main content should NOT truncate when Outlook container exists
        // This tests the fix for Daisy Dixon's email being truncated prematurely
        let html = """
        <p>Hi Brynn and Kevin, I'm excited to be joining the project.</p>
        <p>On the furniture schemes, I wrote: we need to finalize selections.</p>
        <p>More important content here.</p>
        <div id="mail-editor-reference-message-container">
            <p>On Jan 15, 2024, Someone wrote:</p>
            <p>Quoted content</p>
        </div>
        """
        let result = HTMLQuoteRemover.removeQuotes(from: html)
        XCTAssertTrue(result?.contains("I'm excited to be joining the project") ?? false)
        XCTAssertTrue(result?.contains("On the furniture schemes, I wrote:") ?? false)
        XCTAssertTrue(result?.contains("More important content here") ?? false)
        XCTAssertFalse(result?.contains("Quoted content") ?? true)
    }

    func testRemoveQuotes_onWrotePatternMatchesBeforeContainer_containerTakesPriority() {
        // Even if "On ... wrote:" would match earlier in the HTML, the Outlook container
        // should be found first because it's checked first in pattern order
        let html = """
        <p>Response text.</p>
        <p>On Monday, she wrote: some notes about the project.</p>
        <p>Additional important content.</p>
        <div id="x_mail-editor-reference-message-container">
            <p>Previous email chain</p>
        </div>
        """
        let result = HTMLQuoteRemover.removeQuotes(from: html)
        XCTAssertTrue(result?.contains("Response text.") ?? false)
        XCTAssertTrue(result?.contains("On Monday, she wrote:") ?? false)
        XCTAssertTrue(result?.contains("Additional important content.") ?? false)
        XCTAssertFalse(result?.contains("Previous email chain") ?? true)
    }

    // MARK: - Mid-sentence "on the" preservation

    func testRemoveQuotes_onTheInMiddleOfSentence_preservesContent() {
        // Bug fix: "on the" in middle of sentence should NOT trigger "On ... wrote:" pattern
        let html = """
        <p>Hey!</p>
        <p>I need to reload on the Chablis. When can you deliver?</p>
        <p>Thanks!</p>
        <br>
        <p>On Jan 31, 2026 at 12:31 PM, Scott Wunderlich wrote:</p>
        <p>Hey Kevin, just checking in.</p>
        """
        let result = HTMLQuoteRemover.removeQuotes(from: html)
        XCTAssertTrue(result?.contains("on the Chablis") ?? false, "Should preserve 'on the Chablis'")
        XCTAssertTrue(result?.contains("When can you deliver") ?? false)
        XCTAssertTrue(result?.contains("Thanks!") ?? false)
        XCTAssertFalse(result?.contains("Hey Kevin") ?? true, "Should remove quoted content")
    }

    func testRemoveQuotes_onInMiddleParagraph_preservesContent() {
        // "on" appearing mid-paragraph should be preserved
        let html = """
        <p>I'm working on the project and it's going well.</p>
        <br>
        <p>On Monday, January 15, 2024, John Doe wrote:</p>
        <p>Original message here</p>
        """
        let result = HTMLQuoteRemover.removeQuotes(from: html)
        XCTAssertTrue(result?.contains("working on the project") ?? false)
        XCTAssertFalse(result?.contains("Original message here") ?? true)
    }

    func testRemoveQuotes_onWroteMidSentence_preservesCurrentContent() {
        let html = """
        <p>Following up on what John wrote: I agree with the plan.</p>
        <p>Current message should remain visible.</p>
        <p>On Monday, January 15, 2024, John Doe wrote:</p>
        <p>Original message here</p>
        """
        let result = HTMLQuoteRemover.removeQuotes(from: html)
        XCTAssertTrue(result?.contains("Following up on what John wrote: I agree with the plan.") ?? false)
        XCTAssertTrue(result?.contains("Current message should remain visible.") ?? false)
        XCTAssertFalse(result?.contains("Original message here") ?? true)
    }

    // MARK: - Edge Cases

    func testRemoveQuotes_emptyQuoteBlock_removesEmptyBlock() {
        let html = """
        <p>Content.</p>
        <div class="gmail_quote"></div>
        """
        let result = HTMLQuoteRemover.removeQuotes(from: html)
        XCTAssertTrue(result?.contains("Content.") ?? false)
        XCTAssertFalse(result?.contains("gmail_quote") ?? true)
    }

    func testRemoveQuotes_nestedQuotes_removesAll() {
        let html = """
        <p>Response.</p>
        <div class="gmail_quote">
            <p>First level quote</p>
            <blockquote>
                <p>Nested quote</p>
            </blockquote>
        </div>
        """
        let result = HTMLQuoteRemover.removeQuotes(from: html)
        XCTAssertTrue(result?.contains("Response.") ?? false)
        XCTAssertFalse(result?.contains("First level quote") ?? true)
        XCTAssertFalse(result?.contains("Nested quote") ?? true)
    }

    // MARK: - Removal Modes

    func testRemoveQuotes_quotedOnlyMode_preservesSignatureBlocks() {
        let html = """
        <p>Main content.</p>
        <div class="signature">Signature details</div>
        """

        let result = HTMLQuoteRemover.removeQuotes(from: html, mode: .quotedOnly)

        XCTAssertTrue(result?.contains("Main content.") ?? false)
        XCTAssertTrue(result?.contains("Signature details") ?? false)
    }

    func testRemoveQuotes_quotedAndSignaturesMode_removesSignatureBlocks() {
        let html = """
        <p>Main content.</p>
        <div class="signature">Signature details</div>
        """

        let result = HTMLQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)

        XCTAssertTrue(result?.contains("Main content.") ?? false)
        XCTAssertFalse(result?.contains("Signature details") ?? true)
    }

    func testRemoveQuotes_quotedAndSignaturesMode_removesOutlookMobileSignatureBlock() {
        let html = """
        <div>Hope everyone had a good week!</div>
        <div id="ms-outlook-mobile-signature">
            <p>Ally Varady</p>
            <p><img src="cid:image001.png@01DC96AF.8C2488C0"></p>
        </div>
        """

        let quotedOnly = HTMLQuoteRemover.removeQuotes(from: html, mode: .quotedOnly)
        let quotedAndSignatures = HTMLQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)

        XCTAssertTrue(quotedOnly?.contains("Ally Varady") ?? false)
        XCTAssertTrue(quotedOnly?.contains("cid:image001.png@01DC96AF.8C2488C0") ?? false)
        XCTAssertFalse(quotedAndSignatures?.contains("Ally Varady") ?? true)
        XCTAssertFalse(quotedAndSignatures?.contains("cid:image001.png@01DC96AF.8C2488C0") ?? true)
        XCTAssertTrue(quotedAndSignatures?.contains("Hope everyone had a good week!") ?? false)
    }

    func testRemoveQuotes_quotedAndSignaturesMode_removesNestedGmailSignatureBlockPreservingSignOffAndTail() {
        let html = """
        <div dir="ltr">
            <div class="gmail_default">Hi Kevin,</div>
            <div class="gmail_default"><br></div>
            <div class="gmail_default">Please find attached an invoice for planning services and cancellation support.</div>
            <div class="gmail_default"><br></div>
            <div class="gmail_default">Upon approval, we will charge the card on file.</div>
        </div>
        <div dir="ltr" class="gmail_signature" data-smartmail="gmail_signature">
            <div dir="ltr">
                <div>Best,<br>Janet</div>
                <div>
                    <table cellpadding="0" cellspacing="0" border="0">
                        <tbody>
                            <tr>
                                <td style="text-align:center">
                                    <a href="https://example.com/feature">Feature story</a>
                                </td>
                            </tr>
                            <tr>
                                <td><img src="https://example.com/signature/top.jpg" width="520"></td>
                            </tr>
                            <tr>
                                <td>
                                    <table cellpadding="0" cellspacing="20" border="0">
                                        <tbody>
                                            <tr>
                                                <td>
                                                    <h2>Janet Example</h2>
                                                    <p>COO / Partner</p>
                                                    <p>Example Travel</p>
                                                </td>
                                                <td width="0"><div></div></td>
                                                <td>
                                                    <table cellpadding="0" cellspacing="0" border="0">
                                                        <tbody>
                                                            <tr>
                                                                <td width="30"><img src="https://example.com/signature/phone.png" width="13"></td>
                                                                <td>617.221.4242 x100</td>
                                                            </tr>
                                                            <tr>
                                                                <td width="30"><img src="https://example.com/signature/email.png" width="13"></td>
                                                                <td><a href="mailto:janet@exampletravel.com">janet@exampletravel.com</a></td>
                                                            </tr>
                                                            <tr>
                                                                <td width="30"><img src="https://example.com/signature/web.png" width="13"></td>
                                                                <td><a href="https://exampletravel.com">exampletravel.com</a></td>
                                                            </tr>
                                                        </tbody>
                                                    </table>
                                                </td>
                                            </tr>
                                        </tbody>
                                    </table>
                                </td>
                            </tr>
                        </tbody>
                    </table>
                </div>
            </div>
        </div>
        <div class="gmail_default">P.S. one more thing.</div>
        """

        let result = HTMLQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)

        XCTAssertTrue(result?.contains("Please find attached an invoice for planning services and cancellation support.") ?? false)
        XCTAssertTrue(result?.contains("Upon approval, we will charge the card on file.") ?? false)
        XCTAssertTrue(result?.contains("Best,") ?? false)
        XCTAssertTrue(result?.contains("Janet") ?? false)
        XCTAssertTrue(result?.contains("P.S. one more thing.") ?? false)
        XCTAssertFalse(result?.contains("Feature story") ?? true)
        XCTAssertFalse(result?.contains("janet@exampletravel.com") ?? true)
        XCTAssertFalse(result?.contains("exampletravel.com") ?? true)
        XCTAssertFalse(result?.contains("gmail_signature") ?? true)
    }
}
