import XCTest
@testable import esc_chatmail

final class HTMLMeaningfulContentCheckerTests: XCTestCase {
    func testHasMeaningfulContent_nestedHiddenPreheaderMarkupWithoutVisibleContent_returnsFalse() {
        let html = """
        <html>
        <head>
            <title>Inbox preview</title>
        </head>
        <body>
            <!-- Preview copy should not count as message content. -->
            <div class="preheader">
                <div class="preview-text">
                    <table class="m-hide">
                        <tr><td>Open now for a limited offer.</td></tr>
                    </table>
                </div>
            </div>
        </body>
        </html>
        """

        XCTAssertFalse(HTMLMeaningfulContentChecker.hasMeaningfulContent(html))
    }

    func testHasMeaningfulContent_visibleContentAfterHiddenBlocks_returnsTrue() {
        let html = """
        <div class="preheader">This is hidden preview copy.</div>
        <table style="display: none;">
            <tr><td>Hidden layout copy.</td></tr>
        </table>
        <p>Your receipt is ready.</p>
        """

        XCTAssertTrue(HTMLMeaningfulContentChecker.hasMeaningfulContent(html))
    }

    /// A shop's shipping notice lays its mail out in nested tables that are each
    /// `aria-hidden="true"`, which says nothing about what the eye sees (debug package
    /// 2026-12-22, content changed). `overflow:hidden` and the word in a class or another
    /// attribute's name hide nothing either.
    /// Revert-check: `HiddenElementRule.startTags(in:carrying:)` (with the word anywhere in the
    /// tag, `\bhidden\b`, every one of these is stripped and reads as empty).
    func testHasMeaningfulContent_wordHiddenThatIsNotTheAttribute_returnsTrue() {
        let nestedTables = """
        <table class="document" role="presentation" aria-hidden="true"><tbody><tr><td>
          <table class="container" role="presentation" aria-hidden="true"><tbody><tr><td>
            <a href="https://shop.example/track">TRACK YOUR ORDER</a>
          </td></tr></tbody></table>
          <table class="container" role="presentation" aria-hidden="true"><tbody><tr><td>
            <img src="https://cdn.shop.example/items.png" alt="Items"> Order #1042
          </td></tr></tbody></table>
        </td></tr></tbody></table>
        """
        XCTAssertTrue(HTMLMeaningfulContentChecker.hasMeaningfulContent(nestedTables))
        XCTAssertEqual(HTMLMeaningfulContentChecker.renderableHTML(from: nestedTables), nestedTables)

        for attribute in [
            "aria-hidden=\"true\"", "aria-hidden='true'", "aria-hidden=true", "data-hidden", "hidden-label=\"x\"",
            "style=\"overflow:hidden\"", "style=\"overflow: hidden !important; width: 100%\"",
            "class=\"card hidden mobile\"", "title=\"The hidden garden\"", "title=\"a > b hidden\""
        ] {
            XCTAssertTrue(
                HTMLMeaningfulContentChecker.hasMeaningfulContent("<div \(attribute)>Your order has shipped.</div>"),
                attribute
            )
        }
    }

    /// The attribute itself still hides its element, however it is written and whatever
    /// stands before it in the tag.
    func testHasMeaningfulContent_hiddenAttribute_returnsFalse() {
        for attribute in [
            "hidden", "HIDDEN", "hidden=\"\"", "hidden='hidden'", "hidden=until-found", "hidden = \"\"",
            "class=\"a\" hidden", "class=\"a\"hidden", "title=\"a > b\" hidden", "aria-hidden=\"true\" hidden style=\"color:red\""
        ] {
            XCTAssertFalse(
                HTMLMeaningfulContentChecker.hasMeaningfulContent("<div \(attribute)>Preview copy.</div>"),
                attribute
            )
        }
    }

    func testHasMeaningfulContent_imageOnlyTemplate_returnsTrue() {
        let html = """
        <table role="presentation">
            <tr>
                <td>
                    <img src="https://example.com/banner.png" alt="">
                </td>
            </tr>
        </table>
        """

        XCTAssertTrue(HTMLMeaningfulContentChecker.hasMeaningfulContent(html))
    }

    func testHasMeaningfulContent_deepNestedPreheaderTables_completesQuickly() {
        let depth = 600
        let openingTags = String(repeating: "<table class=\"preheader\"><tr><td>", count: depth)
        let closingTags = String(repeating: "</td></tr></table>", count: depth)
        let html = openingTags + "Hidden preview text" + closingTags

        let start = CFAbsoluteTimeGetCurrent()
        let result = HTMLMeaningfulContentChecker.hasMeaningfulContent(html)
        let elapsed = CFAbsoluteTimeGetCurrent() - start

        XCTAssertFalse(result)
        XCTAssertLessThan(elapsed, 1.0)
    }
}
