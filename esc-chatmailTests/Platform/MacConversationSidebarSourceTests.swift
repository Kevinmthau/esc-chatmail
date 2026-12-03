import XCTest
@testable import esc_chatmail

/// What the Mac sidebar gives each conversation row, read from `MacConversationSidebar`'s
/// source.
///
/// The selected row's fill and its colors are two modifiers that have to come from one decision
/// (`MacSidebarRowSelectionPolicy`). Drop the fill and the row's white text sits on the list's
/// own gray selection whenever the caret is in the reply field; drop the palette and dark text
/// sits on the accent color. Neither is a compile error, and no policy test would notice.
///
/// The same goes for what the fill is decided from. The window's active state and the joins of
/// selected rows that touch are each one argument, and a constant in its place compiles and
/// passes every policy test.
///
/// HONEST SCOPE: this reads source text, as `MacMailboxViewSourceTests` does, so it runs in the
/// iOS suite although the view is Mac-only. It pins that the row takes the Mac's metrics, that
/// the palette and the fill are both built from `selectionFill`, that the fill is decided from
/// the window's active state and given its joins, that the rows are identified by
/// `MacSidebarRowID`, that the list has its selection guard behind it, that the filter button has
/// no badge and is given the filter's name, and that a filter that is on is named above the rows.
/// It matches the spelling of the source, so renaming a local fails it too. What the list then
/// draws was measured off screen, not seen in the app.
final class MacConversationSidebarSourceTests: XCTestCase {
    /// Revert-check: passing `metrics: .iOS` to the row in `MacConversationSidebar.body` makes
    /// this fail: the sidebar would show the iPhone's row, chevron and all.
    func testRow_takesTheMacMetrics() throws {
        let row = try rowSource()

        XCTAssertTrue(row.contains("metrics: .mac"), row)
    }

    /// Revert-check: deleting the row's `.listRowBackground(...)` from
    /// `MacConversationSidebar.body` makes this fail.
    func testRow_drawsTheFillItsPaletteWasChosenFor() throws {
        let row = try rowSource()

        XCTAssertTrue(
            row.contains("palette: MacSidebarRowSelectionPolicy.palette(on: selectionFill)"),
            row
        )
        XCTAssertTrue(row.contains(".listRowBackground("), row)
        XCTAssertTrue(row.contains("MacSidebarRowSelectionBackground("), row)
        XCTAssertTrue(row.contains("fill: selectionFill,"), row)
    }

    /// A selected row is gray in a window the user is not working in, as in every Mac list.
    /// The window's state reaches the row from the environment (`appearsActive`).
    ///
    /// Revert-check: passing `windowAppearsActive: true` to `MacSidebarRowSelectionPolicy.fill`
    /// in `MacConversationSidebar.body` makes this fail: the open conversation would stay in
    /// the accent color behind other apps.
    func testRow_fillFollowsTheWindowsActiveState() throws {
        let row = try rowSource()

        XCTAssertTrue(row.contains("windowAppearsActive: appearsActive"), row)
        XCTAssertTrue(
            try sidebarSource().contains(#"@Environment(\.appearsActive) private var appearsActive"#)
        )
    }

    /// Selected rows that touch are one shape, so each fill is square where it meets the next
    /// (`MacSidebarRowSelectionPolicy.joins`).
    ///
    /// Revert-check: passing `joins: .none` to `MacSidebarRowSelectionBackground` in
    /// `MacConversationSidebar.body` makes this fail: every fill would be rounded at all four
    /// corners.
    func testRow_fillIsGivenTheJoinsOfTheListsRowsAndTheSelection() throws {
        let row = try rowSource()
        let source = try sidebarSource()
        let joinsStart = try XCTUnwrap(
            source.range(of: "let selectionJoins = MacSidebarRowSelectionPolicy.joins("),
            "MacConversationSidebar no longer computes its rows' joins the way this test reads them"
        )
        let joinsEnd = try XCTUnwrap(
            source.range(of: "List(selection:", range: joinsStart.upperBound..<source.endIndex)
        )
        let joinsCall = String(source[joinsStart.lowerBound..<joinsEnd.lowerBound])

        XCTAssertTrue(row.contains("joins: selectionJoins[item.id] ?? .none"), row)
        XCTAssertTrue(joinsCall.contains("orderedIDs: viewModel.filteredConversationItems.lazy.map(\\.id)"), joinsCall)
        XCTAssertTrue(joinsCall.contains("selection: selection"), joinsCall)
    }

    /// A row's id in the list is a `MacSidebarRowID`, never the conversation's object ID:
    /// identified by object IDs, a Mac list draws the wrong rows once a row has moved, which is
    /// what the first native build did. The list's selection and its context menu carry the
    /// same type, or they would not compile against the rows.
    ///
    /// The drawing tests (`MacConversationSidebarRowIdentityTests`) are in the Mac plan, which
    /// CI's Mac lane runs since 2026-11-27; this pin runs in the default plan as well.
    ///
    /// Revert-check: giving the rows back their object IDs in `MacConversationSidebar.body`
    /// (`ForEach(viewModel.filteredConversationItems) { item in`, `List(selection: $selection)`
    /// and `.contextMenu(forSelectionType: NSManagedObjectID.self)`) makes this fail.
    func testRows_areIdentifiedByRowIDs_neverByObjectIDs() throws {
        let source = try sidebarSource()

        XCTAssertTrue(
            source.contains("ForEach(viewModel.filteredConversationItems, id: \\.sidebarRowID) { item in"),
            "The sidebar's rows are not identified by MacSidebarRowID"
        )
        XCTAssertTrue(source.contains("List(selection: rowSelection)"))
        XCTAssertTrue(source.contains(".contextMenu(forSelectionType: MacSidebarRowID.self)"))
        XCTAssertFalse(source.contains("ForEach(viewModel.filteredConversationItems) {"))
        XCTAssertFalse(source.contains("List(selection: $selection)"))
        XCTAssertFalse(source.contains("forSelectionType: NSManagedObjectID.self"))
    }

    /// The list's own selection is turned off from behind the list, as the sidebar opens
    /// (`MacSidebarListSelectionGuardView`). Left to the first selected row's fill alone, it was
    /// done at the first click on a row, inside SwiftUI's drawing of that row, which the first
    /// native build logged as a fault.
    ///
    /// `MacConversationSidebarSelectionGuardTests` mounts the sidebar, in the Mac plan, which
    /// CI's Mac lane runs since 2026-11-27; this pin runs in the default plan as well.
    ///
    /// Revert-check: deleting the `.background { MacSidebarListSelectionGuard()… }` from the
    /// list in `MacConversationSidebar.body` makes this fail.
    func testList_hasTheSelectionGuardBehindIt() throws {
        let source = try sidebarSource()
        let listStyle = try XCTUnwrap(
            source.range(of: ".listStyle(.inset)"),
            "MacConversationSidebar no longer styles its list the way this test reads it"
        )
        // The list's own modifiers: from its style to the search field, which is the first
        // thing after them that is not the list's.
        let end = try XCTUnwrap(source.range(of: ".searchable(", range: listStyle.upperBound..<source.endIndex))
        let listModifiers = String(source[listStyle.upperBound..<end.lowerBound])
        let background = try XCTUnwrap(
            listModifiers.range(of: ".background {"),
            "The sidebar's list has nothing behind it"
        )
        let afterBackground = listModifiers[background.upperBound...]
        let closing = try XCTUnwrap(afterBackground.range(of: "\n        }"))

        XCTAssertTrue(
            afterBackground[..<closing.lowerBound].contains("MacSidebarListSelectionGuard()"),
            listModifiers
        )
    }

    /// The filter button had a badge, the number 1 while a filter was on, and in the app it read
    /// as one unread message (`MacSidebarFilterNoticePolicy`). A toolbar button's `badge(_:)`
    /// draws only a count, so the sidebar badges nothing.
    ///
    /// Revert-check: adding `.badge(1)` after the filter menu in `MacConversationSidebar.body`
    /// makes this fail.
    func testFilterButton_hasNoBadge() throws {
        let source = try sidebarSource()

        XCTAssertFalse(source.contains(".badge("), "A badge on the sidebar's filter button reads as unread mail")
    }

    /// The button names the filter that is on, to VoiceOver and to the pointer.
    ///
    /// Revert-check: deleting the `.accessibilityValue(...)` or the `.help(...)` after the
    /// filter menu in `MacConversationSidebar.body` makes this fail.
    func testFilterButton_isGivenTheWordsForTheFilter() throws {
        let source = try sidebarSource()
        let menu = try XCTUnwrap(
            source.range(of: "ConversationFilterMenu(currentFilter: viewModel.currentFilter)"),
            "MacConversationSidebar no longer shows its filter menu the way this test reads it"
        )
        let end = try XCTUnwrap(source.range(of: ".focusedSceneValue(", range: menu.upperBound..<source.endIndex))
        let afterMenu = String(source[menu.upperBound..<end.lowerBound])

        XCTAssertTrue(
            afterMenu.contains(
                ".accessibilityValue(MacSidebarFilterNoticePolicy.spokenValue(for: viewModel.currentFilter))"
            ),
            afterMenu
        )
        XCTAssertTrue(
            afterMenu.contains(".help(MacSidebarFilterNoticePolicy.helpText(for: viewModel.currentFilter))"),
            afterMenu
        )
    }

    /// While a filter is on, the list says so above its conversations, with a button that shows
    /// them all again, and the line is not a row the selection can take.
    ///
    /// Revert-check: each of these in `MacConversationSidebar.body` makes this fail: moving the
    /// `if let filterNotice` block below the `ForEach` over the rows; giving the notice
    /// `onShowAll: {}`; deleting the notice's `.selectionDisabled()`.
    func testFilterNotice_isAboveTheRowsAndShowsAll() throws {
        let source = try sidebarSource()
        let notice = try XCTUnwrap(
            source.range(of: "if let filterNotice = MacSidebarFilterNoticePolicy.noticeText(for: viewModel.currentFilter) {"),
            "MacConversationSidebar no longer shows the filter's notice the way this test reads it"
        )
        let rows = try XCTUnwrap(
            source.range(of: "ForEach(viewModel.filteredConversationItems", range: notice.upperBound..<source.endIndex),
            "The filter's notice is not above the conversations"
        )
        let noticeSource = String(source[notice.upperBound..<rows.lowerBound])

        XCTAssertTrue(noticeSource.contains("MacSidebarFilterNotice("), noticeSource)
        XCTAssertTrue(noticeSource.contains("onShowAll: { viewModel.currentFilter = .all }"), noticeSource)
        XCTAssertTrue(noticeSource.contains(".selectionDisabled()"), noticeSource)
    }

    private func sidebarSource() throws -> String {
        // This file is esc-chatmailTests/Platform/, so the repo root is three directories up.
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("esc-chatmail/Platform/MacConversationSidebar.swift")
        return try String(contentsOf: sourceURL, encoding: .utf8)
    }

    /// The source of one conversation row: from the `ForEach` over the list's items to the
    /// row's first swipe action, the trailing one (`conversationRowTrailingSwipeActions`, which
    /// is not spelled `.swipeActions(`), so the row's text holds none of the swipes' closures.
    private func rowSource() throws -> String {
        let source = try sidebarSource()

        let start = try XCTUnwrap(
            source.range(of: "ForEach(viewModel.filteredConversationItems, id: \\.sidebarRowID) { item in"),
            "MacConversationSidebar no longer lists its rows the way this test reads them"
        )
        let end = try XCTUnwrap(
            source.range(of: ".conversationRowTrailingSwipeActions(", range: start.upperBound..<source.endIndex),
            "The sidebar's row has no trailing swipe this test can stop at"
        )
        return String(source[start.upperBound..<end.lowerBound])
    }
}
