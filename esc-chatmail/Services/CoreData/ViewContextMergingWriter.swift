import CoreData
import Foundation

/// Writes through a fresh private context of the view context's store, off the main actor, and
/// merges the save into the view context before returning (architecture review 2026-11,
/// concurrency-model#3 step 3, Part B).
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
/// - The save is merged into the view context synchronously, on the main actor, before the
///   write returns (`mergeChanges(fromContextDidSave:)`, as the stack's automatic merge does), so
///   a reader in the caller's next statement finds the rows there with their permanent IDs, as
///   after a view-context save. In the app the automatic merge merges the same save again later,
///   which changes nothing.
/// - A write that throws saves nothing and leaves nothing in the view context.
@MainActor
struct ViewContextMergingWriter {
    let viewContext: NSManagedObjectContext

    enum WriteError: Error {
        /// The view context has no store to write to.
        case noStoreCoordinator
    }

    /// Runs `body` on a fresh private context of the view context's store, saves it if it
    /// changed anything, merges the save into the view context, and answers `body`'s value.
    func write<Value: Sendable>(
        _ body: @escaping @Sendable (NSManagedObjectContext) throws -> Value
    ) async throws -> Value {
        guard let coordinator = viewContext.persistentStoreCoordinator else {
            throw WriteError.noStoreCoordinator
        }
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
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
                    save.notification = notification
                }
                defer { NotificationCenter.default.removeObserver(observer) }
                try context.save()
                return WriteResult(value: value, save: save)
            } catch {
                context.rollback()
                throw error
            }
        }
        if let notification = result.save?.notification {
            viewContext.mergeChanges(fromContextDidSave: notification)
        }
        viewContext.processPendingChanges()
        return result.value
    }
}

/// A write's value and its save, handed from the writer's queue to the main actor.
private struct WriteResult<Value: Sendable>: Sendable {
    let value: Value
    let save: SaveNotificationBox?
}

/// The writer's did-save notification, set on the writer's queue inside its `save()` and read
/// on the main actor only after `perform` has returned, which orders the two. Its user info holds
/// the writer's objects, which only `mergeChanges(fromContextDidSave:)` reads, on the view
/// context's queue, as Core Data's cross-context merge is meant to be used.
private final class SaveNotificationBox: @unchecked Sendable {
    var notification: Notification?
}
