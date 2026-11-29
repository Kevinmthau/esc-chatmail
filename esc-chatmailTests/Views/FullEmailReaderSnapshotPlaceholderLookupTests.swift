import XCTest
@testable import esc_chatmail

/// The reader's placeholder is the newest of the message's snapshots that still loads, not only
/// the newest (architecture review 2026-11, `web-content-rendering#3`, 544 review P3-6).
final class FullEmailReaderSnapshotPlaceholderLookupTests: XCTestCase {
    private func metadata(_ key: String, at seconds: TimeInterval) -> RenderedMessageSnapshotMetadata {
        RenderedMessageSnapshotMetadata(
            snapshotCacheKey: key,
            displayHeight: 100,
            pixelScale: 2,
            createdAt: Date(timeIntervalSince1970: seconds)
        )
    }

    private func entry(_ byte: UInt8) -> EmailPreviewSnapshotCacheEntry {
        EmailPreviewSnapshotCacheEntry(
            imageData: Data([byte]),
            displayHeight: 100,
            pixelScale: 2,
            createdAt: Date(timeIntervalSince1970: 0)
        )
    }

    /// The newest names a memory-only snapshot that has lapsed; an older variant's is on disk.
    ///
    /// Revert-check: returning after the first candidate in
    /// `FullEmailReaderSnapshotPlaceholderLookup.newestLoadable` fails this.
    func testNewestLoadable_newestHasLapsed_takesTheNextThatLoads() async {
        let stored = ["light-on-disk": entry(1)]
        var asked: [String] = []

        let found = await FullEmailReaderSnapshotPlaceholderLookup.newestLoadable(
            [metadata("dark-lapsed", at: 2_000), metadata("light-on-disk", at: 1_000), metadata("older", at: 500)]
        ) { key in
            asked.append(key)
            return stored[key]
        }

        XCTAssertEqual(found, entry(1))
        XCTAssertEqual(asked, ["dark-lapsed", "light-on-disk"], "Newest first, stopping at the first that loads")
    }

    func testNewestLoadable_noneLoads_isNil() async {
        let found = await FullEmailReaderSnapshotPlaceholderLookup.newestLoadable(
            [metadata("a", at: 2), metadata("b", at: 1)]
        ) { _ in nil }
        XCTAssertNil(found)
    }
}
