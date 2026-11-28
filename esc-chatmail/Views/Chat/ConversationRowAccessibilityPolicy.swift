import SwiftUI

/// What VoiceOver and Voice Control are told of a conversation row (architecture review
/// 2026-11, gap-accessibility-architecture#1 and #5).
///
/// The row is one accessibility element: `ConversationRowView` combines its texts (the name,
/// the date and the preview, in that order, as drawn) and hides what has no words, the
/// avatar, the unread dot, the pin and the chevron. What the dot and the pin show is said in
/// the element's value instead. The texts are the row's own, never rebuilt here: a label made
/// from the snapshot would re-derive what the row resolves (the participants' names, the
/// preview's cleanup) and could say something the row does not show.
///
/// The iOS list adds its traits at its call site, never inside the row, which the Mac
/// sidebar's `List(selection:)` shares: there the table row is selectable by itself and is
/// not a button.
enum ConversationRowAccessibilityPolicy {
    /// The row's accessibility value: the state its unread dot and pin show. Empty for a read,
    /// unpinned row, which then says only its texts.
    static func value(isUnread: Bool, isPinned: Bool) -> String {
        [isUnread ? "Unread" : nil, isPinned ? "Pinned" : nil]
            .compactMap { $0 }
            .joined(separator: ", ")
    }

    /// One of the iOS list row's own accessibility actions: the commands its swipes offer
    /// (`ConversationListView`).
    enum RowAction: Hashable {
        /// The leading swipe's button: marks the conversation read where it has unread mail,
        /// else unread.
        case readState(isUnread: Bool)
        case reportSpam
        case archive

        /// What VoiceOver's Actions rotor and Voice Control call it, and the swipe's own title
        /// for it, so the two cannot drift apart.
        var name: String {
            switch self {
            case .readState(let isUnread): return isUnread ? "Read" : "Unread"
            case .reportSpam: return ConversationRowSwipePolicy.TrailingAction.reportSpam.title
            case .archive: return ConversationRowSwipePolicy.TrailingAction.archive.title
            }
        }
    }

    /// The iOS list row's own accessibility actions, in the swipes' order on screen: the
    /// leading swipe's, then the trailing swipe's from left to right, the one at the edge last.
    /// None where the row offers no swipes (`ConversationRowSwipePolicy.offersSwipes`).
    ///
    /// The row adds them itself. On the iOS 27.0 simulator SwiftUI gave the combined row its
    /// swipe actions as custom actions by itself, in this order; on CI's iOS 26 runtime the
    /// row had none (PR 553's first CI run), which left VoiceOver no Read, Report Spam or
    /// Archive on a row.
    static func rowActions(offersSwipes: Bool, isUnread: Bool) -> [RowAction] {
        guard offersSwipes else { return [] }
        return [.readState(isUnread: isUnread)]
            + ConversationRowSwipePolicy.trailingActions(isEnabled: true).reversed().map { action in
                switch action {
                case .archive: return .archive
                case .reportSpam: return .reportSpam
                }
            }
    }

    /// The iOS list row's traits: a button, since activating it opens the chat or, while the
    /// list is selecting, toggles its selection; and selected while it is in the selection.
    /// Passed to a modifier that is always applied, so toggling Select changes a value, not
    /// the row's structure (`ConversationListView`'s one structural path).
    static func listRowTraits(isSelecting: Bool, isSelected: Bool) -> AccessibilityTraits {
        var traits: AccessibilityTraits = .isButton
        if isSelecting && isSelected {
            traits.formUnion(.isSelected)
        }
        return traits
    }
}
