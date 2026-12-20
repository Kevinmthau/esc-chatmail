import Foundation
import SwiftSoup

// MARK: - Footer containers (newsletter unsubscribe, social icons)
//
// Removes whole footer/social/unsubscribe blocks by class/id selector. Runs in
// `.quotedAndSignatures` and in the `.quotedContainersOnly` rescue (see
// `EmailDOMQuoteRemover.removeQuotes`).
extension EmailDOMQuoteRemover {

    // Substring matching is deliberate for these: token-anchoring would
    // regress camelCase/underscore templates (footerContainer, footer_wrap,
    // social_links), and none of these substrings have realistic false
    // positives. `sig` is the exception — see below.
    private static let footerSelectors: [String] = [
        "div[class*=footer]",
        "table[class*=footer]",
        "div[id*=footer]",
        "table[class*=social]",
        "div[class*=social]",
        "div[class*=unsubscribe]",
        "p[class*=unsubscribe]",
        "table[class*=signature]"
    ]

    /// Signature wrappers are matched by whole class-name token, not
    /// substring: `div[class*=sig]` removed design/signup/insights/assignment
    /// layouts (de[sig]n, [sig]nup, in[sig]hts, as[sig]nment) — real content
    /// loss. Tokens split on whitespace, hyphen, and underscore, lowercased
    /// (matching jsoup's case-insensitive attribute comparison).
    private static let signatureClassTokens: Set<Substring> = ["sig", "signature"]

    /// A matched container holding at least this share of the document's
    /// visible text is the message, not a footer — remove it and the bubble
    /// is wiped (the downstream empty-content degradation chain exists in
    /// three copies precisely because of that). Skipping removal here fixes
    /// the whole-bubble wipeout at the source. Scope: each element is judged
    /// individually against the fixed original-document baseline — a minority
    /// container nested inside a protected majority wrapper is still removed
    /// (compositional accounting would reintroduce the baseline ambiguity a
    /// content-loss ratio guard was rejected for). Tunable; conservative
    /// majority.
    static let majorityTextGuardRatio = 0.6

    static func removeFooterContainers(in document: Document) throws {
        // Baseline measured once against the original document so earlier
        // removals in this pass don't inflate later elements' share.
        let documentTextLength = try visibleTextLength(of: document)
        // One set for the pass, so each ancestor is marked once however many footers it holds.
        var invalidatedAncestors = Set<ObjectIdentifier>()

        for selector in footerSelectors {
            let elements = try document.select(selector)
            for element in elements.array() {
                try removeUnlessMajorityText(
                    element, documentTextLength: documentTextLength, invalidatedAncestors: &invalidatedAncestors
                )
            }
        }
        try removeSignatureTokenDivs(
            in: document, documentTextLength: documentTextLength, invalidatedAncestors: &invalidatedAncestors
        )
    }

    private static func removeSignatureTokenDivs(
        in document: Document, documentTextLength: Int, invalidatedAncestors: inout Set<ObjectIdentifier>
    ) throws {
        for element in try document.select("div[class]").array() {
            let classAttribute = try element.attr("class").lowercased()
            let tokens = classAttribute.split { character in
                character == "-" || character == "_" || character.isWhitespace
            }
            if tokens.contains(where: signatureClassTokens.contains) {
                try removeUnlessMajorityText(
                    element, documentTextLength: documentTextLength, invalidatedAncestors: &invalidatedAncestors
                )
            }
        }
    }

    private static func removeUnlessMajorityText(
        _ element: Element, documentTextLength: Int, invalidatedAncestors: inout Set<ObjectIdentifier>
    ) throws {
        // Text-free documents (hero-image newsletters) keep unguarded removal:
        // there is no text majority to protect.
        if documentTextLength > 0 {
            let elementTextLength = try visibleTextLength(of: element)
            if Double(elementTextLength) >= Double(documentTextLength) * majorityTextGuardRatio {
                return
            }
        }
        // A footer inside a table's cell is otherwise still in the table's output
        // (`invalidateSerializedAncestors`).
        try invalidateSerializedAncestors(of: element, visited: &invalidatedAncestors)
        try element.remove()
    }

    private static func visibleTextLength(of node: Element) throws -> Int {
        try node.text().trimmingCharacters(in: .whitespacesAndNewlines).count
    }
}
