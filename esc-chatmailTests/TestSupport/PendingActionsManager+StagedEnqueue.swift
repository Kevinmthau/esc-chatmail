import CoreData
@testable import esc_chatmail

/// How a test queues a pending action: the way `MessageActions` does, which
/// is now the only way the app queues one.
///
/// Until 2026-11-29 the manager had enqueues of its own,
/// `queueAction(type:messageId:payload:)` and
/// `queueConversationAction(type:sourceConversationId:messageIds:)`, which
/// took the exclusive run and inserted the row in a view-context save of
/// their own. Nothing in the app called them since the row moved into the
/// save of the change it describes (architecture review 2026-11,
/// outbound-and-actions#4), so they were removed (concurrency-model#3), and
/// the suites that used them to put a row in the queue and start processing
/// went through a path the app no longer has.
///
/// This takes `MessageActions`' path, step for step:
/// `makeAccountWorkRequest()` (unless the test hands one in, to stamp it
/// before a transition), `acquireAccountWorkLease(kind: .pendingActions,
/// for:)`, the `isActiveRun` check `MessageActions.ownsAccountWork` makes,
/// the row staged by `PendingActionEnqueue` (the code `MessageActions`
/// calls, not a copy of it) in a background context of the manager's stack
/// and saved there, rolled back if the save fails, the manager told through
/// its `within:` witness only after that save, and `endRun`. It takes no
/// conversation's turn (`ConversationRollupMutationSerializer`): it changes
/// no conversation, and the turn orders `MessageActions`' changes against
/// sync's, which the manager neither sees nor needs.
///
/// `nonisolated`, because `MessageActions` calls the manager from outside it.
extension PendingActionsManager {
    /// What became of a staged enqueue, for a test that asserts a refusal.
    enum StagedEnqueueResult: Equatable {
        /// The row was committed and the manager was told.
        case queued
        /// No lease: the request was stamped before an account transition,
        /// or one is under way. Nothing was written.
        case leaseRefused
        /// The save failed and was rolled back. The manager was not told.
        case saveFailed
    }

    /// Queues one message's action as `MessageActions` does.
    @discardableResult
    nonisolated func queueStagedAction(
        type: PendingAction.ActionType,
        messageId: String,
        accountWorkRequest: AccountWorkRequest? = nil
    ) async -> StagedEnqueueResult {
        let coordinator = await syncRunCoordinator
        guard let lease = await Self.acquireStagedEnqueueLease(
            from: coordinator,
            request: accountWorkRequest
        ) else {
            return .leaseRefused
        }

        let context = await coreDataStack.newBackgroundContext()
        let staged: PendingActionEnqueue.StagedMessageAction? = await context.perform {
            let staged = PendingActionEnqueue.stageMessageAction(
                type: type,
                messageId: messageId,
                createdAt: Date(),
                in: context
            )
            guard context.saveOrLog(operation: "test: queue \(type.rawValue)") else {
                context.rollback()
                return nil
            }
            return staged
        }
        guard let staged else {
            await coordinator.endRun(lease)
            return .saveFailed
        }

        await queueAction(staged, within: lease)
        await coordinator.endRun(lease)
        return .queued
    }

    /// Queues a conversation-wide action as `MessageActions` does.
    @discardableResult
    nonisolated func queueStagedConversationAction(
        type: PendingAction.ActionType,
        sourceConversationId: UUID,
        messageIds: [String],
        accountWorkRequest: AccountWorkRequest? = nil
    ) async -> StagedEnqueueResult {
        let coordinator = await syncRunCoordinator
        guard let lease = await Self.acquireStagedEnqueueLease(
            from: coordinator,
            request: accountWorkRequest
        ) else {
            return .leaseRefused
        }

        let context = await coreDataStack.newBackgroundContext()
        let staged: PendingActionEnqueue.StagedConversationAction? = await context.perform {
            let staged = PendingActionEnqueue.stageConversationAction(
                type: type,
                sourceConversationId: sourceConversationId,
                messageIds: messageIds,
                createdAt: Date(),
                in: context
            )
            guard context.saveOrLog(operation: "test: queue \(type.rawValue)") else {
                context.rollback()
                return nil
            }
            return staged
        }
        guard let staged else {
            await coordinator.endRun(lease)
            return .saveFailed
        }

        await queueConversationAction(staged, within: lease)
        await coordinator.endRun(lease)
        return .queued
    }

    /// `MessageActions.performAccountWork`'s lease, then
    /// `MessageActions.ownsAccountWork`'s check of it. A lease that fails
    /// the check is released.
    private static func acquireStagedEnqueueLease(
        from coordinator: SyncRunCoordinator,
        request handedInRequest: AccountWorkRequest?
    ) async -> SyncRun? {
        let request: AccountWorkRequest?
        if let handedInRequest {
            request = handedInRequest
        } else {
            request = await coordinator.makeAccountWorkRequest()
        }
        guard let request,
              let lease = await coordinator.acquireAccountWorkLease(kind: .pendingActions, for: request) else {
            return nil
        }
        guard await coordinator.isActiveRun(lease) else {
            await coordinator.endRun(lease)
            return nil
        }
        return lease
    }
}
