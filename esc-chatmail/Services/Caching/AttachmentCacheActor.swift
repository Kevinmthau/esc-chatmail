import AVFoundation
import CoreData
#if canImport(UIKit)
import UIKit
#endif

struct AttachmentCacheAccountGeneration: Equatable, Sendable {
    fileprivate let value: UInt64
}

/// Thread-safe actor-based cache for attachment images.
/// Uses LRUCacheActor internally for proper concurrency.
actor AttachmentCacheActor: MemoryWarningHandler {
    static let shared = AttachmentCacheActor()

    /// Posted on `memoryWarningPurgeCenter` once a memory warning has emptied the caches, for the
    /// loaders whose views are off screen, which then let their images go
    /// (`AttachmentThumbnailLoader`).
    static let memoryWarningPurgeNotification = Notification.Name("AttachmentCacheActor.memoryWarningPurge")

    // MARK: - Cache Instances

    private let thumbnailCache: LRUCacheActor<String, PlatformImage>
    private let fullImageCache: LRUCacheActor<String, PlatformImage>
    private let requestManager = InFlightRequestManager<String, PlatformImage>()
    private let memoryObserver = MemoryWarningObserver()
    private let loadAttachmentData: @Sendable (String?) async -> Data?
    private let memoryWarningPurgeCenter: NotificationCenter
    private var cacheIdentitiesByAttachmentId: [String: Set<String>] = [:]
    private var acceptsAccountWork = true
    private var accountGeneration: UInt64 = 0

    // MARK: - Initialization

    init(
        loadAttachmentData: @escaping @Sendable (String?) async -> Data? = { path in
            AttachmentPaths.loadData(from: path)
        },
        thumbnailCacheConfiguration: CacheConfiguration = .thumbnailCache(),
        memoryWarningPurgeCenter: NotificationCenter = .default
    ) {
        self.loadAttachmentData = loadAttachmentData
        self.memoryWarningPurgeCenter = memoryWarningPurgeCenter
        // Thumbnail cache: 50 MB of decoded pixels (`PlatformImage.estimatedCacheCost`), 500
        // entries at most.
        self.thumbnailCache = LRUCacheActor(config: thumbnailCacheConfiguration)

        // Downsampled images (`loadDownsampledImage`): ~100 MB.
        self.fullImageCache = LRUCacheActor(config: .fullImageCache())

        // Observe memory warnings
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.memoryObserver.start(handler: self)
        }
    }

    // MARK: - MemoryWarningHandler

    /// Memory pressure empties the caches but must never retire the account
    /// generation: in-flight loads captured the current generation and would
    /// otherwise evict and throw away the image they just decoded.
    ///
    /// The loaders are told after the clear (`memoryWarningPurgeNotification`), from here alone:
    /// the iOS background trim's `clearCache(level: .aggressive)` posts nothing, because its steps
    /// remove stored entries and nothing else (`BackgroundMemoryTrim`).
    func handleMemoryWarning() async {
        await clearCache(level: .aggressive)
        memoryWarningPurgeCenter.post(name: Self.memoryWarningPurgeNotification, object: nil)
    }

    // MARK: - Cache Clear Levels

    enum CacheClearLevel {
        case moderate   // Clear the downsampled images
        case aggressive // Clear everything
    }

    /// Rejects new account-scoped cache work and invalidates every in-flight
    /// generation. AuthSession calls this before deleting attachment files.
    func closeAdmission() {
        acceptsAccountWork = false
        accountGeneration &+= 1
    }

    func reopenAdmission() {
        acceptsAccountWork = true
    }

    func captureAccountGeneration() -> AttachmentCacheAccountGeneration? {
        guard acceptsAccountWork else { return nil }
        return AttachmentCacheAccountGeneration(value: accountGeneration)
    }

    func isAccountGenerationCurrent(_ generation: AttachmentCacheAccountGeneration) -> Bool {
        acceptsAccountWork && generation.value == accountGeneration
    }

    /// Retires the current account generation and empties every cache.
    /// Only an account transition may advance the generation: `clearCache(level:)`
    /// is also driven by ordinary memory pressure and the background trim, and bumping the epoch there
    /// would make every in-flight load evict and discard the image it just decoded.
    func clearForAccountTransition() async {
        accountGeneration &+= 1
        await clearCache(level: .aggressive)
    }

    func clearCache(level: CacheClearLevel = .moderate) async {
        switch level {
        case .moderate:
            await fullImageCache.clear()
        case .aggressive:
            // Clear first so identities registered by loads that enter while
            // the cache actors are being awaited remain discoverable.
            cacheIdentitiesByAttachmentId.removeAll()
            await fullImageCache.clear()
            await thumbnailCache.clear()
            await requestManager.clearFailedKeys()
        }
    }

    // MARK: - Thumbnail Loading

    /// The stored preview at `path`, decoded to the least size that covers `decodeSize`
    /// (`ThumbnailDecodeSize`), or at its own size where that is nil.
    ///
    /// The decode is forced inside the deduplicated operation, off this actor
    /// (`kCGImageSourceShouldCacheImmediately`), and the entry is charged what the bitmap
    /// holds (`PlatformImage.estimatedCacheCost`). Until 2026-11-28 the preview was decoded
    /// whole through `PlatformImage(data:)`, lazily, and charged the size of a JPEG re-encode
    /// made on this actor at every miss: the encode was what forced the decode, and the 50 MB
    /// budget counted a few hundred kilobytes for a bitmap of 7.7 MB (architecture review
    /// 2026-11, caching-memory#1).
    func loadThumbnail(
        for attachmentId: String,
        messageId: String? = nil,
        from path: String?,
        decodeSize: ThumbnailDecodeSize? = nil
    ) async -> PlatformImage? {
        guard acceptsAccountWork,
              let path,
              AttachmentPaths.isReadableStoragePath(
                  path,
                  messageId: messageId,
                  attachmentId: attachmentId
              ) else {
            return nil
        }
        let generation = accountGeneration
        let cacheIdentity = registerCacheIdentity(
            attachmentId: attachmentId,
            messageId: messageId
        )
        let cacheKey = Self.thumbnailCacheKey(
            cacheIdentity,
            sourcePath: path,
            decodeSize: decodeSize,
            generation: generation
        )

        // Check memory cache
        if let cached = await thumbnailCache.get(cacheKey) {
            guard acceptsAccountWork, generation == accountGeneration else { return nil }
            return cached
        }

        // Use request manager for deduplication
        let loadAttachmentData = self.loadAttachmentData
        let result = await requestManager.deduplicated(key: cacheKey) {
            // Load from disk
            guard let data = await loadAttachmentData(path) else {
                return nil
            }

            return Self.decodedThumbnail(from: data, decodeSize: decodeSize)
        }

        guard acceptsAccountWork, generation == accountGeneration else { return nil }

        // Cache the result
        if let image = result {
            await thumbnailCache.set(cacheKey, value: image, sizeBytes: image.estimatedCacheCost)
            guard acceptsAccountWork, generation == accountGeneration else {
                await thumbnailCache.remove(cacheKey)
                return nil
            }
            cacheIdentitiesByAttachmentId[attachmentId, default: []].insert(cacheIdentity)
        }

        return result
    }

    /// The grid prefers a preview, but a stale or invalid preview path must not hide an
    /// available original. Keep both attempts in the same account generation.
    func loadGridPreview(
        for attachmentId: String, messageId: String?, previewPath: String?,
        localPath: String?, targetSize: CGSize, decodeSize: ThumbnailDecodeSize?
    ) async -> PlatformImage? {
        guard let generation = captureAccountGeneration() else { return nil }
        let preview = await loadThumbnail(
            for: attachmentId, messageId: messageId, from: previewPath, decodeSize: decodeSize
        )
        guard !Task.isCancelled, isAccountGenerationCurrent(generation) else { return nil }
        if let preview { return preview }
        let original = await loadDownsampledImage(
            for: attachmentId, messageId: messageId, from: localPath, targetSize: targetSize
        )
        guard !Task.isCancelled, isAccountGenerationCurrent(generation) else { return nil }
        return original
    }

    // MARK: - Video Thumbnail Loading

    /// Extracts and caches a poster frame for a video attachment. Routed
    /// through the same budgeted, memory-pressure-evictable thumbnail LRU as
    /// every other attachment image, so decoded video frames are never pinned
    /// outside the cache's budget and re-appearing cards hit the cache
    /// instead of re-running AVAssetImageGenerator.
    func loadVideoThumbnail(
        for attachmentId: String,
        messageId: String? = nil,
        from path: String?,
        targetSize: CGSize
    ) async -> PlatformImage? {
        guard targetSize.width > 0, targetSize.height > 0,
              targetSize.width.isFinite, targetSize.height.isFinite else {
            return nil
        }
        guard acceptsAccountWork,
              let path,
              AttachmentPaths.isReadableStoragePath(
                  path,
                  messageId: messageId,
                  attachmentId: attachmentId
              ) else {
            return nil
        }
        let generation = accountGeneration
        let cacheIdentity = registerCacheIdentity(
            attachmentId: attachmentId,
            messageId: messageId
        )
        let cacheKey = Self.videoThumbnailCacheKey(
            cacheIdentity,
            sourcePath: path,
            targetSize: targetSize,
            generation: generation
        )

        // Check memory cache
        if let cached = await thumbnailCache.get(cacheKey) {
            guard acceptsAccountWork, generation == accountGeneration else { return nil }
            return cached
        }

        guard let url = AttachmentPaths.fullURL(for: path) else {
            return nil
        }

        // Capture screen scale on main actor so the frame is sized for the
        // display, not a fixed oversize.
        let scale = await MainActor.run { PlatformScreen.scale }
        let maximumPixelSize = CGSize(
            width: targetSize.width * scale,
            height: targetSize.height * scale
        )

        let result = await requestManager.deduplicated(key: cacheKey) {
            await Self.extractVideoPosterFrame(at: url, maximumPixelSize: maximumPixelSize)
        }

        guard acceptsAccountWork, generation == accountGeneration else { return nil }

        if let image = result {
            // What the frame's bitmap holds, as for every thumbnail; never a JPEG re-encode.
            await thumbnailCache.set(cacheKey, value: image, sizeBytes: image.estimatedCacheCost)
            guard acceptsAccountWork, generation == accountGeneration else {
                await thumbnailCache.remove(cacheKey)
                return nil
            }
            cacheIdentitiesByAttachmentId[attachmentId, default: []].insert(cacheIdentity)
        }

        return result
    }

    private static func extractVideoPosterFrame(
        at url: URL,
        maximumPixelSize: CGSize
    ) async -> PlatformImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = maximumPixelSize
        let time = CMTime(seconds: 0.5, preferredTimescale: 600)
        do {
            let (cgImage, _) = try await generator.image(at: time)
            return PlatformImage(cgImage: cgImage)
        } catch is CancellationError {
            // Not currently reachable: the request manager runs this in its
            // own unstructured Task that no caller cancels — frames complete
            // and get cached, which is what makes scroll-back a cache hit.
            // Kept so a future cancelling caller stays silent here.
            return nil
        } catch {
            // Real extraction failures (undecodable video) must reach the log.
            Log.debug(
                "Video poster frame extraction failed: \(Log.redact(error: error))",
                category: .attachment
            )
            return nil
        }
    }

    // MARK: - Downsampled Image Loading

    func loadDownsampledImage(
        for attachmentId: String,
        messageId: String? = nil,
        from path: String?,
        targetSize: CGSize
    ) async -> PlatformImage? {
        guard targetSize.width > 0, targetSize.height > 0,
              targetSize.width.isFinite, targetSize.height.isFinite else {
            Log.debug("Skipping downsample for \(attachmentId): invalid target size \(targetSize)", category: .attachment)
            return nil
        }
        guard acceptsAccountWork,
              let path,
              AttachmentPaths.isReadableStoragePath(
                  path,
                  messageId: messageId,
                  attachmentId: attachmentId
              ) else {
            return nil
        }
        let generation = accountGeneration
        let cacheIdentity = registerCacheIdentity(
            attachmentId: attachmentId,
            messageId: messageId
        )

        let cacheKey = Self.downsampledCacheKey(
            cacheIdentity,
            sourcePath: path,
            targetSize: targetSize,
            generation: generation
        )

        // Check memory cache
        if let cached = await fullImageCache.get(cacheKey) {
            guard acceptsAccountWork, generation == accountGeneration else { return nil }
            return cached
        }

        // Load and downsample
        guard let url = AttachmentPaths.fullURL(for: path) else {
            return nil
        }

        // Capture screen scale on main actor before detached task
        let scale = await MainActor.run { PlatformScreen.scale }

        let image = await Task.detached(priority: .userInitiated) {
            self.downsampleImage(at: url, to: targetSize, scale: scale)
        }.value

        guard acceptsAccountWork, generation == accountGeneration else { return nil }

        // Cache the downsampled image
        if let image = image {
            // The bitmap's pixels: the target size is in points, so a cost made from it
            // counted a ninth of a 3x display's bitmap.
            await fullImageCache.set(cacheKey, value: image, sizeBytes: image.estimatedCacheCost)
            guard acceptsAccountWork, generation == accountGeneration else {
                await fullImageCache.remove(cacheKey)
                return nil
            }
            cacheIdentitiesByAttachmentId[attachmentId, default: []].insert(cacheIdentity)
        }

        return image
    }

    /// A preview's bytes decoded, upright, to the least size that covers `decodeSize`, or at the
    /// image's own size where that is nil, with the decode forced now
    /// (`kCGImageSourceShouldCacheImmediately`) rather than at the image's first draw on the
    /// main thread. An image past the source-pixel budget is refused, as every decode of a
    /// sender's image is (`ImageProcessor.isWithinDecodeBudget`). What ImageIO cannot read as
    /// an image falls back to `PlatformImage(data:)`, as before, which is lazy.
    nonisolated static func decodedThumbnail(from data: Data, decodeSize: ThumbnailDecodeSize?) -> PlatformImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
              let sourcePixelSize = ImageProcessor.sourcePixelSize(of: source) else {
            return PlatformImage(data: data)
        }
        guard ImageProcessor.isWithinDecodeBudget(sourcePixelSize) else { return nil }
        // Covering is measured against the image as it is shown: a photo turned a quarter turn
        // by its EXIF orientation swaps its axes, and measured unturned it was decoded larger
        // than its frame needs.
        let shownPixelSize = ImageProcessor.orientedPixelSize(of: source) ?? sourcePixelSize
        let longerSide = decodeSize?.longerSide(forSourceOf: shownPixelSize)
            ?? max(sourcePixelSize.width, sourcePixelSize.height)
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: longerSide
        ] as CFDictionary
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else {
            return PlatformImage(data: data)
        }
        return PlatformImage(cgImage: thumbnail)
    }

    private nonisolated func downsampleImage(
        at url: URL,
        to targetSize: CGSize,
        scale: CGFloat
    ) -> PlatformImage? {
        guard targetSize.width > 0, targetSize.height > 0,
              targetSize.width.isFinite, targetSize.height.isFinite,
              scale > 0, scale.isFinite else {
            return nil
        }

        let imageSourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, imageSourceOptions) else {
            return nil
        }
        // The original is the sender's, and the bubble reads it in place of a flattened preview
        // (`thumbnailFlattensTransparency`), so the same budget as the preview's holds here: an
        // image past it is refused before any of it is decoded, and the loader falls back to the
        // preview, which such an image does not have.
        guard let sourcePixelSize = ImageProcessor.sourcePixelSize(of: imageSource),
              ImageProcessor.isWithinDecodeBudget(sourcePixelSize) else {
            return nil
        }

        let shownSize = ImageProcessor.orientedPixelSize(of: imageSource) ?? sourcePixelSize
        let sourceLongerSide = max(shownSize.width, shownSize.height)
        let covering = max(
            sourceLongerSide * targetSize.width * scale / shownSize.width,
            sourceLongerSide * targetSize.height * scale / shownSize.height
        )
        let maxDimensionInPixels = min(covering.rounded(.up), sourceLongerSide)
        guard maxDimensionInPixels > 0, maxDimensionInPixels.isFinite else {
            return nil
        }

        let downsampleOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimensionInPixels
        ] as CFDictionary

        guard let downsampledImage = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, downsampleOptions) else {
            return nil
        }

        return PlatformImage(cgImage: downsampledImage)
    }

    // MARK: - Cache Removal

    /// Removes all cached data for a specific attachment ID.
    /// Use this when an attachment download fails and needs rollback.
    func removeFromCache(_ attachmentId: String) async {
        guard let generation = captureAccountGeneration() else { return }
        await removeFromCache(
            attachmentId,
            expectedAccountGeneration: generation
        )
    }

    /// Removes data only when the caller still belongs to the captured account.
    /// Old Core Data save notifications can otherwise resume after sign-out and
    /// evict a reopened account's entry with the same attachment ID.
    func removeFromCache(
        _ attachmentId: String,
        expectedAccountGeneration: AttachmentCacheAccountGeneration
    ) async {
        guard isAccountGenerationCurrent(expectedAccountGeneration) else { return }
        let generation = expectedAccountGeneration.value
        var cacheIdentities = cacheIdentitiesByAttachmentId.removeValue(
            forKey: attachmentId
        ) ?? []
        // Preserve compatibility for local attachments and callers that pass
        // an already-derived identity rather than a raw attachment ID.
        cacheIdentities.insert(attachmentId)
        for cacheIdentity in cacheIdentities {
            await removeCacheIdentity(cacheIdentity, generation: generation)
        }
    }

    /// Removes only one message's cache entries when sibling messages reuse a
    /// Gmail attachment ID. Rollback uses this path so a failed download cannot
    /// evict a successfully downloaded sibling.
    func removeFromCache(messageId: String?, attachmentId: String) async {
        guard let generation = captureAccountGeneration() else { return }
        await removeFromCache(
            messageId: messageId,
            attachmentId: attachmentId,
            expectedAccountGeneration: generation
        )
    }

    func removeFromCache(
        messageId: String?,
        attachmentId: String,
        expectedAccountGeneration: AttachmentCacheAccountGeneration
    ) async {
        guard isAccountGenerationCurrent(expectedAccountGeneration) else { return }
        guard let messageId, !messageId.isEmpty else {
            await removeFromCache(
                attachmentId,
                expectedAccountGeneration: expectedAccountGeneration
            )
            return
        }
        let cacheIdentity = AttachmentPaths.cacheIdentity(
            messageId: messageId,
            attachmentId: attachmentId
        )
        if var identities = cacheIdentitiesByAttachmentId[attachmentId] {
            identities.remove(cacheIdentity)
            cacheIdentitiesByAttachmentId[attachmentId] = identities.isEmpty ? nil : identities
        }
        await removeCacheIdentity(
            cacheIdentity,
            generation: expectedAccountGeneration.value
        )
    }

    /// Serializes attachment-file deletion with close/reopen admission. The
    /// synchronous file operation cannot interleave with `closeAdmission()` on
    /// this actor, and a retired generation is rejected before touching disk.
    func deleteFile(
        at relativePath: String,
        expectedAccountGeneration: AttachmentCacheAccountGeneration
    ) {
        guard isAccountGenerationCurrent(expectedAccountGeneration) else { return }
        AttachmentPaths.deleteFile(at: relativePath)
    }

    /// Removes the files of attachments a save deleted, some time after that save.
    ///
    /// Each chunk is one turn on this actor with no suspension in it, so `closeAdmission()`
    /// cannot land between a chunk's check of the generation and its unlinks, and a load
    /// waits for one chunk at most. Within a chunk a file is left where a stored row still
    /// names its path (a path can be shared by sibling messages), or where it was written
    /// after the delete (`DeletedRowFileReclamation`). A file stored under an ID the app made
    /// is never taken here, and the store is not asked about it
    /// (`DeletedRowFileReclamation.isRemovedWithItsRow`).
    ///
    /// - Parameters:
    ///   - deletedAt: When the deleting save was posted.
    ///   - referencedPaths: The paths among those given that a stored row names. A throw
    ///     removes nothing of that chunk.
    func deleteFiles(
        at relativePaths: [String],
        deletedAt: Date,
        expectedAccountGeneration: AttachmentCacheAccountGeneration,
        chunkSize: Int = 200,
        referencedPaths: @Sendable ([String]) throws -> Set<String>
    ) async {
        let chunkSize = max(1, chunkSize)
        let relativePaths = relativePaths.filter(DeletedRowFileReclamation.isRemovedWithItsRow)
        var start = 0
        while start < relativePaths.count {
            guard !Task.isCancelled else { return }
            let chunk = Array(relativePaths[start..<min(start + chunkSize, relativePaths.count)])
            start += chunkSize
            guard deleteFileChunk(
                chunk,
                deletedAt: deletedAt,
                expectedAccountGeneration: expectedAccountGeneration,
                referencedPaths: referencedPaths
            ) else { return }
            await Task.yield()
        }
    }

    /// One attachment whose original the content eviction pass chose (`ContentEvictionPass`).
    struct EvictableOriginal: Sendable, Hashable {
        let objectID: NSManagedObjectID
        let originalPath: String
        let previewPath: String
    }

    /// Removes the originals the content eviction pass chose, whose rows and previews stay.
    /// One turn on this actor with no suspension, so `closeAdmission()` cannot land between the
    /// generation check and the unlinks.
    ///
    /// An original is left, and its row is not marked, where:
    /// - its path is not `AttachmentPaths.isRedownloadable` (asserted again here: a `local_`
    ///   file exists only on this device);
    /// - its preview is missing, or is as large as the original: a preview stored as a clone of
    ///   its original (`AttachmentPaths.storeClone`), or a copy of its bytes, shares what the
    ///   original holds or is all the view has to draw, so neither half is removed;
    /// - it was written after `decidedAt` (a download since the pass decided), or at or after
    ///   `writtenBefore`, the pass's age cutoff (the age was read from the message's date, and a
    ///   message stored again lately has a new file), its date or size cannot be read, or the
    ///   removal failed.
    ///
    /// A missing original with its preview on disk is gone already and is reported as gone.
    ///
    /// - Returns: The rows whose originals are gone now, or nil when the caller's account is no
    ///   longer the current one: nothing was removed.
    func evictOriginals(
        _ originals: [EvictableOriginal],
        decidedAt: Date,
        writtenBefore: Date,
        expectedAccountGeneration: AttachmentCacheAccountGeneration
    ) -> Set<NSManagedObjectID>? {
        guard isAccountGenerationCurrent(expectedAccountGeneration) else { return nil }
        var gone = Set<NSManagedObjectID>()
        for original in originals {
            guard AttachmentPaths.isRedownloadable(original.originalPath),
                  let originalURL = AttachmentPaths.fullURL(for: original.originalPath),
                  let previewURL = AttachmentPaths.fullURL(for: original.previewPath),
                  let previewSize = try? previewURL.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
                continue
            }
            guard FileManager.default.fileExists(atPath: originalURL.path) else {
                gone.insert(original.objectID)
                continue
            }
            guard let values = try? originalURL.resourceValues(
                forKeys: [.fileSizeKey, .contentModificationDateKey]
            ),
                  let originalSize = values.fileSize,
                  let modified = values.contentModificationDate,
                  modified <= decidedAt,
                  modified < writtenBefore,
                  previewSize < originalSize else {
                continue
            }
            do {
                try FileManager.default.removeItem(at: originalURL)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                // Gone between the two calls: what the removal wanted.
            } catch {
                Log.error("Evicting an attachment original failed", category: .attachment, error: error)
                continue
            }
            gone.insert(original.objectID)
        }
        return gone
    }

    /// False once the caller's account is no longer the current one.
    private func deleteFileChunk(
        _ relativePaths: [String],
        deletedAt: Date,
        expectedAccountGeneration: AttachmentCacheAccountGeneration,
        referencedPaths: @Sendable ([String]) throws -> Set<String>
    ) -> Bool {
        guard isAccountGenerationCurrent(expectedAccountGeneration) else { return false }
        let referenced: Set<String>
        do {
            referenced = try referencedPaths(relativePaths)
        } catch {
            Log.error(
                "Leaving deleted attachments' files: stored rows could not be read",
                category: .attachment,
                error: error
            )
            return true
        }
        for relativePath in relativePaths where !referenced.contains(relativePath) {
            guard let url = AttachmentPaths.fullURL(for: relativePath),
                  !DeletedRowFileReclamation.wasWrittenAfter(deletedAt, fileAt: url) else {
                continue
            }
            AttachmentPaths.deleteFile(at: relativePath)
        }
        return true
    }

    private func registerCacheIdentity(
        attachmentId: String,
        messageId: String?
    ) -> String {
        let cacheIdentity = AttachmentPaths.cacheIdentity(
            messageId: messageId,
            attachmentId: attachmentId
        )
        cacheIdentitiesByAttachmentId[attachmentId, default: []].insert(cacheIdentity)
        return cacheIdentity
    }

    private func removeCacheIdentity(_ cacheIdentity: String, generation: UInt64) async {
        let thumbnailPrefix = Self.thumbnailCachePrefix(
            cacheIdentity,
            generation: generation
        )
        let thumbnailKeys = await thumbnailCache.allKeys().filter {
            $0.hasPrefix(thumbnailPrefix)
        }
        for key in thumbnailKeys {
            await thumbnailCache.remove(key)
        }

        let downsampledPrefix = Self.downsampledCachePrefix(
            cacheIdentity,
            generation: generation
        )
        let downsampledKeys = await fullImageCache.allKeys().filter {
            $0.hasPrefix(downsampledPrefix)
        }
        for key in downsampledKeys {
            await fullImageCache.remove(key)
        }

    }

    /// Keeps the thumbnail prefix, which identity-based invalidation and the aggressive clear
    /// find entries by, and names the decoded size after the path, so a preview drawn at two
    /// sizes is two entries.
    private nonisolated static func thumbnailCacheKey(
        _ attachmentId: String,
        sourcePath: String,
        decodeSize: ThumbnailDecodeSize?,
        generation: UInt64
    ) -> String {
        let size = decodeSize?.cacheKeyComponent ?? ""
        return "\(thumbnailCachePrefix(attachmentId, generation: generation))\(sourcePath)\(size)"
    }

    private nonisolated static func thumbnailCachePrefix(
        _ attachmentId: String,
        generation: UInt64
    ) -> String {
        "g\(generation):thumb_\(attachmentId)|"
    }

    private nonisolated static func videoThumbnailCacheKey(
        _ attachmentId: String,
        sourcePath: String,
        targetSize: CGSize,
        generation: UInt64
    ) -> String {
        // Shares the thumbnail prefix so identity-based invalidation and the
        // aggressive-clear path cover video frames with no extra bookkeeping.
        "\(thumbnailCachePrefix(attachmentId, generation: generation))video|\(sourcePath)|\(Int(targetSize.width))x\(Int(targetSize.height))"
    }

    private nonisolated static func downsampledCacheKey(
        _ attachmentId: String,
        sourcePath: String,
        targetSize: CGSize,
        generation: UInt64
    ) -> String {
        "\(downsampledCachePrefix(attachmentId, generation: generation))\(sourcePath)|\(Int(targetSize.width))x\(Int(targetSize.height))"
    }

    private nonisolated static func downsampledCachePrefix(
        _ attachmentId: String,
        generation: UInt64
    ) -> String {
        "g\(generation):downsampled_\(attachmentId)|"
    }
}
