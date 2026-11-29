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
    private var discardAfterSend = false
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
    var autocompleteContacts: [ContactsService.ContactMatch] { autocompleteService.autocompleteContacts }
    var showAutocomplete: Bool { autocompleteService.showAutocomplete }
    var isForwardMode: Bool {
        if case .forward = mode { return true }
        return false
    }
    var forwardedPreviewText: String { forwardedPlainTextBody }
    var forwardedPreviewInlineResources: [CIDSchemeHandler.LocalResource] {
        attachmentManager.inlineAttachments.compactMap { attachment in
            guard let contentID = attachment.contentId, let localURL = attachment.readableLocalURLValue else { return nil }
            return .init(contentID: contentID, localURL: localURL, mimeType: attachment.mimeTypeValue)
        }
    }

    var canSend: Bool {
        let hasValidRecipients = !recipients.isEmpty && recipients.allSatisfy { $0.isValid }
        guard hasValidRecipients,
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
        // A closure literal, not a bare reference to the static function: converted to a
        // `@Sendable` type, the reference draws a warning (a non-Sendable function value) that
        // CI's Swift 6.2 may promote under warnings-as-errors.
        forwardedPreviewBuilder: @escaping ForwardedPreviewBuilder = { html, isDarkMode in
            ComposeViewModel.buildForwardedPreviewHTML(html, isDarkMode: isDarkMode)
        }
    ) {
        let resolvedDependencies = dependencies ?? Dependencies.shared.makeComposeDependencies()
        self.mode = mode
        self.forwardedPreviewBuilder = forwardedPreviewBuilder
        // A forward with stored HTML starts on the placeholder the preview is built behind,
        // never on the plain-text box, which is 80 points shorter and would show the
        // forwarded text for a moment before the preview replaced it.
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
    }

    func setupForMode() {
        guard !hasSetupMode else { return }
        hasSetupMode = true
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
    /// display wrap of the whole stored HTML (two SwiftSoup parses and their serializations,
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
        return Task { [weak self] in
            // Detached: a plain `Task` here inherits the main actor and builds on it.
            let wrappedHTML = await Task.detached(priority: .userInitiated) {
                builder(forwardedHTMLBody, isDarkMode)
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

    /// The default preview builder: today's call, unchanged, so the preview is the same
    /// HTML it was when it was built on the main actor. `nonisolated` and handed only a
    /// `String` and a `Bool`, so it runs in a detached task; it reads the shared sanitizer
    /// inside, where a capture of that non-`Sendable` class would fail CI's Swift 6.2.
    nonisolated static func buildForwardedPreviewHTML(_ html: String, isDarkMode: Bool) -> String {
        HTMLSanitizerService.shared.wrapHTMLForDisplay(
            html,
            isDarkMode: isDarkMode,
            displayPurpose: .preview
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
        guard !isSending else { return }
        if recipientManager.addRecipientFromInput() {
            autocompleteService.clearAutocomplete()
        }
    }

    func searchContacts(query: String) {
        autocompleteService.searchContacts(query: query)
    }

    func selectContact(_ contact: ContactsService.ContactMatch, email: String? = nil) {
        guard !isSending else { return }
        let result = autocompleteService.selectContact(contact, email: email)
        recipientManager.addRecipient(email: result.email, displayName: result.displayName)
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

    // MARK: - Send Message

    func presentationDidDisappear(isPresented: Bool) {
        // A nested picker can cover the composer while its own sheet remains presented.
        guard !isPresented else { return }
        discard()
    }

    func discard() {
        if isSending {
            discardAfterSend = true
        } else {
            hasDiscarded = true
            attachmentManager.clear()
        }
    }

    func send() async -> Bool {
        lastSentConversationReference = nil
        guard canSend else { return false }

        isSending = true
        defer {
            isSending = false
            if discardAfterSend {
                hasDiscarded = true
                attachmentManager.clear()
            }
        }
        errorAlert = nil

        let result: OutboundMessageResult?
        do {
            let recipientEmails = recipients.map { $0.email }
            result = try await outboundMessageCoordinator.send(preparing: { [self] in
                let myAliases = await AliasManager.shared.getAliases(from: storage.viewContext)
                return try makeOutboundSendRequest(
                    recipientEmails: recipientEmails,
                    myAliases: myAliases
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

    private func makeOutboundSendRequest(recipientEmails: [String], myAliases: Set<String>) throws -> OutboundMessageRequest {
        switch mode {
        case .newMessage, .newEmail:
            return .compose(
                .init(
                    recipientEmails: recipientEmails,
                    subject: subject,
                    body: body,
                    attachments: try outboundAttachmentContextBuilder.buildSendAttachments(from: attachments),
                    optimisticConversation: makeOptimisticConversationReference(forRecipients: recipientEmails, myAliases: myAliases)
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
                    recoveredMessageID: context.recoveredMessageID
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
