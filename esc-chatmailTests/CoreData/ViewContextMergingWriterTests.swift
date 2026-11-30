import XCTest
import CoreData
@testable import esc_chatmail

/// A write through a fresh private context, merged into the view context once before it
/// returns (architecture review 2026-11, concurrency-model#3 step 3, Part B). The view context is
/// a main-queue one (`makeMainQueueViewContext`), which the test stack does not merge into by
/// itself, so whatever the view context has of a write came from the writer's own merge; the
/// last section turns on the view context's automatic merge, as the app's view context has it,
/// where that merge is the one and the writer must make none of its own.
@MainActor
final class ViewContextMergingWriterTests: XCTestCase {
    private var stack: TestCoreDataStack!
    private var viewContext: NSManagedObjectContext!

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack()
        viewContext = stack.makeMainQueueViewContext()
    }

    override func tearDown() {
        viewContext = nil
        stack = nil
        super.tearDown()
    }

    /// The rows a write inserted are in the store when it returns, with their permanent IDs, and
    /// the view context has nothing left to save.
    ///
    /// HONEST SCOPE: a fetch reads the store, so this passes without the merge too; the merge is
    /// pinned by the update and the insertion tests below.
    func testWrite_insertedRows_areInTheViewContextWhenItReturns() async throws {
        let objectID = try await ViewContextMergingWriter(viewContext: viewContext).write { context in
            let conversation = ConversationBuilder().withDisplayName("Written").visible().build(in: context)
            try context.obtainPermanentIDs(for: [conversation])
            return conversation.objectID
        }

        XCTAssertFalse(objectID.isTemporaryID)
        // A context keeps what it has registered weakly, so the merged row is read the way the
        // send's readers read theirs (`fetchMessageSync`), by a fetch.
        let request = Conversation.fetchRequest()
        request.predicate = NSPredicate(format: "SELF == %@", objectID)
        let fetched = try XCTUnwrap(viewContext.fetch(request).first)
        XCTAssertEqual(fetched.displayName, "Written")
        XCTAssertFalse(viewContext.hasChanges)
        XCTAssertEqual(try storedConversationCount(), 1)
    }

    /// A change a write made to a row the view context had loaded is what that row reads when
    /// the write returns, so a later view-context save writes nothing stale back.
    ///
    /// Revert-check: dropping the `viewContext.mergeChanges(fromContextDidSave:)` call in
    /// `ViewContextMergingWriter.mergeOnce` fails the first assertion.
    ///
    /// HONEST SCOPE: the stored values after the view context's save hold without the merge too:
    /// the stack's merge policy keeps the store's value of every property the view context did
    /// not change, so that save writes nothing stale back either way.
    func testWrite_updatedRow_isCurrentInTheViewContext_andALaterViewContextSaveKeepsIt() async throws {
        let conversation = ConversationBuilder().withDisplayName("Before").visible().build(in: viewContext)
        try viewContext.save()
        let objectID = conversation.objectID
        XCTAssertEqual(conversation.displayName, "Before")

        try await ViewContextMergingWriter(viewContext: viewContext).write { context in
            let written = try XCTUnwrap(context.existingObject(with: objectID) as? Conversation)
            written.displayName = "After"
        }

        XCTAssertEqual(conversation.displayName, "After")
        conversation.snippet = "changed on the view context"
        try viewContext.save()
        let stored = try storedConversation(objectID)
        XCTAssertEqual(stored.displayName, "After")
        XCTAssertEqual(stored.snippet, "changed on the view context")
    }

    /// The merge reaches the view context's observers as one insertion, as the stack's automatic
    /// merge does: the open chat's tail append reads it from `objectsDidChange`.
    func testWrite_postsTheInsertionOnce_toTheViewContextsObservers() async throws {
        let inserted = InsertedIDs()
        let observer = NotificationCenter.default.addObserver(
            forName: .NSManagedObjectContextObjectsDidChange,
            object: viewContext,
            queue: nil
        ) { notification in
            let objects = notification.userInfo?[NSInsertedObjectsKey] as? Set<NSManagedObject> ?? []
            inserted.add(objects.map(\.objectID))
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let objectID = try await ViewContextMergingWriter(viewContext: viewContext).write { context in
            let conversation = ConversationBuilder().visible().build(in: context)
            try context.obtainPermanentIDs(for: [conversation])
            return conversation.objectID
        }

        XCTAssertEqual(inserted.ids.filter { $0 == objectID }.count, 1)
    }

    /// A write that throws saves nothing and leaves the view context as it was.
    ///
    /// Revert-check: a `try? context.save()` ahead of the `context.rollback()` in
    /// `ViewContextMergingWriter.write`'s `catch` fails this.
    func testWrite_thatThrows_savesNothing() async throws {
        struct Refusal: Error {}
        do {
            try await ViewContextMergingWriter(viewContext: viewContext).write { context in
                _ = ConversationBuilder().visible().build(in: context)
                throw Refusal()
            }
            XCTFail("The write's error is thrown")
        } catch is Refusal {}

        XCTAssertEqual(try storedConversationCount(), 0)
        XCTAssertFalse(viewContext.hasChanges)
    }

    // MARK: - A view context that merges by itself, as the app's does

    /// The app's view context merges every save of its store by itself
    /// (`automaticallyMergesChangesFromParent`, `CoreDataStack`): that merge is the one, so the
    /// view context's observers hear of the insert once, before the write returns. Merged again
    /// by the writer, an open chat counted the message twice and reloaded its window instead of
    /// appending the row (`GmailSendServiceOffMainGraphOpenChatTests`).
    ///
    /// Revert-check: deleting the `guard !merges.hasMerged(savedObjectIDs) else { return }` in
    /// `ViewContextMergingWriter.mergeOnce` (so the writer always merges) fails this.
    func testWrite_withAViewContextThatMergesByItself_postsTheInsertionOnce_beforeItReturns() async throws {
        viewContext.automaticallyMergesChangesFromParent = true
        let inserted = InsertedIDs()
        let observer = NotificationCenter.default.addObserver(
            forName: .NSManagedObjectContextObjectsDidChange,
            object: viewContext,
            queue: nil
        ) { notification in
            let objects = notification.userInfo?[NSInsertedObjectsKey] as? Set<NSManagedObject> ?? []
            inserted.add(objects.map(\.objectID))
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let objectID = try await ViewContextMergingWriter(viewContext: viewContext).write { context in
            let conversation = ConversationBuilder().visible().build(in: context)
            try context.obtainPermanentIDs(for: [conversation])
            return conversation.objectID
        }

        XCTAssertEqual(inserted.ids.filter { $0 == objectID }.count, 1)
        // And nothing more arrives after it: a block enqueued now runs after any merge the
        // view context was handed during the write, so the automatic merge was the one.
        await viewContext.perform(schedule: .enqueued) {}
        XCTAssertEqual(inserted.ids.filter { $0 == objectID }.count, 1)
        XCTAssertFalse(viewContext.hasChanges)
    }

    /// A change to a row the view context had loaded reaches it once, through its own merge,
    /// and the row reads it when the write returns.
    ///
    /// Revert-check: deleting the `guard !merges.hasMerged(savedObjectIDs) else { return }` in
    /// `ViewContextMergingWriter.mergeOnce` fails the merge count.
    func testWrite_withAViewContextThatMergesByItself_updatedRowIsCurrent_andMergedOnce() async throws {
        let conversation = ConversationBuilder().withDisplayName("Before").visible().build(in: viewContext)
        try viewContext.save()
        let objectID = conversation.objectID
        viewContext.automaticallyMergesChangesFromParent = true
        let merges = InsertedIDs()
        let observer = NotificationCenter.default.addObserver(
            forName: NSManagedObjectContext.didMergeChangesObjectIDsNotification,
            object: viewContext,
            queue: nil
        ) { notification in
            var ids: [NSManagedObjectID] = []
            for value in (notification.userInfo ?? [:]).values {
                if let set = value as? Set<NSManagedObjectID> {
                    ids.append(contentsOf: set)
                } else if let set = value as? NSSet {
                    ids.append(contentsOf: set.compactMap { $0 as? NSManagedObjectID })
                }
            }
            merges.add(Array(Set(ids)))
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        try await ViewContextMergingWriter(viewContext: viewContext).write { context in
            let written = try XCTUnwrap(context.existingObject(with: objectID) as? Conversation)
            written.displayName = "After"
        }

        XCTAssertEqual(conversation.displayName, "After")
        await viewContext.perform(schedule: .enqueued) {}
        XCTAssertEqual(merges.ids.filter { $0 == objectID }.count, 1)
        XCTAssertFalse(viewContext.hasChanges)
    }

    private func storedConversationCount() throws -> Int {
        let context = stack.newBackgroundContext()
        return try context.performAndWait {
            try context.count(for: Conversation.fetchRequest())
        }
    }

    private func storedConversation(_ objectID: NSManagedObjectID) throws -> (displayName: String?, snippet: String?) {
        let context = stack.newBackgroundContext()
        return try context.performAndWait {
            let conversation = try XCTUnwrap(context.existingObject(with: objectID) as? Conversation)
            return (conversation.displayName, conversation.snippet)
        }
    }
}

/// The lock guards `stored`.
private final class InsertedIDs: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [NSManagedObjectID] = []

    func add(_ ids: [NSManagedObjectID]) {
        lock.withLock { stored.append(contentsOf: ids) }
    }

    var ids: [NSManagedObjectID] {
        lock.withLock { stored }
    }
}
