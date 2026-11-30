import Foundation

/// The boundaries a raw message source declares (`RawEmailSourceSanitizer`), asked whether a
/// line is a boundary line of any of them: whether it starts with `--` and with `--` followed
/// by one of them, `line.hasPrefix("--") && boundaries.contains { line.hasPrefix("--\($0)") }`,
/// the loop it replaced, matched as that loop matched, by `Character`.
///
/// The loop asked every boundary of every line, and nothing bounds how many boundaries a source
/// declares: `extractKnownBoundaries` keeps every `boundary=` of the first 240 lines, which have
/// no length limit, so a source of one line of `boundary=b0 boundary=b1 …` over many short lines
/// was quadratic (100,000 characters took 4.75 s on the iOS 27.0 simulator, on the main thread
/// at a row's first mapping through `Message.isLikelyCalendarInvite`, and at sync ingest). Here
/// the patterns are a trie of their `Character`s, so a line costs at most its own length,
/// however many boundaries there are. The trie holds the whole pattern, `--` included, because
/// `"--" + boundary` is what the loop compared: a boundary that starts with a combining mark
/// joins the second dash's `Character`.
///
/// The nodes are stored flat, each one's edges as indexes into the edge arrays, the root at 0,
/// so nothing about the trie is recursive: not its build or its walk, and not its release, which
/// frees arrays. A boundary's length is the sender's (`extractKnownBoundaries` takes `[^\s;]+`
/// from lines of any length), and until 2026-11-29 each node was a class holding its children in
/// a dictionary, so one boundary of N characters was a chain of N nodes that Swift freed one
/// deinit inside the next: about 1,500 characters overflowed a 512 KB thread's stack, which sync
/// ingest runs on, at the free (measured on macOS 27.2 arm64, SIGBUS). That was a crash at every
/// sync that fetched the message again. Never give it node objects that hold nodes.
///
/// And it is a radix trie: an edge holds a run of `Character`s, a slice of the pattern it was
/// made from, so a boundary costs its own bytes and at most two nodes, never a node per
/// `Character`. The flat trie of one node and one dictionary per `Character` took about 160
/// bytes for each, 328 MB of peak memory for a 2,000,000-character boundary end to end, where
/// the loop had taken 27 MB (measured by the review on macOS 27.2). The slice is read
/// `Character` by `Character` against the line, by the indexes of the pattern it is cut from,
/// which segments as the whole pattern does, so the answers are the loop's.
struct MIMEBoundaryPrefixes {
    /// Each node's edges, by the first `Character` of their run.
    private var outgoing: [[Character: Int]] = [[:]]
    /// Whether the node at each index ends a pattern.
    private var endsAPattern: [Bool] = [false]
    /// Each edge's run of `Character`s: a slice of the pattern it was made from.
    private var runs: [Substring] = []
    /// The node each edge leads to.
    private var targets: [Int] = []
    let isEmpty: Bool

    /// How many nodes the trie has, for tests: at most two for each pattern, and the root.
    var nodeCount: Int { outgoing.count }

    init(_ boundaries: Set<String>) {
        isEmpty = boundaries.isEmpty
        for boundary in boundaries {
            insert("--\(boundary)")
        }
    }

    /// Whether `line` starts with `--` and with `--` followed by one of the boundaries.
    func matches(_ line: String) -> Bool {
        guard !isEmpty, line.hasPrefix("--") else { return false }
        var node = 0
        var position = line.startIndex
        while position < line.endIndex {
            guard let edge = outgoing[node][line[position]] else { return false }
            let run = runs[edge]
            var runPosition = run.startIndex
            while runPosition < run.endIndex {
                guard position < line.endIndex, line[position] == run[runPosition] else { return false }
                position = line.index(after: position)
                runPosition = run.index(after: runPosition)
            }
            node = targets[edge]
            if endsAPattern[node] { return true }
        }
        return false
    }

    private mutating func insert(_ pattern: String) {
        var node = 0
        var rest = pattern[...]
        while let first = rest.first {
            guard let edge = outgoing[node][first] else {
                // No edge starts here: the rest of the pattern is one new edge to a new node.
                let leaf = addNode()
                addEdge(from: node, run: rest, to: leaf)
                endsAPattern[leaf] = true
                return
            }
            let run = runs[edge]
            var runPosition = run.startIndex
            var restPosition = rest.startIndex
            while runPosition < run.endIndex, restPosition < rest.endIndex, run[runPosition] == rest[restPosition] {
                runPosition = run.index(after: runPosition)
                restPosition = rest.index(after: restPosition)
            }
            if runPosition < run.endIndex {
                // The pattern leaves this edge part way, or ends inside it: a node goes where it
                // does, and the edge's remainder runs on from that node to where it led.
                let middle = addNode()
                addEdge(from: middle, run: run[runPosition...], to: targets[edge])
                runs[edge] = run[..<runPosition]
                targets[edge] = middle
            }
            node = targets[edge]
            rest = rest[restPosition...]
        }
        endsAPattern[node] = true
    }

    private mutating func addNode() -> Int {
        outgoing.append([:])
        endsAPattern.append(false)
        return outgoing.count - 1
    }

    private mutating func addEdge(from node: Int, run: Substring, to target: Int) {
        runs.append(run)
        targets.append(target)
        outgoing[node][run[run.startIndex]] = runs.count - 1
    }
}
