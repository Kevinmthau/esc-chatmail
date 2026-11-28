import Foundation

/// Transfer decoding of a MIME part's body, the one copy that sync (`MessageProcessor`), the
/// on-demand HTML recovery (`HTMLContentRecoveryService`) and the raw-source reader
/// (`RawEmailSourceSanitizer`) share. Each kept a copy of its own until 2026-11-28, and three
/// of them decoded quoted-printable by a guess (architecture review 2026-11,
/// gap-mime-decoding-i18n#3, #5); `web/src/mime/decode.ts` ports the rules.
///
/// Quoted-printable is decoded only where the part's own Content-Transfer-Encoding names it. A
/// part with no such header is 7bit (RFC 2045 §6.1) and is taken as it is: the guess it
/// replaced decoded any text holding `=\n`, `=3d`, `=3c` or `=3e`, which turned a reset link's
/// `?id=12345` into `?id`, U+0012, `345` and decoded embedded raw source a second time.
///
/// Even a part that names quoted-printable is taken as it is where its text proves it was
/// decoded already: an `=` followed by neither two hex digits nor a line break, which QP
/// cannot write (it spells `=` as `=3D`). Whether Gmail's `format=full` hands such a part over
/// still encoded has not been measured; this is the interim rule until a captured response
/// settles it, and each such part logs a `mime-decoding` diagnostic. If Gmail turns out to
/// decode, the header branch goes; if it does not, the check costs only the malformed QP a
/// sender wrote, which is decoded as it was.
///
/// Nothing here throws, and nothing fails a message: a decode that cannot be made yields the
/// text or bytes it was given (`processGmailMessage`'s throw contract).
enum TransferEncodingDecoder {

    /// The part's Content-Transfer-Encoding, lowercased, or nil where it has none.
    static func contentTransferEncoding(in headers: [MessageHeader]?) -> String? {
        headers?.first { $0.name.lowercased() == "content-transfer-encoding" }?.value.lowercased()
    }

    /// The charset parameter of the part's Content-Type, lowercased, or nil.
    static func charset(in headers: [MessageHeader]?) -> String? {
        guard let contentType = headers?.first(where: { $0.name.lowercased() == "content-type" })?.value else {
            return nil
        }
        for parameter in contentType.split(separator: ";").dropFirst() {
            let pair = parameter.split(separator: "=", maxSplits: 1)
            guard pair.count == 2,
                  pair[0].trimmingCharacters(in: .whitespaces).lowercased() == "charset" else { continue }
            let value = pair[1].trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                .lowercased()
            return value.isEmpty ? nil : value
        }
        return nil
    }

    /// Gmail's base64url `body.data` as bytes. Permissive, since a refused decode drops the whole
    /// part: whitespace is removed, missing padding restored, unknown characters ignored.
    static func gmailBodyBytes(_ data: String) -> Data? {
        let base64String = data
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\t", with: "")
            .replacingOccurrences(of: " ", with: "")

        var paddedBase64 = base64String
        let remainder = base64String.count % 4
        if remainder > 0 {
            paddedBase64 = base64String + String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: paddedBase64, options: [.ignoreUnknownCharacters])
    }

    /// The text of an inline `body.data`. Gmail serves an inline text part as UTF-8 whatever its
    /// label (measured outside this repository across 16 charsets; gap-mime-decoding-i18n#1), so
    /// it is never decoded by its charset label; then quoted-printable where the header names it.
    static func inlineBodyText(_ data: String, headers: [MessageHeader]?) -> String? {
        guard let bytes = gmailBodyBytes(data) else { return nil }
        return decodingQuotedPrintableIfNamed(
            String(decoding: bytes, as: UTF8.self),
            contentTransferEncoding: contentTransferEncoding(in: headers)
        )
    }

    /// The text of a part fetched by attachmentId: the sender's own bytes, quoted-printable
    /// decoded on the bytes where the header names it, then read by the part's charset
    /// (`BodyCharsetDecoder`). Read as UTF-8 before, a windows-1252 or Shift_JIS body lost every
    /// non-ASCII character to U+FFFD (gap-mime-decoding-i18n#1).
    static func fetchedBodyText(_ bytes: Data, headers: [MessageHeader]?) -> String {
        let decoded = decodingQuotedPrintableIfNamed(bytes, contentTransferEncoding: contentTransferEncoding(in: headers))
        return BodyCharsetDecoder.decode(decoded, charsetLabel: charset(in: headers))
    }

    /// `text` with quoted-printable decoded where `contentTransferEncoding` names it and the
    /// text does not prove it was decoded already.
    static func decodingQuotedPrintableIfNamed(_ text: String, contentTransferEncoding: String?) -> String {
        guard contentTransferEncoding?.contains("quoted-printable") == true else { return text }
        guard !isProvablyDecoded(Array(text.utf8)) else {
            Log.diagnostic(
                .mimeDecoding,
                "A part labelled quoted-printable was already decoded; kept as it is (\(text.utf8.count) bytes)",
                category: .sync
            )
            return text
        }
        return QuotedPrintableDecoder.decode(text)
    }

    /// `bytes` with quoted-printable decoded where `contentTransferEncoding` names it and the
    /// bytes do not prove they were decoded already: the same rule on the bytes of a part
    /// fetched by attachmentId, which are the sender's own and are read by their charset after.
    static func decodingQuotedPrintableIfNamed(_ bytes: Data, contentTransferEncoding: String?) -> Data {
        guard contentTransferEncoding?.contains("quoted-printable") == true else { return bytes }
        let array = Array(bytes)
        guard !isProvablyDecoded(array) else {
            Log.diagnostic(
                .mimeDecoding,
                "A fetched part labelled quoted-printable was already decoded; kept as it is (\(array.count) bytes)",
                category: .sync
            )
            return bytes
        }
        return QuotedPrintableDecoder.decodeToData(array)
    }

    /// Quoted-printable decoded with no question asked, for a raw-source inner part whose own
    /// header named it (`RawEmailSourceSanitizer`): raw source is the sender's bytes as written,
    /// so its parts are encoded as their headers say.
    static func quotedPrintableText(_ text: String) -> String {
        QuotedPrintableDecoder.decode(text)
    }

    /// Standard base64 (not Gmail's base64url) as UTF-8 text, for a raw-source inner part:
    /// whitespace removed and padding restored, any other unknown character refused.
    static func base64Text(_ text: String) -> String? {
        let compact = text
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\t", with: "")
            .replacingOccurrences(of: " ", with: "")
        guard !compact.isEmpty else { return nil }
        let remainder = compact.count % 4
        let padded = remainder == 0 ? compact : compact + String(repeating: "=", count: 4 - remainder)
        guard let data = Data(base64Encoded: padded) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Whether the bytes hold an `=` quoted-printable cannot have written: one followed by
    /// neither two hex digits (either case) nor a line break. An `=` at the very end is a soft
    /// break with its line break lost, not proof.
    static func isProvablyDecoded(_ bytes: [UInt8]) -> Bool {
        var index = 0
        while index < bytes.count {
            guard bytes[index] == 61 else { // '='
                index += 1
                continue
            }
            let next = index + 1
            guard next < bytes.count else { return false }
            if bytes[next] == 10 || bytes[next] == 13 { // \n, \r
                index += 2
                continue
            }
            guard next + 1 < bytes.count,
                  QuotedPrintableDecoder.isHexDigit(bytes[next]),
                  QuotedPrintableDecoder.isHexDigit(bytes[next + 1]) else {
                return true
            }
            index += 3
        }
        return false
    }
}
