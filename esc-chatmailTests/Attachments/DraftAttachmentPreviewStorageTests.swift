import XCTest
import UniformTypeIdentifiers
@testable import esc_chatmail

/// A draft's preview that is its original's own bytes is a clone of the original's file, never
/// the bytes written again (architecture review 2026-11, attachments-storage-disk#3).
final class DraftAttachmentPreviewStorageTests: XCTestCase {
    private var pathsToRemove: [String] = []

    override func setUp() {
        super.setUp()
        AttachmentPaths.setupDirectories()
    }

    override func tearDown() {
        pathsToRemove.forEach { AttachmentPaths.deleteFile(at: $0) }
        pathsToRemove = []
        super.tearDown()
    }

    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var _writes: [String] = []
        private var _clones: [[String]] = []
        var writes: [String] { lock.withLock { _writes } }
        var clones: [[String]] { lock.withLock { _clones } }
        func recordWrite(_ path: String) { lock.withLock { _writes.append(path) } }
        func recordClone(_ source: String, _ destination: String) { lock.withLock { _clones.append([source, destination]) } }
    }

    /// A draft's original on disk, as each picker stores it before its preview.
    private func storeOriginal(_ data: Data, ext: String) throws -> (originalPath: String, previewPath: String) {
        let localID = "local_\(UUID().uuidString)"
        let originalPath = AttachmentPaths.originalPath(idOrUUID: localID, ext: ext)
        let previewPath = AttachmentPaths.previewPath(idOrUUID: localID)
        pathsToRemove.append(contentsOf: [originalPath, previewPath])
        XCTAssertTrue(AttachmentPaths.saveData(data, to: originalPath))
        return (originalPath, previewPath)
    }

    // Revert-check: the `.original` case in `DraftAttachmentImport.storePreview`. Write the
    // original's bytes again through `writeData`, as the pickers did with `generateThumbnail`,
    // and the preview shares no blocks with the original.
    func testStorePreview_ofAnImageWithinTheLimit_isACloneOfTheOriginal() throws {
        let png = try TestImageData.encoded(as: .png, pixelSizes: [CGSize(width: 40, height: 30)])
        let paths = try storeOriginal(png, ext: "png")
        let calls = Calls()

        let stored = DraftAttachmentImport.storePreview(
            of: png,
            mimeType: "image/png",
            originalPath: paths.originalPath,
            previewPath: paths.previewPath,
            writeData: { data, path in
                calls.recordWrite(path)
                return AttachmentPaths.saveData(data, to: path)
            },
            storeClone: { source, destination in
                calls.recordClone(source, destination)
                return AttachmentPaths.storeClone(ofFileAt: source, at: destination)
            }
        )

        XCTAssertEqual(stored, paths.previewPath)
        XCTAssertEqual(calls.clones, [[paths.originalPath, paths.previewPath]])
        XCTAssertEqual(calls.writes, [])
        XCTAssertEqual(AttachmentPaths.loadData(from: paths.previewPath), png)
        XCTAssertEqual(APFSCloneProbe.mayShareBlocks(try XCTUnwrap(AttachmentPaths.fullURL(for: paths.previewPath))), true)
    }

    func testStorePreview_ofALargerImage_writesItsThumbnail() throws {
        let png = try TestImageData.encoded(as: .png, pixelSizes: [CGSize(width: 2_000, height: 1_000)])
        let paths = try storeOriginal(png, ext: "png")
        let calls = Calls()

        let stored = DraftAttachmentImport.storePreview(
            of: png,
            mimeType: "image/png",
            originalPath: paths.originalPath,
            previewPath: paths.previewPath,
            writeData: { data, path in
                calls.recordWrite(path)
                return AttachmentPaths.saveData(data, to: path)
            },
            storeClone: { source, destination in
                calls.recordClone(source, destination)
                return AttachmentPaths.storeClone(ofFileAt: source, at: destination)
            }
        )

        XCTAssertEqual(stored, paths.previewPath)
        XCTAssertEqual(calls.writes, [paths.previewPath])
        XCTAssertEqual(calls.clones, [])
        let preview = try XCTUnwrap(AttachmentPaths.loadData(from: paths.previewPath))
        XCTAssertEqual(TestImageData.pixelSizes(of: preview).first.map { max($0.width, $0.height) }, 1_600)
    }

    // Revert-check: the `AttachmentPaths.deleteFile(at: previewPath)` after a failed store in
    // `DraftAttachmentImport.storePreview`. Without it a clone cut short could be left at the
    // preview's path for a picker that recorded none.
    func testStorePreview_whoseStoreFails_answersNil_andLeavesNoFile() throws {
        let png = try TestImageData.encoded(as: .png, pixelSizes: [CGSize(width: 40, height: 30)])
        let paths = try storeOriginal(png, ext: "png")

        let stored = DraftAttachmentImport.storePreview(
            of: png,
            mimeType: "image/png",
            originalPath: paths.originalPath,
            previewPath: paths.previewPath,
            storeClone: { _, destination in
                // A store that left something behind before it failed.
                _ = AttachmentPaths.saveData(Data("cut short".utf8), to: destination)
                return .failed
            }
        )

        XCTAssertNil(stored)
        XCTAssertNil(AttachmentPaths.loadData(from: paths.previewPath))
    }

    func testStorePreview_ofAFileWithNoPreview_storesNothing() throws {
        let text = Data("plain text".utf8)
        let paths = try storeOriginal(text, ext: "txt")

        XCTAssertNil(DraftAttachmentImport.storePreview(
            of: text,
            mimeType: "text/plain",
            originalPath: paths.originalPath,
            previewPath: paths.previewPath
        ))
        XCTAssertNil(AttachmentPaths.loadData(from: paths.previewPath))
    }

    /// The pickers are views, so their use of the helper is pinned from source.
    ///
    /// Revert-check: put `ImageProcessor.generateThumbnail` and `AttachmentPaths.saveData` back
    /// in one picker's preview step.
    func testComposePickers_storeTheirPreviewsThroughTheHelper() throws {
        for path in [
            "esc-chatmail/Views/Components/AttachmentPicker.swift",
            "esc-chatmail/Views/Compose/ComposeInputBar.swift",
            "esc-chatmail/Views/Components/DocumentAttachmentImporter.swift",
        ] {
            let source = try repositorySource(path)
            XCTAssertEqual(source.components(separatedBy: "DraftAttachmentImport.storePreview(").count - 1, 1, path)
            XCTAssertFalse(source.contains("generateThumbnail("), path)
        }
    }
}
