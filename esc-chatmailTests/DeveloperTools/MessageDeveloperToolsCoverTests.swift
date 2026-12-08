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

    /// The presenter reports the sheet while it is on screen, never from the request alone (a
    /// sheet that never appears must not leave the chat covered). HONEST SCOPE: a source pin;
    /// the presenter's state is not observable without mounting a sheet.
    /// Revert-check: the `isPresented` writes in `MessageDeveloperToolsPresenter`'s sheet.
    func testPresenter_reportsTheSheetToTheChat() throws {
        let source = try repositorySource("esc-chatmail/Views/DeveloperTools/MessageDeveloperToolsPresenter.swift")
        XCTAssertTrue(source.contains(".onAppear { isPresented = true }"))
        XCTAssertTrue(source.contains(".onDisappear { isPresented = false }"))
        XCTAssertTrue(source.contains("onDismiss: { isPresented = false }"))
        XCTAssertEqual(source.components(separatedBy: "isPresented = true").count, 2, "Set only by the sheet's appearance")
        let chat = try repositorySource("esc-chatmail/Views/Chat/ChatMessagesView.swift")
        XCTAssertTrue(chat.contains("isPresented: $isDeveloperToolsSheetPresented"))
    }
}
