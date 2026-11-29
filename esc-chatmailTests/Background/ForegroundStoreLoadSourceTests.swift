import XCTest
@testable import esc_chatmail

/// What no hosted test can run, pinned from source: the launch's preparation handing its
/// attempt to `ForegroundStoreLoader` (`prepareProductionAppPersistence` runs the real
/// fresh-install check first), the order inside the attempt, the Mac's quit hold, and the
/// two platform grants of background time (a test may not take UIKit's time or turn the Mac's
/// sudden termination off). The loader's behavior is `ForegroundStoreLoaderTests`'; the
/// policy, the floor and the lease are `ForegroundStoreUpdateTests`'.
final class ForegroundStoreLoadSourceTests: XCTestCase {
    // Revert-check: `prepareProductionAppPersistence` opening the store itself again instead
    // of through `ForegroundStoreLoader.shared.attempt()`.
    func testPreparation_handsItsAttemptToTheLoader() throws {
        let body = try body(of: "private func prepareProductionAppPersistence() async -> Bool {", in: "esc-chatmail/App/AppStartupBootstrap.swift")

        XCTAssertTrue(body.contains("return await ForegroundStoreLoader.shared.attempt()"), body)
        XCTAssertFalse(body.contains("persistentContainer"), body)
        XCTAssertFalse(body.contains("retryLoadAfterFailure"), body)
    }

    // Revert-check: moving the `ForegroundStoreLoadPolicy.plan(` call below the container's
    // first touch, or below the retry's reload, in `ForegroundStoreLoader.attempt` (a
    // migration then starts before the floor is asked).
    func testAttempt_asksThePlanBeforeItTouchesOrReloadsTheStore() throws {
        let body = try attemptBody()

        let plan = try XCTUnwrap(body.range(of: "ForegroundStoreLoadPolicy.plan("), body)
        let retry = try XCTUnwrap(body.range(of: "stack.retryLoadAfterFailure()"), body)
        let touch = try XCTUnwrap(body.range(of: "_ = stack.persistentContainer"), body)
        XCTAssertLessThan(plan.lowerBound, retry.lowerBound)
        XCTAssertLessThan(plan.lowerBound, touch.lowerBound)
        let refusal = try XCTUnwrap(body.range(of: "case .refuseForSpace(let refusal):"), body)
        let refusalEnd = try XCTUnwrap(body.range(of: "case .load(let loadMigrates):", range: refusal.upperBound..<body.endIndex))
        XCTAssertTrue(body[refusal.upperBound..<refusalEnd.lowerBound].contains("return false"))
    }

    // Revert-check: taking background time or setting the updating state outside
    // `if migrates {`, or dropping `endBackgroundTime?()` from the `defer` in
    // `ForegroundStoreLoader.attempt` (the grant then outlives the load, which UIKit answers
    // at expiry by killing the process).
    func testAttempt_holdsBackgroundTimeOnlyWhileAMigrationRuns_andEndsItWhateverHappens() throws {
        let body = try attemptBody()

        let migrates = try XCTUnwrap(body.range(of: "if migrates {"), body)
        let elseBranch = try XCTUnwrap(body.range(of: "} else {", range: migrates.upperBound..<body.endIndex))
        let migratingArm = body[migrates.upperBound..<elseBranch.lowerBound]
        XCTAssertTrue(migratingArm.contains("loadingModel.setUpdatingStore(true)"), String(migratingArm))
        XCTAssertTrue(migratingArm.contains("backgroundTime.begin()"), String(migratingArm))
        XCTAssertEqual(body.components(separatedBy: "setUpdatingStore(true)").count - 1, 1, body)
        let deferBlock = try XCTUnwrap(body.range(of: "defer {", range: elseBranch.upperBound..<body.endIndex))
        let deferEnd = try XCTUnwrap(body.range(of: "}", range: deferBlock.upperBound..<body.endIndex))
        let deferred = body[deferBlock.upperBound..<deferEnd.lowerBound]
        XCTAssertTrue(deferred.contains("endBackgroundTime?()"), String(deferred))
        XCTAssertTrue(deferred.contains("loadingModel.setUpdatingStore(false)"), String(deferred))
    }

    // Revert-check: `hasStoreUpdateInFlight: false` (or any other value than the shared
    // lease's), or the wait without `storeUpdates: storeUpdates,`, in
    // `MacAppDelegate.applicationShouldTerminate` (a Cmd-Q during the launch's migration then
    // stops it part-way). The review found the first passed every test before this.
    func testMacQuit_decidesAndWaitsOnTheStoreUpdate() throws {
        let body = try body(
            of: "func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {",
            in: "esc-chatmail/Platform/MacAppDelegate.swift"
        )

        XCTAssertTrue(body.contains("let storeUpdates = StoreUpdateBackgroundTime.shared"), body)
        XCTAssertTrue(body.contains("hasStoreUpdateInFlight: storeUpdates.isUpdating"), body)
        XCTAssertTrue(body.contains("storeUpdates: storeUpdates,"), body)
    }

    // Revert-check: passing `expirationHandler: nil` (or a handler that is not the lease's)
    // in `UIKitStoreUpdateBackgroundTimeProvider.begin` (an expired grant is then never
    // ended, and UIKit kills the process), or ending it with anything but
    // `endBackgroundTask`.
    func testUIKitProvider_handsUIKitTheLeasesExpiration_andEndsItsOwnTask() throws {
        let source = try code("esc-chatmail/Platform/UIKitStoreUpdateBackgroundTimeProvider.swift")

        XCTAssertTrue(source.contains("UIApplication.shared.beginBackgroundTask("), source)
        XCTAssertTrue(source.contains("expirationHandler: onExpiration"), source)
        XCTAssertTrue(source.contains("UIApplication.shared.endBackgroundTask(identifier)"), source)
    }

    // Revert-check: any other options than exactly sudden and automatic termination off in
    // `MacStoreUpdateBackgroundTimeProvider.begin` (`.idleSystemSleepDisabled` would keep the
    // Mac awake; `.userInitiated` implies it), or an `end` that does not end the activity.
    func testMacProvider_turnsOnlyTerminationOff_andEndsTheActivity() throws {
        let source = try code("esc-chatmail/Platform/MacStoreUpdateBackgroundTimeProvider.swift")

        XCTAssertTrue(source.contains("options: [.suddenTerminationDisabled, .automaticTerminationDisabled],"), source)
        for keepsAwake in ["idleSystemSleepDisabled", "idleDisplaySleepDisabled", ".userInitiated", ".background"] {
            XCTAssertFalse(source.contains(keepsAwake), keepsAwake)
        }
        XCTAssertTrue(source.contains("ProcessInfo.processInfo.endActivity(activity)"), source)
    }

    // MARK: - Helpers

    private func attemptBody() throws -> String {
        try body(of: "func attempt() async -> Bool {", in: "esc-chatmail/App/ForegroundStoreLoader.swift")
    }

    /// The body of the function whose declaration line is `declaration`, up to the first line
    /// that closes it at its indentation, comment lines left out.
    private func body(of declaration: String, in path: String) throws -> String {
        let source = try code(path)
        let start = try XCTUnwrap(source.range(of: declaration), "No \(declaration) in \(path)")
        let lineStart = source[..<start.lowerBound].lastIndex(of: "\n").map { source.index(after: $0) } ?? source.startIndex
        let indentation = String(source[lineStart..<start.lowerBound])
        let end = try XCTUnwrap(
            source.range(of: "\n\(indentation)}\n", range: start.upperBound..<source.endIndex),
            "No end of \(declaration)"
        )
        return String(source[start.upperBound..<end.lowerBound])
    }

    /// The source with its comment lines removed.
    private func code(_ path: String) throws -> String {
        try repositorySource(path)
            .components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }
}
