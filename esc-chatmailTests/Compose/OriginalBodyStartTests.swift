import XCTest
@testable import esc_chatmail

/// `MessageFormatBuilderTests` and `MimeBuilderReplyTests` have what is written there.
///
/// Revert-checks, in `OriginalBodyStart`: the branches of `index(in:)`, `textOnlyElements`,
/// `pastConditionalEnd`, and `followsEquals` in `endOfTag`.
final class OriginalBodyStartTests: XCTestCase {
    /// `|` is where the app writes; none where it finds no place.
    private func assertStart(_ marked: String, file: StaticString = #filePath, line: UInt = #line) {
        // By scalar: a combining mark after the `|` makes one character of the two.
        let html = String(String.UnicodeScalarView(marked.unicodeScalars.filter { $0 != "|" }))
        var found = html
        if let index = OriginalBodyStart.index(in: html) { found.insert(contentsOf: "|", at: index) }
        XCTAssertEqual(found, marked, file: file, line: line)
    }

    func testIndex_ordinaryBody_isAfterItsTag() {
        assertStart("<html><head></head><body>|Hi</body></html>")
        assertStart("<!DOCTYPE html>\n<HTML><BODY\nbgcolor=#fff>| Hi")
        assertStart("<p>é 👩‍👩‍👧 1 < 2</p><body title='a > b' data-x=\"c > d\">|\u{301}Hi")
    }

    func testIndex_noBody_isNil() {
        assertStart("")
        assertStart("Hi <b>there</b> <")
        assertStart("<html><tbody><bodyguard>Hi")
        assertStart("<body style=\"color:#000")
    }

    func testIndex_bodyInACommentOrAnElementsText_isPassedOver() {
        assertStart("<!-- <body> --><!--><style>/* <body> */ p > b {}</style><body>|Hi")
        assertStart("<title><body></title><script>\"</scripts><body>\"</SCRIPT ><textarea><!--</textarea><body>|Hi")
    }

    /// A client shows nothing after an opening that never closes.
    func testIndex_bodyAfterAnUnclosedCommentOrStyle_isNil() {
        assertStart("<!-- <body>Hi</body>")
        assertStart("<style>p{}<body>Hi</body>")
    }

    /// A browser ends each of these tags at its first `>`.
    func testIndex_strayQuoteInATag_doesNotHideTheBody() {
        assertStart("<meta content=\"width=device-width\"\"><body class=\"a\"\">|<a href=\"x\">Hi</a>")
        assertStart("<meta content=it's><body>|It's")
    }

    func testIndex_bodyOpenedForOutlookAndForTheRest_isAfterThePartHiddenFromOutlook() {
        for end in ["<!--<![endif]-->", "<!-- <![endif]-->", "<![endif]-->", "<![ENDIF]>"] {
            assertStart("""
            </head><!--[if mso]><body class="mso"><![endif]--><!--[if !mso]><!-->
            <body class="full-padding">
            \(end)|
            <table>
            """)
        }
        // A marker further on closes something else.
        assertStart("<body>|<p>Hi</p><!--<![endif]-->")
        assertStart("<body>|<!--[if mso]><table><![endif]-->")
        assertStart("<!--[if mso]><body class=\"mso\"><![endif]--><p>Hi</p>")
    }
}
