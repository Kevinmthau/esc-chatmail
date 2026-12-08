#if os(iOS)
import XCTest
import WebKit
@testable import esc_chatmail

/// An unbreakable run of text must not set the reader's width. The fixture is the shape of a
/// Mountain Lake newsletter (2026-12-07): a 700-point table that a `max-width: 620px` query makes
/// fluid, holding a heading that opens with three lines of about 500 non-breaking spaces, which
/// its mailer had sent as one line. On a 402-point iPhone the page was 1,647 points wide.
final class HTMLDisplayWrapperOverflowWrapTests: XCTestCase {
    private static func newsletterHTML() -> String {
        let run = String(repeating: "\u{00A0}", count: 499)
        return """
        <style> .dvPreheader { display: none !important; }</style><div class="dvPreheader" style="display:none !important;">December 6, 2026&nbsp;&nbsp;</div>
        <!DOCTYPE html>
        <html>
        <head><meta http-equiv="Content-Type" content="text/html; charset=utf-8"><style type="text/css">
        body { margin: 0; padding: 0; }
        @media only screen and (max-width: 620px) {
            .fusionResponsiveContent { width: 100% !important; }
            .fusionResponsiveColumn { width: auto !important; display: block; }
        }
        </style></head>
        <body><table cellpadding="0" cellspacing="0" border="0" style="width:100%;margin:0px auto;"><tbody><tr><td style="width:100%;font-family:Georgia, sans-serif;">
        <table class="fusionResponsiveContent" cellspacing="0" cellpadding="0" border="0" align="center" style="margin:0px auto;width:700px;table-layout:fixed;"><tbody><tr><td><table class="fusionResponsiveContent" cellspacing="0" cellpadding="0" border="0" style="width:100%;table-layout:fixed;"><tbody><tr>
        <th class="fusionResponsiveColumn" style="width:1px;line-height:0;font-size:0px;"></th>
        <th valign="top" class="fusionResponsiveColumn" style="width:698px;padding:0px;">
        <div style="font-family:Georgia, sans-serif;font-size:13px;text-align:left;">
        <p style="margin:0">Ladies’ Day 18-Holers – Tuesday, December 8</p>
        <p style="margin-top:16px;"><strong>
        \(run)
        \(run)
        \(String(repeating: "\u{00A0}", count: 460)) Ladies’ Day 9-Holers – Tuesday, December 8</strong></p>
        </div></th></tr></tbody></table></td></tr></tbody></table>
        </td></tr></tbody></table></body>
        </html>
        """
    }

    /// Revert-check: `overflow-wrap: break-word;` in `HTMLDisplayWrapper.wrapExistingDocument`'s
    /// body rule; without it the document is 1,647 points wide on a 402-point screen.
    @MainActor
    func testWrapHTMLForDisplay_originalWithUnbreakableSpaceRun_fitsTheScreenWidth() async throws {
        let wrapped = HTMLDisplayWrapper().wrapHTMLForDisplay(
            Self.newsletterHTML(),
            isDarkMode: false,
            displayPurpose: .original,
            headSerialization: .stringOnly
        )
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        // Out of a window, WebKit measured the page against its default 980-point layout.
        let window = UIWindow(frame: webView.frame)
        window.addSubview(webView)
        window.isHidden = false
        defer { window.isHidden = true }
        webView.loadHTMLString(wrapped, baseURL: URL(string: "about:blank"))

        var widths: (scroll: Double, inner: Double)?
        let deadline = Date().addingTimeInterval(5)
        repeat {
            try await Task.sleep(nanoseconds: 50_000_000)
            guard let ready = try? await webView.evaluateJavaScript("document.readyState") as? String,
                  ready == "complete",
                  let scroll = try? await webView.evaluateJavaScript("document.documentElement.scrollWidth") as? NSNumber,
                  let inner = try? await webView.evaluateJavaScript("window.innerWidth") as? NSNumber else {
                continue
            }
            widths = (scroll.doubleValue, inner.doubleValue)
        } while Date() < deadline && (widths.map { $0.scroll > $0.inner + 1 } ?? true)

        let measured = try XCTUnwrap(widths, "Timed out waiting for the document to load")
        XCTAssertEqual(measured.inner, 402, accuracy: 1)
        XCTAssertLessThanOrEqual(measured.scroll, measured.inner + 1)
    }
}
#endif
