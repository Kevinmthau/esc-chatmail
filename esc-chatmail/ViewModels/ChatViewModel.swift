import Foundation
import CoreData
import Combine
import SwiftUI

/// Composer-only state kept separate from the thread's broader presentation state.
///
/// Views that render the reply composer should observe this object directly. Its
/// changes are intentionally not forwarded through `ChatViewModel.objectWillChange`
/// so typing and reply-target updates do not invalidate the message list.
@MainActor
final class ChatComposerState: ObservableObject {
    @Published var replyText: String
    /// Only the field calls this handler. Restores, send clears and handoffs
    /// assign replyText directly and must not start speculative preparation.
    var onReplyTextFieldEdit: (() -> Void)?

    func setReplyTextFromField(_ text: String) {
        guard !replyText.utf8.elementsEqual(text.utf8) else { return }
        replyText = text
        onReplyTextFieldEdit?()
    }
    @Published var replyingTo: Message? {
        didSet {
            if let replyingTo {
                replyAnchor = replyingTo
            }
        }
    }
    // Dismissing the quote changes presentation, not the draft's destination.
    private(set) var replyAnchor: Message?
    /// Leased by `attachmentRowWriter` each time the list changes (architecture review 2026-11,
    /// concurrency-model#3 (D)): a file's row is stored with no owner as its import finishes,
    /// and stays so until a draft save or a send's graph takes it, so a row this composer was
    /// handed by another (a chat opened again, a reply that came back) must be leased here
    /// before the one that gave it lets its lease go.
    @Published var attachments: [Attachment] {
        didSet { attachmentRowWriter.lease(attachments) }
    }
    /// Stores the files this composer's imports finish (`AttachmentPicker`,
    /// `DocumentAttachmentImporter`) off the main actor, and leases the files it holds until it
    /// is deallocated (`DraftAttachmentRowWriter`).
    let attachmentRowWriter: DraftAttachmentRowWriter
    @Published var isProcessingAttachments = false
    @Published var isPreparingPastedPictures = false
    /// The screen owning this composer may be replaced while a paste is prepared.
    /// A detached paste may only enqueue work while its original picker is present.
    var mayAcceptPastedImageFiles: @MainActor () -> Bool = { true }
    /// Files dropped on the chat that the composer's attachment picker has yet to take
    /// (`receiveDroppedFiles`). The picker clears it as it starts the import, and until then
    /// no other drop is taken: this is the only place the first one's files are kept.
    @Published var pendingFileDrop: DraftFileDrop?
    @Published var recoveredReplyEnvelope: StoredReplyEnvelope?
    @Published var unavailableReplyTargetURI: URL?
    /// The reply's recipients where they are not the chat's own people, for
    /// the row above the field to name (`ReplyIndicatorPolicy`); nil where
    /// the reply goes to the people the chat's title names. Those the title
    /// does not name come first (`ReplyAddressing.recipientsToAnnounce`):
    /// this is the order they are named in, not the reply's. Kept current by
    /// `ChatViewModel.refreshAnnouncedReplyRecipients`; it only describes what
    /// a send would do and decides nothing about one.
    @Published var announcedReplyRecipients: [String]?
    /// True only from the send tap until the optimistic message is durable
    /// (`ChatViewModel.sendReply`): milliseconds, during which the composer's
    /// content lives in the send's snapshot. It blocks a second send, draft
    /// autosave and target changes for that window, not typing, and defers
    /// Archive and Report Spam to its end (`ChatConversationExitActionPolicy`).
    @Published private(set) var isSending = false
    private var discardsAttachmentsWhenSendFinishes = false

    init(
        replyText: String = "",
        replyingTo: Message? = nil,
        attachments: [Attachment] = [],
        attachmentRowWriter: DraftAttachmentRowWriter = DraftAttachmentRowWriter()
    ) {
        self.replyText = replyText
        self.replyingTo = replyingTo
        self.replyAnchor = replyingTo
        self.attachmentRowWriter = attachmentRowWriter
        self.attachments = attachments
        attachmentRowWriter.lease(attachments)
    }

    func replaceReplyTarget(_ message: Message?) {
        replyAnchor = message
        replyingTo = message
    }

    var hasDraftContent: Bool {
        Self.hasDraftContent(
            replyText: replyText,
            hasAttachments: !attachments.isEmpty
        )
    }

    var hasDraftContentPublisher: AnyPublisher<Bool, Never> {
        Publishers.CombineLatest($replyText, $attachments)
            .map { replyText, attachments in
                Self.hasDraftContent(
                    replyText: replyText,
                    hasAttachments: !attachments.isEmpty
                )
            }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    /// Pure, and asked from outside the main actor too (`ChatComposerPolicy.showsSendArrow`).
    nonisolated static func hasDraftContent(
        replyText: String,
        hasAttachments: Bool
    ) -> Bool {
        !replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            hasAttachments
    }

    /// Whether files dragged over the chat may be dropped on it now
    /// (`DraftFileDropPolicy.acceptsFiles`).
    var acceptsDroppedFiles: Bool {
        DraftFileDropPolicy.acceptsFiles(
            allowsDraftMutation: ChatReplyBarControlPolicy.allowsDraftMutation(isSending: isSending),
            isProcessingAttachments: isProcessingAttachments,
            hasPendingDrop: pendingFileDrop != nil,
            isPreparingPastedPictures: isPreparingPastedPictures
        )
    }

    /// Files were dropped on the chat, or pasted into its reply field. Returns whether they
    /// were taken; what is taken becomes `pendingFileDrop`, which the composer's attachment
    /// picker imports.
    ///
    /// - Parameter temporaryFiles: Those of `urls` the app wrote only for this request, a
    ///   pasted image's file. They go with the request, and whoever imports it removes them
    ///   (`DraftFileDrop.temporaryFiles`). Where the request is refused they are the
    ///   caller's to remove.
    func receiveDroppedFiles(_ urls: [URL], temporaryFiles: [PastedImageFile] = []) -> Bool {
        switch DraftFileDropPolicy.decision(
            droppedURLs: urls,
            allowsDraftMutation: ChatReplyBarControlPolicy.allowsDraftMutation(isSending: isSending),
            isProcessingAttachments: isProcessingAttachments,
            hasPendingDrop: pendingFileDrop != nil,
            isPreparingPastedPictures: isPreparingPastedPictures
        ) {
        case .refuse:
            return false
        case .accept(let fileURLs, let unsupportedFilenames):
            pendingFileDrop = DraftFileDrop(
                fileURLs: fileURLs,
                unsupportedFilenames: unsupportedFilenames,
                temporaryFiles: temporaryFiles
            )
            return true
        }
    }

    /// Pictures pasted into the reply field, each written to a file of the app's own
    /// (`PastedImageFile`): imported as dropped files are, and removed by whoever imports
    /// them. Returns whether they were taken; where they were not they are the caller's to
    /// remove.
    func receivePastedImageFiles(_ files: [PastedImageFile]) -> Bool {
        guard mayAcceptPastedImageFiles() else { return false }
        return receiveDroppedFiles(files.map(\.url), temporaryFiles: files)
    }

    func beginSending() -> Bool {
        guard !isSending, !isProcessingAttachments, !isPreparingPastedPictures else { return false }
        isSending = true
        return true
    }

    func finishSending() {
        isSending = false
        if discardsAttachmentsWhenSendFinishes {
            discardsAttachmentsWhenSendFinishes = false
            discardUnsentAttachments()
        }
    }

    func requestUnsentAttachmentDiscard() {
        guard isSending else {
            discardUnsentAttachments()
            return
        }
        discardsAttachmentsWhenSendFinishes = true
    }

    func discardUnsentAttachments() {
        let discarded = attachments
        attachments.removeAll()
        Self.discardUnsentAttachments(discarded)
    }

    /// Deletes the attachments no message has adopted, rows and the files the app made.
    static func discardUnsentAttachments(_ attachments: [Attachment]) {
        let discardedAttachments = attachments.filter { attachment in
            attachment.managedObjectContext != nil && !attachment.isDeleted && attachment.message == nil
        }

        for attachment in discardedAttachments {
            if attachment.isLocalAttachment {
                AttachmentPaths.deleteFile(at: attachment.localURL)
                AttachmentPaths.deleteFile(at: attachment.previewURL)
            }

            attachment.managedObjectContext?.delete(attachment)
        }
    }
}

/// ViewModel for ChatView - manages chat state and message operations
@MainActor
final class ChatViewModel: ObservableObject {
    // MARK: - Published State

    @Published var destination: ChatDestination?
    @Published var resolvedDisplayName: String?
    @Published var effectiveParticipantCount: Int?
    /// The participants `resolvedDisplayName` and `effectiveParticipantCount` were read from,
    /// with their names and photos, for the Mac chat header's avatar
    /// (`ChatHeaderPolicy.avatar`). Nil until the load lands, and always for a mailing list,
    /// which loads none (`shouldLoadResolvedDisplayName`).
    ///
    /// Set in the same main-actor turn as the other two, which SwiftUI takes as one update, so
    /// the iOS chat, which never reads this, is not updated again for it. That is SwiftUI's
    /// documented behavior and was not measured; the iOS chat was drawn before and after this
    /// existed and the pictures match (`docs/mac-imessage-ui-plan.md`, "PR 3 as built").
    @Published private(set) var participantInfo: ParticipantLoader.ParticipantInfo?
    @Published var sendErrorAlert: ChatSendErrorAlert?

    // MARK: - Composer State

    let composerState = ChatComposerState()

    /// Source-compatible access for existing callers. Composer UI should observe
    /// `composerState` directly rather than the full chat view model.
    var replyText: String {
        get { composerState.replyText }
        set { composerState.replyText = newValue }
    }

    /// Source-compatible access for existing callers. Composer UI should observe
    /// `composerState` directly rather than the full chat view model.
    var replyingTo: Message? {
        get { composerState.replyingTo }
        set { composerState.replyingTo = newValue }
    }

    // MARK: - Composed Services

    var contactManager: ChatContactManager

    // MARK: - Dependencies

    let conversation: Conversation
    let messageActions: MessageActions
    private let outboundMessageCoordinator: any OutboundMessageCoordinating
    private let outboundAttachmentContextBuilder: OutboundAttachmentContextBuilder
    private var outboundReplyContextBuilder: OutboundReplyContextBuilder
    private let composeForwardModeContextBuilder: ComposeForwardModeContextBuilder
    private let downloadAttachmentForForwarding: @MainActor (Attachment) async -> GmailAttachmentSource.DownloadResult
    private let restoreMissingForwardParts: @MainActor (Message, GmailAttachmentSource, Set<String>) async -> Bool
    private let recoverBodyForForwarding: @MainActor (String) async -> GmailAttachmentSource?
    private struct ForwardPreparation {
        let id: UUID
        let messageObjectID: NSManagedObjectID
        let task: Task<Void, Never>
    }
    /// A forward waiting for its message's attachments to download before its draft opens
    /// (`setMessageToForward`).
    private var forwardPreparation: ForwardPreparation?
    /// Internal for tests, which await it.
    var forwardPreparationTask: Task<Void, Never>? { forwardPreparation?.task }
    /// Whether anything modal covers the app, wherever it was presented from
    /// (`AppModalPresentation`). Internal so tests can stand in for Quick Look.
    var isModalShownOverApp: @MainActor () -> Bool = { AppModalPresentation.isShowing() }

    private let authSession: AuthSession
    private let htmlContentHandler: HTMLContentHandler
    private let participantLoader: ParticipantLoader
    private let viewContext: NSManagedObjectContext
    private let conversationObjectID: NSManagedObjectID
    private let conversationContext: NSManagedObjectContext?
    private let conversationDisplayNameHint: String?
    private let replyOptimisticConversation: OptimisticConversationReference
    private let contactsResolver: any ContactsResolving
    private var cancellables = Set<AnyCancellable>()
    private let draftStore: ChatReplyDraftStore
    private let draftAccountEmail: String?
    private let tokenManager: any TokenManagerProtocol
    private var tokenPrewarmTask: Task<Void, Never>?
    private let conversationMutationSerializer: ConversationRollupMutationSerializer
    /// The lease a draft save written off the main actor holds, so that
    /// account teardown waits for it (`saveReplyDraftWithoutCleanupInterleaving`).
    private let accountWorkCoordinator: SyncRunCoordinator
    @Published private(set) var draftRestoreFailed = false
    private let composerDirectory: ChatReplyComposerDirectory
    /// This view model's presentation in `composerDirectory`. Only the newest
    /// presentation for the conversation writes its durable draft.
    private var composerPresentationGeneration: UInt64 = 0
    private var quotePreparationTask: Task<Void, Never>?
    private var quotePreparationSource: ReplyQuotedHTMLSource?
    /// A draft save was requested and has not read this composer yet
    /// (`startReplyDraftSave`). It waits its turn on the cleanup gate, so
    /// until it runs this composer can hold text the stored draft lacks. A
    /// composer created for the chat in that time takes the draft from this
    /// one (`handOverOwedReplyDraft`). Also true while a save that read it
    /// is held for a reply of the chat that is not durable yet
    /// (`writeComposerToReplyDraft`), which wrote nothing.
    private var replyDraftSaveIsOwed = false
    /// A draft save read this composer and is writing it off the main actor,
    /// and its save has not reached the view context yet
    /// (`writeComposerToReplyDraft`). Until it has, the stored draft can lack
    /// what this composer holds, as while a save is owed, so a composer
    /// created for the chat meanwhile takes the draft from this one
    /// (`handOverOwedReplyDraft`). Not part of `replyDraftSaveIsOwed`, which
    /// the quit's flush also asks: a change typed since the read is still
    /// one the flush must save.
    private var replyDraftSaveIsBeingWritten = false
    /// The files a Discard Draft took off the composer while a draft save of
    /// the chat was written off the main actor, deleted once that write has
    /// ended (`discardStoredDraftAfterOffMainWrite`).
    private var attachmentsDiscardedDuringOffMainWrite: [Attachment] = []
#if DEBUG
    /// Runs on the writer's queue just before a draft save written off the
    /// main actor saves (`ChatReplyDraftStore.saveThroughWriter`), so tests
    /// can tell which thread saved and hold the save while the main actor
    /// runs.
    var offMainReplyDraftWillSave: (@Sendable (NSManagedObjectContext) -> Void)?
#else
    private let offMainReplyDraftWillSave: (@Sendable (NSManagedObjectContext) -> Void)? = nil
#endif
    /// The composer changed after a draft save last read it: the 350 ms
    /// debounce owes it a save. Set on every `objectWillChange` of the
    /// composer, the publisher the debounce follows, cleared where a save
    /// reads the composer, and set again when that save throws or is held
    /// (`writeComposerToReplyDraft`), having written nothing. Only the quit's
    /// flush asks
    /// (`saveReplyDraftChangeForTermination`).
    private var composerChangedSinceDraftRead = false
    /// An unsent reply on its way to the stored draft, with the text this
    /// composer received after the tap, the send registration the merge
    /// ends, and whether the reply is newer than the stored draft.
    private typealias UnsentReplyAwaitingDraftMerge = (
        snapshot: ChatReplySendSnapshot,
        typedSinceSend: String,
        notice: UnsentReplyNotice,
        unpersistedSend: ChatReplyComposerDirectory.UnpersistedSend?,
        isNewerThanStoredDraft: Bool
    )
    /// Unsent replies waiting for the cleanup gate to merge them into the
    /// stored draft (`handOffUnsentReply`).
    private var unsentRepliesAwaitingDraftMerge: [UnsentReplyAwaitingDraftMerge] = []
    /// Unsent replies whose merge found another reply of the chat
    /// unpersisted and wrote nothing
    /// (`mergeUnsentRepliesIntoDraftWithoutCleanupInterleaving`), until the
    /// last such send ends (`mergeUnsentRepliesHeldForUnpersistedSend`).
    /// The composer directory holds this view model meanwhile, and the
    /// replies are in memory only, as a held draft save is.
    private var unsentRepliesHeldForUnpersistedSend: [UnsentReplyAwaitingDraftMerge] = []
    /// The screen went away while a send held `isSending`, so its save was
    /// skipped and anything typed since the tap exists only here. The send's
    /// release saves it or hands it on (`saveComposerLeftWhileSending`).
    private var savesComposerWhenSendReleases = false
    /// Archive or Report Spam tapped while a send held `isSending`, with the
    /// dismissal of the screen it was tapped on. The send's release settles
    /// it (`settleDeferredConversationExitAction`).
    private var deferredConversationExitAction: (
        action: ChatConversationExitActionPolicy.Action,
        dismiss: @MainActor () -> Void
    )?

    // MARK: - Task Management

    private let taskManager = ViewModelTaskManager()
    private let prefetchTaskManager = ViewModelTaskManager()

    var isEffectivelyOneToOneConversation: Bool {
        if conversation.conversationType == .list {
            return false
        }

        if let effectiveParticipantCount {
            return effectiveParticipantCount <= 1
        }

        return conversation.conversationType == .oneToOne
    }

    var displayNameForNavigation: String? {
        if conversation.conversationType == .list,
           let storedDisplayName = conversation.displayName?
               .trimmingCharacters(in: .whitespacesAndNewlines),
           !storedDisplayName.isEmpty {
            return storedDisplayName
        }

        return resolvedDisplayName
    }

    var emailReaderRoute: EmailReaderRoute? {
        guard case .emailReader(let route) = destination else {
            return nil
        }
        return route
    }

    // MARK: - Initialization

    init(
        conversation: Conversation,
        chatDependencies: ChatDependencies,
        conversationMutationSerializer: ConversationRollupMutationSerializer = .shared,
        composerDirectory: ChatReplyComposerDirectory? = nil,
        notificationCenter: NotificationCenter = .default,
        accountWorkCoordinator: SyncRunCoordinator = .shared
    ) {
        if conversation.objectID.isTemporaryID {
            try? chatDependencies.storage.viewContext.obtainPermanentIDs(for: [conversation])
        }
        self.conversation = conversation
        self.authSession = chatDependencies.session.authSession
        self.htmlContentHandler = chatDependencies.content.htmlContentHandler
        self.participantLoader = chatDependencies.contacts.participantLoader
        self.viewContext = chatDependencies.storage.viewContext
        self.draftStore = ChatReplyDraftStore(context: chatDependencies.storage.viewContext)
        self.draftAccountEmail = chatDependencies.session.authSession.userEmail
        self.tokenManager = chatDependencies.session.tokenManager
        self.conversationMutationSerializer = conversationMutationSerializer
        self.accountWorkCoordinator = accountWorkCoordinator
        self.composerDirectory = composerDirectory ?? .shared
        self.conversationObjectID = conversation.objectID
        self.conversationContext = conversation.managedObjectContext
        self.conversationDisplayNameHint = conversation.displayName
        self.replyOptimisticConversation = .existingConversation(
            ConversationReference(objectID: conversation.objectID)
        )
        self.contactsResolver = chatDependencies.contacts.contactsResolver
        self.messageActions = chatDependencies.messaging.messageActions
        self.outboundMessageCoordinator = chatDependencies.messaging.outboundMessageCoordinator
        self.outboundAttachmentContextBuilder = chatDependencies.messaging.outboundAttachmentContextBuilder
        self.outboundReplyContextBuilder = chatDependencies.messaging.outboundReplyContextBuilder
        self.composeForwardModeContextBuilder = chatDependencies.messaging.composeForwardModeContextBuilder
        self.downloadAttachmentForForwarding = chatDependencies.messaging.downloadAttachmentForForwarding
        self.restoreMissingForwardParts = chatDependencies.messaging.restoreMissingForwardParts
        self.recoverBodyForForwarding = chatDependencies.messaging.recoverBodyForForwarding
        self.contactManager = chatDependencies.contacts.makeChatContactManager()

        // Forward child observable changes to trigger view updates
        forwardChanges(from: contactManager, storing: &cancellables)
        // Before `present` below: the draft may come from the composer that
        // owns it until then.
        let tookOverOwedDraft = restoreReplyDraft()
        // Undebounced, beside the debounce: what a quit within the 350 ms
        // must save at once (`saveReplyDraftChangeForTermination`).
        composerState.objectWillChange
            .sink { [weak self] _ in self?.composerChangedSinceDraftRead = true }
            .store(in: &cancellables)
        composerState.objectWillChange
            .debounce(for: .milliseconds(350), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleReplyDraftSave() }
            .store(in: &cancellables)
        // Every later change of the reply target, whoever makes it (a pick, an
        // automatic pass, a restored draft, the X that drops the quote). The
        // target as it is now is covered by `initializeReplyingTo`, which the
        // chat calls as it loads: nothing is read here for a chat that may
        // never be shown. The publisher fires before the new value is stored,
        // so the anchor is worked out from it: a message replaces the anchor,
        // and nil leaves it, unless `replaceReplyTarget` cleared it first.
        composerState.$replyingTo
            .dropFirst()
            .sink { [weak self] newTarget in
                guard let self else { return }
                self.discardPreparedQuote()
                self.refreshAnnouncedReplyRecipients(
                    replyAnchor: newTarget ?? self.composerState.replyAnchor
                )
            }
            .store(in: &cancellables)
        composerState.onReplyTextFieldEdit = { [weak self] in self?.prepareQuoteForDraftEdit() }
        // What a reply's recipients are read from also changes with no change
        // of target: the contact links a sync's cleanup adopts, the
        // conversation's rows it repairs, the user's aliases. Without this a
        // chat left open (on the Mac, for hours) kept naming, or not naming,
        // the recipients of a reply whose destination a changed contact card
        // had moved.
        //
        // Two posts, because neither covers the other. Stored aliases change
        // only in a sync run that succeeded, which posts `.syncCompleted`.
        // Links and rows are written by `DataCleanupService`'s cleanup runs,
        // and not every one of those is the tail of a successful sync: the
        // daily database cleanup runs outside any, and listening for
        // `.syncCompleted` alone left its row repairs and merges unread until
        // a sync next succeeded, which offline is not soon.
        //
        // An incremental sync makes both posts back to back, cleanup first.
        // The quiet interval makes one refresh of the two, and the posts can
        // come from any thread.
        notificationCenter.publisher(for: .syncCompleted)
            .merge(with: notificationCenter.publisher(for: .conversationCleanupFinished))
            .debounce(for: Self.replyAddressingRefreshQuietInterval, scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.hasInitializedReplyTarget else { return }
                self.refreshAnnouncedReplyRecipients(replyAnchor: self.composerState.replyAnchor)
            }
            .store(in: &cancellables)
        // Created for a screen that is about to show it: from here on this
        // composer owns the conversation's draft, superseding any view model
        // that a still-running send keeps alive for a screen that is gone.
        composerPresentationGeneration = self.composerDirectory.present(self, for: conversationObjectID)
        composerState.mayAcceptPastedImageFiles = { [weak self] in
            guard let self else { return false }
            return self.isComposerPresented && self.authSession.userEmail == self.draftAccountEmail
                && !self.draftRestoreFailed && !self.conversation.isDeleted
        }
        // The save the last composer owed the store is this one's to make
        // now: that composer's own request is stale from `present` on.
        if tookOverOwedDraft { scheduleReplyDraftSave() }
    }

    // MARK: - Message Actions

    /// Marks all unread messages in the conversation as read
    /// Uses batch operation to prevent race condition with new messages arriving during marking
    func markConversationAsRead(messageObjectIDs: [NSManagedObjectID]) {
        let messageActions = self.messageActions
        let conversationID = conversation.objectID
        taskManager.runDetached("markConversationAsRead-\(UUID().uuidString)") {
            // Use batch operation for atomic update - prevents race condition
            await messageActions.markMessagesAsReadBatch(messageIDs: messageObjectIDs, conversationID: conversationID)
        }
    }

    /// Snapshots the conversation's unread INBOX messages off the main
    /// thread and marks exactly those read: a message that arrives after
    /// the snapshot is not in it and stays unread.
    ///
    /// The snapshot's fetch is started here, in the turn the chat opens, and
    /// only its result is awaited in the task. Awaited whole through
    /// `MessageActions` inside the task it waited for the main actor, which
    /// is busy laying the transcript out just then, and a message saved in
    /// that time was marked read too.
    ///
    /// Called when the chat first appears (`ChatMessagesCoordinator.handleAppear`) and
    /// when a reply sent from it has been stored (`sendReply`), which says why.
    func markConversationAsReadIfNeeded() {
        let messageActions = self.messageActions
        let conversationID = conversation.objectID
        let snapshot = messageActions.startUnreadInboxSnapshot(conversationID: conversationID)
        taskManager.runDetached("markConversationAsRead-\(UUID().uuidString)") {
            let unreadMessageIDs = await snapshot.value
            guard !unreadMessageIDs.isEmpty else { return }
            await messageActions.markMessagesAsReadBatch(
                messageIDs: unreadMessageIDs,
                conversationID: conversationID
            )
        }
    }

    /// Marks those of `messageObjectIDs` that are unread INBOX messages read, and returns them:
    /// the arrivals the open chat announces (`ChatMessagesCoordinator.handleLatestWindowLayout`,
    /// and `handleChatActiveAndUncoveredChange` for those held while nobody could be looking).
    @discardableResult
    func markUnreadInboxMessagesAsReadIfNeeded(messageObjectIDs: [NSManagedObjectID]) -> [NSManagedObjectID] {
        let unreadMessageIDs = messageActions.snapshotUnreadInboxMessageObjectIDs(
            messageObjectIDs: messageObjectIDs
        )
        guard !unreadMessageIDs.isEmpty else { return [] }
        markConversationAsRead(messageObjectIDs: unreadMessageIDs)
        return unreadMessageIDs
    }

    func latestVisibleMessage() -> Message? {
        let request = NSFetchRequest<Message>(entityName: "Message")
        request.sortDescriptors = [
            NSSortDescriptor(key: "internalDate", ascending: false),
            NSSortDescriptor(key: "id", ascending: false)
        ]
        request.predicate = MessagePredicates.visibleInChat(conversation: conversation)
        request.fetchLimit = 1
        request.fetchBatchSize = 1
        request.includesPendingChanges = true
        return try? viewContext.fetch(request).first
    }

    func toggleMessageRead(_ message: Message) {
        let messageID = message.objectID
        taskManager.run("toggleRead-\(messageID)") { [weak self] in
            guard let self = self else { return }
            if message.isUnread {
                await messageActions.markAsRead(message: message)
            } else {
                await messageActions.markAsUnread(message: message)
            }
        }
    }

    func archiveMessage(_ message: Message) {
        let messageID = message.objectID
        taskManager.run("archiveMessage-\(messageID)") { [weak self] in
            guard let self = self else { return }
            await messageActions.archive(message: message)
        }
    }

    func archiveConversation() {
        taskManager.run("archiveConversation") { [weak self] in
            guard let self = self else { return }
            await messageActions.archiveConversation(conversation: conversation)
        }
    }

    func starMessage(_ message: Message) {
        let messageID = message.objectID
        taskManager.run("starMessage-\(messageID)") { [weak self] in
            guard let self = self else { return }
            await messageActions.star(message: message)
        }
    }

    // MARK: - Conversation Settings

    func reportSpam() {
        taskManager.run("reportSpam") { [weak self] in
            guard let self = self else { return }
            await messageActions.reportSpamConversation(conversation: conversation)
        }
    }

    // MARK: - Conversation Exit Actions

    /// The overflow menu's Archive and Report Spam: runs `action` and calls
    /// `dismiss` now, or, while a reply send holds the composer, once that
    /// send releases it, re-validated then (`ChatConversationExitActionPolicy`).
    ///
    /// The send task retains this view model until it settles, so a deferred
    /// tap is never lost with the screen; `dismiss` runs only if that screen
    /// is still the one on screen.
    func performConversationExitAction(
        _ action: ChatConversationExitActionPolicy.Action,
        dismiss: @escaping @MainActor () -> Void
    ) {
        switch ChatConversationExitActionPolicy.tapDecision(isSending: composerState.isSending) {
        case .performNow:
            perform(action)
            dismiss()
        case .deferUntilSendReleases:
            deferredConversationExitAction = (action, dismiss)
        }
    }

    private func perform(_ action: ChatConversationExitActionPolicy.Action) {
        switch action {
        case .archive:
            archiveConversation()
        case .reportSpam:
            reportSpam()
        }
    }

    /// Called in the turn the send releases `isSending`, before a newer send
    /// can take the composer again.
    private func settleDeferredConversationExitAction(
        after release: ChatConversationExitActionPolicy.SendRelease
    ) {
        guard let deferred = deferredConversationExitAction else { return }
        deferredConversationExitAction = nil
        let decision = ChatConversationExitActionPolicy.releaseDecision(
            release: release,
            accountIsUnchanged: authSession.userEmail == draftAccountEmail,
            // `isDeleted` first: a deleted row's attributes must not be read.
            conversationIsAvailable: conversation.managedObjectContext === viewContext &&
                !conversation.isDeleted &&
                !isConversationDrained,
            presentation: conversationExitPresentation
        )
        switch decision {
        case .performAndDismiss:
            perform(deferred.action)
            deferred.dismiss()
        case .performWithoutDismissing:
            perform(deferred.action)
        case .drop(let reason):
            Log.info(
                "Dropped deferred \(deferred.action.rawValue) after reply send released: \(reason.rawValue)",
                category: .ui
            )
        }
    }

    private var conversationExitPresentation: ChatConversationExitActionPolicy.Presentation {
        if isComposerPresented { return .onScreen }
        return composerDirectory.presentedComposer(for: conversationObjectID) == nil ? .left : .reopened
    }

#if DEBUG
    /// Lets tests join the Archive / Report Spam work a settled or immediate
    /// conversation exit action started; returns at once when none started.
    func waitForConversationExitActions() async {
        await taskManager.waitForCompletion(of: "archiveConversation")
        await taskManager.waitForCompletion(of: "reportSpam")
    }
#endif

    // MARK: - Reply Actions

    private var manuallySelectedReplyTargetID: NSManagedObjectID?
    /// The target as an automatic pass (load, sync arrival, the release-time
    /// re-evaluation) last moved it. A target still equal to it was not
    /// changed by the user, which `restoreUnsentReply` needs to tell apart.
    private var lastAutomaticReplyTarget: ChatReplySendSnapshot.Target?

    func setReplyingTo(_ message: Message) {
        guard !composerState.isSending,
              isValidReplyTarget(message) else { return }
        manuallySelectedReplyTargetID = message.objectID
        composerState.recoveredReplyEnvelope = nil
        composerState.unavailableReplyTargetURI = nil
        replyingTo = message
    }

    func setReplyingTo(messageObjectID: NSManagedObjectID) {
        guard let message = resolveMessage(with: messageObjectID) else { return }
        setReplyingTo(message)
    }

    /// Whether the chat has loaded (`initializeReplyingTo`). Until then a
    /// finished sync or cleanup reads nothing for it: the chat may never be
    /// shown.
    private var hasInitializedReplyTarget = false

    /// How long the posts that have the announcement asked again
    /// (`.syncCompleted`, `.conversationCleanupFinished`) must have stopped
    /// before it is. Long enough to make one refresh of the pair a sync
    /// posts, far too short to see.
    static let replyAddressingRefreshQuietInterval: DispatchQueue.SchedulerTimeType.Stride = .milliseconds(100)

    /// Sets the initial replyingTo message when the conversation loads
    func initializeReplyingTo(lastMessage: Message?) {
        hasInitializedReplyTarget = true
        recordingAutomaticReplyTargetChange {
            initializeAutomaticReplyTarget(lastMessage: lastMessage)
        }
        // Also where the pass moved nothing: a restored draft's target was
        // set before anything listened for it.
        refreshAnnouncedReplyRecipients(replyAnchor: composerState.replyAnchor)
    }

    private func initializeAutomaticReplyTarget(lastMessage: Message?) {
        guard !composerState.isSending,
              !composerState.hasDraftContent,
              composerState.replyAnchor == nil,
              composerState.recoveredReplyEnvelope == nil,
              composerState.unavailableReplyTargetURI == nil,
              let lastMessage else { return }
        if let target = automaticReplyTarget(preferring: lastMessage) {
            replyingTo = target
            return
        }
        // The newest row can be one of the user's own sends that is not a
        // target (sending, not sent, delivery unknown, or awaiting its echo).
        // Leaving the target nil read as "the user cleared it", so it stayed
        // nil for the session and the next reply lost its quote.
        replyingTo = newestValidReplyTarget()
    }

    /// `lastMessage` when it is a valid automatic target, except that the
    /// user's own message yields to the other side's newest valid one.
    ///
    /// An own target quoted the user's previous reply back at the other
    /// person and set In-Reply-To to it. Own messages remain targets only in
    /// a conversation without a valid inbound target: a note-to-self, or a
    /// chat the user started that has no reply yet.
    private func automaticReplyTarget(preferring lastMessage: Message) -> Message? {
        guard isValidReplyTarget(lastMessage) else { return nil }
        guard lastMessage.isFromMe else { return lastMessage }
        return newestValidInboundReplyTarget() ?? lastMessage
    }

    /// Newest visible message that is a valid automatic reply target,
    /// preferring the other side's messages over the user's own (see
    /// `automaticReplyTarget(preferring:)`).
    private func newestValidReplyTarget() -> Message? {
        newestValidInboundReplyTarget() ?? newestValidVisibleReplyTarget()
    }

    /// Newest visible message that is a valid reply target, looking past the
    /// few newest rows that can be the user's own unfinished sends.
    private func newestValidVisibleReplyTarget() -> Message? {
        let request = NSFetchRequest<Message>(entityName: "Message")
        request.sortDescriptors = [
            NSSortDescriptor(key: "internalDate", ascending: false),
            NSSortDescriptor(key: "id", ascending: false)
        ]
        request.predicate = MessagePredicates.visibleInChat(conversation: conversation)
        request.fetchLimit = 20
        request.includesPendingChanges = true
        let candidates = (try? viewContext.fetch(request)) ?? []
        return candidates.first { isValidReplyTarget($0) }
    }

    /// Newest visible message from someone other than the user that is a
    /// valid reply target. `nil` means the conversation has no inbound target,
    /// which is what lets the user's own messages become automatic targets.
    private func newestValidInboundReplyTarget() -> Message? {
        let request = NSFetchRequest<Message>(entityName: "Message")
        request.sortDescriptors = [
            NSSortDescriptor(key: "internalDate", ascending: false),
            NSSortDescriptor(key: "id", ascending: false)
        ]
        request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            MessagePredicates.visibleInChat(conversation: conversation),
            NSPredicate(format: "isFromMe == NO")
        ])
        request.fetchLimit = 20
        request.includesPendingChanges = true
        let candidates = (try? viewContext.fetch(request)) ?? []
        return candidates.first { isValidReplyTarget($0) }
    }

    func discardUnsentReplyAttachments() {
        composerState.requestUnsentAttachmentDiscard()
    }

    /// Keeps the reply target anchored to this conversation as rows change.
    ///
    /// A legacy message can move to a List-Id conversation while this chat is
    /// open. For an idle automatic target, use the replacement even when it has
    /// the same subject. Active drafts retain their target for validation. List chats also
    /// advance across Gmail threads whose subjects happen to match.
    ///
    /// An idle automatic target never advances onto the user's own message
    /// while the other side has a valid target, and an own target (chosen only
    /// because no inbound target existed) yields to the first inbound one.
    func updateReplyingToIfNewSubject(lastMessage: Message?) {
        guard !composerState.isSending else { return }
        recordingAutomaticReplyTargetChange {
            reconcileAutomaticReplyTarget(lastMessage: lastMessage)
        }
        // With no anchor a reply answers the conversation's newest message,
        // which the mail that just arrived may have replaced without any
        // change of target. An anchored reply's destination does not move
        // with new mail, so the common case reads nothing here. What does
        // move it (contact links, the rows, aliases) is refreshed when a
        // sync completes or a cleanup run ends.
        if composerState.replyAnchor == nil {
            refreshAnnouncedReplyRecipients(replyAnchor: nil)
        }
    }

    // MARK: - Announced reply recipients

    /// Moves with every `refreshAnnouncedReplyRecipients`. An answer that
    /// took a suspension to get is dropped if a later refresh began meanwhile.
    private var announcedReplyRecipientsGeneration: UInt64 = 0

    /// Has the composer name the reply's recipients where a send would
    /// address it to other people than this chat's own, and stop naming them
    /// where it would not.
    ///
    /// A chat merged while a contact card linked two addresses keeps both
    /// people's mail after the card stops linking them, and a reply to the
    /// other person's message goes to that person
    /// (`ReplyLinkedAddressPolicy.rowsCanAnswer`). The chat's title still
    /// names the first, and before this nothing on screen said who would get
    /// the reply.
    ///
    /// So does a reply to a message whose Reply-To header names an address
    /// the chat's rows do not hold.
    ///
    /// The answer is the send's own (`OutboundReplyContextBuilder.replyAddressing`),
    /// never a second reading of the rule. Nearly every chat is settled in
    /// this turn by `replyMayOverruleConversationRows`, which loads no
    /// aliases; only a chat it cannot settle waits for them.
    ///
    /// - Parameter replyAnchor: The message the reply answers, as it is or is
    ///   about to be; nil for the conversation's newest.
    private func refreshAnnouncedReplyRecipients(replyAnchor: Message?) {
        announcedReplyRecipientsGeneration &+= 1
        let generation = announcedReplyRecipientsGeneration
        guard outboundReplyContextBuilder.replyMayOverruleConversationRows(
            in: conversation,
            replyingTo: replyAnchor
        ) else {
            setAnnouncedReplyRecipients(nil)
            return
        }
        let context = outboundReplyContextBuilder.build(
            conversationObjectID: conversationObjectID,
            replyingToMessageObjectID: replyAnchor?.objectID,
            optimisticConversation: replyOptimisticConversation,
            includesQuotedMessage: false
        )
        Task { @MainActor [weak self] in
            guard let builder = self?.outboundReplyContextBuilder else { return }
            let addressing = await builder.replyAddressing(context)
            guard let self, generation == self.announcedReplyRecipientsGeneration else { return }
            self.setAnnouncedReplyRecipients(addressing?.recipientsToAnnounce)
        }
    }

    /// Published only when it changes: every change of the composer's state
    /// schedules a draft save.
    private func setAnnouncedReplyRecipients(_ recipients: [String]?) {
        if composerState.announcedReplyRecipients != recipients {
            composerState.announcedReplyRecipients = recipients
        }
    }

    /// Runs an automatic target pass and remembers where it left the target
    /// if it moved it. Only moves are recorded: recording an unchanged target
    /// would bless a user's pick (which automatic passes never move) as
    /// automatic.
    private func recordingAutomaticReplyTargetChange(_ pass: () -> Void) {
        let before = currentReplyTarget()
        pass()
        let after = currentReplyTarget()
        if !after.hasSameIdentity(as: before) {
            lastAutomaticReplyTarget = after
        }
    }

    /// The body of `updateReplyingToIfNewSubject` without its in-flight-send
    /// freeze, so `sendReply` can re-evaluate once its send has returned.
    private func reconcileAutomaticReplyTarget(lastMessage: Message?) {
        // If user cleared replyingTo (tapped X), don't auto-update
        guard let currentReplyingTo = replyingTo else { return }

        // A selected message or an active draft owns its destination. If sync
        // invalidates that target, send validation keeps the draft for recovery.
        guard !composerState.hasDraftContent,
              manuallySelectedReplyTargetID != currentReplyingTo.objectID else { return }

        guard isValidReplyTarget(currentReplyingTo) else {
            composerState.replaceReplyTarget(lastMessage.flatMap { automaticReplyTarget(preferring: $0) })
            return
        }

        // The sync echo of the user's own reply carries "Re: <subject>", so
        // the subject comparison below read it as a new subject and moved the
        // target onto it. The other person's next "Re:" reply then matched
        // that subject and never moved it back: later replies quoted the
        // user's own message and set In-Reply-To to it. Do not fix this by
        // normalizing "Re:" prefixes; that would also freeze the target when
        // the other person replies "Re: X".
        //
        // Compare against the automatic candidate, not the newest row itself.
        // One sync can save a newer inbound message together with an even
        // newer own echo. Refusing on the echo alone never adopted the inbound
        // message, and no later collection change delivers it.
        guard let lastMessage,
              let candidate = automaticReplyTarget(preferring: lastMessage) else { return }

        if candidate.isFromMe {
            // No inbound target exists (a note-to-self, or an unanswered chat
            // the user started): own messages advance like any other. A valid
            // inbound target that the candidate fetch missed still never
            // yields to the user's own message.
            guard currentReplyingTo.isFromMe else { return }
        } else if currentReplyingTo.isFromMe {
            // The own target was only a fallback for a conversation with no
            // inbound target. Follow the other person once they write, even
            // when their reply repeats the own target's "Re:" subject.
            replyingTo = candidate
            return
        }

        // List conversations can combine multiple Gmail threads that happen to
        // share a subject. Follow the newest thread so reply metadata and quoted
        // content do not stay anchored to an older list post.
        let currentSubject = currentReplyingTo.subject?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let newSubject = candidate.subject?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let listThreadChanged =
            conversation.conversationType == .list &&
            !candidate.gmThreadId.isEmpty &&
            currentReplyingTo.gmThreadId != candidate.gmThreadId

        if currentSubject != newSubject || listThreadChanged {
            replyingTo = candidate
        }
    }

    /// Opens the forward's draft. Attachments download only when asked for
    /// (`AttachmentDownloader`), so the message's attachments that have no file yet are
    /// downloaded first and the draft opens once they are done, whatever the outcome: one
    /// that still has no file is left out, or refuses the forward if it is inline, as before
    /// (`ForwardAttachmentDownloadPolicy`). Meanwhile each attachment shows its own progress
    /// in the bubble. Forward on the same message again is the same request and is ignored;
    /// Forward on another message replaces it. The draft opens only if nothing covers the
    /// chat when the downloads end (`hasOpenScreenOverChat`), since it could not be shown
    /// then; otherwise it is dropped. It is not cancelled when the chat disappears: a
    /// full-screen Quick Look does that too, and the draft of a chat that has closed is
    /// never shown.
    func setMessageToForward(_ message: Message) {
        let messageObjectID = message.objectID
        if forwardPreparation != nil {
            guard forwardPreparation?.messageObjectID != messageObjectID else { return }
            cancelForwardPreparation()
        }
        let cachedFiles = message.attachmentsForForwarding(using: nil)
        let missingFileIDs = cachedFiles.filter(ForwardAttachmentDownloadPolicy.needsDownload)
            .map(\.objectID)
        // A body the content eviction pass removed is fetched again first (`Message.bodyEvicted`):
        // the forward quotes the original HTML, and without its file it quoted the plain text.
        let evictedBodyMessageID = message.bodyEvicted && loadOriginalHTML(for: message) == nil
            ? message.id
            : nil
        guard !missingFileIDs.isEmpty || evictedBodyMessageID != nil else {
            openForwardCompose(for: message, attachments: cachedFiles)
            return
        }
        let preparationID = UUID()
        let recover = recoverBodyForForwarding
        let task = Task { [weak self] in
            // Each operation outlives a replaced forward: another view may be
            // waiting for the same download. The downloader bounds concurrency.
            guard !Task.isCancelled else { return }
            let recovery = evictedBodyMessageID.map { messageID in
                Task { await recover(messageID) }
            }
            let downloads = missingFileIDs.map { attachmentID in
                Task { [weak self] () -> GmailAttachmentSource.DownloadResult in
                    guard let self, let attachment = self.liveAttachment(with: attachmentID) else { return .init() }
                    return await self.downloadAttachmentForForwarding(attachment)
                }
            }
            var source = await recovery?.value
            var attemptedTokens = Set<String>()
            for download in downloads {
                let result = await download.value
                if source == nil { source = result.source }
                attemptedTokens.formUnion(result.attemptedTokens)
            }
            guard let self, self.forwardPreparation?.id == preparationID else { return }
            guard let message = self.resolveMessage(with: messageObjectID) else {
                self.forwardPreparation = nil
                return
            }
            var complete = true
            if let source, !source.parts.isEmpty {
                let restore = self.restoreMissingForwardParts
                complete = await Task { await restore(message, source, attemptedTokens) }.value
            }
            guard self.forwardPreparation?.id == preparationID else { return }
            self.forwardPreparation = nil
            guard !Task.isCancelled, !self.hasOpenScreenOverChat,
                  let message = self.resolveMessage(with: messageObjectID) else { return }
            self.viewContext.refresh(message, mergeChanges: true)
            for attachment in message.attachmentsArray where !attachment.isDeleted {
                self.viewContext.refresh(attachment, mergeChanges: true)
            }
            let files = message.attachmentsForForwarding(using: source)
            guard complete, !ForwardAttachmentRecovery.hasMissingDisputedOriginal(in: message, selected: files) else {
                self.sendErrorAlert = ChatSendErrorAlert(title: "Couldn’t Forward Message",
                                                        message: "Some original attachments couldn’t be downloaded. Please try again.")
                return
            }
            self.openForwardCompose(for: message, attachments: files)
        }
        forwardPreparation = ForwardPreparation(
            id: preparationID,
            messageObjectID: messageObjectID,
            task: task
        )
    }

    /// Whether a sheet, screen or alert covers the chat: its own, kept in either of the
    /// places that keep one (`ChatView.activeDestination`, `ChatView.isChatActiveAndUncovered`),
    /// or one presented from elsewhere, such as Quick Look or the reply bar's pickers
    /// (`AppModalPresentation`). A late forward must not replace or try to cover it.
    var hasOpenScreenOverChat: Bool {
        destination != nil ||
            isModalShownOverApp() ||
            sendErrorAlert != nil ||
            contactManager.contactToAdd != nil ||
            contactManager.showingContactPicker ||
            contactManager.showingParticipantsList ||
            contactManager.showingContactAccessPicker ||
            contactManager.contactActionAlert != nil
    }

    private func cancelForwardPreparation() {
        forwardPreparation?.task.cancel()
        forwardPreparation = nil
    }

    private func liveAttachment(with objectID: NSManagedObjectID) -> Attachment? {
        guard let attachment = try? viewContext.existingObject(with: objectID) as? Attachment,
              !attachment.isDeleted,
              attachment.managedObjectContext != nil else {
            return nil
        }
        return attachment
    }

    private func openForwardCompose(for message: Message, attachments: [Attachment]) {
        do {
            let context = try composeForwardModeContextBuilder.build(
                input: makeForwardModeInput(message, attachments: attachments)
            )
            destination = .forwardCompose(context)
        } catch {
            Log.error("Failed to prepare forward compose context", category: .message, error: error)
            sendErrorAlert = ChatSendErrorAlert(
                title: "Couldn’t Forward Message",
                message: error.localizedDescription
            )
        }
    }

    func setMessageToForward(messageObjectID: NSManagedObjectID) {
        guard let message = resolveMessage(with: messageObjectID) else { return }
        setMessageToForward(message)
    }

    func openEmailReader(
        for messageID: NSManagedObjectID,
        source: EmailReaderOpenSource,
        initialMode: EmailReaderMode = .original
    ) {
        guard let message = resolveMessage(with: messageID) else { return }
        destination = .emailReader(
            EmailReaderRoute(
                messageObjectID: message.objectID,
                conversationObjectID: message.conversation?.objectID ?? conversationObjectID,
                source: source,
                initialMode: initialMode
            )
        )
    }

    func dismissDestination() {
        if case .emailReader = destination {
            Log.info("Dismissed full message view", category: .ui)
        }
        destination = nil
    }

    /// Sends the composer's reply the way iMessage does: the field empties in
    /// the tap's main-actor turn and the composer is released for the next
    /// reply as soon as the optimistic message is durable.
    ///
    /// `isSending` spans only tap → `onOptimisticMessagePersisted`
    /// (milliseconds). Until then `snapshot` is the only owner of the content,
    /// so every failure before it restores the snapshot (merged with anything
    /// typed meanwhile) and shows the alert, in whichever composer is on
    /// screen (`returnUnsentReply`). After it the optimistic graph and
    /// its `OutboundSendMutationRecord` own the content: a send-path failure
    /// before the barrier is retained as a "Not sent" bubble with Edit and
    /// resend (`.retainAsNotSent`), with no alert and no restore. The only
    /// later throw is a rollback (cancellation or account teardown), which
    /// deleted the bubble, so the snapshot is restored then too. While
    /// another reply of this chat is unpersisted no rollback is made and the
    /// bubble stays "Not sent" (`storedDraftIsHeld`): the rollback writes the
    /// reply into the stored draft, which that send's transaction removes. So
    /// it does while a draft save of this chat is written off the main actor.
    ///
    /// The returned result still represents transmission admission, which the
    /// transcript coordinator uses for its final anchoring pass.
    func sendReply(
        onOptimisticMessagePersisted: @escaping @MainActor (OutboundMessageResult) -> Void = { _ in }
    ) async -> OutboundMessageResult? {
        guard authSession.userEmail == draftAccountEmail else { return nil }
        guard !draftRestoreFailed else {
            sendErrorAlert = ChatSendErrorAlert(title: "Couldn’t Restore Draft", message: "Reopen this chat to try again, or explicitly discard the saved draft before sending a new reply.")
            return nil
        }
        guard composerState.unavailableReplyTargetURI == nil else {
            sendErrorAlert = ChatSendErrorAlert(message: "The original reply target is no longer available. Select a message to reply to, or clear the unavailable target.")
            return nil
        }
        let trimmedReplyText = replyText.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachments = composerState.attachments
        guard !trimmedReplyText.isEmpty || !attachments.isEmpty else { return nil }
        guard composerState.beginSending() else { return nil }
        // Cleared once the optimistic message is persisted: from then on a
        // newer send may own `isSending`, and this call must not end it.
        var ownsComposer = true
        // How a release by the `defer` below settles a deferred Archive or
        // Report Spam. Every path that reaches it without the persistence
        // callback returned the reply, except a coordinator that skipped the
        // callback and still succeeded.
        var releaseWithoutPersistenceCallback = ChatConversationExitActionPolicy.SendRelease.replyReturned
        defer {
            // Runs after any restore below, so the save persists the restored
            // content rather than the cleared composer.
            if ownsComposer {
                composerState.finishSending()
                settleDeferredConversationExitAction(after: releaseWithoutPersistenceCallback)
            }
            scheduleReplyDraftSave()
        }

        guard !isConversationDrained else {
            Log.warning(
                "Blocked reply send because the anchored conversation drained during rerouting",
                category: .message
            )
            sendErrorAlert = ChatSendErrorAlert(
                message: GmailSendService.SendError.replyConversationUnavailable.localizedDescription
            )
            return nil
        }

        // The stored draft still holds this text (the autosave before the
        // tap) until the optimistic transaction removes it. A chat reopened
        // meanwhile must not load it as a draft (`restoreReplyDraft`).
        // Registered before the request is built, which asks about every
        // other send of the chat by leaving this one out; nothing awaits
        // between here and the field's clear below.
        let unpersistedSend = composerDirectory.beginUnpersistedSend(for: conversationObjectID)
        let request: OutboundMessageRequest
        do {
            if let target = composerState.replyAnchor, target.objectID.isTemporaryID {
                try viewContext.obtainPermanentIDs(for: [target])
            }
            let attachmentContexts = try outboundAttachmentContextBuilder.buildSendAttachments(
                from: attachments
            )
            request = .reply(
                .init(
                    context: outboundReplyContextBuilder.build(
                        conversationObjectID: conversation.objectID,
                        replyingToMessageObjectID: composerState.replyAnchor?.objectID,
                        optimisticConversation: replyOptimisticConversation,
                        includesQuotedMessage: replyingTo != nil,
                        quotePreparation: quotePreparationTask
                    ),
                    body: trimmedReplyText,
                    attachments: attachmentContexts,
                    retryMetadata: composerState.recoveredReplyEnvelope?.metadata(
                        resolver: outboundReplyContextBuilder.replyQuotedHTMLResolver,
                        preparation: quotePreparationTask
                    ),
                    preTransmissionFailureDisposition: .retainAsNotSent,
                    // Also while a draft save of the chat is written off the
                    // main actor: the rollback's write of the stored draft
                    // would land inside that save's
                    // (`ChatReplyComposerDirectory.hasOffMainDraftWrite`).
                    storedDraftIsHeld: { [composerDirectory, conversationObjectID] in
                        composerDirectory.hasUnpersistedSend(for: conversationObjectID, besides: [unpersistedSend])
                            || composerDirectory.hasOffMainDraftWrite(for: conversationObjectID)
                    }
                )
            )
        } catch {
            unpersistedSend.end()
            Log.error("Failed to prepare reply send", category: .message, error: error)
            sendErrorAlert = ChatSendErrorAlert(message: error.localizedDescription)
            return nil
        }

        // The admitted request owns the old resolver and any preparation in
        // flight. Later composer changes must only invalidate its new peer.
        outboundReplyContextBuilder.rotateReplyQuotedHTMLResolver()
        quotePreparationTask = nil
        quotePreparationSource = nil

        // Still the tap's main-actor turn: no await has run, so the field
        // empties in the same frame the send button was tapped. The request
        // above already captured the body, so nothing typed from here on can
        // change what is sent. Keep the reply target so another message in
        // this chat retains its subject and threading headers while the
        // sent-message echo arrives; a recovered envelope serves the same
        // purpose when its original target is no longer available locally.
        //
        // HONEST SCOPE: the field stays focused, and a plain SwiftUI text
        // field cannot commit pending input first. An uncommitted IME
        // composition (marked CJK text) is not in the binding yet: it is left
        // out of the sent body and stays in the field after this clear.
        let snapshot = ChatReplySendSnapshot(
            replyText: replyText,
            attachments: attachments,
            target: currentReplyTarget()
        )
        replyText = ""
        composerState.attachments = []

        let result: OutboundMessageResult?
        do {
            result = try await outboundMessageCoordinator.send(
                request,
                onOptimisticMessagePersisted: { [self] optimisticResult in
                    // Release in the same main-actor turn that publishes the
                    // bubble: the optimistic save already removed the durable
                    // draft, and a gate-queued autosave reading the cleared
                    // composer can only write an empty (or newer) draft.
                    ownsComposer = false
                    unpersistedSend.end()
                    composerState.finishSending()
                    reevaluateReplyTargetAfterSend()
                    saveComposerLeftWhileSending()
                    // A reply answers the chat, so what is unread in it is read now, as it
                    // is when the chat opens. Before 2026-12-01 mail that came in while a
                    // chat was open stayed unread after the user read and answered it, and
                    // the chat's row kept its dot with the user's own reply as its preview
                    // (Kevin, 2026-12-01): nothing marked mail that arrived with nobody
                    // looking, and the mark of mail arriving with someone looking did not
                    // complete in a mounted transcript
                    // (`ChatMessagesCoordinator.handleLatestWindowLayout`). The transcript
                    // marks both now, the first on the return to the chat
                    // (`handleChatActiveAndUncoveredChange`); the reply still marks what
                    // those leave: mail that came while the reader was scrolled away, and a
                    // chat marked unread on purpose. Here and not at the tap:
                    // the optimistic save is done, so the bubble never waits for the mark's
                    // turn of the conversation, which a send does wait for
                    // (docs/contracts/account-boundary.md, the `MessageActions` note), and
                    // a reply handed back before it was stored marks nothing.
                    markConversationAsReadIfNeeded()
                    onOptimisticMessagePersisted(optimisticResult)
                    // Last: the transcript has anchored the new bubble, and
                    // an Archive tapped during the window may now dismiss.
                    settleDeferredConversationExitAction(after: .replyPersisted)
                }
            )
        } catch {
            Log.error("Failed to prepare reply send", category: .message, error: error)
            returnUnsentReply(
                snapshot,
                notice: .notSent(ChatReplyRestorePolicy.unsentReplyAlertMessage(for: error)),
                unpersistedSend: unpersistedSend
            )
            return nil
        }
        guard let result else {
            returnUnsentReply(snapshot, notice: .notSent(nil), unpersistedSend: unpersistedSend)
            return nil
        }
        // A coordinator always reports persistence before success; this only
        // keeps a missed callback from holding back draft restores.
        unpersistedSend.end()
        releaseWithoutPersistenceCallback = .replyPersisted
        return result
    }

    /// The release half of `composerDidDisappear` for a screen that left
    /// while this composer was sending: its save then skipped (`isSending`),
    /// so text typed after the tap was in no draft.
    private func saveComposerLeftWhileSending() {
        guard savesComposerWhenSendReleases else { return }
        savesComposerWhenSendReleases = false
        if isComposerPresented {
            // The same screen came back.
            scheduleReplyDraftSave()
        } else if composerDirectory.ownsDraft(generation: composerPresentationGeneration, for: conversationObjectID) {
            // Off screen `scheduleReplyDraftSave` is a no-op; this is the
            // save the disappearance could not make.
            startReplyDraftSave()
        } else if composerState.hasDraftContent {
            // The chat was opened again since; that composer owns the draft
            // and never saw this text.
            let typed = ChatReplySendSnapshot(
                replyText: replyText,
                attachments: composerState.attachments,
                target: currentReplyTarget()
            )
            replyText = ""
            composerState.attachments = []
            handOffUnsentReply(typed, notice: .none, unpersistedSend: nil)
        }
    }

    /// Re-evaluates the reply target once a send has released the composer.
    ///
    /// A context-menu Reply is one-shot, like an iMessage inline reply. Kept
    /// selected, it silently governed every later reply in the session (a
    /// list reply went to the old post's thread and audience). The send's
    /// request was built at tap, so this cannot change what was sent. It runs
    /// at release, not at admission: from release on the user can pick the
    /// next reply's target, and a later pass would clear that choice. A newer
    /// message that arrived while the send froze the target fires no further
    /// collection change, so re-evaluate once here. A failed send keeps its
    /// selection (`restoreUnsentReply`).
    private func reevaluateReplyTargetAfterSend() {
        recordingAutomaticReplyTargetChange {
            let sentManualSelection = manuallySelectedReplyTargetID != nil
            manuallySelectedReplyTargetID = nil
            if sentManualSelection {
                replaceSentManualReplyTarget()
            } else {
                reconcileAutomaticReplyTarget(lastMessage: newestValidReplyTarget())
            }
        }
    }

    private func currentReplyTarget() -> ChatReplySendSnapshot.Target {
        ChatReplySendSnapshot.Target(
            replyingTo: composerState.replyingTo,
            replyAnchor: composerState.replyAnchor,
            recoveredReplyEnvelope: composerState.recoveredReplyEnvelope,
            manuallySelectedReplyTargetID: manuallySelectedReplyTargetID
        )
    }

    /// Gives a reply that never became a durable send (or was rolled back)
    /// back to whichever composer the user can see.
    ///
    /// Navigation stays available during a send, and the send task keeps
    /// this view model alive after its screen is gone. Restoring into an
    /// off-screen composer hid the alert, and its draft save raced the
    /// reopened chat's composer, which then deleted the restored draft on its
    /// own empty save. See `ChatReplyComposerDirectory`.
    private func returnUnsentReply(
        _ snapshot: ChatReplySendSnapshot,
        notice: UnsentReplyNotice,
        unpersistedSend: ChatReplyComposerDirectory.UnpersistedSend
    ) {
        guard isComposerPresented else {
            handOffUnsentReply(snapshot, notice: notice, unpersistedSend: unpersistedSend)
            return
        }
        // Back on screen: the restore keeps what was typed since the tap, and
        // `sendReply`'s deferred save persists it.
        savesComposerWhenSendReleases = false
        restoreUnsentReply(snapshot)
        unpersistedSend.end()
        if case .notSent(let alertMessage?) = notice {
            sendErrorAlert = ChatSendErrorAlert(message: alertMessage)
        }
    }

    /// How a hand-off is announced to the composer that takes it.
    private enum UnsentReplyNotice {
        /// Text typed here after a send tap that did persist: nothing failed.
        case none
        /// A reply that was not sent, with the failure's message if any.
        case notSent(String?)
    }

    /// This screen is gone: the chat's open composer takes the reply, or,
    /// with none open, the stored draft does (merged, under the cleanup gate
    /// like every draft write, and re-checking for a composer opened since).
    ///
    /// Text typed into this composer after the tap whose save the screen's
    /// disappearance skipped (`savesComposerWhenSendReleases`) goes with it,
    /// after the reply's own text, and leaves this composer: nothing off
    /// screen saves it, and this composer must not write it again. Text the
    /// disappearance did save is already in the stored draft (or the reopened
    /// composer that loaded it) and is not sent along a second time.
    ///
    /// `unpersistedSend` ends only once the content has its new owner, so a
    /// chat opened while the merge waits for the gate does not also load the
    /// stored copy and then receive the reply a second time.
    ///
    /// `isNewerThanStoredDraft` puts the reply after the stored draft's text
    /// instead of before it (`ChatReplyDraftStore.saveKeepingStoredDraft`):
    /// a held draft save, whose stored draft may be an older reply that failed
    /// meanwhile (`saveReplyDraftHeldForUnpersistedSend`).
    private func handOffUnsentReply(
        _ snapshot: ChatReplySendSnapshot,
        notice: UnsentReplyNotice,
        unpersistedSend: ChatReplyComposerDirectory.UnpersistedSend?,
        isNewerThanStoredDraft: Bool = false
    ) {
        var typedSinceSend = ""
        if savesComposerWhenSendReleases {
            savesComposerWhenSendReleases = false
            typedSinceSend = replyText
            replyText = ""
        }
        if let presented = composerDirectory.presentedComposer(for: conversationObjectID),
           presented !== self {
            presented.adoptUnsentReply(
                snapshot,
                typedSinceSend: typedSinceSend,
                notice: notice,
                isNewerThanComposer: isNewerThanStoredDraft
            )
            unpersistedSend?.end()
            return
        }
        unsentRepliesAwaitingDraftMerge.append((snapshot, typedSinceSend, notice, unpersistedSend, isNewerThanStoredDraft))
        startMergingUnsentReplies()
    }

    /// Merges `unsentRepliesAwaitingDraftMerge` under the cleanup gate, as
    /// every draft write is made.
    private func startMergingUnsentReplies() {
        // A draft write the quit waits for, like a save.
        let draftWrite = composerDirectory.draftWriteTracker.beginWrite()
        taskManager.run("mergeUnsentReply-\(UUID().uuidString)") { [self] in
            defer { draftWrite.end() }
            do {
                try await conversationMutationSerializer.performThrowingCleanupSensitiveMutation { [self] in
                    try await mergeUnsentRepliesIntoDraftWithoutCleanupInterleaving()
                }
            } catch {
                Log.error("Failed to keep an unsent reply as a draft", category: .message, error: error)
            }
        }
    }

    private func mergeUnsentRepliesIntoDraftWithoutCleanupInterleaving() throws {
        let replies = unsentRepliesAwaitingDraftMerge
        unsentRepliesAwaitingDraftMerge.removeAll()
        defer { replies.forEach { $0.unpersistedSend?.end() } }
        guard authSession.userEmail == draftAccountEmail else { return }
        // Another reply of this chat has not made its optimistic message
        // durable yet, and its transaction removes the stored draft whole
        // (`ChatReplyDraftStore.remove`): merged into it now, these replies
        // went with it, a second reply that failed in preflight while the
        // first was still preparing. They are held until the last such send
        // ends, and their own registrations end here as before, the held
        // list being their owner. A composer on screen takes them at once,
        // as always: what it holds is not written either (`holdDraftSave`).
        let holdsStoreWrites = composerDirectory.hasUnpersistedSend(
            for: conversationObjectID,
            besides: replies.compactMap { $0.unpersistedSend }
        )
        var held: [UnsentReplyAwaitingDraftMerge] = []
        defer {
            if !held.isEmpty {
                unsentRepliesHeldForUnpersistedSend.append(contentsOf: held)
                composerDirectory.holdUnsentReplies(of: self, for: conversationObjectID)
            }
        }
        for reply in replies {
            if let presented = composerDirectory.presentedComposer(for: conversationObjectID),
               presented !== self {
                // A composer opened while this waited for the gate. A held
                // save's text is newer than the stored draft it may have
                // loaded, so it goes after that, as in the store.
                presented.adoptUnsentReply(
                    reply.snapshot,
                    typedSinceSend: reply.typedSinceSend,
                    notice: reply.notice,
                    isNewerThanComposer: reply.isNewerThanStoredDraft
                )
                continue
            }
            if holdsStoreWrites {
                held.append((reply.snapshot, reply.typedSinceSend, reply.notice, nil, reply.isNewerThanStoredDraft))
                continue
            }
            guard conversation.managedObjectContext === viewContext, !conversation.isDeleted else {
                throw ReplyDraftPersistenceError.conversationUnavailable
            }
            if reply.isNewerThanStoredDraft {
                try draftStore.saveKeepingStoredDraft(
                    reply.snapshot.storedDraft,
                    attachments: reply.snapshot.attachments,
                    conversationID: conversation.id
                )
                continue
            }
            try draftStore.saveMergingUnsentReply(
                reply.snapshot.storedDraft,
                attachments: reply.snapshot.attachments,
                typedAfterUnsent: reply.typedSinceSend,
                conversationID: conversation.id
            )
        }
    }

    /// The merges `mergeUnsentRepliesIntoDraftWithoutCleanupInterleaving`
    /// held, made now: the last other reply of this chat that was not
    /// durable yet has become durable or come back
    /// (`ChatReplyComposerDirectory.endUnpersistedSend`), so no transaction
    /// is left to remove the stored draft under them. Ahead of anything
    /// handed off since, which is newer. The merge asks again for a composer
    /// opened meanwhile, which takes them, and for a send begun meanwhile,
    /// which holds them again.
    func mergeUnsentRepliesHeldForUnpersistedSend() {
        guard !unsentRepliesHeldForUnpersistedSend.isEmpty else { return }
        unsentRepliesAwaitingDraftMerge.insert(contentsOf: unsentRepliesHeldForUnpersistedSend, at: 0)
        unsentRepliesHeldForUnpersistedSend.removeAll()
        startMergingUnsentReplies()
    }

    /// Takes a reply that another view model for this conversation, whose
    /// screen is gone, could not send (or text it received after a send tap).
    ///
    /// `isNewerThanComposer` is a held draft save's hand-off
    /// (`saveReplyDraftHeldForUnpersistedSend`), and its text goes after
    /// what this composer holds, which can be the stored draft it loaded: an
    /// older reply that failed while the hand-off waited for the gate. That
    /// is the order the store's merge keeps
    /// (`ChatReplyDraftStore.saveKeepingStoredDraft`), and the composer
    /// keeps its own destination, as it does for typed text in
    /// `restoreUnsentReply`. Restored as an unsent reply, the held text went
    /// first.
    private func adoptUnsentReply(
        _ snapshot: ChatReplySendSnapshot,
        typedSinceSend: String,
        notice: UnsentReplyNotice,
        isNewerThanComposer: Bool = false
    ) {
        let text = ChatReplyRestorePolicy.restoredText(
            unsentText: snapshot.replyText,
            typedSinceSend: typedSinceSend
        )
        if isNewerThanComposer, composerState.hasDraftContent {
            replyText = ChatReplyRestorePolicy.mergedStoredText(unsentText: replyText, storedText: text)
            composerState.attachments = ChatReplyRestorePolicy.restoredAttachments(
                unsent: composerState.attachments,
                addedSinceSend: snapshot.attachments
            )
        } else {
            restoreUnsentReply(ChatReplySendSnapshot(
                replyText: text,
                attachments: snapshot.attachments,
                target: snapshot.target
            ))
        }
        if case .notSent(let alertMessage) = notice {
            sendErrorAlert = ChatSendErrorAlert(
                title: "Reply Not Sent",
                message: alertMessage ?? ChatReplyRestorePolicy.genericUnsentReplyMessage
            )
        }
        scheduleReplyDraftSave()
    }

    /// Puts a reply that never became a durable send back into the composer.
    ///
    /// Text typed since the tap is kept after the unsent text, and attachments
    /// added since are kept after the unsent ones. The target comes back
    /// unless the user steered the composer since: a target picked or cleared
    /// by hand, or typed text, wins. An automatic move does not count. The
    /// composer releases at persistence, so sync can move an idle target
    /// (a newer list post, a new subject) while the send is in preflight;
    /// counting that as a change restored the text onto the new target, in a
    /// list chat another post's thread and audience.
    private func restoreUnsentReply(_ snapshot: ChatReplySendSnapshot) {
        let typedSinceSend = composerState.hasDraftContent
        let current = currentReplyTarget()
        let targetIsUntouched = current.hasSameIdentity(as: snapshot.target) || (
            !typedSinceSend &&
                lastAutomaticReplyTarget.map { current.hasSameIdentity(as: $0) } == true
        )
        replyText = ChatReplyRestorePolicy.restoredText(
            unsentText: snapshot.replyText,
            typedSinceSend: replyText
        )
        composerState.attachments = ChatReplyRestorePolicy.restoredAttachments(
            unsent: snapshot.attachments,
            addedSinceSend: composerState.attachments
        )
        guard targetIsUntouched, snapshot.target.isRestorable else { return }
        composerState.replaceReplyTarget(snapshot.target.replyAnchor)
        if snapshot.target.replyingTo == nil { replyingTo = nil }
        composerState.recoveredReplyEnvelope = snapshot.target.recoveredReplyEnvelope
        manuallySelectedReplyTargetID = snapshot.target.manuallySelectedReplyTargetID
    }

    /// Hands the composer back to the automatic target after a context-menu
    /// Reply was sent.
    ///
    /// The subject comparison in `reconcileAutomaticReplyTarget` cannot do
    /// this: in a Gmail thread the older message the user picked and the
    /// newest one both read "Re: X", so it refused to move and the selection
    /// stayed as the automatic target for the rest of the session.
    private func replaceSentManualReplyTarget() {
        // A draft typed while the send was in flight owns its destination,
        // as in `reconcileAutomaticReplyTarget`.
        guard !composerState.hasDraftContent,
              let automaticTarget = newestValidReplyTarget() else {
            reconcileAutomaticReplyTarget(lastMessage: newestValidReplyTarget())
            return
        }
        // Dismissing the quote kept the selection as the hidden destination
        // (`replyAnchor`), so later unquoted replies silently took its thread
        // and, in a list chat, its audience. Move the destination as well,
        // and keep the quote dismissed.
        let quoteWasDismissed = replyingTo == nil
        composerState.replaceReplyTarget(automaticTarget)
        if quoteWasDismissed { replyingTo = nil }
    }

    // MARK: - Durable reply drafts and failed-send recovery

    /// Retain the screen state until its lifecycle-triggered save finishes, even
    /// after navigation releases the view. Repeated requests replace older work.
    ///
    /// Off screen this is a no-op: `composerDidDisappear` already scheduled
    /// the save of what the user left, and a later request (the send's
    /// deferred save at admission, a debounced keystroke) would replace it
    /// with a stale composer. An empty one removed the draft a reopened chat
    /// had saved since.
    func scheduleReplyDraftSave() {
        guard isComposerPresented else { return }
        startReplyDraftSave()
    }

    /// Every scheduled draft save starts here, so `replyDraftSaveIsOwed`
    /// covers the whole wait for the cleanup gate, and the quit's
    /// `draftWriteTracker` counts the save until its task returns: saved,
    /// skipped by a guard, failed, or cancelled by the next request.
    private func startReplyDraftSave() {
        replyDraftSaveIsOwed = true
        let draftWrite = composerDirectory.draftWriteTracker.beginWrite()
        taskManager.run("saveReplyDraft") { [self] in
            defer { draftWrite.end() }
            await saveReplyDraft()
        }
    }

    /// The save this composer still owes the store, started now, because the
    /// app is quitting (`ChatReplyComposerDirectory.flushPresentedDraftsForTermination`).
    ///
    /// Owed in three cases. A change has reached the composer since a save
    /// last read it, which the 350 ms debounce would save. A save read it and
    /// threw, writing nothing (`composerChangedSinceDraftRead` is set again
    /// then). Or files are still importing (`isProcessingAttachments`): a
    /// document import can finish a file in place, which the composer does
    /// not publish (`DocumentAttachmentImporter`: a placeholder an earlier
    /// save stored, updated by `DraftAttachmentRowWriter`, or any placeholder
    /// where that writer wrote nothing), so a file it finished after the last
    /// save can be in no change until the whole import ends. A save now
    /// stores it, and leaves out the files still importing, as every save
    /// does.
    ///
    /// Nothing when a save is already waiting to read the composer
    /// (`replyDraftSaveIsOwed`), which then reads all of this too and is
    /// counted already: a request here would only cancel it and queue again
    /// at the back of the gate. A save that has read the composer and is
    /// still being written off the main actor is not waiting to read it: a
    /// change since its read is saved here by a request of its own, which
    /// queues behind it. Nothing for a composer in none of the three
    /// cases either, which a save has read as it is (see the flush for why).
    /// Off screen `scheduleReplyDraftSave` is the no-op it always is.
    func saveReplyDraftChangeForTermination() {
        guard !replyDraftSaveIsOwed,
              composerChangedSinceDraftRead || composerState.isProcessingAttachments || composerState.isPreparingPastedPictures else { return }
        scheduleReplyDraftSave()
    }

    /// Whether this composer is the one on screen for its conversation.
    private var isComposerPresented: Bool {
        composerDirectory.presentedComposer(for: conversationObjectID) === self
    }

    private func discardPreparedQuote() {
        quotePreparationTask?.cancel()
        quotePreparationTask = nil
        quotePreparationSource = nil
        let resolver = outboundReplyContextBuilder.replyQuotedHTMLResolver
        // A delayed discard belongs only to this target generation. A later
        // edit or admitted send must use a different resolver.
        outboundReplyContextBuilder.rotateReplyQuotedHTMLResolver()
        Task { await resolver.discardPrepared() }
    }

    private func prepareQuoteForDraftEdit() {
        guard isComposerPresented else { return }
        let source: ReplyQuotedHTMLSource
        if let envelope = composerState.recoveredReplyEnvelope {
            guard let quote = envelope.quote, quote.originalHTML == nil, let captured = quote.source else { return }
            source = captured
        } else {
            guard let target = composerState.replyingTo else { return }
            source = ReplyQuotedHTMLSource(
                messageId: target.id,
                bodyStorageURI: target.bodyStorageURI,
                bodyText: target.bodyTextValue,
                senderEmail: target.senderEmailValue,
                subject: target.subject
            )
        }
        guard quotePreparationSource.map({ !source.hasSameBytes(as: $0) }) ?? true else { return }
        quotePreparationTask?.cancel()
        quotePreparationSource = source
        let resolver = outboundReplyContextBuilder.replyQuotedHTMLResolver
        quotePreparationTask = Task { await resolver.prepare(source) }
    }

    /// `ChatView.onAppear`. The view model is presented at creation; this
    /// only matters if the same screen comes back after disappearing.
    func composerDidAppear() {
        guard !isComposerPresented else { return }
        composerPresentationGeneration = composerDirectory.present(self, for: conversationObjectID)
    }

    func beginPastedPicturePreparation() {
        composerDirectory.beginPastedPicturePreparation(for: conversationObjectID)
        composerState.isPreparingPastedPictures = true
    }

    func endPastedPicturePreparation() {
        composerState.isPreparingPastedPictures = false
        composerDirectory.endPastedPicturePreparation(for: conversationObjectID)
    }

    /// Imports under the paste's account generation, independently of a picker's lifetime.
    /// A temporary composer keeps placeholders out of draft handover until finalized.
    func importPreparedPastedImages(
        _ files: [PastedImageFile], generation: AttachmentAccountWorkGeneration
    ) async -> Bool {
        defer { PastedImageFile.remove(files) }
        func currentOwner() -> ChatViewModel? {
            let owner = composerDirectory.presentedComposer(for: conversationObjectID)
                ?? composerDirectory.withdrawnDraftOwner(for: conversationObjectID)
            guard let owner, owner.viewContext === viewContext,
                  owner.authSession.userEmail == draftAccountEmail, !owner.draftRestoreFailed,
                  !owner.composerState.isSending, !owner.conversation.isDeleted,
                  !composerDirectory.hasUnpersistedSend(for: conversationObjectID),
                  owner.conversation.managedObjectContext === viewContext else { return nil }
            return owner
        }
        guard generation.isActive, !files.isEmpty, let initialOwner = currentOwner() else { return false }
        let stage = ChatComposerState(attachmentRowWriter: initialOwner.composerState.attachmentRowWriter)
        let existingBytes = DraftAttachmentImport.totalByteCount(initialOwner.composerState.attachments.map(\.byteSize))
        let binding = Binding<[Attachment]>(get: { stage.attachments }, set: { stage.attachments = $0 })
        var failures: [String] = []
        let importer = DocumentAttachmentImporter(
            attachments: binding, viewContext: viewContext,
            onProcessingChanged: { _ in }, onOperationChanged: { _ in },
            onImportFailures: { failures = $0 }, securityScope: .ifOffered,
            rowWriter: stage.attachmentRowWriter, additionalExistingByteCount: existingBytes
        )
        await importer.processDocuments(files.map(\.url), generation: generation)
        let imported = stage.attachments
        guard generation.isActive, failures.isEmpty, imported.count == files.count,
              let owner = currentOwner(),
              DraftAttachmentImport.totalByteCount((owner.composerState.attachments + imported).map(\.byteSize))
                  <= DraftAttachmentImport.maximumTotalBytes else {
            ChatComposerState.discardUnsentAttachments(imported)
            return false
        }
        owner.composerState.attachments.append(contentsOf: imported)
        owner.replyDraftSaveIsOwed = true
        await owner.saveReplyDraft()
        let stored = (try? owner.draftStore.load(conversationID: owner.conversation.id))?.1 ?? []
        guard generation.isActive, imported.allSatisfy({ item in
            stored.contains { $0.objectID == item.objectID }
        }) else {
            let target = currentOwner() ?? owner
            target.composerState.attachments.removeAll { item in imported.contains { $0 === item } }
            if target !== owner {
                owner.composerState.attachments.removeAll { item in imported.contains { $0 === item } }
            }
            ChatComposerState.discardUnsentAttachments(imported)
            return false
        }
        return true
    }

    /// `ChatView.onDisappear`: saves what the user left, then stops treating
    /// this composer as the visible one. It keeps owning the stored draft
    /// until the chat is opened again, so that save still lands. A chat
    /// opened before the save has run takes the draft from this composer
    /// (`handOverOwedReplyDraft`). A reply that fails later is handed off
    /// instead of restored here (`returnUnsentReply`).
    func composerDidDisappear() {
        discardPreparedQuote()
        // The save below skips while this composer is sending.
        if composerState.isSending { savesComposerWhenSendReleases = true }
        scheduleReplyDraftSave()
        composerDirectory.withdraw(generation: composerPresentationGeneration, for: conversationObjectID)
    }

    func saveReplyDraft(onEnqueued: (@Sendable () async -> Void)? = nil) async {
        do {
            try await conversationMutationSerializer.performThrowingCleanupSensitiveMutation(
                onEnqueued: onEnqueued
            ) { [self] in
                try await saveReplyDraftWithoutCleanupInterleaving()
            }
        } catch is CancellationError {
            // A newer request will persist the latest composer state.
        } catch {
            Log.error("Failed to save reply draft", category: .message, error: error)
            sendErrorAlert = ChatSendErrorAlert(title: "Couldn’t Save Draft", message: error.localizedDescription)
        }
    }

    /// The save, inside the cleanup-sensitive gate.
    ///
    /// The lease comes first, before the composer is read (architecture
    /// review 2026-11, concurrency-model#3 (b)). A save written off the main
    /// actor holds it until its write has reached the view context, and
    /// account teardown's quiescence waits for every lease, so the write
    /// lands before anything is cleared. Nothing in teardown waits for the
    /// gate, and the main actor is free while the write runs, so without it
    /// a save read before a sign-out could insert its draft into the store
    /// that replaced the account's. Taken before the read, the account check
    /// below holds for the whole write: the sign-out clears the account only
    /// after quiescence. Never waits: refused during teardown, when the save
    /// is made on the view context in the turn that reads the composer, as
    /// every save was before. Nothing inside the lease waits for the gate, a
    /// conversation's turn or the run boundary.
    ///
    /// No `isActiveRun` check after the suspensions, which the lease's rule
    /// otherwise asks for: a held lease is never taken back (`isActiveRun`
    /// answers true for it until `endRun`, even while quiescence waits for
    /// it), so the check could refuse nothing. What it guards elsewhere is
    /// account work landing after a teardown, and teardown waits for this
    /// lease before it clears the account or replaces the store. The check
    /// that decides whose draft this is, the account's, is made after the
    /// lease was granted, in the turn that reads the composer, and the only
    /// suspension after it is the write the lease covers.
    private func saveReplyDraftWithoutCleanupInterleaving() async throws {
        var lease: SyncRun?
        if let request = await accountWorkCoordinator.makeAccountWorkRequest() {
            lease = await accountWorkCoordinator.acquireAccountWorkLease(kind: .replyDraft, for: request)
        }
        do {
            try await readAndWriteComposerToReplyDraft(lease: lease)
        } catch {
            if let lease { await accountWorkCoordinator.endRun(lease) }
            throw error
        }
        if let lease { await accountWorkCoordinator.endRun(lease) }
    }

    private func readAndWriteComposerToReplyDraft(lease: SyncRun?) async throws {
        // The request reads the composer now. What it does not write (a send
        // holds the composer, the draft is another composer's) is not this
        // request's to hand on either.
        replyDraftSaveIsOwed = false
        composerChangedSinceDraftRead = false
        do {
            try await writeComposerToReplyDraft(holdsAccountWorkLease: lease != nil)
        } catch {
            // Read and not written: the store still lacks what the composer
            // holds. Only a quit asks this flag, and its flush then makes the
            // save again (`saveReplyDraftChangeForTermination`); the debounce
            // waits for the next change, as it always has.
            composerChangedSinceDraftRead = true
            throw error
        }
    }

    /// The write half of `saveReplyDraftWithoutCleanupInterleaving`, run once
    /// the request has read the composer: it returns without writing where the
    /// draft is not this request's to write, and throws where it is and could
    /// not be written.
    ///
    /// Everything up to the route is one main-actor turn with the read, as
    /// before. The write is then made on the view context in that same turn,
    /// or off the main actor (`ReplyDraftSaveRoutePolicy`), in which case the
    /// main actor is free until the save has reached the view context:
    /// - The chat's draft writers outside the gate see the write in the
    ///   directory and leave the stored draft alone
    ///   (`ChatReplyComposerDirectory.hasOffMainDraftWrite`).
    /// - A composer created for the chat meanwhile takes this one's draft
    ///   (`replyDraftSaveIsBeingWritten`, `handOverOwedReplyDraft`), as it
    ///   does while a save is owed: the store may not have it yet.
    /// - The writers inside the gate (a send's graph, which removes the
    ///   draft in its save, a merge of an unsent reply, the next save) wait
    ///   for it, and find its rows in the view context.
    /// - The quit waits for it: its task is the one `startReplyDraftSave`
    ///   counts, and a change typed since the read is still one the quit's
    ///   flush saves (`saveReplyDraftChangeForTermination`).
    private func writeComposerToReplyDraft(holdsAccountWorkLease: Bool) async throws {
        // Read live state only after acquiring cleanup's gate: a queued save
        // must not resurrect content that was sent or explicitly discarded.
        // `sendReply` clears the composer at tap, so a save scheduled by a
        // keystroke just before the tap reads the cleared composer here.
        guard !composerState.isSending, !draftRestoreFailed,
              authSession.userEmail == draftAccountEmail else { return }
        // A composer opened for this chat since (see
        // `ChatReplyComposerDirectory`) owns the draft now. It loaded the
        // stored one, or took this composer's while this request was still
        // waiting (`handOverOwedReplyDraft`); either way this one's content
        // is stale.
        guard composerDirectory.ownsDraft(
            generation: composerPresentationGeneration,
            for: conversationObjectID
        ) else { return }
        // A reply sent from this chat has not made its optimistic message
        // durable yet, so the stored draft is that reply, saved before its
        // tap, and its only durable copy. This composer, opened since, never
        // loaded it (`restoreReplyDraft`): written now, an empty composer
        // removed it and a typed one replaced it. The chat's load alone did
        // that, giving the empty composer its automatic target, which the
        // debounce saved. The save is still owed, and is made when the send
        // ends (`saveReplyDraftHeldForUnpersistedSend`). The composer that is
        // sending never gets here (`isSending`).
        //
        // A trade-off, chosen: until the send ends, what this composer holds
        // is in memory only, so a process killed in that window loses it,
        // where before it lost the reply being sent. The window is narrow:
        // this save queues behind the send's own turn in the cleanup gate, so
        // it is refused only while the send is still preparing (read from the
        // code, not measured).
        guard !composerDirectory.hasUnpersistedSend(for: conversationObjectID) else {
            replyDraftSaveIsOwed = true
            composerChangedSinceDraftRead = true
            composerDirectory.holdDraftSave(of: self, for: conversationObjectID)
            return
        }
        guard conversation.managedObjectContext === viewContext, !conversation.isDeleted else {
            if composerState.hasDraftContent { throw ReplyDraftPersistenceError.conversationUnavailable }
            return
        }
        if !conversation.isInserted {
            // Cleanup may have deleted the row in another context before its
            // merge notification reaches this still-registered UI object.
            let request = Conversation.fetchRequest()
            request.predicate = NSPredicate(format: "SELF == %@", conversation.objectID)
            request.includesPendingChanges = false
            guard try viewContext.count(for: request) > 0 else {
                if composerState.hasDraftContent { throw ReplyDraftPersistenceError.conversationUnavailable }
                return
            }
        }
        let composer = try composerAsStoredDraft()
        let route = ReplyDraftSaveRoutePolicy.route(for: ReplyDraftSaveRouteInputs(
            hasDraftContent: ChatComposerState.hasDraftContent(
                replyText: composer.draft.text,
                hasAttachments: !composer.attachments.isEmpty
            ),
            viewContextHasChanges: viewContext.hasUnsavedObjectChanges,
            holdsAccountWorkLease: holdsAccountWorkLease
        ))
        switch route {
        case .viewContext:
            try draftStore.save(composer.draft, attachments: composer.attachments, conversationID: conversation.id)
        case .offMainWriter:
            // Registered in the read's turn, before the first suspension.
            let write = composerDirectory.beginOffMainDraftWrite(for: conversationObjectID)
            replyDraftSaveIsBeingWritten = true
            defer {
                replyDraftSaveIsBeingWritten = false
                write.end()
            }
            try await draftStore.saveThroughWriter(
                composer.draft,
                attachments: composer.attachments,
                conversationID: conversation.id,
                willSave: offMainReplyDraftWillSave
            )
        }
    }

    /// The composer as its stored draft: what `saveReplyDraft` writes, and
    /// what a composer taking the draft over receives in its place
    /// (`handOverOwedReplyDraft`). One definition, so that hand-over gives
    /// the new composer what the save and a load would have.
    private func composerAsStoredDraft() throws -> (draft: StoredChatReplyDraft, attachments: [Attachment]) {
        if let target = composerState.replyAnchor, target.objectID.isTemporaryID {
            try viewContext.obtainPermanentIDs(for: [target])
        }
        return (
            StoredChatReplyDraft(text: replyText, targetURI: composerState.unavailableReplyTargetURI ?? composerState.replyAnchor?.objectID.uriRepresentation(),
                                 recoveredEnvelope: composerState.recoveredReplyEnvelope,
                                 includesQuotedMessage: replyingTo != nil),
            finalizedComposerAttachments
        )
    }

    /// The composer's attachments a draft may hold. Importers own unfinished
    /// placeholders and may remove them after this screen disappears.
    /// Persist only finalized files so that a later cancellation cannot leave
    /// a durable, unsendable attachment. A file whose row the composer's
    /// writer is storing counts as unfinished until it has decided where the
    /// row goes (`DraftAttachmentRowWriter.isFinalizing`): its values can
    /// reach this composer through the automatic merge before an import
    /// cancelled meanwhile removes its files.
    private var finalizedComposerAttachments: [Attachment] {
        composerState.attachments.filter { attachment in
            guard !composerState.attachmentRowWriter.isFinalizing(attachment) else { return false }
            guard let localURL = attachment.localURL else { return false }
            return !localURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// The save `writeComposerToReplyDraft` held, made now: the last reply of
    /// this chat that was not durable yet has become durable or come back
    /// (`ChatReplyComposerDirectory.endUnpersistedSend`). The stored draft
    /// is then empty (the send's transaction removed it), still the reply
    /// that failed (it was handed to the open composer), or that reply
    /// merged in with no composer on screen.
    ///
    /// - Superseded: a composer presented since owns the draft, and took
    ///   this one's over if it was owed (`handOverOwedReplyDraft`).
    /// - On screen: an ordinary save. A reply that failed was handed to this
    ///   composer (`adoptUnsentReply`), so what it holds is all of it.
    /// - Off screen: merged into the stored draft after what it holds
    ///   (`handOffUnsentReply`, `isNewerThanStoredDraft`). The stored draft
    ///   can hold a failed reply this composer never saw, which a save would
    ///   replace. An empty composer has nothing to add. A composer opened
    ///   while the hand-off waits for the gate takes the text instead, after
    ///   what it loaded (`adoptUnsentReply`, `isNewerThanComposer`).
    func saveReplyDraftHeldForUnpersistedSend() {
        guard composerDirectory.ownsDraft(
            generation: composerPresentationGeneration,
            for: conversationObjectID
        ) else { return }
        if isComposerPresented {
            scheduleReplyDraftSave()
            return
        }
        replyDraftSaveIsOwed = false
        let attachments = finalizedComposerAttachments
        guard ChatComposerState.hasDraftContent(
            replyText: replyText,
            hasAttachments: !attachments.isEmpty
        ) else { return }
        let typed = ChatReplySendSnapshot(
            replyText: replyText,
            attachments: attachments,
            target: currentReplyTarget()
        )
        // The draft has left, as in `handOverOwedReplyDraft`: this composer
        // must not write it again or hand it on a second time.
        replyText = ""
        composerState.attachments.removeAll { attachment in
            attachments.contains { $0 === attachment }
        }
        handOffUnsentReply(typed, notice: .none, unpersistedSend: nil, isNewerThanStoredDraft: true)
    }

    /// Gives the draft this composer still owes the store to the composer
    /// being created for the chat, and stops holding it. Nil when nothing is
    /// owed, and the new composer then loads the stored draft as before.
    ///
    /// This composer left the screen and its save is still waiting for the
    /// cleanup gate. Once the new composer is presented that save is stale
    /// (`saveReplyDraftWithoutCleanupInterleaving`), so without this the new
    /// composer loaded the older stored draft and whatever was typed since
    /// the last autosave was lost. The Mac switches chats on an arrow key,
    /// so A, B, A arrives well inside that wait.
    ///
    /// The draft is taken in place of the stored one, never merged with it:
    /// that is what this composer's save followed by a load would have left.
    /// A composer that owes nothing gives nothing, because the store can
    /// then hold more than it does (an unsent reply merged in while it was
    /// off screen).
    ///
    /// Left alone on purpose:
    /// - A composer that is sending. What was typed after its tap is handed
    ///   on when the send releases it (`saveComposerLeftWhileSending`,
    ///   `handOffUnsentReply`), and the send path is unchanged.
    /// - A composer whose stored draft could not be read. It never writes.
    /// - Attachments still importing. Their importer finds them through
    ///   this composer and may yet remove them; only finalized files go, as
    ///   in a save. HONEST SCOPE: an import that finishes after its chat was
    ///   left stays here and reaches no draft. That was so before this too.
    private func handOverOwedReplyDraft() -> (draft: StoredChatReplyDraft, attachments: [Attachment])? {
        // Owed too while a save that read it is written off the main actor:
        // until that save has reached the view context, a load reads the
        // older stored draft (`replyDraftSaveIsBeingWritten`). The save still
        // lands what it read, which is in what is handed over here.
        guard replyDraftSaveIsOwed || replyDraftSaveIsBeingWritten,
              !composerState.isSending, !draftRestoreFailed,
              authSession.userEmail == draftAccountEmail else { return nil }
        let composer: (draft: StoredChatReplyDraft, attachments: [Attachment])
        do {
            composer = try composerAsStoredDraft()
        } catch {
            Log.error("Failed to hand a reply draft to the reopened chat", category: .message, error: error)
            return nil
        }
        // As the store would hold them: no row a discard deleted, none a
        // message has adopted.
        let attachments = ChatReplyRestorePolicy.restoredAttachments(
            unsent: composer.attachments,
            addedSinceSend: []
        )
        // The draft has left: this composer must not write it again, hand it
        // on a second time, or discard files the new composer now shows.
        replyDraftSaveIsOwed = false
        replyText = ""
        composerState.attachments.removeAll { attachment in
            attachments.contains { $0 === attachment }
        }
        return (composer.draft, attachments)
    }

    private enum ReplyDraftPersistenceError: LocalizedError {
        case conversationUnavailable

        var errorDescription: String? {
            "This conversation is no longer available. Your draft and attachments are still here."
        }
    }

    /// Gives a new composer the conversation's draft. Returns whether it came
    /// from the chat's last composer instead of the store, in which case the
    /// store does not hold it yet.
    private func restoreReplyDraft() -> Bool {
        // First, and whatever the store holds: the composer that just left
        // this chat may not have saved yet (`handOverOwedReplyDraft`). This
        // sits above the unpersisted-send check below because that check is
        // about the stored copy. A composer's own content is never the reply
        // being sent, which left it at the tap.
        if let lastComposer = composerDirectory.withdrawnDraftOwner(for: conversationObjectID),
           lastComposer.viewContext === viewContext,
           let owed = lastComposer.handOverOwedReplyDraft() {
            // An emptied composer owed the store a removal. This one starts
            // as it would with no stored draft, and with no target taken
            // from a draft that no longer exists.
            if ChatComposerState.hasDraftContent(
                replyText: owed.draft.text,
                hasAttachments: !owed.attachments.isEmpty
            ) {
                applyStoredReplyDraft(owed.draft, attachments: owed.attachments)
            }
            return true
        }
        // A reply sent from an earlier screen of this chat has not become
        // durable yet, so the stored draft is that reply (saved before its
        // tap). Loaded here, it reappeared ready to be sent again, and a
        // failure that handed the reply over doubled it. The send's
        // transaction removes the stored copy; a failure hands it to this
        // composer, or merges it back into the store.
        guard !composerDirectory.hasUnpersistedSend(for: conversationObjectID) else { return false }
        do {
            guard let (snapshot, attachments) = try draftStore.load(conversationID: conversation.id) else { return false }
            applyStoredReplyDraft(snapshot, attachments: attachments)
        } catch {
            draftRestoreFailed = true
            Log.error("Failed to restore reply draft", category: .message, error: error)
            sendErrorAlert = ChatSendErrorAlert(title: "Couldn’t Restore Draft", message: error.localizedDescription)
        }
        return false
    }

    /// Puts a stored draft, or one taken over in its stored form, into this
    /// new composer.
    private func applyStoredReplyDraft(_ snapshot: StoredChatReplyDraft, attachments: [Attachment]) {
        replyText = snapshot.text
        composerState.attachments = attachments
        composerState.recoveredReplyEnvelope = snapshot.recoveredEnvelope
        if let uri = snapshot.targetURI,
           let objectID = viewContext.persistentStoreCoordinator?.managedObjectID(forURIRepresentation: uri) {
            // A target that still exists but moved to another chat (List-Id
            // repair, a merge) looked restored, yet every send failed with
            // "reopen", and reopening restored it again. Route it to the
            // unavailable state, which shows "Clear target" and blocks send.
            composerState.replaceReplyTarget(
                resolveMessage(with: objectID).flatMap { isValidReplyTarget($0) ? $0 : nil }
            )
            if composerState.replyAnchor == nil { composerState.unavailableReplyTargetURI = uri }
            if snapshot.includesQuotedMessage == false { replyingTo = nil }
        } else if let uri = snapshot.targetURI {
            composerState.unavailableReplyTargetURI = uri
        }
    }

#if DEBUG
    /// Lets tests join the scheduled draft save (`scheduleReplyDraftSave`,
    /// `composerDidDisappear`) instead of racing it.
    func waitForScheduledReplyDraftSave() async {
        await taskManager.waitForCompletion(of: "saveReplyDraft")
    }
#endif

    func discardReplyDraft() {
        guard !composerState.isSending, !composerState.isProcessingAttachments, !composerState.isPreparingPastedPictures else { return }
        // A reply sent from this chat has not made its optimistic message
        // durable yet, so the stored draft is that reply, saved before its
        // tap, and its only durable copy, and the attachments no message
        // owns yet are its attachments. This composer, opened since, never
        // loaded it (`restoreReplyDraft`), so what it shows is all it
        // discards. Discarded from the store, the reply lost its copy and
        // its files, which the send had still to adopt. The send's
        // transaction removes the stored copy; a failure hands the reply to
        // the open composer or merges it back into the store. A restore
        // that failed stays failed: nothing was discarded from the store.
        if composerDirectory.hasUnpersistedSend(for: conversationObjectID) {
            // What the composer shows, below.
        } else if composerDirectory.hasOffMainDraftWrite(for: conversationObjectID) {
            // A draft save of this chat is being written off the main actor
            // (`ChatReplyComposerDirectory.hasOffMainDraftWrite`). Deleted
            // now, the draft and its files went while that save still wrote
            // them, and the save then stored the discarded text again. Nor
            // may the composer's files go now: the write lands a draft that
            // names them, and a process killed before anything removed it
            // brought the discarded draft back with its files gone. The
            // discard is made whole when the write ends, in the turn its
            // save reached the view context, before anything else can write
            // the draft (`discardStoredDraftAfterOffMainWrite`); until then
            // the composer only stops showing the files.
            attachmentsDiscardedDuringOffMainWrite.append(contentsOf: composerState.attachments)
            composerState.attachments = []
            composerDirectory.discardAfterOffMainDraftWrite(by: self, for: conversationObjectID)
        } else {
            do {
                try draftStore.discard(conversationID: conversation.id)
            } catch {
                sendErrorAlert = ChatSendErrorAlert(title: "Couldn’t Discard Draft", message: error.localizedDescription)
                return
            }
            draftRestoreFailed = false
        }
        replyText = ""
        composerState.replaceReplyTarget(nil)
        manuallySelectedReplyTargetID = nil
        composerState.recoveredReplyEnvelope = nil
        composerState.unavailableReplyTargetURI = nil
        composerState.discardUnsentAttachments()
        scheduleReplyDraftSave()
    }

    /// The Discard Draft that a draft save written off the main actor held
    /// back (`discardReplyDraft`), made now: that write has ended, and this
    /// runs in the turn it did, before its gate is released and before any
    /// writer outside the gate, which refused while it ran, can write the
    /// draft (`ChatReplyComposerDirectory.endOffMainDraftWrite`). As the
    /// discard always is: the stored draft first, its files after its
    /// deletion was saved, then the composer's files it did not name.
    ///
    /// The stored draft is then the composer's content the write read before
    /// the tap, or, if the write failed, an earlier save's, so it is never a
    /// reply being sent: a reply typed after the tap is in no stored draft
    /// until a save queued behind the write has run.
    func discardStoredDraftAfterOffMainWrite() {
        let attachments = attachmentsDiscardedDuringOffMainWrite
        attachmentsDiscardedDuringOffMainWrite.removeAll()
        do {
            try draftStore.discard(conversationID: conversation.id)
        } catch {
            // The stored draft may still name the files: they stay.
            Log.error("Failed to discard a reply draft after its save", category: .message, error: error)
            sendErrorAlert = ChatSendErrorAlert(title: "Couldn’t Discard Draft", message: error.localizedDescription)
            return
        }
        draftRestoreFailed = false
        ChatComposerState.discardUnsentAttachments(attachments)
    }

    @discardableResult
    func editFailedReply(messageObjectID: NSManagedObjectID) -> Bool {
        guard authSession.userEmail == draftAccountEmail else { return false }
        guard !composerState.isSending, !composerState.isProcessingAttachments, !composerState.isPreparingPastedPictures else { return false }
        guard let message = resolveMessage(with: messageObjectID) else { return false }
        do {
            if let forwardContext = try draftStore.forwardRecoveryContext(message, conversation: conversation) {
                destination = .forwardCompose(forwardContext)
                return true
            }
            guard !composerState.hasDraftContent, !draftRestoreFailed else {
                sendErrorAlert = ChatSendErrorAlert(title: "Draft Already Open", message: "Send or discard your current draft before editing this failed reply.")
                return false
            }
            // A reply sent from this chat has not made its optimistic message
            // durable yet, and the stored draft is its only durable copy. The
            // recovery reuses that one slot (`ChatReplyDraftStore.recover`),
            // so it wrote the failed message's text over the reply being
            // sent, and deleted the failed bubble, leaving the recovered
            // reply in this composer alone once the send's transaction
            // removed the slot. The refusal lasts until the reply being sent
            // shows its bubble or comes back to a composer.
            guard !composerDirectory.hasUnpersistedSend(for: conversationObjectID) else {
                sendErrorAlert = ChatSendErrorAlert(title: "Reply Still Sending", message: "Wait for your last reply to appear in the chat, then choose Edit and resend again.")
                return false
            }
            // A draft save of this chat is being written off the main actor:
            // the recovery writes the same slot, and its row and the save's
            // could both be stored (`ChatReplyComposerDirectory.hasOffMainDraftWrite`).
            guard !composerDirectory.hasOffMainDraftWrite(for: conversationObjectID) else {
                sendErrorAlert = ChatSendErrorAlert(title: "Draft Still Saving", message: "Wait a moment for the draft to save, then choose Edit and resend again.")
                return false
            }
            let (snapshot, attachments) = try draftStore.recover(message, conversation: conversation,
                                                               currentUserEmail: authSession.userEmail ?? "")
            replyText = snapshot.text
            // The saved envelope now owns the destination. Do not retain a
            // previously selected message as a hidden follow-up reply target.
            composerState.replaceReplyTarget(nil)
            manuallySelectedReplyTargetID = nil
            composerState.unavailableReplyTargetURI = nil
            composerState.attachments = attachments
            composerState.recoveredReplyEnvelope = snapshot.recoveredEnvelope
            return true
        } catch {
            sendErrorAlert = ChatSendErrorAlert(title: "Couldn’t Recover Reply", message: error.localizedDescription)
            return false
        }
    }

    func showReplyFailure(messageObjectID: NSManagedObjectID) {
        guard let message = resolveMessage(with: messageObjectID) else { return }
        let request = OutboundSendMutationRecord.fetchRequest()
        request.predicate = NSPredicate(format: "id == %@", message.id)
        request.fetchLimit = 1
        let record = try? viewContext.fetch(request).first
        sendErrorAlert = ChatSendErrorAlert(title: "Reply Not Sent", message: record?.failureReason ?? "This reply was not sent. Choose Edit and resend to try again.")
    }

    func checkReplyDelivery(messageObjectID: NSManagedObjectID) {
        taskManager.run("checkReplyDelivery") { [weak self] in
            guard let self else { return }
            do {
                try await outboundMessageCoordinator.checkDelivery()
                guard let message = resolveMessage(with: messageObjectID),
                      OutboundSendDeliveryState.resolve(for: message) == .deliveryUnknown else { return }
                sendErrorAlert = ChatSendErrorAlert(title: "Delivery Not Confirmed", message: "Check Gmail’s Sent folder before sending again. This reply will not be retried automatically.")
            } catch {
                sendErrorAlert = ChatSendErrorAlert(title: "Couldn’t Check Delivery", message: error.localizedDescription)
            }
        }
    }

    static func isDrainedConversation(
        hidden: Bool,
        archivedAt: Date?,
        lastMessageDate: Date?
    ) -> Bool {
        Conversation.isRetainedDrainedShell(
            hidden: hidden,
            archivedAt: archivedAt,
            lastMessageDate: lastMessageDate
        )
    }

    private var isConversationDrained: Bool {
        conversation.isRetainedDrainedShell
    }

    private func isValidReplyTarget(_ message: Message) -> Bool {
        guard message.managedObjectContext != nil,
              !message.isDeleted,
              message.conversation?.objectID == conversationObjectID,
              OutboundSendDeliveryState.resolve(for: message) == .none,
              // A just-sent row its sync echo has not replaced yet: sync
              // deletes it when the echo lands, so a draft anchored to it
              // would be refused as `replyTargetUnavailable`. Gmail accepting
              // the send makes it resolve `.none`, and since the chat
              // predicate stopped hiding label-less rows it can be the latest
              // visible message and the automatic target.
              OutboundSendDeliveryState.localOptimisticMessageID(for: message) == nil else {
            return false
        }

        if conversation.conversationType == .list {
            guard let conversationListId = conversation.listId,
                  !conversationListId.isEmpty,
                  message.listId == conversationListId else {
                return false
            }
        }

        return true
    }

    // MARK: - Prefetch Operations

    /// Prefetches contacts for the senders of recently visible messages.
    /// Bubble text needs no prefetch: stored `chatPreviewText` covers current
    /// rows, and the legacy derivation memoizes in RenderedMessageCache on load.
    func prefetchSenderContacts(senderEmails: [String]) {
        // Batch prefetch contacts to avoid thundering herd on first load
        let uniqueEmails = Array(Set(senderEmails))
        if !uniqueEmails.isEmpty {
            let contactsResolver = self.contactsResolver
            prefetchTaskManager.runDetached("prefetchContacts") {
                await contactsResolver.prewarm(emails: uniqueEmails)
            }
        }
    }

    /// Warms the access token when the reply field gains focus, so a refresh
    /// of a token near expiry (any reply after about an hour in the
    /// background) happens while the user types instead of between the send
    /// tap and Gmail admission.
    ///
    /// Goes through `getCurrentToken()`, the existing epoch-safe,
    /// single-flighted path; this adds no token producer. Fire-and-forget:
    /// errors are left for the send path to report, and an in-flight warm-up
    /// is never cancelled or duplicated.
    func prewarmReplySendCredentials() {
        guard tokenPrewarmTask == nil,
              authSession.userEmail == draftAccountEmail else { return }
        let tokenManager = self.tokenManager
        tokenPrewarmTask = Task { [weak self] in
            _ = try? await tokenManager.getCurrentToken()
            self?.tokenPrewarmTask = nil
        }
    }

    /// Cancels all prefetch tasks. Call from ChatView.onDisappear.
    func cancelPrefetch() {
        prefetchTaskManager.cancelAll()
    }

    // MARK: - Display Name Resolution

    /// How many participants the chat asks `ParticipantLoader` for. It is part of the rollup
    /// cache's key, so it has to be the number the conversation's row asks for
    /// (`ConversationRowView.maxDisplayedParticipants`): with another number the chat would
    /// load and cache a second copy of what its row already holds, and
    /// `cachedParticipantInfo()` would never find the row's.
    private static let rollupMaxParticipants = 4

    /// The row's names and any photos still held by the resolver, including after the TTL
    /// while the chat loads. Match the current fingerprint so a merged rename misses.
    func cachedParticipantInfo() -> ParticipantLoader.ParticipantInfo? {
        guard Self.shouldLoadResolvedDisplayName(
            conversationType: conversation.conversationType
        ), let myEmail = authSession.userEmail else {
            return nil
        }

        return participantLoader.lastKnownParticipantInfo(
            conversationObjectID: conversationObjectID,
            participantHash: conversation.participantHash,
            currentUserEmail: myEmail,
            maxParticipants: Self.rollupMaxParticipants,
            fallbackDisplayName: conversationDisplayNameHint,
            participantDisplayNameFingerprint: ConversationSnapshot.participantDisplayNameFingerprint(
                of: conversation
            )
        )
    }

    /// Loads the resolved display name for the conversation participants.
    /// Call from ChatView on appear.
    func loadResolvedDisplayName() {
        // List rows and navigation deliberately use the persisted list title.
        // Resolving participants here cannot affect either surface and would
        // repeat header/contact/photo work for every opened newsletter chat.
        guard Self.shouldLoadResolvedDisplayName(
            conversationType: conversation.conversationType
        ) else {
            return
        }

        prefetchTaskManager.run("displayName") { [weak self] in
            guard let self = self,
                  let myEmail = self.authSession.userEmail else { return }
            let info: ParticipantLoader.ParticipantInfo
            if let conversationContext = self.conversationContext {
                info = await self.participantLoader.loadParticipants(
                    from: self.conversationObjectID,
                    in: conversationContext,
                    currentUserEmail: myEmail,
                    maxParticipants: Self.rollupMaxParticipants,
                    participantHash: self.conversation.participantHash,
                    fallbackDisplayName: self.conversationDisplayNameHint
                )
            } else {
                info = await self.participantLoader.loadParticipants(
                    from: self.conversation,
                    currentUserEmail: myEmail,
                    maxParticipants: Self.rollupMaxParticipants
                )
            }

            // A load the next one replaced runs on (`ViewModelTaskManager.run` cancels it and
            // does not wait), and it read the names before whatever started the next one, a
            // rename's notification among them: published after the next load's, the header
            // would show the old name over the new one.
            guard !Task.isCancelled else { return }

            self.resolvedDisplayName = Self.resolvedDisplayName(
                conversationType: self.conversation.conversationType,
                storedDisplayName: self.conversationDisplayNameHint,
                participantDisplayName: info.formattedDisplayName
            )
            self.effectiveParticipantCount = info.totalUniqueParticipants
            self.participantInfo = info
        }
    }

    static func shouldLoadResolvedDisplayName(conversationType: ConversationType) -> Bool {
        conversationType != .list
    }

    static func resolvedDisplayName(
        conversationType: ConversationType,
        storedDisplayName: String?,
        participantDisplayName: String
    ) -> String {
        if conversationType == .list,
           let storedDisplayName = storedDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !storedDisplayName.isEmpty {
            return storedDisplayName
        }

        return participantDisplayName
    }

    private func makeForwardModeInput(_ message: Message, attachments: [Attachment]) throws -> ComposeForwardModeContextBuilder.Input {
        let source = makeForwardSource(message)
        let payload = try AppSignposts.measure("ForwardAttachmentPayload") {
            try makeForwardAttachmentPayload(attachments, originalHTML: source.originalHTML)
        }

        return ComposeForwardModeContextBuilder.Input(
            source: source,
            forwardedInlineAttachmentInfos: payload.inlineAttachmentInfos,
            forwardedRegularAttachments: payload.regularAttachments
        )
    }

    private func makeForwardSource(_ message: Message) -> MessageFormatBuilder.ForwardSource {
        func participants(of kind: ParticipantKind) -> [MessageFormatBuilder.ForwardSource.Participant] {
            // Older cached messages have no original recipient headers until refetched.
            return Array(message.participants ?? [])
                .filter { $0.kind == kind.rawValue }
                .compactMap { participant in
                    guard let person = participant.person else { return nil }
                    return .init(email: person.email, displayName: person.displayName)
                }
                .sorted { $0.email.localizedCaseInsensitiveCompare($1.email) == .orderedAscending }
        }

        let fromParticipant = participants(of: .from).first
        let storedSenderEmail = MessagePreviewText.nonEmpty(message.senderEmailValue)
        let senderEmail = storedSenderEmail ?? fromParticipant?.email
        let senderName = storedSenderEmail == nil
            ? MessagePreviewText.nonEmpty(message.senderNameValue) ?? fromParticipant?.displayName
            : MessagePreviewText.nonEmpty(message.senderNameValue)
        let sender: MessageFormatBuilder.ForwardSource.Participant? = senderEmail != nil || senderName != nil
            ? .init(email: senderEmail ?? "", displayName: senderName)
            : nil

        return MessageFormatBuilder.ForwardSource(
            id: message.id,
            subject: message.subject,
            internalDate: message.internalDate,
            sender: sender,
            bodyText: message.bodyTextValue,
            snippet: message.snippet,
            originalHTML: loadOriginalHTML(for: message),
            to: message.rawToHeader == nil ? participants(of: .to) : [],
            cc: message.rawCcHeader == nil ? participants(of: .cc) : [],
            rawToHeader: message.rawToHeader,
            rawCcHeader: message.rawCcHeader
        )
    }

    private func loadOriginalHTML(for message: Message) -> String? {
        if let html = htmlContentHandler.loadHTML(for: message.id) {
            return html
        }

        guard let bodyStorageURI = message.bodyStorageURI else {
            return nil
        }

        if htmlContentHandler.migrateIfNeeded(from: bodyStorageURI),
           let migratedHTML = htmlContentHandler.loadHTML(for: message.id) {
            return migratedHTML
        }

        guard let resolvedURL = StorageURIResolver.resolve(bodyStorageURI),
              FileManager.default.fileExists(atPath: resolvedURL.path) else {
            return nil
        }

        return htmlContentHandler.loadHTML(from: resolvedURL)
    }

    private func makeForwardAttachmentPayload(_ attachments: [Attachment], originalHTML: String?) throws -> ForwardAttachmentPayload {
        let normalizedIDs = attachments.map { EmailDocument.normalizedContentID($0.contentId) }
        let inlineIDs = ForwardInlineAttachmentPolicy.inlineContentIDs(
            in: originalHTML,
            candidates: Set(normalizedIDs.compactMap { $0 })
        )
        var inlineAttachments: [Attachment] = []
        var regularAttachments: [ForwardAttachmentSnapshot] = []
        for (attachment, contentID) in zip(attachments, normalizedIDs) {
            if let contentID, inlineIDs.contains(contentID) {
                inlineAttachments.append(attachment)
            } else {
                regularAttachments.append(makeForwardAttachmentSnapshot(attachment))
            }
        }

        return ForwardAttachmentPayload(
            inlineAttachmentInfos: try outboundAttachmentContextBuilder.buildInlineAttachmentInfos(
                from: inlineAttachments
            ),
            regularAttachments: regularAttachments
        )
    }

    private func makeForwardAttachmentSnapshot(_ attachment: Attachment) -> ForwardAttachmentSnapshot {
        ForwardAttachmentSnapshot(
            filename: attachment.filenameValue,
            mimeType: attachment.mimeTypeValue,
            byteSize: attachment.byteSize,
            localURL: attachment.readableLocalURLValue,
            previewURL: attachment.readablePreviewURLValue,
            width: attachment.width,
            height: attachment.height,
            pageCount: attachment.pageCount
        )
    }

    private struct ForwardAttachmentPayload {
        let inlineAttachmentInfos: [GmailSendService.AttachmentInfo]
        let regularAttachments: [ForwardAttachmentSnapshot]
    }

    private func resolveMessage(with objectID: NSManagedObjectID) -> Message? {
        if let registered = viewContext.registeredObject(for: objectID) as? Message,
           !registered.isDeleted {
            return registered
        }

        guard let resolved = try? viewContext.existingObject(with: objectID) as? Message,
              !resolved.isDeleted else {
            return nil
        }

        return resolved
    }
}

struct ChatSendErrorAlert: Identifiable {
    let id = UUID()
    let title: String
    let message: String

    init(
        title: String = "Couldn’t Send Reply",
        message: String
    ) {
        self.title = title
        self.message = message
    }
}
