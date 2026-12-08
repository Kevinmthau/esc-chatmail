import XCTest
@testable import esc_chatmail

final class HTMLPreviewScaleCalculatorTests: XCTestCase {
    func testEstimatedLayoutWidth_prefersLargestMinWidth() {
        let html = """
        <style>
            .wrp { min-width:640px; }
            .content { width:576px; }
        </style>
        <table class="wrp" width="576"></table>
        """

        let width = HTMLPreviewScaleCalculator.estimatedLayoutWidth(from: html)

        XCTAssertEqual(width, 640)
    }

    func testEstimatedLayoutWidth_readsQuotedPrintableWidthAttribute() {
        let html = """
        <table width=3D"640"><tr><td>Hello</td></tr></table>
        """

        let width = HTMLPreviewScaleCalculator.estimatedLayoutWidth(from: html)

        XCTAssertEqual(width, 640)
    }

    func testEstimatedLayoutWidth_handlesQuotedPrintableSoftBreaks() {
        let html = """
        <style>
            .wrp { min-w=
        idth:640px; }
        </style>
        <table width=3D"576"></table>
        """

        let width = HTMLPreviewScaleCalculator.estimatedLayoutWidth(from: html)

        XCTAssertEqual(width, 640)
    }

    func testPreviewScale_reducesWhenContentWouldOverflowBubble() {
        let html = """
        <style>.wrp { min-width:640px; }</style>
        <table class="wrp"></table>
        """

        let scale = HTMLPreviewScaleCalculator.previewScale(
            defaultScale: 0.5,
            containerWidth: 280,
            html: html
        )

        XCTAssertEqual(scale, 280.0 / (640.0 + 24.0), accuracy: 0.0001)
    }

    func testPreviewScale_keepsDefaultWhenContentFits() {
        let html = """
        <style>.wrp { min-width:320px; }</style>
        <table class="wrp"></table>
        """

        let scale = HTMLPreviewScaleCalculator.previewScale(
            defaultScale: 0.5,
            containerWidth: 280,
            html: html
        )

        XCTAssertEqual(scale, 0.5, accuracy: 0.0001)
    }
}

/// Widths that do not lay out the card: a cap, another viewport's, Outlook's.
final class HTMLPreviewScaleCalculatorIgnoredWidthTests: XCTestCase {
    /// Revert-check: `(?<![-\w])` in `HTMLPreviewScaleCalculator.estimatedLayoutWidth`'s width
    /// pattern; without it `max-width:1400px` reads as a 1400-point layout.
    func testEstimatedLayoutWidth_maxWidthCap_isNotAWidth() {
        let html = """
        <div style="max-width:1400px;"><table width="600"><tr><td style="width:600px">Hi</td></tr></table></div>
        """

        XCTAssertEqual(HTMLPreviewScaleCalculator.estimatedLayoutWidth(from: html), 600)
    }

    /// Revert-check: the `CSSParser.removingConditionalCSSMediaBlocks` call in
    /// `HTMLPreviewScaleCalculator.estimatedLayoutWidth`.
    func testEstimatedLayoutWidth_conditionalMediaBlockWidths_areIgnored() {
        let html = """
        <style>
            .wrap { width:600px; }
            @media only screen and (min-width: 1400px) { .wrap { width:1400px !important; } }
        </style>
        <table class="wrap"></table>
        """

        XCTAssertEqual(HTMLPreviewScaleCalculator.estimatedLayoutWidth(from: html), 600)
    }

    /// Revert-check: the `removingHTMLComments` call in
    /// `HTMLPreviewScaleCalculator.estimatedLayoutWidth`.
    func testEstimatedLayoutWidth_outlookConditionalComment_isIgnored() {
        let html = """
        <!--[if mso]><table width="1400"><tr><td><![endif]-->
        <table width="600"><tr><td>Hi</td></tr></table>
        <!--[if mso]></td></tr></table><![endif]-->
        """

        XCTAssertEqual(HTMLPreviewScaleCalculator.estimatedLayoutWidth(from: html), 600)
    }

    /// Revert-check: the `break walk` on a `<!--` with no `-->` after it in
    /// `HTMLPreviewScaleCalculator.removingHTMLComments`.
    func testRemovingHTMLComments_unclosedComment_leavesTheRestInPlace() {
        XCTAssertEqual(HTMLPreviewScaleCalculator.removingHTMLComments(from: "a<!--b-->c<!--d"), "ac<!--d")
    }

    /// The table after an unclosed `<!--` still lays out the card, as the reader reads it.
    /// Revert-check: the `break walk` on a `<!--` with no `-->` after it in
    /// `HTMLPreviewScaleCalculator.removingHTMLComments`.
    func testEstimatedLayoutWidth_unclosedComment_keepsTheTableWidthAfterIt() {
        let html = """
        <!-- a note that never closes
        <table width="600"><tr><td>Hi</td></tr></table>
        """

        XCTAssertEqual(HTMLPreviewScaleCalculator.estimatedLayoutWidth(from: html), 600)
    }

    /// Inside `<style>`, `<!--` is CSS text, and the browser applies what follows it.
    /// Revert-check: the `rawTextElementNames` skip in
    /// `HTMLPreviewScaleCalculator.removingHTMLComments`.
    func testEstimatedLayoutWidth_commentWrappedStyleSheet_keepsItsWidth() {
        let html = """
        <style type="text/css"><!-- .container { width:640px } --></style>
        <div class="container">Hi</div>
        """

        XCTAssertEqual(HTMLPreviewScaleCalculator.estimatedLayoutWidth(from: html), 640)
        XCTAssertEqual(
            HTMLPreviewScaleCalculator.previewScale(defaultScale: 0.5, containerWidth: 280, html: html),
            280.0 / (640.0 + 24.0),
            accuracy: 0.0001
        )
    }

    /// Script text keeps its `<!--` too, whatever the tag's case, and comments after the
    /// element still go.
    /// Revert-check: the `rawTextElementNames` skip in
    /// `HTMLPreviewScaleCalculator.removingHTMLComments`.
    func testRemovingHTMLComments_insideScriptOrStyle_keepsTheirText() {
        XCTAssertEqual(
            HTMLPreviewScaleCalculator.removingHTMLComments(from: "<SCRIPT>a<!--b--></script >c<!--d-->e"),
            "<SCRIPT>a<!--b--></script >ce"
        )
        XCTAssertEqual(
            HTMLPreviewScaleCalculator.removingHTMLComments(from: "<style media=\"all\"><!--x--></STYLE>y<!--z-->"),
            "<style media=\"all\"><!--x--></STYLE>y"
        )
    }

    /// A tag whose name only starts with `style` holds no style sheet, and a `<style>` that
    /// never closes holds the rest of the text.
    /// Revert-check: `opensElement(named:at:)`'s check that the name ends in
    /// `HTMLPreviewScaleCalculator.removingHTMLComments`'s walk.
    func testRemovingHTMLComments_styleLikeNamesAndUnclosedStyle_areReadAsTheBrowserReadsThem() {
        XCTAssertEqual(HTMLPreviewScaleCalculator.removingHTMLComments(from: "<styles><!--x-->y"), "<styles>y")
        XCTAssertEqual(
            HTMLPreviewScaleCalculator.removingHTMLComments(from: "<!--a--><style><!--x-->y"),
            "<style><!--x-->y"
        )
    }

    /// Outlook's "downlevel-revealed" comment: everything but Outlook shows what is between.
    /// Revert-check: the `removingHTMLComments` call in
    /// `HTMLPreviewScaleCalculator.estimatedLayoutWidth`.
    func testEstimatedLayoutWidth_nonOutlookConditional_keepsTheMarkupBetween() {
        let html = """
        <!--[if mso]><table width="1400"><tr><td><![endif]-->
        <!--[if !mso]><!--><table width="600"><tr><td>Hi</td></tr></table><!--<![endif]-->
        <!--[if mso]></td></tr></table><![endif]-->
        """

        XCTAssertEqual(
            HTMLPreviewScaleCalculator.removingHTMLComments(from: "<!--[if !mso]><!--><b>x</b><!--<![endif]-->"),
            "<b>x</b>"
        )
        XCTAssertEqual(HTMLPreviewScaleCalculator.estimatedLayoutWidth(from: html), 600)
    }

    func testPreviewScale_maxWidthCapOnTheCard_keepsTheEmailAtItsOwnWidth() {
        let html = """
        <div style="max-width:1400px"><table width="600"></table></div>
        """

        let scale = HTMLPreviewScaleCalculator.previewScale(defaultScale: 0.5, containerWidth: 280, html: html)

        XCTAssertEqual(scale, 280.0 / (600.0 + 24.0), accuracy: 0.0001)
    }
}
