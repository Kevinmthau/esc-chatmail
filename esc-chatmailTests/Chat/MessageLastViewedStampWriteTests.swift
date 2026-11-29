import XCTest
import CoreData
import SQLite3
@testable import esc_chatmail

/// `MessageLastViewedStampWrite`, the batch update that stamps `Message.lastViewedAt`, on a
/// temp-file SQLite store (`TestCoreDataStack(storeKind: .sqlite)`): a batch update is a
/// SQLite store's request. Every read of a stamp is a fetch of the store's values from a
/// context of its own, because a stamp reaches no context.
final class MessageLastViewedStampWriteTests: XCTestCase {
    private var stack: TestCoreDataStack!
    private var coordinator: SyncRunCoordinator!

    private static let shownAt = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack(storeKind: .sqlite)
        coordinator = SyncRunCoordinator()
    }

    override func tearDown() {
        coordinator = nil
        stack = nil
        super.tearDown()
    }

    // MARK: - The stamp

    func testStamp_unstampedMessages_writesTheDateIntoTheStore() async throws {
        let ids = try seedMessages(["a", "b", "c"])

        let outcome = await stamp(Array(ids.values), at: Self.shownAt)

        XCTAssertEqual(outcome, .stamped(count: 3))
        XCTAssertEqual(try storedStamps(), ["a": Self.shownAt, "b": Self.shownAt, "c": Self.shownAt])
    }

    /// Revert-check: the `lastViewedAt <= %@` term of the update's predicate in
    /// `MessageLastViewedStampWrite.write`. Without it the second showing writes again.
    func testStamp_shownAgainWithinADay_keepsTheFirstStampAndWritesNothing() async throws {
        let ids = try seedMessages(["a"])
        _ = await stamp([ids["a"]!], at: Self.shownAt)

        let outcome = await stamp([ids["a"]!], at: Self.shownAt.addingTimeInterval(23 * 3_600))

        XCTAssertEqual(outcome, .stamped(count: 0))
        XCTAssertEqual(try storedStamps(), ["a": Self.shownAt])
    }

    func testStamp_shownAgainADayLater_takesTheNewStamp() async throws {
        let ids = try seedMessages(["a"])
        _ = await stamp([ids["a"]!], at: Self.shownAt)
        let nextDay = Self.shownAt.addingTimeInterval(MessageLastViewedStampWrite.restampInterval)

        let outcome = await stamp([ids["a"]!], at: nextDay)

        XCTAssertEqual(outcome, .stamped(count: 1))
        XCTAssertEqual(try storedStamps(), ["a": nextDay])
    }

    /// A clock set back writes no stamp over a later one.
    ///
    /// Revert-check: the `lastViewedAt <= %@` term of the update's predicate in
    /// `MessageLastViewedStampWrite.write`.
    func testStamp_clockSetBack_neverMovesAStampEarlier() async throws {
        let ids = try seedMessages(["a"])
        _ = await stamp([ids["a"]!], at: Self.shownAt)

        let outcome = await stamp([ids["a"]!], at: Self.shownAt.addingTimeInterval(-30 * 86_400))

        XCTAssertEqual(outcome, .stamped(count: 0))
        XCTAssertEqual(try storedStamps(), ["a": Self.shownAt])
    }

    /// Three chunks (`chunkSize` 500), each its own update.
    func testStamp_moreIDsThanOneChunk_stampsThemAll() async throws {
        let names = (0..<1_201).map { String(format: "m%04d", $0) }
        let ids = try seedMessages(names)

        let outcome = await stamp(Array(ids.values), at: Self.shownAt)

        XCTAssertEqual(outcome, .stamped(count: 1_201))
        XCTAssertEqual(try storedStamps().count, 1_201)
    }

    // MARK: - Contexts that hold the message

    /// The case a stamp meets every day: a sync's context (or any other) holds a change of a
    /// message it read before the stamp, and saves it after. Both survive: the batch update
    /// bumped the row's version (the test below), the save meets a conflict, and the stack's
    /// merge policy (`NSMergeByPropertyObjectTrumpMergePolicy`) writes the context's changed
    /// properties over the store's row and keeps the rest of the row, the stamp among them.
    ///
    /// HONEST SCOPE: this is Core Data's resolution with the stack's merge policy, which no
    /// line of the writer owns, so no revert of the writer fails this test.
    func testStamp_whileABackgroundContextHoldsAnUnsavedChange_bothSurviveItsSave() async throws {
        let ids = try seedMessages(["a"])
        let objectID = ids["a"]!
        let context = stack.newBackgroundContext()
        try await context.perform {
            let message = try XCTUnwrap(context.existingObject(with: objectID) as? Message)
            XCTAssertNil(message.lastViewedAt, "The context's copy holds the row as it was")
            message.snippet = "Changed by the context"
        }

        let outcome = await stamp([objectID], at: Self.shownAt)
        try await context.perform { try context.save() }

        XCTAssertEqual(outcome, .stamped(count: 1))
        XCTAssertEqual(try storedStamps(), ["a": Self.shownAt])
        XCTAssertEqual(try storedSnippets(), ["a": "Changed by the context"])
    }

    /// The batch update bumps the row's version (`Z_OPT`), read from the store file: a
    /// context that read the message before the stamp and saves a change of it afterwards
    /// meets a merge conflict. Under the stack's policy that conflict is resolved by property
    /// and the stamp kept (the test above); a context made with the default
    /// `NSErrorMergePolicy` fails its save, which is why every context that saves takes the
    /// stack's policy. Measured on the iOS 27.0 simulator, 2026-11-29.
    ///
    /// The context keeps what it has registered (`retainsRegisteredObjects`): a context holds
    /// an unchanged object weakly, and one released between the read and the change leaves
    /// nothing to save, which reads as a save with no conflict.
    ///
    /// HONEST SCOPE: Core Data's behaviour, which no line of the writer owns.
    func testStamp_bumpsTheRowVersion_soAnOlderCopySavedWithTheErrorPolicyConflicts() async throws {
        let ids = try seedMessages(["a"])
        let objectID = ids["a"]!
        let context = stack.newBackgroundContext()
        context.mergePolicy = NSErrorMergePolicy
        context.retainsRegisteredObjects = true
        try await context.perform {
            let message = try XCTUnwrap(context.existingObject(with: objectID) as? Message)
            XCTAssertNil(message.lastViewedAt)
        }
        let versionBefore = try storedRowVersion(of: "a")

        _ = await stamp([objectID], at: Self.shownAt)
        let versionAfterStamp = try storedRowVersion(of: "a")
        let saveError: Error? = await context.perform {
            guard let message = context.registeredObject(for: objectID) as? Message else {
                return CocoaError(.coreData)
            }
            message.snippet = "Changed after the stamp"
            do {
                try context.save()
                return nil
            } catch {
                return error
            }
        }

        XCTAssertEqual(versionAfterStamp, versionBefore + 1, "The batch update left the row's version")
        let nsError = try XCTUnwrap(saveError as NSError?, "The save met no conflict")
        XCTAssertEqual(nsError.domain, NSCocoaErrorDomain)
        XCTAssertEqual(nsError.code, NSManagedObjectMergeError)
        XCTAssertEqual(try storedStamps(), ["a": Self.shownAt])
    }

    // MARK: - What is never stamped

    /// An object ID names a row of one store instance. A sign-out's reset removes the store
    /// from the coordinator, deletes its files and adds a new store at the same URL
    /// (`CoreDataStack.destroyAllData`, `CoreDataBackupManager.removeStore(at:)`, then a
    /// reload), whose first message has the old store's first message's primary key: a batch
    /// noted before the reset holds an ID of the store that is gone. It stamps nothing.
    ///
    /// HONEST SCOPE: Core Data leaves such an ID out of a batch update by itself: with the
    /// `attachedStores.contains` filter in `MessageLastViewedStampWrite.write` removed this
    /// still passes, and nothing is raised (iOS 27.0 simulator, 2026-11-29; so does an ID of
    /// another coordinator's store). The filter keeps it so on a runtime that does not, and
    /// this test is what would show such a runtime.
    func testStamp_idFromBeforeAStoreReset_stampsNothingInTheNewStore() async throws {
        let before = try seedMessages(["before"])
        let storeCoordinator = stack.persistentContainer.persistentStoreCoordinator
        let oldStore = try XCTUnwrap(storeCoordinator.persistentStores.first)
        let storeURL = try XCTUnwrap(oldStore.url)
        try storeCoordinator.remove(oldStore)
        try CoreDataBackupManager.removeStore(at: storeURL)
        _ = try storeCoordinator.addPersistentStore(
            type: .sqlite,
            at: storeURL,
            options: [NSPersistentHistoryTrackingKey: true as NSNumber]
        )
        XCTAssertNotEqual(
            before["before"]!.persistentStore?.identifier,
            storeCoordinator.persistentStores.first?.identifier,
            "The reset store is a new store at the same URL"
        )
        let after = try seedMessages(["after"])
        XCTAssertEqual(
            before["before"]!.uriRepresentation().lastPathComponent,
            after["after"]!.uriRepresentation().lastPathComponent,
            "The fixture needs the two rows to share a primary key"
        )

        let outcome = await stamp([before["before"]!], at: Self.shownAt)

        XCTAssertEqual(outcome, .stamped(count: 0))
        XCTAssertEqual(try storedStamps(), [:])
    }

    /// Revert-check: `CoreDataStack.requireAttachedStore(in:)` in
    /// `MessageLastViewedStampWrite.write`. Without it the store filter leaves every ID out
    /// and the outcome is `.stamped(count: 0)`, which reads as a write that ran.
    func testStamp_contextWithNoStoreAttached_writesNothing() async throws {
        let ids = try seedMessages(["a"])
        let model = stack.persistentContainer.managedObjectModel
        let detached = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        detached.persistentStoreCoordinator = NSPersistentStoreCoordinator(managedObjectModel: model)

        let outcome = await MessageLastViewedStampWrite.stamp(
            [ids["a"]!],
            viewedAt: Self.shownAt,
            request: await coordinator.makeAccountWorkRequest(),
            accountWorkCoordinator: coordinator,
            context: detached
        )

        XCTAssertEqual(outcome, .storeNotAttached)
        XCTAssertEqual(try storedStamps(), [:])
    }

    // MARK: - The account boundary

    /// A batch captures its request when it starts collecting. A transition since then (a
    /// sign-out, a restore) retires it, and the batch writes nothing, even after the
    /// transition has ended.
    ///
    /// Revert-check: taking the lease for a request made in `stamp` itself
    /// (`await accountWorkCoordinator.makeAccountWorkRequest()`) in place of the one passed in.
    func testStamp_requestRetiredByATransitionSinceTheBatchStarted_writesNothing() async throws {
        let ids = try seedMessages(["a"])
        let request = await coordinator.makeAccountWorkRequest()
        await coordinator.beginQuiescence()
        await coordinator.endQuiescence()

        let outcome = await MessageLastViewedStampWrite.stamp(
            [ids["a"]!],
            viewedAt: Self.shownAt,
            request: request,
            accountWorkCoordinator: coordinator,
            context: stack.newBackgroundContext()
        )

        XCTAssertEqual(outcome, .refused)
        XCTAssertEqual(try storedStamps(), [:])
    }

    /// A batch that started while a transition was under way has no request at all.
    func testStamp_noRequest_writesNothing() async throws {
        let ids = try seedMessages(["a"])

        let outcome = await MessageLastViewedStampWrite.stamp(
            [ids["a"]!],
            viewedAt: Self.shownAt,
            request: nil,
            accountWorkCoordinator: coordinator,
            context: stack.newBackgroundContext()
        )

        XCTAssertEqual(outcome, .refused)
        XCTAssertEqual(try storedStamps(), [:])
    }

    /// The lease is released: a transition that starts after a stamp drains at once.
    ///
    /// Revert-check: `endRun(lease)` in `MessageLastViewedStampWrite.stamp`. Without it the
    /// quiescence waits for the lease for good, and the wait below times out.
    func testStamp_releasesItsLease_soAnAccountTransitionDrains() async throws {
        let ids = try seedMessages(["a"])
        _ = await stamp([ids["a"]!], at: Self.shownAt)
        let coordinator = self.coordinator!
        let drained = DrainFlag()

        let quiescence = Task {
            await coordinator.beginQuiescence()
            drained.set()
        }
        await waitUntil { drained.isSet }
        if drained.isSet {
            await coordinator.endQuiescence()
        }
        quiescence.cancel()

        XCTAssertTrue(drained.isSet, "beginQuiescence() still waits for the stamp's lease")
    }

    // MARK: - Helpers

    private func stamp(
        _ objectIDs: [NSManagedObjectID],
        at date: Date
    ) async -> MessageLastViewedStampWrite.Outcome {
        await MessageLastViewedStampWrite.stamp(
            objectIDs,
            viewedAt: date,
            request: await coordinator.makeAccountWorkRequest(),
            accountWorkCoordinator: coordinator,
            context: stack.newBackgroundContext()
        )
    }

    /// One conversation holding a message for each ID, saved; their object IDs by Gmail ID.
    private func seedMessages(_ messageIDs: [String]) throws -> [String: NSManagedObjectID] {
        let context = stack.newBackgroundContext()
        return try context.performAndWait {
            let conversation = ConversationBuilder().visible().build(in: context)
            let messages = messageIDs.enumerated().map { index, messageID in
                MessageBuilder()
                    .withId(messageID)
                    .withDate(Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + index)))
                    .inConversation(conversation)
                    .build(in: context)
            }
            try context.save()
            return Dictionary(uniqueKeysWithValues: messages.map { ($0.id, $0.objectID) })
        }
    }

    /// The store's `lastViewedAt` of every message that has one, by Gmail ID.
    private func storedStamps() throws -> [String: Date] {
        try storedValues(of: "lastViewedAt").compactMapValues { $0 as? Date }
    }

    private func storedSnippets() throws -> [String: String] {
        try storedValues(of: "snippet").compactMapValues { $0 as? String }
    }

    private func storedValues(of attribute: String) throws -> [String: Any] {
        let context = stack.newBackgroundContext()
        return try context.performAndWait {
            let request = NSFetchRequest<NSDictionary>(entityName: "Message")
            request.resultType = .dictionaryResultType
            request.propertiesToFetch = ["id", attribute]
            var values: [String: Any] = [:]
            for row in try context.fetch(request) {
                if let id = row["id"] as? String, let value = row[attribute] {
                    values[id] = value
                }
            }
            return values
        }
    }

    /// The row's `Z_OPT`, Core Data's version of it, read from the store file with SQLite.
    private func storedRowVersion(of messageID: String) throws -> Int64 {
        let url = try XCTUnwrap(stack.persistentContainer.persistentStoreCoordinator.persistentStores.first?.url)
        var database: OpaquePointer?
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(database)
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_close(database) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "SELECT Z_OPT FROM ZMESSAGE WHERE ZID = ?", -1, &statement, nil) == SQLITE_OK else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, messageID, -1, transient)
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return sqlite3_column_int64(statement, 0)
    }

    private func waitUntil(
        timeout: TimeInterval = 2.0,
        pollIntervalNanoseconds: UInt64 = 20_000_000,
        condition: @escaping @Sendable () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
    }
}

/// A flag set from a task and read by the test.
///
/// `@unchecked Sendable`: `value` is read and written only under `lock`.
private final class DrainFlag: @unchecked Sendable {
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
