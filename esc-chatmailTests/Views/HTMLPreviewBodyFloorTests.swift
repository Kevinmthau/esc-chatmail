import XCTest
@testable import esc_chatmail

/// What `HTMLPreviewBodyFloor` writes on the `<body>` tag; `HTMLPreviewScalingWrapperLayoutTests`
/// measures what it does to the page.
final class HTMLPreviewBodyFloorTests: XCTestCase {
    private func applied(_ html: String) -> String {
        HTMLPreviewBodyFloor.applying(minimumWidthPercent: 200, to: html)
    }

    func testApplying_bodyWithoutStyle_addsTheAttribute() {
        XCTAssertEqual(applied("<html><body>x</body></html>"), #"<html><body style="min-width:200.0%!important">x</body></html>"#)
        XCTAssertEqual(applied(#"<body class="a">x"#), #"<body style="min-width:200.0%!important" class="a">x"#)
    }

    func testApplying_bodyWithStyle_isTheLastDeclaration() {
        XCTAssertEqual(
            applied(#"<BODY bgcolor=#fff STYLE = "width:100% !important;min-width:100% !important" id=b>x"#),
            #"<BODY bgcolor=#fff STYLE = "width:100% !important;min-width:100% !important;min-width:200.0%!important" id=b>x"#
        )
        XCTAssertEqual(applied("<body style='margin:0'>x"), "<body style='margin:0;min-width:200.0%!important'>x")
    }

    func testApplying_unquotedOrValuelessStyle_staysOneAttribute() {
        XCTAssertEqual(applied("<body style=margin:0>x"), "<body style=margin:0;min-width:200.0%!important>x")
        XCTAssertEqual(applied("<body style>x"), #"<body style="min-width:200.0%!important">x"#)
    }

    func testApplying_styleInsideAnotherAttribute_isNotTheStyle() {
        XCTAssertEqual(
            applied(#"<body data-style="a" title="b style='c' > d">x"#),
            #"<body style="min-width:200.0%!important" data-style="a" title="b style='c' > d">x"#
        )
    }

    func testApplying_bodyTagInACommentOrStylesheet_isLeftAlone() {
        let head = "<html><head><!-- <body style=\"a\"> --><style>/* <body> */</style></head>"
        XCTAssertEqual(applied(head + "<body>x"), head + #"<body style="min-width:200.0%!important">x"#)
    }

    func testApplying_noBodyTag_isUnchanged() {
        XCTAssertEqual(applied("<html><tbody><p>é</p></html>"), "<html><tbody><p>é</p></html>")
    }
}
