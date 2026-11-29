import CoreGraphics

/// Whether a change of the transcript's viewport size arms a fresh bounded bottom follow
/// (architecture review 2026-11, gap-ipad-and-os-floor#5: the Mac window and iPhone rotation
/// cases, which the iPad's retirement left open).
///
/// A revealed transcript keeps its top in place when its size changes
/// (`ChatTranscriptScrollAnchorPolicy.sizeChanges`). A viewport made shorter by Δ (a Mac
/// window made shorter, a sidebar dragged wider, an iPhone turned to landscape) leaves the
/// content's end up to Δ below the viewport, which the past-end correction does not answer:
/// it handles only the opposite case, an end above the viewport's bottom. Until 2026-11-29 the
/// coordinator read a shorter viewport only while a post-reveal follow was live (3 s grace,
/// 30 s at most), so after it expired a reader at rest at the newest message was left above
/// it, and with the anchor off screen arrivals stopped scrolling into view and being marked
/// read. A reader who was at the bottom now gets a fresh follow, the text-size change's shape
/// (`ChatTranscriptTextSizeFollowPolicy`): 3 s grace, slid by growth up to 30 s, cancelled by
/// a scroll. Its first report is answered as growth, whatever the content did, so a width
/// change whose reflow did not grow the content still scrolls back to the end, and it is never
/// read as a scroll into history: a rotation moves the content's origin with the safe area.
///
/// The keyboard does not change the viewport: the transcript ignores the keyboard's safe area
/// and takes it as part of its bottom inset (`ChatBottomInsetPolicy`), so no keyboard show or
/// hide arms this follow, and a compensated shift's hold keeps the settle check in charge
/// mid-shift (`ChatMessagesCoordinator.handleBottomAnchorGeometryUpdate`).
///
/// Decided from the report that carries the new size, from the anchor reading before it, as the
/// text size is: by that report a shorter viewport has already pushed the anchor off.
enum ChatTranscriptResizeFollowPolicy {
    /// A change in either dimension past `tolerance`, measured against the last reported size.
    /// Nil before the first report of either: a viewport's first size is no resize.
    static func viewportSizeChanged(
        previousWidth: CGFloat?,
        previousHeight: CGFloat?,
        width: CGFloat?,
        height: CGFloat?,
        tolerance: CGFloat
    ) -> Bool {
        func changed(_ previous: CGFloat?, _ current: CGFloat?) -> Bool {
            guard let previous, let current else { return false }
            return abs(current - previous) > tolerance
        }
        return changed(previousWidth, width) || changed(previousHeight, height)
    }

    /// The text size's terms (`ChatTranscriptTextSizeFollowPolicy.armsFollow`), for the same
    /// reasons, with one more: a follow already live answers the change itself, a shorter
    /// viewport being growth to it, so it is not armed afresh, which would also give a window
    /// dragged for minutes a follow that never reaches its 30 s cap.
    ///
    /// - Parameters:
    ///   - viewportSizeChanged: This report's viewport differs from the last one's
    ///     (`viewportSizeChanged(previousWidth:previousHeight:width:height:tolerance:)`).
    ///   - wasBottomAnchorVisible: The bottom anchor was in the viewport in the report before
    ///     the change. Required on its own: a trackpad, a mouse wheel or a VoiceOver scroll sets
    ///     no takeover, so a reader moved into history that way would be pulled to the bottom.
    ///   - isFollowLive: A post-reveal follow is armed (`ChatMessagesCoordinator`'s
    ///     `postRevealBottomFollowState` is not `.inactive`).
    static func armsFollow(
        viewportSizeChanged: Bool,
        wasBottomAnchorVisible: Bool,
        isTranscriptRevealed: Bool,
        isChatVisible: Bool,
        isFollowLive: Bool,
        isUserScrollTakeoverActive: Bool,
        isUserScrollInteractionActive: Bool,
        isScrollPhaseUserDriven: Bool
    ) -> Bool {
        viewportSizeChanged
            && !isFollowLive
            && ChatTranscriptTextSizeFollowPolicy.armsFollow(
                wasBottomAnchorVisible: wasBottomAnchorVisible,
                isTranscriptRevealed: isTranscriptRevealed,
                isChatVisible: isChatVisible,
                isUserScrollTakeoverActive: isUserScrollTakeoverActive,
                isUserScrollInteractionActive: isUserScrollInteractionActive,
                isScrollPhaseUserDriven: isScrollPhaseUserDriven
            )
    }
}
