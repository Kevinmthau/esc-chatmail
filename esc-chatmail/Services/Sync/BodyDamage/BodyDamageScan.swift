import CoreData

/// Finds stored received messages whose body shows a wrong charset decode (`BodyDamage`), a
/// slice at a time, for the repair queue (architecture review 2026-11, gap-mime-decoding-i18n#5).
/// It reads and writes nothing in the store: the caller owns the lease, the queue and the
/// cursor (`ConversationLaunchRepairCoordinator.scanForDamagedBodies`).
///
/// Received mail only: a send's body is the app's own text, never decoded from a charset.
struct BodyDamageScan {
    /// Latched when the scan has walked every received row once for the current decoders
    /// (`BodyDamage.decoderVersion`): a new version scans again. In the launch passes'
    /// migration flags; `BodyDamageRepairQueue.forget(in:)` removes it with the queue.
    static let migrationKey = "bodyDamageScan.d\(BodyDamage.decoderVersion)"
    /// Where an unfinished scan resumes (`Cursor.encoded`), beside `migrationKey`.
    static let cursorKey = migrationKey + ".cursor"

    /// Where the scan is: the last row a batch examined, newest date first and, among equal
    /// dates, highest ID first, as `RichContentVerdictBackfill.Cursor` walks.
    struct Cursor: Codable, Sendable, Equatable {
        /// `internalDate.timeIntervalSinceReferenceDate`, the number Core Data stores.
        var internalDate: TimeInterval
        var messageID: String

        init(internalDate: Date, messageID: String) {
            self.internalDate = internalDate.timeIntervalSinceReferenceDate
            self.messageID = messageID
        }

        var date: Date { Date(timeIntervalSinceReferenceDate: internalDate) }

        var encoded: String? {
            (try? JSONEncoder().encode(self)).flatMap { String(data: $0, encoding: .utf8) }
        }

        /// Nil for nil or anything that is not an encoded cursor, which starts the scan from
        /// the newest row again.
        static func decode(_ string: String?) -> Cursor? {
            guard let data = string?.data(using: .utf8) else { return nil }
            return try? JSONDecoder().decode(Cursor.self, from: data)
        }
    }

    struct Batch: Sendable, Equatable {
        /// The scan cursor after this batch: the last row examined so far.
        var cursor: Cursor?
        var examinedCount = 0
        /// The damaged rows of this slice, newest first.
        var damagedMessageIDs: [String] = []
        /// No received rows remain after the cursor.
        var didDrain = false
    }

    /// Examines up to `limit` received rows after `cursor`. Two reads: the slice's IDs and dates
    /// alone, by the date index, then which of those IDs hold a mark, so the bodies read are the
    /// slice's. A read that fails throws; a coordinator with no store attached throws too
    /// (`CoreDataStack.requireAttachedStore`), because its empty answer would drain the scan and
    /// latch it over a mailbox it never read.
    static func prepareBatch(
        in context: NSManagedObjectContext,
        after cursor: Cursor?,
        limit: Int
    ) async throws -> Batch {
        let limit = max(1, limit)
        try Task.checkCancellation()
        return try await context.perform {
            try CoreDataStack.requireAttachedStore(in: context)

            let page = NSFetchRequest<NSDictionary>(entityName: "Message")
            page.resultType = .dictionaryResultType
            page.propertiesToFetch = ["id", "internalDate"]
            var terms = [NSPredicate(format: "isFromMe == NO")]
            if let cursor {
                // The keyset the verdict backfill writes (`RichContentVerdictBackfill`):
                // the date bound first, so SQLite searches the date index below the
                // cursor, then the tie-break among equal dates, compared as the sort
                // compares (BINARY on SQLite).
                let date = cursor.date as NSDate
                terms.append(NSPredicate(format: "internalDate <= %@", date))
                terms.append(NSPredicate(format: "internalDate < %@ OR id < %@", date, cursor.messageID))
            }
            page.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: terms)
            page.sortDescriptors = [
                NSSortDescriptor(key: "internalDate", ascending: false),
                NSSortDescriptor(key: "id", ascending: false)
            ]
            page.fetchLimit = limit
            let rows = try context.fetch(page)

            var batch = Batch()
            batch.examinedCount = rows.count
            batch.didDrain = rows.count < limit
            let ordered: [(id: String, date: Date)] = rows.compactMap { row in
                guard let id = row["id"] as? String, let date = row["internalDate"] as? Date else { return nil }
                return (id, date)
            }
            guard let last = ordered.last else {
                batch.cursor = cursor
                batch.didDrain = true
                return batch
            }
            batch.cursor = Cursor(internalDate: last.date, messageID: last.id)

            let damaged = NSFetchRequest<NSDictionary>(entityName: "Message")
            damaged.resultType = .dictionaryResultType
            damaged.propertiesToFetch = ["id"]
            damaged.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                NSPredicate(format: "id IN %@", ordered.map(\.id)),
                BodyDamage.storePredicate
            ])
            let damagedIDs = Set(try context.fetch(damaged).compactMap { $0["id"] as? String })
            batch.damagedMessageIDs = ordered.map(\.id).filter(damagedIDs.contains)
            return batch
        }
    }
}
