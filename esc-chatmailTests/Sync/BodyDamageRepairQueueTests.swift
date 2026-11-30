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

    /// A deferred ID (a transient failure) keeps its attempts and moves behind every other
    /// entry, so the next runs fetch the others first; a failed one still spends one.
    ///
    /// Revert-check: in `BodyDamageRepairQueue.settle`, keep a deferred entry in `kept`
    /// where it was instead of `movedBack` (the order stays a, b, c).
    func testSettle_deferredKeepsItsAttempts_andMovesBehindTheOthers() {
        let queue = BodyDamageRepairQueue(defaults: defaults)
        queue.enqueue(["a", "b", "c"])

        queue.settle(resolved: [], failed: ["c"], deferred: ["a"])

        XCTAssertEqual(queue.storedEntries(), [
            .init(id: "b", failedAttempts: 0),
            .init(id: "c", failedAttempts: 1),
            .init(id: "a", failedAttempts: 0)
        ])
    }

    /// The queue goes at an account transition, and the scan's latch and cursor with it, so
    /// a store kept across one (a rejected restore) is scanned again at the next launch.
    ///
    /// Revert-check: drop the two `BodyDamageScan` key removals from
    /// `BodyDamageRepairQueue.forget(in:)`.
    func testForget_removesTheQueue_andTheScansLatchAndCursor() {
        let queue = BodyDamageRepairQueue(defaults: defaults)
        queue.enqueue(["a"])
        defaults.set(true, forKey: BodyDamageScan.migrationKey)
        defaults.set("cursor", forKey: BodyDamageScan.cursorKey)
        XCTAssertNotNil(defaults.object(forKey: BodyDamageRepairQueue.key))

        BodyDamageRepairQueue.forget(in: defaults)

        XCTAssertNil(defaults.object(forKey: BodyDamageRepairQueue.key))
        XCTAssertEqual(queue.count, 0)
        XCTAssertNil(defaults.object(forKey: BodyDamageScan.migrationKey))
        XCTAssertNil(defaults.object(forKey: BodyDamageScan.cursorKey))
    }
}
