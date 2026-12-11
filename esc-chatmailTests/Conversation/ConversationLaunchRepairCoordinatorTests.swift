import XCTest
import CoreData
@testable import esc_chatmail

/// Direct coverage for `ConversationLaunchRepairCoordinator`: the launch
/// preview repair's didDrain gate, the `.syncCompleted` re-arm on the
/// injected notification center, the completed-repair latch, and
/// re-runnability after `cancel()`. The VM-level integration sequences
/// (forwarders, combined empty-drain-then-rearm flow) stay pinned by
/// `ConversationNameRefreshMigrationTests`.
///
/// Every fixture, save, and assertion goes through the suite's `viewContext`, a
/// main-queue context from `TestCoreDataStack.makeMainQueueViewContext()`,
/// never `stack.viewContext`, which is private-queue.
/// `ConversationLaunchRepairCoordinator` is `@MainActor` and counts
/// conversations on `storage.viewContext` directly, which is on-queue only for
/// a main-queue context. See that helper for what the private-queue shape
/// races. Background contexts stay private-queue and belong to the repair
/// passes.
///
/// HONEST SCOPE: no test here can reproduce that race on demand. With
/// `-com.apple.CoreData.ConcurrencyDebug 1` the old shape traps and this shape
/// runs clean.
@MainActor
final class ConversationLaunchRepairCoordinatorTests: XCTestCase {
    private var stack: TestCoreDataStack!
    private var viewContext: NSManagedObjectContext!
    private var migrationFlags: InMemoryMigrationFlagStore!
    private var notificationCenter: NotificationCenter!
    private var syncWaiter: MockForegroundSyncEngine!
    /// The device state the suite's coordinators see; unconstrained unless a test sets it.
    private let deviceState = LaunchPassDeviceStateStub()
    /// The suite's own account boundary, so a test's quiescence reaches no other suite.
    private var accountWork: SyncRunCoordinator!
    /// The damage scan's queue, in a defaults suite of the test's own.
    private var bodyDamageDefaultsSuite: String!
    private var bodyDamageRepairQueue: BodyDamageRepairQueue!

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack()
        viewContext = stack.makeMainQueueViewContext()
        migrationFlags = InMemoryMigrationFlagStore()
        // Private center: production posts .syncCompleted on .default, so a
        // suite-owned instance keeps concurrent sync tests from re-arming
        // this suite's coordinators (and vice versa).
        notificationCenter = NotificationCenter()
        syncWaiter = MockForegroundSyncEngine()
        accountWork = SyncRunCoordinator()
        bodyDamageDefaultsSuite = "ConversationLaunchRepairCoordinatorTests-\(UUID().uuidString)"
        bodyDamageRepairQueue = BodyDamageRepairQueue(defaults: UserDefaults(suiteName: bodyDamageDefaultsSuite)!)
    }

    override func tearDown() {
        UserDefaults(suiteName: bodyDamageDefaultsSuite)?.removePersistentDomain(forName: bodyDamageDefaultsSuite)
        bodyDamageRepairQueue = nil
        bodyDamageDefaultsSuite = nil
        accountWork = nil
        syncWaiter = nil
        notificationCenter = nil
        migrationFlags = nil
        viewContext = nil
        stack = nil
        super.tearDown()
    }

    // Revert-check: the `storeHadConversations || hasObservedSyncCompletionThisLaunch` guard on ConversationLaunchRepairCoordinator.repairMissingConversationPreviews' didDrain branch — with its second term inverted (which an empty store with no sync passes) an empty-store drain marks the repair complete, the flag assertion fails, and the repeat call starts no second run.
    func testRepairMissingConversationPreviews_emptyStoreDrain_doesNotMarkCompletionAndStaysArmed() async throws {
        let coordinator = makeCoordinator()

        coordinator.repairMissingConversationPreviews()
        // Joined, not counted: a run waits for sync before its sweep and
        // before each batch, so a count of waits does not tell one run from two.
        await coordinator.waitForMissingConversationPreviewRepairCompletion()
        XCTAssertFalse(
            migrationFlags.bool(
                forKey: ConversationLaunchRepairCoordinator.conversationPreviewRepairMigrationKey
            )
        )

        // An empty drain that (wrongly) latched completion would refuse this call.
        let waitsAfterFirstRun = syncWaiter.waitForCurrentSyncToCompleteCalls
        coordinator.repairMissingConversationPreviews()
        await coordinator.waitForMissingConversationPreviewRepairCompletion()
        XCTAssertGreaterThan(syncWaiter.waitForCurrentSyncToCompleteCalls, waitsAfterFirstRun)
    }

    // Revert-check: ConversationLaunchRepairCoordinator.bindSyncCompletionRepairRearm subscribing to the injected notificationCenter in init — without the subscription (or with it moved off the injected center) no sweep ever starts and every wait below times out.
    func testRepairMissingConversationPreviews_syncCompletedOnInjectedCenter_runsRepairToCompletion() async throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let broken = ConversationBuilder()
            .withLastMessageDate(date)
            .visible()
            .build(in: viewContext)
        MessageBuilder()
            .withId("coordinator-rearm-repairs")
            .withDate(date)
            .withSnippet("Recovered by notification sweep")
            .inConversation(broken)
            .build(in: viewContext)
        try viewContext.save()

        // Constructed only — never poked directly. The subscription must be
        // live from init (a sync can finish before the list first appears),
        // so the posted notification is the sole trigger of the sweep.
        let coordinator = makeCoordinator()

        notificationCenter.post(name: .syncCompleted, object: nil)

        await waitUntil { self.syncWaiter.waitForCurrentSyncToCompleteCalls >= 1 }
        await waitUntil {
            try self.fetchConversation(broken.objectID).snippet == "Recovered by notification sweep"
        }
        await waitUntil {
            self.migrationFlags.bool(
                forKey: ConversationLaunchRepairCoordinator.conversationPreviewRepairMigrationKey
            )
        }

        // The waits above never reference the coordinator, so keep it alive
        // (its subscription and task) for their whole duration explicitly.
        withExtendedLifetime(coordinator) {}
    }

    // Revert-check: the `!hasCompletedConversationPreviewRepair` guard in ConversationLaunchRepairCoordinator.repairMissingConversationPreviews — without it the post-completion .syncCompleted starts a second sweep that repairs the later row and bumps the sync-wait count.
    func testRepairMissingConversationPreviews_completedRepairIgnoresLaterSyncCompleted() async throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let repaired = ConversationBuilder()
            .withLastMessageDate(date)
            .visible()
            .build(in: viewContext)
        MessageBuilder()
            .withId("coordinator-completed-launch")
            .withDate(date)
            .withSnippet("Repaired at launch")
            .inConversation(repaired)
            .build(in: viewContext)
        try viewContext.save()

        // runLaunchRepairsIfNeeded() and every .syncCompleted also start the
        // rich-content verdict backfill, which waits for sync before each
        // batch until it latches. Latch it up front so that pass adds no
        // sync waits to the count below: otherwise the assertion would also
        // depend on it having taken its wait before the count is sampled and
        // latched (against the shared handler this fixture defaults to)
        // before the notification. The one-shot name refresh is latched for
        // the same reason: it waits for sync before each chunk. The list-title
        // repair and the chat-preview passes still share this waiter, and
        // every pass waits before each of its batches, so each one is joined
        // before the count is sampled.
        migrationFlags.set(
            true,
            forKey: ConversationLaunchRepairCoordinator.richContentVerdictBackfillMigrationKey
        )
        migrationFlags.set(
            true,
            forKey: ConversationLaunchRepairCoordinator.conversationNameRefreshMigrationKey
        )
        // The damaged-body scan waits for sync before each slice too.
        migrationFlags.set(
            true,
            forKey: ConversationLaunchRepairCoordinator.bodyDamageScanMigrationKey
        )

        let coordinator = makeCoordinator()
        coordinator.runLaunchRepairsIfNeeded()

        await waitUntil {
            try self.fetchConversation(repaired.objectID).snippet == "Repaired at launch"
        }
        await waitUntil {
            self.migrationFlags.bool(
                forKey: ConversationLaunchRepairCoordinator.conversationPreviewRepairMigrationKey
            )
        }
        await coordinator.waitForMissingConversationPreviewRepairCompletion()
        await coordinator.waitForListConversationTitleRepairCompletion()
        await coordinator.waitForChatPreviewRepairCompletion()
        let waitCallsAfterCompletion = syncWaiter.waitForCurrentSyncToCompleteCalls

        // Breakage that lands after the completed pass waits for next launch.
        let brokenLater = ConversationBuilder()
            .withLastMessageDate(date)
            .visible()
            .build(in: viewContext)
        MessageBuilder()
            .withId("coordinator-post-completion")
            .withDate(date)
            .withSnippet("Landed after completion")
            .inConversation(brokenLater)
            .build(in: viewContext)
        try viewContext.save()

        notificationCenter.post(name: .syncCompleted, object: nil)

        // HONEST SCOPE: a negative has no condition to poll for, so this is a
        // time-bounded window (same shape as the VM-level migration suite's
        // negative). A would-be sweep's very first act is the sync wait, so
        // the unchanged call count is the tighter of the two assertions.
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertNil(try fetchConversation(brokenLater.objectID).snippet)
        XCTAssertEqual(syncWaiter.waitForCurrentSyncToCompleteCalls, waitCallsAfterCompletion)

        // The waits and the negative window never reference the coordinator,
        // so keep it (and its subscription) alive for their whole duration.
        withExtendedLifetime(coordinator) {}
    }

    func testRepairMissingConversationPreviews_preservesPendingSendAndSavedDraftShells() async throws {
        let oldDate = Date(timeIntervalSinceNow: -7_200)
        let pendingShell = ConversationBuilder()
            .withCreatedAt(oldDate)
            .withLastMessageDate(oldDate)
            .visible()
            .build(in: viewContext)
        let pendingShellID = pendingShell.id
        let pendingRecord = viewContext.insertTestObject(OutboundSendMutationRecord.self)
        pendingRecord.id = "launch-repair-pending-send"
        pendingRecord.createdAt = Date()
        pendingRecord.conversationId = pendingShellID
        let draftShell = ConversationBuilder().withCreatedAt(oldDate).withLastMessageDate(oldDate)
            .visible().build(in: viewContext)
        let draft = ChatReplyDraft(context: viewContext)
        draft.conversationId = draftShell.id
        draft.data = Data("saved reply".utf8)
        try viewContext.save()

        let coordinator = makeCoordinator()
        coordinator.repairMissingConversationPreviews()

        await waitUntil {
            self.migrationFlags.bool(
                forKey: ConversationLaunchRepairCoordinator.conversationPreviewRepairMigrationKey
            )
        }

        let preserved = try fetchConversation(pendingShell.objectID)
        XCTAssertNil(preserved.archivedAt)
        XCTAssertFalse(preserved.hidden)
        let preservedDraftShell = try fetchConversation(draftShell.objectID)
        XCTAssertNil(preservedDraftShell.archivedAt)
        XCTAssertFalse(preservedDraftShell.hidden)
        XCTAssertEqual(
            try viewContext.fetch(OutboundSendMutationRecord.fetchRequest())
                .compactMap(\.conversationId),
            [pendingShellID]
        )
        withExtendedLifetime(coordinator) {}
    }

    /// Each coordinator runs only its own passes, so each pass has one runner: the list's
    /// (`.perLaunch`) starts none of the mailbox-wide ones, and the app's (`.mailboxWide`) none
    /// of the per-launch ones. A pass that starts waits for sync before its first batch, which is
    /// what this counts; each coordinator's own pass is the control.
    ///
    /// Revert-check: dropping the `passes.contains(.mailboxWide)` guard from
    /// `ConversationLaunchRepairCoordinator.refreshConversationNames` (or `scanForDamagedBodies`)
    /// fails the first `XCTAssertEqual`, and the `passes.contains(.perLaunch)` guard from
    /// `repairListConversationTitles` the second.
    ///
    /// HONEST SCOPE: that a pass did not start is read after a fixed 200 ms wait, not awaited:
    /// a pass that starts late enough would be missed.
    func testEachCoordinator_runsOnlyItsOwnPasses() async throws {
        _ = ConversationBuilder().withDisplayName("Unknown Contact").visible().build(in: viewContext)
        try viewContext.save()

        let perLaunch = makeCoordinator(passes: .perLaunch)
        perLaunch.refreshConversationNames()
        perLaunch.repairPersistedChatPreviews()
        perLaunch.backfillRichContentVerdicts()
        perLaunch.scanForDamagedBodies()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(syncWaiter.waitForCurrentSyncToCompleteCalls, 0, "The list's coordinator starts no mailbox-wide pass")
        perLaunch.repairListConversationTitles()
        await waitUntil { self.syncWaiter.waitForCurrentSyncToCompleteCalls >= 1 }
        await perLaunch.waitForListConversationTitleRepairCompletion()

        let waitsBefore = syncWaiter.waitForCurrentSyncToCompleteCalls
        let mailboxWide = makeCoordinator(passes: .mailboxWide)
        mailboxWide.repairListConversationTitles()
        mailboxWide.repairMissingConversationPreviews()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(syncWaiter.waitForCurrentSyncToCompleteCalls, waitsBefore, "The app's coordinator starts no per-launch pass")
        mailboxWide.refreshConversationNames()
        await waitUntil { self.syncWaiter.waitForCurrentSyncToCompleteCalls > waitsBefore }
        await mailboxWide.waitForConversationNameRefreshCompletion()
    }

    // Revert-check: the guard-let on repairIdentifierDerivedListConversationTitles' nil return in ConversationLaunchRepairCoordinator.repairListConversationTitles — reverted to treating a failed scan as a zero-candidate scan, the first run latches hasCompletedListConversationTitleRepair and the re-run poll below never observes a second sync wait.
    func testRepairListConversationTitles_fetchFailureDoesNotLatchCompletionAndStaysArmed() async throws {
        let failingContext = try FailingReadStore.makeFailingContext()
        let coordinator = makeCoordinator(makeBackgroundContext: { failingContext })

        coordinator.repairListConversationTitles()

        // Same observation trick as the empty-drain test above: once a repeat
        // call starts a second run (a second sync wait), the first run has
        // provably exited with both the running guard and the completion
        // latch clear — a failed scan that (wrongly) latched completion would
        // refuse every repeat call and time this wait out.
        await waitUntil {
            coordinator.repairListConversationTitles()
            return self.syncWaiter.waitForCurrentSyncToCompleteCalls >= 2
        }

        // Positive control: the failing store rejected at least one fetch, so
        // the runs above exercised the scan-failure path rather than never
        // reaching the store.
        let store = try XCTUnwrap(
            failingContext.persistentStoreCoordinator?.persistentStores.first as? FailingReadStore
        )
        XCTAssertTrue(store.requestTypes.contains(.fetchRequestType))
    }

    // Revert-check: the repair task's defer clearing isConversationPreviewRepairRunning in ConversationLaunchRepairCoordinator.repairMissingConversationPreviews — without it a cancelled run leaves the running guard latched and the re-run poll below never starts a second sweep.
    func testCancel_whileAwaitingSyncWaiter_leavesRepairRerunnable() async throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let broken = ConversationBuilder()
            .withLastMessageDate(date)
            .visible()
            .build(in: viewContext)
        MessageBuilder()
            .withId("coordinator-cancel-rerun")
            .withDate(date)
            .withSnippet("Recovered after cancel")
            .inConversation(broken)
            .build(in: viewContext)
        try viewContext.save()

        let gate = AsyncGate()
        syncWaiter.onWaitForCurrentSyncToComplete = { await gate.wait() }
        let coordinator = makeCoordinator()

        coordinator.repairMissingConversationPreviews()
        await waitUntil { self.syncWaiter.waitForCurrentSyncToCompleteCalls >= 1 }

        // Cancel while the run is parked on the sync wait, then release it so
        // the cancelled run can observe the cancellation and exit.
        coordinator.cancel()
        await gate.open()

        // A cancelled run must never complete the repair.
        XCTAssertFalse(
            migrationFlags.bool(
                forKey: ConversationLaunchRepairCoordinator.conversationPreviewRepairMigrationKey
            )
        )

        // Once the cancelled run has exited (running guard cleared), a repeat
        // call starts a fresh sweep — observed as a second sync wait — that
        // now runs to completion against the seeded store.
        syncWaiter.onWaitForCurrentSyncToComplete = nil
        await waitUntil {
            coordinator.repairMissingConversationPreviews()
            return self.syncWaiter.waitForCurrentSyncToCompleteCalls >= 2
        }
        await waitUntil {
            try self.fetchConversation(broken.objectID).snippet == "Recovered after cancel"
        }
        await waitUntil {
            self.migrationFlags.bool(
                forKey: ConversationLaunchRepairCoordinator.conversationPreviewRepairMigrationKey
            )
        }
    }

    // MARK: - Saves off the main actor, under a lease (concurrency-model#3, #5)

    // Revert-check: `storage.saveIfNeeded(context)` for `saveOffMainActor` in `refreshConversationNameChunk` fails the main-thread count (and the held save then stalls the main actor); running the chunk with its lease already released (`endRun(lease)` ahead of `refreshConversationNameChunk`, its two `isActiveRun` checks passed) lets quiescence return while the save is held.
    func testRefreshConversationNames_savesOffMain_andSignOutWaitsForTheSave() async throws {
        let conversation = makeStaleNamedConversation(email: "alice@example.com")
        try viewContext.save()
        let seam = LockedSaveSeam(stack: stack)
        let coordinator = makeCoordinator(saveSeam: seam)

        try await assertFirstSaveIsOffMainAndHoldsQuiescence(seam) {
            coordinator.refreshConversationNames()
        } join: {
            await coordinator.waitForConversationNameRefreshCompletion()
        }

        // The save was made under the lease, so it landed before the transition.
        XCTAssertEqual(try fetchConversation(conversation.objectID).displayName, "alice@example.com")
        XCTAssertTrue(migrationFlags.bool(forKey: ConversationLaunchRepairCoordinator.conversationNameRefreshMigrationKey))
    }

    // Revert-check: `storage.saveIfNeeded(context)` for `saveOffMainActor` in `repairListConversationTitles(lease:)` fails the main-thread count; running it with its lease already released (`endRun(lease)` ahead of it, its two `isActiveRun` checks passed) lets quiescence return while the save is held.
    func testRepairListConversationTitles_savesOffMain_andSignOutWaitsForTheSave() async throws {
        let conversation = makeMachineTitledListConversation()
        try viewContext.save()
        let seam = LockedSaveSeam(stack: stack)
        let coordinator = makeCoordinator(saveSeam: seam)

        try await assertFirstSaveIsOffMainAndHoldsQuiescence(seam) {
            coordinator.repairListConversationTitles()
        } join: {
            await coordinator.waitForListConversationTitleRepairCompletion()
        }

        XCTAssertEqual(try fetchConversation(conversation.objectID).displayName, "Time Out")
    }

    // Revert-check: `storage.saveIfNeeded(context)` for `saveOffMainActor` in `archiveMessagelessConversationsAndSave(lease:)` fails the main-thread count; running the sweep with its lease already released (`endRun(sweepLease)` ahead of the gate, the sweep's two `isActiveRun` checks passed) lets quiescence return while the save is held.
    func testRepairMissingConversationPreviews_sweepSavesOffMain_andSignOutWaitsForTheSave() async throws {
        let shell = makeStrandedShell()
        try viewContext.save()
        let seam = LockedSaveSeam(stack: stack)
        let coordinator = makeCoordinator(saveSeam: seam)

        try await assertFirstSaveIsOffMainAndHoldsQuiescence(seam) {
            coordinator.repairMissingConversationPreviews()
        } join: {
            await coordinator.waitForMissingConversationPreviewRepairCompletion()
        }

        XCTAssertNotNil(try fetchConversation(shell.objectID).archivedAt)
        // The request was made before the transition, so the batches after the
        // sweep were refused and nothing latched.
        XCTAssertFalse(migrationFlags.bool(forKey: ConversationLaunchRepairCoordinator.conversationPreviewRepairMigrationKey))
    }

    // Revert-check: `storage.saveIfNeeded(context)` for `saveOffMainActor` in `repairMissingConversationPreviewBatch(lease:)` fails the main-thread count; running the batch with its lease already released (`endRun(lease)` ahead of it, its two `isActiveRun` checks passed) lets quiescence return while the save is held.
    func testRepairMissingConversationPreviews_batchSavesOffMain_andSignOutWaitsForTheSave() async throws {
        let broken = makeBrokenPreviewConversation(messageID: "coordinator-held-batch", snippet: "Repaired under a lease")
        try viewContext.save()
        let seam = LockedSaveSeam(stack: stack)
        let coordinator = makeCoordinator(saveSeam: seam)

        // The sweep archives nothing and saves nothing, so the first save is the batch's.
        try await assertFirstSaveIsOffMainAndHoldsQuiescence(seam) {
            coordinator.repairMissingConversationPreviews()
        } join: {
            await coordinator.waitForMissingConversationPreviewRepairCompletion()
        }

        XCTAssertEqual(try fetchConversation(broken.objectID).snippet, "Repaired under a lease")
    }

    /// A name refresh the session's start skipped over an empty store (a fresh sign-in, before
    /// its first sync saves) runs once a sync completes, as the preview passes do: the
    /// session's start is otherwise its only trigger.
    ///
    /// Revert-check: dropping `self.refreshConversationNames()` from the `.syncCompleted` sink in
    /// `ConversationLaunchRepairCoordinator.bindSyncCompletionRepairRearm` fails this.
    func testSyncCompletion_rearmsTheNameRefreshTheStartSkipped() async throws {
        let coordinator = makeCoordinator(passes: .mailboxWide)
        coordinator.runLaunchRepairsIfNeeded()
        await coordinator.waitForConversationNameRefreshCompletion()
        XCTAssertFalse(migrationFlags.bool(forKey: ConversationLaunchRepairCoordinator.conversationNameRefreshMigrationKey))

        let conversation = makeStaleNamedConversation(email: "alice@example.com")
        try viewContext.save()
        notificationCenter.post(name: .syncCompleted, object: nil)

        await waitUntil {
            self.migrationFlags.bool(forKey: ConversationLaunchRepairCoordinator.conversationNameRefreshMigrationKey)
        }
        XCTAssertEqual(try fetchConversation(conversation.objectID).displayName, "alice@example.com")
        withExtendedLifetime(coordinator) {}
    }

    /// With no address of the user's own (a background task's process, which restores no
    /// session), the name refresh starts nothing and latches nothing, and is not counted as
    /// mailbox left to walk: every name it derived would leave no address out as the user's, a
    /// note-to-self chat's included. A run that knows the address refreshes them.
    ///
    /// Revert-check: dropping `guard conversationManager.knowsCurrentUserEmail` from
    /// `refreshConversationNames` fails the first half, and its term in
    /// `hasUnfinishedMailboxWidePasses` the second.
    func testRefreshConversationNames_withNoAddressOfTheUsersOwn_leavesItToARunThatKnowsIt() async throws {
        let conversation = makeStaleNamedConversation(email: "alice@example.com")
        try viewContext.save()
        let coordinator = makeCoordinator(passes: .mailboxWide, currentUserEmail: "")

        coordinator.refreshConversationNames()
        await coordinator.waitForConversationNameRefreshCompletion()

        XCTAssertFalse(migrationFlags.bool(forKey: ConversationLaunchRepairCoordinator.conversationNameRefreshMigrationKey))
        XCTAssertEqual(try fetchConversation(conversation.objectID).displayName, "alice", "Not refreshed")
        for key in [
            ConversationLaunchRepairCoordinator.richContentVerdictBackfillMigrationKey,
            ConversationLaunchRepairCoordinator.bodyDamageScanMigrationKey,
            ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey,
            ConversationLaunchRepairCoordinator.blankChatPreviewBackfillMigrationKey
        ] {
            migrationFlags.set(true, forKey: key)
        }
        XCTAssertFalse(coordinator.hasUnfinishedMailboxWidePasses())
        XCTAssertTrue(makeCoordinator(passes: .mailboxWide).hasUnfinishedMailboxWidePasses())
    }

    /// With the sync re-arm off (a process the background task launched, after its run), a
    /// sync's completion starts no pass.
    ///
    /// Revert-check: dropping `guard self.rearmsOnSyncCompletion` from the sink in
    /// `bindSyncCompletionRepairRearm` fails this.
    func testSyncCompletion_withTheRearmOff_startsNoPass() async throws {
        _ = makeStaleNamedConversation(email: "alice@example.com")
        try viewContext.save()
        let gate = AsyncGate()
        syncWaiter.onWaitForCurrentSyncToComplete = { await gate.wait() }
        let coordinator = makeCoordinator(passes: .mailboxWide)
        coordinator.rearmsOnSyncCompletion = false

        notificationCenter.post(name: .syncCompleted, object: nil)
        await mainQueueTurn()
        XCTAssertTrue(coordinator.runningMailboxWidePassTasks().isEmpty)

        coordinator.rearmsOnSyncCompletion = true
        notificationCenter.post(name: .syncCompleted, object: nil)
        await mainQueueTurn()
        XCTAssertFalse(coordinator.runningMailboxWidePassTasks().isEmpty, "The control: on, it starts them")
        coordinator.cancel()
        await gate.open()
    }

    /// Returns after the main queue has run what was queued on it before this call: the
    /// `.syncCompleted` sink, delivered through `DispatchQueue.main`.
    private func mainQueueTurn() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { done.resume() }
        }
    }

    // MARK: - An account transition while a pass waits for sync (concurrency-model#5)

    // Revert-check: a request made after the sync wait (`makeAccountWorkRequest()` in place of `request` at the chunk's lease in `runConversationNameRefresh`), which belongs to the account after the transition, makes the parked run write and latch.
    func testRefreshConversationNames_accountTransitionWhileWaiting_writesNothingAndLatchesNothing() async throws {
        let conversation = makeStaleNamedConversation(email: "alice@example.com")
        try viewContext.save()
        let coordinator = makeCoordinator()

        await transitionAccountWhileParkedOnTheSyncWait {
            coordinator.refreshConversationNames()
        } join: {
            await coordinator.waitForConversationNameRefreshCompletion()
        }
        XCTAssertEqual(try fetchConversation(conversation.objectID).displayName, "alice")
        XCTAssertFalse(migrationFlags.bool(forKey: ConversationLaunchRepairCoordinator.conversationNameRefreshMigrationKey))

        coordinator.refreshConversationNames()
        await coordinator.waitForConversationNameRefreshCompletion()
        XCTAssertEqual(try fetchConversation(conversation.objectID).displayName, "alice@example.com")
        XCTAssertTrue(migrationFlags.bool(forKey: ConversationLaunchRepairCoordinator.conversationNameRefreshMigrationKey))
    }

    // Revert-check: taking the request after the sync wait in `repairListConversationTitles`, where it belongs to the account after the transition, makes the parked run write.
    func testRepairListConversationTitles_accountTransitionWhileWaiting_writesNothing() async throws {
        let conversation = makeMachineTitledListConversation()
        try viewContext.save()
        let coordinator = makeCoordinator()

        await transitionAccountWhileParkedOnTheSyncWait {
            coordinator.repairListConversationTitles()
        } join: {
            await coordinator.waitForListConversationTitleRepairCompletion()
        }
        XCTAssertEqual(try fetchConversation(conversation.objectID).displayName, Self.machineListTitle)

        // Nothing latched: a repeat call runs the pass.
        coordinator.repairListConversationTitles()
        await coordinator.waitForListConversationTitleRepairCompletion()
        XCTAssertEqual(try fetchConversation(conversation.objectID).displayName, "Time Out")
    }

    // Revert-check: a request made after the sync wait (`makeAccountWorkRequest()` in place of `request` at the sweep's lease in `repairMissingConversationPreviews`) makes the parked run archive the shell.
    func testRepairMissingConversationPreviews_accountTransitionWhileWaiting_writesNothingAndLatchesNothing() async throws {
        let shell = makeStrandedShell()
        let broken = makeBrokenPreviewConversation(messageID: "coordinator-transition", snippet: "Repaired after the transition")
        try viewContext.save()
        let coordinator = makeCoordinator()

        await transitionAccountWhileParkedOnTheSyncWait {
            coordinator.repairMissingConversationPreviews()
        } join: {
            await coordinator.waitForMissingConversationPreviewRepairCompletion()
        }
        XCTAssertNil(try fetchConversation(shell.objectID).archivedAt)
        XCTAssertNil(try fetchConversation(broken.objectID).snippet)
        XCTAssertFalse(migrationFlags.bool(forKey: ConversationLaunchRepairCoordinator.conversationPreviewRepairMigrationKey))

        coordinator.repairMissingConversationPreviews()
        await coordinator.waitForMissingConversationPreviewRepairCompletion()
        XCTAssertNotNil(try fetchConversation(shell.objectID).archivedAt)
        XCTAssertEqual(try fetchConversation(broken.objectID).snippet, "Repaired after the transition")
        XCTAssertTrue(migrationFlags.bool(forKey: ConversationLaunchRepairCoordinator.conversationPreviewRepairMigrationKey))
    }

    // Revert-check: dropping `!fetchedIDs.isEmpty` from `refreshConversationNameChunk` latches the refresh on an empty listing.
    func testRefreshConversationNames_emptyListing_latchesNothing() async throws {
        _ = makeStaleNamedConversation(email: "alice@example.com")
        try viewContext.save()
        // The store has a conversation (the view context counts it), and the
        // listing comes back empty: a context of another, empty store.
        let emptyStack = TestCoreDataStack()
        let coordinator = makeCoordinator(makeBackgroundContext: { emptyStack.newBackgroundContext() })

        coordinator.refreshConversationNames()
        await coordinator.waitForConversationNameRefreshCompletion()

        XCTAssertFalse(migrationFlags.bool(forKey: ConversationLaunchRepairCoordinator.conversationNameRefreshMigrationKey))
        withExtendedLifetime(emptyStack) {}
    }

    // Revert-check: a fresh request for every chunk after the first (`remainingIDs == nil ? request : makeAccountWorkRequest()!` at the chunk's lease in `runConversationNameRefresh`) makes the run parked on the second chunk's wait write it after the transition.
    func testRefreshConversationNames_accountTransitionBeforeTheSecondChunk_keepsTheFirstAndWritesNoMore() async throws {
        let count = ConversationLaunchRepairCoordinator.conversationNameRefreshChunkSize + 1
        for index in 0..<count {
            _ = makeStaleNamedConversation(email: "person\(index)@example.com")
        }
        try viewContext.save()
        let coordinator = makeCoordinator()

        await transitionAccountWhileParkedOnTheSyncWait(wait: 2) {
            coordinator.refreshConversationNames()
        } join: {
            await coordinator.waitForConversationNameRefreshCompletion()
        }
        // The first chunk saved under the old account's lease, before the transition.
        XCTAssertEqual(try refreshedConversationCount(), ConversationLaunchRepairCoordinator.conversationNameRefreshChunkSize)
        XCTAssertFalse(migrationFlags.bool(forKey: ConversationLaunchRepairCoordinator.conversationNameRefreshMigrationKey))

        coordinator.refreshConversationNames()
        await coordinator.waitForConversationNameRefreshCompletion()
        XCTAssertEqual(try refreshedConversationCount(), count)
        XCTAssertTrue(migrationFlags.bool(forKey: ConversationLaunchRepairCoordinator.conversationNameRefreshMigrationKey))
    }

    // Revert-check: a fresh request for the batches after the sweep (`makeAccountWorkRequest()!` in place of `request` at the batch lease in `repairMissingConversationPreviews`) makes the run parked on the wait after the sweep repair the preview and latch.
    func testRepairMissingConversationPreviews_accountTransitionAfterTheSweep_writesNoBatchAndLatchesNothing() async throws {
        let shell = makeStrandedShell()
        let broken = makeBrokenPreviewConversation(messageID: "coordinator-transition-after-sweep", snippet: "Repaired after the transition")
        try viewContext.save()
        let coordinator = makeCoordinator()

        await transitionAccountWhileParkedOnTheSyncWait(wait: 2) {
            coordinator.repairMissingConversationPreviews()
        } join: {
            await coordinator.waitForMissingConversationPreviewRepairCompletion()
        }
        // The sweep saved under the old account's lease, before the transition.
        XCTAssertNotNil(try fetchConversation(shell.objectID).archivedAt)
        XCTAssertNil(try fetchConversation(broken.objectID).snippet)
        XCTAssertFalse(migrationFlags.bool(forKey: ConversationLaunchRepairCoordinator.conversationPreviewRepairMigrationKey))

        coordinator.repairMissingConversationPreviews()
        await coordinator.waitForMissingConversationPreviewRepairCompletion()
        XCTAssertEqual(try fetchConversation(broken.objectID).snippet, "Repaired after the transition")
        XCTAssertTrue(migrationFlags.bool(forKey: ConversationLaunchRepairCoordinator.conversationPreviewRepairMigrationKey))
    }

    // Revert-check: dropping `!stopsForDeviceState(.mailboxWalk)` from the guard in `runConversationNameRefresh` refreshes and latches under Low Power Mode.
    func testRefreshConversationNames_lowPowerMode_refreshesNothing_latchesNothing_andRunsOnceItIsOff() async throws {
        let conversation = makeStaleNamedConversation(email: "alice@example.com")
        try viewContext.save()
        deviceState.setLowPowerMode(true)
        let coordinator = makeCoordinator()

        coordinator.refreshConversationNames()
        await coordinator.waitForConversationNameRefreshCompletion()
        XCTAssertEqual(try fetchConversation(conversation.objectID).displayName, "alice")
        XCTAssertFalse(migrationFlags.bool(forKey: ConversationLaunchRepairCoordinator.conversationNameRefreshMigrationKey))

        deviceState.setLowPowerMode(false)
        coordinator.refreshConversationNames()
        await coordinator.waitForConversationNameRefreshCompletion()
        XCTAssertEqual(try fetchConversation(conversation.objectID).displayName, "alice@example.com")
        XCTAssertTrue(migrationFlags.bool(forKey: ConversationLaunchRepairCoordinator.conversationNameRefreshMigrationKey))
    }

    // Revert-check: dropping `!stopsForDeviceState(.perLaunchRepair)` from the sweep's guard in `repairMissingConversationPreviews` archives the shell while the device is hot.
    func testRepairMissingConversationPreviews_deviceHot_sweepsAndRepairsNothing_andRunsOnceItCools() async throws {
        let shell = makeStrandedShell()
        let broken = makeBrokenPreviewConversation(messageID: "constrained-preview", snippet: "Repaired once unconstrained")
        try viewContext.save()
        deviceState.setThermalState(.serious)
        let coordinator = makeCoordinator()

        coordinator.repairMissingConversationPreviews()
        await coordinator.waitForMissingConversationPreviewRepairCompletion()
        XCTAssertNil(try fetchConversation(shell.objectID).archivedAt)
        XCTAssertNil(try fetchConversation(broken.objectID).snippet)
        XCTAssertFalse(migrationFlags.bool(forKey: ConversationLaunchRepairCoordinator.conversationPreviewRepairMigrationKey))

        deviceState.setThermalState(.nominal)
        coordinator.repairMissingConversationPreviews()
        await coordinator.waitForMissingConversationPreviewRepairCompletion()
        XCTAssertNotNil(try fetchConversation(shell.objectID).archivedAt)
        XCTAssertEqual(try fetchConversation(broken.objectID).snippet, "Repaired once unconstrained")
        XCTAssertTrue(migrationFlags.bool(forKey: ConversationLaunchRepairCoordinator.conversationPreviewRepairMigrationKey))
    }

    // Revert-check: dropping `!stopsForDeviceState(.perLaunchRepair)` from the batch loop's guard in `repairMissingConversationPreviews` repairs the preview and latches after the device became hot.
    func testRepairMissingConversationPreviews_deviceHotAfterTheSweep_repairsNoBatchAndLatchesNothing() async throws {
        let shell = makeStrandedShell()
        let broken = makeBrokenPreviewConversation(messageID: "constrained-after-sweep", snippet: "Not yet")
        try viewContext.save()
        // The sweep's ask passes; by the first batch's the device is hot.
        deviceState.change(afterAnswers: 1, thermalState: .serious)
        let coordinator = makeCoordinator()

        coordinator.repairMissingConversationPreviews()
        await coordinator.waitForMissingConversationPreviewRepairCompletion()

        XCTAssertNotNil(try fetchConversation(shell.objectID).archivedAt)
        XCTAssertNil(try fetchConversation(broken.objectID).snippet)
        XCTAssertFalse(migrationFlags.bool(forKey: ConversationLaunchRepairCoordinator.conversationPreviewRepairMigrationKey))
    }

    // A list conversation stored before model 12, stuck on its first poster's name since others
    // posted, goes back to its List-Id in the per-launch pass's own save, and the machine title
    // the first half of the pass upgrades keeps the source that upgrade gave it.
    // Revert-check: dropping the `classifyListConversationTitleSources` call from
    // `repairListConversationTitles(lease:request:)` leaves the group on "Paul Baumgart".
    func testRepairListConversationTitles_legacyGroupStuckOnFirstPoster_revertsToListIdInTheSave() async throws {
        let machine = makeMachineTitledListConversation()
        let group = ConversationBuilder()
            .asList()
            .withListId("offers.anodize.com")
            .withDisplayName("Paul Baumgart")
            .visible()
            .build(in: viewContext)
        for (index, sender) in [
            ("paul@baumgart.example", "Paul Baumgart"),
            ("francisco@tolmasky.example", "Francisco Tolmasky")
        ].enumerated() {
            MessageBuilder()
                .withId("coordinator-group-\(index)")
                .withSender(email: sender.0, name: sender.1)
                .withDate(Date(timeIntervalSince1970: TimeInterval(100 + index)))
                .inConversation(group)
                .build(in: viewContext)
        }
        try viewContext.save()
        let coordinator = makeCoordinator()

        coordinator.repairListConversationTitles()
        await coordinator.waitForListConversationTitleRepairCompletion()

        let repairedGroup = try fetchConversation(group.objectID)
        XCTAssertEqual(repairedGroup.displayName, "offers.anodize.com")
        XCTAssertEqual(repairedGroup.listTitleSource, .listId)
        let upgraded = try fetchConversation(machine.objectID)
        XCTAssertEqual(upgraded.displayName, "Time Out")
        XCTAssertEqual(upgraded.listTitleSource, .singleSender)
    }

    // Revert-check: dropping `!stopsForDeviceState(.perLaunchRepair)` from the guard in `repairListConversationTitles` heals the title while the device is hot.
    func testRepairListConversationTitles_deviceHot_writesNothing_andRunsOnceItCools() async throws {
        let conversation = makeMachineTitledListConversation()
        try viewContext.save()
        deviceState.setThermalState(.serious)
        let coordinator = makeCoordinator()

        coordinator.repairListConversationTitles()
        await coordinator.waitForListConversationTitleRepairCompletion()
        XCTAssertEqual(try fetchConversation(conversation.objectID).displayName, Self.machineListTitle)

        deviceState.setThermalState(.nominal)
        coordinator.repairListConversationTitles()
        await coordinator.waitForListConversationTitleRepairCompletion()
        XCTAssertEqual(try fetchConversation(conversation.objectID).displayName, "Time Out")
    }

    // The cheap per-launch repairs are not stopped by Low Power Mode, which can stay on for
    // days and would leave what they mend on screen as long.
    // Revert-check: `isLowPowerModeEnabled || isHot` for `.perLaunchRepair` in
    // `LaunchPassPowerPolicy.shouldStop` leaves the title, the shell and the preview unrepaired.
    func testPerLaunchRepairs_underLowPowerModeAlone_stillRun() async throws {
        let listConversation = makeMachineTitledListConversation()
        let shell = makeStrandedShell()
        let broken = makeBrokenPreviewConversation(messageID: "low-power-preview", snippet: "Repaired in Low Power Mode")
        try viewContext.save()
        deviceState.setLowPowerMode(true)
        let coordinator = makeCoordinator()

        coordinator.repairListConversationTitles()
        await coordinator.waitForListConversationTitleRepairCompletion()
        coordinator.repairMissingConversationPreviews()
        await coordinator.waitForMissingConversationPreviewRepairCompletion()

        XCTAssertEqual(try fetchConversation(listConversation.objectID).displayName, "Time Out")
        XCTAssertNotNil(try fetchConversation(shell.objectID).archivedAt)
        XCTAssertEqual(try fetchConversation(broken.objectID).snippet, "Repaired in Low Power Mode")
        XCTAssertTrue(migrationFlags.bool(forKey: ConversationLaunchRepairCoordinator.conversationPreviewRepairMigrationKey))
    }

    // MARK: - The name refresh's chunks (concurrency-model#5)

    // Revert-check: stopping `runConversationNameRefresh` after its first chunk (`, refreshedCount == 0` added to its `guard !chunk.remainingIDs.isEmpty`) leaves a conversation unrefreshed, one sync wait, and the flag clear.
    func testRefreshConversationNames_refreshesEveryChunk_waitingForSyncBeforeEach_andLatchesAfterTheLast() async throws {
        let count = ConversationLaunchRepairCoordinator.conversationNameRefreshChunkSize + 1
        for index in 0..<count {
            _ = makeStaleNamedConversation(email: "person\(index)@example.com")
        }
        try viewContext.save()
        let coordinator = makeCoordinator()

        coordinator.refreshConversationNames()
        await coordinator.waitForConversationNameRefreshCompletion()

        XCTAssertEqual(try refreshedConversationCount(), count)
        XCTAssertEqual(syncWaiter.waitForCurrentSyncToCompleteCalls, 2, "One sync wait per chunk")
        XCTAssertTrue(migrationFlags.bool(forKey: ConversationLaunchRepairCoordinator.conversationNameRefreshMigrationKey))
    }

    // Revert-check: `if true` in place of `if remainingIDs.isEmpty` in `refreshConversationNameChunk` latches the flag after the first chunk.
    func testRefreshConversationNames_failedLaterChunkSave_keepsEarlierChunks_latchesNothing_andARerunFinishes() async throws {
        let count = ConversationLaunchRepairCoordinator.conversationNameRefreshChunkSize + 1
        for index in 0..<count {
            _ = makeStaleNamedConversation(email: "person\(index)@example.com")
        }
        try viewContext.save()
        let failing = LockedSaveSeam(stack: stack)
        failing.failSaves(fromAttempt: 2)
        let coordinator = makeCoordinator(saveSeam: failing)

        coordinator.refreshConversationNames()
        await coordinator.waitForConversationNameRefreshCompletion()
        XCTAssertEqual(failing.attemptCount, 2)
        XCTAssertEqual(try refreshedConversationCount(), ConversationLaunchRepairCoordinator.conversationNameRefreshChunkSize)
        XCTAssertFalse(migrationFlags.bool(forKey: ConversationLaunchRepairCoordinator.conversationNameRefreshMigrationKey))

        let resumed = makeCoordinator()
        resumed.refreshConversationNames()
        await resumed.waitForConversationNameRefreshCompletion()
        XCTAssertEqual(try refreshedConversationCount(), count)
        XCTAssertTrue(migrationFlags.bool(forKey: ConversationLaunchRepairCoordinator.conversationNameRefreshMigrationKey))
        withExtendedLifetime(coordinator) {}
    }

    // MARK: - Helpers

    private static let machineListTitle = "MTAyMjYwMTUtMjM1ODc3LTA="

    /// Holds the first save of the pass `start` begins, then begins quiescence, which must not
    /// return until that save has; the save must be made off the main thread.
    private func assertFirstSaveIsOffMainAndHoldsQuiescence(
        _ seam: LockedSaveSeam,
        file: StaticString = #filePath,
        line: UInt = #line,
        start: () -> Void,
        join: () async -> Void
    ) async throws {
        seam.holdSave(attempt: 1)
        start()
        await waitUntil(file: file, line: line) { seam.isHoldingSave }

        let accountWork: SyncRunCoordinator = self.accountWork
        let returned = QuiescenceReturn()
        let quiescence = Task {
            await accountWork.beginQuiescence()
            await returned.mark()
        }
        // HONEST SCOPE: a negative has no condition to poll for, so this is a
        // time-bounded window.
        try await Task.sleep(nanoseconds: 300_000_000)
        let returnedWhileHeld = await returned.value
        XCTAssertFalse(returnedWhileHeld, "Quiescence returned while the pass's save was still running", file: file, line: line)

        seam.releaseHeldSave()
        await quiescence.value
        await accountWork.endQuiescence()
        await join()
        XCTAssertGreaterThanOrEqual(seam.attemptCount, 1, file: file, line: line)
        XCTAssertEqual(seam.mainThreadAttemptCount, 0, "A save was made on the main thread", file: file, line: line)
    }

    /// Parks the pass `start` begins on its `wait`th sync wait (counted from 1), runs a whole
    /// account transition, lets the pass go and joins it. Copies `ChatPreviewRepairTests`'
    /// `testAccountTransitionWhileWaitingDoesNotWriteOrMarkCompletion`.
    private func transitionAccountWhileParkedOnTheSyncWait(
        wait: Int = 1,
        file: StaticString = #filePath,
        line: UInt = #line,
        start: () -> Void,
        join: () async -> Void
    ) async {
        let gate = AsyncGate()
        syncWaiter.onWaitForCurrentSyncToComplete = { [unowned self] in
            // The mock counts a wait before it runs this.
            if self.syncWaiter.waitForCurrentSyncToCompleteCalls >= wait {
                await gate.wait()
            }
        }
        start()
        await waitUntil(file: file, line: line) { self.syncWaiter.waitForCurrentSyncToCompleteCalls == wait }
        await accountWork.beginQuiescence()
        await accountWork.endQuiescence()
        await gate.open()
        // Joined before the caller checks isolation, so a later rerun cannot
        // hide a write or a completion flag of this one.
        await join()
        syncWaiter.onWaitForCurrentSyncToComplete = nil
    }

    /// Stored under the address's local part, which the refresh reads as derived from the
    /// address and replaces with the address (a human name there would be kept).
    private func makeStaleNamedConversation(email: String) -> Conversation {
        ConversationBuilder()
            .withDisplayName(String(email.prefix { $0 != "@" }))
            .visible()
            .withParticipant(PersonBuilder().withEmail(email).withDisplayName(nil).build(in: viewContext))
            .build(in: viewContext)
    }

    private func makeMachineTitledListConversation() -> Conversation {
        let conversation = ConversationBuilder()
            .asList()
            .withListId("mtaymjywmtutmjm1odc3lta=.list-id.email-newsletters.timeout.com")
            .withDisplayName(Self.machineListTitle)
            .visible()
            .withParticipant(PersonBuilder().withEmail("news@email-newsletters.timeout.com").build(in: viewContext))
            .build(in: viewContext)
        MessageBuilder()
            .withId("coordinator-list-title")
            .withSender(email: "news@email-newsletters.timeout.com", name: "Time Out")
            .withDate(Date(timeIntervalSince1970: 100))
            .inConversation(conversation)
            .build(in: viewContext)
        return conversation
    }

    /// A conversation saved for a message that never persisted: a date and no messages.
    private func makeStrandedShell() -> Conversation {
        ConversationBuilder()
            .withLastMessageDate(Date(timeIntervalSince1970: 1_700_000_000))
            .visible()
            .build(in: viewContext)
    }

    private func makeBrokenPreviewConversation(messageID: String, snippet: String) -> Conversation {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let conversation = ConversationBuilder()
            .withLastMessageDate(date)
            .visible()
            .build(in: viewContext)
        MessageBuilder()
            .withId(messageID)
            .withDate(date)
            .withSnippet(snippet)
            .inConversation(conversation)
            .build(in: viewContext)
        return conversation
    }

    /// The conversations whose stale name the refresh replaced with the address.
    private func refreshedConversationCount() throws -> Int {
        viewContext.refreshAllObjects()
        return try viewContext.fetch(Conversation.fetchRequest()).filter { $0.displayName?.contains("@") == true }.count
    }

    // MARK: - Damaged-body scan (gap-mime-decoding-i18n#5)

    /// The launch scan queues the received rows whose bodies show a wrong charset decode,
    /// newest first, then latches its flag; a second call scans nothing.
    ///
    /// Revert-check: the `bodyDamageRepairQueue.enqueue` in
    /// `ConversationLaunchRepairCoordinator.prepareAndQueueBodyDamageBatch` (dropped, nothing is
    /// queued and the flag still latches).
    func testScanForDamagedBodies_queuesMarkedReceivedRows_andLatches() async throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let conversation = ConversationBuilder().withLastMessageDate(date).visible().build(in: viewContext)
        let damaged = MessageBuilder().withId("scan-damaged").withDate(date).inConversation(conversation).build(in: viewContext)
        damaged.bodyText = "Caf\u{FFFD}"
        let clean = MessageBuilder().withId("scan-clean").withDate(date.addingTimeInterval(-60)).inConversation(conversation).build(in: viewContext)
        clean.bodyText = "Café"
        try viewContext.save()
        let coordinator = makeCoordinator()

        coordinator.scanForDamagedBodies()
        await coordinator.waitForBodyDamageScanCompletion()

        XCTAssertEqual(bodyDamageRepairQueue.next(limit: 10), ["scan-damaged"])
        XCTAssertTrue(migrationFlags.bool(forKey: ConversationLaunchRepairCoordinator.bodyDamageScanMigrationKey))

        let leasesBefore = syncWaiter.waitForCurrentSyncToCompleteCalls
        coordinator.scanForDamagedBodies()
        await coordinator.waitForBodyDamageScanCompletion()
        XCTAssertEqual(syncWaiter.waitForCurrentSyncToCompleteCalls, leasesBefore, "A latched scan does not run again")
    }

    /// A list's view model and the app's runner of the mailbox-wide passes hand the launch
    /// repair the queue their dependencies carry, and the test bundle's is in memory: in a Mac
    /// test host `.standard` is the installed app's preferences and a defaults suite a plist in
    /// its container (gap-mime-decoding-i18n#5's review). Since 2026-11-30 the scan is the app's
    /// runner's (`MailboxLaunchPassService`), and the list's coordinator runs none of it.
    ///
    /// HONEST SCOPE: the hand-overs are pinned from source; the coordinators are private.
    ///
    /// Revert-check: drop `bodyDamageRepairQueue:` from the coordinator's construction in
    /// `ConversationListViewModel.init` or `MailboxLaunchPassService`'s convenience init (the
    /// launch repair then reads `.standard`).
    func testListDependencies_carryTheRepairQueue_andTheTestBundlesIsNotStandard() throws {
        let dependencies = ConversationListDependencies.forTesting(stack: stack, viewContext: viewContext)
        XCTAssertTrue(dependencies.bodyDamageRepairQueue.storage is InMemoryBodyDamageRepairQueueStorage)

        let viewModel = try repositorySource("esc-chatmail/ViewModels/ConversationListViewModel.swift")
        XCTAssertTrue(viewModel.contains("bodyDamageRepairQueue: resolvedDependencies.bodyDamageRepairQueue"))
        let runner = try repositorySource("esc-chatmail/Services/ConversationList/MailboxLaunchPassService.swift")
        XCTAssertTrue(runner.contains("bodyDamageRepairQueue: dependencies.bodyDamageRepairQueue"))
    }

    /// - Parameter saveSeam: The passes' saves, which are made off the main actor; nil
    ///   saves through the stack.
    /// What keeps the iOS launch-repair task submitted (`LaunchRepairBackgroundTask`): a
    /// mailbox-wide pass with mailbox left to walk. A chat-preview pass whose scan has completed
    /// and that only waits for a retained failed send is not one: that waits for the user, not
    /// for time, and the task would wake the device every night for it.
    ///
    /// Revert-check: dropping the `if !checkpoint.isMainScanComplete` condition in
    /// `ConversationLaunchRepairCoordinator.hasUnfinishedMailboxWidePasses` (so any unlatched
    /// chat-preview pass counts) fails the deferred-only assertion, and dropping its
    /// `bodyDamageScanMigrationKey` term the damaged-body scan's.
    func testHasUnfinishedMailboxWidePasses_isMailboxLeftToWalk_notDeferredRetries() throws {
        let coordinator = makeCoordinator(passes: .mailboxWide)
        let previewKeys = [
            (ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey,
             ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey),
            (ConversationLaunchRepairCoordinator.blankChatPreviewBackfillMigrationKey,
             ConversationLaunchRepairCoordinator.blankChatPreviewBackfillCheckpointKey)
        ]
        XCTAssertTrue(coordinator.hasUnfinishedMailboxWidePasses(), "Nothing latched yet")

        migrationFlags.set(true, forKey: ConversationLaunchRepairCoordinator.richContentVerdictBackfillMigrationKey)
        for (flag, _) in previewKeys {
            migrationFlags.set(true, forKey: flag)
        }
        XCTAssertTrue(coordinator.hasUnfinishedMailboxWidePasses(), "The damaged-body scan alone")
        migrationFlags.set(true, forKey: ConversationLaunchRepairCoordinator.bodyDamageScanMigrationKey)
        XCTAssertFalse(
            coordinator.hasUnfinishedMailboxWidePasses(),
            "The name refresh over an empty store waits for the first sync, not for time"
        )

        _ = ConversationBuilder().visible().build(in: viewContext)
        try viewContext.save()
        XCTAssertTrue(coordinator.hasUnfinishedMailboxWidePasses(), "The name refresh, with conversations stored")
        migrationFlags.set(true, forKey: ConversationLaunchRepairCoordinator.conversationNameRefreshMigrationKey)
        XCTAssertFalse(coordinator.hasUnfinishedMailboxWidePasses())

        let (flag, checkpointKey) = previewKeys[1]
        migrationFlags.set(false, forKey: flag)
        var scanning = ChatPreviewRepair.Checkpoint.decode(nil)
        scanning.afterMessageID = "message-0400"
        migrationFlags.setString(scanning.encoded, forKey: checkpointKey)
        XCTAssertTrue(coordinator.hasUnfinishedMailboxWidePasses(), "A scan part-way")

        var deferredOnly = ChatPreviewRepair.Checkpoint.decode(nil)
        deferredOnly.isMainScanComplete = true
        deferredOnly.deferredConversations = [ChatPreviewRepair.DeferredConversation(id: UUID(), participantHash: "p|friend")]
        migrationFlags.setString(deferredOnly.encoded, forKey: checkpointKey)
        XCTAssertFalse(coordinator.hasUnfinishedMailboxWidePasses(), "A scan done, waiting on a retained send")

        migrationFlags.set(false, forKey: ConversationLaunchRepairCoordinator.richContentVerdictBackfillMigrationKey)
        XCTAssertTrue(coordinator.hasUnfinishedMailboxWidePasses())
        XCTAssertFalse(
            makeCoordinator(passes: .perLaunch).hasUnfinishedMailboxWidePasses(),
            "The list's coordinator runs none of them"
        )
    }

    private func makeCoordinator(
        makeBackgroundContext: (() -> NSManagedObjectContext)? = nil,
        saveSeam: LockedSaveSeam? = nil,
        passes: ConversationLaunchRepairCoordinator.Passes = .all,
        currentUserEmail: String = "me@example.com"
    ) -> ConversationLaunchRepairCoordinator {
        let stack: TestCoreDataStack = self.stack
        return ConversationLaunchRepairCoordinator(
            storage: StorageDependencies(
                viewContext: viewContext,
                makeBackgroundContext: makeBackgroundContext ?? { stack.newBackgroundContext() },
                saveIfNeeded: (saveSeam ?? LockedSaveSeam(stack: stack)).makeSave(),
                migrationFlags: migrationFlags,
                personCache: Dependencies.shared.personCache,
                profilePhotoResolver: Dependencies.shared.profilePhotoResolver
            ),
            conversationManager: ConversationManager(currentUserEmail: { currentUserEmail }),
            syncWaiter: syncWaiter,
            notificationCenter: notificationCenter,
            accountWorkCoordinator: accountWork,
            // Inherit the test's priority: see repairTaskPriority's doc.
            repairTaskPriority: nil,
            deviceIsConstrained: { [deviceState] in deviceState.isConstrained($0) },
            bodyDamageRepairQueue: bodyDamageRepairQueue,
            passes: passes
        )
    }

    private func fetchConversation(
        _ objectID: NSManagedObjectID
    ) throws -> Conversation {
        // The (default) test context does not auto-merge sibling saves;
        // refresh so reads reflect background-context changes persisted to
        // the store.
        let conversation = try XCTUnwrap(viewContext.existingObject(with: objectID) as? Conversation)
        viewContext.refresh(conversation, mergeChanges: false)
        return conversation
    }

    /// Production runs the preview repair at .background priority; on a loaded
    /// CI VM that worker finished ~65s after this suite released it, past the
    /// 30s deadline (testCancel_whileAwaitingSyncWaiter_leavesRepairRerunnable,
    /// PR #235's CI run). A poll never raises the worker's priority, so
    /// makeCoordinator passes `repairTaskPriority: nil` and the worker inherits
    /// the test's priority instead. The deadline stays a generous liveness
    /// bound — a green run exits at the first successful poll — and the 50ms
    /// interval keeps this MainActor fetch-and-refresh poll from contending
    /// with the repair task's own MainActor hops.
    /// The condition is checked before the deadline on every pass, so a
    /// main-thread stall longer than the timeout cannot fail a condition that
    /// came true during the stall.
    private func waitUntil(
        timeout: TimeInterval = 30.0,
        pollIntervalNanoseconds: UInt64 = 50_000_000,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @escaping @MainActor () throws -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)

        while (try? condition()) != true {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for condition", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
    }
}

/// One-shot gate: parks waiters until `open()` releases them (and every
/// later waiter). Copied shape from `ForegroundSyncCoordinatorTests`.
private actor AsyncGate {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func open() {
        guard !isOpen else { return }
        isOpen = true
        let pendingContinuations = continuations
        continuations.removeAll()
        pendingContinuations.forEach { $0.resume() }
    }
}

/// Whether a `beginQuiescence()` call has returned.
private actor QuiescenceReturn {
    private(set) var value = false

    func mark() {
        value = true
    }
}
