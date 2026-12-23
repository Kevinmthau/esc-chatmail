import XCTest
import CoreData
import os
@testable import esc_chatmail

/// Pins the per-ID persistence dispositions that gate cursor advancement:
/// every saved message lands in exactly one report bucket, and the failure
/// modes that used to be silent (routing failure, failed excluded-row delete,
/// failed existing-message lookup) surface as `.failed` / `.lookupFailed`.
final class MessagePersisterDispositionTests: XCTestCase {
    private var testStack: TestCoreDataStack!
    private var coreDataStack: CoreDataStack!

    private static let myEmail = "me@example.com"

    override func setUp() async throws {
        try await super.setUp()
        testStack = TestCoreDataStack()
        coreDataStack = CoreDataStack(persistentContainerForTesting: testStack.persistentContainer)
        await ModificationTracker.shared.reset()
    }

    override func tearDown() async throws {
        await ModificationTracker.shared.reset()
        coreDataStack = nil
        testStack = nil
        try await super.tearDown()
    }

    @MainActor
    private func makePersister(
        conversationCreationError: Error? = nil,
        coreDataStack: CoreDataStack? = nil,
        messageProcessor: MessageProcessor = MessageProcessor(),
        saveHTML: @escaping (String, String) -> HTMLSaveResult = { _, messageId in
            .savedWithoutWriting(messageId: messageId)
        },
        writeInlinePartFile: (@Sendable (Data, String) -> AttachmentWriteResult)? = nil
    ) -> MessagePersister {
        let conversationManager: ConversationManager
        if let conversationCreationError {
            conversationManager = ConversationManager(
                findOrCreateConversationHandler: { _, _, _, _, _, _ in
                    throw conversationCreationError
                },
                currentUserEmail: { Self.myEmail }
            )
        } else {
            conversationManager = ConversationManager(currentUserEmail: { Self.myEmail })
        }
        return MessagePersister(
            coreDataStack: coreDataStack ?? self.coreDataStack,
            messageProcessor: messageProcessor,
            saveHTML: saveHTML,
            writeInlinePartFile: writeInlinePartFile,
            conversationManager: conversationManager
        )
    }

    private func makeFullMessage(id: String, labels: [String] = ["INBOX"]) -> GmailMessage {
        GmailMessageBuilder()
            .withId(id)
            .withThreadId("t-\(id)")
            .withLabels(labels)
            .withFrom("alice@example.com", name: "Alice Smith")
            .withTo([Self.myEmail])
            .withSubject("Subject \(id)")
            .withSnippet("Snippet \(id)")
            .build()
    }

    /// A message whose body Gmail returns by attachmentId (bodies >~25KB),
    /// forcing the processor's large-body fetch.
    private func makeLargeBodyMessage(id: String) -> GmailMessage {
        GmailMessage(
            id: id,
            threadId: "t-\(id)",
            labelIds: ["INBOX"],
            snippet: "Snippet \(id)",
            historyId: nil,
            internalDate: "1700000000000",
            payload: MessagePart(
                partId: "",
                mimeType: "text/plain",
                filename: nil,
                headers: [
                    MessageHeader(name: "From", value: "Alice Smith <alice@example.com>"),
                    MessageHeader(name: "To", value: Self.myEmail),
                    MessageHeader(name: "Subject", value: "Subject \(id)"),
                    MessageHeader(name: "Content-Type", value: "text/plain; charset=UTF-8")
                ],
                body: MessageBody(size: 30_000, data: nil, attachmentId: "att-\(id)"),
                parts: nil
            ),
            sizeEstimate: 30_000
        )
    }

    // MARK: - Body write failures

    private func makeHTMLMessage(id: String) -> GmailMessage {
        GmailMessageBuilder()
            .withId(id)
            .withFrom("alice@example.com", name: "Alice Smith")
            .withTo([Self.myEmail])
            .withSubject("Subject \(id)")
            .withBodyHtml("<p>Body of \(id)</p>")
            .build()
    }

    /// A message whose one inline part (a PNG with a Content-ID, its bytes in `body.data`) is
    /// synthesized as a `local_inline_` attachment with its bytes, which the persister writes
    /// before the message is inserted.
    private func makeInlineImageMessage(id: String) -> GmailMessage {
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2foAAAAASUVORK5CYII=") ?? Data()
        let encodedPNG = png.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let encodedText = Data("See image".utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return GmailMessage(
            id: id,
            threadId: "t-\(id)",
            labelIds: ["INBOX"],
            snippet: "See image",
            historyId: nil,
            internalDate: "1700000000000",
            payload: MessagePart(
                partId: "",
                mimeType: "multipart/related",
                filename: nil,
                headers: [
                    MessageHeader(name: "From", value: "Alice Smith <alice@example.com>"),
                    MessageHeader(name: "To", value: Self.myEmail),
                    MessageHeader(name: "Subject", value: "Subject \(id)")
                ],
                body: nil,
                parts: [
                    MessagePart(
                        partId: "0",
                        mimeType: "text/plain",
                        filename: nil,
                        headers: [MessageHeader(name: "Content-Type", value: "text/plain; charset=UTF-8")],
                        body: MessageBody(size: 9, data: encodedText, attachmentId: nil),
                        parts: nil
                    ),
                    MessagePart(
                        partId: "1",
                        mimeType: "image/png",
                        filename: "inline.png",
                        headers: [
                            MessageHeader(name: "Content-ID", value: "<inline-\(id)@example.com>"),
                            MessageHeader(name: "Content-Disposition", value: "inline")
                        ],
                        body: MessageBody(size: png.count, data: encodedPNG, attachmentId: nil),
                        parts: nil
                    )
                ]
            ),
            sizeEstimate: png.count
        )
    }

    private func messageCount(in context: NSManagedObjectContext) async -> Int {
        await context.perform {
            (try? context.count(for: Message.fetchRequest())) ?? -1
        }
    }

    /// A full disk says nothing about the message and fails every write after it, so the batch
    /// aborts with no verdict, like an account-scoped API error. As `.failed` it would spend the
    /// escape hatch on the whole backlog; persisted body-less, it was a permanent text bubble
    /// behind an advancing cursor.
    /// Revert-check: `case .outOfSpace: throw SyncResourceAbort.insufficientStorage` in
    /// `MessagePersister.dispositionAfterBodyWriteFailure`.
    @MainActor
    func testSaveMessages_outOfSpaceBodyWrite_abortsTheBatchWithNoVerdictOrRow() async throws {
        let persister = makePersister(saveHTML: { _, _ in .outOfSpace })
        let context = coreDataStack.newBackgroundContext()

        do {
            _ = try await persister.saveMessages(
                [makeHTMLMessage(id: "m-enospc-1"), makeHTMLMessage(id: "m-enospc-2")],
                myAliases: [Self.myEmail],
                in: context
            )
            XCTFail("A full disk must abort the batch")
        } catch let abort as SyncResourceAbort {
            XCTAssertEqual(abort, .insufficientStorage)
        }

        let rowCount = await messageCount(in: context)
        XCTAssertEqual(rowCount, 0, "An aborted batch must leave no body-less row behind")
    }

    /// An inline part that finds no room aborts the batch as a body that finds none does, from
    /// `saveMessages` down: no verdict, no row, the run's error.
    /// Revert-check: the `throw abortForRoom()` for the original in
    /// `MessagePersister.writeInlineParts` (written `continue`, the message is persisted with its
    /// part left queued and the batch reports it `.persisted`).
    @MainActor
    func testSaveMessages_outOfSpaceInlinePartWrite_abortsTheBatchWithNoVerdictOrRow() async throws {
        let persister = makePersister(writeInlinePartFile: { _, _ in .outOfSpace })
        let context = coreDataStack.newBackgroundContext()

        do {
            _ = try await persister.saveMessages(
                [makeInlineImageMessage(id: "m-inline-enospc")],
                myAliases: [Self.myEmail],
                in: context
            )
            XCTFail("A full disk must abort the batch")
        } catch let abort as SyncResourceAbort {
            XCTAssertEqual(abort, .insufficientStorage)
        }

        let rowCount = await messageCount(in: context)
        XCTAssertEqual(rowCount, 0, "An aborted batch must leave no row without its inline part")
    }

    /// Any other write failure blocks this message only: the cursor holds and the re-scan
    /// retries it, and the batch goes on.
    /// Revert-check: the `throw failure` on a failed body write in
    /// `MessagePersister+Creation.swift` (the row is then persisted body-less as `.persisted`).
    @MainActor
    func testSaveMessages_failedBodyWrite_reportsFailedWithoutARowAndPersistsTheRest() async throws {
        let persister = makePersister(saveHTML: { _, messageId in
            messageId == "m-io-fail" ? .ioFailure : .savedWithoutWriting(messageId: messageId)
        })
        let context = coreDataStack.newBackgroundContext()

        let report = try await persister.saveMessages(
            [makeHTMLMessage(id: "m-io-fail"), makeHTMLMessage(id: "m-io-ok")],
            myAliases: [Self.myEmail],
            in: context
        )

        XCTAssertEqual(report.failedIds, ["m-io-fail"])
        XCTAssertEqual(report.persistedIds, ["m-io-ok"])
        let failedRowCount: Int = await context.perform {
            let request = Message.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", "m-io-fail")
            return (try? context.count(for: request)) ?? -1
        }
        XCTAssertEqual(failedRowCount, 0)
    }

    /// A boundary that closed under the write is account teardown: it throws cancellation, never
    /// a per-message verdict.
    /// Revert-check: `case .boundaryClosed: throw CancellationError()` in
    /// `MessagePersister.dispositionAfterBodyWriteFailure`.
    @MainActor
    func testSaveMessages_bodyWriteAfterBoundaryClosed_throwsCancellationWithNoRow() async throws {
        let persister = makePersister(saveHTML: { _, _ in .boundaryClosed })
        let context = coreDataStack.newBackgroundContext()

        do {
            _ = try await persister.saveMessages(
                [makeHTMLMessage(id: "m-closed")],
                myAliases: [Self.myEmail],
                in: context
            )
            XCTFail("A closed boundary must surface as cancellation")
        } catch is CancellationError {}

        let rowCount = await messageCount(in: context)
        XCTAssertEqual(rowCount, 0)
    }

    /// The update path classifies the same way and changes nothing on the stored row first.
    /// Revert-check: the `if let bodyWriteFailure = saveResult?.bodyWriteFailure` early return in
    /// `MessagePersister+Updates.swift` (the row is then updated with its stale body and reported `.persisted`).
    @MainActor
    func testSaveMessages_existingRowWhoseNewBodyCannotBeWritten_isLeftUnchanged() async throws {
        let context = coreDataStack.newBackgroundContext()
        let original = GmailMessageBuilder()
            .withId("m-update-fail")
            .withFrom("alice@example.com", name: "Alice Smith")
            .withTo([Self.myEmail])
            .withSubject("Original subject")
            .withSnippet("Original snippet")
            .build()
        _ = try await makePersister().saveMessages([original], myAliases: [Self.myEmail], in: context)

        let refetched = GmailMessageBuilder()
            .withId("m-update-fail")
            .withFrom("alice@example.com", name: "Alice Smith")
            .withTo([Self.myEmail])
            .withSubject("Original subject")
            .withSnippet("Changed snippet")
            .withBodyHtml("<p>New body</p>")
            .build()
        let report = try await makePersister(saveHTML: { _, _ in .ioFailure })
            .saveMessages([refetched], myAliases: [Self.myEmail], in: context)

        XCTAssertEqual(report.failedIds, ["m-update-fail"])
        let stored: (snippet: String?, bodyStorageURI: String?) = await context.perform {
            let request = Message.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", "m-update-fail")
            let message = try? context.fetch(request).first
            return (message?.snippet, message?.bodyStorageURI)
        }
        XCTAssertEqual(stored.snippet, "Original snippet")
        XCTAssertNil(stored.bodyStorageURI)

        do {
            _ = try await makePersister(saveHTML: { _, _ in .outOfSpace })
                .saveMessages([refetched], myAliases: [Self.myEmail], in: context)
            XCTFail("A full disk must abort the batch on the update path too")
        } catch let abort as SyncResourceAbort {
            XCTAssertEqual(abort, .insufficientStorage)
        }
    }

    /// A refetch usually brings the body already on disk. The update used to rewrite those
    /// identical bytes every time, so once a failed write blocked the whole update, a transient
    /// write error dropped the fetch's label and read-state changes and held the cursor for a
    /// body that was already stored.
    /// Revert-check: the `unchangedBodyStorageURI` skip in `MessagePersister+Updates.swift` (the
    /// refetch then attempts the write, fails, and reports `.failed`).
    @MainActor
    func testSaveMessages_refetchWithTheStoredBody_skipsTheWriteAndAppliesLabels() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MessagePersisterDispositionTests-\(UUID().uuidString)", isDirectory: true)
        let handler = HTMLContentHandler(messagesDirectory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        func makePersister(saveHTML: @escaping (String, String) -> HTMLSaveResult) -> MessagePersister {
            MessagePersister(
                coreDataStack: coreDataStack,
                htmlContentHandler: handler,
                saveHTML: saveHTML,
                conversationManager: ConversationManager(currentUserEmail: { Self.myEmail })
            )
        }
        func makeMessage(labels: [String]) -> GmailMessage {
            GmailMessageBuilder()
                .withId("m-same-body")
                .withFrom("alice@example.com", name: "Alice Smith")
                .withTo([Self.myEmail])
                .withSubject("Same body")
                .withBodyHtml("<p>The body already on disk</p>")
                .withLabels(labels)
                .build()
        }
        let context = coreDataStack.newBackgroundContext()
        let first = try await makePersister(saveHTML: { html, id in handler.saveHTMLResult(html, for: id) })
            .saveMessages([makeMessage(labels: ["INBOX", "UNREAD"])], myAliases: [Self.myEmail], in: context)
        XCTAssertEqual(first.persistedIds, ["m-same-body"])
        XCTAssertTrue(handler.htmlFileExists(for: "m-same-body"))

        let refetch = try await makePersister(saveHTML: { _, _ in .ioFailure })
            .saveMessages([makeMessage(labels: ["INBOX"])], myAliases: [Self.myEmail], in: context)

        XCTAssertEqual(refetch.persistedIds, ["m-same-body"], "An unchanged body needs no write")
        XCTAssertTrue(refetch.failedIds.isEmpty)
        let isUnread: Bool? = await context.perform {
            let request = Message.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", "m-same-body")
            return (try? context.fetch(request).first)?.isUnread
        }
        XCTAssertEqual(isUnread, false, "The refetch's read state must apply")
    }

    /// The skip must be decided from the disk. `htmlContentCache` is process-wide and keeps a
    /// body after its file is deleted behind the handler's back; answering from it skipped the
    /// write and kept a `bodyStorageURI` naming a file that no longer existed, although the
    /// refetch carried the bytes to restore it.
    /// Revert-check: the uncached read in `HTMLContentHandler.storedHTMLURL(ifMatching:for:)`
    /// (back to `loadHTML(from:)`, the refetch skips the write and the file stays missing).
    @MainActor
    func testSaveMessages_refetchAfterTheCachedBodyFileWasDeleted_rewritesTheFile() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MessagePersisterDispositionTests-\(UUID().uuidString)", isDirectory: true)
        let handler = HTMLContentHandler(messagesDirectory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let body = "<p>The body whose file was deleted</p>"
        let writeCount = OSAllocatedUnfairLock(initialState: 0)
        let persister = MessagePersister(
            coreDataStack: coreDataStack,
            htmlContentHandler: handler,
            saveHTML: { html, id in
                writeCount.withLock { $0 += 1 }
                return handler.saveHTMLResult(html, for: id)
            },
            conversationManager: ConversationManager(currentUserEmail: { Self.myEmail })
        )
        let message = GmailMessageBuilder()
            .withId("m-deleted-body")
            .withFrom("alice@example.com", name: "Alice Smith")
            .withTo([Self.myEmail])
            .withSubject("Deleted body")
            .withBodyHtml(body)
            .build()
        let context = coreDataStack.newBackgroundContext()
        let first = try await persister.saveMessages([message], myAliases: [Self.myEmail], in: context)
        XCTAssertEqual(first.persistedIds, ["m-deleted-body"])
        let fileURL = directory.appendingPathComponent("m-deleted-body.html")
        // Prime the cache the way any bubble load does, then delete the file without the handler.
        XCTAssertNotNil(handler.loadHTML(from: fileURL), "The cache must hold the body first")
        try FileManager.default.removeItem(at: fileURL)
        XCTAssertEqual(writeCount.withLock { $0 }, 1)

        let refetch = try await persister.saveMessages([message], myAliases: [Self.myEmail], in: context)

        XCTAssertEqual(refetch.persistedIds, ["m-deleted-body"])
        XCTAssertEqual(writeCount.withLock { $0 }, 2, "A missing file must be rewritten, not skipped")
        XCTAssertEqual(try? String(contentsOf: fileURL, encoding: .utf8), body)
        let bodyStorageURI: String? = await context.perform {
            let request = Message.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", "m-deleted-body")
            return (try? context.fetch(request).first)?.bodyStorageURI
        }
        XCTAssertEqual(
            bodyStorageURI.flatMap(URL.init(string:))?.standardizedFileURL.path,
            fileURL.standardizedFileURL.path
        )
    }

    // MARK: - Large-body fetch failures

    @MainActor
    func testRateLimitedLargeBodyFetchReportsFailedWithoutPersisting() async throws {
        let persister = makePersister(
            messageProcessor: MessageProcessor(fetchAttachmentData: { _, _ in
                throw APIError.rateLimited(retryAfter: nil)
            })
        )
        let context = coreDataStack.newBackgroundContext()

        let report = try await persister.saveMessages(
            [makeLargeBodyMessage(id: "m-rate-limited")],
            myAliases: [Self.myEmail],
            in: context
        )

        XCTAssertEqual(
            report.failedIds, ["m-rate-limited"],
            "A transient body-fetch failure must block the cursor, not persist an empty body"
        )
        XCTAssertTrue(report.persistedIds.isEmpty)
        XCTAssertTrue(report.unprocessableIds.isEmpty)

        let rowCount: Int = await context.perform {
            let request = Message.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", "m-rate-limited")
            return (try? context.count(for: request)) ?? -1
        }
        XCTAssertEqual(rowCount, 0, "No body-less row may be created for a failed body fetch")
    }

    @MainActor
    func testQuotaExhaustedLargeBodyFetchAbortsTheBatchWithNoVerdict() async throws {
        let persister = makePersister(
            messageProcessor: MessageProcessor(fetchAttachmentData: { _, _ in
                throw APIError.quotaExhausted("Daily Limit Exceeded")
            })
        )
        let context = coreDataStack.newBackgroundContext()

        do {
            _ = try await persister.saveMessages(
                [makeFullMessage(id: "m-inline"), makeLargeBodyMessage(id: "m-quota")],
                myAliases: [Self.myEmail],
                in: context
            )
            XCTFail("Quota exhaustion is account-scoped and must abort the batch")
        } catch let error as APIError {
            guard case .quotaExhausted = error else {
                return XCTFail("Expected quotaExhausted, got \(error)")
            }
        }

        let rowCount: Int = await context.perform {
            let request = Message.fetchRequest()
            return (try? context.count(for: request)) ?? -1
        }
        XCTAssertEqual(rowCount, 0, "An aborted batch must leave no per-message verdicts or rows")
    }

    @MainActor
    func testAuthenticationFailuresDuringLargeBodyFetchAbortWithNoVerdict() async throws {
        for id in ["m-auth", "m-revoked"] {
            let persister = makePersister(
                messageProcessor: MessageProcessor(fetchAttachmentData: { _, _ in
                    if id == "m-auth" {
                        throw APIError.authenticationError
                    }
                    throw APIError.credentialsRevoked
                })
            )
            let context = coreDataStack.newBackgroundContext()

            do {
                _ = try await persister.saveMessages(
                    [makeFullMessage(id: "m-inline"), makeLargeBodyMessage(id: id)],
                    myAliases: [Self.myEmail],
                    in: context
                )
                XCTFail("Account authentication failures must abort the whole batch")
            } catch let error as APIError {
                XCTAssertTrue(error.isAccountScopedSyncAbort)
            }

            let rowCount: Int = await context.perform {
                let request = Message.fetchRequest()
                return (try? context.count(for: request)) ?? -1
            }
            XCTAssertEqual(
                rowCount,
                0,
                "An account outage must not create rows or per-message failure verdicts"
            )
        }
    }

    @MainActor
    func testCancelledBodyFetchThrowsWithoutVerdict() async throws {
        let persister = makePersister(
            messageProcessor: MessageProcessor(fetchAttachmentData: { _, _ in
                throw CancellationError()
            })
        )
        let context = coreDataStack.newBackgroundContext()

        do {
            _ = try await persister.saveMessages(
                [makeLargeBodyMessage(id: "m-cancelled")],
                myAliases: [Self.myEmail],
                in: context
            )
            XCTFail("A cancelled run proves nothing about the message and must not yield a verdict")
        } catch is CancellationError {
            // Expected: no per-message verdict for a cancelled run.
        }

        let rowCount: Int = await context.perform {
            let request = Message.fetchRequest()
            return (try? context.count(for: request)) ?? -1
        }
        XCTAssertEqual(rowCount, 0)
    }

    @MainActor
    func testMissingLargeBodyAttachmentStillPersistsMessage() async throws {
        let persister = makePersister(
            messageProcessor: MessageProcessor(fetchAttachmentData: { _, _ in
                throw APIError.notFound("attachment")
            })
        )
        let context = coreDataStack.newBackgroundContext()

        let report = try await persister.saveMessages(
            [makeLargeBodyMessage(id: "m-gone-attachment")],
            myAliases: [Self.myEmail],
            in: context
        )

        XCTAssertEqual(
            report.persistedIds, ["m-gone-attachment"],
            "A 404'd attachment is gone for good; the message must persist without it"
        )
        XCTAssertTrue(report.failedIds.isEmpty)

        let persistedRow: (found: Bool, bodyText: String?) = await context.perform {
            let request = Message.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", "m-gone-attachment")
            guard let row = (try? context.fetch(request))?.first else { return (false, nil) }
            return (true, row.bodyText)
        }
        XCTAssertTrue(persistedRow.found)
        XCTAssertNil(persistedRow.bodyText)
    }

    /// The persister twin of the probe's budget: a message whose probe stops at its budget is
    /// persisted with the body the main walk took, never failed or abandoned.
    ///
    /// HONEST SCOPE: this also passes with the budget removed (the probe then fetches all 200
    /// parts and still finds nothing); `MessageProcessorLargeBodyFetchTests` pins the budget.
    /// This pins that a spent budget is no failure.
    @MainActor
    func testSaveMessages_messageWhoseProbeSpendsItsBudget_reportsPersisted() async throws {
        let persister = makePersister(
            messageProcessor: MessageProcessor(fetchAttachmentData: { _, attachmentId in
                Data("Body of \(attachmentId)".utf8)
            })
        )
        let context = coreDataStack.newBackgroundContext()

        let report = try await persister.saveMessages(
            [ManyUnnamedTextPartsMessage.make(id: "m-many-parts", partCount: 200, to: Self.myEmail)],
            myAliases: [Self.myEmail],
            in: context
        )

        XCTAssertEqual(report.persistedIds, ["m-many-parts"])
        XCTAssertTrue(report.failedIds.isEmpty)
    }

    @MainActor
    func testSuccessfulCreateReportsPersisted() async throws {
        let persister = makePersister()
        let context = coreDataStack.newBackgroundContext()

        let report = try await persister.saveMessages(
            [makeFullMessage(id: "m-ok")],
            myAliases: [Self.myEmail],
            in: context
        )

        XCTAssertEqual(report.persistedIds, ["m-ok"])
        XCTAssertTrue(report.failedIds.isEmpty)
        XCTAssertTrue(report.excludedIds.isEmpty)
        XCTAssertTrue(report.unprocessableIds.isEmpty)
    }

    @MainActor
    func testExcludedMailboxMessageReportsExcludedAndRemovesLocalRow() async throws {
        let persister = makePersister()
        let context = coreDataStack.newBackgroundContext()

        // Seed a local row that the SPAM-labeled arrival must remove.
        _ = try await persister.saveMessages(
            [makeFullMessage(id: "m-spam")],
            myAliases: [Self.myEmail],
            in: context
        )
        try await coreDataStack.saveAsync(context: context)

        let report = try await persister.saveMessages(
            [makeFullMessage(id: "m-spam", labels: ["SPAM"])],
            myAliases: [Self.myEmail],
            in: context
        )
        try await coreDataStack.saveAsync(context: context)

        XCTAssertEqual(report.excludedIds, ["m-spam"])
        XCTAssertTrue(report.failedIds.isEmpty)

        let remaining: Int = await context.perform {
            let request = Message.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", "m-spam")
            request.includesPendingChanges = false
            return (try? context.count(for: request)) ?? -1
        }
        XCTAssertEqual(remaining, 0, "The excluded message's local row must be gone")
    }

    @MainActor
    func testSaveMessage_excludedCommittedSendConsumesOptimisticGraphAtomically() async throws {
        let persister = makePersister()
        let context = coreDataStack.newBackgroundContext()
        let optimisticID = "optimistic-exact-excluded"
        let remoteID = "remote-exact-excluded"
        try await seedOptimisticSend(
            optimisticID: optimisticID,
            remoteMessageID: remoteID,
            in: context
        )

        let disposition = try await persister.saveMessage(
            makeFullMessage(id: remoteID, labels: ["SENT", "TRASH"]),
            myAliases: [Self.myEmail],
            in: context
        )

        XCTAssertEqual(disposition, .excluded)
        let stateBeforeSave = try await durableOptimisticState(
            optimisticID: optimisticID
        )
        XCTAssertEqual(
            stateBeforeSave,
            OptimisticState(messages: 1, mutationRecords: 1, conversations: 1),
            "The replacement must remain entirely pending until the caller commits its cursor save"
        )

        try await coreDataStack.saveAsync(context: context)

        let stateAfterSave = try await durableOptimisticState(
            optimisticID: optimisticID
        )
        XCTAssertEqual(
            stateAfterSave,
            OptimisticState(messages: 0, mutationRecords: 0, conversations: 0)
        )
    }

    @MainActor
    func testSaveMessages_excludedDeterministicEchoConsumesOnlyMatchingLocalMarker() async throws {
        let persister = makePersister()
        let context = coreDataStack.newBackgroundContext()
        let optimisticID = "optimistic-marker-excluded"
        let matchingRemoteID = "remote-marker-excluded"
        let unrelatedRemoteID = "unrelated-excluded"
        try await seedOptimisticSend(
            optimisticID: optimisticID,
            remoteMessageID: OutboundSendRemoteState.ambiguousMessageID,
            in: context
        )
        let matchingEcho = GmailMessageBuilder()
            .withId(matchingRemoteID)
            .withThreadId("remote-marker-thread")
            .withLabels(["SENT", "SPAM"])
            .withMessageId(
                MimeBuilder.messageId(forOptimisticMessageID: optimisticID)
            )
            .build()
        let unrelatedExcludedMessage = GmailMessageBuilder()
            .withId(unrelatedRemoteID)
            .withThreadId("unrelated-thread")
            .withLabels(["SPAM"])
            .withMessageId("<unrelated@example.com>")
            .build()

        let report = try await persister.saveMessages(
            [unrelatedExcludedMessage, matchingEcho],
            myAliases: [Self.myEmail],
            in: context
        )
        try await coreDataStack.saveAsync(context: context)

        XCTAssertEqual(Set(report.excludedIds), [matchingRemoteID, unrelatedRemoteID])
        XCTAssertTrue(report.failedIds.isEmpty)
        let finalState = try await durableOptimisticState(
            optimisticID: optimisticID
        )
        XCTAssertEqual(
            finalState,
            OptimisticState(messages: 0, mutationRecords: 0, conversations: 0)
        )
    }

    @MainActor
    // Revert-check: fails if the create-new path stops calling
    // `preserveSupersededOptimisticContentIfNeeded` before consumption — the
    // snippet-truncated echo row would keep Gmail's preview text instead of
    // the authored bodyText/cleanedSnippet/chatPreviewText for both the
    // in-flight and ambiguous marker states this test drives end-to-end.
    func testSaveMessage_deterministicLocalMarkerEchoPreservesOptimisticAuthoredContent() async throws {
        let persister = makePersister()
        let context = coreDataStack.newBackgroundContext()
        let authoredBody = """
        Can we please see alts for:

        Primary bedroom drapery
        Kitchen backsplash

        Thank you!
        """
        let authoredCleanedSnippet =
            "Can we please see alts for: Primary bedroom drapery Kitchen backsplash Thank you!"
        let snippetOnlyBody = "Can we please see alts for:"
        let markerCases = [
            ("in-flight", OutboundSendRemoteState.inFlightMessageID),
            ("ambiguous", OutboundSendRemoteState.ambiguousMessageID)
        ]

        for (suffix, remoteState) in markerCases {
            let optimisticID = "optimistic-body-\(suffix)"
            let remoteID = "remote-body-\(suffix)"
            try await seedOptimisticSend(
                optimisticID: optimisticID,
                remoteMessageID: remoteState,
                authoredBody: authoredBody,
                cleanedSnippet: authoredCleanedSnippet,
                chatPreviewText: authoredBody,
                in: context
            )

            let echo = GmailMessageBuilder()
                .withId(remoteID)
                .withThreadId("remote-body-thread-\(suffix)")
                .sent()
                .withFrom(Self.myEmail, name: "Me")
                .withTo(["friend@example.com"])
                .withMessageId(
                    MimeBuilder.messageId(forOptimisticMessageID: optimisticID)
                )
                .withSnippet(snippetOnlyBody)
                .withBodyText(snippetOnlyBody)
                .build()

            let disposition = try await persister.saveMessage(
                echo,
                myAliases: [Self.myEmail],
                in: context
            )
            XCTAssertEqual(disposition, .persisted, suffix)
            try await coreDataStack.saveAsync(context: context)

            let state = try await context.perform {
                let remoteRequest = Message.fetchRequest()
                remoteRequest.predicate = MessagePredicates.id(remoteID)
                remoteRequest.fetchLimit = 1
                let remoteMessage = try XCTUnwrap(context.fetch(remoteRequest).first)

                let optimisticRequest = Message.fetchRequest()
                optimisticRequest.predicate = MessagePredicates.id(optimisticID)

                let mutationRequest = OutboundSendMutationRecord.fetchRequest()
                mutationRequest.predicate = NSPredicate(
                    format: "id == %@",
                    optimisticID
                )

                return (
                    bodyText: remoteMessage.bodyText,
                    cleanedSnippet: remoteMessage.cleanedSnippet,
                    chatPreviewText: remoteMessage.chatPreviewText,
                    optimisticCount: try context.count(for: optimisticRequest),
                    mutationCount: try context.count(for: mutationRequest)
                )
            }

            XCTAssertEqual(state.bodyText, authoredBody, suffix)
            XCTAssertEqual(state.cleanedSnippet, authoredCleanedSnippet, suffix)
            XCTAssertEqual(state.chatPreviewText, authoredBody, suffix)
            XCTAssertEqual(state.optimisticCount, 0, suffix)
            XCTAssertEqual(state.mutationCount, 0, suffix)
        }
    }

    /// A reply typed on several lines keeps them when Gmail's copy replaces the optimistic
    /// row. The echo is what the app sends for it, built by its own reply builder with the
    /// quoted original: ingest derives the echo's preview from that HTML, and its unwrapping
    /// of hard-wrapped lines rewrites every single line break, either joining the two lines
    /// ("…reply second line third line…") or setting them apart with a blank line ("Hi
    /// Alice," then a blank line then "Thanks for this."), so the bubble, which draws
    /// `chatPreviewText`, was redrawn a line shorter or two lines taller about a second
    /// after every such reply (Kevin, 2026-12-12: "the chat bubble jumps around").
    ///
    /// Revert-check: without the `previewKeepingAuthoredLineBreaks` assignment in
    /// `preserveSupersededOptimisticContentIfNeeded` the echo stores the derived text, which
    /// each failure names.
    @MainActor
    func testSaveMessage_echoOfAReplyTypedOnSeveralLines_keepsItsLineBreaks() async throws {
        let persister = makePersister()
        let context = coreDataStack.newBackgroundContext()
        let quoted = QuotedMessage(
            senderName: "Friend",
            senderEmail: "friend@example.com",
            date: Date(timeIntervalSince1970: 1_800_000_000),
            body: "I can book a table for seven if that suits everyone."
        )
        let cases: [(suffix: String, typed: String, derived: String)] = [
            (
                "joined",
                "First line of a longer reply\nsecond line\nthird line\nand a fourth line to finish",
                "First line of a longer reply second line third line and a fourth line to finish"
            ),
            (
                "set-apart",
                "Hi Alice,\nThanks for this.\nSee you Friday.",
                "Hi Alice,\n\nThanks for this.\n\nSee you Friday."
            )
        ]

        for (suffix, typed, derived) in cases {
            let optimisticID = "optimistic-line-breaks-\(suffix)"
            let remoteID = "remote-line-breaks-\(suffix)"
            try await seedOptimisticSend(
                optimisticID: optimisticID,
                remoteMessageID: OutboundSendRemoteState.inFlightMessageID,
                authoredBody: typed,
                cleanedSnippet: typed.replacingOccurrences(of: "\n", with: " "),
                chatPreviewText: typed,
                in: context
            )
            let plain = MimeBuilder.formatReplyBody(body: typed, originalMessage: quoted)
            let html = MimeBuilder.formatReplyHTMLBody(body: typed, originalMessage: quoted)
            // The premise: left to itself, ingest rewrites the typed line breaks.
            XCTAssertEqual(
                MessageProcessor.deriveHTMLChatPreviewAndVerdict(
                    from: html,
                    classifiesRichContent: false,
                    formatsSignOffLineBreaks: false
                ).mainText,
                derived,
                suffix
            )
            let echo = GmailMessageBuilder()
                .withId(remoteID)
                .withThreadId("remote-line-breaks-thread-\(suffix)")
                .sent()
                .withFrom(Self.myEmail, name: "Me")
                .withTo(["friend@example.com"])
                .withMessageId(MimeBuilder.messageId(forOptimisticMessageID: optimisticID))
                .withSnippet(String(plain.replacingOccurrences(of: "\r\n", with: " ").prefix(100)))
                .withBodyText(plain)
                .withBodyHtml(html)
                .build()

            let disposition = try await persister.saveMessage(echo, myAliases: [Self.myEmail], in: context)
            XCTAssertEqual(disposition, .persisted, suffix)
            try await coreDataStack.saveAsync(context: context)

            let stored: (chatPreviewText: String?, optimisticCount: Int) = try await context.perform {
                let remoteRequest = Message.fetchRequest()
                remoteRequest.predicate = MessagePredicates.id(remoteID)
                remoteRequest.fetchLimit = 1
                let remoteMessage = try XCTUnwrap(context.fetch(remoteRequest).first)
                let optimisticRequest = Message.fetchRequest()
                optimisticRequest.predicate = MessagePredicates.id(optimisticID)
                return (remoteMessage.chatPreviewText, try context.count(for: optimisticRequest))
            }
            XCTAssertEqual(stored.chatPreviewText, typed, suffix)
            XCTAssertEqual(stored.optimisticCount, 0, suffix)
        }
    }

    /// The typed text is taken only where ingest's text is the same to the body comparison
    /// (`normalizedBodyComparisonText`): where it has other words (it removed a typed line it
    /// read as a quote, or the echo is another text), or there is nothing typed or nothing
    /// derived, the derived value stays as it was. That comparison reads past whitespace and
    /// past the spelling of an HTML entity, so a typed `&amp;` the derivation decoded stays as
    /// typed, which is what the optimistic bubble showed.
    ///
    /// Revert-check: `previewKeepingAuthoredLineBreaks` without its comparison of the two
    /// texts' words (the typed text wherever both exist) fails the third assertion.
    func testPreviewKeepingAuthoredLineBreaks_takesTheTypedTextOnlyWhereTheWordsAreTheSame() {
        XCTAssertEqual(
            MessagePersister.previewKeepingAuthoredLineBreaks(
                authored: "Milk\neggs\n\nand bread",
                derived: "Milk eggs and bread"
            ),
            "Milk\neggs\n\nand bread"
        )
        XCTAssertEqual(
            MessagePersister.previewKeepingAuthoredLineBreaks(
                authored: "Tom &amp; Jerry\nand friends",
                derived: "Tom & Jerry and friends"
            ),
            "Tom &amp; Jerry\nand friends"
        )
        XCTAssertEqual(
            MessagePersister.previewKeepingAuthoredLineBreaks(
                authored: "Here is what they said\n> a quoted line",
                derived: "Here is what they said"
            ),
            "Here is what they said"
        )
        XCTAssertEqual(
            MessagePersister.previewKeepingAuthoredLineBreaks(authored: "Same text", derived: "Same text"),
            "Same text"
        )
        XCTAssertNil(MessagePersister.previewKeepingAuthoredLineBreaks(authored: "Typed", derived: nil))
        XCTAssertEqual(
            MessagePersister.previewKeepingAuthoredLineBreaks(authored: nil, derived: "Derived"),
            "Derived"
        )
        XCTAssertEqual(
            MessagePersister.previewKeepingAuthoredLineBreaks(authored: "  \n", derived: "Derived"),
            "Derived"
        )
    }

    // Revert-check: fails if the update path's preview overwrite stops routing
    // through `richerSupersededPreview` when `shouldPreserveOutgoingLocalBodyText`
    // holds — re-syncing the same snippet-truncated echo would revert
    // cleanedSnippet/chatPreviewText to Gmail's truncated preview while
    // bodyText keeps the authored text, resurrecting the truncated bubble the
    // create path's preservation just fixed.
    @MainActor
    func testSaveMessage_truncatedEchoRefetchKeepsPreservedPreviews() async throws {
        let persister = makePersister()
        let context = coreDataStack.newBackgroundContext()
        let authoredBody = "Line one\n\nLine two\n\nThank you!"
        let authoredCleanedSnippet = "Line one Line two Thank you!"
        let snippetOnlyBody = "Line one"
        let optimisticID = "optimistic-refetch"
        let remoteID = "remote-refetch"
        try await seedOptimisticSend(
            optimisticID: optimisticID,
            remoteMessageID: OutboundSendRemoteState.inFlightMessageID,
            authoredBody: authoredBody,
            cleanedSnippet: authoredCleanedSnippet,
            chatPreviewText: authoredBody,
            in: context
        )

        let echo = GmailMessageBuilder()
            .withId(remoteID)
            .withThreadId("remote-refetch-thread")
            .sent()
            .withFrom(Self.myEmail, name: "Me")
            .withTo(["friend@example.com"])
            .withMessageId(
                MimeBuilder.messageId(forOptimisticMessageID: optimisticID)
            )
            .withSnippet(snippetOnlyBody)
            .withBodyText(snippetOnlyBody)
            .build()

        // First arrival: the create path preserves the authored content and
        // consumes the optimistic row.
        _ = try await persister.saveMessage(echo, myAliases: [Self.myEmail], in: context)
        try await coreDataStack.saveAsync(context: context)

        // Refetch of the SAME truncated echo takes the update path, which
        // must not undo the preservation.
        let disposition = try await persister.saveMessage(
            echo,
            myAliases: [Self.myEmail],
            in: context
        )
        XCTAssertEqual(disposition, .persisted)
        try await coreDataStack.saveAsync(context: context)

        let state = try await context.perform {
            let request = Message.fetchRequest()
            request.predicate = MessagePredicates.id(remoteID)
            request.fetchLimit = 1
            let remoteMessage = try XCTUnwrap(context.fetch(request).first)
            return (
                bodyText: remoteMessage.bodyText,
                cleanedSnippet: remoteMessage.cleanedSnippet,
                chatPreviewText: remoteMessage.chatPreviewText
            )
        }

        XCTAssertEqual(state.bodyText, authoredBody)
        XCTAssertEqual(state.cleanedSnippet, authoredCleanedSnippet)
        XCTAssertEqual(state.chatPreviewText, authoredBody)
    }

    /// What one will-save of the sync context read, as values.
    private struct WillSaveReading: Equatable, Sendable {
        /// `VirtualScrollState.sendEchoIDs(ofRecordsDeletedIn:)`'s answer there.
        let sendEchoIDs: [String: String]
        /// Whether each send record among the pending deletions was a fault, before the
        /// reader ran and after it.
        let deletedRecordsWereFaultsBefore: [Bool]
        let deletedRecordsWereFaultsAfter: [Bool]
        /// The IDs of the messages the save inserts.
        let insertedMessageIDs: [String]
        /// The object-ID URIs of the messages the save deletes, read without touching a
        /// property of them.
        let deletedMessageObjectURIs: [String]
    }

    /// The Core Data behaviour the open chat's exact echo pairing rests on, measured against
    /// the real consume (`consumeRemoteCommittedSendMutation`), with nothing of it faked:
    /// when sync stores the echo of a send whose record is committed to the echo's Gmail ID,
    /// and Gmail replaced the echo's Message-ID, the will-save of the save that carries the
    /// echo can read the pair off the record that save deletes. The record is among the
    /// context's pending deletions there and is no fault, so
    /// `VirtualScrollState.sendEchoIDs(ofRecordsDeletedIn:)` names (Gmail ID → optimistic ID)
    /// and fires none; the echo's insert and the optimistic message's delete are in the same
    /// save. A transcript reads this at will-save because that is posted before the commit,
    /// and the merge follows the commit.
    ///
    /// The send is stored by a context of its own, as the send service stores it, so the
    /// sync context meets the record only through the persister's own reads; and the save is
    /// the fetch phase's batch save (`MessageFetchPhase`, `context.save()` inside `perform`),
    /// which is where the run commits it. The observer copies values out on the saving queue
    /// and everything is asserted after the save returns.
    ///
    /// Revert-check: `context.delete(record)` taken out of
    /// `MessagePersister.consumeRemoteCommittedSendMutation` leaves nothing to read (the pair
    /// assertion fails), and `VirtualScrollState.sendEchoIDs(ofRecordsDeletedIn:)` answering
    /// nothing fails it too. If this fails with both in place, the record is not readable at
    /// will-save and the transcript's capture reads nothing: its pairing falls back to the
    /// merge's own record and the swap's shape.
    @MainActor
    func testSaveMessages_echoOfACommittedSendWithAReplacedMessageID_namesItsPairAtTheSavesWillSave() async throws {
        let persister = makePersister()
        let optimisticID = "optimistic-will-save-pair"
        let remoteID = "remote-will-save-pair"
        let replacedMessageID = "<CALGRnD8synthetic@mail.gmail.com>"
        XCTAssertNil(MimeBuilder.optimisticMessageID(from: replacedMessageID), "The fixture's header must name no send")
        let optimisticMessageURI = try await seedOptimisticSend(
            optimisticID: optimisticID,
            remoteMessageID: remoteID,
            in: coreDataStack.newBackgroundContext()
        )
        let echo = GmailMessageBuilder()
            .withId(remoteID)
            .withThreadId("remote-thread")
            .sent()
            .withFrom(Self.myEmail, name: "Me")
            .withTo(["friend@example.com"])
            .withMessageId(replacedMessageID)
            .withBodyText("This is the full body text of the test message.")
            .build()

        let context = coreDataStack.newBackgroundContext()
        let readings = OSAllocatedUnfairLock(initialState: [WillSaveReading]())
        let observer = NotificationCenter.default.addObserver(
            forName: .NSManagedObjectContextWillSave,
            object: context,
            queue: nil
        ) { notification in
            // On the saving context's queue, inside its save: values only leave.
            guard let saving = notification.object as? NSManagedObjectContext else { return }
            let deletedRecords = saving.deletedObjects.compactMap { $0 as? OutboundSendMutationRecord }
            let faultsBefore = deletedRecords.map(\.isFault)
            let sendEchoIDs = VirtualScrollState.sendEchoIDs(ofRecordsDeletedIn: saving)
            let reading = WillSaveReading(
                sendEchoIDs: sendEchoIDs,
                deletedRecordsWereFaultsBefore: faultsBefore,
                deletedRecordsWereFaultsAfter: deletedRecords.map(\.isFault),
                insertedMessageIDs: saving.insertedObjects.compactMap { ($0 as? Message)?.id },
                deletedMessageObjectURIs: saving.deletedObjects
                    .filter { $0 is Message }
                    .map { $0.objectID.uriRepresentation().absoluteString }
            )
            readings.withLock { $0.append(reading) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let report = try await persister.saveMessages([echo], myAliases: [Self.myEmail], in: context)
        XCTAssertEqual(report.persistedIds, [remoteID])
        XCTAssertEqual(readings.withLock { $0 }, [], "The persister saves nothing itself: the run's save point does")
        // The fetch phase's batch save.
        try await context.perform {
            try context.save()
        }

        let read = readings.withLock { $0 }
        XCTAssertEqual(read.count, 1, "One save, one will-save")
        let reading = try XCTUnwrap(read.first)
        XCTAssertEqual(reading.sendEchoIDs, [remoteID: optimisticID], "The consumed record names the pair at will-save")
        XCTAssertEqual(reading.deletedRecordsWereFaultsBefore, [false], "The consumed record is realized, so reading it fires no fault")
        XCTAssertEqual(reading.deletedRecordsWereFaultsAfter, [false])
        XCTAssertEqual(reading.insertedMessageIDs, [remoteID], "The echo's insert is in the same save")
        XCTAssertEqual(
            reading.deletedMessageObjectURIs,
            [optimisticMessageURI],
            "The optimistic message's delete is in the same save"
        )

        let stored: (echoMessageID: String?, optimisticMessages: Int, records: Int) = try await context.perform {
            let request = Message.fetchRequest()
            request.predicate = MessagePredicates.id(remoteID)
            request.fetchLimit = 1
            let echoMessageID = try XCTUnwrap(context.fetch(request).first).messageId
            let optimisticRequest = Message.fetchRequest()
            optimisticRequest.predicate = MessagePredicates.id(optimisticID)
            let recordRequest = OutboundSendMutationRecord.fetchRequest()
            recordRequest.predicate = NSPredicate(format: "id == %@", optimisticID)
            return (echoMessageID, try context.count(for: optimisticRequest), try context.count(for: recordRequest))
        }
        XCTAssertEqual(stored.echoMessageID, replacedMessageID, "The echo stores the header Gmail gave it")
        XCTAssertEqual(stored.optimisticMessages, 0)
        XCTAssertEqual(stored.records, 0)
    }

    @MainActor
    func testUnprocessablePayloadReportsUnprocessable() async throws {
        let persister = makePersister()
        let context = coreDataStack.newBackgroundContext()

        // No payload/headers: MessageProcessor deterministically returns nil.
        let raw = GmailMessage(
            id: "m-raw",
            threadId: "t-raw",
            labelIds: ["INBOX"],
            snippet: nil,
            historyId: nil,
            internalDate: nil,
            payload: nil,
            sizeEstimate: nil
        )
        let report = try await persister.saveMessages([raw], myAliases: [Self.myEmail], in: context)

        XCTAssertEqual(report.unprocessableIds, ["m-raw"])
        XCTAssertTrue(report.failedIds.isEmpty)
        XCTAssertTrue(report.persistedIds.isEmpty)
    }

    @MainActor
    func testConversationRoutingFailureReportsFailed() async throws {
        struct RoutingFailure: Error {}
        let persister = makePersister(conversationCreationError: RoutingFailure())
        let context = coreDataStack.newBackgroundContext()

        let report = try await persister.saveMessages(
            [makeFullMessage(id: "m-doomed")],
            myAliases: [Self.myEmail],
            in: context
        )

        XCTAssertEqual(report.failedIds, ["m-doomed"], "A routing failure is a blocking per-message failure")
        XCTAssertTrue(report.persistedIds.isEmpty)
    }

    /// A full disk can surface from conversation routing (its shell-context save fails with
    /// `SQLITE_FULL`) before any body write, as for a plain-text message. That proves nothing
    /// about the message, so it aborts the run like a full-disk body write instead of becoming a
    /// per-message `.failed` that spends the escape hatch.
    /// Revert-check: the `catch let error where StorageErrorClassifier.isOutOfSpace(error)` arm
    /// around `createNewMessage` in `MessagePersister.persist` (the message is then `.failed`).
    @MainActor
    func testConversationRoutingOutOfSpace_abortsTheBatchWithNoVerdictOrRow() async throws {
        let sqliteFull = NSError(
            domain: NSCocoaErrorDomain,
            code: NSPersistentStoreSaveError,
            userInfo: [NSSQLiteErrorDomain: NSNumber(value: StorageErrorClassifier.SQLiteResultCode.full)]
        )
        let persister = makePersister(conversationCreationError: sqliteFull)
        let context = coreDataStack.newBackgroundContext()

        do {
            _ = try await persister.saveMessages(
                [makeFullMessage(id: "m-routing-enospc")],
                myAliases: [Self.myEmail],
                in: context
            )
            XCTFail("A full disk during routing must abort the batch")
        } catch let abort as SyncResourceAbort {
            XCTAssertEqual(abort, .insufficientStorage)
        }

        let rowCount = await messageCount(in: context)
        XCTAssertEqual(rowCount, 0)
    }

    /// A failed existing-message lookup must be `.lookupFailed` — creating
    /// anyway could insert a duplicate of a row that exists but could not be
    /// read.
    @MainActor
    func testFailedLookupReportsLookupFailedNotNotPresent() async throws {
        let persister = makePersister()
        let failingContext = try FailingReadStore.makeFailingContext()

        let processed = try await persister.prepareMessage(
            makeFullMessage(id: "m-unreadable"),
            myAliases: [Self.myEmail]
        )
        guard case .processed(let processedMessage) = processed else {
            return XCTFail("Fixture must prepare successfully")
        }

        let outcome = await persister.updateExistingMessageOutcome(
            processedMessage,
            labelIds: nil,
            myAliases: [Self.myEmail],
            modificationTransaction: nil,
            reroutedSourceRollupBuffer: nil,
            remoteCommittedSendMutation: nil,
            in: failingContext
        )

        XCTAssertEqual(outcome, .lookupFailed)
    }

    /// The full pipeline mapping: a failed lookup surfaces as `.failed` in
    /// the report (not persisted, not silently created).
    @MainActor
    func testFailedLookupSurfacesAsFailedInReport() async throws {
        let persister = makePersister()
        let failingContext = try FailingReadStore.makeFailingContext()

        let report = try await persister.saveMessages(
            [makeFullMessage(id: "m-unreadable")],
            myAliases: [Self.myEmail],
            in: failingContext
        )

        XCTAssertEqual(report.failedIds, ["m-unreadable"])
        XCTAssertTrue(report.persistedIds.isEmpty)
    }

    private struct OptimisticState: Equatable {
        let messages: Int
        let mutationRecords: Int
        let conversations: Int
    }

    /// - Returns: the optimistic message's object-ID URI.
    @discardableResult
    private func seedOptimisticSend(
        optimisticID: String,
        remoteMessageID: String,
        authoredBody: String = "This is the full body text of the test message.",
        cleanedSnippet: String? = nil,
        chatPreviewText: String? = nil,
        in context: NSManagedObjectContext
    ) async throws -> String {
        try await context.perform {
            let conversation = ConversationBuilder()
                .withDisplayName("Optimistic send")
                .withSnippet("Authored body")
                .withLastMessageDate(Date())
                .visible()
                .build(in: context)
            let message = MessageBuilder()
                .withId(optimisticID)
                .withThreadId("optimistic-thread")
                .withSnippet("Authored body")
                .withBody(authoredBody)
                .fromMe()
                .inConversation(conversation)
                .build(in: context)
            message.cleanedSnippet = cleanedSnippet
            message.chatPreviewText = chatPreviewText
            message.messageId = MimeBuilder.messageId(
                forOptimisticMessageID: optimisticID
            )
            try context.obtainPermanentIDs(for: [conversation, message])

            let record = context.insertTestObject(OutboundSendMutationRecord.self)
            record.id = optimisticID
            record.createdAt = Date()
            record.hidden = false
            record.newlyInsertedConversation = true
            record.conversationId = conversation.id
            record.conversationURI = conversation.objectID.uriRepresentation().absoluteString
            record.remoteCommittedMessageId = remoteMessageID
            record.remoteCommittedThreadId = OutboundSendRecordState.Marker(storedValue: remoteMessageID) != nil
                ? nil
                : "remote-thread"
            try context.save()
            return message.objectID.uriRepresentation().absoluteString
        }
    }

    private func durableOptimisticState(
        optimisticID: String
    ) async throws -> OptimisticState {
        let context = coreDataStack.newBackgroundContext()
        return try await context.perform {
            let messageRequest = Message.fetchRequest()
            messageRequest.predicate = MessagePredicates.id(optimisticID)
            messageRequest.includesPendingChanges = false

            let mutationRequest = OutboundSendMutationRecord.fetchRequest()
            mutationRequest.predicate = NSPredicate(format: "id == %@", optimisticID)
            mutationRequest.includesPendingChanges = false

            let conversationRequest = Conversation.fetchRequest()
            conversationRequest.includesPendingChanges = false

            return OptimisticState(
                messages: try context.count(for: messageRequest),
                mutationRecords: try context.count(for: mutationRequest),
                conversations: try context.count(for: conversationRequest)
            )
        }
    }
}
