import Foundation

/// A `SyncRunCommit` asked for a save out of its order: a programming error in
/// the run, which ends it with nothing of the refused step written.
enum SyncRunCommitError: LocalizedError, Equatable {
    /// `saveIntermediate` after `finalize` had begun staging the counter, the
    /// checkpoint or the cursor, which only the final save may commit, or
    /// after the run was rolled back.
    case intermediateSaveAfterFinalizeBegan
    /// `finalize` a second time, or after the run was rolled back.
    case finalizeAlreadyBegan

    var errorDescription: String? {
        switch self {
        case .intermediateSaveAfterFinalizeBegan:
            return "An intermediate sync save was refused: the run's final save had begun, or the run was rolled back."
        case .finalizeAlreadyBegan:
            return "A sync run's final save was refused: it had already begun, or the run was rolled back."
        }
    }
}
