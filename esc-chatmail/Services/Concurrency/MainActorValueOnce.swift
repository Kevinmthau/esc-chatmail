import Foundation

/// A value read on the main actor the first time it is asked for, and kept, for code off the main
/// actor that needs a process-wide main-actor singleton (architecture review 2026-11,
/// di-modularity#6). Each request used to hop to the main actor to read `GmailAPIClient.shared`,
/// and so waited for whatever the main thread was doing before its request could start; the
/// client never changes, so the hop bought nothing after the first.
///
/// Two callers racing the first read may both hop, and both get the same singleton. Never use it
/// for account-scoped state: what it keeps outlives a sign-out by design.
///
/// `@unchecked Sendable`: `cached` is read and written only under `lock`, and `read` is
/// `@Sendable`.
final class MainActorValueOnce<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var cached: Value?
    private let read: @MainActor @Sendable () -> Value

    init(read: @escaping @MainActor @Sendable () -> Value) {
        self.read = read
    }

    func value() async -> Value {
        if let cached = lock.withLock({ cached }) {
            return cached
        }
        let read = self.read
        let value = await MainActor.run { read() }
        lock.withLock { cached = value }
        return value
    }
}
