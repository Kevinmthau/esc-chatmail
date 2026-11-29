import Foundation

/// When the launch repair's leased passes stop for now (architecture review 2026-11,
/// startup-lifecycle#5 step 2, content-pipeline-cpu#3 step 4): under Low Power Mode, or once
/// the device is hot (a thermal state of serious or critical). After a version or epoch bump
/// the flag-keyed ones read and derive every received body in the mailbox, which on a large
/// one is minutes of CPU, so they wait for the device to have power to spare.
///
/// It stops every pass that takes an account-work lease: the two persisted chat-preview
/// passes, the rich-content verdict backfill, the one-shot name refresh, the list-title repair
/// and the missing-preview repair with its stranded-shell sweep. It is asked before each lease,
/// never while one is held.
///
/// A stopped pass latches nothing and resumes at its checkpoint or cursor, or from its start:
/// at the next `.syncCompleted` re-arm for the chat previews, the verdict backfill and the
/// missing previews, and the next time the list appears for the list titles and the name
/// refresh. So under Low Power Mode a stale list title or a missing row preview waits too.
enum LaunchPassPowerPolicy {
    static func shouldStop(isLowPowerModeEnabled: Bool, thermalState: ProcessInfo.ThermalState) -> Bool {
        isLowPowerModeEnabled || thermalState == .serious || thermalState == .critical
    }

    /// The device's state now, from `ProcessInfo`.
    static func currentDeviceShouldStop() -> Bool {
        let processInfo = ProcessInfo.processInfo
        return shouldStop(
            isLowPowerModeEnabled: processInfo.isLowPowerModeEnabled,
            thermalState: processInfo.thermalState
        )
    }
}
