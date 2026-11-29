import Foundation

/// Counts the changes to what the resolver may have read from Contacts, so that an
/// answer read before a change is never taken for one read after it. Read and bumped
/// from any thread: the resolver's own `CNContactStoreDidChange` observer bumps it on the
/// posting thread, at once, without waiting for the actor, so a search already running
/// when Contacts change cannot stamp its answer as current.
///
/// `@unchecked Sendable`: `lock` guards `value`.
final class ContactsReadGeneration: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0

    var current: UInt64 {
        lock.withLock { value }
    }

    func bump() {
        lock.withLock { value &+= 1 }
    }
}
