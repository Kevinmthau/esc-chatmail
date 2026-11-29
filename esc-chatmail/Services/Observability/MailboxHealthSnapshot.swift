import Foundation

/// The mailbox's health as `DiagnosticsReport` shares it, under `health`: counts, byte sizes,
/// ordinals, one age and one flag, read when the user shares the report (architecture review
/// 2026-11, observability-errors#3). It names no account and holds no mail: no identifier, no
/// address, subject, name, file path or date of a message. Its only strings are the fixed names
/// below (`unreadable`, and `availability`'s cases).
///
/// A value that could not be read is `"unreadable"`, never 0: a failed read is never an empty
/// mailbox. While no session is published, or an account transition refuses the lease, nothing
/// is read and only `availability` is given.
///
/// The content eviction pass's two counts are here too (`evictedBodies`, `evictedOriginals`).
struct MailboxHealthSnapshot: Equatable, Sendable {
    /// Why the snapshot holds what it holds.
    enum Availability: String, Equatable, Sendable {
        /// Read under the account-work lease.
        case available
        /// No session is published: signed out, or a launch restore held or not yet made.
        case signedOut
        /// An account transition was under way, so the lease was refused and nothing was read.
        case leaseRefused
    }

    /// A number, or a read that failed.
    enum Reading: Equatable, Sendable {
        case value(Int)
        case unreadable
    }

    var availability: Availability
    var messages: Reading = .unreadable
    var conversations: Reading = .unreadable
    /// Messages whose body the content eviction pass removed (`Message.bodyEvicted`).
    var evictedBodies: Reading = .unreadable
    /// Attachments whose original the content eviction pass removed
    /// (`Attachment.originalEvicted`).
    var evictedOriginals: Reading = .unreadable
    /// Attachment rows by `Attachment.State`, keyed by its raw value, and `other` for a state no
    /// case names: they sum to the attachment rows.
    var attachmentsByState: [String: Reading] = [:]
    /// Sync ledger rows (`AbandonedSyncMessage`) in four disjoint parts that sum to the ledger:
    /// `deferred`, `exhausted` (`exhaustedPredicate`), `stalled` (failed in the drain and
    /// abandoned more than `SyncConfig.abandonedMessageStalledAge` ago, not exhausted) and
    /// `abandoned`, every other row.
    var syncLedger: [String: Reading] = [:]
    /// Pending actions by `PendingAction.Status`, keyed by its raw value.
    var pendingActionsByStatus: [String: Reading] = [:]
    /// Outbound send records by delivery state: `sending`, `deliveryUnknown`, `notSent`.
    var outboundSends: [String: Reading] = [:]
    /// The escape hatch's strike count for this account (`SyncFailureCounterCheckpoint`).
    var syncFailureStrikes: Reading = .unreadable
    /// Whether the Account row holds a history cursor: 1 or 0.
    var accountCursorStored: Reading = .unreadable
    /// Seconds since `lastSuccessfulSyncTime`, nil where no sync has been recorded.
    var secondsSinceLastSuccessfulSync: Int?
    /// The store's `.sqlite` and `-wal` files, in bytes.
    var storeFileBytes: Reading = .unreadable
    var storeWriteAheadLogBytes: Reading = .unreadable
    /// The volume's free space as `StoreVolumeFreeSpace` reads it, rounded down to 100 MB.
    var volumeFreeBytes: Reading = .unreadable
    /// The model ordinal the store was last stamped with, and this build's.
    var storeModelOrdinal: Reading = .unreadable
    var buildModelOrdinal: Reading = .unreadable
}

extension MailboxHealthSnapshot.Reading {
    func map(_ transform: (Int) -> Int) -> Self {
        switch self {
        case .value(let value): return .value(transform(value))
        case .unreadable: return .unreadable
        }
    }

    /// A JSON number, or the string `unreadable`.
    var jsonValue: Any {
        switch self {
        case .value(let value): return value
        case .unreadable: return MailboxHealthSnapshot.unreadableName
        }
    }
}

extension MailboxHealthSnapshot {
    /// The only string a value can be besides `availability`'s names.
    static let unreadableName = "unreadable"

    /// The snapshot as `DiagnosticsReport` writes it under `health`. Unavailable, it is
    /// `availability` alone.
    var jsonObject: [String: Any] {
        guard availability == .available else {
            return ["availability": availability.rawValue]
        }
        func values(_ readings: [String: Reading]) -> [String: Any] {
            readings.mapValues(\.jsonValue)
        }
        var object: [String: Any] = [
            "availability": availability.rawValue,
            "messages": messages.jsonValue,
            "conversations": conversations.jsonValue,
            "evictedBodies": evictedBodies.jsonValue,
            "evictedOriginals": evictedOriginals.jsonValue,
            "attachmentsByState": values(attachmentsByState),
            "syncLedger": values(syncLedger),
            "pendingActionsByStatus": values(pendingActionsByStatus),
            "outboundSends": values(outboundSends),
            "syncFailureStrikes": syncFailureStrikes.jsonValue,
            "accountCursorStored": accountCursorStored.jsonValue,
            "storeFileBytes": storeFileBytes.jsonValue,
            "storeWriteAheadLogBytes": storeWriteAheadLogBytes.jsonValue,
            "volumeFreeBytes": volumeFreeBytes.jsonValue,
            "storeModelOrdinal": storeModelOrdinal.jsonValue,
            "buildModelOrdinal": buildModelOrdinal.jsonValue
        ]
        object["secondsSinceLastSuccessfulSync"] = secondsSinceLastSuccessfulSync ?? NSNull()
        return object
    }
}
