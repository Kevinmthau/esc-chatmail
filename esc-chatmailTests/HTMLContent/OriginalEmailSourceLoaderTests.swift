import XCTest
#if os(iOS)
import UIKit
#endif
@testable import esc_chatmail

final class OriginalEmailSourceLoaderTests: XCTestCase {
    private var contentHandler: HTMLContentHandler!
    private var recoveryService: MutableRecoveryService!
    private var loader: OriginalEmailSourceLoader!

    override func setUp() {
        super.setUp()
        contentHandler = HTMLContentHandler()
        recoveryService = MutableRecoveryService(contentHandler: contentHandler)
        loader = makeLoader()
    }

    override func tearDown() {
        loader = nil
        recoveryService = nil
        contentHandler = nil
        super.tearDown()
    }

    func testLoadOriginalEmailSource_returnsStoredHTMLForPlainFirstMultipartFixture() async throws {
        let messageId = "original-plain-first-\(UUID().uuidString)"
        defer { contentHandler.deleteHTML(for: messageId) }

        let plainURLDump = """
        https://tracking.example.com/a
        https://tracking.example.com/b
        Reserve your table
        """
        let html = newsletterHTML(title: "Reserve your table")
        _ = contentHandler.saveHTML(html, for: messageId)

        let loadedSource = await loader.loadOriginalEmailSource(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: plainURLDump,
            senderEmail: "reservations@example.com",
            subject: "Reserve your table",
            timeout: 5.0
        )
        let source = try XCTUnwrap(loadedSource)

        XCTAssertEqual(source.presentation, .html)
        XCTAssertEqual(source.sourceKind, .html)
        XCTAssertNil(source.plainText)
        XCTAssertTrue(source.html?.contains("Reserve your table") == true)
        XCTAssertFalse(source.html?.contains("https://tracking.example.com/a") == true)
    }

    func testLoadOriginalEmailSource_returnsStoredHTMLForHTMLFirstMultipartFixture() async throws {
        let messageId = "original-html-first-\(UUID().uuidString)"
        defer { contentHandler.deleteHTML(for: messageId) }

        let plainURLDump = """
        https://tracking.example.com/a
        https://tracking.example.com/b
        View offer
        """
        let html = newsletterHTML(title: "View offer")
        _ = contentHandler.saveHTML(html, for: messageId)

        let loadedSource = await loader.loadOriginalEmailSource(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: plainURLDump,
            senderEmail: "reservations@example.com",
            subject: "View offer",
            timeout: 5.0
        )
        let source = try XCTUnwrap(loadedSource)

        XCTAssertEqual(source.presentation, .html)
        XCTAssertEqual(source.sourceKind, .html)
        XCTAssertNil(source.plainText)
        XCTAssertTrue(source.html?.contains("View offer") == true)
        XCTAssertFalse(source.html?.contains("https://tracking.example.com/a") == true)
    }

    func testLoadOriginalEmailSource_fullNewsletterModelContainsOriginalHTMLMarkers() async throws {
        let messageId = "original-markers-\(UUID().uuidString)"
        defer { contentHandler.deleteHTML(for: messageId) }

        _ = contentHandler.saveHTML(newsletterHTML(title: "Book a suite"), for: messageId)

        let loadedSource = await loader.loadOriginalEmailSource(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: "https://tracking.example.com/a\nBook a suite",
            senderEmail: "reservations@example.com",
            subject: "Book a suite",
            timeout: 5.0
        )
        let source = try XCTUnwrap(loadedSource)
        let html = try XCTUnwrap(source.html)

        XCTAssertTrue(html.contains("<!DOCTYPE"))
        XCTAssertTrue(html.lowercased().contains("<html"))
        XCTAssertTrue(html.lowercased().contains("<table"))
        XCTAssertTrue(html.lowercased().contains("<img"))
        XCTAssertTrue(html.contains("href=\"https://example.com/cta\""))
    }

    func testLoadOriginalEmailSource_repeatedLoadReusesRenderedOriginalVariant() async throws {
        let messageId = "original-repeated-load-\(UUID().uuidString)"
        let renderedCache = RenderedMessageCache()
        let loader = makeLoader(renderedMessageCache: renderedCache)
        defer { contentHandler.deleteHTML(for: messageId) }

        _ = contentHandler.saveHTML(newsletterHTML(title: "Stable original"), for: messageId)

        let firstSource = await loader.loadOriginalEmailSourceToCompletion(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: "Stable original",
            senderEmail: "newsletter@example.com",
            subject: "Stable original"
        )
        let secondSource = await loader.loadOriginalEmailSourceToCompletion(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: "Stable original",
            senderEmail: "newsletter@example.com",
            subject: "Stable original"
        )

        let first = try XCTUnwrap(firstSource)
        let second = try XCTUnwrap(secondSource)
        let cachedArtifacts = await renderedCache.artifacts(
            messageId: messageId,
            sourceSignature: first.sourceSignature
        )
        let artifacts = try XCTUnwrap(cachedArtifacts)

        XCTAssertEqual(first.sourceSignature, second.sourceSignature)
        XCTAssertEqual(first.html, second.html)
        XCTAssertEqual(artifacts.wrappedOriginalHTMLByVariant.count, 1)
    }

    func testLoadOriginalEmailSource_sourceSignatureChangeReloadsRenderedHTML() async throws {
        let messageId = "original-source-change-\(UUID().uuidString)"
        let renderedCache = RenderedMessageCache()
        let loader = makeLoader(renderedMessageCache: renderedCache)
        defer { contentHandler.deleteHTML(for: messageId) }

        _ = contentHandler.saveHTML(newsletterHTML(title: "First original"), for: messageId)
        let firstSource = await loader.loadOriginalEmailSourceToCompletion(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: "First original",
            senderEmail: "newsletter@example.com",
            subject: "Original"
        )
        let first = try XCTUnwrap(firstSource)

        _ = contentHandler.saveHTML(newsletterHTML(title: "Second original with changed source"), for: messageId)
        let secondSource = await loader.loadOriginalEmailSourceToCompletion(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: "First original",
            senderEmail: "newsletter@example.com",
            subject: "Original"
        )
        let second = try XCTUnwrap(secondSource)

        XCTAssertNotEqual(first.sourceSignature, second.sourceSignature)
        XCTAssertTrue(first.html?.contains("First original") == true)
        XCTAssertFalse(first.html?.contains("Second original with changed source") == true)
        XCTAssertTrue(second.html?.contains("Second original with changed source") == true)
        XCTAssertFalse(second.html?.contains("First original") == true)
        let firstArtifacts = await renderedCache.artifacts(
            messageId: messageId,
            sourceSignature: first.sourceSignature
        )
        let secondArtifacts = await renderedCache.artifacts(
            messageId: messageId,
            sourceSignature: second.sourceSignature
        )
        XCTAssertNotNil(firstArtifacts)
        XCTAssertNotNil(secondArtifacts)
    }

    func testLoadOriginalEmailSource_usesLightColorSchemeForFullFidelity() async throws {
        let messageId = "original-light-fidelity-\(UUID().uuidString)"
        defer { contentHandler.deleteHTML(for: messageId) }

        _ = contentHandler.saveHTML(newsletterHTML(title: "Author colors"), for: messageId)

        let loadedSource = await loader.loadOriginalEmailSource(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: "Author colors",
            senderEmail: "newsletter@example.com",
            subject: "Author colors",
            timeout: 5.0
        )
        let source = try XCTUnwrap(loadedSource)
        let html = try XCTUnwrap(source.html)

        XCTAssertEqual(source.presentation, .html)
        XCTAssertTrue(html.contains(#"<meta name="color-scheme" content="light">"#))
        XCTAssertTrue(html.contains("color-scheme: light;"))
        XCTAssertTrue(html.lowercased().contains("<table"))
        XCTAssertTrue(html.lowercased().contains("<img"))
        XCTAssertTrue(html.contains("href=\"https://example.com/cta\""))
        XCTAssertFalse(html.contains("#1c1c1e"))
    }

    func testLoadOriginalEmailSource_plainTextOnlyRendersNativePlainText() async throws {
        let messageId = "original-plain-only-\(UUID().uuidString)"

        let loadedSource = await loader.loadOriginalEmailSource(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: "Plain text only\nhttps://example.com",
            senderEmail: "person@example.com",
            subject: "Plain",
            timeout: 5.0
        )
        let source = try XCTUnwrap(loadedSource)

        XCTAssertEqual(source.presentation, .nativePlainText)
        XCTAssertEqual(source.sourceKind, .plainText)
        XCTAssertEqual(source.plainText, "Plain text only\nhttps://example.com")
        XCTAssertNil(source.html)
    }

    func testLoadOriginalEmailSource_unusableStoredHTMLFallsBackToNativePlainText() async throws {
        let messageId = "original-unusable-html-\(UUID().uuidString)"
        defer { contentHandler.deleteHTML(for: messageId) }

        _ = contentHandler.saveHTML(
            """
            <html><body><div style="display: none;">Tracking shell</div></body></html>
            """,
            for: messageId
        )

        let loadedSource = await loader.loadOriginalEmailSource(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: "Visible plain text fallback",
            senderEmail: "person@example.com",
            subject: "Fallback",
            timeout: 5.0
        )
        let source = try XCTUnwrap(loadedSource)

        XCTAssertEqual(source.presentation, .nativePlainText)
        XCTAssertEqual(source.sourceKind, .plainText)
        XCTAssertTrue(source.hasHTMLSource)
        XCTAssertEqual(source.plainText, "Visible plain text fallback")
        XCTAssertNil(source.html)
    }

    func testLoadOriginalEmailSource_unusableStoredHTMLRetriesRecoveryBeforePlainTextFallback() async throws {
        let messageId = "original-unusable-html-recovery-\(UUID().uuidString)"
        defer { contentHandler.deleteHTML(for: messageId) }

        _ = contentHandler.saveHTML(
            """
            <html><body><div style="display: none;">Tracking shell</div></body></html>
            """,
            for: messageId
        )
        recoveryService.setHTML(newsletterHTML(title: "Recovered original"), for: messageId)

        let loadedSource = await loader.loadOriginalEmailSource(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: "https://tracking.example.com/open\nRecovered original",
            senderEmail: "newsletter@example.com",
            subject: "Recovered",
            timeout: 5.0
        )
        let source = try XCTUnwrap(loadedSource)

        XCTAssertEqual(source.presentation, .html)
        XCTAssertEqual(source.sourceKind, .recoveredHTML)
        XCTAssertNil(source.plainText)
        XCTAssertTrue(source.html?.contains("Recovered original") == true)
        XCTAssertFalse(source.html?.contains("https://tracking.example.com/open") == true)
    }

    func testLoadOriginalEmailSource_unusableMessageFileContinuesToStorageURIHTML() async throws {
        let messageId = "original-storage-fallback-\(UUID().uuidString)"
        let storageURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(messageId)-storage.html")
        defer {
            contentHandler.deleteHTML(for: messageId)
            try? FileManager.default.removeItem(at: storageURL)
        }

        _ = contentHandler.saveHTML(
            """
            <html><body><div style="display: none;">Tracking shell</div></body></html>
            """,
            for: messageId
        )
        try newsletterHTML(title: "Storage original").write(to: storageURL, atomically: true, encoding: .utf8)

        let loadedSource = await loader.loadOriginalEmailSource(
            messageId: messageId,
            bodyStorageURI: storageURL.path,
            bodyText: "https://tracking.example.com/open\nStorage original",
            senderEmail: "newsletter@example.com",
            subject: "Storage",
            timeout: 5.0
        )
        let source = try XCTUnwrap(loadedSource)

        XCTAssertEqual(source.presentation, .html)
        XCTAssertEqual(source.sourceLocation, .storageURI)
        XCTAssertNil(source.plainText)
        XCTAssertTrue(source.html?.contains("Storage original") == true)
        XCTAssertFalse(source.html?.contains("https://tracking.example.com/open") == true)
    }

    func testLoadOriginalEmailSource_rawSourceFallbackDoesNotPointToStaleMessageFile() async throws {
        let messageId = "original-raw-fallback-\(UUID().uuidString)"
        defer { contentHandler.deleteHTML(for: messageId) }

        _ = contentHandler.saveHTML(
            """
            <html><body><div style="display: none;">Tracking shell</div></body></html>
            """,
            for: messageId
        )

        let loadedSource = await loader.loadOriginalEmailSource(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: rawMultipartAlternativeSource(
                plainText: "https://tracking.example.com/open\nRaw original",
                html: newsletterHTML(title: "Raw original")
            ),
            senderEmail: "newsletter@example.com",
            subject: "Raw",
            timeout: 5.0
        )
        let source = try XCTUnwrap(loadedSource)

        XCTAssertEqual(source.presentation, .html)
        XCTAssertEqual(source.sourceLocation, .rawSourceHTML)
        XCTAssertFalse(source.shouldPointBodyStorageURIAtMessageFile)
        XCTAssertTrue(source.html?.contains("Raw original") == true)
    }

    func testLoadOriginalEmailSource_rawEmbeddedHTMLSavesMessageFileAndSkipsRecovery() async throws {
        let messageId = "original-klaviyo-raw-source-\(UUID().uuidString)"
        defer { contentHandler.deleteHTML(for: messageId) }

        let firstSource = await loader.loadOriginalEmailSource(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: klaviyoStyleRawMultipartAlternativeSource(),
            senderEmail: "newsletter@flamingoestate.example",
            subject: "A bright note from Flamingo Estate",
            timeout: 5.0
        )
        let first = try XCTUnwrap(firstSource)

        XCTAssertEqual(first.presentation, .html)
        XCTAssertEqual(first.sourceKind, .html)
        XCTAssertEqual(first.sourceLocation, .rawSourceHTML)
        XCTAssertTrue(first.html?.contains("Roma Heirloom Tomato Candle") == true)
        XCTAssertFalse(first.html?.contains("Content-Type: text/plain") == true)
        XCTAssertTrue(contentHandler.loadHTML(for: messageId)?.contains("Roma Heirloom Tomato Candle") == true)
        XCTAssertEqual(recoveryService.recoveryRequestCount, 0)

        let secondSource = await loader.loadOriginalEmailSource(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: nil,
            senderEmail: "newsletter@flamingoestate.example",
            subject: "A bright note from Flamingo Estate",
            timeout: 5.0
        )
        let second = try XCTUnwrap(secondSource)

        XCTAssertEqual(second.presentation, .html)
        XCTAssertEqual(second.sourceKind, .html)
        XCTAssertEqual(second.sourceLocation, .messageFile)
        XCTAssertTrue(second.html?.contains("Roma Heirloom Tomato Candle") == true)
        XCTAssertEqual(recoveryService.recoveryRequestCount, 0)
    }

    func testLoadOriginalEmailSourceDoesNotStartCanonicalLoadInReopenedAccount() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "OriginalEmailCanonicalAccountBoundary-\(UUID().uuidString)",
            isDirectory: true
        )
        let handler = HTMLContentHandler(messagesDirectory: directory)
        let renderedCache = RenderedMessageCache()
        let canonicalLoader = PausingAccountTransitionCanonicalLoader(
            contentHandler: handler,
            pausePoint: .initialLoad
        )
        let sourceLoader = OriginalEmailSourceLoader(
            canonicalContentLoader: canonicalLoader,
            htmlContentLoader: HTMLContentLoader(
                contentHandler: handler,
                sanitizer: .shared,
                recoveryService: MutableRecoveryService(contentHandler: handler)
            ),
            renderedMessageCache: renderedCache
        )
        let messageId = "stale-canonical-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: directory) }

        let loadTask = Task {
            await sourceLoader.loadOriginalEmailSourceToCompletion(
                messageId: messageId,
                bodyStorageURI: nil,
                bodyText: "old account body",
                senderEmail: "old-account@example.com",
                subject: "Old account"
            )
        }

        await canonicalLoader.waitForPause()
        handler.closeAccountWork()
        try await handler.deleteAllHTMLFromClosedAccount()
        await renderedCache.closeAccountWorkAndClear()
        try handler.reopenAccountWork()
        await renderedCache.reopenAccountWork()
        await canonicalLoader.release()

        let source = await loadTask.value
        XCTAssertNil(source)
        XCTAssertNil(handler.loadHTML(for: messageId))
    }

    func testLoadOriginalEmailSourceDoesNotStartRecoveryInReopenedAccount() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "OriginalEmailRecoveryAccountBoundary-\(UUID().uuidString)",
            isDirectory: true
        )
        let handler = HTMLContentHandler(messagesDirectory: directory)
        let renderedCache = RenderedMessageCache()
        let canonicalLoader = PausingAccountTransitionCanonicalLoader(
            contentHandler: handler,
            pausePoint: .recovery
        )
        let sourceLoader = OriginalEmailSourceLoader(
            canonicalContentLoader: canonicalLoader,
            htmlContentLoader: HTMLContentLoader(
                contentHandler: handler,
                sanitizer: .shared,
                recoveryService: MutableRecoveryService(contentHandler: handler)
            ),
            renderedMessageCache: renderedCache
        )
        let messageId = "stale-recovery-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: directory) }

        let loadTask = Task {
            await sourceLoader.loadOriginalEmailSourceToCompletion(
                messageId: messageId,
                bodyStorageURI: nil,
                bodyText: "old account fallback",
                senderEmail: "old-account@example.com",
                subject: "Old account"
            )
        }

        await canonicalLoader.waitForPause()
        handler.closeAccountWork()
        try await handler.deleteAllHTMLFromClosedAccount()
        await renderedCache.closeAccountWorkAndClear()
        try handler.reopenAccountWork()
        await renderedCache.reopenAccountWork()
        await canonicalLoader.release()

        let source = await loadTask.value
        XCTAssertNil(source)
        XCTAssertNil(handler.loadHTML(for: messageId))
    }

    func testEnsureOriginalEmailAvailable_returnsStoredDecodedHTMLImmediately() async throws {
        let messageId = "original-ensure-cache-hit-\(UUID().uuidString)"
        defer { contentHandler.deleteHTML(for: messageId) }

        _ = contentHandler.saveHTML(newsletterHTML(title: "Cached original"), for: messageId)

        let source = await loader.ensureOriginalEmailAvailable(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: "Cached original",
            senderEmail: "newsletter@example.com",
            subject: "Cached original"
        )
        let loaded = try XCTUnwrap(source)

        XCTAssertEqual(loaded.presentation, .html)
        XCTAssertEqual(loaded.sourceLocation, .messageFile)
        XCTAssertTrue(loaded.html?.contains("Cached original") == true)
        XCTAssertEqual(recoveryService.recoveryRequestCount, 0)
    }

    func testEnsureOriginalEmailAvailable_decodesRedactedTopoKlaviyoRawFixtureWithoutNetwork() async throws {
        let messageId = "original-topo-klaviyo-raw-source-\(UUID().uuidString)"
        let requestRecorder = RequestRecorder()
        let loader = makeLoader(
            remoteImageAttachmentFallback: HTMLRemoteImageAttachmentFallback { request in
                await requestRecorder.record(request)
                throw URLError(.unsupportedURL)
            }
        )
        let sourceDidChange = expectation(
            forNotification: HTMLContentLoader.contentSourceDidChangeNotification,
            object: nil
        ) { notification in
            notification.userInfo?[HTMLContentLoader.contentSourceDidChangeMessageIdUserInfoKey] as? String == messageId
        }
        defer { contentHandler.deleteHTML(for: messageId) }

        let source = await loader.ensureOriginalEmailAvailable(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: topoKlaviyoStyleRawMultipartAlternativeSource(),
            senderEmail: "updates@topodesigns.example",
            subject: "A redacted Topo Designs dispatch"
        )

        let loaded = try XCTUnwrap(source)
        let html = try XCTUnwrap(loaded.html)

        XCTAssertEqual(loaded.presentation, .html)
        XCTAssertEqual(loaded.sourceLocation, .rawSourceHTML)
        XCTAssertTrue(html.lowercased().contains("<html"))
        XCTAssertTrue(html.lowercased().contains("<img"))
        XCTAssertTrue(html.contains("Mountain Utility Pack"))
        XCTAssertTrue(html.contains("https://assets.example.test/topo/hero.jpg"))
        XCTAssertFalse(html.contains("=3D"))
        // New posture: the full-reader path no longer scrubs trackers — it always loads remote
        // images for fidelity, relying on JS-off + the hardened CSP instead. The 1x1 pixel is
        // preserved (and inert), so its URL survives the wrap.
        XCTAssertTrue(html.contains("https://tracking.example.test/open"))
        let requestCount = await requestRecorder.count
        XCTAssertEqual(requestCount, 0)
        XCTAssertEqual(recoveryService.recoveryRequestCount, 0)
        await fulfillment(of: [sourceDidChange], timeout: 1.0)
    }

    func testEnsureOriginalEmailAvailable_coalescesConcurrentRecoveryRequests() async throws {
        let messageId = "original-ensure-coalesced-\(UUID().uuidString)"
        defer { contentHandler.deleteHTML(for: messageId) }

        let delayedRecovery = DelayedRecoveryService(
            contentHandler: contentHandler,
            html: newsletterHTML(title: "Coalesced recovered original"),
            delayNanoseconds: 50_000_000
        )
        let loader = OriginalEmailSourceLoader(
            canonicalContentLoader: CanonicalEmailContentLoader(
                contentHandler: contentHandler,
                recoveryService: delayedRecovery
            ),
            htmlContentLoader: HTMLContentLoader(
                contentHandler: contentHandler,
                sanitizer: .shared,
                remoteImageAttachmentFallback: HTMLRemoteImageAttachmentFallback { _ in
                    throw URLError(.unsupportedURL)
                }
            ),
            renderedMessageCache: RenderedMessageCache()
        )

        async let first = loader.ensureOriginalEmailAvailable(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: nil,
            senderEmail: "newsletter@example.com",
            subject: "Coalesced"
        )
        async let second = loader.ensureOriginalEmailAvailable(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: nil,
            senderEmail: "newsletter@example.com",
            subject: "Coalesced"
        )

        let sources = await (first, second)
        let firstSource = try XCTUnwrap(sources.0)
        let secondSource = try XCTUnwrap(sources.1)

        XCTAssertEqual(firstSource.html, secondSource.html)
        XCTAssertTrue(firstSource.html?.contains("Coalesced recovered original") == true)
        XCTAssertEqual(delayedRecovery.recoveryRequestCount, 1)
    }

    func testEnsureOriginalEmailAvailable_doesNotCoalesceChangedSourceWithInFlightRecovery() async throws {
        let messageId = "original-ensure-source-changed-\(UUID().uuidString)"
        let recoveryStarted = expectation(description: "Recovery started")
        let storageURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(messageId)-storage.html")
        defer {
            contentHandler.deleteHTML(for: messageId)
            try? FileManager.default.removeItem(at: storageURL)
        }

        let delayedRecovery = DelayedRecoveryService(
            contentHandler: contentHandler,
            html: newsletterHTML(title: "Stale recovered original"),
            delayNanoseconds: 150_000_000,
            onRecoveryStarted: {
                recoveryStarted.fulfill()
            }
        )
        let loader = OriginalEmailSourceLoader(
            canonicalContentLoader: CanonicalEmailContentLoader(
                contentHandler: contentHandler,
                recoveryService: delayedRecovery
            ),
            htmlContentLoader: HTMLContentLoader(
                contentHandler: contentHandler,
                sanitizer: .shared,
                remoteImageAttachmentFallback: HTMLRemoteImageAttachmentFallback { _ in
                    throw URLError(.unsupportedURL)
                }
            ),
            renderedMessageCache: RenderedMessageCache()
        )

        let firstTask = Task {
            await loader.ensureOriginalEmailAvailable(
                messageId: messageId,
                bodyStorageURI: nil,
                bodyText: nil,
                senderEmail: "newsletter@example.com",
                subject: "Stale"
            )
        }
        await fulfillment(of: [recoveryStarted], timeout: 1.0)

        try newsletterHTML(title: "Newly synced original").write(to: storageURL, atomically: true, encoding: .utf8)
        let updatedSource = await loader.ensureOriginalEmailAvailable(
            messageId: messageId,
            bodyStorageURI: storageURL.path,
            bodyText: nil,
            senderEmail: "newsletter@example.com",
            subject: "Newly synced"
        )
        let updated = try XCTUnwrap(updatedSource)
        let updatedHTML = try XCTUnwrap(updated.html)

        XCTAssertEqual(updated.presentation, .html)
        XCTAssertEqual(updated.sourceLocation, .storageURI)
        XCTAssertTrue(updatedHTML.contains("Newly synced original"))
        XCTAssertFalse(updatedHTML.contains("Stale recovered original"))

        let first = await firstTask.value
        XCTAssertTrue(first?.html?.contains("Stale recovered original") == true)
        XCTAssertEqual(delayedRecovery.recoveryRequestCount, 1)
    }

    func testEnsureOriginalEmailAvailable_doesNotCoalesceSameURIFileChangeWithInFlightRecovery() async throws {
        let messageId = "original-ensure-same-uri-source-changed-\(UUID().uuidString)"
        let recoveryStarted = expectation(description: "Recovery started")
        defer { contentHandler.deleteHTML(for: messageId) }

        let delayedRecovery = DelayedRecoveryService(
            contentHandler: contentHandler,
            html: newsletterHTML(title: "Stale recovered original"),
            delayNanoseconds: 150_000_000,
            onRecoveryStarted: {
                recoveryStarted.fulfill()
            }
        )
        let loader = OriginalEmailSourceLoader(
            canonicalContentLoader: CanonicalEmailContentLoader(
                contentHandler: contentHandler,
                recoveryService: delayedRecovery
            ),
            htmlContentLoader: HTMLContentLoader(
                contentHandler: contentHandler,
                sanitizer: .shared,
                remoteImageAttachmentFallback: HTMLRemoteImageAttachmentFallback { _ in
                    throw URLError(.unsupportedURL)
                }
            ),
            renderedMessageCache: RenderedMessageCache()
        )

        let firstTask = Task {
            await loader.ensureOriginalEmailAvailable(
                messageId: messageId,
                bodyStorageURI: nil,
                bodyText: nil,
                senderEmail: "newsletter@example.com",
                subject: "Original"
            )
        }
        await fulfillment(of: [recoveryStarted], timeout: 1.0)

        _ = contentHandler.saveHTML(newsletterHTML(title: "Newly synced original"), for: messageId)
        let updatedSource = await loader.ensureOriginalEmailAvailable(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: nil,
            senderEmail: "newsletter@example.com",
            subject: "Original"
        )
        let updated = try XCTUnwrap(updatedSource)
        let updatedHTML = try XCTUnwrap(updated.html)

        XCTAssertEqual(updated.presentation, .html)
        XCTAssertEqual(updated.sourceLocation, .messageFile)
        XCTAssertTrue(updatedHTML.contains("Newly synced original"))
        XCTAssertFalse(updatedHTML.contains("Stale recovered original"))

        let first = await firstTask.value
        XCTAssertTrue(first?.html?.contains("Stale recovered original") == true)
        XCTAssertEqual(delayedRecovery.recoveryRequestCount, 1)
    }

    func testLoadOriginalEmailSource_recoveryUpgradesPlainTextWithoutStaleCache() async throws {
        let messageId = "original-recovery-\(UUID().uuidString)"
        defer { contentHandler.deleteHTML(for: messageId) }

        let firstSource = await loader.loadOriginalEmailSource(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: "Plain fallback before recovery",
            senderEmail: "newsletter@example.com",
            subject: "Recovered",
            timeout: 5.0
        )
        let first = try XCTUnwrap(firstSource)
        XCTAssertEqual(first.presentation, .nativePlainText)

        recoveryService.setHTML(newsletterHTML(title: "Recovered HTML"), for: messageId)

        let recoveredSource = await loader.loadOriginalEmailSource(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: "Plain fallback before recovery",
            senderEmail: "newsletter@example.com",
            subject: "Recovered",
            timeout: 5.0
        )
        let recovered = try XCTUnwrap(recoveredSource)

        XCTAssertEqual(recovered.presentation, .html)
        XCTAssertEqual(recovered.sourceKind, .recoveredHTML)
        XCTAssertTrue(recovered.html?.contains("Recovered HTML") == true)
        XCTAssertTrue(contentHandler.loadHTML(for: messageId)?.contains("Recovered HTML") == true)
    }

    func testLoadOriginalEmailSourceToCompletionReturnsRecoveredHTMLAfterSoftTimeout() async throws {
        let messageId = "original-timeout-recovery-\(UUID().uuidString)"
        defer { contentHandler.deleteHTML(for: messageId) }

        let delayedRecovery = DelayedRecoveryService(
            contentHandler: contentHandler,
            html: newsletterHTML(title: "Delayed recovered original"),
            delayNanoseconds: 80_000_000
        )
        let delayedLoader = OriginalEmailSourceLoader(
            canonicalContentLoader: CanonicalEmailContentLoader(
                contentHandler: contentHandler,
                recoveryService: delayedRecovery
            ),
            htmlContentLoader: HTMLContentLoader(contentHandler: contentHandler, sanitizer: .shared)
        )

        let timedOut = await delayedLoader.loadOriginalEmailSource(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: nil,
            senderEmail: "newsletter@example.com",
            subject: "Delayed",
            timeout: 0.01
        )
        XCTAssertNil(timedOut)

        let recoveredSource = await delayedLoader.loadOriginalEmailSourceToCompletion(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: nil,
            senderEmail: "newsletter@example.com",
            subject: "Delayed"
        )
        let recovered = try XCTUnwrap(recoveredSource)

        XCTAssertEqual(recovered.presentation, .html)
        XCTAssertEqual(recovered.sourceKind, .recoveredHTML)
        XCTAssertTrue(recovered.html?.contains("Delayed recovered original") == true)
    }

    func testLoadOriginalEmailSourceRetryReadsRecoveredHTMLAfterSoftTimeoutWarmsCache() async throws {
        let messageId = "original-timeout-warmed-retry-\(UUID().uuidString)"
        defer { contentHandler.deleteHTML(for: messageId) }

        let delayedRecovery = DelayedRecoveryService(
            contentHandler: contentHandler,
            html: newsletterHTML(title: "Warm recovered original"),
            delayNanoseconds: 80_000_000
        )
        let delayedLoader = OriginalEmailSourceLoader(
            canonicalContentLoader: CanonicalEmailContentLoader(
                contentHandler: contentHandler,
                recoveryService: delayedRecovery
            ),
            htmlContentLoader: HTMLContentLoader(contentHandler: contentHandler, sanitizer: .shared)
        )

        let timedOut = await delayedLoader.loadOriginalEmailSource(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: nil,
            senderEmail: "newsletter@example.com",
            subject: "Delayed",
            timeout: 0.01
        )
        XCTAssertNil(timedOut)

        try await Task.sleep(nanoseconds: 120_000_000)

        let retrySource = await delayedLoader.loadOriginalEmailSource(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: nil,
            senderEmail: "newsletter@example.com",
            subject: "Delayed",
            timeout: 0.5
        )
        let retry = try XCTUnwrap(retrySource)

        XCTAssertEqual(retry.presentation, .html)
        XCTAssertEqual(retry.sourceKind, .html)
        XCTAssertEqual(retry.sourceLocation, .messageFile)
        XCTAssertTrue(retry.html?.contains("Warm recovered original") == true)
    }

    func testLoadOriginalEmailSourceToCompletionReturnsNilForTrueUnavailableContent() async {
        let messageId = "original-unavailable-\(UUID().uuidString)"

        let loadedSource = await loader.loadOriginalEmailSourceToCompletion(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: nil,
            senderEmail: "person@example.com",
            subject: "Missing"
        )

        XCTAssertNil(loadedSource)
    }

    func testWarmOriginalEmailSourceMakesLaterOpenAnInstantCacheHit() async throws {
        let messageId = "warm-original-\(UUID().uuidString)"
        let renderedCache = RenderedMessageCache()
        let loader = makeLoader(renderedMessageCache: renderedCache)
        defer { contentHandler.deleteHTML(for: messageId) }

        _ = contentHandler.saveHTML(newsletterHTML(title: "Warm me"), for: messageId)

        await loader.warmOriginalEmailSource(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: "Warm me",
            senderEmail: "newsletter@example.com",
            subject: "Warm me"
        )

        let statsAfterWarm = await renderedCache.getStatistics()
        XCTAssertEqual(statsAfterWarm.producedArtifacts, 1, "Warm should prepare and cache the original HTML")
        XCTAssertEqual(recoveryService.recoveryRequestCount, 0, "Warm must never trigger network recovery")

        let openedSource = await loader.loadOriginalEmailSourceToCompletion(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: "Warm me",
            senderEmail: "newsletter@example.com",
            subject: "Warm me"
        )
        let source = try XCTUnwrap(openedSource)

        XCTAssertEqual(source.presentation, .html)
        XCTAssertTrue(source.html?.contains("Warm me") == true)

        let statsAfterOpen = await renderedCache.getStatistics()
        XCTAssertEqual(
            statsAfterOpen.producedArtifacts,
            1,
            "Opening the full view should reuse the warmed cache entry instead of re-preparing"
        )

        let cachedArtifacts = await renderedCache.artifacts(
            messageId: messageId,
            sourceSignature: source.sourceSignature
        )
        let artifacts = try XCTUnwrap(cachedArtifacts)
        XCTAssertEqual(artifacts.wrappedOriginalHTMLByVariant.count, 1)
    }

    func testWarmThenOpenModernImage_keepsRemoteURLAndCachesFirstPreparation() async throws {
        // The render-cache producer logs original_email_sanitize_started each time it runs.
        let messageId = "warm-remote-image-\(UUID().uuidString)"
        let renderedCache = RenderedMessageCache()
        let imageURL = "https://cdn.example.com/hero.webp"
        let html = remoteImageHTML(title: "Keeps remote image", imageURL: imageURL)
        let recorder = RequestRecorder()
        let fallback = HTMLRemoteImageAttachmentFallback { request in
            await recorder.record(request)
            let data = Data(base64Encoded: "UklGRiIAAABXRUJQVlA4IBYAAAAwAQCdASoBAAEADsD+JaQAA3AAAAAA")!
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/webp"])!
            return (request.httpMethod == "HEAD" ? Data() : data, response)
        }
        let loader = makeLoader(renderedMessageCache: renderedCache, remoteImageAttachmentFallback: fallback)
        defer { contentHandler.deleteHTML(for: messageId) }

        _ = contentHandler.saveHTML(html, for: messageId)

        await loader.warmOriginalEmailSource(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: "Keeps remote image",
            senderEmail: "newsletter@example.com",
            subject: "Keeps remote image"
        )

        let statsAfterWarm = await renderedCache.getStatistics()

        let openedSource = await loader.loadOriginalEmailSourceToCompletion(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: "Keeps remote image",
            senderEmail: "newsletter@example.com",
            subject: "Keeps remote image"
        )
        let source = try XCTUnwrap(openedSource)
        let openedHTML = try XCTUnwrap(source.html)

        let methods = await recorder.methods
        XCTAssertEqual(methods, [])
        XCTAssertEqual(statsAfterWarm.producedArtifacts, 1)
        XCTAssertEqual(statsAfterWarm.currentEntryCount, 1)
        XCTAssertTrue(openedHTML.contains(imageURL))
        XCTAssertFalse(openedHTML.contains("data:image/"))

        let statsAfterOpen = await renderedCache.getStatistics()
        XCTAssertEqual(statsAfterOpen.producedArtifacts, 1, "Open reuses the warmed cache entry")
        XCTAssertEqual(statsAfterOpen.currentEntryCount, 1)
    }

    @MainActor
    func testReaderRepreparedAfterSenderBackfillUsesNewRefererForImageRepair() async throws {
        let id = "sender-backfill-\(UUID().uuidString)"
        let url = "https://cdn.example.com/logo.webp"
        defer { contentHandler.deleteHTML(for: id) }
        _ = contentHandler.saveHTML(remoteImageHTML(title: "Sender backfill", imageURL: url), for: id)
        let fallback = HTMLRemoteImageAttachmentFallback { request in
            let hasExpectedReferer = request.value(forHTTPHeaderField: "Referer") == "https://example.org/"
            let response = HTTPURLResponse(
                url: try XCTUnwrap(request.url), statusCode: hasExpectedReferer ? 200 : 403,
                httpVersion: nil, headerFields: ["Content-Type": "image/webp"]
            )!
            let data = try XCTUnwrap(Data(base64Encoded: "UklGRiIAAABXRUJQVlA4IBYAAAAwAQCdASoBAAEADsD+JaQAA3AAAAAA"))
            return (request.httpMethod == "HEAD" ? Data() : data, response)
        }
        let loader = makeLoader(renderedMessageCache: RenderedMessageCache(), remoteImageAttachmentFallback: fallback)
        let first = await loader.ensureOriginalEmailAvailable(
            messageId: id, bodyStorageURI: nil, bodyText: nil, senderEmail: nil, subject: nil
        )
        XCTAssertNotNil(first?.imageRepairContext)
        let second = await loader.ensureOriginalEmailAvailable(
            messageId: id, bodyStorageURI: nil, bodyText: nil, senderEmail: "sender@example.org", subject: nil
        )
        let current = try XCTUnwrap(second?.imageRepairContext)
        let result = await loader.repairBrokenReaderImages([url], in: current)
        XCTAssertNotNil(result.replacements[url], "The origin only serves this image with the current sender Referer.")
    }

    @MainActor
    func testProbeTriggeredRewrite_afterItLands_returnsTheRewrittenHTML() async throws {
        let id = "reader-probe-\(UUID().uuidString)"
        defer { contentHandler.deleteHTML(for: id) }
        let target = "https://cdn.example.com/broken.jpg?format=webp&width=320"
        let other = "https://cdn.example.com/not-broken.avif"
        let pastCap = "https://cdn.example.com/seventh.webp"
        let privateURL = "http://127.0.0.1/private.webp"
        let ordinary = "https://cdn.example.com/logo.jpg"
        let fillers = (0..<4).map { "https://cdn.example.com/\($0).webp" }
        let urls = [target, other, privateURL, ordinary] + fillers + [pastCap]
        let html = "<p>Reader probe test</p>" + urls.map {
            "<img src='\($0.replacingOccurrences(of: "&", with: "&amp;"))'>"
        }.joined()
        _ = contentHandler.saveHTML(html, for: id)
        let recorder = RequestRecorder()
        let fallback = HTMLRemoteImageAttachmentFallback { request in
            XCTAssertEqual(request.url?.absoluteString, target)
            await recorder.record(request)
            let data = Data(base64Encoded: "UklGRiIAAABXRUJQVlA4IBYAAAAwAQCdASoBAAEADsD+JaQAA3AAAAAA")!
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/webp"])!
            return (request.httpMethod == "HEAD" ? Data() : data, response)
        }
        let cache = RenderedMessageCache()
        let loader = makeLoader(renderedMessageCache: cache, remoteImageAttachmentFallback: fallback)
        let request = OriginalEmailLoadRequest(messageId: id, bodyStorageURI: nil, bodyText: nil, subject: nil, senderEmail: "n@example.com")
        func open() async -> OriginalEmailSource? {
            await loader.ensureOriginalEmailAvailable(messageId: id, bodyStorageURI: nil, bodyText: nil, senderEmail: request.senderEmail, subject: nil)
        }
        let initial = await open()
        let source = try XCTUnwrap(initial)
        let snapshot = RenderedMessageSnapshotMetadata(snapshotCacheKey: "preview", displayHeight: 120, pixelScale: 2, createdAt: Date())
        await cache.recordSnapshotMetadata(snapshot, messageId: id, sourceSignature: source.sourceSignature, variantKey: "preview")
        let before = await recorder.count
        XCTAssertEqual(before, 0)
        let context = try XCTUnwrap(source.imageRepairContext)
        XCTAssertEqual(context.candidateURLs, [target, other] + fillers)
        let notification = expectation(description: "New readers can use the repaired HTML")
        let observer = NotificationCenter.default.addObserver(forName: HTMLContentLoader.remoteImageAttachmentFallbackDidWarmNotification,
                                                              object: nil, queue: nil) { note in
            if note.userInfo?[HTMLContentLoader.remoteImageAttachmentFallbackMessageIdUserInfoKey] as? String == id {
                notification.fulfill()
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let repaired = await loader.repairBrokenReaderImages(
            [target, privateURL, ordinary, pastCap, "https://absent.example.com/fake.webp"],
            in: context
        )
        await fulfillment(of: [notification], timeout: 2)
        XCTAssertEqual(Set(repaired.replacements.keys), [target])
        let invalidated = await cache.artifacts(messageId: id, sourceSignature: source.sourceSignature)
        XCTAssertEqual(invalidated?.snapshotMetadataByVariant["preview"], snapshot)
        XCTAssertEqual(invalidated?.wrappedOriginalHTMLByVariant.isEmpty, true)
        let reopened = await open()
        let result = try XCTUnwrap(reopened?.html)
        XCTAssertTrue(result.contains("data:image/png;base64,"))
        XCTAssertTrue(result.contains(other))
        XCTAssertTrue(result.contains(pastCap))
        let count = await recorder.count
        XCTAssertEqual(count, 2)
    }

    @MainActor
    func testReaderRepairUsesTheDisplayedStorageSourceAfterRejectingTheMessageFile() async throws {
        let id = "reader-alternate-\(UUID().uuidString)"
        let storage = FileManager.default.temporaryDirectory.appendingPathComponent("\(id).html")
        defer {
            contentHandler.deleteHTML(for: id)
            try? FileManager.default.removeItem(at: storage)
        }
        _ = contentHandler.saveHTML("<div style='display:none'>Tracking shell</div>", for: id)
        let url = "https://cdn.example.com/alternate.webp"
        try remoteImageHTML(title: "Alternate source", imageURL: url).write(to: storage, atomically: true, encoding: .utf8)
        let fallback = HTMLRemoteImageAttachmentFallback { request in
            let data = Data(base64Encoded: "UklGRiIAAABXRUJQVlA4IBYAAAAwAQCdASoBAAEADsD+JaQAA3AAAAAA")!
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/webp"])!
            return (request.httpMethod == "HEAD" ? Data() : data, response)
        }
        let loader = makeLoader(remoteImageAttachmentFallback: fallback)
        let initial = await loader.ensureOriginalEmailAvailable(messageId: id, bodyStorageURI: storage.path, bodyText: nil, senderEmail: nil, subject: nil)
        let source = try XCTUnwrap(initial)
        XCTAssertEqual(source.sourceLocation, .storageURI)
        let repaired = await loader.repairBrokenReaderImages([url], in: try XCTUnwrap(source.imageRepairContext))
        XCTAssertEqual(Set(repaired.replacements.keys), [url])
    }

    @MainActor
    func testOnlyBrokenEligibleImagesWithTransientFailuresNeedAnotherLiveOpen() async throws {
        let id = "reader-retry-policy-\(UUID().uuidString)"
        defer { contentHandler.deleteHTML(for: id) }
        let missing = "https://cdn.example.com/missing.webp"
        let unavailable = "https://cdn.example.com/offline.avif"
        let ordinary = "https://cdn.example.com/ordinary.jpg"
        _ = contentHandler.saveHTML("<p>Image statuses</p><img src='\(missing)'><img src='\(unavailable)'><img src='\(ordinary)'>", for: id)
        let recorder = RequestRecorder()
        let fallback = HTMLRemoteImageAttachmentFallback { request in
            await recorder.record(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: request.url?.absoluteString == missing ? 404 : 503,
                                           httpVersion: nil, headerFields: nil)!
            return (Data(), response)
        }
        let loader = makeLoader(remoteImageAttachmentFallback: fallback)
        let source = await loader.ensureOriginalEmailAvailable(messageId: id, bodyStorageURI: nil, bodyText: nil, senderEmail: nil, subject: nil)
        let context = try XCTUnwrap(source?.imageRepairContext)
        for sources in [[ordinary], [missing], [missing]] {
            let result = await loader.repairBrokenReaderImages(sources, in: context)
            XCTAssertFalse(result.needsRetry)
            XCTAssertTrue(result.replacements.isEmpty)
        }
        let mixed = await loader.repairBrokenReaderImages([missing, unavailable], in: context)
        XCTAssertTrue(mixed.needsRetry)
        XCTAssertTrue(mixed.replacements.isEmpty)
        let methods = await recorder.methods
        XCTAssertEqual(methods, ["HEAD", "HEAD"])
    }

    @MainActor
    func testRecoveredReaderCanRepairFromItsArtifactAfterTheBodyWriteFailed() async throws {
        let id = "memory-recovered-\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        let handler = HTMLContentHandler(messagesDirectory: directory)
        // A directory at the body file's path deterministically refuses its atomic file write.
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("\(id).html"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = "https://cdn.example.com/recovered.webp"
        let recovery = MutableRecoveryService(contentHandler: handler)
        recovery.setHTML(remoteImageHTML(title: "Only in memory", imageURL: url), for: id)
        let fallback = HTMLRemoteImageAttachmentFallback { request in
            XCTAssertEqual(request.url?.absoluteString, url)
            let bytes = Data(base64Encoded: "UklGRiIAAABXRUJQVlA4IBYAAAAwAQCdASoBAAEADsD+JaQAA3AAAAAA")!
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/webp"])!
            return (request.httpMethod == "HEAD" ? Data() : bytes, response)
        }
        let loader = OriginalEmailSourceLoader(
            canonicalContentLoader: CanonicalEmailContentLoader(contentHandler: handler, recoveryService: recovery),
            htmlContentLoader: HTMLContentLoader(contentHandler: handler, remoteImageAttachmentFallback: fallback, recoveryService: recovery),
            renderedMessageCache: RenderedMessageCache()
        )
        let loaded = await loader.ensureOriginalEmailAvailable(messageId: id, bodyStorageURI: nil, bodyText: nil, senderEmail: nil, subject: nil)
        let source = try XCTUnwrap(loaded)
        XCTAssertNil(handler.loadHTML(for: id))
        XCTAssertEqual(source.sourceLocation, .recoveredHTML)
        let context = try XCTUnwrap(source.imageRepairContext)
        let result = await loader.repairBrokenReaderImages([url], in: context)
        XCTAssertTrue(result.replacements[url]?.hasPrefix("data:image/") == true)
        XCTAssertFalse(result.needsRetry)
        XCTAssertEqual(recovery.recoveryRequestCount, 1)
    }

    @MainActor
    func testReaderRepairFinishingAcrossAccountTransitionCannotNotifyOrPublishImages() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let handler = HTMLContentHandler(messagesDirectory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = "reader-account-boundary"
        let url = "https://cdn.example.com/hello.webp"
        _ = handler.saveHTML(remoteImageHTML(title: "Old account", imageURL: url), for: id)
        let fallback = HTMLRemoteImageAttachmentFallback { request in
            if request.httpMethod == "GET" {
                handler.closeAccountWork()
                try handler.reopenAccountWork()
            }
            let data = Data(base64Encoded: "UklGRiIAAABXRUJQVlA4IBYAAAAwAQCdASoBAAEADsD+JaQAA3AAAAAA")!
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/webp"])!
            return (request.httpMethod == "HEAD" ? Data() : data, response)
        }
        let cache = RenderedMessageCache()
        let loader = OriginalEmailSourceLoader(
            canonicalContentLoader: CanonicalEmailContentLoader(contentHandler: handler),
            htmlContentLoader: HTMLContentLoader(contentHandler: handler, remoteImageAttachmentFallback: fallback),
            renderedMessageCache: cache
        )
        let source = await loader.ensureOriginalEmailAvailable(messageId: id, bodyStorageURI: nil, bodyText: nil, senderEmail: nil, subject: nil)
        let signature = try XCTUnwrap(source?.sourceSignature)
        let observer = NotificationCenter.default.addObserver(forName: HTMLContentLoader.remoteImageAttachmentFallbackDidWarmNotification,
                                                              object: nil, queue: nil) { note in
            if note.userInfo?[HTMLContentLoader.remoteImageAttachmentFallbackMessageIdUserInfoKey] as? String == id {
                XCTFail("An old-account repair notified the reopened account")
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let result = await loader.repairBrokenReaderImages([url], in: try XCTUnwrap(source?.imageRepairContext))
        XCTAssertTrue(result.replacements.isEmpty)
        let artifacts = await cache.artifacts(messageId: id, sourceSignature: signature)
        XCTAssertEqual(artifacts?.wrappedOriginalHTMLByVariant.count, 1)
    }

    func testWarmOriginalEmailSourceWithoutLocalHTMLDoesNotRecoverOrCache() async {
        let messageId = "warm-no-recovery-\(UUID().uuidString)"
        let renderedCache = RenderedMessageCache()
        let loader = makeLoader(renderedMessageCache: renderedCache)
        // Recovery HTML is available, but warming must never reach for it.
        recoveryService.setHTML(newsletterHTML(title: "Should not recover"), for: messageId)

        await loader.warmOriginalEmailSource(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: "Plain text only, no HTML markup here",
            senderEmail: "person@example.com",
            subject: "No HTML"
        )

        XCTAssertEqual(recoveryService.recoveryRequestCount, 0)
        let stats = await renderedCache.getStatistics()
        XCTAssertEqual(stats.producedArtifacts, 0)
    }

    private func newsletterHTML(title: String) -> String {
        """
        <!DOCTYPE html>
        <html>
        <body>
          <table role="presentation">
            <tr>
              <td>
                <img src="https://cdn.example.com/hero.jpg" alt="Hero">
                <h1>\(title)</h1>
                <a href="https://example.com/cta">Reserve now</a>
              </td>
            </tr>
          </table>
        </body>
        </html>
        """
    }

    private func remoteImageHTML(title: String, imageURL: String) -> String {
        """
        <!DOCTYPE html>
        <html>
        <body>
          <img src="\(imageURL)" alt="Hero">
          <h1>\(title)</h1>
        </body>
        </html>
        """
    }

    private func rawMultipartAlternativeSource(plainText: String, html: String) -> String {
        """
        From: newsletter@example.com
        To: person@example.com
        Subject: Raw
        MIME-Version: 1.0
        Content-Type: multipart/alternative; boundary="raw-boundary"

        --raw-boundary
        Content-Type: text/plain; charset="UTF-8"

        \(plainText)

        --raw-boundary
        Content-Type: text/html; charset="UTF-8"

        \(html)

        --raw-boundary--
        """
    }

    private func klaviyoStyleRawMultipartAlternativeSource() -> String {
        """
        From: Flamingo Estate <newsletter@flamingoestate.example>
        To: person@example.com
        Subject: A bright note from Flamingo Estate
        MIME-Version: 1.0
        Content-Type: multipart/alternative; boundary="===============728914537882421=="

        --===============728914537882421==
        Content-Type: text/plain; charset="UTF-8"
        Content-Transfer-Encoding: quoted-printable

        Plain fallback should not appear in the original HTML.
        Roma Heirloom Tomato Candle

        --===============728914537882421==
        Content-Transfer-Encoding: quoted-printable
        Content-Type: text/html; charset="UTF-8"

        <!doctype html>
        <html>
        <body>
          <div style=3D"display:none;max-height:0;overflow:hidden;opacity:0;color:transparent;">
            A bright note from Flamingo Estate &zwnj;&nbsp;&zwnj;&nbsp;&zwnj;&nbsp;&zwnj;&nbsp;&zwnj;&nbsp;&zwnj;&nbsp;&zwnj;&nbsp;&zwnj;&nbsp;&zwnj;&nbsp;&zwnj;&nbsp;&zwnj;&nbsp;&zwnj;&nbsp;&zwnj;&nbsp;&zwnj;&nbsp;&zwnj;&nbsp;&zwnj;&nbsp;
          </div>
          <table role=3D"presentation" width=3D"100%">
            <tr>
              <td><img src=3D"https://d3k81ch9hvuctc.cloudfront.net/company/flamingo/header.gif" alt=3D"Flamingo Estate"></td>
            </tr>
            <tr>
              <td>
                <img src=3D"https://cdn.shopify.com/s/files/1/0000/products/tomato-candle.png?v=3D1712345678" alt=3D"Roma Heirloom Tomato Candle">
                <h1>Roma Heirloom Tomato Candle</h1>
                <p>Sun-warmed leaves, garden vines, and a green finish.</p>
              </td>
            </tr>
          </table>
        </body>
        </html>

        --===============728914537882421==--
        """
    }

    private func topoKlaviyoStyleRawMultipartAlternativeSource() -> String {
        """
        From: Topo Designs <updates@topodesigns.example>
        To: person@example.com
        Subject: A redacted Topo Designs dispatch
        MIME-Version: 1.0
        Content-Type: multipart/alternative; boundary="===============TOPODESIGNSREDACTED=="

        --===============TOPODESIGNSREDACTED==
        Content-Type: text/plain; charset=US-ASCII
        Content-Transfer-Encoding: 7bit

        Mountain Utility Pack
        Built for quick trips and daily carry.

        --===============TOPODESIGNSREDACTED==
        Content-Transfer-Encoding: quoted-printable
        Content-Type: text/html; charset=UTF-8

        <!doctype html>
        <html>
        <body>
          <div style=3D"display:none;max-height:0;overflow:hidden;opacity:0;color:transparent;width:0;">
            Hidden preheader content &zwnj;&nbsp;&zwnj;&nbsp;&zwnj;&nbsp;&zwnj;&nbsp;&zwnj;&nbsp;&zwnj;&nbsp;&zwnj;&nbsp;&zwnj;&nbsp;
          </div>
          <div style=3D"display:none;font-size:0;line-height:0;max-height:0;max-width:0;overflow:hidden;">
            HIDDEN_BLOCK_START \(String(repeating: "trail ", count: 80)) HIDDEN_BLOCK_END
          </div>
          <table role=3D"presentation" width=3D"100%">
            <tr>
              <td>
                <img src=3D"https://assets.example.test/topo/hero.jpg" alt=3D"Topo Designs Mountain Utility Pack">
                <h1>Mountain Utility Pack</h1>
                <p>Built for quick trips and daily carry.</p>
                <a href=3D"https://shop.example.test/products/mountain-utility-pack">Explore the pack</a>
              </td>
            </tr>
          </table>
          <img src=3D"https://tracking.example.test/open" width=3D"1" height=3D"1" alt=3D"">
        </body>
        </html>

        --===============TOPODESIGNSREDACTED==--
        """
    }

    private func makeLoader(
        renderedMessageCache: RenderedMessageCache = RenderedMessageCache(),
        remoteImageAttachmentFallback: HTMLRemoteImageAttachmentFallback = .shared
    ) -> OriginalEmailSourceLoader {
        OriginalEmailSourceLoader(
            canonicalContentLoader: CanonicalEmailContentLoader(
                contentHandler: contentHandler,
                recoveryService: recoveryService
            ),
            htmlContentLoader: HTMLContentLoader(
                contentHandler: contentHandler,
                sanitizer: .shared,
                remoteImageAttachmentFallback: remoteImageAttachmentFallback
            ),
            renderedMessageCache: renderedMessageCache
        )
    }
}

private actor PausingAccountTransitionCanonicalLoader: CanonicalEmailContentLoading {
    enum PausePoint: Equatable {
        case initialLoad
        case recovery
    }

    private let contentHandler: HTMLContentHandler
    private let pausePoint: PausePoint
    private var didReachPause = false
    private var isReleased = false
    private var pauseWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    init(contentHandler: HTMLContentHandler, pausePoint: PausePoint) {
        self.contentHandler = contentHandler
        self.pausePoint = pausePoint
    }

    func loadCanonicalEmailContent(
        messageId: String,
        bodyStorageURI _: String?,
        bodyText: String?,
        allowRecovery _: Bool
    ) async -> CanonicalEmailContent? {
        switch pausePoint {
        case .initialLoad:
            await pause()
            return saveCanonicalContent(
                messageId: messageId,
                bodyText: bodyText,
                expectedAccountGeneration: nil
            )
        case .recovery:
            return unusableCanonicalContent(bodyText: bodyText)
        }
    }

    func loadCanonicalEmailContent(
        messageId: String,
        bodyStorageURI _: String?,
        bodyText: String?,
        allowRecovery _: Bool,
        expectedAccountGeneration: HTMLContentAccountGeneration?
    ) async -> CanonicalEmailContent? {
        switch pausePoint {
        case .initialLoad:
            await pause()
            guard let expectedAccountGeneration else { return nil }
            return saveCanonicalContent(
                messageId: messageId,
                bodyText: bodyText,
                expectedAccountGeneration: expectedAccountGeneration
            )
        case .recovery:
            return unusableCanonicalContent(bodyText: bodyText)
        }
    }

    func recoverCanonicalEmailContent(
        messageId: String,
        bodyText: String?
    ) async -> CanonicalEmailContent? {
        guard pausePoint == .recovery else { return nil }
        await pause()
        return saveRecoveredContent(
            messageId: messageId,
            bodyText: bodyText,
            expectedAccountGeneration: nil
        )
    }

    func recoverCanonicalEmailContent(
        messageId: String,
        bodyText: String?,
        expectedAccountGeneration: HTMLContentAccountGeneration?
    ) async -> CanonicalEmailContent? {
        guard pausePoint == .recovery,
              let expectedAccountGeneration else {
            return nil
        }
        await pause()
        return saveRecoveredContent(
            messageId: messageId,
            bodyText: bodyText,
            expectedAccountGeneration: expectedAccountGeneration
        )
    }

    func waitForPause() async {
        guard !didReachPause else { return }
        await withCheckedContinuation { continuation in
            pauseWaiters.append(continuation)
        }
    }

    func release() {
        isReleased = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func pause() async {
        didReachPause = true
        let waiters = pauseWaiters
        pauseWaiters.removeAll()
        waiters.forEach { $0.resume() }

        guard !isReleased else { return }
        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    private func saveCanonicalContent(
        messageId: String,
        bodyText: String?,
        expectedAccountGeneration: HTMLContentAccountGeneration?
    ) -> CanonicalEmailContent? {
        let html = "<html><body>old canonical account content</body></html>"
        guard contentHandler.saveHTML(
            html,
            for: messageId,
            expectedGeneration: expectedAccountGeneration
        ) != nil else {
            return nil
        }
        return CanonicalEmailContent(
            html: html,
            plainText: bodyText,
            sourceKind: .html,
            sourceLocation: .rawSourceHTML
        )
    }

    private func unusableCanonicalContent(bodyText: String?) -> CanonicalEmailContent {
        CanonicalEmailContent(
            html: "<html><body></body></html>",
            plainText: bodyText,
            sourceKind: .html,
            sourceLocation: .messageFile
        )
    }

    private func saveRecoveredContent(
        messageId: String,
        bodyText: String?,
        expectedAccountGeneration: HTMLContentAccountGeneration?
    ) -> CanonicalEmailContent? {
        let html = "<html><body>old recovered account content</body></html>"
        guard contentHandler.saveHTML(
            html,
            for: messageId,
            expectedGeneration: expectedAccountGeneration
        ) != nil else {
            return nil
        }
        return CanonicalEmailContent(
            html: html,
            plainText: bodyText,
            sourceKind: .recoveredHTML,
            sourceLocation: .recoveredHTML
        )
    }
}

private final class MutableRecoveryService: HTMLContentRecovering, @unchecked Sendable {
    private let lock = NSLock()
    private let contentHandler: HTMLContentHandler
    private var htmlByMessageID: [String: String] = [:]
    private var recoveryRequests = 0

    init(contentHandler: HTMLContentHandler) {
        self.contentHandler = contentHandler
    }

    var recoveryRequestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return recoveryRequests
    }

    func setHTML(_ html: String, for messageId: String) {
        lock.lock()
        htmlByMessageID[messageId] = html
        lock.unlock()
    }

    func recoverHTMLContent(messageId: String) async -> String? {
        let html = recordRecoveryRequest(messageId: messageId)

        if let html {
            _ = contentHandler.saveHTML(html, for: messageId)
        }

        return html
    }

    private func recordRecoveryRequest(messageId: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        recoveryRequests += 1
        return htmlByMessageID[messageId]
    }
}

private final class DelayedRecoveryService: HTMLContentRecovering, @unchecked Sendable {
    private let stateQueue = DispatchQueue(label: "DelayedRecoveryService.state")
    private let contentHandler: HTMLContentHandler
    private let html: String?
    private let delayNanoseconds: UInt64
    private let onRecoveryStarted: (() -> Void)?
    private var recoveryRequests = 0

    init(
        contentHandler: HTMLContentHandler,
        html: String?,
        delayNanoseconds: UInt64,
        onRecoveryStarted: (() -> Void)? = nil
    ) {
        self.contentHandler = contentHandler
        self.html = html
        self.delayNanoseconds = delayNanoseconds
        self.onRecoveryStarted = onRecoveryStarted
    }

    var recoveryRequestCount: Int {
        stateQueue.sync { recoveryRequests }
    }

    func recoverHTMLContent(messageId: String) async -> String? {
        stateQueue.sync {
            recoveryRequests += 1
        }
        onRecoveryStarted?()

        try? await Task.sleep(nanoseconds: delayNanoseconds)

        if let html {
            _ = contentHandler.saveHTML(html, for: messageId)
        }

        return html
    }
}

private actor RequestRecorder {
    private(set) var methods: [String] = []
    var count: Int { methods.count }

    func record(_ request: URLRequest) {
        methods.append(request.httpMethod ?? "")
    }
}
