import Foundation

/// Reads the bytes of a body part fetched by attachmentId as text, by the charset its
/// Content-Type declares (architecture review 2026-11, gap-mime-decoding-i18n#1). Those bytes
/// are the sender's own (`attachments.get` returns them as they are), so a windows-1252 or
/// Shift_JIS body read as UTF-8 had every non-ASCII character turned into U+FFFD.
///
/// An inline `body.data` is never read here: Gmail serves an inline text part as UTF-8 whatever
/// its label (measured outside this repository across 16 charsets), and reading it by its label
/// would turn ordinary windows-1252 mail into mojibake. `web/src/mime/fetchedBody.ts` ports this.
///
/// It never fails and never guesses a charset the part does not name:
/// 1. ASCII bytes holding ESC with an ISO-2022 label are that label's encoding: ISO-2022-JP is
///    7-bit and reads as valid UTF-8, so strict UTF-8 alone would keep its escape sequences.
/// 2. Bytes that are valid UTF-8 are UTF-8, whatever the label says (a mislabelled part).
/// 3. Otherwise the label's encoding (`RFC2047Decoder.stringEncoding(forCharset:)`).
/// 4. Otherwise UTF-8 with U+FFFD for what it cannot read, as every body was read before.
enum BodyCharsetDecoder {
    static func decode(_ bytes: Data, charsetLabel: String?) -> String {
        let label = charsetLabel?.lowercased()
        let encoding = label.flatMap(RFC2047Decoder.stringEncoding(forCharset:))

        if let label, label.hasPrefix("iso-2022"), let encoding,
           bytes.allSatisfy({ $0 < 0x80 }), bytes.contains(0x1B),
           let decoded = String(data: bytes, encoding: encoding) {
            return decoded
        }
        if let utf8 = String(data: bytes, encoding: .utf8) {
            return utf8
        }
        if let encoding, let decoded = String(data: bytes, encoding: encoding) {
            return decoded
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
