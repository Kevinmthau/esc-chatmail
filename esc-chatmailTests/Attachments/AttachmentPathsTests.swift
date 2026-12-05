import XCTest
@testable import esc_chatmail

final class AttachmentPathsTests: XCTestCase {
    func testRemotePathsPreserveStoredBytesAndUnusualNames() {
        let path = AttachmentPaths.originalPath(messageId: "message-one", attachmentId: "shared-attachment", ext: "dat")
        XCTAssertEqual(path, "Attachments/remote_693936ee557763af8fc936d69b4008591918c73a.dat")
        XCTAssertEqual(
            AttachmentPaths.originalPath(messageId: "message-😀", attachmentId: String(repeating: "x", count: 400), ext: "jpg"),
            "Attachments/remote_610b4ac33c8bef4607418237fdadf9ed91e5105e.jpg"
        )
        let stem = "remote_693936ee557763af8fc936d69b4008591918c73a"
        let paths = [
            "Attachments/" + stem, "Attachments/" + stem + ".jpg", "Attachments/" + stem + ".",
            "Attachments/" + stem + ".多字", "Attachments/" + stem + ".a.b",
            "Attachments/" + stem + "/", "Attachments/" + stem + ".jpg/",
            "Attachments/" + stem + "/.", "Attachments/" + stem + ".jpg/.",
            "Attachments/" + stem + "/..", "Attachments//" + stem + ".jpg",
            "Attachments/./" + stem + ".jpg", "Attachments/.jpg", "", "/"
        ]
        for path in paths {
            let oldStem = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            XCTAssertEqual(AttachmentPaths.usesRemoteIdentity(path, messageId: "message-one", attachmentId: "shared-attachment"), oldStem == stem, path)
        }
        XCTAssertTrue(AttachmentPaths.usesRemoteIdentity("Attachments/" + stem + "/.", messageId: "message-one", attachmentId: "shared-attachment"))
    }

    func testCanonicalRemotePathRecognizesOnlySimpleStoredNames() {
        let stem = "remote_693936ee557763af8fc936d69b4008591918c73a"
        XCTAssertTrue(AttachmentPaths.isCanonicalRemotePath("Attachments/" + stem + ".jpg", identity: stem))
        XCTAssertTrue(AttachmentPaths.isCanonicalRemotePath("Previews/" + stem + ".HEIC", identity: stem))
        for path in ["Attachments/" + stem + ".a b", "Previews/" + stem + ". ",
                     "Attachments/" + stem + ".jpg/.", "Attachments/" + stem + ".jpg.png",
                     "Attachments/" + stem + ".", "Attachments/" + stem + "x.jpg"] {
            XCTAssertFalse(AttachmentPaths.isCanonicalRemotePath(path, identity: stem), path)
        }
    }

    func testCanonicalAndHistoricalPathsMatchFoundation() {
        let stem = "remote_693936ee557763af8fc936d69b4008591918c73a"
        for folder in ["Attachments", "Previews"] {
            for suffix in [".jpg", ".HEIC", ".a1", ".a b", ". ", ".jpg/.", ".多字", ".jpg.png"] {
                for candidate in [stem, stem + "x"] {
                    let path = folder + "/" + candidate + suffix
                    let expected = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent == stem
                    XCTAssertEqual(AttachmentPaths.usesRemoteIdentity(path, messageId: "message-one", attachmentId: "shared-attachment"), expected, path)
                    XCTAssertEqual(AttachmentPaths.isReadableStoragePath(path, messageId: "message-one", attachmentId: "shared-attachment"), expected, path)
                }
            }
        }
    }

    func testRemotePathWithSpacesInExtensionRetainsFoundationReadability() {
        let stem = "remote_693936ee557763af8fc936d69b4008591918c73a"
        for suffix in [".a b", ". "] {
            let path = "Attachments/" + stem + suffix
            XCTAssertEqual(URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent, stem)
            XCTAssertTrue(AttachmentPaths.usesRemoteIdentity(path, messageId: "message-one", attachmentId: "shared-attachment"), suffix)
            XCTAssertTrue(AttachmentPaths.isReadableStoragePath(path, messageId: "message-one", attachmentId: "shared-attachment"), suffix)
        }
    }

    func testRemotePathsScopeReusedAttachmentIDToMessage() {
        let first = AttachmentPaths.originalPath(
            messageId: "message-one",
            attachmentId: "shared-attachment",
            ext: "dat"
        )
        let second = AttachmentPaths.originalPath(
            messageId: "message-two",
            attachmentId: "shared-attachment",
            ext: "dat"
        )

        XCTAssertNotEqual(first, second)
        XCTAssertTrue(
            AttachmentPaths.usesRemoteIdentity(
                first,
                messageId: "message-one",
                attachmentId: "shared-attachment"
            )
        )
        XCTAssertFalse(
            AttachmentPaths.usesRemoteIdentity(
                first,
                messageId: "message-two",
                attachmentId: "shared-attachment"
            )
        )
    }

    func testLegacyIDOnlyPathRemainsAvailableButIsNotCompositeRemoteStorage() {
        let legacyPath = AttachmentPaths.originalPath(
            idOrUUID: "shared-attachment",
            ext: "dat"
        )

        XCTAssertEqual(legacyPath, "Attachments/shared-attachment.dat")
        XCTAssertFalse(
            AttachmentPaths.usesRemoteIdentity(
                legacyPath,
                messageId: "message-one",
                attachmentId: "shared-attachment"
            )
        )
    }

    func testReadableStoragePathRejectsLegacyRemotePathAndMissingMessageIdentity() {
        let attachmentID = "shared-attachment"
        let messageID = "message-one"
        let legacyPath = AttachmentPaths.previewPath(idOrUUID: attachmentID)
        let currentPath = AttachmentPaths.previewPath(
            messageId: messageID,
            attachmentId: attachmentID
        )

        XCTAssertFalse(
            AttachmentPaths.isReadableStoragePath(
                legacyPath,
                messageId: messageID,
                attachmentId: attachmentID
            )
        )
        XCTAssertFalse(
            AttachmentPaths.isReadableStoragePath(
                currentPath,
                messageId: nil,
                attachmentId: attachmentID
            )
        )
        XCTAssertTrue(
            AttachmentPaths.isReadableStoragePath(
                currentPath,
                messageId: messageID,
                attachmentId: attachmentID
            )
        )
    }

    func testReadableStoragePathPreservesLocalComposeAttachments() {
        XCTAssertTrue(
            AttachmentPaths.isReadableStoragePath(
                "Attachments/local_example.jpg",
                messageId: nil,
                attachmentId: "local_example"
            )
        )
        XCTAssertTrue(
            AttachmentPaths.isReadableStoragePath(
                "Attachments/local_example.jpg",
                messageId: "sent-message",
                attachmentId: "local_example"
            )
        )
    }

    func testReadableStoragePathScopesSynthesizedInlineAttachmentsToMessage() {
        let attachmentID = "local_inline_reused-metadata-hash"
        let messageID = "message-one"
        let legacyPath = AttachmentPaths.originalPath(idOrUUID: attachmentID, ext: "png")
        let currentPath = AttachmentPaths.originalPath(
            messageId: messageID,
            attachmentId: attachmentID,
            ext: "png"
        )

        XCTAssertFalse(
            AttachmentPaths.isReadableStoragePath(
                legacyPath,
                messageId: messageID,
                attachmentId: attachmentID
            )
        )
        XCTAssertTrue(
            AttachmentPaths.isReadableStoragePath(
                currentPath,
                messageId: messageID,
                attachmentId: attachmentID
            )
        )
    }

    func testSynthesizedInlineCacheIdentityIsMessageScoped() {
        let attachmentId = "local_inline_reused-metadata-hash"

        XCTAssertNotEqual(
            AttachmentPaths.cacheIdentity(
                messageId: "message-one",
                attachmentId: attachmentId
            ),
            AttachmentPaths.cacheIdentity(
                messageId: "message-two",
                attachmentId: attachmentId
            )
        )
        XCTAssertEqual(
            AttachmentPaths.cacheIdentity(
                messageId: nil,
                attachmentId: attachmentId
            ),
            attachmentId
        )
    }

    func testSynthesizedInlinePayloadRecoveryRecomputesMessageProcessorIdentity() throws {
        let data = Data("authoritative embedded bytes".utf8)
        let encodedData = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let contentID = "inline-recovery@example.com"
        let partID = "1.2"
        let filename = "forwarded.txt"
        let mimeType = "text/plain"
        let expectedID = AttachmentPaths.synthesizedInlineAttachmentID(
            partId: partID,
            trimmedFilename: filename,
            mimeType: mimeType,
            contentId: contentID,
            size: data.count
        )
        let message = GmailMessage(
            id: "message-inline-recovery",
            threadId: "thread-inline-recovery",
            labelIds: ["INBOX"],
            snippet: nil,
            historyId: nil,
            internalDate: nil,
            payload: MessagePart(
                partId: "",
                mimeType: "multipart/related",
                filename: nil,
                headers: nil,
                body: nil,
                parts: [
                    MessagePart(
                        partId: partID,
                        mimeType: mimeType,
                        filename: filename,
                        headers: [
                            MessageHeader(name: "Content-ID", value: "<\(contentID)>"),
                            MessageHeader(name: "Content-Disposition", value: "inline")
                        ],
                        body: MessageBody(
                            size: data.count,
                            data: encodedData,
                            attachmentId: nil
                        ),
                        parts: nil
                    )
                ]
            ),
            sizeEstimate: data.count
        )

        let recovered = AttachmentPaths.synthesizedInlinePayloads(in: message)

        XCTAssertEqual(recovered.count, 1)
        XCTAssertEqual(recovered[expectedID]?.attachmentId, expectedID)
        XCTAssertEqual(recovered[expectedID]?.data, data)
        XCTAssertEqual(recovered[expectedID]?.contentId, contentID)
        XCTAssertNil(recovered["local_inline_wrong-message-row"])
    }

    func testFileExtension_videoMimeTypes() {
        XCTAssertEqual(AttachmentPaths.fileExtension(for: "video/mp4"), "mp4")
        XCTAssertEqual(AttachmentPaths.fileExtension(for: "video/quicktime"), "mov")
        XCTAssertEqual(AttachmentPaths.fileExtension(for: "video/x-m4v"), "m4v")
    }

    func testFileExtension_videoFallback() {
        XCTAssertEqual(AttachmentPaths.fileExtension(for: "video/unknown"), "mp4")
    }
}
