import Foundation

/// Whether the mailbox's sync is failing, from `MailboxHealth` (architecture review 2026-11,
/// observability-errors#2). `SyncEngine` publishes the verdict only when it changes
/// (`mailboxHealthVerdict`): the conversation list and the Mac sidebar observe the engine, so a
/// value that changed on every 60-second run would redraw the list each time.
///
/// Nothing shows the verdict yet: the surface is Kevin's to decide. What the review proposes,
/// written here so the decision has it in one place:
/// - one banner, in the slot the list and the Mac sidebar already give the storage banner, which
///   yields to the storage banner and to the reconnect screen;
/// - shown after `failedRunsBeforeVerdict` failed runs in a row spread over at least
///   `minimumFailingSpan` (this policy), and at once after a pull-to-refresh that failed (which
///   would need the user-initiated run's outcome, not recorded here);
/// - and, apart from this verdict, a one-time notice after the recovery ladder reset the store,
///   which would be written on the ladder's automatic branches only.
enum MailboxHealthPolicy {
    /// Failed runs in a row before the mailbox reads as failing: one transient failure, or two
    /// in a row of the 60-second loop, say nothing.
    static let failedRunsBeforeVerdict = 3
    /// How long those failures must span, so a burst of three within a minute (a forced run
    /// and its follow-ups) says nothing.
    static let minimumFailingSpan: TimeInterval = 10 * 60

    enum Verdict: Equatable, Sendable {
        case healthy
        /// Runs keep failing on `FailureClass`.
        case syncFailing(MailboxHealth.FailureClass)
    }

    /// `isBlockedByInsufficientStorage` yields to the storage banner, and revoked credentials to
    /// the reconnect screen: each already says why the mailbox is not syncing.
    static func verdict(
        for health: MailboxHealth,
        now: Date,
        isBlockedByInsufficientStorage: Bool
    ) -> Verdict {
        guard !isBlockedByInsufficientStorage,
              let failureClass = health.lastFailureClass,
              failureClass != .credentialsRevoked,
              health.consecutiveFailedRuns >= failedRunsBeforeVerdict,
              let firstFailure = health.firstConsecutiveFailureAt,
              now.timeIntervalSince(firstFailure) >= minimumFailingSpan else {
            return .healthy
        }
        return .syncFailing(failureClass)
    }

    /// The class of a run-level failure. Cancellation and a full disk are not failures here:
    /// `runSyncTask` records neither.
    static func failureClass(of error: Error) -> MailboxHealth.FailureClass {
        if let apiError = error as? APIError {
            switch apiError {
            case .networkError, .timeout:
                return .network
            case .rateLimited, .quotaExhausted:
                return .rateLimited
            case .serverError:
                return .server
            case .authenticationError:
                return .authentication
            case .credentialsRevoked:
                return .credentialsRevoked
            case .invalidURL, .decodingError, .invalidData, .historyIdExpired,
                 .invalidHistoryPageToken, .notFound:
                return .other
            }
        }
        if error is URLError {
            return .network
        }
        return .other
    }
}
