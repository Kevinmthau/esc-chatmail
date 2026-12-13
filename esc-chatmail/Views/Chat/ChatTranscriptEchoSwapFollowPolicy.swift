import Foundation

/// Whether sync replacing a reply the user sent with Gmail's copy of it (the echo) arms a fresh
/// bounded bottom follow on the chat transcript.
///
/// The echo takes the reply's place under the same view (`ChatMessageDisplayIdentity`), and it
/// can be laid out taller than the reply was: its row is mapped from Gmail's copy, whose preview
/// is derived again and whose body holds more than was typed (the text the reply quotes; a
/// Google Docs link in it brings that document's card, by `SharedDocumentLinkExtractor`'s own
/// answer, not mounted). A revealed transcript keeps its top in place when its content grows
/// (`ChatTranscriptScrollAnchorPolicy.sizeChanges`), so the growth lands under the composer. The
/// send's own follow answers it while it lives (`ChatMessagesCoordinator.armPostSendBottomFollow`:
/// 3 s from admission, slid by growth), which covers a reply whose echo syncs back within a
/// second or so. An echo that comes later, over a slow connection or after a long upload, found
/// no follow: in the mounted transcript one eight paragraphs taller than its reply left the
/// reader 484 points above the content's end (the real `ChatMessagesView` in a hosted test, iOS
/// 27.0 simulator, 2026-12-13, the review of PR 748), and with the anchor off screen there an
/// arrival is not scrolled to or marked read (`ChatMessagesCoordinator.handleMessageCountChange`,
/// `handleInsertedVisibleMessageEvent`). Until that PR the same echo was first appended as a
/// second bubble, and the count it raised scrolled the transcript to its end before the reload
/// took the reply away (five of six runs of the same mount with the swap's detection off; the
/// sixth stopped 298 points short): the scroll was a side effect of the jump that PR removed.
/// A reader who was at the bottom now gets a fresh follow instead, the post-send follow's shape
/// (3 s grace, slid by growth up to 30 s, cancelled by a scroll).
///
/// Decided when the swap is heard of, in the turn of the merge that brings it
/// (`VirtualScrollState.sentReplyEchoSwaps`), from the coordinator's reading of the anchor then:
/// the reload that lays the echo out comes after, so the report carrying its growth is the first
/// the new follow answers. A follow answers only growth reported after it is armed, so one armed
/// from the published rows' own change could come after that report, as the text size's
/// `onChange` did (`ChatTranscriptTextSizeFollowPolicy`).
///
/// A follow alone was not enough: on CI's iOS 26.5 the follow was armed (the anchor on screen)
/// and the echo grew the content by 484 points, but no report carrying that growth reached the
/// follow, which logged no scroll, no cancel and no give-up (the mounted test's diagnostics,
/// run of `91f3b5f5d`). The likeliest cause, read from the code and not reproduced (this Mac
/// has no iOS 26 runtime): the growth lands in the update that publishes a new layout ID, which
/// re-creates the view that reports the geometry. So the same terms also park the scroll an
/// arrival's count change makes once its layout is published
/// (`ChatMessagesCoordinator.handleSentReplyEchoSwap`), which reads no report.
enum ChatTranscriptEchoSwapFollowPolicy {
    /// The text size's terms (`ChatTranscriptTextSizeFollowPolicy.armsFollow`), for the same
    /// reasons.
    ///
    /// - Parameter wasBottomAnchorVisible: The bottom anchor was in the viewport in the latest
    ///   report, the one before the echo is laid out. Required on its own: a trackpad, a mouse
    ///   wheel or a VoiceOver scroll sets no takeover, so a reader moved into history that way
    ///   would be pulled to the bottom by their own reply's echo.
    ///
    /// No term for a follow already live: a swap is one event, so arming over a live follow
    /// cannot repeat as a resize's reports do (`ChatTranscriptResizeFollowPolicy`), and a
    /// follow about to expire would otherwise end between the swap and the echo's layout.
    static func armsFollow(
        wasBottomAnchorVisible: Bool,
        isTranscriptRevealed: Bool,
        isChatVisible: Bool,
        isShowingLatestWindow: Bool,
        isUserScrollTakeoverActive: Bool,
        isUserScrollInteractionActive: Bool,
        isScrollPhaseUserDriven: Bool
    ) -> Bool {
        ChatTranscriptTextSizeFollowPolicy.armsFollow(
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
