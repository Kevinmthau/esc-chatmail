#if os(iOS)
import XCTest
@testable import esc_chatmail

/// `AttachmentGridView` clears its Quick Look state once a run has tried to present it, and
/// only for the presentation that run belongs to, so a tap that replaced it keeps its own.
///
/// HONEST SCOPE: `AttachmentGridView`'s `.task(id:)` wiring is not exercised here;
/// `AttachmentQuickLookPresentRunTests` drives the run it calls.
final class QuickLookPresentationPolicyTests: XCTestCase {
    private let attempted = UUID()
    private let newer = UUID()

    /// Revert-check: removing `current == attempted` from
    /// `QuickLookPresentationPolicy.shouldClearAfterPresentAttempt` makes this fail.
    func testShouldClearAfterPresentAttempt_runReplacedByNewerTap_keepsState() {
        XCTAssertFalse(QuickLookPresentationPolicy.shouldClearAfterPresentAttempt(
            attempted, current: newer
        ))
    }

    /// Whatever the run did (presented, cancelled because the view disappeared, or found no
    /// presenter), a state it still owns is cleared, or the `.task(id:)` restarts when the view
    /// reappears and presents it again: after a presented run that is the attachment closing
    /// and opening again, because a full-screen Quick Look's close makes the chat reappear.
    func testShouldClearAfterPresentAttempt_runStillOwningState_clearsState() {
        XCTAssertTrue(QuickLookPresentationPolicy.shouldClearAfterPresentAttempt(
            attempted, current: attempted
        ))
    }

    func testShouldClearAfterPresentAttempt_stateAlreadyCleared_clearsNothing() {
        XCTAssertFalse(QuickLookPresentationPolicy.shouldClearAfterPresentAttempt(
            attempted, current: nil
        ))
    }
}
#endif
