import XCTest
@testable import esc_chatmail

/// When a run's summary is a warning (architecture review 2026-11, observability-errors#5), and
/// that the budgets and signposts are wired where they are meant to be. The budgets are Kevin's
/// tuning defaults (2026-11-29) and choose a log level only.
final class SyncRunDurationPolicyTests: XCTestCase {
    /// Revert-check: changing any one budget in `SyncRunDurationPolicy.Budget.seconds` fails
    /// the assertion that names it.
    func testBudgets_areTheAgreedDefaults() {
        XCTAssertEqual(SyncRunDurationPolicy.Budget.foregroundSync.seconds, 20)
        XCTAssertEqual(SyncRunDurationPolicy.Budget.appRefreshSync.seconds, 25)
        XCTAssertEqual(SyncRunDurationPolicy.Budget.processingSync.seconds, 300)
        XCTAssertEqual(SyncRunDurationPolicy.Budget.maintenance.seconds, 60)
        XCTAssertEqual(SyncRunDurationPolicy.Budget.launch.seconds, 2)
    }

    /// Over is strictly over, and no budget is never over.
    ///
    /// Revert-check: `>=` in `SyncRunDurationPolicy.isOverBudget` fails the second assertion;
    /// answering true for a nil budget fails the last.
    func testIsOverBudget_strictlyOver_andNeverWithoutABudget() {
        XCTAssertTrue(SyncRunDurationPolicy.isOverBudget(20.001, budget: .foregroundSync))
        XCTAssertFalse(SyncRunDurationPolicy.isOverBudget(20, budget: .foregroundSync))
        XCTAssertFalse(SyncRunDurationPolicy.isOverBudget(1_000, budget: nil))
    }

    /// The suffix names the budget and nothing else.
    func testOverBudgetSuffix_namesTheBudget() {
        XCTAssertEqual(SyncRunDurationPolicy.overBudgetSuffix(.appRefreshSync), " overBudget=appRefreshSync/25s")
    }

    /// The expiry warning is built from the task's app-made name and numbers.
    func testExpiryMessage_namesTheTaskTheElapsedTimeAndTheBudget() {
        XCTAssertEqual(
            BackgroundTaskExpiryReport.message(task: "processing", elapsed: 299.5, budget: .processingSync),
            "Background task processing expired after 299.500s (budget processingSync 300s)"
        )
        XCTAssertEqual(
            BackgroundTaskExpiryReport.message(task: "database.analyze", elapsed: -1, budget: nil),
            "Background task database.analyze expired after 0.000s"
        )
    }

    /// The incremental sync's recorder is judged by the run's budget, a background task binds
    /// its own around the run it starts, and an initial sync is judged by none.
    ///
    /// Revert-check: dropping the `withValue(durationBudget)` binding from
    /// `SyncEngine.performIncrementalSyncForBackground`, or the `budget:` argument from
    /// `IncrementalSyncOrchestrator`'s recorder, fails this; so does giving
    /// `InitialSyncOrchestrator`'s recorder one.
    ///
    /// HONEST SCOPE: read from source; no run is timed.
    func testBudgets_areWiredWhereEachRunIsRecorded() throws {
        let incremental = try repositorySource("esc-chatmail/Services/Sync/IncrementalSyncOrchestrator.swift")
        XCTAssertTrue(incremental.contains("budget: SyncRunDurationPolicy.currentSyncBudget"))
        let initial = try repositorySource("esc-chatmail/Services/Sync/InitialSyncOrchestrator.swift")
        XCTAssertTrue(initial.contains("SyncTimingRecorder(syncType: \"initial\", runStartedAt: syncStartTime)"))
        let engine = try repositorySource("esc-chatmail/Services/Sync/SyncEngine.swift")
        let background = try XCTUnwrap(engine.range(of: "func performIncrementalSyncForBackground("))
        let body = String(engine[background.upperBound...].prefix(1_500))
        let binding = try XCTUnwrap(body.range(of: "SyncRunDurationPolicy.$currentSyncBudget.withValue(durationBudget)"))
        let prepare = try XCTUnwrap(body.range(of: "await prepareIncrementalSync("))
        XCTAssertLessThan(binding.lowerBound, prepare.lowerBound, "The run's task is made inside the binding")
    }

    /// Ending the maintenance interval adds no suspension between the operation's return and
    /// `endRun`: the run boundary opens as it did before.
    ///
    /// Revert-check: an `await` added between the cancellation handler's block and `endRun` in
    /// `StoreMaintenanceCoordinator` fails this.
    func testStoreMaintenanceInterval_endsWithNoAwaitBeforeEndRun() throws {
        let source = try repositorySource("esc-chatmail/Services/DatabaseMaintenance/StoreMaintenanceCoordinator.swift")
        let afterValue = try XCTUnwrap(source.range(of: "_ = try? await maintenanceRun.task.value"))
        let endRun = try XCTUnwrap(source.range(of: "await syncRunCoordinator.endRun(maintenanceRun.run)"))
        // Code lines only: the comment there says why nothing is awaited.
        let between = String(source[afterValue.upperBound..<endRun.lowerBound])
            .split(separator: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        XCTAssertTrue(between.contains("AppSignposts.end(interval)"))
        XCTAssertNil(between.range(of: #"\bawait\b"#, options: .regularExpression), between)
    }
}
