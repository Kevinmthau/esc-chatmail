import XCTest
import CoreData
@testable import esc_chatmail

/// The reader's write of a message's body location also takes the content eviction marker off
/// (`FullEmailOpenSession.updateBodyStorageURIIfNeeded`): the reader loaded or recovered the
/// body into its file, so the body is on disk again (`Message.bodyEvicted`).
@MainActor
final class FullEmailOpenSessionBodyEvictedTests: XCTestCase {
    /// Revert-check: the `bodyEvicted = false` write in
    /// `FullEmailOpenSession.updateBodyStorageURIIfNeeded`.
    func testUpdateBodyStorageURI_fromTheMessageFile_clearsTheEvictionMarker() async throws {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let message = MessageBuilder().withId("reader-evicted-\(UUID().uuidString)").build(in: context)
        message.bodyEvicted = true
        try context.save()

        FullEmailOpenSession.updateBodyStorageURIIfNeeded(for: message, source: Self.messageFileSource)

        let deadline = Date().addingTimeInterval(5)
        while message.bodyEvicted, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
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
