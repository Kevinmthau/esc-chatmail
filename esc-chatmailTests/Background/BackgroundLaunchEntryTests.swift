import XCTest
import CoreData
@testable import esc_chatmail

/// A background task's launch preparation (`AppStartupBootstrap.preparePersistenceForBackgroundTask`):
/// a store that would migrate, or already failed with this build, is left closed for the
/// next foreground launch, and that decline touches nothing a foreground launch shares
/// (architecture review 2026-11, coredata-stack#3 step 5, startup-lifecycle#4).
final class BackgroundLaunchEntryTests: XCTestCase {
    private var directoriesToRemove: [URL] = []

    override func tearDown() {
        for directory in directoriesToRemove {
            try? FileManager.default.removeItem(at: directory)
        }
        directoriesToRemove = []
        super.tearDown()
    }

    // Revert-check: the admission check in `preparePersistenceForBackgroundTask` (drop it
    // and the background task prepares, and migrates, the store itself).
    func testBackgroundEntry_declinedStore_startsNoPreparation_andTheForegroundPreparesOnItsOwn() async {
        let recorder = StepRecorder()
        let bootstrap = AppStartupBootstrap(
            preparePersistenceOperation: {
                await recorder.record("persist")
                return true
            },
            restoreAuthenticationOperation: {
                await recorder.record("restore")
                return .authenticated
            },
            startProcessServicesOperation: { await recorder.record("services") },
            backgroundStoreAdmission: {
                recorder.recordSynchronously("admission")
                return .declined(.needsMigration, storeOrdinal: 8)
            }
        )

        let background = await bootstrap.preparePersistenceForBackgroundTask()
        let backgroundSync = await bootstrap.prepareForBackgroundSync()

        XCTAssertEqual(background, .storeMigrationDeferred(.needsMigration))
        XCTAssertEqual(backgroundSync, .storeMigrationDeferred(.needsMigration))
        let stepsAfterDecline = await recorder.steps
        XCTAssertEqual(stepsAfterDecline, ["admission", "admission"], "Nothing is prepared, served or restored")

        // A decline is never a result the foreground joins.
        let foreground = await bootstrap.preparePersistenceIfNeeded()
        XCTAssertTrue(foreground)
        let steps = await recorder.steps
        XCTAssertEqual(steps, ["admission", "admission", "persist", "services"])
    }

    // Revert-check: the `isPersistenceReady` shortcut in
    // `preparePersistenceForBackgroundTask` (without it a process the foreground already
    // prepared is declined by a migration it has done).
    func testBackgroundEntry_persistenceAlreadyReady_isReadyWithoutAskingAdmission() async {
        let recorder = StepRecorder()
        let bootstrap = AppStartupBootstrap(
            preparePersistenceOperation: { true },
            backgroundStoreAdmission: {
                recorder.recordSynchronously("admission")
                return .declined(.needsMigration, storeOrdinal: 8)
            }
        )
        _ = await bootstrap.preparePersistenceIfNeeded()

        let background = await bootstrap.preparePersistenceForBackgroundTask()

        XCTAssertEqual(background, .ready)
        let steps = await recorder.steps
        XCTAssertEqual(steps, [])
    }

    func testBackgroundEntry_admittedStore_preparesOnce_asBefore() async {
        let recorder = StepRecorder()
        let bootstrap = AppStartupBootstrap(
            preparePersistenceOperation: {
                await recorder.record("persist")
                return true
            },
            backgroundStoreAdmission: {
                recorder.recordSynchronously("admission")
                return .admitted
            }
        )

        let first = await bootstrap.preparePersistenceForBackgroundTask()
        let second = await bootstrap.preparePersistenceForBackgroundTask()

        XCTAssertEqual(first, .ready)
        XCTAssertEqual(second, .ready)
        let steps = await recorder.steps
        XCTAssertEqual(steps, ["admission", "persist"])
    }

    func testBackgroundEntry_admittedStoreThatFailsToLoad_isNotReady() async {
        let bootstrap = AppStartupBootstrap(
            preparePersistenceOperation: { false },
            backgroundStoreAdmission: { .admitted }
        )

        let background = await bootstrap.preparePersistenceForBackgroundTask()

        XCTAssertEqual(background, .notReady)
    }

    /// The whole of it on a real stack: a store stamped with version 5's hashes, which this
    /// model cannot migrate from (its tables already have the later columns), behind the
    /// production preflight. The decline creates no container, claims no load, leaves no
    /// waiter and records nothing; the foreground's own load then fails and records it. The
    /// next background launch still declines, by the preflight (the header still names
    /// version 5), not by the record, whose own wiring is
    /// `testProductionAdmission_compatibleStoreWithARecordedFailure_declines`.
    ///
    /// HONEST SCOPE: the "touches nothing" checks see the stack this test hands the bootstrap,
    /// so they show that the injected preparation did not run, which is all a decline could
    /// reach here. That the production entry reaches nothing of `CoreDataStack.shared` rests
    /// on the source scan (`BackgroundLaunchEntrySourceTests.testAdmission_readsNothingOfTheStack`)
    /// alone, and no test runs a decline while a foreground preparation is in flight.
    ///
    /// Revert-check: the admission check in `preparePersistenceForBackgroundTask` (the
    /// container is created and the load runs in the background attempt).
    func testBackgroundEntry_onARealStack_declineTouchesNothing_andTheForegroundsFailureIsRecorded() async throws {
        let storeURL = try makeStoreThatCannotMigrate()
        let suiteName = "BackgroundLaunchEntryTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let record = StoreLoadFailureRecord(defaults: defaults, buildVersion: "100")
        let stack = CoreDataStack(
            unloadedPersistentContainerForTesting: TestCoreDataStack.makeUnloadedSQLiteContainer(storeURL: storeURL),
            availableStorageBytes: { 50 * 1024 * 1024 * 1024 },
            loadFailureRecord: record
        )
        let bootstrap = AppStartupBootstrap(
            preparePersistenceOperation: {
                _ = stack.persistentContainer
                do {
                    try await stack.waitForStoreToLoad(timeout: 10)
                    return true
                } catch {
                    return false
                }
            },
            backgroundStoreAdmission: {
                BackgroundStoreAdmission.decide(
                    verdict: StoreMigrationPreflight.verdict(
                        forStoreAt: storeURL,
                        currentModelVersionHashes: StoreMigrationPreflight.currentModelVersionHashes(),
                        currentModelOrdinal: StoreModelCompatibility.currentModelOrdinal(),
                        unfinishedUpdate: { _ in false }
                    ),
                    recordedFailure: { record.matchingEntry(storeIdentifier: $0) }
                )
            }
        )

        let background = await bootstrap.preparePersistenceForBackgroundTask()

        XCTAssertEqual(background, .storeMigrationDeferred(.needsMigration))
        XCTAssertFalse(stack.debugIsContainerCreated, "No container is created")
        XCTAssertFalse(stack.isStoreLoadInFlight, "No load is claimed")
        XCTAssertEqual(stack.debugPendingLoadWaiterCount, 0, "Nothing waits for the store")
        XCTAssertFalse(stack.isStoreLoaded)
        XCTAssertNil(record.entry())

        let foreground = await bootstrap.preparePersistenceIfNeeded()

        XCTAssertFalse(foreground, "The foreground runs its own load, which this store fails")
        XCTAssertTrue(stack.debugIsContainerCreated)
        let entry = try XCTUnwrap(record.entry(), "The foreground's failure is recorded")
        XCTAssertEqual(entry.kind, .migrationFailed)
        XCTAssertEqual(entry.count, 1)
        XCTAssertEqual(entry.storeModelOrdinal, 5)

        let again = await bootstrap.preparePersistenceForBackgroundTask()
        XCTAssertEqual(again, .storeMigrationDeferred(.needsMigration))
    }

    /// The production admission over a store this build opens without migrating: admitted,
    /// until the record holds a failure of that store with this build, which declines it.
    ///
    /// Revert-check: `failureRecord.matchingEntry(storeIdentifier:)` in
    /// `BackgroundStoreAdmission.forProductionStore` (answer nil there, and a store that
    /// already failed with this build is opened in the background at every wake again).
    func testProductionAdmission_compatibleStoreWithARecordedFailure_declines() throws {
        let storeURL = try makeStore(stampedWithVersion: nil)
        let storeIdentifier = try XCTUnwrap(
            try NSPersistentStoreCoordinator.metadataForPersistentStore(
                ofType: NSSQLiteStoreType,
                at: storeURL,
                options: [NSSQLitePragmasOption: Self.rollbackJournal]
            )[NSStoreUUIDKey] as? String
        )
        let suiteName = "BackgroundLaunchEntryTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let record = StoreLoadFailureRecord(defaults: defaults, buildVersion: "100")

        XCTAssertEqual(BackgroundStoreAdmission.forProductionStore(storeURL: storeURL, failureRecord: record), .admitted)
        record.recordFailure(
            storeIdentifier: storeIdentifier,
            kind: .migrationFailed,
            storeModelOrdinal: 9,
            buildModelOrdinal: 9,
            error: CocoaError(.migration)
        )

        XCTAssertEqual(
            BackgroundStoreAdmission.forProductionStore(storeURL: storeURL, failureRecord: record),
            .declined(.earlierLoadFailure, storeOrdinal: 9)
        )
    }

    /// The production admission over a store whose header already names this model but whose
    /// update did not finish (a kill during the load's conversion, after the migration
    /// committed the header): declined as a store to migrate, as one with an older header is,
    /// so the rest of the update never runs inside a background task's budget.
    ///
    /// Revert-check: the `unfinishedUpdate` argument in
    /// `BackgroundStoreAdmission.forProductionStore` (answer false there, and the store is
    /// admitted).
    func testProductionAdmission_compatibleStoreWithAnUnfinishedUpdate_declinesAsOneToMigrate() throws {
        let storeURL = try makeStore(stampedWithVersion: nil)
        let storeIdentifier = try XCTUnwrap(
            try NSPersistentStoreCoordinator.metadataForPersistentStore(
                ofType: NSSQLiteStoreType,
                at: storeURL,
                options: [NSSQLitePragmasOption: Self.rollbackJournal]
            )[NSStoreUUIDKey] as? String
        )
        let suiteName = "BackgroundLaunchEntryTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let failureRecord = StoreLoadFailureRecord(defaults: defaults, buildVersion: "100")
        let updateRecord = StoreUpdateRecord(defaults: defaults)

        XCTAssertEqual(
            BackgroundStoreAdmission.forProductionStore(storeURL: storeURL, failureRecord: failureRecord, updateRecord: updateRecord),
            .admitted
        )
        updateRecord.markStarted(storeIdentifier: storeIdentifier)

        XCTAssertEqual(
            BackgroundStoreAdmission.forProductionStore(storeURL: storeURL, failureRecord: failureRecord, updateRecord: updateRecord),
            .declined(.needsMigration, storeOrdinal: nil)
        )
    }

    // MARK: - Helpers

    private static let rollbackJournal = ["journal_mode": "DELETE"] as NSDictionary

    /// A store on this model with one label, its header stamped with version 5's hashes and
    /// ordinal, so Core Data runs the inferred migration from version 5 over tables that
    /// already have the later columns, which fails (`CoreDataStackMigrationFailureTests`).
    private func makeStoreThatCannotMigrate() throws -> URL {
        try makeStore(stampedWithVersion: ("ESCChatmail 5", 5))
    }

    /// A store on this model with one label: its header names this model, unless `stamp`
    /// replaces its hashes and ordinal with an older version's.
    private func makeStore(stampedWithVersion stamp: (name: String, ordinal: Int)?) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BackgroundLaunchEntryTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directoriesToRemove.append(directory)
        let storeURL = directory.appendingPathComponent("ESCChatmail.sqlite")
        let seed = TestCoreDataStack.makeUnloadedSQLiteContainer(storeURL: storeURL)
        seed.persistentStoreDescriptions[0].setOption(Self.rollbackJournal, forKey: NSSQLitePragmasOption)
        var loadError: Error?
        seed.loadPersistentStores { _, error in loadError = error }
        if let loadError { throw loadError }
        let context = seed.newBackgroundContext()
        try context.performAndWait {
            let label = NSEntityDescription.insertNewObject(forEntityName: "Label", into: context)
            label.setValue("label-0", forKey: "id")
            label.setValue("Label 0", forKey: "name")
            try context.save()
        }
        for store in seed.persistentStoreCoordinator.persistentStores {
            try seed.persistentStoreCoordinator.remove(store)
        }
        guard let stamp else { return storeURL }

        let options: [AnyHashable: Any] = [NSSQLitePragmasOption: Self.rollbackJournal]
        var metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(
            ofType: NSSQLiteStoreType,
            at: storeURL,
            options: options
        )
        metadata[NSStoreModelVersionHashesKey] = try XCTUnwrap(Self.bundledVersionHashes()?[stamp.name])
        metadata[StoreModelCompatibility.modelOrdinalMetadataKey] = stamp.ordinal
        try NSPersistentStoreCoordinator.setMetadata(
            metadata,
            forPersistentStoreOfType: NSSQLiteStoreType,
            at: storeURL,
            options: options
        )
        return storeURL
    }

    private static func bundledVersionHashes() -> [String: [String: Data]]? {
        guard let modelURL = Bundle.main.url(forResource: "ESCChatmail", withExtension: "momd"),
              let data = try? Data(contentsOf: modelURL.appendingPathComponent("VersionInfo.plist")),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return nil
        }
        return plist["NSManagedObjectModel_VersionHashes"] as? [String: [String: Data]]
    }
}

/// The order of the bootstrap's steps. `recordSynchronously` is for the admission closure,
/// which is not async.
private final class StepRecorder: @unchecked Sendable {
    /// `lock` guards `recorded`.
    private let lock = NSLock()
    private var recorded: [String] = []

    func record(_ step: String) async {
        recordSynchronously(step)
    }

    func recordSynchronously(_ step: String) {
        lock.withLock { recorded.append(step) }
    }

    var steps: [String] {
        get async { lock.withLock { recorded } }
    }
}
