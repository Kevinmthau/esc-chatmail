import XCTest
@testable import esc_chatmail

/// Which styles keep their element from the eye. Every answer here is the one WebKit drew on
/// 2026-12-22 (each style alone in a page, counting dark pixels), but three given on purpose:
/// `mso-hide:all` hides, though only Outlook reads it; `font-size:0` does not, because table
/// templates set the size again inside it; and `padding-top` with no height does not, because
/// it holds the shape of a picture placed over it, though a line of text in it is clipped.
final class HiddenElementStyleTests: XCTestCase {

    private func assertHides(_ expected: Bool, _ element: String, _ styles: [String], line: UInt = #line) {
        for style in styles {
            XCTAssertEqual(HiddenElementStyle.hides(element: element, style: style), expected, "<\(element)> \(style)", line: line)
        }
    }

    func testHides_declarationsThatDrawNothing_hideAnyElement() {
        for element in ["div", "span", "td", "TABLE"] {
            assertHides(true, element, [
                "display:none", "DISPLAY : None ;", "color:red;display:none!important", "display:none !important;display:block",
                "visibility:hidden", "visibility: hidden; color: red", "mso-hide:all",
                "opacity:0", "opacity:0.0", "opacity:0%", "opacity: 0 !important"
            ])
        }
    }

    /// Revert-check: `HiddenElementStyle.declarations(in:)` (with the declarations searched for
    /// anywhere in the style, `backface-visibility`, `opacity:0.8` and a replaced `display`
    /// read as hidden).
    func testHides_declarationsThatOnlyResembleThem_hideNothing() {
        for element in ["div", "span", "td"] {
            assertHides(false, element, [
                "", "color:red", "-webkit-backface-visibility:hidden", "backface-visibility: hidden",
                "opacity:0.8", "opacity:05", "opacity:1", "opacity:0;display:contents", "display:none;display:block", "visibility:hidden;visibility:visible",
                "overflow:hidden", "font-size:0", "font-size:0;line-height:0", "display", ":none", ";;:"
            ])
        }
    }

    /// Revert-check: `HiddenElementStyle.clipsToNoHeight(element:declarations:)`.
    func testHides_blockOfNoHeightThatClips_hides() {
        assertHides(true, "div", [
            "max-height:0;overflow:hidden", "overflow:hidden; max-height:0px", "MAX-HEIGHT:0PX;OVERFLOW:HIDDEN",
            "height:0;width:0;overflow:hidden", "height:0.0em !important;overflow:hidden !important", "height:0;overflow-y:hidden",
            "max-height:0;overflow:hidden;padding:0", "max-height:0;overflow:hidden;padding:0 0px;min-height:0",
            "display:block;max-height:0;overflow:hidden", "display:inline-block;height:0;overflow:hidden"
        ])
        assertHides(true, "P", ["max-height:0;overflow:hidden"])
        assertHides(true, "span", ["display:block;max-height:0;overflow:hidden"])
    }

    /// Revert-check: `HiddenElementStyle.withoutComments(_:)`.
    func testHides_commentInTheStyle_isNoPartOfAValue() {
        assertHides(true, "div", [
            "/* preheader */display:none", "display:none/* hide */", "color:red;/* a */display:none", "display:/**/none;/* open",
            "max-height:0/* a;b */;overflow:hidden"
        ])
        assertHides(false, "div", ["/* display:none */color:red", "/*;display:none;*/", "color:red/*;display:none", "dis/**/play:none"])
    }

    /// A browser drops a declaration it cannot read and keeps the one before it.
    /// Revert-check: `HiddenElementStyle.longhands(of:value:)`.
    func testHides_declarationABrowserDrops_replacesNothing() {
        assertHides(true, "div", [
            "visibility:hidden;visibility:", "display:none;display:-webkit-foo", "display:none;display:", "opacity:0;opacity:none",
            "display:none;display:block!ie", "height:0;height:foo;overflow:hidden", "max-height:0;overflow:hidden;display:foo",
            "max-height:0;overflow:hidden;padding:20px foo", "max-height:0;overflow:hidden;overflow:foo"
        ])
        assertHides(false, "div", [
            "display:none!ie", "max-height:0foo;overflow:hidden", "display:none;display:-webkit-box", "display:none;display:inherit",
            "opacity:0;opacity:calc(1)", "display:none;display:inline flow-root", "height:0;height:auto;overflow:hidden",
            "height:0;height:2em;overflow:hidden"
        ])
    }

    /// Revert-check: `HiddenElementStyle.displayThatClips(element:declarations:)`, and the
    /// `overflow` and `padding` shorthands in `longhands(of:value:)`.
    func testHides_otherBoxesOfNoHeightThatClip_hide() {
        for element in ["ul", "ol", "li", "dl", "dt", "dd", "pre", "form", "figure", "figcaption", "address"] {
            assertHides(true, element, ["max-height:0;overflow:hidden"])
        }
        assertHides(true, "div", ["flex", "inline-flex", "grid", "inline-grid", "flow-root", "list-item"].map {
            "display:\($0);max-height:0;overflow:hidden"
        })
        assertHides(true, "div", [
            "max-height:0;overflow:hidden;padding:0 20px", "padding:0 0 0 5px;height:0;overflow:hidden",
            "max-height:0;overflow:hidden;padding:10px;padding-top:0;padding-bottom:0",
            "max-height:0;overflow:hidden hidden", "max-height:0;overflow:auto hidden"
        ])
        assertHides(true, "span", ["float:left;max-height:0;overflow:hidden", "position:absolute;max-height:0;overflow:hidden"])
        assertHides(false, "span", ["float:none;max-height:0;overflow:hidden", "position:relative;max-height:0;overflow:hidden"])
        assertHides(false, "table", ["float:left;max-height:0;overflow:hidden", "position:absolute;max-height:0;overflow:hidden"])
        assertHides(false, "div", [
            "max-height:0;overflow:hidden;padding:0;padding-bottom:20px", "max-height:0;overflow:hidden;padding:0 0 20px",
            "max-height:0;overflow:hidden;padding-bottom:0;padding:20px", "display:table;max-height:0;overflow:hidden",
            "display:contents;max-height:0;overflow:hidden", "max-height:0;overflow:hidden;padding-bottom:calc(10px + 10px)"
        ])
    }

    /// Each of these holds a part of the style that hides and still draws its text. Read as
    /// hidden, visible mail opens as plain text, which is the fault this check was corrected for.
    /// Revert-check: the matching condition in `HiddenElementStyle.clipsToNoHeight`.
    func testHides_noHeightThatStillDrawsItsText_hidesNothing() {
        assertHides(false, "div", [
            "max-height:0", "height:0", "max-height:0;overflow:visible", "max-height:0;overflow-y:hidden;overflow:visible",
            "height:0%;overflow:hidden", "max-height:0%;overflow:hidden", "max-height:0.5em;overflow:hidden", "max-height:05px;overflow:hidden",
            "height:0;overflow:hidden;padding-bottom:56.25%", "height:0;overflow:hidden;padding-top:30px", "height:0;overflow:hidden;padding:20px 0",
            "max-height:0;min-height:40px;overflow:hidden", "max-height:0;max-height:none;overflow:hidden",
            "display:inline;max-height:0;overflow:hidden", "min-height:0;overflow:hidden", "max-width:0;overflow:visible"
        ])
        for element in ["table", "tbody", "tr", "td", "span", "a", "font", "b"] {
            assertHides(false, element, ["max-height:0;overflow:hidden", "height:0;overflow:hidden"])
        }
    }
}
