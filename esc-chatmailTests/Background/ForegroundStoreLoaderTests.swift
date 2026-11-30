import XCTest
import CoreData
@testable import esc_chatmail

/// The foreground's attempt at opening a store that would migrate (`ForegroundStoreLoader`),
/// on a real stack over a store stamped with version 5's hashes, which this model cannot
/// migrate from (its tables already have the later columns), so its migration fails every
/// time, as a deterministic latch (`CoreDataStackMigrationFailureTests`). The free space is
/// the test's to set, and the failure record and the background time are the test's own.
@MainActor
final class ForegroundStoreLoaderTests: XCTestCase {
    private var directoriesToRemove: [URL] = []
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "ForegroundStoreLoaderTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        for directory in directoriesToRemove {
            try? FileManager.default.removeItem(at: directory)
        }
        directoriesToRemove = []
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    /// The review's sequence: a refusal, Try Again over it, a failed migration once there is
    /// room, then a timed retry, which must reload nothing; only Try Again over the failed
    /// migration runs it again, and its notice then says so.
    ///
    /// Revert-check: the `if isShowingDeterministicLatch` around the permit in
    /// `AppLoadingModel.retry` (the permit Try Again gave over the refusal is not spent by the
    /// container's first load, and the timed retry runs the failed migration again: the
    /// count is 2 after it); and `stack.revokeReloadPermitAfterDeterministicFailure()` in
    /// `ForegroundStoreLoader.refuse`, with a permit left from a latch (the second test).
    func testRefusalThenTryAgainThenAFailedMigration_theTimedRetryReloadsNothing() async throws {
        let harness = try makeHarness()

        harness.space.bytes = 0
        let refused = await harness.loader.attempt()
        XCTAssertFalse(refused)
        XCTAssertEqual(harness.model.storeLoadFailure?.title, "Not Enough Storage")
        XCTAssertFalse(harness.stack.debugIsContainerCreated, "A refusal opens nothing")

        harness.model.retry()
        XCTAssertFalse(harness.stack.debugIsReloadPermitted, "Try Again over a refusal permits no reload")

        harness.space.bytes = 50 * 1024 * 1024 * 1024
        let failed = await harness.loader.attempt()
        XCTAssertFalse(failed)
        XCTAssertEqual(harness.record.migrationFailureCount(storeIdentifier: harness.storeIdentifier), 1)
        XCTAssertEqual(harness.grants.begun, 1)
        XCTAssertEqual(harness.grants.ended, 1, "The background time ends with the failed load")
        XCTAssertFalse(harness.model.isUpdatingStore)

        let timedRetry = await harness.loader.attempt()
        XCTAssertFalse(timedRetry)
        XCTAssertEqual(
            harness.record.migrationFailureCount(storeIdentifier: harness.storeIdentifier),
            1,
            "A timed retry must not run the failed migration again"
        )

        harness.model.retry()
        let asked = await harness.loader.attempt()
        XCTAssertFalse(asked)
        XCTAssertEqual(harness.record.migrationFailureCount(storeIdentifier: harness.storeIdentifier), 2)
        XCTAssertTrue(harness.model.storeLoadFailure?.message.contains("failed 2 times") == true, harness.model.storeLoadFailure?.message ?? "nil")
    }

    /// A permit Try Again gave over a failed migration, answered by a refusal (the disk filled
    /// meanwhile), is taken back: the timed retry that later has the room reloads nothing.
    ///
    /// Revert-check: `stack.revokeReloadPermitAfterDeterministicFailure()` in
    /// `ForegroundStoreLoader.refuse`.
    func testPermitAnsweredByARefusal_isTakenBack() async throws {
        let harness = try makeHarness()
        harness.space.bytes = 50 * 1024 * 1024 * 1024
        _ = await harness.loader.attempt()
        XCTAssertEqual(harness.record.migrationFailureCount(storeIdentifier: harness.storeIdentifier), 1)

        harness.model.retry()
        XCTAssertTrue(harness.stack.debugIsReloadPermitted)
        harness.space.bytes = 0
        _ = await harness.loader.attempt()

        XCTAssertFalse(harness.stack.debugIsReloadPermitted, "The refusal took the permit back")
        harness.space.bytes = 50 * 1024 * 1024 * 1024
        _ = await harness.loader.attempt()
        XCTAssertEqual(harness.record.migrationFailureCount(storeIdentifier: harness.storeIdentifier), 1)
    }

    /// An attempt that starts the migration takes the refusal's notice down first, so the
    /// launch screen says "Updating your mailbox…" while it runs, not "needs more space".
    ///
    /// Revert-check: `loadingModel.clearSpaceRefusalNotice()` in `ForegroundStoreLoader.attempt`.
    func testAttemptThatStartsTheMigration_showsTheUpdateNotTheOldRefusal() async throws {
        let harness = try makeHarness()
        harness.space.bytes = 0
        _ = await harness.loader.attempt()
        XCTAssertNotNil(harness.model.storeLoadFailure)
        let model = harness.model
        harness.grants.onBegin = {
            XCTAssertNil(model.storeLoadFailure, "The refusal's notice is down while the migration runs")
            XCTAssertTrue(model.isUpdatingStore)
        }

        harness.space.bytes = 50 * 1024 * 1024 * 1024
        _ = await harness.loader.attempt()

        XCTAssertEqual(harness.grants.begun, 1)
    }

    /// The bootstrap's own retry loop over the refusal arm, as the launch runs it: many timed
    /// attempts while the disk is full record one refusal, and once there is room the failed
    /// migration is run once, however many timed retries follow.
    ///
    /// Revert-check: the `hasRecordedSpaceRefusal` once-a-process guard in
    /// `ForegroundStoreLoader.refuse` (each attempt then records a refusal).
    func testRetryLoop_recordsOneRefusal_andRunsAFailedMigrationOnce() async throws {
        let harness = try makeHarness()
        let loader = harness.loader
        let bootstrap = AppStartupBootstrap(preparePersistenceOperation: { await loader.attempt() })
        harness.space.bytes = 0

        let loop = Task {
            await bootstrap.preparePersistenceUntilReady(
                retryDelayNanoseconds: 1_000_000,
                maximumRetryDelayNanoseconds: 2_000_000
            )
        }
        await waitUntil { harness.attempts.count >= 4 }
        XCTAssertEqual(harness.record.entry()?.spaceRefusals, 1, "One refusal a process, however many attempts")
        XCTAssertFalse(harness.stack.debugIsContainerCreated)

        harness.space.bytes = 50 * 1024 * 1024 * 1024
        await waitUntil { harness.record.migrationFailureCount(storeIdentifier: harness.storeIdentifier) == 1 }
        let attemptsAtTheFailure = harness.attempts.count
        await waitUntil { harness.attempts.count >= attemptsAtTheFailure + 4 }
        XCTAssertEqual(
            harness.record.migrationFailureCount(storeIdentifier: harness.storeIdentifier),
            1,
            "Timed retries leave the latch alone"
        )
        XCTAssertEqual(harness.record.entry()?.spaceRefusals, 1)

        loop.cancel()
        let ready = await loop.value
        XCTAssertFalse(ready)
    }

    /// The store is named as one whose update has started before the load that migrates it, so
    /// a kill after the migration commits the new header still leaves it read as one to update.
    ///
    /// Revert-check: the `updateRecord.markStarted` call in `ForegroundStoreLoader.attempt`.
    func testAttemptThatMigrates_namesTheStoreBeforeLoading() async throws {
        let harness = try makeHarness()
        harness.space.bytes = 50 * 1024 * 1024 * 1024
        let updateRecord = harness.updateRecord
        let storeIdentifier = harness.storeIdentifier
        harness.grants.onBegin = {
            XCTAssertEqual(updateRecord.entry()?.storeIdentifier, storeIdentifier, "Named before the load starts")
        }

        let loaded = await harness.loader.attempt()

        XCTAssertFalse(loaded, "This store's migration fails")
        XCTAssertEqual(harness.grants.begun, 1)
        XCTAssertEqual(harness.updateRecord.entry()?.storeIdentifier, harness.storeIdentifier, "A failed load keeps it")
    }

    /// The case the update record exists for: a store whose header already names this model,
    /// left with its conversion part done by a process killed during it. The production
    /// attempt reads it as a store that migrates, so the rest of the conversion runs behind
    /// "Updating your mailbox…" with background time held, and the load that finishes it
    /// removes the record.
    ///
    /// Revert-check: the `unfinishedUpdate` argument of the loader's default `readVerdict`
    /// (answer false: no background time is begun, and the screen never says it is
    /// updating); and `storeUpdateRecord?.clear()` in `CoreDataStack.startClaimedStoreLoad`
    /// (the record outlives the load).
    func testResumedConversion_showsTheUpdate_andTheLoadThatFinishesItClearsTheRecord() async throws {
        let (storeURL, storeIdentifier) = try makeStoreWithAnUnconvertedSystemLabel()
        let record = StoreLoadFailureRecord(defaults: defaults, buildVersion: "100")
        let updateRecord = StoreUpdateRecord(defaults: defaults)
        updateRecord.markStarted(storeIdentifier: storeIdentifier)
        let stack = CoreDataStack(
            unloadedPersistentContainerForTesting: TestCoreDataStack.makeUnloadedSQLiteContainer(storeURL: storeURL),
            availableStorageBytes: { 50 * 1024 * 1024 * 1024 },
            loadFailureRecord: record,
            storeUpdateRecord: updateRecord
        )
        let model = AppLoadingModel(
            requestRetry: {},
            resetStore: { .notResettable },
            permitReloadAfterDeterministicFailure: { stack.permitReloadAfterDeterministicFailure() },
            availableCapacityBytes: { 50 * 1024 * 1024 * 1024 },
            isProtectedDataAvailable: { true }
        )
        let grants = RecordingGrants()
        grants.onBegin = {
            XCTAssertTrue(model.isUpdatingStore, "The launch screen says the mailbox is updating")
        }
        let loader = ForegroundStoreLoader(
            stack: stack,
            loadingModel: model,
            failureRecord: record,
            updateRecord: updateRecord,
            backgroundTime: StoreUpdateBackgroundTime(provider: grants),
            storeURL: storeURL,
            availableBytes: { 50 * 1024 * 1024 * 1024 }
        )

        let loaded = await loader.attempt()

        XCTAssertTrue(loaded)
        XCTAssertEqual(grants.begun, 1, "Background time is held for the rest of the update")
        XCTAssertEqual(grants.ended, 1)
        XCTAssertFalse(model.isUpdatingStore)
        XCTAssertNil(updateRecord.entry(), "The load that finished the conversion removed the record")
        let context = stack.persistentContainer.newBackgroundContext()
        try await context.perform {
            let message = try XCTUnwrap(try context.fetch(NSFetchRequest<Message>(entityName: "Message")).first)
            XCTAssertTrue(message.hasInboxLabel, "The conversion ran")
            XCTAssertEqual(message.labels ?? [], [])
        }
    }

    /// The reviewer's case: a record left a moment too long names a store whose conversion had
    /// finished (killed between the delete's commit and the record's removal), on a device
    /// with no room for a migration. The store opens: nothing holds it to the floor, nothing is
    /// left to convert, and the load removes the record.
    ///
    /// Revert-check: handle `.unfinishedUpdate` with `.needsMigration` in
    /// `ForegroundStoreLoadPolicy.plan` (the attempt is refused for space and the record stays).
    func testStaleRecordOverAFinishedStore_onAFullDevice_opensIt_andClearsTheRecord() async throws {
        let (storeURL, storeIdentifier) = try makeStoreWithAnUnconvertedSystemLabel(holdingTheJoin: false)
        let record = StoreLoadFailureRecord(defaults: defaults, buildVersion: "100")
        let updateRecord = StoreUpdateRecord(defaults: defaults)
        updateRecord.markStarted(storeIdentifier: storeIdentifier)
        let stack = CoreDataStack(
            unloadedPersistentContainerForTesting: TestCoreDataStack.makeUnloadedSQLiteContainer(storeURL: storeURL),
            availableStorageBytes: { 0 },
            loadFailureRecord: record,
            storeUpdateRecord: updateRecord
        )
        let model = AppLoadingModel(
            requestRetry: {},
            resetStore: { .notResettable },
            permitReloadAfterDeterministicFailure: { stack.permitReloadAfterDeterministicFailure() },
            availableCapacityBytes: { 0 },
            isProtectedDataAvailable: { true }
        )
        let loader = ForegroundStoreLoader(
            stack: stack,
            loadingModel: model,
            failureRecord: record,
            updateRecord: updateRecord,
            backgroundTime: StoreUpdateBackgroundTime(provider: RecordingGrants()),
            storeURL: storeURL,
            availableBytes: { 0 }
        )

        let loaded = await loader.attempt()

        XCTAssertTrue(loaded, "\(String(describing: model.storeLoadFailure))")
        XCTAssertNil(model.storeLoadFailure)
        XCTAssertNil(updateRecord.entry())
        XCTAssertNil(record.entry(), "No space refusal was recorded")
    }

    // MARK: - Helpers

    /// A store on this model, so its header reads as compatible, still holding an INBOX `Label`
    /// row joined to its message, as a conversion killed before its delete leaves it, or, not
    /// `holdingTheJoin`, the same store converted. The join is set through KVC, which
    /// `Message.addToLabels(_:)` would have turned into the flag.
    private func makeStoreWithAnUnconvertedSystemLabel(holdingTheJoin: Bool = true) throws -> (URL, String) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ForegroundStoreLoaderTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directoriesToRemove.append(directory)
        let storeURL = directory.appendingPathComponent("ESCChatmail.sqlite")
        let seed = TestCoreDataStack.makeUnloadedSQLiteContainer(storeURL: storeURL)
        var loadError: Error?
        seed.loadPersistentStores { _, error in loadError = error }
        if let loadError { throw loadError }
        let storeIdentifier = try XCTUnwrap(seed.persistentStoreCoordinator.persistentStores.first?.identifier)
        let context = seed.newBackgroundContext()
        try context.performAndWait {
            let inbox = NSEntityDescription.insertNewObject(forEntityName: "Label", into: context)
            inbox.setValue("INBOX", forKey: "id")
            inbox.setValue("INBOX", forKey: "name")
            let message = NSEntityDescription.insertNewObject(forEntityName: "Message", into: context)
            message.setValue("m-1", forKey: "id")
            message.setValue("thread-1", forKey: "gmThreadId")
            message.setValue(Date(timeIntervalSince1970: 1_800_000_000), forKey: "internalDate")
            if holdingTheJoin {
                message.setValue(Set([inbox]), forKey: "labels")
            } else {
                // A finished conversion: the flag set, and no system row.
                message.setValue(true, forKey: "hasInboxLabel")
                context.delete(inbox)
            }
            try context.save()
        }
        for store in seed.persistentStoreCoordinator.persistentStores {
            try seed.persistentStoreCoordinator.remove(store)
        }
        return (storeURL, storeIdentifier)
    }

    private struct Harness {
        let stack: CoreDataStack
        let model: AppLoadingModel
        let record: StoreLoadFailureRecord
        let updateRecord: StoreUpdateRecord
        let grants: RecordingGrants
        let loader: ForegroundStoreLoader
        let space: FreeSpace
        let attempts: AttemptCounter
        let storeIdentifier: String
    }

    private func makeHarness() throws -> Harness {
        let storeURL = try makeStoreThatCannotMigrate()
        let storeIdentifier = try XCTUnwrap(
            try NSPersistentStoreCoordinator.metadataForPersistentStore(
                ofType: NSSQLiteStoreType,
                at: storeURL,
                options: [NSSQLitePragmasOption: Self.rollbackJournal]
            )[NSStoreUUIDKey] as? String
        )
        let record = StoreLoadFailureRecord(defaults: defaults, buildVersion: "100")
        let updateRecord = StoreUpdateRecord(defaults: defaults)
        let stack = CoreDataStack(
            unloadedPersistentContainerForTesting: TestCoreDataStack.makeUnloadedSQLiteContainer(storeURL: storeURL),
            availableStorageBytes: { 50 * 1024 * 1024 * 1024 },
            loadFailureRecord: record,
            storeUpdateRecord: updateRecord
        )
        let model = AppLoadingModel(
            requestRetry: {},
            resetStore: { .notResettable },
            permitReloadAfterDeterministicFailure: { stack.permitReloadAfterDeterministicFailure() },
            availableCapacityBytes: { 50 * 1024 * 1024 * 1024 },
            isProtectedDataAvailable: { true }
        )
        let grants = RecordingGrants()
        let space = FreeSpace()
        let attempts = AttemptCounter()
        let loader = ForegroundStoreLoader(
            stack: stack,
            loadingModel: model,
            failureRecord: record,
            updateRecord: updateRecord,
            backgroundTime: StoreUpdateBackgroundTime(provider: grants),
            storeURL: storeURL,
            readVerdict: { url in
                attempts.increment()
                return StoreMigrationPreflight.verdict(
                    forStoreAt: url,
                    currentModelVersionHashes: StoreMigrationPreflight.currentModelVersionHashes(),
                    currentModelOrdinal: StoreModelCompatibility.currentModelOrdinal(),
                    unfinishedUpdate: { updateRecord.isUnfinished(storeIdentifier: $0) }
                )
            },
            availableBytes: { space.bytes }
        )
        return Harness(
            stack: stack,
            model: model,
            record: record,
            updateRecord: updateRecord,
            grants: grants,
            loader: loader,
            space: space,
            attempts: attempts,
            storeIdentifier: storeIdentifier
        )
    }

    private static let rollbackJournal = ["journal_mode": "DELETE"] as NSDictionary

    /// A store on this model with one label, its header stamped with version 5's hashes and
    /// ordinal, as `BackgroundLaunchEntryTests` makes it.
    private func makeStoreThatCannotMigrate() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ForegroundStoreLoaderTests-\(UUID().uuidString)")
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
        let options: [AnyHashable: Any] = [NSSQLitePragmasOption: Self.rollbackJournal]
        var metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(
            ofType: NSSQLiteStoreType,
            at: storeURL,
            options: options
        )
        metadata[NSStoreModelVersionHashesKey] = try XCTUnwrap(Self.bundledVersionHashes()?["ESCChatmail 5"])
        metadata[StoreModelCompatibility.modelOrdinalMetadataKey] = 5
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

    private func waitUntil(
        timeout: TimeInterval = 10,
        pollIntervalNanoseconds: UInt64 = 5_000_000,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for condition", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
    }
}

/// The free space the loader reads. `@unchecked Sendable`: `lock` guards `stored`.
private final class FreeSpace: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Int64? = 0

    var bytes: Int64? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// How many attempts read the store's header. `@unchecked Sendable`: `lock` guards `stored`.
private final class AttemptCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0

    var count: Int {
        lock.withLock { stored }
    }

    func increment() {
        lock.withLock { stored += 1 }
    }
}

/// Background-time grants, counted, with a look at the moment one begins.
@MainActor
private final class RecordingGrants: StoreUpdateBackgroundTimeProviding {
    private(set) var begun = 0
    private(set) var ended = 0
    var onBegin: (@MainActor () -> Void)?

    func begin(onExpiration: @escaping @MainActor @Sendable () -> Void) -> @MainActor () -> Void {
        begun += 1
        onBegin?()
        return { [weak self] in self?.ended += 1 }
    }
}
