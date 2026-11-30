import XCTest
import CoreData
@testable import esc_chatmail

/// A head a killed process left `processing` is sent again first by a scheduled run, then the
/// rows behind it (`PendingActionsManager.recoverStuckProcessingActions(within:)`; background-
/// energy#3 review follow-up). Until 2026-11-30 only a row attempted more than ten minutes ago
/// was recovered, and every run in between passed it: a later mark-unread reached Gmail before
/// the earlier mark-read was sent again, leaving the message read. Fixtures go through a
/// main-queue context, as in `PendingActionsManagerTests`.
@MainActor
final class PendingActionInterruptedHeadTests: XCTestCase {
    private var testStack: TestCoreDataStack!
    private var context: NSManagedObjectContext!

    override func setUp() {
        super.setUp()
        testStack = TestCoreDataStack()
        context = testStack.makeMainQueueViewContext()
    }

    override func tearDown() {
        context = nil
        testStack = nil
        super.tearDown()
    }

    /// A row a killed process left `processing` seconds ago is sent first.
    ///
    /// Revert-check: an age test back in `PendingActionsManager.stuckProcessingPredicate`
    /// (`lastAttempt < %@` against a ten-minute cutoff) fails this: the run passes the row and
    /// sends the mark-unread behind it alone.
    func testScheduledRun_sendsAnInterruptedHeadFirst_thenTheRowsBehind() async throws {
        let executor = OrderRecordingExecutor()
        let manager = makeManager(executor: executor)
        makeInterruptedHeadAndARowBehind()

        await manager.processAllPendingActions()
        await manager.waitUntilScheduledProcessingIsIdle()

        XCTAssertEqual(executor.executedMessageIds, ["killed-mid-send", "behind"])
    }

    /// A recovery whose save fails leaves the interrupted row the head: the run sends nothing,
    /// rather than the row behind it, and arms no retry wait. The next trigger's recovery tries
    /// again.
    ///
    /// Revert-check: dropping `if case .failed = await recoverStuckProcessingActions(within:)`
    /// from `PendingActionsManager.performPendingActionRun` fails this: the run sends the
    /// mark-unread behind.
    func testScheduledRun_whoseRecoveryFails_sendsNothing_andArmsNoWait() async throws {
        let executor = OrderRecordingExecutor()
        let waits = WaitRecorder()
        var hooks = PendingActionLifecycleHooks()
        hooks.processingRecoveryWillSave = { throw RecoverySaveRefused() }
        let manager = makeManager(executor: executor, hooks: hooks, waits: waits)
        makeInterruptedHeadAndARowBehind()

        await manager.processAllPendingActions()
        await manager.waitUntilScheduledProcessingIsIdle()

        XCTAssertEqual(executor.executedMessageIds, [])
        XCTAssertEqual(waits.count, 0, "No authentication, quota or transient wait was armed")
    }

    // MARK: - Helpers

    private func makeManager(
        executor: OrderRecordingExecutor,
        hooks: PendingActionLifecycleHooks = PendingActionLifecycleHooks(),
        waits: WaitRecorder = WaitRecorder()
    ) -> PendingActionsManager {
        PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            actionExecutor: executor,
            networkMonitor: ConnectedNetworkMonitor(),
            syncPathIsUsable: { true },
            syncRunCoordinator: SyncRunCoordinator(),
            lifecycleHooks: hooks,
            authenticationRetrySleeper: { _ in waits.record(); return false },
            quotaRetrySleeper: { _ in waits.record(); return false },
            transientRetrySleeper: { _ in waits.record(); return false }
        )
    }

    /// A mark-read a killed process left `processing` five seconds ago, and a mark-unread
    /// queued after it.
    private func makeInterruptedHeadAndARowBehind() {
        _ = PendingActionBuilder().markAsRead().forMessage("killed-mid-send")
            .withStatus("processing").withLastAttempt(Date().addingTimeInterval(-5)).createdMinutesAgo(2).build(in: context)
        _ = PendingActionBuilder().markAsUnread().forMessage("behind").pending().createdMinutesAgo(1).build(in: context)
        XCTAssertNoThrow(try context.save())
    }
}

private struct RecoverySaveRefused: Error {}

/// Counts the retry waits the manager armed. `lock` guards `_count`.
private final class WaitRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0
    var count: Int { lock.withLock { _count } }
    func record() { lock.withLock { _count += 1 } }
}

/// Records each execution's message ID. `lock` guards `_executedMessageIds`.
private final class OrderRecordingExecutor: ActionExecutorProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var _executedMessageIds: [String] = []

    var executedMessageIds: [String] {
        lock.withLock { _executedMessageIds }
    }

    func execute(
        type: PendingAction.ActionType,
        messageId: String?,
        sourceConversationId: UUID?,
        payload: PendingActionPayload?
    ) async throws {
        lock.withLock { _executedMessageIds.append(messageId ?? "") }
    }
}

private final class ConnectedNetworkMonitor: NetworkMonitorProtocol {
    var isConnected: Bool { true }
    var onConnectivityChange: ((Bool) -> Void)?
    func start() {}
    func stop() {}
}
