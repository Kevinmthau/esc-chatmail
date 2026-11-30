import XCTest
import CoreData
@testable import esc_chatmail

/// The optimistic graph the off-main writer builds, against the one today's view-context path
/// builds (architecture review 2026-11, concurrency-model#3 step 3, Part B): where the route is
/// read, that both make the same rows, the anchors the writer refuses, and that a draft written
/// on one path and a send written on the other see each other's rows, both ways round. The
/// outcomes after creation on a writer-made graph are in `GmailSendServiceOptimisticFailureTests`'
/// "A graph the off-main writer made" section.
///
/// Every view context here is a main-queue one, which the test stack does not merge into by
/// itself: what the view context has of a writer's save came from the writer's own merge. A
/// view context that merges by itself, as the app's does, is
/// `GmailSendServiceOffMainGraphOpenChatTests`'.
@MainActor
final class GmailSendServiceOffMainGraphTests: XCTestCase {
    nonisolated private static let fixedNow = Date(timeIntervalSinceReferenceDate: 816_000_000)

    // MARK: - Where the route is read

    /// The route is read from the objects: a text-only send to a stored conversation with the
    /// view context clean goes to the writer, and an unsaved change, an attachment or an unsaved
    /// anchor keeps it on the view context.
    ///
    /// Revert-check: answering `false` for `viewContextHasChanges` in
    /// `optimisticSendWriteRouteInputs` fails the second assertion, and `0` for
    /// `attachmentCount` the third.
    func testRoute_isReadFromTheViewContextTheAttachmentsAndTheAnchor() async throws {
        let clean = try makeHarness()
        let conversation = try clean.storedConversation()
        _ = try await clean.service.createOptimisticMessage(
            to: ["friend@example.com"],
            body: "Hello",
            optimisticConversation: .existingConversation(.init(objectID: conversation.objectID))
        )
        XCTAssertEqual(clean.routes.routes, [.offMainWriter])

        let dirty = try makeHarness()
        let dirtyConversation = try dirty.storedConversation()
        _ = ConversationBuilder().withDisplayName("Unsaved").visible().build(in: dirty.viewContext)
        _ = try await dirty.service.createOptimisticMessage(
            to: ["friend@example.com"],
            body: "Hello",
            optimisticConversation: .existingConversation(.init(objectID: dirtyConversation.objectID))
        )
        XCTAssertEqual(dirty.routes.routes, [.viewContext], "An unsaved change in the view context")

        let withFile = try makeHarness()
        let fileConversation = try withFile.storedConversation()
        let attachment = AttachmentBuilder()
            .withId("local_route_file")
            .asImage()
            .queued()
            .withLocalURL("Attachments/local_route_file.jpg")
            .build(in: withFile.viewContext)
        try withFile.viewContext.save()
        let attachmentContexts = try OutboundAttachmentContextBuilder(viewContext: withFile.viewContext)
            .buildSendAttachments(from: [attachment])
        _ = try await withFile.service.createOptimisticMessage(
            to: ["friend@example.com"],
            body: "A photo",
            attachments: attachmentContexts,
            optimisticConversation: .existingConversation(.init(objectID: fileConversation.objectID))
        )
        XCTAssertEqual(withFile.routes.routes, [.viewContext], "An attachment, stored or not")

        let unsavedAnchor = try makeHarness()
        let unsaved = ConversationBuilder().withDisplayName("Never saved").visible().build(in: unsavedAnchor.viewContext)
        try unsavedAnchor.viewContext.obtainPermanentIDs(for: [unsaved])
        _ = try await unsavedAnchor.service.createOptimisticMessage(
            to: ["friend@example.com"],
            body: "Hello",
            optimisticConversation: .existingConversation(.init(objectID: unsaved.objectID))
        )
        XCTAssertEqual(unsavedAnchor.routes.routes, [.viewContext], "An anchor the store does not have")
    }

    // MARK: - The same rows

    /// A reply to a stored conversation, with a draft in its slot: the writer's graph is the
    /// view context's, field by field, the draft removed in the same save and `hasInbox` left
    /// alone.
    ///
    /// Revert-check: dropping `message.listId = conversation.listId` from
    /// `GmailSendService.buildOptimisticGraph` fails this, and so does setting
    /// `conversation.hasInbox = true` there.
    func testWriterGraph_isTheViewContextGraph_forAReplyWithADraft() async throws {
        let viewContextGraph = try await replyGraph(route: .viewContext)
        let writerGraph = try await replyGraph(route: .offMainWriter)

        XCTAssertEqual(writerGraph.route, [.offMainWriter])
        XCTAssertEqual(viewContextGraph.route, [.viewContext])
        XCTAssertEqual(writerGraph.summary, viewContextGraph.summary)
        XCTAssertEqual(writerGraph.summary.draftCount, 0)
        XCTAssertFalse(writerGraph.summary.conversationHasInbox)
        XCTAssertTrue(writerGraph.summary.messageIDIsDeterministic)
        XCTAssertNotNil(writerGraph.summary.recordEnvelope)
    }

    /// A new message to an archived conversation's participant hash: the writer finds it and
    /// reactivates it as the view context does, and the record's snapshot is the archived state.
    ///
    /// Revert-check: dropping the `reactivateArchivedConversationIfNeeded` call from the static
    /// `GmailSendService.findOrCreateOptimisticConversation` fails this.
    func testWriterGraph_isTheViewContextGraph_forANewMessageToAnArchivedConversation() async throws {
        let viewContextGraph = try await archivedHashGraph(route: .viewContext)
        let writerGraph = try await archivedHashGraph(route: .offMainWriter)

        XCTAssertEqual(writerGraph.route, [.offMainWriter])
        XCTAssertEqual(writerGraph.summary, viewContextGraph.summary)
        XCTAssertNil(writerGraph.summary.conversationArchivedAt)
        XCTAssertNotNil(writerGraph.summary.recordArchivedAt)
        XCTAssertEqual(writerGraph.summary.conversationCount, 1)
    }

    // MARK: - Anchors the writer refuses

    /// A conversation another context has deleted, which the view context still holds as it
    /// was: the writer, which reads the store, refuses it, and nothing is written.
    ///
    /// Revert-check: mapping `OffMainOptimisticGraphFailure.conversationNotFound` in
    /// `GmailSendService.writeOptimisticGraphOffMain` to another `SendError` fails this.
    func testWriterGraph_anchorDeletedInTheStore_isRefused_andWritesNothing() async throws {
        let harness = try makeHarness()
        let conversation = try harness.storedConversation()
        let objectID = conversation.objectID
        let other = harness.stack.newBackgroundContext()
        try other.performAndWait {
            other.delete(try other.existingObject(with: objectID))
            try other.save()
        }

        do {
            _ = try await harness.service.createOptimisticMessage(
                to: ["friend@example.com"],
                body: "Hello",
                optimisticConversation: .existingConversation(.init(objectID: objectID))
            )
            XCTFail("The send is refused")
        } catch GmailSendService.SendError.conversationNotFound {}

        XCTAssertEqual(harness.routes.routes, [.offMainWriter])
        XCTAssertEqual(try harness.storedCount("OutboundSendMutationRecord"), 0)
        XCTAssertEqual(try harness.storedCount("Message"), 0)
    }

    /// A retained drained shell (hidden, archived, with no last message) is refused as the view
    /// context refuses it.
    ///
    /// Revert-check: dropping `!fetched.isRetainedDrainedShell` from
    /// `GmailSendService.buildOptimisticGraph` fails this.
    func testWriterGraph_retainedDrainedShell_isRefused_andWritesNothing() async throws {
        let harness = try makeHarness()
        let shell = ConversationBuilder().withDisplayName("Shell").archived().build(in: harness.viewContext)
        shell.hidden = true
        shell.lastMessageDate = nil
        try harness.viewContext.save()
        XCTAssertTrue(shell.isRetainedDrainedShell)

        do {
            _ = try await harness.service.createOptimisticMessage(
                to: ["friend@example.com"],
                body: "Hello",
                optimisticConversation: .existingConversation(.init(objectID: shell.objectID))
            )
            XCTFail("The send is refused")
        } catch GmailSendService.SendError.replyConversationUnavailable {}

        XCTAssertEqual(harness.routes.routes, [.offMainWriter])
        XCTAssertEqual(try harness.storedCount("OutboundSendMutationRecord"), 0)
        XCTAssertEqual(try harness.storedCount("Message"), 0)
    }

    // MARK: - Drafts and the graph, both ways round

    /// A draft saved on the view context, then a reply the writer made: the writer reads the
    /// draft from the store and removes it in the graph's save, and the view context's copy of
    /// the draft goes with the merge. A merged deletion stays in the view context's
    /// `deletedObjects` until it next saves (Core Data's merge deletes the registered copy there),
    /// so the next send reads the view context as changed and takes today's path, whose save
    /// carries that deletion as the stack's automatic merge of any other context's deletion
    /// would leave it. That is the policy's "any doubt", on purpose.
    ///
    /// Revert-check: dropping the `removeReplyDraft` call from
    /// `GmailSendService.buildOptimisticGraph` fails this.
    func testViewContextDraftSave_thenAWriterReply_removesTheDraftFromTheStoreAndTheViewContext() async throws {
        let harness = try makeHarness()
        let conversation = try harness.storedConversation()
        let draftStore = ChatReplyDraftStore(context: harness.viewContext)
        try draftStore.save(
            StoredChatReplyDraft(text: "Reply being sent", targetURI: nil, recoveredEnvelope: nil),
            attachments: [],
            conversationID: conversation.id
        )
        let registeredDraft = try XCTUnwrap(draftStore.fetch(conversationID: conversation.id))
        XCTAssertFalse(harness.viewContext.hasChanges)

        _ = try await harness.service.createOptimisticMessage(
            to: ["friend@example.com"],
            body: "Reply being sent",
            subject: "Re: Plans",
            threadId: "plans-thread",
            optimisticConversation: .existingConversation(.init(objectID: conversation.objectID)),
            replyMetadata: Self.replyMetadata
        )

        XCTAssertEqual(harness.routes.routes, [.offMainWriter])
        XCTAssertEqual(try harness.storedCount("ChatReplyDraft"), 0)
        XCTAssertNil(try draftStore.fetch(conversationID: conversation.id))
        XCTAssertTrue(registeredDraft.isDeleted)
        XCTAssertTrue(harness.viewContext.insertedObjects.isEmpty)
        XCTAssertTrue(harness.viewContext.updatedObjects.isEmpty)
        XCTAssertEqual(harness.viewContext.deletedObjects.map(\.objectID), [registeredDraft.objectID])

        _ = try await harness.service.createOptimisticMessage(
            to: ["friend@example.com"],
            body: "The next reply",
            optimisticConversation: .existingConversation(.init(objectID: conversation.objectID))
        )
        XCTAssertEqual(harness.routes.routes, [.offMainWriter, .viewContext])
        XCTAssertFalse(harness.viewContext.hasChanges)
        XCTAssertEqual(try harness.storedCount("Message"), 2)
    }

    /// A reply the writer made, then a draft saved on the view context and a change to the
    /// conversation saved there: the view context reads the writer's rows as the store has them,
    /// so its save writes nothing stale back over the send's stamp.
    ///
    /// Revert-check: dropping the `viewContext.mergeChanges(fromContextDidSave:)` call in
    /// `ViewContextMergingWriter.mergeOnce` fails the assertions on the loaded conversation's
    /// `lastMessageDate`.
    ///
    /// HONEST SCOPE: the stored values hold without that merge too: the stack's merge policy
    /// keeps the store's value of every property the view context did not change, so the view
    /// context's save writes the send's stamp back unchanged either way.
    func testWriterReply_thenAViewContextDraftSave_keepsTheWritersRows() async throws {
        let harness = try makeHarness()
        let conversation = try harness.storedConversation()
        let lastMessageDateBefore = conversation.lastMessageDate

        let handle = try await harness.service.createOptimisticMessage(
            to: ["friend@example.com"],
            body: "Sent first",
            subject: "Re: Plans",
            threadId: "plans-thread",
            optimisticConversation: .existingConversation(.init(objectID: conversation.objectID)),
            replyMetadata: Self.replyMetadata
        )
        XCTAssertEqual(harness.routes.routes, [.offMainWriter])
        let stamp = try XCTUnwrap(harness.service.fetchMessageSync(byID: handle.optimisticMessageID)?.internalDate)
        XCTAssertNotEqual(conversation.lastMessageDate, lastMessageDateBefore)
        XCTAssertEqual(conversation.lastMessageDate, stamp)

        try ChatReplyDraftStore(context: harness.viewContext).save(
            StoredChatReplyDraft(text: "Typed after the send", targetURI: nil, recoveredEnvelope: nil),
            attachments: [],
            conversationID: conversation.id
        )
        conversation.displayName = "Renamed on the view context"
        try harness.viewContext.save()

        let stored = try harness.storedConversationValues(conversation.objectID)
        XCTAssertEqual(stored.lastMessageDate, stamp)
        XCTAssertEqual(stored.displayName, "Renamed on the view context")
        XCTAssertEqual(try harness.storedCount("ChatReplyDraft"), 1)
        XCTAssertNotNil(try harness.storedMessage(id: handle.optimisticMessageID))
    }

    // MARK: - Helpers

    private static let replyMetadata = OutboundMessageRequest.ReplyMetadata(
        recipientEmails: ["friend@example.com"],
        fromEmail: "me@example.com",
        fromName: "Me",
        subject: "Re: Plans",
        threadId: "plans-thread",
        inReplyTo: "<plans@example.com>",
        references: ["<plans@example.com>"],
        originalMessage: nil
    )

    private struct Harness {
        let stack: TestCoreDataStack
        let viewContext: NSManagedObjectContext
        let routes: OptimisticWriteRouteRecorder
        let service: GmailSendService

        func storedConversation(
            hash: String? = nil,
            listId: String? = nil,
            archived: Bool = false
        ) throws -> Conversation {
            var builder = ConversationBuilder()
                .withDisplayName("Friend")
                .withLastMessageDate(GmailSendServiceOffMainGraphTests.fixedNow.addingTimeInterval(-3_600))
            builder = archived ? builder.archivedOn(GmailSendServiceOffMainGraphTests.fixedNow.addingTimeInterval(-60)) : builder.visible()
            if let hash { builder = builder.withParticipantHash(hash) }
            if let listId { builder = builder.withListId(listId) }
            let conversation = builder.build(in: viewContext)
            try viewContext.save()
            return conversation
        }

        func storedCount(_ entityName: String) throws -> Int {
            let context = stack.newBackgroundContext()
            return try context.performAndWait {
                try context.count(for: NSFetchRequest<NSManagedObject>(entityName: entityName))
            }
        }

        func storedConversationValues(_ objectID: NSManagedObjectID) throws -> (lastMessageDate: Date?, displayName: String?) {
            let context = stack.newBackgroundContext()
            return try context.performAndWait {
                let conversation = try XCTUnwrap(context.existingObject(with: objectID) as? Conversation)
                return (conversation.lastMessageDate, conversation.displayName)
            }
        }

        /// What the store holds of the send whose message is `messageID`.
        func summary(messageID: String) throws -> GraphSummary {
            let context = stack.newBackgroundContext()
            return try context.performAndWait {
                var summary = GraphSummary()
                let messageRequest = Message.fetchRequest()
                messageRequest.predicate = NSPredicate(format: "id == %@", messageID)
                let message = try XCTUnwrap(context.fetch(messageRequest).first)
                summary.messageIDIsDeterministic = message.messageId == MimeBuilder.messageId(forOptimisticMessageID: messageID)
                summary.isFromMe = message.isFromMe
                summary.internalDate = message.internalDate.timeIntervalSinceReferenceDate
                summary.snippet = message.snippet
                summary.cleanedSnippet = message.cleanedSnippet
                summary.chatPreviewText = message.chatPreviewText
                summary.bodyText = message.bodyText
                summary.gmThreadId = message.gmThreadId
                summary.subject = message.subject
                summary.senderEmail = message.senderEmail
                summary.senderName = message.senderName
                summary.listId = message.listId
                summary.hasAttachments = message.hasAttachments
                summary.rawToHeader = message.rawToHeader
                summary.rawCcHeader = message.rawCcHeader
                summary.participants = (message.participants ?? []).map { participant in
                    "\(participant.kind):\(participant.person?.email ?? ""):\(participant.person?.displayName ?? "")"
                }.sorted()
                let conversation = try XCTUnwrap(message.conversation)
                summary.conversationDisplayName = conversation.displayName
                summary.conversationLastMessageDate = conversation.lastMessageDate?.timeIntervalSinceReferenceDate
                summary.conversationSnippet = conversation.snippet
                summary.conversationArchivedAt = conversation.archivedAt?.timeIntervalSinceReferenceDate
                summary.conversationHidden = conversation.hidden
                summary.conversationHasInbox = conversation.hasInbox
                summary.conversationCount = try context.count(for: Conversation.fetchRequest())
                let recordRequest = OutboundSendMutationRecord.fetchRequest()
                recordRequest.predicate = NSPredicate(format: "id == %@", messageID)
                let record = try XCTUnwrap(context.fetch(recordRequest).first)
                summary.recordNamesTheConversation = record.conversationId == conversation.id
                    && record.conversationURI == conversation.objectID.uriRepresentation().absoluteString
                summary.recordCreatedAt = record.createdAt.timeIntervalSinceReferenceDate
                summary.recordArchivedAt = record.archivedAt?.timeIntervalSinceReferenceDate
                summary.recordHidden = record.hidden
                summary.recordDisplayName = record.displayName
                summary.recordLastMessageDate = record.lastMessageDate?.timeIntervalSinceReferenceDate
                summary.recordSnippet = record.snippet
                summary.recordNewlyInserted = record.newlyInsertedConversation
                summary.recordEnvelope = try record.replyEnvelopeData.map { try JSONDecoder().decode(StoredReplyEnvelope.self, from: $0) }
                summary.draftCount = try context.count(for: ChatReplyDraft.fetchRequest())
                return summary
            }
        }

        func storedMessage(id: String) throws -> NSManagedObjectID? {
            let context = stack.newBackgroundContext()
            return try context.performAndWait {
                let request = Message.fetchRequest()
                request.predicate = NSPredicate(format: "id == %@", id)
                return try context.fetch(request).first?.objectID
            }
        }
    }

    private func makeHarness(forcing route: OptimisticSendWriteRoute? = nil) throws -> Harness {
        let stack = TestCoreDataStack()
        let viewContext = stack.makeMainQueueViewContext()
        let routes = OptimisticWriteRouteRecorder(forcing: route)
        let fixedNow = Self.fixedNow
        let service = GmailSendService(
            viewContext: viewContext,
            stampClock: OptimisticSendClock(deviceNow: { fixedNow }, estimatedServerNow: { nil }),
            optimisticWriteRoute: { routes.route(for: $0) }
        )
        return Harness(stack: stack, viewContext: viewContext, routes: routes, service: service)
    }

    private func replyGraph(route: OptimisticSendWriteRoute) async throws -> (route: [OptimisticSendWriteRoute], summary: GraphSummary) {
        let harness = try makeHarness(forcing: route)
        // A list's chat, whose identity the reply carries (`listId`).
        let conversation = try harness.storedConversation(listId: "plans.lists.example.com")
        // A chat with no inbox mail: a send that set `hasInbox` would show.
        conversation.hasInbox = false
        try harness.viewContext.save()
        try ChatReplyDraftStore(context: harness.viewContext).save(
            StoredChatReplyDraft(text: "Reply being sent", targetURI: nil, recoveredEnvelope: nil),
            attachments: [],
            conversationID: conversation.id
        )
        let handle = try await harness.service.createOptimisticMessage(
            to: ["friend@example.com", "other@example.com"],
            body: "Reply being sent, with a longer body to make the snippets differ from the body",
            subject: "Re: Plans",
            threadId: "plans-thread",
            chatPreviewText: "  Reply being sent  ",
            senderEmail: "me@example.com",
            senderName: "Me Myself",
            optimisticConversation: .existingConversation(.init(objectID: conversation.objectID)),
            replyMetadata: Self.replyMetadata
        )
        XCTAssertFalse(harness.viewContext.hasChanges)
        XCTAssertNotNil(harness.service.fetchMessageSync(byID: handle.optimisticMessageID))
        return (harness.routes.routes, try harness.summary(messageID: handle.optimisticMessageID))
    }

    private func archivedHashGraph(route: OptimisticSendWriteRoute) async throws -> (route: [OptimisticSendWriteRoute], summary: GraphSummary) {
        let harness = try makeHarness(forcing: route)
        let hash = "p|archived-friend"
        _ = try harness.storedConversation(hash: hash, archived: true)
        let handle = try await harness.service.createOptimisticMessage(
            to: ["friend@example.com"],
            body: "New message",
            senderEmail: "me@example.com",
            senderName: "Me",
            optimisticConversation: .participantHash(hash)
        )
        return (harness.routes.routes, try harness.summary(messageID: handle.optimisticMessageID))
    }
}

/// What the store holds of one optimistic send, read on a context of its own, with the values
/// that differ by construction (the message's UUID, object IDs) reduced to whether they relate.
private struct GraphSummary: Equatable {
    var messageIDIsDeterministic = false
    var isFromMe = false
    var internalDate: TimeInterval?
    var snippet: String?
    var cleanedSnippet: String?
    var chatPreviewText: String?
    var bodyText: String?
    var gmThreadId: String?
    var subject: String?
    var senderEmail: String?
    var senderName: String?
    var listId: String?
    var hasAttachments = false
    var rawToHeader: String?
    var rawCcHeader: String?
    var participants: [String] = []
    var conversationDisplayName: String?
    var conversationLastMessageDate: TimeInterval?
    var conversationSnippet: String?
    var conversationArchivedAt: TimeInterval?
    var conversationHidden = false
    var conversationHasInbox = false
    var conversationCount = 0
    var recordNamesTheConversation = false
    var recordCreatedAt: TimeInterval?
    var recordArchivedAt: TimeInterval?
    var recordHidden = false
    var recordDisplayName: String?
    var recordLastMessageDate: TimeInterval?
    var recordSnippet: String?
    var recordNewlyInserted = false
    var recordEnvelope: StoredReplyEnvelope?
    var draftCount = 0

}
