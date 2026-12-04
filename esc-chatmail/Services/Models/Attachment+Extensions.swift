import Foundation
import CoreData

extension Attachment {
    @nonobjc public class func fetchRequest() -> NSFetchRequest<Attachment> {
        return NSFetchRequest<Attachment>(entityName: "Attachment")
    }

    @NSManaged public var id: String?
    /// The immutable Gmail MIME part and its position among this message’s files.
    /// History and file paths keep using the original attachment ID.
    @NSManaged public var gmailPartID: String?
    /// A matched legacy copy gets the same ordinal after its original bytes are verified.
    @NSManaged public var gmailPartOrdinal: NSNumber?
    @NSManaged public var contentId: String?
    @NSManaged public var filename: String
    @NSManaged public var mimeType: String
    @NSManaged public var stateRaw: String
    @NSManaged public var localURL: String?
    @NSManaged public var previewURL: String?
    @NSManaged public var lastDownloadFailedAt: Date?
    /// True once the content eviction pass has removed this attachment's
    /// downloaded original from disk to save space while keeping its preview
    /// (model 9; scalability review step 12; `ContentEvictionPass`). An
    /// evicted original is fetched again only for a use that needs the full
    /// file (Quick Look, Open, Save, a forward), never because its chat was
    /// drawn: the attachment views ask `needsRedownloadToDraw` as they appear,
    /// which reads it, and the full-file uses ask `needsRedownload`, which does
    /// not. Cleared by the download that stores the original again
    /// (`AttachmentDownloader`). Never set for a `local_` original, which
    /// cannot be downloaded again. Not optional, default NO: model 9's
    /// migration gives every existing row NO (`InverselessSelfEdgeV9MigrationTests`).
    @NSManaged public var originalEvicted: Bool
    @NSManaged public var byteSize: Int64
    @NSManaged public var pageCount: Int16
    @NSManaged public var width: Int16
    @NSManaged public var height: Int16
    @NSManaged public var message: Message?

    /// Rows inferred from metadata alone can have a part ID without a verified position.
    var verifiedGmailPartID: String? { gmailPartOrdinal == nil ? nil : gmailPartID }

    func recordGmailPosition(_ position: GmailAttachmentSource.Position?) {
        guard let position, gmailPartOrdinal == nil || gmailPartID == position.partID else { return }
        if gmailPartID != position.partID { gmailPartID = position.partID }
        if gmailPartOrdinal?.intValue != position.ordinal {
            gmailPartOrdinal = NSNumber(value: position.ordinal)
        }
    }

    /// Whether this is a locally-created attachment (not yet synced)
    var isLocalAttachment: Bool {
        id?.starts(with: "local_") == true
    }

    /// Type-safe accessor for id (alias for consistency)
    var attachmentId: String? {
        id
    }

    /// Type-safe accessor for localURL (alias for consistency)
    var localURLValue: String? {
        localURL
    }

    /// Type-safe accessor for previewURL (alias for consistency)
    var previewURLValue: String? {
        previewURL
    }

    /// Collision-safe local path for rendering or opening attachment bytes.
    /// Legacy ID-only paths for remote attachments remain persisted only long
    /// enough to trigger migration and must never be exposed to a reader.
    var readableLocalURLValue: String? {
        readableStoragePath(localURL)
    }

    /// Collision-safe preview path for rendering attachment thumbnails.
    var readablePreviewURLValue: String? {
        readableStoragePath(previewURL)
    }

    /// Type-safe accessor for filename with default
    var filenameValue: String {
        filename
    }

    /// Type-safe accessor for mimeType with default
    var mimeTypeValue: String {
        mimeType
    }

    var isCalendarInviteAttachment: Bool {
        let normalizedMimeType = mimeType
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let normalizedFilename = filename
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        return normalizedMimeType.hasPrefix("text/calendar") ||
            normalizedMimeType == "application/ics" ||
            normalizedMimeType == "application/ical" ||
            normalizedMimeType == "application/x-ical" ||
            normalizedFilename.hasSuffix(".ics")
    }

    /// What an attachment view asks as it appears: whether drawing this attachment needs a
    /// download. `needsRedownload`, except for an original the content eviction pass removed
    /// (`originalEvicted`): the view draws that one from its preview, which the pass keeps, so it
    /// needs a download only once the preview is gone too. Without this every evicted original
    /// was downloaded again as soon as its chat was shown, which undid the eviction.
    var needsRedownloadToDraw: Bool {
        guard originalEvicted, state == .downloaded else { return needsRedownload }
        guard let previewPath = readablePreviewURLValue,
              let previewURL = AttachmentPaths.fullURL(for: previewPath) else {
            return true
        }
        return !FileManager.default.fileExists(atPath: previewURL.path)
    }

    /// An original the content eviction pass removed whose preview is still on disk, the row
    /// drawn from that preview. A download of it (for a forward, Quick Look, the Mac's Open and
    /// Save) only puts the original back (`AttachmentDownloader`): the row stays `downloaded`
    /// while it runs, its preview is neither made again nor removed, and a download that fails
    /// leaves the row and its preview as they were. Without that a re-download that failed
    /// offline removed the preview and marked the row failed, which turned a photo the chat drew
    /// into a failed card.
    ///
    /// The original must be gone too. One on disk with the marker still set is not evicted
    /// whatever the marker says, and a download of it is an ordinary one: taken as a restore it
    /// was a row whose original another write had put back, and a full disk then took the
    /// out-of-space branch, which keeps an original it found there and removes the preview.
    var isEvictedOriginalBesideItsPreview: Bool {
        guard originalEvicted, state == .downloaded, !needsRedownloadToDraw else { return false }
        guard let localPath = localURL, let originalURL = AttachmentPaths.fullURL(for: localPath) else {
            return true
        }
        return !FileManager.default.fileExists(atPath: originalURL.path)
    }

    /// Whether this attachment is marked as downloaded but the file is missing from disk: the
    /// question of every use that needs the full file (a forward, Quick Look, the Mac's Open and
    /// Save), which an evicted original answers true. The views ask `needsRedownloadToDraw`.
    var needsRedownload: Bool {
        guard state == .downloaded || state == .uploaded else { return false }
        guard let localPath = localURL else { return true }
        guard let fullURL = AttachmentPaths.fullURL(for: localPath) else { return true }
        guard FileManager.default.fileExists(atPath: fullURL.path) else { return true }

        // Files written before remote attachment storage became message-scoped
        // can alias a sibling message that reuses the same Gmail attachment ID.
        // Lazily replace the file when the attachment next appears instead of
        // exposing bytes that may have been overwritten by a sibling message.
        let requiresMessageScopedIdentity = !isLocalAttachment ||
            (id?.hasPrefix("local_inline_") ?? false)
        if requiresMessageScopedIdentity {
            guard let messageId = message?.id, let attachmentId = id else {
                return true
            }
            if !AttachmentPaths.usesRemoteIdentity(
                localPath,
                messageId: messageId,
                attachmentId: attachmentId
            ) {
                return true
            }
            if let previewPath = previewURL,
               !AttachmentPaths.usesRemoteIdentity(
                   previewPath,
                   messageId: messageId,
                   attachmentId: attachmentId
               ) {
                return true
            }
        }

        return false
    }

    /// Whether this attachment is likely a signature/logo image (small dimensions or tiny file size)
    var isLikelySignatureImage: Bool {
        guard mimeType.hasPrefix("image/") else { return false }

        // Small file size (< 10KB) - catches tracking pixels and small logos
        if byteSize > 0 && byteSize < AttachmentConfig.signatureImageMaxBytes {
            return true
        }

        // Small dimensions (both <= 100px) - catches logo images after download
        if width > 0 && height > 0 &&
           width <= AttachmentConfig.signatureImageMaxDimension &&
           height <= AttachmentConfig.signatureImageMaxDimension {
            return true
        }

        return false
    }

    var bubbleSnapshot: MessageBubbleAttachmentSnapshot {
        MessageBubbleAttachmentSnapshot(
            contentId: contentId,
            filename: filename,
            mimeType: mimeType,
            stateRaw: stateRaw,
            localURL: localURL,
            byteSize: byteSize,
            pageCount: pageCount,
            width: width,
            height: height
        )
    }

    private func readableStoragePath(_ path: String?) -> String? {
        guard let attachmentId = id,
              AttachmentPaths.isReadableStoragePath(
                  path,
                  messageId: message?.id,
                  attachmentId: attachmentId
              ) else {
            return nil
        }
        return path
    }
}
