import XCTest
@testable import esc_chatmail

final class EmailPreviewSnapshotLazyImageMarkerTests: XCTestCase {
    func testLazyImageMarker_tagVariants_marksOnlyImgElements() {
        let input = "<!-- <img> --><script>'<img>'</script><style>x{content:'<img>'}</style><IMG src='a' loading='eager'><img/><imgx><div title='<img>'></div>"
        let expected = "<!-- <img> --><script>'<img>'</script><style>x{content:'<img>'}</style><IMG loading=\"lazy\" src='a' loading='eager'><img loading=\"lazy\"/><imgx><div title='<img>'></div>"
        XCTAssertEqual(EmailPreviewSnapshotLazyImageMarker.mark(input), expected)
        let large = String(repeating: "a", count: 5_000_000) + "<img>"
        XCTAssertTrue(EmailPreviewSnapshotLazyImageMarker.mark(large).hasSuffix("<img loading=\"lazy\">"))
    }
}
