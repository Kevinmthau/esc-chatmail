import Foundation

/// One message's original RFC 822 source as the provider delivered it, held as bytes: never a
/// `String`, so nothing (a charset guess, a line-ending normalization) can change it between
/// Gmail's answer and an exported `.eml`. Fetched on demand only (`GmailAPIClient.getRawMessage`),
/// never stored in Core Data, and written to disk only into `MessageDebugExportDirectory`.
struct RawEmailMessage: Equatable, Sendable {
    let gmailMessageID: String
    let threadID: String?
    let labelIDs: [String]
    let internalDate: Date?
    let sizeEstimate: Int?
    let data: Data

    init(
        gmailMessageID: String,
        threadID: String? = nil,
        labelIDs: [String] = [],
        internalDate: Date? = nil,
        sizeEstimate: Int? = nil,
        data: Data
    ) {
        self.gmailMessageID = gmailMessageID
        self.threadID = threadID
        self.labelIDs = labelIDs
        self.internalDate = internalDate
        self.sizeEstimate = sizeEstimate
        self.data = data
    }

    init(response: GmailRawMessageResponse) throws {
        guard let raw = response.raw else { throw RawMessageFetchError.missingRawField }
        guard let data = Self.decodeBase64URL(raw) else { throw RawMessageFetchError.undecodableRawField }
        self.init(
            gmailMessageID: response.id,
            threadID: response.threadId,
            labelIDs: response.labelIds ?? [],
            internalDate: response.internalDate.flatMap(Double.init).map { Date(timeIntervalSince1970: $0 / 1000) },
            sizeEstimate: response.sizeEstimate,
            data: data
        )
    }

    /// Strict base64url (RFC 4648 §5), padding optional. Only whitespace a JSON writer might
    /// have wrapped the value with is skipped; any other character refuses the whole value, so
    /// a decode can never silently drop bytes of the original.
    static func decodeBase64URL(_ text: String) -> Data? {
        var bytes = [UInt8]()
        bytes.reserveCapacity(text.utf8.count + 3)
        for byte in text.utf8 {
            switch byte {
            case UInt8(ascii: "-"): bytes.append(UInt8(ascii: "+"))
            case UInt8(ascii: "_"): bytes.append(UInt8(ascii: "/"))
            case UInt8(ascii: "\r"), UInt8(ascii: "\n"), UInt8(ascii: " "), UInt8(ascii: "\t"): continue
            default: bytes.append(byte)
            }
        }
        while bytes.last == UInt8(ascii: "=") { bytes.removeLast() }
        let remainder = bytes.count % 4
        guard remainder != 1 else { return nil }
        if remainder > 0 {
            bytes.append(contentsOf: repeatElement(UInt8(ascii: "="), count: 4 - remainder))
        }
        return Data(base64Encoded: Data(bytes))
    }

    /// The inverse of `decodeBase64URL`, unpadded as Gmail writes it. Tests and the fake use it.
    static func encodeBase64URL(_ data: Data) -> String {
        var text = data.base64EncodedString()
        text = text.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        while text.hasSuffix("=") { text.removeLast() }
        return text
    }
}
