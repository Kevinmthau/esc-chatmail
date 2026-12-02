import Foundation

/// A one-shot pass, as the table of them declares it (`OneShotMigration.all`): the key of
/// its latch in the migration flag store, the epoch the code gave it and the run that owns
/// it (architecture review 2026-11, invariant-enforcement#6). Each pass kept a latch of its
/// own, written by hand, before the table: two of them latched on a failed read, nothing
/// recorded how far a device had come, and so no pass could ever be retired.
///
/// What the table holds together:
/// - **The keys are today's.** A latch already set on an upgraded device is that pass's
///   completion, so a key renamed without importing it runs the pass again on every device:
///   the participant-set split among them, estimated at 40 to 90 s at S2 with the
///   cleanup-sensitive gate held. Each key constant stays where its pass has always kept it,
///   and the table names it. A pass is run again on purpose only with a new key and the next
///   epoch, never by reusing either. A key that embeds a version another file owns (the
///   chat-preview re-derivation's derivation version, the verdict backfill's verdict epoch,
///   the damaged-body scan's decoder version) is re-armed by that version and keeps its
///   epoch.
/// - **Only `MigrationFlagStore.record(_:for:)` sets a latch**, and only from a
///   `PassOutcome` of `.completed` that the pass itself reports once its own save returned:
///   the sync cleanup's passes through `MigrationFlagStore.runIfNeeded(_:pass:)`, the launch
///   passes at the batch that drained, with no suspension between its save and the latch.
///   Nothing reads completion off a save: `performSaveIfNeeded` answers true with nothing to
///   save, and a hold that rolled a pass back leaves nothing to save.
/// - **The table decides no order and takes nothing.** Each pass still starts where and when
///   it did, in the same order; neither the table nor its helpers ask for the
///   cleanup-sensitive gate, a conversation's turn, a lease or the exclusive run, so a hold
///   stays what it was and carries no plan across a release of the gate.
/// - **Epochs are the code's own integers.** `CFBundleVersion` is the project's
///   `CURRENT_PROJECT_VERSION`, 1, and Xcode Cloud numbers the builds it ships, so no build
///   number names the build a pass came in. The entries are numbered in the order their
///   current keys came into the code; the next pass, or a pass given a new key, takes the
///   next integer.
/// - **The completed epoch** (`completedEpochKey`, `recordCompletedEpoch(in:)`) is the
///   highest epoch at or below which every pass has latched on this device, at least once:
///   seeded from today's latches at every process start, advanced by every latch, and never
///   lowered (a latch a version or an account transition clears does not take it back). A
///   retired pass counts as passed: it is owed nowhere once its code is gone, and a fresh
///   install never writes its key. It decides nothing about running a pass, which only that
///   pass's own latch does; it records how far the device had come when a pass is retired.
/// - **The upgrade floor** (`upgradeFloor`) is the lowest epoch the table still runs. A pass
///   below it is retired: its code deleted, its declaration moved to `retired`, so its key
///   and its epoch are never used again. A device that had recorded progress short of a
///   retired pass it never latched is told so in the log, once (`retiredPassesNeverRun`),
///   and keeps what that pass would have repaired: the floor is never enforced by resetting
///   the store, which would lose the mail nothing fetches again (a reset re-lists only
///   `initialSyncMaxWindow`). A pass that must outlive a floor raised past it (one a version
///   re-arms) is first given the next epoch, which runs nothing again: its latch, not its
///   epoch, says whether it ran.
///
/// The table covers the passes whose latch is in the migration flag store, the
/// `migrationFlags` that `DataCleanupService` and `StorageDependencies` hold, and nothing
/// else. Not in it, on purpose:
/// - contact unification, which is no one-shot but the first step of every sync run's
///   cleanup, where it adopts the map every later pass of the hold hashes with
///   (`DataCleanupService.unifyConversationsByContactIfNeeded`);
/// - the list-title and missing-preview repairs, which run every launch
///   (`perLaunchRepairMarkerKeys` names the one key the latter writes);
/// - `LaunchPassRowQuarantine`'s keys, each its pass's key with a suffix of its own;
/// - one-shot latches written by hand in defaults outside the migration flag store, each
///   left as it is: `hasDoneDuplicateCleanupV1` (`InitialSyncOrchestrator`), which gates the
///   first initial sync's full cleanup and latches after it whatever came of it, so taking it
///   into the table would change when it latches; `SyncConfig.abandonedRetryCountResetKey`
///   (`SyncFailureTracker.resetLegacyRetryCountsIfNeeded`), in the tracker's injected
///   defaults, run by the ledger drain before it reads its rows;
///   `PendingActionsManager.oversizedBatchRequeueMigrationKey`, in the manager's own
///   `oneShotRepairDefaults`, under its pending-action lease; and
///   `RetiredContactAvatarFiles.removedKey`, which records a file removal behind the Mac
///   tripwire, not a pass over the store;
/// - `BodyDamageRepairQueue.forget(in:)`'s removal of the damaged-body scan's latch and cursor
///   at an account transition, a raw `removeObject` on the defaults so the scan runs again.
struct OneShotMigration: Sendable, Equatable {
    /// The run a pass belongs to: where it is started, and what it holds while it runs.
    enum Owner: String, Sendable {
        /// `DataCleanupService`'s flag-gated passes, in the cleanup-sensitive hold of every
        /// sync run's cleanup (`runIncrementalCleanup`, and `runFullCleanup` at the first
        /// initial sync), after contact unification and in its order.
        case syncCleanupHold
        /// `ConversationLaunchRepairCoordinator`'s mailbox-wide passes, which
        /// `MailboxLaunchPassService` starts with the session, a batch per account-work lease.
        case mailboxLaunchPasses
    }

    /// What a run of a pass reports, which `MigrationFlagStore.record(_:for:)` alone turns
    /// into its latch.
    enum PassOutcome: Equatable, Sendable {
        /// Every read answered and the pass's own save returned; the pass is done under its
        /// key. A pass that found nothing to change and read without failing is done too.
        case completed
        /// Anything else: a read or a save that failed, a lease refused, cancellation, an
        /// anchor that keeps a conversation from it, aliases not known yet, a walk not
        /// finished. Nothing is latched, and the pass runs again where it always did.
        case notCompleted
    }

    /// The latch's key in the migration flag store, as earlier builds wrote it.
    let key: String
    /// The pass's place in the order the code counts (see the type's notes).
    let epoch: Int
    let owner: Owner
    /// Where an unfinished walk resumes (a checkpoint or a cursor), cleared with the latch.
    /// Nil for a pass that finishes in one hold.
    let progressKey: String?
    /// Where earlier builds kept the walk's progress, cleared where a run finds it.
    let retiredProgressKeys: [String]

    /// File-private: a pass is declared in the table below, never built where it is run, so
    /// every pass the helpers latch is one the table names.
    fileprivate init(
        key: String,
        epoch: Int,
        owner: Owner,
        progressKey: String? = nil,
        retiredProgressKeys: [String] = []
    ) {
        self.key = key
        self.epoch = epoch
        self.owner = owner
        self.progressKey = progressKey
        self.retiredProgressKeys = retiredProgressKeys
    }
}

// MARK: - The table

extension OneShotMigration {
    /// The RFC 2047 header text repair (`DataCleanupService.decodeRFC2047HeaderTextIfNeeded`),
    /// 2026-08-02.
    static let rfc2047HeaderTextRepair = OneShotMigration(
        key: DataCleanupService.rfc2047HeaderTextRepairKey,
        epoch: 1,
        owner: .syncCleanupHold
    )

    /// The V6 conversation name refresh (`ConversationLaunchRepairCoordinator
    /// .refreshConversationNames`), 2026-08-08.
    static let conversationNameRefresh = OneShotMigration(
        key: ConversationLaunchRepairCoordinator.conversationNameRefreshMigrationKey,
        epoch: 2,
        owner: .mailboxLaunchPasses
    )

    /// The participant-set split, V2 (`DataCleanupService
    /// .splitConversationsByParticipantSetIfNeeded`), 2026-09-03. Its walk's cost is tracked
    /// on its own (`docs/scalability-review.md`, participant-split-migration-walk).
    static let participantSetSplit = OneShotMigration(
        key: DataCleanupService.participantSetSplitMigrationKey,
        epoch: 3,
        owner: .syncCleanupHold
    )

    /// The received-HTML chat-preview re-derivation (`ChatPreviewRepair
    /// .receivedHTMLRederivation`), 2026-09-09; its key embeds
    /// `CacheVersioning.chatPreviewDerivationVersion`.
    static let chatPreviewRederivation = OneShotMigration(
        key: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey,
        epoch: 4,
        owner: .mailboxLaunchPasses,
        progressKey: ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey
    )

    /// The blank chat-preview backfill (`ChatPreviewRepair.blankPreviewBackfill`), 2026-09-17.
    static let blankChatPreviewBackfill = OneShotMigration(
        key: ConversationLaunchRepairCoordinator.blankChatPreviewBackfillMigrationKey,
        epoch: 5,
        owner: .mailboxLaunchPasses,
        progressKey: ConversationLaunchRepairCoordinator.blankChatPreviewBackfillCheckpointKey
    )

    /// The rich-content verdict backfill (`ConversationLaunchRepairCoordinator
    /// .backfillRichContentVerdicts`), 2026-10-04; its key embeds
    /// `CacheVersioning.richContentVerdictEpoch`, which is not this table's epoch.
    static let richContentVerdictBackfill = OneShotMigration(
        key: ConversationLaunchRepairCoordinator.richContentVerdictBackfillMigrationKey,
        epoch: 6,
        owner: .mailboxLaunchPasses,
        progressKey: ConversationLaunchRepairCoordinator.richContentVerdictBackfillCursorKey,
        retiredProgressKeys: [ConversationLaunchRepairCoordinator.legacyRichContentVerdictBackfillCursorKey]
    )

    /// The quote-wrapped display name repair (`DataCleanupService
    /// .peelQuoteWrappedDisplayNamesIfNeeded`), 2026-10-20.
    static let quoteWrappedDisplayNameRepair = OneShotMigration(
        key: DataCleanupService.quoteWrappedDisplayNameRepairKey,
        epoch: 7,
        owner: .syncCleanupHold
    )

    /// The address-shaped person name repair, V3 (`DataCleanupService
    /// .repairAddressShapedPersonDisplayNamesIfNeeded`), 2026-11-28.
    static let addressShapedPersonNameRepair = OneShotMigration(
        key: DataCleanupService.addressShapedPersonNameRepairKey,
        epoch: 8,
        owner: .syncCleanupHold
    )

    /// The damaged-body scan (`ConversationLaunchRepairCoordinator.scanForDamagedBodies`),
    /// 2026-11-29; its key embeds `BodyDamage.decoderVersion`, and an account transition
    /// removes its latch and cursor with the repair queue (`BodyDamageRepairQueue.forget(in:)`).
    static let bodyDamageScan = OneShotMigration(
        key: BodyDamageScan.migrationKey,
        epoch: 9,
        owner: .mailboxLaunchPasses,
        progressKey: BodyDamageScan.cursorKey
    )

    /// Every pass the code runs, in epoch order.
    static let all: [OneShotMigration] = [
        .rfc2047HeaderTextRepair,
        .conversationNameRefresh,
        .participantSetSplit,
        .chatPreviewRederivation,
        .blankChatPreviewBackfill,
        .richContentVerdictBackfill,
        .quoteWrappedDisplayNameRepair,
        .addressShapedPersonNameRepair,
        .bodyDamageScan
    ]

    /// The persisted chat-preview passes, in the order they run, whose checkpoints
    /// conversation maintenance reads for the conversations a deferred retry still has to
    /// visit (`DataCleanupService.chatPreviewRetryAnchors`).
    static let chatPreviewPasses: [OneShotMigration] = [.chatPreviewRederivation, .blankChatPreviewBackfill]

    /// The passes taken out below the floor, in epoch order, each with the key and the epoch
    /// it had. None yet.
    static let retired: [OneShotMigration] = []

    /// The lowest epoch the table still runs. At the table's first state, so no pass is below
    /// it. Raised only together with moving every pass below it to `retired` and deleting its
    /// code.
    static let upgradeFloor = 1

    /// Keys a per-launch repair writes to the migration flag store that are no one-shot's
    /// latch: the missing-preview repair's completion marker
    /// (`ConversationLaunchRepairCoordinator.conversationPreviewRepairMigrationKey`), which
    /// that repair, run every launch, does not read.
    static let perLaunchRepairMarkerKeys: [String] = [
        ConversationLaunchRepairCoordinator.conversationPreviewRepairMigrationKey
    ]
}

// MARK: - The completed epoch

extension OneShotMigration {
    /// Where the completed epoch is kept, beside the latches, as a decimal string.
    static let completedEpochKey = "oneShotMigrations.completedEpoch.v1"

    /// Serializes the read and the write of the completed epoch: the sync cleanup's passes
    /// latch off the main actor and the launch passes on it, over the one store.
    private static let completedEpochLock = NSLock()

    /// Seeds the completed epoch from the latches where it was never recorded, advances it
    /// over every pass that has latched since, and returns it. Writes only when it moved.
    ///
    /// Called at every process start (`recordCompletedEpochAtLaunch`) and by every latch
    /// (`MigrationFlagStore.record(_:for:)`).
    @discardableResult
    static func recordCompletedEpoch(in store: MigrationFlagStore) -> Int {
        completedEpochLock.withLock {
            let stored = storedCompletedEpoch(in: store)
            let completed = completedEpoch(advancingFrom: stored, live: all, retired: retired, in: store)
            if completed != stored {
                store.setString(String(completed), forKey: completedEpochKey)
            }
            return completed
        }
    }

    /// The completed epoch as last recorded; nil where none was (or it does not read as one).
    static func storedCompletedEpoch(in store: MigrationFlagStore) -> Int? {
        store.string(forKey: completedEpochKey).flatMap { Int($0) }
    }

    /// The walk: from `stored`, over the passes in epoch order, to the first live pass not
    /// latched. A retired pass counts as passed, latched or not: its code is gone, so it is
    /// owed nowhere, and a fresh install never writes its key, which would keep the epoch
    /// short of it for good. The app walks the table (`recordCompletedEpoch(in:)`); a test
    /// hands it a split of its own, since the table retires nothing yet.
    static func completedEpoch(
        advancingFrom stored: Int?,
        live: [OneShotMigration],
        retired: [OneShotMigration],
        in store: MigrationFlagStore
    ) -> Int {
        let retiredKeys = Set(retired.map(\.key))
        var completed = stored ?? 0
        for migration in (retired + live).sorted(by: { $0.epoch < $1.epoch }) where migration.epoch > completed {
            guard retiredKeys.contains(migration.key) || store.bool(forKey: migration.key) else { break }
            completed = migration.epoch
        }
        return completed
    }

    /// The retired passes a device that recorded `stored` was short of and never latched:
    /// the build it last ran still owed them, and none will run now. Empty where nothing was
    /// recorded, which is a fresh install or a device whose last build predates the table:
    /// nothing here tells the two apart.
    static func retiredPassesNeverRun(
        sinceRecorded stored: Int?,
        retired: [OneShotMigration],
        in store: MigrationFlagStore
    ) -> [OneShotMigration] {
        guard let stored else { return [] }
        return retired.filter { $0.epoch > stored && !store.bool(forKey: $0.key) }
    }

    /// The process start's record of the completed epoch (`startProductionProcessServices`),
    /// so a device that latches nothing more is still counted while every key is in the
    /// code. A device that had recorded progress short of a retired pass it never latched is
    /// told so in the log, at the one launch whose record then walks past that pass; nothing
    /// else changes.
    static func recordCompletedEpochAtLaunch(in store: MigrationFlagStore) {
        let neverRun = retiredPassesNeverRun(sinceRecorded: storedCompletedEpoch(in: store), retired: retired, in: store)
        recordCompletedEpoch(in: store)
        guard !neverRun.isEmpty else { return }
        Log.warning(
            "One-shot passes: \(neverRun.count) pass(es) retired below the upgrade floor \(upgradeFloor) never ran on this device and will not run",
            category: .general
        )
    }
}
