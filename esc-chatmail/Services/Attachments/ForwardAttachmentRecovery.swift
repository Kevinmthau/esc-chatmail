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
            // A file's storage token can expire. Its MIME part ID still belongs
            // to the same part after a relaunch, even if the original was evicted.
            var rowsByPartID: [String: Attachment] = [:]
            for row in matching {
                if let partID = row.gmailPartID { rowsByPartID[partID] = row }
            }
            for part in parts where rowsByPartID[part.partID] == nil {
                if let row = rowsByToken[part.attachmentID], row.gmailPartID == nil,
                   GmailAttachmentSource.Metadata(row) == metadata {
                    row.gmailPartID = part.partID
                    rowsByPartID[part.partID] = row
                }
            }
            guard matching.count < parts.count || matching.contains(where: ForwardAttachmentDownloadPolicy.needsDownload) else {
                continue
            }
            var vacant = matching.filter { row in
                guard let id = row.id, !id.isEmpty else { return false }
                return row.gmailPartID == nil && !currentTokens.contains(id) && !busyRows.contains(row.objectID) &&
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
                if row.gmailPartID == nil { row.gmailPartID = part.partID }
                required.append((row, part))
            }
        }
        if context.hasChanges { try context.save() }
        return required.map { row, part in
            Item(rowID: row.objectID, part: part, needsDownload: ForwardAttachmentDownloadPolicy.needsDownload(row))
        }
    }
}
