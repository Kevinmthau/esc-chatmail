import SwiftUI

struct AttachmentGridItem: View {
    let attachment: Attachment
    @ObservedObject var downloader: AttachmentDownloader
    let showOverlay: Bool
    let overlayCount: Int
    var imagePresentation: InlineImagePresentationPolicy = .standard
    let onTap: () -> Void
    @Environment(\.displayScale) private var displayScale
    @StateObject private var thumbnailLoader = AttachmentThumbnailLoader()

    var body: some View {
        Button(action: {
            // Only allow tap if downloaded or uploaded
            if attachment.isReady {
                onTap()
            }
        }) {
            GeometryReader { geometry in
                ZStack {
                    AttachmentGridThumbnail(
                        image: thumbnailLoader.image,
                        backdrop: thumbnailLoader.imageBackdrop,
                        isLoading: thumbnailLoader.isLoading,
                        placeholderIconName: placeholderIconName,
                        presentation: imagePresentation,
                        pixelSize: CGSize(width: CGFloat(attachment.width), height: CGFloat(attachment.height)),
                        cellSize: geometry.size
                    )

                    if showOverlay {
                        Rectangle()
                            .fill(Color.black.opacity(0.6))
                            .overlay(
                                Text("+\(overlayCount)")
                                    .font(.title2)
                                    .fontWeight(.semibold)
                                    .foregroundColor(.white)
                            )
                    }

                    AttachmentStatusOverlay(
                        attachment: attachment,
                        downloader: downloader
                    )
                }
            }
            .aspectRatio(1, contentMode: .fit)
        }
        .buttonStyle(PlainButtonStyle())
        .onAppear {
            loadThumbnail()
            downloadIfNeeded()
        }
        .onChange(of: attachment.objectID) { _, _ in
            loadThumbnail()
            downloadIfNeeded()
        }
        .onChange(of: attachment.localURL) { _, _ in
            loadThumbnail()
        }
        .onChange(of: attachment.previewURL) { _, _ in
            loadThumbnail()
        }
        .onDisappear {
            thumbnailLoader.cancel()
        }
    }

    private var placeholderIconName: String {
        if attachment.isImage {
            return "photo"
        }
        if attachment.isVideo {
            return "video.fill"
        }
        return "doc.fill"
    }

    private func downloadIfNeeded() {
        // Download if queued, failed, or file is missing from disk
        let waitsForRetry = InlineImagePresentationPolicy.requiresExplicitRetry(
            attachment: attachment, isFromMe: attachment.message?.isFromMe ?? false
        )
        if attachment.state == .queued || (attachment.state == .failed && !waitsForRetry) || attachment.needsRedownloadToDraw {
            Task {
                await downloader.downloadAttachmentIfNeeded(for: attachment, priority: .shown)
            }
        }
    }

    private func loadThumbnail() {
        #if os(macOS)
        let style = MessageBubbleStyle.mac
        let scale = PlatformScreen.scale
        #else
        let style = MessageBubbleStyle.standard
        let scale = displayScale
        #endif
        let side = (max(style.maxBubbleWidth, style.imageMaxWidth ?? 0) - 4) / 2
        let decodeSize = AttachmentGridLayout.cellDecodeSize(style: style, displayScale: scale)
        if attachment.readablePreviewURLValue != nil && !ImageProcessor.thumbnailFlattensTransparency(
            pixelWidth: CGFloat(attachment.width),
            pixelHeight: CGFloat(attachment.height),
            mimeType: attachment.mimeType
        ) {
            thumbnailLoader.loadGridPreview(
                attachmentId: attachment.id,
                messageId: attachment.message?.id,
                previewPath: attachment.readablePreviewURLValue,
                localPath: attachment.isImage ? attachment.readableLocalURLValue : nil,
                targetSize: CGSize(width: side, height: side),
                decodeSize: decodeSize, keepImageWhileLoading: true
            )
        } else {
            thumbnailLoader.loadDownsampled(
                attachmentId: attachment.id,
                messageId: attachment.message?.id,
                localPath: attachment.readableLocalURLValue,
                previewPath: attachment.readablePreviewURLValue,
                targetSize: CGSize(width: side, height: side),
                isImage: attachment.isImage,
                previewDecodeSize: decodeSize, keepImageWhileLoading: true
            )
        }
    }
}
