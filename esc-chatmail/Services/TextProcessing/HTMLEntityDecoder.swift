import Foundation

/// Decodes HTML entities to their character equivalents
/// Handles named entities, numeric entities, and zero-width characters
enum HTMLEntityDecoder {

    // MARK: - Entity Lookup Tables

    /// Named HTML entities mapped to their character equivalents
    private static let namedEntities: [(String, String)] = [
        // Basic entities
        ("&nbsp;", " "),
        ("&lt;", "<"),
        ("&gt;", ">"),
        ("&quot;", "\""),
        ("&apos;", "'"),

        // Smart quotes and typographic entities
        ("&ldquo;", "\""),
        ("&rdquo;", "\""),
        ("&lsquo;", "'"),
        ("&rsquo;", "'"),

        // Dashes and ellipsis
        ("&ndash;", "–"),
        ("&mdash;", "—"),
        ("&hellip;", "…"),

        // Zero-width characters (strip entirely)
        ("&zwnj;", ""),
        ("&zwj;", ""),
        ("&amp;", "&"),
    ]

    /// Numeric HTML entities mapped to their character equivalents
    private static let numericEntities: [(String, String)] = [
        // Quotes
        ("&#34;", "\""),
        ("&#39;", "'"),
        ("&#8220;", "\""),
        ("&#8221;", "\""),
        ("&#8216;", "'"),
        ("&#8217;", "'"),

        // Dashes and ellipsis
        ("&#8211;", "–"),
        ("&#8212;", "—"),
        ("&#8230;", "…"),

        // Zero-width characters
        ("&#8204;", ""),
        ("&#8205;", ""),

        // Non-breaking space (decimal)
        ("&#160;", " "),
    ]

    /// Hex entities (case-insensitive matching required)
    private static let hexEntities: [(String, String)] = [
        ("&#x200C;", ""),  // Zero-width non-joiner
        ("&#x200D;", ""),  // Zero-width joiner
        ("&#xA0;", " "),   // Non-breaking space (hex)
        ("&#x00A0;", " "), // Non-breaking space (hex with leading zeros)
    ]

    /// Unicode characters to strip (zero-width formatting)
    private static let zeroWidthCharacters: [Character] = [
        "\u{200B}",  // Zero-width space
        "\u{200C}",  // Zero-width non-joiner
        "\u{200D}",  // Zero-width joiner
    ]

    // MARK: - Public API

    /// A supported entity has an ASCII name or numeric prefix and a semicolon.
    /// This deliberately admits unknown entities; replacement tables decide what to decode.
    static func containsPossibleEntity(_ text: String) -> Bool {
        var afterAmpersand = false
        var inCandidate = false
        for byte in text.utf8 {
            if byte == 38 { // &
                afterAmpersand = true
                inCandidate = false
            } else if afterAmpersand {
                afterAmpersand = false
                inCandidate = byte == 35 || (65...90).contains(byte) || (97...122).contains(byte)
            } else if inCandidate {
                if byte == 59 { return true } // ;
                if !(48...57).contains(byte) && !(65...90).contains(byte) && !(97...122).contains(byte) {
                    inCandidate = false
                }
            }
        }
        return false
    }

    /// Decodes all HTML entities in the given text
    /// - Parameter text: The text containing HTML entities
    /// - Returns: Text with entities decoded to their character equivalents
    static func decode(_ text: String) -> String {
        var result = text

        if containsPossibleEntity(text) {
            // Decode named entities
            for (entity, replacement) in namedEntities {
                result = result.replacingOccurrences(of: entity, with: replacement)
            }

            // Decode numeric entities
            for (entity, replacement) in numericEntities {
                result = result.replacingOccurrences(of: entity, with: replacement)
            }

            // Decode hex entities (case-insensitive)
            for (entity, replacement) in hexEntities {
                result = result.replacingOccurrences(of: entity, with: replacement, options: .caseInsensitive)
            }
        }

        // Preserve the existing Character-based joiner policy.
        if result.unicodeScalars.contains(where: { (0x200B...0x200D).contains($0.value) }) {
            result = result.filter { !zeroWidthCharacters.contains($0) }
        }

        return result
    }
}
