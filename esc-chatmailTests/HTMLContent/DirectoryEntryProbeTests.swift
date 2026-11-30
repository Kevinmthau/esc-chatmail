import XCTest
@testable import esc_chatmail

/// `DirectoryEntryProbe`, the first-entry read behind `HTMLContentHandler.hasStoredHTMLFiles`
/// (architecture review 2026-11, concurrency-model#4, step 2). It must answer as the listing it
/// replaced did (`!contentsOfDirectory(at:includingPropertiesForKeys: nil).isEmpty`), because
/// the account-isolation gate resets a store on its answer: a directory it called empty while
/// something was in it would let a sign-in publish over another account's bodies.
///
/// HONEST SCOPE: that it stops at the first entry is not observable from here; these pin its
/// answers.
final class DirectoryEntryProbeTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DirectoryEntryProbe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        try? FileManager.default.removeItem(at: root)
        root = nil
        try super.tearDownWithError()
    }

    /// Revert-check: the `.` and `..` skip in `DirectoryEntryProbe.hasAnyEntry` (dropped, an
    /// empty directory reads as holding something).
    func testHasAnyEntry_answersAsTheListingDid() throws {
        let empty = root.appendingPathComponent("empty", isDirectory: true)
        let oneFile = root.appendingPathComponent("one-file", isDirectory: true)
        let hiddenOnly = root.appendingPathComponent("hidden-only", isDirectory: true)
        let subdirectoryOnly = root.appendingPathComponent("subdirectory-only", isDirectory: true)
        let many = root.appendingPathComponent("many", isDirectory: true)
        for directory in [empty, oneFile, hiddenOnly, subdirectoryOnly, many] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try Data("<p>body</p>".utf8).write(to: oneFile.appendingPathComponent("message.html"))
        try Data().write(to: hiddenOnly.appendingPathComponent(".DS_Store"))
        try FileManager.default.createDirectory(
            at: subdirectoryOnly.appendingPathComponent("inner", isDirectory: true),
            withIntermediateDirectories: true
        )
        for index in 0..<300 {
            try Data().write(to: many.appendingPathComponent("m\(index).html"))
        }

        let expected: [(URL, Bool)] = [
            (empty, false), (oneFile, true), (hiddenOnly, true), (subdirectoryOnly, true), (many, true)
        ]
        for (directory, hasEntry) in expected {
            let listed = try !FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil
            ).isEmpty
            XCTAssertEqual(listed, hasEntry, "The listing's answer for \(directory.lastPathComponent)")
            XCTAssertEqual(try DirectoryEntryProbe.hasAnyEntry(at: directory), hasEntry, directory.lastPathComponent)
        }
    }

    /// Only a missing directory is empty.
    ///
    /// Revert-check: the `ENOENT` branch of `DirectoryEntryProbe.hasAnyEntry` (made to throw,
    /// a missing directory is an error).
    func testHasAnyEntry_missingDirectory_isEmpty() throws {
        XCTAssertFalse(try DirectoryEntryProbe.hasAnyEntry(at: root.appendingPathComponent("absent")))
    }

    /// A path that is a file, or a directory that cannot be read, throws: neither proves
    /// another account's bodies are absent.
    func testHasAnyEntry_unreadableOrNotADirectory_throws() throws {
        let file = root.appendingPathComponent("not-a-directory")
        try Data([1]).write(to: file)
        XCTAssertThrowsError(try DirectoryEntryProbe.hasAnyEntry(at: file))

        let locked = root.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try Data().write(to: locked.appendingPathComponent("message.html"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        XCTAssertThrowsError(try DirectoryEntryProbe.hasAnyEntry(at: locked))
    }
}
