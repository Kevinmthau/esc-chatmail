import Foundation
import SwiftSoup

enum ForwardInlineAttachmentPolicy {
    /// Candidates use the same normalized form as the reader's CID scanner.
    static func inlineContentIDs(in html: String?, candidates: Set<String>) -> Set<String> {
        guard !candidates.isEmpty, var html, !html.isEmpty else { return [] }
        let terminators = EmailDocument.CIDScanTerminators.cssAndWhitespace
        // An HTML attribute can encode the scheme or the ID itself. Decode using attribute
        // rules without parsing the document or changing the body that will go on the wire.
        let decoded: String
        let hasAmpersand = html.withUTF8 { bytes in
            guard let start = bytes.baseAddress else { return false }
            return memchr(start, Int32(UInt8(ascii: "&")), bytes.count) != nil
        }
        if hasAmpersand {
            guard let value = try? Entities.unescape(string: html, strict: true) else { return candidates }
            decoded = value
        } else {
            decoded = html
        }
        let references = EmailDocument.referencedContentIDs(in: decoded, terminators: terminators)
        var inline = candidates.intersection(references)
        // Style elements treat "&amp;" literally. Check the raw tokens only if an
        // unmatched attachment could actually have such an ID.
        if hasAmpersand, candidates.contains(where: { $0.contains("&") && !inline.contains($0) }) {
            let raw = EmailDocument.referencedContentIDs(in: html, terminators: terminators)
            inline.formUnion(candidates.intersection(raw))
        }

        // A quote or comma inside a quoted attribute can belong to the ID itself.
        // The token scanner stops there, so keep candidates whose prefix it found.
        for candidate in candidates.subtracting(inline) {
            guard let delimiter = candidate.firstIndex(where: terminators.contains) else { continue }
            let prefix = String(candidate[..<delimiter])
            if references.contains(prefix) || (prefix.isEmpty && decoded.range(of: "cid:", options: .caseInsensitive) != nil) {
                inline.insert(candidate)
            }
        }
        return inline
    }
}
