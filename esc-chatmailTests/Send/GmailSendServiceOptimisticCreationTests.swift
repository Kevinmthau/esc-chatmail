import XCTest
import CoreData
@testable import esc_chatmail

/// Every fixture, save, reset, and assertion goes through the suite's
/// `viewContext`, a main-queue context from
/// `TestCoreDataStack.makeMainQueueViewContext()`, never
/// `coreDataStack.viewContext`, which is private-queue. `GmailSendService` and
/// `OutboundAttachmentContextBuilder` are `@MainActor` and fetch, save, and
/// obtain permanent IDs on their context directly, which is on-queue only for a
/// main-queue context. See that helper for what the private-queue shape races.
/// `MutationRecordPersistenceFailingContext` is already main-queue; its test
/// builds it on the same coordinator.
///
/// HONEST SCOPE: no test here can reproduce that race on demand. With
/// `-com.apple.CoreData.ConcurrencyDebug 1` the old shape traps and this shape
/// runs clean.
@MainActor
final class GmailSendServiceOptimisticCreationTests: XCTestCase {
    private var coreDataStack: TestCoreDataStack!
    private var viewContext: NSManagedObjectContext!
    private var sendService: GmailSendService!

    override func setUp() {
        super.setUp()
        coreDataStack = TestCoreDataStack()
        viewContext = coreDataStack.makeMainQueueViewContext()
        sendService = GmailSendService(viewContext: viewContext)
    }

    override func tearDown() {
        viewContext?.reset()
        sendService = nil
        viewContext = nil
        coreDataStack = nil
        super.tearDown()
    }

    func testCreateOptimisticMessage_newConversationPersistsDurablyWithStableIDs() async throws {
        let context: NSManagedObjectContext = viewContext
        let attachmentBuilder = OutboundAttachmentContextBuilder(viewContext: context)
        let attachment = AttachmentBuilder()
            .withId("local_attachment_1")
            .asImage()
            .queued()
            .withLocalURL("Attachments/photo.jpg")
            .withPreviewURL("Previews/photo.jpg")
            .build(in: context)

        let handle = try await sendService.createOptimisticMessage(
            to: ["friend@example.com"],
            body: "hello",
            subject: "Subject",
            attachments: try attachmentBuilder.buildSendAttachments(from: [attachment]),
            optimisticConversation: .participantHash(
                calculateParticipantHash(from: [normalizedEmail("friend@example.com")])
            )
        )

        XCTAssertFalse(context.hasChanges, "The optimistic graph and recovery record must be durable together.")
        let fetched = try XCTUnwrap(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        XCTAssertFalse(fetched.objectID.isTemporaryID)
        XCTAssertEqual(handle.optimisticMessageObjectID, fetched.objectID)

        let conversation = try XCTUnwrap(fetched.conversation)
        XCTAssertFalse(conversation.objectID.isTemporaryID)
        XCTAssertEqual(handle.conversationReference, ConversationReference(objectID: conversation.objectID))

        XCTAssertEqual(fetched.attachmentsArray.compactMap(\.id), ["local_attachment_1"])

        viewContext.reset()
        let durableMessage = try XCTUnwrap(
            sendService.fetchMessageSync(byID: handle.optimisticMessageID)
        )
        XCTAssertEqual(durableMessage.bodyText, "hello")
        XCTAssertEqual(durableMessage.subject, "Subject")
        XCTAssertEqual(durableMessage.attachmentsArray.compactMap(\.id), ["local_attachment_1"])
        XCTAssertEqual(try optimisticMutationRecordCount(in: context), 1)
    }

    /// A send leaves no Person in the view context's `PersonFactory` cache, which held the
    /// user's own Person and the recipients strongly for the process, so every merged save
    /// that touched them refreshed them on the main thread (architecture review 2026-11,
    /// gap-change-propagation-pipeline#1). It is dropped whether the send succeeds or fails.
    // Revert-check: the `defer { PersonFactory.resetCache(in: viewContext) }` in
    // `GmailSendService.createOptimisticMessageWithoutCleanupInterleaving` (each send leaves
    // the Persons it wired cached: here the recipient, the suite's session having no sender).
    ///
    /// Both sends take today's view-context path, which this is about: a send the off-main
    /// writer makes caches its Persons in the writer's own context, dropped with it
    /// (`GmailSendService.buildOptimisticGraph`).
    func testCreateOptimisticMessage_leavesNoPersonInTheViewContextsFactoryCache() async throws {
        // Fails its save once it has obtained permanent IDs, after the graph is built.
        let failingContext = MutationRecordPersistenceFailingContext(concurrencyType: .mainQueueConcurrencyType)
        failingContext.persistentStoreCoordinator = coreDataStack.persistentContainer.persistentStoreCoordinator
        failingContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        let failingService = GmailSendService(viewContext: failingContext, optimisticWriteRoute: { _ in .viewContext })
        let sendService = GmailSendService(viewContext: viewContext, optimisticWriteRoute: { _ in .viewContext })
        let anchor: OptimisticConversationReference = .participantHash(
            calculateParticipantHash(from: [normalizedEmail("friend@example.com")])
        )

        _ = try await sendService.createOptimisticMessage(
            to: ["friend@example.com"],
            body: "hello",
            optimisticConversation: anchor
        )
        do {
            _ = try await failingService.createOptimisticMessage(
                to: ["friend@example.com"],
                body: "hello again",
                optimisticConversation: anchor
            )
            XCTFail("Precondition: the second send's save fails")
        } catch {}

        XCTAssertEqual(PersonFactory.cachedPersonCount(in: viewContext), 0, "after a send")
        XCTAssertEqual(PersonFactory.cachedPersonCount(in: failingContext), 0, "after a failed send")
    }

    func testCreateOptimisticMessage_preservesRecipientMailboxBeforeSync() async throws {
        let recipients = ["my.name+tag@gmail.com", "Other <other@example.com>"]
        let handle = try await sendService.createOptimisticMessage(
            to: recipients,
            body: "hello",
            optimisticConversation: .participantHash(
                calculateParticipantHash(from: recipients.map(normalizedEmail))
            )
        )

        viewContext.reset()
        let message = try XCTUnwrap(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        XCTAssertEqual(message.rawToHeader, recipients.joined(separator: ", "))
        XCTAssertEqual(message.rawCcHeader, "")
        XCTAssertTrue(message.participants?.contains { $0.person?.email == "myname@gmail.com" } == true)
    }

    func testCreateOptimisticMessage_mirrorsSessionSenderIdentityByDefault() async throws {
        let authSession = makeTestAuthSession(
            userEmail: "me@example.com",
            userName: "Me Example"
        )
        let sendService = GmailSendService(
            viewContext: viewContext,
            authSession: authSession
        )

        let handle = try await sendService.createOptimisticMessage(
            to: ["friend@example.com"],
            body: "hello",
            optimisticConversation: .participantHash(
                calculateParticipantHash(from: [normalizedEmail("friend@example.com")])
            )
        )

        let message = try XCTUnwrap(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        XCTAssertEqual(message.senderEmail, "me@example.com")
        XCTAssertEqual(message.senderName, "Me Example")
    }

    func testCreateOptimisticMessage_prefersExplicitSenderIdentityOverSession() async throws {
        let authSession = makeTestAuthSession(
            userEmail: "me@example.com",
            userName: "Me Example"
        )
        let sendService = GmailSendService(
            viewContext: viewContext,
            authSession: authSession
        )

        let handle = try await sendService.createOptimisticMessage(
            to: ["friend@example.com"],
            body: "hello",
            senderEmail: "alias@example.com",
            senderName: "Alias Example",
            optimisticConversation: .participantHash(
                calculateParticipantHash(from: [normalizedEmail("friend@example.com")])
            )
        )

        let message = try XCTUnwrap(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        XCTAssertEqual(message.senderEmail, "alias@example.com")
        XCTAssertEqual(message.senderName, "Alias Example")
    }

    func testCreateOptimisticMessage_persistsKnownParticipantRowsWithGraph() async throws {
        let authSession = makeTestAuthSession(
            userEmail: "me@example.com",
            userName: "Me Example"
        )
        let sendService = GmailSendService(
            viewContext: viewContext,
            authSession: authSession
        )

        let handle = try await sendService.createOptimisticMessage(
            to: ["friend@example.com"],
            body: "hello",
            senderEmail: "alias@example.com",
            senderName: "Alias Example",
            optimisticConversation: .participantHash(
                calculateParticipantHash(from: [normalizedEmail("friend@example.com")])
            )
        )

        let message = try XCTUnwrap(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        XCTAssertEqual(participantSignatures(on: message), [
            "from:alias@example.com",
            "to:friend@example.com"
        ])
        XCTAssertTrue(message.participants?.allSatisfy { !$0.objectID.isTemporaryID } == true)
        XCTAssertTrue(message.participants?.allSatisfy {
            $0.person?.objectID.isTemporaryID == false
        } == true)

        viewContext.reset()
        let durableMessage = try XCTUnwrap(
            sendService.fetchMessageSync(byID: handle.optimisticMessageID)
        )
        XCTAssertEqual(participantSignatures(on: durableMessage), [
            "from:alias@example.com",
            "to:friend@example.com"
        ])
    }

    /// End-to-end pin of the issue-#151 trigger: an optimistic reply whose
    /// From identity round-trips through the real MIME header format must
    /// compare equal when the sent echo is persisted, even for names the
    /// header quotes and escapes — otherwise every send posts a display-info
    /// refresh that resets (and briefly collapses) every visible bubble.
    func testSentEchoMatchingOptimisticIdentityDoesNotPostDisplayInfoChange() async throws {
        let myEmail = "me@example.com"
        let quotedName = "Kevin \"KT\" Thau"
        let authSession = makeTestAuthSession(userEmail: myEmail, userName: quotedName)
        let sendService = GmailSendService(
            viewContext: viewContext,
            authSession: authSession
        )
        let context: NSManagedObjectContext = viewContext

        let handle = try await sendService.createOptimisticMessage(
            to: ["friend@example.com"],
            body: "hello",
            optimisticConversation: .participantHash(
                calculateParticipantHash(from: [normalizedEmail("friend@example.com")])
            )
        )
        try context.save()
        let optimisticMessage = try XCTUnwrap(
            sendService.fetchMessageSync(byID: handle.optimisticMessageID)
        )

        var headers = ProcessedHeaders()
        headers.subject = "Re: Plans"
        headers.from = MimeBuilder.formatFromHeader(email: myEmail, name: quotedName)
        headers.to = [EmailAddress(email: "friend@example.com", displayName: nil)]
        headers.isFromMe = true

        let processedMessage = ProcessedMessage(
            id: optimisticMessage.id,
            gmThreadId: optimisticMessage.gmThreadId,
            snippet: optimisticMessage.snippet,
            cleanedSnippet: optimisticMessage.cleanedSnippet,
            internalDate: optimisticMessage.internalDate,
            headers: headers,
            htmlBody: nil,
            plainTextBody: optimisticMessage.bodyText,
            labelIds: ["SENT"],
            isUnread: false,
            isNewsletter: false,
            hasAttachments: false,
            attachmentInfo: []
        )

        let unexpectedNotification = expectation(
            description: "a matching sent echo must not post a self display-info change"
        )
        unexpectedNotification.isInverted = true
        let observer = NotificationCenter.default.addObserver(
            forName: .personDisplayInfoDidChange,
            object: nil,
            queue: nil
        ) { notification in
            if PersonDisplayInfoChangeNotification.emails(from: notification)
                .contains(myEmail) {
                unexpectedNotification.fulfill()
            }
        }
        defer {
            NotificationCenter.default.removeObserver(observer)
        }

        let persister = MessagePersister(photoPrefetcher: { _ in })
        let didUpdate = await persister.updateExistingMessage(
            processedMessage,
            labelIds: nil,
            in: context
        )

        XCTAssertTrue(didUpdate)
        // Deterministic check: a mismatching identity is STAGED synchronously
        // in the context's userInfo before any save-driven async post.
        let stagedEmails = context.userInfo["personDisplayInfoDidChange.pendingEmails"] as? [String] ?? []
        XCTAssertFalse(
            stagedEmails.contains(myEmail),
            "The sent echo staged a self display-info change: \(stagedEmails)"
        )
        try context.save()
        await fulfillment(of: [unexpectedNotification], timeout: 0.5)
    }

    private func makeTestAuthSession(
        userEmail: String?,
        userName: String?
    ) -> AuthSession {
        let authSession = AuthSession(
            tokenManagerProvider: { MockTokenManager() },
            keychainService: MockKeychainService(),
            userDefaults: UserDefaults(
                suiteName: "GmailSendServiceOptimisticCreationTests.\(UUID().uuidString)"
            )!,
            clearConversationCaches: {},
            cleanupDownloads: {},
            resetCoreDataStore: {},
            clearAttachmentCache: {}
        )
        authSession.userEmail = userEmail
        authSession.userName = userName
        return authSession
    }

    private func participantSignatures(on message: Message) -> Set<String> {
        Set((message.participants ?? []).compactMap { participant in
            guard let email = participant.person?.email else { return nil }
            return "\(participant.participantKind.rawValue):\(email)"
        })
    }

    func testCreateOptimisticMessage_populatesChatPreviewTextFromComposedBody() async throws {
        let body = """
        First paragraph.

        Second paragraph.
        Thanks,
        Kevin
        """

        let handle = try await sendService.createOptimisticMessage(
            to: ["friend@example.com"],
            body: body,
            subject: "Subject",
            optimisticConversation: .participantHash(
                calculateParticipantHash(from: [normalizedEmail("friend@example.com")])
            )
        )

        let message = try XCTUnwrap(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        XCTAssertEqual(message.chatPreviewText, body)
    }

    func testCreateOptimisticMessage_persistsCustomChatPreviewTextSeparatelyFromBody() async throws {
        let body = "Intro line\n\nForwarded plain text"

        let handle = try await sendService.createOptimisticMessage(
            to: ["friend@example.com"],
            body: body,
            subject: "Fwd: Subject",
            chatPreviewText: "Intro line",
            optimisticConversation: .participantHash(
                calculateParticipantHash(from: [normalizedEmail("friend@example.com")])
            )
        )

        let message = try XCTUnwrap(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        XCTAssertEqual(message.bodyText, body)
        XCTAssertEqual(message.chatPreviewText, "Intro line")
    }

    func testCreateOptimisticMessage_persistsGraphAndMutationRecordAtomically() async throws {
        let context: NSManagedObjectContext = viewContext
        let recipient = "durable-record@example.com"

        let handle = try await sendService.createOptimisticMessage(
            to: [recipient],
            body: "pending send",
            optimisticConversation: .participantHash(
                calculateParticipantHash(from: [normalizedEmail(recipient)])
            )
        )

        XCTAssertFalse(context.hasChanges)

        viewContext.reset()

        let durableMessage = try XCTUnwrap(
            sendService.fetchMessageSync(byID: handle.optimisticMessageID)
        )
        XCTAssertEqual(durableMessage.bodyText, "pending send")
        XCTAssertEqual(try optimisticMutationRecordCount(in: context), 1)
    }

    func testCreateOptimisticMessage_rollsBackPendingGraphWhenMutationRecordPersistenceFails() async throws {
        let context = MutationRecordPersistenceFailingContext(concurrencyType: .mainQueueConcurrencyType)
        context.persistentStoreCoordinator = coreDataStack.persistentContainer.persistentStoreCoordinator
        context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        let failingSendService = GmailSendService(viewContext: context)
        let attachment = AttachmentBuilder()
            .withId("local_record_failure_attachment")
            .asImage()
            .queued()
            .withLocalURL("Attachments/record-failure.jpg")
            .withPreviewURL("Previews/record-failure.jpg")
            .build(in: context)
        let attachmentContexts = try OutboundAttachmentContextBuilder(viewContext: context)
            .buildSendAttachments(from: [attachment])
        context.failMutationRecordPersistence = false
        let recipient = "record-failure@example.com"

        do {
            _ = try await failingSendService.createOptimisticMessage(
                to: [recipient],
                body: "pending send",
                attachments: attachmentContexts,
                optimisticConversation: .participantHash(
                    calculateParticipantHash(from: [normalizedEmail(recipient)])
                )
            )
            XCTFail("Expected optimistic creation to fail")
        } catch let error as GmailSendService.SendError {
            guard case .optimisticCreationFailed = error else {
                return XCTFail("Expected optimisticCreationFailed but got \(error)")
            }
        }

        context.failMutationRecordPersistence = false
        XCTAssertEqual(try messageCount(in: context), 0)
        XCTAssertEqual(try conversationCount(in: context), 0)
        XCTAssertEqual(try attachmentCount(in: context), 1)
        XCTAssertEqual(try messageParticipantCount(in: context), 0)
        XCTAssertNil(attachment.message)
        XCTAssertEqual(try optimisticMutationRecordCount(in: context), 0)

        context.failAfterObtainingPermanentIDs = false
        let retryHandle = try await failingSendService.createOptimisticMessage(
            to: [recipient],
            body: "retry send",
            attachments: attachmentContexts,
            optimisticConversation: .participantHash(
                calculateParticipantHash(from: [normalizedEmail(recipient)])
            )
        )
        let retryMessage = try XCTUnwrap(failingSendService.fetchMessageSync(byID: retryHandle.optimisticMessageID))
        XCTAssertEqual(retryMessage.attachmentsArray.first?.objectID, attachment.objectID)
        XCTAssertEqual(retryMessage.participants?.filter { $0.participantKind == .to }.count, 1)
    }

    func testCreateOptimisticReply_failedTakeoverKeepsDraftAfterLaterSaveAndReload() async throws {
        let context = MutationRecordPersistenceFailingContext(concurrencyType: .mainQueueConcurrencyType)
        context.persistentStoreCoordinator = coreDataStack.persistentContainer.persistentStoreCoordinator
        context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        context.failAfterObtainingPermanentIDs = false
        defer { context.reset() }
        // The view-context path's failed save is what this pins. A chat reply whose file is a
        // stored row takes the off-main writer by itself (concurrency-model#3 (D)), where a
        // failed write saves nothing at all.
        let service = GmailSendService(viewContext: context, optimisticWriteRoute: { _ in .viewContext })
        let conversation = ConversationBuilder().visible().recentlyActive().build(in: context)
        let conversationID = conversation.id
        let originalMessage = MessageBuilder().withId("draft-original").inConversation(conversation).build(in: context)
        let attachment = AttachmentBuilder()
            .withId("local_draft_takeover_failure")
            .withLocalURL("Attachments/draft-takeover.txt")
            .queued()
            .build(in: context)
        try context.obtainPermanentIDs(for: [conversation, originalMessage, attachment])
        let targetURI = originalMessage.objectID.uriRepresentation()
        let store = ChatReplyDraftStore(context: context)
        try store.save(
            .init(text: "Keep my reply", targetURI: targetURI, recoveredEnvelope: nil),
            attachments: [attachment], conversationID: conversationID
        )
        let attachmentContexts = try OutboundAttachmentContextBuilder(viewContext: context)
            .buildSendAttachments(from: [attachment])
        context.failMutationRecordPersistence = true

        do {
            _ = try await service.createOptimisticMessage(
                to: ["friend@example.com"], body: "Keep my reply", attachments: attachmentContexts,
                optimisticConversation: .existingConversation(.init(objectID: conversation.objectID)),
                replyMetadata: .init(
                    recipientEmails: ["friend@example.com"], fromEmail: "me@example.com", fromName: nil,
                    subject: "Re: Original", threadId: "original-thread", inReplyTo: "<original@example.com>",
                    references: [], originalMessage: nil
                )
            )
            XCTFail("Expected optimistic creation to fail")
        } catch {
            guard case GmailSendService.SendError.optimisticCreationFailed = error else {
                return XCTFail("Expected optimisticCreationFailed, got \(error)")
            }
        }

        context.failMutationRecordPersistence = false
        conversation.displayName = "An unrelated edit"
        try context.save()
        context.reset()

        let (draft, attachments) = try XCTUnwrap(store.load(conversationID: conversationID))
        XCTAssertEqual(draft.text, "Keep my reply")
        XCTAssertEqual(draft.targetURI, targetURI)
        XCTAssertEqual(attachments.map(\.id), ["local_draft_takeover_failure"])
        XCTAssertNil(attachments.first?.message)
        XCTAssertNotNil(attachments.first?.replyDraft)
        XCTAssertEqual(try messageCount(in: context), 1)
        XCTAssertEqual(try optimisticMutationRecordCount(in: context), 0)
        XCTAssertEqual(try context.count(for: NSFetchRequest<ChatReplyDraft>(entityName: "ChatReplyDraft")), 1)
    }

    func testCreateOptimisticMessage_reactivatesArchivedConversationDurably() async throws {
        let context: NSManagedObjectContext = viewContext
        let recipient = "friend@example.com"
        let participantHash = calculateParticipantHash(from: [normalizedEmail(recipient)])

        let archivedConversation = ConversationBuilder()
            .withParticipantHash(participantHash)
            .withDisplayName("Archived")
            .archived()
            .build(in: context)
        try saveViewContext()

        let handle = try await sendService.createOptimisticMessage(
            to: [recipient],
            body: "hello again",
            optimisticConversation: .participantHash(participantHash)
        )

        let message = try XCTUnwrap(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        let conversation = try XCTUnwrap(message.conversation)
        XCTAssertEqual(conversation.objectID, archivedConversation.objectID)
        XCTAssertEqual(handle.conversationReference, ConversationReference(objectID: conversation.objectID))
        XCTAssertNil(conversation.archivedAt)
        XCTAssertFalse(context.hasChanges)
    }

    /// The view context learns of another context's save by merging it, so a
    /// conversation that the launch repair, a cleanup pass or an Archive has
    /// just archived on a context of its own can still read as active here.
    /// The send reads the store's archive state before it chooses, whoever
    /// wrote it, and reactivates the conversation. Reading the view
    /// context's stale copy it anchored to the conversation as it was and
    /// was archived with it when the merge landed.
    ///
    /// Revert-check: dropping `adoptStoredArchiveState` from
    /// `GmailSendService.createOptimisticMessage` has the send choose the
    /// conversation as an active one (this suite's view context merges no
    /// save by itself), and the store keeps it archived with the send in it.
    func testCreateOptimisticMessage_conversationArchivedOnAnotherContext_readsTheStoreAndReactivates() async throws {
        let context: NSManagedObjectContext = viewContext
        let recipient = "friend@example.com"
        let participantHash = calculateParticipantHash(from: [normalizedEmail(recipient)])
        let conversation = ConversationBuilder()
            .withParticipantHash(participantHash)
            .visible()
            .build(in: context)
        try saveViewContext()
        let conversationID = conversation.objectID

        let archivingContext = coreDataStack.newBackgroundContext()
        try await archivingContext.perform {
            let stored = try XCTUnwrap(try archivingContext.existingObject(with: conversationID) as? Conversation)
            stored.archivedAt = Date()
            try archivingContext.save()
        }
        XCTAssertNil(conversation.archivedAt, "The view context was not meant to have the archive yet")

        let handle = try await sendService.createOptimisticMessage(
            to: [recipient],
            body: "hello again",
            optimisticConversation: .participantHash(participantHash)
        )

        let message = try XCTUnwrap(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        XCTAssertEqual(message.conversation?.objectID, conversationID)
        XCTAssertNil(conversation.archivedAt)
        XCTAssertFalse(context.hasChanges)
        let readingContext = coreDataStack.newBackgroundContext()
        let storedArchivedAt = try await readingContext.perform {
            try XCTUnwrap(try readingContext.existingObject(with: conversationID) as? Conversation).archivedAt
        }
        XCTAssertNil(storedArchivedAt, "The send was archived with the conversation")
    }

    func testCreateOptimisticMessage_withOptimisticConversationReferenceReusesExistingConversation() async throws {
        let context: NSManagedObjectContext = viewContext
        let conversation = ConversationBuilder()
            .withDisplayName("Reply Thread")
            .visible()
            .recentlyActive()
            .build(in: context)
        try saveViewContext()

        let handle = try await sendService.createOptimisticMessage(
            to: ["friend@example.com"],
            body: "anchored reply",
            subject: "Re: Hello",
            threadId: "thread-123",
            optimisticConversation: .existingConversation(ConversationReference(objectID: conversation.objectID))
        )

        let message = try XCTUnwrap(sendService.fetchMessageSync(byID: handle.optimisticMessageID))
        XCTAssertEqual(message.conversation?.objectID, conversation.objectID)
        XCTAssertEqual(handle.conversationReference, ConversationReference(objectID: conversation.objectID))
        XCTAssertEqual(message.gmThreadId, "thread-123")
        XCTAssertFalse(context.hasChanges)
    }

    func testCreateOptimisticMessage_inheritsListIdFromAnchoredConversation() async throws {
        let context: NSManagedObjectContext = viewContext
        let conversation = ConversationBuilder()
            .asList()
            .withListId("list.example.com")
            .withDisplayName("Example List")
            .visible()
            .recentlyActive()
            .build(in: context)
        try saveViewContext()

        let handle = try await sendService.createOptimisticMessage(
            to: ["post@list.example.com"],
            body: "anchored list reply",
            subject: "Re: List topic",
            threadId: "thread-list",
            optimisticConversation: .existingConversation(
                ConversationReference(objectID: conversation.objectID)
            )
        )

        let message = try XCTUnwrap(
            sendService.fetchMessageSync(byID: handle.optimisticMessageID)
        )
        XCTAssertEqual(message.conversation?.objectID, conversation.objectID)
        XCTAssertEqual(message.listId, "list.example.com")
    }

    func testCreateOptimisticMessage_rejectsRetainedDrainedConversationAnchor() async throws {
        let context: NSManagedObjectContext = viewContext
        let conversation = ConversationBuilder()
            .asList()
            .withListId("list.example.com")
            .withDisplayName("Moved List")
            .archived()
            .setHidden()
            .build(in: context)
        try saveViewContext()

        do {
            _ = try await sendService.createOptimisticMessage(
                to: ["post@list.example.com"],
                body: "Must not send",
                optimisticConversation: .existingConversation(
                    ConversationReference(objectID: conversation.objectID)
                )
            )
            XCTFail("Expected replyConversationUnavailable")
        } catch {
            // Revert-check: throwing `replyTargetUnavailable` again from
            // `GmailSendService.createOptimisticMessage`'s anchor guard
            // fails this; its copy blames the selected message.
            guard case GmailSendService.SendError.replyConversationUnavailable = error else {
                return XCTFail("Expected replyConversationUnavailable, got \(error)")
            }
        }

        XCTAssertEqual(try messageCount(in: context), 0)
        XCTAssertEqual(try optimisticMutationRecordCount(in: context), 0)
    }

    func testCreateOptimisticMessage_rejectsDeletedRegisteredConversationAnchor() async throws {
        let context: NSManagedObjectContext = viewContext
        let conversation = ConversationBuilder()
            .withDisplayName("Deleted reply target")
            .visible()
            .recentlyActive()
            .build(in: context)
        try saveViewContext()
        let reference = ConversationReference(objectID: conversation.objectID)

        context.delete(conversation)
        XCTAssertTrue(conversation.isDeleted)
        XCTAssertTrue(
            context.registeredObject(for: conversation.objectID) === conversation,
            "The test must exercise the registered-object resolution path"
        )

        do {
            _ = try await sendService.createOptimisticMessage(
                to: ["friend@example.com"],
                body: "Must not attach to a deleted target",
                optimisticConversation: .existingConversation(reference)
            )
            XCTFail("Expected replyConversationUnavailable")
        } catch {
            // Revert-check: throwing `replyTargetUnavailable` again from
            // `GmailSendService.createOptimisticMessage`'s anchor guard
            // fails this; its copy blames the selected message.
            guard case GmailSendService.SendError.replyConversationUnavailable = error else {
                return XCTFail("Expected replyConversationUnavailable, got \(error)")
            }
        }

        XCTAssertEqual(try messageCount(in: context), 0)
        XCTAssertEqual(try optimisticMutationRecordCount(in: context), 0)
    }

    /// Saves the suite's main-queue context directly; the test body is
    /// already on its queue. `TestCoreDataStack.saveViewContext()` would save
    /// the stack's private-queue context instead (see the type comment).
    private func saveViewContext() throws {
        guard viewContext.hasChanges else { return }
        try viewContext.save()
    }

    private func optimisticMutationRecordCount(in context: NSManagedObjectContext) throws -> Int {
        let request = OutboundSendMutationRecord.fetchRequest()
        request.includesPendingChanges = true
        return try context.count(for: request)
    }

    private func messageCount(in context: NSManagedObjectContext) throws -> Int {
        let request = Message.fetchRequest()
        request.includesPendingChanges = true
        return try context.count(for: request)
    }

    private func messageParticipantCount(in context: NSManagedObjectContext) throws -> Int {
        let request = MessageParticipant.fetchRequest()
        request.includesPendingChanges = true
        return try context.count(for: request)
    }

    private func conversationCount(in context: NSManagedObjectContext) throws -> Int {
        let request = Conversation.fetchRequest()
        request.includesPendingChanges = true
        return try context.count(for: request)
    }

    private func attachmentCount(in context: NSManagedObjectContext) throws -> Int {
        let request = Attachment.fetchRequest()
        request.includesPendingChanges = true
        return try context.count(for: request)
    }
}

private final class MutationRecordPersistenceFailingContext: NSManagedObjectContext, @unchecked Sendable {
    var failMutationRecordPersistence = false
    var failAfterObtainingPermanentIDs = true

    override func save() throws {
        if failMutationRecordPersistence {
            throw NSError(
                domain: "GmailSendServiceOptimisticCreationTests",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Injected optimistic transaction failure"]
            )
        }
        try super.save()
    }

    override func obtainPermanentIDs(for objects: [NSManagedObject]) throws {
        try super.obtainPermanentIDs(for: objects)
        if failAfterObtainingPermanentIDs {
            failMutationRecordPersistence = true
        }
    }
}
