import Foundation

/// What a background task's launch preparation came to (`AppStartupBootstrap`'s
/// `preparePersistenceForBackgroundTask` and `prepareForBackgroundSync`).
enum BackgroundLaunchReadiness: Equatable, Sendable {
    /// The store is open (and, for a sync, authentication was restored).
    case ready
    /// The store was left closed for the next foreground launch (`BackgroundStoreAdmission`):
    /// a deliberate "nothing to do", which the task reports as success, as a signed-out
    /// device's run does, and which its journal entry says (`storeMigrationDeferred`, with
    /// the reason).
    case storeMigrationDeferred(BackgroundStoreAdmission.DeclineReason)
    /// The preparation was tried and did not get ready, or the caller was cancelled.
    case notReady
}
