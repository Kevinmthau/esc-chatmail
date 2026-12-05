import XCTest
import WebKit
import CoreData
@testable import esc_chatmail

/// Fixtures, saves, and assertions go through a main-queue context from
/// `TestCoreDataStack.makeMainQueueViewContext()`, never
/// `testStack.viewContext`, which is private-queue. The test bodies use it
/// directly, so `@MainActor` on the class is what puts those accesses on-queue;
/// see that helper for what the private-queue shape races.
///
/// The scheme handler works on the background contexts it gets from
/// `makeBackgroundContext`, so this moves only the fixtures and direct
/// assertions.
///
/// HONEST SCOPE: no test here can reproduce that race on demand. With
/// `-com.apple.CoreData.ConcurrencyDebug 1` the old shape traps and this shape
/// runs clean.
@MainActor
final class CIDSchemeHandlerTests: XCTestCase {
    private var testStack: TestCoreDataStack!
    private var context: NSManagedObjectContext!

    /// The bound on every wait here for something to happen (an answer, a read starting, a fetch
    /// starting). A passing test never reaches it, because each wait ends as soon as what it waits
    /// for has happened, so it is generous: CI's macOS runners stall for seconds at a time under
    /// load, and at 2 seconds `testDuplicateCIDRequestsCoalesceIntoSingleFallbackFetch` failed on
    /// run 46241768475 (PR 582's iOS job), reported after 12.8 s with both tasks unanswered. A wait
    /// for something *not* to happen keeps its short length, which is what it asserts: the
    /// inverted expectation's 0.4 s and the 300 ms windows after a stop.
    private static let waitBound: TimeInterval = 30

    override func setUp() {
        super.setUp()
        testStack = TestCoreDataStack()
        context = testStack.makeMainQueueViewContext()
    }

    override func tearDown() {
        context = nil
        testStack = nil
        super.tearDown()
    }

    private func saveViewContext() throws {
        guard context.hasChanges else { return }
        try context.save()
    }

    func testForwarder_stop_reachesStartingHandler() async throws {
        let started = expectation(description: "read started")
        let release = DispatchSemaphore(value: 0)
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.waitBound) { release.signal() }
        let first = CIDSchemeHandler(message: nil, localResources: [.init(contentID: "slow@example.com", localURL: "slow", mimeType: "image/png")], apiClient: MockGmailAPIClient(), loadData: { _ in
            started.fulfill()
            release.wait()
            return Data([1, 2, 3])
        })
        let forwarder = EmailPreviewSnapshotCIDForwarder()
        forwarder.setHandler(first)
        let task = MockURLSchemeTask(url: try XCTUnwrap(URL(string: "cid:slow@example.com"))) {}
        let webView = WKWebView()
        forwarder.webView(webView, start: task)
        await fulfillment(of: [started], timeout: Self.waitBound)
        forwarder.setHandler(CIDSchemeHandler(message: nil))
        forwarder.webView(webView, stop: task)
        release.signal()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(task.callbackCount, 0)
    }

    func testForwarder_newRender_startsWithEmptyUnavailableSet() async throws {
        let forwarder = EmailPreviewSnapshotCIDForwarder()
        let first = CIDSchemeHandler(message: nil)
        forwarder.setHandler(first)
        let done = expectation(description: "first completed")
        let task = MockURLSchemeTask(url: try XCTUnwrap(URL(string: "cid:missing@example.com"))) { done.fulfill() }
        forwarder.webView(WKWebView(), start: task)
        await fulfillment(of: [done], timeout: Self.waitBound)
        XCTAssertFalse(first.unavailableContentIDs.isEmpty)
        let second = CIDSchemeHandler(message: nil)
        forwarder.setHandler(second)
        XCTAssertTrue(second.unavailableContentIDs.isEmpty)
    }

    func testNormalizedContentIDMatchesEmailDocumentBehavior() throws {
        let url = try XCTUnwrap(URL(string: "cid:///%3CLogo%40Example.COM%3E"))

        XCTAssertEqual(CIDSchemeHandler.normalizedContentID(from: url), "logo@example.com")
        XCTAssertEqual(
            CIDSchemeHandler.normalizedContentID(from: url),
            EmailDocument.normalizedContentID("cid:///%3CLogo%40Example.COM%3E")
        )
    }

    func testDraftLocalResourceResolvesCIDWithoutMessageOrNetwork() async throws {
        AttachmentPaths.setupDirectories()
        let path = AttachmentPaths.originalPath(idOrUUID: "local_\(UUID().uuidString)", ext: "png")
        let imageData = Data([0x89, 0x50, 0x4E, 0x47, 0x10])
        XCTAssertTrue(AttachmentPaths.saveData(imageData, to: path))
        defer { AttachmentPaths.deleteFile(at: path) }
        let apiClient = MockGmailAPIClient()
        let handler = CIDSchemeHandler(
            message: nil,
            localResources: [.init(contentID: "Logo@Example.COM", localURL: path, mimeType: "image/png")],
            apiClient: apiClient
        )
        let finished = expectation(description: "draft inline image resolved")
        let task = MockURLSchemeTask(url: try XCTUnwrap(URL(string: "cid:logo@example.com"))) {
            finished.fulfill()
        }

        handler.webView(WKWebView(), start: task)

        await fulfillment(of: [finished], timeout: Self.waitBound)
        XCTAssertNil(task.error)
        XCTAssertEqual(task.response?.mimeType, "image/png")
        XCTAssertEqual(task.receivedData, imageData)
        XCTAssertEqual(apiClient.getAttachmentCallCount, 0)
    }

    func testServedContentIDs_recordOnlyByteAnswers_andResetPerLoad() async throws {
        let handler = CIDSchemeHandler(
            message: nil,
            localResources: [.init(contentID: "Logo@Example.COM", localURL: "fixture", mimeType: "image/png")],
            loadData: { _ in Data([1, 2, 3]) }
        )
        let finished = expectation(description: "byte answer")
        let task = MockURLSchemeTask(url: try XCTUnwrap(URL(string: "cid:logo@example.com"))) { finished.fulfill() }
        handler.webView(WKWebView(), start: task)
        await fulfillment(of: [finished], timeout: Self.waitBound)
        XCTAssertEqual(handler.servedContentIDs, ["logo@example.com"])
        handler.beginLoad()
        XCTAssertTrue(handler.servedContentIDs.isEmpty)

        let missingFinished = expectation(description: "stand-in answer")
        let missing = MockURLSchemeTask(url: try XCTUnwrap(URL(string: "cid:missing@example.com"))) { missingFinished.fulfill() }
        handler.webView(WKWebView(), start: missing)
        await fulfillment(of: [missingFinished], timeout: Self.waitBound)
        XCTAssertTrue(handler.servedContentIDs.isEmpty)
        XCTAssertEqual((missing.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Cache-Control"), "no-store")
    }

    func testByteAnswerFromPreviousDocument_doesNotMarkCurrentDocumentServed() async throws {
        let readStarted = expectation(description: "old document starts its file read")
        let oldFinished = expectation(description: "old document receives its outstanding answer")
        let release = DispatchSemaphore(value: 0)
        let handler = CIDSchemeHandler(
            message: nil,
            localResources: [.init(contentID: "logo", localURL: "fixture", mimeType: "image/png")],
            loadData: { _ in
                readStarted.fulfill()
                release.wait()
                return Data([1, 2, 3])
            }
        )
        let task = MockURLSchemeTask(url: try XCTUnwrap(URL(string: "cid:logo"))) { oldFinished.fulfill() }
        handler.webView(WKWebView(), start: task)
        await fulfillment(of: [readStarted], timeout: Self.waitBound)
        handler.beginLoad()
        release.signal()
        await fulfillment(of: [oldFinished], timeout: Self.waitBound)
        XCTAssertTrue(handler.servedContentIDs.isEmpty)
    }

    func testInlineImageServedDuringLiveLoad_doesNotRequireReload() async throws {
        let message = MessageBuilder().withId("served-reader").withAttachments().build(in: context)
        let attachment = AttachmentBuilder().withId("served-image").withFilename("image.png")
            .withMimeType("image/png").withContentId("image@example.com").queued()
            .forMessage(message).build(in: context)
        try saveViewContext()
        let handler = CIDSchemeHandler(
            message: message,
            localResources: [.init(contentID: "image@example.com", localURL: "fixture", mimeType: "image/png")],
            loadData: { _ in Data([1, 2, 3]) }
        )
        let reader = FullEmailReaderWebView(htmlContent: "<img src='cid:image@example.com'>", sourceSignature: nil, message: message)
        let coordinator = FullEmailReaderWebView.Coordinator(reader)
        coordinator.cidHandler = handler
        let webView = WKWebView()
        coordinator.loadContent(in: webView)
        attachment.state = .downloaded
        try saveViewContext()
        let finished = expectation(description: "served image")
        let task = MockURLSchemeTask(url: try XCTUnwrap(URL(string: "cid:image@example.com"))) { finished.fulfill() }
        handler.webView(webView, start: task)
        await fulfillment(of: [finished], timeout: Self.waitBound)
        XCTAssertFalse(coordinator.needsReload)
    }

    func testMissingCIDAttachmentRendersFallbackUntilAttachmentPersistsLocally() async throws {
        AttachmentPaths.setupDirectories()
        let message = MessageBuilder()
            .withId("message-cid-later-local")
            .withAttachments()
            .build(in: context)
        try saveViewContext()

        let stack = testStack!
        let apiClient = MockGmailAPIClient()
        let handler = CIDSchemeHandler(
            message: message,
            apiClient: apiClient,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        let cidURL = try XCTUnwrap(URL(string: "cid:later@example.com"))
        let transparentPixel = try XCTUnwrap(
            Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7")
        )

        let fallbackFinished = expectation(description: "missing cid scheme task finished with fallback")
        let fallbackTask = MockURLSchemeTask(url: cidURL) {
            fallbackFinished.fulfill()
        }

        handler.webView(WKWebView(), start: fallbackTask)

        await fulfillment(of: [fallbackFinished], timeout: Self.waitBound)
        XCTAssertNil(fallbackTask.error)
        XCTAssertEqual(fallbackTask.response?.mimeType, "image/gif")
        XCTAssertEqual(fallbackTask.receivedData, transparentPixel)
        XCTAssertEqual(apiClient.getAttachmentCallCount, 0)

        let attachmentId = "att-cid-later-local"
        let localPath = AttachmentPaths.originalPath(
            messageId: message.id,
            attachmentId: attachmentId,
            ext: "png"
        )
        let localData = Data([0x89, 0x50, 0x4E, 0x47, 0x44])
        XCTAssertTrue(AttachmentPaths.saveData(localData, to: localPath))
        defer { AttachmentPaths.deleteFile(at: localPath) }

        _ = AttachmentBuilder()
            .withId(attachmentId)
            .withFilename("later.png")
            .withMimeType("image/png")
            .withContentId("later@example.com")
            .downloaded()
            .withLocalURL(localPath)
            .forMessage(message)
            .build(in: context)
        try saveViewContext()

        let localFinished = expectation(description: "persisted local cid scheme task finished")
        let localTask = MockURLSchemeTask(url: cidURL) {
            localFinished.fulfill()
        }

        handler.webView(WKWebView(), start: localTask)

        await fulfillment(of: [localFinished], timeout: Self.waitBound)
        XCTAssertNil(localTask.error)
        XCTAssertEqual(localTask.response?.mimeType, "image/png")
        XCTAssertEqual(localTask.receivedData, localData)
        XCTAssertEqual(apiClient.getAttachmentCallCount, 0)
    }

    func testOnDemandFallbackFetchesAndPersistsMissingInlineAttachment() async throws {
        let message = MessageBuilder()
            .withId("message-cid-fallback")
            .withAttachments()
            .build(in: context)
        let attachment = AttachmentBuilder()
            .withId("att-cid-fallback")
            .withFilename("logo.png")
            .withMimeType("image/png")
            .withContentId("Logo@Example.COM")
            .queued()
            .forMessage(message)
            .build(in: context)
        try saveViewContext()

        let imageData = Data([0x89, 0x50, 0x4E, 0x47])
        let apiClient = MockGmailAPIClient()
        apiClient.attachmentResponses["\(message.id):\(attachment.id!)"] = imageData

        let didFinish = expectation(description: "cid scheme task finished")
        let task = MockURLSchemeTask(
            url: try XCTUnwrap(URL(string: "cid:///%3Clogo%40example.com%3E")),
            didComplete: {
                didFinish.fulfill()
            }
        )
        let stack = testStack!
        let handler = CIDSchemeHandler(
            message: message,
            apiClient: apiClient,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )

        handler.webView(WKWebView(), start: task)

        await fulfillment(of: [didFinish], timeout: Self.waitBound)
        XCTAssertNil(task.error)
        XCTAssertEqual(task.receivedData, imageData)
        XCTAssertEqual(apiClient.getAttachmentCallCount, 1)
        XCTAssertEqual(apiClient.getAttachmentCalls.first?.messageId, message.id)
        XCTAssertEqual(apiClient.getAttachmentCalls.first?.attachmentId, attachment.id)

        let verificationContext = testStack.newBackgroundContext()
        let persistedLocalURL: String? = await verificationContext.perform {
            let request = Attachment.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", "att-cid-fallback")
            request.fetchLimit = 1
            return try? verificationContext.fetch(request).first?.localURL
        }
        defer { AttachmentPaths.deleteFile(at: persistedLocalURL) }

        XCTAssertEqual(AttachmentPaths.loadData(from: persistedLocalURL), imageData)
        XCTAssertTrue(
            AttachmentPaths.usesRemoteIdentity(
                persistedLocalURL,
                messageId: message.id,
                attachmentId: attachment.id!
            )
        )
    }

    func testOnDemandFallbackFailureRefreshesFailedTimestamp() async throws {
        let staleFailureDate = Date().addingTimeInterval(-3_600)
        let message = MessageBuilder()
            .withId("message-cid-fallback-failure")
            .withAttachments()
            .build(in: context)
        let attachment = AttachmentBuilder()
            .withId("att-cid-fallback-failure")
            .withFilename("missing.png")
            .withMimeType("image/png")
            .withContentId("missing@example.com")
            .failed()
            .withLastDownloadFailedAt(staleFailureDate)
            .forMessage(message)
            .build(in: context)
        try saveViewContext()

        let apiClient = MockGmailAPIClient()
        let didFinish = expectation(description: "cid scheme task finished with fallback pixel")
        let task = MockURLSchemeTask(
            url: try XCTUnwrap(URL(string: "cid:missing@example.com")),
            didComplete: {
                didFinish.fulfill()
            }
        )
        let stack = testStack!
        let handler = CIDSchemeHandler(
            message: message,
            apiClient: apiClient,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        let beforeFetch = Date()

        handler.webView(WKWebView(), start: task)

        await fulfillment(of: [didFinish], timeout: Self.waitBound)
        XCTAssertNil(task.error)
        XCTAssertEqual(apiClient.getAttachmentCallCount, 1)

        let persistedState = try await fetchAttachmentState(objectID: attachment.objectID)
        XCTAssertEqual(persistedState.state, .failed)
        let failedAt = try XCTUnwrap(persistedState.lastDownloadFailedAt)
        XCTAssertGreaterThanOrEqual(failedAt, beforeFetch)
        XCTAssertGreaterThan(failedAt, staleFailureDate)
    }

    /// An image the handler could not supply now is answered with the transparent stand-in and
    /// recorded, so a snapshot render knows its capture is missing it; one no later render will
    /// have is answered the same way and not recorded, because counting it kept its card off disk
    /// for good, with a Gmail request at each render (architecture review 2026-11,
    /// `web-content-rendering#3`): a Content-ID no attachment names, a `local_` attachment whose
    /// file is gone, and an attachment Gmail answered 404 for.
    ///
    /// Revert-check: removing `recordUnavailableForNow` from the `.unavailableForNow` branch, or
    /// answering `.unavailableForNow` for `APIError.notFound` or for a `local_` attachment ID,
    /// fails this (each run alone).
    /// HONEST SCOPE: the 404 is told apart only on the injected-client path this test takes. In
    /// production the fetch goes through `AttachmentDownloader`, which answers data or nothing,
    /// so a 404 there is recorded as for now.
    func testUnavailableContentIDs_recordTransientFailuresOnly() async throws {
        let message = MessageBuilder()
            .withId("message-cid-unavailable")
            .withAttachments()
            .build(in: context)
        for (id, contentID) in [
            ("att-cid-transient", "transient@example.com"),
            ("att-cid-gone", "gone@example.com"),
            ("local_\(UUID().uuidString)", "added@example.com")
        ] {
            _ = AttachmentBuilder()
                .withId(id)
                .withFilename("image.png")
                .withMimeType("image/png")
                .withContentId(contentID)
                .forMessage(message)
                .build(in: context)
        }
        try saveViewContext()
        let stack = testStack!
        let apiClient = MockGmailAPIClient()
        let handler = CIDSchemeHandler(
            message: message,
            apiClient: apiClient,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )

        apiClient.getAttachmentError = APIError.serverError(503)
        let transient = try await start("cid:transient@example.com", on: handler)
        let gone = try await start("cid:gone@example.com", on: handler)
        let added = try await start("cid:added@example.com", on: handler)
        let unmatched = try await start("cid:nobody@example.com", on: handler)

        for task in [transient, gone, added, unmatched] {
            XCTAssertEqual(task.response?.mimeType, "image/gif", "Every one is answered with the stand-in")
        }
        XCTAssertEqual(apiClient.getAttachmentCallCount, 2, "Only the two Gmail attachments are asked for")
        XCTAssertEqual(handler.unavailableContentIDs, ["transient@example.com"])
    }

    /// A read of the message that fails or cannot be made is not an absent attachment: it is
    /// recorded, so the snapshot is not stored for seven days with a stand-in where an image of
    /// the message belongs.
    ///
    /// Revert-check: removing `recordUnavailableForNow` from the `.failed` branch fails this.
    func testUnavailableContentIDs_recordAFailedLookup() async throws {
        let unsaved = MessageBuilder()
            .withId("message-cid-unsaved")
            .withAttachments()
            .build(in: context)
        XCTAssertTrue(unsaved.objectID.isTemporaryID, "Precondition: the message has no stored row")
        let stack = testStack!
        let withTemporaryID = CIDSchemeHandler(
            message: unsaved,
            apiClient: MockGmailAPIClient(),
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        let withNoMessage = CIDSchemeHandler(
            message: nil,
            apiClient: MockGmailAPIClient(),
            makeBackgroundContext: { stack.newBackgroundContext() }
        )

        _ = try await start("cid:logo@example.com", on: withTemporaryID)
        _ = try await start("cid:logo@example.com", on: withNoMessage)

        XCTAssertEqual(withTemporaryID.unavailableContentIDs, ["logo@example.com"])
        XCTAssertEqual(withNoMessage.unavailableContentIDs, ["logo@example.com"])
    }

    /// Starts a request for `source` on `handler` and waits for its answer.
    private func start(_ source: String, on handler: CIDSchemeHandler) async throws -> MockURLSchemeTask {
        let finished = expectation(description: "\(source) answered")
        let task = MockURLSchemeTask(url: try XCTUnwrap(URL(string: source))) {
            finished.fulfill()
        }
        handler.webView(WKWebView(), start: task)
        await fulfillment(of: [finished], timeout: Self.waitBound)
        return task
    }

    /// An inline image's bytes are read off the main thread and answered on it
    /// (architecture review 2026-11, `web-content-rendering#4`, step 4), for a draft's own
    /// resource and for a message attachment's stored file.
    ///
    /// Revert-check: reading through `loadData` in place of `await readOffMainActor(…)` in
    /// `handleRequest` fails this.
    func testInlineImageBytes_areReadOffTheMainThread_andAnsweredOnIt() async throws {
        let reads = ThreadRecord()
        let answers = ThreadRecord()
        let message = MessageBuilder()
            .withId("message-cid-read-off-main")
            .withAttachments()
            .build(in: context)
        let attachmentId = "att-cid-read-off-main"
        let localPath = AttachmentPaths.originalPath(messageId: message.id, attachmentId: attachmentId, ext: "png")
        AttachmentBuilder()
            .withId(attachmentId)
            .withFilename("stored.png")
            .withMimeType("image/png")
            .withContentId("stored@example.com")
            .downloaded()
            .withLocalURL(localPath)
            .forMessage(message)
            .build(in: context)
        try saveViewContext()
        let stack = testStack!
        let handler = CIDSchemeHandler(
            message: message,
            localResources: [.init(contentID: "draft@example.com", localURL: "draft/path.png", mimeType: "image/png")],
            apiClient: MockGmailAPIClient(),
            makeBackgroundContext: { stack.newBackgroundContext() },
            loadData: { _ in
                reads.record(Thread.isMainThread)
                return Data([0x89, 0x50, 0x4E, 0x47])
            }
        )

        for contentID in ["draft@example.com", "stored@example.com"] {
            let finished = expectation(description: "\(contentID) answered")
            let task = MockURLSchemeTask(url: try XCTUnwrap(URL(string: "cid:\(contentID)"))) {
                answers.record(Thread.isMainThread)
                finished.fulfill()
            }
            handler.webView(WKWebView(), start: task)
            await fulfillment(of: [finished], timeout: Self.waitBound)
            XCTAssertEqual(task.response?.mimeType, "image/png")
        }

        XCTAssertEqual(reads.values, [false, false], "Both reads ran off the main thread")
        XCTAssertEqual(answers.values, [true, true], "Both answers came on the main thread")
    }

    /// A task WebKit stops while its bytes are read is never answered: the check of the task and
    /// the answer stay together on the main actor, after the read.
    ///
    /// HONEST SCOPE: this pins the stop as a whole. No single line's removal fails it: without the
    /// `activeTasks.isActive` check after the read, `respond` checks the task again. The absence of
    /// callbacks is read over a bounded window.
    func testTaskStoppedDuringTheRead_receivesNoCallbacks() async throws {
        let readStarted = expectation(description: "read started")
        let release = DispatchSemaphore(value: 0)
        // A backstop: were the read back on the main thread, its wait would block the thread this
        // test waits on, and the test would hang instead of failing. It is as long as the wait
        // bound, because it must come after the stop: one that fires first releases the read, and the
        // task can then be answered before it is stopped.
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.waitBound) { release.signal() }
        let handler = CIDSchemeHandler(
            message: nil,
            localResources: [.init(contentID: "slow@example.com", localURL: "slow/path.png", mimeType: "image/png")],
            apiClient: MockGmailAPIClient(),
            loadData: { _ in
                readStarted.fulfill()
                release.wait()
                return Data([1, 2, 3])
            }
        )
        let task = MockURLSchemeTask(url: try XCTUnwrap(URL(string: "cid:slow@example.com"))) {}
        let webView = WKWebView()

        handler.webView(webView, start: task)
        await fulfillment(of: [readStarted], timeout: Self.waitBound)
        handler.webView(webView, stop: task)
        release.signal()
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(task.callbackCount, 0)
    }

    /// A task stopped while its stored file is read, where the read finds nothing, starts no
    /// download either: the task's check comes right after the read, whatever it found.
    ///
    /// Revert-check: removing the `activeTasks.isActive` check right after `readOffMainActor` in
    /// `handleRequest` (so a nil read falls through to the fetch) fails this.
    func testTaskStoppedDuringAReadThatFindsNothing_startsNoDownload() async throws {
        let message = MessageBuilder()
            .withId("message-cid-stopped-empty-read")
            .withAttachments()
            .build(in: context)
        let attachmentId = "att-cid-stopped-empty-read"
        AttachmentBuilder()
            .withId(attachmentId)
            .withFilename("gone.png")
            .withMimeType("image/png")
            .withContentId("gone@example.com")
            .downloaded()
            .withLocalURL(AttachmentPaths.originalPath(messageId: message.id, attachmentId: attachmentId, ext: "png"))
            .forMessage(message)
            .build(in: context)
        try saveViewContext()
        let stack = testStack!
        let readStarted = expectation(description: "read started")
        let release = DispatchSemaphore(value: 0)
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.waitBound) { release.signal() }
        let apiClient = MockGmailAPIClient()
        let handler = CIDSchemeHandler(
            message: message,
            apiClient: apiClient,
            makeBackgroundContext: { stack.newBackgroundContext() },
            loadData: { _ in
                readStarted.fulfill()
                release.wait()
                return nil
            }
        )
        let task = MockURLSchemeTask(url: try XCTUnwrap(URL(string: "cid:gone@example.com"))) {}
        let webView = WKWebView()

        handler.webView(webView, start: task)
        await fulfillment(of: [readStarted], timeout: Self.waitBound)
        handler.webView(webView, stop: task)
        release.signal()
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(apiClient.getAttachmentCallCount, 0, "No download for a stopped task")
        XCTAssertEqual(task.callbackCount, 0)
    }

    func testStoppedTaskReceivesNoCallbacksAfterDelayedFallbackCompletes() async throws {
        let message = MessageBuilder()
            .withId("message-cid-cancel")
            .withAttachments()
            .build(in: context)
        let attachment = AttachmentBuilder()
            .withId("att-cid-cancel")
            .withFilename("cancel.png")
            .withMimeType("image/png")
            .withContentId("cancel@example.com")
            .queued()
            .forMessage(message)
            .build(in: context)
        try saveViewContext()

        let imageData = Data([0x89, 0x50, 0x4E, 0x47])
        let apiClient = MockGmailAPIClient()
        apiClient.attachmentResponses["\(message.id):\(attachment.id!)"] = imageData
        apiClient.artificialDelay = 0.15
        defer {
            AttachmentPaths.deleteFile(
                at: AttachmentPaths.originalPath(
                    messageId: message.id,
                    attachmentId: "att-cid-cancel",
                    ext: "png"
                )
            )
        }

        let unexpectedCompletion = expectation(description: "stopped cid scheme task should not complete")
        unexpectedCompletion.isInverted = true
        let task = MockURLSchemeTask(
            url: try XCTUnwrap(URL(string: "cid:cancel@example.com")),
            didComplete: {
                unexpectedCompletion.fulfill()
            }
        )
        let stack = testStack!
        let handler = CIDSchemeHandler(
            message: message,
            apiClient: apiClient,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )

        handler.webView(WKWebView(), start: task)
        try await waitUntil(timeout: Self.waitBound) {
            apiClient.getAttachmentCallCount == 1
        }
        handler.webView(WKWebView(), stop: task)

        await fulfillment(of: [unexpectedCompletion], timeout: 0.4)
        XCTAssertEqual(task.callbackCount, 0)
        XCTAssertNil(task.response)
        XCTAssertTrue(task.receivedData.isEmpty)
        XCTAssertNil(task.error)
    }

    func testDuplicateCIDRequestsCoalesceIntoSingleFallbackFetch() async throws {
        let message = MessageBuilder()
            .withId("message-cid-coalesce")
            .withAttachments()
            .build(in: context)
        let attachment = AttachmentBuilder()
            .withId("att-cid-coalesce")
            .withFilename("coalesce.png")
            .withMimeType("image/png")
            .withContentId("coalesce@example.com")
            .queued()
            .forMessage(message)
            .build(in: context)
        try saveViewContext()

        let imageData = Data([0x89, 0x50, 0x4E, 0x47, 0x0D])
        let apiClient = MockGmailAPIClient()
        apiClient.attachmentResponses["\(message.id):\(attachment.id!)"] = imageData
        apiClient.artificialDelay = 0.1
        defer {
            AttachmentPaths.deleteFile(
                at: AttachmentPaths.originalPath(
                    messageId: message.id,
                    attachmentId: "att-cid-coalesce",
                    ext: "png"
                )
            )
        }

        let firstFinished = expectation(description: "first cid scheme task finished")
        let secondFinished = expectation(description: "second cid scheme task finished")
        let cidURL = try XCTUnwrap(URL(string: "cid:coalesce@example.com"))
        let firstTask = MockURLSchemeTask(url: cidURL) {
            firstFinished.fulfill()
        }
        let secondTask = MockURLSchemeTask(url: cidURL) {
            secondFinished.fulfill()
        }
        let stack = testStack!
        let handler = CIDSchemeHandler(
            message: message,
            apiClient: apiClient,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )

        handler.webView(WKWebView(), start: firstTask)
        handler.webView(WKWebView(), start: secondTask)

        await fulfillment(of: [firstFinished, secondFinished], timeout: Self.waitBound)
        XCTAssertEqual(apiClient.getAttachmentCallCount, 1)
        XCTAssertEqual(firstTask.receivedData, imageData)
        XCTAssertEqual(secondTask.receivedData, imageData)
        XCTAssertNil(firstTask.error)
        XCTAssertNil(secondTask.error)
    }

    func testCIDResolutionUsesObjectIDAfterViewContextObjectsAreReleased() async throws {
        AttachmentPaths.setupDirectories()
        var message: Message? = MessageBuilder()
            .withId("message-cid-objectid")
            .withAttachments()
            .build(in: context)
        let attachmentId = "att-cid-objectid"
        let localPath = AttachmentPaths.originalPath(
            messageId: try XCTUnwrap(message).id,
            attachmentId: attachmentId,
            ext: "png"
        )
        let localData = Data([0x89, 0x50, 0x4E, 0x47, 0x11])
        XCTAssertTrue(AttachmentPaths.saveData(localData, to: localPath))
        defer { AttachmentPaths.deleteFile(at: localPath) }

        AttachmentBuilder()
            .withId(attachmentId)
            .withFilename("objectid.png")
            .withMimeType("image/png")
            .withContentId("objectid@example.com")
            .downloaded()
            .withLocalURL(localPath)
            .forMessage(try XCTUnwrap(message))
            .build(in: context)
        try saveViewContext()

        let stack = testStack!
        let handler = CIDSchemeHandler(
            message: try XCTUnwrap(message),
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        message = nil
        context.reset()

        let didFinish = expectation(description: "cid scheme task finished after view context reset")
        let task = MockURLSchemeTask(
            url: try XCTUnwrap(URL(string: "cid:objectid@example.com")),
            didComplete: {
                didFinish.fulfill()
            }
        )

        handler.webView(WKWebView(), start: task)

        await fulfillment(of: [didFinish], timeout: Self.waitBound)
        XCTAssertNil(task.error)
        XCTAssertEqual(task.receivedData, localData)
        XCTAssertEqual(task.response?.mimeType, "image/png")
    }

    func testLocalAttachmentPathRendersWithoutFallbackFetch() async throws {
        AttachmentPaths.setupDirectories()
        let localPath = AttachmentPaths.originalPath(idOrUUID: "cid-local-\(UUID().uuidString)", ext: "png")
        let localData = Data([0x89, 0x50, 0x4E, 0x47, 0x22])
        XCTAssertTrue(AttachmentPaths.saveData(localData, to: localPath))
        defer { AttachmentPaths.deleteFile(at: localPath) }

        let message = MessageBuilder()
            .withId("message-cid-local")
            .withAttachments()
            .build(in: context)
        AttachmentBuilder()
            .withId("local_cid-attachment")
            .withFilename("local.png")
            .withMimeType("image/png")
            .withContentId("local@example.com")
            .downloaded()
            .withLocalURL(localPath)
            .forMessage(message)
            .build(in: context)
        try saveViewContext()

        let apiClient = MockGmailAPIClient()
        let didFinish = expectation(description: "local cid scheme task finished")
        let task = MockURLSchemeTask(
            url: try XCTUnwrap(URL(string: "cid:local@example.com")),
            didComplete: {
                didFinish.fulfill()
            }
        )
        let stack = testStack!
        let handler = CIDSchemeHandler(
            message: message,
            apiClient: apiClient,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )

        handler.webView(WKWebView(), start: task)

        await fulfillment(of: [didFinish], timeout: Self.waitBound)
        XCTAssertNil(task.error)
        XCTAssertEqual(task.receivedData, localData)
        XCTAssertEqual(task.response?.mimeType, "image/png")
        XCTAssertEqual(apiClient.getAttachmentCallCount, 0)
    }

    func testLegacySynthesizedInlinePathDoesNotRenderSiblingMessageBytes() async throws {
        AttachmentPaths.setupDirectories()
        let attachmentID = "local_inline_reused-metadata-hash"
        let legacyPath = AttachmentPaths.originalPath(idOrUUID: attachmentID, ext: "png")
        let staleData = Data([0x89, 0x50, 0x4E, 0x47, 0x33])
        XCTAssertTrue(AttachmentPaths.saveData(staleData, to: legacyPath))
        defer { AttachmentPaths.deleteFile(at: legacyPath) }

        let message = MessageBuilder()
            .withId("message-cid-legacy-inline")
            .withAttachments()
            .build(in: context)
        AttachmentBuilder()
            .withId(attachmentID)
            .withFilename("inline.png")
            .withMimeType("image/png")
            .withContentId("legacy-inline@example.com")
            .downloaded()
            .withLocalURL(legacyPath)
            .forMessage(message)
            .build(in: context)
        try saveViewContext()

        let apiClient = MockGmailAPIClient()
        let didFinish = expectation(description: "legacy inline cid uses safe fallback")
        let task = MockURLSchemeTask(
            url: try XCTUnwrap(URL(string: "cid:legacy-inline@example.com")),
            didComplete: { didFinish.fulfill() }
        )
        let stack = testStack!
        let handler = CIDSchemeHandler(
            message: message,
            apiClient: apiClient,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )

        handler.webView(WKWebView(), start: task)

        await fulfillment(of: [didFinish], timeout: Self.waitBound)
        XCTAssertNil(task.error)
        XCTAssertEqual(task.response?.mimeType, "image/gif")
        XCTAssertNotEqual(task.receivedData, staleData)
        XCTAssertEqual(apiClient.getMessageCallCount, 1)
        XCTAssertEqual(apiClient.getAttachmentCallCount, 0)
    }

    func testLegacySynthesizedInlineCIDRecoversOnlyAuthoritativeMessageBytes() async throws {
        AttachmentPaths.setupDirectories()
        // The Attachments directory is process-global and outlives the run on
        // the simulator, so both file paths are UUID-isolated: the synthesized
        // attachment ID hashes the Content-ID (legacy ID-only path) and the
        // message ID keys the recovered message-scoped path.
        let runID = UUID().uuidString.lowercased()
        let messageID = "message-cid-legacy-inline-recovery-\(runID)"
        let contentID = "legacy-recovery-\(runID)@example.com"
        let authoritativeData = Data([0x89, 0x50, 0x4E, 0x47, 0x45, 0x53, 0x43])
        let recoveredMessage = makeSynthesizedInlineMessage(
            messageID: messageID,
            data: authoritativeData,
            partID: "2.1",
            filename: "inline.png",
            mimeType: "image/png",
            contentID: contentID
        )
        let legacyPath = AttachmentPaths.originalPath(
            idOrUUID: recoveredMessage.attachmentID,
            ext: "png"
        )
        let recoveredPath = AttachmentPaths.originalPath(
            messageId: messageID,
            attachmentId: recoveredMessage.attachmentID,
            ext: "png"
        )
        let recoveredPreviewPath = AttachmentPaths.previewPath(
            messageId: messageID,
            attachmentId: recoveredMessage.attachmentID
        )
        // Registered before the handler starts: if the wait below ever times
        // out, these are still the only paths recovery can write.
        defer {
            AttachmentPaths.deleteFile(at: legacyPath)
            AttachmentPaths.deleteFile(at: recoveredPath)
            AttachmentPaths.deleteFile(at: recoveredPreviewPath)
        }
        let staleSiblingData = Data("stale sibling bytes".utf8)
        XCTAssertTrue(AttachmentPaths.saveData(staleSiblingData, to: legacyPath))

        let message = MessageBuilder()
            .withId(messageID)
            .withAttachments()
            .build(in: context)
        let attachment = AttachmentBuilder()
            .withId(recoveredMessage.attachmentID)
            .withFilename("inline.png")
            .withMimeType("image/png")
            .withContentId(contentID)
            .downloaded()
            .withLocalURL(legacyPath)
            .forMessage(message)
            .build(in: context)
        try saveViewContext()

        let apiClient = MockGmailAPIClient()
        apiClient.getMessageResponses[messageID] = recoveredMessage.message
        let task = MockURLSchemeTask(
            url: try XCTUnwrap(URL(string: "cid:\(contentID)")),
            didComplete: {}
        )
        let stack = testStack!
        let handler = CIDSchemeHandler(
            message: message,
            apiClient: apiClient,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )

        handler.webView(WKWebView(), start: task)

        // Wall-clock deadline, not a latency budget. Recovery is the longest
        // chain in this suite (MainActor task → background-context lookup →
        // coalescer actor → getMessage → .utility detached file write and image
        // decode → Core Data save → MainActor response), and the old 2s
        // expectation lost it on main's CI run for PR #230, where the whole
        // test process stalled for 1–3s at a time (synchronous neighbours such
        // as CacheCoordinatorInvalidationPlanTests.testUpdatedAttachment_isNotCollected
        // took 2.98s instead of ~0.1s). Green runs exit on the first poll after
        // didFinish; bailing on timeout keeps one clear failure instead of four
        // assertions reading a half-finished recovery.
        guard try await waitUntil(timeout: Self.waitBound, { task.isFinished }) else { return }
        let persistedPath: String? = try await testStack.performBackgroundTask { context in
            (try? context.existingObject(with: attachment.objectID) as? Attachment)?.localURL
        }

        XCTAssertEqual(persistedPath, recoveredPath)
        XCTAssertNil(task.error)
        XCTAssertEqual(task.response?.mimeType, "image/png")
        XCTAssertEqual(task.receivedData, authoritativeData)
        XCTAssertNotEqual(task.receivedData, staleSiblingData)
        XCTAssertEqual(apiClient.getMessageCallCount, 1)
        XCTAssertEqual(apiClient.getAttachmentCallCount, 0)
        XCTAssertTrue(
            AttachmentPaths.isReadableStoragePath(
                persistedPath,
                messageId: messageID,
                attachmentId: recoveredMessage.attachmentID
            )
        )
        XCTAssertEqual(AttachmentPaths.loadData(from: persistedPath), authoritativeData)
    }

    @discardableResult
    private func waitUntil(
        timeout: TimeInterval,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ predicate: @escaping () -> Bool
    ) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate() {
            if Date() >= deadline {
                XCTFail("Timed out waiting for condition", file: file, line: line)
                return false
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        return true
    }

    private func fetchAttachmentState(
        objectID: NSManagedObjectID
    ) async throws -> (state: Attachment.State, lastDownloadFailedAt: Date?) {
        try await testStack.performBackgroundTask { context in
            guard let attachment = try context.existingObject(with: objectID) as? Attachment else {
                throw NSError(domain: "CIDSchemeHandlerTests", code: 1)
            }
            return (attachment.state, attachment.lastDownloadFailedAt)
        }
    }

    private func makeSynthesizedInlineMessage(
        messageID: String,
        data: Data,
        partID: String,
        filename: String,
        mimeType: String,
        contentID: String
    ) -> (attachmentID: String, message: GmailMessage) {
        let attachmentID = AttachmentPaths.synthesizedInlineAttachmentID(
            partId: partID,
            trimmedFilename: filename,
            mimeType: mimeType,
            contentId: contentID,
            size: data.count
        )
        let encodedData = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let part = MessagePart(
            partId: partID,
            mimeType: mimeType,
            filename: filename,
            headers: [
                MessageHeader(name: "Content-ID", value: "<\(contentID)>"),
                MessageHeader(name: "Content-Disposition", value: "inline")
            ],
            body: MessageBody(
                size: data.count,
                data: encodedData,
                attachmentId: nil
            ),
            parts: nil
        )
        return (
            attachmentID,
            GmailMessage(
                id: messageID,
                threadId: "thread-\(messageID)",
                labelIds: ["INBOX"],
                snippet: nil,
                historyId: nil,
                internalDate: nil,
                payload: MessagePart(
                    partId: "",
                    mimeType: "multipart/related",
                    filename: nil,
                    headers: nil,
                    body: nil,
                    parts: [part]
                ),
                sizeEstimate: data.count
            )
        )
    }
}

/// Which threads a callback ran on, in order. `@unchecked Sendable`: `lock` guards `recorded`.
private final class ThreadRecord: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Bool] = []

    func record(_ isMainThread: Bool) {
        lock.withLock { recorded.append(isMainThread) }
    }

    var values: [Bool] {
        lock.withLock { recorded }
    }
}

private final class MockURLSchemeTask: NSObject, WKURLSchemeTask {
    let request: URLRequest

    private let lock = NSLock()
    private let didComplete: () -> Void
    private var storedResponse: URLResponse?
    private var storedData = Data()
    private var storedError: Error?
    private var finished = false
    private var didReceiveResponseCount = 0
    private var didReceiveDataCount = 0
    private var didFinishCount = 0
    private var didFailCount = 0

    init(url: URL, didComplete: @escaping () -> Void) {
        self.request = URLRequest(url: url)
        self.didComplete = didComplete
        super.init()
    }

    var response: URLResponse? {
        lock.lock()
        defer { lock.unlock() }
        return storedResponse
    }

    var receivedData: Data {
        lock.lock()
        defer { lock.unlock() }
        return storedData
    }

    var error: Error? {
        lock.lock()
        defer { lock.unlock() }
        return storedError
    }

    var callbackCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return didReceiveResponseCount + didReceiveDataCount + didFinishCount + didFailCount
    }

    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    func didReceive(_ response: URLResponse) {
        lock.lock()
        storedResponse = response
        didReceiveResponseCount += 1
        lock.unlock()
    }

    func didReceive(_ data: Data) {
        lock.lock()
        storedData.append(data)
        didReceiveDataCount += 1
        lock.unlock()
    }

    func didFinish() {
        lock.lock()
        didFinishCount += 1
        lock.unlock()
        complete(error: nil)
    }

    func didFailWithError(_ error: Error) {
        lock.lock()
        didFailCount += 1
        lock.unlock()
        complete(error: error)
    }

    private func complete(error: Error?) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        storedError = error
        lock.unlock()
        didComplete()
    }
}
