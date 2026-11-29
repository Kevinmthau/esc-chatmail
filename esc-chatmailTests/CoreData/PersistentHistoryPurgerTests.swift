import XCTest
import CoreData
@testable import esc_chatmail

/// The stepped persistent-history purge, against the SQLite-backed test stack (an in-memory
/// store records no history). Each save is one history transaction; the saves are spaced a
/// few milliseconds apart so that no two transactions share a timestamp unless a test wants
/// them to.
final class PersistentHistoryPurgerTests: XCTestCase {
    private var stack: TestCoreDataStack!
    private var context: NSManagedObjectContext!

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack(storeKind: .sqlite)
        context = stack.newBackgroundContext()
    }

    override func tearDown() {
        context = nil
        stack = nil
        super.tearDown()
    }

    func testPurgeInSteps_removesHistoryBeforeTheCutoff_andKeepsTheRest() async throws {
        try saveMessages(count: 2, prefix: "old")
        let cutoff = Date()
        try await Task.sleep(nanoseconds: 20_000_000)
        let before = try transactionCount()
        try saveMessages(count: 2, prefix: "new")

        let outcome = await PersistentHistoryPurger.purgeInSteps(olderThan: cutoff, in: context)

        XCTAssertGreaterThanOrEqual(before, 2)
        XCTAssertEqual(outcome, .caughtUp(steps: 1))
        XCTAssertEqual(try transactionCount(), 2, "Only the two saves after the cutoff are left")
    }

    /// Six transactions, two a step.
    ///
    /// Revert-check: the `countIndex` clamp in `PersistentHistoryPurger.stepEnds`. Without it
    /// one step deletes all six.
    func testPurgeInSteps_boundsEachStepByTransactionCount() async throws {
        try purgeEverything()
        try saveMessages(count: 6, prefix: "count")

        let outcome = await PersistentHistoryPurger.purgeInSteps(
            olderThan: Date().addingTimeInterval(60),
            in: context,
            maximumTransactionsPerStep: 2
        )

        XCTAssertEqual(outcome, .caughtUp(steps: 3))
        XCTAssertEqual(try transactionCount(), 0)
    }

    /// Three transactions 60 ms apart, a step spanning 30 ms: one a step.
    ///
    /// Revert-check: `oldest.addingTimeInterval(stepSpan)` in `PersistentHistoryPurger.stepEnds`
    /// (the end taken as the cutoff alone). Without it one step deletes all three.
    func testPurgeInSteps_boundsEachStepBySpan() async throws {
        try purgeEverything()
        for index in 0..<3 {
            try saveMessages(count: 1, prefix: "span-\(index)")
            try await Task.sleep(nanoseconds: 60_000_000)
        }

        let outcome = await PersistentHistoryPurger.purgeInSteps(
            olderThan: Date(),
            in: context,
            stepSpan: 0.03
        )

        XCTAssertEqual(outcome, .caughtUp(steps: 3))
        XCTAssertEqual(try transactionCount(), 0)
    }

    /// A pass stops at its step limit; the next pass goes on from where it stopped.
    func testPurgeInSteps_stepLimit_leavesTheRestToTheNextPass() async throws {
        try purgeEverything()
        try saveMessages(count: 6, prefix: "limit")
        let cutoff = Date().addingTimeInterval(60)

        let first = await PersistentHistoryPurger.purgeInSteps(
            olderThan: cutoff,
            in: context,
            maximumSteps: 2,
            maximumTransactionsPerStep: 2
        )
        let leftAfterFirst = try transactionCount()
        let second = await PersistentHistoryPurger.purgeInSteps(
            olderThan: cutoff,
            in: context,
            maximumSteps: 2,
            maximumTransactionsPerStep: 2
        )

        XCTAssertEqual(first, .stepLimitReached(steps: 2))
        XCTAssertEqual(leftAfterFirst, 2)
        XCTAssertEqual(second, .caughtUp(steps: 1))
        XCTAssertEqual(try transactionCount(), 0)
    }

    /// Revert-check: both `Task.isCancelled` guards in `PersistentHistoryPurger.purgeInSteps`
    /// together; either one alone still stops the pass before its first delete.
    func testPurgeInSteps_cancelledBeforeAStep_purgesNothing() async throws {
        try saveMessages(count: 3, prefix: "cancel")
        let before = try transactionCount()
        let context = self.context!

        let outcome = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await PersistentHistoryPurger.purgeInSteps(
                olderThan: Date().addingTimeInterval(60),
                in: context
            )
        }.value

        XCTAssertEqual(outcome, .cancelled(steps: 0))
        XCTAssertEqual(try transactionCount(), before)
    }

    /// Cancelled between two steps, the pass stops there: the first step's transactions are
    /// gone and every later one, the newest included, is kept.
    ///
    /// Revert-check: the `guard !Task.isCancelled` inside the step loop of
    /// `PersistentHistoryPurger.purgeInSteps`. Without it the pass goes on to the cutoff.
    func testPurgeInSteps_cancelledAfterTheFirstStep_stopsThere_andKeepsTheNewestHistory() async throws {
        try purgeEverything()
        try saveMessages(count: 6, prefix: "between")
        let written = try transactionTimestamps()
        let context = self.context!

        let outcome = await Task {
            await PersistentHistoryPurger.purgeInSteps(
                olderThan: Date().addingTimeInterval(60),
                in: context,
                maximumTransactionsPerStep: 2,
                afterEachStep: { steps in
                    if steps == 1 { withUnsafeCurrentTask { $0?.cancel() } }
                }
            )
        }.value

        XCTAssertEqual(outcome, .cancelled(steps: 1))
        XCTAssertEqual(try transactionTimestamps(), Array(written.dropFirst(2)))
    }

    /// Revert-check: the `hasAttachedStore` guard in `PersistentHistoryPurger.transactionTimestamps`.
    /// Without it the read finds nothing on a coordinator with no store, which reads as
    /// caught up.
    func testPurgeInSteps_noStoreAttached_readsAndDeletesNothing() async throws {
        let detached = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        detached.persistentStoreCoordinator = NSPersistentStoreCoordinator(
            managedObjectModel: stack.persistentContainer.managedObjectModel
        )

        let outcome = await PersistentHistoryPurger.purgeInSteps(
            olderThan: Date().addingTimeInterval(60),
            in: detached
        )

        XCTAssertEqual(outcome, .storeNotAttached)
    }

    /// An in-memory store records no history and refuses a history request: the pass reports
    /// the failure without throwing, so the cleanup that called it goes on.
    func testPurgeInSteps_storeWithoutHistory_failsWithoutThrowing() async throws {
        let memoryStack = TestCoreDataStack()
        let memoryContext = memoryStack.newBackgroundContext()

        let outcome = await PersistentHistoryPurger.purgeInSteps(
            olderThan: Date().addingTimeInterval(60),
            in: memoryContext
        )

        XCTAssertEqual(outcome, .failed(steps: 0))
    }

    // MARK: - Planning the steps

    /// Transactions that share a timestamp go in one step, and the step still moves past
    /// them: a step end equal to the oldest timestamp would delete nothing and plan the same
    /// step for good.
    ///
    /// Revert-check: `oldest.addingTimeInterval(0.001)` in `PersistentHistoryPurger.stepEnds`
    /// (the end taken as the count's timestamp alone). The planner then never finishes, so the
    /// check is made with a planner that stops after 10 ends.
    func testStepEnds_manyTransactionsShareTheOldestTimestamp_theStepMovesPastThem() {
        let shared = Date(timeIntervalSince1970: 1_800_000_000)
        let timestamps = Array(repeating: shared, count: 5) + [shared.addingTimeInterval(10)]

        let ends = PersistentHistoryPurger.stepEnds(
            for: timestamps,
            cutoff: shared.addingTimeInterval(100),
            maximumTransactionsPerStep: 2,
            stepSpan: 86_400
        )

        XCTAssertEqual(ends, [shared.addingTimeInterval(0.001), shared.addingTimeInterval(100)])
    }

    func testStepEnds_noTransactionsBeforeTheCutoff_plansNothing() {
        XCTAssertEqual(
            PersistentHistoryPurger.stepEnds(
                for: [],
                cutoff: Date(timeIntervalSince1970: 1_800_000_000),
                maximumTransactionsPerStep: 500,
                stepSpan: 86_400
            ),
            []
        )
    }

    /// A long history in day-sized steps: one end a day, the last at the cutoff.
    func testStepEnds_aWeekOfOneTransactionADay_planOneStepADay() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let timestamps = (0..<7).map { start.addingTimeInterval(TimeInterval($0) * 86_400) }
        let cutoff = start.addingTimeInterval(7 * 86_400)

        let ends = PersistentHistoryPurger.stepEnds(
            for: timestamps,
            cutoff: cutoff,
            maximumTransactionsPerStep: 500,
            stepSpan: 86_400
        )

        XCTAssertEqual(ends, (1...7).map { start.addingTimeInterval(TimeInterval($0) * 86_400) })
    }

    // MARK: - Helpers

    /// One save, so one transaction, per message.
    private func saveMessages(count: Int, prefix: String) throws {
        for index in 0..<count {
            try context.performAndWait {
                _ = MessageBuilder().withId("\(prefix)-\(index)").build(in: context)
                try context.save()
            }
            Thread.sleep(forTimeInterval: 0.005)
        }
    }

    private func transactionTimestamps() throws -> [Date] {
        try context.performAndWait {
            let request = NSPersistentHistoryChangeRequest.fetchHistory(after: .distantPast)
            request.resultType = .transactionsOnly
            let result = try context.execute(request) as? NSPersistentHistoryResult
            return ((result?.result as? [NSPersistentHistoryTransaction]) ?? []).map(\.timestamp).sorted()
        }
    }

    private func transactionCount() throws -> Int {
        try context.performAndWait {
            let request = NSPersistentHistoryChangeRequest.fetchHistory(after: .distantPast)
            request.resultType = .transactionsOnly
            let result = try context.execute(request) as? NSPersistentHistoryResult
            return (result?.result as? [NSPersistentHistoryTransaction])?.count ?? 0
        }
    }

    /// Whatever the stack's setup recorded, so a test counts its own transactions alone.
    private func purgeEverything() throws {
        try context.performAndWait {
            _ = try context.execute(NSPersistentHistoryChangeRequest.deleteHistory(before: Date().addingTimeInterval(60)))
        }
        XCTAssertEqual(try transactionCount(), 0)
    }
}
