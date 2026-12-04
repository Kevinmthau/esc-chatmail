import Foundation
import libxml2
import SwiftSoup

enum ForwardInlineAttachmentPolicy {
    /// Read URL-bearing markup without creating a DOM or changing the forwarded source.
    static func inlineContentIDs(in html: String?, candidates: Set<String>) -> Set<String> {
        guard !candidates.isEmpty, var html, !html.isEmpty else { return [] }
        let hasEntities = html.withUTF8 { bytes in
            bytes.baseAddress.map { memchr($0, Int32(UInt8(ascii: "&")), bytes.count) != nil } ?? false
        }
        // libxml's HTML reader knows HTML4 entities. Shield ampersands so callbacks receive
        // the original attribute spelling, then decode once using the HTML5 attribute rules.
        if hasEntities { html = html.replacingOccurrences(of: "&", with: "&amp;") }
        return scanHTML(html, candidates: candidates, hasEntities: hasEntities, isConditionalFragment: false)
    }

    private static func scanHTML(
        _ html: String, candidates: Set<String>, hasEntities: Bool, isConditionalFragment: Bool
    ) -> Set<String> {
        guard let length = Int32(exactly: html.utf8.count) else { return candidates }
        let scan = ResourceScan(candidates: candidates, shieldedAmpersands: hasEntities)
        var sax = htmlSAXHandler()
        sax.startElement = { context, name, attributes in
            guard let context, let name else { return }
            let scan = Unmanaged<ResourceScan>.fromOpaque(context).takeUnretainedValue()
            scan.start(String(cString: name), attributes: attributes)
            if scan.inline == scan.candidates, let parser = scan.parser { xmlStopParser(parser) }
        }
        sax.endElement = { context, name in
            guard let context, let name else { return }
            Unmanaged<ResourceScan>.fromOpaque(context).takeUnretainedValue().end(String(cString: name))
        }
        sax.characters = { context, bytes, length in
            guard let context, let bytes else { return }
            let scan = Unmanaged<ResourceScan>.fromOpaque(context).takeUnretainedValue()
            scan.styleBytes?.append(contentsOf: UnsafeBufferPointer(start: bytes, count: Int(length)))
        }
        sax.cdataBlock = sax.characters
        if !isConditionalFragment {
            sax.comment = { context, bytes in
                guard let context, let bytes else { return }
                let scan = Unmanaged<ResourceScan>.fromOpaque(context).takeUnretainedValue()
                scan.readConditionalComment(bytes)
            }
        }
        guard let parser = htmlCreatePushParserCtxt(
            &sax, Unmanaged.passUnretained(scan).toOpaque(), nil, 0, nil, XML_CHAR_ENCODING_UTF8
        ) else { return candidates }
        defer { htmlFreeParserCtxt(parser) }
        scan.parser = parser
        _ = htmlCtxtUseOptions(parser, Int32(HTML_PARSE_NONET.rawValue | HTML_PARSE_NOERROR.rawValue | HTML_PARSE_NOWARNING.rawValue))
        let result = html.withCString { htmlParseChunk(parser, $0, length, 1) }
        // HTML5 names such as svg/use are reported as unknown by HTML4 but still deliver
        // their attributes. Keep the prior disposition if a truncated or refused parse may
        // have lost a resource.
        // A conditional often contains only the closing half of an Outlook table. SAX
        // still delivered its start tags even if their enclosing element lived outside it.
        if isConditionalFragment, parser.pointee.lastError.code == XML_ERR_TAG_NAME_MISMATCH.rawValue {
            return scan.inline
        }
        guard scan.inline == candidates || result == 0 || result == XML_HTML_UNKNOWN_TAG.rawValue
                || result == XML_ERR_ATTRIBUTE_REDEFINED.rawValue else { return candidates }
        return scan.inline
    }

    private final class ResourceScan {
        let candidates: Set<String>
        let shieldedAmpersands: Bool
        var inline = Set<String>()
        var styleBytes: [UInt8]?
        var parser: htmlParserCtxtPtr?
        private var svgDepth = 0
        private var ignoredElement: String?

        init(candidates: Set<String>, shieldedAmpersands: Bool) {
            self.candidates = candidates
            self.shieldedAmpersands = shieldedAmpersands
        }

        // Only a complete downlevel-hidden Office conditional makes comment text markup.
        // A downlevel-revealed branch is already visible to the outer HTML parser.
        private static let officeConditional = try! NSRegularExpression(
            pattern: #"\A\s*\[if\s+(?=[^\]]*\b(?:mso|vml|ie)\b)[^\]]+\]>([\s\S]*)<!\[endif\]\s*\z"#,
            options: .caseInsensitive
        )

        func readConditionalComment(_ bytes: UnsafePointer<xmlChar>) {
            guard ignoredElement == nil, inline != candidates else { return }
            var first = bytes
            while first.pointee != 0, first.pointee <= 0x20 { first += 1 }
            guard first.pointee == UInt8(ascii: "[") else { return }
            let comment = String(cString: first)
            let source = comment as NSString
            guard let match = Self.officeConditional.firstMatch(in: comment, range: NSRange(location: 0, length: source.length)) else { return }
            let body = source.substring(with: match.range(at: 1))
            // The outer pass already shielded the ampersands in this source.
            inline.formUnion(ForwardInlineAttachmentPolicy.scanHTML(
                body, candidates: candidates.subtracting(inline), hasEntities: shieldedAmpersands, isConditionalFragment: true
            ))
        }

        func start(_ tag: String, attributes: UnsafeMutablePointer<UnsafePointer<xmlChar>?>?) {
            guard ignoredElement == nil, inline != candidates else { return }
            if Self.rawTextTags.contains(tag) {
                ignoredElement = tag
            }
            if tag == "svg" { svgDepth += 1 }
            if tag == "style" { styleBytes = [] }
            guard var attributes else { return }
            while let key = attributes[0] {
                let name = String(cString: key)
                let value = attributes[1]
                attributes += 2
                guard let value, isResourceAttribute(name, on: tag) else { continue }
                var source = String(cString: value)
                if shieldedAmpersands, source.contains("&") {
                    guard let decoded = try? Entities.unescape(string: source, strict: true) else {
                        inline = candidates
                        return
                    }
                    source = decoded
                }
                switch name {
                case "style": readCSS(source)
                case "srcset", "imagesrcset": readSrcset(source)
                default:
                    if svgDepth > 0, Self.svgPaintAttributes.contains(name) { readCSS(source) }
                    else { readURL(source[...]) }
                }
            }
        }

        private static let rawTextTags: Set<String> = ["script", "textarea", "title", "xmp", "plaintext", "iframe", "noembed", "noframes"]
        private static let sourceTags: Set<String> = [
            "img", "source", "video", "audio", "track", "input", "iframe", "frame", "embed", "script", "bgsound"
        ]
        private static let backgroundTags: Set<String> = ["body", "table", "thead", "tbody", "tfoot", "tr", "td", "th"]
        private static let svgPaintAttributes: Set<String> = [
            "fill", "stroke", "filter", "clip-path", "mask", "marker-start", "marker-mid", "marker-end", "cursor"
        ]

        private func isResourceAttribute(_ name: String, on tag: String) -> Bool {
            switch name {
            case "style": return true
            case "href", "xlink:href": return svgDepth > 0 || tag == "a" || tag == "area" || tag == "link"
            case "src": return Self.sourceTags.contains(tag) || tag.hasPrefix("v:")
            case "srcset": return tag == "img" || tag == "source"
            case "imagesrcset": return tag == "link"
            case "data": return tag == "object"
            case "poster": return tag == "video"
            case "background": return Self.backgroundTags.contains(tag)
            case "lowsrc", "dynsrc": return tag == "img"
            default: return svgDepth > 0 && Self.svgPaintAttributes.contains(name)
            }
        }

        func end(_ tag: String) {
            if tag == "svg", svgDepth > 0 { svgDepth -= 1 }
            if ignoredElement == tag { ignoredElement = nil }
            if tag == "style", let bytes = styleBytes {
                let source = String(decoding: bytes, as: UTF8.self)
                readCSS(shieldedAmpersands ? source.replacingOccurrences(of: "&amp;", with: "&") : source)
                styleBytes = nil
            }
        }

        private static let urlPadding = CharacterSet(charactersIn: "\u{0}"..." ")

        private func readURL(_ raw: Substring) {
            guard let first = raw.utf8.first(where: { $0 > 0x20 }),
                  first == UInt8(ascii: "c") || first == UInt8(ascii: "C") else { return }
            var value = raw.trimmingCharacters(in: Self.urlPadding)
            if value.utf8.contains(where: { $0 == 9 || $0 == 10 || $0 == 13 }) {
                value = String(decoding: value.utf8.filter { $0 != 9 && $0 != 10 && $0 != 13 }, as: UTF8.self)
            }
            guard value.prefix(4).lowercased() == "cid:" else { return }
            // A literal URL fragment or query is separate from its path. Percent-escaped
            // punctuation in the path belongs to the Content-ID and is decoded afterwards.
            let path = value.dropFirst(4).prefix { $0 != "#" && $0 != "?" }
            if let id = EmailDocument.normalizedContentID(String(path)), candidates.contains(id) {
                inline.insert(id)
            }
        }

        private func readSrcset(_ source: String) {
            // Read the first URL of each candidate. Commas embedded in a data: URL or CID
            // are part of the URL. A trailing comma ends a descriptor-less candidate.
            var rest = source[...]
            while !rest.isEmpty {
                rest = rest.drop { $0.isWhitespace || $0 == "," }
                let url = rest.prefix { !$0.isWhitespace }
                guard !url.isEmpty else { break }
                rest = rest.dropFirst(url.count)
                if url.last == "," {
                    let end = url.lastIndex(where: { $0 != "," }).map { url.index(after: $0) } ?? url.startIndex
                    readURL(url[..<end])
                } else {
                    readURL(url)
                    rest = rest.drop { $0 != "," }
                }
            }
        }

        // Match comments and quoted CSS strings as whole tokens: url(...) text inside them
        // does not load a resource. Quoted @import values also name a resource.
        private static let cssTokens = try! NSRegularExpression(
            pattern: #"/\*[\s\S]*?(?:\*/|\z)|"(?:\\[\s\S]|[^"\\])*+"|'(?:\\[\s\S]|[^'\\])*+'|@import\s+(?:"((?:\\[\s\S]|[^"\\])*+)"|'((?:\\[\s\S]|[^'\\])*+)')|(?<![\w-])url\(\s*(?:"((?:\\[\s\S]|[^"\\])*+)"|'((?:\\[\s\S]|[^'\\])*+)'|((?:\\[\s\S]|[^()\s\\])*+))\s*\)|(?<![\w-])(?:-webkit-)?image-set\(|[(),]"#,
            options: .caseInsensitive
        )

        private func readCSS(_ source: String) {
            // Most email style attributes contain only dimensions, colors and fonts.
            var source = source
            let couldLoadURL = source.withUTF8 { bytes in
                guard let start = bytes.baseAddress else { return false }
                return memchr(start, Int32(UInt8(ascii: "(")), bytes.count) != nil
                    || memchr(start, Int32(UInt8(ascii: "@")), bytes.count) != nil
            }
            guard couldLoadURL else { return }
            let string = source as NSString
            var imageSetScopes: [Bool] = []
            var candidateStart: Int?
            Self.cssTokens.enumerateMatches(in: source, range: NSRange(location: 0, length: string.length)) { match, _, _ in
                guard let match else { return }
                let token = string.substring(with: match.range)
                let end = NSMaxRange(match.range)
                // A quoted string is a URL only at the beginning of an image-set candidate,
                // allowing whitespace and comments there. Strings in type(...) are descriptors.
                if let start = candidateStart {
                    let gap = NSRange(location: start, length: match.range.location - start)
                    if string.rangeOfCharacter(from: Self.cssNonWhitespace, options: [], range: gap).location == NSNotFound {
                        if token.hasPrefix("/*") {
                            candidateStart = end
                            return
                        }
                        if token.first == "\"" || token.first == "'" {
                            self.readURL(Self.unescapedCSSURL(String(token.dropFirst().dropLast()))[...])
                        }
                    }
                }
                candidateStart = nil
                switch token {
                case "(": imageSetScopes.append(false)
                case ")": _ = imageSetScopes.popLast()
                case ",": candidateStart = imageSetScopes.last == true ? end : nil
                default:
                    if token.hasSuffix("(") { // The only named opening token is (prefixed) image-set.
                        imageSetScopes.append(true)
                        candidateStart = end
                    }
                    for index in 1..<match.numberOfRanges where match.range(at: index).location != NSNotFound {
                        let url = string.substring(with: match.range(at: index))
                        self.readURL(Self.unescapedCSSURL(url)[...])
                    }
                }
            }
        }

        private static let cssNonWhitespace = CharacterSet(charactersIn: " \t\n\r\u{c}").inverted

        private static let cssEscape = try! NSRegularExpression(
            pattern: #"\\(?:([0-9a-fA-F]{1,6})(?:\r\n|[\t\n\f\r ])?|(\r\n|[\r\n\f])|([\s\S]))"#
        )

        private static func unescapedCSSURL(_ value: String) -> String {
            guard value.contains("\\") else { return value }
            let source = value as NSString
            var result = ""
            var offset = 0
            for escape in cssEscape.matches(in: value, range: NSRange(location: 0, length: source.length)) {
                result += source.substring(with: NSRange(location: offset, length: escape.range.location - offset))
                let hex = escape.range(at: 1)
                let literal = escape.range(at: 3)
                if hex.location != NSNotFound, let code = UInt32(source.substring(with: hex), radix: 16) {
                    result.unicodeScalars.append(code == 0 ? "\u{FFFD}" : Unicode.Scalar(code) ?? "\u{FFFD}")
                } else if literal.location != NSNotFound {
                    result += source.substring(with: literal)
                }
                offset = NSMaxRange(escape.range)
            }
            return result + source.substring(from: offset)
        }
    }
}
