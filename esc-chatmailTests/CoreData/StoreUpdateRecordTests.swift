import XCTest
@testable import esc_chatmail

/// The record of a store whose update started and was not seen to finish (`StoreUpdateRecord`):
/// one entry, for one store, kept across launches until a load that attaches the store removes
/// it. What reads it and writes it is pinned where it is used (`StoreMigrationPreflightTests`,
/// `BackgroundLaunchEntryTests`, `ForegroundStoreLoaderTests`, `SystemLabelFlagsV10MigrationTests`).
final class StoreUpdateRecordTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "StoreUpdateRecordTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    /// Revert-check: the `storeIdentifier` comparison in `StoreUpdateRecord.isUnfinished`
    /// (answer whether any entry exists: a Reset Mailbox's new store reads as one to migrate).
    func testIsUnfinished_namesOnlyTheMarkedStore_untilCleared() {
        let record = StoreUpdateRecord(defaults: defaults)
        XCTAssertFalse(record.isUnfinished(storeIdentifier: "store-a"))

        record.markStarted(storeIdentifier: "store-a")

        XCTAssertTrue(record.isUnfinished(storeIdentifier: "store-a"))
        XCTAssertFalse(record.isUnfinished(storeIdentifier: "store-b"))
        XCTAssertTrue(StoreUpdateRecord(defaults: defaults).isUnfinished(storeIdentifier: "store-a"), "Kept across launches")

        record.clear()

        XCTAssertNil(record.entry())
        XCTAssertFalse(record.isUnfinished(storeIdentifier: "store-a"))
    }

    /// Marking the same store again keeps the first attempt's date; another store replaces it.
    ///
    /// Revert-check: the same-store guard in `StoreUpdateRecord.markStarted` (the date moves).
    func testMarkStarted_sameStoreKeepsTheFirstDate_anotherStoreReplacesIt() {
        let record = StoreUpdateRecord(defaults: defaults)
        let first = Date(timeIntervalSince1970: 1_800_000_000)

        record.markStarted(storeIdentifier: "store-a", at: first)
        record.markStarted(storeIdentifier: "store-a", at: first.addingTimeInterval(60))

        XCTAssertEqual(record.entry(), StoreUpdateRecord.Entry(storeIdentifier: "store-a", startedAt: first))

        record.markStarted(storeIdentifier: "store-b", at: first.addingTimeInterval(120))

        XCTAssertEqual(record.entry()?.storeIdentifier, "store-b")
        XCTAssertFalse(record.isUnfinished(storeIdentifier: "store-a"))
    }
}
