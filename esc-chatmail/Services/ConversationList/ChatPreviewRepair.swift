import CoreData
import Foundation
import os

/// Rewrites persisted `Message.chatPreviewText` in ID-ordered batches, and with
/// it, in the re-derivation pass, `Message.cleanedSnippet`, the list's text; a
/// conversation whose list line was the row's is rolled up after (`ListLine`).
/// The caller owns the account lease, pending-send serialization, save, and durable
/// cursor checkpoint. A batch is derived with no gate held (`deriveNextBatch`)
/// and applied inside the cleanup-sensitive gate (`applyDerivation`), which
/// reads the pending sends again and writes a preview only where the row still
/// holds the one the derivation saw. Messages in conversations with a pending
/// `OutboundSendMutationRecord` are deferred, never rewritten; once the main
/// scan drains, only those deferred conversations are retried.
///
/// Cancelling the calling task stops a batch at its next row
/// (`performBatch`): the batch throws `CancellationError`, and the caller
/// discards it and rolls the context back, as for any other thrown batch.
///
/// Split across:
/// - `ChatPreviewRepair.swift` - passes, batches, and preview derivation
/// - `ChatPreviewRepair+Checkpoint.swift` - the durable checkpoint and its
///   deferred-conversation list, including legacy checkpoint decoding
/// - `ChatPreviewRepair+RetryAnchors.swift` - the deferred conversations
///   that hash-changing conversation maintenance must leave in place
/// - `ChatPreviewRepair+Derivation.swift` - the derive step's values and the
///   repair's error
struct ChatPreviewRepair {
    enum Pass: Sendable {
        /// Re-derives received previews and cleaned snippets from local HTML
        /// after a derivation change (keyed by
        /// `CacheVersioning.chatPreviewDerivationVersion`), each by ingest's
        /// own derivation. Scans every received row, not just `bodyStorageURI`
        /// ones: recovery stores HTML under the message ID alone, and those
        /// rows must not be stranded on an old derivation. Rows with no local
        /// HTML derive nothing and keep their saved preview and snippet.
        case receivedHTMLRederivation
        /// Fills blank previews with exactly the text the bubble loader's
        /// compatibility path already shows, from local sources only, so those
        /// rows stop re-deriving on every load. Rows whose bubble depends on
        /// something a stored preview would change are left blank; see
        /// `backfilledPreview`.
        case blankPreviewBackfill
    }

    /// The deferred-retry sweep's position within one run. Deliberately never
    /// persisted (see `ConversationLaunchRepairCoordinator.runChatPreviewPass`).
    struct RetryCursor: Sendable, Equatable {
        /// `DeferredConversation.sortKey` of the conversation the sweep is in,
        /// or has just passed.
        var conversationKey: String
        /// The last row re-derived in that conversation, or nil once the
        /// sweep is done with it (finished, still pending, or gone).
        var afterMessageID: String?
    }

    struct Batch: Sendable {
        enum Phase: Sendable {
            /// One ID-ordered slice of the full scan.
            case mainScan
            /// One slice of the deferred-conversation sweep.
            case deferredRetry
            /// Maps a checkpoint's legacy per-message deferred IDs to their
            /// conversations; derives nothing.
            case legacyDeferredMigration
        }

        var phase: Phase = .mainScan
        /// Main scan only: the scan cursor.
        var lastMessageID: String?
        var changedMessageIDs: Set<String> = []
        /// The conversations whose list line was the text of a row this batch
        /// rewrote, and may now be its new text (`ListLine`). The coordinator
        /// rolls them up in their turns before the batch's save, in its context.
        var listLineConversationIDs: Set<NSManagedObjectID> = []
        /// Main scan: no rows remain after the cursor. Deferred retry: this
        /// batch is done with the last deferred conversation.
        var didDrain = false
        /// Main scan: conversations whose rows this batch skipped for a
        /// pending `OutboundSendMutationRecord`. Legacy migration: the current
        /// conversations of the legacy deferred rows.
        var deferredConversations: [DeferredConversation] = []
        /// Deferred retry only: conversations this batch finished, whose rows
        /// are all re-derived (or that have no rows left to find). Each leaves
        /// the deferred list; still-pending conversations are never listed.
        var retriedConversationIDs: [UUID] = []
        /// Deferred retry only: where the next retry batch of this run resumes.
        var retryCursor: RetryCursor?
    }

    let htmlContentHandler: HTMLContentHandler
    var pass: Pass = .receivedHTMLRederivation
    /// The launch pass's poison-row guard. A quarantined row keeps its stored
    /// preview and is passed like a row whose derivation changed nothing; nil
    /// (tests, and any caller that is not a launch pass) derives every row.
    var rowQuarantine: LaunchPassRowQuarantine?
#if DEBUG
    /// Test seam: runs on the context's queue after each row a batch derives,
    /// so a test can land a cancellation between two rows of one batch.
    var didDeriveRow: (@Sendable (_ messageID: String) -> Void)?
    /// Test seam: runs on the apply step's context queue after each row it
    /// writes or leaves, so a test can land an account transition between a
    /// batch's apply and its save.
    var didApplyRow: (@Sendable (_ messageID: String) -> Void)?
#endif

    /// The calling task's cancellation, in a form a `context.perform` block
    /// can read. That block runs on the context's queue with no current Swift
    /// task, so in there `Task.isCancelled` is always false and
    /// `Task.checkCancellation()` never throws, however long ago the caller
    /// was cancelled (a closure that evaluates `Task.isCancelled` inside the
    /// block is equally blind). `performBatch` sets this from the calling
    /// task's cancellation handler instead, and the batch loops read it.
    private final class BatchCancellation: Sendable {
        private let isCancelled = OSAllocatedUnfairLock(initialState: false)

        func cancel() {
            isCancelled.withLock { $0 = true }
        }

        func check() throws {
            if isCancelled.withLock({ $0 }) {
                throw CancellationError()
            }
        }
    }

    /// Runs one batch on `context`'s queue and stops it when the calling task
    /// is cancelled. `body` does not start for an already-cancelled caller,
    /// and its loops call `BatchCancellation.check()` before each row (each
    /// lookup chunk, for the legacy migration), so a cancellation that lands
    /// mid-batch throws at the next row instead of deriving the rest of the
    /// batch under the caller's lease and the cleanup-sensitive gate
    /// optimistic sends wait on. Rows the batch had already rewritten are
    /// still unsaved in `context`; the caller rolls them back with the thrown
    /// batch.
    private static func performBatch<Value>(
        in context: NSManagedObjectContext,
        _ body: @escaping (BatchCancellation) throws -> Value
    ) async throws -> Value {
        let cancellation = BatchCancellation()
        return try await withTaskCancellationHandler {
            try await context.perform {
                try cancellation.check()
                return try body(cancellation)
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    /// The next batch for `checkpoint`: a legacy-list migration first if the
    /// checkpoint still carries per-message deferred IDs, then a main-scan
    /// slice until the scan completes, then a slice of the deferred sweep
    /// after `retryCursor` (the caller's in-run retry cursor, never persisted,
    /// so every run re-checks the whole deferred list once).
    ///
    /// The derive half: reads the batch's rows and derives their previews,
    /// and writes nothing. It takes no gate, so an optimistic send or a draft
    /// save is never queued behind the HTML reads; the caller holds an
    /// account-work lease, which a sign-out waits for. `applyDerivation`, on
    /// a context of its own and inside the gate, is the other half. There is
    /// no one-step form: on one context the apply step's fetch by ID returns
    /// the objects the derive step registered, so its compare-and-set would
    /// compare a row with itself.
    func deriveNextBatch(
        in context: NSManagedObjectContext,
        checkpoint: Checkpoint,
        retryAfter retryCursor: RetryCursor?,
        limit: Int = 100
    ) async throws -> Derivation {
        if !checkpoint.legacyDeferredMessageIDs.isEmpty {
            return Derivation(
                phase: .legacyDeferredMigration,
                legacyDeferredMessageIDs: checkpoint.legacyDeferredMessageIDs
            )
        }
        if checkpoint.isMainScanComplete {
            return try await deriveDeferredRetryBatch(
                in: context,
                deferredConversations: checkpoint.deferredConversations,
                after: retryCursor,
                limit: limit
            )
        }
        return try await deriveMainScanBatch(
            in: context,
            after: checkpoint.afterMessageID,
            startingAt: checkpoint.resumeAtMessageID,
            limit: limit
        )
    }

    /// The apply half: run inside the cleanup-sensitive gate. It reads the
    /// pending sends again, defers their conversations, and writes a derived
    /// preview only where the row still holds the preview the derive step saw,
    /// so a fresher one ingest wrote meanwhile is kept. The caller saves
    /// `context` and persists the advanced checkpoint in the same hold.
    func applyDerivation(
        _ derivation: Derivation,
        in context: NSManagedObjectContext
    ) async throws -> Batch {
        switch derivation.phase {
        case .legacyDeferredMigration:
            return try await applyLegacyDeferredMigration(derivation, in: context)
        case .deferredRetry:
            return try await applyDeferredRetry(derivation, in: context)
        case .mainScan:
            return try await applyMainScan(derivation, in: context)
        }
    }

    /// Converts the per-message deferred list an earlier build persisted into
    /// deferred conversations, so the checkpoint stops carrying one ID per
    /// row. Each legacy row is located by ID and its current conversation is
    /// deferred, which over-covers (the whole conversation is retried, and
    /// re-deriving an already-current row changes nothing) but never drops a
    /// row that still needs deriving. Rows that no longer exist or no longer
    /// match the pass leave the list, exactly as the old per-row retry dropped
    /// them. A row with no conversation is dropped too: the legacy scan
    /// deferred only rows of a pending conversation, and with no conversation
    /// there is nothing a retry could find it by. It reads no HTML, so it runs
    /// whole in the apply step.
    private func applyLegacyDeferredMigration(
        _ derivation: Derivation,
        in context: NSManagedObjectContext
    ) async throws -> Batch {
        let ids = Array(Set(derivation.legacyDeferredMessageIDs)).sorted()
        let chunkSize = max(1, derivation.legacyLookupChunkSize)
        return try await Self.performBatch(in: context) { cancellation in
            var batch = Batch(phase: .legacyDeferredMigration)
            var seen = Set<UUID>()
            var chunkStart = ids.startIndex
            while chunkStart < ids.endIndex {
                try cancellation.check()
                let chunk = Array(ids[chunkStart..<min(chunkStart + chunkSize, ids.endIndex)])
                let request = Message.fetchRequest()
                request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                    Self.basePredicate(for: pass),
                    NSPredicate(format: "id IN %@", chunk as NSArray)
                ])
                request.relationshipKeyPathsForPrefetching = ["conversation"]
                for message in try context.fetch(request) {
                    guard let conversation = message.conversation,
                          seen.insert(conversation.id).inserted else { continue }
                    batch.deferredConversations.append(DeferredConversation(conversation))
                }
                chunkStart += chunk.count
            }
            return batch
        }
    }

    /// Re-derives the rows of deferred conversations that no longer have a
    /// pending `OutboundSendMutationRecord`. A still-pending conversation
    /// stays deferred without a fetch, let alone a disk read. The pending set
    /// is read again in the apply step, which the caller runs under the
    /// cleanup-sensitive gate, so a send that lands before it is seen there
    /// (its conversation stays deferred and its derived rows are dropped) and
    /// one that lands after waits for the batch to save.
    ///
    /// Deferral is per conversation, not per row, so the persisted list is
    /// bounded by the conversations that had a retained send when the scan
    /// reached them rather than by their row counts. The retry therefore
    /// re-derives the conversation's rows as they are now, which also covers
    /// rows that arrived after the scan (re-deriving a current row changes
    /// nothing). A deferred conversation can stop existing only after its
    /// record cleared, since both duplicate-merge passes skip pending
    /// conversations; a merge moves its rows into a survivor with the same
    /// participant hash, so a gone conversation is retried through every
    /// conversation with its recorded hash, unless one of those is pending,
    /// and only while they keep it: the contact unification pass gives an
    /// anchored conversation its new hash in place (architecture review
    /// 2026-11, contacts-person#3's near-miss), so a survivor anchored only
    /// through that recorded hash leaves it, the retry finds nothing there and
    /// drops the entry, and the rows the merge brought in keep their previous
    /// preview.
    /// Rows sync re-homes out of a deferred conversation get a freshly
    /// processed preview in that same save. The maintenance passes that move
    /// rows to a different hash (the participant-set split migration and the
    /// hash-correcting merge, `DataCleanupService+Migration`) would take them
    /// out of reach, and the main scan has already passed them, so those
    /// passes skip every conversation this sweep still has to visit
    /// (`DeferredRetryAnchors`) and move its rows only after it leaves the
    /// list; the split keeps its flag clear until then. Its hash is not
    /// skipped: the contact unification pass gives it its new hash in place,
    /// with the cost for a survivor given above.
    ///
    /// HONEST SCOPE: a blank-preview row that sync re-homes with no preview at
    /// all stays blank, which the bubble loader's compatibility path still
    /// renders. The per-row list this replaced followed it, at the cost of
    /// growing with every deferred row.
    ///
    /// `limit` bounds the rows this batch derives, not the conversations it
    /// examines: a retained failed or delivery-unknown send can defer a
    /// conversation indefinitely, and every sync completion re-runs this
    /// sweep, so a sweep that finds nothing to derive is a single short hold.
    func deriveDeferredRetryBatch(
        in context: NSManagedObjectContext,
        deferredConversations: [DeferredConversation],
        after retryCursor: RetryCursor?,
        limit: Int
    ) async throws -> Derivation {
        let remaining = deferredConversations
            .sorted { $0.sortKey < $1.sortKey }
            .filter { entry in
                guard let retryCursor else { return true }
                return entry.sortKey > retryCursor.conversationKey ||
                    (entry.sortKey == retryCursor.conversationKey && retryCursor.afterMessageID != nil)
            }
        guard let lastKey = remaining.last?.sortKey else {
            return Derivation(phase: .deferredRetry, didDrain: true, retryCursor: retryCursor)
        }
        let derivationLimit = max(1, limit)
        return try await Self.performBatch(in: context) { cancellation in
            let generation = try captureHTMLGeneration()
            // Read again by the apply step under the gate; read here so a
            // pending conversation's rows are not derived for nothing.
            let pendingConversationIDs = try Self.pendingConversationIDs(in: context)
            var derivation = Derivation(phase: .deferredRetry, retryCursor: retryCursor, lastRetryKey: lastKey)
            var derivedCount = 0
            for entry in remaining {
                guard derivedCount < derivationLimit else { break }
                try cancellation.check()
                let resumeAfter = retryCursor?.conversationKey == entry.sortKey ? retryCursor?.afterMessageID : nil
                let rowScope: NSPredicate
                switch try Self.retryScope(
                    for: entry,
                    pendingConversationIDs: pendingConversationIDs,
                    in: context
                ) {
                case .pending:
                    derivation.retryEntries.append(Derivation.RetryEntry(entry: entry, outcome: .pending))
                    continue
                case .gone:
                    derivation.retryEntries.append(Derivation.RetryEntry(entry: entry, outcome: .gone))
                    continue
                case .rows(let predicate):
                    rowScope = predicate
                }
                var predicates = [Self.basePredicate(for: pass), rowScope]
                if let resumeAfter {
                    predicates.append(NSPredicate(format: "id > %@", resumeAfter))
                }
                let budget = derivationLimit - derivedCount
                let request = Message.fetchRequest()
                request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
                request.sortDescriptors = [NSSortDescriptor(key: "id", ascending: true)]
                request.fetchLimit = budget
                request.fetchBatchSize = budget
                let messages = try context.fetch(request)
                var rows: [Derivation.Row] = []
                for message in messages {
                    try cancellation.check()
                    rows.append(try derivedRow(for: message, generation: generation))
                }
                derivedCount += messages.count
                derivation.retryEntries.append(Derivation.RetryEntry(
                    entry: entry,
                    outcome: .rows(rows, finished: messages.count < budget)
                ))
            }
            return derivation
        }
    }

    private func applyDeferredRetry(
        _ derivation: Derivation,
        in context: NSManagedObjectContext
    ) async throws -> Batch {
        guard let lastKey = derivation.lastRetryKey else {
            return Batch(phase: .deferredRetry, didDrain: true, retryCursor: derivation.retryCursor)
        }
        return try await Self.performBatch(in: context) { cancellation in
            let pendingConversationIDs = try Self.pendingConversationIDs(in: context)
            let messages = try Self.messagesByID(
                derivation.retryEntries.flatMap { examined -> [String] in
                    guard case .rows(let rows, _) = examined.outcome else { return [] }
                    return rows.map(\.messageID)
                },
                in: context
            )
            var batch = Batch(phase: .deferredRetry, retryCursor: derivation.retryCursor)
            for examined in derivation.retryEntries {
                try cancellation.check()
                let entry = examined.entry
                // Asked again under the gate: a send that landed after the
                // derive step read the pending sends defers the entry again,
                // and the rows derived for it are dropped.
                let scopeNow = try Self.retryScope(
                    for: entry,
                    pendingConversationIDs: pendingConversationIDs,
                    in: context
                )
                if case .pending = scopeNow {
                    batch.retryCursor = RetryCursor(conversationKey: entry.sortKey)
                    continue
                }
                switch examined.outcome {
                case .pending:
                    // Stays deferred; later conversations are still examined.
                    batch.retryCursor = RetryCursor(conversationKey: entry.sortKey)
                case .gone:
                    // A conversation with rows again since the derive step read
                    // none stays deferred, for the next run to derive.
                    if case .gone = scopeNow {
                        batch.retriedConversationIDs.append(entry.id)
                    }
                    batch.retryCursor = RetryCursor(conversationKey: entry.sortKey)
                case .rows(let rows, let finished):
                    var leftARowOfAPendingConversation = false
                    for row in rows {
                        guard let message = messages[row.messageID] else { continue }
                        // As in the main scan: a row now in a conversation a
                        // send anchors is not rewritten, and its entry stays
                        // deferred. Today only re-homes by sync reach this,
                        // which give the row a fresh preview of their own.
                        if let conversation = message.conversation,
                           pendingConversationIDs.contains(conversation.id) {
                            leftARowOfAPendingConversation = true
                            continue
                        }
                        Self.write(row, to: message, recordingChangeIn: &batch)
#if DEBUG
                        didApplyRow?(row.messageID)
#endif
                    }
                    if leftARowOfAPendingConversation {
                        // Passed for this run, still deferred.
                        batch.retryCursor = RetryCursor(conversationKey: entry.sortKey)
                    } else if finished {
                        batch.retriedConversationIDs.append(entry.id)
                        batch.retryCursor = RetryCursor(conversationKey: entry.sortKey)
                    } else {
                        // The budget ran out inside this conversation; the next
                        // batch resumes after the last row derived here.
                        batch.retryCursor = RetryCursor(
                            conversationKey: entry.sortKey,
                            afterMessageID: rows.last?.messageID
                        )
                    }
                }
            }
            batch.didDrain = batch.retryCursor == RetryCursor(conversationKey: lastKey)
            return batch
        }
    }

    /// One ID-ordered slice of the main scan, derived; see `deriveNextBatch`.
    func deriveMainScanBatch(
        in context: NSManagedObjectContext,
        after messageID: String?,
        startingAt firstMessageID: String?,
        limit: Int
    ) async throws -> Derivation {
        try await Self.performBatch(in: context) { cancellation in
            let generation = try captureHTMLGeneration()
            // Read again by the apply step under the gate; read here so a row
            // of a conversation already pending is not derived for nothing.
            let pendingConversationIDs = try Self.pendingConversationIDs(in: context)
            let request = Message.fetchRequest()
            var predicates = [Self.basePredicate(for: pass)]
            if let messageID {
                predicates.append(NSPredicate(format: "id > %@", messageID))
            }
            if let firstMessageID {
                predicates.append(NSPredicate(format: "id >= %@", firstMessageID))
            }
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
            request.sortDescriptors = [NSSortDescriptor(key: "id", ascending: true)]
            request.fetchLimit = max(1, limit)
            request.fetchBatchSize = max(1, limit)
            request.relationshipKeyPathsForPrefetching = ["conversation"]
            let messages = try context.fetch(request)
            var derivation = Derivation(phase: .mainScan, afterMessageID: messageID, didDrain: messages.isEmpty)
            for message in messages {
                try cancellation.check()
                if let conversation = message.conversation,
                   pendingConversationIDs.contains(conversation.id) {
                    derivation.rows.append(Derivation.Row(
                        messageID: message.id,
                        seenPreview: message.chatPreviewText,
                        derivedPreview: nil,
                        wasDeferred: true
                    ))
                    continue
                }
                derivation.rows.append(try derivedRow(for: message, generation: generation))
            }
            return derivation
        }
    }

    private func applyMainScan(
        _ derivation: Derivation,
        in context: NSManagedObjectContext
    ) async throws -> Batch {
        try await Self.performBatch(in: context) { cancellation in
            let pendingConversationIDs = try Self.pendingConversationIDs(in: context)
            let messages = try Self.messagesByID(derivation.rows.map(\.messageID), in: context)
            var batch = Batch(lastMessageID: derivation.afterMessageID, didDrain: derivation.didDrain)
            var deferredIDs = Set<UUID>()
            for row in derivation.rows {
                try cancellation.check()
                batch.lastMessageID = row.messageID
                // Deleted since the derive step read it: nothing to write.
                guard let message = messages[row.messageID] else { continue }
                if let conversation = message.conversation,
                   row.wasDeferred || pendingConversationIDs.contains(conversation.id) {
                    // Retained failed sends can live indefinitely. Remember the
                    // conversation for a targeted retry without starving later
                    // unrelated messages or rescanning past it. A row the derive
                    // step deferred stays deferred even if its send has cleared
                    // since: it was not derived.
                    if deferredIDs.insert(conversation.id).inserted {
                        batch.deferredConversations.append(DeferredConversation(conversation))
                    }
                    continue
                }
                Self.write(row, to: message, recordingChangeIn: &batch)
#if DEBUG
                didApplyRow?(row.messageID)
#endif
            }
            return batch
        }
    }

    private enum RetryScope {
        /// The conversation (or, once gone, a conversation sharing its hash)
        /// still has a pending send: leave the entry deferred.
        case pending
        /// Nothing left to find: the entry leaves the list.
        case gone
        /// The rows to re-derive.
        case rows(NSPredicate)
    }

    private static func retryScope(
        for entry: DeferredConversation,
        pendingConversationIDs: Set<UUID>,
        in context: NSManagedObjectContext
    ) throws -> RetryScope {
        // A record can outlive its conversation, so pending is checked first.
        guard !pendingConversationIDs.contains(entry.id) else { return .pending }
        // The rows are asked for by the conversation's objectID, not by
        // `conversation.id`: that form joins every message to its
        // conversation, and without SQLite statistics it reads the whole
        // message table (`docs/scalability-review.md`,
        // `chat-transcript-uuid-join-offset-paging`).
        let existing = NSFetchRequest<NSManagedObjectID>(entityName: "Conversation")
        existing.predicate = NSPredicate(format: "id == %@", entry.id as CVarArg)
        existing.resultType = .managedObjectIDResultType
        existing.fetchLimit = 1
        if let conversationObjectID = try context.fetch(existing).first {
            return .rows(NSPredicate(format: "conversation == %@", conversationObjectID))
        }
        guard let participantHash = entry.participantHash else { return .gone }
        let survivors = NSFetchRequest<NSDictionary>(entityName: "Conversation")
        survivors.resultType = .dictionaryResultType
        survivors.propertiesToFetch = ["id"]
        survivors.predicate = NSPredicate(format: "participantHash == %@", participantHash)
        let survivorIDs = try context.fetch(survivors).compactMap { $0["id"] as? UUID }
        guard !survivorIDs.isEmpty else { return .gone }
        guard pendingConversationIDs.isDisjoint(with: survivorIDs) else { return .pending }
        return .rows(NSPredicate(format: "conversation.participantHash == %@", participantHash))
    }

    private static func pendingConversationIDs(in context: NSManagedObjectContext) throws -> Set<UUID> {
        Set(
            try context.fetch(OutboundSendMutationRecord.fetchRequest())
                .compactMap(\.conversationId)
        )
    }

    /// The HTML boundary's generation for one batch. A closed boundary refuses
    /// the batch: every read would answer nil, which is not a row with no
    /// local HTML.
    private func captureHTMLGeneration() throws -> HTMLContentAccountGeneration {
        guard let generation = htmlContentHandler.captureAccountGeneration() else {
            throw RepairError.htmlStorageClosed
        }
        return generation
    }

    /// Derives `message`'s preview, reading its HTML under `generation`. Throws
    /// once the boundary has closed or moved on since the batch began, so the
    /// batch advances nothing (architecture review 2026-11,
    /// startup-lifecycle#5): until 2026-11-29 a closed boundary answered every
    /// read with nil, the rows kept their old previews, and the checkpoint
    /// advanced past them as derived, so the pass could latch complete having
    /// derived nothing. The verdict backfill has the same fence.
    private func derivedRow(
        for message: Message,
        generation: HTMLContentAccountGeneration
    ) throws -> Derivation.Row {
        let seenPreview = message.chatPreviewText
        let seenCleanedSnippet = message.cleanedSnippet
        guard rowQuarantine?.isQuarantined(message.id) != true else {
            return Derivation.Row(
                messageID: message.id, seenPreview: seenPreview, derivedPreview: nil, wasDeferred: false,
                seenCleanedSnippet: seenCleanedSnippet
            )
        }
        rowQuarantine?.beginRow(message.id)
        let derived = derivedText(for: message, generation: generation)
        rowQuarantine?.endRow()
        guard htmlContentHandler.isAccountGenerationCurrent(generation) else {
            throw RepairError.htmlStorageClosed
        }
#if DEBUG
        didDeriveRow?(message.id)
#endif
        // Missing files and empty derivations preserve the existing
        // preview and snippet; a later source recovery re-enters the ingest path.
        func changed(_ value: String?, from seen: String?) -> String? {
            guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  value != seen else { return nil }
            return value
        }
        return Derivation.Row(
            messageID: message.id,
            seenPreview: seenPreview,
            derivedPreview: changed(derived.preview, from: seenPreview),
            wasDeferred: false,
            seenCleanedSnippet: seenCleanedSnippet,
            derivedCleanedSnippet: changed(derived.cleanedSnippet, from: seenCleanedSnippet)
        )
    }

    /// Compare-and-set: writes `row`'s derived preview only where the row still
    /// holds the preview the derive step saw, and its derived snippet only where
    /// the row still holds that snippet, each on its own. A conversation whose
    /// list line was this row's text is noted for a rollup (`ListLine`).
    private static func write(
        _ row: Derivation.Row,
        to message: Message,
        recordingChangeIn batch: inout Batch
    ) {
        let writesPreview = row.derivedPreview != nil && message.chatPreviewText == row.seenPreview
        let writesSnippet = row.derivedCleanedSnippet != nil && message.cleanedSnippet == row.seenCleanedSnippet
        guard writesPreview || writesSnippet else { return }
        let listLine = ListLine(before: message)
        if writesPreview { message.chatPreviewText = row.derivedPreview }
        if writesSnippet { message.cleanedSnippet = row.derivedCleanedSnippet }
        batch.changedMessageIDs.insert(message.id)
        if let conversationID = listLine?.conversationToRollUp(after: message) {
            batch.listLineConversationIDs.insert(conversationID)
        }
    }

    /// A conversation's list line (`Conversation.snippet`) is the newest visible message's
    /// `conversationPreviewText` whose text is not blank (`ConversationRollupSnapshot`), set
    /// by the rollups sync runs on messages it writes. A row the repair rewrites is not one
    /// of those, so its conversation went on showing the old text, the list preferring
    /// `cleanedSnippet`, until another message arrived (debug package 2026-12-18: a signature
    /// the cleanup now removes stayed in the list). A conversation whose line is still the
    /// text the row gave it before the write, where the row is visible and its text changed,
    /// is rolled up by the coordinator in the conversation's turn and saved with the batch
    /// (`ConversationLaunchRepairCoordinator.saveChatPreviewBatch`). A line a send or a sync
    /// wrote is another row's and is left alone. Either pass notes one: a blank preview the
    /// backfill fills can change a row's list text too (`Message.conversationPreviewText`
    /// falls back to it). Until the code review of PR 758 the apply step set the line itself
    /// inside the cleanup-sensitive hold, which shares no key with a conversation's turn: a
    /// sync rollup of a newer message saved between its read and its save was overwritten
    /// with the older row's text.
    private struct ListLine {
        let conversationID: NSManagedObjectID
        let previousLine: String

        /// Nil where the conversation's line cannot be this row's: no conversation, a
        /// blank line, or a row in Drafts, Spam or Trash. Read before the write.
        init?(before message: Message) {
            guard let conversation = message.conversation, !conversation.isDeleted,
                  let line = MessagePreviewText.nonEmpty(conversation.snippet),
                  message.systemLabelIDs.isDisjoint(with: MessagePersister.excludedMailboxLabelIDs),
                  message.conversationPreviewText == line else { return nil }
            conversationID = conversation.objectID
            previousLine = line
        }

        /// The conversation to roll up, where the row's text has changed and is not blank.
        func conversationToRollUp(after message: Message) -> NSManagedObjectID? {
            guard let line = MessagePreviewText.nonEmpty(message.conversationPreviewText),
                  line != previousLine else { return nil }
            return conversationID
        }
    }

    /// The rows `messageIDs` name, by ID, with their conversations. A row
    /// deleted since the derive step read it is absent.
    private static func messagesByID(
        _ messageIDs: [String],
        in context: NSManagedObjectContext
    ) throws -> [String: Message] {
        guard !messageIDs.isEmpty else { return [:] }
        let request = Message.fetchRequest()
        request.predicate = NSPredicate(format: "id IN %@", messageIDs as NSArray)
        request.relationshipKeyPathsForPrefetching = ["conversation"]
        return Dictionary(
            try context.fetch(request).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    private static func basePredicate(for pass: Pass) -> NSPredicate {
        switch pass {
        case .receivedHTMLRederivation:
            return NSPredicate(format: "isFromMe == NO")
        case .blankPreviewBackfill:
            // Whitespace-only counts as blank, matching the loader's `nonEmptyText`.
            return NSPredicate(
                format: "chatPreviewText == nil OR chatPreviewText == '' OR chatPreviewText MATCHES %@",
                #"^\s+$"#
            )
        }
    }

    /// What a pass derives for one row; nil fields keep the row's own.
    private struct DerivedText {
        var preview: String?
        var cleanedSnippet: String?
    }

    /// The re-derivation reads the row's HTML once for both its preview and its
    /// snippet, each by ingest's own derivation, so a cleanup fix reaches the
    /// bubble and the list line of a row ingested before it. The blank backfill
    /// fills the preview alone.
    private func derivedText(
        for message: Message,
        generation: HTMLContentAccountGeneration
    ) -> DerivedText {
        switch pass {
        case .receivedHTMLRederivation:
            let html = htmlContentHandler.loadHTML(for: message.id, expectedGeneration: generation) ??
                message.bodyStorageURI.flatMap(StorageURIResolver.resolve)
                    .flatMap { htmlContentHandler.loadHTML(from: $0, expectedGeneration: generation) }
            guard let html else { return DerivedText() }
            // The row's own sender, which is the header's that ingest derived with.
            let sender = message.signatureSender
            return DerivedText(
                preview: MessageProcessor.deriveHTMLChatPreview(from: html, sender: sender),
                cleanedSnippet: MessageProcessor.deriveHTMLCleanedSnippet(from: html, sender: sender)
            )
        case .blankPreviewBackfill:
            return DerivedText(preview: Self.backfilledPreview(
                messageId: message.id,
                isFromMe: message.isFromMe,
                subject: message.subject,
                senderEmail: message.senderEmail,
                sender: message.signatureSender,
                bodyStorageURI: message.bodyStorageURI,
                bodyText: message.bodyText,
                handler: htmlContentHandler,
                expectedAccountGeneration: generation
            ))
        }
    }

    /// The text `MessageBubbleLoader.loadContent` shows for a blank-preview row,
    /// or nil when storing a preview would change that bubble. Built from the
    /// loader's own shared steps so the two cannot drift.
    ///
    /// - Parameter sender: the row's sender for those steps' signature
    ///   decisions (`Message.signatureSender`, `.unknown` for an own row), the
    ///   value the loader's request carries for the same row. `senderEmail`
    ///   beside it is the stored address as written, for the trusted-sender
    ///   test alone.
    static func backfilledPreview(
        messageId: String,
        isFromMe: Bool,
        subject: String?,
        senderEmail: String?,
        sender: SignatureSender,
        bodyStorageURI: String?,
        bodyText: String?,
        handler: HTMLContentHandler,
        expectedAccountGeneration: HTMLContentAccountGeneration? = nil
    ) -> String? {
        // A blank preview makes forwarded bubbles parse their lead-in from the
        // body; a stored preview would replace that lead-in.
        guard !MessagePreviewText.isForwardedSubject(subject) else { return nil }
        let stored = MessageBubbleContentSource.processMessage(
            messageId: messageId,
            bodyStorageURI: bodyStorageURI,
            handler: handler,
            expectedAccountGeneration: expectedAccountGeneration,
            sender: sender
        )
        let storedHTMLText = stored.plainText
        guard isFromMe else {
            // Received rows stay with the loader whenever it could still
            // replace this text with HTML recovered over the network: with no
            // local text at all, for trusted transactional senders, and when
            // the body reads like a newsletter's HTML-only fallback. Mirrors
            // the recovery conditions in `loadCompatibilityContent`.
            guard let storedHTMLText,
                  !MessageDisplayPolicy.isTrustedTransactionalSender(senderEmail) else {
                return nil
            }
            // The loader's check also falls back to `snippet`, but only when
            // there is no local text at all — which the guard above already
            // returned to the loader.
            let recoversNewsletterFallback = !stored.hasRichContent &&
                NewsletterFallbackText.looksLikeFallbackText(bodyText ?? storedHTMLText)
            return recoversNewsletterFallback ? nil : storedHTMLText
        }
        // Outgoing rows never recover over the network, so this is fully
        // local: stored HTML text, else the body-text fallback, unless the
        // legacy outgoing body is richer. The richer-body comparison stays
        // here even though the bubble loader no longer runs it: a device
        // upgrading straight from a pre-backfill build still needs this pass
        // to migrate those rows, and nothing else can recover the fuller
        // authored text afterwards.
        let loadedText = storedHTMLText ?? bodyText.flatMap {
            MessageBubbleContentSource.bodyTextFallback(from: $0, sender: sender).mainText
        }
        return LegacyOutgoingBodyTextFallback.preferredBodyText(fromBody: bodyText, over: loadedText) ?? loadedText
    }
}
