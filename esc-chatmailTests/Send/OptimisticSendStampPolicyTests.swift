import XCTest
@testable import esc_chatmail

/// `OptimisticSendStampPolicy.stamp(now:lastMessageDate:)` (architecture review 2026-11,
/// gap-wall-clock-time#6).
final class OptimisticSendStampPolicyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_794_972_600)

    func testStamp_conversationTheSendCreates_isNow() {
        XCTAssertEqual(OptimisticSendStampPolicy.stamp(now: now, lastMessageDate: nil), now)
    }

    func testStamp_lastMessageBeforeNow_isNow() {
        let lastMessage = now.addingTimeInterval(-60)
        XCTAssertEqual(OptimisticSendStampPolicy.stamp(now: now, lastMessageDate: lastMessage), now)
    }

    /// A slow device clock: the last message, dated by Gmail, reads two minutes ahead.
    func testStamp_lastMessageAheadOfNow_isOneMillisecondAfterIt() {
        let lastMessage = now.addingTimeInterval(120)

        // Revert-check: returning `now` in place of `afterLastMessage` fails this.
        XCTAssertEqual(
            OptimisticSendStampPolicy.stamp(now: now, lastMessageDate: lastMessage),
            lastMessage.addingTimeInterval(0.001)
        )
    }

    func testStamp_lastMessageAtNow_isOneMillisecondAfterIt() {
        XCTAssertEqual(
            OptimisticSendStampPolicy.stamp(now: now, lastMessageDate: now),
            now.addingTimeInterval(0.001)
        )
    }

    func testStamp_lastMessageFurtherAheadThanTheBound_isNow() {
        let atTheBound = now.addingTimeInterval(OptimisticSendStampPolicy.maximumClampAhead - 1)
        let pastTheBound = now.addingTimeInterval(OptimisticSendStampPolicy.maximumClampAhead)

        XCTAssertEqual(
            OptimisticSendStampPolicy.stamp(now: now, lastMessageDate: atTheBound),
            atTheBound.addingTimeInterval(0.001)
        )
        // Revert-check: dropping the `maximumClampAhead` term follows this one too.
        XCTAssertEqual(OptimisticSendStampPolicy.stamp(now: now, lastMessageDate: pastTheBound), now)
    }

    func testStartingNow_noEstimate_isTheDevicesTime() {
        XCTAssertEqual(OptimisticSendStampPolicy.startingNow(device: now, estimatedServer: nil), now)
    }

    func testStartingNow_anEstimateWithinTheBound_isGmailsTime() {
        let ahead = now.addingTimeInterval(300)
        let behind = now.addingTimeInterval(-300)
        let atTheBound = now.addingTimeInterval(-OptimisticSendStampPolicy.maximumServerSkew)

        XCTAssertEqual(OptimisticSendStampPolicy.startingNow(device: now, estimatedServer: ahead), ahead)
        XCTAssertEqual(OptimisticSendStampPolicy.startingNow(device: now, estimatedServer: behind), behind)
        XCTAssertEqual(OptimisticSendStampPolicy.startingNow(device: now, estimatedServer: atTheBound), atTheBound)
    }

    /// Revert-check: dropping the `maximumServerSkew` bound from `startingNow` fails this.
    func testStartingNow_anEstimateBeyondTheBound_isTheDevicesTime() {
        let threeDaysSlow = now.addingTimeInterval(-3 * 86_400)
        let justPast = now.addingTimeInterval(OptimisticSendStampPolicy.maximumServerSkew + 1)

        XCTAssertEqual(OptimisticSendStampPolicy.startingNow(device: now, estimatedServer: threeDaysSlow), now)
        XCTAssertEqual(OptimisticSendStampPolicy.startingNow(device: now, estimatedServer: justPast), now)
    }
}
