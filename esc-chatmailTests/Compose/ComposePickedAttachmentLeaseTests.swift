import CoreData
import XCTest
@testable import esc_chatmail

/// A file the user picks into a compose draft is the draft's until send or discard
/// (architecture review 2026-11, outbound-and-actions#5). Only forward and recovered copies
/// were leased, so a picked photo or document was kept only by the orphan file sweep's hour of
/// grace and by a stored row naming it: a sheet open past the hour lost its files, and a row an
/// unrelated save of the view context stored with no owner was deleted by the daily row sweep.
///
/// HONEST SCOPE: the file sweep's own steps (its snapshot of stored paths and its age check)
/// are not run; these call its removal step, which is where the lease is asked.
@MainActor
final class ComposePickedAttachmentLeaseTests: XCTestCase {
    /// A placeholder added before its files exist, as the photo import and the document
    /// importer add one, whose files are then written and named on its row, keeps them through
    /// the sweep's removal past the hour of grace. A file named for a placeholder nobody holds
    /// is removed.
    ///
    /// Revert-check: drop `protectDraftFiles(of:)` from `ComposeAttachmentManager.addAttachment`,
    /// or the `fileStems` check from `AttachmentDownloader.removeOrphanedFile`: both of the
    /// draft's files are removed.
    func testPickedAttachment_filesWrittenAfterItWasAdded_surviveTheFileSweepPastTheHour() throws {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let leases = ComposeAttachmentLeaseRegistry()
        let manager = ComposeAttachmentManager(viewContext: context, leaseRegistry: leases)
        let localID = "local_\(UUID().uuidString)"
        let placeholder = makePlaceholder(id: localID, in: context)
        manager.addAttachment(placeholder)

        AttachmentPaths.setupDirectories()
        let originalPath = AttachmentPaths.originalPath(idOrUUID: localID, ext: "jpg")
        let previewPath = AttachmentPaths.previewPath(idOrUUID: localID)
        let strayPath = AttachmentPaths.originalPath(idOrUUID: "local_\(UUID().uuidString)", ext: "jpg")
        defer {
            for path in [originalPath, previewPath, strayPath] { AttachmentPaths.deleteFile(at: path) }
        }
        XCTAssertTrue(AttachmentPaths.saveData(Data("photo".utf8), to: originalPath))
        XCTAssertTrue(AttachmentPaths.saveData(Data("preview".utf8), to: previewPath))
        XCTAssertTrue(AttachmentPaths.saveData(Data("stray".utf8), to: strayPath))
        placeholder.localURL = originalPath
        placeholder.previewURL = previewPath
        // Older than the sweep's hour of grace, which would not keep them.
        for path in [originalPath, previewPath, strayPath] {
            try age(path, by: 2 * 60 * 60)
        }

        for path in [originalPath, previewPath] {
            let url = try XCTUnwrap(AttachmentPaths.fullURL(for: path))
            AttachmentDownloader.removeOrphanedFile(at: url, relativePath: path, leases: leases)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "The draft keeps \(path)")
        }
        let strayURL = try XCTUnwrap(AttachmentPaths.fullURL(for: strayPath))
        AttachmentDownloader.removeOrphanedFile(at: strayURL, relativePath: strayPath, leases: leases)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: strayURL.path),
            "Positive control: the sweep removes a file no draft holds"
        )
        XCTAssertEqual(placeholder.localURL, originalPath, "Positive control: the draft still names its file")
    }

    /// The placeholder's row, stored with no owner by an unrelated save of the view context,
    /// survives the daily row sweep while the draft holds it; an orphan row nobody holds is
    /// deleted.
    ///
    /// Revert-check: drop `protectDraftFiles(of:)` from `ComposeAttachmentManager.addAttachment`
    /// (the draft's row is deleted).
    func testPickedAttachment_rowStoredWithNoOwner_survivesTheRowSweep() throws {
        let stack = TestCoreDataStack(storeKind: .sqlite)
        let context = stack.makeMainQueueViewContext()
        let leases = ComposeAttachmentLeaseRegistry()
        let manager = ComposeAttachmentManager(viewContext: context, leaseRegistry: leases)
        let placeholder = makePlaceholder(id: "local_\(UUID().uuidString)", in: context)
        manager.addAttachment(placeholder)
        let abandoned = AttachmentBuilder().withId("local_abandoned-\(UUID().uuidString)").build(in: context)
        try context.save()
        let placeholderID = placeholder.objectID
        let abandonedID = abandoned.objectID

        let cleanupContext = stack.newBackgroundContext()
        let deleted = try cleanupContext.performAndWait {
            try DatabaseMaintenanceService.deleteOrphanedAttachments(in: cleanupContext, leases: leases)
        }

        XCTAssertTrue(deleted.contains(abandonedID), "Positive control: the sweep deletes an orphan nobody holds")
        XCTAssertFalse(deleted.contains(placeholderID))
    }

    /// Leasing an attachment again adds to what its lease protects: a forward's copy is leased
    /// with both its paths before it is added, and adding it, with no preview named on its row,
    /// keeps the preview's path.
    ///
    /// Revert-check: assign the paths again in `ComposeAttachmentLeaseRegistry.protect` instead
    /// of `formUnion` (the preview's path is no longer protected).
    func testProtect_again_keepsThePathsAlreadyProtected() {
        let leases = ComposeAttachmentLeaseRegistry()
        let session = UUID()

        leases.protect(sessionID: session, attachmentID: "local_a", filePaths: ["Attachments/a.pdf", "Previews/a.jpg"])
        leases.protect(sessionID: session, attachmentID: "local_a", filePaths: ["Attachments/a.pdf"])

        XCTAssertEqual(
            leases.withProtectedResources { $0.filePaths },
            ["Attachments/a.pdf", "Previews/a.jpg"]
        )
    }

    private func makePlaceholder(id: String, in context: NSManagedObjectContext) -> Attachment {
        let placeholder = Attachment(context: context)
        placeholder.id = id
        placeholder.filename = "photo.jpg"
        placeholder.mimeType = "image/jpeg"
        placeholder.stateRaw = Attachment.State.queued.rawValue
        return placeholder
    }

    private func age(_ path: String, by interval: TimeInterval) throws {
        let url = try XCTUnwrap(AttachmentPaths.fullURL(for: path))
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-interval)],
            ofItemAtPath: url.path
        )
    }
}
