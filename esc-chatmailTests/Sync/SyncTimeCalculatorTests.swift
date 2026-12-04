import XCTest
@testable import esc_chatmail

final class SyncTimeCalculatorTests: XCTestCase {

    // MARK: - Setup/Teardown

    override func setUp() {
        super.setUp()
        // Clear any existing UserDefaults values that might affect tests
        UserDefaults.standard.removeObject(forKey: "installTimestamp")
        UserDefaults.standard.removeObject(forKey: SyncConfig.lastSuccessfulSyncTimeKey)
    }

    override func tearDown() {
        // Clean up after tests
        UserDefaults.standard.removeObject(forKey: "installTimestamp")
        UserDefaults.standard.removeObject(forKey: SyncConfig.lastSuccessfulSyncTimeKey)
        super.tearDown()
    }

    // MARK: - Initial Sync Config Tests

    func testInitialSync_withInstallTimestamp_usesInstallWithBuffer() {
        let now = Date().timeIntervalSince1970
        let installTime = now - 3600 // 1 hour ago

        let result = SyncTimeCalculator.calculateStartTime(
            config: .initialSync,
            installTimestamp: installTime
        )

        // Should be install time minus 5-minute buffer
        let expected = installTime - SyncConfig.timestampBufferSeconds
        XCTAssertEqual(result, expected, accuracy: 1.0)
    }

    func testInitialSync_withoutInstallTimestamp_usesFallbackWindow() {
        let now = Date().timeIntervalSince1970

        let result = SyncTimeCalculator.calculateStartTime(
            config: .initialSync,
            installTimestamp: 0  // Explicitly pass 0 to simulate no install timestamp
        )

        // Should be now minus 30-day fallback window
        let expected = now - SyncConfig.initialSyncFallbackWindow
        XCTAssertEqual(result, expected, accuracy: 2.0)
    }

    func testInitialSync_ignoresLastSyncTime() {
        let now = Date().timeIntervalSince1970
        let installTime = now - 3600 // 1 hour ago
        let lastSync = now - 600 // 10 minutes ago

        // Set last successful sync in UserDefaults
        UserDefaults.standard.set(lastSync, forKey: SyncConfig.lastSuccessfulSyncTimeKey)

        let result = SyncTimeCalculator.calculateStartTime(
            config: .initialSync,
            installTimestamp: installTime
        )

        // Initial sync should NOT use last sync time, should use install time
        let expected = installTime - SyncConfig.timestampBufferSeconds
        XCTAssertEqual(result, expected, accuracy: 1.0)
    }

    /// A re-initial sync on a long-lived install (sign-out/sign-in, store
    /// reset) must not re-list every message since the original install.
    ///
    /// Revert-check: drop `maxWindow` from `SyncTimeCalculator.Config.initialSync`
    /// and the start falls back to the 400-day-old install time.
    func testInitialSync_withOldInstallTimestamp_capsAtMaxWindow() {
        let now: TimeInterval = 1_800_000_000
        let installTime = now - 400 * 86_400

        let result = SyncTimeCalculator.calculateStartTime(
            config: .initialSync,
            installTimestamp: installTime,
            now: now
        )

        XCTAssertEqual(result, now - SyncConfig.initialSyncMaxWindow)
    }

    // MARK: - History Recovery Install Branch Tests

    /// Without `lastSuccessfulSyncTime`, recovery starts just before the
    /// newest received row instead of re-listing everything since install.
    ///
    /// Revert-check: make `historyRecoveryInstallBranchStartTime` ignore
    /// `newestReceivedInternalDate` and the start falls back to install.
    func testHistoryRecoveryInstallBranch_withReceivedRow_startsBeforeNewestReceived() {
        let now: TimeInterval = 1_800_000_000
        let newestReceived = now - 3 * 86_400

        let result = SyncTimeCalculator.historyRecoveryInstallBranchStartTime(
            newestReceivedInternalDate: newestReceived,
            installTimestamp: now - 400 * 86_400,
            now: now
        )

        XCTAssertEqual(result, newestReceived - SyncConfig.recoveryBufferSeconds)
    }

    func testHistoryRecoveryInstallBranch_neverStartsBeforeInstallCutoff() {
        let now: TimeInterval = 1_800_000_000
        let installTime = now - 3600

        let result = SyncTimeCalculator.historyRecoveryInstallBranchStartTime(
            newestReceivedInternalDate: installTime - 86_400,
            installTimestamp: installTime,
            now: now
        )

        XCTAssertEqual(result, installTime - SyncConfig.timestampBufferSeconds)
    }

    func testHistoryRecoveryInstallBranch_futureDatedRowIsClampedToNow() {
        let now: TimeInterval = 1_800_000_000

        let result = SyncTimeCalculator.historyRecoveryInstallBranchStartTime(
            newestReceivedInternalDate: now + 86_400,
            installTimestamp: now - 400 * 86_400,
            now: now
        )

        XCTAssertEqual(result, now - SyncConfig.recoveryBufferSeconds)
    }

    func testHistoryRecoveryInstallBranch_withoutReceivedRows_keepsInstallBranch() {
        let now: TimeInterval = 1_800_000_000
        let installTime = now - 400 * 86_400

        let withInstall = SyncTimeCalculator.historyRecoveryInstallBranchStartTime(
            newestReceivedInternalDate: nil,
            installTimestamp: installTime,
            now: now
        )
        let withoutInstall = SyncTimeCalculator.historyRecoveryInstallBranchStartTime(
            newestReceivedInternalDate: nil,
            installTimestamp: 0,
            now: now
        )

        XCTAssertEqual(withInstall, installTime - SyncConfig.timestampBufferSeconds)
        XCTAssertEqual(withoutInstall, now - SyncConfig.recoveryFallbackWindow)
    }

    // MARK: - History Recovery Config Tests

    func testHistoryRecovery_withLastSyncTime_usesLastSyncWithBuffer() {
        let now = Date().timeIntervalSince1970
        let installTime = now - 86400 // 1 day ago
        let lastSync = now - 3600 // 1 hour ago

        // Set install timestamp
        UserDefaults.standard.set(installTime, forKey: "installTimestamp")
        // Set last successful sync
        UserDefaults.standard.set(lastSync, forKey: SyncConfig.lastSuccessfulSyncTimeKey)

        let result = SyncTimeCalculator.calculateStartTime(config: .historyRecovery)

        // Should be last sync minus 10-minute recovery buffer
        let expected = lastSync - SyncConfig.recoveryBufferSeconds
        XCTAssertEqual(result, expected, accuracy: 1.0)
    }

    func testHistoryRecovery_withoutLastSyncTime_fallsBackToInstall() {
        let now = Date().timeIntervalSince1970
        let installTime = now - 3600 // 1 hour ago

        let result = SyncTimeCalculator.calculateStartTime(
            config: .historyRecovery,
            installTimestamp: installTime
        )

        // No last sync, should use install time minus 5-minute buffer
        let expected = installTime - SyncConfig.timestampBufferSeconds
        XCTAssertEqual(result, expected, accuracy: 1.0)
    }

    func testHistoryRecovery_withoutAnyTimestamps_usesRecoveryFallback() {
        let now = Date().timeIntervalSince1970

        let result = SyncTimeCalculator.calculateStartTime(
            config: .historyRecovery,
            installTimestamp: 0
        )

        // Should use 7-day recovery fallback window
        let expected = now - SyncConfig.recoveryFallbackWindow
        XCTAssertEqual(result, expected, accuracy: 2.0)
    }

    func testHistoryRecovery_respectsInstallCutoff() {
        let now = Date().timeIntervalSince1970
        let installTime = now - 1800 // 30 minutes ago
        let lastSync = now - 600 // 10 minutes ago

        UserDefaults.standard.set(lastSync, forKey: SyncConfig.lastSuccessfulSyncTimeKey)

        let result = SyncTimeCalculator.calculateStartTime(
            config: .historyRecovery,
            installTimestamp: installTime
        )

        // lastSync - recoveryBuffer = now - 600 - 600 = now - 1200
        // installCutoff = installTime - timestampBuffer = now - 1800 - 300 = now - 2100
        // Since lastSync - buffer > installCutoff, should use lastSync - buffer
        let expected = lastSync - SyncConfig.recoveryBufferSeconds
        XCTAssertEqual(result, expected, accuracy: 1.0)
    }

    // MARK: - Reconciliation Config Tests

    func testReconciliation_respectsMaxWindow() {
        let now = Date().timeIntervalSince1970
        let installTime = now - (48 * 3600) // 48 hours ago
        let lastSync = now - (36 * 3600) // 36 hours ago (before max window)

        UserDefaults.standard.set(installTime, forKey: "installTimestamp")
        UserDefaults.standard.set(lastSync, forKey: SyncConfig.lastSuccessfulSyncTimeKey)

        let result = SyncTimeCalculator.calculateStartTime(config: .reconciliation)

        // lastSync is 36 hours ago, but max window is 24 hours
        // So result should be capped at now - 24 hours
        let maxAllowed = now - SyncConfig.maxReconciliationWindow
        XCTAssertGreaterThanOrEqual(result, maxAllowed - 1.0)  // Allow 1s tolerance
    }

    func testReconciliation_recentLastSync_usesLastSync() {
        let now = Date().timeIntervalSince1970
        let installTime = now - (48 * 3600) // 48 hours ago
        let lastSync = now - 3600 // 1 hour ago (within max window)

        UserDefaults.standard.set(installTime, forKey: "installTimestamp")
        UserDefaults.standard.set(lastSync, forKey: SyncConfig.lastSuccessfulSyncTimeKey)

        let result = SyncTimeCalculator.calculateStartTime(config: .reconciliation)

        // lastSync is within 24-hour window, should use it minus buffer
        let expected = lastSync - SyncConfig.timestampBufferSeconds
        XCTAssertEqual(result, expected, accuracy: 1.0)
    }

    func testReconciliation_withoutLastSync_usesReconciliationFallback() {
        let now = Date().timeIntervalSince1970

        let result = SyncTimeCalculator.calculateStartTime(
            config: .reconciliation,
            installTimestamp: 0
        )

        // Should use 1-hour reconciliation interval as fallback
        let expected = now - SyncConfig.reconciliationInterval
        XCTAssertEqual(result, expected, accuracy: 2.0)
    }

    // MARK: - calculateStartDate Tests

    func testCalculateStartDate_returnsCorrectDate() {
        let now = Date().timeIntervalSince1970
        let installTime = now - 3600

        let result = SyncTimeCalculator.calculateStartDate(
            config: .initialSync,
            installTimestamp: installTime
        )

        let expected = Date(timeIntervalSince1970: installTime - SyncConfig.timestampBufferSeconds)
        XCTAssertEqual(result.timeIntervalSince1970, expected.timeIntervalSince1970, accuracy: 1.0)
    }

    // MARK: - buildSyncQuery Tests

    func testBuildSyncQuery_formatsCorrectly() {
        let now = Date().timeIntervalSince1970
        let installTime = now - 3600

        let result = SyncTimeCalculator.buildSyncQuery(
            config: .initialSync,
            installTimestamp: installTime
        )

        let expectedTimestamp = Int(installTime - SyncConfig.timestampBufferSeconds)
        XCTAssertEqual(result, "after:\(expectedTimestamp) -label:spam -label:drafts -label:trash")
    }

    func testBuildSyncQuery_containsRequiredExclusions() {
        let result = SyncTimeCalculator.buildSyncQuery(
            config: .initialSync,
            installTimestamp: Date().timeIntervalSince1970
        )

        XCTAssertTrue(result.contains("-label:spam"))
        XCTAssertTrue(result.contains("-label:drafts"))
        XCTAssertTrue(result.contains("-label:trash"))
        XCTAssertTrue(result.hasPrefix("after:"))
    }

    // MARK: - Config Presets Tests

    func testInitialSyncConfig_hasCorrectValues() {
        let config = SyncTimeCalculator.Config.initialSync

        XCTAssertEqual(config.primaryBuffer, SyncConfig.timestampBufferSeconds)
        XCTAssertEqual(config.installBuffer, SyncConfig.timestampBufferSeconds)
        XCTAssertEqual(config.fallbackWindow, SyncConfig.initialSyncFallbackWindow)
        XCTAssertEqual(config.maxWindow, SyncConfig.initialSyncMaxWindow)
        XCTAssertFalse(config.useLastSyncAsPrimary)
    }

    func testHistoryRecoveryConfig_hasCorrectValues() {
        let config = SyncTimeCalculator.Config.historyRecovery

        XCTAssertEqual(config.primaryBuffer, SyncConfig.recoveryBufferSeconds)
        XCTAssertEqual(config.installBuffer, SyncConfig.timestampBufferSeconds)
        XCTAssertEqual(config.fallbackWindow, SyncConfig.recoveryFallbackWindow)
        XCTAssertNil(config.maxWindow)
        XCTAssertTrue(config.useLastSyncAsPrimary)
    }

    func testReconciliationConfig_hasCorrectValues() {
        let config = SyncTimeCalculator.Config.reconciliation

        XCTAssertEqual(config.primaryBuffer, SyncConfig.timestampBufferSeconds)
        XCTAssertEqual(config.installBuffer, SyncConfig.timestampBufferSeconds)
        XCTAssertEqual(config.fallbackWindow, SyncConfig.reconciliationInterval)
        XCTAssertEqual(config.maxWindow, SyncConfig.maxReconciliationWindow)
        XCTAssertTrue(config.useLastSyncAsPrimary)
    }

    // MARK: - Stored times read as no later than now

    /// A last-sync time and a mailbox start written while the device clock was ahead are
    /// read as no later than `now` (the earlier of the device's time and Gmail's), so a
    /// floor drawn from them cannot start past mail Gmail already had. Only ever earlier.
    ///
    /// Revert-check: either `clampedToNow` call in `SyncTimeCalculator.calculateStartTime`.
    func testStoredTimesAheadOfNow_areReadAsNow() throws {
        let suiteName = "SyncTimeCalculatorTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let now: TimeInterval = 1_800_000_000
        defaults.set(now + 7200, forKey: SyncConfig.lastSuccessfulSyncTimeKey)

        let recovery = SyncTimeCalculator.calculateStartTime(config: .historyRecovery, now: now, defaults: defaults)
        XCTAssertEqual(recovery, now - SyncConfig.recoveryBufferSeconds)

        let reconciliation = SyncTimeCalculator.calculateStartTime(config: .reconciliation, now: now, defaults: defaults)
        XCTAssertEqual(reconciliation, now - SyncConfig.timestampBufferSeconds)

        defaults.set(now + 3600, forKey: SyncConfig.mailboxStartTimestampKey)
        let recoveryWithStart = SyncTimeCalculator.calculateStartTime(config: .historyRecovery, now: now, defaults: defaults)
        XCTAssertEqual(recoveryWithStart, now - SyncConfig.timestampBufferSeconds, "The start's floor is read from now, too")

        defaults.removeObject(forKey: SyncConfig.lastSuccessfulSyncTimeKey)
        let initial = SyncTimeCalculator.calculateStartTime(config: .initialSync, now: now, defaults: defaults)
        XCTAssertEqual(initial, now - SyncConfig.timestampBufferSeconds)
        let installBranch = SyncTimeCalculator.historyRecoveryInstallBranchStartTime(
            newestReceivedInternalDate: nil,
            now: now,
            defaults: defaults
        )
        XCTAssertEqual(installBranch, now - SyncConfig.timestampBufferSeconds)
    }

    /// The clamp only lowers: stored times behind `now` are read as they are, and recovery
    /// stays uncapped.
    func testStoredTimesBehindNow_areReadUnchanged() throws {
        let suiteName = "SyncTimeCalculatorTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let now: TimeInterval = 1_800_000_000
        let lastSync = now - 30 * 86_400
        defaults.set(lastSync, forKey: SyncConfig.lastSuccessfulSyncTimeKey)

        let recovery = SyncTimeCalculator.calculateStartTime(config: .historyRecovery, now: now, defaults: defaults)

        XCTAssertEqual(recovery, lastSync - SyncConfig.recoveryBufferSeconds)
    }

    /// A mailbox start written while the device clock was ahead, with a correct last-sync
    /// time after it in Gmail's time: the start must not raise recovery's floor past the
    /// last sync, or the mail between is skipped (round-1 review of PR 469).
    ///
    /// Revert-check: `min(install, lastSuccessfulSync)` in the last-sync branch of
    /// `SyncTimeCalculator.calculateStartTime`.
    func testMailboxStartAfterTheLastSync_isReadAsTheLastSync() throws {
        let suiteName = "SyncTimeCalculatorTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let now: TimeInterval = 1_800_000_000
        let lastSync = now - 10 * 86_400
        defaults.set(lastSync, forKey: SyncConfig.lastSuccessfulSyncTimeKey)
        defaults.set(lastSync + 23 * 3600, forKey: SyncConfig.mailboxStartTimestampKey)

        let recovery = SyncTimeCalculator.calculateStartTime(config: .historyRecovery, now: now, defaults: defaults)

        XCTAssertEqual(recovery, lastSync - SyncConfig.timestampBufferSeconds)
    }

    /// The reconciliation listing never reaches before the mailbox start's buffer,
    /// even when a device-clock lead would move the primary start before it.
    /// This does not test a rescue fetch's floor:
    /// that fetch path does not exist yet (sync-persist-7).
    func testReconciliationFloor_whenClockLeadExceedsMailboxAge_usesMailboxStartMinusBuffer() throws {
        let suiteName = "SyncTimeCalculatorTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let now: TimeInterval = 1_800_000_000
        let lastSync = now - 3_600
        defaults.set(lastSync, forKey: SyncConfig.lastSuccessfulSyncTimeKey)
        let mailboxStart = lastSync - 600
        defaults.set(mailboxStart, forKey: SyncConfig.mailboxStartTimestampKey)

        let start = SyncTimeCalculator.calculateStartTime(
            config: .reconciliation, now: now, deviceClockLead: 1_200, defaults: defaults
        )

        XCTAssertEqual(start, mailboxStart - SyncConfig.timestampBufferSeconds)
    }

    /// A last-sync time an earlier build stamped with a device clock that is still ahead
    /// is read that much earlier: a clamp to now does not reach it once now has passed it.
    ///
    /// Revert-check: the `deviceClockLead` term in `SyncTimeCalculator.calculateStartTime`.
    func testDeviceClockLead_movesTheLastSyncEarlier() throws {
        let suiteName = "SyncTimeCalculatorTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let now: TimeInterval = 1_800_000_000
        let lastSync = now - 10 * 86_400
        defaults.set(lastSync, forKey: SyncConfig.lastSuccessfulSyncTimeKey)

        let recovery = SyncTimeCalculator.calculateStartTime(
            config: .historyRecovery,
            now: now,
            deviceClockLead: 7200,
            defaults: defaults
        )

        XCTAssertEqual(recovery, lastSync - 7200 - SyncConfig.recoveryBufferSeconds)
    }
}
