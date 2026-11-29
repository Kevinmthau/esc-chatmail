import CryptoKit
import Foundation
#if canImport(UIKit)
import UIKit
#endif

struct EmailPreviewSnapshotCacheEntry: Equatable, Sendable {
    let imageData: Data
    let displayHeight: CGFloat
    let pixelScale: CGFloat
    let createdAt: Date
}

struct EmailPreviewSnapshotCacheAccountGeneration: Equatable, Sendable {
    fileprivate let value: UInt64
}

enum EmailPreviewSnapshotCacheKey {
    static let rendererVersion = CacheVersioning.previewSnapshotRendererVersion

    static func make(
        previewCacheKey: String,
        renderedHTML: String,
        containerWidth: CGFloat,
        isDarkMode: Bool
    ) -> String {
        make(
            previewCacheKey: previewCacheKey,
            renderedHTMLFingerprint: contentFingerprint(for: renderedHTML),
            containerWidth: containerWidth,
            isDarkMode: isDarkMode
        )
    }

    /// With the HTML's `contentFingerprint` already computed (`HTMLPreviewDerivedValues`): the same
    /// key, byte for byte.
    static func make(
        previewCacheKey: String,
        renderedHTMLFingerprint: String,
        containerWidth: CGFloat,
        isDarkMode: Bool
    ) -> String {
        let roundedWidth = max(1, Int(containerWidth.rounded()))
        return [
            previewCacheKey,
            "html:\(renderedHTMLFingerprint)",
            "width:\(roundedWidth)",
            "dark:\(isDarkMode)",
            "renderer:\(rendererVersion)"
        ].joined(separator: "|")
    }

    static func filenameComponent(for cacheKey: String) -> String {
        SHA256.hash(data: Data(cacheKey.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// The full SHA-256 hex of the HTML, as the key embeds it. Counted when it runs on the main
    /// thread, for the test that pins a card's key computing none there.
    static func contentFingerprint(for html: String) -> String {
        countMainThreadComputationForTesting()
        return SHA256.hash(data: Data(html.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private static let mainThreadComputationLock = NSLock()
    private static var mainThreadComputations = 0

    static var mainThreadComputationCountForTesting: Int {
        mainThreadComputationLock.withLock { mainThreadComputations }
    }

    private static func countMainThreadComputationForTesting() {
        guard Thread.isMainThread else { return }
        mainThreadComputationLock.withLock { mainThreadComputations += 1 }
    }
}

actor EmailPreviewSnapshotCache: PeriodicCleanupHandler {
    static let shared = EmailPreviewSnapshotCache(startsPeriodicCleanup: true)

    /// CANONICAL caches-subdirectory name — account-boundary inspection
    /// (AccountScopedMailboxFileInspector) references this; never duplicate
    /// the literal.
    static let directoryName = "EmailPreviewSnapshots"

    private struct Metadata: Codable {
        let displayHeight: Double
        let pixelScale: Double
        let createdAt: TimeInterval
        let imageByteCount: Int
    }

    private let cacheDirectory: URL
    private let maxCacheAge: TimeInterval
    private let maxCacheSize: Int64
    private let fileManager: FileManager
    /// Snapshots taken with an image missing (`EmailPreviewSnapshotResult.isComplete` false), kept
    /// in memory only and for `incompleteEntryLifetime`, never on disk: on disk such a card showed
    /// its gaps for the seven days of `maxCacheAge`, across launches (architecture review 2026-11,
    /// `web-content-rendering#3`). After the lifetime the next mount renders the card again, and
    /// a complete render goes to disk. The lifetime bounds how often a card whose images are dead
    /// for good (a 404 tracker that is not tiny) is rendered again. It is least recently used and
    /// bounded by its images' bytes (`maxIncompleteBytes`, about a hundred cards), not by a count:
    /// a chat of more incomplete cards than a count allowed rendered every card again at each
    /// remount, each showing its spinner, where a disk hit had been instant. Account state like the
    /// files: `closeAccountWorkAndClear` empties it.
    private var incompleteEntries: [String: IncompleteEntry] = [:]
    private var incompleteBytes = 0
    private var incompleteUseCounter: UInt64 = 0
    private let incompleteEntryLifetime: TimeInterval
    private let maxIncompleteBytes: Int
    /// The cache's one clock: the memory tier's lifetime, a stored snapshot's age and the
    /// cleanup's, so that a test that moves it moves all three.
    private let now: @Sendable () -> Date

    private struct IncompleteEntry {
        let entry: EmailPreviewSnapshotCacheEntry
        let storedAt: Date
        /// When it was last stored or served, on `incompleteUseCounter`, for the LRU order.
        var lastUse: UInt64
    }
    private let cleanupTask = PeriodicCleanupTask()
    private var isCleaningUp = false
    private var activeCleanupID: UUID?
    private var activeCleanupTask: Task<Void, Never>?
    private var acceptsAccountWork = true
    private var accountGeneration: UInt64 = 0

    init(
        cacheDirectory: URL? = nil,
        maxCacheAge: TimeInterval = 7 * 24 * 60 * 60,
        maxCacheSize: Int64 = 50 * 1024 * 1024,
        fileManager: FileManager = .default,
        startsPeriodicCleanup: Bool = false,
        incompleteEntryLifetime: TimeInterval = 10 * 60,
        maxIncompleteBytes: Int = 16 * 1024 * 1024,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.fileManager = fileManager
        self.maxCacheAge = maxCacheAge
        self.maxCacheSize = maxCacheSize
        self.incompleteEntryLifetime = incompleteEntryLifetime
        self.maxIncompleteBytes = max(1, maxIncompleteBytes)
        self.now = now

        if let cacheDirectory {
            self.cacheDirectory = cacheDirectory
        } else {
            let cachesRoot = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? fileManager.temporaryDirectory
            self.cacheDirectory = cachesRoot.appendingPathComponent(Self.directoryName, isDirectory: true)
        }

        Self.createDirectoryIfNeeded(at: self.cacheDirectory, fileManager: fileManager)

        if startsPeriodicCleanup {
            Task { self.cleanupTask.start(handler: self, interval: .hours(1), runImmediately: true) }
        }
    }

    func load(
        for cacheKey: String,
        expectedAccountGeneration: EmailPreviewSnapshotCacheAccountGeneration? = nil
    ) -> EmailPreviewSnapshotCacheEntry? {
        guard accepts(expectedAccountGeneration) else { return nil }
        if var incomplete = incompleteEntries[cacheKey] {
            if now().timeIntervalSince(incomplete.storedAt) <= incompleteEntryLifetime {
                incompleteUseCounter &+= 1
                incomplete.lastUse = incompleteUseCounter
                incompleteEntries[cacheKey] = incomplete
                return incomplete.entry
            }
            removeIncomplete(for: cacheKey)
        }
        let paths = paths(for: cacheKey)
        guard fileManager.fileExists(atPath: paths.image.path),
              fileManager.fileExists(atPath: paths.metadata.path),
              let metadataData = FileSystemErrorHandler.loadData(from: paths.metadata, category: .general),
              let imageData = FileSystemErrorHandler.loadData(from: paths.image, category: .general),
              let metadata = try? JSONDecoder().decode(Metadata.self, from: metadataData) else {
            removeFiles(for: cacheKey)
            return nil
        }

        let createdAt = Date(timeIntervalSince1970: metadata.createdAt)
        guard now().timeIntervalSince(createdAt) <= maxCacheAge else {
            removeFiles(for: cacheKey)
            return nil
        }

        touch(paths.image)
        touch(paths.metadata)

        return EmailPreviewSnapshotCacheEntry(
            imageData: imageData,
            displayHeight: CGFloat(metadata.displayHeight),
            pixelScale: CGFloat(metadata.pixelScale),
            createdAt: createdAt
        )
    }

    /// Keeps a rendered snapshot: on disk when `isComplete`, else in memory only, for
    /// `incompleteEntryLifetime`.
    @discardableResult
    func store(
        image: PlatformImage,
        displayHeight: CGFloat,
        pixelScale: CGFloat,
        isComplete: Bool,
        for cacheKey: String,
        expectedAccountGeneration: EmailPreviewSnapshotCacheAccountGeneration? = nil
    ) -> EmailPreviewSnapshotCacheEntry? {
        guard accepts(expectedAccountGeneration) else { return nil }
        guard let imageData = image.jpegData(compressionQuality: 0.82) ?? image.pngData() else {
            return nil
        }

        let now = self.now()
        guard isComplete else {
            let entry = EmailPreviewSnapshotCacheEntry(
                imageData: imageData,
                displayHeight: HTMLPreviewSizing.clampedHeight(displayHeight),
                pixelScale: pixelScale,
                createdAt: now
            )
            storeIncomplete(entry, for: cacheKey, at: now)
            return entry
        }
        removeIncomplete(for: cacheKey)
        let metadata = Metadata(
            displayHeight: Double(HTMLPreviewSizing.clampedHeight(displayHeight)),
            pixelScale: Double(pixelScale),
            createdAt: now.timeIntervalSince1970,
            imageByteCount: imageData.count
        )

        guard let metadataData = try? JSONEncoder().encode(metadata) else {
            return nil
        }

        Self.createDirectoryIfNeeded(at: cacheDirectory, fileManager: fileManager)
        let paths = paths(for: cacheKey)
        let wroteImage = FileSystemErrorHandler.writeData(imageData, to: paths.image, category: .general)
        let wroteMetadata = FileSystemErrorHandler.writeData(metadataData, to: paths.metadata, category: .general)
        guard wroteImage, wroteMetadata else {
            removeFiles(for: cacheKey)
            return nil
        }

        return EmailPreviewSnapshotCacheEntry(
            imageData: imageData,
            displayHeight: CGFloat(metadata.displayHeight),
            pixelScale: CGFloat(metadata.pixelScale),
            createdAt: now
        )
    }

    func remove(for cacheKey: String) {
        removeIncomplete(for: cacheKey)
        removeFiles(for: cacheKey)
    }

    func clearAll() {
        removeAllIncomplete()
        FileSystemErrorHandler.removeItem(at: cacheDirectory, category: .general)
        Self.createDirectoryIfNeeded(at: cacheDirectory, fileManager: fileManager)
    }

    func captureAccountGeneration() -> EmailPreviewSnapshotCacheAccountGeneration? {
        guard acceptsAccountWork else { return nil }
        return EmailPreviewSnapshotCacheAccountGeneration(value: accountGeneration)
    }

    func isAccountGenerationCurrent(
        _ generation: EmailPreviewSnapshotCacheAccountGeneration
    ) -> Bool {
        accepts(generation)
    }

    func closeAccountWorkAndClear() async throws {
        acceptsAccountWork = false
        accountGeneration &+= 1
        removeAllIncomplete()
        let cleanupID = activeCleanupID
        let cleanupTask = activeCleanupTask
        await cleanupTask?.value
        if activeCleanupID == cleanupID {
            activeCleanupID = nil
            activeCleanupTask = nil
            isCleaningUp = false
        }
        if fileManager.fileExists(atPath: cacheDirectory.path) {
            try fileManager.removeItem(at: cacheDirectory)
        }
    }

    func reopenAccountWork() throws {
        try fileManager.createDirectory(
            at: cacheDirectory,
            withIntermediateDirectories: true
        )
        accountGeneration &+= 1
        acceptsAccountWork = true
    }

    func performCleanup() async {
        guard acceptsAccountWork, !isCleaningUp else { return }
        isCleaningUp = true
        let cacheDirectory = self.cacheDirectory
        let maxCacheAge = self.maxCacheAge
        let maxCacheSize = self.maxCacheSize
        let fileManager = self.fileManager
        let cleanupNow = now()
        let cleanupID = UUID()
        let task = Task.detached(priority: .utility) {
            Self.performCleanup(
                cacheDirectory: cacheDirectory,
                maxCacheAge: maxCacheAge,
                maxCacheSize: maxCacheSize,
                fileManager: fileManager,
                now: cleanupNow
            )
        }
        activeCleanupID = cleanupID
        activeCleanupTask = task
        await task.value
        if activeCleanupID == cleanupID {
            activeCleanupID = nil
            activeCleanupTask = nil
            isCleaningUp = false
        }
    }

    /// Keeps at most `maxIncompleteBytes` of images, dropping the least recently used first. A
    /// single image larger than the bound is kept alone.
    private func storeIncomplete(_ entry: EmailPreviewSnapshotCacheEntry, for cacheKey: String, at date: Date) {
        removeIncomplete(for: cacheKey)
        incompleteUseCounter &+= 1
        incompleteEntries[cacheKey] = IncompleteEntry(entry: entry, storedAt: date, lastUse: incompleteUseCounter)
        incompleteBytes += entry.imageData.count
        while incompleteBytes > maxIncompleteBytes, incompleteEntries.count > 1,
              let leastRecent = incompleteEntries.min(by: { $0.value.lastUse < $1.value.lastUse })?.key {
            removeIncomplete(for: leastRecent)
        }
    }

    private func removeIncomplete(for cacheKey: String) {
        guard let removed = incompleteEntries.removeValue(forKey: cacheKey) else { return }
        incompleteBytes -= removed.entry.imageData.count
    }

    private func removeAllIncomplete() {
        incompleteEntries.removeAll()
        incompleteBytes = 0
    }

    var incompleteEntryCountForTesting: Int {
        incompleteEntries.count
    }

    private func accepts(
        _ expectedGeneration: EmailPreviewSnapshotCacheAccountGeneration?
    ) -> Bool {
        guard acceptsAccountWork else { return false }
        return expectedGeneration.map { $0.value == accountGeneration } ?? true
    }

    private func paths(for cacheKey: String) -> (image: URL, metadata: URL) {
        let component = EmailPreviewSnapshotCacheKey.filenameComponent(for: cacheKey)
        return (
            cacheDirectory.appendingPathComponent("\(component).jpg"),
            cacheDirectory.appendingPathComponent("\(component).json")
        )
    }

    private func removeFiles(for cacheKey: String) {
        let paths = paths(for: cacheKey)
        FileSystemErrorHandler.removeItem(at: paths.image, category: .general)
        FileSystemErrorHandler.removeItem(at: paths.metadata, category: .general)
    }

    private func touch(_ url: URL) {
        try? fileManager.setAttributes([.modificationDate: now()], ofItemAtPath: url.path)
    }

    private static func createDirectoryIfNeeded(at directory: URL, fileManager: FileManager) {
        guard !fileManager.fileExists(atPath: directory.path) else {
            return
        }
        FileSystemErrorHandler.createDirectory(at: directory, category: .general)
    }

    private static func performCleanup(
        cacheDirectory: URL,
        maxCacheAge: TimeInterval,
        maxCacheSize: Int64,
        fileManager: FileManager,
        now: Date
    ) {
        guard let enumerator = fileManager.enumerator(
            at: cacheDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        var liveFiles: [(url: URL, date: Date, size: Int64)] = []
        var totalSize: Int64 = 0

        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                  let fileSize = values.fileSize else {
                continue
            }

            let modifiedAt = values.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(modifiedAt) > maxCacheAge {
                FileSystemErrorHandler.removeItem(at: fileURL, category: .general)
                continue
            }

            let size = Int64(fileSize)
            totalSize += size
            liveFiles.append((fileURL, modifiedAt, size))
        }

        guard totalSize > maxCacheSize else {
            return
        }

        for file in liveFiles.sorted(by: { $0.date < $1.date }) {
            guard totalSize > maxCacheSize else {
                break
            }

            FileSystemErrorHandler.removeItem(at: file.url, category: .general)
            totalSize -= file.size
        }
    }
}
