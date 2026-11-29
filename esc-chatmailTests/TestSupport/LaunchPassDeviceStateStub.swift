import Foundation
@testable import esc_chatmail

/// The device a test hands `ConversationLaunchRepairCoordinator` (`deviceIsConstrained`) in
/// place of `ProcessInfo`'s, so a test machine in Low Power Mode or running hot changes no
/// result. It answers through the real `LaunchPassPowerPolicy`, so a test sets the device's
/// state and the policy decides which passes stop. Not in Low Power Mode and at a nominal
/// thermal state until a test says otherwise.
///
/// `@unchecked Sendable`: every access to the mutable state takes `lock`.
final class LaunchPassDeviceStateStub: @unchecked Sendable {
    private struct PendingChange {
        var answersLeft: Int
        var isLowPowerModeEnabled: Bool?
        var thermalState: ProcessInfo.ThermalState?
    }

    private let lock = NSLock()
    private var isLowPowerModeEnabled = false
    private var thermalState: ProcessInfo.ThermalState = .nominal
    private var pendingChange: PendingChange?
    private var asks = 0

    /// How many times a pass has asked.
    var askCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return asks
    }

    func setLowPowerMode(_ enabled: Bool) {
        lock.lock()
        isLowPowerModeEnabled = enabled
        pendingChange = nil
        lock.unlock()
    }

    func setThermalState(_ state: ProcessInfo.ThermalState) {
        lock.lock()
        thermalState = state
        pendingChange = nil
        lock.unlock()
    }

    /// Answers `count` more times as the device is now, then as changed.
    func change(
        afterAnswers count: Int,
        lowPowerMode: Bool? = nil,
        thermalState: ProcessInfo.ThermalState? = nil
    ) {
        lock.lock()
        pendingChange = PendingChange(answersLeft: count, isLowPowerModeEnabled: lowPowerMode, thermalState: thermalState)
        lock.unlock()
    }

    func isConstrained(_ kind: LaunchPassPowerPolicy.PassKind) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        asks += 1
        if var change = pendingChange {
            if change.answersLeft > 0 {
                change.answersLeft -= 1
                pendingChange = change
            } else {
                isLowPowerModeEnabled = change.isLowPowerModeEnabled ?? isLowPowerModeEnabled
                thermalState = change.thermalState ?? thermalState
                pendingChange = nil
            }
        }
        return LaunchPassPowerPolicy.shouldStop(
            kind,
            isLowPowerModeEnabled: isLowPowerModeEnabled,
            thermalState: thermalState
        )
    }
}
