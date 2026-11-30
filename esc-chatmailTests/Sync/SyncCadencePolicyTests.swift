import XCTest
@testable import esc_chatmail

/// The foreground loop's interval (`SyncCadencePolicy`; architecture review 2026-11,
/// background-energy#4 step 2; Kevin, 2026-11-30), in base intervals of 60 s in the app.
final class SyncCadencePolicyTests: XCTestCase {
    private let inFront = SyncCadencePolicy.Conditions.unconstrainedInFront
    private var notInFront: SyncCadencePolicy.Conditions {
        var conditions = inFront
        conditions.isInFront = false
        return conditions
    }

    /// In front the interval is the base one whatever the streak: the cadence the app had.
    ///
    /// Revert-check: dropping `guard !conditions.isInFront else { return floor }` in
    /// `SyncCadencePolicy.intervalMultiple` fails this.
    func testIntervalMultiple_inFront_isTheBaseInterval_whateverTheStreak() {
        for quietRuns in 0...10 {
            XCTAssertEqual(SyncCadencePolicy.intervalMultiple(quietRuns: quietRuns, conditions: inFront), 1)
        }
    }

    /// Not in front it doubles after each quiet run: 1, 2, 4, then 5 minutes at most.
    func testIntervalMultiple_notInFront_doublesUpToFive() {
        let multiples = (0...8).map { SyncCadencePolicy.intervalMultiple(quietRuns: $0, conditions: notInFront) }

        XCTAssertEqual(multiples, [1, 2, 4, 5, 5, 5, 5, 5, 5])
    }

    /// Low Power Mode, heat or Low Data Mode: every other tick in front, and from 2 up to 15
    /// minutes not in front.
    ///
    /// Revert-check: `constrainedFloorMultiple` as 1 fails this.
    func testIntervalMultiple_constrained_atLeastTwo_andUpToFifteenNotInFront() {
        let constraints: [(String, (inout SyncCadencePolicy.Conditions) -> Void)] = [
            ("Low Power Mode", { $0.isLowPowerModeEnabled = true }),
            ("serious heat", { $0.thermalState = .serious }),
            ("critical heat", { $0.thermalState = .critical }),
            ("Low Data Mode", { $0.isLowDataMode = true })
        ]
        for (name, constrain) in constraints {
            var front = inFront
            constrain(&front)
            var back = notInFront
            constrain(&back)

            XCTAssertTrue(front.isConstrained, name)
            XCTAssertEqual(
                (0...8).map { SyncCadencePolicy.intervalMultiple(quietRuns: $0, conditions: front) },
                Array(repeating: 2, count: 9),
                name
            )
            XCTAssertEqual(
                (0...8).map { SyncCadencePolicy.intervalMultiple(quietRuns: $0, conditions: back) },
                [2, 2, 4, 8, 15, 15, 15, 15, 15],
                name
            )
        }
    }

    /// A fair thermal state is not heat, as for the launch passes (`LaunchPassPowerPolicy`).
    func testConditions_fairHeat_isNotConstrained() {
        var conditions = inFront
        conditions.thermalState = .fair

        XCTAssertFalse(conditions.isConstrained)
    }

    /// A streak past what is counted, or below zero, never overflows the shift.
    func testIntervalMultiple_extremeStreaks_stayWithinTheCaps() {
        XCTAssertEqual(SyncCadencePolicy.intervalMultiple(quietRuns: .max, conditions: notInFront), 5)
        XCTAssertEqual(SyncCadencePolicy.intervalMultiple(quietRuns: -3, conditions: notInFront), 1)
    }

    /// A tick is due within half a base interval of the interval, so the tick that comes one
    /// interval after a run, which was stamped a little after its own tick, still asks.
    ///
    /// Revert-check: dropping `+ baseInterval / 2` in `SyncCadencePolicy.isDue` fails this.
    func testIsDue_measuresFromTheLastStart_withHalfABaseIntervalOfTolerance() {
        let base = Duration.seconds(60)

        XCTAssertFalse(SyncCadencePolicy.isDue(sinceLastStart: .seconds(60), intervalMultiple: 2, baseInterval: base))
        XCTAssertFalse(SyncCadencePolicy.isDue(sinceLastStart: .seconds(89), intervalMultiple: 2, baseInterval: base))
        XCTAssertTrue(SyncCadencePolicy.isDue(sinceLastStart: .seconds(90), intervalMultiple: 2, baseInterval: base))
        XCTAssertTrue(SyncCadencePolicy.isDue(sinceLastStart: .milliseconds(119_800), intervalMultiple: 2, baseInterval: base))
        XCTAssertFalse(SyncCadencePolicy.isDue(sinceLastStart: .seconds(240), intervalMultiple: 5, baseInterval: base))
        XCTAssertTrue(SyncCadencePolicy.isDue(sinceLastStart: .seconds(270), intervalMultiple: 5, baseInterval: base))
    }

    /// At the base interval every tick is due, however recent the last start: the session's
    /// minimum gap decides there, as it did before the policy. And with no start yet in this
    /// process, every tick is due.
    ///
    /// Revert-check: dropping `intervalMultiple > 1` from `SyncCadencePolicy.isDue`'s guard
    /// fails this.
    func testIsDue_atTheBaseInterval_orWithNoStartYet_isAlwaysDue() {
        let base = Duration.seconds(60)

        XCTAssertTrue(SyncCadencePolicy.isDue(sinceLastStart: .seconds(1), intervalMultiple: 1, baseInterval: base))
        XCTAssertTrue(SyncCadencePolicy.isDue(sinceLastStart: nil, intervalMultiple: 15, baseInterval: base))
    }
}
