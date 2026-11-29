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
/// 3. Otherwise the label's encoding, as WHATWG reads the label (`WHATWGCharset`, which headers
///    read through too and web's `TextDecoder` matches): a realistic mislabel such as
///    `shift_jis` with ① reads, where CoreFoundation's strict table lost the whole body.
/// 4. Otherwise UTF-8 with U+FFFD for what it cannot read, as every body was read before.
///
/// Read differently from web, on purpose or by its runtime: iso-2022-kr, which WHATWG maps to its
/// "replacement" decoder, so web reads those 7-bit bytes as UTF-8 and keeps the escapes where
/// iOS decodes them; and some big5 and euc-kr bytes, where Node's ICU and browsers differ from
/// each other. The charset parameter is read the same way on both (`TransferEncodingDecoder.charset`,
/// web's `charsetOf`): the first `charset=` wins even when empty, and a comment after the label
/// (RFC 2045's own example, `charset=us-ascii (Plain text)`) is cut off on both; CoreFoundation
/// read the label with its comment and `TextDecoder` refused it.
enum BodyCharsetDecoder {
    static func decode(_ bytes: Data, charsetLabel: String?) -> String {
        let label = charsetLabel?.lowercased()

        if let label, label.hasPrefix("iso-2022"),
           bytes.allSatisfy({ $0 < 0x80 }), bytes.contains(0x1B),
           let decoded = WHATWGCharset.decode(bytes, label: label) {
            return decoded
        }
        if let utf8 = String(data: bytes, encoding: .utf8) {
            return utf8
        }
        if let label, let decoded = WHATWGCharset.decode(bytes, label: label) {
            return decoded
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
