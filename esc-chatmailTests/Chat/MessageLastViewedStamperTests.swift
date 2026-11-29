import XCTest
import CoreData
@testable import esc_chatmail

/// `MessageLastViewedStamper`, which collects the messages a transcript row or the reader
/// showed and stamps them in one batch: its own stamper (the shared one is inert under unit
/// tests), a run coordinator of its own, and a temp-file SQLite store.
@MainActor
final class MessageLastViewedStamperTests: XCTestCase {
    private var stack: TestCoreDataStack!
    private var coordinator: SyncRunCoordinator!
    private var clock: StampClock!

    private static let shownAt = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack(storeKind: .sqlite)
        coordinator = SyncRunCoordinator()
        clock = StampClock(Self.shownAt)
    }

    override func tearDown() {
        clock = nil
        coordinator = nil
        stack = nil
        super.tearDown()
    }

    func testNoteShown_severalRows_stampsThemInOneBatch() async throws {
        let ids = try seedMessages(["a", "b", "c"])
        let stamper = makeStamper()

        ids.values.forEach(stamper.noteShown)
        let outcome = await stamper.waitForPendingBatch()

        XCTAssertEqual(outcome, .stamped(count: 3))
        XCTAssertEqual(try storedStamps(), ["a": Self.shownAt, "b": Self.shownAt, "c": Self.shownAt])
    }

    /// A row that appears again the same day (scrolled past twice, or the chat opened again)
    /// sends nothing: the store would refuse it, but the batch would still be a write.
    ///
    /// Revert-check: the `memo.insert(objectID).inserted` guard in
    /// `MessageLastViewedStamper.noteShown`. Without it the second showing sends a batch,
    /// which stamps nothing (`.stamped(count: 0)`).
    func testNoteShown_sameRowAgainTheSameDay_sendsNoBatch() async throws {
        let ids = try seedMessages(["a"])
        let stamper = makeStamper()
        stamper.noteShown(ids["a"]!)
        await stamper.waitForPendingBatch()
        clock.advance(by: 3_600)

        stamper.noteShown(ids["a"]!)
        let outcome = await stamper.waitForPendingBatch()

        XCTAssertNil(outcome)
        XCTAssertEqual(try storedStamps(), ["a": Self.shownAt])
    }

    /// Revert-check: the `restampInterval` term of
    /// `MessageLastViewedStamper.expireMemoIfNeeded`. Without it the memo keeps the row for
    /// the process's life and the next day's showing sends nothing.
    func testNoteShown_sameRowADayLater_stampsItAgain() async throws {
        let ids = try seedMessages(["a"])
        let stamper = makeStamper()
        stamper.noteShown(ids["a"]!)
        await stamper.waitForPendingBatch()
        clock.advance(by: MessageLastViewedStampWrite.restampInterval)

        stamper.noteShown(ids["a"]!)
        let outcome = await stamper.waitForPendingBatch()

        XCTAssertEqual(outcome, .stamped(count: 1))
        XCTAssertEqual(try storedStamps(), ["a": clock.now])
    }

    /// The user's own reply before its first save has a temporary ID, which names no row.
    ///
    /// Revert-check: `!objectID.isTemporaryID` in `MessageLastViewedStamper.noteShown`.
    /// Without it the ID goes into a batch, which the write leaves out
    /// (`.stamped(count: 0)`).
    func testNoteShown_unsavedMessage_sendsNoBatch() async throws {
        let context = stack.newBackgroundContext()
        let temporaryID = context.performAndWait {
            MessageBuilder().withId("unsaved").build(in: context).objectID
        }
        XCTAssertTrue(temporaryID.isTemporaryID)
        let stamper = makeStamper()

        stamper.noteShown(temporaryID)
        let outcome = await stamper.waitForPendingBatch()

        XCTAssertNil(outcome)
    }

    /// A batch that wrote nothing because it was refused gives its rows back to the memo, so
    /// the next showing tries again.
    ///
    /// Revert-check: `memo.subtract(objectIDs)` in `MessageLastViewedStamper.writePendingBatch`.
    /// Without it the memo keeps the refused row and the next showing sends nothing.
    func testNoteShown_afterARefusedBatch_stampsTheRowAtItsNextShowing() async throws {
        let ids = try seedMessages(["a"])
        let stamper = makeStamper()
        await coordinator.beginQuiescence()
        stamper.noteShown(ids["a"]!)
        let refused = await stamper.waitForPendingBatch()
        await coordinator.endQuiescence()

        stamper.noteShown(ids["a"]!)
        let outcome = await stamper.waitForPendingBatch()

        XCTAssertEqual(refused, .refused)
        XCTAssertEqual(outcome, .stamped(count: 1))
        XCTAssertEqual(try storedStamps(), ["a": Self.shownAt])
    }

    /// The batch's request is captured when it starts, before it waits: an account transition
    /// while it waits retires it, and the batch writes nothing, though the transition has
    /// ended by the time it writes.
    ///
    /// Revert-check: making the request after the `Task.sleep` in
    /// `MessageLastViewedStamper.startBatchIfNeeded`. The request is then the new epoch's,
    /// and the batch writes.
    func testNoteShown_transitionWhileTheBatchWaits_writesNothing() async throws {
        let ids = try seedMessages(["a"])
        let stamper = makeStamper(batchDelay: .milliseconds(500))
        stamper.noteShown(ids["a"]!)
        await coordinator.beginQuiescence()
        await coordinator.endQuiescence()

        let outcome = await stamper.waitForPendingBatch()

        XCTAssertEqual(outcome, .refused)
        XCTAssertEqual(try storedStamps(), [:])
    }

    func testNoteShown_disabledStamper_sendsNoBatch() async throws {
        let ids = try seedMessages(["a"])
        let stamper = makeStamper(isEnabled: false)

        stamper.noteShown(ids["a"]!)
        let outcome = await stamper.waitForPendingBatch()

        XCTAssertNil(outcome)
        XCTAssertEqual(try storedStamps(), [:])
    }

    /// The shared stamper, which the views and view models default to, writes nothing in a
    /// unit-test host.
    func testShared_underUnitTests_sendsNoBatch() async throws {
        let ids = try seedMessages(["a"])

        MessageLastViewedStamper.shared.noteShown(ids["a"]!)
        let outcome = await MessageLastViewedStamper.shared.waitForPendingBatch()

        XCTAssertNil(outcome)
    }

    // MARK: - The stamp's date

    /// Revert-check: `min` in place of `max` in `MessageLastViewedStamper.stampDate` fails this
    /// test and the next.
    func testStampDate_gmailAheadOfTheDevice_isGmailsTime() {
        let device = Self.shownAt
        let gmail = device.addingTimeInterval(3 * 86_400)

        XCTAssertEqual(MessageLastViewedStamper.stampDate(device: device, estimatedServer: gmail), gmail)
    }

    func testStampDate_deviceAheadOfGmail_isTheDevicesTime() {
        let gmail = Self.shownAt
        let device = gmail.addingTimeInterval(3 * 86_400)

        XCTAssertEqual(MessageLastViewedStamper.stampDate(device: device, estimatedServer: gmail), device)
    }

    func testStampDate_gmailNotKnownYet_isTheDevicesTime() {
        XCTAssertEqual(MessageLastViewedStamper.stampDate(device: Self.shownAt, estimatedServer: nil), Self.shownAt)
    }

    // MARK: - Helpers

    private func makeStamper(
        batchDelay: Duration = .zero,
        isEnabled: Bool = true
    ) -> MessageLastViewedStamper {
        let stack = self.stack!
        let clock = self.clock!
        return MessageLastViewedStamper(
            accountWorkCoordinator: coordinator,
            makeBackgroundContext: { stack.newBackgroundContext() },
            now: { clock.now },
            batchDelay: batchDelay,
            isEnabled: isEnabled
        )
    }

    private func seedMessages(_ messageIDs: [String]) throws -> [String: NSManagedObjectID] {
        let context = stack.newBackgroundContext()
        return try context.performAndWait {
            let conversation = ConversationBuilder().visible().build(in: context)
            let messages = messageIDs.map {
                MessageBuilder().withId($0).inConversation(conversation).build(in: context)
            }
            try context.save()
            return Dictionary(uniqueKeysWithValues: messages.map { ($0.id, $0.objectID) })
        }
    }

    private func storedStamps() throws -> [String: Date] {
        let context = stack.newBackgroundContext()
        return try context.performAndWait {
            let request = NSFetchRequest<NSDictionary>(entityName: "Message")
            request.resultType = .dictionaryResultType
            request.propertiesToFetch = ["id", "lastViewedAt"]
            var stamps: [String: Date] = [:]
            for row in try context.fetch(request) {
                if let id = row["id"] as? String, let stamp = row["lastViewedAt"] as? Date {
                    stamps[id] = stamp
                }
            }
            return stamps
        }
    }
}

/// The stamper's clock, moved by the test.
///
/// `@unchecked Sendable`: `date` is read and written only under `lock`.
private final class StampClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date

    init(_ date: Date) {
        self.date = date
    }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return date
    }

    func advance(by interval: TimeInterval) {
        lock.lock()
        date = date.addingTimeInterval(interval)
        lock.unlock()
    }
}
