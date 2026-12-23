import CoreData
import Foundation

/// An optimistic send's graph built and saved off the main actor (architecture review 2026-11,
/// concurrency-model#3 step 3, Part B): the writer path `OptimisticSendWriteRoutePolicy` takes
/// for a send that names only stored rows, with nothing unsaved in the view context, and adds no
/// attachment unless it is a chat reply's, whose files' rows its composer has stored
/// (`DraftAttachmentRowWriter`; concurrency-model#3 (D)). Every other send takes today's path,
/// `createOptimisticMessageWithoutCleanupInterleaving`, unchanged.
///
/// Measured on the iOS 27.0 simulator with the S2 store (120,000 messages), main at a6d8a114: an
/// optimistic send to a new recipient, repeated every 5 ms while another context saved a change
/// to all 20,000 messages of the largest conversation (a read-state change, INBOX taken off them,
/// INBOX put back), blocked the main thread for up to 743 to 1,321 ms in each round; alone it
/// blocked it for at most 0.5 ms. Reads on the main thread beside the same commits took at most
/// 2.1 ms. The wait is the main-actor save meeting the other context's write transaction.
///
/// The build is the view-context path's, rule for rule, on a fresh private context of the store
/// (`ViewContextMergingWriter`), and runs where that one does: inside the cleanup-sensitive gate
/// and the anchored conversations' turns, after `adoptStoredArchiveState`, so the gate-then-turns
/// order and the archive read are the same. What it keeps:
/// - the anchor: an existing conversation is refused where deleted or a retained drained shell;
///   a participant hash finds or creates through the same routing policy, reactivating an
///   archived conversation, hashed with `AliasManager.getAliases(from:)` read on the view context
///   before the write;
/// - `hasInbox` is never set;
/// - a chat reply's attachments become the message's, `queued`, and the message `hasAttachments`;
///   a row the store no longer has fails the graph, as the view-context path's save does;
/// - the deterministic Message-ID, the From identity and the stamp (`OptimisticSendStampPolicy`);
/// - the `OutboundSendMutationRecord`, its rollback snapshot (read from the store's committed
///   values, as the view context's are after `adoptStoredArchiveState`) and the envelope, and a
///   reply's draft removed, all in the graph's one save.
/// A write that throws saves nothing, so there is nothing to roll back; it throws the error the
/// view-context path throws at the same step.
extension GmailSendService {
    /// Everything the graph is built from, read on the main actor first.
    struct OffMainOptimisticGraphRequest: Sendable {
        enum Target: Sendable {
            case existingConversation(NSManagedObjectID)
            case participantHash(String, myAliases: Set<String>)
        }

        let target: Target
        let messageID: String
        let recipients: [String]
        let body: String
        let subject: String?
        let threadId: String?
        /// The send's attachments, stored rows all (`OptimisticSendWriteRouteInputs.attachmentsAreStoredRows`).
        let attachmentObjectIDs: [NSManagedObjectID]
        /// Already trimmed (`optimisticChatPreviewText`).
        let chatPreviewText: String?
        /// `senderEmail ?? authSession.userEmail`.
        let senderEmail: String?
        /// `senderName ?? authSession.userName`.
        let senderName: String?
        /// `optimisticConversationDisplayName(for:)`.
        let conversationDisplayName: String
        /// `OptimisticSendStampPolicy.startingNow`, read in the gate and the turns.
        let now: Date
        /// The record's envelope: a forward's, or a reply's.
        let envelopeData: Data?
        /// A reply's: its conversation's draft is removed in the graph's save.
        let removesReplyDraft: Bool
    }

    struct OffMainOptimisticGraph: Sendable {
        let messageObjectID: NSManagedObjectID
        let conversationObjectID: NSManagedObjectID
    }

    /// Why a graph was not built, mapped to what the view-context path logs and throws at the
    /// same step (`createOptimisticMessageOffMain`).
    enum OffMainOptimisticGraphFailure: Error {
        /// The existing conversation is not in the store.
        case conversationNotFound
        /// The existing conversation is deleted or a retained drained shell.
        case conversationUnavailable
        /// The participant-hash lookup or creation threw this, which the view-context path
        /// passes on as it is.
        case anchorFailed(Error)
        /// The participants or the permanent IDs threw.
        case preparationFailed(Error)
        /// The record or the draft's removal threw.
        case persistenceFailed(Error)
    }

    /// Builds and saves the graph off the main actor and merges it into the view context, then
    /// answers the send's handle, whose rows the view context then has, as after the
    /// view-context path's save. Called inside the gate and the anchored turns.
    @MainActor
    func writeOptimisticGraphOffMain(_ request: OffMainOptimisticGraphRequest) async throws -> OptimisticSendHandle {
        let graph: OffMainOptimisticGraph
        do {
            let willSave = offMainGraphWillSave
            graph = try await ViewContextMergingWriter(viewContext: viewContext).write { context in
                let graph = try Self.buildOptimisticGraph(request, in: context)
                willSave?(context)
                return graph
            }
        } catch OffMainOptimisticGraphFailure.conversationNotFound {
            Log.error("Failed to resolve existing conversation for optimistic message", category: .message)
            throw SendError.conversationNotFound
        } catch OffMainOptimisticGraphFailure.conversationUnavailable {
            Log.warning("Blocked optimistic reply insertion into an invalid conversation anchor", category: .message)
            throw SendError.replyConversationUnavailable
        } catch OffMainOptimisticGraphFailure.anchorFailed(let error) {
            throw error
        } catch OffMainOptimisticGraphFailure.preparationFailed(let error) {
            Log.error("Failed to prepare optimistic send graph", category: .message, error: error)
            throw SendError.optimisticCreationFailed
        } catch OffMainOptimisticGraphFailure.persistenceFailed(let error) {
            Log.error("Failed to persist optimistic send state", category: .message, error: error)
            throw SendError.optimisticCreationFailed
        } catch {
            // The writer's save, or the view context with no store.
            Log.error("Failed to persist optimistic send state", category: .message, error: error)
            throw SendError.optimisticCreationFailed
        }
        return OptimisticSendHandle(
            optimisticMessageID: request.messageID,
            optimisticMessageObjectID: graph.messageObjectID,
            conversationReference: ConversationReference(objectID: graph.conversationObjectID)
        )
    }

    /// Builds the graph on `context`, which the caller saves.
    static func buildOptimisticGraph(
        _ request: OffMainOptimisticGraphRequest,
        in context: NSManagedObjectContext
    ) throws -> OffMainOptimisticGraph {
        defer { PersonFactory.resetCache(in: context) }

        let snippet = String(request.body.prefix(120))
        // The user's own typed text: no sender.
        let cleanedSnippet = EmailTextProcessor.createCleanSnippet(
            from: request.body,
            maxLength: Int.max,
            firstSentenceOnly: false,
            sender: .unknown
        )

        let conversation: Conversation
        switch request.target {
        case .existingConversation(let objectID):
            guard let fetched = try? context.existingObject(with: objectID) as? Conversation else {
                throw OffMainOptimisticGraphFailure.conversationNotFound
            }
            guard !fetched.isDeleted, !fetched.isRetainedDrainedShell else {
                throw OffMainOptimisticGraphFailure.conversationUnavailable
            }
            conversation = fetched
        case .participantHash(let participantHash, let myAliases):
            do {
                conversation = try findOrCreateOptimisticConversation(
                    participantHash: participantHash,
                    recipients: request.recipients,
                    myAliases: myAliases,
                    displayName: request.conversationDisplayName,
                    initialLastMessageDate: request.now,
                    in: context
                )
            } catch {
                throw OffMainOptimisticGraphFailure.anchorFailed(error)
            }
        }
        let stamp = OptimisticSendStampPolicy.stamp(
            now: request.now,
            lastMessageDate: conversation.isInserted ? nil : conversation.lastMessageDate
        )

        let message = Message(context: context)
        message.id = request.messageID
        message.isFromMe = true
        message.internalDate = stamp
        message.snippet = snippet
        message.cleanedSnippet = cleanedSnippet
        message.chatPreviewText = request.chatPreviewText
        message.bodyText = request.body
        message.gmThreadId = request.threadId ?? ""
        message.subject = request.subject
        message.messageId = MimeBuilder.messageId(forOptimisticMessageID: request.messageID)
        message.senderEmail = request.senderEmail
        if let senderEmail = request.senderEmail {
            message.senderName = EmailNormalizer.extractDisplayName(
                from: MimeBuilder.formatFromHeader(email: senderEmail, name: request.senderName)
            )
        }
        message.listId = conversation.listId
        let attachments: [Attachment]
        do {
            attachments = try request.attachmentObjectIDs.map { objectID in
                guard let attachment = try context.existingObject(with: objectID) as? Attachment else {
                    throw SendError.optimisticCreationFailed
                }
                return attachment
            }
        } catch {
            throw OffMainOptimisticGraphFailure.preparationFailed(error)
        }
        message.hasAttachments = !attachments.isEmpty
        for attachment in attachments {
            attachment.message = message
            attachment.state = .queued
        }
        message.conversation = conversation

        conversation.lastMessageDate = stamp
        conversation.snippet = message.conversationPreviewText
        // IMPORTANT: do NOT set conversation.hasInbox = true here for outgoing messages

        do {
            let participants = try createOptimisticMessageParticipants(
                recipients: request.recipients,
                senderEmail: request.senderEmail,
                senderName: request.senderName,
                for: message,
                in: context
            )
            // Before the snapshot, as on the view context: its conversation URI is the row's
            // permanent one.
            try context.obtainPermanentIDs(
                for: optimisticGraphObjects(
                    conversation: conversation,
                    message: message,
                    attachments: attachments,
                    participants: participants
                )
                .filter { $0.managedObjectContext === context && $0.objectID.isTemporaryID }
            )
        } catch {
            throw OffMainOptimisticGraphFailure.preparationFailed(error)
        }
        do {
            let snapshot = OptimisticSendMutationSnapshot(
                optimisticMessageID: request.messageID,
                conversation: conversation,
                createdAt: stamp
            )
            let record = OutboundSendMutationRecord(context: context)
            snapshot.apply(to: record)
            if let envelopeData = request.envelopeData {
                record.replyEnvelopeData = envelopeData
            }
            if request.removesReplyDraft, let conversationID = snapshot.conversationID {
                try removeReplyDraft(conversationID: conversationID, in: context)
            }
        } catch {
            throw OffMainOptimisticGraphFailure.persistenceFailed(error)
        }

        return OffMainOptimisticGraph(
            messageObjectID: message.objectID,
            conversationObjectID: conversation.objectID
        )
    }

    /// The participant-hash anchor's lookup and creation, with the display name read first.
    /// `findOrCreateOptimisticConversation(participantHash:recipients:myAliases:initialLastMessageDate:in:)`,
    /// the view-context path's, is this with the name read from the session.
    static func findOrCreateOptimisticConversation(
        participantHash: String,
        recipients: [String],
        myAliases: Set<String>,
        displayName: String,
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
            existingConversation.displayName = displayName
            return existingConversation
        }

        let setIdentity = makeRecipientParticipantSetIdentity(recipients: recipients, myAliases: myAliases)
            ?? makeParticipantSetIdentity(normalizedEmails: [], myAliases: myAliases)
        let conversation = try ConversationFactory.create(
            for: makeConversationIdentity(from: setIdentity),
            initialLastMessageDate: initialLastMessageDate,
            in: context
        )
        conversation.displayName = displayName
        return conversation
    }

    /// `ChatReplyDraftStore.remove(conversationID:)`, which is main-actor isolated, on
    /// `context`: the reply's draft leaves in the graph's save, its attachments released first,
    /// after the send's own have become the message's, as on the view-context path.
    private static func removeReplyDraft(conversationID: UUID, in context: NSManagedObjectContext) throws {
        let request = NSFetchRequest<ChatReplyDraft>(entityName: "ChatReplyDraft")
        request.predicate = NSPredicate(format: "conversationId == %@", conversationID as CVarArg)
        request.fetchLimit = 1
        guard let record = try context.fetch(request).first else { return }
        record.attachments = []
        context.delete(record)
    }

    /// The view-context path's `createOptimisticMessageParticipants`, on `context`.
    private static func createOptimisticMessageParticipants(
        recipients: [String],
        senderEmail: String?,
        senderName: String?,
        for message: Message,
        in context: NSManagedObjectContext
    ) throws -> [MessageParticipant] {
        message.rawToHeader = recipients.map(MimeBuilder.sanitizeHeaderValue).joined(separator: ", ")
        message.rawCcHeader = ""
        var participants: [MessageParticipant] = []
        if let senderEmail {
            let fromHeader = MimeBuilder.formatFromHeader(email: senderEmail, name: senderName)
            guard let participant = try MessageParticipantFactory.create(
                from: fromHeader,
                kind: .from,
                for: message,
                in: context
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
                in: context
            ) else {
                throw SendError.optimisticCreationFailed
            }
            participants.append(participant)
        }
        return participants
    }

    /// The view-context path's `optimisticGraphObjects`.
    private static func optimisticGraphObjects(
        conversation: Conversation,
        message: Message,
        attachments: [Attachment],
        participants: [MessageParticipant]
    ) -> [NSManagedObject] {
        var objects: [NSManagedObject] = [conversation, message]
        objects.append(contentsOf: attachments)
        if let conversationParticipants = conversation.participants {
            objects.append(contentsOf: conversationParticipants)
            objects.append(contentsOf: conversationParticipants.compactMap(\.person))
        }
        objects.append(contentsOf: participants)
        objects.append(contentsOf: participants.compactMap(\.person))
        var seen = Set<ObjectIdentifier>()
        return objects.filter { seen.insert(ObjectIdentifier($0)).inserted }
    }
}
