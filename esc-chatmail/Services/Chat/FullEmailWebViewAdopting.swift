import Foundation
#if canImport(UIKit)
import UIKit
#endif
import WebKit

@MainActor
protocol FullEmailWebViewAdopting: AnyObject {
    func checkout(
        messageId: String,
        sourceSignature: String?,
        wrappedHTML: String,
        message: Message?,
        width: CGFloat
    ) -> FullEmailWebViewManager.Checkout?

    @discardableResult
    func checkin(messageId: String, webView: WKWebView) -> Bool

    /// Forgets a checked-out web view whose WebContent process terminated, so the pool never
    /// re-hosts it or hands it out as ready again. The reader is the view's navigation delegate
    /// while it holds it, so the pool cannot hear of the termination itself. The entry is matched
    /// by the view's identity; a checked-out entry is dropped with no teardown, because the reader
    /// still shows the view and reloads its own content into it (one still hosted off screen is
    /// torn down as usual). The prepared payload is kept.
    func discard(messageId: String, webView: WKWebView)

    /// Takes the web view of a reader that rendered live, as it closes, so the next open of the
    /// same email adopts it (`FullEmailWebViewManager.adoptClosedReaderWebView`). False when the
    /// pool will not keep it; the reader then scrubs its view as before.
    func adoptClosedReaderWebView(
        messageId: String,
        sourceSignature: String,
        wrappedHTML: String,
        message: Message?,
        width: CGFloat,
        webView: LayoutAwareWKWebView,
        cidHandler: CIDSchemeHandler
    ) -> Bool
}

extension FullEmailWebViewAdopting {
    func adoptClosedReaderWebView(
        messageId: String,
        sourceSignature: String,
        wrappedHTML: String,
        message: Message?,
        width: CGFloat,
        webView: LayoutAwareWKWebView,
        cidHandler: CIDSchemeHandler
    ) -> Bool {
        false
    }
}
