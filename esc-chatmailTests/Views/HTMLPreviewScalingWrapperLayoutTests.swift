import WebKit
import XCTest
@testable import esc_chatmail

/// Lays out `HTMLPreviewScalingWrapper`'s output in a real web view, the way a preview card's
/// snapshot does, and measures what the card would show.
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

    /// The Disney+ "Failed payment" notice of 2026-12-13: a 480-pixel table under a body whose
    /// inline style says `width:100% !important`, which beats the wrapper's stylesheet
    /// `!important`. With the widened width on the body, the scaled body stayed one viewport
    /// wide and drew the email in the left half of its card, clipped.
    ///
    /// Revert-check: moving `width: \(100.0 / scale)%` from the wrapper's `html` rule back to
    /// `html body` (and dropping the `html` rule) fails this: the body measures 140 of 280.
    func testWrap_bodyWithInlineImportantWidth_scaledBodyFillsTheCard() async throws {
        let html = """
        <!DOCTYPE html>
        <html><head><meta name="viewport" content="width=device-width, initial-scale=1.0" /></head>
        <body style="width:100% !important; margin:0; padding:0; text-align:center">
        <center>
        <table cellpadding="0" cellspacing="0" border="0" align="center" width="480"><tr><td>
        <div style="height:40px; background:#02172A"></div>
        </td></tr></table>
        </center>
        </body></html>
        """
        let cardWidth: CGFloat = 280
        let scale: CGFloat = 0.5
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: cardWidth, height: 320))
        let waiter = LoadWaiter()
        webView.navigationDelegate = waiter

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            waiter.continuation = continuation
            webView.loadHTMLString(HTMLPreviewScalingWrapper.wrap(html, scale: scale), baseURL: nil)
        }

        let bodyWidth = try await webView.evaluateJavaScript(
            "document.body.getBoundingClientRect().width"
        ) as? NSNumber
        let tableWidth = try await webView.evaluateJavaScript(
            "document.querySelector('table').getBoundingClientRect().width"
        ) as? NSNumber

        XCTAssertEqual(try XCTUnwrap(bodyWidth).doubleValue, Double(cardWidth), accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(tableWidth).doubleValue, 480 * Double(scale), accuracy: 1)
    }
}
