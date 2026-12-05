import XCTest
import CoreData
@testable import esc_chatmail

/// The reader's write of a message's body location also takes the content eviction marker off
/// (`FullEmailOpenSession.updateBodyStorageURIIfNeeded`): the reader loaded or recovered the
/// body into its file, so the body is on disk again (`Message.bodyEvicted`).
@MainActor
final class FullEmailOpenSessionBodyEvictedTests: XCTestCase {
    func testUpdateBodyStorageURI_alreadyCanonical_postsNoSave() async throws {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let message = MessageBuilder().withId(UUID().uuidString).build(in: context)
        let documents = try XCTUnwrap(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first)
        message.bodyStorageURI = documents.appendingPathComponent("Messages").appendingPathComponent("\(message.id).html").absoluteString
        try context.save()
        let saves = ContextSaveCounter(context: context)

        await FullEmailOpenSession.updateBodyStorageURIIfNeeded(for: message, source: Self.messageFileSource)?.value

        XCTAssertEqual(saves.count, 0)
        XCTAssertFalse(context.hasChanges)
    }

    func testUpdateBodyStorageURI_missingURI_savesCanonicalFile() async throws {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let message = MessageBuilder().withId(UUID().uuidString).build(in: context)
        message.bodyStorageURI = nil
        try context.save()
        let saves = ContextSaveCounter(context: context)

        await FullEmailOpenSession.updateBodyStorageURIIfNeeded(for: message, source: Self.messageFileSource)?.value

        XCTAssertEqual(saves.count, 1)
        XCTAssertEqual(message.bodyStorageURI.flatMap(URL.init(string:))?.lastPathComponent, "\(message.id).html")
        XCTAssertFalse(context.hasChanges)
    }
    /// Revert-check: the `bodyEvicted = false` write in
    /// `FullEmailOpenSession.updateBodyStorageURIIfNeeded`.
    func testUpdateBodyStorageURI_fromTheMessageFile_clearsTheEvictionMarker() async throws {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let message = MessageBuilder().withId("reader-evicted-\(UUID().uuidString)").build(in: context)
        message.bodyEvicted = true
        try context.save()

        await FullEmailOpenSession.updateBodyStorageURIIfNeeded(for: message, source: Self.messageFileSource)?.value
        XCTAssertFalse(message.bodyEvicted)
        XCTAssertFalse(context.hasChanges, "Saved, not only set")
        XCTAssertEqual(
            message.bodyStorageURI.flatMap(URL.init(string:))?.lastPathComponent,
            "\(message.id).html"
        )
    }

    private static let messageFileSource = OriginalEmailSource(
        presentation: .html,
        html: "<p>Hi</p>",
        plainText: nil,
        sourceKind: .html,
        sourceLocation: .messageFile,
        sourceSignature: "signature",
        hasHTMLSource: true
    )
}

final class ContextSaveCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var saves = 0
    private var observer: NSObjectProtocol?

    init(context: NSManagedObjectContext) {
        observer = NotificationCenter.default.addObserver(forName: .NSManagedObjectContextDidSave, object: context, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.lock.withLock { self.saves += 1 }
        }
    }

    var count: Int { lock.withLock { saves } }
    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
}
