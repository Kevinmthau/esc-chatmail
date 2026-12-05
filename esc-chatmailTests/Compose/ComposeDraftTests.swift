import CoreData
import XCTest
@testable import esc_chatmail

/// The unsent compose sheet's stored draft (`UnsentComposeDraft`, `ComposeDraftStore`;
/// architecture review 2026-11, outbound-and-actions#5). A New Message, a new email or a Forward
/// held everything in memory, so a process kill, a crash or a Mac quit with the sheet open lost
/// its recipients, text and attachments.
///
/// The send rules it follows: the row is deleted only in the optimistic send's own save and
/// written back only in a `.rollBackToComposer` rollback's save, never at admission or after the
/// barrier, so a crash leaves a draft or a send, never both and never neither.
///
/// HONEST SCOPE: no process is killed. The re-open is the policy and the directory, not a
/// launch; the Mac's quit flush is pinned from source text.
@MainActor
final class ComposeDraftTests: XCTestCase {
    private static let recipient = "friend@example.com"

    private var stack: TestCoreDataStack!
    private var context: NSManagedObjectContext!
    private var store: ComposeDraftStore!

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack(storeKind: .sqlite)
        context = stack.makeMainQueueViewContext()
        store = ComposeDraftStore(context: context)
    }

    override func tearDown() {
        store = nil
        context = nil
        stack = nil
        super.tearDown()
    }

    // MARK: - The store

    func testSave_thenLoadOnAFreshContext_returnsTheDraftAndTheAttachmentsItOwns() throws {
        let attachment = AttachmentBuilder().withId("local_photo-\(UUID().uuidString)").withFilename("photo.jpg").build(in: context)
        let draftID = UUID()

        try store.save(snapshot(body: "Dinner on Friday?"), attachments: [attachment], draftID: draftID)

        let fresh = stack.makeMainQueueViewContext()
        let loaded = try XCTUnwrap(ComposeDraftStore(context: fresh).loadNewest())
        XCTAssertEqual(loaded.draftID, draftID)
        XCTAssertEqual(loaded.snapshot, snapshot(body: "Dinner on Friday?"))
        XCTAssertEqual(loaded.attachments.map(\.id), [attachment.id])
    }

    /// One stored draft a store: a newer sheet's save replaces another's.
    func testSave_ofAnotherSheet_replacesTheEarlierDraft() throws {
        try store.save(snapshot(body: "First"), attachments: [], draftID: UUID())
        let newer = UUID()

        try store.save(snapshot(body: "Second"), attachments: [], draftID: newer)

        let rows = try ComposeDraftStore(context: stack.makeMainQueueViewContext()).fetchAll()
        XCTAssertEqual(rows.map(\.id), [newer])
    }

    /// The daily row sweep keeps an attachment a stored draft owns.
    ///
    /// Revert-check: drop `composeDraft == nil` from `AttachmentPredicates.orphaned` (the
    /// draft's attachment is deleted).
    func testRowSweep_keepsTheAttachmentsAStoredDraftOwns() throws {
        let owned = AttachmentBuilder().withId("local_owned-\(UUID().uuidString)").build(in: context)
        let orphan = AttachmentBuilder().withId("local_orphan-\(UUID().uuidString)").build(in: context)
        try store.save(snapshot(), attachments: [owned], draftID: UUID())
        try context.save()

        let cleanupContext = stack.newBackgroundContext()
        let deleted = try cleanupContext.performAndWait {
            try DatabaseMaintenanceService.deleteOrphanedAttachments(
                in: cleanupContext,
                leases: ComposeAttachmentLeaseRegistry()
            )
        }

        XCTAssertTrue(deleted.contains(orphan.objectID), "Positive control: the sweep deletes an orphan")
        XCTAssertFalse(deleted.contains(owned.objectID))
    }

    // MARK: - The send's transaction

    /// The optimistic send deletes the draft in its own save: a crash after it leaves the send
    /// and no draft. The attachment is the message's, not deleted with the row.
    ///
    /// Revert-check: drop `composeDraftStore.remove(draftID:)` from
    /// `GmailSendService.persistOptimisticSendMutationAndGraph` (the draft is still stored).
    func testOptimisticSend_deletesTheDraftInItsOwnSave_keepingItsAttachmentForTheMessage() async throws {
        let attachment = AttachmentBuilder().withId("local_send-\(UUID().uuidString)").withFilename("notes.txt").build(in: context)
        let draftID = UUID()
        try store.save(snapshot(), attachments: [attachment], draftID: draftID)
        let service = GmailSendService(viewContext: context)

        let handle = try await sendCompose(attachment: attachment, draftID: draftID, with: service)

        XCTAssertFalse(context.hasChanges, "Positive control: the send's save made")
        let fresh = stack.makeMainQueueViewContext()
        XCTAssertTrue(try ComposeDraftStore(context: fresh).fetchAll().isEmpty)
        let sent = try XCTUnwrap(fresh.existingObject(with: attachment.objectID) as? Attachment)
        XCTAssertEqual(sent.message?.id, handle.optimisticMessageID)
        XCTAssertNil(sent.composeDraft)
    }

    /// A rollback to the composer writes the draft back in its own save, with the attachment
    /// it took back from the message: a crash after it leaves the draft and no send.
    ///
    /// Revert-check: drop the `restoreComposeDraft` call in the found-message branch of
    /// `GmailSendService.rollbackOptimisticMessageBeforeTransmission` (no draft is stored).
    func testRollbackToTheComposer_writesTheDraftBackInItsOwnSave_withItsAttachment() async throws {
        let attachment = AttachmentBuilder().withId("local_rollback-\(UUID().uuidString)").withFilename("notes.txt").build(in: context)
        let draftID = UUID()
        try store.save(snapshot(body: "Keep me"), attachments: [attachment], draftID: draftID)
        let service = GmailSendService(viewContext: context)
        let handle = try await sendCompose(attachment: attachment, draftID: draftID, with: service, body: "Keep me")

        let outcome = service.rollbackOptimisticMessageBeforeTransmission(
            byID: handle.optimisticMessageID,
            fallbackAttachmentReferences: []
        )

        XCTAssertEqual(outcome, .rolledBack)
        XCTAssertFalse(context.hasChanges, "Positive control: the rollback's save made")
        let fresh = stack.makeMainQueueViewContext()
        let restored = try XCTUnwrap(ComposeDraftStore(context: fresh).loadNewest())
        XCTAssertEqual(restored.draftID, draftID)
        XCTAssertEqual(restored.snapshot.body, "Keep me")
        XCTAssertEqual(restored.attachments.map(\.id), [attachment.id])
        XCTAssertEqual(try fresh.count(for: Message.fetchRequest()), 0, "And no send")
    }

    /// Past the barrier nothing is written back: a send admitted for transmission keeps the
    /// draft gone, whatever happens to it after.
    ///
    /// Revert-check: drop the `composeDraftsAwaitingAdmission` removal from
    /// `GmailSendService.recordRemoteSendAdmission` (the draft is written back).
    func testAdmission_forgetsTheDraft_soNothingWritesItBack() async throws {
        let draftID = UUID()
        try store.save(snapshot(), attachments: [], draftID: draftID)
        let service = GmailSendService(viewContext: context)
        let handle = try await sendCompose(attachment: nil, draftID: draftID, with: service)

        try service.recordRemoteSendAdmission(optimisticMessageID: handle.optimisticMessageID)
        service.rollbackOptimisticMessageBeforeTransmission(byID: handle.optimisticMessageID, fallbackAttachmentReferences: [])

        XCTAssertTrue(try ComposeDraftStore(context: stack.makeMainQueueViewContext()).fetchAll().isEmpty)
    }

    /// An admission whose marker write throws leaves the send before the barrier, and its
    /// rollback to the composer writes the draft back: a draft or a send, never neither
    /// (the reviewer's probe B, where the forward's recovered message is missing).
    ///
    /// Revert-check: forget the hand-off before `recordRemoteSendState` in
    /// `GmailSendService.recordRemoteSendAdmission` (no draft and no message are left).
    func testAdmissionWhoseMarkerWriteFails_thenTheRollback_writesTheDraftBack() async throws {
        let draftID = UUID()
        let forwardSnapshot = StoredComposeDraft(
            kind: .forward,
            recipients: [.init(email: Self.recipient, displayName: nil)],
            recipientInput: "",
            subject: "Fwd: x",
            body: "Note",
            forward: .init(plainTextBody: "Original", htmlBody: nil, recoveredMessageID: "missing-source")
        )
        try store.save(forwardSnapshot, attachments: [], draftID: draftID)
        let service = GmailSendService(viewContext: context)
        let handle = try await service.createOptimisticMessage(
            to: [Self.recipient],
            body: "Note",
            subject: "Fwd: x",
            attachments: [],
            optimisticConversation: .participantHash(calculateParticipantHash(from: [normalizedEmail(Self.recipient)])),
            forwardEnvelope: StoredForwardEnvelope(
                recipientEmails: [Self.recipient],
                subject: "Fwd: x",
                authoredBody: "Note",
                forwardedPlainTextBody: "Original",
                forwardedHTMLBody: nil,
                replacingUnsentMessageID: "missing-source"
            ),
            composeDraft: ComposeDraftHandOff(draftID: draftID, snapshot: forwardSnapshot)
        )
        XCTAssertTrue(try store.fetchAll().isEmpty, "Positive control: the optimistic save took the draft")

        XCTAssertThrowsError(
            try service.recordRemoteSendAdmission(optimisticMessageID: handle.optimisticMessageID),
            "Positive control: the marker write is refused"
        )
        service.rollbackOptimisticMessageBeforeTransmission(byID: handle.optimisticMessageID, fallbackAttachmentReferences: [])

        let fresh = stack.makeMainQueueViewContext()
        let restored = try XCTUnwrap(try ComposeDraftStore(context: fresh).loadNewest())
        XCTAssertEqual(restored.draftID, draftID)
        XCTAssertEqual(restored.snapshot, forwardSnapshot)
        XCTAssertEqual(try fresh.count(for: Message.fetchRequest()), 0)
    }

    /// A Forward's draft writes the forwarded email once a row: a later save writes the sheet's
    /// own fields and neither encodes nor writes the forwarded email again, whatever it is
    /// handed (the sheet hands the same one every time).
    ///
    /// Revert-check: drop the `record.forwardData == nil` condition from
    /// `ComposeDraftStore.write` (the later save writes the other forward over the first).
    func testForwardDraft_writesTheForwardedEmailOnce() throws {
        let draftID = UUID()
        let first = StoredComposeDraft.Forward(plainTextBody: "Original", htmlBody: "<p>Original</p>", recoveredMessageID: nil)
        let other = StoredComposeDraft.Forward(plainTextBody: "Other", htmlBody: "<p>Other</p>", recoveredMessageID: nil)
        func forwardSnapshot(body: String, forward: StoredComposeDraft.Forward) -> StoredComposeDraft {
            StoredComposeDraft(
                kind: .forward,
                recipients: [.init(email: Self.recipient, displayName: nil)],
                recipientInput: "",
                subject: "Fwd: x",
                body: body,
                forward: forward
            )
        }
        try store.save(forwardSnapshot(body: "First", forward: first), attachments: [], draftID: draftID)
        let record = try XCTUnwrap(try store.fetch(draftID: draftID))
        XCTAssertNotNil(record.forwardData)

        try store.save(forwardSnapshot(body: "Second", forward: other), attachments: [], draftID: draftID, persist: false)

        XCTAssertEqual(Set(record.changedValues().keys), ["data", "updatedAt"])
        try context.save()
        let reopened = try XCTUnwrap(try ComposeDraftStore(context: stack.makeMainQueueViewContext()).loadNewest())
        XCTAssertEqual(reopened.snapshot, forwardSnapshot(body: "Second", forward: first))
    }

    /// The reviewer's probe D: an optimistic save that fails puts a Forward's draft back with
    /// its forwarded email, so a later save of the view context commits a draft that opens
    /// again.
    ///
    /// Revert-check: drop `restored.forwardData = …` from the catch in
    /// `GmailSendService.persistOptimisticSendMutationAndGraph` (the row is kept, and skipped).
    func testFailedOptimisticSave_putsAForwardDraftBackWithItsForwardedEmail() async throws {
        let draftID = UUID()
        let forwardSnapshot = StoredComposeDraft(
            kind: .forward,
            recipients: [.init(email: Self.recipient, displayName: nil)],
            recipientInput: "",
            subject: "Fwd: x",
            body: "Note",
            forward: .init(plainTextBody: "Original", htmlBody: "<p>Original</p>", recoveredMessageID: nil)
        )
        try store.save(forwardSnapshot, attachments: [], draftID: draftID)
        // A pending row that fails validation (no `id`) makes the optimistic save throw.
        let invalid = UnsentComposeDraft(context: context)
        let service = GmailSendService(viewContext: context)
        do {
            _ = try await service.createOptimisticMessage(
                to: [Self.recipient],
                body: "Note",
                subject: "Fwd: x",
                attachments: [],
                optimisticConversation: .participantHash(calculateParticipantHash(from: [normalizedEmail(Self.recipient)])),
                forwardEnvelope: StoredForwardEnvelope(
                    recipientEmails: [Self.recipient],
                    subject: "Fwd: x",
                    authoredBody: "Note",
                    forwardedPlainTextBody: "Original",
                    forwardedHTMLBody: "<p>Original</p>",
                    replacingUnsentMessageID: nil
                ),
                composeDraft: ComposeDraftHandOff(draftID: draftID, snapshot: forwardSnapshot)
            )
            XCTFail("Positive control: the optimistic save fails")
        } catch {}
        context.delete(invalid)
        try context.save()

        let reopened = try XCTUnwrap(try ComposeDraftStore(context: stack.makeMainQueueViewContext()).loadNewest())
        XCTAssertEqual(reopened.draftID, draftID)
        XCTAssertEqual(reopened.snapshot, forwardSnapshot)
    }

    /// A discard whose save fails is rolled back, so the draft owns its attachment again and
    /// the clear after it spares the file the store still names.
    ///
    /// Revert-check: drop `context.rollback()` from `ComposeDraftStore.discard` (the clear
    /// unlinks the file of an attachment the stored draft still owns).
    func testDiscardWhoseSaveFails_leavesTheStoredDraftsAttachmentFile() async throws {
        let failing = FailingSaveViewContext(concurrencyType: .mainQueueConcurrencyType)
        failing.persistentStoreCoordinator = stack.persistentContainer.persistentStoreCoordinator
        failing.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        let sheet = makeSheet(viewContext: failing)
        sheet.viewModel.presentationDidAppear()
        sheet.viewModel.setupForMode()
        let (attachment, fileURL) = try makeLocalAttachment(named: "notes.txt", in: failing)
        sheet.viewModel.addAttachment(attachment)
        sheet.viewModel.body = "Kept on a failed discard"
        sheet.viewModel.scheduleDraftSave()
        await sheet.viewModel.pendingDraftSave?.value
        XCTAssertNotNil(try ComposeDraftStore(context: failing).loadNewest(), "Positive control: saved")

        failing.failsSaves = true
        sheet.viewModel.discard()
        await sheet.viewModel.pendingDraftSave?.value

        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        XCTAssertFalse(attachment.isDeleted)
        let stored = try XCTUnwrap(try ComposeDraftStore(context: stack.makeMainQueueViewContext()).loadNewest())
        XCTAssertEqual(stored.snapshot.body, "Kept on a failed discard")
        XCTAssertEqual(stored.attachments.map(\.id), [attachment.id])
    }

    /// A text-only compose send whose draft is stored, with nothing unsaved in the view context
    /// and no stored conversation to name yet, qualifies for the off-main writer in every term
    /// but one: it hands its draft over. It takes the view context, whose graph save deletes the
    /// draft; on the writer the draft stayed beside its send and opened again, and its Send
    /// would have delivered the message twice.
    ///
    /// Revert-check: drop `!inputs.carriesComposeDraft` from
    /// `OptimisticSendWriteRoutePolicy.route(for:)` (the writer takes it and the draft stays).
    func testTextOnlyComposeSend_withAStoredDraft_takesTheViewContext_andItsSaveDeletesTheDraft() async throws {
        let draftID = UUID()
        try store.save(snapshot(), attachments: [], draftID: draftID)
        XCTAssertFalse(context.hasChanges, "Positive control: nothing unsaved")
        let routes = RouteLog()
        let service = GmailSendService(viewContext: context, optimisticWriteRoute: { routes.answer($0) })

        try await sendCompose(attachment: nil, draftID: draftID, with: service)

        XCTAssertEqual(routes.inputs, [OptimisticSendWriteRouteInputs(
            viewContextHasChanges: false,
            attachmentCount: 0,
            isChatReply: false,
            attachmentsAreStoredRows: true,
            anchorIsUnsaved: false,
            carriesComposeDraft: true
        )])
        XCTAssertEqual(routes.answers, [.viewContext])
        let fresh = stack.makeMainQueueViewContext()
        XCTAssertTrue(try ComposeDraftStore(context: fresh).fetchAll().isEmpty)
        XCTAssertEqual(try fresh.count(for: Message.fetchRequest()), 1)
    }

    /// The same send rolled back before the barrier writes its draft back in the rollback's
    /// save, as any compose send's rollback to the composer does.
    ///
    /// Revert-check: drop `!inputs.carriesComposeDraft` from
    /// `OptimisticSendWriteRoutePolicy.route(for:)` (on the writer the draft is never handed to
    /// the rollback, and is still stored beside the send before it).
    func testTextOnlyComposeSend_withAStoredDraft_rolledBackBeforeTheBarrier_writesTheDraftBack() async throws {
        let draftID = UUID()
        try store.save(snapshot(body: "Back to the composer"), attachments: [], draftID: draftID)
        let routes = RouteLog()
        let service = GmailSendService(viewContext: context, optimisticWriteRoute: { routes.answer($0) })
        let handle = try await sendCompose(attachment: nil, draftID: draftID, with: service, body: "Back to the composer")
        XCTAssertTrue(
            try ComposeDraftStore(context: stack.makeMainQueueViewContext()).fetchAll().isEmpty,
            "The send's save took the draft"
        )

        service.rollbackOptimisticMessageBeforeTransmission(byID: handle.optimisticMessageID, fallbackAttachmentReferences: [])

        let fresh = stack.makeMainQueueViewContext()
        let restored = try XCTUnwrap(try ComposeDraftStore(context: fresh).loadNewest())
        XCTAssertEqual(restored.draftID, draftID)
        XCTAssertEqual(restored.snapshot.body, "Back to the composer")
        XCTAssertEqual(try fresh.count(for: Message.fetchRequest()), 0)
        XCTAssertEqual(routes.answers, [.viewContext])
    }

    /// Revert-check: take ComposeViewModel.send's compose draft snapshot before committing the field.
    func testRollBackToComposer_afterSendCommittedTypedAddress_restoresItAsChip() async throws {
        let coordinator = MockOutboundMessageCoordinator()
        let dependencies = Dependencies(outboundMessageCoordinator: coordinator)
        let sheet = makeSheet(dependencies: dependencies)
        sheet.viewModel.addRecipient(email: Self.recipient)
        sheet.viewModel.recipientInput = "second@example.com"
        sheet.viewModel.body = "Hello"

        _ = await sheet.viewModel.send()
        guard case .compose(let request)? = coordinator.lastRequest else { return XCTFail("Missing compose request") }
        let service = GmailSendService(viewContext: context)
        let handle = try await service.createOptimisticMessage(
            to: request.recipientEmails, body: request.body,
            optimisticConversation: request.optimisticConversation, composeDraft: request.composeDraft
        )
        let outcome = service.rollbackOptimisticMessageBeforeTransmission(
            byID: handle.optimisticMessageID, fallbackAttachmentReferences: []
        )

        XCTAssertEqual(outcome, .rolledBack)
        let restored = try XCTUnwrap(ComposeDraftStore(context: stack.makeMainQueueViewContext()).loadNewest())
        XCTAssertEqual(restored.draftID, sheet.viewModel.draftID)
        XCTAssertEqual(restored.snapshot.recipients.map(\.email), [Self.recipient, "second@example.com"])
        XCTAssertEqual(restored.snapshot.recipientInput, "")
    }

    // MARK: - The sheet

    /// What the user types is saved once the sheet has been still for the debounce.
    ///
    /// Revert-check: drop the debounced `scheduleDraftSave` subscription from
    /// `ComposeViewModel.init` (nothing is stored).
    func testTyping_isSavedAfterTheDebounce() async throws {
        let sheet = makeSheet()
        sheet.viewModel.presentationDidAppear()
        sheet.viewModel.setupForMode()

        sheet.viewModel.addRecipient(email: Self.recipient)
        sheet.viewModel.body = "Lunch?"

        let saved = await waitForStoredDraft { $0?.snapshot.body == "Lunch?" }
        XCTAssertEqual(saved?.snapshot.recipients.map(\.email), [Self.recipient])
        XCTAssertEqual(saved?.draftID, sheet.viewModel.draftID)
    }

    /// A save for another account than the sheet opened under writes nothing, nor does one of
    /// a sheet no longer on screen.
    ///
    /// Revert-check: drop `currentAccountEmail() == draftAccountEmail` from
    /// `ComposeViewModel.writeSheetAsItsDraft` (the first save writes).
    func testSave_afterTheAccountChanged_orOfASheetTakenDown_writesNothing() async throws {
        let sheet = makeSheet()
        sheet.viewModel.presentationDidAppear()
        sheet.viewModel.setupForMode()
        sheet.viewModel.body = "Not for the next account"
        sheet.account.email = "other@example.com"

        sheet.viewModel.scheduleDraftSave()
        await sheet.viewModel.pendingDraftSave?.value

        XCTAssertTrue(try store.fetchAll().isEmpty)

        sheet.account.email = "me@example.com"
        let directory = sheet.directory
        directory.presented = nil
        sheet.viewModel.scheduleDraftSave()
        await sheet.viewModel.pendingDraftSave?.value
        XCTAssertTrue(try store.fetchAll().isEmpty, "A sheet another has replaced writes nothing")
    }

    /// The Mac's quit keeps the stored draft whole: SwiftUI takes the sheet down as the app quits,
    /// and the draft is opened again at the next launch with its attachment's row and file.
    /// Until the review the teardown kept the row's draft and deleted the attachment's file
    /// (the reviewer's probe A).
    ///
    /// Revert-check: drop the `storedDraftOwnsIt` guard from
    /// `ComposeAttachmentManager.deleteDraftAttachment` (the row is deleted and the file gone).
    func testQuitTeardown_keepsTheDraft_withItsAttachmentsRowAndFile() async throws {
        let sheet = makeSheet()
        sheet.viewModel.presentationDidAppear()
        sheet.viewModel.setupForMode()
        let (attachment, fileURL) = try makeLocalAttachment(named: "notes.txt")
        sheet.viewModel.addAttachment(attachment)
        sheet.viewModel.body = "Kept over the quit"
        sheet.viewModel.scheduleDraftSave()
        await sheet.viewModel.pendingDraftSave?.value
        XCTAssertEqual(try store.loadNewest()?.attachments.map(\.objectID), [attachment.objectID], "Positive control: saved with it")

        sheet.directory.flushForTermination()
        await sheet.viewModel.pendingDraftSave?.value
        sheet.viewModel.presentationDidDisappear(isPresented: false)
        await sheet.viewModel.pendingDraftSave?.value

        XCTAssertEqual(try store.loadNewest()?.snapshot.body, "Kept over the quit")
        XCTAssertFalse(attachment.isDeleted)
        XCTAssertEqual(try store.loadNewest()?.attachments.map(\.objectID), [attachment.objectID])
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
    }

    /// A sheet that goes without the user's discard (a swipe, or a teardown: a sign-out, a
    /// revoked session, a chat popped under its Forward) keeps its stored draft, with the edits
    /// made since the last save: SwiftUI tells none of them from a swipe, and a draft kept
    /// costs less than text lost.
    ///
    /// Revert-check: call `discard()` in place of `keepStoredDraftAndLetGo()` in
    /// `ComposeViewModel.presentationEnded` (the draft is removed); and drop the
    /// `writeSheetAsItsDraft()` call from `keepStoredDraftAndLetGo` (the stored body is the
    /// earlier one).
    func testTeardownWithoutTheUsersDiscard_keepsTheDraft_withTheLastEdits() async throws {
        let sheet = makeSheet()
        sheet.viewModel.presentationDidAppear()
        sheet.viewModel.setupForMode()
        let (attachment, fileURL) = try makeLocalAttachment(named: "photo.jpg")
        sheet.viewModel.addAttachment(attachment)
        sheet.viewModel.body = "First words"
        sheet.viewModel.scheduleDraftSave()
        await sheet.viewModel.pendingDraftSave?.value
        sheet.viewModel.body = "First words, and the last ones"

        sheet.viewModel.presentationDidDisappear(isPresented: false)
        await sheet.viewModel.pendingDraftSave?.value

        let kept = try XCTUnwrap(try store.loadNewest())
        XCTAssertEqual(kept.snapshot.body, "First words, and the last ones")
        XCTAssertEqual(kept.attachments.map(\.objectID), [attachment.objectID])
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
    }

    /// The user's discard removes the stored draft, and then the attachment the draft owned,
    /// its file included: the removal takes it off the draft first, so nothing spares it.
    ///
    /// Revert-check: run `attachmentManager.clear()` before `discardStoredDraft()` in
    /// `ComposeViewModel.removeStoredDraftAndAttachments` (the draft owns the attachment then,
    /// so its file is spared and left).
    func testDiscard_removesTheDraft_andThenTheAttachmentItOwned() async throws {
        let sheet = makeSheet()
        sheet.viewModel.presentationDidAppear()
        sheet.viewModel.setupForMode()
        let (attachment, fileURL) = try makeLocalAttachment(named: "notes.txt")
        sheet.viewModel.addAttachment(attachment)
        sheet.viewModel.body = "Thrown away"
        sheet.viewModel.scheduleDraftSave()
        await sheet.viewModel.pendingDraftSave?.value
        XCTAssertNotNil(try store.loadNewest(), "Positive control: saved")

        sheet.viewModel.discard()
        await sheet.viewModel.pendingDraftSave?.value

        XCTAssertTrue(try store.fetchAll().isEmpty)
        XCTAssertTrue(attachment.isDeleted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    /// Once the app has begun quitting nothing removes the stored draft, not even a discard.
    ///
    /// Revert-check: drop the `isTerminating` check from
    /// `ComposeViewModel.removeStoredDraftAndAttachments` (the draft is removed).
    func testDiscardWhileTheAppQuits_keepsTheDraft() async throws {
        let sheet = makeSheet()
        sheet.viewModel.presentationDidAppear()
        sheet.viewModel.setupForMode()
        sheet.viewModel.body = "Kept over the quit"
        sheet.viewModel.scheduleDraftSave()
        await sheet.viewModel.pendingDraftSave?.value

        sheet.directory.flushForTermination()
        await sheet.viewModel.pendingDraftSave?.value
        sheet.viewModel.discard()
        await sheet.viewModel.pendingDraftSave?.value

        XCTAssertEqual(try store.loadNewest()?.snapshot.body, "Kept over the quit")
    }

    /// An attachment the user removes from a sheet whose stored draft owns it: its row goes,
    /// and its file stays until the next save commits that, because the store names the file
    /// until then; the orphan sweeps take it after.
    ///
    /// Revert-check: drop the `if !storedDraftOwnsIt` around the file deletion in
    /// `ComposeAttachmentManager.deleteDraftAttachment` (the file is gone while the store still
    /// names it).
    func testRemovingAStoredAttachment_deletesItsRow_leavingItsFileToTheSweep() async throws {
        let sheet = makeSheet()
        sheet.viewModel.presentationDidAppear()
        sheet.viewModel.setupForMode()
        let (attachment, fileURL) = try makeLocalAttachment(named: "notes.txt")
        sheet.viewModel.addAttachment(attachment)
        sheet.viewModel.body = "Hello"
        sheet.viewModel.scheduleDraftSave()
        await sheet.viewModel.pendingDraftSave?.value

        sheet.viewModel.removeAttachment(attachment)

        XCTAssertTrue(attachment.isDeleted)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        sheet.viewModel.scheduleDraftSave()
        await sheet.viewModel.pendingDraftSave?.value
        XCTAssertEqual(try store.loadNewest()?.attachments ?? [], [])
    }

    /// Revert-check: lowercase invalid addresses in Recipient.init; the Kelvin sign then becomes ASCII k.
    func testReopenedDraft_unverifiedContactAddress_staysUnsendable() throws {
        let sheet = makeSheet()
        let address = "K@example.com"
        sheet.viewModel.addPickedContact(email: address, displayName: "Contact")
        sheet.viewModel.body = "Hello"
        XCTAssertFalse(sheet.viewModel.canSend)
        try store.save(sheet.viewModel.currentDraftSnapshot(), attachments: [], draftID: sheet.viewModel.draftID)

        let restored = try makeSheet(restoring: XCTUnwrap(store.loadNewest()))
        restored.viewModel.setupForMode()
        XCTAssertFalse(restored.viewModel.canSend)
        XCTAssertEqual(Array(try XCTUnwrap(restored.viewModel.recipients.first).email.utf8), Array(address.utf8))
    }

    func testReopenedDraft_preservesThePickedAddressSpelling() throws {
        let sheet = makeSheet()
        sheet.viewModel.addPickedContact(email: "Second@Example.com", displayName: "Contact")
        sheet.viewModel.body = "Hello"
        try store.save(sheet.viewModel.currentDraftSnapshot(), attachments: [], draftID: sheet.viewModel.draftID)
        let restored = try makeSheet(restoring: XCTUnwrap(store.loadNewest()))
        restored.viewModel.setupForMode()
        XCTAssertEqual(restored.viewModel.recipients.map(\.email), ["Second@Example.com"])
    }

    /// A re-opened draft fills its sheet, attachments included, and all of it counts as the
    /// user's, so it keeps being saved and Cancel asks on the Mac.
    func testReopenedDraft_fillsTheSheet_asTheUsersOwn() throws {
        let attachment = AttachmentBuilder().withId("local_restored-\(UUID().uuidString)").withFilename("photo.jpg").build(in: context)
        let draftID = UUID()
        try store.save(snapshot(body: "Restored text", subject: "Plans"), attachments: [attachment], draftID: draftID)
        let restored = try XCTUnwrap(store.loadNewest())

        let sheet = makeSheet(restoring: restored)
        sheet.viewModel.setupForMode()

        XCTAssertEqual(sheet.viewModel.draftID, draftID)
        XCTAssertEqual(sheet.viewModel.body, "Restored text")
        XCTAssertEqual(sheet.viewModel.subject, "Plans")
        XCTAssertEqual(sheet.viewModel.recipients.map(\.email), [Self.recipient])
        XCTAssertEqual(sheet.viewModel.attachments.map(\.id), [attachment.id])
        XCTAssertTrue(sheet.viewModel.hasUserEdits)
    }

    /// A forward's draft keeps the forwarded email, which the message may no longer have.
    func testForwardDraft_reopensWithTheForwardedEmailItKept() {
        let forward = StoredComposeDraft(
            kind: .forward,
            recipients: [],
            recipientInput: "",
            subject: "Fwd: Tickets",
            body: "See below",
            forward: .init(plainTextBody: "Original", htmlBody: "<p>Original</p>", recoveredMessageID: "not-sent-1")
        )

        let mode = ComposeViewModel.mode(restoring: RestoredComposeDraft(draftID: UUID(), snapshot: forward, attachments: []))

        guard case .forward(let context) = mode else { return XCTFail("Expected a forward, got \(mode)") }
        XCTAssertEqual(context.forwardedPlainTextBody, "Original")
        XCTAssertEqual(context.forwardedHTMLBody, "<p>Original</p>")
        XCTAssertEqual(context.recoveredMessageID, "not-sent-1")
        XCTAssertEqual(context.initialSubject, "Fwd: Tickets")
    }

    // MARK: - The re-open

    /// Revert-check: drop any term of `ComposeDraftRestorePolicy.reopensStoredDraft` (its row
    /// below reads true).
    func testRestorePolicy_reopensOnlyAtAMailboxsFirstAskOverNoSheetWithTheMailboxShown() {
        XCTAssertTrue(ComposeDraftRestorePolicy.reopensStoredDraft(
            hasStoredDraft: true, mailboxAlreadyAsked: false, canAccessMailbox: true, hasSheetUp: false
        ))
        XCTAssertFalse(ComposeDraftRestorePolicy.reopensStoredDraft(
            hasStoredDraft: false, mailboxAlreadyAsked: false, canAccessMailbox: true, hasSheetUp: false
        ))
        XCTAssertFalse(ComposeDraftRestorePolicy.reopensStoredDraft(
            hasStoredDraft: true, mailboxAlreadyAsked: true, canAccessMailbox: true, hasSheetUp: false
        ))
        XCTAssertFalse(ComposeDraftRestorePolicy.reopensStoredDraft(
            hasStoredDraft: true, mailboxAlreadyAsked: false, canAccessMailbox: false, hasSheetUp: false
        ))
        XCTAssertFalse(ComposeDraftRestorePolicy.reopensStoredDraft(
            hasStoredDraft: true, mailboxAlreadyAsked: false, canAccessMailbox: true, hasSheetUp: true
        ))
    }

    /// A mailbox mount's first appearance with the mailbox on screen opens the stored draft;
    /// its later appearances open nothing, and a new mount (a remount after a sign-in) asks
    /// again. An appearance while the mailbox is not on screen uses nothing.
    func testDirectory_reopensTheStoredDraftAtAMountsFirstAppearance() throws {
        try store.save(snapshot(body: "Once"), attachments: [], draftID: UUID())
        let directory = ComposeSheetDirectory()
        let mount = UUID()

        XCTAssertNil(directory.draftToReopen(forMailboxMount: mount, in: context, canAccessMailbox: false, hasSheetUp: false))
        let first = directory.draftToReopen(forMailboxMount: mount, in: context, canAccessMailbox: true, hasSheetUp: false)
        let second = directory.draftToReopen(forMailboxMount: mount, in: context, canAccessMailbox: true, hasSheetUp: false)
        let remount = directory.draftToReopen(forMailboxMount: UUID(), in: context, canAccessMailbox: true, hasSheetUp: false)

        XCTAssertEqual(first?.snapshot.body, "Once")
        XCTAssertNil(second)
        XCTAssertEqual(remount?.snapshot.body, "Once")
    }

    /// The reviewer's probe C: the mailbox's first appearance found nothing to open, the user
    /// opened New Message and swiped it away, and the list appeared again (a chat popped). The
    /// kept draft is not opened over the list unasked; the next mount opens it.
    ///
    /// Revert-check: use the mount's ask in `ComposeSheetDirectory.draftToReopen` only where
    /// it opens a draft (the second appearance opens the swiped-away draft).
    func testDraftKeptDuringAMount_isNotOpenedByThatMountsLaterAppearance() async throws {
        let sheet = makeSheet()
        let mount = UUID()
        XCTAssertNil(sheet.directory.draftToReopen(forMailboxMount: mount, in: context, canAccessMailbox: true, hasSheetUp: false))
        sheet.viewModel.presentationDidAppear()
        sheet.viewModel.setupForMode()
        sheet.viewModel.body = "Swiped away"
        sheet.viewModel.presentationDidDisappear(isPresented: false)
        await sheet.viewModel.pendingDraftSave?.value
        XCTAssertEqual(try store.loadNewest()?.snapshot.body, "Swiped away", "Positive control: kept")

        XCTAssertNil(sheet.directory.draftToReopen(forMailboxMount: mount, in: context, canAccessMailbox: true, hasSheetUp: false))
        let nextMount = sheet.directory.draftToReopen(forMailboxMount: UUID(), in: context, canAccessMailbox: true, hasSheetUp: false)
        XCTAssertEqual(nextMount?.snapshot.body, "Swiped away")
    }

    /// New Message tapped while a kept draft is stored opens an empty sheet, and the kept draft
    /// stays until that sheet has edits of its own, whose first save replaces it: one draft a
    /// store, the newest sheet's, as before. The empty sheet's saves and its end keep it.
    ///
    /// Revert-check: save the sheet whatever its edits in `ComposeViewModel.writeSheetAsItsDraft`
    /// (the empty sheet's first save replaces the kept draft).
    func testNewSheet_keepsTheStoredDraft_untilItHasEditsOfItsOwn() async throws {
        let keptID = UUID()
        try store.save(snapshot(body: "Kept"), attachments: [], draftID: keptID)
        let sheet = makeSheet()
        sheet.viewModel.presentationDidAppear()
        sheet.viewModel.setupForMode()

        sheet.viewModel.scheduleDraftSave()
        await sheet.viewModel.pendingDraftSave?.value
        XCTAssertEqual(try store.loadNewest()?.draftID, keptID)

        sheet.viewModel.body = "Mine now"
        sheet.viewModel.scheduleDraftSave()
        await sheet.viewModel.pendingDraftSave?.value
        XCTAssertEqual(try store.fetchAll().map(\.id), [sheet.viewModel.draftID])
        XCTAssertEqual(try store.loadNewest()?.snapshot.body, "Mine now")
    }

    /// The Mac's quit flushes the compose sheet's draft beside the reply composers', so the wait
    /// for draft writes covers it (`AppTerminationWait`, which both count through one tracker).
    func testMacQuit_flushesTheComposeSheetsDraft() throws {
        let source = try repositorySource("esc-chatmail/Platform/MacAppDelegate.swift")
        let flushReplies = try XCTUnwrap(source.range(of: "composerDirectory.flushPresentedDraftsForTermination()"))
        let flushCompose = try XCTUnwrap(source.range(of: "ComposeSheetDirectory.shared.flushForTermination()"))
        let decision = try XCTUnwrap(source.range(of: "AppLifecyclePolicy.terminationDecision("))
        XCTAssertLessThan(flushReplies.lowerBound, decision.lowerBound)
        XCTAssertLessThan(flushCompose.lowerBound, decision.lowerBound)
    }

    // MARK: - Fixtures

    private func snapshot(body: String = "Hello", subject: String = "") -> StoredComposeDraft {
        StoredComposeDraft(
            kind: .newMessage,
            recipients: [.init(email: Self.recipient, displayName: nil)],
            recipientInput: "",
            subject: subject,
            body: body,
            forward: nil
        )
    }

    @discardableResult
    private func sendCompose(
        attachment: Attachment?,
        draftID: UUID,
        with service: GmailSendService,
        body: String = "Hello"
    ) async throws -> OptimisticSendHandle {
        let attachments: [OutboundMessageRequest.AttachmentContext] = attachment.map {
            [.init(
                info: .init(localURL: nil, filename: $0.filenameValue, mimeType: "text/plain"),
                localAttachmentReference: .init(objectID: $0.objectID)
            )]
        } ?? []
        return try await service.createOptimisticMessage(
            to: [Self.recipient],
            body: body,
            attachments: attachments,
            optimisticConversation: .participantHash(calculateParticipantHash(from: [normalizedEmail(Self.recipient)])),
            composeDraft: ComposeDraftHandOff(draftID: draftID, snapshot: snapshot(body: body))
        )
    }

    /// An attachment the user added, with a file in the app's attachments folder, removed when
    /// the test ends.
    private func makeLocalAttachment(
        named filename: String,
        in attachmentContext: NSManagedObjectContext? = nil
    ) throws -> (Attachment, URL) {
        let attachmentID = "local_compose-draft-\(UUID().uuidString)"
        let path = AttachmentPaths.originalPath(idOrUUID: attachmentID, ext: "txt")
        AttachmentPaths.setupDirectories()
        XCTAssertTrue(AttachmentPaths.saveData(Data("hello".utf8), to: path))
        let fileURL = try XCTUnwrap(AttachmentPaths.fullURL(for: path))
        addTeardownBlock { try? FileManager.default.removeItem(at: fileURL) }
        let attachment = AttachmentBuilder()
            .withId(attachmentID)
            .withFilename(filename)
            .withLocalURL(path)
            .build(in: attachmentContext ?? context)
        return (attachment, fileURL)
    }

    /// The account a sheet's writes are checked against, changeable mid-test.
    private final class AccountBox {
        var email: String? = "me@example.com"
    }

    private struct Sheet {
        let viewModel: ComposeViewModel
        let account: AccountBox
        let directory: ComposeSheetDirectory
    }

    private func makeSheet(
        restoring restored: RestoredComposeDraft? = nil,
        viewContext: NSManagedObjectContext? = nil,
        dependencies: Dependencies? = nil
    ) -> Sheet {
        let account = AccountBox()
        let directory = ComposeSheetDirectory()
        let base = (dependencies ?? .shared).makeComposeDependencies()
        let context: NSManagedObjectContext = viewContext ?? self.context
        let dependencies = ComposeDependencies(
            storage: StorageDependencies(
                viewContext: context,
                makeBackgroundContext: base.storage.makeBackgroundContext,
                saveIfNeeded: base.storage.saveIfNeeded,
                migrationFlags: base.storage.migrationFlags,
                personCache: base.storage.personCache,
                profilePhotoResolver: base.storage.profilePhotoResolver
            ),
            messaging: base.messaging,
            makeRecipientManager: base.makeRecipientManager,
            makeContactAutocompleteService: base.makeContactAutocompleteService,
            makeComposeAttachmentManager: {
                ComposeAttachmentManager(viewContext: context, leaseRegistry: ComposeAttachmentLeaseRegistry())
            },
            currentAccountEmail: { account.email }
        )
        let viewModel = ComposeViewModel(
            mode: restored.map { ComposeViewModel.mode(restoring: $0) } ?? .newMessage,
            dependencies: dependencies,
            restoring: restored,
            draftSerializer: ConversationRollupMutationSerializer(),
            draftWriteTracker: ReplyDraftWriteTracker(),
            sheetDirectory: directory,
            draftSaveDelay: .milliseconds(10)
        )
        return Sheet(viewModel: viewModel, account: account, directory: directory)
    }

    private func waitForStoredDraft(
        timeout: TimeInterval = 5,
        until condition: (RestoredComposeDraft?) -> Bool
    ) async -> RestoredComposeDraft? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let stored = try? ComposeDraftStore(context: context).loadNewest()
            if condition(stored) { return stored }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for the stored draft")
        return nil
    }
}

/// A main-queue view context whose saves fail once `failsSaves` is set, for a removal whose
/// save fails. `@unchecked Sendable`: read and written on the main queue only.
private final class FailingSaveViewContext: NSManagedObjectContext, @unchecked Sendable {
    var failsSaves = false

    override func save() throws {
        if failsSaves {
            throw NSError(domain: NSCocoaErrorDomain, code: NSValidationMissingMandatoryPropertyError)
        }
        try super.save()
    }
}

/// The write route each optimistic send was asked about, with the inputs it was asked with, and
/// the app's answer (`OptimisticSendWriteRoutePolicy`).
@MainActor
private final class RouteLog {
    private(set) var inputs: [OptimisticSendWriteRouteInputs] = []
    private(set) var answers: [OptimisticSendWriteRoute] = []

    func answer(_ inputs: OptimisticSendWriteRouteInputs) -> OptimisticSendWriteRoute {
        self.inputs.append(inputs)
        let answer = OptimisticSendWriteRoutePolicy.route(for: inputs)
        answers.append(answer)
        return answer
    }
}
