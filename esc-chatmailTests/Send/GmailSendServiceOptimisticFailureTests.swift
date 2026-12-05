import XCTest
import CoreData
@testable import esc_chatmail

/// Every fixture, save, reset, and assertion goes through the suite's
/// `viewContext`, a main-queue context from
/// `TestCoreDataStack.makeMainQueueViewContext()`, never
/// `coreDataStack.viewContext`, which is private-queue. `GmailSendService` is
/// `@MainActor` and fetches and saves its context directly, which is on-queue
/// only for a main-queue context. With the private-queue one, every access in
/// this suite was off-queue, and the runner crashed in CI mid
/// testColdRecovery_ambiguousMarkerStopsAttachmentSpinnerWithoutRetry, right
/// after cold recovery logged "Retaining ambiguous optimistic send".
/// Background contexts (`newBackgroundContext()`) stay private-queue and are
/// only touched inside `perform`/`performAndWait`.
///
/// HONEST SCOPE: the crash needs Core Data's own queue work to overlap a
/// main-thread access, so no test here can reproduce it on demand. With
/// `-com.apple.CoreData.ConcurrencyDebug 1` the old shape traps in every test
/// and this shape runs clean.
@MainActor
final class GmailSendServiceOptimisticFailureTests: XCTestCase {
    func testCommittedTextReply_successHopPostsNoSave() throws {
        let message = MessageBuilder().withId(UUID().uuidString).withThreadId("reply-thread").build(in: viewContext)
        try viewContext.save()
        let saves = ContextSaveCounter(context: viewContext)

        XCTAssertTrue(try sendService.reconcileRemoteCommittedSend(
            optimisticMessageID: message.id,
            result: .init(messageId: "remote-text", threadId: "reply-thread")
        ))
        sendService.markAttachmentsAsUploaded(references: [])

        XCTAssertEqual(saves.count, 0)
        XCTAssertFalse(viewContext.hasChanges)
    }

    func testCommittedReplyWithAttachment_successHopPostsOneSave() throws {
        let message = MessageBuilder().withId(UUID().uuidString).withThreadId("reply-thread").build(in: viewContext)
        let attachmentID = "local_\(UUID().uuidString)"
        let attachment = AttachmentBuilder().withId(attachmentID).withLocalURL("Attachments/test").build(in: viewContext)
        attachment.message = message
        attachment.state = .uploading
        try viewContext.save()
        let reference = LocalAttachmentReference(objectID: attachment.objectID)
        let saves = ContextSaveCounter(context: viewContext)

        XCTAssertTrue(try sendService.reconcileRemoteCommittedSend(
            optimisticMessageID: message.id,
            result: .init(messageId: "remote-file", threadId: "reply-thread")
        ))
        XCTAssertEqual(saves.count, 1)
        sendService.markAttachmentsAsUploaded(references: [reference])

        XCTAssertEqual(saves.count, 1)
        XCTAssertFalse(viewContext.hasChanges)
        XCTAssertEqual(try durableAttachmentState(messageID: message.id, attachmentID: attachmentID)?.state, .uploaded)
    }

    func testRetainedCommittedRoute_fallbackPersistsUploadedAttachmentWithOneSave() async throws {
        let fixture = try await makePreflightReplyFixture(attachmentID: "local_retained_committed")
        let result = GmailSendService.SendResult(messageId: "remote-retained", threadId: "plans-thread")
        _ = MessageBuilder().withId(result.messageId).build(in: viewContext)
        let record = try XCTUnwrap(optimisticMutationRecord(in: viewContext, id: fixture.optimisticMessageID))
        XCTAssertFalse(record.newlyInsertedConversation)
        // Model an existing route whose anchor can no longer be resolved.
        record.conversationURI = nil
        record.conversationId = nil
        try saveViewContext()
        try sendService.recordRemoteCommittedSend(optimisticMessageID: fixture.optimisticMessageID, result: result)
        XCTAssertEqual(fixture.attachment.state, .uploading)
        XCTAssertFalse(viewContext.hasChanges)
        let saves = ContextSaveCounter(context: viewContext)

        XCTAssertFalse(try sendService.reconcileRemoteCommittedSend(optimisticMessageID: fixture.optimisticMessageID, result: result))
        XCTAssertEqual(saves.count, 0)
        XCTAssertEqual(fixture.attachment.state, .uploading)
        sendService.markAttachmentsAsUploaded(references: [fixture.reference])
        XCTAssertEqual(saves.count, 1)
        viewContext.refresh(fixture.attachment, mergeChanges: false)
        XCTAssertEqual(fixture.attachment.state, .uploaded)
        XCTAssertEqual(try durableAttachmentState(messageID: fixture.optimisticMessageID, attachmentID: "local_retained_committed")?.state, .uploaded)
        XCTAssertNotNil(try optimisticMutationRecord(in: viewContext, id: fixture.optimisticMessageID))

        sendService.markAttachmentsAsUploaded(references: [fixture.reference])
        XCTAssertEqual(saves.count, 1)
    }

    func testReconcileRemoteCommittedSend_unchangedThreadAndUpload_postsNoSave() throws {
        let message = MessageBuilder().withId(UUID().uuidString).withThreadId("same-thread").build(in: viewContext)
        let attachment = AttachmentBuilder().withId("local_\(UUID().uuidString)").withLocalURL("Attachments/test").build(in: viewContext)
        attachment.message = message
        attachment.state = .uploaded
        try viewContext.save()
        let saves = ContextSaveCounter(context: viewContext)
        XCTAssertTrue(try sendService.reconcileRemoteCommittedSend(optimisticMessageID: message.id, result: .init(messageId: "remote-id", threadId: "same-thread")))
        XCTAssertEqual(saves.count, 0)
        XCTAssertFalse(viewContext.hasChanges)
    }

    func testReconcileRemoteCommittedSend_changedThreadAndUpload_savesBoth() throws {
        let message = MessageBuilder().withId(UUID().uuidString).withThreadId("old-thread").build(in: viewContext)
        let attachment = AttachmentBuilder().withId("local_\(UUID().uuidString)").withLocalURL("Attachments/test").build(in: viewContext)
        attachment.message = message
        attachment.state = .uploading
        try viewContext.save()
        let saves = ContextSaveCounter(context: viewContext)
        XCTAssertTrue(try sendService.reconcileRemoteCommittedSend(optimisticMessageID: message.id, result: .init(messageId: "remote-id", threadId: "new-thread")))
        XCTAssertEqual(saves.count, 1)
        viewContext.refresh(message, mergeChanges: false)
        viewContext.refresh(attachment, mergeChanges: false)
        XCTAssertEqual(message.gmThreadId, "new-thread")
        XCTAssertEqual(attachment.state, .uploaded)
    }
    private var coreDataStack: TestCoreDataStack!
    private var viewContext: NSManagedObjectContext!
    private var sendService: GmailSendService!
    /// The route each of `sendService`'s optimistic sends took, as the app's policy chose it.
    private var writeRoutes: OptimisticWriteRouteRecorder!

    override func setUp() {
        super.setUp()
        coreDataStack = TestCoreDataStack()
        viewContext = coreDataStack.makeMainQueueViewContext()
        let writeRoutes = OptimisticWriteRouteRecorder()
        self.writeRoutes = writeRoutes
        sendService = GmailSendService(viewContext: viewContext, optimisticWriteRoute: { writeRoutes.route(for: $0) })
    }

    override func tearDown() {
        writeRoutes = nil
        sendService = nil
        viewContext = nil
        coreDataStack = nil
        super.tearDown()
    }

    func testHandleFailedOptimisticMessage_withoutLocalAttachments_deletesOptimisticMessage() throws {
        let context: NSManagedObjectContext = viewContext
        let conversation = ConversationBuilder()
            .visible()
            .recentlyActive()
            .build(in: context)

        let messageID = "optimistic-no-attachments"
        let message = MessageBuilder()
            .withId(messageID)
            .fromMe()
            .inConversation(conversation)
            .build(in: context)

        try saveViewContext()
        XCTAssertNotNil(sendService.fetchMessageSync(byID: messageID))

        sendService.handleFailedOptimisticMessage(message)

        XCTAssertNil(sendService.fetchMessageSync(byID: messageID))
    }

    func testHandleFailedOptimisticMessage_withoutLocalAttachments_deletesNewEmptyOptimisticConversation() async throws {
        let context: NSManagedObjectContext = viewContext
        let recipient = "new-thread@example.com"
        let participantHash = calculateParticipantHash(from: [normalizedEmail(recipient)])

        let handle = try await sendService.createOptimisticMessage(
            to: [recipient],
            body: "This send will fail",
            optimisticConversation: .participantHash(participantHash)
        )

        let message = try XCTUnwrap(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        let conversation = try XCTUnwrap(message.conversation)
        XCTAssertFalse(conversation.isInserted)
        XCTAssertEqual(try conversationCount(in: context), 1)

        sendService.handleFailedOptimisticMessage(message)

        XCTAssertNil(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        XCTAssertEqual(try conversationCount(in: context), 0)
    }

    func testHandleFailedOptimisticMessage_afterOptimisticUnarchive_restoresArchivedConversationState() async throws {
        let context: NSManagedObjectContext = viewContext
        let recipient = "archived-thread@example.com"
        let participantHash = calculateParticipantHash(from: [normalizedEmail(recipient)])
        let archivedAt = Date(timeIntervalSince1970: 100)
        let previousMessageDate = Date(timeIntervalSince1970: 50)

        let archivedConversation = ConversationBuilder()
            .withParticipantHash(participantHash)
            .withDisplayName("Archived Thread")
            .withSnippet("Previous received message")
            .withLastMessageDate(previousMessageDate)
            .hasInboxMessages(false)
            .archivedOn(archivedAt)
            .setHidden()
            .build(in: context)

        let nonInboxLabel = LabelBuilder()
            .withId("CATEGORY_PERSONAL")
            .withName("Personal")
            .build(in: context)
        let previousMessage = MessageBuilder()
            .withId("previous-received-message")
            .withDate(previousMessageDate)
            .withSnippet("Previous received message")
            .inConversation(archivedConversation)
            .build(in: context)
        previousMessage.addToLabels(nonInboxLabel)

        try saveViewContext()

        let handle = try await sendService.createOptimisticMessage(
            to: [recipient],
            body: "Failed reply",
            optimisticConversation: .participantHash(participantHash)
        )
        let optimisticMessage = try XCTUnwrap(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        XCTAssertNil(archivedConversation.archivedAt)
        XCTAssertFalse(archivedConversation.hidden)

        sendService.handleFailedOptimisticMessage(optimisticMessage)

        XCTAssertNil(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        XCTAssertEqual(archivedConversation.archivedAt, archivedAt)
        XCTAssertTrue(archivedConversation.hidden)
        XCTAssertEqual(archivedConversation.displayName, "Archived Thread")
        XCTAssertFalse(archivedConversation.hasInbox)
        XCTAssertEqual(archivedConversation.lastMessageDate, previousMessageDate)
        XCTAssertEqual(archivedConversation.snippet, "Previous received message")
    }

    func testHandleFailedOptimisticMessage_keepsNewerRemainingMessageRollupAndVisibility() async throws {
        let context: NSManagedObjectContext = viewContext
        let recipient = "newer-message-thread@example.com"
        let participantHash = calculateParticipantHash(from: [normalizedEmail(recipient)])
        let archivedAt = Date(timeIntervalSince1970: 300)
        let previousMessageDate = Date(timeIntervalSince1970: 250)

        let archivedConversation = ConversationBuilder()
            .withParticipantHash(participantHash)
            .withDisplayName("Thread With Newer Message")
            .withSnippet("Older received message")
            .withLastMessageDate(previousMessageDate)
            .hasInboxMessages(false)
            .archivedOn(archivedAt)
            .setHidden()
            .build(in: context)

        _ = MessageBuilder()
            .withId("older-received-message")
            .withDate(previousMessageDate)
            .withSnippet("Older received message")
            .inConversation(archivedConversation)
            .build(in: context)

        try saveViewContext()

        let handle = try await sendService.createOptimisticMessage(
            to: [recipient],
            body: "Failed earlier reply",
            optimisticConversation: .participantHash(participantHash)
        )
        let optimisticMessage = try XCTUnwrap(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        let newerDate = optimisticMessage.internalDate.addingTimeInterval(10)
        let newerMessage = MessageBuilder()
            .withId("newer-remaining-message")
            .fromMe()
            .withDate(newerDate)
            .withSnippet("Newer reply remains")
            .inConversation(archivedConversation)
            .build(in: context)

        sendService.handleFailedOptimisticMessage(optimisticMessage)

        XCTAssertNil(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        XCTAssertNotNil(sendService.fetchMessageSync(byID: "newer-remaining-message"))
        XCTAssertNil(archivedConversation.archivedAt)
        XCTAssertFalse(archivedConversation.hidden)
        XCTAssertEqual(archivedConversation.lastMessageDate, newerDate)
        XCTAssertEqual(archivedConversation.snippet, newerMessage.conversationPreviewText)
    }

    func testHandleFailedOptimisticMessage_afterPersistedOptimisticUnarchive_restoresDurableConversationSnapshot() async throws {
        let context: NSManagedObjectContext = viewContext
        let recipient = "persisted-archived-thread@example.com"
        let participantHash = calculateParticipantHash(from: [normalizedEmail(recipient)])
        let archivedAt = Date(timeIntervalSince1970: 200)
        let previousMessageDate = Date(timeIntervalSince1970: 150)

        let archivedConversation = ConversationBuilder()
            .withParticipantHash(participantHash)
            .withDisplayName("Persisted Archived Thread")
            .withSnippet("Persisted previous message")
            .withLastMessageDate(previousMessageDate)
            .hasInboxMessages(false)
            .archivedOn(archivedAt)
            .setHidden()
            .build(in: context)

        let nonInboxLabel = LabelBuilder()
            .withId("CATEGORY_UPDATES")
            .withName("Updates")
            .build(in: context)
        let previousMessage = MessageBuilder()
            .withId("persisted-previous-received-message")
            .withDate(previousMessageDate)
            .withSnippet("Persisted previous message")
            .inConversation(archivedConversation)
            .build(in: context)
        previousMessage.addToLabels(nonInboxLabel)

        try saveViewContext()

        let handle = try await sendService.createOptimisticMessage(
            to: [recipient],
            body: "Persisted failed reply",
            optimisticConversation: .participantHash(participantHash)
        )
        try saveViewContext()
        viewContext.reset()

        let optimisticMessage = try XCTUnwrap(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        let persistedConversation = try XCTUnwrap(optimisticMessage.conversation)
        XCTAssertNil(persistedConversation.archivedAt)
        XCTAssertFalse(persistedConversation.hidden)
        XCTAssertEqual(try optimisticMutationRecordCount(in: context), 1)

        sendService.handleFailedOptimisticMessage(optimisticMessage)

        XCTAssertNil(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        XCTAssertEqual(persistedConversation.archivedAt, archivedAt)
        XCTAssertTrue(persistedConversation.hidden)
        XCTAssertEqual(persistedConversation.displayName, "Persisted Archived Thread")
        XCTAssertFalse(persistedConversation.hasInbox)
        XCTAssertEqual(persistedConversation.lastMessageDate, previousMessageDate)
        XCTAssertEqual(persistedConversation.snippet, "Persisted previous message")
        XCTAssertEqual(try optimisticMutationRecordCount(in: context), 0)
    }

    func testUpdateOptimisticMessage_retainsCommittedRouteUntilExactSync() async throws {
        let context: NSManagedObjectContext = viewContext
        let recipient = "success-clear@example.com"

        let handle = try await sendService.createOptimisticMessage(
            to: [recipient],
            body: "Send will succeed",
            optimisticConversation: .participantHash(
                calculateParticipantHash(from: [normalizedEmail(recipient)])
            )
        )
        let optimisticMessage = try XCTUnwrap(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        XCTAssertEqual(try optimisticMutationRecordCount(in: context), 1)

        sendService.updateOptimisticMessage(
            optimisticMessage,
            with: GmailSendService.SendResult(messageId: "gmail-success-id", threadId: "gmail-thread-id")
        )

        XCTAssertEqual(try optimisticMutationRecordCount(in: context), 1)
        let retained = try XCTUnwrap(
            sendService.fetchMessageSync(byID: handle.optimisticMessageID)
        )
        XCTAssertEqual(retained.gmThreadId, "gmail-thread-id")
        XCTAssertNil(sendService.fetchMessageSync(byID: "gmail-success-id"))
        let committed = try XCTUnwrap(
            sendService.remoteCommittedSendResult(
                optimisticMessageID: handle.optimisticMessageID
            )
        )
        XCTAssertEqual(committed.messageId, "gmail-success-id")
        XCTAssertEqual(committed.threadId, "gmail-thread-id")
    }

    func testRemoteCommittedSendResultReadsFreshStoreState() async throws {
        let context: NSManagedObjectContext = viewContext
        context.automaticallyMergesChangesFromParent = false

        let recipient = "fresh-remote-commit@example.com"
        let remoteResult = GmailSendService.SendResult(
            messageId: "gmail-fresh-remote-commit-id",
            threadId: "gmail-fresh-remote-thread-id"
        )

        let handle = try await sendService.createOptimisticMessage(
            to: [recipient],
            body: "Remote committed before retry",
            optimisticConversation: .participantHash(
                calculateParticipantHash(from: [normalizedEmail(recipient)])
            )
        )
        let staleRecord = try XCTUnwrap(
            optimisticMutationRecord(in: context, id: handle.optimisticMessageID)
        )
        XCTAssertNil(staleRecord.remoteCommittedMessageId)

        try sendService.recordRemoteCommittedSend(
            optimisticMessageID: handle.optimisticMessageID,
            result: remoteResult
        )

        XCTAssertNil(staleRecord.remoteCommittedMessageId)
        let committedResult = try XCTUnwrap(
            sendService.remoteCommittedSendResult(optimisticMessageID: handle.optimisticMessageID)
        )
        XCTAssertEqual(committedResult.messageId, remoteResult.messageId)
        XCTAssertEqual(committedResult.threadId, remoteResult.threadId)
    }

    func testRemoteCommitRefreshesRegisteredAdmissionMarkerWithoutPendingOverwrite() async throws {
        let context: NSManagedObjectContext = viewContext
        context.automaticallyMergesChangesFromParent = false
        let remoteResult = GmailSendService.SendResult(
            messageId: "gmail-after-admission-id",
            threadId: "gmail-after-admission-thread"
        )
        let recipient = "commit-after-admission@example.com"
        let handle = try await sendService.createOptimisticMessage(
            to: [recipient],
            body: "Keep the real commit durable",
            optimisticConversation: .participantHash(
                calculateParticipantHash(from: [normalizedEmail(recipient)])
            )
        )

        try sendService.recordRemoteSendAdmission(
            optimisticMessageID: handle.optimisticMessageID
        )
        let registeredRecord = try XCTUnwrap(
            optimisticMutationRecord(in: context, id: handle.optimisticMessageID)
        )
        XCTAssertEqual(
            registeredRecord.remoteCommittedMessageId,
            OutboundSendRemoteState.inFlightMessageID
        )
        XCTAssertFalse(context.hasChanges)

        try sendService.recordRemoteCommittedSend(
            optimisticMessageID: handle.optimisticMessageID,
            result: remoteResult
        )

        XCTAssertEqual(registeredRecord.remoteCommittedMessageId, remoteResult.messageId)
        XCTAssertEqual(registeredRecord.remoteCommittedThreadId, remoteResult.threadId)
        XCTAssertFalse(context.hasChanges)
        try saveViewContext()
        viewContext.reset()

        let durableRecord = try XCTUnwrap(
            optimisticMutationRecord(in: context, id: handle.optimisticMessageID)
        )
        XCTAssertEqual(durableRecord.remoteCommittedMessageId, remoteResult.messageId)
        XCTAssertEqual(durableRecord.remoteCommittedThreadId, remoteResult.threadId)
    }

    func testReconcileAbandonedOptimisticSendMutations_remoteCommittedRecordWaitsForExactSync() async throws {
        let context: NSManagedObjectContext = viewContext
        let recipient = "remote-committed@example.com"
        let remoteResult = GmailSendService.SendResult(
            messageId: "gmail-remote-committed-id",
            threadId: "gmail-remote-thread-id"
        )

        let handle = try await sendService.createOptimisticMessage(
            to: [recipient],
            body: "Remote send already committed",
            optimisticConversation: .participantHash(
                calculateParticipantHash(from: [normalizedEmail(recipient)])
            )
        )
        XCTAssertNotNil(sendService.fetchMessageSync(byID: handle.optimisticMessageID))

        try sendService.recordRemoteCommittedSend(
            optimisticMessageID: handle.optimisticMessageID,
            result: remoteResult
        )

        sendService.reconcileAbandonedOptimisticSendMutations()

        let retained = try XCTUnwrap(
            sendService.fetchMessageSync(byID: handle.optimisticMessageID)
        )
        XCTAssertEqual(retained.gmThreadId, remoteResult.threadId)
        XCTAssertEqual(OutboundSendDeliveryState.resolve(for: retained), .none)
        XCTAssertNil(sendService.fetchMessageSync(byID: remoteResult.messageId))
        XCTAssertEqual(try optimisticMutationRecordCount(in: context), 1)
        XCTAssertEqual(try conversationCount(in: context), 1)
    }

    func testProductionServerAmbiguity_coldRecoveryRetainsOptimisticSendWithoutRetry() async throws {
        StubURLProtocol.reset()
        defer { StubURLProtocol.reset() }
        StubURLProtocol.script = [.status(500)]

        let authSession = AuthSession()
        authSession.userEmail = "sender@example.com"
        let productionAPIClient = GmailAPIClient(
            tokenManager: MockTokenManager(),
            retryStrategy: NetworkRetryStrategy(
                maxRetries: 3,
                initialDelay: 0.01,
                maxDelay: 0.02
            ),
            session: StubURLProtocol.makeSession()
        )
        let writeRoutes = self.writeRoutes!
        let productionSendService = GmailSendService(
            viewContext: viewContext,
            apiClient: productionAPIClient,
            authSession: authSession,
            optimisticWriteRoute: { writeRoutes.route(for: $0) }
        )
        let recipient = "ambiguous-cancellation@example.com"
        let handle = try await productionSendService.createOptimisticMessage(
            to: [recipient],
            body: "This send may already have reached Gmail",
            optimisticConversation: .participantHash(
                calculateParticipantHash(from: [normalizedEmail(recipient)])
            )
        )
        try saveViewContext()

        let sendTask = ComposeSendOrchestrator(
            sendService: productionSendService,
            syncPerformer: NoOpIncrementalSyncPerformer()
        ).executeInBackground(
            input: .init(
                recipientEmails: [recipient],
                body: "This send may already have reached Gmail",
                htmlBody: nil,
                subject: "Ambiguous",
                attachmentInfos: [],
                inlineAttachmentInfos: [],
                replyMetadata: nil
            ),
            attachmentReferences: [],
            optimisticMessageID: handle.optimisticMessageID
        )
        await sendTask.task.value

        XCTAssertEqual(StubURLProtocol.requestCount, 1)
        XCTAssertNotNil(productionSendService.fetchMessageSync(byID: handle.optimisticMessageID))

        viewContext.reset()
        let coldStartAPIClient = MockGmailAPIClient()
        let coldStartSendService = GmailSendService(
            viewContext: viewContext,
            apiClient: coldStartAPIClient
        )
        let durableRecord = try XCTUnwrap(
            optimisticMutationRecord(
                in: viewContext,
                id: handle.optimisticMessageID
            )
        )
        XCTAssertNotNil(durableRecord.remoteCommittedMessageId)
        XCTAssertNil(durableRecord.remoteCommittedThreadId)

        coldStartSendService.reconcileAbandonedOptimisticSendMutations()

        XCTAssertNotNil(
            coldStartSendService.fetchMessageSync(byID: handle.optimisticMessageID),
            "Cold recovery must retain an ambiguous optimistic send rather than classify it as failed"
        )
        XCTAssertEqual(try optimisticMutationRecordCount(in: viewContext), 1)
        XCTAssertEqual(coldStartAPIClient.sendMessageCallCount, 0)
        // The graph this ran on is the off-main writer's (`OptimisticSendWriteRoutePolicy`).
        XCTAssertEqual(writeRoutes.routes, [.offMainWriter])
    }

    // Revert-check: fails if `ConnectionErrorDetector.isPreTransmissionError` stops
    // listing `NSURLErrorNotConnectedToInternet`, or if `GmailSendService.sendMessage`
    // maps the raw offline URLError onto `SendError.ambiguousDelivery` — either way
    // the orchestrator records "Delivery unknown" (recordAmbiguousRemoteSend) and the
    // bubble loses Edit and resend.
    // HONEST SCOPE: StubURLProtocol cannot reproduce URLSession waiting for
    // connectivity, so this cannot fail if `GmailAPIClient.sendSession` waited
    // again; `GmailAPIClientRetransmissionTests` pins that configuration and the
    // send-session routing.
    func testProductionOfflineSend_notConnectedToInternet_retainsMessageAsNotSent() async throws {
        StubURLProtocol.reset()
        defer { StubURLProtocol.reset() }
        StubURLProtocol.script = [.error(URLError(.notConnectedToInternet))]

        let authSession = AuthSession()
        authSession.userEmail = "sender@example.com"
        // The production retry strategy's backoff runs on a fake clock, so
        // the bounded pre-transmission retries cost no wall time.
        let retryClock = FakeSyncClock()
        let productionAPIClient = GmailAPIClient(
            tokenManager: MockTokenManager(),
            session: StubURLProtocol.makeSession(),
            retryClock: retryClock
        )
        let productionSendService = GmailSendService(
            viewContext: viewContext,
            apiClient: productionAPIClient,
            authSession: authSession
        )
        let recipient = "offline-send@example.com"
        let handle = try await productionSendService.createOptimisticMessage(
            to: [recipient],
            body: "Written in airplane mode",
            optimisticConversation: .participantHash(
                calculateParticipantHash(from: [normalizedEmail(recipient)])
            )
        )
        try saveViewContext()

        var failureIDs: [String] = []
        var ambiguousIDs: [String] = []
        let sendTask = ComposeSendOrchestrator(
            sendService: productionSendService,
            syncPerformer: NoOpIncrementalSyncPerformer()
        ).executeInBackground(
            input: .init(
                recipientEmails: [recipient],
                body: "Written in airplane mode",
                htmlBody: nil,
                subject: "Offline",
                attachmentInfos: [],
                inlineAttachmentInfos: [],
                replyMetadata: nil
            ),
            attachmentReferences: [],
            optimisticMessageID: handle.optimisticMessageID,
            reconciliationHooks: .init(
                onSuccess: nil,
                onFailure: { failure in failureIDs.append(failure.optimisticMessageID) },
                onAmbiguous: { ambiguous in ambiguousIDs.append(ambiguous.optimisticMessageID) }
            )
        )
        // The barrier was crossed, so the composer handed off its content: the
        // failure must surface on the retained bubble, not as a restored draft.
        try await sendTask.waitForTransmissionAdmission()
        await sendTask.task.value

        XCTAssertEqual(
            StubURLProtocol.requestCount,
            NetworkConfig.maxRetries,
            "A never-transmitted send keeps its bounded pre-transmission retries"
        )
        XCTAssertEqual(retryClock.sleeps.count, NetworkConfig.maxRetries - 1)
        XCTAssertEqual(failureIDs, [handle.optimisticMessageID])
        XCTAssertTrue(ambiguousIDs.isEmpty, "Nothing left the device; delivery is not unknown")
        let retained = try XCTUnwrap(
            productionSendService.fetchMessageSync(byID: handle.optimisticMessageID)
        )
        XCTAssertEqual(retained.bodyText, "Written in airplane mode")
        XCTAssertEqual(OutboundSendDeliveryState.resolve(for: retained), .notSent)
        XCTAssertEqual(
            try optimisticMutationRecord(
                in: viewContext,
                id: handle.optimisticMessageID
            )?.remoteCommittedMessageId,
            OutboundSendRemoteState.notSentMessageID
        )
    }

    func testInFlightSend_coldRecoveryConvertsDurableAdmissionToDeliveryUnknown() async throws {
        let recipient = "in-flight-crash-window@example.com"
        let handle = try await sendService.createOptimisticMessage(
            to: [recipient],
            body: "The response has not arrived yet",
            optimisticConversation: .participantHash(
                calculateParticipantHash(from: [normalizedEmail(recipient)])
            )
        )
        let gate = InFlightSendGate()
        let gatedSendService = InFlightComposeSendService(
            base: sendService,
            gate: gate
        )
        let sendTask = ComposeSendOrchestrator(
            sendService: gatedSendService,
            syncPerformer: NoOpIncrementalSyncPerformer()
        ).executeInBackground(
            input: .init(
                recipientEmails: [recipient],
                body: "The response has not arrived yet",
                htmlBody: nil,
                subject: "In flight",
                attachmentInfos: [],
                inlineAttachmentInfos: [],
                replyMetadata: nil
            ),
            attachmentReferences: [],
            optimisticMessageID: handle.optimisticMessageID
        )
        await gate.waitUntilStarted()
        try await sendTask.waitForTransmissionAdmission()

        // Simulate a fresh recovery session while messages.send is suspended
        // with no success or error response. The pre-send barrier must already
        // be durable, so recovery cannot classify this as definite failure.
        viewContext.reset()
        let coldStartSendService = GmailSendService(
            viewContext: viewContext,
            apiClient: MockGmailAPIClient()
        )
        let durableRecord = try XCTUnwrap(
            optimisticMutationRecord(
                in: viewContext,
                id: handle.optimisticMessageID
            )
        )
        XCTAssertEqual(
            durableRecord.remoteCommittedMessageId,
            OutboundSendRemoteState.inFlightMessageID
        )
        XCTAssertNil(durableRecord.remoteCommittedThreadId)

        coldStartSendService.reconcileAbandonedOptimisticSendMutations()

        XCTAssertNotNil(
            coldStartSendService.fetchMessageSync(byID: handle.optimisticMessageID)
        )
        XCTAssertEqual(
            try optimisticMutationRecord(
                in: viewContext,
                id: handle.optimisticMessageID
            )?.remoteCommittedMessageId,
            OutboundSendRemoteState.ambiguousMessageID
        )
        XCTAssertEqual(try optimisticMutationRecordCount(in: viewContext), 1)
        XCTAssertEqual(gatedSendService.sendCallCount, 1)

        await gate.release()
        await sendTask.task.value

        XCTAssertEqual(try optimisticMutationRecordCount(in: viewContext), 1)
        let committedOptimistic = try XCTUnwrap(
            coldStartSendService.fetchMessageSync(byID: handle.optimisticMessageID)
        )
        XCTAssertEqual(committedOptimistic.gmThreadId, "gated-thread-id")
        XCTAssertNil(coldStartSendService.fetchMessageSync(byID: "gated-sent-id"))
        XCTAssertEqual(
            try optimisticMutationRecord(
                in: viewContext,
                id: handle.optimisticMessageID
            )?.remoteCommittedMessageId,
            "gated-sent-id"
        )
    }

    func testCoordinatorReturn_hasDurableMessageAndSendingMarkerBeforeAPIResponse() async throws {
        let recipient = "admitted-before-response@example.com"
        let gate = InFlightSendGate()
        let apiClient = MockGmailAPIClient()
        apiClient.sendMessageOperation = { _, _ in
            await gate.waitUntilReleased()
            return SendMessageResponse(
                id: "admitted-sent-id",
                threadId: "admitted-thread-id"
            )
        }
        let authSession = AuthSession()
        authSession.userEmail = "me@example.com"
        let productionSendService = GmailSendService(
            viewContext: viewContext,
            apiClient: apiClient,
            authSession: authSession
        )
        let outboundTaskRegistry = OutboundTaskRegistry(admissionOpen: true)
        let coordinator = OutboundMessageCoordinator(
            sendService: productionSendService,
            syncPerformer: NoOpIncrementalSyncPerformer(),
            messageFormatBuilder: MessageFormatBuilder(authSession: authSession),
            outboundReplyContextBuilder: OutboundReplyContextBuilder(
                viewContext: viewContext,
                replyMetadataBuilder: ReplyMetadataBuilder(authSession: authSession),
                replyHTMLContentLoader: HTMLContentLoader(
                    contentHandler: HTMLContentHandler(),
                    sanitizer: .shared
                )
            ),
            mutationTracker: OutboundSendMutationTracker(),
            outboundTaskRegistry: outboundTaskRegistry
        )
        let successExpectation = expectation(description: "background send completes")

        let sendResult = try await coordinator.send(
            .compose(
                .init(
                    recipientEmails: [recipient],
                    subject: "Admitted",
                    body: "Durable before composer success",
                    attachments: []
                )
            ),
            reconciliationHooks: .init(
                onSuccess: { _ in successExpectation.fulfill() },
                onFailure: nil
            )
        )
        let submission = try XCTUnwrap(sendResult)
        await gate.waitUntilStarted()

        let durableRecord = try XCTUnwrap(
            durableMutationState(id: submission.optimisticMessageID)
        )
        XCTAssertEqual(
            durableRecord.remoteCommittedMessageId,
            OutboundSendRemoteState.inFlightMessageID
        )
        XCTAssertNil(durableRecord.remoteCommittedThreadId)
        XCTAssertNotNil(try durableMessageState(id: submission.optimisticMessageID))
        XCTAssertEqual(apiClient.sendMessageCallCount, 1)

        let inFlightMessage = try XCTUnwrap(
            productionSendService.fetchMessageSync(byID: submission.optimisticMessageID)
        )
        let deliveryState = OutboundSendDeliveryState.resolve(for: inFlightMessage)
        XCTAssertEqual(deliveryState, .sending)
        XCTAssertEqual(
            MessageSendStatusPresentation.resolve(
                deliveryState: deliveryState,
                isSendingLocalAttachments: false,
                hasFailedLocalAttachmentUploads: false
            ),
            .sending
        )

        await gate.release()
        await fulfillment(of: [successExpectation], timeout: 1.0)
        outboundTaskRegistry.closeAdmission()
        await outboundTaskRegistry.cancelAndAwaitAll()
    }

    func testRemoteReconciliationPreservesNewerSavedDraftInSupersededConversation() async throws {
        let recipient = "draft-after-send@example.com"
        let handle = try await sendService.createOptimisticMessage(
            to: [recipient],
            body: "First send",
            optimisticConversation: .participantHash(
                calculateParticipantHash(from: [normalizedEmail(recipient)])
            )
        )
        let message = try XCTUnwrap(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        let conversationID = try XCTUnwrap(message.conversation?.id)
        let attachment = AttachmentBuilder().withId("newer-saved-draft").build(in: viewContext)
        let store = ChatReplyDraftStore(context: viewContext)
        try store.save(
            StoredChatReplyDraft(text: "Next reply", targetURI: nil, recoveredEnvelope: nil),
            attachments: [attachment],
            conversationID: conversationID
        )
        let remoteConversation = ConversationBuilder().visible().recentlyActive().build(in: viewContext)
        let remoteMessage = MessageBuilder()
            .withId("draft-after-send-remote")
            .inConversation(remoteConversation)
            .build(in: viewContext)
        try saveViewContext()
        let result = GmailSendService.SendResult(messageId: remoteMessage.id, threadId: "remote-thread")

        XCTAssertTrue(try sendService.reconcileRemoteCommittedSend(
            optimisticMessageID: handle.optimisticMessageID,
            result: result
        ))
        viewContext.reset()

        XCTAssertNil(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        XCTAssertNotNil(sendService.fetchMessageSync(byID: result.messageId))
        XCTAssertEqual(try optimisticMutationRecordCount(in: viewContext), 0)
        let request = Conversation.fetchRequest()
        request.predicate = NSPredicate(format: "id == %@", conversationID as CVarArg)
        let savedConversation = try XCTUnwrap(viewContext.fetch(request).first)
        XCTAssertTrue(savedConversation.messages?.isEmpty ?? true)
        XCTAssertFalse(savedConversation.hidden)
        XCTAssertNil(savedConversation.archivedAt)
        XCTAssertNotNil(savedConversation.lastMessageDate)
        let (draft, attachments) = try XCTUnwrap(store.load(conversationID: conversationID))
        XCTAssertEqual(draft.text, "Next reply")
        XCTAssertEqual(attachments.map(\.id), ["newer-saved-draft"])
        XCTAssertNil(attachments.first?.message)
    }

    func testSyncEchoConsumesMutationBeforeAPIResponse_successIsIdempotent() async throws {
        let recipient = "sync-first-race@example.com"
        let remoteMessageID = "gmail-sync-first-id"
        let remoteThreadID = "gmail-sync-first-thread"
        let gate = InFlightSendGate()
        let apiClient = MockGmailAPIClient()
        apiClient.sendMessageOperation = { _, _ in
            await gate.waitUntilReleased()
            return SendMessageResponse(id: remoteMessageID, threadId: remoteThreadID)
        }
        let authSession = AuthSession()
        authSession.userEmail = "me@example.com"
        let writeRoutes = self.writeRoutes!
        let productionSendService = GmailSendService(
            viewContext: viewContext,
            apiClient: apiClient,
            authSession: authSession,
            optimisticWriteRoute: { writeRoutes.route(for: $0) }
        )
        let handle = try await productionSendService.createOptimisticMessage(
            to: [recipient],
            body: "Sync wins before the API response",
            optimisticConversation: .participantHash(
                calculateParticipantHash(from: [normalizedEmail(recipient)])
            )
        )
        let sendOperation = ComposeSendOrchestrator(
            sendService: productionSendService,
            syncPerformer: NoOpIncrementalSyncPerformer()
        ).executeInBackground(
            input: .init(
                recipientEmails: [recipient],
                body: "Sync wins before the API response",
                htmlBody: nil,
                subject: "Race",
                attachmentInfos: [],
                inlineAttachmentInfos: [],
                replyMetadata: nil
            ),
            attachmentReferences: [],
            optimisticMessageID: handle.optimisticMessageID
        )

        await gate.waitUntilStarted()
        try await sendOperation.waitForTransmissionAdmission()

        let processedSentMessage = makeHeaderlessSentMessage(
            id: remoteMessageID,
            threadId: remoteThreadID,
            messageId: MimeBuilder.messageId(
                forOptimisticMessageID: handle.optimisticMessageID
            )
        )
        let syncContext = coreDataStack.newBackgroundContext()
        let isolatedCoreDataStack = CoreDataStack(
            persistentContainerForTesting: coreDataStack.persistentContainer
        )
        let persister = MessagePersister(
            coreDataStack: isolatedCoreDataStack,
            messageProcessor: StubRemoteSentMessageProcessor(
                processedMessage: processedSentMessage
            )
        )
        try await persister.saveMessage(
            GmailMessage(
                id: remoteMessageID,
                threadId: remoteThreadID,
                labelIds: ["SENT"],
                snippet: processedSentMessage.snippet,
                historyId: nil,
                internalDate: nil,
                payload: nil,
                sizeEstimate: nil
            ),
            myAliases: ["me@example.com"],
            in: syncContext
        )
        try await syncContext.perform {
            try syncContext.save()
        }
        viewContext.refreshAllObjects()

        XCTAssertEqual(try durableMutationRecordCount(), 0)
        XCTAssertNil(try durableMessageState(id: handle.optimisticMessageID))
        XCTAssertNotNil(try durableMessageState(id: remoteMessageID))

        await gate.release()
        await sendOperation.task.value

        XCTAssertEqual(apiClient.sendMessageCallCount, 1)
        XCTAssertEqual(try durableMutationRecordCount(), 0)
        XCTAssertNil(try durableMessageState(id: handle.optimisticMessageID))
        XCTAssertNotNil(try durableMessageState(id: remoteMessageID))
        // The graph this ran on is the off-main writer's (`OptimisticSendWriteRoutePolicy`).
        XCTAssertEqual(writeRoutes.routes, [.offMainWriter])
    }

    func testAPICommitAfterSyncStagesConsumptionBeforeSaveConvergesAtomically() async throws {
        // NSInMemoryStore crashes inside Core Data's deletion-conflict merge
        // once the optimistic message owns cascade participant rows. SQLite is
        // the production store and exercises the intended sibling-save race.
        // This is a store bug, not the off-queue race described on the type:
        // with every access on-queue and ConcurrencyDebug on, the in-memory
        // store still throws on the first run at syncContext.save() below
        // ("-[NSDictionaryMapNode valueForPropertyDescription:]: unrecognized
        // selector", from -[NSMergePolicy
        // _mergeDeletionWithStoreChangesForObject:withRecord:]).
        coreDataStack = TestCoreDataStack(storeKind: .sqlite)
        viewContext = coreDataStack.makeMainQueueViewContext()
        let writeRoutes = self.writeRoutes!
        sendService = GmailSendService(viewContext: viewContext, optimisticWriteRoute: { writeRoutes.route(for: $0) })

        let recipient = "api-reconcile-during-sync@example.com"
        let remoteMessageID = "gmail-api-reconcile-race-id"
        let remoteThreadID = "gmail-api-reconcile-race-thread"
        let handle = try await sendService.createOptimisticMessage(
            to: [recipient],
            body: "API success lands while sync is persisting the echo",
            optimisticConversation: .participantHash(
                calculateParticipantHash(from: [normalizedEmail(recipient)])
            )
        )
        try sendService.recordRemoteSendAdmission(
            optimisticMessageID: handle.optimisticMessageID
        )

        let processedSentMessage = makeHeaderlessSentMessage(
            id: remoteMessageID,
            threadId: remoteThreadID,
            messageId: MimeBuilder.messageId(
                forOptimisticMessageID: handle.optimisticMessageID
            )
        )
        let syncContext = coreDataStack.newBackgroundContext()
        let isolatedCoreDataStack = CoreDataStack(
            persistentContainerForTesting: coreDataStack.persistentContainer
        )
        let persister = MessagePersister(
            coreDataStack: isolatedCoreDataStack
        )
        let sentRFCMessageID = try XCTUnwrap(
            processedSentMessage.headers.messageId
        )
        let capturedResolutions = try await persister.remoteCommittedSendMutationResolutions(
            for: [remoteMessageID],
            sentMessageIDsByRemoteID: [remoteMessageID: sentRFCMessageID],
            in: syncContext
        )
        let capturedResolution = try XCTUnwrap(capturedResolutions[remoteMessageID])

        // Sync has inserted the exact echo and staged deletion of both the
        // optimistic row and route, but its atomic context is not durable yet.
        try await persister.createNewMessage(
            processedSentMessage,
            labelIds: nil,
            myAliases: ["me@example.com"],
            modificationTransaction: nil,
            remoteCommittedSendMutation: capturedResolution,
            in: syncContext
        )
        let syncHasPendingReplacement = await syncContext.perform {
            syncContext.hasChanges
        }
        XCTAssertTrue(syncHasPendingReplacement)
        XCTAssertEqual(try durableMutationRecordCount(), 1)
        XCTAssertNotNil(try durableMessageState(id: handle.optimisticMessageID))
        XCTAssertNil(try durableMessageState(id: remoteMessageID))

        // The API response now lands in the old race window. It must retain the
        // graph/route rather than rename the row under sync's pending deletion.
        let sendResult = GmailSendService.SendResult(
            messageId: remoteMessageID,
            threadId: remoteThreadID
        )
        try sendService.recordRemoteCommittedSend(
            optimisticMessageID: handle.optimisticMessageID,
            result: sendResult
        )
        XCTAssertTrue(
            try sendService.reconcileRemoteCommittedSend(
                optimisticMessageID: handle.optimisticMessageID,
                result: sendResult
            )
        )
        XCTAssertEqual(try durableMutationRecordCount(), 1)
        XCTAssertNotNil(try durableMessageState(id: handle.optimisticMessageID))
        XCTAssertNil(try durableMessageState(id: remoteMessageID))

        try await syncContext.perform {
            try syncContext.save()
        }

        XCTAssertEqual(try durableMutationRecordCount(), 0)
        XCTAssertNil(try durableMessageState(id: handle.optimisticMessageID))
        XCTAssertNotNil(try durableMessageState(id: remoteMessageID))
        XCTAssertEqual(try durableMessageCount(id: remoteMessageID), 1)
        // The graph this ran on is the off-main writer's (`OptimisticSendWriteRoutePolicy`).
        XCTAssertEqual(writeRoutes.routes, [.offMainWriter])
    }

    func testExactSyncEchoHandsOffOptimisticAttachmentFilesBeforeDeletingGraph() async throws {
        let testID = UUID().uuidString
        let localAttachmentID = "local_echo_handoff_\(testID)"
        let remoteAttachmentID = "gmail-echo-handoff-attachment-\(testID)"
        let remoteMessageID = "gmail-echo-handoff-message-\(testID)"
        let remoteThreadID = "gmail-echo-handoff-thread-\(testID)"
        let filename = "echo-handoff.jpg"
        let originalData = Data("optimistic original attachment bytes".utf8)
        let previewData = Data("optimistic preview attachment bytes".utf8)
        let localOriginalPath = AttachmentPaths.originalPath(
            idOrUUID: localAttachmentID,
            ext: "jpg"
        )
        let localPreviewPath = AttachmentPaths.previewPath(idOrUUID: localAttachmentID)
        let remoteOriginalPath = AttachmentPaths.originalPath(
            messageId: remoteMessageID,
            attachmentId: remoteAttachmentID,
            ext: "jpg"
        )
        let remotePreviewPath = AttachmentPaths.previewPath(
            messageId: remoteMessageID,
            attachmentId: remoteAttachmentID
        )
        defer {
            AttachmentPaths.deleteFile(at: localOriginalPath)
            AttachmentPaths.deleteFile(at: localPreviewPath)
            AttachmentPaths.deleteFile(at: remoteOriginalPath)
            AttachmentPaths.deleteFile(at: remotePreviewPath)
        }

        AttachmentPaths.setupDirectories()
        XCTAssertTrue(AttachmentPaths.saveData(originalData, to: localOriginalPath))
        XCTAssertTrue(AttachmentPaths.saveData(previewData, to: localPreviewPath))

        let context: NSManagedObjectContext = viewContext
        let localAttachment = AttachmentBuilder()
            .withId(localAttachmentID)
            .asImage(width: 320, height: 180)
            .withFilename(filename)
            .withByteSize(Int64(originalData.count))
            .withLocalURL(localOriginalPath)
            .withPreviewURL(localPreviewPath)
            .downloaded()
            .build(in: context)
        let attachmentContexts = try OutboundAttachmentContextBuilder(
            viewContext: context
        ).buildSendAttachments(from: [localAttachment])
        let recipient = "echo-handoff@example.com"
        let handle = try await sendService.createOptimisticMessage(
            to: [recipient],
            body: "Preserve the attachment across exact echo convergence",
            attachments: attachmentContexts,
            optimisticConversation: .participantHash(
                calculateParticipantHash(from: [normalizedEmail(recipient)])
            )
        )
        try sendService.recordRemoteSendAdmission(
            optimisticMessageID: handle.optimisticMessageID
        )

        let activePreviewItem = try XCTUnwrap(
            AttachmentPreviewItem(attachment: localAttachment)
        )
        let activePreviewURL = try XCTUnwrap(activePreviewItem.previewItemURL)
        XCTAssertEqual(activePreviewURL, AttachmentPaths.fullURL(for: localOriginalPath))

        var processedSentMessage = makeHeaderlessSentMessage(
            id: remoteMessageID,
            threadId: remoteThreadID,
            messageId: MimeBuilder.messageId(
                forOptimisticMessageID: handle.optimisticMessageID
            )
        )
        processedSentMessage.hasAttachments = true
        processedSentMessage.attachmentInfo = [
            AttachmentInfo(
                id: remoteAttachmentID,
                filename: filename,
                mimeType: "image/jpeg",
                size: originalData.count,
                contentId: nil
            )
        ]

        let syncContext = coreDataStack.newBackgroundContext()
        let isolatedCoreDataStack = CoreDataStack(
            persistentContainerForTesting: coreDataStack.persistentContainer
        )
        let persister = MessagePersister(
            coreDataStack: isolatedCoreDataStack
        )
        let sentRFCMessageID = try XCTUnwrap(processedSentMessage.headers.messageId)
        let resolutions = try await persister.remoteCommittedSendMutationResolutions(
            for: [remoteMessageID],
            sentMessageIDsByRemoteID: [remoteMessageID: sentRFCMessageID],
            in: syncContext
        )
        let resolution = try XCTUnwrap(resolutions[remoteMessageID])

        try await persister.createNewMessage(
            processedSentMessage,
            labelIds: nil,
            myAliases: ["me@example.com"],
            modificationTransaction: nil,
            remoteCommittedSendMutation: resolution,
            in: syncContext
        )

        let invalidationPlan = await syncContext.perform {
            CacheCoordinator.computeInvalidationPlan(
                updatedObjects: syncContext.updatedObjects,
                deletedObjects: syncContext.deletedObjects
            )
        }
        XCTAssertFalse(invalidationPlan.attachmentPathsToDelete.contains(localOriginalPath))
        XCTAssertFalse(invalidationPlan.attachmentPathsToDelete.contains(localPreviewPath))
        XCTAssertFalse(invalidationPlan.attachmentPathsToDelete.contains(remoteOriginalPath))
        XCTAssertFalse(invalidationPlan.attachmentPathsToDelete.contains(remotePreviewPath))

        try await syncContext.perform {
            try syncContext.save()
        }

        // The removers ask this test's store, not the app's, whether a row still names a file.
        let rowLookupStack: TestCoreDataStack = coreDataStack
        let cacheCoordinator = CacheCoordinator(
            fileReclamation: .asking { rowLookupStack.newBackgroundContext() }
        )
        if let accountContext = cacheCoordinator.captureInvalidationAccountContext() {
            cacheCoordinator.applyInvalidationPlan(
                invalidationPlan,
                accountContext: accountContext
            )
            await Task.yield()
            await cacheCoordinator.closeAccountWorkAndAwait()
        }

        XCTAssertEqual(try durableMutationRecordCount(), 0)
        XCTAssertNil(try durableMessageState(id: handle.optimisticMessageID))
        XCTAssertEqual(try durableAttachmentCount(id: localAttachmentID), 0)
        XCTAssertEqual(try durableMessageCount(id: remoteMessageID), 1)

        let durableAttachment = try XCTUnwrap(
            durableAttachmentState(
                messageID: remoteMessageID,
                attachmentID: remoteAttachmentID
            )
        )
        XCTAssertEqual(durableAttachment.localURL, remoteOriginalPath)
        XCTAssertEqual(durableAttachment.previewURL, remotePreviewPath)
        XCTAssertEqual(durableAttachment.readableLocalURL, remoteOriginalPath)
        XCTAssertEqual(durableAttachment.readablePreviewURL, remotePreviewPath)
        XCTAssertEqual(durableAttachment.state, .downloaded)
        XCTAssertEqual(AttachmentPaths.loadData(from: remoteOriginalPath), originalData)
        XCTAssertEqual(AttachmentPaths.loadData(from: remotePreviewPath), previewData)
        // Revert-check: `AttachmentPaths.applyBackupPolicy(toFileAt:)` after the copy in
        // `handoffOptimisticAttachmentStorage`. The echo's copy can be downloaded again
        // and is left out of backups; the original it was copied from stays in them.
        XCTAssertTrue(BackupExclusion.isExcluded(try XCTUnwrap(AttachmentPaths.fullURL(for: remoteOriginalPath))))
        XCTAssertFalse(BackupExclusion.isExcluded(try XCTUnwrap(AttachmentPaths.fullURL(for: localOriginalPath))))

        XCTAssertTrue(FileManager.default.fileExists(atPath: activePreviewURL.path))
        XCTAssertEqual(try Data(contentsOf: activePreviewURL), originalData)
        XCTAssertEqual(AttachmentPaths.loadData(from: localPreviewPath), previewData)
        _ = activePreviewItem
    }

    func testColdRecovery_ambiguousSendConvergesOnExactSyncedMessageID() async throws {
        let recipient = "ambiguous-convergence@example.com"
        let handle = try await sendService.createOptimisticMessage(
            to: [recipient],
            body: "Ambiguous send that later arrives through sync",
            optimisticConversation: .participantHash(
                calculateParticipantHash(from: [normalizedEmail(recipient)])
            )
        )
        try sendService.persistOptimisticMessageBeforeTransmission(
            optimisticMessageID: handle.optimisticMessageID
        )
        try sendService.recordAmbiguousRemoteSend(
            optimisticMessageID: handle.optimisticMessageID
        )

        viewContext.reset()
        let coldStartSendService = GmailSendService(
            viewContext: viewContext,
            apiClient: MockGmailAPIClient()
        )
        coldStartSendService.reconcileAbandonedOptimisticSendMutations()
        XCTAssertNotNil(
            coldStartSendService.fetchMessageSync(byID: handle.optimisticMessageID)
        )

        let remoteMessageID = "gmail-ambiguous-converged-id"
        let remoteThreadID = "gmail-ambiguous-converged-thread"
        let processedSentMessage = makeHeaderlessSentMessage(
            id: remoteMessageID,
            threadId: remoteThreadID,
            messageId: MimeBuilder.messageId(
                forOptimisticMessageID: handle.optimisticMessageID
            )
        )
        let syncContext = coreDataStack.newBackgroundContext()
        let isolatedCoreDataStack = CoreDataStack(
            persistentContainerForTesting: coreDataStack.persistentContainer
        )
        let persister = MessagePersister(
            coreDataStack: isolatedCoreDataStack,
            messageProcessor: StubRemoteSentMessageProcessor(
                processedMessage: processedSentMessage
            )
        )
        try await persister.saveMessage(
            GmailMessage(
                id: remoteMessageID,
                threadId: remoteThreadID,
                labelIds: ["SENT"],
                snippet: processedSentMessage.snippet,
                historyId: nil,
                internalDate: nil,
                payload: nil,
                sizeEstimate: nil
            ),
            myAliases: ["me@example.com"],
            in: syncContext
        )

        // The marker and optimistic row remain durable until the real sent
        // message, duplicate cleanup, and marker consumption save atomically.
        XCTAssertEqual(try durableMutationRecordCount(), 1)
        XCTAssertNotNil(try durableMessageState(id: handle.optimisticMessageID))
        XCTAssertNil(try durableMessageState(id: remoteMessageID))

        try await syncContext.perform {
            try syncContext.save()
        }

        XCTAssertEqual(try durableMutationRecordCount(), 0)
        XCTAssertNil(try durableMessageState(id: handle.optimisticMessageID))
        XCTAssertNotNil(try durableMessageState(id: remoteMessageID))
    }

    // MARK: - Delivery unknown, resolved by Message-ID

    // Revert-check: fails if `GmailSendService.recordRemoteSendState` stops
    // stamping `admittedAt` with the in-flight marker: the probe would never
    // resolve a send this build made.
    func testRecordRemoteSendAdmission_stampsTheAdmissionTimeThatAmbiguityAndColdRecoveryKeep() async throws {
        let recipient = "admission-time@example.com"
        let handle = try await sendService.createOptimisticMessage(
            to: [recipient],
            body: "Admitted",
            optimisticConversation: .participantHash(calculateParticipantHash(from: [normalizedEmail(recipient)]))
        )
        try sendService.persistOptimisticMessageBeforeTransmission(optimisticMessageID: handle.optimisticMessageID)
        XCTAssertNil(try durableAdmittedAt(id: handle.optimisticMessageID), "Not admitted yet")

        let before = Date()
        try sendService.recordRemoteSendAdmission(optimisticMessageID: handle.optimisticMessageID)
        let after = Date()
        let admittedAt = try XCTUnwrap(durableAdmittedAt(id: handle.optimisticMessageID))
        XCTAssertGreaterThanOrEqual(admittedAt, before)
        XCTAssertLessThanOrEqual(admittedAt, after)

        viewContext.reset()
        let coldStartSendService = GmailSendService(viewContext: viewContext, apiClient: MockGmailAPIClient())
        coldStartSendService.reconcileAbandonedOptimisticSendMutations()

        XCTAssertEqual(
            try durableMutationState(id: handle.optimisticMessageID)?.remoteCommittedMessageId,
            OutboundSendRemoteState.ambiguousMessageID
        )
        XCTAssertEqual(try durableAdmittedAt(id: handle.optimisticMessageID), admittedAt)
    }

    // The review's pinning test (outbound-and-actions#2): a reply Gmail never
    // received leaves "Delivery unknown" for "Not sent", and Edit and resend
    // then works, with nothing sent on the way.
    // Revert-check: fails if `DeliveryUnknownResolution.stageNotSent` stops
    // writing the `notSent` marker (recover throws `notDefinitelyUnsent`).
    func testDeliveryUnknownProbe_replyGmailHasNoCopyOf_becomesNotSentAndEditAndResendRecoversIt() async throws {
        let conversation = ConversationBuilder().withDisplayName("Friend").visible().recentlyActive().build(in: viewContext)
        try viewContext.obtainPermanentIDs(for: [conversation])
        try saveViewContext()
        let metadata = OutboundMessageRequest.ReplyMetadata(
            recipientEmails: ["friend@example.com"], fromEmail: "me@example.com", fromName: "Me",
            subject: "Re: Plans", threadId: "plans-thread", inReplyTo: "<plans@example.com>",
            references: ["<plans@example.com>"],
            originalMessage: QuotedMessage(senderName: "Friend", senderEmail: "friend@example.com",
                                           date: Date(timeIntervalSince1970: 1), body: "Plans?")
        )
        let handle = try await sendService.createOptimisticMessage(
            to: metadata.recipientEmails, body: "Saturday works", subject: metadata.subject, threadId: metadata.threadId,
            optimisticConversation: .existingConversation(.init(objectID: conversation.objectID)),
            replyMetadata: metadata
        )
        try sendService.persistOptimisticMessageBeforeTransmission(optimisticMessageID: handle.optimisticMessageID)
        try sendService.recordRemoteSendAdmission(optimisticMessageID: handle.optimisticMessageID)
        try sendService.recordAmbiguousRemoteSend(optimisticMessageID: handle.optimisticMessageID)
        let store = ChatReplyDraftStore(context: viewContext)
        let ambiguousMessage = try XCTUnwrap(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        XCTAssertThrowsError(try store.recover(ambiguousMessage, conversation: conversation, currentUserEmail: "me@example.com"))

        try backdateAdmission(id: handle.optimisticMessageID, by: 2 * 60 * 60)
        let api = MockGmailAPIClient()
        let syncContext = coreDataStack.newBackgroundContext()
        let outcome = try await DeliveryUnknownProbe(messageFetcher: MessageFetcher(apiClient: api, clock: FakeSyncClock()))
            .run(runStartedAt: Date(), in: syncContext)
        try await syncContext.perform { try syncContext.save() }
        viewContext.refreshAllObjects()

        XCTAssertEqual(outcome.resolvedAsNotSent, [handle.optimisticMessageID])
        XCTAssertEqual(api.sendMessageCallCount, 0)
        let message = try XCTUnwrap(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        XCTAssertEqual(OutboundSendDeliveryState.resolve(for: message), .notSent)
        let conversationID = conversation.id
        _ = try store.recover(message, conversation: conversation, currentUserEmail: "me@example.com")
        let (draft, _) = try XCTUnwrap(store.load(conversationID: conversationID))
        XCTAssertEqual(draft.text, "Saturday works")
        XCTAssertEqual(draft.recoveredEnvelope?.threadId, "plans-thread")
        XCTAssertEqual(api.sendMessageCallCount, 0, "Edit and resend is the user's; nothing was resent")
    }

    // Revert-check: fails if `ReconciliationPhase.execute` stops persisting
    // the probe's found IDs: the record would stay "Delivery unknown".
    func testDeliveryUnknownProbe_messageFoundInGmail_isPersistedAndItsEchoConsumesTheRecord() async throws {
        let recipient = "found-by-message-id@example.com"
        let handle = try await sendService.createOptimisticMessage(
            to: [recipient],
            body: "This one did reach Gmail",
            optimisticConversation: .participantHash(calculateParticipantHash(from: [normalizedEmail(recipient)]))
        )
        try sendService.persistOptimisticMessageBeforeTransmission(optimisticMessageID: handle.optimisticMessageID)
        try sendService.recordRemoteSendAdmission(optimisticMessageID: handle.optimisticMessageID)
        try sendService.recordAmbiguousRemoteSend(optimisticMessageID: handle.optimisticMessageID)
        try backdateAdmission(id: handle.optimisticMessageID, by: 2 * 60 * 60)

        let remoteMessageID = "gmail-found-by-message-id"
        let api = MockGmailAPIClient()
        api.listMessagesResponsesByQuery[
            DeliveryUnknownProbePolicy.query(forOptimisticMessageID: handle.optimisticMessageID)
        ] = MessagesListResponse(
            messages: [MessageListItem(id: remoteMessageID, threadId: "found-thread")],
            nextPageToken: nil,
            resultSizeEstimate: 1
        )
        api.getMessageResponses[remoteMessageID] = GmailMessage(
            id: remoteMessageID, threadId: "found-thread", labelIds: ["SENT"], snippet: "Committed list reply",
            historyId: nil, internalDate: nil, payload: nil, sizeEstimate: nil
        )
        let fetcher = MessageFetcher(apiClient: api, clock: FakeSyncClock())
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "DeliveryUnknownFound-\(UUID().uuidString)"))
        let phase = ReconciliationPhase(
            reconciliation: SyncReconciliation(messageFetcher: fetcher, defaults: defaults),
            messageFetcher: fetcher,
            messagePersister: MessagePersister(
                coreDataStack: CoreDataStack(persistentContainerForTesting: coreDataStack.persistentContainer),
                messageProcessor: StubRemoteSentMessageProcessor(
                    processedMessage: makeHeaderlessSentMessage(
                        id: remoteMessageID,
                        threadId: "found-thread",
                        messageId: MimeBuilder.messageId(forOptimisticMessageID: handle.optimisticMessageID)
                    )
                )
            ),
            defaults: defaults
        )
        let syncContext = coreDataStack.newBackgroundContext()

        _ = try await phase.execute(
            input: ReconciliationInput(skipLabelReconciliation: true, probesDeliveryUnknownSends: true),
            context: SyncPhaseContext(
                coreDataContext: syncContext,
                labelIds: [],
                myAliases: ["me@example.com"],
                syncStartTime: Date(),
                progressHandler: { _, _ in },
                failureTracker: .shared
            )
        )
        try await syncContext.perform { try syncContext.save() }

        XCTAssertEqual(try durableMutationRecordCount(), 0)
        XCTAssertNil(try durableMessageState(id: handle.optimisticMessageID))
        XCTAssertNotNil(try durableMessageState(id: remoteMessageID))
        XCTAssertEqual(api.sendMessageCallCount, 0)
    }

    func testColdRecovery_missingOptimisticListReplyRetainsRouteUntilSentSyncConsumesItAtomically() async throws {
        let context: NSManagedObjectContext = viewContext
        let listId = "list.example.com"
        let listConversation = ConversationBuilder()
            .asList()
            .withListId(listId)
            .withParticipantHash(
                calculateListConversationHash(fromNormalizedListId: listId)
            )
            .withDisplayName("Example List")
            .visible()
            .recentlyActive()
            .build(in: context)
        try saveViewContext()
        let anchoredConversationID = listConversation.id
        let remoteResult = GmailSendService.SendResult(
            messageId: "gmail-cold-list-reply",
            threadId: "gmail-cold-list-thread"
        )

        let handle = try await sendService.createOptimisticMessage(
            to: ["post@list.example.com"],
            body: "Committed list reply",
            threadId: remoteResult.threadId,
            optimisticConversation: .existingConversation(
                ConversationReference(objectID: listConversation.objectID)
            )
        )
        try sendService.recordRemoteCommittedSend(
            optimisticMessageID: handle.optimisticMessageID,
            result: remoteResult
        )

        // Simulate a repaired/legacy store in which the committed mutation route
        // survived but its optimistic Message did not. New optimistic creation
        // persists both atomically, so this state is no longer a normal crash window.
        let optimisticMessage = try XCTUnwrap(
            sendService.fetchMessageSync(byID: handle.optimisticMessageID)
        )
        context.delete(optimisticMessage)
        try context.save()
        viewContext.reset()
        let coldStartSendService = GmailSendService(
            viewContext: viewContext
        )
        XCTAssertNil(
            coldStartSendService.fetchMessageSync(byID: handle.optimisticMessageID)
        )

        coldStartSendService.reconcileAbandonedOptimisticSendMutations()

        XCTAssertEqual(try durableMutationRecordCount(), 1)
        XCTAssertNil(try durableMessageState(id: remoteResult.messageId))

        let processedSentMessage = makeHeaderlessSentMessage(
            id: remoteResult.messageId,
            threadId: remoteResult.threadId
        )
        let syncContext = coreDataStack.newBackgroundContext()
        let isolatedCoreDataStack = CoreDataStack(
            persistentContainerForTesting: coreDataStack.persistentContainer
        )
        let persister = MessagePersister(
            coreDataStack: isolatedCoreDataStack,
            messageProcessor: StubRemoteSentMessageProcessor(
                processedMessage: processedSentMessage
            )
        )
        try await persister.saveMessage(
            GmailMessage(
                id: remoteResult.messageId,
                threadId: remoteResult.threadId,
                labelIds: ["SENT"],
                snippet: processedSentMessage.snippet,
                historyId: nil,
                internalDate: nil,
                payload: nil,
                sizeEstimate: nil
            ),
            myAliases: ["me@example.com"],
            in: syncContext
        )

        // The record deletion remains pending beside the routed Message.
        // Another process/context still sees the route until one atomic save.
        XCTAssertEqual(try durableMutationRecordCount(), 1)
        XCTAssertNil(try durableMessageState(id: remoteResult.messageId))

        try await syncContext.perform {
            try syncContext.save()
        }

        let durableMessage = try XCTUnwrap(
            durableMessageState(id: remoteResult.messageId)
        )
        XCTAssertEqual(durableMessage.conversationID, anchoredConversationID)
        XCTAssertEqual(durableMessage.listId, listId)
        XCTAssertEqual(durableMessage.conversationListId, listId)
        XCTAssertEqual(try durableMutationRecordCount(), 0)
    }

    func testColdRecovery_remoteListReplyAlreadyFetchedElsewhereRehomesBeforeClearingRoute() async throws {
        let context: NSManagedObjectContext = viewContext
        let listId = "list.example.com"
        let listConversation = ConversationBuilder()
            .asList()
            .withListId(listId)
            .withParticipantHash(
                calculateListConversationHash(fromNormalizedListId: listId)
            )
            .withDisplayName("Example List")
            .visible()
            .recentlyActive()
            .build(in: context)
        try saveViewContext()
        let anchoredConversationID = listConversation.id
        let remoteResult = GmailSendService.SendResult(
            messageId: "gmail-prefetched-list-reply",
            threadId: "gmail-prefetched-list-thread"
        )

        let handle = try await sendService.createOptimisticMessage(
            to: ["post@list.example.com"],
            body: "Committed list reply",
            threadId: remoteResult.threadId,
            optimisticConversation: .existingConversation(
                ConversationReference(objectID: listConversation.objectID)
            )
        )
        try sendService.recordRemoteCommittedSend(
            optimisticMessageID: handle.optimisticMessageID,
            result: remoteResult
        )
        viewContext.reset()

        let wrongConversation = ConversationBuilder()
            .withParticipantHash(
                calculateParticipantHash(from: ["post@list.example.com"])
            )
            .withDisplayName("Wrong participant route")
            .withLastMessageDate(Date(timeIntervalSince1970: 1_700_000_100))
            .withSnippet("Committed list reply")
            .setPinned()
            .setMuted()
            .visible()
            .build(in: context)
        let remoteMessage = MessageBuilder()
            .withId(remoteResult.messageId)
            .withThreadId(remoteResult.threadId)
            .withDate(Date(timeIntervalSince1970: 1_700_000_100))
            .withSnippet("Committed list reply")
            .fromMe()
            .inConversation(wrongConversation)
            .build(in: context)
        try saveViewContext()

        let coldStartSendService = GmailSendService(viewContext: context)
        coldStartSendService.reconcileAbandonedOptimisticSendMutations()

        XCTAssertEqual(remoteMessage.conversation?.id, anchoredConversationID)
        XCTAssertEqual(remoteMessage.listId, listId)
        XCTAssertEqual(remoteMessage.conversation?.listId, listId)
        XCTAssertTrue(remoteMessage.conversation?.pinned ?? false)
        XCTAssertTrue(remoteMessage.conversation?.muted ?? false)
        XCTAssertNil(wrongConversation.lastMessageDate)
        XCTAssertEqual(try optimisticMutationRecordCount(in: context), 0)
    }

    func testReconcileAbandonedOptimisticSendMutations_remoteMessageAlreadyFetchedDeletesOptimisticDuplicate() async throws {
        let context: NSManagedObjectContext = viewContext
        let recipient = "remote-fetched@example.com"
        let remoteResult = GmailSendService.SendResult(
            messageId: "gmail-already-fetched-id",
            threadId: "gmail-already-fetched-thread-id"
        )

        let handle = try await sendService.createOptimisticMessage(
            to: [recipient],
            body: "Remote send already committed and fetched",
            optimisticConversation: .participantHash(
                calculateParticipantHash(from: [normalizedEmail(recipient)])
            )
        )
        let optimisticMessage = try XCTUnwrap(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        let conversation = try XCTUnwrap(optimisticMessage.conversation)

        try sendService.recordRemoteCommittedSend(
            optimisticMessageID: handle.optimisticMessageID,
            result: remoteResult
        )
        _ = MessageBuilder()
            .withId(remoteResult.messageId)
            .withThreadId(remoteResult.threadId)
            .fromMe()
            .inConversation(conversation)
            .build(in: context)
        try saveViewContext()

        sendService.reconcileAbandonedOptimisticSendMutations()

        XCTAssertNil(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        XCTAssertNotNil(sendService.fetchMessageSync(byID: remoteResult.messageId))
        XCTAssertEqual(try optimisticMutationRecordCount(in: context), 0)
        XCTAssertEqual(try messageCount(in: context), 1)
    }

    func testReconcileAbandonedOptimisticSendMutations_remoteMessageInDifferentConversationDeletesPersistedOptimisticConversation() async throws {
        let context: NSManagedObjectContext = viewContext
        let recipient = "remote-fetched-different-conversation@example.com"
        let participantHash = calculateParticipantHash(from: [normalizedEmail(recipient)])
        let remoteResult = GmailSendService.SendResult(
            messageId: "gmail-fetched-different-conversation-id",
            threadId: "gmail-fetched-different-conversation-thread-id"
        )

        let handle = try await sendService.createOptimisticMessage(
            to: [recipient],
            body: "Remote send fetched into another conversation",
            optimisticConversation: .participantHash(participantHash)
        )
        try saveViewContext()

        try sendService.recordRemoteCommittedSend(
            optimisticMessageID: handle.optimisticMessageID,
            result: remoteResult
        )
        let fetchedConversation = ConversationBuilder()
            .withParticipantHash("remote-fetched-different-conversation-hash")
            .visible()
            .recentlyActive()
            .build(in: context)
        _ = MessageBuilder()
            .withId(remoteResult.messageId)
            .withThreadId(remoteResult.threadId)
            .fromMe()
            .inConversation(fetchedConversation)
            .build(in: context)
        try saveViewContext()
        viewContext.reset()

        sendService.reconcileAbandonedOptimisticSendMutations()

        XCTAssertNil(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        XCTAssertNotNil(sendService.fetchMessageSync(byID: remoteResult.messageId))
        XCTAssertEqual(try optimisticMutationRecordCount(in: context), 0)
        XCTAssertEqual(try conversationCount(in: context), 1)
    }

    func testColdRecovery_nilRemoteStateRetainsMessageAsNotSent() async throws {
        let context: NSManagedObjectContext = viewContext
        let recipient = "abandoned-new-thread@example.com"
        let participantHash = calculateParticipantHash(from: [normalizedEmail(recipient)])

        let handle = try await sendService.createOptimisticMessage(
            to: [recipient],
            body: "Abandoned pending send",
            subject: "Preserved subject",
            optimisticConversation: .participantHash(participantHash)
        )
        viewContext.reset()

        XCTAssertNotNil(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        XCTAssertEqual(try conversationCount(in: context), 1)
        XCTAssertEqual(try optimisticMutationRecordCount(in: context), 1)

        sendService.reconcileAbandonedOptimisticSendMutations()

        let retainedMessage = try XCTUnwrap(
            sendService.fetchMessageSync(byID: handle.optimisticMessageID)
        )
        XCTAssertEqual(retainedMessage.bodyText, "Abandoned pending send")
        XCTAssertEqual(retainedMessage.subject, "Preserved subject")
        XCTAssertEqual(try conversationCount(in: context), 1)
        let record = try XCTUnwrap(
            optimisticMutationRecord(in: context, id: handle.optimisticMessageID)
        )
        XCTAssertEqual(
            record.remoteCommittedMessageId,
            OutboundSendRemoteState.notSentMessageID
        )
        XCTAssertNil(record.remoteCommittedThreadId)
    }

    func testColdRecovery_legacyNilStateStampsLocalIdentityAndShowsDeliveryUnknown() throws {
        let context: NSManagedObjectContext = viewContext
        let optimisticID = UUID().uuidString
        let conversation = ConversationBuilder()
            .withDisplayName("Legacy optimistic send")
            .visible()
            .recentlyActive()
            .build(in: context)
        let legacyMessage = MessageBuilder()
            .withId(optimisticID)
            .withBody("Preserve legacy authored text")
            .fromMe()
            .inConversation(conversation)
            .build(in: context)
        legacyMessage.messageId = nil
        try context.obtainPermanentIDs(for: [conversation, legacyMessage])
        let legacyRecord = context.insertTestObject(OutboundSendMutationRecord.self)
        legacyRecord.id = optimisticID
        legacyRecord.createdAt = Date()
        legacyRecord.conversationId = conversation.id
        legacyRecord.conversationURI = conversation.objectID.uriRepresentation().absoluteString
        legacyRecord.hidden = false
        legacyRecord.newlyInsertedConversation = false
        try context.save()

        viewContext.reset()
        let apiClient = MockGmailAPIClient()
        let coldStartSendService = GmailSendService(
            viewContext: context,
            apiClient: apiClient
        )
        coldStartSendService.reconcileAbandonedOptimisticSendMutations()

        let retained = try XCTUnwrap(
            coldStartSendService.fetchMessageSync(byID: optimisticID)
        )
        XCTAssertEqual(retained.bodyText, "Preserve legacy authored text")
        XCTAssertEqual(
            retained.messageIdValue,
            MimeBuilder.messageId(forOptimisticMessageID: optimisticID)
        )
        XCTAssertEqual(OutboundSendDeliveryState.resolve(for: retained), .deliveryUnknown)
        XCTAssertEqual(
            try optimisticMutationRecord(in: context, id: optimisticID)?
                .remoteCommittedMessageId,
            OutboundSendRemoteState.ambiguousMessageID
        )
        XCTAssertEqual(apiClient.sendMessageCallCount, 0)
    }

    func testRollbackBeforeTransmission_removesOptimisticBubbleAndRequeuesComposerAttachment() async throws {
        let context: NSManagedObjectContext = viewContext
        let attachment = AttachmentBuilder()
            .withId("local_preflight_rollback")
            .asImage()
            .queued()
            .withLocalURL("Attachments/preflight-rollback.jpg")
            .withPreviewURL("Previews/preflight-rollback.jpg")
            .build(in: context)
        let attachmentContexts = try OutboundAttachmentContextBuilder(
            viewContext: context
        ).buildSendAttachments(from: [attachment])
        let recipient = "preflight-rollback@example.com"
        let handle = try await sendService.createOptimisticMessage(
            to: [recipient],
            body: "Composer still owns this body",
            subject: "Composer still owns this subject",
            attachments: attachmentContexts,
            optimisticConversation: .participantHash(
                calculateParticipantHash(from: [normalizedEmail(recipient)])
            )
        )
        let reference = attachmentContexts[0].localAttachmentReference
        sendService.markAttachmentsAsUploading(references: [reference])

        XCTAssertEqual(attachment.message?.id, handle.optimisticMessageID)
        XCTAssertEqual(attachment.state, .uploading)

        sendService.rollbackOptimisticMessageBeforeTransmission(
            byID: handle.optimisticMessageID,
            fallbackAttachmentReferences: [reference]
        )

        XCTAssertNil(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        XCTAssertEqual(try optimisticMutationRecordCount(in: context), 0)
        XCTAssertEqual(try messageCount(in: context), 0)
        XCTAssertEqual(try conversationCount(in: context), 0)
        XCTAssertFalse(attachment.isDeleted)
        XCTAssertNil(attachment.message)
        XCTAssertEqual(attachment.state, .queued)
    }

    func testRetainDefinitelyUnsentOptimisticMessage_preservesBodySubjectAndAttachments() async throws {
        let context: NSManagedObjectContext = viewContext
        let attachment = AttachmentBuilder()
            .withId("local_definite_failure")
            .asImage()
            .queued()
            .withLocalURL("Attachments/definite-failure.jpg")
            .withPreviewURL("Previews/definite-failure.jpg")
            .build(in: context)
        let attachmentContexts = try OutboundAttachmentContextBuilder(viewContext: context)
            .buildSendAttachments(from: [attachment])
        let recipient = "definite-failure@example.com"
        let handle = try await sendService.createOptimisticMessage(
            to: [recipient],
            body: "Keep this authored body",
            subject: "Keep this subject",
            attachments: attachmentContexts,
            optimisticConversation: .participantHash(
                calculateParticipantHash(from: [normalizedEmail(recipient)])
            )
        )
        try sendService.recordRemoteSendAdmission(
            optimisticMessageID: handle.optimisticMessageID
        )

        sendService.retainDefinitelyUnsentOptimisticMessage(
            byID: handle.optimisticMessageID,
            fallbackAttachmentReferences: attachmentContexts.map(\.localAttachmentReference)
        )
        viewContext.reset()

        let retainedMessage = try XCTUnwrap(
            sendService.fetchMessageSync(byID: handle.optimisticMessageID)
        )
        XCTAssertEqual(retainedMessage.bodyText, "Keep this authored body")
        XCTAssertEqual(retainedMessage.subject, "Keep this subject")
        XCTAssertEqual(retainedMessage.attachmentsArray.map(\.id), ["local_definite_failure"])
        XCTAssertEqual(retainedMessage.attachmentsArray.first?.state, .failed)
        let record = try XCTUnwrap(
            optimisticMutationRecord(in: context, id: handle.optimisticMessageID)
        )
        XCTAssertEqual(
            record.remoteCommittedMessageId,
            OutboundSendRemoteState.notSentMessageID
        )
        XCTAssertNil(record.remoteCommittedThreadId)
    }

    func testColdRecovery_ambiguousMarkerStopsAttachmentSpinnerWithoutRetry() async throws {
        let context: NSManagedObjectContext = viewContext
        let attachment = AttachmentBuilder()
            .withId("local_ambiguous_attachment")
            .asImage()
            .queued()
            .withLocalURL("Attachments/ambiguous.jpg")
            .withPreviewURL("Previews/ambiguous.jpg")
            .build(in: context)
        let attachmentContexts = try OutboundAttachmentContextBuilder(viewContext: context)
            .buildSendAttachments(from: [attachment])
        let recipient = "ambiguous-attachment@example.com"
        let handle = try await sendService.createOptimisticMessage(
            to: [recipient],
            body: "Do not retry this ambiguous send",
            attachments: attachmentContexts,
            optimisticConversation: .participantHash(
                calculateParticipantHash(from: [normalizedEmail(recipient)])
            )
        )
        attachment.state = .uploading
        try context.save()
        try sendService.recordAmbiguousRemoteSend(
            optimisticMessageID: handle.optimisticMessageID
        )

        viewContext.reset()
        let apiClient = MockGmailAPIClient()
        let coldStartSendService = GmailSendService(
            viewContext: context,
            apiClient: apiClient
        )
        coldStartSendService.reconcileAbandonedOptimisticSendMutations()

        let retainedMessage = try XCTUnwrap(
            coldStartSendService.fetchMessageSync(byID: handle.optimisticMessageID)
        )
        XCTAssertFalse(retainedMessage.isSendingLocalAttachments)
        XCTAssertEqual(retainedMessage.attachmentsArray.first?.state, .uploaded)
        let record = try XCTUnwrap(
            optimisticMutationRecord(in: context, id: handle.optimisticMessageID)
        )
        XCTAssertEqual(
            record.remoteCommittedMessageId,
            OutboundSendRemoteState.ambiguousMessageID
        )
        XCTAssertEqual(apiClient.sendMessageCallCount, 0)
    }

    func testHandleFailedOptimisticMessage_withLocalAttachments_marksOnlyLocalAttachmentsFailed() throws {
        let context: NSManagedObjectContext = viewContext
        let conversation = ConversationBuilder()
            .withDisplayName("Active Thread")
            .visible()
            .recentlyActive()
            .build(in: context)

        let messageID = "optimistic-with-attachments"
        let message = MessageBuilder()
            .withId(messageID)
            .fromMe()
            .withAttachments()
            .inConversation(conversation)
            .build(in: context)

        let localAttachmentID = "local_attachment_1"
        _ = AttachmentBuilder()
            .withId(localAttachmentID)
            .downloading()
            .forMessage(message)
            .build(in: context)

        let remoteAttachmentID = "gmail_attachment_1"
        _ = AttachmentBuilder()
            .withId(remoteAttachmentID)
            .downloaded()
            .forMessage(message)
            .build(in: context)

        try saveViewContext()

        sendService.handleFailedOptimisticMessage(message)

        let persisted = try XCTUnwrap(sendService.fetchMessageSync(byID: messageID))
        let localAttachment = try XCTUnwrap(persisted.attachmentsArray.first { $0.id == localAttachmentID })
        let remoteAttachment = try XCTUnwrap(persisted.attachmentsArray.first { $0.id == remoteAttachmentID })

        XCTAssertEqual(localAttachment.state, .failed)
        XCTAssertEqual(remoteAttachment.state, .downloaded)
        XCTAssertEqual(conversation.displayName, "Active Thread")
    }

    func testHandleFailedOptimisticMessage_withLocalAttachments_keepsFailedBubbleAndRecomputesRollup() async throws {
        let context: NSManagedObjectContext = viewContext
        let attachmentBuilder = OutboundAttachmentContextBuilder(viewContext: context)
        let attachment = AttachmentBuilder()
            .withId("local_attachment_rollup")
            .asImage()
            .queued()
            .withLocalURL("Attachments/photo.jpg")
            .withPreviewURL("Previews/photo.jpg")
            .build(in: context)

        let handle = try await sendService.createOptimisticMessage(
            to: ["attachment-failure@example.com"],
            body: "Failed attachment body",
            attachments: try attachmentBuilder.buildSendAttachments(from: [attachment]),
            optimisticConversation: .participantHash(
                calculateParticipantHash(from: [normalizedEmail("attachment-failure@example.com")])
            )
        )

        let message = try XCTUnwrap(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        let messageDate = message.internalDate

        sendService.handleFailedOptimisticMessage(message)

        let persisted = try XCTUnwrap(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        let persistedConversation = try XCTUnwrap(persisted.conversation)
        let persistedAttachment = try XCTUnwrap(persisted.attachmentsArray.first)

        XCTAssertEqual(persistedAttachment.state, .failed)
        XCTAssertEqual(persistedConversation.lastMessageDate, messageDate)
        XCTAssertEqual(persistedConversation.snippet, persisted.conversationPreviewText)
        XCTAssertFalse(persistedConversation.hasInbox)
        XCTAssertEqual(persistedConversation.inboxUnreadCount, 0)
        XCTAssertNil(persistedConversation.latestInboxDate)
        XCTAssertNil(persistedConversation.archivedAt)
        XCTAssertFalse(persistedConversation.hidden)
        XCTAssertEqual(try conversationCount(in: context), 1)
    }

    func testPreBarrierReplyFailure_retainAsNotSent_keepsNotSentBubbleWithoutDraftOrRequeue() async throws {
        let context: NSManagedObjectContext = viewContext
        let fixture = try await makePreflightReplyFixture(attachmentID: "local_retained_preflight")
        let failure = GmailSendService.SendError.apiError("Token refresh failed")
        let failingService = PreBarrierFailingSendService(base: sendService, failure: .immediately(failure))

        let operation = ComposeSendOrchestrator(
            sendService: failingService,
            syncPerformer: NoOpIncrementalSyncPerformer()
        ).executeInBackground(
            input: fixture.input,
            attachmentReferences: [fixture.reference],
            optimisticMessageID: fixture.optimisticMessageID,
            preTransmissionFailureDisposition: .retainAsNotSent
        )

        // A chat reply's composer let go of this content at optimistic
        // persistence, so the bubble keeps it as "Not sent".
        // Revert-check: routing the generic pre-barrier `catch` of
        // `ComposeSendOrchestrator.executeInBackground` straight to
        // `handleDefiniteFailure` fails admission, deletes the bubble and
        // writes its text back into the conversation's single draft slot.
        try await operation.waitForTransmissionAdmission()
        await operation.task.value

        XCTAssertEqual(failingService.sendReplyCallCount, 1)
        let retained = try XCTUnwrap(sendService.fetchMessageSync(byID: fixture.optimisticMessageID))
        XCTAssertEqual(retained.bodyText, "Reply that never left")
        XCTAssertEqual(OutboundSendDeliveryState.resolve(for: retained), .notSent)
        let record = try XCTUnwrap(optimisticMutationRecord(in: context, id: fixture.optimisticMessageID))
        XCTAssertEqual(record.remoteCommittedMessageId, OutboundSendRemoteState.notSentMessageID)
        XCTAssertEqual(record.failureReason, failure.localizedDescription)
        XCTAssertNil(try ChatReplyDraftStore(context: context).fetch(conversationID: fixture.conversationID))
        XCTAssertEqual(fixture.attachment.message?.id, fixture.optimisticMessageID)
        XCTAssertNil(fixture.attachment.replyDraft)
        XCTAssertEqual(fixture.attachment.state, .failed)
    }

    func testPreBarrierReplyFailure_afterTeardownRequest_rollsBackEvenWhenRetainAsNotSent() async throws {
        let context: NSManagedObjectContext = viewContext
        let fixture = try await makePreflightReplyFixture(attachmentID: "local_teardown_preflight")
        // A token refresh cancelled mid-request can surface as an ordinary
        // error rather than `CancellationError`.
        let failingService = PreBarrierFailingSendService(
            base: sendService,
            failure: .whenCancelled(GmailSendService.SendError.apiError("Refresh interrupted"))
        )

        let operation = ComposeSendOrchestrator(
            sendService: failingService,
            syncPerformer: NoOpIncrementalSyncPerformer()
        ).executeInBackground(
            input: fixture.input,
            attachmentReferences: [fixture.reference],
            optimisticMessageID: fixture.optimisticMessageID,
            preTransmissionFailureDisposition: .retainAsNotSent
        )
        await waitUntil { failingService.sendReplyCallCount == 1 }

        // What `OutboundTaskRegistry.closeAdmission` invokes for a preflight
        // entry during account teardown.
        // Revert-check: deleting `!cancellationRelay.stopWasRequested` from
        // the retain branch of `ComposeSendOrchestrator.executeInBackground`
        // leaves a "Not sent" row behind in the account being torn down.
        operation.cancelBeforeTransmission()
        do {
            try await operation.waitForTransmissionAdmission()
            XCTFail("A torn-down preflight must not resolve admission")
        } catch {}
        await operation.task.value

        XCTAssertNil(sendService.fetchMessageSync(byID: fixture.optimisticMessageID))
        XCTAssertEqual(try optimisticMutationRecordCount(in: context), 0)
        XCTAssertFalse(fixture.attachment.isDeleted)
        XCTAssertEqual(fixture.attachment.state, .queued)
        XCTAssertNotEqual(fixture.attachment.message?.id, fixture.optimisticMessageID)
    }

    func testRollbackBeforeTransmission_keepsRollupOfMessageSyncedDuringPreflight() async throws {
        let context: NSManagedObjectContext = viewContext
        let recipient = "synced-during-preflight@example.com"
        let participantHash = calculateParticipantHash(from: [normalizedEmail(recipient)])
        let archivedAt = Date(timeIntervalSince1970: 100)
        let previousMessageDate = Date(timeIntervalSince1970: 50)

        let archivedConversation = ConversationBuilder()
            .withParticipantHash(participantHash)
            .withDisplayName("Archived Thread")
            .withSnippet("Previous received message")
            .withLastMessageDate(previousMessageDate)
            .hasInboxMessages(false)
            .archivedOn(archivedAt)
            .setHidden()
            .build(in: context)
        let nonInboxLabel = LabelBuilder()
            .withId("CATEGORY_PERSONAL")
            .withName("Personal")
            .build(in: context)
        let previousMessage = MessageBuilder()
            .withId("previous-before-preflight")
            .withDate(previousMessageDate)
            .withSnippet("Previous received message")
            .inConversation(archivedConversation)
            .build(in: context)
        previousMessage.addToLabels(nonInboxLabel)
        try saveViewContext()

        let handle = try await sendService.createOptimisticMessage(
            to: [recipient],
            body: "Fails before transmission",
            optimisticConversation: .participantHash(participantHash)
        )
        let optimisticMessage = try XCTUnwrap(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        // Sync lands during a slow preflight. Gmail's internalDate predates the
        // tap, so the message never counted as newer than the optimistic one.
        let syncedDate = optimisticMessage.internalDate.addingTimeInterval(-1)
        let syncedMessage = MessageBuilder()
            .withId("synced-during-preflight")
            .withDate(syncedDate)
            .withSnippet("Arrived during preflight")
            .inConversation(archivedConversation)
            .build(in: context)
        syncedMessage.addToLabels(nonInboxLabel)
        try saveViewContext()

        sendService.rollbackOptimisticMessageBeforeTransmission(
            byID: handle.optimisticMessageID,
            fallbackAttachmentReferences: []
        )

        XCTAssertNil(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        // Revert-check: dropping `!Self.remainingMessagesDetermineRollup(...)`
        // from `finalizeOptimisticFailureCleanup` writes the pre-send snapshot
        // back over the recompute: the previous message's date and snippet.
        XCTAssertEqual(archivedConversation.lastMessageDate, syncedDate)
        XCTAssertEqual(archivedConversation.snippet, syncedMessage.conversationPreviewText)
        // No remaining message is newer than the failed send, so the pre-send
        // archive comes back, and the send never claimed inbox presence.
        XCTAssertEqual(archivedConversation.archivedAt, archivedAt)
        XCTAssertTrue(archivedConversation.hidden)
        XCTAssertFalse(archivedConversation.hasInbox)
        XCTAssertEqual(archivedConversation.displayName, "Archived Thread")
    }

    func testRollbackBeforeTransmission_keepsArchiveTheUserMadeDuringPreflight() async throws {
        let context: NSManagedObjectContext = viewContext
        let fixture = try await makePreflightReplyFixture(attachmentID: "local_archive_during_preflight")
        let conversation = try XCTUnwrap(
            sendService.fetchMessageSync(byID: fixture.optimisticMessageID)?.conversation
        )
        XCTAssertNil(conversation.archivedAt)
        // The chat composer released at optimistic persistence, so the user
        // can archive the chat (menu or list) while the reply is in preflight.
        let userArchivedAt = Date()
        conversation.archivedAt = userArchivedAt
        conversation.hasInbox = false
        try saveViewContext()

        // A pre-barrier cancellation (background expiry, say) rolls back.
        let outcome = sendService.rollbackOptimisticMessageBeforeTransmission(
            byID: fixture.optimisticMessageID,
            fallbackAttachmentReferences: [fixture.reference]
        )

        XCTAssertEqual(outcome, .rolledBack)
        XCTAssertNil(sendService.fetchMessageSync(byID: fixture.optimisticMessageID))
        // Revert-check: dropping `&& archiveStateIsOptimisticOnly` from
        // `restoreArchiveState:` in `finalizeOptimisticFailureCleanup` writes
        // the pre-send `archivedAt = nil` back, and the chat reappears in the
        // inbox list.
        XCTAssertEqual(conversation.archivedAt, userArchivedAt)
        XCTAssertFalse(conversation.hasInbox)
        XCTAssertEqual(try optimisticMutationRecordCount(in: context), 0)
    }

    func testPreBarrierRollback_whenDraftCannotBeWritten_retainsNotSentAndResolvesAdmission() async throws {
        let context: NSManagedObjectContext = viewContext
        let fixture = try await makePreflightReplyFixture(attachmentID: "local_undecodable_envelope")
        let record = try XCTUnwrap(optimisticMutationRecord(in: context, id: fixture.optimisticMessageID))
        record.replyEnvelopeData = Data("not an envelope".utf8)
        try saveViewContext()
        // Cancellation always takes the rollback path, whatever the request's
        // disposition.
        let failingService = PreBarrierFailingSendService(
            base: sendService,
            failure: .immediately(CancellationError())
        )

        let operation = ComposeSendOrchestrator(
            sendService: failingService,
            syncPerformer: NoOpIncrementalSyncPerformer()
        ).executeInBackground(
            input: fixture.input,
            attachmentReferences: [fixture.reference],
            optimisticMessageID: fixture.optimisticMessageID,
            preTransmissionFailureDisposition: .retainAsNotSent
        )

        // The rollback could not hand the content back through a draft, so
        // it kept the bubble. Admission must not fail, or the chat composer
        // would restore the same text the "Not sent" bubble still shows.
        // Revert-check: making `handleDefiniteFailure` call
        // `admission.fail(error)` regardless of the rollback's
        // `PreTransmissionRollbackOutcome` throws here.
        try await operation.waitForTransmissionAdmission()
        await operation.task.value

        let retained = try XCTUnwrap(sendService.fetchMessageSync(byID: fixture.optimisticMessageID))
        XCTAssertEqual(OutboundSendDeliveryState.resolve(for: retained), .notSent)
        XCTAssertNil(try ChatReplyDraftStore(context: context).fetch(conversationID: fixture.conversationID))
        XCTAssertEqual(fixture.attachment.message?.id, fixture.optimisticMessageID)
        XCTAssertNil(fixture.attachment.replyDraft)
    }

    func testPreBarrierRollback_whileAnotherReplyOfTheChatIsUnpersisted_keepsTheReplyThroughThatSendsTransaction() async throws {
        let context: NSManagedObjectContext = viewContext
        let fixture = try await makePreflightReplyFixture(attachmentID: "local_rollback_while_held")
        let conversation = try XCTUnwrap(
            sendService.fetchMessageSync(byID: fixture.optimisticMessageID)?.conversation
        )
        // A cancellation before the barrier with no recorded cause rolls a
        // chat reply back.
        let failingService = PreBarrierFailingSendService(
            base: sendService,
            failure: .immediately(CancellationError())
        )

        // Another reply of the chat is unpersisted when the rollback would be
        // made (`ChatReplyComposerDirectory.hasUnpersistedSend(for:besides:)`).
        let operation = ComposeSendOrchestrator(
            sendService: failingService,
            syncPerformer: NoOpIncrementalSyncPerformer()
        ).executeInBackground(
            input: fixture.input,
            attachmentReferences: [fixture.reference],
            optimisticMessageID: fixture.optimisticMessageID,
            preTransmissionFailureDisposition: .retainAsNotSent,
            storedReplyDraftIsHeld: { true }
        )
        let admitted = await (try? operation.waitForTransmissionAdmission()) != nil
        await operation.task.value

        // That other reply now persists: its optimistic transaction removes
        // the conversation's stored draft whole (`ChatReplyDraftStore.remove`).
        let metadata = try XCTUnwrap(fixture.input.replyMetadata)
        _ = try await sendService.createOptimisticMessage(
            to: metadata.recipientEmails,
            body: "The other reply",
            subject: metadata.subject,
            threadId: metadata.threadId,
            optimisticConversation: .existingConversation(.init(objectID: conversation.objectID)),
            replyMetadata: metadata
        )

        // Revert-check: making `handleDefiniteFailure` in
        // `ComposeSendOrchestrator` ignore `storedReplyDraftIsHeld` rolls the
        // reply back: admission fails, the rollback deletes the message and
        // writes the reply into the stored draft, and the other send's
        // transaction removes that. Neither store holds it any more: the
        // draft is gone either way, and the message is what is left.
        XCTAssertTrue(admitted)
        XCTAssertNil(try ChatReplyDraftStore(context: context).fetch(conversationID: fixture.conversationID))
        let retained = try XCTUnwrap(sendService.fetchMessageSync(byID: fixture.optimisticMessageID))
        XCTAssertEqual(retained.bodyText, "Reply that never left")
        XCTAssertEqual(OutboundSendDeliveryState.resolve(for: retained), .notSent)
        XCTAssertEqual(fixture.attachment.message?.id, fixture.optimisticMessageID)
        XCTAssertNil(fixture.attachment.replyDraft)
        // A cancellation has no reason the user can act on.
        XCTAssertNil(try optimisticMutationRecord(in: context, id: fixture.optimisticMessageID)?.failureReason)
    }

    private struct PreflightReplyFixture {
        let conversationID: UUID
        let attachment: Attachment
        let reference: LocalAttachmentReference
        let optimisticMessageID: String
        let input: ComposeSendOrchestrator.SendInput
    }

    /// A durable optimistic chat reply (with its recovery envelope and one
    /// uploading attachment) whose background send has not started.
    private func makePreflightReplyFixture(attachmentID: String) async throws -> PreflightReplyFixture {
        let context: NSManagedObjectContext = viewContext
        let conversation = ConversationBuilder()
            .withDisplayName("Friend")
            .visible()
            .recentlyActive()
            .build(in: context)
        let attachment = AttachmentBuilder()
            .withId(attachmentID)
            .asImage()
            .queued()
            .withLocalURL("Attachments/\(attachmentID).jpg")
            .withPreviewURL("Previews/\(attachmentID).jpg")
            .build(in: context)
        try saveViewContext()
        let attachmentContexts = try OutboundAttachmentContextBuilder(viewContext: context)
            .buildSendAttachments(from: [attachment])
        let metadata = OutboundMessageRequest.ReplyMetadata(
            recipientEmails: ["friend@example.com"],
            fromEmail: "me@example.com",
            fromName: "Me",
            subject: "Re: Plans",
            threadId: "plans-thread",
            inReplyTo: "<plans@example.com>",
            references: ["<plans@example.com>"],
            originalMessage: nil
        )
        let handle = try await sendService.createOptimisticMessage(
            to: metadata.recipientEmails,
            body: "Reply that never left",
            subject: metadata.subject,
            threadId: metadata.threadId,
            attachments: attachmentContexts,
            optimisticConversation: .existingConversation(.init(objectID: conversation.objectID)),
            replyMetadata: metadata
        )
        let reference = attachmentContexts[0].localAttachmentReference
        sendService.markAttachmentsAsUploading(references: [reference])
        XCTAssertNotNil(try optimisticMutationRecord(in: context, id: handle.optimisticMessageID)?.replyEnvelopeData)
        return PreflightReplyFixture(
            conversationID: conversation.id,
            attachment: attachment,
            reference: reference,
            optimisticMessageID: handle.optimisticMessageID,
            input: ComposeSendOrchestrator.SendInput(
                recipientEmails: metadata.recipientEmails,
                body: "Reply that never left",
                htmlBody: nil,
                subject: metadata.subject,
                attachmentInfos: attachmentContexts.map(\.info),
                inlineAttachmentInfos: [],
                replyMetadata: metadata
            )
        )
    }

    /// Polls `condition` until it holds or `timeout` elapses. The condition is
    /// checked before the deadline on every pass, so a main-thread stall longer
    /// than the timeout cannot fail a condition that came true during the stall.
    private func waitUntil(
        timeout: TimeInterval = 2.0,
        pollIntervalNanoseconds: UInt64 = 10_000_000,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @escaping () async -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while await !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for condition", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
    }

    /// Saves the suite's main-queue context directly; the test body is
    /// already on its queue. `TestCoreDataStack.saveViewContext()` would save
    /// the stack's private-queue context instead (see the type comment).
    private func saveViewContext() throws {
        guard viewContext.hasChanges else { return }
        try viewContext.save()
    }

    private func conversationCount(in context: NSManagedObjectContext) throws -> Int {
        let request = Conversation.fetchRequest()
        request.includesPendingChanges = true
        return try context.count(for: request)
    }

    private func optimisticMutationRecordCount(in context: NSManagedObjectContext) throws -> Int {
        let request = OutboundSendMutationRecord.fetchRequest()
        request.includesPendingChanges = true
        return try context.count(for: request)
    }

    private func optimisticMutationRecord(
        in context: NSManagedObjectContext,
        id: String
    ) throws -> OutboundSendMutationRecord? {
        let request = OutboundSendMutationRecord.fetchRequest()
        request.predicate = NSPredicate(format: "id == %@", id)
        request.fetchLimit = 1
        request.includesPendingChanges = true
        return try context.fetch(request).first
    }

    private func messageCount(in context: NSManagedObjectContext) throws -> Int {
        let request = Message.fetchRequest()
        request.includesPendingChanges = true
        return try context.count(for: request)
    }

    private struct DurableMessageState {
        let listId: String?
        let conversationID: UUID?
        let conversationListId: String?
    }

    private struct DurableMutationState {
        let remoteCommittedMessageId: String?
        let remoteCommittedThreadId: String?
    }

    private struct DurableAttachmentState {
        let localURL: String?
        let previewURL: String?
        let readableLocalURL: String?
        let readablePreviewURL: String?
        let state: Attachment.State
    }

    private func durableMutationRecordCount() throws -> Int {
        let verificationContext = coreDataStack.newBackgroundContext()
        return try verificationContext.performAndWait {
            let request = OutboundSendMutationRecord.fetchRequest()
            request.includesPendingChanges = false
            return try verificationContext.count(for: request)
        }
    }

    private func durableMutationState(id: String) throws -> DurableMutationState? {
        let verificationContext = coreDataStack.newBackgroundContext()
        return try verificationContext.performAndWait {
            let request = OutboundSendMutationRecord.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", id)
            request.fetchLimit = 1
            request.includesPendingChanges = false
            guard let record = try verificationContext.fetch(request).first else {
                return nil
            }
            return DurableMutationState(
                remoteCommittedMessageId: record.remoteCommittedMessageId,
                remoteCommittedThreadId: record.remoteCommittedThreadId
            )
        }
    }

    private func durableAdmittedAt(id: String) throws -> Date? {
        let verificationContext = coreDataStack.newBackgroundContext()
        return try verificationContext.performAndWait {
            let request = OutboundSendMutationRecord.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", id)
            request.fetchLimit = 1
            return try verificationContext.fetch(request).first?.admittedAt
        }
    }

    private func backdateAdmission(id: String, by interval: TimeInterval) throws {
        let writeContext = coreDataStack.newBackgroundContext()
        try writeContext.performAndWait {
            let request = OutboundSendMutationRecord.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", id)
            for record in try writeContext.fetch(request) {
                record.admittedAt = record.admittedAt?.addingTimeInterval(-interval)
            }
            try writeContext.save()
        }
    }

    private func durableMessageState(id: String) throws -> DurableMessageState? {
        let verificationContext = coreDataStack.newBackgroundContext()
        return try verificationContext.performAndWait {
            let request = Message.fetchRequest()
            request.predicate = MessagePredicates.id(id)
            request.fetchLimit = 1
            request.relationshipKeyPathsForPrefetching = ["conversation"]
            guard let message = try verificationContext.fetch(request).first else {
                return nil
            }
            return DurableMessageState(
                listId: message.listId,
                conversationID: message.conversation?.id,
                conversationListId: message.conversation?.listId
            )
        }
    }

    private func durableMessageCount(id: String) throws -> Int {
        let verificationContext = coreDataStack.newBackgroundContext()
        return try verificationContext.performAndWait {
            let request = Message.fetchRequest()
            request.predicate = MessagePredicates.id(id)
            request.includesPendingChanges = false
            return try verificationContext.count(for: request)
        }
    }

    private func durableAttachmentState(
        messageID: String,
        attachmentID: String
    ) throws -> DurableAttachmentState? {
        let verificationContext = coreDataStack.newBackgroundContext()
        return try verificationContext.performAndWait {
            let request = Message.fetchRequest()
            request.predicate = MessagePredicates.id(messageID)
            request.fetchLimit = 1
            request.relationshipKeyPathsForPrefetching = ["attachments"]
            guard let message = try verificationContext.fetch(request).first,
                  let attachment = message.attachmentsArray.first(where: {
                      $0.id == attachmentID
                  }) else {
                return nil
            }
            return DurableAttachmentState(
                localURL: attachment.localURL,
                previewURL: attachment.previewURL,
                readableLocalURL: attachment.readableLocalURLValue,
                readablePreviewURL: attachment.readablePreviewURLValue,
                state: attachment.state
            )
        }
    }

    private func durableAttachmentCount(id: String) throws -> Int {
        let verificationContext = coreDataStack.newBackgroundContext()
        return try verificationContext.performAndWait {
            let request = Attachment.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", id)
            request.includesPendingChanges = false
            return try verificationContext.count(for: request)
        }
    }

    private func makeHeaderlessSentMessage(
        id: String,
        threadId: String,
        messageId: String? = nil
    ) -> ProcessedMessage {
        var headers = ProcessedHeaders()
        headers.subject = "Re: List topic"
        headers.from = "Me <me@example.com>"
        headers.to = [
            EmailAddress(email: "post@list.example.com", displayName: nil)
        ]
        headers.isFromMe = true
        headers.listId = nil
        headers.messageId = messageId

        var processedMessage = ProcessedMessage()
        processedMessage.id = id
        processedMessage.gmThreadId = threadId
        processedMessage.snippet = "Committed list reply"
        processedMessage.cleanedSnippet = "Committed list reply"
        processedMessage.chatPreviewText = "Committed list reply"
        processedMessage.internalDate = Date(timeIntervalSince1970: 1_700_000_000)
        processedMessage.headers = headers
        processedMessage.plainTextBody = "Committed list reply"
        processedMessage.labelIds = ["SENT"]
        return processedMessage
    }
}

@MainActor
private final class NoOpIncrementalSyncPerformer: IncrementalSyncPerforming {
    func performIncrementalSync() async throws {}
}

private actor InFlightSendGate {
    private var started = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func waitUntilReleased() async {
        started = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }

        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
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

private final class InFlightComposeSendService: ComposeSendServicing, @unchecked Sendable {
    private let base: GmailSendService
    private let gate: InFlightSendGate
    private let lock = NSLock()
    private var _sendCallCount = 0

    init(base: GmailSendService, gate: InFlightSendGate) {
        self.base = base
        self.gate = gate
    }

    var sendCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _sendCallCount
    }

    @MainActor
    func markAttachmentsAsUploaded(references: [LocalAttachmentReference]) {
        base.markAttachmentsAsUploaded(references: references)
    }

    func sendReply(
        to recipients: [String],
        fromEmail: String?,
        fromName: String?,
        body: String,
        subject: String,
        threadId: String,
        inReplyTo: String?,
        references: [String],
        originalMessage: QuotedMessage?,
        attachmentInfos: [GmailSendService.AttachmentInfo],
        messageId: String,
        beforeTransmission: @Sendable () async throws -> Void
    ) async throws -> GmailSendService.SendResult {
        try await beforeTransmission()
        await waitForResponse()
        return .init(messageId: "gated-sent-id", threadId: threadId)
    }

    func sendNew(
        to recipients: [String],
        body: String,
        htmlBody: String?,
        subject: String?,
        attachmentInfos: [GmailSendService.AttachmentInfo],
        inlineAttachmentInfos: [GmailSendService.AttachmentInfo],
        messageId: String,
        beforeTransmission: @Sendable () async throws -> Void
    ) async throws -> GmailSendService.SendResult {
        try await beforeTransmission()
        await waitForResponse()
        return .init(messageId: "gated-sent-id", threadId: "gated-thread-id")
    }

    @MainActor
    func remoteCommittedSendResult(optimisticMessageID: String) -> GmailSendService.SendResult? {
        base.remoteCommittedSendResult(optimisticMessageID: optimisticMessageID)
    }

    @MainActor
    func persistOptimisticMessageBeforeTransmission(optimisticMessageID: String) throws {
        try base.persistOptimisticMessageBeforeTransmission(
            optimisticMessageID: optimisticMessageID
        )
    }

    @MainActor
    func recordRemoteSendAdmission(optimisticMessageID: String) throws {
        try base.recordRemoteSendAdmission(optimisticMessageID: optimisticMessageID)
    }

    @MainActor
    func recordAmbiguousRemoteSend(optimisticMessageID: String) throws {
        try base.recordAmbiguousRemoteSend(optimisticMessageID: optimisticMessageID)
    }

    @MainActor
    func recordRemoteCommittedSend(
        optimisticMessageID: String,
        result: GmailSendService.SendResult
    ) throws {
        try base.recordRemoteCommittedSend(
            optimisticMessageID: optimisticMessageID,
            result: result
        )
    }

    @MainActor
    func reconcileRemoteCommittedSend(
        optimisticMessageID: String,
        result: GmailSendService.SendResult
    ) throws -> Bool {
        try base.reconcileRemoteCommittedSend(
            optimisticMessageID: optimisticMessageID,
            result: result
        )
    }

    @MainActor
    func rollbackOptimisticMessageBeforeTransmission(
        byID messageID: String,
        fallbackAttachmentReferences: [LocalAttachmentReference]
    ) -> PreTransmissionRollbackOutcome {
        base.rollbackOptimisticMessageBeforeTransmission(
            byID: messageID,
            fallbackAttachmentReferences: fallbackAttachmentReferences
        )
    }

    @MainActor
    func retainDefinitelyUnsentOptimisticMessage(
        byID messageID: String,
        fallbackAttachmentReferences: [LocalAttachmentReference]
    ) {
        base.retainDefinitelyUnsentOptimisticMessage(
            byID: messageID,
            fallbackAttachmentReferences: fallbackAttachmentReferences
        )
    }

    private func waitForResponse() async {
        recordSendStarted()
        await gate.waitUntilReleased()
    }

    private func recordSendStarted() {
        lock.lock()
        _sendCallCount += 1
        lock.unlock()
    }
}

/// Forwards every durable-state call to a real `GmailSendService` but fails
/// `sendReply` before ever invoking `beforeTransmission`, the way a failed
/// token refresh or attachment read does.
///
/// `@unchecked Sendable`: the call count is guarded by `lock`; `base` and
/// `failure` are immutable.
private final class PreBarrierFailingSendService: ComposeSendServicing, @unchecked Sendable {
    enum Failure {
        case immediately(Error)
        /// Suspends until the worker is cancelled, then throws this error
        /// instead of `CancellationError`.
        case whenCancelled(Error)
    }

    private let base: GmailSendService
    private let failure: Failure
    private let lock = NSLock()
    private var _sendReplyCallCount = 0

    init(base: GmailSendService, failure: Failure) {
        self.base = base
        self.failure = failure
    }

    var sendReplyCallCount: Int {
        lock.withLock { _sendReplyCallCount }
    }

    @MainActor
    func markAttachmentsAsUploaded(references: [LocalAttachmentReference]) {
        base.markAttachmentsAsUploaded(references: references)
    }

    func sendReply(
        to recipients: [String],
        fromEmail: String?,
        fromName: String?,
        body: String,
        subject: String,
        threadId: String,
        inReplyTo: String?,
        references: [String],
        originalMessage: QuotedMessage?,
        attachmentInfos: [GmailSendService.AttachmentInfo],
        messageId: String,
        beforeTransmission: @Sendable () async throws -> Void
    ) async throws -> GmailSendService.SendResult {
        lock.withLock { _sendReplyCallCount += 1 }
        switch failure {
        case .immediately(let error):
            throw error
        case .whenCancelled(let error):
            do {
                try await Task.sleep(nanoseconds: 30_000_000_000)
            } catch {}
            throw error
        }
    }

    func sendNew(
        to recipients: [String],
        body: String,
        htmlBody: String?,
        subject: String?,
        attachmentInfos: [GmailSendService.AttachmentInfo],
        inlineAttachmentInfos: [GmailSendService.AttachmentInfo],
        messageId: String,
        beforeTransmission: @Sendable () async throws -> Void
    ) async throws -> GmailSendService.SendResult {
        throw GmailSendService.SendError.apiError("Unexpected new-message send")
    }

    @MainActor
    func recordSendFailureReason(optimisticMessageID: String, reason: String) {
        base.recordSendFailureReason(optimisticMessageID: optimisticMessageID, reason: reason)
    }

    @MainActor
    func remoteCommittedSendResult(optimisticMessageID: String) -> GmailSendService.SendResult? {
        base.remoteCommittedSendResult(optimisticMessageID: optimisticMessageID)
    }

    @MainActor
    func persistOptimisticMessageBeforeTransmission(optimisticMessageID: String) throws {
        try base.persistOptimisticMessageBeforeTransmission(optimisticMessageID: optimisticMessageID)
    }

    @MainActor
    func recordRemoteSendAdmission(optimisticMessageID: String) throws {
        try base.recordRemoteSendAdmission(optimisticMessageID: optimisticMessageID)
    }

    @MainActor
    func recordAmbiguousRemoteSend(optimisticMessageID: String) throws {
        try base.recordAmbiguousRemoteSend(optimisticMessageID: optimisticMessageID)
    }

    @MainActor
    func recordRemoteCommittedSend(
        optimisticMessageID: String,
        result: GmailSendService.SendResult
    ) throws {
        try base.recordRemoteCommittedSend(optimisticMessageID: optimisticMessageID, result: result)
    }

    @MainActor
    func reconcileRemoteCommittedSend(
        optimisticMessageID: String,
        result: GmailSendService.SendResult
    ) throws -> Bool {
        try base.reconcileRemoteCommittedSend(optimisticMessageID: optimisticMessageID, result: result)
    }

    @MainActor
    func rollbackOptimisticMessageBeforeTransmission(
        byID messageID: String,
        fallbackAttachmentReferences: [LocalAttachmentReference]
    ) -> PreTransmissionRollbackOutcome {
        base.rollbackOptimisticMessageBeforeTransmission(
            byID: messageID,
            fallbackAttachmentReferences: fallbackAttachmentReferences
        )
    }

    @MainActor
    func retainDefinitelyUnsentOptimisticMessage(
        byID messageID: String,
        fallbackAttachmentReferences: [LocalAttachmentReference]
    ) {
        base.retainDefinitelyUnsentOptimisticMessage(
            byID: messageID,
            fallbackAttachmentReferences: fallbackAttachmentReferences
        )
    }
}

private final class StubRemoteSentMessageProcessor: MessageProcessor, @unchecked Sendable {
    private let processedMessage: ProcessedMessage

    init(processedMessage: ProcessedMessage) {
        self.processedMessage = processedMessage
    }

    override func processGmailMessage(
        _ gmailMessage: GmailMessage,
        myAliases: Set<String>,
        sendAsAliases: [SendAsAlias] = []
    ) async -> ProcessedMessage? {
        processedMessage
    }
}

// MARK: - A graph the off-main writer made

/// Each outcome after an optimistic send's creation, on a graph the off-main writer made
/// (architecture review 2026-11, concurrency-model#3 step 3, Part B): the reply here is text
/// only, to a stored conversation, with nothing unsaved in the view context, so
/// `OptimisticSendWriteRoutePolicy` sends it to the writer, and each test checks it did. The
/// writer merges its save into the view context before the handle returns, so what follows
/// works on the view context's rows as after today's save. The outcomes already on such a graph
/// elsewhere in this suite: the sync echo's replacement
/// (`testSyncEchoConsumesMutationBeforeAPIResponse_successIsIdempotent`,
/// `testAPICommitAfterSyncStagesConsumptionBeforeSaveConvergesAtomically`) and a post-barrier
/// ambiguity (`testProductionServerAmbiguity_coldRecoveryRetainsOptimisticSendWithoutRetry`).
extension GmailSendServiceOptimisticFailureTests {
    func testWriterGraph_preBarrierFailure_retainAsNotSent_keepsTheNotSentBubbleWithoutADraft() async throws {
        let fixture = try await makeWriterTextReplyFixture()
        let failure = GmailSendService.SendError.apiError("Token refresh failed")
        let failingService = PreBarrierFailingSendService(base: sendService, failure: .immediately(failure))

        let operation = ComposeSendOrchestrator(
            sendService: failingService,
            syncPerformer: NoOpIncrementalSyncPerformer()
        ).executeInBackground(
            input: fixture.input,
            attachmentReferences: [],
            optimisticMessageID: fixture.optimisticMessageID,
            preTransmissionFailureDisposition: .retainAsNotSent
        )
        try await operation.waitForTransmissionAdmission()
        await operation.task.value

        XCTAssertEqual(failingService.sendReplyCallCount, 1)
        let retained = try XCTUnwrap(sendService.fetchMessageSync(byID: fixture.optimisticMessageID))
        XCTAssertEqual(retained.bodyText, "Reply that never left")
        XCTAssertEqual(OutboundSendDeliveryState.resolve(for: retained), .notSent)
        let record = try XCTUnwrap(optimisticMutationRecord(in: viewContext, id: fixture.optimisticMessageID))
        XCTAssertEqual(record.remoteCommittedMessageId, OutboundSendRemoteState.notSentMessageID)
        XCTAssertNil(try ChatReplyDraftStore(context: viewContext).fetch(conversationID: fixture.conversationID))
    }

    /// `.rollBackToComposer`'s own step: the message leaves, and the reply goes back into the
    /// draft slot through `saveMergingUnsentReply`, in one save.
    func testWriterGraph_rollbackBeforeTransmission_deletesTheMessageAndMergesTheReplyIntoTheDraft() async throws {
        let fixture = try await makeWriterTextReplyFixture()

        let outcome = sendService.rollbackOptimisticMessageBeforeTransmission(
            byID: fixture.optimisticMessageID,
            fallbackAttachmentReferences: []
        )

        XCTAssertEqual(outcome, .rolledBack)
        XCTAssertNil(sendService.fetchMessageSync(byID: fixture.optimisticMessageID))
        XCTAssertEqual(try optimisticMutationRecordCount(in: viewContext), 0)
        let draft = try XCTUnwrap(ChatReplyDraftStore(context: viewContext).load(conversationID: fixture.conversationID))
        XCTAssertEqual(draft.0.text, "Reply that never left")
        XCTAssertFalse(viewContext.hasChanges)
    }

    /// `archiveStateIsOptimisticOnly`: an archive the user made during preflight survives the
    /// rollback of a writer-made graph.
    func testWriterGraph_rollbackBeforeTransmission_keepsArchiveTheUserMadeDuringPreflight() async throws {
        let fixture = try await makeWriterTextReplyFixture()
        let conversation = try XCTUnwrap(
            sendService.fetchMessageSync(byID: fixture.optimisticMessageID)?.conversation
        )
        XCTAssertNil(conversation.archivedAt)
        let userArchivedAt = Date()
        conversation.archivedAt = userArchivedAt
        conversation.hasInbox = false
        try saveViewContext()

        let outcome = sendService.rollbackOptimisticMessageBeforeTransmission(
            byID: fixture.optimisticMessageID,
            fallbackAttachmentReferences: []
        )

        XCTAssertEqual(outcome, .rolledBack)
        XCTAssertNil(sendService.fetchMessageSync(byID: fixture.optimisticMessageID))
        XCTAssertEqual(conversation.archivedAt, userArchivedAt)
        XCTAssertFalse(conversation.hasInbox)
        XCTAssertEqual(try optimisticMutationRecordCount(in: viewContext), 0)
    }

    /// `PreTransmissionRollbackOutcome.retainedAsNotSent`: a rollback that cannot write the draft
    /// keeps the bubble, and admission still succeeds.
    func testWriterGraph_rollbackWhoseDraftCannotBeWritten_retainsNotSentAndResolvesAdmission() async throws {
        let fixture = try await makeWriterTextReplyFixture()
        let record = try XCTUnwrap(optimisticMutationRecord(in: viewContext, id: fixture.optimisticMessageID))
        record.replyEnvelopeData = Data("not an envelope".utf8)
        try saveViewContext()
        let failingService = PreBarrierFailingSendService(
            base: sendService,
            failure: .immediately(CancellationError())
        )

        let operation = ComposeSendOrchestrator(
            sendService: failingService,
            syncPerformer: NoOpIncrementalSyncPerformer()
        ).executeInBackground(
            input: fixture.input,
            attachmentReferences: [],
            optimisticMessageID: fixture.optimisticMessageID,
            preTransmissionFailureDisposition: .retainAsNotSent
        )
        try await operation.waitForTransmissionAdmission()
        await operation.task.value

        let retained = try XCTUnwrap(sendService.fetchMessageSync(byID: fixture.optimisticMessageID))
        XCTAssertEqual(OutboundSendDeliveryState.resolve(for: retained), .notSent)
        XCTAssertNil(try ChatReplyDraftStore(context: viewContext).fetch(conversationID: fixture.conversationID))
    }

    /// A definite rejection after the barrier keeps the graph as "Not sent".
    func testWriterGraph_postBarrierDefiniteRejection_retainsNotSent() async throws {
        let fixture = try await makeWriterTextReplyFixture()
        try sendService.recordRemoteSendAdmission(optimisticMessageID: fixture.optimisticMessageID)

        sendService.retainDefinitelyUnsentOptimisticMessage(
            byID: fixture.optimisticMessageID,
            fallbackAttachmentReferences: []
        )

        let retained = try XCTUnwrap(sendService.fetchMessageSync(byID: fixture.optimisticMessageID))
        XCTAssertEqual(retained.bodyText, "Reply that never left")
        XCTAssertEqual(OutboundSendDeliveryState.resolve(for: retained), .notSent)
        XCTAssertNotNil(try optimisticMutationRecord(in: viewContext, id: fixture.optimisticMessageID))
    }

    /// An ambiguous end after the barrier keeps the graph as "Delivery unknown", with no retry.
    func testWriterGraph_postBarrierAmbiguity_isDeliveryUnknown() async throws {
        let fixture = try await makeWriterTextReplyFixture()
        try sendService.recordRemoteSendAdmission(optimisticMessageID: fixture.optimisticMessageID)

        try sendService.recordAmbiguousRemoteSend(optimisticMessageID: fixture.optimisticMessageID)

        let retained = try XCTUnwrap(sendService.fetchMessageSync(byID: fixture.optimisticMessageID))
        XCTAssertEqual(OutboundSendDeliveryState.resolve(for: retained), .deliveryUnknown)
        XCTAssertNotNil(try optimisticMutationRecord(in: viewContext, id: fixture.optimisticMessageID))
    }

    private struct WriterTextReplyFixture {
        let conversationID: UUID
        let optimisticMessageID: String
        let input: ComposeSendOrchestrator.SendInput
    }

    /// A durable optimistic chat reply, text only, to a stored conversation, which the writer
    /// made.
    private func makeWriterTextReplyFixture() async throws -> WriterTextReplyFixture {
        let conversation = ConversationBuilder()
            .withDisplayName("Friend")
            .visible()
            .recentlyActive()
            .build(in: viewContext)
        try saveViewContext()
        let metadata = OutboundMessageRequest.ReplyMetadata(
            recipientEmails: ["friend@example.com"],
            fromEmail: "me@example.com",
            fromName: "Me",
            subject: "Re: Plans",
            threadId: "plans-thread",
            inReplyTo: "<plans@example.com>",
            references: ["<plans@example.com>"],
            originalMessage: nil
        )
        let handle = try await sendService.createOptimisticMessage(
            to: metadata.recipientEmails,
            body: "Reply that never left",
            subject: metadata.subject,
            threadId: metadata.threadId,
            optimisticConversation: .existingConversation(.init(objectID: conversation.objectID)),
            replyMetadata: metadata
        )
        XCTAssertEqual(writeRoutes.routes, [.offMainWriter], "The fixture's graph is the writer's")
        XCTAssertFalse(viewContext.hasChanges)
        XCTAssertNotNil(try optimisticMutationRecord(in: viewContext, id: handle.optimisticMessageID)?.replyEnvelopeData)
        return WriterTextReplyFixture(
            conversationID: conversation.id,
            optimisticMessageID: handle.optimisticMessageID,
            input: ComposeSendOrchestrator.SendInput(
                recipientEmails: metadata.recipientEmails,
                body: "Reply that never left",
                htmlBody: nil,
                subject: metadata.subject,
                attachmentInfos: [],
                inlineAttachmentInfos: [],
                replyMetadata: metadata
            )
        )
    }
}
