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
/// The nodes are stored flat, each one's children as indexes into `children`, the root at 0, so
/// nothing about the trie is recursive: not its build or its walk, and not its release, which
/// frees an array of dictionaries of `Character` and `Int`. A boundary's length is the sender's
/// (`extractKnownBoundaries` takes `[^\s;]+` from lines of any length), and until 2026-11-29
/// each node was a class holding its children in a dictionary, so one boundary of N characters
/// was a chain of N nodes that Swift freed one deinit inside the next: about 1,500 characters
/// overflowed a 512 KB thread's stack, which sync ingest runs on, at the free (measured on macOS
/// 27.2 arm64, SIGBUS). That was a crash at every sync that fetched the message again. Never
/// give it node objects that hold nodes.
struct MIMEBoundaryPrefixes {
    /// Each node's children, by the index of the node they lead to.
    private var children: [[Character: Int]] = [[:]]
    /// Whether the node at each index ends a pattern.
    private var endsAPattern: [Bool] = [false]
    let isEmpty: Bool

    init(_ boundaries: Set<String>) {
        isEmpty = boundaries.isEmpty
        for boundary in boundaries {
            var node = 0
            for character in "--\(boundary)" {
                if let next = children[node][character] {
                    node = next
                } else {
                    let next = children.count
                    children.append([:])
                    endsAPattern.append(false)
                    children[node][character] = next
                    node = next
                }
            }
            endsAPattern[node] = true
        }
    }

    /// Whether `line` starts with `--` and with `--` followed by one of the boundaries.
    func matches(_ line: String) -> Bool {
        guard !isEmpty, line.hasPrefix("--") else { return false }
        var node = 0
        for character in line {
            guard let next = children[node][character] else { return false }
            node = next
            if endsAPattern[node] { return true }
        }
        return false
    }
}
