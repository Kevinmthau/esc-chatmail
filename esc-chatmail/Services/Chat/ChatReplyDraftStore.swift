import CoreData
import Foundation

/// A value snapshot of the original reply envelope. Retrying must not borrow
/// recipients or threading headers from newer messages in the conversation.
struct StoredReplyEnvelope: Codable, Equatable, Sendable {
    let recipients: [String]
    let fromEmail: String
    let fromName: String?
    let subject: String?
    let threadId: String?
    let inReplyTo: String?
    let references: [String]
    let quote: Quote?

    struct Quote: Codable, Equatable, Sendable {
        let senderName: String?
        let senderEmail: String
        let date: Date
        let body: String?
        let originalHTML: String?
        let source: ReplyQuotedHTMLSource?
    }

    init(_ metadata: OutboundMessageRequest.ReplyMetadata) {
        recipients = metadata.recipientEmails
        fromEmail = metadata.fromEmail
        fromName = metadata.fromName
        subject = metadata.subject
        threadId = metadata.threadId
        inReplyTo = metadata.inReplyTo
        references = metadata.references
        quote = metadata.originalMessage.map {
            Quote(senderName: $0.senderName, senderEmail: $0.senderEmail,
                  date: $0.date, body: $0.body, originalHTML: $0.originalHTML,
                  source: $0.deferredOriginalHTML?.source)
        }
    }

    func metadata(resolver: ReplyQuotedHTMLResolver) -> OutboundMessageRequest.ReplyMetadata {
        .init(recipientEmails: recipients, fromEmail: fromEmail, fromName: fromName,
              subject: subject, threadId: threadId, inReplyTo: inReplyTo,
              references: references, originalMessage: quote.map {
            QuotedMessage(senderName: $0.senderName, senderEmail: $0.senderEmail,
                          date: $0.date, body: $0.body, originalHTML: $0.originalHTML,
                          deferredOriginalHTML: $0.source.map {
                DeferredReplyQuotedHTML(source: $0, resolver: resolver)
            })
        })
    }
}

struct StoredChatReplyDraft: Codable {
    let text: String
    let targetURI: URL?
    let recoveredEnvelope: StoredReplyEnvelope?
    // Older drafts always displayed the quote for their saved target.
    let includesQuotedMessage: Bool?

    init(text: String, targetURI: URL?, recoveredEnvelope: StoredReplyEnvelope?, includesQuotedMessage: Bool? = nil) {
        self.text = text
        self.targetURI = targetURI
        self.recoveredEnvelope = recoveredEnvelope
        self.includesQuotedMessage = includesQuotedMessage
    }
}

/// Drafts live in the mailbox store, so account removal also removes their
/// text, recipient metadata, and attachment ownership. No per-keystroke changes
/// are published through Conversation or the transcript's observable state.
@MainActor
struct ChatReplyDraftStore {
    let context: NSManagedObjectContext

    func fetch(conversationID: UUID) throws -> ChatReplyDraft? {
        let request = NSFetchRequest<ChatReplyDraft>(entityName: "ChatReplyDraft")
        request.predicate = NSPredicate(format: "conversationId == %@", conversationID as CVarArg)
        request.fetchLimit = 1
        return try context.fetch(request).first
    }

    func load(conversationID: UUID) throws -> (StoredChatReplyDraft, [Attachment])? {
        guard let record = try fetch(conversationID: conversationID) else { return nil }
        guard let data = record.data else { throw RecoveryError.missingDraftData }
        let snapshot = try JSONDecoder().decode(StoredChatReplyDraft.self, from: data)
        let attachments = Array(record.attachments ?? []).filter { !$0.isDeleted && $0.message == nil }
            .sorted { ($0.id ?? "") < ($1.id ?? "") }
        return (snapshot, attachments)
    }

    func save(_ snapshot: StoredChatReplyDraft, attachments: [Attachment], conversationID: UUID, persist: Bool = true) throws {
        let hasContent = ChatComposerState.hasDraftContent(replyText: snapshot.text, hasAttachments: !attachments.isEmpty)
        if hasContent {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let data = try encoder.encode(snapshot)
            let record = try fetch(conversationID: conversationID) ?? ChatReplyDraft(context: context)
            record.conversationId = conversationID
            if record.data != data { record.data = data }
            record.attachments = Set(attachments.filter { !$0.isDeleted && $0.message == nil })
        } else {
            try remove(conversationID: conversationID)
        }
        if persist, context.hasChanges {
            try AppSignposts.measure("ChatReplyDraftSave") { try context.save() }
        }
    }

    /// Writes a reply that never became a durable send into the
    /// conversation's draft slot without dropping a draft already there.
    ///
    /// The chat composer releases at optimistic persistence, so by the time a
    /// rollback (or an off-screen view model's restore) needs the slot, the
    /// user may already have saved the next reply in it. `save` replaced it
    /// outright. Throws, writing nothing, when the stored draft cannot be
    /// read, rather than overwrite content it could not see.
    ///
    /// `typedAfterUnsent` is text the sending composer received after its
    /// tap. It goes last, after the merge: folded into `unsent` first, it
    /// defeated the merge's idempotence check, and a stored draft that still
    /// held the unsent text (saved before the tap) got it a second time.
    func saveMergingUnsentReply(
        _ unsent: StoredChatReplyDraft,
        attachments: [Attachment],
        typedAfterUnsent: String = "",
        conversationID: UUID,
        persist: Bool = true
    ) throws {
        let stored = try load(conversationID: conversationID)
        let merged = ChatReplyRestorePolicy.mergedDraft(
            unsent: unsent,
            stored: stored?.0,
            storedHasAttachments: !(stored?.1.isEmpty ?? true)
        )
        try save(
            StoredChatReplyDraft(
                text: ChatReplyRestorePolicy.restoredText(
                    unsentText: merged.text,
                    typedSinceSend: typedAfterUnsent
                ),
                targetURI: merged.targetURI,
                recoveredEnvelope: merged.recoveredEnvelope,
                includesQuotedMessage: merged.includesQuotedMessage
            ),
            attachments: ChatReplyRestorePolicy.restoredAttachments(
                unsent: attachments,
                addedSinceSend: stored?.1 ?? []
            ),
            conversationID: conversationID,
            persist: persist
        )
    }

    /// Writes a composer's draft over a stored draft that composer never
    /// loaded, keeping the stored one: its text first, then the composer's,
    /// and the composer's destination where it has one.
    ///
    /// `saveMergingUnsentReply` with the roles swapped, for a composer opened
    /// while a reply of the chat was unpersisted, whose saves were held until
    /// that send ended (`ChatViewModel.saveReplyDraftHeldForUnpersistedSend`).
    /// By then the stored draft can be that reply, failed and merged in with
    /// no composer on screen, and the composer's text is the newer one: the
    /// result is what the composer's save followed by that merge would have
    /// left. Throws, writing nothing, when the stored draft cannot be read.
    func saveKeepingStoredDraft(
        _ newer: StoredChatReplyDraft,
        attachments: [Attachment],
        conversationID: UUID,
        persist: Bool = true
    ) throws {
        let stored = try load(conversationID: conversationID)
        let draft = stored.map { stored in
            ChatReplyRestorePolicy.mergedDraft(
                unsent: stored.0,
                stored: newer,
                storedHasAttachments: !attachments.isEmpty
            )
        } ?? newer
        try save(
            draft,
            attachments: ChatReplyRestorePolicy.restoredAttachments(
                unsent: stored?.1 ?? [],
                addedSinceSend: attachments
            ),
            conversationID: conversationID,
            persist: persist
        )
    }

    /// Called inside the optimistic-message transaction, after its attachments
    /// have been adopted. A crash leaves either the draft or the durable send.
    func remove(conversationID: UUID) throws {
        guard let record = try fetch(conversationID: conversationID) else { return }
        record.attachments = []
        context.delete(record)
    }

    /// Explicit discard must also work when the snapshot cannot be decoded and
    /// its attachments were never loaded into the composer.
    func discard(conversationID: UUID) throws {
        guard let record = try fetch(conversationID: conversationID) else { return }
        if context.hasChanges { try context.save() }
        let attachments = Array(record.attachments ?? []).filter { !$0.isDeleted }
        let filePaths = attachments.filter { $0.message == nil && $0.isLocalAttachment }
            .flatMap { [$0.localURL, $0.previewURL].compactMap { $0 } }
        do {
            // A send may already own an attachment. Preserve that ownership
            // instead of letting the draft's cascade deletion remove it.
            for attachment in attachments where attachment.message != nil {
                attachment.replyDraft = nil
            }
            context.delete(record)
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
        for path in filePaths {
            AttachmentPaths.deleteFile(at: path)
        }
    }

    /// Opens a failed forward without consuming its durable graph. Compose
    /// copies these attachments; Cancel and process death leave this recovery
    /// source available until a replacement send reaches admission.
    func forwardRecoveryContext(_ message: Message, conversation: Conversation) throws -> ComposeForwardModeContext? {
        guard message.conversation == conversation,
              OutboundSendDeliveryState.resolve(for: message) == .notSent else {
            throw RecoveryError.notDefinitelyUnsent
        }
        let request = OutboundSendMutationRecord.fetchRequest()
        request.predicate = NSPredicate(format: "id == %@", message.id)
        request.fetchLimit = 1
        guard let record = try context.fetch(request).first,
              let forward = try StoredForwardEnvelope.decode(from: record.replyEnvelopeData) else {
            return nil
        }
        return ComposeForwardModeContext(
            id: "recovered-forward-\(message.id)",
            initialSubject: forward.subject,
            forwardedPlainTextBody: forward.forwardedPlainTextBody,
            forwardedHTMLBody: forward.forwardedHTMLBody,
            forwardedInlineAttachmentInfos: [],
            forwardedRegularAttachments: [],
            initialRecipientEmails: forward.recipientEmails,
            initialBody: forward.authoredBody,
            recoveredAttachmentReferences: message.attachmentsArray.map {
                LocalAttachmentReference(objectID: $0.objectID)
            },
            recoveredMessageID: message.id
        )
    }

    func recover(_ message: Message, conversation: Conversation, currentUserEmail: String) throws -> (StoredChatReplyDraft, [Attachment]) {
        guard message.conversation == conversation,
              OutboundSendDeliveryState.resolve(for: message) == .notSent else {
            throw RecoveryError.notDefinitelyUnsent
        }
        let request = OutboundSendMutationRecord.fetchRequest()
        request.predicate = NSPredicate(format: "id == %@", message.id)
        request.fetchLimit = 1
        guard let record = try context.fetch(request).first,
              let data = record.replyEnvelopeData else { throw RecoveryError.missingEnvelope }
        let envelope = try JSONDecoder().decode(StoredReplyEnvelope.self, from: data)
        let snapshot = StoredChatReplyDraft(text: message.bodyTextValue ?? "", targetURI: nil, recoveredEnvelope: envelope)
        let attachments = message.attachmentsArray
        // Establish a clean save boundary so rollback below cannot discard
        // unrelated unsaved edits if moving the failed reply fails.
        if context.hasChanges { try context.save() }
        do {
            let draft = try fetch(conversationID: conversation.id) ?? ChatReplyDraft(context: context)
            draft.conversationId = conversation.id
            draft.data = try JSONEncoder().encode(snapshot)
            for attachment in attachments {
                attachment.message = nil
                attachment.replyDraft = draft
                attachment.state = .queued
            }
            context.delete(message)
            context.delete(record)
            ConversationRollupUpdater().updateRollups(for: conversation, myEmail: currentUserEmail)
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
        return (snapshot, attachments)
    }

    enum RecoveryError: LocalizedError {
        case notDefinitelyUnsent, missingEnvelope, missingDraftData
        var errorDescription: String? {
            switch self {
            case .notDefinitelyUnsent:
                return "Delivery has not been confirmed. Check Gmail before sending this message again."
            case .missingEnvelope:
                return "This older failed message has no saved reply details. Copy its text and select the original message to reply safely."
            case .missingDraftData:
                return "The saved draft could not be read. Reopen this chat to try again, or explicitly discard the draft."
            }
        }
    }
}
