import Foundation
import CoreData

/// Moves the system labels a store from before model 10 holds as `Label`
/// rows joined to their messages onto the messages' flags (`SystemLabel`),
/// then removes those rows and, with them, every join row they had
/// (architecture review 2026-11, sync-persist-path#1, data-model#3).
///
/// It runs inside the store's load, once the store has attached and before
/// the load is reported (`CoreDataStack`), so nothing reads or writes the
/// store before it has finished. That is what makes it safe: model 10's
/// writers set flags and never touch a system join, and a flag set from a
/// join that a writer had since made stale would bring an archived message
/// back to the inbox. A lightweight migration cannot set the flags (it
/// computes nothing from a relationship), and a batch update cannot select by
/// one ("keypaths (joins) not supported in batch update statements", an
/// uncaught exception), so the messages of each label are read as object IDs
/// and updated by ID.
///
/// Four things hold it, and each fails silently when broken.
/// - Every step can be run again. A flag is set only where the join names
///   the label and the flag is still NO, and only to YES, so a load killed
///   part-way resumes where it stopped, and a store already converted, or
///   made by model 10, has no system `Label` row and does nothing
///   (`LabelPersister.saveLabels` stores none).
/// - The rows go last, in one batch delete, whose trigger removes their join
///   rows (`DELETE FROM Z_7MESSAGES WHERE Z_7LABELS = OLD.Z_PK`, measured on
///   the S2 store: 277,080 join rows went, the user label's 300 stayed, and
///   none was left naming a deleted row). Deleted before the flags were set,
///   the stored mailbox state would be lost.
/// - UNREAD sets nothing: `isUnread` is its flag and was always written
///   beside the join, which mark-read never removed, so the join is the
///   stale one. IMPORTANT, CHAT and the categories set nothing either:
///   nothing reads them from the store.
/// - It runs only on a SQLite store, which batch requests need. An in-memory
///   store is always new, so it has nothing to convert. A store the load
///   reported and the coordinator does not hold is a failure, never a store
///   with nothing to convert: answered empty, the load would attach a store
///   still on the joins.
/// - The store is named in the update record (`StoreUpdateRecord`, through
///   `beforeConverting`) before the first flag is set. The migration has
///   already committed model 10's header, so without the record a kill from
///   here on leaves a store every launch reads as compatible, and the rest of
///   the conversion runs with none of the update's guards.
///
/// Measured on a v9 S2 store (120,000 messages, 97,031 in INBOX, 277,080 label
/// join rows), migrated and converted as the load does it (throwaway probe,
/// iOS 27.0 simulator on an M5 Pro Mac, 2026-11-29). The migration is six
/// `ALTER TABLE ZMESSAGE ADD COLUMN`s and nothing else: 0.16 to 0.20 s (1.2 s
/// on a cold first copy). The conversion took 6.8 to 7.4 s with the seed's
/// 240-character bodies (141 MB) and 15 to 24 s with 3,500-character bodies
/// (564 MB, a real mailbox's size): setting a flag rewrites the whole row,
/// whose body is inline in it, and INBOX's are most of the rows (reading its
/// IDs took 0.5 s, the batch delete 2.3 s). It is redone from where it stopped
/// if the process is killed. Nothing was timed on a device.
enum SystemLabelFlagConversion {
    /// How many IDs one batch update names.
    static let updateChunkSize = 10_000

    struct Outcome: Equatable, Sendable {
        /// The messages whose flag this run set, by label.
        var flaggedMessageCounts: [SystemLabel: Int] = [:]
        /// The system `Label` rows removed, and their join rows with them.
        var removedLabelRowCount = 0

        var convertedAnything: Bool {
            removedLabelRowCount > 0 || flaggedMessageCounts.values.contains { $0 > 0 }
        }
    }

    /// Converts the store at `storeURL` in `coordinator` if it still holds a
    /// system `Label` row. Call before anything else uses the store; it
    /// blocks the calling thread. Throws when the coordinator does not hold
    /// the store, or a read or a batch request failed, after which the store
    /// is part converted and the next run finishes it.
    ///
    /// - Parameter beforeConverting: Called with the store's identifier
    ///   (`NSStoreUUIDKey`) once there is something to convert, before
    ///   anything is changed.
    static func convertIfNeeded(
        storeAt storeURL: URL?,
        in coordinator: NSPersistentStoreCoordinator,
        beforeConverting: (String?) -> Void = { _ in }
    ) throws -> Outcome {
        guard let storeURL, let store = coordinator.persistentStore(for: storeURL) else {
            throw CoreDataError.storeNotAttached
        }
        guard store.type == NSSQLiteStoreType else { return Outcome() }
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        context.undoManager = nil

        return try context.performAndWait {
            try CoreDataStack.requireAttachedStore(in: context)
            let systemRows = NSFetchRequest<NSManagedObjectID>(entityName: "Label")
            systemRows.predicate = NSPredicate(format: "id IN %@", SystemLabel.reservedIDs)
            systemRows.resultType = .managedObjectIDResultType
            systemRows.affectedStores = [store]
            guard try !context.fetch(systemRows).isEmpty else {
                return Outcome()
            }
            beforeConverting(store.identifier)

            var outcome = Outcome()
            for label in SystemLabel.allCases {
                outcome.flaggedMessageCounts[label] = try setFlag(label, store: store, in: context)
            }

            let rows = NSFetchRequest<NSFetchRequestResult>(entityName: "Label")
            rows.predicate = NSPredicate(format: "id IN %@", SystemLabel.reservedIDs)
            rows.affectedStores = [store]
            let delete = NSBatchDeleteRequest(fetchRequest: rows)
            delete.resultType = .resultTypeCount
            delete.affectedStores = [store]
            let result = try context.execute(delete) as? NSBatchDeleteResult
            outcome.removedLabelRowCount = (result?.result as? Int) ?? 0
            return outcome
        }
    }

    /// Sets `label`'s flag on every message the join names and whose flag is
    /// still NO. Returns how many it set. Call on `context`'s queue.
    private static func setFlag(
        _ label: SystemLabel,
        store: NSPersistentStore,
        in context: NSManagedObjectContext
    ) throws -> Int {
        let members = NSFetchRequest<NSManagedObjectID>(entityName: "Message")
        members.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            NSPredicate(format: "ANY labels.id == %@", label.rawValue),
            label.predicate(present: false)
        ])
        members.resultType = .managedObjectIDResultType
        members.affectedStores = [store]
        let ids = try context.fetch(members)

        var updated = 0
        var start = ids.startIndex
        while start < ids.endIndex {
            let end = min(start + updateChunkSize, ids.endIndex)
            let update = NSBatchUpdateRequest(entityName: "Message")
            update.predicate = NSPredicate(format: "self IN %@", Array(ids[start..<end]))
            update.propertiesToUpdate = [label.attributeName: true]
            update.resultType = .updatedObjectsCountResultType
            update.affectedStores = [store]
            let result = try context.execute(update) as? NSBatchUpdateResult
            updated += (result?.result as? Int) ?? 0
            start = end
        }
        return updated
    }
}
