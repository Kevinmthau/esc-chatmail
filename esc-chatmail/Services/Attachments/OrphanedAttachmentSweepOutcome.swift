import Foundation

/// How a sweep of `Attachments` and `Previews` for files no stored row names ended
/// (`AttachmentDownloader.cleanupOrphanedFiles`), as `OrphanedBodySweepOutcome` says it for
/// `Messages`. Only `completed` is a sweep that did its whole job: the daily cleanup records
/// `orphanFileSweeps` (`StoreHygieneRecord`) only when this and the body sweep both
/// completed, and reports anything else as not done. Before it the sweep returned nothing,
/// so a background task that expired mid-walk, or a path read that failed every day, showed
/// a fresh sweep for good.
enum OrphanedAttachmentSweepOutcome: Equatable, Sendable {
    /// Both directories were walked to the end.
    case completed
    /// Stopped because its task was cancelled: a background task's expiration, or the
    /// caller's own cancellation.
    case cancelled
    /// The downloader was closed, or closed again since the sweep began (an account
    /// transition): nothing from then on was this sweep's.
    case accountChanged
    /// The stored attachment paths could not be read (no store attached included): a failed
    /// read is never "no attachments", so nothing was removed.
    case storeUnreadable
    /// The Application Support directory could not be found.
    case directoryUnavailable
    /// Refused before it began, outside the App Sandbox on the Mac (`SandboxTripwire`).
    case refused
}
