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
    /// `ComposeViewModel.writeDraftWithoutCleanupInterleaving` (the first save writes).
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

    /// Cancel or swipe-away removes the stored draft; the same teardown while the app quits does
    /// not, because SwiftUI takes the sheet down unasked then.
    ///
    /// Revert-check: drop the `isTerminating` guard from `ComposeViewModel.removeStoredDraft`
    /// (the quit removes the draft).
    func testDiscard_removesTheDraft_butNotWhileTheAppQuits() async throws {
        let quitting = makeSheet()
        quitting.viewModel.presentationDidAppear()
        quitting.viewModel.setupForMode()
        quitting.viewModel.body = "Kept over the quit"
        quitting.viewModel.scheduleDraftSave()
        await quitting.viewModel.pendingDraftSave?.value
        XCTAssertEqual(try store.loadNewest()?.snapshot.body, "Kept over the quit", "Positive control: saved")

        quitting.directory.flushForTermination()
        await quitting.viewModel.pendingDraftSave?.value
        quitting.viewModel.presentationDidDisappear(isPresented: false)
        await quitting.viewModel.pendingDraftSave?.value
        XCTAssertEqual(try store.loadNewest()?.snapshot.body, "Kept over the quit")

        let cancelled = makeSheet()
        cancelled.viewModel.presentationDidAppear()
        cancelled.viewModel.setupForMode()
        cancelled.viewModel.body = "Thrown away"
        cancelled.viewModel.scheduleDraftSave()
        await cancelled.viewModel.pendingDraftSave?.value
        cancelled.viewModel.discard()
        await cancelled.viewModel.pendingDraftSave?.value
        XCTAssertTrue(try store.fetchAll().isEmpty)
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
    func testRestorePolicy_reopensOnlyOnceOverNoSheetWithTheMailboxShown() {
        XCTAssertTrue(ComposeDraftRestorePolicy.reopensStoredDraft(
            hasStoredDraft: true, alreadyReopenedThisProcess: false, canAccessMailbox: true, hasSheetUp: false
        ))
        XCTAssertFalse(ComposeDraftRestorePolicy.reopensStoredDraft(
            hasStoredDraft: false, alreadyReopenedThisProcess: false, canAccessMailbox: true, hasSheetUp: false
        ))
        XCTAssertFalse(ComposeDraftRestorePolicy.reopensStoredDraft(
            hasStoredDraft: true, alreadyReopenedThisProcess: true, canAccessMailbox: true, hasSheetUp: false
        ))
        XCTAssertFalse(ComposeDraftRestorePolicy.reopensStoredDraft(
            hasStoredDraft: true, alreadyReopenedThisProcess: false, canAccessMailbox: false, hasSheetUp: false
        ))
        XCTAssertFalse(ComposeDraftRestorePolicy.reopensStoredDraft(
            hasStoredDraft: true, alreadyReopenedThisProcess: false, canAccessMailbox: true, hasSheetUp: true
        ))
    }

    func testDirectory_reopensTheStoredDraftOncePerProcess() throws {
        try store.save(snapshot(body: "Once"), attachments: [], draftID: UUID())
        let directory = ComposeSheetDirectory()

        let first = directory.draftToReopen(in: context, canAccessMailbox: true, hasSheetUp: false)
        let second = directory.draftToReopen(in: context, canAccessMailbox: true, hasSheetUp: false)

        XCTAssertEqual(first?.snapshot.body, "Once")
        XCTAssertNil(second)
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

    /// The account a sheet's writes are checked against, changeable mid-test.
    private final class AccountBox {
        var email: String? = "me@example.com"
    }

    private struct Sheet {
        let viewModel: ComposeViewModel
        let account: AccountBox
        let directory: ComposeSheetDirectory
    }

    private func makeSheet(restoring restored: RestoredComposeDraft? = nil) -> Sheet {
        let account = AccountBox()
        let directory = ComposeSheetDirectory()
        let base = Dependencies.shared.makeComposeDependencies()
        let context: NSManagedObjectContext = self.context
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
