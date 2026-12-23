import Foundation

/// Facade for email text processing operations
/// Delegates to specialized components in /Services/TextProcessing/
class EmailTextProcessor {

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
