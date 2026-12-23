import Foundation
import CoreData

/// Extension containing query methods for PendingActionsManager.
///
/// Caller-initiated reads and mutations are generation-stamped so work that
/// was requested for an old account cannot resume against a replacement
/// persistent store after teardown.
extension PendingActionsManager {

    private func withPendingActionRun<Result>(
        for accountWorkRequest: AccountWorkRequest,
        operation: (SyncRun) async -> Result
    ) async -> Result? {
        guard let syncRun = await syncRunCoordinator.acquireRun(
            kind: .pendingActions,
            for: accountWorkRequest
        ) else {
            return nil
        }

        let result = await operation(syncRun)
        await syncRunCoordinator.endRun(syncRun)
        return result
    }

    /// Returns the count of pending or failed actions that haven't exceeded retry limit.
    public func pendingActionCount() async -> Int {
        guard let accountWorkRequest = await syncRunCoordinator.makeAccountWorkRequest() else {
            return 0
        }
        return await pendingActionCount(accountWorkRequest: accountWorkRequest)
    }

    func pendingActionCount(accountWorkRequest: AccountWorkRequest) async -> Int {
        await withPendingActionRun(for: accountWorkRequest) { syncRun in
            await self.pendingActionCount(within: syncRun)
        } ?? 0
    }

    private func pendingActionCount(within syncRun: SyncRun) async -> Int {
        guard await syncRunCoordinator.isActiveRun(syncRun) else { return 0 }

        let context = coreDataStack.newBackgroundContext()
        return await context.perform {
            let request = NSFetchRequest<NSNumber>(entityName: "PendingAction")
            request.predicate = NSPredicate(format: "status == %@ OR status == %@", "pending", "failed")
            request.resultType = .countResultType

            do {
                return try context.fetch(request).first?.intValue ?? 0
            } catch {
                Log.error("Failed to count pending actions", category: .sync, error: error)
                return 0
            }
        }
    }

    // MARK: - Abandoned Action Queries

    /// Returns all permanently failed (abandoned) actions.
    public func fetchAbandonedActions() async -> [AbandonedActionInfo] {
        guard let accountWorkRequest = await syncRunCoordinator.makeAccountWorkRequest() else {
            return []
        }
        return await fetchAbandonedActions(accountWorkRequest: accountWorkRequest)
    }

    /// Reads under the non-exclusive lease, unlike the other queries here:
    /// the conversation list's banner re-reads after every sync, and the
    /// exclusive run would park behind a sync and then hold the boundary a
    /// starting foreground sync or BGTask run needs. The lease is still
    /// refused once an account transition starts, and teardown drains it.
    func fetchAbandonedActions(
        accountWorkRequest: AccountWorkRequest
    ) async -> [AbandonedActionInfo] {
        guard let lease = await syncRunCoordinator.acquireAccountWorkLease(
            kind: .pendingActions,
            for: accountWorkRequest
        ) else {
            return []
        }
        let actions = await fetchAbandonedActions(within: lease)
        await syncRunCoordinator.endRun(lease)
        return actions
    }

    private func fetchAbandonedActions(
        within syncRun: SyncRun
    ) async -> [AbandonedActionInfo] {
        guard await syncRunCoordinator.isActiveRun(syncRun) else { return [] }

        let context = coreDataStack.newBackgroundContext()
        return await context.perform {
            let request = NSFetchRequest<PendingAction>(entityName: "PendingAction")
            request.predicate = NSPredicate(format: "status == %@", "abandoned")
            request.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: false)]

            do {
                let actions = try context.fetch(request)
                return actions.compactMap { action -> AbandonedActionInfo? in
                    guard let actionType = action.actionTypeEnum,
                          let createdAt = action.value(forKey: "createdAt") as? Date else {
                        return nil
                    }
                    return AbandonedActionInfo(
                        id: action.objectID,
                        actionType: actionType,
                        messageId: action.messageIdValue,
                        conversationId: action.conversationIdValue,
                        createdAt: createdAt,
                        retryCount: Int(action.retryCountValue)
                    )
                }
            } catch {
                Log.error("Failed to fetch abandoned actions", category: .sync, error: error)
                return []
            }
        }
    }

    /// Retries all abandoned actions by resetting their status and retry count.
    public func retryAllAbandonedActions() async {
        guard let accountWorkRequest = await syncRunCoordinator.makeAccountWorkRequest() else {
            return
        }
        await retryAllAbandonedActions(accountWorkRequest: accountWorkRequest)
    }

    func retryAllAbandonedActions(accountWorkRequest: AccountWorkRequest) async {
        let didReset = await withPendingActionRun(for: accountWorkRequest) { syncRun in
            let didReset = await self.resetAllAbandonedActions(within: syncRun)
            if didReset {
                await self.lifecycleHooks.retryMutationDidResetAction?(syncRun)
            }
            return didReset
        } ?? false

        // Processing acquires its own cancellable run. Start it only after the
        // mutation lease has been released to avoid recursive acquisition.
        // The user asked for it now: a transient backoff does not hold it.
        if didReset {
            resetTransientRetryBackoff()
            await processAllPendingActions()
        }
    }

    private func resetAllAbandonedActions(within syncRun: SyncRun) async -> Bool {
        guard await syncRunCoordinator.isActiveRun(syncRun) else { return false }

        let context = coreDataStack.newBackgroundContext()
        return await context.perform {
            let request = NSFetchRequest<PendingAction>(entityName: "PendingAction")
            request.predicate = NSPredicate(format: "status == %@", "abandoned")

            do {
                let actions = try context.fetch(request)
                for action in actions {
                    action.setValue("pending", forKey: "status")
                    action.setValue(Int16(0), forKey: "retryCount")
                }
                try context.save()
                Log.info("Reset \(actions.count) abandoned actions for retry", category: .sync)
                return true
            } catch {
                Log.error("Failed to retry all abandoned actions", category: .sync, error: error)
                return false
            }
        }
    }

    /// Dismisses (deletes) all abandoned actions permanently.
    public func dismissAllAbandonedActions() async {
        guard let accountWorkRequest = await syncRunCoordinator.makeAccountWorkRequest() else {
            return
        }
        await dismissAllAbandonedActions(accountWorkRequest: accountWorkRequest)
    }

    func dismissAllAbandonedActions(accountWorkRequest: AccountWorkRequest) async {
        _ = await withPendingActionRun(for: accountWorkRequest) { syncRun in
            await self.dismissAllAbandonedActions(within: syncRun)
        }
    }

    private func dismissAllAbandonedActions(within syncRun: SyncRun) async {
        guard await syncRunCoordinator.isActiveRun(syncRun) else { return }

        let context = coreDataStack.newBackgroundContext()
        await context.perform {
            let request = NSFetchRequest<PendingAction>(entityName: "PendingAction")
            request.predicate = NSPredicate(format: "status == %@", "abandoned")

            do {
                let actions = try context.fetch(request)
                for action in actions {
                    context.delete(action)
                }
                try context.save()
                Log.info("Dismissed \(actions.count) abandoned actions", category: .sync)
            } catch {
                Log.error("Failed to dismiss all abandoned actions", category: .sync, error: error)
            }
        }
    }
}

// MARK: - Abandoned Action Info

/// Lightweight struct for displaying abandoned action information in the UI.
struct AbandonedActionInfo: Identifiable {
    let id: NSManagedObjectID
    let actionType: PendingAction.ActionType
    let messageId: String?
    let conversationId: UUID?
    let createdAt: Date
    let retryCount: Int

    var actionDescription: String {
        switch actionType {
        case .markRead: return "Mark as read"
        case .markUnread: return "Mark as unread"
        case .archive: return "Archive message"
        case .archiveConversation: return "Archive conversation"
        case .star: return "Star message"
        case .unstar: return "Unstar message"
        case .reportSpam: return "Report spam"
        }
    }
}
