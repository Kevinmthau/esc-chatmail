import Foundation
import SwiftUI

/// Facade for email text processing operations
/// Delegates to specialized components in /Services/TextProcessing/
class EmailTextProcessor {

    // MARK: - HTML Processing

    /// Removes quoted text from HTML email content
    /// - Parameter html: The HTML content to clean
    /// - Parameter sender: Who sent the message the HTML is the body of
    /// - Returns: HTML with quote blocks removed, or nil if input was nil
    static func removeQuotedFromHTML(_ html: String?, sender: SignatureSender) -> String? {
        HTMLQuoteRemover.removeQuotes(from: html, sender: sender)
    }

    /// Extracts plain text from HTML, removing tags but preserving structure
    /// - Parameter html: The HTML content to extract text from
    /// - Returns: Plain text extracted from the HTML
    static func extractPlainFromHTML(_ html: String) -> String {
        // Use lightweight regex-based extraction instead of expensive NSAttributedString
        // TextProcessing is defined in Services/TextProcessing/TextProcessing.swift and is thread-safe
        TextProcessing.extractPlainText(from: html)
    }

    // MARK: - Snippet Creation

    /// Creates a clean snippet from email content
    /// - Parameters:
    ///   - text: The text to create a snippet from
    ///   - maxLength: Maximum length of the snippet (default 5000 to show all new content)
    ///   - firstSentenceOnly: If true, returns only the first sentence
    ///   - sender: Who sent the message the text is the body of; `.unknown` for own mail and
    ///     for text with no message
    /// - Returns: A cleaned and optionally truncated snippet
    static func createCleanSnippet(
        from text: String?,
        maxLength: Int = 5000,
        firstSentenceOnly: Bool = false,
        sender: SignatureSender
    ) -> String {
        TextSnippetCreator.createSnippet(
            from: text,
            maxLength: maxLength,
            firstSentenceOnly: firstSentenceOnly,
            sender: sender
        )
    }
}
