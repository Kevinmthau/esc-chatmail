import SwiftUI
import XCTest
@testable import esc_chatmail

/// The Participants sheet's row fonts (`ParticipantRowMetrics`). Runs in the default and Mac
/// plans, so each platform's values are asked of its own build.
///
/// On the Mac the name is a step under the 13-point body size, which read too large there
/// (Kevin, 2026-12-02); the iPhone's row is what it was before the fonts were values.
///
/// HONEST SCOPE: compares the fonts as values; nothing is drawn, and that `ParticipantRow`
/// reads them is not pinned here.
final class ParticipantRowMetricsTests: XCTestCase {
    #if os(macOS)
    /// Revert-check: `ParticipantRowMetrics.nameFont` back to `.body` on the Mac fails the
    /// first assertion on the Mac plan.
    func testMacRow_nameIsAStepUnderTheBodySize() {
        XCTAssertEqual(ParticipantRowMetrics.nameFont, Font.callout)
        XCTAssertEqual(ParticipantRowMetrics.emailFont, Font.caption)
    }
    #elseif os(iOS)
    /// Revert-check: `ParticipantRowMetrics.nameFont` set to `.callout` on iOS fails the first
    /// assertion.
    func testIOSRow_keepsTheBodyAndCaptionStyles() {
        XCTAssertEqual(ParticipantRowMetrics.nameFont, Font.body)
        XCTAssertEqual(ParticipantRowMetrics.emailFont, Font.caption)
    }
    #endif
}
