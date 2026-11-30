import XCTest
@testable import esc_chatmail

/// What a foreground run tells the session (`ForegroundSyncRunSummary`): the continuation it may
/// queue at once, and whether it found nothing (`IncrementalSyncResult.foundNothing`), which sets
/// the periodic interval (`SyncCadencePolicy`).
final class ForegroundSyncRunSummaryTests: XCTestCase {
    /// A held run (the cursor frozen, nothing staged) queues nothing at once: the periodic loop
    /// follows it (sync-engine#2).
    ///
    /// Revert-check: `hasDurableContinuation: result.needsFollowUp` in
    /// `ForegroundSyncRunSummary.init(_:)` fails this.
    func testSummary_ofAHeldRun_hasNoContinuation() {
        let held = result(needsFollowUp: true, hasDurableContinuation: false)
        let truncated = result(needsFollowUp: true, hasDurableContinuation: true)

        XCTAssertFalse(ForegroundSyncRunSummary(held).hasDurableContinuation)
        XCTAssertTrue(ForegroundSyncRunSummary(truncated).hasDurableContinuation)
    }

    /// Only a run with no message, no history record, no warning, no failed missed-message fetch
    /// and nothing to follow is quiet.
    ///
    /// Revert-check: dropping any one term of `IncrementalSyncResult.foundNothing` fails the
    /// case named after it.
    func testFoundNothing_onlyForARunThatChangedNothingAndLeftNothing() {
        XCTAssertTrue(result().foundNothing)
        XCTAssertTrue(ForegroundSyncRunSummary(result()).foundNothing)

        XCTAssertFalse(result(newMessages: 1).foundNothing, "a new message")
        XCTAssertFalse(result(labelChanges: 1).foundNothing, "a history record")
        XCTAssertFalse(result(hadWarnings: true).foundNothing, "a recovery or a failed fetch")
        XCTAssertFalse(result(missedMessageFetchFailed: true).foundNothing, "a failed missed-message fetch")
        XCTAssertFalse(result(needsFollowUp: true).foundNothing, "a held run")
        XCTAssertFalse(result(hasDurableContinuation: true).foundNothing, "a staged continuation")
    }

    private func result(
        newMessages: Int = 0,
        labelChanges: Int = 0,
        hadWarnings: Bool = false,
        missedMessageFetchFailed: Bool = false,
        needsFollowUp: Bool = false,
        hasDurableContinuation: Bool = false
    ) -> IncrementalSyncResult {
        IncrementalSyncResult(
            newMessagesCount: newMessages,
            labelChangesProcessed: labelChanges,
            hadWarnings: hadWarnings,
            needsFollowUp: needsFollowUp,
            hasDurableContinuation: hasDurableContinuation,
            missedMessageFetchFailed: missedMessageFetchFailed
        )
    }
}
