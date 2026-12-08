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

    func testRemovingHTMLComments_unclosedComment_dropsTheRest() {
        XCTAssertEqual(HTMLPreviewScaleCalculator.removingHTMLComments(from: "a<!--b-->c<!--d"), "ac")
    }

    func testPreviewScale_maxWidthCapOnTheCard_keepsTheEmailAtItsOwnWidth() {
        let html = """
        <div style="max-width:1400px"><table width="600"></table></div>
        """

        let scale = HTMLPreviewScaleCalculator.previewScale(defaultScale: 0.5, containerWidth: 280, html: html)

        XCTAssertEqual(scale, 280.0 / (600.0 + 24.0), accuracy: 0.0001)
    }
}
