import Foundation

/// The platform's grant of background time for a store update: `begin` takes it and returns
/// the closure that ends it, and calls `onExpiration` if the platform takes it back first.
@MainActor
protocol StoreUpdateBackgroundTimeProviding {
    func begin(onExpiration: @escaping @MainActor @Sendable () -> Void) -> @MainActor () -> Void
}
