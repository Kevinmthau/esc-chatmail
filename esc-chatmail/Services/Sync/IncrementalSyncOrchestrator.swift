import Foundation
import CoreData

/// Result of incremental sync operation
struct IncrementalSyncResult: Sendable {
    let newMessagesCount: Int
    let labelChangesProcessed: Int
    let hadWarnings: Bool
    /// True only when durable history progress remains intentionally held or
    /// checkpointed and another sync should be scheduled promptly. What a
    /// background task schedules its catch-up on, and what keeps a processing
    /// task from running the store maintenance (`SyncEngine`). Never what the
    /// foreground queues an immediate run on: that is `hasDurableContinuation`.
    let needsFollowUp: Bool
    /// True only for a truncated history slice whose plan advanced: the run
    /// staged the next page's token, and the rest of the new mail is waiting
    /// behind it. What the foreground's immediate continuation is queued on
    /// (`SyncEngine.triggerIncrementalSyncIfPossible`).
    ///
    /// False for a held run (architecture review 2026-11, sync-engine#2): a
    /// held run is followed by the periodic loop, never at once. Chained back to
    /// back, three held runs spent the escape hatch's three strikes within
    /// seconds of one burst of 429s or 5xx, and each re-fetched the whole
    /// frozen slice. False too on the initial-sync fallback, history recovery
    /// and the app refresh's deferrals, which have no continuation token.
    let hasDurableContinuation: Bool
    /// What the history slice's message fetches say about a Gmail rate limit,
    /// for `SyncEngine`'s wait before the next run (`SyncRateLimitBackoff`):
    /// `.limited` when a GET was still refused for one when the fetches ended
    /// (its last pass, or the pass an app refresh could not wait out), else
    /// `.unlimited`. `.none` on every path that fetches no slice (history
    /// recovery, the initial-sync fallback, the app refresh's deferrals), whose
    /// GETs this does not read: they leave the wait as it was, never end it.
    var rateLimitEvidence: SyncRateLimitBackoff.Evidence = .none
    /// The missed-message check found mail Gmail has and the device lacks, and a fetch of it
    /// failed (`ReconciliationPhase`'s `failedMissedIds`; the IDs are kept for the next sync,
    /// `SyncReconciliation.settleMissedMessageFetches`). Neither a warning nor a held cursor:
    /// the slice's own result stands. False on every path that runs no reconciliation.
    var missedMessageFetchFailed = false

    /// A quiet run: no new message, no history record, no warning, no failed missed-message
    /// fetch and nothing to follow. What lets the foreground's periodic loop lengthen its
    /// interval while the app is not in front (`SyncCadencePolicy`); anything else brings it
    /// back to the base interval.
    ///
    /// A warning counts as something found: a history recovery reports no counts but did list
    /// the mailbox, and a held run or a failed fetch is mail the loop should ask about again at
    /// the base interval. So is a failed missed-message fetch, which is neither a warning nor a
    /// held cursor (`missedMessageFetchFailed`). An initial-sync fallback that
    /// completed reports no warning and reads as quiet; one that did not is held and is not.
    /// What the missed-message check and label reconciliation repair is not counted, since the
    /// result does not report it: a run in which only they changed something reads as quiet.
    var foundNothing: Bool {
        newMessagesCount == 0
            && labelChangesProcessed == 0
            && !hadWarnings
            && !missedMessageFetchFailed
            && !needsFollowUp
            && !hasDurableContinuation
    }
}

enum IncrementalSyncAccountError: LocalizedError, Equatable {
    case authenticatedAccountMismatch(authenticated: String?, stored: String)
    case profileAccountMismatch(profile: String, stored: String)

    var errorDescription: String? {
        switch self {
        case .authenticatedAccountMismatch(let authenticated, let stored):
            return "Authenticated Gmail account \(authenticated ?? "<missing>") does not match the local account \(stored)."
        case .profileAccountMismatch(let profile, let stored):
            return "Gmail profile \(profile) does not match the local account \(stored)."
        }
    }
}

/// Orchestrates incremental sync using Gmail History API
///
/// Uses composable SyncPhase implementations for each stage:
/// 1. HistoryCollectionPhase - Fetch history changes
/// 2. MessageFetchPhase - Fetch and persist new messages
/// 3. LabelProcessingPhase - Process label changes
/// 4. ReconciliationPhase - Catch missed changes
/// 5. ConversationUpdatePhase - Update conversation rollups
@MainActor
final class IncrementalSyncOrchestrator {

    // MARK: - Dependencies

    private let messageFetcher: MessageFetcher
    private let messagePersister: MessagePersister
    private let historyProcessor: HistoryProcessor
    private let conversationManager: ConversationManager
    private let dataCleanupService: DataCleanupService
    private let reconciliation: SyncReconciliation
    private let coreDataStack: CoreDataStack
    private let failureTracker: SyncFailureTracker
    private let historyCheckpointStore: ForegroundHistoryCheckpointStore
    private let failureCounterStore: SyncFailureCounterCheckpointStore
    private let recoveryWindowCheckpointStore: SyncWindowCheckpointStore
    /// The repair a history recovery owes the rows it did not visit (`HistoryRecoveryRepair`).
    private let recoveryRepairStore: HistoryRecoveryRepairCheckpointStore
    private let aliasRefreshPolicy: SendAsAliasRefreshPolicy
    private let rollupMutationSerializer: ConversationRollupMutationSerializer
    /// Where the run reads `lastSuccessfulSyncTime` and `installTimestamp` and
    /// keeps `lastReconciliationTime`. It must be the store `failureTracker`
    /// and `reconciliation` were given: the tracker writes the last-sync time
    /// that this run's recovery reads. Injected so a test run stays out of
    /// `UserDefaults.standard`, which in a Mac test host is the preferences of
    /// the Mac app the user runs.
    private let defaults: UserDefaults
    /// The "now" recovery's window is measured against: the earlier of the device's time
    /// and Gmail's. It must be the source `failureTracker` stamps the last-sync time with.
    private let serverTime: any ServerTimeSource
    private let historyPageLimit: Int
    private let historyPageSize: Int
    /// Production supplies AuthSession's current-or-persisted email. Keeping
    /// the seam optional lets lower-level orchestrator tests remain focused,
    /// while the app enforces auth == Account == checkpoint before any request.
    private let authenticatedAccountEmail: (() -> String?)?
    /// Creates the run's sync context. Injectable so tests can drive a full
    /// orchestrator run through a save-scripted context and pin what a failed
    /// final save must NOT commit (cursor, tracker success state, ledger rows).
    private let makeSyncContext: () -> NSManagedObjectContext
    /// The time the slice path spaces the escape hatch's strikes by
    /// (`SyncFailureStrikePolicy`), and stamps each strike with.
    private let clock: any SyncClock
    private let log = LogCategory.sync.logger

    private var myAliases: Set<String> = []
    private var sendAsAliases: [SendAsAlias] = []

    // MARK: - Phases (lazily initialized)

    private lazy var messageFetchPhase = MessageFetchPhase(
        messageFetcher: messageFetcher,
        messagePersister: messagePersister
    )

    private lazy var labelProcessingPhase = LabelProcessingPhase(
        historyProcessor: historyProcessor
    )

    private lazy var reconciliationPhase = ReconciliationPhase(
        reconciliation: reconciliation,
        messageFetcher: messageFetcher,
        messagePersister: messagePersister,
        defaults: defaults
    )

    private lazy var conversationUpdatePhase = ConversationUpdatePhase(
        conversationManager: conversationManager
    )

    // MARK: - Initialization

    init(
        messageFetcher: MessageFetcher,
        messagePersister: MessagePersister,
        historyProcessor: HistoryProcessor,
        conversationManager: ConversationManager,
        dataCleanupService: DataCleanupService,
        reconciliation: SyncReconciliation,
        coreDataStack: CoreDataStack,
        failureTracker: SyncFailureTracker = .shared,
        historyCheckpointStore: ForegroundHistoryCheckpointStore = ForegroundHistoryCheckpointStore(),
        failureCounterStore: SyncFailureCounterCheckpointStore = SyncFailureCounterCheckpointStore(),
        recoveryWindowCheckpointStore: SyncWindowCheckpointStore = .historyRecovery,
        recoveryRepairStore: HistoryRecoveryRepairCheckpointStore = HistoryRecoveryRepairCheckpointStore(),
        aliasRefreshPolicy: SendAsAliasRefreshPolicy = SendAsAliasRefreshPolicy(),
        rollupMutationSerializer: ConversationRollupMutationSerializer = .shared,
        defaults: UserDefaults = .standard,
        serverTime: any ServerTimeSource = ServerClockEstimate.shared,
        historyPageLimit: Int = SyncConfig.maxHistoryPagesPerForegroundSlice,
        historyPageSize: Int = SyncConfig.maxHistoryResultsPerRequest,
        authenticatedAccountEmail: (() -> String?)? = nil,
        makeSyncContext: (() -> NSManagedObjectContext)? = nil,
        clock: any SyncClock = SystemSyncClock()
    ) {
        self.messageFetcher = messageFetcher
        self.messagePersister = messagePersister
        self.historyProcessor = historyProcessor
        self.conversationManager = conversationManager
        self.dataCleanupService = dataCleanupService
        self.reconciliation = reconciliation
        self.coreDataStack = coreDataStack
        self.failureTracker = failureTracker
        self.historyCheckpointStore = historyCheckpointStore
        self.failureCounterStore = failureCounterStore
        self.recoveryWindowCheckpointStore = recoveryWindowCheckpointStore
        self.recoveryRepairStore = recoveryRepairStore
        self.aliasRefreshPolicy = aliasRefreshPolicy
        self.rollupMutationSerializer = rollupMutationSerializer
        self.defaults = defaults
        self.serverTime = serverTime
        self.historyPageLimit = historyPageLimit
        self.historyPageSize = historyPageSize
        self.authenticatedAccountEmail = authenticatedAccountEmail
        self.makeSyncContext = makeSyncContext ?? { coreDataStack.newBackgroundContext() }
        self.clock = clock
    }

    // MARK: - Public API

    /// Performs incremental sync using composable phases
    ///
    /// - Parameter allowsDeferrableWork: False for an app refresh, whose
    ///   half minute holds the history slice and little else (scalability
    ///   review step 8): the abandoned-message drain, label reconciliation
    ///   and the fetches of missed messages wait for a foreground sync or a
    ///   processing task, and nothing that marks them done is written. The
    ///   missed-message list call still runs; the IDs it finds are kept for
    ///   that later sync (`SyncReconciliation.deferMissedMessageFetches`).
    ///   Nor does it wait out a rate limit (`MessageFetchWaitBudget.appRefresh`):
    ///   the IDs a 429 refused hold the cursor and the slice saves the rest.
    func performSync(
        historyPageLimit: Int? = nil,
        historyPageSize: Int? = nil,
        allowsExpensiveRecovery: Bool = true,
        allowsDeferrableWork: Bool = true,
        progressHandler: @escaping @MainActor @Sendable (Double, String) -> Void,
        initialSyncFallback: @escaping () async throws -> Void
    ) async throws -> IncrementalSyncResult {
        try await MessageFetchWaitBudget.$current.withValue(
            allowsDeferrableWork ? .standard : .appRefresh
        ) {
            try await performSyncWithinWaitBudget(
                historyPageLimit: historyPageLimit,
                historyPageSize: historyPageSize,
                allowsExpensiveRecovery: allowsExpensiveRecovery,
                allowsDeferrableWork: allowsDeferrableWork,
                progressHandler: progressHandler,
                initialSyncFallback: initialSyncFallback
            )
        }
    }

    private func performSyncWithinWaitBudget(
        historyPageLimit: Int?,
        historyPageSize: Int?,
        allowsExpensiveRecovery: Bool,
        allowsDeferrableWork: Bool,
        progressHandler: @escaping @MainActor @Sendable (Double, String) -> Void,
        initialSyncFallback: @escaping () async throws -> Void
    ) async throws -> IncrementalSyncResult {
        let syncStartTime = Date()
        var timing = SyncTimingRecorder(
            syncType: "incremental",
            budget: SyncRunDurationPolicy.currentSyncBudget
        )
        let historyCollectionPhase = HistoryCollectionPhase(
            messageFetcher: messageFetcher,
            historyProcessor: historyProcessor,
            maxHistoryPages: historyPageLimit ?? self.historyPageLimit,
            maxResultsPerPage: historyPageSize ?? self.historyPageSize
        )

        // Fetch account data
        let accountTimer = timing.start("accountData")
        let accountData: AccountData?
        do {
            accountData = try await fetchValidatedAccountData()
        } catch {
            timing.finish(accountTimer, detail: "failed=true")
            timing.finishRun(outcome: .failed(error))
            throw error
        }
        timing.finish(accountTimer, detail: "hasHistory=\(accountData?.historyId != nil)")

        guard let accountData = accountData, let historyId = accountData.historyId else {
            guard allowsExpensiveRecovery else {
                // BGAppRefreshTask has a short execution window and cannot
                // safely absorb the unbounded initial-sync fallback. Preserve
                // follow-up intent so BackgroundSyncManager can hand the work
                // to a processing task instead.
                log.info("No account/historyId found; deferring initial sync to a processing task")
                timing.finishRun(outcome: .initialFallbackDeferred)
                return IncrementalSyncResult(
                    newMessagesCount: 0,
                    labelChangesProcessed: 0,
                    hadWarnings: true,
                    needsFollowUp: true,
                    hasDurableContinuation: false
                )
            }
            log.info("No account/historyId found, performing initial sync")
            let fallbackTimer = timing.start("initialSyncFallback")
            let initialSyncIncomplete: Bool
            do {
                try await initialSyncFallback()
                // Initial sync deliberately leaves the durable cursor unset
                // when message or ledger work is incomplete. Re-read committed
                // account state so its follow-up intent survives this fallback.
                let refreshedAccountData = try await fetchValidatedAccountData()
                initialSyncIncomplete = refreshedAccountData?.historyId == nil
                timing.finish(
                    fallbackTimer,
                    detail: "incomplete=\(initialSyncIncomplete)"
                )
                timing.finishRun(outcome: .initialFallback(incomplete: initialSyncIncomplete))
            } catch {
                timing.finish(fallbackTimer, detail: "failed=true")
                timing.finishRun(outcome: .failed(error))
                throw error
            }
            return IncrementalSyncResult(
                newMessagesCount: 0,
                labelChangesProcessed: 0,
                hadWarnings: initialSyncIncomplete,
                needsFollowUp: initialSyncIncomplete,
                hasDurableContinuation: false
            )
        }

        log.info("Starting incremental sync with historyId: \(historyId)")
        let setupTimer = timing.start("setup")

        let context = makeSyncContext()
        let modificationTransaction = await ModificationTracker.shared.beginTransaction()
        var committedModificationTransaction = false
        let sendAsRefresh = await refreshSendAsAliases(accountEmail: accountData.email, in: context)
        sendAsAliases = sendAsRefresh.aliases
        // What Contacts say about the user's own addresses is adopted before the
        // run routes mail, not only in its cleanup after it (`adoptContactsBeforeRouting`).
        // With the addresses this run refreshed: the Account row does not have the
        // new send-as addresses until the run saves.
        await dataCleanupService.adoptContactsBeforeRouting(
            knownAddresses: Set([accountData.email] + sendAsAliases.map(\.emailAddress))
        )
        myAliases = await AliasManager.shared.getAliases(from: context)
        let labelIds = await messagePersister.prefetchLabelIds(in: context)
        timing.finish(setupTimer, detail: "aliases=\(myAliases.count) sendAs=\(sendAsAliases.count) labels=\(labelIds.count)")

        let historyCollectionContext = SyncPhaseContext(
            coreDataContext: context,
            labelIds: labelIds,
            myAliases: myAliases,
            sendAsAliases: sendAsAliases,
            modificationTransaction: modificationTransaction,
            syncStartTime: syncStartTime,
            progressHandler: progressHandler,
            failureTracker: failureTracker,
            sourceHistoryId: historyId
        )

        var activeHistoryCheckpoint: ForegroundHistoryCheckpoint?
        var activeStrikes = SyncFailureStrikes.cleared

        do {
            // Phase 1: collect one bounded history slice. A compatible model-v3
            // checkpoint resumes at its page token while the Account cursor
            // remains frozen at `historyId`.
            let historyTimer = timing.start("historyCollection")
            activeHistoryCheckpoint = try await historyCheckpointStore.loadCompatible(
                accountEmail: accountData.email,
                startHistoryId: historyId,
                in: context
            )
            if activeHistoryCheckpoint != nil {
                log.info("Resuming foreground history from a durable checkpoint")
            }
            let legacyFailureCount = await failureTracker.consecutiveFailureCount
            activeStrikes = try await failureCounterStore.load(
                accountEmail: accountData.email,
                legacyConsecutiveFailureCount: legacyFailureCount,
                in: context
            ).strikes

            let historyResult: HistoryCollectionResult
            do {
                historyResult = try await historyCollectionPhase.execute(
                    input: HistoryCollectionRequest(
                        startHistoryId: historyId,
                        pageToken: activeHistoryCheckpoint?.pageToken
                    ),
                    context: historyCollectionContext
                )
            } catch let error as APIError {
                // Gmail page tokens are opaque and may expire independently of
                // the still-valid history cursor. A 4xx on a persisted token is
                // safe to recover by durably discarding it and replaying from
                // the frozen cursor once. Initial-page invalid-data errors still
                // propagate because they indicate a different request defect.
                guard activeHistoryCheckpoint?.pageToken != nil,
                      case .invalidHistoryPageToken = error else {
                    throw error
                }

                log.warning("Stored foreground history page token was rejected; restarting from the frozen cursor")
                try await historyCheckpointStore.stageClear(in: context)
                try await coreDataStack.saveAsync(context: context)
                activeHistoryCheckpoint = nil
                historyResult = try await historyCollectionPhase.execute(
                    input: HistoryCollectionRequest(startHistoryId: historyId, pageToken: nil),
                    context: historyCollectionContext
                )
            }
            timing.finish(
                historyTimer,
                detail: "records=\(historyResult.records.count) newMessages=\(historyResult.newMessageIds.count) truncated=\(historyResult.wasTruncated)"
            )
            let allowsIntermediateContextSaves = Self.allowsIntermediateContextSaves(
                for: historyResult.records
            )
            let phaseContext = SyncPhaseContext(
                coreDataContext: context,
                labelIds: labelIds,
                myAliases: myAliases,
                sendAsAliases: sendAsAliases,
                modificationTransaction: modificationTransaction,
                allowsIntermediateContextSaves: allowsIntermediateContextSaves,
                syncStartTime: syncStartTime,
                progressHandler: progressHandler,
                failureTracker: failureTracker,
                sourceHistoryId: historyId
            )

            // Phase 2: Fetch new messages. A replay of a slice an earlier run attempted (held,
            // or ended before its save) leaves out what that run already stored
            // (`SliceReplayFilter`, sync-engine#3, sync-persist-path#3): those IDs are not
            // attempted, so they are in no bucket of the result and not counted as persisted.
            // The attempt is recorded before anything is stored, so a run that dies from here
            // on leaves it for the next.
            let messageFetchTimer = timing.start("messageFetch")
            let slicePosition = HistorySliceAttemptMarker.position(
                accountEmail: accountData.email,
                historyId: historyId,
                pageToken: activeHistoryCheckpoint?.pageToken
            )
            let sliceAttempts = HistorySliceAttemptMarker(defaults: defaults)
            let isReplay = activeStrikes.count > 0 || sliceAttempts.wasAttempted(slicePosition)
            // Only a slice with messages to fetch is one a replay can save fetches on;
            // a quiet run writes nothing (background-energy#4).
            if !historyResult.newMessageIds.isEmpty {
                sliceAttempts.recordAttempt(slicePosition)
            }
            let replayPartition = await SliceReplayFilter.partition(
                historyResult.newMessageIds,
                isReplay: isReplay,
                lastFailingSetIsStaged: !(await failureTracker.hasUnstagedFailingSet),
                in: context
            )
            if !replayPartition.skippedStoredIds.isEmpty {
                log.info("Replaying an attempted history slice; not fetching \(replayPartition.skippedStoredIds.count) messages already stored")
                // Rolled up as if fetched: a held run that threw after a batch save rolled its
                // tracker back, and its refetch was what tracked them again.
                await ModificationTracker.shared.trackModifiedConversations(
                    replayPartition.skippedConversationIDs,
                    in: modificationTransaction
                )
            }
            let fetchResult = try await messageFetchPhase.execute(
                input: replayPartition.idsToFetch,
                context: phaseContext
            )
            timing.finish(
                messageFetchTimer,
                detail: "success=\(fetchResult.successfulCount) failed=\(fetchResult.failedIds.count) skippedStored=\(replayPartition.skippedStoredIds.count)"
            )

            // Phase 2b: Retry previously abandoned messages. Their failures must not
            // influence historyId advancement — the cursor moved past them when they
            // were abandoned. The outcome is staged into the sync context so ledger
            // resolution commits atomically with the recovered messages; if the save
            // fails, the staged changes die with the context and every record stays
            // for the next drain.
            //
            // Not in an app refresh: up to `maxAbandonedMessagesPerSync` full
            // fetches the cursor does not wait on, and the drain alone owns
            // the rows' retry counts, so leaving them is not a failure.
            let abandonedRetryTimer = timing.start("abandonedRetry")
            let abandonedOutcome = allowsDeferrableWork
                ? try await retryAbandonedMessages(phaseContext: phaseContext)
                : .empty
            await failureTracker.stageAbandonedRetryOutcome(
                recoveredIds: abandonedOutcome.recoveredIds,
                goneIds: abandonedOutcome.goneIds,
                failedIds: abandonedOutcome.failedIds,
                transientlyFailedIds: abandonedOutcome.transientlyFailedIds,
                in: context
            )
            timing.finish(
                abandonedRetryTimer,
                detail: "recovered=\(abandonedOutcome.recoveredIds.count) gone=\(abandonedOutcome.goneIds.count) failed=\(abandonedOutcome.failedIds.count) transient=\(abandonedOutcome.transientlyFailedIds.count)"
            )

            // Phase 2c: Fetch again a few stored messages whose bodies show a wrong
            // charset decode (`BodyDamageRepairQueue`, gap-mime-decoding-i18n#5).
            // Update-only, outside the failure ledger and the cursor: nothing here
            // is staged into the tracker, and the queue is settled only once the
            // run has saved. Not in an app refresh, as the drain above, and only
            // after a terminal, clean slice, as the history-recovery repair: a
            // slice still catching up, or one that will retry its failures, should
            // commit its own mail first, and the repair's GETs wait on nothing.
            let bodyDamageTimer = timing.start("bodyDamageRepair")
            let bodyDamageOutcome = allowsDeferrableWork
                && allowsExpensiveRecovery
                && historyResult.nextPageToken == nil
                && !fetchResult.hasFailures
                ? try await repairDamagedBodies(
                    phaseContext: phaseContext,
                    excluding: Set(replayPartition.idsToFetch)
                        .union(abandonedOutcome.recoveredIds)
                        .union(abandonedOutcome.goneIds)
                        .union(abandonedOutcome.failedIds)
                        .union(abandonedOutcome.transientlyFailedIds)
                )
                : .empty
            timing.finish(
                bodyDamageTimer,
                detail: "resolved=\(bodyDamageOutcome.resolvedIds.count) failed=\(bodyDamageOutcome.failedIds.count) deferred=\(bodyDamageOutcome.deferredIds.count)"
            )

            // Phase 3: Process label changes (AFTER messages are fetched)
            let labelTimer = timing.start("labelProcessing")
            try await labelProcessingPhase.execute(
                input: historyResult.records,
                context: phaseContext
            )
            timing.finish(labelTimer, detail: "records=\(historyResult.records.count)")
            if phaseContext.allowsIntermediateContextSaves {
                let flushTimer = timing.start("intermediateFlush")
                // Claimed, not read: the final save rolls up and renames only
                // what was tracked after this flush (`claimPendingConversationUpdates`).
                let claimedUpdates = await ModificationTracker.shared
                    .claimPendingConversationUpdates(in: modificationTransaction)
                let intermediateRollupConversationIDs = claimedUpdates.rollupIDs
                let intermediateDisplayNameConversationIDs = claimedUpdates.displayNameOnlyIDs
                let intermediateAffectedConversationIDs = intermediateRollupConversationIDs
                    .union(intermediateDisplayNameConversationIDs)
                let conversationManager = self.conversationManager
                let coreDataStack = self.coreDataStack
                try await rollupMutationSerializer.performThrowingSyncMutation(
                    conversationIDs: intermediateAffectedConversationIDs,
                    in: context
                ) {
                    // A rollup or name refresh that could not read its
                    // conversations applied nothing (it answers false), and
                    // what it claimed is not handed out again: those are
                    // tracked once more, so the final save tries them again.
                    // Dropped, the conversation kept whatever the batch saves
                    // and label processing left, a chat still in the inbox
                    // with no INBOX message among them, behind an advancing
                    // cursor.
                    if !intermediateRollupConversationIDs.isEmpty,
                       !(await conversationManager.updateRollupsForModifiedConversations(
                           conversationIDs: intermediateRollupConversationIDs,
                           in: context
                       )) {
                        await ModificationTracker.shared.trackModifiedConversations(
                            intermediateRollupConversationIDs,
                            in: modificationTransaction
                        )
                    }
                    if !intermediateDisplayNameConversationIDs.isEmpty,
                       !(await conversationManager.updateConversationDisplayNames(
                           conversationIDs: intermediateDisplayNameConversationIDs,
                           in: context
                       )) {
                        await ModificationTracker.shared.trackDisplayNameOnlyConversations(
                            intermediateDisplayNameConversationIDs,
                            in: modificationTransaction
                        )
                    }
                    try await coreDataStack.saveAsync(context: context)
                }
                log.debug("Flushed sync changes after label processing")
                timing.finish(flushTimer)
            } else {
                log.debug("Deferring mid-sync flush because history includes destructive local changes")
            }

            // Phase 4: Reconciliation
            // The missed-message check inside the phase stays per-sync by
            // design: it is the cheap (single list call) safety net against
            // dropped history/push events. Label reconciliation is the
            // expensive half (~1 metadata GET per recent message) and is
            // TTL-gated below.
            let noHistoryChanges = historyResult.records.isEmpty && historyResult.newMessageIds.isEmpty
            // An app refresh skips label reconciliation (about one metadata
            // GET per recent message) and records no reconciliation time, so
            // the next foreground or processing sync still finds it due.
            let shouldSkipReconciliation = !allowsDeferrableWork || Self.shouldSkipLabelReconciliation(
                noHistoryChanges: noHistoryChanges,
                lastReconciliation: defaults.double(forKey: SyncConfig.lastReconciliationTimeKey),
                now: Date().timeIntervalSince1970
            )
            let reconciliationTimer = timing.start("reconciliation")
            let reconciliationResult = try await reconciliationPhase.execute(
                input: ReconciliationInput(
                    skipLabelReconciliation: shouldSkipReconciliation,
                    defersMissedMessageFetches: !allowsDeferrableWork,
                    probesDeliveryUnknownSends: DeliveryUnknownProbePolicy.allowsProbing(
                        allowsExpensiveWork: allowsExpensiveRecovery,
                        historySliceIsTerminal: historyResult.nextPageToken == nil,
                        hadFetchFailures: fetchResult.hasFailures
                    )
                ),
                context: phaseContext
            )
            timing.finish(
                reconciliationTimer,
                detail: "labelOutcome=\(reconciliationResult.labelOutcome) \(reconciliationResult.diagnostics.summary)"
            )

            // One batch of the repair an earlier history recovery owes the rows it did
            // not visit. Planned here (network work, nothing written), applied in the
            // final save's rollup block and saved with its progress. Only after a
            // terminal, clean slice, as the delivery-unknown probe: its requests come
            // before the final save, and a slice still catching up, or one that will
            // retry its failures, should commit its own mail first.
            let repairTimer = timing.start("historyRecoveryRepair")
            let recoveryRepairStep = try await planHistoryRecoveryRepair(
                accountEmail: accountData.email,
                allowsExpensiveWork: allowsExpensiveRecovery
                    && historyResult.nextPageToken == nil
                    && !fetchResult.hasFailures,
                in: context
            )
            timing.finish(repairTimer, detail: recoveryRepairStep.map { "\($0.plan.progress)" } ?? "none")

            // A row the drain gave up on leaves the ledger once its message is
            // stored (by this run's history, its missed-message check or an
            // earlier run), and with it the banner (sync-persist-path#6). Staged
            // after reconciliation, so it commits with the messages this run
            // stored. Not in an app refresh, which leaves the drain alone too.
            if allowsDeferrableWork {
                let cleared = await failureTracker.stageClearingStoredExhaustedMessages(in: context)
                if let cleared, cleared > 0 {
                    log.info("Cleared \(cleared) exhausted sync messages now stored")
                }
            }

            // Resolve this slice's ledger before advancing either continuation
            // or cursor. Below the failure threshold the current checkpoint is
            // left untouched so the same slice is retried. Once every outcome
            // is clean or durably abandoned, a non-terminal slice advances only
            // its checkpoint; the Account cursor advances only at Gmail's end.
            //
            // A failing run spends a strike only once the spacing has passed
            // since the last one (`SyncFailureStrikePolicy`, sync-engine#2), so
            // three strikes take ten minutes at least, never one chain of runs.
            let historyAdvanceTimer = timing.start("historyAdvanceDecision")
            let proposedStrikes = fetchResult.hasFailures
                ? SyncFailureStrikePolicy.proposed(
                    after: activeStrikes,
                    now: clock.now(),
                    spacing: SyncFailureStrikePolicy.slice
                )
                : .cleared
            if fetchResult.hasFailures, proposedStrikes == activeStrikes {
                log.info("Failing run within the strike spacing; holding at \(activeStrikes.count) strikes")
            }
            let advancePlan = await failureTracker.planHistoryAdvance(
                hadFailures: fetchResult.hasFailures,
                consecutiveFailureCount: proposedStrikes.count,
                in: context
            )
            timing.finish(historyAdvanceTimer, detail: "advance=\(advancePlan.shouldAdvance)")

            // Stage the strike only after the optional intermediate flush.
            // It now commits with the final ledger transition and cursor or
            // continuation movement, eliminating the old one-high crash gap.
            // Its time goes in the same row and the same save.
            let durableStrikes = SyncFailureStrikePolicy.staged(
                prior: activeStrikes,
                proposed: proposedStrikes,
                hadFailures: fetchResult.hasFailures,
                advanced: advancePlan.shouldAdvance
            )
            try await failureCounterStore.stage(
                consecutiveFailureCount: durableStrikes.count,
                lastStrikeAt: durableStrikes.lastStrikeAt,
                accountEmail: accountData.email,
                in: context
            )

            if advancePlan.shouldAdvance {
                if let nextPageToken = historyResult.nextPageToken {
                    try await historyCheckpointStore.stageProgress(
                        accountEmail: accountData.email,
                        startHistoryId: historyId,
                        pageToken: nextPageToken,
                        in: context
                    )
                    log.info("Staged foreground history continuation for the next sync slice")
                } else {
                    try await historyCheckpointStore.stageClear(in: context)
                    try await messagePersister.setAccountHistoryId(historyResult.latestHistoryId, in: context)
                }
            } else {
                // Do not move the progress row: an existing continuation stays
                // at this slice, while a first-slice failure naturally retries
                // from the frozen Account cursor with no progress row.
                log.info("History slice remains at its current durable position for retry")
            }

            let trackedModifiedConversations = await ModificationTracker.shared.modifiedConversations(in: modificationTransaction)
            // The repair's conversations take their turns with the rest, and get their
            // rollups recomputed whether or not the repair ends up changing them.
            let modifiedConversations = trackedModifiedConversations
                .union(recoveryRepairStep?.plan.conversationObjectIDs ?? [])
            let trackedDisplayNameOnlyConversations = await ModificationTracker.shared
                .displayNameOnlyConversations(in: modificationTransaction)
            let displayNameOnlyConversations = trackedDisplayNameOnlyConversations.subtracting(modifiedConversations)
            let affectedConversationIDs = modifiedConversations.union(displayNameOnlyConversations)

            // Keep historyId advancement and rollup updates in the same durable save.
            progressHandler(0.99, "Saving changes...")
            let persistenceTimer = timing.start("conversationUpdatesAndSave")
            let conversationUpdatePhase = self.conversationUpdatePhase
            phaseContext.reportProgress(
                0,
                status: "Updating conversations...",
                phase: conversationUpdatePhase
            )
            let conversationManager = self.conversationManager
            let coreDataStack = self.coreDataStack
            try await Self.finalizePersistence(
                labelReconciliationOutcome: reconciliationResult.labelOutcome,
                save: {
                    try await self.rollupMutationSerializer.performThrowingSyncMutation(
                        conversationIDs: affectedConversationIDs,
                        in: context
                    ) {
                        // Inside the conversations' turns, so an Archive or a mark-read
                        // of one of them is wholly before or after it.
                        if let recoveryRepairStep {
                            try await self.applyHistoryRecoveryRepair(recoveryRepairStep, in: context)
                        }
                        if !modifiedConversations.isEmpty {
                            await conversationManager.updateRollupsForModifiedConversations(
                                conversationIDs: modifiedConversations,
                                in: context
                            )
                        }
                        if !displayNameOnlyConversations.isEmpty {
                            await conversationManager.updateConversationDisplayNames(
                                conversationIDs: displayNameOnlyConversations,
                                in: context
                            )
                        }
                        try await coreDataStack.saveAsync(context: context)
                    }
                },
                commit: {
                    _ = await ModificationTracker.shared.commitTransaction(modificationTransaction)
                    committedModificationTransaction = true
                    await ModificationTracker.shared.consumeCommittedTransaction(modificationTransaction)

                    // The save above durably committed the cursor and staged
                    // ledger transition. Apply the tracker's matching success
                    // state before the post-save cancellation check so a
                    // cancelled run cannot strand newly abandoned rows behind
                    // a stale in-memory cache.
                    await failureTracker.commit(
                        advancePlan,
                        recordsSuccessfulSync: !historyResult.wasTruncated
                    )
                    await failureTracker.retireLegacyCounterState()
                    // The next run lists from the advanced cursor or the staged
                    // continuation, so this slice is not one to replay.
                    if advancePlan.shouldAdvance {
                        sliceAttempts.forgetAttempt()
                    }
                    // The refresh's time goes with the save that carried its list.
                    // Recorded at the refresh, before any save, a run that failed lost
                    // the list and kept the time, so for the next 24 hours every run
                    // read the list Gmail had replaced (architecture review 2026-11,
                    // data-model#6).
                    if sendAsRefresh.stagedFetchedList {
                        self.aliasRefreshPolicy.recordSuccessfulRefresh(accountEmail: accountData.email)
                    }
                    // Their messages, where fetched, are in the save above;
                    // those that failed are kept for the next sync.
                    self.reconciliation.settleMissedMessageFetches(
                        attemptedDeferredIds: reconciliationResult.attemptedDeferredMissedIds,
                        failedIds: reconciliationResult.failedMissedIds
                    )
                    // The check's resume cursor goes with the save that holds
                    // what its listing found; written at list time, a run that
                    // died before this save skipped those pages for good.
                    self.reconciliation.applyMissedMessageCursorUpdate(
                        reconciliationResult.missedMessageCursorUpdate
                    )
                    // The refetched bodies are in the save above.
                    self.bodyDamageRepairQueue.settle(
                        resolved: bodyDamageOutcome.resolvedIds,
                        failed: bodyDamageOutcome.failedIds,
                        deferred: bodyDamageOutcome.deferredIds
                    )
                },
                recordReconciliation: {
                    self.recordReconciliationTime()
                }
            )
            phaseContext.reportProgress(
                1,
                status: "Conversations updated",
                phase: conversationUpdatePhase
            )
            timing.finish(
                persistenceTimer,
                detail: "rollups=\(modifiedConversations.count) names=\(displayNameOnlyConversations.count)"
            )

            // The flag-gated migrations only. The store-wide maintenance
            // passes are a run of their own, which `SyncEngine` starts once
            // this run has ended (`runStoreMaintenanceAfterSync()`).
            let cleanupTimer = timing.start("incrementalCleanup")
            await dataCleanupService.runIncrementalCleanup()
            timing.finish(cleanupTimer)
            // Publish only after cleanup has finished mutating the message
            // dataset so observers reconcile against the final sync state.
            NotificationCenter.default.post(name: .syncCompleted, object: nil)
            timing.finishRun(outcome: .incrementalSuccess(
                newMessages: fetchResult.successfulCount,
                labelRecords: historyResult.records.count,
                continuation: historyResult.wasTruncated,
                warnings: fetchResult.hasFailures
            ))

            return IncrementalSyncResult(
                newMessagesCount: fetchResult.successfulCount,
                labelChangesProcessed: historyResult.records.count,
                hadWarnings: fetchResult.hasFailures || historyResult.wasTruncated,
                needsFollowUp: historyResult.wasTruncated || !advancePlan.shouldAdvance,
                hasDurableContinuation: historyResult.wasTruncated && advancePlan.shouldAdvance,
                // The repair's GETs count too: Gmail refused them in this run, and
                // an `.unlimited` here would end the engine's wait.
                rateLimitEvidence: fetchResult.rateLimitedFailedIds.isEmpty && bodyDamageOutcome.rateLimitedIds.isEmpty
                    ? .unlimited
                    : .limited,
                missedMessageFetchFailed: !reconciliationResult.failedMissedIds.isEmpty
            )

        } catch let error as APIError {
            if !committedModificationTransaction {
                await ModificationTracker.shared.rollbackTransaction(modificationTransaction)
            }
            if case .historyIdExpired = error {
                log.warning("History ID expired, preparing recovery sync")
                guard await StaticRemoteConfigProvider.shared.isEnabled(.syncRecoveryEnabled) else {
                    log.warning("History recovery skipped because sync recovery is disabled by remote config")
                    throw error
                }
                guard allowsExpensiveRecovery else {
                    log.info("History ID expired; deferring mailbox recovery to a processing task")
                    timing.finishRun(outcome: .historyRecoveryDeferred)
                    return IncrementalSyncResult(
                        newMessagesCount: 0,
                        labelChangesProcessed: 0,
                        hadWarnings: true,
                        needsFollowUp: true,
                        hasDurableContinuation: false
                    )
                }
                let recoveryTimer = timing.start("historyRecovery")
                let recoveryNeedsFollowUp: Bool
                do {
                    recoveryNeedsFollowUp = try await performHistoryRecoverySync(
                        accountEmail: accountData.email,
                        priorStrikes: activeStrikes,
                        progressHandler: progressHandler
                    )
                    timing.finish(recoveryTimer)
                    timing.finishRun(outcome: .historyRecovery(warnings: true))
                } catch {
                    timing.finish(recoveryTimer, detail: "failed=true")
                    timing.finishRun(outcome: .failed(error))
                    throw error
                }
                return IncrementalSyncResult(
                    newMessagesCount: 0,
                    labelChangesProcessed: 0,
                    hadWarnings: true,
                    needsFollowUp: recoveryNeedsFollowUp,
                    hasDurableContinuation: false
                )
            }
            timing.finishRun(outcome: .failed(error))
            throw error
        } catch {
            if !committedModificationTransaction {
                await ModificationTracker.shared.rollbackTransaction(modificationTransaction)
            }
            timing.finishRun(outcome: .failed(error))
            throw error
        }
    }

    /// Validates every surviving account row before selecting a history
    /// cursor. A failed account reset can leave both old and new rows in the
    /// store, so validating only whichever row Core Data returns first would
    /// make account isolation nondeterministic.
    private func fetchValidatedAccountData() async throws -> AccountData? {
        let accountRows = try await messagePersister.fetchAllAccountData()
        guard let accountData = accountRows.first else {
            return nil
        }

        if let authenticatedAccountEmail {
            let authenticatedEmail = authenticatedAccountEmail()
            guard let authenticatedEmail else {
                throw IncrementalSyncAccountError.authenticatedAccountMismatch(
                    authenticated: authenticatedEmail,
                    stored: accountData.email
                )
            }
            if let mismatchedAccount = accountRows.first(where: {
                authenticatedEmail.caseInsensitiveCompare($0.email) != .orderedSame
            }) {
                throw IncrementalSyncAccountError.authenticatedAccountMismatch(
                    authenticated: authenticatedEmail,
                    stored: mismatchedAccount.email
                )
            }
        }

        return accountData
    }

    // MARK: - Abandoned Message Retry

    private struct AbandonedRetryOutcome {
        let recoveredIds: [String]
        let goneIds: [String]
        /// Message-scoped: spends the row's retryCount.
        let failedIds: [String]
        /// A timeout, network error, 5xx or 429: stamps the backoff only.
        let transientlyFailedIds: [String]

        static let empty = AbandonedRetryOutcome(
            recoveredIds: [],
            goneIds: [],
            failedIds: [],
            transientlyFailedIds: []
        )
    }

    /// Makes one fetch attempt for messages previously abandoned by the failure
    /// tracker, persisting any that now succeed into the sync context. The returned
    /// outcome is staged into the same context (stageAbandonedRetryOutcome) so
    /// ledger resolution and the recovered messages commit in one save.
    private func retryAbandonedMessages(phaseContext: SyncPhaseContext) async throws -> AbandonedRetryOutcome {
        let ids = await failureTracker.fetchRetryableAbandonedMessageIds()
        guard !ids.isEmpty else { return .empty }

        log.info("Retrying \(ids.count) previously abandoned messages")
        let result = try await messageFetcher.fetchAbandonedMessages(ids)

        // A fetched message can still be skipped by the persister (e.g.
        // unprocessable payload), so "recovered" is what the persistence
        // report says actually reached the context — otherwise the tracking
        // record would be deleted with no Message row to show for it. An
        // excluded message (moved to spam/trash since abandonment) is
        // resolved: nothing local remains to recover. Unprocessable payloads
        // stay failed and age out via the drain's retry cap.
        var report = MessagePersistenceReport.empty
        if !result.fetched.isEmpty {
            do {
                report = try await messagePersister.saveMessages(
                    result.fetched,
                    labelIds: phaseContext.labelIds,
                    myAliases: phaseContext.myAliases,
                    sendAsAliases: phaseContext.sendAsAliases,
                    modificationTransaction: phaseContext.modificationTransaction,
                    in: phaseContext.coreDataContext
                )
            } catch let apiError as APIError where apiError.isAccountScopedSyncAbort {
                // A credential/quota outage says nothing about this message
                // and affects the whole account. Let the outer transaction
                // abort so no cursor, counter, message, or drain state moves.
                throw apiError
            } catch let abort as SyncResourceAbort {
                // A full disk fails every later write too, so it ends the run the same way.
                throw abort
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // A drain-local infrastructure failure proves nothing about
                // the fetched messages, but need not freeze the current
                // history window. Give those successful fetches NO outcome so
                // their durable pointers remain eligible next run. Fetch-level
                // verdicts (404s and message-scoped failures) remain valid.
                Log.error("Abandoned-message retry aborted by persistence failure", category: .sync, error: error)
                return AbandonedRetryOutcome(
                    recoveredIds: [],
                    goneIds: result.goneIds,
                    failedIds: result.failedIds,
                    transientlyFailedIds: result.transientlyFailedIds
                )
            }
        }

        // A failed persist of a fetched message spends a retry, as it always
        // did: the persistence report gives no cause, so a body part whose GET
        // failed for a transient reason cannot be told from a row that will
        // never store. Only the fetch's own transient failures are spared.
        return AbandonedRetryOutcome(
            recoveredIds: report.persistedIds + report.excludedIds,
            goneIds: result.goneIds,
            failedIds: result.failedIds + report.failedIds + report.unprocessableIds,
            transientlyFailedIds: result.transientlyFailedIds
        )
    }

    // MARK: - Damaged Body Repair

    private struct BodyDamageRepairOutcome {
        /// Refetched and rewritten, excluded (now Spam or Trash, its row removed),
        /// unprocessable, gone from Gmail, or no longer stored: out of the queue.
        let resolvedIds: [String]
        /// Refused for a reason about the message, or not rewritten: an attempt
        /// spent, kept until the cap.
        let failedIds: [String]
        /// Not fetched for a reason that says nothing about the message (a timeout,
        /// a dropped connection, a 5xx, a 429): no attempt spent, moved behind the
        /// others (`BodyDamageRepairQueue.settle`).
        let deferredIds: [String]
        /// Those of `deferredIds` refused for a rate limit, for the run's evidence.
        let rateLimitedIds: [String]

        static let empty = BodyDamageRepairOutcome(resolvedIds: [], failedIds: [], deferredIds: [], rateLimitedIds: [])
    }

    /// The queue the launch scan fills, in this run's defaults.
    private var bodyDamageRepairQueue: BodyDamageRepairQueue {
        BodyDamageRepairQueue(defaults: defaults)
    }

    /// Fetches up to `SyncConfig.maxBodyDamageRepairsPerSync` queued messages once
    /// each, through the abandoned drain's fetch, and rewrites their stored rows in
    /// the sync context, never creating one (`createsMissingMessages: false`): a row
    /// deleted since the scan stays deleted, as the mailbox starts at sign-in. The
    /// rows' rewrite is the update path's, which saves the body, re-derives the
    /// preview and re-stamps the verdict.
    ///
    /// Every message a live pending action still has to change in Gmail waits,
    /// queued, stars included (`PendingActionTargets.everyLiveTargetMessageID`): the
    /// update path keeps a row's mailbox state only while its 30-minute marker is
    /// fresh, and this pass is the first to refetch arbitrary old rows, so a mark
    /// read, an archive or a star still queued behind a lapsed marker would be
    /// overwritten with Gmail's state from before it. An action queued after the
    /// read stamps a fresh marker in the same save (`PendingActionEnqueue`), which
    /// the update path keeps. A read of the actions that fails fetches nothing this
    /// run, and settles nothing.
    private func repairDamagedBodies(
        phaseContext: SyncPhaseContext,
        excluding fetchedThisRun: Set<String>
    ) async throws -> BodyDamageRepairOutcome {
        let context = phaseContext.coreDataContext
        let waitingOnActions: Set<String>
        do {
            waitingOnActions = try await context.perform {
                try PendingActionTargets.everyLiveTargetMessageID(in: context)
            }
        } catch {
            Log.error("Damaged-body refetch skipped: the pending actions could not be read", category: .sync, error: error)
            return .empty
        }
        let ids = bodyDamageRepairQueue.next(
            limit: SyncConfig.maxBodyDamageRepairsPerSync,
            excluding: fetchedThisRun.union(waitingOnActions)
        )
        guard !ids.isEmpty else { return .empty }

        log.info("Fetching again \(ids.count) messages whose stored bodies show a wrong charset decode")
        let result = try await messageFetcher.fetchAbandonedMessages(ids)

        var report = MessagePersistenceReport.empty
        if !result.fetched.isEmpty {
            do {
                report = try await messagePersister.saveMessages(
                    result.fetched,
                    labelIds: phaseContext.labelIds,
                    myAliases: phaseContext.myAliases,
                    sendAsAliases: phaseContext.sendAsAliases,
                    modificationTransaction: phaseContext.modificationTransaction,
                    createsMissingMessages: false,
                    in: phaseContext.coreDataContext
                )
            } catch let apiError as APIError where apiError.isAccountScopedSyncAbort {
                throw apiError
            } catch let abort as SyncResourceAbort {
                throw abort
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Proves nothing about the fetched messages: none of them is
                // settled, so each is fetched again by a later sync.
                Log.error("Damaged-body refetch aborted by a persistence failure", category: .sync, error: error)
                return BodyDamageRepairOutcome(
                    resolvedIds: result.goneIds,
                    failedIds: result.failedIds,
                    deferredIds: result.transientlyFailedIds,
                    rateLimitedIds: result.rateLimitedIds
                )
            }
        }

        // A transient failure spends no attempt, as in the abandoned drain: the
        // queue hands out its first entries every run, so three minutes of 5xx
        // would otherwise drop them for good behind a latched scan.
        return BodyDamageRepairOutcome(
            resolvedIds: report.persistedIds + report.excludedIds + report.unprocessableIds + result.goneIds,
            failedIds: report.failedIds + result.failedIds,
            deferredIds: result.transientlyFailedIds,
            rateLimitedIds: result.rateLimitedIds
        )
    }

    // MARK: - History Recovery

    /// Performs recovery sync when history ID has expired
    private func performHistoryRecoverySync(
        accountEmail: String,
        priorStrikes: SyncFailureStrikes,
        progressHandler: @escaping @MainActor @Sendable (Double, String) -> Void
    ) async throws -> Bool {
        log.info("Starting history recovery sync")

        let context = makeSyncContext()
        let modificationTransaction = await ModificationTracker.shared.beginTransaction()
        var committedModificationTransaction = false
        let labelIds = await messagePersister.prefetchLabelIds(in: context)

        progressHandler(0.1, "Recovering missed messages...")

        do {
            // Pre-scan watermark: capture the profile cursor BEFORE
            // enumerating. Messages arriving mid-scan sort after this
            // watermark, so the next incremental sync (starting from it)
            // still covers them. A post-scan profile would stamp a cursor
            // past arrivals the enumeration never saw, skipping them until
            // reconciliation — and never repairing their deletions/labels.
            let profile = try await messageFetcher.getProfile()
            guard profile.emailAddress.caseInsensitiveCompare(accountEmail) == .orderedSame else {
                throw IncrementalSyncAccountError.profileAccountMismatch(
                    profile: profile.emailAddress,
                    stored: accountEmail
                )
            }

            let listing = try await resolveHistoryRecoveryListing(
                accountEmail: accountEmail,
                in: context
            )
            log.info("Recovery query: \(listing.query)")
            // A resumed recovery advances to the watermark its first attempt
            // took before listing (`PagedSyncProgress`): the history from it
            // covers what arrived, and what changed on the pages saved, since.
            let cursorHistoryId = listing.progress?.watermarkHistoryId ?? profile.historyId

            // The recovery window can start after a message the ledger
            // deferred earlier (it is bounded by the newest received row
            // when lastSuccessfulSyncTime is gone), and both the clean
            // advance and recordFailure's reconcile delete every deferred row
            // they do not see failing. Read those IDs up front: the listing
            // reports which of them it resolves, and the rest are re-fetched
            // explicitly below so none is dropped unfetched. Read before the
            // listing; nothing in it touches the ledger.
            let deferredLedgerIds = Set(try await failureTracker.deferredMessageIds(in: context))

            let prior = listing.progress
            let listingStartedAt = prior?.listingStartedAt ?? Date().timeIntervalSince1970
            let recoveryWindowCheckpointStore = self.recoveryWindowCheckpointStore
            let result: BatchProcessingResult
            if let prior, prior.isListingComplete {
                log.info("Recovery listing already complete; resuming at its deferred retry")
                result = prior.completedListingResult
            } else {
                let listedResult = try await MessageListPaginator.fetchAndProcess(
                    query: listing.query,
                    messageFetcher: messageFetcher,
                    trackedIds: deferredLedgerIds,
                    startPageToken: prior?.nextPageToken
                ) { checkpoint in
                    let progress = 0.1 + Self.streamingRecoveryProgressFraction(for: checkpoint) * 0.7
                    // The orchestrator is main-actor, and so is this closure, which is not
                    // `@Sendable`: the handler is called directly, with no hop.
                    progressHandler(
                        progress,
                        "Recovering... \(checkpoint.processedCount)/\(checkpoint.listedCount)"
                    )
                } messageHandler: { [messagePersister, myAliases, sendAsAliases] messages in
                    // Capture dependencies strongly to prevent message loss if orchestrator is deallocated
                    try await messagePersister.saveMessages(
                        messages,
                        labelIds: labelIds,
                        myAliases: myAliases,
                        sendAsAliases: sendAsAliases,
                        modificationTransaction: modificationTransaction,
                        in: context
                    )
                } pageCompletion: { [conversationManager, coreDataStack, rollupMutationSerializer] page in
                    // The page progress commits in the page's own save, so a
                    // resumed recovery starts after exactly the pages saved.
                    try await recoveryWindowCheckpointStore.stageFreeze(
                        windowStart: listing.windowStart,
                        progress: .afterPage(
                            page,
                            prior: prior,
                            watermarkHistoryId: cursorHistoryId,
                            listingStartedAt: listingStartedAt
                        ),
                        accountEmail: accountEmail,
                        in: context
                    )
                    // Roll up each page's modified conversations before its save so messages
                    // and their derived state persist together (mirrors initial sync); an
                    // interrupted recovery keeps every saved page fully presentable.
                    let pageConversationIDs = await ModificationTracker.shared
                        .claimPendingRollupConversations(in: modificationTransaction)
                    try await rollupMutationSerializer.performThrowingSyncMutation(
                        conversationIDs: pageConversationIDs,
                        in: context
                    ) {
                        // A failed rollup applied nothing: track the page's
                        // conversations again so a later page's claim, or the
                        // recovery's final save, rolls them up.
                        if !pageConversationIDs.isEmpty,
                           !(await conversationManager.updateRollupsForModifiedConversations(
                               conversationIDs: pageConversationIDs,
                               in: context
                           )) {
                            await ModificationTracker.shared.trackModifiedConversations(
                                pageConversationIDs,
                                in: modificationTransaction
                            )
                        }
                        let pageObjects = try await SyncContextPageObjectRelease.capture(in: context)
                        try await coreDataStack.saveAsync(context: context)
                        await SyncContextPageObjectRelease.release(pageObjects, in: context)
                    }
                }
                result = prior?.merging(into: listedResult) ?? listedResult
            }

            log.info(
                "Recovery: processed=\(result.totalProcessed), success=\(result.successfulCount), failed=\(result.blockingFailureIds.count)"
            )

            // Skip deferred IDs the listing already failed (they are in this
            // run's failures) or resolved: a transient failure on a redundant
            // fetch would hold the run for a message that is already stored.
            let alreadyFailing = Set(result.blockingFailureIds)
            let unresolvedDeferredIds = deferredLedgerIds
                .filter { !alreadyFailing.contains($0) && !result.resolvedTrackedIds.contains($0) }
                .sorted()
            let deferredRetry = try await BatchProcessor.retryFailedMessages(
                failedIds: unresolvedDeferredIds,
                messageFetcher: messageFetcher
            ) { [messagePersister, myAliases, sendAsAliases] messages in
                try await messagePersister.saveMessages(
                    messages,
                    labelIds: labelIds,
                    myAliases: myAliases,
                    sendAsAliases: sendAsAliases,
                    modificationTransaction: modificationTransaction,
                    in: context
                )
            }
            let fetchFailedIds = result.failedIds + deferredRetry.fetchFailedIds
            let persistenceFailedIds = result.persistence.failedIds + deferredRetry.persistence.failedIds
            let hadFailures = !fetchFailedIds.isEmpty || !persistenceFailedIds.isEmpty

            if hadFailures {
                // Recovery runs because the old cursor expired; there is no
                // meaningful source position to stamp on the deferred rows.
                await failureTracker.recordFailure(
                    fetchFailedIds: fetchFailedIds,
                    persistenceFailedIds: persistenceFailedIds,
                    sourceHistoryId: nil,
                    in: context
                )
            }

            // Advance only to the PRE-SCAN watermark and only when failure
            // policy allows it — this prevents data loss when recovery
            // fetched a partial set of messages.
            //
            // Every failing recovery is a strike, unspaced. Spacing was left to
            // the slice path (sync-engine#2) while a held recovery re-listed
            // its whole window on each rerun; since sync-engine#5 a held rerun
            // within `pagedSyncResumeMaxAge` lists nothing and retries the
            // ledger alone, so spacing these too is possible now and is left
            // as a decision. The strike is still stamped, as the slice path's are.
            let proposedStrikes = hadFailures
                ? SyncFailureStrikePolicy.proposed(
                    after: priorStrikes,
                    now: clock.now(),
                    spacing: .everyFailingRun
                )
                : .cleared
            let advancePlan = await failureTracker.planHistoryAdvance(
                hadFailures: hadFailures,
                consecutiveFailureCount: proposedStrikes.count,
                in: context
            )
            let durableStrikes = SyncFailureStrikePolicy.staged(
                prior: priorStrikes,
                proposed: proposedStrikes,
                hadFailures: hadFailures,
                advanced: advancePlan.shouldAdvance
            )
            try await failureCounterStore.stage(
                consecutiveFailureCount: durableStrikes.count,
                lastStrikeAt: durableStrikes.lastStrikeAt,
                accountEmail: accountEmail,
                in: context
            )
            // Every token derived from the expired cursor is invalid. Its
            // deletion commits with the replacement cursor or held recovery
            // counter so a fresh run cannot resume the obsolete page.
            try await historyCheckpointStore.stageClear(in: context)
            if advancePlan.shouldAdvance {
                // The replacement cursor and deletion of every state derived
                // from the expired cursor commit together.
                try await recoveryWindowCheckpointStore.stageClear(in: context)
                // The rows stored before the window were not visited: whatever happened
                // to them during the gap is in no history the new cursor returns. Owed
                // from the end of time, never the device's clock, which can be behind
                // the rows; a repair a recovery before this one left unfinished starts
                // over, since this gap's changes can be on rows it had already compared.
                try await recoveryRepairStore.stageOwed(
                    upperBound: .distantFuture,
                    accountEmail: accountEmail,
                    in: context
                )
                try await messagePersister.setAccountHistoryId(cursorHistoryId, in: context)
            } else {
                // A held recovery keeps its frozen window. Its listing is kept,
                // ended, only where this run's failing set reached the ledger
                // (`PagedSyncProgress.heldCompletion`): the retry then lists
                // nothing, retries the ledger and advances to the first
                // attempt's watermark. Where the ledger could not be read to
                // stage them (`hasUnstagedFailingSet`), nothing durable names
                // the failures, so the window is frozen alone and the retry
                // lists it again from its first page; this save's checkpoint
                // carries that across a relaunch, as the in-memory latch would not.
                let failuresReachedTheLedger = !(await failureTracker.hasUnstagedFailingSet)
                try await recoveryWindowCheckpointStore.stageFreeze(
                    windowStart: listing.windowStart,
                    progress: failuresReachedTheLedger
                        ? .heldCompletion(watermarkHistoryId: cursorHistoryId, listingStartedAt: listingStartedAt)
                        : nil,
                    accountEmail: accountEmail,
                    in: context
                )
                log.warning("Recovery had fetch failures - keeping previous historyId to retry safely")
            }

            let modifiedConversations = await ModificationTracker.shared.modifiedConversations(in: modificationTransaction)
            let trackedDisplayNameOnlyConversations = await ModificationTracker.shared
                .displayNameOnlyConversations(in: modificationTransaction)
            let displayNameOnlyConversations = trackedDisplayNameOnlyConversations.subtracting(modifiedConversations)
            let affectedConversationIDs = modifiedConversations.union(displayNameOnlyConversations)

            let conversationManager = self.conversationManager
            let coreDataStack = self.coreDataStack
            try await rollupMutationSerializer.performThrowingSyncMutation(
                conversationIDs: affectedConversationIDs,
                in: context
            ) {
                if !modifiedConversations.isEmpty {
                    await conversationManager.updateRollupsForModifiedConversations(
                        conversationIDs: modifiedConversations,
                        in: context
                    )
                }
                if !displayNameOnlyConversations.isEmpty {
                    await conversationManager.updateConversationDisplayNames(
                        conversationIDs: displayNameOnlyConversations,
                        in: context
                    )
                }
                try await coreDataStack.saveAsync(context: context)
            }
            _ = await ModificationTracker.shared.commitTransaction(modificationTransaction)
            committedModificationTransaction = true
            await ModificationTracker.shared.consumeCommittedTransaction(modificationTransaction)

            // The save above committed the staged ledger rows with the cursor;
            // only now may the tracker's success state change.
            // The last-sync time recorded is no later than the listing's
            // start, the first attempt's for a resumed recovery: the cursor
            // is that attempt's watermark.
            await failureTracker.commit(advancePlan, listingStartedAt: listingStartedAt)
            await failureTracker.retireLegacyCounterState()

            if advancePlan.shouldAdvance {
                log.info("History recovery complete, new historyId: \(cursorHistoryId)")
            } else {
                log.info("History recovery complete with warnings; historyId not advanced")
            }
            return !advancePlan.shouldAdvance
        } catch {
            if !committedModificationTransaction {
                await ModificationTracker.shared.rollbackTransaction(modificationTransaction)
            }
            throw error
        }
    }

    /// One planned batch of an owed history-recovery repair, and the bound it was owed at.
    struct RecoveryRepairStep: Sendable {
        let plan: HistoryRecoveryRepair.Plan
        let owed: HistoryRecoveryRepairCheckpoint
    }

    /// Plans the next batch of an owed history-recovery repair, or returns nil when none
    /// is owed or the run may not do expensive work. Writes nothing: the plan is applied,
    /// and its progress staged, in the final save's rollup block
    /// (`applyHistoryRecoveryRepair`). Cancellation and account-scoped failures are
    /// rethrown and end the run.
    private func planHistoryRecoveryRepair(
        accountEmail: String,
        allowsExpensiveWork: Bool,
        in context: NSManagedObjectContext
    ) async throws -> RecoveryRepairStep? {
        guard allowsExpensiveWork,
              let owed = try await recoveryRepairStore.load(accountEmail: accountEmail, in: context) else {
            return nil
        }
        let plan = try await HistoryRecoveryRepair(messageFetcher: messageFetcher)
            .planNextBatch(before: owed.upperBound, in: context)
        return RecoveryRepairStep(plan: plan, owed: owed)
    }

    /// Applies a planned batch and stages its progress, after the application: a row it
    /// left alone because a user's action was queued meanwhile keeps the bound above it.
    /// Only inside the final save's rollup block.
    private func applyHistoryRecoveryRepair(
        _ step: RecoveryRepairStep,
        in context: NSManagedObjectContext
    ) async throws {
        let skippedDates = try await HistoryRecoveryRepair.apply(step.plan, in: context)
        let applied = HistoryRecoveryRepairPolicy.progressAfterApply(
            planned: step.plan.progress,
            owedUpperBound: step.owed.upperBound,
            skippedDates: skippedDates
        )
        let (progress, runsWithoutProgress) = HistoryRecoveryRepairPolicy.progressAfterStall(
            applied,
            owedUpperBound: step.owed.upperBound,
            runsWithoutProgressBefore: step.owed.runsWithoutProgress,
            escapeBound: step.plan.escapeBound
        )
        switch progress {
        case .holds:
            try await recoveryRepairStore.stageOwed(
                upperBound: step.owed.upperBound,
                runsWithoutProgress: runsWithoutProgress,
                accountEmail: step.owed.accountEmail,
                in: context
            )
        case .advances(let upperBound):
            if case .advances(let planned) = applied, planned >= step.owed.upperBound, upperBound < step.owed.upperBound {
                log.warning("History-recovery repair stepped past a row that held it for \(HistoryRecoveryRepairPolicy.maximumRunsWithoutProgress) runs")
            }
            try await recoveryRepairStore.stageOwed(
                upperBound: min(upperBound, step.owed.upperBound),
                runsWithoutProgress: runsWithoutProgress,
                accountEmail: step.owed.accountEmail,
                in: context
            )
        case .finished:
            log.info("History-recovery repair finished")
            try await recoveryRepairStore.stageClear(in: context)
        }
    }

    /// Recovery normally starts just before `lastSuccessfulSyncTime`. Without
    /// it (teardown clears it, including the paths that keep the store and
    /// the expired cursor), the install branch would re-list the whole
    /// mailbox, so that branch is bounded by the newest received row. The
    /// bound is frozen at the first attempt; a retry reuses it.
    private func resolveHistoryRecoveryListing(
        accountEmail: String,
        in context: NSManagedObjectContext
    ) async throws -> PagedSyncListing {
        if let frozen = try await recoveryWindowCheckpointStore.load(
            accountEmail: accountEmail,
            in: context
        ) {
            log.info("Resuming history recovery window frozen at \(Date(timeIntervalSince1970: frozen.windowStart))")
            return PagedSyncListing(resuming: frozen, now: Date().timeIntervalSince1970)
        }

        // Gmail's time where the device's is ahead of it: the stored times are read as no
        // later than this, which can only move the window's start earlier. Never a cap:
        // recovery stays uncapped (`SyncTimeCalculator.Config.historyRecovery`).
        let now = serverTime.conservativeNow().timeIntervalSince1970
        let windowStart: TimeInterval
        if defaults.double(forKey: SyncConfig.lastSuccessfulSyncTimeKey) > 0 {
            windowStart = SyncTimeCalculator.calculateStartTime(
                config: .historyRecovery,
                now: now,
                deviceClockLead: serverTime.deviceClockLead(),
                defaults: defaults
            )
        } else {
            // A failed read throws and holds the run: falling back to the
            // unbounded install branch is the whole-mailbox re-list this bounds.
            let newestReceived = try await Self.newestReceivedInternalDate(in: context, now: now)
            windowStart = SyncTimeCalculator.historyRecoveryInstallBranchStartTime(
                newestReceivedInternalDate: newestReceived,
                now: now,
                defaults: defaults
            )
        }
        // Frozen in either branch: a teardown between attempts can clear
        // lastSuccessfulSyncTime, and the install branch would then anchor on
        // the newest page the interrupted attempt saved.
        try await recoveryWindowCheckpointStore.stageFreeze(
            windowStart: windowStart,
            accountEmail: accountEmail,
            in: context
        )
        return PagedSyncListing(windowStart: windowStart, progress: nil)
    }

    nonisolated private static func newestReceivedInternalDate(
        in context: NSManagedObjectContext,
        now: TimeInterval
    ) async throws -> TimeInterval? {
        try await context.perform {
            let request = NSFetchRequest<NSDictionary>(entityName: "Message")
            // A future-dated row (skewed sender clock, imported mail) would
            // anchor the window at now and skip the whole gap. `now` is the
            // conservative one: internal dates are Gmail's times.
            request.predicate = NSPredicate(
                format: "isFromMe == NO AND internalDate <= %@",
                Date(timeIntervalSince1970: now) as NSDate
            )
            request.sortDescriptors = [NSSortDescriptor(key: "internalDate", ascending: false)]
            request.fetchLimit = 1
            request.resultType = .dictionaryResultType
            request.propertiesToFetch = ["internalDate"]
            let newest = try context.fetch(request).first?["internalDate"] as? Date
            return newest?.timeIntervalSince1970
        }
    }

    nonisolated private static func streamingRecoveryProgressFraction(for checkpoint: PagedSyncCheckpoint) -> Double {
        let denominator = checkpoint.isComplete
            ? max(checkpoint.listedCount, 1)
            : max(checkpoint.listedCount + SyncConfig.maxMessagesPerRequest, 1)
        let progress = Double(checkpoint.processedCount) / Double(denominator)
        return min(checkpoint.isComplete ? 1.0 : 0.98, progress)
    }

    /// Decides whether to skip label reconciliation for this sync.
    ///
    /// Label reconciliation is the largest steady-state API consumer (one
    /// list call plus one metadata GET per recent message, up to ~100), so it
    /// runs on a TTL rather than on every push-triggered sync:
    /// - never reconciled: run
    /// - history reported changes: run only when `ttl` has lapsed
    /// - quiet sync (no history changes): run only on the hourly force
    ///   interval that catches label drift without history churn
    nonisolated static func shouldSkipLabelReconciliation(
        noHistoryChanges: Bool,
        lastReconciliation: TimeInterval,
        now: TimeInterval,
        ttl: TimeInterval = SyncConfig.labelReconciliationTTL,
        forceInterval: TimeInterval = SyncConfig.reconciliationInterval
    ) -> Bool {
        !WallClockCadence.isDue(
            lastRun: lastReconciliation,
            interval: noHistoryChanges ? forceInterval : ttl,
            now: now
        )
    }

    static func finalizePersistence(
        labelReconciliationOutcome: LabelReconciliationOutcome,
        save: () async throws -> Void,
        commit: () async throws -> Void,
        recordReconciliation: () -> Void
    ) async throws {
        try Task.checkCancellation()
        try await save()
        try await commit()
        try Task.checkCancellation()

        if labelReconciliationOutcome == .completed {
            recordReconciliation()
        }
    }

    /// What the run's send-as refresh came to.
    private struct SendAsAliasRefreshResult {
        /// The send-as addresses the run routes with.
        let aliases: [SendAsAlias]
        /// Whether a list fetched from Gmail was staged in the run's context. The refresh
        /// is recorded only once the save that carries it has succeeded, in the run's
        /// commit; a run that ends without that save refreshes again next time.
        let stagedFetchedList: Bool
    }

    /// Refreshes the send-as list from Gmail once its 24-hour interval is due
    /// (`SendAsAliasRefreshPolicy`), and stages it in the run's context. It records
    /// nothing: see `SendAsAliasRefreshResult.stagedFetchedList`.
    private func refreshSendAsAliases(
        accountEmail: String,
        in context: NSManagedObjectContext
    ) async -> SendAsAliasRefreshResult {
        guard aliasRefreshPolicy.shouldRefresh(accountEmail: accountEmail) else {
            // Inside the TTL: skip the network call but still hydrate the
            // in-memory managers, which are otherwise only populated on the
            // network path. The persisted aliases come from the last
            // successful refresh (initial sync populates them via saveAccount).
            let cachedAliases = await SendAsAliasManager.shared.getAliases(from: context)
            if !cachedAliases.isEmpty {
                _ = await AliasManager.shared.setAliases(
                    Set([accountEmail] + cachedAliases.map(\.emailAddress))
                )
            }
            return SendAsAliasRefreshResult(aliases: cachedAliases, stagedFetchedList: false)
        }

        do {
            let aliases = SendAsAlias.validAliases(
                from: try await messageFetcher.listSendAs(),
                accountEmail: accountEmail
            )
            let staged = await messagePersister.updateSendAsAliases(
                accountEmail: accountEmail,
                sendAsAliases: aliases,
                in: context
            )
            await SendAsAliasManager.shared.setAliases(aliases)
            _ = await AliasManager.shared.setAliases(Set([accountEmail] + aliases.map(\.emailAddress)))
            return SendAsAliasRefreshResult(aliases: aliases, stagedFetchedList: staged)
        } catch {
            Log.warning("Failed to refresh send-as aliases; using cached aliases: \(error: error)", category: .sync)
            return SendAsAliasRefreshResult(
                aliases: await SendAsAliasManager.shared.getAliases(from: context),
                stagedFetchedList: false
            )
        }
    }

    /// Records the current time as the last reconciliation time
    private func recordReconciliationTime() {
        defaults.set(Date().timeIntervalSince1970, forKey: SyncConfig.lastReconciliationTimeKey)
    }

    nonisolated static func allowsIntermediateContextSaves(for records: [HistoryRecord]) -> Bool {
        !records.contains { record in
            if let messagesDeleted = record.messagesDeleted, !messagesDeleted.isEmpty {
                return true
            }

            if let messagesAdded = record.messagesAdded,
               messagesAdded.contains(where: { $0.message.labelIds == nil }) {
                return true
            }

            if let labelsAdded = record.labelsAdded,
               labelsAdded.contains(where: { item in
                   item.labelIds.contains(where: MessagePersister.excludedMailboxLabelIDs.contains)
               }) {
                return true
            }

            return false
        }
    }

    nonisolated static func shouldFlushUIVisibleChanges(
        afterLabelProcessingFor records: [HistoryRecord]
    ) -> Bool {
        allowsIntermediateContextSaves(for: records)
    }

}
