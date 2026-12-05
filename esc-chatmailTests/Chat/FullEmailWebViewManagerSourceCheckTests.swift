import XCTest
@testable import esc_chatmail

/// An open of a warmed email checks its source without reading and hashing the body when the
/// message file's signature (a stat) is still the one the warm saw before its read
/// (architecture review 2026-11, `web-content-rendering#4`). A changed file falls back to the
/// content check, which alone decides whether the payload is reused.
@MainActor
final class FullEmailWebViewManagerSourceCheckTests: XCTestCase {
    private var messagesDirectory: URL!
    private var contentHandler: HTMLContentHandler!
    private var canonicalLoader: RecordingCanonicalLoader!

    override func setUp() {
        super.setUp()
        messagesDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "FullEmailWebViewManagerSourceCheckTests-\(UUID().uuidString)"
        )
        contentHandler = HTMLContentHandler(messagesDirectory: messagesDirectory)
        canonicalLoader = RecordingCanonicalLoader(
            base: CanonicalEmailContentLoader(contentHandler: contentHandler, recoveryService: SourceCheckNoRecovery())
        )
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: messagesDirectory)
        super.tearDown()
    }

    func testWarm_currentPreparedPayload_readsNoBody() async {
        let (manager, request) = await warmedManager(html: "<html><body>Warm</body></html>")
        defer { manager.clear() }
        let before = canonicalLoader.loadCount
        XCTAssertGreaterThan(before, 0)
        await manager.warm(request: request, message: nil)
        XCTAssertEqual(canonicalLoader.loadCount, before)
    }

    func testWarm_rewrittenMessageFile_warmsAgain() async {
        let (manager, request) = await warmedManager(html: "<html><body>Old</body></html>")
        defer { manager.clear() }
        let before = canonicalLoader.loadCount
        _ = contentHandler.saveHTML("<html><body>New content</body></html>", for: request.messageId)
        await manager.warm(request: request, message: nil)
        XCTAssertEqual(canonicalLoader.loadCount, before + 1)
    }

    func testWarm_afterARemoteImageFallbackLands_buildsThePayloadAgain() async {
        let (manager, request) = await warmedManager(html: "<html><body>Fallback</body></html>")
        defer { manager.clear() }
        let loaded = expectation(description: "fallback re-warms")
        let before = canonicalLoader.loadCount
        canonicalLoader.setAfterRead { loaded.fulfill() }
        NotificationCenter.default.post(
            name: HTMLContentLoader.remoteImageAttachmentFallbackDidWarmNotification,
            object: nil,
            userInfo: [HTMLContentLoader.remoteImageAttachmentFallbackMessageIdUserInfoKey: request.messageId]
        )
        await fulfillment(of: [loaded], timeout: 5)
        XCTAssertEqual(canonicalLoader.loadCount, before + 1)
    }

    /// Revert-check: making `currentSourceSignature(for:request:)` always run the content check
    /// (comparing against a different signature) fails this.
    func testOpen_unchangedMessageFile_skipsTheContentCheck() async throws {
        let (manager, request) = await warmedManager(html: "<html><body><p>Unchanged</p></body></html>")
        defer { manager.clear() }
        let checksBefore = canonicalLoader.contentCheckCount

        let prepared = manager.preparedOpenArtifact(request: request, message: nil, width: nil)

        XCTAssertNotNil(prepared)
        XCTAssertEqual(canonicalLoader.contentCheckCount - checksBefore, 0)
    }

    /// A rewritten file has a new signature, so the content check runs: other content makes the
    /// payload stale, the same content rewritten keeps it.
    ///
    /// Revert-check: dropping the `== warmedFileSignature` comparison from
    /// `FullEmailWebViewManager.currentSourceSignature(for:request:)` fails this.
    func testOpen_rewrittenMessageFile_runsTheContentCheck() async throws {
        let original = "<html><body><p>Original</p></body></html>"
        let (manager, request) = await warmedManager(html: original)
        defer { manager.clear() }

        _ = contentHandler.saveHTML(original, for: request.messageId)
        let checksBeforeSame = canonicalLoader.contentCheckCount
        let sameContent = manager.preparedOpenArtifact(request: request, message: nil, width: nil)
        XCTAssertNotNil(sameContent, "The same content rewritten is still reusable")
        XCTAssertEqual(canonicalLoader.contentCheckCount - checksBeforeSame, 1)

        _ = contentHandler.saveHTML("<html><body><p>Changed</p></body></html>", for: request.messageId)
        let checksBeforeChanged = canonicalLoader.contentCheckCount
        let changedContent = manager.preparedOpenArtifact(request: request, message: nil, width: nil)
        XCTAssertNil(changedContent, "Changed content makes the payload stale")
        XCTAssertEqual(canonicalLoader.contentCheckCount - checksBeforeChanged, 1)
    }

    /// The warm records the message file's signature for a body read from it. That it is taken
    /// before the read is pinned by `testWarm_bodyWrittenAfterItsRead_missesReuse`.
    ///
    /// Revert-check: passing no signature to `WarmedOriginalEmailHTML` from
    /// `warmOriginalEmailSource` fails this.
    func testWarm_recordsTheMessageFileSignature() async throws {
        let messageId = "source-check-signature-\(UUID().uuidString)"
        _ = contentHandler.saveHTML("<html><body><p>Signed</p></body></html>", for: messageId)
        let loader = makeLoader()

        let maybeWarmed = await loader.warmOriginalEmailSource(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: nil,
            senderEmail: "sender@example.com",
            subject: "Subject"
        )
        let warmed = try XCTUnwrap(maybeWarmed)

        XCTAssertEqual(warmed.sourceLocation, .messageFile)
        XCTAssertNotNil(warmed.messageFileSignature)
        XCTAssertEqual(
            warmed.messageFileSignature,
            contentHandler.messageFileSignature(for: messageId, expectedGeneration: nil)
        )
    }

    /// A body written after the warm's read, while the warm still holds the token it took before
    /// the read, is newer than the payload: the open sees another signature, checks the content,
    /// and misses reuse. That order is the shortcut's one safety property: a token taken after the
    /// read describes the new body, and the open reused the old one while the file held the new.
    ///
    /// Revert-check: moving the `currentMessageFileSignature` read in
    /// `OriginalEmailSourceLoader.warmOriginalEmailSource` after `loadCanonicalEmailContent` fails
    /// this.
    func testWarm_bodyWrittenAfterItsRead_missesReuse() async throws {
        let messageId = "source-check-late-write-\(UUID().uuidString)"
        _ = contentHandler.saveHTML("<html><body><p>Old body</p></body></html>", for: messageId)
        let handler: HTMLContentHandler = contentHandler
        canonicalLoader.setAfterRead {
            _ = handler.saveHTML("<html><body><p>New body, written after the read</p></body></html>", for: messageId)
        }
        let request = makeRequest(messageId: messageId)
        let manager = FullEmailWebViewManager(loader: makeLoader())
        defer { manager.clear() }
        await manager.warm(request: request, message: nil)
        XCTAssertTrue(manager.hasPreparedPayloadForTesting(messageId: messageId), "Precondition")

        let prepared = manager.preparedOpenArtifact(request: request, message: nil, width: nil)

        XCTAssertNil(prepared, "A body written after the warm's read is newer than the payload")
    }

    /// A body deleted after the warm is a body to fetch again, never the payload's.
    ///
    /// Revert-check: dropping the `== warmedFileSignature` comparison from
    /// `FullEmailWebViewManager.currentSourceSignature(for:request:)` fails this.
    func testOpen_bodyDeletedAfterTheWarm_missesReuse() async throws {
        let (manager, request) = await warmedManager(html: "<html><body><p>Soon gone</p></body></html>")
        defer { manager.clear() }
        contentHandler.deleteHTML(for: request.messageId)

        let prepared = manager.preparedOpenArtifact(request: request, message: nil, width: nil)

        XCTAssertNil(prepared)
    }

    // MARK: - Fixtures

    private func makeRequest(messageId: String) -> OriginalEmailWarmRequest {
        OriginalEmailWarmRequest(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: "Body \(messageId)",
            senderEmail: "sender@example.com",
            subject: "Subject"
        )
    }

    private func warmedManager(html: String) async -> (FullEmailWebViewManager, OriginalEmailWarmRequest) {
        let messageId = "source-check-\(UUID().uuidString)"
        _ = contentHandler.saveHTML(html, for: messageId)
        let request = OriginalEmailWarmRequest(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: "Body \(messageId)",
            senderEmail: "sender@example.com",
            subject: "Subject"
        )
        let manager = FullEmailWebViewManager(loader: makeLoader())
        await manager.warm(request: request, message: nil)
        XCTAssertTrue(manager.hasPreparedPayloadForTesting(messageId: messageId), "Precondition")
        return (manager, request)
    }

    private func makeLoader() -> OriginalEmailSourceLoader {
        let recoveryService = SourceCheckNoRecovery()
        return OriginalEmailSourceLoader(
            canonicalContentLoader: canonicalLoader,
            htmlContentLoader: HTMLContentLoader(
                contentHandler: contentHandler,
                sanitizer: .shared,
                remoteImageAttachmentFallback: HTMLRemoteImageAttachmentFallback(
                    requestExecutor: { _ in throw URLError(.unsupportedURL) }
                ),
                recoveryService: recoveryService
            ),
            renderedMessageCache: RenderedMessageCache()
        )
    }
}

/// Forwards to a real loader and counts the content checks (`currentHTMLSourceSignature`, which
/// reads and hashes the body). `@unchecked Sendable`: the count is kept under `lock`; `base` is set
/// once.
private final class RecordingCanonicalLoader: CanonicalEmailContentLoading, @unchecked Sendable {
    private let base: CanonicalEmailContentLoader
    private let lock = NSLock()
    private var loads = 0
    var loadCount: Int { lock.withLock { loads } }
    private var contentChecks = 0
    private var afterRead: (@Sendable () -> Void)?

    init(base: CanonicalEmailContentLoader) {
        self.base = base
    }

    var contentCheckCount: Int {
        lock.withLock { contentChecks }
    }

    /// Runs `hook` once, right after the next body read returns (a write landing between the read
    /// and what follows it).
    func setAfterRead(_ hook: @escaping @Sendable () -> Void) {
        lock.withLock { afterRead = hook }
    }

    private func takeAfterRead() -> (@Sendable () -> Void)? {
        lock.withLock {
            let hook = afterRead
            afterRead = nil
            return hook
        }
    }

    func loadCanonicalEmailContent(
        messageId: String,
        bodyStorageURI: String?,
        bodyText: String?,
        allowRecovery: Bool
    ) async -> CanonicalEmailContent? {
        await base.loadCanonicalEmailContent(
            messageId: messageId,
            bodyStorageURI: bodyStorageURI,
            bodyText: bodyText,
            allowRecovery: allowRecovery
        )
    }

    func loadCanonicalEmailContent(
        messageId: String,
        bodyStorageURI: String?,
        bodyText: String?,
        allowRecovery: Bool,
        expectedAccountGeneration: HTMLContentAccountGeneration?
    ) async -> CanonicalEmailContent? {
        lock.withLock { loads += 1 }
        let content = await base.loadCanonicalEmailContent(
            messageId: messageId,
            bodyStorageURI: bodyStorageURI,
            bodyText: bodyText,
            allowRecovery: allowRecovery,
            expectedAccountGeneration: expectedAccountGeneration
        )
        takeAfterRead()?()
        return content
    }

    func recoverCanonicalEmailContent(messageId: String, bodyText: String?) async -> CanonicalEmailContent? {
        await base.recoverCanonicalEmailContent(messageId: messageId, bodyText: bodyText)
    }

    func recoverCanonicalEmailContent(
        messageId: String,
        bodyText: String?,
        expectedAccountGeneration: HTMLContentAccountGeneration?
    ) async -> CanonicalEmailContent? {
        await base.recoverCanonicalEmailContent(
            messageId: messageId,
            bodyText: bodyText,
            expectedAccountGeneration: expectedAccountGeneration
        )
    }

    func currentHTMLSourceSignature(messageId: String, bodyStorageURI: String?) -> String? {
        lock.withLock { contentChecks += 1 }
        return base.currentHTMLSourceSignature(messageId: messageId, bodyStorageURI: bodyStorageURI)
    }

    func currentMessageFileSignature(messageId: String) -> String? {
        base.currentMessageFileSignature(messageId: messageId)
    }

    func currentMessageFileSignature(
        messageId: String,
        expectedAccountGeneration: HTMLContentAccountGeneration?
    ) -> String? {
        base.currentMessageFileSignature(messageId: messageId, expectedAccountGeneration: expectedAccountGeneration)
    }
}

/// Recovers nothing: these tests use only HTML saved to their own directory.
private struct SourceCheckNoRecovery: HTMLContentRecovering {
    func recoverHTMLContent(messageId: String) async -> String? {
        nil
    }
}
