import Foundation
import CoreData

// MARK: - Optimistic Message Updates

extension GmailSendService {

    /// Creates an optimistic local message before the actual send completes.
    /// This provides immediate feedback to the user.
    @MainActor
    func createOptimisticMessage(
        to recipients: [String],
        body: String,
        subject: String? = nil,
        threadId: String? = nil,
        attachments: [OutboundMessageRequest.AttachmentContext] = [],
        senderEmail: String? = nil,
        senderName: String? = nil,
        optimisticConversation: OptimisticConversationReference? = nil,
        replyMetadata: OutboundMessageRequest.ReplyMetadata? = nil,
        forwardEnvelope: StoredForwardEnvelope? = nil,
        composeDraft: ComposeDraftHandOff? = nil
    ) async throws -> OptimisticSendHandle {
        try await createOptimisticMessage(
            to: recipients,
            body: body,
            subject: subject,
            threadId: threadId,
            attachments: attachments,
            chatPreviewText: optimisticChatPreviewText(from: body),
            senderEmail: senderEmail,
            senderName: senderName,
            optimisticConversation: optimisticConversation,
            replyMetadata: replyMetadata,
            forwardEnvelope: forwardEnvelope,
            composeDraft: composeDraft
        )
    }

    /// Creates an optimistic local message with an explicit chat preview.
    /// The stored body stays as the full send body for full-message viewing.
    @MainActor
    func createOptimisticMessage(
        to recipients: [String],
        body: String,
        subject: String? = nil,
        threadId: String? = nil,
        attachments: [OutboundMessageRequest.AttachmentContext] = [],
        chatPreviewText: String?,
        senderEmail: String? = nil,
        senderName: String? = nil,
        optimisticConversation: OptimisticConversationReference? = nil,
        replyMetadata: OutboundMessageRequest.ReplyMetadata? = nil,
        forwardEnvelope: StoredForwardEnvelope? = nil,
        composeDraft: ComposeDraftHandOff? = nil
    ) async throws -> OptimisticSendHandle {
        try await conversationMutationSerializer.performThrowingCleanupSensitiveMutation { [self] in
            // The gate first, then the turns of the conversations this send
            // may anchor to, never the other way round: see
            // `ConversationRollupMutationSerializer.performThrowingAnchoredSendMutation(conversationIDs:onEnqueued:operation:)`.
            let anchor = await resolveOptimisticSendAnchor(
                recipients: recipients,
                optimisticConversation: optimisticConversation
            )
            return try await conversationMutationSerializer.performThrowingAnchoredSendMutation(
                conversationIDs: anchor.storedConversationIDs,
                onEnqueued: anchorTurnDidEnqueue
            ) { [self] in
                await adoptStoredArchiveState(of: anchor.storedConversationIDs)
                return try await createOptimisticMessageThroughItsWriteRoute(
                    to: recipients,
                    body: body,
                    subject: subject,
                    threadId: threadId,
                    attachments: attachments,
                    chatPreviewText: chatPreviewText,
                    senderEmail: senderEmail,
                    senderName: senderName,
                    anchor: anchor,
                    replyMetadata: replyMetadata,
                    forwardEnvelope: forwardEnvelope,
                    composeDraft: composeDraft
                )
            }
        }
    }

    /// The route is decided here, inside the gate and the turns, from the objects themselves
    /// (`OptimisticSendWriteRoutePolicy`), in the main-actor turn that then starts the path it
    /// chose. The view-context path is today's, unchanged. A compose send that hands its stored
    /// draft over always takes it: only that path deletes the draft in the graph's save and
    /// writes it back on a rollback to the composer.
    @MainActor
    private func createOptimisticMessageThroughItsWriteRoute(
        to recipients: [String],
        body: String,
        subject: String?,
        threadId: String?,
        attachments: [OutboundMessageRequest.AttachmentContext],
        chatPreviewText: String?,
        senderEmail: String?,
        senderName: String?,
        anchor: OptimisticSendAnchor,
        replyMetadata: OutboundMessageRequest.ReplyMetadata?,
        forwardEnvelope: StoredForwardEnvelope?,
        composeDraft: ComposeDraftHandOff?
    ) async throws -> OptimisticSendHandle {
        let inputs = optimisticSendWriteRouteInputs(
            anchor: anchor,
            attachments: attachments,
            isChatReply: replyMetadata != nil && forwardEnvelope == nil,
            carriesComposeDraft: composeDraft != nil
        )
        switch optimisticWriteRoute(inputs) {
        case .viewContext:
            return try await createOptimisticMessageWithoutCleanupInterleaving(
                to: recipients,
                body: body,
                subject: subject,
                threadId: threadId,
                attachments: attachments,
                chatPreviewText: chatPreviewText,
                senderEmail: senderEmail,
                senderName: senderName,
                anchor: anchor,
                replyMetadata: replyMetadata,
                forwardEnvelope: forwardEnvelope,
                composeDraft: composeDraft
            )
        case .offMainWriter:
            return try await createOptimisticMessageOffMain(
                to: recipients,
                body: body,
                subject: subject,
                threadId: threadId,
                attachments: attachments,
                chatPreviewText: chatPreviewText,
                senderEmail: senderEmail,
                senderName: senderName,
                anchor: anchor,
                replyMetadata: replyMetadata,
                forwardEnvelope: forwardEnvelope
            )
        }
    }

    /// What the write route is decided from (`OptimisticSendWriteRoutePolicy`): the view
    /// context's unsaved changes, the send's attachments and whether the store has each, whether
    /// it is a chat reply, and whether the conversation it names is a row the store does not have
    /// yet. A participant-hash anchor names no row before the lookup, and an unsaved conversation
    /// it could find is an unsaved change.
    @MainActor
    private func optimisticSendWriteRouteInputs(
        anchor: OptimisticSendAnchor,
        attachments: [OutboundMessageRequest.AttachmentContext],
        isChatReply: Bool,
        carriesComposeDraft: Bool
    ) -> OptimisticSendWriteRouteInputs {
        let anchorIsUnsaved: Bool
        switch anchor.target {
        case .existingConversation(let objectID):
            anchorIsUnsaved = objectID.isTemporaryID || viewContext.registeredObject(for: objectID)?.isInserted == true
        case .participantHash:
            anchorIsUnsaved = false
        }
        return OptimisticSendWriteRouteInputs(
            viewContextHasChanges: viewContext.hasUnsavedObjectChanges,
            attachmentCount: attachments.count,
            isChatReply: isChatReply,
            attachmentsAreStoredRows: attachments.allSatisfy { attachment in
                guard let objectID = attachment.localAttachmentReference.resolveObjectID(in: viewContext),
                      !objectID.isTemporaryID else {
                    return false
                }
                guard let registered = viewContext.registeredObject(for: objectID) else { return true }
                return !registered.isInserted && !registered.isDeleted && !registered.hasChanges
            },
            anchorIsUnsaved: anchorIsUnsaved,
            carriesComposeDraft: carriesComposeDraft
        )
    }

    /// The writer path (`GmailSendService+OffMainOptimisticGraph.swift`): everything its graph
    /// is built from, read here on the main actor, in the gate and the turns, as the view-context
    /// path reads it, then the write. The stamp's readings are taken here and used in the write,
    /// across its await, which the turns still cover. The attachments are named by the IDs their
    /// references resolve to here, as `resolveAttachments` resolves them on the view-context path;
    /// the route took the writer only where each resolved to a stored row.
    @MainActor
    private func createOptimisticMessageOffMain(
        to recipients: [String],
        body: String,
        subject: String?,
        threadId: String?,
        attachments: [OutboundMessageRequest.AttachmentContext],
        chatPreviewText: String?,
        senderEmail: String?,
        senderName: String?,
        anchor: OptimisticSendAnchor,
        replyMetadata: OutboundMessageRequest.ReplyMetadata?,
        forwardEnvelope: StoredForwardEnvelope?
    ) async throws -> OptimisticSendHandle {
        let target: OffMainOptimisticGraphRequest.Target
        switch anchor.target {
        case .existingConversation(let objectID):
            target = .existingConversation(objectID)
        case .participantHash(let participantHash, let myAliases):
            target = .participantHash(participantHash, myAliases: myAliases)
        }
        let envelopeData: Data?
        do {
            if let forwardEnvelope {
                envelopeData = try forwardEnvelope.encoded()
            } else if let replyMetadata {
                envelopeData = try JSONEncoder().encode(StoredReplyEnvelope(replyMetadata))
            } else {
                envelopeData = nil
            }
        } catch {
            Log.error("Failed to persist optimistic send state", category: .message, error: error)
            throw SendError.optimisticCreationFailed
        }
        let request = OffMainOptimisticGraphRequest(
            target: target,
            messageID: UUID().uuidString,
            recipients: recipients,
            body: body,
            subject: subject,
            threadId: threadId,
            attachmentObjectIDs: attachments.compactMap {
                $0.localAttachmentReference.resolveObjectID(in: viewContext)
            },
            chatPreviewText: optimisticChatPreviewText(from: chatPreviewText),
            senderEmail: senderEmail ?? authSession.userEmail,
            senderName: senderName ?? authSession.userName,
            conversationDisplayName: optimisticConversationDisplayName(for: recipients),
            now: OptimisticSendStampPolicy.startingNow(
                device: stampClock.deviceNow(),
                estimatedServer: stampClock.estimatedServerNow()
            ),
            envelopeData: envelopeData,
            removesReplyDraft: forwardEnvelope == nil && replyMetadata != nil
        )
        return try await writeOptimisticGraphOffMain(request)
    }

    /// Where this send will look for its conversation, and the stored
    /// conversations it can end up anchored to. Worked out inside the
    /// cleanup-sensitive gate, before the conversations' turns are taken.
    @MainActor
    private func resolveOptimisticSendAnchor(
        recipients: [String],
        optimisticConversation: OptimisticConversationReference?
    ) async -> OptimisticSendAnchor {
        if let existingConversationObjectID = optimisticConversation?
            .existingConversationReference?
            .resolveObjectID(in: viewContext) {
            return OptimisticSendAnchor(
                target: .existingConversation(existingConversationObjectID),
                storedConversationIDs: existingConversationObjectID.isTemporaryID ? [] : [existingConversationObjectID]
            )
        }

        // Use the same alias set the sync router excludes so the optimistic
        // conversation and the synced-back copy of this send hash identically.
        // getAliases(from:) falls back to Core Data when the cache is cold
        // (fresh launch, post-invalidate) — a cached-only read would hash
        // without self-exclusion exactly when parity is load-bearing.
        let myAliases = await AliasManager.shared.getAliases(from: viewContext)
        let participantHash = optimisticConversation?.participantHashValue
            ?? makeOptimisticParticipantHash(from: recipients, myAliases: myAliases)
        return OptimisticSendAnchor(
            target: .participantHash(participantHash, myAliases: myAliases),
            storedConversationIDs: storedConversationIDs(participantHash: participantHash)
        )
    }

    /// The stored conversations with this participant hash, archived ones
    /// included: the ones `findOrCreateOptimisticConversation` chooses from.
    /// A conversation the view context has not saved has no turn anyone else
    /// could hold, and is left out.
    @MainActor
    private func storedConversationIDs(participantHash: String) -> Set<NSManagedObjectID> {
        let request = NSFetchRequest<NSManagedObjectID>(entityName: "Conversation")
        request.predicate = NSPredicate(format: "participantHash == %@", participantHash)
        request.resultType = .managedObjectIDResultType
        request.includesPendingChanges = false
        do {
            return Set(try viewContext.fetch(request))
        } catch {
            // The creation's own fetch of these conversations fails next and
            // stops the send.
            Log.error("Failed to fetch a send's candidate conversations", category: .coreData, error: error)
            return []
        }
    }

    /// Gives the view context the store's archive state for these
    /// conversations, where the two differ. Call inside the conversations'
    /// turns.
    ///
    /// The view context learns of a background save by merging it, a
    /// main-queue block of its own, so a conversation another context has
    /// just archived can still read as active here. A send that read it so
    /// anchored to it without reactivating it, and was archived with it when
    /// the merge landed. This is done where the state is read, not where it
    /// is written, so it holds for every writer: Archive and Report Spam
    /// (`MessageActions`), and the launch repair and the cleanup passes,
    /// which archive on contexts of their own inside the gate.
    ///
    /// The store is read through a context of its own, which never saves.
    /// Only a conversation whose archive state differs is refreshed, so an
    /// ordinary send reloads nothing, and only one the store still has:
    /// refreshing a row the store has deleted leaves a tombstone whose nil
    /// `id` traps when read.
    @MainActor
    private func adoptStoredArchiveState(of conversationIDs: Set<NSManagedObjectID>) {
        guard !conversationIDs.isEmpty,
              let coordinator = viewContext.persistentStoreCoordinator else {
            return
        }
        let storeContext = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        storeContext.persistentStoreCoordinator = coordinator

        let request = Conversation.fetchRequest()
        request.predicate = NSPredicate(format: "SELF IN %@", conversationIDs)
        request.returnsObjectsAsFaults = false
        let storedConversations: [Conversation]
        do {
            storedConversations = try storeContext.fetch(request)
        } catch {
            // The view context's own values stand, as they did before this
            // read existed.
            Log.error("Failed to read the stored archive state of a send's conversations", category: .coreData, error: error)
            return
        }

        for stored in storedConversations {
            guard let conversation = viewContext.registeredObject(for: stored.objectID) as? Conversation,
                  !conversation.isDeleted,
                  conversation.archivedAt != stored.archivedAt || conversation.hidden != stored.hidden else {
                continue
            }
            viewContext.refresh(conversation, mergeChanges: true)
        }
    }

    /// The shared cleanup-sensitive mutation gate makes the conversation lookup
    /// and the atomic optimistic graph + recovery-record save one indivisible
    /// operation relative to destructive store maintenance. The turns of the
    /// conversations in `anchor` do the same relative to Archive and Report
    /// Spam.
    @MainActor
    private func createOptimisticMessageWithoutCleanupInterleaving(
        to recipients: [String],
        body: String,
        subject: String?,
        threadId: String?,
        attachments: [OutboundMessageRequest.AttachmentContext],
        chatPreviewText: String?,
        senderEmail: String?,
        senderName: String?,
        anchor: OptimisticSendAnchor,
        replyMetadata: OutboundMessageRequest.ReplyMetadata?,
        forwardEnvelope: StoredForwardEnvelope?,
        composeDraft: ComposeDraftHandOff?
    ) async throws -> OptimisticSendHandle {
        // The graph's Person rows go through `PersonFactory`, whose cache lives in the view
        // context's userInfo and holds every Person it hands out strongly: kept, it pinned the
        // user's own Person and every recipient in the view context for the process, so each
        // merged save that touched them refreshed them on the main thread and the open chat
        // re-mapped its rows of them (architecture review 2026-11,
        // gap-change-propagation-pipeline#1). The send needs it only while it builds the graph.
        // `CoreDataStack.resetStore` still drops it too, for the store's teardown.
        defer { PersonFactory.resetCache(in: viewContext) }

        // Pre-compute values that don't need Core Data
        let messageId = UUID().uuidString
        let snippet = String(body.prefix(120))
        let cleanedSnippet = EmailTextProcessor.createCleanSnippet(from: body, maxLength: Int.max, firstSentenceOnly: false)
        let gmThreadId = threadId ?? ""
        let hasAttachments = !attachments.isEmpty
        // Read once, in the gate and the anchored turns, with no await before it is used.
        let now = OptimisticSendStampPolicy.startingNow(
            device: stampClock.deviceNow(),
            estimatedServer: stampClock.estimatedServerNow()
        )

        let conversation: Conversation
        switch anchor.target {
        case .existingConversation(let existingConversationObjectID):
            // Replies from an open chat should always attach to the currently visible
            // conversation so the optimistic bubble appears immediately in-thread.
            if let registered = viewContext.registeredObject(for: existingConversationObjectID) as? Conversation {
                conversation = registered
            } else if let fetched = try? viewContext.existingObject(with: existingConversationObjectID) as? Conversation {
                conversation = fetched
            } else {
                Log.error("Failed to resolve existing conversation for optimistic message", category: .message)
                throw SendError.conversationNotFound
            }
            guard conversation.managedObjectContext === viewContext,
                  !conversation.isDeleted,
                  !conversation.isRetainedDrainedShell else {
                Log.warning(
                    "Blocked optimistic reply insertion into an invalid conversation anchor",
                    category: .message
                )
                throw SendError.replyConversationUnavailable
            }
        case .participantHash(let participantHash, let myAliases):
            conversation = try findOrCreateOptimisticConversation(
                participantHash: participantHash,
                recipients: recipients,
                myAliases: myAliases,
                initialLastMessageDate: now,
                in: viewContext
            )
        }
        // One date for the message, the conversation's last message and both snapshots: Gmail's
        // time where the device's is ahead, after the chat's last message where it is behind
        // (`OptimisticSendStampPolicy`). A conversation this send created was dated `now`.
        let stamp = OptimisticSendStampPolicy.stamp(
            now: now,
            lastMessageDate: conversation.isInserted ? nil : conversation.lastMessageDate
        )

        let message = Message(context: viewContext)
        message.id = messageId
        message.isFromMe = true
        message.internalDate = stamp
        message.snippet = snippet
        message.cleanedSnippet = cleanedSnippet
        message.chatPreviewText = optimisticChatPreviewText(from: chatPreviewText)
        message.bodyText = body
        message.gmThreadId = gmThreadId
        message.subject = subject
        message.messageId = MimeBuilder.messageId(
            forOptimisticMessageID: messageId
        )
        // Mirror the From identity the outgoing MIME will carry. Leaving these
        // nil makes the sent message's sync echo read as a sender-header change,
        // which posts a display-info refresh that resets every visible bubble.
        // The name is stored through the same format-then-parse round trip the
        // echo takes (quoting, RFC 2047 encoding, quote-stripping), so what is
        // stored here is byte-equal to what the persister parses back.
        let resolvedSenderEmail = senderEmail ?? authSession.userEmail
        message.senderEmail = resolvedSenderEmail
        if let resolvedSenderEmail {
            message.senderName = EmailNormalizer.extractDisplayName(
                from: MimeBuilder.formatFromHeader(
                    email: resolvedSenderEmail,
                    name: senderName ?? authSession.userName
                )
            )
        }
        // Anchored list replies must carry the same durable identity as their
        // conversation immediately. Otherwise selecting the optimistic bubble
        // for a follow-up reply fails the exact-list safety check until sync
        // happens to refetch the sent message.
        message.listId = conversation.listId
        message.hasAttachments = hasAttachments

        let attachmentObjects = resolveAttachments(from: attachments)

        // Add attachments to message
        for attachment in attachmentObjects {
            attachment.setValue(message, forKey: "message")
            attachment.state = .queued
        }

        message.conversation = conversation

        // Update conversation to bump it to the top
        conversation.lastMessageDate = stamp
        conversation.snippet = message.conversationPreviewText
        // IMPORTANT: do NOT set conversation.hasInbox = true here for outgoing messages

        // Stabilize the objectIDs before the optimistic graph and its recovery
        // record are saved in one transaction. Returning an unsaved graph would
        // lose the composed body if the process died during send preflight.
        let preassignmentRollbackSnapshot = OptimisticSendMutationSnapshot(
            optimisticMessageID: messageId,
            conversation: conversation,
            createdAt: stamp
        )
        do {
            let messageParticipants = try createOptimisticMessageParticipants(
                recipients: recipients,
                senderEmail: resolvedSenderEmail,
                senderName: senderName ?? authSession.userName,
                for: message
            )
            try assignPermanentObjectIDsIfNeeded(
                for: optimisticGraphObjects(
                    conversation: conversation,
                    message: message,
                    attachments: attachmentObjects,
                    messageParticipants: messageParticipants
                ),
                in: viewContext
            )
        } catch {
            Log.error("Failed to prepare optimistic send graph", category: .message, error: error)
            rollbackOptimisticCreation(message, snapshot: preassignmentRollbackSnapshot)
            throw SendError.optimisticCreationFailed
        }
        let rollbackSnapshot = OptimisticSendMutationSnapshot(
            optimisticMessageID: messageId,
            conversation: conversation,
            createdAt: stamp
        )
        do {
            try persistOptimisticSendMutationAndGraph(
                rollbackSnapshot,
                replyMetadata: replyMetadata,
                forwardEnvelope: forwardEnvelope,
                composeDraft: composeDraft
            )
        } catch {
            Log.error("Failed to persist optimistic send state", category: .message, error: error)
            rollbackOptimisticCreation(message, snapshot: rollbackSnapshot)
            deleteOptimisticSendMutationRecord(messageID: messageId)
            throw SendError.optimisticCreationFailed
        }
        viewContext.processPendingChanges()

        return OptimisticSendHandle(
            optimisticMessageID: message.id,
            optimisticMessageObjectID: message.objectID,
            conversationReference: ConversationReference(objectID: conversation.objectID)
        )
    }

    private nonisolated func optimisticChatPreviewText(from text: String?) -> String? {
        guard let trimmedText = text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmedText.isEmpty else {
            return nil
        }

        return trimmedText
    }

    @MainActor
    func remoteCommittedSendResult(optimisticMessageID: String) -> SendResult? {
        fetchFreshOptimisticSendMutationSnapshot(messageID: optimisticMessageID)?.remoteCommittedResult
    }

    /// Makes the optimistic message graph durable before local attachment/MIME
    /// preflight begins, without crossing the remote-delivery ambiguity barrier.
    /// A process death in preflight is therefore still a definite unsent recovery.
    @MainActor
    func persistOptimisticMessageBeforeTransmission(optimisticMessageID: String) throws {
        guard fetchFreshOptimisticSendMutationSnapshot(messageID: optimisticMessageID) != nil,
              fetchMessageSync(byID: optimisticMessageID) != nil else {
            throw SendError.optimisticCreationFailed
        }

        if viewContext.hasChanges {
            try AppSignposts.measure("PreTransmissionSave") { try viewContext.save() }
        }
    }

    /// Crosses the durable remote-delivery barrier immediately before Gmail API
    /// request admission. While the process is alive this renders as sending;
    /// cold recovery conservatively converts it to delivery-unknown.
    @MainActor
    func recordRemoteSendAdmission(optimisticMessageID: String) throws {
        guard try recordRemoteSendState(
            optimisticMessageID: optimisticMessageID,
            .marker(.inFlight),
            missingRecordIsError: true
        ) else {
            throw SendError.optimisticCreationFailed
        }
        // Past the barrier nothing is rolled back to the composer: the draft stays gone. Only
        // once the marker is written: a marker write that throws leaves the send before the
        // barrier, whose rollback to the composer must still write the draft back.
        composeDraftsAwaitingAdmission[optimisticMessageID] = nil
        refreshRemoteSendStateInViewContext(optimisticMessageID: optimisticMessageID)
    }

    /// Transitions an admitted request from actively sending to terminal delivery
    /// ambiguity. This state is never auto-retried. It is retained until a synced
    /// echo consumes it or, for a record admitted by model 7 or later, until the
    /// sync's Message-ID lookup proves Gmail never received it and resolves it
    /// as "Not sent" (`DeliveryUnknownProbe`).
    @MainActor
    func recordAmbiguousRemoteSend(optimisticMessageID: String) throws {
        guard try recordRemoteSendState(
            optimisticMessageID: optimisticMessageID,
            .marker(.ambiguous),
            missingRecordIsError: false
        ) else {
            return
        }
        refreshRemoteSendStateInViewContext(optimisticMessageID: optimisticMessageID)
        refreshRetainedMessageIdentityInViewContext(
            optimisticMessageID: optimisticMessageID
        )
    }

    /// Rolls back a send that failed before Gmail request admission. Runs for
    /// `.rollBackToComposer` requests (ComposeView), whose composer is still
    /// intact, so retaining a second failed bubble would duplicate the user's
    /// body and attachments, and for any pre-barrier cancellation, including
    /// account teardown. A chat reply's send-path failure is retained as "Not
    /// sent" instead (`PreTransmissionFailureDisposition`). Detach/requeue the
    /// original attachment objects before deleting the optimistic graph so the
    /// composer can retry with the same durable references.
    @MainActor
    @discardableResult
    func rollbackOptimisticMessageBeforeTransmission(
        byID messageID: String,
        fallbackAttachmentReferences: [LocalAttachmentReference]
    ) -> PreTransmissionRollbackOutcome {
        let fallbackAttachments = resolveAttachments(
            from: fallbackAttachmentReferences
        )

        guard let message = fetchMessageSync(byID: messageID) else {
            restoreConversationStateForMissingOptimisticMessage(messageID: messageID)
            requeueComposerAttachments(
                fallbackAttachments,
                detachedFromMessageID: messageID
            )
            restoreComposeDraft(forRolledBackMessageID: messageID, attachments: fallbackAttachments)
            saveOptimisticFailureCleanup()
            return .rolledBack
        }

        let cleanup = OptimisticFailureConversationCleanup(
            message: message,
            persistedSnapshot: fetchOptimisticSendMutationSnapshot(
                messageID: messageID
            )
        )
        let messageAttachments = message.attachmentsArray
        requeueComposerAttachments(
            messageAttachments,
            detachedFromMessageID: messageID
        )
        requeueComposerAttachments(
            fallbackAttachments,
            detachedFromMessageID: messageID
        )
        // Restore the draft in the same save that removes the pre-admission
        // send. A crash must not leave a gap with neither durable owner.
        if let conversation = message.conversation,
           let data = fetchOptimisticSendMutationRecords(messageID: messageID).first?.replyEnvelopeData,
           (try? StoredForwardEnvelope.decode(from: data)) == nil {
            do {
                let envelope = try JSONDecoder().decode(StoredReplyEnvelope.self, from: data)
                // Merge, never replace: a chat reply's composer released at
                // optimistic persistence, so the slot may already hold the
                // user's next reply. A chat reply is not rolled back at all
                // while another reply of the chat is unpersisted, whose
                // transaction removes the slot whole with this write in it
                // (`OutboundMessageRequest.Reply.storedDraftIsHeld`).
                try ChatReplyDraftStore(context: viewContext).saveMergingUnsentReply(
                    .init(text: message.bodyTextValue ?? "", targetURI: nil, recoveredEnvelope: envelope),
                    attachments: messageAttachments, conversationID: conversation.id, persist: false
                )
            } catch {
                Log.error("Failed to restore preflight draft", category: .message, error: error)
                for attachment in messageAttachments {
                    attachment.replyDraft = nil
                    attachment.message = message
                }
                retainDefinitelyUnsentOptimisticMessage(byID: messageID, fallbackAttachmentReferences: fallbackAttachmentReferences)
                return .retainedAsNotSent
            }
        }
        restoreComposeDraft(
            forRolledBackMessageID: messageID,
            attachments: messageAttachments + fallbackAttachments
        )
        viewContext.delete(message)
        finalizeOptimisticFailureCleanup(cleanup, restoreRollupFields: true)
        deleteOptimisticSendMutationRecord(messageID: messageID)
        saveOptimisticFailureCleanup()
        return .rolledBack
    }

    /// Writes back the compose draft the send's optimistic save deleted, into the rollback's
    /// own save, with the attachments the rollback took back from the message: a crash leaves
    /// the draft or the send, never neither (outbound-and-actions#5). The sheet still holds
    /// the content and goes on saving it.
    @MainActor
    private func restoreComposeDraft(forRolledBackMessageID messageID: String, attachments: [Attachment]) {
        guard let handOff = composeDraftsAwaitingAdmission.removeValue(forKey: messageID) else { return }
        do {
            try ComposeDraftStore(context: viewContext).insert(
                handOff,
                attachments: attachments.filter { $0.managedObjectContext != nil && !$0.isDeleted }
            )
        } catch {
            Log.error("Failed to restore the compose draft of a rolled-back send", category: .message, error: error)
        }
    }

    /// Retains the user-authored optimistic graph after Gmail has definitely
    /// rejected an admitted request. The durable marker distinguishes this from
    /// an ambiguous send and prevents the message from appearing delivered.
    @MainActor
    func retainDefinitelyUnsentOptimisticMessage(
        byID messageID: String,
        fallbackAttachmentReferences: [LocalAttachmentReference]
    ) {
        // Retained as Not sent, the message holds the content; Edit and resend is the way back.
        composeDraftsAwaitingAdmission[messageID] = nil
        guard fetchMessageSync(byID: messageID) != nil else {
            restoreConversationStateForMissingOptimisticMessage(messageID: messageID)
            let fallbackAttachments = resolveAttachments(from: fallbackAttachmentReferences)
            if !fallbackAttachments.isEmpty {
                markAttachmentsAsFailed(fallbackAttachments)
            }
            return
        }

        do {
            guard try recordRemoteSendState(
                optimisticMessageID: messageID,
                .marker(.notSent),
                missingRecordIsError: false
            ) else {
                // An exact sent sync echo may have consumed the optimistic graph
                // and record first. Never recreate a local failure marker.
                return
            }

            refreshRemoteSendStateInViewContext(optimisticMessageID: messageID)
            refreshRetainedMessageIdentityInViewContext(
                optimisticMessageID: messageID
            )
            markRetainedOptimisticAttachments(
                messageID: messageID,
                state: .failed
            )
        } catch {
            Log.error(
                "Failed to retain definitely unsent optimistic message \(hashed: messageID)",
                category: .message,
                error: error
            )
        }
    }

    @MainActor
    func recordRemoteCommittedSend(
        optimisticMessageID: String,
        result: SendResult
    ) throws {
        let didRecord = try recordRemoteSendState(
            optimisticMessageID: optimisticMessageID,
            .committed(result),
            missingRecordIsError: false
        )
        if didRecord {
            refreshRemoteCommittedSendStateIfLocalMarker(
                optimisticMessageID: optimisticMessageID
            )
        } else {
            // The exact sent echo may win the race and atomically consume both
            // the ambiguity marker and optimistic row before the API response.
            // That is already converged; never recreate an unrouteable record.
            Log.info(
                "Remote send mutation already consumed before API success for \(optimisticMessageID)",
                category: .message
            )
        }
    }

    @MainActor
    @discardableResult
    private func recordRemoteSendState(
        optimisticMessageID: String,
        _ write: RemoteSendStateWrite,
        missingRecordIsError: Bool
    ) throws -> Bool {
        let marker: OutboundSendRecordState.Marker?
        switch write {
        case .marker(let written): marker = written
        case .committed: marker = nil
        }
        guard let coordinator = viewContext.persistentStoreCoordinator else {
            throw SendError.optimisticCreationFailed
        }

        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy

        var didRecord = false
        var replacedObjectIDs: [NSManagedObjectID] = []
        var updatedObjectIDs: [NSManagedObjectID] = []
        let myEmail = authSession.userEmail ?? ""
        // The marker's main-actor commit and its merge into the view context (`AppSignposts`).
        let markerInterval = AppSignposts.begin("SendMarkerSave")
        defer { AppSignposts.end(markerInterval) }
        try context.performAndWait {
            guard let record = Self.fetchOptimisticSendMutationRecords(
                messageID: optimisticMessageID,
                in: context
            ).first else {
                if missingRecordIsError {
                    throw SendError.optimisticCreationFailed
                }
                return
            }

            switch write {
            case .marker(let marker): record.storeLocalMarker(marker)
            case .committed(let result): record.storeCommittedSend(result)
            }
            if marker == .inFlight {
                // In the admission marker's own transaction: the
                // "Delivery unknown" probe measures its quiet period from
                // here, and resolves only records that carry it
                // (`DeliveryUnknownProbePolicy`).
                record.admittedAt = Date()
            }

            if marker == .notSent,
               let envelope = try? StoredForwardEnvelope.decode(from: record.replyEnvelopeData),
               envelope.recoverySourceWasConsumed == true {
                record.replyEnvelopeData = try envelope.withoutRecoverySource().encoded()
            }

            if marker == .inFlight,
               let envelope = try StoredForwardEnvelope.decode(from: record.replyEnvelopeData),
               let replacedID = envelope.replacingUnsentMessageID {
                // Copy-on-recovery leaves the failed forward intact while its
                // composer is open. Consume it only in the same transaction
                // as this send's admission marker. A second recovery attempt
                // must not transmit after another one already consumed it.
                let currentRequest = Message.fetchRequest()
                currentRequest.predicate = MessagePredicates.id(optimisticMessageID)
                currentRequest.fetchLimit = 1
                guard let currentMessage = try context.fetch(currentRequest).first else {
                    throw SendError.forwardRecoveryUnavailable
                }
                let currentAttachmentIDs = Set(currentMessage.attachmentsArray.map(\.objectID))
                var sourceID: String? = replacedID
                var seenIDs: Set<String> = [optimisticMessageID]
                var replacedMessages: [Message] = []
                var replacedRecords: [OutboundSendMutationRecord] = []
                // A process death can leave both a pre-admission replacement
                // and its original failure. Consume that whole unsent chain;
                // a missing/ambiguous ancestor means another attempt already
                // owns delivery, so this one must not transmit.
                while let id = sourceID {
                    guard seenIDs.insert(id).inserted,
                          let sourceRecord = Self.fetchOptimisticSendMutationRecords(messageID: id, in: context).first,
                          sourceRecord.recordState == .notSent,
                          let sourceEnvelope = try StoredForwardEnvelope.decode(from: sourceRecord.replyEnvelopeData) else {
                        throw SendError.forwardRecoveryUnavailable
                    }
                    let sourceRequest = Message.fetchRequest()
                    sourceRequest.predicate = MessagePredicates.id(id)
                    sourceRequest.fetchLimit = 1
                    guard let sourceMessage = try context.fetch(sourceRequest).first,
                          sourceMessage.isFromMe,
                          sourceMessage.messageIdValue.flatMap({ MimeBuilder.optimisticMessageID(from: $0) }) == id,
                          currentAttachmentIDs.isDisjoint(with: sourceMessage.attachmentsArray.map(\.objectID)) else {
                        throw SendError.forwardRecoveryUnavailable
                    }
                    replacedMessages.append(sourceMessage)
                    replacedRecords.append(sourceRecord)
                    sourceID = sourceEnvelope.replacingUnsentMessageID
                }

                var conversationCleanups: [NSManagedObjectID: OptimisticFailureConversationCleanup] = [:]
                var conversationSnapshots: [NSManagedObjectID: OptimisticSendMutationSnapshot] = [:]
                // The oldest consumed snapshot owns the pre-send state when
                // several attempts had reactivated the same conversation.
                for (message, sourceRecord) in zip(replacedMessages, replacedRecords)
                    .sorted(by: { $0.1.createdAt > $1.1.createdAt }) {
                    if let conversation = message.conversation {
                        var snapshot = OptimisticSendMutationSnapshot(record: sourceRecord)
                        if let newerSnapshot = conversationSnapshots[conversation.objectID],
                           newerSnapshot.archivedAt != nil {
                            // Only user actions can introduce a newer archive;
                            // optimistic insertion only clears it.
                            snapshot.archivedAt = newerSnapshot.archivedAt
                            snapshot.hidden = newerSnapshot.hidden
                        }
                        conversationSnapshots[conversation.objectID] = snapshot
                        conversationCleanups[conversation.objectID] = OptimisticFailureConversationCleanup(
                            message: message,
                            persistedSnapshot: snapshot
                        )
                    }
                }
                // A rejected replacement becomes the sole recovery owner,
                // including the original conversation's rollback state.
                if let conversation = currentMessage.conversation,
                   let snapshot = conversationSnapshots[conversation.objectID] {
                    snapshot.applyConversationState(to: record, preservingNewerArchive: true)
                }

                // Preserve edits in abandoned recovery branches. Definitely
                // unsent children become independent recovery sources once
                // their parent is consumed. Live attempts retain their link
                // so competing admission still fails, but inherit the oldest
                // conversation snapshot for their eventual rollback.
                let pendingRequest = OutboundSendMutationRecord.fetchRequest()
                pendingRequest.predicate = OutboundSendRecordState.predicate(
                    inAnyOf: [.preAdmission, .notSent]
                )
                let pendingRecords = try context.fetch(pendingRequest)
                let consumedIDs = Set(replacedRecords.map(\.id))
                var relatedIDs = consumedIDs
                var foundDescendant = true
                while foundDescendant {
                    foundDescendant = false
                    for candidate in pendingRecords where !relatedIDs.contains(candidate.id)
                        && candidate.id != optimisticMessageID {
                        guard let candidateEnvelope = try? StoredForwardEnvelope.decode(from: candidate.replyEnvelopeData),
                              let parentID = candidateEnvelope.replacingUnsentMessageID,
                              relatedIDs.contains(parentID) else { continue }
                        let request = Message.fetchRequest()
                        request.predicate = MessagePredicates.id(candidate.id)
                        request.fetchLimit = 1
                        guard let message = try context.fetch(request).first,
                              message.isFromMe,
                              message.messageIdValue.flatMap({ MimeBuilder.optimisticMessageID(from: $0) }) == candidate.id else {
                            throw SendError.forwardRecoveryUnavailable
                        }
                        if let conversation = message.conversation,
                           let snapshot = conversationSnapshots[conversation.objectID] {
                            snapshot.applyConversationState(to: candidate, preservingNewerArchive: true)
                        }
                        if consumedIDs.contains(parentID) {
                            candidate.replyEnvelopeData = try (
                                candidate.localMarker == .notSent
                                    ? candidateEnvelope.withoutRecoverySource()
                                    : candidateEnvelope.withConsumedRecoverySource()
                            ).encoded()
                        }
                        updatedObjectIDs.append(candidate.objectID)
                        relatedIDs.insert(candidate.id)
                        foundDescendant = true
                    }
                }
                replacedMessages.forEach(context.delete)
                replacedRecords.forEach(context.delete)
                context.processPendingChanges()
                for cleanup in conversationCleanups.values {
                    guard let conversation = cleanup.conversation else { continue }
                    if conversation == currentMessage.conversation {
                        ConversationRollupUpdater().updateRollups(for: conversation, myEmail: myEmail)
                    } else {
                        Self.finalizeOptimisticFailureCleanup(
                            cleanup, restoreRollupFields: true, in: context, myEmail: myEmail
                        )
                    }
                    if !conversation.isDeleted {
                        updatedObjectIDs.append(conversation.objectID)
                    }
                }
                // Once admitted, this message is the sole recovery source if
                // Gmail later rejects it. Its consumed ancestors are irrelevant.
                record.replyEnvelopeData = try envelope.withoutRecoverySource().encoded()
                updatedObjectIDs.append(record.objectID)
                replacedObjectIDs = context.deletedObjects.map(\.objectID)
            }

            // Legacy optimistic rows did not carry the deterministic RFC
            // Message-ID used to recognize local send state. Stamp terminal
            // retained rows in the same transaction as their marker so the UI
            // can resolve the local state. For legacy ambiguous sends this is
            // only a local identity: the pre-update MIME used another Message-ID,
            // so it must not turn the outcome into a retryable Not sent state.
            if marker == .notSent || marker == .ambiguous {
                let messageRequest = Message.fetchRequest()
                messageRequest.predicate = MessagePredicates.id(optimisticMessageID)
                messageRequest.fetchLimit = 1
                if let optimisticMessage = try context.fetch(messageRequest).first,
                   optimisticMessage.messageIdValue.flatMap({
                       MimeBuilder.optimisticMessageID(from: $0)
                   }) != optimisticMessageID {
                    optimisticMessage.messageId = MimeBuilder.messageId(
                        forOptimisticMessageID: optimisticMessageID
                    )
                }
            }

            if context.hasChanges {
                try context.save()
            }
            didRecord = true
        }
        if !replacedObjectIDs.isEmpty {
            NSManagedObjectContext.mergeChanges(
                fromRemoteContextSave: [
                    NSDeletedObjectsKey: replacedObjectIDs,
                    NSUpdatedObjectsKey: updatedObjectIDs
                ],
                into: [viewContext]
            )
        }
        return didRecord
    }

    @MainActor
    func recordSendFailureReason(optimisticMessageID: String, reason: String) {
        guard let record = fetchOptimisticSendMutationRecords(messageID: optimisticMessageID).first else { return }
        record.failureReason = reason
        saveOptimisticFailureCleanup()
    }

    /// Reflects a durable delivery state in the registered UI context without
    /// leaving a pending main-context write that could later overwrite it.
    @MainActor
    private func refreshRemoteSendStateInViewContext(optimisticMessageID: String) {
        guard let record = fetchOptimisticSendMutationRecords(
            messageID: optimisticMessageID
        ).first,
        !record.isDeleted else {
            return
        }

        viewContext.refresh(record, mergeChanges: false)
    }

    @MainActor
    private func refreshRetainedMessageIdentityInViewContext(
        optimisticMessageID: String
    ) {
        guard let message = fetchMessageSync(byID: optimisticMessageID),
              message.messageIdValue.flatMap({
                  MimeBuilder.optimisticMessageID(from: $0)
              }) != optimisticMessageID else {
            return
        }

        viewContext.refresh(message, mergeChanges: true)
    }

    /// Replaces only the UI context's pending local marker after the durable
    /// Gmail commit has succeeded. A direct committed-state write intentionally
    /// remains fresh-store-only for callers that do not have a staged marker.
    @MainActor
    private func refreshRemoteCommittedSendStateIfLocalMarker(
        optimisticMessageID: String
    ) {
        guard let record = fetchOptimisticSendMutationRecords(
            messageID: optimisticMessageID
        ).first,
        record.localMarker != nil else {
            return
        }

        refreshRemoteSendStateInViewContext(optimisticMessageID: optimisticMessageID)
    }

    @MainActor
    @discardableResult
    func reconcileRemoteCommittedSend(
        optimisticMessageID: String,
        result: SendResult
    ) throws -> Bool {
        if let remoteMessage = fetchMessageSync(byID: result.messageId) {
            if let snapshot = fetchFreshOptimisticSendMutationSnapshot(
                messageID: optimisticMessageID
            ), !snapshot.newlyInsertedConversation {
                guard let recordedConversation = resolveConversation(for: snapshot) else {
                    Log.info(
                        "Retaining remote committed send \(optimisticMessageID) until its existing conversation route resolves",
                        category: .message
                    )
                    return false
                }
                if recordedConversation.conversationType == .list {
                    guard let anchor = resolveAnchoredListConversation(for: snapshot) else {
                        Log.info(
                            "Retaining remote committed list send \(optimisticMessageID) until a reusable list conversation resolves",
                            category: .message
                        )
                        return false
                    }
                    rehomeRemoteCommittedMessage(
                        remoteMessage,
                        to: anchor.conversation,
                        listId: anchor.listId
                    )
                }
            }
            deleteSupersededOptimisticMessageIfNeeded(messageID: optimisticMessageID)
            try deleteOptimisticSendMutationRecordAndSave(messageID: optimisticMessageID)
            return true
        }

        guard let message = fetchMessageSync(byID: optimisticMessageID) else {
            if let snapshot = fetchFreshOptimisticSendMutationSnapshot(
                messageID: optimisticMessageID
            ), !snapshot.newlyInsertedConversation {
                Log.info(
                    "Retaining remote committed anchored send \(optimisticMessageID) for sync routing",
                    category: .message
                )
                return false
            }

            Log.warning(
                "Remote committed send \(hashed: optimisticMessageID) has no local optimistic message; clearing mutation record and relying on sync",
                category: .message
            )
            try deleteOptimisticSendMutationRecordAndSave(messageID: optimisticMessageID)
            return false
        }

        let originalThreadID = message.gmThreadId
        let localAttachments = message.attachmentsArray.filter(\.isLocalAttachment)
        let originalAttachmentStates = localAttachments.map { ($0, $0.state) }

        // Keep the durable optimistic identity and committed mutation route
        // until MessagePersister receives Gmail's echo. Renaming/deleting this
        // row here can race a sync context that already resolved it as the
        // superseded optimistic row but has not saved its atomic replacement
        // yet; that stale pending deletion can otherwise erase the only remote
        // message. The committed route suppresses retransmission and renders as
        // sent while sync atomically persists the echo, removes this row, and
        // consumes the route.
        message.gmThreadId = result.threadId
        for attachment in localAttachments {
            attachment.state = .uploaded
        }

        do {
            if viewContext.hasChanges {
                try viewContext.save()
            }
        } catch {
            message.gmThreadId = originalThreadID
            for (attachment, state) in originalAttachmentStates {
                attachment.state = state
            }
            Log.error(
                "Failed to reflect remote committed send locally",
                category: .message,
                error: error
            )
            throw error
        }

        return true
    }

    @MainActor
    private func deleteSupersededOptimisticMessageIfNeeded(messageID: String) {
        guard let message = fetchMessageSync(byID: messageID) else {
            return
        }

        let mutationSnapshot = fetchFreshOptimisticSendMutationSnapshot(messageID: messageID)
        let conversation = message.conversation
        let wasInsertedConversation = mutationSnapshot?.newlyInsertedConversation ?? conversation?.isInserted ?? false
        viewContext.delete(message)
        viewContext.processPendingChanges()

        guard let conversation,
              conversation.managedObjectContext != nil,
              !conversation.isDeleted else {
            return
        }

        let remainingMessages = conversation.messages?.filter { !$0.isDeleted } ?? []
        if remainingMessages.isEmpty {
            do {
                if try ChatReplyDraftStore(context: viewContext).fetch(conversationID: conversation.id) != nil {
                    return
                }
            } catch {
                Log.error("Failed to check saved draft before send cleanup", category: .coreData, error: error)
                return
            }
        }
        if wasInsertedConversation && remainingMessages.isEmpty {
            viewContext.delete(conversation)
            return
        }

        ConversationRollupUpdater().updateRollups(
            for: conversation,
            myEmail: authSession.userEmail ?? ""
        )
    }

    /// Fetches a message by its ID (async to avoid blocking main thread).
    func fetchMessage(byID messageID: String) async -> Message? {
        await viewContext.perform { [viewContext] in
            let request = Message.fetchRequest()
            request.predicate = MessagePredicates.id(messageID)
            request.fetchLimit = 1
            request.fetchBatchSize = 1

            do {
                return try viewContext.fetch(request).first
            } catch {
                Log.error("Failed to fetch message", category: .message, error: error)
                return nil
            }
        }
    }

    /// Fetches a message by its ID synchronously (for use on MainActor where viewContext is safe).
    @MainActor
    func fetchMessageSync(byID messageID: String) -> Message? {
        let request = Message.fetchRequest()
        request.predicate = MessagePredicates.id(messageID)
        request.fetchLimit = 1
        request.fetchBatchSize = 1

        do {
            return try viewContext.fetch(request).first
        } catch {
            Log.error("Failed to fetch message", category: .message, error: error)
            return nil
        }
    }

    /// Records a successful send and keeps its optimistic graph until exact sync convergence.
    @MainActor
    func updateOptimisticMessage(_ message: Message, with result: SendResult) {
        do {
            try recordRemoteCommittedSend(
                optimisticMessageID: message.id,
                result: result
            )
            try reconcileRemoteCommittedSend(optimisticMessageID: message.id, result: result)
        } catch {
            Log.error("Failed to reconcile successful send", category: .message, error: error)
        }
    }

    /// Deletes an optimistic message (used when send fails).
    @MainActor
    func deleteOptimisticMessage(_ message: Message) {
        let optimisticMessageID = message.id
        let conversationCleanup = OptimisticFailureConversationCleanup(
            message: message,
            persistedSnapshot: fetchOptimisticSendMutationSnapshot(messageID: optimisticMessageID)
        )
        viewContext.delete(message)
        finalizeOptimisticFailureCleanup(conversationCleanup, restoreRollupFields: true)
        deleteOptimisticSendMutationRecord(messageID: optimisticMessageID)

        saveOptimisticFailureCleanup()
    }

    @MainActor
    private func rollbackOptimisticCreation(
        _ message: Message,
        snapshot: OptimisticSendMutationSnapshot
    ) {
        let conversationCleanup = OptimisticFailureConversationCleanup(
            message: message,
            persistedSnapshot: snapshot
        )
        for attachment in message.attachmentsArray {
            attachment.message = nil
        }
        viewContext.delete(message)
        finalizeOptimisticFailureCleanup(conversationCleanup, restoreRollupFields: true)
    }

    @MainActor
    private func saveOptimisticFailureCleanup() {
        do {
            if viewContext.hasChanges {
                try viewContext.save()
            }
        } catch {
            Log.error("Failed to save optimistic failure cleanup", category: .message, error: error)
        }
    }

    @MainActor
    private func requeueComposerAttachments(
        _ attachments: [Attachment],
        detachedFromMessageID messageID: String
    ) {
        for attachment in attachments
            where attachment.managedObjectContext != nil && !attachment.isDeleted {
            if attachment.message?.id == messageID {
                attachment.message = nil
            }
            attachment.state = .queued
        }
    }

    /// Handles optimistic message cleanup after a send failure.
    ///
    /// Messages with local attachments are retained and marked failed so the bubble
    /// can show an inline "Send failed" indicator. Messages without local attachments
    /// are removed to avoid leaving an unsent bubble that appears delivered.
    @MainActor
    func handleFailedOptimisticMessage(_ message: Message) {
        let optimisticMessageID = message.id
        let persistedSnapshot = fetchOptimisticSendMutationSnapshot(messageID: optimisticMessageID)
        let localAttachments = message.attachmentsArray.filter(\.isLocalAttachment)
        guard !localAttachments.isEmpty else {
            deleteOptimisticMessage(message)
            return
        }

        let conversationCleanup = OptimisticFailureConversationCleanup(
            message: message,
            persistedSnapshot: persistedSnapshot
        )
        for attachment in localAttachments {
            attachment.state = .failed
        }
        finalizeOptimisticFailureCleanup(conversationCleanup, restoreRollupFields: false)
        deleteOptimisticSendMutationRecord(messageID: optimisticMessageID)
        saveOptimisticFailureCleanup()
    }

    @MainActor
    func handleFailedOptimisticMessage(
        byID messageID: String,
        fallbackAttachmentReferences: [LocalAttachmentReference]
    ) {
        if let message = fetchMessageSync(byID: messageID) {
            handleFailedOptimisticMessage(message)
            return
        }

        restoreConversationStateForMissingOptimisticMessage(messageID: messageID)

        let fallbackAttachments = resolveAttachments(from: fallbackAttachmentReferences)
        guard !fallbackAttachments.isEmpty else { return }
        markAttachmentsAsFailed(fallbackAttachments)
    }

    @MainActor
    private func finalizeOptimisticFailureCleanup(
        _ cleanup: OptimisticFailureConversationCleanup?,
        restoreRollupFields: Bool
    ) {
        Self.finalizeOptimisticFailureCleanup(
            cleanup, restoreRollupFields: restoreRollupFields,
            in: viewContext, myEmail: authSession.userEmail ?? ""
        )
    }

    /// Must run on the supplied context's queue.
    private static func finalizeOptimisticFailureCleanup(
        _ cleanup: OptimisticFailureConversationCleanup?,
        restoreRollupFields: Bool,
        in context: NSManagedObjectContext,
        myEmail: String
    ) {
        guard let cleanup,
              let conversation = cleanup.conversation,
              conversation.managedObjectContext != nil else {
            return
        }

        context.processPendingChanges()

        guard !conversation.isDeleted else { return }

        let remainingMessages = conversation.messages?.filter { !$0.isDeleted } ?? []
        if remainingMessages.isEmpty {
            let draftRequest = NSFetchRequest<ChatReplyDraft>(entityName: "ChatReplyDraft")
            draftRequest.predicate = NSPredicate(format: "conversationId == %@", conversation.id as CVarArg)
            draftRequest.fetchLimit = 1
            do {
                if try context.count(for: draftRequest) > 0 {
                    // A separate reply draft still owns this conversation's
                    // list entry after the failed forward moves elsewhere.
                    ConversationRollupUpdater().updateRollups(for: conversation, myEmail: myEmail)
                    return
                }
            } catch {
                Log.error("Failed to check saved draft before send cleanup", category: .coreData, error: error)
                return
            }
        }
        if cleanup.wasInserted && remainingMessages.isEmpty {
            context.delete(conversation)
            return
        }

        // Before the recompute, which re-derives archive state.
        let archiveStateIsOptimisticOnly = cleanup.archiveStateIsOptimisticOnly()
        ConversationRollupUpdater().updateRollups(
            for: conversation,
            myEmail: myEmail
        )

        let hasSupersedingMessage = cleanup.hasRemainingMessageSupersedingOptimisticMessage(remainingMessages)
        cleanup.restorePreOptimisticConversationStateIfNeeded(
            restoreRollupFields: restoreRollupFields
                && !hasSupersedingMessage
                && !Self.remainingMessagesDetermineRollup(remainingMessages),
            restoreArchiveState: !hasSupersedingMessage && archiveStateIsOptimisticOnly
        )
    }

    /// Finds or creates a conversation for the optimistic send path without forcing
    /// an immediate save on the main context.
    @MainActor
    func findOrCreateOptimisticConversation(
        participantHash: String,
        recipients: [String],
        myAliases: Set<String>,
        initialLastMessageDate: Date,
        in context: NSManagedObjectContext
    ) throws -> Conversation {
        let request = Conversation.fetchRequest()
        request.predicate = NSPredicate(format: "participantHash == %@", participantHash)
        request.fetchBatchSize = 10
        request.includesPendingChanges = true

        let matchingConversations: [Conversation]
        do {
            matchingConversations = try context.fetch(request)
        } catch {
            Log.error("Failed to fetch optimistic conversation for participantHash", category: .coreData, error: error)
            throw SendError.conversationNotFound
        }

        let routingPolicy = ConversationRoutingPolicy()
        if let existingConversation = routingPolicy.selectParticipantHashConversation(
            from: matchingConversations,
            reactivateArchivedIfNeeded: true
        ) {
            routingPolicy.reactivateArchivedConversationIfNeeded(
                existingConversation,
                shouldReactivate: true
            )
            existingConversation.displayName = optimisticConversationDisplayName(for: recipients)
            return existingConversation
        }

        // Build the creation identity through the same recipient-list pipeline
        // that produced the lookup hash — deriving it from synthetic To headers
        // would let the created conversation's hash diverge from the hash the
        // fetch above just missed on.
        let setIdentity = makeRecipientParticipantSetIdentity(recipients: recipients, myAliases: myAliases)
            ?? makeParticipantSetIdentity(normalizedEmails: [], myAliases: myAliases)
        let conversation = try ConversationFactory.create(
            for: makeConversationIdentity(from: setIdentity),
            initialLastMessageDate: initialLastMessageDate,
            in: context
        )

        // Update display name for sent messages
        conversation.displayName = optimisticConversationDisplayName(for: recipients)

        return conversation
    }

    @MainActor
    private func optimisticConversationDisplayName(for recipients: [String]) -> String {
        let myEmailKey = EmailNormalizer.normalize(authSession.userEmail ?? "")
        let nonSelfRecipients = recipients.filter { recipient in
            EmailNormalizer.normalize(recipient) != myEmailKey
        }
        return PersonDisplayNameResolver.conversationDisplayName(
            realNames: [],
            totalParticipantCount: nonSelfRecipients.count,
            fallback: nil,
            participantEmails: nonSelfRecipients
        )
    }

    @MainActor
    private func createOptimisticMessageParticipants(
        recipients: [String],
        senderEmail: String?,
        senderName: String?,
        for message: Message
    ) throws -> [MessageParticipant] {
        message.rawToHeader = recipients.map(MimeBuilder.sanitizeHeaderValue).joined(separator: ", ")
        message.rawCcHeader = ""
        var participants: [MessageParticipant] = []
        if let senderEmail {
            let fromHeader = MimeBuilder.formatFromHeader(
                email: senderEmail,
                name: senderName
            )
            guard let participant = try MessageParticipantFactory.create(
                from: fromHeader,
                kind: .from,
                for: message,
                in: viewContext
            ) else {
                throw SendError.optimisticCreationFailed
            }
            participants.append(participant)
        }

        for recipient in recipients {
            guard let participant = try MessageParticipantFactory.create(
                from: recipient,
                kind: .to,
                for: message,
                in: viewContext
            ) else {
                throw SendError.optimisticCreationFailed
            }
            participants.append(participant)
        }
        return participants
    }

    @MainActor
    private func optimisticGraphObjects(
        conversation: Conversation,
        message: Message,
        attachments: [Attachment],
        messageParticipants: [MessageParticipant]
    ) -> [NSManagedObject] {
        var objects: [NSManagedObject] = [conversation, message]
        objects.append(contentsOf: attachments)

        if let participants = conversation.participants {
            objects.append(contentsOf: participants)
            objects.append(contentsOf: participants.compactMap(\.person))
        }
        objects.append(contentsOf: messageParticipants)
        objects.append(contentsOf: messageParticipants.compactMap(\.person))

        var seen = Set<ObjectIdentifier>()
        return objects.filter {
            $0.managedObjectContext === viewContext && seen.insert(ObjectIdentifier($0)).inserted
        }
    }

    @MainActor
    private func assignPermanentObjectIDsIfNeeded(
        for objects: [NSManagedObject],
        in context: NSManagedObjectContext
    ) throws {
        let temporaryObjects = objects.filter { $0.objectID.isTemporaryID }
        guard !temporaryObjects.isEmpty else { return }

        try context.obtainPermanentIDs(for: temporaryObjects)
    }

    private func makeOptimisticParticipantHash(from recipients: [String], myAliases: Set<String>) -> String {
        let identity = makeRecipientParticipantSetIdentity(recipients: recipients, myAliases: myAliases)
            ?? makeParticipantSetIdentity(normalizedEmails: [], myAliases: myAliases)
        return identity.participantHash
    }

    @MainActor
    private func resolveAttachments(
        from contexts: [OutboundMessageRequest.AttachmentContext]
    ) -> [Attachment] {
        resolveAttachments(
            from: contexts.map(\.localAttachmentReference)
        )
    }

    @MainActor
    private func resolveAttachments(from references: [LocalAttachmentReference]) -> [Attachment] {
        references.compactMap { reference in
            guard let objectID = reference.resolveObjectID(in: viewContext) else { return nil }
            return try? viewContext.existingObject(with: objectID) as? Attachment
        }
    }

    @MainActor
    @discardableResult
    func reconcileAbandonedOptimisticSendMutations() -> Bool {
        let snapshots = fetchAllOptimisticSendMutationRecords()
            .map(OptimisticSendMutationSnapshot.init(record:))
        guard !snapshots.isEmpty else { return false }

        Log.info("Reconciling \(snapshots.count) abandoned optimistic send mutation(s)", category: .message)
        for snapshot in snapshots {
            if snapshot.hasInFlightRemoteSend {
                do {
                    try recordAmbiguousRemoteSend(
                        optimisticMessageID: snapshot.optimisticMessageID
                    )
                } catch {
                    Log.error(
                        "Failed to preserve cold in-flight send as delivery-unknown \(hashed: snapshot.optimisticMessageID)",
                        category: .message,
                        error: error
                    )
                }
                markRetainedOptimisticAttachments(
                    messageID: snapshot.optimisticMessageID,
                    state: .uploaded
                )
                Log.warning(
                    "Retaining interrupted in-flight send \(hashed: snapshot.optimisticMessageID) to avoid a duplicate retry",
                    category: .message
                )
            } else if snapshot.hasAmbiguousRemoteSend {
                markRetainedOptimisticAttachments(
                    messageID: snapshot.optimisticMessageID,
                    state: .uploaded
                )
                Log.warning(
                    "Retaining ambiguous optimistic send \(hashed: snapshot.optimisticMessageID) to avoid a duplicate retry",
                    category: .message
                )
            } else if snapshot.hasDefiniteRemoteFailure {
                retainDefinitelyUnsentOptimisticMessage(
                    byID: snapshot.optimisticMessageID,
                    fallbackAttachmentReferences: []
                )
            } else if let remoteCommittedResult = snapshot.remoteCommittedResult {
                do {
                    try reconcileRemoteCommittedSend(
                        optimisticMessageID: snapshot.optimisticMessageID,
                        result: remoteCommittedResult
                    )
                } catch {
                    Log.error(
                        "Failed to reconcile remote committed optimistic send \(hashed: snapshot.optimisticMessageID)",
                        category: .message,
                        error: error
                    )
                }
            } else if let optimisticMessage = fetchMessageSync(
                byID: snapshot.optimisticMessageID
            ) {
                let hasCurrentDeterministicIdentity = optimisticMessage.messageIdValue.flatMap {
                    MimeBuilder.optimisticMessageID(from: $0)
                } == snapshot.optimisticMessageID

                guard !hasCurrentDeterministicIdentity else {
                    retainDefinitelyUnsentOptimisticMessage(
                        byID: snapshot.optimisticMessageID,
                        fallbackAttachmentReferences: []
                    )
                    continue
                }

                // Before the durable admission barrier existed, a mutation
                // record could still have nil remote fields after Gmail had
                // admitted the request. Missing/non-deterministic Message-ID is
                // the upgrade discriminator: preserve it as delivery-unknown
                // and never auto-retry it.
                do {
                    try recordAmbiguousRemoteSend(
                        optimisticMessageID: snapshot.optimisticMessageID
                    )
                } catch {
                    Log.error(
                        "Failed to preserve legacy optimistic send as delivery-unknown \(hashed: snapshot.optimisticMessageID)",
                        category: .message,
                        error: error
                    )
                }
                markRetainedOptimisticAttachments(
                    messageID: snapshot.optimisticMessageID,
                    state: .uploaded
                )
                Log.warning(
                    "Retaining legacy optimistic send \(hashed: snapshot.optimisticMessageID) as delivery-unknown to avoid a duplicate retry",
                    category: .message
                )
            } else {
                // There is no authored graph to retain. Reuse the definite
                // cleanup path to restore conversation rollups and consume the
                // orphaned mutation record.
                retainDefinitelyUnsentOptimisticMessage(
                    byID: snapshot.optimisticMessageID,
                    fallbackAttachmentReferences: []
                )
            }
        }
        return true
    }

    @MainActor
    private func persistOptimisticSendMutationAndGraph(
        _ snapshot: OptimisticSendMutationSnapshot,
        replyMetadata: OutboundMessageRequest.ReplyMetadata?,
        forwardEnvelope: StoredForwardEnvelope?,
        composeDraft: ComposeDraftHandOff?
    ) throws {
        let composeDraftStore = ComposeDraftStore(context: viewContext)
        let originalComposeDraft = try composeDraft.flatMap { try composeDraftStore.fetch(draftID: $0.draftID) }
        let originalComposeDraftData = originalComposeDraft?.data
        let originalComposeDraftForwardData = originalComposeDraft?.forwardData
        let originalComposeDraftAttachments = originalComposeDraft?.attachments ?? []
        let draftStore = ChatReplyDraftStore(context: viewContext)
        let originalDraft: ChatReplyDraft?
        if replyMetadata != nil, let conversationID = snapshot.conversationID {
            originalDraft = try draftStore.fetch(conversationID: conversationID)
        } else {
            originalDraft = nil
        }
        let originalDraftData = originalDraft?.data
        let originalDraftAttachments = originalDraft?.attachments ?? []
        let record = fetchOptimisticSendMutationRecords(
            messageID: snapshot.optimisticMessageID
        ).first ?? OutboundSendMutationRecord(context: viewContext)
        snapshot.apply(to: record)
        do {
            // A compose sheet's stored draft goes in this same save: a crash leaves the
            // draft or the send, never both (outbound-and-actions#5). Removed, never at
            // admission, and written back only by a rollback to the composer.
            if let composeDraft {
                try composeDraftStore.remove(draftID: composeDraft.draftID)
            }
            if let forwardEnvelope {
                record.replyEnvelopeData = try forwardEnvelope.encoded()
            } else if let replyMetadata {
                record.replyEnvelopeData = try JSONEncoder().encode(StoredReplyEnvelope(replyMetadata))
                if let conversationID = snapshot.conversationID {
                    try draftStore.remove(conversationID: conversationID)
                }
            }

            if viewContext.hasChanges {
                try AppSignposts.measure("OptimisticSendGraphSave") { try viewContext.save() }
            }
            if let composeDraft {
                composeDraftsAwaitingAdmission[snapshot.optimisticMessageID] = composeDraft
            }
        } catch {
            // The caller rolls back the new message, but a failed save leaves
            // the consumed draft pending deletion. Restore its ownership too,
            // so a later unrelated save cannot erase the user's durable draft.
            if let originalComposeDraft, originalComposeDraft.isDeleted, let composeDraft {
                let restored = UnsentComposeDraft(context: viewContext)
                restored.id = composeDraft.draftID
                restored.data = originalComposeDraftData
                // A Forward's draft without it is not opened again (`ComposeDraftStore.loadNewest`).
                restored.forwardData = originalComposeDraftForwardData
                restored.updatedAt = Date()
                restored.attachments = originalComposeDraftAttachments
            }
            if let originalDraft, originalDraft.isDeleted {
                let restoredDraft = ChatReplyDraft(context: viewContext)
                restoredDraft.conversationId = originalDraft.conversationId
                restoredDraft.data = originalDraftData
                restoredDraft.attachments = originalDraftAttachments
            }
            throw error
        }
    }

    @MainActor
    private func markRetainedOptimisticAttachments(
        messageID: String,
        state: Attachment.State
    ) {
        guard let message = fetchMessageSync(byID: messageID) else { return }
        let localAttachments = message.attachmentsArray.filter(\.isLocalAttachment)
        guard !localAttachments.isEmpty else { return }

        for attachment in localAttachments {
            attachment.state = state
        }
        saveOptimisticFailureCleanup()
    }

    @MainActor
    private func fetchOptimisticSendMutationSnapshot(messageID: String) -> OptimisticSendMutationSnapshot? {
        fetchOptimisticSendMutationRecords(messageID: messageID).first.map(OptimisticSendMutationSnapshot.init(record:))
    }

    @MainActor
    private func fetchFreshOptimisticSendMutationSnapshot(messageID: String) -> OptimisticSendMutationSnapshot? {
        guard let coordinator = viewContext.persistentStoreCoordinator else {
            return nil
        }

        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy

        var snapshot: OptimisticSendMutationSnapshot?
        context.performAndWait {
            snapshot = Self.fetchOptimisticSendMutationRecords(
                messageID: messageID,
                in: context
            ).first.map(OptimisticSendMutationSnapshot.init(record:))
        }
        return snapshot
    }

    @MainActor
    private func fetchOptimisticSendMutationRecords(messageID: String) -> [OutboundSendMutationRecord] {
        Self.fetchOptimisticSendMutationRecords(messageID: messageID, in: viewContext)
    }

    private static func fetchOptimisticSendMutationRecords(
        messageID: String,
        in context: NSManagedObjectContext
    ) -> [OutboundSendMutationRecord] {
        let request = OutboundSendMutationRecord.fetchRequest()
        request.predicate = NSPredicate(format: "id == %@", messageID)
        request.includesPendingChanges = true

        do {
            return try context.fetch(request)
        } catch {
            Log.error("Failed to fetch optimistic send mutation record", category: .message, error: error)
            return []
        }
    }

    @MainActor
    private func fetchAllOptimisticSendMutationRecords() -> [OutboundSendMutationRecord] {
        let request = OutboundSendMutationRecord.fetchRequest()
        request.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: true)]
        request.includesPendingChanges = true

        do {
            return try viewContext.fetch(request)
        } catch {
            Log.error("Failed to fetch optimistic send mutation records", category: .message, error: error)
            return []
        }
    }

    @MainActor
    private func deleteOptimisticSendMutationRecord(messageID: String) {
        for record in fetchOptimisticSendMutationRecords(messageID: messageID) {
            viewContext.delete(record)
        }
    }

    @MainActor
    private func deleteOptimisticSendMutationRecordAndSave(messageID: String) throws {
        deleteOptimisticSendMutationRecord(messageID: messageID)
        if viewContext.hasChanges {
            try viewContext.save()
        }
    }

    @MainActor
    private func restoreConversationStateForMissingOptimisticMessage(messageID: String) {
        guard let snapshot = fetchOptimisticSendMutationSnapshot(messageID: messageID) else {
            return
        }

        defer {
            deleteOptimisticSendMutationRecord(messageID: messageID)
            saveOptimisticFailureCleanup()
        }

        guard let conversation = resolveConversation(for: snapshot),
              conversation.managedObjectContext != nil,
              !conversation.isDeleted else {
            return
        }

        viewContext.processPendingChanges()

        let remainingMessages = conversation.messages?.filter { !$0.isDeleted } ?? []
        if snapshot.newlyInsertedConversation && remainingMessages.isEmpty {
            viewContext.delete(conversation)
            return
        }

        // Before the recompute, which re-derives archive state.
        let archiveStateIsOptimisticOnly = snapshot.archiveStateIsOptimisticOnly(of: conversation)
        ConversationRollupUpdater().updateRollups(
            for: conversation,
            myEmail: authSession.userEmail ?? ""
        )
        let hasSupersedingMessage = remainingMessages.contains {
            $0.internalDate > snapshot.createdAt
        }
        snapshot.restoreConversationState(
            conversation,
            restoreRollupFields: !hasSupersedingMessage
                && !Self.remainingMessagesDetermineRollup(remainingMessages),
            restoreArchiveState: !hasSupersedingMessage && archiveStateIsOptimisticOnly
        )
    }

    /// Whether the rollup recompute that just ran derived `lastMessageDate`
    /// and `snippet` from a remaining visible message.
    ///
    /// The pre-send snapshot used to overwrite that recompute whenever no
    /// remaining message was newer than the optimistic one. A message that
    /// sync persisted during a slow preflight carries Gmail's earlier
    /// `internalDate`, so it never counted as newer: the conversation list
    /// went back to the pre-send snippet and time, hiding the message that
    /// had just arrived. The snapshot now only fills in when the recompute
    /// had nothing to derive from (it leaves the optimistic values in place
    /// when a saved draft keeps an otherwise empty conversation listed).
    /// Archive state keeps its own superseding-message rule.
    private static func remainingMessagesDetermineRollup<Messages: Sequence>(
        _ remainingMessages: Messages
    ) -> Bool where Messages.Element == Message {
        ConversationRollupSnapshot.make(from: Set(remainingMessages)).lastMessageDate != nil
    }

    @MainActor
    private func resolveConversation(for snapshot: OptimisticSendMutationSnapshot) -> Conversation? {
        if let conversationURI = snapshot.conversationURI,
           let url = URL(string: conversationURI),
           let coordinator = viewContext.persistentStoreCoordinator,
           let objectID = coordinator.managedObjectID(forURIRepresentation: url),
           let conversation = try? viewContext.existingObject(with: objectID) as? Conversation {
            return conversation
        }

        guard let conversationID = snapshot.conversationID else {
            return nil
        }

        let request = Conversation.fetchRequest()
        request.predicate = NSPredicate(format: "id == %@", conversationID as CVarArg)
        request.fetchLimit = 1
        request.includesPendingChanges = true

        do {
            return try viewContext.fetch(request).first
        } catch {
            Log.error("Failed to resolve optimistic send conversation", category: .message, error: error)
            return nil
        }
    }

    @MainActor
    private func resolveAnchoredListConversation(
        for snapshot: OptimisticSendMutationSnapshot
    ) -> (conversation: Conversation, listId: String)? {
        guard !snapshot.newlyInsertedConversation,
              let recordedConversation = resolveConversation(for: snapshot),
              recordedConversation.managedObjectContext != nil,
              !recordedConversation.isDeleted,
              recordedConversation.conversationType == .list,
              let listId = recordedConversation.listId,
              !listId.isEmpty else {
            return nil
        }

        let conversation: Conversation
        if recordedConversation.isRetainedDrainedShell {
            guard let replacement = recoverableListConversation(
                listId: listId,
                excluding: recordedConversation.objectID
            ) else {
                return nil
            }
            conversation = replacement
        } else {
            conversation = recordedConversation
        }

        return (conversation, listId)
    }

    @MainActor
    private func recoverableListConversation(
        listId: String,
        excluding excludedObjectID: NSManagedObjectID
    ) -> Conversation? {
        let request = Conversation.fetchRequest()
        request.predicate = NSPredicate(
            format: "listId == %@ AND SELF != %@",
            listId,
            excludedObjectID
        )
        request.includesPendingChanges = true

        guard let conversations = try? viewContext.fetch(request) else {
            return nil
        }
        let candidates = conversations.filter {
            !$0.isDeleted &&
                !$0.isRetainedDrainedShell &&
                $0.conversationType == .list
        }
        return ConversationRoutingPolicy().selectParticipantHashConversation(
            from: candidates,
            reactivateArchivedIfNeeded: true
        )
    }

    @MainActor
    private func rehomeRemoteCommittedMessage(
        _ message: Message,
        to conversation: Conversation,
        listId: String
    ) {
        let source = message.conversation
        guard source?.objectID != conversation.objectID || message.listId != listId else {
            return
        }

        message.conversation = conversation
        message.listId = listId
        viewContext.processPendingChanges()

        let rollupUpdater = ConversationRollupUpdater()
        if let source, source != conversation {
            let sourceWillBeEmpty =
                source.mutableSetValue(forKey: "messages").count == 0
            if sourceWillBeEmpty {
                conversation.pinned = conversation.pinned || source.pinned
                conversation.muted = conversation.muted || source.muted
            }
            rollupUpdater.updateRollups(
                for: source,
                myEmail: authSession.userEmail ?? ""
            )
        }
        rollupUpdater.updateRollups(
            for: conversation,
            myEmail: authSession.userEmail ?? ""
        )
    }
}

/// Managed-object access in these helpers stays on the caller's context queue.
/// Where an optimistic send looks for its conversation
/// (`GmailSendService.resolveOptimisticSendAnchor`).
private struct OptimisticSendAnchor: Sendable {
    enum Target: Sendable {
        /// A reply from an open chat: that chat's conversation.
        case existingConversation(NSManagedObjectID)
        /// Any other send: the conversation with this participant hash,
        /// found or created. The aliases are the ones the hash was made
        /// with.
        case participantHash(String, myAliases: Set<String>)
    }

    let target: Target
    /// The stored conversations the send can end up anchored to. The send
    /// takes their turns before it reads any of them.
    let storedConversationIDs: Set<NSManagedObjectID>
}

struct OptimisticSendMutationSnapshot {
    let optimisticMessageID: String
    let conversationID: UUID?
    let conversationURI: String?
    let createdAt: Date
    var archivedAt: Date?
    var hidden: Bool
    let displayName: String?
    let lastMessageDate: Date?
    let snippet: String?
    let newlyInsertedConversation: Bool
    /// The record's two remote columns, copied off it and written back as
    /// they were: the state is read from them (`OutboundSendRecordState`).
    let remoteSendColumns: OutboundSendRecordColumns

    var hasInFlightRemoteSend: Bool {
        remoteSendColumns.state == .inFlight
    }

    var hasAmbiguousRemoteSend: Bool {
        remoteSendColumns.state == .ambiguous
    }

    var hasDefiniteRemoteFailure: Bool {
        remoteSendColumns.state == .notSent
    }

    var remoteCommittedResult: GmailSendService.SendResult? {
        remoteSendColumns.state.committedResult
    }

    /// `createdAt` is the send's stamp (`OptimisticSendStampPolicy`), the date its message
    /// carries: a rollback compares it with the remaining messages' Gmail dates.
    init(optimisticMessageID: String, conversation: Conversation, createdAt: Date) {
        let newlyInsertedConversation = conversation.isInserted
        let committedValues: [String: Any] = newlyInsertedConversation
            ? [:]
            : conversation.committedValues(
                forKeys: ["archivedAt", "hidden", "displayName", "lastMessageDate", "snippet"]
            )

        self.optimisticMessageID = optimisticMessageID
        self.conversationID = conversation.id
        self.conversationURI = conversation.objectID.uriRepresentation().absoluteString
        self.createdAt = createdAt
        self.archivedAt = Self.dateValue(from: committedValues["archivedAt"])
        self.hidden = newlyInsertedConversation
            ? false
            : Self.boolValue(from: committedValues["hidden"], defaultValue: conversation.hidden)
        self.displayName = Self.stringValue(from: committedValues["displayName"])
        self.lastMessageDate = Self.dateValue(from: committedValues["lastMessageDate"])
        self.snippet = Self.stringValue(from: committedValues["snippet"])
        self.newlyInsertedConversation = newlyInsertedConversation
        self.remoteSendColumns = .preAdmission
    }

    init(record: OutboundSendMutationRecord) {
        self.optimisticMessageID = record.id
        self.conversationID = record.conversationId
        self.conversationURI = record.conversationURI
        self.createdAt = record.createdAt
        self.archivedAt = record.archivedAt
        self.hidden = record.hidden
        self.displayName = record.displayName
        self.lastMessageDate = record.lastMessageDate
        self.snippet = record.snippet
        self.newlyInsertedConversation = record.newlyInsertedConversation
        self.remoteSendColumns = OutboundSendRecordColumns(record: record)
    }

    func apply(to record: OutboundSendMutationRecord) {
        record.id = optimisticMessageID
        record.conversationId = conversationID
        record.conversationURI = conversationURI
        record.createdAt = createdAt
        applyConversationState(to: record)
        remoteSendColumns.write(to: record)
    }

    func applyConversationState(
        to record: OutboundSendMutationRecord,
        preservingNewerArchive: Bool = false
    ) {
        if !preservingNewerArchive || record.archivedAt == nil || record.archivedAt == archivedAt {
            record.archivedAt = archivedAt
            record.hidden = hidden
        }
        record.displayName = displayName
        record.lastMessageDate = lastMessageDate
        record.snippet = snippet
        record.newlyInsertedConversation = newlyInsertedConversation
    }

    /// Whether the conversation's archive state is one the optimistic insert
    /// can have left: unchanged from this pre-send snapshot, or reactivated
    /// (`archivedAt = nil`, `hidden = false`, see
    /// `findOrCreateOptimisticConversation`). Read it before the rollback's
    /// rollup recompute, which re-derives archive state itself.
    ///
    /// Anything else was changed by someone else during preflight. The chat
    /// composer releases at optimistic persistence, so the user can archive
    /// the chat (its menu, or the list) before a later rollback runs, and
    /// writing the pre-send state back unarchived it again. Their change wins.
    func archiveStateIsOptimisticOnly(of conversation: Conversation) -> Bool {
        (conversation.archivedAt == nil && !conversation.hidden) ||
            (conversation.archivedAt == archivedAt && conversation.hidden == hidden)
    }

    func restoreConversationState(
        _ conversation: Conversation,
        restoreRollupFields: Bool,
        restoreArchiveState: Bool
    ) {
        guard !newlyInsertedConversation else { return }

        conversation.displayName = displayName

        if restoreRollupFields {
            conversation.lastMessageDate = lastMessageDate
            conversation.snippet = snippet
        }

        guard restoreArchiveState, !conversation.hasInbox else { return }

        conversation.archivedAt = archivedAt
        conversation.hidden = hidden
    }

    private static func dateValue(from value: Any?) -> Date? {
        value as? Date
    }

    private static func stringValue(from value: Any?) -> String? {
        value as? String
    }

    private static func boolValue(from value: Any?, defaultValue: Bool) -> Bool {
        if let bool = value as? Bool {
            return bool
        }
        if let number = value as? NSNumber {
            return number.boolValue
        }
        return defaultValue
    }
}

private struct OptimisticFailureConversationCleanup {
    let conversation: Conversation?
    let wasInserted: Bool
    private let optimisticMessageDate: Date
    private let optimisticMessageObjectID: NSManagedObjectID
    private let rollbackSnapshot: OptimisticSendMutationSnapshot?

    init(
        message: Message,
        persistedSnapshot: OptimisticSendMutationSnapshot?
    ) {
        guard let conversation = message.conversation else {
            self.conversation = nil
            self.wasInserted = false
            self.optimisticMessageDate = message.internalDate
            self.optimisticMessageObjectID = message.objectID
            self.rollbackSnapshot = nil
            return
        }

        self.conversation = conversation
        self.wasInserted = persistedSnapshot?.newlyInsertedConversation ?? conversation.isInserted
        self.optimisticMessageDate = message.internalDate
        self.optimisticMessageObjectID = message.objectID
        self.rollbackSnapshot = persistedSnapshot
            ?? OptimisticSendMutationSnapshot(
                optimisticMessageID: message.id,
                conversation: conversation,
                createdAt: message.internalDate
            )
    }

    func hasRemainingMessageSupersedingOptimisticMessage(_ messages: [Message]) -> Bool {
        messages.contains { message in
            message.objectID != optimisticMessageObjectID
                && message.internalDate > optimisticMessageDate
        }
    }

    /// See `OptimisticSendMutationSnapshot.archiveStateIsOptimisticOnly`.
    func archiveStateIsOptimisticOnly() -> Bool {
        guard let conversation, let rollbackSnapshot else { return true }
        return rollbackSnapshot.archiveStateIsOptimisticOnly(of: conversation)
    }

    func restorePreOptimisticConversationStateIfNeeded(
        restoreRollupFields: Bool,
        restoreArchiveState: Bool
    ) {
        guard let conversation else { return }
        rollbackSnapshot?.restoreConversationState(
            conversation,
            restoreRollupFields: restoreRollupFields,
            restoreArchiveState: restoreArchiveState
        )
    }
}

/// What `recordRemoteSendState` writes into a record: a local marker, or
/// Gmail's answer.
private enum RemoteSendStateWrite {
    case marker(OutboundSendRecordState.Marker)
    case committed(GmailSendService.SendResult)
}
