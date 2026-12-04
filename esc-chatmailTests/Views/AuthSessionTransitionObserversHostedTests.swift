import SwiftUI
import XCTest
@testable import esc_chatmail

@MainActor
final class AuthSessionTransitionObserversHostedTests: XCTestCase {
    // Revert-check: a plain let for AuthSessionTransitionObservers.authSession misses the
    // publish until the parent view happens to update.
    func testAuthSessionTransitionObservers_isAuthenticatedPublished_callsHandlerOnce() async throws {
        let session = try makeSession()
        var actions: [AppLifecyclePolicy.SyncAction] = []
        var stops = 0
        _ = try mountInTestWindow(observer(for: session, phase: .active, recovered: { action in
            XCTAssertTrue(session.canAccessMailbox)
            actions.append(action)
        }, lost: { stops += 1 }))

        session.isAuthenticated = true
        try await waitUntil { !actions.isEmpty }
        XCTAssertEqual(actions, [.startForegroundSync])

        session.isAuthenticated = false
        try await waitUntil { stops > 0 }
        XCTAssertEqual(stops, 1)
        XCTAssertEqual(actions, [.startForegroundSync])
    }

    // Revert-check: observing isAuthenticated alone misses the loss of mailbox access.
    func testAuthSessionTransitionObservers_reauthenticationRequired_callsHandlerOnce() async throws {
        let session = try makeSession()
        session.isAuthenticated = true
        var stops = 0
        _ = try mountInTestWindow(observer(for: session, phase: .active, recovered: { _ in
            XCTFail("Mailbox access was not restored")
        }, lost: {
            XCTAssertFalse(session.canAccessMailbox)
            stops += 1
        }))

        session.requireReauthentication()
        try await waitUntil { stops > 0 }
        XCTAssertEqual(stops, 1)
    }

    #if os(iOS)
    // Revert-check: delivering recovery only in a sync-start or BGTask branch skips
    // reconciliation while inactive. A later activation starts sync without recovering again.
    func testInactiveRecovery_thenActivation_reconcilesOnceAndStartsSyncAtActivation() async throws {
        let session = try makeSession()
        var recoveryActions: [AppLifecyclePolicy.SyncAction] = []
        var reconciliations = 0
        var activationActions: [AppLifecyclePolicy.SyncAction] = []
        func root(phase: ScenePhase) -> some View {
            observer(
                for: session, phase: phase,
                reconcile: { reconciliations += 1 },
                recovered: { recoveryActions.append($0) }
            )
            .onChange(of: phase) { _, phase in
                activationActions.append(AppLifecyclePolicy.syncAction(
                    forScenePhase: phase, platform: .iOS, isInitialized: true,
                    canAccessMailbox: session.canAccessMailbox
                ))
            }
        }
        let host = try mountInTestWindow(root(phase: .inactive))
        session.isAuthenticated = true
        try await waitUntil { !recoveryActions.isEmpty }
        XCTAssertEqual(recoveryActions, [.none])
        XCTAssertEqual(reconciliations, 1)

        host.rootView = root(phase: .active)
        try await waitUntil { !activationActions.isEmpty }
        XCTAssertEqual(activationActions, [.startForegroundSync])
        XCTAssertEqual(recoveryActions, [.none])
        XCTAssertEqual(reconciliations, 1)
    }

    // Revert-check: handling background arming only in the isAuthenticated observer
    // drops the reconnect. Both sessions publish isAuthenticated == true; replacing the
    // input to the same mounted view supplies the post-sign-in state without Google.
    func testBackgroundRecovery_armsOnceForSignInAndForReauthenticationAlone() async throws {
        let session = try makeSession()
        var recoveryActions: [AppLifecyclePolicy.SyncAction] = []
        var reconciliations = 0
        var stops = 0
        func root(session: AuthSession) -> some View {
            observer(
                for: session, phase: .background,
                reconcile: { reconciliations += 1 },
                recovered: { recoveryActions.append($0) },
                lost: { stops += 1 }
            )
        }
        let host = try mountInTestWindow(root(session: session))
        session.isAuthenticated = true
        try await waitUntil { recoveryActions.count == 1 }
        XCTAssertEqual(recoveryActions, [.armBackgroundTasks])
        XCTAssertEqual(reconciliations, 1)

        session.requireReauthentication()
        try await waitUntil { stops > 0 }
        let reconnected = try makeSession()
        reconnected.isAuthenticated = true
        host.rootView = root(session: reconnected)
        try await waitUntil { recoveryActions.count >= 2 }
        XCTAssertEqual(recoveryActions, [.armBackgroundTasks, .armBackgroundTasks])
        XCTAssertEqual(reconciliations, 2)
        XCTAssertEqual(stops, 1)
    }
    #endif

    private func observer(
        for session: AuthSession,
        phase: ScenePhase,
        reconcile: @escaping () -> Void = {},
        recovered: @escaping (AppLifecyclePolicy.SyncAction) -> Void,
        lost: @escaping () -> Void = { XCTFail("Unexpected loss of mailbox access") }
    ) -> some View {
        Color.clear.modifier(AuthSessionTransitionObservers(
            authSession: session,
            scenePhase: phase,
            isApplicationInBackground: { phase == .background },
            reconcileAbandonedSends: reconcile,
            performRecoverySyncAction: recovered,
            onMailboxAccessLost: lost
        ))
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
