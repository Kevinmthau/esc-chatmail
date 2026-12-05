import XCTest
@testable import esc_chatmail

final class ConversationListChatDestinationSourceTests: XCTestCase {
    // Source pins the captures; runtime SwiftUI behavior requires a mounted chat measurement.
    func testIOSList_chatDestination_capturesOnlyTheStoredDestination() throws {
        let source = try repositorySource("esc-chatmail/Views/Main/ConversationListView.swift")
        XCTAssertTrue(source.contains(".navigationDestination(item: $selectedConversation) { [chatDestination] conversation in"))
        XCTAssertTrue(source.contains("makeForwardComposeView: { [chatDestination] context in"))
        XCTAssertTrue(source.contains(".id(conversation.objectID)"))
    }
}
