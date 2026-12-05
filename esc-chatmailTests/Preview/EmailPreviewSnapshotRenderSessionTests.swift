import WebKit
#if os(iOS)
import UIKit
#endif
import XCTest
@testable import esc_chatmail

/// The off-screen snapshot render's own `WKWebView`, ended by a WebContent process termination.
@MainActor
final class EmailPreviewSnapshotRenderSessionTests: XCTestCase {
    func testRenderSession_webContentTermination_dropsPooledView() async throws {
        let rules = EmailWebContentNetworkRules.shared
        let permitted = await rules.waitUntilLoadingPermitted(timeoutNanoseconds: 10_000_000_000)
        XCTAssertTrue(permitted)
        let pool = EmailPreviewSnapshotWebViewPool()
        let session = try EmailPreviewSnapshotRenderSession(request: EmailPreviewSnapshotRequest(html: "<html><body>Card</body></html>", cacheKey: UUID().uuidString, containerWidth: 280, isDarkMode: false, senderEmail: nil, message: nil), networkRules: rules, pool: pool)
        let render = Task { @MainActor in try await session.render() }
        await waitUntil { session.isAwaitingRenderForTesting }
        session.webViewWebContentProcessDidTerminate(WKWebView(frame: .zero))
        _ = try? await render.value
        XCTAssertEqual(pool.idleCountForTesting, 0)
        let renderer = EmailPreviewSnapshotRenderer(scheduler: EmailPreviewSnapshotRenderScheduler(maxConcurrentRenders: 1), pool: pool, networkRules: rules)
        _ = try await renderer.render(request: EmailPreviewSnapshotRequest(html: "<html><body>Card</body></html>", cacheKey: UUID().uuidString, containerWidth: 280, isDarkMode: false, senderEmail: nil, message: nil))
        let idle = try XCTUnwrap(pool.idleWebViewForTesting)
        pool.webViewWebContentProcessDidTerminate(idle)
        XCTAssertEqual(pool.idleCountForTesting, 0)
    }

    func testPool_viewMadeWithoutRules_isNotReusedOnceRulesReady() async throws {
        var clock = Date(timeIntervalSince1970: 1_000_000)
        var calls = 0
        let compile = EmailWebContentNetworkRules.storeCompiler(makeStore: EmailWebContentNetworkRules.temporaryStore)
        let rules = EmailWebContentNetworkRules(compile: { id, source, completion in
            calls += 1
            if calls <= 2 { completion(nil, CocoaError(.fileWriteOutOfSpace)) }
            else { compile(id, source, completion) }
        }, retryInterval: 60, now: { clock })
        let permitted = await rules.waitUntilLoadingPermitted(timeoutNanoseconds: 10_000_000_000)
        XCTAssertTrue(permitted)
        XCTAssertEqual(rules.state, .unavailable)
        let pool = EmailPreviewSnapshotWebViewPool()
        let old = try pool.checkout(networkRules: rules, frame: CGRect(x: 0, y: 0, width: 280, height: 320))
        pool.checkin(old, discard: false)
        clock.addTimeInterval(61)
        _ = rules.attach(to: WKUserContentController())
        let ready = await rules.waitUntilLoadingPermitted(timeoutNanoseconds: 10_000_000_000)
        XCTAssertTrue(ready)
        XCTAssertEqual(rules.state, .ready)
        let fresh = try pool.checkout(networkRules: rules, frame: CGRect(x: 0, y: 0, width: 280, height: 320))
        XCTAssertFalse(old.webView === fresh.webView)
        XCTAssertTrue(fresh.hasNetworkRules)
    }

    #if os(iOS)
    func testPool_memoryAndBackgroundRetireIdleAndCheckedOutViews() async throws {
        let rules = EmailWebContentNetworkRules.shared
        let permitted = await rules.waitUntilLoadingPermitted(timeoutNanoseconds: 10_000_000_000)
        XCTAssertTrue(permitted)
        let center = NotificationCenter()
        let pool = EmailPreviewSnapshotWebViewPool(memoryPressure: MemoryPressureEventSource(notificationCenter: center), background: AppBackgroundEventSource(notificationCenter: center))
        let frame = CGRect(x: 0, y: 0, width: 280, height: 320)
        let active = try pool.checkout(networkRules: rules, frame: frame)
        let idle = try pool.checkout(networkRules: rules, frame: frame)
        pool.checkin(idle, discard: false)
        center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        XCTAssertEqual(pool.idleCountForTesting, 0)
        pool.checkin(active, discard: false)
        XCTAssertEqual(pool.idleCountForTesting, 0)
        let backgrounded = try pool.checkout(networkRules: rules, frame: frame)
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        pool.checkin(backgrounded, discard: false)
        XCTAssertEqual(pool.idleCountForTesting, 0)
    }

    #endif

    func testRenderSession_lateFailureFromPriorNavigation_doesNotEndNewRender() async throws {
        let rules = EmailWebContentNetworkRules.shared
        let permitted = await rules.waitUntilLoadingPermitted(timeoutNanoseconds: 10_000_000_000)
        XCTAssertTrue(permitted)
        let pool = EmailPreviewSnapshotWebViewPool()
        func request() -> EmailPreviewSnapshotRequest {
            EmailPreviewSnapshotRequest(html: "<html><body>Card</body></html>", cacheKey: UUID().uuidString, containerWidth: 280, isDarkMode: false, senderEmail: nil, message: nil)
        }
        let first = try EmailPreviewSnapshotRenderSession(request: request(), networkRules: rules, pool: pool)
        _ = try await first.render()
        let oldNavigation = try XCTUnwrap(first.navigationForTesting)
        let second = try EmailPreviewSnapshotRenderSession(request: request(), networkRules: rules, pool: pool)
        let rendering = Task { @MainActor in try await second.render() }
        await waitUntil { second.isAwaitingRenderForTesting }
        second.webView(WKWebView(frame: .zero), didFailProvisionalNavigation: oldNavigation, withError: URLError(.cancelled))
        _ = try await rendering.value
        XCTAssertEqual(pool.idleCountForTesting, 1)
    }

    // Revert-check: fails if `EmailPreviewSnapshotRenderSession.webViewWebContentProcessDidTerminate`
    // is removed. The render then waits out its 5 s timeout and throws `.timeout` (and WebKit is
    // left to reload the dead view by itself, which for a load in progress fetched its base URL).
    func testWebContentTermination_failsTheRenderAtOnceWithTheTerminationError() async throws {
        let session = try EmailPreviewSnapshotRenderSession(
            request: EmailPreviewSnapshotRequest(
                html: "<html><body><p>Preview</p></body></html>",
                cacheKey: "terminated-render-\(UUID().uuidString)",
                containerWidth: 280,
                isDarkMode: false,
                senderEmail: "news@sender.example",
                message: nil
            )
        )
        let start = Date()
        let render = Task { @MainActor in
            try await session.render()
        }
        await waitUntil { session.isAwaitingRenderForTesting }

        // Called through the protocol's optional requirement, as WebKit finds it.
        let delegate: any WKNavigationDelegate = session
        delegate.webViewWebContentProcessDidTerminate?(WKWebView(frame: .zero))

        do {
            _ = try await render.value
            XCTFail("A render whose WebContent process died must not succeed")
        } catch EmailPreviewSnapshotRenderError.navigationFailed(let underlying) {
            let nsError = underlying as NSError
            XCTAssertEqual(nsError.domain, WKErrorDomain)
            XCTAssertEqual(nsError.code, WKError.Code.webContentProcessTerminated.rawValue)
        } catch {
            XCTFail("Expected navigationFailed(webContentProcessTerminated), got \(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 4.0, "The render must not wait for its timeout")
        XCTAssertFalse(session.isAwaitingRenderForTesting)
    }

    private func waitUntil(
        timeout: TimeInterval = 5.0,
        pollIntervalNanoseconds: UInt64 = 10_000_000,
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
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
    }
}
