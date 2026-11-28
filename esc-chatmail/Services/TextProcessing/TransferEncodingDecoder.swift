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
/// Even a part that names quoted-printable is taken as it is where it shows it was decoded
/// already, or where decoding it would damage it. Two checks, each logged as a `mime-decoding`
/// diagnostic:
/// - Proof: an `=` followed by neither two hex digits nor a line break, which QP cannot write
///   (it spells `=` as `=3D`). Malformed QP a sender wrote is therefore kept as written, not
///   decoded. A soft break padded by transport (`= \r\n`) counts as proof too; a capture would
///   say whether Gmail ever sends one.
/// - Damage: a decode whose output gains a C0 control other than tab, line feed and carriage
///   return, or (where the part is UTF-8) is not valid UTF-8. That is what decoding text a
///   second time makes: `?id=12345` into `?id`, U+0012, `345`; `pwd=AbCd` into U+FFFD `Cd`.
/// What neither check catches stays open: QP-labelled text whose every `=` is valid hex and
/// decodes to clean UTF-8 (`Total =20 items`, `a=3Db`) is decoded a second time if Gmail has
/// already decoded it. The evidence points that way (an outside test got valid UTF-8 back for
/// an iso-8859-2 QP message), but no `format=full` response has been captured here; one would
/// settle it, and then the header branch goes or stays.
///
/// Nothing here throws, and nothing fails a message: a decode that cannot be made yields the
/// text or bytes it was given (`processGmailMessage`'s throw contract).
enum TransferEncodingDecoder {

    /// The part's Content-Transfer-Encoding, lowercased, or nil where it has none.
    static func contentTransferEncoding(in headers: [MessageHeader]?) -> String? {
        headers?.first { $0.name.lowercased() == "content-transfer-encoding" }?.value.lowercased()
    }

    /// The charset parameter of the part's Content-Type, lowercased, or nil. The label ends at the
    /// first space or `(`, so a comment after it (RFC 2045's `charset=us-ascii (Plain text)`) is
    /// not part of it; web's `charsetOf` reads it the same way.
    static func charset(in headers: [MessageHeader]?) -> String? {
        guard let contentType = headers?.first(where: { $0.name.lowercased() == "content-type" })?.value else {
            return nil
        }
        for parameter in contentType.split(separator: ";").dropFirst() {
            let pair = parameter.split(separator: "=", maxSplits: 1)
            guard pair.count == 2,
                  pair[0].trimmingCharacters(in: .whitespaces).lowercased() == "charset" else { continue }
            let trimmed = pair[1].trimmingCharacters(in: .whitespaces)
            let label = trimmed.prefix { $0 != " " && $0 != "\t" && $0 != "(" }
            let value = label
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
        let label = charset(in: headers)
        let decoded = decodingQuotedPrintableIfNamed(
            bytes,
            contentTransferEncoding: contentTransferEncoding(in: headers),
            requiresUTF8: label.map(WHATWGCharset.isUTF8) ?? true
        )
        return BodyCharsetDecoder.decode(decoded, charsetLabel: label)
    }

    /// `text` with quoted-printable decoded where `contentTransferEncoding` names it, unless the
    /// text proves it was decoded already or decoding it would damage it (above). An inline part
    /// is UTF-8, so its decode must be too.
    static func decodingQuotedPrintableIfNamed(_ text: String, contentTransferEncoding: String?) -> String {
        guard contentTransferEncoding?.contains("quoted-printable") == true else { return text }
        let input = Array(text.utf8)
        guard !isProvablyDecoded(input) else {
            logKept("already decoded", byteCount: input.count)
            return text
        }
        let output = QuotedPrintableDecoder.decodeToData(input)
        guard !decodeDamages(input: input, output: output, requiresUTF8: true),
              let decoded = String(data: output, encoding: .utf8) else {
            logKept("its decode would gain a control character or invalid UTF-8", byteCount: input.count)
            return text
        }
        return decoded
    }

    /// `bytes` with quoted-printable decoded where `contentTransferEncoding` names it, by the same
    /// rule: the bytes of a part fetched by attachmentId, which are the sender's own and are read
    /// by their charset after, so they must be valid UTF-8 only where the part is UTF-8.
    static func decodingQuotedPrintableIfNamed(
        _ bytes: Data,
        contentTransferEncoding: String?,
        requiresUTF8: Bool
    ) -> Data {
        guard contentTransferEncoding?.contains("quoted-printable") == true else { return bytes }
        let input = Array(bytes)
        guard !isProvablyDecoded(input) else {
            logKept("already decoded", byteCount: input.count)
            return bytes
        }
        let output = QuotedPrintableDecoder.decodeToData(input)
        guard !decodeDamages(input: input, output: output, requiresUTF8: requiresUTF8) else {
            logKept("its decode would gain a control character or invalid UTF-8", byteCount: input.count)
            return bytes
        }
        return output
    }

    /// Whether a decode of `input` to `output` gained a C0 control other than tab, line feed and
    /// carriage return, or, where `requiresUTF8`, left bytes that are not valid UTF-8.
    static func decodeDamages(input: [UInt8], output: Data, requiresUTF8: Bool) -> Bool {
        if controlCount(in: output) > controlCount(in: input) { return true }
        return requiresUTF8 && String(data: output, encoding: .utf8) == nil
    }

    private static func controlCount<Bytes: Sequence>(in bytes: Bytes) -> Int where Bytes.Element == UInt8 {
        bytes.reduce(0) { count, byte in
            byte < 0x20 && byte != 0x09 && byte != 0x0A && byte != 0x0D ? count + 1 : count
        }
    }

    private static func logKept(_ reason: String, byteCount: Int) {
        Log.diagnostic(
            .mimeDecoding,
            "A part labelled quoted-printable was kept as received: \(reason) (\(byteCount) bytes)",
            category: .sync
        )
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
