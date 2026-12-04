import SwiftUI

// MARK: - Full HTML Message View

/// Rendering-only surface for already-loaded original-email HTML.
struct HTMLMessageView: View {
    let message: Message
    let html: String
    let sourceSignature: String?
    let readerWidth: CGFloat
    let webViewAdoptionProvider: (any FullEmailWebViewAdopting)?
    var suppressesLinkActivation = false
    var onLoadFinished: (() -> Void)?
    var imageRepairCandidates: [String] = []
    var repairBrokenImages: (([String]) async -> ReaderImageRepairResult)? = nil
    var onLoadFailed: (() -> Void)?
    var onAdoptedPrerendered: (() -> Void)?

    var body: some View {
        HTMLWebView(
            htmlContent: html,
            sourceSignature: sourceSignature,
            readerWidth: readerWidth,
            message: message,
            webViewAdoptionProvider: webViewAdoptionProvider,
            suppressesLinkActivation: suppressesLinkActivation,
            onLoadFinished: onLoadFinished,
            imageRepairCandidates: imageRepairCandidates,
            repairBrokenImages: repairBrokenImages,
            onLoadFailed: onLoadFailed,
            onAdoptedPrerendered: onAdoptedPrerendered
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
