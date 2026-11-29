import XCTest
@testable import esc_chatmail

/// A cadence kept as a wall-clock stamp is due again once the stamp is more than a few minutes
/// in the future, which is what a clock set back makes of it (architecture review 2026-11,
/// gap-wall-clock-time#3): until then each check waited for as long as the clock went back.
final class WallClockCadenceTests: XCTestCase {
    private let now: TimeInterval = 1_800_000_000
    private let day: TimeInterval = 86_400

    /// Revert-check: dropping the `elapsed < -futureTolerance` branch from
    /// `WallClockCadence.isDue` fails this test's day-ahead stamp.
    func testIsDue_aStampBeyondTheTolerance_isDue_andOneWithinIt_isNot() {
        XCTAssertTrue(WallClockCadence.isDue(lastRun: now + day, interval: 3_600, now: now))
        XCTAssertTrue(WallClockCadence.isDue(
            lastRun: now + WallClockCadence.futureTolerance + 1, interval: 3_600, now: now
        ))
        XCTAssertFalse(
            WallClockCadence.isDue(lastRun: now + 60, interval: 3_600, now: now),
            "A clock a minute ahead is an NTP correction, not a clock set back"
        )
        XCTAssertFalse(WallClockCadence.isDue(lastRun: now - 60, interval: 3_600, now: now))
        XCTAssertTrue(WallClockCadence.isDue(lastRun: now - 3_600, interval: 3_600, now: now))
        XCTAssertTrue(WallClockCadence.isDue(lastRun: 0, interval: 3_600, now: now), "Never run")
    }

    /// Revert-check: putting back `now - lastRun >= interval` in
    /// `DataCleanupService.IncrementalCleanupSchedule.isDue` (in place of `WallClockCadence.isDue`)
    /// fails this test.
    func testIncrementalCleanupSchedule_aStampADayAhead_isDue() throws {
        let suiteName = "WallClockCadenceTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(now + day, forKey: DataCleanupService.IncrementalCleanupSchedule.lastRunTimeKey)

        XCTAssertTrue(DataCleanupService.IncrementalCleanupSchedule.isDue(
            now: Date(timeIntervalSince1970: now),
            defaults: defaults
        ))
    }

    /// Revert-check: putting back `elapsed < requiredInterval` in
    /// `IncrementalSyncOrchestrator.shouldSkipLabelReconciliation` (in place of
    /// `WallClockCadence.isDue`) fails this test.
    func testShouldSkipLabelReconciliation_aStampADayAhead_runsIt() {
        for noHistoryChanges in [true, false] {
            XCTAssertFalse(IncrementalSyncOrchestrator.shouldSkipLabelReconciliation(
                noHistoryChanges: noHistoryChanges,
                lastReconciliation: now + day,
                now: now
            ), "noHistoryChanges: \(noHistoryChanges)")
        }
    }

    /// Revert-check: putting back `now - lastRefresh >= Self.ttl` in
    /// `SendAsAliasRefreshPolicy.shouldRefresh` (in place of `WallClockCadence.isDue`) fails this
    /// test.
    func testSendAsAliasRefreshPolicy_aStampADayAhead_refreshes() throws {
        let suiteName = "WallClockCadenceTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let now = self.now
        let future = SendAsAliasRefreshPolicy(userDefaults: defaults, now: { Date(timeIntervalSince1970: now + 86_400) })
        future.recordSuccessfulRefresh(accountEmail: "person@example.com")

        let policy = SendAsAliasRefreshPolicy(userDefaults: defaults, now: { Date(timeIntervalSince1970: now) })

        XCTAssertTrue(policy.shouldRefresh(accountEmail: "person@example.com"))
    }

    /// A `processing` row whose attempt is dated a day ahead is stuck, not fresh; one attempted
    /// a minute ago is not.
    ///
    /// Revert-check: dropping the `lastAttempt > %@` disjunct from
    /// `PendingActionsManager.stuckProcessingPredicate` fails this test.
    func testStuckProcessingPredicate_anAttemptADayAhead_isStuck() {
        let now = Date(timeIntervalSince1970: self.now)
        let predicate = PendingActionsManager.stuckProcessingPredicate(
            staleProcessingCutoff: now.addingTimeInterval(-600),
            now: now
        )
        let ahead: NSDictionary = ["status": "processing", "lastAttempt": now.addingTimeInterval(day)]
        let recent: NSDictionary = ["status": "processing", "lastAttempt": now.addingTimeInterval(-60)]
        let pending: NSDictionary = ["status": "pending", "lastAttempt": now.addingTimeInterval(day)]

        XCTAssertTrue(predicate.evaluate(with: ahead))
        XCTAssertFalse(predicate.evaluate(with: recent))
        XCTAssertFalse(predicate.evaluate(with: pending))
    }

    /// Counting more `processing` rows as stuck makes more rows run again, which is safe only
    /// because every pending action is a label change and no send is ever one.
    ///
    /// HONEST SCOPE: from source. It pins that `ActionExecutor` calls no `sendMessage` and only
    /// Gmail's label calls, and that the one file that makes a `PendingAction` row is
    /// `PendingActionEnqueue`, which only files under `Services/PendingActions` use; a send
    /// added to the executor, or a row made anywhere else, fails it.
    func testStuckRecovery_reprocessesOnlyLabelChanges_neverASend() throws {
        let executor = try repositorySource("esc-chatmail/Services/PendingActions/ActionExecutor.swift")
        XCTAssertFalse(executor.contains("sendMessage"), "A pending action must never send")
        XCTAssertTrue(executor.contains("modifyMessage(") && executor.contains("batchModify("))
        let rowMaker = try NSRegularExpression(pattern: #"(?<![A-Za-z0-9_])PendingAction\(context:"#)
        for path in try repositorySwiftFilePaths(under: "esc-chatmail") {
            let source = try repositorySource(path)
            let range = NSRange(source.startIndex..., in: source)
            if rowMaker.firstMatch(in: source, range: range) != nil {
                XCTAssertTrue(path.hasSuffix("/PendingActionEnqueue.swift"), "\(path) makes a pending action row")
            }
            if source.contains("PendingActionEnqueue") {
                XCTAssertTrue(
                    path.hasPrefix("esc-chatmail/Services/PendingActions/"),
                    "\(path) stages a pending action"
                )
            }
        }
    }
}
