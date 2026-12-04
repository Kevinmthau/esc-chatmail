import CoreData
import CryptoKit

/// Restores the source files of an indistinguishable group as a set. An old row
/// with bytes has no proven correspondence to either part and must keep them.
enum ForwardAttachmentRecovery {
    struct Item {
        let rowID: NSManagedObjectID
        let part: GmailAttachmentSource.Part
        let needsDownload: Bool
        let requiredForDisambiguation: Bool
    }

    /// Call only for rows already linked to the same source part.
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

    typealias FileProofs = [URL: ForwardAttachmentFileProof]

    private static func remoteID(_ row: Attachment) -> Bool {
        guard let id = row.id else { return false }
        return !id.isEmpty && !id.hasPrefix("local_")
    }

    /// An ordinary missing file gets compose’s skipped-file warning. A competing
    /// unverified row cannot stand in for a missing, identified original.
    static func hasMissingDisputedOriginal(in message: Message, selected: [Attachment]) -> Bool {
        let missing = selected.filter { row in
            guard row.verifiedGmailPartID != nil else { return false }
            guard let url = AttachmentPaths.fullURL(for: row.readableLocalURLValue) else { return true }
            return !FileManager.default.isReadableFile(atPath: url.path)
        }
        guard !missing.isEmpty else { return false }
        let metadata = Set(missing.map(GmailAttachmentSource.Metadata.init))
        return message.attachmentsForForwarding.contains { row in
            remoteID(row) && row.verifiedGmailPartID == nil && metadata.contains(GmailAttachmentSource.Metadata(row))
        }
    }

    private static func singletonGroups(
        _ source: GmailAttachmentSource, message: Message
    ) -> [(part: GmailAttachmentSource.Part, rows: [Attachment])] {
        let groups = Dictionary(grouping: source.parts.filter { !$0.attachmentID.hasPrefix("local_") }, by: \.metadata)
        let candidates = Dictionary(grouping: message.attachmentsForForwarding.filter(remoteID), by: GmailAttachmentSource.Metadata.init)
        return groups.compactMap { metadata, parts in
            guard parts.count == 1, let rows = candidates[metadata], rows.count > 1 else { return nil }
            return (parts[0], rows)
        }
    }

    /// Distinct MIME parts with identical metadata can deliberately carry the
    /// same bytes. Only files competing for a singleton source need comparison.
    static func comparisonURLs(_ source: GmailAttachmentSource, message: Message) -> Set<URL> {
        var urls = Set<URL>()
        for (part, rows) in singletonGroups(source, message: message)
        where rows.contains(where: { $0.gmailPartOrdinal == nil && $0.id != part.attachmentID }) {
            for row in rows {
                if let url = AttachmentPaths.fullURL(for: row.readableLocalURLValue) { urls.insert(url) }
            }
        }
        return urls
    }

    /// Returns a source row if the token or prior evidence identifies it, or
    /// if the singleton admits only one possible set of local bytes. A
    /// conflicting cache file is kept as a separate, unproven forward candidate.
    @discardableResult
    private static func reconcileSingleton(
        _ part: GmailAttachmentSource.Part, rows: [Attachment], proofs: FileProofs, busyRows: Set<NSManagedObjectID>
    ) -> Attachment? {
        let verified = rows.filter { $0.verifiedGmailPartID == part.partID }
        let anchor = preferredCopy(in: verified, currentToken: part.attachmentID)
        let unproven = rows.filter { $0.gmailPartID == nil && $0.localURL != nil }
        guard !unproven.isEmpty else { return anchor }
        // A path that exists but cannot be safely read is never evidence of equality.
        func digest(_ row: Attachment) -> SHA256.Digest? {
            guard !busyRows.contains(row.objectID),
                  let url = AttachmentPaths.fullURL(for: row.readableLocalURLValue) else { return nil }
            return proofs[url]?.digest(whileUnchangedAt: url, expectedSize: part.metadata.size)
        }
        let byDigest = Dictionary(grouping: unproven, by: digest)
        if let anchor {
            if let hash = digest(anchor) {
                for row in byDigest[hash] ?? [] { row.recordGmailPosition(part.position) }
            }
            return anchor
        }
        if unproven.count == 1, rows.count == 1, let only = unproven.first,
           !busyRows.contains(only.objectID), !ForwardAttachmentDownloadPolicy.needsDownload(only),
           let url = AttachmentPaths.fullURL(for: only.readableLocalURLValue), FileManager.default.isReadableFile(atPath: url.path),
           (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == part.info.size {
            only.recordGmailPosition(part.position)
            return only
        }
        guard unproven.count == rows.count, byDigest.count == 1, byDigest[nil] == nil else { return nil }
        for row in unproven { row.recordGmailPosition(part.position) }
        return unproven.first
    }

    /// A downloaded source original can now prove which legacy copies it matches.
    static func reconcileDownloadedSingletons(
        _ source: GmailAttachmentSource, message: Message, proofs: FileProofs, busyRows: Set<NSManagedObjectID>
    ) {
        for (part, rows) in singletonGroups(source, message: message) {
            reconcileSingleton(part, rows: rows, proofs: proofs, busyRows: busyRows)
        }
    }

    /// The caller serializes this save with download admission. Slots in use by
    /// other downloads are reserved even if those downloads have no file yet.
    static func prepare(
        _ source: GmailAttachmentSource,
        message: Message,
        in context: NSManagedObjectContext,
        busyRows: Set<NSManagedObjectID>,
        proofs: FileProofs
    ) throws -> [Item] {
        let groups = Dictionary(grouping: source.parts, by: \.metadata)
        let currentTokens = Set(source.parts.map(\.attachmentID))
        let rows = message.attachmentsForForwarding
        let rowsByMetadata = Dictionary(grouping: rows, by: GmailAttachmentSource.Metadata.init)
        var planned: [(Attachment, GmailAttachmentSource.Part, Bool)] = []
        for (metadata, parts) in groups {
            let matching = rowsByMetadata[metadata] ?? []
            let partsByID = Dictionary(uniqueKeysWithValues: parts.map { ($0.partID, $0) })
            let partsByToken = Dictionary(uniqueKeysWithValues: parts.map { ($0.attachmentID, $0) })
            var rowsByPartID: [String: [Attachment]] = [:]
            for row in matching {
                // A part ID without an ordinal was inferred from metadata by an
                // earlier build. Recheck its bytes before treating it as a copy.
                if row.gmailPartOrdinal == nil, row.gmailPartID != nil { row.gmailPartID = nil }
                let part = row.gmailPartID.flatMap { partsByID[$0] } ?? row.id.flatMap { partsByToken[$0] }
                if let part {
                    row.recordGmailPosition(part.position)
                    if row.gmailPartID == part.partID { rowsByPartID[part.partID, default: []].append(row) }
                }
            }
            let parts = parts.filter { !$0.attachmentID.hasPrefix("local_") }
            let remoteRows = matching.filter(remoteID)
            let disputed = (parts.count > 1 && parts.contains { rowsByPartID[$0.partID] == nil }) ||
                (remoteRows.count > 1 && remoteRows.contains { $0.verifiedGmailPartID == nil })
            if parts.count == 1 {
                guard !remoteRows.isEmpty else { continue }
                let part = parts[0]
                if let row = reconcileSingleton(part, rows: remoteRows, proofs: proofs, busyRows: busyRows) {
                    planned.append((row, part, disputed))
                    continue
                }
            } else if parts.isEmpty || (remoteRows.count >= parts.count && !remoteRows.contains(where: ForwardAttachmentDownloadPolicy.needsDownload)) {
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
                planned.append((row, part, disputed))
            }
        }
        if context.hasChanges { try context.save() }
        return planned.map { row, part, disputed in
            Item(rowID: row.objectID, part: part, needsDownload: ForwardAttachmentDownloadPolicy.needsDownload(row),
                 requiredForDisambiguation: disputed)
        }
    }
}
