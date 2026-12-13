import XCTest
@testable import esc_chatmail

/// `ChatTranscriptEchoSwapFollowPolicy` (the review of PR 748): sync replacing a sent reply
/// with Gmail's copy arms a bottom follow for a reader at rest at the bottom, on the text
/// size's terms.
final class ChatTranscriptEchoSwapFollowPolicyTests: XCTestCase {
    /// The control for the refusals below.
    func testArmsFollow_swapAtRestAtTheBottom_arms() {
        XCTAssertTrue(arms())
    }

    /// The text size's terms, handed on: each one alone refuses.
    ///
    /// Revert-check: any term dropped from the call
    /// `ChatTranscriptEchoSwapFollowPolicy.armsFollow` makes to
    /// `ChatTranscriptTextSizeFollowPolicy.armsFollow` fails this (measured for
    /// `wasBottomAnchorVisible` and `isScrollPhaseUserDriven`, each passed as a constant).
    func testArmsFollow_eachTextSizeTerm_refuses() {
        XCTAssertFalse(arms(wasBottomAnchorVisible: false))
        XCTAssertFalse(arms(isTranscriptRevealed: false))
        XCTAssertFalse(arms(isChatVisible: false))
        XCTAssertFalse(arms(isShowingLatestWindow: false))
        XCTAssertFalse(arms(isUserScrollTakeoverActive: true))
        XCTAssertFalse(arms(isUserScrollInteractionActive: true))
        XCTAssertFalse(arms(isScrollPhaseUserDriven: true))
    }

    private func arms(
        wasBottomAnchorVisible: Bool = true,
        isTranscriptRevealed: Bool = true,
        isChatVisible: Bool = true,
        isShowingLatestWindow: Bool = true,
        isUserScrollTakeoverActive: Bool = false,
        isUserScrollInteractionActive: Bool = false,
        isScrollPhaseUserDriven: Bool = false
    ) -> Bool {
        ChatTranscriptEchoSwapFollowPolicy.armsFollow(
            wasBottomAnchorVisible: wasBottomAnchorVisible,
            isTranscriptRevealed: isTranscriptRevealed,
            isChatVisible: isChatVisible,
            isShowingLatestWindow: isShowingLatestWindow,
            isUserScrollTakeoverActive: isUserScrollTakeoverActive,
            isUserScrollInteractionActive: isUserScrollInteractionActive,
            isScrollPhaseUserDriven: isScrollPhaseUserDriven
        )
    }
}
