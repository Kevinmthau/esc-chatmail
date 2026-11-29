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
/// - where a run whose cursor was held counts for nothing either way (`MailboxHealth.recordHeldRun`):
///   a held slice still saves what it fetched, and a message that keeps failing reaches the
///   escape hatch and then the exhausted-messages banner, so held runs alone say nothing, and
///   they do not reset a streak of run-level failures around them;
/// - and, apart from this verdict, a one-time notice after the recovery ladder reset the store,
///   which would be written on the ladder's automatic branches only.
enum MailboxHealthPolicy {
    /// Failed runs in a row before the mailbox reads as failing: one transient failure, or two
    /// in a row of the 60-second loop, say nothing.
    static let failedRunsBeforeVerdict = 3
    /// How long those failures must span, from the first to the latest, so a burst of three
    /// within a minute (a forced run and its follow-ups) says nothing. Measured between the two
    /// recorded failures, not to now, so a verdict worked out later reads the same.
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
        isBlockedByInsufficientStorage: Bool
    ) -> Verdict {
        guard !isBlockedByInsufficientStorage,
              let failureClass = health.lastFailureClass,
              failureClass != .credentialsRevoked,
              health.consecutiveFailedRuns >= failedRunsBeforeVerdict,
              let firstFailure = health.firstConsecutiveFailureAt,
              let latestFailure = health.latestConsecutiveFailureAt,
              latestFailure.timeIntervalSince(firstFailure) >= minimumFailingSpan else {
            return .healthy
        }
        return .syncFailing(failureClass)
    }

    /// Whether `error` is a cancellation that did not arrive as `CancellationError`: a cancelled
    /// in-flight `URLSession` call throws `URLError(.cancelled)` (-999; measured on macOS 27.2),
    /// which the client may wrap. A run cancelled that way (an iOS background grant expiring) is
    /// not a failure of the mailbox.
    static func isCancellation(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            return urlError.code == .cancelled
        }
        if case .networkError(let underlying) = error as? APIError {
            return isCancellation(underlying)
        }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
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
