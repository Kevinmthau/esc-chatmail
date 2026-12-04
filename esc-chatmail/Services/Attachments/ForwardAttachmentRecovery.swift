import CoreData

/// Restores the source files of an indistinguishable group as a set. An old row
/// with bytes has no proven correspondence to either part and must keep them.
enum ForwardAttachmentRecovery {
    struct Item {
        let rowID: NSManagedObjectID
        let part: GmailAttachmentSource.Part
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
        let groups = Dictionary(grouping: source.parts, by: \.metadata)
        let currentTokens = Set(source.parts.map(\.attachmentID))
        let rows = message.attachmentsForForwarding
        let rowsByMetadata = Dictionary(grouping: rows, by: GmailAttachmentSource.Metadata.init)
        var required: [(Attachment, GmailAttachmentSource.Part)] = []
        for (metadata, parts) in groups {
            let matching = rowsByMetadata[metadata] ?? []
            let partsByID = Dictionary(uniqueKeysWithValues: parts.map { ($0.partID, $0) })
            let partsByToken = Dictionary(uniqueKeysWithValues: parts.map { ($0.attachmentID, $0) })
            var rowsByPartID: [String: Attachment] = [:]
            for row in matching {
                let part = row.gmailPartID.flatMap { partsByID[$0] } ?? row.id.flatMap { partsByToken[$0] }
                if let part {
                    row.recordGmailPosition(part.position)
                    if row.gmailPartID == part.partID { rowsByPartID[part.partID] = row }
                }
            }
            let parts = parts.filter { !$0.attachmentID.hasPrefix("local_") }
            let remoteRows = matching.filter { row in
                guard let id = row.id else { return false }
                return !id.isEmpty && !id.hasPrefix("local_")
            }
            if parts.count == 1, remoteRows.count == 1 {
                remoteRows[0].recordGmailPosition(parts[0].position)
            }
            guard parts.count > 1 else { continue }
            guard remoteRows.count < parts.count || remoteRows.contains(where: ForwardAttachmentDownloadPolicy.needsDownload) else {
                continue
            }
            var vacant = remoteRows.filter { row in
                row.gmailPartID == nil && !currentTokens.contains(row.id ?? "") && !busyRows.contains(row.objectID) &&
                    row.localURL == nil && row.previewURL == nil && !row.originalEvicted
            }
            for part in parts {
                let row: Attachment
                if let exact = rowsByPartID[part.partID] {
                    row = exact
                } else if let slot = vacant.popLast() {
                    slot.id = part.attachmentID
                    slot.state = .queued
                    slot.lastDownloadFailedAt = nil
                    row = slot
                } else {
                    row = try AttachmentFactory.create(from: part.info, for: message, in: context)
                }
                row.recordGmailPosition(part.position)
                required.append((row, part))
            }
        }
        if context.hasChanges { try context.save() }
        return required.map { row, part in
            Item(rowID: row.objectID, part: part, needsDownload: ForwardAttachmentDownloadPolicy.needsDownload(row))
        }
    }
}
