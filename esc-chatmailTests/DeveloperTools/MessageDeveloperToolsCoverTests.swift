import XCTest
@testable import esc_chatmail

/// The Developer Tools sheet is presented by `ChatMessagesView` itself, which `ChatView`'s
/// `isChatActiveAndUncovered` does not know of; while it is up the chat counts as covered, so
/// arrivals at the bottom are held and not announced, as under any other sheet.
final class MessageDeveloperToolsCoverTests: XCTestCase {
    /// Revert-check: the `!isDeveloperToolsSheetPresented` term in
    /// `ChatMessagesView.isChatActiveAndUncovered(byChatView:isDeveloperToolsSheetPresented:)`.
    func testIsChatActiveAndUncovered_developerToolsSheetUp_isCovered() {
        XCTAssertFalse(ChatMessagesView.isChatActiveAndUncovered(byChatView: true, isDeveloperToolsSheetPresented: true))
        XCTAssertTrue(ChatMessagesView.isChatActiveAndUncovered(byChatView: true, isDeveloperToolsSheetPresented: false))
        XCTAssertFalse(ChatMessagesView.isChatActiveAndUncovered(byChatView: false, isDeveloperToolsSheetPresented: false))
    }

    /// The presenter reports the sheet from the request until it is gone. HONEST SCOPE: a
    /// source pin; the presenter's state is not observable without mounting a sheet.
    /// Revert-check: either `isPresented` write in `MessageDeveloperToolsPresenter`.
    func testPresenter_reportsTheSheetToTheChat() throws {
        let source = try repositorySource("esc-chatmail/Views/DeveloperTools/MessageDeveloperToolsPresenter.swift")
        XCTAssertTrue(source.contains("isPresented = true"))
        XCTAssertTrue(source.contains("isPresented = newID != nil"))
        let chat = try repositorySource("esc-chatmail/Views/Chat/ChatMessagesView.swift")
        XCTAssertTrue(chat.contains("isPresented: $isDeveloperToolsSheetPresented"))
    }
}
