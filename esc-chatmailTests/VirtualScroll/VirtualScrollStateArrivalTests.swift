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
        XCTAssertEqual(refreshedEvents.last?.publishedLatestWindowIDs, Set(state.visibleMessages.map(\.objectID)))
        XCTAssertEqual(state.localSendAppendedMessageIDs, [])
        XCTAssertNil(state.rowForGrouping(atAbsoluteIndex: 9))

        // Nothing follows up with a reload either, the count check after the arrival
        // included: once every task a change can schedule one through has drained, a
        // reload would have moved the generation.
        for key in [
            state.appendedArrivalCountCheckTaskKey,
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

    func testPendingInsertionDoesNotMakeAHistoricalPageAPublishedLatestWindow() async throws {
        let (state, _, messages) = try await makeFollowedChat()
        defer { state.cleanup() }
        let rowID = try XCTUnwrap(messages.last?.objectID)
        // A count ahead of the published page, as when the merge precedes its reload.
        state.totalMessageCount += 1
        state.pendingInsertedMessageEvents = [.init(id: UUID(), messageIDs: [rowID])]
        XCTAssertTrue(state.isShowingLatestWindow)
        var refresh: VirtualScrollInsertedMessageRefresh?
        let observation = state.refreshedInsertedMessageEvents.sink { refresh = $0 }
        defer { observation.cancel() }
        state.resolvePendingInsertedMessageEvents()
        let report = try XCTUnwrap(refresh)
        XCTAssertTrue(report.publishedLatestWindowIDs.isEmpty)
        XCTAssertTrue(report.messageIDsInLatestWindow.isEmpty)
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

    // MARK: - What an append must not hide

    /// A change that moves a window row to Trash schedules a reconcile; an arrival after the
    /// tail merged before that reconcile has run must not be appended over it, or the queued
    /// reconcile finds a window it did not capture, does nothing, and the trashed row stays on
    /// screen. The arrival takes the reload, whose task replaces the queued one. Found by the
    /// review's probe, with manual merges and with the view context's own automatic merging.
    /// Two checks catch this one, each alone enough: that refusal, and the count check after
    /// an appended arrival (the trash moves the count), which the re-date below does not reach.
    ///
    /// Revert-check: dropping `!taskManager.hasTask(datasetReconcileTaskKey)` from
    /// `VirtualScrollState.tailAppendMessages` and `scheduleAppendedArrivalCountCheck()` from
    /// `VirtualScrollState.publishTailAppend` together keeps the trashed row on screen with a
    /// count of 9. Either alone keeps this passing.
    func testTrashThenArrival_mergedBeforeTheReconcileRuns_reloadsWithoutTheTrashedRow() async throws {
        let (state, conversation, messages) = try await makeFollowedChat()
        defer { state.cleanup() }
        let trashed = messages[6].objectID

        let trash = try await backgroundSave { context in
            let message = try XCTUnwrap(try context.existingObject(with: trashed) as? Message)
            message.addToLabels(LabelBuilder().trash().build(in: context))
            return trashed
        }
        let arrival = try await backgroundSave { context in
            try Self.insertMessage(id: "virtual-scroll-arrival", date: 8, conversation: conversation, in: context)
        }
        // Both merges in one main-actor turn, ahead of the reconcile the first schedules.
        viewContext.mergeChanges(fromContextDidSave: trash.notification)
        viewContext.mergeChanges(fromContextDidSave: arrival.notification)

        await waitUntil {
            !state.visibleMessages.map(\.objectID).contains(trashed) &&
                state.visibleMessages.last?.objectID == arrival.objectID &&
                !state.isLoadingMore
        }
        await joinTheChangeTasks(of: state)
        XCTAssertFalse(state.visibleMessages.map(\.objectID).contains(trashed))
        XCTAssertEqual(state.visibleMessages.last?.objectID, arrival.objectID)
        XCTAssertEqual(state.totalMessageCount, 8)
    }

    /// The same race with a window row re-dated before the window: the transcript stays in
    /// order. The count does not move here, so only the refusal above catches it.
    ///
    /// Revert-check: as above, dropping `!taskManager.hasTask(datasetReconcileTaskKey)` leaves
    /// a row dated 0.5 s between rows dated 5 and 7.
    func testRedateThenArrival_mergedBeforeTheReconcileRuns_keepsTheTranscriptInOrder() async throws {
        let (state, conversation, messages) = try await makeFollowedChat()
        defer { state.cleanup() }
        let moved = messages[6].objectID

        let redate = try await backgroundSave { context in
            let message = try XCTUnwrap(try context.existingObject(with: moved) as? Message)
            message.internalDate = Date(timeIntervalSince1970: 0.5)
            return moved
        }
        let arrival = try await backgroundSave { context in
            try Self.insertMessage(id: "virtual-scroll-arrival", date: 8, conversation: conversation, in: context)
        }
        viewContext.mergeChanges(fromContextDidSave: redate.notification)
        viewContext.mergeChanges(fromContextDidSave: arrival.notification)

        await waitUntil {
            state.visibleMessages.last?.objectID == arrival.objectID && !state.isLoadingMore
        }
        await joinTheChangeTasks(of: state)
        let dates = state.visibleMessages.map(\.internalDate)
        XCTAssertEqual(dates, dates.sorted(), "Rows out of order: \(dates.map(\.timeIntervalSince1970))")
        XCTAssertFalse(state.visibleMessages.map(\.objectID).contains(moved), "The re-dated row is before the window")
    }

    /// Another conversation's messages, never loaded in the view context, are moved into the
    /// open chat in one save, which reaches the chat as no Message change at all. An arrival
    /// after that is appended, and its count check finds the store holding more than the
    /// window counts and reloads: the moved-in message dated inside the window is shown.
    ///
    /// Revert-check: dropping `scheduleAppendedArrivalCountCheck()` from
    /// `VirtualScrollState.publishTailAppend` leaves the moved-in message out and the count at 9.
    func testUnseenMergeIntoTheChat_thenArrival_theCountCheckReloads() async throws {
        let (state, conversation, _) = try await makeFollowedChat()
        defer { state.cleanup() }
        let otherIDs = try await backgroundSaveIDs { context in
            let other = ConversationBuilder().visible().recentlyActive().build(in: context)
            let inside = MessageBuilder()
                .withId("virtual-scroll-b-inside")
                .withSubject("b-inside")
                .withDate(Date(timeIntervalSince1970: 6.5))
                .inConversation(other)
                .build(in: context)
            let older = MessageBuilder()
                .withId("virtual-scroll-b-older")
                .withSubject("b-older")
                .withDate(Date(timeIntervalSince1970: 0.2))
                .inConversation(other)
                .build(in: context)
            try context.obtainPermanentIDs(for: [other, inside, older])
            return [other.objectID, inside.objectID, older.objectID]
        }
        let mergeIn = try await backgroundSave { context in
            let chat = try XCTUnwrap(try context.existingObject(with: conversation) as? Conversation)
            for id in otherIDs.dropFirst() {
                let message = try XCTUnwrap(try context.existingObject(with: id) as? Message)
                message.conversation = chat
            }
            context.delete(try context.existingObject(with: otherIDs[0]))
            return chat.objectID
        }
        viewContext.mergeChanges(fromContextDidSave: mergeIn.notification)
        await joinTheChangeTasks(of: state)
        XCTAssertEqual(state.totalMessageCount, 8, "Precondition: the chat did not see the merge")

        let arrival = try await backgroundSave { context in
            try Self.insertMessage(id: "virtual-scroll-arrival", date: 8, conversation: conversation, in: context)
        }
        viewContext.mergeChanges(fromContextDidSave: arrival.notification)
        XCTAssertEqual(state.visibleMessages.last?.objectID, arrival.objectID, "The arrival is appended")

        await waitUntil {
            state.visibleMessages.map(\.objectID).contains(otherIDs[1]) && !state.isLoadingMore
        }
        await joinTheChangeTasks(of: state)
        XCTAssertTrue(state.visibleMessages.map(\.objectID).contains(otherIDs[1]))
        XCTAssertEqual(state.totalMessageCount, 11)
    }

    /// The count check after an arrival refuses no append while it waits: a second arrival
    /// merged straight after the first is appended in its own merge's turn too, with nothing
    /// fetched on the view context, and the one count that follows agrees.
    ///
    /// Revert-check: the check refusing appends while it waits
    /// (`needsUnclassifiedRefreshCountReconciliation = true` in
    /// `VirtualScrollState.publishTailAppend`, which the append's guard reads) sends the second
    /// arrival to the reload: the second assertion fails.
    func testTwoArrivalsBackToBack_areBothAppendedInTheirMergesTurns() async throws {
        let (state, conversation, _) = try await makeFollowedChat()
        defer { state.cleanup() }
        let loadGenerationBeforeArrivals = state.windowLoadGeneration
        viewContext.resetRecordedFetches()

        let first = try await mergeBackgroundSave { context in
            try Self.insertMessage(id: "virtual-scroll-arrival-1", date: 8, conversation: conversation, in: context)
        }
        XCTAssertEqual(state.visibleMessages.last?.objectID, first)
        let second = try await mergeBackgroundSave { context in
            try Self.insertMessage(id: "virtual-scroll-arrival-2", date: 9, conversation: conversation, in: context)
        }
        XCTAssertEqual(state.visibleMessages.last?.objectID, second)
        XCTAssertEqual(viewContext.messageFetches, [])

        await joinTheChangeTasks(of: state)
        XCTAssertEqual(state.windowLoadGeneration, loadGenerationBeforeArrivals)
        XCTAssertEqual(state.totalMessageCount, 10)
    }

    // MARK: - Arrivals dated as the last row

    /// An arrival dated as the window's last row with a larger ID sorts after it: it is
    /// appended, and handed to auto-read with the layout it is published in.
    ///
    /// Revert-check: deciding auto-read by the date alone in
    /// `VirtualScrollState.newestVisibleInsertedMessageIDsForCurrentConversation`
    /// (`message.internalDate > lastRow.internalDate`) hands it to nobody; and
    /// `compareSortOrder` answering `.orderedAscending` for equal dates (`<=` for `<`)
    /// sends it to the reload.
    func testSameDateArrivalWithALargerID_isAppended_andHandedToAutoRead() async throws {
        let (state, conversation, _) = try await makeFollowedChat()
        defer { state.cleanup() }
        var refreshedEvents: [VirtualScrollInsertedMessageRefresh] = []
        let refreshedEventsCancellable = state.refreshedInsertedMessageEvents.sink {
            refreshedEvents.append($0)
        }
        defer { refreshedEventsCancellable.cancel() }

        let arrivalID = try await mergeBackgroundSave { context in
            try Self.insertMessage(id: "virtual-scroll-zz-tie", date: 7, conversation: conversation, in: context)
        }

        XCTAssertEqual(state.visibleMessages.last?.objectID, arrivalID, "Appended in the merge's turn")
        XCTAssertEqual(refreshedEvents.last?.messageIDsInLatestWindow, [arrivalID])
    }

    /// One dated as the last row with a smaller ID sorts before it: the reload places it.
    ///
    /// Revert-check: `compareSortOrder` answering `.orderedDescending` for equal dates (`>=`
    /// for `>`) appends it after the last row.
    func testSameDateArrivalWithASmallerID_isPlacedBeforeTheLastRow() async throws {
        let (state, conversation, messages) = try await makeFollowedChat()
        defer { state.cleanup() }

        let arrivalID = try await mergeBackgroundSave { context in
            try Self.insertMessage(id: "virtual-scroll-065", date: 7, conversation: conversation, in: context)
        }

        XCTAssertNotEqual(state.visibleMessages.last?.objectID, arrivalID, "Not appended at the end")
        await waitUntil {
            Array(state.visibleMessages.map(\.objectID).suffix(2)) == [arrivalID, messages[7].objectID] &&
                !state.isLoadingMore
        }
        XCTAssertEqual(Array(state.visibleMessages.map(\.objectID).suffix(2)), [arrivalID, messages[7].objectID])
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

    /// Joins every task a change can schedule a reload through, so what follows sees the
    /// state they left.
    private func joinTheChangeTasks(of state: VirtualScrollState) async {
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
    }

    private struct SavedChange {
        let notification: Notification
        let objectID: NSManagedObjectID
    }

    /// Runs `change` on a background context and saves it, returning its did-save notification
    /// unmerged, for a test that merges several in one turn.
    private func backgroundSave(
        _ change: @escaping @Sendable (NSManagedObjectContext) throws -> NSManagedObjectID
    ) async throws -> SavedChange {
        let background = stack.newBackgroundContext()
        let saveNotification = ArrivalSaveNotificationRecorder(object: background)
        let objectID = try await background.perform {
            let objectID = try change(background)
            try background.save()
            return objectID
        }
        let notification = try XCTUnwrap(saveNotification.first, "The background save posted no did-save")
        return SavedChange(notification: notification, objectID: objectID)
    }

    /// Runs `change` on a background context and saves it, never merging it into the view
    /// context.
    private func backgroundSaveIDs(
        _ change: @escaping @Sendable (NSManagedObjectContext) throws -> [NSManagedObjectID]
    ) async throws -> [NSManagedObjectID] {
        let background = stack.newBackgroundContext()
        return try await background.perform {
            let ids = try change(background)
            try background.save()
            return ids
        }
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
