import SwiftUI
import XCTest
@testable import esc_chatmail

@MainActor
final class AuthSessionTransitionObserversHostedTests: XCTestCase {
    // Revert-check: a plain let for AuthSessionTransitionObservers.authSession misses the
    // publish until the parent view happens to update.
    func testAuthSessionTransitionObservers_isAuthenticatedPublished_callsHandlerOnce() async throws {
        let session = try makeSession()
        var changes: [Bool] = []
        _ = try mountInTestWindow(Color.clear.modifier(AuthSessionTransitionObservers(
            authSession: session,
            onAuthenticationChange: { isAuthenticated in
                changes.append(isAuthenticated)
                XCTAssertEqual(session.canAccessMailbox, isAuthenticated)
            },
            onReauthenticationRequirementChange: { _ in XCTFail("Reauthentication did not change") }
        )))

        session.isAuthenticated = true
        try await waitUntil { !changes.isEmpty }
        XCTAssertEqual(changes, [true])

        session.isAuthenticated = false
        try await waitUntil { changes.count >= 2 }
        XCTAssertEqual(changes, [true, false])
    }

    // Revert-check: without @ObservedObject on AuthSessionTransitionObservers.authSession,
    // the running session receives no callback when its credentials need a new sign-in.
    func testAuthSessionTransitionObservers_reauthenticationRequired_callsHandlerOnce() async throws {
        let session = try makeSession()
        session.isAuthenticated = true
        var changes: [Bool] = []
        _ = try mountInTestWindow(Color.clear.modifier(AuthSessionTransitionObservers(
            authSession: session,
            onAuthenticationChange: { _ in XCTFail("Authentication did not change") },
            onReauthenticationRequirementChange: { isRequired in
                changes.append(isRequired)
                XCTAssertFalse(session.canAccessMailbox)
            }
        )))

        session.requireReauthentication()
        try await waitUntil { !changes.isEmpty }
        XCTAssertEqual(changes, [true])
    }

    private func makeSession() throws -> AuthSession {
        let suiteName = "AuthSessionTransitionObserversHostedTests.\(UUID().uuidString)"
        return AuthSession(
            tokenManagerProvider: { MockTokenManager() },
            keychainService: MockKeychainService(),
            userDefaults: try XCTUnwrap(UserDefaults(suiteName: suiteName))
        )
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}
