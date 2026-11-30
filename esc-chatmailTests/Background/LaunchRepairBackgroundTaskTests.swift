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
        let task = LaunchRepairBackgroundTask(registry: spy.makeRegistry(), persistenceReadiness: { .notReady }, passes: unusedPasses)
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
        _ = LaunchRepairBackgroundTask(registry: registry, persistenceReadiness: { .notReady }, passes: unusedPasses)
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
            passes: countingPasses
        ).run()
        let notReady = await LaunchRepairBackgroundTask(
            registry: spy.makeRegistry(),
            persistenceReadiness: { .notReady },
            passes: countingPasses
        ).run()

        XCTAssertEqual(deferred, .storeMigrationDeferred(.needsMigration))
        XCTAssertEqual(notReady, .failed)
        XCTAssertEqual(passesAsked, 0)
        XCTAssertEqual(spy.submittedRequests.count, 0)
        XCTAssertEqual(spy.cancelledIdentifiers, [])
    }

    /// A run whose passes end with nothing left succeeds and takes the task back.
    func testRun_whosePassesEnd_succeeds_andTakesTheTaskBack() async {
        let migrationFlags = InMemoryMigrationFlagStore()
        let spy = BackgroundTaskRegistrySchedulerSpy()
        var service: MailboxLaunchPassService?
        let task = LaunchRepairBackgroundTask(
            registry: spy.makeRegistry(),
            persistenceReadiness: { .ready },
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
