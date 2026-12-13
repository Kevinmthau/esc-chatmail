import XCTest
import CoreData
import Combine
@testable import esc_chatmail

/// Every fixture, save, and assertion goes through the suite's `viewContext`, a
/// main-queue context from `TestCoreDataStack.makeMainQueueViewContext()`,
/// never `stack.viewContext`, which is private-queue. `VirtualScrollState` is
/// `@MainActor` and re-resolves its row cache on that context directly
/// (`VirtualScrollState+RowCache.swift:41`), which is on-queue only for a
/// main-queue context. See that helper for what the private-queue shape races.
/// Background contexts (`newBackgroundContext()`) stay private-queue and are
/// only touched inside `perform`, including by the page loaders.
///
/// The merge-driven tests opt this context into automerge instead of building
/// an `automaticallyMergesChanges: true` stack (which configures the stack's
/// private-queue context, not this one). On a main-queue context the merge
/// runs on the main queue, so it lands while the test is suspended in its
/// polls.
///
/// HONEST SCOPE: no test here can reproduce that race on demand. With
/// `-com.apple.CoreData.ConcurrencyDebug 1` the old shape traps and this shape
/// runs clean.
@MainActor
final class VirtualScrollStateTests: XCTestCase {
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

    // While chat A is open, a merged save of many messages into conversation B must not
    // fire B's fault on the view context: with both objectIDs permanent, membership is
    // decided by the relationship's destination objectID alone. Before, the UUID read
    // through KVC on the foreign Conversation loaded its row, one per distinct other
    // conversation in every merge (architecture review 2026-11,
    // gap-change-propagation-pipeline#3, chat-transcript-ui#6). A SQLite store, so that
    // the merged rows arrive as faults as they do in the app.
    // Revert-check: the permanent-ID short-circuit in
    // `VirtualScrollState.belongsToCurrentConversation` (`isCurrentConversation`): B is
    // then loaded in the view context after the merge, `isFault` false.
    func testMergedSaveIntoAnotherConversation_leavesThatConversationAFault() async throws {
        let sqliteStack = TestCoreDataStack(storeKind: .sqlite)
        let mergingContext = sqliteStack.makeMainQueueViewContext()
        mergingContext.automaticallyMergesChangesFromParent = true
        // Keeps the merged B registered, so the assertion sees the object the
        // classification touched and not one released when the handler returned.
        mergingContext.retainsRegisteredObjects = true
        let conversationA = ConversationBuilder()
            .visible()
            .recentlyActive()
            .build(in: mergingContext)
        for index in 0..<3 {
            _ = MessageBuilder()
                .withId("chat-a-\(index)")
                .withSubject("chat-a-\(index)")
                .withDate(Date(timeIntervalSince1970: TimeInterval(index)))
                .inConversation(conversationA)
                .build(in: mergingContext)
        }
        try mergingContext.save()

        let state = VirtualScrollState(
            conversationId: conversationA.id.uuidString,
            viewContext: mergingContext,
            makeBackgroundContext: { sqliteStack.newBackgroundContext() }
        )
        defer { state.cleanup() }
        await waitUntil {
            state.initialLoadPhase == .loaded && state.visibleMessages.count == 3
        }

        let background = sqliteStack.newBackgroundContext()
        let (conversationBID, lastMessageBID): (NSManagedObjectID, NSManagedObjectID) = try await background.perform {
            let conversationB = ConversationBuilder()
                .visible()
                .recentlyActive()
                .build(in: background)
            var lastMessage: Message?
            for index in 0..<50 {
                lastMessage = MessageBuilder()
                    .withId("chat-b-\(index)")
                    .withSubject("chat-b-\(index)")
                    .withDate(Date(timeIntervalSince1970: TimeInterval(100 + index)))
                    .inConversation(conversationB)
                    .build(in: background)
            }
            try background.save()
            return (conversationB.objectID, lastMessage!.objectID)
        }

        await waitUntil {
            mergingContext.registeredObjects.contains { $0.objectID == lastMessageBID }
        }

        let mergedConversationB = mergingContext.registeredObjects.first { $0.objectID == conversationBID }
        XCTAssertTrue(
            mergedConversationB?.isFault ?? true,
            "Classifying another conversation's merged messages loaded that conversation's row"
        )
        XCTAssertEqual(state.visibleMessages.count, 3, "Chat A's window is untouched")
        XCTAssertEqual(state.totalMessageCount, 3)
    }

    func testReconcileWindowAfterDatasetMutation_echoSwapMerged_readsCountAndPageThroughPageLoader() async throws {
        stack = TestCoreDataStack(storeKind: .sqlite)
        let recordingContext = MainQueueFetchRecordingContext.make(retiredWith: stack)
        viewContext = recordingContext
        recordingContext.automaticallyMergesChangesFromParent = true
        let (conversation, messages) = try makeConversationWithMessages(count: 8)
        let recorder = RangeRecorder()
        let stack = self.stack!
        let loader: VirtualScrollState.MessagePageLoader = { id, range, objectID, context in
            await recorder.record(range)
            return await VirtualScrollState.loadMessagePage(
                conversationId: id, range: range, conversationObjectID: objectID, in: context
            )
        }
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: VirtualScrollConfiguration(visibleItemCount: 4, bufferSize: 1, pageSize: 3, preloadThreshold: 1),
            initialWindowPosition: .end,
            viewContext: viewContext, makeBackgroundContext: { stack.newBackgroundContext() }, pageLoader: loader
        )
        defer { state.cleanup() }
        await waitUntil { state.visibleMessages.count == 4 && !state.isLoadingMore }
        let optimisticID = UUID().uuidString
        let optimistic = makeMessage(id: optimisticID, date: 8, conversation: conversation)
        optimistic.isFromMe = true
        optimistic.messageId = MimeBuilder.messageId(forOptimisticMessageID: optimisticID)
        try viewContext.obtainPermanentIDs(for: [optimistic])
        try viewContext.save()
        await waitUntil { state.visibleMessages.last?.objectID == optimistic.objectID && !state.isLoadingMore }
        await state.taskManager.waitForCompletion(of: state.appendedArrivalCountCheckTaskKey)
        XCTAssertFalse(state.hasUnsavedMessageChangesInConversation, "Dirty before merge: \(viewContext.updatedObjects.compactMap { ($0 as? Message)?.changedValues().keys.sorted() })")
        let before = await recorder.snapshot().count
        let originalID = optimistic.objectID
        let survivorID = messages[7].objectID
        let conversationObjectID = conversation.objectID
        let background = stack.newBackgroundContext()
        // Capture the reload itself, after Core Data has applied the merge's own changes.
        let resetToken = NotificationCenter.default.addObserver(
            forName: .NSManagedObjectContextDidMergeChangesObjectIDs, object: recordingContext, queue: nil
        ) { _ in
            MainActor.assumeIsolated { recordingContext.resetRecordedFetches() }
        }
        defer { NotificationCenter.default.removeObserver(resetToken) }
        recordingContext.resetRecordedFetches()
        let echoID = try await background.perform {
            let remoteConversation = try background.existingObject(with: conversationObjectID) as! Conversation
            let optimistic = try background.existingObject(with: originalID) as! Message
            let survivor = try background.existingObject(with: survivorID) as! Message
            survivor.subject = "Refreshed synthetic subject"
            let rfcMessageID = optimistic.messageId
            background.delete(optimistic)
            let echo = MessageBuilder().withId("synthetic-echo")
                .withSubject("Echo").withDate(Date(timeIntervalSince1970: 8))
                .inConversation(remoteConversation).fromMe().build(in: background)
            echo.messageId = rfcMessageID
            try background.save()
            return echo.objectID
        }
        await waitUntil { state.visibleMessages.contains { $0.objectID == echoID } &&
            !state.visibleMessages.contains { $0.objectID == originalID } && !state.isLoadingMore }
        await state.taskManager.waitForCompletion(of: state.datasetReconcileTaskKey)
        let after = await recorder.snapshot().count
        XCTAssertGreaterThanOrEqual(after - before, 2, "total=\(state.totalMessageCount) window=\(String(describing: state.messageWindow)) pending=\(state.pendingInsertedMessageEvents.count) contextChanged=\(viewContext.hasChanges) deleted=\(viewContext.deletedObjects.map { "changes=\($0.hasChanges) keys=\($0.changedValues().keys.sorted())" })")
        XCTAssertEqual(recordingContext.messageFetches.map(\.selfInIDCount), [5, nil])
        XCTAssertEqual(recordingContext.messageFetches.last?.predicate, "SELF IN $batch")
        XCTAssertEqual(state.visibleMessages.first { $0.objectID == survivorID }?.subject, "Refreshed synthetic subject")
        XCTAssertEqual(state.visibleMessages.count, 5)
        XCTAssertTrue(state.committedMergedDeletionIDs.contains(originalID))
        recordingContext.reset()
        XCTAssertTrue(state.committedMergedDeletionIDs.isEmpty)
    }

    /// Gmail replaced the Message-ID on a reply sent from the iPhone
    /// (2026-12-10: `<CALGRnD8…>` where the app wrote `<esc-…>`), so the echo
    /// decodes to no optimistic ID. The transcript learns the pairing from the
    /// merged save that swaps the rows, and the echo keeps the optimistic
    /// bubble's identity: one view refreshed in place, not one animating out
    /// while the other animates in. The optimistic row's mutation record is
    /// deleted in the same save, as sync's consumption does, naming the echo's
    /// Gmail ID.
    /// Revert-check: the `learnOutboundSendIdentityAliases(in:unreportedOptimisticDeletionIDs:)` call in
    /// `VirtualScrollState.handleViewContextChange` (the echo's identity is
    /// then `.message(objectID)`).
    func testMergedEchoWithReplacedMessageID_keepsTheOptimisticRowsDisplayIdentity() async throws {
        stack = TestCoreDataStack(storeKind: .sqlite)
        viewContext = stack.makeMainQueueViewContext()
        viewContext.automaticallyMergesChangesFromParent = true
        let (conversation, _) = try makeConversationWithMessages(count: 4)
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }
        await waitUntil { state.visibleMessages.count == 4 && !state.isLoadingMore }

        let optimisticID = UUID().uuidString
        let optimistic = makeMessage(id: optimisticID, date: 8, conversation: conversation)
        optimistic.isFromMe = true
        optimistic.messageId = MimeBuilder.messageId(forOptimisticMessageID: optimisticID)
        let record = OutboundSendMutationRecord(context: viewContext)
        record.id = optimisticID
        record.conversationId = conversation.id
        record.createdAt = Date(timeIntervalSince1970: 8)
        record.storeCommittedSend(GmailSendService.SendResult(messageId: "gmail-echo-id", threadId: "gmail-thread"))
        try viewContext.obtainPermanentIDs(for: [optimistic, record])
        try viewContext.save()
        await waitUntil { state.visibleMessages.last?.objectID == optimistic.objectID && !state.isLoadingMore }
        let optimisticIdentity = try XCTUnwrap(state.visibleMessages.last?.displayIdentity)
        XCTAssertEqual(optimisticIdentity, .outboundSend(optimisticMessageID: optimisticID))

        let originalID = optimistic.objectID
        let recordID = record.objectID
        let conversationObjectID = conversation.objectID
        let background = stack.newBackgroundContext()
        let echoID = try await background.perform {
            let remoteConversation = try background.existingObject(with: conversationObjectID) as! Conversation
            background.delete(try background.existingObject(with: originalID))
            background.delete(try background.existingObject(with: recordID))
            let echo = MessageBuilder().withId("gmail-echo-id")
                .withSubject("Echo").withDate(Date(timeIntervalSince1970: 8))
                .inConversation(remoteConversation).fromMe().build(in: background)
            echo.messageId = "<CALGRnD8synthetic@mail.gmail.com>"
            try background.save()
            return echo.objectID
        }
        await waitUntil { state.visibleMessages.contains { $0.objectID == echoID } &&
            !state.visibleMessages.contains { $0.objectID == originalID } && !state.isLoadingMore }
        await state.taskManager.waitForCompletion(of: state.datasetReconcileTaskKey)

        let echoRow = try XCTUnwrap(state.visibleMessages.first { $0.objectID == echoID })
        XCTAssertEqual(echoRow.displayIdentity, optimisticIdentity)
        XCTAssertFalse(echoRow.isAwaitingSyncEcho, "The echo is no optimistic row")
        XCTAssertEqual(state.outboundSendIdentityAliases, ["gmail-echo-id": optimisticID])
    }

    func testMergedEchoWithLocalDeletion_automaticReconciliationUsesViewContext() async throws {
        try await exerciseMergedEchoWithLocalDeletion(localDeletion: true, deferred: false)
    }

    func testMergedEchoWithLocalDeletion_deferredLatestReplayUsesViewContext() async throws {
        try await exerciseMergedEchoWithLocalDeletion(localDeletion: true, deferred: true)
    }

    func testMergedEchoWithoutLocalDeletion_deferredLatestReplayUsesPageLoader() async throws {
        try await exerciseMergedEchoWithLocalDeletion(localDeletion: false, deferred: true)
    }

    private func exerciseMergedEchoWithLocalDeletion(localDeletion: Bool, deferred: Bool) async throws {
        stack = TestCoreDataStack(storeKind: .sqlite)
        let recording = MainQueueFetchRecordingContext.make(retiredWith: stack)
        viewContext = recording
        recording.automaticallyMergesChangesFromParent = true
        let (conversation, messages) = try makeConversationWithMessages(count: 5)
        let optimistic = messages[4]
        optimistic.isFromMe = true
        optimistic.messageId = MimeBuilder.messageId(forOptimisticMessageID: UUID().uuidString)
        try viewContext.save()
        let optimisticID = optimistic.objectID
        let locallyDeletedID = messages[3].objectID
        let conversationID = conversation.objectID
        let stack = self.stack!
        let recorder = RangeRecorder()
        let gates = PageLoadGates()
        await gates.open(1) // Initial page; the second page is the in-flight latest load.
        let loader: VirtualScrollState.MessagePageLoader = { id, range, objectID, context in
            await recorder.record(range)
            if !range.isEmpty {
                let call = await gates.arrive()
                while call == 2, await !gates.isOpen(call), !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
            }
            return await VirtualScrollState.loadMessagePage(
                conversationId: id, range: range, conversationObjectID: objectID, in: context
            )
        }
        let state = VirtualScrollState(conversationId: conversation.id.uuidString,
            initialWindowPosition: .end, viewContext: recording,
            makeBackgroundContext: { stack.newBackgroundContext() }, pageLoader: loader)
        defer { state.cleanup() }
        await waitUntil { state.visibleMessages.count == 5 && !state.isLoadingMore }
        var inFlight: Task<Bool, Never>?
        if deferred {
            inFlight = Task { await state.loadLatestWindow(datasetRetryAttemptsRemaining: 0) }
            await waitUntilArrivedPageLoads(2, in: gates)
        }
        if localDeletion {
            recording.delete(messages[3])
            recording.processPendingChanges()
            if !deferred {
                await waitUntil { !state.visibleMessages.contains { $0.objectID == locallyDeletedID } && !state.isLoadingMore }
                await state.taskManager.waitForCompletion(of: state.datasetReconcileTaskKey)
            }
        }
        let before = await recorder.snapshot().count
        recording.resetRecordedFetches()
        let background = stack.newBackgroundContext()
        let echoID = try await background.perform {
            let conversation = try background.existingObject(with: conversationID) as! Conversation
            let old = try background.existingObject(with: optimisticID) as! Message
            let header = old.messageId
            background.delete(old)
            let echo = MessageBuilder().withId("synthetic-deferred-echo")
                .withDate(Date(timeIntervalSince1970: 4)).inConversation(conversation)
                .fromMe().build(in: background)
            echo.messageId = header
            try background.save()
            return echo.objectID
        }
        await waitUntil { state.committedMergedDeletionIDs.contains(optimisticID) }
        XCTAssertTrue(recording.deletedObjects.contains { $0.objectID == optimisticID })
        if localDeletion {
            XCTAssertTrue(recording.deletedObjects.contains { $0.objectID == locallyDeletedID })
            XCTAssertFalse(state.committedMergedDeletionIDs.contains(locallyDeletedID))
            XCTAssertTrue(state.hasUnsavedMessageChangesInConversation)
        }
        if deferred {
            await waitUntil { state.needsDatasetReconciliationAfterCurrentLoad }
            await gates.open(2)
            _ = await inFlight?.value
        }
        await waitUntil { state.visibleMessages.contains { $0.objectID == echoID } &&
            !state.visibleMessages.contains { $0.objectID == optimisticID } && !state.isLoadingMore }
        await state.taskManager.waitForCompletion(of: state.datasetReconcileTaskKey)
        XCTAssertEqual(state.visibleMessages.count, localDeletion ? 4 : 5)
        if localDeletion {
            XCTAssertFalse(state.visibleMessages.contains { $0.objectID == locallyDeletedID })
            XCTAssertTrue(recording.messageFetches.contains { !$0.predicate.contains("SELF IN") },
                          "The mixed deletion must read the pending view-context page")
        } else {
            let after = await recorder.snapshot().count
            XCTAssertGreaterThanOrEqual(after - before, 2, "The saved deferred replay must read count and page through the loader")
            XCTAssertFalse(recording.messageFetches.contains { !$0.predicate.contains("SELF IN") },
                           "A saved replay must not fetch a view-context page")
        }
    }

    func testReconcileWindowAfterDatasetMutation_existingOptimisticEcho_readsPageLoader() async throws {
        stack = TestCoreDataStack(storeKind: .sqlite)
        let recordingContext = MainQueueFetchRecordingContext.make(retiredWith: stack)
        viewContext = recordingContext
        recordingContext.automaticallyMergesChangesFromParent = true
        let (conversation, messages) = try makeConversationWithMessages(count: 3)
        let optimisticID = UUID().uuidString
        messages[2].id = optimisticID
        messages[2].isFromMe = true
        messages[2].messageId = MimeBuilder.messageId(forOptimisticMessageID: optimisticID)
        try viewContext.save()
        let recorder = RangeRecorder()
        let stack = self.stack!
        let loader: VirtualScrollState.MessagePageLoader = { id, range, objectID, context in
            await recorder.record(range)
            return await VirtualScrollState.loadMessagePage(
                conversationId: id, range: range, conversationObjectID: objectID, in: context
            )
        }
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            initialWindowPosition: .end,
            viewContext: viewContext, makeBackgroundContext: { stack.newBackgroundContext() }, pageLoader: loader
        )
        defer { state.cleanup() }
        await waitUntil { state.visibleMessages.count == 3 && !state.isLoadingMore }
        let optimistic = messages[2]
        XCTAssertFalse(state.hasUnsavedMessageChangesInConversation, "Dirty before merge: \(viewContext.updatedObjects.compactMap { ($0 as? Message)?.changedValues().keys.sorted() })")
        let before = await recorder.snapshot().count
        let originalID = optimistic.objectID
        let survivorID = messages[0].objectID
        let conversationObjectID = conversation.objectID
        let background = stack.newBackgroundContext()
        // Capture the reload itself, after Core Data has applied the merge's own changes.
        let resetToken = NotificationCenter.default.addObserver(
            forName: .NSManagedObjectContextDidMergeChangesObjectIDs, object: recordingContext, queue: nil
        ) { _ in
            MainActor.assumeIsolated { recordingContext.resetRecordedFetches() }
        }
        defer { NotificationCenter.default.removeObserver(resetToken) }
        recordingContext.resetRecordedFetches()
        let echoID = try await background.perform {
            let remoteConversation = try background.existingObject(with: conversationObjectID) as! Conversation
            let optimistic = try background.existingObject(with: originalID) as! Message
            let survivor = try background.existingObject(with: survivorID) as! Message
            survivor.subject = "Refreshed synthetic subject"
            let rfcMessageID = optimistic.messageId
            background.delete(optimistic)
            let echo = MessageBuilder().withId("synthetic-echo")
                .withSubject("Echo").withDate(Date(timeIntervalSince1970: 2))
                .inConversation(remoteConversation).fromMe().build(in: background)
            echo.messageId = rfcMessageID
            try background.save()
            return echo.objectID
        }
        await waitUntil { state.visibleMessages.contains { $0.objectID == echoID } &&
            !state.visibleMessages.contains { $0.objectID == originalID } && !state.isLoadingMore }
        await state.taskManager.waitForCompletion(of: state.datasetReconcileTaskKey)
        let after = await recorder.snapshot().count
        XCTAssertGreaterThanOrEqual(after - before, 2, "total=\(state.totalMessageCount) window=\(String(describing: state.messageWindow)) pending=\(state.pendingInsertedMessageEvents.count) contextChanged=\(viewContext.hasChanges) deleted=\(viewContext.deletedObjects.map { "changes=\($0.hasChanges) keys=\($0.changedValues().keys.sorted())" })")
        XCTAssertEqual(recordingContext.messageFetches.map(\.selfInIDCount), [3, nil])
        XCTAssertEqual(recordingContext.messageFetches.last?.predicate, "SELF IN $batch")
        XCTAssertEqual(state.visibleMessages.first { $0.objectID == survivorID }?.subject, "Refreshed synthetic subject")
        XCTAssertEqual(state.visibleMessages.count, 3)
    }

    func testReconcileWindowAfterDatasetMutation_unsavedTrashUpdate_readsViewContext() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 3)
        let labels = makeExcludedLabels()
        try viewContext.save()
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString, initialWindowPosition: .end,
            viewContext: viewContext, makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }
        await waitUntil { state.initialLoadPhase == .loaded && state.visibleMessages.count == 3 }
        let window = try XCTUnwrap(state.messageWindow)
        messages[1].addToLabels(labels.trash)
        XCTAssertTrue(state.hasUnsavedMessageChangesInConversation)
        _ = await state.reconcileWindowAfterDatasetMutation(window: window, shouldFollowLatestWindow: true)
        XCTAssertFalse(state.visibleMessages.contains { $0.objectID == messages[1].objectID })
    }

    func testLatestRetry_localTrashDuringBackgroundPage_usesViewContext() async throws {
        try await assertLatestRetryWithLocalMutation(delete: false)
    }

    func testLatestRetry_localDeletionDuringBackgroundPage_usesViewContext() async throws {
        try await assertLatestRetryWithLocalMutation(delete: true)
    }

    private func assertLatestRetryWithLocalMutation(delete: Bool) async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 3)
        let trash = makeExcludedLabels().trash
        try viewContext.save()
        let stack = self.stack!
        let gates = PageLoadGates()
        let loader: VirtualScrollState.MessagePageLoader = { id, range, objectID, context in
            if !range.isEmpty {
                let call = await gates.arrive()
                while call == 1, await !gates.isOpen(call), !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
            }
            return await VirtualScrollState.loadMessagePage(
                conversationId: id, range: range, conversationObjectID: objectID, in: context
            )
        }
        let state = VirtualScrollState(conversationId: conversation.id.uuidString,
            initialWindowPosition: .end, viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }, pageLoader: loader, autoLoad: false)
        defer { state.cleanup() }
        let load = Task { await state.loadLatestWindow() }
        await waitUntilArrivedPageLoads(1, in: gates)
        let removedID = messages[1].objectID
        if delete { viewContext.delete(messages[1]) } else { messages[1].addToLabels(trash) }
        // Model the dataset notification while the page request is suspended, without
        // scheduling a competing reconciliation that would supersede this load.
        state.messageDatasetGeneration &+= 1
        await gates.open(1)
        let loaded = await load.value
        XCTAssertTrue(loaded)
        XCTAssertFalse(state.visibleMessages.contains { $0.objectID == removedID })
        XCTAssertEqual(state.visibleMessages.count, 2)
    }

    func testProcessPendingChanges_keepsUnsavedConversationDeletionVisibleToGuard() throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 3)
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString, viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }, autoLoad: false
        )
        defer { state.cleanup() }
        viewContext.delete(messages[1])
        viewContext.processPendingChanges()
        XCTAssertTrue(state.hasUnsavedMessageChangesInConversation)
    }

    func testLoadMessagePage_returnsOrderedObjectIDsFromBackgroundContext() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 6)
        let page = await VirtualScrollState.loadMessagePage(
            conversationId: conversation.id.uuidString,
            range: 1..<4,
            in: stack.newBackgroundContext()
        )

        XCTAssertEqual(page.totalCount, 6)
        XCTAssertEqual(page.messageIDs, Array(messages[1..<4]).map(\.objectID))
    }

    func testLoadMessagePage_equalTimestampsUseStableIDOrderingAcrossPages() async throws {
        let conversation = ConversationBuilder()
            .visible()
            .recentlyActive()
            .build(in: viewContext)
        let messageIDs = ["message-d", "message-b", "message-a", "message-c"]
        var messages: [Message] = []

        for messageID in messageIDs {
            let message = makeMessage(
                id: messageID,
                date: 1,
                conversation: conversation
            )
            messages.append(message)
        }
        try viewContext.save()
        let objectIDByMessageID = Dictionary(
            uniqueKeysWithValues: messages.map { ($0.id, $0.objectID) }
        )

        let firstPage = await VirtualScrollState.loadMessagePage(
            conversationId: conversation.id.uuidString,
            range: 0..<2,
            in: stack.newBackgroundContext()
        )
        let secondPage = await VirtualScrollState.loadMessagePage(
            conversationId: conversation.id.uuidString,
            range: 2..<4,
            in: stack.newBackgroundContext()
        )
        let expectedIDs = ["message-a", "message-b", "message-c", "message-d"]
            .compactMap { objectIDByMessageID[$0] }

        XCTAssertEqual(firstPage.messageIDs + secondPage.messageIDs, expectedIDs)
        XCTAssertEqual(
            Set(firstPage.messageIDs).intersection(secondPage.messageIDs),
            []
        )
    }

    func testLoadMessagePage_emptyRangeReturnsCountWithoutFetchingMessageIDs() async throws {
        let (conversation, _) = try makeConversationWithMessages(count: 6)
        let page = await VirtualScrollState.loadMessagePage(
            conversationId: conversation.id.uuidString,
            range: 0..<0,
            in: stack.newBackgroundContext()
        )

        XCTAssertEqual(page.totalCount, 6)
        XCTAssertTrue(page.messageIDs.isEmpty)
    }

    /// The page loader on a real SQLite store, where the predicate is SQL and
    /// not evaluated in memory: the conversation's own messages, in
    /// (date, id) order across a tie, with another chat's messages and this
    /// chat's spam left out, and a count that agrees.
    ///
    /// Revert-check: dropping `conversation == %@` from
    /// `MessagePredicates.visibleInChat(conversationObjectID:)`, which
    /// `VirtualScrollState.transcriptPredicate` returns for a saved
    /// conversation, pages the other chat's messages in too.
    func testLoadMessagePage_sqliteStore_pagesOnlyTheConversationsVisibleMessagesInOrder() async throws {
        let sqliteStack = TestCoreDataStack(storeKind: .sqlite)
        let context = sqliteStack.makeMainQueueViewContext()
        let conversation = ConversationBuilder().visible().build(in: context)
        let otherConversation = ConversationBuilder().visible().build(in: context)
        let spam = LabelBuilder().spam().build(in: context)

        func message(_ id: String, date: TimeInterval, in conversation: Conversation) -> Message {
            MessageBuilder()
                .withId(id)
                .withDate(Date(timeIntervalSince1970: date))
                .inConversation(conversation)
                .build(in: context)
        }
        let first = message("a-first", date: 1, in: conversation)
        _ = message("other-chat", date: 2, in: otherConversation)
        let tiedLater = message("tied-b", date: 3, in: conversation)
        let tiedEarlier = message("tied-a", date: 3, in: conversation)
        message("spam", date: 4, in: conversation).addToLabels(spam)
        let last = message("z-last", date: 5, in: conversation)
        try context.save()

        let page = await VirtualScrollState.loadMessagePage(
            conversationId: conversation.id.uuidString,
            range: 0..<10,
            in: sqliteStack.newBackgroundContext()
        )

        XCTAssertNil(page.fetchErrorDescription)
        XCTAssertEqual(
            page.messageIDs,
            [first, tiedEarlier, tiedLater, last].map(\.objectID)
        )
        XCTAssertEqual(page.totalCount, 4)
    }

    /// A conversation the store has no row for has no stored messages: the
    /// page is empty and is not an error.
    ///
    /// HONEST SCOPE: the UUID predicate this replaced also found nothing
    /// here. The test pins that the lookup's "no such conversation" answer
    /// stays an empty page and never becomes a fetch error.
    func testLoadMessagePage_conversationNotInStore_returnsEmptyPageWithoutError() async throws {
        _ = try makeConversationWithMessages(count: 3)

        let page = await VirtualScrollState.loadMessagePage(
            conversationId: UUID().uuidString,
            range: 0..<10,
            in: stack.newBackgroundContext()
        )

        XCTAssertNil(page.fetchErrorDescription)
        XCTAssertEqual(page.messageIDs, [])
        XCTAssertEqual(page.totalCount, 0)
    }

    /// A newly composed chat: neither the conversation nor its first message
    /// is saved, so the conversation's objectID is temporary. The pending
    /// page shows the message, and no message of a saved chat.
    ///
    /// HONEST SCOPE: this passes without the `isTemporaryID` guard in
    /// `VirtualScrollState.transcriptPredicate` (iOS 27.0 simulator,
    /// 2026-11-17): asked about a temporary ID on the context that holds it,
    /// Core Data matched the unsaved message in memory. The guard keeps the
    /// app from depending on that, and this test pins the answer either way.
    func testLoadPendingMessagePage_unsavedConversation_returnsItsUnsavedMessages() async throws {
        let sqliteStack = TestCoreDataStack(storeKind: .sqlite)
        let context = sqliteStack.makeMainQueueViewContext()
        _ = MessageBuilder()
            .withId("saved-elsewhere")
            .inConversation(ConversationBuilder().visible().build(in: context))
            .build(in: context)
        try context.save()

        let conversation = ConversationBuilder().visible().build(in: context)
        let optimistic = MessageBuilder()
            .withId("optimistic")
            .inConversation(conversation)
            .build(in: context)
        XCTAssertTrue(conversation.objectID.isTemporaryID)

        let page = await VirtualScrollState.loadPendingMessagePage(
            conversationId: conversation.id.uuidString,
            range: 0..<10,
            in: context
        )

        XCTAssertNil(page.fetchErrorDescription)
        XCTAssertEqual(page.messageIDs, [optimistic.objectID])
        XCTAssertEqual(page.totalCount, 1)
    }

    /// The everyday send: the chat is saved and the reply just typed is not.
    /// The pending page asks by the conversation's objectID with pending
    /// changes included, which on a SQLite store is SQL for the saved rows
    /// and the same predicate evaluated in memory for the unsaved ones. Both
    /// must agree: the saved message and the unsaved reply, in order, and
    /// not an unsaved message of another chat or one labelled spam.
    ///
    /// Revert-check: dropping `conversation == %@` from
    /// `MessagePredicates.visibleInChat(conversationObjectID:)` pages the
    /// other chat's messages in, saved and unsaved, and
    /// `NONE labels.id IN %@` in place of its `SUBQUERY` lets the saved spam
    /// message through.
    func testLoadPendingMessagePage_sqliteStore_savedConversation_includesItsUnsavedMessages() async throws {
        let sqliteStack = TestCoreDataStack(storeKind: .sqlite)
        let context = sqliteStack.makeMainQueueViewContext()
        let conversation = ConversationBuilder().visible().build(in: context)
        let otherConversation = ConversationBuilder().visible().build(in: context)
        let spam = LabelBuilder().spam().build(in: context)

        func message(_ id: String, date: TimeInterval, in conversation: Conversation) -> Message {
            MessageBuilder()
                .withId(id)
                .withDate(Date(timeIntervalSince1970: date))
                .inConversation(conversation)
                .build(in: context)
        }
        let saved = message("saved", date: 1, in: conversation)
        _ = message("other-chat-saved", date: 2, in: otherConversation)
        message("saved-spam", date: 3, in: conversation).addToLabels(spam)
        try context.save()
        XCTAssertFalse(conversation.objectID.isTemporaryID)

        let optimistic = message("optimistic-reply", date: 4, in: conversation)
        _ = message("other-chat-optimistic", date: 5, in: otherConversation)
        message("unsaved-spam", date: 6, in: conversation).addToLabels(spam)
        XCTAssertTrue(optimistic.objectID.isTemporaryID)

        // Once looking the conversation up, as a chat's first page does, and
        // once handed its objectID, as every later page is.
        for knownConversationObjectID in [nil, conversation.objectID] {
            let page = await VirtualScrollState.loadPendingMessagePage(
                conversationId: conversation.id.uuidString,
                range: 0..<10,
                conversationObjectID: knownConversationObjectID,
                in: context
            )

            XCTAssertNil(page.fetchErrorDescription)
            XCTAssertEqual(page.messageIDs, [saved.objectID, optimistic.objectID])
            XCTAssertEqual(page.totalCount, 2)
            XCTAssertEqual(page.conversationObjectID, conversation.objectID)
        }
    }

    /// A page load that is handed the conversation's objectID asks for the
    /// messages by it and does not look the conversation up. Without it the
    /// load looks the conversation up once and hands the ID back.
    ///
    /// Revert-check: dropping the `knownConversationObjectID` return at the
    /// top of `VirtualScrollState.transcriptPredicate` makes the second load
    /// fetch the conversation too.
    func testLoadMessagePage_handedTheConversationObjectID_doesNotLookTheConversationUp() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 4)
        let coordinator = stack.persistentContainer.persistentStoreCoordinator

        let lookingUp = FetchCountingContext(coordinator: coordinator)
        let lookedUp = await VirtualScrollState.loadMessagePage(
            conversationId: conversation.id.uuidString,
            range: 0..<10,
            conversationObjectID: nil,
            in: lookingUp
        )
        XCTAssertEqual(lookingUp.fetchCount(ofEntity: "Conversation"), 1)
        XCTAssertEqual(lookedUp.conversationObjectID, conversation.objectID)

        let handedTheID = FetchCountingContext(coordinator: coordinator)
        let page = await VirtualScrollState.loadMessagePage(
            conversationId: conversation.id.uuidString,
            range: 0..<10,
            conversationObjectID: conversation.objectID,
            in: handedTheID
        )

        XCTAssertEqual(handedTheID.fetchCount(ofEntity: "Conversation"), 0)
        XCTAssertEqual(handedTheID.fetchCount(ofEntity: "Message"), 1)
        XCTAssertNil(page.fetchErrorDescription)
        XCTAssertEqual(page.messageIDs, messages.map(\.objectID))
        XCTAssertEqual(page.messageIDs, lookedUp.messageIDs)
        XCTAssertEqual(page.totalCount, 4)
    }

    /// A chat pages as it scrolls, and its conversation is one row: the
    /// scroll state keeps the objectID its first page load resolved and
    /// hands it to the loads after it.
    ///
    /// Revert-check: dropping the `cachedConversationObjectID` assignment in
    /// `VirtualScrollState.loadPage` looks the conversation up for the
    /// second page as well.
    func testLoadPage_laterPages_reuseTheConversationObjectIDTheFirstResolved() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 6)
        let contexts = FetchCountingContextFactory(
            coordinator: stack.persistentContainer.persistentStoreCoordinator
        )
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            viewContext: viewContext,
            makeBackgroundContext: { contexts.makeContext() },
            autoLoad: false
        )
        defer { state.cleanup() }
        XCTAssertNil(state.cachedConversationObjectID)

        let firstPage = await state.loadPage(0..<3)
        XCTAssertEqual(contexts.fetchCount(ofEntity: "Conversation"), 1)
        XCTAssertEqual(state.cachedConversationObjectID, conversation.objectID)

        let secondPage = await state.loadPage(3..<6)

        XCTAssertEqual(contexts.fetchCount(ofEntity: "Conversation"), 1)
        XCTAssertEqual(firstPage.messageIDs + secondPage.messageIDs, messages.map(\.objectID))
        XCTAssertEqual(secondPage.totalCount, 6)
    }

    func testInitialLoadCompletionStartsFalseAndPublishesAfterVisibleWindow() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 6)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!

        let delayedLoader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            try? await Task.sleep(nanoseconds: 100_000_000)
            return await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
        }

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: delayedLoader
        )
        defer { state.cleanup() }

        XCTAssertFalse(state.isInitialLoadComplete)

        let expectedIDs = Array(messages.prefix(3)).map(\.objectID)
        await waitUntil {
            state.isInitialLoadComplete &&
                state.visibleMessages.map(\.objectID) == expectedIDs &&
                !state.isLoadingMore
        }

        XCTAssertEqual(state.totalMessageCount, 6)
        XCTAssertEqual(state.visibleMessages.map(\.id), Array(messages.prefix(3)).map(\.id))
        XCTAssertEqual(state.initialLoadPhase, .loaded)
        XCTAssertNil(state.initialLoadFailureReason)
    }

    func testInitialLoadFromBeginning_publishesOldestMessagesChronologically() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 25)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 8,
            bufferSize: 2,
            pageSize: 8,
            preloadThreshold: 1
        )
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .beginning,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        let expectedMessages = Array(messages.prefix(8))
        await waitUntil {
            state.initialLoadPhase == .loaded &&
                state.visibleMessages.map(\.objectID) == expectedMessages.map(\.objectID) &&
                !state.isLoadingMore
        }

        XCTAssertEqual(state.visibleRangeStartIndex, 0)
        XCTAssertEqual(state.totalMessageCount, messages.count)
        XCTAssertEqual(
            state.visibleMessages.map(\.id),
            expectedMessages.map(\.id)
        )
        XCTAssertFalse(state.isShowingLatestWindow)
    }

    func testTailInsertionPreservesBeginningWindowWhenLatestFollowingIsDisabled() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 8)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 8,
            bufferSize: 2,
            pageSize: 8,
            preloadThreshold: 1
        )
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .beginning,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        state.setFollowsLatestInsertions(false)
        defer { state.cleanup() }

        let initialMessageIDs = messages.map(\.objectID)
        await waitUntil {
            state.initialLoadPhase == .loaded &&
                state.visibleMessages.map(\.objectID) == initialMessageIDs &&
                !state.isLoadingMore
        }
        XCTAssertTrue(state.isShowingLatestWindow)

        let pendingMessage = try makePendingMessage(
            id: "virtual-scroll-top-presented-tail-insert",
            date: Date(timeIntervalSince1970: 8),
            conversation: conversation
        )

        await waitUntil {
            state.totalMessageCount == 9 &&
                state.visibleMessages.map(\.objectID) == initialMessageIDs &&
                !state.isLoadingMore
        }

        XCTAssertEqual(state.visibleRangeStartIndex, 0)
        XCTAssertFalse(state.isShowingLatestWindow)

        state.setFollowsLatestInsertions(true)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == initialMessageIDs + [pendingMessage.objectID] &&
                state.isShowingLatestWindow &&
                !state.isLoadingMore
        }
    }

    func testResumeRestartsAnInterruptedInitialLoad() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 3)
        let stack = self.stack!
        var loadCount = 0
        let delayedLoader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            loadCount += 1
            if loadCount == 1 {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            return await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
        }
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: delayedLoader
        )
        defer { state.cleanup() }

        await waitUntil {
            loadCount == 1 && state.initialLoadPhase == .loading
        }
        state.cleanup()
        state.resume()

        await waitUntil {
            state.initialLoadPhase == .loaded &&
                state.visibleMessages.map(\.objectID) == messages.map(\.objectID)
        }
        XCTAssertGreaterThanOrEqual(loadCount, 2)
    }

    func testResumeReconcilesMessagesInsertedWhileAnEmptyStateWasInactive() async throws {
        let conversation = ConversationBuilder()
            .visible()
            .recentlyActive()
            .build(in: viewContext)
        try viewContext.save()
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        await waitUntil {
            state.initialLoadPhase == .empty
        }
        state.cleanup()

        let message = makeMessage(
            id: "virtual-scroll-inactive-insert",
            date: 1,
            conversation: conversation
        )
        try viewContext.save()

        state.resume()
        await waitUntil {
            state.initialLoadPhase == .loaded &&
                state.visibleMessages.map(\.objectID) == [message.objectID]
        }
    }

    func testResumePreservesAnOlderWindowWhileReconcilingItsRows() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 8)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .beginning,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        let expectedVisibleIDs = Array(messages.prefix(3)).map(\.objectID)
        await waitUntil {
            state.initialLoadPhase == .loaded &&
                state.visibleMessages.map(\.objectID) == expectedVisibleIDs
        }
        XCTAssertFalse(state.isShowingLatestWindow)
        state.cleanup()

        _ = makeMessage(
            id: "virtual-scroll-inactive-tail-insert",
            date: 100,
            conversation: conversation
        )
        try viewContext.save()

        state.resume()
        await waitUntil {
            state.totalMessageCount == 9 && !state.isLoadingMore
        }

        XCTAssertEqual(state.visibleMessages.map(\.objectID), expectedVisibleIDs)
        XCTAssertFalse(state.isShowingLatestWindow)
        XCTAssertEqual(state.scrollPosition, 0)
    }

    func testResumeLatestWindowDoesNotPublishAfterFollowingIsDisabled() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 4)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 4,
            bufferSize: 1,
            pageSize: 4,
            preloadThreshold: 1
        )
        let pause = RequestNumberPause(targetRequest: 3)
        let stack = self.stack!
        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            await pause.waitIfNeeded()
            return await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
        }
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .beginning,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        let initialMessageIDs = messages.map(\.objectID)
        await waitUntil {
            state.initialLoadPhase == .loaded &&
                state.visibleMessages.map(\.objectID) == initialMessageIDs
        }
        state.cleanup()

        _ = makeMessage(
            id: "virtual-scroll-inactive-follow-intent-tail",
            date: 10,
            conversation: conversation
        )
        try viewContext.save()

        state.resume()
        await pause.waitUntilPaused()
        state.setFollowsLatestInsertions(false)
        await pause.release()

        await waitUntil {
            state.totalMessageCount == 5 &&
                state.visibleMessages.map(\.objectID) == initialMessageIDs &&
                !state.isLoadingMore
        }

        XCTAssertEqual(state.visibleRangeStartIndex, 0)
        XCTAssertFalse(state.isShowingLatestWindow)
    }

    func testExplicitLatestWindowLoadPublishesAfterFollowingIsDisabled() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 4)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 4,
            bufferSize: 1,
            pageSize: 4,
            preloadThreshold: 1
        )
        let pause = RequestNumberPause(targetRequest: 3)
        let stack = self.stack!
        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            await pause.waitIfNeeded()
            return await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
        }
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .beginning,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        await waitUntil {
            state.initialLoadPhase == .loaded &&
                state.visibleMessages.map(\.objectID) == messages.map(\.objectID)
        }
        state.cleanup()

        let pendingMessage = makeMessage(
            id: "virtual-scroll-explicit-latest-tail",
            date: 10,
            conversation: conversation
        )
        try viewContext.save()

        let latestLoad = Task {
            await state.loadLatestWindow()
        }
        await pause.waitUntilPaused()
        state.setFollowsLatestInsertions(false)
        await pause.release()

        let didLoadLatest = await latestLoad.value
        XCTAssertTrue(didLoadLatest)
        // The pre-load window covered the whole conversation (tail-abutting),
        // so the latest reload extends it with the new tail row instead of
        // collapsing to the last visibleItemCount rows.
        XCTAssertEqual(
            state.visibleMessages.map(\.objectID),
            messages.map(\.objectID) + [pendingMessage.objectID]
        )
        XCTAssertEqual(state.totalMessageCount, 5)
        XCTAssertEqual(state.visibleRangeStartIndex, 0)
        XCTAssertTrue(state.isShowingLatestWindow)
    }

    func testEnsureVisibleMessagePublishesPendingTargetWhenFollowingIsDisabled() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 8)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 4,
            bufferSize: 1,
            pageSize: 4,
            preloadThreshold: 1
        )
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .beginning,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        let initialMessageIDs = Array(messages.prefix(4)).map(\.objectID)
        await waitUntil {
            state.initialLoadPhase == .loaded &&
                state.visibleMessages.map(\.objectID) == initialMessageIDs
        }
        state.setFollowsLatestInsertions(false)

        let pendingMessage = try makePendingMessage(
            id: "virtual-scroll-ensure-visible-pending",
            date: Date(timeIntervalSince1970: 8),
            conversation: conversation
        )
        await waitUntil {
            state.totalMessageCount == 9 &&
                state.visibleMessages.map(\.objectID) == initialMessageIDs
        }

        let didEnsureTarget = await state.ensureVisibleMessage(
            pendingMessage.objectID
        )

        XCTAssertTrue(didEnsureTarget)
        XCTAssertEqual(
            state.visibleMessages.map(\.objectID),
            Array(messages.suffix(3)).map(\.objectID) + [pendingMessage.objectID]
        )
        XCTAssertEqual(state.totalMessageCount, 9)
        XCTAssertTrue(state.isShowingLatestWindow)
    }

    func testEnsureVisibleMessageAlreadyPublishedDoesNotReloadWindow() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 4)
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        await waitUntil {
            state.initialLoadPhase == .loaded &&
                state.visibleMessages.map(\.objectID) == messages.map(\.objectID)
        }

        var publishCount = 0
        let cancellable = state.$visibleMessages.dropFirst().sink { _ in
            publishCount += 1
        }
        defer { cancellable.cancel() }

        let didEnsureTarget = await state.ensureVisibleMessage(
            messages.last!.objectID
        )

        XCTAssertTrue(didEnsureTarget)
        XCTAssertEqual(publishCount, 0)
    }

    func testEnsureVisibleMessageStopsAfterSingleRetryWhenTargetIsAbsent() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 4)
        let unrelatedConversation = ConversationBuilder()
            .visible()
            .recentlyActive()
            .build(in: viewContext)
        let unrelatedMessage = makeMessage(
            id: "virtual-scroll-unrelated-ensure-target",
            date: 10,
            conversation: unrelatedConversation
        )
        try viewContext.save()

        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        await waitUntil {
            state.initialLoadPhase == .loaded &&
                state.visibleMessages.map(\.objectID) == messages.map(\.objectID)
        }

        var publishCount = 0
        let cancellable = state.$visibleMessages.dropFirst().sink { _ in
            publishCount += 1
        }
        defer { cancellable.cancel() }

        let didEnsureTarget = await state.ensureVisibleMessage(
            unrelatedMessage.objectID
        )

        XCTAssertFalse(didEnsureTarget)
        XCTAssertEqual(publishCount, 2)
        XCTAssertEqual(
            state.visibleMessages.map(\.objectID),
            messages.map(\.objectID)
        )
    }

    func testResumeClampsHistoricalWindowAfterLargeInactiveDeletion() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 12)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .beginning,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        await waitUntil {
            state.initialLoadPhase == .loaded &&
                state.visibleMessages.map(\.objectID) ==
                Array(messages.prefix(3)).map(\.objectID)
        }
        state.markIndexVisible(6)
        let historicalIDs = Array(messages[5..<10]).map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == historicalIDs &&
                !state.isShowingLatestWindow &&
                !state.isLoadingMore
        }
        state.cleanup()

        for message in messages.prefix(10) {
            viewContext.delete(message)
        }
        try viewContext.save()

        state.resume()
        let remainingIDs = Array(messages.suffix(2)).map(\.objectID)
        await waitUntil {
            state.initialLoadPhase == .loaded &&
                state.visibleMessages.map(\.objectID) == remainingIDs &&
                state.totalMessageCount == 2 &&
                !state.isLoadingMore
        }
        XCTAssertTrue(state.isShowingLatestWindow)
        XCTAssertEqual(state.visibleRangeStartIndex, 0)
    }

    func testInitialLoadEmptyConversationPublishesEmptyPhase() async throws {
        let conversation = ConversationBuilder()
            .visible()
            .recentlyActive()
            .build(in: viewContext)
        try viewContext.save()
        let stack = self.stack!

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        await waitUntil {
            state.initialLoadPhase == .empty && !state.isLoadingMore
        }

        XCTAssertTrue(state.isInitialLoadComplete)
        XCTAssertTrue(state.visibleMessages.isEmpty)
        XCTAssertEqual(state.totalMessageCount, 0)
        XCTAssertNil(state.initialLoadFailureReason)
    }

    func testEmptyResumeFailurePublishesRetryableFailureAndManualRetryRecovers() async throws {
        let conversation = ConversationBuilder()
            .visible()
            .recentlyActive()
            .build(in: viewContext)
        try viewContext.save()
        let attempts = InitialLoadAttemptCounter()
        let stack = self.stack!

        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            let attempt = await attempts.next()
            if attempt == 4 {
                return VirtualScrollMessagePage(
                    messageIDs: [],
                    totalCount: 1,
                    fetchErrorDescription: "Injected empty-resume failure"
                )
            }
            return await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
        }

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        await waitUntil {
            state.initialLoadPhase == .empty
        }
        state.cleanup()
        let message = makeMessage(
            id: "virtual-scroll-empty-resume-retry",
            date: 1,
            conversation: conversation
        )
        try viewContext.save()

        state.resume()
        await waitUntil {
            state.initialLoadPhase == .failed &&
                state.visibleMessages.isEmpty &&
                !state.isLoadingMore
        }
        XCTAssertFalse(state.isInitialLoadComplete)
        XCTAssertNotNil(state.initialLoadFailureReason)

        state.retryInitialLoad()
        await waitUntil {
            state.initialLoadPhase == .loaded &&
                state.visibleMessages.map(\.objectID) == [message.objectID]
        }
        XCTAssertNil(state.initialLoadFailureReason)
    }

    func testInitialLoadNonzeroTotalWithoutResolvableRowsAutomaticallyRetriesAndRecovers() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 2)
        let attempts = InitialLoadAttemptCounter()
        let stack = self.stack!

        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            let attempt = await attempts.next()
            if attempt == 1 {
                return VirtualScrollMessagePage(messageIDs: [], totalCount: 2)
            }

            return await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
        }

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        await waitUntil {
            state.initialLoadPhase == .loaded &&
                state.visibleMessages.map(\.objectID) == messages.map(\.objectID)
        }

        let attemptCount = await attempts.snapshot()
        XCTAssertEqual(attemptCount, 2)
        XCTAssertNil(state.initialLoadFailureReason)
    }

    func testInitialLoadNonzeroTotalWithoutResolvableRowsFailsAfterBoundedRetryAndManualRetryRecovers() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 2)
        let attempts = InitialLoadAttemptCounter()
        let stack = self.stack!

        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            let attempt = await attempts.next()
            if attempt <= 2 {
                return VirtualScrollMessagePage(messageIDs: [], totalCount: 2)
            }

            return await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
        }

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        await waitUntil {
            state.initialLoadPhase == .failed
        }

        var attemptCount = await attempts.snapshot()
        XCTAssertEqual(attemptCount, 2)
        XCTAssertEqual(state.totalMessageCount, 2)
        XCTAssertFalse(state.isInitialLoadComplete)
        XCTAssertNotNil(state.initialLoadFailureReason)
        XCTAssertFalse(state.isLoadingMore)

        state.retryInitialLoad()
        XCTAssertEqual(state.initialLoadPhase, .loading)
        XCTAssertFalse(state.isInitialLoadComplete)
        XCTAssertNil(state.initialLoadFailureReason)

        await waitUntil {
            state.initialLoadPhase == .loaded &&
                state.visibleMessages.map(\.objectID) == messages.map(\.objectID)
        }

        attemptCount = await attempts.snapshot()
        XCTAssertEqual(attemptCount, 3)
        XCTAssertNil(state.initialLoadFailureReason)
    }

    func testInitialLoadFetchErrorFailsAfterBoundedRetryAndManualRetryRecoversFromZeroCount() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 2)
        let attempts = InitialLoadAttemptCounter()
        let stack = self.stack!

        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            let attempt = await attempts.next()
            if attempt <= 2 {
                return VirtualScrollMessagePage(
                    messageIDs: [],
                    totalCount: 0,
                    fetchErrorDescription: "Injected fetch failure"
                )
            }

            return await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
        }

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        await waitUntil {
            state.initialLoadPhase == .failed
        }

        var attemptCount = await attempts.snapshot()
        XCTAssertEqual(attemptCount, 2)
        XCTAssertEqual(state.totalMessageCount, 0)
        XCTAssertFalse(state.isInitialLoadComplete)
        XCTAssertNotNil(state.initialLoadFailureReason)

        state.retryInitialLoad()
        await waitUntil {
            state.initialLoadPhase == .loaded &&
                state.visibleMessages.map(\.objectID) == messages.map(\.objectID)
        }

        attemptCount = await attempts.snapshot()
        XCTAssertEqual(attemptCount, 3)
        XCTAssertEqual(state.totalMessageCount, 2)
        XCTAssertNil(state.initialLoadFailureReason)
    }

    func testLatestWindowFetchFailuresPreserveLoadedRows() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 5)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let attempts = InitialLoadAttemptCounter()
        let stack = self.stack!

        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            let attempt = await attempts.next()
            if attempt == 3 || attempt == 5 {
                return VirtualScrollMessagePage(
                    messageIDs: [],
                    totalCount: 0,
                    fetchErrorDescription: "Injected later fetch failure"
                )
            }

            return await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
        }

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        let expectedIDs = Array(messages.suffix(3)).map(\.objectID)
        await waitUntil {
            state.initialLoadPhase == .loaded &&
                state.visibleMessages.map(\.objectID) == expectedIDs
        }

        await state.loadLatestWindow()
        XCTAssertEqual(state.visibleMessages.map(\.objectID), expectedIDs)
        XCTAssertEqual(state.totalMessageCount, 5)
        XCTAssertEqual(state.initialLoadPhase, .loaded)
        XCTAssertFalse(state.isLoadingMore)

        await state.loadLatestWindow()
        XCTAssertEqual(state.visibleMessages.map(\.objectID), expectedIDs)
        XCTAssertEqual(state.totalMessageCount, 5)
        XCTAssertEqual(state.initialLoadPhase, .loaded)
        XCTAssertFalse(state.isLoadingMore)
    }

    func testWindowLoadFailure_doesNotWedgeAutomaticReconciliation() async throws {
        // Revert-check: finishWindowLoadFailure's lifecycle terminal
        // (windowLoadLifecycle = .idle). Both automatic
        // reconciliation gates (canRestoreCapturedWindow /
        // canStartAutomaticReconciliation) require an .idle lifecycle, so a
        // failed load whose lifecycle survives it (the pre-enum stale-intent
        // wedge) silently blocks every later dataset reconciliation — a
        // message deleted by sync keeps rendering from its stale row until
        // the chat is reopened.
        let (conversation, messages) = try makeConversationWithMessages(count: 5)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let attempts = InitialLoadAttemptCounter()
        let stack = self.stack!

        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            let attempt = await attempts.next()
            if attempt == 3 {
                return VirtualScrollMessagePage(
                    messageIDs: [],
                    totalCount: 0,
                    fetchErrorDescription: "Injected transient fetch failure"
                )
            }

            return await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
        }

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        let expectedIDs = Array(messages.suffix(3)).map(\.objectID)
        await waitUntil {
            state.initialLoadPhase == .loaded &&
                state.visibleMessages.map(\.objectID) == expectedIDs
        }

        // A transient fetch failure ends the load with rows preserved; the
        // failed load's intent must die with it.
        await state.loadLatestWindow()
        XCTAssertEqual(state.visibleMessages.map(\.objectID), expectedIDs)
        XCTAssertFalse(state.isLoadingMore)

        // Sync now deletes a message inside the window. The dataset
        // reconciliation this schedules must still run and republish the
        // window without the deleted row.
        let deletedObjectID = messages[3].objectID
        viewContext.delete(messages[3])
        try viewContext.save()

        await waitUntil {
            !state.visibleMessages.map(\.objectID).contains(deletedObjectID) &&
                state.totalMessageCount == 4 &&
                !state.isLoadingMore
        }
        XCTAssertEqual(state.visibleMessages.last?.objectID, messages[4].objectID)
    }

    func testInitialPublish_concurrentLatestWindowLoad_keepsLifecycleOwnedByThatLoad() async throws {
        // Revert-check: the superseded-publish drop guard
        // (`windowLoadLifecycle == .loadingInitialWindow`) at the top of
        // publishInitialWindow (VirtualScrollState+InitialLoad). Without it
        // the stale initial publish overwrites the concurrent load's
        // transcript, forces .idle while that load is in flight (isLoadingMore
        // flips false mid-load, opening the competing-reconciliation hazard),
        // and arms an initial-anchor hold no view seam ever releases.
        let (conversation, messages) = try makeConversationWithMessages(count: 8)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 4,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!
        let gates = PageLoadGates()

        // Metadata fetches (empty ranges) pass through; each non-empty page
        // fetch parks until its call number is opened.
        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            if !range.isEmpty {
                let call = await gates.arrive()
                while await !gates.isOpen(call), !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
            }
            return await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
        }

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        // The initial load's page fetch (call 1) is parked.
        await waitUntilArrivedPageLoads(1, in: gates)
        XCTAssertEqual(state.initialLoadPhase, .loading)

        // A latest-window load begins while the initial load is in flight —
        // a reply sent under the loading overlay does this via
        // ensureVisibleMessage. Its page fetch (call 2) parks too.
        let latestLoad = Task { await state.loadLatestWindow() }
        await waitUntilArrivedPageLoads(2, in: gates)

        // Release only the initial load: its publish arrives while the latest
        // load is still in flight and must be dropped wholesale — lifecycle,
        // phase, rows, and hold all belong to the owning load now.
        await gates.open(1)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(
            state.isLoadingMore,
            "The in-flight latest-window load owns the lifecycle across the initial publish"
        )
        XCTAssertEqual(
            state.initialLoadPhase, .loading,
            "A superseded initial publish must not drive the phase"
        )

        await gates.open(2)
        _ = await latestLoad.value
        await waitUntil {
            !state.isLoadingMore && state.isShowingLatestWindow
        }
        XCTAssertEqual(
            state.visibleMessages.map(\.objectID),
            Array(messages.suffix(4)).map(\.objectID)
        )
    }

    func testInitialLoadFailure_concurrentLatestWindowLoad_leavesLifecycleAndPhaseToThatLoad() async throws {
        // Revert-check: the superseded-failure drop guard
        // (`windowLoadLifecycle == .loadingInitialWindow`) at the top of
        // publishInitialLoadFailure (VirtualScrollState+InitialLoad). Without
        // it, an initial load exhausting its retries while a window load is
        // in flight forces .idle mid-load and stamps .failed over the phase
        // that load owns — hiding a live transcript behind the failure
        // overlay.
        let (conversation, messages) = try makeConversationWithMessages(count: 8)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 4,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!
        let gates = PageLoadGates()

        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            if !range.isEmpty {
                let call = await gates.arrive()
                while await !gates.isOpen(call), !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
                if await gates.shouldFail(call) {
                    return VirtualScrollMessagePage(
                        messageIDs: [],
                        totalCount: 0,
                        fetchErrorDescription: "Injected initial fetch failure"
                    )
                }
            }
            return await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
        }

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        await waitUntilArrivedPageLoads(1, in: gates)
        let latestLoad = Task { await state.loadLatestWindow() }
        await waitUntilArrivedPageLoads(2, in: gates)

        // Fail the initial load's attempt and its single automatic retry
        // (call 3) while the latest-window load (call 2) stays in flight.
        await gates.openFailing(1)
        await waitUntilArrivedPageLoads(3, in: gates)
        await gates.openFailing(3)

        // The dropped failure publish must leave lifecycle, phase, and
        // failure reason to the owning load.
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(
            state.isLoadingMore,
            "The in-flight latest-window load owns the lifecycle across the initial failure"
        )
        XCTAssertEqual(state.initialLoadPhase, .loading)
        XCTAssertNil(state.initialLoadFailureReason)

        await gates.open(2)
        _ = await latestLoad.value
        await waitUntil {
            state.initialLoadPhase == .loaded && !state.isLoadingMore
        }
        XCTAssertNil(state.initialLoadFailureReason)
        XCTAssertEqual(
            state.visibleMessages.map(\.objectID),
            Array(messages.suffix(4)).map(\.objectID)
        )
    }

    func testWindowLoadFirstPublish_armsInitialAnchorHold() async throws {
        // Revert-check: the initial-anchor hold arm in
        // VirtualScrollState.updateAvailabilityPhaseAfterWindowLoad. When a
        // concurrent window load publishes the conversation's FIRST
        // transcript (the superseded initial publish that would have armed
        // the hold is dropped, and the view's true-to-false isReadyToShow
        // seam cannot fire on a first open), the resolving publication must
        // arm the hold itself or the hidden anchor pass runs over unheld
        // rows and the pre-reveal prepend cascade returns.
        let (conversation, messages) = try makeConversationWithMessages(count: 25)
        let stack = self.stack!
        let gates = PageLoadGates()

        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            if !range.isEmpty {
                let call = await gates.arrive()
                while await !gates.isOpen(call), !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
            }
            return await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
        }

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: .default,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        await waitUntilArrivedPageLoads(1, in: gates)
        let latestLoad = Task { await state.loadLatestWindow() }
        await waitUntilArrivedPageLoads(2, in: gates)

        // The latest-window load publishes the first transcript while the
        // initial load stays parked.
        await gates.open(2)
        _ = await latestLoad.value
        await waitUntil {
            state.initialLoadPhase == .loaded
        }
        XCTAssertEqual(
            state.visibleMessages.map(\.objectID),
            Array(messages.suffix(20)).map(\.objectID)
        )

        // Window head is 5; head + 3 escapes the ±2 dead zone. The armed
        // hold must keep the hidden anchor pass's onAppear events from
        // requesting older ranges or preloads.
        state.markIndexVisible(8)
        try? await Task.sleep(nanoseconds: 100_000_000)
        let arrivedDuringHold = await gates.arrivedCount()
        XCTAssertEqual(arrivedDuringHold, 2)

        // The parked initial publish is superseded (phase already resolved)
        // and must not disturb any of it.
        await gates.open(1)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(state.initialLoadPhase, .loaded)

        // Ending the hold restores onAppear-driven loading, proving the hold
        // (not something else) was the suppressor.
        state.endInitialAnchorHold()
        state.markIndexVisible(8)
        await waitUntilArrivedPageLoads(arrivedDuringHold + 1, in: gates)
    }

    func testMarkRowRealized_newestVisibleRowRealizedFollowsPublishedRows() throws {
        // Revert-check: VirtualScrollState.realizedRowIdentities, its
        // `markRowRealized` writer, and the prune in `visibleMessages`'s
        // `didSet`. The hidden anchor pass confirms a reveal only with the
        // newest row's view in the hierarchy
        // (`ChatTranscriptRealizationPolicy`); a record that reads realized
        // for a row the lazy stack never placed, or that keeps a row a
        // publish dropped, lets it confirm a blank transcript.
        let (conversation, messages) = try makeConversationWithMessages(count: 6)
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            autoLoad: false
        )
        defer { state.cleanup() }
        let rows = messages[3...5].map { ChatMessageRowModelMapper.map($0) }
        let newestRow = try XCTUnwrap(rows.last)

        XCTAssertFalse(state.isNewestVisibleRowRealized, "No rows, nothing realized")
        state.visibleMessages = rows
        XCTAssertFalse(
            state.isNewestVisibleRowRealized,
            "A published row is not realized until its view appears"
        )

        // An older row's view appearing says nothing about the newest.
        state.markRowRealized(rows[0].displayIdentity)
        XCTAssertFalse(state.isNewestVisibleRowRealized)

        state.markRowRealized(newestRow.displayIdentity)
        XCTAssertTrue(state.isNewestVisibleRowRealized)

        // A publish that keeps the row keeps its realization: its view
        // persists across the publish.
        state.visibleMessages = rows
        XCTAssertTrue(state.isNewestVisibleRowRealized)

        // One that drops it forgets it, so the row counts as realized again
        // only when its new view appears.
        state.visibleMessages = Array(rows.dropLast())
        XCTAssertFalse(state.realizedRowIdentities.contains(newestRow.displayIdentity))
        XCTAssertTrue(state.realizedRowIdentities.contains(rows[0].displayIdentity))
        state.visibleMessages = rows
        XCTAssertFalse(state.isNewestVisibleRowRealized)

        // Disappearing tears the views down; the record goes with them.
        state.markRowRealized(newestRow.displayIdentity)
        state.cleanup()
        XCTAssertTrue(state.realizedRowIdentities.isEmpty)
    }

    /// Sync replacing the user's optimistic reply with Gmail's echo swaps the
    /// row's object ID under one persisting transcript view
    /// (`ChatMessageDisplayIdentity`), so no `onAppear` fires for the echo.
    /// Realization recorded for the optimistic row must survive the swap, or
    /// a hidden pass pending at that moment nudges a transcript that is
    /// realized and drawn, and falls back with a false warning.
    ///
    /// Revert-check: keying `VirtualScrollState.realizedRowIdentities` (and
    /// `markRowRealized`) by `NSManagedObjectID` instead of the row's
    /// `displayIdentity` reads the echo as unrealized here.
    func testMarkRowRealized_survivesEchoReplacingOptimisticRowInPlace() throws {
        let conversation = ConversationBuilder()
            .visible()
            .recentlyActive()
            .build(in: viewContext)
        let optimisticID = UUID().uuidString
        let rfcMessageID = MimeBuilder.messageId(forOptimisticMessageID: optimisticID)
        let optimistic = MessageBuilder()
            .withId(optimisticID)
            .withDate(Date(timeIntervalSince1970: 10))
            .fromMe()
            .inConversation(conversation)
            .build(in: viewContext)
        optimistic.messageId = rfcMessageID
        let echo = MessageBuilder()
            .withId("gmail-echo-id")
            .withDate(Date(timeIntervalSince1970: 10))
            .fromMe()
            .inConversation(conversation)
            .build(in: viewContext)
        echo.messageId = rfcMessageID
        try viewContext.save()
        let optimisticRow = ChatMessageRowModelMapper.map(optimistic)
        let echoRow = ChatMessageRowModelMapper.map(echo)
        XCTAssertEqual(optimisticRow.displayIdentity, echoRow.displayIdentity)
        XCTAssertNotEqual(optimisticRow.objectID, echoRow.objectID)

        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            autoLoad: false
        )
        defer { state.cleanup() }

        state.visibleMessages = [optimisticRow]
        state.markRowRealized(optimisticRow.displayIdentity)
        XCTAssertTrue(state.isNewestVisibleRowRealized)

        // The swap: same `ForEach` identity, new object ID, no `onAppear`.
        state.visibleMessages = [echoRow]
        XCTAssertTrue(state.isNewestVisibleRowRealized)
    }

    /// The newest row's view left the hierarchy after it had appeared: the
    /// lazy stack moved it out of the viewport (below iOS 18 the hidden pass
    /// anchors size changes at the top, so a bubble growing above it pushes
    /// it off; the nudge itself moves it out and back). The record must
    /// follow the view out, or a jump back that leaves the row unrealized
    /// reads as realized and the pass confirms a blank transcript, the open
    /// the record exists to prevent.
    ///
    /// Revert-check: `VirtualScrollState.markRowUnrealized`, called from each
    /// row's `onDisappear` in `ChatMessagesView`; without it the row stays
    /// realized here after it disappeared. HONEST SCOPE: the `onDisappear`
    /// wiring itself has no unit-test seam; the coordinator tests model the
    /// flag the view derives from this record.
    func testMarkRowUnrealized_newestRowDisappearing_clearsRealizationUntilItReappears() throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 3)
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            autoLoad: false
        )
        defer { state.cleanup() }
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let newestRow = try XCTUnwrap(rows.last)

        state.visibleMessages = rows
        state.markRowRealized(newestRow.displayIdentity)
        XCTAssertTrue(state.isNewestVisibleRowRealized)

        state.markRowUnrealized(newestRow.displayIdentity)
        XCTAssertFalse(
            state.isNewestVisibleRowRealized,
            "A row whose view left the hierarchy is no longer realized"
        )

        // An older row leaving, or one that never appeared, says nothing
        // about the newest.
        state.markRowRealized(newestRow.displayIdentity)
        state.markRowRealized(rows[0].displayIdentity)
        state.markRowUnrealized(rows[0].displayIdentity)
        state.markRowUnrealized(rows[1].displayIdentity)
        XCTAssertTrue(state.isNewestVisibleRowRealized)
        XCTAssertFalse(state.realizedRowIdentities.contains(rows[0].displayIdentity))

        // The nudge's return re-places the row: its `onAppear` re-records it.
        state.markRowUnrealized(newestRow.displayIdentity)
        XCTAssertFalse(state.isNewestVisibleRowRealized)
        state.markRowRealized(newestRow.displayIdentity)
        XCTAssertTrue(state.isNewestVisibleRowRealized)
    }

    func testInitialPublish_afterOwnerCancelledUnresolved_rescuesThePhase() async throws {
        // Revert-check: the `windowLoadLifecycle == .idle && !isInitialLoadComplete`
        // rescue arm of publishInitialWindow's ownsInitialPublish predicate
        // (VirtualScrollState+InitialLoad). An owner that terminated
        // cancelled without publishing leaves the phase unresolved; without
        // the rescue, the dropped initial publish strands the spinner.
        let (conversation, messages) = try makeConversationWithMessages(count: 8)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 4,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!
        let gates = PageLoadGates()

        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            if !range.isEmpty {
                let call = await gates.arrive()
                while await !gates.isOpen(call), !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
            }
            return await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
        }

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        await waitUntilArrivedPageLoads(1, in: gates)
        let latestLoad = Task { await state.loadLatestWindow() }
        await waitUntilArrivedPageLoads(2, in: gates)

        // The owner dies cancelled before publishing anything.
        latestLoad.cancel()
        _ = await latestLoad.value
        XCTAssertEqual(state.initialLoadPhase, .loading)

        // The initial publish is the only rescue left; it must not be
        // dropped as superseded.
        await gates.open(1)
        await waitUntil {
            state.initialLoadPhase == .loaded && !state.isLoadingMore
        }
        XCTAssertEqual(
            state.visibleMessages.map(\.objectID),
            Array(messages.suffix(4)).map(\.objectID)
        )
    }

    func testInitialLoadFailure_afterOwnerCancelledUnresolved_reportsFailure() async throws {
        // Revert-check: the `windowLoadLifecycle == .idle && !isInitialLoadComplete`
        // rescue arm of publishInitialLoadFailure's ownsFailurePublish
        // predicate (VirtualScrollState+InitialLoad). With the owner dead
        // and the phase unresolved, dropping the failure would strand the
        // spinner with no Try Again.
        let (conversation, _) = try makeConversationWithMessages(count: 8)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 4,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!
        let gates = PageLoadGates()

        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            if !range.isEmpty {
                let call = await gates.arrive()
                while await !gates.isOpen(call), !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
                if await gates.shouldFail(call) {
                    return VirtualScrollMessagePage(
                        messageIDs: [],
                        totalCount: 0,
                        fetchErrorDescription: "Injected initial fetch failure"
                    )
                }
            }
            return await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
        }

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        await waitUntilArrivedPageLoads(1, in: gates)
        let latestLoad = Task { await state.loadLatestWindow() }
        await waitUntilArrivedPageLoads(2, in: gates)

        latestLoad.cancel()
        _ = await latestLoad.value

        // Both initial attempts fail; the failure report is the only path
        // to the Try Again overlay.
        await gates.openFailing(1)
        await waitUntilArrivedPageLoads(3, in: gates)
        await gates.openFailing(3)

        await waitUntil {
            state.initialLoadPhase == .failed && !state.isLoadingMore
        }
        XCTAssertNotNil(state.initialLoadFailureReason)
    }

    func testRetryInitialLoad_retiresInFlightWindowLoadQuietly() async throws {
        // Revert-check: the windowLoadGeneration bump in
        // VirtualScrollState.loadInitialMessages. Claiming the lifecycle
        // without a generation claim let an in-flight window load's terminal
        // force .idle over the retried initial load, reopening the mid-load
        // competing-reconciliation hazard.
        let (conversation, messages) = try makeConversationWithMessages(count: 8)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 4,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!
        let gates = PageLoadGates()

        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            if !range.isEmpty {
                let call = await gates.arrive()
                while await !gates.isOpen(call), !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
            }
            return await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
        }

        await gates.open(1)
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        await waitUntil {
            state.initialLoadPhase == .loaded && !state.isLoadingMore
        }

        // Park a window load, then retry the initial load over it: the
        // retry's generation claim must retire the parked load quietly.
        let latestLoad = Task { await state.loadLatestWindow() }
        await waitUntilArrivedPageLoads(2, in: gates)
        state.retryInitialLoad()
        await waitUntilArrivedPageLoads(3, in: gates)

        await gates.open(2)
        _ = await latestLoad.value
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(
            state.isLoadingMore,
            "A retired window load's terminal must not end the retried initial load's lifecycle"
        )
        XCTAssertEqual(state.initialLoadPhase, .loading)

        await gates.open(3)
        await waitUntil {
            state.initialLoadPhase == .loaded && !state.isLoadingMore
        }
        XCTAssertEqual(
            state.visibleMessages.map(\.objectID),
            Array(messages.suffix(4)).map(\.objectID)
        )
    }

    func testLatestWindowCountDriftRebasesBeforePublishing() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 5)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let attempts = InitialLoadAttemptCounter()
        let ranges = RangeRecorder()
        let stack = self.stack!

        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            await ranges.record(range)
            let attempt = await attempts.next()
            if attempt == 3 {
                return VirtualScrollMessagePage(messageIDs: [], totalCount: 100)
            }

            return await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
        }

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        let expectedIDs = Array(messages.suffix(3)).map(\.objectID)
        await waitUntil {
            state.initialLoadPhase == .loaded &&
                state.visibleMessages.map(\.objectID) == expectedIDs
        }

        await state.loadLatestWindow()

        // The drifted metadata count (100) made the requested window 98 rows
        // wide, and the rebase preserves that width against the real total —
        // clamped by the dataset, so the whole five-message conversation
        // publishes. Width preservation is what keeps an accumulated
        // tail-abutting window intact across a mid-load count change; see
        // testLatestWindowCountDriftPreservesAccumulatedWindowWidth.
        XCTAssertEqual(state.visibleMessages.map(\.objectID), messages.map(\.objectID))
        XCTAssertEqual(state.totalMessageCount, 5)
        // Latest publishes mirror the initial-load convention: the tracked
        // position anchors at the window head so a head-row onAppear cannot
        // trigger an older-range reload.
        XCTAssertEqual(state.scrollPosition, 0)
        let recordedRanges = await ranges.snapshot()
        // The tail-abutting window start (2) is preserved through the drifted
        // metadata count, so the drifted request spans 2..<100 before the
        // rebase lands back on the real dataset.
        XCTAssertEqual(
            recordedRanges,
            [0..<0, 2..<5, 0..<0, 2..<100, 0..<5]
        )
    }

    func testLatestWindowCountDriftPreservesAccumulatedWindowWidth() async throws {
        // Revert-check: the `desiredWindowCount` / `rebasedStartIndex` pair in
        // the latest-window count-drift rebase branch of
        // VirtualScrollState+WindowLoading.loadWindow. Restoring
        // `max(0, page.totalCount - configuration.visibleItemCount)` there
        // throws away the accumulated start index loadLatestWindow threaded in
        // as `startIndex`, collapsing this six-row tail-abutting window to the
        // last three rows when the count drifts between the metadata and page
        // loads. The dataset-generation retry cannot cover this: it re-runs
        // with the same stale `endIndex` and lands back on the same rebase.
        let (conversation, messages) = try makeConversationWithMessages(count: 15)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 0,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!
        let ranges = RangeRecorder()
        let drift = LatestWindowTailDriftGate(hiddenTailRowCount: 2)

        // Serves a 13-message view of the 15-message store until the armed
        // metadata probe lands; the page load that follows it sees the full
        // store, the way a sync save committing between
        // loadTotalMessageCount and loadPage does.
        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            await ranges.record(range)
            let hiddenTailRowCount = await drift.hiddenTailRowCount(for: range)
            let page = await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
            guard hiddenTailRowCount > 0 else { return page }

            let visibleTotalCount = max(0, page.totalCount - hiddenTailRowCount)
            let keptIDCount = max(
                0,
                min(page.messageIDs.count, visibleTotalCount - range.lowerBound)
            )
            return VirtualScrollMessagePage(
                messageIDs: Array(page.messageIDs.prefix(keptIDCount)),
                totalCount: visibleTotalCount
            )
        }

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        let initialIDs = Array(messages[10..<13]).map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == initialIDs &&
                state.totalMessageCount == 13 &&
                !state.isLoadingMore
        }

        // Post-reveal scrolling: the view ends the initial-anchor hold once
        // the coordinator reveals the transcript. Growing the window upward
        // the way a short scroll toward history does gives the latest reload
        // an accumulated tail-abutting window to preserve.
        state.endInitialAnchorHold()
        state.scrollPosition = 13
        state.markIndexVisible(10)
        let accumulatedIDs = Array(messages[7..<13]).map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == accumulatedIDs && !state.isLoadingMore
        }
        XCTAssertEqual(state.visibleRangeStartIndex, 7)

        await drift.arm()
        await state.loadLatestWindow()

        // Six accumulated rows in, six rows out: the rebase re-anchors the
        // window on the drifted tail without collapsing it to the last
        // visibleItemCount rows and dropping everything above the viewport.
        XCTAssertEqual(
            state.visibleMessages.map(\.objectID),
            Array(messages[9..<15]).map(\.objectID)
        )
        XCTAssertEqual(state.totalMessageCount, 15)
        XCTAssertEqual(state.visibleRangeStartIndex, 9)
        XCTAssertEqual(state.scrollPosition, 9)

        let recordedRanges = await ranges.snapshot()
        // The metadata probe still reports 13, so the load requests the
        // accumulated 7..<13; the page then observes 15 and the rebase
        // re-issues at the same width against the drifted tail.
        XCTAssertEqual(
            Array(recordedRanges.suffix(3)),
            [0..<0, 7..<13, 9..<15]
        )
    }

    func testOlderLatestRequestCannotOverwriteNewerPendingWindow() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 4)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 4,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let pause = RequestNumberPause(targetRequest: 3)
        let stack = self.stack!

        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            await pause.waitIfNeeded()
            return await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
        }

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        await waitUntil {
            state.initialLoadPhase == .loaded &&
                state.visibleMessages.map(\.objectID) == messages.map(\.objectID)
        }

        let olderRequest = Task {
            _ = await state.loadLatestWindow()
        }
        await pause.waitUntilPaused()

        let pendingMessage = try makePendingMessage(
            id: "virtual-scroll-newer-pending-window",
            date: Date(timeIntervalSince1970: 10),
            conversation: conversation
        )
        await state.loadLatestWindow()
        await waitUntil {
            state.visibleMessages.last?.objectID == pendingMessage.objectID &&
                state.totalMessageCount == 5
        }

        await pause.release()
        await olderRequest.value

        XCTAssertEqual(state.visibleMessages.last?.objectID, pendingMessage.objectID)
        XCTAssertEqual(state.totalMessageCount, 5)
        XCTAssertEqual(state.initialLoadPhase, .loaded)
    }

    func testWindowLoadedBeforeMutationCannotOverwriteNewerDatasetState() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 10)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let pause = RequestNumberPause(targetRequest: 3)
        let stack = self.stack!

        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            let page = await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
            await pause.waitIfNeeded()
            return page
        }

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .beginning,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        let initialIDs = Array(messages.prefix(3)).map(\.objectID)
        await waitUntil {
            state.initialLoadPhase == .loaded &&
                state.visibleMessages.map(\.objectID) == initialIDs
        }

        let staleLatestLoad = Task {
            _ = await state.loadLatestWindow()
        }
        await pause.waitUntilPaused()

        let pendingMessage = try makePendingMessage(
            id: "virtual-scroll-mutation-during-window-load",
            date: Date(timeIntervalSince1970: 10),
            conversation: conversation
        )
        await waitUntil {
            state.totalMessageCount == 11
        }

        await pause.release()
        await staleLatestLoad.value

        let expectedLatestIDs =
            Array(messages.suffix(2)).map(\.objectID) + [pendingMessage.objectID]
        XCTAssertEqual(state.visibleMessages.map(\.objectID), expectedLatestIDs)
        XCTAssertEqual(state.totalMessageCount, 11)
        XCTAssertEqual(state.initialLoadPhase, .loaded)
        XCTAssertTrue(state.isShowingLatestWindow)
        XCTAssertFalse(state.isLoadingMore)
    }

    func testBackgroundInsertionDuringLatestLoadCannotPublishStaleWindow() async throws {
        viewContext.automaticallyMergesChangesFromParent = true
        let (conversation, messages) = try makeConversationWithMessages(count: 10)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let pause = RequestNumberPause(targetRequest: 3)
        let stack = self.stack!

        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            let page = await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
            await pause.waitIfNeeded()
            return page
        }

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .beginning,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        let initialIDs = Array(messages.prefix(3)).map(\.objectID)
        await waitUntil {
            state.initialLoadPhase == .loaded &&
                state.visibleMessages.map(\.objectID) == initialIDs
        }

        var publishedWindows: [[NSManagedObjectID]] = []
        let publishedWindowsCancellable = state.$visibleMessages
            .dropFirst()
            .sink { publishedWindows.append($0.map(\.objectID)) }
        defer { publishedWindowsCancellable.cancel() }

        let staleLatestLoad = Task {
            _ = await state.loadLatestWindow()
        }
        await pause.waitUntilPaused()

        let conversationID = conversation.objectID
        let backgroundContext = stack.newBackgroundContext()
        let insertedMessageID = try await backgroundContext.perform {
            let backgroundConversation = try XCTUnwrap(
                backgroundContext.existingObject(with: conversationID) as? Conversation
            )
            let message = MessageBuilder()
                .withId("virtual-scroll-background-insertion")
                .withSubject("virtual-scroll-background-insertion")
                .withDate(Date(timeIntervalSince1970: 10))
                .inConversation(backgroundConversation)
                .build(in: backgroundContext)
            try backgroundContext.save()
            return message.objectID
        }

        await waitUntil {
            state.totalMessageCount == 11
        }

        await pause.release()
        await staleLatestLoad.value

        let expectedLatestIDs =
            Array(messages.suffix(2)).map(\.objectID) + [insertedMessageID]
        let staleLatestIDs = Array(messages.suffix(3)).map(\.objectID)
        XCTAssertEqual(state.visibleMessages.map(\.objectID), expectedLatestIDs)
        XCTAssertFalse(publishedWindows.contains(staleLatestIDs))
        XCTAssertEqual(state.totalMessageCount, 11)
        XCTAssertTrue(state.isShowingLatestWindow)
        XCTAssertFalse(state.isLoadingMore)
    }

    func testLatestMetadataLoadedBeforeMutationCannotStartAStaleWindowLoad() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 10)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let pause = RequestNumberPause(targetRequest: 2)
        let stack = self.stack!

        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            let page = await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
            await pause.waitIfNeeded()
            return page
        }

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .beginning,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        let initialIDs = Array(messages.prefix(3)).map(\.objectID)
        await waitUntil {
            state.initialLoadPhase == .loaded &&
                state.visibleMessages.map(\.objectID) == initialIDs
        }

        let staleLatestLoad = Task {
            _ = await state.loadLatestWindow()
        }
        await pause.waitUntilPaused()

        let pendingMessage = try makePendingMessage(
            id: "virtual-scroll-mutation-during-latest-metadata",
            date: Date(timeIntervalSince1970: 10),
            conversation: conversation
        )
        await waitUntil {
            state.totalMessageCount == 11
        }

        await pause.release()
        await staleLatestLoad.value

        let expectedLatestIDs =
            Array(messages.suffix(2)).map(\.objectID) + [pendingMessage.objectID]
        XCTAssertEqual(state.visibleMessages.map(\.objectID), expectedLatestIDs)
        XCTAssertEqual(state.totalMessageCount, 11)
        XCTAssertEqual(state.initialLoadPhase, .loaded)
        XCTAssertTrue(state.isShowingLatestWindow)
        XCTAssertFalse(state.isLoadingMore)
    }

    func testRepeatedDatasetChangesDuringLatestLoadEventuallyReconcile() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 10)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let pause = RequestSequencePause(targetRequests: [3, 4])
        let stack = self.stack!
        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            let page = await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
            await pause.waitIfNeeded()
            return page
        }
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .beginning,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        await waitUntil {
            state.visibleMessages.map(\.objectID) ==
                Array(messages.prefix(3)).map(\.objectID)
        }

        let latestLoad = Task {
            _ = await state.loadLatestWindow()
        }
        await pause.waitUntilPaused(stage: 0)

        messages[0].internalDate = Date(timeIntervalSince1970: 20)
        try viewContext.save()
        await pause.release(stage: 0)
        await pause.waitUntilPaused(stage: 1)

        messages[1].internalDate = Date(timeIntervalSince1970: 21)
        try viewContext.save()
        await pause.release(stage: 1)
        await latestLoad.value

        let expectedIDs = [messages[9], messages[0], messages[1]].map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == expectedIDs &&
                state.totalMessageCount == 10 &&
                state.isShowingLatestWindow &&
                !state.isLoadingMore
        }
    }

    func testCancellingCurrentLatestWindowLoadClearsLoadingState() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 4)
        let pause = RequestNumberPause(targetRequest: 4)
        let stack = self.stack!

        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            await pause.waitIfNeeded()
            return await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
        }

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        await waitUntil {
            state.initialLoadPhase == .loaded &&
                state.visibleMessages.map(\.objectID) == messages.map(\.objectID)
        }

        let loadTask = Task {
            _ = await state.loadLatestWindow()
        }
        await pause.waitUntilPaused()
        XCTAssertTrue(state.isLoadingMore)

        loadTask.cancel()
        await pause.release()
        await loadTask.value

        XCTAssertFalse(state.isLoadingMore)
        XCTAssertEqual(state.visibleMessages.map(\.objectID), messages.map(\.objectID))
    }

    func testLoadMessagePage_omitsExcludedLabelMessagesFromPageIDs() async throws {
        let conversation = ConversationBuilder()
            .visible()
            .recentlyActive()
            .build(in: viewContext)
        let excludedLabels = makeExcludedLabels()
        let visible0 = makeMessage(id: "virtual-scroll-visible-0", date: 0, conversation: conversation)
        let spam = makeMessage(id: "virtual-scroll-spam", date: 1, conversation: conversation)
        spam.addToLabels(excludedLabels.spam)
        let visible1 = makeMessage(id: "virtual-scroll-visible-1", date: 2, conversation: conversation)
        let draft = makeMessage(id: "virtual-scroll-draft", date: 3, conversation: conversation)
        draft.addToLabels(excludedLabels.draft)
        let trash = makeMessage(id: "virtual-scroll-trash", date: 4, conversation: conversation)
        trash.addToLabels(excludedLabels.trash)
        let visible2 = makeMessage(id: "virtual-scroll-visible-2", date: 5, conversation: conversation)

        try viewContext.save()

        let page = await VirtualScrollState.loadMessagePage(
            conversationId: conversation.id.uuidString,
            range: 0..<10,
            in: stack.newBackgroundContext()
        )

        XCTAssertEqual(page.totalCount, 3)
        XCTAssertEqual(page.messageIDs, [visible0, visible1, visible2].map(\.objectID))
    }

    func testLoadMessagePage_omitsExcludedLabelMessagesFromTotalCount() async throws {
        let conversation = ConversationBuilder()
            .visible()
            .recentlyActive()
            .build(in: viewContext)
        let excludedLabels = makeExcludedLabels()
        _ = makeMessage(id: "virtual-scroll-count-visible-0", date: 0, conversation: conversation)
        let draft = makeMessage(id: "virtual-scroll-count-draft", date: 1, conversation: conversation)
        draft.addToLabels(excludedLabels.draft)
        _ = makeMessage(id: "virtual-scroll-count-visible-1", date: 2, conversation: conversation)
        let trash = makeMessage(id: "virtual-scroll-count-trash", date: 3, conversation: conversation)
        trash.addToLabels(excludedLabels.trash)

        try viewContext.save()

        let page = await VirtualScrollState.loadMessagePage(
            conversationId: conversation.id.uuidString,
            range: 0..<0,
            in: stack.newBackgroundContext()
        )

        XCTAssertEqual(page.totalCount, 2)
        XCTAssertTrue(page.messageIDs.isEmpty)
    }

    func testInitialLoad_publishesOnlyViewContextMessages() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 8)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 4,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        let expectedIDs = Array(messages.prefix(4)).map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == expectedIDs &&
                state.isInitialLoadComplete &&
                !state.isLoadingMore
        }

        XCTAssertEqual(state.totalMessageCount, 8)
        XCTAssertEqual(state.visibleMessages.map(\.id), Array(messages.prefix(4)).map(\.id))
    }

    func testInitialLoadFromEnd_publishesNewestMessagesOnViewContext() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 8)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 4,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        let expectedIDs = Array(messages.suffix(4)).map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == expectedIDs &&
                state.isInitialLoadComplete &&
                !state.isLoadingMore
        }

        XCTAssertEqual(state.visibleRangeStartIndex, 4)
        XCTAssertEqual(state.absoluteIndex(forVisibleIndex: 0), 4)
        XCTAssertEqual(state.absoluteIndex(forVisibleIndex: 3), 7)
        XCTAssertEqual(state.scrollPosition, 4)
        XCTAssertEqual(state.visibleMessages.map(\.id), Array(messages.suffix(4)).map(\.id))
    }

    func testInitialLoadFromEndRebasesWhenCountIncreasesBetweenMetadataAndPage() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 6)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let requestedRanges = RangeRecorder()
        let stack = self.stack!

        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            await requestedRanges.record(range)
            if range.isEmpty {
                return VirtualScrollMessagePage(messageIDs: [], totalCount: 5)
            }
            if range == 2..<5 {
                return VirtualScrollMessagePage(
                    messageIDs: Array(messages[2..<5]).map(\.objectID),
                    totalCount: 6
                )
            }
            return await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
        }

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        let expectedIDs = Array(messages.suffix(3)).map(\.objectID)
        await waitUntil {
            state.initialLoadPhase == .loaded &&
                state.visibleMessages.map(\.objectID) == expectedIDs &&
                state.isShowingLatestWindow
        }

        let ranges = await requestedRanges.snapshot()
        XCTAssertEqual(ranges, [0..<0, 2..<5, 3..<6])
        XCTAssertEqual(state.totalMessageCount, 6)
        XCTAssertEqual(state.visibleRangeStartIndex, 3)
    }

    func testInitialLoadFromEndRetriesAnEqualCountDatasetReplacement() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 6)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let pause = RequestNumberPause(targetRequest: 2)
        let stack = self.stack!
        var publishedWindows: [[NSManagedObjectID]] = []
        var cancellable: AnyCancellable?

        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            let page = await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
            await pause.waitIfNeeded()
            return page
        }

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer {
            cancellable?.cancel()
            state.cleanup()
        }
        cancellable = state.$visibleMessages
            .dropFirst()
            .sink { publishedWindows.append($0.map(\.objectID)) }

        await pause.waitUntilPaused()
        let replacement = try makePendingMessage(
            id: "virtual-scroll-equal-count-replacement",
            date: Date(timeIntervalSince1970: 6),
            conversation: conversation
        )
        viewContext.delete(messages[0])
        viewContext.processPendingChanges()
        try viewContext.save()
        XCTAssertEqual(replacement.conversation?.id, conversation.id)
        await pause.release()

        let expectedIDs = [messages[4].objectID, messages[5].objectID, replacement.objectID]
        await waitUntil {
            state.initialLoadPhase == .loaded &&
                state.visibleMessages.map(\.objectID) == expectedIDs &&
                state.totalMessageCount == 6
        }

        let staleIDs = Array(messages[3...5]).map(\.objectID)
        XCTAssertEqual(state.visibleMessages.map(\.objectID), expectedIDs)
        XCTAssertEqual(state.totalMessageCount, 6)
        XCTAssertEqual(state.initialLoadPhase, .loaded)
        XCTAssertFalse(publishedWindows.contains(staleIDs))
        XCTAssertTrue(state.isShowingLatestWindow)
    }

    func testInitialLoadFromEnd_includesPendingOptimisticMessageFromViewContext() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 8)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 4,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!
        let pendingMessage = try makePendingMessage(
            id: "virtual-scroll-pending",
            date: Date(timeIntervalSince1970: 8),
            conversation: conversation
        )

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        let expectedIDs = Array(messages.suffix(3)).map(\.objectID) + [pendingMessage.objectID]
        await waitUntil {
            state.visibleMessages.map(\.objectID) == expectedIDs &&
                state.totalMessageCount == 9 &&
                !state.isLoadingMore
        }

        XCTAssertEqual(state.visibleRangeStartIndex, 5)
        XCTAssertEqual(state.scrollPosition, 5)
    }

    func testInitialLoadFromEnd_includesPendingMessageInsertedDuringBackgroundLoad() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 8)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 4,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!
        let requestedRanges = RangeRecorder()
        let firstRequestPause = FirstRequestPause()

        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            await requestedRanges.record(range)
            await firstRequestPause.waitIfNeeded()
            return await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
        }

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        await waitUntilRecordedRangeCount(1, in: requestedRanges)

        let pendingMessage = try makePendingMessage(
            id: "virtual-scroll-pending-during-initial-load",
            date: Date(timeIntervalSince1970: 8),
            conversation: conversation
        )
        await firstRequestPause.release()

        let expectedIDs = Array(messages.suffix(3)).map(\.objectID) + [pendingMessage.objectID]
        await waitUntil {
            state.visibleMessages.map(\.objectID) == expectedIDs &&
                state.totalMessageCount == 9 &&
                !state.isLoadingMore
        }

        XCTAssertEqual(state.visibleRangeStartIndex, 5)
        XCTAssertEqual(state.scrollPosition, 5)
    }

    func testInitialLoadFromEnd_omitsExcludedPendingMessageWhileKeepingValidPendingMessage() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 3)
        let excludedLabels = makeExcludedLabels()
        try viewContext.save()
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 10,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!
        let draftPendingMessage = try makePendingMessage(
            id: "virtual-scroll-pending-draft",
            date: Date(timeIntervalSince1970: 3),
            conversation: conversation
        )
        draftPendingMessage.addToLabels(excludedLabels.draft)
        let validPendingMessage = try makePendingMessage(
            id: "virtual-scroll-pending-valid",
            date: Date(timeIntervalSince1970: 4),
            conversation: conversation
        )

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        let expectedIDs = messages.map(\.objectID) + [validPendingMessage.objectID]
        await waitUntil {
            state.visibleMessages.map(\.objectID) == expectedIDs &&
                state.totalMessageCount == 4 &&
                !state.isLoadingMore
        }
    }

    func testVisibleRowsRefreshWhenSenderPersonDisplayNameChanges() async throws {
        let conversation = ConversationBuilder()
            .visible()
            .recentlyActive()
            .build(in: viewContext)
        let sender = PersonBuilder()
            .withEmail("info@bonbonwhims.com")
            .withDisplayName("Info")
            .build(in: viewContext)
        let message = MessageBuilder()
            .withId("virtual-scroll-person-refresh")
            .withSender(email: sender.email, name: nil)
            .withDate(Date(timeIntervalSince1970: 1))
            .inConversation(conversation)
            .build(in: viewContext)
        addMessageParticipant(person: sender, kind: .from, to: message)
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
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        await waitUntil {
            state.visibleMessages.first?.senderInfoDisplayName == "Info"
        }

        sender.displayName = "BONBONWHIMS"
        viewContext.processPendingChanges()

        await waitUntil {
            state.visibleMessages.first?.senderInfoDisplayName == "BONBONWHIMS"
        }
    }

    func testInitialLoadFromEnd_doesNotLoadOlderWindowWhenTopOfTailFirstAppears() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 8)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 4,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!
        let requestedRanges = RangeRecorder()

        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            await requestedRanges.record(range)
            return await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
        }

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        let expectedIDs = Array(messages.suffix(4)).map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == expectedIDs && !state.isLoadingMore
        }

        let initialRanges = await requestedRanges.snapshot()
        // Post-reveal scrolling: the view ends the initial-anchor hold once
        // the coordinator reveals the transcript.
        state.endInitialAnchorHold()
        state.markIndexVisible(4)
        try? await Task.sleep(nanoseconds: 100_000_000)

        let rangesAfterMarkVisible = await requestedRanges.snapshot()
        XCTAssertEqual(rangesAfterMarkVisible, initialRanges)
        XCTAssertEqual(state.visibleMessages.map(\.objectID), expectedIDs)
    }

    func testInitialLoadFromEnd_holdsWindowAgainstOnAppearBeyondDeadZoneUntilAnchorHoldEnds() async throws {
        // Revert-check: VirtualScrollState.isInitialAnchorHoldActive. The
        // production-shaped configuration below has a markIndexVisible dead
        // zone (±2) far smaller than bufferSize (10) / preloadThreshold (5):
        // without the hold, the pre-reveal onAppear at window head + 3
        // requests an uncovered older range and preloads a previous page,
        // prepending rows that shift the hidden viewport during the
        // coordinator's initial bottom-anchor pass.
        let (conversation, messages) = try makeConversationWithMessages(count: 25)
        let stack = self.stack!
        let requestedRanges = RangeRecorder()

        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            await requestedRanges.record(range)
            return await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
        }

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: .default,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        // .default: visibleItemCount 20, so 25 messages park the window at
        // head index 5 with the last 20 rows visible.
        let expectedIDs = Array(messages.suffix(20)).map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == expectedIDs && !state.isLoadingMore
        }

        let initialRanges = await requestedRanges.snapshot()

        // Window head + 3 escapes the ±2 dead zone; while the initial anchor
        // hold is active it must neither replace the window nor preload an
        // older page.
        state.markIndexVisible(8)
        try? await Task.sleep(nanoseconds: 100_000_000)

        let rangesDuringHold = await requestedRanges.snapshot()
        XCTAssertEqual(rangesDuringHold, initialRanges)
        XCTAssertEqual(state.visibleMessages.map(\.objectID), expectedIDs)

        // Once the coordinator reveals the transcript the hold ends and the
        // same onAppear-shaped update resumes driving window loads.
        state.endInitialAnchorHold()
        state.markIndexVisible(8)
        await waitUntilRecordedRangeCount(initialRanges.count + 1, in: requestedRanges)
    }

    func testBeginInitialAnchorHold_rearmsHoldForRestartedReveal() async throws {
        // Revert-check: VirtualScrollState.beginInitialAnchorHold(). The
        // coordinator's empty-to-loaded restart re-runs the hidden anchor
        // pass over rows published by loadLatestWindow, which does not arm
        // the hold itself; the view re-arms it when isReadyToShow drops back
        // to false. Without the re-arm, pre-reveal onAppear during the
        // restarted pass replays the prepend cascade.
        let (conversation, messages) = try makeConversationWithMessages(count: 25)
        let stack = self.stack!
        let requestedRanges = RangeRecorder()

        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            await requestedRanges.record(range)
            return await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
        }

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: .default,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        let expectedIDs = Array(messages.suffix(20)).map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == expectedIDs && !state.isLoadingMore
        }
        state.endInitialAnchorHold()

        state.beginInitialAnchorHold()
        let rangesBeforeRestartedPass = await requestedRanges.snapshot()
        state.markIndexVisible(8)
        try? await Task.sleep(nanoseconds: 100_000_000)
        let rangesDuringRestartedPass = await requestedRanges.snapshot()
        XCTAssertEqual(rangesDuringRestartedPass, rangesBeforeRestartedPass)

        state.endInitialAnchorHold()
        state.markIndexVisible(8)
        await waitUntilRecordedRangeCount(
            rangesBeforeRestartedPass.count + 1,
            in: requestedRanges
        )
    }

    func testRowForGroupingFetchesNextRowOutsideVisibleWindow() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 8)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 4,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        let initialIDs = Array(messages.prefix(4)).map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == initialIDs && !state.isLoadingMore
        }

        XCTAssertNil(state.row(atAbsoluteIndex: 4))
        XCTAssertEqual(state.rowForGrouping(atAbsoluteIndex: 4)?.objectID, messages[4].objectID)
    }

    func testRowForGroupingInvalidatesCachedBoundaryRowOutsideVisibleWindow() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 8)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 4,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        let initialIDs = Array(messages.prefix(4)).map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == initialIDs && !state.isLoadingMore
        }

        XCTAssertEqual(state.rowForGrouping(atAbsoluteIndex: 4)?.senderEmail, "sender@example.com")

        var visibleMessagesPublishCount = 0
        let cancellable = state.$visibleMessages.dropFirst().sink { _ in
            visibleMessagesPublishCount += 1
        }
        defer { cancellable.cancel() }

        messages[4].senderEmail = "boundary@example.com"
        try viewContext.save()

        await waitUntil {
            visibleMessagesPublishCount > 0 &&
                state.visibleMessages.map(\.objectID) == initialIDs &&
                state.rowForGrouping(atAbsoluteIndex: 4)?.senderEmail == "boundary@example.com"
        }
    }

    func testRapidOverlappingWindowLoads_keepPublishedMessagesOnViewContext() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 24)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 4,
            bufferSize: 1,
            pageSize: 4,
            preloadThreshold: 1
        )
        let stack = self.stack!

        let delayedLoader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            if range.lowerBound > 0 {
                try? await Task.sleep(nanoseconds: 150_000_000)
                if Task.isCancelled {
                    return VirtualScrollMessagePage(messageIDs: [], totalCount: 0)
                }
            }

            return await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
        }

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: delayedLoader
        )
        defer { state.cleanup() }

        let initialIDs = Array(messages.prefix(4)).map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == initialIDs && !state.isLoadingMore
        }

        state.markIndexVisible(8)
        state.markIndexVisible(14)

        let expectedFinalWindowIDs = Array(messages[13..<19]).map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == expectedFinalWindowIDs && !state.isLoadingMore
        }

        XCTAssertEqual(state.visibleMessages.map(\.id), Array(messages[13..<19]).map(\.id))
    }

    func testLoadLatestWindowIfNeeded_refreshesForPendingOptimisticMessage() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 8)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 4,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        let initialIDs = Array(messages.suffix(4)).map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == initialIDs && !state.isLoadingMore
        }

        let pendingMessage = try makePendingMessage(
            id: "virtual-scroll-pending-latest",
            date: Date(timeIntervalSince1970: 8),
            conversation: conversation
        )

        await state.loadLatestWindowIfNeeded()

        // The tail-abutting window keeps its accumulated rows and extends by
        // the pending tail insertion instead of sliding forward.
        let expectedIDs = Array(messages.suffix(4)).map(\.objectID) + [pendingMessage.objectID]
        await waitUntil {
            state.visibleMessages.map(\.objectID) == expectedIDs &&
                state.totalMessageCount == 9 &&
                !state.isLoadingMore
        }
    }

    func testInsertedPendingOptimisticMessageRefreshesLatestWindowWithoutScroll() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 8)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 4,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        let initialIDs = Array(messages.suffix(4)).map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == initialIDs && !state.isLoadingMore
        }

        var insertedEvents: [VirtualScrollInsertedMessageEvent] = []
        var refreshedEvents: [VirtualScrollInsertedMessageRefresh] = []
        let insertedEventsCancellable = state.insertedVisibleMessageEvents.sink {
            insertedEvents.append($0)
        }
        let refreshedEventsCancellable = state.refreshedInsertedMessageEvents.sink {
            refreshedEvents.append($0)
        }
        defer {
            insertedEventsCancellable.cancel()
            refreshedEventsCancellable.cancel()
        }

        let pendingMessage = try makePendingMessage(
            id: "virtual-scroll-inserted-pending-latest",
            date: Date(timeIntervalSince1970: 8),
            conversation: conversation
        )
        XCTAssertEqual(state.totalMessageCount, 9)
        XCTAssertTrue(
            state.isShowingLatestWindow,
            "A pending tail insertion must preserve sticky-latest intent before its window publishes"
        )

        // The tail-abutting window keeps its accumulated rows and extends by
        // the pending tail insertion instead of sliding forward.
        let expectedIDs = Array(messages.suffix(4)).map(\.objectID) + [pendingMessage.objectID]
        await waitUntil {
            insertedEvents.last?.messageIDs == [pendingMessage.objectID] &&
                refreshedEvents.last?.eventID == insertedEvents.last?.id &&
                refreshedEvents.last?.layoutID == state.latestWindowLayoutID &&
                refreshedEvents.last?.messageIDsInLatestWindow == [pendingMessage.objectID] &&
                state.visibleMessages.map(\.objectID) == expectedIDs &&
                state.totalMessageCount == 9 &&
                !state.isLoadingMore
        }
    }

    /// The user's own send is appended to a latest-following window in the
    /// optimistic save's own turn: no reconcile task, no window load, no
    /// re-fetch or re-map of the rows already on screen. The count, the window
    /// bounds, and the auto-read layout refresh all agree before the save
    /// returns.
    ///
    /// Revert-check: removing the `tailAppend` branch from
    /// `handleViewContextChange` (`VirtualScrollState+ChangeObservation`) sends
    /// the change through the full reload, which publishes asynchronously:
    /// the synchronous assertions and the unchanged load generation fail.
    func testLocalSendTailInsert_followingLatest_publishesInSameTurnWithoutReload() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 8)
        let state = makeEndAnchoredState(conversation: conversation)
        defer { state.cleanup() }

        let initialIDs = Array(messages.suffix(4)).map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == initialIDs && !state.isLoadingMore
        }
        var refreshedEvents: [VirtualScrollInsertedMessageRefresh] = []
        let refreshedEventsCancellable = state.refreshedInsertedMessageEvents.sink {
            refreshedEvents.append($0)
        }
        defer { refreshedEventsCancellable.cancel() }
        let loadGenerationBeforeSend = state.windowLoadGeneration
        let initialRows = state.visibleMessages

        let optimistic = try makeOptimisticMessage(date: 8, conversation: conversation)

        // No suspension between the save and these assertions.
        XCTAssertEqual(
            state.visibleMessages.map(\.objectID),
            initialIDs + [optimistic.objectID]
        )
        XCTAssertEqual(Array(state.visibleMessages.prefix(4)), initialRows)
        XCTAssertEqual(state.visibleMessages.last?.isAwaitingSyncEcho, true)
        XCTAssertEqual(state.totalMessageCount, 9)
        XCTAssertEqual(state.visibleRangeStartIndex, 4)
        XCTAssertTrue(state.isShowingLatestWindow)
        XCTAssertFalse(state.isLoadingMore)
        XCTAssertTrue(state.pendingInsertedMessageEvents.isEmpty)
        XCTAssertEqual(refreshedEvents.last?.layoutID, state.latestWindowLayoutID)
        XCTAssertEqual(refreshedEvents.last?.messageIDsInLatestWindow, [optimistic.objectID])
        XCTAssertEqual(state.localSendAppendedMessageIDs, [optimistic.objectID])
        // The grouping lookahead past the window end finds no unpublished row,
        // so the view's body never runs its offset fetch.
        XCTAssertNil(state.rowForGrouping(atAbsoluteIndex: 9))

        // Nothing follows up with a reload either. Join every managed task a
        // change notification can schedule a reload through (dataset
        // reconcile, unclassified-count reconcile, post-sync validation)
        // rather than sleeping: once each has drained, any follow-up reload
        // would already have bumped `windowLoadGeneration`, so the negative
        // assertion below is observed, not hoped for.
        for key in [
            state.datasetReconcileTaskKey,
            state.unclassifiedRefreshCountTaskKey,
            state.postSyncValidationTaskKey
        ] {
            await state.taskManager.waitForCompletion(of: key)
        }
        XCTAssertEqual(state.windowLoadGeneration, loadGenerationBeforeSend)
        XCTAssertEqual(
            state.visibleMessages.map(\.objectID),
            initialIDs + [optimistic.objectID]
        )
    }

    /// A tail insert from sync (incoming mail) is appended in place, as a local
    /// send is: no window load, and no entrance animation, which is for the
    /// user's own sends. The send's echo, which sync saves with the optimistic
    /// row's delete, keeps the reload (`VirtualScrollStateArrivalTests`).
    ///
    /// Revert-check: restoring the `localOptimisticMessageID` requirement in
    /// `tailAppendMessages` sends this row through the reload, which publishes
    /// it later, and fails the first assertion.
    func testSyncTailInsert_followingLatest_isAppendedInPlace() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 8)
        let state = makeEndAnchoredState(conversation: conversation)
        defer { state.cleanup() }

        let initialIDs = Array(messages.suffix(4)).map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == initialIDs && !state.isLoadingMore
        }
        let loadGenerationBeforeInsert = state.windowLoadGeneration

        let incoming = makeMessage(id: "virtual-scroll-incoming-tail", date: 8, conversation: conversation)
        // Permanent before the announcing save, as a merged sync insert is.
        try viewContext.obtainPermanentIDs(for: [incoming])
        try viewContext.save()

        XCTAssertEqual(state.visibleMessages.map(\.objectID), initialIDs + [incoming.objectID])
        XCTAssertEqual(state.totalMessageCount, 9)
        XCTAssertEqual(state.windowLoadGeneration, loadGenerationBeforeInsert)
        XCTAssertTrue(state.localSendAppendedMessageIDs.isEmpty)
    }

    /// A local send that lands in the same save as an ordered update (another
    /// row's date moving) is not insertion-only, so it takes the full reload,
    /// which re-sorts the window.
    ///
    /// Revert-check: dropping `!hasOrderedDatasetUpdate` from the
    /// `tailAppend` condition in `handleViewContextChange` appends in
    /// place over the stale order and fails the first assertion.
    func testLocalSendTailInsert_withOrderedUpdateInSameChange_takesFullReload() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 8)
        let state = makeEndAnchoredState(conversation: conversation)
        defer { state.cleanup() }

        let initialIDs = Array(messages.suffix(4)).map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == initialIDs && !state.isLoadingMore
        }

        // messages[5] moves to the end of the window's own range.
        messages[5].internalDate = Date(timeIntervalSince1970: 7.5)
        let optimistic = try makeOptimisticMessage(date: 8, conversation: conversation)

        XCTAssertEqual(state.visibleMessages.map(\.objectID), initialIDs)
        let reorderedIDs = [messages[4], messages[6], messages[7], messages[5]].map(\.objectID) +
            [optimistic.objectID]
        await waitUntil {
            state.visibleMessages.map(\.objectID).suffix(5) == reorderedIDs[...] &&
                !state.isLoadingMore
        }
        XCTAssertTrue(state.localSendAppendedMessageIDs.isEmpty)
    }

    /// A local send that does not sort after the window's last row (a newer
    /// message already in the window, e.g. a skewed server date) is not a tail
    /// append; the full reload places it.
    ///
    /// Revert-check: dropping the `compareSortOrder` check in
    /// `tailAppendMessages` appends it at the end synchronously and
    /// fails the first assertion.
    func testLocalSendInsert_sortingInsideWindow_takesFullReload() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 8)
        let state = makeEndAnchoredState(conversation: conversation)
        defer { state.cleanup() }

        let initialIDs = Array(messages.suffix(4)).map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == initialIDs && !state.isLoadingMore
        }

        let optimistic = try makeOptimisticMessage(date: 6.5, conversation: conversation)

        XCTAssertEqual(state.visibleMessages.map(\.objectID), initialIDs)
        // The reload may also re-size the window; only the placement matters.
        let expectedTailIDs = [messages[6].objectID, optimistic.objectID, messages[7].objectID]
        await waitUntil {
            state.visibleMessages.map(\.objectID).suffix(3) == expectedTailIDs[...] &&
                !state.isLoadingMore
        }
        XCTAssertTrue(state.localSendAppendedMessageIDs.isEmpty)
    }

    func testPostSendLatestReloadPreservesAccumulatedWindowRows() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 12)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 0,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        let initialIDs = Array(messages.suffix(3)).map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == initialIDs && !state.isLoadingMore
        }

        // Post-reveal scrolling: the view ends the initial-anchor hold once
        // the coordinator reveals the transcript.
        state.endInitialAnchorHold()
        // Grow the window upward the way a short scroll toward history does.
        state.scrollPosition = 12
        state.markIndexVisible(9)
        let grownIDs = Array(messages.suffix(6)).map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == grownIDs && !state.isLoadingMore
        }

        // A local send inserts an optimistic pending row at the tail. The
        // latest reload must extend the accumulated window with the new row —
        // not collapse it back to the last visibleItemCount rows, which
        // dropped the rows above the viewport and shifted the transcript.
        let pendingMessage = try makePendingMessage(
            id: "virtual-scroll-post-send-preserved-window",
            date: Date(timeIntervalSince1970: 12),
            conversation: conversation
        )

        let didEnsureTarget = await state.ensureVisibleMessage(pendingMessage.objectID)
        XCTAssertTrue(didEnsureTarget)

        let expectedIDs = grownIDs + [pendingMessage.objectID]
        await waitUntil {
            state.visibleMessages.map(\.objectID) == expectedIDs &&
                state.totalMessageCount == 13 &&
                !state.isLoadingMore
        }
        XCTAssertEqual(state.visibleRangeStartIndex, 6)
    }

    func testLatestReloadAnchorsPositionAtWindowHeadWithoutOlderRangeRequests() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 8)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 4,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let requestedRanges = RangeRecorder()
        let stack = self.stack!
        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            await requestedRanges.record(range)
            return await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
        }

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        let initialIDs = Array(messages.suffix(4)).map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == initialIDs && !state.isLoadingMore
        }

        let newMessage = makeMessage(
            id: "virtual-scroll-latest-head-anchor",
            date: 8,
            conversation: conversation
        )
        try viewContext.save()

        let expectedIDs = Array(messages.suffix(4)).map(\.objectID) + [newMessage.objectID]
        await waitUntil {
            state.visibleMessages.map(\.objectID) == expectedIDs &&
                state.totalMessageCount == 9 &&
                !state.isLoadingMore
        }

        // Latest publishes mirror the initial-load convention: the tracked
        // position anchors at the window head, so the head row's onAppear is
        // movement-guard-suppressed and cannot request an older range that
        // would prepend rows above the viewport.
        XCTAssertEqual(state.scrollPosition, state.visibleRangeStartIndex)

        // Post-reveal scrolling: the view ends the initial-anchor hold once
        // the coordinator reveals the transcript.
        state.endInitialAnchorHold()
        let requestCountBeforeHeadAppears = await requestedRanges.snapshot().count
        state.markIndexVisible(state.visibleRangeStartIndex)
        try? await Task.sleep(nanoseconds: 100_000_000)

        let finalRequestCount = await requestedRanges.snapshot().count
        XCTAssertEqual(finalRequestCount, requestCountBeforeHeadAppears)
        XCTAssertEqual(state.visibleMessages.map(\.objectID), expectedIDs)
    }

    func testInsertedMessageEventPublishesExactIDWhenAggregateCountIsUnchanged() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 4)
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        await waitUntil {
            state.isInitialLoadComplete && state.totalMessageCount == 4
        }

        var insertedEvents: [VirtualScrollInsertedMessageEvent] = []
        var refreshedEvents: [VirtualScrollInsertedMessageRefresh] = []
        var observedCounts: [Int] = []
        let insertedEventsCancellable = state.insertedVisibleMessageEvents.sink {
            insertedEvents.append($0)
        }
        let refreshedEventsCancellable = state.refreshedInsertedMessageEvents.sink {
            refreshedEvents.append($0)
        }
        let countCancellable = state.$totalMessageCount.sink {
            observedCounts.append($0)
        }
        defer {
            insertedEventsCancellable.cancel()
            refreshedEventsCancellable.cancel()
            countCancellable.cancel()
        }

        let insertedMessage = MessageBuilder()
            .withId("inserted-with-deletion")
            .withDate(Date(timeIntervalSince1970: 4))
            .inConversation(conversation)
            .build(in: viewContext)
        try viewContext.obtainPermanentIDs(for: [insertedMessage])
        viewContext.delete(messages[0])
        viewContext.processPendingChanges()

        await waitUntil {
            insertedEvents.last?.messageIDs == [insertedMessage.objectID] &&
                refreshedEvents.last?.eventID == insertedEvents.last?.id &&
                refreshedEvents.last?.layoutID == state.latestWindowLayoutID &&
                refreshedEvents.last?.messageIDsInLatestWindow == [insertedMessage.objectID] &&
                state.totalMessageCount == 4
        }
        XCTAssertFalse(observedCounts.contains(5))
    }

    func testHistoricalInsertedMessageIsNotAnAutoReadCandidate() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 4)
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        await waitUntil {
            state.isInitialLoadComplete &&
                state.visibleMessages.map(\.objectID) == messages.map(\.objectID) &&
                !state.isLoadingMore
        }

        var insertedEvents: [VirtualScrollInsertedMessageEvent] = []
        var refreshedEvents: [VirtualScrollInsertedMessageRefresh] = []
        let insertedEventsCancellable = state.insertedVisibleMessageEvents.sink {
            insertedEvents.append($0)
        }
        let refreshedEventsCancellable = state.refreshedInsertedMessageEvents.sink {
            refreshedEvents.append($0)
        }
        defer {
            insertedEventsCancellable.cancel()
            refreshedEventsCancellable.cancel()
        }

        let historicalMessage = try makePendingMessage(
            id: "historical-inserted-message",
            date: Date(timeIntervalSince1970: 0.5),
            conversation: conversation
        )

        await waitUntil {
            guard let event = insertedEvents.last,
                  event.messageIDs == [historicalMessage.objectID],
                  let refresh = refreshedEvents.last else {
                return false
            }
            return refresh.eventID == event.id && refresh.messageIDsInLatestWindow.isEmpty
        }
    }

    func testHistoricalInsertedMessageAfterTailDeletionIsNotAnAutoReadCandidate() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 4)
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        await waitUntil {
            state.isInitialLoadComplete &&
                state.visibleMessages.map(\.objectID) == messages.map(\.objectID) &&
                !state.isLoadingMore
        }

        var insertedEvents: [VirtualScrollInsertedMessageEvent] = []
        var refreshedEvents: [VirtualScrollInsertedMessageRefresh] = []
        let insertedEventsCancellable = state.insertedVisibleMessageEvents.sink {
            insertedEvents.append($0)
        }
        let refreshedEventsCancellable = state.refreshedInsertedMessageEvents.sink {
            refreshedEvents.append($0)
        }
        defer {
            insertedEventsCancellable.cancel()
            refreshedEventsCancellable.cancel()
        }

        viewContext.delete(messages.last!)
        viewContext.processPendingChanges()

        let historicalMessage = try makePendingMessage(
            id: "historical-after-tail-deletion",
            date: Date(timeIntervalSince1970: 0.5),
            conversation: conversation
        )

        await waitUntil {
            guard let event = insertedEvents.last,
                  event.messageIDs == [historicalMessage.objectID],
                  let refresh = refreshedEvents.last else {
                return false
            }
            return refresh.eventID == event.id && refresh.messageIDsInLatestWindow.isEmpty
        }
    }

    func testRapidInsertedMessageEventsAreDeliveredAndRefreshedIndependently() async throws {
        let (conversation, _) = try makeConversationWithMessages(count: 2)
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        await waitUntil {
            state.isInitialLoadComplete && state.totalMessageCount == 2
        }

        var insertedEvents: [VirtualScrollInsertedMessageEvent] = []
        var refreshedEvents: [VirtualScrollInsertedMessageRefresh] = []
        let insertedEventsCancellable = state.insertedVisibleMessageEvents.sink {
            insertedEvents.append($0)
        }
        let refreshedEventsCancellable = state.refreshedInsertedMessageEvents.sink {
            refreshedEvents.append($0)
        }
        defer {
            insertedEventsCancellable.cancel()
            refreshedEventsCancellable.cancel()
        }

        let firstMessage = try makePendingMessage(
            id: "first-rapid-insert",
            date: Date(timeIntervalSince1970: 2),
            conversation: conversation
        )
        let secondMessage = try makePendingMessage(
            id: "second-rapid-insert",
            date: Date(timeIntervalSince1970: 3),
            conversation: conversation
        )

        await waitUntil {
            insertedEvents.map(\.messageIDs) == [[firstMessage.objectID], [secondMessage.objectID]] &&
                refreshedEvents.count == 2
        }

        XCTAssertEqual(Set(refreshedEvents.map(\.eventID)), Set(insertedEvents.map(\.id)))
        // Each insert is appended in place in its own turn (`tailAppendMessages`), so
        // each refresh names the layout published with it, the last being the current
        // one; the coordinator resolves an earlier layout with a later one
        // (`ChatMessagesCoordinatorTests.testNewerLayoutResolvesEarlierPendingLayoutBatches`).
        XCTAssertEqual(refreshedEvents.last?.layoutID, state.latestWindowLayoutID)
        XCTAssertEqual(
            refreshedEvents.map(\.messageIDsInLatestWindow),
            [[firstMessage.objectID], [secondMessage.objectID]]
        )
    }

    func testInsertedPendingMessageRefreshesEmptyLatestWindow() async throws {
        let conversation = ConversationBuilder()
            .visible()
            .recentlyActive()
            .build(in: viewContext)
        try viewContext.save()
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 4,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        await waitUntil {
            state.isInitialLoadComplete &&
                state.visibleMessages.isEmpty &&
                state.totalMessageCount == 0 &&
                !state.isLoadingMore
        }

        let pendingMessage = try makePendingMessage(
            id: "virtual-scroll-empty-inserted-pending",
            date: Date(timeIntervalSince1970: 1),
            conversation: conversation
        )

        await waitUntil {
            state.visibleMessages.map(\.objectID) == [pendingMessage.objectID] &&
                state.totalMessageCount == 1 &&
                state.initialLoadPhase == .loaded &&
                !state.isLoadingMore
        }
    }

    func testDeletingLastVisibleMessagePublishesEmptyPhaseInsteadOfBlankLoadedState() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 1)
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        await waitUntil {
            state.initialLoadPhase == .loaded &&
                state.visibleMessages.map(\.objectID) == messages.map(\.objectID)
        }

        viewContext.delete(messages[0])
        viewContext.processPendingChanges()

        await waitUntil {
            state.initialLoadPhase == .empty &&
                state.visibleMessages.isEmpty &&
                state.totalMessageCount == 0 &&
                !state.isLoadingMore
        }
    }

    func testDeletingMessageOutsideCurrentWindowReconcilesTotalCount() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 8)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .beginning,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        let initialIDs = Array(messages.prefix(3)).map(\.objectID)
        await waitUntil {
            state.initialLoadPhase == .loaded &&
                state.visibleMessages.map(\.objectID) == initialIDs
        }

        viewContext.delete(messages[7])
        viewContext.processPendingChanges()

        await waitUntil {
            state.visibleMessages.map(\.objectID) == initialIDs &&
                state.totalMessageCount == 7 &&
                !state.isLoadingMore
        }
    }

    func testInsertedExcludedPendingMessageDoesNotChangeLatestWindow() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 3)
        let excludedLabels = makeExcludedLabels()
        try viewContext.save()
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 10,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        let initialIDs = messages.map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == initialIDs && !state.isLoadingMore
        }

        var insertedEvents: [VirtualScrollInsertedMessageEvent] = []
        let insertedEventsCancellable = state.insertedVisibleMessageEvents.sink {
            insertedEvents.append($0)
        }
        defer { insertedEventsCancellable.cancel() }

        let draftMessage = MessageBuilder()
            .withId("virtual-scroll-inserted-draft-pending")
            .withSubject("virtual-scroll-inserted-draft-pending")
            .withDate(Date(timeIntervalSince1970: 3))
            .inConversation(conversation)
            .build(in: viewContext)
        draftMessage.addToLabels(excludedLabels.draft)
        try viewContext.obtainPermanentIDs(for: [draftMessage])
        viewContext.processPendingChanges()

        try? await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertTrue(insertedEvents.isEmpty)
        XCTAssertEqual(state.visibleMessages.map(\.objectID), initialIDs)
        XCTAssertEqual(state.totalMessageCount, 3)
    }

    func testInsertedPendingMessageUpdatesCountWhenWindowIsNotLatest() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 8)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 4,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        let initialIDs = Array(messages.prefix(4)).map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == initialIDs &&
                state.totalMessageCount == 8 &&
                !state.isLoadingMore
        }

        _ = try makePendingMessage(
            id: "virtual-scroll-inserted-pending-away-from-latest",
            date: Date(timeIntervalSince1970: 8),
            conversation: conversation
        )

        await waitUntil {
            state.visibleMessages.map(\.objectID) == initialIDs &&
                state.totalMessageCount == 9 &&
                !state.isLoadingMore
        }
    }

    func testInsertedMessageRebasesHistoricalWindowWhenItSortsInsideTheWindow() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 8)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 4,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .beginning,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        await waitUntil {
            state.visibleMessages.map(\.objectID) ==
                Array(messages.prefix(4)).map(\.objectID)
        }

        let insertedMessage = try makePendingMessage(
            id: "virtual-scroll-inserted-inside-historical-window",
            date: Date(timeIntervalSince1970: 1.5),
            conversation: conversation
        )
        let expectedIDs = [
            messages[0].objectID,
            messages[1].objectID,
            insertedMessage.objectID,
            messages[2].objectID
        ]

        await waitUntil {
            state.visibleMessages.map(\.objectID) == expectedIDs &&
                state.totalMessageCount == 9 &&
                state.visibleRangeStartIndex == 0 &&
                !state.isLoadingMore
        }
    }

    func testAddingExcludedLabelRemovesMessageFromLatestWindow() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 4)
        let excludedLabels = makeExcludedLabels()
        try viewContext.save()
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        await waitUntil {
            state.visibleMessages.map(\.objectID) == messages.map(\.objectID)
        }

        messages[1].addToLabels(excludedLabels.draft)
        viewContext.processPendingChanges()

        let expectedIDs = [messages[0], messages[2], messages[3]].map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == expectedIDs &&
                state.totalMessageCount == 3 &&
                state.initialLoadPhase == .loaded &&
                !state.isLoadingMore
        }
    }

    func testAddingNonexcludedLabelRefreshesRowsWithoutReloadingWindow() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 4)
        let inboxLabel = LabelBuilder().inbox().build(in: viewContext)
        try viewContext.save()
        let requestedRanges = RangeRecorder()
        let stack = self.stack!
        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            await requestedRanges.record(range)
            return await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
        }
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            initialWindowPosition: .beginning,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        await waitUntil {
            state.visibleMessages.map(\.objectID) == messages.map(\.objectID)
        }
        let initialRequestCount = await requestedRanges.snapshot().count
        XCTAssertEqual(initialRequestCount, 1)

        messages[1].addToLabels(inboxLabel)
        viewContext.processPendingChanges()
        try? await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(state.visibleMessages.map(\.objectID), messages.map(\.objectID))
        XCTAssertEqual(state.totalMessageCount, 4)
        let finalRequestCount = await requestedRanges.snapshot().count
        XCTAssertEqual(finalRequestCount, 1)
        XCTAssertFalse(state.isLoadingMore)
    }

    func testRemovingExcludedLabelRecoversEmptyConversationWithoutScroll() async throws {
        let conversation = ConversationBuilder()
            .visible()
            .recentlyActive()
            .build(in: viewContext)
        let excludedLabels = makeExcludedLabels()
        let message = makeMessage(
            id: "virtual-scroll-draft-becomes-visible",
            date: 1,
            conversation: conversation
        )
        message.addToLabels(excludedLabels.draft)
        try viewContext.save()
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        await waitUntil {
            state.initialLoadPhase == .empty &&
                state.visibleMessages.isEmpty &&
                state.totalMessageCount == 0
        }

        message.removeFromLabels(excludedLabels.draft)
        viewContext.processPendingChanges()

        await waitUntil {
            state.visibleMessages.map(\.objectID) == [message.objectID] &&
                state.totalMessageCount == 1 &&
                state.initialLoadPhase == .loaded &&
                !state.isLoadingMore
        }
    }

    func testInternalDateUpdateReordersLatestWindow() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 5)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        await waitUntil {
            state.visibleMessages.map(\.objectID) ==
                Array(messages.suffix(3)).map(\.objectID)
        }

        messages[0].internalDate = Date(timeIntervalSince1970: 10)
        try viewContext.save()

        let expectedIDs = [messages[3], messages[4], messages[0]].map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == expectedIDs &&
                state.totalMessageCount == 5 &&
                state.isShowingLatestWindow &&
                !state.isLoadingMore
        }
    }

    func testBackgroundInternalDateMergeReordersLatestWindow() async throws {
        viewContext.automaticallyMergesChangesFromParent = true
        let (conversation, messages) = try makeConversationWithMessages(count: 5)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        await waitUntil {
            state.visibleMessages.map(\.objectID) ==
                Array(messages.suffix(3)).map(\.objectID)
        }

        let movedMessageID = messages[0].objectID
        let backgroundContext = stack.newBackgroundContext()
        try await backgroundContext.perform {
            let movedMessage = try XCTUnwrap(
                backgroundContext.existingObject(with: movedMessageID) as? Message
            )
            movedMessage.internalDate = Date(timeIntervalSince1970: 10)
            try backgroundContext.save()
        }

        let expectedIDs = [messages[3], messages[4], messages[0]].map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == expectedIDs &&
                state.totalMessageCount == 5 &&
                state.isShowingLatestWindow &&
                !state.isLoadingMore
        }
    }

    func testBackgroundOffWindowReadMergeDoesNotReloadLatestWindow() async throws {
        viewContext.automaticallyMergesChangesFromParent = true
        let viewContext = self.viewContext!
        let fixture = try await viewContext.perform {
            let conversation = ConversationBuilder()
                .visible()
                .recentlyActive()
                .build(in: viewContext)
            var messages: [Message] = []
            for index in 0..<8 {
                let message = MessageBuilder()
                    .withId("virtual-scroll-\(index)")
                    .withSubject("virtual-scroll-\(index)")
                    .withDate(Date(timeIntervalSince1970: TimeInterval(index)))
                    .inConversation(conversation)
                    .build(in: viewContext)
                messages.append(message)
            }
            messages[0].isUnread = true
            try viewContext.save()
            return (
                conversationID: conversation.id.uuidString,
                expectedIDs: Array(messages.suffix(3)).map(\.objectID),
                offWindowMessageID: messages[0].objectID
            )
        }

        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let requestedRanges = RangeRecorder()
        let stack = self.stack!
        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            await requestedRanges.record(range)
            return await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
        }
        let state = VirtualScrollState(
            conversationId: fixture.conversationID,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        await waitUntil {
            state.visibleMessages.map(\.objectID) == fixture.expectedIDs &&
                !state.isLoadingMore
        }

        let backgroundContext = stack.newBackgroundContext()
        try await backgroundContext.perform {
            let message = try XCTUnwrap(
                backgroundContext.existingObject(
                    with: fixture.offWindowMessageID
                ) as? Message
            )
            message.isUnread = false
            message.localModifiedAt = Date()
            try backgroundContext.save()
        }

        await waitUntilInContext(viewContext) { context in
            guard let message = try? context.existingObject(
                with: fixture.offWindowMessageID
            ) as? Message else {
                return false
            }
            return message.isUnread == false
        }
        try? await Task.sleep(nanoseconds: 150_000_000)

        let nonemptyRanges = await requestedRanges.snapshot().filter { !$0.isEmpty }
        XCTAssertEqual(nonemptyRanges, [5..<8])
        XCTAssertEqual(state.visibleMessages.map(\.objectID), fixture.expectedIDs)
        XCTAssertEqual(state.totalMessageCount, 8)
        XCTAssertEqual(state.initialLoadPhase, .loaded)
    }

    func testPostSyncReconcilesOffWindowMessageMovedOutOfConversation() async throws {
        viewContext.automaticallyMergesChangesFromParent = true
        let viewContext = self.viewContext!
        let fixture = try await viewContext.perform {
            let conversation = ConversationBuilder()
                .visible()
                .recentlyActive()
                .build(in: viewContext)
            var messages: [Message] = []
            for index in 0..<5 {
                let message = MessageBuilder()
                    .withId("virtual-scroll-\(index)")
                    .withSubject("virtual-scroll-\(index)")
                    .withDate(Date(timeIntervalSince1970: TimeInterval(index)))
                    .inConversation(conversation)
                    .build(in: viewContext)
                messages.append(message)
            }
            let destination = ConversationBuilder()
                .visible()
                .recentlyActive()
                .build(in: viewContext)
            try viewContext.save()
            return (
                conversationID: conversation.id.uuidString,
                expectedIDs: Array(messages.suffix(3)).map(\.objectID),
                movedMessageID: messages[0].objectID,
                destinationID: destination.objectID
            )
        }

        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: fixture.conversationID,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        await waitUntil {
            state.visibleMessages.map(\.objectID) == fixture.expectedIDs &&
                state.totalMessageCount == 5
        }

        let backgroundContext = stack.newBackgroundContext()
        try await backgroundContext.perform {
            let movedMessage = try XCTUnwrap(
                backgroundContext.existingObject(
                    with: fixture.movedMessageID
                ) as? Message,
                "Expected the saved source message to materialize as Message"
            )
            let destination = try XCTUnwrap(
                backgroundContext.existingObject(
                    with: fixture.destinationID
                ) as? Conversation,
                "Expected the saved destination to materialize as Conversation"
            )
            movedMessage.conversation = destination
            try backgroundContext.save()
        }

        await waitUntilInContext(viewContext) { context in
            guard let message = try? context.existingObject(
                with: fixture.movedMessageID
            ) as? Message else {
                return false
            }
            return message.conversation?.objectID == fixture.destinationID
        }
        NotificationCenter.default.post(name: .syncCompleted, object: nil)

        await waitUntil {
            state.visibleMessages.map(\.objectID) == fixture.expectedIDs &&
                state.totalMessageCount == 4 &&
                state.isShowingLatestWindow &&
                !state.isLoadingMore
        }
    }

    func testQuietSyncAfterValidationSkipsDuplicateRead() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 4)
        let ranges = RangeRecorder()
        let stack = self.stack!
        let loader: VirtualScrollState.MessagePageLoader = { id, range, conversationID, context in
            await ranges.record(range)
            return await VirtualScrollState.loadMessagePage(
                conversationId: id, range: range, conversationObjectID: conversationID, in: context
            )
        }
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString, initialWindowPosition: .beginning,
            viewContext: viewContext, makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }
        await waitUntil { state.visibleMessages.count == messages.count }
        NotificationCenter.default.post(name: .syncCompleted, object: nil)
        await waitUntil { state.lastValidatedStoreSaveCount != nil }
        await state.taskManager.waitForCompletion(of: state.postSyncValidationTaskKey)
        let firstCount = await ranges.snapshot().count
        NotificationCenter.default.post(name: .syncCompleted, object: nil)
        try await Task.sleep(nanoseconds: 200_000_000)
        let secondCount = await ranges.snapshot().count
        XCTAssertEqual(firstCount, 2)
        XCTAssertEqual(secondCount, firstCount)
    }

    func testRelevantUnsavedViewChangeRequiresNextSyncRead() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 4)
        let ranges = RangeRecorder()
        let stack = self.stack!
        let loader: VirtualScrollState.MessagePageLoader = { id, range, conversationID, context in
            await ranges.record(range)
            return await VirtualScrollState.loadMessagePage(
                conversationId: id, range: range, conversationObjectID: conversationID, in: context
            )
        }
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString, initialWindowPosition: .beginning,
            viewContext: viewContext, makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }
        await waitUntil { state.visibleMessages.count == messages.count }
        NotificationCenter.default.post(name: .syncCompleted, object: nil)
        await state.taskManager.waitForCompletion(of: state.postSyncValidationTaskKey)
        XCTAssertNotNil(state.lastValidatedStoreSaveCount)
        let countBefore = await ranges.snapshot().count

        messages[0].subject = "Updated synthetic subject"
        viewContext.processPendingChanges()
        XCTAssertTrue(viewContext.hasChanges)
        NotificationCenter.default.post(name: .syncCompleted, object: nil)
        await state.taskManager.waitForCompletion(of: state.postSyncValidationTaskKey)
        let countAfter = await ranges.snapshot().count
        XCTAssertEqual(countAfter, countBefore + 1)
    }

    func testSaveOnAnotherStoreDoesNotRequireNextSyncRead() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 4)
        let ranges = RangeRecorder()
        let stack = self.stack!
        let loader: VirtualScrollState.MessagePageLoader = { id, range, conversationID, context in
            await ranges.record(range)
            return await VirtualScrollState.loadMessagePage(
                conversationId: id, range: range, conversationObjectID: conversationID, in: context
            )
        }
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString, initialWindowPosition: .beginning,
            viewContext: viewContext, makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }
        await waitUntil { state.visibleMessages.count == messages.count }
        NotificationCenter.default.post(name: .syncCompleted, object: nil)
        await state.taskManager.waitForCompletion(of: state.postSyncValidationTaskKey)
        XCTAssertNotNil(state.lastValidatedStoreSaveCount)
        let countBefore = await ranges.snapshot().count

        let otherStack = TestCoreDataStack()
        let otherContext = otherStack.makeMainQueueViewContext()
        _ = ConversationBuilder().visible().recentlyActive().build(in: otherContext)
        try otherContext.save()
        NotificationCenter.default.post(name: .syncCompleted, object: nil)
        await state.taskManager.waitForCompletion(of: state.postSyncValidationTaskKey)
        let countAfter = await ranges.snapshot().count
        XCTAssertEqual(countAfter, countBefore)
    }

    func testSaveDuringValidationRequiresNextSyncRead() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 4)
        let ranges = RangeRecorder()
        let pause = RequestNumberPause(targetRequest: 2)
        let stack = self.stack!
        let loader: VirtualScrollState.MessagePageLoader = { id, range, conversationID, context in
            await ranges.record(range)
            let page = await VirtualScrollState.loadMessagePage(
                conversationId: id, range: range, conversationObjectID: conversationID, in: context
            )
            await pause.waitIfNeeded()
            return page
        }
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString, initialWindowPosition: .beginning,
            viewContext: viewContext, makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }
        await waitUntil { state.visibleMessages.count == messages.count }
        NotificationCenter.default.post(name: .syncCompleted, object: nil)
        await pause.waitUntilPaused()
        let messageID = messages[0].objectID
        let background = stack.newBackgroundContext()
        try await background.perform {
            let message = try XCTUnwrap(background.existingObject(with: messageID) as? Message)
            message.internalDate = Date(timeIntervalSince1970: 100)
            try background.save()
        }
        await pause.release()
        await waitUntil { state.lastValidatedStoreSaveCount != nil }
        await state.taskManager.waitForCompletion(of: state.postSyncValidationTaskKey)
        NotificationCenter.default.post(name: .syncCompleted, object: nil)
        await waitUntilRecordedRangeCount(3, in: ranges)
        await waitUntil { state.visibleMessages.last?.objectID == messageID }
        XCTAssertEqual(state.visibleMessages.last?.objectID, messageID)
    }

    func testSyncDuringValidationDoesNotDropOwedRead() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 4)
        let ranges = RangeRecorder()
        let pause = RequestNumberPause(targetRequest: 3)
        let stack = self.stack!
        let loader: VirtualScrollState.MessagePageLoader = { id, range, conversationID, context in
            await ranges.record(range)
            let page = await VirtualScrollState.loadMessagePage(
                conversationId: id, range: range, conversationObjectID: conversationID, in: context
            )
            await pause.waitIfNeeded()
            return page
        }
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString, initialWindowPosition: .beginning,
            viewContext: viewContext, makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }
        await waitUntil { state.visibleMessages.count == messages.count }
        NotificationCenter.default.post(name: .syncCompleted, object: nil)
        await state.taskManager.waitForCompletion(of: state.postSyncValidationTaskKey)
        let background = stack.newBackgroundContext()
        let messageID = messages[0].objectID
        try await background.perform {
            let message = try XCTUnwrap(background.existingObject(with: messageID) as? Message)
            message.internalDate = Date(timeIntervalSince1970: 100)
            try background.save()
        }
        NotificationCenter.default.post(name: .syncCompleted, object: nil)
        await pause.waitUntilPaused()
        NotificationCenter.default.post(name: .syncCompleted, object: nil)
        await pause.release()
        await waitUntilRecordedRangeCount(4, in: ranges)
        await waitUntil { state.visibleMessages.last?.objectID == messageID }
        XCTAssertEqual(state.visibleMessages.last?.objectID, messageID)
    }

    func testPostSyncValidationRetriesOneTransientFetchFailure() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 5)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let requestCounter = InitialLoadAttemptCounter()
        let requestedRanges = RangeRecorder()
        let stack = self.stack!
        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            let requestNumber = await requestCounter.next()
            await requestedRanges.record(range)
            if requestNumber == 3 {
                return VirtualScrollMessagePage(
                    messageIDs: [],
                    totalCount: 5,
                    fetchErrorDescription: "Transient validation failure"
                )
            }
            return await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
        }
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        let expectedIDs = Array(messages.suffix(3)).map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == expectedIDs &&
                !state.isLoadingMore
        }

        NotificationCenter.default.post(name: .syncCompleted, object: nil)
        await waitUntilRecordedRangeCount(4, in: requestedRanges)

        let recordedRanges = await requestedRanges.snapshot()
        XCTAssertEqual(
            recordedRanges,
            [0..<0, 2..<5, 2..<5, 2..<5]
        )
        XCTAssertEqual(state.visibleMessages.map(\.objectID), expectedIDs)
        XCTAssertEqual(state.totalMessageCount, 5)
    }

    func testPostSyncValidationRevalidatesWindowChangedDuringValidation() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 6)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let pause = RequestNumberPause(targetRequest: 2)
        let requestedRanges = RangeRecorder()
        let stack = self.stack!
        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            await requestedRanges.record(range)
            let page = await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
            await pause.waitIfNeeded()
            return page
        }
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .beginning,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        await waitUntil {
            state.visibleMessages.map(\.objectID) ==
                Array(messages.prefix(3)).map(\.objectID)
        }

        NotificationCenter.default.post(name: .syncCompleted, object: nil)
        await pause.waitUntilPaused()

        state.markIndexVisible(3)
        await waitUntilRecordedRangeCount(4, in: requestedRanges)
        await waitUntil {
            state.visibleRangeStartIndex == 2 &&
                state.visibleMessages.map(\.objectID) ==
                    Array(messages[2..<6]).map(\.objectID)
        }
        await pause.release()
        await waitUntilRecordedRangeCount(5, in: requestedRanges)

        let recordedRanges = await requestedRanges.snapshot()
        XCTAssertEqual(
            recordedRanges,
            [0..<3, 0..<3, 2..<6, 3..<6, 2..<6]
        )
        XCTAssertEqual(state.visibleRangeStartIndex, 2)
        XCTAssertEqual(
            state.visibleMessages.map(\.objectID),
            Array(messages[2..<6]).map(\.objectID)
        )
        XCTAssertEqual(state.totalMessageCount, 6)
        XCTAssertFalse(state.isLoadingMore)
    }

    func testWindowLoadReclampsAfterDatasetShrinksWhilePageIsLoading() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 12)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let pause = MatchingRangePause(targetRange: 7..<12)
        let stack = self.stack!
        let loader: VirtualScrollState.MessagePageLoader = { conversationId, range, conversationObjectID, context in
            let page = await VirtualScrollState.loadMessagePage(
                conversationId: conversationId,
                range: range,
                conversationObjectID: conversationObjectID,
                in: context
            )
            await pause.waitIfNeeded(for: range)
            return page
        }
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .beginning,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() },
            pageLoader: loader
        )
        defer { state.cleanup() }

        await waitUntil {
            state.visibleMessages.map(\.objectID) ==
                Array(messages.prefix(3)).map(\.objectID)
        }

        state.markIndexVisible(8)
        await pause.waitUntilPaused()

        for message in messages.prefix(10) {
            viewContext.delete(message)
        }
        viewContext.processPendingChanges()
        try viewContext.save()
        await pause.release()

        let expectedIDs = Array(messages.suffix(2)).map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == expectedIDs &&
                state.visibleRangeStartIndex == 0 &&
                state.totalMessageCount == 2 &&
                state.isShowingLatestWindow &&
                !state.isLoadingMore
        }
    }

    func testLoadLatestWindowIfNeeded_refreshesWhenKnownTotalCountIsAhead() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 8)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 4,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        let initialIDs = Array(messages.suffix(4)).map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == initialIDs && !state.isLoadingMore
        }

        let newMessage = makeMessage(
            id: "virtual-scroll-persisted-latest",
            date: 8,
            conversation: conversation
        )
        try viewContext.save()

        await state.loadLatestWindowIfNeeded(knownTotalCount: 9)

        // The tail-abutting window keeps its accumulated rows and extends by
        // the inserted tail row instead of sliding forward.
        let expectedIDs = Array(messages.suffix(4)).map(\.objectID) + [newMessage.objectID]
        await waitUntil {
            state.visibleMessages.map(\.objectID) == expectedIDs &&
                state.totalMessageCount == 9 &&
                !state.isLoadingMore
        }
    }

    func testVisibleMessages_refreshWhenVisibleMessageReadStateChanges() async throws {
        let conversation = ConversationBuilder()
            .visible()
            .recentlyActive()
            .build(in: viewContext)
        let message = MessageBuilder()
            .withId("virtual-scroll-read-state")
            .withSubject("Unread message")
            .withDate(Date(timeIntervalSince1970: 1))
            .unread()
            .inConversation(conversation)
            .build(in: viewContext)

        try viewContext.save()

        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: VirtualScrollConfiguration(
                visibleItemCount: 1,
                bufferSize: 0,
                pageSize: 1,
                preloadThreshold: 1
            ),
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        await waitUntil {
            state.visibleMessages.count == 1 &&
                state.visibleMessages.first?.objectID == message.objectID &&
                state.visibleMessages.first?.isUnread == true &&
                !state.isLoadingMore
        }

        message.isUnread = false
        try viewContext.save()

        await waitUntil {
            state.visibleMessages.first?.isUnread == false
        }
    }

    func testVisibleMessages_refreshWhenVisibleAttachmentStateChanges() async throws {
        let conversation = ConversationBuilder()
            .visible()
            .recentlyActive()
            .build(in: viewContext)
        let message = MessageBuilder()
            .withId("virtual-scroll-attachment-state")
            .withSubject("Attachment message")
            .withDate(Date(timeIntervalSince1970: 1))
            .withAttachments()
            .inConversation(conversation)
            .build(in: viewContext)
        let attachment = AttachmentBuilder()
            .withId("virtual-scroll-attachment")
            .asPDF()
            .queued()
            .forMessage(message)
            .build(in: viewContext)

        try viewContext.save()

        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: VirtualScrollConfiguration(
                visibleItemCount: 1,
                bufferSize: 0,
                pageSize: 1,
                preloadThreshold: 1
            ),
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        await waitUntil {
            state.visibleMessages.count == 1 &&
                state.visibleMessages.first?.objectID == message.objectID &&
                state.visibleMessages.first?.attachments.first?.stateRaw == Attachment.State.queued.rawValue &&
                !state.isLoadingMore
        }

        attachment.stateRaw = Attachment.State.downloaded.rawValue
        attachment.localURL = "Attachments/virtual-scroll-attachment.pdf"
        try viewContext.save()

        await waitUntil {
            state.visibleMessages.first?.attachments.first?.stateRaw == Attachment.State.downloaded.rawValue &&
                state.visibleMessages.first?.attachments.first?.localURL == "Attachments/virtual-scroll-attachment.pdf"
        }
    }

    // Revert-check: attachment-change observation must invalidate the cached row,
    // and its new dimensions must change the bubble load/analysis signature.
    func testAttachmentDimensionsRefreshCachedRowAndRestoreLargeInlinePhoto() async throws {
        let conversation = ConversationBuilder().visible().recentlyActive().build(in: viewContext)
        let message = MessageBuilder().withId("inline-dimension-refresh").withAttachments()
            .withDate(Date(timeIntervalSince1970: 1)).inConversation(conversation).build(in: viewContext)
        let attachment = AttachmentBuilder().withId("inline-image").withFilename("image001.png")
            .withContentId("image001").asImage(width: 0, height: 0).withByteSize(50_000)
            .queued().forMessage(message).build(in: viewContext)
        try viewContext.save()
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: VirtualScrollConfiguration(visibleItemCount: 1, bufferSize: 0, pageSize: 1, preloadThreshold: 1),
            viewContext: viewContext, makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }
        await waitUntil { state.visibleMessages.count == 1 && !state.isLoadingMore }
        let oldRow = try XCTUnwrap(state.row(atAbsoluteIndex: 0))
        let oldSnapshot = try XCTUnwrap(oldRow.attachments.first).bubbleSnapshot
        let html = "<p>The application is ready.</p><p>Thanks,<o:p></o:p></p><p>Jane</p><p>Account Manager</p><p><img src='cid:image001'></p>"
        func analysis(_ snapshot: MessageBubbleAttachmentSnapshot) -> MessageBubbleHTMLAnalysis {
            MessageBubbleHTMLAnalysisBuilder.build(canonicalHTML: html, hasHTMLSourceHint: true,
                isForwardedEmail: false, isLikelyCalendarInvite: false, bodyText: nil,
                cleanedSnippet: nil, subject: nil, attachmentSnapshots: [snapshot])
        }
        XCTAssertTrue(analysis(oldSnapshot).nonDisplayableInlineContentIDs.contains("image001"))

        // Only dimensions change: no state/path update can accidentally drive the refresh.
        attachment.width = 1400
        attachment.height = 1000
        try viewContext.save()
        await waitUntil {
            state.row(atAbsoluteIndex: 0)?.attachments.first?.width == 1400 &&
                state.visibleMessages.first?.attachments.first?.height == 1000
        }
        let newRow = try XCTUnwrap(state.row(atAbsoluteIndex: 0))
        let newSnapshot = try XCTUnwrap(newRow.attachments.first).bubbleSnapshot
        XCTAssertNotEqual(oldRow.loadSignatureComponents, newRow.loadSignatureComponents)
        XCTAssertTrue(analysis(newSnapshot).nonDisplayableInlineContentIDs.isEmpty)
        XCTAssertEqual(newRow.displayableAttachments(using: analysis(newSnapshot), hidingInlineReferencedInHTML: false).count, 1)
    }

    func testVisibleMessages_refreshWhenOutboundDeliveryMarkerChanges() async throws {
        let optimisticID = UUID().uuidString
        let conversation = ConversationBuilder()
            .visible()
            .recentlyActive()
            .build(in: viewContext)
        let message = MessageBuilder()
            .withId(optimisticID)
            .withBody("Preserve this body")
            .withDate(Date(timeIntervalSince1970: 1))
            .fromMe()
            .inConversation(conversation)
            .build(in: viewContext)
        message.messageId = MimeBuilder.messageId(
            forOptimisticMessageID: optimisticID
        )
        try viewContext.save()

        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: VirtualScrollConfiguration(
                visibleItemCount: 1,
                bufferSize: 0,
                pageSize: 1,
                preloadThreshold: 1
            ),
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        await waitUntil {
            state.visibleMessages.first?.outboundSendDeliveryState == OutboundSendDeliveryState.none &&
                !state.isLoadingMore
        }

        let record = viewContext.insertTestObject(OutboundSendMutationRecord.self)
        record.id = optimisticID
        record.createdAt = Date()
        try viewContext.save()

        await waitUntil {
            state.visibleMessages.first?.outboundSendDeliveryState == .sending
        }

        record.remoteCommittedMessageId = OutboundSendRemoteState.inFlightMessageID
        try viewContext.save()

        await waitUntil {
            state.visibleMessages.first?.outboundSendDeliveryState == .sending
        }

        record.remoteCommittedMessageId = OutboundSendRemoteState.ambiguousMessageID
        try viewContext.save()

        await waitUntil {
            state.visibleMessages.first?.outboundSendDeliveryState == .deliveryUnknown
        }

        record.remoteCommittedMessageId = OutboundSendRemoteState.notSentMessageID
        try viewContext.save()

        await waitUntil {
            state.visibleMessages.first?.outboundSendDeliveryState == .notSent
        }
    }

    func testReloadedWindow_keepsPendingOptimisticMessageVisible() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 8)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 4,
            bufferSize: 3,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!
        let pendingMessage = try makePendingMessage(
            id: "virtual-scroll-pending-reload",
            date: Date(timeIntervalSince1970: 8),
            conversation: conversation
        )

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        let initialIDs = Array(messages.suffix(3)).map(\.objectID) + [pendingMessage.objectID]
        await waitUntil {
            state.visibleMessages.map(\.objectID) == initialIDs && !state.isLoadingMore
        }

        // Post-reveal scrolling: the view ends the initial-anchor hold once
        // the coordinator reveals the transcript.
        state.endInitialAnchorHold()
        state.markIndexVisible(2)

        let expectedIDs = messages.map(\.objectID) + [pendingMessage.objectID]
        await waitUntil {
            state.visibleMessages.map(\.objectID) == expectedIDs &&
                state.totalMessageCount == 9 &&
                !state.isLoadingMore
        }
    }

    func testPreloadPrevious_preservesPendingOptimisticMessageCount() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 8)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 0,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!
        let pendingMessage = try makePendingMessage(
            id: "virtual-scroll-pending-preload-previous",
            date: Date(timeIntervalSince1970: 8),
            conversation: conversation
        )

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        let initialIDs = Array(messages[6...7]).map(\.objectID) + [pendingMessage.objectID]
        await waitUntil {
            state.visibleMessages.map(\.objectID) == initialIDs &&
                state.totalMessageCount == 9 &&
                !state.isLoadingMore
        }

        // Post-reveal scrolling: the view ends the initial-anchor hold once
        // the coordinator reveals the transcript.
        state.endInitialAnchorHold()
        state.scrollPosition = 9
        state.markIndexVisible(6)

        let expectedIDs = Array(messages[3...7]).map(\.objectID) + [pendingMessage.objectID]
        await waitUntil {
            state.visibleMessages.map(\.objectID) == expectedIDs &&
                state.totalMessageCount == 9 &&
                !state.isLoadingMore
        }
    }

    // MARK: - Window cap

    func testConfigurationDefaultsAndClampForMaxWindowSize() {
        XCTAssertEqual(VirtualScrollConfiguration.default.maxWindowSize, 300, "default is max(200, pageSize·6)")

        let clamped = VirtualScrollConfiguration(
            visibleItemCount: 20,
            bufferSize: 10,
            pageSize: 50,
            preloadThreshold: 5,
            maxWindowSize: 10
        )
        // visible + 2·buffer + 2·page = 140: smaller caps cause
        // window-replace/preload ping-pong.
        XCTAssertEqual(clamped.maxWindowSize, 140)

        let small = VirtualScrollConfiguration(
            visibleItemCount: 4,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1,
            maxWindowSize: 12
        )
        XCTAssertEqual(small.maxWindowSize, 12, "requests at or above the viable minimum are honored")
    }

    func testMessageWindowBackTrim_capsAndPreservesRangeInvariant() throws {
        let (_, messages) = try makeConversationWithMessages(count: 15)
        let ids = messages.map(\.objectID)

        // Window extended upward past the cap: rows 3..<15 prepended with 0..<3.
        let window = MessageWindow(
            startIndex: 0,
            endIndex: 15,
            messageIDs: ids,
            isLoading: false
        )

        let trimmed = window.backTrimmed(to: 12)

        XCTAssertEqual(trimmed.startIndex, 0)
        XCTAssertEqual(trimmed.endIndex, 12)
        XCTAssertEqual(trimmed.messageIDs, Array(ids.prefix(12)), "back-trim drops the largest absolute indices")
        XCTAssertEqual(trimmed.endIndex - trimmed.startIndex, trimmed.messageIDs.count, "grouping/boundary math depends on this invariant")

        // Under the cap: untouched.
        let untouched = trimmed.backTrimmed(to: 12)
        XCTAssertEqual(untouched.messageIDs.count, 12)
        XCTAssertEqual(untouched.endIndex, 12)
    }

    func testMessageWindowFrontTrim_capsAndPreservesRangeInvariant() throws {
        let (_, messages) = try makeConversationWithMessages(count: 15)
        let ids = messages.map(\.objectID)

        // Window extended downward past the cap: rows 0..<12 appended with 12..<15.
        let window = MessageWindow(
            startIndex: 0,
            endIndex: 15,
            messageIDs: ids,
            isLoading: false
        )

        let trimmed = window.frontTrimmed(to: 12)

        XCTAssertEqual(trimmed.startIndex, 3)
        XCTAssertEqual(trimmed.endIndex, 15)
        XCTAssertEqual(trimmed.messageIDs, Array(ids.suffix(12)), "front-trim drops the smallest absolute indices")
        XCTAssertEqual(trimmed.endIndex - trimmed.startIndex, trimmed.messageIDs.count, "grouping/boundary math depends on this invariant")
    }

    func testUpwardScrollSweep_neverExceedsWindowCapAndRecovers() async throws {
        // Property-style sweep: whatever mix of window replacements and
        // preloads the scheduler produces, the published window never exceeds
        // the cap and index math stays consistent; afterwards the latest
        // window is recoverable. Deliberately tolerant of interleaving —
        // the deterministic trim arithmetic is pinned by the MessageWindow
        // unit test above.
        let (conversation, messages) = try makeConversationWithMessages(count: 40)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 4,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1,
            maxWindowSize: 12
        )
        let stack = self.stack!

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        let initialIDs = Array(messages.suffix(4)).map(\.objectID)
        await waitUntil {
            state.visibleMessages.map(\.objectID) == initialIDs && !state.isLoadingMore
        }

        // Post-reveal scrolling: the view ends the initial-anchor hold once
        // the coordinator reveals the transcript.
        state.endInitialAnchorHold()
        // Walk upward through the conversation in production-like steps.
        var position = 36
        while position >= 0 {
            state.markIndexVisible(position)
            try? await Task.sleep(nanoseconds: 40_000_000)

            XCTAssertLessThanOrEqual(
                state.visibleMessages.count,
                configuration.maxWindowSize,
                "window rows exceeded the cap at position \(position)"
            )
            if !state.visibleMessages.isEmpty {
                XCTAssertEqual(
                    state.absoluteIndex(forVisibleIndex: 0),
                    state.visibleRangeStartIndex,
                    "index math out of sync at position \(position)"
                )
                let lastVisible = state.visibleMessages.count - 1
                XCTAssertEqual(
                    state.absoluteIndex(forVisibleIndex: lastVisible),
                    state.visibleRangeStartIndex + lastVisible
                )
            }

            position -= 3
        }

        // Recovery: the latest window is reachable again after scrolling up.
        await state.loadLatestWindowIfNeeded()
        await waitUntil {
            state.isShowingLatestWindow &&
                state.visibleMessages.last?.objectID == messages.last?.objectID
        }
    }

    /// A programmatic inset shift (the keyboard show) holds row positions
    /// while it animates, then replays the latest one as an extension that
    /// keeps the rows above the reader.
    ///
    /// Revert-check: replaying with `updateVisibleMessages()` (a replace)
    /// instead of `extendsWindowOnOverlap: true` in
    /// `VirtualScrollState.replayHeldVisibleIndex` publishes 5..<10 and drops
    /// rows 2..<5 above the reader; those drops walked a far-up reader ~24
    /// messages forward under the in-flight shift.
    func testProgrammaticScrollHold_replaysHeldPositionAsExtension() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 12)
        // No edge preloads (threshold 0), so only updateVisibleMessages moves
        // the window.
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 0
        )
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .beginning,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        await waitUntil { !state.isLoadingMore && !state.visibleMessages.isEmpty }
        state.markIndexVisible(3)
        await waitUntil { !state.isLoadingMore && state.visibleRangeStartIndex == 2 }

        state.holdWindowForProgrammaticScroll(settlingIn: 60)
        state.markIndexVisible(6)
        XCTAssertFalse(state.isLoadingMore)
        XCTAssertEqual(state.heldVisibleIndex, 6)

        state.handleUserScrollInteractionBegan()
        await waitUntil {
            !state.isLoadingMore && state.visibleMessages.count == 8
        }

        XCTAssertEqual(state.visibleRangeStartIndex, 2)
        XCTAssertEqual(
            state.visibleMessages.map(\.objectID),
            Array(messages[2..<10]).map(\.objectID)
        )
    }

    /// Normal scrolling keeps the sliding replace: SwiftUI re-anchors it
    /// while the reader drags, and extending on every step grew windows to
    /// the cap and front-trimmed rows far above the reader, which displaced
    /// long-thread reading (simulator: 11 of 40 slow drags at the cap).
    ///
    /// Revert-check: defaulting `extendsWindowOnOverlap` to true in
    /// `VirtualScrollState.updateVisibleMessages` keeps rows 0..<2 here.
    func testMarkIndexVisible_withoutHold_slidesWindowAsBefore() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 10)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 0
        )
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .beginning,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        await waitUntil {
            state.visibleMessages.map(\.objectID) ==
                Array(messages.prefix(3)).map(\.objectID) && !state.isLoadingMore
        }

        state.markIndexVisible(3)
        await waitUntil { !state.isLoadingMore && state.visibleRangeStartIndex == 2 }

        XCTAssertEqual(
            state.visibleMessages.map(\.objectID),
            Array(messages[2..<7]).map(\.objectID)
        )
    }

    /// A viewport taller than the position's rows (the Mac's dense rows, an
    /// iPad): scrolling down, the position is the bottom edge, and the
    /// sliding replace kept only `bufferSize` rows above it, so rows still on
    /// screen left the `ForEach` (architecture review 2026-11,
    /// chat-transcript-ui#1). A replace keeps the realized rows running on
    /// from the position's rows.
    ///
    /// Revert-check: returning `positionRows` from
    /// `VirtualScrollWindowPolicy.requestedRows` (no realized span) publishes
    /// 13..<18 here and drops realized rows 10..<13.
    func testMarkIndexVisible_scrollingDownTallViewport_keepsRealizedRows() async throws {
        let (state, messages) = try await makeTallViewportState(window: 10..<15, scrollPosition: 11)
        defer { state.cleanup() }
        realizeEveryPublishedRow(of: state)

        state.markIndexVisible(14)
        await waitUntil { !state.isLoadingMore && state.visibleMessages.count == 8 }

        XCTAssertEqual(state.visibleRangeStartIndex, 10)
        XCTAssertEqual(
            state.visibleMessages.map(\.objectID),
            Array(messages[10..<18]).map(\.objectID)
        )
    }

    /// The rows beyond the realized ones that the window already holds are
    /// kept as slack, up to `bufferSize`: a window ending at the viewport's
    /// edge left a reader turning back no row there to appear and move it.
    ///
    /// Revert-check: dropping `bufferSize` from the widened start in
    /// `VirtualScrollWindowPolicy.requestedRows` publishes 10..<18 here.
    func testMarkIndexVisible_scrollingDownTallViewport_keepsSlackAboveRealizedRows() async throws {
        let (state, messages) = try await makeTallViewportState(window: 5..<16, scrollPosition: 11)
        defer { state.cleanup() }
        for row in ChatTranscriptIdentityPolicy.rows(for: state.visibleMessages) where (5...9).contains(row.index) {
            state.markRowRealized(row.id)
        }

        state.markIndexVisible(14)
        await waitUntil { !state.isLoadingMore && state.visibleRangeStartIndex != 5 }

        XCTAssertEqual(state.visibleRangeStartIndex, 9)
        XCTAssertEqual(
            state.visibleMessages.map(\.objectID),
            Array(messages[9..<18]).map(\.objectID)
        )
    }

    /// A 7-row viewport, taller than the 5 position rows, scrolled down row
    /// by row as the transcript reports it: each row entering at the bottom
    /// appears (`markIndexVisible`, then `markRowRealized`) as the row
    /// leaving at the top disappears. Every replace keeps the viewport and a
    /// row of slack above it, and the window slides at one width instead of
    /// growing.
    ///
    /// Revert-check: returning `positionRows` from
    /// `VirtualScrollWindowPolicy.requestedRows` publishes 16..<21 at the
    /// first replace and times out here; making `updateVisibleMessages`
    /// extend on every step (`extendsWindowOnOverlap` defaulting to true)
    /// keeps 7..<21 there.
    func testMarkIndexVisible_scrollingDownTallViewportRowByRow_slidesAtOneWidth() async throws {
        let (state, messages) = try await makeTallViewportState(window: 7..<18, scrollPosition: 14)
        defer { state.cleanup() }
        func rowID(_ absoluteIndex: Int) -> ChatMessageDisplayIdentity {
            .message(messages[absoluteIndex].objectID)
        }
        // Rows 8...14 on screen, the reader at the bottom edge.
        for index in 8...14 {
            state.markRowRealized(rowID(index))
        }

        var position = 14
        var replaceCount = 0
        for bottomEdge in 15...26 {
            state.markRowUnrealized(rowID(bottomEdge - 7))
            state.markIndexVisible(bottomEdge)
            state.markRowRealized(rowID(bottomEdge))
            guard bottomEdge - position > 2 else { continue }
            position = bottomEdge
            replaceCount += 1
            await waitUntil {
                !state.isLoadingMore && state.visibleRangeStartIndex == bottomEdge - 7
            }
            XCTAssertEqual(
                state.visibleMessages.map(\.objectID),
                Array(messages[(bottomEdge - 7)..<(bottomEdge + 4)]).map(\.objectID),
                "replace at row \(bottomEdge)"
            )
        }
        XCTAssertEqual(replaceCount, 4)
    }

    /// A row whose view left (`markRowUnrealized`, from its `onDisappear`) is
    /// not kept: the record is the view's current placement, so the window
    /// keeps sliding with the viewport instead of keeping every row scrolled
    /// past.
    ///
    /// Revert-check: removing `realizedRowIdentities.remove` from
    /// `VirtualScrollState.markRowUnrealized` publishes 10..<18 here.
    func testMarkIndexVisible_rowsThatLeftTheViewport_areNotKept() async throws {
        let (state, messages) = try await makeTallViewportState(window: 10..<15, scrollPosition: 11)
        defer { state.cleanup() }
        let rows = ChatTranscriptIdentityPolicy.rows(for: state.visibleMessages)
        realizeEveryPublishedRow(of: state)
        state.markRowUnrealized(rows[0].id)
        state.markRowUnrealized(rows[1].id)

        state.markIndexVisible(14)
        await waitUntil { !state.isLoadingMore && state.visibleRangeStartIndex != 10 }

        // Rows 12...14 are realized; row 11 is the slack above them.
        XCTAssertEqual(state.visibleRangeStartIndex, 11)
        XCTAssertEqual(
            state.visibleMessages.map(\.objectID),
            Array(messages[11..<18]).map(\.objectID)
        )
    }

    /// A realized row apart from the rows on screen (an `onDisappear` still
    /// to come after a jump, or one never delivered) is not kept, so one
    /// stale record cannot hold the window back from sliding past it.
    ///
    /// Revert-check: widening `VirtualScrollWindowPolicy.requestedRows` to
    /// the first and last realized rows instead of the run on from the
    /// position's rows publishes 5..<18 here.
    func testMarkIndexVisible_staleRealizedRowApartFromTheViewport_isNotKept() async throws {
        let (state, messages) = try await makeTallViewportState(window: 5..<16, scrollPosition: 11)
        defer { state.cleanup() }
        for row in ChatTranscriptIdentityPolicy.rows(for: state.visibleMessages)
        where row.index == 0 || (5...9).contains(row.index) {
            state.markRowRealized(row.id)
        }

        state.markIndexVisible(14)
        await waitUntil { !state.isLoadingMore && state.visibleRangeStartIndex != 5 }

        XCTAssertEqual(state.visibleRangeStartIndex, 9)
        XCTAssertEqual(
            state.visibleMessages.map(\.objectID),
            Array(messages[9..<18]).map(\.objectID)
        )
    }

    /// Scrolling up, the position is the top edge, and a viewport taller
    /// than the position's rows shows rows below them, which the replace
    /// dropped. They are kept, with a row of slack below them.
    ///
    /// Revert-check: returning `positionRows` from
    /// `VirtualScrollWindowPolicy.requestedRows` publishes 9..<14 here and
    /// drops realized rows 14..<18; dropping `bufferSize` from its widened
    /// end publishes 9..<18.
    func testMarkIndexVisible_scrollingUpTallViewport_keepsRealizedRows() async throws {
        let (state, messages) = try await makeTallViewportState(window: 10..<22, scrollPosition: 14)
        defer { state.cleanup() }
        for row in ChatTranscriptIdentityPolicy.rows(for: state.visibleMessages) where row.index < 8 {
            state.markRowRealized(row.id)
        }

        state.markIndexVisible(10)
        await waitUntil { !state.isLoadingMore && state.visibleRangeStartIndex == 9 }

        XCTAssertEqual(
            state.visibleMessages.map(\.objectID),
            Array(messages[9..<19]).map(\.objectID)
        )
    }

    /// An iPhone-height viewport: the realized rows lie inside the position's
    /// own rows, and the replace is the sliding replace it always was.
    func testMarkIndexVisible_realizedRowsInsidePositionRows_slidesWindowAsBefore() async throws {
        let (state, messages) = try await makeTallViewportState(window: 10..<15, scrollPosition: 11)
        defer { state.cleanup() }
        for row in ChatTranscriptIdentityPolicy.rows(for: state.visibleMessages) where row.index >= 3 {
            state.markRowRealized(row.id)
        }

        state.markIndexVisible(14)
        await waitUntil { !state.isLoadingMore && state.visibleRangeStartIndex == 13 }

        XCTAssertEqual(
            state.visibleMessages.map(\.objectID),
            Array(messages[13..<18]).map(\.objectID)
        )
    }

    /// At rest, every few rows of scroll reach the covered-window branch of
    /// `updateVisibleMessages` with rows equal to the published ones; an
    /// unconditional assignment republished them, the chat session forwarded
    /// the change, and every realized bubble re-evaluated its body.
    ///
    /// Revert-check: dropping the `rows != visibleMessages` guard in
    /// `VirtualScrollState.updateVisibleMessages` (assigning the resolved
    /// rows unconditionally) publishes once here.
    func testMarkIndexVisible_withinCoveredWindow_doesNotRepublishIdenticalRows() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 10)
        // No edge preloads (threshold 0), so only updateVisibleMessages moves
        // the window.
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 0
        )
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .beginning,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        await waitUntil { !state.isLoadingMore && !state.visibleMessages.isEmpty }
        state.markIndexVisible(3)
        await waitUntil { !state.isLoadingMore && state.visibleRangeStartIndex == 2 }

        // Position 6 requests 5..<10, which the dataset end clamps, so the
        // loaded window 5..<10 covers every later request down to the last
        // row.
        state.markIndexVisible(6)
        let expectedIDs = Array(messages[5..<10]).map(\.objectID)
        await waitUntil {
            !state.isLoadingMore && state.visibleMessages.map(\.objectID) == expectedIDs
        }

        var publishCount = 0
        let cancellable = state.$visibleMessages.dropFirst().sink { _ in
            publishCount += 1
        }
        defer { cancellable.cancel() }

        // Three rows past the ±2 dead zone, still inside the covered window.
        state.markIndexVisible(9)

        XCTAssertEqual(state.scrollPosition, 9)
        XCTAssertFalse(state.isLoadingMore)
        XCTAssertEqual(publishCount, 0)
        XCTAssertEqual(state.visibleMessages.map(\.objectID), expectedIDs)
    }

    /// A replay whose union would exceed the window cap trims only the
    /// overflow, on the side the reader is leaving, instead of collapsing to
    /// the requested range and dropping every row above it at once.
    ///
    /// Revert-check: replacing the overflow trim in
    /// `VirtualScrollState.updateVisibleMessages` with the plain requested
    /// range starts the window at 11 instead of 4.
    func testProgrammaticScrollHold_replayOverWindowCap_trimsOnlyOverflow() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 30)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 0,
            maxWindowSize: 12
        )
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .beginning,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        await waitUntil { !state.isLoadingMore && !state.visibleMessages.isEmpty }
        state.markIndexVisible(3)
        await waitUntil { !state.isLoadingMore && state.visibleRangeStartIndex == 2 }
        for (index, expectedEndIndex) in [(6, 10), (9, 13)] {
            state.holdWindowForProgrammaticScroll(settlingIn: 60)
            state.markIndexVisible(index)
            state.handleUserScrollInteractionBegan()
            await waitUntil {
                !state.isLoadingMore &&
                    state.visibleMessages.last?.objectID == messages[expectedEndIndex - 1].objectID
            }
        }
        XCTAssertEqual(state.visibleRangeStartIndex, 2)

        // Requested 11..<16; the union 2..<16 is two rows over the cap of 12.
        state.holdWindowForProgrammaticScroll(settlingIn: 60)
        state.markIndexVisible(12)
        state.handleUserScrollInteractionBegan()
        await waitUntil {
            !state.isLoadingMore && state.visibleMessages.last?.objectID == messages[15].objectID
        }

        XCTAssertEqual(state.visibleRangeStartIndex, 4)
        XCTAssertEqual(
            state.visibleMessages.map(\.objectID),
            Array(messages[4..<16]).map(\.objectID)
        )
    }

    /// A keyboard-hide shift can leave the reader at the window's top edge.
    /// Replaying that position at rest prepends rows above the viewport,
    /// which SwiftUI does not re-anchor, so the content moved a row or more;
    /// the replay waits for the reader's next scroll instead.
    ///
    /// Revert-check: removing the `!isUserScrolling` deferral from
    /// `VirtualScrollState.replayHeldVisibleIndex` extends the window to 4..<16
    /// at rest.
    func testProgrammaticScrollHold_leadingReplayAtRest_waitsForUserScroll() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 30)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 3,
            pageSize: 3,
            preloadThreshold: 0
        )
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .beginning,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        await waitUntil { !state.isLoadingMore && !state.visibleMessages.isEmpty }
        state.markIndexVisible(10)
        await waitUntil { !state.isLoadingMore && state.visibleRangeStartIndex == 7 }

        state.holdWindowForProgrammaticScroll(settlingIn: 0.05)
        state.markIndexVisible(7)
        await waitUntil { !state.isProgrammaticScrollHoldActive }
        XCTAssertEqual(state.deferredLeadingReplayIndex, 7)
        XCTAssertFalse(state.isLoadingMore)
        XCTAssertEqual(state.visibleRangeStartIndex, 7)

        state.handleUserScrollInteractionBegan()
        await waitUntil { !state.isLoadingMore && state.visibleRangeStartIndex == 4 }

        XCTAssertNil(state.deferredLeadingReplayIndex)
        XCTAssertEqual(
            state.visibleMessages.map(\.objectID),
            Array(messages[4..<16]).map(\.objectID)
        )
    }

    /// Row appearances near the stale position (inside the ±2 movement
    /// guard) load nothing, so they must not drop a deferred replay; one
    /// that moves the window supersedes it, and so does a new hold.
    ///
    /// Revert-check: clearing `deferredLeadingReplayIndex` above the ±2 guard
    /// in `VirtualScrollState.markIndexVisible` drops the replay at index 8;
    /// removing the clear in `holdWindowForProgrammaticScroll` keeps it at
    /// the end.
    func testDeferredLeadingReplay_survivesNearbyAppearanceAndClearsOnMoveOrNewHold() async throws {
        let (conversation, _) = try makeConversationWithMessages(count: 40)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 3,
            pageSize: 3,
            preloadThreshold: 0
        )
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .beginning,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        await waitUntil { !state.isLoadingMore && !state.visibleMessages.isEmpty }
        state.markIndexVisible(10)
        await waitUntil { !state.isLoadingMore && state.visibleRangeStartIndex == 7 }
        state.holdWindowForProgrammaticScroll(settlingIn: 0.05)
        state.markIndexVisible(7)
        await waitUntil { !state.isProgrammaticScrollHoldActive }
        XCTAssertEqual(state.deferredLeadingReplayIndex, 7)

        state.markIndexVisible(8)
        XCTAssertEqual(state.deferredLeadingReplayIndex, 7)

        state.markIndexVisible(14)
        XCTAssertNil(state.deferredLeadingReplayIndex)
        await waitUntil { !state.isLoadingMore && state.visibleRangeStartIndex == 11 }

        state.holdWindowForProgrammaticScroll(settlingIn: 0.05)
        state.markIndexVisible(11)
        await waitUntil { !state.isProgrammaticScrollHoldActive }
        XCTAssertEqual(state.deferredLeadingReplayIndex, 11)
        state.holdWindowForProgrammaticScroll(settlingIn: 60)
        XCTAssertNil(state.deferredLeadingReplayIndex)
    }

    /// A send can jump the window to the latest messages while a shift's
    /// hold is pending; the held historical position must not pull it back.
    ///
    /// Revert-check: dropping `window.contains(index: index)` from
    /// `VirtualScrollState.replayHeldVisibleIndex` reloads the old range.
    func testProgrammaticScrollHold_heldIndexOutsideReplacedWindow_isDropped() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 30)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 0
        )
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .beginning,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        await waitUntil { !state.isLoadingMore && !state.visibleMessages.isEmpty }
        state.holdWindowForProgrammaticScroll(settlingIn: 60)
        state.markIndexVisible(3)
        _ = await state.loadWindow(startIndex: 20, endIndex: 25)
        XCTAssertEqual(state.visibleRangeStartIndex, 20)

        state.handleUserScrollInteractionBegan()

        // A replay moves `scrollPosition` synchronously, before its window
        // load starts, so this is what proves the index was dropped.
        XCTAssertNotEqual(state.scrollPosition, 3)
        XCTAssertFalse(state.isLoadingMore)
        XCTAssertEqual(state.visibleRangeStartIndex, 20)
        XCTAssertEqual(
            state.visibleMessages.map(\.objectID),
            Array(messages[20..<25]).map(\.objectID)
        )
    }

    /// `resume()` reuses the state after `cleanup()`; a hold or deferred
    /// replay pending then must not keep swallowing or replaying positions.
    ///
    /// Revert-check: removing the `isProgrammaticScrollHoldActive = false`
    /// reset from `VirtualScrollState.cleanup` leaves the hold active.
    func testCleanup_clearsPendingProgrammaticScrollHold() async throws {
        let (conversation, _) = try makeConversationWithMessages(count: 10)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 0
        )
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .beginning,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        await waitUntil { !state.isLoadingMore && !state.visibleMessages.isEmpty }
        state.holdWindowForProgrammaticScroll(settlingIn: 60)
        state.markIndexVisible(3)
        state.deferredLeadingReplayIndex = 2

        state.cleanup()

        XCTAssertFalse(state.isProgrammaticScrollHoldActive)
        XCTAssertNil(state.heldVisibleIndex)
        XCTAssertNil(state.deferredLeadingReplayIndex)
    }

    /// A range disjoint from the window (a jump) still replaces it.
    func testMarkIndexVisible_rangeDisjointFromWindow_replacesWindow() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 20)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .beginning,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        await waitUntil {
            state.visibleMessages.map(\.objectID) ==
                Array(messages.prefix(3)).map(\.objectID) && !state.isLoadingMore
        }

        state.markIndexVisible(12)
        await waitUntil {
            !state.isLoadingMore && state.visibleRangeStartIndex == 11
        }

        XCTAssertEqual(
            Array(state.visibleMessages.prefix(5)).map(\.objectID),
            Array(messages[11..<16]).map(\.objectID)
        )
    }

    func testDownwardPreloadAfterBackTrim_neverExceedsWindowCap() async throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 40)
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 1,
            bufferSize: 0,
            pageSize: 3,
            preloadThreshold: 2,
            maxWindowSize: 7
        )
        let stack = self.stack!

        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .end,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { state.cleanup() }

        await waitUntil {
            state.visibleMessages.map(\.objectID) == [messages[39].objectID] && !state.isLoadingMore
        }

        // Post-reveal scrolling: the view ends the initial-anchor hold once
        // the coordinator reveals the transcript.
        state.endInitialAnchorHold()
        state.scrollPosition = 42
        state.markIndexVisible(39)
        await waitUntil {
            state.visibleRangeStartIndex == 36 &&
                state.visibleMessages.map(\.objectID) == Array(messages[36..<40]).map(\.objectID)
        }

        state.scrollPosition = 39
        state.markIndexVisible(36)
        await waitUntil {
            state.visibleRangeStartIndex == 33 &&
                state.visibleMessages.map(\.objectID) == Array(messages[33..<40]).map(\.objectID)
        }

        state.scrollPosition = 36
        state.markIndexVisible(33)
        await waitUntil {
            state.visibleRangeStartIndex == 30 &&
                state.visibleMessages.map(\.objectID) == Array(messages[30..<37]).map(\.objectID)
        }

        state.scrollPosition = 33
        state.markIndexVisible(36)
        await waitUntil {
            state.visibleRangeStartIndex == 33 &&
                state.visibleMessages.map(\.objectID) == Array(messages[33..<40]).map(\.objectID)
        }

        XCTAssertLessThanOrEqual(state.visibleMessages.count, configuration.maxWindowSize)
        XCTAssertEqual(state.visibleMessages.last?.objectID, messages.last?.objectID)
    }

    // MARK: - objectsDidChange relevance guard

    func testRelevanceGuard_conversationOnlyChanges_areIrrelevant() throws {
        let conversation = ConversationBuilder().visible().build(in: viewContext)
        try viewContext.save()

        let userInfo: [AnyHashable: Any] = [NSUpdatedObjectsKey: Set<NSManagedObject>([conversation])]
        XCTAssertFalse(VirtualScrollState.isRelevantChatContextChange(userInfo))
    }

    func testRelevanceGuard_messageAndAttachmentChanges_areRelevant() throws {
        let (conversation, messages) = try makeConversationWithMessages(count: 1)
        _ = conversation
        let message = messages[0]
        let attachment = AttachmentBuilder().forMessage(message).build(in: viewContext)
        try viewContext.save()

        XCTAssertTrue(VirtualScrollState.isRelevantChatContextChange(
            [NSInsertedObjectsKey: Set<NSManagedObject>([message])]
        ))
        XCTAssertTrue(VirtualScrollState.isRelevantChatContextChange(
            [NSUpdatedObjectsKey: Set<NSManagedObject>([attachment])]
        ))

        let outboundRecord = viewContext.insertTestObject(OutboundSendMutationRecord.self)
        outboundRecord.id = message.id
        outboundRecord.createdAt = Date()
        XCTAssertTrue(VirtualScrollState.isRelevantChatContextChange(
            [NSUpdatedObjectsKey: Set<NSManagedObject>([outboundRecord])]
        ))
    }

    /// A deleted Person is relevant: a duplicate merge deletes the loser a row reads
    /// (`VirtualScrollStatePersonChangeTests.testDuplicatePersonMerge_rowsShowTheSurvivorsName`).
    ///
    /// Revert-check: dropping `NSDeletedObjectsKey` from `personKeys` in
    /// `VirtualScrollState.isRelevantChatContextChange` fails the deleted assertion.
    func testRelevanceGuard_personChanges_relevantWhenUpdatedRefreshedOrDeleted() throws {
        let person = PersonBuilder().build(in: viewContext)
        try viewContext.save()

        XCTAssertTrue(VirtualScrollState.isRelevantChatContextChange(
            [NSRefreshedObjectsKey: Set<NSManagedObject>([person])]
        ))
        XCTAssertTrue(VirtualScrollState.isRelevantChatContextChange(
            [NSDeletedObjectsKey: Set<NSManagedObject>([person])]
        ))
        XCTAssertFalse(VirtualScrollState.isRelevantChatContextChange(
            [NSInsertedObjectsKey: Set<NSManagedObject>([person])]
        ))
        XCTAssertFalse(VirtualScrollState.isRelevantChatContextChange(nil))
    }

    private func makeConversationWithMessages(count: Int) throws -> (Conversation, [Message]) {
        let conversation = ConversationBuilder()
            .visible()
            .recentlyActive()
            .build(in: viewContext)

        var messages: [Message] = []
        for index in 0..<count {
            let message = makeMessage(
                id: "virtual-scroll-\(index)",
                date: TimeInterval(index),
                conversation: conversation
            )
            messages.append(message)
        }

        try viewContext.save()
        return (conversation, messages)
    }

    private func makeMessage(
        id: String,
        date: TimeInterval,
        conversation: Conversation
    ) -> Message {
        MessageBuilder()
            .withId(id)
            .withSubject(id)
            .withDate(Date(timeIntervalSince1970: date))
            .inConversation(conversation)
            .build(in: viewContext)
    }

    /// A loaded state over 30 messages with `window` published and the reader
    /// at `scrollPosition`, from a configuration whose position rows are 5
    /// wide (3 from the position down, a buffer of 1 each side) and which
    /// preloads nothing (threshold 0), so only `updateVisibleMessages` moves
    /// the window. No row is realized yet.
    private func makeTallViewportState(
        window: Range<Int>,
        scrollPosition: Int
    ) async throws -> (VirtualScrollState, [Message]) {
        let (conversation, messages) = try makeConversationWithMessages(count: 30)
        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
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
        await waitUntil { !state.isLoadingMore && state.initialLoadPhase == .loaded }

        let loaded = await state.loadWindow(startIndex: window.lowerBound, endIndex: window.upperBound)
        XCTAssertNotNil(loaded)
        XCTAssertEqual(state.visibleRangeStartIndex, window.lowerBound)
        XCTAssertEqual(
            state.visibleMessages.map(\.objectID),
            Array(messages[window]).map(\.objectID)
        )
        state.scrollPosition = scrollPosition
        return (state, messages)
    }

    /// Every published row's view appears, as each row's `onAppear` reports
    /// it (`ChatMessagesView`): a viewport tall enough to show the window.
    private func realizeEveryPublishedRow(of state: VirtualScrollState) {
        for row in ChatTranscriptIdentityPolicy.rows(for: state.visibleMessages) {
            state.markRowRealized(row.id)
        }
    }

    private func makeEndAnchoredState(conversation: Conversation) -> VirtualScrollState {
        let stack = self.stack!
        return VirtualScrollState(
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
    }

    /// The user's own reply as `createOptimisticMessage` saves it: a UUID ID,
    /// the deterministic RFC Message-ID that encodes it, and a permanent object
    /// ID before the save that announces it.
    private func makeOptimisticMessage(
        date: TimeInterval,
        conversation: Conversation
    ) throws -> Message {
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

    private func makeExcludedLabels() -> (draft: Label, spam: Label, trash: Label) {
        (
            draft: LabelBuilder().draft().build(in: viewContext),
            spam: LabelBuilder().spam().build(in: viewContext),
            trash: LabelBuilder().trash().build(in: viewContext)
        )
    }

    private func makePendingMessage(
        id: String,
        date: Date,
        conversation: Conversation
    ) throws -> Message {
        let message = MessageBuilder()
            .withId(id)
            .withSubject(id)
            .withDate(date)
            .inConversation(conversation)
            .build(in: viewContext)

        try viewContext.obtainPermanentIDs(for: [message])
        viewContext.processPendingChanges()
        return message
    }

    private func addMessageParticipant(person: Person, kind: ParticipantKind, to message: Message) {
        let participant = viewContext.insertTestObject(MessageParticipant.self)
        participant.id = UUID()
        participant.participantKind = kind
        participant.person = person
        participant.message = message
    }

    /// Polls `condition` until it holds or `timeout` elapses. The condition is
    /// checked before the deadline on every pass, so a main-thread stall longer
    /// than the timeout cannot fail a condition that came true during the stall.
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

    /// `waitUntil` with the condition evaluated on `context`'s queue. Checked
    /// before the deadline on every pass, for the same reason as `waitUntil(timeout:pollIntervalNanoseconds:file:line:condition:)`.
    private func waitUntilInContext(
        _ context: NSManagedObjectContext,
        timeout: TimeInterval = 2.0,
        pollIntervalNanoseconds: UInt64 = 20_000_000,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @escaping (NSManagedObjectContext) -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)

        while await !context.perform({ condition(context) }) {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for context condition", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
    }

    /// Polls until `expected` page loads have parked in `gates`. Checked before
    /// the deadline on every pass, for the same reason as `waitUntil(timeout:pollIntervalNanoseconds:file:line:condition:)`.
    private func waitUntilArrivedPageLoads(
        _ expected: Int,
        in gates: PageLoadGates,
        timeout: TimeInterval = 2.0,
        pollIntervalNanoseconds: UInt64 = 20_000_000,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let deadline = Date().addingTimeInterval(timeout)

        while await gates.arrivedCount() < expected {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for parked page loads", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
    }

    /// Polls until `recorder` holds `expectedCount` ranges. Checked before the
    /// deadline on every pass, for the same reason as `waitUntil(timeout:pollIntervalNanoseconds:file:line:condition:)`.
    private func waitUntilRecordedRangeCount(
        _ expectedCount: Int,
        in recorder: RangeRecorder,
        timeout: TimeInterval = 2.0,
        pollIntervalNanoseconds: UInt64 = 20_000_000,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let deadline = Date().addingTimeInterval(timeout)

        while await recorder.snapshot().count < expectedCount {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for recorded range count", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
    }
}

private actor PageLoadGates {
    private var arrivedCalls = 0
    private var openCalls: Set<Int> = []
    private var failingCalls: Set<Int> = []

    func arrive() -> Int {
        arrivedCalls += 1
        return arrivedCalls
    }

    func isOpen(_ call: Int) -> Bool { openCalls.contains(call) }
    func open(_ call: Int) { openCalls.insert(call) }
    func openFailing(_ call: Int) {
        failingCalls.insert(call)
        openCalls.insert(call)
    }
    func shouldFail(_ call: Int) -> Bool { failingCalls.contains(call) }
    func arrivedCount() -> Int { arrivedCalls }
}

private actor RangeRecorder {
    private var ranges: [Range<Int>] = []

    func record(_ range: Range<Int>) {
        ranges.append(range)
    }

    func snapshot() -> [Range<Int>] {
        ranges
    }
}

/// Hides the newest rows of a real store so that, once armed, the page load
/// following a metadata probe observes a higher total than the probe did —
/// the sync save that commits in the middle of one latest-window load.
private actor LatestWindowTailDriftGate {
    private let hiddenRowCount: Int
    private var isArmed = false
    private var hasDrifted = false

    init(hiddenTailRowCount: Int) {
        hiddenRowCount = hiddenTailRowCount
    }

    func arm() {
        isArmed = true
    }

    /// How many tail rows to hide from this load. The armed metadata probe
    /// (the only empty-range load) still sees the pre-drift dataset and is
    /// itself the drift point: every load after it sees the whole store.
    func hiddenTailRowCount(for range: Range<Int>) -> Int {
        guard !hasDrifted else { return 0 }
        if isArmed, range.isEmpty {
            hasDrifted = true
        }
        return hiddenRowCount
    }
}

private actor InitialLoadAttemptCounter {
    private var count = 0

    func next() -> Int {
        count += 1
        return count
    }

    func snapshot() -> Int {
        count
    }
}

private actor RequestNumberPause {
    private let targetRequest: Int
    private var requestCount = 0
    private var isPaused = false
    private var isReleased = false

    init(targetRequest: Int) {
        self.targetRequest = targetRequest
    }

    func waitIfNeeded() async {
        requestCount += 1
        guard requestCount == targetRequest else { return }

        isPaused = true
        while !isReleased && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func waitUntilPaused() async {
        while !isPaused {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func release() {
        isReleased = true
    }
}

private actor MatchingRangePause {
    private let targetRange: Range<Int>
    private var isPaused = false
    private var isReleased = false

    init(targetRange: Range<Int>) {
        self.targetRange = targetRange
    }

    func waitIfNeeded(for range: Range<Int>) async {
        guard range == targetRange, !isPaused else { return }

        isPaused = true
        while !isReleased && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func waitUntilPaused() async {
        while !isPaused {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func release() {
        isReleased = true
    }
}

private actor RequestSequencePause {
    private let targetRequests: [Int]
    private var requestCount = 0
    private var pausedStages = Set<Int>()
    private var releasedStages = Set<Int>()

    init(targetRequests: [Int]) {
        self.targetRequests = targetRequests
    }

    func waitIfNeeded() async {
        requestCount += 1
        guard let stage = targetRequests.firstIndex(of: requestCount) else {
            return
        }

        pausedStages.insert(stage)
        while !releasedStages.contains(stage) && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func waitUntilPaused(stage: Int) async {
        while !pausedStages.contains(stage) {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func release(stage: Int) {
        releasedStages.insert(stage)
    }
}

private actor FirstRequestPause {
    private var shouldPauseNextRequest = true
    private var isReleased = false

    func waitIfNeeded() async {
        guard shouldPauseNextRequest else { return }
        shouldPauseNextRequest = false

        while !isReleased && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    func release() {
        isReleased = true
    }
}
