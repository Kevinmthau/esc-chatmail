import XCTest
@testable import esc_chatmail

/// A pending action's payload is read typed and still from the JSON earlier builds stored
/// (architecture review 2026-11, concurrency-model#6).
final class PendingActionPayloadTests: XCTestCase {
    func testPayload_ofTheJSONEarlierBuildsStored_readsItsMessageIDs() {
        // The shape `PendingActionEnqueue` writes, as a fixture of `PendingActionsManagerTests`
        // spells it. The enqueue's own string is covered end to end by
        // `MessageActionsTests.testArchiveConversation_actionCompletes_clearsEveryMarkerItCovers`.
        XCTAssertEqual(
            PendingActionPayload(json: #"{"messageIds":["snapshot-message"]}"#)?.messageIds,
            ["snapshot-message"]
        )
        XCTAssertEqual(
            PendingActionPayload(json: #"{"messageIds":["a","b"],"other":1}"#)?.messageIds,
            ["a", "b"]
        )
    }

    // Revert-check: the `as? [String]` in `PendingActionPayload.init(json:)`. Read the array
    // leniently (dropping what is not a string, or decoding with `Codable`, which throws for the
    // whole payload) and an action whose stored `messageIds` held a number would change a
    // different set of messages than `payload["messageIds"] as? [String]` did, which was none.
    func testPayload_messageIDsThatAreNotAnArrayOfStrings_readAsAbsent() throws {
        for json in [#"{"messageIds":"one"}"#, #"{"messageIds":[1,2]}"#, #"{"messageIds":["a",1]}"#, #"{}"#] {
            let payload = try XCTUnwrap(PendingActionPayload(json: json), json)
            XCTAssertNil(payload.messageIds, json)
        }
    }

    func testPayload_withNoJSONObject_isNil() {
        for json in [nil, "", "not json", "[1,2]", #""messageIds""#] {
            XCTAssertNil(PendingActionPayload(json: json), String(describing: json))
        }
    }

    // Revert-check: `PendingActionTargets.messageIDs(actionType:messageId:payloadString:)` reading
    // anything but `PendingActionPayload(json:)`'s answer, e.g. passing nil, drops the payload's
    // targets from label reconciliation's shield.
    func testTargets_fromTheStoredJSON_readThePayloadsMessageIDs() {
        XCTAssertEqual(
            PendingActionTargets.messageIDs(
                actionType: .archiveConversation,
                messageId: nil,
                payloadString: #"{"messageIds":["one","","two"]}"#
            ),
            ["one", "two"]
        )
    }
}
