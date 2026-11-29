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

    /// Failed runs since the last run that advanced. Cancelled, full-disk and held runs are not
    /// counted, and a held run does not end the streak either (`recordHeldRun`).
    private(set) var consecutiveFailedRuns = 0
    /// When the first and the latest of those failed, on the engine's clock: the streak's span is
    /// between them, so a verdict worked out later reads the same span.
    private(set) var firstConsecutiveFailureAt: Date?
    private(set) var latestConsecutiveFailureAt: Date?
    /// What the last of them failed on.
    private(set) var lastFailureClass: FailureClass?
    /// When a run last finished, on the engine's clock.
    private(set) var lastFinishedRunAt: Date?
    /// Abandonments to the drain in this account's runs (`.syncMessagesAbandoned`, posted after
    /// the save that abandoned them): a count of abandonments, not of messages, because a message
    /// a re-scan makes deferred again and the escape hatch abandons again is counted again.
    private(set) var abandonmentCount = 0

    /// A run that advanced: a clean run, or a truncated slice whose plan advanced.
    mutating func recordFinishedRun(at now: Date) {
        consecutiveFailedRuns = 0
        firstConsecutiveFailureAt = nil
        latestConsecutiveFailureAt = nil
        lastFailureClass = nil
        lastFinishedRunAt = now
    }

    /// A run that returned with its cursor held. It neither ends the streak nor adds to it: a held
    /// slice still saves what it fetched, and a message that keeps failing goes to the escape
    /// hatch and then the exhausted-messages banner, so held runs alone must not read as "sync is
    /// failing", but they must not hide the run-level failures around them either.
    mutating func recordHeldRun() {}

    mutating func recordFailedRun(_ failureClass: FailureClass, at now: Date) {
        if consecutiveFailedRuns == 0 {
            firstConsecutiveFailureAt = now
        }
        latestConsecutiveFailureAt = now
        consecutiveFailedRuns += 1
        lastFailureClass = failureClass
    }

    mutating func recordAbandonments(_ count: Int) {
        guard count > 0 else { return }
        abandonmentCount += count
    }
}
