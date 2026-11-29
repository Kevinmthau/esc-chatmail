import Foundation

/// What the last sync runs say about the mailbox, kept by `SyncEngine` in memory for the
/// account signed in (architecture review 2026-11, observability-errors#2). It is recorded in
/// every arm of `SyncEngine.runSyncTask` before `endRun`, and cleared by
/// `resetStorageStateForAccountTransition`, so no run of one account reaches the next one's.
/// `MailboxHealthPolicy` reads it; nothing shows it yet.
///
/// It holds counts, classes and times of the engine's own clock, never an error's text, an
/// address or an identifier.
struct MailboxHealth: Equatable, Sendable {
    /// What a failed run failed on, as coarse as a surface would word it.
    enum FailureClass: String, Equatable, Sendable {
        /// No connection, a dropped one or a timeout.
        case network
        /// Gmail's rate limit or the account's quota.
        case rateLimited
        /// A 5xx from Gmail.
        case server
        /// The access token could not be had or was refused, the credentials not revoked.
        case authentication
        /// Revoked credentials: the sign-in screen already asks the user to reconnect.
        case credentialsRevoked
        /// Anything else: a save, a validation, a 4xx, a response that did not decode.
        case other
    }

    /// Failed runs since the last run that finished, cancelled and full-disk runs not counted.
    private(set) var consecutiveFailedRuns = 0
    /// When the first of those failed, on the engine's clock.
    private(set) var firstConsecutiveFailureAt: Date?
    /// What the last of them failed on.
    private(set) var lastFailureClass: FailureClass?
    /// When a run last finished, on the engine's clock.
    private(set) var lastFinishedRunAt: Date?
    /// Messages the escape hatch gave up on in this account's runs and handed to the drain
    /// (`.syncMessagesAbandoned`, posted after the save that abandoned them). A count only.
    private(set) var abandonedMessageCount = 0

    mutating func recordFinishedRun(at now: Date) {
        consecutiveFailedRuns = 0
        firstConsecutiveFailureAt = nil
        lastFailureClass = nil
        lastFinishedRunAt = now
    }

    mutating func recordFailedRun(_ failureClass: FailureClass, at now: Date) {
        if consecutiveFailedRuns == 0 {
            firstConsecutiveFailureAt = now
        }
        consecutiveFailedRuns += 1
        lastFailureClass = failureClass
    }

    mutating func recordAbandonedMessages(_ count: Int) {
        guard count > 0 else { return }
        abandonedMessageCount += count
    }
}
