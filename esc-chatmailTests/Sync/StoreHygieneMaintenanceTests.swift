import XCTest
import CoreData
@testable import esc_chatmail

/// The store-hygiene steps that end the 6-hour store maintenance
/// (`DataCleanupService.runStoreMaintenanceIfDue(in:)`, `runStoreHygieneSteps(in:)`; architecture
/// review 2026-11, coredata-stack#5), on a SQLite test stack (an in-memory store records no
/// history), with a schedule suite of its own and a hygiene clock the test moves: history can
/// only be written now, so the clock is put a retention ahead to make it old.
final class StoreHygieneMaintenanceTests: XCTestCase {
    private var testStack: TestCoreDataStack!
    private var scheduleDefaults: UserDefaults!
    private var scheduleSuiteName: String!
    private var clock: HygieneClock!

    private static let me = "me@example.com"

    override func setUp() {
        super.setUp()
        testStack = TestCoreDataStack(storeKind: .sqlite)
        scheduleSuiteName = "StoreHygieneMaintenanceTests.\(UUID().uuidString)"
        scheduleDefaults = UserDefaults(suiteName: scheduleSuiteName)
        clock = HygieneClock(Date())
    }

    override func tearDown() {
        scheduleDefaults.removePersistentDomain(forName: scheduleSuiteName)
        scheduleDefaults = nil
        scheduleSuiteName = nil
        clock = nil
        testStack = nil
        super.tearDown()
    }

    /// The step purges the history older than the retention and keeps the rest, and records
    /// its success by the 6-hour path.
    ///
    /// Revert-check: the `runStoreHygieneSteps(in:)` call in
    /// `DataCleanupService.runStoreMaintenanceIfDue(in:)`. Without it nothing is purged.
    func testRunStoreMaintenanceIfDue_purgesHistoryOlderThanTheRetention_andKeepsTheRest() async throws {
        let context = testStack.newBackgroundContext()
        try saveMessages(["old-a", "old-b"], in: context)
        let boundary = Date()
        try await Task.sleep(nanoseconds: 20_000_000)
        try saveMessages(["new-a", "new-b"], in: context)
        clock.set(boundary.addingTimeInterval(PersistentHistoryPurger.retention))
        let service = makeService()

        let outcome = await service.runStoreMaintenanceIfDue(in: context)

        XCTAssertEqual(outcome, .finished(.completed))
        let left = try transactionTimestamps(in: context)
        XCTAssertFalse(left.contains { $0 < boundary }, "History older than the retention is left")
        XCTAssertGreaterThanOrEqual(left.filter { $0 >= boundary }.count, 2, "Newer history was purged")
        XCTAssertNotNil(service.storeHygieneRecord.lastSuccess(of: .historyPurge, by: .storeMaintenance))
        XCTAssertNil(service.storeHygieneRecord.lastSuccess(of: .historyPurge, by: .dailyTask))
    }

    /// A second 6-hour run within the step's 24 hours purges nothing, though its passes run.
    ///
    /// Revert-check: the `WallClockCadence.isDue` guard in `runStoreHygieneSteps(in:)`. Without
    /// it the second run purges the history written between the two.
    func testRunStoreMaintenanceIfDue_secondRunWithin24Hours_purgesNothing() async throws {
        let context = testStack.newBackgroundContext()
        let service = makeService()
        clock.set(Date().addingTimeInterval(PersistentHistoryPurger.retention))
        _ = await service.runStoreMaintenanceIfDue(in: context)
        try saveMessages(["between"], in: context)
        let before = try transactionTimestamps(in: context).count
        // The passes are due again after 6 hours; the purge step is not, for 24.
        scheduleDefaults.removeObject(forKey: DataCleanupService.IncrementalCleanupSchedule.lastRunTimeKey)
        // Seven hours on: the history written between the runs is now older than the
        // retention (the clock was already a retention ahead), so a purge would take it.
        clock.advance(by: 7 * 3_600)

        let outcome = await service.runStoreMaintenanceIfDue(in: context)

        XCTAssertEqual(outcome, .finished(.completed))
        XCTAssertGreaterThanOrEqual(try transactionTimestamps(in: context).count, before)
    }

    /// A step that stops (here: no store attached to the context it was given) marks nothing
    /// and records nothing, so it is due again at the next run.
    ///
    /// Revert-check: the `case .done:` condition in `runStoreHygieneSteps(in:)` (marking and
    /// recording whatever the step answered).
    func testRunStoreHygieneSteps_stepStopped_leavesTheCadenceUnmarkedAndRecordsNothing() async throws {
        let detached = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        detached.persistentStoreCoordinator = NSPersistentStoreCoordinator(
            managedObjectModel: testStack.persistentContainer.managedObjectModel
        )
        let service = makeService()

        let results = await service.runStoreHygieneSteps(in: detached)

        XCTAssertEqual(results[.historyPurge], .stopped)
        XCTAssertEqual(scheduleDefaults.double(forKey: DataCleanupService.storeHygieneCadenceKey(for: .historyPurge)), 0)
        XCTAssertNil(service.storeHygieneRecord.lastSuccess(of: .historyPurge, by: .storeMaintenance))
    }

    /// A cancelled run starts no step.
    ///
    /// Revert-check: the `Task.isCancelled` guard in `runStoreHygieneSteps(in:)`. Without it the
    /// step starts and answers `.stopped`.
    func testRunStoreHygieneSteps_cancelled_startsNoStep() async throws {
        let context = testStack.newBackgroundContext()
        let service = makeService()

        let results = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await service.runStoreHygieneSteps(in: context)
        }.value

        XCTAssertEqual(results, [:])
        XCTAssertEqual(scheduleDefaults.double(forKey: DataCleanupService.storeHygieneCadenceKey(for: .historyPurge)), 0)
    }

    /// A purge cancelled after its first step (a background task's expiration, a sign-out's
    /// quiescence) stops there: the history after that step is kept, the newest included,
    /// and the step is due again at the next run, with nothing recorded.
    ///
    /// Revert-check: the `guard !Task.isCancelled` inside the step loop of
    /// `PersistentHistoryPurger.purgeInSteps` (the pass then purges to the cutoff and the
    /// step is marked done).
    func testRunStoreHygieneSteps_cancelledAfterThePurgesFirstStep_stopsThere_andMarksNothing() async throws {
        let context = testStack.newBackgroundContext()
        try purgeEverything(in: context)
        try saveMessages(["a", "b", "c", "d", "e", "f"], in: context)
        let written = try transactionTimestamps(in: context).sorted()
        clock.set(Date().addingTimeInterval(PersistentHistoryPurger.retention + 60))
        let service = makeService(purgeHistoryInSteps: { cutoff, context in
            await PersistentHistoryPurger.purgeInSteps(
                olderThan: cutoff,
                in: context,
                maximumTransactionsPerStep: 2,
                afterEachStep: { steps in
                    if steps == 1 { withUnsafeCurrentTask { $0?.cancel() } }
                }
            )
        })

        let results = await Task { await service.runStoreHygieneSteps(in: context) }.value

        XCTAssertEqual(results[.historyPurge], .stopped)
        let left = try transactionTimestamps(in: context).sorted()
        XCTAssertEqual(left, Array(written.dropFirst(2)), "One step of two went, and the four newest stayed")
        XCTAssertEqual(scheduleDefaults.double(forKey: DataCleanupService.storeHygieneCadenceKey(for: .historyPurge)), 0)
        XCTAssertNil(service.storeHygieneRecord.lastSuccess(of: .historyPurge, by: .storeMaintenance))
    }

    /// A purge that reaches its step limit has more to do: the cadence stays due and nothing
    /// is recorded, so the next 6-hour run goes on from where it stopped, and the run that
    /// catches up is the one that marks and records it.
    ///
    /// Revert-check: the `.stepLimitReached` arm of the purge step in
    /// `DataCleanupService.storeHygieneSteps()` (answer `.done` there), and the `case .done:`
    /// condition in `runStoreHygieneSteps(in:)` (stamping the cadence on `.moreToDo` too).
    func testRunStoreHygieneSteps_purgeAtItsStepLimit_hasMoreToDo_andTheNextRunCatchesUp() async throws {
        let context = testStack.newBackgroundContext()
        try purgeEverything(in: context)
        try saveMessages(["a", "b", "c", "d"], in: context)
        clock.set(Date().addingTimeInterval(PersistentHistoryPurger.retention + 60))
        let service = makeService(purgeHistoryInSteps: { cutoff, context in
            await PersistentHistoryPurger.purgeInSteps(
                olderThan: cutoff,
                in: context,
                maximumSteps: 1,
                maximumTransactionsPerStep: 2
            )
        })
        let cadenceKey = DataCleanupService.storeHygieneCadenceKey(for: .historyPurge)

        let first = await service.runStoreHygieneSteps(in: context)

        XCTAssertEqual(first[.historyPurge], .moreToDo)
        XCTAssertEqual(try transactionTimestamps(in: context).count, 2)
        XCTAssertEqual(scheduleDefaults.double(forKey: cadenceKey), 0)
        XCTAssertNil(service.storeHygieneRecord.lastSuccess(of: .historyPurge, by: .storeMaintenance))

        // Still due: its one step takes the last two, and it has caught up.
        let second = await service.runStoreHygieneSteps(in: context)

        XCTAssertEqual(second[.historyPurge], .done)
        XCTAssertEqual(try transactionTimestamps(in: context).count, 0)
        XCTAssertGreaterThan(scheduleDefaults.double(forKey: cadenceKey), 0)
        XCTAssertNotNil(service.storeHygieneRecord.lastSuccess(of: .historyPurge, by: .storeMaintenance))
    }

    /// The passes' own success is recorded by the 6-hour path too.
    ///
    /// Revert-check: `storeHygieneRecord.recordSuccess(.maintenancePasses, by: .storeMaintenance)`
    /// in `runStoreMaintenanceIfDue(in:)`.
    func testRunStoreMaintenanceIfDue_completed_recordsThePassesSuccessByThe6HourPath() async throws {
        let context = testStack.newBackgroundContext()
        let service = makeService()

        _ = await service.runStoreMaintenanceIfDue(in: context)

        XCTAssertNotNil(service.storeHygieneRecord.lastSuccess(of: .maintenancePasses, by: .storeMaintenance))
        XCTAssertNil(service.storeHygieneRecord.lastSuccess(of: .maintenancePasses, by: .dailyTask))
    }

    /// Revert-check: the `.databaseMaintenanceEnabled` guard in `runStoreHygieneSteps(in:)`.
    func testRunStoreHygieneSteps_maintenanceDisabledByRemoteConfig_runsNoStep() async throws {
        let context = testStack.newBackgroundContext()
        try saveMessages(["old"], in: context)
        let before = try transactionTimestamps(in: context).count
        clock.set(Date().addingTimeInterval(PersistentHistoryPurger.retention + 60))
        let service = makeService(maintenanceEnabled: false)

        let results = await service.runStoreHygieneSteps(in: context)

        XCTAssertEqual(results, [:])
        XCTAssertEqual(try transactionTimestamps(in: context).count, before)
    }

    func testHygieneOnlyRun_busyCoordinatorSkipsAndRemainsDue() async {
        let service = makeService()
        DataCleanupService.IncrementalCleanupSchedule.markRun(defaults: scheduleDefaults)
        let coordinator = StoreMaintenanceCoordinator(syncRunCoordinator: SyncRunCoordinator())
        let gate = HygieneTestGate()
        let started = expectation(description: "maintenance is held")
        let answered = expectation(description: "opportunistic request returns while busy")
        let held = Task {
            await coordinator.runExclusivelyWhenStoreIsIdle(operationName: "held") {
                started.fulfill()
                await gate.wait()
                return true
            }
        }
        await fulfillment(of: [started], timeout: 2)
        let request = Task {
            let outcome = await service.runStoreMaintenanceIfDue(exclusiveRunner: coordinator)
            answered.fulfill()
            return outcome
        }
        await fulfillment(of: [answered], timeout: 2)
        await gate.open()
        let refused = await request.value
        _ = await held.value

        XCTAssertEqual(refused, .notAdmitted)
        XCTAssertEqual(scheduleDefaults.double(forKey: DataCleanupService.storeHygieneCadenceKey(for: .historyPurge)), 0)
        let retried = await service.runStoreMaintenanceIfDue(exclusiveRunner: coordinator)
        XCTAssertEqual(retried, .hygieneOnly)
        XCTAssertGreaterThan(scheduleDefaults.double(forKey: DataCleanupService.storeHygieneCadenceKey(for: .historyPurge)), 0)
    }

    func testHygieneDisabledWithPassesNotDue_doesNotWaitForBoundary() async throws {
        let service = makeService(maintenanceEnabled: false)
        DataCleanupService.IncrementalCleanupSchedule.markRun(defaults: scheduleDefaults)
        let boundary = SyncRunCoordinator()
        let started = await boundary.beginRun(kind: .foregroundIncremental)
        let active = try XCTUnwrap(started)
        let coordinator = StoreMaintenanceCoordinator(syncRunCoordinator: boundary)
        let answered = expectation(description: "disabled hygiene returns without the boundary")
        let request = Task {
            let result = await service.runStoreMaintenanceIfDue(exclusiveRunner: coordinator)
            answered.fulfill()
            return result
        }
        await fulfillment(of: [answered], timeout: 2)
        await boundary.endRun(active)
        let outcome = await request.value
        XCTAssertEqual(outcome, .notDue)
        XCTAssertEqual(scheduleDefaults.double(forKey: DataCleanupService.storeHygieneCadenceKey(for: .historyPurge)), 0)
    }

    func testHygieneOnlyRun_stepWithMoreToDoRetriesWithoutRepeatingPasses() async {
        let script = HygienePurgeScript()
        let service = makeService(purgeHistoryInSteps: { _, _ in await script.run() })
        DataCleanupService.IncrementalCleanupSchedule.markRun(defaults: scheduleDefaults)
        let coordinator = StoreMaintenanceCoordinator(syncRunCoordinator: SyncRunCoordinator())
        let key = DataCleanupService.storeHygieneCadenceKey(for: .historyPurge)

        let first = await service.runStoreMaintenanceIfDue(exclusiveRunner: coordinator)
        XCTAssertEqual(first, .hygieneOnly)
        XCTAssertEqual(scheduleDefaults.double(forKey: key), 0, "More work remains due")
        let second = await service.runStoreMaintenanceIfDue(exclusiveRunner: coordinator)
        XCTAssertEqual(second, .hygieneOnly)
        XCTAssertGreaterThan(scheduleDefaults.double(forKey: key), 0)
        let third = await service.runStoreMaintenanceIfDue(exclusiveRunner: coordinator)
        XCTAssertEqual(third, .notDue)
        let count = await script.count
        XCTAssertEqual(count, 2)
        XCTAssertNil(service.storeHygieneRecord.lastSuccess(of: .maintenancePasses, by: .storeMaintenance))
    }

    // MARK: - Helpers

    private func makeService(
        maintenanceEnabled: Bool = true,
        purgeHistoryInSteps: (@Sendable (Date, NSManagedObjectContext) async -> PersistentHistoryPurger.PassOutcome)? = nil
    ) -> DataCleanupService {
        let coreDataStack = CoreDataStack(persistentContainerForTesting: testStack.persistentContainer)
        let me = Self.me
        let flags = InMemoryMigrationFlagStore()
        flags.set(true, forKey: DataCleanupService.participantSetSplitMigrationKey)
        flags.set(true, forKey: DataCleanupService.rfc2047HeaderTextRepairKey)
        let clock = self.clock!
        return DataCleanupService(
            coreDataStack: coreDataStack,
            conversationManager: ConversationManager(currentUserEmail: { me }),
            conversationMutationSerializer: ConversationRollupMutationSerializer(),
            migrationFlags: flags,
            identityAliasProvider: { _ in [me] },
            maintenanceScheduleDefaults: scheduleDefaults,
            announceCleanupFinished: {},
            // Not the shared provider: a flag turned off there would make every test here
            // pass without reaching a step.
            remoteConfig: StaticRemoteConfigProvider(flags: [.databaseMaintenanceEnabled: maintenanceEnabled]),
            storeHygieneNow: { clock.now },
            // A record of the test's own: `.shared` is one for every suite in the process.
            storeHygieneRecord: StoreHygieneRecord(defaults: scheduleDefaults),
            purgeHistoryInSteps: purgeHistoryInSteps ?? { cutoff, context in
                await PersistentHistoryPurger.purgeInSteps(olderThan: cutoff, in: context)
            }
        )
    }

    private func saveMessages(_ ids: [String], in context: NSManagedObjectContext) throws {
        for id in ids {
            try context.performAndWait {
                _ = MessageBuilder().withId(id).build(in: context)
                try context.save()
            }
            Thread.sleep(forTimeInterval: 0.005)
        }
    }

    /// Whatever the stack's setup recorded, so a test counts its own transactions alone.
    private func purgeEverything(in context: NSManagedObjectContext) throws {
        try context.performAndWait {
            _ = try context.execute(NSPersistentHistoryChangeRequest.deleteHistory(before: Date().addingTimeInterval(60)))
        }
        XCTAssertEqual(try transactionTimestamps(in: context).count, 0)
    }

    private func transactionTimestamps(in context: NSManagedObjectContext) throws -> [Date] {
        try context.performAndWait {
            let request = NSPersistentHistoryChangeRequest.fetchHistory(after: .distantPast)
            request.resultType = .transactionsOnly
            let result = try context.execute(request) as? NSPersistentHistoryResult
            return ((result?.result as? [NSPersistentHistoryTransaction]) ?? []).map(\.timestamp)
        }
    }
}

private actor HygieneTestGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var isOpen = false
    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func open() {
        isOpen = true
        continuation?.resume()
        continuation = nil
    }
}

private actor HygienePurgeScript {
    private(set) var count = 0
    func run() -> PersistentHistoryPurger.PassOutcome {
        count += 1
        return count == 1 ? .stepLimitReached(steps: 1) : .caughtUp(steps: 1)
    }
}

/// The hygiene steps' clock, moved by the test.
///
/// `@unchecked Sendable`: `date` is read and written only under `lock`.
private final class HygieneClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date

    init(_ date: Date) {
        self.date = date
    }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return date
    }

    func set(_ newDate: Date) {
        lock.lock()
        date = newDate
        lock.unlock()
    }

    func advance(by interval: TimeInterval) {
        lock.lock()
        date = date.addingTimeInterval(interval)
        lock.unlock()
    }
}
