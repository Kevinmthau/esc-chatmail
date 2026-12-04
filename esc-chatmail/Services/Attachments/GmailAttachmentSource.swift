import Foundation

/// Only the MIME identities from one full Gmail response, in document order.
struct GmailAttachmentSource: Sendable {
    /// Owned by the recovery service or downloader on its own actor. A source
    /// is retained while the producing download or a forward is active. Replacing
    /// the collection at sign-out invalidates all its outstanding requests.
    struct Requests<Key: Hashable> {
        final class Request {
            fileprivate var readers = 0
            fileprivate var source: GmailAttachmentSource?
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

        mutating func finish(_ request: Request, for key: Key) -> GmailAttachmentSource? {
            guard requests[key] === request else { return nil }
            request.readers -= 1
            if request.readers == 0 { requests[key] = nil }
            return request.source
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

    struct Part: Sendable {
        let partID: String
        let info: AttachmentInfo
        var attachmentID: String { info.id }
        let metadata: Metadata
    }

    let parts: [Part]

    var hasEqualMetadataRemoteParts: Bool {
        var seen = Set<Metadata>()
        return parts.contains { !$0.attachmentID.hasPrefix("local_") && !seen.insert($0.metadata).inserted }
    }

    init?(payload: MessagePart) {
        var parts: [Part] = []
        var partIDs = Set<String>()
        var attachmentIDs = Set<String>()
        var complete = true
        MessageProcessor.visitAttachmentParts(in: payload, includeInlineBytes: false) { part, info in
            guard let partID = part.partId, partIDs.insert(partID).inserted,
                  !info.id.isEmpty, attachmentIDs.insert(info.id).inserted else {
                complete = false
                return
            }
            parts.append(Part(partID: partID, info: info, metadata: Metadata(info)))
        }
        guard complete else { return nil }
        self.parts = parts
    }

    /// A stored remote row of this immutable message can map by metadata
    /// only if exactly one of its remote source parts has that metadata.
    func uniqueDownloadToken(for metadata: Metadata) -> String? {
        let matches = parts.filter { !$0.attachmentID.hasPrefix("local_") && $0.metadata == metadata }
        return matches.count == 1 ? matches[0].attachmentID : nil
    }
}
