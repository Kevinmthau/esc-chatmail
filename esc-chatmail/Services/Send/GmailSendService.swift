import Foundation
import Combine
import CoreData

/// Service for sending emails via Gmail API.
///
/// The service is split across multiple files for organization:
/// - `GmailSendService.swift` - Core sending logic
/// - `GmailSendModels.swift` - SendResult, AttachmentInfo, SendError types
/// - `GmailSendService+Attachments.swift` - Attachment handling
/// - `GmailSendService+OptimisticUpdates.swift` - Optimistic UI message management
/// - `GmailSendService+OffMainOptimisticGraph.swift` - The optimistic graph built and saved off the main actor
final class GmailSendService: ObservableObject {

    // MARK: - Properties

    let apiClient: any GmailAPIClientProtocol
    let authSession: AuthSession
    let viewContext: NSManagedObjectContext
    let conversationMutationSerializer: ConversationRollupMutationSerializer
    /// Called once an optimistic send has queued for the turns of the
    /// conversations it may anchor to. Nil in the app: a test learns from it
    /// that a send is waiting behind an Archive, with no sleep.
    let anchorTurnDidEnqueue: (@Sendable () async -> Void)?
    /// The readings an optimistic send's stamp starts from (`OptimisticSendStampPolicy`).
    let stampClock: OptimisticSendClock
    /// Which context an optimistic send's graph is written through
    /// (`OptimisticSendWriteRoutePolicy` in the app). A test records the answer, or keeps every
    /// send on the view context.
    let optimisticWriteRoute: @MainActor @Sendable (OptimisticSendWriteRouteInputs) -> OptimisticSendWriteRoute
    /// Runs on the writer's queue just before an optimistic graph built off the main actor is
    /// saved (`writeOptimisticGraphOffMain`). Nil in the app: a test tells which thread saved.
    let offMainGraphWillSave: (@Sendable (NSManagedObjectContext) -> Void)?
    /// The compose drafts whose sends' optimistic saves deleted them, by optimistic message ID,
    /// for a rollback to the composer to write back in its own save (`ComposeDraftHandOff`).
    /// Forgotten at transmission admission, after which no send is rolled back, and when the
    /// send is retained as Not sent instead.
    @MainActor var composeDraftsAwaitingAdmission: [String: ComposeDraftHandOff] = [:]

    // MARK: - Initialization

    @MainActor init(
        viewContext: NSManagedObjectContext,
        apiClient: (any GmailAPIClientProtocol)? = nil,
        authSession: AuthSession? = nil,
        conversationMutationSerializer: ConversationRollupMutationSerializer = .shared,
        anchorTurnDidEnqueue: (@Sendable () async -> Void)? = nil,
        stampClock: OptimisticSendClock = OptimisticSendClock(),
        optimisticWriteRoute: @escaping @MainActor @Sendable (OptimisticSendWriteRouteInputs) -> OptimisticSendWriteRoute = {
            OptimisticSendWriteRoutePolicy.route(for: $0)
        },
        offMainGraphWillSave: (@Sendable (NSManagedObjectContext) -> Void)? = nil
    ) {
        self.viewContext = viewContext
        self.apiClient = apiClient ?? GmailAPIClient.shared
        self.authSession = authSession ?? .shared
        self.conversationMutationSerializer = conversationMutationSerializer
        self.anchorTurnDidEnqueue = anchorTurnDidEnqueue
        self.stampClock = stampClock
        self.optimisticWriteRoute = optimisticWriteRoute
        self.offMainGraphWillSave = offMainGraphWillSave
    }

    // MARK: - Public API

    /// Sends a new email (not a reply).
    ///
    /// `messageId` and `beforeTransmission` have no defaults, here and on
    /// `sendReply` (architecture review 2026-11, invariant-enforcement#4).
    /// `messageId` is the deterministic RFC Message-ID
    /// (`MimeBuilder.messageId(forOptimisticMessageID:)`) by which sync
    /// matches the echo; defaulted to nil, a direct caller's send got a random
    /// one, whose echo matched nothing. `beforeTransmission` is the
    /// transmission barrier, which records the durable admission marker;
    /// defaulted to `{}`, a direct caller's send had none.
    nonisolated func sendNew(
        to recipients: [String],
        body: String,
        htmlBody: String? = nil,
        subject: String? = nil,
        attachmentInfos: [AttachmentInfo] = [],
        inlineAttachmentInfos: [AttachmentInfo] = [],
        messageId: String,
        beforeTransmission: @Sendable () async throws -> Void
    ) async throws -> SendResult {
        let (fromEmail, fromName) = await MainActor.run { (authSession.userEmail, authSession.userName) }
        guard let fromEmail = fromEmail else {
            throw SendError.authenticationFailed
        }

        let attachmentData = try await prepareAttachmentInfos(attachmentInfos)
        let inlineAttachmentData = try await prepareInlineAttachmentInfos(inlineAttachmentInfos)
        let mimeData = MimeBuilder.buildNew(
            to: recipients,
            from: fromEmail,
            fromName: fromName,
            body: body,
            htmlBody: htmlBody,
            subject: subject,
            attachments: attachmentData,
            inlineAttachments: inlineAttachmentData,
            messageId: messageId
        )

        return try await sendMessage(
            mimeData: mimeData,
            threadId: nil,
            beforeTransmission: beforeTransmission
        )
    }

    /// Sends a reply to an existing thread.
    nonisolated func sendReply(
        to recipients: [String],
        fromEmail: String? = nil,
        fromName: String? = nil,
        body: String,
        subject: String,
        threadId: String,
        inReplyTo: String?,
        references: [String],
        originalMessage: QuotedMessage? = nil,
        attachmentInfos: [AttachmentInfo] = [],
        messageId: String,
        beforeTransmission: @Sendable () async throws -> Void
    ) async throws -> SendResult {
        let sessionFrom = await MainActor.run { (authSession.userEmail, authSession.userName) }
        let resolvedFromEmail = fromEmail ?? sessionFrom.0
        let resolvedFromName = fromName ?? sessionFrom.1
        guard let resolvedFromEmail else {
            throw SendError.authenticationFailed
        }

        let attachmentData = try await prepareAttachmentInfos(attachmentInfos)
        let mimeData = MimeBuilder.buildReply(
            to: recipients,
            from: resolvedFromEmail,
            fromName: resolvedFromName,
            body: body,
            subject: subject,
            inReplyTo: inReplyTo,
            references: references,
            originalMessage: originalMessage,
            attachments: attachmentData,
            messageId: messageId
        )

        return try await sendMessage(
            mimeData: mimeData,
            threadId: threadId,
            beforeTransmission: beforeTransmission
        )
    }

    // MARK: - Private

    /// Sends the MIME-encoded message to Gmail API.
    private nonisolated func sendMessage(
        mimeData: Data,
        threadId: String?,
        beforeTransmission: @Sendable () async throws -> Void
    ) async throws -> SendResult {
        Log.debug("Sending MIME message (\(mimeData.count) bytes)", category: .api)

        do {
            let response = try await apiClient.sendMessage(
                mimeData: mimeData,
                threadId: threadId,
                beforeTransmission: beforeTransmission
            )

            Log.info("Message sent - ID: \(response.id)", category: .api)
            return SendResult(messageId: response.id, threadId: response.threadId)
        } catch let error as GmailMessageSendError {
            switch error {
            case .transmissionNotStarted(let underlying):
                throw underlying
            case .ambiguousDelivery:
                throw SendError.ambiguousDelivery(error.localizedDescription)
            }
        } catch let error as APIError {
            throw Self.mapSendError(error)
        } catch is CancellationError {
            // A custom API client may surface cancellation directly. Once the
            // call began, conservatively preserve it as an ambiguous send.
            throw SendError.ambiguousDelivery("Gmail may have accepted the message before cancellation")
        } catch {
            throw Self.sendError(forUnclassifiedFailure: error)
        }
    }

    /// An `APIError` the client let through as raw. The real client wraps
    /// every ambiguous one, so this is asked only of a definite rejection or of
    /// a custom client's error, and the classification is
    /// `APIError.nonIdempotentSendProof`'s, never a list of its own: until
    /// 2026-11-29 this switch listed the ambiguous cases and sent the rest to
    /// `default:` as definite, beside a second such list in the client.
    nonisolated static func mapSendError(_ error: APIError) -> SendError {
        switch error.nonIdempotentSendProof {
        case .mayHaveCommitted:
            return .ambiguousDelivery(error.localizedDescription)
        case .notCommitted:
            // The words alone are chosen here; the classification is above.
            switch error {
            case .authenticationError:
                return .authenticationFailed
            case .invalidURL:
                return .apiError("Invalid API URL")
            default:
                return .apiError(error.localizedDescription)
            }
        }
    }

    /// An error after the call began that is neither the client's
    /// `GmailMessageSendError` nor an `APIError` nor a cancellation. Only what
    /// proves Gmail did not commit the message is a definite failure: a
    /// connection-establishment error, which no byte got past, or the retry
    /// engine's cancellation between attempts (`RetryCancelledBeforeRetransmission`),
    /// which comes only after every earlier attempt was refused (a 429, a 401) or
    /// never transmitted, so bytes of an earlier attempt may have reached Gmail but
    /// Gmail committed none of them. Anything else is "Delivery unknown"
    /// (architecture review 2026-11, invariant-enforcement#4). Until
    /// 2026-11-29 every such error was definite, so an unknown error from a
    /// custom client after the barrier was retained as "Not sent", whose Edit
    /// and resend could deliver the message twice. The real client already
    /// wraps every other error as `.ambiguousDelivery`
    /// (`GmailAPIClient.isAmbiguousSendFailure`), so for it nothing changed.
    nonisolated static func sendError(forUnclassifiedFailure error: Error) -> SendError {
        if error is GmailAPIClient.RetryCancelledBeforeRetransmission
            || ConnectionErrorDetector.isPreTransmissionError(error) {
            return .apiError(error.localizedDescription)
        }
        return .ambiguousDelivery(error.localizedDescription)
    }
}
