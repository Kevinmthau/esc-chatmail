import Foundation

/// Sets a preview body's widened `min-width` as the last declaration of the `<body>` tag's own
/// `style` attribute, the one place no CSS of the email's can beat it.
///
/// `HTMLPreviewScalingWrapper`'s stylesheet gives the body the same floor, and an email beats it
/// there: an inline `min-width:100% !important` beats every stylesheet, and a template's
/// `body.x { min-width: 100% !important }` is as specific as the wrapper's `html body` and comes
/// later. Beside `width:100% !important`, as many templates write the pair, either kept the body
/// one viewport wide, and the scaled email filled less than half its card.
enum HTMLPreviewBodyFloor {
    /// `html` with the floor on its `<body>` tag; unchanged where it has none, as the body the
    /// parser then makes has no inline style to beat the wrapper's stylesheet.
    static func applying(minimumWidthPercent: CGFloat, to html: String) -> String {
        guard let tag = HTMLDisplayWrapper().openingTagRange(named: "body", in: html) else {
            return html
        }

        // No spaces, so it also extends an unquoted value.
        let declaration = "min-width:\(minimumWidthPercent)%!important"
        let nameEnd = html.utf8.index(tag.lowerBound, offsetBy: "<body".utf8.count)
        let attributes = Array(html.utf8[nameEnd..<tag.upperBound])
        let insertion = styleInsertion(in: attributes)

        let text: String
        switch insertion.kind {
        case .newAttribute: text = " style=\"\(declaration)\""
        case .newValue: text = "=\"\(declaration)\""
        case .existingValue: text = ";\(declaration)"
        }

        var bytes = Array(html.utf8[..<nameEnd])
        bytes.reserveCapacity(html.utf8.count + text.utf8.count)
        bytes += attributes[..<insertion.offset]
        bytes += text.utf8
        bytes += attributes[insertion.offset...]
        bytes += html.utf8[tag.upperBound...]
        return String(decoding: bytes, as: UTF8.self)
    }

    private enum InsertionKind {
        case newAttribute
        case newValue
        case existingValue
    }

    /// Where the declaration goes among `<body`'s attributes: the end of the first `style`
    /// attribute's value (a parser drops a repeated attribute), else a new attribute at the start.
    /// Read as the HTML tokenizer reads them, so a `style=` inside another attribute's value, or
    /// a `data-style`, is not taken for one.
    private static func styleInsertion(in bytes: [UInt8]) -> (offset: Int, kind: InsertionKind) {
        let none = (offset: 0, kind: InsertionKind.newAttribute)
        var index = 0

        while index < bytes.count {
            if isWhitespace(bytes[index]) || bytes[index] == UInt8(ascii: "/") {
                index += 1
                continue
            }
            if bytes[index] == UInt8(ascii: ">") { return none }

            let nameStart = index
            repeat {
                index += 1
            } while index < bytes.count && !endsAttributeName(bytes[index])
            let nameEnd = index
            let isStyle = String(decoding: bytes[nameStart..<nameEnd], as: UTF8.self).lowercased() == "style"

            while index < bytes.count, isWhitespace(bytes[index]) { index += 1 }
            guard index < bytes.count, bytes[index] == UInt8(ascii: "=") else {
                if isStyle { return (nameEnd, .newValue) }
                continue
            }
            index += 1
            while index < bytes.count, isWhitespace(bytes[index]) { index += 1 }
            guard index < bytes.count else { return none }

            let quote = bytes[index]
            if quote == UInt8(ascii: "\"") || quote == UInt8(ascii: "'") {
                index += 1
                while index < bytes.count, bytes[index] != quote { index += 1 }
                guard index < bytes.count else { return none }
                if isStyle { return (index, .existingValue) }
                index += 1
            } else {
                while index < bytes.count, !isWhitespace(bytes[index]), bytes[index] != UInt8(ascii: ">") {
                    index += 1
                }
                if isStyle { return (index, .existingValue) }
            }
        }
        return none
    }

    private static func endsAttributeName(_ byte: UInt8) -> Bool {
        isWhitespace(byte) || byte == UInt8(ascii: "/") || byte == UInt8(ascii: ">") || byte == UInt8(ascii: "=")
    }

    private static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0C || byte == 0x0D
    }
}
