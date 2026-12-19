import Foundation
import CoreData

/// Serializes mutations that derive and persist conversation rollups.
///
/// Background sync and user actions use separate Core Data contexts. Chaining
/// operations for every conversation they share prevents a stale rollup save
/// from landing after a newer read-state transaction.
actor ConversationRollupMutationSerializer {
    static let shared = ConversationRollupMutationSerializer()

    /// Cleanup reads a store-wide snapshot before making destructive conversation
    /// decisions. Optimistic-send creation uses the same key so its durable
    /// message + mutation record lands wholly before or wholly after that snapshot.
    private static let cleanupSensitiveMutationKey = "conversation-cleanup-sensitive-mutation"

    private actor CompletionGate {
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

    private struct LocalReadState: @unchecked Sendable {
        let objectID: NSManagedObjectID
        let localModifiedAt: Date
        let isUnread: Bool
    }

    private var tailsByConversationKey: [String: Task<Void, Never>] = [:]
    private var tokensByConversationKey: [String: UUID] = [:]

    /// Where a mutation was asked for, which a stall report names: the file and line of the
    /// call, taken by each entry point's `fileID:` and `line:` defaults, so every call site has
    /// a label of its own and none has to write one. Kept as the literal and the number, and
    /// made into text only when a report is made: every mutation records one.
    struct CallSite: Sendable, CustomStringConvertible {
        let fileID: StaticString
        let line: UInt

        var description: String { "\(fileID):\(line)" }
    }

    private struct QueuedMutation: Sendable {
        let token: UUID
        let site: CallSite
        let queuedAt: ContinuousClock.Instant
    }

    /// Reports a mutation that has waited for its keys' turns longer than the watch's threshold
    /// (architecture review 2026-11, concurrency-model#2, step 3). It only logs.
    private let stallWatch: GateStallWatch
    /// Every mutation queued or running for a key, oldest first: the first holds the key's
    /// turn and the rest wait behind it. For the stall report alone; the order the mutations
    /// run in is `tailsByConversationKey`'s.
    private var queuesByConversationKey: [String: [QueuedMutation]] = [:]

    init(stallWatch: GateStallWatch = .standard) {
        self.stallWatch = stallWatch
    }

    /// The turns of `conversationKeys`: a conversation's key is its objectID's URI
    /// (`conversationKeys(for:)`), the cleanup-sensitive gate's is
    /// `cleanupSensitiveMutationKey`. Private, as `performThrowing` is: every caller asks by
    /// objectID or through a named wrapper, so none builds a key, or names the gate's, itself
    /// (architecture review 2026-11, invariant-enforcement#2). `MessageActions` built its
    /// keys from URIs until 2026-11-29.
    private func perform<Value: Sendable>(
        conversationKeys: Set<String>,
        onEnqueued: (@Sendable () async -> Void)? = nil,
        fileID: StaticString = #fileID,
        line: UInt = #line,
        operation: @escaping @Sendable () async -> Value
    ) async -> Value {
#if DEBUG
        Self.recordOrder(asking: conversationKeys, fileID: fileID, line: line)
        // Read in the caller's task: the operation runs in a task made below, which this
        // awaits, and starts with the caller's holdings handed over to it.
        let callerKey = GateHoldRecord.currentTaskKey()
        let callerHolds = GateHoldRecord.current
        let holdsTurn = Self.holdsAConversationTurn(conversationKeys)
#endif
        guard !conversationKeys.isEmpty else {
            return await operation()
        }

        let previousTasks = conversationKeys.compactMap { tailsByConversationKey[$0] }
        let token = UUID()
        let watch = enqueue(
            token: token,
            site: CallSite(fileID: fileID, line: line),
            keys: conversationKeys,
            waits: !previousTasks.isEmpty
        )
        let task = Task<Value, Never> {
            for previousTask in previousTasks {
                await previousTask.value
            }
            watch?.cancel()
#if DEBUG
            let holdsToken = GateHoldRecord.Token()
            let holds = GateHoldRecord.handedOver(
                callerHolds,
                from: callerKey,
                to: GateHoldRecord.currentTaskKey(),
                holdingTurn: holdsTurn,
                token: holdsToken
            )
            return await GateHoldRecord.withHolds(holds, token: holdsToken) {
                await operation()
            }
#else
            return await operation()
#endif
        }
        let completionTask = Task<Void, Never> {
            _ = await task.value
        }

        for key in conversationKeys {
            tailsByConversationKey[key] = completionTask
            tokensByConversationKey[key] = token
        }
        await onEnqueued?()

        let value = await task.value

        for key in conversationKeys where tokensByConversationKey[key] == token {
            tailsByConversationKey[key] = nil
            tokensByConversationKey[key] = nil
        }
        dequeue(token: token, keys: conversationKeys)

        return value
    }

    private func performThrowing<Value: Sendable>(
        conversationKeys: Set<String>,
        onEnqueued: (@Sendable () async -> Void)? = nil,
        fileID: StaticString = #fileID,
        line: UInt = #line,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
#if DEBUG
        Self.recordOrder(asking: conversationKeys, fileID: fileID, line: line)
#endif
        guard !conversationKeys.isEmpty else {
            try Task.checkCancellation()
            return try await operation()
        }

        let previousTasks = conversationKeys.compactMap { tailsByConversationKey[$0] }
        let token = UUID()
        let watch = enqueue(
            token: token,
            site: CallSite(fileID: fileID, line: line),
            keys: conversationKeys,
            waits: !previousTasks.isEmpty
        )
        let completionGate = CompletionGate()
        let completionTask = Task<Void, Never> {
            await completionGate.wait()
        }

        for key in conversationKeys {
            tailsByConversationKey[key] = completionTask
            tokensByConversationKey[key] = token
        }
        await onEnqueued?()

        do {
            for previousTask in previousTasks {
                await previousTask.value
            }
            watch?.cancel()
            try Task.checkCancellation()
#if DEBUG
            // In the caller's own task: its holdings stay its own, and a turn is added.
            let taskKey = GateHoldRecord.currentTaskKey()
            let holdsToken = GateHoldRecord.Token()
            let holds = GateHoldRecord.handedOver(
                GateHoldRecord.current,
                from: taskKey,
                to: taskKey,
                holdingTurn: Self.holdsAConversationTurn(conversationKeys),
                token: holdsToken
            )
            let value = try await GateHoldRecord.withHolds(holds, token: holdsToken) {
                try await operation()
            }
#else
            let value = try await operation()
#endif
            await completionGate.open()
            releaseTails(for: conversationKeys, token: token)
            return value
        } catch {
            watch?.cancel()
            await completionGate.open()
            releaseTails(for: conversationKeys, token: token)
            throw error
        }
    }

    /// The turns of the given conversations, for a mutation of them outside sync and a send
    /// (`MessageActions`). With no IDs it takes no turn and runs at once.
    func performConversationMutation<Value: Sendable>(
        conversationIDs: Set<NSManagedObjectID>,
        onEnqueued: (@Sendable () async -> Void)? = nil,
        fileID: StaticString = #fileID,
        line: UInt = #line,
        operation: @escaping @Sendable () async -> Value
    ) async -> Value {
        await perform(
            conversationKeys: Self.conversationKeys(for: conversationIDs),
            onEnqueued: onEnqueued,
            fileID: fileID,
            line: line,
            operation: operation
        )
    }

    /// `performConversationMutation` for a caller that must stop on its own cancellation: the
    /// operation runs in the caller's task, so a cancellation reaches it, and a caller cancelled
    /// while queued gets `CancellationError` and the operation never runs. The chat-preview
    /// repair's batch save takes it inside the cleanup-sensitive gate (gate, then turn, as a
    /// send does), and `cancel()` must stop that save as it stops the batch's apply.
    func performThrowingConversationMutation<Value: Sendable>(
        conversationIDs: Set<NSManagedObjectID>,
        onEnqueued: (@Sendable () async -> Void)? = nil,
        fileID: StaticString = #fileID,
        line: UInt = #line,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try await performThrowing(
            conversationKeys: Self.conversationKeys(for: conversationIDs),
            onEnqueued: onEnqueued,
            fileID: fileID,
            line: line,
            operation: operation
        )
    }

    func performCleanupSensitiveMutation<Value: Sendable>(
        onEnqueued: (@Sendable () async -> Void)? = nil,
        fileID: StaticString = #fileID,
        line: UInt = #line,
        operation: @escaping @Sendable () async -> Value
    ) async -> Value {
        await perform(
            conversationKeys: [Self.cleanupSensitiveMutationKey],
            onEnqueued: onEnqueued,
            fileID: fileID,
            line: line,
            operation: operation
        )
    }

    func performThrowingCleanupSensitiveMutation<Value: Sendable>(
        onEnqueued: (@Sendable () async -> Void)? = nil,
        fileID: StaticString = #fileID,
        line: UInt = #line,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try await performThrowing(
            conversationKeys: [Self.cleanupSensitiveMutationKey],
            onEnqueued: onEnqueued,
            fileID: fileID,
            line: line,
            operation: operation
        )
    }

    /// The turns of the conversations an optimistic send may anchor to, for
    /// a caller that already holds the cleanup-sensitive gate
    /// (`GmailSendService.createOptimisticMessage`).
    ///
    /// Archive and Report Spam change a conversation on a background context
    /// inside that conversation's turn. A send that chose the conversation
    /// while one of them was still running read it as it was, anchored to
    /// it, and was archived with it. Inside the turn the send runs wholly
    /// before the action or wholly after it, and only a send to a
    /// conversation being archived waits for the archive.
    ///
    /// The order is the gate, then the turn, and it is one-way: an operation
    /// that holds a conversation's turn must never ask for the gate, because
    /// a send that holds the gate and waits for that turn is then waited on
    /// by it. For the same reason nothing may ask for the gate and a
    /// conversation's turn in one call: queued behind a send's gate, it is
    /// ahead of that send's turn. Both fail silently, as a hang. No holder
    /// of a conversation's turn asks for the gate today.
    func performThrowingAnchoredSendMutation<Value: Sendable>(
        conversationIDs: Set<NSManagedObjectID>,
        onEnqueued: (@Sendable () async -> Void)? = nil,
        fileID: StaticString = #fileID,
        line: UInt = #line,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try await performThrowing(
            conversationKeys: Self.conversationKeys(for: conversationIDs),
            onEnqueued: onEnqueued,
            fileID: fileID,
            line: line,
            operation: operation
        )
    }

    func performSyncMutation<Value: Sendable>(
        conversationIDs: Set<NSManagedObjectID>,
        in context: NSManagedObjectContext,
        fileID: StaticString = #fileID,
        line: UInt = #line,
        operation: @escaping @Sendable () async -> Value
    ) async -> Value {
        await perform(conversationKeys: Self.conversationKeys(for: conversationIDs), fileID: fileID, line: line) {
            await Self.preserveNewerLocalReadState(
                for: conversationIDs,
                in: context
            )
            return await operation()
        }
    }

    func performThrowingSyncMutation<Value: Sendable>(
        conversationIDs: Set<NSManagedObjectID>,
        in context: NSManagedObjectContext,
        fileID: StaticString = #fileID,
        line: UInt = #line,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try await performThrowing(
            conversationKeys: Self.conversationKeys(for: conversationIDs),
            fileID: fileID,
            line: line
        ) {
            await Self.preserveNewerLocalReadState(
                for: conversationIDs,
                in: context
            )
            return try await operation()
        }
    }

    private nonisolated static func conversationKeys(
        for conversationIDs: Set<NSManagedObjectID>
    ) -> Set<String> {
        Set(conversationIDs.map { $0.uriRepresentation().absoluteString })
    }

#if DEBUG
    /// Whether these keys are a conversation's turn, not the cleanup-sensitive gate's.
    private nonisolated static func holdsAConversationTurn(_ keys: Set<String>) -> Bool {
        !keys.isEmpty && !keys.contains(cleanupSensitiveMutationKey)
    }

    /// Reports a holder of a conversation's turn asking for the cleanup-sensitive gate, the
    /// order that hangs (`performThrowingAnchoredSendMutation`), and nothing else: the gate,
    /// then a turn, is the send's order. `GateHoldRecord` says what is recorded and how.
    private nonisolated static func recordOrder(asking keys: Set<String>, fileID: StaticString, line: UInt) {
        guard keys.contains(cleanupSensitiveMutationKey), GateHoldRecord.holdsConversationTurn else { return }
        GateHoldRecord.report(
            "Gate order: the cleanup-sensitive gate was asked for at \(CallSite(fileID: fileID, line: line)) by a holder of a conversation's turn, which a send holding the gate and waiting for that turn would wait on for good"
        )
    }
#endif

    private func releaseTails(for conversationKeys: Set<String>, token: UUID) {
        for key in conversationKeys where tokensByConversationKey[key] == token {
            tailsByConversationKey[key] = nil
            tokensByConversationKey[key] = nil
        }
        dequeue(token: token, keys: conversationKeys)
    }

    /// Records a mutation in its keys' queues and, where it has to wait for an earlier one,
    /// starts the watch that reports the wait if it outlasts the threshold. The caller cancels
    /// the watch once its wait is over; the watch never ends the wait itself.
    private func enqueue(
        token: UUID,
        site: CallSite,
        keys: Set<String>,
        waits: Bool
    ) -> Task<Void, Never>? {
        let entry = QueuedMutation(token: token, site: site, queuedAt: stallWatch.now())
        for key in keys {
            queuesByConversationKey[key, default: []].append(entry)
        }
        guard waits else { return nil }
        return stallWatch.watch { [weak self] in
            await self?.stallReport(for: entry, keys: keys)
        }
    }

    private func dequeue(token: UUID, keys: Set<String>) {
        for key in keys {
            queuesByConversationKey[key]?.removeAll { $0.token == token }
            if queuesByConversationKey[key]?.isEmpty == true {
                queuesByConversationKey[key] = nil
            }
        }
    }

    /// Names the call site holding a turn this mutation waits for, the oldest of them where it
    /// waits for several, and how long each has been queued. Nil once it is first in every
    /// queue: it is no longer waiting. Names no key: a key is a conversation's URI. A holder is
    /// taken out of its queues only when its call resumes after its operation, so one starved of
    /// the scheduler can be named after its work is done (`GateStallWatch`).
    private func stallReport(for entry: QueuedMutation, keys: Set<String>) -> String? {
        var holders: [UUID: QueuedMutation] = [:]
        for key in keys {
            guard let queue = queuesByConversationKey[key],
                  let index = queue.firstIndex(where: { $0.token == entry.token }),
                  index > 0 else { continue }
            holders[queue[0].token] = queue[0]
        }
        guard let holder = holders.values.min(by: { $0.queuedAt < $1.queuedAt }) else { return nil }
        let others = holders.count - 1
        return "Conversation mutation at \(entry.site) has waited \(stallWatch.secondsSince(entry.queuedAt)) s "
            + "behind \(holder.site), queued \(stallWatch.secondsSince(holder.queuedAt)) s ago"
            + (others > 0 ? ", and \(others) other holder(s)" : "")
    }

    /// A sync context can prepare mailbox state before a serialized local read
    /// commits. Restore newer durable read values for every affected conversation
    /// before deriving rollups or saving the sync context.
    ///
    /// Only a message the sync context holds loaded can carry a stale value:
    /// one it never loaded, or holds as a fault, reads the store's when it is
    /// read. So the store is asked, in one dictionary fetch, for the
    /// (objectID, `localModifiedAt`, `isUnread`) of every message with a local
    /// change that the sync context changed or that is in a touched
    /// conversation, and only the loaded ones are corrected
    /// (`registeredObject(for:)`). Until 2026-11-28 it fetched those messages
    /// as full rows, bodies included, and resolved each in the sync context
    /// with `existingObject(with:)`, which registered and loaded every one.
    /// `localModifiedAt` is set by every mark-read, archive and Report Spam and
    /// kept until the action that set it completes
    /// (`PendingActionProcessor.clearLocalModifications`), and for good behind
    /// a failed action, so a large chat whose archive had not completed yet was
    /// pulled into every sync context that touched it (architecture review
    /// 2026-11, data-model#4). `ScaleHubFaultTests` measures it.
    private nonisolated static func preserveNewerLocalReadState(
        for conversationIDs: Set<NSManagedObjectID>,
        in context: NSManagedObjectContext
    ) async {
        guard let persistentStoreCoordinator = context.persistentStoreCoordinator else { return }

        let updatedMessageObjectIDs: [NSManagedObjectID] = await context.perform {
            context.updatedObjects
                .compactMap { $0 as? Message }
                .map(\.objectID)
                .filter { !$0.isTemporaryID }
        }
        let permanentConversationIDs = conversationIDs.filter { !$0.isTemporaryID }
        guard !updatedMessageObjectIDs.isEmpty || !permanentConversationIDs.isEmpty else { return }

        let storeContext = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        storeContext.persistentStoreCoordinator = persistentStoreCoordinator
        let localStates: [LocalReadState] = await storeContext.perform {
            let objectID = NSExpressionDescription()
            objectID.name = "objectID"
            objectID.expression = NSExpression.expressionForEvaluatedObject()
            objectID.expressionResultType = .objectIDAttributeType
            let request = NSFetchRequest<NSDictionary>(entityName: "Message")
            request.resultType = .dictionaryResultType
            request.propertiesToFetch = [objectID, "localModifiedAt", "isUnread"]
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                NSCompoundPredicate(orPredicateWithSubpredicates: [
                    NSPredicate(format: "SELF IN %@", updatedMessageObjectIDs),
                    NSPredicate(format: "conversation IN %@", Array(permanentConversationIDs))
                ]),
                NSPredicate(format: "localModifiedAt != nil")
            ])
            let rows: [NSDictionary]
            do {
                rows = try storeContext.fetch(request)
            } catch {
                Log.error("Failed to read newer local read state for a sync mutation", category: .coreData, error: error)
                return []
            }
            return rows.compactMap { row -> LocalReadState? in
                guard let objectID = row["objectID"] as? NSManagedObjectID,
                      let localModifiedAt = row["localModifiedAt"] as? Date,
                      let isUnread = (row["isUnread"] as? NSNumber)?.boolValue else { return nil }
                return LocalReadState(objectID: objectID, localModifiedAt: localModifiedAt, isUnread: isUnread)
            }
        }
        guard !localStates.isEmpty else { return }

        await context.perform {
            for state in localStates {
                guard let message = context.registeredObject(for: state.objectID) as? Message,
                      !message.isFault,
                      !message.isDeleted,
                      message.localModifiedAt.map({ $0 < state.localModifiedAt }) ?? true else {
                    continue
                }
                if message.isUnread != state.isUnread {
                    message.isUnread = state.isUnread
                }
                message.localModifiedAt = state.localModifiedAt
            }
        }
    }
}
