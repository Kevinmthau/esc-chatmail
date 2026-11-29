import Foundation
import CoreData

/// Phase 3: Process label changes from history records
struct LabelProcessingPhase: SyncPhase {
    typealias Input = [HistoryRecord]
    typealias Output = Void

    let name = "Label Processing"
    let progressRange: ClosedRange<Double> = 0.7...0.8

    /// How far the phase's own progress moves between two reports: at most 20 a run, whatever
    /// the slice holds. A report is main-actor (`SyncPhaseContext.reportProgress`), so each one
    /// is an awaited hop to a main thread that may be busy, taken while the run holds the
    /// exclusive boundary; one every ten records was about 500 for a ten-page slice of 500
    /// records a page (architecture review 2026-11, concurrency-model#6).
    static let progressReportStep = 0.05

    private let historyProcessor: HistoryProcessor
    private let log = LogCategory.sync.logger

    init(historyProcessor: HistoryProcessor) {
        self.historyProcessor = historyProcessor
    }

    func execute(
        input records: [HistoryRecord],
        context: SyncPhaseContext
    ) async throws {
        guard !records.isEmpty else { return }

        await context.reportProgress(0, status: "Processing label changes...", phase: self)
        log.debug("Processing \(records.count) history records for label changes")

        var reportedProgress = 0.0
        for (index, record) in records.enumerated() {
            // Check for cancellation to respect sync cancel requests
            try Task.checkCancellation()

            try await historyProcessor.processLightweightOperations(
                record,
                in: context.coreDataContext,
                syncStartTime: context.syncStartTime,
                modificationTransaction: context.modificationTransaction
            )

            let progress = Double(index + 1) / Double(records.count)
            if progress - reportedProgress >= Self.progressReportStep, progress < 1 {
                reportedProgress = progress
                await context.reportProgress(progress, status: "Processing label changes...", phase: self)
            }
        }

        await context.reportProgress(1.0, status: "Labels processed", phase: self)
    }
}
