import Foundation

/// The one way the app reads and writes a one-shot pass's latch and progress: by the pass's
/// declaration in the table (`OneShotMigration`), never by a key of its own. A source pin
/// (`OneShotMigrationTests`) keeps every other read and write of the migration flag store
/// out of the app, the missing-preview repair's per-launch marker aside.
extension MigrationFlagStore {
    /// Whether `migration` has latched under its current key.
    func isComplete(_ migration: OneShotMigration) -> Bool {
        bool(forKey: migration.key)
    }

    /// The only writer of a latch. `.completed` sets it, clears the pass's progress and
    /// advances the completed epoch; `.notCompleted` writes nothing, so the pass runs again.
    ///
    /// Synchronous and taking nothing, so a launch pass records its drained batch with no
    /// suspension after the save, and a pass of the cleanup hold records inside the hold.
    func record(_ outcome: OneShotMigration.PassOutcome, for migration: OneShotMigration) {
        guard outcome == .completed else { return }
        set(true, forKey: migration.key)
        if let progressKey = migration.progressKey {
            setString(nil, forKey: progressKey)
        }
        OneShotMigration.recordCompletedEpoch(in: self)
    }

    /// Runs `pass` unless `migration` has latched, and records what it reports. For a pass
    /// that runs whole where it is called: the passes of the sync cleanup's hold, which call
    /// it in their order inside the hold. It asks for no gate, turn or lease of its own.
    func runIfNeeded(
        _ migration: OneShotMigration,
        pass: () async -> OneShotMigration.PassOutcome
    ) async {
        guard !isComplete(migration) else { return }
        record(await pass(), for: migration)
    }

    /// Where an unfinished walk of `migration` resumes, as it last stored it.
    func progress(of migration: OneShotMigration) -> String? {
        guard let progressKey = migration.progressKey else {
            assertionFailure("\(migration.key) keeps no progress")
            return nil
        }
        return string(forKey: progressKey)
    }

    /// Stores where an unfinished walk of `migration` resumes; nil removes it.
    func setProgress(_ value: String?, of migration: OneShotMigration) {
        guard let progressKey = migration.progressKey else {
            assertionFailure("\(migration.key) keeps no progress")
            return
        }
        setString(value, forKey: progressKey)
    }

    /// Clears where earlier builds kept `migration`'s progress, writing only a key that holds
    /// a value.
    func clearRetiredProgress(of migration: OneShotMigration) {
        for key in migration.retiredProgressKeys where string(forKey: key) != nil {
            setString(nil, forKey: key)
        }
    }
}
