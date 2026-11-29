import Foundation
import CoreData

/// Deletes persistent history older than a cutoff, in bounded steps.
///
/// The store runs with `NSPersistentHistoryTrackingKey` enabled (turning it off after a store
/// has opened with it logs a fault) and nothing consumes history, so every save leaves rows
/// that only this removes. It runs from both store-hygiene paths: the daily cleanup task
/// (`DatabaseMaintenanceService.performCleanup`) and the 6-hour store maintenance's hygiene
/// steps (`DataCleanupService.storeHygieneSteps()`), so a device whose background processing tasks never run still
/// has its history purged (architecture review 2026-11, coredata-stack#5).
///
/// In steps because one `deleteHistory(before:)` over all of it holds SQLite's write lock
/// until it ends, cannot be interrupted, and every save waits for it, a view-context save on
/// the main actor and a sign-out's quiescence included. A pass reads the timestamp of every
/// transaction once, plans its steps from them, and then deletes step by step: each step from
/// the oldest transaction left up to the earliest of `stepSpan` past it, the cutoff, and the
/// timestamp of the transaction `maximumTransactionsPerStep` past it. So one step is a day of
/// history at most, and a busy day (an initial sync's saves) is split by count. The pass checks
/// for cancellation between steps and stops after `maximumSteps`, leaving the rest to its next
/// run.
///
/// The read is the whole transaction table, without the changes: a history fetch ignores
/// `fetchOffset` and `fetchLimit` (it answered every transaction), and a sort on its
/// `timestamp` raised `NSInvalidArgumentException` ("keypath 'timestamp' not found in entity
/// TRANSACTION"), both measured on the iOS 27.0 simulator, 2026-11-29; so nothing narrower
/// finds the oldest. A read takes no write lock, and at steady state, with a day kept, the
/// table holds a day of transactions. The timestamps are sorted in memory, not taken in
/// transaction order: a clock set back gives a later transaction an earlier time. Never a
/// change and never a token anything resumes from.
enum PersistentHistoryPurger {
    /// How much history is kept. Nothing reads it, so a day is a margin for nothing in
    /// particular; the daily task kept seven.
    static let retention: TimeInterval = 86_400

    /// The widest span of history one step deletes.
    static let stepSpan: TimeInterval = 86_400

    /// The most transactions one step deletes, apart from those that share the oldest's
    /// timestamp, which go together.
    static let maximumTransactionsPerStep = 500

    /// The most steps one pass makes.
    static let maximumStepsPerPass = 30

    enum PassOutcome: Equatable, Sendable {
        /// Nothing older than the cutoff is left.
        case caughtUp(steps: Int)
        /// The pass made `maximumSteps` steps and history older than the cutoff may remain.
        case stepLimitReached(steps: Int)
        /// The calling task was cancelled between two steps.
        case cancelled(steps: Int)
        /// A read or a delete threw. The steps before it stay done.
        case failed(steps: Int)
        /// The context's coordinator has no store attached, so nothing was read or deleted.
        case storeNotAttached

        /// Whether the pass did all there was to do.
        var isCaughtUp: Bool {
            if case .caughtUp = self { return true }
            return false
        }
    }

    /// Purges the history recorded before `cutoff`, in steps. Call it outside the context's
    /// queue: the read and each step are a `perform` of their own, so other work on the context
    /// and the store's other connections get their turns between steps.
    ///
    /// `afterEachStep` is told the count of steps done after each one, outside the context's
    /// queue; it is for a test to cancel the pass between two steps, and does nothing otherwise.
    static func purgeInSteps(
        olderThan cutoff: Date,
        in context: NSManagedObjectContext,
        maximumSteps: Int = maximumStepsPerPass,
        maximumTransactionsPerStep: Int = maximumTransactionsPerStep,
        stepSpan: TimeInterval = stepSpan,
        afterEachStep: @Sendable (Int) async -> Void = { _ in }
    ) async -> PassOutcome {
        guard !Task.isCancelled else { return .cancelled(steps: 0) }
        let read = await context.perform { transactionTimestamps(olderThan: cutoff, in: context) }
        let timestamps: [Date]
        switch read {
        case .timestamps(let found):
            timestamps = found
        case .deleted:
            timestamps = []
        case .failed:
            return .failed(steps: 0)
        case .storeNotAttached:
            return .storeNotAttached
        }
        let ends = stepEnds(
            for: timestamps,
            cutoff: cutoff,
            maximumTransactionsPerStep: maximumTransactionsPerStep,
            stepSpan: stepSpan
        )
        var steps = 0
        for end in ends {
            guard !Task.isCancelled else { return .cancelled(steps: steps) }
            guard steps < maximumSteps else { return .stepLimitReached(steps: steps) }
            let deleted = await context.perform { deleteHistory(before: end, in: context) }
            switch deleted {
            case .deleted, .timestamps:
                steps += 1
                await afterEachStep(steps)
            case .failed:
                return .failed(steps: steps)
            case .storeNotAttached:
                return .storeNotAttached
            }
        }
        return .caughtUp(steps: steps)
    }

    /// The end of each step, oldest first, for the sorted timestamps of the transactions
    /// before `cutoff`. Each end is past the timestamp it starts from, so every step deletes
    /// something, and the last one leaves nothing before the cutoff.
    static func stepEnds(
        for sortedTimestamps: [Date],
        cutoff: Date,
        maximumTransactionsPerStep: Int,
        stepSpan: TimeInterval
    ) -> [Date] {
        var ends: [Date] = []
        var index = sortedTimestamps.startIndex
        while index < sortedTimestamps.endIndex {
            let oldest = sortedTimestamps[index]
            var end = min(oldest.addingTimeInterval(stepSpan), cutoff)
            let countIndex = index + maximumTransactionsPerStep
            if countIndex < sortedTimestamps.endIndex, sortedTimestamps[countIndex] < end {
                // Past the oldest even where many transactions share its timestamp.
                end = max(sortedTimestamps[countIndex], oldest.addingTimeInterval(0.001))
            }
            ends.append(end)
            while index < sortedTimestamps.endIndex, sortedTimestamps[index] < end {
                index += 1
            }
        }
        return ends
    }

    private enum StoreResult {
        case timestamps([Date])
        case deleted
        case failed
        case storeNotAttached
    }

    /// The timestamps of the transactions before `cutoff`, sorted; on the context's queue.
    private static func transactionTimestamps(
        olderThan cutoff: Date,
        in context: NSManagedObjectContext
    ) -> StoreResult {
        // A coordinator with no store answers a read with nothing and no error, and what a
        // history delete does there is not known (`CoreDataStack.requireAttachedStore(in:)`).
        guard CoreDataStack.hasAttachedStore(context) else { return .storeNotAttached }
        do {
            let request = NSPersistentHistoryChangeRequest.fetchHistory(after: .distantPast)
            request.resultType = .transactionsOnly
            let result = try context.execute(request) as? NSPersistentHistoryResult
            let transactions = (result?.result as? [NSPersistentHistoryTransaction]) ?? []
            return .timestamps(transactions.map(\.timestamp).filter { $0 < cutoff }.sorted())
        } catch {
            Log.error("Persistent history purge could not read the history", category: .coreData, error: error)
            return .failed
        }
    }

    /// One step's delete, on the context's queue.
    private static func deleteHistory(before end: Date, in context: NSManagedObjectContext) -> StoreResult {
        guard CoreDataStack.hasAttachedStore(context) else { return .storeNotAttached }
        do {
            try context.execute(NSPersistentHistoryChangeRequest.deleteHistory(before: end))
            return .deleted
        } catch {
            Log.error("Persistent history purge step failed", category: .coreData, error: error)
            return .failed
        }
    }
}
