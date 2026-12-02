import XCTest
@testable import esc_chatmail

/// Pins `EmailSenderBaseURLResolver.documentBaseURL(from:html:)`: the sender's site over https,
/// and over http for an email that loads anything over http, which WebKit drops from a document
/// loaded at an https base (measured on macOS 27.2 and the iOS 27.0 simulator, noted on the
/// resolver).
///
/// HONEST SCOPE: these pin the base URL the three web views are given, not WebKit's mixed-content
/// rule itself, which a hosted test cannot show without a non-loopback http server (loopback is a
/// trustworthy origin, so an image there loads at any base). The rule was measured in throwaway
/// probes against a LAN server; `FullEmailReaderWebViewTests` pins that the reader loads at this
/// base.
final class EmailSenderDocumentBaseURLTests: XCTestCase {
    private let signatureWithHTTPLogo = """
    <div>Stephen Sobel</div><div><a href="http://www.example.com/">\
    <img src="http://www.example.com/images/logo.jpg"></a></div>
    """

    // Revert-check: fails if `documentBaseURL` returns `baseURL(from:)` whatever the HTML says
    // (the email's http logo is then drawn as a broken image).
    func testEmailWithAnHTTPImage_loadsAtTheSendersSiteOverHTTP() {
        XCTAssertEqual(
            EmailSenderBaseURLResolver.documentBaseURL(from: "steve@example.com", html: signatureWithHTTPLogo),
            URL(string: "http://example.com/")
        )
    }

    // Revert-check: fails if `documentBaseURL` always answers the http base (every email's
    // `Referer` then changes scheme, the hotlink checks the https base was made for included).
    func testEmailWithOnlySecureImagesAndHTTPLinks_keepsTheHTTPSBase() {
        let html = #"<a href="http://www.example.com/">Site</a><img src="https://cdn.example.com/a.png">"#
        XCTAssertEqual(
            EmailSenderBaseURLResolver.documentBaseURL(from: "news@example.com", html: html),
            URL(string: "https://example.com/")
        )
        XCTAssertEqual(
            EmailSenderBaseURLResolver.documentBaseURL(from: "news@example.com", html: html),
            EmailSenderBaseURLResolver.baseURL(from: "news@example.com")
        )
    }

    func testSenderWithNoUsableDomain_hasNoBaseWhateverTheHTML() {
        for sender in [nil, "no-at-sign", "a@localhost", "a@127.0.0.1", "a@printer", "a@sender.example"] {
            XCTAssertNil(
                EmailSenderBaseURLResolver.documentBaseURL(from: sender, html: signatureWithHTTPLogo),
                String(describing: sender)
            )
        }
    }

    func testHTTPBase_keepsTheSendersHostAndPath() {
        let url = EmailSenderBaseURLResolver.documentBaseURL(from: " Steve@Mail.Example.COM ", html: signatureWithHTTPLogo)
        XCTAssertEqual(url?.scheme, "http")
        XCTAssertEqual(url?.host, "mail.example.com")
        XCTAssertEqual(url?.path, "/")
    }
}
