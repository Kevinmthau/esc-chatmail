import CoreData

/// Restores the source files of an indistinguishable group as a set. An old row
/// with bytes has no proven correspondence to either part and must keep them.
enum ForwardAttachmentRecovery {
    struct Item {
        let rowID: NSManagedObjectID
        let partID: String
        let needsDownload: Bool
    }

    /// The caller serializes this save with download admission. Slots in use by
    /// other downloads are reserved even if those downloads have no file yet.
    static func prepare(
        _ source: GmailAttachmentSource,
        message: Message,
        in context: NSManagedObjectContext,
        busyRows: Set<NSManagedObjectID>
    ) throws -> [Item] {
        let groups = Dictionary(grouping: source.parts.filter { !$0.attachmentID.hasPrefix("local_") }, by: \.metadata)
        let currentTokens = Set(source.parts.map(\.attachmentID))
        let rows = message.attachmentsForForwarding.filter { !($0.id ?? "").hasPrefix("local_") }
        let rowsByMetadata = Dictionary(grouping: rows, by: GmailAttachmentSource.Metadata.init)
        var rowsByToken: [String: Attachment] = [:]
        for row in rows {
            if let id = row.id, !id.isEmpty { rowsByToken[id] = row }
        }
        var required: [(Attachment, GmailAttachmentSource.Part)] = []
        for (metadata, parts) in groups where parts.count > 1 {
            let matching = rowsByMetadata[metadata] ?? []
            guard matching.count < parts.count || matching.contains(where: ForwardAttachmentDownloadPolicy.needsDownload) else {
                continue
            }
            var vacant = matching.filter { row in
                guard let id = row.id, !id.isEmpty else { return false }
                return !currentTokens.contains(id) && !busyRows.contains(row.objectID) &&
                    row.localURL == nil && row.previewURL == nil && !row.originalEvicted
            }
            for part in parts {
                let row: Attachment
                if let exact = rowsByToken[part.attachmentID] {
                    row = exact
                } else if let slot = vacant.popLast() {
                    slot.id = part.attachmentID
                    slot.state = .queued
                    slot.lastDownloadFailedAt = nil
                    row = slot
                } else {
                    row = try AttachmentFactory.create(from: part.info, for: message, in: context)
                }
                required.append((row, part))
            }
        }
        if context.hasChanges { try context.save() }
        return required.map { row, part in
            Item(rowID: row.objectID, partID: part.partID, needsDownload: ForwardAttachmentDownloadPolicy.needsDownload(row))
        }
    }
}
