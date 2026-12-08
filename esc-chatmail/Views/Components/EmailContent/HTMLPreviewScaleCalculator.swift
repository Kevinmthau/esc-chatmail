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
    /// notices' cards on 2026-12-07, whose HTML was not seen). The reader's fixed-width
    /// viewport reads the email by the same rules
    /// (`EmailLayoutDetector.originalFixedLayoutViewportWidth`).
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

    /// Drops every `<!-- … -->`, and everything after one that never closes, in one pass.
    static func removingHTMLComments(from html: String) -> String {
        var result = ""
        var rest = html[...]
        while let open = rest.range(of: "<!--") {
            result += rest[..<open.lowerBound]
            guard let close = rest[open.upperBound...].range(of: "-->") else {
                return result
            }
            rest = rest[close.upperBound...]
        }
        result += rest
        return result
    }

    private static func normalizedForWidthDetection(_ html: String) -> String {
        html
            // Quoted-printable soft line breaks
            .replacingOccurrences(of: "=\r\n", with: "")
            .replacingOccurrences(of: "=\n", with: "")
            // Common quoted-printable encoding for '=' in attributes
            .replacingOccurrences(of: "=3D", with: "=", options: .caseInsensitive)
    }
}
