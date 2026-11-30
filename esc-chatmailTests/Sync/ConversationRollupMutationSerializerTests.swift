import CoreData
import XCTest
@testable import esc_chatmail

/// Fixtures, saves, and assertions go through a main-queue context from
/// `TestCoreDataStack.makeMainQueueViewContext()`, never `stack.viewContext`,
/// which is private-queue. The test bodies use it directly, so `@MainActor` on
/// the class is what puts those accesses on-queue; see that helper for what the
/// private-queue shape races.
///
/// HONEST SCOPE: no test here can reproduce that race on demand. With
/// `-com.apple.CoreData.ConcurrencyDebug 1` the old shape traps and this shape
/// runs clean.
@MainActor
final class ConversationRollupMutationSerializerTests: XCTestCase {
    func testSyncMutationRestoresNewerReadStateForStaleRegisteredMessage() async throws {
        let stack = TestCoreDataStack()
        let viewContext = stack.makeMainQueueViewContext()
        let conversation = ConversationBuilder()
            .visible()
            .withUnreadCount(1)
            .build(in: viewContext)
        let inboxLabel = LabelBuilder().inbox().build(in: viewContext)
        let message = MessageBuilder()
            .withId("stale-registered-sync-message")
            .unread()
            .inConversation(conversation)
            .build(in: viewContext)
        message.addToLabels(inboxLabel)
        try viewContext.save()

        let conversationObjectID = conversation.objectID
        let messageObjectID = message.objectID
        let syncContext = stack.newBackgroundContext()
        await syncContext.perform {
            _ = try? syncContext.existingObject(with: conversationObjectID) as? Conversation
            _ = try? syncContext.existingObject(with: messageObjectID) as? Message
        }

        message.isUnread = false
        message.localModifiedAt = Date()
        conversation.inboxUnreadCount = 0
        try viewContext.save()

        let serializer = ConversationRollupMutationSerializer()
        let unreadSeenByRollup = try await serializer.performThrowingSyncMutation(
            conversationIDs: [conversationObjectID],
            in: syncContext
        ) {
            try await syncContext.perform {
                guard let staleConversation = try syncContext.existingObject(
                    with: conversationObjectID
                ) as? Conversation,
                      let staleMessage = try syncContext.existingObject(
                        with: messageObjectID
                      ) as? Message else {
                    throw ConversationRollupMutationSerializerTestError.missingObject
                }

                staleConversation.inboxUnreadCount = staleMessage.isUnread ? 1 : 0
                try syncContext.save()
                return staleMessage.isUnread
            }
        }

        XCTAssertFalse(unreadSeenByRollup)

        let verificationContext = stack.newBackgroundContext()
        let durableState = await verificationContext.perform {
            let durableConversation = try? verificationContext.existingObject(
                with: conversationObjectID
            ) as? Conversation
            let durableMessage = try? verificationContext.existingObject(
                with: messageObjectID
            ) as? Message
            return (durableMessage?.isUnread, durableConversation?.inboxUnreadCount)
        }
        XCTAssertEqual(durableState.0, false)
        XCTAssertEqual(durableState.1, 0)
    }

    /// A message the sync context never loaded has nothing stale to correct:
    /// it reads the store's values when read. The newer local read state is
    /// asked of the store as values, and only messages the sync context holds
    /// loaded are corrected, so this one stays out of the sync context.
    ///
    /// Revert-check: `registeredObject(for:)` in
    /// `ConversationRollupMutationSerializer.preserveNewerLocalReadState`.
    /// With `existingObject(with:)` every message of the conversation with a
    /// local change is registered (and loaded) in the sync context.
    func testSyncMutation_leavesAMessageTheSyncContextNeverLoadedUnregistered() async throws {
        let stack = TestCoreDataStack(storeKind: .sqlite)
        let viewContext = stack.makeMainQueueViewContext()
        let conversation = ConversationBuilder().visible().build(in: viewContext)
        let message = MessageBuilder()
            .withId("read-elsewhere")
            .unread()
            .inConversation(conversation)
            .build(in: viewContext)
        message.isUnread = false
        message.localModifiedAt = Date()
        try viewContext.save()
        let conversationObjectID = conversation.objectID
        let messageObjectID = message.objectID

        // Keeps what it registers: a context holds a row it has not changed
        // weakly, so a message the check loaded and let go of would read as
        // never registered (`ScaleHubFaultTests.makeContextUnderTest`).
        let syncContext = stack.newBackgroundContext()
        syncContext.performAndWait { syncContext.retainsRegisteredObjects = true }
        let registered = try await ConversationRollupMutationSerializer().performThrowingSyncMutation(
            conversationIDs: [conversationObjectID],
            in: syncContext
        ) {
            await syncContext.perform { syncContext.registeredObject(for: messageObjectID) != nil }
        }

        XCTAssertFalse(registered, "The read-state check loaded a message the sync context never had")
    }

    func testThrowingMutationReleasesConversationTail() async throws {
        let serializer = ConversationRollupMutationSerializer()
        let (stack, conversationID) = try makeConversationObjectID()
        defer { withExtendedLifetime(stack) {} }

        do {
            _ = try await serializer.performThrowingAnchoredSendMutation(
                conversationIDs: [conversationID]
            ) { () async throws -> Bool in
                throw ConversationRollupMutationSerializerTestError.expectedFailure
            }
            XCTFail("Expected the serialized operation to throw")
        } catch ConversationRollupMutationSerializerTestError.expectedFailure {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let didRunNextMutation = await serializer.performConversationMutation(
            conversationIDs: [conversationID]
        ) {
            true
        }
        XCTAssertTrue(didRunNextMutation)
    }

    func testCancelledQueuedThrowingMutationSkipsOperationAndReleasesConversationTail() async throws {
        let serializer = ConversationRollupMutationSerializer()
        let (stack, conversationID) = try makeConversationObjectID()
        defer { withExtendedLifetime(stack) {} }
        let firstMutationStarted = SerializerTestGate()
        let allowFirstMutationToFinish = SerializerTestGate()
        let cancelledMutationProbe = SerializerTestProbe()

        let firstTask = Task {
            await serializer.performConversationMutation(conversationIDs: [conversationID]) {
                await firstMutationStarted.open()
                await allowFirstMutationToFinish.wait()
            }
        }
        await firstMutationStarted.wait()

        let cancelledTask = Task {
            try await serializer.performThrowingAnchoredSendMutation(
                conversationIDs: [conversationID]
            ) {
                await cancelledMutationProbe.recordRun()
                return true
            }
        }
        cancelledTask.cancel()

        await allowFirstMutationToFinish.open()
        await firstTask.value

        do {
            _ = try await cancelledTask.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let cancelledMutationDidRun = await cancelledMutationProbe.didRun()
        XCTAssertFalse(cancelledMutationDidRun)

        let didRunNextMutation = await serializer.performConversationMutation(
            conversationIDs: [conversationID]
        ) {
            true
        }
        XCTAssertTrue(didRunNextMutation)
    }

    /// A conversation's permanent objectID, the key its turn is asked for by, with the stack
    /// that issued it, which the caller keeps alive while it uses the ID.
    private func makeConversationObjectID() throws -> (TestCoreDataStack, NSManagedObjectID) {
        let stack = TestCoreDataStack()
        let viewContext = stack.makeMainQueueViewContext()
        let conversation = ConversationBuilder().visible().build(in: viewContext)
        try viewContext.obtainPermanentIDs(for: [conversation])
        return (stack, conversation.objectID)
    }

    func testCleanupSensitiveMaintenanceWaitsForOptimisticCreation() async throws {
        let serializer = ConversationRollupMutationSerializer()
        let optimisticCreationStarted = SerializerTestGate()
        let allowOptimisticCreationToFinish = SerializerTestGate()
        let maintenanceWasEnqueued = SerializerTestGate()
        let maintenanceProbe = SerializerTestProbe()

        let optimisticCreation = Task {
            try await serializer.performThrowingCleanupSensitiveMutation {
                await optimisticCreationStarted.open()
                await allowOptimisticCreationToFinish.wait()
                return true
            }
        }
        await optimisticCreationStarted.wait()

        let maintenance = Task {
            await serializer.performCleanupSensitiveMutation(
                onEnqueued: {
                    await maintenanceWasEnqueued.open()
                }
            ) {
                await maintenanceProbe.recordRun()
            }
        }

        // The enqueue callback runs only after maintenance has installed its
        // tail behind the in-flight optimistic transaction. This avoids timing-
        // based assertions while proving the shared key spans an awaited body.
        await maintenanceWasEnqueued.wait()
        let maintenanceRanBeforeOptimisticSave = await maintenanceProbe.didRun()
        XCTAssertFalse(maintenanceRanBeforeOptimisticSave)

        await allowOptimisticCreationToFinish.open()
        let optimisticCreationSucceeded = try await optimisticCreation.value
        XCTAssertTrue(optimisticCreationSucceeded)
        await maintenance.value
        let maintenanceEventuallyRan = await maintenanceProbe.didRun()
        XCTAssertTrue(maintenanceEventuallyRan)
    }
}

private actor SerializerTestGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        guard !isOpen else { return }
        isOpen = true
        let currentWaiters = waiters
        waiters.removeAll()
        currentWaiters.forEach { $0.resume() }
    }
}

private actor SerializerTestProbe {
    private var operationDidRun = false

    func recordRun() {
        operationDidRun = true
    }

    func didRun() -> Bool {
        operationDidRun
    }
}

private enum ConversationRollupMutationSerializerTestError: Error {
    case expectedFailure
    case missingObject
}
