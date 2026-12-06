import Foundation
import CoreData

enum OutboundMessageRequest {
    case compose(Compose)
    case forward(Forward)
    case reply(Reply)

    struct AttachmentContext {
        let info: GmailSendService.AttachmentInfo
        let localAttachmentReference: LocalAttachmentReference
    }

    struct ReplyMetadata: Sendable {
        let recipientEmails: [String]
        let fromEmail: String
        let fromName: String?
        let subject: String?
        let threadId: String?
        let inReplyTo: String?
        let references: [String]
        let originalMessage: QuotedMessage?
    }

    struct ReplyContext {
        let conversationObjectID: NSManagedObjectID
        let replyingToMessageObjectID: NSManagedObjectID?
        let optimisticConversation: OptimisticConversationReference?
        let includesQuotedMessage: Bool
        let quotedHTMLResolver: ReplyQuotedHTMLResolver?
        let quotePreparation: Task<Void, Never>?

        init(
            conversationObjectID: NSManagedObjectID,
            replyingToMessageObjectID: NSManagedObjectID?,
            optimisticConversation: OptimisticConversationReference?,
            includesQuotedMessage: Bool = true,
            quotedHTMLResolver: ReplyQuotedHTMLResolver? = nil,
            quotePreparation: Task<Void, Never>? = nil
        ) {
            self.conversationObjectID = conversationObjectID
            self.replyingToMessageObjectID = replyingToMessageObjectID
            self.optimisticConversation = optimisticConversation
            self.includesQuotedMessage = includesQuotedMessage
            self.quotedHTMLResolver = quotedHTMLResolver
            self.quotePreparation = quotePreparation
        }
    }

    struct Compose {
        let recipientEmails: [String]
        let subject: String?
        let body: String
        let attachments: [AttachmentContext]
        let optimisticConversation: OptimisticConversationReference?
        /// The sheet's stored draft, which the send takes over (`ComposeDraftHandOff`).
        let composeDraft: ComposeDraftHandOff?

        init(
            recipientEmails: [String],
            subject: String?,
            body: String,
            attachments: [AttachmentContext],
            optimisticConversation: OptimisticConversationReference? = nil,
            composeDraft: ComposeDraftHandOff? = nil
        ) {
            self.recipientEmails = recipientEmails
            self.subject = subject
            self.body = body
            self.attachments = attachments
            self.optimisticConversation = optimisticConversation
            self.composeDraft = composeDraft
        }
    }

    struct Forward {
        let recipientEmails: [String]
        let subject: String?
        let body: String
        let attachments: [AttachmentContext]
        let forwardedPlainTextBody: String
        let forwardedHTMLBody: String?
        let forwardedInlineAttachmentInfos: [GmailSendService.AttachmentInfo]
        let optimisticConversation: OptimisticConversationReference?
        let inlineAttachments: [AttachmentContext]
        let recoveredMessageID: String?
        /// The sheet's stored draft, which the send takes over (`ComposeDraftHandOff`).
        let composeDraft: ComposeDraftHandOff?
        /// See `ComposeForwardModeContext.forwardedPlainBodyIsComplete`.
        let forwardedPlainBodyIsComplete: Bool?

        init(
            recipientEmails: [String],
            subject: String?,
            body: String,
            attachments: [AttachmentContext],
            forwardedPlainTextBody: String,
            forwardedHTMLBody: String?,
            forwardedInlineAttachmentInfos: [GmailSendService.AttachmentInfo],
            optimisticConversation: OptimisticConversationReference? = nil,
            inlineAttachments: [AttachmentContext] = [],
            recoveredMessageID: String? = nil,
            composeDraft: ComposeDraftHandOff? = nil,
            forwardedPlainBodyIsComplete: Bool? = nil
        ) {
            self.recipientEmails = recipientEmails
            self.subject = subject
            self.body = body
            self.attachments = attachments
            self.forwardedPlainTextBody = forwardedPlainTextBody
            self.forwardedHTMLBody = forwardedHTMLBody
            self.forwardedInlineAttachmentInfos = forwardedInlineAttachmentInfos
            self.optimisticConversation = optimisticConversation
            self.inlineAttachments = inlineAttachments
            self.recoveredMessageID = recoveredMessageID
            self.composeDraft = composeDraft
            self.forwardedPlainBodyIsComplete = forwardedPlainBodyIsComplete
        }
    }

    struct Reply {
        let context: ReplyContext
        let body: String
        let attachments: [AttachmentContext]
        let retryMetadata: ReplyMetadata?
        /// Chat replies pass `.retainAsNotSent`: their composer releases at
        /// optimistic persistence, so a rollback has no composer to return to.
        let preTransmissionFailureDisposition: PreTransmissionFailureDisposition
        /// Whether another reply of the chat has not made its optimistic
        /// message durable yet, asked in the main-actor turn a rollback of
        /// this one would be made (`ComposeSendOrchestrator`'s
        /// `handleDefiniteFailure`). Where it has, this reply is kept as "Not
        /// sent" instead: the rollback writes it into the conversation's
        /// stored draft, which that send's transaction removes whole
        /// (`ChatReplyDraftStore.remove`), and the message the rollback deleted
        /// was its other durable copy. A chat reply asks
        /// `ChatReplyComposerDirectory.hasUnpersistedSend(for:besides:)`,
        /// leaving out its own send; every other request answers no.
        let storedDraftIsHeld: @MainActor @Sendable () -> Bool

        init(
            context: ReplyContext,
            body: String,
            attachments: [AttachmentContext],
            retryMetadata: ReplyMetadata? = nil,
            preTransmissionFailureDisposition: PreTransmissionFailureDisposition = .rollBackToComposer,
            storedDraftIsHeld: @escaping @MainActor @Sendable () -> Bool = { false }
        ) {
            self.context = context
            self.body = body
            self.attachments = attachments
            self.retryMetadata = retryMetadata
            self.preTransmissionFailureDisposition = preTransmissionFailureDisposition
            self.storedDraftIsHeld = storedDraftIsHeld
        }
    }

    /// Compose and forward always roll back: ComposeView keeps its content
    /// (and its spinner) until transmission admission.
    var preTransmissionFailureDisposition: PreTransmissionFailureDisposition {
        switch self {
        case .compose, .forward:
            return .rollBackToComposer
        case .reply(let reply):
            return reply.preTransmissionFailureDisposition
        }
    }

    /// `Reply.storedDraftIsHeld`; compose and forward hold no stored reply
    /// draft and always answer no.
    var storedReplyDraftIsHeld: @MainActor @Sendable () -> Bool {
        switch self {
        case .compose, .forward:
            return { false }
        case .reply(let reply):
            return reply.storedDraftIsHeld
        }
    }

    /// Whether this send takes a turn in its conversation's
    /// `OutboundConversationSendSequencer` FIFO.
    ///
    /// Only chat replies do. The chat composer releases at optimistic
    /// persistence, so the user can tap a second reply while the first is
    /// still uploading; that is the reordering the FIFO exists to stop.
    /// ComposeView compose and forward hold their sheet and spinner until
    /// admission, so one of them parked behind a chat reply's photo upload
    /// kept the sheet open for the whole upload (and, backgrounded, could
    /// roll back at expiry). They neither wait on nor hold the turn; a compose
    /// that overtakes an earlier in-flight chat reply to the same people may
    /// land first in the transcript, accepted because it came from a
    /// different composer the user opened separately.
    var takesConversationSendTurn: Bool {
        switch self {
        case .compose, .forward:
            return false
        case .reply:
            return true
        }
    }
}

struct OutboundMessageResult {
    let optimisticMessageID: String
    let optimisticMessageObjectID: NSManagedObjectID
    let conversationReference: ConversationReference?
}

struct OutboundMessageReconciliationHooks: Sendable {
    struct Success: Sendable {
        let optimisticMessageID: String
        let sentMessageID: String
        let threadID: String
    }

    struct Failure: Sendable {
        let optimisticMessageID: String
        let errorDescription: String
    }

    struct Ambiguous: Sendable {
        let optimisticMessageID: String
    }

    let onSuccess: (@Sendable @MainActor (Success) -> Void)?
    let onFailure: (@Sendable @MainActor (Failure) -> Void)?
    let onAmbiguous: (@Sendable @MainActor (Ambiguous) -> Void)?

    init(
        onSuccess: (@Sendable @MainActor (Success) -> Void)?,
        onFailure: (@Sendable @MainActor (Failure) -> Void)?,
        onAmbiguous: (@Sendable @MainActor (Ambiguous) -> Void)? = nil
    ) {
        self.onSuccess = onSuccess
        self.onFailure = onFailure
        self.onAmbiguous = onAmbiguous
    }

    static let none = Self(onSuccess: nil, onFailure: nil, onAmbiguous: nil)
}

@MainActor
protocol OutboundMessageCoordinating: AnyObject {
    func checkDelivery() async throws
    /// Reports the persisted optimistic identity before awaiting local preflight,
    /// then returns only after durable transmission admission, or once a
    /// pre-barrier failure has been retained as "Not sent" (a
    /// `.retainAsNotSent` request's, a chat reply's while another reply of
    /// the chat is unpersisted, or one whose rollback could not hand the
    /// content back: `PreTransmissionRollbackOutcome.retainedAsNotSent`).
    ///
    /// A throw after `onOptimisticMessagePersisted` means the optimistic graph
    /// was rolled back (a `.rollBackToComposer` failure, or any pre-barrier
    /// cancellation, including account teardown), so the caller is again the
    /// only owner of the content it snapshotted.
    func send(
        preparing requestBuilder: @escaping @MainActor () async throws -> OutboundMessageRequest,
        reconciliationHooks: OutboundMessageReconciliationHooks,
        onOptimisticMessagePersisted: (@MainActor (OutboundMessageResult) -> Void)?
    ) async throws -> OutboundMessageResult?
}

extension OutboundMessageCoordinating {
    func checkDelivery() async throws {}

    func send(
        _ request: OutboundMessageRequest,
        reconciliationHooks: OutboundMessageReconciliationHooks
    ) async throws -> OutboundMessageResult? {
        try await send(
            preparing: { request },
            reconciliationHooks: reconciliationHooks,
            onOptimisticMessagePersisted: nil
        )
    }

    func send(
        _ request: OutboundMessageRequest,
        onOptimisticMessagePersisted: @escaping @MainActor (OutboundMessageResult) -> Void
    ) async throws -> OutboundMessageResult? {
        try await send(
            preparing: { request },
            reconciliationHooks: .none,
            onOptimisticMessagePersisted: onOptimisticMessagePersisted
        )
    }

    func send(_ request: OutboundMessageRequest) async throws -> OutboundMessageResult? {
        try await send(request, reconciliationHooks: .none)
    }

    func send(
        preparing requestBuilder: @escaping @MainActor () async throws -> OutboundMessageRequest
    ) async throws -> OutboundMessageResult? {
        try await send(
            preparing: requestBuilder,
            reconciliationHooks: .none,
            onOptimisticMessagePersisted: nil
        )
    }
}

protocol OutboundMessageSendServicing: ComposeSendServicing {
    @MainActor
    func createOptimisticMessage(
        to recipients: [String],
        body: String,
        subject: String?,
        threadId: String?,
        attachments: [OutboundMessageRequest.AttachmentContext],
        chatPreviewText: String?,
        senderEmail: String?,
        senderName: String?,
        optimisticConversation: OptimisticConversationReference?,
        replyMetadata: OutboundMessageRequest.ReplyMetadata?,
        forwardEnvelope: StoredForwardEnvelope?,
        composeDraft: ComposeDraftHandOff?
    ) async throws -> OptimisticSendHandle

    @MainActor
    func markAttachmentsAsUploading(
        references: [LocalAttachmentReference]
    )
}

extension GmailSendService: OutboundMessageSendServicing {}

@MainActor
final class OutboundMessageCoordinator: OutboundMessageCoordinating {
    private struct PreparedSend {
        let recipientEmails: [String]
        let body: String
        let subject: String?
        let htmlBody: String?
        let threadId: String?
        let attachments: [OutboundMessageRequest.AttachmentContext]
        let inlineAttachments: [OutboundMessageRequest.AttachmentContext]
        let chatPreviewText: String?
        let inlineAttachmentInfos: [GmailSendService.AttachmentInfo]
        let optimisticConversation: OptimisticConversationReference?
        let replyMetadata: OutboundMessageRequest.ReplyMetadata?
        let forwardEnvelope: StoredForwardEnvelope?
        let composeDraft: ComposeDraftHandOff?
        let preTransmissionFailureDisposition: PreTransmissionFailureDisposition
        let storedReplyDraftIsHeld: @MainActor @Sendable () -> Bool
        let takesConversationSendTurn: Bool

        var allAttachments: [OutboundMessageRequest.AttachmentContext] {
            attachments + inlineAttachments
        }
    }

    private struct OptimisticPreparation {
        let preparedSend: PreparedSend
        let handle: OptimisticSendHandle
        /// The send was stopped after its optimistic message was created and
        /// kept as "Not sent" instead of rolled back (`rollBackBeforeHandOff`).
        let isRetainedAsNotSent: Bool
    }

    private let sendService: any OutboundMessageSendServicing
    private let syncPerformer: IncrementalSyncPerforming
    private let messageFormatBuilder: MessageFormatBuilder
    private let outboundReplyContextBuilder: OutboundReplyContextBuilder
    private let mutationTracker: any OutboundSendMutationTracking
    private let outboundTaskRegistry: OutboundTaskRegistry
    private let sendSequencer: OutboundConversationSendSequencer
    private let networkPathMonitor: any OutboundNetworkPathMonitoring

    init(
        sendService: any OutboundMessageSendServicing,
        syncPerformer: IncrementalSyncPerforming,
        messageFormatBuilder: MessageFormatBuilder,
        outboundReplyContextBuilder: OutboundReplyContextBuilder,
        mutationTracker: any OutboundSendMutationTracking,
        outboundTaskRegistry: OutboundTaskRegistry? = nil,
        sendSequencer: OutboundConversationSendSequencer? = nil,
        networkPathMonitor: (any OutboundNetworkPathMonitoring)? = nil
    ) {
        self.sendService = sendService
        self.syncPerformer = syncPerformer
        self.messageFormatBuilder = messageFormatBuilder
        self.outboundReplyContextBuilder = outboundReplyContextBuilder
        self.mutationTracker = mutationTracker
        self.outboundTaskRegistry = outboundTaskRegistry ?? .shared
        self.sendSequencer = sendSequencer ?? .shared
        // Resolved here, not per send: the coordinator is built with the app's
        // dependencies, so the shared monitor starts at launch and has
        // normally reported a path before the first send consults it.
        self.networkPathMonitor = networkPathMonitor ?? OutboundNetworkPathMonitor.shared
    }

    func send(
        preparing requestBuilder: @escaping @MainActor () async throws -> OutboundMessageRequest,
        reconciliationHooks: OutboundMessageReconciliationHooks = .none,
        onOptimisticMessagePersisted: (@MainActor (OutboundMessageResult) -> Void)? = nil
    ) async throws -> OutboundMessageResult? {
        // Reserve before the first suspension point. Account teardown can then
        // close admission and await this preparation even if optimistic state
        // has not yet been created or the background task has not been handed off.
        guard let reservation = outboundTaskRegistry.reserve() else {
            throw CancellationError()
        }
        var didHandOffReservation = false
        defer {
            if !didHandOffReservation {
                outboundTaskRegistry.finish(reservation)
            }
        }

        let preparationTask: Task<OptimisticPreparation, Error> = Task { @MainActor in
            let request = try await requestBuilder()
            let preparedSend = try await prepare(request)
            try checkActive(reservation)
            guard !preparedSend.recipientEmails.isEmpty else {
                throw GmailSendService.SendError.noRecipients
            }
            // Refuse a threadless reply before the optimistic row exists. The
            // background worker refuses it too (`replyTargetUnavailable`), but
            // that is pre-barrier, where a chat reply is retained as "Not
            // sent": Edit and resend would rebuild the same threadless
            // envelope and fail the same way. Refused here, the composer keeps
            // the text and shows why.
            if let replyMetadata = preparedSend.replyMetadata {
                guard let threadId = replyMetadata.threadId?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !threadId.isEmpty else {
                    throw GmailSendService.SendError.replyTargetUnavailable
                }
            }

            let handle = try await sendService.createOptimisticMessage(
                to: preparedSend.recipientEmails,
                body: preparedSend.body,
                subject: preparedSend.subject,
                threadId: preparedSend.threadId,
                attachments: preparedSend.allAttachments,
                chatPreviewText: preparedSend.chatPreviewText,
                senderEmail: preparedSend.replyMetadata?.fromEmail,
                senderName: preparedSend.replyMetadata?.fromName,
                optimisticConversation: preparedSend.optimisticConversation,
                replyMetadata: preparedSend.replyMetadata,
                forwardEnvelope: preparedSend.forwardEnvelope,
                composeDraft: preparedSend.composeDraft
            )
            do {
                try checkActive(reservation)
            } catch {
                switch rollBackBeforeHandOff(
                    preparedSend,
                    optimisticMessageID: handle.optimisticMessageID,
                    reconciliationHooks: reconciliationHooks,
                    error: error
                ) {
                case .rolledBack:
                    throw error
                case .retainedAsNotSent:
                    return OptimisticPreparation(preparedSend: preparedSend, handle: handle, isRetainedAsNotSent: true)
                }
            }
            return OptimisticPreparation(preparedSend: preparedSend, handle: handle, isRetainedAsNotSent: false)
        }
        guard outboundTaskRegistry.ownPreparation(preparationTask, for: reservation) else {
            throw CancellationError()
        }
        let preparation = try await withTaskCancellationHandler {
            try await preparationTask.value
        } onCancel: {
            preparationTask.cancel()
        }
        let preparedSend = preparation.preparedSend
        let optimisticSendHandle = preparation.handle
        let optimisticMessageID = optimisticSendHandle.optimisticMessageID
        let optimisticResult = OutboundMessageResult(
            optimisticMessageID: optimisticMessageID,
            optimisticMessageObjectID: optimisticSendHandle.optimisticMessageObjectID,
            conversationReference: optimisticSendHandle.conversationReference
        )
        // Kept as "Not sent", the message owns the content: the caller is
        // told as when the orchestrator keeps a reply so, the persistence
        // callback and then the result, never a throw, which would give the
        // composer the reply the bubble still shows.
        if preparation.isRetainedAsNotSent {
            onOptimisticMessagePersisted?(optimisticResult)
            return optimisticResult
        }
        do {
            // MainActor serialization makes the following background-task
            // creation + registry handoff atomic with admission closure. MIME
            // and attachment preflight remain cancellable after this point.
            try checkActive(reservation)
        } catch {
            switch rollBackBeforeHandOff(
                preparedSend,
                optimisticMessageID: optimisticMessageID,
                reconciliationHooks: reconciliationHooks,
                error: error
            ) {
            case .rolledBack:
                throw error
            case .retainedAsNotSent:
                onOptimisticMessagePersisted?(optimisticResult)
                return optimisticResult
            }
        }

        mutationTracker.trackPendingMutation(
            .init(
                optimisticMessageID: optimisticMessageID,
                conversationReference: optimisticSendHandle.conversationReference
            )
        )
        if !preparedSend.allAttachments.isEmpty {
            sendService.markAttachmentsAsUploading(
                references: preparedSend.allAttachments.map(\.localAttachmentReference)
            )
        }

        let sendInput = ComposeSendOrchestrator.SendInput(
            recipientEmails: preparedSend.recipientEmails,
            body: preparedSend.body,
            htmlBody: preparedSend.htmlBody,
            subject: preparedSend.subject,
            attachmentInfos: preparedSend.attachments.map(\.info),
            inlineAttachmentInfos: preparedSend.inlineAttachmentInfos,
            replyMetadata: preparedSend.replyMetadata
        )

        let effectiveHooks = makeReconciliationHooks(reconciliationHooks)
        // Enqueued on the main actor right after the optimistic row was
        // created, so queue order is bubble order. The background operation
        // finishes the turn on every path. Chat replies only
        // (`takesConversationSendTurn`): compose and forward neither wait on
        // nor hold a turn.
        let sendOrderTurn = preparedSend.takesConversationSendTurn
            ? optimisticSendHandle.conversationReference.map {
                sendSequencer.enqueue(conversation: $0)
            }
            : nil
        let backgroundOperation = ComposeSendOrchestrator(
            sendService: sendService,
            syncPerformer: syncPerformer,
            networkPathMonitor: networkPathMonitor
        ).executeInBackground(
            input: sendInput,
            attachmentReferences: preparedSend.allAttachments.map(\.localAttachmentReference),
            optimisticMessageID: optimisticMessageID,
            reconciliationHooks: effectiveHooks,
            preTransmissionFailureDisposition: preparedSend.preTransmissionFailureDisposition,
            storedReplyDraftIsHeld: preparedSend.storedReplyDraftIsHeld,
            sendOrderTurn: sendOrderTurn,
            transmissionAdmission: { [sendService, outboundTaskRegistry] in
                try outboundTaskRegistry.admitTransmission(
                    reservation,
                    persistingMarker: {
                        try sendService.recordRemoteSendAdmission(
                            optimisticMessageID: optimisticMessageID
                        )
                    }
                )
            }
        )

        // The registry cancels the inner worker during preflight, then retains
        // this outer task as the drain owner once Gmail admission is durable.
        let remainsActive = outboundTaskRegistry.handOff(
            reservation,
            to: backgroundOperation.task,
            cancelBeforeTransmission: backgroundOperation.cancelBeforeTransmission
        )
        didHandOffReservation = true
        guard remainsActive else {
            throw CancellationError()
        }

        // The optimistic graph and recovery record are durable, and the
        // registry now owns preflight cleanup. Publish the stable identity
        // before yielding for transmission admission so chat can materialize
        // and anchor the exact row while MIME work continues.
        onOptimisticMessagePersisted?(optimisticResult)

        // A `.rollBackToComposer` caller (ComposeView) clears its composer
        // only after all local preflight has completed and the optimistic
        // graph + ambiguity marker are durable at final Gmail request
        // admission; failures before admission propagate while that composer
        // still owns the user's content. A `.retainAsNotSent` caller (the chat
        // reply bar) has already released its composer at the callback above;
        // its send-path failures resolve admission here as a retained "Not
        // sent" row instead of throwing.
        try await backgroundOperation.waitForTransmissionAdmission()

        return optimisticResult
    }

    func checkDelivery() async throws {
        try await syncPerformer.performIncrementalSync()
    }

    private func checkActive(_ reservation: OutboundSendReservation) throws {
        try Task.checkCancellation()
        guard outboundTaskRegistry.isActive(reservation) else {
            throw CancellationError()
        }
    }

    /// The rollback of a send stopped after its optimistic message was
    /// created and before its hand-off (account teardown, or its own task
    /// cancelled), under the rule of every rollback before the barrier
    /// (`ComposeSendOrchestrator.rollBackBeforeTransmission`). Until
    /// 2026-12-02 these two rollbacks called the send service's rollback
    /// directly (architecture review 2026-11, mac-platform#3's follow-ups):
    /// one made while another reply of the chat was unpersisted wrote the
    /// reply into the stored draft that send's transaction then removed, and
    /// one that could not write the draft kept the "Not sent" bubble and
    /// still threw, so the composer got the reply back too.
    private func rollBackBeforeHandOff(
        _ preparedSend: PreparedSend,
        optimisticMessageID: String,
        reconciliationHooks: OutboundMessageReconciliationHooks,
        error: Error
    ) -> PreTransmissionRollbackOutcome {
        ComposeSendOrchestrator.rollBackBeforeTransmission(
            sendService: sendService,
            optimisticMessageID: optimisticMessageID,
            attachmentReferences: preparedSend.allAttachments.map(\.localAttachmentReference),
            storedReplyDraftIsHeld: preparedSend.storedReplyDraftIsHeld,
            reconciliationHooks: reconciliationHooks,
            error: error
        )
    }

    private func prepare(_ request: OutboundMessageRequest) async throws -> PreparedSend {
        switch request {
        case .compose(let compose):
            let body = normalizedBody(compose.body)
            return PreparedSend(
                recipientEmails: compose.recipientEmails,
                body: body,
                subject: normalizedSubject(compose.subject),
                htmlBody: nil,
                threadId: nil,
                attachments: compose.attachments,
                inlineAttachments: [],
                chatPreviewText: optimisticChatPreviewText(from: body),
                inlineAttachmentInfos: [],
                optimisticConversation: compose.optimisticConversation,
                replyMetadata: nil,
                forwardEnvelope: nil,
                composeDraft: compose.composeDraft,
                preTransmissionFailureDisposition: request.preTransmissionFailureDisposition,
                storedReplyDraftIsHeld: request.storedReplyDraftIsHeld,
                takesConversationSendTurn: request.takesConversationSendTurn
            )

        case .forward(let forward):
            let userBody = normalizedBody(forward.body)
            let body: String
            if userBody.isEmpty {
                body = forward.forwardedPlainTextBody
            } else if forward.forwardedPlainTextBody.isEmpty {
                body = userBody
            } else {
                body = "\(userBody)\n\n\(forward.forwardedPlainTextBody)"
            }

            let htmlBody: String?
            if let forwardedHTMLBody = forward.forwardedHTMLBody {
                htmlBody = messageFormatBuilder.buildFinalHTMLForForward(
                    userContent: userBody,
                    forwardedHTML: forwardedHTMLBody
                )
            } else {
                htmlBody = messageFormatBuilder.generateHTMLFromPlainText(body)
            }

            return PreparedSend(
                recipientEmails: forward.recipientEmails,
                body: body,
                subject: normalizedSubject(forward.subject),
                htmlBody: htmlBody,
                threadId: nil,
                attachments: forward.attachments,
                inlineAttachments: forward.inlineAttachments,
                chatPreviewText: optimisticChatPreviewText(from: userBody),
                inlineAttachmentInfos: forward.forwardedInlineAttachmentInfos,
                optimisticConversation: forward.optimisticConversation,
                replyMetadata: nil,
                forwardEnvelope: StoredForwardEnvelope(
                    recipientEmails: forward.recipientEmails,
                    subject: normalizedSubject(forward.subject),
                    authoredBody: userBody,
                    forwardedPlainTextBody: forward.forwardedPlainTextBody,
                    forwardedHTMLBody: forward.forwardedHTMLBody,
                    replacingUnsentMessageID: forward.recoveredMessageID,
                    forwardedPlainBodyIsComplete: forward.forwardedPlainBodyIsComplete
                ),
                composeDraft: forward.composeDraft,
                preTransmissionFailureDisposition: request.preTransmissionFailureDisposition,
                storedReplyDraftIsHeld: request.storedReplyDraftIsHeld,
                takesConversationSendTurn: request.takesConversationSendTurn
            )

        case .reply(let reply):
            let body = normalizedBody(reply.body)
            let metadata: OutboundMessageRequest.ReplyMetadata
            if let retryMetadata = reply.retryMetadata {
                try outboundReplyContextBuilder.validateRecoveredReply(retryMetadata, context: reply.context)
                metadata = retryMetadata
            } else {
                metadata = try await outboundReplyContextBuilder.buildReplyMetadata(reply.context)
            }

            return PreparedSend(
                recipientEmails: metadata.recipientEmails,
                body: body,
                subject: metadata.subject,
                htmlBody: nil,
                threadId: metadata.threadId,
                attachments: reply.attachments,
                inlineAttachments: [],
                chatPreviewText: optimisticChatPreviewText(from: body),
                inlineAttachmentInfos: [],
                optimisticConversation: reply.context.optimisticConversation,
                replyMetadata: metadata,
                forwardEnvelope: nil,
                composeDraft: nil,
                preTransmissionFailureDisposition: request.preTransmissionFailureDisposition,
                storedReplyDraftIsHeld: request.storedReplyDraftIsHeld,
                takesConversationSendTurn: request.takesConversationSendTurn
            )
        }
    }

    private func normalizedBody(_ body: String) -> String {
        body.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func normalizedSubject(_ subject: String?) -> String? {
        guard let subject, !subject.isEmpty else {
            return nil
        }

        return subject
    }

    private func optimisticChatPreviewText(from text: String) -> String? {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedText.isEmpty ? nil : trimmedText
    }

    private func makeReconciliationHooks(
        _ externalHooks: OutboundMessageReconciliationHooks
    ) -> OutboundMessageReconciliationHooks {
        OutboundMessageReconciliationHooks(
            onSuccess: { [weak mutationTracker] success in
                mutationTracker?.reconcileSuccess(success)
                externalHooks.onSuccess?(success)
            },
            onFailure: { [weak mutationTracker] failure in
                mutationTracker?.reconcileFailure(failure)
                externalHooks.onFailure?(failure)
            },
            onAmbiguous: { [weak mutationTracker] ambiguous in
                mutationTracker?.reconcileAmbiguous(ambiguous)
                externalHooks.onAmbiguous?(ambiguous)
            }
        )
    }
}
