import Foundation

/// What a send's failure does, decided from what was known when it failed
/// (architecture review 2026-11, outbound-and-actions#6).
///
/// The outcome matrix of a non-idempotent send, in one pure function:
/// `ComposeSendOrchestrator.executeInBackground` has one catch, which asks
/// this and calls the handlers. Until 2026-11-29 it had three catch arms, one
/// for each error class, each branching on the barrier, the disposition and a
/// relay flag of its own, so a fourth class or a reordered branch could read a
/// post-barrier failure as a pre-barrier one, give the content back to the
/// composer and let the user send it twice. The matrix itself is unchanged,
/// and is CLAUDE.md's "Outbound send" outcome rules:
///
/// - After the barrier (`transmissionAdmitted`), an ambiguous error or a
///   cancellation is "Delivery unknown", never resent; any other error is
///   Gmail's definite rejection, retained as "Not sent".
/// - Before it, an ambiguous error always rolls back. A cancellation rolls
///   back unless the request retains its failures
///   (`PreTransmissionFailureDisposition.retainAsNotSent`) and background time
///   expired with no teardown asked for. Any other error rolls back unless the
///   request retains its failures and no teardown was asked for.
///
/// Only the barrier's state decides which side a failure is on: the error's
/// class never does. And nothing here turns an ambiguous error into one that
/// is safe to send again: what an error proves is decided before it reaches
/// the orchestrator (`APIError.nonIdempotentSendProof`, the send service's
/// catches).
enum OutboundSendFailurePolicy {
    /// What the orchestrator's catch can tell about the error it caught.
    enum ErrorClass: Equatable, Sendable {
        /// `GmailSendService.SendError.ambiguousDelivery`: Gmail may have the message.
        case ambiguousDelivery
        /// A `CancellationError`: teardown, background-time expiry or a
        /// cancelled wait.
        case cancellation
        /// Anything else: a definite failure, whichever side of the barrier.
        case definiteFailure

        /// In the order the three catch arms matched: an ambiguous
        /// `SendError` first, then a cancellation.
        ///
        /// An error that is not a `SendError` is what a send service let through
        /// unclassified. `GmailSendService` lets none through after the barrier,
        /// but another `ComposeSendServicing` could, so after the barrier such an
        /// error is classified as the send service would have classified it
        /// (`APIError.nonIdempotentSendProof`, `GmailMessageSendError`,
        /// `GmailSendService.sendError(forUnclassifiedFailure:)`): a raw timeout
        /// there is "Delivery unknown", never a "Not sent" whose Edit and resend
        /// could deliver the message twice. Before the barrier it stays a
        /// definite failure, which the request's disposition decides: classified
        /// as ambiguous there, an offline chat reply would roll back instead of
        /// staying "Not sent" (architecture review 2026-11, outbound-and-actions#6).
        init(_ error: Error, transmissionAdmitted: Bool) {
            if let sendError = error as? GmailSendService.SendError {
                if case .ambiguousDelivery = sendError {
                    self = .ambiguousDelivery
                } else {
                    self = .definiteFailure
                }
            } else if error is CancellationError {
                self = .cancellation
            } else if transmissionAdmitted {
                self = Self.unclassifiedAfterTheBarrier(error)
            } else {
                self = .definiteFailure
            }
        }

        private static func unclassifiedAfterTheBarrier(_ error: Error) -> ErrorClass {
            if let sendError = error as? GmailMessageSendError {
                switch sendError {
                case .ambiguousDelivery:
                    return .ambiguousDelivery
                case .transmissionNotStarted:
                    return .definiteFailure
                }
            }
            if let apiError = error as? APIError {
                switch apiError.nonIdempotentSendProof {
                case .mayHaveCommitted:
                    return .ambiguousDelivery
                case .notCommitted:
                    return .definiteFailure
                }
            }
            if case .ambiguousDelivery = GmailSendService.sendError(forUnclassifiedFailure: error) {
                return .ambiguousDelivery
            }
            return .definiteFailure
        }
    }

    /// Why a failed send is kept as "Not sent".
    enum RetainReason: Equatable, Sendable {
        /// Gmail definitely rejected it after admission. The composer has
        /// already handed its content off.
        case rejectedAfterAdmission
        /// Background time ran out before the barrier, with no teardown:
        /// typically a reply parked offline in the connectivity wait when the
        /// phone was locked.
        case backgroundTimeExpiredBeforeTransmission
        /// It failed before the barrier, and its composer may already hold
        /// the next reply.
        case failedBeforeTransmission
    }

    enum Outcome: Equatable, Sendable {
        /// Record "Delivery unknown" and keep the message, never resent
        /// (`recordAmbiguousRemoteSend`), and succeed admission.
        case recordDeliveryUnknown
        /// Keep the message as definitely unsent
        /// (`retainDefinitelyUnsentOptimisticMessage`), and succeed admission.
        case retainAsNotSent(RetainReason)
        /// Roll the optimistic message back
        /// (`rollbackOptimisticMessageBeforeTransmission`), which resolves
        /// admission by what it did. A chat reply is kept as "Not sent"
        /// instead while another reply of the chat is unpersisted, which
        /// the orchestrator asks in the rollback's own main-actor turn
        /// (`OutboundMessageRequest.Reply.storedDraftIsHeld`).
        case rollBack
    }

    /// - Parameters:
    ///   - transmissionAdmitted: the transmission barrier's durable marker was
    ///     saved (`TransmissionBarrierState.isPersisted`), so Gmail may have
    ///     been sent the request.
    ///   - disposition: what the request does with a failure before the
    ///     barrier.
    ///   - teardownRequested: account teardown asked this send to stop before
    ///     admission (`ComposeSendCancellationRelay.teardownRequested`).
    ///   - backgroundTimeExpiredWithoutTeardown: OS background time ran out
    ///     and no teardown was asked for.
    static func outcome(
        for errorClass: ErrorClass,
        transmissionAdmitted: Bool,
        disposition: PreTransmissionFailureDisposition,
        teardownRequested: Bool,
        backgroundTimeExpiredWithoutTeardown: Bool
    ) -> Outcome {
        if transmissionAdmitted {
            switch errorClass {
            case .ambiguousDelivery, .cancellation:
                return .recordDeliveryUnknown
            case .definiteFailure:
                return .retainAsNotSent(.rejectedAfterAdmission)
            }
        }

        switch errorClass {
        case .ambiguousDelivery:
            return .rollBack
        case .cancellation:
            if disposition == .retainAsNotSent, backgroundTimeExpiredWithoutTeardown {
                return .retainAsNotSent(.backgroundTimeExpiredBeforeTransmission)
            }
            return .rollBack
        case .definiteFailure:
            if disposition == .retainAsNotSent, !teardownRequested {
                return .retainAsNotSent(.failedBeforeTransmission)
            }
            return .rollBack
        }
    }
}
