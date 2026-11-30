import XCTest
@testable import esc_chatmail

/// The store's last deterministic load failure (`StoreLoadFailureRecord`), and what a
/// background launch and Share Diagnostics read of it.
final class StoreLoadFailureRecordTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "StoreLoadFailureRecordTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    private var migrationError: NSError {
        NSError(domain: NSCocoaErrorDomain, code: 134_110, userInfo: [NSLocalizedDescriptionKey: "someone@example.com"])
    }

    // Revert-check: the `earlier` count in `StoreLoadFailureRecord.recordFailure` (start
    // each failure at 1 and the count says one failure after two).
    func testRecordFailure_sameStoreAndBuildAgain_countsBoth_andKeepsTheFirstDate() throws {
        let record = StoreLoadFailureRecord(defaults: defaults, buildVersion: "100")
        let first = Date(timeIntervalSince1970: 1_800_000_000)
        let second = first.addingTimeInterval(3_600)

        record.recordFailure(storeIdentifier: "store-a", kind: .migrationFailed, storeModelOrdinal: 8, buildModelOrdinal: 9, error: migrationError, at: first)
        record.recordFailure(storeIdentifier: "store-a", kind: .migrationFailed, storeModelOrdinal: 8, buildModelOrdinal: 9, error: migrationError, at: second)

        let entry = try XCTUnwrap(record.entry())
        XCTAssertEqual(entry.count, 2)
        XCTAssertEqual(entry.firstFailureAt, first)
        XCTAssertEqual(entry.lastFailureAt, second)
        XCTAssertEqual(entry.errorDomain, NSCocoaErrorDomain)
        XCTAssertEqual(entry.errorCode, 134_110)
        XCTAssertEqual(entry.storeModelOrdinal, 8)
        XCTAssertEqual(entry.buildModelOrdinal, 9)
    }

    func testRecordFailure_anotherStore_replacesTheEntry_andCountsFromOne() throws {
        let record = StoreLoadFailureRecord(defaults: defaults, buildVersion: "100")
        record.recordFailure(storeIdentifier: "store-a", kind: .migrationFailed, storeModelOrdinal: 8, buildModelOrdinal: 9, error: migrationError)

        record.recordFailure(storeIdentifier: "store-b", kind: .storeFromNewerVersion, storeModelOrdinal: 10, buildModelOrdinal: 9, error: migrationError)

        let entry = try XCTUnwrap(record.entry())
        XCTAssertEqual(entry.storeIdentifier, "store-b")
        XCTAssertEqual(entry.kind, .storeFromNewerVersion)
        XCTAssertEqual(entry.count, 1)
    }

    // Revert-check: the store and build comparison in
    // `StoreLoadFailureRecord.matchingEntry` (drop the build's and another build, which may
    // have fixed the migration, is never let try it in the background).
    func testMatchingEntry_isForThisStoreAndThisBuildOnly() {
        StoreLoadFailureRecord(defaults: defaults, buildVersion: "100").recordFailure(
            storeIdentifier: "store-a",
            kind: .migrationFailed,
            storeModelOrdinal: 8,
            buildModelOrdinal: 9,
            error: migrationError
        )

        let sameBuild = StoreLoadFailureRecord(defaults: defaults, buildVersion: "100")
        let nextBuild = StoreLoadFailureRecord(defaults: defaults, buildVersion: "101")

        XCTAssertNotNil(sameBuild.matchingEntry(storeIdentifier: "store-a"))
        XCTAssertNil(sameBuild.matchingEntry(storeIdentifier: "store-b"), "A new store (a Reset Mailbox) is tried again")
        XCTAssertNil(sameBuild.matchingEntry(storeIdentifier: nil))
        XCTAssertNil(nextBuild.matchingEntry(storeIdentifier: "store-a"), "Another build may have fixed the migration")
    }

    func testClear_removesTheEntry() {
        let record = StoreLoadFailureRecord(defaults: defaults, buildVersion: "100")
        record.recordFailure(storeIdentifier: "store-a", kind: .migrationFailed, storeModelOrdinal: 8, buildModelOrdinal: 9, error: migrationError)

        record.clear()

        XCTAssertNil(record.entry())
        XCTAssertNil(defaults.object(forKey: StoreLoadFailureRecord.defaultsKey))
    }

    // Revert-check: `report["storeLoad"] = storeLoad` in `DiagnosticsReport.makeData`.
    func testDiagnostics_storeLoad_isOrdinalsCodesCountsAndAgesOnly() throws {
        let record = StoreLoadFailureRecord(defaults: defaults, buildVersion: "100")
        let failedAt = Date(timeIntervalSince1970: 1_800_000_000)
        record.recordFailure(
            storeIdentifier: "6B2B8F61-STORE-UUID",
            kind: .migrationFailed,
            storeModelOrdinal: 8,
            buildModelOrdinal: 9,
            error: migrationError,
            at: failedAt
        )

        let data = DiagnosticsReport.makeData(
            records: [],
            appVersion: "1.0",
            appBuild: "100",
            osVersion: "test",
            generatedAt: failedAt,
            backgroundRuns: [],
            storeLoad: record.jsonObject(now: failedAt.addingTimeInterval(120))
        )
        let report = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let storeLoad = try XCTUnwrap(report["storeLoad"] as? [String: Any])

        XCTAssertEqual(Set(storeLoad.keys), [
            "kind", "storeModelOrdinal", "buildModelOrdinal", "writtenByThisBuild", "errorDomain",
            "errorCode", "count", "secondsSinceFirstFailure", "secondsSinceLastFailure",
            "spaceRefusals", "secondsSinceLastSpaceRefusal"
        ])
        XCTAssertEqual(storeLoad["kind"] as? String, "migrationFailed")
        XCTAssertEqual(storeLoad["storeModelOrdinal"] as? Int, 8)
        XCTAssertEqual(storeLoad["errorCode"] as? Int, 134_110)
        XCTAssertEqual(storeLoad["count"] as? Int, 1)
        XCTAssertEqual(storeLoad["secondsSinceLastFailure"] as? Int, 120)
        XCTAssertEqual(storeLoad["writtenByThisBuild"] as? Bool, true)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("STORE-UUID"), "The store's identifier stays out")
        XCTAssertFalse(text.contains("example.com"), "No error message")
    }

    func testDiagnostics_noFailure_leavesTheSectionOut() throws {
        let record = StoreLoadFailureRecord(defaults: defaults, buildVersion: "100")
        let data = DiagnosticsReport.makeData(
            records: [],
            appVersion: nil,
            appBuild: nil,
            osVersion: "test",
            generatedAt: Date(),
            backgroundRuns: [],
            storeLoad: record.jsonObject()
        )
        let report = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertNil(report["storeLoad"])
    }

    func testShared_underUnitTests_isNotTheAppsPreferences() {
        StoreLoadFailureRecord.shared.recordFailure(
            storeIdentifier: "unit-test-\(UUID().uuidString)",
            kind: .migrationFailed,
            storeModelOrdinal: nil,
            buildModelOrdinal: nil,
            error: migrationError
        )
        defer { StoreLoadFailureRecord.shared.clear() }

        XCTAssertNil(UserDefaults.standard.object(forKey: StoreLoadFailureRecord.defaultsKey))
    }

    // MARK: - Background admission

    // Revert-check: each arm of `BackgroundStoreAdmission.decide` (answer `.admitted` for
    // any one and its row fails).
    func testAdmission_opensOnlyAStoreThatWouldNotMigrateAndHasNotFailed() {
        let failure = StoreLoadFailureRecord.Entry(
            storeIdentifier: "store-a",
            kind: .migrationFailed,
            storeModelOrdinal: 8,
            buildModelOrdinal: 9,
            buildVersion: "100",
            errorDomain: NSCocoaErrorDomain,
            errorCode: 134_110,
            count: 1,
            firstFailureAt: Date(),
            lastFailureAt: Date()
        )
        let noRecord: (String?) -> StoreLoadFailureRecord.Entry? = { _ in nil }
        let recordForA: (String?) -> StoreLoadFailureRecord.Entry? = { $0 == "store-a" ? failure : nil }

        XCTAssertEqual(BackgroundStoreAdmission.decide(verdict: .noStore, recordedFailure: recordForA), .admitted)
        XCTAssertEqual(BackgroundStoreAdmission.decide(verdict: .compatible(storeIdentifier: "store-b"), recordedFailure: recordForA), .admitted)
        XCTAssertEqual(
            BackgroundStoreAdmission.decide(verdict: .compatible(storeIdentifier: "store-a"), recordedFailure: recordForA),
            .declined(.earlierLoadFailure, storeOrdinal: 8)
        )
        XCTAssertEqual(
            BackgroundStoreAdmission.decide(verdict: .needsMigration(storeOrdinal: 8, storeIdentifier: "store-b"), recordedFailure: noRecord),
            .declined(.needsMigration, storeOrdinal: 8)
        )
        XCTAssertEqual(
            BackgroundStoreAdmission.decide(verdict: .newer(storeOrdinal: 10, storeIdentifier: nil), recordedFailure: noRecord),
            .declined(.newerStore, storeOrdinal: 10)
        )
        XCTAssertEqual(BackgroundStoreAdmission.decide(verdict: .unreadable, recordedFailure: noRecord), .declined(.unreadable, storeOrdinal: nil))
    }
}
