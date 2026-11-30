import XCTest
@testable import esc_chatmail

/// `MIMEBoundaryPrefixes`, which `RawEmailSourceSanitizer` asks whether a line is a boundary
/// line of any boundary its source declares, in place of a loop over them for every line, which
/// was quadratic in a source that declares many. It must answer as that loop did: the loop is
/// kept here and compared with the trie over generated lines and boundaries, and then the source
/// shape that was quadratic is timed.
final class MIMEBoundaryPrefixesTests: XCTestCase {
    /// The loop the trie replaced (`RawEmailSourceSanitizer.isAnyBoundaryLine` before it).
    private static func loopMatches(_ line: String, _ boundaries: Set<String>) -> Bool {
        guard line.hasPrefix("--") else { return false }
        return boundaries.contains { line.hasPrefix("--\($0)") }
    }

    /// Over 40,000 generated lines and boundary sets, combining marks, joiners and dashes among
    /// them, the trie answers as the loop does, and enough lines match for that to mean something.
    ///
    /// Revert-check, one at a time, in `MIMEBoundaryPrefixes.matches`: the `line.hasPrefix("--")`
    /// guard (a boundary that starts with a combining mark joins the second dash, and the loop
    /// refused that line), and the `endsAPattern` check inside the walk moved after it (a line
    /// that runs on past a boundary is missed).
    ///
    /// HONEST SCOPE: building the patterns from the boundary alone and walking the line from its
    /// third `Character` is an equivalent mutant: wherever the two spellings differ, the guard
    /// has refused the line already.
    func testMatches_answersAsTheLoop_overGeneratedLinesAndBoundaries() {
        var generator = BoundaryTextGenerator(seed: 0xB0DA)
        var matched = 0
        for _ in 0..<40_000 {
            let boundaries = Set((0..<Int(generator.random() % 4)).map { _ in generator.boundary() })
            let line = generator.line(using: boundaries)
            let expected = Self.loopMatches(line, boundaries)
            if expected { matched += 1 }
            XCTAssertEqual(
                MIMEBoundaryPrefixes(boundaries).matches(line),
                expected,
                "\(line.debugDescription) against \(boundaries.sorted().debugDescription)"
            )
        }
        XCTAssertGreaterThan(matched, 2_000)
    }

    /// A source declaring a boundary on each of thousands of `boundary=` in one header line,
    /// over many short lines, the shape that made the loop quadratic (100,000 characters took
    /// 4.75 s on the iOS 27.0 simulator), is read in well under the bound.
    ///
    /// Revert-check: `RawEmailSourceSanitizer.isAnyBoundaryLine` looping over every declared
    /// boundary again (the test takes far longer and fails its bound).
    ///
    /// HONEST SCOPE: the bound is a time, 10 s, for a loaded runner.
    func testExtractDisplayText_aSourceDeclaringManyBoundaries_isReadInLinearTime() {
        let declarations = (0..<15_000).map { "boundary=b\($0)" }.joined(separator: " ")
        let text = "X: y\nnote content-type: multipart/mixed; " + declarations + "\n"
            + String(repeating: "a\n", count: 100_000)
        let clock = ContinuousClock()

        var output = ""
        let elapsed = clock.measure { output = RawEmailSourceSanitizer.extractDisplayText(from: text) }

        XCTAssertFalse(output.isEmpty)
        XCTAssertLessThan(elapsed, .seconds(10))
    }

    // MARK: - Size

    /// A radix trie: a boundary is a run of its own bytes, so the trie has at most two nodes for
    /// each pattern, and the root, however long the boundaries are.
    ///
    /// Revert-check: an edge of one `Character` for each `Character` again (the new-leaf branch
    /// of `MIMEBoundaryPrefixes.insert` adding `rest.prefix(1)` and walking on), the flat trie of
    /// e51ab82d's shape, whose 100,000-character boundary has 100,003 nodes. It still answers as
    /// the loop does, so only this test fails.
    func testTrie_hasAtMostTwoNodesForEachBoundary_andTheRoot() {
        XCTAssertEqual(MIMEBoundaryPrefixes([String(repeating: "x", count: 100_000)]).nodeCount, 2)
        var generator = BoundaryTextGenerator(seed: 0x5EED)
        for _ in 0..<2_000 {
            let boundaries = Set((0..<Int(generator.random() % 6)).map { _ in generator.boundary() })
            XCTAssertLessThanOrEqual(
                MIMEBoundaryPrefixes(boundaries).nodeCount,
                2 * boundaries.count + 1,
                boundaries.sorted().debugDescription
            )
        }
    }

    // MARK: - Depth

    /// A boundary's length is the sender's, and sync ingest runs on 512 KB threads: the trie of a
    /// 100,000-character boundary is built, walked and freed on one.
    ///
    /// Revert-check: the trie stored as a chain of class nodes, each holding its children in a
    /// `[Character: Node]` (19bdd7cb). Its release recursed one deinit per character and
    /// overflowed this thread's stack at about 1,500 characters (SIGBUS). Run that revert only as
    /// a command-line build, never in the test host, which it would crash.
    func testTrie_ofABoundaryOf100000Characters_isBuiltMatchedAndFreedOnA512KBThread() {
        let boundary = String(repeating: "x", count: 100_000)
        let matched = ThreadResult<Bool>()

        runOnA512KBThread {
            var prefixes: MIMEBoundaryPrefixes? = MIMEBoundaryPrefixes([boundary])
            let didMatch = prefixes?.matches("--" + boundary) ?? false
            // The release, on this thread.
            prefixes = nil
            matched.set(didMatch)
        }

        XCTAssertEqual(matched.value, true)
    }

    /// The same boundary declared by a source, read by the sanitizer on a 512 KB thread, as sync
    /// ingest reads it.
    ///
    /// Revert-check: as above; the command-line build crashed the same way.
    func testExtractDisplayText_aBoundaryOf100000Characters_isReadOnA512KBThread() {
        let source = "Content-Type: multipart/mixed; boundary=" + String(repeating: "x", count: 100_000)
            + "\n\nhello\n"
        let text = ThreadResult<String>()

        runOnA512KBThread {
            text.set(RawEmailSourceSanitizer.extractDisplayText(from: source))
        }

        XCTAssertNotNil(text.value)
    }

    /// Runs `body` on a thread with the 512 KB stack a sync task's thread has, and waits for it.
    private func runOnA512KBThread(_ body: @escaping @Sendable () -> Void) {
        let finished = expectation(description: "the 512 KB thread finished")
        let thread = Thread {
            body()
            finished.fulfill()
        }
        thread.stackSize = 512 * 1024
        thread.start()
        wait(for: [finished], timeout: 120)
    }
}

/// A value set on another thread and read once it has finished. Lock-guarded.
private final class ThreadResult<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value?

    var value: Value? { lock.withLock { stored } }

    func set(_ value: Value) {
        lock.withLock { stored = value }
    }
}

/// Lines and boundaries of the rule's pieces in random order, seeded so a failure reproduces.
private struct BoundaryTextGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    private static let pieces: [String] = [
        "-", "--", "b", "b0", "b1", "x", "ab", "12", "=", "_", ".", "/", " ", "\u{301}", "e\u{301}", "é",
        "\u{200D}", "😀", "K", "\u{212A}", "ß", "ss",
        // Single regional indicators, which pair by their count from the left: a run cut between
        // two of them must read on as the whole pattern does.
        "\u{1F1FA}", "\u{1F1F8}",
    ]

    mutating func boundary() -> String {
        var text = ""
        for _ in 0..<(1 + Int(random() % 4)) {
            text += pick(Self.pieces)
        }
        return text
    }

    /// A line that often starts with `--` and one of `boundaries`, then anything.
    mutating func line(using boundaries: Set<String>) -> String {
        var text = ""
        switch random() % 4 {
        case 0, 1:
            let sorted = boundaries.sorted()
            text = "--" + (sorted.isEmpty ? "" : sorted[Int(random() % UInt64(sorted.count))])
        case 2:
            text = "--"
        default:
            break
        }
        for _ in 0..<Int(random() % 4) {
            text += pick(Self.pieces)
        }
        return text
    }

    private mutating func pick(_ choices: [String]) -> String {
        choices[Int(random() % UInt64(choices.count))]
    }

    mutating func next() -> UInt64 {
        random()
    }

    /// SplitMix64.
    mutating func random() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
