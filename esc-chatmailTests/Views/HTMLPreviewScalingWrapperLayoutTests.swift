import WebKit
import XCTest
@testable import esc_chatmail

/// Lays out `HTMLPreviewScalingWrapper`'s output in a real web view, the way a preview card's
/// snapshot does, and measures what the card would show: a body that fills the card's width, and
/// a 480-pixel table drawn at the preview's scale.
@MainActor
final class HTMLPreviewScalingWrapperLayoutTests: XCTestCase {
    private final class LoadWaiter: NSObject, WKNavigationDelegate {
        var continuation: CheckedContinuation<Void, Error>?

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            continuation?.resume()
            continuation = nil
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            continuation?.resume(throwing: error)
            continuation = nil
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            continuation?.resume(throwing: error)
            continuation = nil
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            continuation?.resume(throwing: URLError(.cannotLoadFromNetwork))
            continuation = nil
        }
    }

    private static let cardWidth: CGFloat = 280
    private static let scale: CGFloat = 0.5
    private static let viewport = #"<meta name="viewport" content="width=device-width, initial-scale=1.0" />"#
    private static let content = """
    <center>
    <table cellpadding="0" cellspacing="0" border="0" align="center" width="480"><tr><td>
    <div style="height:40px; background:#02172A"></div>
    </td></tr></table>
    </center>
    """

    /// The Disney+ "Failed payment" notice of 2026-12-13: a 480-pixel table under a body whose
    /// inline style says `width:100% !important`, which beats the wrapper's stylesheet
    /// `!important` width. The scaled body stayed one viewport wide and drew the email in the left
    /// half of its card, clipped.
    ///
    /// Revert-check: setting the wrapper's `html body` `min-width` back to `0` fails this: the
    /// body measures 140 of 280.
    func testWrap_bodyWithInlineImportantWidth_scaledBodyFillsTheCard() async throws {
        try await assertScaledBodyFillsTheCard("""
        <!DOCTYPE html>
        <html><head>\(Self.viewport)</head>
        <body style="width:100% !important; margin:0; padding:0; text-align:center">\(Self.content)</body></html>
        """)
    }

    /// The reset many email templates open with, `html, body { width: 100% !important }`, comes
    /// after the wrapper's stylesheet and beats any rule of the same specificity. A first fix for
    /// the Disney+ notice widened `<html>` instead of the body, and this rule then held the root,
    /// and so the body, one viewport wide (review of PR 750, measured).
    ///
    /// Revert-check: moving the widened width to an `html { width: 200% !important }` rule, with
    /// `html body` at `width: 100%`, fails this: the body measures 140 of 280.
    ///
    /// HONEST SCOPE: this passes on main too, and with the body's `min-width` back at `0`, because
    /// `html body` outranks the reset's `body`. It guards against widening the root instead, not
    /// against removing the floor.
    func testWrap_templateResetSettingHtmlAndBodyWidth_scaledBodyFillsTheCard() async throws {
        try await assertScaledBodyFillsTheCard("""
        <!DOCTYPE html>
        <html><head>\(Self.viewport)
        <style>html, body { margin: 0 auto !important; padding: 0 !important; height: 100% !important; width: 100% !important; }</style>
        </head><body>\(Self.content)</body></html>
        """)
    }

    /// An inline `width:100% !important` on the root beats any stylesheet rule on it, so the
    /// body's own width and floor must be what widens the layout.
    ///
    /// Revert-check: as for the template reset, an `html` rule carrying the widened width fails
    /// this: the body measures 140 of 280.
    ///
    /// HONEST SCOPE: as for the template reset, this passes with the body's `min-width` back at
    /// `0`: the body's own widened width already sets it.
    func testWrap_htmlWithInlineImportantWidth_scaledBodyFillsTheCard() async throws {
        try await assertScaledBodyFillsTheCard("""
        <!DOCTYPE html>
        <html style="width:100% !important"><head>\(Self.viewport)</head>
        <body style="margin:0">\(Self.content)</body></html>
        """)
    }

    /// BILL's approval reminder of 2026-12-14, by its own `<body>` style: the template pair
    /// `min-width:100% !important; width:100% !important`. It beats the stylesheet's floor as well
    /// as its width, so after PR 750 its email still filled 42% of the card.
    ///
    /// Revert-check: without `HTMLPreviewBodyFloor.applying` in `HTMLPreviewScalingWrapper` this
    /// fails: the body measures 140 of 280.
    func testWrap_bodyWithInlineImportantWidthAndMinWidth_scaledBodyFillsTheCard() async throws {
        try await assertScaledBodyFillsTheCard("""
        <!DOCTYPE html>
        <html><head>\(Self.viewport)</head>
        <body style="padding:0 !important; margin:0 auto !important; display:block !important; min-width:100% !important; width:100% !important; -webkit-text-size-adjust:none; background:#FFFFFF;">\(Self.content)</body></html>
        """)
    }

    /// The same pair in the email's stylesheet, under a selector as specific as the wrapper's
    /// `html body` and later than it.
    ///
    /// Revert-check: as for the inline pair: the body measures 140 of 280.
    func testWrap_bodyClassWithImportantWidthAndMinWidth_scaledBodyFillsTheCard() async throws {
        try await assertScaledBodyFillsTheCard("""
        <!DOCTYPE html>
        <html><head>\(Self.viewport)
        <style>body.mail { margin: 0; width: 100% !important; min-width: 100% !important; }</style>
        </head><body class="mail">\(Self.content)</body></html>
        """)
    }

    private func assertScaledBodyFillsTheCard(
        _ html: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: Self.cardWidth, height: 320))
        let waiter = LoadWaiter()
        webView.navigationDelegate = waiter

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            waiter.continuation = continuation
            webView.loadHTMLString(HTMLPreviewScalingWrapper.wrap(html, scale: Self.scale), baseURL: nil)
        }

        let bodyWidth = try await webView.evaluateJavaScript(
            "document.body.getBoundingClientRect().width"
        ) as? NSNumber
        let tableWidth = try await webView.evaluateJavaScript(
            "document.querySelector('table').getBoundingClientRect().width"
        ) as? NSNumber

        XCTAssertEqual(
            try XCTUnwrap(bodyWidth, file: file, line: line).doubleValue,
            Double(Self.cardWidth),
            accuracy: 1,
            "body width",
            file: file,
            line: line
        )
        XCTAssertEqual(
            try XCTUnwrap(tableWidth, file: file, line: line).doubleValue,
            480 * Double(Self.scale),
            accuracy: 1,
            "table width",
            file: file,
            line: line
        )
    }
}
