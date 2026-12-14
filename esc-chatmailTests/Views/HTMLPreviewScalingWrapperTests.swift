import SwiftUI

import XCTest
@testable import esc_chatmail

final class HTMLPreviewScalingWrapperTests: XCTestCase {
    func testWrap_corpusAndMarkerSpellings_matchesFrozenCopyOfTodaysWrap() throws {
        let fixtureURL = try XCTUnwrap(Bundle(for: type(of: self)).url(forResource: "garmentory_lower_prices.html", withExtension: nil))
        let fixture = try String(contentsOf: fixtureURL, encoding: .utf8)
        let corpus = [fixture] + ["plain fragment", "<html><head></head><body>Hi</body></html>", "<!DOCTYPE html><html><body>Hi</body></html>", "<html><head id=\"x\"></head></html>"] + ["id=\"esc-preview-scale\"", "ID=\"ESC-PREVIEW-SCALE\"", "id=\"eſc-preview-scale\"", "id=\"esc-preview-scale\"\u{301}"].map { "<html><head><style \($0)></style></head></html>" }
        for html in corpus {
            XCTAssertEqual(HTMLPreviewScalingWrapper.wrap(html, scale: 0.5), FrozenHTMLPreviewScalingWrapper.wrap(html, scale: 0.5))
        }
    }
}

private enum FrozenHTMLPreviewScalingWrapper {
    static func wrap(_ html: String, scale: CGFloat) -> String {
        if html.range(of: "<!doctype", options: .caseInsensitive) != nil ||
            html.range(of: "<html", options: .caseInsensitive) != nil {
            return injectScaleStyles(into: html, scale: scale)
        }

        return wrapPartialHTMLWithScale(html, scale: scale)
    }

    private static func injectScaleStyles(into html: String, scale: CGFloat) -> String {
        let injected = """
        <style id="esc-preview-scale">
            html, body {
                overflow: hidden !important;
                min-height: 1px !important;
            }
            /* Use higher specificity + !important so template body rules don't override preview scaling. */
            html body {
                -webkit-text-size-adjust: 100% !important;
                transform: scale(\(scale)) !important;
                transform-origin: top left !important;
                width: \(100.0 / scale)% !important;
                /* The widened width is also the body's floor. An email's own inline
                   `<body style="width:100% !important">` (Disney+, 2026-12-13) beats any stylesheet
                   `!important`, so its body stayed one viewport wide and the scaled layout filled
                   half the card, clipped; an inline width leaves `min-width` alone. Not done by
                   widening `<html>` instead: the common template rule
                   `html, body { width: 100% !important }` comes later and beats a rule on `html`,
                   as does an inline `<html style="width:100% !important">`, and either then drew
                   the email in half its card (`HTMLPreviewScalingWrapperLayoutTests`). An email
                   that marks its own `min-width` important beats this one too, so the body's
                   `style` attribute carries the floor as well (`HTMLPreviewBodyFloor`). */
                min-width: \(100.0 / scale)% !important;
                min-height: 1px !important;
                display: block !important;
            }
            img { max-width: 100%; height: auto; }
            table { max-width: 100%; }
        </style>
        """

        if html.range(of: "id=\"esc-preview-scale\"", options: .caseInsensitive) != nil {
            return ensureDoctype(html)
        }

        // Not frozen here: `HTMLPreviewBodyFloorTests` pins what it writes.
        var result = HTMLPreviewBodyFloor.applying(minimumWidthPercent: 100.0 / scale, to: html)

        if let headRange = result.range(of: "<head>", options: .caseInsensitive) {
            result.insert(contentsOf: "\n" + injected + "\n", at: headRange.upperBound)
            return ensureDoctype(result)
        }

        if let headStart = result.range(of: "<head", options: .caseInsensitive),
           let closing = result[headStart.lowerBound...].firstIndex(of: ">") {
            let insertIndex = result.index(after: closing)
            result.insert(contentsOf: "\n" + injected + "\n", at: insertIndex)
            return ensureDoctype(result)
        }

        if let htmlStart = result.range(of: "<html", options: .caseInsensitive),
           let closing = result[htmlStart.lowerBound...].firstIndex(of: ">") {
            let insertIndex = result.index(after: closing)
            result.insert(contentsOf: "\n<head>\n" + injected + "\n</head>\n", at: insertIndex)
            return ensureDoctype(result)
        }

        return wrapPartialHTMLWithScale(result, scale: scale)
    }

    private static func wrapPartialHTMLWithScale(_ html: String, scale: CGFloat) -> String {
        """
        <!DOCTYPE html>
        <html>
        <head>
            <meta charset="UTF-8">
            <meta name="viewport" content="width=device-width, initial-scale=1.0, user-scalable=no">
            <style>
                * { box-sizing: border-box; }
                html, body {
                    margin: 0;
                    padding: 0;
                    overflow: hidden;
                    -webkit-text-size-adjust: 100%;
                    min-height: 1px;
                }
                .scale-wrapper {
                    transform: scale(\(scale));
                    transform-origin: top left;
                    width: \(100.0 / scale)%;
                    min-height: 1px;
                    display: inline-block;
                }
                /* Only constrain, don't force widths */
                img { max-width: 100%; height: auto; }
                table { max-width: 100%; }
            </style>
        </head>
        <body>
            <div class="scale-wrapper">
                \(html)
            </div>
        </body>
        </html>
        """
    }

    private static func ensureDoctype(_ html: String) -> String {
        if html.range(of: "<!doctype", options: .caseInsensitive) != nil {
            return html
        }
        return "<!DOCTYPE html>\n" + html
    }
}
