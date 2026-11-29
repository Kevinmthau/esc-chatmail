import XCTest
@testable import esc_chatmail

/// `LaunchPassPowerPolicy`: when the launch repair's mailbox-wide passes stop for now.
final class LaunchPassPowerPolicyTests: XCTestCase {
    // Revert-check: dropping `isLowPowerModeEnabled ||` from `LaunchPassPowerPolicy.shouldStop`
    // fails the Low Power Mode rows; `thermalState == .critical` alone fails the serious one.
    func testShouldStop_underLowPowerModeOrASeriousOrCriticalThermalState_only() {
        let cases: [(lowPower: Bool, thermal: ProcessInfo.ThermalState, stops: Bool)] = [
            (false, .nominal, false),
            (false, .fair, false),
            (false, .serious, true),
            (false, .critical, true),
            (true, .nominal, true),
            (true, .fair, true)
        ]
        for (lowPower, thermal, stops) in cases {
            XCTAssertEqual(
                LaunchPassPowerPolicy.shouldStop(isLowPowerModeEnabled: lowPower, thermalState: thermal),
                stops,
                "Low Power Mode \(lowPower), thermal state \(thermal.rawValue)"
            )
        }
    }
}
