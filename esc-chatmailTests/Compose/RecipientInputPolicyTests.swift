import XCTest
@testable import esc_chatmail

final class RecipientInputPolicyTests: XCTestCase {
    func testSeparator_preservesNamesAndCommitsOnlyValidAddresses() {
        XCTAssertNil(RecipientInputPolicy.separatorInput("Mary Jane ", recipients: []))
        XCTAssertNil(RecipientInputPolicy.separatorInput("  ", recipients: []))
        XCTAssertNil(RecipientInputPolicy.separatorInput("Mary,", recipients: []))
        XCTAssertEqual(RecipientInputPolicy.separatorInput("mary@example.com ", recipients: []), "mary@example.com")
        XCTAssertEqual(RecipientInputPolicy.separatorInput("mary@example.com,", recipients: []), "mary@example.com")
    }
    /// Revert-check: validate the untrimmed text in RecipientInputPolicy.classify.
    func testClassify_addressWithSpaceOrMixedCase_isAddress() {
        XCTAssertEqual(RecipientInputPolicy.classify("  Amy@Example.Com ", recipients: []), .address("Amy@Example.Com"))
        XCTAssertEqual(RecipientInputPolicy.classify("  \n  ", recipients: []), .empty)
        XCTAssertEqual(RecipientInputPolicy.classify("", recipients: []), .empty)
    }

    /// Revert-check: compare the raw chip and input spellings in RecipientInputPolicy.classify.
    func testClassify_gmailDotOrPlusFormOfAChip_isAlreadyARecipient() {
        let chip = Recipient(email: "First.Last+work@gmail.com")
        for alias in ["firstlast+other@googlemail.com", "first.last@GMAIL.com", chip.email] {
            XCTAssertEqual(RecipientInputPolicy.classify(alias, recipients: [chip]), .alreadyRecipient)
        }
    }

    /// Revert-check: include invalid saved chips when matching a normalized address.
    func testClassify_validCorrectionOfInvalidChip_keepsTheCorrection() {
        let invalid = Recipient(email: "a..b@gmail.com")
        XCTAssertFalse(invalid.isValid)
        XCTAssertEqual(RecipientInputPolicy.classify("ab@gmail.com", recipients: [invalid]), .address("ab@gmail.com"))
    }

    /// Revert-check: extract a substring instead of validating the entire To field.
    func testClassify_partialOrNamedText_isNotAnAddress() {
        for text in ["jo", "bob@exam", "Name <a@x.com>"] {
            XCTAssertEqual(RecipientInputPolicy.classify(text, recipients: []), .notAnAddress)
        }
    }

    /// Revert-check: keep the pending text in RecipientManager's alreadyRecipient branch.
    @MainActor
    func testCommit_duplicateClearsTheFieldAndKeepsTheOriginalChip() {
        let manager = RecipientManager()
        manager.addRecipient(email: "friend@example.com", displayName: "First")
        manager.recipientInput = "friend@example.com"
        XCTAssertTrue(manager.addRecipientFromInput())
        XCTAssertEqual(manager.recipientInput, "")
        XCTAssertEqual(manager.recipients.map(\.email), ["friend@example.com"])
        XCTAssertEqual(manager.recipients.first?.displayName, "First")
    }

    @MainActor
    func testAddRecipient_preservesListedSpellingAndDeduplicatesCaseVariants() {
        let manager = RecipientManager()
        manager.addRecipient(email: "First.Last+work@Gmail.com", preserveAddressCase: true)
        manager.addRecipient(email: "first.last+work@gmail.com", preserveAddressCase: true)
        XCTAssertEqual(manager.recipients.map(\.email), ["First.Last+work@Gmail.com"])
    }
}
