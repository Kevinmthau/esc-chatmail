import Foundation

/// One attempt at opening the store for the launch's persistence preparation
/// (`prepareProductionAppPersistence`, which runs it after the fresh-install check), with the
/// guard a migration needs (architecture review 2026-11, coredata-stack#3 step 5): the plan
/// is asked before the container is first touched and before every reload
/// (`ForegroundStoreLoadPolicy`), a migration is not started below its free space, and one
/// that is started is announced on the launch screen and runs with background time held
/// (`StoreUpdateBackgroundTime`). A store whose update started in an earlier process and was not
/// seen to finish (`StoreUpdateRecord`) is read as one that migrates, and the record names the store
/// before every load that migrates, so a kill during the load's conversion, after the migration
/// committed the new header, leaves the next launch the same guard.
///
/// The store's header, this build's model hashes and the volume's free space are read off
/// the main actor. A refusal loads nothing and latches nothing: it takes back a reload
/// permit no retry spent (`CoreDataStack.revokeReloadPermitAfterDeterministicFailure`),
/// records the refusal at most once a process (the launch loop asks again every 1 to 60 s),
/// and shows the shortfall; the loop's next attempt reads the space again.
///
/// Not covered, accepted: the stack's own timed `.retry` of a load that timed out or met a
/// conflict (`CoreDataRecoveryHandler`) reloads within the same wait without asking the
/// floor. It retries a load the floor already admitted, and its errors are not
/// migration-family ones, so the space it could run out of was there a moment before.
@MainActor
final class ForegroundStoreLoader {
    static let shared = ForegroundStoreLoader(
        stack: .shared,
        loadingModel: .shared,
        failureRecord: .shared,
        updateRecord: .shared,
        backgroundTime: .shared,
        storeURL: CoreDataStack.defaultStoreURL
    )

    private let stack: CoreDataStack
    private let loadingModel: AppLoadingModel
    private let failureRecord: StoreLoadFailureRecord
    private let updateRecord: StoreUpdateRecord
    private let backgroundTime: StoreUpdateBackgroundTime
    private let storeURL: URL
    private let readVerdict: @Sendable (URL) -> StoreMigrationPreflight.Verdict
    private let requiredBytes: @Sendable (URL) -> Int64
    private let availableBytes: @Sendable () -> Int64?

    /// Set once an attempt has touched the lazy persistent container. Later attempts (the
    /// launch loop's, or a foreground launch joining after a cold background attempt failed)
    /// must reload explicitly: the container loads only once.
    private var hasStartedStoreLoad = false
    /// A refusal is recorded once a process (`StoreLoadFailureRecord.recordSpaceRefusal`).
    private var hasRecordedSpaceRefusal = false

    init(
        stack: CoreDataStack,
        loadingModel: AppLoadingModel,
        failureRecord: StoreLoadFailureRecord,
        updateRecord: StoreUpdateRecord,
        backgroundTime: StoreUpdateBackgroundTime,
        storeURL: URL,
        // Nil reads the store's header with this build's model and `updateRecord`.
        readVerdict: (@Sendable (URL) -> StoreMigrationPreflight.Verdict)? = nil,
        requiredBytes: @escaping @Sendable (URL) -> Int64 = { StoreMigrationSpaceFloor.requiredBytes(forStoreAt: $0) },
        availableBytes: @escaping @Sendable () -> Int64? = { StoreVolumeFreeSpace.availableBytes() }
    ) {
        self.stack = stack
        self.loadingModel = loadingModel
        self.failureRecord = failureRecord
        self.updateRecord = updateRecord
        self.backgroundTime = backgroundTime
        self.storeURL = storeURL
        self.readVerdict = readVerdict ?? { url in
            StoreMigrationPreflight.verdict(
                forStoreAt: url,
                currentModelVersionHashes: StoreMigrationPreflight.currentModelVersionHashes(),
                currentModelOrdinal: StoreModelCompatibility.currentModelOrdinal(),
                unfinishedUpdate: { updateRecord.isUnfinished(storeIdentifier: $0) }
            )
        }
        self.requiredBytes = requiredBytes
        self.availableBytes = availableBytes
    }

    /// Opens the store, or answers why not; true once it is attached.
    func attempt() async -> Bool {
        let storeURL = self.storeURL
        let readVerdict = self.readVerdict
        let requiredBytes = self.requiredBytes
        let availableBytes = self.availableBytes
        let (verdict, plan) = await Task.detached(priority: .userInitiated) {
            let verdict = readVerdict(storeURL)
            let plan = ForegroundStoreLoadPolicy.plan(
                verdict: verdict,
                requiredBytes: { requiredBytes(storeURL) },
                availableBytes: availableBytes
            )
            return (verdict, plan)
        }.value

        let migrates: Bool
        switch plan {
        case .refuseForSpace(let refusal):
            refuse(refusal, verdict: verdict)
            return false
        case .load(let loadMigrates):
            migrates = loadMigrates
        }

        loadingModel.clearSpaceRefusalNotice()
        let endBackgroundTime: (@MainActor () -> Void)?
        if migrates {
            // Before the load: the migration commits the new header ahead of the load's
            // conversion, and a kill between the two must leave the store read as one to update.
            if let storeIdentifier = verdict.storeIdentifier {
                updateRecord.markStarted(storeIdentifier: storeIdentifier)
            }
            loadingModel.setUpdatingStore(true)
            endBackgroundTime = backgroundTime.begin()
        } else {
            endBackgroundTime = nil
        }
        defer {
            endBackgroundTime?()
            loadingModel.setUpdatingStore(false)
        }

        // Start loading only after fresh-install cleanup has had a chance to reset
        // persistent state, then wait before exposing the store to either foreground
        // services or background sync.
        if hasStartedStoreLoad {
            stack.retryLoadAfterFailure()
        } else {
            hasStartedStoreLoad = true
            _ = stack.persistentContainer
        }
        do {
            try await stack.waitForStoreToLoad(timeout: .infinity)
            loadingModel.clearStoreLoadFailure()
            return true
        } catch {
            Log.error("Core Data store failed to load", category: .coreData, error: error)
            loadingModel.showStoreLoadFailure(
                error,
                recordedMigrationFailures: failureRecord.migrationFailureCount(storeIdentifier: verdict.storeIdentifier)
            )
            return false
        }
    }

    private func refuse(_ refusal: StoreMigrationSpaceRefusal, verdict: StoreMigrationPreflight.Verdict) {
        Log.warning(
            "Store migration not started: \(refusal.availableBytes) bytes free, \(refusal.requiredBytes) needed",
            category: .coreData
        )
        // The user's Try Again over an earlier latch is answered by this refusal, which
        // loads nothing: the permit must not wait for the timed retry that later has room.
        stack.revokeReloadPermitAfterDeterministicFailure()
        if !hasRecordedSpaceRefusal, case .needsMigration(let storeOrdinal, let storeIdentifier?) = verdict {
            hasRecordedSpaceRefusal = true
            failureRecord.recordSpaceRefusal(
                storeIdentifier: storeIdentifier,
                storeModelOrdinal: storeOrdinal,
                buildModelOrdinal: StoreModelCompatibility.currentModelOrdinal()
            )
        }
        loadingModel.showStoreLoadFailure(refusal)
    }
}
