import XCTest
@testable import esc_chatmail

/// Where the app owns the mailbox-wide launch passes (architecture review 2026-11,
/// startup-lifecycle#5; `MailboxLaunchPassService`). The passes' own behaviour, and that each
/// coordinator runs only its own set, are pinned in `ConversationLaunchRepairCoordinatorTests`
/// and `ConversationNameRefreshMigrationTests`.
///
/// HONEST SCOPE: this reads source text. The app's `initializeApp` and session start do not run
/// in the unit-test host, so nothing here starts a session.
final class MailboxLaunchPassServiceSourceTests: XCTestCase {
    /// The service is made once the store is ready and before the launch restore, so its
    /// `.syncCompleted` re-arm subscribes before the first sync can end.
    ///
    /// Revert-check: moving `_ = dependencies.mailboxLaunchPasses` below the
    /// `restoreAuthenticationIfNeeded()` call in `initializeApp` fails this.
    func testInitializeApp_makesTheServiceBeforeTheRestore() throws {
        let source = try repositorySource("esc-chatmail/App/esc_chatmailApp.swift")
        let body = try XCTUnwrap(section(of: source, from: "private func initializeApp() async {", to: "\n    }\n"))
        let made = try XCTUnwrap(body.range(of: "_ = dependencies.mailboxLaunchPasses"))
        let restored = try XCTUnwrap(body.range(of: "restoreAuthenticationIfNeeded()"))
        let unitTestGuard = try XCTUnwrap(body.range(of: "if isRunningUnitTests {"))
        XCTAssertLessThan(unitTestGuard.lowerBound, made.lowerBound, "Never in the unit-test host")
        XCTAssertLessThan(made.lowerBound, restored.lowerBound)
    }

    /// The passes start when the foreground session starts, and stop when it stops for the
    /// session's authentication ending or its credentials needing a new sign-in.
    ///
    /// Revert-check: dropping `dependencies.mailboxLaunchPasses.start()` from
    /// `startForegroundSyncSession`, or `.cancel()` from `handleAuthStateChange` or
    /// `handleReauthenticationRequirementChange`, fails this.
    func testTheSession_startsAndCancelsThePasses() throws {
        let source = try repositorySource("esc-chatmail/App/esc_chatmailApp.swift")
        let start = try XCTUnwrap(section(of: source, from: "private func startForegroundSyncSession(", to: "\n    }\n"))
        XCTAssertTrue(start.contains("if startedSession {\n            // The mailbox-wide launch passes, once the session can reach the mailbox.\n            dependencies.mailboxLaunchPasses.start()"))
        let authChange = try XCTUnwrap(section(of: source, from: "private func handleAuthStateChange(", to: "\n    }\n"))
        XCTAssertTrue(authChange.contains("dependencies.mailboxLaunchPasses.cancel()"))
        let reauthentication = try XCTUnwrap(section(of: source, from: "private func handleReauthenticationRequirementChange(", to: "\n    }\n"))
        let required = try XCTUnwrap(section(of: reauthentication, from: "if isRequired {", to: "} else if"))
        XCTAssertTrue(required.contains("dependencies.mailboxLaunchPasses.cancel()"))
    }

    /// The list's coordinator is made with the per-launch passes and nothing else.
    ///
    /// Revert-check: `passes: .all` in `ConversationListViewModel.init` fails this.
    func testTheList_runsThePerLaunchPassesOnly() throws {
        let source = try repositorySource("esc-chatmail/ViewModels/ConversationListViewModel.swift")
        XCTAssertTrue(source.contains("bodyDamageRepairQueue: resolvedDependencies.bodyDamageRepairQueue,\n            passes: .perLaunch\n"))
    }

    /// On iOS the passes' background task is registered in `App.init`, with the other handlers,
    /// before anything can submit it, and the app's runner is the one that keeps it submitted;
    /// the Mac's runner has none.
    ///
    /// Revert-check: dropping `_ = LaunchRepairBackgroundTask.shared` from
    /// `configureBackgroundTasks`, or the task from `Dependencies`' `mailboxLaunchPasses`, fails
    /// this.
    func testTheBackgroundTask_isRegisteredAtLaunch_andKeptByTheAppsRunner() throws {
        let app = try repositorySource("esc-chatmail/App/esc_chatmailApp.swift")
        let configure = try XCTUnwrap(section(of: app, from: "private func configureBackgroundTasks() {", to: "\n    }\n"))
        let iosBranch = try XCTUnwrap(section(of: configure, from: "#if os(iOS)", to: "#endif"))
        XCTAssertTrue(iosBranch.contains("_ = LaunchRepairBackgroundTask.shared"))

        let dependencies = try repositorySource("esc-chatmail/Services/Dependencies/Dependencies.swift")
        let runner = try XCTUnwrap(section(of: dependencies, from: "private(set) lazy var mailboxLaunchPasses", to: "}()"))
        XCTAssertTrue(runner.contains("#if os(iOS)\n        let backgroundContinuation: (any MailboxLaunchPassBackgroundContinuation)? = LaunchRepairBackgroundTask.shared\n        #else\n        let backgroundContinuation: (any MailboxLaunchPassBackgroundContinuation)? = nil"))
        XCTAssertTrue(runner.contains("backgroundContinuation: backgroundContinuation"))
    }

    private func section(of source: String, from start: String, to end: String) -> String? {
        guard let startRange = source.range(of: start),
              let endRange = source.range(of: end, range: startRange.upperBound..<source.endIndex) else {
            return nil
        }
        return String(source[startRange.lowerBound..<endRange.upperBound])
    }
}
