import XCTest
@testable import esc_chatmail

/// What the foreground does before it opens a store that would migrate (architecture review
/// 2026-11, coredata-stack#3 step 5): the free-space floor (`StoreMigrationSpaceFloor`), the
/// plan (`ForegroundStoreLoadPolicy`), the launch screen's words, and the background time
/// held while it runs (`StoreUpdateBackgroundTime`).
@MainActor
final class ForegroundStoreUpdateTests: XCTestCase {
    private static let mb: Int64 = 1024 * 1024

    // MARK: - Free-space floor

    // Revert-check: dropping the store's or the log's bytes from
    // `StoreMigrationSpaceFloor.requiredBytes(storeFileBytes:writeAheadLogBytes:)`.
    func testFloor_isTheStoreAndItsLogPlusTheLowStorageThreshold() {
        XCTAssertEqual(
            StoreMigrationSpaceFloor.requiredBytes(storeFileBytes: 900 * Self.mb, writeAheadLogBytes: 40 * Self.mb),
            940 * Self.mb + StoreVolumeFreeSpace.lowStorageThresholdBytes
        )
    }

    func testFloor_readsTheFilesSizes_andAMissingOneCountsAsNothing() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ForegroundStoreUpdateTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storeURL = directory.appendingPathComponent("ESCChatmail.sqlite")
        try Data(count: 4_096).write(to: storeURL)

        XCTAssertEqual(
            StoreMigrationSpaceFloor.requiredBytes(forStoreAt: storeURL),
            4_096 + StoreVolumeFreeSpace.lowStorageThresholdBytes
        )
        try Data(count: 1_024).write(to: URL(fileURLWithPath: storeURL.path + "-wal"))
        XCTAssertEqual(
            StoreMigrationSpaceFloor.requiredBytes(forStoreAt: storeURL),
            5_120 + StoreVolumeFreeSpace.lowStorageThresholdBytes
        )
    }

    // Revert-check: `StoreMigrationSpaceFloor.admits` refusing an unknown reading (a failed
    // read would then keep every migration from starting).
    func testFloor_unknownReadingAdmits_andBelowTheFloorRefuses() {
        XCTAssertTrue(StoreMigrationSpaceFloor.admits(availableBytes: nil, requiredBytes: 1_000))
        XCTAssertTrue(StoreMigrationSpaceFloor.admits(availableBytes: 1_000, requiredBytes: 1_000))
        XCTAssertFalse(StoreMigrationSpaceFloor.admits(availableBytes: 999, requiredBytes: 1_000))
    }

    // MARK: - Plan

    // Revert-check: the `guard case .needsMigration` in `ForegroundStoreLoadPolicy.plan`
    // (every load is then announced as an update and held), and the floor check after it
    // (a migration then starts below its floor).
    func testPlan_migratesOnlyWhatNeedsIt_andRefusesBelowTheFloor() {
        let needsMigration = StoreMigrationPreflight.Verdict.needsMigration(storeOrdinal: 8, storeIdentifier: "store")

        XCTAssertEqual(
            ForegroundStoreLoadPolicy.plan(verdict: needsMigration, requiredBytes: { 1_000 }, availableBytes: { 5_000 }),
            .load(migrates: true)
        )
        XCTAssertEqual(
            ForegroundStoreLoadPolicy.plan(verdict: needsMigration, requiredBytes: { 1_000 }, availableBytes: { nil }),
            .load(migrates: true)
        )
        XCTAssertEqual(
            ForegroundStoreLoadPolicy.plan(verdict: needsMigration, requiredBytes: { 1_000 }, availableBytes: { 400 }),
            .refuseForSpace(StoreMigrationSpaceRefusal(requiredBytes: 1_000, availableBytes: 400))
        )
        for verdict: StoreMigrationPreflight.Verdict in [
            .noStore, .compatible(storeIdentifier: "store"), .newer(storeOrdinal: 10, storeIdentifier: nil), .unreadable
        ] {
            XCTAssertEqual(
                ForegroundStoreLoadPolicy.plan(verdict: verdict, requiredBytes: { 1_000 }, availableBytes: { 400 }),
                .load(migrates: false),
                "\(verdict)"
            )
        }
    }

    // MARK: - Launch screen

    // Revert-check: the `StoreMigrationSpaceRefusal` check in
    // `AppLoadingPolicy.storeLoadFailureKind` (the refusal then reads as the generic full
    // disk, or as an unrecognized failure, and never says how much the update needs).
    func testNotice_spaceRefusal_namesTheShortfall_andOffersNoReset() {
        let refusal = StoreMigrationSpaceRefusal(requiredBytes: 1_200 * Self.mb, availableBytes: 700 * Self.mb)

        let kind = AppLoadingPolicy.storeLoadFailureKind(for: refusal, availableCapacityBytes: 700 * Self.mb)
        let notice = AppLoadingPolicy.storeLoadFailureNotice(
            for: kind,
            resetEligibleFailureCount: AppLoadingPolicy.mailboxResetFailureThreshold,
            isFreeSpaceKnown: true
        )

        XCTAssertEqual(kind, .insufficientStorageForUpdate(shortfallBytes: 500 * Self.mb))
        XCTAssertTrue(
            notice.message.contains(ByteCountFormatter.string(fromByteCount: 500 * Self.mb, countStyle: .file)),
            notice.message
        )
        XCTAssertFalse(notice.offersMailboxReset, "Freeing space keeps the mailbox; a reset never helps here")
        XCTAssertFalse(AppLoadingPolicy.offersResetPastThreshold(kind))
    }

    // Revert-check: the `>= 2` in `AppLoadingPolicy.notice(_:for:recordedFailureCount:)`
    // (the first failure then says it has failed once before), and the `.migrationFailed`
    // guard (a newer version's store, which fails every time by design, would count too).
    func testNotice_migrationThatFailedBefore_saysHowManyTimes_andNothingElseDoes() {
        let migrationFailed = AppLoadingPolicy.storeLoadFailureNotice(
            for: .migrationFailed,
            resetEligibleFailureCount: 1,
            isFreeSpaceKnown: true
        )
        let newer = AppLoadingPolicy.storeLoadFailureNotice(
            for: .storeFromNewerVersion,
            resetEligibleFailureCount: 1,
            isFreeSpaceKnown: true
        )

        XCTAssertTrue(
            AppLoadingPolicy.notice(migrationFailed, for: .migrationFailed, recordedFailureCount: 3).message
                .hasSuffix(" The update has failed 3 times on this device.")
        )
        XCTAssertEqual(AppLoadingPolicy.notice(migrationFailed, for: .migrationFailed, recordedFailureCount: 1), migrationFailed)
        XCTAssertEqual(AppLoadingPolicy.notice(migrationFailed, for: .migrationFailed, recordedFailureCount: nil), migrationFailed)
        XCTAssertEqual(AppLoadingPolicy.notice(newer, for: .storeFromNewerVersion, recordedFailureCount: 5), newer)
    }

    // Revert-check: the `AppLoadingPolicy.notice(_:for:recordedFailureCount:)` call in
    // `AppLoadingModel.showStoreLoadFailure` (the screen then never reads the record).
    func testLoadingModel_failedMigration_readsTheRecordsCount() {
        let model = AppLoadingModel(
            requestRetry: {},
            availableCapacityBytes: { 50 * 1024 * 1024 * 1024 },
            isProtectedDataAvailable: { true },
            recordedFailureCount: { 2 }
        )

        model.showStoreLoadFailure(PersistentStoreLoadError.migrationFailed(CocoaError(.migration)))

        XCTAssertTrue(model.storeLoadFailure?.message.contains("failed 2 times") == true, model.storeLoadFailure?.message ?? "nil")
    }

    // Revert-check: the build comparison in `StoreLoadFailureRecord.failureCountForThisBuild`
    // (another build's count, which a fixed migration makes stale, would be shown).
    func testRecord_failureCountForThisBuild_isThisBuildsOnly() throws {
        let suiteName = "ForegroundStoreUpdateTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let thisBuild = StoreLoadFailureRecord(defaults: defaults, buildVersion: "200")
        XCTAssertNil(thisBuild.failureCountForThisBuild())
        thisBuild.recordFailure(storeIdentifier: "store", kind: .migrationFailed, storeModelOrdinal: 8, buildModelOrdinal: 9, error: CocoaError(.migration))
        thisBuild.recordFailure(storeIdentifier: "store", kind: .migrationFailed, storeModelOrdinal: 8, buildModelOrdinal: 9, error: CocoaError(.migration))

        XCTAssertEqual(thisBuild.failureCountForThisBuild(), 2)
        XCTAssertNil(StoreLoadFailureRecord(defaults: defaults, buildVersion: "201").failureCountForThisBuild())
    }

    func testLoadingModel_updatingState_isSetAndCleared() {
        let model = AppLoadingModel(requestRetry: {})

        model.setUpdatingStore(true)
        XCTAssertTrue(model.isUpdatingStore)
        model.setUpdatingStore(false)
        XCTAssertFalse(model.isUpdatingStore)
    }

    // MARK: - Background time

    // Revert-check: the `activeGrants.removeValue` guard in `StoreUpdateBackgroundTime.end`
    // (a second end then ends the platform grant twice).
    func testBackgroundTime_heldUntilEnded_andEndedOnce() {
        let grants = StoreUpdateGrantRecorder()
        let time = StoreUpdateBackgroundTime(provider: grants)

        let end = time.begin()
        XCTAssertTrue(time.isUpdating)
        XCTAssertEqual(grants.begun, 1)
        end()
        end()

        XCTAssertFalse(time.isUpdating)
        XCTAssertEqual(grants.ended, 1)
    }

    /// An expired grant is ended at once, and the update counts as no longer holding time,
    /// though the migration itself goes on: a quit hold then does not wait for it.
    ///
    /// Revert-check: the `onExpiration` handler passed to the provider in
    /// `StoreUpdateBackgroundTime.begin` (an expired grant then stays held, which UIKit
    /// answers by killing the process).
    func testBackgroundTime_expiration_endsTheGrantAtOnce_andALaterEndDoesNothing() {
        let grants = StoreUpdateGrantRecorder()
        let time = StoreUpdateBackgroundTime(provider: grants)
        let end = time.begin()

        grants.expireAll()

        XCTAssertEqual(grants.ended, 1)
        XCTAssertFalse(time.isUpdating)
        end()
        XCTAssertEqual(grants.ended, 1)
    }

    func testBackgroundTime_twoUpdates_holdUntilBothEnd() {
        let grants = StoreUpdateGrantRecorder()
        let time = StoreUpdateBackgroundTime(provider: grants)

        let first = time.begin()
        let second = time.begin()
        first()
        XCTAssertTrue(time.isUpdating)
        second()

        XCTAssertFalse(time.isUpdating)
        XCTAssertEqual(grants.ended, 2)
    }
}
