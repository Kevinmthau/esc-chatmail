import CoreData
import Foundation

/// Reads `MailboxHealthSnapshot` when the user shares the diagnostics report (architecture
/// review 2026-11, observability-errors#3).
///
/// Under the non-exclusive account-work lease, on a background context of its own, and never
/// saving: it waits behind no run and holds the exclusive boundary from nobody, and an account
/// transition refuses it and drains it like any lease. A store with nothing attached answers
/// every count `unreadable` (`CoreDataStack.requireAttachedStore`), because such a coordinator
/// answers a fetch with nothing and no error, which would read as an empty mailbox.
///
/// Split: `MailboxHealthSnapshotReader+Queries.swift` holds the store reads.
struct MailboxHealthSnapshotReader {
    var syncRunCoordinator: SyncRunCoordinator = .shared
    var coreDataStack: CoreDataStack = .shared
    /// The signed-in account's address, nil while no session is published (a held account
    /// included). A session whose credentials were revoked is still read: its store is still
    /// this account's, and why it stopped syncing is what the report is for. Used to find this
    /// account's strike counter; never written to the snapshot.
    var accountEmail: @MainActor () -> String? = {
        AuthSession.shared.isAuthenticated ? AuthSession.shared.userEmail : nil
    }
    var defaults: UserDefaults = .standard
    var now: @Sendable () -> Date = { Date() }
    var availableBytes: @Sendable () -> Int64? = { StoreVolumeFreeSpace.availableBytes() }
    var buildModelOrdinal: Int? = StoreModelCompatibility.currentModelOrdinal()

    /// The rounding of the volume's free space.
    static let freeSpaceGranularity: Int64 = 100 * 1024 * 1024

    /// Seconds from a stored last-sync time to `now`, nil where none is stored (0) or where the
    /// stored value is not a time `Int` can hold the distance to (not finite, or absurdly far),
    /// which `Int(_:)` would trap on.
    static func secondsSince(_ stored: TimeInterval, now: Date) -> Int? {
        guard stored.isFinite, stored > 0 else { return nil }
        return Int(exactly: (now.timeIntervalSince1970 - stored).rounded(.towardZero))
    }

    /// The account is asked for once the lease is held, so a transition that starts between the
    /// two cannot pair one account's address with the next one's store. Every path that took the
    /// lease ends it: one left held would keep every later sign-out waiting in
    /// `beginQuiescence()` for good.
    func read() async -> MailboxHealthSnapshot {
        guard let request = await syncRunCoordinator.makeAccountWorkRequest(),
              let lease = await syncRunCoordinator.acquireAccountWorkLease(kind: .maintenance, for: request) else {
            return MailboxHealthSnapshot(availability: .leaseRefused)
        }
        let snapshot: MailboxHealthSnapshot
        if let accountEmail = await accountEmail() {
            snapshot = await readStore(accountEmail: accountEmail)
        } else {
            snapshot = MailboxHealthSnapshot(availability: .signedOut)
        }
        await syncRunCoordinator.endRun(lease)
        return snapshot
    }

    private func readStore(accountEmail: String) async -> MailboxHealthSnapshot {
        let now = self.now()
        let lastSync = defaults.double(forKey: SyncConfig.lastSuccessfulSyncTimeKey)
        let freeBytes = availableBytes()
        let buildModelOrdinal = self.buildModelOrdinal
        let context = coreDataStack.newBackgroundContext()

        var snapshot = await context.perform { () -> MailboxHealthSnapshot in
            var snapshot = MailboxHealthSnapshot(availability: .available)
            guard (try? CoreDataStack.requireAttachedStore(in: context)) != nil else {
                return snapshot
            }
            snapshot.messages = Self.count("Message", nil, in: context)
            snapshot.conversations = Self.count("Conversation", nil, in: context)
            snapshot.evictedBodies = Self.count("Message", NSPredicate(format: "bodyEvicted == YES"), in: context)
            snapshot.evictedOriginals = Self.count(
                "Attachment", NSPredicate(format: "originalEvicted == YES"), in: context
            )
            snapshot.attachmentsByState = Self.attachmentCounts(in: context)
            snapshot.syncLedger = Self.syncLedgerCounts(now: now, in: context)
            for status in Self.pendingActionStatuses {
                snapshot.pendingActionsByStatus[status] = Self.count(
                    "PendingAction", NSPredicate(format: "status == %@", status), in: context
                )
            }
            snapshot.outboundSends = Self.outboundSendCounts(in: context)
            snapshot.accountCursorStored = Self.count(
                "Account", NSPredicate(format: "historyId != nil AND historyId != %@", ""), in: context
            ).map { $0 > 0 ? 1 : 0 }
            snapshot.syncFailureStrikes = Self.strikeCount(accountEmail: accountEmail, in: context)
            if let store = context.persistentStoreCoordinator?.persistentStores.first {
                snapshot.storeModelOrdinal = (context.persistentStoreCoordinator?.metadata(for: store)[
                    StoreModelCompatibility.modelOrdinalMetadataKey
                ] as? NSNumber).map { .value($0.intValue) } ?? .unreadable
                if let url = store.url, store.type == NSSQLiteStoreType {
                    snapshot.storeFileBytes = Self.fileSize(at: url)
                    snapshot.storeWriteAheadLogBytes = Self.fileSize(
                        at: URL(fileURLWithPath: url.path + "-wal")
                    )
                }
            }
            return snapshot
        }
        snapshot.secondsSinceLastSuccessfulSync = Self.secondsSince(lastSync, now: now)
        snapshot.volumeFreeBytes = freeBytes.map {
            .value(Int($0 / Self.freeSpaceGranularity * Self.freeSpaceGranularity))
        } ?? .unreadable
        snapshot.buildModelOrdinal = buildModelOrdinal.map { .value($0) } ?? .unreadable
        return snapshot
    }
}
