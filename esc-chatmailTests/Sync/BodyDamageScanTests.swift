import XCTest
import CoreData
@testable import esc_chatmail

/// The damage scan, on a SQLite store, where `CONTAINS` is real SQL
/// (architecture review 2026-11, gap-mime-decoding-i18n#5).
final class BodyDamageScanTests: XCTestCase {
    private var stack: TestCoreDataStack!

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack(storeKind: .sqlite)
    }

    override func tearDown() {
        stack = nil
        super.tearDown()
    }

    func testIsDamaged_readsTheReplacementCharacterAndEscape() {
        XCTAssertTrue(BodyDamage.isDamaged("caf\u{FFFD}"))
        XCTAssertTrue(BodyDamage.isDamaged("\u{1B}$B$3$s\u{1B}(B"))
        XCTAssertFalse(BodyDamage.isDamaged("café"))
        XCTAssertFalse(BodyDamage.isDamaged(nil))
    }

    /// The walk finds every received row with a mark in its body text or its cleaned
    /// snippet, newest first, and none of the clean ones or the user's own sends, whatever
    /// the batch size.
    ///
    /// Revert-check: the `BodyDamage.storePredicate` term of `BodyDamageScan.prepareBatch`'s
    /// second read (dropped, every row of a slice is queued).
    func testPrepareBatch_walksNewestFirst_andFindsOnlyMarkedReceivedRows() async throws {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let context = stack.newBackgroundContext()
        try await context.perform {
            func insert(_ id: String, minutes: Double, bodyText: String?, snippet: String? = nil, fromMe: Bool = false) {
                var builder = MessageBuilder().withId(id).withDate(base.addingTimeInterval(minutes * 60))
                if fromMe { builder = builder.fromMe() }
                let message = builder.build(in: context)
                message.bodyText = bodyText
                message.cleanedSnippet = snippet
            }
            insert("clean-new", minutes: 5, bodyText: "café")
            insert("fffd-body", minutes: 4, bodyText: "Caf\u{FFFD} cr\u{FFFD}me")
            insert("esc-snippet", minutes: 3, bodyText: "ok", snippet: "\u{1B}$B$3$s\u{1B}(B")
            insert("own-send", minutes: 2, bodyText: "mine \u{FFFD}", fromMe: true)
            insert("clean-old", minutes: 1, bodyText: nil)
            insert("esc-body-old", minutes: 0, bodyText: "x\u{1B}(Jy")
            try context.save()
        }

        var cursor: BodyDamageScan.Cursor?
        var found: [String] = []
        var examined = 0
        var batches = 0
        while true {
            let batch = try await BodyDamageScan.prepareBatch(in: context, after: cursor, limit: 2)
            batches += 1
            examined += batch.examinedCount
            found += batch.damagedMessageIDs
            cursor = batch.cursor
            if batch.didDrain { break }
            XCTAssertLessThan(batches, 10, "The walk ends")
        }

        XCTAssertEqual(found, ["fffd-body", "esc-snippet", "esc-body-old"])
        XCTAssertEqual(examined, 5, "Every received row is examined once")
    }

    /// An empty store drains at once, with nothing queued.
    func testPrepareBatch_emptyStore_drains() async throws {
        let batch = try await BodyDamageScan.prepareBatch(in: stack.newBackgroundContext(), after: nil, limit: 10)
        XCTAssertTrue(batch.didDrain)
        XCTAssertEqual(batch.damagedMessageIDs, [])
    }
}
