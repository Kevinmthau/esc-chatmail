import Foundation

/// Whether a background launch may open the store (architecture review 2026-11,
/// coredata-stack#3 step 5, startup-lifecycle#4).
///
/// A background task that opened a store needing a migration ran the migration inside the
/// task's budget, where an expiration or a kill could stop it part-way, and a migration that
/// kept failing ran again at every wake. So a background launch opens the store only where
/// the preflight (`StoreMigrationPreflight`) says nothing would migrate and the store has no
/// recorded failure with this build (`StoreLoadFailureRecord`), and leaves everything else to
/// the next foreground launch, which migrates with the user there. Every iOS background kind
/// declines alike: app refresh, processing, a cold launch for either, and the daily
/// maintenance tasks. A processing task has the time, but a kill part-way costs the same
/// there, and the foreground launch is near (decided 2026-11-29, until a migration is measured
/// to be long). The Mac's maintenance activities ask the same entry but cannot decline:
/// `scheduleMaintenanceTasks()` starts them only after the foreground's
/// `preparePersistenceUntilReady()`, so they always find persistence ready.
///
/// Decided from the store's header and the stored record alone, before
/// `AppStartupBootstrap`'s single-flight preparation, so a decline creates no container,
/// claims no load and waits on nothing, and a foreground launch that starts meanwhile
/// prepares (and migrates) on its own.
enum BackgroundStoreAdmission: Equatable, Sendable {
    /// Journaled with the run it ended (`BackgroundRunJournal.Entry.storeDeferralReason`).
    enum DeclineReason: String, Codable, Equatable, Sendable {
        /// Opening the store would migrate it, or finish an update a kill interrupted
        /// (`StoreMigrationPreflight.Verdict.unfinishedUpdate`).
        case needsMigration
        /// The store was written by a newer model.
        case newerStore
        /// The store's header, or this build's model hashes, could not be read. A launch before
        /// the device's first unlock is very likely one of these: the store's file is protected
        /// until then (`CoreDataStack.applyFileProtection`); not measured.
        case unreadable
        /// This store already failed to load with this build.
        case earlierLoadFailure
    }

    case admitted
    case declined(DeclineReason, storeOrdinal: Int?)

    static func decide(
        verdict: StoreMigrationPreflight.Verdict,
        recordedFailure: (String?) -> StoreLoadFailureRecord.Entry?
    ) -> BackgroundStoreAdmission {
        switch verdict {
        case .noStore:
            return .admitted
        case .compatible(let storeIdentifier):
            guard let failure = recordedFailure(storeIdentifier) else { return .admitted }
            return .declined(.earlierLoadFailure, storeOrdinal: failure.storeModelOrdinal)
        case .needsMigration(let storeOrdinal, _), .unfinishedUpdate(let storeOrdinal, _):
            return .declined(.needsMigration, storeOrdinal: storeOrdinal)
        case .newer(let storeOrdinal, _):
            return .declined(.newerStore, storeOrdinal: storeOrdinal)
        case .unreadable:
            return .declined(.unreadable, storeOrdinal: nil)
        }
    }

    /// The app's store: its default URL (read without creating the container), this build's
    /// model, and the shared failure and update records. A store whose update started and was
    /// not seen to finish (`StoreUpdateRecord`) is declined as one to migrate, though its header
    /// already names this model. The parameters are for tests; the bootstrap takes the defaults.
    static func forProductionStore(
        storeURL: URL = CoreDataStack.defaultStoreURL,
        failureRecord: StoreLoadFailureRecord = .shared,
        updateRecord: StoreUpdateRecord = .shared
    ) -> BackgroundStoreAdmission {
        let verdict = StoreMigrationPreflight.verdict(
            forStoreAt: storeURL,
            currentModelVersionHashes: StoreMigrationPreflight.currentModelVersionHashes(),
            currentModelOrdinal: StoreModelCompatibility.currentModelOrdinal(),
            unfinishedUpdate: { updateRecord.isUnfinished(storeIdentifier: $0) }
        )
        return decide(verdict: verdict) { storeIdentifier in
            failureRecord.matchingEntry(storeIdentifier: storeIdentifier)
        }
    }
}
