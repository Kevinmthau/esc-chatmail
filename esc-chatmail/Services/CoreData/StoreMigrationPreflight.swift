import CoreData
import Foundation

/// Tells, before the store is opened, whether opening it would migrate it (architecture
/// review 2026-11, coredata-stack#3 step 5, startup-lifecycle#4).
///
/// Reads only the store's header (`NSPersistentStoreCoordinator.metadataForPersistentStore`)
/// and this build's compiled model's `VersionInfo.plist`: it loads no model, creates no
/// container and starts no load. A second live `NSManagedObjectModel` in the process makes
/// `+[NSManagedObject entity]` ambiguous (`StoreModelCompatibility.currentModelOrdinal`
/// reads the same plist for the same reason), so the current model's entity hashes are the
/// plist's `NSManagedObjectModel_VersionHashes` for its current version, and a store whose
/// `NSStoreModelVersionHashes` are exactly those is what Core Data opens without migrating.
/// `StoreMigrationPreflightTests` checks the two answers agree with
/// `isConfiguration(withName:compatibleWithStoreMetadata:)` on stores of models 8 and 9.
///
/// "Newer" comes from the model ordinal the store was stamped with
/// (`StoreModelCompatibility.verdict(forStoreMetadata:currentModelOrdinal:)`) and never from
/// hashes that match no bundled model: the first model was edited in place while it shipped,
/// so a store an old build wrote matches none, and is a store to migrate, not a newer one.
enum StoreMigrationPreflight {
    enum Verdict: Equatable, Sendable {
        /// No file at the store's URL. A fact, not a failed read: the load makes a new store,
        /// with nothing to migrate.
        case noStore
        /// Opening the store migrates nothing.
        case compatible(storeIdentifier: String?)
        /// Opening the store migrates it. The ordinal is the store's stamp, nil for a store
        /// written before the stamp existed.
        case needsMigration(storeOrdinal: Int?, storeIdentifier: String?)
        /// The store's stamp names a model newer than this build's.
        case newer(storeOrdinal: Int, storeIdentifier: String?)
        /// The header or this build's model hashes could not be read. Never taken as
        /// compatible.
        case unreadable

        /// The store's `NSStoreUUIDKey`, where the header named one.
        var storeIdentifier: String? {
            switch self {
            case .compatible(let storeIdentifier), .needsMigration(_, let storeIdentifier), .newer(_, let storeIdentifier):
                return storeIdentifier
            case .noStore, .unreadable:
                return nil
            }
        }
    }

    /// The current model version's entity hashes, from the compiled model's
    /// `VersionInfo.plist`, or nil when they cannot be read.
    static func currentModelVersionHashes(in bundle: Bundle = .main) -> [String: Data]? {
        guard let modelURL = bundle.url(forResource: StoreModelCompatibility.modelName, withExtension: "momd"),
              let data = try? Data(contentsOf: modelURL.appendingPathComponent("VersionInfo.plist")),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let currentName = plist["NSManagedObjectModel_CurrentVersionName"] as? String,
              let versions = plist["NSManagedObjectModel_VersionHashes"] as? [String: Any],
              let hashes = versions[currentName] as? [String: Data],
              !hashes.isEmpty else {
            return nil
        }
        return hashes
    }

    static func verdict(
        forStoreMetadata metadata: [String: Any],
        currentModelVersionHashes: [String: Data]?,
        currentModelOrdinal: Int?
    ) -> Verdict {
        guard let currentModelVersionHashes else { return .unreadable }
        let storeIdentifier = metadata[NSStoreUUIDKey] as? String
        if let storeHashes = metadata[NSStoreModelVersionHashesKey] as? [String: Data],
           storeHashes == currentModelVersionHashes {
            return .compatible(storeIdentifier: storeIdentifier)
        }
        switch StoreModelCompatibility.verdict(forStoreMetadata: metadata, currentModelOrdinal: currentModelOrdinal) {
        case .writtenByNewerModel(let storeOrdinal):
            return .newer(storeOrdinal: storeOrdinal, storeIdentifier: storeIdentifier)
        case .notNewer, .unreadable:
            return .needsMigration(
                storeOrdinal: (metadata[StoreModelCompatibility.modelOrdinalMetadataKey] as? NSNumber)?.intValue,
                storeIdentifier: storeIdentifier
            )
        }
    }

    static func verdict(
        forStoreAt storeURL: URL,
        currentModelVersionHashes: [String: Data]?,
        currentModelOrdinal: Int?,
        fileManager: FileManager = .default
    ) -> Verdict {
        guard fileManager.fileExists(atPath: storeURL.path) else { return .noStore }
        do {
            let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(
                ofType: NSSQLiteStoreType,
                at: storeURL,
                options: nil
            )
            return verdict(
                forStoreMetadata: metadata,
                currentModelVersionHashes: currentModelVersionHashes,
                currentModelOrdinal: currentModelOrdinal
            )
        } catch {
            Log.warning("Could not read the store's metadata before opening it: \(Log.redact(error: error))", category: .coreData)
            return .unreadable
        }
    }
}
