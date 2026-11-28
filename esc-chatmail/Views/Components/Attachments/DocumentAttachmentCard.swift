import QuickLookThumbnailing
import SwiftUI

struct DocumentAttachmentCard: View {
    let attachment: Attachment
    @ObservedObject var downloader: AttachmentDownloader
    let onTap: () -> Void

    @Environment(\.emailPreviewCardMetrics) private var metrics
    @State private var thumbnailImage: PlatformImage?
    @State private var thumbnailRequest: QLThumbnailGenerator.Request?

    /// Derived, not stored: a stored loading flag must stay in lockstep with
    /// the request token, and that two-variable invariant is exactly what a
    /// future edit breaks.
    private var isLoadingThumbnail: Bool { thumbnailRequest != nil }

    private var isLocalAttachment: Bool {
        (attachment.id)?.starts(with: "local_") == true
    }

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                // Document icon thumbnail (native iOS style)
                documentThumbnail
                    .frame(width: 48, height: 60)

                // File info
                VStack(alignment: .leading, spacing: 2) {
                    Text(attachment.filename)
                        .font(metrics.font(\.subtitleSize, .medium))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if attachment.byteSize > 0 {
                        Text(AttachmentViewHelpers.formatFileSize(attachment.byteSize))
                            .font(metrics.font(\.secondaryDetailSize))
                            .foregroundColor(.secondary)
                    }
                }

                Spacer()

                // Download status indicator
                downloadIndicator
            }
            .padding(12)
            .background(Color.secondarySystemBackground)
            .cornerRadius(12)
        }
        .buttonStyle(PlainButtonStyle())
        .onAppear {
            loadThumbnail()
            triggerDownloadIfNeeded()
        }
        .onChange(of: attachment.localURL) { _, _ in
            resetThumbnail()
            loadThumbnail()
        }
        .onDisappear {
            cancelThumbnailLoad()
        }
    }

    @ViewBuilder
    private var documentThumbnail: some View {
        if let image = thumbnailImage {
            Image(platformImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
        } else if isLoadingThumbnail {
            ZStack {
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.tertiarySystemFill)
                ProgressView()
                    .scaleEffect(0.6)
            }
        } else {
            // Fallback: generic document icon
            ZStack {
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.tertiarySystemFill)
                Image(systemName: "doc.fill")
                    .font(.system(size: 24))
                    .foregroundColor(.gray)
            }
        }
    }

    @ViewBuilder
    private var downloadIndicator: some View {
        if attachment.state == .uploading || (attachment.state == .queued && isLocalAttachment) {
            // Uploading
            ProgressView()
                .progressViewStyle(CircularProgressViewStyle())
                .scaleEffect(0.8)
                .frame(width: 24, height: 24)
        } else if attachment.state == .failed {
            if isLocalAttachment {
                // Upload failure
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 22))
                    .foregroundColor(.red)
            } else {
                // Download failure - allow retry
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
            }
        } else if downloader.isDownloading(
            messageId: attachment.message?.id,
            attachmentId: attachment.id
        ) {
            // Actively downloading - show spinner
            ProgressView()
                .progressViewStyle(CircularProgressViewStyle())
                .scaleEffect(0.8)
                .frame(width: 24, height: 24)
        } else if !attachment.isReady && !isLocalAttachment {
            // Not downloaded yet - show cloud download icon (like Mail)
            Image(systemName: "icloud.and.arrow.down")
                .font(.system(size: 22))
                .foregroundColor(.blue)
        }
        // When downloaded: show nothing (like Mail)
    }

    private func loadThumbnail() {
        guard thumbnailImage == nil, !isLoadingThumbnail else { return }
        guard let localPath = attachment.readableLocalURLValue,
              let fileURL = AttachmentPaths.fullURL(for: localPath),
              FileManager.default.fileExists(atPath: fileURL.path) else {
            return
        }

        let request = QLThumbnailGenerator.Request(
            fileAt: fileURL,
            size: CGSize(width: 48, height: 60),
            scale: PlatformScreen.scale,
            representationTypes: .icon
        )
        thumbnailRequest = request

        // Keyed on request identity, which assumes single-shot delivery: valid
        // only while representationTypes stays `.icon` (exactly one callback).
        // Requesting multiple types would silently drop every callback after
        // the first, because the first one nils thumbnailRequest.
        QLThumbnailGenerator.shared.generateRepresentations(for: request) { thumbnail, _, _ in
            DispatchQueue.main.async {
                guard thumbnailRequest === request else { return }
                thumbnailRequest = nil
                guard attachment.readableLocalURLValue == localPath else { return }
                if let thumbnail = thumbnail {
                    thumbnailImage = thumbnail.platformImage
                }
            }
        }
    }

    private func resetThumbnail() {
        cancelThumbnailLoad()
        thumbnailImage = nil
    }

    private func cancelThumbnailLoad() {
        if let thumbnailRequest {
            QLThumbnailGenerator.shared.cancel(thumbnailRequest)
        }
        thumbnailRequest = nil
    }

    private func triggerDownloadIfNeeded() {
        if attachment.state == .queued || attachment.state == .failed || attachment.needsRedownload {
            Task {
                await downloader.downloadAttachmentIfNeeded(for: attachment)
            }
        }
    }
}
