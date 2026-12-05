#if os(iOS)
import UIKit
import WebKit
import XCTest
@testable import esc_chatmail

/// A preview snapshot taken with an image missing is shown and never stored on disk
/// (architecture review 2026-11, `web-content-rendering#3`): the real renderer reports whether
/// its capture is complete, leaving out what no later render could change, the cache keeps an
/// incomplete one in memory for a bounded time only, and the card shows it without falling back
/// to a live web view. Every real render retries WebKit startup timeouts and process failures
/// (`renderRetryingWebKitStartupTimeouts`).
@MainActor
final class EmailPreviewSnapshotCompletenessTests: XCTestCase {
    private var tempDirectory: URL!
    private let transparentGIF = "data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7"

    override func setUp() {
        super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("EmailPreviewSnapshotCompletenessTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDirectory)
        tempDirectory = nil
        super.tearDown()
    }

    // MARK: - Real renderer

    func testSettleProbeScript_pendingSchemeHandlerImage_answersInFlight() async throws {
        let configuration = WKWebViewConfiguration()
        let handler = PendingImageSchemeHandler()
        configuration.setURLSchemeHandler(handler, forURLScheme: "cid")
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 280, height: 320), configuration: configuration)
        let delegate = FinishReportingDelegate()
        webView.navigationDelegate = delegate
        let loaded = expectation(description: "loaded")
        delegate.onFinish = { loaded.fulfill() }
        webView.loadHTMLString("<html><body></body></html>", baseURL: nil)
        await fulfillment(of: [loaded], timeout: 10)
        _ = try await webView.evaluateJavaScript("document.body.innerHTML = '<img src=\"cid:pending@example.test\">';")
        let pending = try await webView.evaluateJavaScript(EmailPreviewSnapshotSettlePolicy.workInFlightScript)
        XCTAssertEqual(pending as? Bool, true)
        let raw = try await webView.evaluateJavaScript(HTMLPreviewSnapshotImageOutcomeScript.script(captureWidth: 280, captureHeight: 320))
        let outcome = try XCTUnwrap(HTMLPreviewSnapshotImageOutcome(scriptResult: raw))
        XCTAssertFalse(outcome.isComplete(unavailableContentIDs: []))
        webView.stopLoading()
    }

    func testPendingProbe_invisibleOrOffscreenImages_doNotBlockOrMarkIncomplete() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(PendingImageSchemeHandler(), forURLScheme: "cid")
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 280, height: 320), configuration: configuration)
        let delegate = FinishReportingDelegate()
        webView.navigationDelegate = delegate
        let loaded = expectation(description: "loaded")
        delegate.onFinish = { loaded.fulfill() }
        webView.loadHTMLString("<html><head><meta name='viewport' content='width=device-width'></head><body></body></html>", baseURL: nil)
        await fulfillment(of: [loaded], timeout: 10)
        let variants = [
            "<img style='visibility:hidden' src='cid:hidden@example.test'>",
            "<div style='opacity:0'><img src='cid:transparent@example.test'></div>",
            "<div style='width:0;height:0;overflow:hidden'><img src='cid:clipped@example.test'></div>",
            "<img style='position:absolute;left:1000px' src='cid:outside@example.test'>"
        ]
        for html in variants {
            let encoded = String(data: try JSONEncoder().encode(html), encoding: .utf8)!
            _ = try await webView.evaluateJavaScript("document.body.innerHTML = \(encoded)")
            let pending = try await webView.evaluateJavaScript(EmailPreviewSnapshotSettlePolicy.workInFlightScript)
            XCTAssertEqual(pending as? Bool, false, html)
            let raw = try await webView.evaluateJavaScript(HTMLPreviewSnapshotImageOutcomeScript.script(captureWidth: 280, captureHeight: 320))
            let outcome = try XCTUnwrap(HTMLPreviewSnapshotImageOutcome(scriptResult: raw))
            XCTAssertTrue(outcome.isComplete(unavailableContentIDs: []), html)
        }
        webView.stopLoading()
    }

    func testPendingProbe_unselectedResponsiveSources_areIncomplete() async throws {
        let (webView, delegate) = try makeLoadedWebView()
        let loaded = expectation(description: "loaded")
        delegate.onFinish = { loaded.fulfill() }
        webView.loadHTMLString("<html><body></body></html>", baseURL: nil)
        await fulfillment(of: [loaded], timeout: 10)
        let cases: [(String, Bool)] = [
            ("<img srcset='cid:responsive@example.test 1x'>", true),
            ("<picture><source srcset='cid:picture@example.test 1x'><img></picture>", true),
            ("<picture><img><source srcset='cid:too-late@example.test 1x'></picture>", false),
            ("<img srcset='  '>", false),
            ("<img data-src='cid:not-requested@example.test'>", false)
        ]
        for (html, expected) in cases {
            let encoded = String(data: try JSONEncoder().encode(html), encoding: .utf8)!
            _ = try await webView.evaluateJavaScript("""
            document.body.innerHTML = \(encoded);
            var image = document.querySelector('img');
            Object.defineProperty(image, 'currentSrc', { value: '', configurable: true });
            Object.defineProperty(image, 'complete', { value: false, configurable: true });
            true;
            """)
            let inFlight = try await webView.evaluateJavaScript(EmailPreviewSnapshotSettlePolicy.workInFlightScript)
            XCTAssertEqual(inFlight as? Bool, expected, html)
            let result = try await webView.evaluateJavaScript(HTMLPreviewSnapshotImageOutcomeScript.script(captureWidth: 280, captureHeight: 320))
            let outcome = try XCTUnwrap(HTMLPreviewSnapshotImageOutcome(scriptResult: result))
            XCTAssertEqual(outcome.isComplete(unavailableContentIDs: []), !expected, html)
        }
    }

    func testRender_slowSrcsetOnlyImageInCapture_isWaitedFor() async throws {
        let image = Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7")!
        var response = Data("HTTP/1.1 200 OK\r\nContent-Type: image/gif\r\nContent-Length: \(image.count)\r\nConnection: close\r\n\r\n".utf8)
        response.append(image)
        let server = try LoopbackConnectionRecorder(response: response, responseDelay: 1.5)
        try server.start()
        defer { server.stop() }
        let rules = EmailWebContentNetworkRules(compile: EmailWebContentNetworkRules.storeCompiler(makeStore: EmailWebContentNetworkRules.temporaryStore), encodedRuleList: "[]")
        let permitted = await rules.waitUntilLoadingPermitted(timeoutNanoseconds: 10_000_000_000)
        XCTAssertTrue(permitted)
        let renderer = EmailPreviewSnapshotRenderer(networkRules: rules)
        let start = Date()
        let result = try await renderer.render(request: EmailPreviewSnapshotRequest(html: "<html><body><img srcset='http://127.0.0.1:\(server.port)/slow.gif 1x' width='120' height='80'><div style='height:2000px'></div></body></html>", cacheKey: UUID().uuidString, containerWidth: 280, isDarkMode: false, senderEmail: nil, message: nil))
        XCTAssertGreaterThan(Date().timeIntervalSince(start), 1.4)
        XCTAssertTrue(result.isComplete)
        XCTAssertTrue(server.recordedRequestLines.contains { $0.contains("/slow.gif") })
    }

    func testRender_slowPictureSourceImageInCapture_isWaitedFor() async throws {
        let image = Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7")!
        var response = Data("HTTP/1.1 200 OK\r\nContent-Type: image/gif\r\nContent-Length: \(image.count)\r\nConnection: close\r\n\r\n".utf8)
        response.append(image)
        let server = try LoopbackConnectionRecorder(response: response, responseDelay: 1.5)
        try server.start()
        defer { server.stop() }
        let rules = EmailWebContentNetworkRules(compile: EmailWebContentNetworkRules.storeCompiler(makeStore: EmailWebContentNetworkRules.temporaryStore), encodedRuleList: "[]")
        let permitted = await rules.waitUntilLoadingPermitted(timeoutNanoseconds: 10_000_000_000)
        XCTAssertTrue(permitted)
        let renderer = EmailPreviewSnapshotRenderer(networkRules: rules)
        let start = Date()
        let result = try await renderer.render(request: EmailPreviewSnapshotRequest(html: "<html><body><picture><source srcset='http://127.0.0.1:\(server.port)/slow.gif 1x'><img width='120' height='80'></picture><div style='height:2000px'></div></body></html>", cacheKey: UUID().uuidString, containerWidth: 280, isDarkMode: false, senderEmail: nil, message: nil))
        XCTAssertGreaterThan(Date().timeIntervalSince(start), 1.4)
        XCTAssertTrue(result.isComplete)
        XCTAssertTrue(server.recordedRequestLines.contains { $0.contains("/slow.gif") })
    }

    func testSettleProbeScript_dataImage_answersIdle() async throws {
        let (webView, delegate) = try makeLoadedWebView()
        let loaded = expectation(description: "loaded")
        delegate.onFinish = { loaded.fulfill() }
        webView.loadHTMLString("<html><body><img src='\(transparentGIF)'></body></html>", baseURL: nil)
        await fulfillment(of: [loaded], timeout: 10)
        let pending = try await webView.evaluateJavaScript(EmailPreviewSnapshotSettlePolicy.workInFlightScript)
        XCTAssertEqual(pending as? Bool, false)
    }

    func testRender_lazyImages_matchEagerVisiblePixels() async throws {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).pngData { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }
        var response = Data("HTTP/1.1 200 OK\r\nContent-Type: image/png\r\nContent-Length: \(image.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8)
        response.append(image)
        let server = try LoopbackConnectionRecorder(response: response)
        try server.start()
        defer { server.stop() }
        let rules = EmailWebContentNetworkRules(compile: EmailWebContentNetworkRules.storeCompiler(makeStore: EmailWebContentNetworkRules.temporaryStore), encodedRuleList: "[]")
        let permitted = await rules.waitUntilLoadingPermitted(timeoutNanoseconds: 10_000_000_000)
        XCTAssertTrue(permitted)
        func html(_ label: String) -> String {
            let images = (0..<24).map { index in
                let gap = index < 4 ? 40 : 1500
                return "<div style='height:\(gap)px'><img style='width:40px;height:40px' src='http://127.0.0.1:\(server.port)/\(label)-\(index).gif'></div>"
            }.joined()
            return "<html><body>\(images)</body></html>"
        }
        let eager = try EmailPreviewSnapshotRenderSession(request: EmailPreviewSnapshotRequest(html: html("eager"), cacheKey: UUID().uuidString, containerWidth: 280, isDarkMode: false, senderEmail: nil, message: nil), networkRules: rules)
        let eagerImage = try await eager.render().image
        let renderer = EmailPreviewSnapshotRenderer(networkRules: rules)
        let lazyImage = try await renderer.render(request: EmailPreviewSnapshotRequest(html: html("lazy"), cacheKey: UUID().uuidString, containerWidth: 280, isDarkMode: false, senderEmail: nil, message: nil)).image
        XCTAssertEqual(eagerImage.pngData(), lazyImage.pngData())
        let cgImage = try XCTUnwrap(lazyImage.cgImage)
        let width = cgImage.width, height = cgImage.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = try XCTUnwrap(CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        XCTAssertTrue(stride(from: 0, to: pixels.count, by: 4).contains { pixels[$0] > 200 && pixels[$0 + 1] < 60 && pixels[$0 + 2] < 60 })
        let requests = server.recordedRequestLines
        XCTAssertEqual(requests.filter { $0.contains("/eager-") }.count, 24)
        let lazyCount = requests.filter { $0.contains("/lazy-") }.count
        XCTAssertLessThanOrEqual(lazyCount, 8)
        print("Synthetic snapshot images: eager=24 lazy=\(lazyCount); image bytes eager=\(24 * image.count) lazy=\(lazyCount * image.count)")
        for index in 0..<4 { XCTAssertTrue(requests.contains { $0.contains("/lazy-\(index).gif") }) }
    }

    func testRender_slowImageBelowTheCapture_doesNotHoldTheRender() async throws {
        let image = Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7")!
        var response = Data("HTTP/1.1 200 OK\r\nContent-Type: image/gif\r\nContent-Length: \(image.count)\r\nConnection: close\r\n\r\n".utf8)
        response.append(image)
        let server = try LoopbackConnectionRecorder(response: response, responseDelay: 6)
        try server.start()
        defer { server.stop() }
        let rules = EmailWebContentNetworkRules(compile: EmailWebContentNetworkRules.storeCompiler(makeStore: EmailWebContentNetworkRules.temporaryStore), encodedRuleList: "[]")
        let permitted = await rules.waitUntilLoadingPermitted(timeoutNanoseconds: 10_000_000_000)
        XCTAssertTrue(permitted)
        let renderer = EmailPreviewSnapshotRenderer(networkRules: rules)
        let start = Date()
        let result = try await renderer.render(request: EmailPreviewSnapshotRequest(html: "<html><body><div style='height:20000px'>Top</div><img width='400' height='200' src='http://127.0.0.1:\(server.port)/slow.gif'></body></html>", cacheKey: UUID().uuidString, containerWidth: 280, isDarkMode: false, senderEmail: nil, message: nil))
        XCTAssertLessThan(Date().timeIntervalSince(start), 4.0)
        XCTAssertTrue(result.isComplete)
    }

    func testRender_slowDimensionlessImageInTheCapture_isWaitedFor() async throws {
        let image = Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7")!
        var response = Data("HTTP/1.1 200 OK\r\nContent-Type: image/gif\r\nContent-Length: \(image.count)\r\nConnection: close\r\n\r\n".utf8)
        response.append(image)
        let server = try LoopbackConnectionRecorder(response: response, responseDelay: 1.5)
        try server.start()
        defer { server.stop() }
        let rules = EmailWebContentNetworkRules(compile: EmailWebContentNetworkRules.storeCompiler(makeStore: EmailWebContentNetworkRules.temporaryStore), encodedRuleList: "[]")
        let permitted = await rules.waitUntilLoadingPermitted(timeoutNanoseconds: 10_000_000_000)
        XCTAssertTrue(permitted)
        let renderer = EmailPreviewSnapshotRenderer(networkRules: rules)
        let start = Date()
        let result = try await renderer.render(request: EmailPreviewSnapshotRequest(html: "<html><body><img src='http://127.0.0.1:\(server.port)/slow.gif'><div style='height:2000px'></div></body></html>", cacheKey: UUID().uuidString, containerWidth: 280, isDarkMode: false, senderEmail: nil, message: nil))
        XCTAssertGreaterThan(Date().timeIntervalSince(start), 1.4)
        XCTAssertTrue(result.isComplete)
    }

    func testPendingImage_displayNoneDoesNotHoldCapture() async throws {
        let configuration = WKWebViewConfiguration()
        let handler = PendingImageSchemeHandler()
        let requested = expectation(description: "image request remains unanswered")
        handler.onStart = { requested.fulfill() }
        configuration.setURLSchemeHandler(handler, forURLScheme: "cid")
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 280, height: 320), configuration: configuration)
        let delegate = FinishReportingDelegate()
        webView.navigationDelegate = delegate
        let loaded = expectation(description: "loaded")
        delegate.onFinish = { loaded.fulfill() }
        webView.loadHTMLString("<html><body></body></html>", baseURL: nil)
        await fulfillment(of: [loaded], timeout: 10)
        _ = try await webView.evaluateJavaScript("document.body.innerHTML = '<img id=\"pending\" width=\"120\" height=\"80\" src=\"cid:pending@example.test\">';")
        await fulfillment(of: [requested], timeout: 10)
        defer { webView.stopLoading() }

        let captureProbe = HTMLPreviewSnapshotPendingImageScript.script(captureWidth: "280", captureHeight: "320")
        for (display, expectedPending) in [("block", true), ("none", false), ("block", true)] {
            _ = try await webView.evaluateJavaScript("document.getElementById('pending').style.display = '\(display)'")
            let complete = try await webView.evaluateJavaScript("document.getElementById('pending').complete")
            XCTAssertEqual(complete as? Bool, false, display)
            let pending = try await webView.evaluateJavaScript(captureProbe)
            XCTAssertEqual(pending as? Bool, expectedPending, display)
            let work = try await webView.evaluateJavaScript(EmailPreviewSnapshotSettlePolicy.workInFlightScript(pendingImages: captureProbe))
            XCTAssertEqual(work as? Bool, expectedPending, display)
            let raw = try await webView.evaluateJavaScript(HTMLPreviewSnapshotImageOutcomeScript.script(captureWidth: 280, captureHeight: 320))
            let outcome = try XCTUnwrap(HTMLPreviewSnapshotImageOutcome(scriptResult: raw))
            XCTAssertEqual(outcome.isComplete(unavailableContentIDs: []), !expectedPending, display)
        }
    }

    func testRender_hiddenImageInTallCapture_completesWithoutImagePolling() async throws {
        let image = Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7")!
        var response = Data("HTTP/1.1 200 OK\r\nContent-Type: image/gif\r\nContent-Length: \(image.count)\r\nConnection: close\r\n\r\n".utf8)
        response.append(image)
        let server = try LoopbackConnectionRecorder(response: response, responseDelay: 6)
        try server.start()
        defer { server.stop() }
        let rules = EmailWebContentNetworkRules(compile: EmailWebContentNetworkRules.storeCompiler(makeStore: EmailWebContentNetworkRules.temporaryStore), encodedRuleList: "[]")
        let permitted = await rules.waitUntilLoadingPermitted(timeoutNanoseconds: 10_000_000_000)
        XCTAssertTrue(permitted)

        let body = "<div style='height:2000px;background:#f00'>Card</div>"
        func request(_ content: String) -> EmailPreviewSnapshotRequest {
            EmailPreviewSnapshotRequest(html: "<html><body>\(content)\(body)</body></html>", cacheKey: UUID().uuidString, containerWidth: 280, isDarkMode: false, senderEmail: nil, message: nil)
        }
        func capture(_ request: EmailPreviewSnapshotRequest) async throws -> (EmailPreviewSnapshotResult, [UInt64]) {
            let markedHTML = EmailPreviewSnapshotLazyImageMarker.mark(request.html)
            let deadline = Date().addingTimeInterval(45)
            while true {
                var sleeps: [UInt64] = []
                do {
                    let session = try EmailPreviewSnapshotRenderSession(
                        request: request, networkRules: rules, snapshotHTML: markedHTML,
                        settleSleep: { duration in sleeps.append(duration); try await Task.sleep(nanoseconds: duration) }
                    )
                    return (try await session.render(), sleeps)
                } catch where Date() < deadline && PreviewSnapshotRenderRetry.rendersAgain(after: error) {
                    continue
                }
            }
        }
        let (baselineResult, _) = try await capture(request(""))
        let (result, sleeps) = try await capture(request("<img style='display:none' width='120' height='80' src='http://127.0.0.1:\(server.port)/hidden.gif'>"))
        XCTAssertTrue(baselineResult.isComplete)
        XCTAssertTrue(result.isComplete)
        XCTAssertEqual(sleeps.filter { $0 == 100_000_000 }.count, 0)
        XCTAssertEqual(result.displayHeight, 320)
        XCTAssertEqual(result.displayHeight, baselineResult.displayHeight)
        XCTAssertEqual(result.image.pngData(), baselineResult.image.pngData())
        let cgImage = try XCTUnwrap(result.image.cgImage)
        let width = cgImage.width, height = cgImage.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = try XCTUnwrap(CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        let center = ((height / 2) * width + width / 2) * 4
        XCTAssertGreaterThan(pixels[center], 200)
        XCTAssertLessThan(pixels[center + 1], 60)
        XCTAssertLessThan(pixels[center + 2], 60)
    }

    func testRender_invisibleAndHorizontallyOffscreenSlowImages_doNotHoldRender() async throws {
        let image = Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7")!
        var response = Data("HTTP/1.1 200 OK\r\nContent-Type: image/gif\r\nContent-Length: \(image.count)\r\nConnection: close\r\n\r\n".utf8)
        response.append(image)
        let server = try LoopbackConnectionRecorder(response: response, responseDelay: 6)
        try server.start()
        defer { server.stop() }
        let rules = EmailWebContentNetworkRules(compile: EmailWebContentNetworkRules.storeCompiler(makeStore: EmailWebContentNetworkRules.temporaryStore), encodedRuleList: "[]")
        let permitted = await rules.waitUntilLoadingPermitted(timeoutNanoseconds: 10_000_000_000)
        XCTAssertTrue(permitted)
        let variants = [
            "<img style='visibility:hidden' src='URL'>",
            "<div style='opacity:0'><img src='URL'></div>",
            "<div style='width:0;height:0;overflow:hidden'><img src='URL'></div>",
            "<img style='position:absolute;left:1000px' src='URL'>"
        ]
        let renderer = EmailPreviewSnapshotRenderer(networkRules: rules)
        for (index, variant) in variants.enumerated() {
            let imageHTML = variant.replacingOccurrences(of: "URL", with: "http://127.0.0.1:\(server.port)/slow-\(index).gif")
            let start = Date()
            let result = try await renderer.render(request: EmailPreviewSnapshotRequest(html: "<html><body>\(imageHTML)<div style='height:2000px'>Card</div></body></html>", cacheKey: UUID().uuidString, containerWidth: 280, isDarkMode: false, senderEmail: nil, message: nil))
            XCTAssertLessThan(Date().timeIntervalSince(start), 4.0, variant)
            XCTAssertTrue(result.isComplete, variant)
        }
    }

    func testImageOutcome_pendingImage_isIncomplete() {
        let outcome = HTMLPreviewSnapshotImageOutcome(incompleteSources: [], capturedCIDSources: [], isTruncated: false, hasPendingImages: true)
        XCTAssertFalse(outcome.isComplete(unavailableContentIDs: []))
    }

    func testRender_imagesBelowTheCapture_areNotRequested() async throws {
        let image = Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7")!
        var response = Data("HTTP/1.1 200 OK\r\nContent-Type: image/gif\r\nContent-Length: \(image.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8)
        response.append(image)
        let server = try LoopbackConnectionRecorder(response: response)
        try server.start()
        defer { server.stop() }
        let rules = EmailWebContentNetworkRules(compile: EmailWebContentNetworkRules.storeCompiler(makeStore: EmailWebContentNetworkRules.temporaryStore), encodedRuleList: "[]")
        let permitted = await rules.waitUntilLoadingPermitted(timeoutNanoseconds: 10_000_000_000)
        XCTAssertTrue(permitted)
        let images = (0..<24).map { index in
            "<div style='height:1000px'><img src='http://127.0.0.1:\(server.port)/\(index).gif' width='400' height='600'></div>"
        }.joined()
        let renderer = EmailPreviewSnapshotRenderer(networkRules: rules)
        _ = try await renderer.render(request: EmailPreviewSnapshotRequest(html: "<html><body>\(images)</body></html>", cacheKey: UUID().uuidString, containerWidth: 280, isDarkMode: false, senderEmail: nil, message: nil))
        let requests = server.recordedRequestLines
        XCTAssertTrue(requests.contains { $0.contains("/0.gif") })
        XCTAssertLessThan(requests.count, 24)
    }

    /// Synthetic images on a loopback-only server exercise WebKit in the real off-window renderer.
    func testRender_senderLazyImages_loadVisibleImagesOffWindow() async throws {
        let image = Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7")!
        var response = Data("HTTP/1.1 200 OK\r\nContent-Type: image/gif\r\nContent-Length: \(image.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8)
        response.append(image)
        let server = try LoopbackConnectionRecorder(response: response)
        try server.start()
        defer { server.stop() }
        let rules = EmailWebContentNetworkRules(
            compile: EmailWebContentNetworkRules.storeCompiler(makeStore: EmailWebContentNetworkRules.temporaryStore),
            encodedRuleList: "[]"
        )
        let permitted = await rules.waitUntilLoadingPermitted(timeoutNanoseconds: 10_000_000_000)
        XCTAssertTrue(permitted)
        let images = (0..<24).map { index in
            "<div style='height:1000px'><img loading='lazy' src='http://127.0.0.1:\(server.port)/\(index).gif' width='400' height='600'></div>"
        }.joined()
        let renderer = EmailPreviewSnapshotRenderer(networkRules: rules)
        let result = try await renderer.render(request: EmailPreviewSnapshotRequest(
            html: "<html><body>\(images)</body></html>", cacheKey: UUID().uuidString,
            containerWidth: 280, isDarkMode: false, senderEmail: nil, message: nil
        ))
        XCTAssertTrue(result.isComplete)
        let requests = server.recordedRequestLines
        XCTAssertTrue(requests.contains { $0.contains("/0.gif") })
        XCTAssertLessThan(requests.count, 24)
    }

    func testRender_tallPageNothingInFlight_sleepsOnlyFirstSettle() async throws {
        var sleeps: [UInt64] = []
        let session = try EmailPreviewSnapshotRenderSession(
            request: EmailPreviewSnapshotRequest(html: "<html><body><div style='height:2000px'>Tall</div></body></html>", cacheKey: UUID().uuidString, containerWidth: 280, isDarkMode: false, senderEmail: nil, message: nil),
            settleSleep: { duration in sleeps.append(duration); try await Task.sleep(nanoseconds: duration) }
        )
        _ = try await session.render()
        XCTAssertEqual(sleeps, [250_000_000])
    }

    func testRender_shortPage_sleepsBothSettles() async throws {
        var sleeps: [UInt64] = []
        let session = try EmailPreviewSnapshotRenderSession(
            request: EmailPreviewSnapshotRequest(html: "<html><body>Short</body></html>", cacheKey: UUID().uuidString, containerWidth: 280, isDarkMode: false, senderEmail: nil, message: nil),
            settleSleep: { duration in sleeps.append(duration); try await Task.sleep(nanoseconds: duration) }
        )
        _ = try await session.render()
        XCTAssertEqual(sleeps, [250_000_000, 750_000_000])
    }

    /// A corrupt `data:` image in the capture does not make the card incomplete: it is its own
    /// bytes and does not decode at a later render either, so counted it kept the card off disk
    /// for good. (The session's use of the outcome is pinned by the `cid:` test below.)
    ///
    /// Revert-check: counting every scheme in `HTMLPreviewSnapshotImageOutcome.couldLoadAtALaterRender`
    /// fails this.
    func testRender_corruptDataImageInTheCapture_isComplete() async throws {
        let result = try await render(body: #"<p>Card</p><img src="data:image/png;base64,AAAA" width="120" height="80">"#)
        XCTAssertTrue(result.isComplete)
    }

    func testRender_loadedImageOrNoImage_isComplete() async throws {
        let withImage = try await render(body: #"<p>Card</p><img src="\#(transparentGIF)" width="120" height="80">"#)
        let withoutImage = try await render(body: "<p>Card without images</p>")

        XCTAssertTrue(withImage.isComplete)
        XCTAssertTrue(withoutImage.isComplete)
    }

    /// A missing tracking pixel or spacer, and a missing image below what the card captures, do
    /// not make a card incomplete: a dead tracker host would otherwise keep it from ever being
    /// stored. The images are `cid:` ones the scheme handler cannot supply for now, which count
    /// where the capture shows them.
    ///
    /// Revert-check: dropping the 2×2 size skip, or the capture-height skip, from
    /// `HTMLPreviewSnapshotImageOutcomeScript` fails this (each run alone).
    func testRender_brokenPixelOrImageOutsideTheCapture_isComplete() async throws {
        let result = try await render(body: """
        <p>Card</p>
        <img src="cid:pixel@example.com" width="1" height="1">
        <div style="height: 2000px"></div>
        <img src="cid:below@example.com" width="120" height="80">
        """)
        XCTAssertTrue(result.isComplete)
    }

    /// An image the web content refuses on purpose (a private, loopback or single-label host) will
    /// not load at any later render, so it does not make the card incomplete: counted, a router's
    /// or NAS's notification was rendered again every ten minutes for as long as it existed.
    ///
    /// Revert-check: making `HTMLPreviewSnapshotImageOutcome.isBlockedOnPurpose` return false
    /// fails this.
    func testRender_brokenImageOnALoopbackHost_isComplete() async throws {
        let result = try await render(body: #"<p>Card</p><img src="http://127.0.0.1:1/logo.png" width="120" height="80">"#)
        XCTAssertTrue(result.isComplete)
    }

    /// A missing image the reader cannot see, because an ancestor is transparent or clips it away,
    /// or that asks for nothing (lazy-loader markup with only `data-src`), does not make the card
    /// incomplete. The first two are `cid:` images the scheme handler cannot supply for now.
    ///
    /// Revert-check: applying no ancestor state (`stateOf`), or dropping the skip of an `<img>`
    /// with no `src`, in `HTMLPreviewSnapshotImageOutcomeScript` fails this (each run alone).
    func testRender_brokenImageHiddenByAnAncestor_orWithNoSource_isComplete() async throws {
        let result = try await render(body: """
        <p>Card</p>
        <div style="opacity: 0"><img src="cid:transparent@example.com" width="120" height="80"></div>
        <div style="max-height: 0; overflow: hidden"><img src="cid:clipped@example.com" width="120" height="80"></div>
        <img data-src="https://cdn.example.com/lazy.png" width="120" height="80">
        """)
        XCTAssertTrue(result.isComplete)
    }

    /// A `cid:` image the scheme handler could not supply now (here: no message to read, a failed
    /// read) makes the card incomplete only where the capture shows it.
    ///
    /// Revert-check: answering `.notNamed` for a failed lookup in `CIDSchemeHandler`, or ignoring
    /// `HTMLPreviewSnapshotImageOutcome` in the session's `isComplete`, fails the first assertion;
    /// counting every unavailable Content-ID in `HTMLPreviewSnapshotImageOutcome.isComplete` fails
    /// the second.
    func testRender_unavailableCIDImage_isIncompleteOnlyInsideTheCapture() async throws {
        let inside = try await render(body: #"<p>Card</p><img src="cid:logo@example.com" width="120" height="80">"#)
        let below = try await render(body: """
        <p>Card</p>
        <div style="height: 2000px"></div>
        <img src="cid:logo@example.com" width="120" height="80">
        """)

        XCTAssertFalse(inside.isComplete)
        XCTAssertTrue(below.isComplete)
    }

    /// The probe reads each element's style and rect once, however deep the tree and however many
    /// images are in it: the depth and the image count are the sender's, and a probe that walked
    /// every image's ancestors made the render outlast its timeout (5,000 images 500 levels deep
    /// took 12 s in review), which fell back to a live web view. Counted rather than timed: the
    /// page's `getComputedStyle` and `getBoundingClientRect` are wrapped before the probe runs.
    ///
    /// Revert-check: making `stateOf` in `HTMLPreviewSnapshotImageOutcomeScript` keep nothing
    /// (each image then reads every ancestor) fails this.
    func testImageOutcomeScript_deepTreeOfManyImages_readsEachElementOnce() async throws {
        let depth = 300
        let imageCount = 1_000
        let images = String(repeating: #"<img src="data:image/png;base64,AAAA" width="4" height="4">"#, count: imageCount)
        let html = "<html><body style=\"margin:0\">"
            + String(repeating: #"<div style="overflow:hidden">"#, count: depth)
            + images
            + String(repeating: "</div>", count: depth)
            + "</body></html>"
        let (webView, delegate) = try makeLoadedWebView()
        let finished = expectation(description: "loaded")
        delegate.onFinish = { finished.fulfill() }
        webView.loadHTMLString(html, baseURL: nil)
        await fulfillment(of: [finished], timeout: 20)

        _ = try await webView.evaluateJavaScript("""
        window.__probeStyleReads = 0;
        window.__probeRectReads = 0;
        var originalStyle = window.getComputedStyle;
        window.getComputedStyle = function(element, pseudo) {
            window.__probeStyleReads++;
            return originalStyle.call(window, element, pseudo);
        };
        var originalRect = Element.prototype.getBoundingClientRect;
        Element.prototype.getBoundingClientRect = function() {
            window.__probeRectReads++;
            return originalRect.call(this);
        };
        true;
        """)
        let result = try await webView.evaluateJavaScript(
            HTMLPreviewSnapshotImageOutcomeScript.script(captureWidth: 280, captureHeight: 600)
        )
        let countsResult = try await webView.evaluateJavaScript("[window.__probeStyleReads, window.__probeRectReads]")
        let counts = try XCTUnwrap(countsResult as? [Int])

        let outcome = try XCTUnwrap(HTMLPreviewSnapshotImageOutcome(scriptResult: result))
        XCTAssertFalse(outcome.isComplete(unavailableContentIDs: []), "Precondition: the images are in the capture and broken")
        let elements = depth + imageCount + 2
        XCTAssertLessThanOrEqual(counts[0], elements, "Style reads")
        XCTAssertLessThanOrEqual(counts[1], elements, "Rect reads")
    }

    // MARK: - Outcome

    /// The detector's private and reserved hosts, and every IPv6 literal, which the rule list
    /// refuses whole.
    ///
    /// Revert-check: dropping the IPv6-literal branch from
    /// `HTMLPreviewSnapshotImageOutcome.isBlockedOnPurpose` fails this.
    func testImageOutcome_blockedOnPurpose_isTheDetectorsPrivateOrReservedHostsAndEveryIPv6Literal() {
        for source in [
            "http://192.168.0.10/", "https://printer/", "http://[::1]/", "http://router.home.arpa/",
            "https://[2606:4700::1111]/", "https://[2001:4860:4860::8888]:443/",
        ] {
            XCTAssertTrue(HTMLPreviewSnapshotImageOutcome.isBlockedOnPurpose(source), source)
        }
        for source in ["https://cdn.example.com/", "data:", "cid:", "http://", "blob:"] {
            XCTAssertFalse(HTMLPreviewSnapshotImageOutcome.isBlockedOnPurpose(source), source)
        }
    }

    /// What the snapshot leaves out of its count and what gives a sender no base URL
    /// (`EmailSenderBaseURLResolver`) are the same hosts: both ask `PrivateNetworkAddressDetector`,
    /// and a host the one treated as private and the other as public would either keep a card
    /// off disk for good or let a private host be an email's base. A public IPv6 literal is the
    /// one difference, and is left out here: the snapshot counts every IPv6 literal as blocked,
    /// as the rule list does, and a sender at an address literal may still be a base.
    func testImageOutcome_blockedOnPurpose_agreesWithTheSenderBaseURLResolver() {
        let hosts = [
            "127.0.0.1", "127.0.0.1.", "0x7f.1", "192.168.1.1", "10.0.0.8", "[::1]", "storage.local",
            "foo.localhost", "router.home.arpa", "printer.internal", "example.com", "cdn.example.org",
            "mail.google.com", "xn--bcher-kva.example"
        ]
        for host in hosts {
            let blocked = HTMLPreviewSnapshotImageOutcome.isBlockedOnPurpose("https://\(host)/")
            let hasNoBase = EmailSenderBaseURLResolver.baseURL(from: "sender@\(host)") == nil
            XCTAssertEqual(blocked, hasNoBase, host)
        }
    }

    /// Revert-check: replacing the `cid:` intersection in `isComplete` with
    /// `unavailableContentIDs.isEmpty`, dropping the truncation guard, or counting every scheme in
    /// `couldLoadAtALaterRender`, fails this (each run alone).
    func testImageOutcome_isComplete_countsOnlyWhatALaterRenderCouldChange() {
        func outcome(_ incomplete: [String], cids: [String] = [], truncated: Bool = false) -> HTMLPreviewSnapshotImageOutcome {
            HTMLPreviewSnapshotImageOutcome(incompleteSources: incomplete, capturedCIDSources: cids, isTruncated: truncated)
        }

        XCTAssertFalse(outcome(["https://cdn.example.com/"]).isComplete(unavailableContentIDs: []))
        XCTAssertTrue(outcome(["data:", "blob:", "cid:"]).isComplete(unavailableContentIDs: []), "No later render loads these")
        XCTAssertTrue(outcome(["https://[2606:4700::1111]/"]).isComplete(unavailableContentIDs: []))
        XCTAssertTrue(outcome(["http://10.0.0.1/", "https://nas/"]).isComplete(unavailableContentIDs: []))
        XCTAssertFalse(outcome([], truncated: true).isComplete(unavailableContentIDs: []))
        XCTAssertFalse(
            outcome([], cids: ["cid:%3CLogo@Example.COM%3E"]).isComplete(unavailableContentIDs: ["logo@example.com"])
        )
        XCTAssertTrue(
            outcome([], cids: ["cid:banner@example.com"]).isComplete(unavailableContentIDs: ["logo@example.com"]),
            "An unavailable image outside the capture does not count"
        )
    }

    func testImageOutcome_readsTheScriptsResult_andNothingElse() {
        let read = HTMLPreviewSnapshotImageOutcome(scriptResult: [
            "incomplete": ["https://cdn.example.com/"],
            "cids": ["cid:logo@example.com"],
            "truncated": false
        ] as [String: Any])

        XCTAssertEqual(
            read,
            HTMLPreviewSnapshotImageOutcome(
                incompleteSources: ["https://cdn.example.com/"],
                capturedCIDSources: ["cid:logo@example.com"],
                isTruncated: false
            )
        )
        XCTAssertNil(HTMLPreviewSnapshotImageOutcome(scriptResult: NSNumber(value: 0)))
        XCTAssertNil(HTMLPreviewSnapshotImageOutcome(scriptResult: nil))
    }

    // MARK: - Cache

    /// Revert-check: removing the `guard isComplete` branch from `EmailPreviewSnapshotCache.store`
    /// writes the incomplete snapshot to disk and fails the fresh cache's load.
    func testCache_incompleteSnapshot_isServedFromMemoryOnly_untilItsLifetimeEnds() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_000_000))
        let cache = EmailPreviewSnapshotCache(
            cacheDirectory: tempDirectory,
            incompleteEntryLifetime: 600,
            now: { clock.now }
        )

        let stored = await cache.store(
            image: makeImage(),
            displayHeight: 210,
            pixelScale: 2,
            isComplete: false,
            for: "incomplete-key"
        )

        XCTAssertNotNil(stored)
        let loadedNow = await cache.load(for: "incomplete-key")
        XCTAssertEqual(loadedNow?.displayHeight, 210)
        let freshCache = EmailPreviewSnapshotCache(cacheDirectory: tempDirectory)
        let loadedAcrossLaunches = await freshCache.load(for: "incomplete-key")
        XCTAssertNil(loadedAcrossLaunches, "Nothing incomplete is on disk")

        clock.now = clock.now.addingTimeInterval(601)
        let loadedLater = await cache.load(for: "incomplete-key")
        XCTAssertNil(loadedLater, "After its lifetime the card renders again")
    }

    /// A complete render replaces an incomplete one and goes to disk.
    func testCache_completeSnapshot_replacesTheIncompleteOne_onDisk() async throws {
        let cache = EmailPreviewSnapshotCache(cacheDirectory: tempDirectory)
        _ = await cache.store(image: makeImage(), displayHeight: 200, pixelScale: 2, isComplete: false, for: "key")

        _ = await cache.store(image: makeImage(), displayHeight: 240, pixelScale: 2, isComplete: true, for: "key")

        let incompleteCount = await cache.incompleteEntryCountForTesting
        XCTAssertEqual(incompleteCount, 0)
        let fresh = await EmailPreviewSnapshotCache(cacheDirectory: tempDirectory).load(for: "key")
        XCTAssertEqual(fresh?.displayHeight, 240)
    }

    /// The memory tier is account state: closing account work empties it.
    ///
    /// Revert-check: removing `removeAllIncomplete()` from `closeAccountWorkAndClear` fails this.
    func testCache_incompleteTier_isClearedAtTheAccountBoundary() async throws {
        let cache = EmailPreviewSnapshotCache(cacheDirectory: tempDirectory)
        _ = await cache.store(image: makeImage(), displayHeight: 200, pixelScale: 2, isComplete: false, for: "c")

        try await cache.closeAccountWorkAndClear()
        try await cache.reopenAccountWork()

        let clearedCount = await cache.incompleteEntryCountForTesting
        XCTAssertEqual(clearedCount, 0)
        let afterReopen = await cache.load(for: "c")
        XCTAssertNil(afterReopen)
    }

    /// The memory tier is bounded by its images' bytes and drops the least recently used card,
    /// not the one stored first: a card shown again stays.
    ///
    /// Revert-check: removing the `lastUse` refresh from `load(for:)` drops "a" instead of "b"
    /// and fails this.
    func testCache_incompleteTier_isBoundedByBytes_leastRecentlyUsedFirst() async throws {
        let imageBytes = try XCTUnwrap(makeImage().jpegData(compressionQuality: 0.82)).count
        let cache = EmailPreviewSnapshotCache(
            cacheDirectory: tempDirectory,
            maxIncompleteBytes: imageBytes * 2 + imageBytes / 2
        )
        for key in ["a", "b"] {
            _ = await cache.store(image: makeImage(), displayHeight: 200, pixelScale: 2, isComplete: false, for: key)
        }
        let shownAgain = await cache.load(for: "a")
        XCTAssertNotNil(shownAgain)

        _ = await cache.store(image: makeImage(), displayHeight: 200, pixelScale: 2, isComplete: false, for: "c")

        let boundedCount = await cache.incompleteEntryCountForTesting
        XCTAssertEqual(boundedCount, 2)
        let a = await cache.load(for: "a")
        let b = await cache.load(for: "b")
        let c = await cache.load(for: "c")
        XCTAssertNotNil(a, "The card shown again is the most recently used")
        XCTAssertNil(b, "The least recently used card is dropped")
        XCTAssertNotNil(c)
    }

    /// An image larger than the whole bound is kept alone rather than dropped on arrival.
    ///
    /// Revert-check: removing `incompleteEntries.count > 1` from `storeIncomplete`'s loop fails
    /// this.
    func testCache_incompleteTier_keepsAnImageLargerThanTheBoundAlone() async throws {
        let imageBytes = try XCTUnwrap(makeImage().jpegData(compressionQuality: 0.82)).count
        let largeBytes = try XCTUnwrap(makeImage(side: 400).jpegData(compressionQuality: 0.82)).count
        XCTAssertGreaterThan(largeBytes, imageBytes * 2, "Precondition: the large image is past the bound alone")
        let cache = EmailPreviewSnapshotCache(cacheDirectory: tempDirectory, maxIncompleteBytes: imageBytes * 2)
        _ = await cache.store(image: makeImage(), displayHeight: 200, pixelScale: 2, isComplete: false, for: "small")

        _ = await cache.store(
            image: makeImage(side: 400),
            displayHeight: 200,
            pixelScale: 2,
            isComplete: false,
            for: "large"
        )

        let count = await cache.incompleteEntryCountForTesting
        XCTAssertEqual(count, 1)
        let large = await cache.load(for: "large")
        XCTAssertNotNil(large)
    }

    /// A stored snapshot's age is measured on the cache's one clock, as the memory tier's
    /// lifetime is.
    ///
    /// Revert-check: putting `Date()` back for `now()` in `load(for:)`'s age check fails this.
    func testCache_diskTierAge_isMeasuredOnTheInjectedClock() async throws {
        let clock = TestClock(Date())
        let cache = EmailPreviewSnapshotCache(
            cacheDirectory: tempDirectory,
            maxCacheAge: 60,
            now: { clock.now }
        )
        _ = await cache.store(image: makeImage(), displayHeight: 200, pixelScale: 2, isComplete: true, for: "aged")
        let fresh = await cache.load(for: "aged")
        XCTAssertNotNil(fresh)

        clock.now = clock.now.addingTimeInterval(61)

        let aged = await cache.load(for: "aged")
        XCTAssertNil(aged)
    }

    /// The render diagnostics name the tier a snapshot went to, so a memory-only store does not
    /// read as one on disk.
    func testStoredTier_namesWhereTheSnapshotWent() {
        XCTAssertEqual(EmailPreviewSnapshotStoredTier(stored: true, isComplete: true), .disk)
        XCTAssertEqual(EmailPreviewSnapshotStoredTier(stored: true, isComplete: false), .memory)
        XCTAssertEqual(EmailPreviewSnapshotStoredTier(stored: false, isComplete: true), .none)
    }

    // MARK: - View model

    /// An incomplete render is shown, as any render is, and is not a failure, which would swap the
    /// card for a live web view; it is only not stored on disk.
    ///
    /// Revert-check: passing `isComplete: true` from `EmailPreviewSnapshotViewModel.loadSnapshot`
    /// to the cache fails the fresh cache's load.
    func testViewModel_incompleteRender_isShown_andNotStoredOnDisk() async {
        let cache = EmailPreviewSnapshotCache(cacheDirectory: tempDirectory)
        let renderer = IncompleteResultRenderer(image: makeImage())
        let viewModel = EmailPreviewSnapshotViewModel(cache: cache, renderer: renderer)
        let html = "<html><body>Incomplete preview</body></html>"
        let cacheKey = EmailPreviewSnapshotCacheKey.make(
            previewCacheKey: "incomplete-message|source",
            renderedHTML: html,
            containerWidth: 300,
            isDarkMode: false
        )

        await viewModel.loadSnapshot(
            htmlContent: html,
            previewCacheKey: "incomplete-message|source",
            isDarkMode: false,
            senderEmail: "sender@example.com",
            message: nil,
            messageId: "incomplete-message",
            containerWidth: 300
        )

        XCTAssertNotNil(viewModel.snapshotImage)
        XCTAssertFalse(viewModel.didFail)
        XCTAssertEqual(viewModel.displayHeight, 230)
        XCTAssertEqual(viewModel.completedCacheKey, cacheKey)
        let onDisk = await EmailPreviewSnapshotCache(cacheDirectory: tempDirectory).load(for: cacheKey)
        XCTAssertNil(onDisk)
    }

    // MARK: - Fixtures

    private func render(body: String) async throws -> EmailPreviewSnapshotResult {
        try await renderRetryingWebKitStartupTimeouts(
            EmailPreviewSnapshotRequest(
                html: "<html><body>\(body)</body></html>",
                cacheKey: "completeness-\(UUID().uuidString)",
                containerWidth: 280,
                isDarkMode: false,
                senderEmail: nil,
                message: nil
            )
        )
    }

    /// A web view in a shown window, with a delegate that reports the load's end.
    private func makeLoadedWebView() throws -> (WKWebView, FinishReportingDelegate) {
        let window = try makeTestHostWindow()
        window.frame = CGRect(x: 0, y: 0, width: 280, height: 800)
        window.isHidden = false
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 280, height: 800))
        let delegate = FinishReportingDelegate()
        webView.navigationDelegate = delegate
        window.addSubview(webView)
        addTeardownBlock { @MainActor in
            webView.removeFromSuperview()
            window.isHidden = true
        }
        return (webView, delegate)
    }

    private func makeImage(side: CGFloat = 20) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
            UIColor.systemOrange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: side / 2, height: side / 3))
        }
    }
}

/// A clock the test moves. `@unchecked Sendable`: only the test's main-actor body sets and reads
/// it, between the cache's awaits.
private final class TestClock: @unchecked Sendable {
    var now: Date

    init(_ now: Date) {
        self.now = now
    }
}

@MainActor
private final class FinishReportingDelegate: NSObject, WKNavigationDelegate {
    var onFinish: (() -> Void)?

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        onFinish?()
    }

    /// A delegate the app's rule requires; a test view that dies reloads nothing.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {}
}

private final class PendingImageSchemeHandler: NSObject, WKURLSchemeHandler {
    var onStart: (() -> Void)?

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) { onStart?() }
    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}

@MainActor
private final class IncompleteResultRenderer: EmailPreviewSnapshotRendering {
    private let image: UIImage

    init(image: UIImage) {
        self.image = image
    }

    func render(request: EmailPreviewSnapshotRequest) async throws -> EmailPreviewSnapshotResult {
        EmailPreviewSnapshotResult(
            image: image,
            displayHeight: 230,
            pixelScale: 2,
            cacheKey: request.cacheKey,
            isComplete: false
        )
    }
}
#endif
