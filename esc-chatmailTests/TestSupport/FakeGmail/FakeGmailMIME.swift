import Foundation
@testable import esc_chatmail

/// How `FakeGmailMailbox` reads a message sent through `users.messages.send`: the
/// `multipart/related` upload, then the RFC 822 message into the `MessagePart` tree
/// `users.messages.get` answers with. It reads what `MimeBuilder` writes (CRLF lines, `7bit`,
/// `8bit`, `binary` and `base64` transfer encodings, nested multiparts) and refuses the rest
/// (`Unsupported`), which the mailbox records as unhandled. A message part's `body.data` is
/// base64url, as Gmail's is, and holds the part decoded.
enum FakeGmailMIME {
    struct Unsupported: Error, CustomStringConvertible {
        let reason: String
        var description: String { reason }
    }

    struct Entity {
        let headers: [MessageHeader]
        let body: Data

        var contentType: String? {
            header("Content-Type")
        }

        func header(_ name: String) -> String? {
            headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
        }
    }

    private static let crlf = Data("\r\n".utf8)

    /// Splits an entity at its first blank line into unfolded headers and body.
    static func entity(_ data: Data) -> Entity? {
        let separator = data.range(of: Data("\r\n\r\n".utf8))
        guard let separator else {
            return Entity(headers: headers(in: data), body: Data())
        }
        return Entity(
            headers: headers(in: data.subdata(in: data.startIndex..<separator.lowerBound)),
            body: data.subdata(in: separator.upperBound..<data.endIndex)
        )
    }

    /// The bodies of a multipart entity's parts, each without the delimiter lines around it.
    /// Nil where the boundary never appears.
    static func multipartBodies(of data: Data, boundary: String) -> [Data]? {
        let normalized = crlf + data
        let delimiter = Data("\r\n--\(boundary)".utf8)
        var chunks: [Data] = []
        var searchStart = normalized.startIndex
        var chunkStart: Data.Index?
        while let found = normalized.range(of: delimiter, in: searchStart..<normalized.endIndex) {
            if let start = chunkStart {
                chunks.append(normalized.subdata(in: start..<found.lowerBound))
            }
            let rest = normalized.subdata(in: found.upperBound..<normalized.endIndex)
            if rest.starts(with: Data("--".utf8)) { return chunks }
            guard let lineEnd = normalized.range(of: crlf, in: found.upperBound..<normalized.endIndex) else {
                return nil
            }
            chunkStart = lineEnd.upperBound
            searchStart = lineEnd.upperBound
        }
        return chunks.isEmpty ? nil : chunks
    }

    /// The `MessagePart` tree Gmail stores for one entity.
    static func messagePart(of data: Data, partId: String) throws -> MessagePart {
        guard let entity = entity(data) else { throw Unsupported(reason: "an entity with no headers") }
        let contentType = entity.contentType ?? "text/plain; charset=US-ASCII"
        let mimeType = contentType.split(separator: ";").first.map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        } ?? "text/plain"

        if mimeType.hasPrefix("multipart/") {
            guard let boundary = parameter("boundary", of: contentType),
                  let bodies = multipartBodies(of: entity.body, boundary: boundary) else {
                throw Unsupported(reason: "a \(mimeType) with no readable boundary")
            }
            let parts = try bodies.enumerated().map { index, body in
                try messagePart(of: body, partId: partId.isEmpty ? String(index) : "\(partId).\(index)")
            }
            return MessagePart(
                partId: partId,
                mimeType: mimeType,
                filename: "",
                headers: entity.headers,
                body: MessageBody(size: 0, data: nil, attachmentId: nil),
                parts: parts
            )
        }

        let decoded: Data
        switch (entity.header("Content-Transfer-Encoding") ?? "7bit").trimmingCharacters(in: .whitespaces).lowercased() {
        case "7bit", "8bit", "binary":
            decoded = entity.body
        case "base64":
            let text = String(decoding: entity.body, as: UTF8.self).filter { !$0.isWhitespace }
            guard let bytes = Data(base64Encoded: text) else { throw Unsupported(reason: "base64 that does not decode") }
            decoded = bytes
        case let other:
            throw Unsupported(reason: "the \(other) transfer encoding")
        }
        let filename = entity.header("Content-Disposition").flatMap { parameter("filename", of: $0) }
            ?? parameter("name", of: contentType)
            ?? ""
        return MessagePart(
            partId: partId,
            mimeType: mimeType,
            filename: filename,
            headers: entity.headers,
            body: MessageBody(size: decoded.count, data: FakeGmailMailbox.base64URL(decoded), attachmentId: nil),
            parts: nil
        )
    }

    /// The first plain-text part's text, its whitespace collapsed, cut at 100 characters: the
    /// fake's stand-in for Gmail's snippet.
    static func snippet(of part: MessagePart) -> String {
        if part.mimeType == "text/plain", part.filename?.isEmpty ?? true,
           let data = part.body?.data.flatMap({ Data(base64UrlEncoded: $0) }) {
            let words = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace)
            return String(words.joined(separator: " ").prefix(100))
        }
        for child in part.parts ?? [] {
            let text = snippet(of: child)
            if !text.isEmpty { return text }
        }
        return ""
    }

    /// A header parameter's value (`boundary=…`, `filename="…"`), unquoted.
    static func parameter(_ name: String, of headerValue: String) -> String? {
        for piece in headerValue.split(separator: ";").dropFirst() {
            let pair = piece.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2, pair[0].caseInsensitiveCompare(name) == .orderedSame else { continue }
            return pair[1].trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        }
        return nil
    }

    private static func headers(in data: Data) -> [MessageHeader] {
        var headers: [MessageHeader] = []
        for line in String(decoding: data, as: UTF8.self).components(separatedBy: "\r\n") {
            if let first = line.first, first == " " || first == "\t", let last = headers.popLast() {
                headers.append(MessageHeader(name: last.name, value: last.value + " " + line.trimmingCharacters(in: .whitespaces)))
                continue
            }
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers.append(
                MessageHeader(
                    name: String(line[..<colon]),
                    value: line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                )
            )
        }
        return headers
    }
}
