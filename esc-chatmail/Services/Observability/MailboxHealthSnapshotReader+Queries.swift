import CoreData
import Foundation

/// The store reads of `MailboxHealthSnapshotReader`, each a count or one attribute lookup, every
/// one called inside the background context's `perform`. A read that throws is `unreadable`.
extension MailboxHealthSnapshotReader {
    static let attachmentStates = ["queued", "uploading", "uploaded", "failed", "downloaded"]
    static let pendingActionStatuses = ["pending", "processing", "failed", "completed", "abandoned"]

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

    /// `deferred`, `abandoned` (a nil state is an abandoned row from before model 3), `exhausted`
    /// (`AbandonedSyncMessage.exhaustedPredicate`) and `stalled`, the undownloadable rows that are
    /// not exhausted (`undownloadablePredicate(now:)`).
    static func syncLedgerCounts(now: Date, in context: NSManagedObjectContext) -> [String: MailboxHealthSnapshot.Reading] {
        let entity = "AbandonedSyncMessage"
        let exhausted = AbandonedSyncMessage.exhaustedPredicate
        return [
            "deferred": count(
                entity,
                NSPredicate(format: "state == %@", AbandonedSyncMessage.State.deferred.rawValue),
                in: context
            ),
            "abandoned": count(
                entity,
                NSPredicate(format: "state == nil OR state == %@", AbandonedSyncMessage.State.abandoned.rawValue),
                in: context
            ),
            "exhausted": count(entity, exhausted, in: context),
            "stalled": count(
                entity,
                NSCompoundPredicate(andPredicateWithSubpredicates: [
                    AbandonedSyncMessage.undownloadablePredicate(now: now),
                    NSCompoundPredicate(notPredicateWithSubpredicate: exhausted)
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
