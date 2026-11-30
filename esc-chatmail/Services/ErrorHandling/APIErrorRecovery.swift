import Foundation

/// Recovery actions for sync/API errors. Produced canonically by
/// `APIError.recoveryAction`.
enum BackgroundSyncRecoveryAction {
    case retry
    case partialSync
    case tokenRefreshAndRetry
    case abort
    case abortNoRetry
}

extension APIError {
    /// Account-wide conditions that prove nothing about the individual Gmail
    /// resource being processed. Sync must abort without adding a per-message
    /// failure verdict or spending an abandoned-message retry.
    var isAccountScopedSyncAbort: Bool {
        switch self {
        case .authenticationError, .credentialsRevoked, .quotaExhausted:
            return true
        default:
            return false
        }
    }

    /// Canonical recovery classification for API errors. This is the single
    /// mapping; `RetryStrategy` and `MessageFetcher` derive their APIError
    /// decisions from it, so a new case only needs classifying here
    /// (exhaustive switch).
    var recoveryAction: BackgroundSyncRecoveryAction {
        switch self {
        case .historyIdExpired:
            return .partialSync
        case .authenticationError:
            // The client's in-loop 401 refresh already ran (or was already
            // consumed) by the time this error escapes, so recovery needs a
            // fresh token from the auth session, not a same-request retry.
            return .tokenRefreshAndRetry
        case .credentialsRevoked:
            return .abortNoRetry
        case .rateLimited, .timeout, .networkError:
            return .retry
        case .quotaExhausted:
            // Daily/project quota cannot recover within this run — abort and
            // let the next scheduled sync retry after the window resets.
            // Distinct from `.rateLimited` so future policy can defer longer;
            // must never be treated as a per-message permanent failure:
            // `MessageFetcher.fetchBatch` throws it instead of bucketing IDs,
            // and pending-action processing requeues and stops its run.
            return .abort
        case .serverError(let code):
            return code >= 500 ? .retry : .abort
        case .invalidURL, .invalidData, .invalidHistoryPageToken, .decodingError, .notFound:
            // Malformed requests/responses and missing resources repeat their
            // failure on retry.
            return .abort
        }
    }

    /// Whether the same request may be retried as-is, with no other
    /// intervention. Deliberately narrower than "not an abort":
    /// `.partialSync` and `.tokenRefreshAndRetry` recover by doing something
    /// different, so same-request retry loops must not spin on them.
    var isRetriableSameRequest: Bool {
        switch recoveryAction {
        case .retry:
            return true
        case .partialSync, .tokenRefreshAndRetry, .abort, .abortNoRetry:
            return false
        }
    }

    /// A server response that proves a non-idempotent request was rejected and
    /// may therefore be retried without risking duplicate remote work.
    var isDefiniteRetryableRejection: Bool {
        if case .rateLimited = self { return true }
        return false
    }

    /// What this error, thrown after messages.send's barrier, proves about
    /// whether Gmail committed the message. The one classification of an
    /// `APIError` on the send path: `GmailAPIClient.isAmbiguousSendFailure`
    /// and `GmailSendService.mapSendError` both read it.
    ///
    /// The switch is exhaustive and has no `default:` on purpose (architecture
    /// review 2026-11, invariant-enforcement#4). Until 2026-11-29 both switches
    /// listed the ambiguous cases and sent every other case to `default:`, as a
    /// definite rejection, so a case added later for an outcome that may have
    /// reached Gmail would have been shown as "Not sent", whose Edit and resend
    /// could deliver the message twice. A new case is a compile error here
    /// until someone decides what it proves.
    ///
    /// Only an error that proves Gmail did not commit the message is
    /// `.notCommitted`: a response refusing it, or a failure before any byte
    /// left the device. A case the send path never throws (the History ones)
    /// is `.mayHaveCommitted`, so that a send that ever throws it is never
    /// resent. This reads only what happened after the barrier: a failure
    /// before it arrives unclassified as `GmailMessageSendError
    /// .transmissionNotStarted`, and the request's
    /// `PreTransmissionFailureDisposition` decides it.
    var nonIdempotentSendProof: NonIdempotentSendProof {
        switch self {
        case .invalidURL:
            // No request was built.
            return .notCommitted
        case .networkError(let underlying):
            // Only connection establishment proves nothing reached Gmail.
            return ConnectionErrorDetector.isPreTransmissionError(underlying)
                ? .notCommitted
                : .mayHaveCommitted
        case .invalidData, .notFound:
            // A 4xx response, or a 2xx whose body is a Gmail error
            // (`performRequestWithRetry`): Gmail answered and refused it.
            return .notCommitted
        case .authenticationError, .credentialsRevoked, .rateLimited, .quotaExhausted:
            // 401, the refresh it led to, 429 and the rate and quota 403s:
            // each is Gmail refusing the request.
            return .notCommitted
        case .serverError, .timeout, .decodingError:
            // A 5xx, no answer in time, or a 2xx whose body did not decode:
            // Gmail may have committed the message first.
            return .mayHaveCommitted
        case .historyIdExpired, .invalidHistoryPageToken:
            // History alone throws these. Unknown on a send, so never resent.
            return .mayHaveCommitted
        }
    }
}

/// What a failure of a non-idempotent send proves about the message
/// (`APIError.nonIdempotentSendProof`).
enum NonIdempotentSendProof: Equatable, Sendable {
    /// Gmail refused the request, or it never left the device: nothing was
    /// committed, so the send is "Not sent" and the user's Edit and resend
    /// cannot deliver it twice.
    case notCommitted
    /// Gmail may have committed the message: "Delivery unknown", never resent.
    case mayHaveCommitted
}
