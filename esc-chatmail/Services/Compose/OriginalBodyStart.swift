import Foundation

/// Where the app writes into the HTML of an email being forwarded or answered: the start of the
/// body a mail client shows.
///
/// Newsletter templates open the body twice, the first time in a comment only Outlook for Windows
/// reads, and the second time in a part hidden from Outlook:
///
///     <!--[if mso]><body class="mso"><![endif]-->
///     <!--[if !mso]><!--><body class="full-padding"><!--<![endif]-->
///
/// The first `<body` of the text is in the comment. What the user wrote went there, with the
/// forwarded header or the "wrote:" line, and every other client showed the original alone
/// (review of PR 755). So comments are skipped, as is the text of the elements that hold no markup,
/// and the place is after the marker that closes the part hidden from Outlook: right after the
/// second tag, only Outlook would lose the note.
enum OriginalBodyStart {
    /// Just past the `<body …>` tag, and past an `[endif]` marker that follows it. Nil where a
    /// client finds no such tag: there is none, or it is in a comment or an element that never
    /// ends, after which a client shows nothing. The caller then writes ahead of all of it.
    static func index(in html: String) -> String.Index? {
        let bytes = Array(html.utf8)
        var index = 0

        while let tagStart = bytes[index...].firstIndex(of: UInt8(ascii: "<")) {
            let name = tagStart + 1
            guard name < bytes.count else { return nil }

            if matches("!--", in: bytes, at: name) {
                // From the opening's own dashes: `<!-->` is a whole comment.
                guard let end = firstOffset(of: "-->", in: bytes, from: name + 1) else { return nil }
                index = end + 3
            } else if bytes[name] == UInt8(ascii: "!") || bytes[name] == UInt8(ascii: "?") {
                guard let end = bytes[name...].firstIndex(of: UInt8(ascii: ">")) else { return nil }
                index = end + 1
            } else if isLetter(bytes[name]) {
                guard let tagEnd = endOfTag(in: bytes, from: name) else { return nil }
                if opens("body", in: bytes, at: name) {
                    let start = html.utf8.index(html.startIndex, offsetBy: tagEnd)
                    return pastConditionalEnd(in: html, from: start)
                }
                index = tagEnd
                if let element = textOnlyElements.first(where: { opens($0, in: bytes, at: name) }) {
                    guard let end = closingTag(of: element, in: bytes, from: tagEnd) else { return nil }
                    index = end
                }
            } else {
                index = name
            }
        }
        return nil
    }

    /// The elements whose text a browser reads no tags or comments in.
    private static let textOnlyElements = ["style", "script", "title", "textarea"]

    /// `<!--<![endif]-->` in its spellings, with nothing but space before it.
    private static let conditionalEnd = try? NSRegularExpression(
        pattern: #"\s*(?:<!--\s*)?<!\s*\[endif\]\s*(?:--)?>"#, options: .caseInsensitive
    )

    private static func pastConditionalEnd(in html: String, from start: String.Index) -> String.Index {
        guard let match = conditionalEnd?.firstMatch(in: html, options: .anchored, range: NSRange(start..., in: html)),
              let range = Range(match.range, in: html) else {
            return start
        }
        return range.upperBound
    }

    /// The offset past the `>` of the tag whose name is at `start`. As a browser reads it, a quote
    /// opens a value only right after `=`: after the stray one of `<meta content="a"">`, reading to
    /// the next quote, as `HTMLDisplayWrapper.openingTagRange` does, can go past the body's tag.
    private static func endOfTag(in bytes: [UInt8], from start: Int) -> Int? {
        var index = start
        var followsEquals = false
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: ">") { return index + 1 }
            if followsEquals, byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
                guard let close = bytes[(index + 1)...].firstIndex(of: byte) else { return nil }
                index = close
                followsEquals = false
            } else if !isSpace(byte) {
                followsEquals = byte == UInt8(ascii: "=")
            }
            index += 1
        }
        return nil
    }

    private static func closingTag(of element: String, in bytes: [UInt8], from start: Int) -> Int? {
        var index = start
        while let found = firstOffset(of: "</", in: bytes, from: index) {
            if opens(element, in: bytes, at: found + 2) { return found }
            index = found + 2
        }
        return nil
    }

    /// Whether the tag name at `index` is `name`, and ends there.
    private static func opens(_ name: String, in bytes: [UInt8], at index: Int) -> Bool {
        guard matches(name, in: bytes, at: index) else { return false }
        let end = index + name.utf8.count
        return end == bytes.count || isSpace(bytes[end]) || bytes[end] == UInt8(ascii: "/") || bytes[end] == UInt8(ascii: ">")
    }

    private static func firstOffset(of text: String, in bytes: [UInt8], from start: Int) -> Int? {
        guard let first = text.utf8.first else { return nil }
        var index = start
        while index < bytes.count, let found = bytes[index...].firstIndex(of: first) {
            if matches(text, in: bytes, at: found) { return found }
            index = found + 1
        }
        return nil
    }

    /// Whether `text`, lowercase ASCII, is at `index`, in any case.
    private static func matches(_ text: String, in bytes: [UInt8], at index: Int) -> Bool {
        guard index + text.utf8.count <= bytes.count else { return false }
        return zip(text.utf8, bytes[index...]).allSatisfy { $0 == lowercased($1) }
    }

    private static func lowercased(_ byte: UInt8) -> UInt8 {
        (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte) ? byte + 0x20 : byte
    }

    private static func isLetter(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(lowercased(byte))
    }

    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0C || byte == 0x0D
    }
}
