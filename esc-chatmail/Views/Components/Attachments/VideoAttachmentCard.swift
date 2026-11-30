import SwiftUI

struct VideoAttachmentCard: View {
    let attachment: Attachment
    @ObservedObject var downloader: AttachmentDownloader
    let onTap: () -> Void
    @Environment(\.emailPreviewCardMetrics) private var metrics

    /// Poster-frame loading routes through the shared loader seam: request
    /// identity, cancel-keeps-image on disappear (no re-decode churn on
    /// scroll-backs; a memory warning still takes the frame of a card no
    /// longer shown), deinit cancellation if SwiftUI destroys the card
    /// without onDisappear, and frames cached in AttachmentCacheActor's
    /// budgeted, memory-pressure-evictable thumbnail LRU.
    @StateObject private var thumbnailLoader = AttachmentThumbnailLoader()

    private let thumbnailSize = CGSize(width: 100, height: 60)

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                videoThumbnail
                    .frame(width: thumbnailSize.width, height: thumbnailSize.height)

                VStack(alignment: .leading, spacing: 4) {
                    Text(attachment.filename)
                        .font(metrics.font(\.subtitleSize, .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    HStack(spacing: 4) {
                        Text(videoLabel)
                            .font(.caption2)
                            .foregroundColor(.secondary)

                        if attachment.byteSize > 0 {
                            Text("•")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                            Text(AttachmentViewHelpers.formatFileSize(attachment.byteSize))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                }

                Spacer()

                downloadIndicator
            }
            .padding(12)
            .background(Color.secondarySystemBackground)
            .cornerRadius(12)
        }
        .buttonStyle(PlainButtonStyle())
        .onAppear {
            loadThumbnailIfNeeded()
            triggerDownloadIfNeeded()
        }
        .onChange(of: attachment.localURL) { _, _ in
            // A changed source invalidates the displayed frame: full reset
            // (discards the image), then reload from the new file.
            thumbnailLoader.reset()
            loadThumbnailIfNeeded()
        }
        .onDisappear {
            // Cancel keeps the decoded image so a scroll-back re-renders
            // instantly instead of re-extracting the frame, until a memory
            // warning takes it (`AttachmentThumbnailLoader`).
            thumbnailLoader.cancel()
        }
    }

    @ViewBuilder
    private var videoThumbnail: some View {
        ZStack {
            if let image = thumbnailLoader.image {
                Image(platformImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else if thumbnailLoader.isLoading {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.tertiarySystemFill)
                    .overlay(
                        ProgressView()
                            .scaleEffect(0.7)
                    )
            } else {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.tertiarySystemFill)
                    .overlay(
                        Image(systemName: "video.fill")
                            .font(.system(size: 22))
                            .foregroundColor(.gray)
                    )
            }

            Image(systemName: "play.circle.fill")
                .font(.system(size: 26))
                .foregroundColor(.white)
                .shadow(radius: 2)
        }
        .frame(width: thumbnailSize.width, height: thumbnailSize.height)
        .clipped()
        .cornerRadius(8)
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.gray.opacity(0.2), lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private var downloadIndicator: some View {
        switch AttachmentDownloadIndicatorPolicy.indicator(
            state: attachment.state,
            attachmentId: attachment.id,
            isReady: attachment.isReady,
            isDownloading: downloader.isDownloading(messageId: attachment.message?.id, attachmentId: attachment.id),
            isRefusedForSpace: downloader.isRefusedForSpace(messageId: attachment.message?.id, attachmentId: attachment.id)
        ) {
        case .uploading, .downloading:
            ProgressView()
                .progressViewStyle(CircularProgressViewStyle())
                .scaleEffect(0.8)
                .frame(width: 24, height: 24)
        case .uploadFailed:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 22))
                .foregroundColor(.red)
        case .downloadFailed:
            Button(action: {
                Task {
                    await downloader.retryFailedDownload(for: attachment)
                }
            }) {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 22))
                    .foregroundColor(.red)
            }
            // The symbol's name said nothing of what the button does.
            .accessibilityLabel("Retry")
        case .refusedForSpace:
            AttachmentSpaceRefusalButton {
                Task {
                    await downloader.retryFailedDownload(for: attachment)
                }
            }
        case .notDownloaded:
            // Not downloaded yet - a cloud download icon (like Mail)
            Image(systemName: "icloud.and.arrow.down")
                .font(.system(size: 22))
                .foregroundColor(.blue)
        case .none:
            // When downloaded: show nothing (like Mail)
            EmptyView()
        }
    }

    private var videoLabel: String {
        let ext = (attachment.filename as NSString).pathExtension.uppercased()
        return ext.isEmpty ? "Video" : ext
    }

    private func triggerDownloadIfNeeded() {
        if attachment.state == .queued || attachment.state == .failed || attachment.needsRedownloadToDraw {
            Task {
                await downloader.downloadAttachmentIfNeeded(for: attachment, priority: .shown)
            }
        }
    }

    private func loadThumbnailIfNeeded() {
        thumbnailLoader.loadVideoThumbnail(
            attachmentId: attachment.id,
            messageId: attachment.message?.id,
            localPath: attachment.readableLocalURLValue,
            targetSize: thumbnailSize
        )
    }
}
