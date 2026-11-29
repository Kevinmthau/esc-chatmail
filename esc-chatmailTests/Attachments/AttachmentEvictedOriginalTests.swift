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

    /// Only a row whose original is gone and whose preview is on disk is restored as an evicted
    /// original. One whose original is back on disk with the marker still set is not, so a
    /// download of it is an ordinary one.
    ///
    /// Revert-check: the original's `fileExists` read in
    /// `Attachment.isEvictedOriginalBesideItsPreview` (the row with its original on disk reads
    /// as one to restore).
    func testIsEvictedOriginalBesideItsPreview_needsTheOriginalGone() throws {
        try context.performAndWait {
            let restorable = try makeAttachment(original: false, preview: true, evicted: true)
            let originalBack = try makeAttachment(original: true, preview: true, evicted: true)

            XCTAssertTrue(restorable.isEvictedOriginalBesideItsPreview)
            XCTAssertFalse(originalBack.isEvictedOriginalBesideItsPreview)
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

    /// The grid's attachments past its sixth cell, which have no view to ask, are downloaded as
    /// the grid appears only where drawing them needs a download: an evicted original beside its
    /// preview is drawn from the preview and is not, a queued attachment is.
    ///
    /// Revert-check: the `needsRedownloadToDraw` term in
    /// `AttachmentGrid.overflowAttachmentsToDownload` (asked as `needsRedownload`, or left to
    /// `downloadAttachmentIfNeeded`, the evicted original is downloaded in full).
    @MainActor
    func testOverflowAttachmentsToDownload_evictedOriginalBesideItsPreview_isNotDownloaded() throws {
        let viewContext = stack.makeMainQueueViewContext()
        let message = MessageBuilder().withId("evicted-grid-\(UUID().uuidString)").build(in: viewContext)
        var attachments: [Attachment] = []
        for index in 0..<6 {
            attachments.append(
                AttachmentBuilder()
                    .withId("att-shown-\(index)-\(UUID().uuidString)")
                    .asImage(width: 3_000, height: 2_000)
                    .queued()
                    .forMessage(message)
                    .build(in: viewContext)
            )
        }
        let evictedID = "att-evicted-\(UUID().uuidString)"
        let evictedOriginalPath = AttachmentPaths.originalPath(messageId: message.id, attachmentId: evictedID, ext: "jpg")
        let evictedPreviewPath = AttachmentPaths.previewPath(messageId: message.id, attachmentId: evictedID)
        paths += [evictedOriginalPath, evictedPreviewPath]
        try Data(repeating: 2, count: 1_000).write(to: XCTUnwrap(AttachmentPaths.fullURL(for: evictedPreviewPath)))
        let evicted = AttachmentBuilder()
            .withId(evictedID)
            .asImage(width: 3_000, height: 2_000)
            .downloaded()
            .withLocalURL(evictedOriginalPath)
            .withPreviewURL(evictedPreviewPath)
            .forMessage(message)
            .build(in: viewContext)
        evicted.originalEvicted = true
        let queued = AttachmentBuilder()
            .withId("att-queued-\(UUID().uuidString)")
            .asImage(width: 3_000, height: 2_000)
            .queued()
            .forMessage(message)
            .build(in: viewContext)
        attachments += [evicted, queued]

        let overflow = AttachmentGrid.overflowAttachmentsToDownload(attachments)

        XCTAssertEqual(overflow.map(\.objectID), [queued.objectID])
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
