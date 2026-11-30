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
    /// Refused before its slice: the network path was known to be down
    /// (`SyncEngine.prepareIncrementalSync`). Handled as `.failed` is; apart from it so the
    /// caller knows no slice ran.
    case skippedNoNetwork
    /// Refused before its slice: the disk is full. Handled as `.deferredForInsufficientStorage`
    /// is, which is now a run the full disk stopped; apart from it so the caller knows no
    /// slice ran.
    case skippedInsufficientStorage

    /// Whether the run got as far as its history slice. An app refresh's overrun verdict
    /// (`AppRefreshSlicePolicy`) is a slice's, so an answer given without one leaves the
    /// last verdict as it was.
    var ranASlice: Bool {
        switch self {
        case .completed, .needsFollowUp, .failed, .deferredForInsufficientStorage:
            return true
        case .blocked, .deferredForRateLimit, .skippedNoNetwork, .skippedInsufficientStorage:
            return false
        }
    }
}
