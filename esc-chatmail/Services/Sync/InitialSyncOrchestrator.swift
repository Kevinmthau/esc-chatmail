import Foundation
import CoreData

/// Result of initial sync operation
struct InitialSyncResult {
    let messagesProcessed: Int
    let conversationCount: Int
    let duration: TimeInterval
    let hadWarnings: Bool
}

struct InitialSyncCompletionDisposition: Equatable {
    let shouldAdvanceHistoryId: Bool
    let hadWarnings: Bool
}

/// Result of the completion policy: whether the run ends with warnings, and —
/// when the failure tracker was consulted — the staged advancement plan whose
/// success-side effects must be committed only after the final save.
struct InitialSyncCompletionOutcome {
    let hadWarnings: Bool
    let advancePlan: SyncFailureTracker.HistoryAdvancePlan?
}

/// Orchestrates the initial full sync from Gmail
///
/// Responsibilities:
/// - Fetch user profile and aliases
/// - Fetch and save labels
/// - Stream process all messages since install
/// - Update conversation rollups
/// - Handle failure recovery with retries
@MainActor
final class InitialSyncOrchestrator {

    // MARK: - Dependencies

    private let messageFetcher: MessageFetcher
    private let messagePersister: MessagePersister
    private let conversationManager: ConversationManager
    private let dataCleanupService: DataCleanupService
    private let coreDataStack: CoreDataStack
    private let failureTracker: SyncFailureTracker
    /// The "now" the window's start is measured against (`ServerTimeSource`).
    private let serverTime: any ServerTimeSource
    private let failureCounterStore: SyncFailureCounterCheckpointStore
    private let windowCheckpointStore: SyncWindowCheckpointStore
    private let performanceLogger: CoreDataPerformanceLogger
    private let rollupMutationSerializer: ConversationRollupMutationSerializer
    /// Creates the run's sync context. Injectable so tests can drive a full
    /// orchestrator run through a save-scripted context and pin what a failed
    /// final save must NOT commit (cursor, tracker success state, ledger rows).
    private let makeSyncContext: () -> NSManagedObjectContext
    private let log = LogCategory.sync.logger

    private var myAliases: Set<String> = []
    private var sendAsAliases: [SendAsAlias] = []

    // MARK: - Initialization

    init(
        messageFetcher: MessageFetcher,
        messagePersister: MessagePersister,
        conversationManager: ConversationManager,
        dataCleanupService: DataCleanupService,
        coreDataStack: CoreDataStack,
        failureTracker: SyncFailureTracker = .shared,
        failureCounterStore: SyncFailureCounterCheckpointStore = SyncFailureCounterCheckpointStore(),
        windowCheckpointStore: SyncWindowCheckpointStore = .initialSync,
        performanceLogger: CoreDataPerformanceLogger = .shared,
        rollupMutationSerializer: ConversationRollupMutationSerializer = .shared,
        serverTime: any ServerTimeSource = ServerClockEstimate.shared,
        makeSyncContext: (() -> NSManagedObjectContext)? = nil
    ) {
        self.serverTime = serverTime
        self.messageFetcher = messageFetcher
        self.messagePersister = messagePersister
        self.conversationManager = conversationManager
        self.dataCleanupService = dataCleanupService
        self.coreDataStack = coreDataStack
        self.failureTracker = failureTracker
        self.failureCounterStore = failureCounterStore
        self.windowCheckpointStore = windowCheckpointStore
        self.performanceLogger = performanceLogger
        self.rollupMutationSerializer = rollupMutationSerializer
        self.makeSyncContext = makeSyncContext ?? { coreDataStack.newBackgroundContext() }
    }

    // MARK: - Public API

    /// Performs initial full sync
    /// - Parameter progressHandler: Callback for progress updates
    /// - Returns: Result of the sync operation
    func performSync(
        progressHandler: @escaping @MainActor @Sendable (Double, String) -> Void
    ) async throws -> InitialSyncResult {
        let syncStartTime = CFAbsoluteTimeGetCurrent()
        var timing = SyncTimingRecorder(syncType: "initial", runStartedAt: syncStartTime)
        let signpostID = performanceLogger.beginOperation("InitialSync")

        let context = makeSyncContext()
        let modificationTransaction = await ModificationTracker.shared.beginTransaction()
        var committedModificationTransaction = false

        // Run one-time cleanup
        let cleanupTimer = timing.start("initialCleanup")
        await runInitialCleanupIfNeeded(in: context)
        timing.finish(cleanupTimer)

        do {
            // Phase 1: Fetch profile and aliases
            progressHandler(0.05, "Fetching profile...")
            let profileTimer = timing.start("profileAndAliases")
            let (profile, aliases, validSendAsAliases) = try await fetchProfileAndAliases()
            sendAsAliases = validSendAsAliases
            // What Contacts say about the user's own addresses is adopted before
            // any mail is routed, for this account's addresses: the Account row
            // is not saved yet, so they are passed (`adoptContactsBeforeRouting`).
            let accountAddresses = Set([profile.emailAddress] + aliases)
            // The account's addresses are set first, because the pass hashes
            // with what `AliasManager` holds and records `accountAddresses` as
            // the ones the stored conversations carry
            // (`AppliedAccountAddresses`). Set after it, a resumed initial sync
            // over a store whose conversations name a send-as address Gmail
            // added between attempts hashed them with the old list and
            // recorded the new one, so no later pass took them up again
            // (architecture review 2026-11, data-model#6). They are set again
            // after the adoption for the set routing uses, which includes what
            // Contacts were adopted for.
            _ = await AliasManager.shared.setAliases(accountAddresses)
            await dataCleanupService.adoptContactsBeforeRouting(knownAddresses: accountAddresses)
            myAliases = await AliasManager.shared.setAliases(accountAddresses)
            await SendAsAliasManager.shared.setAliases(validSendAsAliases)
            // Load migration state before saveAccount stages a new Account:
            // only a previously committed matching account may import the
            // legacy UserDefaults count.
            let legacyFailureCount = await failureTracker.consecutiveFailureCount
            let durableFailureCounter = try await failureCounterStore.load(
                accountEmail: profile.emailAddress,
                legacyConsecutiveFailureCount: legacyFailureCount,
                in: context
            )
            try await messagePersister.saveAccount(
                profile: profile,
                aliases: aliases,
                sendAsAliases: validSendAsAliases,
                in: context,
                saveHistoryId: false
            )
            timing.finish(profileTimer, detail: "aliases=\(aliases.count)")

            // Phase 2: Fetch and save labels
            progressHandler(0.1, "Fetching labels...")
            let labelsTimer = timing.start("labels")
            let labels = try await messageFetcher.listLabels()
            await messagePersister.saveLabels(labels, in: context)
            let labelIds = await messagePersister.prefetchLabelIds(in: context)
            timing.finish(labelsTimer, detail: "labels=\(labels.count)")

            // Phase 3: Fetch and process messages
            progressHandler(0.2, "Fetching messages...")
            let listing = try await resolveInitialSyncListing(
                accountEmail: profile.emailAddress,
                in: context
            )
            log.info("Initial sync query: \(listing.query)")
            // A resumed listing advances to the watermark its first attempt
            // took (`PagedSyncProgress`); a fresh one to this attempt's.
            let cursorHistoryId = listing.progress?.watermarkHistoryId ?? profile.historyId
            // When the listing behind that cursor began: the first attempt's
            // for a resumed listing. An advance records it as the last-sync
            // time (`SyncFailureTracker.commit(_:listingStartedAt:)`).
            let listingStartedAt = listing.progress?.listingStartedAt ?? Date().timeIntervalSince1970

            // Tracked so the completion retry does not fetch a deferred ID
            // again after this run's listing already resolved it.
            let deferredLedgerIds = Set(try await failureTracker.deferredMessageIds(in: context))

            let messagesTimer = timing.start("fetchAndProcessMessages")
            let result: BatchProcessingResult
            if let prior = listing.progress, prior.isListingComplete {
                // Killed after its last page: only the completion is left.
                log.info("Initial sync listing already complete; resuming at its completion retry")
                result = prior.completedListingResult
            } else {
                let prior = listing.progress
                let watermark = cursorHistoryId
                let windowCheckpointStore = self.windowCheckpointStore
                let accountEmail = profile.emailAddress
                let listedResult = try await fetchAndProcessMessages(
                    query: listing.query,
                    startPageToken: prior?.nextPageToken,
                    trackedIds: deferredLedgerIds,
                    labelIds: labelIds,
                    modificationTransaction: modificationTransaction,
                    context: context,
                    stageProgress: { page in
                        try await windowCheckpointStore.stageFreeze(
                            windowStart: listing.windowStart,
                            progress: .afterPage(
                                page,
                                prior: prior,
                                watermarkHistoryId: watermark,
                                listingStartedAt: listingStartedAt
                            ),
                            accountEmail: accountEmail,
                            in: context
                        )
                    },
                    progressHandler: { progress, status in
                        // Map 0-1 to 0.2-0.85
                        progressHandler(0.2 + progress * 0.65, status)
                    }
                )
                result = prior?.merging(into: listedResult) ?? listedResult
            }
            timing.finish(
                messagesTimer,
                detail: "processed=\(result.totalProcessed) success=\(result.successfulCount) failed=\(result.failedIds.count)"
            )

            log.info("Initial sync: processed=\(result.totalProcessed), success=\(result.successfulCount), failed=\(result.failedIds.count)")

            // Phase 4: Handle failures and determine historyId advancement
            let completionTimer = timing.start("completionPolicy")
            let completion = try await handleSyncCompletion(
                result: result,
                profile: profile,
                cursorHistoryId: cursorHistoryId,
                labelIds: labelIds,
                modificationTransaction: modificationTransaction,
                priorFailureCount: durableFailureCounter.consecutiveFailureCount,
                context: context
            )
            if completion.advancePlan?.shouldAdvance != true {
                // Held: the window stays, in this same final save. Its listing
                // is kept, ended, only where this run's failing set reached the
                // ledger (`PagedSyncProgress.heldCompletion`), so the retry lists
                // nothing, retries the ledger and advances to the first attempt's
                // watermark. Where it could not be staged (`hasUnstagedFailingSet`)
                // the window is frozen alone and listed again, as in the recovery.
                let failuresReachedTheLedger = !(await failureTracker.hasUnstagedFailingSet)
                try await windowCheckpointStore.stageFreeze(
                    windowStart: listing.windowStart,
                    progress: failuresReachedTheLedger
                        ? .heldCompletion(watermarkHistoryId: cursorHistoryId, listingStartedAt: listingStartedAt)
                        : nil,
                    accountEmail: profile.emailAddress,
                    in: context
                )
            }
            let syncCompletedWithWarnings = completion.hadWarnings
            timing.finish(completionTimer, detail: "warnings=\(syncCompletedWithWarnings)")

            // Phase 5: Keep historyId and rollup updates in the same save so later syncs
            // never advance past message changes without the derived conversation state.
            // Per-page rollups claim as they go, so the pending set here holds only what
            // the failed-message retries in Phase 4 touched after the last page save.
            let modifiedConversations = await ModificationTracker.shared.modifiedConversations(in: modificationTransaction)
            let trackedDisplayNameOnlyConversations = await ModificationTracker.shared
                .displayNameOnlyConversations(in: modificationTransaction)
            let displayNameOnlyConversations = trackedDisplayNameOnlyConversations.subtracting(modifiedConversations)
            let affectedConversationIDs = modifiedConversations.union(displayNameOnlyConversations)

            progressHandler(0.85, "Updating conversations...")
            progressHandler(0.95, "Saving changes...")
            let persistenceTimer = timing.start("conversationUpdatesAndSave")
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
            timing.finish(
                persistenceTimer,
                detail: "rollups=\(modifiedConversations.count) names=\(displayNameOnlyConversations.count)"
            )
            log.info("Initial sync save successful")

            _ = await ModificationTracker.shared.commitTransaction(modificationTransaction)
            committedModificationTransaction = true
            await ModificationTracker.shared.consumeCommittedTransaction(modificationTransaction)

            // The save above committed the staged ledger state; only now may the
            // tracker's success state change. A held warnings plan is a no-op;
            // an escape-hatch plan rearms the abandoned-message drain only after
            // its ledger transition, counter reset, and cursor are durable.
            if let advancePlan = completion.advancePlan {
                await failureTracker.commit(advancePlan, listingStartedAt: listingStartedAt)
            }
            await failureTracker.retireLegacyCounterState()

            let conversationCount = await countConversations(in: context)

            // No attachment is downloaded here: they download when a chat
            // shows them (CLAUDE.md, "A received attachment downloads only when").

            let totalDuration = CFAbsoluteTimeGetCurrent() - syncStartTime
            performanceLogger.endOperation("InitialSync", signpostID: signpostID)
            performanceLogger.logSyncSummary(
                messagesProcessed: result.successfulCount,
                conversationsUpdated: conversationCount,
                totalDuration: totalDuration
            )
            timing.finishRun(outcome: .initialSuccess(
                messages: result.successfulCount,
                conversations: conversationCount,
                warnings: syncCompletedWithWarnings
            ))

            return InitialSyncResult(
                messagesProcessed: result.successfulCount,
                conversationCount: conversationCount,
                duration: totalDuration,
                hadWarnings: syncCompletedWithWarnings
            )

        } catch {
            if !committedModificationTransaction {
                await ModificationTracker.shared.rollbackTransaction(modificationTransaction)
            }
            performanceLogger.endOperation("InitialSync", signpostID: signpostID)
            timing.finishRun(outcome: .failed(error))
            log.error("Initial sync failed", error: error)
            throw error
        }
    }

    // MARK: - Private Methods

    private func runInitialCleanupIfNeeded(in context: NSManagedObjectContext) async {
        let hasDoneCleanup = UserDefaults.standard.bool(forKey: "hasDoneDuplicateCleanupV1")
        if !hasDoneCleanup {
            await dataCleanupService.runFullCleanup(in: context)
            UserDefaults.standard.set(true, forKey: "hasDoneDuplicateCleanupV1")
        }
    }

    private func fetchProfileAndAliases() async throws -> (GmailProfile, [String], [SendAsAlias]) {
        // Independent requests — run them concurrently. The fetcher is bound
        // to a local first so the async lets capture a constant rather than
        // self (strict-concurrency robustness).
        let fetcher = messageFetcher
        async let profileRequest = fetcher.getProfile()
        async let sendAsRequest = fetcher.listSendAs()
        let (profile, sendAsList) = try await (profileRequest, sendAsRequest)
        let sendAsAliases = SendAsAlias.validAliases(
            from: sendAsList,
            accountEmail: profile.emailAddress
        )
        let aliases = sendAsAliases.map(\.emailAddress)
        return (profile, aliases, sendAsAliases)
    }

    /// Reuses the window frozen by an earlier attempt of this initial sync,
    /// with its page progress where it can still be resumed, or computes the
    /// capped window and stages its freeze, which commits with the first
    /// page's save.
    private func resolveInitialSyncListing(
        accountEmail: String,
        in context: NSManagedObjectContext
    ) async throws -> PagedSyncListing {
        if let frozen = try await windowCheckpointStore.load(accountEmail: accountEmail, in: context) {
            log.info("Resuming initial sync window frozen at \(Date(timeIntervalSince1970: frozen.windowStart))")
            return PagedSyncListing(resuming: frozen, now: Date().timeIntervalSince1970)
        }

        let installTimestamp = UserDefaults.standard.double(forKey: SyncConfig.mailboxStartTimestampKey)
        if installTimestamp > 0 {
            log.info("Fetching messages after install time: \(Date(timeIntervalSince1970: installTimestamp)), capped to the initial-sync window")
        } else {
            log.warning("No install timestamp found, using fallback window")
        }

        // Measured against the earlier of the device's time and Gmail's: a mailbox start
        // written while the device clock was ahead is read as no later than that, which
        // only ever moves the window earlier. HONEST SCOPE: only while that now is still
        // before the start. The start is written with the device's clock
        // (`AuthSession.restartMailboxStartTime`), so a first initial sync that runs
        // longer than the clock's lead after the sign-in still starts the lead late.
        let windowStart = SyncTimeCalculator.calculateStartTime(
            config: .initialSync,
            now: serverTime.conservativeNow().timeIntervalSince1970
        )
        try await windowCheckpointStore.stageFreeze(
            windowStart: windowStart,
            accountEmail: accountEmail,
            in: context
        )
        return PagedSyncListing(windowStart: windowStart, progress: nil)
    }

    /// Stages the cursor and the deletion of the frozen window together: the
    /// next initial sync (a later sign-in or store reset) computes its own.
    private func stageHistoryAdvance(
        to historyId: String,
        in context: NSManagedObjectContext
    ) async throws {
        try await windowCheckpointStore.stageClear(in: context)
        try await messagePersister.setAccountHistoryId(historyId, in: context)
    }

    private func fetchAndProcessMessages(
        query: String,
        startPageToken: String?,
        trackedIds: Set<String>,
        labelIds: Set<String>,
        modificationTransaction: ModificationTracker.Transaction,
        context: NSManagedObjectContext,
        stageProgress: @escaping (MessageListPageProgress) async throws -> Void,
        progressHandler: @escaping @MainActor @Sendable (Double, String) -> Void
    ) async throws -> BatchProcessingResult {
        return try await MessageListPaginator.fetchAndProcess(
            query: query,
            messageFetcher: messageFetcher,
            trackedIds: trackedIds,
            startPageToken: startPageToken
        ) { checkpoint in
            let progress = Self.streamingProgressFraction(for: checkpoint)
            // The orchestrator is main-actor, and so is this closure, which is not `@Sendable`:
            // the handler is called directly, with no hop.
            progressHandler(
                progress,
                "Processing messages... \(checkpoint.processedCount)/\(checkpoint.listedCount)"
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
            // The page progress commits in the page's own save, so a resumed
            // run starts after exactly the pages that were saved.
            try await stageProgress(page)
            // Roll up each page's modified conversations before its save so messages
            // and their derived state (snippet, displayName, counts) persist together;
            // an interrupted run then keeps every saved page fully presentable.
            let pageConversationIDs = await ModificationTracker.shared
                .claimPendingRollupConversations(in: modificationTransaction)
            try await rollupMutationSerializer.performThrowingSyncMutation(
                conversationIDs: pageConversationIDs,
                in: context
            ) {
                // A failed rollup applied nothing: track the page's
                // conversations again so a later page's claim, or the final
                // save, rolls them up instead of leaving them as the page left
                // them.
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
    }

    nonisolated private static func streamingProgressFraction(for checkpoint: PagedSyncCheckpoint) -> Double {
        let denominator = checkpoint.isComplete
            ? max(checkpoint.listedCount, 1)
            : max(checkpoint.listedCount + SyncConfig.maxMessagesPerRequest, 1)
        let progress = Double(checkpoint.processedCount) / Double(denominator)
        return min(checkpoint.isComplete ? 1.0 : 0.98, progress)
    }

    /// - Parameter cursorHistoryId: The cursor an advance stages: the
    ///   watermark of the listing's first attempt. Nil is this attempt's
    ///   profile watermark.
    func handleSyncCompletion(
        result: BatchProcessingResult,
        profile: GmailProfile,
        cursorHistoryId: String? = nil,
        labelIds: Set<String>,
        modificationTransaction: ModificationTracker.Transaction,
        priorFailureCount: Int = 0,
        context: NSManagedObjectContext
    ) async throws -> InitialSyncCompletionOutcome {
        let cursorHistoryId = cursorHistoryId ?? profile.historyId
        // The capped window need not list a message the ledger deferred
        // earlier (a kept store, or a run held before the window was frozen),
        // and both the clean advance and recordFailure's reconcile delete
        // every deferred row they do not see failing. Retry those IDs
        // explicitly so none is dropped unfetched, except the ones this run's
        // listing already resolved: a transient failure on a redundant fetch
        // would hold the run for a message that is already stored.
        let deferredLedgerIds = try await failureTracker.deferredMessageIds(in: context)
            .filter { !result.resolvedTrackedIds.contains($0) }
        var retryIdSet = Set<String>()
        let retryIds = (result.blockingFailureIds + deferredLedgerIds).filter {
            retryIdSet.insert($0).inserted
        }
        if !retryIds.isEmpty {
            log.warning("Initial sync retrying \(result.blockingFailureIds.count) failed and \(deferredLedgerIds.count) deferred messages")

            // Retry failed messages (fetch failures and persistence failures
            // alike). Quota exhaustion propagates: the initial sync aborts
            // without advancing historyId or recording the remaining IDs as
            // failures, and resumes on a later run.
            let retryOutcome = try await BatchProcessor.retryFailedMessages(
                failedIds: retryIds,
                messageFetcher: messageFetcher
            ) { [messagePersister, myAliases, sendAsAliases] messages in
                // Capture dependencies strongly to prevent message loss if orchestrator is deallocated
                try await messagePersister.saveMessages(
                    messages,
                    labelIds: labelIds,
                    myAliases: myAliases,
                    sendAsAliases: sendAsAliases,
                    modificationTransaction: modificationTransaction,
                    in: context
                )
            }
            let stillFailedIds = retryOutcome.blockingFailureIds

            let disposition = Self.completionDisposition(
                hadInitialFailures: true,
                permanentlyFailedCount: stillFailedIds.count
            )

            if disposition.hadWarnings {
                log.warning("\(stillFailedIds.count) messages remain failed after initial-sync retry")
                // Stages deferred ledger rows into the sync context; they commit
                // with the run's final save. There is no cursor yet, so no
                // sourceHistoryId to stamp.
                await failureTracker.recordFailure(
                    fetchFailedIds: retryOutcome.fetchFailedIds,
                    persistenceFailedIds: retryOutcome.persistence.failedIds,
                    sourceHistoryId: nil,
                    in: context
                )
                let proposedFailureCount = Self.incrementedFailureCount(
                    after: priorFailureCount
                )
                let advancePlan = await failureTracker.planHistoryAdvance(
                    hadFailures: true,
                    consecutiveFailureCount: proposedFailureCount,
                    in: context
                )
                try await failureCounterStore.stage(
                    consecutiveFailureCount: advancePlan.shouldAdvance
                        ? 0
                        : proposedFailureCount,
                    accountEmail: profile.emailAddress,
                    in: context
                )
                if advancePlan.shouldAdvance {
                    log.warning("Initial-sync failure threshold reached - advancing historyId with failed messages staged for abandonment")
                    try await stageHistoryAdvance(to: cursorHistoryId, in: context)
                } else {
                    log.warning("Keeping historyId unset so initial sync can retry failed messages")
                }
                return InitialSyncCompletionOutcome(
                    hadWarnings: true,
                    advancePlan: advancePlan
                )
            }

            let advancePlan = await failureTracker.planHistoryAdvance(
                hadFailures: false,
                consecutiveFailureCount: 0,
                in: context
            )
            if advancePlan.shouldAdvance {
                try await failureCounterStore.stage(
                    consecutiveFailureCount: 0,
                    accountEmail: profile.emailAddress,
                    in: context
                )
                log.info("All failed messages recovered on retry - advancing historyId")
                try await stageHistoryAdvance(to: cursorHistoryId, in: context)
            } else {
                log.error("Recovered messages but failure-ledger cleanup could not be planned - keeping historyId unset")
            }
            return InitialSyncCompletionOutcome(
                hadWarnings: !advancePlan.shouldAdvance,
                advancePlan: advancePlan
            )
        }

        let advancePlan = await failureTracker.planHistoryAdvance(
            hadFailures: false,
            consecutiveFailureCount: 0,
            in: context
        )
        if advancePlan.shouldAdvance {
            try await failureCounterStore.stage(
                consecutiveFailureCount: 0,
                accountEmail: profile.emailAddress,
                in: context
            )
            log.info("All messages fetched successfully - advancing historyId to \(cursorHistoryId)")
            try await stageHistoryAdvance(to: cursorHistoryId, in: context)
        } else {
            log.error("Initial sync succeeded but failure-ledger cleanup could not be planned - keeping historyId unset")
        }
        return InitialSyncCompletionOutcome(
            hadWarnings: !advancePlan.shouldAdvance,
            advancePlan: advancePlan
        )
    }

    nonisolated static func completionDisposition(
        hadInitialFailures: Bool,
        permanentlyFailedCount: Int
    ) -> InitialSyncCompletionDisposition {
        guard hadInitialFailures else {
            return InitialSyncCompletionDisposition(
                shouldAdvanceHistoryId: true,
                hadWarnings: false
            )
        }

        return InitialSyncCompletionDisposition(
            shouldAdvanceHistoryId: permanentlyFailedCount == 0,
            hadWarnings: permanentlyFailedCount > 0
        )
    }

    nonisolated private static func incrementedFailureCount(after count: Int) -> Int {
        let threshold = Swift.max(SyncConfig.maxConsecutiveSyncFailures, 1)
        return Swift.min(Swift.max(count, 0), threshold - 1) + 1
    }

    private func countConversations(in context: NSManagedObjectContext) async -> Int {
        await context.perform {
            let request = Conversation.fetchRequest()
            return (try? context.count(for: request)) ?? 0
        }
    }
}
