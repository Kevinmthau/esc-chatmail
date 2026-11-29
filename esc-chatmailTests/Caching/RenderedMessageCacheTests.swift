#if os(iOS)
import UIKit
import XCTest
@testable import esc_chatmail

final class RenderedMessageCacheTests: XCTestCase {
    func testConcurrentRequestsCoalesceWork() async throws {
        let cache = RenderedMessageCache()
        let counter = Counter()

        async let first = cache.canonicalPlainText(
            messageId: "message-1",
            sourceSignature: "source-1"
        ) {
            await counter.increment()
            try? await Task.sleep(nanoseconds: 50_000_000)
            return "canonical text"
        }

        async let second = cache.canonicalPlainText(
            messageId: "message-1",
            sourceSignature: "source-1"
        ) {
            await counter.increment()
            try? await Task.sleep(nanoseconds: 50_000_000)
            return "canonical text"
        }

        let results = await (first, second)

        XCTAssertEqual(results.0, "canonical text")
        XCTAssertEqual(results.1, "canonical text")
        let producedCount = await counter.value()
        XCTAssertEqual(producedCount, 1)

        let statistics = await cache.getStatistics()
        XCTAssertEqual(statistics.duplicateWorkAvoided, 1)
    }

    func testDifferentSourceSignaturesCanCoexist() async throws {
        let cache = RenderedMessageCache()

        _ = await cache.canonicalPlainText(
            messageId: "message-1",
            sourceSignature: "source-1"
        ) {
            "old text"
        }

        _ = await cache.canonicalPlainText(
            messageId: "message-1",
            sourceSignature: "source-2"
        ) {
            "new text"
        }

        let staleArtifacts = await cache.artifacts(messageId: "message-1", sourceSignature: "source-1")
        let currentArtifacts = await cache.artifacts(messageId: "message-1", sourceSignature: "source-2")

        XCTAssertEqual(staleArtifacts?.canonicalPlainText, "old text")
        XCTAssertEqual(currentArtifacts?.canonicalPlainText, "new text")
    }

    func testBaseSourceLookupDoesNotPruneFallbackSourceArtifact() async throws {
        let cache = RenderedMessageCache()
        let variantKey = RenderedMessageVariantKey("chat-bubble-preview")
        let baseSourceSignature = "html:123|456"
        let fallbackSourceSignature = "html:123|456|fallback-body:sha256:body"

        await cache.storeChatBubbleText(
            RenderedMessageChatBubbleText(plainText: "fallback", hasRichContent: false),
            messageId: "message-1",
            sourceSignature: fallbackSourceSignature,
            variantKey: variantKey
        )

        let baseResult = await cache.cachedChatBubbleText(
            messageId: "message-1",
            sourceSignature: baseSourceSignature,
            variantKey: variantKey
        )
        let fallbackResult = await cache.cachedChatBubbleText(
            messageId: "message-1",
            sourceSignature: fallbackSourceSignature,
            variantKey: variantKey
        )

        XCTAssertNil(baseResult)
        XCTAssertEqual(fallbackResult?.plainText, "fallback")
    }

    func testInvalidationCancelsInFlightWorkAndDoesNotStoreResult() async throws {
        let cache = RenderedMessageCache()
        let gate = AsyncGate()

        async let result = cache.canonicalPlainText(
            messageId: "message-1",
            sourceSignature: "source-1"
        ) {
            await gate.markStarted()
            await gate.waitForRelease()
            return "stale text"
        }

        await gate.waitForStart()
        await cache.invalidate(messageId: "message-1")
        await gate.release()

        let produced = await result
        let artifacts = await cache.artifacts(messageId: "message-1", sourceSignature: "source-1")

        XCTAssertNil(produced)
        XCTAssertNil(artifacts)
    }

    func testInvalidationPreventsWrappedOriginalHTMLFromReusingStaleInFlightWork() async throws {
        let cache = RenderedMessageCache()
        let gate = AsyncGate()
        let freshProducer = Counter()
        let variantKey = RenderedMessageVariantKey("original")

        async let staleResult = cache.cacheAwareWrappedOriginalHTML(
            messageId: "message-1",
            sourceSignature: "source-1",
            variantKey: variantKey
        ) {
            await gate.markStarted()
            await gate.waitForRelease()
            return PreparedOriginalHTML(html: "<html>stale</html>", shouldCache: false)
        }

        await gate.waitForStart()
        await cache.invalidate(messageId: "message-1")

        let freshResult = await cache.cacheAwareWrappedOriginalHTML(
            messageId: "message-1",
            sourceSignature: "source-1",
            variantKey: variantKey
        ) {
            await freshProducer.increment()
            return PreparedOriginalHTML(html: "<html>fresh</html>", shouldCache: true)
        }

        await gate.release()
        let stale = await staleResult
        let artifacts = await cache.artifacts(messageId: "message-1", sourceSignature: "source-1")
        let freshProducerCount = await freshProducer.value()

        XCTAssertNil(stale)
        XCTAssertEqual(freshResult, "<html>fresh</html>")
        XCTAssertEqual(freshProducerCount, 1)
        XCTAssertEqual(artifacts?.wrappedOriginalHTMLByVariant[variantKey], "<html>fresh</html>")
    }

    func testWrappedOriginalHTMLRejectsStaleAccountGenerationAfterReopen() async throws {
        let cache = RenderedMessageCache()
        let capturedOldGeneration = await cache.captureAccountGeneration()
        let oldGeneration = try XCTUnwrap(capturedOldGeneration)
        let producer = Counter()
        let variantKey = RenderedMessageVariantKey("original-account-boundary")

        await cache.closeAccountWorkAndClear()
        await cache.reopenAccountWork()

        let staleResult = await cache.cacheAwareWrappedOriginalHTML(
            messageId: "shared-message",
            sourceSignature: "old-account-source",
            variantKey: variantKey,
            expectedAccountGeneration: oldGeneration
        ) {
            await producer.increment()
            return PreparedOriginalHTML(html: "<html>old account</html>", shouldCache: true)
        }

        let producerCount = await producer.value()
        let staleArtifacts = await cache.artifacts(
            messageId: "shared-message",
            sourceSignature: "old-account-source"
        )

        XCTAssertNil(staleResult)
        XCTAssertEqual(producerCount, 0)
        XCTAssertNil(staleArtifacts)
    }

    func testClearCancelsInFlightWorkAndDoesNotStoreResult() async throws {
        let cache = RenderedMessageCache()
        let gate = AsyncGate()

        async let result = cache.canonicalPlainText(
            messageId: "message-1",
            sourceSignature: "source-1"
        ) {
            await gate.markStarted()
            await gate.waitForRelease()
            return "stale text"
        }

        await gate.waitForStart()
        await cache.clear()
        await gate.release()

        let produced = await result
        let artifacts = await cache.artifacts(messageId: "message-1", sourceSignature: "source-1")

        XCTAssertNil(produced)
        XCTAssertNil(artifacts)
    }

    func testPartialArtifactPopulationWorks() async throws {
        let cache = RenderedMessageCache()
        let analysis = MessageBubbleHTMLAnalysis.placeholder(hasHTMLSource: true)

        _ = await cache.canonicalPlainText(
            messageId: "message-1",
            sourceSignature: "source-1"
        ) {
            "plain text"
        }

        _ = await cache.htmlAnalysis(
            messageId: "message-1",
            sourceSignature: "source-1",
            variantKey: "analysis-v1"
        ) {
            analysis
        }

        let artifactsCandidate = await cache.artifacts(messageId: "message-1", sourceSignature: "source-1")
        let artifacts = try XCTUnwrap(artifactsCandidate)

        XCTAssertEqual(artifacts.canonicalPlainText, "plain text")
        XCTAssertEqual(artifacts.htmlAnalysisByVariant["analysis-v1"], analysis)
        XCTAssertTrue(artifacts.chatBubbleTextByVariant.isEmpty)
    }

    func testMemoryPressureClearsEntries() async throws {
        let cache = RenderedMessageCache()

        _ = await cache.canonicalPlainText(
            messageId: "message-1",
            sourceSignature: "source-1"
        ) {
            "plain text"
        }

        await cache.handleMemoryWarning()

        let artifacts = await cache.artifacts(messageId: "message-1", sourceSignature: "source-1")
        let statistics = await cache.getStatistics()

        XCTAssertNil(artifacts)
        XCTAssertEqual(statistics.currentEntryCount, 0)
        XCTAssertEqual(statistics.invalidations, 1)
    }

    /// `enforceLimits()` reads a running size total that `storeValue`
    /// maintains (subtract the replaced entry, add the new one) and `remove`
    /// maintains (subtract). Either sign wrong evicts here: counting the
    /// replaced A twice puts A' + B over the limit before C arrives, and not
    /// subtracting the evicted B keeps the total over the limit so A' goes
    /// too.
    ///
    /// Revert-check: the `totalEstimatedSizeBytes` bookkeeping in
    /// `RenderedMessageCache.storeValue` / `remove`.
    func testStoreValue_replacingEntryUnderMemoryLimit_evictsByRunningTotal() async throws {
        // An entry's size is its payload's UTF-8 count plus a fixed overhead
        // of under 200 bytes; the limit leaves ~750 bytes of slack for it.
        let payload = String(repeating: "x", count: 4_000)
        let cache = RenderedMessageCache(countLimit: 100, memoryLimitBytes: 13_000)
        let variantKey = RenderedMessageVariantKey("running-total")

        _ = await cache.canonicalPlainText(messageId: "message-a", sourceSignature: "source") { payload }
        _ = await cache.canonicalPlainText(messageId: "message-b", sourceSignature: "source") { payload }
        // Replace A's entry with a larger one: A' (~8k) + B (~4k) fits, while
        // A + A' + B (~16k) would not.
        await cache.storeChatBubbleText(
            RenderedMessageChatBubbleText(plainText: payload, hasRichContent: false),
            messageId: "message-a",
            sourceSignature: "source",
            variantKey: variantKey
        )

        var statistics = await cache.getStatistics()
        XCTAssertEqual(statistics.currentEntryCount, 2)
        XCTAssertEqual(statistics.invalidations, 0)

        // C (~4k) takes the total to ~16k: the least recently used entry, B,
        // is evicted, after which A' + C (~12k) fits without evicting A'.
        _ = await cache.canonicalPlainText(messageId: "message-c", sourceSignature: "source") { payload }

        statistics = await cache.getStatistics()
        XCTAssertEqual(statistics.currentEntryCount, 2)
        XCTAssertEqual(statistics.invalidations, 1)
        let aArtifacts = await cache.artifacts(messageId: "message-a", sourceSignature: "source")
        let bArtifacts = await cache.artifacts(messageId: "message-b", sourceSignature: "source")
        let cArtifacts = await cache.artifacts(messageId: "message-c", sourceSignature: "source")
        XCTAssertEqual(aArtifacts?.canonicalPlainText, payload)
        XCTAssertEqual(aArtifacts?.chatBubbleTextByVariant[variantKey]?.plainText, payload)
        XCTAssertNil(bArtifacts)
        XCTAssertEqual(cArtifacts?.canonicalPlainText, payload)
    }

    func testPreviewAndOriginalHTMLVariantsDoNotCollide() async throws {
        let cache = RenderedMessageCache()
        let variantKey = RenderedMessageVariantKey("shared-variant")

        let preview = await cache.wrappedPreviewHTML(
            messageId: "message-1",
            sourceSignature: "source-1",
            variantKey: variantKey
        ) {
            HTMLPreviewPayload(html: "<p>Preview</p>", previewCacheKey: "preview-key")
        }

        let original = await cache.wrappedOriginalHTML(
            messageId: "message-1",
            sourceSignature: "source-1",
            variantKey: variantKey
        ) {
            "<html><body>Original</body></html>"
        }

        let artifactsCandidate = await cache.artifacts(messageId: "message-1", sourceSignature: "source-1")
        let artifacts = try XCTUnwrap(artifactsCandidate)

        XCTAssertEqual(preview?.html, "<p>Preview</p>")
        XCTAssertEqual(original, "<html><body>Original</body></html>")
        XCTAssertEqual(artifacts.wrappedPreviewHTMLByVariant[variantKey]?.html, "<p>Preview</p>")
        XCTAssertEqual(artifacts.wrappedOriginalHTMLByVariant[variantKey], "<html><body>Original</body></html>")
    }

    func testSnapshotDiskCacheWorksIndependentlyOfRenderedMetadata() async throws {
        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RenderedMessageCacheSnapshot-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let renderedCache = RenderedMessageCache()
        let snapshotCache = EmailPreviewSnapshotCache(cacheDirectory: tempDirectory)
        let image = try XCTUnwrap(Self.image())
        let snapshotKey = "snapshot-cache-key"

        let storedCandidate = await snapshotCache.store(
            image: image,
            displayHeight: 144,
            pixelScale: 2,
            isComplete: true,
            for: snapshotKey
        )
        let stored = try XCTUnwrap(storedCandidate)

        await renderedCache.recordSnapshotMetadata(
            RenderedMessageSnapshotMetadata(
                snapshotCacheKey: snapshotKey,
                displayHeight: Double(stored.displayHeight),
                pixelScale: Double(stored.pixelScale),
                createdAt: stored.createdAt
            ),
            messageId: "message-1",
            sourceSignature: "source-1",
            variantKey: "snapshot"
        )

        await renderedCache.handleMemoryWarning()

        let diskEntry = await snapshotCache.load(for: snapshotKey)
        let metadata = await renderedCache.snapshotMetadata(
            messageId: "message-1",
            sourceSignature: "source-1",
            variantKey: "snapshot"
        )

        XCTAssertNotNil(diskEntry)
        XCTAssertNil(metadata)
    }

    func testLatestSnapshotMetadataReturnsMostRecentAcrossSourceSignatures() async throws {
        let renderedCache = RenderedMessageCache()

        await renderedCache.recordSnapshotMetadata(
            RenderedMessageSnapshotMetadata(
                snapshotCacheKey: "snapshot-old",
                displayHeight: 100,
                pixelScale: 2,
                createdAt: Date(timeIntervalSince1970: 1_000)
            ),
            messageId: "message-1",
            sourceSignature: "source-old",
            variantKey: "snapshot:old"
        )
        await renderedCache.recordSnapshotMetadata(
            RenderedMessageSnapshotMetadata(
                snapshotCacheKey: "snapshot-new",
                displayHeight: 120,
                pixelScale: 2,
                createdAt: Date(timeIntervalSince1970: 2_000)
            ),
            messageId: "message-1",
            sourceSignature: "source-new",
            variantKey: "snapshot:new"
        )

        let latest = await renderedCache.latestSnapshotMetadata(messageId: "message-1")
        XCTAssertEqual(latest?.snapshotCacheKey, "snapshot-new")

        let missing = await renderedCache.latestSnapshotMetadata(messageId: "unknown-message")
        XCTAssertNil(missing)
    }

    /// The reader's placeholder candidates: the newest record's source only, newest first, one
    /// per snapshot key.
    ///
    /// Revert-check: dropping the source restriction from
    /// `RenderedMessageCache.snapshotMetadataNewestFirst` (taking every source's records) fails
    /// this.
    func testSnapshotMetadataNewestFirst_isTheNewestSourcesVariants_newestFirst() async {
        let renderedCache = RenderedMessageCache()
        func record(_ key: String, source: String, variant: String, at seconds: TimeInterval) async {
            await renderedCache.recordSnapshotMetadata(
                RenderedMessageSnapshotMetadata(
                    snapshotCacheKey: key,
                    displayHeight: 100,
                    pixelScale: 2,
                    createdAt: Date(timeIntervalSince1970: seconds)
                ),
                messageId: "message-1",
                sourceSignature: source,
                variantKey: RenderedMessageVariantKey(variant)
            )
        }
        await record("old-source", source: "source-old", variant: "snapshot:light", at: 3_000)
        await record("current-light", source: "source-current", variant: "snapshot:light", at: 1_000)
        await record("current-dark", source: "source-current", variant: "snapshot:dark", at: 4_000)

        let candidates = await renderedCache.snapshotMetadataNewestFirst(messageId: "message-1")

        XCTAssertEqual(candidates.map(\.snapshotCacheKey), ["current-dark", "current-light"])
        let latest = await renderedCache.latestSnapshotMetadata(messageId: "message-1")
        XCTAssertEqual(latest?.snapshotCacheKey, "current-dark")
        let none = await renderedCache.snapshotMetadataNewestFirst(messageId: "unknown-message")
        XCTAssertTrue(none.isEmpty)
    }

    private static func image() -> UIImage? {
        UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
    }
}

private actor Counter {
    private var count = 0

    func increment() {
        count += 1
    }

    func value() -> Int {
        count
    }
}

private actor AsyncGate {
    private var started = false
    private var released = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func markStarted() {
        started = true
        let waiters = startWaiters
        startWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    func waitForStart() async {
        if started {
            return
        }

        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    func waitForRelease() async {
        if released {
            return
        }

        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }
}
#endif
