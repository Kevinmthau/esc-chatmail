import XCTest
@testable import esc_chatmail

/// The Mac's `BackgroundActivityTaskRegistry` runs each activity through
/// `DeferrableActivityRunner`, which `DeferrableActivityRunnerTests` runs, and on a deferral
/// completes the activity once, after the handler has returned, with the activity pending
/// again and its due date kept (architecture review 2026-11, mac-platform#4).
///
/// HONEST SCOPE: this reads source text. `NSBackgroundActivityScheduler` is the system's and
/// cannot be fired in a test, and no activity has been deferred on a Mac.
final class BackgroundActivityDeferralSourceTests: XCTestCase {
    // Revert-check: `await registration.handler()` in place of the runner's call in
    // `BackgroundActivityTaskRegistry.runActivity` fails the first assertion; dropping
    // `scheduledActivities[identifier] = activity` from its deferral branch fails the second.
    func testRunActivity_runsTheHandlerThroughTheRunner_andRestoresTheActivityWhenDeferred() throws {
        let source = try repositorySource("esc-chatmail/Platform/BackgroundActivityTaskRegistry.swift")
        let start = try XCTUnwrap(source.range(of: "    private func runActivity("), "No runActivity")
        let end = try XCTUnwrap(source.range(of: "    private func storedDueDate(", range: start.upperBound..<source.endIndex))
        let body = String(source[start.lowerBound..<end.lowerBound])

        XCTAssertTrue(body.contains("let outcome = await runner.run(handler: { await handler().reportsSuccess }, shouldDefer: shouldDefer)"), body)
        let deferral = try XCTUnwrap(body.range(of: "guard case .finished(let success) = outcome else {"), body)
        let deferralBranch = String(body[deferral.upperBound...].prefix(1_200))
        let restore = try XCTUnwrap(deferralBranch.range(of: "scheduledActivities[identifier] = activity"), deferralBranch)
        let complete = try XCTUnwrap(deferralBranch.range(of: "completion(.deferred)"), deferralBranch)
        XCTAssertLessThan(restore.lowerBound, complete.lowerBound, "The activity is pending again before it completes")
        let branchEnd = try XCTUnwrap(deferralBranch.range(of: "            return\n"), deferralBranch)
        XCTAssertFalse(
            deferralBranch[..<branchEnd.lowerBound].contains("storeDueDate"),
            "A deferred run keeps its due date"
        )
    }
}
