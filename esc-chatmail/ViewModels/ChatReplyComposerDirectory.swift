import CoreData

/// Which chat composer is on screen for each conversation, and which one owns
/// the conversation's single durable `ChatReplyDraft`.
///
/// Navigation is not blocked while a reply sends, and the send task retains
/// its `ChatViewModel` until transmission admission, so a view model can
/// outlive its screen. If that send then fails before the optimistic message
/// became durable (or is rolled back later), the send's snapshot is the only
/// copy of the reply. Restored into the off-screen composer, its alert was
/// never shown, and if the chat had been reopened the off-screen model's draft
/// save raced the open one: the open composer, which never loaded the
/// restored text, deleted the draft on its next (empty) save.
///
/// Ownership is a monotonic presentation generation per conversation. The
/// newest presented composer owns the durable draft. An older view model never
/// writes it from its own composer again (`ChatViewModel.saveReplyDraft`); it
/// hands an unsent reply to the presented composer, or merges it into the
/// stored draft when no composer is on screen.
///
/// Ownership passes with the draft, not only with the right to write it. A
/// composer that left the screen saves what it holds through the cleanup
/// gate, behind whatever holds that queue, and a composer created for the
/// chat before that save ran used to load the older stored draft while the
/// save was dropped as stale: the words typed since the last autosave were
/// lost. On the Mac that takes two arrow keys (chat A, B, A). The new
/// composer now takes the draft from the one that left
/// (`withdrawnDraftOwner`, `ChatViewModel.handOverOwedReplyDraft`).
///
/// It also counts the conversation's reply sends that have not made their
/// optimistic message durable yet (`UnpersistedSend`). Until then the stored
/// draft still holds the text being sent (the autosave that ran before the
/// tap), and only the send's own transaction removes it. A composer opened in
/// that window restored that text, so the sent reply reappeared, ready to be
/// sent twice, or was doubled when a failed send handed it over too.
///
/// Nor may a composer's draft save write the stored draft in that window,
/// because it is the reply's only durable copy. A draft save that finds a
/// send of the conversation unpersisted writes nothing and is held here
/// (`holdDraftSave`), and the last of those sends to end makes it
/// (`endUnpersistedSend`). Until 2026-11-29 a composer opened in the window
/// started empty and saved anyway: the chat's load gives it an automatic
/// reply target (`ChatViewModel.initializeReplyingTo`), the debounce saved
/// that change 350 ms later, and the empty save removed the stored copy, so
/// a process killed before the send persisted lost the reply.
///
/// Nor may the other writers a composer opened in the window can reach.
/// Discard Draft discards only what the composer shows
/// (`ChatViewModel.discardReplyDraft`): `ChatReplyDraftStore.discard` deleted
/// the reply being sent with the attachments no message owns yet, which are
/// its attachments. Edit and resend of a failed message is refused
/// (`ChatViewModel.editFailedReply`): `ChatReplyDraftStore.recover` reuses the
/// one draft slot and wrote the failed message's text over the reply. And an
/// unsent reply handed to the stored draft while another send of the
/// conversation is unpersisted, a second reply that failed in preflight with
/// no composer on screen, is held here with its view model
/// (`holdUnsentReplies`) and merged when the last such send ends: that
/// send's transaction removes the slot whole (`ChatReplyDraftStore.remove`),
/// and merged into it earlier the second reply went with it. Until
/// 2026-11-29 all three wrote the slot in the window. Nor does another reply
/// of the chat, already persisted and rolled back in the window (account
/// teardown, or a cancellation before the barrier with no other cause), go back through
/// the stored draft: no rollback is made and it stays as a "Not sent" bubble
/// (`OutboundMessageRequest.Reply.storedDraftIsHeld`). The rollback's write
/// was the reply's only durable copy, made in the save that deleted its
/// message, and the transaction removed it; until 2026-11-30 that left the
/// reply in a view model's memory at best.
///
/// It also counts the conversation's draft saves that are being written off
/// the main actor (`OffMainDraftWrite`), which those writers treat the same
/// way while one is written (`hasOffMainDraftWrite`).
///
/// And it is what the Mac's quit asks about drafts: it makes the saves the
/// on-screen composers' debounce still owes (`flushPresentedDraftsForTermination`),
/// and its `draftWriteTracker` counts every draft write its composers have
/// scheduled, which the quit waits for as it waits for sends
/// (`MacAppDelegate.applicationShouldTerminate`, `AppTerminationWait`).
@MainActor
final class ChatReplyComposerDirectory {
    static let shared = ChatReplyComposerDirectory()

    /// The gated draft writes of this directory's composers
    /// (`ChatViewModel.startReplyDraftSave`, `ChatViewModel.handOffUnsentReply`).
    /// Per directory, so a test's view models never count toward another's.
    let draftWriteTracker: ReplyDraftWriteTracker

    init() {
        draftWriteTracker = ReplyDraftWriteTracker()
    }

    /// One reply send from the tap until its content has a durable owner
    /// again: the optimistic message, the open composer that took it back, or
    /// the stored draft it was merged into. `end()` is idempotent.
    @MainActor
    final class UnpersistedSend {
        private let directory: ChatReplyComposerDirectory
        fileprivate let conversationObjectID: NSManagedObjectID
        fileprivate private(set) var hasEnded = false

        fileprivate init(directory: ChatReplyComposerDirectory, conversationObjectID: NSManagedObjectID) {
            self.directory = directory
            self.conversationObjectID = conversationObjectID
        }

        func end() {
            guard !hasEnded else { return }
            hasEnded = true
            directory.endUnpersistedSend(for: conversationObjectID)
        }
    }

    /// One draft save written off the main actor, from the turn that read its composer until
    /// its save has reached the view context (`ChatViewModel.writeComposerToReplyDraft`).
    /// `end()` is idempotent.
    @MainActor
    final class OffMainDraftWrite {
        private let directory: ChatReplyComposerDirectory
        private let conversationObjectID: NSManagedObjectID
        private var hasEnded = false

        fileprivate init(directory: ChatReplyComposerDirectory, conversationObjectID: NSManagedObjectID) {
            self.directory = directory
            self.conversationObjectID = conversationObjectID
        }

        func end() {
            guard !hasEnded else { return }
            hasEnded = true
            directory.endOffMainDraftWrite(for: conversationObjectID)
        }
    }

    private typealias Presentation = (generation: UInt64, composer: () -> ChatViewModel?)

    private var nextGeneration: UInt64 = 0
    /// Counts preparation through its draft save or refusal, so quit waits even
    /// before a save exists. One paste is admitted per conversation at a time.
    private var preparingPastedPictures: [NSManagedObjectID: ReplyDraftWriteTracker.Write] = [:]
    /// Keep the latest owner alive until an accepted paste reaches its draft.
    private var pastedPictureOwners: [NSManagedObjectID: ChatViewModel] = [:]
    /// Held weakly, like the presented composers: an owner whose screen is
    /// gone lives only as long as its queued save or its send.
    private var draftOwners: [NSManagedObjectID: Presentation] = [:]
    private var presentedComposers: [NSManagedObjectID: Presentation] = [:]
    private var unpersistedSendCounts: [NSManagedObjectID: Int] = [:]
    /// The composers whose draft save wrote nothing because a send of the
    /// conversation was unpersisted (`holdDraftSave`), until the last such
    /// send ends. Held strongly: the save that was refused returned, and a
    /// composer whose screen is gone may have nothing else keeping it, or
    /// the text typed into it in that window.
    private var composersHoldingDraftSaves: [NSManagedObjectID: [ChatViewModel]] = [:]
    /// The composers holding unsent replies whose merge into the stored
    /// draft found another send of the conversation unpersisted
    /// (`holdUnsentReplies`), until the last such send ends. Held strongly,
    /// for the reason above: the replies are in nothing else.
    private var composersHoldingUnsentReplies: [NSManagedObjectID: [ChatViewModel]] = [:]
    private var offMainDraftWriteCounts: [NSManagedObjectID: Int] = [:]
    /// The composers whose Discard Draft waits for the conversation's draft
    /// save written off the main actor (`discardAfterOffMainDraftWrite`).
    /// Held strongly: the discard is the user's, and a composer whose screen
    /// is gone may have nothing else keeping it.
    private var composersDiscardingAfterOffMainWrite: [NSManagedObjectID: [ChatViewModel]] = [:]

    /// Makes `composer` the on-screen composer and the draft owner for the
    /// conversation, superseding any earlier one. Returns its generation.
    func present(_ composer: ChatViewModel, for conversationObjectID: NSManagedObjectID) -> UInt64 {
        nextGeneration &+= 1
        let presentation: Presentation = (nextGeneration, { [weak composer] in composer })
        draftOwners[conversationObjectID] = presentation
        presentedComposers[conversationObjectID] = presentation
        if preparingPastedPictures[conversationObjectID] != nil {
            pastedPictureOwners[conversationObjectID] = composer
            composer.composerState.isPreparingPastedPictures = true
        }
        return presentation.generation
    }

    func beginPastedPicturePreparation(for conversationObjectID: NSManagedObjectID) {
        guard preparingPastedPictures[conversationObjectID] == nil else { return }
        preparingPastedPictures[conversationObjectID] = draftWriteTracker.beginWrite()
        pastedPictureOwners[conversationObjectID] = draftOwners[conversationObjectID]?.composer()
    }

    func endPastedPicturePreparation(for conversationObjectID: NSManagedObjectID) {
        let preparation = preparingPastedPictures.removeValue(forKey: conversationObjectID)
        draftOwners[conversationObjectID]?.composer()?.composerState.isPreparingPastedPictures = false
        pastedPictureOwners[conversationObjectID] = nil
        preparation?.end()
    }

    /// The composer left the screen. It stays the draft owner until another
    /// composer for the conversation is presented, so its final save lands.
    func withdraw(generation: UInt64, for conversationObjectID: NSManagedObjectID) {
        guard presentedComposers[conversationObjectID]?.generation == generation else { return }
        presentedComposers[conversationObjectID] = nil
    }

    func ownsDraft(generation: UInt64, for conversationObjectID: NSManagedObjectID) -> Bool {
        draftOwners[conversationObjectID]?.generation == generation
    }

    func presentedComposer(for conversationObjectID: NSManagedObjectID) -> ChatViewModel? {
        presentedComposers[conversationObjectID]?.composer()
    }

    /// The conversation's draft owner, if it has left the screen and no
    /// composer has been presented for the conversation since.
    ///
    /// Asked by a composer about to be presented, before `present` makes it
    /// the owner: this one's final save may not have run yet (see the type
    /// comment). Nil while a composer is on screen. That one is being typed
    /// into, and nothing takes its content from under it.
    func withdrawnDraftOwner(for conversationObjectID: NSManagedObjectID) -> ChatViewModel? {
        guard presentedComposers[conversationObjectID] == nil else { return nil }
        return draftOwners[conversationObjectID]?.composer()
    }

    /// The quit is about to ask whether a draft write is outstanding: each
    /// on-screen composer that still owes the store a save starts it now
    /// (`ChatViewModel.saveReplyDraftChangeForTermination`): a change its
    /// 350 ms debounce has not handed to a save yet, a save that read it and
    /// failed, or files still importing.
    ///
    /// Without this, Cmd-Q, or closing the mailbox window (which quits), within
    /// 350 ms of the last keystroke lost what was typed since the last save.
    /// The debounce cannot be left to fire during the quit's wait: a quit
    /// with nothing outstanding does not wait at all, and while one does,
    /// AppKit runs the main run loop in `NSModalPanelRunLoopMode`, where the
    /// debounce's `RunLoop.main` timer probably does not fire (not measured).
    ///
    /// The saves are the composers' own and keep every guard a save has: each
    /// starts in `startReplyDraftSave`, is made only by a composer on screen,
    /// waits for the cleanup-sensitive gate, and reads the composer there,
    /// where it writes nothing while the composer is sending, when another
    /// composer owns the draft, for another account, or while a reply of the
    /// conversation is unpersisted (`holdDraftSave`). A composer that a save
    /// has read as it is, is left alone: the flush makes the saves the
    /// composers owe sooner and no others. A composer whose save is held
    /// owes it still, so it is not asked either; the quit waits for the send,
    /// whose end makes that save.
    ///
    /// A composer off screen is not asked. It started its save when it left
    /// (`ChatViewModel.composerDidDisappear`), and `draftWriteTracker` still
    /// counts that save if it has not run.
    func flushPresentedDraftsForTermination() {
        let composers = presentedComposers.values.compactMap { $0.composer() }
        for composer in composers {
            composer.saveReplyDraftChangeForTermination()
        }
    }

    /// Registers a reply send in its tap turn, before anything awaits.
    func beginUnpersistedSend(for conversationObjectID: NSManagedObjectID) -> UnpersistedSend {
        unpersistedSendCounts[conversationObjectID, default: 0] += 1
        return UnpersistedSend(directory: self, conversationObjectID: conversationObjectID)
    }

    /// Whether the conversation's stored draft may still hold a reply that is
    /// being sent (see the type comment). A composer created meanwhile starts
    /// empty instead of restoring it, no composer's save writes the stored
    /// draft (`ChatViewModel.writeComposerToReplyDraft`), and neither does a
    /// Discard Draft (`ChatViewModel.discardReplyDraft`) or an Edit and resend
    /// (`ChatViewModel.editFailedReply`).
    func hasUnpersistedSend(for conversationObjectID: NSManagedObjectID) -> Bool {
        (unpersistedSendCounts[conversationObjectID] ?? 0) > 0
    }

    /// Whether a reply send of the conversation other than `sends` is
    /// unpersisted: one whose transaction will remove the stored draft
    /// whole, whatever an unsent reply of `sends` merged into it meanwhile
    /// (`ChatViewModel.mergeUnsentRepliesIntoDraftWithoutCleanupInterleaving`)
    /// or a rollback of one of `sends` wrote into it
    /// (`OutboundMessageRequest.Reply.storedDraftIsHeld`).
    func hasUnpersistedSend(
        for conversationObjectID: NSManagedObjectID,
        besides sends: [UnpersistedSend]
    ) -> Bool {
        let counted = sends.filter { send in
            !send.hasEnded && send.conversationObjectID == conversationObjectID
        }.count
        return (unpersistedSendCounts[conversationObjectID] ?? 0) > counted
    }

    /// Registers a draft save of the conversation that is written off the
    /// main actor, in the turn that read its composer, before anything
    /// awaits (architecture review 2026-11, concurrency-model#3 (b)).
    func beginOffMainDraftWrite(for conversationObjectID: NSManagedObjectID) -> OffMainDraftWrite {
        offMainDraftWriteCounts[conversationObjectID, default: 0] += 1
        return OffMainDraftWrite(directory: self, conversationObjectID: conversationObjectID)
    }

    /// Whether a draft save of the conversation is being written off the
    /// main actor and has not reached the view context yet.
    ///
    /// The writers of the stored draft that run on the main actor outside
    /// the cleanup-sensitive gate ask it, because the main actor is free
    /// while that save is written: written in that time, their row and the
    /// save's could both be inserted (the draft has no uniqueness
    /// constraint), or the merge policy could write the view context's older
    /// copy over the save's text. So they treat it as they treat an
    /// unpersisted send: a rollback keeps its reply as "Not sent"
    /// (`OutboundMessageRequest.Reply.storedDraftIsHeld`) and Edit and resend
    /// is refused (`ChatViewModel.editFailedReply`). Discard Draft empties the
    /// composer at once and discards the stored draft and the files when the
    /// write ends (`discardAfterOffMainDraftWrite`).
    /// The writers inside the gate (a send's graph, a merge of an unsent
    /// reply, another draft save) wait for the save, which holds the gate.
    func hasOffMainDraftWrite(for conversationObjectID: NSManagedObjectID) -> Bool {
        (offMainDraftWriteCounts[conversationObjectID] ?? 0) > 0
    }

    /// A Discard Draft of `composer` found a draft save of the conversation
    /// being written off the main actor, and is made when that write ends
    /// (`ChatViewModel.discardStoredDraftAfterOffMainWrite`). Called only
    /// while one is, which `endOffMainDraftWrite` relies on to come.
    func discardAfterOffMainDraftWrite(by composer: ChatViewModel, for conversationObjectID: NSManagedObjectID) {
        var waiting = composersDiscardingAfterOffMainWrite[conversationObjectID] ?? []
        guard !waiting.contains(where: { $0 === composer }) else { return }
        waiting.append(composer)
        composersDiscardingAfterOffMainWrite[conversationObjectID] = waiting
    }

    /// Called in the turn the write's save reached the view context, or the
    /// write failed, from the writer's own task (`OffMainDraftWrite.end`),
    /// which still holds the cleanup-sensitive gate: the discards waiting for
    /// it run here, before anything else can write the draft.
    fileprivate func endOffMainDraftWrite(for conversationObjectID: NSManagedObjectID) {
        let remaining = (offMainDraftWriteCounts[conversationObjectID] ?? 0) - 1
        offMainDraftWriteCounts[conversationObjectID] = remaining > 0 ? remaining : nil
        // Counted down first, as `endUnpersistedSend` is.
        guard remaining <= 0 else { return }
        for composer in composersDiscardingAfterOffMainWrite.removeValue(forKey: conversationObjectID) ?? [] {
            composer.discardStoredDraftAfterOffMainWrite()
        }
    }

    /// A save of `composer` read it while a send of the conversation was
    /// unpersisted and wrote nothing. The last such send to end makes it
    /// (`ChatViewModel.saveReplyDraftHeldForUnpersistedSend`).
    func holdDraftSave(of composer: ChatViewModel, for conversationObjectID: NSManagedObjectID) {
        guard hasUnpersistedSend(for: conversationObjectID) else { return }
        var held = composersHoldingDraftSaves[conversationObjectID] ?? []
        guard !held.contains(where: { $0 === composer }) else { return }
        held.append(composer)
        composersHoldingDraftSaves[conversationObjectID] = held
    }

    /// Unsent replies of `composer` found another send of the conversation
    /// unpersisted and were not merged into the stored draft. The last such
    /// send to end merges them
    /// (`ChatViewModel.mergeUnsentRepliesHeldForUnpersistedSend`). Called only
    /// while one is, which `endUnpersistedSend` relies on to come.
    func holdUnsentReplies(of composer: ChatViewModel, for conversationObjectID: NSManagedObjectID) {
        var held = composersHoldingUnsentReplies[conversationObjectID] ?? []
        guard !held.contains(where: { $0 === composer }) else { return }
        held.append(composer)
        composersHoldingUnsentReplies[conversationObjectID] = held
    }

    /// Every conversation a composer is using: one on screen, a draft owner that left the
    /// screen and whose save may still be to come, and one with a reply send whose content has
    /// no durable owner yet. The content eviction pass leaves their messages alone
    /// (`ContentEvictionExclusions`): this is the open chat, on the Mac the one in the chat
    /// column, whose `ChatView` presents its composer as every chat's does.
    func conversationsInUse() -> Set<NSManagedObjectID> {
        var conversations = Set(unpersistedSendCounts.keys)
        for (conversation, presentation) in presentedComposers where presentation.composer() != nil {
            conversations.insert(conversation)
        }
        for (conversation, presentation) in draftOwners where presentation.composer() != nil {
            conversations.insert(conversation)
        }
        return conversations
    }

    fileprivate func endUnpersistedSend(for conversationObjectID: NSManagedObjectID) {
        let remaining = (unpersistedSendCounts[conversationObjectID] ?? 0) - 1
        unpersistedSendCounts[conversationObjectID] = remaining > 0 ? remaining : nil
        // Counted down first: the writes made here must find no send held.
        guard remaining <= 0 else { return }
        // The unsent replies first: each was a composer's content at a send
        // tap, and a held save reads its composer as it is now.
        for composer in composersHoldingUnsentReplies.removeValue(forKey: conversationObjectID) ?? [] {
            composer.mergeUnsentRepliesHeldForUnpersistedSend()
        }
        for composer in composersHoldingDraftSaves.removeValue(forKey: conversationObjectID) ?? [] {
            composer.saveReplyDraftHeldForUnpersistedSend()
        }
    }
}
