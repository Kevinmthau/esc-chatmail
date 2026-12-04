import XCTest
@testable import esc_chatmail

final class ForwardInlineAttachmentPolicyTests: XCTestCase {
    func testInlineContentIDs_cssURLReference_staysInline() {
        let html = "<div style='background:url(cid:logo)'>"
        XCTAssertEqual(ForwardInlineAttachmentPolicy.inlineContentIDs(in: html, candidates: ["logo"]), ["logo"])
    }

    func testInlineContentIDs_unquotedAndSrcset() {
        let html = "<img src=cid:one><img srcset='cid:two 2x, cid:three 3x'>"
        XCTAssertEqual(ForwardInlineAttachmentPolicy.inlineContentIDs(in: html, candidates: ["one", "two", "three", "unused"]),
                       ["one", "two", "three"])
    }

    func testInlineContentIDs_noHTMLAndUnreferenced() {
        XCTAssertTrue(ForwardInlineAttachmentPolicy.inlineContentIDs(in: nil, candidates: ["file"]).isEmpty)
        XCTAssertTrue(ForwardInlineAttachmentPolicy.inlineContentIDs(in: "<p>text</p>", candidates: ["file"]).isEmpty)
    }

    func testInlineContentIDs_preservesAmbiguousRawStyleAndEncodedAttributeIDs() {
        let html = "<style>p{background:url(cid:logo&amp;blue)}</style><img src='cid:other&#44;logo'>"
        XCTAssertEqual(ForwardInlineAttachmentPolicy.inlineContentIDs(in: html, candidates: ["logo&amp;blue", "other,logo", "file"]),
                       ["logo&amp;blue", "other,logo"])
    }
}
