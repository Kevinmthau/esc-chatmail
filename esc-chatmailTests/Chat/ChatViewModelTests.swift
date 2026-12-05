import CoreData
import Combine
import XCTest
@testable import esc_chatmail

/// The tests that own a `TestCoreDataStack` take their context from
/// `makeMainQueueViewContext()`, never `stack.viewContext`, which is
/// private-queue: `ChatViewModel`, `ChatComposerState`, and `MessageActions`
/// are `@MainActor` and fetch, delete, and save that context directly
/// (`ChatViewModel.swift:248`), which is on-queue only for a main-queue
/// context. See that helper for what the private-queue shape races. The rest
/// of the suite runs against `Dependencies.viewContext`, which is already
/// main-queue.
///
/// HONEST SCOPE: no test here can reproduce that race on demand. With
/// `-com.apple.CoreData.ConcurrencyDebug 1` the old shape traps and this shape
/// runs clean.
@MainActor
final class ChatViewModelTests: XCTestCase {
    private final class QuoteApprovalCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.lock(); count += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    }

    private final class HeldFirstQuoteApproval: @unchecked Sendable {
        let counter = QuoteApprovalCounter()
        private let lock = NSLock()
        private var first = true
        let release = DispatchSemaphore(value: 0)
        func approve() {
            lock.lock()
            let shouldHold = first
            first = false
            lock.unlock()
            counter.increment()
            if shouldHold { _ = release.wait(timeout: .now() + 10) }
        }
    }

    func testDelayedTargetInvalidationCannotDiscardAdmittedPreparation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let auth = makeTestAuthSession(userEmail: "me@example.com")
        let deps = makeDependencies(authSession: auth)
        let base = deps.makeChatDependencies()
        let handler = HTMLContentHandler(messagesDirectory: directory)
        let firstID = "synthetic-a-\(UUID().uuidString)"
        let secondID = "synthetic-b-\(UUID().uuidString)"
        _ = handler.saveHTML("<p>First synthetic text</p>", for: firstID)
        _ = handler.saveHTML("<p>Second synthetic text</p>", for: secondID)
        let held = HeldFirstQuoteApproval()
        defer { held.release.signal() }
        let loader = HTMLContentLoader(contentHandler: handler, onReplyQuoteApproval: { held.approve() })
        let builder = OutboundReplyContextBuilder(viewContext: deps.viewContext, replyMetadataBuilder: ReplyMetadataBuilder(authSession: auth), replyHTMLContentLoader: loader)
        let coordinator = MockChatOutboundMessageCoordinator()
        coordinator.suspendsSend = true
        let messaging = ChatMessagingDependencies(messageActions: base.messaging.messageActions, outboundMessageCoordinator: coordinator, outboundAttachmentContextBuilder: base.messaging.outboundAttachmentContextBuilder, outboundReplyContextBuilder: builder, composeForwardModeContextBuilder: base.messaging.composeForwardModeContextBuilder)
        let conversation = ConversationBuilder().withDisplayName("Synthetic").visible().recentlyActive().build(in: deps.viewContext)
        let first = MessageBuilder().withId(firstID).inConversation(conversation).build(in: deps.viewContext)
        let second = MessageBuilder().withId(secondID).inConversation(conversation).build(in: deps.viewContext)
        try deps.viewContext.obtainPermanentIDs(for: [conversation, first, second])
        try ChatReplyDraftStore(context: deps.viewContext).save(
            StoredChatReplyDraft(text: "Restored reply", targetURI: first.objectID.uriRepresentation(), recoveredEnvelope: nil),
            attachments: [], conversationID: conversation.id
        )
        let chat = ChatViewModel(conversation: conversation, chatDependencies: ChatDependencies(session: base.session, content: base.content, messaging: messaging, contacts: base.contacts, storage: base.storage, fullEmailOpener: base.fullEmailOpener))
        let oldResolver = builder.replyQuotedHTMLResolver
        XCTAssertEqual(chat.replyingTo, first)
        chat.composerState.setReplyTextFromField("Reply A")
        for _ in 0..<100 where held.counter.value < 1 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(held.counter.value, 1)
        // The first resolver is held inside approval, so its real invalidation
        // cannot run while the composer prepares and admits the second reply.
        chat.replyingTo = second
        chat.composerState.setReplyTextFromField("Reply B")
        for _ in 0..<100 where held.counter.value < 2 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(held.counter.value, 2, "The next target prepares while the previous invalidation waits")
        let send = Task { await chat.sendReply() }
        for _ in 0..<100 where coordinator.lastRequest == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        guard case .reply(let request)? = coordinator.lastRequest,
              let admitted = request.context.quotedHTMLResolver else {
            held.release.signal()
            coordinator.resumeSend()
            _ = await send.value
            return XCTFail("Expected the admitted reply")
        }
        held.release.signal()
        await oldResolver.discardPrepared()
        let source = ReplyQuotedHTMLSource(messageId: second.id, bodyStorageURI: second.bodyStorageURI, bodyText: second.bodyTextValue, senderEmail: second.senderEmailValue, subject: second.subject)
        let html = await admitted.resolve(source)
        XCTAssertTrue(html?.contains("Second synthetic text") == true)
        XCTAssertEqual(held.counter.value, 2, "An older invalidation must not discard the admitted preparation")
        coordinator.resumeSend()
        _ = await send.value
        chat.composerDidDisappear()
    }

    func testEditingQuotedDraftStartsPreparationButOpeningChatDoesNot() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let auth = makeTestAuthSession(userEmail: "me@example.com")
        let deps = makeDependencies(authSession: auth)
        let base = deps.makeChatDependencies()
        let handler = HTMLContentHandler(messagesDirectory: directory)
        let messageID = "synthetic-\(UUID().uuidString)"
        _ = handler.saveHTML("<p>Original synthetic text</p>", for: messageID)
        let approval = expectation(description: "approval after edit")
        let counter = QuoteApprovalCounter()
        let loader = HTMLContentLoader(contentHandler: handler, onReplyQuoteApproval: { counter.increment(); approval.fulfill() })
        let builder = OutboundReplyContextBuilder(viewContext: deps.viewContext, replyMetadataBuilder: ReplyMetadataBuilder(authSession: auth), replyHTMLContentLoader: loader)
        let coordinator = MockChatOutboundMessageCoordinator()
        let messaging = ChatMessagingDependencies(
            messageActions: base.messaging.messageActions,
            outboundMessageCoordinator: coordinator,
            outboundAttachmentContextBuilder: base.messaging.outboundAttachmentContextBuilder,
            outboundReplyContextBuilder: builder,
            composeForwardModeContextBuilder: base.messaging.composeForwardModeContextBuilder
        )
        let conversation = ConversationBuilder().withDisplayName("Synthetic").visible().recentlyActive().build(in: deps.viewContext)
        let target = MessageBuilder().withId(messageID).inConversation(conversation).build(in: deps.viewContext)
        let chat = ChatViewModel(conversation: conversation, chatDependencies: ChatDependencies(session: base.session, content: base.content, messaging: messaging, contacts: base.contacts, storage: base.storage, fullEmailOpener: base.fullEmailOpener))
        chat.replyingTo = target
        // Restoring and clearing a draft are model changes, not field edits.
        chat.replyText = "Restored reply"
        chat.discardReplyDraft()
        XCTAssertEqual(chat.replyText, "")
        XCTAssertNil(chat.replyingTo)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(counter.value, 0)
        chat.replyingTo = target
        try await Task.sleep(nanoseconds: 100_000_000)
        chat.composerState.setReplyTextFromField("Reply")
        await fulfillment(of: [approval], timeout: 5)
        XCTAssertEqual(counter.value, 1)
        let source = ReplyQuotedHTMLSource(messageId: target.id, bodyStorageURI: target.bodyStorageURI, bodyText: target.bodyTextValue, senderEmail: target.senderEmailValue, subject: target.subject)
        _ = await chat.sendReply()
        guard case .reply(let request)? = coordinator.lastRequest,
              let admitted = request.context.quotedHTMLResolver else {
            return XCTFail("Expected the admitted reply")
        }
        let html = await admitted.resolve(source)
        XCTAssertTrue(html?.contains("Original synthetic text") == true)
        XCTAssertEqual(counter.value, 1)
        chat.composerDidDisappear()
    }

    func testColdRestoredReplySendDoesNotPrepareOnProgrammaticClear() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let auth = makeTestAuthSession(userEmail: "me@example.com")
        let deps = makeDependencies(authSession: auth)
        let base = deps.makeChatDependencies()
        let handler = HTMLContentHandler(messagesDirectory: directory)
        let messageID = "synthetic-\(UUID().uuidString)"
        _ = handler.saveHTML("<p>Original synthetic text</p>", for: messageID)
        let counter = QuoteApprovalCounter()
        let loader = HTMLContentLoader(contentHandler: handler, onReplyQuoteApproval: { counter.increment() })
        let builder = OutboundReplyContextBuilder(viewContext: deps.viewContext, replyMetadataBuilder: ReplyMetadataBuilder(authSession: auth), replyHTMLContentLoader: loader)
        let coordinator = MockChatOutboundMessageCoordinator()
        let messaging = ChatMessagingDependencies(
            messageActions: base.messaging.messageActions,
            outboundMessageCoordinator: coordinator,
            outboundAttachmentContextBuilder: base.messaging.outboundAttachmentContextBuilder,
            outboundReplyContextBuilder: builder,
            composeForwardModeContextBuilder: base.messaging.composeForwardModeContextBuilder
        )
        let conversation = ConversationBuilder().withDisplayName("Synthetic").visible().recentlyActive().build(in: deps.viewContext)
        let target = MessageBuilder().withId(messageID).inConversation(conversation).build(in: deps.viewContext)
        try deps.viewContext.obtainPermanentIDs(for: [conversation, target])
        try ChatReplyDraftStore(context: deps.viewContext).save(
            StoredChatReplyDraft(text: "Restored reply", targetURI: target.objectID.uriRepresentation(), recoveredEnvelope: nil),
            attachments: [], conversationID: conversation.id
        )
        let chat = ChatViewModel(conversation: conversation, chatDependencies: ChatDependencies(session: base.session, content: base.content, messaging: messaging, contacts: base.contacts, storage: base.storage, fullEmailOpener: base.fullEmailOpener))
        XCTAssertEqual(chat.replyText, "Restored reply")
        XCTAssertEqual(chat.replyingTo, target)
        let result = await chat.sendReply()
        XCTAssertNotNil(result)
        XCTAssertNotNil(coordinator.lastRequest)
        XCTAssertEqual(chat.replyText, "")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(counter.value, 0)
        let source = ReplyQuotedHTMLSource(messageId: target.id, bodyStorageURI: target.bodyStorageURI, bodyText: target.bodyTextValue, senderEmail: target.senderEmailValue, subject: target.subject)
        let html = await builder.replyQuotedHTMLResolver.resolve(source)
        XCTAssertTrue(html?.contains("Original synthetic text") == true)
        XCTAssertEqual(counter.value, 1)
        chat.composerDidDisappear()
    }

    func testBuilderCreatedAfterAccountClosureRejectsInjectedResolver() async {
        let registry = ReplyQuotedHTMLResolverRegistry.shared
        await registry.closeAndDrain()
        defer { registry.reopenAccountWork() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let auth = makeTestAuthSession(userEmail: "me@example.com")
        let deps = makeDependencies(authSession: auth)
        let injected = ReplyQuotedHTMLResolver(loadHTML: { _ in "synthetic result" })
        let builder = OutboundReplyContextBuilder(viewContext: deps.viewContext, replyMetadataBuilder: ReplyMetadataBuilder(authSession: auth), replyHTMLContentLoader: HTMLContentLoader(contentHandler: HTMLContentHandler(messagesDirectory: directory)), replyQuotedHTMLResolver: injected)
        let source = ReplyQuotedHTMLSource(messageId: "synthetic", bodyStorageURI: nil, bodyText: nil, senderEmail: nil, subject: nil)
        let result = await builder.replyQuotedHTMLResolver.resolve(source)
        XCTAssertNil(result)
    }

    func testAdmittedReplyKeepsPreparationWhileComposerChangesTarget() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let auth = makeTestAuthSession(userEmail: "me@example.com")
        let deps = makeDependencies(authSession: auth)
        let base = deps.makeChatDependencies()
        let handler = HTMLContentHandler(messagesDirectory: directory)
        let firstID = "synthetic-a-\(UUID().uuidString)"
        let secondID = "synthetic-b-\(UUID().uuidString)"
        _ = handler.saveHTML("<p>First original</p>", for: firstID)
        _ = handler.saveHTML("<p>Second original</p>", for: secondID)
        let counter = QuoteApprovalCounter()
        let loader = HTMLContentLoader(contentHandler: handler, onReplyQuoteApproval: { counter.increment() })
        let builder = OutboundReplyContextBuilder(viewContext: deps.viewContext, replyMetadataBuilder: ReplyMetadataBuilder(authSession: auth), replyHTMLContentLoader: loader)
        let coordinator = MockChatOutboundMessageCoordinator()
        coordinator.suspendsSend = true
        let messaging = ChatMessagingDependencies(messageActions: base.messaging.messageActions, outboundMessageCoordinator: coordinator, outboundAttachmentContextBuilder: base.messaging.outboundAttachmentContextBuilder, outboundReplyContextBuilder: builder, composeForwardModeContextBuilder: base.messaging.composeForwardModeContextBuilder)
        let conversation = ConversationBuilder().withDisplayName("Synthetic").visible().recentlyActive().build(in: deps.viewContext)
        let first = MessageBuilder().withId(firstID).inConversation(conversation).build(in: deps.viewContext)
        let second = MessageBuilder().withId(secondID).inConversation(conversation).build(in: deps.viewContext)
        let chat = ChatViewModel(conversation: conversation, chatDependencies: ChatDependencies(session: base.session, content: base.content, messaging: messaging, contacts: base.contacts, storage: base.storage, fullEmailOpener: base.fullEmailOpener))
        chat.replyingTo = first
        chat.composerState.setReplyTextFromField("Reply A")
        for _ in 0..<100 where counter.value < 1 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(counter.value, 1)
        let send = Task { await chat.sendReply() }
        for _ in 0..<100 where coordinator.lastRequest == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        guard case .reply(let request)? = coordinator.lastRequest,
              let admitted = request.context.quotedHTMLResolver else {
            coordinator.resumeSend()
            _ = await send.value
            return XCTFail("Expected an admitted reply")
        }
        chat.replyingTo = second
        chat.composerState.setReplyTextFromField("Reply B")
        for _ in 0..<100 where counter.value < 2 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(counter.value, 2)
        let source = ReplyQuotedHTMLSource(messageId: first.id, bodyStorageURI: first.bodyStorageURI, bodyText: first.bodyTextValue, senderEmail: first.senderEmailValue, subject: first.subject)
        let html = await admitted.resolve(source)
        XCTAssertTrue(html?.contains("First original") == true)
        XCTAssertFalse(html?.contains("Second original") == true)
        XCTAssertEqual(counter.value, 2, "The admitted reply must reuse A after B is prepared")
        let sendB = Task { await chat.sendReply() }
        for _ in 0..<100 where coordinator.requests.count < 2 { try await Task.sleep(nanoseconds: 10_000_000) }
        if coordinator.requests.count >= 2, case .reply(let requestB) = coordinator.requests[1],
           let admittedB = requestB.context.quotedHTMLResolver {
            let sourceB = ReplyQuotedHTMLSource(messageId: second.id, bodyStorageURI: second.bodyStorageURI, bodyText: second.bodyTextValue, senderEmail: second.senderEmailValue, subject: second.subject)
            let htmlB = await admittedB.resolve(sourceB)
            XCTAssertTrue(htmlB?.contains("Second original") == true)
            XCTAssertFalse(htmlB?.contains("First original") == true)
            XCTAssertEqual(counter.value, 2, "The next reply must reuse B's own preparation")
        } else {
            XCTFail("Expected an admitted reply to B")
        }
        coordinator.resumeSend()
        _ = await send.value
        _ = await sendB.value
        chat.composerDidDisappear()
    }

    func testEditingRecoveredReplyWithoutLiveTargetPreparesCapturedQuote() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let auth = makeTestAuthSession(userEmail: "me@example.com")
        let deps = makeDependencies(authSession: auth)
        let base = deps.makeChatDependencies()
        let handler = HTMLContentHandler(messagesDirectory: directory)
        let source = ReplyQuotedHTMLSource(messageId: "synthetic-\(UUID().uuidString)", bodyStorageURI: nil, bodyText: "Original synthetic text", senderEmail: "friend@example.com", subject: "Original")
        _ = handler.saveHTML("<p>Original synthetic text</p>", for: source.messageId)
        let counter = QuoteApprovalCounter()
        let loader = HTMLContentLoader(contentHandler: handler, onReplyQuoteApproval: { counter.increment() })
        let builder = OutboundReplyContextBuilder(viewContext: deps.viewContext, replyMetadataBuilder: ReplyMetadataBuilder(authSession: auth), replyHTMLContentLoader: loader)
        let coordinator = MockChatOutboundMessageCoordinator()
        let messaging = ChatMessagingDependencies(messageActions: base.messaging.messageActions, outboundMessageCoordinator: coordinator, outboundAttachmentContextBuilder: base.messaging.outboundAttachmentContextBuilder, outboundReplyContextBuilder: builder, composeForwardModeContextBuilder: base.messaging.composeForwardModeContextBuilder)
        let conversation = ConversationBuilder().withDisplayName("Synthetic").visible().recentlyActive().build(in: deps.viewContext)
        try deps.viewContext.obtainPermanentIDs(for: [conversation])
        let quote = QuotedMessage(senderName: "Friend", senderEmail: "friend@example.com", date: Date(timeIntervalSince1970: 0), body: source.bodyText, deferredOriginalHTML: DeferredReplyQuotedHTML(source: source, resolver: builder.replyQuotedHTMLResolver))
        let metadata = OutboundMessageRequest.ReplyMetadata(recipientEmails: ["friend@example.com"], fromEmail: "me@example.com", fromName: nil, subject: "Re: Original", threadId: "synthetic-thread", inReplyTo: nil, references: [], originalMessage: quote)
        let service = GmailSendService(viewContext: deps.viewContext)
        let failed = try await service.createOptimisticMessage(to: metadata.recipientEmails, body: "Retry", subject: metadata.subject, threadId: metadata.threadId, optimisticConversation: .existingConversation(.init(objectID: conversation.objectID)), replyMetadata: metadata)
        service.retainDefinitelyUnsentOptimisticMessage(byID: failed.optimisticMessageID, fallbackAttachmentReferences: [])
        let chat = ChatViewModel(conversation: conversation, chatDependencies: ChatDependencies(session: base.session, content: base.content, messaging: messaging, contacts: base.contacts, storage: base.storage, fullEmailOpener: base.fullEmailOpener))
        XCTAssertTrue(chat.editFailedReply(messageObjectID: failed.optimisticMessageObjectID))
        XCTAssertNil(chat.replyingTo)
        XCTAssertEqual(chat.composerState.recoveredReplyEnvelope?.quote?.source, source)
        chat.composerState.setReplyTextFromField("Retry edited")
        for _ in 0..<100 where counter.value == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(counter.value, 1)
        let result = await chat.sendReply()
        XCTAssertNotNil(result)
        guard case .reply(let request)? = coordinator.lastRequest,
              let recoveredQuote = request.retryMetadata?.originalMessage else {
            return XCTFail("Expected the recovered quote on the send request")
        }
        let resolved = await recoveredQuote.resolvingOriginalHTML()
        XCTAssertTrue(resolved.originalHTML?.contains("Original synthetic text") == true)
        XCTAssertEqual(counter.value, 1, "The send should reuse the preparation")
        chat.composerDidDisappear()
    }

    func testEditingWithoutDeferredQuoteDoesNotPrepare() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let auth = makeTestAuthSession(userEmail: "me@example.com")
        let deps = makeDependencies(authSession: auth)
        let base = deps.makeChatDependencies()
        let handler = HTMLContentHandler(messagesDirectory: directory)
        let messageID = "synthetic-\(UUID().uuidString)"
        _ = handler.saveHTML("<p>Original synthetic text</p>", for: messageID)
        let counter = QuoteApprovalCounter()
        let loader = HTMLContentLoader(contentHandler: handler, onReplyQuoteApproval: { counter.increment() })
        let builder = OutboundReplyContextBuilder(viewContext: deps.viewContext, replyMetadataBuilder: ReplyMetadataBuilder(authSession: auth), replyHTMLContentLoader: loader)
        let messaging = ChatMessagingDependencies(messageActions: base.messaging.messageActions, outboundMessageCoordinator: base.messaging.outboundMessageCoordinator, outboundAttachmentContextBuilder: base.messaging.outboundAttachmentContextBuilder, outboundReplyContextBuilder: builder, composeForwardModeContextBuilder: base.messaging.composeForwardModeContextBuilder)
        let conversation = ConversationBuilder().withDisplayName("Synthetic").visible().recentlyActive().build(in: deps.viewContext)
        let target = MessageBuilder().withId(messageID).inConversation(conversation).build(in: deps.viewContext)
        let chat = ChatViewModel(conversation: conversation, chatDependencies: ChatDependencies(session: base.session, content: base.content, messaging: messaging, contacts: base.contacts, storage: base.storage, fullEmailOpener: base.fullEmailOpener))
        chat.replyingTo = target
        chat.replyingTo = nil // The ordinary quote was dismissed.
        chat.composerState.setReplyTextFromField("Unquoted reply")
        let metadata = OutboundMessageRequest.ReplyMetadata(recipientEmails: ["friend@example.com"], fromEmail: "me@example.com", fromName: nil, subject: nil, threadId: nil, inReplyTo: nil, references: [], originalMessage: nil)
        chat.composerState.recoveredReplyEnvelope = StoredReplyEnvelope(metadata)
        chat.composerState.setReplyTextFromField("Recovered without a quote")
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(counter.value, 0)
        chat.composerDidDisappear()
    }

    func testEditingRestoredRecoveredReplyWithoutLiveTargetPreparesCapturedQuote() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let auth = makeTestAuthSession(userEmail: "me@example.com")
        let deps = makeDependencies(authSession: auth)
        let base = deps.makeChatDependencies()
        let handler = HTMLContentHandler(messagesDirectory: directory)
        let source = ReplyQuotedHTMLSource(messageId: "synthetic-\(UUID().uuidString)", bodyStorageURI: nil, bodyText: "Original synthetic text", senderEmail: "friend@example.com", subject: "Original")
        _ = handler.saveHTML("<p>Original synthetic text</p>", for: source.messageId)
        let counter = QuoteApprovalCounter()
        let loader = HTMLContentLoader(contentHandler: handler, onReplyQuoteApproval: { counter.increment() })
        let builder = OutboundReplyContextBuilder(viewContext: deps.viewContext, replyMetadataBuilder: ReplyMetadataBuilder(authSession: auth), replyHTMLContentLoader: loader)
        let coordinator = MockChatOutboundMessageCoordinator()
        let messaging = ChatMessagingDependencies(messageActions: base.messaging.messageActions, outboundMessageCoordinator: coordinator, outboundAttachmentContextBuilder: base.messaging.outboundAttachmentContextBuilder, outboundReplyContextBuilder: builder, composeForwardModeContextBuilder: base.messaging.composeForwardModeContextBuilder)
        let conversation = ConversationBuilder().withDisplayName("Synthetic").visible().recentlyActive().build(in: deps.viewContext)
        let quote = QuotedMessage(senderName: "Friend", senderEmail: "friend@example.com", date: Date(timeIntervalSince1970: 0), body: source.bodyText, deferredOriginalHTML: DeferredReplyQuotedHTML(source: source, resolver: builder.replyQuotedHTMLResolver))
        let metadata = OutboundMessageRequest.ReplyMetadata(recipientEmails: ["friend@example.com"], fromEmail: "me@example.com", fromName: nil, subject: "Re: Original", threadId: "synthetic-thread", inReplyTo: nil, references: [], originalMessage: quote)
        try ChatReplyDraftStore(context: deps.viewContext).save(StoredChatReplyDraft(text: "Restored retry", targetURI: nil, recoveredEnvelope: StoredReplyEnvelope(metadata)), attachments: [], conversationID: conversation.id)
        let chat = ChatViewModel(conversation: conversation, chatDependencies: ChatDependencies(session: base.session, content: base.content, messaging: messaging, contacts: base.contacts, storage: base.storage, fullEmailOpener: base.fullEmailOpener))
        XCTAssertEqual(chat.replyText, "Restored retry")
        XCTAssertNil(chat.replyingTo)
        chat.composerState.setReplyTextFromField("Restored retry edited")
        for _ in 0..<100 where counter.value == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(counter.value, 1)
        let result = await chat.sendReply()
        XCTAssertNotNil(result)
        guard case .reply(let request)? = coordinator.lastRequest,
              let recoveredQuote = request.retryMetadata?.originalMessage else {
            return XCTFail("Expected the restored quote on the send request")
        }
        let resolved = await recoveredQuote.resolvingOriginalHTML()
        XCTAssertTrue(resolved.originalHTML?.contains("Original synthetic text") == true)
        XCTAssertEqual(counter.value, 1)
        chat.composerDidDisappear()
    }
    private func makeTestAuthSession(userEmail: String? = nil) -> AuthSession {
        let authSession = AuthSession(
            tokenManagerProvider: { MockTokenManager() },
            keychainService: MockKeychainService(),
            userDefaults: UserDefaults(suiteName: "ChatViewModelTests.\(UUID().uuidString)")!,
            clearConversationCaches: {},
            cleanupDownloads: {},
            resetCoreDataStore: {},
            clearAttachmentCache: {}
        )
        authSession.userEmail = userEmail
        return authSession
    }

    private func makeDependencies(authSession: AuthSession) -> Dependencies {
        let tokenManager = MockTokenManager()
        return Dependencies(
            authSession: authSession,
            tokenManager: tokenManager,
            gmailAPIClient: GmailAPIClient(tokenManager: tokenManager)
        )
    }

    @discardableResult
    private func addConversationParticipant(
        person: Person,
        to conversation: Conversation,
        in context: NSManagedObjectContext
    ) -> ConversationParticipant {
        let participant = context.insertTestObject(ConversationParticipant.self)
        participant.id = UUID()
        participant.participantRole = .normal
        participant.person = person
        participant.conversation = conversation
        return participant
    }

    func testComposerChangesPublishOnlyComposerState() {
        let deps = makeDependencies(
            authSession: makeTestAuthSession(userEmail: "me@example.com")
        )
        let context = deps.viewContext
        let conversation = ConversationBuilder()
            .withDisplayName("Reply Thread")
            .visible()
            .recentlyActive()
            .build(in: context)
        let replyTarget = MessageBuilder()
            .withId("reply-target")
            .inConversation(conversation)
            .build(in: context)
        let viewModel = ChatViewModel(
            conversation: conversation,
            chatDependencies: deps.makeChatDependencies()
        )
        var composerChangeCount = 0
        var viewModelChangeCount = 0
        let composerCancellable = viewModel.composerState.objectWillChange.sink {
            composerChangeCount += 1
        }
        let viewModelCancellable = viewModel.objectWillChange.sink {
            viewModelChangeCount += 1
        }

        viewModel.replyText = "Draft reply"
        viewModel.replyingTo = replyTarget

        XCTAssertEqual(composerChangeCount, 2)
        XCTAssertEqual(viewModelChangeCount, 0)
        XCTAssertEqual(viewModel.composerState.replyText, "Draft reply")
        XCTAssertEqual(viewModel.composerState.replyingTo, replyTarget)

        viewModel.resolvedDisplayName = "Friend"

        XCTAssertEqual(composerChangeCount, 2)
        XCTAssertEqual(viewModelChangeCount, 1)
        withExtendedLifetime((composerCancellable, viewModelCancellable)) {}
    }

    func testComposerDraftPresenceIncludesTextAndAttachments() {
        XCTAssertFalse(
            ChatComposerState.hasDraftContent(
                replyText: "   \n",
                hasAttachments: false
            )
        )
        XCTAssertTrue(
            ChatComposerState.hasDraftContent(
                replyText: "Draft",
                hasAttachments: false
            )
        )
        XCTAssertTrue(
            ChatComposerState.hasDraftContent(
                replyText: "",
                hasAttachments: true
            )
        )
    }

    func testDiscardUnsentAttachmentsDeletesDraftObjectsAndFiles() throws {
        let stack = TestCoreDataStack()
        let context: NSManagedObjectContext = stack.makeMainQueueViewContext()
        AttachmentPaths.setupDirectories()
        let attachmentID = "local_\(UUID().uuidString)"
        let originalPath = AttachmentPaths.originalPath(
            idOrUUID: attachmentID,
            ext: "jpg"
        )
        let previewPath = AttachmentPaths.previewPath(idOrUUID: attachmentID)
        XCTAssertTrue(AttachmentPaths.saveData(Data("original".utf8), to: originalPath))
        XCTAssertTrue(AttachmentPaths.saveData(Data("preview".utf8), to: previewPath))
        let attachment = context.insertTestObject(Attachment.self)
        attachment.id = attachmentID
        attachment.filename = "draft.jpg"
        attachment.mimeType = "image/jpeg"
        attachment.localURL = originalPath
        attachment.previewURL = previewPath
        attachment.state = .queued
        let composerState = ChatComposerState(attachments: [attachment])

        composerState.discardUnsentAttachments()

        XCTAssertTrue(composerState.attachments.isEmpty)
        XCTAssertTrue(attachment.isDeleted)
        XCTAssertNil(AttachmentPaths.loadData(from: originalPath))
        XCTAssertNil(AttachmentPaths.loadData(from: previewPath))
    }

    func testDiscardUnsentAttachmentsDoesNotDeleteAttachmentAdoptedByMessage() {
        let stack = TestCoreDataStack()
        let context: NSManagedObjectContext = stack.makeMainQueueViewContext()
        let message = MessageBuilder()
            .withId("optimistic-reply")
            .build(in: context)
        let attachment = context.insertTestObject(Attachment.self)
        attachment.id = "local_\(UUID().uuidString)"
        attachment.filename = "sent.jpg"
        attachment.mimeType = "image/jpeg"
        attachment.state = .queued
        attachment.message = message
        let composerState = ChatComposerState(attachments: [attachment])

        composerState.discardUnsentAttachments()

        XCTAssertTrue(composerState.attachments.isEmpty)
        XCTAssertFalse(attachment.isDeleted)
        XCTAssertEqual(attachment.message, message)
    }

    func testAttachmentDiscardRequestedDuringSendRunsAfterSendFinishes() {
        let stack = TestCoreDataStack()
        let context: NSManagedObjectContext = stack.makeMainQueueViewContext()
        let attachment = context.insertTestObject(Attachment.self)
        attachment.id = "local_\(UUID().uuidString)"
        attachment.filename = "draft.jpg"
        attachment.mimeType = "image/jpeg"
        attachment.state = .queued
        let composerState = ChatComposerState(attachments: [attachment])
        XCTAssertTrue(composerState.beginSending())

        composerState.requestUnsentAttachmentDiscard()

        XCTAssertEqual(composerState.attachments, [attachment])
        XCTAssertFalse(attachment.isDeleted)

        composerState.finishSending()

        XCTAssertTrue(composerState.attachments.isEmpty)
        XCTAssertTrue(attachment.isDeleted)
    }

    func testAttachmentDiscardRequestedDuringSendPreservesAdoptedAttachment() {
        let stack = TestCoreDataStack()
        let context: NSManagedObjectContext = stack.makeMainQueueViewContext()
        let message = MessageBuilder()
            .withId("optimistic-reply")
            .build(in: context)
        let attachment = context.insertTestObject(Attachment.self)
        attachment.id = "local_\(UUID().uuidString)"
        attachment.filename = "sent.jpg"
        attachment.mimeType = "image/jpeg"
        attachment.state = .queued
        let composerState = ChatComposerState(attachments: [attachment])
        XCTAssertTrue(composerState.beginSending())
        composerState.requestUnsentAttachmentDiscard()

        attachment.message = message
        composerState.attachments = []
        composerState.finishSending()

        XCTAssertFalse(attachment.isDeleted)
        XCTAssertEqual(attachment.message, message)
    }

    func testListConversationNeverBecomesEffectivelyOneToOneAfterParticipantLoad() {
        let deps = makeDependencies(
            authSession: makeTestAuthSession(userEmail: "me@example.com")
        )
        let conversation = ConversationBuilder()
            .asList()
            .withListId("swift-evolution.swift.org")
            .withDisplayName("Swift Evolution")
            .visible()
            .build(in: deps.viewContext)
        let viewModel = ChatViewModel(
            conversation: conversation,
            chatDependencies: deps.makeChatDependencies()
        )

        viewModel.effectiveParticipantCount = 1

        XCTAssertFalse(viewModel.isEffectivelyOneToOneConversation)
    }

    func testResolvedDisplayNameKeepsStoredListIdTitleAfterParticipantLoad() {
        XCTAssertEqual(
            ChatViewModel.resolvedDisplayName(
                conversationType: .list,
                storedDisplayName: "Swift Evolution",
                participantDisplayName: "First Sender"
            ),
            "Swift Evolution"
        )
    }

    func testListConversationSkipsParticipantDisplayNameLoad() {
        XCTAssertFalse(ChatViewModel.shouldLoadResolvedDisplayName(conversationType: .list))
        XCTAssertTrue(ChatViewModel.shouldLoadResolvedDisplayName(conversationType: .oneToOne))
        XCTAssertTrue(ChatViewModel.shouldLoadResolvedDisplayName(conversationType: .group))
    }

    func testListNavigationDisplayNameTracksLiveStoredTitle() {
        let deps = makeDependencies(
            authSession: makeTestAuthSession(userEmail: "me@example.com")
        )
        let conversation = ConversationBuilder()
            .asList()
            .withListId("swift-evolution.swift.org")
            .withDisplayName("Old List Title")
            .visible()
            .build(in: deps.viewContext)
        let viewModel = ChatViewModel(
            conversation: conversation,
            chatDependencies: deps.makeChatDependencies()
        )
        viewModel.resolvedDisplayName = "Stale Resolved Title"

        XCTAssertEqual(viewModel.displayNameForNavigation, "Old List Title")

        conversation.displayName = "Corrected List Title"

        XCTAssertEqual(viewModel.displayNameForNavigation, "Corrected List Title")
    }

    func testMovedReplyTargetRetargetsToSameSubjectMessageInAnchoredConversation() {
        let deps = makeDependencies(
            authSession: makeTestAuthSession(userEmail: "me@example.com")
        )
        let context = deps.viewContext
        let sourceConversation = ConversationBuilder()
            .withDisplayName("Legacy Thread")
            .visible()
            .recentlyActive()
            .build(in: context)
        let listConversation = ConversationBuilder()
            .asList()
            .withListId("list.example.com")
            .withDisplayName("Example List")
            .visible()
            .recentlyActive()
            .build(in: context)
        let movedTarget = MessageBuilder()
            .withId("moved-target")
            .withSubject("Same Subject")
            .inConversation(sourceConversation)
            .build(in: context)
        let replacement = MessageBuilder()
            .withId("replacement")
            .withSubject("Same Subject")
            .inConversation(sourceConversation)
            .build(in: context)
        let viewModel = ChatViewModel(
            conversation: sourceConversation,
            chatDependencies: deps.makeChatDependencies()
        )
        viewModel.replyingTo = movedTarget

        movedTarget.conversation = listConversation
        viewModel.updateReplyingToIfNewSubject(lastMessage: replacement)

        XCTAssertEqual(viewModel.replyingTo, replacement)
    }

    func testRetainedOutboundFailureCannotBecomeAutomaticOrManualReplyTarget() throws {
        let stack = TestCoreDataStack()
        let context: NSManagedObjectContext = stack.makeMainQueueViewContext()
        let baseDependencies = makeDependencies(
            authSession: makeTestAuthSession(userEmail: "me@example.com")
        ).makeChatDependencies()
        let chatDependencies = ChatDependencies(
            session: baseDependencies.session,
            content: baseDependencies.content,
            messaging: baseDependencies.messaging,
            contacts: baseDependencies.contacts,
            storage: ChatStorageDependencies(
                viewContext: context,
                makeBackgroundContext: { stack.newBackgroundContext() }
            ),
            fullEmailOpener: baseDependencies.fullEmailOpener
        )
        let conversation = ConversationBuilder()
            .withDisplayName("Reply Thread")
            .visible()
            .recentlyActive()
            .build(in: context)
        let optimisticID = UUID().uuidString
        let notSentMessage = MessageBuilder()
            .withId(optimisticID)
            .withBody("This unsent body must never be quoted implicitly")
            .fromMe()
            .inConversation(conversation)
            .build(in: context)
        notSentMessage.messageId = MimeBuilder.messageId(
            forOptimisticMessageID: optimisticID
        )
        let record = context.insertTestObject(OutboundSendMutationRecord.self)
        record.id = optimisticID
        record.createdAt = Date()
        record.remoteCommittedMessageId = OutboundSendRemoteState.notSentMessageID
        try context.save()
        let conversationObjectID = conversation.objectID
        let messageObjectID = notSentMessage.objectID

        // Exercise the same cold registered-object state used when a retained
        // optimistic row becomes the latest message after relaunch.
        // `TestCoreDataStack.resetViewContext()` would reset the stack's
        // private-queue context, not this test's context.
        context.reset()
        let coldConversation = try XCTUnwrap(
            try context.existingObject(with: conversationObjectID) as? Conversation
        )
        let coldNotSentMessage = try XCTUnwrap(
            try context.existingObject(with: messageObjectID) as? Message
        )
        let viewModel = ChatViewModel(
            conversation: coldConversation,
            chatDependencies: chatDependencies
        )

        viewModel.initializeReplyingTo(lastMessage: coldNotSentMessage)
        XCTAssertNil(viewModel.replyingTo)

        viewModel.setReplyingTo(coldNotSentMessage)
        XCTAssertNil(viewModel.replyingTo)

        let coldRecord = try XCTUnwrap(
            try context.fetch(OutboundSendMutationRecord.fetchRequest()).first
        )
        coldRecord.remoteCommittedMessageId = OutboundSendRemoteState.ambiguousMessageID
        try context.save()
        viewModel.setReplyingTo(coldNotSentMessage)
        XCTAssertNil(viewModel.replyingTo)
    }

    /// Once Gmail accepts a send, its optimistic row resolves `.none` and is
    /// the latest visible message until the sync echo replaces (deletes) it.
    /// Retargeting the automatic reply to it anchored the next draft to a row
    /// about to disappear, and that reply was refused.
    ///
    /// Revert-check: dropping the `localOptimisticMessageID` guard from
    /// `ChatViewModel.isValidReplyTarget` retargets to the optimistic row
    /// (and accepts it as a manual pick).
    func testCommittedOptimisticRowCannotBecomeAutomaticReplyTarget() throws {
        let stack = TestCoreDataStack()
        let context: NSManagedObjectContext = stack.makeMainQueueViewContext()
        let baseDependencies = makeDependencies(
            authSession: makeTestAuthSession(userEmail: "me@example.com")
        ).makeChatDependencies()
        let chatDependencies = ChatDependencies(
            session: baseDependencies.session,
            content: baseDependencies.content,
            messaging: baseDependencies.messaging,
            contacts: baseDependencies.contacts,
            storage: ChatStorageDependencies(
                viewContext: context,
                makeBackgroundContext: { stack.newBackgroundContext() }
            ),
            fullEmailOpener: baseDependencies.fullEmailOpener
        )
        let conversation = ConversationBuilder()
            .withDisplayName("Bed linens")
            .visible()
            .recentlyActive()
            .build(in: context)
        let incoming = MessageBuilder()
            .withSubject("Bed linens + Towels")
            .inConversation(conversation)
            .build(in: context)
        let optimisticID = UUID().uuidString
        let sentReply = MessageBuilder()
            .withId(optimisticID)
            .withSubject("Re: Bed linens + Towels")
            .fromMe()
            .inConversation(conversation)
            .build(in: context)
        sentReply.messageId = MimeBuilder.messageId(forOptimisticMessageID: optimisticID)
        let record = context.insertTestObject(OutboundSendMutationRecord.self)
        record.id = optimisticID
        record.createdAt = Date()
        record.remoteCommittedMessageId = "gmail-accepted-id"
        record.remoteCommittedThreadId = "gmail-thread-id"
        try context.save()
        XCTAssertEqual(OutboundSendDeliveryState.resolve(for: sentReply), .none)

        let viewModel = ChatViewModel(conversation: conversation, chatDependencies: chatDependencies)
        viewModel.initializeReplyingTo(lastMessage: incoming)
        viewModel.updateReplyingToIfNewSubject(lastMessage: sentReply)

        XCTAssertEqual(viewModel.replyingTo?.objectID, incoming.objectID)

        viewModel.setReplyingTo(sentReply)
        XCTAssertEqual(viewModel.replyingTo?.objectID, incoming.objectID)
    }

    /// Opening a chat whose newest row is the user's own send awaiting its
    /// echo (right after composing into an existing chat) left no target at
    /// all, which read as "the user cleared it" for the rest of the session,
    /// so the next reply lost its quote.
    ///
    /// Revert-check: removing the `newestValidReplyTarget()` fallback from
    /// `ChatViewModel.initializeReplyingTo` leaves the target nil.
    func testInitializeReplyingTo_newestRowAwaitingEcho_fallsBackToNewestDurableMessage() throws {
        let stack = TestCoreDataStack()
        let context: NSManagedObjectContext = stack.makeMainQueueViewContext()
        let baseDependencies = makeDependencies(
            authSession: makeTestAuthSession(userEmail: "me@example.com")
        ).makeChatDependencies()
        let chatDependencies = ChatDependencies(
            session: baseDependencies.session,
            content: baseDependencies.content,
            messaging: baseDependencies.messaging,
            contacts: baseDependencies.contacts,
            storage: ChatStorageDependencies(
                viewContext: context,
                makeBackgroundContext: { stack.newBackgroundContext() }
            ),
            fullEmailOpener: baseDependencies.fullEmailOpener
        )
        let conversation = ConversationBuilder()
            .withDisplayName("Bed linens")
            .visible()
            .recentlyActive()
            .build(in: context)
        let incoming = MessageBuilder()
            .withSubject("Bed linens + Towels")
            .withDate(Date(timeIntervalSinceNow: -60))
            .inConversation(conversation)
            .build(in: context)
        let optimisticID = UUID().uuidString
        let sentReply = MessageBuilder()
            .withId(optimisticID)
            .withSubject("Re: Bed linens + Towels")
            .withDate(Date())
            .fromMe()
            .inConversation(conversation)
            .build(in: context)
        sentReply.messageId = MimeBuilder.messageId(forOptimisticMessageID: optimisticID)
        let record = context.insertTestObject(OutboundSendMutationRecord.self)
        record.id = optimisticID
        record.createdAt = Date()
        record.remoteCommittedMessageId = "gmail-accepted-id"
        record.remoteCommittedThreadId = "gmail-thread-id"
        try context.save()

        let viewModel = ChatViewModel(conversation: conversation, chatDependencies: chatDependencies)
        viewModel.initializeReplyingTo(lastMessage: sentReply)

        XCTAssertEqual(viewModel.replyingTo?.objectID, incoming.objectID)
    }

    func testRestoredDraftWithClearedTargetDoesNotRestoreAQuote() {
        let deps = makeDependencies(authSession: makeTestAuthSession(userEmail: "me@example.com"))
        let context = deps.viewContext
        let conversation = ConversationBuilder().visible().recentlyActive().build(in: context)
        let latest = MessageBuilder().withSubject("Latest subject")
            .inConversation(conversation).build(in: context)
        let viewModel = ChatViewModel(conversation: conversation, chatDependencies: deps.makeChatDependencies())
        viewModel.replyText = "Restored draft without a quote"

        viewModel.initializeReplyingTo(lastMessage: latest)

        XCTAssertNil(viewModel.replyingTo)
    }

    func testManualReplyTargetDoesNotFollowANewerListThread() {
        let deps = makeDependencies(authSession: makeTestAuthSession(userEmail: "me@example.com"))
        let context = deps.viewContext
        let conversation = ConversationBuilder().asList().withListId("list.example.com")
            .visible().recentlyActive().build(in: context)
        let selected = MessageBuilder().withId("manual-selected").withThreadId("selected-thread")
            .withSubject("Selected subject").withListId("list.example.com")
            .inConversation(conversation).build(in: context)
        let newest = MessageBuilder().withId("manual-newest").withThreadId("newest-thread")
            .withSubject("New subject").withListId("list.example.com")
            .inConversation(conversation).build(in: context)
        let viewModel = ChatViewModel(conversation: conversation, chatDependencies: deps.makeChatDependencies())

        viewModel.setReplyingTo(selected)
        viewModel.updateReplyingToIfNewSubject(lastMessage: newest)

        XCTAssertEqual(viewModel.replyingTo, selected)
    }

    func testDraftReplyTargetDoesNotFollowNewSubjectOrInvalidation() {
        let deps = makeDependencies(authSession: makeTestAuthSession(userEmail: "me@example.com"))
        let context = deps.viewContext
        let conversation = ConversationBuilder().visible().recentlyActive().build(in: context)
        let selected = MessageBuilder().withId("draft-selected").withThreadId("selected-thread")
            .withSubject("Selected subject").inConversation(conversation).build(in: context)
        let newest = MessageBuilder().withId("draft-newest").withThreadId("newest-thread")
            .withSubject("New subject").inConversation(conversation).build(in: context)
        let viewModel = ChatViewModel(conversation: conversation, chatDependencies: deps.makeChatDependencies())
        viewModel.initializeReplyingTo(lastMessage: selected)
        viewModel.replyText = "Reply intended for the selected message"

        viewModel.updateReplyingToIfNewSubject(lastMessage: newest)
        XCTAssertEqual(viewModel.replyingTo, selected)

        selected.conversation = ConversationBuilder().build(in: context)
        viewModel.updateReplyingToIfNewSubject(lastMessage: newest)
        XCTAssertEqual(viewModel.replyingTo, selected, "Keep invalid draft targets for send-time rejection")
    }

    func testListReplyTargetRetargetsWhenSameSubjectMovesToNewGmailThread() {
        let deps = makeDependencies(
            authSession: makeTestAuthSession(userEmail: "me@example.com")
        )
        let context = deps.viewContext
        let listId = "list.example.com"
        let conversation = ConversationBuilder()
            .asList()
            .withListId(listId)
            .withDisplayName("Example List")
            .visible()
            .recentlyActive()
            .build(in: context)
        let originalTarget = MessageBuilder()
            .withId("original-target")
            .withThreadId("thread-a")
            .withSubject("Same Subject")
            .withListId(listId)
            .inConversation(conversation)
            .build(in: context)
        let latestMessage = MessageBuilder()
            .withId("latest-message")
            .withThreadId("thread-b")
            .withSubject("Same Subject")
            .withListId(listId)
            .inConversation(conversation)
            .build(in: context)
        let viewModel = ChatViewModel(
            conversation: conversation,
            chatDependencies: deps.makeChatDependencies()
        )
        viewModel.replyingTo = originalTarget

        viewModel.updateReplyingToIfNewSubject(lastMessage: latestMessage)

        XCTAssertEqual(viewModel.replyingTo, latestMessage)
    }

    func testListReplyTargetStaysWhenLatestGmailThreadIsMissing() {
        let deps = makeDependencies(
            authSession: makeTestAuthSession(userEmail: "me@example.com")
        )
        let context = deps.viewContext
        let listId = "list.example.com"
        let conversation = ConversationBuilder()
            .asList()
            .withListId(listId)
            .withDisplayName("Example List")
            .visible()
            .recentlyActive()
            .build(in: context)
        let originalTarget = MessageBuilder()
            .withId("original-target")
            .withThreadId("thread-a")
            .withSubject("Same Subject")
            .withListId(listId)
            .inConversation(conversation)
            .build(in: context)
        let latestMessage = MessageBuilder()
            .withId("latest-message")
            .withThreadId("")
            .withSubject("Same Subject")
            .withListId(listId)
            .inConversation(conversation)
            .build(in: context)
        let viewModel = ChatViewModel(
            conversation: conversation,
            chatDependencies: deps.makeChatDependencies()
        )
        viewModel.replyingTo = originalTarget

        viewModel.updateReplyingToIfNewSubject(lastMessage: latestMessage)

        XCTAssertEqual(viewModel.replyingTo, originalTarget)
    }

    func testNonListReplyTargetStaysWhenOnlyGmailThreadChanges() {
        let deps = makeDependencies(
            authSession: makeTestAuthSession(userEmail: "me@example.com")
        )
        let context = deps.viewContext

        for conversationType in [ConversationType.oneToOne, .group] {
            let conversation = ConversationBuilder()
                .withDisplayName("Non-list Chat")
                .visible()
                .recentlyActive()
                .build(in: context)
            conversation.conversationType = conversationType
            let originalTarget = MessageBuilder()
                .withId("original-\(conversationType.rawValue)")
                .withThreadId("thread-a")
                .withSubject("Same Subject")
                .inConversation(conversation)
                .build(in: context)
            let latestMessage = MessageBuilder()
                .withId("latest-\(conversationType.rawValue)")
                .withThreadId("thread-b")
                .withSubject("Same Subject")
                .inConversation(conversation)
                .build(in: context)
            let viewModel = ChatViewModel(
                conversation: conversation,
                chatDependencies: deps.makeChatDependencies()
            )
            viewModel.replyingTo = originalTarget

            viewModel.updateReplyingToIfNewSubject(lastMessage: latestMessage)

            XCTAssertEqual(
                viewModel.replyingTo,
                originalTarget,
                "\(conversationType.rawValue) should preserve its same-subject reply target"
            )
        }
    }

    func testListReplyTargetStaysWhenSubjectAndGmailThreadMatch() {
        let deps = makeDependencies(
            authSession: makeTestAuthSession(userEmail: "me@example.com")
        )
        let context = deps.viewContext
        let listId = "list.example.com"
        let conversation = ConversationBuilder()
            .asList()
            .withListId(listId)
            .withDisplayName("Example List")
            .visible()
            .recentlyActive()
            .build(in: context)
        let originalTarget = MessageBuilder()
            .withId("original-target")
            .withThreadId("thread-a")
            .withSubject("Same Subject")
            .withListId(listId)
            .inConversation(conversation)
            .build(in: context)
        let latestMessage = MessageBuilder()
            .withId("latest-message")
            .withThreadId("thread-a")
            .withSubject("Same Subject")
            .withListId(listId)
            .inConversation(conversation)
            .build(in: context)
        let viewModel = ChatViewModel(
            conversation: conversation,
            chatDependencies: deps.makeChatDependencies()
        )
        viewModel.replyingTo = originalTarget

        viewModel.updateReplyingToIfNewSubject(lastMessage: latestMessage)

        XCTAssertEqual(viewModel.replyingTo, originalTarget)
    }

    func testOffWindowMovedReplyTargetClearsWhenAggregateCountValidationHasNoLatestMessage() {
        let deps = makeDependencies(
            authSession: makeTestAuthSession(userEmail: "me@example.com")
        )
        let context = deps.viewContext
        let sourceConversation = ConversationBuilder()
            .withDisplayName("Legacy Thread")
            .visible()
            .recentlyActive()
            .build(in: context)
        let destinationConversation = ConversationBuilder()
            .asList()
            .withListId("list.example.com")
            .withDisplayName("Example List")
            .visible()
            .recentlyActive()
            .build(in: context)
        let movedTarget = MessageBuilder()
            .withId("moved-target")
            .withSubject("Same Subject")
            .inConversation(sourceConversation)
            .build(in: context)
        let viewModel = ChatViewModel(
            conversation: sourceConversation,
            chatDependencies: deps.makeChatDependencies()
        )
        viewModel.replyingTo = movedTarget

        movedTarget.conversation = destinationConversation
        viewModel.updateReplyingToIfNewSubject(lastMessage: nil)

        XCTAssertNil(viewModel.replyingTo)
    }

    /// The sync echo of the user's own reply carries "Re: <subject>", which
    /// the subject comparison read as a new subject: the target moved onto
    /// the user's own message, and the other person's "Re:" reply then
    /// matched that subject and never moved it back, so later replies quoted
    /// the user's own words.
    ///
    /// Revert-check: reverting `ChatViewModel.reconcileAutomaticReplyTarget`
    /// to compare `lastMessage` itself with no own-message handling (the
    /// pre-fix code) retargets to the echo.
    /// HONEST SCOPE: two layers refuse the echo here, so reverting either
    /// alone still passes: `automaticReplyTarget(preferring:)` makes the
    /// inbound message the candidate, and the `candidate.isFromMe` guard
    /// refuses an own candidate while the target is inbound.
    /// `testUpdateReplyingTo_newerInboundBehindOwnEcho_advancesToInboundMessage`
    /// pins the first and
    /// `testUpdateReplyingTo_inboundTargetHiddenFromCandidateFetch_neverYieldsToOwnEcho`
    /// the second.
    func testUpdateReplyingTo_ownReplyEchoArrives_keepsInboundTargetUntilInboundReply() {
        let deps = makeDependencies(authSession: makeTestAuthSession(userEmail: "me@example.com"))
        let context = deps.viewContext
        let conversation = ConversationBuilder().visible().recentlyActive().build(in: context)
        let original = MessageBuilder().withSubject("Hello")
            .withSender(email: "alice@example.com").hoursAgo(2)
            .inConversation(conversation).build(in: context)
        let echo = makeSyncedOwnEcho(subject: "Re: Hello", hoursAgo: 1, in: conversation, context: context)
        let viewModel = ChatViewModel(conversation: conversation, chatDependencies: deps.makeChatDependencies())
        viewModel.initializeReplyingTo(lastMessage: original)

        viewModel.updateReplyingToIfNewSubject(lastMessage: echo)
        XCTAssertEqual(viewModel.replyingTo, original)

        // Normalizing "Re:" prefixes instead would freeze the target here.
        let inboundReply = MessageBuilder().withSubject("Re: Hello")
            .withSender(email: "alice@example.com")
            .inConversation(conversation).build(in: context)
        viewModel.updateReplyingToIfNewSubject(lastMessage: inboundReply)
        XCTAssertEqual(viewModel.replyingTo, inboundReply)
    }

    /// Revert-check: dropping the `isFromMe` preference from
    /// `ChatViewModel.automaticReplyTarget(preferring:)` opens the chat
    /// quoting the user's own newest message.
    func testInitializeReplyingTo_newestRowIsOwnEcho_prefersNewestInboundMessage() {
        let deps = makeDependencies(authSession: makeTestAuthSession(userEmail: "me@example.com"))
        let context = deps.viewContext
        let conversation = ConversationBuilder().visible().recentlyActive().build(in: context)
        let inbound = MessageBuilder().withSubject("Hello")
            .withSender(email: "alice@example.com").hoursAgo(2)
            .inConversation(conversation).build(in: context)
        let echo = makeSyncedOwnEcho(subject: "Re: Hello", hoursAgo: 1, in: conversation, context: context)
        let viewModel = ChatViewModel(conversation: conversation, chatDependencies: deps.makeChatDependencies())

        viewModel.initializeReplyingTo(lastMessage: echo)

        XCTAssertEqual(viewModel.replyingTo, inbound)
    }

    /// In a conversation with no inbound target, the user's own messages are
    /// the only possible targets and must keep advancing. A note-to-self is
    /// the main case, but there is no note-to-self conversation type: the
    /// rule keys on the absence of a valid inbound message, which is all this
    /// fixture builds (it is a default one-to-one chat).
    ///
    /// Revert-check: making the own-message refusal in
    /// `ChatViewModel.reconcileAutomaticReplyTarget` unconditional (refusing
    /// every own candidate, not only when the current target is inbound)
    /// leaves the target on the first note.
    func testUpdateReplyingTo_noInboundTarget_advancesOntoNewerOwnMessage() {
        let deps = makeDependencies(authSession: makeTestAuthSession(userEmail: "me@example.com"))
        let context = deps.viewContext
        let conversation = ConversationBuilder().visible().recentlyActive().build(in: context)
        let firstNote = makeSyncedOwnEcho(subject: "Groceries", hoursAgo: 2, in: conversation, context: context)
        let viewModel = ChatViewModel(conversation: conversation, chatDependencies: deps.makeChatDependencies())
        viewModel.initializeReplyingTo(lastMessage: firstNote)
        XCTAssertEqual(viewModel.replyingTo, firstNote)

        let followUp = makeSyncedOwnEcho(subject: "Re: Groceries", hoursAgo: 1, in: conversation, context: context)
        viewModel.updateReplyingToIfNewSubject(lastMessage: followUp)

        XCTAssertEqual(viewModel.replyingTo, followUp)
    }

    /// In a chat the user started, the own fallback target can already carry
    /// the "Re:" subject the other person's first reply repeats.
    ///
    /// Revert-check: removing the `currentReplyingTo.isFromMe` branch from
    /// `ChatViewModel.reconcileAutomaticReplyTarget` leaves the target on the
    /// user's own message.
    func testUpdateReplyingTo_ownFallbackTarget_yieldsToFirstInboundReplyWithSameSubject() {
        let deps = makeDependencies(authSession: makeTestAuthSession(userEmail: "me@example.com"))
        let context = deps.viewContext
        let conversation = ConversationBuilder().visible().recentlyActive().build(in: context)
        _ = makeSyncedOwnEcho(subject: "Lunch?", hoursAgo: 3, in: conversation, context: context)
        let ownFollowUp = makeSyncedOwnEcho(subject: "Re: Lunch?", hoursAgo: 2, in: conversation, context: context)
        let viewModel = ChatViewModel(conversation: conversation, chatDependencies: deps.makeChatDependencies())
        viewModel.initializeReplyingTo(lastMessage: ownFollowUp)
        XCTAssertEqual(viewModel.replyingTo, ownFollowUp)

        let inboundReply = MessageBuilder().withSubject("Re: Lunch?")
            .withSender(email: "alice@example.com").hoursAgo(1)
            .inConversation(conversation).build(in: context)
        viewModel.updateReplyingToIfNewSubject(lastMessage: inboundReply)

        XCTAssertEqual(viewModel.replyingTo, inboundReply)
    }

    /// One sync can save the other person's new-subject message together
    /// with an even newer echo of the user's own reply. The collection change
    /// delivers only the echo as the newest row, and no later change delivers
    /// the inbound message.
    ///
    /// Revert-check: making `ChatViewModel.reconcileAutomaticReplyTarget`
    /// compare `lastMessage` itself instead of
    /// `automaticReplyTarget(preferring:)`'s candidate refuses the echo and
    /// leaves the target on "Hello".
    func testUpdateReplyingTo_newerInboundBehindOwnEcho_advancesToInboundMessage() {
        let deps = makeDependencies(authSession: makeTestAuthSession(userEmail: "me@example.com"))
        let context = deps.viewContext
        let conversation = ConversationBuilder().visible().recentlyActive().build(in: context)
        let hello = MessageBuilder().withSubject("Hello")
            .withSender(email: "alice@example.com").hoursAgo(3)
            .inConversation(conversation).build(in: context)
        let viewModel = ChatViewModel(conversation: conversation, chatDependencies: deps.makeChatDependencies())
        viewModel.initializeReplyingTo(lastMessage: hello)
        XCTAssertEqual(viewModel.replyingTo, hello)

        let dinner = MessageBuilder().withSubject("Dinner Friday?")
            .withSender(email: "alice@example.com").hoursAgo(2)
            .inConversation(conversation).build(in: context)
        let echo = makeSyncedOwnEcho(subject: "Re: Hello", hoursAgo: 1, in: conversation, context: context)
        viewModel.updateReplyingToIfNewSubject(lastMessage: echo)

        XCTAssertEqual(viewModel.replyingTo, dinner)
    }

    /// A valid inbound target proves the conversation has one, even when the
    /// candidate fetch cannot see it (here it is trashed, so the chat-visible
    /// predicate excludes it). The user's own echo must still not take over.
    ///
    /// Revert-check: removing the `guard currentReplyingTo.isFromMe` in
    /// `ChatViewModel.reconcileAutomaticReplyTarget`'s `candidate.isFromMe`
    /// branch moves the target onto the echo ("Re: Hello" differs from
    /// "Hello").
    func testUpdateReplyingTo_inboundTargetHiddenFromCandidateFetch_neverYieldsToOwnEcho() {
        let deps = makeDependencies(authSession: makeTestAuthSession(userEmail: "me@example.com"))
        let context = deps.viewContext
        let conversation = ConversationBuilder().visible().recentlyActive().build(in: context)
        let hello = MessageBuilder().withSubject("Hello")
            .withSender(email: "alice@example.com").hoursAgo(2)
            .inConversation(conversation).build(in: context)
        let viewModel = ChatViewModel(conversation: conversation, chatDependencies: deps.makeChatDependencies())
        viewModel.initializeReplyingTo(lastMessage: hello)
        XCTAssertEqual(viewModel.replyingTo, hello)

        hello.addToLabels(LabelBuilder().trash().build(in: context))
        let echo = makeSyncedOwnEcho(subject: "Re: Hello", hoursAgo: 1, in: conversation, context: context)
        viewModel.updateReplyingToIfNewSubject(lastMessage: echo)

        XCTAssertEqual(viewModel.replyingTo, hello)
    }

    /// The mark answers only what it marks: of the IDs it is handed, the unread INBOX messages,
    /// never a read one or one outside the INBOX. The open chat announces exactly that answer
    /// (`ChatMessagesCoordinator.handleLatestWindowLayout`; architecture review 2026-11,
    /// gap-accessibility-architecture#2).
    ///
    /// Revert-check: returning `messageObjectIDs` in place of `unreadMessageIDs` from
    /// `ChatViewModel.markUnreadInboxMessagesAsReadIfNeeded` fails this.
    func testMarkUnreadInboxMessagesAsRead_returnsOnlyTheUnreadInboxMessagesItMarked() async throws {
        let stack = TestCoreDataStack()
        let messageActionsStack = MainQueueMessageActionsCoreDataStack(wrapping: stack)
        let context: NSManagedObjectContext = messageActionsStack.viewContext
        // Merge-driven assertions: the view model's row snapshots refresh when
        // the background read's save merges into the view context. On a
        // main-queue context the merge runs on the main queue, so it lands
        // while this test is suspended in its polls.
        context.automaticallyMergesChangesFromParent = true
        let pendingActionsManager = MockPendingActionsManager()
        let messageActions = MessageActions(
            coreDataStack: messageActionsStack,
            pendingActionsManager: pendingActionsManager
        )
        let baseDependencies = makeDependencies(
            authSession: makeTestAuthSession(userEmail: "me@example.com")
        ).makeChatDependencies()
        let chatDependencies = ChatDependencies(
            session: baseDependencies.session,
            content: baseDependencies.content,
            messaging: ChatMessagingDependencies(
                messageActions: messageActions,
                outboundMessageCoordinator: baseDependencies.messaging.outboundMessageCoordinator,
                outboundAttachmentContextBuilder: baseDependencies.messaging.outboundAttachmentContextBuilder,
                outboundReplyContextBuilder: baseDependencies.messaging.outboundReplyContextBuilder,
                composeForwardModeContextBuilder: baseDependencies.messaging.composeForwardModeContextBuilder
            ),
            contacts: baseDependencies.contacts,
            storage: ChatStorageDependencies(
                viewContext: context,
                makeBackgroundContext: { stack.newBackgroundContext() }
            ),
            fullEmailOpener: baseDependencies.fullEmailOpener
        )

        let conversation = ConversationBuilder()
            .visible()
            .withUnreadCount(1)
            .build(in: context)
        let inboxLabel = LabelBuilder().inbox().build(in: context)
        let unreadInbox = MessageBuilder()
            .withId("mark-unread-inbox-\(UUID().uuidString)")
            .unread()
            .inConversation(conversation)
            .build(in: context)
        unreadInbox.addToLabels(inboxLabel)
        let readInbox = MessageBuilder()
            .withId("mark-read-inbox-\(UUID().uuidString)")
            .read()
            .inConversation(conversation)
            .build(in: context)
        readInbox.addToLabels(inboxLabel)
        let unreadOutsideInbox = MessageBuilder()
            .withId("mark-unread-archived-\(UUID().uuidString)")
            .unread()
            .inConversation(conversation)
            .build(in: context)
        try context.save()
        let viewModel = ChatViewModel(
            conversation: conversation,
            chatDependencies: chatDependencies
        )

        let marked = viewModel.markUnreadInboxMessagesAsReadIfNeeded(messageObjectIDs: [
            unreadInbox.objectID,
            readInbox.objectID,
            unreadOutsideInbox.objectID
        ])

        XCTAssertEqual(marked, [unreadInbox.objectID])
        await waitUntil {
            await pendingActionsManager.pendingActionCount() == 1
        }
    }

    func testBackgroundReadLeavesLaterUnreadCountDurableForBlueDot() async throws {
        let stack = TestCoreDataStack()
        let messageActionsStack = MainQueueMessageActionsCoreDataStack(wrapping: stack)
        let context: NSManagedObjectContext = messageActionsStack.viewContext
        // Merge-driven assertions: the view model's row snapshots refresh when
        // the background read's save merges into the view context. On a
        // main-queue context the merge runs on the main queue, so it lands
        // while this test is suspended in its polls.
        context.automaticallyMergesChangesFromParent = true
        let pendingActionsManager = MockPendingActionsManager()
        let messageActions = MessageActions(
            coreDataStack: messageActionsStack,
            pendingActionsManager: pendingActionsManager
        )
        let baseDependencies = makeDependencies(
            authSession: makeTestAuthSession(userEmail: "me@example.com")
        ).makeChatDependencies()
        let chatDependencies = ChatDependencies(
            session: baseDependencies.session,
            content: baseDependencies.content,
            messaging: ChatMessagingDependencies(
                messageActions: messageActions,
                outboundMessageCoordinator: baseDependencies.messaging.outboundMessageCoordinator,
                outboundAttachmentContextBuilder: baseDependencies.messaging.outboundAttachmentContextBuilder,
                outboundReplyContextBuilder: baseDependencies.messaging.outboundReplyContextBuilder,
                composeForwardModeContextBuilder: baseDependencies.messaging.composeForwardModeContextBuilder
            ),
            contacts: baseDependencies.contacts,
            storage: ChatStorageDependencies(
                viewContext: context,
                makeBackgroundContext: { stack.newBackgroundContext() }
            ),
            fullEmailOpener: baseDependencies.fullEmailOpener
        )

        let conversation = ConversationBuilder()
            .visible()
            .withUnreadCount(1)
            .build(in: context)
        let inboxLabel = LabelBuilder().inbox().build(in: context)
        let initialMessage = MessageBuilder()
            .withId("initial-unread")
            .unread()
            .inConversation(conversation)
            .build(in: context)
        initialMessage.addToLabels(inboxLabel)
        try context.save()

        let viewModel = ChatViewModel(
            conversation: conversation,
            chatDependencies: chatDependencies
        )
        let initialUnreadSnapshot = await messageActions.snapshotUnreadInboxMessageObjectIDs(
            conversationID: conversation.objectID
        )

        let laterMessage = MessageBuilder()
            .withId("later-unread")
            .unread()
            .inConversation(conversation)
            .build(in: context)
        laterMessage.addToLabels(inboxLabel)
        conversation.inboxUnreadCount = 2
        try context.save()

        viewModel.markConversationAsRead(messageObjectIDs: initialUnreadSnapshot)
        await waitUntil {
            await pendingActionsManager.pendingActionCount() == 1
        }

        PendingActionBuilder()
            .markAsRead()
            .forMessage("pending-action-activity")
            .build(in: context)
        try context.save()

        let verificationContext = stack.newBackgroundContext()
        let conversationObjectID = conversation.objectID
        let durableUnreadCount = await verificationContext.perform {
            let durableConversation = try? verificationContext.existingObject(
                with: conversationObjectID
            ) as? Conversation
            return durableConversation?.inboxUnreadCount
        }
        XCTAssertEqual(durableUnreadCount, 1)

        context.refreshAllObjects()
        XCTAssertFalse(initialMessage.isUnread)
        XCTAssertTrue(laterMessage.isUnread)
        XCTAssertEqual(ConversationSnapshot(from: conversation).inboxUnreadCount, 1)
    }

    /// Opening a chat snapshots its unread INBOX messages and marks exactly
    /// those read. The snapshot's fetch is queued in the turn the chat opens
    /// and needs nothing more from the main actor, which is laying the
    /// transcript out just then: here the main thread is held until the
    /// fetch has run, and a message saved after it stays unread.
    ///
    /// Revert-check: awaiting
    /// `messageActions.snapshotUnreadInboxMessageObjectIDs(conversationID:)`
    /// inside the detached task of
    /// `ChatViewModel.markConversationAsReadIfNeeded`, in place of calling
    /// `startUnreadInboxSnapshot` before it, starts no fetch while the main
    /// thread is held, and the hold times out.
    func testMarkConversationAsReadIfNeeded_snapshotIsFetchedBeforeTheMainActorIsFreeAgain() async throws {
        let stack = TestCoreDataStack()
        let countingStack = FetchCountingMessageActionsStack(
            wrapping: MainQueueMessageActionsCoreDataStack(wrapping: stack),
            coordinator: stack.persistentContainer.persistentStoreCoordinator
        )
        let context: NSManagedObjectContext = countingStack.viewContext
        let pendingActionsManager = MockPendingActionsManager()
        let messageActions = MessageActions(
            coreDataStack: countingStack,
            pendingActionsManager: pendingActionsManager,
            rollupMutationSerializer: ConversationRollupMutationSerializer(),
            syncRunCoordinator: SyncRunCoordinator()
        )
        let baseDependencies = makeDependencies(
            authSession: makeTestAuthSession(userEmail: "me@example.com")
        ).makeChatDependencies()
        let chatDependencies = ChatDependencies(
            session: baseDependencies.session,
            content: baseDependencies.content,
            messaging: ChatMessagingDependencies(
                messageActions: messageActions,
                outboundMessageCoordinator: baseDependencies.messaging.outboundMessageCoordinator,
                outboundAttachmentContextBuilder: baseDependencies.messaging.outboundAttachmentContextBuilder,
                outboundReplyContextBuilder: baseDependencies.messaging.outboundReplyContextBuilder,
                composeForwardModeContextBuilder: baseDependencies.messaging.composeForwardModeContextBuilder
            ),
            contacts: baseDependencies.contacts,
            storage: ChatStorageDependencies(
                viewContext: context,
                makeBackgroundContext: { stack.newBackgroundContext() }
            ),
            fullEmailOpener: baseDependencies.fullEmailOpener
        )

        let conversation = ConversationBuilder()
            .visible()
            .withUnreadCount(1)
            .build(in: context)
        let inboxLabel = LabelBuilder().inbox().build(in: context)
        let unreadAtOpen = MessageBuilder()
            .withId("unread-at-open")
            .unread()
            .inConversation(conversation)
            .build(in: context)
        unreadAtOpen.addToLabels(inboxLabel)
        try context.save()
        let viewModel = ChatViewModel(conversation: conversation, chatDependencies: chatDependencies)

        viewModel.markConversationAsReadIfNeeded()
        // No await between the call and here: the main actor has not been
        // free since the chat "opened".
        XCTAssertTrue(
            holdThisThread(until: { countingStack.fetchCount(ofEntity: "Message") >= 1 }),
            "The chat-open snapshot waited for the main actor"
        )

        let savedAfterOpen = MessageBuilder()
            .withId("saved-after-open")
            .unread()
            .inConversation(conversation)
            .build(in: context)
        savedAfterOpen.addToLabels(inboxLabel)
        try context.save()

        await waitUntil {
            await pendingActionsManager.pendingActionCount() == 1
        }
        let queued = await pendingActionsManager.queuedConversationActions
        XCTAssertEqual(queued.first?.messageIds, ["unread-at-open"])
        context.refreshAllObjects()
        XCTAssertFalse(unreadAtOpen.isUnread)
        XCTAssertTrue(savedAfterOpen.isUnread)
    }

    /// A reply marks the chat's unread INBOX mail read, as opening the chat does. A chat marks
    /// mail read only when it first appears and when mail arrives while someone can be looking
    /// at it (`ChatView.isChatActiveAndUncovered`). Mail that came in while the Mac's window was
    /// behind another app, or while the iPhone's scene was inactive with the chat open, was
    /// never looked at again: the user came back, read it and answered it, and the chat's row
    /// kept its unread dot with the user's own reply as its preview (Kevin, 2026-12-01, on the
    /// Mac, where a chat stays open for as long as its row is selected).
    ///
    /// Revert-check: deleting the `markConversationAsReadIfNeeded()` call from
    /// `ChatViewModel.sendReply` queues no action and the wait times out, with the arrival still
    /// unread and the conversation still counting one.
    func testSendReply_marksTheChatsUnreadInboxMailRead() async throws {
        let stack = TestCoreDataStack()
        let messageActionsStack = MainQueueMessageActionsCoreDataStack(wrapping: stack)
        let context: NSManagedObjectContext = messageActionsStack.viewContext
        let pendingActionsManager = MockPendingActionsManager()
        let serializer = ConversationRollupMutationSerializer()
        let messageActions = MessageActions(
            coreDataStack: messageActionsStack,
            pendingActionsManager: pendingActionsManager,
            rollupMutationSerializer: serializer,
            syncRunCoordinator: SyncRunCoordinator()
        )
        let coordinator = MockChatOutboundMessageCoordinator()
        let baseDependencies = makeDependencies(
            authSession: makeTestAuthSession(userEmail: "me@example.com")
        ).makeChatDependencies()
        let chatDependencies = ChatDependencies(
            session: baseDependencies.session,
            content: baseDependencies.content,
            messaging: ChatMessagingDependencies(
                messageActions: messageActions,
                outboundMessageCoordinator: coordinator,
                outboundAttachmentContextBuilder: baseDependencies.messaging.outboundAttachmentContextBuilder,
                outboundReplyContextBuilder: baseDependencies.messaging.outboundReplyContextBuilder,
                composeForwardModeContextBuilder: baseDependencies.messaging.composeForwardModeContextBuilder
            ),
            contacts: baseDependencies.contacts,
            storage: ChatStorageDependencies(
                viewContext: context,
                makeBackgroundContext: { stack.newBackgroundContext() }
            ),
            fullEmailOpener: baseDependencies.fullEmailOpener
        )

        // The state the chat is in when the user comes back to it: one INBOX message that
        // arrived with nobody looking, so nothing marked it read.
        let conversation = ConversationBuilder()
            .visible()
            .withUnreadCount(1)
            .build(in: context)
        let inboxLabel = LabelBuilder().inbox().build(in: context)
        let arrivedWhileAway = MessageBuilder()
            .withId("arrived-while-away-\(UUID().uuidString)")
            .unread()
            .inConversation(conversation)
            .build(in: context)
        arrivedWhileAway.addToLabels(inboxLabel)
        try context.save()
        let arrivalID = arrivedWhileAway.id
        let viewModel = ChatViewModel(
            conversation: conversation,
            chatDependencies: chatDependencies,
            conversationMutationSerializer: serializer,
            composerDirectory: ChatReplyComposerDirectory()
        )
        viewModel.replyingTo = arrivedWhileAway
        viewModel.replyText = "why would it be inactive?"

        let result = await viewModel.sendReply()

        XCTAssertNotNil(result)
        XCTAssertNotNil(coordinator.lastRequest, "The reply was not handed to the coordinator")
        await waitUntil {
            await pendingActionsManager.pendingActionCount() == 1
        }
        let queued = await pendingActionsManager.queuedConversationActions
        XCTAssertEqual(queued.first?.type, .markRead)
        XCTAssertEqual(queued.first?.messageIds, [arrivalID])

        // Read from the store, not through the view context's objects.
        let verificationContext = stack.newBackgroundContext()
        let arrivalObjectID = arrivedWhileAway.objectID
        let conversationObjectID = conversation.objectID
        let stored: (isUnread: Bool?, unreadCount: Int32?) = await verificationContext.perform {
            let message = try? verificationContext.existingObject(with: arrivalObjectID) as? Message
            let storedConversation = try? verificationContext.existingObject(
                with: conversationObjectID
            ) as? Conversation
            return (message?.isUnread, storedConversation?.inboxUnreadCount)
        }
        XCTAssertEqual(stored.isUnread, false)
        XCTAssertEqual(stored.unreadCount, 0, "The row's dot is this count")
    }

    func testOpenEmailReaderFromTextBubbleCreatesReaderRoute() throws {
        let deps = makeDependencies(authSession: makeTestAuthSession(userEmail: "me@example.com"))
        let context = deps.viewContext
        let conversation = ConversationBuilder()
            .withDisplayName("Test Chat")
            .visible()
            .recentlyActive()
            .build(in: context)
        let message = MessageBuilder()
            .withId("message-1")
            .withSubject("Spring Sale")
            .withSender(email: "sender@example.com", name: "Sender")
            .inConversation(conversation)
            .build(in: context)

        let viewModel = ChatViewModel(
            conversation: conversation,
            chatDependencies: deps.makeChatDependencies()
        )

        viewModel.openEmailReader(
            for: message.objectID,
            source: .textBubble,
            initialMode: .original
        )

        let route = try XCTUnwrap(viewModel.emailReaderRoute)
        XCTAssertEqual(route.messageObjectID, message.objectID)
        XCTAssertEqual(route.conversationObjectID, conversation.objectID)
        XCTAssertEqual(route.source, .textBubble)
        XCTAssertEqual(route.initialMode, .original)
    }

    func testOpenEmailReaderFromContextMenuCreatesReaderRoute() throws {
        let deps = makeDependencies(authSession: makeTestAuthSession(userEmail: "me@example.com"))
        let context = deps.viewContext
        let conversation = ConversationBuilder()
            .withDisplayName("Test Chat")
            .visible()
            .recentlyActive()
            .build(in: context)
        let message = MessageBuilder()
            .withId("message-context-menu")
            .withSubject("Context Menu")
            .withSender(email: "sender@example.com", name: "Sender")
            .inConversation(conversation)
            .build(in: context)

        let viewModel = ChatViewModel(
            conversation: conversation,
            chatDependencies: deps.makeChatDependencies()
        )

        viewModel.openEmailReader(
            for: message.objectID,
            source: .contextMenu,
            initialMode: .original
        )

        let route = try XCTUnwrap(viewModel.emailReaderRoute)
        XCTAssertEqual(route.messageObjectID, message.objectID)
        XCTAssertEqual(route.source, .contextMenu)
    }

    func testOpenEmailReaderFromPreviewCardCreatesReaderRoute() throws {
        let deps = makeDependencies(authSession: makeTestAuthSession(userEmail: "me@example.com"))
        let context = deps.viewContext
        let conversation = ConversationBuilder()
            .withDisplayName("Test Chat")
            .visible()
            .recentlyActive()
            .build(in: context)
        let message = MessageBuilder()
            .withId("message-preview-card")
            .withSubject("Preview Card")
            .withSender(email: "sender@example.com", name: "Sender")
            .inConversation(conversation)
            .build(in: context)

        let viewModel = ChatViewModel(
            conversation: conversation,
            chatDependencies: deps.makeChatDependencies()
        )

        viewModel.openEmailReader(
            for: message.objectID,
            source: .previewCard,
            initialMode: .original
        )

        let route = try XCTUnwrap(viewModel.emailReaderRoute)
        XCTAssertEqual(route.messageObjectID, message.objectID)
        XCTAssertEqual(route.source, .previewCard)
    }

    func testDismissDestination_clearsEmailReaderRoute() {
        let deps = makeDependencies(authSession: makeTestAuthSession(userEmail: "me@example.com"))
        let context = deps.viewContext
        let conversation = ConversationBuilder()
            .withDisplayName("Test Chat")
            .visible()
            .recentlyActive()
            .build(in: context)
        let message = MessageBuilder()
            .withId("message-2")
            .withSubject("Original Message")
            .withSender(email: "sender@example.com", name: "Sender")
            .inConversation(conversation)
            .build(in: context)

        let viewModel = ChatViewModel(
            conversation: conversation,
            chatDependencies: deps.makeChatDependencies()
        )
        viewModel.openEmailReader(
            for: message.objectID,
            source: .textBubble,
            initialMode: .original
        )

        viewModel.dismissDestination()

        XCTAssertNil(viewModel.destination)
    }

    func testSetMessageToForward_buildsForwardSnapshotsAtViewModelEdge() {
        let deps = makeDependencies(authSession: makeTestAuthSession(userEmail: "me@example.com"))
        let context = deps.viewContext
        AttachmentPaths.setupDirectories()
        let conversation = ConversationBuilder()
            .withDisplayName("Test Chat")
            .visible()
            .recentlyActive()
            .build(in: context)

        let me = PersonBuilder()
            .withEmail("me@example.com")
            .withDisplayName("Me")
            .build(in: context)

        let other = PersonBuilder()
            .withEmail("friend@example.com")
            .withDisplayName("Friend")
            .build(in: context)

        addConversationParticipant(person: me, to: conversation, in: context)
        addConversationParticipant(person: other, to: conversation, in: context)

        let message = MessageBuilder()
            .withId("message-forward")
            .withSubject("Forward Me")
            .withSender(email: "friend@example.com", name: "Friend")
            .withBody("Original forward body")
            .inConversation(conversation)
            .build(in: context)
        XCTAssertNotNil(deps.htmlContentHandler.saveHTML(
            "<html><body><p>Forwarded HTML body</p><img src='CID:Inline%40example.com'></body></html>",
            for: message.id
        ))
        defer { deps.htmlContentHandler.deleteHTML(for: message.id) }

        let firstRegularAttachmentID = "attachment-regular-1"
        let secondRegularAttachmentID = "attachment-regular-2"
        let inlineAttachmentID = "attachment-inline"
        let firstRegularPath = AttachmentPaths.originalPath(
            messageId: message.id,
            attachmentId: firstRegularAttachmentID,
            ext: "pdf"
        )
        let secondRegularPath = AttachmentPaths.originalPath(
            messageId: message.id,
            attachmentId: secondRegularAttachmentID,
            ext: "pdf"
        )
        XCTAssertTrue(AttachmentPaths.saveData(Data("regular".utf8), to: firstRegularPath))
        XCTAssertTrue(AttachmentPaths.saveData(Data("changed".utf8), to: secondRegularPath))
        defer {
            AttachmentPaths.deleteFile(at: firstRegularPath)
            AttachmentPaths.deleteFile(at: secondRegularPath)
        }

        let inlinePath = AttachmentPaths.originalPath(
            messageId: message.id,
            attachmentId: inlineAttachmentID,
            ext: "png"
        )
        XCTAssertTrue(AttachmentPaths.saveData(Data("inline".utf8), to: inlinePath))
        defer { AttachmentPaths.deleteFile(at: inlinePath) }

        let _ = AttachmentBuilder()
            .withId(firstRegularAttachmentID)
            .withFilename("report.pdf")
            .withMimeType("application/pdf")
            .withByteSize(91_248)
            .withLocalURL(firstRegularPath)
            .downloaded()
            .forMessage(message)
            .build(in: context)
        let _ = AttachmentBuilder()
            .withId(secondRegularAttachmentID)
            .withFilename("report.pdf")
            .withMimeType("application/pdf")
            .withByteSize(91_248)
            .withLocalURL(secondRegularPath)
            .downloaded()
            .forMessage(message)
            .build(in: context)
        let _ = AttachmentBuilder()
            .withId(inlineAttachmentID)
            .withFilename("inline.png")
            .withMimeType("image/png")
            .withLocalURL(inlinePath)
            .withContentId("INLINE@example.com")
            .downloaded()
            .forMessage(message)
            .build(in: context)

        let viewModel = ChatViewModel(
            conversation: conversation,
            chatDependencies: deps.makeChatDependencies()
        )

        viewModel.setMessageToForward(message)

        guard case .forwardCompose(let context) = viewModel.destination else {
            return XCTFail("Expected forward compose destination")
        }
        XCTAssertEqual(context.id, "message-forward")
        XCTAssertEqual(context.initialSubject, "Fwd: Forward Me")
        XCTAssertTrue(context.forwardedPlainTextBody.contains("Original forward body"))
        XCTAssertTrue(context.forwardedHTMLBody?.contains("Forwarded HTML body") == true)
        XCTAssertEqual(context.forwardedInlineAttachmentInfos.count, 1)
        XCTAssertEqual(context.forwardedInlineAttachmentInfos.first?.contentId, "INLINE@example.com")
        XCTAssertEqual(
            context.forwardedInlineAttachmentInfos.first?.localURL,
            inlinePath
        )
        XCTAssertEqual(context.forwardedRegularAttachments.count, 2)
        XCTAssertEqual(context.forwardedRegularAttachments.map(\.filename), ["report.pdf", "report.pdf"])
        XCTAssertEqual(Set(context.forwardedRegularAttachments.compactMap(\.localURL)),
                       Set([firstRegularPath, secondRegularPath]))
    }

    func testSetMessageToForward_rejectsUnreadableInlineAttachmentWithVisibleError() async throws {
        let deps = makeDependencies(
            authSession: makeTestAuthSession(userEmail: "me@example.com")
        )
        let context = deps.viewContext
        let conversation = ConversationBuilder()
            .withDisplayName("Test Chat")
            .visible()
            .recentlyActive()
            .build(in: context)
        let message = MessageBuilder()
            .withId("message-forward-legacy-inline")
            .withSubject("Forward Me")
            .withAttachments()
            .inConversation(conversation)
            .build(in: context)
        let attachmentID = "legacy-inline"
        XCTAssertNotNil(deps.htmlContentHandler.saveHTML("<img src='CID:Inline%40example.com'>", for: message.id))
        defer { deps.htmlContentHandler.deleteHTML(for: message.id) }
        _ = AttachmentBuilder()
            .withId(attachmentID)
            .withFilename("inline.png")
            .withMimeType("image/png")
            .withContentId("INLINE@example.com")
            .withLocalURL(
                AttachmentPaths.originalPath(idOrUUID: attachmentID, ext: "png")
            )
            .downloaded()
            .forMessage(message)
            .build(in: context)
        let downloadRequests = ForwardDownloadRequests()
        let viewModel = ChatViewModel(
            conversation: conversation,
            chatDependencies: deps.makeChatDependencies(
                // The download fails: the row still has no file of this message's.
                downloadAttachmentForForwarding: { attachment in
                    downloadRequests.ids.append(attachment.id ?? "")
                }
            )
        )

        viewModel.isModalShownOverApp = { false } // Whatever the test host shows.
        viewModel.setMessageToForward(message)
        let preparation = try XCTUnwrap(viewModel.forwardPreparationTask)
        await preparation.value

        XCTAssertEqual(downloadRequests.ids, [attachmentID])
        XCTAssertNil(viewModel.destination)
        XCTAssertEqual(viewModel.sendErrorAlert?.title, "Couldn’t Forward Message")
        XCTAssertEqual(
            viewModel.sendErrorAlert?.message,
            "inline.png is still being prepared. Wait for it to finish before sending."
        )
    }

    func testSetMessageToForward_entityEncodedReferencedImage_keepsContentIDAndInlineMIME() async throws {
        let authSession = makeTestAuthSession(userEmail: "me@example.com")
        let deps = makeDependencies(authSession: authSession)
        let context = deps.viewContext
        let conversation = ConversationBuilder().visible().recentlyActive().build(in: context)
        let message = MessageBuilder().withId(UUID().uuidString).inConversation(conversation).build(in: context)
        let source = """
        <p>Reference cid:f_lrosxhxg0 in your notes.</p><img src='&#99;id:logo&#64;&#10;example.com#mark'>
        <!-- <img src="cid:f_lrosxhxg0"> -->
        <!--[if mso]><v:imagedata src="cid:outlook@example.com"/><![endif]-->
        <div style="background-image:image-set('cid:background@example.com' 1x)"></div>
        <style>.retina { background:-webkit-image-set("cid:retina@example.com" 2x) }</style>
        """
        XCTAssertNotNil(deps.htmlContentHandler.saveHTML(source, for: message.id))
        defer { deps.htmlContentHandler.deleteHTML(for: message.id) }

        AttachmentPaths.setupDirectories()
        let parts = [("logo", "png", "image/png", "logo@example.com"),
                     ("outlook", "png", "image/png", "outlook@example.com"),
                     ("background", "png", "image/png", "background@example.com"),
                     ("retina", "png", "image/png", "retina@example.com"),
                     ("report", "pdf", "application/pdf", "f_lrosxhxg0")]
        var paths: [String] = []
        defer { paths.forEach { AttachmentPaths.deleteFile(at: $0) } }
        for (name, ext, mimeType, contentID) in parts {
            let path = AttachmentPaths.originalPath(messageId: message.id, attachmentId: name, ext: ext)
            XCTAssertTrue(AttachmentPaths.saveData(Data(name.utf8), to: path))
            paths.append(path)
            _ = AttachmentBuilder().withId(name).withFilename("\(name).\(ext)").withMimeType(mimeType)
                .withContentId(contentID).withLocalURL(path).downloaded().forMessage(message).build(in: context)
        }

        let chat = ChatViewModel(conversation: conversation, chatDependencies: deps.makeChatDependencies())
        chat.setMessageToForward(message)
        guard case .forwardCompose(let forward) = chat.destination else { return XCTFail("Expected forward compose") }
        let compose = ComposeViewModel(mode: .forward(forward), dependencies: deps.makeComposeDependencies())
        compose.setupForMode()
        defer { compose.attachmentManager.clear() }
        XCTAssertEqual(compose.attachments.map(\.filename), ["report.pdf"])

        let api = MockGmailAPIClient()
        let service = GmailSendService(viewContext: context, apiClient: api, authSession: authSession)
        let builder = OutboundAttachmentContextBuilder(viewContext: context)
        _ = try await service.sendNew(
            to: ["recipient@example.com"], body: forward.forwardedPlainTextBody, htmlBody: forward.forwardedHTMLBody,
            attachmentInfos: builder.buildSendAttachments(from: compose.attachments).map(\.info),
            inlineAttachmentInfos: builder.buildInlineAttachmentInfos(from: compose.attachmentManager.inlineAttachments),
            messageId: MimeBuilder.messageId(forOptimisticMessageID: message.id), beforeTransmission: {}
        )

        let raw = try XCTUnwrap(api.sendMessageCalls.first?.rawMessage)
        let mime = try FakeGmailMIME.messagePart(of: XCTUnwrap(Data(base64UrlEncoded: raw)), partId: "")
        let related = try XCTUnwrap(mime.parts?.first { $0.mimeType == "multipart/related" })
        let alternative = try XCTUnwrap(related.parts?.first { $0.mimeType == "multipart/alternative" })
        let html = try XCTUnwrap(alternative.parts?.first { $0.mimeType == "text/html" }?.body?.data)
        let htmlBytes = try XCTUnwrap(Data(base64UrlEncoded: html))
        XCTAssertTrue(String(decoding: htmlBytes, as: UTF8.self).contains(source))
        for name in ["logo", "outlook", "background", "retina"] {
            let image = try XCTUnwrap(related.parts?.first { $0.filename == "\(name).png" })
            XCTAssertEqual(image.headers?.first { $0.name == "Content-ID" }?.value, "<\(name)@example.com>")
            XCTAssertEqual(image.headers?.first { $0.name == "Content-Disposition" }?.value, "inline; filename=\"\(name).png\"")
        }
        let report = try XCTUnwrap(mime.parts?.first { $0.filename == "report.pdf" })
        XCTAssertEqual(report.headers?.first { $0.name == "Content-Disposition" }?.value, "attachment; filename=\"report.pdf\"")
        XCTAssertNil(report.headers?.first { $0.name == "Content-ID" })
    }

    func testSetMessageToForward_gmailComposedFileWithUnreferencedContentID_isRegularAttachment() {
        assertContentIDFileIsRegular(html: "<p>No inline resources</p>")
    }

    func testSetMessageToForward_noStoredHTML_contentIDFileIsRegular() {
        assertContentIDFileIsRegular(html: nil)
    }

    func testSetMessageToForward_failedDownloadOfUnreferencedContentIDFile_opensDraftNotAlert() async throws {
        let deps = makeDependencies(authSession: makeTestAuthSession(userEmail: "me@example.com"))
        let context = deps.viewContext
        let conversation = ConversationBuilder().withDisplayName("Test").visible().recentlyActive().build(in: context)
        let message = MessageBuilder().withId(UUID().uuidString).withSubject("Forward").withAttachments().inConversation(conversation).build(in: context)
        XCTAssertNotNil(deps.htmlContentHandler.saveHTML("<p>Original file was cid:f_lrosxhxg0 </p>", for: message.id))
        defer { deps.htmlContentHandler.deleteHTML(for: message.id) }
        _ = AttachmentBuilder().withId("missing").withFilename("file.pdf").withMimeType("application/pdf")
            .withContentId("f_lrosxhxg0").forMessage(message).build(in: context)
        let viewModel = ChatViewModel(conversation: conversation, chatDependencies: deps.makeChatDependencies(
            downloadAttachmentForForwarding: { _ in }
        ))
        viewModel.isModalShownOverApp = { false }
        viewModel.setMessageToForward(message)
        await (try XCTUnwrap(viewModel.forwardPreparationTask)).value
        guard case .forwardCompose(let forward) = viewModel.destination else { return XCTFail("Expected forward compose") }
        XCTAssertNil(viewModel.sendErrorAlert)
        XCTAssertTrue(forward.forwardedInlineAttachmentInfos.isEmpty)
        let compose = ComposeViewModel(mode: .forward(forward), dependencies: deps.makeComposeDependencies())
        compose.setupForMode()
        XCTAssertEqual(compose.skippedForwardAttachmentCount, 1)
        XCTAssertTrue(compose.attachments.isEmpty)
    }

    private func assertContentIDFileIsRegular(html: String?, file: StaticString = #filePath, line: UInt = #line) {
        let deps = makeDependencies(authSession: makeTestAuthSession(userEmail: "me@example.com"))
        let context = deps.viewContext
        let conversation = ConversationBuilder().withDisplayName("Test").visible().recentlyActive().build(in: context)
        let message = MessageBuilder().withId(UUID().uuidString).withSubject("Forward").inConversation(conversation).build(in: context)
        if let html {
            XCTAssertNotNil(deps.htmlContentHandler.saveHTML(html, for: message.id), file: file, line: line)
        }
        defer { deps.htmlContentHandler.deleteHTML(for: message.id) }
        AttachmentPaths.setupDirectories()
        let path = AttachmentPaths.originalPath(messageId: message.id, attachmentId: "file", ext: "pdf")
        XCTAssertTrue(AttachmentPaths.saveData(Data("pdf".utf8), to: path), file: file, line: line)
        defer { AttachmentPaths.deleteFile(at: path) }
        _ = AttachmentBuilder().withId("file").withFilename("file.pdf").withMimeType("application/pdf")
            .withContentId("f_lrosxhxg0").withLocalURL(path).downloaded().forMessage(message).build(in: context)
        let viewModel = ChatViewModel(conversation: conversation, chatDependencies: deps.makeChatDependencies())
        viewModel.setMessageToForward(message)
        guard case .forwardCompose(let forward) = viewModel.destination else {
            return XCTFail("Expected forward compose", file: file, line: line)
        }
        XCTAssertTrue(forward.forwardedInlineAttachmentInfos.isEmpty, file: file, line: line)
        XCTAssertEqual(forward.forwardedRegularAttachments.count, 1, file: file, line: line)
    }

    /// Attachments download only when asked for, so a forward of a message the chat never
    /// drew is the first to ask: it downloads what has no file, then opens the draft with it.
    /// The fake download saves on a background context, as the downloader does, and the view
    /// context does not merge, so the draft has the file only because the forward reads it
    /// again.
    ///
    /// Revert-check: making `setMessageToForward` open the draft at once makes this fail (the
    /// attachment is skipped and no download is asked for), and so does dropping its refresh
    /// of the message's attachments.
    func testSetMessageToForward_downloadsAttachmentWithoutFileFirst_thenOpensDraftWithIt() async throws {
        let stack = TestCoreDataStack()
        let context: NSManagedObjectContext = stack.makeMainQueueViewContext()
        AttachmentPaths.setupDirectories()
        let conversation = ConversationBuilder()
            .withDisplayName("Test Chat")
            .visible()
            .recentlyActive()
            .build(in: context)
        let message = MessageBuilder()
            .withId("message-forward-on-demand")
            .withSubject("Forward Me")
            .withAttachments()
            .inConversation(conversation)
            .build(in: context)
        let attachmentID = "attachment-never-shown"
        let downloadedPath = AttachmentPaths.originalPath(
            messageId: message.id,
            attachmentId: attachmentID,
            ext: "pdf"
        )
        defer { AttachmentPaths.deleteFile(at: downloadedPath) }
        let attachment = AttachmentBuilder()
            .withId(attachmentID)
            .withFilename("report.pdf")
            .withMimeType("application/pdf")
            .queued()
            .forMessage(message)
            .build(in: context)
        try context.save()
        let attachmentObjectID = attachment.objectID

        let downloadRequests = ForwardDownloadRequests()
        let chatDependencies = makeChatDependencies(
            viewContext: context,
            stack: stack,
            downloadAttachmentForForwarding: { requested in
                downloadRequests.ids.append(requested.id ?? "")
                XCTAssertTrue(AttachmentPaths.saveData(Data("report".utf8), to: downloadedPath))
                let background = stack.newBackgroundContext()
                await background.perform {
                    guard let row = try? background.existingObject(with: attachmentObjectID) as? Attachment else {
                        return XCTFail("The attachment's row is missing")
                    }
                    row.localURL = downloadedPath
                    row.state = .downloaded
                    do {
                        try background.save()
                    } catch {
                        XCTFail("Saving the download failed: \(error)")
                    }
                }
            }
        )
        let viewModel = ChatViewModel(conversation: conversation, chatDependencies: chatDependencies)

        viewModel.isModalShownOverApp = { false } // Whatever the test host shows.
        viewModel.setMessageToForward(message)
        XCTAssertNil(viewModel.destination, "The draft waits for the download")
        let preparation = try XCTUnwrap(viewModel.forwardPreparationTask)
        viewModel.setMessageToForward(message)
        await preparation.value

        XCTAssertEqual(downloadRequests.ids, [attachmentID], "Forward on the same message again asks for nothing more")
        XCTAssertNil(viewModel.forwardPreparationTask)
        guard case .forwardCompose(let forwardContext) = viewModel.destination else {
            return XCTFail("Expected forward compose destination")
        }
        XCTAssertEqual(forwardContext.forwardedRegularAttachments.compactMap(\.localURL), [downloadedPath])
    }

    func testFreshRegularPDFDownloadFailureOpensDraftWithExplicitSkip() async throws {
        try await assertFreshRegularPDFForward(evictedBody: false, sourceToken: "original")
    }

    func testFreshRegularPDFFailureWithBodyRecoveryUsesSameTokenOnlyOnce() async throws {
        try await assertFreshRegularPDFForward(evictedBody: true, sourceToken: "original")
    }

    func testFreshRegularPDFCanUseANewTokenFromBodyRecovery() async throws {
        try await assertFreshRegularPDFForward(evictedBody: true, sourceToken: "rotated", replacementSucceeds: true)
    }

    func testFreshRegularPDFSkipAfterReplacementTokenFailsDoesNotRetryIt() async throws {
        try await assertFreshRegularPDFForward(evictedBody: false, sourceToken: "rotated", expiredToken: true)
    }

    func testFreshRegularPDFRecoveryDoesNotCycleBackToAnExhaustedToken() async throws {
        try await assertFreshRegularPDFForward(evictedBody: true, sourceToken: "rotated", revertsToOriginal: true)
    }

    private func assertFreshRegularPDFForward(
        evictedBody: Bool, sourceToken: String, expiredToken: Bool = false, replacementSucceeds: Bool = false,
        revertsToOriginal: Bool = false
    ) async throws {
        let api = MockGmailAPIClient()
        let deps = makeForwardRecoveryDependencies(TestCoreDataStack(), api: api)
        let id = UUID().uuidString
        func source(_ token: String) -> GmailMessage {
            GmailMessageBuilder().withId(id).withBodyHtml("<p>Original message</p>")
                .withAttachment(filename: "report.pdf", mimeType: "application/pdf", attachmentId: token, size: 5).build()
        }
        let processed = try await MessageProcessor().processGmailMessage(source("original"), myAliases: [])
        let persister = MessagePersister(coreDataStack: deps.coreDataStack, photoPrefetcher: { _ in })
        try await persister.createNewMessage(try XCTUnwrap(processed), labelIds: nil, myAliases: [], in: deps.viewContext)
        let request = Message.fetchRequest()
        request.predicate = NSPredicate(format: "id == %@", id)
        let message = try XCTUnwrap(deps.viewContext.fetch(request).first)
        XCTAssertNotNil(try XCTUnwrap(message.attachmentsArray.first).verifiedGmailPartID)
        if evictedBody {
            deps.htmlContentHandler.deleteHTML(for: id)
            message.bodyStorageURI = nil
            message.bodyEvicted = true
        }
        try deps.viewContext.save()
        defer {
            deps.htmlContentHandler.deleteHTML(for: id)
            removeForwardRecoveryFiles(message)
        }
        let actual = Data("hello".utf8)
        let original = source("original")
        let remote = ForwardRecoveryResponse(source(sourceToken))
        api.getMessageOperation = { _, _ in await remote.message }
        api.getAttachmentOperation = { _, token in
            if token == "rotated", revertsToOriginal {
                await remote.replace(with: original)
                throw APIError.notFound(token)
            }
            if token == "original", expiredToken { throw APIError.notFound(token) }
            if token == "rotated", replacementSucceeds { return actual }
            throw URLError(.notConnectedToInternet)
        }
        let chat = ChatViewModel(conversation: try XCTUnwrap(message.conversation), chatDependencies: deps.makeChatDependencies())
        chat.isModalShownOverApp = { false }
        chat.setMessageToForward(message)
        await chat.forwardPreparationTask?.value
        XCTAssertEqual(api.getAttachmentCalls.map(\.attachmentId), sourceToken == "rotated" ? ["original", "rotated"] : ["original"])
        let fullReads = (evictedBody ? 1 : 0) + (expiredToken ? 1 : 0) + (revertsToOriginal ? 1 : 0)
        XCTAssertEqual(api.getMessageCallCountSnapshot(), fullReads)
        XCTAssertNil(chat.sendErrorAlert)
        let bytes = try await forwardWireFiles(chat, dependencies: deps, expected: replacementSucceeds ? 1 : 0,
                                               skipped: replacementSucceeds ? 0 : 1)
        XCTAssertEqual(bytes, replacementSucceeds ? [actual] : [])
    }

    func testOrdinaryDownloaderRecoversBothEqualPartsAfterFreshIngestOrExactRefetch() async throws {
        for initialIngest in [true, false] {
            let api = MockGmailAPIClient()
            let deps = makeForwardRecoveryDependencies(TestCoreDataStack(), api: api)
            let id: String
            if initialIngest {
                id = UUID().uuidString
                let source = equalMetadataSource(id)
                let processed = try await MessageProcessor().processGmailMessage(source, myAliases: [])
                let persister = MessagePersister(coreDataStack: deps.coreDataStack, photoPrefetcher: { _ in })
                try await persister.createNewMessage(try XCTUnwrap(processed), labelIds: nil, myAliases: [], in: deps.viewContext)
                try deps.viewContext.save()
            } else {
                let message = makeForwardRecoveryMessage(deps)
                id = message.id
                for token in ["z-first", "a-next"] {
                    _ = makeForwardRecoveryRow(message, token: token, filename: "report.pdf", size: 5)
                }
                try deps.viewContext.save()
                try await refetchForwardMessage(equalMetadataSource(id), dependencies: deps)
            }
            let request = Message.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", id)
            let stored = try XCTUnwrap(deps.viewContext.fetch(request).first)
            defer { removeForwardRecoveryFiles(stored) }
            let rotated = equalMetadataSource(id, first: "new-first", second: "new-next")
            api.getMessageResponses[id] = rotated
            if initialIngest {
                try await refetchForwardMessage(rotated, dependencies: deps)
                XCTAssertEqual(stored.attachmentsArray.count, 2)
            }
            for (old, current, data) in [("z-first", "new-first", Data("first".utf8)),
                                         ("a-next", "new-next", Data("other".utf8))] {
                api.attachmentResponses["\(id):\(current)"] = data
                let row = try XCTUnwrap(stored.attachmentsArray.first { $0.id == old })
                let bytes = await deps.attachmentDownloader.downloadAttachmentData(
                    attachmentObjectID: row.objectID, messageId: id, in: deps.viewContext
                )
                XCTAssertEqual(bytes, data, "Ordinary download before any forward")
            }
            XCTAssertEqual(api.getAttachmentCalls.map(\.attachmentId), ["z-first", "new-first", "a-next", "new-next"])
            XCTAssertEqual(stored.attachmentsForForwarding(using: nil).compactMap(\.id), ["z-first", "a-next"])
        }
    }

    func testForwardRecoversBothRotatedEqualMetadataPartsInWireOrderAfterReopeningStore() async throws {
        let url = TestCoreDataStack.makeTemporarySQLiteStoreURL()
        let firstStack = TestCoreDataStack(storeKind: .sqliteStore(at: url))
        let first = makeForwardRecoveryDependencies(firstStack, api: MockGmailAPIClient())
        let message = makeForwardRecoveryMessage(first)
        let id = message.id
        for token in ["old1", "old2"] {
            _ = makeForwardRecoveryRow(message, token: token, filename: "report.pdf", size: 5)
        }
        try first.viewContext.save()
        let source = equalMetadataSource(id)
        try await refetchForwardMessage(source, dependencies: first)
        XCTAssertEqual(message.attachmentsArray.count, 2)
        XCTAssertTrue(message.attachmentsArray.allSatisfy { $0.gmailPartID == nil && $0.gmailPartOrdinal == nil })
        first.viewContext.reset()
        let coordinator = firstStack.persistentContainer.persistentStoreCoordinator
        try coordinator.remove(XCTUnwrap(coordinator.persistentStores.first))

        let api = MockGmailAPIClient()
        api.getMessageResponses[id] = source
        api.attachmentResponses["\(id):z-first"] = Data("first".utf8)
        api.attachmentResponses["\(id):a-next"] = Data("other".utf8)
        let deps = makeForwardRecoveryDependencies(TestCoreDataStack(storeKind: .sqliteStore(at: url)), api: api)
        let request = Message.fetchRequest()
        request.predicate = NSPredicate(format: "id == %@", id)
        let reopened = try XCTUnwrap(deps.viewContext.fetch(request).first)
        let chat = ChatViewModel(conversation: try XCTUnwrap(reopened.conversation), chatDependencies: deps.makeChatDependencies())
        chat.isModalShownOverApp = { false }
        chat.setMessageToForward(reopened)
        await chat.forwardPreparationTask?.value
        let bytes = try await forwardWireFiles(chat, dependencies: deps, expected: 2)
        XCTAssertEqual(bytes, [Data("first".utf8), Data("other".utf8)])
        XCTAssertEqual(reopened.attachmentsArray.count, 2)
        let prior = deps.coreDataStack.persistentContainer.persistentStoreCoordinator
        deps.viewContext.reset()
        try prior.remove(XCTUnwrap(prior.persistentStores.first))
        let cachedAPI = MockGmailAPIClient()
        let cachedDeps = makeForwardRecoveryDependencies(TestCoreDataStack(storeKind: .sqliteStore(at: url)), api: cachedAPI)
        let cached = try XCTUnwrap(cachedDeps.viewContext.fetch(request).first)
        defer { removeForwardRecoveryFiles(cached) }
        let cachedChat = ChatViewModel(conversation: try XCTUnwrap(cached.conversation), chatDependencies: cachedDeps.makeChatDependencies())
        cachedChat.isModalShownOverApp = { false }
        cachedChat.setMessageToForward(cached)
        await cachedChat.forwardPreparationTask?.value
        let repeated = try await forwardWireFiles(cachedChat, dependencies: cachedDeps, expected: 2)
        XCTAssertEqual(repeated, bytes, "A cached forward retains MIME order across a store reopen")
        XCTAssertEqual(cachedAPI.getMessageCallCountSnapshot(), 0)
        XCTAssertTrue(cachedAPI.getAttachmentCalls.isEmpty)
    }

    func testCachedForwardCollapsesOrdinarilyRecoveredSingletonAliasesAfterReopen() async throws {
        try await assertSingletonAliasesAfterReopen(alreadyOnDisk: false)
    }

    func testCachedForwardCollapsesReadableLegacyRowsMappedBySingletonSourceAfterReopen() async throws {
        try await assertSingletonAliasesAfterReopen(alreadyOnDisk: true)
    }

    func testCachedForwardKeepsExactTokenBytesBesideConflictingLegacyCache() async throws {
        try await assertSingletonAliasesAfterReopen(alreadyOnDisk: true, hasExactToken: true)
    }

    private func assertSingletonAliasesAfterReopen(alreadyOnDisk: Bool, hasExactToken: Bool = false) async throws {
        let url = TestCoreDataStack.makeTemporarySQLiteStoreURL()
        let api = MockGmailAPIClient()
        let deps = makeForwardRecoveryDependencies(TestCoreDataStack(storeKind: .sqliteStore(at: url)), api: api)
        let message = makeForwardRecoveryMessage(deps)
        let id = message.id
        let pdf = Data("hello".utf8), twins = Data("twins".utf8), unknown = Data("extra".utf8), trigger = Data("fetch".utf8)
        let oldBytes = hasExactToken ? Data("older".utf8) : pdf
        let a = makeForwardRecoveryRow(message, token: "old-a", filename: "report.pdf", size: 5, bytes: alreadyOnDisk ? oldBytes : nil)
        let b = makeForwardRecoveryRow(message, token: hasExactToken ? "singleton" : "old-b", filename: "report.pdf", size: 5,
                                      bytes: alreadyOnDisk ? pdf : nil)
        for (token, bytes) in [("twin-z", twins), ("twin-a", twins), ("unknown", unknown)] {
            _ = makeForwardRecoveryRow(message, token: token, filename: "twin.pdf", size: 5, bytes: bytes)
        }
        _ = makeForwardRecoveryRow(message, token: "expired-trigger", filename: "fetch.pdf", size: 5)
        try deps.viewContext.save()
        api.getMessageResponses[id] = GmailMessageBuilder().withId(id)
            .withAttachment(filename: "twin.pdf", mimeType: "application/pdf", attachmentId: "twin-z", size: 5)
            .withAttachment(filename: "report.pdf", mimeType: "application/pdf", attachmentId: "singleton", size: 5)
            .withAttachment(filename: "fetch.pdf", mimeType: "application/pdf", attachmentId: "trigger", size: 5)
            .withAttachment(filename: "twin.pdf", mimeType: "application/pdf", attachmentId: "twin-a", size: 5).build()
        api.attachmentResponses["\(id):singleton"] = pdf
        api.attachmentResponses["\(id):trigger"] = trigger
        if !alreadyOnDisk {
            for row in [a, b] {
                let bytes = await deps.attachmentDownloader.downloadAttachmentData(
                    attachmentObjectID: row.objectID, messageId: id, in: deps.viewContext
                )
                XCTAssertEqual(bytes, pdf)
            }
        }
        let expected = [twins, pdf, trigger, twins] + (hasExactToken ? [oldBytes] : []) + [unknown]
        let chat = ChatViewModel(conversation: try XCTUnwrap(message.conversation), chatDependencies: deps.makeChatDependencies())
        chat.isModalShownOverApp = { false }
        chat.setMessageToForward(message)
        await chat.forwardPreparationTask?.value
        let live = try await forwardWireFiles(chat, dependencies: deps, expected: expected.count)
        XCTAssertEqual(live, expected)
        XCTAssertGreaterThan(api.getMessageCallCountSnapshot(), 0)
        let firstStore = deps.coreDataStack.persistentContainer.persistentStoreCoordinator
        deps.viewContext.reset()
        try firstStore.remove(XCTUnwrap(firstStore.persistentStores.first))

        let offline = MockGmailAPIClient()
        let reopened = makeForwardRecoveryDependencies(TestCoreDataStack(storeKind: .sqliteStore(at: url)), api: offline)
        let request = Message.fetchRequest()
        request.predicate = NSPredicate(format: "id == %@", id)
        let cached = try XCTUnwrap(reopened.viewContext.fetch(request).first)
        defer { removeForwardRecoveryFiles(cached) }
        XCTAssertEqual(cached.attachmentsArray.count, 6)
        let aliases = cached.attachmentsArray.filter { $0.filename == "report.pdf" }
        XCTAssertEqual(aliases.compactMap(\.gmailPartID), hasExactToken ? ["2"] : ["2", "2"])
        for row in aliases {
            XCTAssertEqual(AttachmentPaths.loadData(from: row.readableLocalURLValue), row.id == "old-a" ? oldBytes : pdf)
        }
        XCTAssertNil(cached.attachmentsArray.first { $0.id == "unknown" }?.gmailPartID)
        let repeated = ChatViewModel(conversation: try XCTUnwrap(cached.conversation), chatDependencies: reopened.makeChatDependencies())
        repeated.isModalShownOverApp = { false }
        repeated.setMessageToForward(cached)
        await repeated.forwardPreparationTask?.value
        let bytes = try await forwardWireFiles(repeated, dependencies: reopened, expected: expected.count)
        XCTAssertEqual(bytes, expected)
        if !hasExactToken {
            // Both provider downloads and equal hash-verified originals can supply the part.
            let first = try XCTUnwrap(aliases.first { $0.id == "old-a" })
            AttachmentPaths.deleteFile(at: try XCTUnwrap(first.localURL))
            let chat = ChatViewModel(conversation: try XCTUnwrap(cached.conversation), chatDependencies: reopened.makeChatDependencies())
            chat.isModalShownOverApp = { false }
            chat.setMessageToForward(cached)
            await chat.forwardPreparationTask?.value
            let afterEviction = try await forwardWireFiles(chat, dependencies: reopened, expected: expected.count)
            XCTAssertEqual(afterEviction, expected)
        }
        XCTAssertEqual(offline.getMessageCallCountSnapshot(), 0)
        XCTAssertTrue(offline.getAttachmentCalls.isEmpty)
    }

    func testEvictedExactSingletonRefetchesItsOwnBytesAfterRotationDespiteConflictingCache() async throws {
        let api = MockGmailAPIClient()
        let deps = makeForwardRecoveryDependencies(TestCoreDataStack(), api: api)
        let message = makeForwardRecoveryMessage(deps)
        let actual = Data("hello".utf8), older = Data("older".utf8), trigger = Data("fetch".utf8)
        let exact = makeForwardRecoveryRow(message, token: "singleton", filename: "report.pdf", size: 5, bytes: actual)
        let old = makeForwardRecoveryRow(message, token: "old-a", filename: "report.pdf", size: 5, bytes: older)
        _ = makeForwardRecoveryRow(message, token: "stale-trigger", filename: "fetch.pdf", size: 5)
        try deps.viewContext.save()
        defer { removeForwardRecoveryFiles(message) }
        func source(_ token: String) -> GmailMessage {
            GmailMessageBuilder().withId(message.id)
                .withAttachment(filename: "report.pdf", mimeType: "application/pdf", attachmentId: token, size: 5)
                .withAttachment(filename: "fetch.pdf", mimeType: "application/pdf", attachmentId: "trigger", size: 5).build()
        }
        api.getMessageResponses[message.id] = source("singleton")
        api.attachmentResponses["\(message.id):trigger"] = trigger
        let expected = [actual, trigger, older]
        func forward() async throws -> [Data] {
            let chat = ChatViewModel(conversation: try XCTUnwrap(message.conversation), chatDependencies: deps.makeChatDependencies())
            chat.isModalShownOverApp = { false }
            chat.setMessageToForward(message)
            await chat.forwardPreparationTask?.value
            return try await forwardWireFiles(chat, dependencies: deps, expected: expected.count)
        }
        let first = try await forward()
        XCTAssertEqual(first, expected)
        AttachmentPaths.deleteFile(at: try XCTUnwrap(exact.localURL))
        api.getMessageResponses[message.id] = source("rotated")
        api.attachmentResponses["\(message.id):rotated"] = actual
        let repeated = try await forward()
        XCTAssertEqual(repeated, expected)
        XCTAssertTrue(api.getAttachmentCalls.contains { $0.attachmentId == "rotated" })
        XCTAssertEqual(AttachmentPaths.loadData(from: exact.readableLocalURLValue), actual)
        XCTAssertEqual(AttachmentPaths.loadData(from: old.readableLocalURLValue), older)
        AttachmentPaths.deleteFile(at: try XCTUnwrap(exact.localURL))
        api.getMessageResponses[message.id] = nil
        api.getMessageErrors[message.id] = URLError(.notConnectedToInternet)
        let offline = ChatViewModel(conversation: try XCTUnwrap(message.conversation), chatDependencies: deps.makeChatDependencies())
        offline.isModalShownOverApp = { false }
        offline.setMessageToForward(message)
        await offline.forwardPreparationTask?.value
        XCTAssertNil(offline.destination)
        XCTAssertEqual(offline.sendErrorAlert?.title, "Couldn’t Forward Message")
        XCTAssertEqual(AttachmentPaths.loadData(from: old.readableLocalURLValue), older)
    }

    func testConflictingCachedSingletonCandidatesFetchActualPartAndPreserveUnmappedBytes() async throws {
        for sourceBytes in ["later", "third"] {
            let api = MockGmailAPIClient()
            let deps = makeForwardRecoveryDependencies(TestCoreDataStack(), api: api)
            let message = makeForwardRecoveryMessage(deps)
            let earlier = Data("older".utf8), later = Data("later".utf8), actual = Data(sourceBytes.utf8), trigger = Data("fetch".utf8)
            let a = makeForwardRecoveryRow(message, token: "a", filename: "report.pdf", size: 5, bytes: earlier)
            let z = makeForwardRecoveryRow(message, token: "z", filename: "report.pdf", size: 5, bytes: later)
            _ = makeForwardRecoveryRow(message, token: "stale-trigger", filename: "fetch.pdf", size: 5)
            try deps.viewContext.save()
            defer { removeForwardRecoveryFiles(message) }
            api.getMessageResponses[message.id] = GmailMessageBuilder().withId(message.id)
                .withAttachment(filename: "report.pdf", mimeType: "application/pdf", attachmentId: "current", size: 5)
                .withAttachment(filename: "fetch.pdf", mimeType: "application/pdf", attachmentId: "trigger", size: 5).build()
            api.attachmentResponses["\(message.id):current"] = actual
            api.attachmentResponses["\(message.id):trigger"] = trigger
            let expected = [actual, trigger, earlier] + (actual == later ? [] : [later])
            for _ in 0..<2 {
                let chat = ChatViewModel(conversation: try XCTUnwrap(message.conversation), chatDependencies: deps.makeChatDependencies())
                chat.isModalShownOverApp = { false }
                chat.setMessageToForward(message)
                await chat.forwardPreparationTask?.value
                let bytes = try await forwardWireFiles(chat, dependencies: deps, expected: expected.count)
                XCTAssertEqual(bytes, expected)
            }
            XCTAssertEqual(api.getAttachmentCalls.filter { $0.attachmentId == "current" }.count, 1)
            XCTAssertEqual(api.getMessageCallCountSnapshot(), 1)
            XCTAssertEqual(AttachmentPaths.loadData(from: a.readableLocalURLValue), earlier)
            XCTAssertEqual(AttachmentPaths.loadData(from: z.readableLocalURLValue), later)
        }
    }

    func testRepeatedRotationsAfterReopenReuseSourceRowsAndKeepAmbiguousPreviewAndOriginal() async throws {
        try await assertRepeatedForwardRotations(firstPartAlreadyCached: false)
    }

    func testRepeatedRotationsKeepAnAlreadyDownloadedExactMatchAtItsOriginalPath() async throws {
        try await assertRepeatedForwardRotations(firstPartAlreadyCached: true)
    }

    private func assertRepeatedForwardRotations(firstPartAlreadyCached: Bool) async throws {
        let url = TestCoreDataStack.makeTemporarySQLiteStoreURL()
        let saved = Data("saved".utf8)
        let preview = Data("thumbnail".utf8)
        let expected = [Data("first".utf8), Data("other".utf8), saved]
        var messageID: String?
        var initialRows: Set<URL>?
        for rotation in 1...3 {
            let api = MockGmailAPIClient()
            let stack = TestCoreDataStack(storeKind: .sqliteStore(at: url))
            let deps = makeForwardRecoveryDependencies(stack, api: api)
            let message: Message
            if let messageID {
                let request = Message.fetchRequest()
                request.predicate = NSPredicate(format: "id == %@", messageID)
                message = try XCTUnwrap(deps.viewContext.fetch(request).first)
            } else {
                message = makeForwardRecoveryMessage(deps)
                messageID = message.id
                _ = makeForwardRecoveryRow(message, token: "cached", filename: "report.pdf", size: 5, bytes: saved)
                let evicted = makeForwardRecoveryRow(message, token: "evicted", filename: "report.pdf", size: 5)
                let path = AttachmentPaths.previewPath(messageId: message.id, attachmentId: "evicted")
                XCTAssertTrue(AttachmentPaths.saveData(preview, to: path))
                evicted.previewURL = path
                evicted.originalEvicted = true
                evicted.state = .downloaded
                if firstPartAlreadyCached {
                    _ = makeForwardRecoveryRow(message, token: "z-1", filename: "report.pdf", size: 5, bytes: expected[0])
                }
                try deps.viewContext.save()
            }
            let first = "z-\(rotation)"
            let second = "a-\(rotation)"
            api.getMessageResponses[message.id] = equalMetadataSource(message.id, first: first, second: second)
            api.attachmentResponses["\(message.id):\(first)"] = expected[0]
            api.attachmentResponses["\(message.id):\(second)"] = expected[1]
            let chat = ChatViewModel(conversation: try XCTUnwrap(message.conversation), chatDependencies: deps.makeChatDependencies())
            chat.isModalShownOverApp = { false }
            chat.setMessageToForward(message)
            await chat.forwardPreparationTask?.value
            let bytes = try await forwardWireFiles(chat, dependencies: deps, expected: 3)
            XCTAssertEqual(bytes, expected, "rotation \(rotation)")
            let currentDownloads = api.getAttachmentCalls.map(\.attachmentId).filter { $0 == first || $0 == second }
            let expectedDownloads: [String]
            switch rotation {
            case 1: expectedDownloads = firstPartAlreadyCached ? [second] : [first, second]
            case 2: expectedDownloads = []
            default: expectedDownloads = [first]
            }
            XCTAssertEqual(currentDownloads.sorted(), expectedDownloads.sorted())
            let rows = message.attachmentsArray
            XCTAssertEqual(rows.count, 4)
            let rowIDs = Set(rows.map { $0.objectID.uriRepresentation() })
            if let initialRows { XCTAssertEqual(rowIDs, initialRows) } else { initialRows = rowIDs }
            let evicted = try XCTUnwrap(rows.first { $0.id == "evicted" })
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(AttachmentPaths.fullURL(for: evicted.readablePreviewURLValue))), preview)
            let known = try XCTUnwrap(rows.first { $0.id == "z-1" })
            XCTAssertEqual(known.readableLocalURLValue, AttachmentPaths.originalPath(messageId: message.id, attachmentId: "z-1", ext: "pdf"))
            if rotation == 2 {
                // The original of one proven part also goes missing before another rotation.
                AttachmentPaths.deleteFile(at: try XCTUnwrap(known.localURL))
                known.localURL = nil
                known.state = .queued
                try deps.viewContext.save()
            }
            if rotation == 3 { removeForwardRecoveryFiles(message) }
            deps.viewContext.reset()
            let coordinator = stack.persistentContainer.persistentStoreCoordinator
            try coordinator.remove(XCTUnwrap(coordinator.persistentStores.first))
        }
    }

    func testForwardPreservesAmbiguousCachedBytesBesideBothAuthoritativeFiles() async throws {
        let api = MockGmailAPIClient()
        let deps = makeForwardRecoveryDependencies(TestCoreDataStack(), api: api)
        let message = makeForwardRecoveryMessage(deps)
        let saved = Data("saved".utf8)
        _ = makeForwardRecoveryRow(message, token: "cached", filename: "report.pdf", size: 5, bytes: saved)
        _ = makeForwardRecoveryRow(message, token: "old", filename: "report.pdf", size: 5)
        try deps.viewContext.save()
        defer { removeForwardRecoveryFiles(message) }
        api.getMessageResponses[message.id] = equalMetadataSource(message.id)
        api.attachmentResponses["\(message.id):z-first"] = Data("first".utf8)
        api.attachmentResponses["\(message.id):a-next"] = Data("other".utf8)
        let chat = ChatViewModel(conversation: try XCTUnwrap(message.conversation), chatDependencies: deps.makeChatDependencies())
        chat.isModalShownOverApp = { false }
        chat.setMessageToForward(message)
        await chat.forwardPreparationTask?.value
        let bytes = try await forwardWireFiles(chat, dependencies: deps, expected: 3)
        XCTAssertEqual(bytes, [Data("first".utf8), Data("other".utf8), saved])
    }

    func testForwardStillReportsAMissingOriginalWithoutCompleteSourceCoverage() async throws {
        let deps = makeForwardRecoveryDependencies(TestCoreDataStack(), api: MockGmailAPIClient())
        let message = makeForwardRecoveryMessage(deps)
        _ = makeForwardRecoveryRow(message, token: "missing", filename: "missing.pdf", size: 5)
        _ = makeForwardRecoveryRow(message, token: "saved", filename: "report.pdf", size: 5, bytes: Data("saved".utf8))
        try deps.viewContext.save()
        defer { removeForwardRecoveryFiles(message) }
        let chat = ChatViewModel(conversation: try XCTUnwrap(message.conversation), chatDependencies: deps.makeChatDependencies())
        chat.isModalShownOverApp = { false }
        chat.setMessageToForward(message)
        await chat.forwardPreparationTask?.value
        let bytes = try await forwardWireFiles(chat, dependencies: deps, expected: 1, skipped: 1)
        XCTAssertEqual(bytes, [Data("saved".utf8)])
    }

    func testForwardRefusesPartialRecoveryOfTwoSourceParts() async throws {
        let api = MockGmailAPIClient()
        let deps = makeForwardRecoveryDependencies(TestCoreDataStack(), api: api)
        let message = makeForwardRecoveryMessage(deps)
        for token in ["old1", "old2"] { _ = makeForwardRecoveryRow(message, token: token, filename: "report.pdf", size: 5) }
        try deps.viewContext.save()
        defer { removeForwardRecoveryFiles(message) }
        let original = equalMetadataSource(message.id)
        // The original second part disappears from a later provider response.
        // An equal-sized first part must never supply its bytes.
        let incomplete = GmailMessageBuilder().withId(message.id)
            .withAttachment(filename: "report.pdf", mimeType: "application/pdf", attachmentId: "wrong-sibling", size: 5).build()
        let response = ForwardRecoveryResponse(original)
        api.getMessageOperation = { _, _ in await response.message }
        api.getAttachmentOperation = { _, token in
            switch token {
            case "z-first": return Data("first".utf8)
            case "a-next":
                await response.replace(with: incomplete)
                throw APIError.notFound(token)
            case "wrong-sibling": return Data("wrong".utf8)
            default: throw APIError.notFound(token)
            }
        }
        let chat = ChatViewModel(conversation: try XCTUnwrap(message.conversation), chatDependencies: deps.makeChatDependencies())
        chat.isModalShownOverApp = { false }
        chat.setMessageToForward(message)
        await chat.forwardPreparationTask?.value
        XCTAssertNil(chat.destination)
        XCTAssertEqual(chat.sendErrorAlert?.title, "Couldn’t Forward Message")
        XCTAssertFalse(api.getAttachmentCalls.contains { $0.attachmentId == "wrong-sibling" })
    }

    func testForwardRefetchDuringTransferKeepsOriginalPreviewAndWireBytes() async throws {
        let api = MockGmailAPIClient()
        let deps = makeForwardRecoveryDependencies(TestCoreDataStack(), api: api)
        let message = makeForwardRecoveryMessage(deps)
        let png = try TestImageData.encoded(as: .png, pixelSizes: [CGSize(width: 8, height: 8)])
        let row = makeForwardRecoveryRow(message, token: "old", filename: "picture.png", size: png.count)
        try deps.viewContext.save()
        defer { removeForwardRecoveryFiles(message) }
        let parked = expectation(description: "old token is transferring")
        let gate = ForwardTransferGate()
        api.getAttachmentOperation = { _, token in
            guard token == "old" else { throw APIError.notFound(token) }
            parked.fulfill()
            await gate.wait()
            return png
        }
        let chat = ChatViewModel(conversation: try XCTUnwrap(message.conversation), chatDependencies: deps.makeChatDependencies())
        chat.isModalShownOverApp = { false }
        chat.setMessageToForward(message)
        await fulfillment(of: [parked], timeout: 3)
        let source = GmailMessageBuilder().withId(message.id)
            .withAttachment(filename: "picture.png", mimeType: "image/png", attachmentId: "rotated", size: png.count).build()
        try await refetchForwardMessage(source, dependencies: deps)
        await gate.release()
        await chat.forwardPreparationTask?.value
        XCTAssertEqual(row.id, "old")
        XCTAssertEqual(row.readableLocalURLValue, AttachmentPaths.originalPath(messageId: message.id, attachmentId: "old", ext: "png"))
        XCTAssertEqual(row.readablePreviewURLValue, AttachmentPaths.previewPath(messageId: message.id, attachmentId: "old"))
        XCTAssertEqual(AttachmentPaths.loadData(from: row.readablePreviewURLValue), png)
        for unused in [AttachmentPaths.originalPath(messageId: message.id, attachmentId: "rotated", ext: "png"),
                       AttachmentPaths.previewPath(messageId: message.id, attachmentId: "rotated")] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(AttachmentPaths.fullURL(for: unused)).path))
        }
        let bytes = try await forwardWireFiles(chat, dependencies: deps, expected: 1)
        XCTAssertEqual(bytes, [png])
        XCTAssertEqual(api.getAttachmentCalls.map(\.attachmentId), ["old"])
    }

    func testForwardJoiningBubbleAfterFullGETKeepsProofUntilReplacementCompletes() async throws {
        let api = MockGmailAPIClient()
        let deps = makeForwardRecoveryDependencies(TestCoreDataStack(), api: api)
        let message = makeForwardRecoveryMessage(deps)
        let last = Data("last".utf8), first = Data("first".utf8)
        let stale = makeForwardRecoveryRow(message, token: "old", filename: "last.pdf", size: last.count)
        _ = makeForwardRecoveryRow(message, token: "copy", filename: "last.pdf", size: last.count, bytes: last)
        _ = makeForwardRecoveryRow(message, token: "first", filename: "first.pdf", size: first.count, bytes: first)
        try deps.viewContext.save()
        defer { removeForwardRecoveryFiles(message) }
        api.getMessageResponses[message.id] = GmailMessageBuilder().withId(message.id)
            .withAttachment(filename: "first.pdf", mimeType: "application/pdf", attachmentId: "first", size: first.count)
            .withAttachment(filename: "last.pdf", mimeType: "application/pdf", attachmentId: "new", size: last.count).build()
        let parked = expectation(description: "the bubble has finished the full GET")
        let gate = ForwardTransferGate()
        api.getAttachmentOperation = { _, token in
            guard token == "new" else { throw APIError.notFound(token) }
            parked.fulfill()
            await gate.wait()
            return last
        }
        let bubble = Task { await deps.attachmentDownloader.downloadAttachmentIfNeeded(for: stale, priority: .shown) }
        await fulfillment(of: [parked], timeout: 3)
        let chat = ChatViewModel(conversation: try XCTUnwrap(message.conversation), chatDependencies: deps.makeChatDependencies())
        chat.isModalShownOverApp = { false }
        chat.setMessageToForward(message)
        let deadline = ContinuousClock.now + .seconds(3)
        while deps.attachmentDownloader.askedDownloadKeyCount == 0, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertEqual(deps.attachmentDownloader.askedDownloadKeyCount, 1)
        await gate.release()
        await bubble.value
        await chat.forwardPreparationTask?.value
        let bytes = try await forwardWireFiles(chat, dependencies: deps, expected: 2)
        XCTAssertEqual(bytes, [first, last])
        XCTAssertEqual(api.getMessageCallCount, 1)
        XCTAssertEqual(api.getAttachmentCalls.map(\.attachmentId), ["old", "new"])
    }

    private func makeForwardRecoveryDependencies(
        _ stack: TestCoreDataStack, api: MockGmailAPIClient, userEmail: String = "me@example.test"
    ) -> Dependencies {
        let core = CoreDataStack(persistentContainerForTesting: stack.persistentContainer)
        return Dependencies(coreDataStack: core, authSession: makeTestAuthSession(userEmail: userEmail),
                            tokenManager: MockTokenManager(), htmlContentRecoveryService: HTMLContentRecoveryService(gmailAPIClientProvider: { api }),
                            attachmentDownloader: AttachmentDownloader(apiClient: api, coreDataStack: core))
    }

    private func makeForwardRecoveryMessage(_ deps: Dependencies) -> Message {
        let conversation = ConversationBuilder().visible().recentlyActive().build(in: deps.viewContext)
        return MessageBuilder().withId(UUID().uuidString).withAttachments().inConversation(conversation).build(in: deps.viewContext)
    }

    private func makeForwardRecoveryRow(_ message: Message, token: String, filename: String, size: Int, bytes: Data? = nil) -> Attachment {
        let mime = filename.hasSuffix(".png") ? "image/png" : "application/pdf"
        let builder = AttachmentBuilder().withId(token).withFilename(filename).withMimeType(mime).withByteSize(Int64(size))
        if let bytes {
            AttachmentPaths.setupDirectories()
            let ext = AttachmentPaths.storedFileExtension(filename: filename, mimeType: mime)
            let path = AttachmentPaths.originalPath(messageId: message.id, attachmentId: token, ext: ext)
            XCTAssertTrue(AttachmentPaths.saveData(bytes, to: path))
            _ = builder.withLocalURL(path).downloaded()
        }
        return builder.forMessage(message).build(in: message.managedObjectContext!)
    }

    private func equalMetadataSource(_ id: String, first: String = "z-first", second: String = "a-next") -> GmailMessage {
        GmailMessageBuilder().withId(id)
            .withAttachment(filename: "report.pdf", mimeType: "application/pdf", attachmentId: first, size: 5)
            .withAttachment(filename: "report.pdf", mimeType: "application/pdf", attachmentId: second, size: 5).build()
    }

    private func refetchForwardMessage(_ source: GmailMessage, dependencies: Dependencies) async throws {
        let processed = try await MessageProcessor().processGmailMessage(source, myAliases: [])
        let persister = MessagePersister(coreDataStack: dependencies.coreDataStack, photoPrefetcher: { _ in })
        let persisted = await persister.updateExistingMessage(try XCTUnwrap(processed), labelIds: nil, in: dependencies.viewContext)
        XCTAssertTrue(persisted)
        try dependencies.viewContext.save()
    }

    private func removeForwardRecoveryFiles(_ message: Message) {
        for row in message.attachmentsArray {
            for path in [row.localURL, row.previewURL].compactMap({ $0 }) { AttachmentPaths.deleteFile(at: path) }
        }
    }

    private func forwardWireFiles(_ chat: ChatViewModel, dependencies: Dependencies, expected: Int, skipped: Int = 0) async throws -> [Data] {
        guard case .forwardCompose(let forward) = chat.destination else {
            XCTFail("Expected a complete forward")
            return []
        }
        let compose = ComposeViewModel(mode: .forward(forward), dependencies: dependencies.makeComposeDependencies())
        compose.setupForMode()
        defer { compose.attachmentManager.clear() }
        XCTAssertEqual(compose.skippedForwardAttachmentCount, skipped)
        XCTAssertEqual(compose.attachments.count, expected)
        let api = MockGmailAPIClient()
        let service = GmailSendService(viewContext: dependencies.viewContext, apiClient: api, authSession: dependencies.authSession)
        let builder = OutboundAttachmentContextBuilder(viewContext: dependencies.viewContext)
        _ = try await service.sendNew(to: ["recipient@example.test"], body: forward.forwardedPlainTextBody,
                                      htmlBody: forward.forwardedHTMLBody,
                                      attachmentInfos: builder.buildSendAttachments(from: compose.attachments).map(\.info),
                                      messageId: MimeBuilder.messageId(forOptimisticMessageID: forward.id), beforeTransmission: {})
        let wire = try XCTUnwrap(api.sendMessageCalls.first?.rawMessage)
        let mime = try FakeGmailMIME.messagePart(of: XCTUnwrap(Data(base64UrlEncoded: wire)), partId: "")
        let files = mime.parts?.filter { $0.filename?.isEmpty == false } ?? []
        XCTAssertEqual(files.count, expected)
        return try files.map { try XCTUnwrap($0.body?.data.flatMap { Data(base64UrlEncoded: $0) }) }
    }

    func testSetMessageToForward_recoverySourceAndFetchFailureDetermineTheDraftChips() async throws {
        for fetchSucceeds in [true, false] {
            let stack = TestCoreDataStack()
            let context = stack.makeMainQueueViewContext()
            let conversation = ConversationBuilder().visible().recentlyActive().build(in: context)
            let message = MessageBuilder().withId(UUID().uuidString).withAttachments()
                .inConversation(conversation).build(in: context)
            message.bodyEvicted = true
            AttachmentPaths.setupDirectories()
            var paths: [String] = []
            defer { paths.forEach { AttachmentPaths.deleteFile(at: $0) } }
            for (token, filename) in [("a", "first.pdf"), ("old", "first.pdf"), ("z", "last.pdf")] {
                let path = AttachmentPaths.originalPath(messageId: message.id, attachmentId: token, ext: "pdf")
                paths.append(path)
                XCTAssertTrue(AttachmentPaths.saveData(Data(filename.utf8), to: path))
                _ = AttachmentBuilder().withId(token).withFilename(filename).withMimeType("application/pdf")
                    .withByteSize(Int64(filename.utf8.count)).withLocalURL(path).downloaded().forMessage(message).build(in: context)
            }
            try context.save()
            let api = MockGmailAPIClient()
            if fetchSucceeds {
                api.getMessageResponses[message.id] = GmailMessageBuilder().withId(message.id)
                    .withAttachment(filename: "last.pdf", mimeType: "application/pdf", attachmentId: "z", size: 8)
                    .withAttachment(filename: "first.pdf", mimeType: "application/pdf", attachmentId: "a", size: 9).build()
            } else {
                api.getMessageError = URLError(.notConnectedToInternet)
            }
            let service = HTMLContentRecoveryService(gmailAPIClientProvider: { api })
            let dependencies = makeChatDependencies(
                viewContext: context, stack: stack,
                downloadAttachmentForForwarding: { _ in XCTFail("All originals are present") },
                recoverBodyForForwarding: { await service.recoverBodyForForwarding(messageId: $0) }
            )
            let viewModel = ChatViewModel(conversation: conversation, chatDependencies: dependencies)
            viewModel.isModalShownOverApp = { false }
            viewModel.setMessageToForward(message)
            await viewModel.forwardPreparationTask?.value
            guard case .forwardCompose(let draft) = viewModel.destination else { return XCTFail("Expected draft") }
            let expected = fetchSucceeds ? ["last.pdf", "first.pdf"] : ["first.pdf", "first.pdf", "last.pdf"]
            XCTAssertEqual(draft.forwardedRegularAttachments.map(\.filename), expected)
            XCTAssertEqual(api.getMessageCalledFormats, ["full"])
            XCTAssertEqual(api.getAttachmentCallCount, 0)
        }
    }

    func testSetMessageToForward_threeSmallMissingFiles_useTwoTransferSlots() async throws {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let conversation = ConversationBuilder().visible().recentlyActive().build(in: context)
        let message = MessageBuilder().withId(UUID().uuidString).withAttachments().inConversation(conversation).build(in: context)
        var paths: [String] = []
        defer { paths.forEach { AttachmentPaths.deleteFile(at: $0) } }
        for token in ["first", "second", "third"] {
            _ = AttachmentBuilder().withId(token).withFilename("\(token).txt").withMimeType("text/plain")
                .withByteSize(5_120).queued().forMessage(message).build(in: context)
            paths.append(AttachmentPaths.originalPath(messageId: message.id, attachmentId: token, ext: "txt"))
        }
        try context.save()
        let api = MockGmailAPIClient()
        let transfers = TimedForwardTransfers()
        api.getAttachmentOperation = { _, _ in try await transfers.fetch() }
        let downloader = AttachmentDownloader(
            apiClient: api, coreDataStack: CoreDataStack(persistentContainerForTesting: stack.persistentContainer)
        )
        let dependencies = makeChatDependencies(
            viewContext: context, stack: stack,
            downloadAttachmentForForwarding: { await downloader.downloadAttachmentIfNeeded(for: $0) }
        )
        let viewModel = ChatViewModel(conversation: conversation, chatDependencies: dependencies)
        viewModel.isModalShownOverApp = { false }
        let start = ContinuousClock.now
        viewModel.setMessageToForward(message)
        await viewModel.forwardPreparationTask?.value
        guard case .forwardCompose(let draft) = viewModel.destination else { return XCTFail("Expected draft") }
        let elapsed = start.duration(to: .now)
        let peak = await transfers.peak
        print("Synthetic forward to draft, 3 x 5 KiB, 107 ms per transfer: \(elapsed), peak \(peak)")
        XCTAssertEqual(draft.forwardedRegularAttachments.compactMap(\.localURL).count, 3)
        XCTAssertEqual(peak, 2)
    }

    func testSetMessageToForward_missingFiles_areAllAskedForAtOnce() async throws {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let conversation = ConversationBuilder().visible().recentlyActive().build(in: context)
        let message = MessageBuilder().withId("parallel-forward").withAttachments()
            .inConversation(conversation).build(in: context)
        for id in ["first", "second", "third"] {
            _ = AttachmentBuilder().withId(id).withFilename("\(id).pdf")
                .withMimeType("application/pdf").queued().forMessage(message).build(in: context)
        }
        try context.save()
        let started = expectation(description: "all downloads start while parked")
        started.expectedFulfillmentCount = 3
        let parked = ForwardParkedDownloads()
        let dependencies = makeChatDependencies(
            viewContext: context, stack: stack,
            downloadAttachmentForForwarding: { attachment in
                parked.ids.append(attachment.id ?? "")
                started.fulfill()
                if !parked.released {
                    await withCheckedContinuation { parked.continuations.append($0) }
                }
            }
        )
        let viewModel = ChatViewModel(conversation: conversation, chatDependencies: dependencies)
        viewModel.isModalShownOverApp = { true }
        viewModel.setMessageToForward(message)
        let preparation = try XCTUnwrap(viewModel.forwardPreparationTask)
        await fulfillment(of: [started], timeout: 2)
        XCTAssertEqual(Set(parked.ids), Set(["first", "second", "third"]))
        parked.released = true
        parked.continuations.forEach { $0.resume() }
        await preparation.value
    }

    /// A body the content eviction pass removed is fetched again before the forward's draft
    /// opens, so the forward quotes its HTML and not its plain text.
    ///
    /// Revert-check: the `evictedBodyMessageID` branch of `ChatViewModel.setMessageToForward`
    /// (the draft opens at once and no body is asked for).
    func testSetMessageToForward_evictedBody_isRecoveredBeforeTheDraftOpens() async throws {
        let stack = TestCoreDataStack()
        let context: NSManagedObjectContext = stack.makeMainQueueViewContext()
        let conversation = ConversationBuilder()
            .withDisplayName("Test Chat")
            .visible()
            .recentlyActive()
            .build(in: context)
        let message = MessageBuilder()
            .withId("message-forward-evicted-\(UUID().uuidString)")
            .withSubject("Forward Me")
            .inConversation(conversation)
            .build(in: context)
        message.bodyEvicted = true
        message.bodyStorageURI = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(message.id).html").absoluteString
        try context.save()

        let recovered = ForwardDownloadRequests()
        let chatDependencies = makeChatDependencies(
            viewContext: context,
            stack: stack,
            downloadAttachmentForForwarding: { _ in },
            recoverBodyForForwarding: {
                recovered.ids.append($0)
                return nil
            }
        )
        let viewModel = ChatViewModel(conversation: conversation, chatDependencies: chatDependencies)

        viewModel.isModalShownOverApp = { false } // Whatever the test host shows.
        viewModel.setMessageToForward(message)
        XCTAssertNil(viewModel.destination, "The draft waits for the body")
        let preparation = try XCTUnwrap(viewModel.forwardPreparationTask)
        await preparation.value

        XCTAssertEqual(recovered.ids, [message.id])
        guard case .forwardCompose = viewModel.destination else {
            return XCTFail("Expected forward compose destination")
        }
    }

    /// The draft opens late, so it must not open over what the user opened meanwhile.
    ///
    /// Revert-check: dropping `!self.hasOpenScreenOverChat` from the forward's last guard makes
    /// this fail: the forward replaces the email reader.
    func testSetMessageToForward_doesNotOpenOverWhatTheUserOpenedWhileDownloading() async throws {
        let deps = makeDependencies(authSession: makeTestAuthSession(userEmail: "me@example.com"))
        let context = deps.viewContext
        let conversation = ConversationBuilder()
            .withDisplayName("Test Chat")
            .visible()
            .recentlyActive()
            .build(in: context)
        let message = MessageBuilder()
            .withId("message-forward-superseded")
            .withSubject("Forward Me")
            .withAttachments()
            .inConversation(conversation)
            .build(in: context)
        _ = AttachmentBuilder()
            .withId("attachment-superseded")
            .withFilename("report.pdf")
            .withMimeType("application/pdf")
            .queued()
            .forMessage(message)
            .build(in: context)
        let viewModel = ChatViewModel(
            conversation: conversation,
            chatDependencies: deps.makeChatDependencies(
                downloadAttachmentForForwarding: { _ in }
            )
        )

        viewModel.isModalShownOverApp = { false } // Whatever the test host shows.
        viewModel.setMessageToForward(message)
        let preparation = try XCTUnwrap(viewModel.forwardPreparationTask)
        viewModel.openEmailReader(for: message.objectID, source: .textBubble, initialMode: .original)
        await preparation.value

        guard case .emailReader = viewModel.destination else {
            return XCTFail("The email reader must stay open")
        }
        XCTAssertNil(viewModel.forwardPreparationTask)
    }

    /// The participants list lives on the contact manager, not in `destination`; a forward
    /// that finishes while it is open must not replace it.
    func testSetMessageToForward_doesNotOpenOverParticipantsListOpenedWhileDownloading() async throws {
        let (viewModel, message) = makeViewModelWithQueuedForwardAttachment(messageID: "message-forward-participants")

        viewModel.isModalShownOverApp = { false } // Whatever the test host shows.
        viewModel.setMessageToForward(message)
        let preparation = try XCTUnwrap(viewModel.forwardPreparationTask)
        viewModel.contactManager.showingParticipantsList = true
        await preparation.value

        XCTAssertNil(viewModel.destination)
        XCTAssertTrue(viewModel.contactManager.showingParticipantsList)
        XCTAssertNil(viewModel.forwardPreparationTask)
    }

    /// Leaving the chat (`cancelPrefetch`, from its onDisappear, which a full-screen Quick
    /// Look also fires) does not cancel a forward that is still waiting.
    func testCancelPrefetch_doesNotCancelAForwardStillWaiting() async throws {
        let (viewModel, message) = makeViewModelWithQueuedForwardAttachment(messageID: "message-forward-quicklook")

        viewModel.isModalShownOverApp = { false } // Whatever the test host shows.
        viewModel.setMessageToForward(message)
        let preparation = try XCTUnwrap(viewModel.forwardPreparationTask)
        viewModel.cancelPrefetch()
        await preparation.value

        guard case .forwardCompose = viewModel.destination else {
            return XCTFail("Expected the forward draft, got \(String(describing: viewModel.destination))")
        }
    }

    /// Quick Look is presented from the bubble, outside the view model; a forward that ends
    /// while it is up drops its draft, which could not be shown over it.
    func testSetMessageToForward_doesNotOpenWhileSomethingModalCoversTheApp() async throws {
        let (viewModel, message) = makeViewModelWithQueuedForwardAttachment(messageID: "message-forward-modal")
        var modalShown = false
        viewModel.isModalShownOverApp = { modalShown }

        viewModel.setMessageToForward(message)
        let preparation = try XCTUnwrap(viewModel.forwardPreparationTask)
        modalShown = true
        await preparation.value

        XCTAssertNil(viewModel.destination)
        XCTAssertNil(viewModel.forwardPreparationTask)
    }

    /// Forward on another message while one waits replaces the waiting one.
    func testSetMessageToForward_onAnotherMessageReplacesTheWaitingOne() async throws {
        let (viewModel, first) = makeViewModelWithQueuedForwardAttachment(messageID: "message-forward-first")
        let second = MessageBuilder()
            .withId("message-forward-second")
            .withSubject("Second")
            .inConversation(try XCTUnwrap(first.conversation))
            .build(in: try XCTUnwrap(first.managedObjectContext))

        viewModel.isModalShownOverApp = { false } // Whatever the test host shows.
        viewModel.setMessageToForward(first)
        let firstPreparation = try XCTUnwrap(viewModel.forwardPreparationTask)
        viewModel.setMessageToForward(second)
        await firstPreparation.value

        guard case .forwardCompose(let forwardContext) = viewModel.destination else {
            return XCTFail("Expected the second message's draft, got \(String(describing: viewModel.destination))")
        }
        XCTAssertEqual(forwardContext.initialSubject?.contains("Second"), true)
        XCTAssertNil(viewModel.forwardPreparationTask)
    }

    private func makeViewModelWithQueuedForwardAttachment(messageID: String) -> (ChatViewModel, Message) {
        let deps = makeDependencies(authSession: makeTestAuthSession(userEmail: "me@example.com"))
        let context = deps.viewContext
        let conversation = ConversationBuilder()
            .withDisplayName("Test Chat")
            .visible()
            .recentlyActive()
            .build(in: context)
        let message = MessageBuilder()
            .withId(messageID)
            .withSubject("Forward Me")
            .withAttachments()
            .inConversation(conversation)
            .build(in: context)
        _ = AttachmentBuilder()
            .withId("\(messageID)-attachment")
            .withFilename("report.pdf")
            .withMimeType("application/pdf")
            .queued()
            .forMessage(message)
            .build(in: context)
        let viewModel = ChatViewModel(
            conversation: conversation,
            chatDependencies: deps.makeChatDependencies(
                downloadAttachmentForForwarding: { _ in }
            )
        )
        return (viewModel, message)
    }

    private func makeChatDependencies(
        viewContext: NSManagedObjectContext,
        stack: TestCoreDataStack,
        downloadAttachmentForForwarding: @escaping @MainActor (Attachment) async -> Void,
        recoverBodyForForwarding: (@MainActor (String) async -> GmailAttachmentSource?)? = nil
    ) -> ChatDependencies {
        let base = makeForwardRecoveryDependencies(
            stack, api: MockGmailAPIClient(), userEmail: "me@example.com"
        ).makeChatDependencies(downloadAttachmentForForwarding: downloadAttachmentForForwarding)
        var messaging = base.messaging
        if let recoverBodyForForwarding {
            messaging.recoverBodyForForwarding = recoverBodyForForwarding
        }
        return ChatDependencies(
            session: base.session,
            content: base.content,
            messaging: messaging,
            contacts: base.contacts,
            storage: ChatStorageDependencies(
                viewContext: viewContext,
                makeBackgroundContext: { stack.newBackgroundContext() }
            ),
            fullEmailOpener: base.fullEmailOpener
        )
    }

    /// A message whose attachments all have their files opens the draft in the same turn,
    /// as before, and asks for no download.
    func testSetMessageToForward_attachmentsWithFiles_opensDraftAtOnceWithoutDownloading() {
        let deps = makeDependencies(authSession: makeTestAuthSession(userEmail: "me@example.com"))
        let context = deps.viewContext
        AttachmentPaths.setupDirectories()
        let conversation = ConversationBuilder()
            .withDisplayName("Test Chat")
            .visible()
            .recentlyActive()
            .build(in: context)
        let message = MessageBuilder()
            .withId("message-forward-downloaded")
            .withSubject("Forward Me")
            .withAttachments()
            .inConversation(conversation)
            .build(in: context)
        let attachmentID = "attachment-already-shown"
        let path = AttachmentPaths.originalPath(
            messageId: message.id,
            attachmentId: attachmentID,
            ext: "pdf"
        )
        XCTAssertTrue(AttachmentPaths.saveData(Data("report".utf8), to: path))
        defer { AttachmentPaths.deleteFile(at: path) }
        _ = AttachmentBuilder()
            .withId(attachmentID)
            .withFilename("report.pdf")
            .withMimeType("application/pdf")
            .withLocalURL(path)
            .downloaded()
            .forMessage(message)
            .build(in: context)
        let downloadRequests = ForwardDownloadRequests()
        let viewModel = ChatViewModel(
            conversation: conversation,
            chatDependencies: deps.makeChatDependencies(
                downloadAttachmentForForwarding: { requested in
                    downloadRequests.ids.append(requested.id ?? "")
                }
            )
        )

        viewModel.isModalShownOverApp = { false } // Whatever the test host shows.
        viewModel.setMessageToForward(message)

        XCTAssertNil(viewModel.forwardPreparationTask)
        XCTAssertTrue(downloadRequests.ids.isEmpty)
        guard case .forwardCompose(let forwardContext) = viewModel.destination else {
            return XCTFail("Expected forward compose destination")
        }
        XCTAssertEqual(forwardContext.forwardedRegularAttachments.compactMap(\.localURL), [path])
    }

    func testSendReply_buildsStableReplyRequestAtViewModelEdge() async {
        let authSession = makeTestAuthSession(userEmail: "me@example.com")
        let coordinator = MockChatOutboundMessageCoordinator()
        let tokenManager = MockTokenManager()
        let deps = Dependencies(
            authSession: authSession,
            tokenManager: tokenManager,
            gmailAPIClient: GmailAPIClient(tokenManager: tokenManager),
            outboundMessageCoordinator: coordinator
        )
        let context = deps.viewContext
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
            .withEmail("friend@example.com")
            .withDisplayName("Friend")
            .build(in: context)

        addConversationParticipant(person: me, to: conversation, in: context)
        addConversationParticipant(person: friend, to: conversation, in: context)

        let replyTarget = MessageBuilder()
            .withId("message-1")
            .withThreadId("thread-123")
            .withSubject("Original Subject")
            .withSender(email: "friend@example.com", name: "Friend")
            .withBody("Original body")
            .inConversation(conversation)
            .build(in: context)
        replyTarget.messageId = "<message-1@example.com>"
        replyTarget.references = "<older@example.com>"
        _ = deps.htmlContentHandler.saveHTML(
            "<html><body><p>Original <strong>HTML</strong></p></body></html>",
            for: replyTarget.id
        )

        let viewModel = ChatViewModel(
            conversation: conversation,
            chatDependencies: deps.makeChatDependencies()
        )
        viewModel.replyText = "Reply body"
        viewModel.replyingTo = replyTarget

        let result = await viewModel.sendReply()

        guard case .reply(let request)? = coordinator.lastRequest else {
            return XCTFail("Expected reply request")
        }
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.optimisticMessageID, "optimistic-1")
        XCTAssertEqual(
            result?.optimisticMessageObjectID,
            coordinator.sendResult?.optimisticMessageObjectID
        )
        XCTAssertEqual(request.context.conversationObjectID, conversation.objectID)
        XCTAssertEqual(request.context.replyingToMessageObjectID, replyTarget.objectID)
        XCTAssertEqual(
            request.context.optimisticConversation?.existingConversationReference,
            ConversationReference(objectID: conversation.objectID)
        )
        XCTAssertEqual(request.body, "Reply body")
        XCTAssertEqual(viewModel.replyText, "")
        XCTAssertEqual(viewModel.replyingTo, replyTarget)
    }

    func testSendReply_usesStableReplyTargetIdentifierAfterSelection() async {
        let authSession = makeTestAuthSession(userEmail: "me@example.com")
        let coordinator = MockChatOutboundMessageCoordinator()
        let tokenManager = MockTokenManager()
        let deps = Dependencies(
            authSession: authSession,
            tokenManager: tokenManager,
            gmailAPIClient: GmailAPIClient(tokenManager: tokenManager),
            outboundMessageCoordinator: coordinator
        )
        let context = deps.viewContext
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
            .withEmail("friend@example.com")
            .withDisplayName("Friend")
            .build(in: context)

        addConversationParticipant(person: me, to: conversation, in: context)
        addConversationParticipant(person: friend, to: conversation, in: context)

        let replyTarget = MessageBuilder()
            .withId("message-1")
            .withThreadId("thread-123")
            .withSubject("Original Subject")
            .withSender(email: "friend@example.com", name: "Friend")
            .withBody("Original body")
            .inConversation(conversation)
            .build(in: context)
        replyTarget.messageId = "<message-1@example.com>"
        replyTarget.references = "<older@example.com>"

        let viewModel = ChatViewModel(
            conversation: conversation,
            chatDependencies: deps.makeChatDependencies()
        )
        viewModel.replyingTo = replyTarget
        viewModel.replyText = "Reply body"

        replyTarget.subject = "Mutated Subject"
        replyTarget.messageId = "<mutated@example.com>"
        replyTarget.references = "<mutated-ref@example.com>"
        replyTarget.bodyText = "Mutated body"

        let result = await viewModel.sendReply()

        guard case .reply(let request)? = coordinator.lastRequest else {
            return XCTFail("Expected reply request")
        }
        XCTAssertNotNil(result)
        XCTAssertEqual(request.context.conversationObjectID, conversation.objectID)
        XCTAssertEqual(request.context.replyingToMessageObjectID, replyTarget.objectID)
    }

    func testSendReply_clearingQuoteKeepsOriginalListDestinationWhenNewThreadArrives() async throws {
        let fixture = try makeListReplyFixture()
        let viewModel = fixture.viewModel
        viewModel.initializeReplyingTo(lastMessage: fixture.selected)

        // The quote's X button writes directly to the composer's binding.
        viewModel.composerState.replyingTo = nil
        viewModel.initializeReplyingTo(lastMessage: fixture.newest)
        viewModel.updateReplyingToIfNewSubject(lastMessage: fixture.newest)
        XCTAssertNil(viewModel.replyingTo)
        XCTAssertEqual(viewModel.composerState.replyAnchor, fixture.selected)
        viewModel.replyText = "Reply without a quote"

        let result = await viewModel.sendReply()

        XCTAssertNotNil(result)
        guard case .reply(let request)? = fixture.coordinator.lastRequest else {
            return XCTFail("Expected reply request")
        }
        XCTAssertEqual(request.context.replyingToMessageObjectID, fixture.selected.objectID)
        XCTAssertFalse(request.context.includesQuotedMessage)
        let metadata = try await fixture.dependencies.makeChatDependencies().messaging
            .outboundReplyContextBuilder.buildReplyMetadata(request.context)
        XCTAssertEqual(metadata.recipientEmails, ["selected-replies@example.com"])
        XCTAssertEqual(metadata.subject, "Re: Selected subject")
        XCTAssertEqual(metadata.threadId, "selected-thread")
        XCTAssertEqual(metadata.inReplyTo, "<selected@example.com>")
        XCTAssertEqual(metadata.references, ["<older@example.com>", "<selected@example.com>"])
        XCTAssertNil(metadata.originalMessage)
    }

    func testSendReply_reselectingAfterClearingQuoteChangesAnchorAndRestoresQuote() async throws {
        let fixture = try makeListReplyFixture()
        let viewModel = fixture.viewModel
        viewModel.setReplyingTo(fixture.selected)
        viewModel.composerState.replyingTo = nil
        viewModel.replyText = "Reply to the newer message"

        viewModel.setReplyingTo(fixture.newest)
        let result = await viewModel.sendReply()

        XCTAssertNotNil(result)
        XCTAssertEqual(viewModel.replyingTo, fixture.newest)
        XCTAssertEqual(viewModel.composerState.replyAnchor, fixture.newest)
        guard case .reply(let request)? = fixture.coordinator.lastRequest else {
            return XCTFail("Expected reply request")
        }
        XCTAssertEqual(request.context.replyingToMessageObjectID, fixture.newest.objectID)
        XCTAssertTrue(request.context.includesQuotedMessage)
        let metadata = try await fixture.dependencies.makeChatDependencies().messaging
            .outboundReplyContextBuilder.buildReplyMetadata(request.context)
        XCTAssertEqual(metadata.recipientEmails, ["newest-replies@example.com"])
        XCTAssertEqual(metadata.subject, "Re: New subject")
        XCTAssertEqual(metadata.threadId, "newest-thread")
        XCTAssertEqual(metadata.originalMessage?.body, "New message body")
    }

    func testSendReply_hiddenTargetStillRejectsMoveOrInvalidListIdentity() async throws {
        for movesConversation in [true, false] {
            let fixture = try makeListReplyFixture()
            let viewModel = fixture.viewModel
            viewModel.initializeReplyingTo(lastMessage: fixture.selected)
            viewModel.composerState.replyingTo = nil
            viewModel.replyText = "Keep my original destination"
            if movesConversation {
                fixture.selected.conversation = ConversationBuilder()
                    .build(in: fixture.dependencies.viewContext)
            } else {
                fixture.selected.listId = "different-list.example.com"
            }
            viewModel.initializeReplyingTo(lastMessage: fixture.newest)
            viewModel.updateReplyingToIfNewSubject(lastMessage: fixture.newest)
            _ = await viewModel.sendReply()

            guard case .reply(let request)? = fixture.coordinator.lastRequest else {
                return XCTFail("Expected reply request for send-time validation")
            }
            XCTAssertEqual(request.context.replyingToMessageObjectID, fixture.selected.objectID)
            do {
                _ = try await fixture.dependencies.makeChatDependencies().messaging
                    .outboundReplyContextBuilder.buildReplyMetadata(request.context)
                XCTFail("An invalid hidden target must not fall back to the newest list message")
            } catch GmailSendService.SendError.replyTargetUnavailable {
                // Removing the quote does not waive target validation.
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testSendReply_failureAndRetryKeepHiddenReplyAnchor() async throws {
        let fixture = try makeListReplyFixture()
        let viewModel = fixture.viewModel
        viewModel.initializeReplyingTo(lastMessage: fixture.selected)
        viewModel.composerState.replyingTo = nil
        viewModel.replyText = "Retry without a quote"
        fixture.coordinator.sendError = MockChatSendError.preflightFailed

        let failedResult = await viewModel.sendReply()

        XCTAssertNil(failedResult)
        XCTAssertEqual(viewModel.replyText, "Retry without a quote")
        XCTAssertNil(viewModel.replyingTo)
        XCTAssertEqual(viewModel.composerState.replyAnchor, fixture.selected)
        viewModel.initializeReplyingTo(lastMessage: fixture.newest)
        viewModel.updateReplyingToIfNewSubject(lastMessage: fixture.newest)
        fixture.coordinator.sendError = nil

        let retryResult = await viewModel.sendReply()

        XCTAssertNotNil(retryResult)
        guard case .reply(let request)? = fixture.coordinator.lastRequest else {
            return XCTFail("Expected reply request")
        }
        XCTAssertEqual(request.context.replyingToMessageObjectID, fixture.selected.objectID)
        XCTAssertFalse(request.context.includesQuotedMessage)
        let metadata = try await fixture.dependencies.makeChatDependencies().messaging
            .outboundReplyContextBuilder.buildReplyMetadata(request.context)
        XCTAssertEqual(metadata.recipientEmails, ["selected-replies@example.com"])
        XCTAssertEqual(metadata.threadId, "selected-thread")
        XCTAssertNil(metadata.originalMessage)
    }

    /// One inbound target in a visible chat, with the mock coordinator
    /// injected, for the composer-release tests below.
    private func makeComposerSendFixture(
        serializer: ConversationRollupMutationSerializer = .shared
    ) -> (
        coordinator: MockChatOutboundMessageCoordinator,
        context: NSManagedObjectContext,
        conversation: Conversation,
        replyTarget: Message,
        viewModel: ChatViewModel,
        reopenChat: () -> ChatViewModel,
        composerDirectory: ChatReplyComposerDirectory
    ) {
        let coordinator = MockChatOutboundMessageCoordinator()
        let tokenManager = MockTokenManager()
        let deps = Dependencies(
            authSession: makeTestAuthSession(userEmail: "me@example.com"),
            tokenManager: tokenManager,
            gmailAPIClient: GmailAPIClient(tokenManager: tokenManager),
            outboundMessageCoordinator: coordinator
        )
        let context = deps.viewContext
        let conversation = ConversationBuilder()
            .withDisplayName("Reply Thread")
            .visible()
            .recentlyActive()
            .build(in: context)
        let replyTarget = MessageBuilder()
            .withId("composer-target-\(UUID().uuidString)")
            .withSubject("Captured Subject")
            .hoursAgo(2)
            .inConversation(conversation)
            .build(in: context)
        // Per fixture, so no other test's view model can own this chat.
        let composerDirectory = ChatReplyComposerDirectory()
        let viewModel = ChatViewModel(
            conversation: conversation,
            chatDependencies: deps.makeChatDependencies(),
            conversationMutationSerializer: serializer,
            composerDirectory: composerDirectory
        )
        viewModel.replyingTo = replyTarget
        // A second screen for the same chat, as `ChatView` creates when the
        // user opens it again.
        let reopenChat = {
            ChatViewModel(
                conversation: conversation,
                chatDependencies: deps.makeChatDependencies(),
                conversationMutationSerializer: serializer,
                composerDirectory: composerDirectory
            )
        }
        return (coordinator, context, conversation, replyTarget, viewModel, reopenChat, composerDirectory)
    }

    func testPastedImage_fromWithdrawnComposer_isRefusedAfterReopening() throws {
        let fixture = makeComposerSendFixture()
        let original = fixture.viewModel
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try PastedImageFile.write(Data([1]), fileExtension: "png", in: directory)
        original.composerDidDisappear()
        XCTAssertFalse(original.composerState.receivePastedImageFiles([file]))
        let reopened = fixture.reopenChat()
        XCTAssertFalse(original.composerState.receivePastedImageFiles([file]))
        XCTAssertNil(original.composerState.pendingFileDrop)
        XCTAssertNil(reopened.composerState.pendingFileDrop)
        PastedImageFile.remove([file])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
    }

    func testPreparedPastedImage_deletedConversation_isRefusedAndRemoved() async throws {
        let fixture = makeComposerSendFixture()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try PastedImageFile.write(Data([1]), fileExtension: "png", in: directory)
        fixture.context.delete(fixture.conversation)
        let registry = AttachmentAccountWorkRegistry()
        var accepted = true
        let operation = try XCTUnwrap(registry.startOperation { generation in
            accepted = await fixture.viewModel.importPreparedPastedImages([file], generation: generation)
        })
        await operation.value
        XCTAssertFalse(accepted)
        XCTAssertEqual(registry.activeOperationCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
        XCTAssertTrue(fixture.viewModel.composerState.attachments.isEmpty)
    }

    func testPastedImage_presentedComposer_acceptsTemporaryFile() throws {
        let fixture = makeComposerSendFixture()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try PastedImageFile.write(Data([1]), fileExtension: "png", in: directory)
        XCTAssertTrue(fixture.viewModel.composerState.receivePastedImageFiles([file]))
        XCTAssertEqual(fixture.viewModel.composerState.pendingFileDrop?.temporaryFiles, [file])
        PastedImageFile.remove([file])
    }

    /// The chats a composer uses, which the content eviction pass leaves alone
    /// (`ContentEvictionExclusions.OnScreen.current`): one with a composer on screen (the open
    /// chat, on the Mac the one in the chat column), one whose composer left the screen and still
    /// owns its draft, and one with a reply send that has no durable owner yet, until it ends.
    ///
    /// Revert-check: `ChatReplyComposerDirectory.conversationsInUse` answering an empty set, or
    /// `ContentEvictionExclusions.OnScreen.current` leaving out its directory (the pass then
    /// removes the open chat's bodies and originals).
    ///
    /// HONEST SCOPE: a composer that is released stops holding its chat because the directory
    /// holds it weakly; that is not exercised, since nothing here proves a view model is freed.
    /// The app's `.shared` sources are `current`'s default arguments, not run here.
    func testConversationsInUse_composerOnScreenOwnerOffScreenOrUnpersistedSend_holdTheirChats() throws {
        let fixture = makeComposerSendFixture()
        let directory = fixture.composerDirectory
        let context = fixture.context
        let onScreenChat = ConversationBuilder().build(in: context).objectID
        let offScreenChat = ConversationBuilder().build(in: context).objectID
        let sendingChat = ConversationBuilder().build(in: context).objectID
        let idleChat = ConversationBuilder().build(in: context).objectID
        // The fixture's own chat, whose composer it presents.
        let alreadyInUse = directory.conversationsInUse()

        _ = directory.present(fixture.viewModel, for: onScreenChat)
        let offScreen = fixture.reopenChat()
        directory.withdraw(generation: directory.present(offScreen, for: offScreenChat), for: offScreenChat)
        let send = directory.beginUnpersistedSend(for: sendingChat)

        XCTAssertEqual(directory.conversationsInUse(), alreadyInUse.union([onScreenChat, offScreenChat, sendingChat]))
        XCTAssertFalse(directory.conversationsInUse().contains(idleChat))
        let onScreen = ContentEvictionExclusions.OnScreen.current(
            composers: directory,
            downloader: AttachmentDownloader(apiClient: MockGmailAPIClient()),
            quickLookPaths: { ["Previews/shown.jpg"] }
        )
        XCTAssertEqual(onScreen.conversationObjectIDs, alreadyInUse.union([onScreenChat, offScreenChat, sendingChat]))
        XCTAssertEqual(onScreen.downloadingMessageIDs, [])
        XCTAssertEqual(onScreen.quickLookPaths, ["Previews/shown.jpg"])

        send.end()
        XCTAssertEqual(directory.conversationsInUse(), alreadyInUse.union([onScreenChat, offScreenChat]))
        withExtendedLifetime(offScreen) {}
    }

    private func makeDraftAttachment(in context: NSManagedObjectContext) -> Attachment {
        let attachmentID = "local_composer-\(UUID().uuidString)"
        return AttachmentBuilder()
            .withId(attachmentID)
            .withFilename("draft.txt")
            .withLocalURL(AttachmentPaths.originalPath(idOrUUID: attachmentID, ext: "txt"))
            .build(in: context)
    }

    func testSendReply_tap_clearsComposerAndFreezesTargetUntilOptimisticPersistence() async {
        let fixture = makeComposerSendFixture()
        let viewModel = fixture.viewModel
        let coordinator = fixture.coordinator
        let laterTarget = MessageBuilder()
            .withId("later-target-\(UUID().uuidString)")
            .withSubject("Later Subject")
            .hoursAgo(1)
            .inConversation(fixture.conversation)
            .build(in: fixture.context)
        let attachment = makeDraftAttachment(in: fixture.context)
        coordinator.suspendsBeforePersistence = true
        coordinator.suspendsSend = true
        viewModel.replyText = "Captured reply"
        viewModel.composerState.attachments = [attachment]
        defer {
            coordinator.resumePersistence()
            coordinator.resumeSend()
        }
        var persistedOptimisticResult: OutboundMessageResult?

        let sendTask = Task {
            await viewModel.sendReply { result in
                persistedOptimisticResult = result
            }
        }
        await waitUntil { coordinator.suspendedBeforePersistenceCount == 1 }

        // The field empties in the tap's main-actor turn, before the
        // optimistic message exists.
        // Revert-check: moving `sendReply`'s tap-time `replyText = ""` and
        // `composerState.attachments = []` after the `send` await leaves
        // "Captured reply" and the attachment here.
        XCTAssertEqual(viewModel.replyText, "")
        XCTAssertEqual(viewModel.composerState.attachments, [])
        XCTAssertTrue(viewModel.composerState.isSending)
        guard case .reply(let request)? = coordinator.lastRequest else {
            return XCTFail("Expected reply request")
        }
        XCTAssertEqual(request.body, "Captured reply")
        XCTAssertEqual(request.attachments.count, 1)
        XCTAssertEqual(request.preTransmissionFailureDisposition, .retainAsNotSent)

        // Until persistence the send still owns the target and the composer.
        viewModel.setReplyingTo(laterTarget)
        viewModel.updateReplyingToIfNewSubject(lastMessage: laterTarget)
        XCTAssertEqual(viewModel.replyingTo, fixture.replyTarget)
        viewModel.replyText = "Typed during preflight"
        let duplicateResult = await viewModel.sendReply()
        XCTAssertNil(duplicateResult)
        XCTAssertEqual(coordinator.requests.count, 1)
        XCTAssertEqual(viewModel.replyText, "Typed during preflight")

        coordinator.resumePersistence()
        await waitUntil { persistedOptimisticResult != nil }

        XCTAssertFalse(viewModel.composerState.isSending)
        XCTAssertEqual(viewModel.replyText, "Typed during preflight")
        coordinator.resumeSend()
        let result = await sendTask.value
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.optimisticMessageID, persistedOptimisticResult?.optimisticMessageID)
        XCTAssertEqual(viewModel.replyText, "Typed during preflight")
    }

    func testSendReply_afterOptimisticPersistence_releasesComposerForSecondSend() async {
        let fixture = makeComposerSendFixture()
        let viewModel = fixture.viewModel
        let coordinator = fixture.coordinator
        let laterTarget = MessageBuilder()
            .withId("later-target-\(UUID().uuidString)")
            .withSubject("Later Subject")
            .hoursAgo(1)
            .inConversation(fixture.conversation)
            .build(in: fixture.context)
        coordinator.suspendsSend = true
        viewModel.replyText = "First reply"
        defer { coordinator.resumeSend() }
        var firstPersisted: OutboundMessageResult?

        let firstTask = Task {
            await viewModel.sendReply { result in
                firstPersisted = result
            }
        }
        await waitUntil { firstPersisted != nil }

        // Gmail has not admitted the first reply yet, but the composer is free.
        // Revert-check: deleting `composerState.finishSending()` from
        // `sendReply`'s `onOptimisticMessagePersisted` closure keeps
        // `isSending` true until admission, and the second send returns nil.
        XCTAssertFalse(viewModel.composerState.isSending)
        XCTAssertEqual(viewModel.replyText, "")
        // Released, the automatic target catches up with the newer subject the
        // frozen send refused; no further collection change would deliver it.
        // Revert-check: removing `reevaluateReplyTargetAfterSend()` from that
        // closure leaves the captured target.
        XCTAssertEqual(viewModel.replyingTo, laterTarget)

        viewModel.replyText = "Second reply"
        var secondPersisted: OutboundMessageResult?
        let secondTask = Task {
            await viewModel.sendReply { result in
                secondPersisted = result
            }
        }
        await waitUntil { secondPersisted != nil }

        XCTAssertEqual(coordinator.requests.count, 2)
        guard case .reply(let secondRequest)? = coordinator.lastRequest else {
            return XCTFail("Expected reply request")
        }
        XCTAssertEqual(secondRequest.body, "Second reply")
        XCTAssertEqual(secondRequest.context.replyingToMessageObjectID, laterTarget.objectID)
        XCTAssertEqual(viewModel.replyText, "")

        coordinator.resumeSend()
        let firstResult = await firstTask.value
        let secondResult = await secondTask.value
        XCTAssertNotNil(firstResult)
        XCTAssertNotNil(secondResult)
        XCTAssertFalse(viewModel.composerState.isSending)
        XCTAssertEqual(viewModel.replyText, "")
        XCTAssertNil(viewModel.sendErrorAlert)
    }

    func testSendReply_failureBeforeOptimisticPersistence_restoresSnapshotAndAlerts() async {
        let fixture = makeComposerSendFixture()
        let viewModel = fixture.viewModel
        let attachment = makeDraftAttachment(in: fixture.context)
        fixture.coordinator.sendErrorBeforePersistence = MockChatSendError.preflightFailed
        // The raw field text, whitespace included, comes back unchanged.
        viewModel.replyText = "  Retryable reply\n"
        viewModel.composerState.attachments = [attachment]

        let result = await viewModel.sendReply()

        XCTAssertNil(result)
        // Revert-check: deleting the `restoreUnsentReply` call from
        // `sendReply`'s `catch` leaves the composer empty.
        XCTAssertEqual(viewModel.replyText, "  Retryable reply\n")
        XCTAssertEqual(viewModel.composerState.attachments, [attachment])
        XCTAssertEqual(viewModel.replyingTo, fixture.replyTarget)
        XCTAssertFalse(viewModel.composerState.isSending)
        XCTAssertNotNil(viewModel.sendErrorAlert)
    }

    func testSendReply_cancellationBeforeOptimisticPersistence_alertsGenericMessageNotRawError() async {
        let fixture = makeComposerSendFixture()
        let viewModel = fixture.viewModel
        // Account teardown cancels a send before admission.
        fixture.coordinator.sendErrorBeforePersistence = CancellationError()
        viewModel.replyText = "Cancelled reply"

        let result = await viewModel.sendReply()

        XCTAssertNil(result)
        XCTAssertEqual(viewModel.replyText, "Cancelled reply")
        // Revert-check: passing `error.localizedDescription` from
        // `sendReply`'s `catch` instead of
        // `ChatReplyRestorePolicy.unsentReplyAlertMessage(for:)` alerts
        // CancellationError's raw "(Swift.CancellationError error 1.)" text.
        XCTAssertEqual(
            viewModel.sendErrorAlert?.message,
            ChatReplyRestorePolicy.genericUnsentReplyMessage
        )
    }

    func testEditAndResendKeepsLargeConversationRowsBounded() async throws {
        try await assertRecoveryKeepsRowsBounded(action: "edit")
    }

    func testRollbackKeepsLargeConversationRowsBounded() async throws {
        try await assertRecoveryKeepsRowsBounded(action: "rollbackOlder")
        try await assertRecoveryKeepsRowsBounded(action: "rollbackNewer")
    }

    private func assertRecoveryKeepsRowsBounded(action: String) async throws {
        let window = 20
        let count = 250
        let stack = TestCoreDataStack(storeKind: .sqlite)
        let seed = stack.makeMainQueueViewContext()
        let archive = Date(timeIntervalSince1970: 1_500_000)
        let base = Date(timeIntervalSince1970: 1_000_000)
        let list = "studio.example.invalid"
        let thread = "studio-thread"
        let me = "me@example.com"
        let friend = "list@example.invalid"
        let chat = ConversationBuilder().asList().withListId(list).withDisplayName("Studio bulletin")
            .withLastMessageDate(base.addingTimeInterval(Double(count-1))).withSnippet("Stored \(count - 1)").hasInboxMessages(false)
            .archivedOn(archive).setHidden().build(in: seed)
        let elsewhere = ConversationBuilder().withDisplayName("Elsewhere").build(in: seed)
        let plain = String(repeating: "Notes from a studio workshop about paper and ink. ", count: 67)
        let substantial = (1...9).map { "Local workshop update \($0) uses samples of paper, ink and paint in the afternoon." }.joined(separator:"\n\n")
        for i in 0..<count {
            let row = MessageBuilder().withId("s-\(i)").withThreadId(thread).withListId(list)
                .withSender(email: i % 3 == 0 ? me : friend).withSubject("Workshop notes")
                .withDate(base.addingTimeInterval(Double(i))).withBody(plain).withSnippet("Raw \(i)").inConversation(chat).build(in: seed)
            row.cleanedSnippet = "Stored \(i)"
            row.chatPreviewText = substantial
            row.isFromMe = i % 3 == 0
            row.hasSentLabel = row.isFromMe
        }
        try seed.save()
        let chatID = chat.objectID, otherID = elsewhere.objectID
        let api = MockGmailAPIClient()
        let auth = makeTestAuthSession(userEmail: me)
        let seedService = GmailSendService(viewContext: seed, apiClient: api, authSession: auth, optimisticWriteRoute: { _ in .viewContext })
        let metadata = OutboundMessageRequest.ReplyMetadata(recipientEmails: [friend], fromEmail: me, fromName: nil,
            subject: "Re: Workshop", threadId: thread, inReplyTo: "<studio@example.invalid>", references: [], originalMessage: nil)
        let handle = try await seedService.createOptimisticMessage(to: [friend], body: "Recover the local studio reply",
            subject: metadata.subject, threadId: thread,
            optimisticConversation: .existingConversation(.init(objectID: chatID)), replyMetadata: metadata)
        if action == "edit" {
            seedService.retainDefinitelyUnsentOptimisticMessage(byID: handle.optimisticMessageID, fallbackAttachmentReferences: [])
        }
        let optimistic = try XCTUnwrap(seedService.fetchMessageSync(byID: handle.optimisticMessageID))
        let stamp = optimistic.internalDate
        let context = stack.makeMainQueueViewContext()
        context.retainsRegisteredObjects = true
        let target = try XCTUnwrap(try context.existingObject(with: chatID) as? Conversation)
        let other = try XCTUnwrap(try context.existingObject(with: otherID) as? Conversation)
        let service = GmailSendService(viewContext: context, apiClient: api, authSession: auth)
        let vm: ChatViewModel? = action == "edit" ? ChatViewModel(conversation: target,
            chatDependencies: makeChatDependencies(viewContext: context, stack: stack, downloadAttachmentForForwarding: { _ in })) : nil
        let page = Message.fetchRequest()
        page.predicate = NSPredicate(format: "conversation == %@ AND id != %@", target, handle.optimisticMessageID)
        page.sortDescriptors = [NSSortDescriptor(key: "internalDate", ascending: false)]
        page.fetchLimit = window
        let rows = try context.fetch(page)
        XCTAssertEqual(rows.count, window)
        _ = rows.reduce(0) { $0 + ($1.cleanedSnippet?.count ?? 0) }
        let movedID = rows[0].objectID, deletedID = rows[1].objectID
        // Expose the non-inbox archive restoration decision. This archived-list
        // fixture's existing-conversation optimistic creation can keep its old
        // archive. Model a visible preflight before the incoming label overlay.
        if action != "edit" { target.archivedAt = nil; target.hidden = false }
        rows[0].conversation = other
        context.delete(rows[1])
        let newer = action != "rollbackOlder"
        let arrivalDate = stamp.addingTimeInterval(newer ? 15 : -15)
        let arrival = MessageBuilder().withId("arrival").withThreadId(thread).withListId(list).withDate(arrivalDate)
            .withSubject("Arrival").withSender(email: friend).withBody("Local pending arrival")
            .withSnippet("Incoming fallback").inConversation(target).build(in: context)
        arrival.internalDate = arrivalDate
        arrival.cleanedSnippet = "Pending arrival"
        arrival.chatPreviewText = substantial
        let inbox = action == "edit"
        arrival.hasInboxLabel = inbox
        arrival.isUnread = inbox
        arrival.isFromMe = action == "rollbackNewer"
        arrival.hasSentLabel = arrival.isFromMe
        XCTAssertFalse(context.insertedObjects.isEmpty)
        XCTAssertFalse(context.updatedObjects.isEmpty)
        XCTAssertFalse(context.deletedObjects.isEmpty)
        let result: Bool
        if let vm {
            result = vm.editFailedReply(messageObjectID: handle.optimisticMessageObjectID)
        } else {
            result = service.rollbackOptimisticMessageBeforeTransmission(byID: handle.optimisticMessageID, fallbackAttachmentReferences: []) == .rolledBack
        }
        let realized = context.registeredObjects.compactMap { $0 as? Message }
            .filter { !$0.isFault && !$0.isDeleted }.count
        XCTAssertLessThan(realized, 100, "Recovery must not realize the entire conversation")
        XCTAssertTrue(Thread.isMainThread)
        XCTAssertTrue(result)
        if let vm { XCTAssertEqual(vm.replyText, "Recover the local studio reply") }
        // Verify the saved database from a fresh context.
        let verify = stack.makeMainQueueViewContext()
        let saved = try XCTUnwrap(try verify.existingObject(with: chatID) as? Conversation)
        let draft = try XCTUnwrap(try ChatReplyDraftStore(context: verify).load(conversationID: saved.id))
        XCTAssertEqual(draft.0.text, "Recover the local studio reply")
        XCTAssertEqual(draft.0.recoveredEnvelope?.threadId, thread)
        XCTAssertEqual(saved.snippet, arrival.cleanedSnippet)
        XCTAssertEqual(saved.lastMessageDate, arrivalDate)
        XCTAssertEqual(saved.hasInbox, inbox)
        XCTAssertEqual(saved.inboxUnreadCount, inbox ? 1 : 0)
        XCTAssertEqual(saved.hidden, !newer)
        XCTAssertEqual(saved.archivedAt, newer ? nil : archive)
        if action != "edit" { XCTAssertEqual(saved.displayName, "Studio bulletin") }
        let tally = Message.fetchRequest(); tally.predicate = NSPredicate(format: "conversation == %@", saved)
        XCTAssertEqual(try verify.count(for: tally), count - 1)
        let mutation = OutboundSendMutationRecord.fetchRequest();mutation.predicate = NSPredicate(format:"id == %@",handle.optimisticMessageID)
        XCTAssertEqual(try verify.count(for: mutation),0)
        let gone = Message.fetchRequest();gone.predicate=NSPredicate(format:"id == %@",handle.optimisticMessageID)
        XCTAssertEqual(try verify.count(for: gone),0)
        XCTAssertEqual((try verify.existingObject(with: movedID) as? Message)?.conversation?.objectID, otherID)
        XCTAssertThrowsError(try verify.existingObject(with: deletedID))
        XCTAssertEqual(api.sendMessageCallCount,0)
        context.reset()
        verify.reset()
        seed.reset()
        stack.retire(context)
        stack.retire(verify)
        stack.retire(seed)
    }


    func testSendReply_rollbackAfterTypingDuringSend_mergesUnsentTextAndKeepsNewTarget() async {
        let fixture = makeComposerSendFixture()
        let viewModel = fixture.viewModel
        let coordinator = fixture.coordinator
        let otherTarget = MessageBuilder()
            .withId("other-target-\(UUID().uuidString)")
            .withSubject("Other Subject")
            .hoursAgo(3)
            .inConversation(fixture.conversation)
            .build(in: fixture.context)
        let unsentAttachment = makeDraftAttachment(in: fixture.context)
        let newAttachment = makeDraftAttachment(in: fixture.context)
        coordinator.suspendsSend = true
        // Thrown after persistence: the production coordinator throws there
        // only after rolling the optimistic message back.
        coordinator.sendError = MockChatSendError.preflightFailed
        viewModel.replyText = "Unsent reply"
        viewModel.composerState.attachments = [unsentAttachment]
        defer { coordinator.resumeSend() }
        var persistedOptimisticResult: OutboundMessageResult?

        let sendTask = Task {
            await viewModel.sendReply { result in
                persistedOptimisticResult = result
            }
        }
        await waitUntil { persistedOptimisticResult != nil }
        XCTAssertEqual(viewModel.replyText, "")
        viewModel.replyText = "Next reply"
        viewModel.composerState.attachments = [newAttachment]
        viewModel.setReplyingTo(otherTarget)

        coordinator.resumeSend()
        let result = await sendTask.value

        XCTAssertNil(result)
        // Revert-check: making `ChatReplyRestorePolicy.restoredText` return
        // `unsentText` drops "Next reply".
        XCTAssertEqual(viewModel.replyText, "Unsent reply\nNext reply")
        XCTAssertEqual(viewModel.composerState.attachments, [unsentAttachment, newAttachment])
        // Revert-check: forcing `targetIsUntouched` to true in
        // `ChatViewModel.restoreUnsentReply` puts the unsent reply's target
        // back over the one picked for the next reply.
        XCTAssertEqual(viewModel.replyingTo, otherTarget)
        XCTAssertNotNil(viewModel.sendErrorAlert)
    }

    func testSendReply_rollbackAfterAutomaticTargetMoveDuringPreflight_restoresOriginalDestination() async {
        let fixture = makeComposerSendFixture()
        let viewModel = fixture.viewModel
        let coordinator = fixture.coordinator
        coordinator.suspendsSend = true
        // Thrown after persistence: the production coordinator throws there
        // only after rolling the optimistic message back (a pre-barrier
        // cancellation, background expiry).
        coordinator.sendError = MockChatSendError.preflightFailed
        viewModel.replyText = "Reply to the first post"
        defer { coordinator.resumeSend() }
        var persistedOptimisticResult: OutboundMessageResult?

        let sendTask = Task {
            await viewModel.sendReply { result in
                persistedOptimisticResult = result
            }
        }
        await waitUntil { persistedOptimisticResult != nil }
        XCTAssertEqual(viewModel.replyingTo, fixture.replyTarget)

        // Released at persistence, the idle composer follows a newer message
        // that syncs in while the reply is still in preflight.
        let newerMessage = MessageBuilder()
            .withId("newer-subject-\(UUID().uuidString)")
            .withSubject("Different Subject")
            .hoursAgo(1)
            .inConversation(fixture.conversation)
            .build(in: fixture.context)
        viewModel.updateReplyingToIfNewSubject(lastMessage: newerMessage)
        XCTAssertEqual(viewModel.replyingTo, newerMessage)

        coordinator.resumeSend()
        let result = await sendTask.value

        XCTAssertNil(result)
        XCTAssertEqual(viewModel.replyText, "Reply to the first post")
        // The user changed nothing, so the text keeps the destination it was
        // written for, not the one sync moved the idle composer to.
        // Revert-check: dropping the `lastAutomaticReplyTarget` clause from
        // `targetIsUntouched` in `ChatViewModel.restoreUnsentReply` reads the
        // automatic move as a user change and leaves `newerMessage`.
        XCTAssertEqual(viewModel.replyingTo, fixture.replyTarget)
        XCTAssertEqual(viewModel.composerState.replyAnchor, fixture.replyTarget)
        XCTAssertNotNil(viewModel.sendErrorAlert)
    }

    func testSendReply_failureAfterChatWasLeftAndReopened_handsReplyToTheOpenComposer() async throws {
        let fixture = makeComposerSendFixture()
        let viewModel = fixture.viewModel
        let coordinator = fixture.coordinator
        let draftStore = ChatReplyDraftStore(context: fixture.context)
        let attachment = makeDraftAttachment(in: fixture.context)
        coordinator.suspendsBeforePersistence = true
        coordinator.sendErrorBeforePersistence = MockChatSendError.preflightFailed
        viewModel.replyText = "Unsent while away"
        viewModel.composerState.attachments = [attachment]
        defer { coordinator.resumePersistence() }

        let sendTask = Task { await viewModel.sendReply() }
        await waitUntil { coordinator.suspendedBeforePersistenceCount == 1 }

        // The user swipes back while the send waits (say, on the cleanup
        // gate a sync holds) and opens the chat again at once.
        viewModel.composerDidDisappear()
        let reopened = fixture.reopenChat()
        reopened.initializeReplyingTo(lastMessage: fixture.replyTarget)
        XCTAssertEqual(reopened.replyText, "")

        coordinator.resumePersistence()
        let result = await sendTask.value

        XCTAssertNil(result)
        // Revert-check: restoring unconditionally in
        // `ChatViewModel.returnUnsentReply` (dropping its
        // `isComposerPresented` guard) puts the reply back in the off-screen
        // composer: nothing here, and no alert anyone can see.
        XCTAssertEqual(reopened.replyText, "Unsent while away")
        XCTAssertEqual(reopened.composerState.attachments, [attachment])
        XCTAssertEqual(reopened.replyingTo, fixture.replyTarget)
        XCTAssertNotNil(reopened.sendErrorAlert)
        XCTAssertEqual(viewModel.replyText, "")
        XCTAssertNil(viewModel.sendErrorAlert)

        await reopened.saveReplyDraft()
        // The off-screen model's late save reads its empty composer.
        // Revert-check: deleting the `composerDirectory.ownsDraft` guard from
        // `saveReplyDraftWithoutCleanupInterleaving` removes the open chat's
        // draft here.
        await viewModel.saveReplyDraft()
        let (draft, draftAttachments) = try XCTUnwrap(
            draftStore.load(conversationID: fixture.conversation.id)
        )
        XCTAssertEqual(draft.text, "Unsent while away")
        XCTAssertEqual(draftAttachments, [attachment])
    }

    func testSendReply_failureAfterChatWasLeftWithNoComposerOpen_mergesIntoStoredDraft() async throws {
        let fixture = makeComposerSendFixture()
        let viewModel = fixture.viewModel
        let coordinator = fixture.coordinator
        let draftStore = ChatReplyDraftStore(context: fixture.context)
        coordinator.suspendsBeforePersistence = true
        coordinator.sendErrorBeforePersistence = MockChatSendError.preflightFailed
        viewModel.replyText = "Unsent while away"
        defer { coordinator.resumePersistence() }

        let sendTask = Task { await viewModel.sendReply() }
        await waitUntil { coordinator.suspendedBeforePersistenceCount == 1 }

        // Left, reopened, a new draft typed and saved, left again: no
        // composer is on screen when the first send fails.
        viewModel.composerDidDisappear()
        let reopened = fixture.reopenChat()
        reopened.replyText = "Newer draft"
        await reopened.saveReplyDraft()
        reopened.composerDidDisappear()

        coordinator.resumePersistence()
        _ = await sendTask.value
        let expectedText = "Unsent while away\nNewer draft"
        await waitUntil {
            (try? draftStore.load(conversationID: fixture.conversation.id))?.0.text == expectedText
        }

        // Revert-check: writing with `ChatReplyDraftStore.save` instead of
        // `saveMergingUnsentReply` in
        // `mergeUnsentRepliesIntoDraftWithoutCleanupInterleaving` replaces
        // "Newer draft".
        XCTAssertEqual(try draftStore.load(conversationID: fixture.conversation.id)?.0.text, expectedText)
        XCTAssertEqual(viewModel.replyText, "")

        // Neither superseded composer may write the slot again.
        await viewModel.saveReplyDraft()
        XCTAssertEqual(try draftStore.load(conversationID: fixture.conversation.id)?.0.text, expectedText)
    }

    func testSendReply_chatReopenedBeforeOptimisticPersistence_doesNotRestoreTheSentReplyAsDraft() async throws {
        let fixture = makeComposerSendFixture()
        let viewModel = fixture.viewModel
        let coordinator = fixture.coordinator
        let draftStore = ChatReplyDraftStore(context: fixture.context)
        let attachment = makeDraftAttachment(in: fixture.context)
        coordinator.suspendsBeforePersistence = true
        coordinator.persistsOptimisticMessage = {
            // What the production optimistic transaction does to the slot.
            try? draftStore.remove(conversationID: fixture.conversation.id)
        }
        // The debounced autosave stored the reply before the tap.
        viewModel.replyText = "Sent while away"
        viewModel.composerState.attachments = [attachment]
        await viewModel.saveReplyDraft()
        XCTAssertEqual(try draftStore.load(conversationID: fixture.conversation.id)?.0.text, "Sent while away")
        defer { coordinator.resumePersistence() }
        var persistedOptimisticResult: OutboundMessageResult?

        let sendTask = Task {
            await viewModel.sendReply { result in
                persistedOptimisticResult = result
            }
        }
        await waitUntil { coordinator.suspendedBeforePersistenceCount == 1 }

        // Swiped back and opened again while the send waits on the gate.
        viewModel.composerDidDisappear()
        let reopened = fixture.reopenChat()

        // Revert-check: deleting the `hasUnpersistedSend` guard from
        // `ChatViewModel.restoreReplyDraft` loads "Sent while away" and its
        // attachment into the reopened composer, ready to be sent again.
        XCTAssertEqual(reopened.replyText, "")
        XCTAssertEqual(reopened.composerState.attachments, [])

        coordinator.resumePersistence()
        await waitUntil { persistedOptimisticResult != nil }
        let result = await sendTask.value

        XCTAssertNotNil(result)
        XCTAssertEqual(reopened.replyText, "")
        XCTAssertEqual(reopened.composerState.attachments, [])
        await reopened.saveReplyDraft()
        XCTAssertNil(try draftStore.load(conversationID: fixture.conversation.id))
        XCTAssertNil(reopened.sendErrorAlert)
    }

    func testSendReply_failureAfterChatWasReopenedOverSavedDraft_handsReplyOverOnce() async throws {
        let fixture = makeComposerSendFixture()
        let viewModel = fixture.viewModel
        let coordinator = fixture.coordinator
        let draftStore = ChatReplyDraftStore(context: fixture.context)
        let attachment = makeDraftAttachment(in: fixture.context)
        coordinator.suspendsBeforePersistence = true
        coordinator.sendErrorBeforePersistence = MockChatSendError.preflightFailed
        viewModel.replyText = "Unsent while away"
        viewModel.composerState.attachments = [attachment]
        await viewModel.saveReplyDraft()
        defer { coordinator.resumePersistence() }

        let sendTask = Task { await viewModel.sendReply() }
        await waitUntil { coordinator.suspendedBeforePersistenceCount == 1 }

        viewModel.composerDidDisappear()
        let reopened = fixture.reopenChat()
        reopened.initializeReplyingTo(lastMessage: fixture.replyTarget)

        coordinator.resumePersistence()
        let result = await sendTask.value

        XCTAssertNil(result)
        // Revert-check: deleting the `hasUnpersistedSend` guard from
        // `ChatViewModel.restoreReplyDraft` loads the stored copy at reopen,
        // and the hand-off appends the same reply: "Unsent while away\nUnsent
        // while away".
        XCTAssertEqual(reopened.replyText, "Unsent while away")
        XCTAssertEqual(reopened.composerState.attachments, [attachment])
        XCTAssertNotNil(reopened.sendErrorAlert)

        await reopened.saveReplyDraft()
        XCTAssertEqual(try draftStore.load(conversationID: fixture.conversation.id)?.0.text, "Unsent while away")
    }

    func testSendReply_textTypedAfterTapThenLeft_isSavedOncePersisted() async throws {
        let fixture = makeComposerSendFixture()
        let viewModel = fixture.viewModel
        let coordinator = fixture.coordinator
        let draftStore = ChatReplyDraftStore(context: fixture.context)
        coordinator.suspendsBeforePersistence = true
        viewModel.replyText = "Sent reply"
        defer { coordinator.resumePersistence() }

        let sendTask = Task { await viewModel.sendReply() }
        await waitUntil { coordinator.suspendedBeforePersistenceCount == 1 }

        // The field stays editable while the send waits on the gate. The
        // user starts the next reply and swipes back; the disappearance's
        // save runs while `isSending` still blocks it.
        viewModel.replyText = "Typed after the tap"
        viewModel.composerDidDisappear()
        await viewModel.waitForScheduledReplyDraftSave()
        XCTAssertNil(try draftStore.load(conversationID: fixture.conversation.id))

        coordinator.resumePersistence()
        _ = await sendTask.value

        // Revert-check: deleting `saveComposerLeftWhileSending()` from
        // `sendReply`'s `onOptimisticMessagePersisted` closure leaves the
        // text only in the off-screen view model, and it is never stored.
        await waitUntil {
            (try? draftStore.load(conversationID: fixture.conversation.id))?.0.text == "Typed after the tap"
        }
    }

    func testSendReply_textTypedAfterTapThenLeftAndReopened_goesToTheOpenComposer() async throws {
        let fixture = makeComposerSendFixture()
        let viewModel = fixture.viewModel
        let coordinator = fixture.coordinator
        coordinator.suspendsBeforePersistence = true
        viewModel.replyText = "Sent reply"
        defer { coordinator.resumePersistence() }
        var persistedOptimisticResult: OutboundMessageResult?

        let sendTask = Task {
            await viewModel.sendReply { result in
                persistedOptimisticResult = result
            }
        }
        await waitUntil { coordinator.suspendedBeforePersistenceCount == 1 }

        viewModel.replyText = "Typed after the tap"
        viewModel.composerDidDisappear()
        await viewModel.waitForScheduledReplyDraftSave()
        let reopened = fixture.reopenChat()

        coordinator.resumePersistence()
        await waitUntil { persistedOptimisticResult != nil }
        _ = await sendTask.value

        // Revert-check: deleting the hand-off branch of
        // `ChatViewModel.saveComposerLeftWhileSending` leaves the text in the
        // superseded view model, whose saves no longer reach the draft.
        XCTAssertEqual(reopened.replyText, "Typed after the tap")
        // Nothing failed, so nothing is announced.
        XCTAssertNil(reopened.sendErrorAlert)
        XCTAssertEqual(viewModel.replyText, "")
    }

    func testSendReply_failureAfterTypingAndLeaving_mergesTypedTextAfterTheReplyOnce() async throws {
        let fixture = makeComposerSendFixture()
        let viewModel = fixture.viewModel
        let coordinator = fixture.coordinator
        let draftStore = ChatReplyDraftStore(context: fixture.context)
        coordinator.suspendsBeforePersistence = true
        coordinator.sendErrorBeforePersistence = MockChatSendError.preflightFailed
        // Saved before the tap, so the stored draft already holds the reply.
        viewModel.replyText = "Unsent reply"
        await viewModel.saveReplyDraft()
        defer { coordinator.resumePersistence() }

        let sendTask = Task { await viewModel.sendReply() }
        await waitUntil { coordinator.suspendedBeforePersistenceCount == 1 }

        viewModel.replyText = "Typed after the tap"
        viewModel.composerDidDisappear()
        await viewModel.waitForScheduledReplyDraftSave()

        coordinator.resumePersistence()
        _ = await sendTask.value

        let expectedText = "Unsent reply\nTyped after the tap"
        // Revert-check: dropping the `savesComposerWhenSendReleases` fold from
        // `ChatViewModel.handOffUnsentReply` stores only "Unsent reply";
        // folding the typed text into the snapshot instead of passing
        // `typedAfterUnsent` to `saveMergingUnsentReply` defeats its
        // idempotence check and stores the reply twice.
        await waitUntil {
            (try? draftStore.load(conversationID: fixture.conversation.id))?.0.text == expectedText
        }
        XCTAssertEqual(try draftStore.load(conversationID: fixture.conversation.id)?.0.text, expectedText)
        // The off-screen composer gave its text away.
        XCTAssertEqual(viewModel.replyText, "")
    }

    func testSendReply_autosaveAroundTap_neverPersistsSentText() async throws {
        let fixture = makeComposerSendFixture()
        let viewModel = fixture.viewModel
        let coordinator = fixture.coordinator
        let draftStore = ChatReplyDraftStore(context: fixture.context)
        coordinator.suspendsBeforePersistence = true
        coordinator.suspendsSend = true
        viewModel.replyText = "Sent text"
        defer {
            coordinator.resumePersistence()
            coordinator.resumeSend()
        }
        var persistedOptimisticResult: OutboundMessageResult?

        let sendTask = Task {
            await viewModel.sendReply { result in
                persistedOptimisticResult = result
            }
        }
        await waitUntil { coordinator.suspendedBeforePersistenceCount == 1 }

        // A save that a keystroke scheduled just before the tap runs after it,
        // reading live composer state.
        await viewModel.saveReplyDraft()
        XCTAssertNil(try draftStore.load(conversationID: fixture.conversation.id))

        coordinator.resumePersistence()
        await waitUntil { persistedOptimisticResult != nil }
        await viewModel.saveReplyDraft()

        // Revert-check: moving `sendReply`'s tap-time `replyText = ""` after
        // the `send` await (while still releasing at persistence) persists
        // "Sent text" as the chat's draft, ready to be sent twice.
        XCTAssertNil(try draftStore.load(conversationID: fixture.conversation.id))

        coordinator.resumeSend()
        let result = await sendTask.value
        XCTAssertNotNil(result)
        await viewModel.saveReplyDraft()
        XCTAssertNil(try draftStore.load(conversationID: fixture.conversation.id))
    }

    func testSendReply_drainedConversationPreservesTextAndAttachments() async {
        let authSession = makeTestAuthSession(userEmail: "me@example.com")
        let coordinator = MockChatOutboundMessageCoordinator()
        let tokenManager = MockTokenManager()
        let deps = Dependencies(
            authSession: authSession,
            tokenManager: tokenManager,
            gmailAPIClient: GmailAPIClient(tokenManager: tokenManager),
            outboundMessageCoordinator: coordinator
        )
        let context = deps.viewContext
        let conversation = ConversationBuilder()
            .withDisplayName("Moved Thread")
            .archived()
            .setHidden()
            .build(in: context)
        let attachment = AttachmentBuilder()
            .withId("draft-attachment")
            .build(in: context)
        let viewModel = ChatViewModel(
            conversation: conversation,
            chatDependencies: deps.makeChatDependencies()
        )
        viewModel.replyText = "Keep this draft"
        viewModel.composerState.attachments = [attachment]

        let result = await viewModel.sendReply()

        XCTAssertNil(result)
        XCTAssertNil(coordinator.lastRequest)
        XCTAssertEqual(viewModel.replyText, "Keep this draft")
        XCTAssertEqual(viewModel.composerState.attachments, [attachment])
        XCTAssertNotNil(viewModel.sendErrorAlert)
    }

    func testReplyDraftReopensWithItsTextAndSelectedTarget() async throws {
        let deps = makeDependencies(authSession: makeTestAuthSession(userEmail: "me@example.com"))
        let context = deps.viewContext
        let conversation = ConversationBuilder().visible().recentlyActive().build(in: context)
        let target = MessageBuilder().withId(UUID().uuidString).inConversation(conversation).build(in: context)
        let first = ChatViewModel(conversation: conversation, chatDependencies: deps.makeChatDependencies())
        first.replyText = "Saved reply"
        first.replyingTo = target
        await first.saveReplyDraft()
        let reopened = ChatViewModel(conversation: conversation, chatDependencies: deps.makeChatDependencies())
        XCTAssertEqual(reopened.replyText, "Saved reply")
        XCTAssertEqual(reopened.replyingTo?.objectID, target.objectID)
        reopened.discardReplyDraft()
    }

    func testReplyDraftReopensWithHiddenAnchorAndKeepsOriginalListDestination() async throws {
        let fixture = try makeListReplyFixture()
        let first = fixture.viewModel
        first.setReplyingTo(fixture.selected)
        first.replyText = "Keep this destination without a quote"
        first.composerState.replyingTo = nil
        await first.saveReplyDraft()

        let reopened = ChatViewModel(
            conversation: first.conversation,
            chatDependencies: fixture.dependencies.makeChatDependencies()
        )
        reopened.initializeReplyingTo(lastMessage: fixture.newest)
        reopened.updateReplyingToIfNewSubject(lastMessage: fixture.newest)
        XCTAssertNil(reopened.replyingTo)
        XCTAssertEqual(reopened.composerState.replyAnchor, fixture.selected)

        let result = await reopened.sendReply()

        XCTAssertNotNil(result)
        guard case .reply(let request)? = fixture.coordinator.lastRequest else {
            return XCTFail("Expected reply request")
        }
        let metadata = try await fixture.dependencies.makeChatDependencies().messaging
            .outboundReplyContextBuilder.buildReplyMetadata(request.context)
        XCTAssertEqual(metadata.recipientEmails, ["selected-replies@example.com"])
        XCTAssertEqual(metadata.threadId, "selected-thread")
        XCTAssertFalse(request.context.includesQuotedMessage)
        XCTAssertNil(metadata.originalMessage)
    }

    func testReplyDraftStabilizesHiddenTemporaryTargetBeforeSaving() async throws {
        let deps = makeDependencies(authSession: makeTestAuthSession(userEmail: "me@example.com"))
        let context = deps.viewContext
        let conversation = ConversationBuilder().visible().recentlyActive().build(in: context)
        let first = ChatViewModel(conversation: conversation, chatDependencies: deps.makeChatDependencies())
        let target = MessageBuilder().inConversation(conversation).build(in: context)
        first.replyingTo = target
        first.replyingTo = nil
        first.replyText = "Keep the hidden target"
        XCTAssertTrue(target.objectID.isTemporaryID)

        await first.saveReplyDraft()

        XCTAssertFalse(target.objectID.isTemporaryID)
        let saved = try XCTUnwrap(ChatReplyDraftStore(context: context).load(conversationID: conversation.id))
        XCTAssertEqual(saved.0.targetURI, target.objectID.uriRepresentation())
        XCTAssertEqual(saved.0.includesQuotedMessage, false)
        first.discardReplyDraft()
    }

    func testLegacyReplyDraftRestoresVisibleQuote() throws {
        let fixture = try makeListReplyFixture()
        let conversation = fixture.viewModel.conversation
        let legacy = StoredChatReplyDraft(
            text: "Legacy draft", targetURI: fixture.selected.objectID.uriRepresentation(), recoveredEnvelope: nil
        )
        let data = try JSONEncoder().encode(legacy)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("includesQuotedMessage"))
        try ChatReplyDraftStore(context: fixture.dependencies.viewContext).save(
            legacy, attachments: [], conversationID: conversation.id
        )

        let reopened = ChatViewModel(
            conversation: conversation,
            chatDependencies: fixture.dependencies.makeChatDependencies()
        )

        XCTAssertEqual(reopened.replyingTo, fixture.selected)
        XCTAssertEqual(reopened.composerState.replyAnchor, fixture.selected)
        reopened.discardReplyDraft()
    }

    func testRecoverFailedReplyClearsAnUnrelatedHiddenAnchor() async throws {
        let fixture = try makeListReplyFixture()
        let viewModel = fixture.viewModel
        let context = fixture.dependencies.viewContext
        viewModel.setReplyingTo(fixture.newest)
        viewModel.replyingTo = nil
        let metadata = OutboundMessageRequest.ReplyMetadata(
            recipientEmails: ["selected-replies@example.com"], fromEmail: "me@example.com", fromName: nil,
            subject: "Re: Selected subject", threadId: "selected-thread", inReplyTo: "<selected@example.com>",
            references: [], originalMessage: nil
        )
        let service = GmailSendService(viewContext: context)
        let handle = try await service.createOptimisticMessage(
            to: metadata.recipientEmails, body: "Retry this reply", subject: metadata.subject, threadId: metadata.threadId,
            optimisticConversation: .existingConversation(.init(objectID: viewModel.conversation.objectID)),
            replyMetadata: metadata
        )
        service.retainDefinitelyUnsentOptimisticMessage(byID: handle.optimisticMessageID, fallbackAttachmentReferences: [])

        XCTAssertTrue(viewModel.editFailedReply(messageObjectID: handle.optimisticMessageObjectID))

        XCTAssertNil(viewModel.replyingTo)
        XCTAssertNil(viewModel.composerState.replyAnchor)
        await viewModel.saveReplyDraft()
        let draft = try XCTUnwrap(ChatReplyDraftStore(context: context).load(conversationID: viewModel.conversation.id))
        XCTAssertNil(draft.0.targetURI)
        XCTAssertEqual(draft.0.recoveredEnvelope?.threadId, "selected-thread")
        let result = await viewModel.sendReply()
        XCTAssertNotNil(result)
        guard case .reply(let request)? = fixture.coordinator.lastRequest else {
            return XCTFail("Expected recovered reply request")
        }
        XCTAssertNil(request.context.replyingToMessageObjectID)
        XCTAssertEqual(request.retryMetadata?.recipientEmails, metadata.recipientEmails)
        XCTAssertEqual(request.retryMetadata?.threadId, metadata.threadId)

        viewModel.initializeReplyingTo(lastMessage: fixture.newest)
        viewModel.updateReplyingToIfNewSubject(lastMessage: fixture.newest)
        viewModel.replyText = "One more thing in the same thread"
        let followUpResult = await viewModel.sendReply()
        XCTAssertNotNil(followUpResult)
        guard case .reply(let followUpRequest)? = fixture.coordinator.lastRequest else {
            return XCTFail("Expected follow-up reply request")
        }
        XCTAssertNil(followUpRequest.context.replyingToMessageObjectID)
        XCTAssertEqual(followUpRequest.retryMetadata?.recipientEmails, metadata.recipientEmails)
        XCTAssertEqual(followUpRequest.retryMetadata?.threadId, metadata.threadId)

        viewModel.replyText = "Discard this destination"
        viewModel.discardReplyDraft()
        viewModel.initializeReplyingTo(lastMessage: fixture.newest)
        XCTAssertEqual(viewModel.composerState.replyAnchor, fixture.newest)
        XCTAssertNil(viewModel.composerState.recoveredReplyEnvelope)
    }

    func testRecoverFailedForwardOpensForwardComposeAndPreservesChatReplyDraft() async throws {
        let fixture = try makeListReplyFixture()
        let viewModel = fixture.viewModel
        let context = fixture.dependencies.viewContext
        viewModel.replyText = "A separate reply draft"
        let envelope = StoredForwardEnvelope(
            recipientEmails: ["forward-to@example.com"], subject: "Fwd: Original",
            authoredBody: "Please review", forwardedPlainTextBody: "Original body",
            forwardedHTMLBody: "<html><body>Original HTML</body></html>",
            replacingUnsentMessageID: nil
        )
        let service = GmailSendService(viewContext: context)
        let handle = try await service.createOptimisticMessage(
            to: envelope.recipientEmails, body: "Please review\n\nOriginal body", subject: envelope.subject,
            optimisticConversation: .existingConversation(.init(objectID: viewModel.conversation.objectID)),
            forwardEnvelope: envelope
        )
        service.retainDefinitelyUnsentOptimisticMessage(byID: handle.optimisticMessageID, fallbackAttachmentReferences: [])

        XCTAssertTrue(viewModel.editFailedReply(messageObjectID: handle.optimisticMessageObjectID))

        guard case .forwardCompose(let recovery) = viewModel.destination else {
            return XCTFail("A failed forward must reopen its own compose sheet")
        }
        XCTAssertEqual(recovery.initialRecipientEmails, envelope.recipientEmails)
        XCTAssertEqual(recovery.initialSubject, envelope.subject)
        XCTAssertEqual(recovery.initialBody, envelope.authoredBody)
        XCTAssertEqual(recovery.forwardedHTMLBody, envelope.forwardedHTMLBody)
        XCTAssertEqual(viewModel.replyText, "A separate reply draft")
        XCTAssertNil(viewModel.composerState.recoveredReplyEnvelope)
        XCTAssertNotNil(service.fetchMessageSync(byID: handle.optimisticMessageID))
        viewModel.discardReplyDraft()
    }

    func testRestoredMissingTargetBlocksSendInsteadOfChangingThreads() async throws {
        let deps = makeDependencies(authSession: makeTestAuthSession(userEmail: "me@example.com"))
        let context = deps.viewContext
        let conversation = ConversationBuilder().visible().recentlyActive().build(in: context)
        let target = MessageBuilder().withId(UUID().uuidString).inConversation(conversation).build(in: context)
        let first = ChatViewModel(conversation: conversation, chatDependencies: deps.makeChatDependencies())
        first.replyText = "Draft for deleted message"
        first.replyingTo = target
        first.replyingTo = nil
        await first.saveReplyDraft()
        let targetURI = target.objectID.uriRepresentation()
        context.delete(target)
        try context.save()
        let reopened = ChatViewModel(conversation: conversation, chatDependencies: deps.makeChatDependencies())
        XCTAssertEqual(reopened.composerState.unavailableReplyTargetURI, targetURI)
        XCTAssertNil(reopened.replyingTo)
        await reopened.saveReplyDraft()
        let stored = try ChatReplyDraftStore(context: context).load(conversationID: conversation.id)
        XCTAssertEqual(stored?.0.targetURI, targetURI)
        reopened.discardReplyDraft()
    }

    /// A draft target that still exists but moved to another chat used to be
    /// restored as a normal "Replying to:" quote. Every send then failed with
    /// "reopen the conversation", and reopening restored it again.
    ///
    /// Revert-check: dropping the `isValidReplyTarget` filter from
    /// `ChatViewModel.restoreReplyDraft` restores the moved message as the
    /// target and leaves `unavailableReplyTargetURI` nil.
    func testRestoredDraftTargetMovedToAnotherConversation_showsUnavailableTargetAndBlocksSend() async throws {
        let coordinator = MockChatOutboundMessageCoordinator()
        let tokenManager = MockTokenManager()
        let deps = Dependencies(
            authSession: makeTestAuthSession(userEmail: "me@example.com"),
            tokenManager: tokenManager,
            gmailAPIClient: GmailAPIClient(tokenManager: tokenManager),
            outboundMessageCoordinator: coordinator
        )
        let context = deps.viewContext
        let conversation = ConversationBuilder().visible().recentlyActive().build(in: context)
        let otherConversation = ConversationBuilder().visible().recentlyActive().build(in: context)
        let target = MessageBuilder().withSubject("Moving soon")
            .inConversation(conversation).build(in: context)
        let first = ChatViewModel(conversation: conversation, chatDependencies: deps.makeChatDependencies())
        first.replyText = "Draft for a message that moves"
        first.replyingTo = target
        await first.saveReplyDraft()
        let targetURI = target.objectID.uriRepresentation()
        target.conversation = otherConversation
        try context.save()

        let reopened = ChatViewModel(conversation: conversation, chatDependencies: deps.makeChatDependencies())

        XCTAssertEqual(reopened.replyText, "Draft for a message that moves")
        XCTAssertEqual(reopened.composerState.unavailableReplyTargetURI, targetURI)
        XCTAssertNil(reopened.replyingTo)
        XCTAssertNil(reopened.composerState.replyAnchor)
        let result = await reopened.sendReply()
        XCTAssertNil(result)
        XCTAssertNil(coordinator.lastRequest)
        XCTAssertNotNil(reopened.sendErrorAlert)
        reopened.discardReplyDraft()
    }

    /// A context-menu Reply is one-shot: once its send succeeds, the composer
    /// returns to the automatic target instead of pinning every later reply
    /// in the session to the selected message.
    ///
    /// Revert-check: removing the `replaceSentManualReplyTarget()` call from
    /// `ChatViewModel.sendReply` (no re-evaluation after a manual send) keeps
    /// the selected message after the send.
    func testSendReply_manualTargetSendSucceeds_returnsToAutomaticTarget() async throws {
        let fixture = try makeManualReplyFixture(olderSubject: "Lunch?", newerSubject: "Dinner?")
        let viewModel = fixture.viewModel
        viewModel.setReplyingTo(fixture.older)
        viewModel.replyText = "Noon works"

        let result = await viewModel.sendReply()

        XCTAssertNotNil(result)
        guard case .reply(let request)? = fixture.coordinator.lastRequest else {
            return XCTFail("Expected reply request")
        }
        XCTAssertEqual(request.context.replyingToMessageObjectID, fixture.older.objectID)
        XCTAssertEqual(viewModel.replyingTo, fixture.newer)

        let latest = MessageBuilder().withSubject("Brunch?")
            .withSender(email: "alice@example.com")
            .inConversation(fixture.conversation).build(in: fixture.context)
        viewModel.updateReplyingToIfNewSubject(lastMessage: latest)
        XCTAssertEqual(viewModel.replyingTo, latest)
    }

    /// In a Gmail thread the older message the user picked and the newest
    /// one share "Re: X". Re-evaluating through the subject comparison
    /// refused to move, so the selection silently became the automatic
    /// target for the rest of the session.
    ///
    /// Revert-check: sending a manual selection through
    /// `reconcileAutomaticReplyTarget` (replacing the
    /// `replaceSentManualReplyTarget()` call in `ChatViewModel.sendReply`)
    /// leaves the target on the older message.
    func testSendReply_manualTargetSharesNewestSubject_returnsToNewestTarget() async throws {
        let fixture = try makeManualReplyFixture(olderSubject: "Re: Plans", newerSubject: "Re: Plans")
        let viewModel = fixture.viewModel
        viewModel.setReplyingTo(fixture.older)
        viewModel.replyText = "Count me in"

        let result = await viewModel.sendReply()

        XCTAssertNotNil(result)
        guard case .reply(let request)? = fixture.coordinator.lastRequest else {
            return XCTFail("Expected reply request")
        }
        XCTAssertEqual(request.context.replyingToMessageObjectID, fixture.older.objectID)
        XCTAssertEqual(viewModel.replyingTo, fixture.newer)
        XCTAssertEqual(viewModel.composerState.replyAnchor, fixture.newer)
    }

    /// Long-pressing the newest message picks the same message the automatic
    /// rule would. Once sent, that selection must not keep refusing later
    /// arrivals as a still-manual target.
    ///
    /// Revert-check: removing `manuallySelectedReplyTargetID = nil` from
    /// `ChatViewModel.sendReply` keeps the target on `newer` through the
    /// later new subject.
    func testSendReply_manualSelectionOfNewestMessage_laterArrivalsStillAdvance() async throws {
        let fixture = try makeManualReplyFixture(olderSubject: "Lunch?", newerSubject: "Dinner?")
        let viewModel = fixture.viewModel
        viewModel.setReplyingTo(fixture.newer)
        viewModel.replyText = "Seven works"

        let result = await viewModel.sendReply()

        XCTAssertNotNil(result)
        XCTAssertEqual(viewModel.replyingTo, fixture.newer)
        let latest = MessageBuilder().withSubject("Brunch?")
            .withSender(email: "alice@example.com")
            .inConversation(fixture.conversation).build(in: fixture.context)
        viewModel.updateReplyingToIfNewSubject(lastMessage: latest)
        XCTAssertEqual(viewModel.replyingTo, latest)
    }

    /// Dismissing the quote keeps the selection as the hidden destination.
    /// After the one-shot send it must not keep supplying the thread (and, in
    /// a list chat, the audience) of every later unquoted reply.
    ///
    /// Revert-check: sending a manual selection through
    /// `reconcileAutomaticReplyTarget` (replacing the
    /// `replaceSentManualReplyTarget()` call in `ChatViewModel.sendReply`)
    /// leaves `replyAnchor` on the older message. Removing
    /// `if quoteWasDismissed { replyingTo = nil }` from
    /// `ChatViewModel.replaceSentManualReplyTarget` brings the dismissed
    /// quote back.
    func testSendReply_manualTargetWithDismissedQuote_movesHiddenDestinationAndKeepsQuoteDismissed() async throws {
        let fixture = try makeManualReplyFixture(olderSubject: "Lunch?", newerSubject: "Dinner?")
        let viewModel = fixture.viewModel
        viewModel.setReplyingTo(fixture.older)
        viewModel.replyingTo = nil
        viewModel.replyText = "Noon works"

        let result = await viewModel.sendReply()

        XCTAssertNotNil(result)
        guard case .reply(let request)? = fixture.coordinator.lastRequest else {
            return XCTFail("Expected reply request")
        }
        XCTAssertEqual(request.context.replyingToMessageObjectID, fixture.older.objectID)
        XCTAssertFalse(request.context.includesQuotedMessage)
        XCTAssertNil(viewModel.replyingTo)
        XCTAssertEqual(viewModel.composerState.replyAnchor, fixture.newer)
    }

    /// A failed send keeps the draft, and the user's selection still owns its
    /// destination.
    ///
    /// HONEST SCOPE: before this change the selection was never cleared, so
    /// reverting it does not fail this test. It fails if the
    /// `manuallySelectedReplyTargetID = nil` in `ChatViewModel.sendReply`
    /// moves ahead of the send's `do` or into its `catch`.
    func testSendReply_manualTargetSendFails_keepsSelectedTarget() async throws {
        let fixture = try makeManualReplyFixture(olderSubject: "Lunch?", newerSubject: "Dinner?")
        fixture.coordinator.sendError = MockChatSendError.preflightFailed
        let viewModel = fixture.viewModel
        viewModel.setReplyingTo(fixture.older)
        viewModel.replyText = "Noon works"

        let result = await viewModel.sendReply()

        XCTAssertNil(result)
        XCTAssertEqual(viewModel.replyText, "Noon works")
        XCTAssertEqual(viewModel.replyingTo, fixture.older)
        // Even with the composer emptied, the selection is not automatic.
        viewModel.replyText = ""
        viewModel.updateReplyingToIfNewSubject(lastMessage: fixture.newer)
        XCTAssertEqual(viewModel.replyingTo, fixture.older)
        viewModel.discardReplyDraft()
    }

    /// Two inbound messages in a one-to-one chat opened on `newer`, the
    /// automatic target. Tests make their own context-menu selection.
    private func makeManualReplyFixture(
        olderSubject: String,
        newerSubject: String
    ) throws -> (
        coordinator: MockChatOutboundMessageCoordinator,
        context: NSManagedObjectContext,
        conversation: Conversation,
        older: Message,
        newer: Message,
        viewModel: ChatViewModel
    ) {
        let coordinator = MockChatOutboundMessageCoordinator()
        let tokenManager = MockTokenManager()
        let deps = Dependencies(
            authSession: makeTestAuthSession(userEmail: "me@example.com"),
            tokenManager: tokenManager,
            gmailAPIClient: GmailAPIClient(tokenManager: tokenManager),
            outboundMessageCoordinator: coordinator
        )
        let context = deps.viewContext
        let conversation = ConversationBuilder().visible().recentlyActive().build(in: context)
        let older = MessageBuilder().withSubject(olderSubject)
            .withSender(email: "alice@example.com").hoursAgo(2)
            .inConversation(conversation).build(in: context)
        let newer = MessageBuilder().withSubject(newerSubject)
            .withSender(email: "alice@example.com").hoursAgo(1)
            .inConversation(conversation).build(in: context)
        // Persisted rows, as in the app: `sendReply` stabilizes a temporary
        // anchor ID, which would no longer match the selection's ID.
        try context.obtainPermanentIDs(for: [conversation, older, newer])
        let viewModel = ChatViewModel(conversation: conversation, chatDependencies: deps.makeChatDependencies())
        viewModel.initializeReplyingTo(lastMessage: newer)
        XCTAssertEqual(viewModel.replyingTo, newer)
        return (coordinator, context, conversation, older, newer, viewModel)
    }

    func testUnreadableDraftCannotBeOverwrittenByAutosaveOrSend() async throws {
        let deps = makeDependencies(authSession: makeTestAuthSession(userEmail: "me@example.com"))
        let context = deps.viewContext
        let conversation = ConversationBuilder().visible().recentlyActive().build(in: context)
        let record = ChatReplyDraft(context: context)
        record.conversationId = conversation.id
        record.data = Data("unreadable draft".utf8)
        try context.save()
        let viewModel = ChatViewModel(conversation: conversation, chatDependencies: deps.makeChatDependencies())
        XCTAssertTrue(viewModel.draftRestoreFailed)
        viewModel.replyText = "New text"
        await viewModel.saveReplyDraft()
        XCTAssertEqual(record.data, Data("unreadable draft".utf8))
        let result = await viewModel.sendReply()
        XCTAssertNil(result)
        XCTAssertEqual(record.data, Data("unreadable draft".utf8))
        viewModel.discardReplyDraft()
        XCTAssertNil(try ChatReplyDraftStore(context: context).fetch(conversationID: conversation.id))
    }

    func testReplyDraftExcludesUnfinishedImportsAndPreservesFinalizedAttachments() async throws {
        let deps = makeDependencies(authSession: makeTestAuthSession(userEmail: "me@example.com"))
        let context = deps.viewContext
        let conversation = ConversationBuilder().visible().recentlyActive().build(in: context)
        let unfinished = AttachmentBuilder().withId("local_\(UUID().uuidString)")
            .withFilename("still-importing.pdf").build(in: context)
        let emptyPath = AttachmentBuilder().withId("local_\(UUID().uuidString)")
            .withFilename("empty-path.pdf").withLocalURL("  ").build(in: context)
        let finalized = AttachmentBuilder().withId("local_\(UUID().uuidString)")
            .withFilename("ready.pdf").withLocalURL("Attachments/\(UUID().uuidString).pdf")
            .build(in: context)
        let first = ChatViewModel(conversation: conversation, chatDependencies: deps.makeChatDependencies())
        first.replyText = "Keep this text while the import finishes"
        first.composerState.attachments = [unfinished, emptyPath, finalized]
        first.composerState.isProcessingAttachments = true

        await first.saveReplyDraft()

        XCTAssertNil(unfinished.replyDraft, "The importer must retain ownership of its placeholder")
        XCTAssertNil(emptyPath.replyDraft)
        XCTAssertNotNil(finalized.replyDraft)
        XCTAssertEqual(first.composerState.attachments.count, 3, "Saving must not cancel active imports")
        // Probe the store rather than open a second chat: a second view model
        // models reopening the chat, which takes over the draft and stops
        // `first` writing it (`ChatReplyComposerDirectory`).
        let reopened = try XCTUnwrap(ChatReplyDraftStore(context: context).load(conversationID: conversation.id))
        XCTAssertEqual(reopened.0.text, "Keep this text while the import finishes")
        XCTAssertEqual(reopened.1.map(\.objectID), [finalized.objectID])

        unfinished.localURL = "Attachments/\(UUID().uuidString).pdf"
        await first.saveReplyDraft()
        let saved = try XCTUnwrap(ChatReplyDraftStore(context: context).load(conversationID: conversation.id))
        XCTAssertEqual(Set(saved.1.map(\.objectID)), Set([unfinished.objectID, finalized.objectID]))
    }

    // MARK: - A chat reopened before the composer that left it has saved

    /// One chat and the screens opened for it in turn. Each `openChat()` is
    /// the view model a new `ChatView` creates, as selecting the chat's row
    /// again does on the Mac. The screens share a composer directory of
    /// their own, so no other test's view model can own this chat's draft.
    private func makeReopenableChatFixture(
        serializer: ConversationRollupMutationSerializer = .shared
    ) -> (
        context: NSManagedObjectContext,
        conversation: Conversation,
        replyTarget: Message,
        draftStore: ChatReplyDraftStore,
        openChat: () -> ChatViewModel,
        composerDirectory: ChatReplyComposerDirectory
    ) {
        let deps = makeDependencies(authSession: makeTestAuthSession(userEmail: "me@example.com"))
        let context = deps.viewContext
        let conversation = ConversationBuilder().visible().recentlyActive().build(in: context)
        let replyTarget = MessageBuilder()
            .withId("reopen-target-\(UUID().uuidString)")
            .inConversation(conversation)
            .build(in: context)
        let composerDirectory = ChatReplyComposerDirectory()
        let openChat = {
            ChatViewModel(
                conversation: conversation,
                chatDependencies: deps.makeChatDependencies(),
                conversationMutationSerializer: serializer,
                composerDirectory: composerDirectory
            )
        }
        return (context, conversation, replyTarget, ChatReplyDraftStore(context: context), openChat, composerDirectory)
    }

    func testReplyDraft_chatReopenedBeforeLeftComposerSaved_takesOverItsTextTargetAndFinalizedAttachments() async throws {
        let serializer = ConversationRollupMutationSerializer()
        let fixture = makeReopenableChatFixture(serializer: serializer)
        let first = fixture.openChat()
        first.replyingTo = fixture.replyTarget
        // The autosave stored the draft as it stood a moment ago.
        first.replyText = "See you at"
        await first.saveReplyDraft()

        // Something else now holds the queue every draft save waits in, as a
        // sync's cleanup pass does.
        let (queueHeld, queueHeldContinuation) = AsyncStream<Void>.makeStream()
        let (queueRelease, queueReleaseContinuation) = AsyncStream<Void>.makeStream()
        defer { queueReleaseContinuation.finish() }
        let queueHolder = Task {
            await serializer.performCleanupSensitiveMutation {
                queueHeldContinuation.finish()
                for await _ in queueRelease {}
            }
        }
        for await _ in queueHeld {}

        let finalized = makeDraftAttachment(in: fixture.context)
        let importing = AttachmentBuilder().withId("local_\(UUID().uuidString)")
            .withFilename("still-importing.pdf").build(in: fixture.context)
        first.replyText = "See you at noon, I'll bring the keys"
        first.composerState.attachments = [finalized, importing]

        // Chat B is selected and then this chat again: its composer leaves,
        // and a new one is created before the first one's save has had its
        // turn.
        first.composerDidDisappear()
        let reopened = fixture.openChat()

        XCTAssertEqual(
            try fixture.draftStore.load(conversationID: fixture.conversation.id)?.0.text,
            "See you at",
            "The save of the composer that left must still be waiting, or this is not the case under test"
        )
        // Revert-check: deleting the `withdrawnDraftOwner` branch from
        // `ChatViewModel.restoreReplyDraft` loads the stored "See you at"
        // here, with no attachment, and the rest is in a composer whose save
        // is dropped as stale.
        XCTAssertEqual(reopened.replyText, "See you at noon, I'll bring the keys")
        XCTAssertEqual(reopened.composerState.attachments, [finalized])
        XCTAssertEqual(reopened.replyingTo, fixture.replyTarget)
        // The composer that left has given the draft away, and keeps only the
        // file its importer still owns.
        // Revert-check: no longer emptying the composer in
        // `ChatViewModel.handOverOwedReplyDraft` leaves the text and the
        // finalized attachment in both composers.
        XCTAssertEqual(first.replyText, "")
        XCTAssertEqual(first.composerState.attachments, [importing])

        queueReleaseContinuation.finish()
        await queueHolder.value
        await first.waitForScheduledReplyDraftSave()
        await reopened.waitForScheduledReplyDraftSave()

        // The new composer made the save the old one owed.
        let (draft, draftAttachments) = try XCTUnwrap(
            fixture.draftStore.load(conversationID: fixture.conversation.id)
        )
        XCTAssertEqual(draft.text, "See you at noon, I'll bring the keys")
        XCTAssertEqual(draftAttachments, [finalized])
        XCTAssertNil(importing.replyDraft, "The importer must retain ownership of its placeholder")
    }

    func testReplyDraft_chatReopenedBeforeEmptiedComposerSaved_startsFreshAndRemovesTheStoredDraft() async throws {
        let fixture = makeReopenableChatFixture()
        let first = fixture.openChat()
        first.replyingTo = fixture.replyTarget
        first.replyText = "Old draft"
        await first.saveReplyDraft()

        // The user deletes the text and dismisses the quote, selects another
        // chat and then this one again.
        first.replyText = ""
        first.replyingTo = nil
        first.composerDidDisappear()
        let reopened = fixture.openChat()
        reopened.initializeReplyingTo(lastMessage: fixture.replyTarget)

        // Revert-check: deleting the `withdrawnDraftOwner` branch from
        // `ChatViewModel.restoreReplyDraft` brings "Old draft" back.
        XCTAssertEqual(reopened.replyText, "")
        // Revert-check: applying the emptied draft in that branch (dropping
        // its `hasDraftContent` check) carries the dismissed quote over, and
        // a composer with no draft never gets its automatic target.
        XCTAssertEqual(reopened.replyingTo, fixture.replyTarget)

        await first.waitForScheduledReplyDraftSave()
        await reopened.waitForScheduledReplyDraftSave()

        // Revert-check: deleting `if tookOverOwedDraft { scheduleReplyDraftSave() }`
        // from `ChatViewModel.init` leaves "Old draft" stored: the composer
        // that owed its removal no longer owns the draft.
        XCTAssertNil(try fixture.draftStore.load(conversationID: fixture.conversation.id))
    }

    func testReplyDraft_chatReopenedAfterLeftComposerSaved_loadsTheStoredDraft() async throws {
        let fixture = makeReopenableChatFixture()
        // Still referenced when the chat is reopened, as a view model is
        // while a send's task holds it.
        let first = fixture.openChat()
        first.replyText = "Next reply"
        first.composerDidDisappear()
        await first.waitForScheduledReplyDraftSave()
        // With no composer on screen, a reply that was rolled back is merged
        // into the stored draft, which the composer that left never sees.
        try fixture.draftStore.saveMergingUnsentReply(
            StoredChatReplyDraft(text: "Rolled back reply", targetURI: nil, recoveredEnvelope: nil),
            attachments: [],
            conversationID: fixture.conversation.id
        )

        let reopened = fixture.openChat()

        // Revert-check: dropping `replyDraftSaveIsOwed` from the guard in
        // `ChatViewModel.handOverOwedReplyDraft`, or no longer clearing it in
        // `saveReplyDraftWithoutCleanupInterleaving`, hands over "Next reply"
        // in place of the stored draft, and the rolled-back reply is gone.
        XCTAssertEqual(reopened.replyText, "Rolled back reply\nNext reply")
        XCTAssertEqual(first.replyText, "Next reply")
    }

    func testReplyDraft_secondComposerCreatedWhileFirstIsOnScreen_takesNothingFromIt() async throws {
        let fixture = makeReopenableChatFixture()
        let first = fixture.openChat()
        first.replyText = "Being typed"
        // A save is owed, as after any keystroke, but the composer has not
        // left the screen.
        first.scheduleReplyDraftSave()

        let second = fixture.openChat()

        // Revert-check: dropping the `presentedComposers` guard from
        // `ChatReplyComposerDirectory.withdrawnDraftOwner` empties a composer
        // that is on screen and being typed into.
        XCTAssertEqual(first.replyText, "Being typed")
        XCTAssertEqual(second.replyText, "")
        await first.waitForScheduledReplyDraftSave()
    }

    func testReplyDraft_chatReopenedBeforeSendingComposerSaved_leavesTypedTextForTheSendsRelease() async throws {
        let fixture = makeComposerSendFixture()
        let viewModel = fixture.viewModel
        let coordinator = fixture.coordinator
        coordinator.suspendsBeforePersistence = true
        viewModel.replyText = "Sent reply"
        defer { coordinator.resumePersistence() }
        var persistedOptimisticResult: OutboundMessageResult?

        let sendTask = Task {
            await viewModel.sendReply { result in
                persistedOptimisticResult = result
            }
        }
        await waitUntil { coordinator.suspendedBeforePersistenceCount == 1 }

        // Typed after the tap, then the chat is left and reopened at once:
        // the save the disappearance scheduled has not run.
        viewModel.replyText = "Typed after the tap"
        viewModel.composerDidDisappear()
        let reopened = fixture.reopenChat()

        // Revert-check: dropping `!composerState.isSending` from the guard in
        // `ChatViewModel.handOverOwedReplyDraft` takes the text out of the
        // sending composer here, before its send has released it.
        XCTAssertEqual(reopened.replyText, "")
        XCTAssertEqual(viewModel.replyText, "Typed after the tap")

        coordinator.resumePersistence()
        await waitUntil { persistedOptimisticResult != nil }
        _ = await sendTask.value

        // The send's own release hands it on, once.
        XCTAssertEqual(reopened.replyText, "Typed after the tap")
        XCTAssertEqual(viewModel.replyText, "")
        XCTAssertNil(reopened.sendErrorAlert)
    }

    func testReplyDraft_chatReopenedDuringEarlierScreensUnpersistedSend_takesOverTheLeftComposerNotTheStoredReply() async throws {
        let fixture = makeComposerSendFixture()
        let viewModel = fixture.viewModel
        let coordinator = fixture.coordinator
        coordinator.suspendsBeforePersistence = true
        // The autosave stored the reply before the tap, so until the send
        // persists the stored draft is the reply being sent.
        viewModel.replyText = "Sent while away"
        await viewModel.saveReplyDraft()
        defer { coordinator.resumePersistence() }

        let sendTask = Task { await viewModel.sendReply() }
        await waitUntil { coordinator.suspendedBeforePersistenceCount == 1 }

        // The chat is left and opened again while the send waits. The next
        // reply is typed there, and that screen is left and opened again
        // before its composer has saved.
        viewModel.composerDidDisappear()
        let second = fixture.reopenChat()
        XCTAssertEqual(second.replyText, "")
        second.replyText = "Next reply"
        second.composerDidDisappear()
        let third = fixture.reopenChat()

        // Revert-check: moving the `hasUnpersistedSend` guard above the
        // `withdrawnDraftOwner` branch in `ChatViewModel.restoreReplyDraft`
        // leaves this composer empty and "Next reply" in one whose save is
        // stale. The stored copy of the reply being sent is still not
        // restored: the text is "Next reply" alone.
        XCTAssertEqual(third.replyText, "Next reply")
        XCTAssertEqual(second.replyText, "")

        coordinator.resumePersistence()
        let result = await sendTask.value

        XCTAssertNotNil(result)
        XCTAssertEqual(third.replyText, "Next reply")
        XCTAssertNil(third.sendErrorAlert)
    }

    // MARK: - Saves of a composer opened while a reply from the chat is unpersisted

    /// Holds the queue every draft write waits in, as a sync's cleanup pass
    /// does, until the returned closure is called.
    private func holdDraftWriteQueue(
        of serializer: ConversationRollupMutationSerializer
    ) async -> (release: () -> Void, holder: Task<Void, Never>) {
        let (queueHeld, queueHeldContinuation) = AsyncStream<Void>.makeStream()
        let (queueRelease, queueReleaseContinuation) = AsyncStream<Void>.makeStream()
        let holder = Task {
            await serializer.performCleanupSensitiveMutation {
                queueHeldContinuation.finish()
                for await _ in queueRelease {}
            }
        }
        for await _ in queueHeld {}
        return ({ queueReleaseContinuation.finish() }, holder)
    }

    func testReplyDraft_chatReopenedAndLoadedDuringUnpersistedSend_keepsTheStoredReplyThroughEverySave() async throws {
        let serializer = ConversationRollupMutationSerializer()
        let fixture = makeComposerSendFixture(serializer: serializer)
        let viewModel = fixture.viewModel
        let coordinator = fixture.coordinator
        let draftStore = ChatReplyDraftStore(context: fixture.context)
        let tracker = fixture.composerDirectory.draftWriteTracker
        coordinator.suspendsBeforePersistence = true
        coordinator.persistsOptimisticMessage = {
            // What the production optimistic transaction does to the slot.
            try? draftStore.remove(conversationID: fixture.conversation.id)
        }
        // The debounced autosave stored the reply before the tap. Until the
        // send persists, that stored draft is the reply's only durable copy.
        viewModel.replyText = "Being sent"
        await viewModel.saveReplyDraft()
        defer { coordinator.resumePersistence() }

        let sendTask = Task { await viewModel.sendReply() }
        await waitUntil { coordinator.suspendedBeforePersistenceCount == 1 }

        // Another chat and back while the optimistic message is not durable
        // yet. The new composer starts empty (`restoreReplyDraft`).
        viewModel.composerDidDisappear()
        await viewModel.waitForScheduledReplyDraftSave()
        let reopened = fixture.reopenChat()
        XCTAssertEqual(reopened.replyText, "")

        // The chat's load, as `ChatView` makes it, gives the empty composer
        // its automatic reply target. That is a change, and 350 ms later the
        // debounce hands it to a save. The queue is held so that the save is
        // seen waiting, then let go.
        let queue = await holdDraftWriteQueue(of: serializer)
        reopened.initializeReplyingTo(lastMessage: fixture.replyTarget)
        XCTAssertEqual(
            reopened.replyingTo,
            fixture.replyTarget,
            "The load must set a target, or this is not the case under test"
        )
        await waitUntil(timeout: 3) { tracker.hasOutstandingWrites }
        queue.release()
        await queue.holder.value
        await waitUntil { !tracker.hasOutstandingWrites }

        // What a process killed now would find.
        // Revert-check: deleting the `hasUnpersistedSend` guard from
        // `ChatViewModel.writeComposerToReplyDraft` has the debounced save of
        // the empty composer remove the stored draft: nil here, and the reply
        // being sent is in no store.
        XCTAssertEqual(try draftStore.load(conversationID: fixture.conversation.id)?.0.text, "Being sent")

        // The two saves the screen makes with no change: the scene leaving
        // `.active` (`ChatView`), and leaving the chat.
        reopened.scheduleReplyDraftSave()
        await reopened.waitForScheduledReplyDraftSave()
        XCTAssertEqual(try draftStore.load(conversationID: fixture.conversation.id)?.0.text, "Being sent")
        reopened.composerDidDisappear()
        await reopened.waitForScheduledReplyDraftSave()
        XCTAssertEqual(try draftStore.load(conversationID: fixture.conversation.id)?.0.text, "Being sent")

        coordinator.resumePersistence()
        let result = await sendTask.value
        XCTAssertNotNil(result)
        await waitUntil { !tracker.hasOutstandingWrites }
        // The send's transaction removed the copy, and the empty composer
        // has nothing to add.
        XCTAssertNil(try draftStore.load(conversationID: fixture.conversation.id))
        XCTAssertEqual(reopened.replyText, "")
    }

    func testReplyDraft_typedIntoComposerOpenedDuringUnpersistedSend_isSavedOnceTheSendPersists() async throws {
        let serializer = ConversationRollupMutationSerializer()
        let fixture = makeComposerSendFixture(serializer: serializer)
        let viewModel = fixture.viewModel
        let coordinator = fixture.coordinator
        let draftStore = ChatReplyDraftStore(context: fixture.context)
        let tracker = fixture.composerDirectory.draftWriteTracker
        coordinator.suspendsBeforePersistence = true
        coordinator.persistsOptimisticMessage = {
            try? draftStore.remove(conversationID: fixture.conversation.id)
        }
        viewModel.replyText = "Being sent"
        await viewModel.saveReplyDraft()
        defer { coordinator.resumePersistence() }

        let sendTask = Task { await viewModel.sendReply() }
        await waitUntil { coordinator.suspendedBeforePersistenceCount == 1 }
        viewModel.composerDidDisappear()
        await viewModel.waitForScheduledReplyDraftSave()
        let reopened = fixture.reopenChat()

        // The chat loads and the next reply is typed while the first is
        // still unpersisted. The debounce hands both changes to one save,
        // which is seen waiting behind the held queue and then let go, so no
        // debounced save is still to come when the send ends.
        let queue = await holdDraftWriteQueue(of: serializer)
        reopened.initializeReplyingTo(lastMessage: fixture.replyTarget)
        reopened.replyText = "Next reply"
        await waitUntil(timeout: 3) { tracker.hasOutstandingWrites }
        queue.release()
        await queue.holder.value
        await waitUntil { !tracker.hasOutstandingWrites }
        // Revert-check: deleting the `hasUnpersistedSend` guard from
        // `ChatViewModel.writeComposerToReplyDraft` stores "Next reply" over
        // the reply being sent.
        XCTAssertEqual(try draftStore.load(conversationID: fixture.conversation.id)?.0.text, "Being sent")

        coordinator.resumePersistence()
        let result = await sendTask.value
        XCTAssertNotNil(result)
        await waitUntil { !tracker.hasOutstandingWrites }

        // The send's transaction removed its copy, and the save held for it
        // was made then.
        // Revert-check: emptying the loop over the held composers in
        // `ChatReplyComposerDirectory.endUnpersistedSend` leaves nothing
        // stored, and "Next reply" lives only in the composer.
        let (draft, _) = try XCTUnwrap(draftStore.load(conversationID: fixture.conversation.id))
        XCTAssertEqual(draft.text, "Next reply")
        XCTAssertEqual(draft.targetURI, fixture.replyTarget.objectID.uriRepresentation())
        XCTAssertEqual(reopened.replyText, "Next reply")
    }

    func testReplyDraft_composerOpenedDuringUnpersistedSendThenLeft_mergesItsTextWithTheFailedReply() async throws {
        let fixture = makeComposerSendFixture()
        let viewModel = fixture.viewModel
        let coordinator = fixture.coordinator
        let draftStore = ChatReplyDraftStore(context: fixture.context)
        let tracker = fixture.composerDirectory.draftWriteTracker
        coordinator.suspendsBeforePersistence = true
        coordinator.sendErrorBeforePersistence = MockChatSendError.preflightFailed
        viewModel.replyText = "Not sent"
        await viewModel.saveReplyDraft()
        defer { coordinator.resumePersistence() }

        let sendTask = Task { await viewModel.sendReply() }
        await waitUntil { coordinator.suspendedBeforePersistenceCount == 1 }
        viewModel.composerDidDisappear()
        await viewModel.waitForScheduledReplyDraftSave()

        // Opened again, the next reply typed, and left again, all while the
        // first is unpersisted. Nothing else holds the screen's view model:
        // its held save is what keeps it.
        var reopened: ChatViewModel? = fixture.reopenChat()
        reopened?.initializeReplyingTo(lastMessage: fixture.replyTarget)
        reopened?.replyText = "Typed while it was sending"
        reopened?.composerDidDisappear()
        await reopened?.waitForScheduledReplyDraftSave()
        reopened = nil
        XCTAssertEqual(try draftStore.load(conversationID: fixture.conversation.id)?.0.text, "Not sent")

        // The send fails with no composer on screen, so the reply is merged
        // into the stored draft, and then the held save is made.
        coordinator.resumePersistence()
        let result = await sendTask.value
        XCTAssertNil(result)
        await waitUntil { !tracker.hasOutstandingWrites }

        // Revert-check: making the held save off screen with
        // `startReplyDraftSave` in `ChatViewModel.saveReplyDraftHeldForUnpersistedSend`
        // replaces the failed reply with "Typed while it was sending".
        // Revert-check: holding the composers weakly in
        // `ChatReplyComposerDirectory.holdDraftSave` lets this one go before
        // the send ends, and "Typed while it was sending" is lost.
        // Revert-check: dropping `isNewerThanStoredDraft: true` from that
        // function's hand-off puts the newer text first: "Typed while it was
        // sending\nNot sent".
        XCTAssertEqual(
            try draftStore.load(conversationID: fixture.conversation.id)?.0.text,
            "Not sent\nTyped while it was sending"
        )
    }

    func testReplyDraft_chatOpenedBeforeHeldSaveIsHandedOver_putsTheHeldTextAfterTheFailedReply() async throws {
        let serializer = ConversationRollupMutationSerializer()
        let fixture = makeComposerSendFixture(serializer: serializer)
        let viewModel = fixture.viewModel
        let coordinator = fixture.coordinator
        let draftStore = ChatReplyDraftStore(context: fixture.context)
        let tracker = fixture.composerDirectory.draftWriteTracker
        coordinator.suspendsBeforePersistence = true
        coordinator.sendErrorBeforePersistence = MockChatSendError.preflightFailed
        viewModel.replyText = "Not sent"
        await viewModel.saveReplyDraft()
        defer { coordinator.resumePersistence() }

        let sendTask = Task { await viewModel.sendReply() }
        await waitUntil { coordinator.suspendedBeforePersistenceCount == 1 }
        viewModel.composerDidDisappear()
        await viewModel.waitForScheduledReplyDraftSave()

        // Opened, typed into and left while the first reply is unpersisted:
        // its save is held for the send.
        var held: ChatViewModel? = fixture.reopenChat()
        held?.initializeReplyingTo(lastMessage: fixture.replyTarget)
        held?.replyText = "Typed while it was sending"
        held?.composerDidDisappear()
        await held?.waitForScheduledReplyDraftSave()
        held = nil

        // The send fails with no composer on screen. Its merge into the stored
        // draft waits behind a held queue, and a second holder is queued
        // behind the merge, so that the hand-off of the held save, which the
        // merge's end queues, waits behind that second holder.
        let firstQueue = await holdDraftWriteQueue(of: serializer)
        coordinator.resumePersistence()
        let result = await sendTask.value
        XCTAssertNil(result)
        await waitUntil(timeout: 3) { tracker.hasOutstandingWrites }
        let (secondEnqueued, secondEnqueuedContinuation) = AsyncStream<Void>.makeStream()
        let (secondHeld, secondHeldContinuation) = AsyncStream<Void>.makeStream()
        let (secondRelease, secondReleaseContinuation) = AsyncStream<Void>.makeStream()
        let secondHolder = Task {
            await serializer.performCleanupSensitiveMutation(onEnqueued: {
                secondEnqueuedContinuation.finish()
            }) {
                secondHeldContinuation.finish()
                for await _ in secondRelease {}
            }
        }
        for await _ in secondEnqueued {}
        firstQueue.release()
        await firstQueue.holder.value
        for await _ in secondHeld {}
        XCTAssertEqual(
            try draftStore.load(conversationID: fixture.conversation.id)?.0.text,
            "Not sent",
            "The failed reply must be merged first, or this is not the case under test"
        )

        // The chat is opened before the hand-off runs. Nothing is owed any
        // more and no send is unpersisted, so the composer loads the failed
        // reply from the store.
        let reopened = fixture.reopenChat()
        XCTAssertEqual(reopened.replyText, "Not sent")

        // The hand-off then finds this composer on screen and gives it the
        // held text.
        secondReleaseContinuation.finish()
        await secondHolder.value
        await waitUntil { !tracker.hasOutstandingWrites }
        await reopened.waitForScheduledReplyDraftSave()

        // Revert-check: dropping `isNewerThanComposer: reply.isNewerThanStoredDraft`
        // from the adopt branch of `ChatViewModel.mergeUnsentRepliesIntoDraftWithoutCleanupInterleaving`
        // puts the newer text first: "Typed while it was sending\nNot sent",
        // in the composer and in the store.
        XCTAssertEqual(reopened.replyText, "Not sent\nTyped while it was sending")
        XCTAssertEqual(
            try draftStore.load(conversationID: fixture.conversation.id)?.0.text,
            "Not sent\nTyped while it was sending"
        )
    }

    /// "Discard draft" in a composer opened while a reply of the chat is
    /// unpersisted discards what that composer shows and leaves the stored
    /// draft alone: that is the reply being sent, and the attachments no
    /// message owns yet are its attachments.
    func testDiscardReplyDraft_composerOpenedDuringUnpersistedSend_keepsTheReplyBeingSentAndItsFile() async throws {
        let serializer = ConversationRollupMutationSerializer()
        let fixture = makeComposerSendFixture(serializer: serializer)
        let viewModel = fixture.viewModel
        let coordinator = fixture.coordinator
        let draftStore = ChatReplyDraftStore(context: fixture.context)
        let tracker = fixture.composerDirectory.draftWriteTracker
        AttachmentPaths.setupDirectories()
        let sentAttachment = makeDraftAttachment(in: fixture.context)
        let sentFile = try XCTUnwrap(sentAttachment.localURL)
        XCTAssertTrue(AttachmentPaths.saveData(Data("being sent".utf8), to: sentFile))
        defer { AttachmentPaths.deleteFile(at: sentFile) }
        coordinator.suspendsBeforePersistence = true
        coordinator.persistsOptimisticMessage = {
            try? draftStore.remove(conversationID: fixture.conversation.id)
        }
        // The autosave stored the reply and its file before the tap.
        viewModel.replyText = "Being sent"
        viewModel.composerState.attachments = [sentAttachment]
        await viewModel.saveReplyDraft()
        defer { coordinator.resumePersistence() }

        let sendTask = Task { await viewModel.sendReply() }
        await waitUntil { coordinator.suspendedBeforePersistenceCount == 1 }
        viewModel.composerDidDisappear()
        await viewModel.waitForScheduledReplyDraftSave()

        // Opened again while the reply is not durable: the composer starts
        // empty, the next reply is typed with a file of its own, and Discard
        // draft is chosen, which `ChatView` offers once the composer has
        // content.
        let reopened = fixture.reopenChat()
        XCTAssertEqual(reopened.replyText, "")
        let ownAttachment = makeDraftAttachment(in: fixture.context)
        let ownFile = try XCTUnwrap(ownAttachment.localURL)
        XCTAssertTrue(AttachmentPaths.saveData(Data("own".utf8), to: ownFile))
        defer { AttachmentPaths.deleteFile(at: ownFile) }
        reopened.initializeReplyingTo(lastMessage: fixture.replyTarget)
        reopened.replyText = "Second thoughts"
        reopened.composerState.attachments = [ownAttachment]
        reopened.discardReplyDraft()
        await waitUntil { !tracker.hasOutstandingWrites }

        // What the composer showed is gone, its own file with it.
        XCTAssertEqual(reopened.replyText, "")
        XCTAssertTrue(reopened.composerState.attachments.isEmpty)
        XCTAssertNil(AttachmentPaths.loadData(from: ownFile))
        XCTAssertNil(reopened.sendErrorAlert)
        // What a process killed now would find.
        // Revert-check: making `ChatViewModel.discardReplyDraft` call
        // `draftStore.discard` whatever `hasUnpersistedSend` says deletes the
        // stored draft and its attachment: nothing is stored here, and the
        // reply being sent has lost its file.
        let stored = try XCTUnwrap(draftStore.load(conversationID: fixture.conversation.id))
        XCTAssertEqual(stored.0.text, "Being sent")
        XCTAssertEqual(stored.1, [sentAttachment])
        XCTAssertFalse(sentAttachment.isDeleted)
        XCTAssertEqual(AttachmentPaths.loadData(from: sentFile), Data("being sent".utf8))

        coordinator.resumePersistence()
        let result = await sendTask.value
        XCTAssertNotNil(result)
        await waitUntil { !tracker.hasOutstandingWrites }
        await reopened.waitForScheduledReplyDraftSave()
        // The send's transaction removed its copy, and the discarded composer
        // saved nothing in its place.
        XCTAssertNil(try draftStore.load(conversationID: fixture.conversation.id))
        XCTAssertEqual(reopened.replyText, "")
    }

    /// Edit and resend from a composer opened while a reply of the chat is
    /// unpersisted is refused, and the failed reply stays where it is: its
    /// recovery reuses the conversation's one draft slot, which is still the
    /// reply being sent.
    func testEditFailedReply_composerOpenedDuringUnpersistedSend_isRefusedAndKeepsTheReplyBeingSent() async throws {
        let serializer = ConversationRollupMutationSerializer()
        let fixture = makeComposerSendFixture(serializer: serializer)
        let viewModel = fixture.viewModel
        let coordinator = fixture.coordinator
        let draftStore = ChatReplyDraftStore(context: fixture.context)
        // An earlier reply of this chat that was not sent, whose bubble
        // offers Edit and resend.
        let metadata = OutboundMessageRequest.ReplyMetadata(
            recipientEmails: ["friend@example.com"], fromEmail: "me@example.com", fromName: nil,
            subject: "Re: Captured Subject", threadId: "captured-thread", inReplyTo: "<captured@example.com>",
            references: [], originalMessage: nil
        )
        let service = GmailSendService(viewContext: fixture.context)
        let failed = try await service.createOptimisticMessage(
            to: metadata.recipientEmails, body: "Earlier reply", subject: metadata.subject,
            threadId: metadata.threadId,
            optimisticConversation: .existingConversation(.init(objectID: fixture.conversation.objectID)),
            replyMetadata: metadata
        )
        service.retainDefinitelyUnsentOptimisticMessage(byID: failed.optimisticMessageID, fallbackAttachmentReferences: [])

        coordinator.suspendsBeforePersistence = true
        coordinator.persistsOptimisticMessage = {
            try? draftStore.remove(conversationID: fixture.conversation.id)
        }
        viewModel.replyText = "Being sent"
        await viewModel.saveReplyDraft()
        defer { coordinator.resumePersistence() }

        let sendTask = Task { await viewModel.sendReply() }
        await waitUntil { coordinator.suspendedBeforePersistenceCount == 1 }
        viewModel.composerDidDisappear()
        await viewModel.waitForScheduledReplyDraftSave()
        let reopened = fixture.reopenChat()
        XCTAssertEqual(reopened.replyText, "")

        let edited = reopened.editFailedReply(messageObjectID: failed.optimisticMessageObjectID)

        // Revert-check: deleting the `hasUnpersistedSend` guard from
        // `ChatViewModel.editFailedReply` has `ChatReplyDraftStore.recover`
        // write "Earlier reply" over the reply being sent and delete the
        // failed bubble: true here, and "Earlier reply" stored.
        XCTAssertFalse(edited)
        XCTAssertNotNil(reopened.sendErrorAlert)
        XCTAssertEqual(reopened.replyText, "")
        XCTAssertEqual(try draftStore.load(conversationID: fixture.conversation.id)?.0.text, "Being sent")
        XCTAssertNotNil(service.fetchMessageSync(byID: failed.optimisticMessageID))

        // Once the reply being sent is durable, Edit and resend works.
        coordinator.resumePersistence()
        let result = await sendTask.value
        XCTAssertNotNil(result)
        reopened.sendErrorAlert = nil
        XCTAssertTrue(reopened.editFailedReply(messageObjectID: failed.optimisticMessageObjectID))
        XCTAssertEqual(reopened.replyText, "Earlier reply")
        XCTAssertEqual(try draftStore.load(conversationID: fixture.conversation.id)?.0.text, "Earlier reply")
        XCTAssertNil(service.fetchMessageSync(byID: failed.optimisticMessageID))
    }

    /// A second reply, sent from a composer opened while the first was
    /// unpersisted, that fails before it persists with no composer on screen,
    /// is merged into the stored draft only once the first has persisted:
    /// the first send's transaction removes the draft slot whole, and merged
    /// into it earlier the second reply went with it.
    func testSendReply_secondReplyFailsOffScreenWhileFirstIsUnpersisted_isStoredOnceTheFirstPersists() async throws {
        let serializer = ConversationRollupMutationSerializer()
        let fixture = makeComposerSendFixture(serializer: serializer)
        let first = fixture.viewModel
        let coordinator = fixture.coordinator
        let draftStore = ChatReplyDraftStore(context: fixture.context)
        let tracker = fixture.composerDirectory.draftWriteTracker
        coordinator.suspendsBeforePersistence = true
        coordinator.persistsOptimisticMessage = {
            // What the production optimistic transaction does to the slot.
            try? draftStore.remove(conversationID: fixture.conversation.id)
        }
        first.replyText = "First reply"
        await first.saveReplyDraft()
        defer { coordinator.resumePersistence() }

        let firstSend = Task { await first.sendReply() }
        await waitUntil { coordinator.suspendedBeforePersistenceCount == 1 }
        first.composerDidDisappear()
        await first.waitForScheduledReplyDraftSave()

        // Opened again, the next reply sent, and the chat left, while the
        // first is still unpersisted. Only the send then holds this view
        // model, and after it the held merge.
        let secondSend: Task<OutboundMessageResult?, Never>
        do {
            let second = fixture.reopenChat()
            second.initializeReplyingTo(lastMessage: fixture.replyTarget)
            second.replyText = "Second reply"
            secondSend = Task { await second.sendReply() }
            await waitUntil { coordinator.suspendedBeforePersistenceCount == 2 }
            second.composerDidDisappear()
            await second.waitForScheduledReplyDraftSave()
        }

        // The second fails in preflight. No composer is on screen, so it is
        // handed to the stored draft.
        coordinator.failLatestSuspendedPersistence(with: MockChatSendError.preflightFailed)
        let secondResult = await secondSend.value
        XCTAssertNil(secondResult)
        await waitUntil { !tracker.hasOutstandingWrites }
        // Revert-check: deleting the `hasUnpersistedSend(for:besides:)` hold
        // from `ChatViewModel.mergeUnsentRepliesIntoDraftWithoutCleanupInterleaving`
        // merges the second reply into the first one's stored copy here:
        // "Second reply\nFirst reply".
        XCTAssertEqual(try draftStore.load(conversationID: fixture.conversation.id)?.0.text, "First reply")

        // The first persists, and its transaction removes the slot.
        coordinator.resumePersistence()
        let firstResult = await firstSend.value
        XCTAssertNotNil(firstResult)
        await waitUntil { !tracker.hasOutstandingWrites }

        // Revert-check: the same deletion leaves nothing stored: the second
        // reply went with the slot.
        // Revert-check: emptying the loop over the composers holding unsent
        // replies in `ChatReplyComposerDirectory.endUnpersistedSend` leaves
        // nothing stored either, the second reply held for good.
        XCTAssertEqual(try draftStore.load(conversationID: fixture.conversation.id)?.0.text, "Second reply")
    }

    func testSendReply_requestAsksWhetherAnotherReplyOfTheChatIsUnpersisted_leavingOutItsOwn() async throws {
        let fixture = makeComposerSendFixture(serializer: ConversationRollupMutationSerializer())
        let first = fixture.viewModel
        let coordinator = fixture.coordinator
        coordinator.suspendsBeforePersistence = true
        defer { coordinator.resumePersistence() }
        first.replyText = "First reply"

        let firstSend = Task { await first.sendReply() }
        await waitUntil { coordinator.suspendedBeforePersistenceCount == 1 }
        let firstAsks = try XCTUnwrap(storedDraftIsHeld(of: coordinator.requests.first))
        // Revert-check: asking `hasUnpersistedSend(for:)` in
        // `ChatViewModel.sendReply`'s `storedDraftIsHeld`, without
        // `besides:`, counts the reply's own send: a rollback of it alone
        // would keep a "Not sent" bubble where its composer is handed the
        // reply too.
        XCTAssertFalse(firstAsks())

        first.composerDidDisappear()
        await first.waitForScheduledReplyDraftSave()
        let second = fixture.reopenChat()
        second.initializeReplyingTo(lastMessage: fixture.replyTarget)
        second.replyText = "Second reply"
        let secondSend = Task { await second.sendReply() }
        await waitUntil { coordinator.suspendedBeforePersistenceCount == 2 }
        let secondAsks = try XCTUnwrap(storedDraftIsHeld(of: coordinator.requests.last))

        // Each send's transaction would remove the stored draft a rollback of
        // the other wrote.
        // Revert-check: dropping `storedDraftIsHeld:` from the request
        // `ChatViewModel.sendReply` builds (so it answers no) fails both.
        XCTAssertTrue(firstAsks())
        XCTAssertTrue(secondAsks())

        coordinator.resumePersistence()
        _ = await firstSend.value
        _ = await secondSend.value
        XCTAssertFalse(firstAsks())
        XCTAssertFalse(secondAsks())
    }

    private func storedDraftIsHeld(
        of request: OutboundMessageRequest?
    ) -> (@MainActor @Sendable () -> Bool)? {
        guard case .reply(let reply)? = request else { return nil }
        return reply.storedDraftIsHeld
    }

    // MARK: - Archive / Report Spam during a reply send

    /// A chat whose Archive and Report Spam run through a real `MessageActions`
    /// on a main-queue test context (see the type comment) and queue into a
    /// `MockPendingActionsManager`, and whose sends go to the mock coordinator.
    private func makeConversationExitFixture() throws -> (
        coordinator: MockChatOutboundMessageCoordinator,
        pendingActionsManager: MockPendingActionsManager,
        conversation: Conversation,
        viewModel: ChatViewModel,
        reopenChat: () -> ChatViewModel
    ) {
        let stack = TestCoreDataStack()
        let messageActionsStack = MainQueueMessageActionsCoreDataStack(wrapping: stack)
        let context: NSManagedObjectContext = messageActionsStack.viewContext
        let pendingActionsManager = MockPendingActionsManager()
        let messageActions = MessageActions(
            coreDataStack: messageActionsStack,
            pendingActionsManager: pendingActionsManager,
            syncRunCoordinator: SyncRunCoordinator()
        )
        let coordinator = MockChatOutboundMessageCoordinator()
        let baseDependencies = makeDependencies(
            authSession: makeTestAuthSession(userEmail: "me@example.com")
        ).makeChatDependencies()
        let chatDependencies = ChatDependencies(
            session: baseDependencies.session,
            content: baseDependencies.content,
            messaging: ChatMessagingDependencies(
                messageActions: messageActions,
                outboundMessageCoordinator: coordinator,
                outboundAttachmentContextBuilder: baseDependencies.messaging.outboundAttachmentContextBuilder,
                outboundReplyContextBuilder: baseDependencies.messaging.outboundReplyContextBuilder,
                composeForwardModeContextBuilder: baseDependencies.messaging.composeForwardModeContextBuilder
            ),
            contacts: baseDependencies.contacts,
            storage: ChatStorageDependencies(
                viewContext: context,
                makeBackgroundContext: { stack.newBackgroundContext() }
            ),
            fullEmailOpener: baseDependencies.fullEmailOpener
        )
        let conversation = ConversationBuilder()
            .withDisplayName("Exit Thread")
            .visible()
            .recentlyActive()
            .build(in: context)
        let inboxLabel = LabelBuilder().inbox().build(in: context)
        let inbound = MessageBuilder()
            .withId("exit-inbound-\(UUID().uuidString)")
            .withSubject("Plans")
            .hoursAgo(1)
            .inConversation(conversation)
            .build(in: context)
        inbound.addToLabels(inboxLabel)
        try context.save()
        // Per fixture, so no other test's view model can own this chat.
        let composerDirectory = ChatReplyComposerDirectory()
        let makeViewModel = {
            ChatViewModel(
                conversation: conversation,
                chatDependencies: chatDependencies,
                composerDirectory: composerDirectory
            )
        }
        let viewModel = makeViewModel()
        viewModel.replyingTo = inbound
        return (coordinator, pendingActionsManager, conversation, viewModel, makeViewModel)
    }

    func testConversationExitAction_noReplySending_runsAndDismissesAtOnce() async throws {
        let fixture = try makeConversationExitFixture()
        var dismissCount = 0

        fixture.viewModel.performConversationExitAction(.archive) { dismissCount += 1 }

        XCTAssertEqual(dismissCount, 1)
        await fixture.viewModel.waitForConversationExitActions()
        let queued = await fixture.pendingActionsManager.queuedConversationActions
        XCTAssertEqual(queued.map { $0.type }, [.archiveConversation])
        // The archive saves on a background context, and this stack's view
        // context does not merge saves by itself.
        fixture.conversation.managedObjectContext?.refreshAllObjects()
        XCTAssertNotNil(fixture.conversation.archivedAt)
    }

    /// The menu stays enabled while a reply goes from tap to optimistic
    /// persistence; Archive tapped then used to return early with no effect.
    func testConversationExitAction_tappedBeforeOptimisticPersistence_runsAndDismissesOncePersisted() async throws {
        let fixture = try makeConversationExitFixture()
        let viewModel = fixture.viewModel
        let coordinator = fixture.coordinator
        coordinator.suspendsBeforePersistence = true
        defer { coordinator.resumePersistence() }
        viewModel.replyText = "Sending, then archiving"
        var dismissCount = 0

        let sendTask = Task { await viewModel.sendReply() }
        await waitUntil { coordinator.suspendedBeforePersistenceCount == 1 }

        viewModel.performConversationExitAction(.archive) { dismissCount += 1 }

        // Revert-check: returning `.performNow` regardless of `isSending` in
        // `ChatConversationExitActionPolicy.tapDecision` archives and
        // dismisses here, while the reply has no durable owner.
        await viewModel.waitForConversationExitActions()
        XCTAssertEqual(dismissCount, 0)
        XCTAssertNil(fixture.conversation.archivedAt)
        let queuedDuringSend = await fixture.pendingActionsManager.queuedConversationActions
        XCTAssertTrue(queuedDuringSend.isEmpty)

        coordinator.resumePersistence()
        let result = await sendTask.value

        XCTAssertNotNil(result)
        // Revert-check: deleting `settleDeferredConversationExitAction(after:
        // .replyPersisted)` from `sendReply`'s persistence callback leaves the
        // tap unanswered, as the old action-time guard did.
        XCTAssertEqual(dismissCount, 1)
        await viewModel.waitForConversationExitActions()
        let queued = await fixture.pendingActionsManager.queuedConversationActions
        XCTAssertEqual(queued.map { $0.type }, [.archiveConversation])
        // The archive saves on a background context, and this stack's view
        // context does not merge saves by itself.
        fixture.conversation.managedObjectContext?.refreshAllObjects()
        XCTAssertNotNil(fixture.conversation.archivedAt)
    }

    func testConversationExitAction_tappedTwiceBeforePersistence_runsOnlyTheLatestChoice() async throws {
        let fixture = try makeConversationExitFixture()
        let viewModel = fixture.viewModel
        let coordinator = fixture.coordinator
        coordinator.suspendsBeforePersistence = true
        defer { coordinator.resumePersistence() }
        viewModel.replyText = "Sending, then reporting"
        var dismissals: [String] = []

        let sendTask = Task { await viewModel.sendReply() }
        await waitUntil { coordinator.suspendedBeforePersistenceCount == 1 }
        viewModel.performConversationExitAction(.archive) { dismissals.append("archive") }
        viewModel.performConversationExitAction(.reportSpam) { dismissals.append("reportSpam") }

        coordinator.resumePersistence()
        _ = await sendTask.value
        await viewModel.waitForConversationExitActions()

        XCTAssertEqual(dismissals, ["reportSpam"])
        let queued = await fixture.pendingActionsManager.queuedConversationActions
        XCTAssertEqual(queued.map { $0.type }, [.reportSpam])
    }

    /// A failure before persistence hands the reply back with an alert.
    /// Archiving and dismissing then would take the alert away and bury the
    /// unsent reply as a draft in an archived conversation.
    func testConversationExitAction_tappedBeforeReplyFails_isDroppedAndReplyStaysInComposer() async throws {
        let fixture = try makeConversationExitFixture()
        let viewModel = fixture.viewModel
        let coordinator = fixture.coordinator
        coordinator.suspendsBeforePersistence = true
        coordinator.sendErrorBeforePersistence = MockChatSendError.preflightFailed
        defer { coordinator.resumePersistence() }
        viewModel.replyText = "Will not send"
        var dismissCount = 0

        let sendTask = Task { await viewModel.sendReply() }
        await waitUntil { coordinator.suspendedBeforePersistenceCount == 1 }
        viewModel.performConversationExitAction(.archive) { dismissCount += 1 }

        coordinator.resumePersistence()
        let result = await sendTask.value
        await viewModel.waitForConversationExitActions()

        XCTAssertNil(result)
        // Revert-check: deleting the `release == .replyPersisted` guard from
        // `ChatConversationExitActionPolicy.releaseDecision` archives and
        // dismisses over the restored reply.
        XCTAssertEqual(dismissCount, 0)
        XCTAssertNil(fixture.conversation.archivedAt)
        let queued = await fixture.pendingActionsManager.queuedConversationActions
        XCTAssertTrue(queued.isEmpty)
        XCTAssertEqual(viewModel.replyText, "Will not send")
        XCTAssertNotNil(viewModel.sendErrorAlert)
    }

    /// The user tapped Report Spam and then swiped back before persistence:
    /// the report still lands, and there is no screen left to dismiss.
    func testConversationExitAction_chatLeftBeforePersistence_runsWithoutDismissing() async throws {
        let fixture = try makeConversationExitFixture()
        let viewModel = fixture.viewModel
        let coordinator = fixture.coordinator
        coordinator.suspendsBeforePersistence = true
        defer { coordinator.resumePersistence() }
        viewModel.replyText = "Sending, then reporting"
        var dismissCount = 0

        let sendTask = Task { await viewModel.sendReply() }
        await waitUntil { coordinator.suspendedBeforePersistenceCount == 1 }
        viewModel.performConversationExitAction(.reportSpam) { dismissCount += 1 }
        viewModel.composerDidDisappear()

        coordinator.resumePersistence()
        _ = await sendTask.value
        await viewModel.waitForConversationExitActions()

        // Revert-check: answering `.onScreen` from
        // `ChatViewModel.conversationExitPresentation` regardless of
        // `isComposerPresented` dismisses a screen that is already gone.
        XCTAssertEqual(dismissCount, 0)
        let queued = await fixture.pendingActionsManager.queuedConversationActions
        XCTAssertEqual(queued.map { $0.type }, [.reportSpam])
    }

    /// Left and opened again before persistence: the reopened chat is the
    /// user's newer choice, so the earlier Archive does not yank it.
    func testConversationExitAction_chatReopenedBeforePersistence_isDropped() async throws {
        let fixture = try makeConversationExitFixture()
        let viewModel = fixture.viewModel
        let coordinator = fixture.coordinator
        coordinator.suspendsBeforePersistence = true
        defer { coordinator.resumePersistence() }
        viewModel.replyText = "Sending, then archiving"
        var dismissCount = 0

        let sendTask = Task { await viewModel.sendReply() }
        await waitUntil { coordinator.suspendedBeforePersistenceCount == 1 }
        viewModel.performConversationExitAction(.archive) { dismissCount += 1 }
        viewModel.composerDidDisappear()
        let reopened = fixture.reopenChat()

        coordinator.resumePersistence()
        _ = await sendTask.value
        await viewModel.waitForConversationExitActions()

        // Revert-check: answering `.left` from
        // `ChatViewModel.conversationExitPresentation` whenever this screen
        // is not presented archives the conversation under the reopened chat.
        XCTAssertEqual(dismissCount, 0)
        XCTAssertNil(fixture.conversation.archivedAt)
        let queued = await fixture.pendingActionsManager.queuedConversationActions
        XCTAssertTrue(queued.isEmpty)
        withExtendedLifetime(reopened) {}
    }

    /// The user's own message as sync persists it: its Gmail id differs from
    /// the optimistic id its Message-ID encodes, so unlike a row awaiting its
    /// echo it resolves `.none` and is a valid reply target.
    private func makeSyncedOwnEcho(
        subject: String,
        hoursAgo: Int,
        in conversation: Conversation,
        context: NSManagedObjectContext
    ) -> Message {
        let echo = MessageBuilder().withSubject(subject)
            .withSender(email: "me@example.com").fromMe().hoursAgo(hoursAgo)
            .inConversation(conversation).build(in: context)
        echo.messageId = MimeBuilder.messageId(forOptimisticMessageID: UUID().uuidString)
        XCTAssertNil(OutboundSendDeliveryState.localOptimisticMessageID(for: echo))
        XCTAssertEqual(OutboundSendDeliveryState.resolve(for: echo), .none)
        return echo
    }

    private func makeListReplyFixture() throws -> (
        dependencies: Dependencies,
        coordinator: MockChatOutboundMessageCoordinator,
        viewModel: ChatViewModel,
        selected: Message,
        newest: Message
    ) {
        let coordinator = MockChatOutboundMessageCoordinator()
        let tokenManager = MockTokenManager()
        let dependencies = Dependencies(
            authSession: makeTestAuthSession(userEmail: "me@example.com"),
            tokenManager: tokenManager,
            gmailAPIClient: GmailAPIClient(tokenManager: tokenManager),
            outboundMessageCoordinator: coordinator
        )
        let context = dependencies.viewContext
        let conversation = ConversationBuilder().asList().withListId("list.example.com")
            .visible().recentlyActive().build(in: context)
        let selected = MessageBuilder().withThreadId("selected-thread")
            .withSubject("Selected subject").withListId("list.example.com")
            .withSender(email: "selected-author@example.com").hoursAgo(1)
            .inConversation(conversation).build(in: context)
        selected.replyTo = "selected-replies@example.com"
        selected.messageId = "<selected@example.com>"
        selected.references = "<older@example.com>"
        let newest = MessageBuilder().withThreadId("newest-thread")
            .withSubject("New subject").withListId("list.example.com")
            .withSender(email: "newest-author@example.com").withBody("New message body")
            .inConversation(conversation).build(in: context)
        newest.replyTo = "newest-replies@example.com"
        try context.obtainPermanentIDs(for: [conversation, selected, newest])
        return (
            dependencies,
            coordinator,
            ChatViewModel(conversation: conversation, chatDependencies: dependencies.makeChatDependencies()),
            selected,
            newest
        )
    }

    // MARK: - Quit-time draft flush (Mac)

    // HONEST SCOPE: the quit itself (`MacAppDelegate.applicationShouldTerminate`)
    // is not run: no Mac app may be launched here. These pin the two halves it
    // calls, the flush and the count it then waits on.
    func testReplyDraft_flushedForTermination_savesTextTypedWithinTheDebounce() async throws {
        let fixture = makeReopenableChatFixture()
        let viewModel = fixture.openChat()
        let tracker = fixture.composerDirectory.draftWriteTracker
        // Typed, then Cmd-Q before the 350 ms debounce has handed it to a save.
        viewModel.replyText = "Typed just before Cmd-Q"
        XCTAssertFalse(tracker.hasOutstandingWrites)

        fixture.composerDirectory.flushPresentedDraftsForTermination()

        // Revert-check: emptying `ChatReplyComposerDirectory.flushPresentedDraftsForTermination`
        // starts no save, so the quit has nothing to wait for and nothing is
        // stored. Deleting the `beginWrite()` from `ChatViewModel.startReplyDraftSave`
        // makes this false while the save has still to run.
        XCTAssertTrue(tracker.hasOutstandingWrites)
        await waitUntil { !tracker.hasOutstandingWrites }
        // The debounce cannot have made this save: with the flush reverted
        // there is no suspension between the keystroke and this read.
        XCTAssertEqual(
            try fixture.draftStore.load(conversationID: fixture.conversation.id)?.0.text,
            "Typed just before Cmd-Q"
        )
    }

    func testReplyDraft_flushedForTermination_composerOpenedEmptyDuringUnpersistedSend_keepsTheStoredReply() async throws {
        let fixture = makeComposerSendFixture()
        let viewModel = fixture.viewModel
        let coordinator = fixture.coordinator
        let draftStore = ChatReplyDraftStore(context: fixture.context)
        let tracker = fixture.composerDirectory.draftWriteTracker
        coordinator.suspendsBeforePersistence = true
        // The debounced autosave stored the reply before the tap.
        viewModel.replyText = "Being sent at quit"
        await viewModel.saveReplyDraft()
        defer { coordinator.resumePersistence() }

        let sendTask = Task { await viewModel.sendReply() }
        await waitUntil { coordinator.suspendedBeforePersistenceCount == 1 }
        // Another chat and back while the optimistic message is not durable
        // yet: the new composer starts empty (`hasUnpersistedSend`), and
        // nothing is typed into it before the quit.
        viewModel.composerDidDisappear()
        await viewModel.waitForScheduledReplyDraftSave()
        let reopened = fixture.reopenChat()
        XCTAssertEqual(reopened.replyText, "")

        // The reopened composer is never loaded, so no automatic reply target
        // is set in it, and nothing asks it for a save. What keeps the stored
        // copy through the composer's own saves is that they are held while
        // the send is unpersisted (`testReplyDraft_chatReopenedAndLoadedDuringUnpersistedSend_keepsTheStoredReplyThroughEverySave`).
        // This pins that the flush adds no save the composer did not owe.
        XCTAssertFalse(tracker.hasOutstandingWrites)
        fixture.composerDirectory.flushPresentedDraftsForTermination()

        // Revert-check: replacing the condition after `!replyDraftSaveIsOwed`
        // in `ChatViewModel.saveReplyDraftChangeForTermination` with `true`
        // has the quit start a save of the empty composer, a save nothing in
        // the composer asked for. (It writes nothing now: the send holds it.)
        XCTAssertFalse(tracker.hasOutstandingWrites)
        await waitUntil { !tracker.hasOutstandingWrites }
        XCTAssertEqual(try draftStore.load(conversationID: fixture.conversation.id)?.0.text, "Being sent at quit")

        coordinator.resumePersistence()
        _ = await sendTask.value
    }

    func testReplyDraft_flushedForTermination_fileFinishedImportingSinceTheLastSave_savesIt() async throws {
        let fixture = makeReopenableChatFixture()
        let viewModel = fixture.openChat()
        let tracker = fixture.composerDirectory.draftWriteTracker
        // A document import put its placeholder in the composer, and a save
        // read it, leaving the unfinished file out as every save does.
        let attachmentID = "local_composer-\(UUID().uuidString)"
        let importing = AttachmentBuilder()
            .withId(attachmentID)
            .withFilename("report.pdf")
            .build(in: fixture.context)
        viewModel.replyText = "The report, and the slides next"
        viewModel.composerState.attachments = [importing]
        viewModel.composerState.isProcessingAttachments = true
        await viewModel.saveReplyDraft()
        XCTAssertEqual(try fixture.draftStore.load(conversationID: fixture.conversation.id)?.1, [])
        // The importer finishes the file in place while the next one is still
        // importing, and the composer publishes nothing
        // (`DocumentAttachmentImporter`).
        importing.localURL = AttachmentPaths.originalPath(idOrUUID: attachmentID, ext: "pdf")

        fixture.composerDirectory.flushPresentedDraftsForTermination()

        // Revert-check: dropping `|| composerState.isProcessingAttachments`
        // from the guard in `ChatViewModel.saveReplyDraftChangeForTermination`
        // starts no save, and the finished file is in no draft after the quit.
        XCTAssertTrue(tracker.hasOutstandingWrites)
        await waitUntil { !tracker.hasOutstandingWrites }
        XCTAssertEqual(try fixture.draftStore.load(conversationID: fixture.conversation.id)?.1, [importing])
    }

    func testReplyDraft_flushedForTermination_saveThatReadTheComposerAndThrew_isMadeAgain() async throws {
        let fixture = makeReopenableChatFixture()
        try fixture.context.save()
        let viewModel = fixture.openChat()
        let tracker = fixture.composerDirectory.draftWriteTracker
        viewModel.replyText = "Not stored yet"
        // The save reads the composer and throws. Here the conversation is
        // deleted under it; any error the write throws ends the same way.
        fixture.context.delete(fixture.conversation)
        await viewModel.saveReplyDraft()
        XCTAssertEqual(
            viewModel.sendErrorAlert?.title,
            "Couldn’t Save Draft",
            "The save must have failed, or this is not the case under test"
        )
        // What made it fail has passed.
        fixture.context.rollback()

        fixture.composerDirectory.flushPresentedDraftsForTermination()

        // Revert-check: dropping `composerChangedSinceDraftRead = true` from
        // the `catch` in `ChatViewModel.saveReplyDraftWithoutCleanupInterleaving`
        // starts no save, and the quit leaves with the text in no draft.
        XCTAssertTrue(tracker.hasOutstandingWrites)
        await waitUntil { !tracker.hasOutstandingWrites }
        XCTAssertEqual(
            try fixture.draftStore.load(conversationID: fixture.conversation.id)?.0.text,
            "Not stored yet"
        )
    }

    func testReplyDraft_saveWaitingBehindTheCleanupGate_countsUntilItsTaskReturnsEvenWhenReplaced() async throws {
        let serializer = ConversationRollupMutationSerializer()
        let fixture = makeReopenableChatFixture(serializer: serializer)
        let viewModel = fixture.openChat()
        let tracker = fixture.composerDirectory.draftWriteTracker

        // Something holds the queue every draft write waits in, as a sync's
        // cleanup pass does.
        let (queueHeld, queueHeldContinuation) = AsyncStream<Void>.makeStream()
        let (queueRelease, queueReleaseContinuation) = AsyncStream<Void>.makeStream()
        defer { queueReleaseContinuation.finish() }
        let queueHolder = Task {
            await serializer.performCleanupSensitiveMutation {
                queueHeldContinuation.finish()
                for await _ in queueRelease {}
            }
        }
        for await _ in queueHeld {}

        viewModel.replyText = "First words"
        // As the debounce does.
        viewModel.scheduleReplyDraftSave()
        XCTAssertEqual(tracker.outstandingWriteCount, 1)

        // The quit, with that save still waiting to read the composer.
        viewModel.replyText = "First words, then more"
        fixture.composerDirectory.flushPresentedDraftsForTermination()
        // Revert-check: dropping `!replyDraftSaveIsOwed` from the guard in
        // `ChatViewModel.saveReplyDraftChangeForTermination` replaces the
        // waiting save with a new one at the back of the queue: two writes.
        XCTAssertEqual(tracker.outstandingWriteCount, 1)

        // A later request replaces the waiting one, which stays counted until
        // its turn comes and it throws its cancellation.
        viewModel.scheduleReplyDraftSave()
        XCTAssertEqual(tracker.outstandingWriteCount, 2)

        queueReleaseContinuation.finish()
        await queueHolder.value
        // Revert-check: ending the write in `ChatViewModel.startReplyDraftSave`'s
        // task only when that task was not cancelled leaves the replaced save
        // counted for good, and every quit would wait out its deadline.
        await waitUntil { !tracker.hasOutstandingWrites }
        XCTAssertEqual(
            try fixture.draftStore.load(conversationID: fixture.conversation.id)?.0.text,
            "First words, then more"
        )
    }

    func testReplyDraft_unsentReplyMergedWithNoComposerOnScreen_countsUntilTheMergeRuns() async throws {
        let serializer = ConversationRollupMutationSerializer()
        let fixture = makeComposerSendFixture(serializer: serializer)
        let viewModel = fixture.viewModel
        let coordinator = fixture.coordinator
        let draftStore = ChatReplyDraftStore(context: fixture.context)
        let tracker = fixture.composerDirectory.draftWriteTracker
        coordinator.suspendsBeforePersistence = true
        coordinator.sendErrorBeforePersistence = MockChatSendError.preflightFailed
        viewModel.replyText = "Not sent, chat left"
        defer { coordinator.resumePersistence() }

        let sendTask = Task { await viewModel.sendReply() }
        await waitUntil { coordinator.suspendedBeforePersistenceCount == 1 }
        // The chat is left while the send waits; its disappearance save
        // (which writes nothing while the composer is sending) has run.
        viewModel.composerDidDisappear()
        await viewModel.waitForScheduledReplyDraftSave()
        XCTAssertFalse(tracker.hasOutstandingWrites)

        let (queueHeld, queueHeldContinuation) = AsyncStream<Void>.makeStream()
        let (queueRelease, queueReleaseContinuation) = AsyncStream<Void>.makeStream()
        defer { queueReleaseContinuation.finish() }
        let queueHolder = Task {
            await serializer.performCleanupSensitiveMutation {
                queueHeldContinuation.finish()
                for await _ in queueRelease {}
            }
        }
        for await _ in queueHeld {}

        // The send fails with no composer on screen: the reply is merged into
        // the stored draft, behind the held queue.
        coordinator.resumePersistence()
        _ = await sendTask.value

        // Revert-check: deleting the `beginWrite()` from
        // `ChatViewModel.handOffUnsentReply` leaves the merge uncounted, and a
        // quit now would not wait for it.
        XCTAssertTrue(tracker.hasOutstandingWrites)

        queueReleaseContinuation.finish()
        await queueHolder.value
        await waitUntil { !tracker.hasOutstandingWrites }
        XCTAssertEqual(try draftStore.load(conversationID: fixture.conversation.id)?.0.text, "Not sent, chat left")
    }

    /// Polls `condition` until it holds or `timeout` elapses. The condition is
    /// checked before the deadline on every pass, so a main-thread stall longer
    /// than the timeout cannot fail a condition that came true during the stall.
    private func waitUntil(
        timeout: TimeInterval = 2.0,
        pollIntervalNanoseconds: UInt64 = 20_000_000,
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
}

@MainActor
private final class MockChatOutboundMessageCoordinator: OutboundMessageCoordinating {
    private let coreDataStack: TestCoreDataStack
    private(set) var lastRequest: OutboundMessageRequest?
    private(set) var requests: [OutboundMessageRequest] = []
    /// Thrown after `onOptimisticMessagePersisted`: the production
    /// coordinator throws there only after rolling the optimistic graph back.
    var sendError: Error?
    /// Thrown before `onOptimisticMessagePersisted` (metadata, optimistic
    /// creation or a refused reservation).
    var sendErrorBeforePersistence: Error?
    var sendResult: OutboundMessageResult?
    /// Suspends after `onOptimisticMessagePersisted`, until `resumeSend()`.
    var suspendsSend = false
    /// Suspends before `onOptimisticMessagePersisted`, until
    /// `resumePersistence()`.
    var suspendsBeforePersistence = false
    /// Runs where the production optimistic transaction removes the stored
    /// `ChatReplyDraft`, just before `onOptimisticMessagePersisted`.
    var persistsOptimisticMessage: (@MainActor () -> Void)?
    private var sendContinuations: [CheckedContinuation<Void, Never>] = []
    /// Each resumed with the error that send then throws before persistence,
    /// or nil to go on as `sendErrorBeforePersistence` says.
    private var persistenceContinuations: [CheckedContinuation<Error?, Never>] = []

    init() {
        let coreDataStack = TestCoreDataStack()
        self.coreDataStack = coreDataStack
        // Main-queue context: this initializer runs on the main actor and
        // inserts directly, which is off-queue on the stack's private-queue
        // viewContext.
        let viewContext = coreDataStack.makeMainQueueViewContext()
        let message = viewContext.insertTestObject(Message.self)
        message.id = "optimistic-1"
        try! viewContext.obtainPermanentIDs(for: [message])
        self.sendResult = .init(
            optimisticMessageID: message.id,
            optimisticMessageObjectID: message.objectID,
            conversationReference: ConversationReference(
                persistentStoreURI: URL(string: "x-coredata://conversation/123")!
            )
        )
    }

    func send(
        preparing requestBuilder: @escaping @MainActor () async throws -> OutboundMessageRequest,
        reconciliationHooks: OutboundMessageReconciliationHooks,
        onOptimisticMessagePersisted: (@MainActor (OutboundMessageResult) -> Void)?
    ) async throws -> OutboundMessageResult? {
        let request = try await requestBuilder()
        lastRequest = request
        requests.append(request)
        if suspendsBeforePersistence {
            let resumedWithError = await withCheckedContinuation { continuation in
                persistenceContinuations.append(continuation)
            }
            if let resumedWithError {
                throw resumedWithError
            }
        }
        if let sendErrorBeforePersistence {
            throw sendErrorBeforePersistence
        }
        if let sendResult {
            persistsOptimisticMessage?()
            onOptimisticMessagePersisted?(sendResult)
        }
        if suspendsSend {
            await withCheckedContinuation { continuation in
                sendContinuations.append(continuation)
            }
        }
        if let sendError {
            throw sendError
        }
        return sendResult
    }

    var suspendedBeforePersistenceCount: Int {
        persistenceContinuations.count
    }

    func resumePersistence() {
        let continuations = persistenceContinuations
        persistenceContinuations.removeAll()
        continuations.forEach { $0.resume(returning: nil) }
    }

    /// Lets only the send suspended last go on, failing with `error` before
    /// its optimistic message persists, while the others stay suspended.
    func failLatestSuspendedPersistence(with error: Error) {
        guard !persistenceContinuations.isEmpty else { return }
        persistenceContinuations.removeLast().resume(returning: error)
    }

    func resumeSend() {
        let continuations = sendContinuations
        sendContinuations.removeAll()
        continuations.forEach { $0.resume() }
    }
}

private enum MockChatSendError: Error {
    case preflightFailed
}

/// What a forward asked to download, in order.
@MainActor
private final class ForwardDownloadRequests {
    var ids: [String] = []
}

@MainActor
private final class ForwardParkedDownloads {
    var ids: [String] = []
    var continuations: [CheckedContinuation<Void, Never>] = []
    var released = false
}

private actor TimedForwardTransfers {
    private var active = 0
    private(set) var peak = 0

    func fetch() async throws -> Data {
        active += 1
        peak = max(peak, active)
        defer { active -= 1 }
        try await Task.sleep(for: .milliseconds(107))
        return Data(repeating: 0x61, count: 5_120)
    }
}

private actor ForwardTransferGate {
    var released = false
    var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        if !released { await withCheckedContinuation { continuation = $0 } }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private actor ForwardRecoveryResponse {
    private(set) var message: GmailMessage

    init(_ message: GmailMessage) {
        self.message = message
    }

    func replace(with replacement: GmailMessage) {
        message = replacement
    }
}
