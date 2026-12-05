import SwiftUI
import CoreData

struct AttachmentGrid: View {
    let attachments: [Attachment]
    var attachmentIdentities: [NSManagedObjectID: ChatAttachmentDisplayIdentity] = [:]
    @ObservedObject var downloader: AttachmentDownloader
    var imagePresentations: [NSManagedObjectID: InlineImagePresentationPolicy] = [:]
    /// Said before the first cell's own label where the grid leads its transcript row
    /// (`MessageRowAccessibilityPolicy`); on that cell alone, since every cell is its own element.
    var leadAccessibilityPrefix: String?
    let onTap: (Attachment) -> Void

    var columns: [GridItem] {
        let count = min(attachments.count, 3)
        return Array(repeating: GridItem(.flexible(), spacing: 4), count: count == 1 ? 1 : 2)
    }

    var body: some View {
        LazyVGrid(columns: columns, spacing: 4) {
            ForEach(Array(attachments.prefix(Self.visibleCellCount)).map { attachment in
                IdentifiedAttachment(attachment: attachment, id: attachmentIdentities[attachment.objectID] ?? .attachment(attachment.objectID))
            }) { item in
                let attachment = item.attachment
                AttachmentGridItem(
                    attachment: attachment,
                    downloader: downloader,
                    showOverlay: attachments.count > Self.visibleCellCount
                        && attachment == attachments[Self.visibleCellCount - 1],
                    overlayCount: attachments.count - (Self.visibleCellCount - 1),
                    imagePresentation: imagePresentations[attachment.objectID] ?? .standard,
                    onTap: { onTap(attachment) }
                )
                // On the cell, not the grid: the drag and the menu are the clicked attachment's.
                .macAttachmentDragSource(
                    attachment: attachment,
                    onClick: { onTap(attachment) }
                )
                .macAttachmentExportMenu(
                    attachment: attachment,
                    shownAttachments: attachments,
                    onQuickLook: { onTap(attachment) }
                )
                .modifier(MessageRowAccessibilityLabel(
                    prefix: attachment == attachments.first ? leadAccessibilityPrefix : nil
                ))
            }
        }
        .cornerRadius(14)
        // The grid draws six cells and folds the rest into the sixth's "+N", which opens them
        // in Quick Look (and on the Mac, Save All saves them). Attachments download only when
        // asked for (`AttachmentDownloader`), and those past the sixth have no view of their
        // own to ask when it appears, so the grid asks for them when it appears, and again
        // when what it shows changes. Not a `.task`, which a lazy list cancels as the grid
        // scrolls away: like the cells' own downloads, these run to their end.
        .onAppear(perform: downloadOverflowAttachments)
        .onChange(of: attachments.map(\.objectID)) { downloadOverflowAttachments() }
    }

    private func downloadOverflowAttachments() {
        let overflow = Self.overflowAttachmentsToDownload(attachments)
        guard !overflow.isEmpty else { return }
        Task {
            for attachment in overflow where !attachment.isDeleted && attachment.managedObjectContext != nil {
                await downloader.downloadAttachmentIfNeeded(for: attachment, priority: .shown)
            }
        }
    }

    private struct IdentifiedAttachment: Identifiable {
        let attachment: Attachment
        let id: ChatAttachmentDisplayIdentity
    }

    static let visibleCellCount = 6

    /// The attachments past the sixth cell that the grid downloads as it appears: those a cell
    /// would download as it appeared (queued, failed, or whose drawing needs a download), less
    /// those waiting for an explicit Retry. The draw question, never `needsRedownload`: an
    /// original the content eviction pass removed is drawn from its preview, and asked as a
    /// whole file every evicted photo past the sixth was downloaded in full, on any network,
    /// each time the grid appeared (`Attachment.needsRedownloadToDraw`).
    static func overflowAttachmentsToDownload(_ attachments: [Attachment]) -> [Attachment] {
        attachments.dropFirst(visibleCellCount).filter {
            !$0.isDeleted && $0.managedObjectContext != nil &&
                !InlineImagePresentationPolicy.requiresExplicitRetry(
                    attachment: $0, isFromMe: $0.message?.isFromMe ?? false
                ) &&
                ($0.state == .queued || $0.state == .failed || $0.needsRedownloadToDraw)
        }
    }

}
