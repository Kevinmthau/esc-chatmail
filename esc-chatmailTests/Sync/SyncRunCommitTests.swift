import XCTest
import CoreData
@testable import esc_chatmail

/// `SyncRunCommit`'s own order (architecture review 2026-11, sync-engine#6,
/// step 3): what the final save stages and when, what runs only after it
/// succeeded, the refusal of an intermediate save once the final one has begun,
/// and the two ways each run keeps through an explicit parameter. What each
/// run commits through it is pinned by the runs' own suites
/// (`IncrementalSyncCursorTests`, `InitialSyncOrchestratorPageDurabilityTests`).
final class SyncRunCommitTests: XCTestCase {
    private var testStack: TestCoreDataStack!
    private var coreDataStack: CoreDataStack!

    private static let myEmail = "me@example.com"

    override func setUp() async throws {
        try await super.setUp()
        testStack = TestCoreDataStack(storeKind: .sqlite)
        coreDataStack = CoreDataStack(persistentContainerForTesting: testStack.persistentContainer)
        await ModificationTracker.shared.reset()
    }

    override func tearDown() async throws {
        await ModificationTracker.shared.reset()
        coreDataStack = nil
        testStack = nil
        try await super.tearDown()
    }

    /// The final save stages the counter, then the checkpoint or the cursor,
    /// then saves, and only then commits the failure tracker's success, makes
    /// the post-save writes and, past its cancellation check, the writes a
    /// cancelled run skips.
    ///
    /// HONEST SCOPE: the order only. `insideTurn` recorded before the save
    /// does not show the save is in the turn too;
    /// `testSaves_eachRunsInsideItsConversationsTurn` pins that.
    ///
    /// Revert-check: swap `stageCounter` and `stageCheckpointOrCursor` in
    /// `SyncRunCommit.finalize`, or call `trackerCommits` ahead of
    /// `saveThenCommit` there: the recorded order differs.
    @MainActor
    func testFinalize_stagesCounterThenCursor_thenSaves_thenCommitsAndWrites() async throws {
        let context = makeContext(failingFromAttempt: .max)
        let events = EventLog()
        context.onSaveAttempt = { _ in events.append("save") }
        let runCommit = await makeRunCommit(context: context)

        try await runCommit.finalize(
            stageCounter: {
                events.append("stageCounter")
                await self.stageLabel(id: "STAGED", in: context)
            },
            stageCheckpointOrCursor: { events.append("stageCheckpointOrCursor") },
            beforeSave: { events.append("beforeSave") },
            insideTurn: { events.append("insideTurn") },
            cancellationChecks: .beforeSaveAndAfterCommit(unlessCancelled: { events.append("unlessCancelled") }),
            trackerCommits: { events.append("trackerCommits") },
            postSaveWrites: { events.append("postSaveWrites") }
        )

        XCTAssertEqual(events.values, [
            "stageCounter",
            "stageCheckpointOrCursor",
            "beforeSave",
            "insideTurn",
            "save",
            "trackerCommits",
            "postSaveWrites",
            "unlessCancelled"
        ])
        let stored = await labelExists(id: "STAGED")
        XCTAssertTrue(stored, "Positive control: the staged row reached the store in the final save")
    }

    /// Every save a run makes through it runs inside the turn of the
    /// conversations it rolls up: a page's save, the flush and the final save.
    /// At each save, from inside it, a mutation of one of those conversations
    /// is started, which can run only once that conversation's turn is free:
    /// a save inside the turn finds it still waiting.
    ///
    /// Revert-check: move the `saveAsync` after the
    /// `performThrowingSyncMutation` block in `SyncRunCommit.saveFinal`, or in
    /// the `.pageRollups` or `.rollupsAndNames` case of
    /// `SyncRunCommit.saveIntermediate`: that save finds the mutation already run.
    @MainActor
    func testSaves_eachRunsInsideItsConversationsTurn() async throws {
        let conversationID = try await seedConversation()
        let serializer = ConversationRollupMutationSerializer()
        let probe = TurnProbe(serializer: serializer, conversationID: conversationID)
        let context = makeContext(failingFromAttempt: .max)
        context.onSaveAttempt = { _ in probe.observeSave() }
        let runCommit = await makeRunCommit(context: context, serializer: serializer)

        for updates in [SyncRunCommit.IntermediateUpdates.pageRollups, .rollupsAndNames] {
            await stageLabel(id: "STAGED-\(updates)", in: context)
            await ModificationTracker.shared.trackModifiedConversations(
                [conversationID],
                in: runCommit.modificationTransaction
            )
            try await runCommit.saveIntermediate(updates)
        }
        await stageLabel(id: "STAGED-FINAL", in: context)
        await ModificationTracker.shared.trackModifiedConversations(
            [conversationID],
            in: runCommit.modificationTransaction
        )
        try await runCommit.finalize(
            stageCounter: {},
            stageCheckpointOrCursor: {},
            cancellationChecks: .none,
            trackerCommits: {}
        )
        await probe.awaitMutations()

        XCTAssertEqual(context.saveAttempts, 3, "Positive control: a page's save, the flush and the final save")
        XCTAssertEqual(
            probe.observations,
            [.turnHeld, .turnHeld, .turnHeld],
            "A save ran with its conversation's turn free"
        )
    }

    /// A final save that fails commits nothing: what was staged dies with the
    /// context, neither the failure tracker's success nor a post-save write
    /// runs, and the run's rollback discards its transaction.
    ///
    /// Revert-check: `try? await self.saveFinal(...)` in `SyncRunCommit.finalize`
    /// (the failure swallowed): the tracker commit and the writes run.
    @MainActor
    func testFinalize_failedSave_runsNoCommitOrWrite_andTheRollBackDiscardsTheTransaction() async throws {
        let context = makeContext(failingFromAttempt: 1)
        let events = EventLog()
        let runCommit = await makeRunCommit(context: context)

        do {
            try await runCommit.finalize(
                stageCounter: { events.append("stageCounter") },
                stageCheckpointOrCursor: {
                    events.append("stageCheckpointOrCursor")
                    await self.stageLabel(id: "STAGED-CURSOR", in: context)
                },
                cancellationChecks: .beforeSaveAndAfterCommit(unlessCancelled: { events.append("unlessCancelled") }),
                trackerCommits: { events.append("trackerCommits") },
                postSaveWrites: { events.append("postSaveWrites") }
            )
            XCTFail("A failed final save must throw")
        } catch {
            // Expected: the scripted save failure.
        }
        await runCommit.rollBackUnlessCommitted()

        XCTAssertEqual(context.saveAttempts, 1, "Positive control: the final save was attempted")
        XCTAssertEqual(events.values, ["stageCounter", "stageCheckpointOrCursor"])
        let stored = await labelExists(id: "STAGED-CURSOR")
        XCTAssertFalse(stored, "A row staged into a failed save must not reach the store")
        let transactions = await ModificationTracker.shared.transactionCount
        XCTAssertEqual(transactions, 0, "The run's transaction was not rolled back")
    }

    /// Once the final save has begun staging, an intermediate save is refused:
    /// it would commit the counter, the checkpoint or the cursor ahead of the
    /// final save.
    ///
    /// Revert-check: the `guard phase == .open` in
    /// `SyncRunCommit.saveIntermediate`: the intermediate save runs, saving the
    /// staged row early, and nothing is refused.
    @MainActor
    func testSaveIntermediate_onceFinalizeHasBegun_isRefusedAndSavesNothing() async throws {
        let context = makeContext(failingFromAttempt: .max)
        let runCommit = await makeRunCommit(context: context)
        var refusal: Error?

        try await runCommit.finalize(
            stageCounter: {
                await self.stageLabel(id: "STAGED-COUNTER", in: context)
                do {
                    try await runCommit.saveIntermediate(.rollupsAndNames)
                } catch {
                    refusal = error
                }
            },
            stageCheckpointOrCursor: {},
            cancellationChecks: .none,
            trackerCommits: {}
        )

        XCTAssertEqual(refusal as? SyncRunCommitError, .intermediateSaveAfterFinalizeBegan)
        XCTAssertEqual(context.saveAttempts, 1, "Only the final save may save the staged row")
    }

    /// A page's save (initial sync, history recovery) claims the pending
    /// rollups alone, so a name refresh tracked before it is still the final
    /// save's; the incremental run's flush claims names too. Each run keeps its
    /// own claim through `IntermediateUpdates`.
    ///
    /// Revert-check: `.pageRollups` in `SyncRunCommit.saveIntermediate` claiming
    /// through `claimPendingConversationUpdates`: the page's save takes the name
    /// and the final save renames nothing.
    @MainActor
    func testSaveIntermediate_pageRollupsLeaveANameToTheFinalSave_theFlushClaimsIt() async throws {
        let conversationID = try await seedConversation()

        let pageCommit = await makeRunCommit(context: coreDataStack.newBackgroundContext())
        await ModificationTracker.shared.trackDisplayNameOnlyConversations(
            [conversationID],
            in: pageCommit.modificationTransaction
        )
        try await pageCommit.saveIntermediate(.pageRollups)
        let afterPage = try await pageCommit.finalize(
            stageCounter: {},
            stageCheckpointOrCursor: {},
            cancellationChecks: .none,
            trackerCommits: {}
        )

        let flushCommit = await makeRunCommit(context: coreDataStack.newBackgroundContext())
        await ModificationTracker.shared.trackDisplayNameOnlyConversations(
            [conversationID],
            in: flushCommit.modificationTransaction
        )
        try await flushCommit.saveIntermediate(.rollupsAndNames)
        let afterFlush = try await flushCommit.finalize(
            stageCounter: {},
            stageCheckpointOrCursor: {},
            cancellationChecks: .none,
            trackerCommits: {}
        )

        XCTAssertEqual(afterPage.displayNameOnlyIDs, [conversationID], "A page's save left the name to the final save")
        XCTAssertEqual(afterFlush.displayNameOnlyIDs, [], "The flush renamed it; the final save does not again")
    }

    /// The incremental run's checks: cancelled after its save, it still commits
    /// and makes the post-save writes, the save having made the staged ledger
    /// durable, then throws without the writes a cancelled run skips.
    ///
    /// Revert-check: the `checkCancellation()` after `commit()` in
    /// `SyncRunCommit.saveThenCommit`: the run returns and `unlessCancelled` runs.
    @MainActor
    func testFinalize_withChecks_cancelledAfterItsSave_commitsThenThrowsBeforeUnlessCancelled() async throws {
        let context = makeContext(failingFromAttempt: .max)
        let events = EventLog()
        let runCommit = await makeRunCommit(context: context)

        let task = Task { @MainActor in
            try await runCommit.finalize(
                stageCounter: { await self.stageLabel(id: "STAGED", in: context) },
                stageCheckpointOrCursor: {},
                cancellationChecks: .beforeSaveAndAfterCommit(unlessCancelled: { events.append("unlessCancelled") }),
                trackerCommits: {
                    events.append("trackerCommits")
                    withUnsafeCurrentTask { $0?.cancel() }
                },
                postSaveWrites: { events.append("postSaveWrites") }
            )
        }

        do {
            _ = try await task.value
            XCTFail("A run cancelled after its save must throw at the post-commit check")
        } catch is CancellationError {
            // Expected.
        }
        XCTAssertEqual(events.values, ["trackerCommits", "postSaveWrites"])
        let stored = await labelExists(id: "STAGED")
        XCTAssertTrue(stored, "Positive control: the save landed before the cancellation")
    }

    /// History recovery and initial sync have no check of their own: a run
    /// cancelled after its save returns as it always did.
    ///
    /// Revert-check: `checksCancellation = true` for `CancellationChecks.none`
    /// in `SyncRunCommit.finalize`: the run throws at the post-commit check.
    @MainActor
    func testFinalize_withoutChecks_cancelledAfterItsSave_returns() async throws {
        let context = makeContext(failingFromAttempt: .max)
        let events = EventLog()
        let runCommit = await makeRunCommit(context: context)

        let task = Task { @MainActor in
            try await runCommit.finalize(
                stageCounter: { await self.stageLabel(id: "STAGED", in: context) },
                stageCheckpointOrCursor: {},
                cancellationChecks: .none,
                trackerCommits: {
                    events.append("trackerCommits")
                    withUnsafeCurrentTask { $0?.cancel() }
                },
                postSaveWrites: { events.append("postSaveWrites") }
            )
        }

        _ = try await task.value
        XCTAssertEqual(events.values, ["trackerCommits", "postSaveWrites"])
    }

    // MARK: - Fixture

    @MainActor
    private func makeRunCommit(
        context: NSManagedObjectContext,
        serializer: ConversationRollupMutationSerializer = ConversationRollupMutationSerializer()
    ) async -> SyncRunCommit {
        await SyncRunCommit.begin(
            context: context,
            conversationManager: ConversationManager(currentUserEmail: { Self.myEmail }),
            coreDataStack: coreDataStack,
            rollupMutationSerializer: serializer
        )
    }

    /// A context on the test store that saves for real below `failingFromAttempt`.
    private func makeContext(failingFromAttempt: Int) -> ScriptedSaveContext {
        let context = ScriptedSaveContext(
            error: NSError(domain: NSCocoaErrorDomain, code: NSManagedObjectContextLockingError),
            failingFromAttempt: failingFromAttempt
        )
        context.persistentStoreCoordinator = testStack.persistentContainer.persistentStoreCoordinator
        context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        return context
    }

    private func stageLabel(id: String, in context: NSManagedObjectContext) async {
        await context.perform {
            _ = LabelBuilder().withId(id).withName(id).build(in: context)
        }
    }

    private func labelExists(id: String) async -> Bool {
        let context = coreDataStack.newBackgroundContext()
        return await context.perform {
            let request = Label.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", id)
            request.includesPendingChanges = false
            return ((try? context.count(for: request)) ?? 0) > 0
        }
    }

    private func seedConversation() async throws -> NSManagedObjectID {
        let context = coreDataStack.newBackgroundContext()
        let conversationID = try await context.perform {
            let conversation = ConversationBuilder()
                .withParticipantHash("p|sync-run-commit")
                .visible()
                .build(in: context)
            try context.obtainPermanentIDs(for: [conversation])
            return conversation.objectID
        }
        try await coreDataStack.saveAsync(context: context)
        return conversationID
    }
}

/// Whether a save ran inside a conversation's turn. At each save, from the
/// context's queue inside it, it starts a mutation of the conversation through
/// the run's serializer and waits a while for it: the mutation runs only once
/// the conversation's turn is free, so a save inside the turn finds it still
/// waiting. The mutations that waited run once the turn is released.
private final class TurnProbe: @unchecked Sendable {
    enum Observation: Equatable {
        case turnHeld
        case turnFree
    }

    /// Long enough for a free turn's mutation to run at once; a held turn's
    /// costs the full wait.
    private static let wait: DispatchTimeInterval = .milliseconds(500)

    private let serializer: ConversationRollupMutationSerializer
    private let conversationID: NSManagedObjectID
    private let lock = NSLock()
    private var recorded: [Observation] = []
    private var mutations: [Task<Void, Never>] = []

    init(serializer: ConversationRollupMutationSerializer, conversationID: NSManagedObjectID) {
        self.serializer = serializer
        self.conversationID = conversationID
    }

    /// Blocks the save that calls it for at most `wait`.
    func observeSave() {
        let ran = DispatchSemaphore(value: 0)
        let serializer = self.serializer
        let conversationID = self.conversationID
        let mutation = Task {
            await serializer.performConversationMutation(conversationIDs: [conversationID]) {
                ran.signal()
                return ()
            }
        }
        let observation: Observation = ran.wait(timeout: .now() + Self.wait) == .success
            ? .turnFree
            : .turnHeld
        lock.lock()
        recorded.append(observation)
        mutations.append(mutation)
        lock.unlock()
    }

    var observations: [Observation] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    private var startedMutations: [Task<Void, Never>] {
        lock.lock()
        defer { lock.unlock() }
        return mutations
    }

    /// Waits for every mutation started, so none outlives the test.
    func awaitMutations() async {
        for mutation in startedMutations {
            await mutation.value
        }
    }
}

/// What a test's closures ran, in order, from whichever queue ran them.
private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []

    func append(_ event: String) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
}
