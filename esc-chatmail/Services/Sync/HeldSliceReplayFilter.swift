import Foundation
import CoreData

/// Which of a held history slice's new message IDs its replay fetches again (architecture
/// review 2026-11, sync-engine#3, step 4).
///
/// A run whose fetches failed holds its cursor, and every later run lists the same slice from
/// the frozen position until it advances. Each one fetched every ID of the slice again, the
/// ones the held run had already stored with the rest: about 5 quota units each, inside the
/// window that was limiting it when the failures were 429s.
///
/// The replay fetches again only what the held run did not finish. An ID is left unfetched
/// only where all of these hold, and every read that cannot answer fetches everything:
/// - **The run replays a held slice.** The failure counter is above zero
///   (`SyncFailureStrikes.count`), which only a failing run on this durable position sets and
///   every advance clears. A first run on a slice fetches every ID, as before.
/// - **No outbound send record exists**, in any state (`OutboundSendMutationRecord`). A record
///   whose message ID is still a marker (in flight, delivery unknown, not sent) is matched to
///   its echo by the RFC Message-ID inside the full payload, which only a fetch reads, so no ID
///   of the slice can be told apart from that echo. A record that names its Gmail ID is
///   waiting for that echo. Either way the whole slice is fetched.
/// - **No sync ledger row names it** (`AbandonedSyncMessage`, in any state). A deferred row can
///   stand beside a stored row whose body write failed, and that row needs the fetch.
/// - **A stored `Message` row has its ID.** Only committed rows count.
///
/// Why a stored ID needs no fetch: had the held run advanced, its stored rows would not have
/// been fetched again either. Its other changes are history the slice carries, label changes
/// and deletions, which the label phase applies to the stored row with or without a fetch.
/// A skipped ID was not attempted: it is in no bucket of the run's result, is not counted as
/// persisted (so it never ends the storage backoff, `SyncStorageBackoff`), and holds nothing.
/// Being stored, it is not a message the cursor can pass unfetched.
enum HeldSliceReplayFilter {
    struct Partition: Equatable {
        /// The IDs to fetch, in the slice's order.
        let idsToFetch: [String]
        /// The stored IDs left unfetched.
        let skippedStoredIds: [String]

        static func fetchingAll(_ ids: [String]) -> Partition {
            Partition(idsToFetch: ids, skippedStoredIds: [])
        }
    }

    /// - Parameters:
    ///   - ids: the slice's new message IDs, in history order.
    ///   - isReplayOfHeldSlice: whether the failure counter shows a failing run on this
    ///     durable position.
    static func partition(
        _ ids: [String],
        isReplayOfHeldSlice: Bool,
        in context: NSManagedObjectContext
    ) async -> Partition {
        guard isReplayOfHeldSlice, !ids.isEmpty else { return .fetchingAll(ids) }
        do {
            let skipped = try await context.perform {
                try storedIdsSafeToSkip(among: ids, in: context)
            }
            guard !skipped.isEmpty else { return .fetchingAll(ids) }
            return Partition(
                idsToFetch: ids.filter { !skipped.contains($0) },
                skippedStoredIds: ids.filter(skipped.contains)
            )
        } catch {
            Log.warning("Could not read which held-slice messages are stored; fetching them all: \(Log.redact(error: error))", category: .sync)
            return .fetchingAll(ids)
        }
    }

    /// Inside `context`'s queue. Committed rows only: the run has stored nothing yet when it asks.
    private static func storedIdsSafeToSkip(
        among ids: [String],
        in context: NSManagedObjectContext
    ) throws -> Set<String> {
        let records = NSFetchRequest<NSManagedObjectID>(entityName: "OutboundSendMutationRecord")
        records.resultType = .managedObjectIDResultType
        records.fetchLimit = 1
        records.includesPendingChanges = false
        guard try context.count(for: records) == 0 else { return [] }

        let ledger = NSFetchRequest<NSDictionary>(entityName: "AbandonedSyncMessage")
        ledger.resultType = .dictionaryResultType
        ledger.propertiesToFetch = ["gmailMessageId"]
        ledger.predicate = NSPredicate(format: "gmailMessageId IN %@", ids)
        ledger.includesPendingChanges = false
        let ledgerIds = Set(try context.fetch(ledger).compactMap { $0["gmailMessageId"] as? String })

        let candidates = ids.filter { !ledgerIds.contains($0) }
        guard !candidates.isEmpty else { return [] }
        let stored = NSFetchRequest<NSDictionary>(entityName: "Message")
        stored.resultType = .dictionaryResultType
        stored.propertiesToFetch = ["id"]
        stored.predicate = NSPredicate(format: "id IN %@", candidates)
        stored.includesPendingChanges = false
        return Set(try context.fetch(stored).compactMap { $0["id"] as? String })
    }
}
