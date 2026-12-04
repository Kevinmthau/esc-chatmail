#if os(iOS)
import Combine
import XCTest
import UIKit
import SwiftUI
import WebKit
@testable import esc_chatmail

@MainActor
final class FullEmailReaderWebViewTests: XCTestCase {
    private var coreDataStack: TestCoreDataStack!

    override func setUp() {
        super.setUp()
        coreDataStack = TestCoreDataStack()
    }

    override func tearDown() {
        coreDataStack = nil
        super.tearDown()
    }

    func testReaderWebKitDecodesSyntheticModernImageVariants() async throws {
        let configuration = FullInteractiveEmailWebView.makeConfiguration(cidHandler: CIDSchemeHandler(message: nil))
        XCTAssertFalse(configuration.defaultWebpagePreferences.allowsContentJavaScript)
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 600), configuration: configuration)
        FullInteractiveEmailWebView.applySettings(to: webView)
        var sources = [String]()
        let webp: [(String, String)] = [
            ("webp lossy", "UklGRiIAAABXRUJQVlA4IBYAAAAwAQCdASoBAAEADsD+JaQAA3AAAAAA"),
            ("webp lossless", "UklGRhoAAABXRUJQVlA4TA0AAAAvAAAAEAcQERGIiP4HAA=="),
            ("webp alpha", "UklGRkoAAABXRUJQVlA4WAoAAAAQAAAAAAAAAAAAQUxQSAwAAAARBxAR/Q9ERP8DAABWUDggGAAAABQBAJ0BKgEAAQAAAP4AAA3AAP7mtQAAAA=="),
            ("webp animated", "UklGRlIAAABXRUJQVlA4WAoAAAASAAAAAAAAAAAAQU5JTQYAAAD/////AABBTk1GJgAAAAAAAAAAAAAAAAAAAGQAAABWUDhMDQAAAC8AAAAQBxAREYiI/gcA"),
        ]
        sources += webp.map { "data:image/webp;base64,\($0.1)" }
        for file in ["photo1200", "alpha64"] {
            let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: file, withExtension: "avif"))
            sources.append("data:image/avif;base64,\(try Data(contentsOf: url).base64EncodedString())")
        }
        sources.append("data:image/webp;base64,AAAA")
        let images = sources.map { "<img src='\($0)'>" }.joined()
        let finished = expectation(description: "Reader finished loading synthetic images")
        let delegate = ReaderImageNavigationObserver { finished.fulfill() }
        webView.navigationDelegate = delegate
        webView.loadHTMLString("<html><body>\(images)</body></html>", baseURL: nil)
        await fulfillment(of: [finished], timeout: 10)
        let widths = try await webView.evaluateJavaScript("Array.from(document.images, i => i.naturalWidth)") as? [Int]
        XCTAssertEqual(widths, [1, 1, 1, 1, 1200, 64, 0])
        withExtendedLifetime(delegate) {}
    }

    func testCoordinator_didFinishWithBrokenRiskyImage_forwardsCurrentDocumentOnly() async {
        let url = "https://cdn.example.com/hero.webp"
        let source = "<img src='\(url)'>"
        let webView = RecordingReaderWebView()
        var reader = makeReader(message: nil, htmlContent: source)
        let repair = expectation(description: "Live reader relayed its broken image")
        reader.imageRepairCandidates = [url]
        reader.repairBrokenImages = { urls in
            XCTAssertEqual(urls, [url])
            repair.fulfill()
            return .empty
        }
        let prober = TestReaderImageProber(sources: [url])
        let coordinator = FullEmailReaderWebView.Coordinator(reader, paintConfirmer: DeferredPaintConfirmer(), imageProber: prober)
        coordinator.loadContent(in: webView)
        coordinator.webView(webView, didFinish: nil)
        await fulfillment(of: [repair], timeout: 2)
        XCTAssertEqual(webView.loadedHTML.count, 1)
    }

    func testCoordinator_didFinishWithNoBrokenImage_revealsOnceWithoutRepair() async {
        let probed = expectation(description: "Probed live image")
        let prober = TestReaderImageProber(sources: [], onProbe: { probed.fulfill() })
        let paint = DeferredPaintConfirmer()
        var painted = 0
        var reader = makeReader(message: nil, onLoadFinished: { painted += 1 })
        reader.imageRepairCandidates = ["https://cdn.example.com/drawable.webp"]
        reader.repairBrokenImages = { _ in XCTFail("Drawable images require no repair"); return .empty }
        let coordinator = FullEmailReaderWebView.Coordinator(reader, paintConfirmer: paint, imageProber: prober)
        let webView = RecordingReaderWebView()
        coordinator.loadContent(in: webView)
        coordinator.webView(webView, didFinish: nil)
        paint.completeNext()
        await fulfillment(of: [probed], timeout: 2)
        XCTAssertEqual(webView.loadedHTML.count, 1)
        XCTAssertEqual(painted, 1)
    }

    func testStaleImageProbeCannotRepairANewerDocument() async {
        let started = expectation(description: "Probe started")
        let done = expectation(description: "Probe answered")
        let gate = DeferredFullEmailBlankDocumentAwaiter()
        let prober = TestReaderImageProber(sources: ["https://cdn.example.com/broken.webp"], onProbe: {
            started.fulfill()
            await gate.wait()
            done.fulfill()
        })
        var reader = makeReader(message: nil, htmlContent: "<p>Old</p>")
        reader.imageRepairCandidates = ["https://cdn.example.com/broken.webp"]
        reader.repairBrokenImages = { _ in XCTFail("Stale probe initiated a repair"); return .empty }
        let coordinator = FullEmailReaderWebView.Coordinator(reader, paintConfirmer: DeferredPaintConfirmer(), imageProber: prober)
        let webView = RecordingReaderWebView()
        coordinator.loadContent(in: webView)
        coordinator.webView(webView, didFinish: nil)
        await fulfillment(of: [started], timeout: 2)
        coordinator.updateParent(makeReader(message: nil, htmlContent: "<p>New</p>"))
        coordinator.loadContent(in: webView)
        gate.resume()
        await fulfillment(of: [done], timeout: 2)
        XCTAssertEqual(webView.loadedHTML.count, 2)
    }

    // The CSP supplies a deterministic broken HTTPS image, without a network request.
    // The production probe sees it, then the repair waits until after paint and scroll.
    func testReader_repairsBrokenImageWithoutLosingScrollOrCoverState() async throws {
        let url = "https://cdn.example.com/broken.webp"
        let unrelated = (0..<6).map { "<img src='https://cdn.example.com/ordinary-\($0).jpg'>" }.joined()
        let html = """
        <meta name="viewport" content="width=device-width">
        <meta http-equiv="Content-Security-Policy" content="img-src data:">
        <div style="height:4000px">\(unrelated)<img id="broken" width="24" height="24" src="\(url)"></div>
        """
        let handler = HTMLContentHandler()
        let id = "reader-visible-repair-\(UUID().uuidString)"
        _ = handler.saveHTML(html, for: id)
        defer { handler.deleteHTML(for: id) }
        let identified = expectation(description: "The reader requested a repair")
        let gate = DeferredFullEmailBlankDocumentAwaiter()
        let fallback = HTMLRemoteImageAttachmentFallback { request in
            XCTAssertEqual(request.url?.absoluteString, url)
            if request.httpMethod == "HEAD" {
                identified.fulfill()
                await gate.wait()
            }
            let data = Data(base64Encoded: "UklGRiIAAABXRUJQVlA4IBYAAAAwAQCdASoBAAEADsD+JaQAA3AAAAAA")!
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/webp"])!
            return (request.httpMethod == "HEAD" ? Data() : data, response)
        }
        let loader = OriginalEmailSourceLoader(
            canonicalContentLoader: CanonicalEmailContentLoader(contentHandler: handler),
            htmlContentLoader: HTMLContentLoader(contentHandler: handler, remoteImageAttachmentFallback: fallback),
            renderedMessageCache: RenderedMessageCache()
        )
        let message = makeMessage(id: id)
        let session = FullEmailOpenSession(
            message: message, request: OriginalEmailWarmRequest(messageId: id, bodyStorageURI: nil, bodyText: nil, senderEmail: nil, subject: nil),
            initialArtifact: nil, immediatePlaceholder: FullEmailPlaceholder(message: message), originalEmailSourceLoader: loader,
            onSourceLoaded: { _, _ in }
        )
        _ = await session.loadReaderContent()
        let artifact = try XCTUnwrap(session.readerState.artifact)
        let loadKey = session.loadKey
        let notified = expectation(description: "The repaired reader caches became available")
        let observer = NotificationCenter.default.addObserver(forName: HTMLContentLoader.remoteImageAttachmentFallbackDidWarmNotification,
                                                              object: nil, queue: .main) { notification in
            guard notification.userInfo?[HTMLContentLoader.remoteImageAttachmentFallbackMessageIdUserInfoKey] as? String == id else { return }
            MainActor.assumeIsolated { session.reloadIfRemoteImageFallbackWarmed(notification) }
            notified.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let paint = expectation(description: "Reader painted")
        var painted = 0
        var reader = makeReader(message: message, htmlContent: html, sourceSignature: artifact.sourceSignature, onLoadFinished: {
            painted += 1
            paint.fulfill()
        }, onLoadFailed: { XCTFail("The cover was restored") })
        reader.imageRepairCandidates = try XCTUnwrap(artifact.imageRepairContext).candidateURLs
        reader.repairBrokenImages = { sources in
            await session.repairBrokenReaderImages(sources, renderSignature: artifact.renderSignature)
        }
        let coordinator = FullEmailReaderWebView.Coordinator(reader)
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 600),
                                configuration: FullInteractiveEmailWebView.makeConfiguration(cidHandler: CIDSchemeHandler(message: nil)))
        let window = UIWindow(frame: webView.frame)
        window.addSubview(webView)
        window.isHidden = false
        defer { window.isHidden = true }
        webView.navigationDelegate = coordinator
        coordinator.loadContent(in: webView)
        await fulfillment(of: [paint, identified], timeout: 10)
        let before = try await webView.evaluateJavaScript("window.scrollTo(0, 900); window.scrollY") as? Double
        XCTAssertGreaterThan(try XCTUnwrap(before), 500)
        gate.resume()
        await fulfillment(of: [notified], timeout: 3)
        XCTAssertEqual(session.loadKey, loadKey)
        var width = 0
        for _ in 0..<100 {
            width = try await webView.evaluateJavaScript("document.getElementById('broken').naturalWidth") as? Int ?? 0
            if width > 0 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(width, 1)
        let after = try await webView.evaluateJavaScript("window.scrollY") as? Double
        XCTAssertEqual(before, after)
        XCTAssertEqual(painted, 1)
        XCTAssertFalse(coordinator.needsReload)
    }

    func testTransientImageFailure_isRetriedAfterClosingAndReopeningTheReader() async throws {
        let url = "https://cdn.example.com/retry.webp"
        let id = "reader-reopen-\(UUID().uuidString)"
        let handler = HTMLContentHandler()
        let html = """
        <!DOCTYPE html><html><head><meta http-equiv="Content-Security-Policy" content="img-src data:"></head>
        <body><p>Image retry</p><img id="retry" src="\(url)"></body></html>
        """
        _ = handler.saveHTML(html, for: id)
        defer { handler.deleteHTML(for: id) }
        let server = RecoveringReaderImageServer()
        let loader = OriginalEmailSourceLoader(
            canonicalContentLoader: CanonicalEmailContentLoader(contentHandler: handler),
            htmlContentLoader: HTMLContentLoader(contentHandler: handler, remoteImageAttachmentFallback: HTMLRemoteImageAttachmentFallback {
                try await server.respond(to: $0)
            }),
            renderedMessageCache: RenderedMessageCache()
        )
        let manager = FullEmailWebViewManager(loader: loader)
        defer { manager.clear() }
        let message = makeMessage(id: id)
        let request = OriginalEmailWarmRequest(
            messageId: id, bodyStorageURI: message.bodyStorageURI, bodyText: message.bodyTextValue,
            senderEmail: message.senderEmailValue, subject: message.subject
        )
        await manager.warm(request: request, message: message)
        let window = try makeTestHostWindow()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        window.isHidden = false
        defer { window.isHidden = true }
        for attempt in 1...2 {
            let prepared = try XCTUnwrap(manager.preparedOpenArtifact(request: request, message: message, width: 390))
            let artifact = prepared.artifact
            XCTAssertNil(manager.checkout(messageId: id, sourceSignature: artifact.sourceSignature, wrappedHTML: artifact.body.content, message: message, width: 390))
            let session = FullEmailOpenSession(
                message: message, request: request, initialArtifact: artifact, immediatePlaceholder: FullEmailPlaceholder(message: message),
                fullEmailOpener: manager, originalEmailSourceLoader: loader, onSourceLoaded: { _, _ in }
            )
            let paint = expectation(description: "Live paint on open \(attempt)")
            var reader = makeReader(message: message, htmlContent: artifact.body.content, sourceSignature: artifact.sourceSignature,
                                    webViewAdoptionProvider: manager, onLoadFinished: { paint.fulfill() })
            reader.readerWidth = 390
            reader.imageRepairCandidates = try XCTUnwrap(artifact.imageRepairContext).candidateURLs
            XCTAssertEqual(reader.imageRepairCandidates, [url])
            reader.repairBrokenImages = { sources in
                await session.repairBrokenReaderImages(sources, renderSignature: artifact.renderSignature)
            }
            let coordinator = FullEmailReaderWebView.Coordinator(reader)
            let cid = CIDSchemeHandler(message: message)
            coordinator.cidHandler = cid
            let webView = LayoutAwareWKWebView(frame: window.bounds, configuration: FullInteractiveEmailWebView.makeConfiguration(cidHandler: cid))
            window.addSubview(webView)
            webView.navigationDelegate = coordinator
            coordinator.loadContent(in: webView)
            await fulfillment(of: [paint], timeout: 10)
            await coordinator.waitForImageRepairForTesting()
            let width = try await webView.callAsyncJavaScript("""
                const img = document.getElementById('retry');
                try { await img.decode(); } catch {}
                return img.naturalWidth;
                """, arguments: [:], in: nil, contentWorld: .defaultClient)
            XCTAssertEqual(width as? Int, attempt == 1 ? 0 : 1)
            FullEmailReaderWebView.dismantleWebView(webView, coordinator: coordinator)
            webView.removeFromSuperview()
            if attempt == 1 {
                XCTAssertFalse(manager.hasPrerenderedWebViewEntryForTesting(messageId: id))
                await server.goOnline()
            }
        }
        let methods = await server.methods
        XCTAssertEqual(methods, ["HEAD", "HEAD", "GET"])
    }

    func testHTMLWebViewBodyUsesFullEmailReaderWebView() {
        let body = HTMLWebView(
            htmlContent: "<html><body>Hello</body></html>"
        ).body

        XCTAssertEqual(String(describing: type(of: body)), "FullEmailReaderWebView")
    }

    func testFullInteractiveConfigurationDisablesUnneededCapabilitiesAndKeepsCIDHandler() {
        let cidHandler = CIDSchemeHandler(message: nil)
        let configuration = FullInteractiveEmailWebView.makeConfiguration(cidHandler: cidHandler)

        XCTAssertFalse(configuration.defaultWebpagePreferences.allowsContentJavaScript)
        XCTAssertFalse(configuration.allowsInlineMediaPlayback)
        XCTAssertFalse(configuration.allowsAirPlayForMediaPlayback)
        XCTAssertEqual(configuration.mediaTypesRequiringUserActionForPlayback, .all)
        XCTAssertTrue(configuration.urlSchemeHandler(forURLScheme: "cid") === cidHandler)
    }

    func testUpdateParentRefreshesCIDHandlerMessage() {
        let originalMessage = makeMessage(id: "message-a")
        let updatedMessage = makeMessage(id: "message-b")
        let originalView = makeReader(message: originalMessage)
        let updatedView = makeReader(message: updatedMessage)
        let coordinator = FullEmailReaderWebView.Coordinator(originalView)
        let cidHandler = CIDSchemeHandler(message: originalMessage)
        coordinator.cidHandler = cidHandler

        coordinator.updateParent(updatedView)

        XCTAssertTrue(coordinator.parent.message === updatedMessage)
        XCTAssertTrue(cidHandler.message === updatedMessage)
    }

    func testCoordinatorNeedsReloadWhenMessageIdentityChangesForSameHTML() {
        let originalMessage = makeMessage(id: "message-a")
        let updatedMessage = makeMessage(id: "message-b")
        let originalView = makeReader(message: originalMessage)
        let updatedView = makeReader(message: updatedMessage)
        let coordinator = FullEmailReaderWebView.Coordinator(originalView)

        coordinator.recordLoadedSignature()
        XCTAssertFalse(coordinator.needsReload)

        coordinator.updateParent(updatedView)

        XCTAssertTrue(coordinator.needsReload)
    }

    func testCoordinatorNeedsReloadWhenSourceSignatureChangesForSameHTML() {
        let message = makeMessage(id: "message-source-change")
        let originalView = makeReader(message: message, sourceSignature: "sha256:first")
        let updatedView = makeReader(message: message, sourceSignature: "sha256:second")
        let coordinator = FullEmailReaderWebView.Coordinator(originalView)

        coordinator.recordLoadedSignature()
        XCTAssertFalse(coordinator.needsReload)

        coordinator.updateParent(updatedView)

        XCTAssertTrue(coordinator.needsReload)
    }

    func testCoordinatorDoesNotReloadFullOriginalEmailForUnchangedSource() {
        let message = makeMessage(id: "message-unchanged")
        let originalView = makeReader(message: message, sourceSignature: "sha256:same")
        let updatedView = makeReader(message: message, sourceSignature: "sha256:same")
        let coordinator = FullEmailReaderWebView.Coordinator(originalView)

        coordinator.recordLoadedSignature()
        XCTAssertFalse(coordinator.needsReload)

        coordinator.updateParent(updatedView)

        XCTAssertFalse(coordinator.needsReload)
    }

    func testCoordinatorNeedsReloadWhenReferencedCIDAttachmentBecomesLocallyAvailable() throws {
        AttachmentPaths.setupDirectories()
        let message = makeMessage(id: "message-cid-reload")
        let attachment = AttachmentBuilder()
            .withId("att-cid-reload")
            .withFilename("image001.png")
            .withMimeType("image/png")
            .withContentId("image001@example.com")
            .queued()
            .forMessage(message)
            .build(in: coreDataStack.viewContext)
        try coreDataStack.saveViewContext()

        let coordinator = FullEmailReaderWebView.Coordinator(makeReader(message: message))
        coordinator.recordLoadedSignature()
        XCTAssertFalse(coordinator.needsReload)

        let localPath = AttachmentPaths.originalPath(idOrUUID: "att-cid-reload-\(UUID().uuidString)", ext: "png")
        XCTAssertTrue(AttachmentPaths.saveData(Data([0x89, 0x50, 0x4E, 0x47]), to: localPath))
        defer { AttachmentPaths.deleteFile(at: localPath) }

        attachment.localURL = localPath
        attachment.state = .downloaded
        try coreDataStack.saveViewContext()

        XCTAssertTrue(coordinator.needsReload)
    }

    func testCoordinatorDoesNotReloadWhenUnreferencedAttachmentBecomesLocallyAvailable() throws {
        AttachmentPaths.setupDirectories()
        let message = makeMessage(id: "message-unreferenced-cid")
        let attachment = AttachmentBuilder()
            .withId("att-unreferenced-cid")
            .withFilename("other.png")
            .withMimeType("image/png")
            .withContentId("other@example.com")
            .queued()
            .forMessage(message)
            .build(in: coreDataStack.viewContext)
        try coreDataStack.saveViewContext()

        let coordinator = FullEmailReaderWebView.Coordinator(makeReader(message: message))
        coordinator.recordLoadedSignature()
        XCTAssertFalse(coordinator.needsReload)

        let localPath = AttachmentPaths.originalPath(idOrUUID: "att-unreferenced-cid-\(UUID().uuidString)", ext: "png")
        XCTAssertTrue(AttachmentPaths.saveData(Data([0x89, 0x50, 0x4E, 0x47]), to: localPath))
        defer { AttachmentPaths.deleteFile(at: localPath) }

        attachment.localURL = localPath
        attachment.state = .downloaded
        try coreDataStack.saveViewContext()

        XCTAssertFalse(coordinator.needsReload)
    }

    func testCoordinatorDoesNotReloadForUnrelatedMessageAttachmentAvailabilityChange() throws {
        AttachmentPaths.setupDirectories()
        let currentMessage = makeMessage(id: "message-current-cid")
        let unrelatedMessage = makeMessage(id: "message-unrelated-cid")
        let unrelatedAttachment = AttachmentBuilder()
            .withId("att-unrelated-cid")
            .withFilename("image001.png")
            .withMimeType("image/png")
            .withContentId("image001@example.com")
            .queued()
            .forMessage(unrelatedMessage)
            .build(in: coreDataStack.viewContext)
        try coreDataStack.saveViewContext()

        let coordinator = FullEmailReaderWebView.Coordinator(makeReader(message: currentMessage))
        coordinator.recordLoadedSignature()
        XCTAssertFalse(coordinator.needsReload)

        let localPath = AttachmentPaths.originalPath(idOrUUID: "att-unrelated-cid-\(UUID().uuidString)", ext: "png")
        XCTAssertTrue(AttachmentPaths.saveData(Data([0x89, 0x50, 0x4E, 0x47]), to: localPath))
        defer { AttachmentPaths.deleteFile(at: localPath) }

        unrelatedAttachment.localURL = localPath
        unrelatedAttachment.state = .downloaded
        try coreDataStack.saveViewContext()

        XCTAssertFalse(coordinator.needsReload)
    }

    func testResetLoadedSignatureAfterFailureMakesCurrentContentEligibleForRetry() {
        let coordinator = FullEmailReaderWebView.Coordinator(makeReader(message: nil))

        coordinator.recordLoadedSignature()
        XCTAssertFalse(coordinator.needsReload)

        coordinator.resetLoadedSignatureAfterFailure()

        XCTAssertTrue(coordinator.needsReload)
        XCTAssertEqual(coordinator.lastLoadedContent, "")
        XCTAssertEqual(coordinator.lastLoadedReloadSignature, "")
    }

    func testCancelledNavigationFailureBeforeFinishMakesCurrentContentEligibleForRetry() {
        let coordinator = FullEmailReaderWebView.Coordinator(makeReader(message: nil))
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)

        coordinator.recordLoadedSignature()
        XCTAssertFalse(coordinator.needsReload)

        coordinator.resetLoadedSignatureAfterFailure(for: error)

        XCTAssertTrue(coordinator.needsReload)
    }

    func testCancelledNavigationFailureAfterFinishPreservesLoadedSignature() {
        let coordinator = FullEmailReaderWebView.Coordinator(makeReader(message: nil))
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)

        coordinator.recordLoadedSignature()
        coordinator.recordFinishedLoad()
        XCTAssertFalse(coordinator.needsReload)

        coordinator.resetLoadedSignatureAfterFailure(for: error)

        XCTAssertFalse(coordinator.needsReload)
    }

    func testFullReaderLoadReadinessDoesNotRequirePreviewHeight() {
        let coordinator = FullEmailReaderWebView.Coordinator(makeReader(message: nil))

        let readiness = coordinator.loadReadiness(windowPresent: true, width: 320, height: 0.5, networkRulesPermitLoading: true)

        XCTAssertEqual(readiness, .ready)
    }

    func testFullReaderLoadReadinessRequiresWindowAndWidth() {
        let coordinator = FullEmailReaderWebView.Coordinator(makeReader(message: nil))

        XCTAssertEqual(
            coordinator.loadReadiness(windowPresent: false, width: 320, height: 0.5, networkRulesPermitLoading: true),
            .deferred(reason: "missing-window")
        )
        XCTAssertEqual(
            coordinator.loadReadiness(windowPresent: true, width: 0.5, height: 0.5, networkRulesPermitLoading: true),
            .deferred(reason: "missing-width")
        )
    }

    func testLiveLoadCommit_firstScreenReady_revealsBeforeFinish() {
        let clock = ReaderCheckScheduler()
        let confirmer = DeferredPaintConfirmer()
        var reveals = 0
        let coordinator = FullEmailReaderWebView.Coordinator(
            makeReader(message: nil, onLoadFinished: { reveals += 1 }),
            paintConfirmer: confirmer, scheduler: clock.schedule,
            readinessProber: { _, completion in completion(true) }
        )
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        coordinator.recordLoadedSignature()
        coordinator.webView(webView, didCommit: nil)
        clock.run(delay: 0.15)
        XCTAssertEqual(confirmer.confirmPaintCallCount, 1)
        confirmer.completeNext()
        XCTAssertEqual(reveals, 1)
    }

    func testLiveLoadCommit_firstScreenNotReady_keepsTheCover() {
        let clock = ReaderCheckScheduler()
        let confirmer = DeferredPaintConfirmer()
        let coordinator = FullEmailReaderWebView.Coordinator(
            makeReader(message: nil), paintConfirmer: confirmer, scheduler: clock.schedule,
            readinessProber: { _, completion in completion(false) }
        )
        let webView = WKWebView()
        coordinator.recordLoadedSignature()
        coordinator.webView(webView, didCommit: nil)
        clock.run(delay: 0.15)
        XCTAssertEqual(confirmer.confirmPaintCallCount, 0)
    }

    func testCoverCap_withoutFinishOrAProbeReply_revealsOnce() throws {
        let clock = ReaderCheckScheduler()
        let confirmer = DeferredPaintConfirmer()
        var reveals = 0
        var reply: ((Bool) -> Void)?
        let coordinator = FullEmailReaderWebView.Coordinator(
            makeReader(message: nil, onLoadFinished: { reveals += 1 }),
            paintConfirmer: confirmer, scheduler: clock.schedule,
            readinessProber: { _, completion in reply = completion }
        )
        let webView = WKWebView()
        coordinator.recordLoadedSignature()
        coordinator.webView(webView, didCommit: nil)
        clock.run(delay: 0.15)
        let lateReply = try XCTUnwrap(reply)
        XCTAssertEqual(confirmer.confirmPaintCallCount, 0)
        clock.run(delay: 3)
        XCTAssertEqual(confirmer.confirmPaintCallCount, 0)
        XCTAssertEqual(reveals, 1)
        lateReply(true)
        coordinator.webView(webView, didFinish: nil)
        XCTAssertEqual(reveals, 1)
        XCTAssertEqual(confirmer.confirmPaintCallCount, 0)
    }

    func testCoverCap_withPendingConfirmationAndFinish_revealsOnce() {
        let clock = ReaderCheckScheduler()
        let confirmer = DeferredPaintConfirmer()
        var reveals = 0
        let coordinator = FullEmailReaderWebView.Coordinator(
            makeReader(message: nil, onLoadFinished: { reveals += 1 }),
            paintConfirmer: confirmer, scheduler: clock.schedule,
            readinessProber: { _, completion in completion(true) }
        )
        let webView = WKWebView()
        coordinator.recordLoadedSignature()
        coordinator.webView(webView, didCommit: nil)
        clock.run(delay: 0.15)
        coordinator.webView(webView, didFinish: nil)
        XCTAssertEqual(confirmer.confirmPaintCallCount, 1)
        clock.run(delay: 3)
        XCTAssertEqual(reveals, 1)
        confirmer.completeNext()
        XCTAssertEqual(reveals, 1)
    }

    func testCoverCap_lateConfirmationAfterTermination_doesNotRevealReplacement() {
        let clock = ReaderCheckScheduler()
        let confirmer = DeferredPaintConfirmer()
        var reveals = 0
        let coordinator = FullEmailReaderWebView.Coordinator(
            makeReader(message: nil, onLoadFinished: { reveals += 1 }),
            paintConfirmer: confirmer, scheduler: clock.schedule,
            readinessProber: { _, completion in completion(true) }
        )
        let webView = RecordingReaderWebView()
        coordinator.recordLoadedSignature()
        coordinator.webView(webView, didCommit: nil)
        clock.run(delay: 0.15)
        clock.run(delay: 3)
        XCTAssertEqual(reveals, 1)
        coordinator.webViewWebContentProcessDidTerminate(webView)
        confirmer.completeNext()
        XCTAssertEqual(reveals, 1)
    }

    func testReadinessCheck_afterWebContentTermination_revealsNothing() throws {
        let clock = ReaderCheckScheduler()
        let confirmer = DeferredPaintConfirmer()
        var reply: ((Bool) -> Void)?
        let coordinator = FullEmailReaderWebView.Coordinator(
            makeReader(message: nil), paintConfirmer: confirmer, scheduler: clock.schedule,
            readinessProber: { _, completion in reply = completion }
        )
        let webView = RecordingReaderWebView()
        coordinator.recordLoadedSignature()
        coordinator.webView(webView, didCommit: nil)
        clock.run(delay: 0.15)
        let deadDocumentReply = try XCTUnwrap(reply)
        coordinator.webViewWebContentProcessDidTerminate(webView)
        coordinator.recordLoadedSignature()
        coordinator.webView(webView, didCommit: nil)

        deadDocumentReply(true)
        clock.run(delay: 3) // The dead document's deadline, after the replacement committed.
        XCTAssertEqual(confirmer.confirmPaintCallCount, 0)
        clock.run(delay: 3)
        XCTAssertEqual(confirmer.confirmPaintCallCount, 0)
    }

    func testReadinessCheck_withDeferredContentChange_cannotConfirmTheOldPage() throws {
        let clock = ReaderCheckScheduler()
        let confirmer = DeferredPaintConfirmer()
        var reply: ((Bool) -> Void)?
        let coordinator = FullEmailReaderWebView.Coordinator(
            makeReader(message: nil), paintConfirmer: confirmer, scheduler: clock.schedule,
            readinessProber: { _, completion in reply = completion }
        )
        let webView = RecordingReaderWebView()
        coordinator.loadContent(in: webView)
        coordinator.webView(webView, didCommit: nil)
        clock.run(delay: 0.15)
        let staleReply = try XCTUnwrap(reply)
        coordinator.updateParent(makeReader(message: nil, htmlContent: "<p>Replacement</p>"))
        coordinator.loadContentIfReady(in: webView)
        staleReply(true)
        clock.run(delay: 3)
        XCTAssertEqual(confirmer.confirmPaintCallCount, 0)
    }

    func testLinkActivation_underTheCover_opensNothing() {
        var reader = makeReader(message: nil)
        reader.suppressesLinkActivation = true
        var opened = 0
        let coordinator = FullEmailReaderWebView.Coordinator(reader, linkOpener: { _ in opened += 1 })
        var policy: WKNavigationActionPolicy?
        coordinator.decideNavigation(type: .linkActivated, url: URL(string: "https://example.com")) { policy = $0 }
        XCTAssertEqual(policy, .cancel)
        XCTAssertEqual(opened, 0)
    }

    func testLinkActivation_uncoveredLiveLoad_opensExternally() {
        var opened = 0
        let coordinator = FullEmailReaderWebView.Coordinator(makeReader(message: nil), linkOpener: { _ in opened += 1 })
        coordinator.recordLoadedSignature()
        var policy: WKNavigationActionPolicy?
        coordinator.decideNavigation(type: .linkActivated, url: URL(string: "https://example.com")) { policy = $0 }
        XCTAssertEqual(policy, .cancel)
        XCTAssertEqual(opened, 1)
    }

    func testPaintConfirmation_failedBeforeFinish_keepsBothPostFinishAttempts() {
        let clock = ReaderCheckScheduler()
        let confirmer = DeferredPaintConfirmer()
        var reveals = 0
        let coordinator = FullEmailReaderWebView.Coordinator(
            makeReader(message: nil, onLoadFinished: { reveals += 1 }),
            paintConfirmer: confirmer, scheduler: clock.schedule,
            readinessProber: { _, completion in completion(true) }
        )
        let webView = WKWebView()
        coordinator.recordLoadedSignature()
        coordinator.webView(webView, didCommit: nil)
        clock.run(delay: 0.15)
        confirmer.completeNext(didPaint: false)
        clock.run(delay: 0.15)
        XCTAssertEqual(confirmer.confirmPaintCallCount, 1, "A ready document does not keep probing and taking snapshots")
        coordinator.webView(webView, didFinish: nil)
        confirmer.completeNext(didPaint: false)
        XCTAssertEqual(confirmer.confirmPaintCallCount, 3)
        XCTAssertEqual(reveals, 0)
        confirmer.completeNext(didPaint: true)
        XCTAssertEqual(reveals, 1)
    }

    func testCoveredReader_routesTouchesToTheScrollViewUntilUncovered() throws {
        let window = try makeTestHostWindow()
        let webView = LayoutAwareWKWebView(frame: window.bounds)
        window.addSubview(webView)
        window.isHidden = false
        defer { window.isHidden = true }
        webView.layoutIfNeeded()

        let point = CGPoint(x: webView.bounds.midX, y: webView.bounds.midY)
        let documentHit = try XCTUnwrap(webView.hitTest(point, with: nil))
        XCTAssertFalse(documentHit === webView.scrollView)
        webView.suppressesPageTaps = true
        XCTAssertTrue(webView.hitTest(point, with: nil) === webView.scrollView)
        XCTAssertNil(webView.hitTest(CGPoint(x: -50, y: -50), with: nil))
        webView.suppressesPageTaps = false
        XCTAssertTrue(webView.hitTest(point, with: nil) === documentHit)
    }

    func testLinkActivation_duringCoverFade_opensNothing() async throws {
        let transition = FullEmailReaderCoverTransition()
        let window = try makeTestHostWindow()
        let host = UIHostingController(rootView: ReaderCoverFadeHarness(transition: transition))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        host.view.layoutIfNeeded()

        let finished = expectation(description: "SwiftUI removed the cover")
        let observation = transition.$isFading.drop(while: { !$0 }).first(where: { !$0 }).sink { _ in
            finished.fulfill()
        }
        defer { observation.cancel() }

        var opened: [URL] = []
        let coordinator = FullEmailReaderWebView.Coordinator(makeReader(message: nil), linkOpener: { opened.append($0) })
        let link = try XCTUnwrap(URL(string: "https://example.com"))
        func activateLink() {
            var reader = makeReader(message: nil)
            reader.suppressesLinkActivation = FullEmailReaderCoverPolicy.suppressesLinkActivation(
                hasSnapshot: true, webViewPainted: transition.webViewPainted, isFading: transition.isFading
            )
            coordinator.updateParent(reader)
            coordinator.decideNavigation(type: .linkActivated, url: link) { XCTAssertEqual($0, .cancel) }
        }

        transition.reveal()
        XCTAssertTrue(transition.webViewPainted)
        XCTAssertTrue(transition.isFading)
        activateLink()
        XCTAssertTrue(opened.isEmpty)

        await fulfillment(of: [finished], timeout: 5)
        XCTAssertFalse(transition.isFading)
        activateLink()
        XCTAssertEqual(opened, [link])
    }

    func testCoverPolicy_requiresUnpaintedSnapshot() {
        XCTAssertTrue(FullEmailReaderCoverPolicy.isVisible(hasSnapshot: true, webViewPainted: false))
        XCTAssertFalse(FullEmailReaderCoverPolicy.isVisible(hasSnapshot: true, webViewPainted: true))
        XCTAssertFalse(FullEmailReaderCoverPolicy.isVisible(hasSnapshot: false, webViewPainted: false))
    }

    func testLiveLoadCommit_armsTheCheckWithoutConfirmingPaintImmediately() {
        let paintConfirmer = DeferredPaintConfirmer()
        var loadFinishedCount = 0
        let coordinator = FullEmailReaderWebView.Coordinator(
            makeReader(message: nil, onLoadFinished: {
                loadFinishedCount += 1
            }),
            paintConfirmer: paintConfirmer
        )
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))

        coordinator.recordLoadedSignature()
        coordinator.webView(webView, didCommit: nil)

        XCTAssertEqual(loadFinishedCount, 0)
        XCTAssertEqual(paintConfirmer.confirmPaintCallCount, 0)

        coordinator.webView(webView, didFinish: nil)

        XCTAssertEqual(loadFinishedCount, 0)
        XCTAssertEqual(paintConfirmer.confirmPaintCallCount, 1)

        paintConfirmer.completeNext()

        XCTAssertEqual(loadFinishedCount, 1)
    }

    func testLiveLoadFinishStartsPaintConfirmation() {
        let paintConfirmer = DeferredPaintConfirmer()
        var loadFinishedCount = 0
        let coordinator = FullEmailReaderWebView.Coordinator(
            makeReader(message: nil, onLoadFinished: {
                loadFinishedCount += 1
            }),
            paintConfirmer: paintConfirmer
        )
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))

        coordinator.recordLoadedSignature()
        coordinator.webView(webView, didFinish: nil)

        XCTAssertEqual(loadFinishedCount, 0)
        XCTAssertEqual(paintConfirmer.confirmPaintCallCount, 1)

        paintConfirmer.completeNext()

        XCTAssertEqual(loadFinishedCount, 1)
    }

    /// The content changes while the reader's live load runs (a source read again, an attachment
    /// that arrived). The first load's paint does not take the placeholder away, which showed the
    /// old content until the new load replaced it: the current content loads as that paint lands,
    /// and only its own paint takes the placeholder away.
    ///
    /// Revert-check: dropping the `needsReload` guard from `completePaintGate` fails this.
    func testContentChangeDuringALiveLoad_keepsThePlaceholderUntilTheCurrentContentPaints() {
        let paintConfirmer = DeferredPaintConfirmer()
        var loadFinishedCount = 0
        let onLoadFinished = { loadFinishedCount += 1 }
        let coordinator = FullEmailReaderWebView.Coordinator(
            makeReader(message: nil, htmlContent: "<p>First</p>", onLoadFinished: onLoadFinished),
            paintConfirmer: paintConfirmer
        )
        let webView = RecordingReaderWebView()
        coordinator.loadContentIfReady(in: webView)
        coordinator.updateParent(makeReader(message: nil, htmlContent: "<p>Second</p>", onLoadFinished: onLoadFinished))
        coordinator.loadContentIfReady(in: webView)
        XCTAssertEqual(webView.loadedHTML, ["<p>First</p>"], "Precondition: deferred while the first load runs")

        coordinator.webView(webView, didFinish: nil)
        paintConfirmer.completeNext()

        XCTAssertEqual(loadFinishedCount, 0, "The first content's paint keeps the placeholder")
        XCTAssertEqual(webView.loadedHTML, ["<p>First</p>", "<p>Second</p>"])

        coordinator.webView(webView, didFinish: nil)
        paintConfirmer.completeNext()

        XCTAssertEqual(loadFinishedCount, 1)
        XCTAssertFalse(coordinator.needsReload)
    }

    /// A load the content moved past that then fails loads the current content at the failure,
    /// instead of leaving the reader on the failure until some later update.
    ///
    /// Revert-check: dropping `shouldReloadAfterCurrentLoad = needsReload` from
    /// `loadContentIfReady` fails this.
    func testContentChangeDuringALiveLoadThatFails_loadsTheCurrentContentAtTheFailure() {
        let coordinator = FullEmailReaderWebView.Coordinator(
            makeReader(message: nil, htmlContent: "<p>First</p>"),
            paintConfirmer: DeferredPaintConfirmer()
        )
        let webView = RecordingReaderWebView()
        coordinator.loadContentIfReady(in: webView)
        coordinator.updateParent(makeReader(message: nil, htmlContent: "<p>Second</p>"))
        coordinator.loadContentIfReady(in: webView)

        coordinator.webView(webView, didFail: nil, withError: URLError(.cannotConnectToHost))

        XCTAssertEqual(webView.loadedHTML, ["<p>First</p>", "<p>Second</p>"])
    }

    func testFailedFinishPaintConfirmationRetriesOnce() {
        let paintConfirmer = DeferredPaintConfirmer()
        var loadFinishedCount = 0
        let coordinator = FullEmailReaderWebView.Coordinator(
            makeReader(message: nil, onLoadFinished: {
                loadFinishedCount += 1
            }),
            paintConfirmer: paintConfirmer
        )
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))

        coordinator.recordLoadedSignature()
        coordinator.webView(webView, didFinish: nil)

        XCTAssertEqual(paintConfirmer.confirmPaintCallCount, 1)
        paintConfirmer.completeNext(didPaint: false)

        XCTAssertEqual(loadFinishedCount, 0)
        XCTAssertEqual(paintConfirmer.confirmPaintCallCount, 2)
        paintConfirmer.completeNext()
        XCTAssertEqual(loadFinishedCount, 1)
    }

    func testTwoFailedPaintConfirmationsRevealOnlyAfterFinishFallback() {
        let paintConfirmer = DeferredPaintConfirmer()
        var loadFinishedCount = 0
        let coordinator = FullEmailReaderWebView.Coordinator(
            makeReader(message: nil, onLoadFinished: {
                loadFinishedCount += 1
            }),
            paintConfirmer: paintConfirmer
        )
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))

        coordinator.recordLoadedSignature()
        coordinator.webView(webView, didFinish: nil)
        paintConfirmer.completeNext(didPaint: false)

        XCTAssertEqual(loadFinishedCount, 0)
        XCTAssertEqual(paintConfirmer.confirmPaintCallCount, 2)

        paintConfirmer.completeNext(didPaint: false)

        XCTAssertEqual(loadFinishedCount, 1)
    }

    func testStalePaintConfirmationDoesNotFinishNewerLoad() {
        let paintConfirmer = DeferredPaintConfirmer()
        var loadFinishedCount = 0
        let coordinator = FullEmailReaderWebView.Coordinator(
            makeReader(message: nil, onLoadFinished: {
                loadFinishedCount += 1
            }),
            paintConfirmer: paintConfirmer
        )
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))

        coordinator.recordLoadedSignature()
        coordinator.webView(webView, didFinish: nil)
        coordinator.recordLoadedSignature()

        paintConfirmer.completeNext()

        XCTAssertEqual(loadFinishedCount, 0)
    }

    func testFailureResetInvalidatesPendingPaintConfirmation() {
        let paintConfirmer = DeferredPaintConfirmer()
        var loadFinishedCount = 0
        let coordinator = FullEmailReaderWebView.Coordinator(
            makeReader(message: nil, onLoadFinished: {
                loadFinishedCount += 1
            }),
            paintConfirmer: paintConfirmer
        )
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))

        coordinator.recordLoadedSignature()
        coordinator.webView(webView, didFinish: nil)
        coordinator.resetLoadedSignatureAfterFailure()

        paintConfirmer.completeNext()

        XCTAssertEqual(loadFinishedCount, 0)
        XCTAssertTrue(coordinator.needsReload)
    }

    func testFailureAfterConfirmedPaintRequestsPlaceholderRestore() {
        let paintConfirmer = DeferredPaintConfirmer()
        var loadFinishedCount = 0
        var loadFailedCount = 0
        let coordinator = FullEmailReaderWebView.Coordinator(
            makeReader(
                message: nil,
                onLoadFinished: { loadFinishedCount += 1 },
                onLoadFailed: { loadFailedCount += 1 }
            ),
            paintConfirmer: paintConfirmer
        )
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotDecodeContentData)

        coordinator.recordLoadedSignature()
        coordinator.webView(webView, didFinish: nil)
        paintConfirmer.completeNext()
        coordinator.webView(webView, didFail: nil, withError: error)

        XCTAssertEqual(loadFinishedCount, 1)
        XCTAssertEqual(loadFailedCount, 1)
        XCTAssertTrue(coordinator.needsReload)
    }

    func testCancelledFailureAfterFinishDoesNotRequestPlaceholderRestore() {
        let paintConfirmer = DeferredPaintConfirmer()
        var loadFailedCount = 0
        let coordinator = FullEmailReaderWebView.Coordinator(
            makeReader(message: nil, onLoadFailed: { loadFailedCount += 1 }),
            paintConfirmer: paintConfirmer
        )
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)

        coordinator.recordLoadedSignature()
        coordinator.webView(webView, didFinish: nil)
        paintConfirmer.completeNext()
        coordinator.webView(webView, didFail: nil, withError: error)

        XCTAssertEqual(loadFailedCount, 0)
        XCTAssertFalse(coordinator.needsReload)
    }

    func testAdoptedPrerenderedContentMarksLoadedWithoutLivePaintConfirmation() {
        let paintConfirmer = DeferredPaintConfirmer()
        let coordinator = FullEmailReaderWebView.Coordinator(
            makeReader(message: nil),
            paintConfirmer: paintConfirmer
        )

        coordinator.adoptAlreadyLoadedContent(
            defaultReaderHTML,
            messageId: "message-adopted"
        )

        XCTAssertFalse(coordinator.needsReload)
        XCTAssertTrue(coordinator.hasAdoptedPrerenderedWebViewForTesting)
        XCTAssertEqual(paintConfirmer.confirmPaintCallCount, 0)
    }

    func testAdoptedPrerenderedWebViewMarkerClearsOnReclaim() {
        let coordinator = FullEmailReaderWebView.Coordinator(makeReader(message: nil))
        let webView = WKWebView()

        coordinator.adoptAlreadyLoadedContent(
            "<html><body><p>ready</p></body></html>",
            messageId: "message-adopted"
        )
        XCTAssertTrue(coordinator.hasAdoptedPrerenderedWebViewForTesting)

        coordinator.reclaimPrerenderedWebViewIfNeeded(webView)

        XCTAssertFalse(coordinator.hasAdoptedPrerenderedWebViewForTesting)
    }

    // MARK: Base URL

    // Revert-check: fails if `Coordinator.loadContent` loads at `EmailSenderBaseURLResolver.baseURL(from:)`
    // or `FullInteractiveEmailWebView.baseURL` stops asking `documentBaseURL`: the email's http logo
    // is then in a document at an https base, where WebKit drops it and draws a broken image.
    func testLoad_emailWithAnHTTPImage_loadsAtTheSendersHTTPBase_andOtherMailAtTheHTTPSBase() {
        let message = makeMessage(id: "http-image-reader", senderEmail: "steve@example.com")
        let signature = """
        <html><body><div>Stephen Sobel</div><a href="http://www.example.com/">\
        <img src="http://www.example.com/images/logo.jpg"></a></body></html>
        """
        let coordinator = FullEmailReaderWebView.Coordinator(
            makeReader(message: message, htmlContent: signature),
            paintConfirmer: DeferredPaintConfirmer()
        )
        let webView = RecordingReaderWebView()

        coordinator.loadContentIfReady(in: webView)
        coordinator.webView(webView, didFinish: nil)
        XCTAssertEqual(webView.loadedBaseURLs, [URL(string: "http://example.com/")])

        let secureOnly = #"<html><body><a href="http://www.example.com/">Site</a><img src="https://cdn.example.com/a.png"></body></html>"#
        coordinator.updateParent(makeReader(message: message, htmlContent: secureOnly))
        coordinator.loadContentIfReady(in: webView)
        XCTAssertEqual(webView.loadedHTML.last, secureOnly)
        XCTAssertEqual(webView.loadedBaseURLs.last, URL(string: "https://example.com/"))
    }

    // MARK: WebContent process termination

    // Revert-check: fails if `FullEmailReaderWebView.Coordinator.webViewWebContentProcessDidTerminate`
    // stops calling `discard` (the pool keeps a checked-out entry for the dead view, which refuses
    // every later hand-over of the message's view until LRU eviction), stops calling `onLoadFailed`
    // (the placeholder stays gone over a blank view), or
    // stops reloading (the reader stays blank, because `needsReload` compares only the recorded
    // signature). Each was reverted on its own.
    func testWebContentTermination_adoptedReader_discardsPooledViewRestoresPlaceholderAndReloadsOwnContent() {
        let message = makeMessage(id: "terminated-adopted-reader", senderEmail: "news@sender.example")
        let adopter = RecordingTerminationAdopter()
        var loadFailedCount = 0
        let html = "<html><body><p>Adopted</p></body></html>"
        let coordinator = FullEmailReaderWebView.Coordinator(
            makeReader(
                message: message,
                htmlContent: html,
                webViewAdoptionProvider: adopter,
                onLoadFailed: { loadFailedCount += 1 }
            ),
            paintConfirmer: DeferredPaintConfirmer()
        )
        let webView = RecordingReaderWebView()
        coordinator.adoptAlreadyLoadedContent(html, messageId: message.id)
        XCTAssertFalse(coordinator.needsReload, "Precondition: the adopted content counts as loaded")

        coordinator.webViewWebContentProcessDidTerminate(webView)

        XCTAssertEqual(adopter.discards.map(\.messageId), [message.id])
        XCTAssertTrue(adopter.discards.first?.webView === webView)
        XCTAssertFalse(coordinator.hasAdoptedPrerenderedWebViewForTesting)
        XCTAssertEqual(loadFailedCount, 1)
        XCTAssertEqual(webView.loadedHTML, [html], "The reader reloads the content it holds")
        XCTAssertEqual(
            webView.loadedBaseURLs,
            [FullInteractiveEmailWebView.baseURL(message: message, senderEmail: nil, html: html)]
        )
        XCTAssertTrue(webView.loadedRequests.isEmpty, "The coordinator loads no URL request")
        XCTAssertFalse(coordinator.reclaimPrerenderedWebViewIfNeeded(webView))
        XCTAssertTrue(adopter.checkins.isEmpty, "A dead view is never checked back in")
    }

    // Revert-check: fails if `admitsReloadAfterWebContentTermination` loses its
    // `maximumWebContentTerminationReloads` bound, or the reader's handler resets the signature on
    // every termination (drop its `admitsReloadAfterWebContentTermination` guard): a page that
    // crashes WebKit then reloads at every termination, and at every `updateWebView` after it, for
    // as long as the reader is open. No reload here ever paints, which is also the case of a reload
    // made during a background launch and killed before it could paint: those reload too.
    func testWebContentTermination_reloadsUpToTheCapThenLeavesTheSignatureRecorded() {
        var loadFailedCount = 0
        let coordinator = FullEmailReaderWebView.Coordinator(
            makeReader(message: nil, onLoadFailed: { loadFailedCount += 1 }),
            paintConfirmer: DeferredPaintConfirmer()
        )
        let webView = RecordingReaderWebView()
        let cap = EmailWebViewLoadCoordination.maximumWebContentTerminationReloads
        coordinator.loadContentIfReady(in: webView)
        coordinator.webView(webView, didFinish: nil)

        for _ in 0..<cap {
            coordinator.webViewWebContentProcessDidTerminate(webView)
        }
        XCTAssertEqual(webView.loadedHTML.count, 1 + cap, "Every termination up to the cap reloads")

        coordinator.webViewWebContentProcessDidTerminate(webView)
        coordinator.loadContentIfReady(in: webView)

        XCTAssertEqual(webView.loadedHTML.count, 1 + cap)
        XCTAssertFalse(coordinator.needsReload)
        XCTAssertEqual(loadFailedCount, cap + 1, "Each termination still restores the placeholder")

        coordinator.updateParent(makeReader(message: nil, htmlContent: "<p>Changed</p>"))
        coordinator.loadContentIfReady(in: webView)
        XCTAssertEqual(webView.loadedHTML.last, "<p>Changed</p>", "New content loads as before")
        coordinator.webViewWebContentProcessDidTerminate(webView)
        XCTAssertEqual(webView.loadedHTML.count, 3 + cap, "New content has termination reloads of its own")
    }

    // Revert-check: fails if `completeAdoptionCallbacksIfActive` loses its
    // `adoptedPrerenderedMessageId` guard: a termination in the turn between adoption and its
    // deferred callbacks restores the placeholder, and the callbacks then remove it again over the
    // blank view while the reload has not painted.
    func testWebContentTermination_beforeDeferredAdoptionCallbacks_keepsThePlaceholder() {
        var loadFinishedCount = 0
        var adoptedCount = 0
        var loadFailedCount = 0
        let html = "<html><body><p>Adopted</p></body></html>"
        let reader = FullEmailReaderWebView(
            htmlContent: html,
            sourceSignature: "sha256:source",
            message: nil,
            webViewAdoptionProvider: RecordingTerminationAdopter(),
            onLoadFinished: { loadFinishedCount += 1 },
            onLoadFailed: { loadFailedCount += 1 },
            onAdoptedPrerendered: { adoptedCount += 1 }
        )
        let coordinator = FullEmailReaderWebView.Coordinator(reader, paintConfirmer: DeferredPaintConfirmer())
        let webView = RecordingReaderWebView()
        coordinator.adoptAlreadyLoadedContent(html, messageId: "adopted-then-terminated")

        coordinator.webViewWebContentProcessDidTerminate(webView)
        coordinator.completeAdoptionCallbacksIfActive()

        XCTAssertEqual(loadFailedCount, 1)
        XCTAssertEqual(loadFinishedCount, 0)
        XCTAssertEqual(adoptedCount, 0)
    }

    // Revert-check: fails if the latched branch of the reader's termination handler stops calling
    // `resetPaintConfirmationState`: the confirmation started for the dead document then completes
    // and removes the placeholder over a blank view.
    func testWebContentTermination_latched_pendingPaintConfirmationCannotRemovePlaceholder() {
        let paintConfirmer = DeferredPaintConfirmer()
        var loadFinishedCount = 0
        let coordinator = FullEmailReaderWebView.Coordinator(
            makeReader(message: nil, onLoadFinished: { loadFinishedCount += 1 }),
            paintConfirmer: paintConfirmer
        )
        let webView = RecordingReaderWebView()
        coordinator.loadContentIfReady(in: webView)
        for _ in 0..<EmailWebViewLoadCoordination.maximumWebContentTerminationReloads {
            coordinator.webViewWebContentProcessDidTerminate(webView)
        }
        coordinator.webView(webView, didFinish: nil)
        XCTAssertEqual(paintConfirmer.confirmPaintCallCount, 1)

        coordinator.webViewWebContentProcessDidTerminate(webView)
        paintConfirmer.completeNext()

        XCTAssertEqual(loadFinishedCount, 0)
    }

    // Revert-check: fails if `didFail` or `didFailProvisionalNavigation` loses its
    // `isWebContentProcessTerminationError` guard (each reverted on its own): the failure resets
    // the signature that the termination's reload recorded, and the next update loads the same
    // content again behind the latch's back.
    func testWebContentTermination_failureReportedForTheDeadNavigation_doesNotRearmAReload() {
        var loadFailedCount = 0
        let coordinator = FullEmailReaderWebView.Coordinator(
            makeReader(message: nil, onLoadFailed: { loadFailedCount += 1 }),
            paintConfirmer: DeferredPaintConfirmer()
        )
        let webView = RecordingReaderWebView()
        coordinator.loadContentIfReady(in: webView)
        coordinator.webViewWebContentProcessDidTerminate(webView)
        XCTAssertEqual(webView.loadedHTML.count, 2)

        coordinator.webView(webView, didFail: nil, withError: WKError(.webContentProcessTerminated))
        coordinator.webView(
            webView,
            didFailProvisionalNavigation: nil,
            withError: WKError(.webContentProcessTerminated)
        )
        coordinator.loadContentIfReady(in: webView)

        XCTAssertEqual(webView.loadedHTML.count, 2)
        XCTAssertFalse(coordinator.needsReload)
        XCTAssertEqual(loadFailedCount, 1)
    }

    // HONEST SCOPE: pins the outcome, not one guard. Removing the handler's own `isInvalidated`
    // guard does not fail this, because the scrub already replaced the parent with an empty reader
    // and `loadContentIfReady` refuses an invalidated coordinator. A scrubbed reader must load
    // nothing and call nothing back after a termination, whichever of them stops it.
    func testWebContentTermination_afterAccountScrub_reloadsNothing() {
        var loadFailedCount = 0
        let coordinator = FullEmailReaderWebView.Coordinator(
            makeReader(message: nil, onLoadFailed: { loadFailedCount += 1 })
        )
        let webView = RecordingReaderWebView()
        coordinator.loadContentIfReady(in: webView)
        coordinator.scrubForAccountBoundary(webView)
        let loadsAfterScrub = webView.loadedHTML

        coordinator.webViewWebContentProcessDidTerminate(webView)
        coordinator.loadContentIfReady(in: webView)

        XCTAssertEqual(webView.loadedHTML, loadsAfterScrub)
        XCTAssertEqual(loadFailedCount, 0)
    }

    // Revert-check: fails if `FullEmailReaderAccountBoundaryRegistry.register()`
    // loses its `acceptsAccountWork` admission guard — a reader whose makeUIView
    // runs during or after `clearForAccountTransition()` would keep old-account
    // DOM alive un-scrubbed.
    func testRegistryScrubsReadersRegisteredWhileAccountWorkIsClosingAndClosed() async {
        let blankDocumentAwaiter = DeferredFullEmailBlankDocumentAwaiter()
        let registry = FullEmailReaderAccountBoundaryRegistry { _ in
            await blankDocumentAwaiter.wait()
        }
        let clearTask = Task {
            await registry.clearForAccountTransition()
        }
        defer { blankDocumentAwaiter.resume() }

        await blankDocumentAwaiter.waitUntilStarted()
        XCTAssertTrue(blankDocumentAwaiter.isWaiting)

        let duringClear = makeAccountBoundaryRegistration(id: "registered-during-clear")
        registry.register(webView: duringClear.webView, coordinator: duringClear.coordinator)

        XCTAssertTrue(duringClear.coordinator.isInvalidatedForAccountTransitionForTesting)
        XCTAssertEqual(duringClear.coordinator.parent.htmlContent, "")
        XCTAssertNil(duringClear.coordinator.parent.message)
        XCTAssertNil(duringClear.coordinator.cidHandler)
        XCTAssertNil(duringClear.cidHandler.message)
        XCTAssertNil(duringClear.webView.navigationDelegate)
        XCTAssertNil(duringClear.webView.onLayoutChange)

        blankDocumentAwaiter.resume()
        await clearTask.value

        let whileClosed = makeAccountBoundaryRegistration(id: "registered-while-closed")
        registry.register(webView: whileClosed.webView, coordinator: whileClosed.coordinator)
        XCTAssertTrue(whileClosed.coordinator.isInvalidatedForAccountTransitionForTesting)

        registry.reopenAccountWork()
        let afterReopen = makeAccountBoundaryRegistration(id: "registered-after-reopen")
        registry.register(webView: afterReopen.webView, coordinator: afterReopen.coordinator)

        XCTAssertFalse(afterReopen.coordinator.isInvalidatedForAccountTransitionForTesting)
        XCTAssertTrue(afterReopen.webView.navigationDelegate === afterReopen.coordinator)
        XCTAssertNotNil(afterReopen.webView.onLayoutChange)

        registry.unregister(webView: afterReopen.webView)
        afterReopen.coordinator.scrubForAccountBoundary(afterReopen.webView)
    }

    // Revert-check: fails if `FullEmailWebViewManager.reopenAccountWork()` moves
    // the registry reopen back below its `activeWarmOperations` guard — a leaked
    // warm operation would then keep the process-wide registry closed, scrubbing
    // every future reader blank instead of merely leaving the prerender pool cold.
    // HONEST SCOPE: activeWarmOperations cannot be non-empty at reopen through
    // the public API today (warm() defers finishWarmOperation and close drains
    // the set before returning), so beginWarmOperationForTesting manufactures
    // the state; this pins defense-in-depth ordering against a future leak,
    // not a reachable production regression.
    func testManagerReopenReopensReaderRegistryEvenWhileWarmOperationsKeepPoolClosed() async {
        let manager = FullEmailWebViewManager()
        addTeardownBlock { @MainActor in
            FullEmailReaderAccountBoundaryRegistry.shared.reopenAccountWork()
        }
        await manager.clearForAccountTransition()

        let warmOperationID = manager.beginWarmOperationForTesting()
        manager.reopenAccountWork()
        XCTAssertFalse(
            manager.acceptsAccountWorkForTesting,
            "The pool must refuse to reopen while a warm operation is outstanding"
        )

        let reader = makeAccountBoundaryRegistration(id: "registered-after-refused-pool-reopen")
        FullEmailReaderAccountBoundaryRegistry.shared.register(
            webView: reader.webView,
            coordinator: reader.coordinator
        )
        XCTAssertFalse(reader.coordinator.isInvalidatedForAccountTransitionForTesting)
        XCTAssertTrue(reader.webView.navigationDelegate === reader.coordinator)
        FullEmailReaderAccountBoundaryRegistry.shared.unregister(webView: reader.webView)
        reader.coordinator.scrubForAccountBoundary(reader.webView)

        manager.finishWarmOperationForTesting(warmOperationID)
        manager.reopenAccountWork()
        XCTAssertTrue(manager.acceptsAccountWorkForTesting)
    }

    func testAccountTransitionScrubsFreshReaderAndRejectsStalePaintCallback() async throws {
        let oldAccountMarker = "PRIVATE_FRESH_READER_\(UUID().uuidString)"
        let message = makeMessage(id: "fresh-reader")
        let paintConfirmer = DeferredPaintConfirmer()
        var loadFinishedCount = 0
        let reader = makeReader(
            message: message,
            htmlContent: "<html><body>\(oldAccountMarker)</body></html>",
            onLoadFinished: { loadFinishedCount += 1 }
        )
        let coordinator = FullEmailReaderWebView.Coordinator(
            reader,
            paintConfirmer: paintConfirmer
        )
        let cidHandler = CIDSchemeHandler(message: message)
        coordinator.cidHandler = cidHandler
        let webView = LayoutAwareWKWebView(
            frame: CGRect(x: 0, y: 0, width: 390, height: 600),
            configuration: FullInteractiveEmailWebView.makeConfiguration(cidHandler: cidHandler)
        )
        webView.navigationDelegate = coordinator
        FullEmailReaderAccountBoundaryRegistry.shared.register(
            webView: webView,
            coordinator: coordinator
        )
        webView.loadHTMLString(reader.htmlContent, baseURL: URL(string: "about:blank"))
        try await waitForBody(in: webView) { $0.contains(oldAccountMarker) }

        for _ in 0..<100 where paintConfirmer.confirmPaintCallCount == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(paintConfirmer.confirmPaintCallCount, 1)

        let manager = FullEmailWebViewManager()
        // The shared registry is process-global: reopen it even if an assertion
        // failure or thrown error aborts this test between close and reopen.
        addTeardownBlock { @MainActor in
            FullEmailReaderAccountBoundaryRegistry.shared.reopenAccountWork()
        }
        await manager.clearForAccountTransition()
        manager.reopenAccountWork()
        coordinator.updateParent(reader)
        paintConfirmer.completeNext()

        let bodyText = try await webView.evaluateJavaScript("document.body.innerText") as? String

        XCTAssertTrue(coordinator.isInvalidatedForAccountTransitionForTesting)
        XCTAssertEqual(coordinator.parent.htmlContent, "")
        XCTAssertNil(coordinator.parent.message)
        XCTAssertNil(coordinator.cidHandler)
        XCTAssertNil(cidHandler.message)
        XCTAssertNil(webView.navigationDelegate)
        XCTAssertNil(webView.onLayoutChange)
        XCTAssertFalse(bodyText?.contains(oldAccountMarker) == true)
        XCTAssertEqual(loadFinishedCount, 0)

        let afterReopen = makeAccountBoundaryRegistration(id: "shared-registry-after-reopen")
        FullEmailReaderAccountBoundaryRegistry.shared.register(
            webView: afterReopen.webView,
            coordinator: afterReopen.coordinator
        )
        XCTAssertFalse(afterReopen.coordinator.isInvalidatedForAccountTransitionForTesting)
        FullEmailReaderAccountBoundaryRegistry.shared.unregister(webView: afterReopen.webView)
        afterReopen.coordinator.scrubForAccountBoundary(afterReopen.webView)
    }

    func testNormalDismantleScrubsFreshReader() {
        let message = makeMessage(id: "fresh-reader-dismantle")
        let reader = makeReader(message: message)
        let coordinator = FullEmailReaderWebView.Coordinator(reader)
        let cidHandler = CIDSchemeHandler(message: message)
        coordinator.cidHandler = cidHandler
        let webView = LayoutAwareWKWebView(
            frame: .zero,
            configuration: FullInteractiveEmailWebView.makeConfiguration(cidHandler: cidHandler)
        )
        webView.navigationDelegate = coordinator
        webView.onLayoutChange = { _ in }

        FullEmailReaderWebView.dismantleUIView(webView, coordinator: coordinator)

        XCTAssertTrue(coordinator.isInvalidatedForAccountTransitionForTesting)
        XCTAssertNil(coordinator.parent.message)
        XCTAssertNil(cidHandler.message)
        XCTAssertNil(webView.navigationDelegate)
        XCTAssertNil(webView.onLayoutChange)
    }

    private func makeReader(
        message: Message?,
        htmlContent: String? = nil,
        sourceSignature: String? = "sha256:source",
        webViewAdoptionProvider: (any FullEmailWebViewAdopting)? = nil,
        onLoadFinished: (() -> Void)? = nil,
        onLoadFailed: (() -> Void)? = nil
    ) -> FullEmailReaderWebView {
        FullEmailReaderWebView(
            htmlContent: htmlContent ?? defaultReaderHTML,
            sourceSignature: sourceSignature,
            message: message,
            webViewAdoptionProvider: webViewAdoptionProvider,
            onLoadFinished: onLoadFinished,
            onLoadFailed: onLoadFailed
        )
    }

    private func makeAccountBoundaryRegistration(
        id: String
    ) -> (
        coordinator: FullEmailReaderWebView.Coordinator,
        cidHandler: CIDSchemeHandler,
        webView: LayoutAwareWKWebView
    ) {
        let message = makeMessage(id: id)
        let coordinator = FullEmailReaderWebView.Coordinator(makeReader(message: message))
        let cidHandler = CIDSchemeHandler(message: message)
        coordinator.cidHandler = cidHandler
        let webView = LayoutAwareWKWebView(
            frame: CGRect(x: 0, y: 0, width: 390, height: 600),
            configuration: FullInteractiveEmailWebView.makeConfiguration(cidHandler: cidHandler)
        )
        webView.navigationDelegate = coordinator
        webView.onLayoutChange = { _ in }
        return (coordinator, cidHandler, webView)
    }

    private func waitForBody(
        in webView: WKWebView,
        satisfying predicate: (String) -> Bool
    ) async throws {
        for _ in 0..<100 {
            if let value = try? await webView.evaluateJavaScript("document.body.innerText"),
               let bodyText = value as? String,
               predicate(bodyText) {
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for the expected full-reader DOM")
    }

    private var defaultReaderHTML: String {
        "<html><body><img src=\"cid:image001@example.com\"></body></html>"
    }

    private func makeMessage(id: String, senderEmail: String? = nil) -> Message {
        var builder = MessageBuilder().withId(id)
        if let senderEmail {
            builder = builder.withSender(email: senderEmail, name: "Sender")
        }
        return builder.build(in: coreDataStack.viewContext)
    }
}

private actor RecoveringReaderImageServer {
    private var isOnline = false
    private(set) var methods: [String] = []

    func goOnline() { isOnline = true }

    func respond(to request: URLRequest) throws -> (Data, URLResponse) {
        methods.append(request.httpMethod ?? "")
        let response = HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: isOnline ? 200 : 503,
                                       httpVersion: nil, headerFields: ["Content-Type": "image/webp"])!
        let bytes = Data(base64Encoded: "UklGRiIAAABXRUJQVlA4IBYAAAAwAQCdASoBAAEADsD+JaQAA3AAAAAA")!
        return (request.httpMethod == "HEAD" ? Data() : bytes, response)
    }
}

private struct TestReaderImageProber: FullEmailReaderImageProbing {
    let sources: [String]
    var onProbe: (() async -> Void)? = nil

    func brokenSources(in webView: WKWebView, candidates: [String], documentID: String) async -> [String] {
        await onProbe?()
        return sources
    }
}

private final class ReaderImageNavigationObserver: NSObject, WKNavigationDelegate {
    let finished: () -> Void
    init(_ finished: @escaping () -> Void) { self.finished = finished }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished() }
}

/// Records the reader's loads and supplies a window and a size, so `loadContentIfReady` is ready
/// without layout callbacks. Nothing is really loaded.
@MainActor
private final class RecordingReaderWebView: WKWebView {
    private let testWindow = UIWindow()
    private(set) var loadedHTML: [String] = []
    private(set) var loadedBaseURLs: [URL?] = []
    private(set) var loadedRequests: [URLRequest] = []

    override var window: UIWindow? { testWindow }

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 390, height: 600), configuration: WKWebViewConfiguration())
    }

    required init?(coder: NSCoder) {
        return nil
    }

    override func loadHTMLString(_ string: String, baseURL: URL?) -> WKNavigation? {
        loadedHTML.append(string)
        loadedBaseURLs.append(baseURL)
        return nil
    }

    override func load(_ request: URLRequest) -> WKNavigation? {
        loadedRequests.append(request)
        return nil
    }
}

@MainActor
private final class RecordingTerminationAdopter: FullEmailWebViewAdopting {
    struct Record {
        let messageId: String
        let webView: WKWebView
    }

    private(set) var discards: [Record] = []
    private(set) var checkins: [Record] = []

    func checkout(
        messageId: String,
        sourceSignature: String?,
        wrappedHTML: String,
        message: Message?,
        width: CGFloat
    ) -> FullEmailWebViewManager.Checkout? {
        nil
    }

    func checkin(messageId: String, webView: WKWebView) -> Bool {
        checkins.append(Record(messageId: messageId, webView: webView))
        return true
    }

    func discard(messageId: String, webView: WKWebView) {
        discards.append(Record(messageId: messageId, webView: webView))
    }
}

@MainActor
private final class DeferredFullEmailBlankDocumentAwaiter {
    private(set) var isWaiting = false
    private var startContinuation: CheckedContinuation<Void, Never>?
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        isWaiting = true
        startContinuation?.resume()
        startContinuation = nil
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func waitUntilStarted() async {
        guard !isWaiting else { return }
        await withCheckedContinuation { continuation in
            startContinuation = continuation
        }
    }

    func resume() {
        continuation?.resume()
        continuation = nil
    }
}

private final class DeferredPaintConfirmer: FullEmailReaderPaintConfirming {
    private var completions: [(Bool) -> Void] = []
    private(set) var confirmPaintCallCount = 0

    func confirmPaint(in webView: WKWebView, completion: @escaping (Bool) -> Void) {
        confirmPaintCallCount += 1
        completions.append(completion)
    }

    func completeNext(didPaint: Bool = true) {
        guard !completions.isEmpty else {
            XCTFail("Expected a pending paint confirmation")
            return
        }

        completions.removeFirst()(didPaint)
    }
}

private final class ReaderCheckScheduler {
    private var scheduled: [(TimeInterval, () -> Void)] = []
    func schedule(_ delay: TimeInterval, _ action: @escaping () -> Void) {
        scheduled.append((delay, action))
    }
    func run(delay: TimeInterval) {
        guard let index = scheduled.firstIndex(where: { $0.0 == delay }) else { return }
        scheduled.remove(at: index).1()
    }
}

private struct ReaderCoverFadeHarness: View {
    @ObservedObject var transition: FullEmailReaderCoverTransition
    var body: some View {
        ZStack {
            Color.white
            if !transition.webViewPainted {
                Color.blue.transition(.opacity)
            }
        }
    }
}
#endif
