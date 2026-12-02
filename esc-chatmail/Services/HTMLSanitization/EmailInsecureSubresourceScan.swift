import Foundation

/// Whether an email's HTML loads something over plain `http://`: an image, a table's background,
/// a video's poster, a CSS `url()` (a background, a web font). `EmailSenderBaseURLResolver`
/// loads such a document at the sender's site over http instead of https, because WebKit drops
/// an `http://` subresource of a document loaded at an `https://` base (mixed content).
///
/// It reads an `http://` URL as a subresource only where its context says so, looking back from
/// the URL over a few bytes: the value of a `src`, `srcset`, `lowsrc`, `dynsrc`, `background` or
/// `poster` attribute (quoted, unquoted or entity-quoted), or the argument of a CSS `url(` or
/// `image-set(`. A link's `href`, an `xmlns`, a DOCTYPE's system identifier and a URL in the text
/// are not subresources, so a newsletter that only links over http keeps its https base. What it
/// misses (a second `srcset` candidate, a CSS `@import "http://…"`, which the CSP refuses anyway)
/// keeps today's https base, so such an image stays broken as before; what it wrongly counts
/// loads the document at an http base, where every image still loads and only the `Referer`'s
/// scheme differs.
///
/// Linear in the HTML: one pass over its UTF-8 bytes, and each match looks back over a bounded
/// number of bytes (`maximumLookbehind`), so the scan stays linear whatever a sender writes, as
/// every whole-HTML step must be (CLAUDE.md, "Text derivation").
enum EmailInsecureSubresourceScan {
    /// How far a match looks back for its context: the quote, the `=` or `url(`, and the
    /// attribute's name, with the whitespace between them. Past it the match is not counted.
    static let maximumLookbehind = 48

    /// The attributes whose value an element fetches and draws (`img`, `source`, `table`, `td`,
    /// `body`, `video`, `audio`, an Outlook VML `v:fill`).
    static let subresourceAttributeNames: Set<String> = [
        "src", "srcset", "lowsrc", "dynsrc", "background", "poster"
    ]

    static func referencesInsecureSubresource(in html: String) -> Bool {
        if let answer = html.utf8.withContiguousStorageIfAvailable({ scan($0) }) {
            return answer
        }
        return Array(html.utf8).withUnsafeBufferPointer { scan($0) }
    }

    private static let scheme: [UInt8] = Array("http://".utf8)

    private static func scan(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        let count = bytes.count
        guard count >= scheme.count else { return false }

        var index = 0
        while index <= count - scheme.count {
            if lowercased(bytes[index]) == scheme[0],
               matchesScheme(bytes, at: index),
               isSubresourceContext(bytes, urlStart: index) {
                return true
            }
            index += 1
        }
        return false
    }

    private static func matchesScheme(_ bytes: UnsafeBufferPointer<UInt8>, at start: Int) -> Bool {
        for offset in 1..<scheme.count where lowercased(bytes[start + offset]) != scheme[offset] {
            return false
        }
        return true
    }

    /// Looks back from a URL's first byte: whitespace, then an optional quote (a character or an
    /// entity), whitespace, then `=` after a subresource attribute's name, or `(` after `url` or
    /// `image-set`.
    private static func isSubresourceContext(_ bytes: UnsafeBufferPointer<UInt8>, urlStart: Int) -> Bool {
        let floor = max(0, urlStart - maximumLookbehind)
        var cursor = skipWhitespaceBackward(bytes, from: urlStart - 1, floor: floor)
        guard cursor >= floor else { return false }

        if bytes[cursor] == UInt8(ascii: "\"") || bytes[cursor] == UInt8(ascii: "'") {
            cursor -= 1
        } else if let entityStart = quoteEntityStart(bytes, endingAt: cursor, floor: floor) {
            cursor = entityStart - 1
        }
        cursor = skipWhitespaceBackward(bytes, from: cursor, floor: floor)
        guard cursor >= floor else { return false }

        switch bytes[cursor] {
        case UInt8(ascii: "("):
            let name = nameEndingBackward(bytes, at: cursor - 1, floor: floor)
            return name == "url" || name.hasSuffix("image-set")
        case UInt8(ascii: "="):
            let nameEnd = skipWhitespaceBackward(bytes, from: cursor - 1, floor: floor)
            guard nameEnd >= floor else { return false }
            return subresourceAttributeNames.contains(nameEndingBackward(bytes, at: nameEnd, floor: floor))
        default:
            return false
        }
    }

    private static let quoteEntities: [[UInt8]] = [
        "&quot;", "&#34;", "&#x22;", "&apos;", "&#39;", "&#x27;"
    ].map { Array($0.utf8) }

    /// The index of the `&` of a quote entity that ends at `end`, or nil.
    private static func quoteEntityStart(_ bytes: UnsafeBufferPointer<UInt8>, endingAt end: Int, floor: Int) -> Int? {
        guard bytes[end] == UInt8(ascii: ";") else { return nil }
        for entity in quoteEntities {
            let start = end - entity.count + 1
            guard start >= floor else { continue }
            var matches = true
            for offset in 0..<entity.count where lowercased(bytes[start + offset]) != entity[offset] {
                matches = false
                break
            }
            if matches {
                return start
            }
        }
        return nil
    }

    /// The lowercased name (letters, digits, `-`, `_`) that ends at `end`. A `:` ends it, so a
    /// CSS `background:url(` reads `url`, and a namespaced `xlink:href=` reads `href`.
    private static func nameEndingBackward(_ bytes: UnsafeBufferPointer<UInt8>, at end: Int, floor: Int) -> String {
        var start = end + 1
        while start - 1 >= floor, isNameByte(bytes[start - 1]) {
            start -= 1
        }
        guard start <= end else { return "" }
        return String(decoding: (start...end).map { lowercased(bytes[$0]) }, as: UTF8.self)
    }

    private static func skipWhitespaceBackward(_ bytes: UnsafeBufferPointer<UInt8>, from start: Int, floor: Int) -> Int {
        var cursor = start
        while cursor >= floor, isWhitespace(bytes[cursor]) {
            cursor -= 1
        }
        return cursor
    }

    private static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x0C
    }

    private static func isNameByte(_ byte: UInt8) -> Bool {
        (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
            || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
            || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
            || byte == UInt8(ascii: "-") || byte == UInt8(ascii: "_")
    }

    private static func lowercased(_ byte: UInt8) -> UInt8 {
        (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z")) ? byte | 0x20 : byte
    }
}
