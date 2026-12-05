import CoreData
import SwiftUI
import XCTest
@testable import esc_chatmail

/// A chat composer's draft save written off the main actor (architecture review 2026-11,
/// concurrency-model#3 (b)): `ReplyDraftSaveRoutePolicy`, `ChatReplyDraftStore.saveThroughWriter`
/// and what `ChatViewModel` keeps around it.
///
/// The fixture's view context is main-queue (`makeMainQueueViewContext`), as the app's is, and
/// its rows are saved before a test starts, so the first draft save finds nothing unsaved there.
/// Each fixture has its own lease coordinator, composer directory and cleanup gate.
///
/// HONEST SCOPE: the writer's save is held on its queue (`LockedDraftWriteSeam`) to stand for a
/// save that waits for another context's commit; no commit of 20,000 messages is made here, and
/// nothing here times the main thread.
@MainActor
final class ChatReplyDraftOffMainSaveTests: XCTestCase {
    // MARK: - Route

    func testReplyDraftSaveRoute_eachDoubtAlone_keepsTheSaveOnTheViewContext() {
        XCTAssertEqual(
            ReplyDraftSaveRoutePolicy.route(for: Self.routeInputs()),
            .offMainWriter,
            "A draft with nothing unsaved in the view context and the lease held is written off the main actor"
        )
        // Revert-check: dropping any one term of the guard in `ReplyDraftSaveRoutePolicy.route`
        // fails that term's line below.
        XCTAssertEqual(
            ReplyDraftSaveRoutePolicy.route(for: Self.routeInputs(hasDraftContent: false)),
            .viewContext,
            "A removal stays on the view context"
        )
        XCTAssertEqual(
            ReplyDraftSaveRoutePolicy.route(for: Self.routeInputs(viewContextHasChanges: true)),
            .viewContext,
            "A view-context save would have saved its other changes too"
        )
        XCTAssertEqual(
            ReplyDraftSaveRoutePolicy.route(for: Self.routeInputs(holdsAccountWorkLease: false)),
            .viewContext,
            "With no lease, nothing keeps account teardown from passing the write"
        )
    }

    // MARK: - Off the main thread

    func testReplyDraftSave_storedRowsAndNothingUnsaved_savesOffTheMainThreadAndReachesTheViewContext() async throws {
        let fixture = try makeFixture()
        let viewModel = fixture.openChat()
        viewModel.replyText = "Typed on the train"

        await viewModel.saveReplyDraft()

        // Revert-check: calling `draftStore.save` (the view-context save) in the
        // `.offMainWriter` case of `ChatViewModel.writeComposerToReplyDraft` saves on the main
        // thread and never reaches the writer's hook: the attempt count is 0.
        XCTAssertGreaterThan(fixture.seam.attemptCount, 0, "The save was not written through the writer")
        XCTAssertEqual(fixture.seam.mainThreadAttemptCount, 0, "The draft was saved on the main thread")
        XCTAssertEqual(try fixture.storedDraftTexts(), ["Typed on the train"])
        // Before the save returned, its rows reached the view context, which has nothing to save.
        XCTAssertFalse(fixture.viewContext.hasChanges)
        XCTAssertEqual(
            try ChatReplyDraftStore(context: fixture.viewContext).load(conversationID: fixture.conversation.id)?.0.text,
            "Typed on the train"
        )
        XCTAssertFalse(fixture.directory.hasOffMainDraftWrite(for: fixture.conversation.objectID))
    }

    /// A file the composer's own writer stored as its import finished
    /// (`ChatComposerState.attachmentRowWriter`; architecture review 2026-11, concurrency-model#3
    /// (D)) leaves nothing unsaved, so the first draft save after it is written off the main
    /// actor too, and makes the stored row the draft's.
    ///
    /// Revert-check: making `DraftAttachmentRowWriter.store` insert the row in the view context,
    /// unsaved, as every import did before, keeps this save on the view context: the attempt
    /// count is 0.
    func testReplyDraftSave_fileStoredByTheComposersWriter_isSavedOffMainTheFirstTime() async throws {
        let fixture = try makeFixture()
        let viewModel = fixture.openChat()
        let attachmentID = "local_draft-\(UUID().uuidString)"
        let stored = try await viewModel.composerState.attachmentRowWriter.store(
            DraftAttachmentRowValues(
                id: attachmentID,
                filename: "draft.txt",
                mimeType: "text/plain",
                byteSize: 4,
                localURL: AttachmentPaths.originalPath(idOrUUID: attachmentID, ext: "txt"),
                previewURL: nil,
                width: 0,
                height: 0,
                pageCount: 0
            ),
            updating: nil,
            in: fixture.viewContext
        )
        XCTAssertFalse(fixture.viewContext.hasChanges, "Precondition: the file left nothing unsaved")
        viewModel.composerState.attachments = [stored]

        await viewModel.saveReplyDraft()

        XCTAssertEqual(fixture.seam.attemptCount, 1, "The first save after the file did not go to the writer")
        XCTAssertEqual(fixture.seam.mainThreadAttemptCount, 0)
        XCTAssertEqual(try fixture.storedDraftAttachmentIDs(), [attachmentID])
        XCTAssertFalse(fixture.viewContext.hasChanges)
        XCTAssertNil(viewModel.sendErrorAlert)
    }

    /// A document import's placeholder, inserted as the file was picked, replaced by the row the
    /// composer's writer stored for it and deleted unsaved (`DraftAttachmentRowWriter.finalize`),
    /// leaves the view context `hasChanges` with nothing to save; the route reads what a save
    /// would write, so the first draft save after the import is written off the main actor.
    ///
    /// Revert-check: reading `viewContext.hasChanges` for `viewContextHasChanges` in
    /// `ChatViewModel.writeComposerToReplyDraft` keeps this save on the view context: the
    /// attempt count is 0.
    func testReplyDraftSave_afterADocumentImportThroughTheWriter_isSavedOffMain() async throws {
        let fixture = try makeFixture()
        let viewModel = fixture.openChat()
        let attachmentID = "local_draft-\(UUID().uuidString)"
        let placeholder = Attachment(context: fixture.viewContext)
        placeholder.id = attachmentID
        placeholder.filename = "Scan.pdf"
        placeholder.mimeType = "application/pdf"
        placeholder.stateRaw = Attachment.State.queued.rawValue
        viewModel.composerState.attachments = [placeholder]

        let finalized = await viewModel.composerState.attachmentRowWriter.finalize(
            DraftAttachmentRowValues(
                id: attachmentID,
                filename: "Scan.pdf",
                mimeType: "application/pdf",
                byteSize: 4,
                localURL: AttachmentPaths.originalPath(idOrUUID: attachmentID, ext: "pdf"),
                previewURL: nil,
                width: 0,
                height: 0,
                pageCount: 1
            ),
            placeholderID: attachmentID,
            in: Binding(
                get: { viewModel.composerState.attachments },
                set: { viewModel.composerState.attachments = $0 }
            ),
            viewContext: fixture.viewContext,
            generation: AttachmentAccountWorkGeneration()
        )
        XCTAssertEqual(finalized, true)
        XCTAssertTrue(fixture.viewContext.hasChanges, "Precondition: Core Data's flag after the unsaved placeholder's deletion")

        await viewModel.saveReplyDraft()

        XCTAssertEqual(fixture.seam.attemptCount, 1, "The draft save after the import did not go to the writer")
        XCTAssertEqual(fixture.seam.mainThreadAttemptCount, 0)
        XCTAssertEqual(try fixture.storedDraftAttachmentIDs(), [attachmentID])
        XCTAssertNil(viewModel.sendErrorAlert)
    }

    /// A file whose row the composer's writer is still storing is left out of every draft save
    /// until the writer has decided where the row goes (`DraftAttachmentRowWriter.isFinalizing`),
    /// then taken by the next one. A stored placeholder's finished values can reach the composer
    /// through the app's automatic merge before the writer resumes; a draft save then took a file
    /// whose import, cancelled meanwhile, removed its bytes.
    ///
    /// HONEST SCOPE: the merge that lands before the writer resumes is stood in for by setting the
    /// finished path on the composer's copy during the held write; no test can order Core Data's
    /// automatic merge against the writer's continuation.
    ///
    /// Revert-check: dropping the `isFinalizing` guard from
    /// `ChatViewModel.finalizedComposerAttachments` saves the file into the draft during the
    /// write.
    func testReplyDraftSave_duringItsFilesWrite_leavesTheFileOut_thenTakesIt() async throws {
        let fixture = try makeFixture()
        let viewModel = fixture.openChat()
        let rowSeam = LockedDraftWriteSeam()
        addTeardownBlock { rowSeam.releaseHeldSave() }
        viewModel.composerState.attachmentRowWriter.willSave = rowSeam.hook
        let attachmentID = "local_draft-\(UUID().uuidString)"
        let localURL = AttachmentPaths.originalPath(idOrUUID: attachmentID, ext: "pdf")
        // The document import's placeholder, stored by an unrelated save while its file was read.
        let placeholder = Attachment(context: fixture.viewContext)
        placeholder.id = attachmentID
        placeholder.filename = "Scan.pdf"
        placeholder.mimeType = "application/pdf"
        placeholder.stateRaw = Attachment.State.queued.rawValue
        try fixture.viewContext.save()
        viewModel.composerState.attachments = [placeholder]
        viewModel.replyText = "The scan"
        rowSeam.holdSave(attempt: 1)

        let finalize = Task {
            await viewModel.composerState.attachmentRowWriter.finalize(
                DraftAttachmentRowValues(
                    id: attachmentID,
                    filename: "Scan.pdf",
                    mimeType: "application/pdf",
                    byteSize: 4,
                    localURL: localURL,
                    previewURL: nil,
                    width: 0,
                    height: 0,
                    pageCount: 1
                ),
                placeholderID: attachmentID,
                in: Binding(
                    get: { viewModel.composerState.attachments },
                    set: { viewModel.composerState.attachments = $0 }
                ),
                viewContext: fixture.viewContext,
                generation: AttachmentAccountWorkGeneration()
            )
        }
        await waitUntil { rowSeam.isHoldingSave }
        // The finished values, as the automatic merge gives them before the writer resumes.
        placeholder.localURL = localURL
        await viewModel.saveReplyDraft()

        XCTAssertEqual(try fixture.storedDraftTexts(), ["The scan"])
        XCTAssertEqual(try fixture.storedDraftAttachmentIDs(), [], "A draft took the file while its row was being written")

        rowSeam.releaseHeldSave()
        let finalized = await finalize.value
        XCTAssertEqual(finalized, true)
        await viewModel.saveReplyDraft()
        XCTAssertEqual(try fixture.storedDraftAttachmentIDs(), [attachmentID])
    }

    func testReplyDraftSave_fileAddedSinceTheLastSave_isStoredOnTheViewContextThenKeptByTheNextSaveOffMain() async throws {
        let fixture = try makeFixture()
        let viewModel = fixture.openChat()
        let attachment = Self.makeDraftAttachment(in: fixture.viewContext)
        viewModel.replyText = "With a file"
        viewModel.composerState.attachments = [attachment]

        await viewModel.saveReplyDraft()

        // The file's row is in no save yet: the view context's save stores it with the draft.
        let attachmentID = try XCTUnwrap(attachment.id)
        XCTAssertEqual(fixture.seam.attemptCount, 0, "A draft naming an unsaved row went to the writer")
        XCTAssertNil(viewModel.sendErrorAlert)
        XCTAssertEqual(try fixture.storedDraftAttachmentIDs(), [attachmentID])

        viewModel.replyText = "With a file, and a few words"
        await viewModel.saveReplyDraft()

        // Revert-check: staging the writer's draft with no attachments in
        // `ChatReplyDraftStore.saveThroughWriter` takes the file off the stored draft here.
        XCTAssertGreaterThan(fixture.seam.attemptCount, 0, "The second save should have been written off the main actor")
        XCTAssertEqual(fixture.seam.mainThreadAttemptCount, 0)
        XCTAssertEqual(try fixture.storedDraftTexts(), ["With a file, and a few words"])
        XCTAssertEqual(try fixture.storedDraftAttachmentIDs(), [attachmentID])
        XCTAssertNil(viewModel.sendErrorAlert)
    }

    // MARK: - The view context's copy

    /// No typed text is lost across a save, a send and that send's rollback, with the draft
    /// saves written off the main actor between them. The rollback writes the reply back into
    /// the stored draft on the view context, from the view context's copy of the draft, and the
    /// stack's merge policy keeps that copy's text over the store's: it must be the text the last
    /// save wrote. The view context keeps a copy registered while the composer holds the draft's
    /// files, each of whose `replyDraft` holds the row there, as here.
    func testReplyDraftSave_offMainBetweenASendAndItsRollback_losesNoTypedText() async throws {
        // No automatic merge: only the writer's own merge refreshes the view context's copy.
        let fixture = try makeFixture(automaticallyMergesChanges: false)
        let viewModel = fixture.openChat()
        let service = fixture.makeSendService()

        viewModel.replyText = "Lunch at 1?"
        await viewModel.saveReplyDraft()
        XCTAssertGreaterThan(fixture.seam.attemptCount, 0, "Precondition: the first save was written off the main actor")

        // The tap: the composer empties, and the send's graph removes the stored draft in its
        // save.
        viewModel.replyText = ""
        let handle = try await service.createOptimisticMessage(
            to: ["friend@example.com"],
            body: "Lunch at 1?",
            subject: "Re: Plans",
            threadId: "plans-thread",
            optimisticConversation: .existingConversation(.init(objectID: fixture.conversation.objectID)),
            replyMetadata: Self.replyMetadata
        )
        XCTAssertEqual(try fixture.storedDraftTexts(), [])

        // Typed while the reply is in preflight, with a file, saved on the view context (the
        // file is a new row); then more typed, saved off the main actor over that copy.
        let attachment = Self.makeDraftAttachment(in: fixture.viewContext)
        viewModel.replyText = "Also, bring the keys"
        viewModel.composerState.attachments = [attachment]
        await viewModel.saveReplyDraft()
        let attemptsBeforeTheLastSave = fixture.seam.attemptCount
        viewModel.replyText = "Also, bring the keys and the map"
        await viewModel.saveReplyDraft()
        XCTAssertGreaterThan(
            fixture.seam.attemptCount,
            attemptsBeforeTheLastSave,
            "Precondition: the last save was written off the main actor"
        )
        XCTAssertEqual(try fixture.storedDraftTexts(), ["Also, bring the keys and the map"])
        XCTAssertNotNil(attachment.replyDraft, "Precondition: the composer's file holds the view context's copy")

        // The send is rolled back before its barrier: the reply goes back into the draft.
        let outcome = service.rollbackOptimisticMessageBeforeTransmission(
            byID: handle.optimisticMessageID,
            fallbackAttachmentReferences: []
        )

        // Revert-check: writing `ChatReplyDraftStore.saveThroughWriter`'s rows on a private
        // context that is saved without `ViewContextMergingWriter` (no merge into the view
        // context) leaves the view context's copy older than the store's, and the rollback's
        // write from it loses what the last save wrote (measured: only "Lunch at 1?" was left).
        XCTAssertEqual(outcome, .rolledBack)
        let stored = try fixture.storedDraftTexts()
        XCTAssertEqual(stored.count, 1, "One draft row: \(stored)")
        let text = try XCTUnwrap(stored.first)
        XCTAssertTrue(text.contains("Lunch at 1?"), text)
        XCTAssertTrue(text.contains("Also, bring the keys and the map"), text)
        XCTAssertEqual(try fixture.storedDraftAttachmentIDs(), [try XCTUnwrap(attachment.id)])
    }

    // MARK: - The gate

    /// A send tapped while a draft save is being written: the send's graph waits for the save,
    /// which holds the cleanup-sensitive gate until its write has landed, and then removes the
    /// draft in its own save. Had it run first, the draft would have landed after it, and the
    /// reply just sent would come back as a draft, ready to be sent again.
    func testReplyDraftSave_writtenOffMainWhenASendIsCreated_theSendWaitsForItAndRemovesTheDraft() async throws {
        let fixture = try makeFixture()
        let viewModel = fixture.openChat()
        let service = fixture.makeSendService()
        viewModel.replyText = "Reply being sent"
        fixture.seam.holdSave(attempt: 1)
        let save = Task { await viewModel.saveReplyDraft() }
        await waitUntil { fixture.seam.isHoldingSave }

        // The tap empties the composer; the send asks for the gate the save holds.
        viewModel.replyText = ""
        let sendCreatedItsGraph = Flag()
        let send = Task {
            let handle = try await service.createOptimisticMessage(
                to: ["friend@example.com"],
                body: "Reply being sent",
                subject: "Re: Plans",
                threadId: "plans-thread",
                optimisticConversation: .existingConversation(.init(objectID: fixture.conversation.objectID)),
                replyMetadata: Self.replyMetadata
            )
            sendCreatedItsGraph.isSet = true
            return handle
        }
        let sendRanDuringTheWrite = await becomesTrue(within: 0.25) { sendCreatedItsGraph.isSet }

        // Revert-check: running `draftStore.saveThroughWriter` in an unawaited `Task` in
        // `ChatViewModel.writeComposerToReplyDraft` lets the gate go before the write lands:
        // the graph runs during the write, and the draft lands after the graph's removal.
        XCTAssertFalse(sendRanDuringTheWrite, "The send's graph ran while the draft save still wrote")
        fixture.seam.releaseHeldSave()
        let handle = try await send.value
        await save.value

        XCTAssertEqual(try fixture.storedDraftTexts(), [], "The reply sent came back as a draft")
        XCTAssertNil(try ChatReplyDraftStore(context: fixture.viewContext).fetch(conversationID: fixture.conversation.id))
        XCTAssertNotNil(service.fetchMessageSync(byID: handle.optimisticMessageID))
    }

    // MARK: - The chat's writers outside the gate

    func testStoredDraftIsHeld_whileADraftSaveIsWrittenOffMain_answersHeldUntilItLands() async throws {
        let fixture = try makeFixture()
        let viewModel = fixture.openChat()
        viewModel.replyText = "Sent first"
        _ = await viewModel.sendReply()
        await viewModel.waitForScheduledReplyDraftSave()
        let request = try XCTUnwrap(fixture.coordinator.requests.last)
        XCTAssertFalse(request.storedReplyDraftIsHeld(), "Precondition: the send persisted, and nothing else holds the draft")

        viewModel.replyText = "Typed after the send"
        fixture.seam.holdSave(attempt: 1)
        let save = Task { await viewModel.saveReplyDraft() }
        await waitUntil { fixture.seam.isHoldingSave }

        // A rollback of that send asks this in its own main-actor turn, and keeps the reply as
        // "Not sent" instead of writing it into the draft the save is writing
        // (`ComposeSendOrchestrator`'s rollback before the barrier).
        // Revert-check: dropping the `hasOffMainDraftWrite` term from the `storedDraftIsHeld`
        // closure `ChatViewModel.sendReply` builds makes this false.
        XCTAssertTrue(request.storedReplyDraftIsHeld())
        XCTAssertTrue(fixture.directory.hasOffMainDraftWrite(for: fixture.conversation.objectID))

        fixture.seam.releaseHeldSave()
        await save.value
        XCTAssertFalse(request.storedReplyDraftIsHeld(), "The write has landed: a rollback may write the draft again")
        XCTAssertFalse(fixture.directory.hasOffMainDraftWrite(for: fixture.conversation.objectID))
        XCTAssertEqual(try fixture.storedDraftTexts(), ["Typed after the send"])
    }

    /// A reply's rollback before its barrier, made while a draft save of its chat is written off
    /// the main actor, keeps the reply as a "Not sent" bubble instead of writing it back into the
    /// draft the save is writing (`ComposeSendOrchestrator.rollBackBeforeTransmission`, which every
    /// pre-barrier rollback takes). A send can end so where it used to go back to the composer:
    /// nothing is lost, and Edit and resend is the way back.
    func testRollbackBeforeTheBarrier_whileADraftSaveIsWrittenOffMain_keepsTheReplyAsNotSent() async throws {
        let fixture = try makeFixture()
        let viewModel = fixture.openChat()
        let service = fixture.makeSendService()
        viewModel.replyText = "Sent first"
        _ = await viewModel.sendReply()
        await viewModel.waitForScheduledReplyDraftSave()
        let request = try XCTUnwrap(fixture.coordinator.requests.last)
        // That reply's optimistic message, as its graph stored it.
        let handle = try await service.createOptimisticMessage(
            to: ["friend@example.com"],
            body: "Sent first",
            subject: "Re: Plans",
            threadId: "plans-thread",
            optimisticConversation: .existingConversation(.init(objectID: fixture.conversation.objectID)),
            replyMetadata: Self.replyMetadata
        )

        viewModel.replyText = "Typed after the send"
        fixture.seam.holdSave(attempt: 1)
        let save = Task { await viewModel.saveReplyDraft() }
        await waitUntil { fixture.seam.isHoldingSave }

        let outcome = ComposeSendOrchestrator.rollBackBeforeTransmission(
            sendService: service,
            optimisticMessageID: handle.optimisticMessageID,
            attachmentReferences: [],
            storedReplyDraftIsHeld: request.storedReplyDraftIsHeld,
            reconciliationHooks: .none,
            error: CancellationError()
        )

        // Revert-check: dropping the `hasOffMainDraftWrite` term from the `storedDraftIsHeld`
        // closure `ChatViewModel.sendReply` builds rolls the reply back into the draft.
        XCTAssertEqual(outcome, .retainedAsNotSent)
        let message = try XCTUnwrap(service.fetchMessageSync(byID: handle.optimisticMessageID))
        XCTAssertEqual(OutboundSendDeliveryState.resolve(for: message), .notSent)

        fixture.seam.releaseHeldSave()
        await save.value
        XCTAssertEqual(try fixture.storedDraftTexts(), ["Typed after the send"], "The reply was written into the draft too")
    }

    /// Discard Draft tapped while a draft save is written off the main actor. The write lands a
    /// draft naming the composer's file, so the discard keeps the file until it can remove that
    /// draft, in the turn the write ends: at no point does the store name a file that is gone,
    /// so no process killed between the two brings the discarded draft back without its file.
    func testDiscardReplyDraft_whileASaveIsWrittenOffMain_discardsTheDraftAndItsFileWhenTheWriteEnds() async throws {
        let fixture = try makeFixture()
        let viewModel = fixture.openChat()
        let (attachment, path) = try makeDraftAttachmentWithFile(in: fixture.viewContext)
        let attachmentID = try XCTUnwrap(attachment.id)
        viewModel.replyText = "Draft one"
        viewModel.composerState.attachments = [attachment]
        await viewModel.saveReplyDraft()
        XCTAssertEqual(try fixture.storedDraftAttachmentIDs(), [attachmentID])

        viewModel.replyText = "Draft one, edited"
        fixture.seam.holdSave(attempt: 1)
        let save = Task { await viewModel.saveReplyDraft() }
        await waitUntil { fixture.seam.isHoldingSave }

        viewModel.discardReplyDraft()

        XCTAssertNil(viewModel.sendErrorAlert)
        XCTAssertEqual(viewModel.replyText, "")
        XCTAssertEqual(viewModel.composerState.attachments, [])
        // Revert-check: dropping the `hasOffMainDraftWrite` branch from
        // `ChatViewModel.discardReplyDraft` deletes the stored draft while the save still writes
        // it, and the save then stores the discarded text again.
        XCTAssertEqual(try fixture.storedDraftTexts(), ["Draft one"], "Discard Draft deleted the draft the save was writing")
        // Revert-check: deleting the composer's files at the tap while the write runs (c5cdc18f:
        // `discardUnsentAttachments`) leaves the stored draft naming a file that is gone.
        XCTAssertNotNil(AttachmentPaths.loadData(from: path), "The stored draft names a file the discard deleted")

        fixture.seam.releaseHeldSave()
        await save.value

        // Revert-check: no discard from `ChatReplyComposerDirectory.endOffMainDraftWrite` leaves
        // the draft the write landed, naming the file, for whichever save comes next.
        XCTAssertEqual(try fixture.storedDraftTexts(), [], "The draft the write landed outlived the discard")
        XCTAssertNil(AttachmentPaths.loadData(from: path), "The discarded file was kept")
        XCTAssertNil(viewModel.sendErrorAlert)

        await viewModel.waitForScheduledReplyDraftSave()
        XCTAssertEqual(try fixture.storedDraftTexts(), [])
    }

    func testEditFailedReply_whileASaveIsWrittenOffMain_isRefusedAndKeepsTheFailedReply() async throws {
        let fixture = try makeFixture()
        let service = fixture.makeSendService()
        let failed = try await service.createOptimisticMessage(
            to: ["friend@example.com"],
            body: "Earlier reply",
            subject: "Re: Plans",
            threadId: "plans-thread",
            optimisticConversation: .existingConversation(.init(objectID: fixture.conversation.objectID)),
            replyMetadata: Self.replyMetadata
        )
        service.retainDefinitelyUnsentOptimisticMessage(byID: failed.optimisticMessageID, fallbackAttachmentReferences: [])
        let viewModel = fixture.openChat()
        viewModel.replyText = "Started typing"
        fixture.seam.holdSave(attempt: 1)
        let save = Task { await viewModel.saveReplyDraft() }
        await waitUntil { fixture.seam.isHoldingSave }
        // Then deleted it, which leaves the composer empty while the save still writes.
        viewModel.replyText = ""

        let edited = viewModel.editFailedReply(messageObjectID: failed.optimisticMessageObjectID)

        // Revert-check: dropping the `hasOffMainDraftWrite` guard from
        // `ChatViewModel.editFailedReply` runs `ChatReplyDraftStore.recover`, which writes the
        // draft slot the save is writing and deletes the failed bubble.
        XCTAssertFalse(edited)
        XCTAssertEqual(viewModel.sendErrorAlert?.title, "Draft Still Saving")
        XCTAssertEqual(viewModel.replyText, "")

        fixture.seam.releaseHeldSave()
        await save.value
        XCTAssertNotNil(service.fetchMessageSync(byID: failed.optimisticMessageID), "The failed reply is still there to edit")
    }

    // MARK: - A write that fails

    /// A draft save written off the main actor that throws: the file's row was deleted by another
    /// context, which the view context has not heard of yet, so the writer cannot find it. The
    /// save writes nothing, and its lease, its record in the directory and its claim on the
    /// composer all end with it, so the save is owed again and teardown is not held up.
    func testReplyDraftSave_writeOffMainThatThrows_endsItsLeaseAndItsWriteAndIsOwedAgain() async throws {
        // No automatic merge: the view context keeps the file's row as it was.
        let fixture = try makeFixture(automaticallyMergesChanges: false)
        let viewModel = fixture.openChat()
        let tracker = fixture.directory.draftWriteTracker
        let attachment = Self.makeDraftAttachment(in: fixture.viewContext)
        viewModel.replyText = "With a file"
        viewModel.composerState.attachments = [attachment]
        await viewModel.saveReplyDraft()
        try fixture.deleteInAnotherContext(attachment.objectID)
        XCTAssertFalse(fixture.viewContext.hasChanges, "Precondition: the next save is written off the main actor")

        viewModel.replyText = "With a file, and more"
        // Let the one debounce for this edit fire and finish. Its failure is real:
        // the writer cannot find the deleted attachment. No composer mutation follows,
        // so there is no later debounced save that can race the termination flush.
        await waitUntil { viewModel.sendErrorAlert?.title == "Couldn’t Save Draft" }
        await waitUntil { !tracker.hasOutstandingWrites }
        XCTAssertEqual(try fixture.storedDraftTexts(), ["With a file"])
        viewModel.sendErrorAlert = nil

        // Read the unchanged composer again and fail again. This clears the dirty bit
        // before the write and must restore it in the catch, even if the write is slow.
        await viewModel.saveReplyDraft()
        XCTAssertEqual(viewModel.sendErrorAlert?.title, "Couldn’t Save Draft")
        XCTAssertEqual(fixture.seam.attemptCount, 0, "The write found the file and saved")
        XCTAssertFalse(fixture.directory.hasOffMainDraftWrite(for: fixture.conversation.objectID))
        XCTAssertFalse(tracker.hasOutstandingWrites, "No debounced retry is pending")
        viewModel.sendErrorAlert = nil
        fixture.directory.flushPresentedDraftsForTermination()
        XCTAssertTrue(tracker.hasOutstandingWrites, "The failed save is not owed again")
        await waitUntil { !tracker.hasOutstandingWrites }

        // The failed write released its account lease, so teardown can finish.
        let quiesced = Flag()
        let quiescence = Task {
            await fixture.accountWork.beginQuiescence()
            quiesced.isSet = true
        }
        await waitUntil { quiesced.isSet }
        if quiesced.isSet { await quiescence.value }
        await fixture.accountWork.endQuiescence()

        // With the file gone from the composer, the text is saved.
        viewModel.composerState.attachments = []
        await viewModel.saveReplyDraft()
        XCTAssertEqual(try fixture.storedDraftTexts(), ["With a file, and more"])
    }

    func testReplyDraft_typedJustBeforeTracking_startsItsSaveDuringTracking() async throws {
        let fixture = try makeFixture()
        let first = fixture.openChat()
        let tracker = fixture.directory.draftWriteTracker
        fixture.seam.holdSave(attempt: 1)
        first.replyText = "Saved during tracking"
        #if os(iOS)
        let mode = RunLoop.Mode("UITrackingRunLoopMode")
        #else
        let mode = RunLoop.Mode("NSEventTrackingRunLoopMode")
        #endif
        CFRunLoopAddCommonMode(CFRunLoopGetMain(), CFRunLoopMode(mode.rawValue as CFString))
        let beganDuringTracking: Bool = await withCheckedContinuation { continuation in
            RunLoop.main.perform(inModes: [.default]) {
                let timer = Timer(timeInterval: 0.05, repeats: true) { _ in }
                RunLoop.main.add(timer, forMode: mode)
                let end = Date().addingTimeInterval(0.8)
                while Date() < end { _ = RunLoop.main.run(mode: mode, before: end) }
                timer.invalidate()
                continuation.resume(returning: fixture.seam.isHoldingSave)
            }
        }
        XCTAssertTrue(beganDuringTracking, "The draft save must start before tracking ends")
        fixture.seam.releaseHeldSave()
        await waitUntil { !tracker.hasOutstandingWrites }
        first.composerDidDisappear()
        await first.waitForScheduledReplyDraftSave()
        let reopened = fixture.openChat()
        XCTAssertEqual(reopened.replyText, "Saved during tracking")
        XCTAssertEqual(try fixture.storedDraftTexts(), ["Saved during tracking"])
    }

    func testReplyDraft_ordinaryDebouncePersistsBeforeTermination_flushOwesNothing() async throws {
        let fixture = try makeFixture()
        let viewModel = fixture.openChat()
        let tracker = fixture.directory.draftWriteTracker
        viewModel.replyText = "Saved before quit"
        await waitUntil { fixture.seam.attemptCount > 0 }
        await waitUntil { !tracker.hasOutstandingWrites }
        XCTAssertEqual(try fixture.storedDraftTexts(), ["Saved before quit"])
        fixture.directory.flushPresentedDraftsForTermination()
        XCTAssertFalse(tracker.hasOutstandingWrites)
    }

    // MARK: - A composer created during the write

    /// Chat A, B, A on the Mac's arrow keys while the left composer's save is being written: the
    /// new composer takes the draft from the one that left, as it does while the save waits for
    /// the gate. The store still has the older draft until the write lands.
    func testReplyDraft_chatReopenedWhileTheLeftComposersSaveIsWrittenOffMain_takesOverItsText() async throws {
        let fixture = try makeFixture()
        let first = fixture.openChat()
        first.replyText = "See you at"
        await first.saveReplyDraft()

        first.replyText = "See you at noon"
        fixture.seam.holdSave(attempt: 2)
        first.composerDidDisappear()
        await waitUntil { fixture.seam.isHoldingSave }
        let reopened = fixture.openChat()

        // Revert-check: dropping `replyDraftSaveIsBeingWritten` from the guard of
        // `ChatViewModel.handOverOwedReplyDraft` loads the stored "See you at" here: the save
        // that read "noon" has not landed, and once it has, the new composer's own saves write
        // over it.
        XCTAssertEqual(reopened.replyText, "See you at noon")
        XCTAssertEqual(first.replyText, "", "The composer that left has given the draft away")

        fixture.seam.releaseHeldSave()
        await first.waitForScheduledReplyDraftSave()
        await reopened.waitForScheduledReplyDraftSave()
        XCTAssertEqual(try fixture.storedDraftTexts(), ["See you at noon"])
    }

    // MARK: - The Mac's quit

    // HONEST SCOPE: the quit itself (`MacAppDelegate.applicationShouldTerminate`) is not run: no
    // Mac app may be launched here. This pins the flush it calls and the count it waits on.
    func testReplyDraft_flushedForTerminationWhileASaveIsWrittenOffMain_waitsForItAndSavesWhatWasTypedSince() async throws {
        let fixture = try makeFixture()
        let viewModel = fixture.openChat()
        let tracker = fixture.directory.draftWriteTracker
        viewModel.replyText = "Typed before the save read it"
        fixture.seam.holdSave(attempt: 1)
        viewModel.scheduleReplyDraftSave()
        await waitUntil { fixture.seam.isHoldingSave }

        // Revert-check: running `draftStore.saveThroughWriter` in an unawaited `Task` in
        // `ChatViewModel.writeComposerToReplyDraft` ends the counted task before the write
        // lands, and the quit stops waiting for it.
        XCTAssertTrue(tracker.hasOutstandingWrites, "The quit would not wait for the save being written")

        // Typed during the write, then Cmd-Q before the 350 ms debounce.
        viewModel.replyText = "Typed before the save read it, and after"
        fixture.directory.flushPresentedDraftsForTermination()

        // Revert-check: clearing `replyDraftSaveIsOwed` only once the write has landed (in
        // `ChatViewModel.readAndWriteComposerToReplyDraft`), the archive's first reading of (b),
        // makes the flush take the write for a save still to read the composer: it starts
        // nothing, and what was typed during the write is lost at the quit.
        XCTAssertEqual(tracker.outstandingWriteCount, 2, "The flush did not save what was typed during the write")

        fixture.seam.releaseHeldSave()
        await waitUntil { !tracker.hasOutstandingWrites }
        XCTAssertEqual(try fixture.storedDraftTexts(), ["Typed before the save read it, and after"])
    }

    // MARK: - Account teardown

    /// Account teardown's quiescence waits for the save's lease, so the write lands before the
    /// store is replaced; a save asked for while teardown holds the boundary is written on the
    /// view context, in the turn that reads the composer, as every save was before.
    func testReplyDraftSave_writtenOffMain_holdsAccountTeardownUntilItLands() async throws {
        let fixture = try makeFixture()
        let viewModel = fixture.openChat()
        viewModel.replyText = "Typed before the sign-out"
        fixture.seam.holdSave(attempt: 1)
        let save = Task { await viewModel.saveReplyDraft() }
        await waitUntil { fixture.seam.isHoldingSave }

        let quiesced = Flag()
        let quiescence = Task {
            await fixture.accountWork.beginQuiescence()
            quiesced.isSet = true
        }
        await waitUntil { await fixture.accountWork.makeAccountWorkRequest() == nil }
        let quiescedDuringTheWrite = await becomesTrue(within: 0.25) { quiesced.isSet }

        // Revert-check: taking no lease in `ChatViewModel.saveReplyDraftWithoutCleanupInterleaving`
        // (and routing as if one were held) lets quiescence finish while the write is still to
        // land, which a sign-out follows with the store's reset.
        XCTAssertFalse(quiescedDuringTheWrite, "Account teardown went on while the draft save still wrote")
        fixture.seam.releaseHeldSave()
        await quiescence.value
        await save.value
        XCTAssertEqual(try fixture.storedDraftTexts(), ["Typed before the sign-out"])

        // Inside teardown no lease is granted: the save is made on the view context.
        let attemptsBeforeTheTeardownSave = fixture.seam.attemptCount
        viewModel.replyText = "Typed during the teardown"
        await viewModel.saveReplyDraft()
        XCTAssertEqual(fixture.seam.attemptCount, attemptsBeforeTheTeardownSave, "A save went to the writer with no lease")
        XCTAssertEqual(try fixture.storedDraftTexts(), ["Typed during the teardown"])
        await fixture.accountWork.endQuiescence()
    }

    // MARK: - Fixture

    private struct Fixture {
        let stack: TestCoreDataStack
        let viewContext: NSManagedObjectContext
        let conversation: Conversation
        let serializer: ConversationRollupMutationSerializer
        let directory: ChatReplyComposerDirectory
        let accountWork: SyncRunCoordinator
        let coordinator: PersistingOutboundCoordinator
        let seam: LockedDraftWriteSeam
        let chatDependencies: ChatDependencies

        /// The view model a new `ChatView` creates for the chat.
        @MainActor
        func openChat() -> ChatViewModel {
            let viewModel = ChatViewModel(
                conversation: conversation,
                chatDependencies: chatDependencies,
                conversationMutationSerializer: serializer,
                composerDirectory: directory,
                accountWorkCoordinator: accountWork
            )
            viewModel.offMainReplyDraftWillSave = seam.hook
            return viewModel
        }

        /// A send service on the same view context and gate.
        @MainActor
        func makeSendService() -> GmailSendService {
            GmailSendService(viewContext: viewContext, conversationMutationSerializer: serializer)
        }

        /// Every stored draft row's text, read on a context of its own.
        func storedDraftTexts() throws -> [String] {
            let context = stack.newBackgroundContext()
            return try context.performAndWait {
                let rows = try context.fetch(NSFetchRequest<ChatReplyDraft>(entityName: "ChatReplyDraft"))
                return try rows.map { row in
                    guard let data = row.data else { return "" }
                    return try JSONDecoder().decode(StoredChatReplyDraft.self, from: data).text
                }
            }
        }

        /// Deletes a stored row on a context of its own and saves.
        func deleteInAnotherContext(_ objectID: NSManagedObjectID) throws {
            let context = stack.newBackgroundContext()
            try context.performAndWait {
                context.delete(try context.existingObject(with: objectID))
                try context.save()
            }
        }

        /// The stored draft's attachments' IDs, read on a context of its own.
        func storedDraftAttachmentIDs() throws -> [String] {
            let context = stack.newBackgroundContext()
            return try context.performAndWait {
                let rows = try context.fetch(NSFetchRequest<ChatReplyDraft>(entityName: "ChatReplyDraft"))
                return rows.flatMap { ($0.attachments ?? []).map(\.id) }.compactMap { $0 }.sorted()
            }
        }
    }

    private func makeFixture(automaticallyMergesChanges: Bool = true) throws -> Fixture {
        let stack = TestCoreDataStack()
        let viewContext = stack.makeMainQueueViewContext()
        // As the app's: another context's save reaches it by itself.
        viewContext.automaticallyMergesChangesFromParent = automaticallyMergesChanges
        let conversation = ConversationBuilder().visible().recentlyActive().build(in: viewContext)
        _ = MessageBuilder()
            .withId("draft-target-\(UUID().uuidString)")
            .withSubject("Plans")
            .withSender(email: "friend@example.com", name: "Friend")
            .read()
            .hoursAgo(1)
            .inConversation(conversation)
            .build(in: viewContext)
        try viewContext.save()

        let authSession = AuthSession(
            tokenManagerProvider: { MockTokenManager() },
            keychainService: MockKeychainService(),
            userDefaults: UserDefaults(suiteName: "ChatReplyDraftOffMainSaveTests.\(UUID().uuidString)")!,
            clearConversationCaches: {},
            cleanupDownloads: {},
            resetCoreDataStore: {},
            clearAttachmentCache: {}
        )
        authSession.userEmail = "me@example.com"
        let coordinator = PersistingOutboundCoordinator()
        let tokenManager = MockTokenManager()
        let dependencies = Dependencies(
            coreDataStack: CoreDataStack(persistentContainerForTesting: stack.persistentContainer),
            keychainService: MockKeychainService(),
            authSession: authSession,
            tokenManager: tokenManager,
            gmailAPIClient: GmailAPIClient(tokenManager: tokenManager),
            contactsResolver: NobodyContactsResolver(),
            outboundMessageCoordinator: coordinator
        )
        let made = dependencies.makeChatDependencies()
        let chatDependencies = ChatDependencies(
            session: made.session,
            content: made.content,
            messaging: made.messaging,
            contacts: made.contacts,
            storage: ChatStorageDependencies(
                viewContext: viewContext,
                makeBackgroundContext: { stack.newBackgroundContext() }
            ),
            fullEmailOpener: made.fullEmailOpener
        )
        let seam = LockedDraftWriteSeam()
        // A held save must never outlive its test.
        addTeardownBlock { seam.releaseHeldSave() }
        return Fixture(
            stack: stack,
            viewContext: viewContext,
            conversation: conversation,
            serializer: ConversationRollupMutationSerializer(),
            directory: ChatReplyComposerDirectory(),
            accountWork: SyncRunCoordinator(),
            coordinator: coordinator,
            seam: seam,
            chatDependencies: chatDependencies
        )
    }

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

    private static func routeInputs(
        hasDraftContent: Bool = true,
        viewContextHasChanges: Bool = false,
        holdsAccountWorkLease: Bool = true
    ) -> ReplyDraftSaveRouteInputs {
        ReplyDraftSaveRouteInputs(
            hasDraftContent: hasDraftContent,
            viewContextHasChanges: viewContextHasChanges,
            holdsAccountWorkLease: holdsAccountWorkLease
        )
    }

    private static func makeDraftAttachment(in context: NSManagedObjectContext) -> Attachment {
        let attachmentID = "local_draft-\(UUID().uuidString)"
        return AttachmentBuilder()
            .withId(attachmentID)
            .withFilename("draft.txt")
            .withLocalURL(AttachmentPaths.originalPath(idOrUUID: attachmentID, ext: "txt"))
            .build(in: context)
    }

    /// A composer attachment with a file of the app's on disk, removed when the test ends.
    private func makeDraftAttachmentWithFile(in context: NSManagedObjectContext) throws -> (Attachment, String) {
        AttachmentPaths.setupDirectories()
        let attachmentID = "local_draft-\(UUID().uuidString)"
        let path = AttachmentPaths.originalPath(idOrUUID: attachmentID, ext: "txt")
        XCTAssertTrue(AttachmentPaths.saveData(Data("A file of the draft".utf8), to: path))
        addTeardownBlock { AttachmentPaths.deleteFile(at: path) }
        let attachment = AttachmentBuilder()
            .withId(attachmentID)
            .withFilename("draft.txt")
            .withLocalURL(path)
            .build(in: context)
        return (attachment, path)
    }

    /// Whether `condition` becomes true within `duration`, without failing when it does not:
    /// for what must not happen while a save is held.
    private func becomesTrue(
        within duration: TimeInterval,
        pollIntervalNanoseconds: UInt64 = 10_000_000,
        condition: @escaping () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(duration)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
        return await condition()
    }

    private func waitUntil(
        timeout: TimeInterval = 5.0,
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
}

/// Whether something a test started has got past a point.
@MainActor
private final class Flag {
    var isSet = false
}

/// Builds each request, keeps it, and reports its optimistic message persisted at once, as a
/// send whose graph was saved does. Nothing is transmitted and nothing is stored: the result
/// names a message of a stack of its own.
@MainActor
private final class PersistingOutboundCoordinator: OutboundMessageCoordinating {
    private(set) var requests: [OutboundMessageRequest] = []
    private let resultStack = TestCoreDataStack()
    private let result: OutboundMessageResult

    init() {
        let context = resultStack.makeMainQueueViewContext()
        let message = context.insertTestObject(Message.self)
        message.id = "optimistic-\(UUID().uuidString)"
        try? context.obtainPermanentIDs(for: [message])
        result = OutboundMessageResult(
            optimisticMessageID: message.id,
            optimisticMessageObjectID: message.objectID,
            conversationReference: nil
        )
    }

    func send(
        preparing requestBuilder: @escaping @MainActor () async throws -> OutboundMessageRequest,
        reconciliationHooks: OutboundMessageReconciliationHooks,
        onOptimisticMessagePersisted: (@MainActor (OutboundMessageResult) -> Void)?
    ) async throws -> OutboundMessageResult? {
        let request = try await requestBuilder()
        requests.append(request)
        onOptimisticMessagePersisted?(result)
        return result
    }
}
