import XCTest
@testable import esc_chatmail

/// `StoreHygieneRecord`: when each store-hygiene job last succeeded by each path, as the
/// diagnostics report and the launch log give it. A defaults suite of its own per test.
final class StoreHygieneRecordTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var record: StoreHygieneRecord!

    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() {
        super.setUp()
        suiteName = "StoreHygieneRecordTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        record = StoreHygieneRecord(defaults: defaults)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        record = nil
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testRecordSuccess_isReadBackForThatJobAndPathAlone() {
        let at = Self.now.addingTimeInterval(-90)

        record.recordSuccess(.historyPurge, by: .storeMaintenance, at: at)

        XCTAssertEqual(record.lastSuccess(of: .historyPurge, by: .storeMaintenance), at)
        XCTAssertNil(record.lastSuccess(of: .historyPurge, by: .dailyTask))
        XCTAssertNil(record.lastSuccess(of: .analyze, by: .storeMaintenance))
    }

    /// Every job and path is in the report: seconds since its success, or null where it never
    /// succeeded, which is what a device whose daily tasks never run looks like.
    func testJSONObject_givesEveryJobAndPath_agesInSecondsOrNull() throws {
        record.recordSuccess(.historyPurge, by: .storeMaintenance, at: Self.now.addingTimeInterval(-3_600))
        record.recordSuccess(.analyze, by: .dailyTask, at: Self.now.addingTimeInterval(-90.7))

        let object = record.jsonObject(now: Self.now)

        XCTAssertEqual(Set(object.keys), Set(StoreHygieneRecord.Job.allCases.map(\.rawValue)))
        let purge = try XCTUnwrap(object["historyPurge"] as? [String: Any])
        XCTAssertEqual(purge["storeMaintenance"] as? Int, 3_600)
        XCTAssertTrue(purge["dailyTask"] is NSNull)
        let analyze = try XCTUnwrap(object["analyze"] as? [String: Any])
        XCTAssertEqual(analyze["dailyTask"] as? Int, 90)
        XCTAssertTrue(analyze["storeMaintenance"] is NSNull)
        let sweeps = try XCTUnwrap(object["orphanFileSweeps"] as? [String: Any])
        XCTAssertEqual(Set(sweeps.keys), Set(StoreHygieneRecord.Path.allCases.map(\.rawValue)))
    }

    func testLaunchSummary_namesEachJobsAgeInHours_orNever() {
        record.recordSuccess(.maintenancePasses, by: .storeMaintenance, at: Self.now.addingTimeInterval(-5 * 3_600 - 10))

        let summary = record.launchSummary(now: Self.now).text

        XCTAssertTrue(summary.contains("maintenancePasses: storeMaintenance 5h, dailyTask never"), summary)
        XCTAssertTrue(summary.contains("historyPurge: storeMaintenance never, dailyTask never"), summary)
    }

    /// A new install's first launches warn of nothing it has had no chance to run: a job
    /// that never succeeded is measured from the first summary.
    ///
    /// Revert-check: measuring a never-succeeded job from `.distantPast` instead of the first
    /// summary's stamp in `StoreHygieneRecord.launchSummary` (every job is overdue at once).
    func testLaunchSummary_firstLaunch_isOverdueForNothing() {
        let summary = record.launchSummary(now: Self.now)

        XCTAssertEqual(summary.overdueJobs, [])
        XCTAssertFalse(summary.text.contains("Overdue"), summary.text)
        XCTAssertEqual(defaults.double(forKey: StoreHygieneRecord.firstLaunchSummaryKey), Self.now.timeIntervalSince1970)
    }

    /// Three days after the first summary, a job no path has recorded is overdue, and one
    /// that either path recorded within them is not.
    ///
    /// Revert-check: the `overdueAge` comparison in `StoreHygieneRecord.launchSummary`
    /// (answer no job overdue and a device whose hygiene never runs logs only at info).
    func testLaunchSummary_noSuccessInMoreThanThreeDays_isOverdue() {
        _ = record.launchSummary(now: Self.now)
        let later = Self.now.addingTimeInterval(StoreHygieneRecord.overdueAge + 60)
        record.recordSuccess(.historyPurge, by: .storeMaintenance, at: later.addingTimeInterval(-3_600))
        record.recordSuccess(.analyze, by: .dailyTask, at: later.addingTimeInterval(-StoreHygieneRecord.overdueAge - 1))

        let summary = record.launchSummary(now: later)

        XCTAssertEqual(summary.overdueJobs, [.maintenancePasses, .orphanFileSweeps, .analyze])
        XCTAssertTrue(summary.text.contains("Overdue: maintenancePasses, orphanFileSweeps, analyze"), summary.text)
    }

    /// Content eviction is never judged overdue, though no path has recorded it in months:
    /// only the 6-hour run runs it, and a backlog's runs each end with more to do. Its age is
    /// still in the line.
    ///
    /// Revert-check: the `isJudgedOverdue` guard in `StoreHygieneRecord.launchSummary`
    /// (content eviction is overdue and the launch line is a warning).
    func testLaunchSummary_contentEvictionNeverRecorded_isNotOverdue() {
        _ = record.launchSummary(now: Self.now)
        let later = Self.now.addingTimeInterval(90 * 24 * 60 * 60)
        for job in StoreHygieneRecord.Job.allCases where job != .contentEviction {
            record.recordSuccess(job, by: .dailyTask, at: later.addingTimeInterval(-3_600))
        }

        let summary = record.launchSummary(now: later)

        XCTAssertEqual(summary.overdueJobs, [])
        XCTAssertFalse(summary.text.contains("Overdue"), summary.text)
        XCTAssertTrue(summary.text.contains("contentEviction: storeMaintenance never, dailyTask never"), summary.text)
    }

    /// The report carries the record under `storeHygiene`, whatever `health` holds.
    ///
    /// Revert-check: `report["storeHygiene"] = storeHygiene` in `DiagnosticsReport.makeData`.
    func testDiagnosticsReport_carriesTheRecordUnderStoreHygiene() throws {
        record.recordSuccess(.historyPurge, by: .dailyTask, at: Self.now.addingTimeInterval(-60))

        let data = DiagnosticsReport.makeData(
            records: [],
            appVersion: "1",
            appBuild: "1",
            osVersion: "test",
            generatedAt: Self.now,
            backgroundRuns: [],
            health: ["availability": "signedOut"],
            storeHygiene: record.jsonObject(now: Self.now)
        )

        let report = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let hygiene = try XCTUnwrap(report["storeHygiene"] as? [String: Any])
        let purge = try XCTUnwrap(hygiene["historyPurge"] as? [String: Any])
        XCTAssertEqual(purge["dailyTask"] as? Int, 60)
    }
}
