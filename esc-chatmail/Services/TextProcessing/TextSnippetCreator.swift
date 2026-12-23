import Foundation

/// Creates clean snippets from email content for preview display
enum TextSnippetCreator {

    // MARK: - Public API

    /// Creates a clean snippet from email content
    /// - Parameters:
    ///   - text: The text to create a snippet from
    ///   - maxLength: Maximum length of the snippet (default 5000 to show all new content)
    ///   - sender: Who sent the message the text is the body of, for the signature pass;
    ///     `.unknown` for own mail and for text with no message. Required, with no default.
    /// - Returns: A cleaned and optionally truncated snippet
    static func createSnippet(
        from text: String?,
        maxLength: Int = 5000,
        sender: SignatureSender
    ) -> String {
        guard let text = text, !text.isEmpty else { return "" }

        let sourceText = RawEmailSourceSanitizer.extractDisplayText(from: text)
        let decodedSourceText = HTMLEntityDecoder.decode(sourceText)

        // Clean the text by removing quotes
        let cleanedText = PlainTextQuoteRemover.removeQuotes(from: decodedSourceText, sender: sender) ?? decodedSourceText

        // Remove excessive whitespace and newlines
        let condensed = cleanedText
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        // Truncate if needed
        if condensed.count > maxLength {
            let endIndex = condensed.index(condensed.startIndex, offsetBy: maxLength)
            return String(condensed[..<endIndex]) + "..."
        }

        return condensed
    }
}
