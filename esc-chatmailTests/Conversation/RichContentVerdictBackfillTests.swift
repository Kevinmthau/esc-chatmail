import CoreData
import XCTest
@testable import esc_chatmail

/// Covers the launch backfill of `Message.richContentVerdict`: the batch scan in
/// `RichContentVerdictBackfill.prepareBatch`, and the pass
/// `ConversationLaunchRepairCoordinator.backfillRichContentVerdicts` drives around it (account
/// work lease, save, cursor, completion latch).
///
/// Fixtures are built and saved through the suite's `viewContext`, a main-queue context from
/// `TestCoreDataStack.makeMainQueueViewContext()`, never `stack.viewContext`, which is
/// private-queue: these `@MainActor` bodies touch it directly, and the coordinator's
/// `storage.viewContext` gets the same one. Assertions read the store through a fresh
/// background context (`storedVerdicts()`), so they see what was committed rather than what
/// this suite's registered objects hold.
@MainActor
final class RichContentVerdictBackfillTests: XCTestCase {

    private var stack: TestCoreDataStack!
    private var viewContext: NSManagedObjectContext!
    private var flags: InMemoryMigrationFlagStore!
    private var handler: HTMLContentHandler!
    private var directory: URL!
    private var notificationCenter: NotificationCenter!
    private var syncWaiter: MockForegroundSyncEngine!
    /// The device state the suite's coordinators see; unconstrained unless a test sets it.
    private let deviceState = LaunchPassDeviceStateStub()
    private var accountWork: SyncRunCoordinator!
    private var saveSeam: LockedSaveSeam!
    /// The damage scan's queue's defaults, a suite of the test's own.
    private var bodyDamageSuite: String!
    private var bodyDamageDefaults: UserDefaults!

    /// Classifies as rich: `<section>` is one of `RichContentClassifier`'s always-rich signals.
    private let richHTML = """
        <html><body><section><table role="presentation" width="100%">
        <tr><td><h1>Statement ready</h1></td></tr>
        <tr><td><p>Your monthly account statement is now available.</p></td></tr>
        <tr><td><a href="https://example.com/review">Review statement</a></td></tr>
        </table></section></body></html>
        """
    /// Classifies as text: short div-wrapped copy with no rich signal.
    private let plainHTML = "<div>See you at noon.</div>"

    private var migrationKey: String {
        ConversationLaunchRepairCoordinator.richContentVerdictBackfillMigrationKey
    }

    private var cursorKey: String {
        ConversationLaunchRepairCoordinator.richContentVerdictBackfillCursorKey
    }

    private var batchSize: Int {
        ConversationLaunchRepairCoordinator.richContentVerdictBackfillBatchSize
    }

    override func setUp() {
        super.setUp()
        // SQLite: the store-trump test needs the production store's optimistic locking, and
        // the scan's string ID ordering should be SQLite's.
        stack = TestCoreDataStack(storeKind: .sqlite)
        viewContext = stack.makeMainQueueViewContext()
        flags = InMemoryMigrationFlagStore()
        // A directory of its own: the account boundary is keyed by directory, so closing it
        // here cannot close the shared Messages directory other suites read.
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RichContentVerdictBackfillTests-\(UUID().uuidString)")
        handler = HTMLContentHandler(messagesDirectory: directory)
        // Private center: production posts .syncCompleted on .default.
        notificationCenter = NotificationCenter()
        syncWaiter = MockForegroundSyncEngine()
        accountWork = SyncRunCoordinator()
        saveSeam = LockedSaveSeam(stack: stack)
        bodyDamageSuite = "RichContentVerdictBackfillTests-\(UUID().uuidString)"
        bodyDamageDefaults = UserDefaults(suiteName: bodyDamageSuite)
    }

    override func tearDown() {
        bodyDamageDefaults?.removePersistentDomain(forName: bodyDamageSuite)
        bodyDamageDefaults = nil
        bodyDamageSuite = nil
        try? FileManager.default.removeItem(at: directory)
        saveSeam = nil
        accountWork = nil
        syncWaiter = nil
        notificationCenter = nil
        handler = nil
        directory = nil
        flags = nil
        viewContext = nil
        stack = nil
        super.tearDown()
    }

    // MARK: - Fixtures

    // HONEST SCOPE: guards this suite's fixtures, not production. Every "rich" and "not rich"
    // expectation below assumes these two classifications, so a classifier change that moves
    // either one fails here first, by name.
    func testFixtureHTML_classifiesAsRichAndAsText() {
        XCTAssertTrue(RichContentClassifier.hasGenuineRichContentAfterCleanup(richHTML))
        XCTAssertFalse(RichContentClassifier.hasGenuineRichContentAfterCleanup(plainHTML))
    }

    // MARK: - RichContentVerdictBackfill.prepareBatch

    // Revert-check: `message.storedRichContentVerdict = verdict` in
    // `RichContentVerdictBackfill.prepareBatch` (nothing is stamped without it), and the
    // `isFromMe == NO` predicate there (without it the own row is examined, stamped not rich,
    // and counted).
    func testPrepareBatch_unknownReceivedRows_stampsEachByItsStoredHTMLAndLeavesOwnRowsAlone() async throws {
        try row("004", html: richHTML, fromMe: true)
        try row("003", html: richHTML)
        try row("002", html: plainHTML)
        try row("001")
        try viewContext.save()

        let background = stack.newBackgroundContext()
        let batch = try await makeBackfill().prepareBatch(in: background, after: nil, limit: 10)

        assertBatch(batch, last: "001", stamped: 3, drained: true)
        XCTAssertTrue(stack.saveIfNeeded(context: background))
        let stored = try await storedVerdicts()
        let expected: [String: RichContentVerdict] = [
            "004": .unknown,
            "003": .rich,
            "002": .notRich,
            "001": .notRich
        ]
        XCTAssertEqual(stored, expected)
    }

    // Revert-check: the `message.storedRichContentVerdict == .unknown` test in
    // `RichContentVerdictBackfill.prepareBatch` (without it "004" and "003" are re-stamped to
    // what their HTML classifies as; the persister and the refresher own current-epoch
    // stamps), and the `storedValue / 2 == epoch` test in
    // `RichContentVerdict.init(storedValue:epoch:)` (decoding any epoch leaves "002" holding
    // another epoch's answer as a known one).
    func testPrepareBatch_currentEpochStampIsLeftAsIs_otherEpochAndInvalidValuesAreRestamped() async throws {
        let otherEpochNotRich = RichContentVerdict.notRich.storedValue(
            epoch: CacheVersioning.richContentVerdictEpoch + 1
        )
        XCTAssertEqual(
            RichContentVerdict(storedValue: otherEpochNotRich), .unknown,
            "Precondition: a value stamped under another epoch reads as unknown"
        )
        XCTAssertEqual(
            RichContentVerdict(storedValue: 1), .unknown,
            "Precondition: 1 is a value no epoch produces"
        )

        // Both current-epoch stamps are deliberately the opposite of what the row's HTML
        // classifies as, so a re-stamp is visible.
        let stampedNotRich = try row("004", html: richHTML)
        stampedNotRich.storedRichContentVerdict = .notRich
        let stampedRich = try row("003", html: plainHTML)
        stampedRich.storedRichContentVerdict = .rich
        let otherEpoch = try row("002", html: richHTML)
        otherEpoch.richContentVerdict = otherEpochNotRich
        let invalidValue = try row("001", html: plainHTML)
        invalidValue.richContentVerdict = 1
        try viewContext.save()

        let background = stack.newBackgroundContext()
        let batch = try await makeBackfill().prepareBatch(in: background, after: nil, limit: 10)

        assertBatch(batch, last: "001", stamped: 2, drained: true)
        XCTAssertTrue(stack.saveIfNeeded(context: background))
        let stored = try await storedVerdicts()
        let expected: [String: RichContentVerdict] = [
            "004": .notRich,
            "003": .rich,
            "002": .rich,
            "001": .notRich
        ]
        XCTAssertEqual(stored, expected)
    }

    // Revert-check: the descending (`internalDate`, `id`) sort, the strict `id < %@` term of
    // the cursor's keyset, and `batch.cursor = Cursor(...)` in
    // `RichContentVerdictBackfill.prepareBatch`. The suite's rows share one date, so the ID
    // decides: an ascending scan starts at "001"; `<=` re-examines "004" in the second batch,
    // which then ends at "003" having stamped one row.
    func testPrepareBatch_scansNewestFirst_andNextBatchContinuesAfterTheLastExaminedRow() async throws {
        // An own row above every received one: not examined, and it does not use up the limit.
        try row("006", fromMe: true)
        for number in 1...5 {
            try row(messageID(number))
        }
        try viewContext.save()
        let backfill = makeBackfill()
        let background = stack.newBackgroundContext()

        let first = try await backfill.prepareBatch(in: background, after: nil, limit: 2)
        assertBatch(first, last: "004", stamped: 2, drained: false)
        XCTAssertTrue(stack.saveIfNeeded(context: background))
        let afterFirst = try await storedVerdicts()
        let expectedAfterFirst: [String: RichContentVerdict] = [
            "006": .unknown,
            "005": .notRich,
            "004": .notRich,
            "003": .unknown,
            "002": .unknown,
            "001": .unknown
        ]
        XCTAssertEqual(afterFirst, expectedAfterFirst)

        let second = try await backfill.prepareBatch(in: background, after: first.cursor, limit: 2)
        assertBatch(second, last: "002", stamped: 2, drained: false)
        XCTAssertTrue(stack.saveIfNeeded(context: background))

        // Fewer rows than the limit remain: this batch drains.
        let third = try await backfill.prepareBatch(in: background, after: second.cursor, limit: 2)
        assertBatch(third, last: "001", stamped: 1, drained: true)
    }

    // Revert-check: `didDrain: messages.count < limit` in
    // `RichContentVerdictBackfill.prepareBatch`. `<=` drains on a full batch, which would
    // latch the pass with rows below the cursor never examined whenever the store holds more.
    func testPrepareBatch_exactlyLimitRowsRemain_drainsOnlyOnTheFollowingEmptyBatch() async throws {
        try row("002")
        try row("001")
        try viewContext.save()
        let backfill = makeBackfill()
        let background = stack.newBackgroundContext()

        let full = try await backfill.prepareBatch(in: background, after: nil, limit: 2)
        assertBatch(full, last: "001", stamped: 2, drained: false)
        XCTAssertTrue(stack.saveIfNeeded(context: background))

        // Nothing below the cursor: it stays where it was.
        let empty = try await backfill.prepareBatch(in: background, after: full.cursor, limit: 2)
        assertBatch(empty, last: "001", stamped: 0, drained: true)
    }

    // Revert-check: `Batch(cursor: cursor, examinedCount: messages.count, didDrain: messages.count < limit)` in
    // `RichContentVerdictBackfill.prepareBatch`, for a store with no received row at all.
    func testPrepareBatch_emptyStore_drainsImmediately() async throws {
        let batch = try await makeBackfill().prepareBatch(
            in: stack.newBackgroundContext(),
            after: nil,
            limit: 10
        )

        assertBatch(batch, last: nil, stamped: 0, drained: true)
    }

    // Revert-check: the `captureAccountGeneration()` guard that throws
    // `BackfillError.htmlStorageClosed` in `RichContentVerdictBackfill.prepareBatch`. Without
    // the throw every read answers "absent", the batch returns with its cursor advanced past
    // rows it could not evaluate, and the caller persists that cursor.
    func testPrepareBatch_htmlStorageClosed_throwsAndStampsNothing() async throws {
        try row("001", html: richHTML)
        try viewContext.save()
        handler.closeAccountWork()

        let background = stack.newBackgroundContext()
        do {
            _ = try await makeBackfill().prepareBatch(in: background, after: nil, limit: 10)
            XCTFail("A closed HTML store cannot establish any row's verdict")
        } catch RichContentVerdictBackfill.BackfillError.htmlStorageClosed {
            // Expected: the caller must not advance its cursor.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let hasChanges = await background.perform { background.hasChanges }
        XCTAssertFalse(hasChanges)
        let stored = try await storedVerdicts()
        let expected: [String: RichContentVerdict] = ["001": .unknown]
        XCTAssertEqual(stored, expected)
    }

    // Revert-check: `now` alone, in place of `min` of it and `newestReceivedDate`, as the
    // window's reference in `RichContentVerdictBackfill.prepareBatch`: with the clock 200 days
    // ahead the cutoff is after every row, the first batch drains, and nothing is stamped.
    func testPrepareBatch_deviceClockSetAhead_stillStampsTheNewestMail() async throws {
        try row("003", html: richHTML)
        try row("002", html: plainHTML)
        let old = try row("001", html: richHTML)
        old.internalDate = rowDate.addingTimeInterval(-(RichContentVerdictBackfill.recencyWindow + 86_400))
        try viewContext.save()
        var backfill = makeBackfill()
        let ahead = Date().addingTimeInterval(200 * 86_400)
        backfill.now = { ahead }
        let background = stack.newBackgroundContext()

        let batch = try await backfill.prepareBatch(in: background, after: nil, limit: 10)
        XCTAssertTrue(stack.saveIfNeeded(context: background))

        // The window spans the 90 days before the newest received row, not before the clock.
        assertBatch(batch, last: "002", stamped: 2, drained: true)
        let stored = try await storedVerdicts()
        let expected: [String: RichContentVerdict] = ["003": .rich, "002": .notRich, "001": .unknown]
        XCTAssertEqual(stored, expected)
    }

    // Revert-check: `ClassifierCandidate.undetermined` for a file that exists but does not
    // load, in `RichContentVerdictResolver.classifierCandidate` (falling through to the next
    // candidate stamps "002" not rich from its plain body), and `batch.cursor =
    // Cursor(...)` sitting outside the stamped branch of
    // `RichContentVerdictBackfill.prepareBatch` (inside it, the first batch's cursor stops at
    // "003" and the unreadable row is fetched again by every later batch).
    func testPrepareBatch_unreadableHTMLFile_leavesRowUnknownAndAdvancesPastIt() async throws {
        try row("003", html: plainHTML)
        try row("002")
        // Invalid UTF-8, written straight to disk: `saveHTML` would cache the string, and a
        // cached string is never read back from the file.
        try Data([0xC3, 0x28, 0xFF, 0xFE]).write(to: directory.appendingPathComponent("002.html"))
        try row("001")
        try viewContext.save()
        XCTAssertTrue(handler.htmlFileExists(for: "002"), "Precondition: the file exists")
        XCTAssertNil(handler.loadHTML(for: "002"), "Precondition: and cannot be read")
        let backfill = makeBackfill()
        let background = stack.newBackgroundContext()

        let first = try await backfill.prepareBatch(in: background, after: nil, limit: 2)
        assertBatch(first, last: "002", stamped: 1, drained: false)
        XCTAssertTrue(stack.saveIfNeeded(context: background))

        let second = try await backfill.prepareBatch(in: background, after: first.cursor, limit: 2)
        assertBatch(second, last: "001", stamped: 1, drained: true)
        XCTAssertTrue(stack.saveIfNeeded(context: background))

        let stored = try await storedVerdicts()
        let expected: [String: RichContentVerdict] = [
            "003": .notRich,
            "002": .unknown,
            "001": .notRich
        ]
        XCTAssertEqual(stored, expected)
    }

    // A row that names a body whose file is gone (not brought back by a device restore, or
    // evicted) has a body to fetch again. The backfill writes no verdict from its plain text
    // and moves past it; the bubble load publishes what the row stores until the body is back.
    //
    // Revert-check: `noCandidate(for:)` in `RichContentVerdictResolver.classifierCandidate`
    // answering `.none`. "002" is then stamped not rich from its plain body.
    func testPrepareBatch_bodyFileGoneButNamedByStorageURI_leavesRowUnknownAndAdvancesPastIt() async throws {
        try row("003", html: plainHTML)
        try row("002", html: richHTML)
        try row("001")
        try viewContext.save()
        handler.deleteHTML(for: "002")
        XCTAssertFalse(handler.htmlFileExists(for: "002"), "Precondition: the body is gone")
        let backfill = makeBackfill()
        let background = stack.newBackgroundContext()

        let batch = try await backfill.prepareBatch(in: background, after: nil, limit: 5)
        assertBatch(batch, last: "001", stamped: 2, drained: true)
        XCTAssertTrue(stack.saveIfNeeded(context: background))

        let stored = try await storedVerdicts()
        let expected: [String: RichContentVerdict] = [
            "003": .notRich,
            "002": .unknown,
            "001": .notRich
        ]
        XCTAssertEqual(stored, expected)
    }

    // MARK: - ConversationLaunchRepairCoordinator.backfillRichContentVerdicts

    // Revert-check: the cursor and latch writes after a saved batch in
    // `ConversationLaunchRepairCoordinator.prepareAndSaveRichContentVerdictBatch` (a batch
    // that does not drain persists its cursor; the draining one sets the flag and clears the
    // cursor), and the `richContentVerdictBackfillMigrationKey` guard in
    // `backfillRichContentVerdicts` (without it the second call scans again and stamps the
    // late row).
    func testCoordinatorBackfill_stampsEveryReceivedRowThenLatchesAndClearsCursor_secondCallIsANoOp() async throws {
        // Two more received rows than one batch holds: the first batch fills and persists a
        // cursor, the second drains.
        let ownID = messageID(batchSize + 3)
        let richID = messageID(batchSize + 2)
        try row(ownID, html: richHTML, fromMe: true)
        try row(richID, html: richHTML)
        var expected: [String: RichContentVerdict] = [ownID: .unknown, richID: .rich]
        for number in 1...(batchSize + 1) {
            try row(messageID(number))
            expected[messageID(number)] = .notRich
        }
        try viewContext.save()

        let repair = makeCoordinator()
        repair.backfillRichContentVerdicts()
        await joinBackfill(repair)

        XCTAssertTrue(flags.bool(forKey: migrationKey))
        XCTAssertNil(flags.string(forKey: cursorKey))
        XCTAssertEqual(
            flags.stringWriteCount(forKey: cursorKey), 2,
            "One cursor write after the full batch, then the clear"
        )
        XCTAssertEqual(syncWaiter.waitForCurrentSyncToCompleteCalls, 2, "One sync wait per batch")
        let stored = try await storedVerdicts()
        XCTAssertEqual(stored, expected)

        // A row that turns up unstamped after the latch stays that way: the persister stamps
        // what it writes, and a bubble load re-stamps anything it finds unknown.
        let lateID = messageID(batchSize + 4)
        try row(lateID)
        try viewContext.save()
        expected[lateID] = .unknown

        repair.backfillRichContentVerdicts()
        await joinBackfill(repair)

        XCTAssertEqual(syncWaiter.waitForCurrentSyncToCompleteCalls, 2)
        let afterSecondCall = try await storedVerdicts()
        XCTAssertEqual(afterSecondCall, expected)
        withExtendedLifetime(repair) {}
    }

    /// A row an earlier launch died classifying three times stays unknown, its
    /// bubble then classifies it on load as before; the rest are stamped and
    /// the pass latches.
    /// Revert-check: the `rowQuarantine?.isQuarantined` test in
    /// `RichContentVerdictBackfill.prepareBatch` (the row is then stamped), and
    /// `beginRow`/`endRow` around the verdict (no mark is written).
    func testCoordinatorBackfill_rowAnEarlierLaunchDiedOnThreeTimes_staysUnknownAndThePassLatches() async throws {
        try row("003", html: richHTML)
        try row("002", html: richHTML)
        try row("001", html: plainHTML)
        try viewContext.save()
        flags.setString("002\n002", forKey: LaunchPassRowQuarantine.deathsKey(forPassKey: migrationKey))
        flags.setString("an-earlier-launch|002", forKey: LaunchPassRowQuarantine.inFlightKey(forPassKey: migrationKey))

        let repair = makeCoordinator()
        repair.backfillRichContentVerdicts()
        await joinBackfill(repair)

        XCTAssertTrue(flags.bool(forKey: migrationKey))
        let stored = try await storedVerdicts()
        XCTAssertEqual(stored, ["003": .rich, "002": .unknown, "001": .notRich])
        XCTAssertEqual(flags.string(forKey: LaunchPassRowQuarantine.quarantineKey(forPassKey: migrationKey)), "002")
        XCTAssertNil(flags.string(forKey: LaunchPassRowQuarantine.inFlightKey(forPassKey: migrationKey)))
        XCTAssertEqual(
            flags.stringWriteCount(forKey: LaunchPassRowQuarantine.inFlightKey(forPassKey: migrationKey)), 6,
            "This test's own mark, its clearing, then each classified row marked and cleared"
        )
        withExtendedLifetime(repair) {}
    }

    // Deliberate, unlike `repairMissingConversationPreviews`, which stays armed on an empty
    // store: every row the current build ingests is stamped as it is written, so a fresh
    // install that latches here leaves nothing behind.
    // Revert-check: the `batch.didDrain` branch of
    // `ConversationLaunchRepairCoordinator.prepareAndSaveRichContentVerdictBatch`, which
    // latches without a store-has-rows gate.
    func testCoordinatorBackfill_emptyStore_latches() async {
        let repair = makeCoordinator()
        repair.backfillRichContentVerdicts()
        await joinBackfill(repair)

        XCTAssertTrue(flags.bool(forKey: migrationKey))
        XCTAssertNil(flags.string(forKey: cursorKey))
        withExtendedLifetime(repair) {}
    }

    // Revert-check: `ConversationLaunchRepairCoordinator.prepareAndSaveRichContentVerdictBatch`
    // running outside `conversationMutationSerializer.performCleanupSensitiveMutation`
    // (contrast `runChatPreviewPass`). Routed through the gate, the batch queues behind the
    // hold below and the pass cannot latch until it is released, so the bounded wait fails.
    func testCoordinatorBackfill_cleanupSensitiveGateHeld_stillCompletes() async throws {
        try row("001", html: richHTML)
        try viewContext.save()
        let serializer = ConversationRollupMutationSerializer()
        let holdStarted = VerdictBackfillGate()
        let releaseHold = VerdictBackfillGate()
        // Stands in for an optimistic send, or a maintenance pass, holding the gate.
        let hold = Task {
            await serializer.performCleanupSensitiveMutation {
                await holdStarted.open()
                await releaseHold.wait()
            }
        }
        await holdStarted.wait()

        let repair = makeCoordinator(serializer: serializer)
        repair.backfillRichContentVerdicts()
        // A bounded poll, not a join: a pass waiting on the gate would never finish while
        // the hold is open, and joining it would hang the run instead of failing the test.
        await waitUntil("the backfill latches while the cleanup-sensitive gate is held") {
            self.flags.bool(forKey: self.migrationKey)
        }
        let storedWhileHeld = try await storedVerdicts()

        await releaseHold.open()
        await hold.value
        await joinBackfill(repair)

        let expected: [String: RichContentVerdict] = ["001": .rich]
        XCTAssertEqual(storedWhileHeld, expected)
        withExtendedLifetime(repair) {}
    }

    // Revert-check: `RichContentVerdictBackfill` being its own type rather than a
    // `ChatPreviewRepair.Pass`: `prepareBatch` never reads `OutboundSendMutationRecord`.
    // Under the preview passes' deferral this row is skipped and the pass stays unlatched for
    // as long as the send is retained.
    func testCoordinatorBackfill_conversationWithPendingSend_isStampedAndPassLatches() async throws {
        let received = try row("001", html: richHTML)
        let record = viewContext.insertTestObject(OutboundSendMutationRecord.self)
        record.id = "pending-send"
        record.createdAt = Date()
        record.conversationId = received.conversation?.id
        XCTAssertNotNil(record.conversationId, "Precondition: the record names the row's conversation")
        try viewContext.save()

        let repair = makeCoordinator()
        repair.backfillRichContentVerdicts()
        await joinBackfill(repair)

        let stored = try await storedVerdicts()
        let expected: [String: RichContentVerdict] = ["001": .rich]
        XCTAssertEqual(stored, expected)
        XCTAssertTrue(flags.bool(forKey: migrationKey))
        withExtendedLifetime(repair) {}
    }

    // Revert-check: the `saveOffMainActor(context, using: storage.saveIfNeeded)` term of the
    // guard in `ConversationLaunchRepairCoordinator.prepareAndSaveRichContentVerdictBatch`.
    // With the save's result ignored the first batch persists its cursor, the loop goes on to
    // a second batch, and that one latches the flag over rows that were never stamped. The
    // second run on the same coordinator also needs the `defer` that clears
    // `isRichContentVerdictBackfillRunning`.
    func testCoordinatorBackfill_failedSave_doesNotAdvanceCursorOrLatch_andNextRunStamps() async throws {
        // More than one batch, so a cursor would be written if the failed batch counted.
        let count = batchSize + 2
        for number in 1...count {
            try row(messageID(number))
        }
        try viewContext.save()
        saveSeam.setFailsSaves(true)
        let repair = makeCoordinator()

        repair.backfillRichContentVerdicts()
        await joinBackfill(repair)

        XCTAssertEqual(saveSeam.attemptCount, 1, "The run stops at the first failed batch")
        XCTAssertFalse(flags.bool(forKey: migrationKey))
        XCTAssertEqual(flags.stringWriteCount(forKey: cursorKey), 0)
        let afterFailure = try await storedVerdicts()
        XCTAssertEqual(afterFailure.count, count)
        XCTAssertTrue(afterFailure.values.allSatisfy { $0 == .unknown })

        saveSeam.setFailsSaves(false)
        repair.backfillRichContentVerdicts()
        await joinBackfill(repair)

        XCTAssertTrue(flags.bool(forKey: migrationKey))
        XCTAssertNil(flags.string(forKey: cursorKey))
        let afterRetry = try await storedVerdicts()
        XCTAssertEqual(afterRetry.count, count)
        XCTAssertTrue(afterRetry.values.allSatisfy { $0 == .notRich })
        withExtendedLifetime(repair) {}
    }

    // Revert-check: the unconditional `await accountWorkCoordinator.endRun(lease)` in
    // `ConversationLaunchRepairCoordinator.runRichContentVerdictBackfill`. Released only for a
    // batch that saved, the lease of a failed batch stays held and every later sign-out parks
    // in `beginQuiescence()`.
    func testCoordinatorBackfill_failedBatch_releasesItsAccountWorkLease() async throws {
        try row("001")
        try viewContext.save()
        saveSeam.setFailsSaves(true)
        let repair = makeCoordinator()

        repair.backfillRichContentVerdicts()
        await joinBackfill(repair)
        XCTAssertEqual(saveSeam.attemptCount, 1, "Precondition: the batch reached its save under a lease")

        await completeAccountTransition()
        withExtendedLifetime(repair) {}
    }

    // Revert-check: the `catch` in
    // `ConversationLaunchRepairCoordinator.prepareAndSaveRichContentVerdictBatch` returning
    // nil for `RichContentVerdictBackfill.BackfillError.htmlStorageClosed`, and `prepareBatch`
    // throwing it. A batch that returned normally here would drain, latch the pass, and
    // strand the row unknown for good.
    func testCoordinatorBackfill_htmlStorageClosed_doesNotLatch_andStampsOnceReopened() async throws {
        try row("001", html: richHTML)
        try viewContext.save()
        handler.closeAccountWork()
        let repair = makeCoordinator()

        repair.backfillRichContentVerdicts()
        await joinBackfill(repair)

        XCTAssertFalse(flags.bool(forKey: migrationKey))
        XCTAssertEqual(flags.stringWriteCount(forKey: cursorKey), 0)
        XCTAssertEqual(saveSeam.attemptCount, 0, "A refused batch has nothing to save")

        try handler.reopenAccountWork()
        repair.backfillRichContentVerdicts()
        await joinBackfill(repair)

        XCTAssertTrue(flags.bool(forKey: migrationKey))
        let stored = try await storedVerdicts()
        let expected: [String: RichContentVerdict] = ["001": .rich]
        XCTAssertEqual(stored, expected)
        withExtendedLifetime(repair) {}
    }

    // Revert-check: dropping the `internalDate >= %@` term from `RichContentVerdictBackfill.prepareBatch` stamps the row older than the window.
    func testCoordinatorBackfill_stampsOnlyTheRecencyWindow_andLatchesWhenItDrains() async throws {
        // Measured back from the newest received row, an hour old here.
        let old = try row("001", html: richHTML)
        old.internalDate = Date(timeIntervalSinceNow: -(RichContentVerdictBackfill.recencyWindow + 86_400))
        let edge = try row("002", html: richHTML)
        edge.internalDate = Date(timeIntervalSinceNow: -(RichContentVerdictBackfill.recencyWindow - 86_400))
        let newest = try row("003", html: richHTML)
        newest.internalDate = Date(timeIntervalSinceNow: -3_600)
        try viewContext.save()
        latchEarlierLaunchPasses()
        let repair = makeCoordinator()

        repair.backfillRichContentVerdicts()
        await joinBackfill(repair)

        XCTAssertTrue(flags.bool(forKey: migrationKey))
        let stored = try await storedVerdicts()
        // The old row stays unknown, never guessed, until a bubble load stamps it.
        let expected: [String: RichContentVerdict] = ["001": .unknown, "002": .rich, "003": .rich]
        XCTAssertEqual(stored, expected)
        withExtendedLifetime(repair) {}
    }

    // Revert-check: dropping `!stopsForDeviceState(.mailboxWalk)` from the guard in `runRichContentVerdictBackfill` runs the second batch under Low Power Mode, drains and latches.
    func testCoordinatorBackfill_lowPowerModeBetweenBatches_stopsWithItsCursorKept_andResumes() async throws {
        let count = batchSize + 2
        for number in 1...count {
            try row(messageID(number))
        }
        try viewContext.save()
        latchEarlierLaunchPasses()
        // The first batch's ask passes; by the second batch's Low Power Mode is on.
        deviceState.change(afterAnswers: 1, lowPowerMode: true)
        let repair = makeCoordinator()

        repair.backfillRichContentVerdicts()
        await joinBackfill(repair)

        XCTAssertFalse(flags.bool(forKey: migrationKey))
        XCTAssertEqual(
            RichContentVerdictBackfill.Cursor.decode(flags.string(forKey: cursorKey))?.messageID,
            messageID(count - batchSize + 1),
            "The first batch's cursor is kept"
        )
        let afterStop = try await storedVerdicts()
        XCTAssertEqual(afterStop.values.filter { $0 == .unknown }.count, 2)

        deviceState.setLowPowerMode(false)
        repair.backfillRichContentVerdicts()
        await joinBackfill(repair)
        XCTAssertTrue(flags.bool(forKey: migrationKey))
        let afterResume = try await storedVerdicts()
        XCTAssertEqual(afterResume.values.filter { $0 == .unknown }.count, 0)
        withExtendedLifetime(repair) {}
    }

    // Revert-check: the account work request made once per run in
    // `ConversationLaunchRepairCoordinator.backfillRichContentVerdicts` and checked by
    // `acquireAccountWorkLease(kind:for:)` before every batch. A request re-made after the
    // sync wait is granted a lease in the next account, so the old run stamps that account's
    // rows from the old cursor and latches. The transition completing at all also needs
    // `endRun(lease)` after the first batch: quiescence drains leases.
    func testCoordinatorBackfill_accountTransitionBetweenBatches_stopsWithoutLatchingAndHoldsNoLease() async throws {
        let count = batchSize + 2
        for number in 1...count {
            try row(messageID(number))
        }
        try viewContext.save()
        // The first batch's sync wait passes; the second parks, with the first batch saved.
        let gate = VerdictBackfillGate(freePasses: 1)
        syncWaiter.onWaitForCurrentSyncToComplete = { await gate.wait() }
        let repair = makeCoordinator()
        repair.backfillRichContentVerdicts()
        await waitUntil("the second batch waits for sync") {
            self.syncWaiter.waitForCurrentSyncToCompleteCalls == 2
        }

        let transitioned = await completeAccountTransition()
        await gate.open()
        // A transition that never finished has already failed the test, and it leaves the
        // coordinator quiescing, so nothing below could say anything about the run.
        guard transitioned else { return }
        // Join the original worker before checking isolation, so the retry below cannot
        // hide an unsafe write or a latch.
        await joinBackfill(repair)

        // The first batch examined the newest `batchSize` rows; the two oldest are below it.
        let firstBatchCursor = messageID(count - batchSize + 1)
        var expected: [String: RichContentVerdict] = [:]
        for number in 1...count {
            let wasExamined = number > count - batchSize
            let verdict: RichContentVerdict = wasExamined ? .notRich : .unknown
            expected[messageID(number)] = verdict
        }
        XCTAssertFalse(flags.bool(forKey: migrationKey))
        XCTAssertEqual(RichContentVerdictBackfill.Cursor.decode(flags.string(forKey: cursorKey))?.messageID, firstBatchCursor)
        XCTAssertEqual(saveSeam.attemptCount, 1, "Only the batch before the transition may save")
        let afterTransition = try await storedVerdicts()
        XCTAssertEqual(afterTransition, expected)

        // The next run makes its own request and resumes below the cursor.
        syncWaiter.onWaitForCurrentSyncToComplete = nil
        repair.backfillRichContentVerdicts()
        await joinBackfill(repair)

        XCTAssertTrue(flags.bool(forKey: migrationKey))
        XCTAssertNil(flags.string(forKey: cursorKey))
        let afterResume = try await storedVerdicts()
        XCTAssertEqual(afterResume.count, count)
        XCTAssertTrue(afterResume.values.allSatisfy { $0 == .notRich })
        withExtendedLifetime(repair) {}
    }

    // Revert-check: `context.mergePolicy = NSMergeByPropertyStoreTrumpMergePolicy` in
    // `ConversationLaunchRepairCoordinator.prepareAndSaveRichContentVerdictBatch`. The
    // fixture's contexts come with object-trump, as `CoreDataStack`'s do, and under it the
    // batch's older "not rich" overwrites the verdict the other writer just committed.
    // HONEST SCOPE: the competing write is injected at the save seam, the one point between
    // a batch's fetch and its save this suite can reach deterministically. A writer landing
    // while `prepareBatch` is still classifying is the same conflict to Core Data (a row
    // snapshot older than the store's) but is not interleaved here.
    func testCoordinatorBackfill_verdictCommittedByAnotherWriterBeforeTheBatchSaves_survives() async throws {
        try row("002", html: plainHTML)
        try row("001", html: plainHTML)
        try viewContext.save()
        // Stands in for sync or the refresher: by the time the seam runs, the batch has
        // fetched "001" unknown and classified it as text.
        let competing = CompetingVerdictStamp(stack: stack, messageID: "001", verdict: .rich)
        saveSeam.runBeforeNextSave { competing.commit() }
        let repair = makeCoordinator()

        repair.backfillRichContentVerdicts()
        await joinBackfill(repair)

        XCTAssertTrue(competing.didCommit, "Precondition: the competing write committed")
        let stored = try await storedVerdicts()
        // "002" proves the same save carried the batch's own stamps.
        let expected: [String: RichContentVerdict] = ["002": .notRich, "001": .rich]
        XCTAssertEqual(stored, expected)
        XCTAssertTrue(flags.bool(forKey: migrationKey))
        withExtendedLifetime(repair) {}
    }

    // Revert-check: `saveOffMainActor` in `ConversationLaunchRepairCoordinator`. Calling
    // `storage.saveIfNeeded(context)` directly, as the other passes did until 2026-11-29,
    // runs this pass's save (one per batch, mailbox-wide) on the main thread.
    func testCoordinatorBackfill_savesOffTheMainThread() async throws {
        try row("001")
        try viewContext.save()
        let repair = makeCoordinator()

        repair.backfillRichContentVerdicts()
        await joinBackfill(repair)

        XCTAssertEqual(saveSeam.attemptCount, 1)
        XCTAssertEqual(saveSeam.mainThreadAttemptCount, 0)
        withExtendedLifetime(repair) {}
    }

    // Revert-check: `var cursor = RichContentVerdictBackfill.Cursor.decode(...)` of
    // `Self.richContentVerdictBackfillCursorKey` in
    // `ConversationLaunchRepairCoordinator.runRichContentVerdictBackfill`. Starting from nil
    // rescans the mailbox from the top and stamps "004" and "003".
    func testCoordinatorBackfill_inheritedCursor_scansOnlyBelowItAndStillLatches() async throws {
        for number in 1...4 {
            try row(messageID(number))
        }
        try viewContext.save()
        flags.setString(RichContentVerdictBackfill.Cursor(internalDate: rowDate, messageID: "003").encoded, forKey: cursorKey)
        let repair = makeCoordinator()

        repair.backfillRichContentVerdicts()
        await joinBackfill(repair)

        let stored = try await storedVerdicts()
        // The cursor is the last row already examined, so "003" itself is not scanned again.
        let expected: [String: RichContentVerdict] = [
            "004": .unknown,
            "003": .unknown,
            "002": .notRich,
            "001": .notRich
        ]
        XCTAssertEqual(stored, expected)
        XCTAssertTrue(flags.bool(forKey: migrationKey))
        XCTAssertNil(flags.string(forKey: cursorKey))
        withExtendedLifetime(repair) {}
    }

    // Revert-check: the `defer` clearing `isRichContentVerdictBackfillRunning` in
    // `ConversationLaunchRepairCoordinator.backfillRichContentVerdicts`. Without it the
    // cancelled run leaves the guard set and no repeat call ever starts a second run.
    // HONEST SCOPE: "a cancelled run stamps nothing" is held by more than one guard (the
    // `Task.isCancelled` check after the sync wait, and the one that opens
    // `prepareAndSaveRichContentVerdictBatch`), so removing either alone does not fail this.
    func testCancel_whileWaitingForSync_stampsNothingAndLeavesBackfillRerunnable() async throws {
        try row("001", html: richHTML)
        try viewContext.save()
        let firstRunGate = VerdictBackfillGate()
        syncWaiter.onWaitForCurrentSyncToComplete = { await firstRunGate.wait() }
        let repair = makeCoordinator()
        repair.backfillRichContentVerdicts()
        await waitUntil("the first run waits for sync") {
            self.syncWaiter.waitForCurrentSyncToCompleteCalls == 1
        }

        repair.cancel()
        // The rerun parks on a gate of its own, so what the cancelled run left behind can
        // be read before the rerun stamps anything.
        let rerunGate = VerdictBackfillGate()
        syncWaiter.onWaitForCurrentSyncToComplete = { await rerunGate.wait() }
        await firstRunGate.open()
        // A repeat call starts a run only once the cancelled one has exited and cleared the
        // running guard, and that run's sync wait is the second one.
        await waitUntil("a rerun starts once the cancelled run has exited") {
            repair.backfillRichContentVerdicts()
            return self.syncWaiter.waitForCurrentSyncToCompleteCalls >= 2
        }

        XCTAssertFalse(flags.bool(forKey: migrationKey))
        XCTAssertEqual(flags.stringWriteCount(forKey: cursorKey), 0)
        XCTAssertEqual(saveSeam.attemptCount, 0)
        let afterCancel = try await storedVerdicts()
        let expectedAfterCancel: [String: RichContentVerdict] = ["001": .unknown]
        XCTAssertEqual(afterCancel, expectedAfterCancel)

        await rerunGate.open()
        await joinBackfill(repair)

        XCTAssertTrue(flags.bool(forKey: migrationKey))
        let afterRerun = try await storedVerdicts()
        let expectedAfterRerun: [String: RichContentVerdict] = ["001": .rich]
        XCTAssertEqual(afterRerun, expectedAfterRerun)
        withExtendedLifetime(repair) {}
    }

    // Revert-check: `richContentVerdictBackfillCursorKey` staying out of
    // `ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKeys`. Conversation
    // maintenance decodes every key in that list as a `ChatPreviewRepair.Checkpoint` to find
    // deferred conversations; this cursor is an encoded date and message ID, and the pass
    // defers none.
    func testCursorKey_isNotAChatPreviewCheckpointKey() {
        let checkpointKeys = ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKeys
        XCTAssertFalse(checkpointKeys.contains(cursorKey))
        XCTAssertFalse(checkpointKeys.contains(ConversationLaunchRepairCoordinator.legacyRichContentVerdictBackfillCursorKey))
        XCTAssertNotEqual(cursorKey, ConversationLaunchRepairCoordinator.legacyRichContentVerdictBackfillCursorKey)
    }

    // Revert-check: the clear of `legacyRichContentVerdictBackfillCursorKey` at the start of
    // `ConversationLaunchRepairCoordinator.runRichContentVerdictBackfill` leaves the scan-by-ID
    // cursor in the preferences, where a later reader could take it for the current one.
    func testCoordinatorBackfill_legacyIDCursor_isClearedAndTheScanStartsFromTheNewestRow() async throws {
        for number in 1...4 {
            try row(messageID(number))
        }
        try viewContext.save()
        let legacyKey = ConversationLaunchRepairCoordinator.legacyRichContentVerdictBackfillCursorKey
        flags.setString("003", forKey: legacyKey)
        let repair = makeCoordinator()

        repair.backfillRichContentVerdicts()
        await joinBackfill(repair)

        XCTAssertNil(flags.string(forKey: legacyKey))
        XCTAssertTrue(flags.bool(forKey: migrationKey))
        // The ID cursor is no position in the scan by date: "004" and "003" are stamped too.
        let stored = try await storedVerdicts()
        let expected: [String: RichContentVerdict] = [
            "004": .notRich,
            "003": .notRich,
            "002": .notRich,
            "001": .notRich
        ]
        XCTAssertEqual(stored, expected)
        withExtendedLifetime(repair) {}
    }

    // Revert-check: `NSSortDescriptor(key: "id", ascending: false, selector:
    // #selector(NSString.localizedStandardCompare(_:)))` in place of the plain ID sort in
    // `RichContentVerdictBackfill.prepareBatch`. The keyset's `id < %@` compares the stored
    // strings byte by byte on SQLite, and a sort that compares them otherwise skips a row of
    // the shared date (`a1`) at a batch's edge.
    func testPrepareBatch_rowsOfOneDate_onASQLiteStore_areEachReadOnceAcrossBatchBoundaries() async throws {
        let sqlite = TestCoreDataStack(storeKind: .sqlite)
        let context = sqlite.makeMainQueueViewContext()
        // Their byte order and a case-insensitive order differ.
        for id in ["c3", "b2", "a1", "B1", "A2"] {
            let conversation = ConversationBuilder().build(in: context)
            MessageBuilder().withId(id).withDate(rowDate).inConversation(conversation).build(in: context)
        }
        // And one row a minute older, across a change of date.
        let older = ConversationBuilder().build(in: context)
        MessageBuilder().withId("z9").withDate(rowDate.addingTimeInterval(-60)).inConversation(older).build(in: context)
        try context.save()
        let backfill = makeBackfill()
        let background = sqlite.newBackgroundContext()

        var cursor: RichContentVerdictBackfill.Cursor?
        var examined = 0
        for _ in 0..<10 {
            let batch = try await backfill.prepareBatch(in: background, after: cursor, limit: 2)
            XCTAssertTrue(sqlite.saveIfNeeded(context: background))
            examined += batch.examinedCount
            cursor = batch.cursor
            if batch.didDrain { break }
        }

        XCTAssertEqual(examined, 6, "A row was skipped or read twice")
        let unstamped = try await background.perform {
            try background.fetch(Message.fetchRequest()).filter { $0.storedRichContentVerdict == .unknown }.map(\.id)
        }
        XCTAssertEqual(unstamped, [])
        withExtendedLifetime(sqlite) {}
    }

    // MARK: - Triggers

    // Revert-check: `backfillRichContentVerdicts()` in
    // `ConversationLaunchRepairCoordinator.runLaunchRepairsIfNeeded`, as a task of its own.
    // Run as a third pass inside `repairPersistedChatPreviews` it never starts here: that
    // function returns early once both preview flags are latched, which they are on every
    // device that upgrades to this build.
    func testRunLaunchRepairsIfNeeded_previewPassesAlreadyLatched_stillRunsBackfill() async throws {
        try row("001", html: richHTML)
        try viewContext.save()
        latchEarlierLaunchPasses()
        let repair = makeCoordinator()

        repair.runLaunchRepairsIfNeeded()
        await joinBackfill(repair)

        XCTAssertTrue(flags.bool(forKey: migrationKey))
        let stored = try await storedVerdicts()
        let expected: [String: RichContentVerdict] = ["001": .rich]
        XCTAssertEqual(stored, expected)
        withExtendedLifetime(repair) {}
    }

    // Revert-check: `self.backfillRichContentVerdicts()` in the `.syncCompleted` sink of
    // `ConversationLaunchRepairCoordinator.bindSyncCompletionRepairRearm`. A run that a
    // failed save or an account transition stopped has no other retry before the next launch.
    func testSyncCompleted_onInjectedCenter_runsBackfill() async throws {
        try row("001", html: richHTML)
        try viewContext.save()
        latchEarlierLaunchPasses()
        // Constructed only, never poked: the posted notification is the sole trigger.
        let repair = makeCoordinator()

        notificationCenter.post(name: .syncCompleted, object: nil)

        await waitUntil("the sync-completion re-arm runs the backfill to its latch") {
            self.flags.bool(forKey: self.migrationKey)
        }
        await joinBackfill(repair)
        let stored = try await storedVerdicts()
        let expected: [String: RichContentVerdict] = ["001": .rich]
        XCTAssertEqual(stored, expected)
        withExtendedLifetime(repair) {}
    }

    // MARK: - Helpers

    private func assertBatch(
        _ batch: RichContentVerdictBackfill.Batch,
        last: String?,
        stamped: Int,
        drained: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(batch.lastMessageID, last, "The cursor's row", file: file, line: line)
        XCTAssertEqual(batch.stampedCount, stamped, "Rows stamped", file: file, line: line)
        XCTAssertEqual(batch.didDrain, drained, "Drained", file: file, line: line)
    }

    private func makeBackfill() -> RichContentVerdictBackfill {
        RichContentVerdictBackfill(htmlContentHandler: handler)
    }

    private func messageID(_ number: Int) -> String {
        String(format: "%03d", number)
    }

    /// One date for every row the suite builds, inside the backfill's window: the scan's
    /// order among them is then their IDs', which the tests' expectations name.
    private let rowDate = Date(timeIntervalSinceNow: -3_600)

    /// A received row (unless `fromMe`) in a conversation of its own, with `html` stored
    /// under its message ID and named by `bodyStorageURI`. Its default body and snippet are
    /// plain prose, so a row without HTML resolves to not rich.
    @discardableResult
    private func row(_ id: String, html: String? = nil, fromMe: Bool = false) throws -> Message {
        let conversation = ConversationBuilder().build(in: viewContext)
        let builder = MessageBuilder().withId(id).withDate(rowDate).inConversation(conversation)
        let message = (fromMe ? builder.fromMe() : builder).build(in: viewContext)
        if let html {
            message.bodyStorageURI = try XCTUnwrap(handler.saveHTML(html, for: id)).absoluteString
        }
        return message
    }

    /// The persisted verdict of every message, keyed by ID, read through a fresh context.
    private func storedVerdicts() async throws -> [String: RichContentVerdict] {
        let context = stack.newBackgroundContext()
        let verdicts: [String: RichContentVerdict] = try await context.perform {
            let request = Message.fetchRequest()
            var result: [String: RichContentVerdict] = [:]
            for message in try context.fetch(request) {
                result[message.id] = message.storedRichContentVerdict
            }
            return result
        }
        return verdicts
    }

    /// An already-upgraded device: the name refresh and both persisted-preview passes
    /// latched long ago, so of the flag-gated passes only the backfill has work.
    private func latchEarlierLaunchPasses() {
        flags.set(true, forKey: ConversationLaunchRepairCoordinator.conversationNameRefreshMigrationKey)
        flags.set(true, forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey)
        flags.set(true, forKey: ConversationLaunchRepairCoordinator.blankChatPreviewBackfillMigrationKey)
        flags.set(true, forKey: ConversationLaunchRepairCoordinator.bodyDamageScanMigrationKey)
    }

    /// Every save goes through `saveSeam`, and every collaborator is the suite's own, so no
    /// run takes a lease on `SyncRunCoordinator.shared` or reads the real Messages directory.
    private func makeCoordinator(
        serializer: ConversationRollupMutationSerializer? = nil
    ) -> ConversationLaunchRepairCoordinator {
        let stack: TestCoreDataStack = self.stack
        return ConversationLaunchRepairCoordinator(
            storage: StorageDependencies(
                viewContext: viewContext,
                makeBackgroundContext: { stack.newBackgroundContext() },
                saveIfNeeded: saveSeam.makeSave(),
                migrationFlags: flags,
                personCache: Dependencies.shared.personCache,
                profilePhotoResolver: Dependencies.shared.profilePhotoResolver
            ),
            conversationManager: ConversationManager(currentUserEmail: { "me@example.com" }),
            syncWaiter: syncWaiter,
            notificationCenter: notificationCenter,
            conversationMutationSerializer: serializer ?? ConversationRollupMutationSerializer(),
            accountWorkCoordinator: accountWork,
            htmlContentHandler: handler,
            // Inherit the test's priority: see repairTaskPriority's doc.
            repairTaskPriority: nil,
            deviceIsConstrained: { [deviceState] in deviceState.isConstrained($0) },
            // Never `.standard`: the damage scan is latched above, and a queue of the
            // test's own keeps anything it writes out of the host's preferences.
            bodyDamageRepairQueue: BodyDamageRepairQueue(defaults: bodyDamageDefaults)
        )
    }

    /// Runs an account transition (quiesce, then reopen) on the suite's coordinator and
    /// reports whether it finished. Quiescence drains every account work lease, so a leaked
    /// one parks `beginQuiescence()` for good; the bounded poll turns that into a failed
    /// test rather than a hung run.
    @discardableResult
    private func completeAccountTransition(
        file: StaticString = #filePath,
        line: UInt = #line
    ) async -> Bool {
        let accountWork: SyncRunCoordinator = self.accountWork
        let finished = VerdictBackfillLatch()
        Task {
            await accountWork.beginQuiescence()
            await accountWork.endQuiescence()
            finished.set()
        }
        return await waitUntil("account teardown drains every account work lease", file: file, line: line) {
            finished.isSet
        }
    }

    // Joins the backfill worker, bounded. The worker's loop exits only on drain, a refused
    // batch or cancellation, so a cursor that stopped advancing would spin forever and a
    // bare join would hang the whole run instead of failing a test by name. The join is
    // started before any cancel: `cancel()` drops the task key, and a join issued after it
    // would return at once without waiting for the worker.
    private func joinBackfill(
        _ repair: ConversationLaunchRepairCoordinator,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let finished = VerdictBackfillLatch()
        let join = Task { @MainActor in
            await repair.waitForRichContentVerdictBackfillCompletion()
            finished.set()
        }
        let exited = await waitUntil("the backfill run exits", file: file, line: line) { finished.isSet }
        if !exited {
            repair.cancel()
        }
        await join.value
    }

    /// Bounded by a wall-clock deadline with a poll interval, the shape
    /// ConversationLaunchRepairCoordinatorTests uses. Coordinators here pass
    /// `repairTaskPriority: nil`, so the worker inherits the test's priority and a green run
    /// returns at the first successful poll; the deadline is only a liveness bound.
    /// The condition is checked before the deadline on every pass, so a main-thread stall
    /// longer than the timeout cannot fail a condition that came true during the stall.
    @discardableResult
    private func waitUntil(
        _ expectation: String,
        timeout: TimeInterval = 30,
        pollIntervalNanoseconds: UInt64 = 50_000_000,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @escaping @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting until \(expectation)", file: file, line: line)
                return false
            }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
        return true
    }
}

/// Parks waiters until `open()`, and remembers being opened so a waiter arriving later
/// passes straight through. The first `freePasses` waiters are let through unparked, which
/// lets a test stop a run at its second sync wait rather than its first.
private actor VerdictBackfillGate {
    private var isOpen = false
    private var freePasses: Int
    private var continuations: [CheckedContinuation<Void, Never>] = []

    init(freePasses: Int = 0) {
        self.freePasses = freePasses
    }

    func wait() async {
        guard !isOpen else { return }
        if freePasses > 0 {
            freePasses -= 1
            return
        }
        await withCheckedContinuation { continuations.append($0) }
    }

    func open() {
        guard !isOpen else { return }
        isOpen = true
        let pending = continuations
        continuations.removeAll()
        pending.forEach { $0.resume() }
    }
}

/// A flag a task sets and the test polls.
///
/// `@unchecked Sendable`: every access to `value` takes `lock`.
private final class VerdictBackfillLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
}

/// A verdict another context stamps on a message and commits, run by the suite's save seam
/// just before the backfill's next save (`LockedSaveSeam.runBeforeNextSave`).
///
/// `@unchecked Sendable`: `committed` is read and written under `lock`; `stack` saves on its
/// contexts' own queues.
private final class CompetingVerdictStamp: @unchecked Sendable {
    private let stack: TestCoreDataStack
    private let messageID: String
    private let verdict: RichContentVerdict
    private let lock = NSLock()
    private var committed = false

    init(stack: TestCoreDataStack, messageID: String, verdict: RichContentVerdict) {
        self.stack = stack
        self.messageID = messageID
        self.verdict = verdict
    }

    var didCommit: Bool {
        lock.lock()
        defer { lock.unlock() }
        return committed
    }

    func commit() {
        let context = stack.newBackgroundContext()
        var saved = false
        context.performAndWait {
            let request = Message.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", messageID)
            do {
                guard let message = try context.fetch(request).first else { return }
                message.storedRichContentVerdict = verdict
                try context.save()
                saved = true
            } catch {
                saved = false
            }
        }
        lock.lock()
        committed = saved
        lock.unlock()
    }
}
