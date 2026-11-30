#if os(iOS)
import UIKit
#endif
import WebKit
import XCTest
@testable import esc_chatmail

private func withEnvironmentValue(
    _ value: String?,
    for key: String,
    run body: () throws -> Void
) rethrows {
    let previousValue = getenv(key).map { String(cString: $0) }
    if let value {
        _ = setenv(key, value, 1)
    } else {
        _ = unsetenv(key)
    }
    defer {
        if let previousValue {
            _ = setenv(key, previousValue, 1)
        } else {
            _ = unsetenv(key)
        }
    }
    try body()
}

final class FullEmailWebViewPoolBookkeepingTests: XCTestCase {
    func testTouchKeepsMostRecentlyUsedAndDoesNotEvictUnderCapacity() {
        var pool = FullEmailWebViewPoolBookkeeping(capacity: 3)
        XCTAssertEqual(pool.touch("a"), [])
        XCTAssertEqual(pool.touch("b"), [])
        XCTAssertEqual(pool.touch("c"), [])
        XCTAssertEqual(pool.order, ["a", "b", "c"])
    }

    func testTouchEvictsLeastRecentlyUsedOverCapacity() {
        var pool = FullEmailWebViewPoolBookkeeping(capacity: 2)
        XCTAssertEqual(pool.touch("a"), [])
        XCTAssertEqual(pool.touch("b"), [])
        // "c" overflows capacity → "a" (LRU) evicted.
        XCTAssertEqual(pool.touch("c"), ["a"])
        XCTAssertEqual(pool.order, ["b", "c"])
    }

    func testReTouchRefreshesRecencySoADifferentEntryIsEvicted() {
        var pool = FullEmailWebViewPoolBookkeeping(capacity: 2)
        _ = pool.touch("a")
        _ = pool.touch("b")
        // Re-touch "a" → it becomes most-recently-used; "b" is now LRU.
        _ = pool.touch("a")
        XCTAssertEqual(pool.order, ["b", "a"])
        XCTAssertEqual(pool.touch("c"), ["b"])
        XCTAssertEqual(pool.order, ["a", "c"])
    }

    func testTouchIsIdempotentForSameId() {
        var pool = FullEmailWebViewPoolBookkeeping(capacity: 3)
        _ = pool.touch("a")
        XCTAssertEqual(pool.touch("a"), [])
        XCTAssertEqual(pool.order, ["a"])
    }

    func testRemoveDropsEntry() {
        var pool = FullEmailWebViewPoolBookkeeping(capacity: 3)
        _ = pool.touch("a")
        _ = pool.touch("b")
        pool.remove("a")
        XCTAssertEqual(pool.order, ["b"])
    }

    func testRemoveAllClears() {
        var pool = FullEmailWebViewPoolBookkeeping(capacity: 3)
        _ = pool.touch("a")
        _ = pool.touch("b")
        pool.removeAll()
        XCTAssertEqual(pool.order, [])
    }

    func testCapacityIsAtLeastOne() {
        var pool = FullEmailWebViewPoolBookkeeping(capacity: 0)
        XCTAssertEqual(pool.touch("a"), [])
        XCTAssertEqual(pool.touch("b"), ["a"])
        XCTAssertEqual(pool.order, ["b"])
    }
}

final class FullEmailRemoteImageFallbackBookkeepingTests: XCTestCase {
    private func makeRequest(messageId: String = "message-1") -> OriginalEmailWarmRequest {
        OriginalEmailWarmRequest(
            messageId: messageId,
            bodyStorageURI: "file:///tmp/\(messageId).html",
            bodyText: "Body",
            senderEmail: "sender@example.com",
            subject: "Subject"
        )
    }

    func testGenerationStartsAtZero() {
        let bookkeeping = FullEmailRemoteImageFallbackBookkeeping()

        XCTAssertEqual(bookkeeping.generation(for: "message-1"), 0)
        XCTAssertTrue(bookkeeping.isCurrent(messageId: "message-1", generation: 0))
    }

    func testFallbackWarmInvalidatesStartedWarmGeneration() {
        var bookkeeping = FullEmailRemoteImageFallbackBookkeeping()
        let startedGeneration = bookkeeping.generation(for: "message-1")

        bookkeeping.markFallbackWarmed(messageId: "message-1")

        XCTAssertFalse(bookkeeping.isCurrent(messageId: "message-1", generation: startedGeneration))
        XCTAssertTrue(bookkeeping.isCurrent(messageId: "message-1", generation: startedGeneration + 1))
    }

    func testFallbackWarmForDifferentMessageDoesNotInvalidateStartedWarmGeneration() {
        var bookkeeping = FullEmailRemoteImageFallbackBookkeeping()
        let startedGeneration = bookkeeping.generation(for: "message-1")

        bookkeeping.markFallbackWarmed(messageId: "message-2")

        XCTAssertTrue(bookkeeping.isCurrent(messageId: "message-1", generation: startedGeneration))
    }

    func testRememberedWarmContextSurvivesFallbackGenerationBump() {
        var bookkeeping = FullEmailRemoteImageFallbackBookkeeping()
        let request = makeRequest()
        let context = FullEmailRemoteImageFallbackBookkeeping.WarmContext(request: request)

        bookkeeping.rememberWarmContext(request: request)
        bookkeeping.markFallbackWarmed(messageId: "message-1")

        XCTAssertEqual(bookkeeping.warmContext(for: "message-1"), context)
    }

    func testRemovingWarmContextDropsReplacementRewarmInputs() {
        var bookkeeping = FullEmailRemoteImageFallbackBookkeeping()
        let request = makeRequest()

        bookkeeping.rememberWarmContext(request: request)
        bookkeeping.removeWarmContext(messageId: "message-1")
        bookkeeping.markFallbackWarmed(messageId: "message-1")

        XCTAssertNil(bookkeeping.warmContext(for: "message-1"))
    }

    func testRemoveAllWarmContextsDropsReplacementRewarmInputs() {
        var bookkeeping = FullEmailRemoteImageFallbackBookkeeping()

        bookkeeping.rememberWarmContext(request: makeRequest(messageId: "message-1"))
        bookkeeping.rememberWarmContext(request: makeRequest(messageId: "message-2"))
        bookkeeping.removeAllWarmContexts()

        XCTAssertNil(bookkeeping.warmContext(for: "message-1"))
        XCTAssertNil(bookkeeping.warmContext(for: "message-2"))
    }
}

final class FullEmailPreparedOpenPayloadBookkeepingTests: XCTestCase {
    private func makeRequest(
        messageId: String = "message-1",
        subject: String = "Subject"
    ) -> OriginalEmailWarmRequest {
        OriginalEmailWarmRequest(
            messageId: messageId,
            bodyStorageURI: "file:///tmp/\(messageId).html",
            bodyText: "Body",
            senderEmail: "sender@example.com",
            subject: subject
        )
    }

    private func makePayload(
        messageId: String = "message-1",
        sourceSignature: String = "sha256:source",
        html: String = "<html>body</html>"
    ) -> FullEmailOpenPayload {
        FullEmailOpenPayload(
            messageId: messageId,
            sourceSignature: sourceSignature,
            html: html,
            presentation: .html,
            sourceKind: .html,
            sourceLocation: .messageFile,
            hasHTMLSource: true,
            checkoutAvailability: .warming
        )
    }

    func testStoreAndReadPreparedPayload() {
        var bookkeeping = FullEmailPreparedOpenPayloadBookkeeping()
        let request = makeRequest()
        let payload = makePayload()

        bookkeeping.store(request: request, payload: payload)

        XCTAssertEqual(
            bookkeeping.entry(for: "message-1"),
            FullEmailPreparedOpenPayloadBookkeeping.Entry(
                request: request,
                payload: payload
            )
        )
        XCTAssertEqual(bookkeeping.messageIds, ["message-1"])
    }

    func testStoreReplacesExistingPayloadForMessage() {
        var bookkeeping = FullEmailPreparedOpenPayloadBookkeeping()
        bookkeeping.store(
            request: makeRequest(subject: "Old"),
            payload: makePayload(html: "<html>old</html>")
        )

        let newRequest = makeRequest(subject: "New")
        let newPayload = makePayload(sourceSignature: "sha256:new", html: "<html>new</html>")
        bookkeeping.store(request: newRequest, payload: newPayload)

        XCTAssertEqual(
            bookkeeping.entry(for: "message-1"),
            FullEmailPreparedOpenPayloadBookkeeping.Entry(
                request: newRequest,
                payload: newPayload
            )
        )
        XCTAssertEqual(bookkeeping.messageIds, ["message-1"])
    }

    func testRemoveAndRemoveAllDropPreparedPayloads() {
        var bookkeeping = FullEmailPreparedOpenPayloadBookkeeping()
        bookkeeping.store(
            request: makeRequest(messageId: "message-1"),
            payload: makePayload(messageId: "message-1")
        )
        bookkeeping.store(
            request: makeRequest(messageId: "message-2"),
            payload: makePayload(messageId: "message-2")
        )

        bookkeeping.remove("message-1")

        XCTAssertNil(bookkeeping.entry(for: "message-1"))
        XCTAssertNotNil(bookkeeping.entry(for: "message-2"))

        bookkeeping.removeAll()

        XCTAssertTrue(bookkeeping.messageIds.isEmpty)
    }
}

@MainActor
final class FullEmailWebViewManagerPreparedPayloadEvictionTests: XCTestCase {
    func testBlankDocumentAwaiterBoundsWholeProbeWhenCallbacksNeverArrive() async {
        let webViews = (0..<2).map { _ in
            LayoutAwareWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        }
        var evaluationCount = 0
        var deferredCompletions: [(String?) -> Void] = []
        let awaiter = FullEmailBlankDocumentAwaiter(
            webViews: webViews,
            timeoutNanoseconds: 50_000_000,
            retryNanoseconds: 1_000_000
        ) { _, completion in
            evaluationCount += 1
            deferredCompletions.append(completion)
        }

        let start = Date()
        await awaiter.wait()
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertEqual(evaluationCount, webViews.count)
        XCTAssertLessThan(
            elapsed,
            1.0,
            "The single deadline must bound all readers even when no WebKit callback arrives"
        )

        deferredCompletions.forEach { $0("") }
        try? await Task.sleep(nanoseconds: 10_000_000)
        XCTAssertEqual(
            evaluationCount,
            webViews.count,
            "Late callbacks must not restart polling after the deadline settles"
        )
    }

    func testBlankDocumentAwaiterCancellationUnblocksNeverCompletingProbe() async {
        let webView = LayoutAwareWKWebView(
            frame: .zero,
            configuration: WKWebViewConfiguration()
        )
        var evaluationStarted = false
        var deferredCompletion: ((String?) -> Void)?
        let awaiter = FullEmailBlankDocumentAwaiter(
            webViews: [webView],
            timeoutNanoseconds: 5_000_000_000
        ) { _, completion in
            evaluationStarted = true
            deferredCompletion = completion
        }
        let waitTask = Task { await awaiter.wait() }

        await waitUntil { evaluationStarted }

        let start = Date()
        waitTask.cancel()
        await waitTask.value
        XCTAssertLessThan(
            Date().timeIntervalSince(start),
            1.0,
            "Cancellation must settle the continuation without waiting for the deadline"
        )

        deferredCompletion?("")
        await Task.yield()
    }

    func testWarmWithoutWidthStoresPayloadWithoutWebViewEntry() async throws {
        // Adoption is on by default, but warming without a width still cannot create an off-screen
        // WebView entry: there is no target width to render at, so only the open payload is prepared.
        XCTAssertTrue(
            FullEmailWebViewAdoptionPolicy.isEnabled(
                arguments: [],
                environment: [:]
            )
        )

        let messagesDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "FullEmailWebViewManagerTests-\(UUID().uuidString)"
        )
        let contentHandler = HTMLContentHandler(messagesDirectory: messagesDirectory)
        defer {
            try? FileManager.default.removeItem(at: messagesDirectory)
        }

        let messageId = "payload-only-default-\(UUID().uuidString)"
        _ = contentHandler.saveHTML(simpleHTML(title: "Default disabled"), for: messageId)

        let manager = FullEmailWebViewManager(loader: makeLoader(contentHandler: contentHandler))
        let request = makeRequest(messageId: messageId)

        await manager.warm(request: request, message: nil)

        XCTAssertTrue(manager.hasPreparedPayloadForTesting(messageId: messageId))
        XCTAssertFalse(manager.hasPrerenderedWebViewEntryForTesting(messageId: messageId))
        XCTAssertFalse(manager.isWarmedForTesting(messageId: messageId))

        let prepared = try XCTUnwrap(
            manager.preparedOpenArtifact(
                request: request,
                message: nil,
                width: 390
            )
        )
        XCTAssertEqual(prepared.checkoutAvailability, .warming)
        XCTAssertEqual(prepared.artifact.messageID, messageId)
        let widerPrepared = try XCTUnwrap(
            manager.preparedOpenArtifact(
                request: request,
                message: nil,
                width: 700
            )
        )
        XCTAssertEqual(widerPrepared.artifact.renderSignature, prepared.artifact.renderSignature)
        guard case .html(let preparedHTML) = prepared.artifact.body else {
            return XCTFail("Expected prepared HTML artifact")
        }

        XCTAssertNil(
            manager.checkout(
                messageId: messageId,
                sourceSignature: prepared.artifact.sourceSignature,
                wrappedHTML: preparedHTML,
                message: nil,
                width: 390
            )
        )

        manager.clear()
    }

    /// A row on screen warms the prepared HTML and builds no off-screen WebView, which would load the
    /// original's remote images and open pixels for mail the user has not opened
    /// (architecture review 2026-11, `security-privacy#3`). The control is a reader's view handed
    /// over for another warmed message, which the same manager keeps.
    ///
    /// Revert-check: dropping `preparedPayloads.store` from `FullEmailWebViewManager.warm` fails
    /// the payload half.
    /// HONEST SCOPE: no warm can build a web view since `web-content-rendering#6`'s step 3 took the
    /// width out of `warm`, so the absence half guards that structure, not a branch; no network
    /// request is observed here.
    func testWarmVisibleRow_storesPreparedPayloadAndBuildsNoWebView() async throws {
        let fixture = FullEmailWebViewPoolFixture()
        defer { fixture.remove() }
        let rowMessageId = "visible-row-\(UUID().uuidString)"
        _ = fixture.contentHandler.saveHTML(simpleHTML(title: "Visible row"), for: rowMessageId)

        await fixture.manager.warmVisibleRow(request: makeRequest(messageId: rowMessageId), message: nil)

        XCTAssertTrue(fixture.manager.hasPreparedPayloadForTesting(messageId: rowMessageId))
        XCTAssertFalse(fixture.manager.hasPrerenderedWebViewEntryForTesting(messageId: rowMessageId))

        let control = try await fixture.prepare(html: simpleHTML(title: "Control"))
        try await fixture.handOver(control)
        XCTAssertTrue(
            fixture.manager.hasPrerenderedWebViewEntryForTesting(messageId: control.messageId),
            "Control: this manager keeps a reader's view"
        )
        XCTAssertFalse(fixture.manager.hasPrerenderedWebViewEntryForTesting(messageId: rowMessageId))
    }

    #if os(iOS)
    // Revert-check: fails if `FullEmailWebViewManager.init` stops calling
    // `memoryPressureEventSource.start` with `clear()`. Before, only an
    // iOS-only observer on the default center cleared the pool, so a Mac pool
    // was never released under memory pressure; that observer never sees this
    // test's private center. The warning goes to a private center because one
    // posted to the default center would clear every shared cache in the host.
    //
    // HONEST SCOPE: this drives the source's iOS branch (the memory-warning
    // notification), so it compiles only for iOS. A dispatch memory-pressure
    // event cannot be raised from a test, so nothing covers the Mac branch of
    // `MemoryPressureEventSource.start` delivering to this pool; breaking that
    // branch fails no test.
    func testMemoryWarning_fromInjectedEventSource_clearsIdlePool() async throws {
        let center = NotificationCenter()
        let fixture = FullEmailWebViewPoolFixture(
            memoryPressureEventSource: MemoryPressureEventSource(notificationCenter: center)
        )
        defer { fixture.remove() }
        let prepared = try await fixture.prepare(html: simpleHTML(title: "Memory warning"))
        try await fixture.handOver(prepared)
        XCTAssertTrue(fixture.manager.hasPreparedPayloadForTesting(messageId: prepared.messageId))
        XCTAssertTrue(fixture.manager.hasPrerenderedWebViewEntryForTesting(messageId: prepared.messageId))

        center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)

        XCTAssertFalse(fixture.manager.hasPreparedPayloadForTesting(messageId: prepared.messageId))
        XCTAssertFalse(fixture.manager.hasPrerenderedWebViewEntryForTesting(messageId: prepared.messageId))
    }
    #endif

    /// The adoption kill switch keeps the pool from holding any view: a reader's view is refused.
    ///
    /// Revert-check: dropping `EmailReaderRenderingConfiguration.enablesOffscreenWebViewAdoption`
    /// from `adoptClosedReaderWebView`'s guard fails this.
    func testHandOver_adoptionExplicitlyDisabled_isRefused() async throws {
        let fixture = FullEmailWebViewPoolFixture()
        defer { fixture.remove() }
        let prepared = try await fixture.prepare(html: simpleHTML(title: "Kill switch"))
        let key = FullEmailWebViewAdoptionPolicy.disableEnvironmentKey
        let previous = getenv(key).map { String(cString: $0) }
        _ = setenv(key, "1", 1)
        defer {
            if let previous {
                _ = setenv(key, previous, 1)
            } else {
                _ = unsetenv(key)
            }
        }
        XCTAssertTrue(FullEmailWebViewAdoptionPolicy.explicitlyDisablesPrerenderedWebViewAdoption)

        XCTAssertFalse(fixture.offerHandOver(prepared, webView: fixture.makeReaderWebView()))
        XCTAssertFalse(fixture.manager.hasPrerenderedWebViewEntryForTesting(messageId: prepared.messageId))
        XCTAssertTrue(fixture.manager.hasPreparedPayloadForTesting(messageId: prepared.messageId))
    }

    func testPayloadOnlyEvictionDropsRemoteImageFallbackWarmContext() async throws {
        let messagesDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "FullEmailWebViewManagerTests-\(UUID().uuidString)"
        )
        let contentHandler = HTMLContentHandler(messagesDirectory: messagesDirectory)
        defer {
            try? FileManager.default.removeItem(at: messagesDirectory)
        }

        let firstMessageId = "payload-only-first-\(UUID().uuidString)"
        let secondMessageId = "payload-only-second-\(UUID().uuidString)"
        _ = contentHandler.saveHTML(simpleHTML(title: "First"), for: firstMessageId)
        _ = contentHandler.saveHTML(simpleHTML(title: "Second"), for: secondMessageId)

        let manager = FullEmailWebViewManager(capacity: 1, loader: makeLoader(contentHandler: contentHandler))

        await manager.warm(
            request: makeRequest(messageId: firstMessageId),
            message: nil
        )

        XCTAssertTrue(manager.hasPreparedPayloadForTesting(messageId: firstMessageId))
        XCTAssertTrue(manager.hasRemoteImageFallbackWarmContextForTesting(messageId: firstMessageId))

        await manager.warm(
            request: makeRequest(messageId: secondMessageId),
            message: nil
        )

        XCTAssertFalse(manager.hasPreparedPayloadForTesting(messageId: firstMessageId))
        XCTAssertFalse(manager.hasRemoteImageFallbackWarmContextForTesting(messageId: firstMessageId))
        XCTAssertTrue(manager.hasPreparedPayloadForTesting(messageId: secondMessageId))
        XCTAssertTrue(manager.hasRemoteImageFallbackWarmContextForTesting(messageId: secondMessageId))

        manager.clear()
    }

    // Revert-check: fails if `teardown(_:)` regains the blank-document
    // `loadHTMLString` — the `prepareForTeardown`/`scrubForAccountTransition`
    // split is what keeps ordinary capacity eviction from navigating a
    // released WebView.
    func testOrdinaryEvictionReleasesWebViewWithoutBlankDocumentNavigation() async throws {
        let firstMarker = "RETAINED_EVICTED_DOM_\(UUID().uuidString)"
        let fixture = FullEmailWebViewPoolFixture(capacity: 1)
        defer { fixture.remove() }
        let first = try await fixture.prepare(html: simpleHTML(title: firstMarker))
        let retainedWebView = try await fixture.handOver(first, loadingContent: firstMarker)
        let firstMessageId = first.messageId

        // Warming the second message evicts the first with capacity 1, the eviction under test.
        let second = try await fixture.prepare(html: simpleHTML(title: "Second"))
        try await fixture.handOver(second)
        let manager = fixture.manager
        let secondMessageId = second.messageId

        XCTAssertFalse(manager.hasPrerenderedWebViewEntryForTesting(messageId: firstMessageId))
        XCTAssertTrue(manager.hasPrerenderedWebViewEntryForTesting(messageId: secondMessageId))

        for _ in 0..<100 {
            if let value = try? await retainedWebView.evaluateJavaScript("document.body.innerText"),
               let bodyText = value as? String,
               !bodyText.contains(firstMarker) {
                XCTFail("Ordinary eviction must not navigate the released WebView to a blank document")
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let retainedBody = try await retainedWebView.evaluateJavaScript("document.body.innerText") as? String
        XCTAssertTrue(retainedBody?.contains(firstMarker) == true)
    }

    func testAccountTransitionClearsPayloadsAndBlocksNewWarmStateUntilReopen() async throws {
        let messagesDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "FullEmailWebViewManagerAccountTransition-\(UUID().uuidString)"
        )
        let contentHandler = HTMLContentHandler(messagesDirectory: messagesDirectory)
        defer {
            try? FileManager.default.removeItem(at: messagesDirectory)
        }

        let messageId = "account-transition-\(UUID().uuidString)"
        _ = contentHandler.saveHTML(simpleHTML(title: "Old account"), for: messageId)
        let manager = FullEmailWebViewManager(loader: makeLoader(contentHandler: contentHandler))
        let request = makeRequest(messageId: messageId)
        await manager.warm(request: request, message: nil)
        XCTAssertTrue(manager.hasPreparedPayloadForTesting(messageId: messageId))

        // The shared registry is process-global: reopen it even if an assertion
        // failure or thrown error aborts this test between close and reopen.
        addTeardownBlock { @MainActor in
            FullEmailReaderAccountBoundaryRegistry.shared.reopenAccountWork()
        }
        await manager.clearForAccountTransition()
        XCTAssertFalse(manager.hasPreparedPayloadForTesting(messageId: messageId))
        XCTAssertFalse(manager.acceptsAccountWorkForTesting, "Closed")

        await manager.warm(request: request, message: nil)
        XCTAssertFalse(manager.hasPreparedPayloadForTesting(messageId: messageId), "A warm while closed stores nothing")

        manager.reopenAccountWork()
        XCTAssertTrue(manager.acceptsAccountWorkForTesting, "Reopened")
        await manager.warm(request: request, message: nil)
        XCTAssertTrue(manager.hasPreparedPayloadForTesting(messageId: messageId))
        manager.clear()
    }

    /// An account close that lands while a warm is suspended in its body read, after the warm's
    /// early `acceptsAccountWork` guard: the close waits for the warm (its drain), and the warm,
    /// resumed with the pool closed, stores nothing. In the app the loader's own account checks
    /// would also refuse the read, because the close of the HTML boundary comes with it; here only
    /// the pool closes, so the pool's own checks are what is tested.
    ///
    /// Revert-check: fails with both of `FullEmailWebViewManager.warm`'s after-await account checks
    /// removed (the `isCurrentAccountGeneration(generation)` beside the loader's answer and the
    /// guard after the cancellation check); either one alone holds. The test above cannot tell: its
    /// warm after the close stops at the early guard.
    func testAccountClose_whileAWarmIsSuspendedInItsRead_storesNothing() async throws {
        let messagesDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "FullEmailWebViewManagerSuspendedWarmClose-\(UUID().uuidString)"
        )
        let contentHandler = HTMLContentHandler(messagesDirectory: messagesDirectory)
        defer {
            try? FileManager.default.removeItem(at: messagesDirectory)
        }
        let messageId = "suspended-warm-close-\(UUID().uuidString)"
        _ = contentHandler.saveHTML(simpleHTML(title: "Old account"), for: messageId)
        let canonicalLoader = SuspendingCanonicalLoader(
            base: CanonicalEmailContentLoader(
                contentHandler: contentHandler,
                recoveryService: NoopHTMLContentRecoveryService()
            )
        )
        let manager = FullEmailWebViewManager(
            loader: makeLoader(contentHandler: contentHandler, canonicalContentLoader: canonicalLoader)
        )
        let request = makeRequest(messageId: messageId)
        // A failed wait must not leave the warm, and with it the close, suspended; and the shared
        // registry is process-global, as in the test above.
        addTeardownBlock { @MainActor in
            canonicalLoader.release()
            FullEmailReaderAccountBoundaryRegistry.shared.reopenAccountWork()
        }

        let warm = Task { await manager.warm(request: request, message: nil) }
        await waitUntil { canonicalLoader.isSuspended }
        let close = Task { await manager.clearForAccountTransition() }
        await waitUntil { !manager.acceptsAccountWorkForTesting }
        XCTAssertEqual(manager.activeWarmOperationCountForTesting, 1, "Precondition: the warm is still in its read")

        canonicalLoader.release()
        await warm.value
        await close.value

        XCTAssertFalse(
            manager.hasPreparedPayloadForTesting(messageId: messageId),
            "A warm the close overtook stores nothing"
        )
        manager.reopenAccountWork()
        XCTAssertTrue(manager.acceptsAccountWorkForTesting, "Precondition: the drained pool reopens")
        XCTAssertFalse(
            manager.hasPreparedPayloadForTesting(messageId: messageId),
            "Nothing of the closed account is there after the reopen"
        )
        manager.clear()
    }

    func testAccountTransitionInvalidatesLiveSessionAndReleasesAccountContent() async throws {
        let testStack = TestCoreDataStack()
        let oldAccountMarker = "PRIVATE_SESSION_\(UUID().uuidString)"
        let message = MessageBuilder()
            .withId("session-account-transition-\(UUID().uuidString)")
            .withSubject(oldAccountMarker)
            .withSender(email: "old-account@example.com", name: oldAccountMarker)
            .withBody(oldAccountMarker)
            .build(in: testStack.viewContext)
        let request = OriginalEmailWarmRequest(
            messageId: message.id,
            bodyStorageURI: "file:///tmp/\(oldAccountMarker).html",
            bodyText: oldAccountMarker,
            senderEmail: "old-account@example.com",
            subject: oldAccountMarker
        )
        let artifact = makeArtifact(message: message, html: simpleHTML(title: oldAccountMarker))
        let manager = FullEmailWebViewManager()
        let session = FullEmailOpenSession(
            message: message,
            request: request,
            initialArtifact: artifact,
            immediatePlaceholder: FullEmailPlaceholder(message: message),
            fullEmailOpener: manager
        )

        XCTAssertTrue(session.message === message)
        XCTAssertEqual(session.request.subject, oldAccountMarker)
        XCTAssertEqual(session.initialArtifact, artifact)
        XCTAssertEqual(session.immediatePlaceholder.subject, oldAccountMarker)

        // The shared registry is process-global: reopen it even if an assertion
        // failure or thrown error aborts this test between close and reopen.
        addTeardownBlock { @MainActor in
            FullEmailReaderAccountBoundaryRegistry.shared.reopenAccountWork()
        }
        await manager.clearForAccountTransition()

        XCTAssertTrue(session.isInvalidatedForAccountTransition)
        XCTAssertEqual(session.readerState, .invalidated)
        XCTAssertNil(session.message)
        XCTAssertEqual(session.messageId, "")
        XCTAssertEqual(session.request.messageId, "")
        XCTAssertNil(session.request.bodyStorageURI)
        XCTAssertNil(session.request.bodyText)
        XCTAssertNil(session.request.senderEmail)
        XCTAssertNil(session.request.subject)
        XCTAssertNil(session.initialArtifact)
        XCTAssertEqual(session.immediatePlaceholder, .redacted)
        XCTAssertNil(session.activeHTMLSourceSignature)
        XCTAssertFalse(session.hasImmediateVisualSurface)

        manager.reopenAccountWork()
        session.retry()
        XCTAssertEqual(session.readerState, .invalidated)
        XCTAssertFalse(manager.hasPreparedPayloadForTesting(messageId: message.id))
    }

    func testAccountTransitionScrubsCheckedOutWebViewAndCIDAssociation() async throws {
        let testStack = TestCoreDataStack()
        let messageId = "checked-out-account-transition-\(UUID().uuidString)"
        let oldAccountMarker = "PRIVATE_OLD_ACCOUNT_\(UUID().uuidString)"
        let message = MessageBuilder()
            .withId(messageId)
            .withSubject("Subject")
            .withSender(email: "sender@example.com", name: "Sender")
            .withBody("Body")
            .build(in: testStack.viewContext)
        let fixture = FullEmailWebViewPoolFixture()
        defer { fixture.remove() }
        let prepared = try await fixture.prepare(
            messageId: messageId,
            html: simpleHTML(title: oldAccountMarker),
            message: message
        )
        try await fixture.handOver(prepared, loadingContent: oldAccountMarker)
        let manager = fixture.manager
        let html = prepared.html

        let checkout = try XCTUnwrap(fixture.checkout(prepared))
        XCTAssertTrue(checkout.cidHandler.message === message)
        let reader = FullEmailReaderWebView(
            htmlContent: html,
            sourceSignature: prepared.sourceSignature,
            readerWidth: 390,
            message: message,
            webViewAdoptionProvider: manager
        )
        let coordinator = FullEmailReaderWebView.Coordinator(reader)
        coordinator.cidHandler = checkout.cidHandler
        coordinator.adoptAlreadyLoadedContent(html, messageId: messageId)
        checkout.webView.navigationDelegate = coordinator
        FullEmailReaderAccountBoundaryRegistry.shared.register(
            webView: checkout.webView,
            coordinator: coordinator
        )

        // The shared registry is process-global: reopen it even if an assertion
        // failure or thrown error aborts this test between close and reopen.
        addTeardownBlock { @MainActor in
            FullEmailReaderAccountBoundaryRegistry.shared.reopenAccountWork()
        }
        await manager.clearForAccountTransition()

        XCTAssertNil(checkout.cidHandler.message)
        XCTAssertTrue(coordinator.isInvalidatedForAccountTransitionForTesting)
        XCTAssertFalse(coordinator.hasAdoptedPrerenderedWebViewForTesting)
        XCTAssertEqual(coordinator.parent.htmlContent, "")
        XCTAssertNil(coordinator.parent.message)
        manager.reopenAccountWork()
        XCTAssertFalse(manager.checkin(messageId: messageId, webView: checkout.webView))
        XCTAssertFalse(manager.hasPrerenderedWebViewEntryForTesting(messageId: messageId))
        var oldDOMWasScrubbed = false
        for _ in 0..<100 {
            if let value = try? await checkout.webView.evaluateJavaScript("document.body.innerText"),
               let bodyText = value as? String,
               !bodyText.contains(oldAccountMarker) {
                oldDOMWasScrubbed = true
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(oldDOMWasScrubbed)
    }

    // MARK: WebContent process termination

    // Revert-check: fails if `WarmNavigationDelegate.webViewWebContentProcessDidTerminate` is
    // removed (the entry stays, still marked finished, and checkout hands the dead view out as
    // ready), or `handleWarmWebContentTermination` stops removing the entry (it stays tracked,
    // unready, and keeps every later warm of the same key from replacing it).
    func testWebContentTermination_ofWarmIdleEntry_dropsEntryKeepsPayloadAndNeverChecksOut() async throws {
        let fixture = try await makePooledFixture(id: "terminated-idle")
        let manager = fixture.manager
        defer { fixture.pool.remove() }
        manager.markInitialLoadFinishedForTesting(messageId: fixture.messageId)
        let webView = try XCTUnwrap(manager.webViewForTesting(messageId: fixture.messageId))
        let delegate = try XCTUnwrap(webView.navigationDelegate, "Precondition: the pool's delegate")

        delegate.webViewWebContentProcessDidTerminate?(webView)

        XCTAssertFalse(manager.hasPrerenderedWebViewEntryForTesting(messageId: fixture.messageId))
        XCTAssertTrue(manager.hasPreparedPayloadForTesting(messageId: fixture.messageId))
        XCTAssertNil(fixture.checkout())
    }

    // Revert-check: fails if `discard` tears the checked-out entry down (`teardown` of a
    // checked-out entry is the fail-closed scrub, which takes the CID association from the view
    // the reader still shows), if it matches the entry by message ID alone instead of the view's
    // identity, or if it stops removing the entry (the reader's dismantle would check the dead
    // view back in).
    func testDiscard_checkedOutView_dropsTheEntryByIdentityOnlyAndKeepsTheReadersView() async throws {
        let fixture = try await makePooledFixture(id: "discard-checked-out")
        let manager = fixture.manager
        defer { fixture.pool.remove() }
        manager.markInitialLoadFinishedForTesting(messageId: fixture.messageId)
        let checkout = try XCTUnwrap(fixture.checkout())

        manager.discard(messageId: fixture.messageId, webView: WKWebView(frame: .zero))
        XCTAssertTrue(
            manager.hasPrerenderedWebViewEntryForTesting(messageId: fixture.messageId),
            "Another view of the same message is not this entry"
        )

        manager.discard(messageId: fixture.messageId, webView: checkout.webView)

        XCTAssertFalse(manager.hasPrerenderedWebViewEntryForTesting(messageId: fixture.messageId))
        XCTAssertTrue(manager.hasPreparedPayloadForTesting(messageId: fixture.messageId))
        XCTAssertTrue(checkout.cidHandler.message === fixture.message, "The reader's view is not torn down")
        XCTAssertFalse(manager.checkin(messageId: fixture.messageId, webView: checkout.webView))
        XCTAssertFalse(manager.hasPrerenderedWebViewEntryForTesting(messageId: fixture.messageId))
    }

    // Revert-check: fails if `checkin` loses its `isTerminated` guard: the dead view is re-hosted
    // as the message's entry, never ready again, so every open misses the pool until a later
    // hand-over replaces it.
    // HONEST SCOPE: in the app the reader is a checked-out view's delegate, so the pool's delegate
    // cannot hear of its termination; the test leaves the pool's delegate on the view to make that
    // state, which is the guard's only way in.
    func testCheckin_ofAViewTerminatedWhileCheckedOut_dropsItInsteadOfRehosting() async throws {
        let fixture = try await makePooledFixture(id: "terminated-checked-out")
        let manager = fixture.manager
        defer { fixture.pool.remove() }
        manager.markInitialLoadFinishedForTesting(messageId: fixture.messageId)
        let checkout = try XCTUnwrap(fixture.checkout())

        checkout.webView.navigationDelegate?.webViewWebContentProcessDidTerminate?(checkout.webView)
        XCTAssertTrue(
            manager.hasPrerenderedWebViewEntryForTesting(messageId: fixture.messageId),
            "A checked-out entry is the reader's until it comes back"
        )
        XCTAssertFalse(manager.isWarmedForTesting(messageId: fixture.messageId))

        XCTAssertFalse(manager.checkin(messageId: fixture.messageId, webView: checkout.webView))
        XCTAssertFalse(manager.hasPrerenderedWebViewEntryForTesting(messageId: fixture.messageId))
    }

    private struct PooledFixture {
        let pool: FullEmailWebViewPoolFixture
        let prepared: FullEmailWebViewPoolFixture.Prepared
        let stack: TestCoreDataStack

        var manager: FullEmailWebViewManager { pool.manager }
        var messageId: String { prepared.messageId }
        var message: Message? { prepared.message }

        @MainActor
        func checkout() -> FullEmailWebViewManager.Checkout? {
            pool.checkout(prepared)
        }
    }

    /// A manager whose pool holds one message's view, handed over as a reader that rendered it
    /// live closes: the only way the app makes a pool entry, which gets the pool's own navigation
    /// delegate.
    private func makePooledFixture(id: String) async throws -> PooledFixture {
        let testStack = TestCoreDataStack()
        let messageId = "\(id)-\(UUID().uuidString)"
        let message = MessageBuilder()
            .withId(messageId)
            .withSubject("Subject")
            .withSender(email: "sender@example.com", name: "Sender")
            .withBody("Body \(messageId)")
            .build(in: testStack.viewContext)
        let pool = FullEmailWebViewPoolFixture()
        let prepared = try await pool.prepare(
            messageId: messageId,
            html: simpleHTML(title: "Termination \(id)"),
            message: message
        )
        try await pool.handOver(prepared)
        XCTAssertTrue(
            pool.manager.hasPrerenderedWebViewEntryForTesting(messageId: messageId),
            "Precondition: the hand-over made the pool's entry"
        )
        return PooledFixture(pool: pool, prepared: prepared, stack: testStack)
    }

    private func makeLoader(
        contentHandler: HTMLContentHandler,
        canonicalContentLoader: (any CanonicalEmailContentLoading)? = nil
    ) -> OriginalEmailSourceLoader {
        let recoveryService = NoopHTMLContentRecoveryService()
        return OriginalEmailSourceLoader(
            canonicalContentLoader: canonicalContentLoader ?? CanonicalEmailContentLoader(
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

    private func makeRequest(messageId: String) -> OriginalEmailWarmRequest {
        OriginalEmailWarmRequest(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: "Body \(messageId)",
            senderEmail: "sender@example.com",
            subject: "Subject"
        )
    }

    private func simpleHTML(title: String) -> String {
        """
        <!DOCTYPE html>
        <html>
        <body>
          <h1>\(title)</h1>
          <p>Prepared full email content.</p>
        </body>
        </html>
        """
    }

    private func makeArtifact(message: Message, html: String) -> EmailReaderArtifact {
        EmailReaderArtifact(
            messageID: message.id,
            sourceSignature: "sha256:\(message.id)",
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
    }

    /// Polls `condition` until it holds or `timeout` elapses. The cancellation
    /// test waits here for the awaiter's probe to start, bounded by wall clock
    /// rather than by a fixed number of `Task.yield()`s. The condition is
    /// checked before the deadline on every pass: under CPU load WebKit's
    /// synchronous process-assertion calls stalled the simulator's main thread
    /// past the whole timeout, and a deadline-first loop then failed a
    /// condition that came true during the stall.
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

final class FullEmailWebViewAdoptionPolicyTests: XCTestCase {
    func testRenderingConfigurationEnablesPreparedHTMLWarmupByDefault() {
        XCTAssertTrue(EmailReaderRenderingConfiguration.enablesPreparedHTMLWarmup)
    }

    func testRenderingConfigurationEnablesOffscreenWebViewAdoptionByDefault() {
        withEnvironmentValue(nil, for: FullEmailWebViewAdoptionPolicy.enableEnvironmentKey) {
            withEnvironmentValue(nil, for: FullEmailWebViewAdoptionPolicy.disableEnvironmentKey) {
                XCTAssertTrue(
                    FullEmailWebViewAdoptionPolicy.isEnabled(
                        arguments: [],
                        environment: [:]
                    )
                )
                XCTAssertTrue(EmailReaderRenderingConfiguration.enablesOffscreenWebViewAdoption)
            }
        }
    }

    func testRenderingConfigurationKeepsOffscreenWebViewAdoptionWhenLegacyEnableFlagSet() {
        // The legacy enable flag is a no-op; adoption stays on (as it already is by default).
        withEnvironmentValue("1", for: FullEmailWebViewAdoptionPolicy.enableEnvironmentKey) {
            withEnvironmentValue(nil, for: FullEmailWebViewAdoptionPolicy.disableEnvironmentKey) {
                XCTAssertTrue(EmailReaderRenderingConfiguration.enablesOffscreenWebViewAdoption)
            }
        }
    }

    func testRenderingConfigurationDisableOverrideWins() {
        withEnvironmentValue("1", for: FullEmailWebViewAdoptionPolicy.enableEnvironmentKey) {
            withEnvironmentValue("1", for: FullEmailWebViewAdoptionPolicy.disableEnvironmentKey) {
                XCTAssertFalse(EmailReaderRenderingConfiguration.enablesOffscreenWebViewAdoption)
            }
        }
    }

    func testAdoptionIsEnabledByDefault() {
        XCTAssertTrue(
            FullEmailWebViewAdoptionPolicy.isEnabled(
                arguments: [],
                environment: [:]
            )
        )
    }

    func testExplicitDisablePredicateIsFalseByDefault() {
        XCTAssertFalse(
            FullEmailWebViewAdoptionPolicy.isExplicitlyDisabled(
                arguments: [],
                environment: [:]
            )
        )
    }

    func testExplicitDisablePredicateDetectsLaunchArgument() {
        XCTAssertTrue(
            FullEmailWebViewAdoptionPolicy.isExplicitlyDisabled(
                arguments: [FullEmailWebViewAdoptionPolicy.disableLaunchArgument],
                environment: [:]
            )
        )
    }

    func testExplicitDisablePredicateDetectsEnvironmentVariable() {
        XCTAssertTrue(
            FullEmailWebViewAdoptionPolicy.isExplicitlyDisabled(
                arguments: [],
                environment: [FullEmailWebViewAdoptionPolicy.disableEnvironmentKey: "1"]
            )
        )
    }

    func testDisableLaunchArgumentDisablesAdoption() {
        XCTAssertFalse(
            FullEmailWebViewAdoptionPolicy.isEnabled(
                arguments: [FullEmailWebViewAdoptionPolicy.disableLaunchArgument],
                environment: [:]
            )
        )
    }

    func testDisableEnvironmentVariableOverridesAdoptionWhenSetToOne() {
        XCTAssertFalse(
            FullEmailWebViewAdoptionPolicy.isEnabled(
                arguments: [],
                environment: [FullEmailWebViewAdoptionPolicy.disableEnvironmentKey: "1"]
            )
        )
    }

    func testDisableEnvironmentVariableValuesOtherThanOneDoNotDisableAdoption() {
        // Only "1" trips the kill switch; any other value leaves adoption on (its default).
        for value in ["", "0", "false", "true", "yes", "on", "2"] {
            XCTAssertTrue(
                FullEmailWebViewAdoptionPolicy.isEnabled(
                    arguments: [],
                    environment: [FullEmailWebViewAdoptionPolicy.disableEnvironmentKey: value]
                ),
                "value=\(value)"
            )
        }
    }

    func testLegacyEnableLaunchArgumentIsNoOp() {
        // Adoption is on by default with or without the legacy enable launch argument.
        XCTAssertTrue(
            FullEmailWebViewAdoptionPolicy.isEnabled(
                arguments: [FullEmailWebViewAdoptionPolicy.enableLaunchArgument],
                environment: [:]
            )
        )
        XCTAssertTrue(
            FullEmailWebViewAdoptionPolicy.isEnabled(arguments: [], environment: [:])
        )
    }

    func testLegacyEnableEnvironmentVariableIsNoOp() {
        // The enable env var no longer gates adoption; on by default regardless of its value.
        for value in ["1", "0", "", "false", "true"] {
            XCTAssertTrue(
                FullEmailWebViewAdoptionPolicy.isEnabled(
                    arguments: [],
                    environment: [FullEmailWebViewAdoptionPolicy.enableEnvironmentKey: value]
                ),
                "value=\(value)"
            )
        }
    }

    func testCompatibilityEnableAliasesAreNoOps() {
        // The legacy aliases point at the now-no-op enable flags; the kill switch still wins.
        XCTAssertTrue(
            FullEmailWebViewAdoptionPolicy.isEnabled(
                arguments: [FullEmailWebViewAdoptionPolicy.launchArgument],
                environment: [FullEmailWebViewAdoptionPolicy.environmentKey: "1"]
            )
        )
        XCTAssertFalse(
            FullEmailWebViewAdoptionPolicy.isEnabled(
                arguments: [FullEmailWebViewAdoptionPolicy.launchArgument],
                environment: [FullEmailWebViewAdoptionPolicy.disableEnvironmentKey: "1"]
            )
        )
    }

    func testDisableLaunchArgumentWinsOverEnableLaunchArgument() {
        XCTAssertFalse(
            FullEmailWebViewAdoptionPolicy.isEnabled(
                arguments: [
                    FullEmailWebViewAdoptionPolicy.enableLaunchArgument,
                    FullEmailWebViewAdoptionPolicy.disableLaunchArgument
                ],
                environment: [:]
            )
        )
    }

    func testDisableEnvironmentVariableWinsOverEnableEnvironmentVariable() {
        XCTAssertFalse(
            FullEmailWebViewAdoptionPolicy.isEnabled(
                arguments: [],
                environment: [
                    FullEmailWebViewAdoptionPolicy.enableEnvironmentKey: "1",
                    FullEmailWebViewAdoptionPolicy.disableEnvironmentKey: "1"
                ]
            )
        )
    }
}

/// The real canonical loader, with every body read held until `release()`, so a test can land an
/// account close while a warm is suspended after its first await. `@unchecked Sendable`:
/// `suspended`, `released` and `continuation` are kept under `lock`; `base` is set once.
private final class SuspendingCanonicalLoader: CanonicalEmailContentLoading, @unchecked Sendable {
    private let base: CanonicalEmailContentLoader
    private let lock = NSLock()
    private var suspended = false
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    init(base: CanonicalEmailContentLoader) {
        self.base = base
    }

    /// A read has reached the hold (and is waiting there, unless already released).
    var isSuspended: Bool {
        lock.withLock { suspended }
    }

    func release() {
        let waiting: CheckedContinuation<Void, Never>? = lock.withLock {
            released = true
            let waiting = continuation
            continuation = nil
            return waiting
        }
        waiting?.resume()
    }

    private func waitForRelease() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumesNow: Bool = lock.withLock {
                suspended = true
                guard !released else { return true }
                self.continuation = continuation
                return false
            }
            if resumesNow {
                continuation.resume()
            }
        }
    }

    func loadCanonicalEmailContent(
        messageId: String,
        bodyStorageURI: String?,
        bodyText: String?,
        allowRecovery: Bool
    ) async -> CanonicalEmailContent? {
        await waitForRelease()
        return await base.loadCanonicalEmailContent(
            messageId: messageId,
            bodyStorageURI: bodyStorageURI,
            bodyText: bodyText,
            allowRecovery: allowRecovery
        )
    }

    func loadCanonicalEmailContent(
        messageId: String,
        bodyStorageURI: String?,
        bodyText: String?,
        allowRecovery: Bool,
        expectedAccountGeneration: HTMLContentAccountGeneration?
    ) async -> CanonicalEmailContent? {
        await waitForRelease()
        return await base.loadCanonicalEmailContent(
            messageId: messageId,
            bodyStorageURI: bodyStorageURI,
            bodyText: bodyText,
            allowRecovery: allowRecovery,
            expectedAccountGeneration: expectedAccountGeneration
        )
    }

    func recoverCanonicalEmailContent(messageId: String, bodyText: String?) async -> CanonicalEmailContent? {
        await base.recoverCanonicalEmailContent(messageId: messageId, bodyText: bodyText)
    }

    func recoverCanonicalEmailContent(
        messageId: String,
        bodyText: String?,
        expectedAccountGeneration: HTMLContentAccountGeneration?
    ) async -> CanonicalEmailContent? {
        await base.recoverCanonicalEmailContent(
            messageId: messageId,
            bodyText: bodyText,
            expectedAccountGeneration: expectedAccountGeneration
        )
    }

    func currentHTMLSourceSignature(messageId: String, bodyStorageURI: String?) -> String? {
        base.currentHTMLSourceSignature(messageId: messageId, bodyStorageURI: bodyStorageURI)
    }

    func currentMessageFileSignature(messageId: String) -> String? {
        base.currentMessageFileSignature(messageId: messageId)
    }

    func currentMessageFileSignature(
        messageId: String,
        expectedAccountGeneration: HTMLContentAccountGeneration?
    ) -> String? {
        base.currentMessageFileSignature(messageId: messageId, expectedAccountGeneration: expectedAccountGeneration)
    }
}

private final class NoopHTMLContentRecoveryService: HTMLContentRecovering, @unchecked Sendable {
    func recoverHTMLContent(messageId: String) async -> String? {
        nil
    }
}

final class FullEmailWebViewPreRenderKeyTests: XCTestCase {
    private func makeKey(
        messageId: String = "m1",
        sourceSignature: String = "sha256:source",
        html: String = "<html>body</html>",
        cid: String = "cid:none",
        width: CGFloat = 390
    ) -> FullEmailWebViewPreRenderKey {
        FullEmailWebViewPreRenderKey.make(
            messageId: messageId,
            sourceSignature: sourceSignature,
            wrappedHTML: html,
            cidAvailabilityFingerprint: cid,
            width: width
        )
    }

    func testIdenticalInputsProduceEqualKeys() {
        XCTAssertEqual(makeKey(), makeKey())
    }

    func testDifferentHTMLProducesDifferentKey() {
        XCTAssertNotEqual(makeKey(html: "<html>a</html>"), makeKey(html: "<html>b</html>"))
    }

    func testDifferentMessageIdProducesDifferentKey() {
        XCTAssertNotEqual(makeKey(messageId: "m1"), makeKey(messageId: "m2"))
    }

    func testDifferentSourceSignatureProducesDifferentKey() {
        XCTAssertNotEqual(
            makeKey(sourceSignature: "sha256:first"),
            makeKey(sourceSignature: "sha256:second")
        )
    }

    func testDifferentCIDAvailabilityProducesDifferentKey() {
        XCTAssertNotEqual(makeKey(cid: "cid:none"), makeKey(cid: "cid:available"))
    }

    func testWidthIsBucketedToNearestPoint() {
        // Sub-point jitter collapses to the same bucket.
        XCTAssertEqual(makeKey(width: 390.2), makeKey(width: 390.4))
        // A full-point difference is a different bucket (would re-layout if adopted).
        XCTAssertNotEqual(makeKey(width: 390), makeKey(width: 391))
    }

    func testHTMLFingerprintIncludesLengthGuardingAgainstCollisions() {
        // Same prefix, different length must not collide.
        XCTAssertNotEqual(makeKey(html: "abc"), makeKey(html: "abcd"))
    }
}

final class FullEmailOpenPayloadReuseValidatorTests: XCTestCase {
    private func makePayload(
        sourceSignature: String = "sha256:source",
        html: String = "<html>body</html>"
    ) -> FullEmailOpenPayload {
        FullEmailOpenPayload(
            messageId: "message-1",
            sourceSignature: sourceSignature,
            html: html,
            presentation: .html,
            sourceKind: .html,
            sourceLocation: .messageFile,
            hasHTMLSource: true,
            checkoutAvailability: .ready
        )
    }

    private func makeRequest(
        bodyStorageURI: String? = nil,
        bodyText: String? = "Body",
        senderEmail: String? = "sender@example.com",
        subject: String? = "Subject"
    ) -> OriginalEmailWarmRequest {
        OriginalEmailWarmRequest(
            messageId: "message-1",
            bodyStorageURI: bodyStorageURI,
            bodyText: bodyText,
            senderEmail: senderEmail,
            subject: subject
        )
    }

    func testSameHTMLSourceAndWrapperInputsAreReusable() {
        let request = makeRequest()
        XCTAssertEqual(
            FullEmailOpenPayloadReuseValidator.decision(
                entryRequest: request,
                currentRequest: request,
                payload: makePayload(),
                currentSourceSignature: "sha256:source"
            ),
            .reusable
        )
    }

    func testChangedBodyStorageURIDoesNotMissReuseWhenSourceAndWrapperInputsMatch() {
        XCTAssertEqual(
            FullEmailOpenPayloadReuseValidator.decision(
                entryRequest: makeRequest(bodyStorageURI: nil),
                currentRequest: makeRequest(bodyStorageURI: "file:///tmp/message-1.html"),
                payload: makePayload(),
                currentSourceSignature: "sha256:source"
            ),
            .reusable
        )
    }

    func testWhitespaceOnlyWrapperInputChangesAreReusable() {
        XCTAssertEqual(
            FullEmailOpenPayloadReuseValidator.decision(
                entryRequest: makeRequest(senderEmail: " sender@example.com ", subject: " Subject "),
                currentRequest: makeRequest(senderEmail: "sender@example.com", subject: "Subject"),
                payload: makePayload(),
                currentSourceSignature: "sha256:source"
            ),
            .reusable
        )
    }

    /// Entity and whitespace differences normalize away (`PlainTextBodyNormalizer`). A stored
    /// body's `=26` or `=3C` is no longer one of them: stored text is already transfer-decoded,
    /// and the display-time quoted-printable pass that made `=3C` equal `<` is gone
    /// (architecture review 2026-11, gap-mime-decoding-i18n#3).
    func testCanonicalEquivalentBodyTextChangesAreReusable() {
        XCTAssertEqual(
            FullEmailOpenPayloadReuseValidator.decision(
                entryRequest: makeRequest(bodyText: "Hello&nbsp;&amp;&nbsp;team&lt;ok&gt;\n\n\nThanks"),
                currentRequest: makeRequest(bodyText: "Hello & team<ok>\n\nThanks"),
                payload: makePayload(),
                currentSourceSignature: "sha256:source"
            ),
            .reusable
        )
    }

    func testChangedSourceSignatureMissesReuse() {
        XCTAssertEqual(
            FullEmailOpenPayloadReuseValidator.decision(
                entryRequest: makeRequest(),
                currentRequest: makeRequest(),
                payload: makePayload(),
                currentSourceSignature: "sha256:new-source"
            ),
            .staleSource(currentSourceSignature: "sha256:new-source")
        )
    }

    func testMissingCurrentHTMLSourceMissesReuse() {
        let request = makeRequest()
        XCTAssertEqual(
            FullEmailOpenPayloadReuseValidator.decision(
                entryRequest: request,
                currentRequest: request,
                payload: makePayload(),
                currentSourceSignature: nil
            ),
            .missingCurrentHTMLSource
        )
    }

    func testPreparedReuseIgnoresWidthDependentAdoptionIdentity() {
        XCTAssertEqual(
            FullEmailOpenPayloadReuseValidator.decision(
                entryRequest: makeRequest(),
                currentRequest: makeRequest(),
                payload: makePayload(),
                currentSourceSignature: "sha256:source"
            ),
            .reusable
        )
    }

    func testChangedBodyTextMissesReuse() {
        XCTAssertEqual(
            FullEmailOpenPayloadReuseValidator.decision(
                entryRequest: makeRequest(bodyText: "Old body"),
                currentRequest: makeRequest(bodyText: "New body"),
                payload: makePayload(),
                currentSourceSignature: "sha256:source"
            ),
            .wrapperInputsMismatch
        )
    }

    func testChangedWrapperInputsMissReuse() {
        XCTAssertEqual(
            FullEmailOpenPayloadReuseValidator.decision(
                entryRequest: makeRequest(subject: "Old subject"),
                currentRequest: makeRequest(subject: "New subject"),
                payload: makePayload(),
                currentSourceSignature: "sha256:source"
            ),
            .wrapperInputsMismatch
        )
    }
}

final class FullInteractiveEmailWebViewNavigationDecisionTests: XCTestCase {
    private func decide(_ type: WKNavigationType, _ urlString: String?) -> FullInteractiveEmailWebView.NavigationDecision {
        FullInteractiveEmailWebView.navigationDecision(
            navigationType: type,
            url: urlString.flatMap(URL.init(string:))
        )
    }

    // Revert-check: fails if `navigationDecision` loses its `.backForward` branch, which lets a
    // back-forward navigation to an https page through as `.allow`.
    func testBackForwardNavigationIsCancelled() {
        XCTAssertEqual(decide(.backForward, "https://example.com/"), .cancel)
        XCTAssertEqual(decide(.backForward, "about:blank"), .cancel)
    }

    func testInitialAndReloadNavigationsAreAllowed() {
        XCTAssertEqual(decide(.other, "about:blank"), .allow)
        XCTAssertEqual(decide(.other, "https://example.com"), .allow)
        XCTAssertEqual(decide(.reload, "https://example.com"), .allow)
    }

    func testLinkActivationToPublicURLOpensExternally() {
        let url = URL(string: "https://example.com/path")!
        XCTAssertEqual(decide(.linkActivated, "https://example.com/path"), .openExternally(url))
    }

    func testAmazonSESTrackingLinkOpensEmbeddedDestinationExternally() {
        let destination = URL(string: "https://api2.baback.co/public/labels/example-label")!
        let trackingURL = "https://vvd2lqhy.r.eu-west-3.awstrack.me/L0/https:%2F%2Fapi2.baback.co%2Fpublic%2Flabels%2Fexample-label/1/message-id/signature=258"

        XCTAssertEqual(decide(.linkActivated, trackingURL), .openExternally(destination))
    }

    func testAmazonSESTrackingLinkPreservesEncodedDestinationQuery() {
        let destination = URL(string: "https://locator.dhl.com/results?countryCode=US&address=128%20E%2074th%20St.,New%20York")!
        let trackingURL = "https://vvd2lqhy.r.eu-west-3.awstrack.me/L0/https:%2F%2Flocator.dhl.com%2Fresults%3FcountryCode=US%26address=128%2520E%252074th%2520St.,New%2520York/1/message-id/signature=258"

        XCTAssertEqual(decide(.linkActivated, trackingURL), .openExternally(destination))
    }

    func testAmazonSESTrackingLinkOpensAllowedMailDestinationExternally() {
        let destination = URL(string: "mailto:support@example.com")!
        let trackingURL = "https://vvd2lqhy.r.eu-west-3.awstrack.me/L0/mailto:support%40example.com/1/message-id/signature=258"

        XCTAssertEqual(decide(.linkActivated, trackingURL), .openExternally(destination))
    }

    func testAmazonSESTrackingLinkToDisallowedSchemeIsCancelled() {
        let trackingURL = "https://vvd2lqhy.r.eu-west-3.awstrack.me/L0/facetime:%2F%2Fuser@example.com/1/message-id/signature=258"

        XCTAssertEqual(decide(.linkActivated, trackingURL), .cancel)
    }

    func testAmazonSESTrackingLinkWithMalformedDestinationIsCancelled() {
        let trackingURL = "https://vvd2lqhy.r.eu-west-3.awstrack.me/L0/%20facetime:%2F%2Fuser@example.com/1/message-id/signature=258"

        XCTAssertEqual(decide(.linkActivated, trackingURL), .cancel)
    }

    func testLinkActivationToBlankURLIsCancelled() {
        XCTAssertEqual(decide(.linkActivated, "about:blank"), .cancel)
    }

    func testLinkActivationWithUnparseableURLFallsThroughToAllow() {
        // An empty string is not a parseable URL, so `request.url` is nil — matching the pre-refactor
        // coordinator, which allowed navigations whose URL was nil.
        XCTAssertEqual(decide(.linkActivated, ""), .allow)
    }

    func testUnsupportedSchemesAreCancelled() {
        XCTAssertEqual(decide(.linkActivated, "javascript:alert(1)"), .cancel)
        XCTAssertEqual(decide(.linkActivated, "vbscript:foo"), .cancel)
        XCTAssertEqual(decide(.linkActivated, "file:///etc/passwd"), .cancel)
    }

    func testAmazonSESTrackingLinkToUnsupportedSchemeIsCancelled() {
        let trackingURL = "https://vvd2lqhy.r.eu-west-3.awstrack.me/L0/javascript:alert(1)/1/message-id/signature=258"

        XCTAssertEqual(decide(.linkActivated, trackingURL), .cancel)
    }

    func testDataDetectorLinksAreAllowed() {
        XCTAssertEqual(decide(.linkActivated, "x-apple-data-detectors://1"), .allow)
    }

    func testPrivateOrReservedLinksAreBlocked() {
        // Loopback / private hosts must never open from email content. They resolve to a distinct
        // `blockedPrivateNetwork` decision (carrying the URL) so the live coordinator can log the
        // block; the warm delegate treats it as a plain cancel.
        let loopback = URL(string: "http://127.0.0.1/admin")!
        let privateHost = URL(string: "http://192.168.0.1/")!
        XCTAssertEqual(decide(.linkActivated, "http://127.0.0.1/admin"), .blockedPrivateNetwork(loopback))
        XCTAssertEqual(decide(.linkActivated, "http://192.168.0.1/"), .blockedPrivateNetwork(privateHost))
    }

    func testAmazonSESTrackingLinkToPrivateHostIsBlocked() {
        let loopback = URL(string: "http://127.0.0.1/admin")!
        let trackingURL = "https://vvd2lqhy.r.eu-west-3.awstrack.me/L0/http:%2F%2F127.0.0.1%2Fadmin/1/message-id/signature=258"

        XCTAssertEqual(decide(.linkActivated, trackingURL), .blockedPrivateNetwork(loopback))
    }

    /// A private address written with a trailing dot opens the same host: WebKit's URL parser reads
    /// `192.168.0.1.` as `192.168.0.1` (measured on the iOS 27.0 simulator). The unwrapped tracking
    /// destination matters most, because Foundation parses it and nothing normalizes its host
    /// before the check.
    ///
    /// Revert-check: classifying `url.host` as given in
    /// `PrivateNetworkAddressDetector.classifiableHost(of:)`, without dropping the trailing dot,
    /// makes this fail with `.openExternally`.
    func testPrivateHostWithTrailingDot_directOrBehindTrackingLink_isBlocked() {
        let direct = "http://192.168.0.1./admin?action=reset"
        let trackingURL = "https://vvd2lqhy.r.eu-west-3.awstrack.me/L0/http:%2F%2F127.0.0.1.%2Fadmin/1/message-id/signature=258"

        XCTAssertEqual(decide(.linkActivated, direct), .blockedPrivateNetwork(URL(string: direct)!))
        XCTAssertEqual(
            decide(.linkActivated, trackingURL),
            .blockedPrivateNetwork(URL(string: "http://127.0.0.1./admin")!)
        )
    }

    // MARK: Tracking links as WebKit delivers them

    /// `decide` builds its URL with `URL(string:)`, but the live delegate gets
    /// `WKNavigationAction.request.url`, a URL bridged from `NSURL`. The two read a path differently:
    /// measured on the iOS 27.0 simulator with a real `WKWebView` click, the bridged URL's
    /// `pathComponents` decodes the path before splitting it, so the encoded destination came back
    /// as `https:`. These cases repeat the tracking-link ones above with a bridged URL.
    ///
    /// HONEST SCOPE: the Revert-check claims below were run on iOS 27.0 only. On a runtime whose
    /// bridged URLs split a path the way Swift's own do, they pass with or without the fix.
    private func decideBridged(_ type: WKNavigationType, _ urlString: String) throws -> FullInteractiveEmailWebView.NavigationDecision {
        FullInteractiveEmailWebView.navigationDecision(
            navigationType: type,
            url: try XCTUnwrap(NSURL(string: urlString)) as URL
        )
    }

    /// Revert-check: reading the destination from `url.pathComponents` again in
    /// `FullInteractiveEmailWebView.amazonSESTrackingDestination(from:)` makes this fail with
    /// `.blockedPrivateNetwork(https:)`: every tracking link clicked in the reader was blocked.
    func testAmazonSESTrackingLink_bridgedFromNSURL_opensEmbeddedDestinationExternally() throws {
        let destination = URL(string: "https://api2.baback.co/public/labels/example-label")!
        let trackingURL = "https://vvd2lqhy.r.eu-west-3.awstrack.me/L0/https:%2F%2Fapi2.baback.co%2Fpublic%2Flabels%2Fexample-label/1/message-id/signature=258"

        XCTAssertEqual(try decideBridged(.linkActivated, trackingURL), .openExternally(destination))
    }

    /// Revert-check: the same `url.pathComponents` revert makes this fail.
    func testAmazonSESTrackingLink_bridgedFromNSURL_preservesEncodedDestinationQuery() throws {
        let destination = URL(string: "https://locator.dhl.com/results?countryCode=US&address=128%20E%2074th%20St.,New%20York")!
        let trackingURL = "https://vvd2lqhy.r.eu-west-3.awstrack.me/L0/https:%2F%2Flocator.dhl.com%2Fresults%3FcountryCode=US%26address=128%2520E%252074th%2520St.,New%2520York/1/message-id/signature=258"

        XCTAssertEqual(try decideBridged(.linkActivated, trackingURL), .openExternally(destination))
    }

    /// Revert-check: the same `url.pathComponents` revert makes this fail: the block then carries
    /// `http:` instead of the private destination.
    func testAmazonSESTrackingLink_bridgedFromNSURL_toPrivateHostIsBlocked() throws {
        let loopback = URL(string: "http://127.0.0.1/admin")!
        let trackingURL = "https://vvd2lqhy.r.eu-west-3.awstrack.me/L0/http:%2F%2F127.0.0.1%2Fadmin/1/message-id/signature=258"

        XCTAssertEqual(try decideBridged(.linkActivated, trackingURL), .blockedPrivateNetwork(loopback))
    }

    /// A tracking link whose destination host is percent-encoded twice unwraps to a URL whose host
    /// is still percent-encoded, and Foundation hands that host over non-ASCII (`192.168.0.1．`,
    /// `１２７.0.0.1`). Measured on the iOS 27.0 simulator with a real `WKWebView` click on each of
    /// these: the decision was `.openExternally`, and WebKit's URL parser reads the destinations'
    /// hosts as `192.168.0.1` and `127.0.0.1`.
    ///
    /// Revert-check: removing the non-ASCII refusal from
    /// `PrivateNetworkAddressDetector.classifiableHost(of:)` makes this fail with
    /// `.openExternally`.
    func testAmazonSESTrackingLink_toPercentEncodedNonASCIIPrivateHost_isBlocked() throws {
        let fullwidthStop = URL(string: "http://192.168.0.1%EF%BC%8E/admin")!
        let fullwidthStopLink = "https://vvd2lqhy.r.eu-west-3.awstrack.me/L0/http:%2F%2F192.168.0.1%25EF%25BC%258E%2Fadmin/1/message-id/signature=258"
        let fullwidthDigits = URL(string: "http://%EF%BC%91%EF%BC%92%EF%BC%97.0.0.1/admin")!
        let fullwidthDigitsLink = "https://vvd2lqhy.r.eu-west-3.awstrack.me/L0/http:%2F%2F%25EF%25BC%2591%25EF%25BC%2592%25EF%25BC%2597.0.0.1%2Fadmin/1/message-id/signature=258"

        XCTAssertEqual(decide(.linkActivated, fullwidthStopLink), .blockedPrivateNetwork(fullwidthStop))
        XCTAssertEqual(try decideBridged(.linkActivated, fullwidthStopLink), .blockedPrivateNetwork(fullwidthStop))
        XCTAssertEqual(decide(.linkActivated, fullwidthDigitsLink), .blockedPrivateNetwork(fullwidthDigits))
        XCTAssertEqual(try decideBridged(.linkActivated, fullwidthDigitsLink), .blockedPrivateNetwork(fullwidthDigits))
    }

    /// HONEST SCOPE: this does not guard the fix. With `url.pathComponents` restored a bridged URL
    /// yields `facetime:` or `javascript:alert(1)` as the destination, which is cancelled too. It
    /// pins that a bridged URL keeps the refusals.
    func testAmazonSESTrackingLink_bridgedFromNSURL_toDisallowedOrMalformedDestinationIsCancelled() throws {
        let disallowed = "https://vvd2lqhy.r.eu-west-3.awstrack.me/L0/facetime:%2F%2Fuser@example.com/1/message-id/signature=258"
        let malformed = "https://vvd2lqhy.r.eu-west-3.awstrack.me/L0/%20facetime:%2F%2Fuser@example.com/1/message-id/signature=258"
        // An allowed scheme behind a leading space: cancelled because it does not parse as a
        // scheme, not because the scheme is refused.
        let malformedAllowedScheme = "https://vvd2lqhy.r.eu-west-3.awstrack.me/L0/%20https:%2F%2Fexample.com/1/message-id/signature=258"
        let unsupported = "https://vvd2lqhy.r.eu-west-3.awstrack.me/L0/javascript:alert(1)/1/message-id/signature=258"

        XCTAssertEqual(try decideBridged(.linkActivated, disallowed), .cancel)
        XCTAssertEqual(try decideBridged(.linkActivated, malformed), .cancel)
        XCTAssertEqual(try decideBridged(.linkActivated, malformedAllowedScheme), .cancel)
        XCTAssertEqual(decide(.linkActivated, malformedAllowedScheme), .cancel)
        XCTAssertEqual(try decideBridged(.linkActivated, unsupported), .cancel)
    }

    /// A destination whose path carries a `;` parameter and an encoded query unwraps whole, from
    /// either kind of URL.
    ///
    /// HONEST SCOPE: not run against a revert.
    func testAmazonSESTrackingLink_destinationWithSemicolonAndQuery_unwrapsWhole() throws {
        let destination = URL(string: "https://example.com/a;b=1?q=2")!
        let trackingURL = "https://vvd2lqhy.r.eu-west-3.awstrack.me/L0/https:%2F%2Fexample.com%2Fa;b=1%3Fq=2/1/message-id/signature=258"

        XCTAssertEqual(decide(.linkActivated, trackingURL), .openExternally(destination))
        XCTAssertEqual(try decideBridged(.linkActivated, trackingURL), .openExternally(destination))
    }

    /// A tracking host with nothing after the marker, or no marker at all.
    ///
    /// HONEST SCOPE: this does not guard the fix; it passes with `url.pathComponents` restored.
    func testAmazonSESTrackingLink_withoutDestination_isCancelledOrOpenedAsIs() throws {
        let noDestination = "https://vvd2lqhy.r.eu-west-3.awstrack.me/L0"
        let noMarker = "https://vvd2lqhy.r.eu-west-3.awstrack.me/unsubscribe/abc"

        XCTAssertEqual(decide(.linkActivated, noDestination), .cancel)
        XCTAssertEqual(try decideBridged(.linkActivated, noDestination), .cancel)
        XCTAssertEqual(decide(.linkActivated, noMarker), .openExternally(URL(string: noMarker)!))
        XCTAssertEqual(try decideBridged(.linkActivated, noMarker), .openExternally(URL(string: noMarker)!))
    }

    func testFormSubmissionsAreCancelled() {
        // Full original emails are read-only: form submissions and resubmissions never leave the
        // reader, even to an otherwise-public URL.
        XCTAssertEqual(decide(.formSubmitted, "https://example.com/submit"), .cancel)
        XCTAssertEqual(decide(.formResubmitted, "https://example.com/submit"), .cancel)
    }

    func testDangerousSchemesAreCancelledEvenForNonLinkNavigations() {
        // Scheme screening runs before the blanket .other/.reload allow, so a scripted location
        // change to a javascript:/file: URL is cancelled rather than slipping through as .other.
        XCTAssertEqual(decide(.other, "javascript:alert(1)"), .cancel)
        XCTAssertEqual(decide(.other, "file:///etc/passwd"), .cancel)
        // The document's own initial load (about:/base URL via .other) is still permitted.
        XCTAssertEqual(decide(.other, "about:blank"), .allow)
    }
}
