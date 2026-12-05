import SwiftUI
import CoreData

enum InlineAttachmentDownloadPolicy {
    static func newlyPending(_ current: [NSManagedObjectID], after previous: [NSManagedObjectID]) -> [NSManagedObjectID] {
        let previousIDs = Set(previous)
        return current.filter { !previousIDs.contains($0) }
    }

    static func pendingImages(
        in attachments: [ChatMessageAttachmentModel],
        isFromMe: Bool
    ) -> [ChatMessageAttachmentModel] {
        guard !isFromMe else { return [] }
        return attachments.filter {
            $0.isImage && $0.state == .queued &&
            ($0.width == 0 || $0.height == 0) &&
            EmailDocument.normalizedContentID($0.contentId) != nil
        }
    }
}

/// Signature filtering can remove the image view before its onAppear runs.
/// Keep queued inline downloads owned by the message, independent of visibility.
struct InlineAttachmentDownloadTrigger: View {
    let attachments: [ChatMessageAttachmentModel]
    @EnvironmentObject private var deps: Dependencies
    @Environment(\.managedObjectContext) private var viewContext

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear { startDownloads(attachments.map(\.objectID)) }
            .onChange(of: attachments.map(\.objectID)) { previous, current in
                startDownloads(InlineAttachmentDownloadPolicy.newlyPending(current, after: previous))
            }
    }

    private func startDownloads(_ objectIDs: [NSManagedObjectID]) {
        guard !objectIDs.isEmpty else { return }
        let downloader = deps.attachmentDownloader
        let context = viewContext
        AttachmentAccountWorkRegistry.shared.startOperation { generation in
            for objectID in objectIDs {
                guard generation.isActive else { return }
                guard let attachment = try? context.existingObject(with: objectID) as? Attachment,
                      !attachment.isDeleted else { continue }
                await downloader.downloadAttachmentIfNeeded(for: attachment, priority: .shown)
            }
        }
    }
}
