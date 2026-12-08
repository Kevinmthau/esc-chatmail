import XCTest
@testable import esc_chatmail

final class MessageDebugRedactorTests: XCTestCase {
    func testMaskText_lettersAndDigits_masked_restKept() {
        XCTAssertEqual(MessageDebugRedactor().maskText("Hi Ann, call 555-1234!"), "Xx Xxx, xxxx 000-0000!")
    }

    func testRedactAddresses_sameAddress_samePlaceholder() {
        let redactor = MessageDebugRedactor()
        let output = redactor.redactAddresses(in: "From ann@example.com to Bob <bob.smith@mail.example.org>; cc ANN@example.com.")

        XCTAssertEqual(
            output,
            "From redacted-1@example.invalid to Bob <redacted-2@example.invalid>; cc redacted-1@example.invalid."
        )
    }

    func testRedactAddresses_atSignWithoutDomain_isLeftAlone() {
        XCTAssertEqual(MessageDebugRedactor().redactAddresses(in: "@media and a@b"), "@media and a@b")
    }

    func testRedactURL_keepsSchemeExtensionAndContentIDs() {
        let redactor = MessageDebugRedactor()
        XCTAssertEqual(redactor.redactURL("https://cdn.bank.example/u/123/photo.JPG?token=abc"), "https://redacted.invalid/redacted.jpg")
        XCTAssertEqual(redactor.redactURL("cid:logo@x"), "cid:logo@x")
        XCTAssertEqual(redactor.redactURL("#section"), "#section")
        XCTAssertEqual(redactor.redactURL("data:image/png;base64,AAAA"), "data:image/png;base64,REDACTED")
        XCTAssertEqual(redactor.redactURL("mailto:ann@example.com"), "mailto:redacted@example.invalid")
        XCTAssertEqual(redactor.redactURL("//host.example/a"), "//redacted.invalid/redacted")
    }

    /// Markup, CSS and entities survive; text, URLs, addresses and text attributes do not.
    func testRedactHTML_keepsStructure_removesContent() {
        let html = """
            <!DOCTYPE html><html><head><style>.a{background:url('https://x.example/bg.png');color:red}</style></head>\
            <body><!-- note to Ann --><p class="lead" style="background-image:url(https://x.example/i.gif)">Dear Ann &amp; Bob,</p>\
            <a href="https://bank.example/reset?u=ann%40example.com" title="Reset">Reset password</a>\
            <img src="cid:logo@x" alt="Bank logo" srcset="https://x.example/a.png 2x, https://x.example/b.png 3x">\
            <span data-user=ann@example.com>ann@example.com</span><script>var s = "secret";</script></body></html>
            """

        let output = MessageDebugRedactor().redactHTML(html)

        for gone in ["Ann", "Bob", "bank.example", "x.example", "ann@example.com", "Reset", "secret", "logo\""] {
            XCTAssertFalse(output.contains(gone), "\(gone) survived redaction: \(output)")
        }
        for kept in [
            "<!DOCTYPE html>", "<p class=\"lead\"", "&amp;", "cid:logo@x", "color:red",
            "url('https://redacted.invalid/redacted.png')", "https://redacted.invalid/redacted.png 2x",
            "<script>", "</script>", "<span data-user="
        ] {
            XCTAssertTrue(output.contains(kept), "\(kept) was lost: \(output)")
        }
        XCTAssertTrue(output.contains("Xxxx Xxx &amp; Xxx,"), output)
    }

    func testRedactHeaderValue_structuralKept_personalRemoved() {
        let redactor = MessageDebugRedactor()
        XCTAssertEqual(redactor.redactHeaderValue(name: "Subject", value: "Your bank statement"), MessageDebugRedactor.redactedValue)
        XCTAssertEqual(redactor.redactHeaderValue(name: "From", value: "Ann <ann@example.com>"), MessageDebugRedactor.redactedValue)
        XCTAssertEqual(redactor.redactHeaderValue(name: "Content-Transfer-Encoding", value: "base64"), "base64")
        XCTAssertEqual(
            redactor.redactHeaderValue(name: "Content-Type", value: "application/pdf; name=\"Ann tax return.pdf\""),
            "application/pdf; name=\"attachment-1.pdf\""
        )
    }

    /// Revert-check: the `looksLikeURL`/`structuralAttributes` branches and the masking default
    /// in `MessageDebugRedactor.redactAttributeValue`.
    func testRedactHTML_unlistedAttributes_URLsRedactedAndTextMasked() {
        let html = """
            <a href="https://bank.example/r" data-saferedirecturl="https://www.google.com/url?q=https://bank.example/reset?user=ann" \
            ping="https://track.example/p" onclick="alert('Ann Smith')" data-note="call Ann" class="btn">Go</a>
            """

        let output = MessageDebugRedactor().redactHTML(html)

        for gone in ["google.com", "bank.example", "track.example", "user=ann", "Ann", "Smith", "call"] {
            XCTAssertFalse(output.contains(gone), "\(gone) survived redaction: \(output)")
        }
        XCTAssertTrue(output.contains("data-saferedirecturl=\"https://redacted.invalid/redacted\""), output)
        XCTAssertTrue(output.contains("class=\"btn\""), output)
    }

    /// Text inside CDATA, after a stray quote in a tag, or in something that only reads as a
    /// tag is masked, never copied out as a tag or attribute name.
    /// Revert-check: `shownTagName`, `shownAttributeName` and the CDATA branch of `redactHTML`.
    func testRedactHTML_textInsideTagLikeMarkup_isMasked() {
        let html = """
            <![CDATA[Ann Smith 555]]><p class=a "Secret Plans">x</p><John Smith>hi</John>
            """

        let output = MessageDebugRedactor().redactHTML(html)

        for gone in ["Ann", "Smith", "555", "Secret", "Plans", "John"] {
            XCTAssertFalse(output.contains(gone), "\(gone) survived redaction: \(output)")
        }
        XCTAssertTrue(output.hasPrefix("<![CDATA[Xxx Xxxxx 000]]><p class=a"), output)
    }

    /// Revert-check: `MessageDebugRedactor.maskedCharacterReference` in `redactHTML` (copying
    /// every reference as written let text spelt as references through).
    func testRedactHTML_textWrittenAsCharacterReferences_isMasked() {
        let html = "<p>&#1055;&#1088;&#x438; &#106;&#111;&#104;&#110;&#64;x &eacute;&Eacute; 5&nbsp;&amp;&mdash;</p>"

        let output = MessageDebugRedactor().redactHTML(html)

        XCTAssertEqual(output, "<p>Xxx xxxx&#64;x xX 0&nbsp;&amp;&mdash;</p>")
    }

    /// Revert-check: `MessageDebugRedactor.leadingScheme` and the `//` check before it in
    /// `redactURL` (the text before the first `://` used to be copied out as the scheme).
    func testRedactURL_onlyALeadingSchemeIsKept() {
        let redactor = MessageDebugRedactor()
        let protocolRelative = redactor.redactURL("//tracker.example/u/john.smith@corp.com?next=https://x")
        XCTAssertTrue(protocolRelative.hasPrefix("//redacted.invalid/redacted"), protocolRelative)
        for gone in ["tracker", "john", "smith", "next"] {
            XCTAssertFalse(protocolRelative.contains(gone), protocolRelative)
        }
        XCTAssertEqual(redactor.redactURL("Call John Smith at https://x"), "redacted")
        XCTAssertEqual(redactor.redactURL("javascript:alert('John')"), "javascript:redacted")
        XCTAssertEqual(redactor.redactURL("data:text/plain;name=John;base64,AAAA"), "data:text/plain;base64,REDACTED")
    }

    /// A `)` inside a quoted `url()` value is the value's, and a CSS comment is the sender's
    /// text. Revert-check: the quoted branch of `url(` and the `/*` branch in
    /// `MessageDebugRedactor.redactCSS`.
    func testRedactCSS_quotedURLWithParentheses_andComments_areRedacted() {
        let css = "a{background:url('data:image/svg+xml,%3Csvg fill=%22rgb(0,0,0)%22%3EJohn Smith 555%3C/svg%3E')}/* For Jane Doe */"

        let output = MessageDebugRedactor().redactCSS(css)

        XCTAssertEqual(output, "a{background:url('data:image/svg+xml,REDACTED')}/* Xxx Xxxx Xxx */")
    }

    func testRedactHTML_unknownNamespacePrefix_isMasked() {
        let output = MessageDebugRedactor().redactHTML("<o:p></o:p><Re:Invoice4411>")
        XCTAssertTrue(output.hasPrefix("<o:p></o:p>"), output)
        XCTAssertFalse(output.contains("Invoice") || output.contains("Re:"), output)
    }

    /// Revert-check: `redactContentID` on the other parameters in
    /// `MessageDebugRedactor.redactFilenameParameters`, and `redactAddresses` on `#` in `redactURL`.
    func testRedaction_addressInAStartParameterOrAnAnchor_isReplaced() {
        let redactor = MessageDebugRedactor()
        let header = redactor.redactHeaderValue(
            name: "Content-Type",
            value: "multipart/related; boundary=\"B\"; start=\"<part1.x@johns-macbook.local>\""
        )
        XCTAssertFalse(header.contains("johns-macbook"), header)
        XCTAssertTrue(header.contains("boundary=\"B\""), header)
        XCTAssertEqual(redactor.redactURL("#jane.doe@corp.example"), "#redacted-2@example.invalid")
        XCTAssertEqual(redactor.redactURL("#section-2"), "#section-2")
    }

    /// Text swallowed by a missing closing quote, or after an unclosed `<style>`, is masked.
    /// Revert-check: the markup test on structural values in `redactAttributeValue`, and the
    /// `foundClose != nil` condition in `redactHTML`.
    func testRedactHTML_malformedQuoteOrUnclosedStyle_masksTheText() {
        let redactor = MessageDebugRedactor()
        let quote = redactor.redactHTML("<td class=\"cell>Dear John Smith 4411</td><td class=\"x\">")
        XCTAssertFalse(quote.contains("John") || quote.contains("4411"), quote)

        let style = redactor.redactHTML("<style>p{color:red}<p>Dear John, SSN 1234</p>")
        XCTAssertFalse(style.contains("John") || style.contains("1234"), style)
        XCTAssertTrue(style.hasPrefix("<style>"), style)
    }

    /// Revert-check: the quoted-string branch of `MessageDebugRedactor.redactCSS`.
    func testRedactCSS_quotedURLOutsideURLFunction_isRedacted() {
        let output = MessageDebugRedactor().redactCSS(
            "a{background-image:-webkit-image-set('https://track.example.com/open?uid=8812' 1x);font-family:'Helvetica Neue'}"
        )
        XCTAssertFalse(output.contains("track.example") || output.contains("8812"), output)
        XCTAssertTrue(output.contains("'https://redacted.invalid/redacted' 1x"), output)
        XCTAssertTrue(output.contains("'Helvetica Neue'"), output)
    }
}
