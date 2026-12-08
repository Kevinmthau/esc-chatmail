import Foundation

/// The brace reads of one walk over an HTML string's `@media` rules
/// (`CSSParser.removingConditionalCSSMediaBlocks`, `CSSParser.containsResponsiveScreenWidthMediaQuery`,
/// `EmailLayoutDetector`'s responsive-override walk), each character read a bounded number of times.
///
/// Those walks once asked for the `}` that closes each `@media`'s block afresh (the retired
/// `CSSParser.matchingClosingBrace`, whose rules `closingBrace(matching:)` keeps), and went on
/// right after the `@media` of a block that never closed. Where a brace never closed, each later
/// `@media` read on to the end of the text again, quadratic in the sender's HTML (`@media{`
/// repeated; review of PR 736, 2026-12-07). Now each walk goes on after the `{` of a block that
/// never closes, since every `@media` before that `{` shares its block, and the first scan that
/// reaches the end with its brace still open keeps the partner of every `{` it read outside
/// quotes. A later `{` that scan read outside quotes is answered from those partners, the answer a
/// fresh scan from it gives, because that scan follows the same quotes from there on. A `{` it read
/// inside quotes is the one case a fresh scan could answer otherwise, and it is answered "never
/// closes": the conservative answer, which leaves that block in place
/// (`removingConditionalCSSMediaBlocks`) or uncounted (`containsResponsiveScreenWidthMediaQuery`).
/// Braces that all close never reach that case, so well-formed CSS gets the answers it always got.
struct CSSBraceScan {
    let text: String

    /// Characters read by the brace searches and scans so far: what `CSSBraceScanTests` bounds.
    private(set) var charactersRead = 0

    /// The scan that read to the end of the text with its brace still open, kept once made.
    private var unclosedScan: UnclosedScan?

    private struct UnclosedScan {
        let start: String.Index
        /// Every `{` the scan read outside quotes, with the `}` that closes it or nil.
        let partners: [String.Index: String.Index?]
    }

    init(_ text: String) {
        self.text = text
    }

    /// The first `{` at or after `position`. The walks ask from past the last `{` they were
    /// given, so these searches never read a character twice.
    mutating func openingBrace(atOrAfter position: String.Index) -> String.Index? {
        var index = position
        while index < text.endIndex {
            charactersRead += 1
            if text[index] == "{" {
                return index
            }
            index = text.index(after: index)
        }
        return nil
    }

    /// The `}` that closes the `{` at `openingBrace`: braces inside a `"` or `'` string do not
    /// count, and a backslash in one escapes the next character. Nil where it never closes.
    mutating func closingBrace(matching openingBrace: String.Index) -> String.Index? {
        if let unclosedScan, openingBrace >= unclosedScan.start {
            return unclosedScan.partners[openingBrace] ?? nil
        }

        var pairs: [(opening: String.Index, closing: String.Index?)] = []
        var openPairs: [Int] = []
        var quoteCharacter: Character?
        var index = openingBrace

        scan: while index < text.endIndex {
            charactersRead += 1
            let character = text[index]

            if let activeQuote = quoteCharacter {
                if character == "\\" {
                    let escapedIndex = text.index(after: index)
                    guard escapedIndex < text.endIndex else {
                        break scan
                    }
                    index = escapedIndex
                } else if character == activeQuote {
                    quoteCharacter = nil
                }
            } else {
                switch character {
                case "\"", "'":
                    quoteCharacter = character
                case "{":
                    openPairs.append(pairs.count)
                    pairs.append((index, nil))
                case "}":
                    // Never empty here: the brace asked about is the first one opened and
                    // the scan returns when it closes.
                    if let pairIndex = openPairs.popLast() {
                        pairs[pairIndex].closing = index
                        if openPairs.isEmpty {
                            return index
                        }
                    }
                default:
                    break
                }
            }

            index = text.index(after: index)
        }

        var partners: [String.Index: String.Index?] = [:]
        partners.reserveCapacity(pairs.count)
        for pair in pairs {
            partners[pair.opening] = .some(pair.closing)
        }
        unclosedScan = UnclosedScan(start: openingBrace, partners: partners)
        return nil
    }
}
