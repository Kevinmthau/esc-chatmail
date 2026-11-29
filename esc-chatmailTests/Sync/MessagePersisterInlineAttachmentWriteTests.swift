import XCTest
import CoreData
import UniformTypeIdentifiers
@testable import esc_chatmail

/// A synthesized inline part whose bytes cannot be written when its message is stored
/// (architecture review 2026-11, attachments-storage-disk#5). Fixtures and the persister run on
/// a main-queue context, as in `MessagePersisterUpdateTests`.
@MainActor
final class MessagePersisterInlineAttachmentWriteTests: XCTestCase {
    private var testStack: TestCoreDataStack!
    private var context: NSManagedObjectContext!
    private var persister: MessagePersister!

    override func setUp() {
        super.setUp()
        testStack = TestCoreDataStack()
        context = testStack.makeMainQueueViewContext()
        persister = MessagePersister(photoPrefetcher: { _ in })
        AttachmentPaths.setupDirectories()
    }

    override func tearDown() {
        persister = nil
        context = nil
        testStack = nil
        super.tearDown()
    }

    // Revert-check: the deleted `context.delete(attachment)` in
    // `MessagePersister.createAttachment`. Put it back and the message is stored with no row for
    // its inline image, which nothing recreates: the recovery needs the row.
    func testCreateNewMessage_inlinePartThatCannotBeWritten_keepsAQueuedRowWithNoFile() async throws {
        let messageID = "inline-write-failure-\(UUID().uuidString)"
        let attachmentID = "local_inline_write_failure"
        let inlineImageData = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2foAAAAASUVORK5CYII="))
        // A real failed write: a directory, with a file in it, where the part would go.
        let blockedURL = try XCTUnwrap(AttachmentPaths.fullURL(for: AttachmentPaths.originalPath(
            messageId: messageID,
            attachmentId: attachmentID,
            ext: "png"
        )))
        try FileManager.default.createDirectory(at: blockedURL, withIntermediateDirectories: false)
        try Data("in the way".utf8).write(to: blockedURL.appendingPathComponent("occupant"))
        defer { try? FileManager.default.removeItem(at: blockedURL) }

        var headers = ProcessedHeaders()
        headers.subject = "Inline attachment"
        headers.from = "Sender <sender@example.com>"
        headers.to = [EmailAddress(email: "recipient@example.com", displayName: nil)]
        headers.isFromMe = false
        let processedMessage = ProcessedMessage(
            id: messageID,
            gmThreadId: "thread-\(messageID)",
            snippet: "See image",
            cleanedSnippet: "See image",
            internalDate: Date(),
            headers: headers,
            htmlBody: nil,
            plainTextBody: "See image",
            labelIds: ["INBOX"],
            isUnread: true,
            isNewsletter: false,
            hasAttachments: true,
            attachmentInfo: [
                AttachmentInfo(
                    id: attachmentID,
                    filename: "inline.png",
                    mimeType: "image/png",
                    size: inlineImageData.count,
                    contentId: "inline-write-failure",
                    inlineData: inlineImageData
                )
            ]
        )

        try await persister.createNewMessage(
            processedMessage,
            labelIds: nil,
            myAliases: [normalizedEmail("recipient@example.com")],
            in: context
        )

        let request = Message.fetchRequest()
        request.predicate = NSPredicate(format: "id == %@", messageID)
        request.fetchLimit = 1
        let savedMessage = try XCTUnwrap(context.fetch(request).first)
        XCTAssertEqual(savedMessage.attachmentsArray.count, 1)
        let attachment = try XCTUnwrap(savedMessage.attachmentsArray.first)
        XCTAssertEqual(attachment.id, attachmentID)
        XCTAssertEqual(attachment.state, .queued)
        XCTAssertNil(attachment.localURL)
        XCTAssertNil(attachment.previewURL)
        XCTAssertEqual(attachment.contentId, "inline-write-failure")
    }

    /// An inline part whose write finds no room throws the body's out-of-space failure before
    /// anything is inserted, as a body that finds no room does: the run aborts and the message is
    /// fetched again later, never stored without its part's bytes.
    ///
    /// Revert-check: the `throw abortForRoom()` for the original in
    /// `MessagePersister.writeInlineParts` (written `continue`, the message is stored and its
    /// part is left queued).
    func testCreateNewMessage_inlinePartThatFindsNoRoom_throwsOutOfSpace_andInsertsNothing() async throws {
        let messageID = "inline-no-room-\(UUID().uuidString)"
        let persister = MessagePersister(
            writeInlinePartFile: { _, _ in .outOfSpace },
            photoPrefetcher: { _ in }
        )
        let inlineImageData = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2foAAAAASUVORK5CYII="))

        do {
            try await persister.createNewMessage(
                makeInlineMessage(id: messageID, attachmentID: "local_inline_no_room", data: inlineImageData, mimeType: "image/png", filename: "inline.png"),
                labelIds: nil,
                myAliases: [normalizedEmail("recipient@example.com")],
                in: context
            )
            XCTFail("the message was stored without its inline part's bytes")
        } catch let failure as MessageBodyWriteFailure {
            XCTAssertEqual(failure, .outOfSpace)
        }

        let request = Message.fetchRequest()
        request.predicate = NSPredicate(format: "id == %@", messageID)
        XCTAssertEqual(try context.count(for: request), 0)
    }

    /// A preview that finds no room takes the original written before it with it: the failure
    /// leaves no file of the message behind.
    ///
    /// Revert-check: the `createdPaths` removal in `MessagePersister.writeInlineParts`' abort
    /// (the original stays on disk).
    func testCreateNewMessage_previewThatFindsNoRoom_removesTheOriginalItWrote() async throws {
        let messageID = "inline-preview-no-room-\(UUID().uuidString)"
        let attachmentID = "local_inline_preview_no_room"
        let originalPath = AttachmentPaths.originalPath(messageId: messageID, attachmentId: attachmentID, ext: "jpg")
        defer {
            AttachmentPaths.deleteFile(at: originalPath)
            AttachmentPaths.deleteFile(at: AttachmentPaths.previewPath(messageId: messageID, attachmentId: attachmentID))
        }
        let persister = MessagePersister(
            writeInlinePartFile: { data, path in
                path == originalPath ? AttachmentPaths.writeData(data, to: path) : .outOfSpace
            },
            photoPrefetcher: { _ in }
        )
        // Wider than 1,600 px, so its preview is an encoded thumbnail, written by the writer.
        let photo = try TestImageData.encoded(as: .jpeg, pixelSizes: [CGSize(width: 2_000, height: 20)])

        do {
            try await persister.createNewMessage(
                makeInlineMessage(id: messageID, attachmentID: attachmentID, data: photo, mimeType: "image/jpeg", filename: "photo.jpg"),
                labelIds: nil,
                myAliases: [normalizedEmail("recipient@example.com")],
                in: context
            )
            XCTFail("the message was stored though its preview found no room")
        } catch let failure as MessageBodyWriteFailure {
            XCTAssertEqual(failure, .outOfSpace)
        }

        XCTAssertNil(AttachmentPaths.loadData(from: originalPath))
    }

    /// The abort removes only the files it made: one already at the original's path before the
    /// write (a deleted row of the same message left it, under the same deterministic name) is
    /// still there after a preview that finds no room.
    ///
    /// Revert-check: the `!originalWasAlreadyThere` guard in `MessagePersister.writeInlineParts`
    /// (the abort removes the file that was there before).
    func testCreateNewMessage_previewThatFindsNoRoom_leavesAFileThatWasAlreadyThere() async throws {
        let messageID = "inline-preview-no-room-existing-\(UUID().uuidString)"
        let attachmentID = "local_inline_preview_no_room_existing"
        let originalPath = AttachmentPaths.originalPath(messageId: messageID, attachmentId: attachmentID, ext: "jpg")
        defer {
            AttachmentPaths.deleteFile(at: originalPath)
            AttachmentPaths.deleteFile(at: AttachmentPaths.previewPath(messageId: messageID, attachmentId: attachmentID))
        }
        XCTAssertEqual(AttachmentPaths.writeData(Data("left by an earlier row".utf8), to: originalPath), .saved)
        let persister = MessagePersister(
            writeInlinePartFile: { data, path in
                path == originalPath ? AttachmentPaths.writeData(data, to: path) : .outOfSpace
            },
            photoPrefetcher: { _ in }
        )
        // Wider than 1,600 px, so its preview is an encoded thumbnail, written by the writer.
        let photo = try TestImageData.encoded(as: .jpeg, pixelSizes: [CGSize(width: 2_000, height: 20)])

        do {
            try await persister.createNewMessage(
                makeInlineMessage(id: messageID, attachmentID: attachmentID, data: photo, mimeType: "image/jpeg", filename: "photo.jpg"),
                labelIds: nil,
                myAliases: [normalizedEmail("recipient@example.com")],
                in: context
            )
            XCTFail("the message was stored though its preview found no room")
        } catch let failure as MessageBodyWriteFailure {
            XCTAssertEqual(failure, .outOfSpace)
        }

        XCTAssertNotNil(AttachmentPaths.loadData(from: originalPath))
    }

    private func makeInlineMessage(
        id: String,
        attachmentID: String,
        data: Data,
        mimeType: String,
        filename: String
    ) -> ProcessedMessage {
        var headers = ProcessedHeaders()
        headers.subject = "Inline attachment"
        headers.from = "Sender <sender@example.com>"
        headers.to = [EmailAddress(email: "recipient@example.com", displayName: nil)]
        headers.isFromMe = false
        return ProcessedMessage(
            id: id,
            gmThreadId: "thread-\(id)",
            snippet: "See image",
            cleanedSnippet: "See image",
            internalDate: Date(),
            headers: headers,
            htmlBody: nil,
            plainTextBody: "See image",
            labelIds: ["INBOX"],
            isUnread: true,
            isNewsletter: false,
            hasAttachments: true,
            attachmentInfo: [
                AttachmentInfo(
                    id: attachmentID,
                    filename: filename,
                    mimeType: mimeType,
                    size: data.count,
                    contentId: "inline-\(attachmentID)",
                    inlineData: data
                )
            ]
        )
    }
}
