import XCTest
import CoreData
import UniformTypeIdentifiers
@testable import esc_chatmail

/// Tests for AttachmentDownloader infrastructure and state management.
///
/// Note: Full integration tests with actual download behavior require network mocking.
/// These tests focus on:
/// - Attachment state transitions
/// - Core Data entity handling
/// - Cleanup logic validation
///
/// Every fixture and assertion goes through the suite's `viewContext`, a
/// main-queue context from `TestCoreDataStack.makeMainQueueViewContext()`,
/// never `testStack.viewContext`, which is private-queue. The class is not
/// `@MainActor`, but every test here runs on the main thread: XCTest invokes
/// the synchronous ones there, and every async one is `@MainActor` — including
/// testOnDemandDownloadRecoversLegacySynthesizedInlineStorageForForwarding, which
/// hands this context to `OutboundAttachmentContextBuilder`, a `@MainActor`
/// type that fetches it directly. On a private-queue context all of that is
/// off-queue; see that helper for what it races. A future async test that is
/// NOT `@MainActor` must not touch this context outside `perform`.
///
/// HONEST SCOPE: no test here can reproduce that race on demand. With
/// `-com.apple.CoreData.ConcurrencyDebug 1` the old shape traps and this shape
/// runs clean.
final class AttachmentDownloaderTests: XCTestCase {

    var testStack: TestCoreDataStack!
    var viewContext: NSManagedObjectContext!

    override func setUp() {
        super.setUp()
        testStack = TestCoreDataStack()
        // `assumeIsolated`: XCTest runs this synchronous setUp on the main
        // thread, which is the main actor's executor, but the override cannot
        // declare that isolation.
        viewContext = MainActor.assumeIsolated { testStack.makeMainQueueViewContext() }
    }

    override func tearDown() {
        viewContext = nil
        testStack = nil
        super.tearDown()
    }

    // MARK: - AttachmentBuilder Tests

    func testAttachmentBuilder_createsBasicAttachment() throws {
        let attachment = AttachmentBuilder()
            .withId("att-123")
            .withFilename("test.txt")
            .withMimeType("text/plain")
            .queued()
            .build(in: viewContext)

        XCTAssertEqual(attachment.id, "att-123")
        XCTAssertEqual(attachment.filename, "test.txt")
        XCTAssertEqual(attachment.mimeType, "text/plain")
        XCTAssertEqual(attachment.state, .queued)
    }

    func testAttachmentBuilder_createsImageAttachment() throws {
        let attachment = AttachmentBuilder()
            .asImage(width: 1920, height: 1080)
            .downloaded()
            .withLocalURL("Attachments/photo.jpg")
            .withPreviewURL("Previews/photo.jpg")
            .build(in: viewContext)

        XCTAssertEqual(attachment.mimeType, "image/jpeg")
        XCTAssertEqual(attachment.width, 1920)
        XCTAssertEqual(attachment.height, 1080)
        XCTAssertEqual(attachment.state, .downloaded)
        XCTAssertEqual(attachment.localURL, "Attachments/photo.jpg")
        XCTAssertEqual(attachment.previewURL, "Previews/photo.jpg")
    }

    func testAttachmentBuilder_createsPDFAttachment() throws {
        let attachment = AttachmentBuilder()
            .asPDF(pageCount: 5)
            .downloaded()
            .build(in: viewContext)

        XCTAssertEqual(attachment.mimeType, "application/pdf")
        XCTAssertEqual(attachment.pageCount, 5)
        XCTAssertEqual(attachment.state, .downloaded)
    }

    func testAttachmentBuilder_linksToMessage() throws {
        let message = MessageBuilder()
            .withId("msg-123")
            .withSubject("Test with attachment")
            .build(in: viewContext)

        let attachment = AttachmentBuilder()
            .withId("att-456")
            .forMessage(message)
            .build(in: viewContext)

        XCTAssertEqual(attachment.message?.id, "msg-123")
    }

    // MARK: - State Transition Tests

    func testAttachmentState_transitionsFromQueuedToDownloaded() throws {
        let attachment = AttachmentBuilder()
            .queued()
            .build(in: viewContext)

        XCTAssertEqual(attachment.state, .queued)

        attachment.state = .downloaded
        XCTAssertEqual(attachment.state, .downloaded)

        try saveViewContext()

        // Verify persistence
        let fetchedAttachment = try viewContext.existingObject(with: attachment.objectID) as? Attachment
        XCTAssertEqual(fetchedAttachment?.state, .downloaded)
    }

    func testAttachmentState_transitionsFromQueuedToFailed() throws {
        let attachment = AttachmentBuilder()
            .queued()
            .build(in: viewContext)

        XCTAssertEqual(attachment.state, .queued)

        attachment.state = .failed
        XCTAssertEqual(attachment.state, .failed)

        try saveViewContext()

        let fetchedAttachment = try viewContext.existingObject(with: attachment.objectID) as? Attachment
        XCTAssertEqual(fetchedAttachment?.state, .failed)
    }

    func testAttachmentState_transitionsFromFailedToQueued() throws {
        // Simulates retry scenario
        let attachment = AttachmentBuilder()
            .failed()
            .build(in: viewContext)

        XCTAssertEqual(attachment.state, .failed)

        // Reset for retry
        attachment.state = .queued
        XCTAssertEqual(attachment.state, .queued)
    }

    @MainActor
    // A failed download is one call of the client, whose retry engine is the single retry
    // owner; the row goes `.failed` with the time, and the in-flight tracking is cleared.
    // Until 2026-11-27 the downloader re-ran the whole download twice more itself.
    // Revert-check: fails if `performAttachmentDownload` grows a retry loop again (two
    // calls of `getAttachment` for one download).
    func testDownloadFailure_isOneClientCall_marksFailedAndCleansInFlight() async throws {
        let message = MessageBuilder()
            .withId("message-download-retry-failure")
            .withAttachments()
            .build(in: viewContext)
        let attachment = AttachmentBuilder()
            .withId("att-download-retry-failure")
            .withFilename("missing.png")
            .withMimeType("image/png")
            .queued()
            .forMessage(message)
            .build(in: viewContext)
        try saveViewContext()

        let apiClient = MockGmailAPIClient()
        let downloader = AttachmentDownloader(
            apiClient: apiClient
        )
        let backgroundContext = testStack.newBackgroundContext()
        let beforeDownload = Date()

        await downloader.downloadAttachment(
            attachmentObjectID: attachment.objectID,
            messageId: message.id,
            in: backgroundContext
        )

        let persistedState = try await fetchAttachmentState(objectID: attachment.objectID)
        XCTAssertEqual(apiClient.getAttachmentCallCount, 1, "The client's retries are the only ones")
        XCTAssertEqual(persistedState.state, .failed)
        let failedAt = try XCTUnwrap(persistedState.lastDownloadFailedAt)
        XCTAssertGreaterThanOrEqual(failedAt, beforeDownload)
        XCTAssertFalse(
            downloader.isDownloading(
                messageId: message.id,
                attachmentId: attachment.id
            )
        )
        XCTAssertNil(
            downloader.downloadProgress(
                messageId: message.id,
                attachmentId: attachment.id
            )
        )
    }

    @MainActor
    func testCancelAndAwaitAllDownloadsWaitsForSuspendedOnDemandRequestAndPreventsSuccessWrite() async throws {
        let message = MessageBuilder()
            .withId("message-cancelled-on-demand-download")
            .withAttachments()
            .build(in: viewContext)
        let attachment = AttachmentBuilder()
            .withId("att-cancelled-on-demand-download")
            .withFilename("cancelled.txt")
            .withMimeType("text/plain")
            .queued()
            .forMessage(message)
            .build(in: viewContext)
        try saveViewContext()

        let request = SuspendedAttachmentRequest(outcome: .success(Data("old account".utf8)))
        let apiClient = MockGmailAPIClient()
        apiClient.getAttachmentOperation = { _, _ in
            try await request.perform()
        }
        let downloader = AttachmentDownloader(
            apiClient: apiClient,
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer)
        )

        // What a chat's attachment view starts when it appears.
        let onDemandDownloadTask = Task { @MainActor in
            await downloader.downloadAttachmentIfNeeded(for: attachment)
        }
        await request.waitUntilStarted()
        XCTAssertTrue(
            downloader.isDownloading(
                messageId: message.id,
                attachmentId: attachment.id
            )
        )

        let cleanupFinished = AttachmentCleanupFlag()
        let cleanupTask = Task { @MainActor in
            await downloader.cancelAndAwaitAllDownloads()
            cleanupFinished.set()
        }
        for _ in 0..<20 {
            await Task.yield()
        }

        XCTAssertFalse(
            cleanupFinished.isSet,
            "Cleanup must await even an attachment request that ignores task cancellation"
        )
        XCTAssertTrue(
            downloader.isDownloading(
                messageId: message.id,
                attachmentId: attachment.id
            )
        )

        await request.release()
        await cleanupTask.value
        await onDemandDownloadTask.value

        let persistedState = try await fetchAttachmentState(objectID: attachment.objectID)
        XCTAssertEqual(apiClient.getAttachmentCallCountSnapshot(), 1)
        XCTAssertEqual(persistedState.state, .queued)
        XCTAssertNil(persistedState.lastDownloadFailedAt)
        XCTAssertNil(persistedState.localURL)
        XCTAssertNil(persistedState.previewURL)
        XCTAssertFalse(
            downloader.isDownloading(
                messageId: message.id,
                attachmentId: attachment.id
            )
        )
        XCTAssertNil(
            downloader.downloadProgress(
                messageId: message.id,
                attachmentId: attachment.id
            )
        )
    }

    @MainActor
    func testCancelAndAwaitAllDownloadsDrainsManualRequestWithoutRetryOrFailureWrite() async throws {
        let message = MessageBuilder()
            .withId("message-cancelled-automatic-retry")
            .withAttachments()
            .build(in: viewContext)
        let attachment = AttachmentBuilder()
            .withId("att-cancelled-automatic-retry")
            .withFilename("cancelled.dat")
            .withMimeType("application/octet-stream")
            .queued()
            .forMessage(message)
            .build(in: viewContext)
        try saveViewContext()

        let request = SuspendedAttachmentRequest(outcome: .failure)
        let apiClient = MockGmailAPIClient()
        apiClient.getAttachmentOperation = { _, _ in
            try await request.perform()
        }
        let downloader = AttachmentDownloader(
            apiClient: apiClient,
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer)
        )

        let manualDownloadTask = Task { @MainActor in
            await downloader.downloadAttachmentIfNeeded(for: attachment)
        }
        await request.waitUntilStarted()
        let cleanupFinished = AttachmentCleanupFlag()
        let cleanupTask = Task { @MainActor in
            await downloader.cancelAndAwaitAllDownloads()
            cleanupFinished.set()
        }
        for _ in 0..<20 {
            await Task.yield()
        }
        XCTAssertFalse(
            cleanupFinished.isSet,
            "Teardown must drain a manual writer it does not own as a Task"
        )
        await request.release()
        await cleanupTask.value
        await manualDownloadTask.value

        let persistedState = try await fetchAttachmentState(objectID: attachment.objectID)
        XCTAssertEqual(apiClient.getAttachmentCallCountSnapshot(), 1)
        XCTAssertEqual(persistedState.state, .queued)
        XCTAssertNil(persistedState.lastDownloadFailedAt)
        XCTAssertNil(persistedState.localURL)
        XCTAssertNil(persistedState.previewURL)
        let observedCancellation = await request.observedCancellation
        XCTAssertTrue(
            observedCancellation,
            "Teardown must cancel the downloader-owned task running the manual/CID operation"
        )
    }

    @MainActor
    func testCancelAndAwaitAllDownloadsDrainsCIDReadAfterDownloadPersistence() async throws {
        let message = MessageBuilder()
            .withId("message-cid-read-drain")
            .withAttachments()
            .build(in: viewContext)
        let attachment = AttachmentBuilder()
            .withId("att-cid-read-drain")
            .withFilename("cid.txt")
            .withMimeType("text/plain")
            .queued()
            .forMessage(message)
            .build(in: viewContext)
        try saveViewContext()

        let downloadedData = Data("old account CID".utf8)
        let apiClient = MockGmailAPIClient()
        apiClient.attachmentResponses["\(message.id):\(attachment.id!)"] = downloadedData
        let readGate = SuspendedAttachmentRequest(outcome: .success(downloadedData))
        let downloader = AttachmentDownloader(
            apiClient: apiClient,
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            loadAttachmentData: { _ in try? await readGate.perform() }
        )
        let backgroundContext = testStack.newBackgroundContext()
        defer {
            AttachmentPaths.deleteFile(
                at: AttachmentPaths.originalPath(
                    messageId: message.id,
                    attachmentId: "att-cid-read-drain",
                    ext: "txt"
                )
            )
        }

        let cidReadTask = Task { @MainActor in
            await downloader.downloadAttachmentData(
                attachmentObjectID: attachment.objectID,
                messageId: message.id,
                in: backgroundContext
            )
        }
        await readGate.waitUntilStarted()

        let cleanupFinished = AttachmentCleanupFlag()
        let cleanupTask = Task { @MainActor in
            await downloader.cancelAndAwaitAllDownloads()
            cleanupFinished.set()
        }
        for _ in 0..<20 {
            await Task.yield()
        }
        XCTAssertFalse(
            cleanupFinished.isSet,
            "Account cleanup must wait for the CID file-read continuation"
        )

        await readGate.release()
        await cleanupTask.value
        let result = await cidReadTask.value

        XCTAssertNil(result, "A CID read invalidated by teardown must not publish old-account bytes")
        XCTAssertTrue(cleanupFinished.isSet)
    }

    @MainActor
    func testConcurrentCIDReadsJoinTheSameDownloadAndBothReturnData() async throws {
        let message = MessageBuilder()
            .withId("message-concurrent-cid")
            .withAttachments()
            .build(in: viewContext)
        let attachment = AttachmentBuilder()
            .withId("att-concurrent-cid")
            .withFilename("inline.txt")
            .withMimeType("text/plain")
            .queued()
            .forMessage(message)
            .build(in: viewContext)
        try saveViewContext()

        let downloadedData = Data("shared CID bytes".utf8)
        let request = SuspendedAttachmentRequest(outcome: .success(downloadedData))
        let apiClient = MockGmailAPIClient()
        apiClient.getAttachmentOperation = { _, _ in
            try await request.perform()
        }
        let downloader = AttachmentDownloader(
            apiClient: apiClient,
            coreDataStack: CoreDataStack(
                persistentContainerForTesting: testStack.persistentContainer
            )
        )
        let firstContext = testStack.newBackgroundContext()
        let secondContext = testStack.newBackgroundContext()
        defer {
            AttachmentPaths.deleteFile(
                at: AttachmentPaths.originalPath(
                    messageId: message.id,
                    attachmentId: "att-concurrent-cid",
                    ext: "txt"
                )
            )
        }

        let firstRead = Task { @MainActor in
            await downloader.downloadAttachmentData(
                attachmentObjectID: attachment.objectID,
                messageId: message.id,
                in: firstContext
            )
        }
        await request.waitUntilStarted()

        let secondRead = Task { @MainActor in
            await downloader.downloadAttachmentData(
                attachmentObjectID: attachment.objectID,
                messageId: message.id,
                in: secondContext
            )
        }
        for _ in 0..<20 {
            await Task.yield()
        }
        XCTAssertEqual(
            apiClient.getAttachmentCallCountSnapshot(),
            1,
            "A concurrent CID reader must join rather than start or skip the active download"
        )

        await request.release()
        let firstData = await firstRead.value
        let secondData = await secondRead.value

        XCTAssertEqual(firstData, downloadedData)
        XCTAssertEqual(secondData, downloadedData)
        XCTAssertEqual(apiClient.getAttachmentCallCountSnapshot(), 1)
    }

    @MainActor
    func testCancelledCoalescedCIDReadReturnsBeforeOwnerDownloadCompletes() async throws {
        let message = MessageBuilder()
            .withId("message-cancelled-cid-waiter")
            .withAttachments()
            .build(in: viewContext)
        let attachment = AttachmentBuilder()
            .withId("att-cancelled-cid-waiter")
            .withFilename("inline.txt")
            .withMimeType("text/plain")
            .queued()
            .forMessage(message)
            .build(in: viewContext)
        try saveViewContext()

        let downloadedData = Data("owner CID bytes".utf8)
        let request = SuspendedAttachmentRequest(outcome: .success(downloadedData))
        let apiClient = MockGmailAPIClient()
        apiClient.getAttachmentOperation = { _, _ in
            try await request.perform()
        }
        let downloader = AttachmentDownloader(
            apiClient: apiClient,
            coreDataStack: CoreDataStack(
                persistentContainerForTesting: testStack.persistentContainer
            )
        )
        let expectedPath = AttachmentPaths.originalPath(
            messageId: message.id,
            attachmentId: "att-cancelled-cid-waiter",
            ext: "txt"
        )
        defer { AttachmentPaths.deleteFile(at: expectedPath) }

        let firstRead = Task { @MainActor in
            await downloader.downloadAttachmentData(
                attachmentObjectID: attachment.objectID,
                messageId: message.id,
                in: testStack.newBackgroundContext()
            )
        }
        await request.waitUntilStarted()

        let waiterFinished = AttachmentCleanupFlag()
        let secondRead = Task { @MainActor in
            defer { waiterFinished.set() }
            return await downloader.downloadAttachmentData(
                attachmentObjectID: attachment.objectID,
                messageId: message.id,
                in: testStack.newBackgroundContext()
            )
        }
        for _ in 0..<20 {
            await Task.yield()
        }
        XCTAssertEqual(apiClient.getAttachmentCallCountSnapshot(), 1)

        secondRead.cancel()
        // A cancelled coalesced reader must be removed and resumed without
        // waiting for the owner request, which stays suspended until release.
        await waitUntil { waiterFinished.isSet }
        if !waiterFinished.isSet {
            // Avoid hanging the test on the exact regression being asserted.
            await request.release()
        }
        let cancelledWaiterData = await secondRead.value
        XCTAssertNil(cancelledWaiterData)

        await request.release()
        let ownerData = await firstRead.value
        XCTAssertEqual(ownerData, downloadedData)
        XCTAssertEqual(apiClient.getAttachmentCallCountSnapshot(), 1)
    }

    @MainActor
    func testOnDemandDownloadRecoversLegacySynthesizedInlineStorageForForwarding() async throws {
        AttachmentPaths.setupDirectories()
        let messageID = "message-legacy-inline-forwarding"
        let authoritativeData = Data("authoritative inline forwarding bytes".utf8)
        let recoveredMessage = makeSynthesizedInlineMessage(
            messageID: messageID,
            data: authoritativeData,
            partID: "1.2",
            filename: "forwarded.txt",
            mimeType: "text/plain",
            contentID: "forwarded-inline@example.com"
        )
        let legacyPath = AttachmentPaths.originalPath(
            idOrUUID: recoveredMessage.attachmentID,
            ext: "txt"
        )
        let staleSiblingData = Data("stale sibling message bytes".utf8)
        XCTAssertTrue(AttachmentPaths.saveData(staleSiblingData, to: legacyPath))

        let message = MessageBuilder()
            .withId(messageID)
            .withAttachments()
            .build(in: viewContext)
        let attachment = AttachmentBuilder()
            .withId(recoveredMessage.attachmentID)
            .withFilename("forwarded.txt")
            .withMimeType("text/plain")
            .withContentId("forwarded-inline@example.com")
            .downloaded()
            .withLocalURL(legacyPath)
            .forMessage(message)
            .build(in: viewContext)
        try saveViewContext()

        let apiClient = MockGmailAPIClient()
        apiClient.getMessageResponses[messageID] = recoveredMessage.message
        let downloader = AttachmentDownloader(
            apiClient: apiClient,
            coreDataStack: CoreDataStack(
                persistentContainerForTesting: testStack.persistentContainer
            )
        )

        // The legacy row is "downloaded" at a path that is not this message's,
        // so the view that shows it asks for it again (`needsRedownload`).
        XCTAssertTrue(attachment.needsRedownload)
        let source = await downloader.downloadAttachmentForForwarding(attachment).source
        XCTAssertEqual(source?.parts.map(\.partID), ["1.2"])
        XCTAssertEqual(source?.parts.map(\.attachmentID), [recoveredMessage.attachmentID])

        let persistedState = try await fetchAttachmentState(
            objectID: attachment.objectID
        )
        let recoveredPath = try XCTUnwrap(persistedState.localURL)
        defer {
            AttachmentPaths.deleteFile(at: legacyPath)
            AttachmentPaths.deleteFile(at: recoveredPath)
        }

        XCTAssertNotEqual(recoveredPath, legacyPath)
        XCTAssertTrue(
            AttachmentPaths.isReadableStoragePath(
                recoveredPath,
                messageId: messageID,
                attachmentId: recoveredMessage.attachmentID
            )
        )
        XCTAssertEqual(AttachmentPaths.loadData(from: recoveredPath), authoritativeData)
        XCTAssertNotEqual(AttachmentPaths.loadData(from: recoveredPath), staleSiblingData)
        XCTAssertEqual(apiClient.getMessageCallCountSnapshot(), 1)
        XCTAssertEqual(apiClient.getAttachmentCallCountSnapshot(), 0)

        viewContext.refresh(attachment, mergeChanges: true)
        let forwardingInfo = try XCTUnwrap(
            OutboundAttachmentContextBuilder(viewContext: viewContext)
                .buildInlineAttachmentInfos(from: [attachment])
                .first
        )
        XCTAssertEqual(forwardingInfo.localURL, recoveredPath)
        XCTAssertEqual(AttachmentPaths.loadData(from: forwardingInfo.localURL), authoritativeData)
    }

    @MainActor
    func testConcurrentSynthesizedInlineSiblingReadsShareMessageRecoveryAfterOwnerCancellation() async throws {
        AttachmentPaths.setupDirectories()
        let messageID = "message-concurrent-inline-siblings-\(UUID().uuidString)"
        let firstData = Data("first inline sibling".utf8)
        let secondData = Data("second inline sibling".utf8)
        let firstRecovered = makeSynthesizedInlineMessage(
            messageID: messageID,
            data: firstData,
            partID: "1.1",
            filename: "first.txt",
            mimeType: "text/plain",
            contentID: "first-inline@example.com"
        )
        let secondRecovered = makeSynthesizedInlineMessage(
            messageID: messageID,
            data: secondData,
            partID: "1.2",
            filename: "second.txt",
            mimeType: "text/plain",
            contentID: "second-inline@example.com"
        )
        let firstPart = try XCTUnwrap(firstRecovered.message.payload?.parts?.first)
        let secondPart = try XCTUnwrap(secondRecovered.message.payload?.parts?.first)
        let recoveredMessage = GmailMessage(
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
                parts: [firstPart, secondPart]
            ),
            sizeEstimate: firstData.count + secondData.count
        )

        let message = MessageBuilder()
            .withId(messageID)
            .withAttachments()
            .build(in: viewContext)
        let firstAttachment = AttachmentBuilder()
            .withId(firstRecovered.attachmentID)
            .withFilename("first.txt")
            .withMimeType("text/plain")
            .withContentId("first-inline@example.com")
            .queued()
            .forMessage(message)
            .build(in: viewContext)
        let secondAttachment = AttachmentBuilder()
            .withId(secondRecovered.attachmentID)
            .withFilename("second.txt")
            .withMimeType("text/plain")
            .withContentId("second-inline@example.com")
            .queued()
            .forMessage(message)
            .build(in: viewContext)
        try saveViewContext()

        let firstPath = AttachmentPaths.originalPath(
            messageId: messageID,
            attachmentId: firstRecovered.attachmentID,
            ext: "txt"
        )
        let secondPath = AttachmentPaths.originalPath(
            messageId: messageID,
            attachmentId: secondRecovered.attachmentID,
            ext: "txt"
        )
        defer {
            AttachmentPaths.deleteFile(at: firstPath)
            AttachmentPaths.deleteFile(at: secondPath)
        }

        let apiClient = MockGmailAPIClient()
        let messageRequest = SuspendedMessageRequest(message: recoveredMessage)
        apiClient.getMessageOperation = { _, _ in
            await messageRequest.perform()
        }
        let downloader = AttachmentDownloader(
            apiClient: apiClient,
            coreDataStack: CoreDataStack(
                persistentContainerForTesting: testStack.persistentContainer
            )
        )

        let ownerFinished = AttachmentCleanupFlag()
        let ownerRead = Task { @MainActor in
            defer { ownerFinished.set() }
            return await downloader.downloadAttachmentData(
                attachmentObjectID: firstAttachment.objectID,
                messageId: messageID,
                in: testStack.newBackgroundContext()
            )
        }
        await messageRequest.waitUntilStarted()
        XCTAssertEqual(apiClient.getMessageCallCountSnapshot(), 1)

        let siblingRead = Task { @MainActor in
            await downloader.downloadAttachmentData(
                attachmentObjectID: secondAttachment.objectID,
                messageId: messageID,
                in: testStack.newBackgroundContext()
            )
        }
        // The sibling registers its own download key just before the
        // synthesized-inline branch, so waiting on it puts the sibling on the
        // recovery path while the owner's recovery is still suspended.
        // Revert-check: no longer storing the operation in
        // `activeSynthesizedInlineRecoveries` fails this assertion and the
        // final count assertion.
        // HONEST SCOPE: one background-context read (the already-readable
        // check) separates that registration from joining the recovery, and
        // nothing observable marks the join itself. A sibling that started its
        // own recovery raises the count asynchronously, so this assertion
        // catches it only when the poll interval outlasts that hop; the count
        // assertion after the sibling's result catches it regardless.
        await waitUntil {
            downloader.isDownloading(
                messageId: messageID,
                attachmentId: secondRecovered.attachmentID
            )
        }
        XCTAssertEqual(
            apiClient.getMessageCallCountSnapshot(),
            1,
            "Synthesized inline siblings must join the message-level recovery"
        )

        ownerRead.cancel()
        // A canceled CID owner must stop waiting while shared recovery
        // continues for siblings.
        await waitUntil { ownerFinished.isSet }
        if !ownerFinished.isSet {
            // Avoid hanging the test on the exact regression being asserted.
            await messageRequest.release()
        }
        let ownerResult = await ownerRead.value
        XCTAssertNil(ownerResult)

        await messageRequest.release()
        let siblingResult = await siblingRead.value

        XCTAssertEqual(siblingResult, secondData)
        XCTAssertEqual(apiClient.getMessageCallCountSnapshot(), 1)

        let firstState = try await fetchAttachmentState(objectID: firstAttachment.objectID)
        let secondState = try await fetchAttachmentState(objectID: secondAttachment.objectID)
        XCTAssertEqual(firstState.state, .downloaded)
        XCTAssertEqual(secondState.state, .downloaded)
        XCTAssertEqual(firstState.localURL, firstPath)
        XCTAssertEqual(secondState.localURL, secondPath)
        XCTAssertEqual(AttachmentPaths.loadData(from: firstPath), firstData)
        XCTAssertEqual(AttachmentPaths.loadData(from: secondPath), secondData)
    }

    /// Review item 1 (architecture review 2026-11): an image taller than `Int16.max` once
    /// trapped the processing task's `Int16(dimensions.height)` before the row was written, so
    /// the row stayed queued and every sweep after a sync, and every opening of the chat,
    /// crashed the app again. The PNG is a few hundred bytes, as a sender's would be.
    /// Revert-check: put back `Int16(dimensions.width)` / `Int16(dimensions.height)` in
    /// `AttachmentDownloader.performDownloadAttachment`. HONEST SCOPE: the revert does not fail
    /// this test, it traps the test host, which is the bug; the clamp's values are pinned in
    /// `AttachmentMetadataBoundsTests`.
    @MainActor
    func testDownloadAttachment_imageTallerThanInt16Max_endsDownloadedWithItsHeightClamped() async throws {
        let png = try TestImageData.encoded(as: .png, pixelSizes: [CGSize(width: 1, height: 40_000)])
        XCTAssertLessThan(png.count, 4_096)
        XCTAssertEqual(ImageProcessor.getImageDimensions(from: png), CGSize(width: 1, height: 40_000))

        let message = MessageBuilder()
            .withId("message-oversized-image-\(UUID().uuidString)")
            .withAttachments()
            .build(in: viewContext)
        let attachmentID = "attachment-oversized-image-\(UUID().uuidString)"
        let attachment = AttachmentBuilder()
            .withId(attachmentID)
            .withFilename("strip.png")
            .withMimeType("image/png")
            .queued()
            .forMessage(message)
            .build(in: viewContext)
        try saveViewContext()

        let apiClient = MockGmailAPIClient()
        apiClient.attachmentResponses["\(message.id):\(attachmentID)"] = png
        let downloader = AttachmentDownloader(
            apiClient: apiClient,
            coreDataStack: CoreDataStack(
                persistentContainerForTesting: testStack.persistentContainer
            )
        )
        let originalPath = AttachmentPaths.originalPath(
            messageId: message.id,
            attachmentId: attachmentID,
            ext: "png"
        )
        defer {
            AttachmentPaths.deleteFile(at: originalPath)
            AttachmentPaths.deleteFile(
                at: AttachmentPaths.previewPath(messageId: message.id, attachmentId: attachmentID)
            )
        }

        await downloader.downloadAttachment(
            attachmentObjectID: attachment.objectID,
            messageId: message.id,
            in: testStack.newBackgroundContext()
        )

        let persisted = try await testStack.performBackgroundTask { context in
            guard let row = try context.existingObject(with: attachment.objectID) as? Attachment else {
                throw NSError(domain: "AttachmentDownloaderTests", code: 1)
            }
            return (state: row.state, localURL: row.localURL, width: row.width, height: row.height)
        }
        XCTAssertEqual(persisted.state, .downloaded)
        XCTAssertEqual(persisted.localURL, originalPath)
        XCTAssertEqual(persisted.width, 1)
        XCTAssertEqual(persisted.height, Int16.max)
    }

    @MainActor
    func testCIDReadDoesNotReturnLegacyPathAfterRedownloadFails() async throws {
        let message = MessageBuilder()
            .withId("message-cid-legacy-failure")
            .withAttachments()
            .build(in: viewContext)
        let attachmentID = "attachment-cid-legacy-failure"
        let legacyPath = AttachmentPaths.originalPath(idOrUUID: attachmentID, ext: "png")
        let attachment = AttachmentBuilder()
            .withId(attachmentID)
            .withFilename("legacy.png")
            .withMimeType("image/png")
            .downloaded()
            .withLocalURL(legacyPath)
            .forMessage(message)
            .build(in: viewContext)
        try saveViewContext()

        let staleBytes = Data("another message's bytes".utf8)
        let downloader = AttachmentDownloader(
            apiClient: MockGmailAPIClient(),
            coreDataStack: CoreDataStack(
                persistentContainerForTesting: testStack.persistentContainer
            ),
            loadAttachmentData: { path in
                path == legacyPath ? staleBytes : nil
            }
        )

        let result = await downloader.downloadAttachmentData(
            attachmentObjectID: attachment.objectID,
            messageId: message.id,
            in: testStack.newBackgroundContext()
        )

        XCTAssertNil(result)
        let persistedState = try await fetchAttachmentState(objectID: attachment.objectID)
        XCTAssertEqual(persistedState.state, .failed)
        XCTAssertEqual(persistedState.localURL, legacyPath)
    }

    @MainActor
    func testSuccessfulMigrationClearsLegacyPreviewWhenThumbnailCannotBeGenerated() async throws {
        let message = MessageBuilder()
            .withId("message-preview-migration")
            .withAttachments()
            .build(in: viewContext)
        let attachmentID = "attachment-preview-migration-\(UUID().uuidString)"
        let attachment = AttachmentBuilder()
            .withId(attachmentID)
            .withFilename("invalid.png")
            .withMimeType("image/png")
            .downloaded()
            .withLocalURL(AttachmentPaths.originalPath(idOrUUID: attachmentID, ext: "png"))
            .withPreviewURL(AttachmentPaths.previewPath(idOrUUID: attachmentID))
            .forMessage(message)
            .build(in: viewContext)
        try saveViewContext()

        let apiClient = MockGmailAPIClient()
        apiClient.attachmentResponses["\(message.id):\(attachmentID)"] = Data("not an image".utf8)
        let downloader = AttachmentDownloader(
            apiClient: apiClient,
            coreDataStack: CoreDataStack(
                persistentContainerForTesting: testStack.persistentContainer
            )
        )
        let expectedOriginalPath = AttachmentPaths.originalPath(
            messageId: message.id,
            attachmentId: attachmentID,
            ext: "png"
        )
        defer {
            AttachmentPaths.deleteFile(at: expectedOriginalPath)
            AttachmentPaths.deleteFile(
                at: AttachmentPaths.previewPath(
                    messageId: message.id,
                    attachmentId: attachmentID
                )
            )
        }

        await downloader.downloadAttachment(
            attachmentObjectID: attachment.objectID,
            messageId: message.id,
            in: testStack.newBackgroundContext()
        )

        let persistedState = try await fetchAttachmentState(objectID: attachment.objectID)
        XCTAssertEqual(persistedState.state, .downloaded)
        XCTAssertEqual(persistedState.localURL, expectedOriginalPath)
        XCTAssertNil(persistedState.previewURL)

        viewContext.refresh(attachment, mergeChanges: true)
        XCTAssertFalse(attachment.needsRedownload)
    }

    /// The download that stores an evicted original again clears its marker, so the views and
    /// the next eviction run read it as a downloaded attachment again.
    ///
    /// Revert-check: the `originalEvicted = false` write in
    /// `AttachmentDownloader.performAttachmentDownload`.
    @MainActor
    func testDownloadAttachment_ofAnEvictedOriginal_clearsTheEvictionMarker() async throws {
        let message = MessageBuilder()
            .withId("message-evicted-\(UUID().uuidString)")
            .withAttachments()
            .build(in: viewContext)
        let attachmentID = "attachment-evicted-\(UUID().uuidString)"
        let originalPath = AttachmentPaths.originalPath(messageId: message.id, attachmentId: attachmentID, ext: "png")
        let attachment = AttachmentBuilder()
            .withId(attachmentID)
            .withFilename("photo.png")
            .withMimeType("image/png")
            .downloaded()
            .withLocalURL(originalPath)
            .withPreviewURL(AttachmentPaths.previewPath(messageId: message.id, attachmentId: attachmentID))
            .forMessage(message)
            .build(in: viewContext)
        attachment.originalEvicted = true
        try saveViewContext()

        let apiClient = MockGmailAPIClient()
        apiClient.attachmentResponses["\(message.id):\(attachmentID)"] = Data("not an image".utf8)
        let downloader = AttachmentDownloader(
            apiClient: apiClient,
            coreDataStack: CoreDataStack(
                persistentContainerForTesting: testStack.persistentContainer
            )
        )
        defer {
            AttachmentPaths.deleteFile(at: originalPath)
            AttachmentPaths.deleteFile(
                at: AttachmentPaths.previewPath(messageId: message.id, attachmentId: attachmentID)
            )
        }

        await downloader.downloadAttachment(
            attachmentObjectID: attachment.objectID,
            messageId: message.id,
            in: testStack.newBackgroundContext()
        )

        let objectID = attachment.objectID
        let stored = try await testStack.performBackgroundTask { context in
            guard let attachment = try context.existingObject(with: objectID) as? Attachment else {
                throw NSError(domain: "AttachmentDownloaderTests", code: 1)
            }
            return (attachment.state, attachment.originalEvicted)
        }
        XCTAssertEqual(stored.0, .downloaded)
        XCTAssertFalse(stored.1)
    }

    /// A download of an original the eviction pass removed, its preview still on disk, that
    /// fails (offline, a 5xx): the row stays `downloaded` while it runs and after, still evicted,
    /// and its preview stays, so the chat goes on drawing the photo. While it runs, its message
    /// is one the pass leaves alone.
    ///
    /// Its failure's time is recorded, as any failed download's is.
    ///
    /// Revert-check, one at a time: the `isEvictedOriginalBesideItsPreview` check in
    /// `AttachmentDownloader.performDownloadAttachmentIfNeeded` (the row is `queued` while it
    /// runs), the restore branch of `rollBack(exactOriginalPath:)` in `performAttachmentDownload`
    /// (the preview is removed), the `if !restoresEvictedOriginal` around the failure's state
    /// write (the row is marked `.failed`), the failure's `lastDownloadFailedAt` write, and
    /// `downloadingMessageIDs` answering an empty set.
    @MainActor
    func testDownloadAttachmentIfNeeded_evictedOriginalBesideItsPreview_failing_keepsTheRowAndThePreview() async throws {
        let fixture = try makeEvictedOriginalBesideItsPreview()
        defer { fixture.removeFiles() }
        let request = SuspendedAttachmentRequest(outcome: .failure)
        let apiClient = MockGmailAPIClient()
        apiClient.getAttachmentOperation = { _, _ in
            try await request.perform()
        }
        let downloader = AttachmentDownloader(
            apiClient: apiClient,
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer)
        )

        let download = Task { @MainActor in
            await downloader.downloadAttachmentIfNeeded(for: fixture.attachment)
        }
        await request.waitUntilStarted()
        let whileRunning = try await fetchAttachmentState(objectID: fixture.attachment.objectID)
        XCTAssertEqual(whileRunning.state, .downloaded)
        XCTAssertEqual(downloader.downloadingMessageIDs(), [fixture.messageID])
        await request.release()
        await download.value

        let after = try await fetchAttachmentState(objectID: fixture.attachment.objectID)
        XCTAssertEqual(apiClient.getAttachmentCallCountSnapshot(), 1)
        XCTAssertEqual(after.state, .downloaded)
        XCTAssertNotNil(after.lastDownloadFailedAt)
        XCTAssertEqual(after.previewURL, fixture.previewPath)
        let stillEvicted = try await fetchOriginalEvicted(fixture.attachment.objectID)
        XCTAssertTrue(stillEvicted)
        XCTAssertEqual(AttachmentPaths.loadData(from: fixture.previewPath), fixture.previewData)
        XCTAssertEqual(downloader.downloadingMessageIDs(), [])
    }

    /// The same download succeeding puts the original back and clears the marker, and leaves
    /// the preview the row was drawn from as it was: it is not made again from the original.
    ///
    /// Revert-check, one at a time: the `guard !restoresEvictedOriginal` in the processing task
    /// of `AttachmentDownloader.performAttachmentDownload` (a new preview is written over it),
    /// and the restore branch's `originalEvicted = false` (the marker stays).
    @MainActor
    func testDownloadAttachmentIfNeeded_evictedOriginalBesideItsPreview_succeeding_restoresTheOriginalAlone() async throws {
        let fixture = try makeEvictedOriginalBesideItsPreview()
        defer { fixture.removeFiles() }
        let original = try TestImageData.encoded(as: .jpeg, pixelSizes: [CGSize(width: 2_000, height: 20)])
        let apiClient = MockGmailAPIClient()
        apiClient.attachmentResponses["\(fixture.messageID):\(fixture.attachmentID)"] = original
        let downloader = AttachmentDownloader(
            apiClient: apiClient,
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer)
        )

        await downloader.downloadAttachmentIfNeeded(for: fixture.attachment)

        let after = try await fetchAttachmentState(objectID: fixture.attachment.objectID)
        XCTAssertEqual(after.state, .downloaded)
        XCTAssertEqual(after.localURL, fixture.originalPath)
        XCTAssertEqual(after.previewURL, fixture.previewPath)
        let stillEvicted = try await fetchOriginalEvicted(fixture.attachment.objectID)
        XCTAssertFalse(stillEvicted)
        XCTAssertEqual(AttachmentPaths.loadData(from: fixture.originalPath), original)
        XCTAssertEqual(AttachmentPaths.loadData(from: fixture.previewPath), fixture.previewData)
    }

    /// A restore whose save does not land (here a context holding an object that cannot be
    /// saved) removes the original it wrote: left beside a row still marked evicted, that
    /// original would never be evicted again. The row is left as it was, evicted and drawn from
    /// its preview.
    ///
    /// Revert-check: the `rollBack(exactOriginalPath: originalPath)` under `!saveSucceeded` in
    /// `AttachmentDownloader.performAttachmentDownload` (the original stays on disk).
    @MainActor
    func testDownloadAttachment_evictedOriginalWhoseSaveFails_removesTheOriginalItWrote() async throws {
        let fixture = try makeEvictedOriginalBesideItsPreview()
        defer { fixture.removeFiles() }
        let original = try TestImageData.encoded(as: .jpeg, pixelSizes: [CGSize(width: 2_000, height: 20)])
        let apiClient = MockGmailAPIClient()
        apiClient.attachmentResponses["\(fixture.messageID):\(fixture.attachmentID)"] = original
        let downloader = AttachmentDownloader(
            apiClient: apiClient,
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer)
        )
        let context = testStack.newBackgroundContext()
        // A message with no ID, which fails validation: the download's save of this context fails.
        await context.perform {
            _ = NSEntityDescription.insertNewObject(forEntityName: "Message", into: context)
        }

        await downloader.downloadAttachment(
            attachmentObjectID: fixture.attachment.objectID,
            messageId: fixture.messageID,
            in: context
        )

        XCTAssertEqual(apiClient.getAttachmentCallCountSnapshot(), 1)
        XCTAssertNil(AttachmentPaths.loadData(from: fixture.originalPath))
        let after = try await fetchAttachmentState(objectID: fixture.attachment.objectID)
        XCTAssertEqual(after.state, .downloaded)
        let stillEvicted = try await fetchOriginalEvicted(fixture.attachment.objectID)
        XCTAssertTrue(stillEvicted)
        XCTAssertEqual(AttachmentPaths.loadData(from: fixture.previewPath), fixture.previewData)
    }

    /// The full-message recovery of a synthesized inline part stores its original again, and a
    /// row it stores that way carries no eviction marker after it, so the health count does not
    /// count it as evicted. The eviction pass takes no such row (its predicate leaves `local_`
    /// IDs out); this is the defense behind that.
    ///
    /// Revert-check: the `originalEvicted = false` write in `SynthesizedInlineAttachmentRecovery`'s
    /// persistence (the marker stays).
    @MainActor
    func testSynthesizedInlineRecovery_ofARowMarkedEvicted_clearsTheMarker() async throws {
        AttachmentPaths.setupDirectories()
        let messageID = "message-evicted-inline-\(UUID().uuidString)"
        let recovered = makeSynthesizedInlineMessage(
            messageID: messageID,
            data: Data("recovered inline bytes".utf8),
            partID: "1.2",
            filename: "inline.txt",
            mimeType: "text/plain",
            contentID: "evicted-inline@example.com"
        )
        let message = MessageBuilder()
            .withId(messageID)
            .withAttachments()
            .build(in: viewContext)
        let attachment = AttachmentBuilder()
            .withId(recovered.attachmentID)
            .withFilename("inline.txt")
            .withMimeType("text/plain")
            .withContentId("evicted-inline@example.com")
            .downloaded()
            .withLocalURL(AttachmentPaths.originalPath(messageId: messageID, attachmentId: recovered.attachmentID, ext: "txt"))
            .forMessage(message)
            .build(in: viewContext)
        attachment.originalEvicted = true
        try saveViewContext()
        let apiClient = MockGmailAPIClient()
        apiClient.getMessageResponses[messageID] = recovered.message
        let downloader = AttachmentDownloader(
            apiClient: apiClient,
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer)
        )

        await downloader.downloadAttachmentIfNeeded(for: attachment)

        let after = try await fetchAttachmentState(objectID: attachment.objectID)
        defer { AttachmentPaths.deleteFile(at: after.localURL) }
        XCTAssertEqual(apiClient.getMessageCallCountSnapshot(), 1)
        XCTAssertEqual(after.state, .downloaded)
        XCTAssertNotNil(AttachmentPaths.loadData(from: after.localURL))
        let stillEvicted = try await fetchOriginalEvicted(attachment.objectID)
        XCTAssertFalse(stillEvicted)
    }

    private struct EvictedOriginalFixture {
        let attachment: Attachment
        let messageID: String
        let attachmentID: String
        let originalPath: String
        let previewPath: String
        let previewData: Data

        func removeFiles() {
            AttachmentPaths.deleteFile(at: originalPath)
            AttachmentPaths.deleteFile(at: previewPath)
        }
    }

    /// A received photo of 2,000 px whose original the eviction pass removed, its preview on
    /// disk, saved.
    @MainActor
    private func makeEvictedOriginalBesideItsPreview() throws -> EvictedOriginalFixture {
        AttachmentPaths.setupDirectories()
        let messageID = "message-evicted-beside-preview-\(UUID().uuidString)"
        let attachmentID = "attachment-evicted-beside-preview-\(UUID().uuidString)"
        let message = MessageBuilder()
            .withId(messageID)
            .withAttachments()
            .build(in: viewContext)
        let originalPath = AttachmentPaths.originalPath(messageId: messageID, attachmentId: attachmentID, ext: "jpg")
        let previewPath = AttachmentPaths.previewPath(messageId: messageID, attachmentId: attachmentID)
        let previewData = Data("the preview the chat draws".utf8)
        XCTAssertTrue(AttachmentPaths.saveData(previewData, to: previewPath))
        let attachment = AttachmentBuilder()
            .withId(attachmentID)
            .withFilename("photo.jpg")
            .withMimeType("image/jpeg")
            .asImage(width: 2_000, height: 20)
            .downloaded()
            .withLocalURL(originalPath)
            .withPreviewURL(previewPath)
            .forMessage(message)
            .build(in: viewContext)
        attachment.originalEvicted = true
        try saveViewContext()
        XCTAssertTrue(attachment.isEvictedOriginalBesideItsPreview)
        return EvictedOriginalFixture(
            attachment: attachment,
            messageID: messageID,
            attachmentID: attachmentID,
            originalPath: originalPath,
            previewPath: previewPath,
            previewData: previewData
        )
    }

    private func fetchOriginalEvicted(_ objectID: NSManagedObjectID) async throws -> Bool {
        try await testStack.performBackgroundTask { context in
            guard let attachment = try context.existingObject(with: objectID) as? Attachment else {
                throw NSError(domain: "AttachmentDownloaderTests", code: 1)
            }
            return attachment.originalEvicted
        }
    }

    // MARK: - Slots and deadline

    /// Three attachments shown at once transfer two at a time: the third request is sent only
    /// once one of the first two has ended.
    ///
    /// Revert-check: the `downloadSlots.acquire` around the transfer in
    /// `AttachmentDownloader.performAttachmentDownload` (three run at once).
    @MainActor
    func testDownloads_threeShownAtOnce_transferTwoAtATime() async throws {
        let attachments = try makeQueuedTextAttachments(count: 3)
        let gate = TransferGate()
        let apiClient = MockGmailAPIClient()
        apiClient.getAttachmentOperation = { _, _ in
            await gate.pass()
            return Data("bytes".utf8)
        }
        let slots = AttachmentDownloadSlots()
        let downloader = AttachmentDownloader(
            apiClient: apiClient,
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            downloadSlots: slots
        )
        defer { attachments.forEach { removeDownloadedFiles(of: $0) } }

        let downloads = attachments.map { attachment in
            Task { @MainActor in await downloader.downloadAttachmentIfNeeded(for: attachment, priority: .shown) }
        }
        await waitUntilAsync { await slots.occupancy() == (2, 1) }
        let insideBeforeOpening = await gate.inside
        await gate.open()
        for download in downloads { await download.value }

        let mostAtOnce = await gate.mostAtOnce
        XCTAssertEqual(insideBeforeOpening, 2)
        XCTAssertEqual(mostAtOnce, 2)
        XCTAssertEqual(apiClient.getAttachmentCallCountSnapshot(), 3)
        for attachment in attachments {
            let state = try await fetchAttachmentState(objectID: attachment.objectID)
            XCTAssertEqual(state.state, .downloaded)
        }
    }

    /// A transfer still running at its deadline is cancelled, and the row is marked failed as
    /// for any timed-out download.
    ///
    /// Revert-check: `AttachmentTransferDeadline.run` around the transfer in
    /// `AttachmentDownloader.performAttachmentDownload` (the transfer runs its 30 s and the test
    /// fails its bound).
    @MainActor
    func testDownload_pastItsDeadline_isCancelledAndMarkedFailed() async throws {
        let attachment = try XCTUnwrap(makeQueuedTextAttachments(count: 1).first)
        defer { removeDownloadedFiles(of: attachment) }
        let cancelled = CancellationFlag()
        let apiClient = MockGmailAPIClient()
        apiClient.getAttachmentOperation = { _, _ in
            do {
                try await Task.sleep(nanoseconds: 30_000_000_000)
            } catch {
                await cancelled.set()
                throw error
            }
            return Data("bytes".utf8)
        }
        let downloader = AttachmentDownloader(
            apiClient: apiClient,
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            transferDeadline: { _ in 0.1 }
        )

        let finished = await withSoftTimeout(seconds: 10) { @MainActor in
            await downloader.downloadAttachmentIfNeeded(for: attachment)
            return true
        }

        guard finished == true else {
            return XCTFail("the download outlived its deadline")
        }
        let wasCancelled = await cancelled.isSet
        XCTAssertTrue(wasCancelled)
        let state = try await fetchAttachmentState(objectID: attachment.objectID)
        XCTAssertEqual(state.state, .failed)
        XCTAssertNotNil(state.lastDownloadFailedAt)
    }

    /// A sign-out's drain ends a download waiting for a slot as well as the one transferring,
    /// and leaves no slot held and no wait behind.
    ///
    /// Revert-check: the `downloadSlots.release()` after the transfer in
    /// `AttachmentDownloader.performAttachmentDownload` (the drained transfer keeps its slot).
    ///
    /// HONEST SCOPE: the waiting download's own cancellation handler is not what this tests: the
    /// drained holder's release hands the slot to it, cancelled, and it ends anyway.
    /// `AttachmentDownloadSlotsTests.testAcquire_cancelledWhileWaiting_throwsAndHoldsNoSlot` tests
    /// that handler alone.
    @MainActor
    func testCancelAndAwaitAllDownloads_endsADownloadWaitingForASlot() async throws {
        let attachments = try makeQueuedTextAttachments(count: 2)
        defer { attachments.forEach { removeDownloadedFiles(of: $0) } }
        let apiClient = MockGmailAPIClient()
        apiClient.getAttachmentOperation = { _, _ in
            try await Task.sleep(nanoseconds: 30_000_000_000)
            return Data("bytes".utf8)
        }
        let slots = AttachmentDownloadSlots(capacity: 1)
        let downloader = AttachmentDownloader(
            apiClient: apiClient,
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            downloadSlots: slots
        )
        let downloads = attachments.map { attachment in
            Task { @MainActor in await downloader.downloadAttachmentIfNeeded(for: attachment) }
        }
        await waitUntilAsync { await slots.occupancy() == (1, 1) }

        let drained = await withSoftTimeout(seconds: 10) { @MainActor in
            await downloader.cancelAndAwaitAllDownloads()
            return true
        }

        guard drained == true else {
            // The queued download never ended: awaiting it would hang the run.
            return XCTFail("the drain waited on a queued download")
        }
        for download in downloads { await download.value }
        let occupancy = await slots.occupancy()
        XCTAssertEqual(occupancy.inUse, 0)
        XCTAssertEqual(occupancy.waiting, 0)
    }

    /// A person asking for an attachment whose download, started by a view, ends just as they
    /// ask (its wait for a slot cancelled) is not left waiting: the join registers its wait in
    /// the same turn as it found the download, and the promote runs beside it.
    ///
    /// Revert-check: awaiting `downloadSlots.promote` before `waitForActiveDownload` in
    /// `AttachmentDownloader.performAttachmentDownload`, as the first version did (the owner ends
    /// during the promote, before the join waits, and the join waits for good).
    @MainActor
    func testAskedJoin_ofAQueuedDownloadThatEndsMeanwhile_isNotLeftWaiting() async throws {
        let attachments = try makeQueuedTextAttachments(count: 2)
        let holderAttachment = attachments[0]
        let joinedAttachment = attachments[1]
        defer { attachments.forEach { removeDownloadedFiles(of: $0) } }
        let gate = TransferGate()
        let apiClient = MockGmailAPIClient()
        apiClient.getAttachmentOperation = { _, _ in
            await gate.pass()
            return Data("bytes".utf8)
        }
        let promoting = SetOnceFlag()
        let slots = AttachmentDownloadSlots(capacity: 1, beforePromote: {
            await promoting.set()
            try? await Task.sleep(nanoseconds: 300_000_000)
        })
        let downloader = AttachmentDownloader(
            apiClient: apiClient,
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            downloadSlots: slots
        )
        let holder = Task { @MainActor in await downloader.downloadAttachmentIfNeeded(for: holderAttachment, priority: .shown) }
        await waitUntilAsync { await slots.occupancy() == (1, 0) }
        let owner = Task { @MainActor in await downloader.downloadAttachmentIfNeeded(for: joinedAttachment, priority: .shown) }
        await waitUntilAsync { await slots.occupancy() == (1, 1) }

        let joiner = Task { @MainActor in await downloader.downloadAttachmentIfNeeded(for: joinedAttachment) }
        await waitUntilAsync { await promoting.isSet }
        owner.cancel()
        let joined = await withSoftTimeout(seconds: 5) { @MainActor in
            await joiner.value
            return true
        }

        await gate.open()
        await holder.value
        XCTAssertEqual(joined, true, "the join waited for a download that had ended")
    }

    @MainActor
    func testShownJoin_ofAQueuedDownload_isServedNext() async throws {
        let attachments = try makeQueuedTextAttachments(count: 3)
        defer { attachments.forEach { removeDownloadedFiles(of: $0) } }
        let gate = TransferGate()
        let order = TransferOrder()
        let api = MockGmailAPIClient()
        api.getAttachmentOperation = { messageID, _ in
            await order.append(messageID)
            await gate.pass()
            return Data("bytes".utf8)
        }
        let slots = AttachmentDownloadSlots(capacity: 1)
        let downloader = AttachmentDownloader(apiClient: api,
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer), downloadSlots: slots)
        let holder = Task { await downloader.downloadAttachmentIfNeeded(for: attachments[0], priority: .shown) }
        await waitUntilAsync { await slots.occupancy() == (1, 0) }
        let first = Task { await downloader.downloadAttachmentIfNeeded(for: attachments[1], priority: .shown) }
        await waitUntilAsync { await slots.occupancy() == (1, 1) }
        let second = Task { await downloader.downloadAttachmentIfNeeded(for: attachments[2], priority: .shown) }
        await waitUntilAsync { await slots.occupancy() == (1, 2) }
        let join = Task { await downloader.downloadAttachmentIfNeeded(for: attachments[1], priority: .shown) }
        try await Task.sleep(nanoseconds: 100_000_000)
        await gate.open()
        for task in [holder, first, second, join] { await task.value }
        let served = await order.messageIDs
        XCTAssertEqual(served, attachments.map { $0.message?.id ?? "" })
    }

    /// A person asking for an attachment a view queued moves it ahead of a newer shown wait.
    ///
    /// Revert-check: the promote in the join branch of
    /// `AttachmentDownloader.performAttachmentDownload` (the newer view's download goes first).
    @MainActor
    func testAskedJoin_movesAQueuedDownloadAheadOfAnEarlierShownOne() async throws {
        let attachments = try makeQueuedTextAttachments(count: 3)
        let holderAttachment = attachments[0]
        let earlierAttachment = attachments[1]
        let askedAttachment = attachments[2]
        defer { attachments.forEach { removeDownloadedFiles(of: $0) } }
        let gate = TransferGate()
        let order = TransferOrder()
        let apiClient = MockGmailAPIClient()
        apiClient.getAttachmentOperation = { messageId, _ in
            await order.append(messageId)
            await gate.pass()
            return Data("bytes".utf8)
        }
        let slots = AttachmentDownloadSlots(capacity: 1)
        let downloader = AttachmentDownloader(
            apiClient: apiClient,
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            downloadSlots: slots
        )
        let holder = Task { @MainActor in await downloader.downloadAttachmentIfNeeded(for: holderAttachment, priority: .shown) }
        await waitUntilAsync { await slots.occupancy() == (1, 0) }
        let shown = Task { @MainActor in await downloader.downloadAttachmentIfNeeded(for: askedAttachment, priority: .shown) }
        await waitUntilAsync { await slots.occupancy() == (1, 1) }
        let earlier = Task { @MainActor in await downloader.downloadAttachmentIfNeeded(for: earlierAttachment, priority: .shown) }
        await waitUntilAsync { await slots.occupancy() == (1, 2) }

        let asked = Task { @MainActor in await downloader.downloadAttachmentIfNeeded(for: askedAttachment) }
        await waitUntilAsync { await slots.askedWaiting() == 1 }
        await gate.open()
        for download in [holder, earlier, shown, asked] { await download.value }

        let served = await order.messageIDs
        XCTAssertEqual(served, [holderAttachment, askedAttachment, earlierAttachment].map { $0.message?.id ?? "" })
    }

    /// A person asking for an attachment whose download a view started, before that download has
    /// a ticket to promote, still has it served as asked: the owner reads the request when it
    /// takes its place in the queue, and goes ahead of a newer view's download.
    ///
    /// Revert-check: the owner's `askedDownloadKeys.contains(downloadKey) ? .asked : priority` in
    /// `AttachmentDownloader.performAttachmentDownload` taking its own priority alone (the earlier
    /// view's download goes first).
    @MainActor
    func testAskedJoin_beforeTheOwnerHasQueued_isServedAsAsked() async throws {
        let attachments = try makeQueuedTextAttachments(count: 3)
        let holderAttachment = attachments[0]
        let earlierAttachment = attachments[1]
        let askedAttachment = attachments[2]
        defer { attachments.forEach { removeDownloadedFiles(of: $0) } }
        let gate = TransferGate()
        let order = TransferOrder()
        let space = SpaceReadGate()
        let apiClient = MockGmailAPIClient()
        apiClient.getAttachmentOperation = { messageId, _ in
            await order.append(messageId)
            await gate.pass()
            return Data("bytes".utf8)
        }
        let slots = AttachmentDownloadSlots(capacity: 1)
        let downloader = AttachmentDownloader(
            apiClient: apiClient,
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            availableStorageBytes: { await space.read() },
            downloadSlots: slots
        )
        let holder = Task { @MainActor in await downloader.downloadAttachmentIfNeeded(for: holderAttachment, priority: .shown) }
        await waitUntilAsync { await slots.occupancy() == (1, 0) }
        // The view's download of the third passes its first free-space read, at its start, and is
        // held at its second, just before it reserves a ticket and queues.
        await space.hold(afterPassing: 1)
        let shown = Task { @MainActor in await downloader.downloadAttachmentIfNeeded(for: askedAttachment, priority: .shown) }
        await waitUntilAsync { await space.isHolding }

        let asked = Task { @MainActor in await downloader.downloadAttachmentIfNeeded(for: askedAttachment) }
        await waitUntilAsync { downloader.askedDownloadKeyCount == 1 }
        await space.release()
        await waitUntilAsync { await slots.occupancy() == (1, 1) }
        let earlier = Task { @MainActor in await downloader.downloadAttachmentIfNeeded(for: earlierAttachment, priority: .shown) }
        await waitUntilAsync { await slots.occupancy() == (1, 2) }
        await gate.open()
        for download in [holder, earlier, shown, asked] { await download.value }

        let served = await order.messageIDs
        XCTAssertEqual(served, [holderAttachment, askedAttachment, earlierAttachment].map { $0.message?.id ?? "" })
    }

    /// A downloader's transfers share the link by the capacity of the slots it was given, not by
    /// the app's two: with one slot, a transfer has the whole link.
    ///
    /// Revert-check: the default `transferDeadline` in `AttachmentDownloader.init` dividing by
    /// `AttachmentDownloadSlots.defaultCapacity` again (the one-slot case).
    @MainActor
    func testTransferDeadline_sharesTheLinkByTheGivenSlotsCapacity() {
        let byteSize: Int64 = 1_048_576
        for capacity in [1, 3] {
            let downloader = AttachmentDownloader(
                apiClient: MockGmailAPIClient(),
                coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
                downloadSlots: AttachmentDownloadSlots(capacity: capacity)
            )
            XCTAssertEqual(
                downloader.transferDeadline(byteSize),
                AttachmentTransferDeadline.seconds(forByteSize: byteSize, sharedBy: capacity),
                "capacity \(capacity)"
            )
        }
    }

    /// Queued text attachments, one message each, saved.
    @MainActor
    private func makeQueuedTextAttachments(count: Int) throws -> [Attachment] {
        AttachmentPaths.setupDirectories()
        let attachments = (0..<count).map { index -> Attachment in
            let message = MessageBuilder()
                .withId("message-slot-\(index)-\(UUID().uuidString)")
                .withAttachments()
                .build(in: viewContext)
            return AttachmentBuilder()
                .withId("attachment-slot-\(index)-\(UUID().uuidString)")
                .withFilename("notes.txt")
                .withMimeType("text/plain")
                .withByteSize(5)
                .queued()
                .forMessage(message)
                .build(in: viewContext)
        }
        try saveViewContext()
        return attachments
    }

    @MainActor
    private func removeDownloadedFiles(of attachment: Attachment) {
        guard let messageId = attachment.message?.id, let attachmentId = attachment.id else { return }
        AttachmentPaths.deleteFile(at: AttachmentPaths.originalPath(messageId: messageId, attachmentId: attachmentId, ext: "txt"))
        AttachmentPaths.deleteFile(at: AttachmentPaths.previewPath(messageId: messageId, attachmentId: attachmentId))
    }

    @MainActor
    func testConcurrentReusedAttachmentIDKeepsMessageFilesAndRollbackIsolated() async throws {
        let sharedAttachmentID = "shared-remote-attachment-\(UUID().uuidString)"
        let firstMessage = MessageBuilder()
            .withId("message-shared-attachment-first")
            .withAttachments()
            .build(in: viewContext)
        let secondMessage = MessageBuilder()
            .withId("message-shared-attachment-second")
            .withAttachments()
            .build(in: viewContext)
        let failingMessage = MessageBuilder()
            .withId("message-shared-attachment-failing")
            .withAttachments()
            .build(in: viewContext)
        let firstAttachment = AttachmentBuilder()
            .withId(sharedAttachmentID)
            .withFilename("first.dat")
            .withMimeType("application/octet-stream")
            .queued()
            .forMessage(firstMessage)
            .build(in: viewContext)
        let secondAttachment = AttachmentBuilder()
            .withId(sharedAttachmentID)
            .withFilename("second.dat")
            .withMimeType("application/octet-stream")
            .queued()
            .forMessage(secondMessage)
            .build(in: viewContext)
        let failingAttachment = AttachmentBuilder()
            .withId(sharedAttachmentID)
            .withFilename("failing.dat")
            .withMimeType("application/octet-stream")
            .queued()
            .forMessage(failingMessage)
            .build(in: viewContext)
        try saveViewContext()

        let firstData = Data("first message bytes".utf8)
        let secondData = Data("second message bytes".utf8)
        let requestGate = MessageScopedAttachmentRequestGate(
            outcomes: [
                firstMessage.id: .success(firstData),
                secondMessage.id: .success(secondData),
                failingMessage.id: .failure
            ]
        )
        let apiClient = MockGmailAPIClient()
        apiClient.getAttachmentOperation = { messageId, _ in
            try await requestGate.perform(messageId: messageId)
        }
        // Three slots: the gate holds every request until all three are in flight, and the
        // downloader's own two slots would hold the third back.
        let downloader = AttachmentDownloader(
            apiClient: apiClient,
            coreDataStack: CoreDataStack(
                persistentContainerForTesting: testStack.persistentContainer
            ),
            downloadSlots: AttachmentDownloadSlots(capacity: 3)
        )

        let firstTask = Task { @MainActor in
            await downloader.downloadAttachment(
                attachmentObjectID: firstAttachment.objectID,
                messageId: firstMessage.id,
                in: testStack.newBackgroundContext()
            )
        }
        let secondTask = Task { @MainActor in
            await downloader.downloadAttachment(
                attachmentObjectID: secondAttachment.objectID,
                messageId: secondMessage.id,
                in: testStack.newBackgroundContext()
            )
        }
        let failingTask = Task { @MainActor in
            await downloader.downloadAttachment(
                attachmentObjectID: failingAttachment.objectID,
                messageId: failingMessage.id,
                in: testStack.newBackgroundContext()
            )
        }

        await requestGate.waitUntilStarted(count: 3)

        XCTAssertTrue(
            downloader.isDownloading(
                messageId: firstMessage.id,
                attachmentId: sharedAttachmentID
            )
        )
        XCTAssertTrue(
            downloader.isDownloading(
                messageId: secondMessage.id,
                attachmentId: sharedAttachmentID
            )
        )
        XCTAssertTrue(
            downloader.isDownloading(
                messageId: failingMessage.id,
                attachmentId: sharedAttachmentID
            )
        )

        await requestGate.release(messageId: firstMessage.id)
        await firstTask.value

        // Revert-check: replacing isDownloading(messageId:attachmentId:) with
        // attachment-ID-only state makes this completed message inherit either
        // sibling's still-active spinner.
        XCTAssertFalse(
            downloader.isDownloading(
                messageId: firstMessage.id,
                attachmentId: sharedAttachmentID
            )
        )
        XCTAssertNil(
            downloader.downloadProgress(
                messageId: firstMessage.id,
                attachmentId: sharedAttachmentID
            )
        )
        XCTAssertTrue(
            downloader.isDownloading(
                messageId: secondMessage.id,
                attachmentId: sharedAttachmentID
            )
        )
        XCTAssertTrue(
            downloader.isDownloading(
                messageId: failingMessage.id,
                attachmentId: sharedAttachmentID
            )
        )

        await requestGate.release(messageId: secondMessage.id)
        await secondTask.value

        let firstState = try await fetchAttachmentState(objectID: firstAttachment.objectID)
        let secondState = try await fetchAttachmentState(objectID: secondAttachment.objectID)
        let firstPath = try XCTUnwrap(firstState.localURL)
        let secondPath = try XCTUnwrap(secondState.localURL)
        defer {
            AttachmentPaths.deleteFile(at: firstPath)
            AttachmentPaths.deleteFile(at: secondPath)
        }

        XCTAssertNotEqual(firstPath, secondPath)
        XCTAssertEqual(AttachmentPaths.loadData(from: firstPath), firstData)
        XCTAssertEqual(AttachmentPaths.loadData(from: secondPath), secondData)

        // Release a sibling failure only after both successful files exist.
        // Its rollback must not delete either successful message's bytes.
        await requestGate.release(messageId: failingMessage.id)
        await failingTask.value

        let failingState = try await fetchAttachmentState(objectID: failingAttachment.objectID)
        XCTAssertEqual(failingState.state, .failed)
        XCTAssertNil(failingState.localURL)
        XCTAssertEqual(AttachmentPaths.loadData(from: firstPath), firstData)
        XCTAssertEqual(AttachmentPaths.loadData(from: secondPath), secondData)
    }

    @MainActor
    func testCleanupOrphanedFilesCannotStartWhileAccountDownloadsAreSuspended() async throws {
        let attachmentID = "teardown-orphan-\(UUID().uuidString)"
        let relativePath = AttachmentPaths.originalPath(idOrUUID: attachmentID, ext: "dat")
        let fileURL = try XCTUnwrap(AttachmentPaths.fullURL(for: relativePath))
        XCTAssertTrue(AttachmentPaths.saveData(Data("old account".utf8), to: relativePath))
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let downloader = AttachmentDownloader(
            apiClient: MockGmailAPIClient(),
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer)
        )
        await downloader.cancelAndAwaitAllDownloads()

        await downloader.cleanupOrphanedFiles()

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: fileURL.path),
            "A maintenance task arriving during account teardown must be rejected before deleting files"
        )
    }

    @MainActor
    func testReopenAdmissionRecreatesDirectoriesAfterAccountCleanup() async {
        let directoryPreparation = SynchronousCallCounter()
        let downloader = AttachmentDownloader(
            apiClient: MockGmailAPIClient(),
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            prepareDownloadDirectories: {
                directoryPreparation.increment()
            }
        )
        XCTAssertEqual(directoryPreparation.count, 1)

        await downloader.cancelAndAwaitAllDownloads()
        XCTAssertTrue(downloader.reopenAdmission())

        XCTAssertEqual(
            directoryPreparation.count,
            2,
            "Same-process sign-in must recreate directories removed by account cleanup"
        )
    }

    // Revert-check: fails if `AttachmentDownloader.reopenAdmission()` stops
    // returning false from its `activeDownloadOperations.isEmpty` guard (for
    // example by reverting to the Void signature that swallowed the refusal).
    // AuthSession maps that false onto an all-or-none reopen failure, so
    // swallowing it publishes a session whose downloads can never be admitted.
    //
    // HONEST SCOPE: the outstanding operation is manufactured by holding the
    // attachment request gate. AuthSession always drains through
    // `cancelAndAwaitAllDownloads()` before reopening, so this state is
    // unreachable through the account transition paths today; the assertion
    // pins the guard's refusal, not a live regression.
    @MainActor
    func testReopenAdmissionRefusesWhileClosedAccountDownloadIsOutstanding() async throws {
        let attachmentID = "reopen-refusal-\(UUID().uuidString)"
        let message = MessageBuilder()
            .withId("message-reopen-refusal")
            .withAttachments()
            .build(in: viewContext)
        let attachment = AttachmentBuilder()
            .withId(attachmentID)
            .withFilename("outstanding.dat")
            .withMimeType("application/octet-stream")
            .queued()
            .forMessage(message)
            .build(in: viewContext)
        try saveViewContext()

        let requestGate = MessageScopedAttachmentRequestGate(
            outcomes: [message.id: .failure]
        )
        let apiClient = MockGmailAPIClient()
        apiClient.getAttachmentOperation = { messageId, _ in
            try await requestGate.perform(messageId: messageId)
        }
        let downloader = AttachmentDownloader(
            apiClient: apiClient,
            coreDataStack: CoreDataStack(
                persistentContainerForTesting: testStack.persistentContainer
            )
        )

        let downloadTask = Task { @MainActor in
            await downloader.downloadAttachment(
                attachmentObjectID: attachment.objectID,
                messageId: message.id,
                in: testStack.newBackgroundContext()
            )
        }
        await requestGate.waitUntilStarted(count: 1)

        XCTAssertFalse(
            downloader.reopenAdmission(),
            "Download admission must stay closed while an old-account download is still live"
        )

        await requestGate.release(messageId: message.id)
        await downloadTask.value

        XCTAssertTrue(
            downloader.reopenAdmission(),
            "Download admission must reopen once every old-account download has unwound"
        )
    }

    // MARK: - Query Tests

    func testFetchAttachments_filtersByState() throws {
        // Create attachments with different states
        let _ = AttachmentBuilder()
            .withId("att-queued")
            .queued()
            .build(in: viewContext)

        let _ = AttachmentBuilder()
            .withId("att-downloaded")
            .downloaded()
            .build(in: viewContext)

        let _ = AttachmentBuilder()
            .withId("att-failed")
            .failed()
            .build(in: viewContext)

        try saveViewContext()

        // Fetch queued only
        let request = Attachment.fetchRequest()
        request.predicate = NSPredicate(format: "stateRaw == %@", "queued")

        let results = try viewContext.fetch(request)

        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.id, "att-queued")
    }

    func testFetchAttachments_filtersByQueuedOrFailed() throws {
        // Create attachments with different states
        let _ = AttachmentBuilder()
            .withId("att-queued")
            .queued()
            .build(in: viewContext)

        let _ = AttachmentBuilder()
            .withId("att-downloaded")
            .downloaded()
            .build(in: viewContext)

        let _ = AttachmentBuilder()
            .withId("att-failed")
            .failed()
            .build(in: viewContext)

        try saveViewContext()

        // Fetch queued or failed (downloadable attachments)
        let request = Attachment.fetchRequest()
        request.predicate = NSPredicate(format: "stateRaw == %@ OR stateRaw == %@", "queued", "failed")

        let results = try viewContext.fetch(request)

        XCTAssertEqual(results.count, 2)
        let ids = Set(results.compactMap { $0.id })
        XCTAssertTrue(ids.contains("att-queued"))
        XCTAssertTrue(ids.contains("att-failed"))
    }

    // MARK: - isImage / isPDF Tests

    func testAttachment_isImage_returnsCorrectly() throws {
        let jpegAttachment = AttachmentBuilder()
            .withMimeType("image/jpeg")
            .build(in: viewContext)
        XCTAssertTrue(jpegAttachment.isImage)

        let pngAttachment = AttachmentBuilder()
            .withMimeType("image/png")
            .build(in: viewContext)
        XCTAssertTrue(pngAttachment.isImage)

        let pdfAttachment = AttachmentBuilder()
            .withMimeType("application/pdf")
            .build(in: viewContext)
        XCTAssertFalse(pdfAttachment.isImage)

        let textAttachment = AttachmentBuilder()
            .withMimeType("text/plain")
            .build(in: viewContext)
        XCTAssertFalse(textAttachment.isImage)
    }

    func testAttachment_isPDF_returnsCorrectly() throws {
        let pdfAttachment = AttachmentBuilder()
            .withMimeType("application/pdf")
            .build(in: viewContext)
        XCTAssertTrue(pdfAttachment.isPDF)

        let imageAttachment = AttachmentBuilder()
            .withMimeType("image/jpeg")
            .build(in: viewContext)
        XCTAssertFalse(imageAttachment.isPDF)
    }

    func testAttachment_isVideo_returnsCorrectly() throws {
        let mp4Attachment = AttachmentBuilder()
            .withMimeType("video/mp4")
            .build(in: viewContext)
        XCTAssertTrue(mp4Attachment.isVideo)

        let movAttachment = AttachmentBuilder()
            .withMimeType("video/quicktime")
            .build(in: viewContext)
        XCTAssertTrue(movAttachment.isVideo)

        let pdfAttachment = AttachmentBuilder()
            .withMimeType("application/pdf")
            .build(in: viewContext)
        XCTAssertFalse(pdfAttachment.isVideo)
    }

    // MARK: - Signature Image Detection Tests

    func testAttachment_isLikelySignatureImage_smallByteSize() throws {
        // Attachment under 10KB should be detected as likely signature
        let smallAttachment = AttachmentBuilder()
            .asImage(width: 200, height: 100)
            .withByteSize(5000) // 5KB
            .build(in: viewContext)

        XCTAssertTrue(smallAttachment.isLikelySignatureImage, "Small image under 10KB should be likely signature")
    }

    func testAttachment_isLikelySignatureImage_smallDimensions() throws {
        // Attachment with both dimensions <= 100px should be detected as likely signature
        let smallDimensionsAttachment = AttachmentBuilder()
            .asImage(width: 80, height: 80)
            .withByteSize(50000) // 50KB - larger than threshold
            .build(in: viewContext)

        XCTAssertTrue(smallDimensionsAttachment.isLikelySignatureImage, "Image with dimensions <= 100px should be likely signature")
    }

    func testAttachment_isLikelySignatureImage_largeImageIsNotSignature() throws {
        // Normal-sized image should not be detected as signature
        let normalAttachment = AttachmentBuilder()
            .asImage(width: 800, height: 600)
            .withByteSize(500000) // 500KB
            .build(in: viewContext)

        XCTAssertFalse(normalAttachment.isLikelySignatureImage, "Normal sized image should not be detected as signature")
    }

    func testAttachment_isLikelySignatureImage_nonImageIsNotSignature() throws {
        // Non-image attachment should not be detected as signature
        let pdfAttachment = AttachmentBuilder()
            .asPDF()
            .withByteSize(5000) // Small but not an image
            .build(in: viewContext)

        XCTAssertFalse(pdfAttachment.isLikelySignatureImage, "Non-image attachment should not be detected as signature")
    }


    // MARK: - displayableAttachments Tests

    /// Builds the same analysis the live render path computes (ChatMessageRowModel
    /// carries the snapshot equivalent); the legacy Message-internal HTML loading
    /// paths were deleted in favor of this.
    private func builtHTMLAnalysis(for message: Message) -> MessageBubbleHTMLAnalysis {
        MessageBubbleHTMLAnalysisBuilder.build(
            messageID: message.id,
            bodyStorageURI: message.bodyStorageURI,
            hasHTMLSourceHint: message.hasHTMLSource,
            isForwardedEmail: message.isForwardedEmail,
            isLikelyCalendarInvite: message.isLikelyCalendarInvite,
            bodyText: message.bodyText,
            cleanedSnippet: message.cleanedSnippet,
            subject: message.subject,
            attachmentSnapshots: message.attachmentsArray.map(\.bubbleSnapshot),
            handler: HTMLContentHandler.shared
        )
    }

    func testMessage_displayableAttachments_filtersSignatureImages() throws {
        let message = MessageBuilder()
            .withId("msg-with-attachments")
            .withAttachments()
            .build(in: viewContext)

        // Add a normal image
        let _ = AttachmentBuilder()
            .withId("att-normal")
            .asImage(width: 800, height: 600)
            .withByteSize(100000)
            .forMessage(message)
            .build(in: viewContext)

        // Add a signature image (small bytes)
        let _ = AttachmentBuilder()
            .withId("att-signature")
            .asImage(width: 200, height: 50)
            .withByteSize(5000) // Under 10KB
            .forMessage(message)
            .build(in: viewContext)

        try saveViewContext()

        // Fetch fresh message
        let fetchedMessage = try viewContext.existingObject(with: message.objectID) as? Message

        let displayable = fetchedMessage.map {
            $0.displayableAttachments(using: builtHTMLAnalysis(for: $0), hidingInlineReferencedInHTML: true)
        } ?? []

        // Should only include the normal image, not the signature
        XCTAssertEqual(displayable.count, 1)
        XCTAssertEqual(displayable.first?.id, "att-normal")
    }

    func testMessage_displayableAttachments_hidingInlineReferencedInHTML_filtersCIDReferencedInlineImages() throws {
        let messageId = "msg-inline-filter-\(UUID().uuidString)"
        let message = MessageBuilder()
            .withId(messageId)
            .withAttachments()
            .build(in: viewContext)

        // Attachment referenced by cid: in HTML should be hidden when `hidingInlineReferencedInHTML` is true.
        let _ = AttachmentBuilder()
            .withId("att-inline")
            .withFilename("inline.jpg")
            .withContentId("CID_INLINE")
            .asImage(width: 800, height: 600)
            .withByteSize(100000)
            .forMessage(message)
            .build(in: viewContext)

        // Attachment not referenced by cid: should remain visible.
        let _ = AttachmentBuilder()
            .withId("att-regular")
            .withFilename("regular.jpg")
            .withContentId("CID_OTHER")
            .asImage(width: 800, height: 600)
            .withByteSize(100000)
            .forMessage(message)
            .build(in: viewContext)

        let handler = HTMLContentHandler.shared
        _ = handler.saveHTML("<html><body><img src=\"cid:CID_INLINE\"></body></html>", for: messageId)

        try saveViewContext()

        let fetchedMessage = try XCTUnwrap(viewContext.existingObject(with: message.objectID) as? Message)
        let analysis = builtHTMLAnalysis(for: fetchedMessage)
        let hiddenInline = fetchedMessage.displayableAttachments(using: analysis, hidingInlineReferencedInHTML: true)
        XCTAssertEqual(hiddenInline.compactMap { $0.id }.sorted(), ["att-regular"])

        let showAll = fetchedMessage.displayableAttachments(using: analysis, hidingInlineReferencedInHTML: false)
        XCTAssertEqual(showAll.compactMap { $0.id }.sorted(), ["att-inline", "att-regular"])

        handler.deleteHTML(for: messageId)
    }

    func testMessage_displayableAttachments_usingPrecomputedHTMLAnalysis_filtersCIDReferencedInlineImages() throws {
        let messageId = "msg-inline-analysis-\(UUID().uuidString)"
        let message = MessageBuilder()
            .withId(messageId)
            .withAttachments()
            .build(in: viewContext)

        let _ = AttachmentBuilder()
            .withId("att-inline")
            .withFilename("inline.jpg")
            .withContentId("CID_INLINE")
            .asImage(width: 800, height: 600)
            .withByteSize(100000)
            .forMessage(message)
            .build(in: viewContext)

        let _ = AttachmentBuilder()
            .withId("att-regular")
            .withFilename("regular.jpg")
            .withContentId("CID_OTHER")
            .asImage(width: 800, height: 600)
            .withByteSize(100000)
            .forMessage(message)
            .build(in: viewContext)

        let handler = HTMLContentHandler.shared
        _ = handler.saveHTML("<html><body><img src=\"cid:CID_INLINE\"></body></html>", for: messageId)
        defer { handler.deleteHTML(for: messageId) }

        try saveViewContext()

        let fetchedMessage = try XCTUnwrap(
            viewContext.existingObject(with: message.objectID) as? Message
        )
        let htmlAnalysis = MessageBubbleHTMLAnalysisBuilder.build(
            messageID: fetchedMessage.id,
            bodyStorageURI: fetchedMessage.bodyStorageURI,
            hasHTMLSourceHint: fetchedMessage.bodyStorageURI != nil,
            isForwardedEmail: fetchedMessage.isForwardedEmail,
            isLikelyCalendarInvite: fetchedMessage.isLikelyCalendarInvite,
            bodyText: fetchedMessage.bodyText,
            cleanedSnippet: fetchedMessage.cleanedSnippet,
            subject: fetchedMessage.subject,
            attachmentSnapshots: fetchedMessage.attachmentsArray.map(\.bubbleSnapshot),
            handler: handler
        )

        let displayable = fetchedMessage.displayableAttachments(
            using: htmlAnalysis,
            hidingInlineReferencedInHTML: true
        )

        XCTAssertEqual(displayable.compactMap { $0.id }.sorted(), ["att-regular"])
    }

    func testMessage_displayableAttachments_hidesCalendarInviteFilesOnlyInPreviewMode() throws {
        let messageId = "msg-calendar-preview-\(UUID().uuidString)"
        let message = MessageBuilder()
            .withId(messageId)
            .withSubject("Invitation: Board sync @ Mon May 5, 2026 9:00am - 9:30am (EDT)")
            .withSnippet("Invitation from Google Calendar")
            .withBody(
                """
                Invitation from Google Calendar
                Board sync
                When
                Monday May 5, 2026 • 9:00am – 9:30am (Eastern Time - New York)
                Guests
                brynn@example.com
                Reply for kmthau@gmail.com
                """
            )
            .withAttachments()
            .build(in: viewContext)

        // The live analysis only reports calendar-card support for messages
        // that actually have HTML (no HTML → placeholder analysis → nothing
        // hidden); the deleted Message-internal path conjured a card from
        // bodyText alone.
        let handler = HTMLContentHandler.shared
        _ = handler.saveHTML(
            "<html><body><div>Invitation from Google Calendar</div><div>Board sync</div></body></html>",
            for: messageId
        )
        defer { handler.deleteHTML(for: messageId) }

        let _ = AttachmentBuilder()
            .withId("att-calendar")
            .withFilename("invite.ics")
            .withMimeType("text/calendar")
            .withByteSize(2_048)
            .forMessage(message)
            .build(in: viewContext)

        let _ = AttachmentBuilder()
            .withId("att-notes")
            .withFilename("notes.pdf")
            .asPDF()
            .withByteSize(45_000)
            .forMessage(message)
            .build(in: viewContext)

        try saveViewContext()

        let fetchedMessage = try XCTUnwrap(viewContext.existingObject(with: message.objectID) as? Message)
        let analysis = builtHTMLAnalysis(for: fetchedMessage)

        let previewAttachments = fetchedMessage.displayableAttachments(using: analysis, hidingInlineReferencedInHTML: true)
        XCTAssertEqual(previewAttachments.compactMap { $0.id }, ["att-notes"])

        let bubbleAttachments = fetchedMessage.displayableAttachments(using: analysis, hidingInlineReferencedInHTML: false)
        XCTAssertEqual(bubbleAttachments.compactMap { $0.id }.sorted(), ["att-calendar", "att-notes"])
    }

    func testMessage_displayableAttachments_keepsCalendarInviteFileWhenPreviewCardIsUnsupported() throws {
        let messageId = "msg-calendar-unsupported-\(UUID().uuidString)"
        let message = MessageBuilder()
            .withId(messageId)
            .withSubject("Invitation: Vendor sync @ Mon May 5, 2026 9:00am - 9:30am (EDT)")
            .withSnippet("Please review the attached invite")
            .withBody("Please review the attached invite.")
            .withAttachments()
            .build(in: viewContext)

        let _ = AttachmentBuilder()
            .withId("att-calendar")
            .withFilename("invite.ics")
            .withMimeType("text/calendar")
            .withByteSize(2_048)
            .forMessage(message)
            .build(in: viewContext)

        let _ = AttachmentBuilder()
            .withId("att-notes")
            .withFilename("notes.pdf")
            .asPDF()
            .withByteSize(45_000)
            .forMessage(message)
            .build(in: viewContext)

        let handler = HTMLContentHandler.shared
        _ = handler.saveHTML("<html><body><div>Please review the attached invite.</div></body></html>", for: messageId)
        defer { handler.deleteHTML(for: messageId) }

        try saveViewContext()

        let fetchedMessage = try XCTUnwrap(viewContext.existingObject(with: message.objectID) as? Message)
        let analysis = builtHTMLAnalysis(for: fetchedMessage)

        XCTAssertEqual(fetchedMessage.isLikelyCalendarInvite, true)
        XCTAssertEqual(analysis.supportsCalendarInvitePreviewCard, false)

        let previewAttachments = fetchedMessage.displayableAttachments(using: analysis, hidingInlineReferencedInHTML: true)
        XCTAssertEqual(previewAttachments.compactMap { $0.id }.sorted(), ["att-calendar", "att-notes"])
    }

    func testMessage_displayableAttachments_htmlLessInvite_keepsCalendarFileVisible() throws {
        // Pins live behavior for plain-text calendar invites (no persisted
        // HTML): the analysis is a placeholder with no preview-card support,
        // so nothing hides the .ics — the attachment stays reachable instead
        // of being hidden for a card that will never render. (The deleted
        // Message-internal path conjured a card from bodyText alone.)
        let message = MessageBuilder()
            .withId("msg-calendar-htmlless-\(UUID().uuidString)")
            .withSubject("Invitation: Standup @ Tue May 6, 2026 10:00am - 10:15am (EDT)")
            .withSnippet("Invitation from Google Calendar")
            .withBody(
                """
                Invitation from Google Calendar
                Standup
                When
                Tuesday May 6, 2026 • 10:00am – 10:15am (Eastern Time - New York)
                Guests
                brynn@example.com
                """
            )
            .withAttachments()
            .build(in: viewContext)

        let _ = AttachmentBuilder()
            .withId("att-calendar")
            .withFilename("invite.ics")
            .withMimeType("text/calendar")
            .withByteSize(2_048)
            .forMessage(message)
            .build(in: viewContext)

        try saveViewContext()

        let fetchedMessage = try XCTUnwrap(viewContext.existingObject(with: message.objectID) as? Message)
        let analysis = builtHTMLAnalysis(for: fetchedMessage)

        XCTAssertTrue(fetchedMessage.isLikelyCalendarInvite)
        XCTAssertFalse(analysis.supportsCalendarInvitePreviewCard, "no HTML → placeholder analysis → no card")

        let previewAttachments = fetchedMessage.displayableAttachments(using: analysis, hidingInlineReferencedInHTML: true)
        XCTAssertEqual(previewAttachments.compactMap { $0.id }, ["att-calendar"])
    }

    func testMessage_displayableAttachments_plainBubble_hidesSignatureOnlyCIDInlineImages() throws {
        let messageId = "msg-inline-signature-\(UUID().uuidString)"
        let message = MessageBuilder()
            .withId(messageId)
            .withAttachments()
            .build(in: viewContext)

        // Signature/logo CID image should be hidden even in plain bubble mode.
        let _ = AttachmentBuilder()
            .withId("att-signature-inline")
            .withFilename("image001.png")
            .withContentId("image001.png@01DC96AF.8C2488C0")
            .asImage(width: 512, height: 512) // Not caught by size/dimension signature heuristic alone
            .withByteSize(31_639)
            .forMessage(message)
            .build(in: viewContext)

        // Real inline body image should still be shown in plain bubble mode.
        let _ = AttachmentBuilder()
            .withId("att-body-inline")
            .withFilename("site-photo.png")
            .withContentId("body-inline-image")
            .asImage(width: 1200, height: 900)
            .withByteSize(350_000)
            .forMessage(message)
            .build(in: viewContext)

        // Regular non-inline attachment should always remain visible.
        let _ = AttachmentBuilder()
            .withId("att-regular-file")
            .withFilename("notes.pdf")
            .asPDF()
            .withByteSize(45_000)
            .forMessage(message)
            .build(in: viewContext)

        let handler = HTMLContentHandler.shared
        _ = handler.saveHTML(
            """
            <html><body>
            <div>Hope everyone had a good week!</div>
            <div><img src="cid:body-inline-image"></div>
            <div id="ms-outlook-mobile-signature">
                <p>Ally Varady</p>
                <p><img src="cid:image001.png@01DC96AF.8C2488C0"></p>
            </div>
            </body></html>
            """,
            for: messageId
        )

        try saveViewContext()

        let fetchedMessage = try XCTUnwrap(viewContext.existingObject(with: message.objectID) as? Message)
        let displayable = fetchedMessage.displayableAttachments(
            using: builtHTMLAnalysis(for: fetchedMessage),
            hidingInlineReferencedInHTML: false
        )

        XCTAssertEqual(displayable.compactMap { $0.id }.sorted(), ["att-body-inline", "att-regular-file"])

        handler.deleteHTML(for: messageId)
    }

    func testMessage_displayableAttachments_plainBubble_hidesOutlookWordSignatureLogoWithoutWrapper() throws {
        let messageId = "msg-inline-outlook-word-signature-\(UUID().uuidString)"
        let message = MessageBuilder()
            .withId(messageId)
            .withAttachments()
            .build(in: viewContext)

        // Outlook/Word signature logo (generic image001 filename + CID) should not show as attachment.
        let _ = AttachmentBuilder()
            .withId("att-signature-word-inline")
            .withFilename("image001.png")
            .withContentId("image001.png@01DCA5AF.35846080")
            .asImage(width: 134, height: 53)
            .withByteSize(192_520)
            .forMessage(message)
            .build(in: viewContext)

        // Real file attachment should remain visible.
        let _ = AttachmentBuilder()
            .withId("att-real-file")
            .withFilename("ABT x Casa Tua Invitation.png")
            .asImage(width: 1024, height: 1536)
            .withByteSize(3_467_325)
            .forMessage(message)
            .build(in: viewContext)

        let handler = HTMLContentHandler.shared
        _ = handler.saveHTML(
            """
            <html><body>
            <div>Hi Brynn and Kevin,</div>
            <div>I hope that you are staying warm and doing well!</div>
            <div>Warmly,</div>
            <div>Katherine</div>
            <div><strong>Katherine Merwin</strong></div>
            <div>Global Membership Manager</div>
            <div><img src="cid:image001.png@01DCA5AF.35846080" alt="logo"></div>
            </body></html>
            """,
            for: messageId
        )

        try saveViewContext()

        let fetchedMessage = try XCTUnwrap(viewContext.existingObject(with: message.objectID) as? Message)
        let displayable = fetchedMessage.displayableAttachments(
            using: builtHTMLAnalysis(for: fetchedMessage),
            hidingInlineReferencedInHTML: false
        )

        XCTAssertEqual(displayable.compactMap { $0.id }.sorted(), ["att-real-file"])

        handler.deleteHTML(for: messageId)
    }

    func testMessage_displayableAttachments_plainBubble_usesBodyStorageURIHTMLFallback() throws {
        let messageId = "msg-inline-body-storage-uri-fallback-\(UUID().uuidString)"
        let message = MessageBuilder()
            .withId(messageId)
            .withAttachments()
            .build(in: viewContext)

        let _ = AttachmentBuilder()
            .withId("att-signature-uri-inline")
            .asImage(width: 134, height: 53)
            .withFilename("image001.png")
            .withContentId("image001.png@01DCA5AF.35846080")
            .withByteSize(192_520)
            .forMessage(message)
            .build(in: viewContext)

        let _ = AttachmentBuilder()
            .withId("att-real-uri-file")
            .asImage(width: 1024, height: 1536)
            .withFilename("ABT x Casa Tua Invitation.png")
            .withByteSize(3_467_325)
            .forMessage(message)
            .build(in: viewContext)

        let html = """
        <html><body>
        <div>Hi Brynn and Kevin,</div>
        <div>I hope that you are staying warm and doing well!</div>
        <div>Warmly,</div>
        <div>Katherine</div>
        <div><strong>Katherine Merwin</strong></div>
        <div>Global Membership Manager</div>
        <div><img src="cid:image001.png@01DCA5AF.35846080" alt="logo"></div>
        </body></html>
        """

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("body-storage-fallback-\(UUID().uuidString).html")
        try html.write(to: tempURL, atomically: true, encoding: .utf8)

        let handler = HTMLContentHandler.shared
        handler.deleteHTML(for: messageId)
        message.bodyStorageURI = tempURL.absoluteString

        try saveViewContext()

        let fetchedMessage = try XCTUnwrap(viewContext.existingObject(with: message.objectID) as? Message)
        let displayable = fetchedMessage.displayableAttachments(
            using: builtHTMLAnalysis(for: fetchedMessage),
            hidingInlineReferencedInHTML: false
        )

        XCTAssertEqual(displayable.compactMap { $0.id }.sorted(), ["att-real-uri-file"])

        try? FileManager.default.removeItem(at: tempURL)
    }

    func testMessage_displayableAttachments_plainBubble_doesNotHideInlineForGenericDomainMention() throws {
        let messageId = "msg-inline-generic-domain-mention-\(UUID().uuidString)"
        let message = MessageBuilder()
            .withId(messageId)
            .withAttachments()
            .build(in: viewContext)

        let _ = AttachmentBuilder()
            .withId("att-inline-body-image")
            .withFilename("image001.png")
            .withContentId("image001.png@01DCA5AF.35846080")
            .asImage(width: 220, height: 90)
            .withByteSize(192_520)
            .forMessage(message)
            .build(in: viewContext)

        let handler = HTMLContentHandler.shared
        _ = handler.saveHTML(
            """
            <html><body>
            <div><img src="cid:image001.png@01DCA5AF.35846080" alt="hero"></div>
            <div>Warmly,</div>
            <div>Please see details at casatualife.com/events</div>
            </body></html>
            """,
            for: messageId
        )

        try saveViewContext()

        let fetchedMessage = try XCTUnwrap(viewContext.existingObject(with: message.objectID) as? Message)
        let displayable = fetchedMessage.displayableAttachments(
            using: builtHTMLAnalysis(for: fetchedMessage),
            hidingInlineReferencedInHTML: false
        )

        XCTAssertEqual(displayable.compactMap { $0.id }.sorted(), ["att-inline-body-image"])

        handler.deleteHTML(for: messageId)
    }

    func testMessage_displayableAttachments_plainBubble_deduplicatesRepeatedInlineContentIDs() throws {
        let messageId = "msg-inline-duplicate-cid-\(UUID().uuidString)"
        let message = MessageBuilder()
            .withId(messageId)
            .withAttachments()
            .build(in: viewContext)

        for suffix in 1...3 {
            let _ = AttachmentBuilder()
                .withId("att-inline-dup-\(suffix)")
                .withFilename("IMG_6161.jpeg")
                .withContentId("6AFCA8C9-D2EF-4407-BD15-8D9F042220E9")
                .asImage(width: 1200, height: 1200)
                .withByteSize(350_000)
                .forMessage(message)
                .build(in: viewContext)
        }

        let handler = HTMLContentHandler.shared
        _ = handler.saveHTML(
            """
            <html><body>
            <img src="cid:6AFCA8C9-D2EF-4407-BD15-8D9F042220E9" alt="IMG_6161.jpeg">
            <div><strong>RICK THAU</strong></div>
            <div>Carmel, CA</div>
            </body></html>
            """,
            for: messageId
        )

        try saveViewContext()

        let fetchedMessage = try XCTUnwrap(viewContext.existingObject(with: message.objectID) as? Message)
        let displayable = fetchedMessage.displayableAttachments(
            using: builtHTMLAnalysis(for: fetchedMessage),
            hidingInlineReferencedInHTML: false
        )

        XCTAssertEqual(displayable.count, 1)
        XCTAssertEqual(displayable.first?.contentId, "6AFCA8C9-D2EF-4407-BD15-8D9F042220E9")

        handler.deleteHTML(for: messageId)
    }

    func testMessage_displayableAttachments_plainBubble_deduplicatesRepeatedRegularFiles() throws {
        let message = MessageBuilder()
            .withId("msg-duplicate-regular-files-\(UUID().uuidString)")
            .withAttachments()
            .build(in: viewContext)

        for suffix in 1...2 {
            let _ = AttachmentBuilder()
                .withId("att-invoice-dup-\(suffix)")
                .withFilename("Invoice-4B07C32C-0025.pdf")
                .withMimeType("application/pdf")
                .withByteSize(91_248)
                .forMessage(message)
                .build(in: viewContext)
        }

        for suffix in 1...2 {
            let _ = AttachmentBuilder()
                .withId("att-receipt-dup-\(suffix)")
                .withFilename("Receipt-2243-8647-5708.pdf")
                .withMimeType("application/pdf")
                .withByteSize(88_032)
                .forMessage(message)
                .build(in: viewContext)
        }

        try saveViewContext()

        let fetchedMessage = try XCTUnwrap(viewContext.existingObject(with: message.objectID) as? Message)
        let displayable = fetchedMessage.displayableAttachments(
            using: builtHTMLAnalysis(for: fetchedMessage),
            hidingInlineReferencedInHTML: false
        )

        XCTAssertEqual(displayable.count, 2)
        XCTAssertEqual(displayable.map(\.filename).sorted(), [
            "Invoice-4B07C32C-0025.pdf",
            "Receipt-2243-8647-5708.pdf"
        ])
    }

    // MARK: - Local Attachment Tests

    func testAttachment_isLocalAttachment_detectsLocalIds() throws {
        // Local attachments have IDs starting with "local_" (underscore, not hyphen)
        let localAttachment = AttachmentBuilder()
            .withId("local_uuid-123")
            .build(in: viewContext)

        XCTAssertTrue(localAttachment.isLocalAttachment)

        let remoteAttachment = AttachmentBuilder()
            .withId("gmail-attachment-456")
            .build(in: viewContext)

        XCTAssertFalse(remoteAttachment.isLocalAttachment)
    }

    // MARK: - Batch Size Tests

    func testFetchAttachments_usesBatchSize() throws {
        try viewContext.performAndWait {
            // Create many attachments
            for i in 0..<100 {
                let _ = AttachmentBuilder()
                    .withId("att-\(i)")
                    .queued()
                    .build(in: viewContext)
            }

            try viewContext.save()

            // Fetch with batch size (like AttachmentDownloader does)
            let request = Attachment.fetchRequest()
            request.predicate = NSPredicate(format: "stateRaw == %@", "queued")
            request.fetchBatchSize = 10

            // Keep the fetched managed objects scoped to their context queue;
            // releasing a large batch off-queue can race Core Data's async
            // reference-queue cleanup during XCTest teardown.
            let results = try viewContext.fetch(request)
            XCTAssertEqual(results.count, 100)
        }
    }

    // MARK: - Cleanup Tests

    func testCollectingValidFilePaths_fromAttachments() throws {
        // Create attachments with file paths
        let _ = AttachmentBuilder()
            .withId("att-1")
            .downloaded()
            .withLocalURL("Attachments/file1.jpg")
            .withPreviewURL("Previews/file1.jpg")
            .build(in: viewContext)

        let _ = AttachmentBuilder()
            .withId("att-2")
            .downloaded()
            .withLocalURL("Attachments/file2.pdf")
            .build(in: viewContext)

        let _ = AttachmentBuilder()
            .withId("att-3")
            .queued() // No files yet
            .build(in: viewContext)

        try saveViewContext()

        // Collect valid file paths (like cleanupOrphanedFiles does)
        let request = Attachment.fetchRequest()
        let attachments = try viewContext.fetch(request)

        let validFiles = Set(attachments.compactMap { attachment -> [String] in
            var files: [String] = []
            if let localURL = attachment.localURL {
                files.append(localURL)
            }
            if let previewURL = attachment.previewURL {
                files.append(previewURL)
            }
            return files
        }.flatMap { $0 })

        XCTAssertEqual(validFiles.count, 3)
        XCTAssertTrue(validFiles.contains("Attachments/file1.jpg"))
        XCTAssertTrue(validFiles.contains("Previews/file1.jpg"))
        XCTAssertTrue(validFiles.contains("Attachments/file2.pdf"))
    }

    private func fetchAttachmentState(
        objectID: NSManagedObjectID
    ) async throws -> (
        state: Attachment.State,
        lastDownloadFailedAt: Date?,
        localURL: String?,
        previewURL: String?
    ) {
        try await testStack.performBackgroundTask { context in
            guard let attachment = try context.existingObject(with: objectID) as? Attachment else {
                throw NSError(domain: "AttachmentDownloaderTests", code: 1)
            }
            return (
                attachment.state,
                attachment.lastDownloadFailedAt,
                attachment.localURL,
                attachment.previewURL
            )
        }
    }

    /// Saves the suite's main-queue context directly; every test body here is
    /// already on its queue. `TestCoreDataStack.saveViewContext()` would save
    /// the stack's private-queue context instead (see the type comment).
    private func saveViewContext() throws {
        guard viewContext.hasChanges else { return }
        try viewContext.save()
    }

    /// Polls `condition` until it holds or `timeout` elapses. The coalescing
    /// tests wait here for a background read to register or unwind: a fixed
    /// number of `Task.yield()`s can run out on a loaded CI VM before the
    /// read's background-context hops finish, so the wait is bounded by wall
    /// clock. The condition is checked before the deadline on every pass, so a
    /// main-thread stall longer than the timeout cannot fail a condition that
    /// came true during the stall. Main-actor isolated because the conditions
    /// read the downloader.
    @MainActor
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

    /// `waitUntil` for a condition that awaits.
    private func waitUntilAsync(
        timeout: TimeInterval = 5.0,
        pollIntervalNanoseconds: UInt64 = 10_000_000,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @escaping () async -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for condition", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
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

private actor SuspendedMessageRequest {
    private let message: GmailMessage
    private var started = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    init(message: GmailMessage) {
        self.message = message
    }

    func perform() async -> GmailMessage {
        started = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }

        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
        return message
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func release() {
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private actor SuspendedAttachmentRequest {
    enum Outcome: Sendable {
        case success(Data)
        case failure
    }

    private let outcome: Outcome
    private var started = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var observedCancellation = false

    init(outcome: Outcome) {
        self.outcome = outcome
    }

    func perform() async throws -> Data {
        started = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }

        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
        observedCancellation = Task.isCancelled

        switch outcome {
        case .success(let data):
            return data
        case .failure:
            throw APIError.serverError(503)
        }
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func release() {
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private actor MessageScopedAttachmentRequestGate {
    enum Outcome: Sendable {
        case success(Data)
        case failure
    }

    private let outcomes: [String: Outcome]
    private var startedMessageIDs = Set<String>()
    private var startWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var releaseWaiters: [String: CheckedContinuation<Void, Never>] = [:]

    init(outcomes: [String: Outcome]) {
        self.outcomes = outcomes
    }

    func perform(messageId: String) async throws -> Data {
        startedMessageIDs.insert(messageId)
        let readyWaiters = startWaiters.filter { startedMessageIDs.count >= $0.count }
        startWaiters.removeAll { startedMessageIDs.count >= $0.count }
        readyWaiters.forEach { $0.continuation.resume() }

        await withCheckedContinuation { continuation in
            releaseWaiters[messageId] = continuation
        }

        switch outcomes[messageId] {
        case .success(let data):
            return data
        case .failure:
            throw APIError.serverError(503)
        case nil:
            throw APIError.notFound("Unconfigured message \(messageId)")
        }
    }

    func waitUntilStarted(count: Int) async {
        guard startedMessageIDs.count < count else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append((count, continuation))
        }
    }

    func release(messageId: String) {
        releaseWaiters.removeValue(forKey: messageId)?.resume()
    }
}

private final class AttachmentCleanupFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
}

private final class SynchronousCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func increment() {
        lock.lock()
        value += 1
        lock.unlock()
    }
}

/// Transfers that wait at a gate until the test opens it, counting how many are inside at once.
private actor TransferGate {
    private(set) var inside = 0
    private(set) var mostAtOnce = 0
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func pass() async {
        inside += 1
        mostAtOnce = max(mostAtOnce, inside)
        if !isOpen {
            await withCheckedContinuation { waiting.append($0) }
        }
        inside -= 1
    }

    func open() {
        isOpen = true
        let resumed = waiting
        waiting.removeAll()
        resumed.forEach { $0.resume() }
    }
}

private actor CancellationFlag {
    private(set) var isSet = false
    func set() { isSet = true }
}

private actor SetOnceFlag {
    private(set) var isSet = false
    func set() { isSet = true }
}

private actor TransferOrder {
    private(set) var messageIDs: [String] = []
    func append(_ messageID: String) { messageIDs.append(messageID) }
}

/// The downloader's free-space reads: each passes, answering nil (an unreadable volume admits a
/// download), until `hold(afterPassing:)` is armed; then that many pass and the next one waits
/// until `release()`.
private actor SpaceReadGate {
    private var passesBeforeHold: Int?
    private(set) var isHolding = false
    private var held: CheckedContinuation<Void, Never>?

    func hold(afterPassing count: Int) {
        passesBeforeHold = count
    }

    func read() async -> Int64? {
        if let remaining = passesBeforeHold {
            if remaining > 0 {
                passesBeforeHold = remaining - 1
            } else {
                passesBeforeHold = nil
                isHolding = true
                await withCheckedContinuation { held = $0 }
                isHolding = false
            }
        }
        return nil
    }

    func release() {
        held?.resume()
        held = nil
    }
}
