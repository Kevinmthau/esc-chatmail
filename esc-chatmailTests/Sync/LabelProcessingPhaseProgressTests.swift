import XCTest
@testable import esc_chatmail

/// The label phase's progress: main-actor, so each report is an awaited hop to the main thread
/// while the run holds the exclusive boundary, and coalesced, so a slice of many records makes a
/// few of them (architecture review 2026-11, concurrency-model#6).
final class LabelProcessingPhaseProgressTests: XCTestCase {
    private var defaultsSuiteName: String!

    override func setUp() {
        super.setUp()
        defaultsSuiteName = "LabelProcessingPhaseProgressTests.\(UUID().uuidString)"
    }

    override func tearDown() {
        if let defaultsSuiteName {
            UserDefaults(suiteName: defaultsSuiteName)?.removePersistentDomain(forName: defaultsSuiteName)
        }
        defaultsSuiteName = nil
        super.tearDown()
    }

    /// Five hundred records, a page's worth, make the first report, one for each 5% the phase
    /// moves and the last, all on the main thread though the phase runs from a detached task.
    ///
    /// Revert-check: reporting every ten records again (`if index % 10 == 0`) makes 52 reports
    /// here. HONEST SCOPE for the thread: the compiler is what makes the phase await the
    /// main-actor `reportProgress`; this pins where the reports land.
    func testExecute_fiveHundredRecords_reportsAFewTimes_allOnTheMainThread() async throws {
        let records = (0..<500).map { index in
            HistoryRecord(
                id: "\(9000 + index)",
                messages: nil,
                messagesAdded: nil,
                messagesDeleted: nil,
                labelsAdded: nil,
                labelsRemoved: nil
            )
        }
        let reports = ProgressReports()
        let context = makePhaseContext(progressHandler: { progress, _ in
            reports.record(progress: progress, onMainThread: Thread.isMainThread)
        })
        let phase = LabelProcessingPhase(historyProcessor: HistoryProcessor())

        try await Task.detached {
            try await phase.execute(input: records, context: context)
        }.value

        let entries = reports.entries
        XCTAssertLessThanOrEqual(
            entries.count,
            Int((1 / LabelProcessingPhase.progressReportStep).rounded()) + 1,
            "The first report, one a step and the last"
        )
        XCTAssertGreaterThan(entries.count, 2, "Precondition: it reported along the way, not only at the ends")
        XCTAssertEqual(Set(entries.map(\.onMainThread)), [true])
        XCTAssertEqual(entries.map(\.progress), entries.map(\.progress).sorted(), "Progress only moves forward")
        XCTAssertEqual(entries.last?.progress ?? 0, phase.progressRange.upperBound, accuracy: 1e-9)
    }

    private func makePhaseContext(
        progressHandler: @escaping @MainActor @Sendable (Double, String) -> Void
    ) -> SyncPhaseContext {
        let testStack = TestCoreDataStack()
        let defaults = UserDefaults(suiteName: defaultsSuiteName)!
        return SyncPhaseContext(
            coreDataContext: testStack.newBackgroundContext(),
            labelIds: [],
            myAliases: [],
            syncStartTime: Date(),
            progressHandler: progressHandler,
            failureTracker: SyncFailureTracker(defaults: defaults, coreDataStack: .shared)
        )
    }
}

/// Each progress report's value and whether it arrived on the main thread.
///
/// `@unchecked Sendable`: `values` is read and written only under `lock`.
private final class ProgressReports: @unchecked Sendable {
    struct Entry {
        let progress: Double
        let onMainThread: Bool
    }

    private let lock = NSLock()
    private var values: [Entry] = []

    func record(progress: Double, onMainThread: Bool) {
        lock.withLock { values.append(Entry(progress: progress, onMainThread: onMainThread)) }
    }

    var entries: [Entry] {
        lock.withLock { values }
    }
}
