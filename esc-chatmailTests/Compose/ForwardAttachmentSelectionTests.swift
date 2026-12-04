import CoreData
import XCTest
@testable import esc_chatmail

@MainActor
final class ForwardAttachmentSelectionTests: XCTestCase {
    func testOneSourcePartAndTwoLegacyRows_forwardOnePart() async throws {
        let (message, paths) = try makeStoredFiles([("old", "AAAA"), ("current", "AAAA")])
        defer { paths.forEach { AttachmentPaths.deleteFile(at: $0) } }
        let source = try makeSource(["current"])
        XCTAssertEqual(message.attachmentsForForwarding(using: nil).count, 2)
        let context = try XCTUnwrap(message.managedObjectContext)
        let urls = ForwardAttachmentRecovery.comparisonURLs(source, message: message)
        let proofs = await ForwardAttachmentFileProof.read(urls, reusing: [:]) { true }
        _ = try ForwardAttachmentRecovery.prepare(source, message: message, in: context, busyRows: [], proofs: proofs)
        let rows = message.attachmentsForForwarding(using: source)
        XCTAssertEqual(rows.compactMap(\.id), ["current"])
        XCTAssertEqual(try exportedAttachmentBytes(rows), [Data("AAAA".utf8)])
        XCTAssertEqual(message.attachmentsForForwarding(using: nil).count, 1)
    }

    func testCompleteSourceDoesNotCountAFilelessLegacySlotAsASkippedFile() throws {
        let (message, paths) = try makeStoredFiles([("a", "AAAA"), ("z", "BBBB")])
        defer { paths.forEach { AttachmentPaths.deleteFile(at: $0) } }
        _ = AttachmentBuilder().withId("obsolete").withFilename("report.pdf").withMimeType("application/pdf")
            .withByteSize(4).queued().forMessage(message).build(in: try XCTUnwrap(message.managedObjectContext))
        let source = try makeSource(["z", "a"])
        XCTAssertEqual(message.attachmentsForForwarding(using: source).compactMap(\.id), ["z", "a"])
        XCTAssertEqual(message.attachmentsForForwarding(using: nil).count, 3)
    }

    func testStaleOriginalPathAndLivePreviewStayUnresolvedUntilEverySourcePartIsAvailable() throws {
        let (message, paths) = try makeStoredFiles([("a", "AAAA"), ("b", "BBBB")])
        let preview = AttachmentPaths.previewPath(messageId: message.id, attachmentId: "obsolete")
        XCTAssertTrue(AttachmentPaths.saveData(Data("thumbnail".utf8), to: preview))
        defer { (paths + [preview]).forEach { AttachmentPaths.deleteFile(at: $0) } }
        let stale = AttachmentBuilder().withId("obsolete").withFilename("report.pdf").withMimeType("application/pdf")
            .withByteSize(4).withLocalURL(AttachmentPaths.originalPath(messageId: message.id, attachmentId: "obsolete", ext: "pdf"))
            .downloaded().forMessage(message).build(in: try XCTUnwrap(message.managedObjectContext))
        stale.previewURL = preview
        let source = try makeSource(["b", "a"])
        XCTAssertEqual(message.attachmentsForForwarding(using: source).compactMap(\.id), ["b", "a"])
        AttachmentPaths.deleteFile(at: paths[0])
        XCTAssertEqual(message.attachmentsForForwarding(using: source).compactMap(\.id), ["b", "a", "obsolete"])
        XCTAssertEqual(AttachmentPaths.loadData(from: stale.readablePreviewURLValue), Data("thumbnail".utf8))
    }

    func testCachedPartPrefersTheAliasWhoseOriginalStillExists() throws {
        let (message, paths) = try makeStoredFiles([("a", "AAAA"), ("z", "AAAA")])
        defer { paths.forEach { AttachmentPaths.deleteFile(at: $0) } }
        for row in message.attachmentsArray { row.recordGmailPosition(.init(partID: "one", ordinal: 0)) }
        AttachmentPaths.deleteFile(at: paths[0])
        let rows = message.attachmentsForForwarding(using: nil)
        XCTAssertEqual(rows.compactMap(\.id), ["z"])
        XCTAssertEqual(try exportedAttachmentBytes(rows), [Data("AAAA".utf8)])
    }

    func testByteProofChecksTheLastChunkAndExpiresAfterAtomicReplacement() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let a = directory.appendingPathComponent("a"), b = directory.appendingPathComponent("b")
        var bytes = Data(repeating: 0, count: 256 * 1024 + 1)
        try bytes.write(to: a)
        bytes[bytes.count - 1] = 1
        try bytes.write(to: b)
        let proofs = await ForwardAttachmentFileProof.read([a, b], reusing: [:]) { true }
        XCTAssertNotEqual(try XCTUnwrap(proofs[a]?.digest(whileUnchangedAt: a)),
                          try XCTUnwrap(proofs[b]?.digest(whileUnchangedAt: b)))
        try bytes.write(to: a, options: .atomic)
        XCTAssertNil(proofs[a]?.digest(whileUnchangedAt: a))
        let updated = await ForwardAttachmentFileProof.read([a, b], reusing: proofs) { true }
        XCTAssertEqual(try XCTUnwrap(updated[a]?.digest(whileUnchangedAt: a)),
                       try XCTUnwrap(updated[b]?.digest(whileUnchangedAt: b)))
    }

    func testTwoIntentionalPartsWithIdenticalBytes_forwardBothInMIMEOrder() throws {
        let (message, paths) = try makeStoredFiles([("a", "AAAA"), ("z", "AAAA")])
        defer { paths.forEach { AttachmentPaths.deleteFile(at: $0) } }
        let source = try makeSource(["z", "a"])
        let rows = message.attachmentsForForwarding(using: source)
        XCTAssertEqual(rows.compactMap(\.id), ["z", "a"])
        XCTAssertEqual(try exportedAttachmentBytes(rows),
                       [Data("AAAA".utf8), Data("AAAA".utf8)])
    }

    func testEqualMetadataDifferentBytesAndUnmappedCandidate_preserveAll() throws {
        let (message, paths) = try makeStoredFiles([("a", "AAAA"), ("z", "BBBB"), ("unmapped", "CCCC")])
        defer { paths.forEach { AttachmentPaths.deleteFile(at: $0) } }
        let source = try makeSource(["z", "a"])
        let rows = message.attachmentsForForwarding(using: source)
        XCTAssertEqual(rows.compactMap(\.id), ["z", "a", "unmapped"])
        XCTAssertEqual(try exportedAttachmentBytes(rows),
                       ["BBBB", "AAAA", "CCCC"].map { Data($0.utf8) })
    }

    private func exportedAttachmentBytes(_ rows: [Attachment]) throws -> [Data] {
        let files = try rows.map { row in
            AttachmentData(data: try XCTUnwrap(AttachmentPaths.loadData(from: row.readableLocalURLValue)),
                           filename: row.filename, mimeType: row.mimeType)
        }
        let mime = MimeBuilder.buildMultipartMessage(to: ["to@example.test"], from: "from@example.test", fromName: nil,
                                                     body: "Forward", subject: nil, inReplyTo: nil, references: [], attachments: files)
        return try String(decoding: mime, as: UTF8.self).components(separatedBy: "Content-Disposition: attachment;")
            .dropFirst().map { part in
                let payload = try XCTUnwrap(part.components(separatedBy: "\r\n\r\n").dropFirst().first)
                return try XCTUnwrap(Data(base64Encoded: payload.components(separatedBy: "\r\n")[0]))
            }
    }

    private func makeSource(_ tokens: [String]) throws -> GmailAttachmentSource {
        let builder = GmailMessageBuilder()
        for token in tokens {
            _ = builder.withAttachment(filename: "report.pdf", mimeType: "application/pdf", attachmentId: token, size: 4)
        }
        return try XCTUnwrap(GmailAttachmentSource(payload: XCTUnwrap(builder.build().payload)))
    }

    private func makeStoredFiles(_ files: [(String, String)]) throws -> (Message, [String]) {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let message = MessageBuilder().withId(UUID().uuidString).build(in: context)
        AttachmentPaths.setupDirectories()
        let paths = files.map { id, contents in
            let path = AttachmentPaths.originalPath(messageId: message.id, attachmentId: id, ext: "pdf")
            XCTAssertTrue(AttachmentPaths.saveData(Data(contents.utf8), to: path))
            _ = AttachmentBuilder().withId(id).withFilename("report.pdf").withMimeType("application/pdf")
                .withByteSize(4).withLocalURL(path).downloaded().forMessage(message).build(in: context)
            return path
        }
        try context.save()
        return (message, paths)
    }

    func testForwardPreservesDifferentPartsWithMatchingMetadataAndDifferentBytes() throws {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let message = MessageBuilder().withId("same-name-forward").build(in: context)
        AttachmentPaths.setupDirectories()
        let paths = ["local_forward-selection-a", "local_forward-selection-b"].map {
            AttachmentPaths.originalPath(idOrUUID: $0, ext: "pdf")
        }
        defer { paths.forEach { AttachmentPaths.deleteFile(at: $0) } }

        for (index, contents) in [Data("AAAA".utf8), Data("BBBB".utf8)].enumerated() {
            XCTAssertTrue(AttachmentPaths.saveData(contents, to: paths[index]))
            _ = AttachmentBuilder()
                .withId("local_forward-selection-\(index)")
                .withFilename("report.pdf")
                .withMimeType("application/pdf")
                .withByteSize(4)
                .withLocalURL(paths[index])
                .downloaded()
                .forMessage(message)
                .build(in: context)
        }

        let selected = message.attachmentsForForwarding
        XCTAssertEqual(selected.count, 2)
        XCTAssertEqual(Set(selected.compactMap { AttachmentPaths.loadData(from: $0.localURL) }),
                       Set([Data("AAAA".utf8), Data("BBBB".utf8)]))
    }

    func testForwardPreservesDistinctPartsEvenWhenTheirContentIDsMatch() {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let message = MessageBuilder().withId("repeated-cid-forward").build(in: context)
        for id in ["part-a", "part-b"] {
            _ = AttachmentBuilder().withId(id).withContentId("reused-cid")
                .forMessage(message).build(in: context)
        }
        XCTAssertEqual(message.attachmentsForForwarding.compactMap(\.id), ["part-a", "part-b"])
    }

    func testForwardCollapsesOnlyRepeatedSourceAttachmentIdentity() {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let message = MessageBuilder().withId("repeated-source-forward").build(in: context)
        for _ in 0..<2 {
            _ = AttachmentBuilder().withId("same-source-part").forMessage(message).build(in: context)
        }
        XCTAssertEqual(message.attachmentsForForwarding.count, 1)
    }

    func testRepeatedSourceIdentityPrefersTheDownloadedCopy() {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let message = MessageBuilder().withId("downloaded-source-forward").build(in: context)
        _ = AttachmentBuilder().withId("local_repeated-source").queued()
            .forMessage(message).build(in: context)
        let downloaded = AttachmentBuilder().withId("local_repeated-source").downloaded()
            .withLocalURL("Attachments/downloaded-source.pdf")
            .forMessage(message).build(in: context)
        XCTAssertEqual(message.attachmentsForForwarding.map(\.objectID), [downloaded.objectID])
    }
}
