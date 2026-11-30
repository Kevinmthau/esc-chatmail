import XCTest

/// Where `esc_chatmailApp.init` takes the single-instance lock (architecture review 2026-11,
/// mac-platform#2), read from the source text: no test may run the app's `init`, and the Mac
/// test host, which runs it, takes no lock.
final class MacSingleInstanceGuardSourceTests: XCTestCase {
    /// Second, right after the unit-test host's guard (which must stay first) and before
    /// anything that touches the disk: directories made, pasted images removed, the store.
    ///
    /// Revert-check: move `MacSingleInstanceGuard.takeLockOrExit()` below
    /// `configureGoogleSignIn()` in `esc_chatmailApp.init`, or drop it.
    ///
    /// HONEST SCOPE: proves the call's place and its macOS branch, not that the branch runs.
    func testAppInit_takesTheLockRightAfterTheTestHostGuard_inAMacOSBranch() throws {
        let source = try repositorySource("esc-chatmail/App/esc_chatmailApp.swift")
        let lines = source.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        let initIndex = try XCTUnwrap(lines.firstIndex(of: "init() {"), "esc_chatmailApp must declare init()")
        let statements = lines[(initIndex + 1)...].filter { !$0.isEmpty && !$0.hasPrefix("//") }

        XCTAssertEqual(
            Array(statements.prefix(6)),
            [
                "#if os(macOS)", "MacUnitTestHostGuard.exitUnlessPermitted()", "#endif",
                "#if os(macOS)", "MacSingleInstanceGuard.takeLockOrExit()", "#endif"
            ]
        )
        XCTAssertEqual(lines.filter { $0.contains("MacSingleInstanceGuard.takeLockOrExit(") }.count, 1)
    }
}
