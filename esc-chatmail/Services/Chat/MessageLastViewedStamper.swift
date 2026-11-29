import CoreData
import Foundation

/// Collects the messages the user is shown, a transcript row as it appears and the message
/// the reader opens, and stamps them a few seconds later in one write
/// (`MessageLastViewedStampWrite`, which says why the write is a batch update).
///
/// Called on the main actor from a row's `onAppear` (`ChatTranscriptRowActions.noteRowShown`)
/// and from the reader's route (`EmailReaderViewModel`), so a call does no I/O and starts at
/// most one task: the first ID of a batch starts it, and every ID noted until it runs joins
/// it. A row the lazy stack realizes is counted as shown, the rows it keeps just past the
/// viewport and those of the hidden anchor pass included, which stamps a few more than the
/// user saw: the safe side for an eviction by age.
///
/// The memo keeps an ID from being sent again the same day: the store would refuse it
/// (`restampInterval`), but each refused batch is still a write transaction. It holds at most
/// `memoCapacity` IDs and is emptied a day after its first, or when the clock reads earlier
/// than that. An ID whose batch wrote nothing because it was refused is taken out of the memo,
/// so its next showing tries again, and so is one whose write failed.
///
/// What this misses, all accepted (the eviction it serves is by an age of 90 days). A row
/// is noted as it appears, so a row that stays mounted is stamped once for that appearance: a
/// chat left open on the Mac is not stamped again while it stays open and on screen, which
/// matters only once it has stayed so for about 90 days. And the IDs of a batch still
/// collecting, up to `defaultBatchDelay` of them, are lost when the process ends first: a quit
/// on the Mac, or a kill of a suspended app on iOS.
///
/// Not an account-generation participant, though it holds state: what it holds is object
/// IDs, which name rows of one store instance and carry no mail, and the write stamps none of
/// a store its context's coordinator no longer has. Every batch captures its account-work
/// request when it starts and writes only under a lease for it, so a batch an account
/// transition overtook writes nothing, and teardown waits for a batch that holds its lease.
/// Nothing here outlives a write but the IDs, which a refused batch drops.
@MainActor
final class MessageLastViewedStamper {
    /// Inert under hosted unit tests, as `RichContentVerdictRefresher.shared` is: the views and
    /// view models that default to it are built by many suites, and a live shared instance
    /// would take leases on `SyncRunCoordinator.shared` and write the test host's store.
    /// Suites that exercise a stamp build their own.
    static let shared: MessageLastViewedStamper = RuntimeEnvironment.isRunningUnitTests
        ? MessageLastViewedStamper(isEnabled: false)
        : MessageLastViewedStamper()

    /// How long a batch collects before it writes.
    nonisolated static let defaultBatchDelay: Duration = .seconds(5)

    /// The most IDs the memo holds before it is emptied.
    nonisolated static let memoCapacity = 5_000

    private let accountWorkCoordinator: SyncRunCoordinator
    private let makeBackgroundContext: @Sendable () -> NSManagedObjectContext
    /// The stamp's date and the memo's clock. Internal so a test can see the default reads
    /// the shared estimate of Gmail's time.
    let clock: MessageLastViewedStampClock
    private let batchDelay: Duration
    private let isEnabled: Bool

    private var pendingIDs: [NSManagedObjectID] = []
    private var batchTask: Task<MessageLastViewedStampWrite.Outcome?, Never>?
    private var memo: Set<NSManagedObjectID> = []
    private var memoStartedAt: Date?

    /// - Parameters:
    ///   - makeBackgroundContext: a background context of the stack whose store holds the
    ///     messages (`CoreDataStack.newBackgroundContext()`).
    ///   - clock: the stamp's date and the memo's clock (`MessageLastViewedStampClock`).
    init(
        accountWorkCoordinator: SyncRunCoordinator = .shared,
        makeBackgroundContext: @escaping @Sendable () -> NSManagedObjectContext = {
            CoreDataStack.shared.newBackgroundContext()
        },
        clock: MessageLastViewedStampClock = MessageLastViewedStampClock(),
        batchDelay: Duration = MessageLastViewedStamper.defaultBatchDelay,
        isEnabled: Bool = true
    ) {
        self.accountWorkCoordinator = accountWorkCoordinator
        self.makeBackgroundContext = makeBackgroundContext
        self.clock = clock
        self.batchDelay = batchDelay
        self.isEnabled = isEnabled
    }

    /// Records that the message with `objectID` was shown. An unsaved message (a temporary
    /// ID: the user's own reply before its first save) is not stamped.
    func noteShown(_ objectID: NSManagedObjectID) {
        guard isEnabled, !objectID.isTemporaryID else { return }
        expireMemoIfNeeded(at: clock.now())
        guard memo.insert(objectID).inserted else { return }
        pendingIDs.append(objectID)
        startBatchIfNeeded()
    }

    /// The batch in progress, awaited; nil when there is none or it had nothing to write.
    /// For tests.
    @discardableResult
    func waitForPendingBatch() async -> MessageLastViewedStampWrite.Outcome? {
        await batchTask?.value
    }

    private func expireMemoIfNeeded(at date: Date) {
        if let memoStartedAt,
           memo.count >= Self.memoCapacity
            || date < memoStartedAt
            || date.timeIntervalSince(memoStartedAt) >= MessageLastViewedStampWrite.restampInterval {
            memo.removeAll()
            self.memoStartedAt = nil
        }
        if memoStartedAt == nil {
            memoStartedAt = date
        }
    }

    private func startBatchIfNeeded() {
        guard batchTask == nil else { return }
        let accountWorkCoordinator = accountWorkCoordinator
        let batchDelay = batchDelay
        batchTask = Task { [weak self] in
            // Captured before the batch waits, so that the lease the write takes is refused
            // if an account transition starts meanwhile.
            let request = await accountWorkCoordinator.makeAccountWorkRequest()
            try? await Task.sleep(for: batchDelay)
            guard let self else { return nil }
            return await self.writePendingBatch(request: request)
        }
    }

    private func writePendingBatch(
        request: AccountWorkRequest?
    ) async -> MessageLastViewedStampWrite.Outcome? {
        let objectIDs = pendingIDs
        pendingIDs = []
        batchTask = nil
        guard !objectIDs.isEmpty else { return nil }
        let outcome = await MessageLastViewedStampWrite.stamp(
            objectIDs,
            viewedAt: clock.now(),
            request: request,
            accountWorkCoordinator: accountWorkCoordinator,
            context: makeBackgroundContext()
        )
        if case .stamped = outcome {} else {
            memo.subtract(objectIDs)
        }
        return outcome
    }
}
