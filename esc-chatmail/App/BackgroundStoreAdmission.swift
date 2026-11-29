import Foundation

/// Whether a background launch may open the store (architecture review 2026-11,
/// coredata-stack#3 step 5, startup-lifecycle#4).
///
/// A background task that opened a store needing a migration ran the migration inside the
/// task's budget, where an expiration or a kill could stop it part-way, and a migration that
/// kept failing ran again at every wake. So a background launch opens the store only where
/// the preflight (`StoreMigrationPreflight`) says nothing would migrate and the store has no
/// recorded failure with this build (`StoreLoadFailureRecord`), and leaves everything else to
/// the next foreground launch, which migrates with the user there. Every background kind
/// declines alike: app refresh, processing, a cold launch for either, and the daily
/// maintenance tasks, the Mac's activities included. A processing task has the time, but a
/// kill part-way costs the same there, and the foreground launch is near (decided
/// 2026-11-29, until a migration is measured to be long).
///
/// Decided from the store's header and the stored record alone, before
/// `AppStartupBootstrap`'s single-flight preparation, so a decline creates no container,
/// claims no load and waits on nothing, and a foreground launch that starts meanwhile
/// prepares (and migrates) on its own.
enum BackgroundStoreAdmission: Equatable, Sendable {
    enum DeclineReason: String, Equatable, Sendable {
        /// Opening the store would migrate it.
        case needsMigration
        /// The store was written by a newer model.
        case newerStore
        /// The store's header, or this build's model hashes, could not be read.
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
        case .needsMigration(let storeOrdinal, _):
            return .declined(.needsMigration, storeOrdinal: storeOrdinal)
        case .newer(let storeOrdinal, _):
            return .declined(.newerStore, storeOrdinal: storeOrdinal)
        case .unreadable:
            return .declined(.unreadable, storeOrdinal: nil)
        }
    }

    /// The app's store: its default URL (read without creating the container), this build's
    /// model, and the shared failure record.
    static func forProductionStore() -> BackgroundStoreAdmission {
        let verdict = StoreMigrationPreflight.verdict(
            forStoreAt: CoreDataStack.defaultStoreURL,
            currentModelVersionHashes: StoreMigrationPreflight.currentModelVersionHashes(),
            currentModelOrdinal: StoreModelCompatibility.currentModelOrdinal()
        )
        return decide(verdict: verdict) { storeIdentifier in
            StoreLoadFailureRecord.shared.matchingEntry(storeIdentifier: storeIdentifier)
        }
    }
}
