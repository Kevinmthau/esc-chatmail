import CoreGraphics
import Foundation

/// Estimates HTML email layout width and computes a safe preview scale that avoids horizontal clipping.
enum HTMLPreviewScaleCalculator {
    private static let minCandidateWidth = 280
    private static let maxCandidateWidth = 2000
    private static let minimumScale: CGFloat = 0.2
    private static let widthSafetyPadding: CGFloat = 24

    static func previewScale(defaultScale: CGFloat, containerWidth: CGFloat, html: String) -> CGFloat {
        previewScale(
            defaultScale: defaultScale,
            containerWidth: containerWidth,
            estimatedLayoutWidth: estimatedLayoutWidth(from: html)
        )
    }

    /// With the HTML's `estimatedLayoutWidth` already worked out (`HTMLPreviewDerivedValues`).
    static func previewScale(
        defaultScale: CGFloat,
        containerWidth: CGFloat,
        estimatedLayoutWidth: CGFloat?
    ) -> CGFloat {
        let clampedDefault = max(minimumScale, min(defaultScale, 1.0))

        guard containerWidth > 0,
              let estimatedWidth = estimatedLayoutWidth,
              estimatedWidth > 0 else {
            return clampedDefault
        }

        // Reserve a small margin for wrapper/body padding and rounding differences.
        let fitScale = containerWidth / (estimatedWidth + widthSafetyPadding)
        return max(minimumScale, min(clampedDefault, fitScale))
    }

    /// The widest layout the email's own markup asks for, read from what lays out the card: a
    /// table's `width` attribute and the `width` and `min-width` declarations outside HTML
    /// comments and conditional `@media` blocks. A `max-width` is a cap, never a width, and a
    /// media block's widths are for another viewport (`@media (min-width: 1400px)`), as an
    /// Outlook-only comment's are for Outlook. Read as widths, any of them scaled a 600-point
    /// email to the 0.2 floor: on the card it took less than half the width, in text too small
    /// to read, with the wrapper's background beside it (the likely reading of two Fidelity
    /// notices' cards on 2026-12-07, whose HTML was not seen).
    ///
    /// The reader's fixed-width viewport (`EmailLayoutDetector.originalFixedLayoutViewportWidth`)
    /// reads the same three sources and drops conditional media blocks through the same
    /// `CSSParser.removingConditionalCSSMediaBlocks`, but its rules are not these: it also reads
    /// a table's CSS `max-width`, takes widths of three or four digits only, drops unconditional
    /// screen blocks too once the email has a responsive `max-width` query, can answer that a
    /// responsive email has no fixed width, and strips `<!-- … -->` inside `<style>` and
    /// `<script>` as well, where `removingHTMLComments` here leaves CSS text alone.
    static func estimatedLayoutWidth(from html: String) -> CGFloat? {
        let normalizedHTML = normalizedForWidthDetection(html)
        let liveHTML = removingHTMLComments(from: normalizedHTML)
        let layoutCSSHTML = CSSParser.removingConditionalCSSMediaBlocks(from: liveHTML)

        let minWidth = largestMatch(
            in: layoutCSSHTML,
            pattern: #"(?<![-\w])min-width\s*:\s*([0-9]{2,4})\s*px"#
        )
        let tableWidth = largestMatch(
            in: liveHTML,
            pattern: #"<table[^>]*?\bwidth\s*=\s*["']?([0-9]{2,4})"#
        )
        let cssWidth = largestMatch(
            in: layoutCSSHTML,
            pattern: #"(?<![-\w])width\s*:\s*([0-9]{2,4})\s*px"#
        )

        let maxCandidate = [minWidth, tableWidth, cssWidth].compactMap { $0 }.max()
        return maxCandidate.map { CGFloat($0) }
    }

    private static func largestMatch(in text: String, pattern: String) -> Int? {
        guard let regex = try? NSRegularExpression(
            pattern: pattern,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) else {
            return nil
        }

        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let values = regex.matches(in: text, options: [], range: range).compactMap { match -> Int? in
            guard match.numberOfRanges > 1,
                  let valueRange = Range(match.range(at: 1), in: text),
                  let width = Int(text[valueRange]),
                  width >= minCandidateWidth,
                  width <= maxCandidateWidth else {
                return nil
            }
            return width
        }

        return values.max()
    }

    /// Drops every HTML comment, `<!--` through the next `-->`, in one pass over the text. Inside
    /// a `<style>` or `<script>` element `<!--` is not a comment but part of the element's text,
    /// and the browser applies the CSS between it and `-->`
    /// (`<style type="text/css"><!-- .container { width:640px } --></style>`, an old idiom), so
    /// that text is kept. A `<!--` that never closes is left in place with everything after it,
    /// as `EmailLayoutDetector`'s comment pattern leaves it: dropping the rest lost the table
    /// widths after it. Outlook's conditional comments are comments like any other:
    /// `<!--[if mso]>…<![endif]-->` goes whole, and `<!--[if !mso]><!-->` goes while the markup
    /// after it stays.
    static func removingHTMLComments(from html: String) -> String {
        let bytes = Array(html.utf8)
        var result: [UInt8] = []
        result.reserveCapacity(bytes.count)
        var keptStart = 0
        var index = 0

        walk: while index < bytes.count {
            guard bytes[index] == UInt8(ascii: "<") else {
                index += 1
                continue
            }

            if bytes.hasASCIIPrefix(commentOpening, at: index) {
                // No `-->` after this `<!--` means none after a later one either.
                guard let closeStart = bytes.firstASCIIRange(of: commentClosing, from: index + commentOpening.count) else {
                    break walk
                }
                result += bytes[keptStart..<index]
                keptStart = closeStart + commentClosing.count
                index = keptStart
                continue
            }

            if let name = rawTextElementNames.first(where: { bytes.opensElement(named: $0, at: index + 1) }) {
                // An element that never closes holds the rest of the text.
                guard let closeTagEnd = bytes.endOfClosingTag(named: name, from: index + 1 + name.count) else {
                    break walk
                }
                index = closeTagEnd
                continue
            }

            index += 1
        }

        result += bytes[keptStart...]
        return String(decoding: result, as: UTF8.self)
    }

    private static let commentOpening = Array("<!--".utf8)
    private static let commentClosing = Array("-->".utf8)
    /// The elements whose text holds no comments, lowercased.
    private static let rawTextElementNames = [Array("style".utf8), Array("script".utf8)]

    private static func normalizedForWidthDetection(_ html: String) -> String {
        html
            // Quoted-printable soft line breaks
            .replacingOccurrences(of: "=\r\n", with: "")
            .replacingOccurrences(of: "=\n", with: "")
            // Common quoted-printable encoding for '=' in attributes
            .replacingOccurrences(of: "=3D", with: "=", options: .caseInsensitive)
    }
}

private extension Array where Element == UInt8 {
    func hasASCIIPrefix(_ prefix: [UInt8], at index: Int) -> Bool {
        guard index >= 0, index + prefix.count <= count else {
            return false
        }
        for offset in prefix.indices where self[index + offset] != prefix[offset] {
            return false
        }
        return true
    }

    /// Where `needle` next starts at or after `start`; nil where it does not.
    func firstASCIIRange(of needle: [UInt8], from start: Int) -> Int? {
        var index = start
        while index + needle.count <= count {
            if hasASCIIPrefix(needle, at: index) {
                return index
            }
            index += 1
        }
        return nil
    }

    /// Whether the tag name at `index` is `name` (lowercased ASCII), ignoring ASCII case, and
    /// ends there: at whitespace, `/`, `>` or the end of the text.
    func opensElement(named name: [UInt8], at index: Int) -> Bool {
        guard index + name.count <= count else {
            return false
        }
        for offset in name.indices where Self.asciiLowercased(self[index + offset]) != name[offset] {
            return false
        }
        let end = index + name.count
        return end == count || Self.endsTagName(self[end])
    }

    /// The index just past `</name` at or after `start`, where `name` ends the tag name.
    func endOfClosingTag(named name: [UInt8], from start: Int) -> Int? {
        var index = start
        while index + 1 < count {
            if self[index] == UInt8(ascii: "<"), self[index + 1] == UInt8(ascii: "/"),
               opensElement(named: name, at: index + 2) {
                return index + 2 + name.count
            }
            index += 1
        }
        return nil
    }

    private static func asciiLowercased(_ byte: UInt8) -> UInt8 {
        (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte) ? byte + 32 : byte
    }

    private static func endsTagName(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\n"), UInt8(ascii: "\r"),
             0x0C, UInt8(ascii: "/"), UInt8(ascii: ">"):
            return true
        default:
            return false
        }
    }
}
