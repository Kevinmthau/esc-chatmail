import XCTest
@testable import esc_chatmail

/// `MainActorValueOnce` and the source pin that no hop of its own to the main actor for
/// `GmailAPIClient.shared` is left in the app (architecture review 2026-11, di-modularity#6).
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

    /// No app file hops to the main actor for `GmailAPIClient.shared` itself: the four defaults
    /// that did before every request now share the read-once accessor, and the hop is in
    /// `MainActorValueOnce` alone.
    ///
    /// HONEST SCOPE: from source, and the comment removal is textual: a `/*` inside a string
    /// literal can hide what follows it up to the next `*/`. Revert-check: putting `await
    /// MainActor.run { GmailAPIClient.shared }` back in any default, in any of the spellings
    /// `testHopPattern_…` covers, fails this.
    func testApp_hasNoHopOfItsOwnForTheSharedClient() throws {
        let allowed: Set<String> = ["esc-chatmail/Services/Concurrency/MainActorValueOnce.swift"]
        var hopping: [String] = []
        for path in try repositorySwiftFilePaths(under: "esc-chatmail") where !allowed.contains(path) {
            if Self.containsHop(try repositorySource(path)) {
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

    /// The scan above finds the hop however it is written, inside one closure, and not where a
    /// comment quotes it.
    ///
    /// Revert-check: matching the one exact spelling again (`contains("MainActor.run {
    /// GmailAPIClient.shared }")`) misses the second, third and fourth hops and finds the comments.
    func testHopPattern_findsEverySpellingOfTheHop_andNoComment() {
        let hops = [
            "let client = await MainActor.run { GmailAPIClient.shared }",
            "let client = await MainActor.run {\n    return GmailAPIClient.shared\n}",
            "let client = await MainActor.run(body: { GmailAPIClient.shared })",
            "let client = await MainActor.run { () -> any GmailAPIClientProtocol in\n    GmailAPIClient.shared\n}"
        ]
        let notHops = [
            "// was `await MainActor.run { GmailAPIClient.shared }` before every request",
            "    /// await MainActor.run { GmailAPIClient.shared }",
            "/* await MainActor.run { GmailAPIClient.shared } */",
            "await MainActor.run { refresh() }\nlet client = GmailAPIClient.shared"
        ]
        for hop in hops {
            XCTAssertTrue(Self.containsHop(hop), hop)
        }
        for code in notHops {
            XCTAssertFalse(Self.containsHop(code), code)
        }
    }

    /// Whether `source`, its comments left out, reads `GmailAPIClient.shared` inside the closure a
    /// `MainActor.run` is given: any whitespace, `body:` or not, and no brace between the two, so
    /// a read after the closure has closed is not one.
    private static func containsHop(_ source: String) -> Bool {
        let code = withoutComments(source)
        let range = NSRange(code.startIndex..., in: code)
        return hopPattern.firstMatch(in: code, range: range) != nil
    }

    private static let hopPattern = try! NSRegularExpression(
        pattern: #"MainActor\s*\.\s*run\s*(?:\(\s*(?:body\s*:\s*)?)?\{[^{}]*\bGmailAPIClient\s*\.\s*shared\b"#
    )

    /// `source` with its block comments and its comment lines left out.
    private static func withoutComments(_ source: String) -> String {
        let blockComments = try! NSRegularExpression(pattern: #"/\*[\s\S]*?\*/"#)
        let noBlocks = blockComments.stringByReplacingMatches(
            in: source,
            range: NSRange(source.startIndex..., in: source),
            withTemplate: ""
        )
        return noBlocks
            .components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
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
