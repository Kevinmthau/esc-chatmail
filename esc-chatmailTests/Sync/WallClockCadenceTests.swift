import XCTest
@testable import esc_chatmail

/// A cadence kept as a wall-clock stamp is due again once the stamp is more than a few minutes
/// in the future, which is what a clock set back makes of it (architecture review 2026-11,
/// gap-wall-clock-time#3): until then each check waited for as long as the clock went back.
final class WallClockCadenceTests: XCTestCase {
    private let now: TimeInterval = 1_800_000_000
    private let day: TimeInterval = 86_400

    /// Revert-check: dropping the `elapsed < -futureTolerance` branch from
    /// `WallClockCadence.isDue` fails this test's day-ahead stamp.
    func testIsDue_aStampBeyondTheTolerance_isDue_andOneWithinIt_isNot() {
        XCTAssertTrue(WallClockCadence.isDue(lastRun: now + day, interval: 3_600, now: now))
        XCTAssertTrue(WallClockCadence.isDue(
            lastRun: now + WallClockCadence.futureTolerance + 1, interval: 3_600, now: now
        ))
        XCTAssertFalse(
            WallClockCadence.isDue(lastRun: now + 60, interval: 3_600, now: now),
            "A clock a minute ahead is an NTP correction, not a clock set back"
        )
        XCTAssertFalse(WallClockCadence.isDue(lastRun: now - 60, interval: 3_600, now: now))
        XCTAssertTrue(WallClockCadence.isDue(lastRun: now - 3_600, interval: 3_600, now: now))
        XCTAssertTrue(WallClockCadence.isDue(lastRun: 0, interval: 3_600, now: now), "Never run")
    }

    /// Revert-check: putting back `now - lastRun >= interval` in
    /// `DataCleanupService.IncrementalCleanupSchedule.isDue` (in place of `WallClockCadence.isDue`)
    /// fails this test.
    func testIncrementalCleanupSchedule_aStampADayAhead_isDue() throws {
        let suiteName = "WallClockCadenceTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(now + day, forKey: DataCleanupService.IncrementalCleanupSchedule.lastRunTimeKey)

        XCTAssertTrue(DataCleanupService.IncrementalCleanupSchedule.isDue(
            now: Date(timeIntervalSince1970: now),
            defaults: defaults
        ))
    }

    /// Revert-check: putting back `elapsed < requiredInterval` in
    /// `IncrementalSyncOrchestrator.shouldSkipLabelReconciliation` (in place of
    /// `WallClockCadence.isDue`) fails this test.
    func testShouldSkipLabelReconciliation_aStampADayAhead_runsIt() {
        for noHistoryChanges in [true, false] {
            XCTAssertFalse(IncrementalSyncOrchestrator.shouldSkipLabelReconciliation(
                noHistoryChanges: noHistoryChanges,
                lastReconciliation: now + day,
                now: now
            ), "noHistoryChanges: \(noHistoryChanges)")
        }
    }

    /// Revert-check: putting back `now - lastRefresh >= Self.ttl` in
    /// `SendAsAliasRefreshPolicy.shouldRefresh` (in place of `WallClockCadence.isDue`) fails this
    /// test.
    func testSendAsAliasRefreshPolicy_aStampADayAhead_refreshes() throws {
        let suiteName = "WallClockCadenceTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let now = self.now
        let future = SendAsAliasRefreshPolicy(userDefaults: defaults, now: { Date(timeIntervalSince1970: now + 86_400) })
        future.recordSuccessfulRefresh(accountEmail: "person@example.com")

        let policy = SendAsAliasRefreshPolicy(userDefaults: defaults, now: { Date(timeIntervalSince1970: now) })

        XCTAssertTrue(policy.shouldRefresh(accountEmail: "person@example.com"))
    }

    /// Every `processing` row is interrupted under the pending-actions run, whatever its
    /// attempt's date: a day ahead (stamped before the clock was set back), a minute ago, or
    /// never. A row of another status is not. With no date in the test, a clock set back delays
    /// no recovery (gap-wall-clock-time#3), and no row inside an age window is passed by a run
    /// (background-energy#3 review).
    ///
    /// Revert-check: an age test back in `PendingActionsManager.stuckProcessingPredicate`
    /// (`lastAttempt < %@` against a ten-minute cutoff) fails this test.
    func testStuckProcessingPredicate_isEveryProcessingRow_whateverItsDate() {
        let now = Date(timeIntervalSince1970: self.now)
        let predicate = PendingActionsManager.stuckProcessingPredicate
        let ahead: NSDictionary = ["status": "processing", "lastAttempt": now.addingTimeInterval(day)]
        let recent: NSDictionary = ["status": "processing", "lastAttempt": now.addingTimeInterval(-60)]
        let never: NSDictionary = ["status": "processing"]
        let pending: NSDictionary = ["status": "pending", "lastAttempt": now.addingTimeInterval(day)]

        XCTAssertTrue(predicate.evaluate(with: ahead))
        XCTAssertTrue(predicate.evaluate(with: recent))
        XCTAssertTrue(predicate.evaluate(with: never))
        XCTAssertFalse(predicate.evaluate(with: pending))
    }

    /// Counting more `processing` rows as stuck makes more rows run again, which is safe only
    /// because every pending action is a label change and none sends. Each action type runs
    /// through the real `GmailActionExecutor` against a recording client, once with a message
    /// ID alone and once with a payload of message IDs too, so both of each action's branches
    /// are taken.
    ///
    /// Revert-check: an executor case that calls `apiClient.sendMessage` fails this.
    /// HONEST SCOPE: a case added to `PendingAction.ActionType` stops `requireListed` compiling
    /// until it is named there; it must then be added to `everyActionType` by hand.
    func testEveryPendingAction_executesAsALabelChange_andNeverSends() async throws {
        let labelIDs: Set<String> = ["INBOX", "UNREAD", "STARRED", "SPAM"]
        for type in Self.everyActionType {
            for payload in [nil, PendingActionPayload(messageIds: ["message-1", "message-2"])] {
                let apiClient = MockGmailAPIClient()
                let executor = GmailActionExecutor(apiClientProvider: { apiClient })
                do {
                    try await executor.execute(
                        type: type,
                        messageId: "message-1",
                        sourceConversationId: nil,
                        payload: payload
                    )
                } catch is PendingActionError {
                    // An action that needs the payload's IDs refuses without them, and sends
                    // nothing either.
                }

                let label = "\(type.rawValue), payload \(payload == nil ? "absent" : "present")"
                XCTAssertEqual(apiClient.sendMessageCallCount, 0, "\(label) sent a message")
                XCTAssertLessThanOrEqual(
                    apiClient.modifyMessageCallCount + apiClient.batchModifyCallCount, 1, label
                )
                var changedLabels: Set<String> = []
                for call in apiClient.modifyMessageCalls {
                    changedLabels.formUnion(call.add ?? [])
                    changedLabels.formUnion(call.remove ?? [])
                }
                for call in apiClient.batchModifyCalls {
                    changedLabels.formUnion(call.add ?? [])
                    changedLabels.formUnion(call.remove ?? [])
                }
                XCTAssertTrue(changedLabels.isSubset(of: labelIDs), label)
                XCTAssertEqual(apiClient.getMessageCallCount, 0, label)
                XCTAssertEqual(apiClient.archiveMessagesCallCount, 0, label)
            }
        }
    }

    private static let everyActionType: [PendingAction.ActionType] = [
        .markRead, .markUnread, .archive, .archiveConversation, .star, .unstar, .reportSpam
    ]

    /// Names every case, so a new one fails to compile here (see the test's HONEST SCOPE).
    private static func requireListed(_ type: PendingAction.ActionType) {
        switch type {
        case .markRead, .markUnread, .archive, .archiveConversation, .star, .unstar, .reportSpam:
            break
        }
    }
}
