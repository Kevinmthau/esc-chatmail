import Foundation

/// How much history an app refresh asks for, from how the last one ended
/// (architecture review 2026-11, background-energy#1).
///
/// An app refresh has about half a minute, and its slice is counted in
/// history pages, not time. One that expired, or came close, committed
/// nothing of what it fetched after its last batch save, and the next one
/// replayed the same slice and fetched the same messages again. So the
/// refresh after it asks for one page (`shortenedAppRefresh`): a truncated
/// slice stages its continuation token, so a backlog drains over several
/// refreshes instead of being replayed by each. The next refresh that ends in
/// time takes the full slice again.
///
/// The verdict is written by `BackgroundSyncManager` around the slice alone:
/// `true` as the refresh finds its session, so a refresh killed after its
/// expiry still counts, then the verdict as it ends, timed on the wall clock
/// from the slice's start. A refresh that ran no slice leaves the last verdict
/// as it was: one signed out or cancelled first never writes, and one the
/// executor answered without a slice (blocked, offline, out of disk, waiting
/// out a rate limit; `BackgroundMailboxSyncExecutionResult.ranASlice`) puts
/// it back.
///
/// The shortening is the slice's page limit alone. Never a deadline inside a
/// phase, and never an early save: either would advance the checkpoint over a
/// part of a page's IDs or split the final save.
enum AppRefreshSlicePolicy {
    /// A refresh that ran this long without expiring is counted as one that
    /// came close: two thirds of the half minute iOS grants.
    static let overlongRunDuration: TimeInterval = 20

    /// The budget of the next app refresh.
    static func budget(lastRefreshOverran: Bool) -> BackgroundMailboxSyncBudget {
        lastRefreshOverran ? .shortenedAppRefresh : .appRefresh
    }

    /// Whether a refresh that just ended overran: it expired, or it ran past
    /// `overlongRunDuration`.
    static func overran(expired: Bool, duration: TimeInterval) -> Bool {
        expired || duration >= overlongRunDuration
    }
}
