import Foundation

/// How long sync waits before its next run after Gmail limited the last one (architecture
/// review 2026-11, sync-engine#3, step 3).
///
/// Before it, nothing outlived a run but the fetch pacer. A run whose GETs were still refused at
/// the end of the rate-limit ladder held its cursor, and the 60-second loop started the next run
/// a minute later: it listed the frozen slice again and fetched every ID of it again, inside the
/// window that was refusing it. A run that Gmail refused for quota (`quotaExhausted`, which
/// aborts at its first refused request) was started again every minute while the quota lasted.
///
/// What this adds to the pacer (`MessageFetchPacer`). The pacer paces message GETs, within a
/// run and across runs, and pauses them for a 429's Retry-After: at most 60 seconds, and one
/// second for Gmail's usual 429, which names none. It does not keep a run from starting, so it
/// never spares the history listing, the boundary a run holds or the stored IDs a held slice
/// fetches again. It is not told of a quota refusal at all, and a history listing that the
/// client's own retries left rate limited never reaches it. This is the run-level half: no run
/// starts until the wait is over, and the pacer goes on pacing the GETs of the run that does.
///
/// Three things open or lengthen the wait (`SyncEngine.runSyncTask`, before `endRun`): a run that
/// failed with `quotaExhausted` or `rateLimited`, and a run that finished with a message GET of
/// its history slice still refused for a rate limit when its fetches ended
/// (`IncrementalSyncResult.rateLimitEvidence`, `.limited`). Only a run whose slice's fetches
/// ended with none refused (`.unlimited`) ends it. Every other run leaves it as it was: one that
/// failed for another reason or was cancelled proves nothing about the limit, and a history
/// recovery or the initial-sync fallback (`.none`) are not read for it, so they cannot end a
/// wait Gmail may still hold the account to.
///
/// The waits are 1, 2, 4 … minutes up to 15. Each is meant to be no shorter than a Retry-After
/// Gmail named, but today that floor never moves one: the client caps a Retry-After at
/// `NetworkConfig.maxRetryAfterSeconds` (60 s), the shortest wait is already 60 s, and a
/// finished run's GETs pass none. The floor is a guard for a later change of that cap. They
/// are wall-clock deadlines, read whenever a run asks to start, with no timer behind them: a
/// deadline that has passed no longer gates, and one further off than the longest wait was
/// written by a clock that has since been set back, and does not gate either. Account-scoped
/// plain state, which `SyncEngine` owns and clears at every account transition
/// (`resetStorageStateForAccountTransition()`).
///
/// Every entry point is refused alike, a pull-to-refresh included (Kevin, 2026-11-29): the wait
/// has no bypass for the user's own request, unlike the pending-action queue's timer, which the
/// banner's Retry clears. A refused pull-to-refresh returns at once, so its spinner ends.
///
/// A refused run is no run, so nothing after it runs either: where the refused run was the
/// foreground's queued continuation, the store maintenance the run before it left to that
/// continuation (`SyncEngine.runStoreMaintenanceAfterSync`) waits for the next chain of runs.
///
/// Never a request-level limit in `GmailAPIClient`, and never fed to its `RateLimitTracker`,
/// whose breaker messages.send also meets.
struct SyncRateLimitBackoff: Equatable {
    static let initialDelay: TimeInterval = 60
    static let maximumDelay: TimeInterval = 15 * 60

    private(set) var consecutiveLimitedRuns = 0
    private(set) var retryNotBefore: Date?

    /// The wait after this many limited runs in a row: 1, 2, 4 … 15 minutes, and no less than
    /// `retryAfter` up to the maximum.
    static func delay(afterConsecutiveLimitedRuns runs: Int, retryAfter: TimeInterval? = nil) -> TimeInterval {
        guard runs > 0 else { return 0 }
        // Capped before it can overflow: 2^4 minutes already exceeds the maximum.
        let doublings = min(runs - 1, 5)
        let backoff = min(initialDelay * pow(2, Double(doublings)), maximumDelay)
        guard let retryAfter, retryAfter > 0 else { return backoff }
        return max(backoff, min(retryAfter, maximumDelay))
    }

    /// Whether a run may start now: no wait is open, its deadline has passed, or the deadline
    /// is further off than the longest wait, which only a clock set back can make.
    func admitsRun(now: Date) -> Bool {
        guard let retryNotBefore else { return true }
        let remaining = retryNotBefore.timeIntervalSince(now)
        return remaining <= 0 || remaining > Self.maximumDelay
    }

    /// A run Gmail limited: open, or lengthen, the wait.
    mutating func recordLimitedRun(now: Date, retryAfter: TimeInterval? = nil) {
        consecutiveLimitedRuns += 1
        retryNotBefore = now.addingTimeInterval(
            Self.delay(afterConsecutiveLimitedRuns: consecutiveLimitedRuns, retryAfter: retryAfter)
        )
    }

    /// A run that finished with nothing refused for a limit: the limit has lifted.
    mutating func recordUnlimitedRun() {
        self = SyncRateLimitBackoff()
    }

    /// What a finished run's fetches say about a limit (`IncrementalSyncResult.rateLimitEvidence`).
    enum Evidence: Equatable, Sendable {
        /// The run fetched no history slice, or this was not read: the wait stays as it was.
        case none
        /// A GET was still refused for a rate limit when the slice's fetches ended.
        case limited
        /// The slice's fetches ended with none refused: the limit has lifted.
        case unlimited
    }

    /// A limit a failed run's error named, with the Retry-After Gmail gave, if any.
    struct Limit: Equatable {
        let retryAfter: TimeInterval?
    }

    /// The limit a failed run's error names: `rateLimited` (with its Retry-After) and
    /// `quotaExhausted` (none). Nil for every other error, which leaves the wait as it was.
    static func limit(namedBy error: Error) -> Limit? {
        guard let apiError = error as? APIError else { return nil }
        switch apiError {
        case .rateLimited(let retryAfter):
            return Limit(retryAfter: retryAfter)
        case .quotaExhausted:
            return Limit(retryAfter: nil)
        default:
            return nil
        }
    }
}
