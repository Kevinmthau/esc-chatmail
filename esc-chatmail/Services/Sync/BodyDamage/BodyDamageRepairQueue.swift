import Foundation

/// The received messages the damage scan found (`BodyDamageScan`), waiting to be fetched again
/// by an incremental sync (architecture review 2026-11, gap-mime-decoding-i18n#5). Account data,
/// in the defaults the orchestrator is given: `AuthSession.clearAccountScopedSyncDefaults`
/// removes it (`forget(in:)`), and the scan's latch with it, so the next launch scans again.
///
/// Shaped as the deferred missed-message fetches are (`SyncReconciliation`): JSON entries in
/// defaults, each with its failed attempts, settled once the run that fetched them has saved.
/// An entry is dropped after `maximumAttempts` failures that say something about the message, so
/// a row that can never be fetched is not fetched by every sync without end. A transient failure
/// (a timeout, a 5xx, a 429) says nothing about it: it spends no attempt, as the abandoned drain
/// spends no retry on one, or three minutes of 5xx would drop the queue's first entries for good,
/// the scan having latched. It waits instead, as long as the entry has been failing, from 15
/// minutes to 12 hours (`SyncFailureTracker.transientRetryBackoffInterval`, the drain's own
/// rule), and moves behind the others: with no wait, an entry that always timed out was fetched
/// by every run, about once a minute in the foreground, for good. Nothing here is a cursor or a
/// ledger row, and nothing here holds a sync back.
struct BodyDamageRepairQueue {
    struct Entry: Codable, Equatable, Sendable {
        let id: String
        var failedAttempts: Int
        /// When this entry's refetches began to fail transiently; nil while none has. Cleared by
        /// a failure that spends an attempt, which says the message was answered.
        var transientlyFailingSince: Date? = nil
        /// Not handed out before this: a transient failure's wait. Nil for none.
        var notBefore: Date? = nil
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

    let storage: any BodyDamageRepairQueueStorage

    init(defaults: UserDefaults = .standard) {
        self.storage = defaults
    }

    init(storage: any BodyDamageRepairQueueStorage) {
        self.storage = storage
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

    /// The first `limit` queued IDs that are not in `excluding` and whose wait has passed.
    func next(limit: Int, excluding: Set<String> = [], now: Date = Date()) -> [String] {
        Self.lock.withLock {
            Array(
                load().lazy
                    .filter { !excluding.contains($0.id) && Self.waitHasPassed($0, now: now) }
                    .map(\.id)
                    .prefix(max(0, limit))
            )
        }
    }

    var count: Int {
        Self.lock.withLock { load().count }
    }

    /// Settles a run's refetches once it has saved: an ID in `resolved` leaves the queue, an ID
    /// in `failed` spends an attempt and leaves at `maximumAttempts`, an ID in `deferred` (a
    /// transient failure) keeps its attempts, waits (`notBefore`) and moves behind every other
    /// entry, and every other ID stays where it is.
    func settle(resolved: [String], failed: [String], deferred: [String] = [], now: Date = Date()) {
        guard !resolved.isEmpty || !failed.isEmpty || !deferred.isEmpty else { return }
        let resolved = Set(resolved)
        let failed = Set(failed)
        let deferred = Set(deferred).subtracting(resolved).subtracting(failed)
        Self.lock.withLock {
            var kept: [Entry] = []
            var movedBack: [Entry] = []
            var dropped = 0
            for var entry in load() where !resolved.contains(entry.id) {
                if failed.contains(entry.id) {
                    entry.failedAttempts += 1
                    entry.transientlyFailingSince = nil
                    entry.notBefore = nil
                    if entry.failedAttempts >= Self.maximumAttempts {
                        dropped += 1
                        continue
                    }
                }
                if deferred.contains(entry.id) {
                    let since = entry.transientlyFailingSince ?? now
                    entry.transientlyFailingSince = since
                    entry.notBefore = now.addingTimeInterval(
                        SyncFailureTracker.transientRetryBackoffInterval(
                            abandonedAt: since,
                            retryCount: entry.failedAttempts,
                            now: now
                        )
                    )
                    movedBack.append(entry)
                } else {
                    kept.append(entry)
                }
            }
            kept.append(contentsOf: movedBack)
            if dropped > 0 {
                Log.warning("Dropped \(dropped) damaged bodies that failed \(Self.maximumAttempts) refetches", category: .sync)
            }
            store(kept)
        }
    }

    /// Removes the queue from `defaults` at an account transition, and the scan's latch and
    /// cursor with it (`BodyDamageScan.migrationKey`, `cursorKey`; in the app both are
    /// `UserDefaults.standard`), so the next launch scans the store again. A transition that
    /// keeps the store (`AuthSession.clearFailedGoogleSession`, a revoked credential) would
    /// otherwise leave its damaged rows unqueued for good behind a latched scan; one that
    /// empties it makes that scan a walk of mail this build's decoders wrote.
    static func forget(in defaults: UserDefaults) {
        lock.withLock {
            defaults.removeObject(forKey: key)
            defaults.removeObject(forKey: BodyDamageScan.migrationKey)
            defaults.removeObject(forKey: BodyDamageScan.cursorKey)
        }
    }

    func storedEntries() -> [Entry] {
        Self.lock.withLock { load() }
    }

    /// Whether `entry` may be handed out at `now`: no wait, a wait that has passed, or one further
    /// off than the longest wait the rule gives, which only a clock set back makes (then the
    /// entry would wait the clock's error on top of its wait).
    private static func waitHasPassed(_ entry: Entry, now: Date) -> Bool {
        guard let notBefore = entry.notBefore else { return true }
        let remaining = notBefore.timeIntervalSince(now)
        return remaining <= 0 || remaining > SyncConfig.abandonedRetryBackoffCap
    }

    private func load() -> [Entry] {
        guard let data = storage.data(forKey: Self.key),
              let entries = try? JSONDecoder().decode([Entry].self, from: data) else {
            return []
        }
        return entries
    }

    private func store(_ entries: [Entry]) {
        guard !entries.isEmpty, let data = try? JSONEncoder().encode(entries) else {
            storage.setQueueData(nil, forKey: Self.key)
            return
        }
        storage.setQueueData(data, forKey: Self.key)
    }
}
