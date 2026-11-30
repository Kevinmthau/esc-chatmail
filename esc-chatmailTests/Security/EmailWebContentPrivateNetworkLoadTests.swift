#if os(iOS)
import UIKit
import WebKit
import XCTest
@testable import esc_chatmail

/// Email HTML naming a loopback host reaches it through no production web view
/// (architecture review 2026-11, `security-privacy#2`, `web-content-rendering#5`). Each test loads
/// one page into one kind of web view, as the app makes and drives it, and counts the connections a
/// listener on 127.0.0.1 received: an `<img>`, a CSS `url()`, an `@font-face` in use, a video
/// poster, `localhost` and `2130706433` (127.0.0.1 as an integer), all at the listener's port. The
/// control test loads the same page with no rule list and must see connections, so a zero below
/// is the list's doing and not the page's.
///
/// iOS only: a Mac test host may not listen without the network-server entitlement.
///
/// HONEST SCOPE: absence is read after the document finished and a further settle of
/// `settleNanoseconds`; a load WebKit starts later than that would not be seen.
@MainActor
final class EmailWebContentPrivateNetworkLoadTests: XCTestCase {
    private var recorder: LoopbackConnectionRecorder!
    private var rules: EmailWebContentNetworkRules!
    private var window: UIWindow!
    private let settleNanoseconds: UInt64 = 1_500_000_000

    override func setUp() async throws {
        try await super.setUp()
        recorder = try LoopbackConnectionRecorder()
        try recorder.start()
        rules = EmailWebContentNetworkRules(
            compile: EmailWebContentNetworkRules.storeCompiler(makeStore: EmailWebContentNetworkRules.temporaryStore)
        )
        let permitted = await rules.waitUntilLoadingPermitted(timeoutNanoseconds: 10_000_000_000)
        XCTAssertTrue(permitted)
        XCTAssertEqual(rules.state, .ready, "Precondition: the production rules compiled")
        window = try makeTestHostWindow()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.isHidden = false
    }

    override func tearDown() async throws {
        recorder.stop()
        window.isHidden = true
        window = nil
        try await super.tearDown()
    }

    private var page: String {
        let port = recorder.port
        return """
        <!DOCTYPE html>
        <html><head><style>
        @font-face { font-family: probe; src: url(http://127.0.0.1:\(port)/font.woff); }
        .bg { background-image: url(http://127.0.0.1:\(port)/css.png); width: 20px; height: 20px; }
        </style></head><body>
        <p style="font-family: probe">Hello</p>
        <div class="bg"></div>
        <img src="http://127.0.0.1:\(port)/img.png" width="20" height="20">
        <img src="http://localhost:\(port)/localhost.png" width="20" height="20">
        <img src="http://2130706433:\(port)/integer.png" width="20" height="20">
        <video poster="http://127.0.0.1:\(port)/poster.png" width="20" height="20"></video>
        </body></html>
        """
    }

    private func neverCompilingRules() -> EmailWebContentNetworkRules {
        EmailWebContentNetworkRules(compile: { _, _, _ in })
    }

    private func makeHostedWebView(configuration: WKWebViewConfiguration) -> LayoutAwareWKWebView {
        let webView = LayoutAwareWKWebView(
            frame: CGRect(x: 0, y: 0, width: 390, height: 600),
            configuration: configuration
        )
        window.addSubview(webView)
        addTeardownBlock { @MainActor in
            webView.stopLoading()
            webView.navigationDelegate = nil
            webView.removeFromSuperview()
        }
        return webView
    }

    /// Waits (bounded) for the document to have loaded, then the settle, then asserts the listener
    /// heard nothing.
    private func assertNoLoopbackConnection(
        after webView: WKWebView,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        try await waitForCompleteDocument(in: webView, file: file, line: line)
        try await Task.sleep(nanoseconds: settleNanoseconds)
        XCTAssertEqual(
            recorder.connectionCount,
            0,
            "Loopback connections: \(recorder.recordedRequestLines.count) recorded",
            file: file,
            line: line
        )
    }

    private func waitForCompleteDocument(
        in webView: WKWebView,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let state = try? await webView.evaluateJavaScript("document.readyState") as? String,
               state == "complete",
               let body = try? await webView.evaluateJavaScript("document.body ? document.body.innerText : ''") as? String,
               body.contains("Hello") {
                return
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("The page did not finish loading", file: file, line: line)
    }

    private func waitForConnection(timeout: TimeInterval) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if recorder.connectionCount > 0 { return true }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return recorder.connectionCount > 0
    }

    // MARK: - Control

    /// The page does reach the listener from a web view without the list, so the zeros below mean
    /// something.
    func testControl_withoutTheRuleList_thePageConnectsToLoopback() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let webView = makeHostedWebView(configuration: configuration)

        webView.loadHTMLString(page, baseURL: URL(string: "https://example.com/"))

        let connected = try await waitForConnection(timeout: 10)
        XCTAssertTrue(connected)
    }

    // MARK: - Reader and pool configuration

    /// Revert-check: removing `controller.add(ruleList)` from `EmailWebContentNetworkRules.attach(to:)`,
    /// or the `attach` call from `FullInteractiveEmailWebView.makeConfiguration` together with the
    /// coordinator's, fails this.
    func testReader_madeWithTheSharedConfiguration_reachesNoLoopbackHost() async throws {
        let configuration = FullInteractiveEmailWebView.makeConfiguration(
            cidHandler: CIDSchemeHandler(message: nil),
            networkRules: rules
        )
        XCTAssertTrue(rules.isAttached(to: configuration.userContentController))
        let reader = FullEmailReaderWebView(htmlContent: page, sourceSignature: nil, message: nil)
        let coordinator = FullEmailReaderWebView.Coordinator(reader, networkRules: rules)
        let webView = makeHostedWebView(configuration: configuration)
        webView.navigationDelegate = coordinator

        coordinator.loadContentIfReady(in: webView)

        XCTAssertEqual(coordinator.lastLoadedContent, page, "Precondition: the reader loaded")
        try await assertNoLoopbackConnection(after: webView)
    }

    /// A reader made before the list compiled has a configuration without it; its coordinator
    /// attaches it before the first load.
    ///
    /// Revert-check: removing the `networkRules.attach(to:)` call from
    /// `FullEmailReaderWebView.Coordinator.loadContentIfReady` (passing `true` instead) fails this.
    func testReader_madeBeforeTheListCompiled_attachesItBeforeItsFirstLoad() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let reader = FullEmailReaderWebView(htmlContent: page, sourceSignature: nil, message: nil)
        let coordinator = FullEmailReaderWebView.Coordinator(reader, networkRules: rules)
        let webView = makeHostedWebView(configuration: configuration)
        webView.navigationDelegate = coordinator

        coordinator.loadContentIfReady(in: webView)

        XCTAssertTrue(rules.isAttached(to: webView.configuration.userContentController))
        try await assertNoLoopbackConnection(after: webView)
    }

    /// While the list compiles the reader loads nothing (`network-rules-pending`).
    ///
    /// Revert-check: making `EmailWebViewLoadCoordination.loadReadiness` ignore
    /// `networkRulesPermitLoading` fails this.
    func testReader_whileTheListCompiles_defersItsLoad() async throws {
        let pending = neverCompilingRules()
        let reader = FullEmailReaderWebView(htmlContent: page, sourceSignature: nil, message: nil)
        let coordinator = FullEmailReaderWebView.Coordinator(reader, networkRules: pending)
        let webView = makeHostedWebView(configuration: WKWebViewConfiguration())
        webView.navigationDelegate = coordinator

        coordinator.loadContentIfReady(in: webView)

        XCTAssertEqual(coordinator.lastLoadedContent, "")
        XCTAssertEqual(
            coordinator.loadReadiness(
                windowPresent: true,
                width: 390,
                height: 600,
                networkRulesPermitLoading: pending.attach(to: webView.configuration.userContentController)
            ),
            .deferred(reason: EmailWebViewLoadCoordination.networkRulesPendingReason)
        )
        try await Task.sleep(nanoseconds: settleNanoseconds)
        XCTAssertEqual(recorder.connectionCount, 0)
    }

    /// A reader made while the list compiles loads once the compile ends, with the list.
    ///
    /// Revert-check: replacing `loadWhenNetworkRulesPermit(webView)` in
    /// `FullEmailReaderWebView.Coordinator.loadContentIfReady` with nothing fails this: the reader
    /// never loads.
    func testReader_heldBehindTheCompile_loadsWithTheListOnceItEnds() async throws {
        let (held, release) = try await heldCompileRules()
        let reader = FullEmailReaderWebView(htmlContent: page, sourceSignature: nil, message: nil)
        let coordinator = FullEmailReaderWebView.Coordinator(reader, networkRules: held)
        let webView = makeHostedWebView(configuration: WKWebViewConfiguration())
        webView.navigationDelegate = coordinator

        coordinator.loadContentIfReady(in: webView)
        XCTAssertEqual(coordinator.lastLoadedContent, "", "Precondition: deferred")

        release()
        await waitUntil { coordinator.lastLoadedContent == self.page }

        XCTAssertTrue(held.isAttached(to: webView.configuration.userContentController))
        try await assertNoLoopbackConnection(after: webView)
    }

    /// A preview made while the list compiles loads once the compile ends, with the list.
    ///
    /// Revert-check: replacing `loadWhenNetworkRulesPermit(webView)` in
    /// `BaseEmailWebView.Coordinator.loadContentIfReady` with nothing fails this.
    func testPreview_heldBehindTheCompile_loadsWithTheListOnceItEnds() async throws {
        let (held, release) = try await heldCompileRules()
        let preview = BaseEmailWebView(htmlContent: page, mode: .simplePreview)
        let coordinator = BaseEmailWebView.Coordinator(preview, networkRules: held)
        let webView = makeHostedWebView(configuration: WKWebViewConfiguration())
        webView.navigationDelegate = coordinator

        coordinator.loadContentIfReady(in: webView)
        XCTAssertEqual(coordinator.lastLoadedContent, "", "Precondition: deferred")

        release()
        await waitUntil { coordinator.lastLoadedContent == self.page }

        XCTAssertTrue(held.isAttached(to: webView.configuration.userContentController))
        try await assertNoLoopbackConnection(after: webView)
    }

    /// A visible row's or an open's warm builds no web view while the list compiles, and keeps
    /// the payload.
    ///
    /// Revert-check: removing the `canMakeEntryWithNetworkRules` guard from `warm` fails this.
    func testWarm_whileTheListCompiles_buildsNoView() async throws {
        let messagesDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "EmailWebContentPrivateNetworkLoadTests-\(UUID().uuidString)"
        )
        let contentHandler = HTMLContentHandler(messagesDirectory: messagesDirectory)
        defer { try? FileManager.default.removeItem(at: messagesDirectory) }
        let messageId = "private-network-warm-\(UUID().uuidString)"
        _ = contentHandler.saveHTML("<html><body><p>Warm</p></body></html>", for: messageId)
        let recovery = PrivateNetworkNoRecovery()
        let loader = OriginalEmailSourceLoader(
            canonicalContentLoader: CanonicalEmailContentLoader(contentHandler: contentHandler, recoveryService: recovery),
            htmlContentLoader: HTMLContentLoader(
                contentHandler: contentHandler,
                sanitizer: .shared,
                remoteImageAttachmentFallback: HTMLRemoteImageAttachmentFallback(
                    requestExecutor: { _ in throw URLError(.unsupportedURL) }
                ),
                recoveryService: recovery
            ),
            renderedMessageCache: RenderedMessageCache()
        )
        let manager = FullEmailWebViewManager(loader: loader, networkRules: neverCompilingRules())
        defer { manager.clear() }

        await manager.warm(
            request: OriginalEmailWarmRequest(
                messageId: messageId,
                bodyStorageURI: nil,
                bodyText: nil,
                senderEmail: "sender@example.com",
                subject: "Subject"
            ),
            message: nil,
            width: 390
        )

        XCTAssertTrue(manager.hasPreparedPayloadForTesting(messageId: messageId))
        XCTAssertFalse(manager.hasPrerenderedWebViewEntryForTesting(messageId: messageId))
    }

    /// A pooled view made while the list could not be compiled loaded without it; once a retry
    /// has compiled the list, the pool does not hand that view out, and drops it.
    ///
    /// Revert-check: making `FullEmailWebViewManager.isUsable` answer true fails this.
    func testPool_viewMadeWithoutTheList_isNotHandedOutOnceTheListIsReady() async throws {
        var clock = Date(timeIntervalSince1970: 1_000_000)
        var calls = 0
        let realCompile = EmailWebContentNetworkRules.storeCompiler(makeStore: EmailWebContentNetworkRules.temporaryStore)
        let rules = EmailWebContentNetworkRules(
            compile: { identifier, list, completion in
                calls += 1
                if calls <= 2 {
                    completion(nil, CocoaError(.fileWriteOutOfSpace))
                } else {
                    realCompile(identifier, list, completion)
                }
            },
            retryInterval: 60,
            now: { clock }
        )
        _ = await rules.waitUntilLoadingPermitted(timeoutNanoseconds: 10_000_000_000)
        XCTAssertEqual(rules.state, .unavailable, "Precondition: failed open")
        let fixture = makePoolFixture(networkRules: rules)
        defer { fixture.manager.clear() }
        fixture.prepaint()
        XCTAssertTrue(fixture.manager.hasPrerenderedWebViewEntryForTesting(messageId: fixture.messageId))
        fixture.manager.markInitialLoadFinishedForTesting(messageId: fixture.messageId)

        clock.addTimeInterval(61)
        _ = await rules.waitUntilLoadingPermitted(timeoutNanoseconds: 10_000_000_000)
        XCTAssertEqual(rules.state, .ready, "Precondition: the retry compiled the list")

        let checkout = fixture.manager.checkout(
            messageId: fixture.messageId,
            sourceSignature: fixture.artifact.sourceSignature,
            wrappedHTML: page,
            message: fixture.message,
            width: 390
        )
        XCTAssertNil(checkout)
        XCTAssertFalse(fixture.manager.hasPrerenderedWebViewEntryForTesting(messageId: fixture.messageId))
    }

    // MARK: - Document navigations

    /// A meta refresh to a loopback host, in markup the sanitizer did not see, makes no request
    /// from the reader, even when the sender's own From domain is that host (`a@127.0.0.1`, which
    /// used to make it the document's base, and the base host was exempt), and the email from
    /// such a sender still renders, at `about:blank`. So does one whose domain is a non-canonical
    /// private spelling (`a@127.0.0.1.`), whose own load the guard used to refuse once WebKit had
    /// canonicalized the host. The control delegate, which allows every `.other` navigation as the
    /// delegates did, does reach the listener.
    ///
    /// Revert-check: removing the `EmailDocumentNavigationGuard` check from
    /// `FullInteractiveEmailWebView.navigationDecision` fails this; so does dropping the
    /// `isPrivateOrReserved` guard from `EmailSenderBaseURLResolver.baseURL(from:)` (the document
    /// then loads at `https://127.0.0.1/`, which the guard refuses, so it never completes).
    func testReader_metaRefreshToTheSendersOwnPrivateHost_isRefused_andTheEmailRenders() async throws {
        let refresh = """
        <html><head><meta http-equiv="refresh" content="0;url=http://127.0.0.1:\(recorder.port)/refresh"></head>
        <body><p>Hello</p></body></html>
        """
        let stack = TestCoreDataStack()
        for sender in ["a@127.0.0.1", "a@127.0.0.1."] {
            let message = MessageBuilder()
                .withId("refresh-\(UUID().uuidString)")
                .withSubject("Subject")
                .withSender(email: sender, name: "Sender")
                .withBody("Body")
                .build(in: stack.viewContext)
            let reader = FullEmailReaderWebView(htmlContent: refresh, sourceSignature: nil, message: message)
            let coordinator = FullEmailReaderWebView.Coordinator(reader, networkRules: rules)
            let webView = makeHostedWebView(configuration: FullInteractiveEmailWebView.makeConfiguration(
                cidHandler: CIDSchemeHandler(message: nil),
                networkRules: rules
            ))
            webView.navigationDelegate = coordinator

            coordinator.loadContentIfReady(in: webView)

            try await waitForCompleteDocument(in: webView)
            XCTAssertEqual(webView.url?.absoluteString, "about:blank", "\(sender): the email renders, with no private base")
        }
        try await Task.sleep(nanoseconds: settleNanoseconds)
        XCTAssertEqual(recorder.connectionCount, 0)
    }

    func testControl_metaRefreshWithAnAllowingDelegate_reachesTheListener() async throws {
        let refresh = """
        <html><head><meta http-equiv="refresh" content="0;url=http://127.0.0.1:\(recorder.port)/refresh"></head>
        <body><p>Hello</p></body></html>
        """
        let delegate = AllowingNavigationDelegate()
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        rules.attach(to: configuration.userContentController)
        let webView = makeHostedWebView(configuration: configuration)
        webView.navigationDelegate = delegate

        webView.loadHTMLString(refresh, baseURL: URL(string: "https://example.com/"))

        let connected = try await waitForConnection(timeout: 10)
        XCTAssertTrue(connected, "With the list alone, a refresh still reaches loopback")
    }

    private func heldCompileRules() async throws -> (EmailWebContentNetworkRules, () -> Void) {
        var heldCompletion: (@Sendable (WKContentRuleList?, Error?) -> Void)?
        let held = EmailWebContentNetworkRules(compile: { _, _, completion in heldCompletion = completion })
        held.prepare()
        let list = try await compileProductionList()
        return (held, { heldCompletion?(list, nil) })
    }

    private func waitUntil(
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @escaping () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for condition", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// The pool makes no web view while the list compiles, so it never hands out a view warmed
    /// without it; the payload is kept.
    ///
    /// Revert-check: removing the `canMakeEntryWithNetworkRules` guard from
    /// `prepaintAfterExplicitOpen` fails this.
    func testPool_whileTheListCompiles_prerendersNothing() {
        let fixture = makePoolFixture(networkRules: neverCompilingRules())
        defer { fixture.manager.clear() }

        fixture.prepaint()

        XCTAssertTrue(fixture.manager.hasPreparedPayloadForTesting(messageId: fixture.messageId))
        XCTAssertFalse(fixture.manager.hasPrerenderedWebViewEntryForTesting(messageId: fixture.messageId))
    }

    /// Revert-check: as for the reader's test; the pool's views come from the same configuration.
    func testPool_prerenderedView_reachesNoLoopbackHost() async throws {
        let fixture = makePoolFixture(networkRules: rules)
        defer { fixture.manager.clear() }

        fixture.prepaint()

        let webView = try XCTUnwrap(fixture.manager.webViewForTesting(messageId: fixture.messageId))
        XCTAssertTrue(rules.isAttached(to: webView.configuration.userContentController))
        try await assertNoLoopbackConnection(after: webView)
    }

    // MARK: - Preview and snapshot

    /// Revert-check: removing the `networkRules.attach(to:)` call from
    /// `BaseEmailWebView.Coordinator.loadContentIfReady` (passing `true` instead) fails this: the
    /// configuration here is made without the list, as one made before it compiled is.
    func testPreview_reachesNoLoopbackHost() async throws {
        let preview = BaseEmailWebView(htmlContent: page, mode: .simplePreview)
        let coordinator = BaseEmailWebView.Coordinator(preview, networkRules: rules)
        let webView = makeHostedWebView(configuration: WKWebViewConfiguration())
        webView.navigationDelegate = coordinator

        coordinator.loadContentIfReady(in: webView)

        XCTAssertEqual(coordinator.lastLoadedContent, page, "Precondition: the preview loaded")
        try await assertNoLoopbackConnection(after: webView)
    }

    /// Revert-check: removing the `attach` guard from `EmailPreviewSnapshotRenderSession.init`
    /// fails this.
    func testSnapshotSession_reachesNoLoopbackHost() async throws {
        let session = try EmailPreviewSnapshotRenderSession(
            request: makeSnapshotRequest(),
            networkRules: rules
        )

        _ = try? await session.render()

        // The render ends after its own settle (1 s past didFinish); wait the settle again for
        // anything later.
        try await Task.sleep(nanoseconds: settleNanoseconds)
        XCTAssertEqual(recorder.connectionCount, 0)
    }

    /// A render asked for while the list compiles waits for it, then renders with it. The render
    /// is made again after a failure of WebKit's own processes, which a loaded CI runner causes
    /// (`PreviewSnapshotRenderRetry`, first seen here on main's run for #574), but never after
    /// `networkRulesPending`.
    ///
    /// Revert-check: removing the renderer's `waitUntilLoadingPermitted` makes the session refuse
    /// with `networkRulesPending` at once and fails this. With `rendersAgainWhileTheListIsPending:
    /// true` the same removal passes, the refused render being made again until the list is
    /// ready, which is why it is false here.
    func testSnapshotRenderer_waitsForTheListToCompile() async throws {
        var heldCompletion: (@Sendable (WKContentRuleList?, Error?) -> Void)?
        let delayed = EmailWebContentNetworkRules(compile: { _, _, completion in
            heldCompletion = completion
        })
        delayed.prepare()
        let renderer = EmailPreviewSnapshotRenderer(
            scheduler: EmailPreviewSnapshotRenderScheduler(maxConcurrentRenders: 1),
            networkRules: delayed
        )

        let render = Task { @MainActor in
            try await renderRetryingWebKitStartupTimeouts(
                makeSnapshotRequest(),
                with: renderer,
                rendersAgainWhileTheListIsPending: false
            )
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        let compiled = try await compileProductionList()
        heldCompletion?(compiled, nil)

        let result = try await render.value
        XCTAssertGreaterThan(result.displayHeight, 0)
        XCTAssertEqual(delayed.state, .ready)
        XCTAssertEqual(recorder.connectionCount, 0)
    }

    /// A render whose wait for the list ends at its bound fails, and loads nothing.
    func testSnapshotRenderer_listNeverCompiles_failsWithoutLoading() async throws {
        let renderer = EmailPreviewSnapshotRenderer(
            scheduler: EmailPreviewSnapshotRenderScheduler(maxConcurrentRenders: 1),
            networkRules: neverCompilingRules(),
            networkRulesWaitNanoseconds: 100_000_000
        )

        do {
            _ = try await renderer.render(request: makeSnapshotRequest())
            XCTFail("A render must not build its session without the list")
        } catch EmailPreviewSnapshotRenderError.networkRulesPending {
        }
        XCTAssertEqual(recorder.connectionCount, 0)
    }

    // MARK: - Fixtures

    private func makeSnapshotRequest() -> EmailPreviewSnapshotRequest {
        EmailPreviewSnapshotRequest(
            html: page,
            cacheKey: "private-network-\(UUID().uuidString)",
            containerWidth: 280,
            isDarkMode: false,
            senderEmail: "news@example.com",
            message: nil
        )
    }

    private func compileProductionList() async throws -> WKContentRuleList {
        let store = try XCTUnwrap(EmailWebContentNetworkRules.temporaryStore())
        return try await withCheckedThrowingContinuation { continuation in
            store.compileContentRuleList(
                forIdentifier: "test-\(UUID().uuidString)",
                encodedContentRuleList: EmailWebContentNetworkRuleSource.encodedRuleList
            ) { list, error in
                if let list {
                    continuation.resume(returning: list)
                } else {
                    continuation.resume(throwing: error ?? CocoaError(.featureUnsupported))
                }
            }
        }
    }

    private struct PoolFixture {
        let manager: FullEmailWebViewManager
        let messageId: String
        let message: Message
        let request: OriginalEmailWarmRequest
        let artifact: EmailReaderArtifact
        let stack: TestCoreDataStack

        @MainActor
        func prepaint() {
            manager.prepaintAfterExplicitOpen(
                request: request,
                message: message,
                artifact: artifact,
                width: 390
            )
        }
    }

    private func makePoolFixture(networkRules: EmailWebContentNetworkRules) -> PoolFixture {
        let stack = TestCoreDataStack()
        let messageId = "private-network-pool-\(UUID().uuidString)"
        let message = MessageBuilder()
            .withId(messageId)
            .withSubject("Subject")
            .withSender(email: "sender@example.com", name: "Sender")
            .withBody("Body \(messageId)")
            .build(in: stack.viewContext)
        let html = page
        let artifact = EmailReaderArtifact(
            messageID: messageId,
            sourceSignature: "sha256:\(messageId)",
            body: .html(html),
            metadata: EmailMetadataSnapshot(message: message),
            inlineAttachmentAvailabilitySignature: InlineCIDAttachmentAvailabilityFingerprint.make(
                html: html,
                message: message
            ),
            sourceKind: .html,
            sourceLocation: .messageFile,
            hasHTMLSource: true,
            producedAt: Date(timeIntervalSince1970: 0)
        )
        let request = OriginalEmailWarmRequest(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: "Body \(messageId)",
            senderEmail: "sender@example.com",
            subject: "Subject"
        )
        return PoolFixture(
            manager: FullEmailWebViewManager(networkRules: networkRules),
            messageId: messageId,
            message: message,
            request: request,
            artifact: artifact,
            stack: stack
        )
    }
}
/// Allows every navigation, as the delegates allowed `.other` before the guard.
private final class AllowingNavigationDelegate: NSObject, WKNavigationDelegate {
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        decisionHandler(.allow)
    }
}

/// Recovers nothing: the warm test uses only HTML saved to its own directory.
private struct PrivateNetworkNoRecovery: HTMLContentRecovering {
    func recoverHTMLContent(messageId: String) async -> String? {
        nil
    }
}
#endif
