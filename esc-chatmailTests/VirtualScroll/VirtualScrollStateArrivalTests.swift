import XCTest
import CoreData
@testable import esc_chatmail

/// What a sync arrival costs a chat that follows its latest messages (architecture
/// review 2026-11, chat-transcript-ui#2, the arrivals): a merged insert that sorts after
/// the window's last row is appended in place, in the merge's own turn, with no fetch on
/// the view context, as the user's own send is (`tailAppendMessages`). The
/// send's echo, which sync saves with the optimistic row's delete, and an arrival that
/// sorts inside the window keep the full reload.
///
/// The view context is a `MainQueueFetchRecordingContext`, which records each `Message`
/// fetch `VirtualScrollState` runs on it; the reload of a followed chat counts and fetches
/// there (`loadLatestWindow(forceViewContext: true)`), and a count cannot be recorded
/// (Swift cannot override `countForFetchRequest:error:`), so the fetch is the witness.
/// Sync's saves are made on a
/// background context and merged by hand (`mergeChanges(fromContextDidSave:)`), as the
/// app's view context merges them automatically.
@MainActor
final class VirtualScrollStateArrivalTests: XCTestCase {
    private var stack: TestCoreDataStack!
    private var viewContext: MainQueueFetchRecordingContext!

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack()
        viewContext = MainQueueFetchRecordingContext.make(retiredWith: stack)
    }

    override func tearDown() {
        viewContext = nil
        stack = nil
        super.tearDown()
    }

    /// A merged arrival after the tail is on screen when the merge returns: the count is
    /// taken by the delta, nothing is fetched on the view context, no window
    /// load starts, the auto-read layout refresh names the arrival, and it gets no
    /// entrance animation, which is for the user's own sends.
    ///
    /// Revert-check: restoring the
    /// `OutboundSendDeliveryState.localOptimisticMessageID(for: message) != nil`
    /// requirement in `VirtualScrollState.tailAppendMessages` sends the arrival through
    /// the reload, which publishes it later: the first assertion fails. Setting
    /// `localSendAppendedMessageIDs` to every appended row in
    /// `VirtualScrollState.publishTailAppend` fails the animation assertion.
    func testSyncArrivalAfterTheTail_followingLatest_isAppendedInTheMergesTurn() async throws {
        let (state, conversation, messages) = try await makeFollowedChat()
        defer { state.cleanup() }
        var refreshedEvents: [VirtualScrollInsertedMessageRefresh] = []
        let refreshedEventsCancellable = state.refreshedInsertedMessageEvents.sink {
            refreshedEvents.append($0)
        }
        defer { refreshedEventsCancellable.cancel() }
        let loadGenerationBeforeArrival = state.windowLoadGeneration
        let initialRows = state.visibleMessages
        viewContext.resetRecordedFetches()

        let arrivalID = try await mergeBackgroundSave { context in
            try Self.insertMessage(id: "virtual-scroll-arrival", date: 8, conversation: conversation, in: context)
        }

        XCTAssertEqual(
            state.visibleMessages.map(\.objectID),
            Array(messages.suffix(4)).map(\.objectID) + [arrivalID]
        )
        XCTAssertEqual(Array(state.visibleMessages.prefix(4)), initialRows)
        XCTAssertEqual(state.totalMessageCount, 9)
        XCTAssertEqual(viewContext.messageFetches, [])
        XCTAssertEqual(state.windowLoadGeneration, loadGenerationBeforeArrival)
        XCTAssertTrue(state.isShowingLatestWindow)
        XCTAssertTrue(state.pendingInsertedMessageEvents.isEmpty)
        XCTAssertEqual(refreshedEvents.last?.layoutID, state.latestWindowLayoutID)
        XCTAssertEqual(refreshedEvents.last?.messageIDsInLatestWindow, [arrivalID])
        XCTAssertEqual(state.localSendAppendedMessageIDs, [])
        XCTAssertNil(state.rowForGrouping(atAbsoluteIndex: 9))

        // Nothing follows up with a reload either: once every task a change can
        // schedule one through has drained, a reload would have moved the generation.
        for key in [
            state.datasetReconcileTaskKey,
            state.unclassifiedRefreshCountTaskKey,
            state.postSyncValidationTaskKey
        ] {
            await state.taskManager.waitForCompletion(of: key)
        }
        XCTAssertEqual(state.windowLoadGeneration, loadGenerationBeforeArrival)
        XCTAssertEqual(
            state.visibleMessages.map(\.objectID),
            Array(messages.suffix(4)).map(\.objectID) + [arrivalID]
        )
    }

    /// The send's echo is saved by sync with the delete of the optimistic row it replaces,
    /// so it is not an insertion-only change: it keeps the reload, which shows the echo
    /// where the optimistic row was.
    ///
    /// Two checks keep it there, each alone enough: the deletion terms of the `tailAppend`
    /// condition in `VirtualScrollState.handleViewContextChange`, and the count check in
    /// `VirtualScrollState.tailAppendMessages` (the insert and the delete leave the count
    /// where it was, so it does not grow by the insert).
    ///
    /// Revert-check: dropping `!hasCurrentConversationDeletion` and
    /// `!hasDeletedWindowMessage` from that condition and the `knownTotalCount ==
    /// totalMessageCount + insertedMessages.count` check together appends the echo in the
    /// merge's turn: the first assertion fails. Either alone keeps this passing.
    func testSendEcho_followingLatest_takesTheFullReload() async throws {
        let (state, conversation, messages) = try await makeFollowedChat()
        defer { state.cleanup() }
        let optimistic = try makeOptimisticMessage(date: 8, conversation: conversation)
        XCTAssertEqual(state.visibleMessages.last?.objectID, optimistic.objectID)
        let loadGenerationBeforeEcho = state.windowLoadGeneration

        let optimisticObjectID = optimistic.objectID
        let rfcMessageID = try XCTUnwrap(optimistic.messageId)
        let echoID = try await mergeBackgroundSave { context in
            let row = try XCTUnwrap(try context.existingObject(with: optimisticObjectID) as? Message)
            context.delete(row)
            let echo = try Self.insertMessage(id: "virtual-scroll-echo", date: 8, conversation: conversation, in: context)
            let echoMessage = try XCTUnwrap(try context.existingObject(with: echo) as? Message)
            echoMessage.isFromMe = true
            echoMessage.messageId = rfcMessageID
            return echo
        }

        XCTAssertFalse(
            state.visibleMessages.map(\.objectID).contains(echoID),
            "The echo is not appended in the merge's turn"
        )
        await waitUntil {
            state.visibleMessages.map(\.objectID) == Array(messages.suffix(4)).map(\.objectID) + [echoID] &&
                !state.isLoadingMore
        }
        XCTAssertNotEqual(state.windowLoadGeneration, loadGenerationBeforeEcho)
    }

    /// An arrival dated before the window's last row (a delayed delivery) is placed by
    /// the reload, not appended at the end.
    ///
    /// Revert-check: dropping the `compareSortOrder` check in
    /// `VirtualScrollState.tailAppendMessages` appends it at the end in the merge's
    /// turn: the first assertion fails.
    func testSyncArrivalSortingInsideTheWindow_takesTheFullReload() async throws {
        let (state, conversation, messages) = try await makeFollowedChat()
        defer { state.cleanup() }

        let arrivalID = try await mergeBackgroundSave { context in
            try Self.insertMessage(id: "virtual-scroll-late", date: 6.5, conversation: conversation, in: context)
        }

        XCTAssertFalse(state.visibleMessages.map(\.objectID).contains(arrivalID))
        let expectedTailIDs = [messages[6].objectID, arrivalID, messages[7].objectID]
        await waitUntil {
            state.visibleMessages.map(\.objectID).suffix(3) == expectedTailIDs[...] &&
                !state.isLoadingMore
        }
    }

    // MARK: - Helpers

    /// A chat of eight messages opened at its end, the latest window being its last four.
    private func makeFollowedChat() async throws -> (VirtualScrollState, NSManagedObjectID, [Message]) {
        let conversation = ConversationBuilder()
            .visible()
            .recentlyActive()
            .build(in: viewContext)
        var messages: [Message] = []
        for index in 0..<8 {
            messages.append(MessageBuilder()
                .withId("virtual-scroll-\(String(format: "%02d", index))")
                .withSubject("virtual-scroll-\(index)")
                .withDate(Date(timeIntervalSince1970: TimeInterval(index)))
                .inConversation(conversation)
                .build(in: viewContext))
        }
        try viewContext.save()

        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: VirtualScrollConfiguration(
                visibleItemCount: 4,
                bufferSize: 1,
                pageSize: 3,
                preloadThreshold: 1
            ),
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        let latestIDs = Array(messages.suffix(4)).map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == latestIDs && !state.isLoadingMore
        }
        return (state, conversation.objectID, messages)
    }

    /// The user's own reply as `createOptimisticMessage` saves it on the view context:
    /// a UUID ID, the deterministic RFC Message-ID that encodes it, and a permanent object
    /// ID before the save that announces it.
    private func makeOptimisticMessage(date: TimeInterval, conversation conversationID: NSManagedObjectID) throws -> Message {
        let conversation = try XCTUnwrap(try viewContext.existingObject(with: conversationID) as? Conversation)
        let optimisticID = UUID().uuidString
        let message = MessageBuilder()
            .withId(optimisticID)
            .withSubject(optimisticID)
            .withDate(Date(timeIntervalSince1970: date))
            .fromMe()
            .inConversation(conversation)
            .build(in: viewContext)
        message.messageId = MimeBuilder.messageId(forOptimisticMessageID: optimisticID)
        try viewContext.obtainPermanentIDs(for: [message])
        try viewContext.save()
        return message
    }

    private nonisolated static func insertMessage(
        id: String,
        date: TimeInterval,
        conversation conversationID: NSManagedObjectID,
        in context: NSManagedObjectContext
    ) throws -> NSManagedObjectID {
        let conversation = try XCTUnwrap(try context.existingObject(with: conversationID) as? Conversation)
        let message = MessageBuilder()
            .withId(id)
            .withSubject(id)
            .withDate(Date(timeIntervalSince1970: date))
            .inConversation(conversation)
            .build(in: context)
        try context.obtainPermanentIDs(for: [message])
        return message.objectID
    }

    /// Runs `change` on a background context, saves it, and merges the save into the view
    /// context, which posts the change the state observes before this returns.
    private func mergeBackgroundSave(
        _ change: @escaping @Sendable (NSManagedObjectContext) throws -> NSManagedObjectID
    ) async throws -> NSManagedObjectID {
        let background = stack.newBackgroundContext()
        let saveNotification = ArrivalSaveNotificationRecorder(object: background)
        let objectID = try await background.perform {
            let objectID = try change(background)
            try background.save()
            return objectID
        }
        let notification = try XCTUnwrap(saveNotification.first, "The background save posted no did-save")
        viewContext.mergeChanges(fromContextDidSave: notification)
        return objectID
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

/// The first did-save notification from `object`, recorded on whatever thread posts it.
/// The lock guards `notifications`.
private final class ArrivalSaveNotificationRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var notifications: [Notification] = []
    private var token: NSObjectProtocol?

    init(object: AnyObject) {
        token = NotificationCenter.default.addObserver(
            forName: .NSManagedObjectContextDidSave,
            object: object,
            queue: nil
        ) { [weak self] notification in
            guard let self else { return }
            self.lock.lock()
            self.notifications.append(notification)
            self.lock.unlock()
        }
    }

    deinit {
        if let token {
            NotificationCenter.default.removeObserver(token)
        }
    }

    var first: Notification? {
        lock.lock()
        defer { lock.unlock() }
        return notifications.first
    }
}
