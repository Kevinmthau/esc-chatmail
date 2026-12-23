import Foundation
import CoreData
import Combine
import os

// MARK: - Core Data change observation and classification

extension VirtualScrollState {
    func startObservingViewContextChanges() {
        if viewContextChangesCancellable == nil {
            viewContextChangesCancellable = NotificationCenter.default.publisher(
                for: .NSManagedObjectContextObjectsDidChange,
                object: viewContext
            )
            .sink { [weak self] notification in
                self?.handleViewContextChange(notification)
            }
        }

        if viewContextMergeCancellable == nil {
            viewContextMergeCancellable = NotificationCenter.default.publisher(
                for: .NSManagedObjectContextDidMergeChangesObjectIDs, object: viewContext
            )
            .sink { [weak self] notification in
                guard let self else { return }
                let pending = Set(self.viewContext.deletedObjects.map(\.objectID))
                self.committedMergedDeletionIDs.formIntersection(pending)
                guard let deleted = notification.userInfo?[NSDeletedObjectIDsKey] as? Set<NSManagedObjectID> else { return }
                self.committedMergedDeletionIDs.formUnion(deleted.intersection(pending))
            }
        }

        if storeSaveCancellable == nil {
            let coordinator = viewContext.persistentStoreCoordinator
            let counter = storeSaveCount
            storeSaveCancellable = NotificationCenter.default.publisher(
                for: .NSManagedObjectContextDidSave
            )
            .filter { notification in
                guard let source = notification.object as? NSManagedObjectContext,
                      let coordinator else { return false }
                return source.persistentStoreCoordinator === coordinator
            }
            .sink { _ in counter.withLock { $0 &+= 1 } }
        }

        if storeWillSaveCancellable == nil {
            let coordinator = viewContext.persistentStoreCoordinator
            let observedContext = viewContext
            let box = consumedSendEchoIDs
            let limit = Self.maxOutboundSendIdentityAliases
            storeWillSaveCancellable = NotificationCenter.default.publisher(
                for: .NSManagedObjectContextWillSave
            )
            .sink { notification in
                // On the saving context's queue, inside its save and before its commit: the
                // one place the send records this save deletes can be read ahead of the
                // merge. A will-save precedes the commit and the merge follows it, where a
                // did-save is not ordered against the merge. Values are read here, at post
                // time, and only strings leave (`sendEchoIDs(ofRecordsDeletedIn:)`).
                //
                // This runs inside every save of the store by another context while the
                // chat is open, the send's marker saves among them (inside the barrier's
                // own save, never between it and the request). It only reads: one walk of
                // that save's pending deletions with a type check.
                //
                // A sibling context's save only, never the view context's own (the list's
                // save observer skips its own context's too): that order does not hold
                // there. The view context's pending changes are processed, which posts the
                // change `handleViewContextChange` hears, before its save posts will-save
                // (the send's own reconcile deletes a committed record so,
                // `reconcileRemoteCommittedSend`), so a pair read then comes after the
                // change it belongs to. That change needs none: it names its own
                // deletions, the record with them. No pairing depends on this term today,
                // since a change that only deletes inserts no echo to pair; it keeps the
                // box to the saves the ordering is true of, and what pins it is the box's
                // own content after such a save (`VirtualScrollStateArrivalTests`).
                guard let source = notification.object as? NSManagedObjectContext,
                      source !== observedContext,
                      let coordinator,
                      source.persistentStoreCoordinator === coordinator else { return }
                VirtualScrollState.keepConsumedSendEchoIDs(
                    VirtualScrollState.sendEchoIDs(ofRecordsDeletedIn: source),
                    in: box,
                    limit: limit
                )
            }
        }

        if syncCompletedCancellable == nil {
            syncCompletedCancellable = NotificationCenter.default.publisher(
                for: .syncCompleted
            )
            .sink { [weak self] _ in
                self?.schedulePostSyncDatasetReconciliationIfNeeded(
                    syncDidComplete: true
                )
            }
        }
    }

    private func handleViewContextChange(_ notification: Notification) {
        if notification.userInfo?[NSInvalidatedAllObjectsKey] != nil {
            committedMergedDeletionIDs.removeAll()
            lastValidatedStoreSaveCount = nil
            viewContextChangeGeneration &+= 1
        }
        // A row restored in this context must not inherit a prior merge's exemption if it is
        // later deleted locally. Never retain a managed object in the exemption set.
        if !committedMergedDeletionIDs.isEmpty {
            for object in contextObjects(forKeys: [NSInsertedObjectsKey, NSUpdatedObjectsKey, NSRefreshedObjectsKey, NSInvalidatedObjectsKey], in: notification)
                where !object.isDeleted {
                committedMergedDeletionIDs.remove(object.objectID)
            }
        }
        // objectsDidChange fires for every merged sync save while a chat is
        // open. Bail out on type checks alone before any pass below faults
        // objects: only Message/Attachment changes, outbound delivery markers,
        // and changed or deleted Persons can affect this window.
        guard Self.isRelevantChatContextChange(notification.userInfo) else { return }
        lastValidatedStoreSaveCount = nil
        viewContextChangeGeneration &+= 1
        // The optimistic rows this change's save removed without the change
        // saying so (`unreportedOptimisticRowDeletions`). From here on they
        // are deletions of this change like the ones it names.
        let unreportedOptimisticDeletionIDs = unreportedOptimisticRowDeletions(
            in: notification
        )
        // Found gone once: a later change that lands before this one's reload
        // must not find them gone again.
        unreportedOptimisticDeletionIDsAwaitingReload.formUnion(unreportedOptimisticDeletionIDs)
        // The ones whose echo is not already a row of this window: only those
        // can be this change's swap. One whose echo an earlier change brought
        // in was consumed by a save of its own that nothing reported, and this
        // change only found it gone (`optimisticRowsEchoedInWindow`).
        let unreportedSwapCandidateIDs = unreportedOptimisticDeletionIDs.subtracting(
            optimisticRowsEchoedInWindow(unreportedOptimisticDeletionIDs)
        )
        // Before anything below maps a row of this change: the echo's first
        // mapping must already carry the optimistic bubble's identity.
        learnOutboundSendIdentityAliases(
            in: notification,
            unreportedOptimisticDeletionIDs: unreportedSwapCandidateIDs
        )
        // In this turn, ahead of the reload that lays the echo out: a follow
        // armed from it has to be in place before the echo's growth is reported.
        if replacesSentReplyWithItsEcho(
            in: notification,
            unreportedOptimisticDeletionIDs: unreportedSwapCandidateIDs
        ) {
            sentReplyEchoSwaps.send()
        }

        let insertedMessageIDs = visibleInsertedMessageIDsForCurrentConversation(
            in: notification
        )
        let hasVisibleInsertion = hasVisibleInsertedMessageForCurrentConversation(
            in: notification
        )
        let deletedMessages = contextObjects(
            forKeys: [NSDeletedObjectsKey],
            in: notification
        ).compactMap { $0 as? Message }
        let deletedMessageIDs = Set(deletedMessages.map(\.objectID))
            .union(unreportedOptimisticDeletionIDs)
        // An unreported one is a row of this window, so of this conversation.
        let hasCurrentConversationDeletion = !unreportedOptimisticDeletionIDs.isEmpty ||
            deletedMessages.contains { belongsToCurrentConversation($0) }
        let hasDeletedWindowMessage = messageWindow.map {
            !Set($0.messageIDs).isDisjoint(with: deletedMessageIDs)
        } ?? false
        let uncachedRefreshAssessment = assessUncachedRefreshedMessages(
            in: notification
        )
        let hasOrderedDatasetUpdate = containsOrderedDatasetAffectingMessageUpdate(
            notification
        )
        let orderedDatasetDidChange =
            hasVisibleInsertion ||
            hasCurrentConversationDeletion ||
            hasDeletedWindowMessage ||
            hasOrderedDatasetUpdate ||
            uncachedRefreshAssessment.orderedDatasetDidChange

        if uncachedRefreshAssessment.needsCountReconciliation {
            needsUnclassifiedRefreshCountReconciliation = true
        }
        if orderedDatasetDidChange {
            messageDatasetGeneration &+= 1
        }
        guard let window = messageWindow else { return }

        let shouldFollowLatestWindow = shouldFollowLatestWindow(window)
        let canPreserveHistoricalWindowForTailInsertion =
            !shouldFollowLatestWindow &&
            hasVisibleInsertion &&
            !hasCurrentConversationDeletion &&
            !hasDeletedWindowMessage &&
            !hasOrderedDatasetUpdate &&
            visibleInsertedMessagesSortStrictlyAfterWindow(
                in: notification,
                window: window
            )
        let requiresWindowReconciliation =
            orderedDatasetDidChange &&
            !canPreserveHistoricalWindowForTailInsertion
        let knownTotalCount = estimatedTotalCountAfterLocalMessageMutation(
            in: notification,
            unreportedDeletionCount: unreportedOptimisticDeletionIDs.count
        )
        // Classified against the pre-change count and pending-event queue, so
        // it must run before the bookkeeping below mutates either.
        let tailAppend = hasVisibleInsertion &&
            !hasCurrentConversationDeletion &&
            !hasDeletedWindowMessage &&
            !hasOrderedDatasetUpdate &&
            !uncachedRefreshAssessment.orderedDatasetDidChange
            ? tailAppendMessages(
                in: notification,
                window: window,
                knownTotalCount: knownTotalCount
            )
            : nil
        if shouldFollowLatestWindow, !insertedMessageIDs.isEmpty {
            let event = VirtualScrollInsertedMessageEvent(
                id: UUID(),
                messageIDs: insertedMessageIDs
            )
            insertedVisibleMessageEvents.send(event)
            let autoReadMessageIDs = newestVisibleInsertedMessageIDsForCurrentConversation(
                in: notification
            )
            pendingInsertedMessageEvents.append(
                VirtualScrollInsertedMessageEvent(
                    id: event.id,
                    messageIDs: autoReadMessageIDs
                )
            )
        }

        if knownTotalCount > totalMessageCount {
            // A row inserted past a window this change keeps can land between
            // the window and the neighbour its load read, so the neighbours
            // go with the index memo (`MessageWindow.previousNeighborID`);
            // insertions that all sort after the window leave the row above it.
            resolvedRowsByAbsoluteIndex.removeAll()
            messageWindow = visibleInsertedMessagesSortStrictlyAfterWindow(in: notification, window: window)
                ? messageWindow?.clearingNextNeighborID()
                : messageWindow?.clearingNeighborIDs()
            totalMessageCount = knownTotalCount
            Log.diagnostic(
                .chatView,
                level: .info,
                "VirtualScroll local message mutation count updated conv=\(conversationId) knownTotal=\(knownTotalCount)",
                category: .ui
            )
        }

        let boundaryMessageIDs = Set(resolvedRowsByAbsoluteIndex.values.map(\.objectID))
        let cachedMessageIDs = Set(window.messageIDs).union(boundaryMessageIDs)
        // Not the rows deleted unreported: each keeps its cached row, and so
        // stays published, until the reload this change asks for below
        // replaces the window. Evicted here (as they were until the review of
        // PR 748), a republish of the window from the cache before that reload
        // dropped the row, because its store row is gone and it cannot be
        // mapped again: a scroll position's (`updateVisibleMessages`) or
        // another change's (the last branch below). The just-sent bubble left
        // the screen and came back with the echo.
        // `unreportedOptimisticDeletionIDsAwaitingReload` is what keeps a row
        // still cached from being found gone twice.
        let affectedMessageIDs = cachedMessageIDs.isEmpty
            ? []
            : refreshedCachedMessageIDs(
                in: notification,
                cachedMessageIDs: cachedMessageIDs
            )

        let didInvalidateBoundaryRow = !boundaryMessageIDs.isDisjoint(
            with: affectedMessageIDs
        )
        invalidateCachedRows(for: affectedMessageIDs)

        if let tailAppend {
            // The dataset generation was bumped above (a visible insertion),
            // so an edge preload still in flight — preloads run outside the
            // window-load lifecycle the fast path requires to be idle — drops
            // its page instead of splicing it onto the pre-append window.
            publishTailAppend(tailAppend, to: window)
            scheduleUnclassifiedRefreshCountReconciliationIfNeeded()
            return
        }

        if requiresWindowReconciliation {
            // An in-flight range/latest load owns the user's current scroll
            // intent. Its dataset token forces a bounded retry, so starting a
            // second reconciliation here would only invalidate that retry.
            if !isLoadingMore {
                Log.diagnostic(
                    .chatView,
                    level: .info,
                    "VirtualScroll dataset reconciliation requested conv=\(conversationId) followsLatest=\(shouldFollowLatestWindow) knownTotal=\(knownTotalCount)",
                    category: .ui
                )
                taskManager.run(datasetReconcileTaskKey) { [weak self] in
                    guard let self else { return }
                    await self.reconcileWindowAfterDatasetMutation(
                        window: window,
                        shouldFollowLatestWindow: shouldFollowLatestWindow
                    )
                }
            } else {
                needsDatasetReconciliationAfterCurrentLoad = true
            }
            scheduleUnclassifiedRefreshCountReconciliationIfNeeded()
            return
        }

        if !affectedMessageIDs.isEmpty {
            let refreshedRows = resolveCachedRows(for: window.messageIDs)
            if didInvalidateBoundaryRow || refreshedRows != visibleMessages {
                visibleMessages = refreshedRows
            }
        }
        scheduleUnclassifiedRefreshCountReconciliationIfNeeded()
    }

    private func refreshedCachedMessageIDs(
        in notification: Notification,
        cachedMessageIDs: Set<NSManagedObjectID>
    ) -> Set<NSManagedObjectID> {
        var affectedMessageIDs = Set<NSManagedObjectID>()

        for object in contextObjects(
            forKeys: [NSUpdatedObjectsKey, NSRefreshedObjectsKey, NSDeletedObjectsKey],
            in: notification
        ) {
            guard let message = object as? Message,
                  cachedMessageIDs.contains(message.objectID) else {
                continue
            }

            affectedMessageIDs.insert(message.objectID)
        }

        for object in contextObjects(
            forKeys: [NSInsertedObjectsKey, NSUpdatedObjectsKey, NSRefreshedObjectsKey, NSDeletedObjectsKey],
            in: notification
        ) {
            guard let attachment = object as? Attachment,
                  let messageID = attachment.message?.objectID,
                  cachedMessageIDs.contains(messageID) else {
                continue
            }

            affectedMessageIDs.insert(messageID)
        }

        let changedOutboundSendIDs = Set(contextObjects(
            forKeys: [NSInsertedObjectsKey, NSUpdatedObjectsKey, NSRefreshedObjectsKey],
            in: notification
        ).compactMap { object in
            (object as? OutboundSendMutationRecord)?.id
        })
        if !changedOutboundSendIDs.isEmpty {
            for messageID in cachedMessageIDs {
                guard let row = resolveCachedRow(for: messageID),
                      changedOutboundSendIDs.contains(row.id) else {
                    continue
                }
                affectedMessageIDs.insert(messageID)
            }
        }

        let changedPersons = TranscriptPersonChanges(
            changed: contextObjects(
                forKeys: [NSUpdatedObjectsKey, NSRefreshedObjectsKey],
                in: notification
            ),
            deleted: contextObjects(forKeys: [NSDeletedObjectsKey], in: notification)
        )

        if !changedPersons.isEmpty {
            for messageID in cachedMessageIDs {
                guard let row = resolveCachedRow(for: messageID),
                      changedPersons.changeWhatIsShown(by: row) else {
                    continue
                }

                affectedMessageIDs.insert(messageID)
            }
        }

        return affectedMessageIDs
    }

    private func assessUncachedRefreshedMessages(
        in notification: Notification
    ) -> UncachedRefreshAssessment {
        var assessment = UncachedRefreshAssessment()

        for object in contextObjects(
            forKeys: [NSRefreshedObjectsKey],
            in: notification
        ) {
            guard let message = object as? Message else { continue }

            let cachedRow = resolvedRowsByID[message.objectID] ??
                resolvedRowsByAbsoluteIndex.values.first {
                    $0.objectID == message.objectID
                }
            guard cachedRow == nil else { continue }

            // A sibling-context merge does not retain changed property keys.
            // Delay ambiguous, off-window refreshes until count/sync
            // reconciliation instead of invalidating an in-flight initial load
            // for harmless changes such as marking old messages read.
            guard belongsToCurrentConversation(message) else { continue }

            if !isVisibleInChat(message) ||
                refreshedMessageCouldBelongInCurrentWindow(message) {
                assessment.orderedDatasetDidChange = true
            } else {
                assessment.needsCountReconciliation = true
            }
        }

        return assessment
    }

    private func refreshedMessageCouldBelongInCurrentWindow(
        _ message: Message
    ) -> Bool {
        guard let window = messageWindow,
              let firstMessageID = window.messageIDs.first,
              let lastMessageID = window.messageIDs.last,
              let firstRow = resolveCachedRow(for: firstMessageID),
              let lastRow = resolveCachedRow(for: lastMessageID) else {
            return false
        }

        if window.startIndex == 0,
           compareSortOrder(message, to: lastRow) != .orderedDescending {
            return true
        }
        if window.endIndex >= totalMessageCount,
           compareSortOrder(message, to: firstRow) != .orderedAscending {
            return true
        }
        return compareSortOrder(message, to: firstRow) != .orderedAscending &&
            compareSortOrder(message, to: lastRow) != .orderedDescending
    }

    func compareSortOrder(
        _ message: Message,
        to row: ChatMessageRowModel
    ) -> ComparisonResult {
        if message.internalDate < row.internalDate {
            return .orderedAscending
        }
        if message.internalDate > row.internalDate {
            return .orderedDescending
        }
        return message.id.compare(row.id)
    }

    private func containsOrderedDatasetAffectingMessageUpdate(
        _ notification: Notification
    ) -> Bool {
        for object in contextObjects(
            forKeys: [NSUpdatedObjectsKey],
            in: notification
        ) {
            guard let message = object as? Message,
                  belongsToCurrentConversation(message) else {
                continue
            }

            let changedValues = message.changedValuesForCurrentEvent()
            let changedKeys = Set(changedValues.keys)
            if changedKeys.contains("conversation") ||
                changedKeys.contains("internalDate") {
                return true
            }
            // Drafts, Spam and Trash are flags (model 10, `SystemLabel`):
            // a change of one is what moves a message in or out of the chat.
            // Its value before this event is the event's own (`changedValues`),
            // never `committedValues`, which a merged save has already
            // replaced. A NULL flag is NO.
            let excludedKeys = SystemLabel.chatExcluded.map(\.attributeName)
            if excludedKeys.contains(where: changedKeys.contains) {
                let wasVisible = !excludedKeys.contains { key in
                    let previous = changedKeys.contains(key) ? changedValues[key] : message.value(forKey: key)
                    return (previous as? Bool) == true
                }
                if wasVisible != isVisibleInChat(message) {
                    return true
                }
            }
        }

        // Automatically merged sibling-context saves arrive as refreshed
        // objects with no property-key delta. Compare cached rows directly;
        // ambiguous uncached rows are classified separately so content-only
        // off-window updates do not invalidate the active fetch.
        for object in contextObjects(
            forKeys: [NSRefreshedObjectsKey],
            in: notification
        ) {
            guard let message = object as? Message else { continue }

            let cachedRow = resolvedRowsByID[message.objectID] ??
                resolvedRowsByAbsoluteIndex.values.first {
                    $0.objectID == message.objectID
                }
            let currentlyBelongs = belongsToCurrentConversation(message)

            guard currentlyBelongs || cachedRow != nil else { continue }
            guard let cachedRow else { continue }

            if cachedRow.conversationObjectID != message.conversation?.objectID ||
                cachedRow.internalDate != message.internalDate ||
                !isVisibleInChat(message) {
                return true
            }
        }

        return false
    }

    /// Type-check-only relevance scan for objectsDidChange payloads. Nothing
    /// here faults an object; the expensive relationship checks below only
    /// run for notifications that pass this.
    nonisolated static func isRelevantChatContextChange(_ userInfo: [AnyHashable: Any]?) -> Bool {
        guard let userInfo else { return false }

        let keys = [
            NSInsertedObjectsKey,
            NSUpdatedObjectsKey,
            NSRefreshedObjectsKey,
            NSDeletedObjectsKey
        ]
        // A deleted Person too: a duplicate merge deletes the loser its rows read
        // (`TranscriptPersonChanges`).
        let personKeys: Set<String> = [NSUpdatedObjectsKey, NSRefreshedObjectsKey, NSDeletedObjectsKey]

        for key in keys {
            guard let objects = userInfo[key] as? Set<NSManagedObject> else { continue }
            let includesPersons = personKeys.contains(key)
            for object in objects {
                if object is Message ||
                    object is Attachment ||
                    object is OutboundSendMutationRecord {
                    return true
                }
                if includesPersons, object is Person {
                    return true
                }
            }
        }
        return false
    }

    /// Resolved once (objectID-only fetch) so conversation membership checks
    /// compare objectIDs instead of faulting each inserted message's
    /// Conversation row for its UUID. Temporary IDs (optimistic unsaved
    /// conversations) are not cached — they change identity on save.
    func currentConversationObjectID() -> NSManagedObjectID? {
        if let cachedConversationObjectID {
            return cachedConversationObjectID
        }
        guard let conversationUUID = UUID(uuidString: conversationId) else { return nil }

        let request = NSFetchRequest<NSManagedObjectID>(entityName: "Conversation")
        request.predicate = NSPredicate(format: "id == %@", conversationUUID as CVarArg)
        request.resultType = .managedObjectIDResultType
        request.fetchLimit = 1

        let objectID = (try? viewContext.fetch(request))?.first
        if let objectID, !objectID.isTemporaryID {
            cachedConversationObjectID = objectID
        }
        return objectID
    }

    /// Membership check that faults at most the message row where the open conversation's
    /// objectID and the relationship's destination are both permanent, which is every
    /// stored chat (`ChatViewModel.init` gives the conversation a permanent ID). The
    /// destination objectID of the to-one relationship is available without firing the
    /// Conversation's own fault, and with both IDs permanent it decides alone, as
    /// `transcriptPredicate` does: two permanent IDs that differ name two stored rows. Until 2026-11-27 a destination that differed fell
    /// through to a KVC `id` read, which fired the foreign Conversation's fault, one row
    /// load per distinct other conversation in every merge while a chat was open
    /// (always, on the Mac; architecture review 2026-11,
    /// gap-change-propagation-pipeline#3, chat-transcript-ui#6). The UUID is read only
    /// where either ID is nil or temporary: a temporary objectID names no stored row
    /// (CLAUDE.md's objectID rule; an optimistic conversation not yet saved), and the
    /// read stays optional KVC, because the Swift `id` traps mid-merge. The committed
    /// destination is always asked as well, never skipped after a mismatch on the
    /// current one: Core Data may clear an inverse relationship before publishing the
    /// deleted object in objectsDidChange, and its committed destination still identifies
    /// which conversation's ordered dataset changed.
    func belongsToCurrentConversation(_ message: Message) -> Bool {
        let conversationObjectID = currentConversationObjectID()
        let conversationUUID = UUID(uuidString: conversationId)

        if let messageConversation = message.conversation,
           Self.isCurrentConversation(
               messageConversation,
               objectID: conversationObjectID,
               uuid: conversationUUID
           ) {
            return true
        }

        if let committedConversation = message.committedValues(
            forKeys: ["conversation"]
        )["conversation"] as? Conversation,
           Self.isCurrentConversation(
               committedConversation,
               objectID: conversationObjectID,
               uuid: conversationUUID
           ) {
            return true
        }

        return false
    }

    /// Whether `destination` is the open conversation: by objectID alone where both are
    /// permanent, by UUID otherwise. See `belongsToCurrentConversation`.
    private static func isCurrentConversation(
        _ destination: Conversation,
        objectID conversationObjectID: NSManagedObjectID?,
        uuid conversationUUID: UUID?
    ) -> Bool {
        if destination.objectID == conversationObjectID {
            return true
        }
        if let conversationObjectID,
           !conversationObjectID.isTemporaryID,
           !destination.objectID.isTemporaryID {
            // Two permanent IDs that differ are two stored rows: no UUID read,
            // which would fire the other conversation's fault.
            return false
        }
        guard let conversationUUID else { return false }
        // A sibling-context merge can publish the relationship before all
        // required attributes on its destination are materialized. Reading the
        // nonoptional Swift property in that window traps while bridging nil;
        // optional KVC keeps the observer resilient.
        return (destination.value(forKey: "id") as? UUID) == conversationUUID
    }

    private func hasVisibleInsertedMessageForCurrentConversation(in notification: Notification) -> Bool {
        contextObjects(forKeys: [NSInsertedObjectsKey], in: notification)
            .contains { object in
                guard let message = object as? Message,
                      belongsToCurrentConversation(message) else {
                    return false
                }

                return isVisibleInChat(message)
            }
    }

    private func visibleInsertedMessagesSortStrictlyAfterWindow(
        in notification: Notification,
        window: MessageWindow
    ) -> Bool {
        guard let boundaryMessageID = window.messageIDs.last,
              let boundaryDate = resolveCachedRow(
                for: boundaryMessageID
              )?.internalDate else {
            return false
        }

        let insertedMessages = contextObjects(
            forKeys: [NSInsertedObjectsKey],
            in: notification
        ).compactMap { object -> Message? in
            guard let message = object as? Message,
                  belongsToCurrentConversation(message),
                  isVisibleInChat(message) else {
                return nil
            }
            return message
        }

        return !insertedMessages.isEmpty &&
            insertedMessages.allSatisfy { $0.internalDate > boundaryDate }
    }

    /// - Parameter unreportedDeletionCount: the window's rows this change's save removed
    ///   without the change naming them (`unreportedOptimisticRowDeletions`). Each was on
    ///   screen, so each was counted.
    private func estimatedTotalCountAfterLocalMessageMutation(
        in notification: Notification,
        unreportedDeletionCount: Int
    ) -> Int {
        let insertedCount = visibleInsertedMessageCountForCurrentConversation(in: notification)
        let deletedCount = visibleDeletedMessageCountForCurrentConversation(in: notification)
            + unreportedDeletionCount

        return max(0, totalMessageCount + insertedCount - deletedCount)
    }

    /// The window's optimistic rows whose store rows are gone though `notification` names
    /// no deletion of them: the rows a send's echo in this change replaced.
    ///
    /// Why: sync saves the echo's insert and the optimistic row's delete in one save, and
    /// the transcript keeps the echo on the full reload by that delete (`tailAppendMessages`).
    /// But a merge reports a deletion only for an object its context has registered, and
    /// nothing keeps a window's messages registered: the transcript holds row snapshots and
    /// object IDs, and a text reply's optimistic graph is written by a context of its own
    /// (`writeOptimisticGraphOffMain`). In a mounted chat the
    /// view context held two objects when the echo arrived, neither of them the optimistic
    /// message or its record, so the swap came as the echo's insert alone. It was appended
    /// as an arrival under the bubble it replaces, the count rose by one, and the follow
    /// scrolled the transcript up by the new row; 50 ms later the count check
    /// (`scheduleAppendedArrivalCountCheck`) reloaded the window, the first bubble left
    /// and the transcript dropped back: the sent bubble jumping up and settling down again
    /// about a second after every reply ("the flickering is still happening", Kevin,
    /// 2026-12-12; measured that day frame by frame in the real `ChatMessagesView` on the
    /// iOS 27.0 simulator, a real send against the fake Gmail and a real incremental sync:
    /// 85 points up and back for a one-line reply). With the optimistic objects held
    /// registered the same run showed no movement at all, which is the path this restores.
    /// By the history, not by a measurement of the older build, it dates from the arrivals'
    /// append (2026-11-29), before which every insertion reloaded.
    /// `testSendEcho_followingLatest_takesTheFullReload` passed throughout, because the
    /// test itself holds the optimistic message.
    ///
    /// Asked only where the swap's shape is there: a change that inserts a message of the
    /// user's own that is no optimistic row (`insertsOwnSyncedMessage`), into a window that
    /// holds an optimistic row the change does not name as deleted. Then one fetch of those
    /// rows' IDs says which the store still has. An arrival from anyone else fetches nothing,
    /// and neither does any change while the window holds no optimistic row; a reply kept as
    /// Not sent or Delivery unknown is one too, so beside it a message of the user's own
    /// from another device costs this fetch before it is appended. A failed read is logged
    /// and answers nothing gone, which leaves the change to the append and its count check,
    /// as before.
    ///
    /// A row is found gone once (`unreportedOptimisticDeletionIDsAwaitingReload`, which the
    /// caller fills): it keeps its cached row until its change's reload replaces the window,
    /// so without that record a second change in the gap would find it gone again.
    ///
    /// What this does not see: a deletion that comes with no such insert (the optimistic
    /// row consumed after its echo was already stored), which reaches nobody here until the
    /// post-sync validation. And a swap that lands while this transcript has no cached row
    /// for the optimistic message (`cleanup()` and `resume()` drop the cache, until the
    /// resume's reload publishes) has no candidate: it is handled as the arrival it reads
    /// as, the count one too high until the reload that follows.
    func unreportedOptimisticRowDeletions(in notification: Notification) -> Set<NSManagedObjectID> {
        guard let window = messageWindow else { return [] }
        let reportedDeletionIDs = Set(
            contextObjects(forKeys: [NSDeletedObjectsKey], in: notification).map(\.objectID)
        )
        let candidateIDs = window.messageIDs.filter { objectID in
            guard !objectID.isTemporaryID,
                  !reportedDeletionIDs.contains(objectID),
                  !unreportedOptimisticDeletionIDsAwaitingReload.contains(objectID),
                  resolvedRowsByID[objectID]?.isAwaitingSyncEcho == true else {
                return false
            }
            // A row still unsaved here has no store row to ask about yet.
            return viewContext.registeredObject(for: objectID)?.isInserted != true
        }
        guard !candidateIDs.isEmpty, insertsOwnSyncedMessage(in: notification) else { return [] }

        let storedIDs: Set<NSManagedObjectID>
        do {
            storedIDs = try Self.storedMessageIDs(among: candidateIDs, in: viewContext)
        } catch {
            Log.error(
                "Failed to read which optimistic chat rows the store still has",
                category: .coreData,
                error: error
            )
            return []
        }
        let unreported = Set(candidateIDs).subtracting(storedIDs)
        if !unreported.isEmpty {
            Log.diagnostic(
                .chatView,
                level: .info,
                "VirtualScroll found \(unreported.count) optimistic row(s) deleted with no deletion reported conv=\(conversationId)",
                category: .ui
            )
        }
        return unreported
    }

    /// The rows of `optimisticRowIDs` whose sync echo is already a row of this window: a
    /// stored message of the user's own whose Message-ID names the same send, so whose view
    /// identity is the optimistic row's (`ChatMessageDisplayIdentity.outboundSend`).
    ///
    /// Why: `unreportedOptimisticRowDeletions` asks which optimistic rows the store has now,
    /// not which this change's save removed. A row consumed in an earlier save that inserted
    /// nothing (its echo stored by a run before) and that nothing reported is found gone by
    /// the next change that inserts a message of the user's own, such as one sent from Gmail
    /// on the web. It is still a deletion for the count and the reload, but it is no swap of
    /// that change: paired by the swap's shape, the web message took the gone bubble's view,
    /// and a bottom follow was armed for a swap that never happened (second review of
    /// PR 748). An echo whose Message-ID Gmail replaced carries no such identity, so a row
    /// whose echo came that way is not seen here and can still pair: the review's HONEST
    /// SCOPE, narrow (the consume and the other insert in one sync, before its validation)
    /// and only a view identity.
    func optimisticRowsEchoedInWindow(
        _ optimisticRowIDs: Set<NSManagedObjectID>
    ) -> Set<NSManagedObjectID> {
        guard !optimisticRowIDs.isEmpty, let window = messageWindow else { return [] }
        let echoedIdentities = Set(window.messageIDs.compactMap { objectID -> ChatMessageDisplayIdentity? in
            guard !optimisticRowIDs.contains(objectID),
                  let row = resolvedRowsByID[objectID],
                  !row.isAwaitingSyncEcho,
                  case .outboundSend = row.displayIdentity else {
                return nil
            }
            return row.displayIdentity
        })
        guard !echoedIdentities.isEmpty else { return [] }
        return optimisticRowIDs.filter { objectID in
            guard let row = resolvedRowsByID[objectID] else { return false }
            return echoedIdentities.contains(.outboundSend(optimisticMessageID: row.id))
        }
    }

    /// Which of `objectIDs` the store still has: one fetch of their IDs, on `context`'s queue
    /// (the view context's, from `unreportedOptimisticRowDeletions`). A search of the message
    /// table by primary key for each, which walks no table
    /// (`ScaleQueryPlanTests.testUnreportedOptimisticRowCheck_isASearchByPrimaryKey`).
    nonisolated static func storedMessageIDs(
        among objectIDs: [NSManagedObjectID],
        in context: NSManagedObjectContext
    ) throws -> Set<NSManagedObjectID> {
        let request = NSFetchRequest<NSManagedObjectID>(entityName: "Message")
        request.predicate = NSPredicate(format: "SELF IN %@", objectIDs)
        request.resultType = .managedObjectIDResultType
        // The store's answer alone: the question is which of them the store holds now, and
        // this runs inside `objectsDidChange`. A deletion still pending in the view context is
        // reported by that context's own change when it is processed (third review of PR 748).
        request.includesPendingChanges = false
        return Set(try context.fetch(request))
    }

    /// Whether `notification` inserts into this conversation a visible message of the user's
    /// own that is no optimistic row: what Gmail's copy of a send is when sync saves it, and
    /// also a message the user sent from another device.
    private func insertsOwnSyncedMessage(in notification: Notification) -> Bool {
        contextObjects(
            forKeys: [NSInsertedObjectsKey],
            in: notification
        ).contains { object in
            guard let message = object as? Message,
                  !message.isDeleted,
                  message.isFromMe,
                  OutboundSendDeliveryState.localOptimisticMessageID(for: message) == nil,
                  belongsToCurrentConversation(message) else {
                return false
            }
            return isVisibleInChat(message)
        }
    }

    /// Whether `notification` is sync replacing a reply of the user's in this window with
    /// Gmail's copy of it, however the reply's deletion arrived: found gone unreported
    /// (`unreportedOptimisticRowDeletions`, asked only where the change inserts the copy), or
    /// named by the change, which it is where the view context still held the optimistic
    /// message. The reload that follows lays the copy out where the reply was, and
    /// `sentReplyEchoSwaps` says so first.
    private func replacesSentReplyWithItsEcho(
        in notification: Notification,
        unreportedOptimisticDeletionIDs: Set<NSManagedObjectID>
    ) -> Bool {
        if !unreportedOptimisticDeletionIDs.isEmpty {
            return true
        }
        guard let window = messageWindow else { return false }
        let deletesOptimisticWindowRow = contextObjects(
            forKeys: [NSDeletedObjectsKey],
            in: notification
        ).contains { object in
            object is Message &&
                resolvedRowsByID[object.objectID]?.isAwaitingSyncEcho == true &&
                window.messageIDs.contains(object.objectID)
        }
        return deletesOptimisticWindowRow && insertsOwnSyncedMessage(in: notification)
    }

    private func visibleInsertedMessageCountForCurrentConversation(in notification: Notification) -> Int {
        visibleInsertedMessageIDsForCurrentConversation(in: notification).count
    }

    private func visibleDeletedMessageCountForCurrentConversation(
        in notification: Notification
    ) -> Int {
        contextObjects(forKeys: [NSDeletedObjectsKey], in: notification)
            .compactMap { $0 as? Message }
            .filter {
                belongsToCurrentConversation($0) &&
                    wasVisibleInChatBeforeDeletion($0)
            }
            .count
    }

    /// The flags as last saved. Where the context holds no saved value of
    /// them (an unsaved message, or a deleted one it never read), the message
    /// is read as it is, as `labels` was before model 10. A NULL flag is NO
    /// (`SystemLabel`): it is `NSNull` among the committed values.
    private func wasVisibleInChatBeforeDeletion(_ message: Message) -> Bool {
        let excludedKeys = SystemLabel.chatExcluded.map(\.attributeName)
        let committed = message.committedValues(forKeys: excludedKeys)
        guard excludedKeys.allSatisfy({ committed[$0] != nil }) else {
            return isVisibleInChat(message)
        }
        return !excludedKeys.contains { (committed[$0] as? Bool) == true }
    }

    private func visibleInsertedMessageIDsForCurrentConversation(
        in notification: Notification
    ) -> [NSManagedObjectID] {
        contextObjects(forKeys: [NSInsertedObjectsKey], in: notification)
            .compactMap { object -> NSManagedObjectID? in
                guard let message = object as? Message,
                      !message.objectID.isTemporaryID,
                      belongsToCurrentConversation(message),
                      isVisibleInChat(message) else {
                    return nil
                }

                return message.objectID
            }
            .sorted {
                $0.uriRepresentation().absoluteString < $1.uriRepresentation().absoluteString
            }
    }

    /// The inserted messages that sort after the window's last row, in the order
    /// the transcript sorts (`compareSortOrder`: the date, then the ID), so an
    /// arrival dated as the last row and appended after it is handed to auto-read
    /// too; a date compared alone left it out.
    private func newestVisibleInsertedMessageIDsForCurrentConversation(
        in notification: Notification
    ) -> [NSManagedObjectID] {
        let latestWindowRow: ChatMessageRowModel?
        if let latestWindowMessageID = messageWindow?.messageIDs.last {
            guard let row = resolveCachedRow(for: latestWindowMessageID) else {
                return []
            }
            latestWindowRow = row
        } else {
            latestWindowRow = nil
        }

        return contextObjects(forKeys: [NSInsertedObjectsKey], in: notification)
            .compactMap { object -> NSManagedObjectID? in
                guard let message = object as? Message,
                      !message.objectID.isTemporaryID,
                      belongsToCurrentConversation(message),
                      isVisibleInChat(message),
                      latestWindowRow.map({ compareSortOrder(message, to: $0) == .orderedDescending }) ?? true else {
                    return nil
                }

                return message.objectID
            }
            .sorted {
                $0.uriRepresentation().absoluteString < $1.uriRepresentation().absoluteString
            }
    }

    func resolvePendingInsertedMessageEvents() {
        guard !pendingInsertedMessageEvents.isEmpty else { return }

        let latestWindowMessageIDs: Set<NSManagedObjectID>
        // isShowingLatestWindow also includes an insertion still awaiting a reload.
        // Only rows of a window that actually reaches the end can confirm a read.
        if let messageWindow, messageWindow.endIndex >= totalMessageCount {
            latestWindowMessageIDs = Set(messageWindow.messageIDs)
        } else {
            latestWindowMessageIDs = []
        }

        let events = pendingInsertedMessageEvents
        pendingInsertedMessageEvents.removeAll()
        let layoutID = UUID()
        latestWindowLayoutID = layoutID

        for event in events {
            refreshedInsertedMessageEvents.send(
                VirtualScrollInsertedMessageRefresh(
                    eventID: event.id,
                    layoutID: layoutID,
                    messageIDsInLatestWindow: event.messageIDs.filter {
                        latestWindowMessageIDs.contains($0)
                    },
                    publishedLatestWindowIDs: latestWindowMessageIDs
                )
            )
        }
    }

    /// `MessagePredicates.visibleInChat`'s exclusion, in memory: no Drafts,
    /// Spam or Trash flag.
    func isVisibleInChat(_ message: Message) -> Bool {
        !SystemLabel.chatExcluded.contains(where: message.hasSystemLabel)
    }

    /// Gmail message ID to optimistic message ID for every send record `context` is about
    /// to delete that names the Gmail message its send became: the record sync matched an
    /// echo by (`MessagePersister.remoteCommittedSendMutationResolutions`, its committed
    /// route), which the echo's own save deletes with the optimistic row
    /// (`consumeRemoteCommittedSendMutation`).
    ///
    /// Why: the transcript pairs a reply with an echo whose Message-ID Gmail replaced, and
    /// the merge of the echo's save names neither the deleted row nor its record where the
    /// view context holds neither, which is the usual case
    /// (`unreportedOptimisticRowDeletions`). The pairing then went by the swap's shape, one
    /// row out and one in, which pairs nothing for two replies swapped in one save and can
    /// pair the wrong message where the row left in an earlier save. The record states the
    /// pair, and its own save's will-save is where a transcript can read it in time.
    ///
    /// Call only on `context`'s queue, from its will-save. Fires no fault and reads no
    /// other object: a record that is a fault is skipped, and so is one that still holds a
    /// local marker, which names no Gmail message (`remoteCommittedGmailMessageID`; its
    /// echo is matched by the Message-ID it kept, which gives the echo its identity
    /// already). `MessagePersisterDispositionTests` pins against the real consume that the
    /// record is readable there.
    nonisolated static func sendEchoIDs(
        ofRecordsDeletedIn context: NSManagedObjectContext
    ) -> [String: String] {
        var pairs: [String: String] = [:]
        for object in context.deletedObjects {
            guard let record = object as? OutboundSendMutationRecord,
                  !record.isFault,
                  let gmailMessageID = record.remoteCommittedGmailMessageID,
                  !gmailMessageID.isEmpty,
                  let optimisticMessageID = record.value(forKey: "id") as? String,
                  !optimisticMessageID.isEmpty else {
                continue
            }
            pairs[gmailMessageID] = optimisticMessageID
        }
        return pairs
    }

    /// Adds `pairs` (`sendEchoIDs(ofRecordsDeletedIn:)`) to `box`, which never holds more
    /// than `limit`: where they do not fit, what it held is dropped first, and a save that
    /// names more than `limit` by itself adds none. A reply whose pair was dropped pairs as
    /// it did before the capture, by the merge's own record or the swap's shape. Called on
    /// the saving context's queue; the lock is what the main actor's reads go through.
    nonisolated static func keepConsumedSendEchoIDs(
        _ pairs: [String: String],
        in box: OSAllocatedUnfairLock<[String: String]>,
        limit: Int
    ) {
        guard !pairs.isEmpty else { return }
        box.withLock { stored in
            if stored.count + pairs.count > limit {
                stored.removeAll()
            }
            guard pairs.count <= limit else { return }
            stored.merge(pairs) { _, new in new }
        }
    }

    /// How many of a change's echo pairings each source gave, for the pairing's diagnostic
    /// line. Counts only.
    struct EchoPairSourceCounts: Equatable {
        /// By the Gmail ID a deleted record in the merge's own change named.
        var mergedRecords = 0
        /// By the Gmail ID the will-save capture held (`consumedSendEchoIDs`).
        var willSaveCapture = 0
        /// By the swap's shape, for a row no record named.
        var shape = 0
    }

    /// Which source gave each pair of `learned` (Gmail message ID to optimistic message
    /// ID, `OutboundSendEchoIdentityPairing.aliases`' answer).
    ///
    /// - Parameters:
    ///   - gmailMessageIDsByOptimisticID: the Gmail ID each deleted row's record named,
    ///     from either source. A pair that is not one of these was made by the shape.
    ///   - optimisticIDsNamedAtWillSave: the rows of it whose ID came from the will-save
    ///     capture, the merge's change carrying no readable record of them.
    nonisolated static func echoPairSourceCounts(
        learned: [String: String],
        gmailMessageIDsByOptimisticID: [String: String],
        optimisticIDsNamedAtWillSave: Set<String>
    ) -> EchoPairSourceCounts {
        var counts = EchoPairSourceCounts()
        for (gmailMessageID, optimisticID) in learned {
            if gmailMessageIDsByOptimisticID[optimisticID] != gmailMessageID {
                counts.shape += 1
            } else if optimisticIDsNamedAtWillSave.contains(optimisticID) {
                counts.willSaveCapture += 1
            } else {
                counts.mergedRecords += 1
            }
        }
        return counts
    }

    /// Learns from a change that replaced the user's optimistic reply with its
    /// sync echo which Gmail message ID the echo has, where the echo's
    /// Message-ID no longer names the send (`OutboundSendEchoIdentityPairing`
    /// says why and how they pair).
    ///
    /// The deleted optimistic rows are read from this transcript's own cached
    /// row models (`resolvedRowsByID`), never from the deleted objects, which
    /// may be faults whose store rows are gone; a deleted mutation record is
    /// read only where it is no fault.
    ///
    /// - Parameter unreportedOptimisticDeletionIDs: the optimistic rows the
    ///   change's save removed without the change naming them
    ///   (`unreportedOptimisticRowDeletions`), which is the usual way the swap
    ///   arrives. Their records are not in the change either: the Gmail ID each
    ///   record named is taken from the will-save of the save that deleted it
    ///   (`consumedSendEchoIDs`), and a row no record named there pairs by the
    ///   swap's shape alone. No default: a caller that left them out would
    ///   pair only the swaps a test can make by holding the message.
    ///
    /// What the will-save capture does not reach: two replies whose echoes come in
    /// two saves that both commit before the first one's merge runs. The first
    /// change finds both rows gone (the store is asked what it has now) and pairs
    /// its own echo exactly; the second then has no deleted row to pair, and its
    /// echo keeps an identity of its own, as before the capture.
    ///
    /// A deleted row whose echo this change inserts with its Message-ID kept
    /// is left out of the pairing: that echo already carries the row's
    /// identity by its header, and the row would otherwise be the one
    /// optimistic row the swap's shape pairs with whatever other message of
    /// the user's own the same save brought in (one sent from Gmail on the
    /// web, whose Message-ID decodes to nothing). That message then took the
    /// sent bubble's view and the real echo mounted as a new one, for the
    /// transcript's life. With the record unreadable it could always happen;
    /// handing every unreported deletion in made it every reply's case
    /// (review of PR 748).
    func learnOutboundSendIdentityAliases(
        in notification: Notification,
        unreportedOptimisticDeletionIDs: Set<NSManagedObjectID>
    ) {
        let deletedObjects = contextObjects(forKeys: [NSDeletedObjectsKey], in: notification)
        let deletedMessageObjectIDs = Set(
            deletedObjects.compactMap { ($0 as? Message)?.objectID }
        ).union(unreportedOptimisticDeletionIDs)
        var deletedOptimisticIDs = deletedMessageObjectIDs.compactMap { objectID -> String? in
            guard let row = resolvedRowsByID[objectID],
                  row.isAwaitingSyncEcho else {
                return nil
            }
            return row.id
        }
        guard !deletedOptimisticIDs.isEmpty else { return }

        // The user's own rows this change inserted here, by what their
        // Message-ID decodes to: the optimistic ID of a send, or nothing.
        var optimisticIDsEchoedByHeader = Set<String>()
        var insertedEchoMessageIDs = Set<String>()
        for object in contextObjects(forKeys: [NSInsertedObjectsKey], in: notification) {
            guard let message = object as? Message,
                  !message.isDeleted,
                  message.isFromMe,
                  belongsToCurrentConversation(message) else {
                continue
            }
            if let optimisticID = message.messageIdValue.flatMap(MimeBuilder.optimisticMessageID(from:)) {
                optimisticIDsEchoedByHeader.insert(optimisticID)
            } else {
                insertedEchoMessageIDs.insert(message.id)
            }
        }
        deletedOptimisticIDs.removeAll(where: optimisticIDsEchoedByHeader.contains)
        guard !deletedOptimisticIDs.isEmpty else { return }

        var gmailMessageIDsByOptimisticID: [String: String] = [:]
        for object in deletedObjects {
            guard let record = object as? OutboundSendMutationRecord,
                  !record.isFault,
                  let gmailMessageID = record.remoteCommittedGmailMessageID,
                  !gmailMessageID.isEmpty else {
                continue
            }
            gmailMessageIDsByOptimisticID[record.id] = gmailMessageID
        }
        // The record of a row the change did not name is not in the change either. The
        // save that deleted it named its Gmail message at its will-save
        // (`consumedSendEchoIDs`), which is taken here, ahead of the pairing, so the
        // swap's shape is left to a row no record named. A row whose record names another
        // message than the one this change inserts is then never the shape's to pair.
        var optimisticIDsNamedAtWillSave = Set<String>()
        for (gmailMessageID, optimisticID) in consumedSendEchoIDs.withLock({ $0 })
            where gmailMessageIDsByOptimisticID[optimisticID] == nil {
            gmailMessageIDsByOptimisticID[optimisticID] = gmailMessageID
            optimisticIDsNamedAtWillSave.insert(optimisticID)
        }

        let learned = OutboundSendEchoIdentityPairing.aliases(
            deletedOptimisticRows: deletedOptimisticIDs.map {
                OutboundSendEchoIdentityPairing.DeletedOptimisticRow(
                    optimisticMessageID: $0,
                    gmailMessageID: gmailMessageIDsByOptimisticID[$0]
                )
            },
            insertedEchoMessageIDs: insertedEchoMessageIDs
        )
        guard !learned.isEmpty else { return }
        if outboundSendIdentityAliases.count + learned.count > Self.maxOutboundSendIdentityAliases {
            // A row shown under a dropped alias takes its own identity at its
            // next mapping: one remount of an old reply, no wrong row.
            outboundSendIdentityAliases.removeAll()
        }
        outboundSendIdentityAliases.merge(learned) { _, new in new }
        // Counts by source, so a log shows whether the will-save capture is what paired:
        // for one reply the shape gives the same pair, and the line said nothing of which.
        let sources = Self.echoPairSourceCounts(
            learned: learned,
            gmailMessageIDsByOptimisticID: gmailMessageIDsByOptimisticID,
            optimisticIDsNamedAtWillSave: optimisticIDsNamedAtWillSave
        )
        Log.diagnostic(
            .chatView,
            level: .info,
            "VirtualScroll paired \(learned.count) sync echo(es) with their optimistic rows conv=\(conversationId) fromMergedRecords=\(sources.mergedRecords) fromWillSaveCapture=\(sources.willSaveCapture) fromShape=\(sources.shape)",
            category: .ui
        )
    }

    func contextObjects(
        forKeys keys: [String],
        in notification: Notification
    ) -> Set<NSManagedObject> {
        keys.reduce(into: Set<NSManagedObject>()) { result, key in
            let objects = notification.userInfo?[key] as? Set<NSManagedObject> ?? []
            result.formUnion(objects)
        }
    }
}

/// The Persons a view-context change names, by objectID: the values a transcript row reads
/// of the changed ones, and the deleted ones. A row reads one Person, its From participant's
/// (`ChatMessageRowModel.senderPersonObjectID`), and of it only the display name and, where
/// the header names no address, the address (`ChatMessageRowModelMapper.shownSender`).
/// Nothing else of a Person reaches a row: the photo is the live Contacts match and
/// `Person.avatarURL` is dead (CLAUDE.md's Contacts bullet).
///
/// A row is re-mapped only where its own sender Person changed what the row shows, worked
/// out by the mapper's own `shownSender` from the Person's current values, or was deleted
/// (`changeWhatIsShown(by:)`). Until 2026-11-29 every Person in a change re-mapped every
/// window row whose sender has its address, with no compare (architecture review 2026-11,
/// gap-change-propagation-pipeline#1), and a Person is in almost every merge that touches
/// mail: an assignment of `MessageParticipant.person` puts the Person in its context's
/// updated objects with no changed values, though the relationship has had no inverse since
/// model 9, a re-point the Person it leaves too (measured on the iOS 27.0 simulator,
/// 2026-11-29), so every synced message's senders reach the open chat as refreshed Persons.
/// Each re-fetched and re-mapped those rows, up to the whole window, on the main thread, and
/// gave the rows they already had. A merged refresh carries no changed keys, so the compare
/// is of the Person's current values with the row's, never of `changedValues()`.
///
/// Two keys. By objectID: the row's own sender Person changed what the row shows, or was
/// deleted. And by address: another Person of the row's sender address now gives the row
/// other values than it shows, worked out the same way. The second is for a duplicate merge
/// (`DataCleanupService.mergeDuplicatePersons`), which points the loser's participants at the
/// survivor and deletes the loser in one save: where the view context had the survivor loaded
/// and not the loser, which is usual (a window's rows hold objectIDs, not objects), the change
/// names only the survivor, refreshed, and no deletion. Where the loser was loaded, its
/// deletion is reported and re-maps its rows by the first key. Either way the re-mapped row
/// reads the survivor. The second key still asks that the shown values differ, so a refresh
/// that changes nothing re-maps nothing, and a duplicate the merge has not reached re-maps
/// only where its values are not the row's (the row then reads its own Person again and shows
/// what it showed). A row with no sender Person (a message stored with no From participant)
/// takes neither: it reads no Person, and a merge points no participant of it anywhere. A
/// participant pointed at a Person of another address while the old one stays is not seen;
/// nothing in the app does that.
///
/// The values are read through KVC: the non-optional Swift accessor traps on a Person whose
/// row is gone, as `ConversationListViewModel`'s change observation notes.
private struct TranscriptPersonChanges {
    private struct Values {
        let email: String?
        let displayName: String?
    }

    private let valuesByObjectID: [NSManagedObjectID: Values]
    private let valuesByAddress: [String: [Values]]
    private let deletedObjectIDs: Set<NSManagedObjectID>

    init(changed: Set<NSManagedObject>, deleted: Set<NSManagedObject>) {
        var valuesByObjectID: [NSManagedObjectID: Values] = [:]
        var valuesByAddress: [String: [Values]] = [:]
        for object in changed {
            guard let person = object as? Person else { continue }
            let values = Values(
                email: person.value(forKey: "email") as? String,
                displayName: person.value(forKey: "displayName") as? String
            )
            valuesByObjectID[person.objectID] = values
            if let email = values.email {
                let address = EmailNormalizer.normalize(email)
                if !address.isEmpty {
                    valuesByAddress[address, default: []].append(values)
                }
            }
        }
        self.valuesByObjectID = valuesByObjectID
        self.valuesByAddress = valuesByAddress
        deletedObjectIDs = Set(deleted.compactMap { ($0 as? Person)?.objectID })
    }

    var isEmpty: Bool { valuesByObjectID.isEmpty && deletedObjectIDs.isEmpty }

    /// Whether the row's sender Person was deleted, or it or another Person of the row's
    /// sender address now gives another address or name than the row shows.
    func changeWhatIsShown(by row: ChatMessageRowModel) -> Bool {
        guard let personID = row.senderPersonObjectID else { return false }
        if deletedObjectIDs.contains(personID) { return true }
        if let values = valuesByObjectID[personID], shows(values, otherThan: row) {
            return true
        }
        guard let sender = row.effectiveSenderEmail else { return false }
        return valuesByAddress[EmailNormalizer.normalize(sender)]?.contains {
            shows($0, otherThan: row)
        } ?? false
    }

    private func shows(_ values: Values, otherThan row: ChatMessageRowModel) -> Bool {
        let shown = ChatMessageRowModelMapper.shownSender(
            headerSenderEmail: row.senderEmail,
            personEmail: values.email,
            personDisplayName: values.displayName
        )
        return shown.email != row.effectiveSenderEmail ||
            shown.displayName != row.senderInfoDisplayName
    }
}
