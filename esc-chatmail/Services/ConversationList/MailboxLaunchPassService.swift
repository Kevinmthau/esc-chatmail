import Foundation

/// The app's owner of the mailbox-wide launch passes (architecture review 2026-11,
/// startup-lifecycle#5): the V6 name refresh, the two persisted chat-preview passes, the
/// verdict backfill and the damaged-body scan (`ConversationLaunchRepairCoordinator.Passes
/// .mailboxWide`). Each is keyed by a flag a version bump clears
/// (`CacheVersioning.chatPreviewDerivationVersion`, `richContentVerdictEpoch`,
/// `BodyDamageScan.migrationKey`), and after one it walks every received body again. Until
/// 2026-11-30 they were the list view model's, started from the list's `onAppear`, so they
/// advanced only while the list had appeared; now the session starting starts them.
///
/// Five things hold it together:
/// - One runner per pass: the list's coordinator runs `.perLaunch` and this one `.mailboxWide`,
///   and every entry point of the other set returns at once, so no two in-memory cursors write
///   the same flag keys.
/// - It is made once the store is ready, before the launch restore (`Dependencies`'
///   `mailboxLaunchPasses`, first read in `initializeApp`), because its coordinator subscribes
///   to `.syncCompleted` as it is made: a sync that ends before the session starts still
///   re-arms it, as the list's did from the view model's init.
/// - It starts when the foreground session starts (`start`, from the app's
///   `startForegroundSyncSession`), so only once the session can reach the mailbox, after
///   `AppStartupBootstrap`'s restore. Each batch still takes an account-work lease and asks
///   whether its request is current, so an account transition stops it between batches.
/// - It is never made in the unit-test host: tests of the passes build a coordinator of their
///   own (`ConversationLaunchRepairCoordinatorTests`, `ChatPreviewRepairTests`,
///   `RichContentVerdictBackfillTests`, `ConversationNameRefreshMigrationTests`).
/// - On iOS a power-only processing task carries the passes on while the app is not in use
///   (`LaunchRepairBackgroundTask`, `com.esc.inboxchat.launchRepair`), submitted only while
///   a pass is unfinished (`ConversationLaunchRepairCoordinator.hasUnfinishedMailboxWidePasses`):
///   asked when the session starts the passes and again when they end, and by the task's own
///   run when it ends, which submits it again where it could not finish. The Mac has no such
///   task (`backgroundContinuation` is nil) and runs the passes in process. In a process the
///   task launched, the passes run only inside the task: once its run ends, a sync that ends
///   later in that process (an app refresh, on battery) does not start them again
///   (`ConversationLaunchRepairCoordinator.rearmsOnSyncCompletion`), until a session starts.
@MainActor
final class MailboxLaunchPassService {
    private let coordinator: ConversationLaunchRepairCoordinator
    /// The iOS background task, kept submitted while a pass is unfinished. Nil on the Mac.
    private let backgroundContinuation: (any MailboxLaunchPassBackgroundContinuation)?
    /// Asks again whether the background task is needed once the passes `start` began have
    /// ended. Cancelled with the passes.
    private var continuationReview: Task<Void, Never>?
    /// Whether a session has started the passes in this process. A process the background task
    /// launched has none, and its passes are the task's alone.
    private var hasStarted = false

    /// How long a background run that expired waits, at most, for the cancelled passes to
    /// unwind before it returns, so a batch under a lease can release it before iOS suspends
    /// the process. A pass parked on the sync-idle wait (`waitForCurrentSyncToComplete`, which
    /// is `waitUntilIdle` and ignores cancellation) is not waited for past it.
    static let expiryUnwindAllowance: TimeInterval = 1

    init(
        coordinator: ConversationLaunchRepairCoordinator,
        backgroundContinuation: (any MailboxLaunchPassBackgroundContinuation)? = nil
    ) {
        assert(
            coordinator.passes == .mailboxWide,
            "The app's launch-pass service runs the mailbox-wide passes and nothing else"
        )
        self.coordinator = coordinator
        self.backgroundContinuation = backgroundContinuation
    }

    /// The app's: the mailbox-wide passes over the app's own stores and sync engine.
    convenience init(
        dependencies: ConversationListDependencies,
        backgroundContinuation: (any MailboxLaunchPassBackgroundContinuation)?
    ) {
        self.init(
            coordinator: ConversationLaunchRepairCoordinator(
                storage: dependencies.storage,
                conversationManager: dependencies.conversationManager,
                syncWaiter: dependencies.syncWaiter,
                notificationCenter: dependencies.notificationCenter,
                repairTaskPriority: dependencies.launchRepairTaskPriority,
                deviceIsConstrained: dependencies.launchRepairDeviceIsConstrained,
                bodyDamageRepairQueue: dependencies.bodyDamageRepairQueue,
                passes: .mailboxWide
            ),
            backgroundContinuation: backgroundContinuation
        )
    }

    /// Starts every mailbox-wide pass whose flag is not latched; each owns its running guard, so
    /// a repeat call is a no-op. Where there is a background task, it is kept submitted while a
    /// pass is unfinished, and taken back once the passes end with nothing left.
    func start() {
        hasStarted = true
        coordinator.rearmsOnSyncCompletion = true
        coordinator.runLaunchRepairsIfNeeded()
        guard let backgroundContinuation else { return }
        continuationReview?.cancel()
        continuationReview = Task { [coordinator] in
            await backgroundContinuation.keepSubmitted(coordinator.hasUnfinishedMailboxWidePasses())
            await coordinator.waitForMailboxWidePassesToEnd()
            guard !Task.isCancelled else { return }
            await backgroundContinuation.keepSubmitted(coordinator.hasUnfinishedMailboxWidePasses())
        }
    }

    /// Cancels the passes in flight, as the session ends. A pass that stops early latches
    /// nothing and starts again with the next session.
    func cancel() {
        continuationReview?.cancel()
        continuationReview = nil
        coordinator.cancel()
    }

    /// The background task's run: starts the passes and returns once they have ended, or when
    /// the caller (the task, at its expiry) is cancelled. Then the passes are cancelled and
    /// given `expiryUnwindAllowance` to unwind, and never waited for past it. Either way the
    /// task is submitted again where a pass is still unfinished. Answers whether the passes
    /// ended before the caller was cancelled.
    ///
    /// It first waits for passes already running in this process, a session's or those an
    /// earlier run's expiry cancelled and that are still unwinding with their running guards
    /// set: started over them, the passes found their guards held, started nothing, and the run
    /// reported success at once with every flag unlatched.
    @discardableResult
    func runForBackgroundTask() async -> Bool {
        coordinator.rearmsOnSyncCompletion = true
        defer { coordinator.rearmsOnSyncCompletion = hasStarted }
        await coordinator.waitForMailboxWidePassesToEnd()
        if !Task.isCancelled {
            coordinator.runLaunchRepairsIfNeeded()
            await coordinator.waitForMailboxWidePassesToEnd()
        }
        let endedInTime = !Task.isCancelled
        if !endedInTime {
            // Read before the cancel, which lets go of the tasks it cancels.
            let cancelledPasses = coordinator.runningMailboxWidePassTasks()
            coordinator.cancel()
            _ = await withSoftTimeout(seconds: Self.expiryUnwindAllowance) {
                for pass in cancelledPasses {
                    await pass.value
                }
            }
        }
        backgroundContinuation?.resubmitAfterRun(coordinator.hasUnfinishedMailboxWidePasses())
        return endedInTime
    }
}
