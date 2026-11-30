import Foundation

/// The most attempts the client's retry engine (`GmailAPIClient.performRetryingRequest`) makes
/// for each request of the task that sets it, as a task-local value, so it reaches every
/// request of that task without a parameter on every call on the way. Nil leaves each
/// request's own limit.
///
/// A background task's drain of the pending-action queue sets one attempt
/// (`PendingActionsManager.drainForBackgroundTask`; background-energy#3 review, P2): within
/// it a 429's Retry-After (up to 60 s) or a 5xx's one- and two-second backoff was slept inside
/// the client, three attempts of up to 30 s each, and one limited or stalled action took an
/// app refresh's whole half minute from its sync. With one attempt the engine throws where it
/// would have slept, and the drain puts the action back untouched. A 401's token refresh still
/// gets the one more attempt the engine grants it, which sleeps nothing.
enum GmailRequestAttemptLimit {
    @TaskLocal static var current: Int?

    /// `requested`, or the task's limit where that is lower.
    static func attempts(requested: Int) -> Int {
        guard let current else { return requested }
        return min(max(current, 1), requested)
    }
}
