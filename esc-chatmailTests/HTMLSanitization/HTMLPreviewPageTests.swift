import XCTest
@testable import esc_chatmail

/// Which page a preview is drawn on in dark mode (`HTMLPreviewPage`). What the text then looks
/// like is measured in a web view (`HTMLPreviewPageRenderTests`).
final class HTMLPreviewPageTests: XCTestCase {
    /// Revert-check: the `setsTextColor(html) || setsBackground(html)` guard in
    /// `HTMLPreviewPage.inDarkMode(for:)`.
    func testInDarkMode_emailThatSetsNoColor_takesTheDarkPage() {
        for html in [
            "<p>Hello</p>",
            "<html><body style=\"margin:0;font-family:Arial\"><p>Hello</p></body></html>",
            "<p style=\"border-color:#ccc;border:1px solid #ddd\">Hello</p>",
            "<style>a{color:inherit !important} td{background:none;background-color:transparent}</style><p>Hello</p>",
            "<p style=\"caret-color: rgb(0, 0, 0)\">Hello</p>",
            "<p style=\"background:transparent none repeat scroll 0% 0%\">Hello</p>",
            "<p style=\"background-image: none\">Hello</p>",
            "<a href=\"https://example.com/?color=red&text=1\">Hello</a>"
        ] {
            XCTAssertEqual(HTMLPreviewPage.inDarkMode(for: html), .dark, html)
        }
    }

    func testInDarkMode_emailThatSetsAColor_takesTheLightPage() {
        for html in [
            "<body style=\"color:#111\"><p>Hello</p></body>",
            "<p style=\"COLOR : black\">Hello</p>",
            "<style>.text { color: #333 }</style><p class=\"text\">Hello</p>",
            "<div style='background-color:rgb(255,255,255)'>Hello</div>",
            "<table bgcolor=\"#ffffff\"><tr><td>Hello</td></tr></table>",
            "<table BGCOLOR=ffffff><tr><td>Hello</td></tr></table>",
            "<p style=\"background: none repeat scroll 0 0 #fff\">Hello</p>",
            "<p style=\"background:0px 0px/cover url(card.png)\">Hello</p>",
            "<p style=\"background-image:url(card.png)\">Hello</p>",
            "<table background=\"card.png\"><tr><td>Hello</td></tr></table>",
            "<font color=\"navy\">Hello</font>",
            "<body text=\"#000000\">Hello</body>"
        ] {
            XCTAssertEqual(HTMLPreviewPage.inDarkMode(for: html), .light, html)
        }
    }

    /// Only a block that sets the page's own text and background is a dark design: templates carry
    /// the media query to swap a logo or recolor a button, and the rest of those emails keeps its
    /// light colors.
    ///
    /// Revert-check: either `matches` in `HTMLPreviewPage.bringsDarkStyles`, and each of its two
    /// conditions on the query.
    func testInDarkMode_ownDarkStyles_countOnlyWithTextAndBackground() {
        func page(_ darkRules: String, query: String = "(prefers-color-scheme: dark)") -> HTMLPreviewPage {
            HTMLPreviewPage.inDarkMode(for: """
            <style>body{background:#fff;color:#222} @media \(query) { \(darkRules) } .after{background:#eee;color:#111}</style><p>Hello</p>
            """)
        }

        XCTAssertEqual(page("body{background:#111 !important;color:#eee !important}"), .darkWithOwnStyles)
        XCTAssertEqual(page("html, body { background-color: #111 } .x{} body.dark , td { color: #eee }"), .darkWithOwnStyles)
        XCTAssertEqual(page("BODY{color:#eee;background-color:#111}", query: "screen and (PREFERS-COLOR-SCHEME:dark)"), .darkWithOwnStyles)
        XCTAssertEqual(page(".button{color:#fff;background:#123}"), .light)
        XCTAssertEqual(page("body p{color:#eee;background:#111}"), .light)
        XCTAssertEqual(page(".body{color:#eee;background:#111}"), .light)
        XCTAssertEqual(page("body{background:#111} .button{color:#fff}"), .light)
        XCTAssertEqual(page("body{color:#eee} .button{background:#111}"), .light)
        XCTAssertEqual(page("body{border-color:#111;background-image:none;margin:0}"), .light)
        XCTAssertEqual(page(".logo{display:none}"), .light)
        XCTAssertEqual(page("a{color:#9cf !important}"), .light)
        XCTAssertEqual(page(".b{background:#111}"), .light)
        XCTAssertEqual(page("body{color:#111;background:#fff}", query: "(prefers-color-scheme: light)"), .light)
        // It may not hold at a preview's width, and then the dark page has the light design on it.
        let dark = "body{background:#111;color:#eee}"
        XCTAssertEqual(page(dark, query: "(prefers-color-scheme: dark) and (min-width: 600px)"), .light)
        XCTAssertEqual(page(dark, query: "only screen and (min-width: 600px) and (prefers-color-scheme: dark)"), .light)
        XCTAssertEqual(page(dark, query: "not all and (prefers-color-scheme: dark)"), .light)
        XCTAssertEqual(page(dark, query: "only screen and (prefers-color-scheme: dark)"), .darkWithOwnStyles)
    }

    /// Revert-check: either pattern in `HTMLPreviewPage.setsPageBackground`; for the blocks and the
    /// clear colors, `withoutBlocksForOtherPages`, each part of `isForAnotherPage`, and the
    /// lookahead of `pageBackgroundValue`.
    func testSetsPageBackground_countsThePageAndNotWhatIsOnIt() {
        for html in [
            "<body bgcolor=\"#000000\" text=\"#ffffff\">Hello</body>",
            "<BODY class='a' BGCOLOR=black>Hello</BODY>",
            "<html style=\"background:#111\"><body>Hello</body></html>",
            "<style>html, body { margin:0; background: none #111 }</style>Hello",
            "<body style=\"background-color:rgba(0, 0, 0, 0.9)\">Hello</body>",
            "<body style=\"background:rgb(20, 0, 0)\">Hello</body>",
            "<style>@media screen{body{background:#111}}</style>Hello",
            "<style>@media{body{background:#111}}</style>Hello",
            "<style>@media print, screen{body{background:#111}}</style>Hello",
            "<style>@media not print{body{background:#111}}</style>Hello",
            "<style>@media not all and (prefers-color-scheme: dark){body{background:#eee}}</style>Hello",
            "<style>@media (prefers-color-scheme: light){body{background:#eee}}</style>Hello",
            "<style>body{background:#eee} @media (prefers-color-scheme: dark){body{background:#111}}</style>Hello",
            "<style>@media print{p{color:#000} a{color:#000}} body{background:#eee}</style>Hello",
            // A block left open ends with its style sheet, as it does for the browser.
            "<style>@media print{.a{color:#000}</style><style>:root{background:#111;color:#eee}</style>Hello"
        ] {
            XCTAssertTrue(HTMLPreviewPage.setsPageBackground(html), html)
        }
        for html in [
            "<body style=\"color:#111\"><table bgcolor=\"#ffffff\"><tr><td>Hello</td></tr></table></body>",
            "<body style=\"background:transparent\"><p>Hello</p></body>",
            "<style>.card{background:#fff} body p{background:#eee}</style>Hello",
            "<body style=\"background-color: rgba(0, 0, 0, 0)\"><p>Hello</p></body>",
            "<style>body{background:rgba(255,255,255,0.0)}</style>Hello",
            "<style>@media (prefers-color-scheme: dark){p{color:#eee} body{background:#111}}</style>Hello",
            "<style>@MEDIA only screen and (Prefers-Color-Scheme:dark){body{background:#111}}</style>Hello",
            "<style>@media print{body{background:#fff}} @media only print{html{background:#fff}}</style>Hello",
            "<style>@media print, (prefers-color-scheme: dark){body{background:#111}}</style>Hello"
        ] {
            XCTAssertFalse(HTMLPreviewPage.setsPageBackground(html), html)
        }
    }

    /// The query in a `<source>` opens no block, so the rules of the next `@media` are not its own.
    ///
    /// Revert-check: `openingOrMarkup`'s markup characters in `HTMLPreviewPage`.
    func testInDarkMode_queryInASourceTag_isNoDarkStyle() {
        XCTAssertEqual(HTMLPreviewPage.inDarkMode(for: """
        <picture><source media="(prefers-color-scheme: dark)" srcset="d.png"><img src="l.png"></picture>\
        <style>@media screen{body{background:#fff;color:#222}}</style><p>Hello</p>
        """), .light)
    }

    /// The marker is what the web view's appearance is read from, so it has to survive both
    /// templates, the DOM one's serialization included, and the light app and the reader carry none.
    ///
    /// Revert-check: `lightPageMarker` in either template of `HTMLDisplayWrapper`.
    func testWrappedPreview_saysWhichPageItIs() {
        let wrapper = HTMLDisplayWrapper()
        let authored = "<p style=\"color:#111\">Hello</p>"
        for html in [authored, "<!DOCTYPE html><html lang=\"en\"><head><title>T</title></head><body>\(authored)</body></html>"] {
            let dark = wrapper.wrapHTMLForDisplay(html, isDarkMode: true, displayPurpose: .preview)
            XCTAssertFalse(HTMLPreviewPage.isDark(dark, inDarkMode: true), dark)
            XCTAssertFalse(dark.contains("#1c1c1e"), dark)

            let light = wrapper.wrapHTMLForDisplay(html, isDarkMode: false, displayPurpose: .preview)
            let reader = wrapper.wrapHTMLForDisplay(html, isDarkMode: true, displayPurpose: .original)
            XCTAssertFalse(light.contains(HTMLPreviewPage.lightPageMarker))
            XCTAssertFalse(reader.contains(HTMLPreviewPage.lightPageMarker))
            XCTAssertFalse(HTMLPreviewPage.isDark(light, inDarkMode: false))
        }

        let unstyled = wrapper.wrapHTMLForDisplay("<p>Hello</p>", isDarkMode: true, displayPurpose: .preview)
        XCTAssertTrue(HTMLPreviewPage.isDark(unstyled, inDarkMode: true))
    }

    /// The sender writes this HTML, so nothing here may be worse than linear in it. Each input
    /// repeats something a scan could start over on; the bound is far above a linear pass and far
    /// below a quadratic one. At 1 MB the slowest took 5.3 s on CI, over the bound, with no step
    /// worse than linear (2026-12-16).
    func testInDarkMode_repeatedInput_isLinear() {
        for unit in ["prefers-color-scheme ", "prefers-color-scheme: dark {", "color ", "color:inherit;", " bgcolor", "background: ", "{", "body,", "body{", "body{color ", "<body ", "<body a", "background:none ", "background:0 0 ", "@media ", "@media print{", "@media print{}body{background:#fff}", "body{background:rgba(", "body{background:rgba(0,0,0,0)}", ":root,", "</style", "body{background:url("] {
            let html = String(repeating: unit, count: 250_000 / unit.utf8.count)
            let start = Date()
            _ = HTMLPreviewPage.inDarkMode(for: html + "<p style=\"color:#111\">Hello</p>")
            _ = HTMLPreviewPage.setsPageBackground(html)
            // A rule in front sends it on to the `@media` blocks.
            _ = HTMLPreviewPage.setsPageBackground("body{background:#fff}" + html)
            _ = HTMLPreviewPage.paintsPageWithAPicture(html)
            // And inside a dark block, where the page's rules are looked for.
            _ = HTMLPreviewPage.inDarkMode(for: "<style>.a{color:#111}@media (prefers-color-scheme: dark){" + html)
            XCTAssertLessThan(Date().timeIntervalSince(start), 5, unit)
        }
    }
}
