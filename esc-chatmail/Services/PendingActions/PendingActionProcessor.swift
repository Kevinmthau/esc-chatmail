import Foundation
import CoreData

/// Whether the pending-action processing loop may continue after an action's
/// outcome. `.stopRun` means either the failure is account-scoped
/// (authentication, revoked credentials, or Gmail quota exhaustion), where
/// every remaining action would fail identically, burning its retry budget
/// toward abandonment for a condition no action caused, or it is transient
/// (`.transientFailure`), which ends the run and leaves the wait to the
/// manager's out-of-run timer.
enum PendingActionRunDisposition {
    case continueRun
    case stopRun(PendingActionRunStopReason)
}

enum PendingActionRunStopReason {
    case authenticationError
    case credentialsRevoked
    case quotaExhausted
    case cancelled
    /// A retryable failure (5xx, rate limit, timeout, a transport error): the
    /// head spent at most one unit of its budget and the run ends, so the
    /// exclusive boundary is free while the manager waits
    /// (`PendingActionsManager.scheduleTransientRetry`). It used to sleep
    /// 2 to 30 s inside the run and go again at once: a minute of 5xx spent
    /// the head's whole budget and abandoned it, then each row behind it,
    /// while foreground sync waited for the run. `retryAfter` is Gmail's
    /// Retry-After, when it gave one. `abandonedHead` is true when that unit
    /// was the head's last; `rowID` is the row that failed. The doubling
    /// belongs to one row: it restarts when the head was abandoned or when a
    /// different row fails (the head before it succeeded or was abandoned).
    case transientFailure(retryAfter: TimeInterval?, abandonedHead: Bool, rowID: NSManagedObjectID)
    /// The path went away under the request: the head was requeued with its
    /// budget untouched and the run ends. No timer: the next connectivity
    /// edge resumes the queue, as it does for a run that starts offline.
    case offline
    /// A retryable failure in a background task's drain
    /// (`PendingActionsManager.drainForBackgroundTask(limit:)`): the head was put back with
    /// its budget untouched and the drain ends, arming nothing. Only the drain asks for it.
    case transientFailureUncounted
}

/// The fields of a `PendingAction` that processing needs, read on the fetching
/// context's queue. The processing loop runs on the manager's actor, which is
/// not that queue, so the managed object itself must not leave `perform`.
struct PendingActionSnapshot {
    let objectID: NSManagedObjectID
    let actionType: PendingAction.ActionType?
    let messageId: String?
    let sourceConversationId: UUID?
    let payloadString: String?
    let retryCount: Int16
    let createdAt: Date

    init(_ action: PendingAction) {
        objectID = action.objectID
        actionType = action.actionTypeEnum
        messageId = action.messageIdValue
        sourceConversationId = action.conversationIdValue
        payloadString = action.payloadValue
        retryCount = action.retryCountValue
        createdAt = action.createdAt
    }
}

/// Extension containing action processing logic for PendingActionsManager.
///
/// This handles the execution of pending actions, including retry logic,
/// status updates, and cleanup of completed actions.
extension PendingActionsManager {

    /// What a run's recovery of interrupted actions did (`recoverStuckProcessingActions(within:)`).
    enum ProcessingRecovery: Equatable {
        case nothingToRecover
        case recovered(Int)
        /// The read or the save failed: a `processing` row may still be the head, and the run
        /// sends nothing rather than pass it.
        case failed
    }

    /// Resets interrupted actions to failed so they are sent again, oldest first.
    func recoverStuckProcessingActions() async {
        guard let syncRun = await acquirePendingActionRun() else { return }
        _ = await recoverStuckProcessingActions(within: syncRun)
        await syncRunCoordinator.endRun(syncRun)
    }

    /// Resets every `processing` row to `failed`, its retry count untouched, so the run sends it
    /// again in its place in the queue. Inside the exclusive pending-actions run nothing else is
    /// processing a row: each run marks, sends and resolves its row before its task returns, and
    /// the boundary is released only after that, and nothing outside the app writes the queue
    /// (no extension shares the store). So a `processing` row here was left by a process that
    /// was killed mid-send, or by a run whose final save failed.
    ///
    /// Until 2026-11-30 only a row attempted more than ten minutes ago was recovered, and every
    /// run in between passed it (`fetchNextPendingAction` reads `pending` and `failed` alone):
    /// the rows behind it were sent first, so a later mark-unread reached Gmail before the
    /// earlier mark-read was sent again, leaving the message read (background-energy#3
    /// review). Sending it again is safe: every action is an idempotent label change, and
    /// none sends (`stuckProcessingPredicate`).
    func recoverStuckProcessingActions(within syncRun: SyncRun) async -> ProcessingRecovery {
        guard await syncRunCoordinator.isActiveRun(syncRun) else { return .nothingToRecover }

        let context = coreDataStack.newBackgroundContext()
        let willSave = lifecycleHooks.processingRecoveryWillSave

        return await context.perform {
            let request = NSFetchRequest<PendingAction>(entityName: "PendingAction")
            request.predicate = Self.stuckProcessingPredicate

            do {
                let stuckActions = try context.fetch(request)
                guard !stuckActions.isEmpty else { return .nothingToRecover }

                for action in stuckActions {
                    action.setValue("failed", forKey: "status")
                }
                try willSave?()
                try context.save()
                Log.warning("Recovered \(stuckActions.count) interrupted pending actions", category: .sync)
                return .recovered(stuckActions.count)
            } catch {
                Log.error("Failed to recover interrupted pending actions", category: .sync, error: error)
                return .failed
            }
        }
    }

    func hasActionsNeedingProcessing(within syncRun: SyncRun) async -> Bool {
        guard await syncRunCoordinator.isActiveRun(syncRun) else { return false }

        let context = coreDataStack.newBackgroundContext()
        let maxRetries = self.maxRetries

        return await context.perform {
            Self.hasActionsNeedingProcessing(in: context, maxRetries: maxRetries)
        }
    }

    private nonisolated static func hasActionsNeedingProcessing(
        in context: NSManagedObjectContext,
        maxRetries: Int
    ) -> Bool {
        let request = NSFetchRequest<NSFetchRequestResult>(entityName: "PendingAction")
        request.predicate = actionsNeedingProcessingPredicate(maxRetries: maxRetries)
        request.fetchLimit = 1

        do {
            return (try context.count(for: request)) > 0
        } catch {
            Log.error("Failed to count pending actions", category: .sync, error: error)
            return false
        }
    }

    private nonisolated static func actionsNeedingProcessingPredicate(maxRetries: Int) -> NSPredicate {
        NSCompoundPredicate(orPredicateWithSubpredicates: [
            NSPredicate(format: "status == %@", "pending"),
            NSCompoundPredicate(andPredicateWithSubpredicates: [
                NSPredicate(format: "status == %@", "failed"),
                NSPredicate(format: "retryCount < %d", maxRetries)
            ]),
            stuckProcessingPredicate
        ])
    }

    /// Every `processing` row, whatever its attempt's date: inside the exclusive run each one was
    /// interrupted (`recoverStuckProcessingActions(within:)`). Until 2026-11-30 it was an age
    /// test (attempted more than ten minutes ago, or never, or dated more than
    /// `WallClockCadence.futureTolerance` ahead of now, gap-wall-clock-time#3), and every run
    /// passed a row inside that window, so the rows behind it were sent first. With no date in
    /// it, a clock set back delays no recovery either.
    ///
    /// What reprocessing a recovered row does: `recoverStuckProcessingActions` sets it `failed`,
    /// spending none of its budget, and the queue runs it again through `ActionExecutor`, whose
    /// seven actions (mark read and unread, archive one or a conversation, star, unstar, report
    /// spam) are each a Gmail `modify` or `batchModify` of labels, and none sends
    /// (`WallClockCadenceTests` runs every one through the executor). Applied twice in a row, a
    /// label change leaves the message as once, and the recovered row is sent before the rows
    /// behind it, so an opposite tap behind it (mark unread after mark read) still lands last.
    /// One window is left: a run whose final save of a row fails goes on to the rows behind it,
    /// and that row is sent again at the next run, after them.
    nonisolated static var stuckProcessingPredicate: NSPredicate {
        NSPredicate(format: "status == %@", "processing")
    }

    /// Fetches the next pending action to process.
    func fetchNextPendingAction(context: NSManagedObjectContext) async -> PendingActionSnapshot? {
        await context.perform {
            let request = NSFetchRequest<PendingAction>(entityName: "PendingAction")
            request.predicate = NSPredicate(
                format: "status == %@ OR (status == %@ AND retryCount < %d)",
                "pending", "failed", self.maxRetries
            )
            request.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: true)]
            request.fetchLimit = 1

            do {
                return try context.fetch(request).first.map(PendingActionSnapshot.init)
            } catch {
                Log.error("Failed to fetch pending actions", category: .sync, error: error)
                return nil  // Will retry on next cycle
            }
        }
    }

    /// The head of the queue as a background drain reads it.
    enum DrainHead {
        case none
        /// The oldest live row is `processing`, which a recovery that succeeded leaves none of.
        case unfinished
        case action(PendingActionSnapshot)
    }

    /// The oldest live row, `processing` included, where `fetchNextPendingAction` passes over
    /// a `processing` row to the rows behind it. A read that fails is `.none`, as there.
    ///
    /// After a recovery that succeeded no row is `processing` (`recoverStuckProcessingActions`),
    /// so the drain meets `.unfinished` only where a run's final save of a row failed in this
    /// run: it is the second guard behind the refusal to run after a failed recovery.
    func fetchDrainHead(context: NSManagedObjectContext) async -> DrainHead {
        await context.perform {
            let request = NSFetchRequest<PendingAction>(entityName: "PendingAction")
            request.predicate = NSPredicate(
                format: "status == %@ OR (status == %@ AND retryCount < %d) OR status == %@",
                "pending", "failed", self.maxRetries, "processing"
            )
            request.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: true)]
            request.fetchLimit = 1

            do {
                guard let head = try context.fetch(request).first else { return .none }
                if head.value(forKey: "status") as? String == "processing" {
                    return .unfinished
                }
                return .action(PendingActionSnapshot(head))
            } catch {
                Log.error("Failed to fetch the pending-action head", category: .sync, error: error)
                return .none
            }
        }
    }

    /// Processes a single pending action and reports whether the processing
    /// run may continue.
    ///
    /// - Parameter transientFailureSpendsBudget: Whether a retryable failure spends a unit of
    ///   the action's budget. False for a background task's drain (Kevin, 2026-11-30): with
    ///   nobody looking, a run of 5xx or timeouts must not abandon an action. A refusal that
    ///   is not retryable (a 4xx) abandons it either way, as before.
    @discardableResult
    func processAction(
        _ action: PendingActionSnapshot,
        context: NSManagedObjectContext,
        transientFailureSpendsBudget: Bool = true
    ) async -> PendingActionRunDisposition {
        let objectID = action.objectID
        let actionType = action.actionType
        let messageId = action.messageId
        let sourceConversationId = action.sourceConversationId
        let payloadString = action.payloadString
        let retryCount = action.retryCount
        let actionCreatedAt = action.createdAt

        // Mark as processing
        await updateActionStatus(objectID: objectID, status: "processing", context: context)

        do {
            let payload = parsePayload(payloadString)

            guard let type = actionType else {
                throw PendingActionError.invalidActionType
            }

            try await actionExecutor.execute(
                type: type,
                messageId: messageId,
                sourceConversationId: sourceConversationId,
                payload: payload
            )

            await updateActionStatus(objectID: objectID, status: "completed", context: context)
            await clearLocalModifications(
                actionType: type,
                messageId: messageId,
                payload: payload,
                completedActionCreatedAt: actionCreatedAt
            )

            Log.diagnostic(
                .pendingActions,
                level: .info,
                "Processed action: \(type.rawValue) for message: \(messageId ?? "N/A")",
                category: .sync
            )
            return .continueRun

        } catch {
            Log.error("Failed to process action: \(error: error)", category: .sync)

            if error is CancellationError || Task.isCancelled {
                // Account teardown cancels the registered processing task.
                // Cancellation is not a verdict on the user's action and must
                // not consume retry budget.
                await updateActionStatus(objectID: objectID, status: "pending", context: context)
                return .stopRun(.cancelled)
            }

            if let apiError = error as? APIError,
               let stopReason = pendingActionRunStopReason(for: apiError) {
                // Account-scoped, not a verdict on this action: requeue it
                // untouched (no retry-budget burn, no abandonment) and stop
                // the run. Authentication recovery or a later quota cycle
                // can retry it under a usable account session.
                Log.warning("Gmail account unavailable - requeueing action and stopping the pending-action run", category: .sync)
                await updateActionStatus(objectID: objectID, status: "pending", context: context)
                return .stopRun(stopReason)
            }

            let shouldRetry = shouldRetryError(error)
            guard shouldRetry else {
                // Not retryable (404, validation): abandoned at once, and the
                // rows behind it go on in this run.
                await handleActionFailure(
                    objectID: objectID,
                    retryCount: retryCount,
                    shouldRetry: false,
                    context: context
                )
                return .continueRun
            }

            guard transientFailureSpendsBudget else {
                // A background drain's attempt: put back untouched, as for the offline case
                // below, and the drain ends with no timer armed.
                await updateActionStatus(objectID: objectID, status: "pending", context: context)
                return .stopRun(.transientFailureUncounted)
            }

            guard networkMonitor.isConnected else {
                // The path went away under the request: not a verdict on the
                // action. Requeue it with its budget untouched.
                await updateActionStatus(objectID: objectID, status: "pending", context: context)
                return .stopRun(.offline)
            }
            // One unit for this run's one attempt, never more: the next
            // attempt waits for the manager's timer, out of the run.
            let abandonedHead = await handleActionFailure(
                objectID: objectID,
                retryCount: retryCount,
                shouldRetry: true,
                context: context
            )
            // Strictly oldest-first: the rows behind the head wait with it,
            // so a later markUnread never overtakes an earlier markRead.
            return .stopRun(.transientFailure(
                retryAfter: Self.retryAfter(of: error),
                abandonedHead: abandonedHead,
                rowID: objectID
            ))
        }
    }

    private nonisolated static func retryAfter(of error: Error) -> TimeInterval? {
        if case .rateLimited(let retryAfter)? = error as? APIError {
            return retryAfter
        }
        return nil
    }

    private func pendingActionRunStopReason(for error: APIError) -> PendingActionRunStopReason? {
        switch error {
        case .authenticationError:
            return .authenticationError
        case .credentialsRevoked:
            return .credentialsRevoked
        case .quotaExhausted:
            return .quotaExhausted
        default:
            return nil
        }
    }

    /// The action's stored JSON payload, typed (`PendingActionPayload`); nil where it has none.
    func parsePayload(_ payloadString: String?) -> PendingActionPayload? {
        PendingActionPayload(json: payloadString)
    }

    /// Updates the status of a pending action.
    func updateActionStatus(objectID: NSManagedObjectID, status: String, context: NSManagedObjectContext) async {
        await context.perform {
            do {
                guard let action = try context.existingObject(with: objectID) as? PendingAction else {
                    Log.warning("PendingAction not found for status update to '\(unredacted: status)'", category: .sync)
                    return
                }
                action.setValue(status, forKey: "status")
                if status == "processing" {
                    action.setValue(Date(), forKey: "lastAttempt")
                }
                try context.save()
            } catch {
                Log.error("Failed to update action status to '\(unredacted: status)'", category: .sync, error: error)
                // Status update failure is non-critical; action will be retried on next cycle
            }
        }
    }

    /// Determines if an error is retryable.
    /// Non-retryable errors (auth failures, not found, validation) should not waste retry attempts.
    private func shouldRetryError(_ error: Error) -> Bool {
        // Validation errors from our own code - never retry
        if error is PendingActionError { return false }

        // APIError decisions come from the canonical mapping on the type.
        if let apiError = error as? APIError {
            return apiError.isRetriableSameRequest
        }

        // For unknown errors, default to retry (conservative approach)
        return true
    }

    /// Handles a failed action by incrementing retry count.
    /// - Parameters:
    ///   - shouldRetry: If false, immediately abandons the action without incrementing retry count
    /// - Returns: Whether the action was abandoned.
    @discardableResult
    func handleActionFailure(objectID: NSManagedObjectID, retryCount: Int16, shouldRetry: Bool, context: NSManagedObjectContext) async -> Bool {
        let shouldNotify = await context.perform {
            do {
                guard let action = try context.existingObject(with: objectID) as? PendingAction else {
                    Log.warning("PendingAction not found for failure handling", category: .sync)
                    return false
                }

                // If error is not retryable, abandon immediately without wasting retry attempts
                if !shouldRetry {
                    action.setValue("abandoned", forKey: "status")
                    Log.warning("Action abandoned (non-retryable error)", category: .sync)
                    try context.save()
                    return true  // Notify UI
                }

                let newRetryCount = retryCount + 1
                action.setValue(newRetryCount, forKey: "retryCount")

                if newRetryCount >= Int16(self.maxRetries) {
                    // Mark as abandoned instead of failed - this is permanent
                    action.setValue("abandoned", forKey: "status")
                    Log.warning("Action permanently failed after \(self.maxRetries) retries - marked as abandoned", category: .sync)
                    try context.save()
                    return true  // Notify UI
                } else {
                    action.setValue("failed", forKey: "status")
                    Log.info("Action will be retried (attempt \(newRetryCount + 1)/\(self.maxRetries))", category: .sync)
                    try context.save()
                    return false
                }
            } catch {
                Log.error("Failed to record action failure", category: .sync, error: error)
                // Failure recording failed; action may be processed again
                return false
            }
        }

        // Post notification on main thread if action was permanently abandoned
        if shouldNotify {
            await MainActor.run {
                NotificationCenter.default.post(name: .pendingActionFailed, object: nil)
            }
        }
        return shouldNotify
    }

    /// Clears local modification flags after successful sync, unless another
    /// live action or a newer optimistic mutation still needs the marker.
    func clearLocalModifications(
        actionType: PendingAction.ActionType,
        messageId: String?,
        payload: PendingActionPayload?,
        completedActionCreatedAt: Date
    ) async {
        let completedTargetIDs = PendingActionTargets.messageIDs(
            actionType: actionType,
            messageId: messageId,
            payload: payload
        )
        guard !completedTargetIDs.isEmpty else { return }

        // This short-lived context uses store-trump only for reconciliation
        // marker clearing. If a newer optimistic mutation commits after the
        // timestamp fetch but before this save, its marker must win instead
        // of being overwritten by the completed action's nil.
        let markerContext = coreDataStack.newBackgroundContext()
        markerContext.mergePolicy = NSMergeByPropertyStoreTrumpMergePolicy

        let stagedChanges = await markerContext.perform {
            do {
                let actionRequest = NSFetchRequest<PendingAction>(entityName: "PendingAction")
                actionRequest.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                    NSPredicate(format: "status IN %@", PendingActionTargets.liveStatuses),
                    NSCompoundPredicate(orPredicateWithSubpredicates: [
                        NSPredicate(format: "messageId IN %@", Array(completedTargetIDs)),
                        NSPredicate(format: "payload != nil")
                    ])
                ])
                actionRequest.fetchBatchSize = 50

                var protectedTargetIDs = Set<String>()
                for action in try markerContext.fetch(actionRequest) {
                    let targetIDs = PendingActionTargets.messageIDs(
                        actionType: action.actionTypeEnum,
                        messageId: action.messageIdValue,
                        payloadString: action.payloadValue
                    )
                    protectedTargetIDs.formUnion(targetIDs.intersection(completedTargetIDs))
                }

                let clearableTargetIDs = completedTargetIDs.subtracting(protectedTargetIDs)
                guard !clearableTargetIDs.isEmpty else { return false }

                let messageRequest = NSFetchRequest<Message>(entityName: "Message")
                messageRequest.predicate = NSPredicate(
                    format: "id IN %@ AND localModifiedAt != nil AND localModifiedAt <= %@",
                    Array(clearableTargetIDs),
                    completedActionCreatedAt as NSDate
                )

                for message in try markerContext.fetch(messageRequest) {
                    message.setValue(nil, forKey: "localModifiedAt")
                }
                return markerContext.hasChanges
            } catch {
                // Failing closed leaves reconciliation protection in place;
                // the 30-minute maxLocalModificationAge staleness escape in
                // HistoryProcessor.hasPendingLocalModification is the backstop
                // if no later scan clears the marker.
                Log.debug("Failed to clear completed pending-action modifications", category: .sync)
                return false
            }
        }

        guard stagedChanges else { return }
        await lifecycleHooks.localModificationClearDidStageChanges?()

        await markerContext.perform {
            // Failing closed leaves reconciliation protection in place; the
            // 30-minute maxLocalModificationAge staleness escape in
            // HistoryProcessor.hasPendingLocalModification is the backstop if
            // no later scan clears the marker.
            _ = markerContext.saveOrLog(
                operation: "clear completed pending-action modifications",
                category: .sync
            )
        }
    }

    /// Cleans up completed actions from the database.
    func cleanupCompletedActions(context: NSManagedObjectContext) async {
        await context.perform {
            let request = NSFetchRequest<PendingAction>(entityName: "PendingAction")
            request.predicate = PendingActionPredicates.completed

            do {
                let completedActions = try context.fetch(request)
                guard !completedActions.isEmpty else { return }

                for action in completedActions {
                    context.delete(action)
                }
                try context.save()
                Log.diagnostic(.pendingActions, "Cleaned up \(completedActions.count) completed actions", category: .sync)
            } catch {
                // Non-critical: cleanup will happen on next cycle
                Log.diagnostic(.pendingActions, "Failed to cleanup completed actions", category: .sync)
            }
        }
    }
}
