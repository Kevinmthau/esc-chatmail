import XCTest
@testable import esc_chatmail

/// The queue of stored messages whose bodies show a wrong charset decode
/// (architecture review 2026-11, gap-mime-decoding-i18n#5), in a defaults suite of each
/// test's own.
final class BodyDamageRepairQueueTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "BodyDamageRepairQueueTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testEnqueue_keepsEachIDOnceInOrder_upToTheCapacity() {
        let queue = BodyDamageRepairQueue(defaults: defaults)
        queue.enqueue(["a", "b", "a"])
        queue.enqueue(["b", "c"])
        XCTAssertEqual(queue.next(limit: 10), ["a", "b", "c"])

        queue.enqueue((0..<(BodyDamageRepairQueue.capacity + 5)).map { "m\($0)" })
        XCTAssertEqual(queue.count, BodyDamageRepairQueue.capacity)
        XCTAssertEqual(queue.next(limit: 4), ["a", "b", "c", "m0"], "The oldest finds stay at the front")
    }

    func testNext_leavesOutTheExcludedIDs() {
        let queue = BodyDamageRepairQueue(defaults: defaults)
        queue.enqueue(["a", "b", "c", "d"])
        XCTAssertEqual(queue.next(limit: 2, excluding: ["a", "c"]), ["b", "d"])
    }

    /// A resolved ID leaves; a failed one spends an attempt and leaves at the cap; the rest
    /// stay as they were.
    ///
    /// Revert-check: the `maximumAttempts` drop in `BodyDamageRepairQueue.settle` (dropped, a
    /// message that can never be fetched stays queued for good).
    func testSettle_resolvedLeave_failuresLeaveAtTheCap() {
        let queue = BodyDamageRepairQueue(defaults: defaults)
        queue.enqueue(["resolved", "failing", "untouched"])

        queue.settle(resolved: ["resolved"], failed: ["failing"])
        XCTAssertEqual(queue.storedEntries(), [
            .init(id: "failing", failedAttempts: 1),
            .init(id: "untouched", failedAttempts: 0)
        ])

        for _ in 1..<BodyDamageRepairQueue.maximumAttempts {
            queue.settle(resolved: [], failed: ["failing"])
        }
        XCTAssertEqual(queue.next(limit: 10), ["untouched"])
    }

    func testForget_removesTheQueue() {
        let queue = BodyDamageRepairQueue(defaults: defaults)
        queue.enqueue(["a"])
        XCTAssertNotNil(defaults.object(forKey: BodyDamageRepairQueue.key))
        BodyDamageRepairQueue.forget(in: defaults)
        XCTAssertNil(defaults.object(forKey: BodyDamageRepairQueue.key))
        XCTAssertEqual(queue.count, 0)
    }
}
