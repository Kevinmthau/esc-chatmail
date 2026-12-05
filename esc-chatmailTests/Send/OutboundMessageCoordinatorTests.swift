import XCTest
import CoreData
@testable import esc_chatmail

/// Every fixture, save, and assertion goes through the suite's `viewContext`, a
/// main-queue context from `TestCoreDataStack.makeMainQueueViewContext()`,
/// never `coreDataStack.viewContext`, which is private-queue.
/// `OutboundReplyContextBuilder`, `OutboundAttachmentContextBuilder`, and
/// `MockOutboundMessageSendService` read and write their context directly from
/// the main actor, which is on-queue only for a main-queue context. See that
/// helper for what the private-queue shape races. The `Dependencies` built on
/// `CoreDataStack(persistentContainerForTesting:)` keep that stack's own
/// main-queue context.
///
/// HONEST SCOPE: no test here can reproduce that race on demand. With
/// `-com.apple.CoreData.ConcurrencyDebug 1` the old shape traps and this shape
/// runs clean.
@MainActor
final class OutboundMessageCoordinatorTests: XCTestCase {
    private final class QuoteApprovalCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.lock(); count += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    }
    private var coreDataStack: TestCoreDataStack!
    private var viewContext: NSManagedObjectContext!
    private var htmlContentHandler: HTMLContentHandler!
    private var outboundTaskRegistry: OutboundTaskRegistry!

    func testChatReplyKeepsPreparedQuoteAcrossOptimisticTargetChangeAndConnectivityWait() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let auth = makeTestAuthSession(userEmail: "me@example.com")
        let handler = HTMLContentHandler(messagesDirectory: directory)
        let counter = QuoteApprovalCounter()
        let loader = HTMLContentLoader(contentHandler: handler, onReplyQuoteApproval: { counter.increment() })
        let builder = OutboundReplyContextBuilder(viewContext: viewContext, replyMetadataBuilder: ReplyMetadataBuilder(authSession: auth), replyHTMLContentLoader: loader, loadUserAliases: { [] })
        let service = MockOutboundMessageSendService(context: viewContext)
        service.afterOptimisticCreation = { try! self.viewContext.save() }
        let monitor = OutboundNetworkPathMonitor(manualPathSatisfied: false)
        let coordinator = OutboundMessageCoordinator(sendService: service, syncPerformer: MockCoordinatorSyncPerformer(), messageFormatBuilder: MessageFormatBuilder(authSession: auth), outboundReplyContextBuilder: builder, mutationTracker: MockOutboundSendMutationTracker(), outboundTaskRegistry: outboundTaskRegistry, sendSequencer: OutboundConversationSendSequencer(), networkPathMonitor: monitor)
        let tokenManager = MockTokenManager()
        let dependencies = Dependencies(coreDataStack: CoreDataStack(persistentContainerForTesting: coreDataStack.persistentContainer), authSession: auth, tokenManager: tokenManager, gmailAPIClient: GmailAPIClient(tokenManager: tokenManager), outboundMessageCoordinator: coordinator)
        let base = chatDependencies(dependencies, context: viewContext)
        let messaging = ChatMessagingDependencies(messageActions: base.messaging.messageActions, outboundMessageCoordinator: coordinator, outboundAttachmentContextBuilder: base.messaging.outboundAttachmentContextBuilder, outboundReplyContextBuilder: builder, composeForwardModeContextBuilder: base.messaging.composeForwardModeContextBuilder)
        let conversation = makeReplyConversation(in: viewContext, friendEmail: "friend@example.com")
        let first = MessageBuilder().withId("synthetic-a-\(UUID().uuidString)").withThreadId("synthetic-thread").withSubject("Plans").withSender(email: "friend@example.com", name: "Friend").withBody("First original").inConversation(conversation).build(in: viewContext)
        let second = MessageBuilder().withId("synthetic-b-\(UUID().uuidString)").withThreadId("synthetic-thread").withSubject("Plans").withSender(email: "friend@example.com", name: "Friend").withBody("Second original").inConversation(conversation).build(in: viewContext)
        first.messageId = "<first@example.com>"
        second.messageId = "<second@example.com>"
        _ = handler.saveHTML("<p>First original</p>", for: first.id)
        _ = handler.saveHTML("<p>Second original</p>", for: second.id)
        try viewContext.obtainPermanentIDs(for: [conversation, first, second])
        try viewContext.save()
        let chat = ChatViewModel(conversation: conversation, chatDependencies: ChatDependencies(session: base.session, content: base.content, messaging: messaging, contacts: base.contacts, storage: base.storage, fullEmailOpener: base.fullEmailOpener))
        chat.replyingTo = first
        chat.composerState.setReplyTextFromField("Reply A")
        for _ in 0..<100 where counter.value < 1 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(counter.value, 1)
        var persisted = false
        let send = Task { await chat.sendReply(onOptimisticMessagePersisted: { _ in persisted = true }) }
        for _ in 0..<200 where !persisted || monitor.suspendedWaiterCount == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(persisted)
        XCTAssertEqual(monitor.suspendedWaiterCount, 1)
        XCTAssertTrue(service.snapshot.sendReplyCalls.isEmpty)
        chat.replyingTo = second
        chat.composerState.setReplyTextFromField("Reply B")
        for _ in 0..<100 where counter.value < 2 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(counter.value, 2)
        monitor.pathDidChange(isSatisfied: true)
        _ = await send.value
        for _ in 0..<200 where service.snapshot.sendReplyCalls.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        let quote = service.snapshot.sendReplyCalls.first?.originalMessage?.originalHTML
        XCTAssertTrue(quote?.contains("First original") == true)
        XCTAssertFalse(quote?.contains("Second original") == true)
        XCTAssertEqual(counter.value, 2, "Sending A must not approve it again after B is prepared")
        chat.composerDidDisappear()
    }

    override func setUp() {
        super.setUp()
        coreDataStack = TestCoreDataStack()
        viewContext = coreDataStack.makeMainQueueViewContext()
        htmlContentHandler = HTMLContentHandler()
        outboundTaskRegistry = OutboundTaskRegistry(admissionOpen: true)
    }

    override func tearDown() {
        htmlContentHandler = nil
        viewContext = nil
        coreDataStack = nil
        outboundTaskRegistry = nil
        super.tearDown()
    }

    private func chatDependencies(_ dependencies: Dependencies, context: NSManagedObjectContext) -> ChatDependencies {
        let base = dependencies.makeChatDependencies()
        // Draft relationships, conversation fixtures, and imports must share
        // one context, just as they do in the production chat screen.
        return ChatDependencies(
            session: base.session, content: base.content,
            messaging: ChatMessagingDependencies(
                messageActions: base.messaging.messageActions,
                outboundMessageCoordinator: base.messaging.outboundMessageCoordinator,
                outboundAttachmentContextBuilder: OutboundAttachmentContextBuilder(viewContext: context),
                outboundReplyContextBuilder: base.messaging.outboundReplyContextBuilder,
                composeForwardModeContextBuilder: base.messaging.composeForwardModeContextBuilder
            ),
            contacts: base.contacts,
            storage: ChatStorageDependencies(viewContext: context, makeBackgroundContext: base.storage.makeBackgroundContext),
            fullEmailOpener: base.fullEmailOpener
        )
    }

    func testSend_composeNormalizesInputAndRunsSendNew() async throws {
        let sendService = MockOutboundMessageSendService(context: viewContext)
        let syncPerformer = MockCoordinatorSyncPerformer()
        let mutationTracker = MockOutboundSendMutationTracker()
        let coordinator = makeCoordinator(
            sendService: sendService,
            syncPerformer: syncPerformer,
            mutationTracker: mutationTracker
        )
        let completionExpectation = expectation(description: "compose send completes")

        let submission = try await coordinator.send(
            .compose(
                .init(
                    recipientEmails: ["to@example.com"],
                    subject: "",
                    body: "  Hello world  ",
                    attachments: [],
                    optimisticConversation: .participantHash("participant-hash-1")
                )
            ),
            reconciliationHooks: .init(
                onSuccess: { _ in completionExpectation.fulfill() },
                onFailure: nil
            )
        )

        let queuedSubmission = try XCTUnwrap(submission)
        await fulfillment(of: [completionExpectation], timeout: 1.0)

        let snapshot = sendService.snapshot
        XCTAssertEqual(snapshot.createOptimisticCalls.count, 1)
        XCTAssertEqual(snapshot.createOptimisticCalls.first?.recipients, ["to@example.com"])
        XCTAssertEqual(snapshot.createOptimisticCalls.first?.body, "Hello world")
        XCTAssertNil(snapshot.createOptimisticCalls.first?.subject)
        // Compose sends carry no reply metadata; the send service falls back
        // to the session's own From identity for the optimistic message.
        XCTAssertNil(snapshot.createOptimisticCalls.first?.senderEmail)
        XCTAssertNil(snapshot.createOptimisticCalls.first?.senderName)
        XCTAssertEqual(snapshot.createOptimisticCalls.first?.optimisticConversation?.participantHashValue, "participant-hash-1")
        XCTAssertEqual(snapshot.sendNewCalls.count, 1)
        XCTAssertEqual(snapshot.sendNewCalls.first?.body, "Hello world")
        XCTAssertNil(snapshot.sendNewCalls.first?.subject)
        XCTAssertEqual(snapshot.sendReplyCalls.count, 0)
        XCTAssertNotNil(queuedSubmission.conversationReference)
        XCTAssertEqual(
            queuedSubmission.optimisticMessageObjectID,
            snapshot.createdOptimisticMessageObjectIDs.last
        )
        await assertPostSendSyncRanOnce(syncPerformer)
        XCTAssertEqual(mutationTracker.pendingMutationIDs, [queuedSubmission.optimisticMessageID])
        XCTAssertEqual(mutationTracker.trackedConversationReferences, [queuedSubmission.conversationReference])
        XCTAssertEqual(mutationTracker.successfulMutationIDs, [queuedSubmission.optimisticMessageID])
    }

    func testSend_replyBuildsReplyMetadataAndRunsSendReply() async throws {
        let sendService = MockOutboundMessageSendService(context: viewContext)
        let syncPerformer = MockCoordinatorSyncPerformer()
        let mutationTracker = MockOutboundSendMutationTracker()
        let coordinator = makeCoordinator(
            sendService: sendService,
            syncPerformer: syncPerformer,
            mutationTracker: mutationTracker
        )
        let completionExpectation = expectation(description: "reply send completes")

        let context: NSManagedObjectContext = viewContext
        let conversation = makeReplyConversation(in: context, friendEmail: "friend@example.com")
        let replyingTo = MessageBuilder()
            .withId("message-1")
            .withThreadId("thread-123")
            .withSubject("Original Subject")
            .withSender(email: "friend@example.com", name: "Friend")
            .withBody("Original body")
            .inConversation(conversation)
            .build(in: context)
        try context.obtainPermanentIDs(for: [conversation, replyingTo])
        replyingTo.messageId = "<message-1@example.com>"
        replyingTo.references = "<older@example.com>"
        _ = htmlContentHandler.saveHTML(
            "<html><body><p>Original <strong>HTML</strong></p></body></html>",
            for: replyingTo.id
        )

        let submission = try await coordinator.send(
            .reply(
                .init(
                    context: .init(
                        conversationObjectID: conversation.objectID,
                        replyingToMessageObjectID: replyingTo.objectID,
                        optimisticConversation: .existingConversation(
                            ConversationReference(objectID: conversation.objectID)
                        )
                    ),
                    body: " Reply body ",
                    attachments: []
                )
            ),
            reconciliationHooks: .init(
                onSuccess: { _ in completionExpectation.fulfill() },
                onFailure: nil
            )
        )

        let queuedSubmission = try XCTUnwrap(submission)
        await fulfillment(of: [completionExpectation], timeout: 1.0)

        let snapshot = sendService.snapshot
        XCTAssertEqual(snapshot.createOptimisticCalls.count, 1)
        XCTAssertEqual(snapshot.createOptimisticCalls.first?.recipients, ["friend@example.com"])
        XCTAssertEqual(snapshot.createOptimisticCalls.first?.body, "Reply body")
        XCTAssertEqual(snapshot.createOptimisticCalls.first?.subject, "Re: Original Subject")
        XCTAssertEqual(snapshot.createOptimisticCalls.first?.threadId, "thread-123")
        XCTAssertEqual(
            snapshot.createOptimisticCalls.first?.optimisticConversation?.existingConversationReference,
            ConversationReference(objectID: conversation.objectID)
        )
        XCTAssertEqual(snapshot.sendNewCalls.count, 0)
        XCTAssertEqual(snapshot.sendReplyCalls.count, 1)
        XCTAssertEqual(snapshot.sendReplyCalls.first?.recipients, ["friend@example.com"])
        XCTAssertEqual(snapshot.sendReplyCalls.first?.body, "Reply body")
        XCTAssertEqual(snapshot.sendReplyCalls.first?.subject, "Re: Original Subject")
        XCTAssertEqual(snapshot.sendReplyCalls.first?.threadId, "thread-123")
        XCTAssertEqual(snapshot.sendReplyCalls.first?.inReplyTo, "<message-1@example.com>")
        XCTAssertEqual(snapshot.sendReplyCalls.first?.references, ["<older@example.com>", "<message-1@example.com>"])
        XCTAssertEqual(snapshot.sendReplyCalls.first?.originalMessage?.senderEmail, "friend@example.com")
        XCTAssertEqual(snapshot.sendReplyCalls.first?.originalMessage?.body, "Original body")
        XCTAssertTrue(snapshot.sendReplyCalls.first?.originalMessage?.originalHTML?.contains("Original <strong>HTML</strong>") == true)
        XCTAssertEqual(
            queuedSubmission.optimisticMessageObjectID,
            snapshot.createdOptimisticMessageObjectIDs.last
        )
        await assertPostSendSyncRanOnce(syncPerformer)
        XCTAssertEqual(mutationTracker.pendingMutationIDs, [queuedSubmission.optimisticMessageID])
        XCTAssertEqual(mutationTracker.trackedConversationReferences, [queuedSubmission.conversationReference])
        XCTAssertEqual(mutationTracker.successfulMutationIDs, [queuedSubmission.optimisticMessageID])
    }

    func testSend_consecutiveChatRepliesPreserveSubjectAndThreadingBeforeSyncEcho() async throws {
        // Revert-check: restoring ChatViewModel.sendReply's replyingTo = nil
        // drops the second request's subject, In-Reply-To, and References.
        let context: NSManagedObjectContext = viewContext
        let authSession = makeTestAuthSession(userEmail: "me@example.com")
        let sendService = MockOutboundMessageSendService(context: context)
        let coordinator = makeCoordinator(
            sendService: sendService,
            syncPerformer: MockCoordinatorSyncPerformer(),
            authSession: authSession
        )
        let tokenManager = MockTokenManager()
        let dependencies = Dependencies(
            coreDataStack: CoreDataStack(persistentContainerForTesting: coreDataStack.persistentContainer),
            authSession: authSession,
            tokenManager: tokenManager,
            gmailAPIClient: GmailAPIClient(tokenManager: tokenManager),
            outboundMessageCoordinator: coordinator
        )
        let conversation = makeReplyConversation(in: context, friendEmail: "friend@example.com")
        let target = MessageBuilder()
            .withId(UUID().uuidString)
            .withThreadId("existing-thread")
            .withSubject("Weekend plans")
            .withDate(Date(timeIntervalSince1970: 100))
            .withSender(email: "friend@example.com")
            .inConversation(conversation)
            .build(in: context)
        target.messageId = "<original@example.com>"
        target.references = "<older@example.com>"
        try context.obtainPermanentIDs(for: [conversation, target])
        let viewModel = ChatViewModel(
            conversation: conversation,
            chatDependencies: chatDependencies(dependencies, context: context)
        )
        viewModel.initializeReplyingTo(lastMessage: target)

        viewModel.replyText = "First reply"
        let firstResult = await viewModel.sendReply()
        XCTAssertNotNil(firstResult)
        XCTAssertEqual(viewModel.replyText, "")

        // No sync echo or navigation reappearance re-arms the composer here.
        viewModel.replyText = "Second reply"
        let secondResult = await viewModel.sendReply()
        XCTAssertNotNil(secondResult)
        _ = outboundTaskRegistry.closeAdmission()
        await outboundTaskRegistry.cancelAndAwaitAll()

        let calls = sendService.snapshot.sendReplyCalls
        XCTAssertEqual(calls.count, 2)
        for (call, body) in zip(calls, ["First reply", "Second reply"]) {
            XCTAssertEqual(call.body, body)
            XCTAssertEqual(call.subject, "Re: Weekend plans")
            XCTAssertEqual(call.threadId, "existing-thread")
            XCTAssertEqual(call.inReplyTo, "<original@example.com>")
            XCTAssertEqual(call.references, ["<older@example.com>", "<original@example.com>"])
        }
        XCTAssertEqual(viewModel.replyingTo, target)
        XCTAssertEqual(viewModel.replyText, "")
    }

    func testSend_chatReplyWithoutTargetPreservesDraftBehindThreadlessLocalSend() async throws {
        let context: NSManagedObjectContext = viewContext
        let authSession = makeTestAuthSession(userEmail: "me@example.com")
        let sendService = MockOutboundMessageSendService(context: context)
        let coordinator = makeCoordinator(
            sendService: sendService,
            syncPerformer: MockCoordinatorSyncPerformer(),
            authSession: authSession
        )
        let tokenManager = MockTokenManager()
        let dependencies = Dependencies(
            coreDataStack: CoreDataStack(persistentContainerForTesting: coreDataStack.persistentContainer),
            authSession: authSession,
            tokenManager: tokenManager,
            gmailAPIClient: GmailAPIClient(tokenManager: tokenManager),
            outboundMessageCoordinator: coordinator
        )
        let conversation = makeReplyConversation(in: context, friendEmail: "friend@example.com")
        _ = MessageBuilder()
            .withThreadId("unrelated-old-thread")
            .withSubject("Earlier topic")
            .withDate(Date(timeIntervalSince1970: 100))
            .inConversation(conversation)
            .build(in: context)
        let localID = UUID().uuidString
        let localMessage = MessageBuilder()
            .withId(localID)
            .withThreadId("")
            .withSubject("New topic")
            .withDate(Date(timeIntervalSince1970: 200))
            .withSender(email: "me@example.com")
            .fromMe()
            .inConversation(conversation)
            .build(in: context)
        localMessage.messageId = MimeBuilder.messageId(forOptimisticMessageID: localID)
        try context.obtainPermanentIDs(for: [conversation, localMessage])
        let record = context.insertTestObject(OutboundSendMutationRecord.self)
        record.id = localID
        record.createdAt = Date()
        record.conversationId = conversation.id
        record.conversationURI = conversation.objectID.uriRepresentation().absoluteString
        record.hidden = false
        record.newlyInsertedConversation = false
        record.remoteCommittedMessageId = OutboundSendRemoteState.inFlightMessageID
        try context.save()
        let viewModel = ChatViewModel(
            conversation: conversation,
            chatDependencies: chatDependencies(dependencies, context: context)
        )
        viewModel.replyText = "Follow-up to the new topic"

        let result = await viewModel.sendReply()
        _ = outboundTaskRegistry.closeAdmission()
        await outboundTaskRegistry.cancelAndAwaitAll()

        // Revert-check: removing the threadless-reply guard from
        // `OutboundMessageCoordinator.send`'s preparation retains this reply
        // as "Not sent" (a non-nil result and an empty composer), and its
        // Edit and resend would fail the same way.
        XCTAssertNil(result)
        XCTAssertNil(viewModel.replyingTo)
        XCTAssertEqual(viewModel.replyText, "Follow-up to the new topic")
        XCTAssertFalse(viewModel.composerState.isSending)
        XCTAssertTrue(sendService.snapshot.sendReplyCalls.isEmpty)
        XCTAssertTrue(sendService.snapshot.sendNewCalls.isEmpty)
    }

    func testSend_replyCreatesOptimisticMessageBeforeResolvingQuotedHTML() async throws {
        let sendService = MockOutboundMessageSendService(context: viewContext)
        let syncPerformer = MockCoordinatorSyncPerformer()
        let resolutionStarted = expectation(description: "quoted HTML resolution starts")
        let resolutionGate = DispatchSemaphore(value: 0)
        let resolver = ReplyQuotedHTMLResolver { _ in
            resolutionStarted.fulfill()
            resolutionGate.wait()
            return "<html><body>Original HTML</body></html>"
        }
        let coordinator = makeCoordinator(
            sendService: sendService,
            syncPerformer: syncPerformer,
            replyQuotedHTMLResolver: resolver
        )

        let context: NSManagedObjectContext = viewContext
        let conversation = makeReplyConversation(in: context, friendEmail: "friend@example.com")
        let replyingTo = MessageBuilder()
            .withId("optimistic-before-html-message")
            .withThreadId("optimistic-before-html-thread")
            .withSender(email: "friend@example.com", name: "Friend")
            .withBody("Original body")
            .inConversation(conversation)
            .build(in: context)
        try context.obtainPermanentIDs(for: [conversation, replyingTo])

        let sendTask = Task {
            try await coordinator.send(
                .reply(
                    .init(
                        context: .init(
                            conversationObjectID: conversation.objectID,
                            replyingToMessageObjectID: replyingTo.objectID,
                            optimisticConversation: .existingConversation(
                                ConversationReference(objectID: conversation.objectID)
                            )
                        ),
                        body: "Reply body",
                        attachments: []
                    )
                )
            )
        }

        await fulfillment(of: [resolutionStarted], timeout: 1.0)
        XCTAssertEqual(sendService.snapshot.createOptimisticCalls.count, 1)
        XCTAssertEqual(sendService.snapshot.sendReplyCalls.count, 0)

        resolutionGate.signal()
        let result = try await sendTask.value
        XCTAssertNotNil(result)
    }

    func testSend_replyPassesFromIdentityToOptimisticMessage() async throws {
        let sendService = MockOutboundMessageSendService(context: viewContext)
        let syncPerformer = MockCoordinatorSyncPerformer()
        let coordinator = makeCoordinator(
            sendService: sendService,
            syncPerformer: syncPerformer,
            authSession: makeTestAuthSession(
                userEmail: "me@example.com",
                userName: "Me Example"
            )
        )
        let completionExpectation = expectation(description: "reply send completes")

        let context: NSManagedObjectContext = viewContext
        let conversation = makeReplyConversation(in: context, friendEmail: "friend@example.com")
        let replyingTo = MessageBuilder()
            .withId("message-identity-1")
            .withThreadId("thread-identity-123")
            .withSubject("Original Subject")
            .withSender(email: "friend@example.com", name: "Friend")
            .withBody("Original body")
            .inConversation(conversation)
            .build(in: context)
        try context.obtainPermanentIDs(for: [conversation, replyingTo])

        let submission = try await coordinator.send(
            .reply(
                .init(
                    context: .init(
                        conversationObjectID: conversation.objectID,
                        replyingToMessageObjectID: replyingTo.objectID,
                        optimisticConversation: .existingConversation(
                            ConversationReference(objectID: conversation.objectID)
                        )
                    ),
                    body: "Reply body",
                    attachments: []
                )
            ),
            reconciliationHooks: .init(
                onSuccess: { _ in completionExpectation.fulfill() },
                onFailure: nil
            )
        )

        XCTAssertNotNil(submission)
        await fulfillment(of: [completionExpectation], timeout: 1.0)

        // The optimistic message must mirror the exact From identity the MIME
        // will carry, so the sent message's sync echo does not register as a
        // sender-header change (which refreshes every visible bubble).
        let snapshot = sendService.snapshot
        XCTAssertEqual(snapshot.createOptimisticCalls.count, 1)
        XCTAssertEqual(snapshot.createOptimisticCalls.first?.senderEmail, "me@example.com")
        XCTAssertEqual(snapshot.createOptimisticCalls.first?.senderName, "Me Example")
    }

    func testSend_replyUsesLatestConversationAndMessageValuesAfterRequestCreation() async throws {
        let sendService = MockOutboundMessageSendService(context: viewContext)
        let syncPerformer = MockCoordinatorSyncPerformer()
        let coordinator = makeCoordinator(sendService: sendService, syncPerformer: syncPerformer)
        let completionExpectation = expectation(description: "reply send completes")

        let context: NSManagedObjectContext = viewContext
        let conversation = makeReplyConversation(in: context, friendEmail: "before@example.com")
        let replyingTo = MessageBuilder()
            .withId("message-1")
            .withThreadId("thread-before")
            .withSubject("Before Subject")
            .withSender(email: "before@example.com", name: "Before Friend")
            .withBody("Before body")
            .inConversation(conversation)
            .build(in: context)
        try context.obtainPermanentIDs(for: [conversation, replyingTo])
        replyingTo.messageId = "<before@example.com>"
        replyingTo.references = "<ref-before@example.com>"
        _ = htmlContentHandler.saveHTML(
            "<html><body><p>Before HTML</p></body></html>",
            for: replyingTo.id
        )

        let request = OutboundMessageRequest.reply(
            .init(
                context: .init(
                    conversationObjectID: conversation.objectID,
                    replyingToMessageObjectID: replyingTo.objectID,
                    optimisticConversation: .existingConversation(
                        ConversationReference(objectID: conversation.objectID)
                    )
                ),
                body: " Reply body ",
                attachments: []
            )
        )

        let updatedFriend = try XCTUnwrap(
            Array(conversation.participants ?? [])
                .compactMap(\.person)
                .first { $0.email == "before@example.com" }
        )
        updatedFriend.email = "after@example.com"
        updatedFriend.displayName = "After Friend"
        replyingTo.gmThreadId = "thread-after"
        replyingTo.subject = "After Subject"
        replyingTo.messageId = "<after@example.com>"
        replyingTo.references = "<ref-after@example.com>"
        replyingTo.bodyText = "After body"
        replyingTo.senderName = "After Friend"
        replyingTo.senderEmail = "after@example.com"
        _ = htmlContentHandler.saveHTML(
            "<html><body><p>After HTML</p></body></html>",
            for: replyingTo.id
        )

        let submission = try await coordinator.send(
            request,
            reconciliationHooks: .init(
                onSuccess: { _ in completionExpectation.fulfill() },
                onFailure: nil
            )
        )

        let queuedSubmission = try XCTUnwrap(submission)
        await fulfillment(of: [completionExpectation], timeout: 1.0)

        let snapshot = sendService.snapshot
        XCTAssertEqual(snapshot.createOptimisticCalls.first?.recipients, ["after@example.com"])
        XCTAssertEqual(snapshot.createOptimisticCalls.first?.subject, "Re: After Subject")
        XCTAssertEqual(snapshot.createOptimisticCalls.first?.threadId, "thread-after")
        XCTAssertEqual(snapshot.sendReplyCalls.first?.recipients, ["after@example.com"])
        XCTAssertEqual(snapshot.sendReplyCalls.first?.subject, "Re: After Subject")
        XCTAssertEqual(snapshot.sendReplyCalls.first?.threadId, "thread-after")
        XCTAssertEqual(snapshot.sendReplyCalls.first?.inReplyTo, "<after@example.com>")
        XCTAssertEqual(snapshot.sendReplyCalls.first?.references, ["<ref-after@example.com>", "<after@example.com>"])
        XCTAssertEqual(snapshot.sendReplyCalls.first?.originalMessage?.senderName, "After Friend")
        XCTAssertEqual(snapshot.sendReplyCalls.first?.originalMessage?.senderEmail, "after@example.com")
        XCTAssertEqual(snapshot.sendReplyCalls.first?.originalMessage?.body, "After body")
        XCTAssertTrue(snapshot.sendReplyCalls.first?.originalMessage?.originalHTML?.contains("After HTML") == true)
        XCTAssertFalse(snapshot.sendReplyCalls.first?.originalMessage?.originalHTML?.contains("Before HTML") == true)
        XCTAssertEqual(snapshot.createOptimisticCalls.first?.optimisticConversation?.existingConversationReference, ConversationReference(objectID: conversation.objectID))
        XCTAssertEqual(queuedSubmission.conversationReference, ConversationReference(objectID: conversation.objectID))
    }

    func testSend_forwardBuildsCombinedBodiesUsesInlineSnapshotsAndRunsSendNew() async throws {
        let sendService = MockOutboundMessageSendService(context: viewContext)
        let syncPerformer = MockCoordinatorSyncPerformer()
        let coordinator = makeCoordinator(sendService: sendService, syncPerformer: syncPerformer)
        let completionExpectation = expectation(description: "forward send completes")
        let attachmentBuilder = OutboundAttachmentContextBuilder(viewContext: viewContext)
        let sourceMessage = MessageBuilder()
            .withId("forward-source-message")
            .withAttachments()
            .build(in: viewContext)
        let inlineAttachmentID = "inline-attachment"
        let inlinePath = AttachmentPaths.originalPath(
            messageId: sourceMessage.id,
            attachmentId: inlineAttachmentID,
            ext: "png"
        )
        XCTAssertTrue(AttachmentPaths.saveData(Data("inline".utf8), to: inlinePath))
        defer { AttachmentPaths.deleteFile(at: inlinePath) }
        let inlineAttachment = AttachmentBuilder()
            .withId(inlineAttachmentID)
            .withFilename("inline.png")
            .withMimeType("image/png")
            .withLocalURL(inlinePath)
            .downloaded()
            .forMessage(sourceMessage)
            .build(in: viewContext)
        inlineAttachment.contentId = "cid-inline"

        let submission = try await coordinator.send(
            .forward(
                .init(
                    recipientEmails: ["to@example.com"],
                    subject: "Fwd: Hello",
                    body: "  Intro line  ",
                    attachments: [],
                    forwardedPlainTextBody: "Forwarded plain text",
                    forwardedHTMLBody: "<html><body><p>Forwarded HTML</p></body></html>",
                    forwardedInlineAttachmentInfos: try attachmentBuilder.buildInlineAttachmentInfos(
                        from: [inlineAttachment]
                    ),
                    optimisticConversation: .participantHash("participant-hash-2")
                )
            ),
            reconciliationHooks: .init(
                onSuccess: { _ in completionExpectation.fulfill() },
                onFailure: nil
            )
        )

        _ = try XCTUnwrap(submission)
        await fulfillment(of: [completionExpectation], timeout: 1.0)

        let snapshot = sendService.snapshot
        XCTAssertEqual(snapshot.createOptimisticCalls.count, 1)
        XCTAssertEqual(snapshot.createOptimisticCalls.first?.body, "Intro line\n\nForwarded plain text")
        XCTAssertEqual(snapshot.createOptimisticCalls.first?.chatPreviewText, "Intro line")
        XCTAssertEqual(snapshot.createOptimisticCalls.first?.optimisticConversation?.participantHashValue, "participant-hash-2")
        XCTAssertEqual(snapshot.sendNewCalls.count, 1)
        XCTAssertEqual(snapshot.sendNewCalls.first?.body, "Intro line\n\nForwarded plain text")
        XCTAssertEqual(snapshot.sendNewCalls.first?.subject, "Fwd: Hello")
        XCTAssertTrue(snapshot.sendNewCalls.first?.htmlBody?.contains("Intro line") == true)
        XCTAssertTrue(snapshot.sendNewCalls.first?.htmlBody?.contains("Forwarded HTML") == true)
        XCTAssertEqual(snapshot.markAttachmentsAsUploadingCalls, [])
        XCTAssertEqual(snapshot.sendNewCalls.first?.inlineAttachmentContentIDs, ["cid-inline"])
        await assertPostSendSyncRanOnce(syncPerformer)
    }

    func testSend_forwardWithoutUserBodyKeepsOptimisticPreviewEmptyAndSendsForwardedBody() async throws {
        let sendService = MockOutboundMessageSendService(context: viewContext)
        let syncPerformer = MockCoordinatorSyncPerformer()
        let coordinator = makeCoordinator(sendService: sendService, syncPerformer: syncPerformer)
        let completionExpectation = expectation(description: "forward send completes")

        _ = try await coordinator.send(
            .forward(
                .init(
                    recipientEmails: ["to@example.com"],
                    subject: "Fwd: Hello",
                    body: "  \n  ",
                    attachments: [],
                    forwardedPlainTextBody: "Forwarded plain text",
                    forwardedHTMLBody: nil,
                    forwardedInlineAttachmentInfos: [],
                    optimisticConversation: .participantHash("participant-hash-3")
                )
            ),
            reconciliationHooks: .init(
                onSuccess: { _ in completionExpectation.fulfill() },
                onFailure: nil
            )
        )

        await fulfillment(of: [completionExpectation], timeout: 1.0)

        let snapshot = sendService.snapshot
        XCTAssertEqual(snapshot.createOptimisticCalls.count, 1)
        XCTAssertEqual(snapshot.createOptimisticCalls.first?.body, "Forwarded plain text")
        XCTAssertNil(snapshot.createOptimisticCalls.first?.chatPreviewText)
        XCTAssertEqual(snapshot.sendNewCalls.count, 1)
        XCTAssertEqual(snapshot.sendNewCalls.first?.body, "Forwarded plain text")
        XCTAssertTrue(snapshot.sendNewCalls.first?.htmlBody?.contains("Forwarded plain text") == true)
        await assertPostSendSyncRanOnce(syncPerformer)
    }

    func testSend_invokesSuccessHooksAfterBackgroundSend() async throws {
        let sendService = MockOutboundMessageSendService(context: viewContext)
        let syncPerformer = MockCoordinatorSyncPerformer()
        let coordinator = makeCoordinator(sendService: sendService, syncPerformer: syncPerformer)

        let successExpectation = expectation(description: "success hook called")
        var successPayload: OutboundMessageReconciliationHooks.Success?

        let submission = try await coordinator.send(
            .compose(
                .init(
                    recipientEmails: ["to@example.com"],
                    subject: "Hello",
                    body: "Body",
                    attachments: []
                )
            ),
            reconciliationHooks: .init(
                onSuccess: { payload in
                    successPayload = payload
                    successExpectation.fulfill()
                },
                onFailure: nil
            )
        )

        XCTAssertNotNil(submission)
        await fulfillment(of: [successExpectation], timeout: 1.0)
        XCTAssertEqual(successPayload?.optimisticMessageID, submission?.optimisticMessageID)
        XCTAssertNotNil(successPayload?.sentMessageID)
        XCTAssertNotNil(successPayload?.threadID)
    }

    func testSend_backgroundFailureTracksFailedMutationAndInvokesFailureHook() async throws {
        let sendService = MockOutboundMessageSendService(context: viewContext)
        sendService.sendNewError = GmailSendService.SendError.apiError("boom")
        let syncPerformer = MockCoordinatorSyncPerformer()
        let mutationTracker = MockOutboundSendMutationTracker()
        let coordinator = makeCoordinator(
            sendService: sendService,
            syncPerformer: syncPerformer,
            mutationTracker: mutationTracker
        )

        let failureExpectation = expectation(description: "failure hook called")
        var failurePayload: OutboundMessageReconciliationHooks.Failure?

        let submission = try await coordinator.send(
            .compose(
                .init(
                    recipientEmails: ["to@example.com"],
                    subject: "Hello",
                    body: "Body",
                    attachments: []
                )
            ),
            reconciliationHooks: .init(
                onSuccess: nil,
                onFailure: { payload in
                    failurePayload = payload
                    failureExpectation.fulfill()
                }
            )
        )

        let queuedSubmission = try XCTUnwrap(submission)
        await fulfillment(of: [failureExpectation], timeout: 1.0)
        XCTAssertEqual(failurePayload?.optimisticMessageID, queuedSubmission.optimisticMessageID)
        XCTAssertEqual(mutationTracker.pendingMutationIDs, [queuedSubmission.optimisticMessageID])
        XCTAssertEqual(mutationTracker.failedMutationIDs, [queuedSubmission.optimisticMessageID])
        XCTAssertEqual(syncPerformer.performIncrementalSyncCalls, 0)
    }

    func testSend_ambiguousOutcomeClearsPendingTrackerWithoutRecordingFailure() async throws {
        let sendService = MockOutboundMessageSendService(context: viewContext)
        sendService.sendNewError = GmailSendService.SendError.ambiguousDelivery("connection reset")
        let mutationTracker = MockOutboundSendMutationTracker()
        let coordinator = makeCoordinator(
            sendService: sendService,
            syncPerformer: MockCoordinatorSyncPerformer(),
            mutationTracker: mutationTracker
        )
        let ambiguousExpectation = expectation(description: "ambiguous hook called")
        var ambiguousMessageID: String?

        let submission = try await coordinator.send(
            .compose(
                .init(
                    recipientEmails: ["to@example.com"],
                    subject: "Hello",
                    body: "Body",
                    attachments: []
                )
            ),
            reconciliationHooks: .init(
                onSuccess: nil,
                onFailure: nil,
                onAmbiguous: { ambiguous in
                    ambiguousMessageID = ambiguous.optimisticMessageID
                    ambiguousExpectation.fulfill()
                }
            )
        )

        let queuedSubmission = try XCTUnwrap(submission)
        await fulfillment(of: [ambiguousExpectation], timeout: 1.0)
        XCTAssertEqual(ambiguousMessageID, queuedSubmission.optimisticMessageID)
        XCTAssertEqual(mutationTracker.pendingMutationCount, 0)
        XCTAssertEqual(mutationTracker.ambiguousMutationIDs, [queuedSubmission.optimisticMessageID])
        XCTAssertTrue(mutationTracker.failedMutationIDs.isEmpty)
    }

    // Check Delivery asks; it never answers by sending. The Message-ID lookup
    // that can resolve a "Delivery unknown" row runs inside the incremental
    // sync it starts (`DeliveryUnknownProbe`), never here.
    // Revert-check: fails if `OutboundMessageCoordinator.checkDelivery` stops
    // running exactly one incremental sync, or starts sending.
    func testCheckDelivery_runsOneIncrementalSyncAndNeverSends() async throws {
        let sendService = MockOutboundMessageSendService(context: viewContext)
        let syncPerformer = MockCoordinatorSyncPerformer()
        let coordinator = makeCoordinator(sendService: sendService, syncPerformer: syncPerformer)

        try await coordinator.checkDelivery()

        XCTAssertEqual(syncPerformer.performIncrementalSyncCalls, 1)
        let snapshot = sendService.snapshot
        XCTAssertTrue(snapshot.sendNewCalls.isEmpty)
        XCTAssertTrue(snapshot.sendReplyCalls.isEmpty)
        XCTAssertTrue(snapshot.createOptimisticCalls.isEmpty)
    }

    func testSend_waitsForPreflightAndTransmissionAdmissionBeforeReturning() async throws {
        let preflightGate = OutboundSendTestGate()
        let sendService = MockOutboundMessageSendService(context: viewContext)
        sendService.sendNewPreflightGate = preflightGate
        let coordinator = makeCoordinator(
            sendService: sendService,
            syncPerformer: MockCoordinatorSyncPerformer()
        )
        var didReturn = false

        let sendTask = Task { @MainActor in
            let result = try await coordinator.send(
                .compose(
                    .init(
                        recipientEmails: ["to@example.com"],
                        subject: "Preflight",
                        body: "Body",
                        attachments: []
                    )
                )
            )
            didReturn = true
            return result
        }

        await preflightGate.waitUntilStarted()
        XCTAssertFalse(didReturn, "The composer-success path must wait for final request admission")

        await preflightGate.release()
        let result = try await sendTask.value

        XCTAssertNotNil(result)
        XCTAssertTrue(didReturn)
    }

    func testSendPublishesDurableOptimisticResultBeforeTransmissionAdmission() async throws {
        let preflightGate = OutboundSendTestGate()
        let sendService = MockOutboundMessageSendService(context: viewContext)
        sendService.sendNewPreflightGate = preflightGate
        let coordinator = makeCoordinator(
            sendService: sendService,
            syncPerformer: MockCoordinatorSyncPerformer()
        )
        var presentationEvents: [String] = []
        var optimisticResult: OutboundMessageResult?
        var didReturn = false

        let sendTask = Task { @MainActor in
            let result = try await coordinator.send(
                .compose(
                    .init(
                        recipientEmails: ["to@example.com"],
                        subject: "Immediate optimistic presentation",
                        body: "Body",
                        attachments: []
                    )
                ),
                onOptimisticMessagePersisted: { result in
                    optimisticResult = result
                    presentationEvents.append("optimistic-persisted")
                }
            )
            didReturn = true
            presentationEvents.append("transmission-admitted")
            return result
        }

        await preflightGate.waitUntilStarted()

        let persistedResult = try XCTUnwrap(optimisticResult)
        XCTAssertFalse(didReturn)
        XCTAssertEqual(presentationEvents, ["optimistic-persisted"])
        XCTAssertEqual(
            persistedResult.optimisticMessageObjectID,
            sendService.snapshot.createdOptimisticMessageObjectIDs.last
        )

        await preflightGate.release()
        let admittedSubmission = try await sendTask.value
        let admittedResult = try XCTUnwrap(admittedSubmission)

        XCTAssertEqual(admittedResult.optimisticMessageID, persistedResult.optimisticMessageID)
        XCTAssertEqual(
            presentationEvents,
            ["optimistic-persisted", "transmission-admitted"]
        )
    }

    func testSend_preflightFailureAfterOptimisticPublicationRollsBackAndClearsPendingMutation() async throws {
        let preflightGate = OutboundSendTestGate()
        let sendService = MockOutboundMessageSendService(context: viewContext)
        sendService.sendNewPreflightGate = preflightGate
        sendService.sendNewPreflightError = GmailSendService.SendError.apiError("preflight")
        let mutationTracker = MockOutboundSendMutationTracker()
        let coordinator = makeCoordinator(
            sendService: sendService,
            syncPerformer: MockCoordinatorSyncPerformer(),
            mutationTracker: mutationTracker
        )
        var optimisticResult: OutboundMessageResult?
        var callbackCount = 0
        var sendError: Error?

        let sendTask = Task { @MainActor in
            do {
                _ = try await coordinator.send(
                    .compose(
                        .init(
                            recipientEmails: ["to@example.com"],
                            subject: "Preflight failure",
                            body: "Body",
                            attachments: []
                        )
                    ),
                    onOptimisticMessagePersisted: { result in
                        optimisticResult = result
                        callbackCount += 1
                    }
                )
                XCTFail("Expected preflight failure")
            } catch {
                sendError = error
            }
        }

        await preflightGate.waitUntilStarted()

        let persistedResult = try XCTUnwrap(optimisticResult)
        XCTAssertEqual(callbackCount, 1)
        XCTAssertEqual(mutationTracker.pendingMutationIDs, [persistedResult.optimisticMessageID])
        XCTAssertEqual(mutationTracker.pendingMutationCount, 1)
        XCTAssertNotNil(sendService.fetchMessageSync(byID: persistedResult.optimisticMessageID))
        XCTAssertTrue(sendService.snapshot.rolledBackOptimisticMessageIDs.isEmpty)
        XCTAssertTrue(sendService.snapshot.recordRemoteSendAdmissionCalls.isEmpty)
        XCTAssertEqual(sendService.snapshot.remoteTransmissionCalls, 0)

        await preflightGate.release()
        await sendTask.value

        XCTAssertNotNil(sendError)
        XCTAssertEqual(callbackCount, 1)
        XCTAssertNil(sendService.fetchMessageSync(byID: persistedResult.optimisticMessageID))
        XCTAssertEqual(
            sendService.snapshot.rolledBackOptimisticMessageIDs,
            [persistedResult.optimisticMessageID]
        )
        XCTAssertEqual(
            sendService.snapshot.failedOptimisticMessageIDs,
            [persistedResult.optimisticMessageID]
        )
        XCTAssertEqual(mutationTracker.pendingMutationCount, 0)
        XCTAssertEqual(mutationTracker.failedMutationIDs, [persistedResult.optimisticMessageID])
        XCTAssertTrue(sendService.snapshot.recordRemoteSendAdmissionCalls.isEmpty)
        XCTAssertEqual(sendService.snapshot.remoteTransmissionCalls, 0)
        XCTAssertTrue(sendService.snapshot.sendNewCancellationObservations.isEmpty)
    }

    func testSend_closedAdmissionRejectsBeforeOptimisticCreation() async {
        let sendService = MockOutboundMessageSendService(context: viewContext)
        let coordinator = makeCoordinator(
            sendService: sendService,
            syncPerformer: MockCoordinatorSyncPerformer()
        )
        outboundTaskRegistry.closeAdmission()

        do {
            _ = try await coordinator.send(
                .compose(
                    .init(
                        recipientEmails: ["to@example.com"],
                        subject: "Blocked",
                        body: "Body",
                        attachments: []
                    )
                )
            )
            XCTFail("Expected account-transition admission to reject the send")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertTrue(sendService.snapshot.createOptimisticCalls.isEmpty)
        XCTAssertTrue(sendService.snapshot.sendNewCalls.isEmpty)
    }

    func testRegistry_newerAccountTransitionPreventsOlderReopen() {
        let olderTransition = outboundTaskRegistry.closeAdmission()
        let newerTransition = outboundTaskRegistry.closeAdmission()

        XCTAssertEqual(
            outboundTaskRegistry.reopenAdmission(after: olderTransition),
            .supersededByNewerTransition
        )
        XCTAssertNil(outboundTaskRegistry.reserve())
        XCTAssertEqual(outboundTaskRegistry.reopenAdmission(after: newerTransition), .reopened)

        let reservation = outboundTaskRegistry.reserve()
        XCTAssertNotNil(reservation)
        if let reservation {
            outboundTaskRegistry.finish(reservation)
        }
    }

    // Revert-check: fails if OutboundTaskRegistry.reopenAdmission(after:)
    // collapses its two refusal causes back into one (the pre-split Bool):
    // the undrained reservation stops reporting .undrainedSends, or draining
    // it stops flipping the same transition's result to .reopened. AuthSession
    // maps .undrainedSends to .latchedRefusal, whose restore disposition is
    // credential discard — a supersession verdict would instead keep the
    // credentials and wait for a queued sign-out that does not exist.
    func testRegistry_undrainedReservationRefusesReopenUntilFinished() throws {
        let reservation = try XCTUnwrap(outboundTaskRegistry.reserve())
        let transition = outboundTaskRegistry.closeAdmission()

        XCTAssertEqual(
            outboundTaskRegistry.reopenAdmission(after: transition),
            .undrainedSends,
            "A current transition with an undrained reservation is latched, not superseded"
        )
        XCTAssertNil(outboundTaskRegistry.reserve())

        outboundTaskRegistry.finish(reservation)
        XCTAssertEqual(
            outboundTaskRegistry.reopenAdmission(after: transition),
            .reopened,
            "The latch is the reservation, not the generation"
        )
        let postDrainReservation = outboundTaskRegistry.reserve()
        XCTAssertNotNil(postDrainReservation)
        if let postDrainReservation {
            outboundTaskRegistry.finish(postDrainReservation)
        }
    }

    // Revert-check: fails if reopenAdmission(after:) checks entries before the
    // transition generation. When a stale transition also finds an undrained
    // reservation, the newer transition owns the account boundary; reporting
    // .undrainedSends would route AuthSession to .latchedRefusal and a launch
    // restore into discarding credentials whose cleanup the superseding
    // sign-out already owns.
    func testRegistry_staleTransitionWithUndrainedReservationReportsSupersession() throws {
        let reservation = try XCTUnwrap(outboundTaskRegistry.reserve())
        let staleTransition = outboundTaskRegistry.closeAdmission()
        let newerTransition = outboundTaskRegistry.closeAdmission()

        XCTAssertEqual(
            outboundTaskRegistry.reopenAdmission(after: staleTransition),
            .supersededByNewerTransition,
            "Supersession must win over the latch: only the newest transition may see .undrainedSends"
        )
        XCTAssertEqual(
            outboundTaskRegistry.reopenAdmission(after: newerTransition),
            .undrainedSends
        )

        outboundTaskRegistry.finish(reservation)
        XCTAssertEqual(
            outboundTaskRegistry.reopenAdmission(after: staleTransition),
            .supersededByNewerTransition,
            "Draining must not resurrect a superseded transition"
        )
        XCTAssertEqual(outboundTaskRegistry.reopenAdmission(after: newerTransition), .reopened)
    }

    // Revert-check: fails if reopenAdmission(after:) drops its already-open
    // short-circuit and reports .undrainedSends for a healthy, open admission
    // with in-flight sends of the current account — a verdict AuthSession
    // answers with the destructive .latchedRefusal rollback against a session
    // that is working correctly.
    func testRegistry_repeatReopenWithLiveSendsReportsReopenedNotUndrained() throws {
        let transition = outboundTaskRegistry.closeAdmission()
        XCTAssertEqual(outboundTaskRegistry.reopenAdmission(after: transition), .reopened)
        let liveSend = try XCTUnwrap(outboundTaskRegistry.reserve())

        XCTAssertEqual(
            outboundTaskRegistry.reopenAdmission(after: transition),
            .reopened,
            "A repeat reopen for an open admission must not mistake live sends for an undrained latch"
        )
        let admissionStillOpen = outboundTaskRegistry.reserve()
        XCTAssertNotNil(
            admissionStillOpen,
            "The repeat reopen must leave the open admission untouched"
        )
        if let admissionStillOpen {
            outboundTaskRegistry.finish(admissionStillOpen)
        }
        outboundTaskRegistry.finish(liveSend)
    }

    func testRegistry_closeDuringSuccessfulMarkerPersistenceDrainsAdmittedTask() async throws {
        let gate = OutboundSendTestGate()
        let reservation = try XCTUnwrap(outboundTaskRegistry.reserve())
        let backgroundTask = Task {
            await gate.waitUntilReleased()
        }
        var cancellationRequests = 0
        XCTAssertTrue(
            outboundTaskRegistry.handOff(
                reservation,
                to: backgroundTask,
                cancelBeforeTransmission: {
                    cancellationRequests += 1
                    backgroundTask.cancel()
                }
            )
        )
        await gate.waitUntilStarted()

        try outboundTaskRegistry.admitTransmission(
            reservation,
            persistingMarker: {
                outboundTaskRegistry.closeAdmission()
            }
        )

        XCTAssertEqual(cancellationRequests, 0)
        XCTAssertFalse(backgroundTask.isCancelled)

        let drainTask = Task { @MainActor in
            await outboundTaskRegistry.cancelAndAwaitAll()
        }
        await gate.release()
        await drainTask.value
        XCTAssertEqual(cancellationRequests, 0)
    }

    func testRegistry_closeDuringFailedMarkerPersistenceCancelsPreflightTask() async throws {
        let gate = OutboundSendTestGate()
        let reservation = try XCTUnwrap(outboundTaskRegistry.reserve())
        let backgroundTask = Task {
            await gate.waitUntilReleased()
        }
        var cancellationRequests = 0
        XCTAssertTrue(
            outboundTaskRegistry.handOff(
                reservation,
                to: backgroundTask,
                cancelBeforeTransmission: {
                    cancellationRequests += 1
                    backgroundTask.cancel()
                }
            )
        )
        await gate.waitUntilStarted()

        XCTAssertThrowsError(
            try outboundTaskRegistry.admitTransmission(
                reservation,
                persistingMarker: {
                    outboundTaskRegistry.closeAdmission()
                    throw GmailSendService.SendError.optimisticCreationFailed
                }
            )
        )
        XCTAssertEqual(cancellationRequests, 1)
        XCTAssertTrue(backgroundTask.isCancelled)

        let drainTask = Task { @MainActor in
            await outboundTaskRegistry.cancelAndAwaitAll()
        }
        await gate.release()
        await drainTask.value
    }

    func testRegistry_handoffAfterAdmissionDoesNotReinstallPreflightCancellation() async throws {
        let gate = OutboundSendTestGate()
        let reservation = try XCTUnwrap(outboundTaskRegistry.reserve())
        let backgroundTask = Task {
            await gate.waitUntilReleased()
        }
        await gate.waitUntilStarted()

        try outboundTaskRegistry.admitTransmission(
            reservation,
            persistingMarker: {}
        )
        outboundTaskRegistry.closeAdmission()

        var cancellationRequests = 0
        XCTAssertFalse(
            outboundTaskRegistry.handOff(
                reservation,
                to: backgroundTask,
                cancelBeforeTransmission: {
                    cancellationRequests += 1
                    backgroundTask.cancel()
                }
            )
        )
        XCTAssertEqual(cancellationRequests, 0)
        XCTAssertFalse(backgroundTask.isCancelled)

        let drainTask = Task { @MainActor in
            await outboundTaskRegistry.cancelAndAwaitAll()
        }
        await gate.release()
        await drainTask.value
        XCTAssertEqual(cancellationRequests, 0)
    }

    func testSend_accountTransitionDrainsRequestBuilderBeforeReopen() async {
        let requestBuilderGate = OutboundSendTestGate()
        let sendService = MockOutboundMessageSendService(context: viewContext)
        let coordinator = makeCoordinator(
            sendService: sendService,
            syncPerformer: MockCoordinatorSyncPerformer()
        )

        let sendTask = Task { @MainActor in
            do {
                _ = try await coordinator.send(preparing: {
                    await requestBuilderGate.waitUntilReleased()
                    return .compose(
                        .init(
                            recipientEmails: ["old-account-recipient@example.com"],
                            subject: "Old account draft",
                            body: "Body",
                            attachments: []
                        )
                    )
                })
                return false
            } catch is CancellationError {
                return true
            } catch {
                XCTFail("Unexpected error: \(error)")
                return false
            }
        }
        await requestBuilderGate.waitUntilStarted()

        let transition = outboundTaskRegistry.closeAdmission()
        XCTAssertEqual(
            outboundTaskRegistry.reopenAdmission(after: transition),
            .undrainedSends,
            "The request builder must own a reservation before its first suspension"
        )

        var didDrain = false
        let drainTask = Task { @MainActor in
            await outboundTaskRegistry.cancelAndAwaitAll()
            didDrain = true
        }
        for _ in 0..<20 {
            await Task.yield()
        }
        XCTAssertFalse(didDrain, "Account teardown must await the suspended request builder")

        await requestBuilderGate.release()
        let wasCancelled = await sendTask.value
        await drainTask.value

        XCTAssertTrue(wasCancelled)
        XCTAssertTrue(didDrain)
        XCTAssertEqual(outboundTaskRegistry.reopenAdmission(after: transition), .reopened)
        XCTAssertTrue(sendService.snapshot.createOptimisticCalls.isEmpty)
        XCTAssertTrue(sendService.snapshot.sendNewCalls.isEmpty)
    }

    func testSend_accountTransitionDrainsPreparationAndPreventsBackgroundHandoff() async {
        let optimisticGate = OutboundSendTestGate()
        let sendService = MockOutboundMessageSendService(context: viewContext)
        sendService.optimisticCreationGate = optimisticGate
        let coordinator = makeCoordinator(
            sendService: sendService,
            syncPerformer: MockCoordinatorSyncPerformer()
        )

        let sendTask = Task { @MainActor in
            do {
                _ = try await coordinator.send(
                    .compose(
                        .init(
                            recipientEmails: ["to@example.com"],
                            subject: "Preparing",
                            body: "Body",
                            attachments: []
                        )
                    )
                )
                return false
            } catch is CancellationError {
                return true
            } catch {
                XCTFail("Unexpected error: \(error)")
                return false
            }
        }
        await optimisticGate.waitUntilStarted()

        outboundTaskRegistry.closeAdmission()
        var didDrain = false
        let drainTask = Task { @MainActor in
            await outboundTaskRegistry.cancelAndAwaitAll()
            didDrain = true
        }
        for _ in 0..<20 {
            await Task.yield()
        }
        XCTAssertFalse(didDrain, "Teardown must retain the pre-handoff reservation")

        await optimisticGate.release()
        let wasCancelled = await sendTask.value
        XCTAssertTrue(wasCancelled)
        await drainTask.value

        XCTAssertTrue(didDrain)
        XCTAssertEqual(sendService.snapshot.createOptimisticCalls.count, 1)
        XCTAssertTrue(sendService.snapshot.sendNewCalls.isEmpty)
        XCTAssertEqual(sendService.snapshot.failedOptimisticMessageIDs.count, 1)
    }

    func testSend_accountTransitionDuringPreflightCancelsWorkerAndPreventsGmailAdmission() async {
        let preflightGate = OutboundSendTestGate()
        let sendService = MockOutboundMessageSendService(context: viewContext)
        sendService.sendNewPreflightGate = preflightGate
        let coordinator = makeCoordinator(
            sendService: sendService,
            syncPerformer: MockCoordinatorSyncPerformer()
        )

        let sendTask = Task { @MainActor in
            do {
                _ = try await coordinator.send(
                    .compose(
                        .init(
                            recipientEmails: ["to@example.com"],
                            subject: "Cancelled preflight",
                            body: "Body",
                            attachments: []
                        )
                    )
                )
                return false
            } catch is CancellationError {
                return true
            } catch {
                XCTFail("Unexpected error: \(error)")
                return false
            }
        }
        await preflightGate.waitUntilStarted()

        outboundTaskRegistry.closeAdmission()
        var didDrain = false
        let drainTask = Task { @MainActor in
            await outboundTaskRegistry.cancelAndAwaitAll()
            didDrain = true
        }
        for _ in 0..<20 {
            await Task.yield()
        }
        XCTAssertFalse(didDrain, "Teardown must retain the cancelled preflight task")

        await preflightGate.release()
        let wasCancelled = await sendTask.value
        XCTAssertTrue(wasCancelled)
        await drainTask.value

        let snapshot = sendService.snapshot
        XCTAssertTrue(didDrain)
        XCTAssertEqual(snapshot.sendNewCalls.count, 1)
        XCTAssertEqual(snapshot.sendNewPreflightCancellationObservations, [true])
        XCTAssertTrue(snapshot.recordRemoteSendAdmissionCalls.isEmpty)
        XCTAssertEqual(snapshot.remoteTransmissionCalls, 0)
        XCTAssertEqual(snapshot.failedOptimisticMessageIDs.count, 1)
    }

    func testSend_accountTransitionDoesNotCancelStartedGmailCallAndDrainsThroughSuccess() async throws {
        let sendGate = OutboundSendTestGate()
        let sendService = MockOutboundMessageSendService(context: viewContext)
        sendService.sendNewGate = sendGate
        let syncPerformer = MockCoordinatorSyncPerformer()
        let mutationTracker = MockOutboundSendMutationTracker()
        let coordinator = makeCoordinator(
            sendService: sendService,
            syncPerformer: syncPerformer,
            mutationTracker: mutationTracker
        )
        var successIDs: [String] = []
        var failureIDs: [String] = []

        let optionalSubmission = try await coordinator.send(
            .compose(
                .init(
                    recipientEmails: ["to@example.com"],
                    subject: "In flight",
                    body: "Body",
                    attachments: []
                )
            ),
            reconciliationHooks: .init(
                onSuccess: { success in successIDs.append(success.optimisticMessageID) },
                onFailure: { failure in failureIDs.append(failure.optimisticMessageID) }
            )
        )
        let submission = try XCTUnwrap(optionalSubmission)
        await sendGate.waitUntilStarted()

        outboundTaskRegistry.closeAdmission()
        var didDrain = false
        let drainTask = Task { @MainActor in
            await outboundTaskRegistry.cancelAndAwaitAll()
            didDrain = true
        }
        for _ in 0..<20 {
            await Task.yield()
        }
        XCTAssertFalse(didDrain, "Teardown must await an API call that ignores cancellation")
        XCTAssertTrue(successIDs.isEmpty)

        await sendGate.release()
        await drainTask.value

        XCTAssertTrue(didDrain)
        XCTAssertEqual(sendService.snapshot.sendNewCancellationObservations, [false])
        XCTAssertEqual(successIDs, [submission.optimisticMessageID])
        XCTAssertTrue(failureIDs.isEmpty)
        XCTAssertEqual(mutationTracker.successfulMutationIDs, [submission.optimisticMessageID])
        XCTAssertTrue(mutationTracker.failedMutationIDs.isEmpty)
        XCTAssertTrue(sendService.snapshot.failedOptimisticMessageIDs.isEmpty)
        XCTAssertEqual(syncPerformer.performIncrementalSyncCalls, 1)
    }

    func testSend_emptyRecipientsThrowsBeforeCreatingOptimisticMessage() async throws {
        // Revert-check: OutboundMessageCoordinator.send's noRecipients guard
        // used to return nil, so the catch below was never reached.
        let sendService = MockOutboundMessageSendService(context: viewContext)
        let mutationTracker = MockOutboundSendMutationTracker()
        let coordinator = makeCoordinator(
            sendService: sendService,
            syncPerformer: MockCoordinatorSyncPerformer(),
            mutationTracker: mutationTracker
        )

        do {
            _ = try await coordinator.send(
                .compose(.init(
                    recipientEmails: [],
                    subject: "Draft",
                    body: "Keep this draft",
                    attachments: [],
                    optimisticConversation: nil
                ))
            )
            XCTFail("Expected a noRecipients error")
        } catch {
            guard case GmailSendService.SendError.noRecipients = error else {
                return XCTFail("Expected noRecipients, got \(error)")
            }
        }

        XCTAssertTrue(sendService.snapshot.createOptimisticCalls.isEmpty)
        XCTAssertEqual(sendService.snapshot.remoteTransmissionCalls, 0)
        XCTAssertTrue(mutationTracker.pendingMutationIDs.isEmpty)
        let transition = outboundTaskRegistry.closeAdmission()
        XCTAssertEqual(outboundTaskRegistry.reopenAdmission(after: transition), .reopened)
    }

    func testSend_emptyListReplySurfacesErrorAndPreservesChatDraft() async throws {
        // Revert-check: returning nil for no recipients leaves sendErrorAlert nil.
        let context: NSManagedObjectContext = viewContext
        let authSession = makeTestAuthSession(userEmail: "me@example.com")
        let sendService = MockOutboundMessageSendService(context: context)
        let coordinator = makeCoordinator(
            sendService: sendService,
            syncPerformer: MockCoordinatorSyncPerformer(),
            authSession: authSession
        )
        let tokenManager = MockTokenManager()
        let dependencies = Dependencies(
            coreDataStack: CoreDataStack(persistentContainerForTesting: coreDataStack.persistentContainer),
            authSession: authSession,
            tokenManager: tokenManager,
            gmailAPIClient: GmailAPIClient(tokenManager: tokenManager),
            outboundMessageCoordinator: coordinator
        )
        let conversation = ConversationBuilder()
            .asList()
            .withListId("list.example.com")
            .visible()
            .recentlyActive()
            .build(in: context)
        try context.obtainPermanentIDs(for: [conversation])
        let viewModel = ChatViewModel(
            conversation: conversation,
            chatDependencies: chatDependencies(dependencies, context: context)
        )
        AttachmentPaths.setupDirectories()
        let attachmentID = "local_\(UUID().uuidString)"
        let attachmentPath = AttachmentPaths.originalPath(
            idOrUUID: attachmentID,
            ext: "txt"
        )
        XCTAssertTrue(AttachmentPaths.saveData(Data("draft attachment".utf8), to: attachmentPath))
        defer { AttachmentPaths.deleteFile(at: attachmentPath) }
        let attachment = AttachmentBuilder()
            .withId(attachmentID)
            .withFilename("draft.txt")
            .withLocalURL(attachmentPath)
            .build(in: context)
        viewModel.replyText = "Keep this draft"
        viewModel.composerState.attachments = [attachment]

        let result = await viewModel.sendReply()

        XCTAssertNil(result)
        XCTAssertEqual(viewModel.replyText, "Keep this draft")
        XCTAssertEqual(viewModel.composerState.attachments, [attachment])
        XCTAssertFalse(attachment.isDeleted)
        XCTAssertNil(attachment.message)
        XCTAssertFalse(viewModel.composerState.isSending)
        XCTAssertEqual(viewModel.sendErrorAlert?.title, "Couldn’t Send Reply")
        XCTAssertEqual(
            viewModel.sendErrorAlert?.message,
            GmailSendService.SendError.noRecipients.localizedDescription
        )
        XCTAssertTrue(sendService.snapshot.createOptimisticCalls.isEmpty)
        XCTAssertEqual(sendService.snapshot.remoteTransmissionCalls, 0)
    }

    func testSend_noteToSelfRepliesToAccountAddress() async throws {
        // Revert-check: removing ReplyMetadataBuilder's self-only fallback
        // leaves no recipients and prevents this send from reaching transport.
        let context: NSManagedObjectContext = viewContext
        let authSession = makeTestAuthSession(userEmail: "me@example.com", userName: "Me")
        let sendService = MockOutboundMessageSendService(context: context)
        let coordinator = makeCoordinator(
            sendService: sendService,
            syncPerformer: MockCoordinatorSyncPerformer(),
            authSession: authSession
        )
        let conversation = makeReplyConversation(in: context, friendEmail: "ME@example.com")
        try context.obtainPermanentIDs(for: [conversation])
        let optimisticSendService = GmailSendService(
            viewContext: context,
            authSession: authSession
        )
        let targetHandle = try await optimisticSendService.createOptimisticMessage(
            to: ["me@example.com"],
            body: "First note",
            subject: "Notes",
            threadId: "self-thread",
            senderEmail: "me@example.com",
            senderName: "Me",
            optimisticConversation: .existingConversation(
                ConversationReference(objectID: conversation.objectID)
            )
        )
        let target = try XCTUnwrap(
            try context.existingObject(with: targetHandle.optimisticMessageObjectID) as? Message
        )
        try optimisticSendService.recordRemoteSendAdmission(
            optimisticMessageID: targetHandle.optimisticMessageID
        )
        try optimisticSendService.recordRemoteCommittedSend(
            optimisticMessageID: targetHandle.optimisticMessageID,
            result: .init(messageId: "remote-self-note", threadId: "self-thread")
        )
        XCTAssertEqual(OutboundSendDeliveryState.resolve(for: target), .none)
        XCTAssertEqual(
            Set((target.participants ?? []).compactMap { $0.person?.email }),
            ["me@example.com"]
        )
        let completion = expectation(description: "note-to-self send completes")

        let result = try await coordinator.send(
            .reply(.init(
                context: .init(
                    conversationObjectID: conversation.objectID,
                    replyingToMessageObjectID: target.objectID,
                    optimisticConversation: .existingConversation(
                        ConversationReference(objectID: conversation.objectID)
                    )
                ),
                body: "Another note",
                attachments: []
            )),
            reconciliationHooks: .init(
                onSuccess: { _ in completion.fulfill() },
                onFailure: nil
            )
        )
        await fulfillment(of: [completion], timeout: 1.0)

        XCTAssertNotNil(result)
        XCTAssertEqual(sendService.snapshot.createOptimisticCalls.first?.recipients, ["me@example.com"])
        XCTAssertEqual(sendService.snapshot.sendReplyCalls.first?.recipients, ["me@example.com"])
        XCTAssertEqual(sendService.snapshot.sendReplyCalls.first?.subject, "Re: Notes")
        XCTAssertEqual(sendService.snapshot.remoteTransmissionCalls, 1)
    }

    func testSend_selfOnlyConversationDoesNotRedirectExternalTargetToSelf() async throws {
        let context: NSManagedObjectContext = viewContext
        let sendService = MockOutboundMessageSendService(context: context)
        let coordinator = makeCoordinator(
            sendService: sendService,
            syncPerformer: MockCoordinatorSyncPerformer()
        )
        let conversation = makeReplyConversation(in: context, friendEmail: "ME@example.com")
        let target = MessageBuilder()
            .withThreadId("stale-self-thread")
            .withSender(email: "friend@example.com")
            .withSubject("External reply")
            .inConversation(conversation)
            .build(in: context)
        addMessageParticipant(email: "friend@example.com", kind: .from, to: target)
        addMessageParticipant(email: "me@example.com", kind: .to, to: target)
        try context.obtainPermanentIDs(for: [conversation, target])

        do {
            _ = try await coordinator.send(
                .reply(.init(
                    context: .init(
                        conversationObjectID: conversation.objectID,
                        replyingToMessageObjectID: target.objectID,
                        optimisticConversation: .existingConversation(
                            ConversationReference(objectID: conversation.objectID)
                        )
                    ),
                    body: "Do not redirect this",
                    attachments: []
                ))
            )
            XCTFail("Expected a noRecipients error")
        } catch {
            guard case GmailSendService.SendError.noRecipients = error else {
                return XCTFail("Expected noRecipients, got \(error)")
            }
        }

        XCTAssertTrue(sendService.snapshot.createOptimisticCalls.isEmpty)
        XCTAssertTrue(sendService.snapshot.sendReplyCalls.isEmpty)
        XCTAssertEqual(sendService.snapshot.remoteTransmissionCalls, 0)
    }

    func testSend_selfOnlyConversationDoesNotRedirectRowlessExternalTargetToSelf() async throws {
        let context: NSManagedObjectContext = viewContext
        let sendService = MockOutboundMessageSendService(context: context)
        let coordinator = makeCoordinator(
            sendService: sendService,
            syncPerformer: MockCoordinatorSyncPerformer()
        )
        let conversation = makeReplyConversation(in: context, friendEmail: "ME@example.com")
        let target = MessageBuilder()
            .withThreadId("rowless-external-thread")
            .withSender(email: "friend@example.com")
            .withSubject("External reply")
            .inConversation(conversation)
            .build(in: context)
        try context.obtainPermanentIDs(for: [conversation, target])
        XCTAssertEqual(target.participants?.count ?? 0, 0)

        do {
            _ = try await coordinator.send(
                .reply(.init(
                    context: .init(
                        conversationObjectID: conversation.objectID,
                        replyingToMessageObjectID: target.objectID,
                        optimisticConversation: .existingConversation(
                            ConversationReference(objectID: conversation.objectID)
                        )
                    ),
                    body: "Do not redirect this",
                    attachments: []
                ))
            )
            XCTFail("Expected a noRecipients error")
        } catch {
            guard case GmailSendService.SendError.noRecipients = error else {
                return XCTFail("Expected noRecipients, got \(error)")
            }
        }

        XCTAssertTrue(sendService.snapshot.createOptimisticCalls.isEmpty)
        XCTAssertTrue(sendService.snapshot.sendReplyCalls.isEmpty)
        XCTAssertEqual(sendService.snapshot.remoteTransmissionCalls, 0)
    }

    func testSend_clearedTargetDoesNotRedirectRowlessExternalThreadToSelf() async throws {
        let context: NSManagedObjectContext = viewContext
        let authSession = makeTestAuthSession(userEmail: "me@example.com")
        let sendService = MockOutboundMessageSendService(context: context)
        let coordinator = makeCoordinator(
            sendService: sendService,
            syncPerformer: MockCoordinatorSyncPerformer(),
            authSession: authSession
        )
        let tokenManager = MockTokenManager()
        let dependencies = Dependencies(
            coreDataStack: CoreDataStack(persistentContainerForTesting: coreDataStack.persistentContainer),
            authSession: authSession,
            tokenManager: tokenManager,
            gmailAPIClient: GmailAPIClient(tokenManager: tokenManager),
            outboundMessageCoordinator: coordinator
        )
        let conversation = makeReplyConversation(in: context, friendEmail: "ME@example.com")
        let target = MessageBuilder()
            .withThreadId("cleared-external-thread")
            .withSender(email: "friend@example.com")
            .withSubject("External reply")
            .inConversation(conversation)
            .build(in: context)
        try context.obtainPermanentIDs(for: [conversation, target])
        XCTAssertEqual(target.participants?.count ?? 0, 0)
        let viewModel = ChatViewModel(
            conversation: conversation,
            chatDependencies: chatDependencies(dependencies, context: context)
        )
        viewModel.initializeReplyingTo(lastMessage: target)
        XCTAssertEqual(viewModel.replyingTo?.objectID, target.objectID)
        viewModel.replyingTo = nil
        viewModel.replyText = "Keep this draft"

        let result = await viewModel.sendReply()

        XCTAssertNil(result)
        XCTAssertNil(viewModel.replyingTo)
        XCTAssertEqual(viewModel.replyText, "Keep this draft")
        XCTAssertFalse(viewModel.composerState.isSending)
        XCTAssertEqual(
            viewModel.sendErrorAlert?.message,
            GmailSendService.SendError.noRecipients.localizedDescription
        )
        XCTAssertTrue(sendService.snapshot.createOptimisticCalls.isEmpty)
        XCTAssertTrue(sendService.snapshot.sendReplyCalls.isEmpty)
        XCTAssertEqual(sendService.snapshot.remoteTransmissionCalls, 0)
    }

    func testSend_rapidChatRepliesToOneConversationReachGmailInTapOrder() async throws {
        let sendService = MockOutboundMessageSendService(context: viewContext)
        let firstGate = OutboundSendTestGate()
        let secondGate = OutboundSendTestGate()
        sendService.sendReplyGatesByBody = ["First reply": firstGate, "Second reply": secondGate]
        let sync = MockCoordinatorSyncPerformer()
        let sequencer = OutboundConversationSendSequencer()
        let coordinator = makeCoordinator(
            sendService: sendService,
            syncPerformer: sync,
            sendSequencer: sequencer
        )
        let request = try makeChatReplyRequest(friendEmail: "rapid@example.com")

        let firstResult = try await coordinator.send(request("First reply"))
        let first = try XCTUnwrap(firstResult)
        await firstGate.waitUntilStarted()
        var secondAdmitted = false
        let secondTask = Task { @MainActor in
            let result = try await coordinator.send(request("Second reply"))
            secondAdmitted = true
            return result
        }
        await waitUntil { sequencer.suspendedTurnCount == 1 }

        // The second reply was accepted (the composer released at
        // persistence) but is parked strictly before its barrier while the
        // first is still at Gmail.
        // Revert-check: passing `sendOrderTurn: nil` from
        // `OutboundMessageCoordinator.send` to `executeInBackground` admits
        // the second reply now, ahead of the first's answer.
        XCTAssertFalse(secondAdmitted)
        XCTAssertEqual(sendService.snapshot.recordRemoteSendAdmissionCalls, [first.optimisticMessageID])
        XCTAssertEqual(sendService.snapshot.remoteTransmissionCalls, 1)

        await firstGate.release()
        let secondResult = try await secondTask.value
        let second = try XCTUnwrap(secondResult)
        await secondGate.waitUntilStarted()
        await waitUntil { sendService.fetchMessageSync(byID: first.optimisticMessageID) == nil }
        await Task.yield()
        XCTAssertEqual(sync.performIncrementalSyncCalls, 0)
        await secondGate.release()
        await waitUntil { sync.performIncrementalSyncCalls == 1 }

        XCTAssertEqual(
            sendService.snapshot.recordRemoteSendAdmissionCalls,
            [first.optimisticMessageID, second.optimisticMessageID]
        )
        XCTAssertEqual(sendService.snapshot.sendReplyCalls.map(\.body), ["First reply", "Second reply"])
        XCTAssertEqual(sendService.snapshot.remoteTransmissionCalls, 2)
    }

    func testSend_composeToConversationWithInFlightChatReply_transmitsWithoutWaiting() async throws {
        try await assertComposerSendIsNotParkedBehindInFlightChatReply { conversation in
            .compose(
                .init(
                    recipientEmails: ["fifo-scope@example.com"],
                    subject: "Separate thought",
                    body: "Sent from ComposeView",
                    attachments: [],
                    optimisticConversation: .existingConversation(conversation)
                )
            )
        }
    }

    func testSend_forwardToConversationWithInFlightChatReply_transmitsWithoutWaiting() async throws {
        try await assertComposerSendIsNotParkedBehindInFlightChatReply { conversation in
            .forward(
                .init(
                    recipientEmails: ["fifo-scope@example.com"],
                    subject: "Fwd: Plans",
                    body: "Sent from ComposeView",
                    attachments: [],
                    forwardedPlainTextBody: "Forwarded body",
                    forwardedHTMLBody: nil,
                    forwardedInlineAttachmentInfos: [],
                    optimisticConversation: .existingConversation(conversation)
                )
            )
        }
    }

    func testSend_chatReplyToConversationWithInFlightCompose_isNotParkedBehindIt() async throws {
        let sendService = MockOutboundMessageSendService(context: viewContext)
        // Holds every `sendNew` (the compose) at Gmail after admission.
        let composeGate = OutboundSendTestGate()
        sendService.sendNewGate = composeGate
        let sequencer = OutboundConversationSendSequencer()
        let coordinator = makeCoordinator(
            sendService: sendService,
            syncPerformer: MockCoordinatorSyncPerformer(),
            sendSequencer: sequencer
        )
        let request = try makeChatReplyRequest(friendEmail: "fifo-hold@example.com")
        // Establish the conversation through a reply that completes.
        let anchorResult = try await coordinator.send(request("Earlier reply"))
        let conversation = try XCTUnwrap(anchorResult?.conversationReference)
        await waitUntil { sendService.snapshot.remoteTransmissionCalls == 1 }

        _ = try await coordinator.send(
            .compose(
                .init(
                    recipientEmails: ["fifo-hold@example.com"],
                    subject: "Large attachment",
                    body: "Still uploading",
                    attachments: [],
                    optimisticConversation: .existingConversation(conversation)
                )
            )
        )
        await composeGate.waitUntilStarted()

        var replyAdmitted = false
        let replyTask = Task { @MainActor in
            let result = try await coordinator.send(request("Reply while compose uploads"))
            replyAdmitted = true
            return result
        }
        // The mock counts a transmission on the detached send worker after
        // `beforeTransmission` returns, which nothing orders before the
        // MainActor flag write, so the count joins the wait condition rather
        // than being read the instant the flag flips.
        await waitUntil { replyAdmitted && sendService.snapshot.remoteTransmissionCalls == 3 }

        // Revert-check: making `OutboundMessageRequest.takesConversationSendTurn`
        // return true for `.compose` gives the compose a turn it holds until
        // Gmail answers, so this reply parks in the sequencer and is never
        // admitted while the compose uploads.
        XCTAssertTrue(replyAdmitted)
        XCTAssertEqual(sequencer.suspendedTurnCount, 0)
        XCTAssertEqual(sendService.snapshot.remoteTransmissionCalls, 3)

        await composeGate.release()
        _ = try await replyTask.value
    }

    /// Sends a chat reply that stays at Gmail (a photo upload), then a
    /// ComposeView request built by `makeRequest` into the same conversation,
    /// and asserts the latter reaches its barrier while the reply is still
    /// in flight.
    private func assertComposerSendIsNotParkedBehindInFlightChatReply(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ makeRequest: (ConversationReference) -> OutboundMessageRequest
    ) async throws {
        let sendService = MockOutboundMessageSendService(context: viewContext)
        let replyGate = OutboundSendTestGate()
        sendService.sendReplyGatesByBody = ["Photo reply": replyGate]
        let sequencer = OutboundConversationSendSequencer()
        let coordinator = makeCoordinator(
            sendService: sendService,
            syncPerformer: MockCoordinatorSyncPerformer(),
            sendSequencer: sequencer
        )
        let request = try makeChatReplyRequest(friendEmail: "fifo-scope@example.com")

        let replyResult = try await coordinator.send(request("Photo reply"))
        let reply = try XCTUnwrap(replyResult, file: file, line: line)
        let conversation = try XCTUnwrap(reply.conversationReference, file: file, line: line)
        await replyGate.waitUntilStarted()

        var composerSendAdmitted = false
        let composerRequest = makeRequest(conversation)
        let composerTask = Task { @MainActor in
            let result = try await coordinator.send(composerRequest)
            composerSendAdmitted = true
            return result
        }
        // The mock counts a transmission on the detached send worker after
        // `beforeTransmission` returns, which nothing orders before the
        // MainActor flag write, so the count joins the wait condition rather
        // than being read the instant the flag flips.
        await waitUntil(file: file, line: line) {
            composerSendAdmitted && sendService.snapshot.remoteTransmissionCalls == 2
        }

        // ComposeView keeps its sheet and spinner until admission; it must
        // not wait out the chat reply's upload.
        // Revert-check: making `OutboundMessageRequest.takesConversationSendTurn`
        // return true for `.compose` / `.forward` parks this send in the
        // sequencer behind the reply, and it is never admitted while the
        // reply is in flight.
        XCTAssertTrue(composerSendAdmitted, file: file, line: line)
        XCTAssertEqual(sequencer.suspendedTurnCount, 0, file: file, line: line)
        let snapshot = sendService.snapshot
        XCTAssertEqual(snapshot.sendNewCalls.count, 1, file: file, line: line)
        XCTAssertEqual(snapshot.remoteTransmissionCalls, 2, file: file, line: line)
        XCTAssertEqual(snapshot.recordRemoteSendAdmissionCalls.first, reply.optimisticMessageID, file: file, line: line)

        await replyGate.release()
        _ = try await composerTask.value
    }

    func testSend_chatReplyPreBarrierFailureResolvesAdmissionWithRetainedNotSentRow() async throws {
        let sendService = MockOutboundMessageSendService(context: viewContext)
        sendService.sendReplyPreflightError = GmailSendService.SendError.apiError("token refresh failed")
        let mutationTracker = MockOutboundSendMutationTracker()
        let coordinator = makeCoordinator(
            sendService: sendService,
            syncPerformer: MockCoordinatorSyncPerformer(),
            mutationTracker: mutationTracker
        )
        let request = try makeChatReplyRequest(friendEmail: "not-sent@example.com")
        var persistedResult: OutboundMessageResult?

        // Revert-check: dropping `preTransmissionFailureDisposition:` from
        // `OutboundMessageCoordinator.send`'s `executeInBackground` call
        // (so it defaults to `.rollBackToComposer`) rolls the reply back and
        // throws here: the bubble disappears instead of reading "Not sent".
        let admittedResult = try await coordinator.send(
            request("Reply that never left"),
            onOptimisticMessagePersisted: { persistedResult = $0 }
        )
        let result = try XCTUnwrap(admittedResult)

        XCTAssertEqual(persistedResult?.optimisticMessageID, result.optimisticMessageID)
        let snapshot = sendService.snapshot
        XCTAssertEqual(snapshot.retainedOptimisticMessageIDs, [result.optimisticMessageID])
        XCTAssertTrue(snapshot.rolledBackOptimisticMessageIDs.isEmpty)
        XCTAssertNotNil(sendService.fetchMessageSync(byID: result.optimisticMessageID))
        XCTAssertTrue(snapshot.recordRemoteSendAdmissionCalls.isEmpty)
        XCTAssertEqual(snapshot.remoteTransmissionCalls, 0)
        XCTAssertEqual(mutationTracker.failedMutationIDs, [result.optimisticMessageID])
        XCTAssertEqual(mutationTracker.pendingMutationCount, 0)
    }

    func testSend_chatReplyRolledBackWhileAnotherReplyOfTheChatIsUnpersisted_isRetainedAsNotSent() async throws {
        let sendService = MockOutboundMessageSendService(context: viewContext)
        // A cancellation before the barrier with no recorded cause rolls a
        // chat reply back.
        sendService.sendReplyPreflightError = CancellationError()
        let mutationTracker = MockOutboundSendMutationTracker()
        let coordinator = makeCoordinator(
            sendService: sendService,
            syncPerformer: MockCoordinatorSyncPerformer(),
            mutationTracker: mutationTracker
        )
        // Another reply of the chat is unpersisted when the rollback would be
        // made (`ChatReplyComposerDirectory.hasUnpersistedSend(for:besides:)`).
        let request = try makeChatReplyRequest(
            friendEmail: "held-draft@example.com",
            storedDraftIsHeld: { true }
        )

        // Revert-check: dropping `storedReplyDraftIsHeld:` from
        // `OutboundMessageCoordinator.send`'s `executeInBackground` call (so
        // it defaults to answering no) rolls the reply back and throws here,
        // its text written into the stored draft the other send's
        // transaction removes.
        let admittedResult = try await coordinator.send(
            request("Reply rolled back while another is unpersisted"),
            onOptimisticMessagePersisted: { _ in }
        )
        let result = try XCTUnwrap(admittedResult)

        let snapshot = sendService.snapshot
        XCTAssertEqual(snapshot.retainedOptimisticMessageIDs, [result.optimisticMessageID])
        XCTAssertTrue(snapshot.rolledBackOptimisticMessageIDs.isEmpty)
        XCTAssertNotNil(sendService.fetchMessageSync(byID: result.optimisticMessageID))
        XCTAssertEqual(snapshot.remoteTransmissionCalls, 0)
        XCTAssertEqual(mutationTracker.failedMutationIDs, [result.optimisticMessageID])
    }

    func testSend_chatReplyRolledBackWithNoOtherReplyUnpersisted_isRolledBack() async throws {
        let sendService = MockOutboundMessageSendService(context: viewContext)
        sendService.sendReplyPreflightError = CancellationError()
        let coordinator = makeCoordinator(
            sendService: sendService,
            syncPerformer: MockCoordinatorSyncPerformer(),
            mutationTracker: MockOutboundSendMutationTracker()
        )
        let request = try makeChatReplyRequest(
            friendEmail: "no-held-draft@example.com",
            storedDraftIsHeld: { false }
        )
        var persistedResult: OutboundMessageResult?

        do {
            _ = try await coordinator.send(
                request("Reply rolled back"),
                onOptimisticMessagePersisted: { persistedResult = $0 }
            )
            XCTFail("A rolled-back reply must not resolve admission")
        } catch {}

        // The rollback hands the reply back through the stored draft, as
        // before: nothing else writes it meanwhile.
        let rolledBackID = try XCTUnwrap(persistedResult?.optimisticMessageID)
        let snapshot = sendService.snapshot
        XCTAssertEqual(snapshot.rolledBackOptimisticMessageIDs, [rolledBackID])
        XCTAssertTrue(snapshot.retainedOptimisticMessageIDs.isEmpty)
    }

    /// A chat reply that account teardown stops while its optimistic message
    /// is being created, after the creation's own cancellation checks, is
    /// rolled back by the coordinator itself, before its hand-off. While
    /// another reply of the chat is unpersisted it is kept as "Not sent"
    /// instead, as the orchestrator keeps one: rolled back, it was written
    /// into the stored draft, which that other reply's transaction removes
    /// whole, and its text was then in memory only, in the composer it was
    /// handed back to, until that send ended. The real `GmailSendService`,
    /// coordinator and view model.
    ///
    /// HONEST SCOPE: the other reply is a registration in the composer
    /// directory and a creation made with the send service directly, not a
    /// second view model's send through the coordinator. Under the teardown
    /// its creation would have to pass its own checks before `closeAdmission`
    /// and save after this rollback, an interleaving nothing here can order.
    func testSend_chatReplyTornDownDuringCreationWhileAnotherReplyOfTheChatIsUnpersisted_staysStoredThroughThatSendsTransaction() async throws {
        let registry: OutboundTaskRegistry = outboundTaskRegistry
        let fixture = try makeRealChatReplySendFixture(friendEmail: "held-draft@example.com")
        let teardown = atFirstOptimisticSendSave { _ in
            _ = registry.closeAdmission()
        }
        defer { NotificationCenter.default.removeObserver(teardown) }
        // Another reply of the chat, from the chat opened again, has been
        // tapped and has not made its optimistic message durable yet.
        let otherReply = fixture.composerDirectory.beginUnpersistedSend(for: fixture.conversation.objectID)
        let viewModel = fixture.viewModel
        viewModel.replyText = "Reply torn down during creation"
        var persistedResult: OutboundMessageResult?

        let result = await viewModel.sendReply(onOptimisticMessagePersisted: { persistedResult = $0 })
        // That other reply now persists: its optimistic transaction removes
        // the conversation's stored draft whole (`ChatReplyDraftStore.remove`).
        _ = try await fixture.sendService.createOptimisticMessage(
            to: fixture.replyMetadata.recipientEmails,
            body: "The other reply",
            subject: fixture.replyMetadata.subject,
            threadId: fixture.replyMetadata.threadId,
            optimisticConversation: .existingConversation(.init(objectID: fixture.conversation.objectID)),
            replyMetadata: fixture.replyMetadata
        )

        // What a process killed now finds in the store.
        // Revert-check: passing `storedReplyDraftIsHeld: { false }` from
        // `OutboundMessageCoordinator.rollBackBeforeHandOff` rolls the reply
        // back: its message is deleted, its text is written into the stored
        // draft, the other reply's transaction removes that, and the store
        // holds it nowhere (0 here), the composer's copy being held unsaved.
        XCTAssertEqual(try storedMessageCount(withBodyText: "Reply torn down during creation"), 1)
        XCTAssertNil(try storedReplyDraftText(conversationID: fixture.conversation.id))
        let kept = try XCTUnwrap(result)
        XCTAssertEqual(persistedResult?.optimisticMessageID, kept.optimisticMessageID)
        let message = try XCTUnwrap(fixture.sendService.fetchMessageSync(byID: kept.optimisticMessageID))
        XCTAssertEqual(OutboundSendDeliveryState.resolve(for: message), .notSent)
        XCTAssertEqual(viewModel.replyText, "")
        XCTAssertNil(viewModel.sendErrorAlert)

        otherReply.end()
        await viewModel.waitForScheduledReplyDraftSave()
    }

    /// A chat reply that account teardown stops while its optimistic message
    /// is being created, and whose rollback cannot write the stored draft
    /// (its stored envelope is unreadable), is kept as "Not sent" by the
    /// rollback (`PreTransmissionRollbackOutcome.retainedAsNotSent`). The
    /// coordinator then reports it kept: the bubble owns the reply, and the
    /// composer does not get it back as well. The real `GmailSendService`,
    /// coordinator and view model.
    func testSend_chatReplyTornDownDuringCreationWhoseRollbackCannotWriteTheDraft_isNotHandedBackToTheComposer() async throws {
        let registry: OutboundTaskRegistry = outboundTaskRegistry
        let fixture = try makeRealChatReplySendFixture(friendEmail: "unwritable-draft@example.com")
        let teardown = atFirstOptimisticSendSave { record in
            _ = registry.closeAdmission()
            // What the rollback reads to write the reply into the draft.
            record.replyEnvelopeData = Data("not an envelope".utf8)
        }
        defer { NotificationCenter.default.removeObserver(teardown) }
        let viewModel = fixture.viewModel
        viewModel.replyText = "Reply whose draft cannot be written"
        var persistedCount = 0

        let result = await viewModel.sendReply(onOptimisticMessagePersisted: { _ in persistedCount += 1 })

        // Revert-check: throwing on `.retainedAsNotSent` from
        // `OutboundMessageCoordinator.rollBackBeforeHandOff` in `send`'s
        // preparation, as before, gives the reply back to the composer:
        // "Reply whose draft cannot be written" is in the field and in the
        // "Not sent" bubble, and the result is nil.
        XCTAssertEqual(viewModel.replyText, "")
        let kept = try XCTUnwrap(result)
        XCTAssertEqual(persistedCount, 1)
        let message = try XCTUnwrap(fixture.sendService.fetchMessageSync(byID: kept.optimisticMessageID))
        XCTAssertEqual(message.bodyText, "Reply whose draft cannot be written")
        XCTAssertEqual(OutboundSendDeliveryState.resolve(for: message), .notSent)
        XCTAssertNil(try storedReplyDraftText(conversationID: fixture.conversation.id))
        XCTAssertNil(viewModel.sendErrorAlert)
        XCTAssertFalse(viewModel.composerState.isSending)

        await viewModel.waitForScheduledReplyDraftSave()
    }

    /// Account teardown landing after a chat reply's creation has passed the
    /// coordinator's first check stops it at the second, before its hand-off.
    /// That rollback follows the same rule: while another reply of the chat
    /// is unpersisted, the reply is kept as "Not sent" and reported kept.
    func testSend_chatReplyTornDownBeforeItsHandOffWhileAnotherReplyOfTheChatIsUnpersisted_isRetainedAsNotSent() async throws {
        let registry: OutboundTaskRegistry = outboundTaskRegistry
        let sendService = MockOutboundMessageSendService(context: viewContext)
        // Queued from inside the creation, so it runs after the coordinator's
        // first check, which follows the creation with no await, and before
        // the send resumes from its preparation.
        sendService.afterOptimisticCreation = {
            Task { @MainActor in
                _ = registry.closeAdmission()
            }
        }
        let mutationTracker = MockOutboundSendMutationTracker()
        let coordinator = makeCoordinator(
            sendService: sendService,
            syncPerformer: MockCoordinatorSyncPerformer(),
            mutationTracker: mutationTracker
        )
        let request = try makeChatReplyRequest(
            friendEmail: "held-before-hand-off@example.com",
            storedDraftIsHeld: { true }
        )
        var persistedResult: OutboundMessageResult?

        // Revert-check: calling `rollbackOptimisticMessageBeforeTransmission`
        // and throwing in `OutboundMessageCoordinator.send`'s second
        // `checkActive` catch, as before, rolls the reply back and throws
        // here.
        let admittedResult = try await coordinator.send(
            request("Reply torn down before its hand-off"),
            onOptimisticMessagePersisted: { persistedResult = $0 }
        )
        let result = try XCTUnwrap(admittedResult)

        XCTAssertEqual(persistedResult?.optimisticMessageID, result.optimisticMessageID)
        let snapshot = sendService.snapshot
        XCTAssertEqual(snapshot.retainedOptimisticMessageIDs, [result.optimisticMessageID])
        XCTAssertTrue(snapshot.rolledBackOptimisticMessageIDs.isEmpty)
        XCTAssertNotNil(sendService.fetchMessageSync(byID: result.optimisticMessageID))
        XCTAssertTrue(snapshot.sendReplyCalls.isEmpty)
        XCTAssertEqual(snapshot.remoteTransmissionCalls, 0)
        XCTAssertEqual(mutationTracker.pendingMutationCount, 0)
    }

    private struct RealChatReplySendFixture {
        let sendService: GmailSendService
        let composerDirectory: ChatReplyComposerDirectory
        let conversation: Conversation
        let viewModel: ChatViewModel
        let replyMetadata: OutboundMessageRequest.ReplyMetadata
    }

    /// A chat with one message from a friend, saved, and a view model whose
    /// replies go through a real coordinator to a real `GmailSendService`,
    /// which writes the optimistic graph through the view context: its save
    /// is then on the main actor, inside the creation
    /// (`atFirstOptimisticSendSave`).
    private func makeRealChatReplySendFixture(friendEmail: String) throws -> RealChatReplySendFixture {
        let context: NSManagedObjectContext = viewContext
        let authSession = makeTestAuthSession(userEmail: "me@example.com")
        let serializer = ConversationRollupMutationSerializer()
        let sendService = GmailSendService(
            viewContext: context,
            authSession: authSession,
            conversationMutationSerializer: serializer,
            optimisticWriteRoute: { _ in .viewContext }
        )
        let coordinator = makeCoordinator(
            sendService: sendService,
            syncPerformer: MockCoordinatorSyncPerformer(),
            authSession: authSession
        )
        let tokenManager = MockTokenManager()
        let dependencies = Dependencies(
            coreDataStack: CoreDataStack(persistentContainerForTesting: coreDataStack.persistentContainer),
            authSession: authSession,
            tokenManager: tokenManager,
            gmailAPIClient: GmailAPIClient(tokenManager: tokenManager),
            outboundMessageCoordinator: coordinator
        )
        let conversation = makeReplyConversation(in: context, friendEmail: friendEmail)
        let threadID = "thread-\(UUID().uuidString)"
        let target = MessageBuilder()
            .withId("target-\(UUID().uuidString)")
            .withThreadId(threadID)
            .withSubject("Plans")
            .withSender(email: friendEmail, name: "Friend")
            .withBody("Original body")
            .inConversation(conversation)
            .build(in: context)
        target.messageId = "<\(target.id)@example.com>"
        try context.obtainPermanentIDs(for: [conversation, target])
        try context.save()
        let composerDirectory = ChatReplyComposerDirectory()
        let viewModel = ChatViewModel(
            conversation: conversation,
            chatDependencies: chatDependencies(dependencies, context: context),
            conversationMutationSerializer: serializer,
            composerDirectory: composerDirectory
        )
        viewModel.initializeReplyingTo(lastMessage: target)
        return RealChatReplySendFixture(
            sendService: sendService,
            composerDirectory: composerDirectory,
            conversation: conversation,
            viewModel: viewModel,
            replyMetadata: OutboundMessageRequest.ReplyMetadata(
                recipientEmails: [friendEmail],
                fromEmail: "me@example.com",
                fromName: nil,
                subject: "Re: Plans",
                threadId: threadID,
                inReplyTo: target.messageId,
                references: [],
                originalMessage: nil
            )
        )
    }

    /// Runs `action` once, in the first save of the suite's view context that
    /// stores an optimistic send's record: inside the send's creation, after
    /// the cancellation checks of its gate and turns, before it returns to the
    /// coordinator's first check. The registry already expects a
    /// `closeAdmission` from inside a save (`admitTransmission`).
    private func atFirstOptimisticSendSave(
        _ action: @escaping @MainActor @Sendable (OutboundSendMutationRecord) -> Void
    ) -> NSObjectProtocol {
        let hasRun = FirstSaveFlag()
        return NotificationCenter.default.addObserver(
            forName: .NSManagedObjectContextDidSave,
            object: viewContext,
            queue: nil
        ) { notification in
            MainActor.assumeIsolated {
                let inserted = notification.userInfo?[NSInsertedObjectsKey] as? Set<NSManagedObject> ?? []
                guard !hasRun.value,
                      let record = inserted.lazy.compactMap({ $0 as? OutboundSendMutationRecord }).first else {
                    return
                }
                hasRun.value = true
                action(record)
            }
        }
    }

    /// Counted on a context of its own, so what the view context holds
    /// unsaved is left out: what a process killed now would find.
    private func storedMessageCount(withBodyText bodyText: String) throws -> Int {
        let storeContext = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        storeContext.persistentStoreCoordinator = viewContext.persistentStoreCoordinator
        let request = NSFetchRequest<Message>(entityName: "Message")
        request.predicate = NSPredicate(format: "bodyText == %@", bodyText)
        return try storeContext.count(for: request)
    }

    /// The stored draft's text, read on a context of its own.
    private func storedReplyDraftText(conversationID: UUID) throws -> String? {
        let storeContext = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        storeContext.persistentStoreCoordinator = viewContext.persistentStoreCoordinator
        return try ChatReplyDraftStore(context: storeContext).load(conversationID: conversationID)?.0.text
    }

    /// A chat reply to a fresh one-to-one conversation's only message, built
    /// the way `ChatViewModel.sendReply` builds it.
    private func makeChatReplyRequest(
        friendEmail: String,
        storedDraftIsHeld: @escaping @MainActor @Sendable () -> Bool = { false }
    ) throws -> (String) -> OutboundMessageRequest {
        let conversation = makeReplyConversation(in: viewContext, friendEmail: friendEmail)
        let replyingTo = MessageBuilder()
            .withId("target-\(UUID().uuidString)")
            .withThreadId("thread-\(UUID().uuidString)")
            .withSubject("Plans")
            .withSender(email: friendEmail, name: "Friend")
            .withBody("Original body")
            .inConversation(conversation)
            .build(in: viewContext)
        try viewContext.obtainPermanentIDs(for: [conversation, replyingTo])
        replyingTo.messageId = "<\(replyingTo.id)@example.com>"
        let conversationObjectID = conversation.objectID
        let replyingToObjectID = replyingTo.objectID
        return { body in
            .reply(
                .init(
                    context: .init(
                        conversationObjectID: conversationObjectID,
                        replyingToMessageObjectID: replyingToObjectID,
                        optimisticConversation: .existingConversation(
                            ConversationReference(objectID: conversationObjectID)
                        )
                    ),
                    body: body,
                    attachments: [],
                    preTransmissionFailureDisposition: .retainAsNotSent,
                    storedDraftIsHeld: storedDraftIsHeld
                )
            )
        }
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

    /// `ComposeSendOrchestrator` calls `onSuccess` before it starts the
    /// post-send sync, so a test resumed by the success hook can run before
    /// the sync is counted. Asserting the count right away failed CI
    /// intermittently (0 vs 1); this waits for the sync, then checks it ran
    /// once. A test that drains the send (`cancelAndAwaitAll`) can assert
    /// the count directly.
    ///
    /// HONEST SCOPE: no production change backs this. Delaying the sync in
    /// `ComposeSendOrchestrator.executeInBackground` by 200 ms failed every
    /// caller with a direct assertion and passes with this helper.
    private func assertPostSendSyncRanOnce(
        _ syncPerformer: MockCoordinatorSyncPerformer,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await waitUntil(file: file, line: line) { syncPerformer.performIncrementalSyncCalls >= 1 }
        XCTAssertEqual(syncPerformer.performIncrementalSyncCalls, 1, file: file, line: line)
    }

    private func makeCoordinator(
        sendService: any OutboundMessageSendServicing,
        syncPerformer: MockCoordinatorSyncPerformer,
        authSession: AuthSession? = nil,
        mutationTracker: MockOutboundSendMutationTracker? = nil,
        replyQuotedHTMLResolver: ReplyQuotedHTMLResolver? = nil,
        sendSequencer: OutboundConversationSendSequencer? = nil
    ) -> OutboundMessageCoordinator {
        let resolvedAuthSession = authSession ?? makeTestAuthSession(userEmail: "me@example.com")
        return OutboundMessageCoordinator(
            sendService: sendService,
            syncPerformer: syncPerformer,
            messageFormatBuilder: MessageFormatBuilder(authSession: resolvedAuthSession),
            outboundReplyContextBuilder: OutboundReplyContextBuilder(
                viewContext: viewContext,
                replyMetadataBuilder: ReplyMetadataBuilder(authSession: resolvedAuthSession),
                replyHTMLContentLoader: HTMLContentLoader(
                    contentHandler: htmlContentHandler,
                    sanitizer: .shared
                ),
                replyQuotedHTMLResolver: replyQuotedHTMLResolver
            ),
            mutationTracker: mutationTracker ?? MockOutboundSendMutationTracker(),
            outboundTaskRegistry: outboundTaskRegistry,
            // Never `.shared`: a turn leaked by one test must not park
            // another test's sends to a reused conversation URI.
            sendSequencer: sendSequencer ?? OutboundConversationSendSequencer()
        )
    }

    private func makeReplyConversation(
        in context: NSManagedObjectContext,
        friendEmail: String
    ) -> Conversation {
        let conversation = ConversationBuilder()
            .withDisplayName("Reply Thread")
            .visible()
            .recentlyActive()
            .build(in: context)

        let me = PersonBuilder()
            .withEmail("me@example.com")
            .noDisplayName()
            .build(in: context)

        let friend = PersonBuilder()
            .withEmail(friendEmail)
            .withDisplayName("Friend")
            .build(in: context)

        let meParticipant = context.insertTestObject(ConversationParticipant.self)
        meParticipant.id = UUID()
        meParticipant.person = me
        meParticipant.participantRole = .normal
        meParticipant.conversation = conversation

        let friendParticipant = context.insertTestObject(ConversationParticipant.self)
        friendParticipant.id = UUID()
        friendParticipant.person = friend
        friendParticipant.participantRole = .normal
        friendParticipant.conversation = conversation

        return conversation
    }

    private func addMessageParticipant(
        email: String,
        kind: ParticipantKind,
        to message: Message
    ) {
        let person = PersonBuilder()
            .withEmail(email)
            .noDisplayName()
            .build(in: viewContext)
        let participant = viewContext.insertTestObject(MessageParticipant.self)
        participant.id = UUID()
        participant.participantKind = kind
        participant.person = person
        participant.message = message
    }

    private func makeTestAuthSession(
        userEmail: String? = nil,
        userName: String? = nil
    ) -> AuthSession {
        let authSession = AuthSession(
            tokenManagerProvider: { MockTokenManager() },
            keychainService: MockKeychainService(),
            userDefaults: UserDefaults(suiteName: "OutboundMessageCoordinatorTests.\(UUID().uuidString)")!,
            clearConversationCaches: {},
            cleanupDownloads: {},
            resetCoreDataStore: {},
            clearAttachmentCache: {}
        )
        authSession.userEmail = userEmail
        authSession.userName = userName
        return authSession
    }
}

@MainActor
private final class MockCoordinatorSyncPerformer: IncrementalSyncPerforming {
    private(set) var performIncrementalSyncCalls = 0

    func performIncrementalSync() async throws {
        performIncrementalSyncCalls += 1
    }
}

private final class MockOutboundMessageSendService: OutboundMessageSendServicing {
    struct CreateOptimisticCall {
        let recipients: [String]
        let body: String
        let subject: String?
        let threadId: String?
        let chatPreviewText: String?
        let senderEmail: String?
        let senderName: String?
        let optimisticConversation: OptimisticConversationReference?
        let attachmentReferences: [LocalAttachmentReference]
    }

    struct SendNewCall {
        let recipients: [String]
        let body: String
        let htmlBody: String?
        let subject: String?
        let inlineAttachmentContentIDs: [String]
    }

    struct SendReplyCall {
        let recipients: [String]
        let fromEmail: String?
        let fromName: String?
        let body: String
        let subject: String
        let threadId: String
        let inReplyTo: String?
        let references: [String]
        let originalMessage: QuotedMessage?
    }

    struct Snapshot {
        let createOptimisticCalls: [CreateOptimisticCall]
        let createdOptimisticMessageObjectIDs: [NSManagedObjectID]
        let sendNewCalls: [SendNewCall]
        let sendReplyCalls: [SendReplyCall]
        let markAttachmentsAsUploadingCalls: [[LocalAttachmentReference]]
        let failedOptimisticMessageIDs: [String]
        let rolledBackOptimisticMessageIDs: [String]
        let sendNewCancellationObservations: [Bool]
        let sendNewPreflightCancellationObservations: [Bool]
        let recordRemoteSendAdmissionCalls: [String]
        let remoteTransmissionCalls: Int
        let retainedOptimisticMessageIDs: [String]
    }

    private let context: NSManagedObjectContext
    private let queue = DispatchQueue(label: "OutboundMessageCoordinatorTests.MockSendService")
    private var optimisticMessages: [String: Message] = [:]
    private var remoteCommittedResults: [String: GmailSendService.SendResult] = [:]
    private var createCalls: [CreateOptimisticCall] = []
    private var createdOptimisticMessageObjectIDs: [NSManagedObjectID] = []
    private var newCalls: [SendNewCall] = []
    private var replyCalls: [SendReplyCall] = []
    private var markUploadingCalls: [[LocalAttachmentReference]] = []
    private var failedOptimisticMessageIDs: [String] = []
    private var rolledBackOptimisticMessageIDs: [String] = []
    private var sendNewCancellationObservations: [Bool] = []
    private var sendNewPreflightCancellationObservations: [Bool] = []
    private var recordRemoteSendAdmissionCalls: [String] = []
    private var remoteTransmissionCalls = 0
    private var retainedOptimisticMessageIDs: [String] = []
    var sendDelayNanoseconds: UInt64 = 0
    /// Fails `sendReply` before it invokes `beforeTransmission`, the way a
    /// failed token refresh or attachment read does.
    var sendReplyPreflightError: Error?
    /// Holds `sendReply` for these bodies after admission (an upload in
    /// flight at Gmail).
    var sendReplyGatesByBody: [String: OutboundSendTestGate] = [:]
    var sendNewError: Error?
    var sendReplyError: Error?
    var optimisticCreationGate: OutboundSendTestGate?
    /// Runs at the end of `createOptimisticMessage`, with no await before the
    /// coordinator's check that follows it.
    var afterOptimisticCreation: (@MainActor () -> Void)?
    var sendNewPreflightGate: OutboundSendTestGate?
    var sendNewPreflightError: Error?
    var sendNewGate: OutboundSendTestGate?

    init(context: NSManagedObjectContext) {
        self.context = context
    }

    var snapshot: Snapshot {
        queue.sync {
            Snapshot(
                createOptimisticCalls: createCalls,
                createdOptimisticMessageObjectIDs: createdOptimisticMessageObjectIDs,
                sendNewCalls: newCalls,
                sendReplyCalls: replyCalls,
                markAttachmentsAsUploadingCalls: markUploadingCalls,
                failedOptimisticMessageIDs: failedOptimisticMessageIDs,
                rolledBackOptimisticMessageIDs: rolledBackOptimisticMessageIDs,
                sendNewCancellationObservations: sendNewCancellationObservations,
                sendNewPreflightCancellationObservations: sendNewPreflightCancellationObservations,
                recordRemoteSendAdmissionCalls: recordRemoteSendAdmissionCalls,
                remoteTransmissionCalls: remoteTransmissionCalls,
                retainedOptimisticMessageIDs: retainedOptimisticMessageIDs
            )
        }
    }

    @MainActor
    func createOptimisticMessage(
        to recipients: [String],
        body: String,
        subject: String?,
        threadId: String?,
        attachments: [OutboundMessageRequest.AttachmentContext],
        chatPreviewText: String?,
        senderEmail: String?,
        senderName: String?,
        optimisticConversation: OptimisticConversationReference?,
        replyMetadata: OutboundMessageRequest.ReplyMetadata?,
        forwardEnvelope: StoredForwardEnvelope?,
        composeDraft: ComposeDraftHandOff?
    ) async throws -> OptimisticSendHandle {
        if let optimisticCreationGate {
            await optimisticCreationGate.waitUntilReleased()
        }
        queue.sync {
            createCalls.append(
                CreateOptimisticCall(
                    recipients: recipients,
                    body: body,
                    subject: subject,
                    threadId: threadId,
                    chatPreviewText: chatPreviewText,
                    senderEmail: senderEmail,
                    senderName: senderName,
                    optimisticConversation: optimisticConversation,
                    attachmentReferences: attachments.map(\.localAttachmentReference)
                )
            )
        }

        let conversation: Conversation
        if let existingConversationObjectID = optimisticConversation.flatMap({ resolveObjectID(for: $0) }),
           let existingConversation = try? context.existingObject(with: existingConversationObjectID) as? Conversation {
            conversation = existingConversation
        } else {
            conversation = ConversationBuilder()
                .visible()
                .recentlyActive()
                .build(in: context)
        }

        let message = context.insertTestObject(Message.self)
        message.id = "optimistic-\(UUID().uuidString)"
        message.gmThreadId = threadId ?? ""
        message.subject = subject
        message.bodyText = body
        message.chatPreviewText = chatPreviewText
        message.internalDate = Date()
        message.isFromMe = true
        message.conversation = conversation
        try context.obtainPermanentIDs(for: [message])

        queue.sync {
            createdOptimisticMessageObjectIDs.append(message.objectID)
        }
        optimisticMessages[message.id] = message
        afterOptimisticCreation?()
        return OptimisticSendHandle(
            optimisticMessageID: message.id,
            optimisticMessageObjectID: message.objectID,
            conversationReference: ConversationReference(objectID: conversation.objectID)
        )
    }

    @MainActor
    func markAttachmentsAsUploading(references: [LocalAttachmentReference]) {
        queue.sync {
            markUploadingCalls.append(references)
        }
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
        queue.sync {
            replyCalls.append(
                SendReplyCall(
                    recipients: recipients,
                    fromEmail: fromEmail,
                    fromName: fromName,
                    body: body,
                    subject: subject,
                    threadId: threadId,
                    inReplyTo: inReplyTo,
                    references: references,
                    originalMessage: originalMessage
                )
            )
        }

        if let sendReplyPreflightError {
            throw sendReplyPreflightError
        }
        try await beforeTransmission()
        queue.sync { remoteTransmissionCalls += 1 }

        if let gate = sendReplyGatesByBody[body] {
            await gate.waitUntilReleased()
        }
        if sendDelayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: sendDelayNanoseconds)
        }
        if let sendReplyError {
            throw sendReplyError
        }

        return GmailSendService.SendResult(
            messageId: "sent-\(UUID().uuidString)",
            threadId: threadId
        )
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
        queue.sync {
            newCalls.append(
                SendNewCall(
                    recipients: recipients,
                    body: body,
                    htmlBody: htmlBody,
                    subject: subject,
                    inlineAttachmentContentIDs: inlineAttachmentInfos.compactMap(\.contentId)
                )
            )
        }

        if let sendNewPreflightGate {
            await sendNewPreflightGate.waitUntilReleased()
            let wasCancelled = Task.isCancelled
            queue.sync {
                sendNewPreflightCancellationObservations.append(wasCancelled)
            }
        }
        if let sendNewPreflightError {
            throw sendNewPreflightError
        }

        try await beforeTransmission()
        queue.sync { remoteTransmissionCalls += 1 }

        if let sendNewGate {
            await sendNewGate.waitUntilReleased()
            let wasCancelled = Task.isCancelled
            queue.sync {
                sendNewCancellationObservations.append(wasCancelled)
            }
        }
        if sendDelayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: sendDelayNanoseconds)
        }
        if let sendNewError {
            throw sendNewError
        }

        return GmailSendService.SendResult(
            messageId: "sent-\(UUID().uuidString)",
            threadId: "thread-\(UUID().uuidString)"
        )
    }

    @MainActor
    func remoteCommittedSendResult(optimisticMessageID: String) -> GmailSendService.SendResult? {
        queue.sync {
            remoteCommittedResults[optimisticMessageID]
        }
    }

    @MainActor
    func persistOptimisticMessageBeforeTransmission(optimisticMessageID: String) throws {}

    @MainActor
    func recordRemoteSendAdmission(optimisticMessageID: String) throws {
        queue.sync {
            recordRemoteSendAdmissionCalls.append(optimisticMessageID)
        }
    }

    @MainActor
    func recordAmbiguousRemoteSend(optimisticMessageID: String) throws {}

    @MainActor
    func recordRemoteCommittedSend(
        optimisticMessageID: String,
        result: GmailSendService.SendResult
    ) throws {
        queue.sync {
            remoteCommittedResults[optimisticMessageID] = result
        }
    }

    @MainActor
    func reconcileRemoteCommittedSend(
        optimisticMessageID: String,
        result: GmailSendService.SendResult
    ) throws -> Bool {
        remoteCommittedResults[optimisticMessageID] = nil
        guard let message = optimisticMessages[optimisticMessageID] else {
            return false
        }

        optimisticMessages[optimisticMessageID] = nil
        message.id = result.messageId
        message.gmThreadId = result.threadId
        optimisticMessages[result.messageId] = message
        return true
    }

    @MainActor
    func fetchMessageSync(byID messageID: String) -> Message? {
        optimisticMessages[messageID]
    }

    @MainActor
    func updateOptimisticMessage(_ message: Message, with result: GmailSendService.SendResult) {
        optimisticMessages[message.id] = nil
        message.id = result.messageId
        message.gmThreadId = result.threadId
        optimisticMessages[result.messageId] = message
    }

    @MainActor
    func markAttachmentsAsUploaded(references: [LocalAttachmentReference]) {}

    @MainActor
    func rollbackOptimisticMessageBeforeTransmission(
        byID messageID: String,
        fallbackAttachmentReferences: [LocalAttachmentReference]
    ) -> PreTransmissionRollbackOutcome {
        queue.sync {
            failedOptimisticMessageIDs.append(messageID)
            rolledBackOptimisticMessageIDs.append(messageID)
        }
        optimisticMessages[messageID] = nil
        return .rolledBack
    }

    @MainActor
    func retainDefinitelyUnsentOptimisticMessage(
        byID messageID: String,
        fallbackAttachmentReferences: [LocalAttachmentReference]
    ) {
        queue.sync {
            failedOptimisticMessageIDs.append(messageID)
            retainedOptimisticMessageIDs.append(messageID)
        }
    }

    @MainActor
    private func resolveObjectID(
        for optimisticConversation: OptimisticConversationReference
    ) -> NSManagedObjectID? {
        optimisticConversation.existingConversationReference?.resolveObjectID(in: context)
    }
}

/// Whether `atFirstOptimisticSendSave`'s action has run.
@MainActor
private final class FirstSaveFlag {
    var value = false
}

private actor OutboundSendTestGate {
    private var started = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func waitUntilReleased() async {
        started = true
        let waiters = startWaiters
        startWaiters.removeAll(keepingCapacity: false)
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
        releaseWaiters.removeAll(keepingCapacity: false)
        waiters.forEach { $0.resume() }
    }
}

@MainActor
private final class MockOutboundSendMutationTracker: OutboundSendMutationTracking {
    private var pendingMutationIDSet: Set<String> = []
    private(set) var pendingMutationIDs: [String] = []
    private(set) var trackedConversationReferences: [ConversationReference?] = []
    private(set) var successfulMutationIDs: [String] = []
    private(set) var failedMutationIDs: [String] = []
    private(set) var ambiguousMutationIDs: [String] = []

    var pendingMutationCount: Int {
        pendingMutationIDSet.count
    }

    var failedMutations: [OutboundSendMutationTracker.FailedMutation] {
        failedMutationIDs.map {
            .init(
                id: $0,
                conversationReference: nil,
                createdAt: Date(),
                failedAt: Date(),
                errorDescription: "mock"
            )
        }
    }

    func trackPendingMutation(_ mutation: OutboundSendMutationTracker.PendingMutation) {
        pendingMutationIDSet.insert(mutation.id)
        pendingMutationIDs.append(mutation.id)
        trackedConversationReferences.append(mutation.conversationReference)
    }

    func reconcileSuccess(_ success: OutboundMessageReconciliationHooks.Success) {
        pendingMutationIDSet.remove(success.optimisticMessageID)
        successfulMutationIDs.append(success.optimisticMessageID)
    }

    func reconcileFailure(_ failure: OutboundMessageReconciliationHooks.Failure) {
        pendingMutationIDSet.remove(failure.optimisticMessageID)
        failedMutationIDs.append(failure.optimisticMessageID)
    }

    func reconcileAmbiguous(_ ambiguous: OutboundMessageReconciliationHooks.Ambiguous) {
        pendingMutationIDSet.remove(ambiguous.optimisticMessageID)
        ambiguousMutationIDs.append(ambiguous.optimisticMessageID)
    }
}
