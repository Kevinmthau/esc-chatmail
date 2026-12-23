import Foundation
import CoreData

// MARK: - Helper Methods

extension MessagePersister {
    /// Stamps `message`'s rich-content verdict from the state this call leaves
    /// stored, in the same context save as the row itself, so a row is never
    /// committed with a verdict that describes other inputs. Call it only once
    /// `isFromMe`, `bodyText`, `snippet`, `bodyStorageURI` and the sender
    /// (`senderName`, `senderEmail`) are final.
    ///
    /// The verdict is `RichContentVerdictResolver`'s, the same rule the bubble
    /// loader evaluates, over the same stored inputs. Evaluating anything else
    /// here (the untrimmed part, the incoming fields before preservation) is how
    /// a stored verdict and the load come to disagree, and a disagreement shows
    /// as a text bubble swapping to a card after mount.
    ///
    /// - Parameters:
    ///   - savedHTML: the string this call's `saveHTML` wrote successfully, or
    ///     nil when it saved nothing (no incoming HTML, or a failed write). Only
    ///     a successful save vouches for the in-hand string; otherwise whatever
    ///     file is already stored is read back through the handler.
    ///   - prerun: the classifier's answer from the preparation phase, reused
    ///     only for the exact string it was computed on. With none, or a
    ///     different string, the classifier runs here, on the sync context's
    ///     queue in the sequential persistence phase. In production that is
    ///     the rare re-stamp from disk: a failed save, or a refetch that
    ///     brought no HTML for a row that has a stored file.
    nonisolated func stampRichContentVerdict(
        on message: Message,
        savedHTML: String?,
        prerun: RichContentPrerun?,
        htmlContentHandler: HTMLContentHandler
    ) {
        // An evaluation that could not read the stored state stamps unknown,
        // not the previous value: this call changed the inputs, so a verdict
        // kept from before them would be rendered as known.
        let inputs = message.richContentVerdictInputs
        message.storedRichContentVerdict = RichContentVerdictResolver.verdict(
            for: inputs,
            storedHTML: savedHTML.map { .justSaved($0) } ?? .readThroughHandler,
            handler: htmlContentHandler,
            classify: { html in
                if let prerun, prerun.html == html {
                    return prerun.isRich
                }
                return RichContentClassifier.hasGenuineRichContentAfterCleanup(html, sender: inputs.sender)
            }
        )
    }

    func remoteCommittedSendMutationResolutions(
        for remoteMessageIDs: Set<String>,
        sentMessageIDsByRemoteID: [String: String],
        in context: NSManagedObjectContext
    ) async throws -> [String: RemoteCommittedSendMutationResolution] {
        guard !remoteMessageIDs.isEmpty else { return [:] }

        return try await context.perform {
            let request = OutboundSendMutationRecord.fetchRequest()
            var predicates: [NSPredicate] = [
                OutboundSendRecordState.predicate(committedToAnyOf: Array(remoteMessageIDs))
            ]
            let candidateOptimisticIDs = Set(
                sentMessageIDsByRemoteID.values.compactMap(
                    MimeBuilder.optimisticMessageID(from:)
                )
            )
            if !candidateOptimisticIDs.isEmpty {
                predicates.append(
                    NSCompoundPredicate(andPredicateWithSubpredicates: [
                        // Every marker, whatever the thread column holds.
                        OutboundSendRecordState.predicate(
                            messageIDColumnHoldsAnyOf: OutboundSendRecordState.Marker.allCases
                        ),
                        NSPredicate(
                            format: "id IN %@",
                            Array(candidateOptimisticIDs)
                        )
                    ])
                )
            }
            request.predicate = NSCompoundPredicate(
                orPredicateWithSubpredicates: predicates
            )
            request.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: true)]
            request.includesPendingChanges = true

            let records = try context.fetch(request)

            var recordsByRemoteMessageID = Dictionary(grouping: records.filter {
                $0.localMarker == nil
            }) {
                $0.remoteCommittedGmailMessageID ?? ""
            }

            let remoteIDsByRFCMessageID = Dictionary(
                grouping: sentMessageIDsByRemoteID.keys,
                by: { sentMessageIDsByRemoteID[$0] ?? "" }
            )
            for record in records
                where record.localMarker != nil {
                let expectedMessageID = MimeBuilder.messageId(
                    forOptimisticMessageID: record.id
                )
                for remoteMessageID in remoteIDsByRFCMessageID[expectedMessageID] ?? [] {
                    recordsByRemoteMessageID[remoteMessageID, default: []].append(record)
                }
            }

            let matchedOptimisticIDs = Set(
                recordsByRemoteMessageID.values.flatMap { $0.map(\.id) }
            )
            let optimisticMessagesByID: [String: Message]
            if matchedOptimisticIDs.isEmpty {
                optimisticMessagesByID = [:]
            } else {
                let messageRequest = Message.fetchRequest()
                messageRequest.predicate = NSPredicate(
                    format: "id IN %@",
                    Array(matchedOptimisticIDs)
                )
                messageRequest.relationshipKeyPathsForPrefetching = ["conversation"]
                messageRequest.includesPendingChanges = true
                let optimisticMessages = try context.fetch(messageRequest)
                var messagesByID: [String: Message] = [:]
                for message in optimisticMessages where messagesByID[message.id] == nil {
                    messagesByID[message.id] = message
                }
                optimisticMessagesByID = messagesByID
            }
            var resolutions: [String: RemoteCommittedSendMutationResolution] = [:]
            resolutions.reserveCapacity(recordsByRemoteMessageID.count)

            for (remoteMessageID, matchingRecords) in recordsByRemoteMessageID
                where !remoteMessageID.isEmpty {
                var anchoredListConversationObjectID: NSManagedObjectID?
                var anchoredListId: String?
                var hasUnresolvedExistingAnchor = false

                for record in matchingRecords where !record.newlyInsertedConversation {
                    guard let conversation = Self.resolveMutationConversation(
                        uriString: record.conversationURI,
                        id: record.conversationId,
                        in: context
                    ) else {
                        hasUnresolvedExistingAnchor = true
                        continue
                    }

                    guard conversation.conversationType == .list,
                          let listId = conversation.listId,
                          !listId.isEmpty else {
                        continue
                    }

                    let routingConversation: Conversation
                    if conversation.isRetainedDrainedShell {
                        guard let replacement = Self.recoverableListConversation(
                            listId: listId,
                            excluding: conversation.objectID,
                            in: context
                        ) else {
                            hasUnresolvedExistingAnchor = true
                            continue
                        }
                        routingConversation = replacement
                    } else {
                        routingConversation = conversation
                    }

                    guard anchoredListConversationObjectID == nil else {
                        continue
                    }
                    anchoredListConversationObjectID = routingConversation.objectID
                    anchoredListId = listId
                }

                if hasUnresolvedExistingAnchor &&
                    anchoredListConversationObjectID == nil {
                    Log.warning(
                        "Retaining unresolved existing-conversation send route for a later sync retry",
                        category: .message
                    )
                }

                var supersededOptimisticMessages: [
                    NSManagedObjectID: SupersededOptimisticMessage
                ] = [:]
                for record in matchingRecords {
                    guard let message = optimisticMessagesByID[record.id] else {
                        continue
                    }
                    let wasNewlyInserted =
                        (supersededOptimisticMessages[message.objectID]?
                            .newlyInsertedConversation ?? true)
                        && record.newlyInsertedConversation
                    supersededOptimisticMessages[message.objectID] =
                        SupersededOptimisticMessage(
                            optimisticMessageID: record.id,
                            newlyInsertedConversation: wasNewlyInserted
                        )
                }

                resolutions[remoteMessageID] = RemoteCommittedSendMutationResolution(
                    recordObjectIDs: matchingRecords.map(\.objectID),
                    supersededOptimisticMessages: supersededOptimisticMessages,
                    anchoredListConversationObjectID: anchoredListConversationObjectID,
                    anchoredListId: anchoredListId,
                    shouldConsumeAfterPersistence:
                        anchoredListConversationObjectID != nil || !hasUnresolvedExistingAnchor
                )
            }

            return resolutions
        }
    }

    /// Carries forward the exact authored content from a deterministic local
    /// send when Gmail's echo contains only its preview snippet. This is used by
    /// the create-new path, where the remote row and optimistic row have
    /// different IDs; the existing-message update path performs the equivalent
    /// preservation directly on one row.
    ///
    /// Deliberately NOT gated on `resolution.shouldConsumeAfterPersistence`
    /// (unlike `handoffOptimisticAttachmentStorage`): preservation only runs
    /// at echo-row creation, so skipping it under an unresolved list anchor
    /// would leave the echo permanently snippet-truncated once a later sync
    /// consumes the optimistic row. The cost is an unconsumed optimistic row
    /// rendering alongside the full-content echo until a later sync refetches
    /// this echo with a resolvable anchor and consumes it — potentially
    /// several sync intervals, but both bubbles read identically and the
    /// alternative (permanent truncation) is worse.
    nonisolated func preserveSupersededOptimisticContentIfNeeded(
        _ resolution: RemoteCommittedSendMutationResolution?,
        for processedMessage: ProcessedMessage,
        on remoteMessage: Message,
        in context: NSManagedObjectContext
    ) {
        guard let resolution,
              processedMessage.headers.isFromMe else {
            return
        }

        let optimisticCandidates = resolution.supersededOptimisticMessages.compactMap {
            objectID, candidate -> (message: Message, normalizedBody: String)? in
            guard let optimisticMessage = try? context.existingObject(
                with: objectID
            ) as? Message,
            !optimisticMessage.isDeleted,
            optimisticMessage.id == candidate.optimisticMessageID,
            optimisticMessage.isFromMe,
            let optimisticBody = Self.normalizedBodyComparisonText(
                optimisticMessage.bodyText
            ) else {
                return nil
            }
            return (optimisticMessage, optimisticBody)
        }
        guard optimisticCandidates.count == 1,
              let optimisticCandidate = optimisticCandidates.first else {
            return
        }

        // Before the snippet-only test below, which returns for every echo
        // that carries its whole body: this is for those.
        remoteMessage.chatPreviewText = Self.previewKeepingAuthoredLineBreaks(
            authored: optimisticCandidate.message.chatPreviewText,
            derived: remoteMessage.chatPreviewText
        )

        // When the echo carries no usable plain-text body there is nothing to
        // compare against, so the copy below runs unconditionally. The update
        // path's shouldPreserveOutgoingLocalBodyText refuses in that case
        // because refusing there KEEPS the existing row's content; on this
        // create path the freshly inserted row has no content to keep, so
        // copying is the preserving choice.
        if let incomingBody = Self.normalizedBodyComparisonText(
            processedMessage.plainTextBody
        ) {
            let incomingSnippetCandidates = [
                processedMessage.snippet,
                processedMessage.cleanedSnippet
            ].compactMap(Self.normalizedBodyComparisonText)
            guard optimisticCandidate.normalizedBody.count > incomingBody.count,
                  optimisticCandidate.normalizedBody.hasPrefix(incomingBody),
                  incomingSnippetCandidates.contains(incomingBody) else {
                return
            }
        }

        // `snippet` deliberately keeps Gmail's value: both preview consumers
        // (MessageBubbleLoader, Message+Extensions) prefer cleanedSnippet /
        // chatPreviewText, and the server snippet stays a faithful record of
        // what Gmail actually returned.
        let optimisticMessage = optimisticCandidate.message
        remoteMessage.bodyText = optimisticMessage.bodyText
        remoteMessage.cleanedSnippet = Self.richerSupersededPreview(
            optimisticMessage.cleanedSnippet,
            replacing: remoteMessage.cleanedSnippet
        )
        remoteMessage.chatPreviewText = Self.richerSupersededPreview(
            optimisticMessage.chatPreviewText,
            replacing: remoteMessage.chatPreviewText
        )
    }

    /// The chat preview the echo of a send stores: what the user typed, where what ingest
    /// derived from Gmail's copy is the same text to the body comparison
    /// (`normalizedBodyComparisonText`), which is how a difference of whitespace alone reads;
    /// otherwise the derived text.
    ///
    /// Why: the bubble draws `chatPreviewText`. The optimistic row's is the composer's
    /// trimmed text, line breaks and all; the echo's is derived from the HTML the app sent,
    /// through the cleanup written for received mail, whose unwrapping of hard-wrapped lines
    /// (`TextProcessing.unwrapEmailLineBreaks`) leaves no single line break as it was typed:
    /// a line is joined to the one before it with a space, or, where that one ends a
    /// sentence or a colon or the line starts with a capital, a list marker or a URL, set
    /// apart from it by a blank line. A reply typed as four short lines came back as one
    /// paragraph: about a second after the send the bubble was drawn again as three wrapped
    /// lines, a line shorter and wider, and the transcript, left scrolled past its new end,
    /// was pulled down by that line (measured 2026-12-12 in the real `ChatMessagesView`, a
    /// real send against the fake Gmail and a real sync). Three sentences typed on three
    /// lines come back with two blank lines between them, two lines taller (by the
    /// derivation's own answer, `MessagePersisterDispositionTests`; not mounted). The same
    /// family as the closing phrase `OwnTextSignOffPolicy` stopped breaking. The reply is the
    /// user's, and they wrote the breaks.
    ///
    /// The typed text is taken only where the two compare equal there: where the derivation
    /// removed or changed words (a typed line the quote cleanup read as quoted, say), the
    /// derived text stays, as before. That comparison also reads past the spelling of an HTML
    /// entity and whatever the raw-source sanitizer drops, so a typed `&amp;` the derivation
    /// decoded stays as typed too, which is what the optimistic bubble showed. Creation only:
    /// a later full refetch of the echo derives its preview again
    /// (`performExistingMessageUpdate`); the send's own sync, as measured, made none.
    nonisolated static func previewKeepingAuthoredLineBreaks(
        authored: String?,
        derived: String?
    ) -> String? {
        guard let authoredText = MessagePreviewText.nonEmpty(authored),
              let derivedText = MessagePreviewText.nonEmpty(derived),
              authoredText != derivedText,
              let normalizedAuthored = normalizedBodyComparisonText(authoredText),
              normalizedAuthored == normalizedBodyComparisonText(derivedText) else {
            return derived
        }
        return authoredText
    }

    nonisolated static func richerSupersededPreview(
        _ optimisticText: String?,
        replacing remoteText: String?
    ) -> String? {
        guard let normalizedOptimistic = normalizedBodyComparisonText(
            optimisticText
        ) else {
            return remoteText
        }
        guard let normalizedRemote = normalizedBodyComparisonText(remoteText) else {
            return optimisticText
        }
        guard normalizedOptimistic.count > normalizedRemote.count,
              normalizedOptimistic.hasPrefix(normalizedRemote) else {
            return remoteText
        }
        return optimisticText
    }

    /// - Parameter persistedMessageConversationID: the conversation of the
    ///   message being persisted, which the caller tracks for the run's rollup;
    ///   it is not rolled up here. Nil where nothing is persisted (an excluded
    ///   echo is deleted).
    /// - Returns: every conversation the consumption touched, for the caller
    ///   to track.
    @discardableResult
    nonisolated func consumeRemoteCommittedSendMutation(
        _ resolution: RemoteCommittedSendMutationResolution?,
        requiresResolvedPersistenceRoute: Bool = true,
        persistedMessageConversationID: NSManagedObjectID? = nil,
        in context: NSManagedObjectContext
    ) -> Set<NSManagedObjectID> {
        guard let resolution,
              !requiresResolvedPersistenceRoute || resolution.shouldConsumeAfterPersistence else {
            return []
        }

        var affectedConversations: [NSManagedObjectID: (Conversation, Bool)] = [:]
        for (messageObjectID, candidate) in
            resolution.supersededOptimisticMessages {
            guard let message = try? context.existingObject(
                with: messageObjectID
            ) as? Message,
            !message.isDeleted else {
                continue
            }
            // API-success reconciliation may rename this exact row to Gmail's
            // ID after resolution captured its objectID. Refreshing with merge
            // preserves the sync update while exposing that durable rename; in
            // that case this is now the real remote row, not a superseded local
            // optimistic row, and deleting it would advance sync with no message.
            context.refresh(message, mergeChanges: true)
            guard !message.isDeleted,
                  message.id == candidate.optimisticMessageID else {
                continue
            }
            if let conversation = message.conversation {
                let existing = affectedConversations[conversation.objectID]
                affectedConversations[conversation.objectID] = (
                    conversation,
                    (existing?.1 ?? true) && candidate.newlyInsertedConversation
                )
            }
            context.delete(message)
        }
        context.processPendingChanges()

        // A second reply can be saved while the first send waits for its echo.
        // Keep that draft's empty conversation reachable after consuming the send.
        let conversationIDs = Set(affectedConversations.values.map { $0.0.id })
        var draftConversationIDs = Set<UUID>()
        if !conversationIDs.isEmpty {
            let request = NSFetchRequest<ChatReplyDraft>(entityName: "ChatReplyDraft")
            request.predicate = NSPredicate(format: "conversationId IN %@", Array(conversationIDs))
            do {
                draftConversationIDs = Set(try context.fetch(request).map(\.conversationId))
            } catch {
                draftConversationIDs = conversationIDs
                Log.error("Failed to check saved drafts before send cleanup", category: .coreData, error: error)
            }
        }

        var rolledUpConversations: [Conversation] = []
        for (_, (conversation, wasNewlyInserted)) in affectedConversations
            where !conversation.isDeleted {
            // The persisted message's own conversation is rolled up by the run:
            // the caller tracks it, and a run that dies after a batch save and
            // replays the slice refetches that message and tracks it again.
            // Until 2026-11-28 it was also rolled up here, over every message
            // with no labels prefetched, and the run's rollup then did it
            // again (architecture review 2026-11, sync-persist-path#2). Any
            // other conversation the optimistic row was in keeps its rollup
            // here: the message fetch phase saves each batch before the run's
            // rollup, and a replay does not reach it, since the record that
            // named it is gone with that save.
            if conversation.objectID == persistedMessageConversationID {
                continue
            }
            // Only a conversation the send created can be left empty, so only
            // its messages are looked at here; the rest are rolled up together
            // below, a large one from bounded queries, not walked (until
            // 2026-11-28 every one was walked in full, PR 538 review).
            if wasNewlyInserted,
               !draftConversationIDs.contains(conversation.id),
               conversation.messages?.allSatisfy(\.isDeleted) ?? true {
                context.delete(conversation)
            } else {
                rolledUpConversations.append(conversation)
            }
        }
        ConversationRollupUpdater(coreDataStack: coreDataStack)
            .applyRollupSnapshots(to: rolledUpConversations, in: context)

        for recordObjectID in resolution.recordObjectIDs {
            guard let record = try? context.existingObject(
                with: recordObjectID
            ) as? OutboundSendMutationRecord,
            !record.isDeleted else {
                continue
            }
            context.delete(record)
        }
        return Set(affectedConversations.keys)
    }

    private nonisolated static func resolveMutationConversation(
        uriString: String?,
        id: UUID?,
        in context: NSManagedObjectContext
    ) -> Conversation? {
        if let uriString,
           let uri = URL(string: uriString),
           let coordinator = context.persistentStoreCoordinator,
           let objectID = coordinator.managedObjectID(forURIRepresentation: uri),
           let conversation = try? context.existingObject(with: objectID) as? Conversation,
           !conversation.isDeleted {
            return conversation
        }

        guard let id else { return nil }

        let request = Conversation.fetchRequest()
        request.predicate = NSPredicate(format: "id == %@", id as CVarArg)
        request.fetchLimit = 1
        request.includesPendingChanges = true
        guard let conversation = try? context.fetch(request).first,
              !conversation.isDeleted else {
            return nil
        }
        return conversation
    }

    private nonisolated static func recoverableListConversation(
        listId: String,
        excluding excludedObjectID: NSManagedObjectID,
        in context: NSManagedObjectContext
    ) -> Conversation? {
        let request = Conversation.fetchRequest()
        request.predicate = NSPredicate(format: "listId == %@", listId)
        request.includesPendingChanges = true

        guard let conversations = try? context.fetch(request) else {
            return nil
        }
        let candidates = conversations.filter {
            $0.objectID != excludedObjectID &&
                !$0.isDeleted &&
                !$0.isRetainedDrainedShell &&
                $0.conversationType == .list
        }
        return ConversationRoutingPolicy().selectParticipantHashConversation(
            from: candidates,
            reactivateArchivedIfNeeded: true
        )
    }

    /// Removes any local row for an excluded-mailbox message.
    /// - Returns: false when the lookup/delete failed — the local row may
    ///   still exist, so the message must not be reported as cleanly excluded.
    @discardableResult
    func deleteExistingMessageIfPresent(
        id: String,
        modificationTransaction: ModificationTracker.Transaction?,
        remoteCommittedSendMutation: RemoteCommittedSendMutationResolution? = nil,
        in context: NSManagedObjectContext
    ) async -> Bool {
        let (succeeded, modifiedConversationIDs): (Bool, Set<NSManagedObjectID>) = await context.perform {
            let request = Message.fetchRequest()
            request.predicate = MessagePredicates.id(id)
            request.fetchLimit = 1
            request.relationshipKeyPathsForPrefetching = ["conversation"]

            do {
                var modifiedConversationIDs = Set<NSManagedObjectID>()
                if let message = try context.fetch(request).first {
                    if let conversationID = message.conversation?.objectID {
                        modifiedConversationIDs.insert(conversationID)
                    }
                    context.delete(message)
                }

                // An excluded remote echo has no message to route, so a missing
                // legacy list anchor cannot justify retaining its optimistic
                // graph. Delete the exact remote row (if any), superseded local
                // row/conversation, and mutation record in this one context
                // transaction; the caller's cursor advances in the same save.
                modifiedConversationIDs.formUnion(
                    self.consumeRemoteCommittedSendMutation(
                        remoteCommittedSendMutation,
                        requiresResolvedPersistenceRoute: false,
                        in: context
                    )
                )
                return (true, modifiedConversationIDs)
            } catch {
                Log.error("Failed to delete excluded mailbox message \(hashed: id)", category: .coreData, error: error)
                return (false, [])
            }
        }

        if !modifiedConversationIDs.isEmpty {
            await ModificationTracker.shared.trackModifiedConversations(
                modifiedConversationIDs,
                in: modificationTransaction
            )
        }
        return succeeded
    }

    /// Creates an attachment entity using AttachmentFactory.
    ///
    /// `writtenInlineParts` is what a new message's creation wrote before its insert
    /// (`writeInlineParts`): an inline part is given those files, and writes none here. The
    /// update path, which adds rows to a stored message, passes nil and writes an inline part's
    /// bytes here as before.
    nonisolated func createAttachment(
        _ info: AttachmentInfo,
        for message: Message,
        writtenInlineParts: [String: InlinePartFiles]? = nil,
        in context: NSManagedObjectContext
    ) {
        do {
            let attachment = try AttachmentFactory.create(from: info, for: message, in: context)

            if info.inlineData != nil, let writtenInlineParts {
                if let files = writtenInlineParts[info.id] {
                    files.apply(to: attachment)
                } else {
                    // Its write failed for another reason than room: kept `queued` with no
                    // file, for the recovery, as below. Nothing interpolated, so the line reads
                    // the same under `Log`'s typed messages.
                    Log.warning("An inline attachment of a new message could not be written; left queued for recovery", category: .attachment)
                }
            } else if let inlineData = info.inlineData {
                let didPersistInlineData = persistInlineAttachmentData(
                    inlineData,
                    info: info,
                    attachment: attachment,
                    messageId: message.id
                )
                // Kept, `queued` with no file: a `local_inline_` row has a recovery owner, the
                // downloader's full-message recovery (`SynthesizedInlineAttachmentRecovery`),
                // which runs when the row is shown, and the update path refreshes its storage
                // when the message is fetched again. Until 2026-11-28 the row was deleted here,
                // and with it every way back: reconciliation skips a message already stored, so
                // the inline image was gone for good (architecture review 2026-11,
                // attachments-storage-disk#5).
                if !didPersistInlineData {
                    Log.warning("Inline attachment for message \(hashed: message.id) could not be written; left queued for recovery", category: .attachment)
                }
            }
        } catch {
            Log.error("Failed to create attachment for message \(hashed: message.id)", category: .coreData, error: error)
        }
    }

    /// Writes the original, and the preview, of each inline part of `processedMessage`
    /// (`AttachmentInfo.inlineData`), before the message is routed or inserted, as its body is
    /// (`createNewMessage`). Keyed by the part's attachment ID.
    ///
    /// - Throws: `MessageBodyWriteFailure.outOfSpace` when a write finds no room, having removed
    ///   every file it made for this message. The run then aborts as for a body that found no
    ///   room (`SyncResourceAbort.insufficientStorage`), and the message is fetched again by a
    ///   later run. A file that was already at its path before the write is left where it is: the
    ///   names are deterministic, so it can be one a deleted row of this message left, whose
    ///   deferred removal is still to ask whether a row names it, and removing it here would
    ///   take a file this call did not make. A write that fails for any other reason leaves that
    ///   part out of the answer: its row is created `queued` with no file, which the downloader's
    ///   full-message recovery heals when the row is shown.
    nonisolated func writeInlineParts(of processedMessage: ProcessedMessage) throws -> [String: InlinePartFiles] {
        let inlineParts = processedMessage.attachmentInfo.filter { $0.inlineData != nil && !$0.id.isEmpty }
        guard !inlineParts.isEmpty else { return [:] }
        AttachmentPaths.setupDirectories()
        var written: [String: InlinePartFiles] = [:]
        // The files this call made, not the ones it wrote over: only those go on an abort.
        var createdPaths: [String] = []
        func abortForRoom() -> MessageBodyWriteFailure {
            createdPaths.forEach { AttachmentPaths.deleteFile(at: $0) }
            return .outOfSpace
        }
        func fileIsAlreadyThere(_ path: String) -> Bool {
            guard let url = AttachmentPaths.fullURL(for: path) else { return false }
            return FileManager.default.fileExists(atPath: url.path)
        }
        for info in inlineParts {
            guard let inlineData = info.inlineData else { continue }
            let ext = AttachmentPaths.storedFileExtension(filename: info.filename, mimeType: info.mimeType)
            let originalPath = AttachmentPaths.originalPath(
                messageId: processedMessage.id,
                attachmentId: info.id,
                ext: ext
            )
            let originalWasAlreadyThere = fileIsAlreadyThere(originalPath)
            switch writeInlinePartFile(inlineData, originalPath) {
            case .saved:
                if !originalWasAlreadyThere { createdPaths.append(originalPath) }
            case .outOfSpace:
                throw abortForRoom()
            case .failed:
                continue
            }

            var width: Int16?
            var height: Int16?
            if info.mimeType.hasPrefix("image/"),
               let dimensions = ImageProcessor.getImageDimensions(from: inlineData) {
                let persisted = AttachmentMetadataBounds.persistedImageDimensions(dimensions)
                width = persisted.width
                height = persisted.height
            }
            var pageCount: Int16?
            if info.mimeType == "application/pdf",
               let count = ImageProcessor.getPDFPageCount(from: inlineData) {
                pageCount = AttachmentMetadataBounds.persistedPDFPageCount(count)
            }

            var savedPreviewPath: String?
            if let preview = ImageProcessor.preview(from: inlineData, mimeType: info.mimeType) {
                let previewPath = AttachmentPaths.previewPath(
                    messageId: processedMessage.id,
                    attachmentId: info.id
                )
                // A preview that is the original's own bytes is a clone of its file, not a
                // second copy of them (`AttachmentPaths.storeClone`).
                let previewWasAlreadyThere = fileIsAlreadyThere(previewPath)
                let result: AttachmentWriteResult
                switch preview {
                case .original:
                    result = AttachmentPaths.storeClone(ofFileAt: originalPath, at: previewPath)
                case .encoded(let thumbnailData):
                    result = writeInlinePartFile(thumbnailData, previewPath)
                }
                switch result {
                case .saved:
                    savedPreviewPath = previewPath
                    if !previewWasAlreadyThere { createdPaths.append(previewPath) }
                case .outOfSpace:
                    throw abortForRoom()
                case .failed:
                    break
                }
            }

            written[info.id] = InlinePartFiles(
                originalPath: originalPath,
                previewPath: savedPreviewPath,
                byteSize: Int64(max(info.size, inlineData.count)),
                width: width,
                height: height,
                pageCount: pageCount
            )
        }
        return written
    }

    nonisolated func persistInlineAttachmentData(
        _ inlineData: Data,
        info: AttachmentInfo,
        attachment: Attachment,
        messageId: String
    ) -> Bool {
        AttachmentPaths.setupDirectories()

        guard let attachmentId = attachment.id, !attachmentId.isEmpty else {
            return false
        }

        let ext = AttachmentPaths.storedFileExtension(filename: info.filename, mimeType: info.mimeType)
        let originalPath = AttachmentPaths.originalPath(
            messageId: messageId,
            attachmentId: attachmentId,
            ext: ext
        )

        guard AttachmentPaths.saveData(inlineData, to: originalPath) else {
            return false
        }

        attachment.localURL = originalPath
        attachment.byteSize = Int64(max(info.size, inlineData.count))

        if info.mimeType.hasPrefix("image/"),
           let dimensions = ImageProcessor.getImageDimensions(from: inlineData) {
            let persisted = AttachmentMetadataBounds.persistedImageDimensions(dimensions)
            attachment.width = persisted.width
            attachment.height = persisted.height
        }

        if info.mimeType == "application/pdf",
           let pageCount = ImageProcessor.getPDFPageCount(from: inlineData) {
            attachment.pageCount = AttachmentMetadataBounds.persistedPDFPageCount(pageCount)
        }

        var savedPreviewPath: String?
        if let preview = ImageProcessor.preview(from: inlineData, mimeType: info.mimeType) {
            let previewPath = AttachmentPaths.previewPath(
                messageId: messageId,
                attachmentId: attachmentId
            )
            // A preview that is the original's own bytes is a clone of its file, not a second
            // copy of them (`AttachmentPaths.storeClone`).
            let saved: Bool
            switch preview {
            case .original:
                saved = AttachmentPaths.storeClone(ofFileAt: originalPath, at: previewPath) == .saved
            case .encoded(let thumbnailData):
                saved = AttachmentPaths.saveData(thumbnailData, to: previewPath)
            }
            if saved {
                savedPreviewPath = previewPath
            }
        }
        attachment.previewURL = savedPreviewPath

        attachment.state = .downloaded
        attachment.lastDownloadFailedAt = nil
        return true
    }

    /// Applies list-critical rollup fields immediately when a new message is created.
    /// This allows the conversation row (blue dot + preview text) to update before the
    /// full rollup phase runs later in sync.
    nonisolated func applyFastConversationListUpdateForNewMessage(
        _ message: Message,
        in conversation: Conversation,
        hasInboxLabel: Bool
    ) {
        // Keep latest message preview/date current so row text updates immediately.
        if let existingLastDate = conversation.lastMessageDate {
            if message.internalDate >= existingLastDate {
                conversation.lastMessageDate = message.internalDate
                if let previewText = MessagePreviewText.nonEmpty(message.conversationPreviewText) {
                    conversation.snippet = previewText
                }
            }
        } else {
            conversation.lastMessageDate = message.internalDate
            if let previewText = MessagePreviewText.nonEmpty(message.conversationPreviewText) {
                conversation.snippet = previewText
            }
        }

        guard hasInboxLabel else { return }

        conversation.hasInbox = true
        if message.isUnread {
            // A sole first message was already counted by the creation-time
            // ConversationInboxSeed; assign instead of incrementing so the
            // fast path stays idempotent with that seed.
            let isOnlyMessage = (conversation.messages?.count ?? 0) <= 1
            conversation.inboxUnreadCount = isOnlyMessage
                ? 1
                : min(Int32.max, conversation.inboxUnreadCount + 1)
        }

        if let existingLatestInboxDate = conversation.latestInboxDate {
            if message.internalDate > existingLatestInboxDate {
                conversation.latestInboxDate = message.internalDate
            }
        } else {
            conversation.latestInboxDate = message.internalDate
        }

        // New inbox mail should immediately reactivate hidden/archived threads.
        ConversationRoutingPolicy().reactivateArchivedConversationIfNeeded(
            conversation,
            shouldReactivate: true
        )
    }

    /// Applies list-critical rollup fields immediately when an existing message is updated.
    /// A message that left INBOX moves only the unread count here: `hasInbox` and
    /// `latestInboxDate` come from the run's rollup, as for a history label
    /// removal (`LabelOperationProcessor.applyFastInboxIndicators`). That rollup
    /// is at the intermediate flush or the final save. The incremental fetch
    /// phase saves each batch before either, and a batch save carries the
    /// conversation's stored values; a run killed after it replays the slice,
    /// and the refetch tracks the conversation again. Until 2026-11-28 the
    /// update walked every message of the conversation, labels included, for
    /// values the rollup then overwrote (architecture review 2026-11,
    /// sync-persist-path#2).
    nonisolated func applyFastConversationListUpdateForExistingMessage(
        _ message: Message,
        in conversation: Conversation,
        previousHadInboxLabel: Bool,
        previousWasUnread: Bool,
        currentHasInboxLabel: Bool,
        currentIsUnread: Bool
    ) {
        let previousUnreadInInbox = previousHadInboxLabel && previousWasUnread
        let currentUnreadInInbox = currentHasInboxLabel && currentIsUnread

        if previousUnreadInInbox != currentUnreadInInbox {
            if currentUnreadInInbox {
                conversation.inboxUnreadCount = min(Int32.max, conversation.inboxUnreadCount + 1)
            } else {
                conversation.inboxUnreadCount = max(0, conversation.inboxUnreadCount - 1)
            }
        }

        if currentHasInboxLabel {
            if !conversation.hasInbox {
                conversation.hasInbox = true
            }
            if let existingLatestInboxDate = conversation.latestInboxDate {
                if message.internalDate > existingLatestInboxDate {
                    conversation.latestInboxDate = message.internalDate
                }
            } else {
                conversation.latestInboxDate = message.internalDate
            }

            ConversationRoutingPolicy().reactivateArchivedConversationIfNeeded(
                conversation,
                shouldReactivate: true
            )
        }

        if let existingLastDate = conversation.lastMessageDate,
           message.internalDate < existingLastDate {
            return
        }
        // Guarded like `hasInbox` above: an update to the conversation's
        // newest message (a star, a read flip) reaches here with both values
        // already current, and Core Data marks the row updated on an
        // equal-value assignment, which fanned every such conversation
        // through the list's sibling-save handling and the view-context
        // merge for nothing.
        if conversation.lastMessageDate != message.internalDate {
            conversation.lastMessageDate = message.internalDate
        }
        if let previewText = MessagePreviewText.nonEmpty(message.conversationPreviewText),
           conversation.snippet != previewText {
            conversation.snippet = previewText
        }
    }
}
