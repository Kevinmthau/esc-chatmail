import XCTest
@testable import esc_chatmail

/// `LaunchPassPowerPolicy`: when the launch repair's passes stop for now, by what a pass costs.
final class LaunchPassPowerPolicyTests: XCTestCase {
    // Revert-check: dropping `isLowPowerModeEnabled ||` from the `.mailboxWalk` case of
    // `LaunchPassPowerPolicy.shouldStop` fails its Low Power Mode rows; `thermalState ==
    // .critical` alone as `isHot` fails the serious rows; `isLowPowerModeEnabled || isHot` for
    // `.perLaunchRepair` fails its Low Power Mode rows.
    func testShouldStop_mailboxWalksUnderLowPowerModeOrHeat_perLaunchRepairsUnderHeatAlone() {
        typealias Row = (kind: LaunchPassPowerPolicy.PassKind, lowPower: Bool, thermal: ProcessInfo.ThermalState, stops: Bool)
        let rows: [Row] = [
            (.mailboxWalk, false, .nominal, false),
            (.mailboxWalk, false, .fair, false),
            (.mailboxWalk, false, .serious, true),
            (.mailboxWalk, false, .critical, true),
            (.mailboxWalk, true, .nominal, true),
            (.mailboxWalk, true, .fair, true),
            (.perLaunchRepair, false, .nominal, false),
            (.perLaunchRepair, false, .fair, false),
            (.perLaunchRepair, false, .serious, true),
            (.perLaunchRepair, false, .critical, true),
            (.perLaunchRepair, true, .nominal, false),
            (.perLaunchRepair, true, .fair, false),
            (.perLaunchRepair, true, .serious, true)
        ]
        for row in rows {
            XCTAssertEqual(
                LaunchPassPowerPolicy.shouldStop(row.kind, isLowPowerModeEnabled: row.lowPower, thermalState: row.thermal),
                row.stops,
                "\(row.kind), Low Power Mode \(row.lowPower), thermal state \(row.thermal.rawValue)"
            )
        }
    }
}
