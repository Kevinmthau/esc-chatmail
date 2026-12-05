#if os(iOS)
import UIKit
#endif
import WebKit
import XCTest
@testable import esc_chatmail

/// `FullEmailWebViewManager.adoptClosedReaderWebView` (architecture review 2026-11,
/// `web-content-rendering#2`, step 4): the web view of a reader that rendered live is kept as it
/// closes, and the next open of the same email checks it out, so the open itself renders nothing
/// off screen. The pool keeps it only where it would have made such a view itself.
@MainActor
final class FullEmailWebViewManagerReaderHandOverTests: XCTestCase {
    private var messagesDirectory: URL!
    private var contentHandler: HTMLContentHandler!

    override func setUp() {
        super.setUp()
        messagesDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "FullEmailWebViewManagerReaderHandOverTests-\(UUID().uuidString)"
        )
        contentHandler = HTMLContentHandler(messagesDirectory: messagesDirectory)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: messagesDirectory)
        super.tearDown()
    }

    /// Revert-check: dropping `entry.didFinishInitialLoad = true` from `adoptClosedReaderWebView`
    /// makes the next checkout miss as `still_warming` and fails this.
    func testClosedReaderView_isTheNextOpensCheckout() async throws {
        let fixture = try await makeFixture()
        defer { fixture.manager.clear() }
        let webView = makeReaderWebView()
        XCTAssertEqual(
            fixture.manager.preparedOpenArtifact(request: fixture.request, message: nil, width: 390)?.checkoutAvailability,
            .warming,
            "Before: nothing to adopt"
        )

        XCTAssertTrue(fixture.handOver(webView))

        XCTAssertEqual(
            fixture.manager.preparedOpenArtifact(request: fixture.request, message: nil, width: 390)?.checkoutAvailability,
            .ready
        )

        XCTAssertTrue(fixture.manager.isWarmedForTesting(messageId: fixture.messageId))
        XCTAssertTrue(fixture.manager.webViewForTesting(messageId: fixture.messageId) === webView)
        let checkout = fixture.manager.checkout(
            messageId: fixture.messageId,
            sourceSignature: fixture.sourceSignature,
            wrappedHTML: fixture.html,
            message: nil,
            width: 390
        )
        XCTAssertTrue(checkout?.webView === webView)
    }

    /// A reader view the private-network rule list is not on is refused once the list is ready
    /// (the test host's shared list is): kept, it would never be handed out and would hold a
    /// WebContent process for nothing. A view with the list is kept and is the next checkout,
    /// which also needs the entry to record that the list is on it.
    ///
    /// Revert-check: dropping the rule-list guard from `adoptClosedReaderWebView` fails the
    /// refusal; dropping `entry.hasNetworkRules = hasNetworkRules` fails the checkout (each run
    /// alone).
    func testHandOver_followsThePrivateNetworkRuleList() async throws {
        XCTAssertEqual(EmailWebContentNetworkRules.shared.state, .ready, "Precondition: the shared list compiled")
        let fixture = try await makeFixture()
        defer { fixture.manager.clear() }
        let withoutTheList = LayoutAwareWKWebView(
            frame: CGRect(x: 0, y: 0, width: 390, height: 600),
            configuration: WKWebViewConfiguration()
        )

        XCTAssertFalse(fixture.handOver(withoutTheList))
        XCTAssertFalse(fixture.manager.hasPrerenderedWebViewEntryForTesting(messageId: fixture.messageId))

        let withTheList = makeReaderWebView()
        XCTAssertTrue(fixture.handOver(withTheList))
        let checkout = fixture.manager.checkout(
            messageId: fixture.messageId,
            sourceSignature: fixture.sourceSignature,
            wrappedHTML: fixture.html,
            message: nil,
            width: 390
        )
        XCTAssertTrue(checkout?.webView === withTheList)
    }

    /// Refused where the next open could not adopt it: no prepared payload, a payload for other
    /// HTML or another source, no width, or the message's entry already checked out.
    ///
    /// Revert-check: dropping `prepared.payload.html == wrappedHTML` from the guard fails the
    /// other-HTML case.
    func testHandOver_isRefusedWhereTheNextOpenCouldNotAdoptIt() async throws {
        let fixture = try await makeFixture()
        defer { fixture.manager.clear() }

        XCTAssertFalse(fixture.handOver(makeReaderWebView(), messageId: "not-warmed-\(UUID().uuidString)"))
        XCTAssertFalse(fixture.handOver(makeReaderWebView(), wrappedHTML: fixture.html + "<!-- other -->"))
        XCTAssertFalse(fixture.handOver(makeReaderWebView(), sourceSignature: "sha256:other"))
        XCTAssertFalse(fixture.handOver(makeReaderWebView(), width: 0))
        XCTAssertFalse(fixture.manager.hasPrerenderedWebViewEntryForTesting(messageId: fixture.messageId))

        let first = makeReaderWebView()
        XCTAssertTrue(fixture.handOver(first))
        XCTAssertNotNil(fixture.manager.checkout(
            messageId: fixture.messageId,
            sourceSignature: fixture.sourceSignature,
            wrappedHTML: fixture.html,
            message: nil,
            width: 390
        ))
        let second = makeReaderWebView()
        XCTAssertFalse(fixture.handOver(second), "A checked-out entry is the reader's")
        XCTAssertTrue(fixture.manager.webViewForTesting(messageId: fixture.messageId) === first)
    }

    /// An idle entry for the message, an earlier reader's at another width, is replaced, and torn
    /// down as an eviction would.
    ///
    /// Revert-check: dropping `teardown(existing)` from `adoptClosedReaderWebView` leaves the
    /// replaced view its delegate and fails this.
    func testHandOver_replacesAnIdleEntryOfTheMessage() async throws {
        let fixture = try await makeFixture()
        defer { fixture.manager.clear() }
        let pooled = makeReaderWebView()
        XCTAssertTrue(fixture.handOver(pooled), "Precondition: the first reader's view is kept")
        XCTAssertNotNil(pooled.navigationDelegate, "Precondition: the pool's delegate is set")
        let reader = makeReaderWebView(width: 412)

        XCTAssertTrue(fixture.handOver(reader, width: 412))

        XCTAssertTrue(fixture.manager.webViewForTesting(messageId: fixture.messageId) === reader)
        XCTAssertNil(pooled.navigationDelegate, "The replaced view was torn down")
    }

    /// A closed account keeps no reader's view.
    func testHandOver_isRefusedWhileAccountWorkIsClosed() async throws {
        let fixture = try await makeFixture()
        addTeardownBlock { @MainActor in
            FullEmailReaderAccountBoundaryRegistry.shared.reopenAccountWork()
        }
        await fixture.manager.clearForAccountTransition()

        XCTAssertFalse(fixture.handOver(makeReaderWebView()))
        fixture.manager.reopenAccountWork()
    }

    #if os(iOS)
    /// In the background on iOS the pool keeps no reader's view: the background released every
    /// idle one, and one kept after it would hold its WebContent process for the whole suspension.
    /// Back in the foreground it is kept again.
    ///
    /// Revert-check: dropping `!isAppInBackground` from `adoptClosedReaderWebView`'s guard fails
    /// this.
    func testHandOver_isRefusedWhileTheAppIsInTheBackground() async throws {
        let center = NotificationCenter()
        let fixture = try await makeFixture(
            backgroundEventSource: AppBackgroundEventSource(notificationCenter: center)
        )
        defer { fixture.manager.clear() }

        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertFalse(fixture.handOver(makeReaderWebView()))
        XCTAssertFalse(fixture.manager.hasPrerenderedWebViewEntryForTesting(messageId: fixture.messageId))

        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        XCTAssertTrue(fixture.handOver(makeReaderWebView()), "Control: in the foreground it is kept")
    }
    #endif

    /// A remote-image fallback for the message drops the kept view and builds none: the fallback's
    /// re-warm is a warm, and no warm renders the email off screen, which would fetch its remote
    /// images while nobody looks. The payload is prepared again.
    ///
    /// HONEST SCOPE: no warm can build a view since `web-content-rendering#6`'s step 3 took the
    /// width out of `warm`, so the absence pins that structure, and it is read over a bounded
    /// window. Dropping `removeEntry(messageId:)` from `handleRemoteImageFallbackDidWarm` fails it.
    func testRemoteImageFallback_afterAHandOver_dropsTheKeptViewAndBuildsNone() async throws {
        let fixture = try await makeFixture()
        defer { fixture.manager.clear() }
        let reader = makeReaderWebView()
        XCTAssertTrue(fixture.handOver(reader))

        NotificationCenter.default.post(
            name: HTMLContentLoader.remoteImageAttachmentFallbackDidWarmNotification,
            object: nil,
            userInfo: [HTMLContentLoader.remoteImageAttachmentFallbackMessageIdUserInfoKey: fixture.messageId]
        )
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline,
              fixture.manager.hasPrerenderedWebViewEntryForTesting(messageId: fixture.messageId)
                || !fixture.manager.hasPreparedPayloadForTesting(messageId: fixture.messageId)
                || fixture.manager.activeWarmOperationCountForTesting > 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertTrue(fixture.manager.hasPreparedPayloadForTesting(messageId: fixture.messageId), "The payload is prepared again")
        XCTAssertFalse(fixture.manager.hasPrerenderedWebViewEntryForTesting(messageId: fixture.messageId))
        XCTAssertNil(reader.navigationDelegate, "The kept view was torn down")
    }

    #if os(iOS)
    /// A downloaded CID that WebKit already drew cannot interrupt an outstanding paint check,
    /// reset a reader's scroll, or make the next open discard this same rendered view.
    func testHandOver_afterAServedChange_keepsPaintScrollAndTheNextCheckout() async throws {
        let id = "reader-test@example.com"
        let source = "<html><body><p>Reader</p><img src='cid:\(id)'><p style='height:3000px'>Long email</p></body></html>"
        let fixture = try await makeFixture(html: source)
        defer { fixture.manager.clear() }
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let message = MessageBuilder().withId(fixture.messageId).withAttachments().build(in: context)
        let attachment = AttachmentBuilder().withId("reader-image").withFilename("image.png")
            .withMimeType("image/png").withContentId(id).queued().forMessage(message).build(in: context)
        try context.save()
        let bytes = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).pngData { r in
            UIColor.blue.setFill()
            r.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        let handler = CIDSchemeHandler(
            message: message,
            localResources: [.init(contentID: id, localURL: "fixture", mimeType: "image/png")],
            loadData: { _ in bytes }
        )
        var paints = 0
        let reader = FullEmailReaderWebView(
            htmlContent: fixture.html, sourceSignature: fixture.sourceSignature, readerWidth: 390,
            message: message, webViewAdoptionProvider: fixture.manager, onLoadFinished: { paints += 1 }
        )
        let held = HeldCIDPaint()
        let coordinator = FullEmailReaderWebView.Coordinator(reader, paintConfirmer: held)
        coordinator.cidHandler = handler
        let webView = LayoutAwareWKWebView(
            frame: CGRect(x: 0, y: 0, width: 390, height: 600),
            configuration: FullInteractiveEmailWebView.makeConfiguration(cidHandler: handler)
        )
        let window = try makeTestHostWindow()
        window.rootViewController = UIViewController()
        window.rootViewController?.view.addSubview(webView)
        window.isHidden = false
        defer { window.isHidden = true }
        webView.navigationDelegate = coordinator
        coordinator.observeAttachmentAvailabilityChanges(reloading: webView)
        coordinator.loadContentIfReady(in: webView)
        let deadline = ContinuousClock.now + .seconds(15)
        while (held.completion == nil || !handler.servedContentIDs.contains(id)) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let confirm = try XCTUnwrap(held.completion)
        // JavaScript can report 200 while the native scroll view is still at
        // the top. Wait for each presentation before changing the attachment.
        _ = try await webView.takeSnapshot(configuration: nil)
        _ = try await webView.evaluateJavaScript("window.scrollTo(0, 200); true")
        _ = try await webView.takeSnapshot(configuration: nil)
        let offset = try await webView.evaluateJavaScript("window.scrollY") as? NSNumber
        XCTAssertEqual(try XCTUnwrap(offset).intValue, 200)
        let scrollView = webView.scrollView
        let nativeY = scrollView.contentOffset.y
        XCTAssertGreaterThan(nativeY + scrollView.adjustedContentInset.top, 0)
        attachment.state = .downloaded
        try context.save()
        XCTAssertFalse(coordinator.needsReload)
        confirm(true)
        XCTAssertEqual(paints, 1)
        let after = try await webView.evaluateJavaScript("window.scrollY") as? NSNumber
        XCTAssertEqual(after, offset)
        XCTAssertEqual(scrollView.contentOffset.y, nativeY, accuracy: 1)
        FullEmailReaderWebView.dismantleUIView(webView, coordinator: coordinator)
        let checkout = fixture.manager.checkout(
            messageId: fixture.messageId, sourceSignature: fixture.sourceSignature, wrappedHTML: fixture.html,
            message: message, width: 390
        )
        XCTAssertTrue(checkout?.webView === webView)
    }

    private final class HeldCIDPaint: FullEmailReaderPaintConfirming {
        var completion: ((Bool) -> Void)?

        func confirmPaint(in webView: WKWebView, completion: @escaping (Bool) -> Void) {
            self.completion = completion
        }
    }
    #endif

    // MARK: - Fixtures

    private struct Fixture {
        let manager: FullEmailWebViewManager
        let messageId: String
        let request: OriginalEmailWarmRequest
        let html: String
        let sourceSignature: String

        @MainActor
        func handOver(
            _ webView: LayoutAwareWKWebView,
            messageId: String? = nil,
            sourceSignature: String? = nil,
            wrappedHTML: String? = nil,
            width: CGFloat = 390
        ) -> Bool {
            manager.adoptClosedReaderWebView(
                messageId: messageId ?? self.messageId,
                sourceSignature: sourceSignature ?? self.sourceSignature,
                wrappedHTML: wrappedHTML ?? html,
                message: nil,
                width: width,
                webView: webView,
                cidHandler: CIDSchemeHandler(message: nil)
            )
        }
    }

    /// The event sources listen to centers of their own, so nothing posted in the test host
    /// reaches this manager (a memory warning or a background notification there would release
    /// the pool under the test). The Mac's take no center: its background source delivers
    /// nothing, and its memory-pressure source is a dispatch source no test can raise.
    private func makeManager(backgroundEventSource: AppBackgroundEventSource? = nil) -> FullEmailWebViewManager {
        #if os(iOS)
        FullEmailWebViewManager(
            loader: makeLoader(),
            memoryPressureEventSource: MemoryPressureEventSource(notificationCenter: NotificationCenter()),
            backgroundEventSource: backgroundEventSource ?? AppBackgroundEventSource(notificationCenter: NotificationCenter())
        )
        #else
        FullEmailWebViewManager(loader: makeLoader())
        #endif
    }

    /// A manager holding a prepared payload for one message, as a visible row's warm leaves it.
    private func makeFixture(
        backgroundEventSource: AppBackgroundEventSource? = nil,
        html: String = "<!DOCTYPE html><html><body><h1>Hand over</h1><p>Reader content.</p></body></html>"
    ) async throws -> Fixture {
        let messageId = "hand-over-\(UUID().uuidString)"
        _ = contentHandler.saveHTML(html, for: messageId)
        let request = OriginalEmailWarmRequest(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: "Body \(messageId)",
            senderEmail: "sender@example.com",
            subject: "Subject"
        )
        let manager = makeManager(backgroundEventSource: backgroundEventSource)
        await manager.warm(request: request, message: nil)
        let prepared = try XCTUnwrap(manager.preparedOpenArtifact(request: request, message: nil, width: 390))
        guard case .html(let html) = prepared.artifact.body else {
            throw XCTSkip("Expected an HTML artifact")
        }
        XCTAssertFalse(manager.hasPrerenderedWebViewEntryForTesting(messageId: messageId), "Precondition")
        return Fixture(
            manager: manager,
            messageId: messageId,
            request: request,
            html: html,
            sourceSignature: prepared.artifact.sourceSignature
        )
    }

    private func makeReaderWebView(width: CGFloat = 390) -> LayoutAwareWKWebView {
        LayoutAwareWKWebView(
            frame: CGRect(x: 0, y: 0, width: width, height: 600),
            configuration: FullInteractiveEmailWebView.makeConfiguration(cidHandler: CIDSchemeHandler(message: nil))
        )
    }

    private func makeLoader() -> OriginalEmailSourceLoader {
        let recoveryService = HandOverNoRecovery()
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

/// Recovers nothing: these tests use only HTML saved to their own directory.
private struct HandOverNoRecovery: HTMLContentRecovering {
    func recoverHTMLContent(messageId: String) async -> String? {
        nil
    }
}
