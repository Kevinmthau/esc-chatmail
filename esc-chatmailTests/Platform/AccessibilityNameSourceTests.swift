import XCTest
@testable import esc_chatmail

/// The accessible names and the row wiring that only source shows (architecture review
/// 2026-11, gap-accessibility-architecture#1 and #5): the Mac's controls and tooltips, the
/// chat's "More" menu, and that the list's tap and its accessibility action are one function.
/// Everything a mounted iOS view can show is read from its accessibility tree instead
/// (`AccessibilityNameHostedTests`, `ConversationListAccessibilityHostedTests`).
///
/// HONEST SCOPE: this reads source text. The Mac test host has no switch that makes SwiftUI
/// build its accessibility elements, so what VoiceOver on the Mac makes of these modifiers was
/// not measured; mounting `ChatView` for its menu needs a whole chat.
final class AccessibilityNameSourceTests: XCTestCase {
    /// The shared controls' tooltips are the Mac's alone: on iOS `help(_:)` is also the hint.
    ///
    /// Revert-check: deleting `.macHelp("Send")` from `SendButton` fails the first assertion;
    /// `.help(` in place of `.macHelp(` there fails the last.
    func testSharedIconControls_haveMacTooltipsOnly() throws {
        let send = try repositorySource("esc-chatmail/Views/Components/SendButton.swift")
        let thumbnail = try repositorySource("esc-chatmail/Views/Components/DraftAttachmentThumbnail.swift")
        let chat = try repositorySource("esc-chatmail/Views/Chat/ChatView.swift")
        let chip = try repositorySource("esc-chatmail/Views/Compose/RecipientChip.swift")

        XCTAssertTrue(send.contains("        .macHelp(\"Send\")\n"))
        XCTAssertTrue(thumbnail.contains(".macHelp(\"Remove \\(attachment.filenameValue)\")"))
        XCTAssertTrue(chat.contains("                .macHelp(\"More\")\n"))
        XCTAssertTrue(chip.contains(".macHelp(\"Remove \\(recipient.display)\")"))
        XCTAssertFalse(send.contains(".help("))
    }

    /// Named in the shared thumbnail, once: the Forward strip's outer label came off with it.
    ///
    /// Revert-check: putting the outer `.accessibilityLabel("Remove …")` back in `ComposeView`
    /// fails this.
    func testDraftAttachmentRemove_isNamedOnlyInTheSharedComponent() throws {
        let compose = try repositorySource("esc-chatmail/Views/Compose/ComposeView.swift")

        XCTAssertFalse(compose.contains(".accessibilityLabel(\"Remove"))
    }

    /// Revert-check: deleting `.accessibilityLabel("More")` after the ellipsis menu in
    /// `ChatView` makes this fail.
    func testChatMenu_isNamedMore() throws {
        let source = try repositorySource("esc-chatmail/Views/Chat/ChatView.swift")

        XCTAssertTrue(source.contains(
            "                    Image(systemName: \"ellipsis.circle\")\n"
                + "                }\n"
                + "                .accessibilityLabel(\"More\")\n"
        ))
    }

    /// Both platforms' quote X say one constant, and no other file spells it.
    ///
    /// Revert-check: deleting the label from `MacReplyIndicator` fails the second assertion;
    /// spelling the words out again there fails the last.
    func testDropQuoteX_isNamedFromOneConstantOnBothPlatforms() throws {
        let iPhone = try repositorySource("esc-chatmail/Views/Compose/ChatReplyBarHeaderRow.swift")
        let mac = try repositorySource("esc-chatmail/Platform/MacReplyIndicator.swift")

        XCTAssertTrue(mac.contains(".help(ReplyIndicatorPolicy.dropQuoteLabel)"))
        XCTAssertTrue(mac.contains(".accessibilityLabel(ReplyIndicatorPolicy.dropQuoteLabel)"))
        XCTAssertFalse(iPhone.contains("Don’t quote this message"))
        XCTAssertFalse(mac.contains("Don’t quote this message"))
    }

    /// A tap on an iOS row and its accessibility action do the same thing, through one function
    /// (the action is read from the tree in `ConversationListAccessibilityHostedTests`; the tap
    /// is not something the tree shows).
    ///
    /// Revert-check: inlining the old tap body back in place of `activateRow(item.id)` in
    /// `ConversationListView`'s `onTapGesture` fails this.
    func testConversationListRow_tapAndActivationShareOneFunction() throws {
        let source = try repositorySource("esc-chatmail/Views/Main/ConversationListView.swift")

        XCTAssertTrue(source.contains(".onTapGesture { activateRow(item.id) }"))
        XCTAssertTrue(source.contains(".accessibilityAction { activateRow(item.id) }"))
    }

    /// The iOS row's own accessibility actions are the policy's, offered only where the row
    /// offers its swipes, and each makes the swipe's own call: the tree shows their names, not
    /// what they call, and on iOS 27.0 SwiftUI's own copies of the swipes stand in for any that
    /// is missing (`ConversationListAccessibilityHostedTests`).
    ///
    /// Revert-check: deleting `.reversed()`, or `viewModel.archiveConversation(withID: item.id)`
    /// in place of `viewModel.toggleConversationReadState(withID: item.id)` in the
    /// `.accessibilityActions` of `ConversationListView`, fails this.
    func testConversationListRow_actionsAreThePolicysAndMakeTheSwipesCalls() throws {
        let source = try repositorySource("esc-chatmail/Views/Main/ConversationListView.swift")
        let start = try XCTUnwrap(source.range(of: ".accessibilityActions {"), "The row has no actions of its own")
        let block = String(source[start.lowerBound...].prefix(1_600))
        let end = try XCTUnwrap(block.range(of: "\n                }\n"), "No end to the row's actions:\n\(block)")
        let actions = String(block[..<end.upperBound])
        let collapsed = actions.split(whereSeparator: \.isWhitespace).joined(separator: " ")

        XCTAssertEqual(source.components(separatedBy: ".accessibilityActions {").count - 1, 1, "One set of row actions")
        for expected in [
            "ConversationRowAccessibilityPolicy.rowActions( offersSwipes: offersSwipes, isUnread: item.snapshot.inboxUnreadCount > 0 ).reversed(),",
            "Button(action.name) {",
            "case .readState: viewModel.toggleConversationReadState(withID: item.id)",
            "case .reportSpam: spamReportAwaitingAnswer = .init( conversationID: item.id, shownName: ConversationRowView.displayedName( "
                + "snapshot: item.snapshot, conversationObjectID: item.id, currentUserEmail: authSession.userEmail ?? \"\", "
                + "participantLoader: deps.participantLoader ) )",
            "case .archive: viewModel.archiveConversation(withID: item.id)",
        ] {
            XCTAssertTrue(collapsed.contains(expected), "The row's actions no longer have `\(expected)`:\n\(actions)")
        }
    }
}
