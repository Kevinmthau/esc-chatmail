import Foundation

/// Only the MIME identities from one full Gmail response, in document order.
struct GmailAttachmentSource: Sendable {
    struct DownloadResult: Sendable {
        var source: GmailAttachmentSource?
        var attemptedTokens: Set<String> = []
    }

    /// Owned by the recovery service or downloader on its own actor. A source
    /// is retained while the producing download or a forward is active. Replacing
    /// the collection at sign-out invalidates all its outstanding requests.
    struct Requests<Key: Hashable> {
        final class Request {
            fileprivate var readers = 0
            fileprivate var source: GmailAttachmentSource?
            fileprivate var attemptedTokens: [String: Set<String>] = [:]
        }

        private var requests: [Key: Request] = [:]

        mutating func begin(for key: Key) -> Request {
            let request = requests[key] ?? Request()
            requests[key] = request
            request.readers += 1
            return request
        }

        func record(_ source: @autoclosure () -> GmailAttachmentSource?, for key: Key) {
            guard let request = requests[key], request.source == nil else { return }
            request.source = source()
        }

        // A joining forward gets only this file’s attempts, including the
        // replacement token an already-running download may have exhausted.
        func recordAttempt(_ token: String, storageID: String, for key: Key) {
            requests[key]?.attemptedTokens[storageID, default: []].insert(token)
        }

        mutating func finish(_ request: Request, for key: Key, storageID: String? = nil) -> DownloadResult {
            guard requests[key] === request else { return DownloadResult() }
            request.readers -= 1
            if request.readers == 0 { requests[key] = nil }
            return DownloadResult(source: request.source, attemptedTokens: storageID.flatMap { request.attemptedTokens[$0] } ?? [])
        }
    }

    struct Metadata: Hashable, Sendable {
        let filename: String
        let mimeType: String
        let size: Int64
        let contentID: String?

        static func normalizedFilename(_ filename: String) -> String {
            filename.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }

        init(filename: String, mimeType: String, size: Int64, contentID: String?) {
            self.filename = Self.normalizedFilename(filename)
            self.mimeType = mimeType
            self.size = size
            self.contentID = EmailDocument.normalizedContentID(contentID)
        }

        init(_ info: AttachmentInfo) {
            self.init(filename: info.filename, mimeType: info.mimeType, size: Int64(info.size), contentID: info.contentId)
        }

        init(_ row: Attachment) {
            self.init(filename: row.filename, mimeType: row.mimeType, size: row.byteSize, contentID: row.contentId)
        }
    }

    struct Position: Sendable {
        let partID: String
        let ordinal: Int
    }

    struct Part: Sendable {
        let position: Position
        var partID: String { position.partID }
        let info: AttachmentInfo
        var attachmentID: String { info.id }
        let metadata: Metadata
    }

    let parts: [Part]

    init?(payload: MessagePart) {
        let files = MessageProcessor.extractAttachments(from: payload, includeInlineBytes: false)
        let parts = files.compactMap { info -> Part? in
            guard let position = info.sourcePosition else { return nil }
            return Part(position: position, info: info, metadata: Metadata(info))
        }
        guard parts.count == files.count else { return nil }
        self.parts = parts
    }

    /// A stored remote row of this immutable message can map by metadata
    /// only if exactly one of its remote source parts has that metadata.
    func downloadPart(for metadata: Metadata, expectedPartID: String?) -> Part? {
        let matches = parts.filter { !$0.attachmentID.hasPrefix("local_") && $0.metadata == metadata }
        if let expectedPartID { return matches.first { $0.partID == expectedPartID } }
        return matches.count == 1 ? matches[0] : nil
    }
}
