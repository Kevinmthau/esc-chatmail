import XCTest
@testable import esc_chatmail

/// `ChatTranscriptResizeFollowPolicy` (architecture review 2026-11, gap-ipad-and-os-floor#5).
/// In the default and Mac plans: the Mac window's resize is one of the two cases it is for.
final class ChatTranscriptResizeFollowPolicyTests: XCTestCase {
    // MARK: - viewportSizeChanged

    /// The first size of either dimension is no resize.
    ///
    /// Revert-check: answering true where `previous` is nil in
    /// `ChatTranscriptResizeFollowPolicy.viewportSizeChanged` fails this.
    func testViewportSizeChanged_noEarlierSize_isFalse() {
        XCTAssertFalse(ChatTranscriptResizeFollowPolicy.viewportSizeChanged(
            previousWidth: nil,
            previousHeight: nil,
            width: 390,
            height: 700,
            tolerance: 0.5
        ))
    }

    /// Revert-check: comparing the heights alone in
    /// `ChatTranscriptResizeFollowPolicy.viewportSizeChanged` fails the width case.
    func testViewportSizeChanged_eitherDimensionPastTheTolerance_isTrue() {
        XCTAssertTrue(ChatTranscriptResizeFollowPolicy.viewportSizeChanged(
            previousWidth: 390,
            previousHeight: 700,
            width: 390,
            height: 680,
            tolerance: 0.5
        ))
        XCTAssertTrue(ChatTranscriptResizeFollowPolicy.viewportSizeChanged(
            previousWidth: 390,
            previousHeight: 700,
            width: 844,
            height: 700,
            tolerance: 0.5
        ))
    }

    /// Rounding noise is no resize.
    ///
    /// Revert-check: comparing with `!=` in place of the tolerance in
    /// `ChatTranscriptResizeFollowPolicy.viewportSizeChanged` fails this.
    func testViewportSizeChanged_withinTheTolerance_isFalse() {
        XCTAssertFalse(ChatTranscriptResizeFollowPolicy.viewportSizeChanged(
            previousWidth: 390,
            previousHeight: 700,
            width: 390.25,
            height: 699.75,
            tolerance: 0.5
        ))
    }

    // MARK: - armsFollow

    /// The control for the refusals below.
    func testArmsFollow_resizeAtRestAtTheBottom_arms() {
        XCTAssertTrue(arms())
    }

    /// Revert-check: dropping `viewportSizeChanged` from
    /// `ChatTranscriptResizeFollowPolicy.armsFollow` fails this.
    func testArmsFollow_noResize_doesNotArm() {
        XCTAssertFalse(arms(viewportSizeChanged: false))
    }

    /// A live follow answers the resize itself, as growth.
    ///
    /// Revert-check: dropping `!isFollowLive` from `ChatTranscriptResizeFollowPolicy.armsFollow`
    /// fails this.
    func testArmsFollow_followAlreadyLive_doesNotArm() {
        XCTAssertFalse(arms(isFollowLive: true))
    }

    /// The text size's terms, handed on: each one alone refuses.
    ///
    /// Revert-check: any term dropped from the call
    /// `ChatTranscriptResizeFollowPolicy.armsFollow` makes to
    /// `ChatTranscriptTextSizeFollowPolicy.armsFollow` fails this (measured for
    /// `wasBottomAnchorVisible` and `isUserScrollTakeoverActive`).
    func testArmsFollow_eachTextSizeTerm_refuses() {
        XCTAssertFalse(arms(wasBottomAnchorVisible: false))
        XCTAssertFalse(arms(isTranscriptRevealed: false))
        XCTAssertFalse(arms(isChatVisible: false))
        XCTAssertFalse(arms(isUserScrollTakeoverActive: true))
        XCTAssertFalse(arms(isUserScrollInteractionActive: true))
        XCTAssertFalse(arms(isScrollPhaseUserDriven: true))
    }

    private func arms(
        viewportSizeChanged: Bool = true,
        wasBottomAnchorVisible: Bool = true,
        isTranscriptRevealed: Bool = true,
        isChatVisible: Bool = true,
        isFollowLive: Bool = false,
        isUserScrollTakeoverActive: Bool = false,
        isUserScrollInteractionActive: Bool = false,
        isScrollPhaseUserDriven: Bool = false
    ) -> Bool {
        ChatTranscriptResizeFollowPolicy.armsFollow(
            viewportSizeChanged: viewportSizeChanged,
            wasBottomAnchorVisible: wasBottomAnchorVisible,
            isTranscriptRevealed: isTranscriptRevealed,
            isChatVisible: isChatVisible,
            isFollowLive: isFollowLive,
            isUserScrollTakeoverActive: isUserScrollTakeoverActive,
            isUserScrollInteractionActive: isUserScrollInteractionActive,
            isScrollPhaseUserDriven: isScrollPhaseUserDriven
        )
    }
}
