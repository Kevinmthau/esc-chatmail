import Foundation

/// Decides how the Mac sidebar says that a filter is on (`MacConversationSidebar`;
/// `docs/mac-imessage-ui-plan.md`, "The filter badge, replaced").
///
/// The filter button's icon already changes with the filter, but a list that is missing
/// conversations should say so more plainly than one glyph swapped for another: with a filter
/// on, the sidebar shows only part of the mailbox, and on the Mac it stays that way all day. So
/// while a filter is on, the list's first conversation is preceded by a line that names the
/// filter, with a button that shows every conversation again (`MacSidebarFilterNotice`).
///
/// A line of words, never a badge on the button. The button had one until 2026-12-03, the
/// number 1, because a toolbar button's `badge(_:)` draws only a count. In the app that 1 read
/// as one unread message, over a sidebar the Contacts filter had emptied, with nothing on screen
/// to say a filter was hiding the mail.
///
/// The button also names the filter that is on: as its accessibility value, which VoiceOver
/// reads after the button's label, and as its tooltip.
enum MacSidebarFilterNoticePolicy {
    /// The line above the list's rows, or nil while every conversation is showing, when the
    /// sidebar shows no line. Every filter but All hides conversations, so every one gets it.
    static func noticeText(for filter: ConversationFilter) -> String? {
        filter == .all ? nil : "Showing only: \(filter.rawValue)"
    }

    /// The button's accessibility value: the filter that is on, in the word the menu shows for
    /// it. Given for All as well, as a pop-up button reads its current choice whatever it is.
    static func spokenValue(for filter: ConversationFilter) -> String {
        filter.rawValue
    }

    /// The button's tooltip. With a filter on it is the notice's own words; with All it says
    /// what the button is for.
    static func helpText(for filter: ConversationFilter) -> String {
        noticeText(for: filter) ?? "Filter conversations"
    }
}
