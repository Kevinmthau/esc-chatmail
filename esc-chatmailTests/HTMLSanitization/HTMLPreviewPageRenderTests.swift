import WebKit
import XCTest
@testable import esc_chatmail

/// Loads previews in a real web view as a snapshot does (in no window, wrapped, scaled, with the
/// appearance the wrapped HTML names), and the full reader's page in the reader's own web view, and
/// measures the contrast of every piece of text with what is behind it.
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
    /// text rule applied to `.light` in `darkModeCSS(for:textColor:)`, and `keepsEmailPage`
    /// false, each fail this.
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
            "a fragment authored dark on the root": "<style>html{background:#111;color:#eee}</style>\(Self.text)",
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

    /// An email that sets its own dark page is drawn on it in the light app and in the reader, as
    /// in a browser, to the end of the card or the screen. The wrapper's own rules beat a `bgcolor`
    /// attribute and covered a background on `html`: white text was 1.00:1 in the reader, whatever
    /// the appearance, and 1.12:1 in a light preview (measured 2026-12-16).
    ///
    /// Revert-checks, in `HTMLDisplayWrapper`: `keepsEmailPage` asked for `darkModePage == .light`
    /// alone; its part in the `nil` case of `rootBackgroundCSS`, which leaves the white below the
    /// email; its part in the partial template's `color`, which leaves the fragment black on black.
    func testLightPages_emailAuthoredDark_isDrawnOnItsOwnPage() async throws {
        let cell = "<table width=\"100%\"><tr><td>Your statement is ready to read.</td></tr></table>"
        let quirks = "<!DOCTYPE HTML PUBLIC \"-//W3C//DTD HTML 4.01 Transitional//EN\">"
        let emails = [
            "the body's attributes": document(body: "<body bgcolor=\"#111111\" text=\"#ffffff\">"),
            "attribute and style": document(body: "<body bgcolor=\"#111111\" style=\"color:#eee\">"),
            "a table in quirks mode": "\(quirks)<html><body bgcolor=\"#111111\" style=\"color:#eee\">\(cell)</body></html>",
            "a rule for the root": document(head: "<style>html{background:#111}body{color:#eee}</style>"),
            "a rule for :root": document(head: "<style>:root{background:#111;color:#eee}</style>"),
            "a style on the root": "<!DOCTYPE html><html style=\"background:#111\"><body style=\"color:#eee\">\(Self.text)</body></html>",
            "a style on the body": document(body: "<body style=\"background:#111;color:#eee\">"),
            "a rule for the body": document(head: "<style>body{background:#111;color:#eee}</style>"),
            "a fragment with a body tag": "<body bgcolor=\"#111111\" text=\"#ffffff\">\(Self.text)</body>",
            "a fragment with a rule for the root": "<style>html{background:#111;color:#eee}</style>\(Self.text)"
        ]

        for surface in [Surface.lightPreview, .reader] {
            for (name, html) in emails {
                let rendered = try await render(html, on: surface)
                XCTAssertGreaterThan(rendered.worstContrast, 4.5, "\(name), \(surface)")
                XCTAssertEqual(rendered.canvas, "rgb(17, 17, 17)", "\(name), \(surface)")
            }
        }
    }

    /// What the user writes over an email that paints its page: a forward's note and header, a
    /// reply's text and "wrote:" line. With no colors of their own they were dark on a page painted
    /// dark (1.32:1), and with colors only inherited from a box, white on the box where the original
    /// has a rule for the element (1.00:1 over Postmark's dark block). The threshold is under the
    /// link's blue on white, 4.02:1.
    ///
    /// The reader on iOS makes a link of each address and phone number in that text shortly after the
    /// page has loaded. Such a link is no element of the app's: in the original's link color it was
    /// 1.16:1 on the box, and a measurement made too soon missed it (main's CI run failed on it once,
    /// after the pull request's own had passed).
    ///
    /// Revert-checks: `needsItsOwnColors`, `boxClass` and `linkRule` in `MessageFormatBuilder` and
    /// `MimeBuilder+Reply`; in `TextOverOriginalPage`, each element of `colored`, and each
    /// declaration and `!important` of it and of `linkRule`, but for the background of the app's own
    /// links, which `linkRule` takes away as well; its class written twice; and
    /// `OriginalBodyStart.index(in:)` finding the first `<body` of the text.
    func testEverySurface_whatTheUserWritesOverAPaintedPage_isReadable() async throws {
        let cell = "<table bgcolor=\"#ffffff\"><tr><td style=\"color:#555555 !important\">Your statement is ready.</td></tr></table>"
        let originals = [
            "dark by an attribute": document(body: "<body width=\"100%\" bgcolor=\"#222222\" style=\"margin: 0;\">", cell),
            "a dark block": document(
                head: "<style>body{background-color:#F4F4F7;color:#51545E} p{color:#51545E} @media (prefers-color-scheme: dark)"
                    + "{body{background-color:#333333 !important;color:#FFF !important} p,div,strong,a{color:#FFF !important}}</style>",
                "<p>Your statement is ready.</p>"
            ),
            "a rule for each element": document(
                head: "<style>body{background:#111;color:#eee} p{color:#eee} div{color:#eee;background:#111 !important} strong,a{color:#eee !important}</style>",
                "<p>Your statement is ready.</p>"
            ),
            // Not in the one above: a link with both of the original's colors would be readable.
            "a background for links": document(
                head: "<style>body{background:#111;color:#eee} a{background:#06c !important}</style>", "<p>Your statement is ready.</p>"
            ),
            "a stronger rule for links": document(
                head: "<style>body{background:#111;color:#eee} html body.mail a:link{color:#eee !important}</style>",
                body: "<body class=\"mail\">", "<p>Your statement is ready.</p>"
            ),
            // The reader finds no links where the text went into the first tag's comment.
            "a body opened twice": TwoBodyTagsEmail.html(bodyStyle: "background:#111;color:#eee")
        ]
        let builder = MessageFormatBuilder(authSession: .shared)
        let notes = [
            "one paragraph": "See below, or call (212) 555-0142",
            "two and a link": "See below, or call (212) 555-0142.\n\nMore at https://example.com/statement"
        ]

        for (name, original) in originals {
            let forwarded = try XCTUnwrap(builder.formatForwardedMessage(.init(
                id: UUID().uuidString, subject: "Statement", internalDate: Date(), sender: .init(email: "bank@example.com", displayName: "Bank"),
                bodyText: "Your statement", snippet: nil, originalHTML: original, to: [], cc: []
            )).htmlBody)
            for (length, note) in notes {
                let sent = [
                    "forward": builder.buildFinalHTMLForForward(userContent: note, forwardedHTML: forwarded),
                    "reply": MimeBuilder.formatReplyHTMLBody(body: note, originalMessage: QuotedMessage(
                        senderName: nil, senderEmail: "bank@example.com", date: Date(), body: "Your statement", originalHTML: original
                    ))
                ]
                for (kind, html) in sent {
                    for surface in [Surface.lightPreview, .darkPreview, .reader] {
                        let shape = "\(kind) over \(name), \(length), \(surface)"
                        let shown = try await webView(showing: html, on: surface)
                        // The note's phone number, and the sender's address in the header or the "wrote:" line.
                        if surface == .reader { try await waitForDetectedLinks(2, in: shown, shape) }
                        let contrast = try await measure(shown).worstContrast
                        XCTAssertGreaterThan(contrast, 3.9, shape)

                        guard note.contains("https") else { continue }
                        let linkColor = try await shown.evaluateJavaScript(
                            "getComputedStyle(document.querySelector('a[href^=\"https://example.com\"]')).color"
                        ) as? String
                        XCTAssertEqual(linkColor, kind == "forward" ? "rgb(0, 122, 255)" : "rgb(11, 87, 208)", shape)
                    }
                }
            }
        }
    }

    /// A page painted with a picture keeps the wrapper's color on the root of a preview: a body's
    /// background moves to the canvas where the root has none, and the preview's scaling does not
    /// shrink that, so the picture was drawn at twice its size under the text.
    ///
    /// Revert-check: `paintsPageWithAPicture` in `HTMLDisplayWrapper.rootBackgroundCSS`.
    func testPreviews_pagePaintedWithAPicture_staysOnTheBody() async throws {
        let emails = [
            "a style": document(body: "<body style=\"background:#f4f4f4 url(https://example.invalid/a.png) no-repeat center top\">"),
            "a rule": document(head: "<style>body{background-color:#f4f4f4;background-image:linear-gradient(#fff,#eee)}</style>"),
            "an attribute": document(body: "<body bgcolor=\"#f4f4f4\" background=\"https://example.invalid/a.png\">")
        ]
        for (name, html) in emails {
            for surface in [Surface.lightPreview, .darkPreview] {
                let canvas = try await render(html, on: surface).canvas
                XCTAssertEqual(canvas, "rgb(242, 242, 247)", "\(name), \(surface)")
            }
            let canvas = try await render(html, on: .reader).canvas
            XCTAssertEqual(canvas, "rgb(244, 244, 244)", name)
        }
    }

    /// An email that gives a light page no background keeps the app's, in the light app and in the
    /// reader: one set for the dark or for print alone is none there, and neither is a clear one.
    ///
    /// Revert-checks: `keepsEmailPage` always true; `withoutBlocksForOtherPages` and the clear color
    /// of `pageBackgroundValue` in `HTMLPreviewPage`.
    func testLightPages_emailWithNoPageBackground_keepsTheAppsPage() async throws {
        let emails = [
            "no colors": document(),
            "a fragment": Self.text,
            "a white card": document("<table bgcolor=\"#ffffff\"><tr><td>\(Self.text)</td></tr></table>"),
            "a transparent body": document(body: "<body style=\"background-color:transparent\">"),
            "a clear body": document(body: "<body style=\"background-color:rgba(0, 0, 0, 0)\">"),
            "a dark rule for the body alone": document(
                head: "<style>@media (prefers-color-scheme: dark){body{background-color:#111 !important}}</style>"
            ),
            "a rule for print": document(head: "<style>@media print{body{background:#fff}}</style>")
        ]

        for surface in [Surface.lightPreview, .reader] {
            for (name, html) in emails {
                let rendered = try await render(html, on: surface)
                XCTAssertGreaterThan(rendered.worstContrast, 4.5, "\(name), \(surface)")
                let page = surface == .lightPreview ? "rgb(242, 242, 247)" : "rgb(255, 255, 255)"
                XCTAssertEqual(rendered.canvas, page, "\(name), \(surface)")
            }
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
    /// read against that. A body made transparent, and a page background set only by a rule that
    /// does not apply, each leave nothing.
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
            "a rule for a class the body lacks": document(head: "<style>body.night{background:#111}</style>", text),
            "a white page": document(body: "<body style=\"background:#ffffff\">", text)
        ]
        for (name, html) in emails {
            let corner = try await snapshotCorner(html)
            XCTAssertEqual(corner[3], 255, "\(name): \(corner)")
            XCTAssertGreaterThan(try XCTUnwrap(corner[0...2].min()), 230, "\(name): \(corner)")
        }
    }

    /// The same in a light app, where the page is left to the email as well: the picture is the
    /// email's dark page to its last pixel, and white where the email's page rule does not apply.
    ///
    /// Revert-check: `keepsEmailPage` asked for `darkModePage == .light` alone, and
    /// `webView.isOpaque = true` in `EmailPreviewSnapshotRenderSession`.
    func testLightMode_snapshotOfAPageLeftToTheEmail_isOpaque() async throws {
        let dark = try await snapshotCorner(document(body: "<body bgcolor=\"#111111\" text=\"#ffffff\">"), inDarkMode: false)
        XCTAssertEqual(dark[3], 255, "\(dark)")
        XCTAssertLessThan(try XCTUnwrap(dark[0...2].max()), 50, "\(dark)")

        let none = try await snapshotCorner(document(head: "<style>body.night{background:#111}</style>"), inDarkMode: false)
        XCTAssertEqual(none[3], 255, "\(none)")
        XCTAssertGreaterThan(try XCTUnwrap(none[0...2].min()), 230, "\(none)")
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

    private func snapshotCorner(_ html: String, inDarkMode: Bool = true) async throws -> [UInt8] {
        let wrapped = HTMLSanitizerService.shared.wrapHTMLForDisplay(html, isDarkMode: inDarkMode, displayPurpose: .preview)
        let request = EmailPreviewSnapshotRequest(
            html: wrapped,
            cacheKey: UUID().uuidString,
            containerWidth: 280,
            isDarkMode: HTMLPreviewPage.isDark(wrapped, inDarkMode: inDarkMode),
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

    private enum Surface {
        case darkPreview, lightPreview, reader
    }

    private func render(_ html: String, on surface: Surface = .darkPreview) async throws -> Rendered {
        try await measure(webView(showing: html, on: surface))
    }

    private func webView(showing html: String, on surface: Surface) async throws -> WKWebView {
        switch surface {
        case .darkPreview: return try await load(html, inDarkMode: true)
        case .lightPreview: return try await load(html, inDarkMode: false)
        case .reader: return try await loadReader(html)
        }
    }

    /// Waits until the reader has made `count` links of its own, which it does after `didFinish`.
    /// The Mac has no data detectors (`applyFullReaderMediaAndDataDetectorSettings`).
    private func waitForDetectedLinks(_ count: Int, in webView: WKWebView, _ message: String) async throws {
        #if os(iOS)
        let deadline = Date().addingTimeInterval(20)
        var found = 0
        while found < count {
            guard Date() < deadline else { return XCTFail("\(found) of \(count) links detected: \(message)") }
            try await Task.sleep(nanoseconds: 20_000_000)
            found = try await webView.evaluateJavaScript(
                "document.querySelectorAll('a[x-apple-data-detectors]').length"
            ) as? Int ?? 0
        }
        #endif
    }

    /// The reader's own web view and settings, on the sanitizing and wrapping of its open path
    /// (`HTMLContentLoader.wrappedHTMLIfMeaningful`). It draws one page in both appearances.
    private func loadReader(_ html: String) async throws -> WKWebView {
        let sanitizer = HTMLSanitizerService.shared
        let safe = sanitizer.sanitizeOriginalReaderURLs(sanitizer.removeOriginalReaderActiveMarkupAndEventHandlers(html))
        func wrap(inDarkMode: Bool) -> String {
            sanitizer.wrapSanitizedHTMLForDisplay(
                safe, isDarkMode: inDarkMode, displayPurpose: .original, headSerialization: .stringOnly
            )
        }
        let wrapped = wrap(inDarkMode: false)
        XCTAssertEqual(wrapped, wrap(inDarkMode: true))
        let webView = LayoutAwareWKWebView(
            frame: CGRect(x: 0, y: 0, width: 390, height: 700),
            configuration: FullInteractiveEmailWebView.makeConfiguration(cidHandler: CIDSchemeHandler(message: nil))
        )
        FullInteractiveEmailWebView.applySettings(to: webView)
        FullInteractiveEmailWebView.applyBackgroundAppearance(to: webView)
        try await load(wrapped, into: webView)
        return webView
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
