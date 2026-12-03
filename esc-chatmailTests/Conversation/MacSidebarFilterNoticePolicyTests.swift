import XCTest
@testable import esc_chatmail

/// How the Mac sidebar says a filter is on: the line above its conversations, and the filter
/// button's tooltip and accessibility value. Pure, so these run in the iOS suite and in
/// `Mac.xctestplan`.
///
/// HONEST SCOPE: this pins when the line shows and the words. That the sidebar shows the line
/// from `noticeText(for:)`, that Show All turns the filter off and that the button has no badge
/// are pinned in source (`MacConversationSidebarSourceTests`). What the line looks like was drawn
/// off screen once, not seen in the app; what VoiceOver reads for the button has not been heard.
final class MacSidebarFilterNoticePolicyTests: XCTestCase {
    /// Revert-check: returning `"Showing only: \(filter.rawValue)"` for every filter from
    /// `MacSidebarFilterNoticePolicy.noticeText(for:)` makes this fail: the sidebar would say a
    /// filter is on with the whole mailbox showing.
    func testNoticeText_allConversationsShowing_isNil() {
        XCTAssertNil(MacSidebarFilterNoticePolicy.noticeText(for: .all))
    }

    /// Every case but `.all`, read from the enum, so a filter added later gets the line too.
    ///
    /// Revert-check: returning nil for every filter from
    /// `MacSidebarFilterNoticePolicy.noticeText(for:)` makes this fail: a filter could hide the
    /// whole mailbox again with nothing in the list to say so.
    func testNoticeText_anyFilterOn_namesTheFilter() throws {
        let filtersThatHideConversations = ConversationFilter.allCases.filter { $0 != .all }
        XCTAssertFalse(filtersThatHideConversations.isEmpty)

        for filter in filtersThatHideConversations {
            let text = try XCTUnwrap(MacSidebarFilterNoticePolicy.noticeText(for: filter), "\(filter)")
            XCTAssertTrue(text.contains(filter.rawValue), "\(filter): \(text)")
        }
        XCTAssertEqual(MacSidebarFilterNoticePolicy.noticeText(for: .contacts), "Showing only: Contacts")
    }

    /// The button's value says which filter is on, in the word the menu shows for it.
    ///
    /// Revert-check: returning `MacSidebarFilterNoticePolicy.helpText(for: filter)` from
    /// `MacSidebarFilterNoticePolicy.spokenValue(for:)` makes this fail.
    func testSpokenValue_isTheFiltersNameInTheMenu() {
        for filter in ConversationFilter.allCases {
            XCTAssertEqual(MacSidebarFilterNoticePolicy.spokenValue(for: filter), filter.rawValue)
        }
        XCTAssertEqual(MacSidebarFilterNoticePolicy.spokenValue(for: .unread), "Unread")
    }

    /// Revert-check: returning "Filter conversations" for every filter from
    /// `MacSidebarFilterNoticePolicy.helpText(for:)` makes this fail: the tooltip would not say
    /// which filter is on.
    func testHelpText_withAFilterOn_saysTheListShowsOnlyThat() {
        XCTAssertEqual(MacSidebarFilterNoticePolicy.helpText(for: .unread), "Showing only: Unread")

        for filter in ConversationFilter.allCases where filter != .all {
            XCTAssertTrue(
                MacSidebarFilterNoticePolicy.helpText(for: filter).contains(filter.rawValue),
                "\(filter)"
            )
        }
    }

    /// Revert-check: returning "Showing only: All" from
    /// `MacSidebarFilterNoticePolicy.helpText(for:)` for `.all` makes this fail: with the whole
    /// mailbox showing, the tooltip says what the button is for.
    func testHelpText_allConversationsShowing_saysWhatTheButtonDoes() {
        XCTAssertEqual(MacSidebarFilterNoticePolicy.helpText(for: .all), "Filter conversations")
    }
}
