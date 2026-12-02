import Foundation
import CoreData
@testable import esc_chatmail

/// A sync context on a test store whose save fails where it carries a staged
/// Account cursor (an `Account` whose `historyId` it changed), and saves for
/// real otherwise: a run's page and flush saves land, and its final save, the
/// only one that stages the cursor, fails. Every save is counted. For the
/// suites that pin what a failed final save commits (`SyncRunCommit`) on a run
/// with earlier saves, where a count-scripted `ScriptedSaveContext` would have
/// to know how many came first.
final class CursorSaveFailingContext: NSManagedObjectContext, @unchecked Sendable {
    private let lock = NSLock()
    private var _saveAttempts = 0
    private var _failedSaves = 0

    init(coordinator: NSPersistentStoreCoordinator) {
        super.init(concurrencyType: .privateQueueConcurrencyType)
        persistentStoreCoordinator = coordinator
        mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
    }

    required init?(coder: NSCoder) {
        fatalError("not supported in tests")
    }

    var saveAttempts: Int {
        lock.lock()
        defer { lock.unlock() }
        return _saveAttempts
    }

    /// The saves refused for carrying a staged cursor.
    var failedSaves: Int {
        lock.lock()
        defer { lock.unlock() }
        return _failedSaves
    }

    override func save() throws {
        let carriesCursor = insertedObjects.union(updatedObjects).contains { object in
            (object as? Account)?.changedValues().keys.contains("historyId") == true
        }
        lock.lock()
        _saveAttempts += 1
        if carriesCursor {
            _failedSaves += 1
        }
        lock.unlock()
        if carriesCursor {
            throw NSError(domain: NSCocoaErrorDomain, code: NSManagedObjectContextLockingError)
        }
        try super.save()
    }
}
