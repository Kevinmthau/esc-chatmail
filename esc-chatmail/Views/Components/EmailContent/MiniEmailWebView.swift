import CryptoKit
import Foundation
import SwiftUI

/// Snapshot-failure fallback for rich HTML chat previews.
/// Normal rich previews should render through EmailPreviewSnapshotView so list
/// scrolling does not depend on live WKWebView layout.
struct MiniEmailWebView: View {
    let htmlContent: String
    let previewCacheKey: String?
    var scale: CGFloat = 0.5
    var isDarkMode: Bool = false
    var senderEmail: String? = nil
    /// Optional message for resolving cid: URLs to inline attachments
    var message: Message?
    private let derivedValues: HTMLPreviewDerivedValues?
    private let onSettledHeight: (CGFloat) -> Void
    @State private var measuredHeight: CGFloat

    private let previewHeightCacheKey: String

    private static let previewHeightCache = MiniEmailPreviewHeightCache()

    init(
        htmlContent: String,
        previewCacheKey: String? = nil,
        scale: CGFloat = 0.5,
        isDarkMode: Bool = false,
        senderEmail: String? = nil,
        message: Message? = nil,
        derivedValues: HTMLPreviewDerivedValues? = nil,
        seedHeight: CGFloat? = nil,
        onSettledHeight: @escaping (CGFloat) -> Void = { _ in }
    ) {
        self.htmlContent = htmlContent
        self.previewCacheKey = previewCacheKey
        self.scale = scale
        self.isDarkMode = isDarkMode
        self.senderEmail = senderEmail
        self.message = message
        self.derivedValues = derivedValues
        self.onSettledHeight = onSettledHeight
        self.previewHeightCacheKey = previewCacheKey ?? Self.previewHeightCacheKey(
            messageID: message?.id,
            htmlContent: htmlContent
        )
        self._measuredHeight = State(
            initialValue: Self.cachedPreviewHeight(for: self.previewHeightCacheKey, seedHeight: seedHeight)
        )
    }

    var body: some View {
        GeometryReader { geometry in
            let adaptiveScale = HTMLPreviewScaleCalculator.previewScale(
                defaultScale: scale,
                containerWidth: geometry.size.width,
                estimatedLayoutWidth: derivedValues.map(\.estimatedLayoutWidth)
                    ?? HTMLPreviewScaleCalculator.estimatedLayoutWidth(from: htmlContent)
            )

            BaseEmailWebView(
                htmlContent: htmlContent,
                mode: .scaledPreview(scale: adaptiveScale),
                isDarkMode: isDarkMode,
                senderEmail: senderEmail,
                message: message,
                onPreviewHeightChange: updateMeasuredHeight
            )
        }
        .frame(height: clampedPreviewHeight)
        .onChange(of: previewHeightCacheKey) { _, newValue in
            measuredHeight = Self.cachedPreviewHeight(for: newValue)
        }
    }

    private var clampedPreviewHeight: CGFloat {
        HTMLPreviewSizing.clampedHeight(measuredHeight)
    }

    private func updateMeasuredHeight(_ height: CGFloat) {
        let clampedHeight = HTMLPreviewSizing.clampedHeight(height)
        onSettledHeight(clampedHeight)
        Self.previewHeightCache.setHeight(clampedHeight, forKey: previewHeightCacheKey)
        guard abs(clampedHeight - measuredHeight) > 1 else {
            return
        }

        measuredHeight = clampedHeight
    }

    private static func previewHeightCacheKey(messageID: String?, htmlContent: String) -> String {
        let fingerprint = SHA256.hash(data: Data(htmlContent.utf8))
            .prefix(8)
            .map { String(format: "%02x", $0) }
            .joined()
        if let messageID, !messageID.isEmpty {
            return "\(messageID)|\(fingerprint)"
        }
        return "html|\(fingerprint)"
    }

    private static func cachedPreviewHeight(for key: String, seedHeight: CGFloat? = nil) -> CGFloat {
        initialPreviewHeight(cachedHeight: previewHeightCache.height(forKey: key), seedHeight: seedHeight)
    }

    static func initialPreviewHeight(cachedHeight: CGFloat?, seedHeight: CGFloat?) -> CGFloat {
        HTMLPreviewSizing.clampedHeight(cachedHeight ?? seedHeight ?? HTMLPreviewSizing.defaultPreviewHeight)
    }
}

private final class MiniEmailPreviewHeightCache {
    private let cache = NSCache<NSString, NSNumber>()

    init() {
        cache.countLimit = 256
    }

    func height(forKey key: String) -> CGFloat? {
        guard let value = cache.object(forKey: key as NSString) else {
            return nil
        }
        return CGFloat(value.doubleValue)
    }

    func setHeight(_ height: CGFloat, forKey key: String) {
        cache.setObject(NSNumber(value: Double(height)), forKey: key as NSString)
    }
}
