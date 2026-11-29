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

        let summary = record.launchSummary(now: Self.now)

        XCTAssertTrue(summary.contains("maintenancePasses: storeMaintenance 5h, dailyTask never"), summary)
        XCTAssertTrue(summary.contains("historyPurge: storeMaintenance never, dailyTask never"), summary)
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
