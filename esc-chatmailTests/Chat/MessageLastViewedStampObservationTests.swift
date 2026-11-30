import XCTest
import CoreData
@testable import esc_chatmail

/// What hears of a `Message.lastViewedAt` stamp: nothing. The stamp is a batch update
/// (`MessageLastViewedStampWrite`), so it posts no context notification, the view context
/// does not merge it, and the transcript re-maps no row. In the default plan and the Mac
/// plan: the Mac's store records the same persistent history, and nothing in the app on
/// either platform consumes it (`MessageLastViewedStampSourceTests` pins that from source).
///
/// The view context is a main-queue context that merges from its parent, as the app's is
/// (`CoreDataStack`, `automaticallyMergesChangesFromParent`), over a temp-file SQLite store.
/// Each test ends with a positive control, a background save of the same messages, which the
/// same observers do see: a test that saw nothing because it watched nothing would fail
/// there.
@MainActor
final class MessageLastViewedStampObservationTests: XCTestCase {
    private var stack: TestCoreDataStack!
    private var viewContext: MainQueueFetchRecordingContext!
    private var coordinator: SyncRunCoordinator!

    private static let shownAt = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack(storeKind: .sqlite)
        viewContext = MainQueueFetchRecordingContext.make(retiredWith: stack)
        viewContext.automaticallyMergesChangesFromParent = true
        coordinator = SyncRunCoordinator()
    }

    override func tearDown() {
        coordinator = nil
        viewContext = nil
        stack = nil
        super.tearDown()
    }

    /// Revert-check: writing the stamp with a save of a background context in
    /// `MessageLastViewedStampWrite.write` (fetch the messages, set `lastViewedAt`, save) in
    /// place of the batch update. The save posts every notification below and the view
    /// context merges the stamp.
    func testStamp_postsNoContextNotification_andNoContextSeesIt() async throws {
        let messages = try makeConversationWithMessages(count: 3)
        let observer = NotificationRecorder(viewContext: viewContext)
        defer { observer.stop() }

        let outcome = await stamp(messages.map(\.objectID))
        await settleMainQueue()

        XCTAssertEqual(outcome, .stamped(count: 3))
        XCTAssertEqual(observer.counts, .none, "A stamp was heard: \(observer.counts)")
        XCTAssertEqual(messages.map(\.lastViewedAt), [nil, nil, nil], "The view context merged the stamp")

        // Positive control: an ordinary background save of the same messages is heard.
        try saveSubjectChange(of: messages[0].objectID)
        await waitUntil { observer.counts.objectsDidChange > 0 }
        XCTAssertGreaterThan(observer.counts.didSave, 0)
        XCTAssertGreaterThan(observer.counts.didSaveObjectIDs, 0)
        XCTAssertGreaterThan(observer.counts.objectsDidChange, 0)
    }

    /// The transcript re-maps a window row whenever an `objectsDidChange` names it as updated
    /// (`VirtualScrollState.handleViewContextChange`). A stamp of every window row re-maps
    /// none: no fetch reaches the view context.
    ///
    /// Revert-check: the save-based write named in the test above. The merged save names the
    /// three rows as updated and the transcript fetches them again.
    func testStamp_ofTheTranscriptWindowRows_reMapsNoRow() async throws {
        let messages = try makeConversationWithMessages(count: 10)
        let conversationID = try XCTUnwrap(messages.first?.conversation?.id)
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversationID.uuidString,
            configuration: VirtualScrollConfiguration(
                visibleItemCount: 3,
                bufferSize: 1,
                pageSize: 3,
                preloadThreshold: 0
            ),
            initialWindowPosition: .beginning,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }
        let windowIDs = Array(messages.prefix(3)).map(\.objectID)
        await waitUntil { state.visibleMessages.map(\.objectID) == windowIDs && !state.isLoadingMore }
        XCTAssertEqual(state.visibleMessages.map(\.objectID), windowIDs)
        viewContext.resetRecordedFetches()

        let outcome = await stamp(windowIDs)
        await settleMainQueue()

        XCTAssertEqual(outcome, .stamped(count: 3))
        XCTAssertEqual(viewContext.messageFetches, [], "The stamp re-mapped window rows")

        // Positive control: a background save that changes a window row re-maps it.
        try saveSubjectChange(of: windowIDs[0])
        await waitUntil { !self.viewContext.messageFetches.isEmpty }
        XCTAssertFalse(viewContext.messageFetches.isEmpty, "The control's change re-mapped nothing")
    }

    // MARK: - Helpers

    private func stamp(_ objectIDs: [NSManagedObjectID]) async -> MessageLastViewedStampWrite.Outcome {
        await MessageLastViewedStampWrite.stamp(
            objectIDs,
            viewedAt: Self.shownAt,
            request: await coordinator.makeAccountWorkRequest(),
            accountWorkCoordinator: coordinator,
            context: stack.newBackgroundContext()
        )
    }

    /// Messages saved through the view context, so it holds each of them registered and
    /// faulted in, as a chat's view context does.
    private func makeConversationWithMessages(count: Int) throws -> [Message] {
        let conversation = ConversationBuilder()
            .visible()
            .recentlyActive()
            .build(in: viewContext)
        let messages = (0..<count).map { index in
            MessageBuilder()
                .withId("viewed-\(String(format: "%02d", index))")
                .withSubject("viewed-\(index)")
                .withDate(Date(timeIntervalSince1970: TimeInterval(index)))
                .inConversation(conversation)
                .build(in: viewContext)
        }
        try viewContext.save()
        messages.forEach { _ = $0.lastViewedAt }
        return messages
    }

    private func saveSubjectChange(of objectID: NSManagedObjectID) throws {
        let context = stack.newBackgroundContext()
        try context.performAndWait {
            let message = try XCTUnwrap(context.existingObject(with: objectID) as? Message)
            message.subject = "Changed by the control"
            try context.save()
        }
    }

    /// Lets any notification a stamp might have caused reach the main queue: the merge of a
    /// background save into the view context is delivered there.
    private func settleMainQueue() async {
        for _ in 0..<5 {
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
    }

    private func waitUntil(
        timeout: TimeInterval = 2.0,
        pollIntervalNanoseconds: UInt64 = 20_000_000,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @escaping () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for condition", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
    }
}

/// Counts the notifications a store write can cause: the view context's `objectsDidChange`,
/// the didSave and didSaveObjectIDs of every context of its coordinator, and the
/// coordinator's remote-change notification (which the app does not ask for, so none is
/// expected either way).
@MainActor
private final class NotificationRecorder {
    struct Counts: Equatable, CustomStringConvertible {
        var objectsDidChange = 0
        var didSave = 0
        var didSaveObjectIDs = 0
        var remoteChange = 0

        static let none = Counts()

        var description: String {
            "objectsDidChange \(objectsDidChange), didSave \(didSave), "
                + "didSaveObjectIDs \(didSaveObjectIDs), remoteChange \(remoteChange)"
        }
    }

    private(set) var counts = Counts()
    private var tokens: [NSObjectProtocol] = []

    /// Saves are counted only for contexts of `viewContext`'s coordinator, so that a save a
    /// task of an earlier test left running cannot be counted here.
    init(viewContext: NSManagedObjectContext) {
        let center = NotificationCenter.default
        let coordinator = viewContext.persistentStoreCoordinator
        let isThisStore: @Sendable (Notification) -> Bool = { notification in
            (notification.object as? NSManagedObjectContext)?.persistentStoreCoordinator === coordinator
        }
        tokens.append(center.addObserver(
            forName: .NSManagedObjectContextObjectsDidChange,
            object: viewContext,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.counts.objectsDidChange += 1 }
        })
        tokens.append(center.addObserver(
            forName: .NSManagedObjectContextDidSave,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard isThisStore(notification) else { return }
            MainActor.assumeIsolated { self?.counts.didSave += 1 }
        })
        tokens.append(center.addObserver(
            forName: NSManagedObjectContext.didSaveObjectIDsNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard isThisStore(notification) else { return }
            MainActor.assumeIsolated { self?.counts.didSaveObjectIDs += 1 }
        })
        tokens.append(center.addObserver(
            forName: .NSPersistentStoreRemoteChange,
            object: coordinator,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.counts.remoteChange += 1 }
        })
    }

    func stop() {
        tokens.forEach(NotificationCenter.default.removeObserver)
        tokens = []
    }
}
