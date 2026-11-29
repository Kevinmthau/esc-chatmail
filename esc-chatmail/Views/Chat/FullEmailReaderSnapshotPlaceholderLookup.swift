import Foundation

/// Which stored preview snapshot the reader shows while it renders the email
/// (`FullEmailReaderView.loadSnapshotPlaceholder`).
enum FullEmailReaderSnapshotPlaceholderLookup {
    /// The first of `candidates`, newest first (`RenderedMessageCache.snapshotMetadataNewestFirst`),
    /// whose snapshot loads. Only the newest was asked for until 2026-11-28, and the newest can
    /// name a snapshot kept in memory only (an incomplete render, `EmailPreviewSnapshotCache`) that
    /// has lapsed, so the reader showed no placeholder with another variant's complete snapshot
    /// still on disk. Nil once the task is cancelled.
    static func newestLoadable(
        _ candidates: [RenderedMessageSnapshotMetadata],
        load: (String) async -> EmailPreviewSnapshotCacheEntry?
    ) async -> EmailPreviewSnapshotCacheEntry? {
        for candidate in candidates {
            guard !Task.isCancelled else { return nil }
            if let entry = await load(candidate.snapshotCacheKey) {
                return entry
            }
        }
        return nil
    }
}
