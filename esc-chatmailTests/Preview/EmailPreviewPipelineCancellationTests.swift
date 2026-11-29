import XCTest
@testable import esc_chatmail

/// A card load cancelled mid-producer answers nil and loads no fallback, and a memory warning
/// mid-load still yields the card (architecture review 2026-11, caching-memory#3,
/// chat-transcript-ui#5). `RenderedMessageCache` answers nil to a cancelled caller, which the
/// pipeline used to read as "no source" and answer with a whole fallback prepare nobody showed.
final class EmailPreviewPipelineCancellationTests: XCTestCase {
    private var directory: URL!
    private var handler: HTMLContentHandler!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("EmailPreviewPipelineCancellationTests-\(UUID().uuidString)", isDirectory: true)
        handler = HTMLContentHandler(messagesDirectory: directory)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        handler = nil
        directory = nil
        super.tearDown()
    }

    private static let newsletterHTML = """
    <!DOCTYPE html>
    <html>
    <body>
      <p>View in browser</p>
      <h1>Suites are open for spring stays</h1>
      <p>Reserve a quiet room overlooking the city garden.</p>
      <a href="https://example.com/reserve">Reserve now</a>
      <p>Manage Preferences</p>
      <p>Unsubscribe</p>
    </body>
    </html>
    """

    /// Rich HTML that makes no native card (forwarded), with an image the preview prepare
    /// resolves eagerly (a `file.force.com` attachment URL).
    private static let htmlCardHTML = """
    <!DOCTYPE html>
    <html>
    <body>
      <table role="presentation" width="100%">
        <tr><td><img src="https://acme.file.force.com/sfc/dist/version/download/hero" width="640" height="240" alt=""></td></tr>
        <tr><td><h1>Forwarded design proof</h1></td></tr>
        <tr><td><p>This rich HTML does not qualify for a native card.</p></td></tr>
      </table>
    </body>
    </html>
    """

    private static func newsletterRequest(messageId: String) -> EmailPreviewPipelineRequest {
        EmailPreviewPipelineRequest(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: "Suites are open for spring stays",
            cleanedSnippet: nil,
            senderName: "Reservations",
            senderEmail: "newsletter@example.com",
            subject: "Spring stays",
            isNewsletter: true,
            isForwardedEmail: false,
            cleanupMode: .none,
            isDarkMode: false
        )
    }

    private static func htmlCardRequest(messageId: String) -> EmailPreviewPipelineRequest {
        EmailPreviewPipelineRequest(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: "Forwarded design proof",
            cleanedSnippet: nil,
            senderName: "Designer",
            senderEmail: "designer@example.com",
            subject: "Fwd: Design proof",
            isNewsletter: false,
            isForwardedEmail: true,
            cleanupMode: .none,
            isDarkMode: false
        )
    }

    private func makePipeline(
        parsedEmailProvider: any ParsedEmailProviding = ParsedEmailProvider(),
        requestExecutor: @escaping HTMLRemoteImageAttachmentFallback.RequestExecutor = { _ in
            throw URLError(.unsupportedURL)
        },
        cache: RenderedMessageCache = RenderedMessageCache(producerCancellationGraceNanoseconds: 0),
        fallbacks: FallbackCounter
    ) -> EmailPreviewPipeline {
        let htmlLoader = HTMLContentLoader(
            contentHandler: handler,
            sanitizer: .shared,
            remoteImageAttachmentFallback: HTMLRemoteImageAttachmentFallback(
                requestExecutor: requestExecutor,
                previewEagerResolutionTimeout: 10
            ),
            recoveryService: CancellationTestsNoRecovery()
        )
        return EmailPreviewPipeline(
            previewSourceLoader: EmailPreviewSourceLoader(
                htmlContentLoader: htmlLoader,
                parsedEmailProvider: parsedEmailProvider,
                renderedMessageCache: cache
            ),
            htmlContentLoader: htmlLoader,
            renderedMessageCache: cache,
            fallbackWillLoad: { fallbacks.increment() }
        )
    }

    /// The load is cancelled while its preview source is parsed (its row left the screen): it
    /// answers nil, and loads no fallback. Before, the cancelled load's nil source took the
    /// fallback, and the card became the generic HTML snapshot.
    ///
    /// Revert-check: dropping the `Task.isCancelled` guard before `loadPreview`'s fallback in
    /// `EmailPreviewPipeline` fails this (the answer is `.html` and the fallback ran).
    func testLoadPreview_cancelledWhileItsSourceLoads_answersNilAndLoadsNoFallback() async {
        let parsed = GatedParsedEmailProvider()
        let fallbacks = FallbackCounter()
        let pipeline = makePipeline(parsedEmailProvider: parsed, fallbacks: fallbacks)
        let messageId = "cancelled-source-\(UUID().uuidString)"
        _ = handler.saveHTML(Self.newsletterHTML, for: messageId)

        let load = Task { await pipeline.loadPreview(request: Self.newsletterRequest(messageId: messageId)) }
        await parsed.waitUntilStarted()
        load.cancel()
        try? await Task.sleep(nanoseconds: 200_000_000)
        await parsed.release()
        let answered = await load.value

        XCTAssertNil(answered)
        XCTAssertEqual(fallbacks.count, 0, "A cancelled load ran the fallback preview")
    }

    /// The load is cancelled while its card's preview HTML is prepared: the render-model
    /// producer it started is cancelled with it, and loads no fallback, whose result nobody
    /// would see (the cache discards a cancelled producer's value).
    ///
    /// Revert-check: dropping the `Task.isCancelled` guard before `buildPreview`'s fallback
    /// after `wrappedPreviewHTML` fails this. HONEST SCOPE: the load answers nil either way, so
    /// only the fallback's count shows it.
    func testLoadPreview_cancelledWhileItsPreviewHTMLIsPrepared_loadsNoFallback() async {
        let gate = ImageRequestGate()
        let fallbacks = FallbackCounter()
        let pipeline = makePipeline(requestExecutor: gate.execute, fallbacks: fallbacks)
        let messageId = "cancelled-html-card-\(UUID().uuidString)"
        _ = handler.saveHTML(Self.htmlCardHTML, for: messageId)

        let load = Task { await pipeline.loadPreview(request: Self.htmlCardRequest(messageId: messageId)) }
        let started = await gate.waitUntilRequested()
        XCTAssertTrue(started, "Precondition: the preview prepare asked for the image")
        load.cancel()
        try? await Task.sleep(nanoseconds: 200_000_000)
        gate.release()
        let answered = await load.value
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertNil(answered)
        XCTAssertEqual(fallbacks.count, 0, "A cancelled render-model producer ran the fallback preview")
    }

    /// A load cancelled while its source loads, whose source producer finishes within the grace
    /// (so the source is stored and the cancelled load is handed it), goes no further: no
    /// render-model stage, which for an `.html` card is a whole preview prepare with eager image
    /// resolution.
    ///
    /// Revert-check: dropping the `Task.isCancelled` guard after `loadPreviewSource` in
    /// `EmailPreviewPipeline.loadPreview` fails this (the prepare asks for the image).
    func testLoadPreview_cancelledWhoseSourceArrivesWithinTheGrace_preparesNothing() async {
        let parsed = GatedParsedEmailProvider()
        let images = ImageRequestGate()
        let fallbacks = FallbackCounter()
        let pipeline = makePipeline(
            parsedEmailProvider: parsed,
            requestExecutor: images.execute,
            cache: RenderedMessageCache(producerCancellationGraceNanoseconds: 2_000_000_000),
            fallbacks: fallbacks
        )
        let messageId = "cancelled-in-grace-\(UUID().uuidString)"
        _ = handler.saveHTML(Self.htmlCardHTML, for: messageId)

        let load = Task { await pipeline.loadPreview(request: Self.htmlCardRequest(messageId: messageId)) }
        await parsed.waitUntilStarted()
        load.cancel()
        await parsed.release()
        let answered = await load.value
        let requested = await images.waitUntilRequested(timeout: 0.5)
        images.release()

        XCTAssertNil(answered)
        XCTAssertFalse(requested, "The cancelled load prepared the card's preview")
        XCTAssertEqual(fallbacks.count, 0)
    }

    /// A memory warning while the card's source is parsed still yields the card: the warning
    /// removes what is stored and leaves the producer running.
    ///
    /// Revert-check: `cancelAllInFlight()` in `RenderedMessageCache.handleMemoryWarning` fails
    /// this (the card became the generic HTML snapshot).
    func testLoadPreview_memoryWarningMidLoad_stillYieldsTheNewsletterCard() async {
        let parsed = GatedParsedEmailProvider()
        let fallbacks = FallbackCounter()
        let cache = RenderedMessageCache(producerCancellationGraceNanoseconds: 0)
        let pipeline = makePipeline(parsedEmailProvider: parsed, cache: cache, fallbacks: fallbacks)
        let messageId = "memory-warning-\(UUID().uuidString)"
        _ = handler.saveHTML(Self.newsletterHTML, for: messageId)

        let load = Task { await pipeline.loadPreview(request: Self.newsletterRequest(messageId: messageId)) }
        await parsed.waitUntilStarted()
        await cache.handleMemoryWarning()
        await parsed.release()
        let answered = await load.value

        guard case .newsletter? = answered else {
            return XCTFail("Expected the newsletter card, got \(String(describing: answered))")
        }
        XCTAssertEqual(fallbacks.count, 0)
    }
}

/// Counts the pipeline's fallback loads. `@unchecked Sendable`: `lock` guards `value`.
private final class FallbackCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int {
        lock.withLock { value }
    }

    func increment() {
        lock.withLock { value += 1 }
    }
}

/// Holds every image request until the test releases them, then answers 404.
/// `@unchecked Sendable`: `lock` guards `requested` and `released`; continuations are resumed
/// outside it.
private final class ImageRequestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var requested = false
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var execute: HTMLRemoteImageAttachmentFallback.RequestExecutor {
        { [self] request in
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                requested = true
                if released {
                    lock.unlock()
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                    lock.unlock()
                }
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (Data(), response)
        }
    }

    func waitUntilRequested(timeout: TimeInterval = 5) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if lock.withLock({ requested }) { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return lock.withLock { requested }
    }

    func release() {
        lock.lock()
        released = true
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        pending.forEach { $0.resume() }
    }
}

private struct CancellationTestsNoRecovery: HTMLContentRecovering {
    func recoverHTMLContent(messageId: String) async -> String? {
        nil
    }
}

/// Parses as the real provider does, after a release the test gives.
private actor GatedParsedEmailProvider: ParsedEmailProviding {
    private var started = false
    private var released = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func parsedEmail(
        messageId: String,
        sourceSignature: String,
        canonicalHTML: String,
        includeRenderQuality: Bool,
        includePreviewImages: Bool
    ) async -> ParsedEmail? {
        started = true
        let waiters = startWaiters
        startWaiters = []
        waiters.forEach { $0.resume() }
        if !released {
            await withCheckedContinuation { releaseWaiters.append($0) }
        }
        return try? ParsedEmail.parse(
            messageId: messageId,
            sourceSignature: sourceSignature,
            canonicalHTML: canonicalHTML,
            includeRenderQuality: includeRenderQuality,
            includePreviewImages: includePreviewImages
        )
    }

    func invalidate(messageId: String) async {}

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters = []
        waiters.forEach { $0.resume() }
    }
}
