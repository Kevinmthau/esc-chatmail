import Foundation
import CoreData

// MARK: - Tail append

extension VirtualScrollState {
    /// The rows a change adds after a latest-following window's last row, which
    /// `handleViewContextChange` may append to the window in place, or nil when the
    /// change must take the full latest-window reload.
    ///
    /// Why it exists: the full path answered an insertion with a reconcile task that
    /// re-counted the conversation on the main queue and re-fetched and re-mapped
    /// every row of the window (up to `maxWindowSize`). For the user's own send that
    /// was several main-queue turns plus a superseded load before the bubble
    /// existed, all landing on the frame the reply should appear in. For a sync
    /// arrival in a followed chat it was two COUNTs, an OFFSET fetch and a re-map on
    /// the main queue for every message (architecture review 2026-11,
    /// chat-transcript-ui#2, the arrivals; scalability-review's
    /// `chat-reconcile-main-count-offset`): from the merge to the publish, a median
    /// of 3.1 ms at 2,000 messages and 15.5 ms at 20,000, with five fetches on the
    /// view context, where the append takes under 1 ms at both sizes and fetches
    /// nothing (a throwaway hosted probe on a SQLite store with the default
    /// configuration, iOS 27.0 simulator, 2026-11-29). The fast path maps only the
    /// new rows, from the objects the notification already delivered, takes the
    /// count by the delta, and publishes them in the same turn.
    ///
    /// Deliberately narrow; every other change keeps the full reload, which is also
    /// the healing path for rows changed without a precise notification (so a
    /// dataset change never reuses cached rows wholesale: only this append, and a
    /// scroll slide over the current window's rows, reuse any). An append that took
    /// a sync arrival asks for that healing in its place: a count of the
    /// conversation's visible messages, off the main thread, which reloads the
    /// window where it disagrees (`scheduleAppendedArrivalCountCheck`), because a
    /// change the view context never saw (a merge of another conversation's unloaded
    /// messages into this one, which posts no Message keys) was healed only by the
    /// reload an arrival used to take. A re-dating it never saw leaves the count
    /// alone and waits for the post-sync validation, which a later `.syncCompleted`
    /// schedules. It requires:
    /// - no load in flight (a load owns the user's current scroll intent), no
    ///   dataset reconcile scheduled and not yet started (`datasetReconcileTaskKey`:
    ///   an append replaces the window, and a reconcile queued for an earlier change
    ///   then finds a window it did not capture and does nothing, which left a row
    ///   moved to Trash or re-dated by that change on screen; the arrival takes the
    ///   reload instead, whose task replaces the queued one), and a loaded initial
    ///   window;
    /// - a window that follows the latest messages and genuinely abuts the tail: the
    ///   count is not stale (`window.endIndex == totalMessageCount`, no unpublished
    ///   pending insertions, no unclassified-refresh count reconciliation
    ///   outstanding);
    /// - an insertion-only change. The caller rules out deletions, ordered updates
    ///   and ambiguous refreshes, and so keeps the send's echo on the reload: sync
    ///   saves the echo's insert and the optimistic row's delete together, and owns
    ///   that replacement. The merge names that delete only where the view context
    ///   still holds the optimistic message, which it usually does not, so the
    ///   caller also asks the store (`unreportedOptimisticRowDeletions`);
    /// - every visible inserted message of this conversation has a permanent ID and
    ///   sorts strictly after the window's last row. An arrival dated earlier (a
    ///   delayed delivery, a skewed date) goes to the reload, which places it.
    ///
    /// Returns the messages in dataset order (`internalDate`, then `id`).
    func tailAppendMessages(
        in notification: Notification,
        window: MessageWindow,
        knownTotalCount: Int
    ) -> [Message]? {
        guard windowLoadLifecycle == .idle,
              !taskManager.hasTask(datasetReconcileTaskKey),
              initialLoadPhase == .loaded,
              shouldFollowLatestWindow(window),
              pendingInsertedMessageEvents.isEmpty,
              window.endIndex == totalMessageCount,
              window.messageIDs.count == window.endIndex - window.startIndex,
              !needsUnclassifiedRefreshCountReconciliation,
              let boundaryMessageID = window.messageIDs.last,
              let boundaryRow = resolveCachedRow(for: boundaryMessageID) else {
            return nil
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
        guard !insertedMessages.isEmpty,
              knownTotalCount == totalMessageCount + insertedMessages.count else {
            return nil
        }

        let windowMessageIDs = Set(window.messageIDs)
        for message in insertedMessages {
            guard !message.isDeleted,
                  !message.objectID.isTemporaryID,
                  !windowMessageIDs.contains(message.objectID),
                  compareSortOrder(message, to: boundaryRow) == .orderedDescending else {
                return nil
            }
        }

        // The page loaders sort by `internalDate` then `id`; `compare` matches
        // the store's ordering for the ASCII identifiers rows carry.
        return insertedMessages.sorted { lhs, rhs in
            if lhs.internalDate != rhs.internalDate {
                return lhs.internalDate < rhs.internalDate
            }
            return lhs.id.compare(rhs.id) == .orderedAscending
        }
    }

    /// Appends `messages` (from `tailAppendMessages`) to `window` and
    /// publishes the result in the caller's turn, mirroring what a latest
    /// reload would publish for the same change: the window keeps its
    /// accumulated rows (front-trimmed to the cap), the count and the window
    /// end agree — so the view's grouping lookahead never runs its body-time
    /// offset fetch for an unpublished tail row — and the pending
    /// inserted-message events resolve against the new layout for the
    /// auto-read pipeline. Rows invalidated by this same notification are
    /// re-mapped by `resolveCachedRows`; the rest are the window's own rows,
    /// which `handleViewContextChange` keeps fresh. Only the user's own
    /// optimistic rows get an entrance animation
    /// (`localSendAppendedMessageIDs`): a sync arrival appears without one, as
    /// the reload published it. An append with a sync arrival in it asks for the
    /// count check that stands in for the reload's healing (`tailAppendMessages`,
    /// `scheduleAppendedArrivalCountCheck`); one of the user's own sends alone asks
    /// for none, as before sync arrivals were appended. The post-sync validation it
    /// schedules runs only where a `.syncCompleted` left one owed.
    func publishTailAppend(
        _ messages: [Message],
        to window: MessageWindow
    ) {
        let appendedRows = ChatMessageRowModelMapper.map(
            messages,
            forwardMemo: forwardMemo,
            outboundSendIdentityAliases: outboundSendIdentityAliases
        )
        let appendedMessageIDs = messages.map(\.objectID)
        // At the tail, so no row below; the row above stays the window's, or
        // a front trim drops a new one.
        let extendedWindow = MessageWindow(
            startIndex: window.startIndex,
            endIndex: window.endIndex + appendedMessageIDs.count,
            messageIDs: window.messageIDs + appendedMessageIDs,
            isLoading: false,
            previousNeighborID: window.previousNeighborID
        ).frontTrimmed(to: configuration.maxWindowSize)

        setMessageWindow(extendedWindow)
        for (objectID, row) in zip(appendedMessageIDs, appendedRows) {
            resolvedRowsByID[objectID] = row
        }
        // `handleViewContextChange` already raised the count to this value;
        // the guard only avoids a redundant publish.
        if totalMessageCount != extendedWindow.endIndex {
            totalMessageCount = extendedWindow.endIndex
        }
        if scrollPosition < extendedWindow.startIndex {
            // A trim moved the head past the tracked position; park it at the
            // head like a latest reload does (`loadLatestWindow`).
            scrollPosition = extendedWindow.startIndex
        }
        // After `setMessageWindow`, which clears the previous send's set.
        localSendAppendedMessageIDs = Set(messages.compactMap { message in
            OutboundSendDeliveryState.localOptimisticMessageID(for: message) == nil
                ? nil
                : message.objectID
        })
        if localSendAppendedMessageIDs.count < appendedMessageIDs.count {
            scheduleAppendedArrivalCountCheck()
        }
        visibleMessages = resolveCachedRows(for: extendedWindow.messageIDs)
        resolvePendingInsertedMessageEvents()
        schedulePostSyncDatasetReconciliationIfNeeded()
        Log.diagnostic(
            .chatView,
            level: .info,
            "VirtualScroll tail appended in place conv=\(conversationId) appended=\(appendedMessageIDs.count) localSends=\(localSendAppendedMessageIDs.count) window=\(extendedWindow.startIndex)..<\(extendedWindow.endIndex)",
            category: .ui
        )
    }

    /// After an append that took a sync arrival, counts the conversation's visible
    /// messages off the main thread (`loadTotalMessageCount`, the page loader's
    /// background context) and reloads the window where the store counts other than
    /// the window does: the healing the reload gave every arrival, for a change the
    /// view context never saw (`tailAppendMessages`). It refuses no append while it
    /// waits, and a burst of arrivals takes one count, 50 ms after the last
    /// (`taskManager.run` replaces the waiting check). A mismatch reloads through
    /// the dataset-reconcile task, which an append refuses to run over. An arrival
    /// saved but not yet merged when the count is read costs two reloads: the check's,
    /// which includes it, and then one more, because the arrival's merge, refused as a
    /// row the window already holds, counts it again and overshoots the count. That
    /// arrival is then not handed to auto-read, and the second reload keeps only the
    /// latest `visibleItemCount` rows; it needs the check's reload to publish before the
    /// arrival's merge, which automatic merging normally orders the other way (the
    /// review's reading, not reproduced). The count took a median of 0.5 ms at
    /// 2,000 messages and 2.4 ms at 20,000 (a throwaway hosted probe on a SQLite
    /// store, iOS 27.0 simulator, 2026-11-29).
    func scheduleAppendedArrivalCountCheck() {
        taskManager.run(appendedArrivalCountCheckTaskKey) { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 50_000_000)
            } catch {
                return
            }
            await self?.checkCountAfterAppendedArrival()
        }
    }

    private func checkCountAfterAppendedArrival() async {
        let observedCount = await loadTotalMessageCount(
            preferPendingConversationMessages: hasPendingInsertedMessagesInConversation
        )
        guard !Task.isCancelled,
              let observedCount,
              observedCount != totalMessageCount,
              let window = messageWindow else {
            return
        }

        messageDatasetGeneration &+= 1
        Log.diagnostic(
            .chatView,
            level: .info,
            "VirtualScroll appended arrival count check disagreed conv=\(conversationId) store=\(observedCount) window=\(totalMessageCount)",
            category: .ui
        )
        if isLoadingMore {
            needsDatasetReconciliationAfterCurrentLoad = true
            return
        }
        let shouldFollowLatestWindow = shouldFollowLatestWindow(window)
        taskManager.run(datasetReconcileTaskKey) { [weak self] in
            guard let self else { return }
            await self.reconcileWindowAfterDatasetMutation(
                window: window,
                shouldFollowLatestWindow: shouldFollowLatestWindow
            )
        }
    }
}
