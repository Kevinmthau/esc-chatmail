import XCTest
@testable import esc_chatmail

/// Covers `AppliedAccountAddresses`, the record of the account addresses the stored
/// conversations' hashes were last brought in line with. What the contact pass does with
/// it is in `ContactUnificationCleanupTests`; that a sign-out removes it is in
/// `AuthSessionTests`.
final class AppliedAccountAddressesTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "AppliedAccountAddressesTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testAddresses_recorded_areAnsweredNormalized() {
        let applied = AppliedAccountAddresses(defaults: defaults)
        XCTAssertNil(applied.addresses(forKnown: ["me@example.com"]), "Nothing recorded yet")

        applied.markApplied(["Me@Example.com", "Alias@Example.com"])

        XCTAssertEqual(applied.addresses(forKnown: ["me@example.com"]), ["me@example.com", "alias@example.com"])
    }

    /// A record sharing no address with the account asking is another account's, and
    /// says nothing about this one's conversations.
    ///
    /// Revert-check: the `isDisjoint(with:)` guard in
    /// `AppliedAccountAddresses.addresses(forKnown:)`.
    func testAddresses_recordOfAnotherAccount_isNoRecord() {
        let applied = AppliedAccountAddresses(defaults: defaults)
        applied.markApplied(["first@example.com", "first.alias@example.com"])

        XCTAssertNil(applied.addresses(forKnown: ["second@example.com"]))
        XCTAssertEqual(
            applied.addresses(forKnown: ["first@example.com", "first.new@example.com"]),
            ["first@example.com", "first.alias@example.com"],
            "The same account with a send-as address added is still its record"
        )
    }

    /// Revert-check: the `removeObject` in `AppliedAccountAddresses.forget(in:)`.
    func testForget_removesTheRecord() {
        let applied = AppliedAccountAddresses(defaults: defaults)
        applied.markApplied(["me@example.com"])

        AppliedAccountAddresses.forget(in: defaults)

        XCTAssertNil(applied.addresses(forKnown: ["me@example.com"]))
        XCTAssertNil(defaults.object(forKey: AppliedAccountAddresses.defaultsKey))
    }

    /// Under unit tests the shared record is inert: it answers that the addresses asked
    /// about were applied, so every suite that does not pass a record of its own repairs
    /// as before the record existed, and it writes nothing to the standard defaults.
    ///
    /// Revert-check: the `isRunningUnitTests` branch of `AppliedAccountAddresses.shared`
    /// (the standard record answers nil here, where nothing is recorded, and writes).
    func testShared_underUnitTests_isInert() {
        let before = UserDefaults.standard.object(forKey: AppliedAccountAddresses.defaultsKey)
        let known: Set<String> = ["inert.\(UUID().uuidString.lowercased())@example.com"]

        XCTAssertEqual(AppliedAccountAddresses.shared.addresses(forKnown: known), known)
        AppliedAccountAddresses.shared.markApplied(known)

        XCTAssertEqual(
            UserDefaults.standard.object(forKey: AppliedAccountAddresses.defaultsKey) as? [String],
            before as? [String]
        )
    }
}
