import CoreGraphics
import CryptoKit
import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Persistent disk cache for remote images (Google People API photos, etc.)
/// Survives app restarts, reducing network requests significantly.
actor DiskImageCache: PeriodicCleanupHandler {
    /// The production cache: owns `Caches/ImageCache` and sweeps it hourly.
    /// The `true` here is what keeps that directory bounded across relaunches
    /// (see `init`); nothing else schedules the sweep.
    static let shared = DiskImageCache(startsPeriodicCleanup: true)

    private nonisolated let cacheDirectory: URL
    private let fileManager = FileManager.default
    private let maxCacheAge: TimeInterval = 7 * 24 * 60 * 60 // 7 days
    private let maxCacheSize: Int64 = 100 * 1024 * 1024 // 100 MB

    // Track estimated cache size to avoid frequent disk scans
    private var estimatedCacheSize: Int64 = 0
    private var lastCleanupTime: Date = .distantPast
    private let cleanupInterval: TimeInterval = 300 // 5 minutes between cleanups

    /// Prevents concurrent cleanup operations from racing
    private var isCleaningUp = false

    /// Periodic cleanup task helper
    private let cleanupTask = PeriodicCleanupTask()

    /// The directory and the sweep flag are testing seams; production code
    /// uses `shared`. The flag has no default because neither value is safe
    /// to assume. On, an injected instance is retained for the life of a task
    /// nothing cancels (`PeriodicCleanupTask` captures its handler) and its
    /// immediate first pass races a test still writing fixtures into the
    /// directory, whose own `performCleanup()` then returns early on
    /// `isCleaningUp`. Off, a production instance silently stops bounding its
    /// directory: `save()`'s size check fires only on an estimate that restarts
    /// at zero every launch, so without the hourly sweep the directory grows
    /// without limit across relaunches.
    init(cacheDirectory: URL? = nil, startsPeriodicCleanup: Bool) {
        if let cacheDirectory {
            self.cacheDirectory = cacheDirectory
        } else {
            let cachesPath = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.cacheDirectory = cachesPath.appendingPathComponent("ImageCache")
        }
        Self.createDirectoryIfNeeded(at: self.cacheDirectory)

        if startsPeriodicCleanup {
            // Start periodic cleanup in a separate task to comply with Swift 6 actor init rules
            Task { self.cleanupTask.start(handler: self, interval: .hours(1), runImmediately: true) }
        }
    }

    // MARK: - PeriodicCleanupHandler

    func performCleanup() async {
        guard !isCleaningUp else { return }
        isCleaningUp = true
        await cleanExpiredEntries()
        let size = totalSize()
        estimatedCacheSize = size
        isCleaningUp = false
    }

    private func updateEstimatedSize(_ size: Int64) {
        estimatedCacheSize = size
    }

    private static func createDirectoryIfNeeded(at directory: URL) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path) {
            FileSystemErrorHandler.createDirectory(at: directory, category: .general)
        }
    }

    // MARK: - Public API

    /// Gets cached image data for a URL
    func getData(for urlString: String) -> Data? {
        let fileURL = cacheFileURL(for: urlString)

        guard fileManager.fileExists(atPath: fileURL.path) else {
            return nil
        }

        // Check if expired
        do {
            let attributes = try fileManager.attributesOfItem(atPath: fileURL.path)
            if let modDate = attributes[.modificationDate] as? Date,
               Date().timeIntervalSince(modDate) > maxCacheAge {
                FileSystemErrorHandler.removeItem(at: fileURL, category: .general)
                return nil
            }
        } catch {
            Log.debug("Failed to read cache file attributes: \(fileURL.lastPathComponent)", category: .general)
        }

        return FileSystemErrorHandler.loadData(from: fileURL, category: .general)
    }

    /// Gets cached image for a URL, decoded with a bounded bitmap size.
    /// What disk keeps depends on the writer: `save(_ data:)` keeps the bytes
    /// it is given, and `save(_ image:)`, the remote image tier's only writer,
    /// keeps a PNG or JPEG re-encoding of an image `RemoteImageFetcher` has already
    /// downsampled. Either way the decoded bitmap is capped here, and an entry
    /// past `ImageDownsampler`'s source-pixel budget (one an earlier build
    /// wrote) is refused undecoded. Consumers render at most full-screen
    /// width, and the downsampled result being promoted to the memory cache is
    /// the desired behavior — it is what keeps the memory cache's cost
    /// accounting meaningful.
    func getImage(for urlString: String) -> PlatformImage? {
        guard let data = getData(for: urlString) else { return nil }
        return ImageDownsampler.decode(data: data)
    }

    /// Saves image data to cache
    func save(_ data: Data, for urlString: String) {
        let fileURL = cacheFileURL(for: urlString)
        FileSystemErrorHandler.writeData(data, to: fileURL, category: .general)

        // Update estimated size
        estimatedCacheSize += Int64(data.count)

        // Check if cleanup is needed (rate limited to avoid frequent disk scans)
        if estimatedCacheSize > maxCacheSize &&
           Date().timeIntervalSince(lastCleanupTime) > cleanupInterval &&
           !isCleaningUp {
            isCleaningUp = true
            lastCleanupTime = Date()
            // Run cleanup within the actor to prevent concurrent cleanup races
            Task {
                await cleanExpiredEntries()
                let size = totalSize()
                estimatedCacheSize = size
                isCleaningUp = false
            }
        }
    }

    /// Uses PNG unless every pixel of an alpha-capable image is known to be opaque.
    private static func needsPNG(_ image: PlatformImage) -> Bool {
        guard let cg = image.cgImage else { return true }
        switch cg.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return false
        default: break
        }
        let width = cg.width, height = cg.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        return pixels.withUnsafeMutableBufferPointer { pixels in
            guard let context = CGContext(
                data: pixels.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return true }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            // A sample finds common transparent borders. JPEG requires proof for every pixel.
            if stride(from: 3, to: pixels.count, by: 4 * 256).contains(where: { pixels[$0] != 255 }) {
                return true
            }
            return stride(from: 3, to: pixels.count, by: 4).contains { pixels[$0] != 255 }
        }
    }

    /// Saves a capped image, preserving transparency.
    func save(_ image: PlatformImage, for urlString: String, compressionQuality: CGFloat = 0.8) {
        guard let data = Self.needsPNG(image) ? image.pngData() : image.jpegData(compressionQuality: compressionQuality) else { return }
        save(data, for: urlString)
    }

    /// Removes cached image for URL
    func remove(for urlString: String) {
        let fileURL = cacheFileURL(for: urlString)
        FileSystemErrorHandler.removeItem(at: fileURL, category: .general)
    }

    /// Clears all cached images
    func clearAll() {
        FileSystemErrorHandler.removeItem(at: cacheDirectory, category: .general)
        Self.createDirectoryIfNeeded(at: cacheDirectory)
    }

    /// Returns total cache size in bytes
    func totalSize() -> Int64 {
        var totalSize: Int64 = 0

        if let enumerator = fileManager.enumerator(at: cacheDirectory,
                                                   includingPropertiesForKeys: [.fileSizeKey],
                                                   options: [.skipsHiddenFiles]) {
            for case let fileURL as URL in enumerator {
                if let fileSize = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                    totalSize += Int64(fileSize)
                }
            }
        }

        return totalSize
    }

    // MARK: - Filenames

    private static let cacheFileExtension = ".cache"

    /// CANONICAL mapping from an image URL to its cache filename: the SHA-256
    /// digest of the whole URL, so distinct URLs never share a file and the
    /// name is the same across launches. The scheme it replaced was the URL's
    /// base64 cut to 64 characters, which is only its first 48 bytes: every
    /// image behind one CDN path (a newsletter's entire image set) collapsed
    /// onto a single file, and once the memory tier no longer held them the
    /// first picture fetched was served for all of them — two different
    /// newsletters showing the same hero card. `isCurrentCacheFilename`
    /// recognizes this scheme so the sweep can drop the legacy files.
    static func cacheFilename(for urlString: String) -> String {
        let digest = SHA256.hash(data: Data(urlString.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "\(hex)\(cacheFileExtension)"
    }

    /// True for a name `cacheFilename(for:)` can produce: 64 lowercase hex
    /// characters plus the cache extension. A legacy base64 name always carries
    /// an uppercase letter (every URL scheme encodes to one within its first
    /// characters), so none is mistaken for a current entry.
    static func isCurrentCacheFilename(_ filename: String) -> Bool {
        guard filename.hasSuffix(cacheFileExtension) else { return false }
        let stem = filename.dropLast(cacheFileExtension.count)
        return stem.count == 64 && stem.allSatisfy { $0.isASCII && $0.isHexDigit && !$0.isUppercase }
    }

    /// How old a file in the directory must be before the sweep removes it when it has no cache
    /// name at all. Such a file is what an atomic write (`save`'s, through
    /// `FileSystemErrorHandler.writeData`) writes before it renames it into place: beside its
    /// destination and named after it (`<digest>.cache.sb-622c9d1c-NTebMs`), and listed by the
    /// sweep's `skipsHiddenFiles` enumeration (measured on macOS 27.2 and in the iOS 27.0
    /// simulator's test host). A write takes milliseconds, so one an hour old is a write a
    /// killed process left behind.
    static let abandonedWriteMinimumAge: TimeInterval = 60 * 60

    /// Whether the sweep removes a file whose name `cacheFilename(for:)` cannot produce. A legacy
    /// base64-named entry (see `cacheFilename(for:)`), which ends in the cache extension as a
    /// current one does, is never read again, so it is reclaimed at once instead of after its
    /// 7-day age-out: it may hold the wrong picture for every URL that shared its prefix. Any
    /// other file is removed only once it is `abandonedWriteMinimumAge` old, and kept while its
    /// age cannot be read.
    ///
    /// Removing every such file at once can lose a write: the sweep reads the directory off the
    /// actor (`cleanExpiredEntries`), so it can run while `save` is between its write and its
    /// rename, and a removed temporary file fails the rename. That is the likeliest reading of
    /// main's CI run 46248872411 (2026-11-29), where `MailDerivedCacheCleanupTests` made the
    /// shared cache, whose first sweep `init` starts at once, and the image it then wrote never
    /// reached the disk ("Failed to write data"); the race itself was not seen.
    static func sweepRemovesFile(named filename: String, modifiedAt: Date?, now: Date) -> Bool {
        if filename.hasSuffix(cacheFileExtension) { return true }
        guard let modifiedAt else { return false }
        return now.timeIntervalSince(modifiedAt) >= abandonedWriteMinimumAge
    }

    // MARK: - Private Helpers

    private func cacheFileURL(for urlString: String) -> URL {
        cacheDirectory.appendingPathComponent(Self.cacheFilename(for: urlString))
    }

    private func cleanExpiredEntries() async {
        // Perform file system operations synchronously to avoid Swift 6 async iteration issues
        let cacheDir = cacheDirectory
        let maxAge = maxCacheAge
        let maxSize = maxCacheSize
        let fm = fileManager

        await Task.detached(priority: .utility) {
            Self.performCleanup(cacheDirectory: cacheDir, maxCacheAge: maxAge, maxCacheSize: maxSize, fileManager: fm)
        }.value
    }

    /// Synchronous cleanup helper - avoids async iteration issues with FileManager enumerator
    private static func performCleanup(cacheDirectory: URL, maxCacheAge: TimeInterval, maxCacheSize: Int64, fileManager: FileManager) {
        guard let enumerator = fileManager.enumerator(
            at: cacheDirectory,
            includingPropertiesForKeys: [.contentAccessDateKey, .contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var filesToDelete: [URL] = []
        var totalSize: Int64 = 0
        var fileInfos: [(url: URL, date: Date, size: Int64)] = []

        while let fileURL = enumerator.nextObject() as? URL {
            guard Self.isCurrentCacheFilename(fileURL.lastPathComponent) else {
                let modified = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey])
                if Self.sweepRemovesFile(
                    named: fileURL.lastPathComponent,
                    modifiedAt: modified?.contentModificationDate,
                    now: Date()
                ) {
                    filesToDelete.append(fileURL)
                }
                continue
            }

            guard let values = try? fileURL.resourceValues(forKeys: [.contentAccessDateKey, .contentModificationDateKey, .fileSizeKey]),
                  let fileSize = values.fileSize else {
                continue
            }

            // Use access date for LRU eviction, fall back to modification date
            let accessDate = values.contentAccessDate ?? values.contentModificationDate ?? .distantPast
            let age = Date().timeIntervalSince(accessDate)

            if age > maxCacheAge {
                filesToDelete.append(fileURL)
            } else {
                totalSize += Int64(fileSize)
                fileInfos.append((fileURL, accessDate, Int64(fileSize)))
            }
        }

        // Delete expired files
        for fileURL in filesToDelete {
            FileSystemErrorHandler.removeItem(at: fileURL, category: .general)
        }

        // If still over size limit, delete least-recently-accessed files
        if totalSize > maxCacheSize {
            let sortedFiles = fileInfos.sorted { $0.date < $1.date }
            var currentSize = totalSize

            for fileInfo in sortedFiles {
                if currentSize <= maxCacheSize {
                    break
                }
                FileSystemErrorHandler.removeItem(at: fileInfo.url, category: .general)
                currentSize -= fileInfo.size
            }
        }
    }
}
