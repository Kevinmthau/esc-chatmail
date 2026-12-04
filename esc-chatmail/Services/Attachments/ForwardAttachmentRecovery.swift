import CoreData

/// Restores the source files of an indistinguishable group as a set. An old row
/// with bytes has no proven correspondence to either part and must keep them.
enum ForwardAttachmentRecovery {
    struct Item {
        let rowID: NSManagedObjectID
        let part: GmailAttachmentSource.Part
        let needsDownload: Bool
    }

    /// The same choice feeds the draft before and after the source tree leaves memory.
    /// An inferred alias may have a part ID alone. The row carrying its source
    /// position is preferred when both originals are readable.
    static func preferredCopy(in rows: [Attachment], currentToken: String? = nil) -> Attachment? {
        guard rows.count > 1 else { return rows.first }
        let readable = rows.filter { row in
            guard let original = AttachmentPaths.fullURL(for: row.readableLocalURLValue) else { return false }
            return FileManager.default.isReadableFile(atPath: original.path)
        }
        let available = readable.isEmpty ? rows : readable
        if let currentToken, let exact = available.first(where: { $0.id == currentToken }) { return exact }
        return available.first { $0.gmailPartOrdinal != nil } ?? available.first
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
            var rowsByPartID: [String: [Attachment]] = [:]
            for row in matching {
                let part = row.gmailPartID.flatMap { partsByID[$0] } ?? row.id.flatMap { partsByToken[$0] }
                if let part {
                    if row.id == part.attachmentID || row.gmailPartOrdinal != nil {
                        row.recordGmailPosition(part.position)
                    }
                    if row.gmailPartID == part.partID { rowsByPartID[part.partID, default: []].append(row) }
                }
            }
            let parts = parts.filter { !$0.attachmentID.hasPrefix("local_") }
            let remoteRows = matching.filter { row in
                guard let id = row.id else { return false }
                return !id.isEmpty && !id.hasPrefix("local_")
            }
            if parts.count == 1 {
                let part = parts[0]
                let aliases = remoteRows.filter { $0.gmailPartID == nil || $0.gmailPartID == part.partID }
                if !aliases.contains(where: { $0.gmailPartOrdinal != nil }) {
                    preferredCopy(in: aliases, currentToken: part.attachmentID)?.recordGmailPosition(part.position)
                }
                for row in aliases where row.gmailPartID == nil { row.gmailPartID = part.partID }
                continue
            }
            guard !parts.isEmpty else { continue }
            guard remoteRows.count < parts.count || remoteRows.contains(where: ForwardAttachmentDownloadPolicy.needsDownload) else {
                continue
            }
            var vacant = remoteRows.filter { row in
                row.gmailPartID == nil && !currentTokens.contains(row.id ?? "") && !busyRows.contains(row.objectID) &&
                    row.localURL == nil && row.previewURL == nil && !row.originalEvicted
            }
            for part in parts {
                let row: Attachment
                if let exact = preferredCopy(in: rowsByPartID[part.partID] ?? [], currentToken: part.attachmentID) {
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
