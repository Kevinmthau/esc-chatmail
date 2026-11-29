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

    // Revert-check: the hash comparison in
    // `StoreMigrationPreflight.verdict(forStoreMetadata:…)` (answer `.compatible` for any
    // readable store and a version-8 store passes as one).
    func testVerdict_storeOfThisModel_isCompatible_asCoreDataSays() throws {
        let storeURL = try makeStore()
        let metadata = try storeMetadata(at: storeURL)

        let verdict = StoreMigrationPreflight.verdict(
            forStoreAt: storeURL,
            currentModelVersionHashes: StoreMigrationPreflight.currentModelVersionHashes(),
            currentModelOrdinal: StoreModelCompatibility.currentModelOrdinal()
        )

        XCTAssertEqual(verdict, .compatible(storeIdentifier: metadata[NSStoreUUIDKey] as? String))
        XCTAssertNotNil(metadata[NSStoreUUIDKey] as? String)
        XCTAssertTrue(currentModel.isConfiguration(withName: nil, compatibleWithStoreMetadata: metadata))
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
            currentModelOrdinal: StoreModelCompatibility.currentModelOrdinal()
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
                currentModelOrdinal: StoreModelCompatibility.currentModelOrdinal()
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
                currentModelOrdinal: StoreModelCompatibility.currentModelOrdinal()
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
                currentModelOrdinal: StoreModelCompatibility.currentModelOrdinal()
            ),
            .unreadable
        )
    }

    /// The preflight reads the header only: the store is not opened, so its header and
    /// files are as they were.
    func testVerdict_leavesTheStoreAsItWas() throws {
        let storeURL = try makeStore()
        try stamp(storeAt: storeURL, withBundledVersion: "ESCChatmail 8", ordinal: 8)
        let before = try storeMetadata(at: storeURL)
        let filesBefore = try FileManager.default.contentsOfDirectory(atPath: storeURL.deletingLastPathComponent().path).sorted()

        _ = StoreMigrationPreflight.verdict(
            forStoreAt: storeURL,
            currentModelVersionHashes: StoreMigrationPreflight.currentModelVersionHashes(),
            currentModelOrdinal: StoreModelCompatibility.currentModelOrdinal()
        )

        let after = try storeMetadata(at: storeURL)
        XCTAssertEqual(after[NSStoreModelVersionHashesKey] as? [String: Data], before[NSStoreModelVersionHashesKey] as? [String: Data])
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: storeURL.deletingLastPathComponent().path).sorted(),
            filesBefore
        )
    }

    // MARK: - Helpers

    private var currentModel: NSManagedObjectModel {
        CoreDataStack.shared.persistentContainer.managedObjectModel
    }

    private static let rollbackJournal = ["journal_mode": "DELETE"] as NSDictionary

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
