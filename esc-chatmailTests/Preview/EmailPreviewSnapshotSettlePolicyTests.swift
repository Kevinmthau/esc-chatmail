import XCTest
@testable import esc_chatmail

final class EmailPreviewSnapshotSettlePolicyTests: XCTestCase {
    func testNeedsSecondReading_atClampNothingInFlight_returnsFalse() {
        XCTAssertFalse(EmailPreviewSnapshotSettlePolicy.needsSecondReading(firstHeight: 320, hasWorkInFlight: false))
    }

    func testNeedsSecondReading_justBelowClamp_returnsTrue() {
        XCTAssertTrue(EmailPreviewSnapshotSettlePolicy.needsSecondReading(firstHeight: 319, hasWorkInFlight: false))
    }

    func testNeedsSecondReading_atClampWorkInFlight_returnsTrue() {
        XCTAssertTrue(EmailPreviewSnapshotSettlePolicy.needsSecondReading(firstHeight: 320, hasWorkInFlight: true))
    }
}
