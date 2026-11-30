import Foundation

/// The macOS sandbox tripwire: applies `SandboxTripwirePolicy` to this process
/// at every cleanup that deletes or sweeps one of the app's storage folders.
///
/// Each guarded function calls it first, under `#if os(macOS)`, before it
/// touches the disk. A refusal logs an error and throws
/// `SandboxTripwireError`:
/// - Throwing callers propagate it. Account removal then reports a failed
///   cleanup and keeps its durable reset marker instead of claiming the files
///   are gone, so an unsandboxed build can't sign in again rather than
///   deleting the user's folders.
/// - Non-throwing callers use `permitsDestructiveCleanup(_:evidence:)` and
///   return before deleting or recreating anything. The `environment:` forms are for
///   tests alone.
///
/// `SandboxTripwireTests` checks that every `Operation` is wired into exactly
/// the function its raw value names, because the iOS test target can't run
/// the macOS branches.
enum SandboxTripwire {
    /// The cleanups the tripwire guards. Each raw value names the guarded
    /// function, for the refusal's log line and error.
    enum Operation: String, CaseIterable, Sendable {
        /// Fresh-install cleanup of `Documents/Attachments`, `Documents/Messages`,
        /// `Application Support/Attachments`, `Application Support/Previews`
        /// and the legacy attachment cache.
        case freshInstallAttachmentFiles = "FreshInstallHandler.clearAttachmentFiles"
        /// Account-removal cleanup of `Application Support/Attachments`,
        /// `Application Support/Previews` and the legacy attachment cache.
        case accountRemovalAttachmentFiles = "AuthSession.deleteAttachmentFilesFromDisk"
        /// Account-removal and fresh-install cleanup of what the mailbox left
        /// outside the store and the attachment folders: `Documents/Avatars`,
        /// the remote-image cache, the URL cache and the web views' data.
        case accountRemovalMailDerivedCaches = "AuthSession.clearMailDerivedCaches"
        /// Account-removal cleanup of everything in `Documents/Messages`. It
        /// runs before `accountRemovalAttachmentFiles` in every account-removal
        /// cleanup, so guarding that one alone would still empty the folder.
        case accountRemovalMessageBodies = "HTMLContentHandler.deleteAllHTMLFromClosedAccount"
        /// The maintenance sweep of files in `Documents/Messages` that no
        /// message names.
        case orphanedMessageBodySweep = "HTMLContentHandler.cleanupOrphanedFiles"
        /// The maintenance sweep of files under `Application Support/Attachments`
        /// and `Application Support/Previews` that no attachment names.
        case orphanedAttachmentFileSweep = "AttachmentDownloader.cleanupOrphanedFiles"
        /// The launch sweep of the tombstones an account-removal or fresh-install cleanup
        /// left beside `Documents/Messages`, the attachment folders and the legacy
        /// attachment cache (`RetiredAccountDirectory`).
        case retiredAccountDirectorySweep = "RetiredAccountDirectory.sweepLeftovers"
        /// The one launch's removal of the contact photos earlier builds wrote to
        /// `Documents/Avatars` (`RetiredContactAvatarFiles`).
        case retiredContactAvatarFiles = "RetiredContactAvatarFiles.removeIfNeeded"

        /// The category of the subsystem that owns the files.
        var logCategory: LogCategory {
            switch self {
            case .freshInstallAttachmentFiles, .accountRemovalAttachmentFiles, .orphanedAttachmentFileSweep:
                return .attachment
            case .accountRemovalMessageBodies, .orphanedMessageBodySweep, .accountRemovalMailDerivedCaches,
                 .retiredContactAvatarFiles:
                return .general
            case .retiredAccountDirectorySweep:
                return .auth
            }
        }
    }

    /// Returns when `operation` may delete files, and otherwise logs the
    /// refusal and throws `SandboxTripwireError.refusedOutsideAppSandbox`. The evidence is this
    /// process's (`SandboxEvidence.current`): its signed entitlement, and its environment where
    /// the entitlement could not be read.
    static func ensureDestructiveCleanupPermitted(
        _ operation: Operation,
        evidence: SandboxEvidence = .current
    ) throws {
        switch SandboxTripwirePolicy.destructiveCleanupVerdict(evidence: evidence) {
        case .permitted:
            return
        case .refusedOutsideAppSandbox:
            Log.error(
                "Sandbox tripwire: \(unredacted: operation.rawValue) refused to delete files. This process is not signed into an App Sandbox (entitlement \(unredacted: String(describing: evidence.entitlement)), \(unredacted: SandboxTripwirePolicy.containerIdentifierEnvironmentKey) \(unredacted: evidence.environment[SandboxTripwirePolicy.containerIdentifierEnvironmentKey] == nil ? "absent" : "set")), so its Documents and Application Support folders are the user's own. Nothing was deleted.",
                category: operation.logCategory
            )
            throw SandboxTripwireError.refusedOutsideAppSandbox(operation)
        }
    }

    /// The rule for an environment alone, as if the entitlement could not be read
    /// (`SandboxEvidence.environmentOnly`). For tests, which inject one.
    static func ensureDestructiveCleanupPermitted(
        _ operation: Operation,
        environment: [String: String]
    ) throws {
        try ensureDestructiveCleanupPermitted(operation, evidence: .environmentOnly(environment))
    }

    /// `ensureDestructiveCleanupPermitted(_:evidence:)` for callers that
    /// can't throw: `false` means the refusal is logged and the caller must
    /// return without deleting anything.
    static func permitsDestructiveCleanup(
        _ operation: Operation,
        evidence: SandboxEvidence = .current
    ) -> Bool {
        do {
            try ensureDestructiveCleanupPermitted(operation, evidence: evidence)
            return true
        } catch {
            return false
        }
    }

    /// `permitsDestructiveCleanup(_:evidence:)` for an environment alone. For tests.
    static func permitsDestructiveCleanup(
        _ operation: Operation,
        environment: [String: String]
    ) -> Bool {
        permitsDestructiveCleanup(operation, evidence: .environmentOnly(environment))
    }
}
