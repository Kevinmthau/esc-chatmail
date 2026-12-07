import Foundation
import CoreData
import Combine
import Contacts

/// Centralized ViewModel for message composition
/// Consolidates logic from NewMessageComposerView and NewMessageView
@MainActor
final class ComposeViewModel: ObservableObject {

    // MARK: - Compose Mode

    enum Mode: Equatable {
        case newMessage
        case newEmail // includes subject field
        case forward(ComposeForwardModeContext)

        static func == (lhs: Mode, rhs: Mode) -> Bool {
            switch (lhs, rhs) {
            case (.newMessage, .newMessage): return true
            case (.newEmail, .newEmail): return true
            case (.forward(let c1), .forward(let c2)): return c1.id == c2.id
            default: return false
            }
        }
    }

    // MARK: - Published State

    @Published var subject = ""
    @Published var body = ""
    @Published var isSending = false
    @Published var errorAlert: ComposeErrorAlert?
    /// Files dropped on the sheet (the Mac), on their way to the draft's attachments. The
    /// input bar imports a request once and clears it as it starts on it
    /// (`ComposeInputBar`); until then the sheet takes no other drop. Nothing sets one on iOS.
    @Published var pendingFileDrop: DraftFileDrop?
    @Published var skippedForwardAttachmentCount = 0
    /// What the Forward sheet shows of the forwarded email (`ForwardedPreviewState`).
    @Published private(set) var forwardedPreview: ForwardedPreviewState
    private(set) var lastSentConversationReference: ConversationReference?
    private var hasSetupMode = false
    private var forwardSetupFailed = false
    /// The user discarded the sheet while it was sending: the send's end removes the draft.
    private var discardAfterSend = false
    /// The sheet ended while it was sending, without the user's discard: the send's end keeps
    /// the draft (`keepStoredDraftAndLetGo`).
    private var endedDuringSend = false
    /// Set once the sheet has ended: the user's discard, a send that took the draft over, or a
    /// teardown that kept it. Nothing is saved or sent after it.
    private var hasDiscarded = false
    /// The appearance the preview was last asked for. A build publishes only while it is
    /// still this one, because a build cannot be cancelled and builds finish in any order.
    private var forwardedPreviewRequestedDarkMode: Bool?
    /// The appearances whose preview is being built, so asking again for one waits for it.
    private var forwardedPreviewBuildsInFlight: Set<Bool> = []
    private let forwardedPreviewBuilder: ForwardedPreviewBuilder
    /// What the draft held when `setupForMode()` finished, so `hasUserEdits` can tell the
    /// user's changes from what the sheet opened with. Nil before setup: an empty draft.
    private var contentAtSetup: DraftContent?

    private var cancellables = Set<AnyCancellable>()

    // MARK: - Stored draft

    /// This sheet's draft in the store (`ComposeDraftStore`): a new one, or the one the launch
    /// re-opened (architecture review 2026-11, outbound-and-actions#5).
    let draftID: UUID
    /// The stored draft this sheet re-opened, which `setupForMode` fills the sheet from.
    private let restoredDraft: RestoredComposeDraft?
    private let draftStore: ComposeDraftStore
    /// The account the sheet opened under. A write for any other is not this sheet's.
    private let draftAccountEmail: String?
    private let currentAccountEmail: @MainActor () -> String?
    private let draftSerializer: ConversationRollupMutationSerializer
    /// The quit's count of draft writes (`AppTerminationWait`), shared with the reply composers.
    private let draftWriteTracker: ReplyDraftWriteTracker
    private let sheetDirectory: ComposeSheetDirectory
    /// Whether the sheet is on screen. A sheet taken down writes no more of its draft.
    private(set) var isPresentedOnScreen = false
    private var draftSaveTask: Task<Void, Never>?

    // MARK: - Forward HTML Content

    /// HTML body content from forwarded message (nil for non-forward modes)
    private var forwardedHTMLBody: String?

    /// Plain text body of the forwarded message (used for MIME text part)
    private var forwardedPlainTextBody: String = ""

    // MARK: - Composed Services

    let recipientManager: RecipientManager
    let autocompleteService: ContactAutocompleteService
    let attachmentManager: ComposeAttachmentManager

    private let outboundMessageCoordinator: any OutboundMessageCoordinating
    private let outboundAttachmentContextBuilder: OutboundAttachmentContextBuilder

    // MARK: - Dependencies

    let mode: Mode
    private let storage: StorageDependencies

    // MARK: - Computed Properties

    var recipients: [Recipient] { recipientManager.recipients }
    var recipientInput: String {
        get { recipientManager.recipientInput }
        set {
            guard !isSending else { return }
            recipientManager.recipientInput = newValue
        }
    }
    var attachments: [Attachment] { attachmentManager.attachments }
    var isImportingAttachments: Bool { attachmentManager.isImportingAttachments }
    var autocompleteContacts: [ContactSuggestion] { autocompleteService.autocompleteContacts }
    var showAutocomplete: Bool { autocompleteService.showAutocomplete }
    var isForwardMode: Bool {
        if case .forward = mode { return true }
        return false
    }
    var forwardedPreviewText: String { forwardedPlainTextBody }

    /// Whether the plain note is the original's own text. False when it is a snippet
    /// standing in for a missing body; nil for a draft or recovery from before the flag.
    /// The card keeps the HTML in both of those (`ComposeForwardQuote.showsOriginalHTML`).
    var forwardedPlainBodyIsComplete: Bool? {
        guard case .forward(let context) = mode else { return true }
        return context.forwardedPlainBodyIsComplete
    }
    var forwardedPreviewInlineResources: [CIDSchemeHandler.LocalResource] {
        attachmentManager.inlineAttachments.compactMap { attachment in
            guard let contentID = attachment.contentId, let localURL = attachment.readableLocalURLValue else { return nil }
            return .init(contentID: contentID, localURL: localURL, mimeType: attachment.mimeTypeValue)
        }
    }

    var canSend: Bool { canSend(body: body) }

    /// A keyboard send checks the text currently in the field before publishing it to the draft.
    func canSend(body: String) -> Bool {
        let pending = recipientManager.pendingInput
        guard pending != .notAnAddress,
              !recipients.isEmpty || pending != .empty,
              recipients.allSatisfy(\.isValid),
              !hasDiscarded,
              !isSending,
              !isImportingAttachments,
              attachments.allSatisfy(Self.isAttachmentReadyToSend) else {
            return false
        }

        switch mode {
        case .forward:
            return hasSetupMode && !forwardSetupFailed
        case .newMessage, .newEmail:
            return !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// Whether the draft holds anything of the user's that Cancel would lose: a recipient added
    /// or removed, a half-typed recipient, a changed subject or note, or an attachment added or
    /// removed. What the sheet opened with is not the user's: a forward's subject, a recovered
    /// forward's recipients and note, and the attachments copied from the forwarded message.
    /// The Mac asks before discarding when this is true (`ComposeCancelPolicy`).
    var hasUserEdits: Bool {
        if !recipientInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        return currentDraftContent != (contentAtSetup ?? .empty)
    }

    private var currentDraftContent: DraftContent {
        DraftContent(
            subject: subject,
            body: body,
            recipientEmails: recipients.map(\.email),
            // The attachment's own `local_…` ID, not its `objectID`: a new attachment's object
            // ID is temporary and changes at its first save, which would read as an edit.
            attachmentIDs: attachments.map { $0.id ?? "" }
        )
    }

    /// The parts of a draft `hasUserEdits` compares.
    private struct DraftContent: Equatable {
        let subject: String
        let body: String
        let recipientEmails: [String]
        let attachmentIDs: [String]

        static let empty = DraftContent(subject: "", body: "", recipientEmails: [], attachmentIDs: [])
    }

    var showSubjectField: Bool {
        switch mode {
        case .newEmail, .forward: return true
        case .newMessage: return false
        }
    }

    var navigationTitle: String {
        switch mode {
        case .newMessage, .newEmail: return "New Message"
        case .forward: return "Forward"
        }
    }

    // MARK: - Initialization

    init(
        mode: Mode = .newMessage,
        dependencies: ComposeDependencies? = nil,
        restoring restoredDraft: RestoredComposeDraft? = nil,
        draftSerializer: ConversationRollupMutationSerializer = .shared,
        draftWriteTracker: ReplyDraftWriteTracker? = nil,
        sheetDirectory: ComposeSheetDirectory? = nil,
        draftSaveDelay: DispatchQueue.SchedulerTimeType.Stride = .milliseconds(350),
        // A closure literal, not a bare reference to the static function: converted to a
        // `@Sendable` type, the reference draws a warning (a non-Sendable function value) that
        // CI's Swift 6.3 may promote under warnings-as-errors.
        forwardedPreviewBuilder: @escaping ForwardedPreviewBuilder = { html, isDarkMode in
            ComposeViewModel.buildForwardedPreviewHTML(html, isDarkMode: isDarkMode)
        }
    ) {
        let resolvedDependencies = dependencies ?? Dependencies.shared.makeComposeDependencies()
        self.mode = mode
        self.restoredDraft = restoredDraft
        // The card reads this on the first frame, before `setupForMode`. A short note is
        // text from the start, instead of the HTML placeholder and then the note.
        if case .forward(let context) = mode {
            forwardedPlainTextBody = context.forwardedPlainTextBody
            forwardedHTMLBody = context.forwardedHTMLBody
        }
        self.draftID = restoredDraft?.draftID ?? UUID()
        self.draftStore = ComposeDraftStore(context: resolvedDependencies.storage.viewContext)
        self.currentAccountEmail = resolvedDependencies.currentAccountEmail
        self.draftAccountEmail = resolvedDependencies.currentAccountEmail()
        self.draftSerializer = draftSerializer
        self.draftWriteTracker = draftWriteTracker ?? ChatReplyComposerDirectory.shared.draftWriteTracker
        self.sheetDirectory = sheetDirectory ?? .shared
        self.forwardedPreviewBuilder = forwardedPreviewBuilder
        // A forward with stored HTML starts on the placeholder the preview is built behind.
        // A short note is drawn as text anyway (`ComposeForwardQuote.showsOriginalHTML`);
        // a long one must not show the plain box and then grow when the preview arrives.
        if case .forward(let context) = mode, context.forwardedHTMLBody != nil {
            self.forwardedPreview = .preparing
        } else {
            self.forwardedPreview = .plainText
        }
        self.storage = resolvedDependencies.storage

        // Initialize composed services
        self.recipientManager = resolvedDependencies.makeRecipientManager()
        self.autocompleteService = resolvedDependencies.makeContactAutocompleteService()
        self.attachmentManager = resolvedDependencies.makeComposeAttachmentManager()
        self.outboundMessageCoordinator = resolvedDependencies.messaging.makeOutboundMessageCoordinator()
        self.outboundAttachmentContextBuilder = resolvedDependencies.messaging.makeOutboundAttachmentContextBuilder()

        // Forward child observable changes to trigger view updates
        forwardChanges(from: autocompleteService, storing: &cancellables)
        forwardChanges(from: recipientManager, storing: &cancellables)
        forwardChanges(from: attachmentManager, storing: &cancellables)

        // The draft is saved once the sheet has been still for a moment, as a chat's reply is.
        objectWillChange
            .debounce(for: draftSaveDelay, scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleDraftSave() }
            .store(in: &cancellables)
    }

    func setupForMode() {
        guard !hasSetupMode else { return }
        hasSetupMode = true
        if let restoredDraft {
            // Everything in a re-opened draft is the user's: nothing counts as what the sheet
            // opened with, so Cancel asks on the Mac and the draft keeps being saved.
            fill(from: restoredDraft)
            contentAtSetup = .empty
            return
        }
        // On every way out, the failed-setup return included.
        defer { contentAtSetup = currentDraftContent }

        switch mode {
        case .forward(let context):
            body = context.initialBody
            subject = context.initialSubject ?? ""
            context.initialRecipientEmails.forEach { recipientManager.addRecipient(email: $0) }

            // Store HTML content for forwarding
            forwardedHTMLBody = context.forwardedHTMLBody
            forwardedPlainTextBody = context.forwardedPlainTextBody

            do {
                try attachmentManager.copyInlineAttachmentsForForward(context.forwardedInlineAttachmentInfos)
                try attachmentManager.copyRecoveredAttachments(context.recoveredAttachmentReferences)
            } catch {
                attachmentManager.clear()
                forwardSetupFailed = true
                errorAlert = ComposeErrorAlert(message: error.localizedDescription)
                return
            }

            // Copy regular attachments from original message
            var skipped = 0
            for attachment in context.forwardedRegularAttachments {
                if let copied = attachmentManager.copyAttachmentForForward(attachment) {
                    attachmentManager.addAttachment(copied)
                } else {
                    skipped += 1
                }
            }
            skippedForwardAttachmentCount = skipped
        case .newMessage, .newEmail:
            break
        }
    }

    /// Builds the forwarded email's preview for an appearance, off the main actor
    /// (architecture review 2026-11, content-pipeline-cpu#6). The build is a sanitize and a
    /// display wrap of the stored HTML with the sent banner removed
    /// (`ComposeForwardQuote.previewHTML`; two SwiftSoup parses and their serializations,
    /// and the tracking and CSS regex passes), which ran here on the main actor as the
    /// sheet appeared and again at each change of appearance. Returns the build's task, for
    /// tests, or nil where nothing was started: a preview for that appearance is already
    /// shown or being built, there is no stored HTML, or the sheet has been discarded.
    ///
    /// While the first build runs the sheet shows `.preparing`. At a change of appearance
    /// the preview shown stays until the new one is ready, and it is drawn with its own
    /// appearance (`ForwardedPreviewState.html`), so the web view reloads once, with the
    /// right background. The sanitizer stays synchronous: it is called off the main thread
    /// by the content loader, whose callers re-check their account generation after every
    /// await. Send neither waits for the preview nor reads it (it sends `forwardedHTMLBody`).
    @discardableResult
    func updateForwardedPreviewHTML(isDarkMode: Bool) -> Task<Void, Never>? {
        guard let forwardedHTMLBody else {
            forwardedPreviewRequestedDarkMode = nil
            if forwardedPreview != .plainText {
                forwardedPreview = .plainText
            }
            return nil
        }
        guard !hasDiscarded else { return nil }

        forwardedPreviewRequestedDarkMode = isDarkMode
        if case .html(_, let shownIsDarkMode) = forwardedPreview, shownIsDarkMode == isDarkMode {
            return nil
        }
        guard !forwardedPreviewBuildsInFlight.contains(isDarkMode) else { return nil }
        forwardedPreviewBuildsInFlight.insert(isDarkMode)
        if case .html = forwardedPreview {
            // Keep the preview shown until the new appearance's is ready.
        } else {
            forwardedPreview = .preparing
        }

        let builder = forwardedPreviewBuilder
        // The card draws the banner. The web view is the original message, and the HTML
        // that is sent still has the banner (`forwardedHTMLBody`).
        let previewHTML = ComposeForwardQuote.previewHTML(fromStored: forwardedHTMLBody)
        return Task { [weak self] in
            // Detached: a plain `Task` here inherits the main actor and builds on it.
            let wrappedHTML = await Task.detached(priority: .userInitiated) {
                builder(previewHTML, isDarkMode)
            }.value
            self?.finishForwardedPreviewBuild(wrappedHTML, isDarkMode: isDarkMode)
        }
    }

    private func finishForwardedPreviewBuild(_ wrappedHTML: String, isDarkMode: Bool) {
        forwardedPreviewBuildsInFlight.remove(isDarkMode)
        // A build for an appearance no longer asked for is dropped: light, dark and light
        // again can finish dark last.
        guard !hasDiscarded, forwardedPreviewRequestedDarkMode == isDarkMode else { return }
        forwardedPreview = .html(wrappedHTML, isDarkMode: isDarkMode)
    }

    /// The default preview builder. `nonisolated` and handed only a `String` and a `Bool`,
    /// so it runs in a detached task; it reads the shared sanitizer inside, where a capture
    /// of that non-`Sendable` class would fail CI's Swift 6.3.
    ///
    /// `fallbackTypographyWhenUnset` is the reader's font for an email that sets none on
    /// its root. The card's labels are the system font, and without this the web view draws
    /// that email in its default serif. A font the email does set is left alone. Chat
    /// previews do not pass it.
    nonisolated static func buildForwardedPreviewHTML(_ html: String, isDarkMode: Bool) -> String {
        HTMLSanitizerService.shared.wrapHTMLForDisplay(
            html,
            isDarkMode: isDarkMode,
            displayPurpose: .preview,
            fallbackTypographyWhenUnset: true
        )
    }

    // MARK: - Delegate Methods (passthrough to services)

    func requestContactsAccess() async {
        await autocompleteService.requestAccess()
    }

    func addRecipient(_ recipient: Recipient) {
        guard !isSending else { return }
        recipientManager.addRecipient(recipient)
    }

    func addRecipient(email: String, displayName: String? = nil) {
        guard !isSending else { return }
        recipientManager.addRecipient(email: email, displayName: displayName)
    }

    func removeRecipient(_ recipient: Recipient) {
        guard !isSending else { return }
        recipientManager.removeRecipient(recipient)
    }

    func addRecipientFromInput() {
        guard !isSending, !hasDiscarded else { return }
        if recipientManager.addRecipientFromInput() {
            autocompleteService.clearAutocomplete()
        }
    }

    func searchContacts(query: String) {
        autocompleteService.searchContacts(query: query)
    }

    /// A system picker selection is independent of the typed address. An autocomplete
    /// selection below replaces its query, even when the query itself looks like an address.
    func addPickedContact(email: String, displayName: String?) {
        guard !isSending, !hasDiscarded else { return }
        addRecipientFromInput()
        if RecipientInputPolicy.classify(email, recipients: recipients) != .alreadyRecipient {
            recipientManager.addRecipient(email: email, displayName: displayName, preserveAddressCase: true)
        }
        recipientInput = ""
        clearAutocomplete()
    }

    func selectContact(_ contact: ContactSuggestion) {
        guard !isSending, !hasDiscarded else { return }
        guard let result = autocompleteService.selectContact(contact) else { return }
        if RecipientInputPolicy.classify(result.email, recipients: recipients) != .alreadyRecipient {
            recipientManager.addRecipient(email: result.email, displayName: result.displayName, preserveAddressCase: true)
        }
        recipientManager.recipientInput = ""
    }

    func clearAutocomplete() {
        autocompleteService.clearAutocomplete()
    }

    func addAttachment(_ attachment: Attachment) {
        guard !isSending else { return }
        attachmentManager.addAttachment(attachment)
    }

    func removeAttachment(_ attachment: Attachment) {
        guard !isSending else { return }
        attachmentManager.removeAttachment(attachment)
    }

    func setAttachmentImportInProgress(_ isInProgress: Bool, id: UUID) {
        attachmentManager.setImportInProgress(isInProgress, id: id)
    }

    // MARK: - Dropped files (the Mac)

    /// Whether this sheet's draft can be given a dropped file at all
    /// (`DraftFileDropPolicy.composeSheetAllowsDrop`).
    private var allowsDroppedFiles: Bool {
        DraftFileDropPolicy.composeSheetAllowsDrop(
            // The input bar, which has the pickers, is drawn where there is no subject field.
            showsAttachmentControls: !showSubjectField,
            isSending: isSending,
            hasDiscarded: hasDiscarded
        )
    }

    /// Whether files dragged over the sheet may be dropped on it now
    /// (`DraftFileDropPolicy.acceptsFiles`). False in Forward and in a new email for good,
    /// which is also what keeps a dropped file's path out of their text.
    var acceptsDroppedFiles: Bool {
        DraftFileDropPolicy.acceptsFiles(
            allowsDraftMutation: allowsDroppedFiles,
            isProcessingAttachments: isImportingAttachments,
            hasPendingDrop: pendingFileDrop != nil
        )
    }

    /// Files were dropped on the sheet. Returns whether the drop was taken; a drop that is
    /// taken becomes `pendingFileDrop`, which the input bar imports as the Files picker
    /// imports its own.
    func receiveDroppedFiles(_ urls: [URL]) -> Bool {
        switch DraftFileDropPolicy.decision(
            droppedURLs: urls,
            allowsDraftMutation: allowsDroppedFiles,
            isProcessingAttachments: isImportingAttachments,
            hasPendingDrop: pendingFileDrop != nil
        ) {
        case .refuse:
            return false
        case .accept(let fileURLs, let unsupportedFilenames):
            pendingFileDrop = DraftFileDrop(
                fileURLs: fileURLs,
                unsupportedFilenames: unsupportedFilenames
            )
            return true
        }
    }

    // MARK: - Stored draft

    /// The mode a re-opened draft's sheet is made with. A forward's is the forwarded email as
    /// the draft kept it; its subject, recipients, note and attachments are the draft's, filled
    /// in by `setupForMode`.
    static func mode(restoring restored: RestoredComposeDraft) -> Mode {
        switch restored.snapshot.kind {
        case .newMessage:
            return .newMessage
        case .newEmail:
            return .newEmail
        case .forward:
            let forward = restored.snapshot.forward
            return .forward(ComposeForwardModeContext(
                id: "restored-draft-\(restored.draftID.uuidString)",
                initialSubject: restored.snapshot.subject,
                forwardedPlainTextBody: forward?.plainTextBody ?? "",
                forwardedHTMLBody: forward?.htmlBody,
                forwardedInlineAttachmentInfos: [],
                forwardedRegularAttachments: [],
                initialRecipientEmails: [],
                initialBody: "",
                recoveredAttachmentReferences: [],
                recoveredMessageID: forward?.recoveredMessageID,
                forwardedPlainBodyIsComplete: forward?.plainTextBodyIsComplete
            ))
        }
    }

    /// The sheet is on screen: it is the one the quit flushes, and its draft is saved.
    func presentationDidAppear() {
        isPresentedOnScreen = true
        sheetDirectory.presented = self
    }

    /// Starts a save of the sheet's draft, after the debounce, at the scene's leaving the
    /// foreground, and at a quit: what `ComposeDraftStore` keeps, or its removal where the
    /// sheet holds nothing of the user's. Each start is counted until its task returns
    /// (`draftWriteTracker`), so the Mac's quit waits for it.
    func scheduleDraftSave() {
        guard isPresentedOnScreen, hasSetupMode, !isSending, !hasDiscarded, !forwardSetupFailed else { return }
        draftSaveTask?.cancel()
        let write = draftWriteTracker.beginWrite()
        draftSaveTask = Task { [weak self] in
            defer { write.end() }
            await self?.saveDraft()
        }
    }

    /// The app is quitting (`ComposeSheetDirectory.flushForTermination`): the save the
    /// debounce has not made yet, now.
    func saveDraftForTermination() {
        scheduleDraftSave()
    }

    /// The save `scheduleDraftSave` started, for a test to await.
    var pendingDraftSave: Task<Void, Never>? { draftSaveTask }

    private func saveDraft() async {
        do {
            try await draftSerializer.performThrowingCleanupSensitiveMutation { [self] in
                try await writeDraftWithoutCleanupInterleaving()
            }
        } catch is CancellationError {
            // A newer save writes the sheet as it is then.
        } catch {
            Log.error("Failed to save the compose draft", category: .message, error: error)
        }
    }

    /// Reads the sheet inside the cleanup-sensitive gate, so a save queued before a send, a
    /// discard or a sign-out writes nothing that was sent, discarded or another account's.
    private func writeDraftWithoutCleanupInterleaving() throws {
        guard isPresentedOnScreen, sheetDirectory.presented === self,
              !isSending, !hasDiscarded else { return }
        try writeSheetAsItsDraft()
    }

    /// The draft as the sheet holds it, or its removal where the sheet holds nothing of the
    /// user's. Call inside the cleanup-sensitive gate.
    private func writeSheetAsItsDraft() throws {
        guard hasSetupMode, !forwardSetupFailed,
              currentAccountEmail() == draftAccountEmail else { return }
        if hasUserEdits {
            try draftStore.save(currentDraftSnapshot(), attachments: draftOwnedAttachments, draftID: draftID)
        } else {
            try draftStore.discard(draftID: draftID)
        }
    }

    /// The sheet ended without the user's discard: its last edits are saved, and its attachments
    /// go except the ones the stored draft owns, which it is opened again with. Its save runs
    /// unless another sheet is on screen by then, whose draft is the one kept.
    private func keepStoredDraftAndLetGo() {
        draftSaveTask?.cancel()
        let write = draftWriteTracker.beginWrite()
        // The sheet is gone, and its attachments must be let go whatever becomes of it.
        draftSaveTask = Task { [self] in
            defer { write.end() }
            do {
                try await draftSerializer.performThrowingCleanupSensitiveMutation { [self] in
                    try await writeFinalDraftWithoutCleanupInterleaving()
                }
            } catch is CancellationError {
            } catch {
                Log.error("Failed to save the compose draft as its sheet ended", category: .message, error: error)
            }
            attachmentManager.clear()
        }
    }

    /// The ended sheet's last save, unless another sheet is on screen, whose draft is the one
    /// kept.
    private func writeFinalDraftWithoutCleanupInterleaving() throws {
        guard sheetDirectory.presented == nil || sheetDirectory.presented === self else { return }
        try writeSheetAsItsDraft()
    }

    /// The user discarded the sheet: its stored draft is removed, which takes its attachments
    /// off it, and then every attachment the sheet holds is deleted. The removal waits while the
    /// app quits, when nothing removes the stored draft. A removal whose save fails is rolled
    /// back (`ComposeDraftStore.discard`), so the draft owns its attachments again and the clear
    /// spares them.
    private func removeStoredDraftAndAttachments() {
        draftSaveTask?.cancel()
        let write = draftWriteTracker.beginWrite()
        // Held to the end, so the attachments are deleted after the draft is gone.
        draftSaveTask = Task { [self] in
            defer { write.end() }
            if !sheetDirectory.isTerminating {
                await discardStoredDraft()
            }
            attachmentManager.clear()
        }
    }

    private func discardStoredDraft() async {
        do {
            try await draftSerializer.performThrowingCleanupSensitiveMutation { [self] in
                try await discardStoredDraftWithoutCleanupInterleaving()
            }
        } catch is CancellationError {
        } catch {
            Log.error("Failed to remove the discarded compose draft", category: .message, error: error)
        }
    }

    private func discardStoredDraftWithoutCleanupInterleaving() throws {
        guard currentAccountEmail() == draftAccountEmail else { return }
        try draftStore.discard(draftID: draftID)
    }

    /// The attachments the stored draft owns: every one the sheet holds.
    private var draftOwnedAttachments: [Attachment] {
        attachments + attachmentManager.inlineAttachments
    }

    /// The sheet as its stored draft.
    func currentDraftSnapshot() -> StoredComposeDraft {
        let kind: StoredComposeDraft.Kind
        let forward: StoredComposeDraft.Forward?
        switch mode {
        case .newMessage:
            kind = .newMessage
            forward = nil
        case .newEmail:
            kind = .newEmail
            forward = nil
        case .forward(let context):
            kind = .forward
            forward = .init(
                plainTextBody: forwardedPlainTextBody,
                htmlBody: forwardedHTMLBody,
                recoveredMessageID: context.recoveredMessageID,
                plainTextBodyIsComplete: context.forwardedPlainBodyIsComplete
            )
        }
        return StoredComposeDraft(
            kind: kind,
            recipients: recipients.map { .init(email: $0.email, displayName: $0.displayName) },
            recipientInput: recipientInput,
            subject: subject,
            body: body,
            forward: forward
        )
    }

    private func fill(from restored: RestoredComposeDraft) {
        let snapshot = restored.snapshot
        subject = snapshot.subject
        body = snapshot.body
        for recipient in snapshot.recipients {
            recipientManager.addRecipient(email: recipient.email, displayName: recipient.displayName, preserveAddressCase: true)
        }
        recipientManager.recipientInput = snapshot.recipientInput
        if let forward = snapshot.forward {
            forwardedHTMLBody = forward.htmlBody
            forwardedPlainTextBody = forward.plainTextBody
        }
        attachmentManager.adoptRestoredAttachments(restored.attachments)
    }

    // MARK: - Send Message

    func presentationDidDisappear(isPresented: Bool) {
        // A nested picker can cover the composer while its own sheet remains presented.
        guard !isPresented else { return }
        isPresentedOnScreen = false
        if sheetDirectory.presented === self {
            sheetDirectory.presented = nil
        }
        presentationEnded()
    }

    /// The sheet is gone, and the user did not discard it: swiped away, or taken down unasked
    /// (a sign-out or a revoked session closing the mailbox, a chat popped under its Forward,
    /// the app quitting). SwiftUI tells none of these from a swipe, so each keeps the stored
    /// draft, with the sheet's last edits (`keepStoredDraftAndLetGo`): a draft kept that was
    /// not wanted costs far less than text lost. Only the user's own discard removes it. After
    /// a discard or a send, which ended the sheet already, it does nothing.
    func presentationEnded() {
        if isSending {
            endedDuringSend = true
            return
        }
        guard !hasDiscarded else { return }
        hasDiscarded = true
        keepStoredDraftAndLetGo()
    }

    /// The user's own discard: Cancel, the close button, the Mac's confirmed discard. The stored
    /// draft goes, and the sheet's attachments with it. During a send it waits for the send's
    /// end, which writes the draft back first when it rolls back to the composer.
    func discard() {
        if isSending {
            discardAfterSend = true
        } else {
            guard !hasDiscarded else { return }
            hasDiscarded = true
            removeStoredDraftAndAttachments()
        }
    }

    func send() async -> Bool {
        lastSentConversationReference = nil
        guard canSend else { return false }

        addRecipientFromInput()
        isSending = true
        defer {
            isSending = false
            if !hasDiscarded {
                if discardAfterSend {
                    hasDiscarded = true
                    removeStoredDraftAndAttachments()
                } else if endedDuringSend {
                    hasDiscarded = true
                    keepStoredDraftAndLetGo()
                }
            }
        }
        errorAlert = nil
        // The draft the send takes over: its optimistic save deletes the stored row in its own
        // transaction, and a rollback to this sheet puts it back in its own.
        let draftHandOff = ComposeDraftHandOff(draftID: draftID, snapshot: currentDraftSnapshot())

        let result: OutboundMessageResult?
        do {
            let recipientEmails = recipients.map { $0.email }
            result = try await outboundMessageCoordinator.send(preparing: { [self] in
                let myAliases = await AliasManager.shared.getAliases(from: storage.viewContext)
                return try makeOutboundSendRequest(
                    recipientEmails: recipientEmails,
                    myAliases: myAliases,
                    draftHandOff: draftHandOff
                )
            })
        } catch {
            Log.error("Failed to create optimistic message", category: .message, error: error)
            errorAlert = ComposeErrorAlert(message: error.localizedDescription)
            return false
        }
        guard let result else {
            return false
        }

        lastSentConversationReference = result.conversationReference
        hasDiscarded = true
        attachmentManager.relinquishAttachmentsAfterSend()
        return true
    }

    private func makeOutboundSendRequest(
        recipientEmails: [String],
        myAliases: Set<String>,
        draftHandOff: ComposeDraftHandOff
    ) throws -> OutboundMessageRequest {
        switch mode {
        case .newMessage, .newEmail:
            return .compose(
                .init(
                    recipientEmails: recipientEmails,
                    subject: subject,
                    body: body,
                    attachments: try outboundAttachmentContextBuilder.buildSendAttachments(from: attachments),
                    optimisticConversation: makeOptimisticConversationReference(forRecipients: recipientEmails, myAliases: myAliases),
                    composeDraft: draftHandOff
                )
            )

        case .forward(let context):
            let inlineInfos = try outboundAttachmentContextBuilder.buildInlineAttachmentInfos(
                from: attachmentManager.inlineAttachments
            )
            return .forward(
                .init(
                    recipientEmails: recipientEmails,
                    subject: subject,
                    body: body,
                    attachments: try outboundAttachmentContextBuilder.buildSendAttachments(
                        from: attachments,
                        including: inlineInfos
                    ),
                    forwardedPlainTextBody: forwardedPlainTextBody,
                    forwardedHTMLBody: forwardedHTMLBody,
                    forwardedInlineAttachmentInfos: inlineInfos,
                    optimisticConversation: makeOptimisticConversationReference(forRecipients: recipientEmails, myAliases: myAliases),
                    inlineAttachments: try outboundAttachmentContextBuilder.buildSendAttachments(
                        from: attachmentManager.inlineAttachments
                    ),
                    recoveredMessageID: context.recoveredMessageID,
                    composeDraft: draftHandOff,
                    forwardedPlainBodyIsComplete: context.forwardedPlainBodyIsComplete
                )
            )

        }
    }

    private static func isAttachmentReadyToSend(_ attachment: Attachment) -> Bool {
        guard let localURL = attachment.localURLValue else { return false }
        return !localURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func makeOptimisticConversationReference(
        forRecipients recipients: [String],
        myAliases: Set<String>
    ) -> OptimisticConversationReference? {
        guard let identity = makeRecipientParticipantSetIdentity(
            recipients: recipients,
            myAliases: myAliases
        ) else { return nil }

        return .participantHash(identity.participantHash)
    }
}

struct ComposeErrorAlert: Identifiable {
    let id = UUID()
    let message: String
}
