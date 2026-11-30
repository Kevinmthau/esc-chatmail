import Foundation

/// What a background task's drain of the pending-action queue did
/// (`PendingActionsManager.drainForBackgroundTask(limit:timeLimit:)`). The caller journals it
/// (`BackgroundPendingActionDrainRecord`) and nothing else: it never changes the task's
/// success, its backoff or the sync cursor.
enum BackgroundPendingActionDrainOutcome: Equatable, Sendable {
    /// The queue was held: the credential park, an authentication, quota or transient wait,
    /// or a run of this process already started or scheduled. Nothing was sent.
    case gated
    /// The sync path is known to be down. Nothing was sent: offline, a request would wait
    /// for connectivity for the read session's whole timeout.
    case offline
    /// Something held the run boundary (a sync, maintenance, an account transition).
    /// Nothing was waited for.
    case boundaryBusy
    /// The drain took the run and attempted `attempted` actions, each sent or refused. `stop`
    /// is nil where the queue ran out.
    case ran(attempted: Int, stop: Stop?)

    enum Stop: String, Codable, Equatable, Sendable {
        /// The limit was reached with more queued.
        case limitReached
        /// The time limit was reached with more queued, or ended a request in flight, whose
        /// action was put back untouched.
        case deadlineReached
        /// A row interrupted mid-send (`processing`) could not be recovered: the run's recovery
        /// failed its read or save, or, met by the head fetch, a final save of this run failed.
        /// The rows behind it wait, and the next run's recovery sends it again first. A recovery
        /// that succeeded leaves no `processing` row, so a drain reports this only after such a
        /// failure.
        case unfinishedAction
        /// A retryable failure (5xx, a rate limit, a timeout, a transport error): the action
        /// was put back with its budget untouched, and no retry was armed.
        case transientFailure
        /// Authentication failed, credentials were revoked or the quota is spent: the action
        /// was put back untouched, and no retry or park was armed.
        case accountUnavailable
        /// The task expired, or an account transition cancelled the run.
        case cancelled
    }
}
