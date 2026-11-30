import Foundation
@testable import esc_chatmail

/// A `BodyDamageRepairQueueStorage` in memory, so a test bundle's launch repair queues what its
/// damage scan finds without leaving a preferences file behind: in a Mac test host a defaults
/// suite is a plist in the installed app's real container.
final class InMemoryBodyDamageRepairQueueStorage: BodyDamageRepairQueueStorage {
    private let lock = NSLock()
    private var values: [String: Data] = [:]

    func data(forKey key: String) -> Data? {
        lock.withLock { values[key] }
    }

    func setQueueData(_ data: Data?, forKey key: String) {
        lock.withLock { values[key] = data }
    }
}
