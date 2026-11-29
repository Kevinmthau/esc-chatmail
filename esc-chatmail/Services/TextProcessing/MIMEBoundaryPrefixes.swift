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
struct MIMEBoundaryPrefixes {
    private final class Node {
        var children: [Character: Node] = [:]
        var endsAPattern = false
    }

    private let root = Node()
    let isEmpty: Bool

    init(_ boundaries: Set<String>) {
        isEmpty = boundaries.isEmpty
        for boundary in boundaries {
            var node = root
            for character in "--\(boundary)" {
                if let next = node.children[character] {
                    node = next
                } else {
                    let next = Node()
                    node.children[character] = next
                    node = next
                }
            }
            node.endsAPattern = true
        }
    }

    /// Whether `line` starts with `--` and with `--` followed by one of the boundaries.
    func matches(_ line: String) -> Bool {
        guard !isEmpty, line.hasPrefix("--") else { return false }
        var node = root
        for character in line {
            guard let next = node.children[character] else { return false }
            node = next
            if node.endsAPattern { return true }
        }
        return false
    }
}
