import XCTest
@testable import esc_chatmail

/// Characterization tests for `InFlightRequestManager`.
///
/// This actor is the request-deduplication primitive the
/// image / attachment caches rely on, so its contract needs to be pinned before
/// the image-cache consolidation work touches those callers.
///
/// The concurrent-dedup test uses a gate so the first operation is provably
/// still in flight when the second caller arrives — deterministic, and it cannot
/// hang because `signal()` is always reached and the spin is bounded.
final class InFlightRequestManagerTests: XCTestCase {

    // MARK: - Deduplication

    func testConcurrentSameKey_dedupsToSingleOperation() async {
        let manager = InFlightRequestManager<String, Int>()
        let runCount = AsyncCounter()
        let gate = ContinuationGate()

        async let first: Int? = manager.deduplicated(key: "k") {
            await runCount.increment()
            await gate.wait()
            return 7
        }

        // Wait until the first operation has registered as in-flight. The gate
        // keeps it in flight, so this terminates. Bound by wall-clock deadline,
        // not yield count: under a loaded cooperative pool (parallel testing)
        // a fixed number of yields can elapse before `first` ever schedules.
        let registrationDeadline = Date().addingTimeInterval(10)
        while await manager.isInFlight("k") == false && Date() < registrationDeadline {
            await Task.yield()
        }
        let registered = await manager.isInFlight("k")
        XCTAssertTrue(registered, "first operation never registered as in-flight")

        async let second: Int? = manager.deduplicated(key: "k") {
            await runCount.increment() // must NOT run — should dedupe onto `first`
            return -1
        }

        // Don't release the gate until the second caller has actually joined
        // the in-flight task. `async let` only starts the child task; under a
        // loaded cooperative pool it may not reach `deduplicated` before the
        // first operation would otherwise complete and deregister.
        let joinDeadline = Date().addingTimeInterval(10)
        while await manager.joinedExistingCount == 0 && Date() < joinDeadline {
            await Task.yield()
        }
        let joined = await manager.joinedExistingCount
        XCTAssertEqual(joined, 1, "second caller never joined the in-flight operation")

        await gate.signal()

        let v1 = await first
        let v2 = await second

        XCTAssertEqual(v1, 7)
        XCTAssertEqual(v2, 7, "second caller should receive the shared in-flight result")
        let count = await runCount.value
        XCTAssertEqual(count, 1, "operation should run exactly once for concurrent same-key callers")
    }

    func testInFlightCount_isZeroAfterCompletion() async {
        let manager = InFlightRequestManager<String, Int>()

        _ = await manager.deduplicated(key: "k") { 1 }

        let inFlight = await manager.isInFlight("k")
        let count = await manager.inFlightCount()
        XCTAssertFalse(inFlight)
        XCTAssertEqual(count, 0)
    }

    func testSequentialCallsForDifferentKeys_eachRunOnce() async {
        let manager = InFlightRequestManager<String, Int>()
        let runCount = AsyncCounter()

        _ = await manager.deduplicated(key: "a") { await runCount.increment(); return 1 }
        _ = await manager.deduplicated(key: "b") { await runCount.increment(); return 2 }

        let count = await runCount.value
        XCTAssertEqual(count, 2)
    }
}

// MARK: - Test Helpers

/// Minimal async-safe counter for asserting how many times an operation ran.
private actor AsyncCounter {
    private(set) var value = 0
    func increment() { value += 1 }
}

/// One-shot async gate: `wait()` suspends until `signal()` (or returns
/// immediately if already signaled). Used to hold an operation in flight.
private actor ContinuationGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var signaled = false

    func wait() async {
        if signaled { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func signal() {
        signaled = true
        continuation?.resume()
        continuation = nil
    }
}
