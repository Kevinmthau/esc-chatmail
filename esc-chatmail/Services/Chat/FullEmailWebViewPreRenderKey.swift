import Foundation
#if canImport(UIKit)
import UIKit
#endif
import WebKit

// MARK: - Pre-render key

/// Identifies a pre-rendered full-email WebView. A checkout only succeeds when the reader's content
/// matches the warmed content exactly — same source signature, same wrapped HTML, same
/// inline-attachment availability, and same render width — so an adopted instance never has to
/// re-layout.
struct FullEmailWebViewPreRenderKey: Hashable, Sendable {
    let messageId: String
    let sourceSignature: String
    let htmlFingerprint: String
    let cidAvailabilityFingerprint: String
    let widthBucket: Int

    static func make(
        messageId: String,
        sourceSignature: String,
        wrappedHTML: String,
        cidAvailabilityFingerprint: String,
        width: CGFloat
    ) -> FullEmailWebViewPreRenderKey {
        make(
            messageId: messageId,
            sourceSignature: sourceSignature,
            htmlFingerprint: ReaderContentFingerprint.make(wrappedHTML),
            cidAvailabilityFingerprint: cidAvailabilityFingerprint,
            width: width
        )
    }

    /// With the wrapped HTML's fingerprint already computed (`FullEmailOpenPayload.htmlFingerprint`).
    static func make(
        messageId: String,
        sourceSignature: String,
        htmlFingerprint: String,
        cidAvailabilityFingerprint: String,
        width: CGFloat
    ) -> FullEmailWebViewPreRenderKey {
        FullEmailWebViewPreRenderKey(
            messageId: messageId,
            sourceSignature: sourceSignature,
            htmlFingerprint: htmlFingerprint,
            cidAvailabilityFingerprint: cidAvailabilityFingerprint,
            widthBucket: Int(width.rounded())
        )
    }
}
