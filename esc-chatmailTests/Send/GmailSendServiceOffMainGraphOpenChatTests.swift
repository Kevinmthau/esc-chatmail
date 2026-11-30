import XCTest
import CoreData
import Combine
@testable import esc_chatmail

/// A send the off-main writer makes, in a chat that is open and follows its latest messages,
/// with the view context merging every save by itself, as the app's does (`CoreDataStack`:
/// `automaticallyMergesChangesFromParent`). Architecture review 2026-11, concurrency-model#3
/// step 3, Part B's review: the writer merged its save into the view context on top of that
/// merge, so the chat heard of the send twice, counted the message twice (8 to 10), and gave up
/// the tail append (chat-transcript-ui#2) for a reload of its window.
///
/// The view context is a `MainQueueFetchRecordingContext` with its automatic merge turned on.
@MainActor
final class GmailSendServiceOffMainGraphOpenChatTests: XCTestCase {
    nonisolated private static let fixedNow = Date(timeIntervalSinceReferenceDate: 816_000_000)

    private var stack: TestCoreDataStack!
    private var viewContext: MainQueueFetchRecordingContext!

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack()
        viewContext = MainQueueFetchRecordingContext.make(retiredWith: stack)
        viewContext.automaticallyMergesChangesFromParent = true
    }

    override func tearDown() {
        viewContext = nil
        stack = nil
        super.tearDown()
    }

    /// The send reaches the open chat once, before its handle returns: the count goes from 8
    /// to 9, the row is appended in place with the send's entrance animation, one insertion is
    /// announced, and no window load starts, then or after the change's tasks have run.
    ///
    /// Revert-check: deleting the `guard !merges.hasMerged(savedObjectIDs) else { return }` in
    /// `ViewContextMergingWriter.mergeOnce` (so the writer merges on top of the automatic merge)
    /// fails the count, the insertion events and the load generation.
    func testWriterSend_inAFollowedChat_isCountedOnce_andAppendedInPlace() async throws {
        let (state, conversationID, messages) = try await makeFollowedChat()
        defer { state.cleanup() }
        var insertionEvents: [VirtualScrollInsertedMessageEvent] = []
        let eventsCancellable = state.insertedVisibleMessageEvents.sink { insertionEvents.append($0) }
        defer { eventsCancellable.cancel() }
        let loadGenerationBeforeSend = state.windowLoadGeneration
        let initialRows = state.visibleMessages
        let routes = OptimisticWriteRouteRecorder()
        let fixedNow = Self.fixedNow
        let service = GmailSendService(
            viewContext: viewContext,
            stampClock: OptimisticSendClock(deviceNow: { fixedNow }, estimatedServerNow: { nil }),
            optimisticWriteRoute: { routes.route(for: $0) }
        )

        let handle = try await service.createOptimisticMessage(
            to: ["friend@example.com"],
            body: "Sent from the open chat",
            optimisticConversation: .existingConversation(.init(objectID: conversationID))
        )

        XCTAssertEqual(routes.routes, [.offMainWriter])
        let sentID = try XCTUnwrap(service.fetchMessageSync(byID: handle.optimisticMessageID)?.objectID)
        XCTAssertEqual(state.totalMessageCount, 9)
        XCTAssertEqual(
            state.visibleMessages.map(\.objectID),
            Array(messages.suffix(4)).map(\.objectID) + [sentID]
        )
        XCTAssertEqual(Array(state.visibleMessages.prefix(4)), initialRows)
        XCTAssertEqual(insertionEvents.map(\.messageIDs), [[sentID]])
        XCTAssertEqual(state.localSendAppendedMessageIDs, [sentID])
        XCTAssertEqual(state.windowLoadGeneration, loadGenerationBeforeSend)
        XCTAssertTrue(state.pendingInsertedMessageEvents.isEmpty)
        XCTAssertFalse(viewContext.hasChanges)

        // Nothing follows up with a reload, nor arrives twice: once every task a change can
        // schedule a reload through has drained, a reload would have moved the generation.
        await viewContext.perform(schedule: .enqueued) {}
        for _ in 0..<2 {
            for key in [
                state.appendedArrivalCountCheckTaskKey,
                state.datasetReconcileTaskKey,
                state.unclassifiedRefreshCountTaskKey,
                state.postSyncValidationTaskKey
            ] {
                await state.taskManager.waitForCompletion(of: key)
            }
        }
        XCTAssertEqual(state.totalMessageCount, 9)
        XCTAssertEqual(insertionEvents.count, 1)
        XCTAssertEqual(state.windowLoadGeneration, loadGenerationBeforeSend)
        XCTAssertEqual(
            state.visibleMessages.map(\.objectID),
            Array(messages.suffix(4)).map(\.objectID) + [sentID]
        )
    }

    // MARK: - Helpers

    /// A stored conversation of eight messages, an hour before the send's clock, open in a
    /// `VirtualScrollState` that shows and follows the latest four.
    private func makeFollowedChat() async throws -> (VirtualScrollState, NSManagedObjectID, [Message]) {
        let start = Self.fixedNow.addingTimeInterval(-3_600)
        let conversation = ConversationBuilder()
            .withDisplayName("Friend")
            .withLastMessageDate(start.addingTimeInterval(7))
            .visible()
            .build(in: viewContext)
        var messages: [Message] = []
        for index in 0..<8 {
            messages.append(MessageBuilder()
                .withId("open-chat-send-\(String(format: "%02d", index))")
                .withSubject("open-chat-send-\(index)")
                .withDate(start.addingTimeInterval(TimeInterval(index)))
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
        XCTAssertEqual(state.totalMessageCount, 8)
        return (state, conversation.objectID, messages)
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
