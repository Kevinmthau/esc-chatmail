#if os(macOS)
import Foundation

/// The Mac store-update grant. iOS uses `UIKitStoreUpdateBackgroundTimeProvider`.
typealias PlatformStoreUpdateBackgroundTimeProvider = MacStoreUpdateBackgroundTimeProvider

/// Turns sudden and automatic termination off while the foreground migrates the store
/// (`StoreUpdateBackgroundTime`), so the system does not end the app part-way to reclaim
/// memory or at logout without asking; a Cmd-Q goes through the quit hold instead
/// (`MacAppDelegate`). The activity never expires.
@MainActor
struct MacStoreUpdateBackgroundTimeProvider: StoreUpdateBackgroundTimeProviding {
    func begin(onExpiration: @escaping @MainActor @Sendable () -> Void) -> @MainActor () -> Void {
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.suddenTerminationDisabled, .automaticTerminationDisabled],
            reason: "Updating the mailbox"
        )
        return {
            ProcessInfo.processInfo.endActivity(activity)
        }
    }
}
#endif
