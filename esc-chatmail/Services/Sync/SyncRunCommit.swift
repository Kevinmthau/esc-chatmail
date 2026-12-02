import Foundation
import CoreData

/// One sync run's commit: the run's sync context, its `ModificationTracker`
/// transaction and the conversations' serializer turns its saves take
/// (architecture review 2026-11, sync-engine#6, step 3). History recovery,
/// initial sync and the incremental slice each wrote the same commit protocol
/// out by hand; each now begins one of these and saves only through it, so the
/// order is written once:
///
/// - `saveIntermediate` saves inside the turns of the conversations it claims,
///   and is refused once `finalize` has begun: an intermediate save after the
///   counter, the checkpoint or the cursor is staged would commit them ahead of
///   the final save, the one-high crash gap the strike's staging closed.
/// - `finalize` stages the escape hatch's counter, then the checkpoint or the
///   cursor; rolls up what the transaction tracked and saves, inside those
///   conversations' turns; commits the transaction, then the failure tracker's
///   success; then makes the post-save writes. Nothing after the save runs where
///   the save failed, and every staged value dies with the context.
/// - Cleanup that takes the cleanup-sensitive gate runs after `finalize` has
///   returned, never inside a turn (`DataCleanupService.runIncrementalCleanup`):
///   a turn holder that asks for the gate hangs against a send that holds it
///   (`ConversationRollupMutationSerializer.performThrowingAnchoredSendMutation`).
///
/// Where the three runs differ, each keeps its own way through an explicit
/// parameter, never a shared default: what an intermediate save claims
/// (`IntermediateUpdates`) and whether the final save is checked for
/// cancellation (`CancellationChecks`). A run that throws before its commit
/// calls `rollBackUnlessCommitted()`.
///
/// Two saves of the sync context stay outside it, as they were: the fetch
/// phase's batch saves (`MessageFetchPhase`, outside any turn, admitted by
/// `SyncPhaseContext.allowsIntermediateContextSaves`) and the incremental run's
/// save of a rejected page token's clear. Moving either into a turn would add
/// the serializer's read-state preservation to it, a change of behaviour.
@MainActor
final class SyncRunCommit {
    /// What an intermediate save claims from the run's transaction and refreshes
    /// before it saves.
    enum IntermediateUpdates: Sendable {
        /// A paged listing's page (initial sync, history recovery): the pending
        /// rollups alone (`claimPendingRollupConversations`, which takes the
        /// names a rollup refreshes with it), and the page's objects released
        /// from the context once it has saved (`SyncContextPageObjectRelease`).
        case pageRollups
        /// The incremental run's flush after label processing: every pending
        /// rollup and name (`claimPendingConversationUpdates`), with no release.
        case rollupsAndNames
    }

    /// Whether `finalize` checks the task's cancellation around its save and
    /// commit (`saveThenCommit`).
    enum CancellationChecks {
        /// History recovery's and initial sync's: no check of their own.
        case none
        /// The incremental run's (`IncrementalSyncOrchestrator.finalizePersistence`):
        /// a run cancelled before its save saves nothing; one cancelled after it
        /// still commits, since the save made the staged ledger durable, and then
        /// throws without running `unlessCancelled`.
        case beforeSaveAndAfterCommit(unlessCancelled: () -> Void)
    }

    /// What a final save rolled up and renamed.
    struct FinalUpdates: Equatable, Sendable {
        /// The conversations whose rollups the save recomputed.
        let rollupIDs: Set<NSManagedObjectID>
        /// The others whose names alone it refreshed.
        let displayNameOnlyIDs: Set<NSManagedObjectID>
    }

    private enum Phase {
        case open
        /// `finalize` has begun: nothing but its own save may save the context.
        case finalizing
        /// The transaction is committed: a later error rolls nothing back.
        case committed
        case rolledBack
    }

    let context: NSManagedObjectContext
    let modificationTransaction: ModificationTracker.Transaction
    private let conversationManager: ConversationManager
    private let coreDataStack: CoreDataStack
    private let rollupMutationSerializer: ConversationRollupMutationSerializer
    private var phase: Phase = .open

    private init(
        context: NSManagedObjectContext,
        modificationTransaction: ModificationTracker.Transaction,
        conversationManager: ConversationManager,
        coreDataStack: CoreDataStack,
        rollupMutationSerializer: ConversationRollupMutationSerializer
    ) {
        self.context = context
        self.modificationTransaction = modificationTransaction
        self.conversationManager = conversationManager
        self.coreDataStack = coreDataStack
        self.rollupMutationSerializer = rollupMutationSerializer
    }

    /// Begins the run's `ModificationTracker` transaction over the run's context.
    static func begin(
        context: NSManagedObjectContext,
        conversationManager: ConversationManager,
        coreDataStack: CoreDataStack,
        rollupMutationSerializer: ConversationRollupMutationSerializer
    ) async -> SyncRunCommit {
        let transaction = await ModificationTracker.shared.beginTransaction()
        return SyncRunCommit(
            context: context,
            modificationTransaction: transaction,
            conversationManager: conversationManager,
            coreDataStack: coreDataStack,
            rollupMutationSerializer: rollupMutationSerializer
        )
    }

    // MARK: - Intermediate saves

    /// Saves the context mid-run, inside the turns of the conversations it
    /// claims, after rolling them up. A rollup or name refresh that could not
    /// read its conversations applied nothing (it answers false), and what it
    /// claimed is not handed out again: those are tracked once more, so a later
    /// claim or the final save tries them again. Dropped, a conversation kept
    /// whatever the batch saves and label processing left, a chat still in the
    /// inbox with no INBOX message among them, behind an advancing cursor.
    ///
    /// Refused once `finalize` has begun (`SyncRunCommitError`).
    func saveIntermediate(
        _ updates: IntermediateUpdates,
        fileID: StaticString = #fileID,
        line: UInt = #line
    ) async throws {
        guard phase == .open else {
            throw SyncRunCommitError.intermediateSaveAfterFinalizeBegan
        }
        let transaction = modificationTransaction
        let context = self.context
        let conversationManager = self.conversationManager
        let coreDataStack = self.coreDataStack
        switch updates {
        case .pageRollups:
            // Each page's rollups go in the page's own save, so messages and
            // their derived state (snippet, displayName, counts) persist
            // together; an interrupted run keeps every saved page presentable.
            let pageConversationIDs = await ModificationTracker.shared
                .claimPendingRollupConversations(in: transaction)
            try await rollupMutationSerializer.performThrowingSyncMutation(
                conversationIDs: pageConversationIDs,
                in: context,
                fileID: fileID,
                line: line
            ) {
                if !pageConversationIDs.isEmpty,
                   !(await conversationManager.updateRollupsForModifiedConversations(
                       conversationIDs: pageConversationIDs,
                       in: context
                   )) {
                    await ModificationTracker.shared.trackModifiedConversations(
                        pageConversationIDs,
                        in: transaction
                    )
                }
                let pageObjects = try await SyncContextPageObjectRelease.capture(in: context)
                try await coreDataStack.saveAsync(context: context)
                await SyncContextPageObjectRelease.release(pageObjects, in: context)
            }
        case .rollupsAndNames:
            // Claimed, not read: the final save rolls up and renames only
            // what was tracked after this flush (`claimPendingConversationUpdates`).
            let claimedUpdates = await ModificationTracker.shared
                .claimPendingConversationUpdates(in: transaction)
            let rollupConversationIDs = claimedUpdates.rollupIDs
            let displayNameConversationIDs = claimedUpdates.displayNameOnlyIDs
            try await rollupMutationSerializer.performThrowingSyncMutation(
                conversationIDs: rollupConversationIDs.union(displayNameConversationIDs),
                in: context,
                fileID: fileID,
                line: line
            ) {
                if !rollupConversationIDs.isEmpty,
                   !(await conversationManager.updateRollupsForModifiedConversations(
                       conversationIDs: rollupConversationIDs,
                       in: context
                   )) {
                    await ModificationTracker.shared.trackModifiedConversations(
                        rollupConversationIDs,
                        in: transaction
                    )
                }
                if !displayNameConversationIDs.isEmpty,
                   !(await conversationManager.updateConversationDisplayNames(
                       conversationIDs: displayNameConversationIDs,
                       in: context
                   )) {
                    await ModificationTracker.shared.trackDisplayNameOnlyConversations(
                        displayNameConversationIDs,
                        in: transaction
                    )
                }
                try await coreDataStack.saveAsync(context: context)
            }
        }
    }

    // MARK: - Final save

    /// The run's final save and its commit, in the one order every run takes:
    ///
    /// 1. `stageCounter`, then `stageCheckpointOrCursor`, into the run's
    ///    context: staged only here, so they commit in the final save and in no
    ///    earlier one.
    /// 2. The rollups and names of what the transaction tracked, and of
    ///    `additionalRollupIDs`, inside those conversations' turns, after
    ///    `insideTurn`; then the save. `beforeSave` runs first, outside the turn.
    /// 3. Only once the save succeeded: the transaction's commit, then
    ///    `trackerCommits` (the failure tracker's success), then `postSaveWrites`
    ///    (defaults written after the save, before the run's `endRun`).
    ///
    /// A failed save throws past every step after it: the staged values die
    /// with the context, and the caller's `rollBackUnlessCommitted()` discards
    /// the transaction. Refused once already begun (`SyncRunCommitError`).
    @discardableResult
    func finalize(
        stageCounter: () async throws -> Void,
        stageCheckpointOrCursor: () async throws -> Void,
        rollingUpAlso additionalRollupIDs: Set<NSManagedObjectID> = [],
        beforeSave: () -> Void = {},
        insideTurn: @escaping @Sendable () async throws -> Void = {},
        cancellationChecks: CancellationChecks,
        trackerCommits: () async -> Void,
        postSaveWrites: () -> Void = {},
        fileID: StaticString = #fileID,
        line: UInt = #line
    ) async throws -> FinalUpdates {
        guard phase == .open else {
            throw SyncRunCommitError.finalizeAlreadyBegan
        }
        phase = .finalizing

        try await stageCounter()
        try await stageCheckpointOrCursor()

        let trackedRollupIDs = await ModificationTracker.shared
            .modifiedConversations(in: modificationTransaction)
        let rollupIDs = trackedRollupIDs.union(additionalRollupIDs)
        let trackedDisplayNameOnlyIDs = await ModificationTracker.shared
            .displayNameOnlyConversations(in: modificationTransaction)
        let updates = FinalUpdates(
            rollupIDs: rollupIDs,
            displayNameOnlyIDs: trackedDisplayNameOnlyIDs.subtracting(rollupIDs)
        )
        beforeSave()

        let checksCancellation: Bool
        let afterCommit: () -> Void
        switch cancellationChecks {
        case .none:
            checksCancellation = false
            afterCommit = {}
        case .beforeSaveAndAfterCommit(let unlessCancelled):
            checksCancellation = true
            afterCommit = unlessCancelled
        }
        try await Self.saveThenCommit(
            checksCancellation: checksCancellation,
            save: {
                try await self.saveFinal(updates, insideTurn: insideTurn, fileID: fileID, line: line)
            },
            commit: {
                _ = await ModificationTracker.shared.commitTransaction(self.modificationTransaction)
                self.phase = .committed
                await ModificationTracker.shared.consumeCommittedTransaction(self.modificationTransaction)
                await trackerCommits()
                postSaveWrites()
            },
            afterCommit: afterCommit
        )
        return updates
    }

    /// Discards the run's transaction unless `finalize` committed it: a run
    /// that dies after its commit (a cancellation found after the save) keeps
    /// what the save made durable.
    func rollBackUnlessCommitted() async {
        switch phase {
        case .open, .finalizing:
            phase = .rolledBack
            await ModificationTracker.shared.rollbackTransaction(modificationTransaction)
        case .committed, .rolledBack:
            return
        }
    }

    /// The order a final save and its commit run in. With `checksCancellation`
    /// (the incremental run's), a run cancelled before its save saves nothing,
    /// and one cancelled after it still commits, because the save made the
    /// staged ledger transition durable and the tracker's success must follow
    /// it, but throws before `afterCommit`, which is not part of that transaction.
    static func saveThenCommit(
        checksCancellation: Bool,
        save: () async throws -> Void,
        commit: () async throws -> Void,
        afterCommit: () -> Void
    ) async throws {
        if checksCancellation {
            try Task.checkCancellation()
        }
        try await save()
        try await commit()
        if checksCancellation {
            try Task.checkCancellation()
        }
        afterCommit()
    }

    private func saveFinal(
        _ updates: FinalUpdates,
        insideTurn: @escaping @Sendable () async throws -> Void,
        fileID: StaticString,
        line: UInt
    ) async throws {
        let context = self.context
        let conversationManager = self.conversationManager
        let coreDataStack = self.coreDataStack
        try await rollupMutationSerializer.performThrowingSyncMutation(
            conversationIDs: updates.rollupIDs.union(updates.displayNameOnlyIDs),
            in: context,
            fileID: fileID,
            line: line
        ) {
            try await insideTurn()
            if !updates.rollupIDs.isEmpty {
                await conversationManager.updateRollupsForModifiedConversations(
                    conversationIDs: updates.rollupIDs,
                    in: context
                )
            }
            if !updates.displayNameOnlyIDs.isEmpty {
                await conversationManager.updateConversationDisplayNames(
                    conversationIDs: updates.displayNameOnlyIDs,
                    in: context
                )
            }
            try await coreDataStack.saveAsync(context: context)
        }
    }
}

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
            return "An intermediate sync save was refused because the run's final save had begun."
        case .finalizeAlreadyBegan:
            return "A sync run's final save was asked for twice."
        }
    }
}
