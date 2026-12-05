import SwiftUI
import CoreData

struct AttachmentGridView: View {
    let attachments: [ChatMessageAttachmentModel]
    var attachmentIdentities: [NSManagedObjectID: ChatAttachmentDisplayIdentity] = [:]
    var inlineImagePresentations: [NSManagedObjectID: InlineImagePresentationPolicy] = [:]
    /// Said before the first attachment's own label where the attachments lead their transcript
    /// row (`MessageRowAccessibilityPolicy`): on one element, never on the grid as a whole, whose
    /// cells are each their own element (a label on the grid reached none of them).
    var leadAccessibilityPrefix: String?
    @EnvironmentObject private var deps: Dependencies
    @Environment(\.managedObjectContext) private var viewContext
    @State private var quickLookPresentation: QuickLookPresentation?

    private func resolveAttachments() -> [Attachment] {
        attachments.compactMap { attachment in
            if let registered = viewContext.registeredObject(for: attachment.objectID) as? Attachment,
               !registered.isDeleted {
                return registered
            }

            guard let resolved = try? viewContext.existingObject(with: attachment.objectID) as? Attachment,
                  !resolved.isDeleted else {
                return nil
            }

            return resolved
        }
    }

    var body: some View {
        // Collapsed queued images still download through MessageBubble's
        // independent trigger and never reserve a grid cell or overflow count.
        let resolvedAttachments = resolveAttachments().filter {
            inlineImagePresentations[$0.objectID] != .collapsed
        }

        Group {
            if resolvedAttachments.count == 1, let attachment = resolvedAttachments.first {
                SingleAttachmentView(
                    attachment: attachment,
                    downloader: deps.attachmentDownloader,
                    identity: attachmentIdentities[attachment.objectID] ?? .attachment(attachment.objectID),
                    imagePresentation: inlineImagePresentations[attachment.objectID] ?? .standard,
                    onTap: {
                        presentQuickLook(
                            for: attachment,
                            in: resolvedAttachments
                        )
                    }
                )
                .modifier(MessageRowAccessibilityLabel(prefix: leadAccessibilityPrefix))
                .macAttachmentDragSource(
                    attachment: attachment,
                    onClick: {
                        presentQuickLook(
                            for: attachment,
                            in: resolvedAttachments
                        )
                    }
                )
                .macAttachmentExportMenu(
                    attachment: attachment,
                    shownAttachments: resolvedAttachments,
                    onQuickLook: {
                        presentQuickLook(
                            for: attachment,
                            in: resolvedAttachments
                        )
                    }
                )
            } else if resolvedAttachments.count > 1 {
                AttachmentGrid(
                    attachments: resolvedAttachments,
                    attachmentIdentities: attachmentIdentities,
                    downloader: deps.attachmentDownloader,
                    imagePresentations: inlineImagePresentations,
                    leadAccessibilityPrefix: leadAccessibilityPrefix,
                    onTap: { attachment in
                        presentQuickLook(
                            for: attachment,
                            in: resolvedAttachments
                        )
                    }
                )
            } else if attachments.contains(where: { inlineImagePresentations[$0.objectID] != .collapsed }) {
                AttachmentIndicator(count: attachments.filter { inlineImagePresentations[$0.objectID] != .collapsed }.count)
                    .modifier(MessageRowAccessibilityLabel(prefix: leadAccessibilityPrefix))
            }
        }
        // A UIKit modal on iOS, cleared once it has been asked to open; the Quick
        // Look panel on the Mac, cleared when it closes (`AttachmentQuickLookModifier`).
        .modifier(AttachmentQuickLookModifier(presentation: $quickLookPresentation))
    }

    /// Quick Look shows the attachment's own file (`AttachmentPreviewItem`). An original the
    /// content eviction pass removed is downloaded first (`Attachment.originalEvicted`), so the
    /// tapped attachment opens whole and not as its preview; one that cannot be downloaded
    /// opens as its preview, as a missing original always has. The other attachments Quick Look
    /// pages through are not downloaded for it: an evicted one among them shows its preview.
    private func presentQuickLook(
        for attachment: Attachment,
        in resolvedAttachments: [Attachment]
    ) {
        guard attachment.originalEvicted, attachment.needsRedownload else {
            // A tap on an attachment that has not arrived is a person asking for it: its
            // download, queued behind the views' own as they appeared, moves forward
            // (`AttachmentDownloadSlots`). Quick Look opens at once, as before.
            if attachment.state == .queued || attachment.state == .failed {
                let downloader = deps.attachmentDownloader
                Task { await downloader.downloadAttachmentIfNeeded(for: attachment) }
            }
            quickLookPresentation = QuickLookPresentation(
                attachments: resolvedAttachments,
                selectedAttachment: attachment
            )
            return
        }
        let downloader = deps.attachmentDownloader
        Task {
            await downloader.downloadAttachmentIfNeeded(for: attachment)
            guard !attachment.isDeleted else { return }
            quickLookPresentation = QuickLookPresentation(
                attachments: resolvedAttachments,
                selectedAttachment: attachment
            )
        }
    }
}
