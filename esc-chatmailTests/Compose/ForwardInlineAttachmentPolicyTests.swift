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

    func testOnlyResourceAttributesAndCSSURLsCanMakeFilesInline() {
        let html = """
        <p>cid:prose </p><!-- <img src="cid:comment"> -->
        <div src="cid:inert" href="cid:inert" srcset="cid:inert"></div>
        <img alt='src="cid:alt"' title="cid:title" data-note="cid:data">
        <script>let example = '<img src="cid:script">';</script>
        <textarea><img src="cid:textarea"></textarea>
        <style>/* url(cid:commentcss) */ p::before { content:'url(cid:stringcss)' }</style>
        <img srcset="https://example.com/cid:other 1x, cid:actual 2x" src="https://example.com/?q=cid:query">
        """
        let candidates: Set<String> = ["prose", "comment", "alt", "title", "data", "script", "textarea",
                                      "commentcss", "stringcss", "other", "query", "inert", "actual"]
        XCTAssertEqual(ForwardInlineAttachmentPolicy.inlineContentIDs(in: html, candidates: candidates), ["actual"])
    }

    func testAttributeURLsRemoveTabsAndLineBreaksAndExcludeOnlyLiteralFragments() {
        let html = """
        <img src="&#99;id:lo&#9;go@&#10;example.com">
        <svg><use href="cid:sprite@example.com#mark"></use></svg>
        <a href="cid:literal%23hash#fragment">open</a>
        """
        XCTAssertEqual(ForwardInlineAttachmentPolicy.inlineContentIDs(
            in: html, candidates: ["logo@example.com", "sprite@example.com", "literal#hash", "other"]
        ), ["logo@example.com", "sprite@example.com", "literal#hash"])
    }

    func testNamedAttributeEntitiesDecodeOnceAndStylesheetAmpersandsRemainLiteral() {
        let html = """
        <img src="c&#105;d&colon;logo&commat;example.com"><img src="&amp;#99;id:twice">
        <style>p{background:url(cid:raw&amp;blue)}</style>
        """
        XCTAssertEqual(ForwardInlineAttachmentPolicy.inlineContentIDs(
            in: html, candidates: ["logo@example.com", "twice", "raw&amp;blue", "raw&blue"]
        ), ["logo@example.com", "raw&amp;blue"])
    }

    func testStylesheetReadsEscapedResourceAndQuotedImportURLs() {
        let html = #"<style>@import 'cid:sheet'; a { background:url('c\69 d:logo'); mask:url('https://example.com/a\20 b') }</style>"#
        XCTAssertEqual(ForwardInlineAttachmentPolicy.inlineContentIDs(
            in: html, candidates: ["logo", "sheet", "other"]
        ), ["logo", "sheet"])
    }

    func testOutlookConditionalVMLReferencesAreInlineButOrdinaryCommentsAreInert() {
        let html = """
        <!--[if gte vml 1]><v:shape><v:imagedata src="&#99;id:office&#64;example.com"/></v:shape><![endif]-->
        <!--[if (gte mso 9)|(IE)]><img src="cid:second"><p>cid:prose</p><![endif]-->
        <!--[if mso]></td></tr></table><![endif]-->
        <!--[if other]><img src="cid:example"><![endif]-->
        <!-- Example: [if mso]><img src="cid:example"><![endif] -->
        <!-- <v:imagedata src="cid:comment"/> -->
        """
        XCTAssertEqual(ForwardInlineAttachmentPolicy.inlineContentIDs(
            in: html, candidates: ["office@example.com", "second", "prose", "example", "comment"]
        ), ["office@example.com", "second"])
    }

    func testImageSetsOnlyReadURLsFromTheirImageCandidates() {
        let html = """
        <style>
        p { background:image-set(/* option */ 'cid:first' type('cid:type') 1x, url(cid:second) 2x, "cid:third" 3x) }
        p::before { content:"image-set('cid:prose' 1x)" }
        /* image-set("cid:comment") */
        </style>
        <div style="background:-webkit-image-set(&quot;cid:webkit&quot; 1x)"></div>
        """
        XCTAssertEqual(ForwardInlineAttachmentPolicy.inlineContentIDs(
            in: html, candidates: ["first", "second", "third", "webkit", "prose", "comment", "type"]
        ), ["first", "second", "third", "webkit"])
    }

    func testIncompleteResourceAttributePreservesExistingDisposition() {
        XCTAssertEqual(ForwardInlineAttachmentPolicy.inlineContentIDs(
            in: "<img src='&#99;id:logo", candidates: ["logo", "unknown"]
        ), ["logo", "unknown"])
    }
}
