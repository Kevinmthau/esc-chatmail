import Foundation

/// A stored plain-text body made ready to show: raw-source scaffolding taken out, HTML entities
/// decoded, invisible padding and runs of spaces and blank lines collapsed. The reader's
/// canonical content (`CanonicalEmailContentLoader`) and the HTML loader's plain-text fallback
/// (`HTMLContentLoader`) both use it; each kept a copy until 2026-11-28.
///
/// It decodes no quoted-printable. Stored `bodyText` is already transfer-decoded at ingest
/// (`TransferEncodingDecoder`), and both copies QP-decoded it again whenever it held `=\n`,
/// `=3d`, `=3c` or `=3e`, in any case: a reset link's `?id=12345` became `?id`, U+0012, `345`,
/// and a `=====` underline was joined to the line after it, in the reader and the previews,
/// while the bubble beside them showed the text right (architecture review 2026-11,
/// gap-mime-decoding-i18n#3). The bubble's path (`MessageBubbleContentSource`,
/// `ChatBubbleTextProcessor`) never had that pass and must not gain one: it feeds
/// `RichContentVerdictResolver`.
enum PlainTextBodyNormalizer {
    /// Some providers insert long runs of zero-width or no-break padding to control the inbox
    /// preview text. These runs collapse, so a plain-text body does not render as a blank page.
    private static let previewPaddingRegex: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: "[\\u200B\\u200C\\u200D\\uFEFF\\u00A0\\s]{40,}",
            options: []
        )
    }()

    /// `text` normalized, or nil where nothing but whitespace is left.
    static func normalizedMeaningfulPlainText(from text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        let normalized = normalizedPlainText(from: text)
        let nonWhitespace = RegexSanitizer.replace(in: normalized, regex: RegexSanitizer.whitespaceRunRegex, with: "")
        return nonWhitespace.isEmpty ? nil : normalized
    }

    static func normalizedPlainText(from text: String) -> String {
        var normalized = RawEmailSourceSanitizer.extractDisplayText(from: text)
        normalized = HTMLEntityDecoder.decode(normalized)

        normalized = normalized
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "\u{200C}", with: "")
            .replacingOccurrences(of: "\u{200D}", with: "")
            .replacingOccurrences(of: "\u{FEFF}", with: "")

        if let regex = previewPaddingRegex {
            let range = NSRange(location: 0, length: normalized.utf16.count)
            normalized = regex.stringByReplacingMatches(in: normalized, options: [], range: range, withTemplate: " ")
        }

        normalized = normalized
            .replacingOccurrences(of: "[ \\t]{2,}", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\n[ \\t]+", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "[ \\t]+\\n", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)

        return normalized.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
