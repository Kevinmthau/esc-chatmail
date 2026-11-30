#if os(iOS)
import XCTest
import CoreData
import BackgroundTasks
@testable import esc_chatmail

/// The mailbox-wide launch passes' power-only processing task (`LaunchRepairBackgroundTask`,
/// `com.esc.inboxchat.launchRepair`; architecture review 2026-11, startup-lifecycle#5), driven
/// through a registry with spy scheduler seams (`BackgroundTaskRegistrySchedulerSpy`): the real
/// `BGTaskScheduler` already holds the identifier in the test host, and re-registering it aborts
/// the process.
@MainActor
final class LaunchRepairBackgroundTaskTests: XCTestCase {
    /// The request asks for external power and no network, as Kevin approved, and is submitted
    /// only where none is waiting: a submit over a waiting one replaces it and moves its date.
    ///
    /// Revert-check: `requiresPower: false` in `LaunchRepairBackgroundTask.init`'s configuration
    /// fails this.
    func testKeepSubmitted_submitsAPowerOnlyProcessingRequest_onlyWhereNoneIsWaiting() async throws {
        let spy = BackgroundTaskRegistrySchedulerSpy()
        let task = LaunchRepairBackgroundTask(registry: spy.makeRegistry(), persistenceReadiness: { .notReady }, isDurablySignedOut: { false }, passes: unusedPasses)
        XCTAssertEqual(spy.registeredIdentifiers, [LaunchRepairBackgroundTask.identifier])

        await task.keepSubmitted(true)

        let request = try XCTUnwrap(spy.submittedRequests.first as? BGProcessingTaskRequest)
        XCTAssertEqual(spy.submittedRequests.count, 1)
        XCTAssertEqual(request.identifier, "com.esc.inboxchat.launchRepair")
        XCTAssertTrue(request.requiresExternalPower)
        XCTAssertFalse(request.requiresNetworkConnectivity)
        let delay = try XCTUnwrap(request.earliestBeginDate).timeIntervalSinceNow
        XCTAssertEqual(delay, LaunchRepairBackgroundTask.interval, accuracy: 60)

        spy.pendingIdentifiers = [LaunchRepairBackgroundTask.identifier]
        await task.keepSubmitted(true)
        XCTAssertEqual(spy.submittedRequests.count, 1, "A waiting request keeps its date")

        await task.keepSubmitted(false)
        XCTAssertEqual(spy.cancelledIdentifiers, [LaunchRepairBackgroundTask.identifier])
    }

    /// The registry does not submit it again after a run, as it does the daily tasks: only the
    /// run itself does, where a pass is unfinished, so a device whose passes are done is not
    /// woken again.
    ///
    /// Revert-check: an unconditional `self.schedule(identifier)` after the run in
    /// `BackgroundTaskRegistry.runTaskOperation` fails this.
    func testRegistry_submitsNothingAfterARun_ofThisTask_butDoesForADailyOne() async {
        let spy = BackgroundTaskRegistrySchedulerSpy()
        let registry = spy.makeRegistry()
        _ = LaunchRepairBackgroundTask(registry: registry, persistenceReadiness: { .notReady }, isDurablySignedOut: { false }, passes: unusedPasses)
        registry.register(config: .dailyProcessing(identifier: "task.daily"), handler: { .succeeded })

        for identifier in [LaunchRepairBackgroundTask.identifier, "task.daily"] {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                registry.runTaskOperation(
                    identifier: identifier,
                    handler: { .succeeded },
                    installExpirationHandler: { _ in },
                    onComplete: { _ in done.resume() }
                )
            }
        }

        XCTAssertEqual(spy.submittedRequests.map(\.identifier), ["task.daily"])
    }

    /// A store left closed for the foreground runs nothing and submits nothing: the launch that
    /// migrates it starts the passes. Nor does a launch whose persistence was not made ready.
    func testRun_withTheStoreNotReady_runsNoPass_andSubmitsNothing() async {
        let spy = BackgroundTaskRegistrySchedulerSpy()
        var passesAsked = 0
        let countingPasses: @MainActor () -> MailboxLaunchPassService = { [unowned self] in
            passesAsked += 1
            return self.makeService(migrationFlags: InMemoryMigrationFlagStore(), continuation: nil)
        }

        let deferred = await LaunchRepairBackgroundTask(
            registry: spy.makeRegistry(),
            persistenceReadiness: { .storeMigrationDeferred(.needsMigration) },
            isDurablySignedOut: { false },
            passes: countingPasses
        ).run()
        let notReady = await LaunchRepairBackgroundTask(
            registry: spy.makeRegistry(),
            persistenceReadiness: { .notReady },
            isDurablySignedOut: { false },
            passes: countingPasses
        ).run()

        XCTAssertEqual(deferred, .storeMigrationDeferred(.needsMigration))
        XCTAssertEqual(notReady, .failed)
        XCTAssertEqual(passesAsked, 0)
        XCTAssertEqual(spy.submittedRequests.count, 0)
        XCTAssertEqual(spy.cancelledIdentifiers, [])
    }

    /// A device signed out for good, a sign-out interrupted before its store reset included,
    /// runs nothing, submits nothing and takes back any request still waiting: the store is the
    /// signed-out account's.
    ///
    /// Revert-check: dropping `guard !isDurablySignedOut()` from
    /// `LaunchRepairBackgroundTask.run()` fails this.
    func testRun_onASignedOutDevice_runsNoPass_andTakesTheRequestBack() async {
        let spy = BackgroundTaskRegistrySchedulerSpy()
        var passesAsked = 0
        let task = LaunchRepairBackgroundTask(
            registry: spy.makeRegistry(),
            persistenceReadiness: { .ready },
            isDurablySignedOut: { true },
            passes: { [unowned self] in
                passesAsked += 1
                return self.makeService(migrationFlags: InMemoryMigrationFlagStore(), continuation: nil)
            }
        )

        let outcome = await task.run()

        XCTAssertEqual(outcome, .signedOut)
        XCTAssertTrue(outcome.reportsSuccess)
        XCTAssertEqual(BackgroundTaskRegistry.journalOutcome(for: outcome), .signedOut)
        XCTAssertEqual(passesAsked, 0)
        XCTAssertEqual(spy.submittedRequests.count, 0)
        XCTAssertEqual(spy.cancelledIdentifiers, [LaunchRepairBackgroundTask.identifier])
    }

    /// Every sign-out cancels the task's request with the sync tasks'
    /// (`BackgroundTaskScheduler.cancelPendingTaskRequests`, the default of `AuthSession`'s
    /// `cancelBackgroundTaskRequests`, which every removal path calls).
    ///
    /// Revert-check: dropping `cancelTaskRequest(LaunchRepairBackgroundTask.identifier)` from
    /// `BackgroundTaskScheduler.cancelPendingTaskRequests` fails this.
    func testSignOutCancel_takesBackTheLaunchRepairRequest() {
        var cancelled: [String] = []
        let scheduler = BackgroundTaskScheduler(
            pendingTaskRequestsProvider: { $0([]) },
            cancelTaskRequest: { cancelled.append($0) }
        )

        scheduler.cancelPendingTaskRequests()

        XCTAssertEqual(
            Set(cancelled),
            ["com.esc.inboxchat.refresh", "com.esc.inboxchat.processing", LaunchRepairBackgroundTask.identifier]
        )
    }

    /// At the end of its own run the task submits with no pending check: the request that
    /// fired was consumed, and the check waits on `BGTaskScheduler`'s callback with no bound,
    /// which would hold a run past its expiry. Here the spy reports one waiting, which a
    /// pending check would have left alone.
    ///
    /// Revert-check: `registry.scheduleIfNotPending([Self.identifier])` (in a `Task`, this
    /// being synchronous) in place of `registry.schedule(Self.identifier)` in
    /// `LaunchRepairBackgroundTask.resubmitAfterRun` fails this.
    func testResubmitAfterRun_submitsWithNoPendingCheck() {
        let spy = BackgroundTaskRegistrySchedulerSpy()
        let task = LaunchRepairBackgroundTask(
            registry: spy.makeRegistry(),
            persistenceReadiness: { .notReady },
            isDurablySignedOut: { false },
            passes: unusedPasses
        )
        spy.pendingIdentifiers = [LaunchRepairBackgroundTask.identifier]

        task.resubmitAfterRun(true)

        XCTAssertEqual(spy.submittedRequests.map(\.identifier), [LaunchRepairBackgroundTask.identifier])
        XCTAssertEqual(spy.pendingFetchCount, 0)
        task.resubmitAfterRun(false)
        XCTAssertEqual(spy.cancelledIdentifiers, [LaunchRepairBackgroundTask.identifier])
    }

    /// A run whose passes end with nothing left succeeds and takes the task back.
    func testRun_whosePassesEnd_succeeds_andTakesTheTaskBack() async {
        let migrationFlags = InMemoryMigrationFlagStore()
        let spy = BackgroundTaskRegistrySchedulerSpy()
        var service: MailboxLaunchPassService?
        let task = LaunchRepairBackgroundTask(
            registry: spy.makeRegistry(),
            persistenceReadiness: { .ready },
            isDurablySignedOut: { false },
            passes: { service! }
        )
        service = makeService(migrationFlags: migrationFlags, continuation: task)

        let outcome = await task.run()

        XCTAssertEqual(outcome, .succeeded)
        XCTAssertEqual(spy.submittedRequests.count, 0)
        XCTAssertEqual(spy.cancelledIdentifiers, [LaunchRepairBackgroundTask.identifier])
        XCTAssertTrue(migrationFlags.bool(forKey: ConversationLaunchRepairCoordinator.richContentVerdictBackfillMigrationKey))
    }

    // MARK: - Helpers

    private var unusedPasses: @MainActor () -> MailboxLaunchPassService {
        { [unowned self] in
            XCTFail("No run here")
            return self.makeService(migrationFlags: InMemoryMigrationFlagStore(), continuation: nil)
        }
    }

    /// The mailbox-wide passes over an empty store of their own, which end at once.
    private func makeService(
        migrationFlags: InMemoryMigrationFlagStore,
        continuation: (any MailboxLaunchPassBackgroundContinuation)?
    ) -> MailboxLaunchPassService {
        let stack = TestCoreDataStack()
        let viewContext = stack.makeMainQueueViewContext()
        return MailboxLaunchPassService(
            coordinator: ConversationLaunchRepairCoordinator(
                storage: StorageDependencies(
                    viewContext: viewContext,
                    makeBackgroundContext: { stack.newBackgroundContext() },
                    saveIfNeeded: LockedSaveSeam(stack: stack).makeSave(),
                    migrationFlags: migrationFlags,
                    personCache: Dependencies.shared.personCache,
                    profilePhotoResolver: Dependencies.shared.profilePhotoResolver
                ),
                conversationManager: ConversationManager(currentUserEmail: { "me@example.com" }),
                syncWaiter: MockForegroundSyncEngine(),
                notificationCenter: NotificationCenter(),
                accountWorkCoordinator: SyncRunCoordinator(),
                // Inherit the test's priority: see repairTaskPriority's doc.
                repairTaskPriority: nil,
                deviceIsConstrained: { _ in false },
                bodyDamageRepairQueue: BodyDamageRepairQueue(storage: InMemoryBodyDamageRepairQueueStorage()),
                passes: .mailboxWide
            ),
            backgroundContinuation: continuation
        )
    }
}
#endif
