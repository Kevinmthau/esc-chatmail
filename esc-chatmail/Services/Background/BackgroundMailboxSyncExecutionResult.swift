import Foundation

enum BackgroundMailboxSyncExecutionResult: Equatable, Sendable {
    case completed
    case needsFollowUp
    case blocked(by: SyncRunKind?)
    case failed
    /// Refused or stopped because the disk is full. Not a retryable failure: the short failure
    /// backoff would only start another run against the same full disk.
    case deferredForInsufficientStorage
    /// Refused because Gmail limited a recent run and its wait has not run out
    /// (`SyncRateLimitBackoff`). Not a retryable failure either: the failure backoff's first
    /// retry, a minute out, would only meet the same wait.
    case deferredForRateLimit
}
