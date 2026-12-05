import XCTest
@testable import esc_chatmail

@MainActor
final class EmailPreviewCardHeightMemoTests: XCTestCase {
    func testRecord_generationFromBeforeCloseAndReopen_isRefused() throws {
        let memo = EmailPreviewCardHeightMemo()
        let key = EmailPreviewCardHeightMemo.Key(messageID: "synthetic", transcriptWidth: 320)
        let generation = try XCTUnwrap(memo.captureAccountGeneration())
        memo.closeAccountWorkAndClear()
        memo.reopenAccountWork()
        memo.record(240, for: key, generation: generation)
        XCTAssertNil(memo.height(for: key))
    }

    func testCloseAccountWorkAndClear_withStoredHeights_emptiesTheMemo() throws {
        let memo = EmailPreviewCardHeightMemo()
        let key = EmailPreviewCardHeightMemo.Key(messageID: "synthetic", transcriptWidth: 320)
        memo.record(240, for: key, generation: try XCTUnwrap(memo.captureAccountGeneration()))
        memo.closeAccountWorkAndClear()
        memo.reopenAccountWork()
        XCTAssertNil(memo.height(for: key))
    }

    func testRecord_pastTheEntryBound_keepsTheBound() throws {
        let memo = EmailPreviewCardHeightMemo()
        let generation = try XCTUnwrap(memo.captureAccountGeneration())
        for index in 0...1_024 {
            memo.record(200, for: .init(messageID: "\(index)", transcriptWidth: 320), generation: generation)
        }
        XCTAssertNil(memo.height(for: .init(messageID: "0", transcriptWidth: 320)))
        XCTAssertEqual(memo.height(for: .init(messageID: "1024", transcriptWidth: 320)), 200)
    }
}
