import Foundation

/// What the source viewer shows: HTML, a raw RFC 822 message, JSON or plain text.
enum SourceLanguage: String, Sendable {
    case html
    case mime
    case json
    case plain
}

enum SourceTokenKind: Sendable, Equatable {
    case text
    case tag
    case attributeName
    case attributeValue
    case punctuation
    case comment
    case entity
    case headerName
    case boundary
    case string
    case number
    case keyword
}

struct SourceSegment: Equatable, Sendable {
    let text: String
    let kind: SourceTokenKind
}

/// One display line: a source line, or a further piece of one longer than
/// `SourceSyntaxHighlighter.maximumDisplayLineLength` (`number` nil, a continuation).
struct SourceLine: Identifiable, Equatable, Sendable {
    let id: Int
    let number: Int?
    let segments: [SourceSegment]

    var text: String { segments.map(\.text).joined() }
}

/// Splits source text into numbered, highlighted lines for `SourceCodeViewer`. It reads the
/// text and never interprets it: nothing is rendered, fetched or run. One forward pass over the
/// text, then one over its tokens, so a multi-megabyte newsletter stays linear. Carriage
/// returns are not shown (CRLF reads as one line break); every other character is.
enum SourceSyntaxHighlighter {
    /// Longer lines are broken into continuation lines, so one minified 300 KB line never
    /// becomes a single text view.
    static let maximumDisplayLineLength = 1_000

    static func lines(for text: String, language: SourceLanguage) -> [SourceLine] {
        let scalars = Array(text.unicodeScalars)
        let runs: [(kind: SourceTokenKind, range: Range<Int>)]
        switch language {
        case .html: runs = htmlRuns(scalars)
        case .mime: runs = mimeRuns(scalars)
        case .json: runs = jsonRuns(scalars)
        case .plain: runs = [(.text, 0..<scalars.count)]
        }
        return split(scalars, runs: runs)
    }

    // MARK: - Lines

    private static func split(
        _ scalars: [Unicode.Scalar],
        runs: [(kind: SourceTokenKind, range: Range<Int>)]
    ) -> [SourceLine] {
        var lines: [SourceLine] = []
        var segments: [SourceSegment] = []
        var length = 0
        var number = 1
        var isContinuation = false

        func append(_ kind: SourceTokenKind, _ range: Range<Int>) {
            guard !range.isEmpty else { return }
            var view = String.UnicodeScalarView()
            for scalar in scalars[range] where scalar != "\r" { view.append(scalar) }
            guard !view.isEmpty else { return }
            length += view.count
            if let last = segments.last, last.kind == kind {
                segments[segments.count - 1] = SourceSegment(text: last.text + String(view), kind: kind)
            } else {
                segments.append(SourceSegment(text: String(view), kind: kind))
            }
        }
        func emit() {
            lines.append(SourceLine(id: lines.count, number: isContinuation ? nil : number, segments: segments))
            segments = []
            length = 0
        }

        for run in runs {
            var start = run.range.lowerBound
            var index = start
            while index < run.range.upperBound {
                if scalars[index] == "\n" {
                    append(run.kind, start..<index)
                    emit()
                    number += 1
                    isContinuation = false
                    start = index + 1
                } else if length + (index - start) >= maximumDisplayLineLength {
                    append(run.kind, start..<index)
                    emit()
                    isContinuation = true
                    start = index
                }
                index += 1
            }
            append(run.kind, start..<run.range.upperBound)
        }
        emit()
        return lines
    }

    // MARK: - HTML

    private static func htmlRuns(_ s: [Unicode.Scalar]) -> [(kind: SourceTokenKind, range: Range<Int>)] {
        var runs: [(kind: SourceTokenKind, range: Range<Int>)] = []
        var textStart = 0
        var index = 0
        func flushText(to end: Int) {
            if end > textStart { runs.append((.text, textStart..<end)) }
        }
        while index < s.count {
            if s[index] == "<" {
                if starts(s, at: index, with: "<!--") {
                    flushText(to: index)
                    let end = find(s, "-->", from: index + 4).map { $0 + 3 } ?? s.count
                    runs.append((.comment, index..<end))
                    index = end
                    textStart = end
                    continue
                }
                if index + 1 < s.count, isTagStart(s[index + 1]) {
                    flushText(to: index)
                    index = scanTag(s, from: index, into: &runs)
                    textStart = index
                    continue
                }
            }
            if s[index] == "&", let end = entityEnd(s, from: index) {
                flushText(to: index)
                runs.append((.entity, index..<end))
                index = end
                textStart = end
                continue
            }
            index += 1
        }
        flushText(to: s.count)
        return runs
    }

    /// One tag from its `<`: returns the index after its `>` (or the end).
    private static func scanTag(
        _ s: [Unicode.Scalar],
        from start: Int,
        into runs: inout [(kind: SourceTokenKind, range: Range<Int>)]
    ) -> Int {
        var index = start + 1
        if index < s.count, s[index] == "/" || s[index] == "!" || s[index] == "?" { index += 1 }
        while index < s.count, !isNameTerminator(s[index]) { index += 1 }
        runs.append((.tag, start..<index))
        while index < s.count {
            let scalar = s[index]
            if scalar == ">" {
                runs.append((.tag, index..<(index + 1)))
                return index + 1
            }
            if scalar == "/" && index + 1 < s.count && s[index + 1] == ">" {
                runs.append((.tag, index..<(index + 2)))
                return index + 2
            }
            if isWhitespace(scalar) || scalar == "/" {
                runs.append((.text, index..<(index + 1)))
                index += 1
                continue
            }
            if scalar == "=" {
                runs.append((.punctuation, index..<(index + 1)))
                index += 1
                while index < s.count, isWhitespace(s[index]) {
                    runs.append((.text, index..<(index + 1)))
                    index += 1
                }
                guard index < s.count else { break }
                let valueStart = index
                if s[index] == "\"" || s[index] == "'" {
                    let quote = s[index]
                    index += 1
                    while index < s.count, s[index] != quote { index += 1 }
                    index = min(index + 1, s.count)
                } else {
                    while index < s.count, !isWhitespace(s[index]), s[index] != ">" { index += 1 }
                }
                runs.append((.attributeValue, valueStart..<index))
                continue
            }
            let nameStart = index
            while index < s.count, !isNameTerminator(s[index]), s[index] != "=" { index += 1 }
            if index == nameStart { index += 1 }
            runs.append((.attributeName, nameStart..<index))
        }
        return s.count
    }

    // MARK: - MIME

    /// Header field names (`Name:` at a line's start), boundary lines (`--…`), the rest text.
    private static func mimeRuns(_ s: [Unicode.Scalar]) -> [(kind: SourceTokenKind, range: Range<Int>)] {
        var runs: [(kind: SourceTokenKind, range: Range<Int>)] = []
        var lineStart = 0
        while lineStart < s.count {
            var lineEnd = lineStart
            while lineEnd < s.count, s[lineEnd] != "\n" { lineEnd += 1 }
            let next = lineEnd < s.count ? lineEnd + 1 : lineEnd
            if starts(s, at: lineStart, with: "--"), lineEnd - lineStart > 2 {
                runs.append((.boundary, lineStart..<next))
            } else if let colon = headerColon(s, lineStart, lineEnd) {
                runs.append((.headerName, lineStart..<(colon + 1)))
                runs.append((.text, (colon + 1)..<next))
            } else {
                runs.append((.text, lineStart..<next))
            }
            lineStart = next
        }
        return runs
    }

    private static func headerColon(_ s: [Unicode.Scalar], _ start: Int, _ end: Int) -> Int? {
        var index = start
        while index < end, index - start < 78 {
            let value = s[index].value
            if s[index] == ":" { return index > start ? index : nil }
            if value <= 32 || value >= 127 { return nil }
            index += 1
        }
        return nil
    }

    // MARK: - JSON

    private static func jsonRuns(_ s: [Unicode.Scalar]) -> [(kind: SourceTokenKind, range: Range<Int>)] {
        var runs: [(kind: SourceTokenKind, range: Range<Int>)] = []
        var index = 0
        while index < s.count {
            let scalar = s[index]
            if scalar == "\"" {
                let start = index
                index += 1
                while index < s.count, s[index] != "\"" {
                    if s[index] == "\\" { index += 1 }
                    index += 1
                }
                index = min(index + 1, s.count)
                var lookahead = index
                while lookahead < s.count, isWhitespace(s[lookahead]) { lookahead += 1 }
                let isKey = lookahead < s.count && s[lookahead] == ":"
                runs.append((isKey ? .attributeName : .string, start..<index))
            } else if scalar == "-" || (48...57).contains(scalar.value) {
                let start = index
                index += 1
                while index < s.count, "0123456789.eE+-".unicodeScalars.contains(s[index]) { index += 1 }
                runs.append((.number, start..<index))
            } else if starts(s, at: index, with: "true") || starts(s, at: index, with: "null") {
                runs.append((.keyword, index..<(index + 4)))
                index += 4
            } else if starts(s, at: index, with: "false") {
                runs.append((.keyword, index..<(index + 5)))
                index += 5
            } else if "{}[]:,".unicodeScalars.contains(scalar) {
                runs.append((.punctuation, index..<(index + 1)))
                index += 1
            } else {
                runs.append((.text, index..<(index + 1)))
                index += 1
            }
        }
        return runs
    }

    // MARK: - Helpers

    private static func isWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r"
    }

    private static func isNameTerminator(_ scalar: Unicode.Scalar) -> Bool {
        isWhitespace(scalar) || scalar == ">" || scalar == "/"
    }

    private static func isTagStart(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "/" || scalar == "!" || scalar == "?" || scalar.properties.isAlphabetic
    }

    private static func entityEnd(_ s: [Unicode.Scalar], from start: Int) -> Int? {
        var index = start + 1
        while index < s.count, index - start <= 32 {
            if s[index] == ";" { return index > start + 1 ? index + 1 : nil }
            guard s[index] == "#" || (s[index].isASCII && (s[index].properties.isAlphabetic
                    || (48...57).contains(s[index].value))) else { return nil }
            index += 1
        }
        return nil
    }

    private static func starts(_ s: [Unicode.Scalar], at index: Int, with literal: String) -> Bool {
        var offset = index
        for scalar in literal.unicodeScalars {
            guard offset < s.count, s[offset] == scalar else { return false }
            offset += 1
        }
        return true
    }

    private static func find(_ s: [Unicode.Scalar], _ literal: String, from start: Int) -> Int? {
        var index = start
        while index < s.count {
            if starts(s, at: index, with: literal) { return index }
            index += 1
        }
        return nil
    }
}
