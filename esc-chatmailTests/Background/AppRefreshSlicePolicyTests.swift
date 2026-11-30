import XCTest
@testable import esc_chatmail

/// The app refresh's slice after one that expired or ran long
/// (architecture review 2026-11, background-energy#1).
final class AppRefreshSlicePolicyTests: XCTestCase {
    func testOverran_expiredOrPastTwentySeconds() {
        XCTAssertTrue(AppRefreshSlicePolicy.overran(expired: true, duration: 1))
        XCTAssertFalse(AppRefreshSlicePolicy.overran(expired: false, duration: 19.9))
        XCTAssertTrue(AppRefreshSlicePolicy.overran(expired: false, duration: 20))
    }

    func testBudget_shortenedAfterAnOverrun_withTheRefreshesOtherLimits() {
        XCTAssertEqual(AppRefreshSlicePolicy.budget(lastRefreshOverran: false), .appRefresh)
        let shortened = AppRefreshSlicePolicy.budget(lastRefreshOverran: true)
        XCTAssertEqual(shortened, .shortenedAppRefresh)
        XCTAssertEqual(shortened.historyPageLimit, SyncConfig.maxHistoryPagesPerShortenedAppRefreshSlice)
        XCTAssertLessThan(shortened.historyPageLimit, BackgroundMailboxSyncBudget.appRefresh.historyPageLimit)
        XCTAssertEqual(shortened.historyPageSize, BackgroundMailboxSyncBudget.appRefresh.historyPageSize)
        XCTAssertTrue(shortened.isAppRefresh)
        XCTAssertFalse(shortened.allowsDeferrableWork)
        XCTAssertFalse(shortened.allowsExpensiveRecovery)
        XCTAssertFalse(shortened.allowsStoreMaintenance)
        XCTAssertFalse(BackgroundMailboxSyncBudget.processing.isAppRefresh)
    }
}
