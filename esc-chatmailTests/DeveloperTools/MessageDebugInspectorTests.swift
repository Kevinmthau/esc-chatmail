import CoreData
import XCTest
@testable import esc_chatmail

/// `MessageDebugInspector` with its loaders injected: the account fence, local-only rows and
/// a failed stage that the report records rather than throwing on.
@MainActor
final class MessageDebugInspectorTests: XCTestCase {
    private var stack: TestCoreDataStack!
    private var context: NSManagedObjectContext!
    private var messagesDirectory: URL!
    private var handler: HTMLContentHandler!

    override func setUp() async throws {
        try await super.setUp()
        stack = TestCoreDataStack()
        context = stack.makeMainQueueViewContext()
        messagesDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MessageDebugInspectorTests-\(UUID().uuidString)", isDirectory: true)
        handler = HTMLContentHandler(messagesDirectory: messagesDirectory)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: messagesDirectory)
        handler = nil
        context = nil
        stack = nil
        try await super.tearDown()
    }

    func testRequest_savedMessage_readsItsValues() throws {
        let message = MessageBuilder().withId("18abc").withSubject("Hello").build(in: context)
        try context.save()

        let request = try XCTUnwrap(MessageDebugInspector(context: context, dependencies: dependencies())
            .request(for: message.objectID))

        XCTAssertEqual(request.gmailMessageID, "18abc")
        XCTAssertEqual(request.subject, "Hello")
        XCTAssertFalse(request.isLocalOnly)
    }

    /// Revert-check: the `!request.isLocalOnly` guard in `MessageDebugInspector.rawMessage`.
    func testRawMessage_optimisticSend_isNotFetched() async throws {
        let message = MessageBuilder().withId("local-1").fromMe().build(in: context)
        message.messageId = MimeBuilder.messageId(forOptimisticMessageID: "local-1")
        try context.save()
        let fetched = Counter()
        let inspector = MessageDebugInspector(
            context: context,
            dependencies: dependencies(fetch: { _ in fetched.increment(); throw URLError(.badURL) })
        )
        let request = try XCTUnwrap(inspector.request(for: message.objectID))

        XCTAssertTrue(request.isLocalOnly)
        do {
            _ = try await inspector.rawMessage(for: request)
            XCTFail("An optimistic send has no original at Gmail")
        } catch {
            XCTAssertEqual(error as? MessageDebugError, .notYetOnServer)
        }
        XCTAssertEqual(fetched.value, 0)
    }

    /// Revert-check: `requireCurrent(generation)` after the fetch in
    /// `MessageDebugInspector.rawMessage`.
    func testRawMessage_accountChangesDuringTheFetch_returnsNothing() async throws {
        let current = Flag(true)
        let inspector = MessageDebugInspector(
            context: context,
            dependencies: dependencies(
                fetch: { id in
                    current.set(false)
                    return RawEmailMessage(gmailMessageID: id, labelIDs: [], data: Data("x".utf8))
                },
                isCurrent: { _ in current.value }
            )
        )

        do {
            _ = try await inspector.rawMessage(for: Self.request())
            XCTFail("A raw message read for the old account was returned")
        } catch {
            XCTAssertEqual(error as? MessageDebugError, .accountChanged)
        }
    }

    func testSnapshot_closedBoundary_throwsBeforeFetching() async {
        let fetched = Counter()
        let inspector = MessageDebugInspector(
            context: context,
            dependencies: dependencies(fetch: { _ in fetched.increment(); throw URLError(.badURL) }, capture: { nil })
        )

        do {
            _ = try await inspector.snapshot(for: Self.request(), environment: [:], screenshotPNG: nil)
            XCTFail("Expected accountChanged")
        } catch {
            XCTAssertEqual(error as? MessageDebugError, .accountChanged)
        }
        XCTAssertEqual(fetched.value, 0)
    }

    /// A failed fetch is a finding of the report, not a reason to have none.
    func testSnapshot_rawFetchFails_recordsItAndKeepsTheOtherStages() async throws {
        let inspector = MessageDebugInspector(
            context: context,
            dependencies: dependencies(fetch: { _ in throw MessageDebugError.noHTML })
        )

        let snapshot = try await inspector.snapshot(for: Self.request(), environment: ["k": "v"], screenshotPNG: nil)

        XCTAssertNil(snapshot.raw)
        XCTAssertEqual(snapshot.rawFetchError, MessageDebugError.noHTML.errorDescription)
        XCTAssertTrue(snapshot.gatheringErrors.contains { $0.hasPrefix("raw fetch:") })
        XCTAssertEqual(snapshot.environment, ["k": "v"])
        XCTAssertEqual(snapshot.storedPlainText, "plain body", "The row's own text stands in for a missing stored body")
    }

    /// With no HTML body file on the device the reader's loader would recover one from Gmail
    /// (or save HTML out of a raw-source body), so neither the rendered view nor the report's
    /// rendered stage asks it. The stub gives what the real read-only loader gives an evicted
    /// row: its plain text alone.
    /// Revert-check: the `readsWithoutWriting` guards in `MessageDebugInspector.renderedHTML`
    /// and `MessageDebugInspector.snapshot`.
    func testRenderedStage_plainTextOnlyOnTheDevice_neverAsksTheRecoveringLoader() async throws {
        let rendered = Counter()
        let inspector = MessageDebugInspector(
            context: context,
            dependencies: dependencies(
                loadStored: { _, _ in
                    CanonicalEmailContent(html: nil, plainText: "plain body", sourceKind: .plainText, sourceLocation: .plainText)
                },
                loadRendered: { _ in rendered.increment(); return nil }
            )
        )

        do {
            _ = try await inspector.renderedHTML(for: Self.request(bodyEvicted: true))
            XCTFail("Expected noStoredBody")
        } catch let error as MessageDebugError {
            XCTAssertEqual(error, .noStoredBody)
        }
        // A row that never had a body file and was not evicted has no HTML at all.
        do {
            _ = try await inspector.renderedHTML(for: Self.request())
            XCTFail("Expected noHTML")
        } catch let error as MessageDebugError {
            XCTAssertEqual(error, .noHTML)
        }
        let snapshot = try await inspector.snapshot(for: Self.request(bodyEvicted: true), environment: [:], screenshotPNG: nil)

        XCTAssertEqual(rendered.value, 0)
        XCTAssertNil(snapshot.renderedHTML)
        XCTAssertTrue(snapshot.gatheringErrors.contains { $0.hasPrefix("rendered document: not loaded") })
    }

    /// Revert-check: `.preparationRefused` (not `.noHTML`) at the end of
    /// `MessageDebugInspector.renderedHTML`.
    func testRenderedHTML_bodyFileButPreparationRefused_saysSo() async throws {
        let inspector = MessageDebugInspector(
            context: context,
            dependencies: dependencies(
                loadStored: { _, _ in
                    CanonicalEmailContent(html: "<p>x</p>", plainText: nil, sourceKind: .html, sourceLocation: .messageFile)
                },
                loadRendered: { _ in nil }
            )
        )

        do {
            _ = try await inspector.renderedHTML(for: Self.request())
            XCTFail("Expected preparationRefused")
        } catch let error as MessageDebugError {
            XCTAssertEqual(error, .preparationRefused)
        }
    }

    func testReadsWithoutWriting_onlyAnHTMLBodyFile() {
        func content(_ location: CanonicalEmailSourceLocation, html: String? = "<p>x</p>") -> CanonicalEmailContent {
            CanonicalEmailContent(html: html, plainText: "x", sourceKind: html == nil ? .plainText : .html, sourceLocation: location)
        }
        XCTAssertTrue(MessageDebugInspector.readsWithoutWriting(content(.messageFile)))
        XCTAssertTrue(MessageDebugInspector.readsWithoutWriting(content(.storageURI)))
        XCTAssertFalse(MessageDebugInspector.readsWithoutWriting(content(.rawSourceHTML)))
        XCTAssertFalse(MessageDebugInspector.readsWithoutWriting(content(.plainText, html: nil)))
        XCTAssertFalse(MessageDebugInspector.readsWithoutWriting(nil))
    }

    // MARK: - Helpers

    private func dependencies(
        fetch: @escaping @Sendable (String) async throws -> RawEmailMessage = { _ in throw URLError(.badURL) },
        capture: (@Sendable () -> HTMLContentAccountGeneration?)? = nil,
        isCurrent: @escaping @Sendable (HTMLContentAccountGeneration) -> Bool = { _ in true },
        loadStored: @escaping @Sendable (MessageDebugRequest, HTMLContentAccountGeneration) async -> CanonicalEmailContent? = { _, _ in nil },
        loadRendered: @escaping @Sendable (MessageDebugRequest) async -> OriginalEmailSource? = { _ in nil }
    ) -> MessageDebugInspector.Dependencies {
        let handler = handler!
        return MessageDebugInspector.Dependencies(
            fetchRawMessage: fetch,
            loadStoredContent: loadStored,
            loadRenderedSource: loadRendered,
            captureAccountGeneration: capture ?? { handler.captureAccountGeneration() },
            isAccountGenerationCurrent: isCurrent
        )
    }

    private static func request(bodyEvicted: Bool = false) -> MessageDebugRequest {
        MessageDebugRequest(
            gmailMessageID: "18abc",
            bodyStorageURI: nil,
            bodyText: "plain body",
            senderEmail: "ann@example.com",
            subject: "Hi",
            isLocalOnly: false,
            storeFacts: MessageDebugStoreFacts(
                internalDate: Date(timeIntervalSince1970: 0),
                isFromMe: false,
                isNewsletter: false,
                hasAttachments: false,
                bodyEvicted: bodyEvicted,
                hasBodyStorageURI: false,
                richContentVerdict: 0,
                systemLabels: [],
                attachments: []
            )
        )
    }
}

/// A count shared with `@Sendable` closures.
private final class Counter: @unchecked Sendable {
    /// `lock` guards `count`.
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

/// A Boolean shared with `@Sendable` closures.
private final class Flag: @unchecked Sendable {
    /// `lock` guards `stored`.
    private let lock = NSLock()
    private var stored: Bool
    init(_ value: Bool) { stored = value }
    var value: Bool { lock.withLock { stored } }
    func set(_ value: Bool) { lock.withLock { stored = value } }
}
