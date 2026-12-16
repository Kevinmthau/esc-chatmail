import WebKit
import XCTest
@testable import esc_chatmail

/// Loads previews in a real web view as a snapshot does (in no window, wrapped, scaled, with the
/// appearance the wrapped HTML names) and measures the contrast of every piece of text with what
/// is behind it.
///
/// HONEST SCOPE: the contrast is worked out from computed colors, so text over an image is
/// measured against the color under the image. Only the snapshot tests read pixels.
@MainActor
final class HTMLPreviewPageRenderTests: XCTestCase {
    private final class LoadWaiter: NSObject, WKNavigationDelegate {
        var continuation: CheckedContinuation<Void, Error>?

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(.success(())) }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(.failure(error)) }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            finish(.failure(error))
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finish(.failure(URLError(.cannotLoadFromNetwork))) }

        private func finish(_ result: Result<Void, Error>) {
            continuation?.resume(with: result)
            continuation = nil
        }
    }

    private struct Rendered {
        /// The lowest contrast ratio of any text, 1 for text no one can see.
        let worstContrast: Double
        /// What fills the card below a short email, as `rgb(…)`.
        let canvas: String
    }

    private nonisolated static let text = "<p>Hello from Example</p><p>Your statement is ready to read.</p>"

    private func document(head: String = "", body: String = "<body>", _ content: String = text) -> String {
        "<!DOCTYPE html><html><head>\(head)</head>\(body)\(content)</body></html>"
    }

    /// The shapes whose text could not be read in dark mode: a color inherited from the body or set
    /// by a class, over a white card (a sign-in email of 2026-12-16 showed a blank where its code
    /// was); a white card with no text color; dark text with no background.
    ///
    /// Revert-check: `theme` taken from `isDarkMode` alone in `HTMLDisplayWrapper`, the dark
    /// text rule applied to `.light` in `darkModeCSS(for:textColor:)`, and the
    /// `setsPageBackground` guard in `bodyBackgroundCSS`, each fail this.
    func testDarkMode_emailThatSetsColors_isReadable() async throws {
        let card = "<table width=\"100%\" style=\"background:#ffffff\"><tr><td style=\"padding:24px\">\(Self.text)</td></tr></table>"
        let emails = [
            "body color over a white card": document(body: "<body style=\"background:#f6f5f2;color:#111\">", card),
            "class colors": document(
                head: "<style>.card{background:#fff}.text{color:#333}</style>",
                "<div class=\"card\"><p class=\"text\">Hello</p></div>"
            ),
            "white card, no text color": document("<table bgcolor=\"#ffffff\"><tr><td>\(Self.text)</td></tr></table>"),
            "dark text, no background": document("<p style=\"color:#222222\">Hello</p><p>Plain</p>"),
            "old markup": document(body: "<body bgcolor=\"#ffffff\" text=\"#000000\">", "<font color=\"navy\">Hello</font>\(Self.text)"),
            // The wrapper's own body rule beats the attribute and covers a background on `html`.
            "authored dark by the body's attributes": document(body: "<body bgcolor=\"#000000\" text=\"#ffffff\">"),
            "authored dark by attribute and style": document(body: "<body bgcolor=\"#1a1a1a\" style=\"color:#eee\">"),
            "authored dark on the root": document(head: "<style>html{background:#111}body{color:#eee}</style>"),
            "authored dark on :root": document(head: "<style>:root{background:#111;color:#eee}</style>"),
            "a background whose color comes last": document(
                "<div style=\"background:none repeat scroll 0 0 #ffffff\"><p>Hello</p></div>"
            ),
            "a fragment": "<div style=\"color:#222\">\(Self.text)</div>",
            "a dark query that only hides a logo": document(
                head: "<style>body{color:#222}@media (prefers-color-scheme: dark){.logo{display:none}}</style>"
            ),
            "a dark query that themes one button": document(
                head: "<style>body{color:#222}@media (prefers-color-scheme: dark){.button{color:#fff;background:#123}}</style>",
                "\(Self.text)<a class=\"button\">Open</a>"
            ),
            "a dark query that only lightens text": document(
                head: "<style>body{color:#222}@media (prefers-color-scheme: dark){p{color:#fff !important}}</style>"
            )
        ]

        for (name, html) in emails {
            let rendered = try await render(html)
            XCTAssertGreaterThan(rendered.worstContrast, 4.5, name)
        }
    }

    /// An email with no colors keeps the app's dark page and light text.
    ///
    /// Revert-check: `.dark` in `HTMLPreviewPage.inDarkMode(for:)`, and the text rule of
    /// `.dark` in `darkModeCSS(for:textColor:)`; its `inheritedText` for the last shape, where the
    /// text is in none of the elements that rule names.
    func testDarkMode_unstyledEmail_staysOnTheDarkPage() async throws {
        for html in [
            document(),
            Self.text,
            "<html><body><table><tr><td>No doctype</td></tr></table></body></html>",
            "<html><body dir=\"auto\">Typed on a phone<br><h2>A heading</h2><blockquote>Quoted</blockquote></body></html>"
        ] {
            let rendered = try await render(html)
            XCTAssertEqual(rendered.canvas, "rgb(28, 28, 30)", html)
            XCTAssertGreaterThan(rendered.worstContrast, 4.5, html)
        }
    }

    /// An email authored dark keeps its colors, and its background fills the card: it would end
    /// in a band of the light page where the email is shorter than the card.
    ///
    /// Revert-check: `rootBackgroundCSS` returning the theme's color for `.light`.
    func testDarkMode_emailAuthoredDark_fillsItsCard() async throws {
        let rendered = try await render(document(body: "<body style=\"background:#101820;color:#f2f2f2\">"))

        XCTAssertEqual(rendered.canvas, "rgb(16, 24, 32)")
        XCTAssertGreaterThan(rendered.worstContrast, 4.5)
    }

    /// An email's own dark styles are used, with nothing forced over them.
    ///
    /// Revert-checks: `.darkWithOwnStyles` in `HTMLPreviewPage.inDarkMode(for:)`; its case in
    /// `darkModeCSS(for:textColor:)` given the rule of `.dark`, which leaves the `td` white.
    func testDarkMode_emailWithItsOwnDarkStyles_usesThem() async throws {
        let html = document(head: """
        <style>body{background:#ffffff;color:#222222}
        @media (prefers-color-scheme: dark){body{background:#0b1f3a !important;color:#9fd0ff !important}}</style>
        """, "<table><tr><td id=\"cell\">Hello</td></tr></table>")
        let webView = try await load(html, inDarkMode: true)
        let rendered = try await measure(webView)
        let cell = try await webView.evaluateJavaScript("getComputedStyle(document.getElementById('cell')).color") as? String

        XCTAssertEqual(rendered.canvas, "rgb(11, 31, 58)")
        XCTAssertEqual(cell, "rgb(159, 208, 255)")
        XCTAssertGreaterThan(rendered.worstContrast, 4.5)
    }

    /// A web view in no window takes the appearance it is given, whatever the system's is. On iOS
    /// it took the system's until its traits were updated by hand, so a light page in a dark app
    /// still got the email's dark rules.
    ///
    /// Revert-check: `updateTraitsIfNeeded()` in `WKWebView.applyInterfaceStyle(_:)`. One of the
    /// two assertions fails without it, whichever appearance the simulator is in.
    func testWebViewInNoWindow_takesTheAppearanceItIsGiven() async throws {
        for isDark in [true, false] {
            let webView = makeWebView(isDark: isDark)
            try await load("<p>Hello</p>", into: webView)
            let query = try await webView.evaluateJavaScript("matchMedia('(prefers-color-scheme: dark)').matches") as? Bool
            XCTAssertEqual(query, isDark)
        }
    }

    #if os(iOS)
    /// The picture the card shows is opaque and light behind the text, whatever the email leaves
    /// its page: the card under it is dark, and a snapshot with nothing behind its dark text was
    /// read against that. A body made transparent, and a page background set only by rules that do
    /// not apply on the light page, each left nothing.
    ///
    /// Revert-check: `webView.isOpaque = true` in `EmailPreviewSnapshotRenderSession`.
    func testDarkMode_snapshotOfALightPage_isOpaqueBehindTheText() async throws {
        let text = "<p style=\"color:#222222\">Hello</p>"
        let emails = [
            "a transparent body": document(body: "<body style=\"background-color:transparent\">", text),
            "a body with no background": document(head: "<style>body{background:none}</style>", text),
            "a clear color": document(body: "<body style=\"background-color:rgba(0, 0, 0, 0)\">", text),
            "a dark rule for the body alone": document(
                head: "<style>@media (prefers-color-scheme: dark){body{background-color:#111 !important}}</style>", text
            ),
            "a rule for print": document(head: "<style>@media print{body{background:#fff}}</style>", text),
            "a white page": document(body: "<body style=\"background:#ffffff\">", text)
        ]
        for (name, html) in emails {
            let corner = try await snapshotCorner(html)
            XCTAssertEqual(corner[3], 255, "\(name): \(corner)")
            XCTAssertGreaterThan(try XCTUnwrap(corner[0...2].min()), 230, "\(name): \(corner)")
        }
    }

    /// The dark page is there under an email that clears `html` and `body`, as an old CSS reset
    /// does: its white text was on the white WebKit fills an opaque view with.
    ///
    /// Revert-check: `!important` in `HTMLDisplayWrapper.rootBackgroundCSS`.
    func testDarkMode_snapshotOfADarkPage_isDarkBehindTheText() async throws {
        let reset = "<style>html,body,div,p{margin:0;padding:0;border:0;background:transparent}</style>"
        for html in [document(head: reset), document()] {
            let corner = try await snapshotCorner(html)
            XCTAssertEqual(corner[3], 255, "\(corner)")
            XCTAssertLessThan(try XCTUnwrap(corner[0...2].max()), 50, "\(corner)")
        }
    }

    private func snapshotCorner(_ html: String) async throws -> [UInt8] {
        let wrapped = HTMLSanitizerService.shared.wrapHTMLForDisplay(html, isDarkMode: true, displayPurpose: .preview)
        let request = EmailPreviewSnapshotRequest(
            html: wrapped,
            cacheKey: UUID().uuidString,
            containerWidth: 280,
            isDarkMode: HTMLPreviewPage.isDark(wrapped, inDarkMode: true),
            senderEmail: nil,
            message: nil
        )
        return try bottomRightPixel(of: try await renderRetryingWebKitStartupTimeouts(request).image)
    }

    /// Red, green, blue and alpha, premultiplied, of the last pixel: below and beside any text.
    private func bottomRightPixel(of image: PlatformImage) throws -> [UInt8] {
        let cgImage = try XCTUnwrap(image.cgImage)
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(cgImage, in: CGRect(x: 1 - cgImage.width, y: 0, width: cgImage.width, height: cgImage.height))
        return pixel
    }
    #endif

    // MARK: - Rendering

    private func render(_ html: String) async throws -> Rendered {
        try await measure(load(html, inDarkMode: true))
    }

    private func load(_ html: String, inDarkMode: Bool) async throws -> WKWebView {
        let wrapped = HTMLSanitizerService.shared.wrapHTMLForDisplay(html, isDarkMode: inDarkMode, displayPurpose: .preview)
        let webView = makeWebView(isDark: HTMLPreviewPage.isDark(wrapped, inDarkMode: inDarkMode))
        try await load(HTMLPreviewScalingWrapper.wrap(wrapped, scale: 0.5), into: webView)
        return webView
    }

    private func makeWebView(isDark: Bool) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let webView = LayoutAwareWKWebView(frame: CGRect(x: 0, y: 0, width: 280, height: 320), configuration: configuration)
        webView.applyInterfaceStyle(EmailPreviewSnapshotAppearance.userInterfaceStyle(isDarkMode: isDark))
        return webView
    }

    private func load(_ html: String, into webView: WKWebView) async throws {
        let waiter = LoadWaiter()
        webView.navigationDelegate = waiter
        defer { webView.navigationDelegate = nil }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            waiter.continuation = continuation
            webView.loadHTMLString(html, baseURL: nil)
        }
    }

    private func measure(_ webView: WKWebView) async throws -> Rendered {
        let result = try await webView.evaluateJavaScript(Self.measurement) as? [String: Any]
        let values = try XCTUnwrap(result)
        XCTAssertGreaterThan(try XCTUnwrap(values["texts"] as? Int), 0, "Nothing was measured")
        return Rendered(
            worstContrast: try XCTUnwrap(values["worst"] as? Double),
            canvas: try XCTUnwrap(values["canvas"] as? String)
        )
    }

    private static let measurement = """
    (function() {
        function parts(color) { return (color.match(/[\\d.]+/g) || []).map(Number); }
        function isClear(color) { var p = parts(color); return p.length === 4 && p[3] === 0; }
        function luminance(color) {
            var c = parts(color).slice(0, 3).map(function(v) {
                v /= 255;
                return v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4);
            });
            return 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2];
        }
        var root = getComputedStyle(document.documentElement).backgroundColor;
        // A root with no background takes the body's, over the whole canvas.
        var canvas = isClear(root) ? getComputedStyle(document.body).backgroundColor : root;
        function behind(element) {
            for (var node = element; node && node !== document.documentElement; node = node.parentElement) {
                var color = getComputedStyle(node).backgroundColor;
                if (!isClear(color)) { return color; }
            }
            return canvas;
        }
        var worst = 100, texts = 0;
        Array.from(document.body.querySelectorAll('*')).concat(document.body).forEach(function(element) {
            var hasText = Array.from(element.childNodes).some(function(node) {
                return node.nodeType === 3 && node.textContent.trim();
            });
            if (!hasText || !element.getClientRects().length) { return; }
            texts += 1;
            var a = luminance(getComputedStyle(element).color), b = luminance(behind(element));
            worst = Math.min(worst, (Math.max(a, b) + 0.05) / (Math.min(a, b) + 0.05));
        });
        return { worst: worst, texts: texts, canvas: canvas };
    })();
    """
}
