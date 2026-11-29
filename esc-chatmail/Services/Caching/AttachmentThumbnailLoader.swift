import Combine
import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Reusable thumbnail loader for attachment views
/// Eliminates duplicate loading logic across ImageAttachmentBubble, AttachmentGridItem, PDFAttachmentCard, etc.
///
/// A view's disappearance (`cancel()`) keeps the decoded image, so a scroll-back draws at once.
/// A memory warning takes it from every loader no view shows: the attachment caches' clear posts
/// `AttachmentCacheActor.memoryWarningPurgeNotification`, and a loader whose view has gone lets
/// its image go and loads it again at the view's next appearance (`dropImageIfNotShown`). Until
/// 2026-11-29 the row loaders of the transcript's window, up to 300 rows, kept their bitmaps
/// through a warning, which emptied only the caches under them (architecture review 2026-11,
/// caching-memory#1, phase 2).
@MainActor
final class AttachmentThumbnailLoader: ObservableObject {
    @Published var image: PlatformImage?
    /// What `image` needs behind it. Published in the same turn as the image, so a transparent
    /// image never draws for a frame without its card.
    @Published private(set) var imageBackdrop: ImageBackdropPolicy = .none
    @Published var isLoading = false

    private let cache: AttachmentCacheActor
    /// Whether a view shows this loader: set by each load, which every attachment view asks for
    /// when it appears, and cleared by `cancel()` and `reset()`, which each asks for when it
    /// disappears. Only a loader no view shows gives its image up to a memory warning.
    private var isShown = false
    private var memoryWarningPurgeSubscription: AnyCancellable?
    /// Readable so a test can await a retired load's end instead of sleeping past it.
    private(set) var loadTask: Task<Void, Never>?
    private var currentRequest: LoadRequest?
    /// Seam for tests: production routes to AttachmentCacheActor's budgeted,
    /// deduplicated video-frame extraction.
    private let loadVideoThumbnailOperation: @Sendable (
        _ attachmentId: String,
        _ messageId: String?,
        _ localPath: String?,
        _ targetSize: CGSize
    ) async -> PlatformImage?
    /// Seam for tests: holds the suspension between a decoded image and its publication open.
    private let resolveBackdropOperation: @Sendable (PlatformImage?) async -> ImageBackdropPolicy

    private enum LoadRequest: Equatable {
        case thumbnail(
            attachmentId: String,
            messageId: String?,
            previewPath: String?,
            decodeSize: ThumbnailDecodeSize?
        )
        case downsampled(
            attachmentId: String,
            messageId: String?,
            localPath: String?,
            previewPath: String?,
            targetSize: CGSize,
            isImage: Bool
        )
        case videoThumbnail(
            attachmentId: String,
            messageId: String?,
            localPath: String?,
            targetSize: CGSize
        )
    }

    init(
        cache: AttachmentCacheActor = .shared,
        memoryWarningPurgeCenter: NotificationCenter = .default,
        loadVideoThumbnailOperation: (@Sendable (
            String, String?, String?, CGSize
        ) async -> PlatformImage?)? = nil,
        resolveBackdropOperation: @escaping @Sendable (PlatformImage?) async -> ImageBackdropPolicy = { image in
            await ImageBackdropPolicy.resolve(for: image)
        }
    ) {
        self.cache = cache
        self.resolveBackdropOperation = resolveBackdropOperation
        self.loadVideoThumbnailOperation = loadVideoThumbnailOperation
            ?? { attachmentId, messageId, localPath, targetSize in
                await cache.loadVideoThumbnail(
                    for: attachmentId,
                    messageId: messageId,
                    from: localPath,
                    targetSize: targetSize
                )
            }
        memoryWarningPurgeSubscription = memoryWarningPurgeCenter
            .publisher(for: AttachmentCacheActor.memoryWarningPurgeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.dropImageIfNotShown()
                }
            }
    }

    deinit {
        loadTask?.cancel()
    }

    /// Load thumbnail from preview path, decoded to cover `decodeSize`, the frame the view draws
    /// it in (`ThumbnailDecodeSize`); nil decodes it at its own size.
    func load(
        attachmentId: String?,
        messageId: String? = nil,
        previewPath: String?,
        decodeSize: ThumbnailDecodeSize? = nil
    ) {
        guard let attachmentId else {
            reset()
            return
        }
        isShown = true
        let request = LoadRequest.thumbnail(
            attachmentId: attachmentId,
            messageId: messageId,
            previewPath: previewPath,
            decodeSize: decodeSize
        )
        prepare(for: request)
        guard AttachmentPaths.isReadableStoragePath(
            previewPath,
            messageId: messageId,
            attachmentId: attachmentId
        ), image == nil, !isLoading else {
            return
        }

        // Cancel any existing task to prevent orphaned tasks
        loadTask?.cancel()

        isLoading = true
        loadTask = Task {
            let loadedImage = await cache.loadThumbnail(
                for: attachmentId,
                messageId: messageId,
                from: previewPath,
                decodeSize: decodeSize
            )
            guard !Task.isCancelled else { return }
            await publish(loadedImage)
        }
    }

    /// Load with downsampling for grid views (tries downsampled first, falls back to preview).
    ///
    /// The preview it falls back to is decoded to cover `targetSize` on this display
    /// (`ThumbnailDecodeSize`), as the downsample is: until 2026-11-29 it was decoded whole, a
    /// 1,600 px bitmap of 7.7 MB for a 200-point grid cell, or for the bubble of an image whose
    /// thumbnail flattened its transparency while its original was missing (architecture review
    /// 2026-11, caching-memory#1).
    func loadDownsampled(
        attachmentId: String?,
        messageId: String? = nil,
        localPath: String?,
        previewPath: String?,
        targetSize: CGSize,
        isImage: Bool
    ) {
        guard let attachmentId else {
            reset()
            return
        }
        isShown = true
        let request = LoadRequest.downsampled(
            attachmentId: attachmentId,
            messageId: messageId,
            localPath: localPath,
            previewPath: previewPath,
            targetSize: targetSize,
            isImage: isImage
        )
        prepare(for: request)

        let readableLocalPath = localPath.flatMap { path in
            AttachmentPaths.isReadableStoragePath(
                path,
                messageId: messageId,
                attachmentId: attachmentId
            ) ? path : nil
        }
        let readablePreviewPath = previewPath.flatMap { path in
            AttachmentPaths.isReadableStoragePath(
                path,
                messageId: messageId,
                attachmentId: attachmentId
            ) ? path : nil
        }
        guard (isImage && readableLocalPath != nil) || readablePreviewPath != nil,
              image == nil,
              !isLoading else {
            return
        }

        // Cancel any existing task to prevent orphaned tasks
        loadTask?.cancel()

        isLoading = true
        let fallbackDecodeSize = ThumbnailDecodeSize(points: targetSize, displayScale: PlatformScreen.scale)
        loadTask = Task {
            var loadedImage: PlatformImage?

            // Try downsampled first for images with local path
            if let readableLocalPath, isImage {
                loadedImage = await cache.loadDownsampledImage(
                    for: attachmentId,
                    messageId: messageId,
                    from: readableLocalPath,
                    targetSize: targetSize
                )
            }

            // Fall back to preview thumbnail
            if loadedImage == nil {
                loadedImage = await cache.loadThumbnail(
                    for: attachmentId,
                    messageId: messageId,
                    from: readablePreviewPath,
                    decodeSize: fallbackDecodeSize
                )
            }

            guard !Task.isCancelled else { return }
            await publish(loadedImage)
        }
    }

    /// Load a poster frame for a video attachment from its local file.
    func loadVideoThumbnail(
        attachmentId: String?,
        messageId: String? = nil,
        localPath: String?,
        targetSize: CGSize
    ) {
        guard let attachmentId else {
            reset()
            return
        }
        isShown = true
        let request = LoadRequest.videoThumbnail(
            attachmentId: attachmentId,
            messageId: messageId,
            localPath: localPath,
            targetSize: targetSize
        )
        prepare(for: request)
        guard AttachmentPaths.isReadableStoragePath(
            localPath,
            messageId: messageId,
            attachmentId: attachmentId
        ), image == nil, !isLoading else {
            return
        }

        // Cancel any existing task to prevent orphaned tasks
        loadTask?.cancel()

        isLoading = true
        let operation = loadVideoThumbnailOperation
        loadTask = Task {
            let loadedImage = await operation(attachmentId, messageId, localPath, targetSize)
            guard !Task.isCancelled else { return }
            self.image = loadedImage
            self.isLoading = false
        }
    }

    /// Ends the load in flight and keeps the image, for the view's next appearance; a memory
    /// warning takes it from here on (`dropImageIfNotShown`).
    func cancel() {
        isShown = false
        loadTask?.cancel()
        loadTask = nil
        isLoading = false
    }

    func reset() {
        cancel()
        image = nil
        imageBackdrop = .none
        currentRequest = nil
    }

    /// A memory warning, for a loader no view shows: the image goes, and the request stays, so the
    /// view's next appearance loads it again (a load asks only that there be no image and no load
    /// in flight). The loader a view shows keeps its image, which is on screen.
    private func dropImageIfNotShown() {
        guard !isShown else { return }
        image = nil
        imageBackdrop = .none
    }

    private func prepare(for request: LoadRequest) {
        guard currentRequest != request else { return }
        loadTask?.cancel()
        loadTask = nil
        image = nil
        imageBackdrop = .none
        isLoading = false
        currentRequest = request
    }

    /// Resolving the backdrop suspends, so the caller's cancellation check has to run again
    /// after it: `cancel()` or a newer request may have landed in between.
    private func publish(_ loadedImage: PlatformImage?) async {
        let backdrop = await resolveBackdropOperation(loadedImage)
        guard !Task.isCancelled else { return }
        image = loadedImage
        imageBackdrop = backdrop
        isLoading = false
    }
}
