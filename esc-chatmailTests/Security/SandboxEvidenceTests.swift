import XCTest
@testable import esc_chatmail

/// What a read of the App Sandbox entitlement answered, as the tripwire counts it
/// (`SandboxEvidence.entitlement(value:readFailed:)`), and the warning when the entitlement and
/// the container's variable disagree (architecture review 2026-11, mac-platform#6).
///
/// Pure, so it runs on iOS: the `CFTypeRef` values are the shapes a signature's entitlement can
/// take.
final class SandboxEvidenceTests: XCTestCase {
    private let variable = [SandboxTripwirePolicy.containerIdentifierEnvironmentKey: "com.esc.inboxchat"]

    func testEntitlement_aBooleanTrue_isPresent() {
        XCTAssertEqual(SandboxEvidence.entitlement(value: kCFBooleanTrue, readFailed: false), .present)
    }

    /// macOS sandboxes only on a real boolean: a build signed with `<integer>1</integer>` runs
    /// unsandboxed, and Swift's bridging read its `NSNumber` 1 as `true`.
    ///
    /// Revert-check: `(value as? Bool) == true` in place of the `CFBooleanGetTypeID()` check fails
    /// this (the integer and the real number read present).
    func testEntitlement_anythingButABooleanTrue_isAbsent() {
        let integerOne: CFTypeRef = NSNumber(value: 1 as Int)
        let realOne: CFTypeRef = NSNumber(value: 1.0 as Double)
        let yes: CFTypeRef = "YES" as CFString

        XCTAssertEqual(SandboxEvidence.entitlement(value: kCFBooleanFalse, readFailed: false), .absent)
        XCTAssertEqual(SandboxEvidence.entitlement(value: integerOne, readFailed: false), .absent)
        XCTAssertEqual(SandboxEvidence.entitlement(value: realOne, readFailed: false), .absent)
        XCTAssertEqual(SandboxEvidence.entitlement(value: yes, readFailed: false), .absent)
    }

    /// A read that answered with nothing: an unsigned or ad-hoc build without the entitlement.
    ///
    /// Revert-check: answering `.unreadable` for nil fails this, and with it an unsigned build
    /// whose scheme sets the variable by hand would open the tripwire again.
    func testEntitlement_noValue_isAbsent() {
        XCTAssertEqual(SandboxEvidence.entitlement(value: nil, readFailed: false), .absent)
    }

    /// Only a failed read lets the variable decide.
    func testEntitlement_aFailedRead_isUnreadable() {
        XCTAssertEqual(SandboxEvidence.entitlement(value: nil, readFailed: true), .unreadable)
        XCTAssertEqual(SandboxEvidence.entitlement(value: kCFBooleanTrue, readFailed: true), .unreadable)
    }

    /// Revert-check: `disagreement` answering nil for a present entitlement without the variable
    /// fails this, and a macOS that drops the variable would go unnoticed.
    func testDisagreement_isNamedInEitherDirection_andNotWhereTheyAgree() {
        let presentWithoutVariable = SandboxEvidence(entitlement: .present, environment: [:])
        let absentWithVariable = SandboxEvidence(entitlement: .absent, environment: variable)

        XCTAssertNotNil(SandboxEvidence.disagreement(presentWithoutVariable))
        XCTAssertNotNil(SandboxEvidence.disagreement(absentWithVariable))
        XCTAssertNil(SandboxEvidence.disagreement(SandboxEvidence(entitlement: .present, environment: variable)))
        XCTAssertNil(SandboxEvidence.disagreement(SandboxEvidence(entitlement: .absent, environment: [:])))
        XCTAssertNil(SandboxEvidence.disagreement(.environmentOnly(variable)))
        XCTAssertNil(SandboxEvidence.disagreement(.environmentOnly([:])))
        for message in [presentWithoutVariable, absentWithVariable].compactMap(SandboxEvidence.disagreement) {
            XCTAssertFalse(message.contains("/"), "No path: \(message)")
        }
    }
}
