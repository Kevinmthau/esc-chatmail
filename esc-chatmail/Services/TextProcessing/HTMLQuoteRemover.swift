import Foundation

/// Removes quoted text blocks from HTML email content
/// Handles Gmail, Outlook, Apple Mail, and generic quote patterns
enum HTMLQuoteRemover {

    enum RemovalMode {
        case quotedOnly
        case quotedAndSignatures
        /// Selector-based container removal only (quote containers, signature
        /// wrappers, footers) — no structural or text-marker truncation. Used
        /// as the last cleanup fallback for quote-first replies whose actual
        /// content sits AFTER the quoted block: marker truncation removes
        /// everything from the attribution line onward, so this mode keeps
        /// the content and drops just the quoted subtrees.
        case quotedContainersOnly
    }

    // MARK: - Public API

    /// Removes quoted text from HTML email content
    /// - Parameter html: The HTML content to clean
    /// - Parameter mode: Whether to remove only quoted history or quoted history + signatures
    /// - Parameter sender: Who sent the message the HTML is the body of; `.unknown` for own
    ///   mail and for HTML with no message. Required, with no default: every production
    ///   site meets here, and one that left the sender out would decide by shape alone
    ///   while its siblings decide with the sender.
    /// - Parameter onFirmTemplate: Called where a firm's template was taken whole
    ///   (`FirmTemplateSignature`).
    /// - Returns: HTML with quote blocks removed, or nil if input was nil
    static func removeQuotes(
        from html: String?,
        mode: RemovalMode = .quotedAndSignatures,
        sender: SignatureSender,
        onFirmTemplate: () -> Void = {}
    ) -> String? {
        EmailDOMQuoteRemover.removeQuotes(from: html, mode: mode, sender: sender, onFirmTemplate: onFirmTemplate)
    }
}
