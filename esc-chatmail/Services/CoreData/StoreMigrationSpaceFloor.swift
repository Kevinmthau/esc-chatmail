import Foundation

/// The free space a migration of the store is started with (architecture review 2026-11,
/// coredata-stack#3 step 5): the store's `.sqlite` and `-wal` bytes, plus
/// `StoreVolumeFreeSpace.lowStorageThresholdBytes` (200 MB), the floor downloads and sync
/// already keep.
///
/// A migration that copies a table writes up to a copy of it through the write-ahead log
/// before it checkpoints, so the store's own size is room it may need. Model 9's copies only
/// `ZPERSON` and rewrites `ZATTACHMENT`'s default column, so this is generous for it, on
/// purpose: a migration that runs out of space part-way has spent its time for nothing, and
/// the next attempt runs it again. Below the floor the foreground starts no migration and
/// asks for space (`AppLoadingPolicy`'s `insufficientStorageForUpdate`); the launch loop's
/// retries read the space again, which starts nothing.
///
/// A reading that fails admits the migration, as the download floor does: an out-of-space
/// migration error already keeps the store (`CoreDataErrorClassifier`), so the worst case is
/// what happened before the floor.
enum StoreMigrationSpaceFloor {
    static func requiredBytes(storeFileBytes: Int64, writeAheadLogBytes: Int64) -> Int64 {
        max(storeFileBytes, 0) + max(writeAheadLogBytes, 0) + StoreVolumeFreeSpace.lowStorageThresholdBytes
    }

    /// The floor for the store at `storeURL`; a file whose size cannot be read counts as 0.
    static func requiredBytes(forStoreAt storeURL: URL, fileManager: FileManager = .default) -> Int64 {
        let walURL = URL(fileURLWithPath: storeURL.path + "-wal")
        return requiredBytes(
            storeFileBytes: fileSize(at: storeURL, fileManager: fileManager),
            writeAheadLogBytes: fileSize(at: walURL, fileManager: fileManager)
        )
    }

    /// Whether a migration may start with `availableBytes` free. An unknown reading admits.
    static func admits(availableBytes: Int64?, requiredBytes: Int64) -> Bool {
        guard let availableBytes else { return true }
        return availableBytes >= requiredBytes
    }

    private static func fileSize(at url: URL, fileManager: FileManager) -> Int64 {
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else {
            return 0
        }
        return size.int64Value
    }
}
