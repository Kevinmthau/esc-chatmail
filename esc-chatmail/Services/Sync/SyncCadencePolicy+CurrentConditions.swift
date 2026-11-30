import Foundation
#if os(macOS)
import AppKit
#endif

extension SyncCadencePolicy.Conditions {
    /// The device's state now: `ProcessInfo`'s Low Power Mode and thermal state, the sync path's
    /// Low Data Mode, and on the Mac whether MushMail is the active app. On iOS the session runs
    /// only while the scene is active, so it is always in front.
    @MainActor
    static func current(isLowDataMode: Bool) -> Self {
        let processInfo = ProcessInfo.processInfo
        #if os(macOS)
        let isInFront = NSApplication.shared.isActive
        #else
        let isInFront = true
        #endif
        return Self(
            isInFront: isInFront,
            isLowPowerModeEnabled: processInfo.isLowPowerModeEnabled,
            thermalState: processInfo.thermalState,
            isLowDataMode: isLowDataMode
        )
    }
}
