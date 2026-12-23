import Foundation
import CoreData

// MARK: - Pending Actions Manager

private enum PendingActionProcessingOutcome: Equatable {
    case completed
    case authenticationError
    case credentialsRevoked
    case quotaExhausted
    case transientFailure(retryAfter: TimeInterval?, abandonedHead: Bool, rowID: NSManagedObjectID)
    case offline
    case cancelled
    case skipped
}

private struct PendingActionProcessingResult {
    let outcome: PendingActionProcessingOutcome
    let retryStateGeneration: UInt64
}

struct PendingActionLifecycleHooks: Sendable {
    var scheduledProcessingDidWaitForRun: (@Sendable () async -> Void)? = nil
    var scheduledProcessingWillCreateInitialContext: (@Sendable () async -> Void)? = nil
    var scheduledProcessingDidReleaseRun: (@Sendable () async -> Void)? = nil
    var retryMutationDidResetAction: (@Sendable (SyncRun) async -> Void)? = nil
    var localModificationClearDidStageChanges: (@Sendable () async -> Void)? = nil
    /// Called inside the recovery's `perform`, just before its save of the interrupted rows it
    /// reset; a throw makes the recovery fail (`recoverStuckProcessingActions(within:)`).
    var processingRecoveryWillSave: (@Sendable () throws -> Void)? = nil
}

/// Manages a persistent queue of pending actions that need to be synced to Gmail.
/// Actions are stored in CoreData and processed when network is available.
///
/// The implementation is split across multiple files:
/// - `PendingActionsManagerProtocol.swift`: Protocol definition
/// - `PendingActionProcessor.swift`: Action execution and retry logic
/// - `PendingActionQueries.swift`: Query methods (count, hasPending, abandoned rows)
/// - `PendingActionOversizedBatchRequeue.swift`: One-shot requeue of archive
///   and spam rows abandoned by the unchunked batchModify
///
/// Dependencies:
/// - NetworkMonitor: Handles connectivity detection
/// - ActionExecutor: Handles action execution against Gmail API
/// - PendingActionsManager: Coordinates queuing and processing
actor PendingActionsManager: PendingActionsManagerProtocol {
    static let shared = PendingActionsManager()

    // MARK: - Dependencies (internal for extensions)

    let coreDataStack: CoreDataStack
    let actionExecutor: ActionExecutorProtocol
    let networkMonitor: NetworkMonitorProtocol
    /// Sync's path (`NetworkMonitorService`), which a background task's drain asks before it
    /// sends anything. `networkMonitor` is started only by the first scheduled run
    /// (`ensureInitialized`), which the drain never makes, and reads connected until then.
    let syncPathIsUsable: @Sendable () -> Bool
    /// The clock a background task's drain measures its time limit on.
    let monotonicNow: @Sendable () -> ContinuousClock.Instant
    let syncRunCoordinator: SyncRunCoordinator
    let lifecycleHooks: PendingActionLifecycleHooks
    /// Holds one-shot repair latches. Tests inject an isolated suite.
    let oneShotRepairDefaults: UserDefaults
    private let authenticationRetryBaseDelay: TimeInterval
    private let authenticationRetryMaximumDelay: TimeInterval
    private let authenticationRetrySleeper: @Sendable (TimeInterval) async -> Bool
    private let quotaRetryBaseDelay: TimeInterval
    private let quotaRetryMaximumDelay: TimeInterval
    private let quotaRetrySleeper: @Sendable (TimeInterval) async -> Bool
    private let transientRetryBaseDelay: TimeInterval
    private let transientRetryMaximumDelay: TimeInterval
    private let transientRetrySleeper: @Sendable (TimeInterval) async -> Bool

    // MARK: - Configuration (internal for extensions)

    /// A row's retry budget. A transient failure spends one unit per run, and
    /// the runs are spaced by the transient timer (60 s doubling to 15 min),
    /// so a head that keeps failing is abandoned after five attempts over
    /// about 15 minutes, no longer five bursts of three requests in 45 s.
    let maxRetries = 5

    // MARK: - State

    private var isProcessing = false
    private var isInitialized = false
    private var pendingProcessTask: Task<Void, Never>?
    private var authenticationRetryTask: Task<Void, Never>?
    private var authenticationRetryTaskID: UUID?
    private var authenticationRetryAttempt = 0
    private var quotaRetryTask: Task<Void, Never>?
    private var quotaRetryTaskID: UUID?
    private var quotaRetryAttempt = 0
    private var transientRetryTask: Task<Void, Never>?
    private var transientRetryTaskID: UUID?
    private var transientRetryAttempt = 0
    /// The row whose failures `transientRetryAttempt` counts.
    private var transientRetryRowID: NSManagedObjectID?
    /// When the armed transient wait is over by the wall clock. The sleep
    /// behind the timer may not advance while the device sleeps, so a gate
    /// whose deadline has passed opens without waiting for it
    /// (`transientRetryGateIsClosed`).
    private var transientRetryDeadline: Date?
    private var activeProcessingOutcome: PendingActionProcessingOutcome = .completed
    private var processingWasRequested = false
    /// Parked-queue latch for revoked credentials. Released ONLY by
    /// authenticationDidRecover() — deliberately not by
    /// resetRetryStateForAccountTransition(), because a transition reset runs
    /// before the replacement session proves its credentials work. Any new
    /// AuthSession path that publishes an authenticated session must call the
    /// recovery hook, or the queue stays parked until process restart.
    private var isWaitingForCredentialRecovery = false
    private var retryStateGeneration: UInt64 = 0
    private var hasUnconsumedTransitionReset = false

    // MARK: - Initialization

    /// Production initializer
    private init() {
        self.coreDataStack = CoreDataStack.shared
        self.actionExecutor = GmailActionExecutor()
        self.networkMonitor = AppNetworkMonitor.shared
        self.syncPathIsUsable = { NetworkMonitorService.shared.isPathUsable }
        self.monotonicNow = { ContinuousClock.now }
        self.syncRunCoordinator = .shared
        self.lifecycleHooks = PendingActionLifecycleHooks()
        self.oneShotRepairDefaults = .standard
        self.authenticationRetryBaseDelay = 30
        self.authenticationRetryMaximumDelay = 5 * 60
        self.authenticationRetrySleeper = { delay in
            await Task.sleepUnlessCancelled(
                nanoseconds: UInt64(delay * 1_000_000_000)
            )
        }
        self.quotaRetryBaseDelay = 15 * 60
        self.quotaRetryMaximumDelay = 60 * 60
        self.quotaRetrySleeper = { delay in
            await Task.sleepUnlessCancelled(
                nanoseconds: UInt64(delay * 1_000_000_000)
            )
        }
        self.transientRetryBaseDelay = Self.defaultTransientRetryBaseDelay
        self.transientRetryMaximumDelay = Self.defaultTransientRetryMaximumDelay
        self.transientRetrySleeper = { delay in
            await Task.sleepUnlessCancelled(
                nanoseconds: UInt64(delay * 1_000_000_000)
            )
        }
    }

    /// The transient timer's first wait, doubling per consecutive transient
    /// run up to `defaultTransientRetryMaximumDelay`. With `maxRetries` 5 a
    /// head that keeps failing is tried at about 0, 1, 3, 7 and 15 minutes.
    static let defaultTransientRetryBaseDelay: TimeInterval = 60
    static let defaultTransientRetryMaximumDelay: TimeInterval = 15 * 60

    /// Testable initializer with dependency injection
    init(
        coreDataStack: CoreDataStack,
        actionExecutor: ActionExecutorProtocol = GmailActionExecutor(),
        networkMonitor: NetworkMonitorProtocol = AppNetworkMonitor.shared,
        syncPathIsUsable: @escaping @Sendable () -> Bool = { NetworkMonitorService.shared.isPathUsable },
        monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        syncRunCoordinator: SyncRunCoordinator = .shared,
        lifecycleHooks: PendingActionLifecycleHooks = PendingActionLifecycleHooks(),
        oneShotRepairDefaults: UserDefaults = .standard,
        authenticationRetryBaseDelay: TimeInterval = 30,
        authenticationRetryMaximumDelay: TimeInterval = 5 * 60,
        authenticationRetrySleeper: @escaping @Sendable (TimeInterval) async -> Bool = { delay in
            await Task.sleepUnlessCancelled(
                nanoseconds: UInt64(delay * 1_000_000_000)
            )
        },
        quotaRetryBaseDelay: TimeInterval = 15 * 60,
        quotaRetryMaximumDelay: TimeInterval = 60 * 60,
        quotaRetrySleeper: @escaping @Sendable (TimeInterval) async -> Bool = { delay in
            await Task.sleepUnlessCancelled(
                nanoseconds: UInt64(delay * 1_000_000_000)
            )
        },
        transientRetryBaseDelay: TimeInterval = PendingActionsManager.defaultTransientRetryBaseDelay,
        transientRetryMaximumDelay: TimeInterval = PendingActionsManager.defaultTransientRetryMaximumDelay,
        transientRetrySleeper: @escaping @Sendable (TimeInterval) async -> Bool = { delay in
            await Task.sleepUnlessCancelled(
                nanoseconds: UInt64(delay * 1_000_000_000)
            )
        }
    ) {
        self.coreDataStack = coreDataStack
        self.actionExecutor = actionExecutor
        self.networkMonitor = networkMonitor
        self.syncPathIsUsable = syncPathIsUsable
        self.monotonicNow = monotonicNow
        self.syncRunCoordinator = syncRunCoordinator
        self.lifecycleHooks = lifecycleHooks
        self.oneShotRepairDefaults = oneShotRepairDefaults
        self.authenticationRetryBaseDelay = authenticationRetryBaseDelay
        self.authenticationRetryMaximumDelay = authenticationRetryMaximumDelay
        self.authenticationRetrySleeper = authenticationRetrySleeper
        self.quotaRetryBaseDelay = quotaRetryBaseDelay
        self.quotaRetryMaximumDelay = quotaRetryMaximumDelay
        self.quotaRetrySleeper = quotaRetrySleeper
        self.transientRetryBaseDelay = transientRetryBaseDelay
        self.transientRetryMaximumDelay = transientRetryMaximumDelay
        self.transientRetrySleeper = transientRetrySleeper
    }

    /// Makes a task of the queue's own (a scheduled run, a retry's wait, the first use's
    /// recovery) with no request attempt limit (`GmailRequestAttemptLimit`). An unstructured
    /// task inherits its creator's task-locals, so one started from inside a background drain's
    /// scope (an enqueue awaited there, an outcome that arms a wait) would otherwise make one
    /// attempt per request for the foreground's run: safe, with fewer retries, but not what
    /// that run is (background-energy#3 review).
    @discardableResult
    private nonisolated static func withoutAttemptLimit<T>(_ makeTask: () -> T) -> T {
        GmailRequestAttemptLimit.$current.withValue(nil, operation: makeTask)
    }

    /// Sets up network monitoring on first use
    private func ensureInitialized() {
        guard !isInitialized else { return }
        isInitialized = true

        Self.withoutAttemptLimit {
            Task { [weak self] in
                await self?.recoverStuckProcessingActions()
                await self?.requeueRecentOversizedBatchActionsIfNeeded()
            }
        }

        networkMonitor.onConnectivityChange = { [weak self] isConnected in
            guard isConnected else { return }
            Self.withoutAttemptLimit {
                Task { [weak self] in
                    await self?.scheduleProcessing()
                }
            }
        }
        networkMonitor.start()
    }

    /// Schedules processing with deduplication to prevent multiple concurrent processing tasks
    /// during network flaps (rapid connect/disconnect cycles)
    private func scheduleProcessing() {
        // A closed gate keeps the signal and starts nothing: enqueues are
        // already durable, and the gate's own wake-up (or the run in flight)
        // reads `processingWasRequested`.
        guard closedProcessingGate(retiringAnExpiredTransientWait: true) == nil else {
            processingWasRequested = true
            return
        }

        processingWasRequested = false
        pendingProcessTask = Self.withoutAttemptLimit {
            Task { [weak self] in
                guard let self = self else { return }
                let result = await self.processAllPendingActionsWithOutcome()
                await self.clearPendingTask(after: result)
            }
        }
    }

    private func clearPendingTask(after result: PendingActionProcessingResult) async {
        let outcome = currentOutcome(for: result)
        // Account-wide failures leave the row pending intentionally. Transient
        // authentication and quota failures retain concurrent enqueue signals
        // behind bounded wake-ups. Revoked credentials wait for successful
        // interactive authentication. A run cancelled by account teardown is
        // different: autonomous processing carries no old-account identifiers,
        // so it may wait through teardown and scan the current store under a
        // fresh run afterward.
        switch outcome {
        case .authenticationError:
            pendingProcessTask = nil
            resetQuotaRetryBackoff()
            resetTransientRetryBackoff()
            scheduleAuthenticationRetry()
            return
        case .credentialsRevoked:
            pendingProcessTask = nil
            isWaitingForCredentialRecovery = true
            resetAuthenticationRetryBackoff()
            resetQuotaRetryBackoff()
            resetTransientRetryBackoff()
            return
        case .quotaExhausted:
            pendingProcessTask = nil
            resetAuthenticationRetryBackoff()
            resetTransientRetryBackoff()
            scheduleQuotaRetry()
            return
        case .transientFailure(let retryAfter, let abandonedHead, let rowID):
            pendingProcessTask = nil
            scheduleTransientRetry(retryAfter: retryAfter, abandonedHead: abandonedHead, rowID: rowID)
            return
        case .offline:
            // The next connectivity edge resumes the queue; an enqueue or a
            // foreground start meanwhile runs it if the path is back.
            pendingProcessTask = nil
            _ = scheduleRequestedFollowUpIfNeeded()
            return
        case .skipped:
            pendingProcessTask = nil
            _ = scheduleRequestedFollowUpIfNeeded()
            return
        case .completed:
            resetAuthenticationRetryBackoff()
            resetQuotaRetryBackoff()
            resetTransientRetryBackoff()
        case .cancelled:
            break
        }
        guard networkMonitor.isConnected else {
            pendingProcessTask = nil
            processingWasRequested = false
            return
        }
        guard let syncRun = await acquirePendingActionRun() else {
            pendingProcessTask = nil
            processingWasRequested = false
            return
        }
        let hasActionsNeedingProcessing = await hasActionsNeedingProcessing(
            within: syncRun
        )
        await syncRunCoordinator.endRun(syncRun)

        pendingProcessTask = nil
        guard hasActionsNeedingProcessing || processingWasRequested else { return }
        scheduleProcessing()
    }

    @discardableResult
    private func scheduleRequestedFollowUpIfNeeded() -> Bool {
        guard processingWasRequested else { return false }
        processingWasRequested = false
        guard networkMonitor.isConnected else { return false }
        scheduleProcessing()
        return true
    }

    private func scheduleAuthenticationRetry() {
        // Start the delay even if connectivity dropped while the failed run
        // was finishing. Reconnects before expiry remain behind this gate.
        guard authenticationRetryTask == nil else { return }
        guard !isWaitingForCredentialRecovery else { return }

        let delay = Self.authenticationRetryDelay(
            forAttempt: authenticationRetryAttempt,
            baseDelay: authenticationRetryBaseDelay,
            maximumDelay: authenticationRetryMaximumDelay
        )
        authenticationRetryAttempt = min(authenticationRetryAttempt + 1, 63)

        let taskID = UUID()
        let sleeper = authenticationRetrySleeper
        authenticationRetryTaskID = taskID
        authenticationRetryTask = Self.withoutAttemptLimit {
            Task { [weak self] in
                guard await sleeper(delay) else { return }
                await self?.authenticationRetryDelayElapsed(taskID: taskID)
            }
        }

        Log.info("Scheduled pending-action authentication retry in \(delay) seconds", category: .sync)
    }

    private func authenticationRetryDelayElapsed(taskID: UUID) {
        guard authenticationRetryTaskID == taskID else { return }
        authenticationRetryTask = nil
        authenticationRetryTaskID = nil
        guard networkMonitor.isConnected else { return }
        scheduleProcessing()
    }

    private func cancelAuthenticationRetryTask() {
        authenticationRetryTask?.cancel()
        authenticationRetryTask = nil
        authenticationRetryTaskID = nil
    }

    private func resetAuthenticationRetryBackoff() {
        cancelAuthenticationRetryTask()
        authenticationRetryAttempt = 0
    }

    private func scheduleQuotaRetry() {
        // Start the quota delay even if connectivity dropped while the failed
        // run was finishing. A reconnect before expiry must remain gated; if
        // the delay expires offline, processing can resume on the next
        // connectivity callback.
        guard quotaRetryTask == nil else { return }

        let delay = Self.quotaRetryDelay(
            forAttempt: quotaRetryAttempt,
            baseDelay: quotaRetryBaseDelay,
            maximumDelay: quotaRetryMaximumDelay
        )
        quotaRetryAttempt = min(quotaRetryAttempt + 1, 63)

        let taskID = UUID()
        let sleeper = quotaRetrySleeper
        quotaRetryTaskID = taskID
        quotaRetryTask = Self.withoutAttemptLimit {
            Task { [weak self] in
                guard await sleeper(delay) else { return }
                await self?.quotaRetryDelayElapsed(taskID: taskID)
            }
        }

        Log.info("Scheduled pending-action quota retry in \(delay) seconds", category: .sync)
    }

    private func quotaRetryDelayElapsed(taskID: UUID) {
        guard quotaRetryTaskID == taskID else { return }
        quotaRetryTask = nil
        quotaRetryTaskID = nil
        guard networkMonitor.isConnected else { return }
        scheduleProcessing()
    }

    private func cancelQuotaRetryTask() {
        quotaRetryTask?.cancel()
        quotaRetryTask = nil
        quotaRetryTaskID = nil
    }

    private func resetQuotaRetryBackoff() {
        cancelQuotaRetryTask()
        quotaRetryAttempt = 0
    }

    /// Arms the queue head's backoff after a transient failure: the base delay
    /// doubling per consecutive transient run, at least Gmail's Retry-After.
    /// The doubling belongs to one row: it restarts when this run abandoned
    /// the head, or when the row that failed is not the one that failed last
    /// (the head before it succeeded or was abandoned), so a new head owes
    /// nothing to the old one's failures.
    private func scheduleTransientRetry(
        retryAfter: TimeInterval?,
        abandonedHead: Bool,
        rowID: NSManagedObjectID
    ) {
        guard transientRetryTask == nil else { return }
        if abandonedHead || rowID != transientRetryRowID {
            transientRetryAttempt = 0
        }
        transientRetryRowID = abandonedHead ? nil : rowID

        let backoff = Self.transientRetryDelay(
            forAttempt: transientRetryAttempt,
            baseDelay: transientRetryBaseDelay,
            maximumDelay: transientRetryMaximumDelay
        )
        let delay = max(backoff, retryAfter ?? 0)
        transientRetryAttempt = min(transientRetryAttempt + 1, 63)

        let taskID = UUID()
        let sleeper = transientRetrySleeper
        transientRetryTaskID = taskID
        transientRetryDeadline = Date().addingTimeInterval(delay)
        transientRetryTask = Self.withoutAttemptLimit {
            Task { [weak self] in
                guard await sleeper(delay) else { return }
                await self?.transientRetryDelayElapsed(taskID: taskID)
            }
        }

        Log.info("Scheduled pending-action retry after a transient failure in \(delay) seconds", category: .sync)
    }

    private func transientRetryDelayElapsed(taskID: UUID) {
        guard transientRetryTaskID == taskID else { return }
        transientRetryTask = nil
        transientRetryTaskID = nil
        transientRetryDeadline = nil
        // Offline at expiry: the next connectivity edge resumes the queue.
        guard networkMonitor.isConnected else { return }
        scheduleProcessing()
    }

    private func cancelTransientRetryTask() {
        transientRetryTask?.cancel()
        transientRetryTask = nil
        transientRetryTaskID = nil
        transientRetryDeadline = nil
    }

    /// What holds the queue: a run starts only where `closedProcessingGate` answers nil.
    private enum ProcessingGate {
        /// Revoked credentials need an interactive sign-in, so autonomous scans stay parked
        /// while new enqueues remain durable.
        case credentialRecovery
        /// A transient authentication failure has its own bounded wake-up. An enqueue must
        /// not turn that delay into a hot loop.
        case authenticationWait
        /// Quota exhaustion gates every automatic request until its bounded retry expires.
        /// The timer is neither cancelled nor bypassed.
        case quotaWait
        /// A transient failure's wait is the queue head's backoff. An enqueue or a
        /// connectivity edge during it is remembered, not run: the head goes first (strict
        /// FIFO) and would only spend its budget faster.
        case transientWait
        /// A run of this process is scheduled or in flight. Duplicate work is coalesced
        /// without discarding the signal: an enqueue may land after a run releases the sync
        /// boundary but before its quota outcome clears `pendingProcessTask`.
        case runInFlight
    }

    /// The gate that holds the queue now, or nil where a run may start. The one definition
    /// of "may a run start": `scheduleProcessing`, `processAllPendingActions` and
    /// `drainForBackgroundTask` each wrote these five tests out, and a gate added to two of
    /// them and not the third would let that entry past a backoff. A new gate is a case of
    /// `ProcessingGate` and a line here.
    ///
    /// The tests run in this order and stop at the first that holds, so the transient wait is
    /// read (and, for the first two entries, an expired timer retired) only where the three
    /// before it are open, as it was when each entry wrote them out.
    ///
    /// - Parameter retiringAnExpiredTransientWait: true for the scheduled and direct entries,
    ///   which read the wait through `transientRetryGateIsClosed` and so cancel a timer whose
    ///   deadline has passed. False for the background drain, which must not
    ///   (`transientRetryWaitIsPending`): a drain that retired the timer and then sent nothing
    ///   left the head to the next foreground trigger.
    private func closedProcessingGate(retiringAnExpiredTransientWait: Bool) -> ProcessingGate? {
        if isWaitingForCredentialRecovery { return .credentialRecovery }
        if authenticationRetryTask != nil { return .authenticationWait }
        if quotaRetryTask != nil { return .quotaWait }
        let transientWaitHolds = retiringAnExpiredTransientWait
            ? transientRetryGateIsClosed()
            : transientRetryWaitIsPending()
        if transientWaitHolds { return .transientWait }
        if pendingProcessTask != nil || isProcessing { return .runInFlight }
        return nil
    }

    /// The transient wait as `transientRetryGateIsClosed` reads it, without retiring a timer
    /// whose deadline has passed: a background drain that retired it and then sent nothing
    /// (the boundary busy, the path down) left the head to the next foreground trigger. The
    /// timer's own wake-up resumes the queue.
    private func transientRetryWaitIsPending(now: Date = Date()) -> Bool {
        guard transientRetryTask != nil else { return false }
        if let deadline = transientRetryDeadline, now >= deadline {
            return false
        }
        return true
    }

    /// Whether the transient wait still holds the queue. A wait whose
    /// wall-clock deadline has passed is over even if its sleep has not
    /// returned (the device slept), and is cancelled here.
    private func transientRetryGateIsClosed(now: Date = Date()) -> Bool {
        guard transientRetryTask != nil else { return false }
        if let deadline = transientRetryDeadline, now >= deadline {
            cancelTransientRetryTask()
            return false
        }
        return true
    }

    /// Also the banner's Retry (`retryAbandonedAction`, `retryAllAbandonedActions`):
    /// the user asked for the queue now, so the head's backoff is not theirs.
    func resetTransientRetryBackoff() {
        cancelTransientRetryTask()
        transientRetryAttempt = 0
        transientRetryRowID = nil
    }

    /// Retires delayed retries owned by the account being torn down. The
    /// manager is process-wide, so carrying attempt counters into the next
    /// authenticated account could delay unrelated work.
    func resetRetryStateForAccountTransition() {
        retryStateGeneration &+= 1
        hasUnconsumedTransitionReset = true
        resetAuthenticationRetryBackoff()
        resetQuotaRetryBackoff()
        resetTransientRetryBackoff()
    }

    /// Releases a revoked-credential gate only after authentication has
    /// actually succeeded. A canceled sign-in must leave the queue parked.
    func authenticationDidRecover() {
        // Rescan only when the queue was parked, backing off, or mid-run.
        // This hook fires on EVERY successful restore (both
        // publishAuthenticatedSession sites), so an unconditional rescan
        // would race a cold BGTask launch: the rescan wins the pendingActions
        // run, the background mailbox sync returns .blocked, and the BGTask
        // slot burns on setTaskCompleted(success: false). The
        // pendingProcessTask disjunct is load-bearing for the inverse race —
        // a recovery landing after a run released its lease but before its
        // (about-to-be-neutralized) revoked verdict is applied has no parked
        // state to observe yet, and the neutralized .skipped arm only
        // reschedules if something requested processing meanwhile.
        let hadParkedWork = isWaitingForCredentialRecovery
            || authenticationRetryTask != nil
            || authenticationRetryAttempt > 0
            || pendingProcessTask != nil
        if hasUnconsumedTransitionReset {
            // The transition reset already invalidated every old-account
            // outcome. Do not invalidate a replacement-account run that was
            // admitted after quiescence ended but before publication finished.
            hasUnconsumedTransitionReset = false
        } else {
            // Keep the standalone API safe for a recovery that races a run's
            // post-release outcome bookkeeping.
            retryStateGeneration &+= 1
        }
        isWaitingForCredentialRecovery = false
        resetAuthenticationRetryBackoff()
        guard hadParkedWork, networkMonitor.isConnected else { return }
        scheduleProcessing()
    }

    private func currentOutcome(
        for result: PendingActionProcessingResult
    ) -> PendingActionProcessingOutcome {
        guard result.retryStateGeneration != retryStateGeneration else {
            return result.outcome
        }

        // A successful authentication or account transition can interleave
        // after a run releases its coordinator lease but before the scheduled
        // task applies that run's result. Never let an old account-wide
        // failure recreate a gate that the newer session already retired —
        // and never let a stale .completed reset the CURRENT account's
        // bounded retry timers (its arm resets both backoffs and returns
        // without rescheduling).
        switch result.outcome {
        case .authenticationError, .credentialsRevoked, .quotaExhausted, .transientFailure, .completed:
            return .skipped
        case .cancelled, .skipped, .offline:
            return result.outcome
        }
    }

    nonisolated static func authenticationRetryDelay(
        forAttempt attempt: Int,
        baseDelay: TimeInterval,
        maximumDelay: TimeInterval
    ) -> TimeInterval {
        retryDelay(
            forAttempt: attempt,
            baseDelay: baseDelay,
            maximumDelay: maximumDelay
        )
    }

    nonisolated static func transientRetryDelay(
        forAttempt attempt: Int,
        baseDelay: TimeInterval,
        maximumDelay: TimeInterval
    ) -> TimeInterval {
        retryDelay(
            forAttempt: attempt,
            baseDelay: baseDelay,
            maximumDelay: maximumDelay
        )
    }

    nonisolated static func quotaRetryDelay(
        forAttempt attempt: Int,
        baseDelay: TimeInterval,
        maximumDelay: TimeInterval
    ) -> TimeInterval {
        retryDelay(
            forAttempt: attempt,
            baseDelay: baseDelay,
            maximumDelay: maximumDelay
        )
    }

    private nonisolated static func retryDelay(
        forAttempt attempt: Int,
        baseDelay: TimeInterval,
        maximumDelay: TimeInterval
    ) -> TimeInterval {
        guard baseDelay > 0, maximumDelay > 0 else { return 0 }
        let exponent = min(max(attempt, 0), 63)
        return min(baseDelay * pow(2, Double(exponent)), maximumDelay)
    }

    /// Waits for automatic processing and any follow-up cycle to settle.
    /// Primarily useful for deterministic lifecycle tests.
    func waitUntilScheduledProcessingIsIdle() async {
        while let pendingProcessTask {
            await pendingProcessTask.value
        }
    }

    func acquirePendingActionRun() async -> SyncRun? {
        while !Task.isCancelled {
            if let syncRun = await syncRunCoordinator.beginRun(kind: .pendingActions) {
                return syncRun
            }

            Log.debug("Pending action processing waiting for the account boundary", category: .sync)
            await syncRunCoordinator.waitUntilIdle()
        }

        return nil
    }

    private func acquirePendingActionRunTask() async -> SyncRunTask? {
        while !Task.isCancelled {
            if let syncRunTask = await syncRunCoordinator.beginRunWithTask(
                kind: .pendingActions,
                taskBuilder: { [weak self] syncRun in
                    Self.withoutAttemptLimit {
                        Task<Void, Error> {
                            guard let self else { return }
                            await self.performPendingActionRun(within: syncRun)
                        }
                    }
                }
            ) {
                return syncRunTask
            }

            Log.debug("Pending action processing waiting for the account boundary", category: .sync)
            await lifecycleHooks.scheduledProcessingDidWaitForRun?()
            await syncRunCoordinator.waitUntilIdle()
        }

        return nil
    }

    public func stopMonitoring() {
        networkMonitor.stop()
        cancelAuthenticationRetryTask()
        cancelQuotaRetryTask()
        cancelTransientRetryTask()
        isInitialized = false
    }

    // MARK: - Queue Actions

    /// The only enqueue. The caller committed the row in its own save, with
    /// the change it describes (`PendingActionEnqueue`), so there is nothing
    /// to insert or save here, and a refusal below leaves the row queued: it
    /// only does not start processing for a caller that no longer owns its
    /// run.
    ///
    /// The caller holds an account-work lease, and inside `MessageActions` a
    /// conversation's turn, so nothing here may wait for the exclusive run
    /// (`acquireRun`, `beginRun`, `waitUntilIdle`): processing is scheduled
    /// and takes the run in its own task. The acquiring enqueues that did
    /// take it, `queueAction(type:messageId:payload:)` and its conversation
    /// counterpart, inserted the row in a view-context save of their own;
    /// nothing in the app called them once the row moved into the change's
    /// save, and they were removed on 2026-11-29 (architecture review 2026-11,
    /// concurrency-model#3).
    func queueAction(
        _ action: PendingActionEnqueue.StagedMessageAction,
        within syncRun: SyncRun
    ) async {
        ensureInitialized()

        guard await syncRunCoordinator.isActiveRun(syncRun) else {
            Log.error("Not scheduling a committed pending action without its active account-work run", category: .sync)
            return
        }

        scheduleProcessingAfterEnqueue()
    }

    /// See `queueAction(_:within:)`: the row is already committed.
    func queueConversationAction(
        _ action: PendingActionEnqueue.StagedConversationAction,
        within syncRun: SyncRun
    ) async {
        ensureInitialized()

        guard await syncRunCoordinator.isActiveRun(syncRun) else {
            Log.error("Not scheduling a committed conversation action without its active account-work run", category: .sync)
            return
        }

        Log.info("Queued \(action.type.rawValue) for \(action.messageIds.count) messages", category: .sync)
        scheduleProcessingAfterEnqueue()
    }

    /// Processing is scheduled, never run here: the caller returns as soon as
    /// its row is durable, and the scheduled task takes the exclusive run on
    /// its own. Both callers have a committed row, so there is no failed
    /// save to skip, as there was for the removed enqueues.
    private func scheduleProcessingAfterEnqueue() {
        if networkMonitor.isConnected {
            scheduleProcessing()
        }
    }

    // MARK: - Process Actions

    public func processAllPendingActions() async {
        // A direct request observes every gate an enqueue does
        // (`closedProcessingGate`), so a caller cannot bypass a bounded
        // backoff with an immediate rescan: every foreground start makes one,
        // and one can race a quota-failed scheduled run. Its signal is kept
        // for the gate's own wake-up.
        guard closedProcessingGate(retiringAnExpiredTransientWait: true) == nil else {
            processingWasRequested = true
            return
        }
        let result = await processAllPendingActionsWithOutcome()
        let outcome = currentOutcome(for: result)
        switch outcome {
        case .authenticationError:
            resetQuotaRetryBackoff()
            resetTransientRetryBackoff()
            scheduleAuthenticationRetry()
        case .credentialsRevoked:
            isWaitingForCredentialRecovery = true
            resetAuthenticationRetryBackoff()
            resetQuotaRetryBackoff()
            resetTransientRetryBackoff()
        case .quotaExhausted:
            resetAuthenticationRetryBackoff()
            resetTransientRetryBackoff()
            scheduleQuotaRetry()
        case .transientFailure(let retryAfter, let abandonedHead, let rowID):
            scheduleTransientRetry(retryAfter: retryAfter, abandonedHead: abandonedHead, rowID: rowID)
        case .offline:
            // A reconnect that landed during the run was refused by
            // `isProcessing` and only left the request flag.
            _ = scheduleRequestedFollowUpIfNeeded()
        case .completed:
            resetAuthenticationRetryBackoff()
            resetQuotaRetryBackoff()
            resetTransientRetryBackoff()
            _ = scheduleRequestedFollowUpIfNeeded()
        case .cancelled, .skipped:
            _ = scheduleRequestedFollowUpIfNeeded()
        }
    }

    /// A background task's drain of the queue (architecture review 2026-11, background-energy#3
    /// step 2; Kevin, 2026-11-30): sends at most `limit` actions, oldest first, within
    /// `timeLimit`, so Gmail and the user's other devices see an action queued offline or cut
    /// off by suspension at the next background wake rather than the next time the app is
    /// opened. `BackgroundSyncManager` calls it after its session check and before its sync,
    /// journals what it answers, and changes nothing else for it.
    ///
    /// Six things fail silently.
    /// - It never calls `ensureInitialized()`: that starts the network monitor and an
    ///   unstructured recovery task, which takes the exclusive run and leaves the background
    ///   sync blocked (the race `authenticationDidRecover`'s parked-work gate prevents). It asks
    ///   sync's path instead (`syncPathIsUsable`), because a request sent offline waits for
    ///   connectivity for the read session's whole timeout.
    /// - It takes the run only if the boundary is free (`beginRunWithTask`, which answers at
    ///   once), never parks for it, and forwards its caller's cancellation (the task's expiry)
    ///   to the run's task, whose request is cancelled with it and whose action is put back
    ///   untouched.
    /// - It sleeps nothing, its own or the client's: every request of its run makes one attempt
    ///   (`GmailRequestAttemptLimit`), so a 429's Retry-After and a 5xx's backoff are not slept
    ///   inside the client, and `timeLimit` ends the run, a request in flight included. A
    ///   retryable failure puts the action back with its budget untouched
    ///   (`transientFailureSpendsBudget: false`) and ends the drain, and an account-scoped one
    ///   does the same as a scheduled run does, arming no retry timer and no park. The next
    ///   foreground run, or the next wake, tries again. A refusal that is not retryable abandons
    ///   the action, as in any run, and the abandoned banner shows it.
    /// - Its recovery sends every interrupted (`processing`) row again first, as a scheduled
    ///   run's does (`recoverStuckProcessingActions(within:)`), and it sends nothing where that
    ///   recovery failed. Its head fetch also stops at a row still `processing`
    ///   (`fetchDrainHead`), a second guard: passing one, the rows behind it went first, so a
    ///   later mark-unread could reach Gmail before the earlier mark-read was sent again.
    /// - It respects every gate a scheduled run does (the credential park, the authentication,
    ///   quota and transient waits) and runs nothing while a run of this process is scheduled
    ///   or in flight. It reads the transient wait without retiring it
    ///   (`transientRetryWaitIsPending`): `transientRetryGateIsClosed` cancels a timer whose
    ///   deadline passed, and a drain that then found the boundary busy or the path down left the
    ///   head to the next foreground trigger. Each drain's result is its own
    ///   (`BackgroundDrainRunRecord`), never the scheduled runs' outcome.
    /// - iOS calls it from its background tasks alone; the Mac's session runs in process and
    ///   drains the queue on every reconnect.
    func drainForBackgroundTask(limit: Int, timeLimit: Duration) async -> BackgroundPendingActionDrainOutcome {
        guard closedProcessingGate(retiringAnExpiredTransientWait: false) == nil else {
            return .gated
        }
        guard syncPathIsUsable() else { return .offline }
        guard !Task.isCancelled else { return .ran(attempted: 0, stop: .cancelled) }

        let deadline = monotonicNow() + timeLimit
        let record = BackgroundDrainRunRecord()
        guard let syncRunTask = await syncRunCoordinator.beginRunWithTask(
            kind: .pendingActions,
            taskBuilder: { [weak self] syncRun in
                Task<Void, Error> {
                    guard let self else { return }
                    await GmailRequestAttemptLimit.$current.withValue(1) {
                        await self.performBackgroundDrainRun(
                            within: syncRun,
                            limit: limit,
                            deadline: deadline,
                            record: record
                        )
                    }
                }
            }
        ) else {
            return .boundaryBusy
        }
        // The time limit ends a request in flight too: the run's task is cancelled and its
        // action put back untouched, as at the task's expiry.
        let deadlineTimer = Task { [runTask = syncRunTask.task] in
            guard (try? await Task.sleep(for: timeLimit)) != nil else { return }
            record.markDeadlineReached()
            runTask.cancel()
        }
        await withTaskCancellationHandler {
            _ = try? await syncRunTask.task.value
        } onCancel: {
            syncRunTask.task.cancel()
        }
        deadlineTimer.cancel()
        await syncRunCoordinator.endRun(syncRunTask.run)
        return .ran(attempted: record.attempted, stop: record.stop)
    }

    /// What one drain's run did, written by the run and read once its task has returned. One
    /// for each drain, so two drains never write one record. `@unchecked Sendable`: `lock`
    /// guards every stored field.
    private final class BackgroundDrainRunRecord: @unchecked Sendable {
        private let lock = NSLock()
        private var _attempted = 0
        private var _stop: BackgroundPendingActionDrainOutcome.Stop?
        private var deadlineReached = false

        var attempted: Int { lock.withLock { _attempted } }

        /// A run the time limit's timer cancelled says so, not "cancelled".
        var stop: BackgroundPendingActionDrainOutcome.Stop? {
            lock.withLock { _stop == .cancelled && deadlineReached ? .deadlineReached : _stop }
        }

        func markDeadlineReached() {
            lock.withLock { deadlineReached = true }
        }

        func finish(attempted: Int, stop: BackgroundPendingActionDrainOutcome.Stop?) {
            lock.withLock {
                _attempted = attempted
                _stop = stop
            }
        }
    }

    /// The drain's run: the scheduled run's steps (the stale-processing recovery, then the
    /// oldest action first), bounded by `limit` and `deadline`, spending no budget on a
    /// retryable failure, and stopping at a head still `processing`.
    private func performBackgroundDrainRun(
        within syncRun: SyncRun,
        limit: Int,
        deadline: ContinuousClock.Instant,
        record: BackgroundDrainRunRecord
    ) async {
        guard await syncRunCoordinator.isActiveRun(syncRun) else {
            record.finish(attempted: 0, stop: .cancelled)
            return
        }
        guard await hasActionsNeedingProcessing(within: syncRun) else { return }
        if case .failed = await recoverStuckProcessingActions(within: syncRun) {
            // An interrupted row may still be the head: sending nothing keeps it first.
            record.finish(attempted: 0, stop: .unfinishedAction)
            return
        }

        let context = coreDataStack.newBackgroundContext()
        var attempted = 0
        var stop: BackgroundPendingActionDrainOutcome.Stop?
        drain: while true {
            guard !Task.isCancelled else {
                stop = .cancelled
                break drain
            }
            let action: PendingActionSnapshot
            switch await fetchDrainHead(context: context) {
            case .none:
                break drain
            case .unfinished:
                stop = .unfinishedAction
                break drain
            case .action(let head):
                action = head
            }
            guard attempted < limit else {
                stop = .limitReached
                break drain
            }
            guard monotonicNow() < deadline else {
                stop = .deadlineReached
                break drain
            }
            attempted += 1
            switch await processAction(action, context: context, transientFailureSpendsBudget: false) {
            case .continueRun:
                continue drain
            case .stopRun(.cancelled):
                stop = .cancelled
            case .stopRun(.authenticationError), .stopRun(.credentialsRevoked), .stopRun(.quotaExhausted):
                stop = .accountUnavailable
            case .stopRun(.transientFailureUncounted), .stopRun(.transientFailure), .stopRun(.offline):
                stop = .transientFailure
            }
            break drain
        }
        record.finish(attempted: attempted, stop: stop)
        await cleanupCompletedActions(context: context)
    }

    private func processAllPendingActionsWithOutcome() async -> PendingActionProcessingResult {
        let generationBeforeRunAcquisition = retryStateGeneration
        ensureInitialized()

        guard !isProcessing else {
            return PendingActionProcessingResult(
                outcome: .skipped,
                retryStateGeneration: generationBeforeRunAcquisition
            )
        }
        // No path, no run: `.offline`, not `.completed`, which would reset
        // every backoff (the head's doubling included) for a run in which
        // nothing was sent. The next connectivity edge resumes the queue.
        guard networkMonitor.isConnected else {
            return PendingActionProcessingResult(
                outcome: .offline,
                retryStateGeneration: generationBeforeRunAcquisition
            )
        }

        isProcessing = true
        defer { isProcessing = false }
        activeProcessingOutcome = .completed

        guard let syncRunTask = await acquirePendingActionRunTask() else {
            return PendingActionProcessingResult(
                outcome: .cancelled,
                retryStateGeneration: generationBeforeRunAcquisition
            )
        }
        // A scanner may wait here across account quiescence. Bind its verdict
        // to the generation whose run it actually acquired, not the account
        // that originally requested the scan.
        let generationForRun = retryStateGeneration

        do {
            try await syncRunTask.task.value
        } catch is CancellationError {
            activeProcessingOutcome = .cancelled
        } catch {
            Log.error("Pending action run ended unexpectedly", category: .sync, error: error)
            activeProcessingOutcome = .cancelled
        }

        await syncRunCoordinator.endRun(syncRunTask.run)
        await lifecycleHooks.scheduledProcessingDidReleaseRun?()
        return PendingActionProcessingResult(
            outcome: activeProcessingOutcome,
            retryStateGeneration: generationForRun
        )
    }

    private func performPendingActionRun(within syncRun: SyncRun) async {
        guard await syncRunCoordinator.isActiveRun(syncRun) else {
            activeProcessingOutcome = .cancelled
            return
        }

        // This hook sits immediately before the first context creation/fetch in
        // the scheduled scanner. It lets lifecycle tests prove that this exact
        // scanner, rather than initialization recovery, crossed quiescence.
        await lifecycleHooks.scheduledProcessingWillCreateInitialContext?()

        guard await hasActionsNeedingProcessing(within: syncRun) else {
            return
        }

        if case .failed = await recoverStuckProcessingActions(within: syncRun) {
            // An interrupted row may still be the head, and this run's fetch would pass it:
            // send nothing, arm nothing, and leave it to the next trigger's recovery.
            activeProcessingOutcome = .skipped
            return
        }

        guard networkMonitor.isConnected, !Task.isCancelled else {
            activeProcessingOutcome = Task.isCancelled ? .cancelled : .offline
            return
        }

        let context = coreDataStack.newBackgroundContext()

        // Process actions one by one (uses extension methods). Stops on
        // cancellation so a cancelled sync task doesn't burn through the
        // remaining queue with backoff delays skipped, and when an action
        // reports an account-scoped failure (authentication, revoked
        // credentials, or quota exhaustion) that would fail every remaining
        // action identically.
        while !Task.isCancelled, let action = await fetchNextPendingAction(context: context) {
            guard !Task.isCancelled else {
                activeProcessingOutcome = .cancelled
                break
            }

            switch await processAction(action, context: context) {
            case .continueRun:
                continue
            case .stopRun(.authenticationError):
                activeProcessingOutcome = .authenticationError
            case .stopRun(.credentialsRevoked):
                activeProcessingOutcome = .credentialsRevoked
            case .stopRun(.quotaExhausted):
                activeProcessingOutcome = .quotaExhausted
            case .stopRun(.cancelled):
                activeProcessingOutcome = .cancelled
            case .stopRun(.transientFailure(let retryAfter, let abandonedHead, let rowID)):
                activeProcessingOutcome = .transientFailure(
                    retryAfter: retryAfter,
                    abandonedHead: abandonedHead,
                    rowID: rowID
                )
            case .stopRun(.offline), .stopRun(.transientFailureUncounted):
                // The second is the background drain's alone (this run passes no
                // `transientFailureSpendsBudget`); it would end the run with nothing armed, as
                // offline does.
                activeProcessingOutcome = .offline
            }
            break
        }

        if Task.isCancelled {
            activeProcessingOutcome = .cancelled
        }

        await cleanupCompletedActions(context: context)
    }
}
