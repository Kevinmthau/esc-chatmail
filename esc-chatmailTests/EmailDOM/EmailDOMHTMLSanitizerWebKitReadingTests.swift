import WebKit
import XCTest
@testable import esc_chatmail

/// Has a web view read what the two sanitizing paths write, and asks the web view what it holds.
///
/// `EmailDOMHTMLSanitizerTests` reads the output a second time with SwiftSoup, which finds what
/// the first reading found. The reader that counts is WebKit, and it does not read every
/// element's content as SwiftSoup (2.13.5) does: a `<style>` below `<math>` is text to SwiftSoup
/// and markup to WebKit, and what `<xmp>` and `<noembed>` hold is markup to SwiftSoup and text
/// up to the end tag to WebKit, wherever that end tag is written. Either way an element the
/// sanitizer never saw was in the page: a `<meta http-equiv="refresh">`, which the app's
/// navigation policies let a web view follow (found in the code review of 2026-12-19).
///
/// HONEST SCOPE: the web view is the WebKit of the simulator or Mac this runs on. The generated
/// bodies come from one vocabulary and say nothing of a shape outside it.
@MainActor
final class EmailDOMHTMLSanitizerWebKitReadingTests: XCTestCase {
    /// The app's two sanitizing paths, each up to what it hands the wrapper.
    private enum Path: String, CaseIterable {
        case bubble
        case reader

        /// What the path removes, unwraps or writes as text: none may be an element of the page.
        var removed: [String] {
            switch self {
            case .bubble:
                return EmailDOMHTMLSanitizer.dangerousTags
            case .reader:
                return EmailDOMHTMLSanitizer.originalReaderActiveMarkupTags + EmailDOMHTMLSanitizer.originalReaderUnwrappedTags +
                    EmailDOMHTMLSanitizer.originalReaderEscapedTextTags
            }
        }

        func sanitize(_ html: String) -> String {
            let sanitizer = HTMLSanitizerService.shared
            switch self {
            case .bubble:
                return sanitizer.sanitize(html, rewriteModernImageFormatHints: false)
            case .reader:
                return sanitizer.sanitizeOriginalReaderURLs(sanitizer.removeOriginalReaderActiveMarkupAndEventHandlers(html))
            }
        }
    }

    /// Lets the test's own document load and nothing else, so nothing here reaches the network.
    private final class DocumentLoad: NSObject, WKNavigationDelegate {
        var continuation: CheckedContinuation<Void, Error>?

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            decisionHandler(navigationAction.request.url?.absoluteString == "about:blank" ? .allow : .cancel)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(.success(())) }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(.failure(error)) }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            finish(.failure(error))
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finish(.failure(URLError(.cannotLoadFromNetwork))) }

        private func finish(_ result: Result<Void, Error>) {
            continuation?.resume(with: result)
            continuation = nil
        }
    }

    /// What the web view holds once it has read a document.
    private struct Reading: Decodable {
        struct Finding: Decodable {
            /// The `data-run` of the container the element is in, -1 for none.
            let run: Int
            let what: String
        }

        let found: [Finding]
        /// The `data-run` containers the page holds.
        let containers: Int
        let text: String
    }

    /// Every element of the page that the path removes, every element outside HTML's namespace
    /// (with `<svg>` and `<math>` removed there is none) and every attribute that starts with
    /// "on".
    private static func readingScript(removed: [String]) throws -> String {
        let names = String(decoding: try JSONEncoder().encode(removed), as: UTF8.self)
        return """
        (() => {
          const removed = new Set(\(names));
          const found = [];
          const runOf = element => {
            const container = element.closest('[data-run]');
            return container ? Number(container.getAttribute('data-run')) : -1;
          };
          for (const element of document.querySelectorAll('*')) {
            if (element === document.documentElement || element === document.head || element === document.body) continue;
            if (element.hasAttribute('data-run')) continue;
            if (element.namespaceURI !== 'http://www.w3.org/1999/xhtml') {
              found.push({ run: runOf(element), what: 'foreign <' + element.localName + '>' });
              continue;
            }
            if (removed.has(element.localName)) found.push({ run: runOf(element), what: '<' + element.localName + '>' });
            for (const attribute of element.attributes) {
              if (attribute.name.toLowerCase().startsWith('on')) found.push({ run: runOf(element), what: attribute.name });
            }
          }
          return JSON.stringify({
            found,
            containers: document.querySelectorAll('[data-run]').length,
            text: document.body ? document.body.textContent : ''
          });
        })()
        """
    }

    /// The reader's web view is made as the app makes it: `<noscript>` stays in the reader's
    /// output because JavaScript is off there, where WebKit reads it as markup.
    private func makeWebView(for path: Path) -> WKWebView {
        let configuration: WKWebViewConfiguration
        switch path {
        case .bubble:
            configuration = WKWebViewConfiguration()
            configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        case .reader:
            configuration = FullInteractiveEmailWebView.makeConfiguration(cidHandler: CIDSchemeHandler(message: nil))
        }
        return WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 700), configuration: configuration)
    }

    private func read(_ document: String, path: Path, in webView: WKWebView) async throws -> Reading {
        let load = DocumentLoad()
        webView.navigationDelegate = load
        defer { webView.navigationDelegate = nil }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            load.continuation = continuation
            webView.loadHTMLString(document, baseURL: nil)
        }
        let answer = try await webView.evaluateJavaScript(try Self.readingScript(removed: path.removed)) as? String
        return try JSONDecoder().decode(Reading.self, from: Data(try XCTUnwrap(answer).utf8))
    }

    /// A body as the web view is given it: a document as it stands, anything else in a page.
    private static func page(_ sanitized: String) -> String {
        sanitized.lowercased().contains("<html") ? sanitized : "<!DOCTYPE html><html><head></head><body>" + sanitized + "</body></html>"
    }

    /// The shapes that carried an element past the sanitizer, and their neighbours: a
    /// `<style>` below `<math>` (in a cell of a table with no `<tbody>`, below
    /// `<annotation-xml>`, in capitals, with no end tags, and the shape that got through
    /// DOMPurify in 2020), an `</xmp>` or `</noembed>` written in an attribute's value, a
    /// comment or a style sheet inside that element, the same below `<svg>`, which was
    /// already removed, and inside `<noscript>`, which the reader keeps.
    ///
    /// Revert-check: "math" out of `dangerousTags` and `originalReaderActiveMarkupTags` (the
    /// web view holds `<meta>`, `<iframe>`, `<form>`, `<input>` and MathML's elements);
    /// "xmp" out of `dangerousTags` and `originalReaderEscapedTextTags`, and "noembed" out of
    /// both removed lists (it holds `<meta>` and `<iframe>`);
    /// `allowsContentJavaScript = true` in `FullInteractiveEmailWebView.makeConfiguration`
    /// (the reader's holds the `<noscript>` shape's `<meta>`).
    func testShapesWebKitReadsAnotherWay_holdNothingTheSanitizerRemoves() async throws {
        let refresh = #"<meta http-equiv="refresh" content="0;url=https://evil.example/r">"#
        let unquotedRefresh = "<meta http-equiv=refresh content=0;url=https://evil.example/r>"
        let shapes: [String] = [
            "<p>Kept</p><math><style>\(refresh)</style></math>",
            #"<p>Kept</p><math><style><div><iframe src="https://evil.example/f"></iframe><form action="https://evil.example/post"><input name="q"></form></div></style></math>"#,
            "<table><tr><td>Kept<math><style>\(refresh)</style></math></td></tr></table>",
            "<p>Kept</p><math><annotation-xml><style>\(refresh)</style></annotation-xml></math>",
            #"<P>Kept</P><MATH><STYLE><META HTTP-EQUIV="refresh" CONTENT="0;url=https://evil.example/r"></STYLE></MATH>"#,
            "<p>Kept</p><math><style>\(refresh)",
            #"<p>Kept</p><math><mtext><table><mglyph><style><!--</style><img title="--&gt;&lt;/mglyph&gt;&lt;img src=1 onerror=alert(1)&gt;">"#,
            "<p>Kept</p><svg><style>\(refresh)</style></svg>",
            "<p>Kept</p><xmp><p title=\"</xmp>\(unquotedRefresh)\">x</p></xmp>",
            "<p>Kept</p><xmp><!--</xmp>\(unquotedRefresh)--></xmp>",
            #"<p>Kept</p><xmp><style></xmp><iframe src="https://evil.example/f"></iframe></style></xmp>"#,
            "<p>Kept</p><noembed><p title=\"</noembed>\(unquotedRefresh)\">x</p></noembed>",
            "<table><tr><td>Kept<noembed><!--</noembed>\(unquotedRefresh)--></noembed></td></tr></table>",
            "<p>Kept</p><noscript><p title=\"</noscript>\(unquotedRefresh)\">x</p></noscript>"
        ]
        for path in Path.allCases {
            let webView = makeWebView(for: path)
            for shape in shapes {
                for html in [shape, "<html><head><title>t</title></head><body>" + shape + "</body></html>"] {
                    let sanitized = path.sanitize(html)
                    let reading = try await read(Self.page(sanitized), path: path, in: webView)
                    XCTAssertEqual(
                        reading.found.map(\.what), [],
                        "\(path.rawValue): the web view holds what was removed, in \(sanitized.debugDescription) from \(html.debugDescription)"
                    )
                    XCTAssertTrue(reading.text.contains("Kept"), "\(path.rawValue): \(sanitized.debugDescription) from \(html.debugDescription)")
                }
            }
        }
    }

    /// The same question of bodies nobody wrote by hand: markup put together at random from
    /// what the sanitizer removes, the elements one of the two parsers reads as text, MathML
    /// and SVG, comments, and end tags written inside attributes. Each batch is read in one
    /// page, every output in a container of its own, and an output of a batch that holds
    /// anything is read again alone, so one output's repair is never another's finding.
    ///
    /// Revert-check, of these 2,000 runs: 331 then hold something with "math" out of both
    /// removed lists, 55 with "xmp" and "noembed" out of every list, and 5 with
    /// `allowsContentJavaScript = true` in `FullInteractiveEmailWebView.makeConfiguration`.
    func testGeneratedBodies_readByWebKit_holdNothingTheSanitizerRemoves() async throws {
        let batchSize = 50
        var heldCount = 0
        var examples: [String] = []
        for path in Path.allCases {
            let webView = makeWebView(for: path)
            var generator = WebKitReadingMarkupGenerator(seed: 0x761)
            for _ in 0..<(1_000 / batchSize) {
                let bodies = (0..<batchSize).map { _ in generator.next() }
                let outputs = bodies.map(path.sanitize)
                let together = outputs.enumerated()
                    .map { "<div data-run=\"\($0.offset)\">" + $0.element + "</div>" }
                    .joined(separator: "\n")
                let batch = try await read(Self.page(together), path: path, in: webView)
                guard !batch.found.isEmpty || batch.containers != batchSize else { continue }
                for (body, output) in zip(bodies, outputs) {
                    let alone = try await read(Self.page(output), path: path, in: webView)
                    guard !alone.found.isEmpty else { continue }
                    heldCount += 1
                    if examples.count < 3 {
                        examples.append(
                            "\(path.rawValue): the web view holds \(alone.found.map(\.what)) in \(output.debugDescription) from \(body.debugDescription)"
                        )
                    }
                }
            }
        }
        XCTAssertEqual(heldCount, 0, examples.joined(separator: "\n"))
    }
}

/// Seeded markup for `testGeneratedBodies_readByWebKit_holdNothingTheSanitizerRemoves`: what
/// `SanitizerMarkupGenerator` leaves out on purpose, because SwiftSoup's second reading says
/// nothing of it. No `<html>`, `<head>` or `<body>`, so every output is a body's content, and
/// no `<plaintext>`, which reads the rest of any page as text.
private struct WebKitReadingMarkupGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    private static let pieces: [String] = [
        "<table>", "</table>", "<tr>", "</tr>", "<td>", "</td>", "<p>", "</p>", "<div>", "</div>", "<ul>", "<li>", "</ul>",
        "<b>", "</b>", "<i>", "</i>", "<a href=\"https://example.com/a\">", "</a>", "<font size=2>", "</font>", "<nobr>", "<br>",
        "<img src=\"a.png\">", "text ", "more words ", "x", " ", ">", "<", "\"", "'",
        "<script>alert(1)</script>", "<iframe src=\"https://evil.example/f\"></iframe>",
        "<meta http-equiv=\"refresh\" content=\"0;url=https://evil.example\">", "<link rel=\"stylesheet\" href=\"https://evil.example/s.css\">",
        "<input name=\"q\">", "<form action=\"https://evil.example/post\">", "</form>", "<button>", "</button>",
        "<embed src=\"m.swf\">", "<base href=\"https://evil.example/\">", "<label>", "</label>",
        "<select><option>one</option></select>", "<select>", "</select>", "<option>", "<textarea>", "</textarea>",
        "<b onclick=\"y()\">", "<img src=\"a.png\" onerror=\"y()\">", "<td onmouseover=\"y()\">",
        "<math>", "</math>", "<math>", "</math>", "<svg>", "</svg>", "<style>", "</style>", "<style>", "</style>",
        "<mtext>", "</mtext>", "<mi>", "</mi>", "<mglyph>", "<malignmark>", "<annotation-xml>", "</annotation-xml>",
        "<annotation-xml encoding=\"text/html\">", "<foreignObject>", "</foreignObject>", "<desc>", "</desc>",
        "<title>", "</title>", "<noscript>", "</noscript>", "<xmp>", "</xmp>", "<xmp>", "<noembed>", "</noembed>", "<noembed>",
        "<noframes>", "</noframes>", "<template>", "</template>", "<!--", "-->", "--!>", "<![CDATA[", "]]>",
        "<p title=\"</style><meta http-equiv=refresh content=0;url=https://evil.example/t>\">",
        "<p title=\"</noscript><iframe src=https://evil.example/n></iframe>\">",
        "<p title=\"--><iframe src=https://evil.example/c></iframe>\">",
        "<p title=\"</title><iframe src=https://evil.example/c></iframe>\">",
        "<p title=\"</xmp></textarea></noembed><iframe src=https://evil.example/c></iframe>\">",
        "<img title=\"--&gt;&lt;/mglyph&gt;&lt;img src=1 onerror=alert(1)&gt;\">"
    ]

    mutating func next() -> String {
        let length = 3 + Int(random() % 26)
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
