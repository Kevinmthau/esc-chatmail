import XCTest
import CoreData
@testable import esc_chatmail

/// Tests for PendingActionsManager using in-memory Core Data stack.
///
/// Note: Full integration tests with PendingActionsManager require CoreDataStackProtocol
/// to be introduced. These tests focus on:
/// - Test infrastructure validation
/// - Core Data entity operations with builders
/// - Query logic validation
///
/// Fixtures, saves, and assertions go through a main-queue context from
/// `TestCoreDataStack.makeMainQueueViewContext()`, never
/// `testStack.viewContext`, which is private-queue. The test bodies use it
/// directly, so `@MainActor` on the class is what puts those accesses on-queue;
/// see that helper for what the private-queue shape races.
///
/// `PendingActionsManager` works on contexts from its own `CoreDataStack`, so
/// this moves only the fixtures and direct assertions.
/// `testTestCoreDataStack_createsValidContext` keeps `testStack.viewContext`
/// because it only checks the property.
///
/// HONEST SCOPE: no test here can reproduce that race on demand. With
/// `-com.apple.CoreData.ConcurrencyDebug 1` the old shape traps and this shape
/// runs clean.
@MainActor
final class PendingActionsManagerTests: XCTestCase {

    var testStack: TestCoreDataStack!
    var context: NSManagedObjectContext!

    override func setUp() {
        super.setUp()
        testStack = TestCoreDataStack()
        context = testStack.makeMainQueueViewContext()
    }

    override func tearDown() {
        context = nil
        testStack = nil
        super.tearDown()
    }

    private func saveViewContext() throws {
        guard context.hasChanges else { return }
        try context.save()
    }

    // MARK: - Test Infrastructure Tests

    func testTestCoreDataStack_createsValidContext() {
        XCTAssertNotNil(testStack.viewContext)
        XCTAssertNotNil(testStack.newBackgroundContext())
    }

    func testTestCoreDataStack_canSaveEntities() throws {
        // Create a pending action
        _ = PendingActionBuilder()
            .markAsRead()
            .forMessage("test-123")
            .pending()
            .build(in: context)

        // Save
        try saveViewContext()

        // Verify it can be fetched
        let request = PendingAction.fetchRequest()
        let results = try context.fetch(request)

        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.messageId, "test-123")
        XCTAssertEqual(results.first?.actionType, "markRead")
        XCTAssertEqual(results.first?.status, "pending")
    }

    func testTestCoreDataStack_isolatesBetweenInstances() throws {
        // Create entity in first stack
        let _ = PendingActionBuilder()
            .markAsRead()
            .forMessage("stack1-message")
            .build(in: context)
        try saveViewContext()

        // Create second stack
        let stack2 = TestCoreDataStack()

        // Verify second stack is empty
        let request = PendingAction.fetchRequest()
        let results = try stack2.makeMainQueueViewContext().fetch(request)

        XCTAssertEqual(results.count, 0, "Second stack should be isolated and empty")
    }

    // MARK: - PendingAction Builder Tests

    func testPendingActionBuilder_setsAllProperties() throws {
        let conversationId = UUID()

        let action = PendingActionBuilder()
            .withId(UUID())
            .archive()
            .forConversation(conversationId)
            .failed()
            .withRetryCount(3)
            .createdMinutesAgo(5)
            .build(in: context)

        XCTAssertEqual(action.actionType, "archive")
        XCTAssertEqual(action.conversationId, conversationId)
        XCTAssertEqual(action.status, "failed")
        XCTAssertEqual(action.retryCount, 3)
        XCTAssertNotNil(action.createdAt)
    }

    func testPendingActionBuilder_createsWithPayload() throws {
        let payload = ["messageIds": ["msg1", "msg2", "msg3"]]

        let action = PendingActionBuilder()
            .withActionType("archiveConversation")
            .withPayload(payload)
            .build(in: context)

        XCTAssertNotNil(action.payload)

        // Verify payload can be decoded
        if let payloadData = action.payload?.data(using: .utf8),
           let decoded = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any],
           let messageIds = decoded["messageIds"] as? [String] {
            XCTAssertEqual(messageIds, ["msg1", "msg2", "msg3"])
        } else {
            XCTFail("Failed to decode payload")
        }
    }

    func testPendingActionBuilder_conveniences() throws {
        let simple = PendingActionBuilder.simple(in: context)
        XCTAssertEqual(simple.actionType, "markRead")
        XCTAssertEqual(simple.status, "pending")

        let failed = PendingActionBuilder.failedAction(in: context)
        XCTAssertEqual(failed.status, "failed")
        XCTAssertEqual(failed.retryCount, 1)
    }

    // MARK: - Message Builder Tests

    func testMessageBuilder_setsAllProperties() throws {
        let message = MessageBuilder()
            .withId("msg-123")
            .withThreadId("thread-456")
            .withSubject("Test Subject")
            .withSender(email: "sender@example.com", name: "John Doe")
            .withSnippet("This is a snippet...")
            .withBody("Full body text")
            .unread()
            .fromMe()
            .asNewsletter()
            .withAttachments()
            .build(in: context)

        XCTAssertEqual(message.id, "msg-123")
        XCTAssertEqual(message.gmThreadId, "thread-456")
        XCTAssertEqual(message.subject, "Test Subject")
        XCTAssertEqual(message.senderEmail, "sender@example.com")
        XCTAssertEqual(message.senderName, "John Doe")
        XCTAssertEqual(message.snippet, "This is a snippet...")
        XCTAssertEqual(message.bodyText, "Full body text")
        XCTAssertTrue(message.isUnread)
        XCTAssertTrue(message.isFromMe)
        XCTAssertTrue(message.isNewsletter)
        XCTAssertTrue(message.hasAttachments)
    }

    func testMessageBuilder_dateHelpers() throws {
        let message = MessageBuilder()
            .daysAgo(7)
            .build(in: context)

        let sevenDaysAgo = Calendar.current.date(byAdding: .day, value: -7, to: Date())!
        let difference = abs(message.internalDate.timeIntervalSince(sevenDaysAgo))

        XCTAssertLessThan(difference, 60, "Date should be approximately 7 days ago")
    }

    // MARK: - Conversation Builder Tests

    func testConversationBuilder_setsAllProperties() throws {
        let conversation = ConversationBuilder()
            .withDisplayName("Test Group")
            .withParticipantHash("abc123")
            .withSnippet("Latest message preview")
            .visible()
            .setPinned()
            .setMuted()
            .withUnreadCount(5)
            .recentlyActive()
            .build(in: context)

        XCTAssertEqual(conversation.displayName, "Test Group")
        XCTAssertEqual(conversation.participantHash, "abc123")
        XCTAssertEqual(conversation.snippet, "Latest message preview")
        XCTAssertNil(conversation.archivedAt)
        XCTAssertTrue(conversation.pinned)
        XCTAssertTrue(conversation.muted)
        XCTAssertEqual(conversation.inboxUnreadCount, 5)
        XCTAssertNotNil(conversation.lastMessageDate)
    }

    func testConversationBuilder_archivedState() throws {
        let archived = ConversationBuilder()
            .archived()
            .build(in: context)

        XCTAssertNotNil(archived.archivedAt)
    }

    // MARK: - Query Pattern Tests

    func testFetchPendingActions_filtersByStatus() throws {
        // Create actions with different statuses
        let _ = PendingActionBuilder()
            .pending()
            .forMessage("msg-1")
            .build(in: context)

        let _ = PendingActionBuilder()
            .failed()
            .forMessage("msg-2")
            .build(in: context)

        let _ = PendingActionBuilder()
            .completed()
            .forMessage("msg-3")
            .build(in: context)

        try saveViewContext()

        // Fetch pending or failed (like PendingActionsManager does)
        let request = PendingAction.fetchRequest()
        request.predicate = NSPredicate(
            format: "status == %@ OR status == %@",
            "pending", "failed"
        )

        let results = try context.fetch(request)

        XCTAssertEqual(results.count, 2)
        XCTAssertTrue(results.allSatisfy { $0.status == "pending" || $0.status == "failed" })
    }

    func testFetchPendingActions_filtersRetryCount() throws {
        // Create action under retry limit
        let _ = PendingActionBuilder()
            .failed()
            .withRetryCount(2)
            .forMessage("msg-under")
            .build(in: context)

        // Create action at retry limit
        let _ = PendingActionBuilder()
            .failed()
            .withRetryCount(5)
            .forMessage("msg-at-limit")
            .build(in: context)

        // Create action over retry limit
        let _ = PendingActionBuilder()
            .failed()
            .withRetryCount(6)
            .forMessage("msg-over")
            .build(in: context)

        try saveViewContext()

        // Fetch with retry count filter (like PendingActionsManager with maxRetries = 5)
        let request = PendingAction.fetchRequest()
        request.predicate = NSPredicate(
            format: "(status == %@ OR (status == %@ AND retryCount < %d))",
            "pending", "failed", 5
        )

        let results = try context.fetch(request)

        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.messageId, "msg-under")
    }

    func testFetchPendingActions_sortsByCreatedAt() throws {
        // Create actions in non-chronological order
        let _ = PendingActionBuilder()
            .forMessage("msg-old")
            .createdMinutesAgo(60)
            .build(in: context)

        let _ = PendingActionBuilder()
            .forMessage("msg-new")
            .createdMinutesAgo(1)
            .build(in: context)

        let _ = PendingActionBuilder()
            .forMessage("msg-middle")
            .createdMinutesAgo(30)
            .build(in: context)

        try saveViewContext()

        // Fetch sorted by createdAt
        let request = PendingAction.fetchRequest()
        request.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: true)]

        let results = try context.fetch(request)

        XCTAssertEqual(results.count, 3)
        XCTAssertEqual(results[0].messageId, "msg-old")
        XCTAssertEqual(results[1].messageId, "msg-middle")
        XCTAssertEqual(results[2].messageId, "msg-new")
    }

    func testFetchPendingAction_byMessageIdAndType() throws {
        let _ = PendingActionBuilder()
            .markAsRead()
            .forMessage("target-msg")
            .pending()
            .build(in: context)

        let _ = PendingActionBuilder()
            .archive()
            .forMessage("target-msg")
            .pending()
            .build(in: context)

        let _ = PendingActionBuilder()
            .markAsRead()
            .forMessage("other-msg")
            .pending()
            .build(in: context)

        try saveViewContext()

        // Fetch specific action by message ID and type
        let request = PendingAction.fetchRequest()
        request.predicate = NSPredicate(
            format: "messageId == %@ AND actionType == %@ AND (status == %@ OR status == %@)",
            "target-msg", "markRead", "pending", "processing"
        )
        request.fetchLimit = 1

        let results = try context.fetch(request)

        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.messageId, "target-msg")
        XCTAssertEqual(results.first?.actionType, "markRead")
    }

    // MARK: - Async Test Helper Tests

    func testAsyncTestHelper_waitsForCompletion() throws {
        var completed = false

        try waitForAsync {
            try await Task.sleep(nanoseconds: 100_000_000) // 0.1 seconds
            completed = true
        }

        XCTAssertTrue(completed)
    }

    func testBackgroundContext_isolatesChanges() throws {
        // Create in view context
        let _ = PendingActionBuilder()
            .forMessage("view-context-msg")
            .build(in: context)

        // Don't save

        // Create background context and check
        let bgContext = testStack.newBackgroundContext()
        var bgCount = 0

        bgContext.performAndWait {
            let request = PendingAction.fetchRequest()
            bgCount = (try? bgContext.count(for: request)) ?? 0
        }

        XCTAssertEqual(bgCount, 0, "Unsaved changes should not be visible in background context")

        // Now save
        try saveViewContext()

        // Check again
        bgContext.performAndWait {
            let request = PendingAction.fetchRequest()
            bgCount = (try? bgContext.count(for: request)) ?? 0
        }

        XCTAssertEqual(bgCount, 1, "Saved changes should be visible after save")
    }

    // MARK: - Row fields read on the context's queue

    // Revert-check: the declared `PendingActionSnapshot?` stops compiling if
    // fetchNextPendingAction goes back to returning the managed object, and an
    // assertion fails if PendingActionSnapshot.init maps a field wrongly.
    //
    // HONEST SCOPE: without `-com.apple.CoreData.ConcurrencyDebug 1` this cannot
    // catch an off-queue read, which usually returns the right value. See the
    // next test for what the flag catches.
    func testFetchNextPendingAction_failedRow_snapshotsEveryField() async throws {
        let conversationID = UUID()
        let createdAt = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let action = PendingActionBuilder()
            .markAsUnread()
            .forMessage("snapshot-message")
            .forConversation(conversationID)
            .withPayload(#"{"messageIds":["snapshot-message"]}"#)
            .withStatus("failed")
            .withRetryCount(2)
            .createdAt(createdAt)
            .build(in: context)
        try saveViewContext()
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            actionExecutor: RecordingActionExecutor(),
            networkMonitor: AlwaysConnectedNetworkMonitor(),
            syncRunCoordinator: SyncRunCoordinator()
        )

        let snapshot: PendingActionSnapshot? = await manager.fetchNextPendingAction(
            context: testStack.persistentContainer.newBackgroundContext()
        )

        let fetched = try XCTUnwrap(snapshot)
        XCTAssertEqual(fetched.objectID, action.objectID)
        XCTAssertEqual(fetched.actionType, .markUnread)
        XCTAssertEqual(fetched.messageId, "snapshot-message")
        XCTAssertEqual(fetched.sourceConversationId, conversationID)
        XCTAssertEqual(fetched.payloadString, #"{"messageIds":["snapshot-message"]}"#)
        XCTAssertEqual(fetched.retryCount, 2)
        XCTAssertEqual(fetched.createdAt, createdAt)
    }

    // Revert-check: under `-com.apple.CoreData.ConcurrencyDebug 1` this traps in
    // processAction if the PendingActionSnapshot init moves out of
    // fetchNextPendingAction's `perform`, onto the manager's actor.
    //
    // HONEST SCOPE: without that flag the same revert passes here, so this only
    // pins that the fields still reach the executor.
    func testProcessAllPendingActions_passesRowFieldsToExecutor() async throws {
        let conversationID = UUID()
        _ = PendingActionBuilder()
            .markAsRead()
            .forMessage("executed-message")
            .forConversation(conversationID)
            .withPayload(#"{"messageIds":["payload-message"]}"#)
            .pending()
            .build(in: context)
        try saveViewContext()
        let executor = ExecutionFieldsRecordingActionExecutor()
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            actionExecutor: executor,
            networkMonitor: AlwaysConnectedNetworkMonitor(),
            syncRunCoordinator: SyncRunCoordinator()
        )

        await manager.processAllPendingActions()

        XCTAssertEqual(
            executor.executions,
            [
                ExecutionFieldsRecordingActionExecutor.Execution(
                    type: .markRead,
                    messageId: "executed-message",
                    sourceConversationId: conversationID,
                    payloadMessageIds: ["payload-message"]
                )
            ]
        )
    }

    // MARK: - Account transition isolation

    /// The enqueue `MessageActions` makes holds an account-work lease, and
    /// inside it a conversation's turn, so it never waits for the exclusive
    /// run: with a sync in flight, sync waits on that turn, and an enqueue
    /// parked behind sync is a hang. The row commits while sync holds the
    /// boundary, and the processing the enqueue schedules is what waits for
    /// the run. This replaces a test of the removed acquiring enqueue, which
    /// waited behind sync on purpose (architecture review 2026-11,
    /// concurrency-model#3).
    ///
    /// Revert-check: an `await syncRunCoordinator.waitUntilIdle()` in
    /// `PendingActionsManager.queueAction(_:within:)` keeps the enqueue from
    /// returning while the sync run is held; removing
    /// `scheduleProcessingAfterEnqueue()` from it leaves the row unexecuted
    /// once the run ends.
    func testStagedEnqueue_duringASyncRun_commitsAtOnceAndItsProcessingWaitsForTheRun() async throws {
        let coordinator = SyncRunCoordinator()
        guard let blockingRun = await coordinator.beginRun(kind: .foregroundIncremental) else {
            return XCTFail("Expected foreground sync to own the boundary")
        }
        let executor = RecordingActionExecutor()
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            actionExecutor: executor,
            networkMonitor: AlwaysConnectedNetworkMonitor(),
            syncRunCoordinator: coordinator
        )

        let enqueueReturned = expectation(description: "The enqueue returns while sync holds the boundary")
        let enqueue = Task {
            let result = await manager.queueStagedAction(type: .markRead, messageId: "during-sync")
            enqueueReturned.fulfill()
            return result
        }
        await fulfillment(of: [enqueueReturned], timeout: 2)

        XCTAssertEqual(try pendingActionCount(), 1, "The row is committed while sync holds the boundary")
        XCTAssertEqual(executor.executedMessageIds, [], "Processing waits for the sync run")

        await coordinator.endRun(blockingRun)
        let result = await enqueue.value
        await manager.waitUntilScheduledProcessingIsIdle()

        XCTAssertEqual(result, .queued)
        XCTAssertEqual(executor.executedMessageIds, ["during-sync"])
        XCTAssertEqual(try pendingActionCount(), 0)
    }

    /// An enqueue stamped for the old account must not write into the store
    /// the transition reset. `MessageActions` stamps its request and asks for
    /// its lease in one step, and the lease is refused both during the
    /// transition and, for a request stamped before it, after it. This
    /// replaces the removed acquiring enqueue's version, whose stamped
    /// request waited behind sync for the exclusive run.
    ///
    /// HONEST SCOPE: the refusal is `SyncRunCoordinator`'s
    /// (`acquireAccountWorkLease`'s generation check); the manager's `within:`
    /// witness has no generation of its own and relies on the lease.
    /// Revert-check: dropping `request.generation == accountGeneration` from
    /// `SyncRunCoordinator.acquireAccountWorkLease` queues the stale request's
    /// action.
    func testStagedEnqueueStampedBeforeAnAccountTransition_writesNothing() async throws {
        let coordinator = SyncRunCoordinator()
        guard let oldAccountRequest = await coordinator.makeAccountWorkRequest() else {
            return XCTFail("Expected an account-work request on an idle coordinator")
        }
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            networkMonitor: NeverConnectedNetworkMonitor(),
            syncRunCoordinator: coordinator
        )

        await coordinator.beginQuiescence()
        let duringTransition = await manager.queueStagedAction(type: .archive, messageId: "during-transition")
        await coordinator.endQuiescence()
        let afterTransition = await manager.queueStagedAction(
            type: .archive,
            messageId: "old-account-message",
            accountWorkRequest: oldAccountRequest
        )

        XCTAssertEqual(duringTransition, .leaseRefused)
        XCTAssertEqual(afterTransition, .leaseRefused)
        XCTAssertEqual(
            try pendingActionCount(),
            0,
            "A request stamped for the old account must not write into the reset store"
        )
    }

    /// The manager starts processing only for a caller that still owns its
    /// account-work run: a committed row it is told of after the lease ended
    /// stays queued, for the next processing to find, and starts nothing.
    ///
    /// Revert-check: removing the `isActiveRun` guard from
    /// `PendingActionsManager.queueAction(_:within:)`, or from
    /// `queueConversationAction(_:within:)`, schedules processing, which runs
    /// and removes both rows.
    func testCommittedActionsToldWithAReleasedLease_scheduleNoProcessing() async throws {
        let coordinator = SyncRunCoordinator()
        let executor = RecordingActionExecutor()
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            actionExecutor: executor,
            networkMonitor: AlwaysConnectedNetworkMonitor(),
            syncRunCoordinator: coordinator
        )
        guard let request = await coordinator.makeAccountWorkRequest(),
              let lease = await coordinator.acquireAccountWorkLease(kind: .pendingActions, for: request) else {
            return XCTFail("Expected an account-work lease on an idle coordinator")
        }
        let backgroundContext = testStack.newBackgroundContext()
        let (message, conversation) = try await backgroundContext.perform {
            let message = PendingActionEnqueue.stageMessageAction(
                type: .markRead,
                messageId: "told-after-release",
                createdAt: Date(),
                in: backgroundContext
            )
            let conversation = PendingActionEnqueue.stageConversationAction(
                type: .archiveConversation,
                sourceConversationId: UUID(),
                messageIds: ["conversation-told-after-release"],
                createdAt: Date(),
                in: backgroundContext
            )
            try backgroundContext.save()
            return (message, conversation)
        }
        await coordinator.endRun(lease)

        await manager.queueAction(message, within: lease)
        await manager.queueConversationAction(conversation, within: lease)
        await manager.waitUntilScheduledProcessingIsIdle()

        XCTAssertEqual(executor.executedMessageIds, [])
        XCTAssertEqual(try pendingActionCount(), 2, "The committed rows stay queued")
    }

    func testProcessingBlockedBehindSyncResumesAgainstCurrentStoreAfterAccountTransition() async throws {
        let coordinator = SyncRunCoordinator()
        let lifecycleProbe = PendingActionLifecycleProbe()
        guard let blockingRun = await coordinator.beginRun(kind: .foregroundIncremental) else {
            return XCTFail("Expected foreground sync to own the boundary")
        }
        let executor = RecordingActionExecutor()
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            actionExecutor: executor,
            networkMonitor: AlwaysConnectedNetworkMonitor(),
            syncRunCoordinator: coordinator,
            lifecycleHooks: PendingActionLifecycleHooks(
                scheduledProcessingDidWaitForRun: {
                    await lifecycleProbe.recordScheduledProcessingWait()
                },
                scheduledProcessingWillCreateInitialContext: {
                    await lifecycleProbe.recordScheduledProcessingContextCreation()
                }
            )
        )
        _ = PendingActionBuilder()
            .markAsRead()
            .forMessage("old-account-action")
            .pending()
            .build(in: context)
        try saveViewContext()

        let processingTask = Task {
            await manager.processAllPendingActions()
        }
        // Observe this exact scheduled scanner waiting. Initialization recovery
        // uses a different acquisition path and cannot satisfy this probe.
        await lifecycleProbe.waitUntilScheduledProcessingWaits()

        let transitionTask = Task {
            await coordinator.beginQuiescence()
        }
        var transitionStarted = false
        for _ in 0..<100 {
            if await coordinator.makeAccountWorkRequest() == nil {
                transitionStarted = true
                break
            }
            await Task.yield()
        }
        XCTAssertTrue(transitionStarted, "Expected account transition to close the boundary")

        await coordinator.endRun(blockingRun)
        await transitionTask.value

        // Replace the account-scoped rows while teardown owns the boundary,
        // then advance the probe's store generation. The scanner hook sits
        // immediately before its first context creation, so observing the new
        // generation proves no scanner context/fetch crossed the old boundary.
        let staleActions = try context.fetch(PendingAction.fetchRequest())
        staleActions.forEach(context.delete)
        _ = PendingActionBuilder()
            .markAsRead()
            .forMessage("current-account-action")
            .pending()
            .build(in: context)
        try saveViewContext()
        await lifecycleProbe.replaceStoreGeneration()

        await coordinator.endQuiescence()
        await processingTask.value

        XCTAssertEqual(executor.executedMessageIds, ["current-account-action"])
        let contextCreationGenerations = await lifecycleProbe.contextCreationGenerations
        XCTAssertEqual(
            contextCreationGenerations,
            [.replacement],
            "The scheduled scanner must create its first context only after store replacement"
        )
    }

    func testPendingActionCountRequestedBeforeAccountTransitionDoesNotReadReplacementStore() async throws {
        let coordinator = SyncRunCoordinator()
        guard let blockingRun = await coordinator.beginRun(kind: .foregroundIncremental),
              let oldAccountRequest = await coordinator.makeAccountWorkRequest() else {
            return XCTFail("Expected a foreground run and account-work request")
        }
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            networkMonitor: NeverConnectedNetworkMonitor(),
            syncRunCoordinator: coordinator
        )

        let countTask = Task {
            await manager.pendingActionCount(accountWorkRequest: oldAccountRequest)
        }
        await coordinator.waitUntilWorkIsWaiting()

        let transitionTask = Task { await coordinator.beginQuiescence() }
        await waitUntilAccountTransitionStarts(coordinator)
        await coordinator.endRun(blockingRun)
        await transitionTask.value

        _ = PendingActionBuilder()
            .markAsRead()
            .forMessage("replacement-account-action")
            .pending()
            .build(in: context)
        try saveViewContext()

        await coordinator.endQuiescence()

        let staleCount = await countTask.value

        XCTAssertEqual(
            staleCount,
            0,
            "A stale live query must not observe rows from the replacement account"
        )
    }

    /// The conversation list's banner re-reads abandoned actions after every
    /// sync, so the read must not queue behind a sync run.
    ///
    /// Revert-check: acquiring the exclusive run (`withPendingActionRun`) in
    /// `PendingActionsManager.fetchAbandonedActions(accountWorkRequest:)`
    /// parks the read until the sync ends and fails the first assertion.
    func testFetchAbandonedActionsDoesNotWaitBehindActiveSyncRun() async throws {
        let coordinator = SyncRunCoordinator()
        guard let syncRun = await coordinator.beginRun(kind: .foregroundIncremental) else {
            return XCTFail("Expected a foreground run")
        }
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            networkMonitor: NeverConnectedNetworkMonitor(),
            syncRunCoordinator: coordinator
        )
        _ = PendingActionBuilder()
            .withActionType("archiveConversation")
            .withPayload(["messageIds": ["m-1"]])
            .withStatus("abandoned")
            .build(in: context)
        try saveViewContext()
        let finished = LockedFlag()

        let fetchTask = Task {
            let actions = await manager.fetchAbandonedActions()
            finished.set()
            return actions
        }
        let deadline = Date().addingTimeInterval(5)
        while !finished.isSet, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertTrue(finished.isSet, "The read must not park behind the sync run")
        await coordinator.endRun(syncRun)
        let actions = await fetchTask.value
        XCTAssertEqual(actions.map(\.actionType), [.archiveConversation])
        let activeRunKind = await coordinator.activeRunKind()
        XCTAssertNil(activeRunKind, "The read's lease is released")
    }

    func testDismissAllRequestedBeforeAccountTransitionDoesNotDeleteReplacementAbandonedActions() async throws {
        let coordinator = SyncRunCoordinator()
        guard let blockingRun = await coordinator.beginRun(kind: .foregroundIncremental),
              let oldAccountRequest = await coordinator.makeAccountWorkRequest() else {
            return XCTFail("Expected a foreground run and account-work request")
        }
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            networkMonitor: NeverConnectedNetworkMonitor(),
            syncRunCoordinator: coordinator
        )

        let dismissTask = Task {
            await manager.dismissAllAbandonedActions(accountWorkRequest: oldAccountRequest)
        }
        await coordinator.waitUntilWorkIsWaiting()

        let transitionTask = Task { await coordinator.beginQuiescence() }
        await waitUntilAccountTransitionStarts(coordinator)
        await coordinator.endRun(blockingRun)
        await transitionTask.value

        _ = PendingActionBuilder()
            .archive()
            .forMessage("replacement-abandoned-action")
            .withStatus("abandoned")
            .build(in: context)
        try saveViewContext()

        await coordinator.endQuiescence()
        await dismissTask.value

        let actions = try context.fetch(PendingAction.fetchRequest())
        XCTAssertEqual(actions.map(\.messageId), ["replacement-abandoned-action"])
        XCTAssertEqual(actions.map(\.status), ["abandoned"])
    }

    private func pendingActionCount() throws -> Int {
        context.refreshAllObjects()
        return try context.count(for: PendingAction.fetchRequest())
    }

    /// Polls until `coordinator` stops issuing account-work requests (a transition
    /// has begun quiescing) or `timeout` elapses. The coordinator is checked
    /// before the deadline on every pass, so a stall longer than the timeout
    /// cannot fail a transition that started during the stall.
    private func waitUntilAccountTransitionStarts(
        _ coordinator: SyncRunCoordinator,
        timeout: TimeInterval = 2.0,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let deadline = Date().addingTimeInterval(timeout)

        while await coordinator.makeAccountWorkRequest() != nil {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for account transition", file: file, line: line)
                return
            }
            await Task.yield()
        }
    }

    // MARK: - Account-scoped API failures

    // Revert-check: fails if clearPendingTask(after:)'s `.authenticationError`
    // arm stops calling scheduleAuthenticationRetry(). The pre-branch code just
    // dropped the request, so nothing ever schedules a delay:
    // sleeper.waitUntilScheduled() never returns and a transient auth failure
    // strands the queue until an unrelated wake-up. `[30]` also pins the first
    // attempt at authenticationRetryBaseDelay rather than an escalated value.
    func testScheduledProcessing_authenticationErrorRetriesAfterBackoff() async throws {
        let sleeper = ControlledRetrySleeper()
        let executor = AccountScopedFailureOnceActionExecutor(error: .authenticationError)
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(
                persistentContainerForTesting: testStack.persistentContainer
            ),
            actionExecutor: executor,
            networkMonitor: AlwaysConnectedNetworkMonitor(),
            syncRunCoordinator: SyncRunCoordinator(),
            authenticationRetryBaseDelay: 30,
            authenticationRetryMaximumDelay: 120,
            authenticationRetrySleeper: { delay in
                await sleeper.sleep(for: delay)
            }
        )

        await manager.queueStagedAction(type: .markRead, messageId: "authentication-retry")
        await manager.waitUntilScheduledProcessingIsIdle()
        await sleeper.waitUntilScheduled()

        XCTAssertEqual(executor.executedMessageIds, ["authentication-retry"])
        let retryDelays = await sleeper.scheduledDelays
        XCTAssertEqual(retryDelays, [30])
        context.refreshAllObjects()
        let pendingAction = try XCTUnwrap(context.fetch(PendingAction.fetchRequest()).first)
        XCTAssertEqual(pendingAction.status, "pending")
        XCTAssertEqual(pendingAction.retryCount, 0)

        await sleeper.resume()

        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline, executor.executedMessageIds.count < 2 {
            await Task.yield()
        }
        await manager.waitUntilScheduledProcessingIsIdle()

        XCTAssertEqual(
            executor.executedMessageIds,
            ["authentication-retry", "authentication-retry"]
        )
        context.refreshAllObjects()
        XCTAssertTrue(try context.fetch(PendingAction.fetchRequest()).isEmpty)
    }

    // Revert-check: fails if the `isWaitingForCredentialRecovery` latch loses
    // either end — the assignment in clearPendingTask's `.credentialsRevoked`
    // arm or the `isWaitingForCredentialRecovery` line of `closedProcessingGate`,
    // which scheduleProcessing() asks first: the enqueue made during revocation immediately
    // rescans, so "queued-during-reauth" executes before recovery. It equally
    // fails if authenticationDidRecover() stops clearing the latch and
    // rescanning, since the queue then never drains.
    func testScheduledProcessing_credentialsRevokedWaitsForSuccessfulAuthentication() async throws {
        let executor = AccountScopedFailureOnceActionExecutor(error: .credentialsRevoked)
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(
                persistentContainerForTesting: testStack.persistentContainer
            ),
            actionExecutor: executor,
            networkMonitor: AlwaysConnectedNetworkMonitor(),
            syncRunCoordinator: SyncRunCoordinator()
        )

        await manager.queueStagedAction(type: .archive, messageId: "revoked-action")
        await manager.waitUntilScheduledProcessingIsIdle()
        await manager.queueStagedAction(type: .markRead, messageId: "queued-during-reauth")
        // Barrier: under a revert of the latch, the enqueue above schedules a
        // rescan task that would not have run yet by the time the assertion
        // executes — waiting for idle lets the illegal rescan actually land so
        // the assertion catches it (with the latch intact, no task exists and
        // this returns immediately).
        await manager.waitUntilScheduledProcessingIsIdle()

        XCTAssertEqual(
            executor.executedMessageIds,
            ["revoked-action"],
            "Enqueues must stay parked while credentials are revoked"
        )

        context.refreshAllObjects()
        let request = PendingAction.fetchRequest()
        request.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: true)]
        let actions = try context.fetch(request)
        XCTAssertEqual(actions.map(\.status), ["pending", "pending"])
        XCTAssertEqual(actions.map(\.retryCount), [0, 0])

        await manager.authenticationDidRecover()
        await manager.waitUntilScheduledProcessingIsIdle()

        XCTAssertEqual(
            executor.executedMessageIds,
            ["revoked-action", "revoked-action", "queued-during-reauth"]
        )
        context.refreshAllObjects()
        XCTAssertTrue(try context.fetch(PendingAction.fetchRequest()).isEmpty)
    }

    // Revert-check: fails if clearPendingTask's `.authenticationError` arm stops
    // scheduling the retry (waitUntilScheduled never returns), and equally if it
    // stops returning early — draining processingWasRequested there, the way
    // `.skipped`/`.completed` do via scheduleRequestedFollowUpIfNeeded(), lets
    // the enqueue that landed while the failed run was releasing bypass the 45s
    // gate with an immediate rescan (concurrent-auth-action runs before resume).
    func testScheduledProcessing_authenticationErrorDefersConcurrentEnqueueUntilBackoff() async throws {
        let coordinator = SyncRunCoordinator()
        let lifecycleProbe = PendingActionLifecycleProbe()
        let sleeper = ControlledRetrySleeper()
        let executor = AccountScopedFailureOnceActionExecutor(error: .authenticationError)
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(
                persistentContainerForTesting: testStack.persistentContainer
            ),
            actionExecutor: executor,
            networkMonitor: AlwaysConnectedNetworkMonitor(),
            syncRunCoordinator: coordinator,
            lifecycleHooks: PendingActionLifecycleHooks(
                scheduledProcessingDidReleaseRun: {
                    await lifecycleProbe.pauseAfterFirstScheduledProcessingRun()
                }
            ),
            authenticationRetryBaseDelay: 45,
            authenticationRetryMaximumDelay: 180,
            authenticationRetrySleeper: { delay in
                await sleeper.sleep(for: delay)
            }
        )

        await manager.queueStagedAction(type: .markRead, messageId: "first-auth-action")
        await lifecycleProbe.waitUntilFirstScheduledProcessingRunPauses()
        await manager.queueStagedAction(type: .archive, messageId: "concurrent-auth-action")
        await lifecycleProbe.resumeFirstScheduledProcessingRun()
        await manager.waitUntilScheduledProcessingIsIdle()
        await sleeper.waitUntilScheduled()

        XCTAssertEqual(executor.executedMessageIds, ["first-auth-action"])
        let retryDelays = await sleeper.scheduledDelays
        XCTAssertEqual(retryDelays, [45])

        await sleeper.resume()

        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline, executor.executedMessageIds.count < 3 {
            await Task.yield()
        }
        await manager.waitUntilScheduledProcessingIsIdle()

        XCTAssertEqual(
            executor.executedMessageIds,
            ["first-auth-action", "first-auth-action", "concurrent-auth-action"]
        )
        context.refreshAllObjects()
        XCTAssertTrue(try context.fetch(PendingAction.fetchRequest()).isEmpty)
    }

    // Revert-check: fails if currentOutcome(for:) drops its generation
    // comparison, or if authenticationDidRecover() stops bumping
    // retryStateGeneration. The run's now-stale `.credentialsRevoked` result
    // would re-latch isWaitingForCredentialRecovery after recovery already
    // released it, so the queue parks forever and the second execution the
    // deadline loop waits for never happens.
    func testCredentialRecoveryAfterRunReleaseCannotBeOverwrittenByStaleOutcome() async throws {
        let lifecycleProbe = PendingActionLifecycleProbe()
        let executor = AccountScopedFailureOnceActionExecutor(error: .credentialsRevoked)
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(
                persistentContainerForTesting: testStack.persistentContainer
            ),
            actionExecutor: executor,
            networkMonitor: AlwaysConnectedNetworkMonitor(),
            syncRunCoordinator: SyncRunCoordinator(),
            lifecycleHooks: PendingActionLifecycleHooks(
                scheduledProcessingDidReleaseRun: {
                    await lifecycleProbe.pauseAfterFirstScheduledProcessingRun()
                }
            )
        )

        await manager.queueStagedAction(type: .markRead, messageId: "recovered-after-release")
        await lifecycleProbe.waitUntilFirstScheduledProcessingRunPauses()

        // Reauthentication can finish after the inner coordinator run ends
        // but before its wrapper applies the revoked-credential outcome.
        await manager.authenticationDidRecover()
        await lifecycleProbe.resumeFirstScheduledProcessingRun()

        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline, executor.executedMessageIds.count < 2 {
            await Task.yield()
        }
        await manager.waitUntilScheduledProcessingIsIdle()

        XCTAssertEqual(
            executor.executedMessageIds,
            ["recovered-after-release", "recovered-after-release"]
        )
        context.refreshAllObjects()
        XCTAssertTrue(try context.fetch(PendingAction.fetchRequest()).isEmpty)
    }

    // Revert-check: fails if resetRetryStateForAccountTransition() stops bumping
    // retryStateGeneration, or if currentOutcome(for:) stops mapping a stale
    // `.quotaExhausted` to `.skipped`. The torn-down account's quota verdict
    // would then schedule a retry (scheduledDelays is no longer empty) that the
    // replacement account inherits as an unrelated hour-long backoff.
    func testAccountTransitionResetIgnoresStaleQuotaOutcomeAfterRunRelease() async throws {
        let lifecycleProbe = PendingActionLifecycleProbe()
        let retryRecorder = QuotaRetryScheduleRecorder()
        let executor = QuotaExhaustedActionExecutor()
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(
                persistentContainerForTesting: testStack.persistentContainer
            ),
            actionExecutor: executor,
            networkMonitor: AlwaysConnectedNetworkMonitor(),
            syncRunCoordinator: SyncRunCoordinator(),
            lifecycleHooks: PendingActionLifecycleHooks(
                scheduledProcessingDidReleaseRun: {
                    await lifecycleProbe.pauseAfterFirstScheduledProcessingRun()
                }
            ),
            quotaRetrySleeper: { delay in
                await retryRecorder.recordAndCancel(delay: delay)
            }
        )

        await manager.queueStagedAction(type: .markRead, messageId: "retired-quota-outcome")
        await lifecycleProbe.waitUntilFirstScheduledProcessingRunPauses()

        await manager.resetRetryStateForAccountTransition()
        await lifecycleProbe.resumeFirstScheduledProcessingRun()
        await manager.waitUntilScheduledProcessingIsIdle()
        await Task.yield()

        XCTAssertEqual(executor.executeCallCount, 1)
        let scheduledDelays = await retryRecorder.scheduledDelays
        XCTAssertTrue(scheduledDelays.isEmpty)
    }

    // Revert-check: fails if processAllPendingActionsWithOutcome() binds its
    // result to `generationBeforeRunAcquisition` instead of the
    // `generationForRun` captured after acquirePendingActionRunTask() returns.
    // The replacement account's own revoked verdict would be discarded as
    // stale, and the `.skipped` arm's scheduleRequestedFollowUpIfNeeded()
    // rescans and drains the queue instead of parking it for reauthentication.
    func testRunWaitingAcrossAccountTransitionBindsFailureToReplacementGeneration() async throws {
        let coordinator = SyncRunCoordinator()
        let lifecycleProbe = PendingActionLifecycleProbe()
        let executor = AccountScopedFailureOnceActionExecutor(error: .credentialsRevoked)
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(
                persistentContainerForTesting: testStack.persistentContainer
            ),
            actionExecutor: executor,
            networkMonitor: AlwaysConnectedNetworkMonitor(),
            syncRunCoordinator: coordinator,
            lifecycleHooks: PendingActionLifecycleHooks(
                scheduledProcessingDidWaitForRun: {
                    await lifecycleProbe.recordScheduledProcessingWait()
                }
            )
        )
        _ = PendingActionBuilder()
            .markAsRead()
            .forMessage("replacement-generation-action")
            .pending()
            .build(in: context)
        try saveViewContext()

        await coordinator.beginQuiescence()
        let processingTask = Task {
            await manager.processAllPendingActions()
        }
        await lifecycleProbe.waitUntilScheduledProcessingWaits()

        await manager.resetRetryStateForAccountTransition()
        await manager.authenticationDidRecover()
        await coordinator.endQuiescence()
        await processingTask.value
        await manager.waitUntilScheduledProcessingIsIdle()

        XCTAssertEqual(
            executor.executedMessageIds,
            ["replacement-generation-action"],
            "The replacement account's revoked verdict must gate the first run instead of being discarded as stale"
        )
        context.refreshAllObjects()
        let actions = try context.fetch(PendingAction.fetchRequest())
        XCTAssertEqual(actions.count, 1)
        XCTAssertEqual(actions.first?.status, "pending")
    }

    // Revert-check: fails if authenticationDidRecover() drops the
    // `hasUnconsumedTransitionReset` branch and always bumps
    // retryStateGeneration. AuthSession publishes after quiescence ends, so the
    // bump lands on a run the replacement account already admitted; its revoked
    // verdict is then discarded as stale and the `.skipped` follow-up rescans,
    // executing the action a second time and emptying the queue.
    func testAuthenticationPublicationDoesNotInvalidateReplacementRunAfterReset() async throws {
        let coordinator = SyncRunCoordinator()
        let lifecycleProbe = PendingActionLifecycleProbe()
        let executor = SuspendedAccountScopedFailureOnceActionExecutor(
            error: .credentialsRevoked
        )
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(
                persistentContainerForTesting: testStack.persistentContainer
            ),
            actionExecutor: executor,
            networkMonitor: AlwaysConnectedNetworkMonitor(),
            syncRunCoordinator: coordinator,
            lifecycleHooks: PendingActionLifecycleHooks(
                scheduledProcessingDidWaitForRun: {
                    await lifecycleProbe.recordScheduledProcessingWait()
                }
            )
        )
        _ = PendingActionBuilder()
            .markAsRead()
            .forMessage("replacement-run-during-publication")
            .pending()
            .build(in: context)
        try saveViewContext()

        await coordinator.beginQuiescence()
        let processingTask = Task {
            await manager.processAllPendingActions()
        }
        await lifecycleProbe.waitUntilScheduledProcessingWaits()

        await manager.resetRetryStateForAccountTransition()
        await coordinator.endQuiescence()
        await executor.waitUntilFirstExecutionStarts()

        // AuthSession publishes after releasing quiescence. This recovery must
        // consume the transition reset without making the already-admitted
        // replacement run's verdict look stale.
        await manager.authenticationDidRecover()
        await executor.resumeFirstExecution()
        await processingTask.value
        await manager.waitUntilScheduledProcessingIsIdle()

        let executedMessageIDs = await executor.executedMessageIDs
        XCTAssertEqual(executedMessageIDs, ["replacement-run-during-publication"])
        context.refreshAllObjects()
        let actions = try context.fetch(PendingAction.fetchRequest())
        XCTAssertEqual(actions.count, 1)
        XCTAssertEqual(actions.first?.status, "pending")
    }

    // Revert-check: fails if clearLocalModifications stops subtracting the live
    // queue (its `status IN {pending, processing, failed}` fetch and the
    // executedTargetMessageIDs intersection) from the completed action's
    // targets. The succeeding markUnread would clear localModifiedAt for a
    // message whose newer markRead is still queued, so the next sync overwrites
    // an optimistic state the server has not been told about yet.
    func testSuccessfulOlderActionKeepsMarkerForNewerPendingAction() async throws {
        let markerDate = Date().addingTimeInterval(-180)
        let message = MessageBuilder()
            .withId("overlapping-message")
            .build(in: context)
        message.localModifiedAt = markerDate

        _ = PendingActionBuilder()
            .markAsUnread()
            .forMessage("overlapping-message")
            .pending()
            .createdAt(markerDate.addingTimeInterval(60))
            .build(in: context)
        _ = PendingActionBuilder()
            .markAsRead()
            .forMessage("overlapping-message")
            .pending()
            .createdAt(markerDate.addingTimeInterval(120))
            .build(in: context)
        try saveViewContext()

        let executor = SuccessThenAuthenticationFailureActionExecutor()
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(
                persistentContainerForTesting: testStack.persistentContainer
            ),
            actionExecutor: executor,
            networkMonitor: AlwaysConnectedNetworkMonitor(),
            syncRunCoordinator: SyncRunCoordinator(),
            authenticationRetrySleeper: { _ in false }
        )

        await manager.processAllPendingActions()

        context.refreshAllObjects()
        XCTAssertEqual(message.localModifiedAt, markerDate)
        let remainingActions = try context.fetch(PendingAction.fetchRequest())
        XCTAssertEqual(remainingActions.count, 1)
        XCTAssertEqual(remainingActions.first?.actionType, "markRead")
        XCTAssertEqual(remainingActions.first?.status, "pending")
        XCTAssertEqual(remainingActions.first?.retryCount, 0)
    }

    // Revert-check: fails if clearLocalModifications drops either half of its
    // guard — the live-action intersection restricted to
    // `status IN {pending, processing, failed}` (completed/abandoned rows must
    // NOT protect, pinned by the `completedDoesNotProtect` and
    // `abandonedDoesNotProtect` assertions), or the
    // `localModifiedAt != nil AND localModifiedAt <= completedActionCreatedAt`
    // predicate that leaves a newer optimistic mutation's marker alone.
    func testClearLocalModificationsProtectsLiveOverlapsAndNewerMutation() async throws {
        let completedActionDate = Date().addingTimeInterval(-60)
        let olderMarkerDate = completedActionDate.addingTimeInterval(-60)
        let newerMarkerDate = completedActionDate.addingTimeInterval(30)

        let directlyProtected = MessageBuilder()
            .withId("directly-protected")
            .build(in: context)
        directlyProtected.localModifiedAt = olderMarkerDate
        let payloadProtected = MessageBuilder()
            .withId("payload-protected")
            .build(in: context)
        payloadProtected.localModifiedAt = olderMarkerDate
        let clearable = MessageBuilder()
            .withId("clearable")
            .build(in: context)
        clearable.localModifiedAt = olderMarkerDate
        let newerMutation = MessageBuilder()
            .withId("newer-mutation")
            .build(in: context)
        newerMutation.localModifiedAt = newerMarkerDate
        let processingProtected = MessageBuilder()
            .withId("processing-protected")
            .build(in: context)
        processingProtected.localModifiedAt = olderMarkerDate
        let completedDoesNotProtect = MessageBuilder()
            .withId("completed-does-not-protect")
            .build(in: context)
        completedDoesNotProtect.localModifiedAt = olderMarkerDate
        let abandonedDoesNotProtect = MessageBuilder()
            .withId("abandoned-does-not-protect")
            .build(in: context)
        abandonedDoesNotProtect.localModifiedAt = olderMarkerDate

        _ = PendingActionBuilder()
            .archive()
            .forMessage("directly-protected")
            .failed()
            .build(in: context)
        _ = PendingActionBuilder()
            .withActionType("archiveConversation")
            .forConversation(UUID())
            .withPayload(["messageIds": ["payload-protected"]])
            .pending()
            .build(in: context)
        _ = PendingActionBuilder()
            .archive()
            .forMessage("processing-protected")
            .withStatus("processing")
            .build(in: context)
        _ = PendingActionBuilder()
            .archive()
            .forMessage("completed-does-not-protect")
            .completed()
            .build(in: context)
        _ = PendingActionBuilder()
            .archive()
            .forMessage("abandoned-does-not-protect")
            .withStatus("abandoned")
            .build(in: context)
        try saveViewContext()

        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(
                persistentContainerForTesting: testStack.persistentContainer
            ),
            actionExecutor: RecordingActionExecutor(),
            networkMonitor: AlwaysConnectedNetworkMonitor(),
            syncRunCoordinator: SyncRunCoordinator()
        )
        await manager.clearLocalModifications(
            actionType: .archiveConversation,
            messageId: "directly-protected",
            payload: PendingActionPayload(messageIds: [
                "directly-protected",
                "payload-protected",
                "processing-protected",
                "completed-does-not-protect",
                "abandoned-does-not-protect",
                "clearable",
                "newer-mutation"
            ]),
            completedActionCreatedAt: completedActionDate
        )

        context.refreshAllObjects()
        XCTAssertEqual(directlyProtected.localModifiedAt, olderMarkerDate)
        XCTAssertEqual(payloadProtected.localModifiedAt, olderMarkerDate)
        XCTAssertEqual(processingProtected.localModifiedAt, olderMarkerDate)
        XCTAssertNil(completedDoesNotProtect.localModifiedAt)
        XCTAssertNil(abandonedDoesNotProtect.localModifiedAt)
        XCTAssertNil(clearable.localModifiedAt)
        XCTAssertEqual(newerMutation.localModifiedAt, newerMarkerDate)
    }

    // Revert-check: fails if executedTargetMessageIDs' `.markRead` case stops
    // preferring payload messageIds over the row's messageId (e.g. returns
    // their union). ActionExecutor batch-modifies the payload ids and returns
    // without ever touching messageId, so clearing the direct target's marker
    // would retire a local modification that was never actually synced.
    func testClearLocalModificationsMirrorsExecutorPayloadPrecedence() async throws {
        let markerDate = Date().addingTimeInterval(-120)
        let completedActionDate = markerDate.addingTimeInterval(60)
        let directMessage = MessageBuilder().withId("unused-direct-target").build(in: context)
        directMessage.localModifiedAt = markerDate
        let payloadMessage = MessageBuilder().withId("executed-payload-target").build(in: context)
        payloadMessage.localModifiedAt = markerDate
        try saveViewContext()

        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(
                persistentContainerForTesting: testStack.persistentContainer
            ),
            actionExecutor: RecordingActionExecutor(),
            networkMonitor: AlwaysConnectedNetworkMonitor(),
            syncRunCoordinator: SyncRunCoordinator()
        )

        await manager.clearLocalModifications(
            actionType: .markRead,
            messageId: "unused-direct-target",
            payload: PendingActionPayload(messageIds: ["executed-payload-target"]),
            completedActionCreatedAt: completedActionDate
        )

        context.refreshAllObjects()
        XCTAssertEqual(directMessage.localModifiedAt, markerDate)
        XCTAssertNil(payloadMessage.localModifiedAt)
    }

    // Revert-check: fails if clearLocalModifications stops setting
    // `markerContext.mergePolicy = NSMergeByPropertyStoreTrumpMergePolicy` —
    // CoreDataStack's default is object-trump, so the nil staged before the
    // interleaved write would clobber a newer optimistic marker committed
    // between the staging fetch and this save.
    // HONEST SCOPE: reproducing the interleaving needs the
    // localModificationClearDidStageChanges hook, whose removal is a compile
    // failure rather than a test failure.
    func testClearLocalModificationsDoesNotOverwriteConcurrentNewerMarker() async throws {
        let lifecycleProbe = PendingActionLifecycleProbe()
        let markerDate = Date().addingTimeInterval(-120)
        let completedActionDate = markerDate.addingTimeInterval(60)
        let newerMarkerDate = completedActionDate.addingTimeInterval(30)
        let message = MessageBuilder().withId("concurrent-newer-marker").build(in: context)
        message.localModifiedAt = markerDate
        try saveViewContext()

        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(
                persistentContainerForTesting: testStack.persistentContainer
            ),
            actionExecutor: RecordingActionExecutor(),
            networkMonitor: AlwaysConnectedNetworkMonitor(),
            syncRunCoordinator: SyncRunCoordinator(),
            lifecycleHooks: PendingActionLifecycleHooks(
                localModificationClearDidStageChanges: {
                    await lifecycleProbe.pauseAfterLocalModificationClearStagesChanges()
                }
            )
        )

        let clearTask = Task {
            await manager.clearLocalModifications(
                actionType: .archive,
                messageId: "concurrent-newer-marker",
                payload: nil,
                completedActionCreatedAt: completedActionDate
            )
        }
        await lifecycleProbe.waitUntilLocalModificationClearStagesChanges()

        message.localModifiedAt = newerMarkerDate
        try saveViewContext()
        await lifecycleProbe.resumeLocalModificationClear()
        await clearTask.value

        context.refreshAllObjects()
        XCTAssertEqual(message.localModifiedAt, newerMarkerDate)
    }

    /// Quota exhaustion is account-scoped: it must stop the processing run
    /// with the failing action requeued untouched, instead of abandoning it
    /// and burning every remaining action's retry budget on doomed requests.
    func testProcessAllPendingActions_quotaExhaustionStopsRunWithoutVerdicts() async throws {
        let executor = QuotaExhaustedActionExecutor()
        let retryRecorder = QuotaRetryScheduleRecorder()
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            actionExecutor: executor,
            networkMonitor: AlwaysConnectedNetworkMonitor(),
            syncRunCoordinator: SyncRunCoordinator(),
            quotaRetrySleeper: { delay in
                await retryRecorder.recordAndCancel(delay: delay)
            }
        )

        _ = PendingActionBuilder().markAsRead().forMessage("m1").pending().createdMinutesAgo(2).build(in: context)
        _ = PendingActionBuilder().markAsRead().forMessage("m2").pending().createdMinutesAgo(1).build(in: context)
        try saveViewContext()

        await manager.processAllPendingActions()
        await retryRecorder.waitUntilScheduled()

        XCTAssertEqual(
            executor.executeCallCount, 1,
            "Quota exhaustion must stop the run - remaining actions would fail identically"
        )
        let scheduledDelays = await retryRecorder.scheduledDelays
        XCTAssertEqual(scheduledDelays, [15 * 60])

        context.refreshAllObjects()
        let request = PendingAction.fetchRequest()
        request.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: true)]
        let actions = try context.fetch(request)
        XCTAssertEqual(actions.map(\.status), ["pending", "pending"], "Quota exhaustion is not a verdict on the actions")
        XCTAssertEqual(actions.map(\.retryCount), [0, 0], "Quota exhaustion must not burn retry budget toward abandonment")
    }

    // MARK: - Transient failures: one unit per run, the wait out of the run

    // Revert-check: fails if `PendingActionsManager.processAction` goes back to
    // sleeping inside the run and continuing: the head would spend several
    // units in one run and the second row would run behind it.
    func testProcessAllPendingActions_serverErrorSpendsOneUnitAndEndsTheRun() async throws {
        let executor = TransientFailureActionExecutor(error: APIError.serverError(503))
        let recorder = TransientRetryRecorder()
        let coordinator = SyncRunCoordinator()
        let manager = makeTransientManager(executor: executor, coordinator: coordinator, recorder: recorder)
        _ = PendingActionBuilder().markAsRead().forMessage("head").pending().createdMinutesAgo(2).build(in: context)
        _ = PendingActionBuilder().markAsUnread().forMessage("head").pending().createdMinutesAgo(1).build(in: context)
        try saveViewContext()

        await manager.processAllPendingActions()
        try await recorder.waitUntilScheduled(count: 1)

        XCTAssertEqual(executor.executedMessageIds, ["head"], "One attempt per run; the row behind waits")
        // The manager's first-use recovery task takes the boundary briefly
        // too, so ask until it is free rather than once.
        let deadline = Date().addingTimeInterval(2)
        var boundaryHeld = await coordinator.isBoundaryHeld()
        while boundaryHeld, Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
            boundaryHeld = await coordinator.isBoundaryHeld()
        }
        XCTAssertFalse(boundaryHeld, "The wait is out of the run, so sync can take the boundary")
        let delays = await recorder.scheduledDelays
        XCTAssertEqual(delays, [PendingActionsManager.defaultTransientRetryBaseDelay])
        context.refreshAllObjects()
        let request = PendingAction.fetchRequest()
        request.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: true)]
        let actions = try context.fetch(request)
        XCTAssertEqual(actions.map(\.actionType), ["markRead", "markUnread"])
        XCTAssertEqual(actions.map(\.status), ["failed", "pending"])
        XCTAssertEqual(actions.map(\.retryCount), [1, 0])
    }

    // Revert-check: fails if `PendingActionsManager.scheduleTransientRetry`
    // stops resuming the queue after its wait, or if processing stops being
    // oldest-first: a markUnread would overtake the markRead before it.
    func testScheduledProcessing_transientFailureRetriesTheHeadFirstAfterTheWait() async throws {
        let sleeper = ControlledRetrySleeper()
        let executor = TransientFailureActionExecutor(error: URLError(.timedOut), failures: 1)
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            actionExecutor: executor,
            networkMonitor: AlwaysConnectedNetworkMonitor(),
            syncRunCoordinator: SyncRunCoordinator(),
            transientRetrySleeper: { delay in await sleeper.sleep(for: delay) }
        )
        _ = PendingActionBuilder().markAsRead().forMessage("first").pending().createdMinutesAgo(2).build(in: context)
        _ = PendingActionBuilder().markAsUnread().forMessage("second").pending().createdMinutesAgo(1).build(in: context)
        try saveViewContext()

        await manager.processAllPendingActions()
        // Bounded, so a revert that never schedules the wait fails here.
        let deadline = Date().addingTimeInterval(2)
        while await sleeper.scheduledDelays.isEmpty, Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let scheduled = await sleeper.scheduledDelays
        XCTAssertEqual(scheduled.count, 1, "The transient wait was scheduled")
        XCTAssertEqual(executor.executedMessageIds, ["first"])

        await sleeper.resume()
        try await waitUntil { executor.executedMessageIds.count >= 3 }
        await manager.waitUntilScheduledProcessingIsIdle()

        XCTAssertEqual(executor.executedMessageIds, ["first", "first", "second"])
        context.refreshAllObjects()
        XCTAssertTrue(try context.fetch(PendingAction.fetchRequest()).isEmpty)
    }

    // Revert-check: fails if the transient-wait line of
    // `PendingActionsManager.closedProcessingGate`, which `processAllPendingActions`
    // and `scheduleProcessing` both ask, is removed: a foreground start or an
    // enqueue would retry the head at once.
    func testTransientRetryWait_gatesDirectRequestsAndEnqueues() async throws {
        let executor = TransientFailureActionExecutor(error: APIError.serverError(500))
        let recorder = TransientRetryRecorder(blocks: true)
        let manager = makeTransientManager(executor: executor, coordinator: SyncRunCoordinator(), recorder: recorder)
        _ = PendingActionBuilder().markAsRead().forMessage("head").pending().build(in: context)
        try saveViewContext()

        await manager.processAllPendingActions()
        try await recorder.waitUntilScheduled(count: 1)
        await manager.processAllPendingActions()
        await manager.queueStagedAction(type: .star, messageId: "enqueued-during-wait")
        await manager.waitUntilScheduledProcessingIsIdle()

        XCTAssertEqual(executor.executedMessageIds, ["head"])
        await recorder.releaseAll()
    }

    // Revert-check: fails if `processAction` spends budget when the monitor
    // reads offline after the failure, or if that requeue arms the transient
    // timer, which held the queue for up to 15 minutes after the path came
    // back, refusing the reconnect.
    // HONEST SCOPE: with the run made to continue after a transient failure
    // (the old shape, without its sleep) this requeue loops on the same row;
    // `testTransientFailure_lastUnitAbandonsTheHeadAndNotifies` and the
    // one-unit test catch that revert instead.
    func testTransientFailureAfterThePathWentAway_spendsNoBudgetAndResumesOnReconnect() async throws {
        let monitor = ControllableNetworkMonitor(isConnected: true)
        let executor = TransientFailureActionExecutor(
            error: URLError(.networkConnectionLost),
            failures: 1,
            beforeThrowing: { monitor.setConnected(false) }
        )
        let recorder = TransientRetryRecorder()
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            actionExecutor: executor,
            networkMonitor: monitor,
            syncRunCoordinator: SyncRunCoordinator(),
            transientRetrySleeper: { delay in await recorder.record(delay: delay) }
        )
        _ = PendingActionBuilder().markAsRead().forMessage("offline").pending().build(in: context)
        try saveViewContext()

        await manager.processAllPendingActions()

        context.refreshAllObjects()
        let action = try XCTUnwrap(context.fetch(PendingAction.fetchRequest()).first)
        XCTAssertEqual(action.status, "pending")
        XCTAssertEqual(action.retryCount, 0)
        let delays = await recorder.scheduledDelays
        XCTAssertTrue(delays.isEmpty, "No transient timer for a lost path")

        monitor.setConnected(true)
        try await waitUntil { executor.executedMessageIds.count >= 2 }
        await manager.waitUntilScheduledProcessingIsIdle()
        context.refreshAllObjects()
        XCTAssertTrue(try context.fetch(PendingAction.fetchRequest()).isEmpty, "The reconnect resumed the queue")
    }

    // Revert-check: fails if `scheduleTransientRetry` stops restarting the
    // doubling when the run abandoned the head: the next row would start at
    // the old head's 120 s (up to 15 minutes), not 60 s.
    func testTransientFailure_abandoningTheHeadRestartsTheBackoffForTheNextRow() async throws {
        let sleeper = ControlledRetrySleeper()
        let executor = TransientFailureActionExecutor(error: APIError.serverError(503))
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            actionExecutor: executor,
            networkMonitor: AlwaysConnectedNetworkMonitor(),
            syncRunCoordinator: SyncRunCoordinator(),
            transientRetrySleeper: { delay in await sleeper.sleep(for: delay) }
        )
        _ = PendingActionBuilder().markAsRead().forMessage("worn").withStatus("failed").withRetryCount(3).createdMinutesAgo(2).build(in: context)
        _ = PendingActionBuilder().markAsRead().forMessage("next").pending().createdMinutesAgo(1).build(in: context)
        try saveViewContext()

        await manager.processAllPendingActions()
        try await waitUntil { executor.executedMessageIds.count >= 1 }
        var deadline = Date().addingTimeInterval(2)
        while await sleeper.scheduledDelays.isEmpty, Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        await sleeper.resume()
        try await waitUntil { executor.executedMessageIds.count >= 2 }
        deadline = Date().addingTimeInterval(2)
        while await sleeper.scheduledDelays.count < 2, Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        XCTAssertEqual(executor.executedMessageIds, ["worn", "worn"])
        let delays = await sleeper.scheduledDelays
        XCTAssertEqual(delays, [60, 60], "The second run abandoned the head; the next row starts at the base")
    }

    // Revert-check: fails if `scheduleTransientRetry` stops restarting the
    // doubling when a different row fails: after the head succeeds, the next
    // row would inherit its 120 s (up to 15 minutes) instead of 60 s.
    func testTransientFailure_newHeadAfterASuccessStartsItsOwnBackoff() async throws {
        let sleeper = ControlledRetrySleeper()
        let executor = ScriptedTransientActionExecutor(failuresByMessageID: ["a": 1, "b": 1])
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            actionExecutor: executor,
            networkMonitor: AlwaysConnectedNetworkMonitor(),
            syncRunCoordinator: SyncRunCoordinator(),
            transientRetrySleeper: { delay in await sleeper.sleep(for: delay) }
        )
        _ = PendingActionBuilder().markAsRead().forMessage("a").pending().createdMinutesAgo(2).build(in: context)
        _ = PendingActionBuilder().markAsRead().forMessage("b").pending().createdMinutesAgo(1).build(in: context)
        try saveViewContext()

        await manager.processAllPendingActions()
        var deadline = Date().addingTimeInterval(2)
        while await sleeper.scheduledDelays.isEmpty, Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        await sleeper.resume()
        deadline = Date().addingTimeInterval(2)
        while await sleeper.scheduledDelays.count < 2, Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        XCTAssertEqual(executor.executedMessageIds, ["a", "a", "b"])
        let delays = await sleeper.scheduledDelays
        XCTAssertEqual(delays, [60, 60], "b is a new head; it owes nothing to a's failure")
    }

    // Revert-check: fails if `transientRetryGateIsClosed` stops opening a gate
    // whose wall-clock deadline has passed: a wait armed before the device
    // slept would still hold the next foreground start.
    func testTransientRetryWait_pastItsWallClockDeadline_noLongerGatesAForegroundStart() async throws {
        let executor = TransientFailureActionExecutor(error: APIError.serverError(503), failures: 1)
        let recorder = TransientRetryRecorder(blocks: true)
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            actionExecutor: executor,
            networkMonitor: AlwaysConnectedNetworkMonitor(),
            syncRunCoordinator: SyncRunCoordinator(),
            transientRetryBaseDelay: 0.05,
            transientRetrySleeper: { delay in await recorder.record(delay: delay) }
        )
        _ = PendingActionBuilder().markAsRead().forMessage("slept-through").pending().build(in: context)
        try saveViewContext()

        await manager.processAllPendingActions()
        try await recorder.waitUntilScheduled(count: 1)
        try await Task.sleep(nanoseconds: 150_000_000)
        await manager.processAllPendingActions()

        XCTAssertEqual(executor.executedMessageIds, ["slept-through", "slept-through"])
        await recorder.releaseAll()
    }

    // Revert-check: fails if `processAllPendingActions`' `.offline` arm stops
    // scheduling the requested follow-up: a reconnect refused during the run
    // would be lost until the next edge or foreground start.
    func testDirectRequest_offlineOutcome_followsUpAReconnectThatLandedDuringTheRun() async throws {
        let monitor = FlappingNetworkMonitor()
        let executor = TransientFailureActionExecutor(
            error: URLError(.networkConnectionLost),
            failures: 1,
            beforeThrowing: { monitor.reportOfflineOnceThenReconnect() }
        )
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            actionExecutor: executor,
            networkMonitor: monitor,
            syncRunCoordinator: SyncRunCoordinator()
        )
        _ = PendingActionBuilder().markAsRead().forMessage("flap").pending().build(in: context)
        try saveViewContext()

        await manager.processAllPendingActions()
        try await waitUntil { executor.executedMessageIds.count >= 2 }
        await manager.waitUntilScheduledProcessingIsIdle()

        XCTAssertEqual(executor.executedMessageIds, ["flap", "flap"])
        context.refreshAllObjects()
        XCTAssertTrue(try context.fetch(PendingAction.fetchRequest()).isEmpty)
    }

    // Revert-check: fails if `processAllPendingActionsWithOutcome` goes back to
    // reporting `.completed` for a run that found no path: that reset the
    // head's doubling on every offline foreground start, so an outage with
    // offline spells spent the five units a minute apart.
    func testOfflineForegroundStart_keepsTheHeadsBackoff() async throws {
        let monitor = ControllableNetworkMonitor(isConnected: true)
        let executor = TransientFailureActionExecutor(error: APIError.serverError(503))
        let recorder = TransientRetryRecorder()
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            actionExecutor: executor,
            networkMonitor: monitor,
            syncRunCoordinator: SyncRunCoordinator(),
            transientRetryBaseDelay: 0.05,
            transientRetrySleeper: { delay in await recorder.record(delay: delay) }
        )
        _ = PendingActionBuilder().markAsRead().forMessage("head").pending().build(in: context)
        try saveViewContext()

        await manager.processAllPendingActions()
        try await recorder.waitUntilScheduled(count: 1)
        try await Task.sleep(nanoseconds: 100_000_000)  // past the 0.05 s deadline
        monitor.setConnected(false)
        await manager.processAllPendingActions()          // a foreground start with no path
        monitor.setConnected(true)                        // the edge resumes the queue
        try await recorder.waitUntilScheduled(count: 2)

        XCTAssertEqual(executor.executedMessageIds, ["head", "head"])
        let delays = await recorder.scheduledDelays
        XCTAssertEqual(delays, [0.05, 0.1], "The head's second failure doubles; the offline start reset nothing")
    }

    // Revert-check: fails if `retryAllAbandonedActions` stops resetting the
    // transient backoff: the banner's Retry would hide the banner and send
    // nothing until the timer ran out.
    func testBannerRetry_runsAtOnceDespiteTheTransientBackoff() async throws {
        let executor = TransientFailureActionExecutor(error: APIError.serverError(503))
        let recorder = TransientRetryRecorder(blocks: true)
        let coordinator = SyncRunCoordinator()
        let manager = makeTransientManager(executor: executor, coordinator: coordinator, recorder: recorder)
        _ = PendingActionBuilder().markAsRead().forMessage("worn").withStatus("failed").withRetryCount(4).build(in: context)
        try saveViewContext()

        await manager.processAllPendingActions()
        try await recorder.waitUntilScheduled(count: 1)
        context.refreshAllObjects()
        XCTAssertEqual(try context.fetch(PendingAction.fetchRequest()).first?.status, "abandoned")

        let maybeRequest = await coordinator.makeAccountWorkRequest()
        let request = try XCTUnwrap(maybeRequest)
        await manager.retryAllAbandonedActions(accountWorkRequest: request)

        XCTAssertEqual(executor.executedMessageIds, ["worn", "worn"], "The user's Retry ran now")
        await recorder.releaseAll()
    }

    // Revert-check: fails if `scheduleTransientRetry` stops waiting at least
    // Gmail's Retry-After.
    func testTransientRetry_honorsRetryAfter() async throws {
        let executor = TransientFailureActionExecutor(error: APIError.rateLimited(retryAfter: 300))
        let recorder = TransientRetryRecorder()
        let manager = makeTransientManager(executor: executor, coordinator: SyncRunCoordinator(), recorder: recorder)
        _ = PendingActionBuilder().markAsRead().forMessage("rate-limited").pending().build(in: context)
        try saveViewContext()

        await manager.processAllPendingActions()
        try await recorder.waitUntilScheduled(count: 1)

        let delays = await recorder.scheduledDelays
        XCTAssertEqual(delays, [300])
    }

    // Revert-check: fails if `processAction` continues the run after a
    // transient failure (the row behind the abandoned head would run in the
    // same burst).
    func testTransientFailure_lastUnitAbandonsTheHeadAndNotifies() async throws {
        let executor = TransientFailureActionExecutor(error: APIError.serverError(503))
        let recorder = TransientRetryRecorder()
        let manager = makeTransientManager(executor: executor, coordinator: SyncRunCoordinator(), recorder: recorder)
        _ = PendingActionBuilder().markAsRead().forMessage("worn-out").withStatus("failed").withRetryCount(4).createdMinutesAgo(2).build(in: context)
        _ = PendingActionBuilder().markAsRead().forMessage("behind").pending().createdMinutesAgo(1).build(in: context)
        try saveViewContext()
        let abandoned = expectation(forNotification: .pendingActionFailed, object: nil)

        await manager.processAllPendingActions()
        await fulfillment(of: [abandoned], timeout: 2)

        XCTAssertEqual(executor.executedMessageIds, ["worn-out"])
        context.refreshAllObjects()
        let request = PendingAction.fetchRequest()
        request.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: true)]
        XCTAssertEqual(try context.fetch(request).map(\.status), ["abandoned", "pending"])
    }

    // Revert-check: fails if `resetRetryStateForAccountTransition` stops
    // resetting the transient backoff: the second account would wait 120 s,
    // and its first request would be gated by the old account's timer.
    func testAccountTransitionResetsTransientRetryBackoff() async throws {
        let executor = TransientFailureActionExecutor(error: APIError.serverError(503))
        let recorder = TransientRetryRecorder(blocks: true)
        let manager = makeTransientManager(executor: executor, coordinator: SyncRunCoordinator(), recorder: recorder)
        _ = PendingActionBuilder().markAsRead().forMessage("transition").pending().build(in: context)
        try saveViewContext()

        await manager.processAllPendingActions()
        try await recorder.waitUntilScheduled(count: 1)
        await manager.resetRetryStateForAccountTransition()
        await manager.processAllPendingActions()
        try await recorder.waitUntilScheduled(count: 2)

        let delays = await recorder.scheduledDelays
        XCTAssertEqual(delays, [60, 60], "A new account starts at the base delay")
        await recorder.releaseAll()
    }

    // Through the real client: a 503 is the client's own three attempts
    // (its retry engine), then one unit of the action's budget and the end of
    // the run. Before, the processor went round again at once, five times.
    // Revert-check: fails if `processAction` continues the run after a
    // transient failure: the client would see fifteen requests, not three.
    func testRealClient_serverErrorIsOneClientRetryCycleAndOneBudgetUnit() async throws {
        StubURLProtocol.reset()
        defer { StubURLProtocol.reset() }
        StubURLProtocol.script = [.status(503)]
        let client = GmailAPIClient(
            tokenManager: MockTokenManager(),
            retryStrategy: NetworkRetryStrategy(maxRetries: 3, initialDelay: 1, maxDelay: 2),
            session: StubURLProtocol.makeSession(),
            retryClock: FakeSyncClock()
        )
        let recorder = TransientRetryRecorder()
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            actionExecutor: GmailActionExecutor(apiClientProvider: { client }),
            networkMonitor: AlwaysConnectedNetworkMonitor(),
            syncRunCoordinator: SyncRunCoordinator(),
            transientRetrySleeper: { delay in await recorder.record(delay: delay) }
        )
        _ = PendingActionBuilder().markAsUnread().forMessage("real-client").pending().build(in: context)
        try saveViewContext()

        await manager.processAllPendingActions()
        try await recorder.waitUntilScheduled(count: 1)

        XCTAssertEqual(StubURLProtocol.requestCount, 3, "The client's own retries, once")
        context.refreshAllObjects()
        let action = try XCTUnwrap(context.fetch(PendingAction.fetchRequest()).first)
        XCTAssertEqual(action.status, "failed")
        XCTAssertEqual(action.retryCount, 1)
    }

    // Through the real client: a refresh token revoked and found by the token
    // preflight (the proactive refresh ahead of the request) is the same
    // account-scoped verdict as a 401's failed refresh. The queue parks with
    // the head untouched, an enqueue made meanwhile stays pending, and
    // `authenticationDidRecover` releases both. Before, the preflight's raw
    // `TokenManagerError` was an unknown error: the head spent one unit of its
    // budget per run, and the row behind it was tried too.
    // Revert-check: fails if `GmailAPIClient.apiError(forTokenAcquisitionFailure:)`
    // or the catch around `getCurrentToken()` in `authenticatedRequest` goes:
    // the raw error then takes the transient path, so the head is "failed" at
    // retryCount 1 and a transient wait is recorded (the second action waits
    // behind the head's timer rather than being parked).
    func testRealClient_tokenPreflightRevocationParksTheQueueUntilRecovery() async throws {
        StubURLProtocol.reset()
        defer { StubURLProtocol.reset() }
        StubURLProtocol.script = [.data(200, Data(#"{"id":"m1","threadId":"t1"}"#.utf8))]
        let tokenManager = MockTokenManager()
        tokenManager.getTokenError = TokenManagerError.invalidCredentials
        let client = GmailAPIClient(
            tokenManager: tokenManager,
            retryStrategy: NetworkRetryStrategy(maxRetries: 3, initialDelay: 1, maxDelay: 2),
            session: StubURLProtocol.makeSession(),
            retryClock: FakeSyncClock()
        )
        let recorder = TransientRetryRecorder()
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            actionExecutor: GmailActionExecutor(apiClientProvider: { client }),
            networkMonitor: AlwaysConnectedNetworkMonitor(),
            syncRunCoordinator: SyncRunCoordinator(),
            transientRetrySleeper: { delay in await recorder.record(delay: delay) }
        )

        await manager.queueStagedAction(type: .archive, messageId: "revoked-at-preflight")
        await manager.waitUntilScheduledProcessingIsIdle()
        await manager.queueStagedAction(type: .markRead, messageId: "queued-while-parked")
        await manager.waitUntilScheduledProcessingIsIdle()

        XCTAssertEqual(tokenManager.getCurrentTokenCallCount, 1, "The parked queue asks for no second token")
        XCTAssertEqual(StubURLProtocol.requestCount, 0, "Nothing is sent without a token")
        let transientWaits = await recorder.scheduledDelays
        XCTAssertEqual(transientWaits, [], "A revoked token is a park, not a transient failure's timer")
        context.refreshAllObjects()
        let request = PendingAction.fetchRequest()
        request.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: true)]
        let parked = try context.fetch(request)
        XCTAssertEqual(parked.map(\.status), ["pending", "pending"])
        XCTAssertEqual(parked.map(\.retryCount), [0, 0], "The head's budget is untouched")

        await manager.authenticationDidRecover()
        await manager.waitUntilScheduledProcessingIsIdle()

        XCTAssertEqual(StubURLProtocol.requestCount, 2, "Both actions go out once the credentials are back")
        context.refreshAllObjects()
        XCTAssertTrue(try context.fetch(PendingAction.fetchRequest()).isEmpty)
    }

    func testTransientRetryDelay_doublesFromOneMinuteToFifteen() {
        let delays = (0..<6).map {
            PendingActionsManager.transientRetryDelay(
                forAttempt: $0,
                baseDelay: PendingActionsManager.defaultTransientRetryBaseDelay,
                maximumDelay: PendingActionsManager.defaultTransientRetryMaximumDelay
            )
        }
        XCTAssertEqual(delays, [60, 120, 240, 480, 900, 900])
    }

    private func makeTransientManager(
        executor: ActionExecutorProtocol,
        coordinator: SyncRunCoordinator,
        recorder: TransientRetryRecorder
    ) -> PendingActionsManager {
        PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            actionExecutor: executor,
            networkMonitor: AlwaysConnectedNetworkMonitor(),
            syncRunCoordinator: coordinator,
            transientRetrySleeper: { delay in await recorder.record(delay: delay) }
        )
    }

    private func waitUntil(
        timeout: TimeInterval = 2,
        pollIntervalNanoseconds: UInt64 = 5_000_000,
        _ condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out waiting") }
            try await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
    }

    func testScheduledProcessing_quotaExhaustionDoesNotHotLoop() async throws {
        let executor = QuotaExhaustedActionExecutor()
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            actionExecutor: executor,
            networkMonitor: AlwaysConnectedNetworkMonitor(),
            syncRunCoordinator: SyncRunCoordinator()
        )

        await manager.queueStagedAction(type: .markRead, messageId: "scheduled-quota-action")
        await manager.waitUntilScheduledProcessingIsIdle()

        XCTAssertEqual(
            executor.executeCallCount,
            1,
            "A quota-requeued row must not immediately reschedule itself"
        )
        context.refreshAllObjects()
        let action = try XCTUnwrap(context.fetch(PendingAction.fetchRequest()).first)
        XCTAssertEqual(action.status, "pending")
        XCTAssertEqual(action.retryCount, 0)
    }

    func testScheduledProcessing_quotaExhaustionRetriesAfterBackoff() async throws {
        let sleeper = ControlledRetrySleeper()
        let executor = QuotaOnceThenSuccessActionExecutor()
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            actionExecutor: executor,
            networkMonitor: AlwaysConnectedNetworkMonitor(),
            syncRunCoordinator: SyncRunCoordinator(),
            quotaRetryBaseDelay: 120,
            quotaRetryMaximumDelay: 480,
            quotaRetrySleeper: { delay in
                await sleeper.sleep(for: delay)
            }
        )

        await manager.queueStagedAction(type: .markRead, messageId: "quota-retry-action")
        await manager.waitUntilScheduledProcessingIsIdle()
        await sleeper.waitUntilScheduled()

        let delays = await sleeper.scheduledDelays
        let firstAttemptMessageIds = await executor.executedMessageIds
        XCTAssertEqual(delays, [120])
        XCTAssertEqual(firstAttemptMessageIds, ["quota-retry-action"])

        await sleeper.resume()

        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            let attemptCount = await executor.executedMessageIds.count
            if attemptCount >= 2 { break }
            await Task.yield()
        }
        await manager.waitUntilScheduledProcessingIsIdle()

        let finalMessageIds = await executor.executedMessageIds
        XCTAssertEqual(
            finalMessageIds,
            ["quota-retry-action", "quota-retry-action"]
        )
        context.refreshAllObjects()
        XCTAssertTrue(try context.fetch(PendingAction.fetchRequest()).isEmpty)
    }

    func testQuotaRetryDelay_usesExponentialBackoffWithCap() {
        XCTAssertEqual(
            PendingActionsManager.quotaRetryDelay(
                forAttempt: 0,
                baseDelay: 120,
                maximumDelay: 480
            ),
            120
        )
        XCTAssertEqual(
            PendingActionsManager.quotaRetryDelay(
                forAttempt: 1,
                baseDelay: 120,
                maximumDelay: 480
            ),
            240
        )
        XCTAssertEqual(
            PendingActionsManager.quotaRetryDelay(
                forAttempt: 8,
                baseDelay: 120,
                maximumDelay: 480
            ),
            480
        )
    }

    // Revert-check: fails if the shared retryDelay(forAttempt:baseDelay:maximumDelay:)
    // stops doubling per attempt or loses its `min(..., maximumDelay)` clamp —
    // attempt 8 would be 7680s instead of 120s, so a transient auth failure
    // could park interactive actions for hours.
    // HONEST SCOPE: authenticationRetryDelay itself cannot be deleted without a
    // compile failure; this pins the schedule's shape, not its existence.
    func testAuthenticationRetryDelay_usesExponentialBackoffWithCap() {
        XCTAssertEqual(
            PendingActionsManager.authenticationRetryDelay(
                forAttempt: 0,
                baseDelay: 30,
                maximumDelay: 120
            ),
            30
        )
        XCTAssertEqual(
            PendingActionsManager.authenticationRetryDelay(
                forAttempt: 1,
                baseDelay: 30,
                maximumDelay: 120
            ),
            60
        )
        XCTAssertEqual(
            PendingActionsManager.authenticationRetryDelay(
                forAttempt: 8,
                baseDelay: 30,
                maximumDelay: 120
            ),
            120
        )
    }

    func testAccountTransitionResetsQuotaRetryBackoff() async throws {
        let executor = QuotaExhaustedActionExecutor()
        let retryRecorder = QuotaRetryScheduleRecorder()
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(
                persistentContainerForTesting: testStack.persistentContainer
            ),
            actionExecutor: executor,
            networkMonitor: AlwaysConnectedNetworkMonitor(),
            syncRunCoordinator: SyncRunCoordinator(),
            quotaRetryBaseDelay: 120,
            quotaRetryMaximumDelay: 480,
            quotaRetrySleeper: { delay in
                await retryRecorder.recordAndCancel(delay: delay)
            }
        )

        _ = PendingActionBuilder()
            .markAsRead()
            .forMessage("account-scoped-quota")
            .pending()
            .build(in: context)
        try saveViewContext()

        await manager.processAllPendingActions()
        await retryRecorder.waitUntilScheduled(count: 1)
        await manager.resetRetryStateForAccountTransition()
        await manager.processAllPendingActions()
        await retryRecorder.waitUntilScheduled(count: 2)

        let delays = await retryRecorder.scheduledDelays
        XCTAssertEqual(
            delays,
            [120, 120],
            "A new account must start at the base retry delay"
        )
    }

    func testScheduledProcessing_quotaExhaustionDefersConcurrentEnqueueUntilBackoff() async throws {
        let coordinator = SyncRunCoordinator()
        let lifecycleProbe = PendingActionLifecycleProbe()
        let sleeper = ControlledRetrySleeper()
        let executor = QuotaOnceThenSuccessActionExecutor()
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            actionExecutor: executor,
            networkMonitor: AlwaysConnectedNetworkMonitor(),
            syncRunCoordinator: coordinator,
            lifecycleHooks: PendingActionLifecycleHooks(
                scheduledProcessingDidReleaseRun: {
                    await lifecycleProbe.pauseAfterFirstScheduledProcessingRun()
                }
            ),
            quotaRetryBaseDelay: 120,
            quotaRetryMaximumDelay: 480,
            quotaRetrySleeper: { delay in
                await sleeper.sleep(for: delay)
            }
        )

        await manager.queueStagedAction(type: .markRead, messageId: "first-action")
        await lifecycleProbe.waitUntilFirstScheduledProcessingRunPauses()

        // The processing run has released the single-flight lease, but its
        // quota outcome has not cleared pendingProcessTask yet. This enqueue's
        // schedule request must be remembered without bypassing quota backoff.
        await manager.queueStagedAction(type: .archive, messageId: "concurrent-action")
        await lifecycleProbe.resumeFirstScheduledProcessingRun()
        await manager.waitUntilScheduledProcessingIsIdle()
        await sleeper.waitUntilScheduled()

        let messageIdsBeforeBackoff = await executor.executedMessageIds
        let scheduledDelaysBeforeBackoff = await sleeper.scheduledDelays
        XCTAssertEqual(
            messageIdsBeforeBackoff,
            ["first-action"],
            "A concurrent enqueue must not trigger an immediate quota retry"
        )
        XCTAssertEqual(
            scheduledDelaysBeforeBackoff,
            [120],
            "Concurrent work must retain exactly one bounded quota retry"
        )

        context.refreshAllObjects()
        let pendingBeforeBackoff = try context.fetch(PendingAction.fetchRequest())
        XCTAssertEqual(pendingBeforeBackoff.count, 2)
        XCTAssertTrue(pendingBeforeBackoff.allSatisfy { $0.status == "pending" })
        XCTAssertTrue(pendingBeforeBackoff.allSatisfy { $0.retryCount == 0 })

        await sleeper.resume()

        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            let attemptCount = await executor.executedMessageIds.count
            if attemptCount >= 3 { break }
            await Task.yield()
        }
        await manager.waitUntilScheduledProcessingIsIdle()

        let finalMessageIds = await executor.executedMessageIds
        let finalScheduledDelays = await sleeper.scheduledDelays
        XCTAssertEqual(
            finalMessageIds,
            ["first-action", "first-action", "concurrent-action"]
        )
        XCTAssertEqual(finalScheduledDelays, [120])
        context.refreshAllObjects()
        XCTAssertTrue(try context.fetch(PendingAction.fetchRequest()).isEmpty)
    }

    func testScheduledProcessing_quotaExhaustionOfflineReconnectStillWaitsForBackoff() async throws {
        let networkMonitor = ControllableNetworkMonitor(isConnected: true)
        let sleeper = ControlledRetrySleeper()
        let executor = QuotaOnceThenSuccessActionExecutor()
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            actionExecutor: executor,
            networkMonitor: networkMonitor,
            syncRunCoordinator: SyncRunCoordinator(),
            lifecycleHooks: PendingActionLifecycleHooks(
                scheduledProcessingDidReleaseRun: {
                    if await executor.executedMessageIds.count == 1 {
                        networkMonitor.setConnected(false)
                    }
                }
            ),
            quotaRetryBaseDelay: 120,
            quotaRetryMaximumDelay: 480,
            quotaRetrySleeper: { delay in
                await sleeper.sleep(for: delay)
            }
        )

        await manager.queueStagedAction(type: .markRead, messageId: "offline-quota-action")
        await manager.waitUntilScheduledProcessingIsIdle()
        await sleeper.waitUntilScheduled()

        let attemptsBeforeReconnect = await executor.executedMessageIds
        let delaysBeforeReconnect = await sleeper.scheduledDelays
        XCTAssertFalse(networkMonitor.isConnected)
        XCTAssertEqual(attemptsBeforeReconnect, ["offline-quota-action"])
        XCTAssertEqual(delaysBeforeReconnect, [120])

        networkMonitor.setConnected(true)
        // Drain an explicit request too, proving both the reconnect callback
        // and a concurrent caller remain behind the same quota timer.
        await manager.processAllPendingActions()

        let attemptsAfterReconnect = await executor.executedMessageIds
        let delaysAfterReconnect = await sleeper.scheduledDelays
        XCTAssertEqual(
            attemptsAfterReconnect,
            ["offline-quota-action"],
            "Reconnect before quota expiry must not execute immediately"
        )
        XCTAssertEqual(
            delaysAfterReconnect,
            [120],
            "Reconnect must preserve exactly one quota retry"
        )

        await sleeper.resume()

        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            let attemptCount = await executor.executedMessageIds.count
            if attemptCount >= 2 { break }
            await Task.yield()
        }
        await manager.waitUntilScheduledProcessingIsIdle()

        let finalAttempts = await executor.executedMessageIds
        let finalDelays = await sleeper.scheduledDelays
        XCTAssertEqual(
            finalAttempts,
            ["offline-quota-action", "offline-quota-action"]
        )
        XCTAssertEqual(finalDelays, [120])
        context.refreshAllObjects()
        XCTAssertTrue(try context.fetch(PendingAction.fetchRequest()).isEmpty)
    }

    func testQuiescenceCancelsSuspendedScheduledExecutorThenProcessingResumes() async throws {
        let coordinator = SyncRunCoordinator()
        let executor = SuspendedCancellableActionExecutor()
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            actionExecutor: executor,
            networkMonitor: AlwaysConnectedNetworkMonitor(),
            syncRunCoordinator: coordinator
        )

        await manager.queueStagedAction(type: .archive, messageId: "cancel-during-teardown")
        await executor.waitUntilStarted()

        await coordinator.beginQuiescence()

        let wasCancelled = await executor.wasCancelled
        let activeRunKind = await coordinator.activeRunKind()
        let accountWorkRequest = await coordinator.makeAccountWorkRequest()
        XCTAssertTrue(wasCancelled)
        XCTAssertNil(activeRunKind)
        XCTAssertNil(accountWorkRequest)

        context.refreshAllObjects()
        let action = try XCTUnwrap(context.fetch(PendingAction.fetchRequest()).first)
        XCTAssertEqual(action.status, "pending")
        XCTAssertEqual(action.retryCount, 0)

        await coordinator.endQuiescence()
        await manager.waitUntilScheduledProcessingIsIdle()

        let executeCallCount = await executor.executeCallCount
        XCTAssertEqual(executeCallCount, 2)
        context.refreshAllObjects()
        XCTAssertTrue(try context.fetch(PendingAction.fetchRequest()).isEmpty)
    }

    func testRetryAbandonedActionReleasesMutationRunBeforeProcessing() async throws {
        let coordinator = SyncRunCoordinator()
        let lifecycleProbe = PendingActionLifecycleProbe()
        let executor = LeaseObservingActionExecutor(
            coordinator: coordinator,
            lifecycleProbe: lifecycleProbe
        )
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            actionExecutor: executor,
            networkMonitor: AlwaysConnectedNetworkMonitor(),
            syncRunCoordinator: coordinator,
            lifecycleHooks: PendingActionLifecycleHooks(
                retryMutationDidResetAction: { syncRun in
                    await lifecycleProbe.recordRetryMutationRun(syncRun)
                }
            )
        )
        let abandonedAction = PendingActionBuilder()
            .markAsRead()
            .forMessage("retry-after-release")
            .withStatus("abandoned")
            .withRetryCount(5)
            .build(in: context)
        try saveViewContext()
        let objectID = abandonedAction.objectID

        await manager.retryAbandonedAction(objectID: objectID)

        let activeRunKind = await coordinator.activeRunKind()
        let executedMessageIds = await executor.executedMessageIds
        let mutationRunWasActiveAtExecutorEntry = await executor.mutationRunWasActiveAtEntry
        XCTAssertEqual(executedMessageIds, ["retry-after-release"])
        XCTAssertEqual(
            mutationRunWasActiveAtExecutorEntry,
            false,
            "The reset mutation lease must be released before executor entry"
        )
        XCTAssertNil(activeRunKind)
    }

    // MARK: - Oversized batch actions

    /// End to end through the processor: a multi-selected archive past
    /// Gmail's 1,000-ID batchModify cap used to be abandoned on its first
    /// attempt, leaving the mail in the Gmail inbox.
    ///
    /// Revert-check: sending the whole payload in one `apiClient.batchModify`
    /// from `GmailActionExecutor.execute`'s `.archiveConversation` arm makes
    /// the first assertion fail.
    func testQueuedOversizedConversationArchive_isSentInChunksAndCompletes() async throws {
        let apiClient = MockGmailAPIClient()
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            actionExecutor: GmailActionExecutor(apiClientProvider: { apiClient }),
            networkMonitor: AlwaysConnectedNetworkMonitor(),
            syncRunCoordinator: SyncRunCoordinator(),
            oneShotRepairDefaults: try makeIsolatedDefaults()
        )
        let messageIds = (0..<2_001).map { "multi-select-\($0)" }

        await manager.queueStagedConversationAction(
            type: .archiveConversation,
            sourceConversationId: UUID(),
            messageIds: messageIds
        )
        await manager.waitUntilScheduledProcessingIsIdle()

        XCTAssertTrue(
            apiClient.batchModifyCalls.allSatisfy { $0.ids.count <= GmailActionExecutor.gmailBatchModifyLimit },
            "No request may exceed Gmail's batchModify cap"
        )
        XCTAssertEqual(apiClient.batchModifyCalls.flatMap(\.ids), messageIds)
        context.refreshAllObjects()
        XCTAssertTrue(
            try context.fetch(PendingAction.fetchRequest()).isEmpty,
            "The action completes and is cleaned up instead of being abandoned"
        )
    }

    /// Revert-check: dropping the `createdAt >= %@` clause or the
    /// `messageIds.count > batchLimit` guard in
    /// `PendingActionsManager.requeueRecentOversizedBatchActions` fails the
    /// old-row or small-row assertion.
    func testOversizedBatchRequeue_resetsOnlyRecentOversizedArchiveAndSpamRows() async throws {
        let defaults = try makeIsolatedDefaults()
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            actionExecutor: MockActionExecutor(),
            networkMonitor: NeverConnectedNetworkMonitor(),
            syncRunCoordinator: SyncRunCoordinator(),
            oneShotRepairDefaults: defaults
        )
        let now = Date()
        let oversized = ["messageIds": (0..<1_001).map { "m-\($0)" }]
        let atLimit = ["messageIds": (0..<1_000).map { "m-\($0)" }]
        let recentArchive = PendingActionBuilder()
            .withActionType("archiveConversation").withPayload(oversized)
            .withStatus("abandoned").withRetryCount(5)
            .createdAt(now.addingTimeInterval(-60 * 60)).build(in: context)
        let recentSpam = PendingActionBuilder()
            .withActionType("reportSpam").withPayload(oversized)
            .withStatus("abandoned")
            .createdAt(now.addingTimeInterval(-60)).build(in: context)
        let oldArchive = PendingActionBuilder()
            .withActionType("archiveConversation").withPayload(oversized)
            .withStatus("abandoned")
            .createdAt(now.addingTimeInterval(-25 * 60 * 60)).build(in: context)
        let smallArchive = PendingActionBuilder()
            .withActionType("archiveConversation").withPayload(atLimit)
            .withStatus("abandoned")
            .createdAt(now.addingTimeInterval(-60)).build(in: context)
        let markRead = PendingActionBuilder()
            .withActionType("markRead").withPayload(oversized)
            .withStatus("abandoned")
            .createdAt(now.addingTimeInterval(-60)).build(in: context)
        try saveViewContext()

        await manager.requeueRecentOversizedBatchActionsIfNeeded(now: now)

        context.refreshAllObjects()
        XCTAssertEqual(recentArchive.status, "pending")
        XCTAssertEqual(recentArchive.retryCount, 0)
        XCTAssertEqual(recentSpam.status, "pending")
        XCTAssertEqual(oldArchive.status, "abandoned", "Replaying a day-old archive could override the user's later changes")
        XCTAssertEqual(smallArchive.status, "abandoned", "A row within the cap was abandoned for some other reason")
        XCTAssertEqual(markRead.status, "abandoned", "markRead was always chunked")
        XCTAssertTrue(defaults.bool(forKey: PendingActionsManager.oversizedBatchRequeueMigrationKey))
    }

    /// Revert-check: removing the latch read at the top of
    /// `PendingActionsManager.requeueRecentOversizedBatchActionsIfNeeded`
    /// requeues the row a second time.
    func testOversizedBatchRequeue_runsOnlyOnce() async throws {
        let defaults = try makeIsolatedDefaults()
        let manager = PendingActionsManager(
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            actionExecutor: MockActionExecutor(),
            networkMonitor: NeverConnectedNetworkMonitor(),
            syncRunCoordinator: SyncRunCoordinator(),
            oneShotRepairDefaults: defaults
        )
        await manager.requeueRecentOversizedBatchActionsIfNeeded()
        XCTAssertTrue(defaults.bool(forKey: PendingActionsManager.oversizedBatchRequeueMigrationKey))

        let abandonedLater = PendingActionBuilder()
            .withActionType("archiveConversation")
            .withPayload(["messageIds": (0..<1_001).map { "m-\($0)" }])
            .withStatus("abandoned")
            .createdMinutesAgo(1)
            .build(in: context)
        try saveViewContext()

        await manager.requeueRecentOversizedBatchActionsIfNeeded()

        context.refreshAllObjects()
        XCTAssertEqual(abandonedLater.status, "abandoned")
    }

    private func makeIsolatedDefaults() throws -> UserDefaults {
        let suiteName = "PendingActionsManagerTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        return defaults
    }
}

// MARK: - Account-scoped failure test doubles

private final class AccountScopedFailureOnceActionExecutor: ActionExecutorProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private let error: APIError
    private var _executedMessageIds: [String] = []

    init(error: APIError) {
        self.error = error
    }

    var executedMessageIds: [String] {
        lock.withLock { _executedMessageIds }
    }

    func execute(
        type: PendingAction.ActionType,
        messageId: String?,
        sourceConversationId: UUID?,
        payload: PendingActionPayload?
    ) async throws {
        let shouldThrow = lock.withLock {
            if let messageId {
                _executedMessageIds.append(messageId)
            }
            return _executedMessageIds.count == 1
        }

        if shouldThrow {
            throw error
        }
    }
}

private actor SuspendedAccountScopedFailureOnceActionExecutor: ActionExecutorProtocol {
    private let error: APIError
    private var didStart = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var firstExecutionContinuation: CheckedContinuation<Void, Never>?
    private(set) var executedMessageIDs: [String] = []

    init(error: APIError) {
        self.error = error
    }

    func execute(
        type: PendingAction.ActionType,
        messageId: String?,
        sourceConversationId: UUID?,
        payload: PendingActionPayload?
    ) async throws {
        if let messageId {
            executedMessageIDs.append(messageId)
        }
        guard executedMessageIDs.count == 1 else { return }

        didStart = true
        let waiters = startWaiters
        startWaiters.removeAll(keepingCapacity: false)
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { continuation in
            firstExecutionContinuation = continuation
        }
        throw error
    }

    func waitUntilFirstExecutionStarts() async {
        guard !didStart else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func resumeFirstExecution() {
        firstExecutionContinuation?.resume()
        firstExecutionContinuation = nil
    }
}

private final class SuccessThenAuthenticationFailureActionExecutor: ActionExecutorProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var executeCallCount = 0

    func execute(
        type: PendingAction.ActionType,
        messageId: String?,
        sourceConversationId: UUID?,
        payload: PendingActionPayload?
    ) async throws {
        let shouldFail = lock.withLock {
            executeCallCount += 1
            return executeCallCount == 2
        }
        if shouldFail {
            throw APIError.authenticationError
        }
    }
}

private final class QuotaExhaustedActionExecutor: ActionExecutorProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var _executeCallCount = 0

    var executeCallCount: Int {
        lock.withLock { _executeCallCount }
    }

    func execute(
        type: PendingAction.ActionType,
        messageId: String?,
        sourceConversationId: UUID?,
        payload: PendingActionPayload?
    ) async throws {
        lock.withLock { _executeCallCount += 1 }
        throw APIError.quotaExhausted("Daily Limit Exceeded")
    }
}

private actor QuotaOnceThenSuccessActionExecutor: ActionExecutorProtocol {
    private(set) var executedMessageIds: [String] = []

    func execute(
        type: PendingAction.ActionType,
        messageId: String?,
        sourceConversationId: UUID?,
        payload: PendingActionPayload?
    ) async throws {
        if let messageId {
            executedMessageIds.append(messageId)
        }
        if executedMessageIds.count == 1 {
            throw APIError.quotaExhausted("Daily Limit Exceeded")
        }
    }
}

/// Throws `error` for the first `failures` executions (every one when nil),
/// then succeeds; records each execution's message ID.
/// `@unchecked Sendable`: `lock` guards `_executedMessageIds`; the other
/// stored properties are immutable.
private final class TransientFailureActionExecutor: ActionExecutorProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private let error: Error
    private let failures: Int?
    private let beforeThrowing: (@Sendable () -> Void)?
    private var _executedMessageIds: [String] = []

    init(error: Error, failures: Int? = nil, beforeThrowing: (@Sendable () -> Void)? = nil) {
        self.error = error
        self.failures = failures
        self.beforeThrowing = beforeThrowing
    }

    var executedMessageIds: [String] {
        lock.withLock { _executedMessageIds }
    }

    func execute(
        type: PendingAction.ActionType,
        messageId: String?,
        sourceConversationId: UUID?,
        payload: PendingActionPayload?
    ) async throws {
        let count = lock.withLock { () -> Int in
            _executedMessageIds.append(messageId ?? "")
            return _executedMessageIds.count
        }
        if let failures, count > failures { return }
        beforeThrowing?()
        throw error
    }
}

/// Records each transient wait. Returns at once without firing the timer, or,
/// with `blocks`, holds it until `releaseAll` (still without firing it). Waits
/// are bounded by a deadline, so a revert that never schedules fails the test
/// instead of hanging it.
private actor TransientRetryRecorder {
    // The actor serializes `scheduledDelays` and `held`.
    private(set) var scheduledDelays: [TimeInterval] = []
    private let blocks: Bool
    private var held: [CheckedContinuation<Bool, Never>] = []

    init(blocks: Bool = false) {
        self.blocks = blocks
    }

    func record(delay: TimeInterval) async -> Bool {
        scheduledDelays.append(delay)
        guard blocks else { return false }
        return await withCheckedContinuation { held.append($0) }
    }

    func releaseAll() {
        held.forEach { $0.resume(returning: false) }
        held.removeAll()
    }

    func waitUntilScheduled(count: Int, timeout: TimeInterval = 2) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while scheduledDelays.count < count {
            guard Date() < deadline else {
                XCTFail("Expected \(count) transient waits, saw \(scheduledDelays.count)")
                return
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}

private actor ControlledRetrySleeper {
    private(set) var scheduledDelays: [TimeInterval] = []
    private var didSchedule = false
    private var scheduleWaiters: [CheckedContinuation<Void, Never>] = []
    private var sleepContinuation: CheckedContinuation<Bool, Never>?

    func sleep(for delay: TimeInterval) async -> Bool {
        scheduledDelays.append(delay)
        didSchedule = true
        let waiters = scheduleWaiters
        scheduleWaiters.removeAll(keepingCapacity: false)
        waiters.forEach { $0.resume() }

        return await withCheckedContinuation { continuation in
            sleepContinuation = continuation
        }
    }

    func waitUntilScheduled() async {
        guard !didSchedule else { return }
        await withCheckedContinuation { continuation in
            scheduleWaiters.append(continuation)
        }
    }

    func resume() {
        sleepContinuation?.resume(returning: true)
        sleepContinuation = nil
    }
}

private actor QuotaRetryScheduleRecorder {
    private(set) var scheduledDelays: [TimeInterval] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func recordAndCancel(delay: TimeInterval) -> Bool {
        scheduledDelays.append(delay)
        let currentWaiters = waiters
        waiters.removeAll(keepingCapacity: false)
        currentWaiters.forEach { $0.resume() }
        return false
    }

    func waitUntilScheduled(count: Int = 1) async {
        guard scheduledDelays.count < count else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}

private final class RecordingActionExecutor: ActionExecutorProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var _executedMessageIds: [String] = []

    var executedMessageIds: [String] {
        lock.withLock { _executedMessageIds }
    }

    func execute(
        type: PendingAction.ActionType,
        messageId: String?,
        sourceConversationId: UUID?,
        payload: PendingActionPayload?
    ) async throws {
        if let messageId {
            lock.withLock { _executedMessageIds.append(messageId) }
        }
    }
}

private final class ExecutionFieldsRecordingActionExecutor: ActionExecutorProtocol, @unchecked Sendable {
    struct Execution: Equatable {
        let type: PendingAction.ActionType
        let messageId: String?
        let sourceConversationId: UUID?
        let payloadMessageIds: [String]?
    }

    private let lock = NSLock()
    private var _executions: [Execution] = []

    var executions: [Execution] {
        lock.withLock { _executions }
    }

    func execute(
        type: PendingAction.ActionType,
        messageId: String?,
        sourceConversationId: UUID?,
        payload: PendingActionPayload?
    ) async throws {
        let execution = Execution(
            type: type,
            messageId: messageId,
            sourceConversationId: sourceConversationId,
            payloadMessageIds: payload?.messageIds
        )
        lock.withLock { _executions.append(execution) }
    }
}

private actor LeaseObservingActionExecutor: ActionExecutorProtocol {
    private let coordinator: SyncRunCoordinator
    private let lifecycleProbe: PendingActionLifecycleProbe

    private(set) var executedMessageIds: [String] = []
    private(set) var mutationRunWasActiveAtEntry: Bool?

    init(
        coordinator: SyncRunCoordinator,
        lifecycleProbe: PendingActionLifecycleProbe
    ) {
        self.coordinator = coordinator
        self.lifecycleProbe = lifecycleProbe
    }

    func execute(
        type: PendingAction.ActionType,
        messageId: String?,
        sourceConversationId: UUID?,
        payload: PendingActionPayload?
    ) async throws {
        guard let mutationRun = await lifecycleProbe.retryMutationRun else {
            return
        }

        mutationRunWasActiveAtEntry = await coordinator.isActiveRun(mutationRun)
        if let messageId {
            executedMessageIds.append(messageId)
        }
    }
}

private actor PendingActionLifecycleProbe {
    enum StoreGeneration: Equatable {
        case original
        case replacement
    }

    private var storeGeneration: StoreGeneration = .original
    private var didObserveScheduledProcessingWait = false
    private var scheduledProcessingWaiters: [CheckedContinuation<Void, Never>] = []
    private var didPauseAfterFirstScheduledProcessingRun = false
    private var firstScheduledProcessingRunPauseWaiters: [CheckedContinuation<Void, Never>] = []
    private var firstScheduledProcessingRunResumeContinuation: CheckedContinuation<Void, Never>?
    private var didPauseAfterLocalModificationClearStagedChanges = false
    private var localModificationClearStageWaiters: [CheckedContinuation<Void, Never>] = []
    private var localModificationClearResumeContinuation: CheckedContinuation<Void, Never>?
    private(set) var contextCreationGenerations: [StoreGeneration] = []
    private(set) var retryMutationRun: SyncRun?

    func recordScheduledProcessingWait() {
        didObserveScheduledProcessingWait = true
        let waiters = scheduledProcessingWaiters
        scheduledProcessingWaiters.removeAll(keepingCapacity: false)
        waiters.forEach { $0.resume() }
    }

    func waitUntilScheduledProcessingWaits() async {
        guard !didObserveScheduledProcessingWait else { return }
        await withCheckedContinuation { continuation in
            scheduledProcessingWaiters.append(continuation)
        }
    }

    func replaceStoreGeneration() {
        storeGeneration = .replacement
    }

    func recordScheduledProcessingContextCreation() {
        contextCreationGenerations.append(storeGeneration)
    }

    func recordRetryMutationRun(_ syncRun: SyncRun) {
        retryMutationRun = syncRun
    }

    func pauseAfterFirstScheduledProcessingRun() async {
        guard !didPauseAfterFirstScheduledProcessingRun else { return }
        didPauseAfterFirstScheduledProcessingRun = true

        let waiters = firstScheduledProcessingRunPauseWaiters
        firstScheduledProcessingRunPauseWaiters.removeAll(keepingCapacity: false)
        waiters.forEach { $0.resume() }

        await withCheckedContinuation { continuation in
            firstScheduledProcessingRunResumeContinuation = continuation
        }
    }

    func waitUntilFirstScheduledProcessingRunPauses() async {
        guard !didPauseAfterFirstScheduledProcessingRun else { return }
        await withCheckedContinuation { continuation in
            firstScheduledProcessingRunPauseWaiters.append(continuation)
        }
    }

    func resumeFirstScheduledProcessingRun() {
        firstScheduledProcessingRunResumeContinuation?.resume()
        firstScheduledProcessingRunResumeContinuation = nil
    }

    func pauseAfterLocalModificationClearStagesChanges() async {
        guard !didPauseAfterLocalModificationClearStagedChanges else { return }
        didPauseAfterLocalModificationClearStagedChanges = true

        let waiters = localModificationClearStageWaiters
        localModificationClearStageWaiters.removeAll(keepingCapacity: false)
        waiters.forEach { $0.resume() }

        await withCheckedContinuation { continuation in
            localModificationClearResumeContinuation = continuation
        }
    }

    func waitUntilLocalModificationClearStagesChanges() async {
        guard !didPauseAfterLocalModificationClearStagedChanges else { return }
        await withCheckedContinuation { continuation in
            localModificationClearStageWaiters.append(continuation)
        }
    }

    func resumeLocalModificationClear() {
        localModificationClearResumeContinuation?.resume()
        localModificationClearResumeContinuation = nil
    }
}

private actor SuspendedCancellableActionExecutor: ActionExecutorProtocol {
    private var didStart = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var wasCancelled = false
    private(set) var executeCallCount = 0

    func waitUntilStarted() async {
        guard !didStart else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func execute(
        type: PendingAction.ActionType,
        messageId: String?,
        sourceConversationId: UUID?,
        payload: PendingActionPayload?
    ) async throws {
        executeCallCount += 1
        guard executeCallCount == 1 else { return }

        didStart = true
        let waiters = startWaiters
        startWaiters.removeAll(keepingCapacity: false)
        waiters.forEach { $0.resume() }

        do {
            try await Task.sleep(nanoseconds: 60_000_000_000)
        } catch is CancellationError {
            wasCancelled = true
            throw CancellationError()
        }
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _isSet = false

    var isSet: Bool {
        lock.withLock { _isSet }
    }

    func set() {
        lock.withLock { _isSet = true }
    }
}

private final class AlwaysConnectedNetworkMonitor: NetworkMonitorProtocol {
    var isConnected: Bool { true }
    var onConnectivityChange: ((Bool) -> Void)?
    func start() {}
    func stop() {}
}

/// Fails the listed messages that many times each, then succeeds; records
/// each execution's message ID.
/// `@unchecked Sendable`: `lock` guards both mutable properties.
private final class ScriptedTransientActionExecutor: ActionExecutorProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var remainingFailures: [String: Int]
    private var _executedMessageIds: [String] = []

    init(failuresByMessageID: [String: Int]) {
        remainingFailures = failuresByMessageID
    }

    var executedMessageIds: [String] {
        lock.withLock { _executedMessageIds }
    }

    func execute(
        type: PendingAction.ActionType,
        messageId: String?,
        sourceConversationId: UUID?,
        payload: PendingActionPayload?
    ) async throws {
        let id = messageId ?? ""
        let fails = lock.withLock { () -> Bool in
            _executedMessageIds.append(id)
            guard let left = remainingFailures[id], left > 0 else { return false }
            remainingFailures[id] = left - 1
            return true
        }
        if fails { throw APIError.serverError(503) }
    }
}

/// Connected, except that after `reportOfflineOnceThenReconnect` the next
/// read of `isConnected` answers false and then reports the path back
/// through the connectivity handler, as a flap during a request does.
/// `@unchecked Sendable`: `lock` guards both mutable properties.
private final class FlappingNetworkMonitor: NetworkMonitorProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var offlineReadPending = false
    private var handler: ((Bool) -> Void)?

    var isConnected: Bool {
        let (wasPending, handler) = lock.withLock { () -> (Bool, ((Bool) -> Void)?) in
            let wasPending = offlineReadPending
            offlineReadPending = false
            return (wasPending, self.handler)
        }
        guard wasPending else { return true }
        handler?(true)
        return false
    }

    var onConnectivityChange: ((Bool) -> Void)? {
        get { lock.withLock { handler } }
        set { lock.withLock { handler = newValue } }
    }

    func start() {}
    func stop() {}

    func reportOfflineOnceThenReconnect() {
        lock.withLock { offlineReadPending = true }
    }
}

private final class NeverConnectedNetworkMonitor: NetworkMonitorProtocol {
    var isConnected: Bool { false }
    var onConnectivityChange: ((Bool) -> Void)?
    func start() {}
    func stop() {}
}

private final class ControllableNetworkMonitor: NetworkMonitorProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var connected: Bool
    private var connectivityHandler: ((Bool) -> Void)?

    init(isConnected: Bool) {
        connected = isConnected
    }

    var isConnected: Bool {
        lock.withLock { connected }
    }

    var onConnectivityChange: ((Bool) -> Void)? {
        get { lock.withLock { connectivityHandler } }
        set { lock.withLock { connectivityHandler = newValue } }
    }

    func start() {}
    func stop() {}

    func setConnected(_ isConnected: Bool) {
        let handler = lock.withLock { () -> ((Bool) -> Void)? in
            guard connected != isConnected else { return nil }
            connected = isConnected
            return connectivityHandler
        }
        handler?(isConnected)
    }
}
