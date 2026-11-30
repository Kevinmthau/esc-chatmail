import Foundation

/// Where the queue keeps its JSON: the orchestrator's defaults in the app, and an in-memory store
/// for a test bundle (`InMemoryBodyDamageRepairQueueStorage`), which leaves no preferences file
/// behind, in a Mac test host the installed app's container.
protocol BodyDamageRepairQueueStorage: AnyObject {
    func data(forKey key: String) -> Data?
    func setQueueData(_ data: Data?, forKey key: String)
}

extension UserDefaults: BodyDamageRepairQueueStorage {
    func setQueueData(_ data: Data?, forKey key: String) {
        if let data {
            set(data, forKey: key)
        } else {
            removeObject(forKey: key)
        }
    }
}
