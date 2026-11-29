import Foundation

/// The received messages the damage scan found (`BodyDamageScan`), waiting to be fetched again
/// by an incremental sync (architecture review 2026-11, gap-mime-decoding-i18n#5). Account data,
/// in the defaults the orchestrator is given: `AuthSession.clearAccountScopedSyncDefaults`
/// removes it (`forget(in:)`).
///
/// Shaped as the deferred missed-message fetches are (`SyncReconciliation`): JSON entries in
/// defaults, each with its failed attempts, settled once the run that fetched them has saved.
/// An entry is dropped after `maximumAttempts` failures, so a row that can never be fetched is
/// not fetched by every sync without end; nothing here is a cursor or a ledger row, and nothing
/// here holds a sync back.
struct BodyDamageRepairQueue {
    struct Entry: Codable, Equatable, Sendable {
        let id: String
        var failedAttempts: Int
    }

    /// The most IDs kept. The scan walks newest first, so the newest damaged mail is kept.
    static let capacity = 1_000
    /// Failed refetches before an entry is dropped.
    static let maximumAttempts = 3
    /// The defaults key (`SyncConfig.bodyDamageRepairQueueKey`).
    static let key = SyncConfig.bodyDamageRepairQueueKey

    /// One process-wide lock, so a launch scan's enqueue and a sync's settle, which can run at
    /// once, never lose each other's write. A second process (a widget, an extension) is not
    /// covered: the app has none that syncs.
    private static let lock = NSLock()

    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Adds `ids` after those already queued, each once, up to `capacity`.
    func enqueue(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        Self.lock.withLock {
            var entries = load()
            var known = Set(entries.map(\.id))
            for id in ids where entries.count < Self.capacity && known.insert(id).inserted {
                entries.append(Entry(id: id, failedAttempts: 0))
            }
            store(entries)
        }
    }

    /// The first `limit` queued IDs that are not in `excluding`.
    func next(limit: Int, excluding: Set<String> = []) -> [String] {
        Self.lock.withLock {
            Array(load().lazy.map(\.id).filter { !excluding.contains($0) }.prefix(max(0, limit)))
        }
    }

    var count: Int {
        Self.lock.withLock { load().count }
    }

    /// Settles a run's refetches once it has saved: an ID in `resolved` leaves the queue, an ID
    /// in `failed` spends an attempt and leaves at `maximumAttempts`, and every other ID stays.
    func settle(resolved: [String], failed: [String]) {
        guard !resolved.isEmpty || !failed.isEmpty else { return }
        let resolved = Set(resolved)
        let failed = Set(failed)
        Self.lock.withLock {
            var kept: [Entry] = []
            var dropped = 0
            for var entry in load() where !resolved.contains(entry.id) {
                if failed.contains(entry.id) {
                    entry.failedAttempts += 1
                    if entry.failedAttempts >= Self.maximumAttempts {
                        dropped += 1
                        continue
                    }
                }
                kept.append(entry)
            }
            if dropped > 0 {
                Log.warning("Dropped \(dropped) damaged bodies that failed \(Self.maximumAttempts) refetches", category: .sync)
            }
            store(kept)
        }
    }

    /// Removes the queue from `defaults`: at an account transition.
    static func forget(in defaults: UserDefaults) {
        lock.withLock { defaults.removeObject(forKey: key) }
    }

    func storedEntries() -> [Entry] {
        Self.lock.withLock { load() }
    }

    private func load() -> [Entry] {
        guard let data = defaults.data(forKey: Self.key),
              let entries = try? JSONDecoder().decode([Entry].self, from: data) else {
            return []
        }
        return entries
    }

    private func store(_ entries: [Entry]) {
        guard !entries.isEmpty, let data = try? JSONEncoder().encode(entries) else {
            defaults.removeObject(forKey: Self.key)
            return
        }
        defaults.set(data, forKey: Self.key)
    }
}
