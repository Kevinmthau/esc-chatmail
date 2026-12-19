import Foundation
import CoreData
import Combine

/// Owns the once-per-launch conversation-store maintenance passes that used
/// to live in `ConversationListViewModel`: the V6 display-name refresh, the
/// per-launch list-title repair, and the missing-preview repair (including
/// the stranded message-less shell sweep). Extracted so the passes stop dragging the sync engine and the
/// conversation manager into the list view model, and so tests can drive
/// them with an injectable sync-idle wait and notification center instead
/// of the shared `SyncEngine`.
///
/// The `.syncCompleted` re-arm subscribes in `init` — not in a `start()`
/// hook — because a sync run that finishes before the list first appears
/// must still re-arm the repair.
///
/// Each instance runs one set of the passes (`Passes`), so each pass has one runner: the list's
/// coordinator runs the per-launch passes, and the app's, `MailboxLaunchPassService`, the
/// mailbox-wide ones (architecture review 2026-11, startup-lifecycle#5). Two runners of a pass
/// would hold two in-memory cursors over the same flag keys.
@MainActor
final class ConversationLaunchRepairCoordinator {
    /// Which of the passes a coordinator runs.
    struct Passes: OptionSet, Sendable {
        let rawValue: Int

        /// The list titles, and the missing previews with their stranded-shell sweep: what the
        /// list shows wrong until they run. The list's coordinator runs them, on its appearance.
        static let perLaunch = Passes(rawValue: 1 << 0)
        /// The V6 name refresh, the two persisted chat-preview passes, the verdict backfill and
        /// the damaged-body scan: flag-keyed walks of the whole mailbox, which a version bump
        /// starts again. The app runs them (`MailboxLaunchPassService`), once the session can
        /// reach the mailbox.
        static let mailboxWide = Passes(rawValue: 1 << 1)

        static let all: Passes = [.perLaunch, .mailboxWide]
    }

    /// Deliberately still V6: healing list titles stored under an older
    /// `ParsedListId` heuristic is owned by the per-launch
    /// `repairListConversationTitles` pass, so heuristic improvements must
    /// NOT ship with a bump here — a bump re-derives every conversation's
    /// name on every device for a list-only fix.
    /// Declared in the one-shot table (`OneShotMigration.conversationNameRefresh`).
    nonisolated static let conversationNameRefreshMigrationKey = "hasRefreshedConversationNamesV6"
    /// Completion marker only — the preview repair re-runs every launch and no
    /// longer skips when this flag is already set. Named in the one-shot table as a
    /// per-launch repair's marker (`OneShotMigration.perLaunchRepairMarkerKeys`), not a latch.
    nonisolated static let conversationPreviewRepairMigrationKey = "hasRepairedMissingConversationPreviewsV2"
    private static let repairMissingConversationPreviewsTaskKey = "repairMissingConversationPreviews"
    private static let listConversationTitleRepairTaskKey = "repairListConversationTitles"
    private static let conversationNameRefreshTaskKey = "refreshNames"
    /// Conversations per lease of the one-shot name refresh. Each chunk walks
    /// its conversations' messages and participants (one over
    /// `ConversationRollupBoundedReader.messageCountThreshold` stored messages
    /// reads its senders with a grouped query instead), and sign-out waits for
    /// the lease without being able to cancel it. The fetch batch size the
    /// whole-mailbox refresh used. Unmeasured: tune with a trace if needed.
    static let conversationNameRefreshChunkSize = 50

    private let storage: StorageDependencies
    private let conversationManager: ConversationManager
    private let syncWaiter: any ForegroundSyncPerforming
    private let notificationCenter: NotificationCenter
    private let conversationMutationSerializer: ConversationRollupMutationSerializer
    private let accountWorkCoordinator: SyncRunCoordinator
    private let htmlContentHandler: HTMLContentHandler
    private let repairTaskPriority: TaskPriority?
    /// The passes this coordinator runs; every entry point of another pass returns at once.
    let passes: Passes
    /// Asked before each lease of every pass (`LaunchPassPowerPolicy`).
    private let deviceIsConstrained: @MainActor (LaunchPassPowerPolicy.PassKind) -> Bool
    /// Where the damage scan queues what it finds (`BodyDamageRepairQueue`).
    private let bodyDamageRepairQueue: BodyDamageRepairQueue
    private var isChatPreviewRepairRunning = false
    private var isRichContentVerdictBackfillRunning = false
    private var isBodyDamageScanRunning = false
    private let taskManager = ViewModelTaskManager()
    private var cancellables = Set<AnyCancellable>()

    private var isConversationPreviewRepairRunning = false
    private var hasCompletedConversationPreviewRepair = false
    private var hasObservedSyncCompletionThisLaunch = false

    private var isListConversationTitleRepairRunning = false
    private var hasCompletedListConversationTitleRepair = false

    private var isConversationNameRefreshRunning = false

    /// - Parameters:
    ///   - storage: Supplies the view context (store-existence checks),
    ///     background contexts, saves, and the migration flag store.
    ///   - conversationManager: Performs the display-name refresh, the
    ///     message-less shell sweep, and the preview repair batches.
    ///   - syncWaiter: Awaited before each batch of every pass, the
    ///     stranded-shell sweep's included, and never while a lease is held, so
    ///     a batch does not start while a sync run is mid-save. Production
    ///     passes the `SyncEngine`; tests inject a controllable waiter.
    ///   - notificationCenter: Source of `.syncCompleted` for the repair
    ///     re-arm. Production passes `.default`.
    ///   - repairTaskPriority: Priority of the passes that take an account-work
    ///     lease per batch: the list titles, the missing previews and their
    ///     shell sweep, the persisted chat previews and the verdict backfill.
    ///     Production passes `.utility`, never `.background`: a sign-out waits
    ///     for every held lease, and `beginQuiescence` parks on a continuation
    ///     that raises no priority, so a batch left unscheduled at background
    ///     priority would hold the sign-out. Until 2026-11-29 only the verdict
    ///     backfill ran at `.utility`. The one-shot name refresh takes no
    ///     priority and inherits its caller's, as it always has.
    ///     Tests pass `nil` to inherit the test's priority: on a loaded CI VM
    ///     `.background` jobs sat unscheduled for over a minute, and neither
    ///     polling nor joining the worker task reliably lifts jobs it has
    ///     already queued, so suites that assert on repair results timed out.
    ///   - deviceIsConstrained: Whether a leased pass of a kind stops for now
    ///     (`LaunchPassPowerPolicy`). Production reads `ProcessInfo`; tests pass
    ///     a value of their own, so a hot or low-power test machine changes nothing.
    ///   - bodyDamageRepairQueue: Where the damage scan queues its finds, in
    ///     the defaults the incremental sync drains them from. A test passes
    ///     one over a suite of its own.
    ///   - passes: The passes this coordinator runs (`Passes`). The app gives the list
    ///     `.perLaunch` and `MailboxLaunchPassService` `.mailboxWide`; tests of the passes
    ///     themselves take `.all`.
    init(
        storage: StorageDependencies,
        conversationManager: ConversationManager,
        syncWaiter: any ForegroundSyncPerforming,
        notificationCenter: NotificationCenter = .default,
        conversationMutationSerializer: ConversationRollupMutationSerializer = .shared,
        accountWorkCoordinator: SyncRunCoordinator = .shared,
        htmlContentHandler: HTMLContentHandler = .shared,
        repairTaskPriority: TaskPriority? = .utility,
        deviceIsConstrained: @escaping @MainActor (LaunchPassPowerPolicy.PassKind) -> Bool = {
            LaunchPassPowerPolicy.currentDeviceShouldStop($0)
        },
        bodyDamageRepairQueue: BodyDamageRepairQueue = BodyDamageRepairQueue(),
        passes: Passes = .all
    ) {
        self.passes = passes
        self.storage = storage
        self.bodyDamageRepairQueue = bodyDamageRepairQueue
        self.conversationManager = conversationManager
        self.syncWaiter = syncWaiter
        self.notificationCenter = notificationCenter
        self.repairTaskPriority = repairTaskPriority
        self.deviceIsConstrained = deviceIsConstrained
        self.conversationMutationSerializer = conversationMutationSerializer
        self.accountWorkCoordinator = accountWorkCoordinator
        self.htmlContentHandler = htmlContentHandler
        bindSyncCompletionRepairRearm()
    }

    /// Runs this coordinator's launch passes (`passes`): the list's from its
    /// `onAppear`, the app's (`MailboxLaunchPassService`) as the session starts.
    /// Each pass owns its own per-launch guard, so repeat calls are cheap no-ops.
    func runLaunchRepairsIfNeeded() {
        refreshConversationNames()
        repairListConversationTitles()
        repairMissingConversationPreviews()
        repairPersistedChatPreviews()
        backfillRichContentVerdicts()
        scanForDamagedBodies()
    }

    /// Cancels any in-flight pass. An incomplete repair clears its running
    /// guard on exit, so a later `runLaunchRepairsIfNeeded()` can re-run it.
    /// The mailbox-wide passes it cancels stay visible to
    /// `runningMailboxWidePassTasks()` until they have ended.
    func cancel() {
        for key in Self.mailboxWidePassTaskKeys {
            if let task = taskManager.task(for: key) {
                cancelledMailboxWidePassTasks[key] = task
            }
        }
        taskManager.cancelAll()
    }

    /// Whether a sync's completion starts the passes again. True but in a process the iOS
    /// background task launched, once its run has ended (`MailboxLaunchPassService`): a sync
    /// later in that process (an app refresh, on battery) must not start the passes the task
    /// runs only on power.
    var rearmsOnSyncCompletion = true

    /// The task manager's keys of the mailbox-wide passes.
    private static let mailboxWidePassTaskKeys = [
        conversationNameRefreshTaskKey,
        chatPreviewRepairTaskKey,
        richContentVerdictBackfillTaskKey,
        bodyDamageScanTaskKey
    ]

    /// The mailbox-wide passes `cancel()` let go of, by task key, read while their running
    /// guard is still set: a cancelled pass parked on the sync-idle wait holds its guard until
    /// it resumes, and until then nothing can start it again.
    private var cancelledMailboxWidePassTasks: [String: Task<Void, Never>] = [:]

    /// Whether the mailbox-wide pass under `key` is running, by its guard.
    private func isMailboxWidePassRunning(_ key: String) -> Bool {
        switch key {
        case Self.conversationNameRefreshTaskKey: return isConversationNameRefreshRunning
        case Self.chatPreviewRepairTaskKey: return isChatPreviewRepairRunning
        case Self.richContentVerdictBackfillTaskKey: return isRichContentVerdictBackfillRunning
        case Self.bodyDamageScanTaskKey: return isBodyDamageScanRunning
        default: return false
        }
    }

    /// Whether a mailbox-wide pass still has mailbox to walk: the V6 name refresh over a store
    /// that has conversations, while the user's address is known (a background task's process,
    /// with no session, leaves it to the foreground), a chat-preview pass whose main scan has not completed, the
    /// verdict backfill or the damaged-body scan, each with its flag unlatched. A chat-preview pass whose scan has
    /// completed and only waits for conversations a retained failed send defers is not one:
    /// those wait for the user, not for time, and its sync-completion re-runs check them. What
    /// `MailboxLaunchPassService` asks before it keeps the iOS background task submitted
    /// (`LaunchRepairBackgroundTask`). False for a coordinator that runs no mailbox-wide pass.
    func hasUnfinishedMailboxWidePasses() -> Bool {
        guard passes.contains(.mailboxWide) else { return false }
        if !storage.migrationFlags.isComplete(.richContentVerdictBackfill) ||
            !storage.migrationFlags.isComplete(.bodyDamageScan) {
            return true
        }
        for pass in chatPreviewPasses() where !storage.migrationFlags.isComplete(pass.migration) {
            let checkpoint = ChatPreviewRepair.Checkpoint.decode(
                storage.migrationFlags.progress(of: pass.migration)
            )
            if !checkpoint.isMainScanComplete { return true }
        }
        return !storage.migrationFlags.isComplete(.conversationNameRefresh) &&
            conversationManager.knowsCurrentUserEmail &&
            storeHasConversations()
    }

    /// Returns once every mailbox-wide pass this coordinator is running has ended, or at once
    /// when the caller is cancelled, whatever the passes are doing: a pass can be parked on the
    /// sync-idle wait (`waitForCurrentSyncToComplete`, which is `waitUntilIdle` and ignores
    /// cancellation), and a background task's expiry must not wait for it. Cancels nothing.
    func waitForMailboxWidePassesToEnd() async {
        for task in runningMailboxWidePassTasks() {
            guard !Task.isCancelled else { return }
            await awaitValueUnlessCancelled(of: task, cancellationValue: ())
        }
    }

    /// The tasks of the mailbox-wide passes running now, those `cancel()` cancelled and that
    /// have not ended yet included.
    func runningMailboxWidePassTasks() -> [Task<Void, Never>] {
        Self.mailboxWidePassTaskKeys.compactMap { key in
            if let task = taskManager.task(for: key) { return task }
            return isMailboxWidePassRunning(key) ? cancelledMailboxWidePassTasks[key] : nil
        }
    }

    /// Re-arms the launch preview repair when a sync run finishes before the
    /// repair has completed: the launch pass can legitimately drain an empty
    /// store before the first sync registers (fresh install), so the first
    /// completed sync gets a fresh sweep. Once the repair completes it stays
    /// done for the launch — incremental syncs post this notification on every
    /// run, and re-sweeping each time would repeat the archive/repair fetches
    /// forever; per-page rollups already keep synced pages presentable.
    ///
    /// The V6 name refresh is re-armed here too while its flag is unlatched: it
    /// skips an empty store (a fresh sign-in's, before its first sync saves) and
    /// a start that finds an earlier run still unwinding, and since 2026-11-30
    /// the session's start is its only other trigger, where the list's
    /// appearance used to be one as well. Its running guard keeps it single, and
    /// a latched flag makes this a flag read.
    private func bindSyncCompletionRepairRearm() {
        notificationCenter.publisher(for: .syncCompleted)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.hasObservedSyncCompletionThisLaunch = true
                guard self.rearmsOnSyncCompletion else { return }
                self.refreshConversationNames()
                self.repairMissingConversationPreviews()
                self.repairPersistedChatPreviews()
                self.backfillRichContentVerdicts()
            }
            .store(in: &cancellables)
    }

    nonisolated static let chatPreviewRepairMigrationKey = "chatPreviewRepair." + CacheVersioning.chatPreviewDerivationVersion
    nonisolated static let chatPreviewRepairCheckpointKey = chatPreviewRepairMigrationKey + ".checkpoint"
    /// Not tied to the derivation version: the backfill stores what the bubble
    /// already showed, so a derivation change re-runs the re-derivation pass
    /// (which owns received HTML rows) rather than this one.
    nonisolated static let blankChatPreviewBackfillMigrationKey = "chatPreviewBlankBackfill.v1"
    nonisolated static let blankChatPreviewBackfillCheckpointKey = blankChatPreviewBackfillMigrationKey + ".checkpoint"
    /// Every pass's checkpoint: the progress keys of the one-shot table's chat-preview
    /// passes (`OneShotMigration.chatPreviewPasses`). Conversation maintenance reads their
    /// deferred lists (`ChatPreviewRepair.DeferredRetryAnchors`) through those passes
    /// (`DataCleanupService.chatPreviewRetryAnchors`), not through this list, so it does
    /// not move rows a deferred retry still has to find; the list names the keys for the
    /// tests that pin which keys are checkpoints. `nonisolated`, as the keys it names are.
    nonisolated static let chatPreviewRepairCheckpointKeys = OneShotMigration.chatPreviewPasses.compactMap(\.progressKey)
    private static let chatPreviewRepairTaskKey = "repairPersistedChatPreviews"
    /// Rows per lease. Each re-derivation row reads an HTML file and runs the
    /// preview derivation under the lease, which a sign-out waits for without
    /// being able to cancel it. The cleanup-sensitive gate is held only for the
    /// apply step (a fetch of the batch's rows by ID, their writes and the
    /// save), not for the derivation: until 2026-11-29 the gate was held for
    /// all of it, and an optimistic send queued behind it waited for the whole
    /// batch, at the background priority this pass then ran at (architecture
    /// review 2026-11, content-pipeline-cpu#3). Unmeasured: tune with a trace if needed. A
    /// cancelled run does not finish its batch: `ChatPreviewRepair` stops at
    /// the next row.
    static let chatPreviewRepairBatchSize = 25

    /// One entry per persisted-preview pass, run in order under a single
    /// account-work request. Each pass owns its own completion flag and cursor,
    /// which its declaration in the one-shot table names (`migration`).
    private struct ChatPreviewPass {
        var repair: ChatPreviewRepair
        let migration: OneShotMigration
    }

    private enum ChatPreviewPassOutcome {
        /// The pass drained with nothing deferred and latched its flag.
        case completed
        /// The pass stopped early (deferred rows, a failed save). Later passes
        /// still run; this one retries on the next launch or sync completion.
        case incomplete
        /// Cancellation or an account transition. No later pass may run.
        case stopped
    }

    private func chatPreviewPasses() -> [ChatPreviewPass] {
        [
            ChatPreviewPass(
                repair: chatPreviewRepair(for: .receivedHTMLRederivation),
                migration: .chatPreviewRederivation
            ),
            ChatPreviewPass(
                repair: chatPreviewRepair(for: .blankPreviewBackfill),
                migration: .blankChatPreviewBackfill
            )
        ]
    }

    private func chatPreviewRepair(for pass: ChatPreviewRepair.Pass) -> ChatPreviewRepair {
#if DEBUG
        return ChatPreviewRepair(
            htmlContentHandler: htmlContentHandler,
            pass: pass,
            didDeriveRow: chatPreviewRepairDidDeriveRow,
            didApplyRow: chatPreviewRepairDidApplyRow
        )
#else
        return ChatPreviewRepair(htmlContentHandler: htmlContentHandler, pass: pass)
#endif
    }

    /// The poison-row guard for a pass, built when the pass starts a run: that
    /// is when a row an earlier launch died on is counted
    /// (`LaunchPassRowQuarantine`). Its keys are its own, never one of
    /// `chatPreviewRepairCheckpointKeys`, which conversation maintenance reads.
    private func rowQuarantine(forPassKey passKey: String) -> LaunchPassRowQuarantine {
        LaunchPassRowQuarantine.recoveringFromEarlierLaunches(
            passKey: passKey,
            store: storage.migrationFlags
        )
    }

#if DEBUG
    /// Test seam: handed to each pass's `ChatPreviewRepair.didDeriveRow` when
    /// a run starts, so a test can land `cancel()` between two rows of a
    /// batch this coordinator is running.
    var chatPreviewRepairDidDeriveRow: (@Sendable (_ messageID: String) -> Void)?
    /// Test seam: handed to each pass's `ChatPreviewRepair.didApplyRow`.
    var chatPreviewRepairDidApplyRow: (@Sendable (_ messageID: String) -> Void)?

    func waitForChatPreviewRepairCompletion() async {
        await taskManager.waitForCompletion(of: Self.chatPreviewRepairTaskKey)
    }

    func waitForListConversationTitleRepairCompletion() async {
        await taskManager.waitForCompletion(of: Self.listConversationTitleRepairTaskKey)
    }

    func waitForMissingConversationPreviewRepairCompletion() async {
        await taskManager.waitForCompletion(of: Self.repairMissingConversationPreviewsTaskKey)
    }

    func waitForConversationNameRefreshCompletion() async {
        await taskManager.waitForCompletion(of: Self.conversationNameRefreshTaskKey)
    }
#endif

    /// Checkpoint after each saved batch so cancellation or process exit can
    /// resume without re-reading every earlier HTML file. No model migration.
    /// A pass that stops early does not block the next one: a retained failed
    /// send defers its conversation indefinitely, and the backfill must not
    /// wait on it. While such a send is retained, the pass's main scan is
    /// already complete and each sync-completion re-run only re-checks the
    /// deferred conversations (`ChatPreviewRepair.Checkpoint`), so it no
    /// longer re-derives the mailbox under the gate optimistic sends wait on.
    func repairPersistedChatPreviews() {
        guard passes.contains(.mailboxWide) else { return }
        let pendingPasses = chatPreviewPasses().filter {
            !storage.migrationFlags.isComplete($0.migration)
        }
        guard !isChatPreviewRepairRunning, !pendingPasses.isEmpty else { return }
        isChatPreviewRepairRunning = true
        taskManager.run(Self.chatPreviewRepairTaskKey, priority: repairTaskPriority) { [weak self] in
            guard let self else { return }
            defer { isChatPreviewRepairRunning = false }
            guard let request = await accountWorkCoordinator.makeAccountWorkRequest() else { return }
            for pass in pendingPasses {
                let outcome = await runChatPreviewPass(pass, request: request)
                if outcome == .stopped { return }
            }
        }
    }

    private func runChatPreviewPass(
        _ pass: ChatPreviewPass,
        request: AccountWorkRequest
    ) async -> ChatPreviewPassOutcome {
        var checkpoint = ChatPreviewRepair.Checkpoint.decode(
            storage.migrationFlags.progress(of: pass.migration)
        )
        // In-run cursor over the deferred list. Deliberately not persisted:
        // each run (launch or sync completion) re-checks every deferred
        // conversation once. Still-pending conversations cost no fetch and do
        // not count against a retry batch's limit, so while nothing has
        // cleared that check is one short hold. A run interrupted inside a
        // cleared conversation restarts that conversation next run; its
        // already re-derived rows then derive to the same preview and change
        // nothing.
        //
        // The checkpoint, like the completion flag, is not account-scoped and
        // survives sign-out. A replacement account inherits it harmlessly:
        // the previous account's deferred conversation IDs match no row, so
        // each is retried through its participant hash (waiting out a pending
        // send on a same-hash conversation, like any other), which at most
        // re-derives the new account's same-participant rows under the
        // current derivation they were ingested with, and then drops.
        // Account teardown therefore does not clear it.
        var retryCursor: ChatPreviewRepair.RetryCursor?
        var guardedPass = pass
        guardedPass.repair.rowQuarantine = rowQuarantine(forPassKey: pass.migration.key)
        let pass = guardedPass
        while !Task.isCancelled {
            // Never wait for sync while holding a lease: account teardown
            // waits for leases to drain before replacing the store.
            await syncWaiter.waitForCurrentSyncToComplete()
            // Stopped for now, before the lease: a later pass of this run
            // would read as many bodies, so none runs either.
            guard !stopsForDeviceState(.mailboxWalk),
                  !Task.isCancelled,
                  let lease = await accountWorkCoordinator.acquireAccountWorkLease(kind: .maintenance, for: request) else {
                return .stopped
            }
            let batchCheckpoint = checkpoint
            // Derived under the lease alone, in this task, so `cancel()` stops
            // it at its next row (`ChatPreviewRepair.performBatch`) and no
            // send or draft save waits for its HTML reads.
            let derivation = await deriveChatPreviewBatch(
                pass: pass,
                lease: lease,
                request: request,
                checkpoint: batchCheckpoint,
                retryAfter: retryCursor
            )
            // Applied in the throwing variant on purpose: it runs the apply
            // step in this task, so `cancel()` reaches it (the cancellation
            // handler in `ChatPreviewRepair.performBatch` and the
            // `Task.isCancelled` guards in `applyAndSaveChatPreviewBatch`).
            // The non-throwing `performCleanupSensitiveMutation` runs its
            // operation in an unstructured task this task's cancellation never
            // reaches, so a cancelled batch saved and checkpointed under the
            // lease and the gate.
            let batch: ChatPreviewRepair.Batch?
            if let derivation {
                do {
                    batch = try await conversationMutationSerializer.performThrowingCleanupSensitiveMutation { [self] in
                        await self.applyAndSaveChatPreviewBatch(
                            derivation,
                            pass: pass,
                            lease: lease,
                            request: request,
                            checkpoint: batchCheckpoint
                        )
                    }
                } catch {
                    // Cancelled while queued on the gate (the only error the
                    // serializer throws here): the batch was never applied.
                    batch = nil
                }
            } else {
                batch = nil
            }
            var isComplete = false
            var isFinished = true
            if let batch {
                // Already persisted inside the hold; this is the same value.
                checkpoint = batchCheckpoint.advanced(by: batch)
                isComplete = checkpoint.isComplete
                switch batch.phase {
                case .mainScan, .legacyDeferredMigration:
                    // A drained scan with deferred conversations left falls
                    // through to one retry sweep this run (a send may have
                    // cleared while the scan ran); a legacy restart continues
                    // the scan, and a migrated legacy list continues with
                    // whichever phase the checkpoint is in.
                    isFinished = isComplete
                case .deferredRetry:
                    retryCursor = batch.retryCursor
                    isFinished = isComplete || batch.didDrain
                }
            }
            await accountWorkCoordinator.endRun(lease)
            guard batch != nil, !isFinished else {
                return isComplete ? .completed : .incomplete
            }
            await Task.yield()
        }
        return .stopped
    }

    /// The derive step: under the lease, with no gate held, on a context that
    /// writes nothing. Nil when the batch could not be derived (cancelled, the
    /// lease refused, a failed read, the HTML boundary closed), which advances
    /// nothing.
    private func deriveChatPreviewBatch(
        pass: ChatPreviewPass,
        lease: SyncRun,
        request: AccountWorkRequest,
        checkpoint: ChatPreviewRepair.Checkpoint,
        retryAfter retryCursor: ChatPreviewRepair.RetryCursor?
    ) async -> ChatPreviewRepair.Derivation? {
        guard !Task.isCancelled, await batchMayWrite(lease, for: request) else { return nil }
        let context = storage.makeBackgroundContext()
        do {
            return try await pass.repair.deriveNextBatch(
                in: context,
                checkpoint: checkpoint,
                retryAfter: retryCursor,
                limit: Self.chatPreviewRepairBatchSize
            )
        } catch is CancellationError {
            // `cancel()` landed mid-batch and the repair stopped at its next
            // row. Nothing was written, so a later run redoes the batch: not a
            // failure to log.
            return nil
        } catch {
            Log.error("Chat preview repair will retry after an incomplete batch", category: .conversation, error: error)
            return nil
        }
    }

    /// The apply step. Runs inside the cleanup-sensitive hold, and persists
    /// the advanced checkpoint there too, as soon as the save returns: the
    /// participant-set split and the hash-correcting merge take the same gate
    /// and read the deferred lists (`ChatPreviewRepair.DeferredRetryAnchors`)
    /// to leave deferred conversations' rows in place. Persisting after the
    /// hold would let a split queued on the gate run between a batch that
    /// deferred a conversation and the write that records it, and move rows
    /// the retry then never finds. The pending sends are read again here, for
    /// the same reason: a send that landed while the batch was derived defers
    /// its conversation in this hold. The save runs off the main actor
    /// (`saveOffMainActor`), so the function suspends for it with the hold
    /// still held.
    private func applyAndSaveChatPreviewBatch(
        _ derivation: ChatPreviewRepair.Derivation,
        pass: ChatPreviewPass,
        lease: SyncRun,
        request: AccountWorkRequest,
        checkpoint: ChatPreviewRepair.Checkpoint
    ) async -> ChatPreviewRepair.Batch? {
        guard !Task.isCancelled, await batchMayWrite(lease, for: request) else { return nil }
        // A context of its own, so the compare-and-set reads each row as the
        // store has it now, not as the derive step read it.
        let context = storage.makeBackgroundContext()
        context.mergePolicy = NSMergeByPropertyStoreTrumpMergePolicy
        do {
            let batch = try await pass.repair.applyDerivation(derivation, in: context)
            guard !Task.isCancelled, await batchMayWrite(lease, for: request),
                  await saveChatPreviewBatch(batch, in: context, lease: lease, request: request) else {
                await context.perform { context.rollback() }
                return nil
            }
            // The checkpoint is persisted inside the same gate hold, right after
            // the save returns, and nothing else can take the gate between them.
            persistChatPreviewCheckpoint(checkpoint.advanced(by: batch), replacing: checkpoint, for: pass)
            if !batch.changedMessageIDs.isEmpty,
               let accountContext = CacheCoordinator.shared.captureInvalidationAccountContext() {
                var plan = CacheCoordinator.CacheInvalidationPlan()
                plan.messageIdsToInvalidate = batch.changedMessageIDs
                CacheCoordinator.shared.applyInvalidationPlan(plan, accountContext: accountContext)
            }
            return batch
        } catch is CancellationError {
            // `cancel()` landed while the batch was applied. Nothing was saved
            // or checkpointed, so a later run redoes the batch.
            await context.perform { context.rollback() }
            return nil
        } catch {
            await context.perform { context.rollback() }
            Log.error("Chat preview repair will retry after an incomplete batch", category: .conversation, error: error)
            return nil
        }
    }

    /// The batch's save, made inside the cleanup-sensitive hold. A conversation whose list
    /// line was the text of a row the batch rewrote (`ChatPreviewRepair.Batch.listLineConversationIDs`)
    /// is rolled up first, in `context` and in the conversation's turn, so the rows and the
    /// line are one save. The turn because every rollup takes one, and inside the hold because
    /// the order is the gate, then the turn, as a send takes them (nothing here asks for both in
    /// one call, and no turn holder asks for the gate). The snapshot alone (no title), over the
    /// store's other messages and the batch's rewritten rows. Until the code review of PR 758
    /// the apply step set the line itself, outside any turn, and then the line was rolled up
    /// after the hold in a save of its own: a launch that ended, or a save that failed, between
    /// the two left the line on the old text for good, because the batch's checkpoint was
    /// already persisted and its rows, already rewritten, derive nothing again. A refusal in
    /// the turn saves nothing, as before the save, and so does a cancellation: the turn's
    /// operation runs in this task (`performThrowingConversationMutation`), where `cancel()`
    /// reaches it, as it reaches the batch's apply (code review of PR 759: in the
    /// non-throwing `performConversationMutation` it ran in a task of its own, and a batch
    /// cancelled while it waited for a turn still saved and advanced its checkpoint).
    private func saveChatPreviewBatch(
        _ batch: ChatPreviewRepair.Batch,
        in context: NSManagedObjectContext,
        lease: SyncRun,
        request: AccountWorkRequest
    ) async -> Bool {
        let conversationIDs = batch.listLineConversationIDs
        guard !conversationIDs.isEmpty else {
            return await Self.saveOffMainActor(context, using: storage.saveIfNeeded)
        }
        do {
            return try await conversationMutationSerializer.performThrowingConversationMutation(
                conversationIDs: conversationIDs
            ) { [self] in
                await self.rollUpListLinesAndSave(of: conversationIDs, in: context, lease: lease, request: request)
            }
        } catch {
            // Cancelled while queued for the turn (the only error the serializer throws here):
            // nothing was saved, and the caller rolls the batch back.
            return false
        }
    }

    private func rollUpListLinesAndSave(
        of conversationIDs: Set<NSManagedObjectID>,
        in context: NSManagedObjectContext,
        lease: SyncRun,
        request: AccountWorkRequest
    ) async -> Bool {
        guard !Task.isCancelled, await batchMayWrite(lease, for: request) else { return false }
        let conversationManager = conversationManager
        await context.perform {
            // The batch read its rows and their conversations before the turn, and a sync can
            // have saved either since (a rollup of the conversation, a label change on a row).
            // Refreshed, keeping the batch's pending changes, the rollup reads them as the store
            // has them now, and the save's store-trump policy has nothing older of this context's
            // to set against them: unrefreshed, a sync's line saved in that gap won over this
            // rollup's, and kept the old text until the conversation's next rollup.
            //
            // The refresh keeps the batch's own changes too, and moves the snapshot the save
            // checks them against, so a value a sync saved in that gap is put back over the
            // batch's here, as the batch's compare-and-set (`ChatPreviewRepair.write`) and the
            // store-trump save would have had it (code review of PR 759: ingest's newer preview
            // or snippet was overwritten with the batch's older derivation).
            var readBeforeTheTurn: [NSManagedObjectID: [String: Any]] = [:]
            for object in context.updatedObjects {
                readBeforeTheTurn[object.objectID] = object.committedValues(forKeys: Array(object.changedValues().keys))
            }
            for object in context.registeredObjects {
                context.refresh(object, mergeChanges: true)
            }
            for object in context.updatedObjects {
                guard let earlier = readBeforeTheTurn[object.objectID] else { continue }
                for (key, stored) in object.committedValues(forKeys: Array(earlier.keys))
                where !(stored as AnyObject).isEqual(earlier[key]) {
                    object.setValue(stored is NSNull ? nil : stored, forKey: key)
                }
            }
            conversationManager.applyRollupSnapshots(toConversationsWithIDs: conversationIDs, in: context)
        }
        guard !Task.isCancelled, await batchMayWrite(lease, for: request) else { return false }
        return await Self.saveOffMainActor(context, using: storage.saveIfNeeded)
    }

    private func persistChatPreviewCheckpoint(
        _ next: ChatPreviewRepair.Checkpoint,
        replacing previous: ChatPreviewRepair.Checkpoint,
        for pass: ChatPreviewPass
    ) {
        // A retry sweep over still-pending conversations leaves the
        // checkpoint unchanged; skip the write then, since it repeats
        // on every sync completion while a send is retained. A retry
        // batch that is still inside a cleared conversation also leaves
        // it unchanged: only a finished conversation leaves the list.
        if next != previous {
            storage.migrationFlags.setProgress(next.encoded, of: pass.migration)
        }
        if next.isComplete {
            // Latches the pass and clears its checkpoint.
            storage.migrationFlags.record(.completed, for: pass.migration)
        }
    }

    // MARK: - Rich content verdict backfill

    /// Embeds the verdict epoch, so an epoch bump re-arms the pass: every stored
    /// verdict then reads as unknown and has to be stamped again.
    nonisolated static let richContentVerdictBackfillMigrationKey =
        "richContentVerdictBackfill.e\(CacheVersioning.richContentVerdictEpoch)"
    /// The scan cursor: the last row examined, as an encoded
    /// `RichContentVerdictBackfill.Cursor` (its date and message ID). Like the
    /// quarantine's keys it embeds the migration key, so an epoch bump starts a
    /// fresh scan. Deliberately not one of `chatPreviewRepairCheckpointKeys`.
    /// That list is decoded as `ChatPreviewRepair.Checkpoint` and read by
    /// conversation maintenance for deferred conversations, and this pass
    /// defers none.
    nonisolated static let richContentVerdictBackfillCursorKey =
        richContentVerdictBackfillMigrationKey + ".dateCursor"
    /// The cursor of the scan by ID alone, before 2026-11-29: the lowest message
    /// ID examined. Cleared at the start of each run that finds it, so nothing
    /// can later read it as the current cursor; the scan by date starts again
    /// from the newest row, which re-reads at most the window and skips stamped
    /// rows without a read.
    nonisolated static let legacyRichContentVerdictBackfillCursorKey =
        richContentVerdictBackfillMigrationKey + ".cursor"
    private static let richContentVerdictBackfillTaskKey = "backfillRichContentVerdicts"
    /// Rows per account work lease. Each unstamped row reads an HTML file and
    /// runs the cleanup chain plus the classifier while the lease is held, and
    /// sign-out waits for outstanding leases without being able to cancel
    /// them. Smaller than `chatPreviewRepairBatchSize` because this pass does
    /// that work for every received row on every upgraded device, and again
    /// after each epoch bump, so a transition is far likelier to land on one
    /// of its leases. Every batch with a stamped row is a real save (one SQLite
    /// transaction plus persistent-history rows, kept until maintenance purges
    /// them). Unmeasured: tune with a trace if needed.
    static let richContentVerdictBackfillBatchSize = 10

#if DEBUG
    func waitForRichContentVerdictBackfillCompletion() async {
        await taskManager.waitForCompletion(of: Self.richContentVerdictBackfillTaskKey)
    }
#endif

    /// Stamps received rows that hold no rich-content verdict under the current
    /// epoch (`RichContentVerdictBackfill`), so their bubbles mount in final
    /// form instead of behind the loading pill.
    ///
    /// Its own task rather than a third pass inside `repairPersistedChatPreviews`:
    /// that function's early-out is the two preview flags, which are latched on
    /// every already-upgraded device, and a mailbox-wide scan holding
    /// `isChatPreviewRepairRunning` would refuse every sync-completion re-arm of
    /// the deferred-retry sweep for its whole duration. The verdict has no
    /// ordering dependency on the preview passes; `chatPreviewText` is not one
    /// of its inputs.
    ///
    /// Not account-scoped, like the preview passes' flags: every row the
    /// current build ingests is stamped as it is written, so a replacement
    /// account, or a fresh install that latches on an empty store, leaves
    /// nothing behind. An inherited cursor only makes the scan skip the rows
    /// before it (newer, or as new with a higher ID), and those rows read as
    /// unknown until a bubble load stamps them.
    func backfillRichContentVerdicts() {
        guard passes.contains(.mailboxWide) else { return }
        guard !isRichContentVerdictBackfillRunning,
              !storage.migrationFlags.isComplete(.richContentVerdictBackfill) else {
            return
        }
        isRichContentVerdictBackfillRunning = true
        taskManager.run(
            Self.richContentVerdictBackfillTaskKey,
            priority: repairTaskPriority
        ) { [weak self] in
            guard let self else { return }
            defer { isRichContentVerdictBackfillRunning = false }
            guard let request = await accountWorkCoordinator.makeAccountWorkRequest() else { return }
            await runRichContentVerdictBackfill(request: request)
        }
    }

    private func runRichContentVerdictBackfill(request: AccountWorkRequest) async {
        let backfill = RichContentVerdictBackfill(
            htmlContentHandler: htmlContentHandler,
            rowQuarantine: rowQuarantine(forPassKey: Self.richContentVerdictBackfillMigrationKey)
        )
        storage.migrationFlags.clearRetiredProgress(of: .richContentVerdictBackfill)
        var cursor = RichContentVerdictBackfill.Cursor.decode(
            storage.migrationFlags.progress(of: .richContentVerdictBackfill)
        )
        while !Task.isCancelled {
            // Never wait for sync while holding a lease: account teardown
            // waits for leases to drain before replacing the store. The wait
            // is only politeness (a run can start the moment it returns);
            // correctness against a concurrent sync save comes from the
            // batch context's store-trump policy and from the persister
            // stamping every row it writes.
            await syncWaiter.waitForCurrentSyncToComplete()
            guard !stopsForDeviceState(.mailboxWalk),
                  !Task.isCancelled,
                  let lease = await accountWorkCoordinator.acquireAccountWorkLease(
                      kind: .maintenance,
                      for: request
                  ) else {
                return
            }
            // One release for every outcome of the batch: a leaked lease hangs
            // every later sign-out.
            let batch = await prepareAndSaveRichContentVerdictBatch(backfill, lease: lease, request: request, after: cursor)
            await accountWorkCoordinator.endRun(lease)
            // A failed or refused batch leaves the cursor where it was; the
            // next launch or sync completion retries from there.
            guard let batch, !batch.didDrain else { return }
            cursor = batch.cursor
            await Task.yield()
        }
    }

    /// Takes no cleanup-sensitive gate and issues no cache invalidation: no
    /// content changed, and evicting `RenderedMessageCache` for every received
    /// row would throw away what open chats have loaded.
    private func prepareAndSaveRichContentVerdictBatch(
        _ backfill: RichContentVerdictBackfill,
        lease: SyncRun,
        request: AccountWorkRequest,
        after cursor: RichContentVerdictBackfill.Cursor?
    ) async -> RichContentVerdictBackfill.Batch? {
        guard !Task.isCancelled, await batchMayWrite(lease, for: request) else { return nil }
        let context = storage.makeBackgroundContext()
        // Store-trump: a row sync or the refresher stamped while this batch
        // classified carries the fresher verdict, and must win.
        context.mergePolicy = NSMergeByPropertyStoreTrumpMergePolicy
        do {
            let batch = try await backfill.prepareBatch(
                in: context,
                after: cursor,
                limit: Self.richContentVerdictBackfillBatchSize
            )
            guard !Task.isCancelled,
                  await batchMayWrite(lease, for: request),
                  await Self.saveOffMainActor(context, using: storage.saveIfNeeded) else {
                await context.perform { context.rollback() }
                return nil
            }
            // Written only after a successful save, with no suspension in
            // between, so a cursor never points past rows that were not stamped.
            if batch.didDrain {
                // Latches the pass and clears its cursor.
                storage.migrationFlags.record(.completed, for: .richContentVerdictBackfill)
            } else {
                storage.migrationFlags.setProgress(batch.cursor?.encoded, of: .richContentVerdictBackfill)
            }
            return batch
        } catch {
            await context.perform { context.rollback() }
            Log.error("Rich content verdict backfill will retry after an incomplete batch", category: .conversation, error: error)
            return nil
        }
    }

    // MARK: - Damaged bodies

    /// The scan's latch and cursor (`BodyDamageScan.migrationKey`, `cursorKey`),
    /// which an account transition removes with the queue.
    nonisolated static let bodyDamageScanMigrationKey = BodyDamageScan.migrationKey
    nonisolated static let bodyDamageScanCursorKey = BodyDamageScan.cursorKey
    private static let bodyDamageScanTaskKey = "scanForDamagedBodies"

    /// Received rows examined per lease. The scan reads two columns of each and
    /// the bodies of these rows alone, and writes nothing to the store, so its
    /// lease is short. Unmeasured: tune with a trace if needed.
    static let bodyDamageScanBatchSize = 500

#if DEBUG
    func waitForBodyDamageScanCompletion() async {
        await taskManager.waitForCompletion(of: Self.bodyDamageScanTaskKey)
    }
#endif

    /// Walks the stored received mail once for each decoder version and queues
    /// the rows whose bodies show a wrong charset decode (`BodyDamageScan`), which
    /// later incremental syncs fetch again, update-only (architecture review
    /// 2026-11, gap-mime-decoding-i18n#5). Bodies are stored decoded with no
    /// charset or decoder version beside them, so the marks are what finds them.
    ///
    /// Each slice is read under a lease and queued before the lease is released,
    /// after `batchMayWrite`, so a sign-out that begins meanwhile is not handed
    /// the old account's IDs into its emptied queue. An account transition removes
    /// the flag and cursor with the queue (`BodyDamageRepairQueue.forget(in:)`), so
    /// a store kept across one is scanned again. Not re-armed by `.syncCompleted`,
    /// as the verdict backfill is: a slice that failed or a transition stopped waits
    /// for the next launch, which costs the queue a delay and nothing else.
    func scanForDamagedBodies() {
        guard passes.contains(.mailboxWide) else { return }
        guard !isBodyDamageScanRunning,
              !storage.migrationFlags.isComplete(.bodyDamageScan) else {
            return
        }
        isBodyDamageScanRunning = true
        taskManager.run(
            Self.bodyDamageScanTaskKey,
            priority: repairTaskPriority
        ) { [weak self] in
            guard let self else { return }
            defer { isBodyDamageScanRunning = false }
            guard let request = await accountWorkCoordinator.makeAccountWorkRequest() else { return }
            await runBodyDamageScan(request: request)
        }
    }

    private func runBodyDamageScan(request: AccountWorkRequest) async {
        var cursor = BodyDamageScan.Cursor.decode(
            storage.migrationFlags.progress(of: .bodyDamageScan)
        )
        while !Task.isCancelled {
            // Never wait for sync while holding a lease (see the verdict backfill).
            await syncWaiter.waitForCurrentSyncToComplete()
            guard !stopsForDeviceState(.mailboxWalk),
                  !Task.isCancelled,
                  let lease = await accountWorkCoordinator.acquireAccountWorkLease(
                      kind: .maintenance,
                      for: request
                  ) else {
                return
            }
            let batch = await prepareAndQueueBodyDamageBatch(lease: lease, request: request, after: cursor)
            await accountWorkCoordinator.endRun(lease)
            guard let batch, !batch.didDrain else { return }
            cursor = batch.cursor
            await Task.yield()
        }
    }

    /// One slice: read, queue what it found, then record the cursor or latch the
    /// flag, all before the caller releases the lease. A refused or failed slice
    /// queues nothing and moves nothing.
    private func prepareAndQueueBodyDamageBatch(
        lease: SyncRun,
        request: AccountWorkRequest,
        after cursor: BodyDamageScan.Cursor?
    ) async -> BodyDamageScan.Batch? {
        guard !Task.isCancelled, await batchMayWrite(lease, for: request) else { return nil }
        let context = storage.makeBackgroundContext()
        do {
            let batch = try await BodyDamageScan.prepareBatch(
                in: context,
                after: cursor,
                limit: Self.bodyDamageScanBatchSize
            )
            guard !Task.isCancelled, await batchMayWrite(lease, for: request) else { return nil }
            bodyDamageRepairQueue.enqueue(batch.damagedMessageIDs)
            if batch.didDrain {
                // Latches the scan and clears its cursor.
                storage.migrationFlags.record(.completed, for: .bodyDamageScan)
            } else {
                storage.migrationFlags.setProgress(batch.cursor?.encoded, of: .bodyDamageScan)
            }
            return batch
        } catch {
            Log.error("Damaged-body scan will retry after an incomplete slice", category: .conversation, error: error)
            return nil
        }
    }

    /// Whether a pass of `kind` stops before its next lease: a mailbox walk under
    /// Low Power Mode or heat, a per-launch repair under heat alone
    /// (`LaunchPassPowerPolicy`). Every leased pass asks it. The stop latches
    /// nothing: the pass resumes at its checkpoint or cursor, or from its start,
    /// the next time it is started.
    private func stopsForDeviceState(_ kind: LaunchPassPowerPolicy.PassKind) -> Bool {
        guard deviceIsConstrained(kind) else { return false }
        Log.debug("Launch repair pass stopped for now: Low Power Mode or thermal state", category: .conversation)
        return true
    }

    /// Whether a batch under `lease`, made for `request`, may go on: the lease is still
    /// held and no account transition has started since the request (architecture review
    /// 2026-11, concurrency-model#2). A held lease stays active while `beginQuiescence`
    /// waits for it, so until 2026-11-29 a batch already queued on the cleanup-sensitive
    /// gate when a sign-out began ran whole and saved, and the sign-out waited for it.
    /// Asked at each batch's start and again before its save. A refusal saves nothing and
    /// advances no checkpoint, cursor or flag, so work a batch derived and did not save is
    /// done again by the pass's next run; the caller releases the lease as on any other
    /// path. Two hops to the account boundary, neither of which waits, so a lease holder
    /// may ask it.
    private func batchMayWrite(_ lease: SyncRun, for request: AccountWorkRequest) async -> Bool {
        guard await accountWorkCoordinator.isActiveRun(lease) else { return false }
        return await accountWorkCoordinator.isAccountWorkRequestCurrent(request)
    }

    /// `storage.saveIfNeeded` blocks its caller for the commit, and for the
    /// store's lock while another context commits (SQLite has one writer).
    /// Every save of these passes goes through here, so none of those waits
    /// lands on the main actor. Until 2026-11-29 only the verdict backfill's
    /// did, and five saves ran on the main actor: the chat-preview batch, the
    /// name refresh, the list titles, the missing previews and the shell sweep
    /// (architecture review 2026-11, concurrency-model#3). Whatever depends on
    /// the save (a checkpoint, a flag) is written only after it returns true.
    /// The save seam stays injectable, and is called off the main actor, so a
    /// test builds it in a type with no actor isolation.
    private nonisolated static func saveOffMainActor(
        _ context: NSManagedObjectContext,
        using saveIfNeeded: @escaping (NSManagedObjectContext) -> Bool
    ) async -> Bool {
        saveIfNeeded(context)
    }

    /// The V6 refresh, in chunks of `conversationNameRefreshChunkSize`, each
    /// under a lease of its own (architecture review 2026-11,
    /// concurrency-model#5). Until 2026-11-29 it was one whole-mailbox fetch
    /// and save with no request, lease or running guard, which a sign-out
    /// could not wait for, so it could write to the store while the store was
    /// being replaced.
    func refreshConversationNames() {
        guard passes.contains(.mailboxWide) else { return }
        // V6: refresh stored conversation display names only. Rollup metadata stays sync-owned.
        guard !isConversationNameRefreshRunning,
              !storage.migrationFlags.isComplete(.conversationNameRefresh) else { return }
        // With no address of the user's own (no session restored, as in a background task's
        // process), every derived name would leave none out, a note-to-self chat's included,
        // and the flag would latch on them. Left to a run that knows it.
        guard conversationManager.knowsCurrentUserEmail else { return }
        // An empty store means the initial sync has not landed yet (fresh
        // install), not that every name is refreshed — leave the flag unset so
        // the migration still runs once conversations exist.
        guard storeHasConversations() else { return }
        isConversationNameRefreshRunning = true

        taskManager.run(Self.conversationNameRefreshTaskKey) { [weak self] in
            guard let self = self else { return }
            defer { isConversationNameRefreshRunning = false }
            // A refused request latches nothing: the next launch runs the refresh.
            guard let request = await accountWorkCoordinator.makeAccountWorkRequest() else { return }
            await runConversationNameRefresh(request: request)
        }
    }

    /// The conversations are listed once, by object ID, under the first
    /// chunk's lease. One created after that is named by the current code when
    /// it is created, which is what this refresh brings the older ones to. The
    /// list is held in memory only: a run that stops early starts again from
    /// the first conversation next time, which writes nothing for those already
    /// refreshed and is no worse than the whole-mailbox pass it replaced, which
    /// started again from the top too. The flag latches only after the last
    /// chunk's save.
    ///
    /// Like that pass, a chunk's context keeps the default object-trump merge
    /// policy, so a name a sync stores between the chunk's fetch and its save
    /// is overwritten by the name the chunk derived from what it read. The
    /// window is the chunk's own (one lease, 50 conversations, after a sync-idle
    /// wait), and the next sync's rollup of that conversation names it again.
    private func runConversationNameRefresh(request: AccountWorkRequest) async {
        var remainingIDs: [NSManagedObjectID]?
        var examinedCount = 0
        while !Task.isCancelled {
            // Never wait for sync while holding a lease: account teardown
            // waits for leases to drain before replacing the store.
            await syncWaiter.waitForCurrentSyncToComplete()
            guard !stopsForDeviceState(.mailboxWalk),
                  !Task.isCancelled,
                  let lease = await accountWorkCoordinator.acquireAccountWorkLease(kind: .maintenance, for: request) else {
                return
            }
            // One release for every outcome of the chunk: a leaked lease hangs
            // every later sign-out.
            let chunk = await refreshConversationNameChunk(lease: lease, request: request, remainingIDs: remainingIDs)
            await accountWorkCoordinator.endRun(lease)
            guard let chunk else { return }
            examinedCount += chunk.examinedCount
            guard !chunk.remainingIDs.isEmpty else {
                Log.info("Refreshed conversation display names (V6), conversations examined: \(examinedCount)", category: .conversation)
                return
            }
            remainingIDs = chunk.remainingIDs
            await Task.yield()
        }
    }

    private struct ConversationNameRefreshChunk {
        /// The conversations whose names this chunk derived again.
        let examinedCount: Int
        /// Empty once this chunk was the last.
        let remainingIDs: [NSManagedObjectID]
    }

    /// Nil for a refused lease, a failed read or a failed save: nothing of the
    /// chunk is kept and no flag is latched.
    private func refreshConversationNameChunk(
        lease: SyncRun,
        request: AccountWorkRequest,
        remainingIDs listedIDs: [NSManagedObjectID]?
    ) async -> ConversationNameRefreshChunk? {
        guard !Task.isCancelled, await batchMayWrite(lease, for: request) else { return nil }
        let context = storage.makeBackgroundContext()
        let allIDs: [NSManagedObjectID]
        if let listedIDs {
            allIDs = listedIDs
        } else {
            // An empty listing is not a refreshed mailbox: the store had
            // conversations a moment ago (`storeHasConversations`), so a listing
            // with none latches nothing, and the next launch asks again.
            guard let fetchedIDs = await Self.conversationObjectIDs(in: context),
                  !fetchedIDs.isEmpty else { return nil }
            allIDs = fetchedIDs
        }
        let chunkIDs = allIDs.prefix(Self.conversationNameRefreshChunkSize)
        guard await conversationManager.updateConversationDisplayNames(
            conversationIDs: Set(chunkIDs),
            in: context
        ) else {
            await context.perform { context.rollback() }
            return nil
        }
        guard !Task.isCancelled,
              await batchMayWrite(lease, for: request),
              await Self.saveOffMainActor(context, using: storage.saveIfNeeded) else {
            await context.perform { context.rollback() }
            return nil
        }
        let remainingIDs = Array(allIDs.dropFirst(chunkIDs.count))
        // Written only after the last chunk's save, with no suspension between.
        if remainingIDs.isEmpty {
            storage.migrationFlags.record(.completed, for: .conversationNameRefresh)
        }
        return ConversationNameRefreshChunk(examinedCount: chunkIDs.count, remainingIDs: remainingIDs)
    }

    /// Every stored conversation's object ID; nil when the read failed, which
    /// is not an empty store.
    private nonisolated static func conversationObjectIDs(
        in context: NSManagedObjectContext
    ) async -> [NSManagedObjectID]? {
        await context.perform {
            let request = NSFetchRequest<NSManagedObjectID>(entityName: "Conversation")
            request.resultType = .managedObjectIDResultType
            request.includesPendingChanges = false
            do {
                return try context.fetch(request)
            } catch {
                Log.error("Failed to list conversations for the display-name refresh", category: .conversation, error: error)
                return nil
            }
        }
    }

    /// Re-derives identifier-derived list conversation titles once per launch
    /// (no one-shot migration flag): a `ParsedListId` heuristic improvement
    /// then heals titles stored under the old heuristic at the next launch,
    /// instead of waiting for each list's next arrival to re-run rollups or
    /// for a name-refresh key bump. The candidate scan is attribute-only over
    /// list conversations, so a clean store costs one small fetch per launch.
    /// That fetch and its writes are one batch under one lease (architecture
    /// review 2026-11, concurrency-model#5): until 2026-11-29 the pass had no
    /// request or lease, and a sign-out could not wait for it.
    func repairListConversationTitles() {
        guard passes.contains(.perLaunch) else { return }
        guard !isListConversationTitleRepairRunning,
              !hasCompletedListConversationTitleRepair else { return }
        isListConversationTitleRepairRunning = true

        taskManager.run(Self.listConversationTitleRepairTaskKey, priority: repairTaskPriority) { [weak self] in
            guard let self = self else { return }
            defer { isListConversationTitleRepairRunning = false }
            // A refused request or lease latches nothing.
            guard let request = await accountWorkCoordinator.makeAccountWorkRequest() else { return }

            // Mirror the preview repair: a running sync may be mid-save on
            // these rows; let it finish before rewriting titles. Never while
            // holding a lease: account teardown waits for leases to drain.
            await syncWaiter.waitForCurrentSyncToComplete()
            guard !stopsForDeviceState(.perLaunchRepair),
                  !Task.isCancelled,
                  let lease = await accountWorkCoordinator.acquireAccountWorkLease(kind: .maintenance, for: request) else {
                return
            }
            // One release for every outcome: a leaked lease hangs every later sign-out.
            let didComplete = await repairListConversationTitles(lease: lease, request: request)
            await accountWorkCoordinator.endRun(lease)
            if didComplete {
                hasCompletedListConversationTitleRepair = true
            }
        }
    }

    private func repairListConversationTitles(lease: SyncRun, request: AccountWorkRequest) async -> Bool {
        guard !Task.isCancelled, await batchMayWrite(lease, for: request) else { return false }
        let context = storage.makeBackgroundContext()
        // Store-trump on purpose, mirroring the preview repair (opposite
        // of the app-wide object-trump default): a sync run starting
        // after the wait can persist a fresher sender-derived title while
        // this pass holds pre-sync rows, and a stale title written here
        // would be permanent — a healed human title is never a repair
        // candidate again, and this pass has no sync-completion re-arm.
        context.mergePolicy = NSMergeByPropertyStoreTrumpMergePolicy
        guard let repairedCount = await conversationManager.repairIdentifierDerivedListConversationTitles(in: context) else {
            // nil = the candidate scan's fetch failed, which is not "no
            // candidates": latching completion here would skip the repair
            // for the rest of the process. Leave the pass incomplete so a
            // later runLaunchRepairsIfNeeded() retries it this launch,
            // mirroring the failed-save path below.
            return false
        }
        // Then, on the same context and in the same save, the rows stored
        // before model 12 get a title source, and a title stuck on one
        // sender's name since a second person posted goes back to the List-Id
        // (`ConversationDisplayNameSource`). After it, so a title the first
        // pass just upgraded carries its source already. The store-trump
        // policy above covers it too: a sync that saved a fresher title and
        // source for a row meanwhile keeps them.
        guard !Task.isCancelled,
              let classifiedCount = await conversationManager.classifyListConversationTitleSources(in: context) else {
            // A failed scan is not an empty one: leave the pass incomplete,
            // and write nothing of the first pass's either.
            await context.perform { context.rollback() }
            return false
        }
        guard repairedCount > 0 || classifiedCount > 0 else { return true }
        // A refused lease or a failed save leaves the pass incomplete, so a
        // later runLaunchRepairsIfNeeded() can retry it this launch.
        guard !Task.isCancelled,
              await batchMayWrite(lease, for: request),
              await Self.saveOffMainActor(context, using: storage.saveIfNeeded) else {
            await context.perform { context.rollback() }
            return false
        }
        Log.info(
            "Repaired \(repairedCount) identifier-derived list conversation titles; recorded \(classifiedCount) list title sources",
            category: .conversation
        )
        return true
    }

    /// The shell sweep and each batch (up to 200 repaired conversations, the
    /// default limit of `ConversationRollupUpdater.repairMissingConversationPreviews`)
    /// run under a lease of their own (architecture review 2026-11,
    /// concurrency-model#5): until 2026-11-29 the pass had no request or lease,
    /// so a sign-out could not wait for its writes, and its sweep ran in the
    /// non-throwing gate, whose operation no cancellation reaches.
    func repairMissingConversationPreviews() {
        // Runs once per launch, not once per install: interrupted syncs can
        // re-create both broken states (missing previews and stranded
        // message-less shells) at any time, so a one-shot migration flag
        // leaves later breakage visible forever.
        guard passes.contains(.perLaunch) else { return }
        guard !isConversationPreviewRepairRunning,
              !hasCompletedConversationPreviewRepair else { return }
        isConversationPreviewRepairRunning = true

        let hasRepairedKey = Self.conversationPreviewRepairMigrationKey
        let migrationFlags = storage.migrationFlags

        taskManager.run(Self.repairMissingConversationPreviewsTaskKey, priority: repairTaskPriority) { [weak self] in
            guard let self = self else { return }
            var didCompleteRepair = false
            defer {
                isConversationPreviewRepairRunning = false
                if didCompleteRepair {
                    hasCompletedConversationPreviewRepair = true
                }
            }
            // A refused request or lease latches nothing.
            guard let request = await accountWorkCoordinator.makeAccountWorkRequest() else { return }

            // A running sync may have saved a conversation shell whose first
            // message has not persisted yet; sweeping shells mid-sync could
            // archive a row that is about to receive its message. Never while
            // holding a lease: account teardown waits for leases to drain.
            await syncWaiter.waitForCurrentSyncToComplete()
            guard !Task.isCancelled else { return }

            // Sampled before the sweep: an empty drain on an empty store must
            // not count as completion (see the didDrain gate below).
            let storeHadConversations = storeHasConversations()

            // The sweep's lease is taken before the gate, as the chat-preview
            // batches take theirs, and the gate is the throwing variant, which
            // runs the sweep in this task, so `cancel()` reaches a sweep still
            // queued on it.
            guard !stopsForDeviceState(.perLaunchRepair),
                  let sweepLease = await accountWorkCoordinator.acquireAccountWorkLease(
                kind: .maintenance,
                for: request
            ) else {
                return
            }
            let archivedCount: Int?
            do {
                archivedCount = try await conversationMutationSerializer.performThrowingCleanupSensitiveMutation { [self] in
                    await self.archiveMessagelessConversationsAndSave(lease: sweepLease, request: request)
                }
            } catch {
                // Cancelled while queued on the gate (the only error the
                // serializer throws here): the sweep never started.
                archivedCount = nil
            }
            await accountWorkCoordinator.endRun(sweepLease)
            guard let archivedCount else { return }
            if archivedCount > 0 {
                Log.info("Archived \(archivedCount) stranded message-less conversations", category: .conversation)
            }

            var totalRepairedCount = 0
            // In memory only: the pass re-runs every launch anyway.
            var offset = 0
            while !Task.isCancelled {
                await syncWaiter.waitForCurrentSyncToComplete()
                guard !stopsForDeviceState(.perLaunchRepair),
                      !Task.isCancelled,
                      let lease = await accountWorkCoordinator.acquireAccountWorkLease(kind: .maintenance, for: request) else {
                    return
                }
                // One release for every outcome of the batch: a leaked lease
                // hangs every later sign-out.
                let batch = await repairMissingConversationPreviewBatch(lease: lease, request: request, startingAt: offset)
                await accountWorkCoordinator.endRun(lease)
                guard let result = batch else { return }
                totalRepairedCount += result.repairedCount
                offset = result.nextOffset

                if result.didDrain {
                    if totalRepairedCount > 0 {
                        Log.info("Repaired missing conversation previews: \(totalRepairedCount)", category: .conversation)
                    }
                    // Draining an empty store says nothing about repair health:
                    // on a fresh install this pass can beat the first sync run's
                    // registration. Stay armed so the sync-completion re-arm
                    // sweeps the store once data actually exists.
                    guard storeHadConversations || hasObservedSyncCompletionThisLaunch else { return }
                    migrationFlags.set(true, forKey: hasRepairedKey)
                    didCompleteRepair = true
                    return
                }

                // A batch reads at most a bounded number of candidates, so one
                // that repaired nothing may still have more after it; only one
                // that read nothing, which a failed fetch also is, ends the run.
                guard result.examinedCount > 0 else {
                    if totalRepairedCount > 0 {
                        Log.info("Repaired missing conversation previews: \(totalRepairedCount)", category: .conversation)
                    }
                    return
                }

                await Task.yield()
            }
        }
    }

    /// One batch of the preview repair on a context of its own; nil for a
    /// refused lease or a failed save, which keep nothing and latch nothing.
    private func repairMissingConversationPreviewBatch(
        lease: SyncRun,
        request: AccountWorkRequest,
        startingAt offset: Int
    ) async -> ConversationPreviewRepairResult? {
        guard !Task.isCancelled, await batchMayWrite(lease, for: request) else { return nil }
        let context = storage.makeBackgroundContext()
        // Store-trump on purpose (opposite of the app-wide object-trump
        // default): if live sync saves fresher rollups while this pass
        // holds stale in-memory values, the store version must win; the
        // sync-completion re-arm re-sweeps anything still broken.
        context.mergePolicy = NSMergeByPropertyStoreTrumpMergePolicy
        let result = await conversationManager.repairMissingConversationPreviews(in: context, startingAt: offset)
        guard result.repairedCount > 0 else { return result }
        guard !Task.isCancelled,
              await batchMayWrite(lease, for: request),
              await Self.saveOffMainActor(context, using: storage.saveIfNeeded) else {
            await context.perform { context.rollback() }
            return nil
        }
        return result
    }

    /// The stranded-shell sweep is destructive conversation maintenance. Read
    /// pending anchors and persist the archive while holding the same gate as
    /// optimistic graph creation, failing closed if either operation fails.
    /// Runs inside that gate, under `lease`, on a context of its own.
    private func archiveMessagelessConversationsAndSave(lease: SyncRun, request: AccountWorkRequest) async -> Int? {
        guard !Task.isCancelled, await batchMayWrite(lease, for: request) else { return nil }
        let context = storage.makeBackgroundContext()
        // Store-trump, as for the preview batches: a store version a sync
        // saved meanwhile wins over the values this sweep holds.
        context.mergePolicy = NSMergeByPropertyStoreTrumpMergePolicy
        let pendingConversationIDs: Set<UUID>? = await context.perform {
            do {
                let sends = try context.fetch(OutboundSendMutationRecord.fetchRequest())
                let drafts = try context.fetch(NSFetchRequest<ChatReplyDraft>(entityName: "ChatReplyDraft"))
                return Set(sends.compactMap(\.conversationId)).union(drafts.map(\.conversationId))
            } catch {
                Log.error(
                    "Failed to fetch pending sends before stranded-shell cleanup",
                    category: .conversation,
                    error: error
                )
                return nil
            }
        }
        guard let pendingConversationIDs else { return nil }

        let archivedCount = await conversationManager.archiveMessagelessConversations(
            in: context,
            excludingConversationIDs: pendingConversationIDs
        )
        guard archivedCount > 0 else { return 0 }
        guard !Task.isCancelled, await batchMayWrite(lease, for: request) else {
            await context.perform { context.rollback() }
            return nil
        }
        guard await Self.saveOffMainActor(context, using: storage.saveIfNeeded) else {
            await context.perform { context.rollback() }
            Log.error(
                "Failed to save \(archivedCount) archived message-less conversations; skipping preview repair",
                category: .conversation
            )
            return nil
        }
        return archivedCount
    }

    /// Whether any conversations exist in the persistent store. Gates the
    /// launch-time name refresh and preview repair so neither treats a
    /// fresh install's empty store as successful completion.
    private func storeHasConversations() -> Bool {
        let request = Conversation.fetchRequest()
        request.includesPendingChanges = false

        do {
            return try storage.viewContext.count(for: request) > 0
        } catch {
            Log.error("Failed to count conversations for launch repair passes", category: .conversation, error: error)
            return false
        }
    }
}
