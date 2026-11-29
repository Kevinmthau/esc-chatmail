import XCTest
@testable import esc_chatmail

/// When the open Participants sheet resolves its rows again on a `.personDisplayInfoDidChange`
/// (`ParticipantsListPolicy.refreshes`): for a change of every name (the Contacts
/// coordinator's broadcast) or of an address it shows, and not for the other names a sync
/// writes (architecture review 2026-11, contacts-person#4).
final class ParticipantsListRefreshPolicyTests: XCTestCase {
    // Revert-check: `changedEmails.isEmpty ||` in `refreshes` (the coordinator's broadcast
    // after a change in Contacts no longer reaches the sheet).
    func testRefreshes_aChangeOfEveryName() {
        XCTAssertTrue(ParticipantsListPolicy.refreshes(changedEmails: [], shownEmails: ["bob@x.example"]))
    }

    func testRefreshes_aChangeOfAShownAddress() {
        XCTAssertTrue(ParticipantsListPolicy.refreshes(
            changedEmails: ["bob@x.example", "zed@x.example"],
            shownEmails: ["bob@x.example"]
        ))
    }

    // Revert-check: `!changedEmails.isDisjoint(with: shownEmails)` in `refreshes` (answered
    // true, every name a sync writes reloads an open sheet).
    func testDoesNotRefresh_aChangeOfAnotherAddress() {
        XCTAssertFalse(ParticipantsListPolicy.refreshes(
            changedEmails: ["zed@x.example"],
            shownEmails: ["bob@x.example"]
        ))
    }
}
