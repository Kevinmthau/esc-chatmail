import Foundation

/// How a registered maintenance job's handler ended (`BackgroundTaskRegistering`), so a
/// run that left the store closed for the next foreground launch is told apart from a
/// success in the background-run journal, though both are reported as success.
enum BackgroundTaskHandlerOutcome: Equatable, Sendable {
    case succeeded
    case failed
    /// The launch's preparation left the store closed (`BackgroundLaunchReadiness
    /// .storeMigrationDeferred`): nothing done, reported as success, journaled with the reason.
    case storeMigrationDeferred(BackgroundStoreAdmission.DeclineReason)
    /// The device is signed out for good, a sign-out interrupted before its store reset
    /// included (`AuthSession.isDurablySignedOut()`): nothing done, reported as success.
    case signedOut

    /// The reason a run that left the store closed gives its journal entry.
    var storeDeferralReason: BackgroundStoreAdmission.DeclineReason? {
        if case .storeMigrationDeferred(let reason) = self { return reason }
        return nil
    }

    /// What the system is told.
    var reportsSuccess: Bool {
        switch self {
        case .succeeded, .storeMigrationDeferred, .signedOut:
            return true
        case .failed:
            return false
        }
    }

    init(succeeded: Bool) {
        self = succeeded ? .succeeded : .failed
    }
}
