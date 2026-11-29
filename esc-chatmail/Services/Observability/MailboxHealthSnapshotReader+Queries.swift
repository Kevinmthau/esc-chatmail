import CoreData
import Foundation

/// The store reads of `MailboxHealthSnapshotReader`, each a count or one attribute lookup, every
/// one called inside the background context's `perform`. A read that throws is `unreadable`.
extension MailboxHealthSnapshotReader {
    static let attachmentStates = Attachment.State.allCases.map(\.rawValue)
    static let pendingActionStatuses = PendingAction.Status.allCases.map(\.rawValue)

    /// Attachment rows by state, and `other` for a `stateRaw` no state names (which the app
    /// reads as queued), so the counts sum to the attachment rows.
    static func attachmentCounts(in context: NSManagedObjectContext) -> [String: MailboxHealthSnapshot.Reading] {
        var counts: [String: MailboxHealthSnapshot.Reading] = [:]
        for state in attachmentStates {
            counts[state] = count("Attachment", NSPredicate(format: "stateRaw == %@", state), in: context)
        }
        counts["other"] = count("Attachment", NSPredicate(format: "NOT (stateRaw IN %@)", attachmentStates), in: context)
        return counts
    }

    static func count(
        _ entityName: String,
        _ predicate: NSPredicate?,
        in context: NSManagedObjectContext
    ) -> MailboxHealthSnapshot.Reading {
        let request = NSFetchRequest<NSFetchRequestResult>(entityName: entityName)
        request.predicate = predicate
        do {
            return .value(try context.count(for: request))
        } catch {
            return .unreadable
        }
    }

    /// The ledger in four disjoint parts that sum to its rows: `deferred` (the frozen cursor's to
    /// retry), `exhausted` (`AbandonedSyncMessage.exhaustedPredicate`), `stalled` (undownloadable,
    /// `undownloadablePredicate(now:)`, and not exhausted) and `abandoned`, every other row: the
    /// drain's, a nil state from before model 3 included. Every term that compares `state` keeps
    /// the `state == nil` disjunct, which SQLite needs: a comparison with NULL is no answer.
    static func syncLedgerCounts(now: Date, in context: NSManagedObjectContext) -> [String: MailboxHealthSnapshot.Reading] {
        let entity = "AbandonedSyncMessage"
        let notDeferred = NSPredicate(format: "state == nil OR state != %@", AbandonedSyncMessage.State.deferred.rawValue)
        let exhausted = AbandonedSyncMessage.exhaustedPredicate
        let stalled = NSCompoundPredicate(andPredicateWithSubpredicates: [
            AbandonedSyncMessage.undownloadablePredicate(now: now),
            NSCompoundPredicate(notPredicateWithSubpredicate: exhausted)
        ])
        return [
            "deferred": count(
                entity,
                NSPredicate(format: "state == %@", AbandonedSyncMessage.State.deferred.rawValue),
                in: context
            ),
            "exhausted": count(entity, exhausted, in: context),
            "stalled": count(entity, stalled, in: context),
            "abandoned": count(
                entity,
                NSCompoundPredicate(andPredicateWithSubpredicates: [
                    notDeferred,
                    NSCompoundPredicate(notPredicateWithSubpredicate: exhausted),
                    NSCompoundPredicate(notPredicateWithSubpredicate: stalled)
                ]),
                in: context
            )
        ]
    }

    /// The records `OutboundSendRemoteState.deliveryState` reads as sending, delivery unknown
    /// or not sent: a record a sync echo has consumed is gone, and one with a thread ID was sent.
    static func outboundSendCounts(in context: NSManagedObjectContext) -> [String: MailboxHealthSnapshot.Reading] {
        let entity = "OutboundSendMutationRecord"
        func marked(_ marker: String) -> NSPredicate {
            NSPredicate(
                format: "remoteCommittedThreadId == nil AND remoteCommittedMessageId == %@",
                marker
            )
        }
        return [
            "sending": count(
                entity,
                NSPredicate(
                    format: "remoteCommittedThreadId == nil AND (remoteCommittedMessageId == nil OR remoteCommittedMessageId == %@)",
                    OutboundSendRemoteState.inFlightMessageID
                ),
                in: context
            ),
            "deliveryUnknown": count(entity, marked(OutboundSendRemoteState.ambiguousMessageID), in: context),
            "notSent": count(entity, marked(OutboundSendRemoteState.notSentMessageID), in: context)
        ]
    }

    static func strikeCount(accountEmail: String, in context: NSManagedObjectContext) -> MailboxHealthSnapshot.Reading {
        do {
            return .value(try SyncFailureCounterCheckpointStore.storedConsecutiveFailureCount(
                accountEmail: accountEmail,
                in: context
            ))
        } catch {
            return .unreadable
        }
    }

    /// One attribute lookup. A file that is not there (no write-ahead log yet) is unreadable,
    /// not 0, as for any other failed read.
    static func fileSize(at url: URL) -> MailboxHealthSnapshot.Reading {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
            return .unreadable
        }
        return .value(size)
    }
}
