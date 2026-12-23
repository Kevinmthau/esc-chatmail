import XCTest

/// The history cursor moves in one way only: `setAccountHistoryId`, staged in
/// the run's context at its final save point behind the run's advance plan,
/// and the failure tracker's success state through `commit` alone
/// (architecture review 2026-11, invariant-enforcement#5). The APIs that
/// bypassed that order are deleted, and this pins that they stay so: a
/// `finalizeSync` that set the cursor and saved with no plan, `saveAccount`'s
/// `saveHistoryId` (default true, which wrote the profile's ID with no plan;
/// every caller passed false), and the tracker's `recordSuccess()` and
/// `reset()`, which wrote its success and failure state directly.
///
/// Read from source because nothing can run an API that is not there; the
/// behaviour is pinned by `IncrementalSyncCursorTests`, `AccountPersisterTests`
/// and `SyncFailureTrackerTests`.
final class CursorStagingSourceTests: XCTestCase {
    private static let accountPersister = "esc-chatmail/Services/Sync/AccountPersister.swift"
    private static let orchestrators = [
        "esc-chatmail/Services/Sync/IncrementalSyncOrchestrator.swift",
        "esc-chatmail/Services/Sync/InitialSyncOrchestrator.swift"
    ]

    /// Revert-check: putting `saveHistoryId` back on `saveAccount`, which
    /// writes `historyId` outside `setAccountHistoryId`.
    func testOnlySetAccountHistoryId_writesTheCursor() throws {
        let persister = try repositorySource(Self.accountPersister)
        let body = try XCTUnwrap(Self.function(named: "setAccountHistoryId", in: persister))
        let assignments = persister.components(separatedBy: "historyId = ").count - 1
        let assignmentsInStager = body.components(separatedBy: "historyId = ").count - 1
        // `saveAccount` creates the row with no cursor (`historyId = nil`).
        XCTAssertEqual(assignments - assignmentsInStager, 1, "historyId is assigned outside setAccountHistoryId")
        XCTAssertTrue(persister.contains("account.historyId = nil"))
        for path in Self.orchestrators + [Self.accountPersister] {
            let source = try repositorySource(path)
            // As code, not as a name a comment may give the history.
            XCTAssertFalse(source.contains("saveHistoryId:"), path)
            XCTAssertFalse(source.contains("func finalizeSync"), path)
        }
    }

    /// Revert-check: a fourth `setAccountHistoryId(` call in either
    /// orchestrator, which would be a cursor write this test has not seen.
    func testSetAccountHistoryId_keepsItsThreeCallSites() throws {
        let calls = try Self.orchestrators.map {
            try repositorySource($0).components(separatedBy: "setAccountHistoryId(").count - 1
        }
        XCTAssertEqual(calls, [2, 1])
    }

    /// The page loop both paged runs share stages a listing's progress and a held window, and
    /// never the cursor: each run stages its own advance in its own orchestrator, where the
    /// count above sees it.
    ///
    /// Revert-check: a `setAccountHistoryId(` call in `PagedSyncListingAttempt.swift` fails
    /// this.
    func testPagedSyncListingAttempt_stagesNoCursor() throws {
        let source = try repositorySource("esc-chatmail/Services/Sync/PagedSyncListingAttempt.swift")
        XCTAssertEqual(source.components(separatedBy: "setAccountHistoryId(").count - 1, 0)
    }

    /// Revert-check: putting `recordSuccess()` or `reset()` back on
    /// `SyncFailureTracker`.
    func testFailureTracker_hasNoSuccessOrResetOutsideCommit() throws {
        let tracker = try repositorySource("esc-chatmail/Services/Sync/SyncFailureTracker.swift")
        XCTAssertFalse(tracker.contains("func recordSuccess("))
        XCTAssertFalse(tracker.contains("func reset("))
        XCTAssertTrue(tracker.contains("fileprivate init(outcome: Outcome)"))
    }

    /// The text from `func <name>(` to the next line that closes a top-level
    /// member (`    }`), or nil.
    private static func function(named name: String, in source: String) -> String? {
        guard let start = source.range(of: "func \(name)(") else { return nil }
        let rest = source[start.lowerBound...]
        guard let end = rest.range(of: "\n    }\n") else { return nil }
        return String(rest[..<end.upperBound])
    }
}
