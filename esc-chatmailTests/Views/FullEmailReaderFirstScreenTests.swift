#if os(iOS)
import UIKit
import WebKit
import XCTest
@testable import esc_chatmail

/// Real layout, font loading, and named DOM properties in a hosted, script-disabled reader.
@MainActor
final class FullEmailReaderFirstScreenTests: XCTestCase {
    private var window: UIWindow!
    private var webView: WKWebView!
    private var coordinator: TimedReaderCoordinator!
    private var resource: HeldReaderResource!
    private var revealed: XCTestExpectation!
    private var loadStart: TimeInterval = 0
    private var revealTime: TimeInterval = 0

    override func setUpWithError() throws {
        try super.setUpWithError()
        window = try makeTestHostWindow()
        let controller = UIViewController()
        window.rootViewController = controller
        window.isHidden = false

        resource = HeldReaderResource(started: XCTestExpectation(description: "WebKit requested the held resource"))
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.setURLSchemeHandler(resource, forURLScheme: "cid")
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 360, height: 640), configuration: configuration)
        FullInteractiveEmailWebView.applySettings(to: webView)
        controller.view.addSubview(webView)
    }

    override func tearDown() {
        webView.navigationDelegate = nil
        webView.stopLoading()
        window.isHidden = true
        coordinator = nil
        webView = nil
        resource = nil
        window = nil
        super.tearDown()
    }

    func testTextAlone_isReady() async throws {
        load("<p>First screen</p>")
        await fulfillment(of: [revealed], timeout: 10)
        let ready = await isReady()
        XCTAssertTrue(ready)
    }

    func testBelowFoldImage_revealsWhileItsRequestIsStillHeld() async throws {
        let image = "<img width='60' height='40' src='data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=='>"
        load("<p>First screen</p>" + String(repeating: image, count: 18) +
             "<div style='height:200vh'></div><img src='cid:held' width='60' height='40'>")
        await fulfillment(of: [resource.started, revealed], timeout: 12)
        XCTAssertTrue(webView.isLoading)
        let ready = await isReady()
        XCTAssertTrue(ready)
        recordTiming()
    }

    func testVisibleImage_staysCoveredUntilTheThreeSecondCap() async throws {
        load("<p>First screen</p><img src='cid:held' width='200' height='120'>")
        await fulfillment(of: [resource.started], timeout: 10)
        let ready = await isReady()
        XCTAssertFalse(ready)
        await fulfillment(of: [revealed], timeout: 10)
        XCTAssertTrue(webView.isLoading)
        XCTAssertGreaterThanOrEqual(revealTime - coordinator.commitTime, 2.95)
        recordTiming()
    }

    func testUnsizedVisibleImage_blocksReadinessEvenAtZeroHeight() async throws {
        load("<p>First screen</p><img id='pending' src='cid:held'>")
        await fulfillment(of: [resource.started], timeout: 10)
        let height = try await webView.evaluateJavaScript("document.querySelector('#pending').getBoundingClientRect().height") as? Double
        XCTAssertEqual(height, 0)
        let ready = await isReady()
        XCTAssertFalse(ready)
        resource.release()
        await fulfillment(of: [revealed], timeout: 10)
        let readyAfterRelease = await isReady()
        XCTAssertTrue(readyAfterRelease)
    }

    func testHiddenImage_hasNoLayoutBoxAndDoesNotBlockReadiness() async throws {
        load("<p>First screen</p><img src='cid:held' style='display:none'>")
        await fulfillment(of: [resource.started], timeout: 10)
        let ready = await isReady()
        XCTAssertTrue(ready)
        await fulfillment(of: [revealed], timeout: 10)
        XCTAssertTrue(webView.isLoading)
    }

    func testNamedImagesAndFonts_doNotHideTheRealCollections() async throws {
        load("<img name='images'><img name='fonts'><img src='cid:held' width='40' height='40'>")
        await fulfillment(of: [resource.started], timeout: 10)
        let clobbered = try await webView.evaluateJavaScript("document.images instanceof HTMLImageElement && document.fonts instanceof HTMLImageElement") as? Bool
        XCTAssertEqual(clobbered, true)
        let ready = await isReady()
        XCTAssertFalse(ready)
        resource.release()
        await fulfillment(of: [revealed], timeout: 10)
        let readyAfterRelease = await isReady()
        XCTAssertTrue(readyAfterRelease)
    }

    func testLoadingFont_blocksReadinessUntilFallbackTextCanPaint() async throws {
        load("<p style='font-family:Held'>First screen</p>",
             style: "@font-face { font-family: Held; src: url('cid:held') format('woff2'); font-display: block; }")
        await fulfillment(of: [resource.started], timeout: 10)
        let state = try await webView.evaluateJavaScript("document.fonts.status") as? String
        XCTAssertEqual(state, "loading")
        let ready = await isReady()
        XCTAssertFalse(ready)
        resource.release()
        await fulfillment(of: [revealed], timeout: 10)
        let readyAfterRelease = await isReady()
        XCTAssertTrue(readyAfterRelease)
    }

    private func load(_ body: String, style: String = "") {
        let html = HTMLDisplayWrapper().wrapHTMLForDisplay(
            "<!doctype html><html><head><style>\(style)</style></head><body>\(body)</body></html>",
            isDarkMode: false, displayPurpose: .original, headSerialization: .stringOnly
        )
        revealed = expectation(description: "Full reader completed its paint gate")
        let reader = FullEmailReaderWebView(htmlContent: html, sourceSignature: "synthetic", message: nil,
                                            onLoadFinished: { [weak self] in
            self?.revealTime = ProcessInfo.processInfo.systemUptime
            self?.revealed.fulfill()
        })
        coordinator = TimedReaderCoordinator(reader)
        webView.navigationDelegate = coordinator
        loadStart = ProcessInfo.processInfo.systemUptime
        coordinator.loadContentIfReady(in: webView)
    }

    private func isReady() async -> Bool {
        await withCheckedContinuation { continuation in
            FullEmailReaderFirstScreenReadiness.probe(webView) { continuation.resume(returning: $0) }
        }
    }

    private func recordTiming() {
        let load = Int((revealTime - loadStart) * 1_000)
        let commit = Int((revealTime - coordinator.commitTime) * 1_000)
        let attachment = XCTAttachment(string: "Synthetic full reader: load request to reveal \(load) ms, commit to reveal \(commit) ms")
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

private final class TimedReaderCoordinator: FullEmailReaderWebView.Coordinator {
    private(set) var commitTime: TimeInterval = 0

    override func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        commitTime = ProcessInfo.processInfo.systemUptime
        super.webView(webView, didCommit: navigation)
    }
}

private final class HeldReaderResource: NSObject, WKURLSchemeHandler {
    let started: XCTestExpectation
    private var pending: WKURLSchemeTask?

    init(started: XCTestExpectation) {
        self.started = started
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        pending = urlSchemeTask
        started.fulfill()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        pending = nil
    }

    func release() {
        pending?.didFailWithError(URLError(.resourceUnavailable))
        pending = nil
    }
}
#endif
