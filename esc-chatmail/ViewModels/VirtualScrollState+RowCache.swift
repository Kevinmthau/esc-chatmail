import Foundation
import CoreData
import os

// MARK: - Row cache and page loading

extension VirtualScrollState {
    func setMessageWindow(_ window: MessageWindow) {
        messageWindow = window
        resolvedRowsByAbsoluteIndex.removeAll()
        localSendAppendedMessageIDs.removeAll()

        let allowedIDs = Set(window.messageIDs)
        resolvedRowsByID = resolvedRowsByID.filter { allowedIDs.contains($0.key) }
        // A row found gone is remembered only while a window still holds it.
        unreportedOptimisticDeletionIDsAwaitingReload.formIntersection(allowedIDs)
    }

    func invalidateCachedRows(for objectIDs: Set<NSManagedObjectID>) {
        guard !objectIDs.isEmpty else { return }

        for objectID in objectIDs {
            resolvedRowsByID.removeValue(forKey: objectID)
        }

        resolvedRowsByAbsoluteIndex = resolvedRowsByAbsoluteIndex.filter { _, row in
            !objectIDs.contains(row.objectID)
        }
    }

    /// Only permanent IDs cross to the private queue. A row still unsaved in the view
    /// context, an evicted memo or a failed warm takes the mapper's ordinary cold path.
    func warmRows(for messageIDs: [NSManagedObjectID]) async {
        let savedIDs = messageIDs.filter { !$0.isTemporaryID }
        guard !savedIDs.isEmpty, !Task.isCancelled else { return }
        await rowMemoWarmer(savedIDs, makeBackgroundContext(), forwardMemo)
    }

    /// Run in the requesting task at its priority. The Core Data queue does not carry the
    /// current Swift task, so relay cancellation into the row loop explicitly.
    nonisolated static func warmRowMemos(
        _ messageIDs: [NSManagedObjectID],
        in context: NSManagedObjectContext,
        forwardMemo: ForwardSummaryMemo = .current
    ) async {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        await withTaskCancellationHandler {
            await context.perform {
                // A reload can span several history pages. Fetch a page at a time so
                // cancellation or a large window does not fault every body up front.
                let batchSize = 50
                for start in stride(from: 0, to: messageIDs.count, by: batchSize) {
                    guard !cancelled.withLock({ $0 }) else { return }
                    let end = min(start + batchSize, messageIDs.count)
                    let request = NSFetchRequest<Message>(entityName: "Message")
                    request.predicate = NSPredicate(format: "SELF IN %@", Array(messageIDs[start..<end]))
                    request.relationshipKeyPathsForPrefetching = ["attachments"]
                    guard let messages = try? context.fetch(request) else { return }
                    for message in messages {
                        guard !cancelled.withLock({ $0 }) else { return }
                        let isInvite = message.isLikelyCalendarInvite
                        message.warmCalendarInviteDetails(isLikelyCalendarInvite: isInvite)
                        _ = message.storedSharedDocumentLinks
                        _ = message.forwardedRowSummary(computeOnMiss: true, memo: forwardMemo)
                    }
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    // The original bug was caused by fetching `Message` instances in a background
    // context and then storing those managed objects on `@MainActor` state. We now
    // re-resolve background-fetched object IDs on the viewContext before mapping
    // them into lightweight row snapshots for SwiftUI.
    func resolveRowsOnViewContextThrowing(
        for messageIDs: [NSManagedObjectID]
    ) throws -> [ChatMessageRowModel] {
        guard !messageIDs.isEmpty else { return [] }

        let interval = AppSignposts.begin("ChatRowMapping")
        defer { AppSignposts.end(interval) }

        let request = NSFetchRequest<Message>(entityName: "Message")
        request.predicate = NSPredicate(format: "SELF IN %@", messageIDs)
        request.fetchBatchSize = messageIDs.count
        request.relationshipKeyPathsForPrefetching = ["attachments"]

        let fetchedMessages = try viewContext.fetch(request).filter { !$0.isDeleted }
        let fetchedRows = ChatMessageRowModelMapper.map(fetchedMessages, forwardMemo: forwardMemo, outboundSendIdentityAliases: outboundSendIdentityAliases)
        let resolvedRows: [NSManagedObjectID: ChatMessageRowModel] = Dictionary(
            uniqueKeysWithValues: zip(fetchedMessages, fetchedRows).map { message, row in
                (message.objectID, row)
            }
        )

        for objectID in messageIDs {
            if let row = resolvedRows[objectID] {
                resolvedRowsByID[objectID] = row
            } else {
                resolvedRowsByID.removeValue(forKey: objectID)
            }
        }

        return messageIDs.compactMap { resolvedRows[$0] }
    }

    /// `resolveRowsOnViewContextThrowing` for only the IDs whose cached rows
    /// are kept fresh: those of the current window, which
    /// `handleViewContextChange` evicts on view-context updates, refreshes
    /// and deletions of the message or its attachments (the same rows the
    /// covered-window path renders from `resolveCachedRows`). Anything else
    /// in the cache (rows a superseded preload resolved after the window
    /// moved on) is re-mapped, because nothing evicts it.
    func resolveRowsReusingCacheThrowing(
        for messageIDs: [NSManagedObjectID]
    ) throws -> [ChatMessageRowModel] {
        let uncachedMessageIDs = uncachedRowsForSlide(messageIDs)
        if !uncachedMessageIDs.isEmpty {
            _ = try resolveRowsOnViewContextThrowing(for: uncachedMessageIDs)
        }
        return messageIDs.compactMap { resolvedRowsByID[$0] }
    }

    func uncachedRowsForSlide(_ messageIDs: [NSManagedObjectID]) -> [NSManagedObjectID] {
        let trustedMessageIDs = Set(messageWindow?.messageIDs ?? [])
        return messageIDs.filter {
            !trustedMessageIDs.contains($0) || resolvedRowsByID[$0] == nil
        }
    }

    func row(atAbsoluteIndex index: Int) -> ChatMessageRowModel? {
        guard let window = messageWindow,
              window.contains(index: index) else {
            return nil
        }

        let relativeIndex = index - window.startIndex
        guard relativeIndex >= 0, relativeIndex < window.messageIDs.count else {
            return nil
        }

        return resolveCachedRow(for: window.messageIDs[relativeIndex])
    }

    /// The row at `index` for the transcript's grouping, which reads one row
    /// past each edge of the window: a window row from the cache, else the
    /// window's neighbour by its ID (`MessageWindow.neighborID`), else an
    /// OFFSET fetch. Each answer outside the window is memoized by index, and
    /// that memo is what `handleViewContextChange` evicts a refreshed row
    /// from. The view's body asks for the row after the window on every
    /// publish of a historical window (`senderGroupingMessages`), so the
    /// OFFSET fetch, whose cost grows with the window's depth, ran on the
    /// main thread at every scroll step (architecture review 2026-11,
    /// chat-transcript-ui#2); with the window's neighbour it is a lookup by
    /// ID. A latest window has no row after it, and `totalMessageCount`
    /// bounds the read, so it never looks ahead.
    func rowForGrouping(atAbsoluteIndex index: Int) -> ChatMessageRowModel? {
        if messageWindow?.contains(index: index) == true {
            return row(atAbsoluteIndex: index)
        }

        guard index >= 0, index < totalMessageCount else { return nil }
        if let cached = resolvedRowsByAbsoluteIndex[index] {
            return cached
        }
        guard let transcriptPredicate = groupingTranscriptPredicate() else { return nil }

        if let window = messageWindow,
           let neighborID = window.neighborID(atAbsoluteIndex: index),
           let row = resolveNeighborRow(
               neighborID,
               atAbsoluteIndex: index,
               of: window,
               transcriptPredicate: transcriptPredicate
           ) {
            resolvedRowsByAbsoluteIndex[index] = row
            return row
        }

        let request = NSFetchRequest<Message>(entityName: "Message")
        request.predicate = transcriptPredicate
        request.sortDescriptors = Self.messageSortDescriptors
        request.fetchOffset = index
        request.fetchLimit = 1
        request.fetchBatchSize = 1
        request.includesPendingChanges = true
        request.relationshipKeyPathsForPrefetching = ["participants", "participants.person", "attachments"]

        guard let message = try? viewContext.fetch(request).first,
              !message.isDeleted else {
            return nil
        }

        let row = ChatMessageRowModelMapper.map(message, forwardMemo: forwardMemo, outboundSendIdentityAliases: outboundSendIdentityAliases)
        resolvedRowsByID[message.objectID] = row
        resolvedRowsByAbsoluteIndex[index] = row
        return row
    }

    /// The predicate the grouping reads rows outside the window with.
    /// `currentConversationObjectID` caches permanent IDs only, so an unsaved
    /// conversation keeps the UUID form.
    private func groupingTranscriptPredicate() -> NSPredicate? {
        guard let conversationUUID = UUID(uuidString: conversationId) else { return nil }
        if let conversationObjectID = currentConversationObjectID(),
           !conversationObjectID.isTemporaryID {
            return MessagePredicates.visibleInChat(conversationObjectID: conversationObjectID)
        }
        return MessagePredicates.visibleInChat(conversationId: conversationUUID)
    }

    /// The window's neighbour `objectID` at `index`, mapped fresh, or nil
    /// where it is no longer the row there as far as can be told cheaply:
    /// the transcript no longer selects it (deleted, moved to another
    /// conversation, given a label the chat leaves out), or it no longer
    /// sorts beyond the window's edge row. Nil sends the caller to the OFFSET
    /// fetch. Fetched with the transcript's predicate and the ID, not taken
    /// from `resolvedRowsByID`: outside the window that cache keeps whatever
    /// a superseded preload mapped, which nothing evicts
    /// (`resolveRowsReusingCacheThrowing`).
    ///
    /// What this cannot see is a row that came to sort between the window
    /// and its neighbour while the window stayed. An insertion does that, and
    /// `handleViewContextChange` clears the neighbours when an insertion
    /// raises the count, where it clears this memo too. So does a stored
    /// message that comes into the transcript without an insertion (a label
    /// change: taken out of Trash, Not Spam; or moved into this conversation
    /// by a merge), and a stored message's date changing, which Gmail does
    /// not do; those clear nothing here, until the reconciliation they ask
    /// for loads a window with new neighbours. The OFFSET fetch's index memo
    /// has the same gap.
    private func resolveNeighborRow(
        _ objectID: NSManagedObjectID,
        atAbsoluteIndex index: Int,
        of window: MessageWindow,
        transcriptPredicate: NSPredicate
    ) -> ChatMessageRowModel? {
        let isAbove = index < window.startIndex
        guard let edgeID = isAbove ? window.messageIDs.first : window.messageIDs.last,
              let edgeRow = resolveCachedRow(for: edgeID) else {
            return nil
        }

        let request = NSFetchRequest<Message>(entityName: "Message")
        request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            transcriptPredicate,
            NSPredicate(format: "SELF IN %@", [objectID])
        ])
        request.fetchLimit = 1
        request.includesPendingChanges = true
        request.relationshipKeyPathsForPrefetching = ["participants", "participants.person", "attachments"]

        guard let message = try? viewContext.fetch(request).first,
              !message.isDeleted else {
            return nil
        }
        let order = compareSortOrder(message, to: edgeRow)
        guard order == (isAbove ? .orderedAscending : .orderedDescending) else {
            return nil
        }

        let row = ChatMessageRowModelMapper.map(message, forwardMemo: forwardMemo, outboundSendIdentityAliases: outboundSendIdentityAliases)
        resolvedRowsByID[message.objectID] = row
        return row
    }

    func resolveCachedRows(for messageIDs: [NSManagedObjectID]) -> [ChatMessageRowModel] {
        let uncachedMessageIDs = messageIDs.filter {
            resolvedRowsByID[$0] == nil
        }
        if !uncachedMessageIDs.isEmpty {
            do {
                _ = try resolveRowsOnViewContextThrowing(
                    for: uncachedMessageIDs
                )
            } catch {
                Log.error(
                    "Failed to batch-resolve cached chat rows",
                    category: .coreData,
                    error: error
                )
                // Preserve the prior best-effort behavior on an exceptional
                // batch failure; the normal scroll path remains batched.
                for objectID in uncachedMessageIDs {
                    _ = resolveCachedRow(for: objectID)
                }
            }
        }

        return messageIDs.compactMap { resolvedRowsByID[$0] }
    }

    func resolveCachedRow(for objectID: NSManagedObjectID) -> ChatMessageRowModel? {
        if let cached = resolvedRowsByID[objectID] {
            return cached
        }

        // An invalidated fault can still report !isDeleted until it is fired.
        // Fetch faults by ID so a missing store row never reaches the mapper.
        if let registered = viewContext.registeredObject(for: objectID) as? Message,
           !registered.isDeleted, !registered.isFault {
            let row = ChatMessageRowModelMapper.map(registered, forwardMemo: forwardMemo, outboundSendIdentityAliases: outboundSendIdentityAliases)
            resolvedRowsByID[objectID] = row
            return row
        }

        do {
            return try resolveRowsOnViewContextThrowing(for: [objectID]).first
        } catch {
            resolvedRowsByID.removeValue(forKey: objectID)
            return nil
        }
    }

    /// `conversationObjectID` is the conversation's permanent objectID where
    /// the caller already has it (the scroll state keeps the one its first
    /// load resolved). With it the load does not look the conversation up.
    nonisolated static func loadMessagePage(
        conversationId: String,
        range: Range<Int>,
        conversationObjectID: NSManagedObjectID? = nil,
        in context: NSManagedObjectContext
    ) async -> VirtualScrollMessagePage {
        guard let conversationUUID = UUID(uuidString: conversationId) else {
            return VirtualScrollMessagePage(messageIDs: [], totalCount: 0)
        }

        return await context.perform {
            do {
                // This load reads the store only, and a conversation the
                // store has no row for has no stored messages either.
                guard let transcript = try transcriptPredicate(
                    conversationUUID: conversationUUID,
                    knownConversationObjectID: conversationObjectID,
                    includesPendingChanges: false,
                    in: context
                ) else {
                    return VirtualScrollMessagePage(messageIDs: [], totalCount: 0)
                }
                let predicate = transcript.predicate

                var fetchedIDs: [NSManagedObjectID] = []
                if !range.isEmpty {
                    // One row more on each side, in the same query: the
                    // page's neighbours (`VirtualScrollMessagePage`).
                    let fetchRange = VirtualScrollMessagePage.neighborFetchRange(for: range)
                    let request = NSFetchRequest<NSManagedObjectID>(entityName: "Message")
                    request.predicate = predicate
                    request.sortDescriptors = messageSortDescriptors
                    request.fetchOffset = fetchRange.lowerBound
                    request.fetchLimit = fetchRange.count
                    request.fetchBatchSize = 20
                    request.includesPendingChanges = false
                    request.resultType = .managedObjectIDResultType
                    fetchedIDs = try context.fetch(request)
                }
                let split = VirtualScrollMessagePage.splittingNeighbors(
                    fetchedIDs,
                    requestedRange: range
                )

                // Keep count() on the background context so window sizing stays cheap and
                // the main actor only resolves the IDs it actually needs to render.
                let countRequest = NSFetchRequest<NSFetchRequestResult>(entityName: "Message")
                countRequest.predicate = predicate
                countRequest.includesPendingChanges = false
                let totalCount = try context.count(for: countRequest)

                return VirtualScrollMessagePage(
                    messageIDs: split.rows,
                    totalCount: totalCount,
                    conversationObjectID: transcript.conversationObjectID,
                    previousNeighborID: split.previous,
                    nextNeighborID: split.next
                )
            } catch {
                return VirtualScrollMessagePage(
                    messageIDs: [],
                    totalCount: 0,
                    fetchErrorDescription: error.localizedDescription
                )
            }
        }
    }

    nonisolated static func loadPendingMessagePage(
        conversationId: String,
        range: Range<Int>,
        conversationObjectID: NSManagedObjectID? = nil,
        in context: NSManagedObjectContext
    ) async -> VirtualScrollMessagePage {
        guard let conversationUUID = UUID(uuidString: conversationId) else {
            return VirtualScrollMessagePage(messageIDs: [], totalCount: 0)
        }

        return await context.perform {
            do {
                // With pending changes in play, a conversation this lookup
                // cannot name (one deleted but not yet saved, say) keeps the
                // UUID form and whatever it selected before.
                let transcript = try transcriptPredicate(
                    conversationUUID: conversationUUID,
                    knownConversationObjectID: conversationObjectID,
                    includesPendingChanges: true,
                    in: context
                )
                let predicate = transcript?.predicate
                    ?? MessagePredicates.visibleInChat(conversationId: conversationUUID)

                var fetchedMessages: [Message] = []
                if !range.isEmpty {
                    // The neighbours too, as `loadMessagePage` reads them.
                    let fetchRange = VirtualScrollMessagePage.neighborFetchRange(for: range)
                    let request = NSFetchRequest<Message>(entityName: "Message")
                    request.predicate = predicate
                    request.sortDescriptors = messageSortDescriptors
                    request.fetchOffset = fetchRange.lowerBound
                    request.fetchLimit = fetchRange.count
                    request.fetchBatchSize = 20
                    request.includesPendingChanges = true
                    fetchedMessages = try context.fetch(request)
                }
                let split = VirtualScrollMessagePage.splittingNeighbors(
                    fetchedMessages.map(\.objectID),
                    requestedRange: range
                )

                let countRequest = NSFetchRequest<NSFetchRequestResult>(entityName: "Message")
                countRequest.predicate = predicate
                countRequest.includesPendingChanges = true
                let totalCount = try context.count(for: countRequest)

                return VirtualScrollMessagePage(
                    messageIDs: split.rows,
                    totalCount: totalCount,
                    conversationObjectID: transcript?.conversationObjectID,
                    previousNeighborID: split.previous,
                    nextNeighborID: split.next
                )
            } catch {
                return VirtualScrollMessagePage(
                    messageIDs: [],
                    totalCount: 0,
                    fetchErrorDescription: error.localizedDescription
                )
            }
        }
    }

    /// The transcript's predicate for the conversation with this UUID, with
    /// the conversation's permanent objectID where it has one, or nil when
    /// `context` finds no such conversation. Call inside `context.perform`.
    ///
    /// The conversation is looked up by its UUID, unless the caller hands in
    /// the permanent objectID an earlier load resolved
    /// (`knownConversationObjectID`): the lookup is a fetch by a UUID (with
    /// no index on it before model 8, a read of every conversation), and a
    /// chat that pages as it scrolls made it at every page.
    /// The messages are then asked for by the objectID, which SQLite answers
    /// from the conversation's own message index whatever statistics the
    /// store has. A known ID whose conversation the store no longer has
    /// selects no messages, which is the lookup's "no such conversation".
    /// Filtering messages on `conversation.id` instead joins every message to
    /// its conversation, and without statistics SQLite reads the whole
    /// message table for a page and again for its count
    /// (`docs/scalability-review.md`, `chat-transcript-uuid-join-offset-paging`).
    ///
    /// A conversation that is not saved yet has a temporary objectID, which
    /// names no row; it keeps the UUID form, which also matches its unsaved
    /// messages. (Core Data did answer the object form for a temporary ID on
    /// the context that holds it when this was written, but nothing says it
    /// must, and a background context cannot resolve one at all.)
    nonisolated static func transcriptPredicate(
        conversationUUID: UUID,
        knownConversationObjectID: NSManagedObjectID? = nil,
        includesPendingChanges: Bool,
        in context: NSManagedObjectContext
    ) throws -> (predicate: NSPredicate, conversationObjectID: NSManagedObjectID?)? {
        if let knownConversationObjectID, !knownConversationObjectID.isTemporaryID {
            return (
                MessagePredicates.visibleInChat(conversationObjectID: knownConversationObjectID),
                knownConversationObjectID
            )
        }

        let request = NSFetchRequest<NSManagedObjectID>(entityName: "Conversation")
        request.predicate = ConversationPredicates.id(conversationUUID)
        request.resultType = .managedObjectIDResultType
        request.fetchLimit = 1
        request.includesPendingChanges = includesPendingChanges

        guard let conversationObjectID = try context.fetch(request).first else { return nil }
        guard !conversationObjectID.isTemporaryID else {
            return (MessagePredicates.visibleInChat(conversationId: conversationUUID), nil)
        }
        return (MessagePredicates.visibleInChat(conversationObjectID: conversationObjectID), conversationObjectID)
    }

    nonisolated private static var messageSortDescriptors: [NSSortDescriptor] {
        [
            NSSortDescriptor(key: "internalDate", ascending: true),
            NSSortDescriptor(key: "id", ascending: true)
        ]
    }
}
