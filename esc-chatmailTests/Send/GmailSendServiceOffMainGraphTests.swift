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
    /// view context clean goes to the writer, and an unsaved change, an attachment on a send that
    /// is not a chat reply (this one has no reply metadata) or an unsaved anchor keeps it on the
    /// view context. A chat reply's stored attachments are
    /// `testRoute_chatReplyWithStoredAttachments_isTheWriter_andOneTheStoreLacksIsNot`'s.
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
        XCTAssertEqual(withFile.routes.routes, [.viewContext], "An attachment, stored or not, on a send that is no chat reply")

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

    /// A chat reply whose file is a stored row (its composer's writer stored it,
    /// `DraftAttachmentRowWriter`) goes to the writer (architecture review 2026-11,
    /// concurrency-model#3 (D)); one naming a row the store does not have, with nothing else
    /// unsaved in the view context, stays on the view context.
    ///
    /// Revert-check: answering `true` for `attachmentsAreStoredRows` in
    /// `optimisticSendWriteRouteInputs` sends the second reply to the writer, and answering
    /// `false` for `isChatReply` keeps the first on the view context.
    func testRoute_chatReplyWithStoredAttachments_isTheWriter_andOneTheStoreLacksIsNot() async throws {
        let stored = try makeHarness()
        let storedConversation = try stored.storedConversation()
        let file = try storedFile(in: stored)
        _ = try await stored.service.createOptimisticMessage(
            to: ["friend@example.com"],
            body: "A photo",
            subject: "Re: Plans",
            threadId: "plans-thread",
            attachments: try OutboundAttachmentContextBuilder(viewContext: stored.viewContext).buildSendAttachments(from: [file]),
            optimisticConversation: .existingConversation(.init(objectID: storedConversation.objectID)),
            replyMetadata: Self.replyMetadata
        )
        XCTAssertEqual(stored.routes.routes, [.offMainWriter])

        let lacking = try makeHarness()
        let lackingConversation = try lacking.storedConversation()
        // A row of another context, never saved: its reference names a temporary ID, which the
        // view context cannot resolve, and leaves the view context itself clean.
        let elsewhere = lacking.stack.makeMainQueueViewContext()
        let unsaved = AttachmentBuilder()
            .withId("local_\(UUID().uuidString)")
            .asImage()
            .queued()
            .withLocalURL("Attachments/elsewhere.jpg")
            .build(in: elsewhere)
        XCTAssertFalse(lacking.viewContext.hasChanges, "Precondition: nothing unsaved in the view context")
        _ = try await lacking.service.createOptimisticMessage(
            to: ["friend@example.com"],
            body: "A photo",
            subject: "Re: Plans",
            threadId: "plans-thread",
            attachments: [OutboundMessageRequest.AttachmentContext(
                info: GmailSendService.AttachmentInfo(
                    localURL: "Attachments/elsewhere.jpg",
                    filename: "elsewhere.jpg",
                    mimeType: "image/jpeg",
                    contentId: nil
                ),
                localAttachmentReference: LocalAttachmentReference(objectID: unsaved.objectID)
            )],
            optimisticConversation: .existingConversation(.init(objectID: lackingConversation.objectID)),
            replyMetadata: Self.replyMetadata
        )
        XCTAssertEqual(lacking.routes.routes, [.viewContext], "A file the store does not have")
    }

    /// A reply sent right after a document import: the import's placeholder was replaced by the
    /// stored row and deleted unsaved, which leaves the view context `hasChanges` with nothing to
    /// save (`NSManagedObjectContext.hasUnsavedObjectChanges`), and the route reads what a save
    /// would write, so the reply still goes to the writer.
    ///
    /// Revert-check: reading `viewContext.hasChanges` for `viewContextHasChanges` in
    /// `optimisticSendWriteRouteInputs` keeps this reply on the view context.
    func testRoute_rightAfterADocumentImportsPlaceholderWasDeletedUnsaved_isTheWriter() async throws {
        let harness = try makeHarness()
        let conversation = try harness.storedConversation()
        let file = try storedFile(in: harness)
        let placeholder = AttachmentBuilder().withId(try XCTUnwrap(file.id)).build(in: harness.viewContext)
        harness.viewContext.delete(placeholder)
        harness.viewContext.processPendingChanges()
        XCTAssertTrue(harness.viewContext.hasChanges, "Precondition: Core Data's flag after the unsaved placeholder's deletion")

        _ = try await harness.service.createOptimisticMessage(
            to: ["friend@example.com"],
            body: "The scan",
            subject: "Re: Plans",
            threadId: "plans-thread",
            attachments: try OutboundAttachmentContextBuilder(viewContext: harness.viewContext).buildSendAttachments(from: [file]),
            optimisticConversation: .existingConversation(.init(objectID: conversation.objectID)),
            replyMetadata: Self.replyMetadata
        )

        XCTAssertEqual(harness.routes.routes, [.offMainWriter])
    }

    /// The graph of a chat reply with a file is saved on the writer's queue, never the main
    /// thread (architecture review 2026-11, concurrency-model#3 (D)), and its rows reach the view
    /// context before the handle returns.
    ///
    /// Revert-check: putting back `inputs.attachmentCount == 0` alone in
    /// `OptimisticSendWriteRoutePolicy.route(for:)` saves this graph on the view context: the
    /// writer's hook is never reached.
    func testWriterGraph_chatReplyWithAFile_savesOffTheMainThread() async throws {
        let seam = LockedDraftWriteSeam()
        let harness = try makeHarness(offMainGraphWillSave: seam.hook)
        let conversation = try harness.storedConversation()
        let file = try storedFile(in: harness)

        let handle = try await harness.service.createOptimisticMessage(
            to: ["friend@example.com"],
            body: "A photo",
            subject: "Re: Plans",
            threadId: "plans-thread",
            attachments: try OutboundAttachmentContextBuilder(viewContext: harness.viewContext).buildSendAttachments(from: [file]),
            optimisticConversation: .existingConversation(.init(objectID: conversation.objectID)),
            replyMetadata: Self.replyMetadata
        )

        XCTAssertEqual(harness.routes.routes, [.offMainWriter])
        XCTAssertEqual(seam.attemptCount, 1, "The graph was not written through the writer")
        XCTAssertEqual(seam.mainThreadAttemptCount, 0, "The graph was saved on the main thread")
        XCTAssertFalse(harness.viewContext.hasChanges)
        let message = try XCTUnwrap(harness.service.fetchMessageSync(byID: handle.optimisticMessageID))
        XCTAssertEqual(message.attachmentsArray.map(\.objectID), [file.objectID])
        XCTAssertTrue(file.message === message, "The view context's copy of the file did not hear of its message")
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

    /// A chat reply with a file in its draft, both routes: the writer's graph is the view
    /// context's, field by field, the file the message's, `queued`, and out of the draft, which
    /// leaves in the same save.
    ///
    /// Revert-check: dropping `attachment.message = message` from
    /// `GmailSendService.buildOptimisticGraph` fails this (the file is left with no owner).
    func testWriterGraph_isTheViewContextGraph_forAReplyWithAFileInItsDraft() async throws {
        let viewContextGraph = try await replyWithFileGraph(route: .viewContext)
        let writerGraph = try await replyWithFileGraph(route: .offMainWriter)

        XCTAssertEqual(writerGraph.route, [.offMainWriter])
        XCTAssertEqual(viewContextGraph.route, [.viewContext])
        XCTAssertEqual(writerGraph.summary, viewContextGraph.summary)
        XCTAssertTrue(writerGraph.summary.hasAttachments)
        XCTAssertEqual(writerGraph.summary.attachments, ["photo.jpg:queued:message"])
        XCTAssertEqual(writerGraph.summary.draftCount, 0)
    }

    // MARK: - Outcomes of a writer graph with a file

    /// A rollback before the barrier of a chat reply whose graph, file included, the writer made:
    /// the message leaves, and the file goes back into the draft with the reply's text.
    ///
    /// Revert-check: dropping `attachment.message = message` from
    /// `GmailSendService.buildOptimisticGraph` leaves the file out of the draft the rollback
    /// writes.
    func testWriterGraphWithAFile_rollbackBeforeTransmission_putsTheFileBackInTheDraft() async throws {
        let harness = try makeHarness()
        let conversation = try harness.storedConversation()
        let file = try storedFile(in: harness)
        let handle = try await harness.service.createOptimisticMessage(
            to: ["friend@example.com"],
            body: "A photo, not sent",
            subject: "Re: Plans",
            threadId: "plans-thread",
            attachments: try OutboundAttachmentContextBuilder(viewContext: harness.viewContext).buildSendAttachments(from: [file]),
            optimisticConversation: .existingConversation(.init(objectID: conversation.objectID)),
            replyMetadata: Self.replyMetadata
        )
        XCTAssertEqual(harness.routes.routes, [.offMainWriter], "Precondition: the writer made the graph")

        let outcome = harness.service.rollbackOptimisticMessageBeforeTransmission(
            byID: handle.optimisticMessageID,
            fallbackAttachmentReferences: [LocalAttachmentReference(objectID: file.objectID)]
        )

        XCTAssertEqual(outcome, .rolledBack)
        XCTAssertNil(harness.service.fetchMessageSync(byID: handle.optimisticMessageID))
        let draft = try XCTUnwrap(ChatReplyDraftStore(context: harness.viewContext).load(conversationID: conversation.id))
        XCTAssertEqual(draft.0.text, "A photo, not sent")
        XCTAssertEqual(draft.1.map(\.objectID), [file.objectID])
        XCTAssertFalse(harness.viewContext.hasChanges)
        XCTAssertEqual(try harness.storedCount("Attachment"), 1)
    }

    /// A definite rejection keeps a writer graph with a file as "Not sent", its file marked
    /// failed on the message.
    ///
    /// Revert-check: dropping `attachment.message = message` from
    /// `GmailSendService.buildOptimisticGraph` leaves the file `queued` and ownerless.
    func testWriterGraphWithAFile_definiteRejection_keepsTheFileOnTheNotSentMessage() async throws {
        let harness = try makeHarness()
        let conversation = try harness.storedConversation()
        let file = try storedFile(in: harness)
        let handle = try await harness.service.createOptimisticMessage(
            to: ["friend@example.com"],
            body: "A photo, refused",
            subject: "Re: Plans",
            threadId: "plans-thread",
            attachments: try OutboundAttachmentContextBuilder(viewContext: harness.viewContext).buildSendAttachments(from: [file]),
            optimisticConversation: .existingConversation(.init(objectID: conversation.objectID)),
            replyMetadata: Self.replyMetadata
        )
        XCTAssertEqual(harness.routes.routes, [.offMainWriter], "Precondition: the writer made the graph")
        try harness.service.recordRemoteSendAdmission(optimisticMessageID: handle.optimisticMessageID)

        harness.service.retainDefinitelyUnsentOptimisticMessage(
            byID: handle.optimisticMessageID,
            fallbackAttachmentReferences: [LocalAttachmentReference(objectID: file.objectID)]
        )

        let retained = try XCTUnwrap(harness.service.fetchMessageSync(byID: handle.optimisticMessageID))
        XCTAssertEqual(OutboundSendDeliveryState.resolve(for: retained), .notSent)
        XCTAssertEqual(retained.attachmentsArray.map(\.objectID), [file.objectID])
        XCTAssertEqual(file.state, .failed)
    }

    /// The writer's graph removes the draft that held the file, and the view context, which holds
    /// the draft through the file, hears of that as a deletion it has still to save. A draft's
    /// files are its by a Cascade rule (`ChatReplyDraft.attachments`), so the view context's next
    /// save (the pre-transmission save a send with files makes) must not take the file with the
    /// draft: the file is the message's by then. Both with the writer's own merge and with the
    /// automatic merge the app's view context makes.
    ///
    /// Revert-check: dropping `record.attachments = []` from the writer's `removeReplyDraft` in
    /// `GmailSendService+OffMainOptimisticGraph.swift` cascades the draft's deletion to the file.
    func testWriterGraphWithAFileInItsDraft_theViewContextsNextSave_keepsTheFileOnTheMessage() async throws {
        for automaticallyMergesChanges in [false, true] {
            let harness = try makeHarness(automaticallyMergesChanges: automaticallyMergesChanges)
            let conversation = try harness.storedConversation()
            let file = try storedFile(in: harness)
            try ChatReplyDraftStore(context: harness.viewContext).save(
                StoredChatReplyDraft(text: "A photo", targetURI: nil, recoveredEnvelope: nil),
                attachments: [file],
                conversationID: conversation.id
            )
            XCTAssertNotNil(file.replyDraft, "Precondition: the view context holds the draft through its file")
            let handle = try await harness.service.createOptimisticMessage(
                to: ["friend@example.com"],
                body: "A photo",
                subject: "Re: Plans",
                threadId: "plans-thread",
                attachments: try OutboundAttachmentContextBuilder(viewContext: harness.viewContext).buildSendAttachments(from: [file]),
                optimisticConversation: .existingConversation(.init(objectID: conversation.objectID)),
                replyMetadata: Self.replyMetadata
            )
            XCTAssertEqual(harness.routes.routes, [.offMainWriter], "Precondition (merge: \(automaticallyMergesChanges))")

            harness.service.markAttachmentsAsUploading(references: [LocalAttachmentReference(objectID: file.objectID)])
            try harness.service.persistOptimisticMessageBeforeTransmission(optimisticMessageID: handle.optimisticMessageID)

            XCTAssertFalse(harness.viewContext.hasUnsavedObjectChanges)
            XCTAssertEqual(try harness.storedCount("ChatReplyDraft"), 0)
            XCTAssertEqual(try harness.storedCount("Attachment"), 1, "The file went with the draft (merge: \(automaticallyMergesChanges))")
            let message = try XCTUnwrap(harness.service.fetchMessageSync(byID: handle.optimisticMessageID))
            XCTAssertEqual(message.attachmentsArray.map(\.objectID), [file.objectID])
            XCTAssertFalse(file.isDeleted)
        }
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
                let attachmentRequest = Attachment.fetchRequest()
                summary.attachments = try context.fetch(attachmentRequest).map { attachment in
                    let owner = attachment.message?.id == messageID ? "message"
                        : attachment.replyDraft != nil ? "draft" : "none"
                    return "\(attachment.filename):\(attachment.stateRaw):\(owner)"
                }.sorted()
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

    private func makeHarness(
        forcing route: OptimisticSendWriteRoute? = nil,
        offMainGraphWillSave: (@Sendable (NSManagedObjectContext) -> Void)? = nil,
        automaticallyMergesChanges: Bool = false
    ) throws -> Harness {
        let stack = TestCoreDataStack()
        let viewContext = stack.makeMainQueueViewContext()
        viewContext.automaticallyMergesChangesFromParent = automaticallyMergesChanges
        let routes = OptimisticWriteRouteRecorder(forcing: route)
        let fixedNow = Self.fixedNow
        let service = GmailSendService(
            viewContext: viewContext,
            stampClock: OptimisticSendClock(deviceNow: { fixedNow }, estimatedServerNow: { nil }),
            optimisticWriteRoute: { routes.route(for: $0) },
            offMainGraphWillSave: offMainGraphWillSave
        )
        return Harness(stack: stack, viewContext: viewContext, routes: routes, service: service)
    }

    /// A chat composer's file as its writer leaves it (`DraftAttachmentRowWriter`): a stored row
    /// of the app's, with no owner, the view context clean.
    private func storedFile(in harness: Harness, named filename: String = "photo.jpg") throws -> Attachment {
        let id = "local_\(UUID().uuidString)"
        let attachment = AttachmentBuilder()
            .withId(id)
            .asImage()
            .withFilename(filename)
            .queued()
            .withLocalURL(AttachmentPaths.originalPath(idOrUUID: id, ext: "jpg"))
            .build(in: harness.viewContext)
        try harness.viewContext.save()
        return attachment
    }

    /// A chat reply with a file, both in the conversation's draft, as a draft save leaves them.
    private func replyWithFileGraph(route: OptimisticSendWriteRoute) async throws -> (route: [OptimisticSendWriteRoute], summary: GraphSummary) {
        let harness = try makeHarness(forcing: route)
        let conversation = try harness.storedConversation()
        let file = try storedFile(in: harness)
        try ChatReplyDraftStore(context: harness.viewContext).save(
            StoredChatReplyDraft(text: "A photo", targetURI: nil, recoveredEnvelope: nil),
            attachments: [file],
            conversationID: conversation.id
        )
        let handle = try await harness.service.createOptimisticMessage(
            to: ["friend@example.com"],
            body: "A photo",
            subject: "Re: Plans",
            threadId: "plans-thread",
            attachments: try OutboundAttachmentContextBuilder(viewContext: harness.viewContext).buildSendAttachments(from: [file]),
            senderEmail: "me@example.com",
            senderName: "Me",
            optimisticConversation: .existingConversation(.init(objectID: conversation.objectID)),
            replyMetadata: Self.replyMetadata
        )
        // The view context's own save leaves it clean. The writer's leaves it the draft's merged
        // deletion to save, because the file it holds keeps the draft registered there: the
        // routes' documented `hasChanges` limit, which the pre-transmission save a send with
        // files makes on the main actor anyway (its `.uploading` state) commits.
        XCTAssertTrue(harness.viewContext.insertedObjects.isEmpty)
        XCTAssertTrue(harness.viewContext.updatedObjects.isEmpty)
        XCTAssertTrue(harness.viewContext.deletedObjects.allSatisfy { $0 is ChatReplyDraft })
        return (harness.routes.routes, try harness.summary(messageID: handle.optimisticMessageID))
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
    /// Every stored file: its name, its state and who owns it.
    var attachments: [String] = []
}
