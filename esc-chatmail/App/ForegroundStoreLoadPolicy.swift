import Foundation

/// What a foreground launch does before it opens the store (architecture review 2026-11,
/// coredata-stack#3 step 5): a store that would migrate is migrated with the launch screen
/// saying so and the process holding background time (`StoreUpdateBackgroundTime`), and is
/// not started below the free space it needs (`StoreMigrationSpaceFloor`). Every other
/// verdict loads as before: a store written by a newer model, or one whose header cannot be
/// read, fails in the load and says so there.
///
/// A store whose update a kill interrupted after its migration committed
/// (`.unfinishedUpdate`) is announced and held the same way, but not held to the floor: what
/// is left is the load's conversion, in place, with no copy of the store, and a record left a
/// moment too long names a store with nothing left to do, which the floor would refuse on a
/// nearly full device, behind a screen with no Reset Mailbox. A conversion that does run out of
/// space fails as any load does, as `.insufficientStorage`, which a retry after freeing space
/// clears.
///
/// Asked by `prepareProductionAppPersistence` before each attempt touches the container or
/// reloads it, so a retry after a refusal reads the space again and starts nothing.
enum ForegroundStoreLoadPolicy {
    enum Plan: Equatable, Sendable {
        /// Open the store. `migrates`: the preflight says the load runs a migration.
        case load(migrates: Bool)
        /// Leave it closed: the migration would start below its floor.
        case refuseForSpace(StoreMigrationSpaceRefusal)
    }

    static func plan(
        verdict: StoreMigrationPreflight.Verdict,
        requiredBytes: () -> Int64,
        availableBytes: () -> Int64?
    ) -> Plan {
        switch verdict {
        case .needsMigration:
            break
        case .unfinishedUpdate:
            return .load(migrates: true)
        case .noStore, .compatible, .newer, .unreadable:
            return .load(migrates: false)
        }
        let required = requiredBytes()
        let available = availableBytes()
        // An unknown reading admits, so a refusal always has one.
        guard !StoreMigrationSpaceFloor.admits(availableBytes: available, requiredBytes: required),
              let available else {
            return .load(migrates: true)
        }
        return .refuseForSpace(StoreMigrationSpaceRefusal(requiredBytes: required, availableBytes: available))
    }
}
