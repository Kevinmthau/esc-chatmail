import XCTest
@testable import esc_chatmail

final class EmailDOMHTMLSanitizerTests: XCTestCase {

    // MARK: - What the sanitizer removes leaves its output

    private static let sanitizers: [(name: String, run: (String) throws -> String)] = [
        ("bubble", { try EmailDOMHTMLSanitizer.removeDangerousElementsAndEventHandlers(from: $0) }),
        ("reader", { try EmailDOMHTMLSanitizer.removeOriginalReaderActiveMarkupAndEventHandlers(from: $0) })
    ]

    /// Each kind of change the sanitizer makes, below a table written with no `<tbody>`, with
    /// and without a `<p>` around it, as a body alone and inside `<html><body>`: SwiftSoup
    /// wrote such a table out as it was parsed, with what the sanitizer had removed.
    /// Revert-check: `writtenFromTheTree` in removeElementsAndEventHandlers (written from the
    /// parsed document itself, every shape here keeps what was removed, in one form of the
    /// body or both).
    func testEveryChange_belowATableWithNoTbody_leavesTheOutput() throws {
        let shapes: [(change: String, markup: String, gone: [String])] = [
            ("removeElements", "<script>alert(1)</script>", ["<script", "alert(1)"]),
            ("removeElements", "<meta http-equiv=\"refresh\" content=\"0;url=https://evil.example\">", ["<meta", "evil.example"]),
            ("removeElements", "<iframe src=\"https://evil.example/frame\"></iframe>", ["<iframe", "evil.example"]),
            ("removeElements", "<input name=\"password\">", ["<input"]),
            ("removeEventHandlerAttributes", "<b onclick=\"y()\">bold</b>", ["onclick"]),
            ("removeEventHandlerAttributes", "<img src=\"x.png\" onerror=\"y()\">", ["onerror"]),
            ("removeElements or unwrapElements", "<form action=\"https://evil.example/post\">kept</form>", ["<form", "evil.example"]),
            ("removeElements or replaceElementsWithEscapedText", "<textarea>typed</textarea>", ["<textarea"])
        ]
        for shape in shapes {
            let bodies = [
                "<div>hi</div><table><tr><td>cell " + shape.markup + "</td></tr></table>",
                "<div>hi</div><table><tr><td><p>cell " + shape.markup + "</p></td></tr></table>"
            ]
            for body in bodies {
                for html in [body, "<html><body>" + body + "</body></html>"] {
                    for sanitizer in Self.sanitizers {
                        let result = try sanitizer.run(html).lowercased()
                        for gone in shape.gone {
                            XCTAssertFalse(result.contains(gone), "\(sanitizer.name), \(shape.change): \(gone) left in \(result)")
                        }
                        XCTAssertTrue(result.contains("cell"), result)
                    }
                }
            }
        }
    }

    /// What the parser moves is not below what its bytes are in: an element written directly
    /// inside `<table>` is placed in front of the table, a second `<body>` tag gives its
    /// attributes to the first, and a table's or a `<div>`'s bytes still hold them. No
    /// ancestor of the removed node says so, which is why the output is written from a copy
    /// of the tree and not from the parsed document with its changed parts marked.
    /// Revert-check: `writtenFromTheTree` in removeElementsAndEventHandlers (both shapes keep
    /// what was removed). Marking the ancestors of each change, which was tried first, still
    /// left the first.
    func testWhatTheParserMoved_isNotInTheOutputEither() throws {
        let shapes: [(html: String, gone: String)] = [
            ("<p>hi</p><table><embed src=\"m.swf\"><tr><td>cell</td></tr></table>", "<embed"),
            ("<html><body><div>cell <body onload=\"y()\">more</div><iframe></iframe></body></html>", "onload")
        ]
        for shape in shapes {
            for sanitizer in Self.sanitizers {
                let result = try sanitizer.run(shape.html).lowercased()
                XCTAssertFalse(result.contains(shape.gone), "\(sanitizer.name): \(result)")
                XCTAssertTrue(result.contains("cell"), result)
            }
        }
    }

    /// What is written is the tree's, whatever the body's own spelling: tags in capitals and a
    /// table with no `<tbody>` come back in SwiftSoup's, as every element with an attribute
    /// already did.
    /// Revert-check: `writtenFromTheTree` (the table comes back as it was written).
    func testOutput_isTheTreesSpelling() throws {
        for sanitizer in Self.sanitizers {
            XCTAssertEqual(
                try sanitizer.run("<TABLE><TR><TD>Kept</TD></TR></TABLE><script>alert(1)</script>"),
                "<table><tbody><tr><td>Kept</td></tr></tbody></table>",
                sanitizer.name
            )
        }
    }

    /// The same question of bodies nobody wrote by hand: markup put together at random from
    /// tables with and without their sections and end tags, paragraphs, lists and misnested
    /// formatting, with the elements and handlers the sanitizer removes among them. Whatever
    /// the parser makes of one, the output read again holds none of them.
    /// Revert-check: `writtenFromTheTree` in removeElementsAndEventHandlers (474 of these
    /// 12,000 runs then keep something). Marking the ancestors of each change, which was
    /// tried first, still left over a hundred of an earlier 12,000.
    func testGeneratedBodies_outputReadAgain_holdsNothingTheSanitizerRemoves() throws {
        var generator = SanitizerMarkupGenerator(seed: 0x5A17)
        var leftCount = 0
        var examples: [String] = []
        for index in 0..<6_000 {
            let body = generator.next()
            let html = index.isMultiple(of: 3) ? "<html><head><title>t</title></head><body>" + body + "</body></html>" : body
            for sanitizer in Self.sanitizers {
                let result = try sanitizer.run(html)
                let left = try Self.removableMarkup(in: result, sanitizer: sanitizer.name)
                guard !left.isEmpty else { continue }
                leftCount += 1
                if examples.count < 3 {
                    examples.append("\(sanitizer.name) left \(left) in \(result.debugDescription) from \(html.debugDescription)")
                }
            }
        }
        XCTAssertEqual(leftCount, 0, examples.joined(separator: "\n"))
    }

    /// What a second reading of `html` finds that the named sanitizer removes: the tags it
    /// removes, unwraps or turns into text, and attributes that start with "on".
    private static func removableMarkup(in html: String, sanitizer: String) throws -> [String] {
        let tags = sanitizer == "bubble"
            ? EmailDOMHTMLSanitizer.dangerousTags
            : EmailDOMHTMLSanitizer.originalReaderActiveMarkupTags + EmailDOMHTMLSanitizer.originalReaderUnwrappedTags +
                EmailDOMHTMLSanitizer.originalReaderEscapedTextTags
        let document = try EmailDOMParseAdmission.parseDocument(html)
        var found = try document.select(tags.joined(separator: ",")).array().map { "<" + $0.tagName() + ">" }
        for element in try document.select("*").array() {
            for attribute in element.getAttributes()?.asList() ?? [] where attribute.getKey().lowercased().hasPrefix("on") {
                found.append(attribute.getKey())
            }
        }
        return found
    }

    func testRemoveDangerousElements_removesConfiguredSubtrees() throws {
        let html = """
        <p>Safe before</p>
        <script>alert('xss')</script>
        <iframe src="https://evil.example/phish"></iframe>
        <form action="https://evil.example/steal"><input name="password"></form>
        <meta http-equiv="refresh" content="0;url=https://evil.example">
        <link rel="stylesheet" href="https://evil.example/steal.css">
        <object data="malware.swf"><embed src="malware.swf"></object>
        <p>Safe after</p>
        """

        let result = try EmailDOMHTMLSanitizer.removeDangerousElementsAndEventHandlers(from: html)
        let lowercasedResult = result.lowercased()

        XCTAssertFalse(lowercasedResult.contains("<script"))
        XCTAssertFalse(lowercasedResult.contains("alert('xss')"))
        XCTAssertFalse(lowercasedResult.contains("<iframe"))
        XCTAssertFalse(lowercasedResult.contains("<form"))
        XCTAssertFalse(lowercasedResult.contains("<input"))
        XCTAssertFalse(lowercasedResult.contains("<meta"))
        XCTAssertFalse(lowercasedResult.contains("<link"))
        XCTAssertFalse(lowercasedResult.contains("<object"))
        XCTAssertFalse(lowercasedResult.contains("<embed"))
        XCTAssertFalse(lowercasedResult.contains("evil.example"))
        XCTAssertFalse(lowercasedResult.contains("malware.swf"))
        XCTAssertTrue(result.contains("<p>Safe before</p>"))
        XCTAssertTrue(result.contains("<p>Safe after</p>"))
    }

    func testOriginalReaderTextareaMarkup_isEscapedAsText() throws {
        let html = #"""
        <form action="https://phishing.example/post">
          <label>Notes</label>
          <textarea><img src="https://tracking.example/open.png"></textarea>
          <p>Safe after</p>
        </form>
        """#

        let result = try EmailDOMHTMLSanitizer.removeOriginalReaderActiveMarkupAndEventHandlers(from: html)
        let lowercasedResult = result.lowercased()

        XCTAssertTrue(result.contains("Notes"))
        XCTAssertTrue(result.contains("&lt;img"))
        XCTAssertTrue(result.contains("https://tracking.example/open.png"))
        XCTAssertTrue(result.contains("<p>Safe after</p>"))
        XCTAssertFalse(lowercasedResult.contains("<form"))
        XCTAssertFalse(lowercasedResult.contains("<label"))
        XCTAssertFalse(lowercasedResult.contains("<textarea"))
        XCTAssertFalse(lowercasedResult.contains("<img"))
        XCTAssertFalse(result.contains("phishing.example"))
    }

    func testOriginalReaderMalformedTextarea_doesNotConsumeFollowingMarkup() throws {
        let html = #"""
        <textarea>
        <p>Safe after</p>
        """#

        let result = try EmailDOMHTMLSanitizer.removeOriginalReaderActiveMarkupAndEventHandlers(from: html)
        let lowercasedResult = result.lowercased()

        XCTAssertTrue(result.contains("<p>Safe after</p>"))
        XCTAssertFalse(result.contains("&lt;p&gt;Safe after&lt;/p&gt;"))
        XCTAssertFalse(lowercasedResult.contains("<textarea"))
    }

    func testRemoveEventHandlers_preservesCloudflareImageDirectiveInURLPath() throws {
        let html = """
        <img src="https://content.example/cdn-cgi/image/onerror=redirect,width=650,dpr=2,format=auto/photo.jpeg" onerror="alert('xss')" alt="Photo">
        """

        let result = try EmailDOMHTMLSanitizer.removeDangerousElementsAndEventHandlers(from: html)

        XCTAssertTrue(result.contains("onerror=redirect,width=650"))
        XCTAssertTrue(result.contains("alt=\"Photo\""))
        XCTAssertFalse(result.contains(" onerror="))
        XCTAssertFalse(result.contains("alert('xss')"))
    }

    func testRemoveEventHandlers_removesEveryAttributeStartingWithOn() throws {
        let html = """
        <div onclick="steal()" ONMOUSEOVER="track()" one="also-event-like" data-on="keep">Body</div>
        """

        let result = try EmailDOMHTMLSanitizer.removeDangerousElementsAndEventHandlers(from: html)

        XCTAssertFalse(result.contains("onclick"))
        XCTAssertFalse(result.contains("ONMOUSEOVER"))
        XCTAssertFalse(result.contains("one="))
        XCTAssertFalse(result.contains("steal()"))
        XCTAssertFalse(result.contains("track()"))
        XCTAssertTrue(result.contains("data-on=\"keep\""))
        XCTAssertTrue(result.contains(">Body</div>"))
    }

    func testStyleTags_preserved() throws {
        let html = """
        <style>
        body { background: red; }
        @media (max-width: 600px) { .content { width: 100%; } }
        </style>
        <p>Content</p>
        """

        let result = try EmailDOMHTMLSanitizer.removeDangerousElementsAndEventHandlers(from: html)

        XCTAssertTrue(result.contains("<style>"))
        XCTAssertTrue(result.contains("@media"))
        XCTAssertTrue(result.contains(".content"))
        XCTAssertTrue(result.contains("<p>Content</p>"))
    }

    func testSVGPolicy_removesForeignObjectSubtree() throws {
        let html = #"""
        <p>Safe before</p>
        <svg width="100" height="100">
          <foreignObject width="100" height="100">
            <body xmlns="http://www.w3.org/1999/xhtml" onload="steal()">Injected HTML</body>
          </foreignObject>
        </svg>
        <p>Safe after</p>
        """#

        let result = try EmailDOMHTMLSanitizer.removeDangerousElementsAndEventHandlers(from: html)
        let lowercasedResult = result.lowercased()

        XCTAssertFalse(lowercasedResult.contains("<svg"))
        XCTAssertFalse(lowercasedResult.contains("<foreignobject"))
        XCTAssertFalse(result.contains("Injected HTML"))
        XCTAssertFalse(lowercasedResult.contains("onload"))
        XCTAssertTrue(result.contains("<p>Safe before</p>"))
        XCTAssertTrue(result.contains("<p>Safe after</p>"))
    }

    func testSVGPolicy_removesAnimateElements() throws {
        let html = #"""
        <p>Safe before</p>
        <svg>
          <circle r="10">
            <animate attributeName="r" from="10" to="50" begin="0s" dur="1s"></animate>
            <animateTransform attributeName="transform" type="rotate" from="0" to="360"></animateTransform>
          </circle>
        </svg>
        <p>Safe after</p>
        """#

        let result = try EmailDOMHTMLSanitizer.removeDangerousElementsAndEventHandlers(from: html)
        let lowercasedResult = result.lowercased()

        XCTAssertFalse(lowercasedResult.contains("<svg"))
        XCTAssertFalse(lowercasedResult.contains("<animate"))
        XCTAssertFalse(lowercasedResult.contains("attributename"))
        XCTAssertTrue(result.contains("<p>Safe before</p>"))
        XCTAssertTrue(result.contains("<p>Safe after</p>"))
    }

    func testSVGPolicy_removesSetElements() throws {
        let html = #"""
        <p>Safe before</p>
        <svg>
          <set attributeName="href" to="javascript:alert(1)" begin="0s"></set>
        </svg>
        <p>Safe after</p>
        """#

        let result = try EmailDOMHTMLSanitizer.removeDangerousElementsAndEventHandlers(from: html)
        let lowercasedResult = result.lowercased()

        XCTAssertFalse(lowercasedResult.contains("<svg"))
        XCTAssertFalse(lowercasedResult.contains("<set"))
        XCTAssertFalse(lowercasedResult.contains("javascript:"))
        XCTAssertTrue(result.contains("<p>Safe before</p>"))
        XCTAssertTrue(result.contains("<p>Safe after</p>"))
    }

    func testSVGPolicy_removesHrefAndXlinkReferences() throws {
        let html = #"""
        <p>Safe before</p>
        <svg>
          <defs><path id="icon" d="M0 0h10v10z"></path></defs>
          <use href="javascript:alert(1)"></use>
          <use xlink:href="https://evil.example/sprite.svg#icon"></use>
          <a href="https://evil.example/phish"><text>Click</text></a>
        </svg>
        <p>Safe after</p>
        """#

        let result = try EmailDOMHTMLSanitizer.removeDangerousElementsAndEventHandlers(from: html)
        let lowercasedResult = result.lowercased()

        XCTAssertFalse(lowercasedResult.contains("<svg"))
        XCTAssertFalse(lowercasedResult.contains("<use"))
        XCTAssertFalse(lowercasedResult.contains("href="))
        XCTAssertFalse(lowercasedResult.contains("xlink:href"))
        XCTAssertFalse(lowercasedResult.contains("javascript:"))
        XCTAssertFalse(lowercasedResult.contains("evil.example"))
        XCTAssertTrue(result.contains("<p>Safe before</p>"))
        XCTAssertTrue(result.contains("<p>Safe after</p>"))
    }

    func testSVGPolicy_removesExternalImageReferences() throws {
        let html = #"""
        <p>Safe before</p>
        <svg>
          <image href="https://evil.example/pixel.png" width="1" height="1"></image>
          <feImage xlink:href="https://evil.example/filter.png"></feImage>
        </svg>
        <p>Safe after</p>
        """#

        let result = try EmailDOMHTMLSanitizer.removeDangerousElementsAndEventHandlers(from: html)
        let lowercasedResult = result.lowercased()

        XCTAssertFalse(lowercasedResult.contains("<svg"))
        XCTAssertFalse(lowercasedResult.contains("<image"))
        XCTAssertFalse(lowercasedResult.contains("<feimage"))
        XCTAssertFalse(lowercasedResult.contains("href="))
        XCTAssertFalse(lowercasedResult.contains("evil.example"))
        XCTAssertTrue(result.contains("<p>Safe before</p>"))
        XCTAssertTrue(result.contains("<p>Safe after</p>"))
    }

    func testSVGPolicy_removesOrphanReferenceElementsWithAttributes() throws {
        let html = #"""
        <p>Safe before</p>
        <use href="javascript:alert(1)"></use>
        <image href="https://evil.example/pixel.png" width="1" height="1"></image>
        <p>Safe after</p>
        """#

        let result = try EmailDOMHTMLSanitizer.removeDangerousElementsAndEventHandlers(from: html)
        let lowercasedResult = result.lowercased()

        XCTAssertFalse(lowercasedResult.contains("<use"))
        XCTAssertFalse(lowercasedResult.contains("<image"))
        XCTAssertFalse(lowercasedResult.contains("href="))
        XCTAssertFalse(lowercasedResult.contains("evil.example"))
        XCTAssertFalse(lowercasedResult.contains("javascript:"))
        XCTAssertTrue(result.contains("<p>Safe before</p>"))
        XCTAssertTrue(result.contains("<p>Safe after</p>"))
    }

    /// `<math>`, `<xmp>` and `<noembed>` leave the output with what they hold: SwiftSoup and
    /// WebKit do not read their content alike, and each carried a
    /// `<meta http-equiv="refresh">` past both passes (`EmailDOMHTMLSanitizerWebKitReadingTests`
    /// has a web view read these). SwiftSoup holds the first `<meta>` as a style sheet's
    /// text and the others inside an attribute's value and a comment.
    /// Revert-check: "math", "xmp" and "noembed" in `EmailDOMHTMLSanitizer.dangerousTags`, and
    /// "math" and "noembed" in `originalReaderActiveMarkupTags` with "xmp" in
    /// `originalReaderEscapedTextTags` (each one's shape then keeps its element).
    func testElementsWebKitReadsAnotherWay_leaveTheOutput() throws {
        let shapes: [(tag: String, html: String)] = [
            ("math", #"<math><style><meta http-equiv="refresh" content="0;url=https://evil.example"></style></math>"#),
            ("math", #"<MATH><annotation-xml><STYLE><div><iframe src="https://evil.example/f"></iframe></div></STYLE></annotation-xml></MATH>"#),
            ("xmp", #"<xmp><p title="</xmp><meta http-equiv=refresh content=0;url=https://evil.example>">x</p></xmp>"#),
            ("xmp", #"<xmp><!--</xmp><meta http-equiv=refresh content=0;url=https://evil.example>--></xmp>"#),
            ("noembed", #"<noembed><p title="</noembed><meta http-equiv=refresh content=0;url=https://evil.example>">x</p></noembed>"#)
        ]
        for shape in shapes {
            for body in ["<p>Safe before</p>" + shape.html + "<p>Safe after</p>", "<table><tr><td>Safe before" + shape.html + "Safe after</td></tr></table>"] {
                for html in [body, "<html><body>" + body + "</body></html>"] {
                    for sanitizer in Self.sanitizers {
                        let result = try sanitizer.run(html)
                        let lowercasedResult = result.lowercased()
                        XCTAssertFalse(lowercasedResult.contains("<" + shape.tag), "\(sanitizer.name): \(result)")
                        XCTAssertFalse(lowercasedResult.contains("<meta"), "\(sanitizer.name): \(result)")
                        XCTAssertFalse(lowercasedResult.contains("<iframe"), "\(sanitizer.name): \(result)")
                        XCTAssertTrue(result.contains("Safe before"), "\(sanitizer.name): \(result)")
                        XCTAssertTrue(result.contains("Safe after"), "\(sanitizer.name): \(result)")
                    }
                }
            }
        }
    }

    /// The reader shows what an `<xmp>` holds as text, as a browser shows it, and the bubble's
    /// pass removes it whole, as it removes a `<textarea>`.
    /// Revert-check: "xmp" in `originalReaderEscapedTextTags` (the reader's output keeps
    /// the `<b>`), and "xmp" in `dangerousTags` (the bubble's keeps the element).
    func testXmp_isTextToTheReaderAndGoneFromTheBubble() throws {
        let html = "<p>Safe before</p><xmp>if a < b: <b>bold</b></xmp><p>Safe after</p>"

        let reader = try EmailDOMHTMLSanitizer.removeOriginalReaderActiveMarkupAndEventHandlers(from: html)
        XCTAssertEqual(reader, "<p>Safe before</p>if a &lt; b: &lt;b&gt;bold&lt;/b&gt;<p>Safe after</p>")

        let bubble = try EmailDOMHTMLSanitizer.removeDangerousElementsAndEventHandlers(from: html)
        XCTAssertEqual(bubble, "<p>Safe before</p><p>Safe after</p>")
    }

    func testSafeLayoutAndEmailAttributes_preserved() throws {
        let html = """
        <table id="container" class="layout" role="presentation" data-template="receipt" aria-label="Receipt" width="600" cellpadding="0" cellspacing="0" border="0" style="width: 100%">
          <tr><td align="center" valign="top" bgcolor="#ffffff">
            <img src="https://example.com/logo.png" alt="Logo" width="120" height="40" data-cid="logo" aria-hidden="true" style="display: block">
          </td></tr>
        </table>
        """

        let result = try EmailDOMHTMLSanitizer.removeDangerousElementsAndEventHandlers(from: html)

        XCTAssertTrue(result.contains("id=\"container\""))
        XCTAssertTrue(result.contains("class=\"layout\""))
        XCTAssertTrue(result.contains("role=\"presentation\""))
        XCTAssertTrue(result.contains("data-template=\"receipt\""))
        XCTAssertTrue(result.contains("aria-label=\"Receipt\""))
        XCTAssertTrue(result.contains("width=\"600\""))
        XCTAssertTrue(result.contains("cellpadding=\"0\""))
        XCTAssertTrue(result.contains("cellspacing=\"0\""))
        XCTAssertTrue(result.contains("style=\"width: 100%\""))
        XCTAssertTrue(result.contains("align=\"center\""))
        XCTAssertTrue(result.contains("bgcolor=\"#ffffff\""))
        XCTAssertTrue(result.contains("src=\"https://example.com/logo.png\""))
        XCTAssertTrue(result.contains("data-cid=\"logo\""))
        XCTAssertTrue(result.contains("aria-hidden=\"true\""))
    }

    func testStandaloneTableRowFragment_preservesRowAndCellLayout() throws {
        let html = #"""
        <tr onclick="steal()">
          <td onmouseover="track()">Cell</td>
          <td><script>alert('xss')</script>Second</td>
        </tr>
        """#

        let result = try EmailDOMHTMLSanitizer.removeDangerousElementsAndEventHandlers(from: html)
        let lowercasedResult = result.lowercased()

        XCTAssertFalse(lowercasedResult.contains("<html"))
        XCTAssertFalse(lowercasedResult.contains("<body"))
        XCTAssertTrue(lowercasedResult.contains("<tr"))
        XCTAssertTrue(result.contains("<td>Cell</td>"))
        XCTAssertTrue(result.contains("<td>Second</td>"))
        XCTAssertFalse(lowercasedResult.contains("onclick"))
        XCTAssertFalse(lowercasedResult.contains("onmouseover"))
        XCTAssertFalse(lowercasedResult.contains("<script"))
        XCTAssertFalse(result.contains("alert('xss')"))
    }

    func testStandaloneTableBodyFragment_preservesTableSectionLayout() throws {
        let html = """
        <tbody>
          <tr><td>Cell</td></tr>
        </tbody>
        """

        let result = try EmailDOMHTMLSanitizer.removeDangerousElementsAndEventHandlers(from: html)
        let lowercasedResult = result.lowercased()

        XCTAssertFalse(lowercasedResult.contains("<html"))
        XCTAssertFalse(lowercasedResult.contains("<body"))
        XCTAssertTrue(lowercasedResult.contains("<tbody"))
        XCTAssertTrue(result.contains("<tr><td>Cell</td></tr>"))
    }

    func testSelfClosingDangerousTags_doNotRemoveFollowingSafeContent() throws {
        let html = """
        <p>Before</p><iframe src="https://evil.example/phish"/><p>After iframe</p><script src="bad.js"/><p>After script</p>
        """

        let result = try EmailDOMHTMLSanitizer.removeDangerousElementsAndEventHandlers(from: html)

        XCTAssertFalse(result.lowercased().contains("<iframe"))
        XCTAssertFalse(result.lowercased().contains("<script"))
        XCTAssertFalse(result.contains("bad.js"))
        XCTAssertTrue(result.contains("<p>Before</p>"))
        XCTAssertTrue(result.contains("<p>After iframe</p>"))
        XCTAssertTrue(result.contains("<p>After script</p>"))
    }

    func testUnclosedDangerousTags_doNotRemoveFollowingSafeContent() throws {
        let html = """
        <p>Before</p><iframe src="https://evil.example/phish"><p>After iframe</p><form action="bad"><p>After form</p>
        """

        let result = try EmailDOMHTMLSanitizer.removeDangerousElementsAndEventHandlers(from: html)

        XCTAssertFalse(result.lowercased().contains("<iframe"))
        XCTAssertFalse(result.lowercased().contains("<form"))
        XCTAssertTrue(result.contains("<p>Before</p>"))
        XCTAssertTrue(result.contains("<p>After iframe</p>"))
        XCTAssertTrue(result.contains("<p>After form</p>"))
    }

    func testUnclosedDangerousTagBeforeLaterSameNameTag_doesNotRemoveInterveningSafeContent() throws {
        let html = """
        <iframe src="https://evil.example/first"><p>Keep</p><iframe src="https://evil.example/second"></iframe><p>After iframe</p>
        """

        let result = try EmailDOMHTMLSanitizer.removeDangerousElementsAndEventHandlers(from: html)

        XCTAssertFalse(result.lowercased().contains("<iframe"))
        XCTAssertFalse(result.contains("evil.example"))
        XCTAssertTrue(result.contains("<p>Keep</p>"))
        XCTAssertTrue(result.contains("<p>After iframe</p>"))
    }

    func testMalformedDangerousClosingTagName_doesNotRemoveFollowingSafeContent() throws {
        let html = """
        <p>Before</p><iframe src="https://evil.example/phish"><p>After iframe</p></iframefake><p>After fake close</p>
        """

        let result = try EmailDOMHTMLSanitizer.removeDangerousElementsAndEventHandlers(from: html)

        XCTAssertFalse(result.lowercased().contains("<iframe"))
        XCTAssertTrue(result.contains("<p>Before</p>"))
        XCTAssertTrue(result.contains("<p>After iframe</p>"))
        XCTAssertTrue(result.contains("<p>After fake close</p>"))
    }

    func testDangerousClosingTagInsideComment_doesNotRemoveFollowingSafeContent() throws {
        let html = """
        <p>Before</p><iframe src="https://evil.example/phish"><!-- </iframe> --><p>After comment</p>
        """

        let result = try EmailDOMHTMLSanitizer.removeDangerousElementsAndEventHandlers(from: html)

        XCTAssertFalse(result.lowercased().contains("<iframe"))
        XCTAssertTrue(result.contains("<p>Before</p>"))
        XCTAssertTrue(result.contains("<p>After comment</p>"))
    }

    func testPlainText_returnsUnchanged() throws {
        let text = "Hello, this is plain text without any HTML."

        let result = try EmailDOMHTMLSanitizer.removeDangerousElementsAndEventHandlers(from: text)

        XCTAssertEqual(result, text)
    }

    func testPlainTextAngleBracketPlaceholder_returnsUnchanged() throws {
        let text = "Press <enter> to continue"

        let result = try EmailDOMHTMLSanitizer.removeDangerousElementsAndEventHandlers(from: text)

        XCTAssertEqual(result, text)
    }

    func testPlainTextAngleBracketEmailAddress_returnsUnchanged() throws {
        let text = "Contact <alice@example.com> for details"

        let result = try EmailDOMHTMLSanitizer.removeDangerousElementsAndEventHandlers(from: text)

        XCTAssertEqual(result, text)
    }

    func testPlainTextAngleBracketSVGChildNames_returnsUnchanged() throws {
        let text = "Literal placeholders: <set>, <use>, <image>, and <animate>"

        let result = try EmailDOMHTMLSanitizer.removeDangerousElementsAndEventHandlers(from: text)

        XCTAssertEqual(result, text)
    }

    func testUnknownTagWithAssignedAttribute_isTreatedAsHTML() throws {
        let html = #"<email-card data-template="receipt" onclick="steal()">Receipt body"#

        let result = try EmailDOMHTMLSanitizer.removeDangerousElementsAndEventHandlers(from: html)

        XCTAssertTrue(result.contains(#"data-template="receipt""#))
        XCTAssertFalse(result.contains("onclick"))
        XCTAssertFalse(result.contains("steal()"))
        XCTAssertTrue(result.contains("Receipt body"))
    }

    func testFragmentInput_returnsFragmentWithoutDocumentWrappers() throws {
        let html = "<p>Hello</p><script>alert('xss')</script><p>World</p>"

        let result = try EmailDOMHTMLSanitizer.removeDangerousElementsAndEventHandlers(from: html)

        XCTAssertFalse(result.lowercased().contains("<html"))
        XCTAssertFalse(result.lowercased().contains("<body"))
        XCTAssertTrue(result.contains("<p>Hello</p>"))
        XCTAssertTrue(result.contains("<p>World</p>"))
    }

    func testFragmentWithHeaderElement_returnsFragmentWithoutDocumentWrappers() throws {
        let html = #"""
        <header onclick="steal()"><p>Hello</p></header>
        <script>alert('xss')</script>
        <p>World</p>
        """#

        let result = try EmailDOMHTMLSanitizer.removeDangerousElementsAndEventHandlers(from: html)
        let lowercasedResult = result.lowercased()

        XCTAssertFalse(lowercasedResult.contains("<html"))
        XCTAssertFalse(lowercasedResult.contains("<body"))
        XCTAssertTrue(result.contains("<header>"))
        XCTAssertTrue(result.contains("<p>Hello</p>"))
        XCTAssertTrue(result.contains("<p>World</p>"))
        XCTAssertFalse(lowercasedResult.contains("onclick"))
        XCTAssertFalse(lowercasedResult.contains("<script"))
    }

    func testDocumentInput_returnsFullDocument() throws {
        let html = """
        <!DOCTYPE html>
        <html>
        <head><title>Subject</title><script>alert('xss')</script></head>
        <body><p>Body</p></body>
        </html>
        """

        let result = try EmailDOMHTMLSanitizer.removeDangerousElementsAndEventHandlers(from: html)

        XCTAssertTrue(result.contains("<!DOCTYPE"))
        XCTAssertTrue(result.lowercased().contains("<html"))
        XCTAssertTrue(result.lowercased().contains("<body"))
        XCTAssertTrue(result.contains("<title>Subject</title>"))
        XCTAssertTrue(result.contains("<p>Body</p>"))
        XCTAssertFalse(result.lowercased().contains("<script"))
    }

    func testBodyOnlyDocument_preservesBodyElementAndAttributes() throws {
        let html = #"""
        <body class="promo" style="margin:0" bgcolor="#f4f4f4" onload="steal()">
          <p>Offer</p>
          <script>alert('xss')</script>
        </body>
        """#

        let result = try EmailDOMHTMLSanitizer.removeDangerousElementsAndEventHandlers(from: html)
        let lowercasedResult = result.lowercased()

        XCTAssertTrue(lowercasedResult.contains("<html"))
        XCTAssertTrue(lowercasedResult.contains("<body"))
        XCTAssertTrue(result.contains(#"class="promo""#))
        XCTAssertTrue(result.contains(#"style="margin:0""#))
        XCTAssertTrue(result.contains("bgcolor=\"#f4f4f4\""))
        XCTAssertTrue(result.contains("<p>Offer</p>"))
        XCTAssertFalse(lowercasedResult.contains("onload"))
        XCTAssertFalse(lowercasedResult.contains("<script"))
        XCTAssertFalse(result.contains("alert('xss')"))
    }

    func testLateBodyDocument_preservesBodyElementAndAttributes() throws {
        let preheader = String(repeating: "Hidden preheader text. ", count: 120)
        let html = #"""
        <!-- \#(preheader) -->
        <body class="promo" style="margin:0" bgcolor="#f4f4f4" onload="steal()">
          <p>Offer</p>
          <script>alert('xss')</script>
        </body>
        """#
        let bodyRange = try XCTUnwrap(html.range(of: "<body"))
        XCTAssertGreaterThan(html.distance(from: html.startIndex, to: bodyRange.lowerBound), 2048)

        let result = try EmailDOMHTMLSanitizer.removeDangerousElementsAndEventHandlers(from: html)
        let lowercasedResult = result.lowercased()

        XCTAssertTrue(lowercasedResult.contains("<html"))
        XCTAssertTrue(lowercasedResult.contains("<body"))
        XCTAssertTrue(result.contains(#"class="promo""#))
        XCTAssertTrue(result.contains(#"style="margin:0""#))
        XCTAssertTrue(result.contains("bgcolor=\"#f4f4f4\""))
        XCTAssertTrue(result.contains("<p>Offer</p>"))
        XCTAssertFalse(lowercasedResult.contains("onload"))
        XCTAssertFalse(lowercasedResult.contains("<script"))
        XCTAssertFalse(result.contains("alert('xss')"))
    }
}

final class EmailDOMHTMLSanitizerPipelineTests: XCTestCase {
    func testPlainTextAngleBracketEmailAddressPreserved() {
        let text = "Contact <alice@example.com> for details"

        XCTAssertEqual(
            HTMLSanitizerService.shared.sanitize(text, rewriteModernImageFormatHints: false),
            text
        )
    }

    func testServicePreservesStandaloneTableRowFragment() {
        let html = #"<tr onclick="steal()"><td>Cell</td></tr>"#

        let result = HTMLSanitizerService.shared.sanitize(
            html,
            rewriteModernImageFormatHints: false
        )
        let lowercasedResult = result.lowercased()

        XCTAssertFalse(lowercasedResult.contains("<html"))
        XCTAssertFalse(lowercasedResult.contains("<body"))
        XCTAssertTrue(lowercasedResult.contains("<tr"))
        XCTAssertTrue(result.contains("<td>Cell</td>"))
        XCTAssertFalse(lowercasedResult.contains("onclick"))
    }

    func testServiceBodyOnlyDocumentPreservesBodyAttributes() {
        let html = #"""
        <body class="promo" style="margin:0" bgcolor="#f4f4f4" onload="steal()">
          <p>Offer</p>
          <script>alert('xss')</script>
        </body>
        """#

        let result = HTMLSanitizerService.shared.sanitize(
            html,
            rewriteModernImageFormatHints: false
        )
        let lowercasedResult = result.lowercased()

        XCTAssertTrue(lowercasedResult.contains("<body"))
        XCTAssertTrue(result.contains(#"class="promo""#))
        XCTAssertTrue(result.contains(#"style="margin:0""#))
        XCTAssertTrue(result.contains("bgcolor=\"#f4f4f4\""))
        XCTAssertTrue(result.contains("<p>Offer</p>"))
        XCTAssertFalse(lowercasedResult.contains("onload"))
        XCTAssertFalse(lowercasedResult.contains("<script"))
        XCTAssertFalse(result.contains("alert('xss')"))
    }

    func testFullPipelineKeepsSpecializedSanitizersAfterDOMFirstPass() {
        let html = #"""
        <p onclick="steal()">Body</p>
        <a href="java%73cript:alert('xss')">Bad link</a>
        <img src="cid:image001.png@01D12345.67890ABC" onerror="hack()" alt="Inline">
        <img src="https://tracking.example.com/open.gif" alt="Tracker">
        <img src="https://content.example/cdn-cgi/image/width=650,format=auto/photo.jpeg" alt="Hero">
        <style>
        .hero { background: url('javascript:alert(1)'); }
        @import url("https://evil.example/styles.css");
        </style>
        <p style="color: red; behavior: url(#default#time2);">Styled body</p>
        """#

        assertFullSanitizationInvariants(HTMLSanitizerService.shared.sanitize(html))
    }

    func testFullPipelineRemovesInlineSVGReferences() {
        let html = #"""
        <p>Body</p>
        <svg>
          <use href="#local-symbol"></use>
          <use xlink:href="https://evil.example/sprite.svg#icon"></use>
          <image href="https://evil.example/pixel.png"></image>
        </svg>
        """#

        let result = HTMLSanitizerService.shared.sanitize(
            html,
            rewriteModernImageFormatHints: false
        )
        let lowercasedResult = result.lowercased()

        XCTAssertTrue(result.contains("<p>Body</p>"))
        XCTAssertFalse(lowercasedResult.contains("<svg"))
        XCTAssertFalse(lowercasedResult.contains("<use"))
        XCTAssertFalse(lowercasedResult.contains("<image"))
        XCTAssertFalse(lowercasedResult.contains("href="))
        XCTAssertFalse(lowercasedResult.contains("evil.example"))
    }

    private func assertFullSanitizationInvariants(
        _ result: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let lowercasedResult = result.lowercased()

        XCTAssertTrue(result.contains("Body"), file: file, line: line)
        XCTAssertTrue(result.contains("Styled body"), file: file, line: line)
        XCTAssertFalse(lowercasedResult.contains("href="), file: file, line: line)
        XCTAssertTrue(
            result.contains("cid:image001.png@01D12345.67890ABC"),
            file: file,
            line: line
        )
        XCTAssertTrue(result.contains("format=jpeg"), file: file, line: line)
        XCTAssertTrue(result.contains("alt=\"Hero\""), file: file, line: line)
        XCTAssertTrue(result.contains("<style"), file: file, line: line)
        XCTAssertTrue(result.contains("color: red"), file: file, line: line)

        XCTAssertFalse(lowercasedResult.contains("onclick"), file: file, line: line)
        XCTAssertFalse(lowercasedResult.contains("onerror"), file: file, line: line)
        XCTAssertFalse(lowercasedResult.contains("java%73cript"), file: file, line: line)
        XCTAssertFalse(lowercasedResult.contains("javascript:"), file: file, line: line)
        XCTAssertFalse(lowercasedResult.contains("tracking.example.com"), file: file, line: line)
        XCTAssertFalse(result.contains("alt=\"Tracker\""), file: file, line: line)
        XCTAssertFalse(lowercasedResult.contains("@import"), file: file, line: line)
        XCTAssertFalse(lowercasedResult.contains("behavior:"), file: file, line: line)
    }
}

/// Seeded markup for `testGeneratedBodies_outputReadAgain_holdsNothingTheSanitizerRemoves`:
/// structure a parser has to repair, and what the sanitizer removes. No comments and no
/// element whose content is read as text (`style`, `title`, `noscript`), so what the
/// output holds on a second reading is what the first reading's tree held.
private struct SanitizerMarkupGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    private static let pieces: [String] = [
        "<table>", "</table>", "<tbody>", "</tbody>", "<tr>", "</tr>", "<td>", "</td>", "<th>", "<td colspan=2>",
        "<p>", "</p>", "<div>", "</div>", "<ul>", "</ul>", "<li>", "</li>", "<blockquote>", "</blockquote>",
        "<b>", "</b>", "<i>", "</i>", "<a href=\"https://example.com/a\">", "</a>", "<span>", "</span>", "<font size=2>", "</font>",
        "<center>", "</center>", "<h2>", "</h2>", "<br>", "<hr>", "<img src=\"a.png\">",
        "text ", "more words ", "x", " ",
        "<script>alert(1)</script>", "<iframe src=\"https://evil.example/f\"></iframe>",
        "<meta http-equiv=\"refresh\" content=\"0;url=https://evil.example\">", "<link rel=\"stylesheet\" href=\"https://evil.example/s.css\">",
        "<input name=\"q\">", "<form action=\"https://evil.example/post\">", "</form>", "<button>", "</button>",
        "<object data=\"m.swf\"></object>", "<embed src=\"m.swf\">", "<base href=\"https://evil.example/\">",
        "<label>", "</label>", "<select><option>one</option></select>", "<textarea>typed</textarea>",
        "<b onclick=\"y()\">", "<img src=\"a.png\" onerror=\"y()\">", "<td onmouseover=\"y()\">", "<p onclick=\"y()\">",
        "<div onload=\"y()\">", "<a href=\"https://example.com/b\" onclick=\"y()\">", "<tr onclick=\"y()\">", "<table onclick=\"y()\">",
        "<body onload=\"y()\">", "<html onclick=\"y()\">", "</body>", "<caption>", "<col>"
    ]

    mutating func next() -> String {
        let length = 3 + Int(random() % 28)
        var text = ""
        for _ in 0..<length {
            text += Self.pieces[Int(random() % UInt64(Self.pieces.count))]
        }
        return text
    }

    /// SplitMix64.
    private mutating func random() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
