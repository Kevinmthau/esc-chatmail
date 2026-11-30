#if os(iOS)
import XCTest
@testable import esc_chatmail

/// `QuickLookBackupMark`'s count of the files a Quick Look shows, which the content eviction
/// pass leaves alone (`ContentEvictionExclusions`). Its file is UUID-named in the shared
/// `Previews` folder (`AttachmentPaths` has no injected root), so the suite is iOS only: on the
/// Mac that folder is the installed app's container.
final class QuickLookBackupMarkTests: XCTestCase {
    /// A file two Quick Looks show is shown until both have closed, and then is not.
    ///
    /// Revert-check, one at a time: the `shownCounts` increment in `QuickLookBackupMark.handOver`
    /// (never shown) and the decrement in `takeBack` (still shown after both close).
    func testShownRelativePaths_aFileTwoQuickLooksShow_isShownUntilBothClose() throws {
        AttachmentPaths.setupDirectories()
        let path = "\(AttachmentPaths.previewsFolder)/quicklook-\(UUID().uuidString).jpg"
        let url = try XCTUnwrap(AttachmentPaths.fullURL(for: path))
        try Data("the preview Quick Look shows".utf8).write(to: url)
        defer { AttachmentPaths.deleteFile(at: path) }

        QuickLookBackupMark.handOver([url])
        QuickLookBackupMark.handOver([url])
        XCTAssertTrue(QuickLookBackupMark.shownRelativePaths().contains(path))
        QuickLookBackupMark.takeBack([url])
        XCTAssertTrue(QuickLookBackupMark.shownRelativePaths().contains(path))
        QuickLookBackupMark.takeBack([url])
        XCTAssertFalse(QuickLookBackupMark.shownRelativePaths().contains(path))
    }
}
#endif
