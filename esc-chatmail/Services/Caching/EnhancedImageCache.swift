import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Two-tier image cache: fast memory cache backed by persistent disk cache
actor EnhancedImageCache: MemoryWarningHandler {
    static let shared = EnhancedImageCache()

    private let memoryCache: NSCache<NSString, PlatformImage>
    private let diskCache: DiskImageCache
    private let requestManager = ImageRequestManager()
    private let memoryObserver = MemoryWarningObserver()

    /// Both parameters are testing seams (a cost-recording spy, a disk cache in a
    /// directory of the test's own); production code uses `shared`. Defaulted, the disk
    /// cache is `DiskImageCache.shared`, which creates `Caches/ImageCache` and starts its
    /// hourly sweep, so a test that touches no disk passes one of its own.
    init(
        memoryCache: NSCache<NSString, PlatformImage> = NSCache(),
        diskCache: DiskImageCache = .shared
    ) {
        self.memoryCache = memoryCache
        self.diskCache = diskCache
        memoryCache.countLimit = 100
        memoryCache.totalCostLimit = 50 * 1024 * 1024 // 50 MB

        // Observe memory warnings
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.memoryObserver.start(handler: self)
        }
    }

    // MARK: - MemoryWarningHandler

    func handleMemoryWarning() async {
        clearMemory()
    }

    /// Gets image from cache (memory first, then disk)
    func get(for key: String) async -> PlatformImage? {
        // Check memory cache (NSCache is thread-safe)
        if let cached = memoryCache.object(forKey: key as NSString) {
            return cached
        }

        // Check disk cache
        if let data = await diskCache.getData(for: key),
           let diskImage = await Self.decodedImage(from: data) {
            // Promote to memory cache
            memoryCache.setObject(diskImage, forKey: key as NSString, cost: diskImage.estimatedCacheCost)
            return diskImage
        }

        return nil
    }

    /// Decodes a disk entry with a bounded bitmap size. What disk keeps depends
    /// on the writer: `DiskImageCache.save(_ data:)` keeps the bytes it is
    /// given, and `save(_ image:)`, the remote image tier's only writer, keeps a
    /// PNG or JPEG re-encoding of an image `RemoteImageFetcher` has already
    /// downsampled. Either way the decoded bitmap is capped here, and an entry
    /// past `ImageDownsampler`'s source-pixel budget (one an earlier build
    /// wrote) is refused undecoded. Consumers render at most full-screen width,
    /// and the downsampled result being promoted to the memory cache is what
    /// keeps the memory cache's cost accounting meaningful.
    private nonisolated static func decodedImage(from data: Data) async -> PlatformImage? {
        ImageDownsampler.decode(data: data)
    }

    /// Sets image in both caches
    func set(_ image: PlatformImage, for key: String) async {
        memoryCache.setObject(image, forKey: key as NSString, cost: image.estimatedCacheCost)

        // Save to disk
        await diskCache.save(image, for: key)
    }

    /// Clears memory cache only
    func clearMemory() {
        memoryCache.removeAllObjects()
    }

    /// Clears both memory and disk cache, and the memory of failed URLs: a sign-out's
    /// cleanup must leave the next account no verdict on a URL, and a URL that failed
    /// for good under one account is tried once more under the next. A memory, not a
    /// fence: a load in flight at the clear still records its verdict when it ends.
    func clearAll() async {
        memoryCache.removeAllObjects()
        await diskCache.clearAll()
        await requestManager.clearFailedURLs()
    }

    /// Loads an image from URL with deduplication and two-tier caching
    func loadImage(from urlString: String) async -> PlatformImage? {
        // Check caches first
        if let cached = await get(for: urlString) {
            return cached
        }

        // Handle file:// URLs (local avatars)
        if urlString.hasPrefix("file://") {
            if let data = await AvatarStorage.shared.loadAvatar(from: urlString),
               let image = PlatformImage(data: data) {
                memoryCache.setObject(image, forKey: urlString as NSString, cost: image.estimatedCacheCost)
                return image
            }
            return nil
        }

        // Handle data:// URLs (legacy base64)
        if urlString.hasPrefix("data:image") {
            if let image = await ImageDecoder.decodeBase64Async(urlString) {
                memoryCache.setObject(image, forKey: urlString as NSString, cost: image.estimatedCacheCost)
                return image
            }
            return nil
        }

        // Handle HTTP URLs - use actor for thread-safe deduplication
        return await requestManager.loadImage(from: urlString) { [self] image in
            if let image = image {
                Task {
                    await self.set(image, for: urlString)
                }
            }
        }
    }
}
