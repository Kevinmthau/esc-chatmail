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
/// - **The last failing set reached the ledger.** While `SyncFailureTracker` holds its staging
///   latch (`hasUnstagedFailingSet`: a run's failures could not be staged, its ledger read
///   failed), the replay fetches everything, as the latch expects: a stored row whose update
///   failed then has no ledger row to say so, and skipped it would be dropped without a trace.
///   The latch is in memory, so after a relaunch that one case is skipped again: a known gap.
/// - **No outbound send record exists**, in any state (`OutboundSendMutationRecord`). A record
///   whose message ID is still a marker (in flight, delivery unknown, not sent) is matched to
///   its echo by the RFC Message-ID inside the full payload, which only a fetch reads, so no ID
///   of the slice can be told apart from that echo. A record that names its Gmail ID is
///   waiting for that echo. Either way the whole slice is fetched. A Not-sent record, and a
///   Delivery-unknown one admitted before model 7, can stay for good, and the filter stays
///   off for as long as one does: that costs fetches, never correctness.
/// - **No sync ledger row names it** (`AbandonedSyncMessage`, in any state: deferred,
///   abandoned or exhausted). A deferred row can stand beside a stored row whose body write
///   failed, and that row needs the fetch; never narrow the read to one state.
/// - **A stored `Message` row has its ID.** Only committed rows count.
///
/// Why a stored ID needs no fetch: had the held run advanced, its stored rows would not have
/// been fetched again either. Its other changes are history the slice carries, label changes
/// and deletions, which the label phase applies to the stored row with or without a fetch.
/// A skipped ID was not attempted: it is in no bucket of the run's result, is not counted as
/// persisted (so it never ends the storage backoff, `SyncStorageBackoff`), and holds nothing.
/// Being stored, it is not a message the cursor can pass unfetched.
///
/// Its conversation is still rolled up by the run (`skippedConversationIDs`, tracked by the
/// orchestrator). A held run that threw after a batch save (a quota refusal, a cancellation)
/// rolled its `ModificationTracker` transaction back, so the rollups of what that batch saved
/// were never made; the replay's refetch used to track those conversations again through the
/// update path, and a skipped row does not, so the orchestrator tracks them instead. They are
/// as many as the slice's stored IDs at most.
enum HeldSliceReplayFilter {
    struct Partition: Equatable {
        /// The IDs to fetch, in the slice's order.
        let idsToFetch: [String]
        /// The stored IDs left unfetched.
        let skippedStoredIds: [String]
        /// The conversations of `skippedStoredIds`, which the run rolls up as if it had
        /// fetched them.
        let skippedConversationIDs: Set<NSManagedObjectID>

        static func fetchingAll(_ ids: [String]) -> Partition {
            Partition(idsToFetch: ids, skippedStoredIds: [], skippedConversationIDs: [])
        }
    }

    /// - Parameters:
    ///   - ids: the slice's new message IDs, in history order.
    ///   - isReplayOfHeldSlice: whether the failure counter shows a failing run on this
    ///     durable position.
    ///   - lastFailingSetIsStaged: false while `SyncFailureTracker` holds its staging latch.
    static func partition(
        _ ids: [String],
        isReplayOfHeldSlice: Bool,
        lastFailingSetIsStaged: Bool,
        in context: NSManagedObjectContext
    ) async -> Partition {
        guard isReplayOfHeldSlice, lastFailingSetIsStaged, !ids.isEmpty else { return .fetchingAll(ids) }
        do {
            let skipped = try await context.perform {
                try storedRowsSafeToSkip(among: ids, in: context)
            }
            guard !skipped.isEmpty else { return .fetchingAll(ids) }
            return Partition(
                idsToFetch: ids.filter { skipped[$0] == nil },
                skippedStoredIds: ids.filter { skipped[$0] != nil },
                skippedConversationIDs: Set(skipped.values.compactMap { $0 })
            )
        } catch {
            Log.warning("Could not read which held-slice messages are stored; fetching them all: \(Log.redact(error: error))", category: .sync)
            return .fetchingAll(ids)
        }
    }

    /// Inside `context`'s queue. Committed rows only: the run has stored nothing yet when it asks.
    /// Each skippable ID with its row's conversation, nil for a row in none.
    private static func storedRowsSafeToSkip(
        among ids: [String],
        in context: NSManagedObjectContext
    ) throws -> [String: NSManagedObjectID?] {
        let records = NSFetchRequest<NSManagedObjectID>(entityName: "OutboundSendMutationRecord")
        records.resultType = .managedObjectIDResultType
        records.fetchLimit = 1
        records.includesPendingChanges = false
        guard try context.count(for: records) == 0 else { return [:] }

        let ledger = NSFetchRequest<NSDictionary>(entityName: "AbandonedSyncMessage")
        ledger.resultType = .dictionaryResultType
        ledger.propertiesToFetch = ["gmailMessageId"]
        ledger.predicate = NSPredicate(format: "gmailMessageId IN %@", ids)
        ledger.includesPendingChanges = false
        let ledgerIds = Set(try context.fetch(ledger).compactMap { $0["gmailMessageId"] as? String })

        let candidates = ids.filter { !ledgerIds.contains($0) }
        guard !candidates.isEmpty else { return [:] }
        let stored = NSFetchRequest<NSDictionary>(entityName: "Message")
        stored.resultType = .dictionaryResultType
        stored.propertiesToFetch = ["id", "conversation"]
        stored.predicate = NSPredicate(format: "id IN %@", candidates)
        stored.includesPendingChanges = false
        var rows: [String: NSManagedObjectID?] = [:]
        for row in try context.fetch(stored) {
            guard let id = row["id"] as? String else { continue }
            // `updateValue`, not the subscript: a row in no conversation is still skippable,
            // and `rows[id] = nil` would remove it.
            rows.updateValue(row["conversation"] as? NSManagedObjectID, forKey: id)
        }
        return rows
    }
}
