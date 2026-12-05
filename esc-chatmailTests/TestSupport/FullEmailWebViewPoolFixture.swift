import WebKit
import XCTest
@testable import esc_chatmail

/// A `FullEmailWebViewManager` whose pool entries are made the one way the app makes them
/// (architecture review 2026-11, `web-content-rendering#6`, step 3): the email is saved to a
/// messages directory of the fixture's own and warmed, which prepares its payload and builds no
/// web view, and a reader's web view is then handed over as a reader that rendered it live closes
/// (`adoptClosedReaderWebView`). Until that step the pool tests made their entries with the
/// explicit-open prepaint or a warm given a width, which built an off-screen view the app no
/// longer builds.
///
/// Call `remove()` in the test's teardown, or a `defer`: it clears the manager and deletes the
/// directory.
@MainActor
final class FullEmailWebViewPoolFixture {
    /// One email, warmed: what the next open's `preparedOpenArtifact` hands the reader.
    struct Prepared {
        let messageId: String
        let request: OriginalEmailWarmRequest
        /// The wrapped HTML the reader displays, which the hand-over must match.
        let html: String
        let sourceSignature: String
        let message: Message?
    }

    let messagesDirectory: URL
    let contentHandler: HTMLContentHandler
    let manager: FullEmailWebViewManager

    /// The event sources listen to centers of their own unless a test passes one, so nothing
    /// posted in the test host reaches this manager (a memory warning or a background
    /// notification there would release the pool under the test).
    init(
        capacity: Int = 4,
        memoryPressureEventSource: MemoryPressureEventSource? = nil,
        backgroundEventSource: AppBackgroundEventSource? = nil,
        networkRules: EmailWebContentNetworkRules? = nil,
        idleSleep: @escaping @Sendable () async -> Bool = { await Task.sleepUnlessCancelled(nanoseconds: 120_000_000_000) }
    ) {
        messagesDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "FullEmailWebViewPoolFixture-\(UUID().uuidString)"
        )
        contentHandler = HTMLContentHandler(messagesDirectory: messagesDirectory)
        #if os(iOS)
        let memoryPressure = memoryPressureEventSource
            ?? MemoryPressureEventSource(notificationCenter: NotificationCenter())
        let background = backgroundEventSource
            ?? AppBackgroundEventSource(notificationCenter: NotificationCenter())
        #else
        let memoryPressure = memoryPressureEventSource ?? MemoryPressureEventSource()
        let background = backgroundEventSource ?? AppBackgroundEventSource()
        #endif
        manager = FullEmailWebViewManager(
            capacity: capacity,
            loader: Self.makeLoader(contentHandler: contentHandler),
            memoryPressureEventSource: memoryPressure,
            backgroundEventSource: background,
            networkRules: networkRules,
            idleSleep: idleSleep
        )
    }

    func remove() {
        manager.clear()
        manager.closeHostForTesting()
        try? FileManager.default.removeItem(at: messagesDirectory)
    }

    /// Saves `html` as the message's body and warms it, as a chat row on screen does.
    func prepare(
        messageId: String = "pool-\(UUID().uuidString)",
        html: String,
        message: Message? = nil
    ) async throws -> Prepared {
        _ = contentHandler.saveHTML(html, for: messageId)
        let request = OriginalEmailWarmRequest(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: "Body \(messageId)",
            senderEmail: "sender@example.com",
            subject: "Subject"
        )
        await manager.warm(request: request, message: message)
        let prepared = try XCTUnwrap(
            manager.preparedOpenArtifact(request: request, message: message, width: 390),
            "Precondition: the warm prepared the payload"
        )
        guard case .html(let wrapped) = prepared.artifact.body else {
            throw XCTSkip("Expected an HTML artifact")
        }
        return Prepared(
            messageId: messageId,
            request: request,
            html: wrapped,
            sourceSignature: prepared.artifact.sourceSignature,
            message: message
        )
    }

    /// A reader's web view, made with the configuration the reader uses, the private-network rule
    /// list included.
    func makeReaderWebView(
        width: CGFloat = 390,
        networkRules: EmailWebContentNetworkRules? = nil
    ) -> LayoutAwareWKWebView {
        LayoutAwareWKWebView(
            frame: CGRect(x: 0, y: 0, width: width, height: 600),
            configuration: FullInteractiveEmailWebView.makeConfiguration(
                cidHandler: CIDSchemeHandler(message: nil),
                networkRules: networkRules ?? .shared
            )
        )
    }

    /// Hands `webView` (a new reader view where nil) over for `prepared`, and fails the test
    /// where the pool refuses it. With `loadingContent`, the view first loads the wrapped HTML
    /// and is handed over only once its body holds `loadingContent`, as a reader that rendered
    /// it live would: for a test that reads what the pooled view shows.
    @discardableResult
    func handOver(
        _ prepared: Prepared,
        webView: LayoutAwareWKWebView? = nil,
        width: CGFloat = 390,
        loadingContent: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> LayoutAwareWKWebView {
        let view = webView ?? makeReaderWebView(width: width)
        if let loadingContent {
            view.loadHTMLString(prepared.html, baseURL: nil)
            try await Self.waitForBody(of: view, toContain: loadingContent, file: file, line: line)
        }
        XCTAssertTrue(
            offerHandOver(prepared, webView: view, width: width),
            "Precondition: the pool keeps the reader's view",
            file: file,
            line: line
        )
        return view
    }

    /// Whether the pool keeps `webView` for `prepared`, asserting nothing: for a test of a refusal.
    func offerHandOver(_ prepared: Prepared, webView: LayoutAwareWKWebView, width: CGFloat = 390) -> Bool {
        manager.adoptClosedReaderWebView(
            messageId: prepared.messageId,
            sourceSignature: prepared.sourceSignature,
            wrappedHTML: prepared.html,
            message: prepared.message,
            width: width,
            webView: webView,
            cidHandler: CIDSchemeHandler(message: prepared.message)
        )
    }

    /// The next open's checkout of `prepared`.
    func checkout(_ prepared: Prepared, width: CGFloat = 390) -> FullEmailWebViewManager.Checkout? {
        manager.checkout(
            messageId: prepared.messageId,
            sourceSignature: prepared.sourceSignature,
            wrappedHTML: prepared.html,
            message: prepared.message,
            width: width
        )
    }

    static func waitForBody(
        of webView: WKWebView,
        toContain text: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let deadline = Date().addingTimeInterval(10)
        repeat {
            if let value = try? await webView.evaluateJavaScript("document.body.innerText"),
               let body = value as? String,
               body.contains(text) {
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        } while Date() < deadline
        XCTFail("Timed out waiting for the reader view to show \(text)", file: file, line: line)
    }

    private static func makeLoader(contentHandler: HTMLContentHandler) -> OriginalEmailSourceLoader {
        let recoveryService = PoolFixtureNoRecovery()
        return OriginalEmailSourceLoader(
            canonicalContentLoader: CanonicalEmailContentLoader(
                contentHandler: contentHandler,
                recoveryService: recoveryService
            ),
            htmlContentLoader: HTMLContentLoader(
                contentHandler: contentHandler,
                sanitizer: .shared,
                remoteImageAttachmentFallback: HTMLRemoteImageAttachmentFallback(
                    requestExecutor: { _ in throw URLError(.unsupportedURL) }
                ),
                recoveryService: recoveryService
            ),
            renderedMessageCache: RenderedMessageCache()
        )
    }
}

/// Recovers nothing: the fixture's emails are only the HTML saved to its own directory.
private struct PoolFixtureNoRecovery: HTMLContentRecovering {
    func recoverHTMLContent(messageId: String) async -> String? {
        nil
    }
}
