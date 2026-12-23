import Foundation
import CoreData

// MARK: - Message Updates

private struct MessageUpdateResult {
    let didUpdate: Bool
    /// True when a read the update needs failed (Core Data error): the
    /// existing-message lookup, as opposed to the message legitimately not
    /// being present, or the read of the Label rows the stored row lacks
    /// (`ExistingMessageLabelDiff`), which leaves the row as it was. Callers
    /// must not fall through to creation on a failed lookup — that risks
    /// inserting a duplicate of a row that exists.
    var lookupFailed: Bool = false
    /// Set when the incoming body could not be written. The row is left exactly as it was: the
    /// write runs before any field changes, so a failed one never leaves a half-updated row.
    var bodyWriteFailure: MessageBodyWriteFailure?
    let modifiedConversationID: NSManagedObjectID?
    let reroutedFromConversationID: NSManagedObjectID?
    let shouldInvalidateRenderedContent: Bool
    let htmlSourceDidChange: Bool
    let changedHTMLSourceSignature: String?
    let participantDisplayNameUpdateEmails: [String]
    let participantDisplayNameUpdateConversationIDs: Set<NSManagedObjectID>
    /// The conversations a consumed send echo touched, which the run must roll
    /// up (`consumeRemoteCommittedSendMutation`).
    var echoConversationIDs: Set<NSManagedObjectID> = []
}

/// Outcome of an existing-message update attempt.
enum ExistingMessageUpdateOutcome: Sendable, Equatable {
    case updated
    case notPresent
    case lookupFailed
    /// The row exists but its new body could not be written, so nothing was changed. Must not
    /// fall through to creation either: the row is there.
    case bodyWriteFailed(MessageBodyWriteFailure)
}

extension MessagePersister {

    /// Updates an existing message if it exists.
    /// - Returns: true if an existing message was found and updated
    func updateExistingMessage(
        _ processedMessage: ProcessedMessage,
        labelIds: Set<String>?,
        myAliases: Set<String> = [],
        modificationTransaction: ModificationTracker.Transaction? = nil,
        in context: NSManagedObjectContext
    ) async -> Bool {
        let remoteCommittedSendMutation: RemoteCommittedSendMutationResolution?
        do {
            remoteCommittedSendMutation = try await remoteCommittedSendMutationResolutions(
                for: [processedMessage.id],
                sentMessageIDsByRemoteID: Self.sentMessageIDsByRemoteID(
                    in: [processedMessage]
                ),
                in: context
            )[processedMessage.id]
        } catch {
            // A failed mutation lookup cannot be treated as "no route": doing
            // so could persist the echo and strand its optimistic graph forever.
            Log.error(
                "Failed to resolve remote committed send mutation",
                category: .coreData,
                error: error
            )
            return false
        }
        return await updateExistingMessage(
            processedMessage,
            labelIds: labelIds,
            myAliases: myAliases,
            modificationTransaction: modificationTransaction,
            remoteCommittedSendMutation: remoteCommittedSendMutation,
            in: context
        )
    }

    func updateExistingMessage(
        _ processedMessage: ProcessedMessage,
        labelIds: Set<String>?,
        myAliases: Set<String>,
        modificationTransaction: ModificationTracker.Transaction?,
        remoteCommittedSendMutation: RemoteCommittedSendMutationResolution?,
        in context: NSManagedObjectContext
    ) async -> Bool {
        let outcome = await updateExistingMessageOutcome(
            processedMessage,
            labelIds: labelIds,
            myAliases: myAliases,
            modificationTransaction: modificationTransaction,
            reroutedSourceRollupBuffer: nil,
            remoteCommittedSendMutation: remoteCommittedSendMutation,
            in: context
        )
        return outcome == .updated
    }

    /// Truthful update attempt: distinguishes "not local yet" (safe to
    /// create) from "the lookup failed" (must not create — the row may exist).
    /// Pass a `reroutedSourceRollupBuffer` on the batch path so rerouted
    /// sources are registered synchronously with the invocation-local buffer
    /// inside the relationship-move block.
    func updateExistingMessageOutcome(
        _ processedMessage: ProcessedMessage,
        labelIds: Set<String>?,
        myAliases: Set<String>,
        modificationTransaction: ModificationTracker.Transaction?,
        reroutedSourceRollupBuffer: MessagePersisterReroutedSourceRollupBuffer?,
        remoteCommittedSendMutation: RemoteCommittedSendMutationResolution?,
        in context: NSManagedObjectContext
    ) async -> ExistingMessageUpdateOutcome {
        let result = await performExistingMessageUpdate(
            processedMessage,
            labelIds: labelIds,
            myAliases: myAliases,
            modificationTransaction: modificationTransaction,
            reroutedSourceRollupBuffer: reroutedSourceRollupBuffer,
            remoteCommittedSendMutation: remoteCommittedSendMutation,
            in: context
        )
        if result.didUpdate { return .updated }
        if let bodyWriteFailure = result.bodyWriteFailure { return .bodyWriteFailed(bodyWriteFailure) }
        return result.lookupFailed ? .lookupFailed : .notPresent
    }

    private func performExistingMessageUpdate(
        _ processedMessage: ProcessedMessage,
        labelIds: Set<String>?,
        myAliases: Set<String>,
        modificationTransaction: ModificationTracker.Transaction?,
        reroutedSourceRollupBuffer: MessagePersisterReroutedSourceRollupBuffer?,
        remoteCommittedSendMutation: RemoteCommittedSendMutationResolution?,
        in context: NSManagedObjectContext
    ) async -> MessageUpdateResult {
        let saveHTML = self.saveHTML
        let htmlContentHandler = self.htmlContentHandler
        let listRouting: ExistingListRoutingResolution
        if let anchoredListConversationObjectID =
            remoteCommittedSendMutation?.anchoredListConversationObjectID {
            listRouting = ExistingListRoutingResolution(
                existingMessageObjectID: nil,
                destinationObjectID: anchoredListConversationObjectID,
                shouldPersistIncomingListId: true
            )
        } else {
            listRouting = await resolveExistingListMessageDestination(
                for: processedMessage,
                myAliases: myAliases,
                in: context
            )
        }

        let result: MessageUpdateResult = await context.perform {
            let existingMessage: Message?
            do {
                if let existingMessageObjectID = listRouting.existingMessageObjectID {
                    existingMessage = try context.existingObject(
                        with: existingMessageObjectID
                    ) as? Message
                } else {
                    let request = Message.fetchRequest()
                    request.predicate = MessagePredicates.id(processedMessage.id)
                    request.fetchLimit = 1
                    existingMessage = try context.fetch(request).first
                }
            } catch {
                Log.error("Failed to fetch message for update", category: .coreData, error: error)
                return MessageUpdateResult(
                    didUpdate: false,
                    lookupFailed: true,
                    modifiedConversationID: nil,
                    reroutedFromConversationID: nil,
                    shouldInvalidateRenderedContent: false,
                    htmlSourceDidChange: false,
                    changedHTMLSourceSignature: nil,
                    participantDisplayNameUpdateEmails: [],
                    participantDisplayNameUpdateConversationIDs: []
                )
            }

            guard let existingMessage, !existingMessage.isDeleted else {
                return MessageUpdateResult(
                    didUpdate: false,
                    modifiedConversationID: nil,
                    reroutedFromConversationID: nil,
                    shouldInvalidateRenderedContent: false,
                    htmlSourceDidChange: false,
                    changedHTMLSourceSignature: nil,
                    participantDisplayNameUpdateEmails: [],
                    participantDisplayNameUpdateConversationIDs: []
                )
            }

            let hasAnchoredListRoute =
                remoteCommittedSendMutation?.anchoredListConversationObjectID != nil
            let routingDestination: Conversation? = listRouting.destinationObjectID.flatMap {
                guard let conversation =
                    try? context.existingObject(with: $0) as? Conversation,
                    !conversation.isDeleted,
                    !hasAnchoredListRoute || !conversation.isRetainedDrainedShell else {
                    return nil
                }
                return conversation
            }
            let canApplyAnchoredListRoute = !hasAnchoredListRoute ||
                routingDestination != nil
            let canPersistIncomingListId = listRouting.shouldPersistIncomingListId &&
                (listRouting.destinationObjectID == nil || routingDestination != nil)

            let previousWasUnread = existingMessage.isUnread
            let previousHadInboxLabel = existingMessage.hasInboxLabel
            let previousSnippet = existingMessage.snippet
            let previousBodyText = existingMessage.bodyText
            let previousChatPreviewText = existingMessage.chatPreviewText
            let previousBodyStorageURI = existingMessage.bodyStorageURI
            let previousSenderEmail = existingMessage.senderEmail
            let previousSenderName = existingMessage.senderName
            let previousIsFromMe = existingMessage.isFromMe
            let previousVerdictInputs = existingMessage.richContentVerdictInputs
            var senderHeaderDisplayNameUpdateEmails = Set<String>()
            var senderHeaderDisplayNameUpdateConversationIDs = Set<NSManagedObjectID>()
            let shouldPreserveLocalMailboxState = HistoryProcessor.hasPendingLocalModification(message: existingMessage)
            // Worked out before anything about the row changes, its body file
            // included, so that a label read that fails leaves the row as it
            // was and is a failed lookup, which holds the cursor
            // (`ExistingMessageLabelDiff`). Nil while a local change is
            // pending: the user's mailbox state wins until it reaches Gmail.
            let labelDiff: ExistingMessageLabelDiff?
            if shouldPreserveLocalMailboxState {
                labelDiff = nil
            } else {
                do {
                    labelDiff = try ExistingMessageLabelDiff.plan(
                        storedLabels: existingMessage.labels ?? [],
                        incomingLabelIds: processedMessage.labelIds,
                        availableLabelIds: labelIds,
                        fetchLabels: { try self.fetchLabelsByIdsOrThrow($0, in: context) }
                    )
                } catch {
                    Log.error("Failed to read labels for a message update", category: .coreData, error: error)
                    return MessageUpdateResult(
                        didUpdate: false,
                        lookupFailed: true,
                        modifiedConversationID: nil,
                        reroutedFromConversationID: nil,
                        shouldInvalidateRenderedContent: false,
                        htmlSourceDidChange: false,
                        changedHTMLSourceSignature: nil,
                        participantDisplayNameUpdateEmails: [],
                        participantDisplayNameUpdateConversationIDs: []
                    )
                }
            }
            let canonicalHTML = processedMessage.storedHTML
            let previousHTMLSourceSignature = canonicalHTML == nil ? nil : htmlContentHandler.canonicalHTMLSourceSignature(
                messageId: processedMessage.id,
                bodyStorageURI: previousBodyStorageURI
            )
            let incomingHTMLSourceSignature = canonicalHTML.flatMap {
                htmlContentHandler.canonicalHTMLSourceSignature(for: $0)
            }
            // A refetch usually brings the body already on disk. Rewriting identical bytes is
            // wasted I/O, and because a failed write blocks the whole update, a transient write
            // error would also drop this fetch's label and read-state changes. Skip the write only
            // when the canonical file holds exactly this HTML and the row already points at it,
            // so everything below sees what a rewrite would have produced.
            let unchangedBodyStorageURI = canonicalHTML
                .flatMap { htmlContentHandler.storedHTMLURL(ifMatching: $0, for: processedMessage.id) }
                .map(\.absoluteString)
                .flatMap { $0 == previousBodyStorageURI ? $0 : nil }
            let saveResult = unchangedBodyStorageURI == nil
                ? canonicalHTML.map { saveHTML($0, processedMessage.id) }
                : nil
            if let bodyWriteFailure = saveResult?.bodyWriteFailure {
                // Nothing above this point changed the row. Updating it without the new body
                // would keep a stale or missing body behind an advancing cursor.
                return MessageUpdateResult(
                    didUpdate: false,
                    bodyWriteFailure: bodyWriteFailure,
                    modifiedConversationID: nil,
                    reroutedFromConversationID: nil,
                    shouldInvalidateRenderedContent: false,
                    htmlSourceDidChange: false,
                    changedHTMLSourceSignature: nil,
                    participantDisplayNameUpdateEmails: [],
                    participantDisplayNameUpdateConversationIDs: []
                )
            }
            let savedBodyStorageURI = unchangedBodyStorageURI ?? saveResult?.savedURL?.absoluteString

            existingMessage.gmThreadId = processedMessage.gmThreadId
            existingMessage.subject = MessagePreviewText.preservingExisting(
                incoming: processedMessage.headers.subject,
                existing: existingMessage.subject
            )
            existingMessage.isFromMe = processedMessage.headers.isFromMe
            existingMessage.isNewsletter = processedMessage.isNewsletter
            // Assign-only-when-parseable: refetch paths that omit headers must
            // not clear a previously stored list id.
            if canApplyAnchoredListRoute,
               let anchoredListId = remoteCommittedSendMutation?.anchoredListId {
                existingMessage.listId = anchoredListId
            } else if canPersistIncomingListId,
                      let listId = ParsedListId.parse(processedMessage.headers.listId)?.id {
                existingMessage.listId = listId
            }
            existingMessage.hasAttachments = processedMessage.hasAttachments
            // Decide body preservation before the preview overwrite: a refetch
            // of the same snippet-truncated echo must not undo the preview
            // preservation the create path (or a previous pass here) applied —
            // bodyText below keeps the authored text, so the previews must
            // keep pace or the bubble reverts to Gmail's truncated preview
            // while the full body silently survives underneath.
            let shouldPreserveOutgoingLocalBody: Bool
            if let plainText = processedMessage.plainTextBody, !plainText.isEmpty {
                shouldPreserveOutgoingLocalBody = Self.shouldPreserveOutgoingLocalBodyText(
                    previousBodyText: previousBodyText,
                    incomingBodyText: plainText,
                    incomingSnippet: processedMessage.snippet,
                    incomingCleanedSnippet: processedMessage.cleanedSnippet,
                    wasFromMe: previousIsFromMe,
                    isFromMe: processedMessage.headers.isFromMe
                )
            } else {
                shouldPreserveOutgoingLocalBody = false
            }
            if MessagePreviewText.firstNonEmpty(
                processedMessage.chatPreviewText,
                processedMessage.cleanedSnippet,
                processedMessage.snippet
            ) == nil {
                existingMessage.snippet = MessagePreviewText.nonEmpty(existingMessage.snippet)
                existingMessage.cleanedSnippet = MessagePreviewText.nonEmpty(existingMessage.cleanedSnippet)
                existingMessage.chatPreviewText = MessagePreviewText.nonEmpty(existingMessage.chatPreviewText)
            } else if shouldPreserveOutgoingLocalBody {
                // Same longer+prefix rule as the create path: keep the richer
                // preserved preview, fall back to the incoming one otherwise.
                // `snippet` deliberately follows the server value (both preview
                // consumers prefer cleanedSnippet/chatPreviewText).
                existingMessage.snippet = MessagePreviewText.nonEmpty(processedMessage.snippet)
                existingMessage.cleanedSnippet = Self.richerSupersededPreview(
                    existingMessage.cleanedSnippet,
                    replacing: MessagePreviewText.nonEmpty(processedMessage.cleanedSnippet)
                )
                existingMessage.chatPreviewText = Self.richerSupersededPreview(
                    existingMessage.chatPreviewText,
                    replacing: MessagePreviewText.nonEmpty(processedMessage.chatPreviewText)
                )
            } else {
                existingMessage.snippet = MessagePreviewText.nonEmpty(processedMessage.snippet)
                existingMessage.cleanedSnippet = MessagePreviewText.nonEmpty(processedMessage.cleanedSnippet)
                existingMessage.chatPreviewText = MessagePreviewText.nonEmpty(processedMessage.chatPreviewText)
            }
            existingMessage.deliveredToAddress = processedMessage.headers.deliveredToAddress
            existingMessage.replyFromAddress = processedMessage.headers.replyFromAddress
            if let rawToHeader = processedMessage.headers.rawToHeader {
                existingMessage.rawToHeader = rawToHeader
            }
            if let rawCcHeader = processedMessage.headers.rawCcHeader {
                existingMessage.rawCcHeader = rawCcHeader
            }
            if let replyTo = processedMessage.headers.replyTo,
               !replyTo.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                existingMessage.replyTo = replyTo
            }
            existingMessage.setValue(processedMessage.headers.messageId, forKey: "messageId")
            existingMessage.setValue(
                processedMessage.headers.references.isEmpty ? nil : processedMessage.headers.references.joined(separator: " "),
                forKey: "references"
            )

            if let from = processedMessage.headers.from {
                var normalizedSenderEmail = previousSenderEmail.map(EmailNormalizer.normalize) ?? ""
                if let email = EmailNormalizer.extractEmail(from: from) {
                    existingMessage.setValue(email, forKey: "senderEmail")
                    normalizedSenderEmail = EmailNormalizer.normalize(email)
                }
                let displayName = EmailNormalizer.extractDisplayName(from: from)
                existingMessage.setValue(displayName, forKey: "senderName")

                let previousNormalizedSenderEmail = previousSenderEmail.map(EmailNormalizer.normalize) ?? ""
                let senderHeaderChanged = displayName != previousSenderName ||
                    normalizedSenderEmail != previousNormalizedSenderEmail
                if senderHeaderChanged {
                    for email in [previousNormalizedSenderEmail, normalizedSenderEmail] where !email.isEmpty {
                        senderHeaderDisplayNameUpdateEmails.insert(email)
                    }
                    if let conversationID = existingMessage.conversation?.objectID {
                        senderHeaderDisplayNameUpdateConversationIDs.insert(conversationID)
                    }
                }
            }

            if let plainText = processedMessage.plainTextBody, !plainText.isEmpty {
                if shouldPreserveOutgoingLocalBody {
                    Log.debug(
                        "Preserving local outgoing body text for message \(processedMessage.id) over snippet-only sync body",
                        category: .sync
                    )
                } else {
                    existingMessage.bodyText = plainText
                }
            }

            let participantDisplayNameUpdate = self.updateKnownParticipantDisplayNames(
                from: processedMessage.headers,
                in: context
            )
            let displayNameUpdateEmails = Array(
                Set(participantDisplayNameUpdate.emails)
                    .union(senderHeaderDisplayNameUpdateEmails)
            )
            PersonDisplayInfoChangeNotification.invalidatePersonCacheAndPostAfterContextSave(
                emails: displayNameUpdateEmails,
                in: context
            )
            let displayNameUpdateConversationIDs = participantDisplayNameUpdate.conversationIDs
                .union(senderHeaderDisplayNameUpdateConversationIDs)

            if let savedBodyStorageURI {
                existingMessage.bodyStorageURI = savedBodyStorageURI
                // The body is on disk again (`Message.bodyEvicted`).
                if existingMessage.bodyEvicted {
                    existingMessage.bodyEvicted = false
                }
            }
            // Re-stamp whenever this update could have changed the verdict or
            // left it unknown. A refetch that saved HTML always does (the
            // pre-run makes that free). One that brought no HTML can still
            // rewrite snippet and bodyText, the From name and address the
            // classifier's cleanup takes, and isFromMe, which every update
            // rewrites from that fetch's alias set. A verdict left over
            // from the old inputs would be rendered as known: "not rich" on a
            // now-received row shows its text and then swaps to a card.
            // (bodyStorageURI changes here only when HTML was saved, which
            // already re-stamps.)
            //
            // Asked of the inputs themselves, whole, so a field added to them
            // is a term here without being named. Not the sender-header flag
            // above, which is for display names: it compares normalized
            // addresses where the cleanup compares the address as written,
            // it is set for an own row, whose sender is `.unknown` before and
            // after, and it does not see isFromMe change.
            let verdictInputs = existingMessage.richContentVerdictInputs
            let verdictInputsChanged = verdictInputs != previousVerdictInputs
            if savedBodyStorageURI != nil ||
                verdictInputsChanged ||
                existingMessage.storedRichContentVerdict == .unknown {
                self.stampRichContentVerdict(
                    on: existingMessage,
                    savedHTML: savedBodyStorageURI == nil ? nil : canonicalHTML,
                    prerun: processedMessage.richContentPrerun,
                    htmlContentHandler: htmlContentHandler
                )
            }

            if let labelDiff {
                // Each write is made only where something changed: an equal
                // assignment still marks the row updated, and a label write
                // reads the label's whole membership (`ExistingMessageLabelDiff`).
                if existingMessage.isUnread != processedMessage.isUnread {
                    existingMessage.isUnread = processedMessage.isUnread
                }
                existingMessage.setSystemLabels(fromGmailLabelIDs: labelDiff.systemLabelIDs)
                for label in labelDiff.removals {
                    existingMessage.removeFromLabels(label)
                }
                for label in labelDiff.additions {
                    existingMessage.addToLabels(label)
                }
            } else {
                Log.debug(
                    "Preserving local mailbox state for message \(processedMessage.id) while pending action exists",
                    category: .sync
                )
            }
            let currentHasInboxLabel = existingMessage.hasInboxLabel

            var existingContentIds = Set(
                existingMessage.attachmentsArray.compactMap { EmailDocument.normalizedContentID($0.contentId) }
            )

            // Remove duplicate inline attachments left by earlier syncs that
            // used non-deterministic (UUID-based) IDs.
            self.deduplicateInlineAttachments(on: existingMessage, in: context)
            context.processPendingChanges()

            // Rebuild after dedup so the sets reflect current state.
            let existingRowsByID = Dictionary(grouping: existingMessage.attachmentsArray, by: \.id)
            var existingAttachmentIds = Set(existingRowsByID.keys.compactMap { $0 })
            let optimisticAttachmentMatchPlan = self.optimisticLocalAttachmentMatchPlan(
                for: processedMessage.attachmentInfo,
                in: existingMessage.attachmentsArray
            )

            // Reserve rows whose IDs are still present in this read, even if the
            // corresponding part appears later in the source's order.
            let incomingIDs = Set(processedMessage.attachmentInfo.map(\.id))
            let partsByID = Dictionary(uniqueKeysWithValues: processedMessage.attachmentInfo.compactMap { info in
                info.sourcePosition.map { ($0.partID, info) }
            })
            var remainingRows: [GmailAttachmentSource.Metadata: [Attachment]] = [:]
            for row in existingMessage.attachmentsArray {
                guard let id = row.id, !id.isEmpty, !id.hasPrefix("local_"), !incomingIDs.contains(id) else { continue }
                let metadata = GmailAttachmentSource.Metadata(row)
                if let partID = row.verifiedGmailPartID, !partsByID.isEmpty {
                    if let part = partsByID[partID], GmailAttachmentSource.Metadata(part) == metadata {
                        row.recordGmailPosition(part.sourcePosition)
                        existingAttachmentIds.insert(part.id)
                    }
                } else if metadata.contentID == nil {
                    remainingRows[metadata, default: []].append(row)
                }
            }

            // Build fingerprint set for inline-data attachments to prevent
            // re-adding the same content under a new deterministic ID.
            var existingInlineFingerprints = Set<String>()
            for attachment in existingMessage.attachmentsArray {
                let fp = self.inlineAttachmentFingerprint(attachment)
                if let fp { existingInlineFingerprints.insert(fp) }
            }

            for (attachmentIndex, attachmentInfo) in processedMessage.attachmentInfo.enumerated() {
                self.refreshSynthesizedInlineStorageIfNeeded(
                    attachmentInfo,
                    on: existingMessage
                )

                if let optimisticAttachment = optimisticAttachmentMatchPlan.matches[attachmentIndex] {
                    let previousAttachmentID = optimisticAttachment.id
                    self.migrateOptimisticAttachmentStorage(
                        optimisticAttachment,
                        to: attachmentInfo,
                        remoteMessageID: existingMessage.id
                    )
                    self.reconcileOptimisticLocalAttachment(optimisticAttachment, with: attachmentInfo)

                    if let previousAttachmentID {
                        existingAttachmentIds.remove(previousAttachmentID)
                    }
                    existingAttachmentIds.insert(attachmentInfo.id)
                    if let normalizedIncomingCID = EmailDocument.normalizedContentID(attachmentInfo.contentId) {
                        existingContentIds.insert(normalizedIncomingCID)
                    }
                    continue
                }

                if existingAttachmentIds.contains(attachmentInfo.id) {
                    for row in existingRowsByID[attachmentInfo.id] ?? [] {
                        row.recordGmailPosition(attachmentInfo.sourcePosition)
                    }
                    continue
                }

                if let normalizedIncomingCID = EmailDocument.normalizedContentID(attachmentInfo.contentId),
                   existingContentIds.contains(normalizedIncomingCID) {
                    continue
                }

                // Skip inline attachments that match an existing one by
                // filename + mimeType + size (covers old UUID-based IDs).
                let incomingFP = self.inlineAttachmentFingerprint(for: attachmentInfo)
                if let incomingFP, existingInlineFingerprints.contains(incomingFP) {
                    continue
                }

                let metadata = GmailAttachmentSource.Metadata(attachmentInfo)
                if attachmentInfo.inlineData == nil, metadata.contentID == nil,
                   remainingRows[metadata]?.popLast() != nil {
                    // The row ID also owns its storage and any download in flight.
                    // Keep it stable. A rejected token is resolved from Gmail on demand.
                    continue
                }

                self.createAttachment(attachmentInfo, for: existingMessage, in: context)

                existingAttachmentIds.insert(attachmentInfo.id)
                if let normalizedIncomingCID = EmailDocument.normalizedContentID(attachmentInfo.contentId) {
                    existingContentIds.insert(normalizedIncomingCID)
                }
                if let incomingFP { existingInlineFingerprints.insert(incomingFP) }
            }

            // If multiple local files collapse to the same emitted metadata,
            // none can be assigned to a remote ID safely. Keep the authoritative
            // remote rows created above and discard only those ambiguous cache
            // rows; Gmail can redownload their bytes on demand.
            for attachment in optimisticAttachmentMatchPlan.ambiguousCandidates
            where !attachment.isDeleted {
                context.delete(attachment)
            }
            context.processPendingChanges()
            existingMessage.hasAttachments = !existingMessage.attachmentsArray.isEmpty || processedMessage.hasAttachments

            var modifiedConversationID: NSManagedObjectID?
            var reroutedFromConversationID: NSManagedObjectID?
            if let destination = routingDestination,
               destination != existingMessage.conversation {
                let source = existingMessage.conversation
                existingMessage.conversation = destination
                context.processPendingChanges()
                if let source, let reroutedSourceRollupBuffer {
                    reroutedSourceRollupBuffer.register(source.objectID)
                }
                let sourceWillBeEmpty = source.map {
                    $0.mutableSetValue(forKey: "messages").count == 0
                } ?? false
                self.applyFastConversationListUpdateForNewMessage(
                    existingMessage,
                    in: destination,
                    hasInboxLabel: currentHasInboxLabel
                )
                modifiedConversationID = destination.objectID

                if let source, sourceWillBeEmpty {
                    destination.pinned = destination.pinned || source.pinned
                    destination.muted = destination.muted || source.muted
                }
                if let source, reroutedSourceRollupBuffer == nil {
                    // The source remains durable, so repair its rollups in the
                    // same save as the relationship move. Modification tracking
                    // is still useful to observers but is not the durability
                    // boundary for these sync-owned fields. A large source is
                    // read with bounded queries, as the batch path's buffer
                    // reads it.
                    ConversationRollupUpdater(coreDataStack: self.coreDataStack)
                        .applyRollupSnapshots(to: [source], in: context)
                }
                // Never delete a drained source here. PendingAction and
                // outbound-send creation can race this reroute; retain the now
                // hidden shell so those references cannot be orphaned.
                reroutedFromConversationID = source?.objectID
            } else if let conversation = existingMessage.conversation {
                self.applyFastConversationListUpdateForExistingMessage(
                    existingMessage,
                    in: conversation,
                    previousHadInboxLabel: previousHadInboxLabel,
                    previousWasUnread: previousWasUnread,
                    currentHasInboxLabel: currentHasInboxLabel,
                    currentIsUnread: existingMessage.isUnread
                )
                modifiedConversationID = conversation.objectID
            }

            let bodyStorageURIChanged = existingMessage.bodyStorageURI != previousBodyStorageURI
            let bodyTextChanged = existingMessage.bodyText != previousBodyText
            let chatPreviewTextChanged = existingMessage.chatPreviewText != previousChatPreviewText
            let snippetChanged = existingMessage.snippet != previousSnippet
            let htmlSourceSignatureChanged = savedBodyStorageURI != nil &&
                previousHTMLSourceSignature != incomingHTMLSourceSignature

            // Keep mutation-route cleanup in the same eventual context save as
            // the message update, relationship move, and source rollup repair.
            var echoConversationIDs = Set<NSManagedObjectID>()
            if canApplyAnchoredListRoute {
                self.handoffOptimisticAttachmentStorage(
                    remoteCommittedSendMutation,
                    attachmentInfos: processedMessage.attachmentInfo,
                    to: existingMessage,
                    in: context
                )
                echoConversationIDs = self.consumeRemoteCommittedSendMutation(
                    remoteCommittedSendMutation,
                    persistedMessageConversationID: existingMessage.conversation?.objectID,
                    in: context
                )
            }
            Log.debug("Updated existing message: \(processedMessage.id)", category: .sync)

            return MessageUpdateResult(
                didUpdate: true,
                modifiedConversationID: modifiedConversationID,
                reroutedFromConversationID: reroutedFromConversationID,
                // The sender term is cleanup, not what keeps a cache right: every
                // in-memory value derived with a sender carries it in its key
                // (`SignatureSender.cacheKeyComponent`), so an entry for the sender
                // the row had is never asked for again. This only frees it.
                shouldInvalidateRenderedContent: bodyStorageURIChanged || bodyTextChanged || chatPreviewTextChanged ||
                    snippetChanged || htmlSourceSignatureChanged ||
                    verdictInputs.sender != previousVerdictInputs.sender,
                htmlSourceDidChange: htmlSourceSignatureChanged,
                changedHTMLSourceSignature: htmlSourceSignatureChanged ? incomingHTMLSourceSignature : nil,
                participantDisplayNameUpdateEmails: displayNameUpdateEmails,
                participantDisplayNameUpdateConversationIDs: displayNameUpdateConversationIDs,
                echoConversationIDs: echoConversationIDs
            )
        }

        if let modifiedConversationID = result.modifiedConversationID {
            await ModificationTracker.shared.trackModifiedConversation(
                modifiedConversationID,
                in: modificationTransaction
            )
        }
        if !result.echoConversationIDs.isEmpty {
            await ModificationTracker.shared.trackModifiedConversations(
                result.echoConversationIDs,
                in: modificationTransaction
            )
        }
        if let reroutedFromConversationID = result.reroutedFromConversationID {
            await ModificationTracker.shared.trackModifiedConversation(
                reroutedFromConversationID,
                in: modificationTransaction
            )
        }

        var displayNameOnlyConversationIDs = result.participantDisplayNameUpdateConversationIDs
        if let modifiedConversationID = result.modifiedConversationID {
            displayNameOnlyConversationIDs.remove(modifiedConversationID)
        }
        if let reroutedFromConversationID = result.reroutedFromConversationID {
            displayNameOnlyConversationIDs.remove(reroutedFromConversationID)
        }
        await ModificationTracker.shared.trackDisplayNameOnlyConversations(
            displayNameOnlyConversationIDs,
            in: modificationTransaction
        )

        if result.shouldInvalidateRenderedContent {
            // Also evicts RenderedMessageCache, under a generation captured
            // before the eviction so an account transition cannot clear the
            // reopened account's entries.
            await HTMLContentLoader.shared.invalidateContent(messageId: processedMessage.id)
        }

        if result.htmlSourceDidChange {
            await HTMLContentLoader.postContentSourceDidChange(
                messageId: processedMessage.id,
                sourceSignature: result.changedHTMLSourceSignature
            )
        }

        return result
    }

    private struct ExistingListRoutingResolution {
        let existingMessageObjectID: NSManagedObjectID?
        let destinationObjectID: NSManagedObjectID?
        let shouldPersistIncomingListId: Bool

        static let notNeeded = ExistingListRoutingResolution(
            existingMessageObjectID: nil,
            destinationObjectID: nil,
            shouldPersistIncomingListId: true
        )
    }

    /// Opportunistically repairs one fully refetched legacy row. This is
    /// deliberately per-message: rows whose old payload no longer includes
    /// List-Id remain forward-only rather than triggering an all-mail refetch.
    private func resolveExistingListMessageDestination(
        for processedMessage: ProcessedMessage,
        myAliases: Set<String>,
        in context: NSManagedObjectContext
    ) async -> ExistingListRoutingResolution {
        guard let incomingListId = ParsedListId.parse(processedMessage.headers.listId)?.id else {
            return .notNeeded
        }

        let routingProbe: (messageObjectID: NSManagedObjectID, needsReroute: Bool)? = await context.perform {
            let request = Message.fetchRequest()
            request.predicate = MessagePredicates.id(processedMessage.id)
            request.fetchLimit = 1
            guard let message = try? context.fetch(request).first else {
                return nil
            }
            return (
                messageObjectID: message.objectID,
                needsReroute: message.conversation?.listId != incomingListId
            )
        }
        guard let routingProbe else { return .notNeeded }
        guard routingProbe.needsReroute else {
            return ExistingListRoutingResolution(
                existingMessageObjectID: routingProbe.messageObjectID,
                destinationObjectID: nil,
                shouldPersistIncomingListId: true
            )
        }

        do {
            let destinationObjectID = try await conversationRouter.resolveConversationObjectID(
                for: processedMessage,
                myAliases: myAliases,
                reuseArchivedWithoutReactivation: true,
                in: context
            )
            return ExistingListRoutingResolution(
                existingMessageObjectID: routingProbe.messageObjectID,
                destinationObjectID: destinationObjectID,
                shouldPersistIncomingListId: true
            )
        } catch {
            // Keep the old nil List-Id and participant-keyed placement so a
            // later full refetch retries instead of persisting split identity.
            Log.error(
                "Failed to reroute refetched list message \(hashed: processedMessage.id)",
                category: .coreData,
                error: error
            )
            return ExistingListRoutingResolution(
                existingMessageObjectID: routingProbe.messageObjectID,
                destinationObjectID: nil,
                shouldPersistIncomingListId: false
            )
        }
    }

    private nonisolated static func shouldPreserveOutgoingLocalBodyText(
        previousBodyText: String?,
        incomingBodyText: String,
        incomingSnippet: String?,
        incomingCleanedSnippet: String?,
        wasFromMe: Bool,
        isFromMe: Bool
    ) -> Bool {
        guard wasFromMe, isFromMe,
              let previous = normalizedBodyComparisonText(previousBodyText),
              let incoming = normalizedBodyComparisonText(incomingBodyText),
              previous.count > incoming.count,
              previous.hasPrefix(incoming) else {
            return false
        }

        let snippetCandidates = [incomingSnippet, incomingCleanedSnippet]
            .compactMap(normalizedBodyComparisonText)
        guard !snippetCandidates.isEmpty else {
            return false
        }

        return snippetCandidates.contains(incoming)
    }

    nonisolated static func normalizedBodyComparisonText(_ text: String?) -> String? {
        guard let text else { return nil }

        let normalized = HTMLEntityDecoder.decode(
            RawEmailSourceSanitizer.extractDisplayText(from: text)
        )
        .components(separatedBy: .whitespacesAndNewlines)
        .filter { !$0.isEmpty }
        .joined(separator: " ")

        return normalized.isEmpty ? nil : normalized
    }

    private nonisolated func optimisticLocalAttachmentMatchPlan(
        for attachmentInfos: [AttachmentInfo],
        in attachments: [Attachment]
    ) -> (matches: [Attachment?], ambiguousCandidates: [Attachment]) {
        let candidateSets = attachmentInfos.map {
            optimisticLocalAttachmentCandidates(
                for: $0,
                in: attachments,
                excluding: []
            )
        }
        var incomingMatchCountsByOptimisticObjectID: [NSManagedObjectID: Int] = [:]
        for candidates in candidateSets {
            for candidate in candidates {
                incomingMatchCountsByOptimisticObjectID[candidate.objectID, default: 0] += 1
            }
        }

        let matches = candidateSets.map { candidates -> Attachment? in
            guard candidates.count == 1,
                  let candidate = candidates.first,
                  incomingMatchCountsByOptimisticObjectID[candidate.objectID] == 1 else {
                return nil
            }
            return candidate
        }
        let matchedObjectIDs = Set(matches.compactMap { $0?.objectID })
        var ambiguousCandidatesByObjectID: [NSManagedObjectID: Attachment] = [:]
        for candidates in candidateSets {
            for candidate in candidates where !matchedObjectIDs.contains(candidate.objectID) {
                ambiguousCandidatesByObjectID[candidate.objectID] = candidate
            }
        }
        return (matches, Array(ambiguousCandidatesByObjectID.values))
    }

    private nonisolated func optimisticLocalAttachmentCandidates(
        for attachmentInfo: AttachmentInfo,
        in attachments: [Attachment],
        excluding excludedObjectIDs: Set<NSManagedObjectID>
    ) -> [Attachment] {
        let localCandidates = attachments.filter {
            $0.isLocalAttachment &&
                !($0.id?.hasPrefix("local_inline_") ?? false) &&
                !excludedObjectIDs.contains($0.objectID)
        }

        guard !localCandidates.isEmpty else { return [] }

        if let normalizedIncomingCID = EmailDocument.normalizedContentID(attachmentInfo.contentId) {
            let cidMatches = localCandidates.filter {
                EmailDocument.normalizedContentID($0.contentId) == normalizedIncomingCID
            }
            if !cidMatches.isEmpty {
                return cidMatches
            }
        }

        let normalizedIncomingFilename = normalizedAttachmentFilename(attachmentInfo.filename)
        let incomingSize = Int64(attachmentInfo.size)

        return localCandidates.filter {
            EmailDocument.normalizedContentID($0.contentId) == nil &&
            normalizedAttachmentFilename(
                MimeBuilder.sanitizeAttachmentFilename($0.filename)
            ) == normalizedIncomingFilename &&
            MimeBuilder.sanitizeMimeType($0.mimeType) == attachmentInfo.mimeType &&
            $0.byteSize == incomingSize
        }
    }

    /// Copies a superseded optimistic send's known-good local files into the
    /// collision-safe storage identity of its exact Gmail echo. The old paths
    /// are then detached from the object being deleted, so CacheCoordinator
    /// cannot remove a URL that an already-open QuickLook controller still uses.
    nonisolated func handoffOptimisticAttachmentStorage(
        _ resolution: RemoteCommittedSendMutationResolution?,
        attachmentInfos: [AttachmentInfo],
        to remoteMessage: Message,
        in context: NSManagedObjectContext
    ) {
        guard let resolution,
              resolution.shouldConsumeAfterPersistence,
              !resolution.supersededOptimisticMessages.isEmpty,
              !attachmentInfos.isEmpty else {
            return
        }

        let optimisticAttachments = resolution.supersededOptimisticMessages.keys
            .compactMap { objectID -> Message? in
                guard let message = try? context.existingObject(with: objectID) as? Message,
                      !message.isDeleted else {
                    return nil
                }
                return message
            }
            .flatMap(\.attachmentsArray)
        guard !optimisticAttachments.isEmpty else { return }

        AttachmentPaths.setupDirectories()
        let handoffMatches = attachmentInfos.map { info -> (
            info: AttachmentInfo,
            remoteAttachment: Attachment?,
            optimisticCandidates: [Attachment]
        ) in
            let remoteAttachment = remoteMessage.attachmentsArray.first(where: {
                $0.id == info.id && !$0.isDeleted
            })
            let optimisticCandidates = remoteAttachment.map { _ in
                optimisticLocalAttachmentCandidates(
                    for: info,
                    in: optimisticAttachments,
                    excluding: []
                )
            } ?? []
            return (info, remoteAttachment, optimisticCandidates)
        }

        // A metadata fingerprint is only safe across different message graphs
        // when it identifies one attachment on both sides. Leave every
        // ambiguous remote attachment queued for its normal Gmail download.
        var remoteMatchCountsByOptimisticObjectID: [NSManagedObjectID: Int] = [:]
        for match in handoffMatches {
            for candidate in match.optimisticCandidates {
                remoteMatchCountsByOptimisticObjectID[candidate.objectID, default: 0] += 1
            }
        }

        for match in handoffMatches {
            guard let remoteAttachment = match.remoteAttachment,
                  match.optimisticCandidates.count == 1,
                  let optimisticAttachment = match.optimisticCandidates.first,
                  remoteMatchCountsByOptimisticObjectID[optimisticAttachment.objectID] == 1 else {
                continue
            }

            handoffOptimisticAttachmentStorage(
                optimisticAttachment,
                to: remoteAttachment,
                info: match.info,
                remoteMessageID: remoteMessage.id
            )
        }
    }

    private nonisolated func handoffOptimisticAttachmentStorage(
        _ optimisticAttachment: Attachment,
        to remoteAttachment: Attachment,
        info: AttachmentInfo,
        remoteMessageID: String
    ) {
        guard let remoteAttachmentID = remoteAttachment.id else { return }

        let originalExtension = AttachmentPaths.storedFileExtension(
            filename: info.filename,
            mimeType: info.mimeType
        )
        let remoteOriginalPath = AttachmentPaths.originalPath(
            messageId: remoteMessageID,
            attachmentId: remoteAttachmentID,
            ext: originalExtension
        )
        let remotePreviewPath = AttachmentPaths.previewPath(
            messageId: remoteMessageID,
            attachmentId: remoteAttachmentID
        )

        let hasRemoteOriginal: Bool
        if readableFileExists(
            remoteAttachment.localURL,
            messageId: remoteMessageID,
            attachmentId: remoteAttachmentID
        ) {
            hasRemoteOriginal = true
            remoteAttachment.state = .downloaded
            remoteAttachment.lastDownloadFailedAt = nil
        } else if copyAttachmentFile(
            from: optimisticAttachment.localURL,
            to: remoteOriginalPath
        ) {
            hasRemoteOriginal = true
            remoteAttachment.localURL = remoteOriginalPath
            remoteAttachment.state = .downloaded
            remoteAttachment.lastDownloadFailedAt = nil
        } else {
            hasRemoteOriginal = false
        }

        let hasRemotePreview: Bool
        if readableFileExists(
            remoteAttachment.previewURL,
            messageId: remoteMessageID,
            attachmentId: remoteAttachmentID
        ) {
            hasRemotePreview = true
        } else if copyAttachmentFile(
            from: optimisticAttachment.previewURL,
            to: remotePreviewPath
        ) {
            hasRemotePreview = true
            remoteAttachment.previewURL = remotePreviewPath
        } else {
            hasRemotePreview = false
        }

        if remoteAttachment.width == 0 {
            remoteAttachment.width = optimisticAttachment.width
        }
        if remoteAttachment.height == 0 {
            remoteAttachment.height = optimisticAttachment.height
        }
        if remoteAttachment.pageCount == 0 {
            remoteAttachment.pageCount = optimisticAttachment.pageCount
        }

        // Keep the old files alive as unreferenced compatibility copies. A
        // QLPreviewItem snapshots its URL when presented, so deleting that path
        // during convergence would invalidate the active preview. Periodic
        // orphan cleanup may reclaim it after this atomic replacement.
        if hasRemoteOriginal, fileExists(at: optimisticAttachment.localURL) {
            optimisticAttachment.localURL = nil
        }
        if hasRemotePreview, fileExists(at: optimisticAttachment.previewURL) {
            optimisticAttachment.previewURL = nil
        }
    }

    private nonisolated func readableFileExists(
        _ path: String?,
        messageId: String,
        attachmentId: String
    ) -> Bool {
        AttachmentPaths.isReadableStoragePath(
            path,
            messageId: messageId,
            attachmentId: attachmentId
        ) && fileExists(at: path)
    }

    private nonisolated func copyAttachmentFile(
        from sourcePath: String?,
        to destinationPath: String
    ) -> Bool {
        guard let sourcePath,
              let sourceURL = AttachmentPaths.fullURL(for: sourcePath),
              let destinationURL = AttachmentPaths.fullURL(for: destinationPath) else {
            return false
        }
        if sourcePath == destinationPath {
            return fileExists(at: sourcePath)
        }
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: sourceURL.path) else {
            return false
        }
        if fileManager.fileExists(atPath: destinationURL.path) {
            return true
        }
        do {
            try fileManager.copyItem(at: sourceURL, to: destinationURL)
            // The echo's copy can be downloaded again; the original it was copied from
            // could not, and had no mark to bring.
            AttachmentPaths.applyBackupPolicy(toFileAt: destinationPath)
            return true
        } catch {
            Log.error(
                "Failed to hand off optimistic attachment storage",
                category: .attachment,
                error: error
            )
            return false
        }
    }

    private nonisolated func fileExists(at path: String?) -> Bool {
        guard let url = AttachmentPaths.fullURL(for: path) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    private nonisolated func migrateOptimisticAttachmentStorage(
        _ attachment: Attachment,
        to attachmentInfo: AttachmentInfo,
        remoteMessageID: String
    ) {
        AttachmentPaths.setupDirectories()

        let originalExtension = AttachmentPaths.storedFileExtension(
            filename: attachmentInfo.filename,
            mimeType: attachmentInfo.mimeType
        )
        let remoteOriginalPath = AttachmentPaths.originalPath(
            messageId: remoteMessageID,
            attachmentId: attachmentInfo.id,
            ext: originalExtension
        )
        let remotePreviewPath = AttachmentPaths.previewPath(
            messageId: remoteMessageID,
            attachmentId: attachmentInfo.id
        )

        if copyAttachmentFile(from: attachment.localURL, to: remoteOriginalPath) {
            attachment.localURL = remoteOriginalPath
        }
        if copyAttachmentFile(from: attachment.previewURL, to: remotePreviewPath) {
            attachment.previewURL = remotePreviewPath
        }
    }

    nonisolated func reconcileOptimisticLocalAttachment(_ attachment: Attachment, with attachmentInfo: AttachmentInfo) {
        attachment.id = attachmentInfo.id
        attachment.recordGmailPosition(attachmentInfo.sourcePosition)
        attachment.filename = attachmentInfo.filename
        attachment.mimeType = attachmentInfo.mimeType
        attachment.contentId = attachmentInfo.contentId

        if attachmentInfo.size > 0 {
            attachment.byteSize = Int64(attachmentInfo.size)
        }
    }

    nonisolated func normalizedAttachmentFilename(_ filename: String) -> String {
        GmailAttachmentSource.Metadata.normalizedFilename(filename)
    }

    nonisolated func refreshSynthesizedInlineStorageIfNeeded(
        _ info: AttachmentInfo,
        on message: Message
    ) {
        guard info.id.hasPrefix("local_inline_"),
              let inlineData = info.inlineData else {
            return
        }

        let normalizedIncomingContentID = EmailDocument.normalizedContentID(info.contentId)
        let incomingFingerprint = inlineAttachmentFingerprint(for: info)
        guard let existing = message.attachmentsArray.first(where: { attachment in
            if attachment.id == info.id {
                return true
            }
            if let normalizedIncomingContentID,
               EmailDocument.normalizedContentID(attachment.contentId) == normalizedIncomingContentID {
                return true
            }
            return incomingFingerprint != nil &&
                inlineAttachmentFingerprint(attachment) == incomingFingerprint
        }), synthesizedInlineStorageNeedsRefresh(existing, messageId: message.id) else {
            return
        }

        _ = persistInlineAttachmentData(
            inlineData,
            info: info,
            attachment: existing,
            messageId: message.id
        )
    }

    nonisolated func synthesizedInlineStorageNeedsRefresh(
        _ attachment: Attachment,
        messageId: String
    ) -> Bool {
        guard let attachmentId = attachment.id,
              AttachmentPaths.isReadableStoragePath(
                  attachment.localURL,
                  messageId: messageId,
                  attachmentId: attachmentId
              ),
              let localFileURL = AttachmentPaths.fullURL(for: attachment.localURL),
              FileManager.default.fileExists(atPath: localFileURL.path) else {
            return true
        }

        guard let previewURL = attachment.previewURL else { return false }
        guard AttachmentPaths.isReadableStoragePath(
                  previewURL,
                  messageId: messageId,
                  attachmentId: attachmentId
              ),
              let previewFileURL = AttachmentPaths.fullURL(for: previewURL),
              FileManager.default.fileExists(atPath: previewFileURL.path) else {
            return true
        }
        return false
    }

    // MARK: - Inline attachment deduplication

    /// Fingerprint for an existing Core Data attachment (filename|mimeType).
    nonisolated func inlineAttachmentFingerprint(_ attachment: Attachment) -> String? {
        guard let id = attachment.id, id.hasPrefix("local_inline_") else { return nil }
        let filename = normalizedAttachmentFilename(attachment.filename)
        let mimeType = attachment.mimeType
        return "\(filename)|\(mimeType)"
    }

    /// Fingerprint for an incoming AttachmentInfo.
    nonisolated func inlineAttachmentFingerprint(for info: AttachmentInfo) -> String? {
        guard info.id.hasPrefix("local_inline_") else { return nil }
        let filename = normalizedAttachmentFilename(info.filename)
        return "\(filename)|\(info.mimeType)"
    }

    /// Removes duplicate inline attachments, keeping only the first per fingerprint.
    nonisolated func deduplicateInlineAttachments(on message: Message, in context: NSManagedObjectContext) {
        autoreleasepool {
            var bestAttachmentByContentID: [String: Attachment] = [:]

            for attachment in message.attachmentsArray {
                guard let contentID = EmailDocument.normalizedContentID(attachment.contentId) else { continue }

                if let existing = bestAttachmentByContentID[contentID] {
                    if shouldPreferInlineAttachment(attachment, over: existing) {
                        context.delete(existing)
                        bestAttachmentByContentID[contentID] = attachment
                    } else {
                        context.delete(attachment)
                    }
                } else {
                    bestAttachmentByContentID[contentID] = attachment
                }
            }

            var seen = Set<String>()
            for attachment in message.attachmentsArray {
                if attachment.isDeleted {
                    continue
                }
                guard let fp = inlineAttachmentFingerprint(attachment) else { continue }
                if seen.contains(fp) {
                    context.delete(attachment)
                } else {
                    seen.insert(fp)
                }
            }
        }
    }

    nonisolated func shouldPreferInlineAttachment(_ lhs: Attachment, over rhs: Attachment) -> Bool {
        inlineAttachmentRetentionScore(lhs) > inlineAttachmentRetentionScore(rhs)
    }

    nonisolated func inlineAttachmentRetentionScore(_ attachment: Attachment) -> Int {
        var score = 0

        if !(attachment.id?.hasPrefix("local_inline_") ?? false) {
            score += 8
        }
        if attachment.localURL != nil {
            score += 16
        }
        if attachment.previewURL != nil {
            score += 8
        }
        if attachment.isReady {
            score += 4
        }
        if attachment.byteSize > 0 {
            score += 2
        }

        return score
    }
}
