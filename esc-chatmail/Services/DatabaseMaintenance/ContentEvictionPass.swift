import CoreData
import Foundation

/// Removes the files of mail not opened for 90 days, the step of the 6-hour store maintenance
/// that runs after the history purge (`DataCleanupService.storeHygieneSteps`, job
/// `.contentEviction`; scalability review step 12). What it may remove is
/// `ContentEvictionPolicy`'s, and what it leaves alone whatever its age is
/// `ContentEvictionExclusions`'.
///
/// It runs inside the store maintenance's exclusive `.maintenance` run, so no sync writes the
/// store beside it, and an account transition's quiescence cancels the run's task and waits for
/// it to end before any cleanup: the pass stops at its next chunk, and nothing it does can land
/// after the sign-out's store reset or in the next account's store. It takes no lease and no
/// cleanup-sensitive gate: it changes no conversation and nothing a send or a draft anchors to,
/// only `Message.bodyEvicted`, `Attachment.originalEvicted` and the files they describe.
///
/// Two passes, attachment originals first (most of the bytes) and then bodies, oldest mail first,
/// each in chunks of `ContentEvictionPolicy.chunkSize` and for at most
/// `ContentEvictionPolicy.passDurationBudget` a run, so a large first backlog clears over several
/// runs and neither pass starves the other; each resumes where the last run stopped
/// (`ContentEvictionCursor`). Each chunk, in order:
/// 1. the candidates and the exclusions, read inside the context's `perform` behind
///    `CoreDataStack.requireAttachedStore` (a coordinator with no store answers a fetch with
///    `[]`);
/// 2. the decision time, then a re-check of the candidates against the store by ID with the age
///    rule: `lastViewedAt`'s writer takes the non-exclusive lease, which runs beside this run, so
///    a stamp can land after the fetch, and one that lands before the re-check keeps its files;
/// 3. the unlinks, under the HTML boundary's lock (`HTMLContentHandler.evictBodies`) or in one
///    turn of `AttachmentCacheActor` (`evictOriginals`), each checking its account generation and
///    leaving a file written after the decision time;
/// 4. the markers, set in a save of this context (never a batch update, whose change would reach
///    no context and leave a stale `false` copy that hides the marker from the three sites that
///    clear it), for the rows whose files are gone.
///
/// Files go before markers on purpose. A file gone with no marker is a state the app already
/// reads as "fetch it again" (architecture review 2026-11, attachments-storage-disk#4: a body's
/// classifier answers undetermined and its stored preview and verdict stand; an original's view
/// asks `needsRedownload`), so a kill or a failed save between the two costs a refetch, never
/// content, and the next run marks the row. A marker before its unlink would leave a file the
/// pass never looks at again.
///
/// Fails closed: a read that throws, an exclusion that cannot be read, a store not attached, a
/// generation that is no longer current and Gmail's time not known all stop the step with nothing
/// more removed (`.stopped`, which leaves its cadence due).
struct ContentEvictionPass: Sendable {
    /// How one of the two passes ended this run.
    enum PassOutcome: Equatable, Sendable {
        /// Nothing left that it may remove.
        case exhausted
        /// Its time ran out with candidates left.
        case budgetSpent
        /// Cancelled, or a read, a check or a save failed.
        case stopped
    }

    /// What a run did, for its log line and its tests.
    struct Report: Equatable, Sendable {
        var evictedOriginals = 0
        var evictedBodies = 0
    }

    let htmlContentHandler: HTMLContentHandler
    let attachmentFiles: AttachmentCacheActor
    /// Gmail's time with the device's (`GmailTime`), or nil while no response from Gmail has
    /// been recorded in this process. With the device's clock set ahead by more than
    /// `ServerClockEstimate.maximumPlausibleSkew` none ever is, and the device's time alone
    /// would be the clock that is ahead: so no estimate, no eviction.
    let knownNow: @Sendable () -> GmailTime?
    let graceAnchor: ContentEvictionGraceAnchor
    let cursor: ContentEvictionCursor
    let onScreen: @Sendable () async -> ContentEvictionExclusions.OnScreen
    let passDurationBudget: Duration
    let chunkSize: Int
    /// Called once a chunk's candidates are read and its decision time taken, before the
    /// re-check: a test writes a stamp or a file there.
    let afterDecision: @Sendable () async -> Void

    init(
        htmlContentHandler: HTMLContentHandler = .shared,
        attachmentFiles: AttachmentCacheActor = .shared,
        knownNow: @escaping @Sendable () -> GmailTime? = ContentEvictionPass.gmailTimeIfKnown,
        defaults: UserDefaults = .standard,
        onScreen: @escaping @Sendable () async -> ContentEvictionExclusions.OnScreen = ContentEvictionPass.readOnScreen,
        passDurationBudget: Duration = ContentEvictionPolicy.passDurationBudget,
        chunkSize: Int = ContentEvictionPolicy.chunkSize,
        afterDecision: @escaping @Sendable () async -> Void = {}
    ) {
        self.htmlContentHandler = htmlContentHandler
        self.attachmentFiles = attachmentFiles
        self.knownNow = knownNow
        self.graceAnchor = ContentEvictionGraceAnchor(defaults: defaults)
        self.cursor = ContentEvictionCursor(defaults: defaults)
        self.onScreen = onScreen
        self.passDurationBudget = passDurationBudget
        self.chunkSize = max(1, chunkSize)
        self.afterDecision = afterDecision
    }

    /// The pass the app runs: nil under unit tests, where the shared Messages directory and the
    /// shared defaults are the test host's container (on the Mac the installed app's), so a
    /// test runs a pass it builds itself.
    static let app: ContentEvictionPass? = RuntimeEnvironment.isRunningUnitTests ? nil : ContentEvictionPass()

    /// A function and not a default-argument closure literal: in that position Swift skips the
    /// isolation check, so the main-actor read would hop with no `await` to show it (CLAUDE.md,
    /// Traps).
    @Sendable static func readOnScreen() async -> ContentEvictionExclusions.OnScreen {
        await ContentEvictionExclusions.OnScreen.current()
    }

    /// The two readings of one moment the pass needs. `conservative` is the earlier of the
    /// device's time and Gmail's estimated time (`ServerTimeSource.conservativeNow()`): the
    /// grace and the cutoff are measured against it, so a clock that is ahead cannot make mail
    /// older or the grace shorter. `latest` is the later of the two
    /// (`MessageLastViewedStampClock.stampDate`, the writer's rule) and is only ever written,
    /// as the grace anchor: an anchor stamped with the earlier clock started the grace early
    /// whenever the device's clock was behind at the first run (25 days behind, inside the
    /// estimate's plausibility, and once the clock was put right the grace ended 65 days after
    /// that run, leaving mail with no stamp to go on its age alone).
    struct GmailTime: Equatable, Sendable {
        let conservative: Date
        let latest: Date
    }

    static let gmailTimeIfKnown: @Sendable () -> GmailTime? = {
        gmailTime(estimate: .shared, deviceNow: Date())
    }

    /// `GmailTime` from `estimate` and one reading of the device's clock, or nil while the
    /// estimate has recorded no Gmail time. Internal for its test: a swap of the two readings
    /// would measure the cutoff and the grace from the later clock, which with the device's
    /// clock 25 days ahead evicts mail 25 days early.
    static func gmailTime(estimate: ServerClockEstimate, deviceNow: Date) -> GmailTime? {
        guard let server = estimate.estimatedServerNow else { return nil }
        return GmailTime(
            // `ServerClockEstimate.conservativeNow()`'s rule, on the device reading `latest` uses.
            conservative: min(deviceNow, server),
            latest: MessageLastViewedStampClock.stampDate(device: deviceNow, estimatedServer: server)
        )
    }

    // MARK: - Run

    /// The step's run, in `context`, the store maintenance run's own background context.
    func run(in context: NSManagedObjectContext) async -> StoreHygieneStep.Result {
        await runReporting(in: context).result
    }

    func runReporting(in context: NSManagedObjectContext) async -> (result: StoreHygieneStep.Result, report: Report) {
        var report = Report()
        guard let time = knownNow() else {
            Log.info("Content eviction waits: Gmail's time is not known in this process", category: .coreData)
            return (.stopped, report)
        }
        let now = time.conservative
        let anchor = graceAnchor.anchor(recordingIfAbsent: time.latest)
        guard ContentEvictionGraceAnchor.graceHasEnded(anchor: anchor, now: now) else {
            Log.debug("Content eviction is in its grace period; nothing removed", category: .coreData)
            return (.done, report)
        }
        guard let htmlGeneration = htmlContentHandler.captureAccountGeneration(),
              let attachmentGeneration = await attachmentFiles.captureAccountGeneration() else {
            Log.info("Content eviction skipped: account work is closed", category: .coreData)
            return (.stopped, report)
        }
        let cutoff = ContentEvictionPolicy.cutoff(now: now)

        let originals = await evictOriginals(
            in: context,
            cutoff: cutoff,
            now: now,
            generation: attachmentGeneration,
            report: &report
        )
        guard originals != .stopped, !Task.isCancelled else {
            logRun(report, result: .stopped)
            return (.stopped, report)
        }
        let bodies = await evictBodies(
            in: context,
            cutoff: cutoff,
            now: now,
            generation: htmlGeneration,
            report: &report
        )
        let result: StoreHygieneStep.Result
        switch (originals, bodies) {
        case (_, .stopped):
            result = .stopped
        case (.exhausted, .exhausted):
            result = .done
        default:
            result = .moreToDo
        }
        logRun(report, result: result)
        return (result, report)
    }

    private func logRun(_ report: Report, result: StoreHygieneStep.Result) {
        Log.info(
            "Content eviction removed \(report.evictedOriginals) attachment originals and \(report.evictedBodies) bodies (\(result))",
            category: .coreData
        )
    }

    // MARK: - Attachment originals

    /// Internal, not private, for the scale harness's plan test (`ScaleQueryPlanTests`).
    struct AttachmentCandidate: Sendable {
        let objectID: NSManagedObjectID
        let internalDate: Date
        let originalPath: String
        let previewPath: String
        let admitted: Bool
    }

    private func evictOriginals(
        in context: NSManagedObjectContext,
        cutoff: Date,
        now: Date,
        generation: AttachmentCacheAccountGeneration,
        report: inout Report
    ) async -> PassOutcome {
        let started = ContinuousClock.now
        var skipped = Set<NSManagedObjectID>()
        var resumeAt = cursor.cursor(for: .attachmentOriginals)
        while true {
            guard !Task.isCancelled else { return .stopped }
            let onScreen = await onScreen()
            let skippedSoFar = skipped
            let chunkSize = chunkSize
            let startingAt = resumeAt
            let candidates: [AttachmentCandidate]
            do {
                candidates = try await context.perform {
                    try Self.fetchAttachmentCandidates(
                        in: context,
                        cutoff: cutoff,
                        now: now,
                        startingAt: startingAt,
                        onScreen: onScreen,
                        skipped: skippedSoFar,
                        limit: chunkSize
                    )
                }
            } catch {
                Log.error("Content eviction stopped: attachment candidates could not be read", category: .coreData, error: error)
                return .stopped
            }
            guard let last = candidates.last else {
                cursor.clear(.attachmentOriginals)
                return .exhausted
            }

            let admitted = candidates.filter(\.admitted)
            var gone = Set<NSManagedObjectID>()
            if !admitted.isEmpty {
                let decidedAt = Date()
                await afterDecision()
                let stillEligible: Set<NSManagedObjectID>
                do {
                    let ids = admitted.map(\.objectID)
                    stillEligible = try await context.perform {
                        try Self.fetchStillEligibleOriginals(ids, cutoff: cutoff, in: context)
                    }
                } catch {
                    Log.error("Content eviction stopped: the attachment re-check could not be read", category: .coreData, error: error)
                    return .stopped
                }
                let originals = admitted
                    .filter { stillEligible.contains($0.objectID) }
                    .map {
                        AttachmentCacheActor.EvictableOriginal(
                            objectID: $0.objectID,
                            originalPath: $0.originalPath,
                            previewPath: $0.previewPath
                        )
                    }
                if !originals.isEmpty {
                    // A cancellation (a sign-out's drain, a background task's expiry) that came
                    // during the chunk's reads removes nothing of it.
                    guard !Task.isCancelled else { return .stopped }
                    guard let removed = await attachmentFiles.evictOriginals(
                        originals,
                        decidedAt: decidedAt,
                        writtenBefore: cutoff,
                        expectedAccountGeneration: generation
                    ) else {
                        return .stopped
                    }
                    gone = removed
                }
                if !gone.isEmpty {
                    // Made even when the task was cancelled meanwhile: the files are gone, and
                    // the marker is one small save.
                    let marked = gone
                    let saved = await context.perform {
                        Self.mark(marked, in: context) { (attachment: Attachment) in
                            attachment.originalEvicted = true
                        }
                    }
                    guard saved else { return .stopped }
                    report.evictedOriginals += gone.count
                }
            }
            skipped.formUnion(candidates.map(\.objectID).filter { !gone.contains($0) })
            resumeAt = last.internalDate
            cursor.set(last.internalDate, for: .attachmentOriginals)
            if ContinuousClock.now - started >= passDurationBudget { return .budgetSpent }
        }
    }

    /// The attachment pass's candidate fetch. Call inside `context`'s `perform`. Internal for
    /// `ScaleQueryPlanTests`, which records its plan.
    static func fetchAttachmentCandidates(
        in context: NSManagedObjectContext,
        cutoff: Date,
        now: Date,
        startingAt: Date?,
        onScreen: ContentEvictionExclusions.OnScreen,
        skipped: Set<NSManagedObjectID>,
        limit: Int
    ) throws -> [AttachmentCandidate] {
        try CoreDataStack.requireAttachedStore(in: context)
        let exclusions = try ContentEvictionExclusions.read(in: context, onScreen: onScreen)
        let request = NSFetchRequest<NSDictionary>(entityName: "Attachment")
        request.resultType = .dictionaryResultType
        request.includesPendingChanges = false
        request.propertiesToFetch = [
            objectIDDescription(),
            "id", "message.id", "message.internalDate", "localURL", "previewURL", "width", "height", "mimeType"
        ]
        request.predicate = ContentEvictionPolicy.attachmentCandidatePredicate(
            cutoff: cutoff,
            now: now,
            startingAt: startingAt,
            excluding: exclusions,
            skipping: skipped
        )
        request.sortDescriptors = [NSSortDescriptor(key: "message.internalDate", ascending: true)]
        request.fetchLimit = limit
        return try context.fetch(request).compactMap { row in
            guard let objectID = row["objectID"] as? NSManagedObjectID,
                  let internalDate = row["message.internalDate"] as? Date,
                  let originalPath = row["localURL"] as? String,
                  let previewPath = row["previewURL"] as? String else {
                return nil
            }
            let width = (row["width"] as? NSNumber)?.int16Value ?? 0
            let height = (row["height"] as? NSNumber)?.int16Value ?? 0
            let mimeType = row["mimeType"] as? String ?? ""
            let admitted = ContentEvictionPolicy.admitsAttachment(
                originalPath: originalPath,
                previewPath: previewPath,
                messageId: row["message.id"] as? String ?? "",
                attachmentId: row["id"] as? String ?? "",
                width: width,
                height: height,
                mimeType: mimeType
            ) && !exclusions.heldFilePaths.contains(originalPath)
                && !exclusions.heldFilePaths.contains(previewPath)
            return AttachmentCandidate(
                objectID: objectID,
                internalDate: internalDate,
                originalPath: originalPath,
                previewPath: previewPath,
                admitted: admitted
            )
        }
    }

    // MARK: - Bodies

    /// Internal, not private, for the scale harness's plan test (`ScaleQueryPlanTests`).
    struct BodyCandidate: Sendable {
        let objectID: NSManagedObjectID
        let internalDate: Date
        let messageId: String
        let bodyStorageURI: String?
        let admitted: Bool
    }

    private func evictBodies(
        in context: NSManagedObjectContext,
        cutoff: Date,
        now: Date,
        generation: HTMLContentAccountGeneration,
        report: inout Report
    ) async -> PassOutcome {
        let started = ContinuousClock.now
        let deadline = started + passDurationBudget
        var skipped = Set<NSManagedObjectID>()
        var resumeAt = cursor.cursor(for: .bodies)
        while true {
            guard !Task.isCancelled else { return .stopped }
            let onScreen = await onScreen()
            let skippedSoFar = skipped
            let chunkSize = chunkSize
            let startingAt = resumeAt
            let candidates: [BodyCandidate]
            do {
                candidates = try await context.perform {
                    try Self.fetchBodyCandidates(
                        in: context,
                        cutoff: cutoff,
                        now: now,
                        startingAt: startingAt,
                        onScreen: onScreen,
                        skipped: skippedSoFar,
                        limit: chunkSize,
                        checkingUntil: deadline
                    )
                }
            } catch {
                Log.error("Content eviction stopped: body candidates could not be read", category: .coreData, error: error)
                return .stopped
            }
            guard let last = candidates.last else {
                cursor.clear(.bodies)
                return .exhausted
            }

            let admitted = candidates.filter(\.admitted)
            var gone = Set<NSManagedObjectID>()
            if !admitted.isEmpty {
                let decidedAt = Date()
                await afterDecision()
                let stillEligible: Set<NSManagedObjectID>
                do {
                    let ids = admitted.map(\.objectID)
                    stillEligible = try await context.perform {
                        try Self.fetchStillEligibleBodies(ids, cutoff: cutoff, in: context)
                    }
                } catch {
                    Log.error("Content eviction stopped: the body re-check could not be read", category: .coreData, error: error)
                    return .stopped
                }
                let eligible = admitted.filter { stillEligible.contains($0.objectID) }
                if !eligible.isEmpty {
                    guard !Task.isCancelled else { return .stopped }
                    guard let removedIDs = htmlContentHandler.evictBodies(
                        eligible.map { DeletedMessageBody(messageId: $0.messageId, bodyStorageURI: $0.bodyStorageURI) },
                        decidedAt: decidedAt,
                        writtenBefore: cutoff,
                        expectedGeneration: generation
                    ) else {
                        return .stopped
                    }
                    gone = Set(eligible.filter { removedIDs.contains($0.messageId) }.map(\.objectID))
                }
                if !gone.isEmpty {
                    let marked = gone
                    let saved = await context.perform {
                        Self.mark(marked, in: context) { (message: Message) in
                            message.bodyEvicted = true
                        }
                    }
                    guard saved else { return .stopped }
                    report.evictedBodies += gone.count
                }
            }
            skipped.formUnion(candidates.map(\.objectID).filter { !gone.contains($0) })
            resumeAt = last.internalDate
            cursor.set(last.internalDate, for: .bodies)
            if ContinuousClock.now - started >= passDurationBudget { return .budgetSpent }
        }
    }

    /// The body re-check made just before a chunk's unlinks: which of `objectIDs` are still
    /// past the age and still hold their body (`ContentEvictionPolicy.bodyRecheckPredicate`).
    /// Call inside `context`'s `perform`. Internal for `ScaleQueryPlanTests`, which records its
    /// plan.
    static func fetchStillEligibleBodies(
        _ objectIDs: [NSManagedObjectID],
        cutoff: Date,
        in context: NSManagedObjectContext
    ) throws -> Set<NSManagedObjectID> {
        try CoreDataStack.requireAttachedStore(in: context)
        let request = NSFetchRequest<NSManagedObjectID>(entityName: "Message")
        request.resultType = .managedObjectIDResultType
        request.includesPendingChanges = false
        request.predicate = ContentEvictionPolicy.bodyRecheckPredicate(cutoff: cutoff, objectIDs: objectIDs)
        return Set(try context.fetch(request))
    }

    /// The attachment pass's re-check, as `fetchStillEligibleBodies` is the body pass's
    /// (`ContentEvictionPolicy.attachmentRecheckPredicate`). Call inside `context`'s `perform`.
    static func fetchStillEligibleOriginals(
        _ objectIDs: [NSManagedObjectID],
        cutoff: Date,
        in context: NSManagedObjectContext
    ) throws -> Set<NSManagedObjectID> {
        try CoreDataStack.requireAttachedStore(in: context)
        let request = NSFetchRequest<NSManagedObjectID>(entityName: "Attachment")
        request.resultType = .managedObjectIDResultType
        request.includesPendingChanges = false
        request.predicate = ContentEvictionPolicy.attachmentRecheckPredicate(cutoff: cutoff, objectIDs: objectIDs)
        return Set(try context.fetch(request))
    }

    /// The body pass's candidate fetch. Call inside `context`'s `perform`. Internal for
    /// `ScaleQueryPlanTests`, which records its plan.
    ///
    /// Asking whether each row's bubble reads its body reads that row's text, which is linear
    /// in it but can be long, so past `deadline` it asks no further and the chunk ends before
    /// the first row it did not ask about. The cursor ends there with it, so that row is read
    /// again next. At least one row is always asked about, so a chunk makes progress.
    static func fetchBodyCandidates(
        in context: NSManagedObjectContext,
        cutoff: Date,
        now: Date,
        startingAt: Date?,
        onScreen: ContentEvictionExclusions.OnScreen,
        skipped: Set<NSManagedObjectID>,
        limit: Int,
        checkingUntil deadline: ContinuousClock.Instant? = nil
    ) throws -> [BodyCandidate] {
        try CoreDataStack.requireAttachedStore(in: context)
        let exclusions = try ContentEvictionExclusions.read(in: context, onScreen: onScreen)
        let request = NSFetchRequest<NSDictionary>(entityName: "Message")
        request.resultType = .dictionaryResultType
        request.includesPendingChanges = false
        request.propertiesToFetch = [objectIDDescription(), "id", "internalDate", "bodyStorageURI", "chatPreviewText"]
        request.predicate = ContentEvictionPolicy.bodyCandidatePredicate(
            cutoff: cutoff,
            now: now,
            startingAt: startingAt,
            excluding: exclusions,
            skipping: skipped
        )
        request.sortDescriptors = [NSSortDescriptor(key: "internalDate", ascending: true)]
        request.fetchLimit = limit
        let rows: [(objectID: NSManagedObjectID, internalDate: Date, messageId: String, bodyStorageURI: String?, hasPreview: Bool)] =
            try context.fetch(request).compactMap { row in
                guard let objectID = row["objectID"] as? NSManagedObjectID,
                      let internalDate = row["internalDate"] as? Date,
                      let messageId = row["id"] as? String else {
                    return nil
                }
                return (
                    objectID,
                    internalDate,
                    messageId,
                    row["bodyStorageURI"] as? String,
                    ContentEvictionPolicy.hasMeaningfulPreview(row["chatPreviewText"] as? String)
                )
            }
        let previewIDs = rows.filter(\.hasPreview).map(\.objectID)
        let decided = try messagesWhoseBubbleReadsTheBody(previewIDs, in: context, until: deadline)
        var taken = rows[...]
        if decided.asked < previewIDs.count,
           let end = rows.firstIndex(where: { $0.objectID == previewIDs[decided.asked] }) {
            taken = rows[..<end]
        }
        return taken.map { row in
            BodyCandidate(
                objectID: row.objectID,
                internalDate: row.internalDate,
                messageId: row.messageId,
                bodyStorageURI: row.bodyStorageURI,
                admitted: row.hasPreview && !decided.readTheirBodies.contains(row.objectID)
            )
        }
    }

    /// Which of `objectIDs`, asked in their order, have a bubble that reads the body beyond its
    /// stored preview (`ContentEvictionPolicy.bubbleReadsTheBody`), and how many were asked
    /// before `deadline` passed (at least one). A row the fetch did not return counts as one
    /// that reads its body: a row not read is never one with nothing to keep. Read as objects
    /// with their attachments in one fetch, and turned back into faults. Call inside
    /// `context`'s `perform`.
    private static func messagesWhoseBubbleReadsTheBody(
        _ objectIDs: [NSManagedObjectID],
        in context: NSManagedObjectContext,
        until deadline: ContinuousClock.Instant?
    ) throws -> (readTheirBodies: Set<NSManagedObjectID>, asked: Int) {
        guard !objectIDs.isEmpty else { return ([], 0) }
        let request = NSFetchRequest<Message>(entityName: "Message")
        request.predicate = NSPredicate(format: "SELF IN %@", objectIDs)
        request.relationshipKeyPathsForPrefetching = ["attachments"]
        request.includesPendingChanges = false
        let messages = try context.fetch(request)
        defer { messages.forEach { context.refresh($0, mergeChanges: false) } }
        let byID = Dictionary(messages.map { ($0.objectID, $0) }, uniquingKeysWith: { first, _ in first })
        var readTheirBodies = Set<NSManagedObjectID>()
        var asked = 0
        for objectID in objectIDs {
            if asked > 0, let deadline, ContinuousClock.now >= deadline { break }
            asked += 1
            guard let message = byID[objectID] else {
                readTheirBodies.insert(objectID)
                continue
            }
            if ContentEvictionPolicy.bubbleReadsTheBody(of: message) {
                readTheirBodies.insert(objectID)
            }
        }
        return (readTheirBodies, asked)
    }

    // MARK: - Shared

    private static func objectIDDescription() -> NSExpressionDescription {
        let description = NSExpressionDescription()
        description.name = "objectID"
        description.expression = NSExpression.expressionForEvaluatedObject()
        description.expressionResultType = .objectIDAttributeType
        return description
    }

    /// Sets each row's marker and saves. Call inside `context`'s `perform`. A failed save rolls
    /// back and answers false. The rows are turned back into faults after the save, so a run of
    /// many chunks keeps none of them loaded.
    private static func mark<Row: NSManagedObject>(
        _ objectIDs: Set<NSManagedObjectID>,
        in context: NSManagedObjectContext,
        _ setMarker: (Row) -> Void
    ) -> Bool {
        var rows: [Row] = []
        for objectID in objectIDs {
            guard let row = try? context.existingObject(with: objectID) as? Row, !row.isDeleted else { continue }
            setMarker(row)
            rows.append(row)
        }
        guard context.hasChanges else { return true }
        do {
            try context.save()
        } catch {
            context.rollback()
            Log.error("Content eviction could not save its markers", category: .coreData, error: error)
            return false
        }
        for row in rows {
            context.refresh(row, mergeChanges: false)
        }
        return true
    }
}
