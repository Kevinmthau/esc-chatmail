import XCTest
@testable import esc_chatmail

/// `ProcessInstanceLock` on files of the test's own (architecture review 2026-11,
/// mac-platform#2). `flock` locks an open file description, so two descriptors of one file
/// in this process conflict as two processes would; that stands in for the second process.
final class ProcessInstanceLockTests: XCTestCase {
    private var directory: URL!

    private var lockURL: URL {
        directory.appendingPathComponent("test.instance-lock")
    }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProcessInstanceLockTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testAcquire_ofAFileNobodyHolds_holdsItAndCreatesTheFile() throws {
        let acquisition = ProcessInstanceLock.acquire(at: lockURL)

        guard case .acquired(let lock) = acquisition else {
            return XCTFail("Expected the lock, got \(acquisition)")
        }
        withExtendedLifetime(lock) {
            XCTAssertTrue(FileManager.default.fileExists(atPath: lockURL.path))
        }
    }

    /// Revert-check: `LOCK_EX` in `ProcessInstanceLock.acquire` made `LOCK_SH` (both are
    /// acquired).
    func testAcquire_whileAnotherDescriptorHoldsIt_isHeldElsewhere() throws {
        guard case .acquired(let holder) = ProcessInstanceLock.acquire(at: lockURL) else {
            return XCTFail("Positive control: the first acquisition holds the lock")
        }

        withExtendedLifetime(holder) {
            let second = ProcessInstanceLock.acquire(at: lockURL)
            guard case .heldElsewhere = second else {
                return XCTFail("Expected the lock held elsewhere, got \(second)")
            }
        }
    }

    /// The lock goes with its descriptor, as it does when a process ends, however it ends.
    ///
    /// Revert-check: drop `close(descriptor)` from `ProcessInstanceLock.deinit` (the second
    /// acquisition finds it held).
    func testAcquire_afterTheHolderIsGone_holdsItAgain() throws {
        var holder: ProcessInstanceLock?
        if case .acquired(let lock) = ProcessInstanceLock.acquire(at: lockURL) {
            holder = lock
        }
        XCTAssertNotNil(holder, "Positive control: the first acquisition holds the lock")
        holder = nil

        let again = ProcessInstanceLock.acquire(at: lockURL)
        guard case .acquired = again else {
            return XCTFail("Expected the lock again, got \(again)")
        }
    }

    /// The file a crashed or killed process leaves on disk blocks nothing: only a live
    /// descriptor holds the lock, so no launch after a crash exits for a stale lock.
    ///
    /// Revert-check: `O_EXCL` added to `ProcessInstanceLock.acquire`'s `open` flags, as a
    /// marker file would be taken (the leftover file refuses the lock).
    func testAcquire_ofAFileALostProcessLeft_holdsIt() throws {
        try Data("12345".utf8).write(to: lockURL)

        let acquisition = ProcessInstanceLock.acquire(at: lockURL)

        guard case .acquired = acquisition else {
            return XCTFail("Expected the lock, got \(acquisition)")
        }
    }

    /// A file that cannot be opened is no answer about other processes.
    func testAcquire_inADirectoryThatDoesNotExist_isUnavailable() throws {
        let missing = directory.appendingPathComponent("missing", isDirectory: true)
            .appendingPathComponent("test.instance-lock")

        let acquisition = ProcessInstanceLock.acquire(at: missing)

        guard case .unavailable(let code) = acquisition else {
            return XCTFail("Expected no lock, got \(acquisition)")
        }
        XCTAssertEqual(code, ENOENT)
    }
}
