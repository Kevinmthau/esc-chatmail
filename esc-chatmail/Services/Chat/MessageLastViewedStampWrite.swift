import CoreData
import Foundation

/// The one write of `Message.lastViewedAt`: a batch update against the store, under the
/// account-work lease, that stamps the messages a chat or the reader showed. Its reader is
/// step 12's eviction pass, which reads the attribute in a fetch predicate and nothing else
/// (`docs/scalability-review.md`, step 12; `MessageLastViewedStamper` collects the IDs).
///
/// A batch update and not a save, so that a stamp reaches no context. A save on a background
/// context reached the view context through `automaticallyMergesChangesFromParent`, and the
/// transcript re-maps every window row an `objectsDidChange` names as updated, whatever key
/// changed (`VirtualScrollState.handleViewContextChange`): every row the user scrolled past
/// would have been fetched and mapped again on the main actor, and every stamp would have
/// been a didSave for `CacheCoordinator`, the list and the person observers. A batch update
/// posts none of `NSManagedObjectContextObjectsDidChange`, `.NSManagedObjectContextDidSave`
/// and `didSaveObjectIDsNotification`, and nothing in the app consumes persistent history
/// or asks for remote-change notifications, so nothing hears of it
/// (`MessageLastViewedStampObservationTests`, in the default and Mac plans). It is recorded
/// in persistent history like any store write, which `PersistentHistoryPurger` removes
/// with the rest.
///
/// Three things follow, and fail silently if broken. A context's copy of a stamped message
/// keeps the value it had: nothing may read `lastViewedAt` through a context and expect a
/// stamp, only through a fetch's predicate against the store (`MessageLastViewedStampSourceTests`
/// allows the attribute's name in this file and its declaration alone; the eviction pass's
/// candidate fetch is the one other reader to add). The batch update bumps the row's version
/// (`Z_OPT`), so a context that saves a change of a message it read before the stamp meets a
/// conflict, which the stack's merge policy (`NSMergeByPropertyObjectTrumpMergePolicy`, on
/// every context that saves) resolves by property: the context's own changes are written and
/// the stamp is kept, unless that context changed `lastViewedAt` itself, which nothing else
/// does. A context made without that policy fails its save on the conflict (both measured on
/// the iOS 27.0 simulator, `MessageLastViewedStampWriteTests`). And the stamp is only ever on
/// a SQLite store, which the app's is: a batch update is a SQLite store's request.
///
/// At most once a day for one message: the predicate leaves a row whose stamp is less than
/// `restampInterval` old, so showing a message again the same day writes nothing. A stamp is
/// never moved earlier, so a clock set back writes none over a later one; one written with the
/// clock set ahead holds until the clock passes it, which keeps the message from eviction for
/// that long (the safe side). The date is the stamper's, the later of the device's time and
/// Gmail's (`MessageLastViewedStampClock`). HONEST SCOPE, two cases where that is the device's
/// time alone, so a stamp written with the clock behind reads that much older once the clock
/// is put right, and its message can be evicted that much early: before the process has had a
/// response from Gmail, and, in every process, a clock more than
/// `ServerClockEstimate.maximumPlausibleSkew` (30 days) from Gmail's, whose estimate
/// `ServerClockEstimate.record(serverDate:)` refuses.
///
/// The account boundary: the lease is taken for the request the batch captured before it
/// waited, so a batch an account transition overtook writes nothing, and teardown waits for a
/// held lease before it replaces the store. Inside the lease the context's coordinator must
/// have a store (`CoreDataStack.requireAttachedStore`), and only IDs of that store are
/// stamped: an object ID names a row of one store instance, and a sign-out's reset and
/// reload makes a new one, whose rows reuse the old primary keys. Core Data leaves an ID of a
/// removed store out of a batch update by itself (measured on the iOS 27.0 simulator); the
/// filter does not leave that to the runtime.
enum MessageLastViewedStampWrite {
    enum Outcome: Equatable, Sendable {
        /// The update ran; `count` rows took the stamp, those whose stamp was missing or at
        /// least `restampInterval` old.
        case stamped(count: Int)
        /// No lease: the batch captured no request (a transition was under way), or a
        /// transition retired it since. Nothing was written.
        case refused
        /// The context's coordinator has no store attached. Nothing was written.
        case storeNotAttached
        /// The update threw. Each chunk is a transaction of its own, so the chunks before the
        /// failing one stay written.
        case failed
    }

    /// A message keeps its stamp for this long before it is stamped again.
    static let restampInterval: TimeInterval = 86_400

    private static let messageEntityName = "Message"

    /// IDs per update. One transaction of a store write each; a chat scrolled end to end
    /// can name thousands.
    static let chunkSize = 500

    /// Stamps the messages `objectIDs` names with `viewedAt`, in `context` (a background
    /// context of the stack), under a lease taken for `request`. Temporary IDs, IDs of
    /// another entity and IDs of a store `context`'s coordinator no longer has are left out.
    static func stamp(
        _ objectIDs: [NSManagedObjectID],
        viewedAt date: Date,
        request: AccountWorkRequest?,
        accountWorkCoordinator: SyncRunCoordinator,
        context: NSManagedObjectContext
    ) async -> Outcome {
        // The lease is the generation check: it is refused once a transition has started
        // since `request` was made, which is everything that can happen while the batch
        // waited.
        guard let request,
              let lease = await accountWorkCoordinator.acquireAccountWorkLease(
                  kind: .maintenance,
                  for: request
              ) else {
            return .refused
        }
        // Every exit releases it: sign-out waits for outstanding leases and cannot cancel
        // them, so a leaked lease hangs every later account transition.
        let outcome: Outcome
        if await accountWorkCoordinator.isActiveRun(lease) {
            // Asked after the last suspension before the write, as `MessageActions` asks
            // before its save. A granted lease is removed only by its holder's `endRun`, so
            // this cannot fail today; it covers a suspension added before the write later.
            outcome = await context.perform {
                write(objectIDs, viewedAt: date, in: context)
            }
        } else {
            outcome = .refused
        }
        await accountWorkCoordinator.endRun(lease)
        return outcome
    }

    /// The update itself. Call it inside `context`'s `perform`, holding the lease.
    private static func write(
        _ objectIDs: [NSManagedObjectID],
        viewedAt date: Date,
        in context: NSManagedObjectContext
    ) -> Outcome {
        do {
            try CoreDataStack.requireAttachedStore(in: context)
        } catch {
            Log.warning("Not stamping viewed messages: no store is attached", category: .coreData)
            return .storeNotAttached
        }
        let attachedStores = Set(
            (context.persistentStoreCoordinator?.persistentStores ?? []).map(ObjectIdentifier.init)
        )
        let stampable = objectIDs.filter { objectID in
            guard !objectID.isTemporaryID,
                  objectID.entity.name == messageEntityName,
                  let store = objectID.persistentStore else {
                return false
            }
            return attachedStores.contains(ObjectIdentifier(store))
        }
        let cutoff = date.addingTimeInterval(-restampInterval)
        var stamped = 0
        var start = stampable.startIndex
        while start < stampable.endIndex {
            let end = min(start + chunkSize, stampable.endIndex)
            let update = NSBatchUpdateRequest(entityName: messageEntityName)
            update.predicate = NSPredicate(
                format: "SELF IN %@ AND (lastViewedAt == nil OR lastViewedAt <= %@)",
                Array(stampable[start..<end]),
                cutoff as NSDate
            )
            update.propertiesToUpdate = ["lastViewedAt": date]
            update.resultType = .updatedObjectsCountResultType
            do {
                let result = try context.execute(update) as? NSBatchUpdateResult
                stamped += result?.result as? Int ?? 0
            } catch {
                Log.error("Stamping viewed messages failed", category: .coreData, error: error)
                return .failed
            }
            start = end
        }
        return .stamped(count: stamped)
    }
}
