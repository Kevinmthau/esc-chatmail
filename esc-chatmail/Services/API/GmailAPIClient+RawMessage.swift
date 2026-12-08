import Foundation

// MARK: - Raw message (Developer Tools)

/// `users.messages.get` with `format=raw`: the message's metadata and the whole RFC 822 message,
/// base64url-encoded, exactly as Gmail stores it. Only Developer Tools asks for it, one message
/// at a time when the user picks an action (`MessageDebugInspector`); sync never does.
struct GmailRawMessageResponse: Codable {
    let id: String
    let threadId: String?
    let labelIds: [String]?
    let snippet: String?
    let historyId: String?
    let internalDate: String?
    let sizeEstimate: Int?
    let raw: String?
}

/// Why a raw fetch gave no message.
enum RawMessageFetchError: LocalizedError, Equatable {
    /// Gmail answered without a `raw` field.
    case missingRawField
    /// The `raw` field was not base64url.
    case undecodableRawField

    var errorDescription: String? {
        switch self {
        case .missingRawField:
            return "Gmail returned no original message."
        case .undecodableRawField:
            return "Gmail's original message could not be decoded."
        }
    }
}

extension GmailAPIClient {
    /// The original message as Gmail delivered it: the bytes of its RFC 822 source, decoded
    /// from base64url and otherwise untouched (no line-ending, charset or header change). A read,
    /// so it rides the ordinary retrying path like every other `messages.get`.
    nonisolated func getRawMessage(id: String) async throws -> RawEmailMessage {
        let url = try buildURL(
            endpoint: APIEndpoints.message(id: id),
            queryItems: [URLQueryItem(name: "format", value: "raw")]
        )
        let request = try await authenticatedRequest(url: url)
        let response: GmailRawMessageResponse = try await performRequestWithRetry(
            request,
            allowsRetransmission: true
        )
        return try RawEmailMessage(response: response)
    }
}
