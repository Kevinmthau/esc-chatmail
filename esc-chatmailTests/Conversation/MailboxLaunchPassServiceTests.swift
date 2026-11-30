import XCTest
import CoreData
@testable import esc_chatmail

/// The app's runner of the mailbox-wide launch passes and the background task it keeps
/// submitted while one is unfinished (`MailboxLaunchPassService`, `LaunchRepairBackgroundTask`
/// on iOS; architecture review 2026-11, startup-lifecycle#5). The passes themselves are pinned
/// in `ConversationLaunchRepairCoordinatorTests`; here the task is a recording stand-in.
///
/// Every store here is empty, so the passes end at once: the chat-preview passes and the
/// verdict backfill latch, and the name refresh waits for a stored conversation.
@MainActor
final class MailboxLaunchPassServiceTests: XCTestCase {
    private var stack: TestCoreDataStack!
    private var viewContext: NSManagedObjectContext!
    private var migrationFlags: InMemoryMigrationFlagStore!
    private var syncWaiter: MockForegroundSyncEngine!
    private var continuation: RecordingLaunchPassContinuation!
    /// The coordinator of the service `makeService` made last.
    private var coordinator: ConversationLaunchRepairCoordinator!

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack()
        viewContext = stack.makeMainQueueViewContext()
        migrationFlags = InMemoryMigrationFlagStore()
        syncWaiter = MockForegroundSyncEngine()
        continuation = RecordingLaunchPassContinuation()
    }

    override func tearDown() {
        coordinator = nil
        continuation = nil
        syncWaiter = nil
        migrationFlags = nil
        viewContext = nil
        stack = nil
        super.tearDown()
    }

    /// The session's start keeps the task submitted while a pass is unfinished, and takes it
    /// back once the passes have ended with nothing left, so a finished device is not woken.
    ///
    /// Revert-check: dropping the second `keepSubmitted` in `MailboxLaunchPassService.start`
    /// fails this.
    func testStart_keepsTheTaskSubmitted_untilThePassesEndWithNothingLeft() async {
        let service = makeService()

        service.start()

        await waitUntil { self.continuation.answers == [true, false] }
        XCTAssertTrue(migrationFlags.bool(forKey: ConversationLaunchRepairCoordinator.richContentVerdictBackfillMigrationKey))
    }

    /// Cancelled as the session ends, the review asks nothing more of the task.
    ///
    /// Revert-check: dropping `continuationReview?.cancel()` from `MailboxLaunchPassService.cancel`
    /// fails this: the review, still running, asks again once the passes end.
    ///
    /// HONEST SCOPE: the wait ends when the cancelled passes have ended, which is the event the
    /// review waits for, and the absence of a second answer is read 100 ms after it: a review
    /// that answered later than that would pass unseen.
    func testCancel_stopsTheReview() async {
        let gate = ParkedSyncWait()
        syncWaiter.onWaitForCurrentSyncToComplete = { await gate.park() }
        let service = makeService()

        service.start()
        await waitUntil { self.continuation.answers == [true] && self.syncWaiter.waitForCurrentSyncToCompleteCalls > 0 }
        service.cancel()
        XCTAssertFalse(coordinator.runningMailboxWidePassTasks().isEmpty, "The cancelled passes are still parked")
        gate.release()
        await waitUntil { self.coordinator.runningMailboxWidePassTasks().isEmpty }
        try? await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(continuation.answers, [true])
    }

    /// The background task's run, when the passes end: it says so and takes the task back,
    /// through the resubmit that asks for no pending check.
    ///
    /// Revert-check: `await backgroundContinuation?.keepSubmitted(...)` in place of
    /// `resubmitAfterRun` in `MailboxLaunchPassService.runForBackgroundTask` fails this.
    func testRunForBackgroundTask_whenThePassesEnd_returnsTrue_andTakesTheTaskBack() async {
        let service = makeService()

        let endedInTime = await service.runForBackgroundTask()

        XCTAssertTrue(endedInTime)
        XCTAssertEqual(continuation.resubmits, [false])
        XCTAssertEqual(continuation.answers, [])
    }

    /// A second run in a process whose first run expired, while that run's cancelled passes are
    /// still parked with their running guards set, waits for them to end and then runs the
    /// passes again. Started over them, it found every guard held, started nothing, and
    /// answered success at once with every flag unlatched (the review's probe: 0.00006 s).
    ///
    /// Revert-check: `cancel()` in `ConversationLaunchRepairCoordinator` keeping no
    /// `cancelledMailboxWidePassTasks` fails this: the second run answers at once and submits
    /// the task again. So does dropping the first `waitForMailboxWidePassesToEnd()` in
    /// `MailboxLaunchPassService.runForBackgroundTask`: the run then waits for the cancelled
    /// passes alone and starts none.
    func testRunForBackgroundTask_afterAnExpiredRun_waitsForItsPasses_thenRunsThemAgain() async {
        let gate = ParkedSyncWait()
        syncWaiter.onWaitForCurrentSyncToComplete = { await gate.park() }
        let service = makeService()
        let first = Task { await service.runForBackgroundTask() }
        await waitUntil { self.syncWaiter.waitForCurrentSyncToCompleteCalls > 0 }
        first.cancel()
        let firstEndedInTime = await first.value
        XCTAssertFalse(firstEndedInTime)

        let second = Task { await service.runForBackgroundTask() }
        gate.release()
        let secondEndedInTime = await second.value

        XCTAssertTrue(secondEndedInTime)
        XCTAssertEqual(continuation.resubmits, [true, false])
        XCTAssertTrue(migrationFlags.bool(forKey: ConversationLaunchRepairCoordinator.richContentVerdictBackfillMigrationKey))
    }

    /// In a process the background task launched, no session has started the passes, so once the
    /// task's run ends a sync's completion (an app refresh, on battery) starts none of them; a
    /// session's start lets it again.
    ///
    /// Revert-check: dropping `defer { coordinator.rearmsOnSyncCompletion = hasStarted }` from
    /// `MailboxLaunchPassService.runForBackgroundTask` fails this.
    func testRunForBackgroundTask_inAProcessWithNoSession_leavesTheSyncRearmOff() async {
        let service = makeService()
        XCTAssertTrue(coordinator.rearmsOnSyncCompletion, "Made in a foreground launch, before the session")

        await service.runForBackgroundTask()
        XCTAssertFalse(coordinator.rearmsOnSyncCompletion)

        service.start()
        XCTAssertTrue(coordinator.rearmsOnSyncCompletion)
        await service.runForBackgroundTask()
        XCTAssertTrue(coordinator.rearmsOnSyncCompletion, "A session started in this process")
    }

    /// At the task's expiry a pass parked where no cancellation reaches it (the sync-idle wait,
    /// `waitForCurrentSyncToComplete`, which is `waitUntilIdle`) is not waited for past the unwind
    /// allowance, which is spent waiting for the cancelled passes, so that a batch under a lease
    /// can release it first. The run then submits the task again, the pass being unfinished.
    ///
    /// Revert-check: waiting with a bare `await task.value` in
    /// `ConversationLaunchRepairCoordinator.waitForMailboxWidePassesToEnd` (in place of
    /// `awaitValueUnlessCancelled`) fails this: the run waits for the parked pass. Reading the
    /// passes' tasks after `coordinator.cancel()` in `MailboxLaunchPassService
    /// .runForBackgroundTask` (which then finds none to wait for) fails the lower bound.
    func testRunForBackgroundTask_cancelledWhileAPassIsParked_returnsAtOnce_andSubmitsAgain() async {
        let gate = ParkedSyncWait()
        syncWaiter.onWaitForCurrentSyncToComplete = { await gate.park() }
        let service = makeService()
        let run = Task { await service.runForBackgroundTask() }
        await waitUntil { self.syncWaiter.waitForCurrentSyncToCompleteCalls > 0 }

        let cancelledAt = Date()
        run.cancel()
        let finished = FinishedFlag()
        Task {
            finished.value = await run.value ? .endedInTime : .cutShort
        }
        await waitUntil(timeout: MailboxLaunchPassService.expiryUnwindAllowance + 2) { finished.value != nil }
        let elapsed = Date().timeIntervalSince(cancelledAt)
        gate.release()

        XCTAssertEqual(finished.value, .cutShort)
        XCTAssertGreaterThan(elapsed, MailboxLaunchPassService.expiryUnwindAllowance * 0.9)
        XCTAssertLessThan(elapsed, MailboxLaunchPassService.expiryUnwindAllowance + 1)
        XCTAssertEqual(continuation.resubmits, [true])
    }

    // MARK: - Helpers

    private func makeService() -> MailboxLaunchPassService {
        let stack: TestCoreDataStack = self.stack
        let coordinator = ConversationLaunchRepairCoordinator(
            storage: StorageDependencies(
                viewContext: viewContext,
                makeBackgroundContext: { stack.newBackgroundContext() },
                saveIfNeeded: LockedSaveSeam(stack: stack).makeSave(),
                migrationFlags: migrationFlags,
                personCache: Dependencies.shared.personCache,
                profilePhotoResolver: Dependencies.shared.profilePhotoResolver
            ),
            conversationManager: ConversationManager(currentUserEmail: { "me@example.com" }),
            syncWaiter: syncWaiter,
            notificationCenter: NotificationCenter(),
            accountWorkCoordinator: SyncRunCoordinator(),
            // Inherit the test's priority: see repairTaskPriority's doc.
            repairTaskPriority: nil,
            deviceIsConstrained: { _ in false },
            bodyDamageRepairQueue: BodyDamageRepairQueue(storage: InMemoryBodyDamageRepairQueueStorage()),
            passes: .mailboxWide
        )
        self.coordinator = coordinator
        return MailboxLaunchPassService(coordinator: coordinator, backgroundContinuation: continuation)
    }

    private func waitUntil(
        timeout: TimeInterval = 5.0,
        pollIntervalNanoseconds: UInt64 = 20_000_000,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @escaping () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for condition", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
    }
}

/// What the service asked of the background task, in order: through the session's
/// `keepSubmitted` (`answers`) and at the end of a task's run (`resubmits`).
@MainActor
private final class RecordingLaunchPassContinuation: MailboxLaunchPassBackgroundContinuation {
    private(set) var answers: [Bool] = []
    private(set) var resubmits: [Bool] = []

    func keepSubmitted(_ isNeeded: Bool) async {
        answers.append(isNeeded)
    }

    func resubmitAfterRun(_ isNeeded: Bool) {
        resubmits.append(isNeeded)
    }
}

/// A sync-idle wait no cancellation reaches, released by the test. The lock guards `parked`.
private final class ParkedSyncWait: @unchecked Sendable {
    private let lock = NSLock()
    private var parked: [CheckedContinuation<Void, Never>] = []
    private var isReleased = false

    func park() async {
        await withCheckedContinuation { continuation in
            let resumeNow = lock.withLock { () -> Bool in
                if isReleased { return true }
                parked.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func release() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            isReleased = true
            defer { parked.removeAll() }
            return parked
        }
        waiting.forEach { $0.resume() }
    }
}

/// How the run ended, set from a task of its own.
@MainActor
private final class FinishedFlag {
    enum Outcome { case endedInTime, cutShort }
    var value: Outcome?
}
