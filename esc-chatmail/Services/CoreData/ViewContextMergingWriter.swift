import CoreData
import Foundation

/// Writes through a fresh private context of the view context's store, off the main actor, and
/// has the save merged into the view context exactly once before returning (architecture review
/// 2026-11, concurrency-model#3 step 3, Part B).
///
/// Why: a main-actor save that lands while another context holds the store's write transaction
/// waits for that transaction. Beside a 20,000-message commit (an Archive of the largest
/// conversation of the S2 store) an optimistic send's save blocked the main thread for up to
/// 1.3 s, where reads beside the same commit took at most 2 ms (measured on the iOS 27.0
/// simulator; `GmailSendService+OffMainOptimisticGraph.swift` has the numbers).
///
/// Three things it keeps:
/// - Each write gets a context of its own, made for it and dropped after it, so the writer never
///   holds a registered row another context has changed since.
/// - The save reaches the view context once, before the write returns, so a reader in the
///   caller's next statement finds the rows there with their permanent IDs, as after a
///   view-context save, and the view context's observers hear of it once. Where the view context
///   merges automatically (the app's: `CoreDataStack`), that merge is the one: the stack enqueues
///   it on the view context's queue while the save runs, and it had landed before the write's
///   continuation ran in every probe (sixty saves each on the in-memory and the SQLite store,
///   iOS 27.0 simulator); where it has not, an empty block enqueued after the save runs after it.
///   Only where the view context does not merge by itself, or its merge has still not landed, does
///   the writer merge the save itself (`mergeChanges(fromContextDidSave:)`). Until 2026-11-30 it
///   always merged, so in the app each send's insert reached the view context twice: an open chat
///   counted the message twice and gave up its tail append for a full reload (Part B's review).
///   Whether a merge landed is read from the view context's did-merge notifications, which list
///   every row a merge carried, inserted, updated or deleted, registered or not.
/// - A write that throws saves nothing and leaves nothing in the view context.
///
/// HONEST SCOPE: no test reaches the fallback, where the view context merges by itself and its
/// merge has not landed after the enqueued block (`mergeOnce`'s warning): no probe made it
/// happen, and nothing in a test can hold back Core Data's automatic merge.
@MainActor
struct ViewContextMergingWriter {
    let viewContext: NSManagedObjectContext

    enum WriteError: Error {
        /// The view context has no store to write to.
        case noStoreCoordinator
    }

    /// Runs `body` on a fresh private context of the view context's store, saves it if it
    /// changed anything, sees the save merged into the view context once, and answers `body`'s
    /// value.
    func write<Value: Sendable>(
        _ body: @escaping @Sendable (NSManagedObjectContext) throws -> Value
    ) async throws -> Value {
        guard let coordinator = viewContext.persistentStoreCoordinator else {
            throw WriteError.noStoreCoordinator
        }
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        // Listening before the save: the automatic merge can land before this method runs again.
        let merges = MergedObjectIDRecorder(viewContext: viewContext)
        defer { merges.stop() }
        let result = try await context.perform { () throws -> WriteResult<Value> in
            do {
                let value = try body(context)
                guard context.hasChanges else {
                    return WriteResult(value: value, save: nil)
                }
                let save = SaveNotificationBox()
                let observer = NotificationCenter.default.addObserver(
                    forName: .NSManagedObjectContextDidSave,
                    object: context,
                    queue: nil
                ) { notification in
                    save.record(notification)
                }
                defer { NotificationCenter.default.removeObserver(observer) }
                try context.save()
                return WriteResult(value: value, save: save)
            } catch {
                context.rollback()
                throw error
            }
        }
        if let save = result.save, let notification = save.notification {
            await mergeOnce(notification, savedObjectIDs: save.objectIDs, merges: merges)
        }
        viewContext.processPendingChanges()
        return result.value
    }

    private func mergeOnce(
        _ notification: Notification,
        savedObjectIDs: Set<NSManagedObjectID>,
        merges: MergedObjectIDRecorder
    ) async {
        let mergesAutomatically = viewContext.automaticallyMergesChangesFromParent
        if mergesAutomatically, !merges.hasMerged(savedObjectIDs) {
            await viewContext.perform(schedule: .enqueued) {}
        }
        guard !merges.hasMerged(savedObjectIDs) else { return }
        if mergesAutomatically {
            // Merged here, the save reaches the view context now; should the automatic merge
            // still land later, its observers hear of the same rows twice.
            Log.warning(
                "View-context writer: the automatic merge had not landed after the save; merging it here (rows=\(savedObjectIDs.count))",
                category: .coreData
            )
        }
        viewContext.mergeChanges(fromContextDidSave: notification)
    }
}

/// A write's value and its save, handed from the writer's queue to the main actor.
private struct WriteResult<Value: Sendable>: Sendable {
    let value: Value
    let save: SaveNotificationBox?
}

/// The writer's did-save notification and the IDs of every row it saved, set on the writer's
/// queue inside its `save()` and read on the main actor only after `perform` has returned, which
/// orders the two. Its user info holds the writer's objects, which only
/// `mergeChanges(fromContextDidSave:)` reads, on the view context's queue, as Core Data's
/// cross-context merge is meant to be used; the IDs are read off them where they were posted.
private final class SaveNotificationBox: @unchecked Sendable {
    private(set) var notification: Notification?
    private(set) var objectIDs: Set<NSManagedObjectID> = []

    func record(_ notification: Notification) {
        self.notification = notification
        for key in [NSInsertedObjectsKey, NSUpdatedObjectsKey, NSDeletedObjectsKey] {
            let objects = notification.userInfo?[key] as? Set<NSManagedObject> ?? []
            objectIDs.formUnion(objects.map(\.objectID))
        }
    }
}

/// The IDs of every row merged into the view context while it listens, from the view context's
/// did-merge notifications, which Core Data posts after its automatic merges and after
/// `mergeChanges(fromContextDidSave:)` alike. The lock guards `merged`: the notification is
/// posted on the view context's queue.
private final class MergedObjectIDRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var merged: Set<NSManagedObjectID> = []
    private var token: NSObjectProtocol?

    init(viewContext: NSManagedObjectContext) {
        token = NotificationCenter.default.addObserver(
            forName: NSManagedObjectContext.didMergeChangesObjectIDsNotification,
            object: viewContext,
            queue: nil
        ) { [weak self] notification in
            self?.record(notification)
        }
    }

    func hasMerged(_ objectIDs: Set<NSManagedObjectID>) -> Bool {
        lock.withLock { objectIDs.isSubset(of: merged) }
    }

    func stop() {
        if let token {
            NotificationCenter.default.removeObserver(token)
        }
        token = nil
    }

    private func record(_ notification: Notification) {
        var ids: Set<NSManagedObjectID> = []
        for value in (notification.userInfo ?? [:]).values {
            if let set = value as? Set<NSManagedObjectID> {
                ids.formUnion(set)
            } else if let set = value as? NSSet {
                ids.formUnion(set.compactMap { $0 as? NSManagedObjectID })
            }
        }
        lock.withLock { merged.formUnion(ids) }
    }
}
