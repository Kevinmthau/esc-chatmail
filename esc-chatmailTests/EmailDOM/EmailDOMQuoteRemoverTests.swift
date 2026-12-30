import XCTest
import SwiftSoup
@testable import esc_chatmail

/// Tests for the DOM-based quote remover. These intentionally cover the
/// provider-specific structures that `HTMLQuoteRemover` delegates here.
///
/// Unlike `HTMLQuoteRemoverTests`, these tests don't compare HTML strings
/// directly (SwiftSoup re-emits HTML with normalized attribute order, which
/// would make exact-match comparisons flaky). They check semantic outcomes:
/// is the response visible? Is the quoted content gone?
final class EmailDOMQuoteRemoverTests: XCTestCase {

    // MARK: - Helpers

    private func plainText(_ html: String?) -> String {
        guard let html else { return "" }
        return EmailDocument.tryParse(html)?.plainText() ?? ""
    }

    // MARK: - F12 longer signatures and labeled contact links

    private func trailingContactHTML(_ html: String) throws -> String {
        let document = try SwiftSoup.parse(html)
        document.outputSettings().prettyPrint(pretty: false)
        try EmailDOMQuoteRemover.truncateTrailingContactSignature(in: document)
        return try document.body()?.html() ?? ""
    }

    func testF12LongSignatureUsesDOMLookbackIncludingBlankSlots() throws {
        // Revert-check: EmailDOMQuoteRemover.truncateTrailingContactSignature's 80-slot DOM lookback.
        for separator in ["", "<p></p>"] {
            let contacts = Array(repeating: "<p>john@example.test</p>", count: 40).joined(separator: separator)
            let html = "<p>Current reply.</p><p>Best,</p><p>John Smith</p>" + contacts
            let cleaned = try trailingContactHTML(html)
            XCTAssertEqual(plainText(cleaned), "Current reply.\n\nBest,\nJohn Smith", cleaned)

            let authored = "<p>Here are the contacts:</p><p>Partner</p>" + contacts
            XCTAssertEqual(plainText(try trailingContactHTML(authored)), plainText(authored))
        }
    }

    func testF12DOMLookbackBoundaryStaysBounded() throws {
        // Revert-check: the signoff is exactly lastNonEmpty - 80, with inclusive indexing.
        let prefix = "<p>Current reply.</p><p>Best,</p><p>John Smith</p>"
        let boundary = prefix + Array(repeating: "<p>john@example.test</p>", count: 79).joined()
        XCTAssertEqual(plainText(try trailingContactHTML(boundary)), "Current reply.\n\nBest,\nJohn Smith")
        let beyond = prefix + Array(repeating: "<p>john@example.test</p>", count: 82).joined()
        XCTAssertEqual(plainText(try trailingContactHTML(beyond)), plainText(beyond))
    }

    func testF12LabeledLinksRemoveOnlyCorroboratedSignatureAcrossLineShapes() throws {
        // Revert-check: signatureLines / trailing link-contact evidence, independent of wrapper and F1 cleanup.
        let email = "<a href='MAILTO:john@example.test'>Email me</a>"
        let phone = "<a href='tel:+14155551212'>Call the office</a>"
        let lines = ["Best,", "John Smith", "Partner", email, phone]
        let shapes = [
            "<p>Current reply.</p>" + lines.map { "<p>\($0)</p>" }.joined(),
            "<div>Current reply.<br>" + lines.joined(separator: "<br>") + "</div>",
            "<table><tr><td>Current reply.<br>Best,<br>John Smith<br>Partner</td><td>\(email)</td><td>\(phone)</td></tr></table>",
            // Revert-check: removeSignatureLines invalidates every removed row's table, even with an earlier paragraph boundary.
            "<p>Current reply.</p><p>Best,</p><table><tr><td>John Smith</td><td>\(email)</td><td>\(phone)</td></tr></table>",
            // Revert-check: shouldPreserveContactTable must not count contact labels as repeated people.
            "<p>Current reply.</p><p>Best,</p><p>John Smith</p><table><tr><td><a href='mailto:john@example.test'>Email</a></td></tr><tr><td><a href='tel:+14155551212'>Telephone</a></td></tr></table>"
        ]
        for html in shapes {
            let cleaned = try trailingContactHTML(html)
            XCTAssertTrue(plainText(cleaned).contains("Current reply."), cleaned)
            XCTAssertTrue(plainText(cleaned).contains("Best,"), cleaned)
            XCTAssertTrue(plainText(cleaned).contains("John Smith"), cleaned)
            XCTAssertFalse(cleaned.lowercased().contains("mailto:"), cleaned)
            XCTAssertFalse(cleaned.lowercased().contains("tel:"), cleaned)
            XCTAssertFalse(plainText(cleaned).contains("Partner"), cleaned)

            let authored = html + "<p>P.S. Please email me if the estimate changes.</p>"
            XCTAssertEqual(plainText(try trailingContactHTML(authored)), plainText(authored))
        }
    }

    func testF12LinkContactListsAndDirectoriesRemainIntact() throws {
        let email = "<a href='mailto:john@example.test'>Email me</a>"
        let phone = "<a href='tel:+14155551212'>Call the office</a>"
        let directory = "<table><tr><td>John Smith</td><td>\(email)</td></tr><tr><td>Jane Smith</td><td>\(phone)</td></tr></table>"
        let stackedDirectory = "<table><tr><td>John Smith<br>Partner<br>\(email)<br>\(phone)</td></tr>" +
            "<tr><td>Jane Smith<br>Partner<br>\(email)<br>\(phone)</td></tr></table>"
        for html in [
            "<p>Here are the contacts:</p><p>Partner</p><p>John Smith</p><p>\(email)</p><p>\(phone)</p>",
            "<p>Best,</p>" + directory,
            directory + "<p>Best,</p><p>Alex</p>",
            "<p>Current reply.</p>" + stackedDirectory
        ] {
            let cleaned = try trailingContactHTML(html)
            XCTAssertEqual(plainText(cleaned), plainText(html))
            let originalDocument = try SwiftSoup.parse(html)
            let cleanedDocument = try SwiftSoup.parse(cleaned)
            for selector in ["table", "tr", "td", "a[href]"] {
                XCTAssertEqual(try cleanedDocument.select(selector).size(), try originalDocument.select(selector).size())
            }
        }
    }

    func testF12LinkedContactDirectoriesPreserveBlockSeparatedRecords() throws {
        for block in ["p", "div"] {
            for wrapsName in [true, false] {
                let rows = ["Jane Doe", "John Smith"].map { name in
                    let nameHTML = wrapsName ? "<\(block)>\(name)</\(block)>" : name
                    return "<tr><td>" + nameHTML +
                        "<\(block)>Partner</\(block)>" +
                        "<\(block)><a href='mailto:person@example.test'>Email me</a></\(block)>" +
                        "<\(block)><a href='tel:+14155551212'>Call the office</a></\(block)>" +
                        "</td></tr>"
                }.joined()
                let html = "<p>The team is listed below.</p><table>\(rows)</table>"
                let cleaned = try trailingContactHTML(html)
                XCTAssertEqual(plainText(cleaned), plainText(html), html)
                let document = try SwiftSoup.parse(cleaned)
                XCTAssertEqual(try document.select("tr").size(), 2, html)
                XCTAssertEqual(try document.select("a[href]").size(), 4, html)
            }
        }
    }

    func testF12LinkedContactDirectoriesPreserveSideBySideRecords() throws {
        for block in ["p", "div", "br"] {
            for wrapsName in block == "br" ? [false] : [true, false] {
                let cells = ["Jane Doe", "John Smith"].map { name in
                    let lines = ["Partner",
                                 "<a href='mailto:person@example.test'>Email me</a>",
                                 "<a href='tel:+14155551212'>Call the office</a>"]
                    let nameHTML = wrapsName ? "<\(block)>\(name)</\(block)>" : name
                    let content = block == "br" ? ([name] + lines).joined(separator: "<br>") :
                        nameHTML + lines.map { "<\(block)>\($0)</\(block)>" }.joined()
                    return "<td>\(content)</td>"
                }.joined()
                let html = "<p>The team is listed below.</p><table><tr>\(cells)</tr></table>"
                let cleaned = try trailingContactHTML(html)
                XCTAssertEqual(plainText(cleaned), plainText(html), html)
                let document = try SwiftSoup.parse(cleaned)
                XCTAssertEqual(try document.select("td").size(), 2, html)
                XCTAssertEqual(try document.select("a[href]").size(), 4, html)
            }
        }
    }

    func testF12LinkedContactDirectoriesPreserveSequentialRecordsOutsideTables() throws {
        let lines = ["Jane Doe", "Partner",
                     "<a href='mailto:jane@example.test'>Email me</a>",
                     "<a href='tel:+14155551212'>Call the office</a>",
                     "John Smith", "Partner",
                     "<a href='mailto:john@example.test'>Email me</a>",
                     "<a href='tel:+14155551213'>Call the office</a>"]
        for block in ["p", "div", "br"] {
            let content = block == "br" ? "<div>\(lines.joined(separator: "<br>"))</div>" :
                lines.map { "<\(block)>\($0)</\(block)>" }.joined()
            let html = "<p>The team is listed below.</p>" + content
            let cleaned = try trailingContactHTML(html)
            XCTAssertEqual(plainText(cleaned), plainText(html), html)
            XCTAssertEqual(try SwiftSoup.parse(cleaned).select("a[href]").size(), 4, html)
        }
    }

    func testF12LinkedContactDirectoriesPreserveCombinedNamesAndTitles() throws {
        let lines = ["Jane Doe, Partner",
                     "<a href='mailto:jane@example.test'>Email me</a>",
                     "<a href='tel:+14155551212'>Call the office</a>",
                     "John Smith, Partner",
                     "<a href='mailto:john@example.test'>Email me</a>",
                     "<a href='tel:+14155551213'>Call the office</a>"]
        for block in ["p", "div", "br"] {
            let content = block == "br" ? "<div>\(lines.joined(separator: "<br>"))</div>" :
                lines.map { "<\(block)>\($0)</\(block)>" }.joined()
            let html = "<p>The team is listed below.</p>" + content
            let cleaned = try trailingContactHTML(html)
            XCTAssertEqual(plainText(cleaned), plainText(html), html)
            XCTAssertEqual(try SwiftSoup.parse(cleaned).select("a[href]").size(), 4, html)
        }
    }

    func testF12LinkedSinglePersonSignatureKeepsNameAndCompanyInOneRecord() throws {
        let lines = ["The estimate is ready.", "Best,", "Jane Doe", "Example Ventures",
                     "<a href='mailto:jane@example.test'>Email me</a>",
                     "<a href='tel:+14155551212'>Call the office</a>"]
        let html = lines.map { "<p>\($0)</p>" }.joined()
        let cleaned = try trailingContactHTML(html)
        XCTAssertEqual(plainText(cleaned), "The estimate is ready.\n\nBest,\nJane Doe", cleaned)
        XCTAssertTrue(try SwiftSoup.parse(cleaned).select("a[href]").isEmpty(), cleaned)
    }

    func testF12LabeledLinksRejectInstructionsMalformedTargetsAndAdjacentEvidence() throws {
        let validPhone = "<a href='tel:+14155551212'>Call the office</a>"
        let invalidEmailLines = [
            "<a href='mailto:john@example.test'>Please email me if the estimate changes.</a>",
            "Please <a href='mailto:john@example.test'>Email me</a> if the estimate changes.",
            "<a href='https://example.test/estimate'>Email me</a>",
            "<a href='mailto:'>Email me</a>",
            "<a href='mailto:john'>Email me</a>",
            "<a href='mailto:.@example.test'>Email me</a>",
            "<a href='mailto:a..b@example.test'>Email me</a>",
            "<a href='mailto:a.@example.test'>Email me</a>",
            "<a href='mailto:?body=john@example.test'>Email me</a>",
            "<a href='mailto:john@example.test\n'>Email me</a>",
            "<a href=' mailto:john@example.test'>Email me</a>",
            "<a href='x-mailto:john@example.test'>Email me</a>",
            "<a href='mailto:john@example.test'>Call the office</a>",
            "<a href='tel:+14155551212'>Email me</a>",
            "Phone: <a href='mailto:john@example.test'>Email me</a>",
            "Email: <a href='tel:+14155551212'>Call the office</a>",
            "<a href='mailto:john@example.test' hidden>Email me</a>Reference",
            "<a href='mailto:john@example.test'><img src='cid:badge'></a>Email me",
            "<a href='mailto:john@example.test'>Email me<img src='cid:badge'></a>",
            "<a href='mailto:john@example.test'>Email me</a> <a href='https://example.test/estimate'>Read the estimate</a>",
            "<a href='mailto:john@example.test'>Email me<br>Read the estimate</a>",
            "<a href='mailto:john@example.test'><span hidden>Email me</span>Read the estimate</a>"
        ]
        for email in invalidEmailLines {
            let html = "<p>Current reply.</p><div>Best,<br>John Smith<br>Partner<br>\(email)<br>\(validPhone)</div>"
            let cleaned = try trailingContactHTML(html)
            XCTAssertEqual(plainText(cleaned), plainText(html), html)
            XCTAssertEqual(cleaned.contains("cid:badge"), html.contains("cid:badge"), html)
        }
        for target in ["tel:", "tel:123", "tel:+14155551212abc", "tel:+14155551212\n", "https://example.test/phone", "x-tel:+14155551212"] {
            let html = "<p>Current reply.</p><p>Best,</p><p>John Smith</p><p>Partner</p>" +
                "<p><a href='mailto:john@example.test'>Email me</a></p><p><a href='\(target)'>Call the office</a></p>"
            XCTAssertEqual(plainText(try trailingContactHTML(html)), plainText(html), target)
        }
        for block in [
            "<p><a href='mailto:john@example.test'>Email me</a> | \(validPhone)</p>",
            "<p><a href='mailto:john@example.test'>Email me</a></p>",
            "<table><tr><td><a href='mailto:john@example.test'>Email me</a></td><td>Call the office</td></tr></table>"
        ] {
            let html = "<p>Current reply.</p><p>Best,</p><p>John Smith</p><p>Partner</p>" + block
            XCTAssertEqual(plainText(try trailingContactHTML(html)), plainText(html), html)
        }
    }

    func testF12LinkEvidenceCountsLinesAndDistinguishesTelephoneFromEmail() throws {
        let email = "<a href='mailto:john@example.test?subject=Estimate'>E<b>mail</b> me</a>"
        let secondEmail = "<a href='mailto:office@example.test'><b>Email</b> <i>us</i></a>"
        let phone = "<a href='TEL:+1 (415) 555-1212'><span hidden>Ignore this</span>Call the <b>office</b></a>"
        let body = "<p>Current reply.</p>"
        for contacts in [
            "<p>\(email)</p><p></p><p>\(phone)</p>",
            "<p>\(email) | \(phone)</p><p>\(secondEmail)</p>",
            "<p>Email: \(email)</p><p>Phone: \(phone)</p>"
        ] {
            // Revert-check: linkedContactEvidence feeds blank lookback, one-count-per-line, and non-email accounting.
            let html = body + "<p>John Smith</p>" + contacts
            XCTAssertEqual(plainText(try trailingContactHTML(html)), "Current reply.", html)
        }
        let emailOnly = body + "<p>John Smith</p><p>\(email)</p><p>\(secondEmail)</p>"
        XCTAssertEqual(plainText(try trailingContactHTML(emailOnly)), plainText(emailOnly))
    }

    func testF12InlineProjectionKeepsAnchorSlicesAndExistingTextOffsets() throws {
        // Revert-check: inlineHeaderLines associates link metadata during traversal, never by ancestor text.
        let document = try SwiftSoup.parse("""
        <div id='lines'>  😀 Reply.<br><a href='mailto:john@example.test'>E<b>mail</b> me<br><span hidden>Hidden label</span>Email us</a><br>Call the office<a href='tel:+14155551212' hidden>Call me</a><a href='mailto:john@example.test'><img src='cid:badge'></a></div>
        <table><tr><td id='email'><a href='mailto:john@example.test'>Email me</a></td><td id='plain'>Call the office</td></tr></table>
        """)
        let element = try XCTUnwrap(document.getElementById("lines"))
        let lines = EmailDOMQuoteRemover.inlineHeaderLines(in: element)
        XCTAssertEqual(lines.map(\.text), ["😀 Reply.", "E mail me", "Email us", "Call the office"])
        XCTAssertEqual(lines[0].startUTF16Offset, 2)
        XCTAssertEqual(lines[1].startTextNode?.getWholeText(), "E")
        XCTAssertEqual(lines[1].startUTF16Offset, 0)
        XCTAssertEqual(lines[1].links.map(\.text), ["Email me"])
        XCTAssertEqual(lines[2].links.map(\.text), ["Email us"])
        XCTAssertEqual(lines[1].links.map(\.rawTarget), ["mailto:john@example.test"])
        XCTAssertTrue(lines[3].links.isEmpty)
        XCTAssertEqual(lines[3].nonLinkText, "Call the office")
        let emailCell = try XCTUnwrap(document.getElementById("email"))
        let plainCell = try XCTUnwrap(document.getElementById("plain"))
        XCTAssertEqual(EmailDOMQuoteRemover.inlineHeaderLines(in: emailCell).first?.links.count, 1)
        XCTAssertEqual(EmailDOMQuoteRemover.inlineHeaderLines(in: plainCell).first?.links.count, 0)
    }

    // MARK: - Nil / empty

    func testRemoveQuotes_nilInput_returnsNil() {
        XCTAssertNil(EmailDOMQuoteRemover.removeQuotes(from: nil))
    }

    func testRemoveQuotes_emptyString_returnsString() {
        let result = EmailDOMQuoteRemover.removeQuotes(from: "")
        XCTAssertNotNil(result)
    }

    // MARK: - Gmail patterns

    func testRemoveQuotes_gmailQuote_dropsQuotedContent() {
        let html = """
        <p>My response here.</p>
        <div class="gmail_quote"><p>Original quoted content</p></div>
        """
        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html))
        XCTAssertTrue(text.contains("My response here."))
        XCTAssertFalse(text.contains("Original quoted content"))
    }

    func testRemoveQuotes_gmailQuote_withMultipleClasses() {
        let html = """
        <p>Visible body.</p>
        <div class="gmail_quote gmail_quote_container"><p>Quoted</p></div>
        """
        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html))
        XCTAssertTrue(text.contains("Visible body."))
        XCTAssertFalse(text.contains("Quoted"))
    }

    func testRemoveQuotes_gmailAttr_dropsAttribution() {
        let html = """
        <p>Reply.</p>
        <div class="gmail_attr">On Mon, Jan 15, 2024 at 10:30 AM John wrote:</div>
        <div class="gmail_quote"><p>Quoted content</p></div>
        """
        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html))
        XCTAssertTrue(text.contains("Reply."))
        XCTAssertFalse(text.contains("John wrote"))
        XCTAssertFalse(text.contains("Quoted content"))
    }

    // MARK: - Apple Mail

    func testRemoveQuotes_appleMailBlockquote_dropsCite() {
        let html = """
        <p>Reply.</p>
        <blockquote type="cite"><p>Earlier message</p></blockquote>
        """
        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html))
        XCTAssertTrue(text.contains("Reply."))
        XCTAssertFalse(text.contains("Earlier message"))
    }

    // MARK: - Outlook structural boundary

    func testRemoveQuotes_outlookReferenceContainer_truncates() {
        let html = """
        <p>Visible.</p>
        <div id="mail-editor-reference-message-container"><p>Quote</p></div>
        <p>Stale tail content</p>
        """
        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html))
        XCTAssertTrue(text.contains("Visible."))
        XCTAssertFalse(text.contains("Quote"))
        XCTAssertFalse(text.contains("Stale tail content"),
                       "Truncation at structural boundary should remove content after the boundary too.")
    }

    func testRemoveQuotes_outlookReferenceContainer_prefixedId_truncates() {
        // Outlook for the web prefixes IDs with `x_`.
        let html = """
        <p>Visible.</p>
        <div id="x_mail-editor-reference-message-container"><p>Quote</p></div>
        """
        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html))
        XCTAssertTrue(text.contains("Visible."))
        XCTAssertFalse(text.contains("Quote"))
    }

    func testRemoveQuotes_strongFromSubjectHeaderWithoutReferenceContainer_truncates() {
        let html = """
        <div>Current reply.</div>
        <div><strong>From:</strong> Alice Example</div>
        <div><strong>Sent:</strong> Monday, January 1, 2026 9:00 AM</div>
        <div><strong>To:</strong> Bob Example</div>
        <div><strong>Subject:</strong> Re: Planning</div>
        <div>Older thread should be hidden.</div>
        """

        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html))

        XCTAssertTrue(text.contains("Current reply."))
        XCTAssertFalse(text.contains("Alice Example"))
        XCTAssertFalse(text.contains("Older thread should be hidden."))
    }

    func testRemoveQuotes_tableHeaderBlockAfterQuoteMarker_truncates() {
        let html = """
        <div>Current reply.</div>
        <div>-----Original Message-----</div>
        <table>
            <tr><td>From:</td><td>Alice Example &lt;alice@example.com&gt;</td></tr>
            <tr><td>Sent:</td><td>Monday, January 1, 2026 9:00 AM</td></tr>
            <tr><td>To:</td><td>Bob Example</td></tr>
            <tr><td>Subject:</td><td>Re: Planning</td></tr>
        </table>
        <div>Older thread should be hidden.</div>
        """

        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html))

        XCTAssertEqual(text, "Current reply.")
        XCTAssertFalse(text.contains("Alice Example"))
        XCTAssertFalse(text.contains("Older thread should be hidden."))
    }

    func testRemoveQuotes_tableHeaderBlockAfterBlankSeparatorWithoutQuoteSignal_preservesContent() {
        let html = """
        <div>Please review this request.</div>
        <div><br></div>
        <table>
            <tr><td>From:</td><td>Alice Example &lt;alice@example.com&gt;</td></tr>
            <tr><td>To:</td><td>Support</td></tr>
            <tr><td>Date:</td><td>Monday, January 1, 2026 9:00 AM</td></tr>
            <tr><td>Subject:</td><td>Contact request</td></tr>
        </table>
        <div>Please follow up this week.</div>
        """

        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html))

        XCTAssertTrue(text.contains("Please review this request."))
        XCTAssertTrue(text.contains("From: Alice Example"))
        XCTAssertTrue(text.contains("alice@example.com"))
        XCTAssertTrue(text.contains("To: Support"))
        XCTAssertTrue(text.contains("Date: Monday, January 1, 2026 9:00 AM"))
        XCTAssertTrue(text.contains("Subject: Contact request"))
        XCTAssertTrue(text.contains("Please follow up this week."))
    }

    func testRemoveQuotes_earlierTableHeaderWithQuoteMarkerBeforeLaterNestedTableHeader_truncatesAtEarlierTable() {
        let html = """
        <html>
        <body>
        <div>Current reply.</div>
        <div>-----Original Message-----</div>
        <div><br></div>
        <table>
            <tr><td>From:</td><td>Alice Example &lt;alice@example.com&gt;</td></tr>
            <tr><td>Sent:</td><td>Monday, January 1, 2026 9:00 AM</td></tr>
            <tr><td>To:</td><td>Bob Example &lt;bob@example.com&gt;</td></tr>
            <tr><td>Subject:</td><td>Re: Planning</td></tr>
        </table>
        <div>First quoted block should be hidden.</div>
        <div><br></div>
        <table>
            <tr>
                <td>
                    <table>
                        <tr><td>From:</td><td>Carol Example &lt;carol@example.com&gt;</td></tr>
                        <tr><td>Sent:</td><td>Sunday, December 31, 2025 4:00 PM</td></tr>
                        <tr><td>To:</td><td>Alice Example &lt;alice@example.com&gt;</td></tr>
                        <tr><td>Subject:</td><td>Fwd: Planning</td></tr>
                    </table>
                </td>
            </tr>
        </table>
        <div>Nested quoted block should also be hidden.</div>
        </body>
        </html>
        """

        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html))

        XCTAssertEqual(text, "Current reply.")
        XCTAssertFalse(text.contains("Alice Example"))
        XCTAssertFalse(text.contains("First quoted block should be hidden."))
        XCTAssertFalse(text.contains("Carol Example"))
        XCTAssertFalse(text.contains("Nested quoted block should also be hidden."))
    }

    func testRemoveQuotes_nestedTableHeaderBlockAfterSignaturePreservesOuterReplyContent() {
        let html = """
        <html>
        <body>
        <table>
            <tr>
                <td>
                    <div>Current reply.</div>
                    <div>Jane Example</div>
                    <div>jane@example.com</div>
                    <table>
                        <tr><td>From:</td><td>Alice Example &lt;alice@example.com&gt;</td></tr>
                        <tr><td>Sent:</td><td>Monday, January 1, 2026 9:00 AM</td></tr>
                        <tr><td>To:</td><td>Bob Example &lt;bob@example.com&gt;</td></tr>
                        <tr><td>Subject:</td><td>Re: Planning</td></tr>
                    </table>
                </td>
            </tr>
            <tr><td>Older thread should be hidden.</td></tr>
        </table>
        </body>
        </html>
        """

        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html))

        XCTAssertTrue(text.contains("Current reply."))
        XCTAssertFalse(text.contains("Alice Example"))
        XCTAssertFalse(text.contains("Older thread should be hidden."))
    }

    func testRemoveQuotes_tableHeaderAfterTelephoneSignature_truncates() {
        let html = """
        <div>Current reply.</div>
        <div>Telephone: 415-555-1212</div>
        <table>
            <tr><td>From:</td><td>Alice Example &lt;alice@example.com&gt;</td></tr>
            <tr><td>Sent:</td><td>Monday, January 1, 2026 9:00 AM</td></tr>
            <tr><td>To:</td><td>Bob Example</td></tr>
            <tr><td>Subject:</td><td>Re: Planning</td></tr>
        </table>
        <div>Older thread should be hidden.</div>
        """

        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html))

        XCTAssertEqual(text, "Current reply.\n\nTelephone: 415-555-1212")
        XCTAssertFalse(text.contains("Alice Example"))
        XCTAssertFalse(text.contains("Older thread should be hidden."))
    }

    func testRemoveQuotes_tableFieldStyleContentWithoutQuoteMarker_preservesContent() {
        let html = """
        <div>Trip details</div>
        <table>
            <tr><td>From:</td><td>SFO</td></tr>
            <tr><td>To:</td><td>JFK</td></tr>
            <tr><td>Date:</td><td>Jun 1</td></tr>
        </table>
        <div>Window seat preferred.</div>
        """

        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html))

        XCTAssertTrue(text.contains("Trip details"))
        XCTAssertTrue(text.contains("From: SFO"))
        XCTAssertTrue(text.contains("To: JFK"))
        XCTAssertTrue(text.contains("Date: Jun 1"))
        XCTAssertTrue(text.contains("Window seat preferred."))
    }

    func testRemoveQuotes_midBodyFieldStyleLines_preservesContent() {
        let html = """
        <div>Trip details</div>
        <div><br></div>
        <div>From: SFO</div>
        <div>To: JFK</div>
        <div>Date: Jun 1</div>
        <div>Window seat preferred.</div>
        """

        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html))

        XCTAssertTrue(text.contains("Trip details"))
        XCTAssertTrue(text.contains("From: SFO"))
        XCTAssertTrue(text.contains("To: JFK"))
        XCTAssertTrue(text.contains("Date: Jun 1"))
        XCTAssertTrue(text.contains("Window seat preferred."))
    }

    func testRemoveQuotes_startOfBodyFieldStyleLines_preservesContent() {
        let html = """
        <div>From: SFO</div>
        <div>To: JFK</div>
        <div>Date: Jun 1</div>
        <div>Window seat preferred.</div>
        """

        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html))

        XCTAssertTrue(text.contains("From: SFO"))
        XCTAssertTrue(text.contains("To: JFK"))
        XCTAssertTrue(text.contains("Date: Jun 1"))
        XCTAssertTrue(text.contains("Window seat preferred."))
    }

    func testRemoveQuotes_brSeparatedHeaderBlock_truncates() {
        let html = """
        <div>Current reply.</div>
        <div>
            From: Alice Example &lt;alice@example.com&gt;<br>
            Sent: Monday, January 1, 2026 9:00 AM<br>
            To: Bob Example &lt;bob@example.com&gt;<br>
            Subject: Re: Planning<br><br>
            Older thread should be hidden.
        </div>
        """

        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html))

        XCTAssertEqual(text, "Current reply.")
        XCTAssertFalse(text.contains("Alice Example"))
        XCTAssertFalse(text.contains("Older thread should be hidden."))
    }

    func testRemoveQuotes_brSeparatedHeaderBlockAsFirstVisibleContent_preservesContent() {
        let html = """
        <div>
            From: Alice Example &lt;alice@example.com&gt;<br>
            Sent: Monday, January 1, 2026 9:00 AM<br>
            To: Support &lt;support@example.com&gt;<br>
            Subject: Contact request<br><br>
            Please call me back.
        </div>
        """

        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html))

        XCTAssertTrue(text.contains("From: Alice Example"))
        XCTAssertTrue(text.contains("alice@example.com"))
        XCTAssertTrue(text.contains("Subject: Contact request"))
        XCTAssertTrue(text.contains("Please call me back."))
    }

    func testRemoveQuotes_brSeparatedHeaderBlockAfterHiddenPreheaderAsFirstVisibleContent_preservesContent() {
        let html = """
        <div style="display:none; max-height:0; overflow:hidden;">Preview text before the visible message.</div>
        <div>
            From: Alice Example &lt;alice@example.com&gt;<br>
            Sent: Monday, January 1, 2026 9:00 AM<br>
            To: Support &lt;support@example.com&gt;<br>
            Subject: Contact request<br><br>
            Please call me back.
        </div>
        """

        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html))

        XCTAssertTrue(text.contains("From: Alice Example"))
        XCTAssertTrue(text.contains("alice@example.com"))
        XCTAssertTrue(text.contains("Subject: Contact request"))
        XCTAssertTrue(text.contains("Please call me back."))
    }

    func testRemoveQuotes_brSeparatedFieldStyleContentWithoutEmailMetadata_preservesContent() {
        let html = """
        <div>Trip details</div>
        <div>
            From: SFO<br>
            To: JFK<br>
            Date: Jun 1<br>
            Subject: Seat request<br><br>
            Window seat preferred.
        </div>
        """

        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html))

        XCTAssertTrue(text.contains("Trip details"))
        XCTAssertTrue(text.contains("From: SFO"))
        XCTAssertTrue(text.contains("To: JFK"))
        XCTAssertTrue(text.contains("Date: Jun 1"))
        XCTAssertTrue(text.contains("Subject: Seat request"))
        XCTAssertTrue(text.contains("Window seat preferred."))
    }

    func testRemoveQuotes_signatureMode_removesGenericContactSignatureBeforeHeader() {
        let html = """
        <div>Hi Kevin,</div>
        <div>The estimate changed.</div>
        <div>Buchalter</div>
        <div>Monica</div>
        <div>Mazzei</div>
        <div>Partner | Certified Family Law Specialist</div>
        <div>T</div>
        <div><br></div>
        <div>monica@examplelaw.com</div>
        <div>425 Market Street, Suite 2900</div>
        <div>San Francisco, CA 94105</div>
        <div>www.examplelaw.com</div>
        <div>From: Kevin Thau &lt;kmthau@gmail.com&gt;</div>
        <div>Sent: Thursday, February 12, 2026 12:45 PM</div>
        <div>To: Monica Example &lt;monica@examplelaw.com&gt;</div>
        <div>Subject: Re: Draft Settlement Letter</div>
        <div>Thanks for sending this over.</div>
        """

        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures))

        XCTAssertEqual(text, "Hi Kevin,\n\nThe estimate changed.")
        XCTAssertFalse(text.contains("Buchalter"))
        XCTAssertFalse(text.contains("From: Kevin Thau"))
    }

    func testRemoveQuotes_signatureMode_preservesPhoneSentenceBeforeCorporateSignatureAndOutlookQuote() {
        let html = """
        <p>Hi Recipient,</p>
        <p>&nbsp;</p>
        <p>Can you give me a call? 415-555-0101</p>
        <p>&nbsp;</p>
        <table>
          <tbody>
            <tr><td>Example Firm</td></tr>
            <tr><td>Alex Example</td></tr>
            <tr><td>Partner</td></tr>
            <tr><td>T (415) 555-0100</td></tr>
            <tr><td>alex@example.test</td></tr>
          </tbody>
        </table>
        <div style="border-top: solid #E1E1E1 1pt">
          <p>
            <b>From:</b> Sender Example &lt;sender@example.test&gt;<br>
            <b>Sent:</b> Friday, August 14, 2026 11:37 AM<br>
            <b>To:</b> Recipient Example &lt;recipient@example.test&gt;<br>
            <b>Subject:</b> Re: Example
          </p>
        </div>
        <p>Older quoted content.</p>
        """

        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures))

        XCTAssertEqual(text, "Hi Recipient,\n\nCan you give me a call? 415-555-0101")
        XCTAssertFalse(text.contains("Example Firm"))
        XCTAssertFalse(text.contains("Older quoted content."))
    }

    func testRemoveQuotes_signatureMode_preservesReferenceBeforeContactSignature() {
        let referenceLines = [
            "Do not pay the consultant",
            "DO NOT PAY THE CONSULTANT",
            "PLEASE CHECK WITH YOUR ATTORNEY",
            "DO NOT PAY THE CONSULTANT UNTIL APPROVED",
            "ATTORNEY APPROVAL IS REQUIRED BEFORE PAYMENT",
            "Consultant Approval Required Before You Pay",
            "STOP WORK UNTIL COUNSEL REVIEWS",
            "HOLD FUNDS UNTIL ATTORNEY CONFIRMS",
            "ESCALATE THIS TO THE ATTORNEY",
            "Hold Funds Until Attorney Confirms",
            "COMPANY CLOSED UNTIL FURTHER NOTICE",
            "Company Closed Until Further Notice",
            "GROUP DISCOUNTS AVAILABLE THROUGH FRIDAY",
            "Please check with your attorney",
            "I will check with counsel",
            "We need a new engineer",
            "The analyst will follow up",
            "Payment pending attorney approval",
            "Approval pending from counsel",
            "Service period: 2026-2027",
            "Service date: 2026-0815",
            "Office hours: 0900-1700",
            "Phone model: 1234-5678",
            "Emergency line: 08-15-2026 (office)",
            "Emergency line: 2026-0815",
            "After hours: 0900-1700",
            "After hours: 09.00-17.00",
            "After hours: 9.00-17.00",
            "After hours: 0900-2400",
            "Emergency line: 08 - 15 - 2026",
            "P2026-0815",
            "Deadline: 2026-08-15",
            "Case: 2026-0815",
            "P-2026-0815",
            "Case: 1234-5678",
            "Invoice: 12345678",
            "Invoice | 12345678",
            "Invoice Number | 12345678",
            "Reference Number | 1234-5678",
            "Deadline: 08-15-2026",
            "8-15-2026",
            "2026-8-15"
        ]

        for referenceLine in referenceLines {
            let html = """
            <div>Current reply.</div>
            <div>\(referenceLine)</div>
            <div>John Smith</div>
            <div>Partner</div>
            <div>john@example.test</div>
            <div>415-555-1212</div>
            """

            let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures))

            XCTAssertEqual(text, "Current reply.\n\n\(referenceLine)")
            XCTAssertFalse(text.contains("John Smith"))
            XCTAssertFalse(text.contains("john@example.test"))
        }
    }

    func testRemoveQuotes_signatureMode_removesDelimitedPhoneExtensionSignatures() {
        let phoneLines = [
            "T 415-555-1212 | x112",
            "T 415-555-1212, ext. 112",
            "T 415-555-1212; x112",
            "T 415-555-1212 / F 650-555-1212",
            "T 415-555-1212 │ M 650-555-1212",
            "T: 415-555-1212 F: 650-555-1213",
            "Phone Number: 415-555-1212"
        ]

        for phoneLine in phoneLines {
            let html = """
            <div>Current reply.</div>
            <div>John Smith</div>
            <div>Partner</div>
            <div>john@example.test</div>
            <div>\(phoneLine)</div>
            """

            let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures))

            XCTAssertEqual(text, "Current reply.", "Expected signature removal for: \(phoneLine)")
            XCTAssertFalse(text.contains("John Smith"), "Expected signature removal for: \(phoneLine)")
            XCTAssertFalse(text.contains("415-555-1212"), "Expected signature removal for: \(phoneLine)")
        }
    }

    func testIsContactSignatureLine_phoneFormatsDistinguishesStandaloneLinesFromProse() {
        // Revert-check: separator collapse, labelled business-hours modifiers, descriptive phone labels.
        let signatureLines = [
            "Office: 770-555-0148 | Fax: 770-555-0149",
            "T: 415-555-1212 | F: 650-555-1213",
            "P: 415-555-1212 | M: 650-555-1213",
            "Cell: 415-555-1212 | Office: 650-555-1213",
            "Office: 914-564-1325 | Monday - Friday | 9am - 5pm",
            "Office: 914-564-1325 | Mon–Fri 9am–5pm",
            "Phone: 914-564-1325 | 24/7",
            "Emergency line after hours: 914-373-4658",
            "After hours: 914-373-4658",
            "Emergency line: 555-1212 x112",
            "Toll-free number: +1 800-555-1212",

            "415-555-1212",
            "(415) 555-1212",
            "+1 415 555 1212",
            "415-555-1212 x112",
            "415-555-1212x112",
            "415-555-1212 extension 112",
            "415-555-1212, ext. 112",
            "415-555-1212; x112",
            "415-555-1212 (mobile)",
            "T (415) 227-3629",
            "T | 415-555-1212",
            "John Smith | Phone | 4155551212",
            "T 415-555-1212 | x112",
            "415-555-1212 | ext. 112",
            "T 415-555-1212 | F 415-555-1213",
            "T 415-555-1212 x100 | M 650-555-1212",
            "415-555-1212 (office) | 650-555-1212 (mobile)",
            "T 415-555-1212 / F 650-555-1212",
            "T 415-555-1212 │ M 650-555-1212",
            "T: 415-555-1212 F: 650-555-1213",
            "Phone: 415-555-1212",
            "Phone Number: 415-555-1212",
            "Cell: 650-255-5222",
            "Telephone: 415-555-1212",
            "Telephone Number: 415-555-1212",
            "Téléphone: 415-555-1212",
            "Teléfono: 415-555-1212",
            "Home: 415-555-1212",
            "Work: 415-555-1212",
            "W: 415-555-1212",
            "Main: 415-555-1212",
            "John Smith | 415-555-1212"
        ]
        let proseLines = [
            "Office: 914-564-1325 | call me anytime",
            "Phone: 914-564-1325 | Invoice 12345",
            "914-564-1325 | Mon-Fri 9am-5pm",
            "Call the emergency line: 914-373-4658.",
            "Reference line: 12345678",
            "Office reference: 914-373-4658",
            "Emergency line: 08-15-2026",
            "Emergency line: 12345678",
            "Service period: 2026-2027",
            "Service date: 2026-0815",
            "Office hours: 0900-1700",
            "Phone model: 1234-5678",
            "Emergency line: 08-15-2026 (office)",
            "Emergency line: 2026-0815",
            "After hours: 0900-1700",
            "After hours: 09.00-17.00",
            "After hours: 9.00-17.00",
            "After hours: 0900-2400",
            "Emergency line: 08 - 15 - 2026",

            "Can you give me a call? 415-283-6379",
            "Call me at (415) 555-1212 when you are free.",
            "My mobile is +1 415 555 1212; text me first.",
            "Phone: 415-555-1212 if anything comes up.",
            "P2026-0815",
            "Deadline: 2026-08-15",
            "Case: 2026-0815",
            "P-2026-0815",
            "Case: 1234-5678",
            "Invoice: 12345678",
            "Invoice | 12345678",
            "Invoice Number | 12345678",
            "Reference Number | 1234-5678",
            "Deadline: 08-15-2026",
            "8-15-2026",
            "2026-8-15",
            "P2 - 2026",
            "P: 1.2.3.4",
            "T: 12.30.00"
        ]

        for line in signatureLines {
            XCTAssertTrue(EmailDOMQuoteRemover.isContactSignatureLine(line), "Expected signature line: \(line)")
        }
        for line in proseLines {
            XCTAssertFalse(EmailDOMQuoteRemover.isContactSignatureLine(line), "Expected prose line: \(line)")
        }
    }

    func testBRAndTableSignaturesPreserveAuthoredPrefixAndSignOffName() {
        // Revert-check: sub-line expansion, ancestor raw-HTML invalidation, bounded surgery, sign-off/name policy.
        let contact = "Best,<br>John Smith<br>Partner<br>john@example.test<br>415-555-1212"
        let shapes = [
            "<div>Current reply.<br>\(contact)</div>",
            "<p>Current reply.</p><p>\(contact)</p>",
            "<table><tr><td>Current reply.<br>\(contact)</td></tr></table>",
            "<p>Current reply.</p><table><tr><td><img src='cid:badge'></td><td>\(contact)</td></tr></table>"
        ]
        for html in shapes {
            let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures) ?? html
            let text = plainText(cleaned)
            XCTAssertTrue(text.contains("Current reply."))
            XCTAssertTrue(text.contains("Best,"))
            XCTAssertTrue(text.contains("John Smith"))
            XCTAssertFalse(text.contains("Partner"), cleaned)
            XCTAssertFalse(text.contains("john@example.test"))
            // Leading media has no reliable signature ownership; retain it during inferred cleanup.
            XCTAssertEqual(cleaned.contains("cid:badge"), html.contains("cid:badge"))
        }
    }

    func testInferredSignaturePreservesLeadingMedia() {
        let contact = "Best,<br>John Smith<br>Partner<br>john@example.test<br>415-555-1212"
        for media in ["<img src='cid:floorplan'>", "<svg><image href='cid:floorplan'></image></svg>"] {
            for block in [
                "<div>\(media)<br>\(contact)</div>",
                "<div>\(media)\(contact)</div>",
                "<table><tr><td>\(media)<br>\(contact)</td></tr></table>",
                "<table><tr><td>\(media)</td><td>\(contact)</td></tr></table>"
            ] {
                let html = "<p>The floorplan is attached below.</p>" + block
                let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures) ?? html
                XCTAssertTrue(cleaned.contains("cid:floorplan"), cleaned)
                XCTAssertFalse(cleaned.contains("john@example.test"), cleaned)
                XCTAssertTrue(plainText(cleaned).contains("John Smith"), cleaned)
            }
        }
    }

    func testInferredSignaturePreservesTrailingMediaInsideSharedBlock() {
        let contact = "John Smith<br>Partner<br>john@example.test<br>415-555-1212"
        for block in [
            "<div>Current reply.<br>\(contact)<br><img src='cid:damage'></div>",
            "<table><tr><td>Current reply.<br>\(contact)<br><img src='cid:damage'></td></tr></table>",
            "<table><tr><td>Current reply.<br>\(contact)</td><td><img src='cid:damage'></td></tr></table>"
        ] {
            let cleaned = EmailDOMQuoteRemover.removeQuotes(from: block, mode: .quotedAndSignatures) ?? block
            XCTAssertTrue(cleaned.contains("cid:damage"), cleaned)
            XCTAssertTrue(plainText(cleaned).contains("Current reply."), cleaned)
        }
    }

    func testInferredSignaturePreservesMediaOnBoundaryAncestors() {
        let contacts = "Partner<br>john@example.test<br>415-555-1212"
        for block in [
            "<div><a href='cid:damage'>John Smith</a><br>\(contacts)</div>",
            "<div><a xlink:href='cid:damage'>John Smith</a><br>\(contacts)</div>",
            "<div style='background-image:url (cid:damage)'>John Smith<br>\(contacts)</div>",
            "<div><span style='background-image:url (cid:damage)'>John Smith</span><br>\(contacts)</div>"
        ] {
            let html = "<p>Current reply.</p>" + block
            let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures) ?? html
            XCTAssertTrue(cleaned.contains("cid:damage"), cleaned)
            XCTAssertTrue(plainText(cleaned).contains("Current reply."), cleaned)
        }
    }

    func testInferredSignaturePreservesLeadingCIDLinks() {
        let contact = "Best,<br>John Smith<br>Partner<br>john@example.test<br>415-555-1212"
        for attribute in ["href", "xlink:href"] {
            let html = "<p>Current reply.</p><div><a \(attribute)='cid:damage'></a><br>\(contact)</div>"
            let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures) ?? html
            XCTAssertTrue(cleaned.contains("cid:damage"), cleaned)
            XCTAssertFalse(cleaned.contains("john@example.test"), cleaned)
            XCTAssertTrue(plainText(cleaned).contains("John Smith"), cleaned)
        }
    }

    func testInferredSignatureDoesNotTruncateInsideDiagramText() {
        for tag in ["text", "title"] {
            let html = "<p>The floorplan is below.</p><div><svg><\(tag)>Floorplan</\(tag)>" +
                "<rect width='200' height='200'></rect></svg><br>John Smith<br>Partner<br>john@example.test<br>415-555-1212</div>"
            let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures) ?? html
            XCTAssertTrue(cleaned.contains("Floorplan"), cleaned)
            XCTAssertTrue(cleaned.contains("<rect"), cleaned)
        }
    }

    func testSubLineTruncationPreservesAllUnmarkedTrailingImages() {
        // Revert-check: stoppingAt bounds text-node surgery to the shared block, preserving all later unmarked images.
        let html = "<div>Current reply.<br>John Smith<br>Partner<br>john@example.test<br>415-555-1212</div>" +
            (1...4).map { "<p><img src='cid:photo\($0)'></p>" }.joined()
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures) ?? html
        for index in 1...4 {
            XCTAssertTrue(cleaned.contains("cid:photo\(index)"), cleaned)
        }
        XCTAssertFalse(cleaned.contains("john@example.test"), cleaned)
        XCTAssertTrue(plainText(cleaned).contains("Current reply."))
    }

    func testBRContactListAndReferenceGuardsSurviveSubLineExpansion() {
        // Revert-check: sub-lines must retain the contact-list veto and stop at reference/body lines.
        let list = "<div>Please contact:<br>Alice: alice@example.test<br>Bob: bob@example.test<br>415-555-1212</div>"
        XCTAssertEqual(plainText(EmailDOMQuoteRemover.removeQuotes(from: list, mode: .quotedAndSignatures)), plainText(list))
        let reference = "<div>Current reply.<br>Invoice | 12345678<br>John Smith<br>Partner<br>john@example.test<br>415-555-1212</div>"
        let cleaned = plainText(EmailDOMQuoteRemover.removeQuotes(from: reference, mode: .quotedAndSignatures))
        XCTAssertTrue(cleaned.contains("Invoice | 12345678"))
        XCTAssertFalse(cleaned.contains("John Smith"))
    }

    func testBoundedProductFillersDoNotAbsorbBodySentencesOrPostscripts() {
        // Revert-check: product fillers count only inside a confirmed signature; prose remains a boundary.
        let html = "<p>Current reply.</p><p>Best,</p><p>John Smith</p><p>Partner</p><p>Auto | Home | Life | Business</p><p>john@example.test</p><p>415-555-1212</p>"
        let cleaned = plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures))
        XCTAssertTrue(cleaned.contains("John Smith"))
        XCTAssertFalse(cleaned.contains("Auto"))
        for tail in ["P.S. Bring the draft.", "Please bring the draft."] {
            let withTail = html + "<p>\(tail)</p>"
            XCTAssertTrue(plainText(EmailDOMQuoteRemover.removeQuotes(from: withTail, mode: .quotedAndSignatures)).contains(tail))
        }
    }

    func testProductListBeforeSignaturePreservesAuthoredHeadingAndOptions() {
        let html = "<p>Current reply.</p><p>Available Options</p><p>Basic | Pro | Enterprise</p>" +
            "<p>John Smith</p><p>Partner</p><p>john@example.test</p><p>415-555-1212</p>"
        let cleaned = plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures))
        XCTAssertTrue(cleaned.contains("Available Options"), cleaned)
        XCTAssertTrue(cleaned.contains("Basic | Pro | Enterprise"), cleaned)
        XCTAssertFalse(cleaned.contains("john@example.test"), cleaned)
    }

    func testBRSignaturePreservesAuthoredContactInstructions() {
        for instruction in [
            "Please send the signed document to legal@example.test before Friday.",
            "Please upload the signed document to https://example.test/upload before Friday.",
            "Please meet us on Market Street.",
            "Send to legal@example.test."
        ] {
            let html = "<div>Current reply.<br>\(instruction)<br>John Smith<br>Partner<br>john@example.test<br>415-555-1212</div>"
            let cleaned = plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures))
            XCTAssertTrue(cleaned.contains(instruction), cleaned)
            XCTAssertFalse(cleaned.contains("john@example.test"), cleaned)
            let withPostscript = "<div>Current reply.<br>John Smith<br>Partner<br>john@example.test<br>415-555-1212<br>\(instruction)</div>"
            XCTAssertTrue(plainText(EmailDOMQuoteRemover.removeQuotes(from: withPostscript, mode: .quotedAndSignatures)).contains(instruction))
        }
    }

    func testContactTableWithColumnHeadingsIsNotASignature() {
        for tag in ["th", "td"] {
            let html = "<p>Please use the person listed below to arrange the repairs.</p>" +
                "<table><tr><\(tag)>Engineer</\(tag)><\(tag)>Role</\(tag)><\(tag)>Email</\(tag)><\(tag)>Phone</\(tag)></tr>" +
                "<tr><td>John Smith</td><td>Partner</td><td>john@example.test</td><td>415-555-1212</td></tr></table>"
            let cleaned = plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures))
            XCTAssertTrue(cleaned.contains("John Smith"), cleaned)
            XCTAssertTrue(cleaned.contains("Partner"), cleaned)
            XCTAssertTrue(cleaned.contains("john@example.test"), cleaned)
            XCTAssertTrue(cleaned.contains("415-555-1212"), cleaned)
        }
    }

    func testContactTableWithMultiplePeopleIsNotASignature() {
        let html = "<p>Use these people.</p><table>" +
            "<tr><td>John Smith</td><td>Partner</td><td>john@example.test</td><td>415-555-1212</td></tr>" +
            "<tr><td>Jane Brown</td><td>Partner</td><td>jane@example.test</td><td>212-555-1212</td></tr></table>"
        let cleaned = plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures))
        XCTAssertTrue(cleaned.contains("John Smith"), cleaned)
        XCTAssertTrue(cleaned.contains("john@example.test"), cleaned)
        XCTAssertTrue(cleaned.contains("Jane Brown"), cleaned)
        XCTAssertTrue(cleaned.contains("jane@example.test"), cleaned)
    }

    func testSingleContactTableRowRequiresStrongerSignatureEvidence() {
        let html = "<p>Please use the person listed below to arrange the repairs.</p>" +
            "<table><tr><td>John Smith</td><td>john@example.test</td><td>415-555-1212</td></tr></table>"
        let cleaned = plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures))
        XCTAssertTrue(cleaned.contains("John Smith"), cleaned)
        XCTAssertTrue(cleaned.contains("john@example.test"), cleaned)
        XCTAssertTrue(cleaned.contains("415-555-1212"), cleaned)
    }

    func testConfirmedSignatureTablesStillRemoveContactDetails() {
        for rows in [
            "<tr><td>John Smith</td><td>Partner</td><td>john@example.test</td><td>415-555-1212</td></tr>",
            "<tr><td>John Smith<br>john@example.test<br>415-555-1212</td></tr>",
            "<tr><td><img src='cid:badge'></td><td>John Smith<br>john@example.test<br>415-555-1212</td></tr>"
        ] {
            let html = "<p>Current reply.</p><table>\(rows)</table>"
            XCTAssertEqual(plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)), "Current reply.")
        }
    }

    func testHorizontalSignatureWithoutTitlePreservesPersonalSignOff() {
        let html = "<p>Current reply.</p><table><tr><td>Best,</td><td>John Smith</td>" +
            "<td>john@example.test</td><td>415-555-1212</td></tr></table>"
        let cleaned = plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures))
        XCTAssertTrue(cleaned.contains("Current reply."), cleaned)
        XCTAssertTrue(cleaned.contains("Best,"), cleaned)
        XCTAssertTrue(cleaned.contains("John Smith"), cleaned)
        XCTAssertFalse(cleaned.contains("john@example.test"), cleaned)
    }

    func testSignatureSignOffPolicyExcludesTitlesAndCompanyNames() {
        // Revert-check: the wrapper and inferred block use the same personal-name exclusion.
        // A sign-off inside a vendor wrapper is removed with the wrapper when the next
        // row is not a name. On the heuristic route the unpaired closing stays.
        for name in ["Partner", "Threash Insurance Agency"] {
            let wrapper = "<p>Current reply.</p><div class='gmail_signature'>Best,<br>\(name)<br>john@example.test<br>415-555-1212</div>"
            XCTAssertEqual(plainText(EmailDOMQuoteRemover.removeQuotes(from: wrapper, mode: .quotedAndSignatures)), "Current reply.")

            let heuristic = "<p>Current reply.</p><p>Best,</p><p>\(name)</p><p>john@example.test</p><p>415-555-1212</p>"
            XCTAssertEqual(plainText(EmailDOMQuoteRemover.removeQuotes(from: heuristic, mode: .quotedAndSignatures)), "Current reply.\n\nBest,")
        }
    }

    func testSignatureMetadataTailsAreRemovedWithoutClaimingLooseImages() {
        // Remove only recognized metadata after a confirmed contact block.
        for tail in ["NPN 1234567", "License number: AB-1234", "Registration #12345", "Licensed in GA, AL and TN - NPN 1234567"] {
            let html = "<p>Current reply.</p><p>Jane Doe</p><p>Partner</p><p>jane@example.test</p><p>415-555-1212</p><p>\(tail)</p><p><img src='cid:badge'></p>"
            let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures) ?? html
            XCTAssertEqual(plainText(cleaned), "Current reply.", tail)
            XCTAssertTrue(cleaned.contains("cid:badge"))
        }
        let contactList = "<p>Please contact:</p><p>Jane Doe</p><p>jane@example.test</p><p>415-555-1212</p><p>Please pick one.</p>"
        XCTAssertEqual(plainText(EmailDOMQuoteRemover.removeQuotes(from: contactList, mode: .quotedAndSignatures)), plainText(contactList))
    }

    func testSignatureTailSkipPreservesPostscriptsAndAuthoredInstructions() {
        // Revert-check: short authored sentences are not branding taglines.
        let signature = "<p>Current reply.</p><p>John Smith</p><p>Partner</p><p>john@example.test</p><p>415-555-1212</p>"
        for tail in [
            "P.S. Bring the draft.", "Please bring the draft.", "The estimate changed.",
            "Do not send the money.", "Deadline moved to Friday.",
            "Licensed driver needed for 2 days.",
            "Registration closes on September 15; send the application by then.",
            "Approve payment | Sign contract | Request changes",
            "Protecting what matters most.", "Auto | Home | Life | Business"
        ] {
            XCTAssertTrue(plainText(EmailDOMQuoteRemover.removeQuotes(from: signature + "<p>\(tail)</p>", mode: .quotedAndSignatures)).contains(tail))
        }
    }

    func testLegalFooterOpenersAreAnchoredToVisibleLineStart() {
        // Legal boilerplate is removed only as the tail of a confirmed contact signature.
        let signature = "<p>Current reply.</p><p>Jane Doe</p><p>Partner</p><p>jane@example.test</p><p>415-555-1212</p>"
        let footer = "<p>CONFIDENTIALITY NOTICE: This e-mail and any attachments are for the exclusive use of the intended recipient.</p>"
        XCTAssertEqual(plainText(EmailDOMQuoteRemover.removeQuotes(from: signature + footer, mode: .quotedAndSignatures)), "Current reply.")
        for body in ["<p>Please read the confidentiality notice: it changed.</p>", "<p>Please read the <b>confidentiality notice:</b> it changed.</p>"] {
            XCTAssertEqual(plainText(EmailDOMQuoteRemover.removeQuotes(from: body, mode: .quotedAndSignatures)), plainText(body))
        }
    }

    func testLegalFooterRequiresSignatureContextAndPreservesQuotedOnlyMode() {
        let footer = "<p>CONFIDENTIALITY NOTICE: This e-mail and any attachments are for the exclusive use of the intended recipient.</p>"
        let body = "<p>Here is the proposed template.</p>" + footer
        XCTAssertEqual(plainText(EmailDOMQuoteRemover.removeQuotes(from: body)), plainText(body))
        let signed = "<p>Current reply.</p><p>Jane Doe</p><p>Partner</p><p>jane@example.test</p><p>415-555-1212</p>" + footer
        XCTAssertEqual(plainText(EmailDOMQuoteRemover.removeQuotes(from: signed, mode: .quotedOnly)), plainText(signed))
        let postscript = signed + "<p>Do not approve yet.</p>"
        XCTAssertTrue(plainText(EmailDOMQuoteRemover.removeQuotes(from: postscript)).contains("Do not approve yet."))
    }

    func testSignatureMetadataTailScanIsBounded() {
        let signature = "<p>Current reply.</p><p>Jane Doe</p><p>Partner</p><p>jane@example.test</p><p>415-555-1212</p>"
        let tail = "<p>NPN 1234567</p>"
        XCTAssertEqual(plainText(EmailDOMQuoteRemover.removeQuotes(from: signature + String(repeating: tail, count: 3))), "Current reply.")
        XCTAssertTrue(plainText(EmailDOMQuoteRemover.removeQuotes(from: signature + String(repeating: tail, count: 4))).contains("jane@example.test"))
    }

    func testExplicitSignatureImageFeedsBubbleSuppressionWithoutIdentityOrDimensions() {
        // Explicit signature ownership suppresses a logo without filename or dimension clues.
        let html = "<p>Current reply.</p><div class='gmail_signature'><p>Jane Doe</p><p>Partner</p><p>jane@example.test</p><p>415-555-1212</p><p><img src='cid:arbitrary'></p></div>"
        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html, hasHTMLSourceHint: true, isForwardedEmail: false,
            isLikelyCalendarInvite: false, bodyText: nil, cleanedSnippet: "Current reply.", subject: "Review",
            attachmentSnapshots: [MessageBubbleAttachmentSnapshot(
                contentId: "arbitrary", filename: "asset.png", mimeType: "image/png",
                stateRaw: Attachment.State.queued.rawValue, localURL: nil, byteSize: 0,
                pageCount: 0, width: 0, height: 0
            )]
        )
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("arbitrary"))
    }

    func testAuthoredLegalParagraphsDoNotTruncateTheMessage() {
        for line in [
            "Disclaimer: figures are provisional.",
            "This email may contain errors.",
            "This email and any attachments need your approval.",
            "Confidentiality notice: can we remove this from the template?"
        ] {
            let html = "<p>Here are my concerns.</p><p>\(line)</p><p>Do not approve yet.</p>"
            XCTAssertEqual(plainText(EmailDOMQuoteRemover.removeQuotes(from: html)), plainText(html))
        }
    }

    func testAuthoredImageAfterContactSignatureRemainsDisplayable() {
        let html = "<p>Current reply.</p><p>Jane Doe</p><p>Partner</p><p>jane@example.test</p><p>415-555-1212</p><section>These are the latest pictures.</section><p><img src='cid:damage' width='1600' height='1200' alt='Cracked pipe'></p>"
        XCTAssertTrue((EmailDOMQuoteRemover.removeQuotes(from: html) ?? "").contains("cid:damage"))
        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html, hasHTMLSourceHint: true, isForwardedEmail: false,
            isLikelyCalendarInvite: false, bodyText: nil, cleanedSnippet: "Current reply.", subject: "Review",
            attachmentSnapshots: [MessageBubbleAttachmentSnapshot(
                contentId: "damage", filename: "photo.png", mimeType: "image/png",
                stateRaw: Attachment.State.queued.rawValue, localURL: nil, byteSize: 0,
                pageCount: 0, width: 1600, height: 1200
            )]
        )
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("damage"))
    }

    func testSignatureTailExpansionPreservesBodyMedia() {
        let signature = "<p>Current reply.</p><p>Jane Doe</p><p>Partner</p><p>jane@example.test</p><p>415-555-1212</p>"
        let notice = "CONFIDENTIALITY NOTICE: This e-mail and any attachments are for the exclusive use of the intended recipient."
        for tail in [
            "<p><img src='cid:damage'></p><p>NPN 1234567</p>",
            "<p><a href='cid:damage'>License #AB-1234</a></p>",
            "<p><a xlink:href='cid:damage'>License #AB-1234</a></p>",
            "<div style='background-image:url(cid:damage);width:1200px;height:800px'></div><p>NPN 1234567</p>",
            "<p>NPN 1234567<span style='background-image:url(cid:damage)'></span></p>",
            "<div background='cid:damage'></div><p>NPN 1234567</p>",
            "<p>NPN 1234567<img src='cid:damage'></p>",
            "<p><img src='cid:damage'></p><p>\(notice)</p>",
            "<p>\(notice)<img src='cid:damage'></p>"
        ] {
            let html = signature + tail
            XCTAssertTrue((EmailDOMQuoteRemover.removeQuotes(from: html) ?? "").contains("cid:damage"))
            let analysis = MessageBubbleHTMLAnalysisBuilder.build(
                canonicalHTML: html, hasHTMLSourceHint: true, isForwardedEmail: false,
                isLikelyCalendarInvite: false, bodyText: nil, cleanedSnippet: "Current reply.", subject: "Review",
                attachmentSnapshots: [MessageBubbleAttachmentSnapshot(
                    contentId: "damage", filename: "photo.png", mimeType: "image/png",
                    stateRaw: Attachment.State.queued.rawValue, localURL: nil, byteSize: 0,
                    pageCount: 0, width: 1600, height: 1200
                )]
            )
            XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("damage"))
        }
    }

    func testLegalSignatureTailPreservesAuthoredDiscussionAndPostscripts() {
        let signature = "<p>Current reply.</p><p>Jane Doe</p><p>Partner</p><p>jane@example.test</p><p>415-555-1212</p>"
        for tail in [
            "CONFIDENTIALITY NOTICE: This e-mail and any attachments are for the exclusive use of the intended recipient.<br><br>P.S. Do not send the money.",
            "Confidentiality notice: remove the intended recipient clause and the word confidential."
        ] {
            let html = signature + "<p>\(tail)</p>"
            XCTAssertEqual(plainText(EmailDOMQuoteRemover.removeQuotes(from: html)), plainText(html))
        }
    }

    func testSignatureNamesAndTitlesUseWordBoundaries() {
        // Revert-check: shared name/contact word boundaries and strong-support prose guard.
        for name in ["Marcella Ruiz", "Persephone Lee"] {
            XCTAssertTrue(SignatureSignOffPolicy.shouldPreserveNameLine(name))
        }
        for title in ["Loan Officer", "Chief Executive Officer", "Fairfax Insurance Agency", "Acme Inc.", "Co-Founder", "Director of Sales", "consultant", "Senior Financial Analyst", "software engineer"] {
            XCTAssertTrue(SignatureSignOffPolicy.isStrongSupportLine(title), title)
        }
        XCTAssertFalse(SignatureSignOffPolicy.isStrongSupportLine("The homeowner will coordinate with the broker."))
        XCTAssertFalse(SignatureSignOffPolicy.shouldPreserveNameLine("Partner"))
    }

    func testRemoveQuotes_signatureMode_preservesBodyLineBeforeContactSignatureWithoutBlank() {
        let html = """
        <div>The estimate changed.</div>
        <div>John Doe</div>
        <div>Partner</div>
        <div>john@example.com</div>
        <div>415.555.1212</div>
        """

        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures))

        XCTAssertEqual(text, "The estimate changed.")
        XCTAssertFalse(text.contains("John Doe"))
        XCTAssertFalse(text.contains("john@example.com"))
    }

    func testRemoveQuotes_signatureMode_removesMinimalContactSignatureWithoutTitle() {
        let html = """
        <div>The estimate changed.</div>
        <div>John Doe</div>
        <div>john@example.com</div>
        <div>415-555-1212</div>
        """

        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures))

        XCTAssertEqual(text, "The estimate changed.")
        XCTAssertFalse(text.contains("John Doe"))
        XCTAssertFalse(text.contains("john@example.com"))
        XCTAssertFalse(text.contains("415-555-1212"))
    }

    func testRemoveQuotes_signatureMode_preservesTrailingContactListWithFinalBodyLine() {
        let html = """
        <div>Please pick one of these contacts.</div>
        <div>Jane</div>
        <div>jane@example.com</div>
        <div>John</div>
        <div>john@example.com</div>
        <div>Please pick one</div>
        """

        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures))

        XCTAssertTrue(text.contains("Please pick one of these contacts."))
        XCTAssertTrue(text.contains("Jane"))
        XCTAssertTrue(text.contains("jane@example.com"))
        XCTAssertTrue(text.contains("John"))
        XCTAssertTrue(text.contains("john@example.com"))
        XCTAssertTrue(text.contains("Please pick one"))
    }

    func testRemoveQuotes_signatureMode_preservesTrailingContactListEndingOnContactLine() {
        let html = """
        <div>Here are the contacts:</div>
        <div>Jane</div>
        <div>jane@example.com</div>
        <div>John</div>
        <div>john@example.com</div>
        """

        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures))

        XCTAssertTrue(text.contains("Here are the contacts:"))
        XCTAssertTrue(text.contains("Jane"))
        XCTAssertTrue(text.contains("jane@example.com"))
        XCTAssertTrue(text.contains("John"))
        XCTAssertTrue(text.contains("john@example.com"))
    }

    func testRemoveQuotes_signatureMode_preservesTrailingContactListAfterBlankSeparatorEndingOnContactLine() {
        let html = """
        <div>Here are the contacts:</div>
        <div><br></div>
        <div>Jane</div>
        <div>jane@example.com</div>
        <div>John</div>
        <div>john@example.com</div>
        """

        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures))

        XCTAssertTrue(text.contains("Here are the contacts:"))
        XCTAssertTrue(text.contains("Jane"))
        XCTAssertTrue(text.contains("jane@example.com"))
        XCTAssertTrue(text.contains("John"))
        XCTAssertTrue(text.contains("john@example.com"))
    }

    func testRemoveQuotes_signatureMode_preservesReviewerEmailListEndingOnContactLine() {
        let html = """
        <div>Please email both reviewers:</div>
        <div>Alice Smith</div>
        <div>alice@example.com</div>
        <div>Bob Jones</div>
        <div>bob@example.com</div>
        """

        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures))

        XCTAssertTrue(text.contains("Please email both reviewers:"))
        XCTAssertTrue(text.contains("Alice Smith"))
        XCTAssertTrue(text.contains("alice@example.com"))
        XCTAssertTrue(text.contains("Bob Jones"))
        XCTAssertTrue(text.contains("bob@example.com"))
    }

    func testRemoveQuotes_signatureMode_preservesTrailingContactListWithNonKeywordIntro() {
        let html = """
        <div>Can you loop in these people?</div>
        <div>Alice Smith</div>
        <div>alice@example.com</div>
        <div>Bob Jones</div>
        <div>bob@example.com</div>
        """

        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures))

        XCTAssertTrue(text.contains("Can you loop in these people?"))
        XCTAssertTrue(text.contains("Alice Smith"))
        XCTAssertTrue(text.contains("alice@example.com"))
        XCTAssertTrue(text.contains("Bob Jones"))
        XCTAssertTrue(text.contains("bob@example.com"))
    }

    // MARK: - Text marker ("On ... wrote:")

    func testRemoveQuotes_onDateWrote_truncatesAtMarker() {
        let html = """
        <div>My reply.</div>
        <div>On Mon, Jan 15, 2024 at 10:30 AM John wrote:</div>
        <blockquote>Earlier message</blockquote>
        """
        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html))
        XCTAssertTrue(text.contains("My reply."))
        XCTAssertFalse(text.contains("John wrote"))
        XCTAssertFalse(text.contains("Earlier message"))
    }

    func testRemoveQuotes_onDateWroteAfterLineBreakInsideTextNode_removesFollowingNodes() {
        let html = """
        <p>Hello.
        On Mon, Jan 15, 2024 at 10:30 AM John wrote:<span>inline quote</span></p>
        <p>Older message</p>
        """
        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html))
        XCTAssertTrue(text.contains("Hello."))
        XCTAssertFalse(text.contains("John wrote"))
        XCTAssertFalse(text.contains("inline quote"))
        XCTAssertFalse(text.contains("Older message"))
    }

    func testRemoveQuotes_inlineSplitOnDateWrote_truncatesAtMarker() {
        let html = """
        <div>Current reply.</div>
        <div>On Jan 1 <b>John</b> wrote:</div>
        <div>Old thread should be hidden.</div>
        """

        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html))

        XCTAssertTrue(text.contains("Current reply."))
        XCTAssertFalse(text.contains("John"))
        XCTAssertFalse(text.contains("Old thread should be hidden."))
    }

    func testRemoveQuotes_inlineSplitOnDateWroteAfterBR_truncatesAtMarker() {
        let html = """
        <div>Current reply.<br>On Jan 1 <b>John</b> wrote:</div>
        <div>Old thread should be hidden.</div>
        """

        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html))

        XCTAssertTrue(text.contains("Current reply."))
        XCTAssertFalse(text.contains("John"))
        XCTAssertFalse(text.contains("Old thread should be hidden."))
    }

    func testRemoveQuotes_midSentenceOnWrote_preservesCurrentContent() {
        let html = """
        <p>Following up on what John wrote: I agree with the plan.</p>
        <p>Current message should remain visible.</p>
        <p>On Mon, Jan 15, 2024 at 10:30 AM John wrote:</p>
        <p>Older message</p>
        """

        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html))

        XCTAssertTrue(text.contains("Following up on what John wrote: I agree with the plan."))
        XCTAssertTrue(text.contains("Current message should remain visible."))
        XCTAssertFalse(text.contains("Older message"))
    }

    func testRemoveQuotes_inlineSplitMarkerBeforeSingleNodeMarker_truncatesAtEarlierSplitMarker() {
        let html = """
        <div>Current reply.</div>
        <div>On Jan 1 <b>John</b> wrote:</div>
        <div>Nested reply should be hidden.</div>
        <div>On Dec 31 Jane wrote:</div>
        <div>Older thread should also be hidden.</div>
        """

        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html))

        XCTAssertTrue(text.contains("Current reply."))
        XCTAssertFalse(text.contains("On Jan 1"))
        XCTAssertFalse(text.contains("John"))
        XCTAssertFalse(text.contains("Nested reply should be hidden."))
        XCTAssertFalse(text.contains("Jane"))
        XCTAssertFalse(text.contains("Older thread should also be hidden."))
    }

    func testRemoveQuotes_inlineSplitOnDateWrote_preservesPrefixBeforeMarker() {
        let html = """
        <p>Hello.
        On Jan 1 <b>John</b> wrote:<span>inline quote</span></p>
        <p>Older message</p>
        """

        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html))

        XCTAssertEqual(text, "Hello.")
        XCTAssertFalse(text.contains("John"))
        XCTAssertFalse(text.contains("inline quote"))
        XCTAssertFalse(text.contains("Older message"))
    }

    // MARK: - Signature mode

    func testRemoveQuotes_signatureMode_removesGmailSignature() {
        let html = """
        <p>Body.</p>
        <div class="gmail_signature">--<br>Sent from my iPhone</div>
        """
        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures))
        XCTAssertTrue(text.contains("Body."))
        XCTAssertFalse(text.contains("Sent from my iPhone"))
    }

    func testRemoveQuotes_signatureMode_preservesCombinedMultiWordSignOffAndName() {
        let html = """
        <p>Body.</p>
        <div class="gmail_signature">
            <div>Best regards John Ronald Reuel Tolkien</div>
            <div>Professor of Anglo-Saxon</div>
            <div>tolkien@example.com</div>
        </div>
        """
        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures))
        XCTAssertTrue(text.contains("Body."))
        XCTAssertTrue(text.contains("Best regards John Ronald Reuel Tolkien"))
        XCTAssertFalse(text.contains("Professor of Anglo-Saxon"))
        XCTAssertFalse(text.contains("tolkien@example.com"))
    }

    func testRemoveQuotes_signatureMode_preservesSignOffNameLineBreakAndTail() {
        let html = """
        <div>Body.</div>
        <div class="gmail_signature">
            <div>
                <div>Best,<br>Janet</div>
                <div><table><tr><td>617.221.4242</td></tr></table></div>
            </div>
        </div>
        <div>P.S. one more thing.</div>
        """
        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures))
        XCTAssertEqual(text, "Body.\n\nBest,\nJanet\n\nP.S. one more thing.")
        XCTAssertFalse(text.contains("617.221.4242"))
    }

    func testRemoveQuotes_quotedOnly_keepsSignature() {
        // In .quotedOnly mode the signature should remain, so callers using
        // the lighter mode can still see compose-time signatures.
        let html = """
        <p>Body.</p>
        <div class="gmail_signature">--<br>Sent from my iPhone</div>
        """
        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedOnly))
        XCTAssertTrue(text.contains("Body."))
        XCTAssertTrue(text.contains("Sent from my iPhone"))
    }

    // MARK: - Fragment vs document preservation

    func testRemoveQuotes_fragmentInput_returnsFragmentNotWrappedDocument() {
        // Reply quoting in MimeBuilder+Reply passes a fragment and expects a
        // fragment back. Wrapping a fragment with `<html><body>` would
        // corrupt outgoing MIME parts.
        let html = "<p>Body.</p><div class=\"gmail_quote\"><p>Quote</p></div>"
        let result = EmailDOMQuoteRemover.removeQuotes(from: html) ?? ""
        XCTAssertFalse(result.lowercased().contains("<html"),
                       "Fragment input should not gain <html> wrapper, got: \(result)")
        XCTAssertFalse(result.lowercased().contains("<body"),
                       "Fragment input should not gain <body> wrapper, got: \(result)")
    }

    func testRemoveQuotes_fragmentWithHeaderElement_returnsFragmentNotWrappedDocument() {
        let html = """
        <header><p>Body.</p></header>
        <div class="gmail_quote"><p>Quote</p></div>
        """

        let result = EmailDOMQuoteRemover.removeQuotes(from: html) ?? ""

        XCTAssertFalse(result.lowercased().contains("<html"),
                       "Fragment input should not gain <html> wrapper, got: \(result)")
        XCTAssertFalse(result.lowercased().contains("<body"),
                       "Fragment input should not gain <body> wrapper, got: \(result)")
        XCTAssertTrue(result.contains("<header>"))
        XCTAssertTrue(result.contains("<p>Body.</p>"))
        XCTAssertFalse(result.contains("Quote"))
    }

    func testRemoveQuotes_standaloneTableRowFragmentPreservesLayout() {
        let html = "<tr><td>Visible body.</td></tr>"

        let result = EmailDOMQuoteRemover.removeQuotes(from: html) ?? ""
        let lowercasedResult = result.lowercased()

        XCTAssertFalse(lowercasedResult.contains("<html"),
                       "Fragment input should not gain <html> wrapper, got: \(result)")
        XCTAssertFalse(lowercasedResult.contains("<body"),
                       "Fragment input should not gain <body> wrapper, got: \(result)")
        XCTAssertTrue(lowercasedResult.contains("<tr"))
        XCTAssertTrue(result.contains("<td>Visible body.</td>"))
    }

    func testRemoveQuotes_documentInput_returnsFullDocument() {
        let html = """
        <!DOCTYPE html>
        <html>
        <head><title>Test</title></head>
        <body><p>Body.</p><div class="gmail_quote"><p>Quote</p></div></body>
        </html>
        """
        let result = EmailDOMQuoteRemover.removeQuotes(from: html) ?? ""
        XCTAssertTrue(result.lowercased().contains("<html"),
                      "Document input should keep <html> wrapper, got: \(result)")
    }

    func testRemoveQuotes_lateBodyDocumentPreservesBodyAttributes() throws {
        let preheader = String(repeating: "Hidden preheader text. ", count: 120)
        let html = #"""
        <!-- \#(preheader) -->
        <body class="promo" style="margin:0" bgcolor="#f4f4f4">
          <p>Body.</p>
          <div class="gmail_quote"><p>Quote</p></div>
        </body>
        """#
        let bodyRange = try XCTUnwrap(html.range(of: "<body"))
        XCTAssertGreaterThan(html.distance(from: html.startIndex, to: bodyRange.lowerBound), 2048)

        let result = EmailDOMQuoteRemover.removeQuotes(from: html) ?? ""
        let lowercasedResult = result.lowercased()

        XCTAssertTrue(lowercasedResult.contains("<body"))
        XCTAssertTrue(result.contains(#"class="promo""#))
        XCTAssertTrue(result.contains(#"style="margin:0""#))
        XCTAssertTrue(result.contains("bgcolor=\"#f4f4f4\""))
        XCTAssertTrue(result.contains("<p>Body.</p>"))
        XCTAssertFalse(result.contains("Quote"))
    }

    // MARK: - Front core: bare hosts, owned media, wrapper name preservation, lead-in veto

    // Revert-check: EmailDOMQuoteRemover.signatureWrapperSelectors "div.front-signature"
    // and removeSignatureWrappers' name preservation after an outside sign-off.
    func testRemoveQuotes_signatureMode_frontWrapperRemovedAndNameAfterOutsideSignOffKept() {
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: FrontSignatureFixture.html, mode: .quotedAndSignatures)
        let text = plainText(cleaned)
        XCTAssertEqual(text, "Hi Jordan,\n\nJust so I'm clear, would you like me to go ahead and pay the balance?\n\nThanks so much,\n\nAvery Fenwick")
        XCTAssertFalse(cleaned?.contains("<table") ?? true, "the wrapper route owns the logo and icon markup")
        XCTAssertFalse(cleaned?.contains("front-blockquote") ?? true)
    }

    // Revert-check: URLPatterns.bareHostLine (the scan stops at "acmeadvisory.com" without it),
    // SignaturePatterns.signOffPhrases "thanks so much" (nothing anchors the pair without it), and
    // EmailDOMQuoteRemover.isSignatureOwnedMedia (the logo cell inside the widened range vetoes
    // removal without it). Each alone leaves the card in the bubble.
    func testRemoveQuotes_signatureMode_frontShapeWithoutClassTokenUsesHeuristicRoute() {
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: FrontSignatureFixture.tokenFreeHTML, mode: .quotedAndSignatures)
        let text = plainText(cleaned)
        // The heuristic route re-emits the pair as one <div> with a <br>; the bubble pipeline's
        // unwrap turns that into the same two-paragraph text the wrapper route produces.
        XCTAssertEqual(text, "Hi Jordan,\n\nJust so I'm clear, would you like me to go ahead and pay the balance?\n\nThanks so much,\nAvery Fenwick")
        for removed in ["Associate Relationship Manager", "acmeadvisory.com", "Direct:", "Los Angeles"] {
            XCTAssertFalse(text.contains(removed), text)
        }
    }

    // Revert-check: EmailDOMQuoteRemover.isSignatureOwnedMedia rules: aria-hidden, 1x1, width-only
    // <= 48, sized image-only social profile link <= 64 (never a post/video path, never unsized),
    // sized image-only https link with every declared side <= 100.
    func testIsSignatureOwnedMedia_ownsIconsPixelsAndSmallLinkedLogosOnly() throws {
        let html = """
        <div>
        <img id="pixel" src="https://t.example/p.gif" aria-hidden="true">
        <img id="onebyone" src="https://t.example/p.gif" width="1" height="1">
        <img id="widthonly" src="https://cdn.example/i.png" width="20">
        <img id="styled" src="https://cdn.example/i.png" style="width: 16px; height: 16px">
        <img id="tall" src="https://cdn.example/i.png" width="48" height="49">
        <img id="heightonly" src="https://cdn.example/i.png" height="20">
        <a href="https://www.linkedin.com/company/acme"><img id="social" src="https://cdn.example/in.png" width="24"></a>
        <a href="https://www.linkedin.com/in/janedoe"><img id="socialunsized" src="cid:screenshot"></a>
        <a href="https://www.linkedin.com/company/acme"><img id="socialwide" src="https://cdn.example/x.png" width="80"></a>
        <a href="https://www.linkedin.com/posts/acme_123"><img id="socialpost" src="cid:damage" width="600"></a>
        <a href="https://www.linkedin.com/posts/acme_123"><img id="socialpostsmall" src="https://cdn.example/p.png" width="80" height="80"></a>
        <a href="https://twitter.com/acme/status/1"><img id="tweet" src="cid:shot"></a>
        <a href="https://www.youtube.com/watch?v=1"><img id="video" src="cid:thumb" width="320" height="180"></a>
        <a href="https://www.youtube.com/watch?v=1"><img id="badge" src="https://cdn.example/yt.png" width="60" height="60"></a>
        <a href="https://signatures.example/acme"><img id="logo" src="https://cdn.example/logo.png" height="70"></a>
        <a href="https://docs.example/plan"><img id="photo" src="https://cdn.example/photo.jpg" width="1200" height="800"></a>
        <a href="https://docs.example/plan"><img id="undimensioned" src="https://cdn.example/photo.jpg"></a>
        <a href="https://twitter.com/acme">Follow us <img id="labeled" src="https://cdn.example/tw.png"></a>
        <picture id="picture"><img src="https://cdn.example/big.jpg" width="20" height="20"></picture>
        <img id="alt" src="cid:floorplan" alt="Company logo">
        </div>
        """
        let document = try SwiftSoup.parse(html)
        func owned(_ id: String) throws -> Bool {
            EmailDOMQuoteRemover.isSignatureOwnedMedia(try XCTUnwrap(document.getElementById(id)))
        }
        for id in ["pixel", "onebyone", "widthonly", "styled", "social", "logo", "badge"] {
            XCTAssertTrue(try owned(id), id)
        }
        for id in ["tall", "heightonly", "socialunsized", "socialwide", "socialpost", "socialpostsmall", "tweet", "video", "photo",
                   "undimensioned", "labeled", "picture", "alt"] {
            XCTAssertFalse(try owned(id), id)
        }
    }

    // Revert-check: EmailDOMQuoteRemover.isSignatureOwnedMedia inside containsSignatureTailMedia.
    func testInferredSignatureRemovesBlockWithTrailingSocialIcons() throws {
        let html = """
        <div>Current reply.</div>
        <div>Best,<br>Jane Doe<br>Partner<br><a href="mailto:jane@example.test">jane@example.test</a><br>415-555-1212<br>
        <a href="https://www.linkedin.com/company/acme"><img src="https://cdn.example/in.png" width="20" height="20" alt="-"></a>&nbsp;
        <a href="https://twitter.com/acme"><img src="https://cdn.example/tw.png" width="20" height="20" alt="-"></a></div>
        """
        let cleaned = try trailingContactHTML(html)
        XCTAssertEqual(plainText(cleaned), "Current reply.\n\nBest,\nJane Doe", cleaned)
        XCTAssertFalse(cleaned.contains("<img"), cleaned)
    }

    // HONEST SCOPE: passes at HEAD. A dimensioned screenshot linked to a tweet is authored media:
    // it stays, and so does the media-before-signature prefix handling that keeps it in place. The
    // guard this pins is that isSignatureOwnedMedia's social rule never owns a content-path link.
    func testInferredSignaturePreservesSocialLinkedScreenshotBeforeSignOff() throws {
        let html = """
        <div>Look at this.<br><a href="https://twitter.com/acme/status/123"><img src="cid:shot" width="600" height="400"></a><br>
        Best,<br>Jane Doe<br>Partner<br><a href="mailto:jane@example.test">jane@example.test</a><br>415-555-1212</div>
        """
        let cleaned = try trailingContactHTML(html)
        XCTAssertTrue(cleaned.contains("cid:shot"), cleaned)
        XCTAssertEqual(plainText(cleaned), "Look at this.\n\nBest,\nJane Doe", cleaned)
    }

    // Revert-check: URLPatterns.bareHostLine allowlist (every label two characters, explicit TLDs).
    func testIsTrailingSignatureContactLine_bareHostAllowlist() {
        for host in ["acmeadvisory.com", "www.nordvik.no", "nordvik.no", "Web: acme.co.uk", "acme.io/", "logo.ai", "NORDVIK.NO"] {
            XCTAssertTrue(EmailDOMQuoteRemover.isTrailingSignatureContactLine(host), host)
            XCTAssertTrue(EmailDOMQuoteRemover.isContactSignatureLine(host), host)
        }
        for notHost in ["main.cc", "README.md", "script.py", "photos.heic", "video.mov", "M.Sc", "e.g.", "Ph.D.",
                        "acme.com is down", "See acme.com", "Nordvik AS", "a.co", "acme.com."] {
            XCTAssertFalse(EmailDOMQuoteRemover.isTrailingSignatureContactLine(notHost), notHost)
        }
    }

    // Revert-check: the host list in EmailDOMQuoteRemover.isBareHostContactLine (the site rows read as
    // no contact), and signatureLinkLabelPattern (the phone row keeps the address's label as a suffix).
    func testIsTrailingSignatureContactLine_siteRowsAndLabeledAddresses_areContactRows() {
        for row in ["NWHI.FUND • NWRG.COM", "acme.com | acme.co.uk", "Web: acme.io • acme.com"] {
            XCTAssertTrue(EmailDOMQuoteRemover.isBareHostContactLine(row), row)
            XCTAssertTrue(EmailDOMQuoteRemover.isContactSignatureLine(row), row)
            XCTAssertTrue(EmailDOMQuoteRemover.isTrailingSignatureContactLine(row), row)
        }
        for notRow in ["photos.heic • video.mov", "acme.com • notes", "See acme.com • acme.co", "acme.com •", "• acme.com"] {
            XCTAssertFalse(EmailDOMQuoteRemover.isBareHostContactLine(notRow), notRow)
            XCTAssertFalse(EmailDOMQuoteRemover.isTrailingSignatureContactLine(notRow), notRow)
        }
        for row in ["D\u{A0} 212.555.0147\u{A0}\u{A0} E\u{A0} AFENWICK@NWRG.COM", "T 415-555-1212 W www.example.com",
                    "415-555-1212 Email: jane@example.test", "T 415-555-1212 W www.example.com E jane@example.test"] {
            XCTAssertTrue(EmailDOMQuoteRemover.isTrailingSignatureContactLine(row), row)
        }
        for prose in ["Please write to jane@example.test", "Call 415-555-1212 then email jane@example.test",
                      "Please email jane@example.test", "To RSVP, email jane@example.test",
                      "Questions: email help@acme.com", "Write to jane@example.test or email help@acme.com"] {
            XCTAssertFalse(EmailDOMQuoteRemover.isTrailingSignatureContactLine(prose), prose)
        }
    }

    // The sender writes the row, so reading its labels may not be worse than linear in it. Each row
    // is labels before something the label's look ahead takes and no link pattern does, so no link
    // ends a stretch. The bound is far above a linear pass and far below a quadratic one: with each
    // stretch read back to the row's start, a 60 KB row took 58 to 148 s on the iOS 27 simulator
    // (2026-12-18), and well under a second as it is.
    // Revert-check: `stretchStart = NSMaxRange(label.range)` in
    // EmailDOMQuoteRemover.removingSignatureLinkLabels (every stretch reads back to the address).
    func testIsTrailingSignatureContactLine_rowOfManyLabels_isReadInLinearTime() {
        for unit in ["e x@ ", "w www. ", "Email: a@ ", "E\u{A0}x@\u{A0}"] {
            let row = "jane@example.test " + String(repeating: unit, count: 60_000 / unit.utf16.count)
            let start = Date()
            _ = EmailDOMQuoteRemover.isTrailingSignatureContactLine(row)
            XCTAssertLessThan(Date().timeIntervalSince(start), 3, unit)
        }
    }

    // A row of plain text keeps its runs of spaces (`RepeatedSignatureRemover` asks this of one), where
    // the DOM's rows hold single ones. One run of 60,000 took 20 minutes in a debug build.
    // Revert-check: the look-behind before each white-space pattern of isSignaturePhoneLineAsWritten
    // and isSignaturePhoneSegmentSequence.
    func testIsTrailingSignatureContactLine_rowWithALongRunOfSpaces_isReadInLinearTime() {
        let run = String(repeating: " ", count: 60_000)
        for row in ["See\(run)you", "T 212\(run)555 / 0142"] {
            let start = Date()
            _ = EmailDOMQuoteRemover.isTrailingSignatureContactLine(row)
            XCTAssertLessThan(Date().timeIntervalSince(start), 3, String(row.prefix(5)))
        }
        for (row, isContact) in [("T: 212-555-0142  /   M: 917-555-0142", true), ("212-555-0142   |  M: 917-555-0142", true),
                                 ("Tel: 212-555-0142   Fax: 212-555-0143", true), ("See   you", false)] {
            XCTAssertEqual(EmailDOMQuoteRemover.isTrailingSignatureContactLine(row), isContact, row)
        }
    }

    // Revert-check: the stretch test in EmailDOMQuoteRemover.removingSignatureLinkLabels (with every
    // label taken off, the RSVP line reads as "To RSVP" and an address, a contact row, and goes with
    // the signature below it).
    func testTrailingContactSignature_labeledAddressInTheAuthorsInstruction_isKept() throws {
        let html = """
        <p>The party is Saturday.</p><p>To RSVP, email jane@example.test</p>
        <p>John Smith</p><p>Event Director</p><p>(415) 555-1212</p><p>john@acme.com</p>
        """
        let text = plainText(try trailingContactHTML(html))
        XCTAssertTrue(text.contains("To RSVP, email jane@example.test"), text)
    }

    // An Outlook signature all in capitals, opened by no sign-off (debug package 2026-12-18, names
    // and numbers changed): a name and title joined by a bullet, the firm's names, an address, a
    // phone and a labeled address on one row, and a row of the firm's sites. Every row stayed.
    // Revert-check (each alone keeps the signature): the bullet joiner in
    // SignatureSignOffPolicy.isStrongSupportLine (the name row is kept), the host list in
    // EmailDOMQuoteRemover.isBareHostContactLine and signatureLinkLabelPattern (nothing is removed).
    func testTrailingContactSignature_capitalsWithNoSignOff_isRemoved() throws {
        let row = #"<p class="MsoNormal"><span style="font-size:7.5pt;color:#7F7F7F">"#
        let html = """
        <p class="MsoNormal"><span style="font-size:12.0pt">Love it! <o:p></o:p></span></p>
        <p class="MsoNormal"><span style="font-size:12.0pt"><o:p>&nbsp;</o:p></span></p>
        \(row)<b>AVERY FENWICK • PRINCIPAL</b></span></p>
        \(row)&nbsp;</span></p>
        \(row)NORTHWIND HOSPITALITY INVESTMENTS</span></p>
        \(row)NORTHWIND RESTAURANT GROUP</span></p>
        \(row)&nbsp;</span></p>
        \(row)500 BROADWAY, 12TH FLOOR, NEW YORK CITY 10012<br>D&nbsp; 212.555.0147&nbsp;&nbsp; E&nbsp; \
        <a href="mailto:AFENWICK@NWRG.COM">AFENWICK@NWRG.COM</a><br>\
        <a href="https://protect.example.net/url?a=nwhi.fund">NWHI.FUND</a> • \
        <a href="https://protect.example.net/url?a=nwrg.com">NWRG.COM</a></span></p>
        """
        let cleaned = try trailingContactHTML(html)
        XCTAssertEqual(plainText(cleaned), "Love it!", cleaned)
    }

    // A bullet joins a name and a title only between two words. A line it opens or ends is a list
    // item, which as a title row went with a contact block below it and was the strong line that
    // let a block with no sign-off go (code review of PR 758).
    // Revert-check: the position test for "•" in SignatureSignOffPolicy.isStrongSupportLine.
    func testIsStrongSupportLine_bulletOpeningOrEndingTheLine_isNotATitle() {
        XCTAssertTrue(SignatureSignOffPolicy.isStrongSupportLine("AVERY FENWICK • PRINCIPAL"))
        for item in ["• Sales Update", "• Partner Meeting", "Sales Update •"] {
            XCTAssertFalse(SignatureSignOffPolicy.isStrongSupportLine(item), item)
        }
    }

    // Revert-check: the position test for "•" in SignatureSignOffPolicy.isStrongSupportLine (the
    // agenda's last item becomes the block's title row and goes with it).
    func testTrailingContactSignature_bulletedListItemAboveAContactBlock_isKept() throws {
        let html = """
        <p>Agenda:</p><p>• Budget Review</p><p>• Sales Update</p>
        <p>John Smith</p><p>555-555-1212</p><p>john@acme.com</p>
        """
        let text = plainText(try trailingContactHTML(html))
        XCTAssertTrue(text.contains("• Sales Update"), text)
    }

    // An address's label is never read from inside the address: with a period alone after it, the
    // "e." that opens an address's local part was taken for one. One further in is not ("john.e."),
    // because the words before it are no contact text (`removingSignatureLinkLabels`' stretch).
    // Revert-check: `\s*\.\s+` in place of `\s*[:.]\s*` in signatureLinkLabelPattern (the first two
    // addresses lose their "e.").
    func testRemovingSignatureLinkLabels_letterInsideAnAddress_isNoLabel() {
        for address in ["e.smith@example.test", "E.SMITH@EXAMPLE.TEST", "john.e.smith@example.test"] {
            XCTAssertEqual(EmailDOMQuoteRemover.removingSignatureLinkLabels(from: address), address)
        }
        XCTAssertEqual(
            EmailDOMQuoteRemover.removingSignatureLinkLabels(from: "D 212.555.0147 E. jane@example.test"),
            "D 212.555.0147 jane@example.test"
        )
        XCTAssertEqual(
            EmailDOMQuoteRemover.removingSignatureLinkLabels(from: "Please email jane@example.test"),
            "Please email jane@example.test"
        )
    }

    // Revert-check: isBareHostContactLine in place of URLPatterns.bareHostLine for
    // `bareHostContactLineCount` in truncateTrailingContactSignature (a row listing two domains
    // counts as a real contact row, and with the domain below it anchors a signature).
    func testTrailingContactSignature_rowsOfDomainsAlone_neverAnchorOne() throws {
        let html = """
        <p>Here are the domains to register.</p><p>Thanks,</p><p>Kevin</p>
        <p>kevinsbakery.com • kevinsbakery.co</p><p>kevinsbakery.shop</p>
        """
        XCTAssertEqual(plainText(try trailingContactHTML(html)), plainText(html))
    }

    /// An Apple Mail signature with no sign-off: a name in capitals, a city and state with no ZIP,
    /// an email address and a "Cell:" row (debug package 2026-12-21, names and numbers changed).
    private static func appleMailCityStateSignatureHTML(above reply: String, cityRow: String = "Sonoma, CA&nbsp;") -> String {
        """
        \(reply)<div><br id="lineBreakAtBeginningOfMessage"><div><span class="Apple-style-span">\
        <div style="overflow-wrap: break-word;"><div><br class="Apple-interchange-newline"><b>AVERY FENWICK</b></div>\
        <div style="font-weight: normal;">\(cityRow)</div>\
        <div style="font-weight: normal;"><a href="mailto:avery@example.net">avery@example.net</a></div>\
        <div style="font-weight: normal;">Cell: 707-555-0142</div><div style="font-weight: normal;"><br></div></div>\
        </span></div></div>
        """
    }

    // The city row stopped the scan, and the email address and phone below it were too few rows
    // to make a signature, so all four rows stayed.
    // Revert-check: EmailDOMQuoteRemover.isCityStateRowUnderSignatureRow in
    // truncateTrailingContactSignature's scan (the whole signature stays).
    func testTrailingContactSignature_cityAndStateWithNoZIPUnderTheName_isRemoved() throws {
        for cityRow in ["Sonoma, CA&nbsp;", "St. Louis, MO", "Winston-Salem, NC", "SONOMA, CA"] {
            let html = Self.appleMailCityStateSignatureHTML(
                above: "Funny, they made it look like the note came from me.<div><br></div><div>❤️</div>",
                cityRow: cityRow
            )
            let cleaned = try trailingContactHTML(html)
            XCTAssertEqual(plainText(cleaned), "Funny, they made it look like the note came from me.\n\n❤️", cityRow)
        }
    }

    // A city and state the author typed is no signature row: as an answer on a line of its own
    // above the signature, and as a code that is also a word on the line right above the name.
    // Either read as a row would go with the signature.
    // Revert-check: the capitals signatureCityStatePattern asks of the code and of each word of the
    // city (read caselessly, "Sure, ok" and "Back to Sonoma, CA" go). HONEST SCOPE: the answer and
    // "Sure, OK" are each held by both of EmailDOMQuoteRemover.isCityStateRowUnderSignatureRow's
    // neighbour tests, the name or title above and the contact row below (code review of PR 764), so
    // neither test alone is pinned here: with neither neighbour asked (and the blank-line branch's
    // city clause of 1a84499e8 back), each goes with the signature.
    func testTrailingContactSignature_cityAndStateTheAuthorTyped_stays() throws {
        let answer = Self.appleMailCityStateSignatureHTML(above: "We moved last spring.<div><br></div><div>Sonoma, CA</div>")
            .replacingOccurrences(of: "<div style=\"font-weight: normal;\">Sonoma, CA&nbsp;</div>", with: "")
        XCTAssertEqual(plainText(try trailingContactHTML(answer)), "We moved last spring.\n\nSonoma, CA")

        let word = """
        <div>Can you send the forms?</div><div>Sure, OK</div><div><b>AVERY FENWICK</b></div>\
        <div><a href="mailto:avery@example.net">avery@example.net</a></div><div>Cell: 707-555-0142</div>
        """
        XCTAssertEqual(plainText(try trailingContactHTML(word)), "Can you send the forms?\n\nSure, OK")

        for typed in ["Sure, ok", "Back to Sonoma, CA", "Sonoma, California"] {
            let html = Self.appleMailCityStateSignatureHTML(above: "<div>Done.</div>", cityRow: typed)
            XCTAssertEqual(plainText(try trailingContactHTML(html)), plainText(html), typed)
        }
    }

    // A title or company ending in a state's code under the name has the city row's shape. Read as
    // a city row it was no longer the signature's strong row, and a signature with no sign-off whose
    // only strong row it was stayed whole: in a table of two cells, and above email rows alone. Both
    // went before the city row was read (code review of PR 764).
    // Revert-check: the support-row refusal in EmailDOMQuoteRemover.isCityStateRowUnderSignatureRow
    // (every case keeps the signature whole).
    func testTrailingContactSignature_titleEndingInAStateCodeUnderTheName_isRemoved() throws {
        for title in ["Regional Director, CA", "Managing Partner, NY", "Rowe Law Group, PA"] {
            let table = """
            <div>Sounds good, see you then.</div><div><br></div>\
            <table><tr><td>Avery Fenwick<br>\(title)</td>\
            <td><a href="mailto:avery@example.net">avery@example.net</a><br>Cell: 707-555-0142</td></tr></table>
            """
            XCTAssertEqual(plainText(try trailingContactHTML(table)), "Sounds good, see you then.", "table: \(title)")

            let emailRows = """
            <div>Sounds good, see you then.</div><div><br></div><div>Avery Fenwick</div><div>\(title)</div>\
            <div><a href="mailto:avery@example.net">avery@example.net</a></div>\
            <div><a href="mailto:office@example.net">office@example.net</a></div>
            """
            XCTAssertEqual(plainText(try trailingContactHTML(emailRows)), "Sounds good, see you then.", "email rows: \(title)")
        }
    }

    private static let titledSignatureHTML = """
    <div>Avery Fenwick</div><div>Regional Director</div>\
    <div><a href="mailto:avery@example.net">avery@example.net</a></div><div>Cell: 707-555-0142</div>
    """

    private static let appleMailNameSignatureHTML = """
    <div><b>AVERY FENWICK</b></div>\
    <div><a href="mailto:avery@example.net">avery@example.net</a></div><div>Cell: 707-555-0142</div>
    """

    // A venue, a person or a phone number the author typed over a city, above the signature, has the
    // shape of a name or contact row over a city row. Read as the signature's city row, it let the
    // scan cross from the signature into the author's lines and take them, across a blank line or
    // with none (code review of PR 764). The typed lines stay; the signature below them may go.
    // Revert-check: the row-below test in EmailDOMQuoteRemover.isCityStateRowUnderSignatureRow (the
    // case with no blank line loses its lines), and with the rule of 1a84499e8 put back whole (any
    // name, title or contact row above, nothing asked below, and the blank-line branch's city clause)
    // every case loses them.
    func testTrailingContactSignature_cityTheAuthorTypedAboveTheSignature_staysWithTheLinesAboveIt() throws {
        let cases: [(typed: String, separator: String, signature: String)] = [
            ("<div>See you there tomorrow.</div><div>Blue Bottle Coffee</div><div>Oakland, CA</div>", "<div><br></div>", Self.titledSignatureHTML),
            ("<div>Blue Bottle Coffee</div><div>Oakland, CA</div>", "<div><br></div>", Self.titledSignatureHTML),
            ("<div>The contractor we used was great.</div><div>707-555-0100</div><div>Napa, CA</div>", "<div><br></div>",
             Self.appleMailNameSignatureHTML),
            ("<div>Please mail the check to my sister.</div><div>Jordan Fenwick</div><div>Sonoma, CA</div>", "<div><br></div>",
             Self.titledSignatureHTML),
            ("<div>See you there tomorrow.</div><div>Blue Bottle Coffee</div><div>Oakland, CA</div>", "", Self.titledSignatureHTML),
        ]
        for (typed, separator, signature) in cases {
            let cleaned = plainText(try trailingContactHTML(typed + separator + signature))
            XCTAssertTrue(cleaned.hasPrefix(plainText(typed)), "\(typed) | \(separator): \(cleaned)")
        }
    }

    // A person whose credential is also a state's code ("Robert Lee, MD") under another person's phone,
    // in a list of two the author typed, has the shape of a city row under a contact row. Read as one,
    // it joined the two records into one signature: the first person's phone and the second person's
    // name went with the second person's rows (code review of PR 764). Neither person's name goes now.
    // Revert-check: the row-above test in EmailDOMQuoteRemover.isCityStateRowUnderSignatureRow taking
    // a name or title alone (with a contact row above taken too, the third list loses Jane's specialty
    // and phone and Robert's whole record). HONEST SCOPE: in the first two, Robert's title sits under
    // his name, so the row-below test refuses the row as well, and neither test alone is pinned there.
    func testTrailingContactSignature_personWithAStateCodeCredentialInAList_isNoCityRow() throws {
        let list = """
        <div>Both are taking new patients.</div><div>Jane Smith, MD</div><div>(217) 555-0100</div>\
        <div>Robert Lee, MD</div><div>Director of Pediatrics</div>\
        <div><a href="mailto:robert@example.org">robert@example.org</a></div>
        """
        XCTAssertEqual(plainText(try trailingContactHTML(list)), plainText(list))

        let withOffice = list + "<div>Office: 217-555-0199</div>"
        let cleaned = plainText(try trailingContactHTML(withOffice))
        XCTAssertTrue(
            cleaned.hasPrefix(plainText("<div>Both are taking new patients.</div><div>Jane Smith, MD</div><div>(217) 555-0100</div><div>Robert Lee, MD</div>")),
            cleaned
        )

        let nameOverEmail = """
        <div>Both are taking new patients.</div><div>Jane Smith, MD</div><div>Pediatrician</div><div>(217) 555-0100</div>\
        <div>Robert Lee, MD</div><div><a href="mailto:robert@example.org">robert@example.org</a></div>\
        <div>Office: 217-555-0199</div>
        """
        XCTAssertEqual(plainText(try trailingContactHTML(nameOverEmail)), plainText(nameOverEmail))
    }

    // The second person's name under the first person's title, not phone, passes both neighbour
    // tests: a title above it and its own email row below. Read as a city row it let the scan run
    // into the first record, and the bubble lost the first person's title and the second person's
    // whole record. A city of one word before such a code is still a city ("Bethesda, MD" under
    // the name of an Apple Mail signature goes with it).
    // Revert-check: readsAsNameWithCredential in EmailDOMQuoteRemover.isCityStateRowUnderSignatureRow
    // (both lists lose those rows), and its two-word floor (the Bethesda signature stays whole).
    func testTrailingContactSignature_personWithACredentialUnderTheTitleBeforeIt_isNoCityRow() throws {
        for (credentialed, title) in [("Robert Lee, MD", "Pediatric Cardiology"), ("Ann Park, PA", "Pediatrics")] {
            let html = """
            <div>Both are taking new patients.</div><div>Jane Smith, MD</div><div>\(title)</div>\
            <div>\(credentialed)</div><div><a href="mailto:office@clinic.example">office@clinic.example</a></div>\
            <div>Office: 217-555-0199</div>
            """
            XCTAssertEqual(plainText(try trailingContactHTML(html)), plainText(html), credentialed)
        }

        let bethesda = Self.appleMailCityStateSignatureHTML(above: "<div>Done.</div>", cityRow: "Bethesda, MD")
        XCTAssertEqual(plainText(try trailingContactHTML(bethesda)), "Done.")
    }

    /// An Outlook reply signed "Best regards," and "Dana", then the club's signature in a `<div>` of
    /// its own: a notice, the club's name over its address and phone, its email address and its site
    /// (debug package 2026-12-20, names and numbers changed). `inSignatureBlock: false` writes the
    /// signature's paragraphs straight after the sign-off's, with no `<div>` of their own.
    private static func clubSignatureReplyHTML(
        notice: String = #"<b><span style="color:red">Promotion: Tuesday through Thursday, starting 8pm court rental is 25% Off.</span></b>"#,
        inSignatureBlock: Bool = true,
        websiteRowEnd: String = ""
    ) -> String {
        let signature = """
        <p class="MsoNormal">\(notice)</p>
        <p class="MsoNormal">&nbsp;</p>
        <p class="MsoNormal">The Harbor Club of Springfield<br>12 Elm&nbsp;Street<br>Springfield, IL 62701<br>217.555.0100 ext. 210</p>
        <p class="MsoNormal"><a href="mailto:Courts@example.org">Courts@example.org</a></p>
        <p class="MsoNormal"><a href="http://www.example.org/">www.Example.org</a>\(websiteRowEnd)</p>
        """
        return """
        <div class="WordSection1">
        <p class="MsoNormal">Dear Mr. Lee,</p>
        <p class="MsoNormal">&nbsp;</p>
        <p class="MsoNormal">Thanks for letting us know.</p>
        <p class="MsoNormal">&nbsp;</p>
        <p class="MsoNormal">Best regards,</p>
        <p class="MsoNormal">Dana</p>
        <p class="MsoNormal">&nbsp;</p>
        \(inSignatureBlock ? "<div>\n\(signature)\n</div>" : signature)
        </div>
        """
    }

    private static let clubReplyAboveTheSignature = "Dear Mr. Lee,\n\nThanks for letting us know.\n\nBest regards,\nDana"

    // The club's name is no name or title and the notice no row of any kind, so the scan stopped at
    // the club's name, short of the sign-off, and the contact rows alone made no signature.
    // Revert-check: takesBannerLine in EmailDOMQuoteRemover.truncateTrailingContactSignature and
    // readsAsOrganizationName in isSignatureBannerLine (each case keeps every row); the emphasized
    // notice in isSignatureBannerLine (the first and third keep every row).
    func testTrailingContactSignature_clubNameAndNoticeBetweenTheNameAndTheContactRows_areRemoved() throws {
        for notice in [
            #"<b><span style="color:red">Promotion: Tuesday through Thursday, starting 8pm court rental is 25% Off.</span></b>"#,
            "",
            "<i>Members save 25% on courts after 8pm.</i>",
        ] {
            let cleaned = try trailingContactHTML(Self.clubSignatureReplyHTML(notice: notice))
            XCTAssertEqual(plainText(cleaned), Self.clubReplyAboveTheSignature, notice)
        }
    }

    // A line the author typed between the name and the contact rows is no banner, so the scan ends
    // there, short of the sign-off, and nothing goes: a bold note in the first person and a plain
    // one inside the signature's block, and a bold note in another language among the reply's own
    // paragraphs, where no block of the signature's holds it apart from the sign-off.
    // Revert-check: isInTheAuthorsVoice in EmailDOMQuoteRemover.isSignatureBannerLine (the first
    // goes), the emphasis test there (the second goes), and sharesContainerWithout in
    // truncateTrailingContactSignature (the third goes).
    func testTrailingContactSignature_linesTheAuthorTypedBetweenTheNameAndTheContactRows_stay() throws {
        for (notice, inSignatureBlock) in [
            ("<b>I’m away until January 5; the front desk can rebook your lesson.</b>", true),
            ("Courts are closed on Friday.", true),
            ("<b>Je serai absente jusqu’au 5 janvier.</b>", false),
        ] {
            let html = Self.clubSignatureReplyHTML(notice: notice, inSignatureBlock: inSignatureBlock)
            XCTAssertEqual(plainText(try trailingContactHTML(html)), plainText(html), notice)
        }
    }

    // The club's name is a banner line, which widens the range up to the sign-off. That range held
    // what the scan never took before banner lines were read: the club's crest on a paragraph of its
    // own over or under the club's name (no wordmark, so it vetoed the removal), or the sender's own
    // record over the club's (`hasRepeatedContactRecords`). The wider range was refused and the whole
    // signature stayed, where the rows below the club's name went before (code review of PR 764).
    // They go again, and the club's name and crest stay as they did.
    // Revert-check: the fallback to the rows below the banner lines (`dropBannerLines`, then
    // `removeSignature` again) in EmailDOMQuoteRemover.truncateTrailingContactSignature (every case
    // keeps the whole signature).
    func testTrailingContactSignature_clubSignatureWhoseBannerRangeIsRefused_losesTheRowsBelowTheClubsName() throws {
        let paragraph = { (text: String) in "<p class=\"MsoNormal\">\(text)</p>" }
        let reply = ["Thanks for letting us know.", "&nbsp;", "Best regards,", "Dana", "&nbsp;"].map(paragraph).joined()
        let crest = paragraph(#"<img width="120" height="80" src="cid:crest@example.org">"#)
        let club = paragraph("The Harbor Club of Springfield")
        let clubRows = ["Membership Director", "217.555.0100 ext. 210", #"<a href="mailto:dana@example.org">dana@example.org</a>"#]
            .map(paragraph).joined()
        let rows = paragraph("Dana Lee") + clubRows
        let document = { (above: String, signature: String) in "<div class=\"WordSection1\">\(above)<div>\(signature)</div></div>" }

        for (name, above, kept, removed) in [
            ("crest over the club's name", reply, crest + club, rows),
            ("crest under the club's name", reply, club + crest, rows),
        ] {
            let cleaned = try trailingContactHTML(document(above, kept + removed))
            XCTAssertEqual(plainText(cleaned), plainText(document(above, kept)), name)
            XCTAssertTrue(cleaned.contains("cid:crest@example.org"), name)
        }

        let ownRecord = ["Thanks for letting us know.", "&nbsp;", "Best regards,", "Dana Lee", "Cell: 217-555-0101", "&nbsp;"]
            .map(paragraph).joined()
        let cleaned = try trailingContactHTML(document(ownRecord, club + clubRows))
        XCTAssertEqual(plainText(cleaned), plainText(document(ownRecord, club)), "the sender's own record over the club's")
    }

    private static let clubCrest = #"<img border="0" width="111" height="72" style="width:1.1562in;height:.75in" src="cid:image001.png@01DD9A20.5B7C3D10">"#

    // Outlook set the club's crest after a line break in the paragraph of the club's site, so the
    // signature's last row shared its element with an image no rule explained, and that image kept
    // the whole signature, crest and all.
    // Revert-check: allowingLogosOnTheirOwnLine in EmailDOMQuoteRemover.removeSignatureLines (every
    // row and the crest stay).
    func testTrailingContactSignature_logoClosingTheLastRowsParagraph_goesWithIt() throws {
        let cleaned = try trailingContactHTML(Self.clubSignatureReplyHTML(websiteRowEnd: "<br>\(Self.clubCrest)"))
        XCTAssertEqual(plainText(cleaned), Self.clubReplyAboveTheSignature, cleaned)
        XCTAssertFalse(cleaned.contains("cid:"), cleaned)
    }

    // An image there that no logo explains keeps the signature, and itself: one declared at a
    // photo's size, one linking to a page, one on the line of the site's text, and the crest below
    // a signature with no sign-off and no title.
    // Revert-check: the size bounds in EmailDOMQuoteRemover.isSignatureLogo (the photo goes), the
    // page-link test in containsSignatureTailMedia's logo branch (the linked crest goes), the
    // own-line test there (the crest beside the site goes), and hasStrongSignatureSignal passed to
    // removeSignatureLines (the last crest goes).
    func testTrailingContactSignature_imageNoLogoExplainsInTheLastRow_keepsTheSignature() throws {
        let photo = Self.clubCrest.replacingOccurrences(of: #"width="111" height="72""#, with: #"width="640" height="427""#)
        for websiteRowEnd in [
            "<br>\(photo)",
            #"<br><a href="https://www.example.org/book?court=2">\#(Self.clubCrest)</a>"#,
            " \(Self.clubCrest)",
        ] {
            let html = Self.clubSignatureReplyHTML(websiteRowEnd: websiteRowEnd)
            let cleaned = try trailingContactHTML(html)
            XCTAssertEqual(plainText(cleaned), plainText(html), websiteRowEnd)
            XCTAssertTrue(cleaned.contains("cid:"), websiteRowEnd)
        }

        let weak = Self.appleMailCityStateSignatureHTML(above: "<div>Done.</div>")
            .replacingOccurrences(of: "Cell: 707-555-0142</div>", with: "Cell: 707-555-0142<br>\(Self.clubCrest)</div>")
        let cleaned = try trailingContactHTML(weak)
        XCTAssertEqual(plainText(cleaned), plainText(weak))
        XCTAssertTrue(cleaned.contains("cid:"))
    }

    // Revert-check: the lowercase multi-word tail guard in isLikelyCombinedSignOffAndNameLine. "Best of
    // luck," is a closing sentence, not "Best" plus a person called "of luck"; without a recognised
    // closing the whole wrapper goes, instead of keeping the closing and dropping the name. Caseless
    // scripts and a lone lowercase name carry no such signal and stay preserved.
    func testRemoveQuotes_signatureMode_combinedSignOffRequiresCapitalizedName() {
        let html = """
        <p>Body.</p>
        <div class="gmail_signature">Best of luck,<br>Avery Fenwick<br>415-555-1212</div>
        """
        XCTAssertEqual(plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)), "Body.")

        for kept in ["Regards, 田中", "cheers, kevin"] {
            let wrapper = "<p>Body.</p><div class=\"gmail_signature\">\(kept)<br>Partner<br>415-555-1212</div>"
            XCTAssertEqual(plainText(EmailDOMQuoteRemover.removeQuotes(from: wrapper, mode: .quotedAndSignatures)), "Body.\n\n\(kept)", kept)
        }

        let combined = """
        <p>Body.</p>
        <div class="gmail_signature">Thanks so much, Avery Fenwick<br>Partner<br>415-555-1212</div>
        """
        XCTAssertEqual(
            plainText(EmailDOMQuoteRemover.removeQuotes(from: combined, mode: .quotedAndSignatures)),
            "Body.\n\nThanks so much, Avery Fenwick"
        )
    }

    // Revert-check: SignatureSignOffPolicy.isAuthoredLeadInLine replaces the keyword-only intro
    // check; a colon lead-in with no contact keyword and a strong title below it was removed before.
    func testTrailingContactSignature_colonLeadInPreservesReferralCard() throws {
        let html = """
        <div>You can reach the plumber here:</div><div>Jane Doe</div><div>Account Manager</div><div>Acme Plumbing</div>
        <div><a href="mailto:jane@acmeplumbing.test">jane@acmeplumbing.test</a></div><div>404-555-0142</div>
        """
        XCTAssertEqual(plainText(try trailingContactHTML(html)), plainText(html))
        let keyworded = html.replacingOccurrences(of: "You can reach the plumber here:", with: "Here are the reviewer contacts:")
        XCTAssertEqual(plainText(try trailingContactHTML(keyworded)), plainText(keyworded))
    }

    // Revert-check: the bareHostContactLineCount guard in truncateTrailingContactSignature. Extensions
    // that double as country codes ("Logo.ai", "main.tf") match bareHostLine, so a bare host may
    // corroborate a block that has a real contact row but never anchor one by itself.
    func testTrailingContactSignature_fileListAfterSignOffIsNotAContactBlock() throws {
        let files = "<div>Attached are the two files.</div><div>Best,</div><div>Jane</div><div><br></div><div>Brand.ai</div><div>Logo.ai</div><div>Main.tf</div>"
        XCTAssertEqual(plainText(try trailingContactHTML(files)), plainText(files))

        let anchored = "<div>Attached are the two files.</div><div>Best,</div><div>Jane Doe</div>" +
            "<div><a href=\"mailto:jane@brand.ai\">jane@brand.ai</a></div><div>Brand.ai</div>"
        XCTAssertEqual(plainText(try trailingContactHTML(anchored)), "Attached are the two files.\n\nBest,\nJane Doe")
    }

    // Revert-check: truncateTrailingContactSignature only hoists signatureStart onto the
    // sign-off when the following name is actually re-emitted.
    func testTrailingContactSignature_unpairedGratitudeClosingStays() throws {
        let pipe = """
        <div>Hi Bob,</div><div>Thank you so much!</div><div>Jane Doe | Director of Sales</div>\
        <div>Acme Inc.</div><div>415-555-1234</div><div><a href="mailto:jane@acme.com">jane@acme.com</a></div>
        """
        XCTAssertEqual(plainText(try trailingContactHTML(pipe)), "Hi Bob,\n\nThank you so much!")

        let gratitudeOnly = """
        <div>Thank you so much!</div><div>Jane Doe | Director of Sales</div>\
        <div>Acme Inc.</div><div>415-555-1234</div><div><a href="mailto:jane@acme.com">jane@acme.com</a></div>
        """
        XCTAssertEqual(plainText(try trailingContactHTML(gratitudeOnly)), "Thank you so much!")

        let companyFirst = """
        <div>Received, I will process the payment today.</div><div>Thank you very much.</div>\
        <div>Acme Plumbing LLC</div><div>555-123-4567</div>\
        <div><a href="mailto:info@acmeplumbing.com">info@acmeplumbing.com</a></div>
        """
        XCTAssertEqual(
            plainText(try trailingContactHTML(companyFirst)),
            "Received, I will process the payment today.\n\nThank you very much."
        )

        let sharedBlock = """
        <div>Hi Bob,</div><div>Thank you so much!<br>Jane Doe | Director of Sales<br>Acme Inc.\
        <br>415-555-1234<br><a href="mailto:jane@acme.com">jane@acme.com</a></div>
        """
        XCTAssertEqual(plainText(try trailingContactHTML(sharedBlock)), "Hi Bob,\n\nThank you so much!")
    }

    // Revert-check: "div.gmail_signature_prefix" ordered before "div.gmail_signature" in
    // signatureWrapperSelectors, so the wrapper's previous visible line is the sign-off, not "--".
    func testRemoveQuotes_signatureMode_gmailPrefixDoesNotHideOutsideSignOffFromNamePreservation() {
        let html = "<div>Sounds good.</div><div>Thanks,</div><div class=\"gmail_signature_prefix\">-- </div>" +
            "<div class=\"gmail_signature\"><div>Jane Doe</div><div>CEO</div><div><a href=\"mailto:jane@example.test\">jane@example.test</a></div></div>"
        XCTAssertEqual(plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)), "Sounds good.\n\nThanks,\n\nJane Doe")
    }

    // MARK: - Qualified mobile labels and short-dial numbers

    // Revert-check: EmailDOMQuoteRemover.signaturePhoneLabelQualifierPattern (the code-qualified
    // rows) and signatureShortDialPattern (the MVPN rows). Making the qualifier case-insensitive
    // fails "Jane Mobile:": a name ahead of a label still goes through the leading-segment rules.
    // HONEST SCOPE for the other prose rows: they pass at HEAD and pin what the two rules must
    // not claim.
    func testIsContactSignatureLine_qualifiedMobileLabelsAndMVPNShortNumbers_separateContactRowsFromProse() {
        let signatureLines = [
            "TWM Mobile: 0912555018",
            "CQ Mobile: 13800555018",
            "US Cell: 415-555-1212",
            "HQ Office: 650-555-1213 | Fax: 650-555-1214",
            "Tel: 415-555-1212 HK Mobile: 9123 4567",
            "MVPN 655018",
            "MVPN: 6688",
            "Tel: 415-555-1212 | MVPN 6688"
        ]
        let proseLines = [
            "Jane Mobile: 415-555-1212",
            "Call the US Office: 415-555-1212",
            "Please dial MVPN 655018 to reach the lab.",
            "MVPN 12",
            "VPN 655018",
            "MVPN 655018 after lunch"
        ]

        for line in signatureLines {
            XCTAssertTrue(EmailDOMQuoteRemover.isContactSignatureLine(line), "Expected signature line: \(line)")
            XCTAssertTrue(EmailDOMQuoteRemover.isTrailingSignatureContactLine(line), "Expected trailing contact: \(line)")
        }
        for line in proseLines {
            XCTAssertFalse(EmailDOMQuoteRemover.isContactSignatureLine(line), "Expected prose line: \(line)")
        }
    }

    // Revert-check: EmailDOMQuoteRemover.isSignaturePhoneLine trying the line as written before
    // dropping codes. Dropping first takes the all-caps surname as a code and leaves a one-word
    // name, so these rows, contact lines before the qualifier existed, stop the upward scan.
    func testIsContactSignatureLine_allCapsSurnameAheadOfLabel_staysContactLine() {
        let lines = [
            "Lin CHEN Mobile: 0912555018",
            "Kim LEE Mobile: 010-1234-5678",
            "Jane DOE Cell: 415-555-1212",
            "Pat O'NEIL Mobile: 415-555-1212"
        ]

        for line in lines {
            XCTAssertTrue(EmailDOMQuoteRemover.isContactSignatureLine(line), "Expected signature line: \(line)")
            XCTAssertTrue(EmailDOMQuoteRemover.isTrailingSignatureContactLine(line), "Expected trailing contact: \(line)")
        }
    }

    // Revert-check: the shouted-word exclusion in EmailDOMQuoteRemover.signaturePhoneLabelQualifierPattern.
    // Without it each word is dropped as a code and the bare labeled phone is a contact row.
    // HONEST SCOPE for the two-letter codes: they pass with or without the exclusion and pin that
    // a state or country code spelled like a word stays a code.
    func testIsContactSignatureLine_shoutedWordAheadOfLabel_staysProse() {
        let proseLines = [
            "ASAP Phone: 415-555-1212",
            "CALL Mobile: 415-555-1212",
            "TEXT Cell: 415-555-1212",
            "FYI Office: 415-555-1212"
        ]
        let codeLines = ["OR Office: 503-555-1212", "MY Mobile: 012-345 6789"]

        for line in proseLines {
            XCTAssertFalse(EmailDOMQuoteRemover.isContactSignatureLine(line), "Expected prose line: \(line)")
        }
        for line in codeLines {
            XCTAssertTrue(EmailDOMQuoteRemover.isContactSignatureLine(line), "Expected signature line: \(line)")
            XCTAssertTrue(EmailDOMQuoteRemover.isTrailingSignatureContactLine(line), "Expected trailing contact: \(line)")
        }
    }

    // Revert-check: the mvpn alternative in EmailDOMQuoteRemover.isSignaturePhoneSegmentSequence's
    // separator pattern. Without it the short number stays in the phone's suffix and rejects the row.
    // HONEST SCOPE for the prose rows: they pass with or without the split and pin that splitting
    // before "MVPN <digits>" does not turn the prose around it into a contact row.
    func testIsContactSignatureLine_mvpnNumberAfterPhoneOnOneRow_isContactLine() {
        let signatureLines = ["Tel: +886-3-555-0123 Ext. 15000 MVPN 6688", "Mobile: 0912555018 MVPN 655018"]
        let proseLines = ["Call 415-555-1212 or MVPN 6688 today", "Lin Chen MVPN 655018"]

        for line in signatureLines {
            XCTAssertTrue(EmailDOMQuoteRemover.isContactSignatureLine(line), "Expected signature line: \(line)")
            XCTAssertTrue(EmailDOMQuoteRemover.isTrailingSignatureContactLine(line), "Expected trailing contact: \(line)")
        }
        for line in proseLines {
            XCTAssertFalse(EmailDOMQuoteRemover.isContactSignatureLine(line), "Expected prose line: \(line)")
        }
    }

    // Revert-check: signaturePhoneLabelQualifierPattern or signatureShortDialPattern (without
    // either, the upward scan stops at that row before the name and closing, so nothing is
    // removed) and SignaturePatterns.signOffPhrases "thanks and best regards" (without it the
    // scan stops at the closing as a body line and the name is removed with the signature).
    func testTrailingContactSignature_qualifiedMobileAndMVPNRows_joinContactBlockKeepingSignOffAndName() throws {
        let html = """
        <p>Thank you for your support!</p><p>Thanks and Best Regards,</p><p>Lin Chen</p>\
        <p>Example Computer Inc.</p><p>Tel:+886-3-555-0123 Ext. 15000</p><p>TWM Mobile: 0912555018</p>\
        <p>CQ Mobile: 13800555018</p><p>MVPN 655018</p>\
        <p>Email: <a href="mailto:lin.chen@example.test">lin.chen@example.test</a></p>
        """
        XCTAssertEqual(
            plainText(try trailingContactHTML(html)),
            "Thank you for your support!\n\nThanks and Best Regards,\nLin Chen"
        )
        XCTAssertEqual(
            plainText(EmailDOMQuoteRemover.removeQuotes(from: try QualifiedMobileSignatureFixture.html(), mode: .quotedAndSignatures)),
            "Hi team,\n\nCould you please let us know your available time on November 6, or suggest another suitable time?" +
                "\n\nThank you for your support!\n\nThanks and Best Regards,\nLin Chen"
        )
    }

    // MARK: - Vendor signature table with pronouns and a middle initial

    /// The shape of a law firm's generated signature (observed in a debug package,
    /// 2026-12-08): the author's "Thank you" in Word's section div, then a table whose
    /// rows are the firm, the name with a middle initial and pronouns, the title, a phone,
    /// a mailto link, a street address, a city line and the site.
    private static func firmSignatureTableHTML(signOff: String) -> String {
        """
        <html><body>
        <div class="WordSection1">
        <p class="MsoNormal"><span>Dear Kevin,<o:p></o:p></span></p>
        <p class="MsoNormal"><span>Attached you will find your monthly statement.<o:p></o:p></span></p>
        <p class="MsoNormal"><span>Please let us know if you have any questions.<o:p></o:p></span></p>
        <p class="MsoNormal"><span><o:p>&nbsp;</o:p></span></p>
        \(signOff)
        <p class="MsoNormal"><span><o:p>&nbsp;</o:p></span></p>
        </div>
        <table class="ImprintUniqueIDTable"><tbody><tr><td>
        <table class="ImprintUniqueIDTable"><tbody>
        <tr><td><font color="#005f97" size="3" face="Arial"><br>Fenwick<span></span></font></td></tr>
        <tr><td><span><strong><span><strong>Avery
         R. Fenwick<span></span></strong> </span></strong><span><span>she/her/hers<span></span></span><br>
        </span><span>Legal Assistant</span></span></td></tr>
        <tr><td><span><strong><span>T
        </span></strong><span>(415) 555-0148<br><strong></strong></span></span></td></tr>
        <tr><td><a href="mailto:afenwick@example.test">afenwick@example.test</a></td></tr>
        <tr><td>
        500 Capitol Mall, Suite 1900<br>
        Sacramento, CA 95814-4762<br>
        </td></tr>
        <tr><td valign="top"><a href="http://www.example.test">www.example.test</a>
        <span></span></td></tr>
        </tbody></table>
        </td></tr>
        <tr><td><p><font size="2" face="Verdana"></font>&nbsp;</p></td></tr>
        </tbody></table>
        <p>&nbsp;</p>
        </body></html>
        """
    }

    func testTrailingContactSignature_firmTableWithPronounsAndInitial_isRemovedBelowSignOff() {
        // Revert-check: SignatureSignOffPolicy.nameWithoutTrailingPronouns and
        // nameWithoutInitialPeriods. Without either, the name row stops the upward scan
        // short of "Thank you"; with several cells and no strong signal the block reads
        // as a contact table and the whole signature stayed in the bubble.
        let html = Self.firmSignatureTableHTML(
            signOff: #"<p class="MsoNormal"><span>Thank you<o:p></o:p></span></p>"#
        )
        let cleaned = plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures))
        XCTAssertTrue(cleaned.contains("Please let us know if you have any questions."), cleaned)
        XCTAssertTrue(cleaned.contains("Thank you"), cleaned)
        for signatureText in ["Avery", "she/her/hers", "Legal Assistant", "555-0148", "afenwick@example.test",
                              "Capitol Mall", "Sacramento", "www.example.test"] {
            XCTAssertFalse(cleaned.contains(signatureText), "\(signatureText) left in: \(cleaned)")
        }
    }

    func testTrailingContactSignature_firmTableWithoutSignOff_isRemovedOnItsTitle() {
        // Revert-check: "assistant" as a title in SignaturePatterns.additionalSupportTitle.
        // With no sign-off above the table, "Legal Assistant" is the block's only strong
        // signal; read as a name it made three name-like rows and the table was kept.
        let cleaned = plainText(EmailDOMQuoteRemover.removeQuotes(
            from: Self.firmSignatureTableHTML(signOff: ""), mode: .quotedAndSignatures
        ))
        XCTAssertTrue(cleaned.contains("Please let us know if you have any questions."), cleaned)
        for signatureText in ["Avery", "Legal Assistant", "555-0148", "afenwick@example.test", "Sacramento"] {
            XCTAssertFalse(cleaned.contains(signatureText), "\(signatureText) left in: \(cleaned)")
        }
    }

    func testIsSignatureSupportLine_nameWithPronounsAndInitials_readsAsName() {
        // Revert-check: SignatureSignOffPolicy.nameLineForNameTest (its pronoun and
        // initial-period steps, nameWithoutTrailingPronouns / nameWithoutInitialPeriods).
        for name in ["Avery R. Fenwick she/her/hers", "Avery Fenwick (they/them)", "J. Smith (he/him)",
                     "Jo Lee he/him/his"] {
            XCTAssertTrue(EmailDOMQuoteRemover.isSignatureSupportLine(name), name)
        }
        // A pronoun pair that opens with an object pronoun is a sentence's, a period that
        // ends the line is a sentence's, and a lowercase word still disqualifies a name.
        // An initial's period is a name's only on a line that also carries pronouns, so a
        // short authored answer above a contact block keeps stopping the upward scan.
        for prose in ["Ask her/him", "Call Plan A.", "Avery fenwick she/her", "Thanks so much she/her",
                      "Option B. Approved", "See Exhibit A. Thanks"] {
            XCTAssertFalse(EmailDOMQuoteRemover.isSignatureSupportLine(prose), prose)
        }
        XCTAssertTrue(SignatureSignOffPolicy.isStrongSupportLine("Legal Assistant"))
        XCTAssertTrue(SignatureSignOffPolicy.isStrongSupportLine("Paralegal"))
        XCTAssertFalse(SignatureSignOffPolicy.isStrongSupportLine("Please email my assistant"))
    }

    // MARK: - Outlook table signature with a wordmark and a phone row ending in the site

    /// The shape of a contractor's Outlook signature (observed in a debug package,
    /// 2026-12-08): no sign-off, then one-cell nested tables for the name and title, an
    /// unlinked 240 × 50 `cid:` wordmark, the street address and a phone row that ends in
    /// the company's site, then Outlook's quoted header.
    private static func wordmarkSignatureHTML(logo: String) -> String {
        """
        <html><body><div class="WordSection1">
        <p class="MsoNormal">Hi Ally,<o:p></o:p></p>
        <p class="MsoNormal"><o:p>&nbsp;</o:p></p>
        <p class="MsoNormal">I followed up with Walter and they have a good plan to push through this week.<o:p></o:p></p>
        <p class="MsoNormal"><o:p>&nbsp;</o:p></p>
        <div><table class="MsoNormalTable"><tbody>
        <tr><td><p class="MsoNormal"><span><br></span><span>&nbsp;<o:p></o:p></span></p></td></tr>
        <tr><td><table class="MsoNormalTable"><tbody><tr><td><p class="MsoNormal">\
        <span>JORDAN EXAMPLE,&nbsp;</span><span>PROJECT MANAGER</span><span><o:p></o:p></span></p></td></tr></tbody></table></td></tr>
        <tr><td><p class="MsoNormal"><span>&nbsp; &nbsp;<o:p></o:p></span></p></td></tr>
        <tr><td><table class="MsoNormalTable"><tbody><tr><td><p class="MsoNormal"><span>\(logo)<o:p></o:p></span></p></td></tr></tbody></table></td></tr>
        <tr><td><p class="MsoNormal"><span>&nbsp;<o:p></o:p></span></p></td></tr>
        <tr><td><table class="MsoNormalTable"><tbody><tr><td><p class="MsoNormal">\
        <span>12-34 56 ST, LONG ISLAND CITY NY 11101<o:p></o:p></span></p></td></tr></tbody></table></td></tr>
        <tr><td><table class="MsoNormalTable"><tbody><tr><td><p class="MsoNormal">\
        <span><a href="tel:+17185550100"><span>o: 718 555-0100</span></a></span><span>
        </span><span>x692&nbsp;&nbsp;c: 551 555-0199&nbsp;&nbsp;&nbsp;</span><span><a href="https://example.com/"><span>EXAMPLE.COM</span></a></span>\
        <span><o:p></o:p></span></p></td></tr></tbody></table></td></tr>
        </tbody></table>
        <p class="MsoNormal"><span><o:p>&nbsp;</o:p></span></p></div>
        <p class="MsoNormal"><span><o:p>&nbsp;</o:p></span></p>
        <div><div style="border:none;border-top:solid #E1E1E1 1.0pt;padding:3.0pt 0in 0in 0in">
        <p class="MsoNormal"><b>From:</b> Ally Example &lt;ally@example.test&gt;<br><b>Sent:</b> Tuesday, December 8, 2026 2:45 PM<br>\
        <b>To:</b> Jordan Example &lt;jordan@example.test&gt;<br><b>Subject:</b> Re: Punchlist</p></div></div>
        <p class="MsoNormal">Earlier message.</p>
        </div></body></html>
        """
    }

    private static let signatureWordmark =
        #"<img width="240" height="50" style="width:2.5in;height:.5208in" src="cid:image001.png@01DD8727.63FA1130" alt="example">"#

    func testTrailingContactSignature_wordmarkBetweenRowsAndHostEndingPhoneRow_isRemoved() {
        // Revert-check: the host-stripping branch of isSignaturePhoneLine (the last row stops
        // being a contact row and nothing is removed) and the allowingWordmarks argument in
        // removeSignatureLines (the logo between the rows vetoes the removal).
        let cleaned = plainText(EmailDOMQuoteRemover.removeQuotes(
            from: Self.wordmarkSignatureHTML(logo: Self.signatureWordmark), mode: .quotedAndSignatures
        ))
        XCTAssertTrue(cleaned.contains("I followed up with Walter and they have a good plan to push through this week."), cleaned)
        for signatureText in ["JORDAN EXAMPLE", "PROJECT MANAGER", "LONG ISLAND CITY", "555-0100", "555-0199",
                              "EXAMPLE.COM", "Earlier message."] {
            XCTAssertFalse(cleaned.contains(signatureText), "\(signatureText) left in: \(cleaned)")
        }
    }

    func testTrailingContactSignature_photoBetweenRows_keepsSignatureAndPhoto() throws {
        // HONEST SCOPE: passes at HEAD for the photo itself; it pins that the wordmark
        // allowance is a shape rule, not a pass for any image between a signature's rows.
        let photo = #"<img width="600" height="400" src="cid:site-photo" alt="Window">"#
        let cleaned = try XCTUnwrap(EmailDOMQuoteRemover.removeQuotes(
            from: Self.wordmarkSignatureHTML(logo: photo), mode: .quotedAndSignatures
        ))
        XCTAssertTrue(cleaned.contains("cid:site-photo"), cleaned)
        XCTAssertTrue(plainText(cleaned).contains("LONG ISLAND CITY"), cleaned)
    }

    func testIsSignatureWordmark_shapeRule_acceptsOnlyShortWideDeclaredImages() throws {
        // Revert-check: the height, width and aspect thresholds in
        // EmailDOMQuoteRemover.isSignatureWordmark.
        let document = try SwiftSoup.parse("""
        <img id="wordmark" width="240" height="50">
        <img id="styled" style="width: 180px; height: 40px">
        <img id="tooTall" width="320" height="80">
        <img id="tooWide" width="400" height="50">
        <img id="square" width="50" height="50">
        <img id="widthOnly" width="240">
        """)
        func wordmark(_ id: String) throws -> Bool {
            EmailDOMQuoteRemover.isSignatureWordmark(try XCTUnwrap(document.getElementById(id)))
        }
        XCTAssertTrue(try wordmark("wordmark"))
        XCTAssertTrue(try wordmark("styled"))
        for id in ["tooTall", "tooWide", "square", "widthOnly"] {
            XCTAssertFalse(try wordmark(id), id)
        }
    }

    func testIsContactSignatureLine_phoneRowEndingInSite_isContactRow() {
        // Revert-check: the host-stripping branch of isSignaturePhoneLine.
        XCTAssertTrue(EmailDOMQuoteRemover.isContactSignatureLine("o: 718 555-0100 x692 c: 551 555-0199 EXAMPLE.COM"))
        XCTAssertTrue(EmailDOMQuoteRemover.isTrailingSignatureContactLine("o: 718 555-0100 x692 c: 551 555-0199 EXAMPLE.COM"))
        // The rest must be a phone row by itself, and the site must be a whole allowlisted host.
        XCTAssertFalse(EmailDOMQuoteRemover.isContactSignatureLine("Our new site is example.com"))
        XCTAssertFalse(EmailDOMQuoteRemover.isContactSignatureLine("o: 718 555-0100 report.docx"))
    }

    // MARK: - WiseStamp signature (no wrapper class; a marker cell closes its table)

    /// The shape of an Outlook reply carrying a WiseStamp signature (observed in a debug
    /// package, 2026-12-09): the reply, then nested one-column tables for the name and title,
    /// a 200 × 27 `cid:` wordmark, m:/a:/w:/e: rows, social links and a three-line promotion
    /// ending in a linked "HERE", the `ws-id` marker row, WiseStamp's tracking pixel and
    /// Outlook's quoted header.
    private static func wiseStampReplyHTML(reply: String, markerCell: String) -> String {
        let row = { (label: String, href: String, text: String) in
            """
            <tr><td nowrap="" width="200" style="padding-top:0;white-space:nowrap;width:200px;font-family:Arial;">\
            <p style="margin:1px;line-height:99%;font-size:11px;color:#212121;"><span style="white-space:nowrap;">\
            <span style="color:#131176;font-family:Arial;font-size:11px;font-weight:bold;">\(label)</span>&nbsp;\
            <a href="\(href)" target="_blank" style="font-family:Arial;text-decoration:unset;" rel="nofollow noreferrer">\
            <span style="line-height:120%;font-family:Arial;font-size:11px;color:#212121;white-space:nowrap;">\(text)</span></a></span></p></td></tr>
            """
        }
        return """
        <html><head><meta http-equiv="Content-Type" content="text/html; charset=utf-8"></head><body dir="ltr">
        <div style="font-family: Aptos, Calibri, Helvetica, sans-serif; font-size: 12pt;" class="elementToProof">\(reply)</div>
        <div id="appendonsend"></div>
        <div dir="ltr"><table style="direction:ltr;border-collapse:collapse;"><tbody>\
        <tr><td style="font-size:0;height:12px;line-height:0;"></td></tr><tr><td>\
        <table cellpadding="0" cellspacing="0" border="0" style="width:100%;" width="100%"><tbody><tr><td>\
        <table cellpadding="0" cellspacing="0" style="border-collapse:collapse;font-family:Arial;width:100%;"><tbody><tr>\
        <td nowrap="" valign="top" style="padding:.01px;vertical-align:top;white-space:nowrap;">\
        <table cellpadding="0" cellspacing="0" style="border-collapse:collapse;width:100%;"><tbody>\
        <tr><td nowrap="" style="line-height:1.08;padding:.01px;font-family:Arial;white-space:nowrap;">\
        <p style="margin:.1px;line-height:108.0%;font-size:13px;"><span style="font-weight:bold;">Avery Example</span><br>\
        <span style="font-weight:bold;">Licensed Real Estate Salesperson</span></p></td></tr>
        <tr><td style="padding:6.0px 0 0 0"><table cellpadding="0" cellspacing="0" style="border-collapse:collapse;"><tbody><tr>\
        <td align="left" valign="top" width="200" style="padding:.01px 6.0px 0.01px 1px;vertical-align:top;width:200px">\
        <p style="margin:1px"><img border="0" src="cid:img_0000.png" height="27" width="200" alt="photo" \
        style="width:200px;vertical-align:middle;height:27px;border:0;display:block;"></p></td></tr></tbody></table></td></tr>
        <tr><td><table cellpadding="0" cellspacing="0" style="border-collapse:collapse;"><tbody>\
        \(row("m:", "tel:12125550100", "(212) 555-0100"))\
        \(row("a:", "https://maps.google.com/?q=New York City", "New York City"))\
        \(row("w:", "https://example.com", "example.com"))\
        \(row("e:", "mailto:avery@example.com", "avery@example.com"))\
        </tbody></table></td></tr>
        <tr><td nowrap="" style="padding:0 0 0 0;white-space:nowrap;"><p style="margin:.1px;font-family:Arial;font-size:11px;color:#212121;">\
        <a href="https://www.instagram.com/example" target="_blank"><span style="text-decoration:underline;">instagram</span></a>\
        <span>&nbsp;|&nbsp;</span><a href="https://www.linkedin.com/company/example" target="_blank"><span>linkedin</span></a>\
        <span>&nbsp;|&nbsp;</span><a href="https://www.youtube.com/example" target="_blank"><span>youtube</span></a>\
        <span>&nbsp;|&nbsp;</span><a href="https://facebook.com/example" target="_blank"><span>facebook</span></a></p></td></tr>\
        </tbody></table></td></tr>\
        <tr><td height="0" style="height:0;line-height:1%;padding-top:0;font-size:1px;"></td></tr>\
        <tr><td><table cellpadding="0" cellspacing="0" width="100%" style="border-collapse:collapse;width:100%;color:gray;"><tbody><tr>\
        <td height="0" style="height:0;padding:0 8px 0 0;line-height:120%"><!-- Quill wysiwyg is adding a P tag so no need it here -->\
        <p><b style="font-size:11px;color:rgb(0, 0, 0);">EXAMPLE. Star | $1M+ Producer 2025<br>The Most Followed Brand in the World<br>\
        Want to know why everyone is selling with us? Watch </b><a href="https://player.example.com/playback/1.mp4" \
        style="font-size:11px;color:rgb(0, 0, 0);" target="_blank">HERE</a></p></td></tr></tbody></table></td></tr>\
        <tr><td height="0" style="height:0;line-height:1%;padding-top:0;font-size:1px;"></td></tr>\
        </tbody></table></td></tr></tbody></table></td></tr>\
        <tr>\(markerCell)</tr></tbody></table></div>\
        <img src="https://tracy.srv.wisestamp.com/a1/px/wsid/AAAA.png" alt="__tpx__"><hr style="display:inline-block;width:98%" tabindex="-1">
        <div id="divRplyFwdMsg" dir="ltr"><font face="Calibri, sans-serif" style="font-size:11pt" color="#000000">\
        <b>From:</b> Jordan Example &lt;jordan@example.test&gt;<br><b>Sent:</b> Monday, December 7, 2026 10:03 PM<br>\
        <b>To:</b> Avery Example &lt;avery@example.com&gt;<br><b>Subject:</b> Re: Access Thursday afternoon?</font><div>&nbsp;</div></div>
        <div dir="auto"><div dir="ltr">Yep!&nbsp;</div></div>
        </body></html>
        """
    }

    private static let wiseStampMarkerCell = #"<td style="font-family:'ws-id 1';font-size:.01px;line-height:0;">&nbsp;</td>"#

    func testRemoveQuotes_signatureMode_wiseStampSignatureBelowReply_isRemovedWithItsPixel() {
        // Revert-check: removeSignatureWrappers' call of removeWiseStampSignatures (the
        // promotion ending the signature stops the heuristic route, and the whole card stays).
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.wiseStampReplyHTML(reply: "Thank you Jordan!", markerCell: Self.wiseStampMarkerCell),
            mode: .quotedAndSignatures
        )
        XCTAssertEqual(plainText(cleaned), "Thank you Jordan!", cleaned ?? "")
        XCTAssertFalse(cleaned?.contains("<img") ?? true, "the wordmark and WiseStamp's pixel go with the signature")
    }

    func testRemoveQuotes_signatureMode_wiseStampSignatureAfterSignOff_keepsSignOffAndName() {
        // Revert-check: removeWiseStampSignatures routing the table through removeSignatureContainer
        // (a bare remove drops the name the wrapper route keeps after a typed sign-off).
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.wiseStampReplyHTML(reply: "See you Thursday.</div><div>Best,", markerCell: Self.wiseStampMarkerCell),
            mode: .quotedAndSignatures
        )
        let text = plainText(cleaned)
        XCTAssertTrue(text.hasPrefix("See you Thursday."), text)
        XCTAssertTrue(text.contains("Best,"), text)
        XCTAssertTrue(text.contains("Avery Example"), text)
        for removed in ["Licensed Real Estate Salesperson", "555-0100", "instagram", "Watch HERE", "Yep!"] {
            XCTAssertFalse(text.contains(removed), "\(removed) left in: \(text)")
        }
    }

    func testRemoveQuotes_signatureMode_wiseStampFontOnACellWithTextOrASibling_keepsTheTable() {
        // HONEST SCOPE: nothing removes this table at HEAD either; it pins that the marker rule
        // (isWiseStampMarkerCell) claims only an empty cell alone in its row.
        for markerCell in [
            #"<td style="font-family:'ws-id 1'">Fees are due Friday.</td>"#,
            #"<td style="font-family:'ws-id 1'">&nbsp;</td><td>Fees are due Friday.</td>"#
        ] {
            let cleaned = EmailDOMQuoteRemover.removeQuotes(
                from: Self.wiseStampReplyHTML(reply: "Thank you Jordan!", markerCell: markerCell),
                mode: .quotedAndSignatures
            )
            XCTAssertTrue(plainText(cleaned).contains("Fees are due Friday."), cleaned ?? "")
        }
    }

    func testRemoveQuotes_signatureMode_imageFromAnotherHostNamingWiseStamp_isKept() {
        // HONEST SCOPE: passes at HEAD; pins that wiseStampHostPattern reads the host, not the path.
        let html = #"<p>Here is the chart.</p><img src="https://cdn.example.test/wisestamp.com/chart.png" width="600" height="400">"#
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures) ?? ""
        XCTAssertTrue(cleaned.contains("chart.png"), cleaned)
    }

    // MARK: - Exclaimer signature (debug package 2026-12-19)

    private static let exclaimerRemovedRows = [
        "Avery", "Fenwick", "Director", "Northwind", "Example Ave", "Fort Wayne", "46802", "555", "northwind.example"
    ]

    func testRemoveQuotes_signatureMode_exclaimerSignatureBelowReply_isRemoved() {
        // Revert-check: removeSignatureWrappers' call of removeExclaimerSignatures (the heuristic
        // route reads "Fort Wayne," and "46802", cells of one row, as lines that are neither a
        // contact nor a name row, ends its walk there, and every row stays).
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: ExclaimerSignatureFixture.html, mode: .quotedAndSignatures)
        let text = plainText(cleaned)
        XCTAssertTrue(text.hasPrefix("Thanks - once it is signed, I will send it to the lender to countersign."), text)
        XCTAssertTrue(text.hasSuffix("once they have reviewed them."), text)
        for removed in Self.exclaimerRemovedRows + ["No problem - just sent!"] {
            XCTAssertFalse(text.contains(removed), "\(removed) left in: \(text)")
        }
        XCTAssertFalse(cleaned?.contains("remialcxesans") ?? true, "the marker goes with its table")
    }

    func testRemoveQuotes_signatureMode_exclaimerSignatureAfterSignOff_keepsSignOffAndName() {
        // Revert-check: removeExclaimerSignatures routing the nest through removeSignatureContainer
        // (a bare remove drops the name the wrapper route keeps after a typed sign-off).
        let html = "<div>See you Thursday.</div><div>Thanks,</div>" + ExclaimerSignatureFixture.signatureBlockHTML
        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures))
        XCTAssertTrue(text.hasPrefix("See you Thursday."), text)
        XCTAssertTrue(text.contains("Thanks,"), text)
        XCTAssertTrue(text.contains("Avery Fenwick"), text)
        for removed in Self.exclaimerRemovedRows.dropFirst(2) {
            XCTAssertFalse(text.contains(removed), "\(removed) left in: \(text)")
        }
    }

    func testRemoveQuotes_signatureMode_exclaimerMarkerWrappedByAQuotingClient_isStillItsCells() {
        // Revert-check: `Place.cell` carried through what wraps the marker inside its cell in
        // ExclaimerSurvey (22 of the thread's 26 copies had a `<p>` there, one a `<div>`).
        for wrapper in ["p", "div"] {
            let marker = ExclaimerSignatureFixture.markerHTML
            let html = ExclaimerSignatureFixture.html.replacingOccurrences(of: marker, with: "<\(wrapper)>\(marker)</\(wrapper)>")
            XCTAssertNotEqual(html, ExclaimerSignatureFixture.html)
            let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures))
            XCTAssertTrue(text.hasSuffix("once they have reviewed them."), "\(wrapper): \(text)")
        }
    }

    func testRemoveQuotes_signatureMode_exclaimerMarkerNotAloneInACell_claimsNothing() {
        // Revert-check: the empty-cell test where ExclaimerSurvey lists `markerTables`, for the
        // second text (without it the table goes, and the words beside the marker with it;
        // three capitalized words and a number are no typed cell, so nothing else keeps them).
        // The sentence is kept by the typed-cell test too. The last shape is HONEST SCOPE,
        // passing without either: a marker in no table has no nest to remove.
        let marker = ExclaimerSignatureFixture.markerHTML
        for beside in ["Fees are due Friday.", "Wire Reference 88213"] {
            let html = ExclaimerSignatureFixture.html.replacingOccurrences(of: marker, with: marker + beside)
            XCTAssertNotEqual(html, ExclaimerSignatureFixture.html)
            let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures))
            XCTAssertTrue(text.contains(beside), text)
            XCTAssertTrue(text.contains("Fenwick"), text)
        }
        let plainLines = "<div>Here is the draft.</div><div>Avery Fenwick\(marker)</div><div>Fees are due Friday.</div>"
        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: plainLines, mode: .quotedAndSignatures))
        XCTAssertTrue(text.contains("Fees are due Friday."), text)
        XCTAssertTrue(text.contains("Fenwick"), text)
    }

    func testRemoveQuotes_signatureMode_exclaimerFontNamedInsideAnotherFamily_claimsNothing() {
        // Revert-check: exclaimerMarkerStylePattern reading the family's first name (the
        // selector alone matches the word anywhere in a style).
        for style in ["font-family:Arial,remialcxesans", "font-family:notremialcxesans", "color:red;x:remialcxesans"] {
            let html = ExclaimerSignatureFixture.html.replacingOccurrences(
                of: "font-family:remialcxesans", with: style
            )
            let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures))
            XCTAssertTrue(text.contains("Director"), "\(style): \(text)")
        }
    }

    func testRemoveQuotes_signatureMode_exclaimerNestThatOpensTheMessage_isKept() throws {
        // Revert-check: `holdsTheOpening` in removeExclaimerSignatures. A message that is its
        // signature and nothing else has no text above the marker's table and no typed cell,
        // so without that test the nest goes and nothing is left. The second shape, a reply
        // written in the nest's first row, is kept by the text-above test too.
        let block = ExclaimerSignatureFixture.signatureBlockHTML
        let alone = plainText(EmailDOMQuoteRemover.removeQuotes(from: block, mode: .quotedAndSignatures))
        XCTAssertTrue(alone.contains("Fenwick"), alone)
        XCTAssertTrue(alone.contains("Director"), alone)

        let firstRow = try XCTUnwrap(block.range(of: "<tr")).lowerBound
        let html = String(block[..<firstRow]) +
            "<tr><td style=\"font-size:14px\">Sounds good, sending it now.</td></tr>" +
            String(block[firstRow...])
        let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures))
        XCTAssertTrue(text.hasPrefix("Sounds good, sending it now."), text)
    }

    /// The signature's tables as a layout table's cell holds them, with no `<div>` between, so
    /// the unbroken nest of tables is the layout table: `above` and `below` are its other rows.
    private func exclaimerNestInALayoutTable(above: String = "", below: String = "") throws -> String {
        ExclaimerSignatureFixture.nestInALayoutTable(above: above, below: below)
    }

    func testRemoveQuotes_signatureMode_exclaimerNestBelowTextInItsOuterTable_keepsThatText() throws {
        // Code review of PR 760: the layout table was the nest, it did not hold the message's
        // opening ("Hi Jordan,"), and it went whole, the message's second line with it.
        // Revert-check: the `textBefore` comparison in removeExclaimerSignatures, for the second
        // row (three capitalized words and a number are no typed cell, so nothing else keeps
        // it); the first row, the review's, is kept by the typed-cell test too.
        for row in ["<p>The NDA is attached; the data room opens Monday.</p>", "Wire Reference 88213"] {
            let html = try exclaimerNestInALayoutTable(above: "<tr><td>\(row)</td></tr>")
            let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures))
            XCTAssertTrue(text.hasPrefix("Hi Jordan,"), text)
            XCTAssertTrue(text.contains(plainText(row)), "\(row) removed from: \(text)")
        }
    }

    func testRemoveQuotes_signatureMode_exclaimerNestAboveTypedTextInItsOuterTable_keepsThatText() throws {
        // Revert-check: `typedCells` in removeExclaimerSignatures, and for each shape its own
        // part of what is counted there: in `readsAsTypedText` two lowercase words, a
        // sentence's end after a lowercase word, the same where that word is the cell's only
        // one (review comment on PR 761: a guard there returned for fewer than two words, so
        // "confirmed." was a field and went with the table), and more words than a field has
        // (no lowercase word, no full stop); in ExclaimerSurvey, text in a table and in no
        // cell (a caption's two capitalized words are no typed cell's).
        for (below, typed) in [
            ("<tr><td><p>Please confirm receipt by Friday</p></td></tr>", "Please confirm receipt by Friday"),
            ("<tr><td>See attached.</td></tr>", "See attached."),
            ("<tr><td>confirmed.</td></tr>", "confirmed."),
            ("<tr><td>NDA, LOI, SPA, TSA, MSA, DPA, SOW, APA, IRA, ROFR, CIM, QOE, DD</td></tr>", "ROFR, CIM, QOE, DD"),
            ("<caption>Closing Friday</caption>", "Closing Friday")
        ] {
            let html = try exclaimerNestInALayoutTable(below: below)
            let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures))
            XCTAssertTrue(text.hasPrefix("Hi Jordan,"), text)
            XCTAssertTrue(text.contains(typed), "\(typed) removed from: \(text)")
        }
    }

    func testRemoveQuotes_signatureMode_exclaimerNestOfFieldRows_isStillRemoved() throws {
        // The typed-cell test must not keep a signature for a field: a title with "of" and
        // "and", two lowercase labels, two one-letter labels, one lowercase word, an address
        // that ends in a full stop, and a cell that is one label or one abbreviation with a
        // full stop.
        // Revert-check: none for a fix; this pins what `readsAsTypedText` lets through (count
        // the words in `signatureFieldLowercaseWords` or a one-letter word, take one lowercase
        // word for typing, or take any full stop for a sentence's end, and it fails; take
        // "mob" out of `signatureFieldLowercaseWords` and "mob." fails).
        for field in [
            "Head of Sales and Marketing", "tel +1 212 555 0147 fax +1 212 555 0148",
            "t +1 212 555 0147 m +1 516 555 0199", "Partner emeritus", "12 Example Blvd.",
            "mob.", "tel.", "Esq.", "t."
        ] {
            let html = ExclaimerSignatureFixture.html.replacingOccurrences(of: ">Director<", with: ">\(field)<")
            XCTAssertNotEqual(html, ExclaimerSignatureFixture.html)
            let text = plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures))
            XCTAssertTrue(text.hasSuffix("once they have reviewed them."), "\(field): \(text)")
        }
        // A layout table whose other rows are fields is the signature's too.
        let html = try exclaimerNestInALayoutTable(below: "<tr><td>Northwind Capital Markets LLC</td></tr>")
        XCTAssertEqual(plainText(EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)), "Hi Jordan,")
    }

    func testRemoveQuotes_signatureMode_exclaimerNestBelowAPictureInItsOuterTable_keepsThatPicture() throws {
        // Review comment on PR 761: a screenshot in a row above the signature's tables is no
        // text, so nothing counted it, the layout table was the nest and it went whole; the
        // bubble hides an inline image the cleanup removes.
        // Revert-check: the `picturesBefore` comparison in removeExclaimerSignatures, for each
        // shape: sized as Outlook writes a pasted screenshot, written with no size, and a
        // `<picture>` (whose own `<img>` is icon-sized, so only the element's kind keeps it).
        for picture in [
            #"<img src="cid:screenshot@example.test" width="620" height="410">"#,
            #"<img src="cid:screenshot@example.test">"#,
            #"<picture><img src="cid:screenshot@example.test" width="24" height="24"></picture>"#
        ] {
            let html = try exclaimerNestInALayoutTable(above: "<tr><td>\(picture)</td></tr>")
            let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures) ?? ""
            XCTAssertTrue(cleaned.contains("cid:screenshot@example.test"), "\(picture) removed from: \(cleaned)")
            XCTAssertTrue(plainText(cleaned).hasPrefix("Hi Jordan,"), cleaned)
        }
    }

    func testRemoveQuotes_signatureMode_exclaimerNestWithImagesOfItsOwn_isStillRemoved() throws {
        // The picture test must not keep a signature for its own images: an icon and a
        // tracking pixel above the name, a wordmark above it, an image no reader sees, and a
        // banner below the signature's tables.
        // Revert-check: none for a fix; this pins what `isPictureNoSignatureExplains` and the
        // survey let through (count an icon-sized image, a wordmark or a hidden one, and it
        // fails). HONEST SCOPE: the banner passes under each of those; it pins that only
        // pictures above the marker's table are counted.
        let icon = #"<img src="https://cdn.example.test/icon.png" width="32" height="32">"#
        let pixel = #"<img src="https://cdn.example.test/open.gif" width="1" height="1">"#
        for (above, below) in [
            ("<tr><td>\(icon)\(pixel)</td></tr>", ""),
            (#"<tr><td><img src="cid:logo@example.test" width="240" height="50"></td></tr>"#, ""),
            (#"<tr><td style="display:none"><img src="cid:hidden@example.test" width="620" height="410"></td></tr>"#, ""),
            ("", #"<tr><td><img src="https://cdn.example.test/banner.png" width="600" height="120"></td></tr>"#)
        ] {
            let html = try exclaimerNestInALayoutTable(above: above, below: below)
            let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
            XCTAssertEqual(plainText(cleaned), "Hi Jordan,", above + below)
            XCTAssertFalse(cleaned?.contains("<img") ?? true, above + below)
        }
    }

    // The sender writes the markers, so reading them may not be worse than linear in the body.
    // Each marker read its whole cell again for visible text: with the text last in the cell,
    // or with none and the message's opening in the same table (nothing is removed, so every
    // marker asks), that is markers times cell (code review of PR 760). Either shape held a
    // cleanup for 127 s on the iOS 27 simulator (2026-12-19), and takes about half a second
    // as it is.
    // Revert-check: the one walk in `ExclaimerSurvey` (a walk of the cell for each marker).
    func testRemoveQuotes_signatureMode_manyExclaimerMarkersInOneCell_areReadInLinearTime() {
        let markers = String(repeating: "<span style=\"font-family:remialcxesans\"></span>", count: 5_000)
        for html in [
            "<div>Hello there.</div><table><tr><td>\(markers)x</td></tr></table>",
            "<table><tr><td>Hello there.</td><td>\(markers)</td></tr></table>"
        ] {
            let start = Date()
            let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
            XCTAssertLessThan(Date().timeIntervalSince(start), 5, String(html.prefix(40)))
            XCTAssertTrue(plainText(cleaned).contains("Hello there."))
        }
    }

    func testRemoveQuotes_signatureMode_exclaimerSignatureInALayoutTablesCell_goesAlone() {
        // Revert-check: `place.unbroken = false` at the `<div>` around the nest in
        // ExclaimerSurvey (with the nest unbroken through it the layout table is the nest, holds
        // the opening and is kept, the signature with it), and invalidateSerializedAncestors in
        // removeSignatureContainer (without it the layout table, written with no `<tbody>`,
        // comes out as it was parsed).
        let html = "<table><tr><td><div>Sounds good, sending it now.</div>" +
            ExclaimerSignatureFixture.signatureBlockHTML + "</td></tr></table>"
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
        XCTAssertEqual(plainText(cleaned), "Sounds good, sending it now.", cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_signatureWrapperInATableCell_leavesTheOutput() {
        // Revert-check: invalidateSerializedAncestors in removeSignatureContainer. In a body with
        // no `<html>` or `<body>` tag, SwiftSoup wrote a table with no `<tbody>` as it was
        // parsed, and the wrapper removed from its cell was still in the bubble.
        let html = "<table><tr><td><div>Sounds good, see you at 3.</div>" +
            "<div class=\"gmail_signature\">Jane Doe<br>CFO, Acme</div></td></tr></table>"
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
        XCTAssertEqual(plainText(cleaned), "Sounds good, see you at 3.", cleaned ?? "")
    }

    // MARK: - The line above a wrapper, read back from it

    /// The line read back from an element is the line the forward walk ends on, for every
    /// `<div>` and table of bodies put together at random from lines, tables, inline runs,
    /// empty and hidden elements.
    /// Revert-check: none for a fix; this is what lets `VisibleLineLookback.lastLine` stand in
    /// for `visibleLineElements(…, stoppingBefore:).last` (forget what an element holds below
    /// it, read a hidden element's lines, or stop at a line with no text, and it fails).
    func testVisibleLineLookback_answersAsTheForwardWalk() throws {
        var generator = LineMarkupGenerator(seed: 0x11E5)
        var compared = 0
        for _ in 0..<3_000 {
            let html = generator.next()
            let document = try SwiftSoup.parseBodyFragment(html)
            guard let body = document.body() else { continue }
            var lookback = EmailDOMQuoteRemover.VisibleLineLookback()
            for target in try body.select("div, table").array() {
                // Below a hidden element the forward walk never meets the target and answers
                // with the body's last line; read back, there is no line above it. A target
                // that is hidden itself can sit in a line (it is no line to the walk), which
                // the walk then takes whole without meeting it either: not compared.
                var ancestor = target.parent()
                var isBelowHidden = false
                while let element = ancestor, element !== body {
                    isBelowHidden = isBelowHidden || EmailDOMQuoteRemover.isHiddenFromVisibleText(element)
                    ancestor = element.parent()
                }
                let back = lookback.lastLine(before: target, in: body)
                guard !isBelowHidden else {
                    XCTAssertNil(back, html)
                    continue
                }
                guard !EmailDOMQuoteRemover.isHiddenFromVisibleText(target) else { continue }
                let forward = EmailDOMQuoteRemover.visibleLineElements(in: body, includingEmpty: false, stoppingBefore: target).last
                XCTAssertTrue(back?.element === forward?.element, "\(back?.text ?? "nil") / \(forward?.text ?? "nil") in \(html)")
                XCTAssertEqual(back?.text, forward?.text, html)
                compared += 1
            }
        }
        XCTAssertGreaterThan(compared, 4_000)
    }

    func testRemoveQuotes_signatureMode_nameUnderASignOffFarAbove_isKeptOnlyWithinTheLookback() {
        // Revert-check: `VisibleLineLookback.nodeBudget` (with no bound both names are kept, and
        // a sender's nodes between two lines are read again for every wrapper below them).
        // HONEST SCOPE: the second shape is the bound's cost, a name that was kept before.
        let wrapper = "<div class=\"gmail_signature\">Avery Fenwick<br>CFO, Acme</div>"
        let breaks = { (count: Int) in String(repeating: "<br>", count: count) }
        let near = plainText(EmailDOMQuoteRemover.removeQuotes(
            from: "<div>See you at 3.</div><div>Thanks,</div>" + breaks(EmailDOMQuoteRemover.VisibleLineLookback.nodeBudget - 2) + wrapper
        ))
        XCTAssertTrue(near.contains("Thanks,") && near.contains("Avery Fenwick"), near)
        XCTAssertFalse(near.contains("Acme"), near)
        let far = plainText(EmailDOMQuoteRemover.removeQuotes(
            from: "<div>See you at 3.</div><div>Thanks,</div>" + breaks(EmailDOMQuoteRemover.VisibleLineLookback.nodeBudget + 2) + wrapper
        ))
        XCTAssertTrue(far.contains("Thanks,"), far)
        XCTAssertFalse(far.contains("Avery Fenwick"), far)
    }

    // The sender writes the wrappers, so finding the line above each may not cost the body
    // above it. Each wrapper here opens with a name under a line of text, which is what sent
    // the old code to the body's first line for every one of them: 4,000 held a cleanup for
    // 27.7 s where the same body with another class took 0.7 s (iOS 27 simulator, 2026-12-19).
    // Read against that body, not against a clock.
    // Revert-check: `lineLookback.lastLine` in preservedNameAfterOutsideSignOffHTML (with
    // `visibleLineElements(in: body, …, stoppingBefore: element).last` these 2,000 took 7.2 s
    // against 0.4 s without them; as it is, 0.7 s).
    func testRemoveQuotes_signatureMode_manyWrappersEachUnderALine_readTheLineAboveNotTheBody() {
        func cleanup(divClass: String) -> (seconds: TimeInterval, text: String) {
            let html = "<div>Hello there.</div>" + String(
                repeating: "<div>A line of the message.</div><div class=\"\(divClass)\">Avery Fenwick</div>", count: 2_000
            )
            let start = Date()
            let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
            return (Date().timeIntervalSince(start), plainText(cleaned))
        }
        let plain = cleanup(divClass: "note")
        let wrapped = cleanup(divClass: "gmail_signature")
        print(String(format: "wrappers under lines: %.2f s plain, %.2f s with wrappers", plain.seconds, wrapped.seconds))
        XCTAssertLessThan(wrapped.seconds, plain.seconds * 6)
        XCTAssertFalse(wrapped.text.contains("Avery Fenwick"), "every wrapper must be removed")
        XCTAssertTrue(wrapped.text.contains("A line of the message."))
    }

    // The sender writes the wrappers and the nesting around them, so marking the ancestors of
    // each wrapper removed may not cost more for every wrapper already removed below them.
    // The cleanup of a body this deep takes seconds whatever it holds, so the wrappers' cost
    // is read against the same body with another class on its `<div>`s, not against a clock.
    // Revert-check: the one `invalidatedAncestors` set of removeSignatureWrappers (an empty
    // set for each wrapper marks every ancestor again, and SwiftSoup walks to the root for
    // each one marked: wrappers times depth times depth). On the iOS 27 simulator
    // (2026-12-19) that was 12.7 s with the wrappers against 1.8 s without; as it is, 1.9 s
    // against 1.5 s.
    func testRemoveQuotes_signatureMode_manyWrappersInADeepBody_markEachAncestorOnce() {
        func cleanup(divClass: String) -> (seconds: TimeInterval, text: String) {
            let depth = 400
            let html = "<div>Hello there.</div>" + String(repeating: "<div>", count: depth) +
                String(repeating: "<div class=\"\(divClass)\">x</div>", count: 1_000) +
                String(repeating: "</div>", count: depth)
            let start = Date()
            let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
            return (Date().timeIntervalSince(start), plainText(cleaned))
        }
        let plain = cleanup(divClass: "note")
        let wrapped = cleanup(divClass: "gmail_signature")
        print(String(format: "deep body: %.2f s plain, %.2f s with wrappers", plain.seconds, wrapped.seconds))
        XCTAssertLessThan(wrapped.seconds, plain.seconds * 3)
        XCTAssertEqual(wrapped.text, "Hello there.", "the body must be admitted and every wrapper removed")
        XCTAssertTrue(plain.text.hasPrefix("Hello there.") && plain.text.contains("x"), "the body must be admitted")
    }

    /// Every other removal below a table written with no `<tbody>` (code review of PR 760):
    /// SwiftSoup wrote the table as it was parsed, and what the pass had removed was still in
    /// the bubble. Each is the body alone and inside `<html><body>`.
    /// Revert-check: the `invalidateSerializedAncestors` call named for each shape. Without
    /// it the body alone fails, and for the disclaimer's `<p>` the full document too; the
    /// other shapes' full documents passed at the review's commit.
    func testRemoveQuotes_removalBelowATableWithNoTbody_leavesTheOutput() {
        let reply = "<div>Sounds good, see you at 3 by the north entrance.</div>"
        let notice = "This communication is confidential and intended solely for the use of the addressee(s). " +
            "If you are not an addressee, please notify the sender and delete this message."
        let shapes: [(removal: String, below: String, gone: String)] = [
            ("removeQuotedContainers, a selector", "<div class=\"gmail_quote\">Avery wrote the old words</div>", "old words"),
            ("removeQuotedContainers, a selector", "<blockquote>the old words</blockquote>", "old words"),
            ("removeQuotedContainers, border-left", "<div style=\"border-left:1px solid #ccc\">the old words</div>", "old words"),
            ("removeCommentDelimitedRegions", "<!-- originalMessage --><div>the old words</div><!-- /originalMessage -->", "old words"),
            ("removeFromHereForward", "<div id=\"mail-editor-reference-message-container\">the old words</div>", "old words"),
            ("truncateAtTextNode", "<div>On Mon, Dec 14, 2026 at 9:00 AM Avery Fenwick wrote:</div><div>the old words</div>", "old words"),
            ("truncateAtTextNode", "<div>Sent from my iPhone</div>", "iPhone"),
            ("truncateAtTextNode", "<p>\(notice)</p>", "addressee"),
            ("removeUnlessMajorityText", "<div class=\"footer\">Unsubscribe</div>", "Unsubscribe"),
            ("removeWiseStampSignatures, its image", "<img src=\"https://tracy.srv.wisestamp.com/a1/px/wsid/AAAA.png\">", "wisestamp")
        ]
        for shape in shapes {
            let fragment = "<table><tr><td>" + reply + shape.below + "</td></tr></table>"
            for html in [fragment, "<html><body>" + fragment + "</body></html>"] {
                let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures) ?? ""
                XCTAssertFalse(cleaned.contains(shape.gone), "\(shape.removal): \(cleaned)")
                XCTAssertEqual(plainText(cleaned), "Sounds good, see you at 3 by the north entrance.", "\(shape.removal): \(cleaned)")
            }
        }
    }

    // MARK: - Signature container whose tail ends the message (debug package 2026-12-11)

    /// The shape of an Outlook reply from an insurance broker (observed in a debug package,
    /// 2026-12-11): the reply, then the signature in a `<div>` of its own opening with the
    /// sign-off: name, title with a license, division rows, a "CA Agency License:" row,
    /// address and contact rows, a bill-pay row, a bolded payment notice ending in a
    /// 229 × 27 `cid:` wordmark, an italic coverage disclaimer, and Outlook's quoted reply.
    private static func signatureContainerReplyHTML(
        reply: String = "<p class=\"MsoNormal\">Hi Jordan,</p><p class=\"MsoNormal\">If I can find you a new policy at a lower cost, would you reconsider?</p>",
        notice: String = "<b><span>***Changes in premium payments to our customers***<br>Effective immediately, we will no longer contact our customers when premiums are due.<br></span></b>",
        media: String = #"<img border="0" width="229" height="27" src="cid:image002.png@01DD894B.0711EA30" alt="">"#,
        afterNotice: String = "",
        wrapsReply: Bool = false
    ) -> String {
        let signature = """
        <p class="MsoNormal"><b><span style="font-family:&quot;Brush Script MT&quot;">Sincerely,</span></b></p>
        <p class="MsoNormal"><b><span>Avery Example<br></span></b><span>Senior Account Manager | CA License #0A12345<br>
        Personal Lines<br>
        West Division<br>
        <span style="color:#0070C0">CA Agency License:</span> 0K12345<br>
        100 Example Blvd, #300 South<br>
        Springfield, CA 91300<br>
        Direct: 818-555-0100<br>
        Fax: 818-555-0199<br>
        Email: <a href="mailto:avery@example.com">avery@example.com</a><br>
        <br>
        Bill Pay Online: pay.example.com</span></p>
        <p class="MsoNormal">\(notice)<span><br></span>\(media)</p>
        \(afterNotice)
        <p class="MsoNormal"><i><span>Coverage may not be bound or changed without receiving written confirmation from an authorized representative.</span></i></p>
        <p class="MsoNormal">&nbsp;</p>
        """
        let body = wrapsReply
            ? "<p class=\"MsoNormal\">Hello,</p><div>\(reply)\(signature)</div>"
            : "\(reply)<p class=\"MsoNormal\">&nbsp;</p><div>\(signature)</div>"
        return """
        <html><body><div class="WordSection1">\(body)
        <div><div style="border:none;border-top:solid #E1E1E1 1.0pt;padding:3.0pt 0in 0in 0in"><p class="MsoNormal"><b>From:</b> Jordan Example &lt;jordan@example.test&gt;<br>\
        <b>Sent:</b> Tuesday, November 24, 2026 11:48 AM<br><b>To:</b> Avery Example<br><b>Subject:</b> RE: Policy</p></div></div>
        <p class="MsoNormal">Please cancel the policy.</p>
        </div></body></html>
        """
    }

    func testRemoveQuotes_signatureMode_signatureContainerWithNoticeAndDisclaimer_keepsSignOffAndName() {
        // Revert-check: truncateTrailingContactSignature's fallback to signOffContainerTail (the
        // notice ending the message stops the walk up from the last line, and every row stays),
        // and isLabeledLinkRow (the bill-pay row in the contact rows' block).
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: Self.signatureContainerReplyHTML(), mode: .quotedAndSignatures)
        XCTAssertEqual(
            plainText(cleaned),
            "Hi Jordan,\n\nIf I can find you a new policy at a lower cost, would you reconsider?\n\nSincerely,\nAvery Example",
            cleaned ?? ""
        )
        XCTAssertFalse(cleaned?.contains("<img") ?? true, "the wordmark goes with the signature")
    }

    func testRemoveQuotes_signatureMode_licenseRowNamingItsJurisdiction_isPartOfTheSignature() {
        // Revert-check: the scan's isSignatureLicenseLine branch, and its jurisdiction and kind
        // ("CA Agency License:"); without either the scan stops at that row, short of the sign-off.
        // License rows are taken only in a container the sign-off opens (signOffOpening).
        let html = """
        <p>Thanks for the update.</p><div><p>Sincerely,</p><p>Avery Example<br>Senior Account Manager<br>\
        CA Agency License: 0K12345<br>Direct: 818-555-0100<br>Email: avery@example.com</p></div>
        """
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
        XCTAssertEqual(plainText(cleaned), "Thanks for the update.\n\nSincerely,\nAvery Example", cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_postscriptInSignatureContainer_keepsTheTail() {
        // Revert-check: signOffContainerTail's postscript refusal.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(afterNotice: "<p class=\"MsoNormal\">P.S. The renewal is due Friday.</p>"),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("P.S. The renewal is due Friday."), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_containerOpeningWithTheGreeting_keepsTheTail() {
        // Revert-check: signOffContainerTail's refusal of a container with a visible line above
        // the sign-off (the whole reply in one wrapper is not a signature's container).
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(wrapsReply: true), mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Changes in premium payments"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_photoInSignatureContainerTail_keepsTheSignature() {
        // Revert-check: the wordmark-only allowance in the container's tail
        // (containsSignatureTailMedia's allowingWordmarksOnTheirOwnLine for indices after lastContact).
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(media: #"<img width="600" height="400" src="cid:photo.jpg@01DD894B">"#),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(cleaned?.contains("cid:photo.jpg") ?? false, cleaned ?? "")
        XCTAssertTrue(plainText(cleaned).contains("818-555-0100"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_signatureInOneBlockOfLines_keepsTextTypedBelowIt() {
        // Revert-check: signOffContainerTail's refusal when the sign-off's line is the container
        // itself (one block of <br> lines, where an author may type on after the signature).
        let html = """
        <div>Thanks for the update.</div><div>Sincerely,<br>Avery Example<br>Senior Account Manager<br>\
        Direct: 818-555-0100<br>Email: avery@example.com<br><br>Also, please send the renewal form by Friday.</div>
        """
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
        XCTAssertTrue(plainText(cleaned).contains("please send the renewal form"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_gmailWrapperOpeningWithTextNode_keepsTheTail() {
        // Revert-check: signOffContainerTail's opensWith (a container's first line can be a bare
        // text node, as Gmail writes into its <div dir="ltr">, where no line element sees it).
        let html = """
        <p>Hi Sam,</p><div dir="ltr">Can you send the form?<div><br></div><div>Thanks,</div><div>Sam Example</div>\
        <div>Phone: 555-123-4567</div><div>sam@example.com</div><div><br></div>\
        <div><b>Also the deadline is Friday.</b></div></div>
        """
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
        XCTAssertTrue(plainText(cleaned).contains("Also the deadline is Friday."), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_textTypedInTheContactBlock_keepsTheTail() {
        // Revert-check: signOffContainerTail's refusal of a tail line in the last contact row's element.
        // The whole block is bold, so the emphasis test alone would let the typed line go.
        let html = """
        <p>Thanks for the update.</p><div><p>Sincerely,</p><p><b>Avery Example<br>Senior Account Manager<br>\
        Direct: 818-555-0100<br>Email: avery@example.com<br><br>Also, please send the renewal form by Friday.</b></p></div>
        """
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
        XCTAssertTrue(plainText(cleaned).contains("please send the renewal form"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_contactInstructionInContainerTail_keepsTheTail() {
        // Revert-check: signOffContainerTail's refusal of a tail line carrying contact details.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: "<p class=\"MsoNormal\"><b>Call the office at 818-555-0123 before 5 so we can bind the policy.</b></p>"
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Call the office at 818-555-0123"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_plainProseInContainerTail_keepsTheTail() {
        // Revert-check: signOffContainerTail's requirement that each tail line be a footer line,
        // a disclaimer's or emphasized throughout (isEmphasizedThroughout).
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: "<p class=\"MsoNormal\">The umbrella policy also renews in March.</p>"
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("umbrella policy"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_longEmphasizedContainerTail_keepsTheTail() {
        // Revert-check: signOffContainerTail's maximumContainerTailLines.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: "<p class=\"MsoNormal\"><b>Your renewal quote is attached to this email.</b></p><p class=\"MsoNormal\"><b>The premium went down.</b></p>"
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Your renewal quote is attached to this email."), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_wordmarkShapedImageBesideTailText_keepsTheSignature() {
        // Revert-check: mediaOnLinesOfTheirOwn in containsSignatureTailMedia's container-tail allowance.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                notice: #"<b><span>Your payment link:</span></b> <img width="300" height="60" src="https://pay.example.com/button.png">"#,
                media: ""
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(cleaned?.contains("button.png") ?? false, cleaned ?? "")
        XCTAssertTrue(plainText(cleaned).contains("818-555-0100"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_sameSignOffOpeningTheWrapper_keepsTheTail() {
        // Revert-check: opensWith compares the sign-off's text node, not its text (an earlier
        // "Thanks," opening the whole reply's wrapper reads the same).
        let html = """
        <p>Hi,</p><div><p>Thanks,</p><p>I reviewed the quote and it looks right.</p><p>Thanks,</p>\
        <p>Avery Example<br>Direct: 818-555-0100<br>Email: avery@example.com</p>\
        <p><b>The deadline is Friday, do not miss it.</b></p></div>
        """
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
        XCTAssertTrue(plainText(cleaned).contains("The deadline is Friday"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_labeledPostscriptInContactBlock_keepsTheTail() {
        // Revert-check: signOffContainerTail asks for a postscript before accepting a labeled link row.
        let html = """
        <p>Thanks for the update.</p><div><p>Sincerely,</p><p>Avery Example<br>Senior Account Manager<br>\
        Direct: 818-555-0100<br>Email: avery@example.com<br><br>PS pay online: renewal.example.com</p></div>
        """
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
        XCTAssertTrue(plainText(cleaned).contains("PS pay online: renewal.example.com"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_labeledLinkOfTheAuthorInContactBlock_keepsTheTail() {
        // Revert-check: isLabeledLinkRow's labeledLinkRowWords.
        let html = """
        <p>Thanks for the update.</p><div><p>Sincerely,</p><p>Avery Example<br>Senior Account Manager<br>\
        Direct: 818-555-0100<br>Email: avery@example.com<br><br>Agenda: docs.example.com</p></div>
        """
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
        XCTAssertTrue(plainText(cleaned).contains("Agenda: docs.example.com"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_licenseRowThatIsStrongSupport_stillCountsAsSupport() {
        // HONEST SCOPE: guards the outcome from before license rows were taken. The scan takes a
        // license row only under a sign-off that opens the signature's container, a strong signal
        // of its own, so the branch's place behind isSignatureSupportLine cannot change this one.
        let html = "<p>See attached.</p><p>Broker License #0G12345<br>Direct: 818-555-0100<br>Email: avery@example.com</p>"
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
        XCTAssertEqual(plainText(cleaned), "See attached.", cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_twoCapitalsThatAreNoJurisdiction_isNoLicenseRow() {
        // Revert-check: isSignatureLicenseLine's state and province codes (any two capitals read
        // "IT registration 2026" as a license row, and it went with the signature).
        let html = """
        <p>See attached.</p><div><p>Sincerely,</p><p>Avery Example<br>Senior Account Manager<br>IT registration 2026<br>\
        Direct: 818-555-0100<br>Email: avery@example.com</p></div>
        """
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
        XCTAssertTrue(plainText(cleaned).contains("IT registration 2026"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_boldWrapperAroundContactRowsAndTail_keepsTheTail() {
        // Revert-check: signOffContainerTail's emphasis bound (commonAncestor of the tail line and
        // the last contact row): a <b> around the contact rows is not the tail line's own.
        let html = """
        <p>Reply below.</p><div><p>Thanks,</p><b><p>Sam Example<br>Phone: 555-123-4567<br>sam@example.com</p>\
        <p>Please ask Jane about the claim tomorrow.</p></b></div>
        """
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
        XCTAssertTrue(plainText(cleaned).contains("Please ask Jane about the claim tomorrow."), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_billPayRowWithWebAddress_isPartOfTheSignature() {
        // Revert-check: signOffContainerTail asks isLabeledLinkRow before refusing a line carrying
        // contact details (a www. or https:// value is a contact line, and this label is no
        // name or title, so the row is no contact row either).
        let html = Self.signatureContainerReplyHTML().replacingOccurrences(
            of: "Bill Pay Online: pay.example.com", with: "Pay your bill online: https://pay.example.com"
        )
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
        XCTAssertFalse(plainText(cleaned).contains("Changes in premium payments"), cleaned ?? "")
        XCTAssertFalse(plainText(cleaned).contains("818-555-0100"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_licenseRowAboveABlankLine_isPartOfTheSignature() {
        // Revert-check: the scan's blank-line step admits isSignatureLicenseLine.
        let html = """
        <p>Thanks for the update.</p><div><p>Sincerely,</p><p>Avery Example<br>Senior Account Manager<br>\
        CA Agency License: 0K12345<br><br>Direct: 818-555-0100<br>Email: avery@example.com</p></div>
        """
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
        XCTAssertEqual(plainText(cleaned), "Thanks for the update.\n\nSincerely,\nAvery Example", cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_registrationLineTheAuthorReports_staysAboveTheSignature() {
        // Revert-check: the scan takes license rows only under a sign-off that opens the
        // signature's container (takesLicenseRows); neither message has one.
        let html = """
        <p>I renewed it last week.</p><p>Registration #7ABC123</p><p>Sincerely,</p>\
        <p>John Smith<br>Sales Manager<br>Direct: 555-123-4567<br>Email: john@example.com</p>
        """
        let withSignOff = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
        XCTAssertTrue(plainText(withSignOff).contains("Registration #7ABC123"), withSignOff ?? "")
        let bare = """
        <p>I renewed it last week.<br>Registration #7ABC123<br>John Smith<br>Sales Manager<br>\
        Direct: 555-123-4567<br>Email: john@example.com</p>
        """
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: bare, mode: .quotedAndSignatures)
        XCTAssertTrue(plainText(cleaned).contains("Registration #7ABC123"), cleaned ?? "")
        XCTAssertFalse(plainText(cleaned).contains("john@example.com"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_meetingLinkLabeledOnline_keepsTheTail() {
        // Revert-check: labeledLinkRowWords names payment words only ("online" alone is not one).
        let html = """
        <p>Thanks for the update.</p><div><p>Sincerely,</p><p>Avery Example<br>Senior Account Manager<br>\
        Direct: 818-555-0100<br>Email: avery@example.com<br><br>Online: meet.example.com</p></div>
        """
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
        XCTAssertTrue(plainText(cleaned).contains("Online: meet.example.com"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_paymentLinkInAParagraphOfItsOwn_keepsTheTail() {
        // Revert-check: signOffContainerTail takes a labeled link row only in the contact rows' block.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(afterNotice: "<p class=\"MsoNormal\">Pay online: renew.example.com</p>"),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Pay online: renew.example.com"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_kindWordBeforeRegistration_isNoLicenseRow() {
        // Revert-check: isSignatureLicenseLine takes a kind word ("Broker") only before "license".
        let html = """
        <p>See attached.</p><div><p>Best,</p><p>Sam Example<br>Account Manager<br>Broker registration 2026<br>\
        Direct: 555-123-4567<br>Email: sam@example.com</p></div>
        """
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
        XCTAssertTrue(plainText(cleaned).contains("Broker registration 2026"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_logoBetweenRowsOfAContainerSignature_isRemovedWithIt() {
        // Revert-check: the pre-check's between-rows wordmark allowance in the container path.
        let html = """
        <p>Thanks for the update.</p><div><p>Sincerely,</p><p>Avery Example<br>Senior Account Manager</p>\
        <p><img width="240" height="50" src="cid:logo.png@01DD"></p>\
        <p>Direct: 818-555-0100<br>Email: avery@example.com</p>\
        <p><b>Premiums are due on the first of the month.</b></p></div>
        """
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
        XCTAssertFalse(plainText(cleaned).contains("Premiums are due"), cleaned ?? "")
        XCTAssertFalse(cleaned?.contains("cid:logo.png") ?? true, cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_dateInContainerTailNotice_isNoPhoneNumber() {
        // Revert-check: containsPhoneNumberRun passes over date shapes.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                notice: "<b><span>***Changes in premium payments***<br>Effective 2026-12-11, premiums are paid online at our site.<br></span></b>"
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertFalse(plainText(cleaned).contains("Effective 2026-12-11"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_normalWeightInsideBoldInContainerTail_keepsTheTail() {
        // Revert-check: emphasis(of:) answers false for a font-weight:normal reset, nearest first.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: #"<p class="MsoNormal"><b><span style="font-weight:normal">Please ask Jane about the claim tomorrow.</span></b></p>"#
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Please ask Jane"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_hiddenTextOpeningTheSignatureContainer_isPassedOver() {
        // Revert-check: firstVisibleTextNode passes over hidden elements (isHiddenOrUnrendered).
        let html = Self.signatureContainerReplyHTML().replacingOccurrences(
            of: "<div><p class=\"MsoNormal\"><b><span style=\"font-family",
            with: "<div><span style=\"display:none\">Your policy update</span><p class=\"MsoNormal\"><b><span style=\"font-family"
        )
        XCTAssertTrue(html.contains("display:none"), "the fixture's container opens as expected")
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
        XCTAssertFalse(plainText(cleaned).contains("Changes in premium payments"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_licenseRowWhoseScanMissesTheSignOff_endsTheScan() {
        // Revert-check: the scan's rewind to beforeLicenseRows when it does not reach the sign-off
        // opening the container ("New Plate Info" would otherwise read as a name row).
        let html = """
        <p>Hi Sam,</p><div><p>Thanks,</p><p>Please update the file.</p><p>New Plate Info<br>Registration 7ABC123<br><br>\
        Avery Example<br>Senior Account Manager<br>Direct: 818-555-0100<br>Email: avery@example.com</p></div>
        """
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
        XCTAssertTrue(plainText(cleaned).contains("New Plate Info"), cleaned ?? "")
        XCTAssertTrue(plainText(cleaned).contains("Registration 7ABC123"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_signOffPhraseInContainerTail_isPassedOver() {
        // Revert-check: signOffOpening passes over a sign-off that opens no container.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(afterNotice: "<p class=\"MsoNormal\"><b>Thank you!</b></p>"),
            mode: .quotedAndSignatures
        )
        XCTAssertFalse(plainText(cleaned).contains("Changes in premium payments"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_emphasisTagResetByItsOwnStyle_keepsTheTail() {
        // Revert-check: Emphasis(of:) reads the inline style before the tag
        // (<b style="font-weight:normal">, Google Docs' paste wrapper, is plain).
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: #"<p class="MsoNormal"><b style="font-weight:normal">Please ask Jane about the claim tomorrow.</b></p>"#
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Please ask Jane"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_slantResetInsideBoldNotice_isStillEmphasized() {
        // Revert-check: Emphasis tracks weight and slant apart (a font-style reset leaves the bold).
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                notice: #"<b><span style="font-style:normal">***Changes in premium payments to our customers***<br>Effective immediately, we will no longer contact our customers when premiums are due.<br></span></b>"#
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertFalse(plainText(cleaned).contains("Changes in premium payments"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_twoClauseLineTheAuthorTyped_keepsTheTail() {
        // Revert-check: signOffContainerTail judges plain tail lines by LegalDisclaimerPolicy's run
        // rule (opensDisclaimer, isDisclaimer), not belongsToDisclaimer line by line.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: "<p class=\"MsoNormal\">This is confidential, please delete this message after you review the numbers.</p>"
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("please delete this message after you review"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_plainHardWrappedDisclaimerInContainerTail_isRemoved() {
        // Revert-check: signOffContainerTail joins the lines of one element into a paragraph
        // before asking LegalDisclaimerPolicy.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                notice: "",
                afterNotice: "<p class=\"MsoNormal\">This message is privileged<br>and meant only for the named addressee.<br>Please notify us and destroy all copies.</p>"
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertFalse(plainText(cleaned).contains("This message is privileged"), cleaned ?? "")
        XCTAssertFalse(plainText(cleaned).contains("818-555-0100"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_signOffOpeningANestedNoticeBlock_isPassedOver() {
        // Revert-check: signOffOpening requires a contact row below the sign-off it returns (the
        // nested block's "Thanks," opens a container holding the last line, with no contact row).
        let html = """
        <p>Thanks for the update.</p><div><p>Sincerely,</p><p>Avery Example<br>Senior Account Manager<br>\
        Direct: 818-555-0100<br>Email: avery@example.com</p>\
        <div><p><b>Thanks,</b></p><p><i>Coverage is subject to review by the underwriter.</i></p></div></div>
        """
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
        XCTAssertFalse(plainText(cleaned).contains("Coverage is subject"), cleaned ?? "")
        XCTAssertTrue(plainText(cleaned).contains("Avery Example"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_laterFontWeightDeclarationWins_keepsTheTail() {
        // Revert-check: Emphasis(of:) reads declarations in order, the last winning.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: #"<p class="MsoNormal"><span style="font-weight:bold;font-weight:normal">Call the office about the claim tomorrow.</span></p>"#
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Call the office about the claim tomorrow."), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_authoredSentenceAboveDisclaimerInOneParagraph_keepsTheTail() {
        // Revert-check: signOffContainerTail splits a tail element's lines into paragraphs by
        // LegalDisclaimerPolicy.paragraphTexts (a sentence end, then a capital, starts a new one).
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                notice: "",
                afterNotice: "<p class=\"MsoNormal\">Please keep this confidential.<br>This message is meant only for the named addressee; please notify us and destroy all copies.</p>"
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Please keep this confidential."), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_invoiceLinkTypedInTheContactBlock_keepsTheTail() {
        // Revert-check: isLabeledLinkRow takes a site's address, never a page on it.
        let html = """
        <p>Thanks for the update.</p><div><p>Sincerely,</p><p>Avery Example<br>Senior Account Manager<br>\
        Direct: 818-555-0100<br>Email: avery@example.com<br><br>Pay your invoice here: pay.example.com/inv/4512</p></div>
        """
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
        XCTAssertTrue(plainText(cleaned).contains("pay.example.com/inv/4512"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_wrapperAroundTheWholeMessage_isNoSignatureContainer() {
        // Revert-check: signOffOpening refuses a container holding the message's first visible text.
        let html = """
        <div class="WordSection1"><p>Thanks,</p><p>Kevin Example</p><p>Direct: 818-555-0100</p>\
        <p>kevin@example.com</p><p><b>Heads up: the office is closed Friday.</b></p></div>
        """
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
        XCTAssertTrue(plainText(cleaned).contains("Heads up: the office is closed Friday."), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_phoneNumberWithSlashesInContainerTail_keepsTheTail() {
        // Revert-check: phoneNumberRunPattern joins digits across slashes.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: "<p class=\"MsoNormal\"><b>Call the office at 818/555/0123 before 5 so we can bind the policy.</b></p>"
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("818/555/0123"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_fontFamilyBeginningWithBold_isNoWeight() {
        // Revert-check: Emphasis(of:) reads only the font shorthand's tokens before its size (isFontSizeToken).
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: #"<p class="MsoNormal" style="font: 12px Boldini, serif">Send the form by Friday.</p>"#
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Send the form by Friday."), cleaned ?? "")
        let named = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: #"<p class="MsoNormal" style="font: 12px Bold, serif">Send the form by Friday.</p>"#
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(named).contains("Send the form by Friday."), named ?? "")
    }

    func testRemoveQuotes_signatureMode_paymentRowLinkingToAPage_keepsTheTail() {
        // Revert-check: signOffContainerTail asks isSiteAddress of a labeled payment row's link targets.
        let html = """
        <p>Thanks for the update.</p><div><p>Sincerely,</p><p>Avery Example<br>Senior Account Manager<br>\
        Direct: 818-555-0100<br>Email: avery@example.com<br><br>Pay your bill here: \
        <a href="https://pay.example.com/inv/4512">pay.example.com</a></p></div>
        """
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
        XCTAssertTrue(cleaned?.contains("/inv/4512") ?? false, cleaned ?? "")
        XCTAssertTrue(plainText(cleaned).contains("Pay your bill here"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_phoneNumberWithEnDashesInContainerTail_keepsTheTail() {
        // Revert-check: phoneNumberRunPattern joins digits across Unicode dashes.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: "<p class=\"MsoNormal\"><b>Call the office at 818\u{2013}555\u{2013}0123 before 5.</b></p>"
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("818\u{2013}555\u{2013}0123"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_imageInTheCellBesideTailText_keepsTheSignature() {
        // Revert-check: mediaOnLinesOfTheirOwn reads the cells of one row as one line.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: #"<table><tr><td><b>Pay your bill here:</b></td><td><img width="180" height="40" src="https://pay.example.com/paynow.png"></td></tr></table>"#
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(cleaned?.contains("paynow.png") ?? false, cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_licenseRowBelowTheEmailInTheContactBlock_isPartOfTheSignature() {
        // Revert-check: signOffContainerTail takes isSignatureTailLine before refusing a line in
        // the contact rows' block.
        let html = """
        <p>Thanks for the update.</p><div><p>Sincerely,</p><p>Avery Example<br>Senior Account Manager<br>\
        Direct: 818-555-0100<br>Email: avery@example.com<br>CA Agency License: 0K12345</p>\
        <p><b>Premiums are due on the first of the month.</b></p></div>
        """
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
        XCTAssertEqual(plainText(cleaned), "Thanks for the update.\n\nSincerely,\nAvery Example", cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_inheritedWeightInsideBoldNotice_isStillEmphasized() {
        // Revert-check: Emphasis(of:) leaves font-weight:inherit undecided.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                notice: #"<b><span style="font-weight:inherit">***Changes in premium payments to our customers***<br>Effective immediately, we will no longer contact our customers when premiums are due.<br></span></b>"#
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertFalse(plainText(cleaned).contains("Changes in premium payments"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_strongWithInheritedWeight_keepsTheTail() {
        // Revert-check: Emphasis(of:) hands an inherit weight to the parent, over the tag's own.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: #"<p class="MsoNormal"><strong style="font-weight:inherit">Please ask Jane about the claim tomorrow.</strong></p>"#
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Please ask Jane"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_emphasizedLinkToAPageInContainerTail_keepsTheTail() {
        // Revert-check: signOffContainerTail refuses a tail line whose link targets fail isSiteAddress.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: #"<p class="MsoNormal"><b><a href="https://sign.example.com/sign/abc">Review and sign the renewal</a></b></p>"#
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Review and sign the renewal"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_wordmarkLinkingToAPageInContainerTail_keepsTheSignature() {
        // Revert-check: containsSignatureTailMedia's linkTarget(enclosing:within:) refusal.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                media: #"<a href="https://pay.example.com/inv/4512"><img width="180" height="40" src="https://pay.example.com/button.png"></a>"#
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(cleaned?.contains("/inv/4512") ?? false, cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_byteOrderMarkBeforeTheMessageWrapper_isNoVisibleText() {
        // Revert-check: visibleTextTrimSet's format characters (a byte-order mark before the
        // wrapper made the wrapper look as if it did not hold the message's opening).
        let html = """
        <html><body>\u{FEFF}<div class="WordSection1"><p>Thanks,</p><p>Kevin Example</p><p>Direct: 818-555-0100</p>\
        <p>kevin@example.com</p><p><b>Heads up: the office is closed Friday.</b></p></div></body></html>
        """
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
        XCTAssertTrue(plainText(cleaned).contains("Heads up: the office is closed Friday."), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_secondPostscriptInContainerTail_keepsTheTail() {
        // Revert-check: signOffContainerTail's "P.P.S." refusal.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: "<p class=\"MsoNormal\"><b>P.P.S. The renewal check is in the mail.</b></p>"
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("P.P.S. The renewal check is in the mail."), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_linkWrappingATailBlock_keepsTheTail() {
        // Revert-check: signOffContainerTail's linkTarget(enclosing:within:) climb from the line's
        // element to the container (a link around the whole <p> holds no <a> inside it).
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: #"<a href="https://sign.example.com/doc/4512"><p class="MsoNormal"><b>Review and sign the renewal</b></p></a>"#
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Review and sign the renewal"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_linkWrappingAWordmarkParagraph_keepsTheSignature() {
        // Revert-check: containsSignatureTailMedia's linkBound (the image's enclosing link is
        // looked for up to the container, past its own paragraph). Asserts the image itself: an
        // empty <a> keeps the URL in the output even when the image goes.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                media: "",
                afterNotice: #"<a href="https://pay.example.com/inv/4512"><p class="MsoNormal"><img width="240" height="40" src="https://pay.example.com/button.png"></p></a>"#
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(cleaned?.contains("button.png") ?? false, cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_fontShorthandWithoutASize_isNoWeight() {
        // Revert-check: Emphasis(of:) drops a font shorthand with no size, as a browser does.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: #"<p class="MsoNormal"><span style="font: bold">The office will call you Monday about the claim.</span></p>"#
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("will call you Monday"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_boldWithInheritedFont_keepsTheTail() {
        // Revert-check: Emphasis(of:) reads "font: inherit" before the shorthand's size gate.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: #"<p class="MsoNormal"><b style="font: inherit">The office will call you Monday about the claim.</b></p>"#
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("will call you Monday"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_linkWrappingALicenseRow_keepsTheTail() {
        // Revert-check: signOffContainerTail asks for a page link wrapping the line's block before
        // taking a known footer or license row.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: #"<a href="https://pay.example.com/inv/4512"><p class="MsoNormal">CA License #0A99999</p></a>"#
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("CA License #0A99999"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_stateCodeThatIsAWord_isNoLicenseRow() {
        // Revert-check: isSignatureLicenseLine leaves out the codes that are everyday words.
        let html = """
        <p>See attached.</p><div><p>Best,</p><p>Sam Example<br>Account Manager<br>OK registration 4512<br>\
        Direct: 555-123-4567<br>Email: sam@example.com</p></div>
        """
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
        XCTAssertTrue(plainText(cleaned).contains("OK registration 4512"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_licenseNamingItsJurisdictionOutsideAContainer_endsTheWalk() {
        // Revert-check: isSignatureTailLine admits the jurisdiction form only inSignatureContainer;
        // the walk up from the last line of a message with no signature container keeps the bare
        // form, as before ("CA License 7ABC123" below another driver's details is the author's).
        let html = """
        <p>Thanks for the update.</p><p>Sincerely,</p><p>Avery Example<br>Senior Account Manager<br>\
        Direct: 818-555-0100<br>Email: avery@example.com<br>CA License 7ABC123</p>
        """
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
        XCTAssertTrue(plainText(cleaned).contains("CA License 7ABC123"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_firstPersonNoteInContainerTail_keepsTheTail() {
        // Revert-check: signOffContainerTail refuses a tail line in the first person singular.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: "<p class=\"MsoNormal\"><b>I'm out Dec 24 to Jan 2. Please send the signed form before then.</b></p>"
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Please send the signed form before then."), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_questionInContainerTail_keepsTheTail() {
        // Revert-check: signOffContainerTail refuses a tail line that asks a question.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: "<p class=\"MsoNormal\"><b>Can the renewal wait until January?</b></p>"
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Can the renewal wait until January?"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_imageInAParagraphOfTheCellBesideALabel_keepsTheSignature() {
        // Revert-check: containsSignatureTailMedia walks the own-line test from the enclosing row
        // (enclosingRow(of:within:)), so a label in the next cell's <p> reads beside the image.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: #"<table><tr><td><p><b>Scan to pay your premium:</b></p></td><td><p><img width="240" height="60" src="https://pay.example.com/pay.png"></p></td></tr></table>"#
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(cleaned?.contains("pay.png") ?? false, cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_fontShorthandWithAVariableSize_decidesTheWeight() {
        // Revert-check: isFontSizeToken takes a var() size, so "font: 400 var(…) Arial" is plain.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: #"<p class="MsoNormal"><b style="font: 400 var(--body-size) Arial">Please call the office about the renewal.</b></p>"#
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Please call the office about the renewal."), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_lineAfterABlankLineBelowADisclaimer_keepsTheTail() {
        // Revert-check: signOffContainerTail starts a new disclaimer paragraph at a blank line
        // inside one element.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                notice: "",
                afterNotice: "<p class=\"MsoNormal\">This message is privileged and meant only for the named addressee; please notify us and destroy all copies<br><br>and leave the gate code with the front desk</p>"
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("leave the gate code with the front desk"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_emphasizedNoteInAnotherLanguage_keepsTheTail() {
        // Revert-check: signOffContainerTail asks readsAsEnglish of an emphasized tail line (the
        // voice test knows English alone).
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: "<p class=\"MsoNormal\"><b>Je serai absent jusqu'au 5 janvier.</b></p>"
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Je serai absent"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_fontShorthandWithAKeywordSizeAndLineHeight_decidesTheWeight() {
        // Revert-check: isFontSizeToken reads a size with a line height ("small/1.4").
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: #"<p class="MsoNormal"><b><span style="font: small/1.4 Arial">Please sign the attached by Friday.</span></b></p>"#
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Please sign the attached by Friday."), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_firstPersonPaymentRowInContactBlock_keepsTheTail() {
        // Revert-check: signOffContainerTail asks isInTheAuthorsVoice before taking a labeled
        // payment row.
        let html = """
        <p>Thanks for the update.</p><div><p>Sincerely,</p><p>Avery Example<br>Senior Account Manager<br>\
        Direct: 818-555-0100<br>Email: avery@example.com<br><br>Pay me back: venmo.com</p></div>
        """
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
        XCTAssertTrue(plainText(cleaned).contains("Pay me back: venmo.com"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_wordmarkBetweenRowsLinkingToAPage_keepsTheSignature() {
        // Revert-check: containsSignatureTailMedia's link check for the between-rows allowance in
        // a container's signature (linkBound set).
        let html = """
        <p>Thanks for the update.</p><div><p>Sincerely,</p><p>Avery Example<br>Senior Account Manager</p>\
        <p><a href="https://pay.example.com/inv/4512"><img width="200" height="50" src="https://pay.example.com/paynow.png"></a></p>\
        <p>Direct: 818-555-0100<br>Email: avery@example.com</p>\
        <p><b>Premiums are due on the first of the month.</b></p></div>
        """
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
        XCTAssertTrue(cleaned?.contains("paynow.png") ?? false, cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_emphasizedNoteInSpanish_keepsTheTail() {
        // Revert-check: readsAsEnglish asks for two English function words and leaves out the
        // ones nearby languages share ("no", "a", "in").
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: "<p class=\"MsoNormal\"><b>No estaré en la oficina hasta el 5 de enero.</b></p>"
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("No estaré en la oficina"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_bookmarkAnchorInContainerTail_isNoLink() {
        // Revert-check: signOffContainerTail passes over a link with no target (Word's bookmarks).
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML().replacingOccurrences(
                of: "<i><span>Coverage may not be bound or changed without receiving written confirmation from an authorized representative.</span></i>",
                with: "<i><span><a name=\"_Hlk123\">Coverage may not be bound or changed without receiving written confirmation from an authorized representative.</a></span></i>"
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertFalse(plainText(cleaned).contains("Coverage may not be bound"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_emphasizedNoteInDanish_keepsTheTail() {
        // Revert-check: readsAsEnglish asks a quarter of the words to be English function words.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: "<p class=\"MsoNormal\"><b>Jeg er på ferie under julen, kontakt kontoret for hjælp.</b></p>"
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Jeg er på ferie"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_licenseRowNamingMaineInContainerTail_isPartOfTheSignature() {
        // HONEST SCOPE: holds under either of two rules, footer and license rows taken before the
        // voice test and isInTheAuthorsVoice reading "ME" as no "me"; reverting one alone keeps it.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(afterNotice: "<p class=\"MsoNormal\">Licensed in ME &amp; NH – NPN 1234567</p>"),
            mode: .quotedAndSignatures
        )
        XCTAssertFalse(plainText(cleaned).contains("Changes in premium payments"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_maineInEmphasizedNotice_isNoFirstPerson() {
        // Revert-check: isInTheAuthorsVoice matches "me" and "my" only lowercase or capitalized.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: "<p class=\"MsoNormal\"><b>Serving all of our customers in CA, NV and ME with the same care.</b></p>"
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertFalse(plainText(cleaned).contains("Serving all of our customers"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_longEmphasizedParagraphInContainerTail_keepsTheTail() {
        // Revert-check: signOffContainerTail asks isNoticeSized of an emphasized paragraph (one
        // <p> is one line for the line cap, however long).
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: "<p class=\"MsoNormal\"><b>Please sign and return the attached form by Friday. The office closes at noon that day, so late forms will go out with the next batch.</b></p>"
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Please sign and return the attached form by Friday."), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_modifierLetterApostropheInContainerTail_isFirstPerson() {
        // Revert-check: isInTheAuthorsVoice takes U+02BC as an apostrophe.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: "<p class=\"MsoNormal\"><b>I\u{02BC}ll be out of the office until the 5th, so send any changes to the team.</b></p>"
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("be out of the office"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_hiddenTextOnAWordmarksLine_isNoText() {
        // Revert-check: mediaOnLinesOfTheirOwn passes over hidden elements.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                media: #"<span style="display:none">x</span><img border="0" width="229" height="27" src="cid:image002.png@01DD894B.0711EA30" alt="">"#
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertFalse(plainText(cleaned).contains("Changes in premium payments"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_iconSizedPayButtonInContainerTail_keepsTheSignature() {
        // Revert-check: containsSignatureTailMedia checks a tail image's link before
        // isSignatureOwnedMedia claims an icon-sized linked image.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: #"<p class="MsoNormal"><a href="https://pay.example.com/inv/4512"><img width="100" height="32" alt="Pay now" src="https://pay.example.com/btn.png"></a></p>"#
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(cleaned?.contains("btn.png") ?? false, cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_firstPersonInCapitalsInContainerTail_keepsTheTail() {
        // Revert-check: isInTheAuthorsVoice matches "my" in any case.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.signatureContainerReplyHTML(
                afterNotice: "<p class=\"MsoNormal\"><b>MY OFFICE WILL BE CLOSED UNTIL JAN 2, PLEASE EMAIL THE TEAM</b></p>"
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("MY OFFICE WILL BE CLOSED"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_greetingAsTextInTheWrapper_keepsTheTail() {
        // HONEST SCOPE: a PR review's example (2026-12-12), refused twice over, by
        // holdsMessageOpening and by opensWith (the wrapper's first text node is the greeting).
        let html = """
        <div>Hi Jordan, thanks for the update.<p>Sincerely,</p><p>Avery Example<br>Direct: 818-555-0100<br>\
        Email: avery@example.com</p><p><b>Also, please send the renewal form by Friday.</b></p></div>
        """
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: html, mode: .quotedAndSignatures)
        XCTAssertTrue(plainText(cleaned).contains("please send the renewal form by Friday"), cleaned ?? "")
    }

    // MARK: - Fine print in a signature container's tail (debug package 2026-12-12)

    /// The broker's message as it arrived (debug package 2026-12-12), in Outlook's markup as sent,
    /// with the names, numbers and addresses changed: the notice runs to three sentences in 9pt
    /// under its heading, and the italic coverage disclaimer to two in 8pt. The fixture above
    /// shortened both to one sentence, so the notice-size cap a later review added
    /// (`isNoticeSized`) kept the real signature whole.
    private static func finePrintSignatureReplyHTML(
        opening: String = "Hi Jordan,",
        containerStyle: String = "",
        noticeStyle: String = "font-size:9.0pt;",
        noticeBody: String = "We may have contacted you in the past when a payment was due. &nbsp;Effective immediately, we will no longer contact our customers when premiums are due. &nbsp;You are responsible for making premium payments before the due date to avoid cancellation of your insurance\n policies.",
        disclaimerStyle: String = "font-size:8.0pt;"
    ) -> String {
        """
        <html><head><style><!--
        p.MsoNormal, li.MsoNormal, div.MsoNormal {margin:0in; font-size:12.0pt; font-family:"Aptos",sans-serif;}
        --></style></head>
        <body lang="EN-US" link="blue" vlink="purple" style="word-wrap:break-word">
        <div class="WordSection1">
        <p class="MsoNormal">\(opening)<o:p></o:p></p>
        <p class="MsoNormal"><o:p>&nbsp;</o:p></p>
        <p class="MsoNormal">If I can find you a new policy at a lower cost, would you reconsider?<o:p></o:p></p>
        <p class="MsoNormal"><o:p>&nbsp;</o:p></p>
        <ul style="margin-top:0in" type="disc">
        <li class="MsoNormal" style="mso-list:l0 level1 lfo1"><span style="mso-ligatures:standardcontextual">Are there any pieces worn regularly?<o:p></o:p></span></li></ul>
        <p class="MsoNormal"><o:p>&nbsp;</o:p></p>
        <div\(containerStyle.isEmpty ? "" : " style=\"\(containerStyle)\"")>
        <p class="MsoNormal" style="line-height:15.0pt"><b><span style="font-size:11.0pt;font-family:Roboto"><o:p>&nbsp;</o:p></span></b></p>
        <p class="MsoNormal" style="line-height:15.0pt"><b><span style="font-size:14.0pt;font-family:&quot;Brush Script MT&quot;">Sincerely,<o:p></o:p></span></b></p>
        <p class="MsoNormal" style="mso-margin-top-alt:auto;margin-bottom:6.0pt"><b><span style="font-size:10.5pt;font-family:&quot;Century Gothic&quot;,sans-serif">Avery Example<br>
        </span></b><span style="font-size:9.0pt;font-family:&quot;Century Gothic&quot;,sans-serif">Senior Account Manager | CA License #0A12345<br>
        Personal Lines<br>
        West Division<br>
        <span style="color:#0070C0">CA Agency License:</span> 0K12345<br>
        100 Example Blvd, #300 South<br>
        Springfield, CA 91300<br>
        Direct: 818-555-0100<br>
        Fax: 818-555-0199<br>
        Email: <a href="mailto:avery@example.com"><span style="color:#467886">avery@example.com</span></a><br>
        <br>
        Bill Pay Online: pay.example.com<o:p></o:p></span></p>
        <p class="MsoNormal" style="mso-margin-top-alt:auto;margin-bottom:6.0pt"><b><span style="\(noticeStyle)font-family:&quot;Century Gothic&quot;,sans-serif;color:#3399FF">***Changes in premium payments to our customers***<br>
        \(noticeBody)<br>
        </span></b><span style="font-size:9.0pt;font-family:&quot;Century Gothic&quot;,sans-serif"><br>
        </span><img border="0" width="229" height="27" style="width:2.3833in;height:.2833in" id="Picture_x0020_461993585" src="cid:image002.png@01DD894B.0711EA30" alt="A black background with a black square

        AI-generated content may be incorrect."><span style="font-size:9.0pt;font-family:&quot;Century Gothic&quot;,sans-serif"><o:p></o:p></span></p>
        <p class="MsoNormal" style="mso-margin-top-alt:auto;margin-bottom:6.0pt;vertical-align:baseline">
        <i><span style="\(disclaimerStyle)font-family:&quot;Century Gothic&quot;,sans-serif">Coverage may not be issued, bound, changed, &nbsp;modified, &nbsp;altered, canceled, or terminated without receiving written confirmation thereof from an authorized representative of Example, LLC,
         or applicable insurer. &nbsp;Please contact your Example representative with any questions.
        <o:p></o:p></span></i></p>
        <p class="MsoNormal"><span style="mso-ligatures:standardcontextual"><o:p>&nbsp;</o:p></span></p>
        </div>
        <p class="MsoNormal"><o:p>&nbsp;</o:p></p>
        <div>
        <div style="border:none;border-top:solid #E1E1E1 1.0pt;padding:3.0pt 0in 0in 0in">
        <p class="MsoNormal"><b><span style="font-size:11.0pt;font-family:&quot;Calibri&quot;,sans-serif">From:</span></b><span style="font-size:11.0pt;font-family:&quot;Calibri&quot;,sans-serif"> Jordan Example &lt;jordan@example.test&gt;
        <br>
        <b>Sent:</b> Tuesday, November 24, 2026 11:48 AM<br>
        <b>To:</b> Avery Example &lt;avery@example.com&gt;<br>
        <b>Subject:</b> RE: Policy<o:p></o:p></span></p>
        </div>
        </div>
        <p class="MsoNormal"><o:p>&nbsp;</o:p></p>
        <p class="MsoNormal">Please cancel the policy.<o:p></o:p></p>
        </div>
        </body></html>
        """
    }

    private static let finePrintReplyKept =
        "Hi Jordan,\n\nIf I can find you a new policy at a lower cost, would you reconsider?\n\n" +
        "Are there any pieces worn regularly?\n\nSincerely,\nAvery Example"

    func testRemoveQuotes_signatureMode_finePrintNoticeAndDisclaimerInContainerTail_keepsSignOffAndName() {
        // Revert-check: signOffContainerTail's isFinePrintThroughout alternative to isNoticeSized
        // (the notice's three sentences and the disclaimer's two are past the cap, and every
        // row stays).
        let cleaned = EmailDOMQuoteRemover.removeQuotes(from: Self.finePrintSignatureReplyHTML(), mode: .quotedAndSignatures)
        XCTAssertEqual(plainText(cleaned), Self.finePrintReplyKept, cleaned ?? "")
        XCTAssertFalse(cleaned?.contains("<img") ?? true, "the wordmark goes with the signature")
    }

    func testRemoveQuotes_signatureMode_finePrintInPixels_isFinePrint() {
        // Revert-check: DeclaredFontSize.size reading px.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.finePrintSignatureReplyHTML(noticeStyle: "font-size:11px;", disclaimerStyle: "font-size:10px;"),
            mode: .quotedAndSignatures
        )
        XCTAssertEqual(plainText(cleaned), Self.finePrintReplyKept, cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_twelvePixelNoticeInContainerTail_keepsTheTail() {
        // Revert-check: DeclaredFontSize.isFinePrint's pixel limit (12px is Apple Mail's own text
        // size, though it is 9pt; a PR review's example, 2026-12-12).
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.finePrintSignatureReplyHTML(noticeStyle: "font-size:12px;", disclaimerStyle: "font-size:11px;"),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Changes in premium payments"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_tenPointNoticeInContainerTail_keepsTheTail() {
        // Revert-check: DeclaredFontSize.isFinePrint's point limit (10pt is a person's own text).
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.finePrintSignatureReplyHTML(noticeStyle: "font-size:10.0pt;"), mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Changes in premium payments"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_finePrintMessage_keepsALongBoldParagraphBelowTheSignature() {
        // Revert-check: isFinePrintThroughout's ceiling from the message's opening
        // (messageOpeningSize): a sender who writes in 9pt types a 9pt note below the signature.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.finePrintSignatureReplyHTML(opening: #"<span style="font-size:9.0pt">Hi Jordan,</span>"#),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Changes in premium payments"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_openingInAnUnreadSize_keepsTheTail() {
        // Revert-check: isFinePrintThroughout's refusal under an unread ceiling.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.finePrintSignatureReplyHTML(opening: #"<span style="font-size:small">Hi Jordan,</span>"#),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Changes in premium payments"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_relativeSizeInsideFinePrint_keepsTheTail() {
        // Revert-check: DeclaredFontSize reading a font-size in another unit as unread.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.finePrintSignatureReplyHTML(
                noticeBody: #"We will no longer contact our customers when premiums are due. <span style="font-size:150%">You are responsible for paying before the due date.</span>"#
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Changes in premium payments"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_fontShorthandInsideFinePrint_keepsTheTail() {
        // Revert-check: DeclaredFontSize reading a font shorthand as unread. The shorthand names
        // bold, or it would set the weight to normal and the emphasis test would keep the notice.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.finePrintSignatureReplyHTML(
                noticeBody: #"We will no longer contact our customers when premiums are due. <span style="font:bold 14pt Arial">You are responsible for paying before the due date.</span>"#
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Changes in premium payments"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_sizedFontTagInsideFinePrint_keepsTheTail() {
        // Revert-check: DeclaredFontSize reading a tag that sets a size (<font size>) as unread.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.finePrintSignatureReplyHTML(
                noticeBody: #"We will no longer contact our customers when premiums are due. <font size="5">You are responsible for paying before the due date.</font>"#
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Changes in premium payments"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_importantSizeInsideFinePrint_keepsTheTail() {
        // Revert-check: DeclaredFontSize reading an !important size as unread (a browser shows
        // 14pt here; the later 9pt does not override it).
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.finePrintSignatureReplyHTML(
                noticeBody: #"We will no longer contact our customers when premiums are due. <span style="font-size:14pt !important;font-size:9pt">You are responsible for paying before the due date.</span>"#
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Changes in premium payments"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_commentedSizeInsideFinePrint_keepsTheTail() {
        // Revert-check: DeclaredFontSize reading a style with a CSS comment as unread (a browser
        // applies the 14pt the comment sits in front of).
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.finePrintSignatureReplyHTML(
                noticeBody: #"We will no longer contact our customers when premiums are due. <span style="/**/font-size:14pt">You are responsible for paying before the due date.</span>"#
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Changes in premium payments"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_largerSizeInsideFinePrint_keepsTheTail() {
        // Revert-check: isFinePrintThroughout's walk letting a nearer size decide (the 12pt span
        // inside the 9pt one).
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.finePrintSignatureReplyHTML(
                noticeBody: #"We will no longer contact our customers when premiums are due. <span style="font-size:12.0pt">You are responsible for paying before the due date.</span>"#
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Changes in premium payments"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_finePrintSetOnTheWholeContainer_keepsTheTail() {
        // Revert-check: isFinePrintThroughout's climb stopping at the emphasis bound: a size set
        // on the signature's container says nothing about a paragraph typed inside it.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.finePrintSignatureReplyHTML(containerStyle: "font-size:8.0pt", noticeStyle: "", disclaimerStyle: ""),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Changes in premium payments"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_finePrintPastTheTailLengthBound_keepsTheTail() {
        // Revert-check: signOffContainerTail's maximumFinePrintTailLength bound on the fine-print
        // alternative (without it fine print of any length goes with the signature, an author's
        // whole note typed on in the signature's size among it), and its count over the whole
        // tail (`finePrintLength +=`: the notice here, about 600 characters with its heading, and
        // the 270-character disclaimer are each under the bound and together past it, as a note
        // typed in several paragraphs is; PR 747's reviews, 2026-12-12). The same notice at its
        // real length is removed by the first test above.
        let longNotice = "We may have contacted you in the past when a payment was due. Effective immediately, " +
            "we will no longer contact our customers when premiums are due. You are responsible for making " +
            "premium payments before the due date to avoid cancellation of your insurance policies. Payments " +
            "received after the due date may not be accepted by the insurer, and a policy that has been canceled " +
            "for late payment may not be reinstated. Please review each billing statement when it arrives and " +
            "contact our office with any change of address before the next renewal."
        XCTAssertGreaterThan(longNotice.count, 530)
        XCTAssertLessThan(longNotice.count, 700)
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.finePrintSignatureReplyHTML(noticeBody: longNotice), mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Changes in premium payments"), cleaned ?? "")
        XCTAssertTrue(plainText(cleaned).contains("before the next renewal"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_sizeABrowserReadsOtherwiseInsideFinePrint_keepsTheTail() {
        // A browser shows each sentence large while a looser reading of its style finds 9pt
        // (PR 747's reviews, 2026-12-12). Revert-check, one per row, in DeclaredFontSize: the `!`
        // test on a value (back to "!important"); size(in:)'s digit after the dot; the split that
        // keeps an empty property; closesItsQuotesAndParentheses; the backslash test; the `all`
        // test.
        let styles: [(style: String, why: String)] = [
            ("font-size:14pt ! important;font-size:9pt", "a priority written with a space"),
            ("font-size:14pt;font-size:9.pt", "a number with nothing after its dot, which a browser drops"),
            ("font-size:14pt;:font-size:9pt", "a declaration with no property, which a browser drops"),
            ("font-size:14pt;font-family:'a;font-size:9pt;b'", "a semicolon inside a quoted family"),
            (#"f\6fnt-size:14pt"#, "an escaped property name"),
            ("all:initial", "a size reset without being named"),
        ]
        for (style, why) in styles {
            let cleaned = EmailDOMQuoteRemover.removeQuotes(
                from: Self.finePrintSignatureReplyHTML(
                    noticeBody: "We will no longer contact our customers when premiums are due. " +
                        "<span style=\"\(style)\">You are responsible for paying before the due date.</span>"
                ),
                mode: .quotedAndSignatures
            )
            XCTAssertTrue(plainText(cleaned).contains("Changes in premium payments"), "\(why): \(cleaned ?? "")")
        }
    }

    func testRemoveQuotes_signatureMode_bigTagInsideFinePrint_keepsTheTail() {
        // Revert-check: DeclaredFontSize reading <big> as unread.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.finePrintSignatureReplyHTML(
                noticeBody: "We will no longer contact our customers when premiums are due. <big>You are responsible for paying before the due date.</big>"
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Changes in premium payments"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_finePrintUnderAnElevenPointOpening_keepsSignOffAndName() {
        // Revert-check: isFinePrintThroughout's comparison with the ceiling (`points < $0`).
        // Outlook's usual opening carries its 11pt inline, and the 9pt notice and the 8pt
        // disclaimer are smaller.
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.finePrintSignatureReplyHTML(opening: #"<span style="font-size:11.0pt">Hi Jordan,</span>"#),
            mode: .quotedAndSignatures
        )
        XCTAssertEqual(plainText(cleaned), Self.finePrintReplyKept, cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_twelvePixelOpeningOverANinePointNotice_keepsTheTail() {
        // Revert-check: DeclaredFontSize.inPoints' three quarters of a point to the pixel (12px
        // is 9pt, so the 9pt notice is no smaller than the opening).
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.finePrintSignatureReplyHTML(opening: #"<span style="font-size:12px">Hi Jordan,</span>"#),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Changes in premium payments"), cleaned ?? "")
    }

    func testRemoveQuotes_signatureMode_openingSizedByAnOuterElement_keepsTheTail() {
        // Revert-check: declaredFontSize(enclosing:)'s climb past the element that holds the
        // opening's text (the 9pt is set on the span around it).
        let cleaned = EmailDOMQuoteRemover.removeQuotes(
            from: Self.finePrintSignatureReplyHTML(
                opening: #"<span style="font-size:9.0pt"><span style="color:#1F497D">Hi Jordan,</span></span>"#
            ),
            mode: .quotedAndSignatures
        )
        XCTAssertTrue(plainText(cleaned).contains("Changes in premium payments"), cleaned ?? "")
    }

    // MARK: - Idempotence

    func testRemoveQuotes_isIdempotent() {
        let html = """
        <p>Visible.</p>
        <div class="gmail_quote"><p>Quoted</p></div>
        """
        let pass1 = EmailDOMQuoteRemover.removeQuotes(from: html)
        let pass2 = EmailDOMQuoteRemover.removeQuotes(from: pass1)
        XCTAssertEqual(plainText(pass1), plainText(pass2))
    }
}

/// Seeded bodies for `testVisibleLineLookback_answersAsTheForwardWalk`: lines (`div`, `p`,
/// `li`, `tr`) with and without text, nested and beside tables, inline runs, and hidden
/// elements, closed or left for the parser to close.
private struct LineMarkupGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    private static let pieces: [String] = [
        "<div>", "</div>", "<div>", "</div>", "<p>", "</p>", "<ul>", "<li>", "</li>", "</ul>",
        "<table>", "<tr>", "<td>", "</td>", "</tr>", "</table>", "<span>", "</span>", "<b>", "</b>", "<br>",
        "<div style=\"display:none\">", "<span hidden>", "<p style=\"visibility: hidden\">", "<div class=\"gmail_signature\">",
        "text ", "Thanks,", "Avery Fenwick", "\u{00A0}", " ", "x"
    ]

    mutating func next() -> String {
        let length = 4 + Int(random() % 30)
        var text = ""
        for _ in 0..<length {
            text += Self.pieces[Int(random() % UInt64(Self.pieces.count))]
        }
        return text
    }

    /// SplitMix64.
    private mutating func random() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
