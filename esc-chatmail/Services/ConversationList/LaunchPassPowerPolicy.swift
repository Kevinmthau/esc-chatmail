import Foundation

/// When the launch repair's leased passes stop for now (architecture review 2026-11,
/// startup-lifecycle#5 step 2, content-pipeline-cpu#3 step 4), by what a pass costs.
///
/// The mailbox walks stop under Low Power Mode, or once the device is hot (a thermal state of
/// serious or critical): after a version or epoch bump they read and derive every received
/// body in the mailbox, which on a large one is minutes of CPU, so they wait for the device to
/// have power to spare. The per-launch repairs stop only when it is hot: they are bounded by
/// conversation and candidate counts, and each mends something the list shows, which a stop
/// for Low Power Mode, on for days at a time, would leave on screen as long.
///
/// It is asked before each lease, never while one is held. A stopped pass latches nothing and
/// resumes at its checkpoint or cursor, or from its start: at the next `.syncCompleted` re-arm
/// for the chat previews, the verdict backfill and the missing previews, and the next time the
/// list appears for the list titles and the name refresh.
enum LaunchPassPowerPolicy {
    enum PassKind: Sendable {
        /// The two persisted chat-preview passes, the verdict backfill and the V6 name
        /// refresh.
        case mailboxWalk
        /// The list titles, and the missing previews with their stranded-shell sweep.
        case perLaunchRepair
    }

    static func shouldStop(
        _ kind: PassKind,
        isLowPowerModeEnabled: Bool,
        thermalState: ProcessInfo.ThermalState
    ) -> Bool {
        let isHot = thermalState == .serious || thermalState == .critical
        switch kind {
        case .mailboxWalk:
            return isLowPowerModeEnabled || isHot
        case .perLaunchRepair:
            return isHot
        }
    }

    /// The device's state now, from `ProcessInfo`.
    static func currentDeviceShouldStop(_ kind: PassKind) -> Bool {
        let processInfo = ProcessInfo.processInfo
        return shouldStop(
            kind,
            isLowPowerModeEnabled: processInfo.isLowPowerModeEnabled,
            thermalState: processInfo.thermalState
        )
    }
}
