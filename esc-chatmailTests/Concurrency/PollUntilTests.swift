import XCTest
@testable import esc_chatmail

/// `pollUntil` (`TestSupport/XCTestCase+Async.swift`), the shared wait of the suites that
/// cannot await the task of the work they wait for.
final class PollUntilTests: XCTestCase {

    /// A runner that stalls can wake a test after its deadline, with the condition already
    /// holding. The wait must answer true there.
    ///
    /// Revert-check: `return false` after `pollUntil`'s loop, in place of asking the
    /// condition once more, fails this (a zero timeout never enters the loop).
    func testPollUntil_conditionHoldingAtAnExpiredDeadline_answersTrue() async {
        let held = await pollUntil(timeout: 0) { true }

        XCTAssertTrue(held)
    }

    func testPollUntil_conditionNeverHolding_answersFalseOnlyAfterTheTimeout() async {
        let start = Date()

        let held = await pollUntil(timeout: 0.05) { false }

        XCTAssertFalse(held)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.05)
    }

    func testPollUntil_conditionHoldingLater_answersTrueWithoutWaitingOutTheTimeout() async {
        let start = Date()
        let counter = PollCounter()

        let held = await pollUntil(timeout: 30) { counter.next() >= 3 }

        XCTAssertTrue(held)
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
    }

    /// A `@MainActor` test reads main-actor state in its condition, as it did through its
    /// suite's private copy.
    ///
    /// HONEST SCOPE: this passes without `pollUntil`'s `isolation` parameter too (measured):
    /// a closure written in a `@MainActor` test is main-actor isolated whoever calls it. What
    /// the parameter adds is that the loop itself runs on the caller's actor, so the closure
    /// is never handed across an isolation boundary; no test can observe that.
    @MainActor
    func testPollUntil_calledFromAMainActorTest_runsItsConditionOnTheMainThread() async {
        var ranOffMain = false

        let held = await pollUntil(timeout: 1) {
            if !Self.isOnMainThread() { ranOffMain = true }
            return true
        }

        XCTAssertTrue(held)
        XCTAssertFalse(ranOffMain)
    }

    private nonisolated static func isOnMainThread() -> Bool {
        Thread.isMainThread
    }
}

private final class PollCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }
}
