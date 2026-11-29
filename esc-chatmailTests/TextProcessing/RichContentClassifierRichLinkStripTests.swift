import XCTest
@testable import esc_chatmail

/// `RichContentClassifier.stripAppleRichLinkPreviews` is one pass over the original text
/// (architecture review 2026-11, content-pipeline-cpu#1's residual). Its old loop is kept here
/// (`LegacyRichLinkStrip`) and must give the same answer on every document whose rich-link
/// blocks are as Apple Mail writes them; on malformed input the two may differ, which is why
/// `CacheVersioning.richContentVerdictEpoch` was bumped to 5.
final class RichContentClassifierRichLinkStripTests: XCTestCase {
    private static let substantialText = String(repeating: "Personal message text. ", count: 30)

    /// The block `ChatBubbleTextProcessorTests` routes as personal mail: nested divs, a table, an
    /// image and a button link inside `<div class="apple-rich-link" role="link">`.
    private static let appleMailBlock = """
    <div class="apple-rich-link" role="link">
        <div>outer</div>
        <div>
            <div>nested</div>
            <table>
                <tr><td><img src="cid:IMG1"></td></tr>
            </table>
            <a href="https://example.com" role="button">Preview</a>
        </div>
    </div>
    """

    // MARK: - Same answer on Apple Mail's blocks

    func testStrip_appleMailBlocks_answerAsTheOldLoopDid() {
        let documents = [
            "<html><body><div>\(Self.substantialText)</div>\(Self.appleMailBlock)<div>after</div></body></html>",
            "<html><body>\(Self.appleMailBlock)\(Self.appleMailBlock)<p>between</p>\(Self.appleMailBlock)</body></html>",
            "<div class=\"wrapper\"><div>a</div>\(Self.appleMailBlock)<div>b</div></div>",
            "<html><body><DIV CLASS=\"Apple-Rich-Link\" draggable=\"true\">x</DIV>tail</body></html>",
            "<html><body>no preview at all</body></html>",
        ]
        for html in documents {
            XCTAssertEqual(
                RichContentClassifier.stripAppleRichLinkPreviews(from: html),
                LegacyRichLinkStrip.strip(html),
                html
            )
        }
        XCTAssertEqual(
            RichContentClassifier.stripAppleRichLinkPreviews(
                from: "<div>a</div>\(Self.appleMailBlock)<div>b</div>"
            ),
            "<div>a</div><div>b</div>"
        )
    }

    /// Generated documents of text, plain blocks, wrappers and rich-link blocks as Apple Mail
    /// writes them (the marker in the block's own `<div` tag, the block well formed).
    func testStrip_generatedAppleMailShapedDocuments_answerAsTheOldLoopDid() {
        var generator = RichLinkDocumentGenerator(seed: 0xA991E)
        var stripped = 0
        for _ in 0..<4_000 {
            let html = generator.next()
            let answer = RichContentClassifier.stripAppleRichLinkPreviews(from: html)
            if answer != html { stripped += 1 }
            XCTAssertEqual(answer, LegacyRichLinkStrip.strip(html), html)
        }
        XCTAssertGreaterThan(stripped, 1_000, "Precondition: most documents hold a block")
    }

    // MARK: - Malformed input

    /// The marker in plain text after a run of `<div>` blocks, inside a wrapper of the whole
    /// email: the old loop took the nearest `<div` (which closed before the marker), searched
    /// again, and went on until every block before the marker was gone, the wrapper included.
    /// No block holds this marker, so nothing is removed.
    ///
    /// Revert-check: removing the block whatever its end (dropping the `blockEnd >
    /// marker.lowerBound` branch's alternative in `stripAppleRichLinkPreviews`) fails this.
    func testStrip_markerInPlainTextAfterBlocks_removesNothing() {
        let html = "<div class=\"wrapper\"><div>first</div><div>second</div><p>See apple-rich-link docs.</p></div>"

        XCTAssertEqual(RichContentClassifier.stripAppleRichLinkPreviews(from: html), html)
        XCTAssertNotEqual(LegacyRichLinkStrip.strip(html), html, "The old loop removed blocks here")
    }

    /// A marker before any `<div` ends the pass, as the old loop's did.
    func testStrip_markerBeforeAnyDiv_endsThePass() {
        let html = "apple-rich-link mentioned first. \(Self.appleMailBlock)"
        XCTAssertEqual(RichContentClassifier.stripAppleRichLinkPreviews(from: html), html)
        XCTAssertEqual(LegacyRichLinkStrip.strip(html), html)
    }

    // MARK: - Cost

    /// Many rich-link blocks, and many plain blocks before a marker in text: the old loop moved
    /// the rest of the string at every removal, and rescanned the text before the marker at
    /// every one. Each input is timed at n and 4n, and the larger may take at most 8 times as
    /// long: about 4 for one pass, about 16 for the old loop. Each timing repeats the call until
    /// 20 ms have passed and divides, so the pass is timed above the clock's noise.
    ///
    /// Revert-check: answering through the old loop (`LegacyRichLinkStrip.strip`'s body) in
    /// `stripAppleRichLinkPreviews` fails this on the plain blocks (a ratio of about 12). HONEST
    /// SCOPE: on rich-link blocks alone the old loop's copies are cheap at these sizes and its
    /// ratio stays under 8; its cost there showed at 12,000 blocks and 816 KB (6.5 s), too slow
    /// to time here.
    func testStrip_craftedInput_isLinear() {
        let shapes: [(String, (Int) -> String)] = [
            ("blocks", { count in String(repeating: "<div class=\"apple-rich-link\">x</div>", count: count) }),
            ("plain blocks before a marker", { count in
                "<div>" + String(repeating: "<div>x</div>", count: count) + "apple-rich-link</div>"
            }),
        ]
        for (name, input) in shapes {
            let small = input(1_000)
            let large = input(4_000)
            let smallSeconds = Self.fastestSecondsPerCall { _ = RichContentClassifier.stripAppleRichLinkPreviews(from: small) }
            let largeSeconds = Self.fastestSecondsPerCall { _ = RichContentClassifier.stripAppleRichLinkPreviews(from: large) }
            print("stripAppleRichLinkPreviews \(name) n: \(smallSeconds) s, 4n: \(largeSeconds) s")
            XCTAssertLessThan(largeSeconds / smallSeconds, 8, name)
        }
    }

    /// The fastest of three timings of `body`, each the time per call of as many calls as fill
    /// 20 ms, on the monotonic clock.
    private static func fastestSecondsPerCall(_ body: () -> Void) -> TimeInterval {
        var fastest = TimeInterval.infinity
        for _ in 0..<3 {
            let start = ProcessInfo.processInfo.systemUptime
            var calls = 0
            var elapsed: TimeInterval = 0
            repeat {
                body()
                calls += 1
                elapsed = ProcessInfo.processInfo.systemUptime - start
            } while elapsed < 0.02
            fastest = min(fastest, elapsed / Double(calls))
        }
        return fastest
    }
}

/// `RichContentClassifier.stripAppleRichLinkPreviews` as it was until 2026-11-28, kept to
/// compare the one pass with.
private enum LegacyRichLinkStrip {
    static func strip(_ html: String) -> String {
        var result = html
        var searchStart = result.startIndex

        // Remove every `<div ... class="apple-rich-link" ...>...</div>` block
        // (including nested divs). Each scan resumes from the removal point —
        // restarting from index 0 made k blocks cost k full passes over the
        // document (quadratic on crafted input). No REAL block's marker can
        // remain before the resume point (its enclosing div starts at or
        // before it and was just removed); the one thing not re-scanned is a
        // marker string fabricated by the removal joining surrounding text —
        // deliberately left alone, since it is inert text for this analysis
        // and the old restart-from-zero behavior would have deleted an
        // unrelated legitimate block for it.
        while searchStart < result.endIndex,
              let markerRange = result.range(
                of: "apple-rich-link",
                options: .caseInsensitive,
                range: searchStart..<result.endIndex
              ) {
            // Find the opening `<div` tag that contains the marker (class attribute is inside the tag).
            guard let divStart = result[..<markerRange.lowerBound]
                .range(of: "<div", options: [.caseInsensitive, .backwards])?
                .lowerBound else {
                break
            }
            guard let endIndex = findMatchingClosingDiv(in: result, from: divStart) else {
                break
            }
            // String indices are invalidated by mutation; carry the resume
            // point across the removal as an offset.
            let resumeOffset = result.distance(from: result.startIndex, to: divStart)
            result.removeSubrange(divStart..<endIndex)
            searchStart = result.index(result.startIndex, offsetBy: resumeOffset)
        }

        return result
    }

    /// Finds the end index (exclusive) of the closing `</div>` that matches the opening `<div` at `start`.
    /// Uses a lightweight depth counter so nested `<div>` elements inside the block are handled correctly.
    ///
    /// Each search's hit is kept while it is still ahead of the walk: the
    /// close tag found from the first `<div` is the one found from every `<div`
    /// before it, and searching for it again from each (thousands of `<div`
    /// in one attribute value ahead of one `</div`) was quadratic, 16 s at
    /// 40 KB on every received message's pre-run.
    private static func findMatchingClosingDiv(in html: String, from start: String.Index) -> String.Index? {
        var depth = 0
        var searchIndex = start
        var knownOpen: Range<String.Index>??
        var knownClose: Range<String.Index>??

        func next(_ needle: String, known: inout Range<String.Index>??) -> Range<String.Index>? {
            if let found = known, found.map({ $0.lowerBound >= searchIndex }) ?? true {
                return found
            }
            let found = html.range(of: needle, options: .caseInsensitive, range: searchIndex..<html.endIndex)
            known = .some(found)
            return found
        }

        while searchIndex < html.endIndex {
            let nextOpen = next("<div", known: &knownOpen)
            let nextClose = next("</div", known: &knownClose)

            switch (nextOpen, nextClose) {
            case let (open?, close?):
                if open.lowerBound < close.lowerBound {
                    depth += 1
                    searchIndex = open.upperBound
                } else {
                    depth -= 1
                    guard let closeTagEnd = html[close.lowerBound...].firstIndex(of: ">") else { return nil }
                    let afterClose = html.index(after: closeTagEnd)
                    searchIndex = afterClose
                    if depth == 0 {
                        return afterClose
                    }
                }
            case let (open?, nil):
                depth += 1
                searchIndex = open.upperBound
            case let (nil, close?):
                depth -= 1
                guard let closeTagEnd = html[close.lowerBound...].firstIndex(of: ">") else { return nil }
                let afterClose = html.index(after: closeTagEnd)
                searchIndex = afterClose
                if depth == 0 {
                    return afterClose
                }
            case (nil, nil):
                return nil
            }
        }

        return nil
    }

}

/// Documents of text, plain blocks, wrappers and rich-link blocks shaped as Apple Mail writes
/// them.
private struct RichLinkDocumentGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    private static let leaves = [
        "text ", "<p>para</p>", "<div>plain</div>", "<div><div>nested</div></div>", "<br>", "<table><tr><td>t</td></tr></table>",
        "<a href=\"https://example.com\" role=\"button\">link</a>", "<img src=\"cid:IMG\">", "&nbsp;", "\u{1F600}",
    ]

    mutating func next() -> String {
        "<html><body>" + content(depth: 0) + "</body></html>"
    }

    private mutating func content(depth: Int) -> String {
        var text = ""
        for _ in 0..<Int(random() % 6) {
            switch random() % 10 {
            case 0, 1, 2:
                text += richLinkBlock(depth: depth)
            case 3 where depth < 3:
                text += "<div class=\"wrapper\">" + content(depth: depth + 1) + "</div>"
            default:
                text += Self.leaves[Int(random() % UInt64(Self.leaves.count))]
            }
        }
        return text
    }

    private mutating func richLinkBlock(depth: Int) -> String {
        let markers = ["apple-rich-link", "Apple-Rich-Link", "APPLE-RICH-LINK"]
        let marker = markers[Int(random() % UInt64(markers.count))]
        var inner = ""
        for _ in 0..<Int(random() % 4) {
            inner += Self.leaves[Int(random() % UInt64(Self.leaves.count))]
            if depth < 2, random() % 4 == 0 {
                inner += "<div>" + Self.leaves[Int(random() % UInt64(Self.leaves.count))] + "</div>"
            }
        }
        return "<div class=\"\(marker)\" role=\"link\" draggable=\"true\">" + inner + "</div>"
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
