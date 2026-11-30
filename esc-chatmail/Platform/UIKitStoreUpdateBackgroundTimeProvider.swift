#if os(iOS)
import UIKit

/// The iOS store-update grant. The Mac uses `MacStoreUpdateBackgroundTimeProvider`.
typealias PlatformStoreUpdateBackgroundTimeProvider = UIKitStoreUpdateBackgroundTimeProvider

/// Asks UIKit for background time while the foreground migrates the store
/// (`StoreUpdateBackgroundTime`). On expiration the grant is ended at once, before UIKit's
/// deadline, and nothing else happens: the migration cannot be stopped.
@MainActor
struct UIKitStoreUpdateBackgroundTimeProvider: StoreUpdateBackgroundTimeProviding {
    func begin(onExpiration: @escaping @MainActor @Sendable () -> Void) -> @MainActor () -> Void {
        let identifier = UIApplication.shared.beginBackgroundTask(
            withName: "Mailbox update",
            expirationHandler: onExpiration
        )
        return {
            guard identifier != .invalid else { return }
            UIApplication.shared.endBackgroundTask(identifier)
        }
    }
}
#endif
