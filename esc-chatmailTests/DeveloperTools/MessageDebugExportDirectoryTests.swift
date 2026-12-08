import XCTest
@testable import esc_chatmail

/// Developer Tools' temporary files: one folder per sheet, removed when it closes, when stale,
/// and at sign-out. Every test works in a temporary directory of its own.
final class MessageDebugExportDirectoryTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MessageDebugExportDirectoryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        root = nil
        try super.tearDownWithError()
    }

    func testWriteThenRemove_removesTheFolderAndItsFiles() throws {
        let folder = try MessageDebugExportDirectory.makeFolder(in: root)
        let file = try MessageDebugExportDirectory.write(Data("x".utf8), named: "original.eml", in: folder)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))

        MessageDebugExportDirectory.remove(folder)

        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    /// `remove` touches only folders under `MessageDebugExports`.
    func testRemove_folderOutsideTheExports_isLeftAlone() throws {
        let other = root.appendingPathComponent("Other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)

        MessageDebugExportDirectory.remove(other)

        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
    }

    func testMakeFolder_removesFoldersOlderThanTheStaleAge() throws {
        let old = try MessageDebugExportDirectory.makeFolder(in: root)

        let fresh = try MessageDebugExportDirectory.makeFolder(
            in: root,
            now: Date().addingTimeInterval(MessageDebugExportDirectory.staleAge + 60)
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
    }

    func testRemoveAll_removesEveryExport() throws {
        _ = try MessageDebugExportDirectory.makeFolder(in: root)
        _ = try MessageDebugExportDirectory.makeFolder(in: root)

        MessageDebugExportDirectory.removeAll(in: root)

        XCTAssertFalse(FileManager.default.fileExists(atPath: MessageDebugExportDirectory.parent(in: root).path))
    }

    func testSanitized_pathSeparatorsAndLeadingDots_areRemoved() {
        XCTAssertEqual(MessageDebugExportDirectory.sanitized("../a/b:c.zip"), "-a-b-c.zip")
        XCTAssertEqual(MessageDebugExportDirectory.sanitized("..."), "export")
    }

    // MARK: - Developer Mode

    func testDeveloperMode_absentKey_isOff_andPersistsWhenSet() throws {
        let suite = "DeveloperModeTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertFalse(DeveloperModePreferences.isEnabled(in: defaults))
        DeveloperModePreferences.setEnabled(true, in: defaults)
        XCTAssertTrue(DeveloperModePreferences.isEnabled(in: defaults))
        XCTAssertTrue(defaults.bool(forKey: "settingsApp.developerMode"), "The key the Settings app writes")
    }
}
