import Foundation
import SwiftSoup

// MARK: - Containers (provider-specific)
//
// Removes entire quoted-history subtrees by CSS selector (Gmail, Apple Mail,
// Mozilla, Outlook, generic blockquotes), plus border-left styled quote divs
// and Outlook comment-delimited regions.
extension EmailDOMQuoteRemover {

    /// CSS selectors for elements whose entire subtree should be removed
    /// because they are the quoted history.
    private static let quotedContainerSelectors: [String] = [
        // Gmail
        "div.gmail_quote",
        "div.gmail_attr",
        // Apple Mail
        "blockquote[type=cite]",
        "div.AppleMailSignature",
        // Mozilla / Thunderbird
        "div.moz-cite-prefix",
        // Outlook desktop
        "div.OutlookMessageHeader",
        // Generic
        "blockquote",
        // HTML comment markers handled separately because SwiftSoup represents
        // them as Comment nodes, not Elements.
    ]

    /// Returns the number of removed quote containers/regions so callers can
    /// tell whether the document actually had container-marked quoted history.
    @discardableResult
    static func removeQuotedContainers(in document: Document) throws -> Int {
        var removedCount = 0
        // A container inside a table's cell is otherwise still in the table's output
        // (`invalidateSerializedAncestors`); one set for the pass, so each ancestor is
        // marked once however many containers it holds.
        var invalidatedAncestors = Set<ObjectIdentifier>()

        // border-left styled divs are commonly used as quote blocks; match by
        // attribute value substring rather than encoded inline style strings.
        let borderLeftDivs = try document.select("div[style*=border-left]")
        for element in borderLeftDivs.array() {
            try invalidateSerializedAncestors(of: element, visited: &invalidatedAncestors)
            try element.remove()
            removedCount += 1
        }

        for selector in quotedContainerSelectors {
            let elements = try document.select(selector)
            for element in elements.array() {
                try invalidateSerializedAncestors(of: element, visited: &invalidatedAncestors)
                try element.remove()
                removedCount += 1
            }
        }

        // Remove `<!-- originalMessage --> … <!-- /originalMessage -->` pairs.
        if removeCommentDelimitedRegions(
            in: document,
            openHint: "originalmessage",
            closeHint: "/originalmessage"
        ) {
            removedCount += 1
        }

        return removedCount
    }
}
