import CoreData
import Foundation

/// Stamps `Message.richContentVerdict` on received rows that hold no verdict under the
/// current epoch: rows persisted before verdicts were stored, and every row after an epoch
/// bump. New and re-synced rows are stamped by `MessagePersister` in the save that writes
/// them, so this only has to walk what was already there. The caller owns the account lease,
/// the save, and the durable cursor (`ConversationLaunchRepairCoordinator`).
///
/// An optimisation, not the source of truth: a row this has not reached reads as unknown,
/// which renders the loading pill exactly as before verdicts existed, and a bubble load
/// re-stamps any row it finds unknown or stale (`MessageBubbleLoader.loadContent`).
///
/// Deliberately its own type rather than a `ChatPreviewRepair.Pass`. That machinery defers
/// conversations with a pending `OutboundSendMutationRecord` and runs under the
/// cleanup-sensitive gate, both of which exist for rewriting `chatPreviewText` (an optimistic
/// row's preview is copied onto its sync echo) and for the deferred list the split and merge
/// passes read. This writes one attribute on received rows found by ID, which no send
/// touches, so it needs neither, and taking the gate would make an optimistic send wait on a
/// mailbox-wide scan.
struct RichContentVerdictBackfill {
    /// Where the scan is: the last row a batch examined. The scan walks newest date first,
    /// and among equal dates highest ID first, so the next batch starts after
    /// (`internalDate`, `messageID`) in that order. Until 2026-11-29 the cursor was the
    /// lowest ID examined and the scan walked by ID alone; with the recency window that
    /// cost the batch draining the window a walk of every older row's ID (`SEARCH ...
    /// Z_Message_UNIQUE_id (ZID<?)`, about 110k rows at S2), where a range of the date
    /// index reads the window's rows alone (`ScaleQueryPlanTests`).
    struct Cursor: Codable, Sendable, Equatable {
        /// `internalDate.timeIntervalSinceReferenceDate`, the number Core Data stores, so
        /// the bound compares equal to the row it was read from: seconds since 1970
        /// round-trip a hair off.
        var internalDate: TimeInterval
        var messageID: String

        init(internalDate: Date, messageID: String) {
            self.internalDate = internalDate.timeIntervalSinceReferenceDate
            self.messageID = messageID
        }

        var date: Date {
            Date(timeIntervalSinceReferenceDate: internalDate)
        }

        var encoded: String? {
            (try? JSONEncoder().encode(self)).flatMap { String(data: $0, encoding: .utf8) }
        }

        /// Nil for nil or anything that is not an encoded cursor, which starts the scan
        /// from the newest row again: a cursor is a position to skip to, never a record
        /// of work done.
        static func decode(_ string: String?) -> Cursor? {
            guard let data = string?.data(using: .utf8) else { return nil }
            return try? JSONDecoder().decode(Cursor.self, from: data)
        }
    }

    struct Batch: Sendable, Equatable {
        /// The scan cursor after this batch: the last row examined so far.
        var cursor: Cursor?
        /// The rows this batch read, stamped or not.
        var examinedCount = 0
        var stampedCount = 0
        /// No received rows inside the window remain after the cursor.
        var didDrain = false

        /// The cursor's message ID.
        var lastMessageID: String? {
            cursor?.messageID
        }
    }

    enum BackfillError: Error {
        /// HTML storage refused the reads (account boundary closed or replaced), so no row's
        /// verdict could be established. The batch must not advance the cursor.
        case htmlStorageClosed
    }

    /// How far back the pass stamps, by `Message.internalDate`, measured back from the
    /// earlier of the device's clock and the newest received row's date (architecture review
    /// 2026-11, content-pipeline-cpu#3; 90 days decided 2026-11-29). After an epoch bump
    /// every stored verdict reads as unknown, and stamping only recent mail eagerly spares
    /// a walk of every received body in the mailbox. An older row stays unknown, which is
    /// never a guess, until a bubble load stamps it (`MessageBubbleLoader`). The attribute
    /// is required; a NULL one would compare false in SQLite and count as older. The pass
    /// latches its flag when the window drains. The preview pass has no window: a bubble
    /// shows a stored preview as it is, so an old row would keep a stale one.
    static let recencyWindow: TimeInterval = 90 * 24 * 60 * 60

    let htmlContentHandler: HTMLContentHandler
    /// The launch pass's poison-row guard. A quarantined row keeps its unknown
    /// verdict and the cursor moves past it; nil classifies every row.
    var rowQuarantine: LaunchPassRowQuarantine?
    /// The clock the window is measured back from.
    var now: @Sendable () -> Date = { Date() }

    /// The newest received row's `internalDate`: one row, newest first, which SQLite reads
    /// off the index on it (`ScaleQueryPlanTests`). Call on `context`'s queue.
    static func newestReceivedDate(in context: NSManagedObjectContext) throws -> Date? {
        let request = NSFetchRequest<NSDictionary>(entityName: "Message")
        request.resultType = .dictionaryResultType
        request.propertiesToFetch = ["internalDate"]
        request.predicate = NSPredicate(format: "isFromMe == NO")
        request.sortDescriptors = [NSSortDescriptor(key: "internalDate", ascending: false)]
        request.fetchLimit = 1
        return try context.fetch(request).first?["internalDate"] as? Date
    }

    /// Stamps one slice of received rows after `cursor`, newest first by date and, among
    /// equal dates, by ID, so the chats people open are stamped first. Only rows inside
    /// `recencyWindow` are read, through the index on `internalDate`.
    ///
    /// Rows already stamped under the current epoch are skipped without a read. A row whose
    /// HTML file exists but cannot be read stays unknown and is passed; a bubble load
    /// re-stamps it when it is next shown.
    func prepareBatch(
        in context: NSManagedObjectContext,
        after cursor: Cursor?,
        limit: Int
    ) async throws -> Batch {
        let limit = max(1, limit)
        // Checked here, on the calling task. Inside `context.perform` there is no current
        // task (the block runs on the context's queue), so `Task.checkCancellation()` there
        // never throws: a batch that has started runs to its end, and the caller's own
        // cancellation check after it discards the result. The batch size, not a per-row
        // check, is what bounds how long the caller's lease is held.
        try Task.checkCancellation()
        let now = self.now()
        return try await context.perform {
            guard let generation = htmlContentHandler.captureAccountGeneration() else {
                throw BackfillError.htmlStorageClosed
            }
            // Measured back from the earlier of the device's clock and the newest received
            // row's date, which is Gmail's, so the server's clock. With the device's clock
            // alone, one set 90 or more days ahead put the cutoff after every row: the first
            // batch found nothing, drained, and latched a pass that had stamped nothing. A
            // clock set back widens the window, which reads more rows and skips none.
            let reference = try Self.newestReceivedDate(in: context).map { min($0, now) } ?? now
            let cutoff = reference.addingTimeInterval(-Self.recencyWindow)

            let request = Message.fetchRequest()
            var predicates = [
                NSPredicate(format: "isFromMe == NO"),
                NSPredicate(format: "internalDate >= %@", cutoff as NSDate)
            ]
            if let cursor {
                // A keyset after the cursor in the sort's order. The first term is part of
                // it: the `OR` alone admits every row with a lower ID, newer dates included,
                // which a batch would read again. It also bounds the date range from above,
                // so SQLite searches the index between the two dates. The ID tie-break
                // compares as the sort does: both are a plain
                // comparison of the stored strings (BINARY on SQLite), never a localized
                // one, or rows of one date would be skipped or read twice at a batch's
                // edge (`RichContentVerdictBackfillTests`, on a SQLite store).
                let date = cursor.date as NSDate
                predicates.append(NSPredicate(format: "internalDate <= %@", date))
                predicates.append(NSPredicate(format: "internalDate < %@ OR id < %@", date, cursor.messageID))
            }
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
            request.sortDescriptors = [
                NSSortDescriptor(key: "internalDate", ascending: false),
                NSSortDescriptor(key: "id", ascending: false)
            ]
            request.fetchLimit = limit
            request.returnsObjectsAsFaults = false
            let messages = try context.fetch(request)

            var batch = Batch(cursor: cursor, examinedCount: messages.count, didDrain: messages.count < limit)
            for message in messages {
                if message.storedRichContentVerdict == .unknown,
                   rowQuarantine?.isQuarantined(message.id) != true {
                    rowQuarantine?.beginRow(message.id)
                    let verdict = autoreleasepool {
                        RichContentVerdictResolver.verdict(
                            for: message.richContentVerdictInputs,
                            handler: htmlContentHandler,
                            expectedAccountGeneration: generation
                        )
                    }
                    rowQuarantine?.endRow()
                    if verdict == .unknown {
                        guard htmlContentHandler.isAccountGenerationCurrent(generation) else {
                            throw BackfillError.htmlStorageClosed
                        }
                    } else {
                        message.storedRichContentVerdict = verdict
                        batch.stampedCount += 1
                    }
                }
                batch.cursor = Cursor(internalDate: message.internalDate, messageID: message.id)
            }
            return batch
        }
    }
}
