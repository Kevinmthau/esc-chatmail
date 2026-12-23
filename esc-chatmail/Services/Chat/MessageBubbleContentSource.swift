import CryptoKit
import Foundation

/// Loads a message's stored body for the chat-bubble compatibility path and
/// computes the source signatures that key its derived-content cache entries.
enum MessageBubbleContentSource {
    private static let chatBubblePreviewMode = "chat-bubble-preview"
    private static let richContentAnalysisMode = "rich-content-analysis"

    /// Variant of a message's memoized compatibility text, which is derived with `sender`.
    ///
    /// The sender is in the key because a refetch can rewrite the row's From name, address
    /// and own flag while the source signature stays as it was: a row that mounted between
    /// sync's invalidation and its save refilled the entry under the old sender, and the
    /// load the new sender then restarted was handed that entry back. The mode strings are
    /// private so nothing can ask the cache for a variant without saying whose it is.
    static func chatBubblePreviewVariantKey(for sender: SignatureSender) -> RenderedMessageVariantKey {
        RenderedMessageVariantKey("\(chatBubblePreviewMode)|sender:\(sender.cacheKeyComponent)")
    }

    /// Variant of the memoized classifier answer for a message's HTML candidate
    /// (`RichContentVerdictResolver.classifierCandidate`): the classifier term only,
    /// not the whole verdict. The classifier cleans the candidate with `sender`, so the
    /// key holds it, for the reason `chatBubblePreviewVariantKey` gives.
    static func richContentAnalysisVariantKey(for sender: SignatureSender) -> RenderedMessageVariantKey {
        RenderedMessageVariantKey("\(richContentAnalysisMode)|sender:\(sender.cacheKeyComponent)")
    }

    /// Process a single message - can be called from background thread
    ///
    /// - Parameter sender: who sent the message: the request's for the bubble loader
    ///   (`MessageBubbleContentRequest.signatureSender`), the row's for the blank-preview
    ///   backfill (`Message.signatureSender`).
    static func processMessage(
        messageId: String,
        bodyStorageURI: String? = nil,
        handler: HTMLContentHandler,
        expectedAccountGeneration: HTMLContentAccountGeneration? = nil,
        sender: SignatureSender
    ) -> (plainText: String?, hasRichContent: Bool, quotedParts: [QuotedPart]) {
        let html = loadHTML(
            messageId: messageId,
            bodyStorageURI: bodyStorageURI,
            handler: handler,
            expectedAccountGeneration: expectedAccountGeneration
        )
        if let html {
            let result = ChatBubbleTextProcessor.htmlCompatibilityFallback(
                from: html,
                classifyRichContent: true,
                sender: sender
            )
            return (result.mainText, result.hasRichContent, result.quotedParts)
        }

        return (nil, false, [])
    }

    /// Derives bubble text from a persisted `bodyText` when no stored HTML
    /// produced any. Shared by the bubble loader's compatibility path and the
    /// blank-preview backfill so a backfilled preview matches what the bubble
    /// already showed.
    static func bodyTextFallback(from bodyText: String, sender: SignatureSender) -> ChatBubbleTextProcessingResult {
        let fallbackContent = RawEmailSourceSanitizer.extractHTMLText(from: bodyText) ?? bodyText
        if fallbackContent != bodyText {
            return ChatBubbleTextProcessor.htmlCompatibilityFallback(
                from: fallbackContent,
                classifyRichContent: true,
                sender: sender
            )
        }
        return ChatBubbleTextProcessor.legacyAutoDetectedFallback(
            from: fallbackContent,
            sanitizeRawEmailSource: true,
            classifyRichContent: true,
            sender: sender
        )
    }

    static func contentSourceSignature(
        messageId: String,
        bodyStorageURI: String?,
        bodyText: String?,
        handler: HTMLContentHandler,
        expectedAccountGeneration: HTMLContentAccountGeneration? = nil
    ) -> String {
        let htmlSourceSignature = handler.htmlSourceSignature(
            messageId: messageId,
            bodyStorageURI: bodyStorageURI,
            expectedGeneration: expectedAccountGeneration
        )
        if htmlSourceSignature != "missing" {
            return "html:\(htmlSourceSignature)"
        }

        if let bodyTextSignature = bodyTextSignature(for: bodyText) {
            return "body:\(bodyTextSignature)"
        }

        return "empty"
    }

    static func fallbackContentSourceSignature(
        messageId: String,
        bodyStorageURI: String?,
        bodyText: String?,
        handler: HTMLContentHandler,
        expectedAccountGeneration: HTMLContentAccountGeneration? = nil
    ) -> String {
        let sourceSignature = contentSourceSignature(
            messageId: messageId,
            bodyStorageURI: bodyStorageURI,
            bodyText: bodyText,
            handler: handler,
            expectedAccountGeneration: expectedAccountGeneration
        )
        guard sourceSignature.hasPrefix("html:"),
              let bodyTextSignature = bodyTextSignature(for: bodyText) else {
            return sourceSignature
        }

        return "\(sourceSignature)|fallback-body:\(bodyTextSignature)"
    }

    private static func bodyTextSignature(for bodyText: String?) -> String? {
        guard let bodyText = bodyText?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !bodyText.isEmpty else {
            return nil
        }

        return sha256Signature(for: bodyText)
    }

    private static func loadHTML(
        messageId: String,
        bodyStorageURI: String?,
        handler: HTMLContentHandler,
        expectedAccountGeneration: HTMLContentAccountGeneration?
    ) -> String? {
        if handler.htmlFileExists(
            for: messageId,
            expectedGeneration: expectedAccountGeneration
        ),
           let html = handler.loadHTML(
               for: messageId,
               expectedGeneration: expectedAccountGeneration
           ) {
            return html
        }

        guard let urlString = bodyStorageURI,
              let url = StorageURIResolver.resolve(urlString),
              FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }

        return handler.loadHTML(from: url, expectedGeneration: expectedAccountGeneration)
    }

    private static func sha256Signature(for text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return "sha256:\(digest)"
    }
}
