import XCTest
import CoreData
@testable import esc_chatmail

/// The preflight a background launch asks before it opens the store
/// (`StoreMigrationPreflight`): it reads the store's header and this build's compiled model
/// hashes, and must answer as Core Data would.
///
/// The stores are real SQLite files on the process-wide model. A store an older build wrote
/// is this model's store with an older bundled version's entity hashes stamped in its
/// header, as `CoreDataStackMigrationFailureTests` makes them, so no historical model is
/// loaded and no second live model exists in the process.
final class StoreMigrationPreflightTests: XCTestCase {
    private var directoriesToRemove: [URL] = []

    override func tearDown() {
        for directory in directoriesToRemove {
            try? FileManager.default.removeItem(at: directory)
        }
        directoriesToRemove = []
        super.tearDown()
    }

    // Revert-check: `StoreMigrationPreflight.currentModelVersionHashes` reading another
    // version than `NSManagedObjectModel_CurrentVersionName` (version 8's, say).
    func testCurrentModelVersionHashes_areTheLoadedModelsEntityHashes() throws {
        let hashes = try XCTUnwrap(StoreMigrationPreflight.currentModelVersionHashes())
        let model = CoreDataStack.shared.persistentContainer.managedObjectModel

        XCTAssertEqual(hashes, model.entityVersionHashesByName)
    }

    // Revert-check: `StoreMigrationPreflight.currentModelVersionHashes` reading another
    // version's hashes than `NSManagedObjectModel_CurrentVersionName`'s (this model's own
    // store then reads as needing a migration, and every background launch declines it).
    func testVerdict_storeOfThisModel_isCompatible_asCoreDataSays() throws {
        let storeURL = try makeStore()
        let metadata = try storeMetadata(at: storeURL)

        let verdict = StoreMigrationPreflight.verdict(
            forStoreAt: storeURL,
            currentModelVersionHashes: StoreMigrationPreflight.currentModelVersionHashes(),
            currentModelOrdinal: StoreModelCompatibility.currentModelOrdinal(),
            unfinishedUpdate: { _ in false }
        )

        XCTAssertEqual(verdict, .compatible(storeIdentifier: metadata[NSStoreUUIDKey] as? String))
        XCTAssertNotNil(metadata[NSStoreUUIDKey] as? String)
        XCTAssertTrue(currentModel.isConfiguration(withName: nil, compatibleWithStoreMetadata: metadata))
    }

    /// A store of this model whose update started and was not seen to finish (the migration
    /// committed the new header, then the process died during the load's conversion) reads as
    /// an unfinished update, with its stamp, and only that store: another store's update
    /// changes nothing.
    ///
    /// Revert-check: the `unfinishedUpdate` check in
    /// `StoreMigrationPreflight.verdict(forStoreMetadata:…)` (the store reads as compatible).
    func testVerdict_storeOfThisModelWithAnUnfinishedUpdate_isAnUnfinishedUpdate() throws {
        let storeURL = try makeStore()
        // The stamp the build before the update wrote, which the update's next save replaces.
        var stamped = try storeMetadata(at: storeURL)
        stamped[StoreModelCompatibility.modelOrdinalMetadataKey] = 9
        try NSPersistentStoreCoordinator.setMetadata(
            stamped,
            forPersistentStoreOfType: NSSQLiteStoreType,
            at: storeURL,
            options: [NSSQLitePragmasOption: Self.rollbackJournal]
        )
        let metadata = try storeMetadata(at: storeURL)
        let storeIdentifier = try XCTUnwrap(metadata[NSStoreUUIDKey] as? String)

        func verdict(unfinished: String) -> StoreMigrationPreflight.Verdict {
            StoreMigrationPreflight.verdict(
                forStoreAt: storeURL,
                currentModelVersionHashes: StoreMigrationPreflight.currentModelVersionHashes(),
                currentModelOrdinal: StoreModelCompatibility.currentModelOrdinal(),
                unfinishedUpdate: { $0 == unfinished }
            )
        }

        XCTAssertEqual(verdict(unfinished: storeIdentifier), .unfinishedUpdate(storeOrdinal: 9, storeIdentifier: storeIdentifier))
        XCTAssertEqual(verdict(unfinished: UUID().uuidString), .compatible(storeIdentifier: storeIdentifier))
        XCTAssertTrue(currentModel.isConfiguration(withName: nil, compatibleWithStoreMetadata: metadata), "Core Data would open it unmigrated")
    }

    // Revert-check: the same hash comparison, answering `.compatible` where the hashes
    // differ. Model 9's first real case: a version-8 store under this build.
    func testVerdict_storeOfModel8_needsMigration_asCoreDataSays() throws {
        let storeURL = try makeStore()
        try stamp(storeAt: storeURL, withBundledVersion: "ESCChatmail 8", ordinal: 8)
        let metadata = try storeMetadata(at: storeURL)

        let verdict = StoreMigrationPreflight.verdict(
            forStoreAt: storeURL,
            currentModelVersionHashes: StoreMigrationPreflight.currentModelVersionHashes(),
            currentModelOrdinal: StoreModelCompatibility.currentModelOrdinal(),
            unfinishedUpdate: { _ in false }
        )

        XCTAssertEqual(verdict, .needsMigration(storeOrdinal: 8, storeIdentifier: metadata[NSStoreUUIDKey] as? String))
        XCTAssertFalse(currentModel.isConfiguration(withName: nil, compatibleWithStoreMetadata: metadata))
    }

    // Revert-check: the `.writtenByNewerModel` arm of
    // `StoreMigrationPreflight.verdict(forStoreMetadata:…)` (answer `.needsMigration`
    // there).
    func testVerdict_storeStampedByANewerModel_isNewer() throws {
        let ownOrdinal = try XCTUnwrap(StoreModelCompatibility.currentModelOrdinal())
        var hashes = try XCTUnwrap(StoreMigrationPreflight.currentModelVersionHashes())
        hashes["EntityFromANewerBuild"] = Data(repeating: 7, count: 32)

        let verdict = StoreMigrationPreflight.verdict(
            forStoreMetadata: [
                NSStoreModelVersionHashesKey: hashes,
                NSStoreUUIDKey: "store",
                StoreModelCompatibility.modelOrdinalMetadataKey: ownOrdinal + 1
            ],
            currentModelVersionHashes: StoreMigrationPreflight.currentModelVersionHashes(),
            currentModelOrdinal: ownOrdinal
        )

        XCTAssertEqual(verdict, .newer(storeOrdinal: ownOrdinal + 1, storeIdentifier: "store"))
    }

    /// A store whose hashes match no bundled model and that no build stamped (the first
    /// model was edited in place while it shipped) is a store to migrate, never a newer
    /// one, whose notice would ask for an update that does not exist.
    ///
    /// Revert-check: deciding "newer" from hashes that match no bundled version.
    func testVerdict_unknownHashesWithNoStamp_needsMigration_neverNewer() throws {
        var hashes = try XCTUnwrap(StoreMigrationPreflight.currentModelVersionHashes())
        hashes["EntityOfAnEditedFirstModel"] = Data(repeating: 3, count: 32)

        let verdict = StoreMigrationPreflight.verdict(
            forStoreMetadata: [NSStoreModelVersionHashesKey: hashes, NSStoreUUIDKey: "store"],
            currentModelVersionHashes: StoreMigrationPreflight.currentModelVersionHashes(),
            currentModelOrdinal: StoreModelCompatibility.currentModelOrdinal()
        )

        XCTAssertEqual(verdict, .needsMigration(storeOrdinal: nil, storeIdentifier: "store"))
    }

    /// The hashes decide compatibility, whatever the stamp says: a store this model opens
    /// without migrating is compatible even if a newer build once stamped it.
    ///
    /// Revert-check: asking the stamp before the hashes in
    /// `StoreMigrationPreflight.verdict(forStoreMetadata:…)`.
    func testVerdict_thisModelsHashesWithANewerStamp_isCompatible() throws {
        let ownOrdinal = try XCTUnwrap(StoreModelCompatibility.currentModelOrdinal())

        let verdict = StoreMigrationPreflight.verdict(
            forStoreMetadata: [
                NSStoreModelVersionHashesKey: try XCTUnwrap(StoreMigrationPreflight.currentModelVersionHashes()),
                StoreModelCompatibility.modelOrdinalMetadataKey: ownOrdinal + 1
            ],
            currentModelVersionHashes: StoreMigrationPreflight.currentModelVersionHashes(),
            currentModelOrdinal: ownOrdinal
        )

        XCTAssertEqual(verdict, .compatible(storeIdentifier: nil))
    }

    // Revert-check: the `fileExists` guard in
    // `StoreMigrationPreflight.verdict(forStoreAt:…)` (a missing store then reads as
    // `.unreadable`, and a fresh install's first background task would decline).
    func testVerdict_noFileAtTheURL_isNoStore() {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("StoreMigrationPreflightTests-\(UUID().uuidString)")
            .appendingPathComponent("ESCChatmail.sqlite")

        XCTAssertEqual(
            StoreMigrationPreflight.verdict(
                forStoreAt: missing,
                currentModelVersionHashes: StoreMigrationPreflight.currentModelVersionHashes(),
                currentModelOrdinal: StoreModelCompatibility.currentModelOrdinal(),
                unfinishedUpdate: { _ in false }
            ),
            .noStore
        )
    }

    func testVerdict_fileThatIsNotAStore_isUnreadable() throws {
        let directory = try makeDirectory()
        let storeURL = directory.appendingPathComponent("ESCChatmail.sqlite")
        try Data("not a database".utf8).write(to: storeURL)

        XCTAssertEqual(
            StoreMigrationPreflight.verdict(
                forStoreAt: storeURL,
                currentModelVersionHashes: StoreMigrationPreflight.currentModelVersionHashes(),
                currentModelOrdinal: StoreModelCompatibility.currentModelOrdinal(),
                unfinishedUpdate: { _ in false }
            ),
            .unreadable
        )
    }

    // Revert-check: the `guard let currentModelVersionHashes` in
    // `StoreMigrationPreflight.verdict(forStoreMetadata:…)`, replaced by `?? [:]`: the
    // store then reads as needing a migration, a guess made where this build's own model
    // could not be read.
    func testVerdict_thisBuildsHashesUnreadable_isUnreadable_neverCompatible() throws {
        let storeURL = try makeStore()

        XCTAssertEqual(
            StoreMigrationPreflight.verdict(
                forStoreAt: storeURL,
                currentModelVersionHashes: nil,
                currentModelOrdinal: StoreModelCompatibility.currentModelOrdinal(),
                unfinishedUpdate: { _ in false }
            ),
            .unreadable
        )
    }

    /// Production's stores are in WAL mode, and a process killed before a checkpoint leaves the
    /// store's last metadata in its `-wal` alone: the header read the preflight makes sees it
    /// there, as the next load would, and the preflight answers for that store. The fixture's
    /// last save writes a key of the test's own and a newer ordinal stamp, which the main file
    /// on its own does not hold. (A save writes the model's own entity hashes over any others,
    /// measured: so a log holding another model's hashes is what only a migration that was not
    /// checkpointed would leave, which a test cannot make here.)
    ///
    /// HONEST SCOPE: this is Core Data's header read, which no line of the preflight owns; it
    /// would fail if the preflight read the main file on its own (a raw SQLite read of
    /// `Z_METADATA` with the log left out, say), which is what the main file alone answers.
    func testVerdict_metadataOnlyInTheWriteAheadLog_isRead() throws {
        let ownOrdinal = try XCTUnwrap(StoreModelCompatibility.currentModelOrdinal())
        let (copyURL, storeIdentifier, container) = try makeUncheckpointedWALCopy(lastSaveStampsANewerModel: true)
        defer { removeStores(from: container) }
        let mainFileAlone = try makeDirectory().appendingPathComponent("ESCChatmail.sqlite")
        try FileManager.default.copyItem(at: copyURL, to: mainFileAlone)
        let read = { (url: URL) in
            try NSPersistentStoreCoordinator.metadataForPersistentStore(ofType: NSSQLiteStoreType, at: url, options: nil)
        }

        XCTAssertNil(try read(mainFileAlone)[Self.walOnlyMetadataKey], "The fixture's last metadata must be in its -wal only")
        XCTAssertEqual(try read(copyURL)[Self.walOnlyMetadataKey] as? String, "in the log")
        XCTAssertEqual((try read(copyURL)[StoreModelCompatibility.modelOrdinalMetadataKey] as? NSNumber)?.intValue, ownOrdinal + 1)
        XCTAssertEqual(
            StoreMigrationPreflight.verdict(
                forStoreAt: copyURL,
                currentModelVersionHashes: StoreMigrationPreflight.currentModelVersionHashes(),
                currentModelOrdinal: ownOrdinal,
                unfinishedUpdate: { _ in false }
            ),
            .compatible(storeIdentifier: storeIdentifier)
        )
    }

    /// The preflight reads the header only: the store is not opened, so the main file and the
    /// `-wal` a killed process left are as they were. The `-shm` is rewritten by the read
    /// (measured, iOS 27.0 simulator): it is SQLite's shared-memory index of the log, which any
    /// open of a store with a log rebuilds, and it holds no data.
    ///
    /// HONEST SCOPE: Core Data's header read again; it fails if the preflight opened the store
    /// (a coordinator's add), which checkpoints the log into the main file.
    func testVerdict_leavesTheStoreAsItWas() throws {
        let (copyURL, _, container) = try makeUncheckpointedWALCopy()
        defer { removeStores(from: container) }
        let before = try storeFiles(of: copyURL)
        XCTAssertEqual(Set(before.keys), ["ESCChatmail.sqlite", "ESCChatmail.sqlite-wal", "ESCChatmail.sqlite-shm"])
        XCTAssertGreaterThan(before["ESCChatmail.sqlite-wal"]?.count ?? 0, 0)

        _ = StoreMigrationPreflight.verdict(
            forStoreAt: copyURL,
            currentModelVersionHashes: StoreMigrationPreflight.currentModelVersionHashes(),
            currentModelOrdinal: StoreModelCompatibility.currentModelOrdinal(),
            unfinishedUpdate: { _ in false }
        )

        let after = try storeFiles(of: copyURL)
        XCTAssertEqual(after["ESCChatmail.sqlite"], before["ESCChatmail.sqlite"], "The main file changed")
        XCTAssertEqual(after["ESCChatmail.sqlite-wal"], before["ESCChatmail.sqlite-wal"], "The log changed")
        XCTAssertEqual(Set(after.keys), Set(before.keys))
    }

    // MARK: - Helpers

    private var currentModel: NSManagedObjectModel {
        CoreDataStack.shared.persistentContainer.managedObjectModel
    }

    private static let rollbackJournal = ["journal_mode": "DELETE"] as NSDictionary
    private static let walOnlyMetadataKey = "StoreMigrationPreflightTests.walOnly"

    /// A store on this model in WAL mode with one save, and a copy of its three files taken
    /// while it is still open, before any checkpoint: what a process killed then leaves. The
    /// container stays open (the caller removes its store), and the copy is never opened.
    private func makeUncheckpointedWALCopy(
        lastSaveStampsANewerModel: Bool = false
    ) throws -> (copy: URL, storeIdentifier: String, container: NSPersistentContainer) {
        let liveURL = try makeDirectory().appendingPathComponent("ESCChatmail.sqlite")
        let container = TestCoreDataStack.makeUnloadedSQLiteContainer(storeURL: liveURL)
        var loadError: Error?
        container.loadPersistentStores { _, error in loadError = error }
        if let loadError { throw loadError }
        let context = container.newBackgroundContext()
        try context.performAndWait {
            let label = NSEntityDescription.insertNewObject(forEntityName: "Label", into: context)
            label.setValue("label-0", forKey: "id")
            label.setValue("Label 0", forKey: "name")
            try context.save()
        }
        let coordinator = container.persistentStoreCoordinator
        let store = try XCTUnwrap(coordinator.persistentStores.first)
        let storeIdentifier = try XCTUnwrap(coordinator.metadata(for: store)[NSStoreUUIDKey] as? String)
        if lastSaveStampsANewerModel {
            // Written with the next save, which goes to the log: the store's creation was
            // already checkpointed into the main file.
            var metadata = coordinator.metadata(for: store)
            metadata[StoreModelCompatibility.modelOrdinalMetadataKey] = try XCTUnwrap(StoreModelCompatibility.currentModelOrdinal()) + 1
            metadata[Self.walOnlyMetadataKey] = "in the log"
            coordinator.setMetadata(metadata, for: store)
            try context.performAndWait {
                let label = NSEntityDescription.insertNewObject(forEntityName: "Label", into: context)
                label.setValue("label-1", forKey: "id")
                label.setValue("Label 1", forKey: "name")
                try context.save()
            }
        }
        let copyDirectory = try makeDirectory()
        for suffix in ["", "-wal", "-shm"] {
            try FileManager.default.copyItem(
                at: URL(fileURLWithPath: liveURL.path + suffix),
                to: copyDirectory.appendingPathComponent("ESCChatmail.sqlite" + suffix)
            )
        }
        return (copyDirectory.appendingPathComponent("ESCChatmail.sqlite"), storeIdentifier, container)
    }

    private func removeStores(from container: NSPersistentContainer) {
        for store in container.persistentStoreCoordinator.persistentStores {
            try? container.persistentStoreCoordinator.remove(store)
        }
    }

    /// Each file in the store's directory, by name, with its bytes.
    private func storeFiles(of storeURL: URL) throws -> [String: Data] {
        let directory = storeURL.deletingLastPathComponent()
        var files: [String: Data] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
            files[name] = try Data(contentsOf: directory.appendingPathComponent(name))
        }
        return files
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("StoreMigrationPreflightTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directoriesToRemove.append(directory)
        return directory
    }

    /// An empty store on this build's model, written with a rollback journal so that its
    /// header is in the database file itself, and closed.
    private func makeStore() throws -> URL {
        let storeURL = try makeDirectory().appendingPathComponent("ESCChatmail.sqlite")
        let seed = TestCoreDataStack.makeUnloadedSQLiteContainer(storeURL: storeURL)
        seed.persistentStoreDescriptions[0].setOption(Self.rollbackJournal, forKey: NSSQLitePragmasOption)
        var loadError: Error?
        seed.loadPersistentStores { _, error in loadError = error }
        if let loadError { throw loadError }
        for store in seed.persistentStoreCoordinator.persistentStores {
            try seed.persistentStoreCoordinator.remove(store)
        }
        return storeURL
    }

    private func storeMetadata(at storeURL: URL) throws -> [String: Any] {
        try NSPersistentStoreCoordinator.metadataForPersistentStore(
            ofType: NSSQLiteStoreType,
            at: storeURL,
            options: [NSSQLitePragmasOption: Self.rollbackJournal]
        )
    }

    /// Stamps the header with a bundled version's entity hashes and a model ordinal, as a
    /// build of that version would have left it.
    private func stamp(storeAt storeURL: URL, withBundledVersion versionName: String, ordinal: Int) throws {
        let options: [AnyHashable: Any] = [NSSQLitePragmasOption: Self.rollbackJournal]
        var metadata = try storeMetadata(at: storeURL)
        metadata[NSStoreModelVersionHashesKey] = try XCTUnwrap(Self.bundledVersionHashes()?[versionName], versionName)
        metadata[StoreModelCompatibility.modelOrdinalMetadataKey] = ordinal
        try NSPersistentStoreCoordinator.setMetadata(
            metadata,
            forPersistentStoreOfType: NSSQLiteStoreType,
            at: storeURL,
            options: options
        )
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
