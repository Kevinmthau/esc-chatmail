import XCTest
@testable import esc_chatmail

/// Which sync echo takes which optimistic reply's display identity when the
/// echo's Message-ID no longer names the send (`OutboundSendEchoIdentityPairing`).
final class OutboundSendEchoIdentityPairingTests: XCTestCase {
    private typealias Row = OutboundSendEchoIdentityPairing.DeletedOptimisticRow

    /// Revert-check: the record branch of `OutboundSendEchoIdentityPairing.aliases`
    /// (two rows and two echoes leave the one-to-one pairing nothing to pair).
    func testAliases_recordsNameTheEchoes_pairsEachByItsGmailID() {
        XCTAssertEqual(
            OutboundSendEchoIdentityPairing.aliases(
                deletedOptimisticRows: [
                    Row(optimisticMessageID: "opt-1", gmailMessageID: "gmail-1"),
                    Row(optimisticMessageID: "opt-2", gmailMessageID: "gmail-2"),
                ],
                insertedEchoMessageIDs: ["gmail-1", "gmail-2"]
            ),
            ["gmail-1": "opt-1", "gmail-2": "opt-2"]
        )
    }

    /// The swap's shape with no readable record: one optimistic row deleted,
    /// one echo inserted.
    /// Revert-check: the one-to-one branch of `OutboundSendEchoIdentityPairing.aliases`.
    func testAliases_oneRowOneEchoWithoutRecord_pairsThem() {
        XCTAssertEqual(
            OutboundSendEchoIdentityPairing.aliases(
                deletedOptimisticRows: [Row(optimisticMessageID: "opt", gmailMessageID: nil)],
                insertedEchoMessageIDs: ["gmail"]
            ),
            ["gmail": "opt"]
        )
    }

    func testAliases_ambiguousWithoutRecords_pairsNothing() {
        XCTAssertEqual(
            OutboundSendEchoIdentityPairing.aliases(
                deletedOptimisticRows: [
                    Row(optimisticMessageID: "opt-1", gmailMessageID: nil),
                    Row(optimisticMessageID: "opt-2", gmailMessageID: nil),
                ],
                insertedEchoMessageIDs: ["gmail-1", "gmail-2"]
            ),
            [:]
        )
    }

    /// A row whose record names a message this change did not insert is that
    /// message's: it never pairs with another echo by elimination.
    func testAliases_recordNamesAnotherMessage_pairsNothing() {
        XCTAssertEqual(
            OutboundSendEchoIdentityPairing.aliases(
                deletedOptimisticRows: [Row(optimisticMessageID: "opt", gmailMessageID: "gmail-elsewhere")],
                insertedEchoMessageIDs: ["gmail-other"]
            ),
            [:]
        )
    }

    func testAliases_noDeletedRowOrNoEcho_pairsNothing() {
        XCTAssertEqual(
            OutboundSendEchoIdentityPairing.aliases(deletedOptimisticRows: [], insertedEchoMessageIDs: ["gmail"]),
            [:]
        )
        XCTAssertEqual(
            OutboundSendEchoIdentityPairing.aliases(
                deletedOptimisticRows: [Row(optimisticMessageID: "opt", gmailMessageID: nil)],
                insertedEchoMessageIDs: []
            ),
            [:]
        )
    }

    /// The mapper gives an aliased own row the optimistic identity, and an
    /// incoming row never, whatever the alias map says.
    /// Revert-check: `aliasedOutboundSendID` in `ChatMessageRowModelMapper.map`.
    @MainActor
    func testMapper_aliasedOwnEcho_takesTheOptimisticIdentity() throws {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let conversation = ConversationBuilder().visible().recentlyActive().build(in: context)
        let echo = MessageBuilder().withId("gmail-echo").fromMe().inConversation(conversation).build(in: context)
        echo.messageId = "<CALGRnD8synthetic@mail.gmail.com>"
        let incoming = MessageBuilder().withId("gmail-incoming").inConversation(conversation).build(in: context)
        try context.save()
        let aliases = ["gmail-echo": "opt", "gmail-incoming": "opt-2"]

        XCTAssertEqual(
            ChatMessageRowModelMapper.map(echo, outboundSendIdentityAliases: aliases).displayIdentity,
            .outboundSend(optimisticMessageID: "opt")
        )
        XCTAssertEqual(ChatMessageRowModelMapper.map(echo).displayIdentity, .message(echo.objectID))
        XCTAssertEqual(
            ChatMessageRowModelMapper.map(incoming, outboundSendIdentityAliases: aliases).displayIdentity,
            .message(incoming.objectID)
        )
    }
}
