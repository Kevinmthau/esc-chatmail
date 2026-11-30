#if os(macOS)
import XCTest
@testable import esc_chatmail

/// `MacSingleInstanceGuard` on lock files of the test's own (architecture review 2026-11,
/// mac-platform#2). No test takes the container's own lock (`lockURL`): the installed
/// MushMail holds it while it runs, and a test holding it would make that app exit at the
/// launch it was opened for. Taking the lock and exiting (`takeLockOrExit`) is reached by
/// no test, since it ends the process.
@MainActor
final class MacSingleInstanceGuardTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacSingleInstanceGuardTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// A first launch has no Application Support folder yet.
    ///
    /// Revert-check: drop the `createDirectory` call from `MacSingleInstanceGuard.takeLock`
    /// (no lock, `ENOENT`).
    func testTakeLock_inAFolderNotMadeYet_makesItAndHoldsTheLock() {
        let url = directory.appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("ESCChatmail.instance-lock")

        let outcome = MacSingleInstanceGuard.takeLock(at: url)

        guard case .holdsTheLock(let lock) = outcome else {
            return XCTFail("Expected the lock, got \(outcome)")
        }
        withExtendedLifetime(lock) {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        }
    }

    func testTakeLock_whileAnotherHoldsIt_reportsAnotherProcess() {
        let url = directory.appendingPathComponent("ESCChatmail.instance-lock")
        guard case .holdsTheLock(let holder) = MacSingleInstanceGuard.takeLock(at: url) else {
            return XCTFail("Positive control: the first process holds the lock")
        }

        withExtendedLifetime(holder) {
            let second = MacSingleInstanceGuard.takeLock(at: url)
            guard case .anotherProcessHoldsIt = second else {
                return XCTFail("Expected another process to hold it, got \(second)")
            }
        }
    }

    /// The lock is beside the store, which is what two processes must not share, and in no
    /// folder a sign-out takes out of use, so no cleanup renames it away from a running
    /// process.
    func testLockURL_isBesideTheStore_inNoFolderACleanupRetires() {
        let lockFolder = MacSingleInstanceGuard.lockURL.deletingLastPathComponent().standardizedFileURL

        XCTAssertEqual(lockFolder, CoreDataStack.defaultStoreURL.deletingLastPathComponent().standardizedFileURL)
        XCTAssertNotEqual(MacSingleInstanceGuard.lockURL.lastPathComponent, CoreDataStack.defaultStoreURL.lastPathComponent)
        for retired in RetiredAccountDirectory.accountDirectories() {
            XCTAssertFalse(
                MacSingleInstanceGuard.lockURL.standardizedFileURL.path.hasPrefix(retired.standardizedFileURL.path + "/"),
                "The lock is inside \(retired.lastPathComponent)"
            )
        }
    }

    /// Revert-check: drop the previews term from `MacSingleInstanceGuard.takesTheLock` (a
    /// previews process takes the lock).
    func testTakesTheLock_onlyOutsideTheUnitTestHostAndPreviews() {
        let previews = [MacSingleInstanceGuard.previewsEnvironmentKey: "1"]

        XCTAssertTrue(MacSingleInstanceGuard.takesTheLock(isRunningUnitTests: false, environment: [:]))
        XCTAssertFalse(MacSingleInstanceGuard.takesTheLock(isRunningUnitTests: true, environment: [:]))
        XCTAssertFalse(MacSingleInstanceGuard.takesTheLock(isRunningUnitTests: false, environment: previews))
    }
}
#endif
