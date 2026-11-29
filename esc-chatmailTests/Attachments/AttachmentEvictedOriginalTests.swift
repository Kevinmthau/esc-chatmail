#if os(iOS)
import XCTest
import CoreData
@testable import esc_chatmail

/// What an attachment whose original the content eviction pass removed answers to the views
/// that draw it and to the uses that need its whole file (`Attachment.needsRedownloadToDraw`,
/// `needsRedownload`, `ForwardAttachmentDownloadPolicy`). Its files are under UUID names in the
/// shared `Attachments` and `Previews` folders (`AttachmentPaths` has no injected root), so the
/// suite is iOS only: on the Mac those folders are the installed app's container.
final class AttachmentEvictedOriginalTests: XCTestCase {
    private var stack: TestCoreDataStack!
    private var context: NSManagedObjectContext!
    private var paths: [String] = []

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack()
        context = stack.newBackgroundContext()
        AttachmentPaths.setupDirectories()
    }

    override func tearDown() {
        for path in paths {
            AttachmentPaths.deleteFile(at: path)
        }
        paths = []
        context = nil
        stack = nil
        super.tearDown()
    }

    /// An evicted original with its preview on disk needs no download to draw, and still needs
    /// one for its whole file: a forward downloads it.
    ///
    /// Revert-check: the `originalEvicted` guard in `Attachment.needsRedownloadToDraw` (the
    /// views download it again as soon as they appear).
    func testEvictedOriginal_withItsPreview_isDrawnWithoutADownload_butAForwardDownloadsIt() throws {
        try context.performAndWait {
            let attachment = try makeAttachment(original: false, preview: true, evicted: true)

            XCTAssertFalse(attachment.needsRedownloadToDraw)
            XCTAssertTrue(attachment.needsRedownload)
            XCTAssertTrue(ForwardAttachmentDownloadPolicy.needsDownload(attachment))
        }
    }

    /// An evicted original whose preview is gone too needs a download to draw.
    ///
    /// Revert-check: the preview's `fileExists` read in `Attachment.needsRedownloadToDraw`.
    func testEvictedOriginal_withItsPreviewGone_needsADownloadToDraw() throws {
        try context.performAndWait {
            let attachment = try makeAttachment(original: false, preview: false, evicted: true)

            XCTAssertTrue(attachment.needsRedownloadToDraw)
        }
    }

    /// An original missing without the marker is drawn as before: downloaded again.
    ///
    /// Revert-check: `needsRedownloadToDraw` answering false for every downloaded row.
    func testMissingOriginal_notEvicted_needsADownloadToDraw_asBefore() throws {
        try context.performAndWait {
            let attachment = try makeAttachment(original: false, preview: true, evicted: false)

            XCTAssertTrue(attachment.needsRedownloadToDraw)
            XCTAssertEqual(attachment.needsRedownloadToDraw, attachment.needsRedownload)
        }
    }

    /// Call inside `context.performAndWait`.
    private func makeAttachment(original: Bool, preview: Bool, evicted: Bool) throws -> Attachment {
        let message = MessageBuilder().withId("evicted-\(UUID().uuidString)").build(in: context)
        let attachmentId = "att-\(UUID().uuidString)"
        let originalPath = AttachmentPaths.originalPath(messageId: message.id, attachmentId: attachmentId, ext: "jpg")
        let previewPath = AttachmentPaths.previewPath(messageId: message.id, attachmentId: attachmentId)
        paths += [originalPath, previewPath]
        if original {
            try Data(repeating: 1, count: 4_000).write(to: XCTUnwrap(AttachmentPaths.fullURL(for: originalPath)))
        }
        if preview {
            try Data(repeating: 2, count: 1_000).write(to: XCTUnwrap(AttachmentPaths.fullURL(for: previewPath)))
        }
        let attachment = AttachmentBuilder()
            .withId(attachmentId)
            .asImage(width: 3_000, height: 2_000)
            .downloaded()
            .withLocalURL(originalPath)
            .withPreviewURL(previewPath)
            .forMessage(message)
            .build(in: context)
        attachment.originalEvicted = evicted
        return attachment
    }
}
#endif
