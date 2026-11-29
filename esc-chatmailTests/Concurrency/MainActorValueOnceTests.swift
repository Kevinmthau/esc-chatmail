import XCTest
@testable import esc_chatmail

/// `MainActorValueOnce` and the source pin that no per-request hop to the main actor for
/// `GmailAPIClient.shared` is left in Services (architecture review 2026-11, di-modularity#6).
final class MainActorValueOnceTests: XCTestCase {
    /// Revert-check: dropping the `cached` read from `MainActorValueOnce.value()` reads on the
    /// main actor every time, and this counts 3.
    func testValue_readsOnTheMainActorOnce_andKeepsIt() async {
        let reads = ReadCounter()
        let once = MainActorValueOnce<Int> {
            reads.increment()
            return 42
        }

        let first = await once.value()
        let second = await once.value()
        let third = await once.value()

        XCTAssertEqual([first, second, third], [42, 42, 42])
        XCTAssertEqual(reads.count, 1)
    }

    /// The four defaults that hopped before every request now share the read-once accessor.
    ///
    /// HONEST SCOPE: from source. Revert-check: putting `await MainActor.run { GmailAPIClient.shared }`
    /// back in any default fails this.
    func testServices_haveNoPerRequestHopForTheSharedClient() throws {
        var hopping: [String] = []
        for path in try repositorySwiftFilePaths(under: "esc-chatmail/Services") {
            if try repositorySource(path).contains("MainActor.run { GmailAPIClient.shared }") {
                hopping.append(path)
            }
        }
        XCTAssertEqual(hopping, [])
        for path in [
            "esc-chatmail/Services/Sync/MessageProcessor.swift",
            "esc-chatmail/Services/PendingActions/ActionExecutor.swift",
            "esc-chatmail/Services/HTMLContent/HTMLContentRecoveryService.swift",
            "esc-chatmail/Services/Attachments/CIDSchemeHandler.swift"
        ] {
            XCTAssertTrue(try repositorySource(path).contains("SharedGmailAPIClient.client()"), path)
        }
    }
}

/// `@unchecked Sendable`: `value` is read and written only under `lock`.
private final class ReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() {
        lock.withLock { value += 1 }
    }

    var count: Int {
        lock.withLock { value }
    }
}
