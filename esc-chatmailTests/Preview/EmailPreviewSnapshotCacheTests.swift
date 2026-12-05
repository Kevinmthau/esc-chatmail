#if os(iOS)
import XCTest
import UIKit
@testable import esc_chatmail

final class EmailPreviewSnapshotCacheTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUp() {
        super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("EmailPreviewSnapshotCacheTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        tempDirectory = nil
        super.tearDown()
    }

    @MainActor
    func testRenderer_secondRender_reusesItsWebView() async throws {
        let pool = EmailPreviewSnapshotWebViewPool()
        let renderer = EmailPreviewSnapshotRenderer(pool: pool)
        func request(_ dark: Bool) -> EmailPreviewSnapshotRequest {
            EmailPreviewSnapshotRequest(html: "<html><body><div style='height:1000px'>Card</div></body></html>", cacheKey: UUID().uuidString, containerWidth: 280, isDarkMode: dark, senderEmail: nil, message: nil)
        }
        _ = try await renderer.render(request: request(false))
        let first = try XCTUnwrap(pool.idleWebViewForTesting)
        _ = try await renderer.render(request: request(true))
        XCTAssertTrue(first === pool.idleWebViewForTesting)
        XCTAssertEqual(pool.idleCountForTesting, 1)
    }

    @MainActor
    func testRenderSchedulerClose_pooledViews_areDropped() async throws {
        let pool = EmailPreviewSnapshotWebViewPool()
        let renderer = EmailPreviewSnapshotRenderer(scheduler: EmailPreviewSnapshotRenderScheduler(maxConcurrentRenders: 2), pool: pool)
        _ = try await renderer.render(request: EmailPreviewSnapshotRequest(html: "<html><body>Card</body></html>", cacheKey: UUID().uuidString, containerWidth: 280, isDarkMode: false, senderEmail: nil, message: nil))
        XCTAssertEqual(pool.idleCountForTesting, 1)
        await renderer.closeAccountWorkAndAwait()
        XCTAssertEqual(pool.idleCountForTesting, 0)
    }

    @MainActor
    func testRenderer_keptViewAfterDarkRender_matchesNewViewPixels() async throws {
        func request(_ dark: Bool) -> EmailPreviewSnapshotRequest {
            EmailPreviewSnapshotRequest(html: "<html><head><meta name='color-scheme' content='light dark'><style>html { color-scheme: light dark; } body { margin: 0; background: white; } @media (prefers-color-scheme: dark) { body { background: black; } }</style></head><body><div style='height:1000px'>Card</div></body></html>", cacheKey: UUID().uuidString, containerWidth: 280, isDarkMode: dark, senderEmail: nil, message: nil)
        }
        let pool = EmailPreviewSnapshotWebViewPool()
        let renderer = EmailPreviewSnapshotRenderer(scheduler: EmailPreviewSnapshotRenderScheduler(maxConcurrentRenders: 2), pool: pool)
        _ = try await renderer.render(request: request(true))
        XCTAssertEqual(pool.idleWebViewForTesting?.overrideUserInterfaceStyle, .dark)
        let reused = try await renderer.render(request: request(false))
        XCTAssertEqual(pool.idleWebViewForTesting?.overrideUserInterfaceStyle, .light)
        let fresh = try await EmailPreviewSnapshotRenderer(scheduler: EmailPreviewSnapshotRenderScheduler(maxConcurrentRenders: 2)).render(request: request(false))
        XCTAssertEqual(reused.image.pngData(), fresh.image.pngData())
    }

    @MainActor
    func testRenderer_reusedView_resolvesSameCIDForEachMessage() async throws {
        let rules = EmailWebContentNetworkRules.shared
        let permitted = await rules.waitUntilLoadingPermitted(timeoutNanoseconds: 10_000_000_000)
        XCTAssertTrue(permitted)
        let pool = EmailPreviewSnapshotWebViewPool()
        func image(_ color: UIColor) -> Data {
            UIGraphicsImageRenderer(size: CGSize(width: 5, height: 5)).pngData { context in
                color.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 5, height: 5))
            }
        }
        func session(_ data: Data) throws -> EmailPreviewSnapshotRenderSession {
            let handler = CIDSchemeHandler(message: nil, localResources: [.init(contentID: "logo@example.test", localURL: "synthetic", mimeType: "image/png")], loadData: { _ in data })
            return try EmailPreviewSnapshotRenderSession(request: EmailPreviewSnapshotRequest(html: "<html><body><img style='width:100px;height:100px' src='cid:logo@example.test'></body></html>", cacheKey: UUID().uuidString, containerWidth: 280, isDarkMode: false, senderEmail: nil, message: nil), networkRules: rules, pool: pool, cidHandlerOverride: handler)
        }
        let first = try session(image(.red))
        let red = try await first.render()
        let reused = try XCTUnwrap(pool.idleWebViewForTesting)
        let second = try session(image(.blue))
        let blue = try await second.render()
        XCTAssertTrue(reused === pool.idleWebViewForTesting)
        XCTAssertNotEqual(red.image.pngData(), blue.image.pngData())
        XCTAssertTrue(red.isComplete)
        XCTAssertTrue(blue.isComplete)
    }

    func testSnapshotAppearanceUsesExplicitRequestColorSchemeAndPreviewTheme() {
        XCTAssertEqual(EmailPreviewSnapshotAppearance.userInterfaceStyle(isDarkMode: false), .light)
        XCTAssertEqual(EmailPreviewSnapshotAppearance.userInterfaceStyle(isDarkMode: true), .dark)
        XCTAssertEqual(
            EmailPreviewSnapshotAppearance.theme(isDarkMode: false),
            HTMLDisplayWrapper.theme(isDarkMode: false, displayPurpose: .preview)
        )
        XCTAssertEqual(
            EmailPreviewSnapshotAppearance.theme(isDarkMode: true),
            HTMLDisplayWrapper.theme(isDarkMode: true, displayPurpose: .preview)
        )
        XCTAssertNotEqual(
            EmailPreviewSnapshotAppearance.theme(isDarkMode: true),
            HTMLDisplayWrapper.theme(isDarkMode: true, displayPurpose: .original)
        )
    }

    func testCacheKeyChangesWithPreviewSignatureWidthDarkModeContentAndRendererVersion() {
        let base = EmailPreviewSnapshotCacheKey.make(
            previewCacheKey: "message|source",
            renderedHTML: "<html><body>Preview</body></html>",
            containerWidth: 280,
            isDarkMode: false
        )
        let wider = EmailPreviewSnapshotCacheKey.make(
            previewCacheKey: "message|source",
            renderedHTML: "<html><body>Preview</body></html>",
            containerWidth: 320,
            isDarkMode: false
        )
        let dark = EmailPreviewSnapshotCacheKey.make(
            previewCacheKey: "message|source",
            renderedHTML: "<html><body>Preview</body></html>",
            containerWidth: 280,
            isDarkMode: true
        )
        let differentContent = EmailPreviewSnapshotCacheKey.make(
            previewCacheKey: "message|source",
            renderedHTML: "<html><body>Updated preview</body></html>",
            containerWidth: 280,
            isDarkMode: false
        )
        let differentPreviewSignature = EmailPreviewSnapshotCacheKey.make(
            previewCacheKey: "message|different-source",
            renderedHTML: "<html><body>Preview</body></html>",
            containerWidth: 280,
            isDarkMode: false
        )

        XCTAssertNotEqual(base, wider)
        XCTAssertNotEqual(base, dark)
        XCTAssertNotEqual(base, differentContent)
        XCTAssertNotEqual(base, differentPreviewSignature)
        XCTAssertTrue(base.contains("renderer:\(EmailPreviewSnapshotCacheKey.rendererVersion)"))
    }

    func testCacheKeyChangesWithRenderedHTML() {
        let pendingRemoteImageHTML = """
        <html><body><img src="https://cdn.example.com/image.webp"></body></html>
        """
        let warmedRemoteImageHTML = """
        <html><body><img src="cid:warmed-image@example.com"></body></html>
        """

        let pending = EmailPreviewSnapshotCacheKey.make(
            previewCacheKey: "message|source",
            renderedHTML: pendingRemoteImageHTML,
            containerWidth: 280,
            isDarkMode: false
        )
        let warmed = EmailPreviewSnapshotCacheKey.make(
            previewCacheKey: "message|source",
            renderedHTML: warmedRemoteImageHTML,
            containerWidth: 280,
            isDarkMode: false
        )

        XCTAssertNotEqual(pending, warmed)
    }

    func testStoreAndLoadSnapshotPersistsImageDataAndMetadata() async {
        let cache = EmailPreviewSnapshotCache(cacheDirectory: tempDirectory)
        let image = makeImage(color: .systemBlue)

        let stored = await cache.store(
            image: image,
            displayHeight: 188,
            pixelScale: 2,
            isComplete: true,
            for: "snapshot-key"
        )
        let loaded = await cache.load(for: "snapshot-key")

        XCTAssertNotNil(stored)
        XCTAssertNotNil(loaded)
        XCTAssertEqual(loaded?.displayHeight, 188)
        XCTAssertEqual(loaded?.pixelScale, 2)
        XCTAssertNotNil(loaded.flatMap { UIImage(data: $0.imageData) })
    }

    func testCacheRejectsStaleGenerationAfterCloseAndReopen() async throws {
        let cache = EmailPreviewSnapshotCache(cacheDirectory: tempDirectory)
        let capturedGeneration = await cache.captureAccountGeneration()
        let oldGeneration = try XCTUnwrap(capturedGeneration)

        _ = await cache.store(
            image: makeImage(color: .systemBlue),
            displayHeight: 188,
            pixelScale: 2,
            isComplete: true,
            for: "old-snapshot",
            expectedAccountGeneration: oldGeneration
        )

        try await cache.closeAccountWorkAndClear()
        try await cache.reopenAccountWork()

        let staleLoad = await cache.load(
            for: "old-snapshot",
            expectedAccountGeneration: oldGeneration
        )
        let staleStore = await cache.store(
            image: makeImage(color: .systemOrange),
            displayHeight: 220,
            pixelScale: 2,
            isComplete: true,
            for: "stale-write",
            expectedAccountGeneration: oldGeneration
        )
        XCTAssertNil(staleLoad)
        XCTAssertNil(staleStore)
        let staleWrite = await cache.load(for: "stale-write")
        XCTAssertNil(staleWrite)

        let capturedFreshGeneration = await cache.captureAccountGeneration()
        let freshGeneration = try XCTUnwrap(capturedFreshGeneration)
        let freshStore = await cache.store(
            image: makeImage(color: .systemGreen),
            displayHeight: 206,
            pixelScale: 2,
            isComplete: true,
            for: "fresh-write",
            expectedAccountGeneration: freshGeneration
        )
        XCTAssertNotNil(freshStore)
    }

    func testExpiredSnapshotIsNotLoaded() async {
        let cache = EmailPreviewSnapshotCache(
            cacheDirectory: tempDirectory,
            maxCacheAge: -1
        )

        _ = await cache.store(
            image: makeImage(color: .systemRed),
            displayHeight: 188,
            pixelScale: 2,
            isComplete: true,
            for: "expired-key"
        )

        let loaded = await cache.load(for: "expired-key")

        XCTAssertNil(loaded)
    }

    @MainActor
    func testLoadSnapshot_seededOverStoredSnapshotOfThatHeight_neverPublishes180() async {
        let cache = EmailPreviewSnapshotCache(cacheDirectory: tempDirectory)
        let html = "<html><body>Synthetic</body></html>"
        let key = EmailPreviewSnapshotCacheKey.make(
            previewCacheKey: "synthetic", renderedHTML: html, containerWidth: 280, isDarkMode: false
        )
        _ = await cache.store(image: makeImage(color: .systemGreen), displayHeight: 240,
                              pixelScale: 2, isComplete: true, for: key)
        let renderer = StubSnapshotRenderer { _ in throw StubSnapshotRenderer.Error.unexpectedRender }
        let model = EmailPreviewSnapshotViewModel(cache: cache, renderer: renderer, seedHeight: 240)
        var heights: [CGFloat] = []
        let subscription = model.$displayHeight.sink { heights.append($0) }
        await model.loadSnapshot(htmlContent: html, previewCacheKey: "synthetic", isDarkMode: false,
                                 senderEmail: nil, message: nil, messageId: "synthetic", containerWidth: 280)
        XCTAssertEqual(heights, [240, 240, 240])
        withExtendedLifetime(subscription) {}
    }

    @MainActor
    func testViewModelLoadsCachedSnapshotWithoutRendering() async {
        EmailPreviewSnapshotDiagnostics.resetForTesting()

        let cache = EmailPreviewSnapshotCache(cacheDirectory: tempDirectory)
        let html = "<html><body>Cached preview</body></html>"
        let cacheKey = EmailPreviewSnapshotCacheKey.make(
            previewCacheKey: "cached-message|source",
            renderedHTML: html,
            containerWidth: 280,
            isDarkMode: false
        )
        _ = await cache.store(
            image: makeImage(color: .systemGreen),
            displayHeight: 188,
            pixelScale: 2,
            isComplete: true,
            for: cacheKey
        )
        let renderer = StubSnapshotRenderer { _ in
            throw StubSnapshotRenderer.Error.unexpectedRender
        }
        let viewModel = EmailPreviewSnapshotViewModel(cache: cache, renderer: renderer)

        await viewModel.loadSnapshot(
            htmlContent: html,
            previewCacheKey: "cached-message|source",
            isDarkMode: false,
            senderEmail: nil,
            message: nil,
            messageId: "cached-message",
            containerWidth: 280
        )

        XCTAssertNotNil(viewModel.snapshotImage)
        XCTAssertEqual(viewModel.displayHeight, 188)
        XCTAssertEqual(viewModel.completedCacheKey, cacheKey)
        XCTAssertFalse(viewModel.didFail)
        XCTAssertTrue(renderer.requests.isEmpty)
        let counts = EmailPreviewSnapshotDiagnostics.countsForTesting()
        XCTAssertEqual(counts.cacheHits, 1)
        XCTAssertEqual(counts.miniEmailWebViewFallbacks, 0)
    }

    @MainActor
    func testViewModelRenderSuccessStoresCacheResult() async {
        EmailPreviewSnapshotDiagnostics.resetForTesting()

        let cache = EmailPreviewSnapshotCache(cacheDirectory: tempDirectory)
        let html = "<html><body>Rendered preview</body></html>"
        let renderer = StubSnapshotRenderer { request in
            EmailPreviewSnapshotResult(
                image: self.makeImage(color: .systemPurple),
                displayHeight: 212,
                pixelScale: 2,
                cacheKey: request.cacheKey,
                isComplete: true
            )
        }
        let viewModel = EmailPreviewSnapshotViewModel(cache: cache, renderer: renderer)
        let expectedCacheKey = EmailPreviewSnapshotCacheKey.make(
            previewCacheKey: "rendered-message|source",
            renderedHTML: html,
            containerWidth: 300,
            isDarkMode: true
        )

        await viewModel.loadSnapshot(
            htmlContent: html,
            previewCacheKey: "rendered-message|source",
            isDarkMode: true,
            senderEmail: "sender@example.com",
            message: nil,
            messageId: "rendered-message",
            containerWidth: 300
        )

        let cached = await cache.load(for: expectedCacheKey)
        XCTAssertNotNil(viewModel.snapshotImage)
        XCTAssertNotNil(cached)
        XCTAssertEqual(viewModel.displayHeight, 212)
        XCTAssertEqual(viewModel.completedCacheKey, expectedCacheKey)
        XCTAssertFalse(viewModel.didFail)
        XCTAssertEqual(renderer.requests.map(\.cacheKey), [expectedCacheKey])
        XCTAssertEqual(renderer.requests.map(\.isDarkMode), [true])
        let counts = EmailPreviewSnapshotDiagnostics.countsForTesting()
        XCTAssertEqual(counts.cacheMisses, 1)
        XCTAssertEqual(counts.renderSuccesses, 1)
        XCTAssertEqual(counts.miniEmailWebViewFallbacks, 0)
    }

    @MainActor
    func testViewModelRenderFailureFallsBackToMiniEmailWebViewState() async {
        EmailPreviewSnapshotDiagnostics.resetForTesting()

        let cache = EmailPreviewSnapshotCache(cacheDirectory: tempDirectory)
        let html = "<html><body>Broken preview</body></html>"
        let renderer = StubSnapshotRenderer { _ in
            throw EmailPreviewSnapshotRenderError.timeout
        }
        let viewModel = EmailPreviewSnapshotViewModel(cache: cache, renderer: renderer)

        await viewModel.loadSnapshot(
            htmlContent: html,
            previewCacheKey: "failed-message|source",
            isDarkMode: false,
            senderEmail: nil,
            message: nil,
            messageId: "failed-message",
            containerWidth: 280
        )

        XCTAssertNil(viewModel.snapshotImage)
        XCTAssertTrue(viewModel.didFail)
        XCTAssertNil(viewModel.completedCacheKey)
        let counts = EmailPreviewSnapshotDiagnostics.countsForTesting()
        XCTAssertEqual(counts.renderFailures, 1)
        XCTAssertEqual(counts.timeouts, 1)
        XCTAssertEqual(counts.miniEmailWebViewFallbacks, 1)
    }

    @MainActor
    func testViewModelCanLoadSameCacheKeyFromCacheAfterRenderFailure() async {
        EmailPreviewSnapshotDiagnostics.resetForTesting()

        let cache = EmailPreviewSnapshotCache(cacheDirectory: tempDirectory)
        let html = "<html><body>Eventually cached preview</body></html>"
        let renderer = StubSnapshotRenderer { _ in
            throw EmailPreviewSnapshotRenderError.timeout
        }
        let viewModel = EmailPreviewSnapshotViewModel(
            cache: cache,
            renderer: renderer,
            retryBackoff: 10,
            maximumAutomaticRetryAttempts: 0
        )
        let expectedCacheKey = EmailPreviewSnapshotCacheKey.make(
            previewCacheKey: "cached-after-failure|source",
            renderedHTML: html,
            containerWidth: 280,
            isDarkMode: false
        )

        await viewModel.loadSnapshot(
            htmlContent: html,
            previewCacheKey: "cached-after-failure|source",
            isDarkMode: false,
            senderEmail: nil,
            message: nil,
            messageId: "cached-after-failure",
            containerWidth: 280
        )
        XCTAssertTrue(viewModel.didFail)

        _ = await cache.store(
            image: makeImage(color: .systemGreen),
            displayHeight: 206,
            pixelScale: 2,
            isComplete: true,
            for: expectedCacheKey
        )

        await viewModel.loadSnapshot(
            htmlContent: html,
            previewCacheKey: "cached-after-failure|source",
            isDarkMode: false,
            senderEmail: nil,
            message: nil,
            messageId: "cached-after-failure",
            containerWidth: 280
        )

        XCTAssertNotNil(viewModel.snapshotImage)
        XCTAssertFalse(viewModel.didFail)
        XCTAssertEqual(viewModel.displayHeight, 206)
        XCTAssertEqual(viewModel.completedCacheKey, expectedCacheKey)
        XCTAssertEqual(renderer.requests.count, 1)
    }

    @MainActor
    func testViewModelSuccessfulRetryClearsFailureState() async throws {
        EmailPreviewSnapshotDiagnostics.resetForTesting()

        let cache = EmailPreviewSnapshotCache(cacheDirectory: tempDirectory)
        let html = "<html><body>Transient failure preview</body></html>"
        var renderAttempts = 0
        let renderer = StubSnapshotRenderer { request in
            renderAttempts += 1
            if renderAttempts == 1 {
                throw EmailPreviewSnapshotRenderError.timeout
            }
            return EmailPreviewSnapshotResult(
                image: self.makeImage(color: .systemBlue),
                displayHeight: 218,
                pixelScale: 2,
                cacheKey: request.cacheKey,
                isComplete: true
            )
        }
        let viewModel = EmailPreviewSnapshotViewModel(
            cache: cache,
            renderer: renderer,
            retryBackoff: 0.05,
            maximumAutomaticRetryAttempts: 0
        )
        let expectedCacheKey = EmailPreviewSnapshotCacheKey.make(
            previewCacheKey: "transient-message|source",
            renderedHTML: html,
            containerWidth: 280,
            isDarkMode: false
        )

        await viewModel.loadSnapshot(
            htmlContent: html,
            previewCacheKey: "transient-message|source",
            isDarkMode: false,
            senderEmail: nil,
            message: nil,
            messageId: "transient-message",
            containerWidth: 280
        )
        XCTAssertTrue(viewModel.didFail)

        await viewModel.loadSnapshot(
            htmlContent: html,
            previewCacheKey: "transient-message|source",
            isDarkMode: false,
            senderEmail: nil,
            message: nil,
            messageId: "transient-message",
            containerWidth: 280
        )
        XCTAssertEqual(renderer.requests.count, 1)

        try await Task.sleep(nanoseconds: 80_000_000)
        await viewModel.loadSnapshot(
            htmlContent: html,
            previewCacheKey: "transient-message|source",
            isDarkMode: false,
            senderEmail: nil,
            message: nil,
            messageId: "transient-message",
            containerWidth: 280
        )

        XCTAssertNotNil(viewModel.snapshotImage)
        XCTAssertFalse(viewModel.didFail)
        XCTAssertEqual(viewModel.displayHeight, 218)
        XCTAssertEqual(viewModel.completedCacheKey, expectedCacheKey)
        XCTAssertEqual(renderer.requests.count, 2)
    }

    @MainActor
    func testViewModelPermanentFailuresDoNotImmediatelyRetrySameCacheKey() async throws {
        EmailPreviewSnapshotDiagnostics.resetForTesting()

        let cache = EmailPreviewSnapshotCache(cacheDirectory: tempDirectory)
        let html = "<html><body>Permanent failure preview</body></html>"
        let renderer = StubSnapshotRenderer { _ in
            throw EmailPreviewSnapshotRenderError.timeout
        }
        let viewModel = EmailPreviewSnapshotViewModel(
            cache: cache,
            renderer: renderer,
            retryBackoff: 0.05,
            maximumAutomaticRetryAttempts: 0
        )

        await viewModel.loadSnapshot(
            htmlContent: html,
            previewCacheKey: "permanent-message|source",
            isDarkMode: false,
            senderEmail: nil,
            message: nil,
            messageId: "permanent-message",
            containerWidth: 280
        )
        XCTAssertTrue(viewModel.didFail)
        XCTAssertEqual(renderer.requests.count, 1)

        await viewModel.loadSnapshot(
            htmlContent: html,
            previewCacheKey: "permanent-message|source",
            isDarkMode: false,
            senderEmail: nil,
            message: nil,
            messageId: "permanent-message",
            containerWidth: 280
        )
        XCTAssertEqual(renderer.requests.count, 1)

        try await Task.sleep(nanoseconds: 80_000_000)
        await viewModel.loadSnapshot(
            htmlContent: html,
            previewCacheKey: "permanent-message|source",
            isDarkMode: false,
            senderEmail: nil,
            message: nil,
            messageId: "permanent-message",
            containerWidth: 280
        )
        XCTAssertEqual(renderer.requests.count, 2)

        await viewModel.loadSnapshot(
            htmlContent: html,
            previewCacheKey: "permanent-message|source",
            isDarkMode: false,
            senderEmail: nil,
            message: nil,
            messageId: "permanent-message",
            containerWidth: 280
        )
        XCTAssertEqual(renderer.requests.count, 2)
        XCTAssertTrue(viewModel.didFail)
        XCTAssertNil(viewModel.completedCacheKey)
    }

    @MainActor
    func testViewModelRetryForFailedCacheKeySurvivesDifferentCacheKeySuccess() async throws {
        EmailPreviewSnapshotDiagnostics.resetForTesting()

        let cache = EmailPreviewSnapshotCache(cacheDirectory: tempDirectory)
        let failedHTML = "<html><body>Failed preview</body></html>"
        let successfulHTML = "<html><body>Successful preview</body></html>"
        var failedRenderAttempts = 0
        let renderer = StubSnapshotRenderer { request in
            if request.html == failedHTML {
                failedRenderAttempts += 1
                if failedRenderAttempts == 1 {
                    throw EmailPreviewSnapshotRenderError.timeout
                }
            }

            return EmailPreviewSnapshotResult(
                image: self.makeImage(color: request.html == failedHTML ? .systemBlue : .systemGreen),
                displayHeight: request.html == failedHTML ? 218 : 206,
                pixelScale: 2,
                cacheKey: request.cacheKey,
                isComplete: true
            )
        }
        let viewModel = EmailPreviewSnapshotViewModel(
            cache: cache,
            renderer: renderer,
            retryBackoff: 0.05,
            maximumAutomaticRetryAttempts: 1
        )
        let failedCacheKey = EmailPreviewSnapshotCacheKey.make(
            previewCacheKey: "retry-message|failed-source",
            renderedHTML: failedHTML,
            containerWidth: 280,
            isDarkMode: false
        )
        let successfulCacheKey = EmailPreviewSnapshotCacheKey.make(
            previewCacheKey: "retry-message|successful-source",
            renderedHTML: successfulHTML,
            containerWidth: 280,
            isDarkMode: false
        )

        await viewModel.loadSnapshot(
            htmlContent: failedHTML,
            previewCacheKey: "retry-message|failed-source",
            isDarkMode: false,
            senderEmail: nil,
            message: nil,
            messageId: "retry-message",
            containerWidth: 280
        )
        XCTAssertTrue(viewModel.didFail)
        XCTAssertEqual(failedRenderAttempts, 1)
        XCTAssertEqual(viewModel.retryGeneration, 0)

        await viewModel.loadSnapshot(
            htmlContent: successfulHTML,
            previewCacheKey: "retry-message|successful-source",
            isDarkMode: false,
            senderEmail: nil,
            message: nil,
            messageId: "retry-message",
            containerWidth: 280
        )
        XCTAssertFalse(viewModel.didFail)
        XCTAssertEqual(viewModel.completedCacheKey, successfulCacheKey)

        await viewModel.loadSnapshot(
            htmlContent: failedHTML,
            previewCacheKey: "retry-message|failed-source",
            isDarkMode: false,
            senderEmail: nil,
            message: nil,
            messageId: "retry-message",
            containerWidth: 280
        )
        XCTAssertTrue(viewModel.didFail)
        XCTAssertEqual(failedRenderAttempts, 1)
        XCTAssertEqual(viewModel.retryGeneration, 0)

        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(viewModel.retryGeneration, 1)

        await viewModel.loadSnapshot(
            htmlContent: failedHTML,
            previewCacheKey: "retry-message|failed-source",
            isDarkMode: false,
            senderEmail: nil,
            message: nil,
            messageId: "retry-message",
            containerWidth: 280
        )

        XCTAssertNotNil(viewModel.snapshotImage)
        XCTAssertFalse(viewModel.didFail)
        XCTAssertEqual(viewModel.displayHeight, 218)
        XCTAssertEqual(viewModel.completedCacheKey, failedCacheKey)
        XCTAssertEqual(failedRenderAttempts, 2)
    }

    @MainActor
    func testViewModelCancellationDoesNotUpdateStaleState() async throws {
        EmailPreviewSnapshotDiagnostics.resetForTesting()

        let cache = EmailPreviewSnapshotCache(cacheDirectory: tempDirectory)
        let html = "<html><body>Cancelled preview</body></html>"
        let renderer = DelayedSnapshotRenderer()
        let viewModel = EmailPreviewSnapshotViewModel(cache: cache, renderer: renderer)

        let task = Task { @MainActor in
            await viewModel.loadSnapshot(
                htmlContent: html,
                previewCacheKey: "cancelled-message|source",
                isDarkMode: false,
                senderEmail: nil,
                message: nil,
                messageId: "cancelled-message",
                containerWidth: 280
            )
        }

        await waitUntil { renderer.isAwaitingResult }
        let request = try XCTUnwrap(renderer.requests.first)
        task.cancel()
        renderer.succeed(
            with: EmailPreviewSnapshotResult(
                image: makeImage(color: .systemOrange),
                displayHeight: 220,
                pixelScale: 2,
                cacheKey: request.cacheKey,
                isComplete: true
            )
        )
        await task.value

        XCTAssertNil(viewModel.snapshotImage)
        XCTAssertNil(viewModel.completedCacheKey)
        XCTAssertFalse(viewModel.didFail)
        let staleCachedSnapshot = await cache.load(for: request.cacheKey)
        XCTAssertNil(staleCachedSnapshot)
        let counts = EmailPreviewSnapshotDiagnostics.countsForTesting()
        XCTAssertEqual(counts.renderSuccesses, 0)
        XCTAssertEqual(counts.renderFailures, 0)

    }

    @MainActor
    func testViewModelDoesNotPublishOrStoreRenderCompletedAfterCacheReopen() async throws {
        EmailPreviewSnapshotDiagnostics.resetForTesting()

        let cache = EmailPreviewSnapshotCache(cacheDirectory: tempDirectory)
        let html = "<html><body>Old account preview</body></html>"
        let renderer = DelayedSnapshotRenderer()
        let viewModel = EmailPreviewSnapshotViewModel(cache: cache, renderer: renderer)

        let task = Task { @MainActor in
            await viewModel.loadSnapshot(
                htmlContent: html,
                previewCacheKey: "shared-message|old-source|mode:html-preview",
                isDarkMode: false,
                senderEmail: nil,
                message: nil,
                messageId: "shared-message",
                containerWidth: 280
            )
        }

        await waitUntil { renderer.isAwaitingResult }
        let request = try XCTUnwrap(renderer.requests.first)

        try await cache.closeAccountWorkAndClear()
        try await cache.reopenAccountWork()
        renderer.succeed(
            with: EmailPreviewSnapshotResult(
                image: makeImage(color: .systemOrange),
                displayHeight: 220,
                pixelScale: 2,
                cacheKey: request.cacheKey,
                isComplete: true
            )
        )
        await task.value

        XCTAssertNil(viewModel.snapshotImage)
        XCTAssertNil(viewModel.completedCacheKey)
        XCTAssertFalse(viewModel.didFail)
        let staleCachedSnapshot = await cache.load(for: request.cacheKey)
        XCTAssertNil(staleCachedSnapshot)
        let counts = EmailPreviewSnapshotDiagnostics.countsForTesting()
        XCTAssertEqual(counts.renderSuccesses, 0)
        XCTAssertEqual(counts.renderFailures, 0)

        await viewModel.loadSnapshot(
            htmlContent: html,
            previewCacheKey: "shared-message|old-source|mode:html-preview",
            isDarkMode: false,
            senderEmail: nil,
            message: nil,
            messageId: "shared-message",
            containerWidth: 280
        )
        XCTAssertEqual(renderer.requests.count, 1)
        XCTAssertFalse(viewModel.didFail)
    }

    @MainActor
    func testViewModelKeepsNewerSnapshotWhenOlderRenderCompletesLast() async throws {
        EmailPreviewSnapshotDiagnostics.resetForTesting()

        let cache = EmailPreviewSnapshotCache(cacheDirectory: tempDirectory)
        let firstHTML = "<html><body>First delayed preview</body></html>"
        let secondHTML = "<html><body>Second current preview</body></html>"
        let renderer = KeyedDelayedSnapshotRenderer()
        let viewModel = EmailPreviewSnapshotViewModel(cache: cache, renderer: renderer)

        let firstTask = Task { @MainActor in
            await viewModel.loadSnapshot(
                htmlContent: firstHTML,
                previewCacheKey: "stale-message|first-source",
                isDarkMode: false,
                senderEmail: nil,
                message: nil,
                messageId: "stale-message",
                containerWidth: 280
            )
        }
        await waitUntil { renderer.pendingRequest(html: firstHTML) != nil }
        let resolvedFirstCacheKey = try XCTUnwrap(renderer.pendingRequest(html: firstHTML)?.cacheKey)

        let secondTask = Task { @MainActor in
            await viewModel.loadSnapshot(
                htmlContent: secondHTML,
                previewCacheKey: "stale-message|second-source",
                isDarkMode: false,
                senderEmail: nil,
                message: nil,
                messageId: "stale-message",
                containerWidth: 280
            )
        }
        await waitUntil { renderer.pendingRequest(html: secondHTML) != nil }
        let resolvedSecondCacheKey = try XCTUnwrap(renderer.pendingRequest(html: secondHTML)?.cacheKey)
        renderer.succeed(
            cacheKey: resolvedSecondCacheKey,
            image: makeImage(color: .systemGreen),
            displayHeight: 224
        )
        await secondTask.value

        XCTAssertEqual(viewModel.completedCacheKey, resolvedSecondCacheKey)
        XCTAssertEqual(viewModel.displayHeight, 224)
        let currentPixel = try XCTUnwrap(
            rgbaPixel(in: try XCTUnwrap(viewModel.snapshotImage), at: CGPoint(x: 10, y: 10))
        )
        XCTAssertGreaterThan(currentPixel.green, currentPixel.red)

        renderer.succeed(
            cacheKey: resolvedFirstCacheKey,
            image: makeImage(color: .systemOrange),
            displayHeight: 180
        )
        await firstTask.value

        XCTAssertEqual(viewModel.completedCacheKey, resolvedSecondCacheKey)
        XCTAssertEqual(viewModel.displayHeight, 224)
        let finalPixel = try XCTUnwrap(
            rgbaPixel(in: try XCTUnwrap(viewModel.snapshotImage), at: CGPoint(x: 10, y: 10))
        )
        XCTAssertGreaterThan(finalPixel.green, finalPixel.red)
        let staleCachedSnapshot = await cache.load(for: resolvedFirstCacheKey)
        let currentCachedSnapshot = await cache.load(for: resolvedSecondCacheKey)
        XCTAssertNil(staleCachedSnapshot)
        XCTAssertNotNil(currentCachedSnapshot)
    }

    @MainActor
    func testSnapshotRenderSchedulerRespectsMaxConcurrency() async throws {
        let scheduler = EmailPreviewSnapshotRenderScheduler(maxConcurrentRenders: 2)
        var continuations: [String: CheckedContinuation<EmailPreviewSnapshotResult, Error>] = [:]
        var activeCount = 0
        var maxActiveCount = 0
        var startedKeys: [String] = []

        func scheduledTask(cacheKey: String) -> Task<EmailPreviewSnapshotResult, Error> {
            Task { @MainActor in
                try await scheduler.render(request: makeSnapshotRequest(cacheKey: cacheKey)) {
                    activeCount += 1
                    maxActiveCount = max(maxActiveCount, activeCount)
                    startedKeys.append(cacheKey)
                    defer { activeCount -= 1 }

                    return try await withCheckedThrowingContinuation { continuation in
                        continuations[cacheKey] = continuation
                    }
                }
            }
        }

        let firstTask = scheduledTask(cacheKey: "scheduler-first")
        let secondTask = scheduledTask(cacheKey: "scheduler-second")
        let thirdTask = scheduledTask(cacheKey: "scheduler-third")

        await waitUntil {
            continuations["scheduler-first"] != nil && continuations["scheduler-second"] != nil
        }
        XCTAssertEqual(startedKeys, ["scheduler-first", "scheduler-second"])
        XCTAssertEqual(maxActiveCount, 2)

        continuations["scheduler-first"]?.resume(
            returning: makeSnapshotResult(cacheKey: "scheduler-first", color: .systemRed)
        )
        await waitUntil { continuations["scheduler-third"] != nil }
        XCTAssertEqual(startedKeys, ["scheduler-first", "scheduler-second", "scheduler-third"])
        XCTAssertEqual(maxActiveCount, 2)

        continuations["scheduler-second"]?.resume(
            returning: makeSnapshotResult(cacheKey: "scheduler-second", color: .systemBlue)
        )
        continuations["scheduler-third"]?.resume(
            returning: makeSnapshotResult(cacheKey: "scheduler-third", color: .systemGreen)
        )

        _ = try await firstTask.value
        _ = try await secondTask.value
        _ = try await thirdTask.value
        XCTAssertEqual(maxActiveCount, 2)
    }

    @MainActor
    func testSnapshotRenderSchedulerCoalescesSameCacheKeyRequests() async throws {
        let scheduler = EmailPreviewSnapshotRenderScheduler(maxConcurrentRenders: 1)
        var continuation: CheckedContinuation<EmailPreviewSnapshotResult, Error>?
        var startCount = 0
        let request = makeSnapshotRequest(cacheKey: "coalesced-snapshot")

        func scheduledTask() -> Task<EmailPreviewSnapshotResult, Error> {
            Task { @MainActor in
                try await scheduler.render(request: request) {
                    startCount += 1
                    return try await withCheckedThrowingContinuation { renderContinuation in
                        continuation = renderContinuation
                    }
                }
            }
        }

        let firstTask = scheduledTask()
        let secondTask = scheduledTask()

        await waitUntil { continuation != nil }
        await Task.yield()
        XCTAssertEqual(startCount, 1)

        continuation?.resume(
            returning: makeSnapshotResult(cacheKey: request.cacheKey, color: .systemPurple)
        )

        let firstResult = try await firstTask.value
        let secondResult = try await secondTask.value
        XCTAssertEqual(firstResult.cacheKey, request.cacheKey)
        XCTAssertEqual(secondResult.cacheKey, request.cacheKey)
        XCTAssertEqual(startCount, 1)
    }

    @MainActor
    func testSnapshotRenderSchedulerCancelsQueuedRenderBeforeOperationStarts() async throws {
        let scheduler = EmailPreviewSnapshotRenderScheduler(maxConcurrentRenders: 1)
        var firstContinuation: CheckedContinuation<EmailPreviewSnapshotResult, Error>?
        var startedKeys: [String] = []

        let firstTask = Task { @MainActor in
            try await scheduler.render(request: makeSnapshotRequest(cacheKey: "queued-first")) {
                startedKeys.append("queued-first")
                return try await withCheckedThrowingContinuation { continuation in
                    firstContinuation = continuation
                }
            }
        }
        await waitUntil { firstContinuation != nil }

        let queuedTask = Task { @MainActor in
            try await scheduler.render(request: makeSnapshotRequest(cacheKey: "queued-cancelled")) {
                startedKeys.append("queued-cancelled")
                return self.makeSnapshotResult(cacheKey: "queued-cancelled", color: .systemOrange)
            }
        }
        await Task.yield()
        queuedTask.cancel()

        do {
            _ = try await queuedTask.value
            XCTFail("Expected queued snapshot render to throw CancellationError")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        XCTAssertEqual(startedKeys, ["queued-first"])
        firstContinuation?.resume(
            returning: makeSnapshotResult(cacheKey: "queued-first", color: .systemBlue)
        )
        _ = try await firstTask.value
        XCTAssertEqual(startedKeys, ["queued-first"])
    }

    @MainActor
    func testSnapshotRenderSchedulerCloseDrainsOldOperationBeforeReopen() async throws {
        let scheduler = EmailPreviewSnapshotRenderScheduler(maxConcurrentRenders: 1)
        let oldGeneration = try XCTUnwrap(scheduler.captureAccountGeneration())
        var operationContinuation: CheckedContinuation<Void, Never>?
        var closeFinished = false

        let renderTask = Task { @MainActor in
            try await scheduler.render(
                request: makeSnapshotRequest(cacheKey: "old-account-render"),
                expectedAccountGeneration: oldGeneration
            ) {
                await withCheckedContinuation { continuation in
                    operationContinuation = continuation
                }
                return self.makeSnapshotResult(
                    cacheKey: "old-account-render",
                    color: .systemOrange
                )
            }
        }
        await waitUntil { operationContinuation != nil }

        let closeTask = Task { @MainActor in
            await scheduler.closeAccountWorkAndAwait()
            closeFinished = true
        }
        await Task.yield()

        XCTAssertFalse(closeFinished)
        XCTAssertNil(scheduler.captureAccountGeneration())
        scheduler.reopenAccountWork()
        XCTAssertNil(scheduler.captureAccountGeneration())

        operationContinuation?.resume()
        operationContinuation = nil
        await closeTask.value

        do {
            _ = try await renderTask.value
            XCTFail("Expected old-account render to throw CancellationError")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        scheduler.reopenAccountWork()
        let freshGeneration = try XCTUnwrap(scheduler.captureAccountGeneration())
        XCTAssertFalse(scheduler.isAccountGenerationCurrent(oldGeneration))
        let freshResult = try await scheduler.render(
            request: makeSnapshotRequest(cacheKey: "fresh-account-render"),
            expectedAccountGeneration: freshGeneration
        ) {
            self.makeSnapshotResult(
                cacheKey: "fresh-account-render",
                color: .systemGreen
            )
        }
        XCTAssertEqual(freshResult.cacheKey, "fresh-account-render")
    }

    @MainActor
    func testRendererCancellationStopsSnapshotRender() async {
        let request = EmailPreviewSnapshotRequest(
            html: "<html><body><div style=\"height: 200px\">Preview</div></body></html>",
            cacheKey: "cancelled-render",
            containerWidth: 280,
            isDarkMode: false,
            senderEmail: nil,
            message: nil
        )

        let task = Task { @MainActor in
            try await EmailPreviewSnapshotRenderer.shared.render(request: request)
        }

        await Task.yield()
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected cancelled snapshot render to throw CancellationError")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    @MainActor
    func testRendererKeepsShortPreviewAtDefaultHeight() async throws {
        let request = EmailPreviewSnapshotRequest(
            html: """
            <html>
            <head>
                <style>
                    html, body { margin: 0; padding: 0; min-height: 1px; }
                    .preview { height: 24px; width: 120px; }
                </style>
            </head>
            <body><div class="preview">Short preview</div></body>
            </html>
            """,
            cacheKey: "short-preview",
            containerWidth: 280,
            isDarkMode: false,
            senderEmail: nil,
            message: nil
        )

        let result = try await renderRetryingWebKitStartupTimeouts(request)

        XCTAssertEqual(result.displayHeight, HTMLPreviewSizing.defaultPreviewHeight)
        XCTAssertLessThan(result.displayHeight, HTMLPreviewSizing.maximumPreviewHeight)
    }

    @MainActor
    func testRendererPaintsLowerRegionForTallPreview() async throws {
        let request = EmailPreviewSnapshotRequest(
            html: """
            <div style="height: 420px; background: #ffffff;"></div>
            <div style="height: 180px; background: #d92727;"></div>
            """,
            cacheKey: "tall-preview",
            containerWidth: 280,
            isDarkMode: false,
            senderEmail: nil,
            message: nil
        )

        let result = try await renderRetryingWebKitStartupTimeouts(request)

        XCTAssertGreaterThan(result.displayHeight, HTMLPreviewSizing.defaultPreviewHeight)
        XCTAssertLessThanOrEqual(result.displayHeight, HTMLPreviewSizing.maximumPreviewHeight)

        let bottomPixel = try XCTUnwrap(
            rgbaPixel(
                in: result.image,
                at: CGPoint(x: result.image.size.width / 2, y: result.displayHeight - 24)
            )
        )
        XCTAssertGreaterThan(bottomPixel.red, 0.6)
        XCTAssertLessThan(bottomPixel.green, 0.35)
        XCTAssertLessThan(bottomPixel.blue, 0.35)
        XCTAssertGreaterThan(bottomPixel.alpha, 0.9)
    }

    /// Bounds an event wait by a wall-clock deadline. These waits gate on a
    /// `Task { @MainActor }` reaching a parked continuation through several
    /// actor hops and a disk read; the old 1s `fulfillment` budget lost
    /// testViewModelCancellationDoesNotUpdateStaleState on PR #239's CI run,
    /// where the whole test process stalled after the WebKit renderer tests —
    /// the next test, which has no waits at all, took 1.35s instead of ~0.01s.
    /// The deadline is a liveness guard, not a latency assertion: green runs
    /// exit at the first satisfied poll. The condition is checked before the
    /// deadline on every pass, so a main-thread stall longer than the timeout
    /// cannot fail a condition that came true during the stall.
    @MainActor
    private func waitUntil(
        timeout: TimeInterval = 10.0,
        pollIntervalNanoseconds: UInt64 = 10_000_000,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @escaping @MainActor () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for condition", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
    }

    private func makeImage(color: UIColor) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20))
        return renderer.image { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
        }
    }

    private func makeSnapshotRequest(cacheKey: String) -> EmailPreviewSnapshotRequest {
        EmailPreviewSnapshotRequest(
            html: "<html><body>\(cacheKey)</body></html>",
            cacheKey: cacheKey,
            containerWidth: 280,
            isDarkMode: false,
            senderEmail: nil,
            message: nil
        )
    }

    private func makeSnapshotResult(
        cacheKey: String,
        color: UIColor,
        displayHeight: CGFloat = HTMLPreviewSizing.defaultPreviewHeight
    ) -> EmailPreviewSnapshotResult {
        EmailPreviewSnapshotResult(
            image: makeImage(color: color),
            displayHeight: displayHeight,
            pixelScale: 2,
            cacheKey: cacheKey,
            isComplete: true
        )
    }

    private func rgbaPixel(
        in image: UIImage,
        at point: CGPoint
    ) -> (red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat)? {
        guard point.x >= 0,
              point.y >= 0,
              point.x < image.size.width,
              point.y < image.size.height else {
            return nil
        }

        var pixel = [UInt8](repeating: 0, count: 4)
        guard let context = CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else {
            return nil
        }

        context.clear(CGRect(x: 0, y: 0, width: 1, height: 1))
        UIGraphicsPushContext(context)
        image.draw(at: CGPoint(x: -point.x, y: -point.y))
        UIGraphicsPopContext()

        return (
            red: CGFloat(pixel[0]) / 255,
            green: CGFloat(pixel[1]) / 255,
            blue: CGFloat(pixel[2]) / 255,
            alpha: CGFloat(pixel[3]) / 255
        )
    }
}

@MainActor
private final class StubSnapshotRenderer: EmailPreviewSnapshotRendering {
    enum Error: Swift.Error {
        case unexpectedRender
    }

    private let handler: @MainActor (EmailPreviewSnapshotRequest) async throws -> EmailPreviewSnapshotResult
    private(set) var requests: [EmailPreviewSnapshotRequest] = []

    init(handler: @escaping @MainActor (EmailPreviewSnapshotRequest) async throws -> EmailPreviewSnapshotResult) {
        self.handler = handler
    }

    func render(request: EmailPreviewSnapshotRequest) async throws -> EmailPreviewSnapshotResult {
        requests.append(request)
        return try await handler(request)
    }
}

@MainActor
private final class DelayedSnapshotRenderer: EmailPreviewSnapshotRendering {
    private(set) var requests: [EmailPreviewSnapshotRequest] = []
    private var continuation: CheckedContinuation<EmailPreviewSnapshotResult, Error>?
    private var didStartRender = false

    /// True once the render is parked, so `succeed(with:)` is guaranteed to
    /// deliver rather than resume nothing.
    var isAwaitingResult: Bool {
        continuation != nil
    }

    func render(request: EmailPreviewSnapshotRequest) async throws -> EmailPreviewSnapshotResult {
        requests.append(request)
        guard !didStartRender else {
            throw StubSnapshotRenderer.Error.unexpectedRender
        }
        didStartRender = true
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
        }
    }

    func succeed(with result: EmailPreviewSnapshotResult) {
        continuation?.resume(returning: result)
        continuation = nil
    }
}

@MainActor
private final class KeyedDelayedSnapshotRenderer: EmailPreviewSnapshotRendering {
    private(set) var requests: [EmailPreviewSnapshotRequest] = []
    private var continuations: [String: CheckedContinuation<EmailPreviewSnapshotResult, Error>] = [:]

    /// The parked request for `html`, or nil until its continuation is stored
    /// (and again once `succeed(cacheKey:...)` has delivered it).
    func pendingRequest(html: String) -> EmailPreviewSnapshotRequest? {
        requests.first { $0.html == html && continuations[$0.cacheKey] != nil }
    }

    func render(request: EmailPreviewSnapshotRequest) async throws -> EmailPreviewSnapshotResult {
        requests.append(request)
        return try await withCheckedThrowingContinuation { continuation in
            continuations[request.cacheKey] = continuation
        }
    }

    func succeed(
        cacheKey: String,
        image: UIImage,
        displayHeight: CGFloat
    ) {
        continuations[cacheKey]?.resume(
            returning: EmailPreviewSnapshotResult(
                image: image,
                displayHeight: displayHeight,
                pixelScale: image.scale,
                cacheKey: cacheKey,
                isComplete: true
            )
        )
        continuations[cacheKey] = nil
    }
}
#endif
