import XCTest
@testable import esc_chatmail

/// Pins which `http://` URLs `EmailInsecureSubresourceScan` reads as a subresource the web view
/// loads (and so `EmailSenderBaseURLResolver.documentBaseURL` loads the email at an http base).
///
/// Revert-check: each positive case fails if `isSubresourceContext` answers false (the reader then
/// keeps the https base, where WebKit drops the image); each negative case fails if it answers
/// true for every `http://` (a newsletter that only links over http loses its https `Referer`).
/// Both were reverted on their own.
final class EmailInsecureSubresourceScanTests: XCTestCase {
    func testImageSource_quotedUnquotedAndUppercase_isASubresource() {
        assertSubresource(#"<img src="http://www.example.com/logo.png">"#)
        assertSubresource(#"<img src='http://www.example.com/logo.png'>"#)
        assertSubresource(#"<img src=http://www.example.com/logo.png>"#)
        assertSubresource(#"<IMG SRC = "HTTP://WWW.EXAMPLE.COM/LOGO.PNG">"#)
        assertSubresource(#"<img alt="" src="http://www.example.com/logo.png" width="96">"#)
    }

    /// The case seen in the app: a Gmail signature whose logo links to the sender's site.
    func testGmailSignatureLogoInsideALink_isASubresource() {
        let html = """
        <div dir="ltr" class="gmail_signature"><div>Stephen Sobel</div>\
        <div><a href="http://www.example.com/" target="_blank">\
        <img src="http://www.example.com/images/logo.jpg"><br></a></div></div>
        """
        assertSubresource(html)
    }

    func testOtherFetchingAttributes_areSubresources() {
        assertSubresource(#"<table background="http://www.example.com/bg.gif">"#)
        assertSubresource(#"<video poster="http://www.example.com/poster.jpg"></video>"#)
        assertSubresource(#"<img srcset="http://www.example.com/a.png 2x">"#)
        assertSubresource(#"<v:fill type="tile" src="http://www.example.com/bg.gif" />"#)
    }

    func testCSSURL_inStyleAttributeAndStyleSheet_isASubresource() {
        assertSubresource(#"<td style="background-image:url(http://www.example.com/bg.png)">"#)
        assertSubresource(#"<td style="background: url( 'http://www.example.com/bg.png' )">"#)
        assertSubresource(#"<td style="background-image:url(&quot;http://www.example.com/bg.png&quot;)">"#)
        assertSubresource("<style>@font-face { src: url(\"http://fonts.example.com/a.woff\"); }</style>")
        assertSubresource(#"<div style="background-image: -webkit-image-set('http://www.example.com/a.png' 1x)">"#)
    }

    func testLinksNamespacesDoctypeAndText_areNotSubresources() {
        assertNotSubresource(#"<a href="http://www.example.com/">Our site</a>"#)
        assertNotSubresource(#"<a HREF = 'http://www.example.com/'>Our site</a>"#)
        assertNotSubresource(#"<html xmlns="http://www.w3.org/1999/xhtml" xmlns:v="urn:schemas-microsoft-com:vml">"#)
        assertNotSubresource(
            #"<!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.0 Transitional//EN" "http://www.w3.org/TR/xhtml1/DTD/xhtml1-transitional.dtd">"#
        )
        assertNotSubresource("<p>Visit http://www.example.com/ for details</p>")
        assertNotSubresource(#"<blockquote cite="http://www.example.com/post">"#)
        assertNotSubresource(#"<img data-src="http://www.example.com/lazy.png" src="https://cdn.example.com/a.png">"#)
        assertNotSubresource(#"<image xlink:href="http://www.example.com/a.svg">"#)
    }

    func testSecureAndOtherSchemes_areNotSubresources() {
        assertNotSubresource(#"<img src="https://www.example.com/logo.png">"#)
        assertNotSubresource(#"<img src="cid:image001.png@01DA">"#)
        assertNotSubresource(#"<img src="//www.example.com/logo.png">"#)
        assertNotSubresource(#"<img src="data:image/png;base64,AAAA">"#)
        assertNotSubresource("")
        assertNotSubresource("http:/")
    }

    func testURLAtTheStartOfTheHTML_isNotASubresource() {
        assertNotSubresource("http://www.example.com/logo.png")
    }

    /// The look-back is bounded, so a context farther than `maximumLookbehind` bytes away is not
    /// read: the scan stays linear whatever whitespace a sender puts there.
    func testContextPastTheLookbehind_isNotRead() {
        let padding = String(repeating: " ", count: EmailInsecureSubresourceScan.maximumLookbehind)
        assertNotSubresource("<img src=\(padding)\"http://www.example.com/logo.png\">")
        assertSubresource("<img src=  \"http://www.example.com/logo.png\">")
    }

    /// A body of many URLs answers at the first image and reads each link's context once.
    func testManyLinksThenAnImage_findsTheImage() {
        let links = String(repeating: #"<a href="http://www.example.com/">x</a>"#, count: 5_000)
        assertNotSubresource(links)
        assertSubresource(links + #"<img src="http://www.example.com/logo.png">"#)
    }

    private func assertSubresource(_ html: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(EmailInsecureSubresourceScan.referencesInsecureSubresource(in: html), html, file: file, line: line)
    }

    private func assertNotSubresource(_ html: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(EmailInsecureSubresourceScan.referencesInsecureSubresource(in: html), html, file: file, line: line)
    }
}
