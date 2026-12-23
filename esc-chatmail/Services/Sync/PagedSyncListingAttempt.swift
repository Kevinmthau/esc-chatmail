import CoreData
import Foundation

/// One attempt at the paged listing of an initial sync or a history recovery:
/// the frozen window and what an earlier attempt left of it
/// (`PagedSyncListing`), the watermark and the listing start this attempt
/// stages with every page, and the `SyncWindowCheckpoint` row they ride in.
///
/// Both runs list through it, so the paged-resume rules are written once
/// (docs/contracts/sync.md, "An initial sync or history recovery that dies
/// part-way"):
///
/// - A listing an earlier attempt ended lists nothing: only the completion is
///   left.
/// - Each page's progress is staged right before that page's save and commits
///   in it, never apart from it, so a resumed run starts after exactly the
///   pages that were saved.
/// - The earlier attempts' failures and resolutions are added to this
///   attempt's before the caller sees a result, so its completion retry and
///   its advance plan cannot pass a message an earlier page failed.
/// - A held completion keeps the listing, ended, only where the failing set
///   reached the ledger.
///
/// What differs between the two runs stays with each run: how its window is
/// resolved, when it reads the deferred ledger and the clock for a fresh
/// listing's start (the two runs read them in opposite orders, and each
/// run's ledger reads are counted by its suite), which IDs its completion
/// retries, how it counts a strike, and what its advance stages. This type
/// stages page progress and the held window and nothing else: never the
/// counter and never the cursor.
@MainActor
struct PagedSyncListingAttempt {
    let listing: PagedSyncListing
    /// The cursor an advance stages: the watermark the listing's first attempt
    /// took before its first page (`PagedSyncProgress`), or this attempt's
    /// profile watermark for a fresh listing.
    let watermarkHistoryId: String
    /// When the listing began, the first attempt's for a resumed one. An
    /// advance records it as the last-sync time
    /// (`SyncFailureTracker.commit(_:listingStartedAt:)`).
    let listingStartedAt: TimeInterval
    /// The account the window row is staged for.
    let accountEmail: String
    /// The run's own window row (`.initialSync` or `.historyRecovery`).
    let windowCheckpointStore: SyncWindowCheckpointStore

    /// Whether an earlier attempt was killed after its last page:
    /// `listRemainingPages` then lists nothing and answers that attempt's
    /// failures alone.
    var resumesAtCompletion: Bool {
        listing.progress?.isListingComplete == true
    }

    /// Lists and processes the pages no earlier attempt saved, saving each
    /// page with its progress, and answers this attempt's result with the
    /// earlier attempts' failures and resolutions added
    /// (`PagedSyncProgress.merging(into:)`).
    ///
    /// The progress is staged into `runCommit.context`, the context the page's
    /// save saves, so the two cannot be given different contexts.
    ///
    /// - Parameters:
    ///   - trackedIds: The deferred ledger's IDs, whose resolution the caller
    ///     needs back so its completion retry does not fetch them again.
    ///   - fileID: The caller's file, with `line` handed to the page's save so
    ///     a stall report names the run whose page save is waiting, not this
    ///     file.
    func listRemainingPages(
        trackedIds: Set<String>,
        messageFetcher: MessageFetcher,
        runCommit: SyncRunCommit,
        fileID: StaticString = #fileID,
        line: UInt = #line,
        progressHandler: @escaping (PagedSyncCheckpoint) async -> Void,
        messageHandler: @escaping @Sendable ([GmailMessage]) async throws -> MessagePersistenceReport
    ) async throws -> BatchProcessingResult {
        let prior = listing.progress
        if let prior, prior.isListingComplete {
            // Killed after its last page: only the completion is left.
            return prior.completedListingResult
        }
        let context = runCommit.context
        let listedResult = try await MessageListPaginator.fetchAndProcess(
            query: listing.query,
            messageFetcher: messageFetcher,
            trackedIds: trackedIds,
            startPageToken: prior?.nextPageToken,
            progressHandler: progressHandler,
            messageHandler: messageHandler,
            pageCompletion: { [runCommit] page in
                // The page progress commits in the page's own save, so a
                // resumed run starts after exactly the pages that were saved.
                try await windowCheckpointStore.stageFreeze(
                    windowStart: listing.windowStart,
                    progress: .afterPage(
                        page,
                        prior: prior,
                        watermarkHistoryId: watermarkHistoryId,
                        listingStartedAt: listingStartedAt
                    ),
                    accountEmail: accountEmail,
                    in: context
                )
                // Each page's modified conversations are rolled up in its save, so
                // an interrupted run keeps every saved page fully presentable; a
                // failed rollup is tracked again, so a later page's claim, or the
                // final save, rolls it up instead of leaving it as the page left it.
                try await runCommit.saveIntermediate(.pageRollups, fileID: fileID, line: line)
            }
        )
        return prior?.merging(into: listedResult) ?? listedResult
    }

    /// Stages the window a held completion keeps, into the run's final save.
    /// Its listing is kept, ended, only where this run's failing set reached
    /// the ledger (`PagedSyncProgress.heldCompletion`): the retry then lists
    /// nothing, retries the ledger and advances to the first attempt's
    /// watermark. Where the ledger could not be read to stage them
    /// (`hasUnstagedFailingSet`), nothing durable names the failures, so the
    /// window is frozen alone and the retry lists it again from its first
    /// page; this save's checkpoint carries that across a relaunch, as the
    /// in-memory latch would not.
    ///
    /// Call it only inside `SyncRunCommit.finalize`'s `stageCheckpointOrCursor`,
    /// and only where the plan holds.
    ///
    /// - Parameter context: The run's context (`SyncRunCommit.context`), named
    ///   here as the other stagers in that closure name it.
    func stageHeldCompletion(
        failureTracker: SyncFailureTracker,
        in context: NSManagedObjectContext
    ) async throws {
        let failuresReachedTheLedger = !(await failureTracker.hasUnstagedFailingSet)
        try await windowCheckpointStore.stageFreeze(
            windowStart: listing.windowStart,
            progress: failuresReachedTheLedger
                ? .heldCompletion(watermarkHistoryId: watermarkHistoryId, listingStartedAt: listingStartedAt)
                : nil,
            accountEmail: accountEmail,
            in: context
        )
    }
}
