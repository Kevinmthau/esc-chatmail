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
/// Four things hold it together:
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
@MainActor
final class MailboxLaunchPassService {
    private let coordinator: ConversationLaunchRepairCoordinator

    init(coordinator: ConversationLaunchRepairCoordinator) {
        assert(
            coordinator.passes == .mailboxWide,
            "The app's launch-pass service runs the mailbox-wide passes and nothing else"
        )
        self.coordinator = coordinator
    }

    /// The app's: the mailbox-wide passes over the app's own stores and sync engine.
    convenience init(dependencies: ConversationListDependencies) {
        self.init(coordinator: ConversationLaunchRepairCoordinator(
            storage: dependencies.storage,
            conversationManager: dependencies.conversationManager,
            syncWaiter: dependencies.syncWaiter,
            notificationCenter: dependencies.notificationCenter,
            repairTaskPriority: dependencies.launchRepairTaskPriority,
            deviceIsConstrained: dependencies.launchRepairDeviceIsConstrained,
            bodyDamageRepairQueue: dependencies.bodyDamageRepairQueue,
            passes: .mailboxWide
        ))
    }

    /// Starts every mailbox-wide pass whose flag is not latched; each owns its running guard, so
    /// a repeat call is a no-op.
    func start() {
        coordinator.runLaunchRepairsIfNeeded()
    }

    /// Cancels the passes in flight, as the session ends. A pass that stops early latches
    /// nothing and starts again with the next session.
    func cancel() {
        coordinator.cancel()
    }
}
