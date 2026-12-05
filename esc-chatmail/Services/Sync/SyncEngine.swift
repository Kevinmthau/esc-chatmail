import Foundation
import CoreData
import Combine

extension Notification.Name {
    static let syncCompleted = Notification.Name("com.esc.inboxchat.syncCompleted")
    static let pendingActionFailed = Notification.Name("com.esc.inboxchat.pendingActionFailed")
    static let syncMessagesAbandoned = Notification.Name("com.esc.inboxchat.syncMessagesAbandoned")
}

enum ForegroundSyncRequestResult {
    case started
    case alreadyInProgress
    case skippedNoNetwork
    /// Refused before fetching anything: the disk is too full, or a recent run hit a full disk
    /// and its backoff has not run out (`SyncStorageBackoff`).
    case skippedInsufficientStorage
    /// Refused before any request: Gmail limited a recent run and its wait has not run out
    /// (`SyncRateLimitBackoff`). Only ever with the run boundary idle, where `.alreadyInProgress`
    /// would have a caller that queues behind the boundary ask again at once, and again, for as
    /// long as the wait lasts.
    case skippedRateLimitBackoff
}

/// How a run ended, as `SyncEngine.runSyncTask` reports it to the entry point that started it.
private enum SyncRunTaskOutcome: Equatable {
    case succeeded
    case cancelled
    /// Stopped on a full disk (`SyncResourceAbort.isInsufficientStorage`). Kept apart from
    /// `.failed` because it opens the storage backoff rather than an immediate retry.
    case insufficientStorage
    case failed
}

/// Captures the result produced inside the coordinator-owned `Task<Void, Error>`
/// without weakening cancellation registration on that task.
private actor IncrementalSyncResultRecorder {
    private var result: IncrementalSyncResult?

    func record(_ result: IncrementalSyncResult) {
        self.result = result
    }

    func recordedResult() -> IncrementalSyncResult? {
        result
    }
}

// MARK: - Sync Engine

/// Orchestrates email synchronization between Gmail API and local Core Data storage
///
/// This is the main entry point for sync operations. It coordinates between:
/// - InitialSyncOrchestrator: Full sync from Gmail
/// - IncrementalSyncOrchestrator: Delta sync using History API
/// - SyncReconciliation: Catch missed changes
/// - SyncFailureTracker: Handle failures gracefully
///
/// `Sendable` is declared explicitly rather than left implied by `@MainActor`:
/// `BackgroundMailboxSyncExecuting` inherits `Sendable` and is conformed to
/// beside its protocol. A class's `Sendable` conformance must be declared in
/// the class's own source file. Xcode 27's compiler no longer exempts
/// `@MainActor` classes from that rule, and warnings-as-errors turns the
/// violation into a build failure.
@MainActor
final class SyncEngine: ObservableObject, Sendable {
    static let shared = SyncEngine()

    /// Published UI state - use this for UI bindings
    @Published private(set) var uiState = SyncUIState()

    // Convenience accessors for backward compatibility
    var isSyncing: Bool { uiState.isSyncing }
    var syncProgress: Double { uiState.syncProgress }
    var syncStatus: String { uiState.syncStatus }

    /// True while sync is held back because the disk is full: set when a run is refused or
    /// stops on a full disk, cleared by a finished run that shows the disk takes mail again
    /// (`SyncStorageBackoff.liftsInsufficientStorageBanner`) and at every account transition
    /// (`resetStorageStateForAccountTransition()`).
    @Published private(set) var isBlockedByInsufficientStorage = false

    static let insufficientStorageStatus = "Not enough storage to sync new mail"

    /// Admission and backoff for a full disk. Main-actor state, read before every run starts.
    /// Readable for tests; written only here.
    private(set) var storageBackoff = SyncStorageBackoff()

    /// The wait after a run Gmail limited (`SyncRateLimitBackoff`). Main-actor state, read before
    /// every incremental run starts, recorded in `runSyncTask` before `endRun` and cleared at
    /// every account transition (`resetStorageStateForAccountTransition()`), as the full-disk
    /// state is. Readable for tests; written only here.
    private(set) var rateLimitBackoff = SyncRateLimitBackoff()

    /// Bumped by `resetStorageStateForAccountTransition()`. An admission refusal suspends on the
    /// run coordinator before it publishes, and a transition can reset the state in that gap;
    /// the refusal captures this first and publishes nothing once it has moved, so the previous
    /// account's full-disk verdict never raises the next account's banner.
    private var storageStateGeneration: UInt64 = 0

    /// What this account's last runs say (`MailboxHealth`), recorded in every arm of
    /// `runSyncTask` before `endRun` and cleared at every account transition
    /// (`resetStorageStateForAccountTransition()`), as the full-disk state is. Readable for
    /// tests; written only here.
    private(set) var mailboxHealth = MailboxHealth()

    /// `MailboxHealthPolicy`'s verdict, published only when it changes: the list and the Mac
    /// sidebar observe this engine, and a value set after every 60-second run would redraw
    /// them each time. Nothing shows it yet (the policy's doc has the proposed surface).
    @Published private(set) var mailboxHealthVerdict: MailboxHealthPolicy.Verdict = .healthy

    /// `.syncMessagesAbandoned`, posted after the save that abandoned the messages, inside the
    /// run and so before its `endRun`. Observed from any sender: the post carries none, and every
    /// engine's orchestrators use the shared `SyncFailureTracker`, so in the unit-test host every
    /// engine counts every post. The app has one engine.
    private var abandonedMessagesObservation: (any NSObjectProtocol)?

    // MARK: - Dependencies

    private let initialSyncOrchestrator: InitialSyncOrchestrator
    private let incrementalSyncOrchestrator: IncrementalSyncOrchestrator
    private let messageFetcher: MessageFetcher
    private let coreDataStack: CoreDataStack
    /// Asked before every run; only a path known to be unsatisfied skips it
    /// (`NetworkMonitorService`).
    private let networkMonitor: any SyncNetworkPathMonitoring
    private let syncRunCoordinator: SyncRunCoordinator
    private let clock: any SyncClock
    private let availableStorageBytes: @Sendable () -> Int64?
    /// Background time for each foreground-entry run (`SyncRunBackgroundLease`):
    /// UIKit's on iOS, none on the Mac.
    private let runBackgroundTaskManager: any SyncRunBackgroundTaskManaging
    /// Runs the store-wide maintenance passes, if their 6-hour cadence is
    /// due, as a run of their own (`DataCleanupService.runStoreMaintenanceIfDue`),
    /// after an incremental run that succeeded.
    ///
    /// Only ever called once `runSyncTask` has ended the sync's run. The
    /// passes take the exclusive run themselves, so from inside a run they
    /// would wait for a boundary their own caller holds. They ran inside
    /// the sync's run, ahead of `.syncCompleted`: every six hours one sync
    /// kept its run, its progress and everything waiting on it for all of
    /// them. Whoever was waiting for the sync
    /// (`waitForCurrentSyncToComplete()`) is released before they start.
    ///
    /// Not called after a run whose follow-up is about to run: in the
    /// foreground where the caller queued a continuation, in a processing
    /// task where the run needs one. The follow-up is new mail, and it
    /// would wait behind the passes for the exclusive run.
    ///
    /// Internal (not private) only so a test can ask for the maintenance
    /// without a scripted sync in front of it.
    let runStoreMaintenanceAfterSync: @Sendable () async -> Void

    private let log = LogCategory.sync.logger

    // MARK: - Initialization

    private convenience init() {
        self.init(
            messageFetcher: MessageFetcher(),
            messagePersister: MessagePersister(),
            historyProcessor: HistoryProcessor(),
            dataCleanupService: DataCleanupService(),
            conversationManager: ConversationManager(),
            coreDataStack: CoreDataStack.shared,
            networkMonitor: NetworkMonitorService.shared,
            syncRunCoordinator: .shared,
            storeMaintenanceCoordinator: .shared
        )
    }

    /// Designated initializer with injectable dependencies (production uses the
    /// convenience initializer via `shared`; tests supply their own graph).
    /// Wiring is identical to production: the orchestrators are built from the
    /// injected pieces.
    init(
        messageFetcher: MessageFetcher,
        messagePersister: MessagePersister,
        historyProcessor: HistoryProcessor,
        dataCleanupService: DataCleanupService,
        conversationManager: ConversationManager,
        coreDataStack: CoreDataStack,
        networkMonitor: any SyncNetworkPathMonitoring,
        syncRunCoordinator: SyncRunCoordinator,
        clock: any SyncClock = SystemSyncClock(),
        availableStorageBytes: @escaping @Sendable () -> Int64? = { StoreVolumeFreeSpace.availableBytes() },
        storeMaintenanceCoordinator: StoreMaintenanceCoordinator? = nil,
        runBackgroundTaskManager: (any SyncRunBackgroundTaskManaging)? = nil
    ) {
        let reconciliation = SyncReconciliation(
            messageFetcher: messageFetcher
        )

        self.messageFetcher = messageFetcher
        self.coreDataStack = coreDataStack
        self.networkMonitor = networkMonitor
        self.syncRunCoordinator = syncRunCoordinator
        self.clock = clock
        self.availableStorageBytes = availableStorageBytes
        self.runBackgroundTaskManager = runBackgroundTaskManager ?? PlatformSyncRunBackgroundTaskManager()
        // The maintenance takes its exclusive run on the coordinator this
        // engine's own runs use. The shared engine is given the shared
        // maintenance coordinator, which the daily database tasks also go
        // through, so only one of them runs at a time. An engine built
        // around a coordinator of its own gets one built on that: on the
        // shared one its passes held the process-wide boundary and were not
        // kept out of this engine's next run.
        let exclusiveRunner = storeMaintenanceCoordinator
            ?? StoreMaintenanceCoordinator(syncRunCoordinator: syncRunCoordinator)
        self.runStoreMaintenanceAfterSync = {
            await dataCleanupService.runStoreMaintenanceIfDue(exclusiveRunner: exclusiveRunner)
        }

        self.initialSyncOrchestrator = InitialSyncOrchestrator(
            messageFetcher: messageFetcher,
            messagePersister: messagePersister,
            conversationManager: conversationManager,
            dataCleanupService: dataCleanupService,
            coreDataStack: coreDataStack
        )

        self.incrementalSyncOrchestrator = IncrementalSyncOrchestrator(
            messageFetcher: messageFetcher,
            messagePersister: messagePersister,
            historyProcessor: historyProcessor,
            conversationManager: conversationManager,
            dataCleanupService: dataCleanupService,
            reconciliation: reconciliation,
            coreDataStack: coreDataStack,
            authenticatedAccountEmail: {
                AuthSession.shared.currentOrPersistedUserEmail()
            },
            // The engine's clock spaces the escape hatch's strikes too
            // (`SyncFailureStrikePolicy`).
            clock: clock
        )

        abandonedMessagesObservation = NotificationCenter.default.addObserver(
            forName: .syncMessagesAbandoned,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let count = notification.userInfo?["count"] as? Int ?? 0
            MainActor.assumeIsolated {
                self?.mailboxHealth.recordAbandonments(count)
            }
        }
    }

    deinit {
        if let abandonedMessagesObservation {
            NotificationCenter.default.removeObserver(abandonedMessagesObservation)
        }
    }

    // MARK: - Public API

    /// Cancels any currently running sync operation
    func cancelSync() async {
        log.info("Cancelling sync")
        if await syncRunCoordinator.cancelForegroundRun() {
            uiState.update(isSyncing: false, status: "Sync cancelled")
        }
    }

    /// Performs initial full sync
    func performInitialSync() async throws {
        guard await storageAdmission() == .admitted else { return }
        // Create the foreground task only after acquiring the shared sync-run boundary.
        let syncRunTask = await syncRunCoordinator.beginRunWithTask(kind: .foregroundInitial) {
            Task { [weak self] in
                guard let self else {
                    // This can happen if app is backgrounded/terminated during sync setup
                    Log.warning("SyncEngine deallocated during initial sync setup - sync will not complete", category: .sync)
                    throw CancellationError()
                }
                try await self.performInitialSyncInternal()
            }
        }

        guard let syncRunTask else {
            log.debug("Sync already in progress, skipping initial sync")
            return
        }

        await runSyncTask(syncRunTask, syncType: "Initial", resultRecorder: nil)
    }

    /// Starts a foreground-entry incremental run, if the boundary is free, and
    /// returns once it is admitted.
    ///
    /// Each admitted run holds a `SyncRunBackgroundLease` until its chain
    /// (the run, the completion and any store maintenance after it) has
    /// ended. On iOS that is UIKit background time: a run still going when
    /// the app goes to the background finishes or, at the grant's
    /// expiration, is cancelled and rolls back, where it used to freeze at
    /// suspension holding the boundary. On the Mac it is nothing.
    func triggerIncrementalSyncIfPossible(
        completion: @escaping @MainActor @Sendable (ForegroundSyncRunSummary) -> Bool
    ) async -> ForegroundSyncRequestResult {
        let resultRecorder = IncrementalSyncResultRecorder()
        switch await prepareIncrementalSync(kind: .foregroundIncremental, resultRecorder: resultRecorder) {
        case .started(let syncRunTask):
            let lease = SyncRunBackgroundLease(manager: runBackgroundTaskManager)
            let chain = Task { @MainActor [weak self] in
                // Once the whole chain has ended: the run's `endRun`, inside
                // `runSyncTask`, and the store maintenance below. That can
                // start after the app has gone to the background, because a
                // stopped coordinator queues no continuation.
                defer { lease.end() }
                guard let self else { return }
                let outcome = await self.runSyncTask(
                    syncRunTask,
                    syncType: "Incremental",
                    resultRecorder: resultRecorder
                )
                guard outcome == .succeeded,
                      let result = await resultRecorder.recordedResult() else {
                    return
                }
                // Only a staged continuation token is queued at once, never a
                // held run (`hasDurableContinuation`, sync-engine#2): a held run
                // waits for the periodic loop, as do its strikes. Whether the run
                // found anything sets the loop's interval (`SyncCadencePolicy`).
                let continuationQueued = completion(ForegroundSyncRunSummary(result))
                // The continuation is the rest of the mail this run did not
                // reach. Asked for now, the maintenance took the exclusive
                // run ahead of it, and the continuation waited for every
                // store-wide pass. The last run of the chain asks instead:
                // the one that needs no follow-up, or gets none at once.
                guard !continuationQueued else { return }
                await self.runStoreMaintenanceAfterSync()
            }
            // In the turn the run was admitted, before the chain can start:
            // it is main-actor work too. The expiration cancels the run's
            // registered task and the chain, which reaches the maintenance's
            // own registered task, and awaits neither.
            lease.begin {
                syncRunTask.task.cancel()
                chain.cancel()
            }
            return .started
        case .alreadyInProgress:
            log.debug("Sync already in progress, skipping incremental sync")
            return .alreadyInProgress
        case .skippedNoNetwork:
            return .skippedNoNetwork
        case .skippedInsufficientStorage:
            return .skippedInsufficientStorage
        case .skippedRateLimitBackoff:
            return .skippedRateLimitBackoff
        }
    }

    /// Runs the same model-v3 incremental executor for a system background
    /// launch, but keeps ownership of the concrete run task so cancelling the
    /// awaiting `BGTask` wrapper cannot leave mailbox work running past expiry.
    ///
    /// The run is a `.background` run, so a background wake that finds the
    /// boundary held can tell another background task's sync, which covers
    /// it, from a foreground run, which does not
    /// (`BackgroundSyncManager.shouldScheduleRetryWhenBlocked`). It was
    /// `.foregroundIncremental` like every other incremental run, so a wake
    /// that met a foreground run frozen by suspension reported success and
    /// scheduled no catch-up (architecture review 2026-11, background-energy#2).
    ///
    /// Nothing here waits for the boundary: `beginRunWithTask` answers at
    /// once, and the store maintenance after the run takes its own with the
    /// cancellation-aware `acquireRunWithTask`. A wait added here must be
    /// cancellation-aware too, never `waitUntilIdle` or `acquireRun`: a fired
    /// task is completed only once its handler returns.
    func performIncrementalSyncForBackground(
        budget: BackgroundMailboxSyncBudget
    ) async -> BackgroundMailboxSyncExecutionResult {
        let resultRecorder = IncrementalSyncResultRecorder()
        // The run's task is made inside, and inherits the budget its summary is judged by.
        let durationBudget: SyncRunDurationPolicy.Budget = budget == .appRefresh ? .appRefreshSync : .processingSync
        let preparation = await SyncRunDurationPolicy.$currentSyncBudget.withValue(durationBudget) {
            await prepareIncrementalSync(
                kind: .background,
                resultRecorder: resultRecorder,
                historyPageLimit: budget.historyPageLimit,
                historyPageSize: budget.historyPageSize,
                allowsExpensiveRecovery: budget.allowsExpensiveRecovery,
                allowsDeferrableWork: budget.allowsDeferrableWork
            )
        }
        switch preparation {
        case .started(let syncRunTask):
            let outcome = await withTaskCancellationHandler {
                await runSyncTask(syncRunTask, syncType: "Background incremental", resultRecorder: resultRecorder)
            } onCancel: {
                syncRunTask.task.cancel()
            }
            if outcome == .insufficientStorage {
                return .deferredForInsufficientStorage
            }
            guard outcome == .succeeded,
                  let result = await resultRecorder.recordedResult() else {
                return .failed
            }
            // A processing task has the time for the store-wide passes and
            // an app refresh does not. Awaited here, inside the background
            // task's own worker, so its expiration cancels them.
            //
            // Not after a run that needs a follow-up. The caller schedules
            // the catch-up only once this returns, and schedules nothing
            // for a task that has expired by then
            // (`BackgroundSyncManager.performAuthoritativeSync`): an
            // expiration during a pass lost the catch-up of a run that had
            // already committed. The cadence stays due for the next run
            // that finishes its history.
            if budget.allowsStoreMaintenance, !result.needsFollowUp {
                await runStoreMaintenanceAfterSync()
            }
            return result.needsFollowUp ? .needsFollowUp : .completed
        case .alreadyInProgress:
            let activeKind = await syncRunCoordinator.activeRunKind()
            log.debug("Background mailbox sync blocked by \(activeKind?.rawValue ?? "account transition")")
            return .blocked(by: activeKind)
        case .skippedNoNetwork:
            return .skippedNoNetwork
        case .skippedInsufficientStorage:
            return .skippedInsufficientStorage
        case .skippedRateLimitBackoff:
            return .deferredForRateLimit
        }
    }

    func waitForCurrentSyncToComplete() async {
        await syncRunCoordinator.waitUntilIdle()
    }

    /// Executes a sync task with unified error handling
    /// Note: Task is already set atomically by the shared sync-run coordinator.
    @discardableResult
    ///
    /// - Parameter resultRecorder: the incremental run's result, which says whether its cursor
    ///   was held; nil for the initial sync, whose return is an advance.
    private func runSyncTask(
        _ syncRunTask: SyncRunTask,
        syncType: String,
        resultRecorder: IncrementalSyncResultRecorder?
    ) async -> SyncRunTaskOutcome {

        do {
            try await syncRunTask.task.value
            // The run's task has returned, so its result is recorded. The read suspends, which
            // is safe here: an account transition's reset waits for this run's `endRun`.
            let result = await resultRecorder?.recordedResult()
            // Before `endRun`, like the full-disk arm below: an account transition's
            // `beginQuiescence()` waits for this run to end, then resets the storage state, so
            // a write after `endRun` could land in the next account.
            recordRunFinished(wasHeld: result.map(Self.wasHeld) ?? false)
            recordRateLimitOutcome(result?.rateLimitEvidence ?? .none)
            await syncRunCoordinator.endRun(syncRunTask.run)
            return .succeeded
        } catch is CancellationError {
            // Not a failure of the mailbox: an expired background task, a sign-out, a
            // superseded run. Health records nothing.
            await syncRunCoordinator.endRun(syncRunTask.run)
            log.info("\(syncType) sync was cancelled")
            uiState.update(isSyncing: false, status: "Sync cancelled")
            return .cancelled
        } catch let error where SyncResourceAbort.isInsufficientStorage(error) {
            // The run rolled back and recorded no per-message failure, so the ledger and the
            // escape-hatch counter are untouched. Only the backoff moves, before `endRun` (see
            // the success arm).
            recordRunStoppedOnFullDisk()
            await syncRunCoordinator.endRun(syncRunTask.run)
            log.error("\(unredacted: syncType) sync stopped: not enough storage", error: error)
            uiState.update(isSyncing: false, status: Self.insufficientStorageStatus)
            return .insufficientStorage
        } catch {
            // Before `endRun`, like the other arms: written after it, a failure of the previous
            // account's last run could land in the next account's health. A run cancelled while
            // its request was in flight fails with `URLError(.cancelled)`, not
            // `CancellationError`, and is recorded no more than the cancellation arm records.
            if !syncRunTask.task.isCancelled && !MailboxHealthPolicy.isCancellation(error) {
                recordRunFailed(error)
            }
            // Before `endRun` too. A failure that names no limit leaves the wait as it was.
            if let limit = SyncRateLimitBackoff.limit(namedBy: error) {
                recordRunLimited(retryAfter: limit.retryAfter)
            }
            log.error("\(unredacted: syncType) sync failed", error: error)
            uiState.update(isSyncing: false, status: "Sync failed: \(formatSyncError(error))")
            await syncRunCoordinator.endRun(syncRunTask.run)
            return .failed
        }
    }

    /// A run finished without error. The backoff itself was already reset where the run
    /// reported how much mail it stored (`recordSuccessfulRun(storedMessageCount:)`); the banner
    /// lifts only on the evidence that ends the backoff, so a run with no new mail on a disk still
    /// too full for message bodies leaves it up.
    ///
    /// `wasHeld`: the run returned with its cursor held, which the health neither resets nor
    /// counts (`MailboxHealth.recordHeldRun`).
    func recordRunFinished(wasHeld: Bool = false) {
        if storageBackoff.liftsInsufficientStorageBanner(availableBytes: availableStorageBytes()) {
            setBlockedByInsufficientStorage(false)
        }
        if wasHeld {
            mailboxHealth.recordHeldRun()
        } else {
            mailboxHealth.recordFinishedRun(at: clock.now())
        }
        publishMailboxHealthVerdict()
    }

    /// A run whose cursor was held: it asks for a follow-up with no continuation staged
    /// (`IncrementalSyncResult.needsFollowUp` without `hasDurableContinuation`).
    static func wasHeld(_ result: IncrementalSyncResult) -> Bool {
        result.needsFollowUp && !result.hasDurableContinuation
    }

    /// A started run failed on something other than cancellation or a full disk.
    func recordRunFailed(_ error: Error) {
        mailboxHealth.recordFailedRun(MailboxHealthPolicy.failureClass(of: error), at: clock.now())
        publishMailboxHealthVerdict()
    }

    /// A run finished: one whose slice's fetches ended rate limited opens, or lengthens, the
    /// wait before the next run; one whose fetches ended unlimited ends it, because the limit
    /// has lifted; and a run that fetched no slice leaves it as it was.
    func recordRateLimitOutcome(_ evidence: SyncRateLimitBackoff.Evidence) {
        switch evidence {
        case .limited:
            recordRunLimited(retryAfter: nil)
        case .unlimited:
            rateLimitBackoff.recordUnlimitedRun()
        case .none:
            break
        }
    }

    /// A run Gmail limited: open, or lengthen, the wait before the next run.
    func recordRunLimited(retryAfter: TimeInterval?) {
        rateLimitBackoff.recordLimitedRun(now: clock.now(), retryAfter: retryAfter)
        log.info("Gmail limited the last sync; waiting before the next run")
    }

    /// A started run stopped on a full disk: open, or lengthen, the backoff window.
    func recordRunStoppedOnFullDisk() {
        storageBackoff.recordInsufficientStorage(now: clock.now(), availableBytes: availableStorageBytes())
        setBlockedByInsufficientStorage(true)
        publishMailboxHealthVerdict()
    }

    /// Forgets the previous account's full-disk verdict: the backoff window and the banner.
    /// `AuthSession` calls it inside every account transition, after `beginQuiescence()` has
    /// drained the run boundary, so no run of the previous account can write it afterwards
    /// (`runSyncTask` records before `endRun`, and an in-flight admission refusal checks
    /// `storageStateGeneration`). The disk is no emptier for it: the next run still meets the
    /// admission threshold, and a refusal there raises the banner again for the new account.
    func resetStorageStateForAccountTransition() {
        storageStateGeneration &+= 1
        storageBackoff = SyncStorageBackoff()
        setBlockedByInsufficientStorage(false)
        // The previous account's quota and rate limit are not the next account's.
        rateLimitBackoff = SyncRateLimitBackoff()
        // The previous account's failing runs are not the next account's.
        mailboxHealth = MailboxHealth()
        publishMailboxHealthVerdict()
    }

    /// Publishes `mailboxHealthVerdict` only when the verdict changed.
    private func publishMailboxHealthVerdict() {
        let verdict = MailboxHealthPolicy.verdict(
            for: mailboxHealth,
            isBlockedByInsufficientStorage: isBlockedByInsufficientStorage
        )
        guard mailboxHealthVerdict != verdict else { return }
        mailboxHealthVerdict = verdict
    }

    /// Publishes only a change: `@Published` notifies on every assignment, and the conversation
    /// list observes this engine, so clearing it after every successful run would re-render the
    /// list once a minute for nothing.
    private func setBlockedByInsufficientStorage(_ isBlocked: Bool) {
        guard isBlockedByInsufficientStorage != isBlocked else { return }
        isBlockedByInsufficientStorage = isBlocked
    }

    /// What the storage gate decided for a run about to start.
    private enum StorageAdmission: Equatable {
        case admitted
        /// Refused, and nothing else holds the run boundary, so the refusal is published.
        case refused
        /// Refused while another run or an account transition holds the boundary. Nothing is
        /// published, and the caller answers as if the boundary had refused it.
        case boundaryBusy
    }

    /// Refuses a run the disk cannot hold, before it fetches anything (`SyncStorageBackoff`).
    ///
    /// A refusal while the run boundary is held publishes nothing. The run holding it may be the
    /// very one filling the disk: marking sync as stopped would clear `isSyncing` and raise the
    /// banner under a run still in progress, whose own outcome owns the status. It answers
    /// `.boundaryBusy` instead, which callers report as already in progress, exactly what
    /// `beginRunWithTask` would have said. A caller that queues a request behind the run meets
    /// this gate again once the run ends.
    private func storageAdmission() async -> StorageAdmission {
        let bytes = await Task.detached(priority: .utility) { [availableStorageBytes] in
            availableStorageBytes()
        }.value
        if storageBackoff.admitsRun(now: clock.now(), availableBytes: bytes) {
            return .admitted
        }
        let generation = storageStateGeneration
        guard await !syncRunCoordinator.isBoundaryHeld(),
              generation == storageStateGeneration else {
            log.debug("Not enough storage to sync, but the run boundary is held; not publishing")
            return .boundaryBusy
        }
        log.info("Not enough storage to sync; skipping run")
        setBlockedByInsufficientStorage(true)
        uiState.update(isSyncing: false, status: Self.insufficientStorageStatus)
        return .refused
    }

    /// What the rate-limit wait decided for an incremental run about to start.
    private enum RateLimitAdmission: Equatable {
        case admitted
        /// Refused with the run boundary idle: the caller hears `.skippedRateLimitBackoff`.
        case refused
        /// Refused while another run or an account transition holds the boundary. The caller
        /// hears what the boundary would have said, so a request queued behind it asks again
        /// once it ends, when that run's outcome or the transition's reset may have ended the
        /// wait.
        case boundaryBusy
    }

    /// Refuses a run while the wait after a limited run lasts (`SyncRateLimitBackoff`), before
    /// any request. Publishes nothing: the run Gmail limited has already said so in the status.
    ///
    /// Never `.boundaryBusy` with the boundary idle. `ForegroundSyncCoordinator` answers an
    /// in-progress refusal by waiting for the boundary and asking again, and an idle boundary
    /// does not make it wait, so that refusal would have it ask again without end for as long
    /// as the wait lasts.
    private func rateLimitAdmission() async -> RateLimitAdmission {
        if rateLimitBackoff.admitsRun(now: clock.now()) {
            return .admitted
        }
        if await syncRunCoordinator.isBoundaryHeld() {
            return .boundaryBusy
        }
        // Asked again after the suspension: an account transition's reset can have ended the
        // wait meanwhile.
        if rateLimitBackoff.admitsRun(now: clock.now()) {
            return .admitted
        }
        log.info("Gmail limited a recent sync; skipping run until its wait is over")
        return .refused
    }

    // MARK: - Private Implementation

    private func performInitialSyncInternal() async throws {
        uiState.update(isSyncing: true, progress: 0.0, status: "Starting sync...")

        let result = try await initialSyncOrchestrator.performSync { [weak self] progress, status in
            self?.uiState.update(progress: progress, status: status)
        }

        storageBackoff.recordSuccessfulRun(storedMessageCount: result.messagesProcessed)
        let finalStatus = result.hadWarnings ? "Sync completed with warnings" : "Sync complete"
        uiState.update(isSyncing: false, progress: 1.0, status: finalStatus)

        // Incremental sync already posts this; initial sync must too so
        // launch repairs that drained an empty store get re-armed once the
        // first real data lands.
        NotificationCenter.default.post(name: .syncCompleted, object: nil)

        log.info("Initial sync completed: \(result.messagesProcessed) messages, \(result.conversationCount) conversations in \(String(format: "%.1f", result.duration))s")
    }

    private func performIncrementalSyncInternal(
        historyPageLimit: Int? = nil,
        historyPageSize: Int? = nil,
        allowsExpensiveRecovery: Bool = true,
        allowsDeferrableWork: Bool = true
    ) async throws -> IncrementalSyncResult {
        uiState.update(isSyncing: true, progress: 0.0, status: "Checking for updates...")

        let result = try await incrementalSyncOrchestrator.performSync(
            historyPageLimit: historyPageLimit,
            historyPageSize: historyPageSize,
            allowsExpensiveRecovery: allowsExpensiveRecovery,
            allowsDeferrableWork: allowsDeferrableWork,
            progressHandler: { [weak self] progress, status in
                self?.uiState.update(progress: progress, status: status)
            },
            initialSyncFallback: { [weak self] in
                guard let self else {
                    Log.warning("SyncEngine deallocated during initial sync fallback", category: .sync)
                    throw CancellationError()
                }
                try await self.performInitialSyncInternal()
            }
        )

        storageBackoff.recordSuccessfulRun(storedMessageCount: result.newMessagesCount)
        let finalStatus = result.hadWarnings ? "Sync completed with warnings" : "Sync complete"
        uiState.update(isSyncing: false, progress: 1.0, status: finalStatus)

        log.info("Incremental sync completed: \(result.newMessagesCount) new messages, \(result.labelChangesProcessed) label changes")

        // No attachment is downloaded after a sync: they download when a
        // chat shows them (CLAUDE.md, "A received attachment downloads only when").
        return result
    }

    private enum IncrementalSyncPreparationResult {
        case started(SyncRunTask)
        case alreadyInProgress
        case skippedNoNetwork
        case skippedInsufficientStorage
        case skippedRateLimitBackoff
    }

    /// - Parameter kind: what the run holds the boundary as. The foreground
    ///   entry's is `.foregroundIncremental` and a background task's is
    ///   `.background`; it has no default, so each entry says which it is.
    private func prepareIncrementalSync(
        kind: SyncRunKind,
        resultRecorder: IncrementalSyncResultRecorder? = nil,
        historyPageLimit: Int? = nil,
        historyPageSize: Int? = nil,
        allowsExpensiveRecovery: Bool = true,
        allowsDeferrableWork: Bool = true
    ) async -> IncrementalSyncPreparationResult {
        // Ahead of the network check: when both refuse, the full disk is what the user can fix.
        switch await storageAdmission() {
        case .admitted:
            break
        case .refused:
            return .skippedInsufficientStorage
        case .boundaryBusy:
            return .alreadyInProgress
        }
        switch await rateLimitAdmission() {
        case .admitted:
            break
        case .refused:
            return .skippedRateLimitBackoff
        case .boundaryBusy:
            return .alreadyInProgress
        }
        // Only a path known to be unsatisfied. The read session waits for
        // connectivity itself, so a run started offline would hold the
        // exclusive boundary for minutes; a path that requires a connection,
        // or has not been reported yet, is tried.
        guard networkMonitor.isPathUsable else {
            log.info("Network not available, skipping sync")
            uiState.update(isSyncing: false, status: "Network unavailable")
            return .skippedNoNetwork
        }

        let syncRunTask = await syncRunCoordinator.beginRunWithTask(kind: kind) {
            Task { [weak self] in
                guard let self else {
                    // This can happen if app is backgrounded/terminated during incremental sync setup
                    Log.warning("SyncEngine deallocated during incremental sync setup - sync will not complete", category: .sync)
                    throw CancellationError()
                }
                let result = try await self.performIncrementalSyncInternal(
                    historyPageLimit: historyPageLimit,
                    historyPageSize: historyPageSize,
                    allowsExpensiveRecovery: allowsExpensiveRecovery,
                    allowsDeferrableWork: allowsDeferrableWork
                )
                if let resultRecorder {
                    await resultRecorder.record(result)
                }
            }
        }

        guard let syncRunTask else {
            return .alreadyInProgress
        }

        return .started(syncRunTask)
    }

    // MARK: - Error Formatting

    private func formatSyncError(_ error: Error) -> String {
        if let apiError = error as? APIError {
            switch apiError {
            case .historyIdExpired:
                return "History expired, re-syncing..."
            case .authenticationError:
                return "Authentication failed"
            case .rateLimited:
                return "Rate limited, please try again later"
            case .quotaExhausted:
                return "Gmail quota reached, will retry later"
            case .timeout:
                return "Request timed out"
            case .networkError(let underlying):
                return "Network error: \(underlying.localizedDescription)"
            case .serverError(let code):
                return "Server error: \(code)"
            default:
                return apiError.localizedDescription
            }
        } else if let urlError = error as? URLError {
            switch urlError.code {
            case .unsupportedURL:
                return "Invalid URL configuration"
            case .notConnectedToInternet:
                return "No internet connection"
            case .timedOut:
                return "Request timed out"
            case .networkConnectionLost:
                return "Network connection lost"
            default:
                return "Network error: \(urlError.localizedDescription)"
            }
        }
        return error.localizedDescription
    }
}
