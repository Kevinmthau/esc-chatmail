import Foundation
import CoreData

// MARK: - Message Creation

private struct MessageCreationResult {
    let participantEmails: [String]
    let modifiedConversationID: NSManagedObjectID
    /// The conversations a consumed send echo touched, which the run must
    /// roll up (`consumeRemoteCommittedSendMutation`).
    let echoConversationIDs: Set<NSManagedObjectID>
}

extension MessagePersister {

    /// Creates a new message in Core Data.
    func createNewMessage(
        _ processedMessage: ProcessedMessage,
        labelIds: Set<String>?,
        myAliases: Set<String>,
        modificationTransaction: ModificationTracker.Transaction? = nil,
        in context: NSManagedObjectContext
    ) async throws {
        let remoteCommittedSendMutation = try await remoteCommittedSendMutationResolutions(
            for: [processedMessage.id],
            sentMessageIDsByRemoteID: Self.sentMessageIDsByRemoteID(
                in: [processedMessage]
            ),
            in: context
        )[processedMessage.id]
        try await createNewMessage(
            processedMessage,
            labelIds: labelIds,
            myAliases: myAliases,
            modificationTransaction: modificationTransaction,
            remoteCommittedSendMutation: remoteCommittedSendMutation,
            in: context
        )
    }

    func createNewMessage(
        _ processedMessage: ProcessedMessage,
        labelIds: Set<String>?,
        myAliases: Set<String>,
        modificationTransaction: ModificationTracker.Transaction? = nil,
        remoteCommittedSendMutation: RemoteCommittedSendMutationResolution?,
        in context: NSManagedObjectContext
    ) async throws {
        let saveHTML = self.saveHTML
        let htmlContentHandler = self.htmlContentHandler
        let canonicalHTML = processedMessage.storedHTML
        // The labels are read before the body write, the routing and any insert,
        // and a read that fails throws, which the caller reports `.failed`, so the
        // cursor holds. Read as an empty answer, as until 2026-11-28, it stored a new
        // INBOX message with no labels and `.persisted`: the fast list update
        // showed it, the rollup then cleared `hasInbox`, and the message stayed
        // out of the inbox until refetched. An empty prefetched set means the
        // prefetch failed, not that the store has no labels, so it narrows
        // nothing.
        let messageLabelIds = Set(processedMessage.labelIds)
        // System labels are flags (`SystemLabel`), read from Gmail's IDs
        // below; only user labels have rows to read.
        let userLabelIds = messageLabelIds.filter { !SystemLabel.isReserved($0) }
        let availableLabelIds = labelIds.flatMap { $0.isEmpty ? nil : userLabelIds.intersection($0) } ?? userLabelIds
        let labelObjectIDs: [String: NSManagedObjectID] = try await context.perform {
            try self.fetchLabelsByIdsOrThrow(availableLabelIds, in: context).mapValues(\.objectID)
        }
        // Before routing or inserting anything: a body that could not be written must not
        // become a body-less row (`MessageProcessor`'s body-materialization contract).
        let saveResult = canonicalHTML.map { saveHTML($0, processedMessage.id) }
        if let failure = saveResult?.bodyWriteFailure {
            throw failure
        }
        let savedBodyStorageURI = saveResult?.savedURL?.absoluteString
        // Before routing or inserting too, beside the body: an inline part that finds no room
        // throws here, with nothing inserted (architecture review 2026-11,
        // attachments-storage-disk#5). Written after the insert, a full disk stored the message
        // and dropped the part's bytes, inside a `perform` nothing could throw out of.
        let inlinePartFiles = try writeInlineParts(of: processedMessage)
        let conversationObjectID: NSManagedObjectID
        if let anchoredListConversationObjectID =
            remoteCommittedSendMutation?.anchoredListConversationObjectID {
            conversationObjectID = anchoredListConversationObjectID
        } else {
            conversationObjectID = try await conversationRouter.resolveConversationObjectID(
                for: processedMessage,
                myAliases: myAliases,
                in: context
            )
        }

        let result = try await context.perform { () throws -> MessageCreationResult in
            // Resolved before the insert, so a label that went away since the
            // read throws with nothing inserted.
            let effectiveLabelCache = try labelObjectIDs.compactMapValues {
                try context.existingObject(with: $0) as? Label
            }
            guard let conversation = try context.existingObject(with: conversationObjectID) as? Conversation else {
                throw CoreDataError.persistentFailure(
                    NSError(
                        domain: "MessagePersister",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "Resolved conversation was unavailable in the sync context"]
                    )
                )
            }
            if remoteCommittedSendMutation?.anchoredListConversationObjectID != nil,
               (conversation.isDeleted || conversation.isRetainedDrainedShell) {
                throw CoreDataError.persistentFailure(
                    NSError(
                        domain: "MessagePersister",
                        code: 2,
                        userInfo: [NSLocalizedDescriptionKey: "Anchored list conversation became unavailable before persistence"]
                    )
                )
            }

            guard let message = NSEntityDescription.insertNewObject(
                forEntityName: "Message",
                into: context
            ) as? Message else {
                throw CoreDataError.entityCreationFailed("Message")
            }
            message.id = processedMessage.id
            message.gmThreadId = processedMessage.gmThreadId
            message.snippet = processedMessage.snippet
            message.cleanedSnippet = processedMessage.cleanedSnippet
            message.chatPreviewText = processedMessage.chatPreviewText
            message.deliveredToAddress = processedMessage.headers.deliveredToAddress
            message.replyFromAddress = processedMessage.headers.replyFromAddress
            message.replyTo = processedMessage.headers.replyTo
            message.rawToHeader = processedMessage.headers.rawToHeader
            message.rawCcHeader = processedMessage.headers.rawCcHeader
            message.conversation = conversation
            message.internalDate = processedMessage.internalDate
            message.subject = processedMessage.headers.subject
            message.isFromMe = processedMessage.headers.isFromMe
            message.isUnread = processedMessage.isUnread
            message.isNewsletter = processedMessage.isNewsletter
            message.listId = remoteCommittedSendMutation?.anchoredListId
                ?? ParsedListId.parse(processedMessage.headers.listId)?.id
            message.hasAttachments = processedMessage.hasAttachments

            message.setValue(processedMessage.headers.messageId, forKey: "messageId")
            message.setValue(processedMessage.headers.references.joined(separator: " "), forKey: "references")
            message.setValue(processedMessage.plainTextBody, forKey: "bodyText")
            self.preserveSupersededOptimisticContentIfNeeded(
                remoteCommittedSendMutation,
                for: processedMessage,
                on: message,
                in: context
            )

            if let from = processedMessage.headers.from {
                if let email = EmailNormalizer.extractEmail(from: from) {
                    message.setValue(email, forKey: "senderEmail")
                }
                if let displayName = EmailNormalizer.extractDisplayName(from: from) {
                    message.setValue(displayName, forKey: "senderName")
                }
            }

            let participantEmails = self.saveParticipants(
                for: processedMessage,
                message: message,
                in: context
            )

            message.setSystemLabels(fromGmailLabelIDs: messageLabelIds)
            let hasInboxLabel = message.hasInboxLabel
            var addedLabelIds = message.systemLabelIDs.sorted()
            for labelId in processedMessage.labelIds where !SystemLabel.isReserved(labelId) {
                if let label = effectiveLabelCache[labelId] {
                    message.addToLabels(label)
                    addedLabelIds.append(labelId)
                }
            }

            Log.debug(
                "New message \(Log.hashIdentifier(processedMessage.id)): labels=\(addedLabelIds), hasINBOX=\(hasInboxLabel), conversationId=\(Log.hashIdentifier(conversation.id.uuidString))",
                category: .sync
            )

            if let savedBodyStorageURI {
                message.bodyStorageURI = savedBodyStorageURI
            }
            // After the last verdict input (isFromMe, bodyText, snippet,
            // bodyStorageURI) is final. A failed save does not prove no HTML
            // is stored (an earlier attempt can have left a file), so only a
            // successful one vouches for the in-hand string.
            self.stampRichContentVerdict(
                on: message,
                savedHTML: savedBodyStorageURI == nil ? nil : canonicalHTML,
                prerun: processedMessage.richContentPrerun,
                htmlContentHandler: htmlContentHandler
            )

            for attachmentInfo in processedMessage.attachmentInfo {
                self.createAttachment(
                    attachmentInfo,
                    for: message,
                    writtenInlineParts: inlinePartFiles,
                    in: context
                )
            }

            self.handoffOptimisticAttachmentStorage(
                remoteCommittedSendMutation,
                attachmentInfos: processedMessage.attachmentInfo,
                to: message,
                in: context
            )

            self.applyFastConversationListUpdateForNewMessage(
                message,
                in: conversation,
                hasInboxLabel: hasInboxLabel
            )
            // The inserted message, its anchored list relationship/List-Id,
            // and mutation-record deletion cross one context save together.
            // A crash before that save leaves the durable route available for
            // the next sync retry.
            let echoConversationIDs = self.consumeRemoteCommittedSendMutation(
                remoteCommittedSendMutation,
                persistedMessageConversationID: conversation.objectID,
                in: context
            )

            return MessageCreationResult(
                participantEmails: participantEmails,
                modifiedConversationID: conversation.objectID,
                echoConversationIDs: echoConversationIDs
            )
        }

        if !result.participantEmails.isEmpty {
            for email in result.participantEmails {
                await PersonCache.shared.invalidateEntry(for: email)
            }

            let photoPrefetcher = self.photoPrefetcher
            let participantEmails = result.participantEmails
            Task.detached(priority: .background) {
                await photoPrefetcher(participantEmails)
            }
        }

        await ModificationTracker.shared.trackModifiedConversations(
            result.echoConversationIDs.union([result.modifiedConversationID]),
            in: modificationTransaction
        )
    }
}
