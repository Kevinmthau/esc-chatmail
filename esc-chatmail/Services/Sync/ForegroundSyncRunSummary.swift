import Foundation

/// What a foreground run that succeeded tells `ForegroundSyncCoordinator`, through the
/// completion of `ForegroundSyncPerforming.triggerIncrementalSyncIfPossible`.
struct ForegroundSyncRunSummary: Equatable, Sendable {
    /// `IncrementalSyncResult.hasDurableContinuation`: the run staged the next page's token, and
    /// the coordinator may queue the rest at once. Never `needsFollowUp`, which a held run sets
    /// too (sync-engine#2).
    let hasDurableContinuation: Bool
    /// `IncrementalSyncResult.foundNothing`: the run changed nothing and left nothing to follow,
    /// so the periodic loop may lengthen its interval while the app is not in front
    /// (`SyncCadencePolicy`).
    let foundNothing: Bool

    init(hasDurableContinuation: Bool, foundNothing: Bool) {
        self.hasDurableContinuation = hasDurableContinuation
        self.foundNothing = foundNothing
    }

    init(_ result: IncrementalSyncResult) {
        self.init(
            hasDurableContinuation: result.hasDurableContinuation,
            foundNothing: result.foundNothing
        )
    }
}
