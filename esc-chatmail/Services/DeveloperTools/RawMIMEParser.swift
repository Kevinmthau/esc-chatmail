import Foundation

/// One header field of a raw message or part: its name as written, its value unfolded
/// (RFC 5322 §2.2.3) but otherwise as written, and that value with RFC 2047 encoded-words decoded.
struct RawMIMEHeader: Equatable, Sendable {
    let name: String
    let value: String

    var decodedValue: String { RFC2047Decoder.decode(value) }
}

/// One node of a raw message's MIME tree, with byte offsets into the message it came from so
/// any part can be cut out of the original bytes exactly (`RawMIMEMessage.bodyBytes(of:)`).
struct RawMIMEPart: Equatable, Sendable {
    /// "" for the message itself, "1", "1.2" … for multipart children (IMAP numbering), and
    /// "<parent>.rfc822" for the message a `message/rfc822` part carries.
    let path: String
    let depth: Int
    let headers: [RawMIMEHeader]
    /// `type/subtype`, lowercased. A part with no Content-Type is `text/plain`, and a child of a
    /// `multipart/digest` is `message/rfc822` (RFC 2046 §5.1.5).
    let contentType: String
    /// The Content-Type's parameters, names lowercased, RFC 2231 continuations joined.
    let contentTypeParameters: [String: String]
    let hasExplicitContentType: Bool
    let transferEncoding: String?
    let contentID: String?
    let disposition: String?
    let dispositionParameters: [String: String]
    /// The header block's bytes, and the body's (after the blank line), in the whole message.
    let headerRange: Range<Int>
    let bodyRange: Range<Int>
    let children: [RawMIMEPart]
    /// What the parser had to tolerate in this node alone (a missing closing boundary, a header
    /// line without a colon); the tree's are `RawMIMEMessage.allWarnings`.
    let warnings: [String]

    /// The charset label cut as the app cuts it (`TransferEncodingDecoder.charset(in:)`): up to
    /// the first space, tab or `(`, so `iso-8859-1 (Latin)` reads `iso-8859-1`; nil when empty.
    var charset: String? {
        guard let value = contentTypeParameters["charset"] else { return nil }
        let label = value.trimmingCharacters(in: .whitespaces)
            .prefix { $0 != " " && $0 != "\t" && $0 != "(" }
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            .lowercased()
        return label.isEmpty ? nil : label
    }
    var boundary: String? { contentTypeParameters["boundary"] }
    var isMultipart: Bool { contentType.hasPrefix("multipart/") }
    var filename: String? {
        dispositionParameters["filename"] ?? contentTypeParameters["name"]
    }

    /// A file, by the rule sync uses (`MIMEBodyExtractor.isAttachmentContentPart`): a non-blank
    /// filename or an `attachment` disposition. A `multipart/*` container is a file by the same
    /// rule, and nothing inside a file is a body: never leave containers out (the deleted web
    /// port's `isAttachmentPart` did, and read an attached multipart's HTML as the body).
    var isAttachment: Bool {
        // `contains`, as sync's test reads the disposition.
        if disposition?.contains("attachment") == true { return true }
        if let filename, !filename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        return false
    }

    func header(named name: String) -> RawMIMEHeader? {
        let lowered = name.lowercased()
        return headers.first { $0.name.lowercased() == lowered }
    }

    /// This node and every node below it, depth first in document order.
    var flattened: [RawMIMEPart] {
        [self] + children.flatMap(\.flattened)
    }
}

/// A raw RFC 822 message parsed for inspection: the bytes it was given, untouched, and the MIME
/// tree read over them. It is a diagnostic reader, not the app's: sync never reads raw source
/// (it reads Gmail's `format=full` tree, `MIMEBodyExtractor`), and nothing here feeds display.
///
/// Linear in the message per level of nesting, bounded by `maximumDepth`. It never throws: what
/// it cannot read it records as a warning and keeps as an opaque body.
struct RawMIMEMessage: Sendable {
    static let maximumDepth = 32

    let data: Data
    let root: RawMIMEPart

    init(data: Data) {
        self.data = data
        let bytes = [UInt8](data)
        self.root = RawMIMEParserCore(bytes: bytes).parsePart(
            range: 0..<bytes.count,
            path: "",
            depth: 0,
            defaultContentType: "text/plain"
        )
    }

    var allParts: [RawMIMEPart] { root.flattened }

    var allWarnings: [String] {
        allParts.flatMap { part in
            part.warnings.map { part.path.isEmpty ? "message: \($0)" : "part \(part.path): \($0)" }
        }
    }

    /// The part's body exactly as it is in the message, transfer-encoded.
    func rawBodyBytes(of part: RawMIMEPart) -> Data {
        data.subdata(in: part.bodyRange)
    }

    /// The part's body with its Content-Transfer-Encoding undone. Quoted-printable is decoded
    /// strictly by RFC 2045 here (raw source is always really encoded), never by the app's
    /// already-decoded heuristic (`TransferEncodingDecoder.isProvablyDecoded`), whose verdict
    /// the debug report records apart.
    func decodedBodyBytes(of part: RawMIMEPart) -> Data {
        let raw = [UInt8](rawBodyBytes(of: part))
        switch part.transferEncoding {
        case "base64":
            return RawMIMETransferDecoding.base64(raw) ?? Data(raw)
        case "quoted-printable":
            return QuotedPrintableDecoder.decodeToData(raw)
        default:
            return Data(raw)
        }
    }

    /// The part's text, read by its charset label as the app reads a fetched part
    /// (`BodyCharsetDecoder`).
    func decodedText(of part: RawMIMEPart) -> String {
        BodyCharsetDecoder.decode(decodedBodyBytes(of: part), charsetLabel: part.charset)
    }

    /// The first `text/html` and `text/plain` leaves that are not files, in document order, as
    /// the app's body walk picks its leaves (`MIMEBodyExtractor`): never a part inside a file.
    var htmlBodyPart: RawMIMEPart? { firstBodyLeaf(ofType: "text/html") }
    var plainTextBodyPart: RawMIMEPart? { firstBodyLeaf(ofType: "text/plain") }

    private func firstBodyLeaf(ofType type: String) -> RawMIMEPart? {
        func search(_ part: RawMIMEPart) -> RawMIMEPart? {
            // A file, and anything inside one, is never a body. A `message/rfc822` part that is
            // not a file is walked into, as sync's walk (`MIMEBodyExtractor.walk`) does: a
            // bounce's returned message or a digest's entries give the body sync stores.
            if part.isAttachment { return nil }
            if part.children.isEmpty {
                // The first non-blank leaf of the kind, as sync keeps it (`MIMEBodyExtractor`).
                guard part.contentType == type,
                      !decodedText(of: part).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else { return nil }
                return part
            }
            for child in part.children {
                if let found = search(child) { return found }
            }
            return nil
        }
        return search(root)
    }

    /// Whether a multipart/mixed in the message has a body leaf of `type` right after an
    /// `inline` file: sync joins such a leaf to the body (`MIMEBodyExtractor`, Apple Mail's split
    /// around an inline photo), and `htmlBodyPart`/`plainTextBodyPart` name the first leaf alone.
    func hasBodyContinuation(ofType type: String) -> Bool {
        allParts.contains { container in
            guard container.contentType == "multipart/mixed", !container.isAttachment else { return false }
            return zip(container.children, container.children.dropFirst()).contains { previous, next in
                let previousIsInlineFile = previous.children.isEmpty
                    && previous.disposition == "inline"
                    && (previous.isAttachment || !previous.contentType.hasPrefix("text/"))
                return previousIsInlineFile && next.children.isEmpty && !next.isAttachment && next.contentType == type
            }
        }
    }

    /// The Content-IDs (without angle brackets, lowercased) of every part, for matching `cid:`
    /// references in the HTML.
    var contentIDs: Set<String> {
        Set(allParts.compactMap { $0.contentID?.lowercased() })
    }
}

/// Transfer decodings that the shared `TransferEncodingDecoder` does not offer for raw bytes.
enum RawMIMETransferDecoding {
    /// Base64 over raw part bytes: line breaks and every other byte outside the alphabet are
    /// skipped (RFC 2045 §6.8), padding restored. Nil where what remains is not base64.
    static func base64(_ bytes: [UInt8]) -> Data? {
        var alphabet = [UInt8]()
        alphabet.reserveCapacity(bytes.count)
        for byte in bytes {
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "a")...UInt8(ascii: "z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "+"), UInt8(ascii: "/"):
                alphabet.append(byte)
            default:
                continue
            }
        }
        let remainder = alphabet.count % 4
        guard remainder != 1 else { return nil }
        if remainder > 0 {
            alphabet.append(contentsOf: repeatElement(UInt8(ascii: "="), count: 4 - remainder))
        }
        return Data(base64Encoded: Data(alphabet))
    }
}

/// Header-field parameter parsing (`type/subtype; name=value; name="quoted"`), with RFC 2231
/// extended and continued values.
enum RawMIMEHeaderParameters {
    /// The value before the first `;`, lowercased and trimmed, and the parameters after it.
    static func parse(_ value: String) -> (primary: String, parameters: [String: String]) {
        let segments = splitOutsideQuotes(value)
        let primary = (segments.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var plain: [String: String] = [:]
        var extended: [String: [(index: Int, value: String, encoded: Bool)]] = [:]
        for segment in segments.dropFirst() {
            guard let equals = segment.firstIndex(of: "=") else { continue }
            let rawName = segment[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            var rawValue = segment[segment.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if rawValue.count >= 2, rawValue.hasPrefix("\""), rawValue.hasSuffix("\"") {
                rawValue = String(rawValue.dropFirst().dropLast())
                    .replacingOccurrences(of: "\\\"", with: "\"")
                    .replacingOccurrences(of: "\\\\", with: "\\")
            }
            guard !rawName.isEmpty else { continue }
            if let star = rawName.firstIndex(of: "*") {
                // name*, name*0, name*0*, name*1 …
                let base = String(rawName[..<star])
                let suffix = rawName[rawName.index(after: star)...]
                let encoded = suffix.hasSuffix("*") || suffix.isEmpty
                let indexText = suffix.hasSuffix("*") ? String(suffix.dropLast()) : String(suffix)
                let index = Int(indexText) ?? 0
                extended[base, default: []].append((index: index, value: rawValue, encoded: encoded))
            } else if plain[rawName] == nil {
                plain[rawName] = rawValue
            }
        }
        for (name, pieces) in extended {
            let ordered = pieces.sorted { $0.index < $1.index }
            var charset: String?
            var joined = Data()
            for (offset, piece) in ordered.enumerated() {
                var text = piece.value
                if piece.encoded, offset == 0 {
                    // charset'language'value
                    let parts = text.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
                    if parts.count == 3 {
                        charset = String(parts[0]).lowercased()
                        text = String(parts[2])
                    }
                }
                joined.append(piece.encoded ? percentDecoded(text) : Data(text.utf8))
            }
            let decoded = BodyCharsetDecoder.decode(joined, charsetLabel: charset)
            // An extended value is the more precise one (RFC 2231 §4).
            plain[name] = decoded
        }
        return (primary, plain)
    }

    private static func percentDecoded(_ text: String) -> Data {
        var output = [UInt8]()
        let bytes = Array(text.utf8)
        var index = 0
        while index < bytes.count {
            if bytes[index] == UInt8(ascii: "%"), index + 2 < bytes.count,
               let value = UInt8(String(decoding: bytes[(index + 1)...(index + 2)], as: UTF8.self), radix: 16) {
                output.append(value)
                index += 3
            } else {
                output.append(bytes[index])
                index += 1
            }
        }
        return Data(output)
    }

    private static func splitOutsideQuotes(_ value: String) -> [String] {
        var segments: [String] = []
        var current = ""
        var inQuotes = false
        var escaped = false
        for character in value {
            if escaped {
                current.append(character)
                escaped = false
                continue
            }
            if character == "\\" && inQuotes {
                current.append(character)
                escaped = true
                continue
            }
            if character == "\"" { inQuotes.toggle() }
            if character == ";" && !inQuotes {
                segments.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }
        segments.append(current)
        return segments
    }
}

/// The parser's working state: the message's bytes, read but never changed.
private struct RawMIMEParserCore {
    let bytes: [UInt8]

    private static let lf: UInt8 = 10
    private static let cr: UInt8 = 13

    func parsePart(range: Range<Int>, path: String, depth: Int, defaultContentType: String) -> RawMIMEPart {
        var warnings: [String] = []
        let (headerRange, bodyRange, headerWarnings) = splitHeaderAndBody(range)
        warnings.append(contentsOf: headerWarnings)
        let headers = parseHeaders(headerRange, warnings: &warnings)

        func value(_ name: String) -> String? {
            headers.first { $0.name.lowercased() == name }?.value
        }

        let contentTypeValue = value("content-type")
        let parsedType = contentTypeValue.map(RawMIMEHeaderParameters.parse)
        var contentType = parsedType?.primary ?? defaultContentType
        if contentType.isEmpty || !contentType.contains("/") {
            if contentTypeValue != nil { warnings.append("unreadable Content-Type; read as \(defaultContentType)") }
            contentType = defaultContentType
        }
        let parameters = parsedType?.parameters ?? [:]
        let transferEncoding = value("content-transfer-encoding")?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let contentID = value("content-id").map(Self.strippingAngleBrackets)
        let parsedDisposition = value("content-disposition").map(RawMIMEHeaderParameters.parse)

        var children: [RawMIMEPart] = []
        if depth >= RawMIMEMessage.maximumDepth {
            if contentType.hasPrefix("multipart/") || contentType == "message/rfc822" {
                warnings.append("nesting deeper than \(RawMIMEMessage.maximumDepth) levels; not read further")
            }
        } else if contentType.hasPrefix("multipart/") {
            if let boundary = parameters["boundary"], !boundary.isEmpty {
                let childDefault = contentType == "multipart/digest" ? "message/rfc822" : "text/plain"
                let ranges = splitMultipart(bodyRange, boundary: boundary, warnings: &warnings)
                for (offset, childRange) in ranges.enumerated() {
                    let childPath = path.isEmpty ? "\(offset + 1)" : "\(path).\(offset + 1)"
                    children.append(
                        parsePart(range: childRange, path: childPath, depth: depth + 1, defaultContentType: childDefault)
                    )
                }
            } else {
                warnings.append("multipart without a boundary parameter; body kept whole")
            }
        } else if contentType == "message/rfc822" {
            if transferEncoding == nil || ["7bit", "8bit", "binary"].contains(transferEncoding!) {
                children.append(
                    parsePart(range: bodyRange, path: path.isEmpty ? "rfc822" : "\(path).rfc822", depth: depth + 1, defaultContentType: "text/plain")
                )
            } else {
                warnings.append("message/rfc822 with transfer encoding \(transferEncoding!) is not read as a message")
            }
        }

        return RawMIMEPart(
            path: path,
            depth: depth,
            headers: headers,
            contentType: contentType,
            contentTypeParameters: parameters,
            hasExplicitContentType: contentTypeValue != nil,
            transferEncoding: transferEncoding,
            contentID: contentID,
            disposition: parsedDisposition?.primary.isEmpty == false ? parsedDisposition?.primary : nil,
            dispositionParameters: parsedDisposition?.parameters ?? [:],
            headerRange: headerRange,
            bodyRange: bodyRange,
            children: children,
            warnings: warnings
        )
    }

    private static func strippingAngleBrackets(_ value: String) -> String {
        var trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("<") { trimmed.removeFirst() }
        if trimmed.hasSuffix(">") { trimmed.removeLast() }
        return trimmed
    }

    /// The end of the line that starts at `start` (the index of its LF, or `end`), and the
    /// index the next line starts at.
    private func lineEnd(from start: Int, end: Int) -> (contentEnd: Int, next: Int) {
        var index = start
        while index < end, bytes[index] != Self.lf { index += 1 }
        let next = index < end ? index + 1 : end
        var contentEnd = index
        if contentEnd > start, bytes[contentEnd - 1] == Self.cr { contentEnd -= 1 }
        return (contentEnd, next)
    }

    /// The header block runs to the first empty line; the body starts after it. A part whose
    /// first line is no header field has no headers at all (its whole range is body).
    private func splitHeaderAndBody(_ range: Range<Int>) -> (Range<Int>, Range<Int>, [String]) {
        guard !range.isEmpty else { return (range.lowerBound..<range.lowerBound, range, []) }
        let first = lineEnd(from: range.lowerBound, end: range.upperBound)
        if first.contentEnd == range.lowerBound {
            // Empty first line: no headers.
            return (range.lowerBound..<range.lowerBound, first.next..<range.upperBound, [])
        }
        if !looksLikeHeaderField(range.lowerBound..<first.contentEnd) {
            return (range.lowerBound..<range.lowerBound, range, ["no header block; whole part read as body"])
        }
        var lineStart = range.lowerBound
        while lineStart < range.upperBound {
            let line = lineEnd(from: lineStart, end: range.upperBound)
            if line.contentEnd == lineStart {
                return (range.lowerBound..<lineStart, line.next..<range.upperBound, [])
            }
            lineStart = line.next
        }
        return (range, range.upperBound..<range.upperBound, ["no blank line after the headers; body is empty"])
    }

    private func looksLikeHeaderField(_ line: Range<Int>) -> Bool {
        for index in line {
            let byte = bytes[index]
            if byte == UInt8(ascii: ":") { return index > line.lowerBound }
            // Field names are printable ASCII without space (RFC 5322 §3.6.8).
            if byte <= 32 || byte >= 127 { return false }
        }
        return false
    }

    private func parseHeaders(_ range: Range<Int>, warnings: inout [String]) -> [RawMIMEHeader] {
        var headers: [RawMIMEHeader] = []
        var currentName: String?
        var currentValue = ""
        var lineStart = range.lowerBound
        func flush() {
            if let name = currentName {
                headers.append(RawMIMEHeader(name: name, value: currentValue.trimmingCharacters(in: .whitespaces)))
            }
            currentName = nil
            currentValue = ""
        }
        while lineStart < range.upperBound {
            let line = lineEnd(from: lineStart, end: range.upperBound)
            let text = Self.headerText(bytes[lineStart..<line.contentEnd])
            if let first = text.first, first == " " || first == "\t" {
                if currentName != nil {
                    currentValue += " " + text.trimmingCharacters(in: .whitespaces)
                } else {
                    warnings.append("continuation line before any header field")
                }
            } else if let colon = text.firstIndex(of: ":") {
                flush()
                currentName = String(text[..<colon]).trimmingCharacters(in: .whitespaces)
                currentValue = String(text[text.index(after: colon)...])
            } else if !text.isEmpty {
                warnings.append("header line without a colon was skipped")
            }
            lineStart = line.next
        }
        flush()
        return headers
    }

    /// Header bytes should be ASCII (RFC 5322); UTF-8 is common (RFC 6532), and anything else
    /// is read as ISO-8859-1 so every byte stays visible.
    private static func headerText(_ slice: ArraySlice<UInt8>) -> String {
        if let utf8 = String(bytes: slice, encoding: .utf8) { return utf8 }
        return String(bytes: slice, encoding: .isoLatin1) ?? String(decoding: slice, as: UTF8.self)
    }

    /// The ranges of a multipart body's parts. A part ends where the line break before the next
    /// delimiter line begins (that break belongs to the delimiter, RFC 2046 §5.1.1).
    private func splitMultipart(_ range: Range<Int>, boundary: String, warnings: inout [String]) -> [Range<Int>] {
        let delimiter = Array(("--" + boundary).utf8)
        var parts: [Range<Int>] = []
        var partStart: Int?
        var sawClose = false
        var lineStart = range.lowerBound
        while lineStart < range.upperBound {
            let line = lineEnd(from: lineStart, end: range.upperBound)
            if let isClose = delimiterKind(lineStart..<line.contentEnd, delimiter: delimiter) {
                if let start = partStart {
                    // The part ends before the line break that precedes this delimiter line.
                    var end = lineStart
                    if end > start, bytes[end - 1] == Self.lf {
                        end -= 1
                        if end > start, bytes[end - 1] == Self.cr { end -= 1 }
                    }
                    parts.append(start..<max(start, end))
                }
                if isClose {
                    sawClose = true
                    partStart = nil
                    break
                }
                partStart = line.next
            }
            lineStart = line.next
        }
        if let start = partStart, !sawClose {
            parts.append(start..<range.upperBound)
            warnings.append("closing boundary missing; last part runs to the end")
        }
        if parts.isEmpty {
            warnings.append("no part found for boundary")
        }
        return parts
    }

    /// nil when the line is no delimiter; true for the closing one (`--boundary--`). Trailing
    /// whitespace after a delimiter is allowed (RFC 2046 §5.1.1).
    private func delimiterKind(_ line: Range<Int>, delimiter: [UInt8]) -> Bool? {
        guard line.count >= delimiter.count else { return nil }
        for (offset, byte) in delimiter.enumerated() where bytes[line.lowerBound + offset] != byte {
            return nil
        }
        var index = line.lowerBound + delimiter.count
        var isClose = false
        if index + 2 <= line.upperBound,
           bytes[index] == UInt8(ascii: "-"), bytes[index + 1] == UInt8(ascii: "-") {
            isClose = true
            index += 2
        }
        while index < line.upperBound {
            let byte = bytes[index]
            guard byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") else { return nil }
            index += 1
        }
        return isClose
    }
}
