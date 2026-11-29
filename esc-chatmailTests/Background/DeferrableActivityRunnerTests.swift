import XCTest
@testable import esc_chatmail

/// `DeferrableActivityRunner`: the Mac's maintenance activities ask the system whether to
/// stop while they run, not only before they start (architecture review 2026-11,
/// mac-platform#4). Platform-neutral, so this runs in the default plan on iOS and CI;
/// `BackgroundActivityDeferralSourceTests` pins that the Mac's registry uses it.
@MainActor
final class DeferrableActivityRunnerTests: XCTestCase {
    private let runner = DeferrableActivityRunner(
        pollInterval: .milliseconds(1),
        sleep: { try await Task.sleep(for: $0) }
    )

    func testRun_noDeferral_finishesWithTheHandlersAnswer() async {
        let asks = Counter()

        let outcome = await runner.run(handler: { true }, shouldDefer: { asks.increment(); return false })

        XCTAssertEqual(outcome, .finished(success: true))
    }

    // Revert-check: dropping `work.cancel()` from the watcher in `DeferrableActivityRunner.run`
    // leaves the handler running to its own deadline, never cancelled.
    func testRun_deferralWhileRunning_cancelsTheHandler_andAnswersOnlyAfterItReturns() async {
        let log = EventLog()
        let asks = Counter()

        let outcome = await runner.run(
            handler: {
                let deadline = Date().addingTimeInterval(5)
                while !Task.isCancelled, Date() < deadline {
                    try? await Task.sleep(for: .milliseconds(1))
                }
                log.append(Task.isCancelled ? "handler cancelled and returned" : "handler ran to its deadline")
                return false
            },
            shouldDefer: {
                asks.increment()
                return asks.value >= 2
            }
        )
        log.append("run answered")

        XCTAssertEqual(outcome, .deferred)
        XCTAssertEqual(log.events, ["handler cancelled and returned", "run answered"])
    }

    // Revert-check: `state.wasDeferralRequested ? .deferred : ...` without `&& !success` in
    // `DeferrableActivityRunner.run` reports a handler that finished its work as deferred,
    // which would run it again.
    func testRun_deferralAskedButTheHandlerFinishedItsWork_isFinished() async {
        let outcome = await runner.run(
            handler: {
                // Long enough for the watcher to ask; ignores the cancellation.
                let deadline = Date().addingTimeInterval(0.2)
                while Date() < deadline {
                    try? await Task.sleep(for: .milliseconds(1))
                }
                return true
            },
            shouldDefer: { true }
        )

        XCTAssertEqual(outcome, .finished(success: true))
    }

    // Revert-check: `_ = watcher` in place of `watcher.cancel()` and its await in
    // `DeferrableActivityRunner.run` leaves the watcher asking after the handler has returned.
    func testRun_asksNothingOnceTheHandlerHasReturned() async throws {
        let asks = Counter()

        _ = await runner.run(
            handler: {
                try? await Task.sleep(for: .milliseconds(20))
                return true
            },
            shouldDefer: { asks.increment(); return false }
        )
        let asksAtReturn = asks.value
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(asks.value, asksAtReturn)
    }
}

@MainActor
private final class Counter {
    private(set) var value = 0

    func increment() {
        value += 1
    }
}

@MainActor
private final class EventLog {
    private(set) var events: [String] = []

    func append(_ event: String) {
        events.append(event)
    }
}
