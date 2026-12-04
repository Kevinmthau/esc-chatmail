import Foundation
import CoreData

struct SyncReconciliationDiagnostics: Sendable, Equatable {
    var missedMessageCandidatesChecked = 0
    var missedMessagesFound = 0
    var labelMessagesChecked = 0
    var skippedChecks = 0
    var metadataFetchFailures = 0
    var driftFound = 0
    var driftRepaired = 0
    var cappedReconciliation = false
    var cappedAtMessageCount = 0
    var resumedMissedMessageWindow = false

    var messagesChecked: Int {
        missedMessageCandidatesChecked + labelMessagesChecked
    }

    var hasWarnings: Bool {
        metadataFetchFailures > 0 || cappedReconciliation
    }

    var hasFindings: Bool {
        missedMessagesFound > 0 || skippedChecks > 0 || driftFound > 0 || driftRepaired > 0
    }

    var summary: String {
        [
            "messagesChecked=\(messagesChecked)",
            "missedChecked=\(missedMessageCandidatesChecked)",
            "missedFound=\(missedMessagesFound)",
            "labelChecked=\(labelMessagesChecked)",
            "skipped=\(skippedChecks)",
            "metadataFailures=\(metadataFetchFailures)",
            "driftFound=\(driftFound)",
            "driftRepaired=\(driftRepaired)",
            "capped=\(cappedReconciliation)",
            "cappedAt=\(cappedAtMessageCount)",
            "resumedMissedWindow=\(resumedMissedMessageWindow)"
        ].joined(separator: " ")
    }

    mutating func merge(_ other: SyncReconciliationDiagnostics) {
        missedMessageCandidatesChecked += other.missedMessageCandidatesChecked
        missedMessagesFound += other.missedMessagesFound
        labelMessagesChecked += other.labelMessagesChecked
        skippedChecks += other.skippedChecks
        metadataFetchFailures += other.metadataFetchFailures
        driftFound += other.driftFound
        driftRepaired += other.driftRepaired
        cappedReconciliation = cappedReconciliation || other.cappedReconciliation
        cappedAtMessageCount = max(cappedAtMessageCount, other.cappedAtMessageCount)
        resumedMissedMessageWindow = resumedMissedMessageWindow || other.resumedMissedMessageWindow
    }
}

struct MissedMessageReconciliationResult: Sendable, Equatable {
    let missingIds: [String]
    let diagnostics: SyncReconciliationDiagnostics
    /// What the check would write to its resume cursor, for the run to apply
    /// once it has saved (`SyncReconciliation.applyMissedMessageCursorUpdate`).
    var cursorUpdate: MissedMessageCursorUpdate = .unchanged
}

/// A resume point of the missed-message check: the next page of a capped
/// listing, kept until a later check lists it.
fileprivate struct MissedMessageReconciliationCursor: Codable, Equatable, Sendable {
    let query: String
    let pageToken: String
    let startedAt: TimeInterval
}

/// What a missed-message check would write to its resume cursor
/// (`SyncConfig.missedMessageReconciliationCursorKey`). The run applies it
/// only once its save has succeeded, beside its other success state, and a
/// run that ends without that save leaves the stored cursor as it was, so
/// the next check lists the same pages again (architecture review 2026-11,
/// sync-engine#6). Until then the check wrote it at list time: a run that
/// listed a capped page, moved the cursor to the next one and then died
/// before saving never stored the IDs that page named, and no later check
/// listed them again.
struct MissedMessageCursorUpdate: Sendable, Equatable {
    /// Nil leaves the stored cursor alone; empty clears it.
    fileprivate let cursors: [MissedMessageReconciliationCursor]?

    static let unchanged = MissedMessageCursorUpdate(cursors: nil)
}

enum LabelReconciliationOutcome: Sendable, Equatable {
    case notRequested
    case completed
    case incomplete
}

struct LabelReconciliationResult: Sendable, Equatable {
    let diagnostics: SyncReconciliationDiagnostics
    let outcome: LabelReconciliationOutcome
}

/// Handles reconciliation between Gmail and local state
///
/// Responsibilities:
/// - Detect and fetch missed messages
/// - Reconcile label states (especially INBOX for archive detection)
/// - Verify local state matches Gmail truth
final class SyncReconciliation: Sendable {

    private let messageFetcher: MessageFetcher
    private let failureTracker: SyncFailureTracker
    /// Holds the missed-message pagination cursor, and is where the
    /// reconciliation window reads `lastSuccessfulSyncTime` from. It must be
    /// the store the orchestrator and `failureTracker` were given.
    /// `UserDefaults` is thread-safe but not `Sendable`, so
    /// `nonisolated(unsafe)`, as on `DataCleanupService`'s defaults.
    nonisolated(unsafe) private let defaults: UserDefaults
    /// The "now" the `after:` floors here are measured against: the earlier of the
    /// device's time and Gmail's. It must be the source `failureTracker` stamps the
    /// last-sync time with (`ServerTimeSource`).
    private let serverTime: any ServerTimeSource
    private let log = LogCategory.sync.logger

    init(
        messageFetcher: MessageFetcher,
        failureTracker: SyncFailureTracker = .shared,
        defaults: UserDefaults = .standard,
        serverTime: any ServerTimeSource = ServerClockEstimate.shared
    ) {
        self.messageFetcher = messageFetcher
        self.failureTracker = failureTracker
        self.defaults = defaults
        self.serverTime = serverTime
    }

    // MARK: - Missed Message Detection

    /// Lists the window's recent IDs and answers those the store lacks. It
    /// writes no cursor: the result's `cursorUpdate` is for the run to apply
    /// once it has saved.
    ///
    /// - Parameter listsNewestPageOnly: one list call of at most
    ///   `SyncConfig.reconciliationPageSize` IDs that resumes no stored cursor
    ///   (an app refresh, whose half minute cannot hold up to five pages of
    ///   listing; background-energy#1). Where that page has a next one, the
    ///   update keeps the stored cursors and adds one at it, which the next
    ///   larger sync's check resumes (`fetchNewestPageOnly`).
    func checkForMissedMessagesWithDiagnostics(
        in context: NSManagedObjectContext,
        installTimestamp: TimeInterval,
        listsNewestPageOnly: Bool = false
    ) async -> MissedMessageReconciliationResult {
        (try? await checkForMissedMessagesThrowing(in: context, installTimestamp: installTimestamp, listsNewestPageOnly: listsNewestPageOnly))
            ?? MissedMessageReconciliationResult(missingIds: [], diagnostics: SyncReconciliationDiagnostics())
    }

    func checkForMissedMessagesThrowing(
        in context: NSManagedObjectContext,
        installTimestamp: TimeInterval,
        listsNewestPageOnly: Bool = false
    ) async throws -> MissedMessageReconciliationResult {
        var diagnostics = SyncReconciliationDiagnostics()
        var cursorUpdate = MissedMessageCursorUpdate.unchanged

        do {
            let now = serverTime.conservativeNow()
            let reconciliationStartTime = calculateReconciliationStartTime(
                installTimestamp: installTimestamp,
                now: now
            )
            let epochSeconds = Int(reconciliationStartTime.timeIntervalSince1970)

            let query = "after:\(epochSeconds) -label:spam -label:drafts -label:trash"

            // Scale the reconciliation budget based on time since last sync and
            // page through results up to a bounded cap so we can recover missed
            // mail beyond the first results page on busy accounts.
            let timeSinceStart = now.timeIntervalSince(reconciliationStartTime)
            let maxMessagesToCheck = min(
                SyncConfig.maxReconciliationMessages,
                max(
                    SyncConfig.minimumReconciliationMessages,
                    Int(timeSinceStart / 3600) * 50
                )
            )

            let fetchResult = listsNewestPageOnly
                ? try await fetchNewestPageOnly(
                    query: query,
                    maxCount: min(maxMessagesToCheck, SyncConfig.reconciliationPageSize)
                )
                : try await fetchRecentMessageIds(
                    query: query,
                    maxCount: maxMessagesToCheck
                )
            cursorUpdate = fetchResult.cursorUpdate
            diagnostics.missedMessageCandidatesChecked = fetchResult.ids.count
            diagnostics.cappedReconciliation = fetchResult.wasCapped
            diagnostics.cappedAtMessageCount = fetchResult.wasCapped ? fetchResult.ids.count : 0
            diagnostics.resumedMissedMessageWindow = fetchResult.resumedFromCursor

            guard !fetchResult.ids.isEmpty else {
                log.debug("No recent messages to check for reconciliation")
                return MissedMessageReconciliationResult(
                    missingIds: [],
                    diagnostics: diagnostics,
                    cursorUpdate: cursorUpdate
                )
            }

            log.debug("Checking \(fetchResult.ids.count) recent Gmail messages against local DB")

            let missingIds = await findMissingMessages(ids: fetchResult.ids, in: context)
            diagnostics.missedMessagesFound = missingIds.count

            if !missingIds.isEmpty {
                log.info("Found \(missingIds.count) messages in Gmail but not locally")
            }

            return MissedMessageReconciliationResult(
                missingIds: missingIds,
                diagnostics: diagnostics,
                cursorUpdate: cursorUpdate
            )
        } catch let failure as ResumeFailure {
            try HistoryRecoveryRepair.rethrowIfRunAborting(failure.underlying)
            log.error("Reconciliation check failed", error: failure.underlying)
            // What was listed before the failure is checked as any listing is.
            // The run still records the sync, so the next check lists only from
            // then on, and the window's newest page, which no cursor names, would
            // never be listed again; the failed cursor is kept for the rest.
            diagnostics.missedMessageCandidatesChecked = failure.listedIds.count
            diagnostics.resumedMissedMessageWindow = true
            let missingIds = await findMissingMessages(ids: failure.listedIds, in: context)
            diagnostics.missedMessagesFound = missingIds.count
            return MissedMessageReconciliationResult(
                missingIds: missingIds,
                diagnostics: diagnostics,
                cursorUpdate: failure.cursorUpdate
            )
        } catch {
            try HistoryRecoveryRepair.rethrowIfRunAborting(error)
            log.error("Reconciliation check failed", error: error)
            return MissedMessageReconciliationResult(missingIds: [], diagnostics: diagnostics)
        }
    }

    /// Writes a check's cursor update. Call only once the run that made the
    /// check has saved (`MissedMessageCursorUpdate`).
    func applyMissedMessageCursorUpdate(_ update: MissedMessageCursorUpdate) {
        guard let cursors = update.cursors else { return }
        saveMissedMessageReconciliationCursors(cursors)
    }

    private struct RecentMessageIDFetchResult {
        let ids: [String]
        let wasCapped: Bool
        let resumedFromCursor: Bool
        let cursorUpdate: MissedMessageCursorUpdate
    }

    /// A resumed listing that failed part-way, with the IDs it listed before
    /// the failure and the cursors the check would keep after it.
    private struct ResumeFailure: Error {
        let underlying: Error
        let listedIds: [String]
        let cursorUpdate: MissedMessageCursorUpdate
    }

    /// The newest page alone, in one list call. Where it has a next page, the
    /// update keeps the stored cursors and adds one at that page. The refresh
    /// records the sync, so the next check lists only from then on, and
    /// without the cursor nothing would list the window's older pages again.
    /// It is added even beside a stored cursor of the same query: that one
    /// continues an earlier listing of the same window, whose pages, while no
    /// sync was recorded, can stop short of this page's next (compaction drops
    /// an exact duplicate). No stored cursor is resumed: that is the larger
    /// sync's.
    private func fetchNewestPageOnly(query: String, maxCount: Int) async throws -> RecentMessageIDFetchResult {
        guard maxCount > 0 else {
            return RecentMessageIDFetchResult(ids: [], wasCapped: false, resumedFromCursor: false, cursorUpdate: .unchanged)
        }
        let (messageIds, nextPageToken) = try await messageFetcher.listMessages(
            query: query,
            pageToken: nil,
            maxResults: maxCount
        )
        var seenIds = Set<String>()
        let ids = messageIds.filter { seenIds.insert($0).inserted }
        guard let nextPageToken, !nextPageToken.isEmpty else {
            return RecentMessageIDFetchResult(ids: ids, wasCapped: false, resumedFromCursor: false, cursorUpdate: .unchanged)
        }
        let cursors = loadMissedMessageReconciliationCursors() + [
            MissedMessageReconciliationCursor(
                query: query,
                pageToken: nextPageToken,
                startedAt: Date().timeIntervalSince1970
            )
        ]
        log.warning(
            "Reconciliation capped at \(ids.count) recent messages in an app refresh; a later sync lists the remaining pages"
        )
        return RecentMessageIDFetchResult(
            ids: ids,
            wasCapped: true,
            resumedFromCursor: false,
            cursorUpdate: MissedMessageCursorUpdate(cursors: cursors)
        )
    }

    private func fetchRecentMessageIds(query: String, maxCount: Int) async throws -> RecentMessageIDFetchResult {
        guard maxCount > 0 else {
            return RecentMessageIDFetchResult(ids: [], wasCapped: false, resumedFromCursor: false, cursorUpdate: .unchanged)
        }

        let pendingCursors = loadMissedMessageReconciliationCursors()
        let effectiveMaxCount = reconciliationBudget(maxCount, hasPendingCursor: !pendingCursors.isEmpty)

        if !pendingCursors.isEmpty {
            return try await fetchRecentMessageIdsResuming(
                cursors: pendingCursors,
                currentQuery: query,
                maxCount: effectiveMaxCount
            )
        }

        let fetchResult = try await fetchMessageIdWindow(
            query: query,
            startPageToken: nil,
            maxCount: effectiveMaxCount
        )
        let cursorUpdate = Self.cursorUpdate(
            query: query,
            nextPageToken: fetchResult.nextPageToken,
            startedAt: Date().timeIntervalSince1970
        )

        if fetchResult.nextPageToken != nil {
            log.warning(
                "Reconciliation capped at \(fetchResult.ids.count) recent messages; remaining pages will be checked on a later sync"
            )
        }

        return RecentMessageIDFetchResult(
            ids: fetchResult.ids,
            wasCapped: fetchResult.nextPageToken != nil,
            resumedFromCursor: false,
            cursorUpdate: cursorUpdate
        )
    }

    private struct MessageIDWindowFetchResult {
        let ids: [String]
        let nextPageToken: String?
    }

    private func fetchMessageIdWindow(
        query: String,
        startPageToken: String?,
        maxCount: Int
    ) async throws -> MessageIDWindowFetchResult {
        guard maxCount > 0 else {
            return MessageIDWindowFetchResult(ids: [], nextPageToken: startPageToken)
        }

        var pageToken = startPageToken
        var collectedIds: [String] = []
        var seenIds = Set<String>()

        repeat {
            let remaining = maxCount - collectedIds.count
            guard remaining > 0 else { break }

            let pageSize = min(SyncConfig.reconciliationPageSize, remaining)
            let (messageIds, nextPageToken) = try await messageFetcher.listMessages(
                query: query,
                pageToken: pageToken,
                maxResults: pageSize
            )

            for id in messageIds where seenIds.insert(id).inserted {
                collectedIds.append(id)
            }

            pageToken = nextPageToken
        } while pageToken != nil && collectedIds.count < maxCount

        return MessageIDWindowFetchResult(ids: collectedIds, nextPageToken: pageToken)
    }

    private func fetchRecentMessageIdsResuming(
        cursors: [MissedMessageReconciliationCursor],
        currentQuery: String,
        maxCount: Int
    ) async throws -> RecentMessageIDFetchResult {
        let newestPageCount = min(SyncConfig.reconciliationPageSize, maxCount)
        let newestWindow = try await fetchMessageIdWindow(
            query: currentQuery,
            startPageToken: nil,
            maxCount: newestPageCount
        )
        let remaining = maxCount - newestWindow.ids.count
        let currentOverflowCursor = newestWindow.nextPageToken.flatMap { nextPageToken in
            cursors.contains(where: { $0.query == currentQuery }) ? nil : MissedMessageReconciliationCursor(
                query: currentQuery,
                pageToken: nextPageToken,
                startedAt: Date().timeIntervalSince1970
            )
        }

        guard remaining > 0 else {
            return RecentMessageIDFetchResult(
                ids: newestWindow.ids,
                wasCapped: true,
                resumedFromCursor: false,
                cursorUpdate: MissedMessageCursorUpdate(cursors: cursors + [currentOverflowCursor].compactMap { $0 })
            )
        }

        var ids = newestWindow.ids
        var remainingBudget = remaining
        var cursorsToSave: [MissedMessageReconciliationCursor] = []

        for index in cursors.indices {
            let cursor = cursors[index]
            guard remainingBudget > 0 else {
                cursorsToSave.append(contentsOf: cursors[index...])
                break
            }

            let resumedWindow: MessageIDWindowFetchResult
            do {
                resumedWindow = try await fetchMessageIdWindow(
                    query: cursor.query,
                    startPageToken: cursor.pageToken,
                    maxCount: remainingBudget
                )
            } catch {
                let nextIndex = cursors.index(after: index)
                let remainingCursors = nextIndex < cursors.endIndex ? cursors[nextIndex...] : cursors[cursors.endIndex...]
                throw ResumeFailure(
                    underlying: error,
                    listedIds: ids,
                    cursorUpdate: resumeCursorsAfterResumeFailure(
                        error: error,
                        priorCursors: Array(cursors[..<index]),
                        failedCursor: cursor,
                        remainingCursors: remainingCursors,
                        currentOverflowCursor: currentOverflowCursor
                    )
                )
            }

            ids = combinedUniqueIds(ids, resumedWindow.ids)
            remainingBudget -= resumedWindow.ids.count

            if let nextPageToken = resumedWindow.nextPageToken {
                cursorsToSave.append(
                    MissedMessageReconciliationCursor(
                        query: cursor.query,
                        pageToken: nextPageToken,
                        startedAt: cursor.startedAt
                    )
                )
            }
        }

        if let currentOverflowCursor {
            cursorsToSave.append(currentOverflowCursor)
        }

        if !cursorsToSave.isEmpty {
            log.warning(
                "Reconciliation resumed and capped at \(ids.count) recent messages; remaining pages will be checked on a later sync"
            )
        } else {
            log.debug("Reconciliation completed pending missed-message window")
        }

        return RecentMessageIDFetchResult(
            ids: ids,
            wasCapped: !cursorsToSave.isEmpty,
            resumedFromCursor: true,
            cursorUpdate: MissedMessageCursorUpdate(cursors: cursorsToSave)
        )
    }

    private func resumeCursorsAfterResumeFailure(
        error: Error,
        priorCursors: [MissedMessageReconciliationCursor],
        failedCursor: MissedMessageReconciliationCursor,
        remainingCursors: ArraySlice<MissedMessageReconciliationCursor>,
        currentOverflowCursor: MissedMessageReconciliationCursor?
    ) -> MissedMessageCursorUpdate {
        var cursorsToSave = priorCursors
        if !isInvalidReconciliationCursorError(error) {
            cursorsToSave.append(failedCursor)
        }
        cursorsToSave.append(contentsOf: remainingCursors)
        if let currentOverflowCursor {
            cursorsToSave.append(currentOverflowCursor)
        }
        return MissedMessageCursorUpdate(cursors: cursorsToSave)
    }

    private func reconciliationBudget(_ baseCount: Int, hasPendingCursor: Bool) -> Int {
        guard hasPendingCursor else { return baseCount }

        let minimumResumeBudget = SyncConfig.minimumReconciliationMessages + SyncConfig.reconciliationPageSize
        return min(SyncConfig.maxReconciliationMessages, max(baseCount, minimumResumeBudget))
    }

    private func combinedUniqueIds(_ first: [String], _ second: [String]) -> [String] {
        var seen = Set<String>()
        var combined: [String] = []
        combined.reserveCapacity(first.count + second.count)

        for id in first + second where seen.insert(id).inserted {
            combined.append(id)
        }

        return combined
    }

    private func loadMissedMessageReconciliationCursors() -> [MissedMessageReconciliationCursor] {
        guard let data = defaults.data(forKey: SyncConfig.missedMessageReconciliationCursorKey) else {
            return []
        }

        do {
            let decoder = JSONDecoder()
            let decodedCursors: [MissedMessageReconciliationCursor]
            if let cursors = try? decoder.decode([MissedMessageReconciliationCursor].self, from: data) {
                decodedCursors = cursors
            } else {
                decodedCursors = [try decoder.decode(MissedMessageReconciliationCursor.self, from: data)]
            }

            // The stale ones are dropped from what this check keeps, and go
            // from the store with its update, not now.
            return compactReconciliationCursors(decodedCursors.filter(isValidReconciliationCursor))
        } catch {
            return []
        }
    }

    /// The update for a listing from the newest page: a cursor at its next
    /// page, or none.
    private static func cursorUpdate(
        query: String,
        nextPageToken: String?,
        startedAt: TimeInterval
    ) -> MissedMessageCursorUpdate {
        guard let nextPageToken, !nextPageToken.isEmpty else {
            return MissedMessageCursorUpdate(cursors: [])
        }
        return MissedMessageCursorUpdate(cursors: [
            MissedMessageReconciliationCursor(query: query, pageToken: nextPageToken, startedAt: startedAt)
        ])
    }

    private func saveMissedMessageReconciliationCursors(_ cursors: [MissedMessageReconciliationCursor]) {
        let validCursors = compactReconciliationCursors(cursors.filter(isValidReconciliationCursor))
        guard !validCursors.isEmpty else {
            clearMissedMessageReconciliationCursor()
            return
        }

        do {
            let data = try JSONEncoder().encode(validCursors)
            defaults.set(data, forKey: SyncConfig.missedMessageReconciliationCursorKey)
        } catch {
            clearMissedMessageReconciliationCursor()
        }
    }

    private func isValidReconciliationCursor(_ cursor: MissedMessageReconciliationCursor) -> Bool {
        let age = Date().timeIntervalSince1970 - cursor.startedAt
        return !cursor.query.isEmpty &&
            !cursor.pageToken.isEmpty &&
            age <= SyncConfig.maxReconciliationWindow
    }

    private func compactReconciliationCursors(
        _ cursors: [MissedMessageReconciliationCursor]
    ) -> [MissedMessageReconciliationCursor] {
        var seen = Set<String>()
        return cursors.filter { cursor in
            seen.insert("\(cursor.query)|\(cursor.pageToken)").inserted
        }
    }

    private func isInvalidReconciliationCursorError(_ error: Error) -> Bool {
        guard let apiError = error as? APIError,
              case .invalidData(let message) = apiError else {
            return false
        }

        let lowercasedMessage = message.lowercased()
        let mentionsPageToken = lowercasedMessage.contains("page token") ||
            lowercasedMessage.contains("pagetoken") ||
            lowercasedMessage.contains("page_token")
        let mentionsCursor = lowercasedMessage.contains("cursor")
        let isInvalidOrExpired = lowercasedMessage.contains("invalid") ||
            lowercasedMessage.contains("expired")

        return isInvalidOrExpired && (mentionsPageToken || mentionsCursor)
    }

    private func clearMissedMessageReconciliationCursor() {
        defaults.removeObject(forKey: SyncConfig.missedMessageReconciliationCursorKey)
    }

    /// Calculates the start time for reconciliation window
    ///
    /// Measured against `now`, the earlier of the device's time and Gmail's, which also
    /// reads the stored last-sync time as no later than it: a device clock set ahead
    /// stamped a time Gmail had not reached, and the window then started past mail it
    /// owed (`SyncTimeCalculator.calculateStartTime`).
    private func calculateReconciliationStartTime(installTimestamp: TimeInterval, now: Date) -> Date {
        let lastSuccessfulSync = defaults.double(forKey: SyncConfig.lastSuccessfulSyncTimeKey)

        if lastSuccessfulSync > 0 {
            let timeSinceLastSync = now.timeIntervalSince1970 - lastSuccessfulSync
            log.debug("Reconciliation window: since last sync (\(Int(timeSinceLastSync / 60)) minutes ago)")
        } else {
            log.debug("Reconciliation window: using fallback (no previous sync time)")
        }

        return SyncTimeCalculator.calculateStartDate(
            config: .reconciliation,
            installTimestamp: installTimestamp,
            now: now.timeIntervalSince1970,
            deviceClockLead: serverTime.deviceClockLead(),
            defaults: defaults
        )
    }

    // MARK: - Deferred Missed-Message Fetches

    /// A missed message whose fetch waits for a later sync, and how many
    /// syncs have already failed to fetch or store it.
    struct DeferredMissedMessage: Codable, Equatable, Sendable {
        let id: String
        var failedAttempts: Int
        /// When the last failure that counted was, in Unix seconds; nil
        /// before the first.
        var lastCountedFailureAt: TimeInterval?
    }

    /// Keeps `ids` for a later sync to fetch. An app refresh lists missed
    /// messages (one cheap list call, the safety net against dropped history
    /// events) but leaves their full fetches to a sync with a larger budget
    /// (scalability review step 8, `bg-app-refresh-budget-not-honored`).
    /// An ID already kept keeps its failed attempts.
    func deferMissedMessageFetches(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        let stored = storedDeferredMissedMessages()
        var known: [String: DeferredMissedMessage] = [:]
        for entry in stored where known[entry.id] == nil {
            known[entry.id] = entry
        }
        let added = ids.map {
            known[$0] ?? DeferredMissedMessage(id: $0, failedAttempts: 0, lastCountedFailureAt: nil)
        }
        storeDeferredMissedMessages(stored + added)
    }

    /// Every deferred ID, and those of them still not stored. An ID history
    /// stored meanwhile needs no fetch and is forgotten when the run settles;
    /// a failed read answers every ID as missing.
    func deferredMissedMessageIds(
        in context: NSManagedObjectContext
    ) async -> (deferred: [String], stillMissing: [String]) {
        let stored = storedDeferredMissedMessages().map(\.id)
        guard !stored.isEmpty else { return ([], []) }
        return (stored, await findMissingMessages(ids: stored, in: context))
    }

    /// Settles a run's missed-message fetches once it has saved.
    ///
    /// A deferred ID the run attempted is forgotten when it is now stored or
    /// gone. An ID whose fetch or persistence failed, deferred or found by
    /// the run's own check, is kept for the next sync: no later check lists
    /// it again, because each lists mail after the last sync less five
    /// minutes and the last sync is now this one. An ID that has failed
    /// `SyncConfig.maxDeferredMissedMessageFetchAttempts` times is dropped,
    /// so one that can never be fetched is not fetched by every sync without
    /// end. A failure counts only `SyncConfig.deferredMissedMessageFailureSpacing`
    /// after the last one that did: a foreground sync runs every minute, and
    /// counted per sync, five minutes of 5xx or rate limits dropped a message
    /// nothing would list again. It is still fetched by every sync.
    func settleMissedMessageFetches(
        attemptedDeferredIds: [String],
        failedIds: [String],
        now: Date = Date()
    ) {
        guard !attemptedDeferredIds.isEmpty || !failedIds.isEmpty else { return }
        let attempted = Set(attemptedDeferredIds)
        let failed = Set(failedIds)
        var kept: [DeferredMissedMessage] = []
        var keptIds = Set<String>()
        var dropped = 0

        let nowSeconds = now.timeIntervalSince1970
        func keepFailure(_ entry: DeferredMissedMessage) {
            var entry = entry
            if let last = entry.lastCountedFailureAt,
               nowSeconds >= last,
               nowSeconds - last < SyncConfig.deferredMissedMessageFailureSpacing {
                kept.append(entry)
                return
            }
            entry.failedAttempts += 1
            entry.lastCountedFailureAt = nowSeconds
            if entry.failedAttempts >= SyncConfig.maxDeferredMissedMessageFetchAttempts {
                dropped += 1
            } else {
                kept.append(entry)
            }
        }

        for entry in storedDeferredMissedMessages() where keptIds.insert(entry.id).inserted {
            if failed.contains(entry.id) {
                keepFailure(entry)
            } else if !attempted.contains(entry.id) {
                kept.append(entry)
            }
        }
        for id in failedIds where keptIds.insert(id).inserted {
            keepFailure(DeferredMissedMessage(id: id, failedAttempts: 0, lastCountedFailureAt: nil))
        }

        if dropped > 0 {
            log.warning("Dropped \(dropped) missed messages that failed \(SyncConfig.maxDeferredMissedMessageFetchAttempts) fetches")
        }
        storeDeferredMissedMessages(kept)
    }

    /// The missed messages a later sync is to fetch, oldest first.
    func storedDeferredMissedMessages() -> [DeferredMissedMessage] {
        guard let data = defaults.data(forKey: SyncConfig.deferredMissedMessageIdsKey),
              let entries = try? JSONDecoder().decode([DeferredMissedMessage].self, from: data) else {
            return []
        }
        return entries
    }

    /// Stores `entries` with each ID once, at its last position, and the
    /// newest `SyncConfig.maxDeferredMissedMessageIds` of them.
    private func storeDeferredMissedMessages(_ entries: [DeferredMissedMessage]) {
        var seen = Set<String>()
        let newestFirst = entries.reversed().filter { seen.insert($0.id).inserted }
        let kept = Array(newestFirst.prefix(SyncConfig.maxDeferredMissedMessageIds).reversed())
        guard !kept.isEmpty, let data = try? JSONEncoder().encode(kept) else {
            defaults.removeObject(forKey: SyncConfig.deferredMissedMessageIdsKey)
            return
        }
        defaults.set(data, forKey: SyncConfig.deferredMissedMessageIdsKey)
    }

    /// Finds message IDs that don't exist in local database using efficient batch query
    private func findMissingMessages(ids: [String], in context: NSManagedObjectContext) async -> [String] {
        await context.perform {
            let request = NSFetchRequest<NSFetchRequestResult>(entityName: "Message")
            request.predicate = MessagePredicates.ids(ids)
            request.resultType = .dictionaryResultType
            request.propertiesToFetch = ["id"]

            let results: [[String: String]]
            do {
                guard let fetched = try context.fetch(request) as? [[String: String]] else {
                    return ids  // Unexpected result type, assume all missing
                }
                results = fetched
            } catch {
                Log.error("Failed to query local messages for reconciliation", category: .sync, error: error)
                return ids  // If fetch fails, assume all missing
            }

            var existingIds = Set(results.compactMap { $0["id"] })
            existingIds.formUnion(context.insertedObjects.compactMap { ($0 as? Message)?.id })
            return ids.filter { !existingIds.contains($0) }
        }
    }

    // MARK: - Label Reconciliation

    /// Maximum concurrent Gmail API requests during reconciliation
    private static let maxConcurrentGmailRequests = 10

    /// Reconciles label states for recent messages to catch missed label changes
    ///
    /// This is especially important for detecting archive actions that might have been missed.
    /// Compares local labels against Gmail's truth and updates accordingly.
    ///
    /// Optimized with:
    /// - Batch Core Data fetch for local messages
    /// - Parallel Gmail API calls with bounded concurrency
    /// - In-memory mismatch processing
    ///
    /// - Parameters:
    ///   - context: Core Data context
    ///   - labelIds: Pre-fetched label IDs (labels are fetched inside context.perform for thread safety)
    func reconcileLabelStates(
        in context: NSManagedObjectContext,
        labelIds: Set<String>,
        modificationTransaction: ModificationTracker.Transaction?
    ) async {
        _ = await reconcileLabelStatesWithDiagnostics(
            in: context,
            labelIds: labelIds,
            modificationTransaction: modificationTransaction
        )
    }

    func reconcileLabelStatesWithDiagnostics(
        in context: NSManagedObjectContext,
        labelIds: Set<String>,
        modificationTransaction: ModificationTracker.Transaction?
    ) async -> LabelReconciliationResult {
        (try? await reconcileLabelStatesThrowing(in: context, labelIds: labelIds, modificationTransaction: modificationTransaction))
            ?? LabelReconciliationResult(diagnostics: SyncReconciliationDiagnostics(), outcome: .incomplete)
    }

    func reconcileLabelStatesThrowing(
        in context: NSManagedObjectContext,
        labelIds: Set<String>,
        modificationTransaction: ModificationTracker.Transaction?
    ) async throws -> LabelReconciliationResult {
        var diagnostics = SyncReconciliationDiagnostics()
        try Task.checkCancellation()

        do {
            // Query recent messages (last 24 hours)
            let oneDayAgo = serverTime.conservativeNow().addingTimeInterval(-86400)
            let epochSeconds = Int(oneDayAgo.timeIntervalSince1970)
            let query = "after:\(epochSeconds) -label:spam -label:drafts -label:trash"

            async let base = labelPage(query, limit: 100)
            async let inbox = labelPage("in:inbox " + query, limit: 150)
            async let unread = labelPage("is:unread " + query, limit: 150)
            let pages = await (base, inbox, unread)
            // A transient failure on one listing must not swallow an account failure on another.
            for case .failure(let error) in [pages.0, pages.1, pages.2] {
                try HistoryRecoveryRepair.rethrowIfRunAborting(error)
            }
            try Task.checkCancellation()
            let recentMessageIds = try pages.0.get()
            diagnostics.labelMessagesChecked = recentMessageIds.count
            let inboxIDs = Set(try pages.1.get())
            let unreadIDs = Set(try pages.2.get())
            let candidates = try await context.perform {
                let rows = try LabelReconciliationRow.fetch(ids: recentMessageIds, in: context)
                let targets = try PendingActionTargets.liveTargetMessageIDs(in: context)
                let grouped = Dictionary(grouping: rows, by: { $0.id })
                var nominated: [String: NSManagedObjectID] = [:]
                for (id, messages) in grouped {
                    if messages.count > 1 {
                        self.log.error("Duplicate Message id \(hashed: id) in local DB during reconciliation; keeping most recent")
                    }
                    let preferred = messages.max {
                        ($0.localModifiedAt ?? $0.internalDate) < ($1.localModifiedAt ?? $1.internalDate)
                    }!
                    guard !HistoryProcessor.hasPendingLocalModification(at: preferred.localModifiedAt),
                          !targets.contains(id) else { continue }
                    if preferred.hasInboxLabel != inboxIDs.contains(id) || preferred.isUnread != unreadIDs.contains(id) {
                        nominated[id] = preferred.objectID
                    }
                }
                return nominated
            }
            try Task.checkCancellation()
            let metadataSummary = try await fetchGmailMetadataInParallel(messageIds: Array(candidates.keys))
            diagnostics.metadataFetchFailures = metadataSummary.failureCount
            diagnostics.skippedChecks += metadataSummary.deletedCount

            // Step 2: Process mismatches (local messages fetched inside context.perform for thread safety)
            let stats = await processReconciliationMismatches(
                gmailMetadata: metadataSummary.metadata,
                objectIDs: candidates,
                context: context,
                modificationTransaction: modificationTransaction
            )
            try Task.checkCancellation()
            diagnostics.skippedChecks += stats.skippedChecks
            diagnostics.driftFound = stats.driftFound
            diagnostics.driftRepaired = stats.driftRepaired

            if stats.labelMismatches > 0 {
                log.info("Label reconciliation: found \(stats.labelMismatches) mismatches, updated \(stats.updatedMessages) messages")
            } else {
                log.debug("Label reconciliation: no mismatches (checked \(recentMessageIds.count - stats.notInLocalDB) local messages)")
            }

            let outcome: LabelReconciliationOutcome =
                metadataSummary.failureCount == 0 && !stats.processingFailed
                ? .completed
                : .incomplete
            return LabelReconciliationResult(diagnostics: diagnostics, outcome: outcome)
        } catch {
            if let failure = error as? MetadataFetchFailure {
                diagnostics.metadataFetchFailures = failure.failureCount
                try HistoryRecoveryRepair.rethrowIfRunAborting(failure.underlyingError)
            }
            try HistoryRecoveryRepair.rethrowIfRunAborting(error)
            log.error("Label reconciliation failed", error: error)
            return LabelReconciliationResult(diagnostics: diagnostics, outcome: .incomplete)
        }
    }

    private func labelPage(_ query: String, limit: Int) async -> Result<[String], Error> {
        do {
            let page = try await messageFetcher.listMessages(query: query, maxResults: limit)
            return .success(page.messageIds)
        } catch {
            return .failure(error)
        }
    }

    /// Gmail message metadata needed for reconciliation
    private struct GmailMetadata {
        let messageId: String
        let hasInbox: Bool
        let isUnread: Bool
    }

    /// Result of fetching Gmail metadata - either successful metadata or an error
    private enum MetadataFetchResult {
        case success(GmailMetadata)
        case unavailable(String)  // Terminal answer for this ID. Preserve the local row.
        case error(String, Error)  // Message ID and the error
    }

    private struct MetadataFetchSummary {
        let metadata: [String: GmailMetadata]
        let failureCount: Int
        let deletedCount: Int
    }

    private struct MetadataFetchFailure: Error {
        let failureCount: Int
        let underlyingError: Error
    }

    /// Fetches Gmail metadata in parallel with bounded concurrency
    /// Returns metadata for messages that still exist, skips deleted messages, and throws on transient errors
    private func fetchGmailMetadataInParallel(messageIds: [String]) async throws -> MetadataFetchSummary {
        // Use chunks to limit concurrent requests
        let chunks = messageIds.chunked(into: Self.maxConcurrentGmailRequests)
        var allMetadata: [String: GmailMetadata] = [:]
        var transientErrors: [(String, Error)] = []
        var deletedCount = 0
        let messageFetcher = self.messageFetcher

        for chunk in chunks {
            try Task.checkCancellation()
            let results = await withTaskGroup(of: MetadataFetchResult.self) { group -> [MetadataFetchResult] in
                for messageId in chunk {
                    group.addTask {
                        do {
                            let gmailMessage = try await messageFetcher.getMessageMetadata(id: messageId)
                            let labelIds = Set(gmailMessage.labelIds ?? [])
                            return .success(GmailMetadata(
                                messageId: messageId,
                                hasInbox: labelIds.contains("INBOX"),
                                isUnread: labelIds.contains("UNREAD")
                            ))
                        } catch let error as APIError {
                            if case .notFound = error { return .unavailable(messageId) }
                            if case .decodingError = error { return .unavailable(messageId) }
                            // All other API errors (rate limit, auth, server errors) are transient
                            return .error(messageId, error)
                        } catch {
                            // Network errors and other failures are transient
                            return .error(messageId, error)
                        }
                    }
                }

                var results: [MetadataFetchResult] = []
                for await result in group {
                    results.append(result)
                }
                return results
            }

            for result in results {
                switch result {
                case .success(let metadata):
                    allMetadata[metadata.messageId] = metadata
                case .unavailable(let messageId):
                    deletedCount += 1
                    log.debug("Message \(Log.hashIdentifier(messageId)) has no usable label response, skipping reconciliation")
                case .error(let messageId, let error):
                    try HistoryRecoveryRepair.rethrowIfRunAborting(error)
                    transientErrors.append((messageId, error))
                }
            }
        }

        // If we had transient errors but got SOME metadata, log warning and continue
        // If ALL requests failed, that's likely a systemic issue - throw to caller
        if !transientErrors.isEmpty {
            if allMetadata.isEmpty && !messageIds.isEmpty {
                // All requests failed - likely auth/network/rate limit issue
                let (_, firstError) = transientErrors[0]
                log.error("All metadata fetches failed (\(transientErrors.count) errors), aborting reconciliation", error: firstError)
                throw MetadataFetchFailure(
                    failureCount: transientErrors.count,
                    underlyingError: firstError
                )
            } else {
                // Some succeeded, some failed - log and continue with what we have
                log.warning("Metadata fetch had \(transientErrors.count) transient errors, continuing with \(allMetadata.count) successful fetches")
            }
        }

        return MetadataFetchSummary(
            metadata: allMetadata,
            failureCount: transientErrors.count,
            deletedCount: deletedCount
        )
    }

    /// Result of reconciling a single message
    /// Processes reconciliation mismatches using pre-fetched data
    /// Returns stats and conversation ObjectIDs that were modified
    private func processReconciliationMismatches(
        gmailMetadata: [String: GmailMetadata],
        objectIDs: [String: NSManagedObjectID],
        context: NSManagedObjectContext,
        modificationTransaction: ModificationTracker.Transaction?
    ) async -> ReconciliationStats {
        guard !gmailMetadata.isEmpty else { return ReconciliationStats() }
        let gmailData = gmailMetadata

        let (stats, conversationObjectIDs): (ReconciliationStats, [NSManagedObjectID]) = await context.perform {
            var stats = ReconciliationStats()
            var modifiedConversationIDs: [NSManagedObjectID] = []

            var localMessageDict: [String: Message] = [:]
            do {
                try CoreDataStack.requireAttachedStore(in: context)
                for (id, objectID) in objectIDs where gmailData[id] != nil {
                    let object = try context.registeredObject(for: objectID) ?? context.existingObject(with: objectID)
                    if let message = object as? Message, !message.isDeleted, message.id == id {
                        localMessageDict[id] = message
                    }
                }
            } catch {
                Log.error("Failed to fetch local messages for label reconciliation", category: .sync, error: error)
                stats.processingFailed = true
                return (stats, modifiedConversationIDs)
            }

            // A live pending action still has to change these in Gmail, so
            // Gmail's state for them is the state before the user's change.
            // The 30-minute marker alone stopped protecting them, and a queued
            // archive came back to the inbox or read mail turned unread
            // whenever the queue had not drained by then (an outage, a kill
            // before the drain, a background launch, which never drains).
            // A failed read repairs nothing: it is never "no live actions".
            let queuedTargetIDs: Set<String>
            do {
                queuedTargetIDs = try PendingActionTargets.liveTargetMessageIDs(in: context)
            } catch {
                Log.error("Failed to read live pending actions for label reconciliation", category: .sync, error: error)
                stats.processingFailed = true
                return (stats, modifiedConversationIDs)
            }

            for (messageId, gmail) in gmailData {
                guard let localMessage = localMessageDict[messageId] else {
                    stats.notInLocalDB += 1
                    stats.skippedChecks += 1
                    continue
                }

                // Skip if message has pending local changes that have not yet been synced.
                if HistoryProcessor.hasPendingLocalModification(message: localMessage) {
                    stats.skippedChecks += 1
                    continue
                }
                if queuedTargetIDs.contains(messageId) {
                    stats.skippedChecks += 1
                    continue
                }

                // INBOX and SPAM are flags (`SystemLabel`): no Label row is read
                // and no label's membership with it.
                let localHasInbox = localMessage.hasInboxLabel
                var messageHadDrift = false
                var messageWasRepaired = false
                var wasModified = false

                // Check INBOX label discrepancy
                if gmail.hasInbox != localHasInbox {
                    // Don't re-add INBOX if locally marked as SPAM - user intent takes precedence
                    if gmail.hasInbox && localMessage.hasSpamLabel {
                        stats.skippedChecks += 1
                        continue
                    }

                    stats.labelMismatches += 1
                    messageHadDrift = true

                    localMessage.setSystemLabel(.inbox, present: gmail.hasInbox)
                    messageWasRepaired = true
                    wasModified = true

                    if messageWasRepaired {
                        stats.updatedMessages += 1
                    }
                }

                // Check UNREAD status
                if localMessage.isUnread != gmail.isUnread {
                    messageHadDrift = true
                    localMessage.isUnread = gmail.isUnread
                    messageWasRepaired = true
                    wasModified = true
                }

                if messageHadDrift {
                    stats.driftFound += 1
                }
                if messageWasRepaired {
                    stats.driftRepaired += 1
                }

                if wasModified, let conversationID = localMessage.conversation?.objectID {
                    modifiedConversationIDs.append(conversationID)
                }
            }

            return (stats, modifiedConversationIDs)
        }

        // Track modified conversations using ObjectIDs (actor-isolated)
        for objectID in conversationObjectIDs {
            await ModificationTracker.shared.trackModifiedConversation(
                objectID,
                in: modificationTransaction
            )
        }

        return stats
    }
}

// MARK: - Supporting Types

private struct ReconciliationStats {
    var labelMismatches = 0
    var updatedMessages = 0
    var notInLocalDB = 0
    var skippedChecks = 0
    var driftFound = 0
    var driftRepaired = 0
    var processingFailed = false
}
