import CryptoKit
import Foundation

/// Measurements of one HTML document that show what a pipeline stage changed: element counts,
/// remote and inline references. One forward pass per question; nothing is parsed or rendered.
struct HTMLDebugMetrics: Equatable, Sendable {
    static let countedElements = [
        "img", "style", "script", "link", "table", "iframe", "form", "svg", "video", "picture",
        "base", "meta", "blockquote", "a", "font", "center"
    ]

    let characterCount: Int
    let elementCounts: [String: Int]
    let httpsReferences: Int
    let httpReferences: Int
    let dataURIs: Int
    let contentIDReferences: Set<String>

    init(_ html: String) {
        let lowered = Array(html.lowercased().utf8)
        characterCount = html.count
        var counts: [String: Int] = [:]
        for name in Self.countedElements {
            counts[name] = Self.countElement(name, in: lowered)
        }
        elementCounts = counts
        httpsReferences = Self.countOccurrences(of: "https://", in: lowered)
        httpReferences = Self.countOccurrences(of: "http://", in: lowered)
        dataURIs = Self.countOccurrences(of: "data:", in: lowered)
        contentIDReferences = Self.contentIDReferences(in: lowered)
    }

    var jsonObject: [String: Any] {
        [
            "characters": characterCount,
            "elements": elementCounts,
            "httpsReferences": httpsReferences,
            "httpReferences": httpReferences,
            "dataURIs": dataURIs,
            "cidReferences": contentIDReferences.sorted()
        ]
    }

    /// `<name` followed by a character that ends a tag name.
    private static func countElement(_ name: String, in bytes: [UInt8]) -> Int {
        let needle = Array(("<" + name).utf8)
        var count = 0
        var index = 0
        while index + needle.count <= bytes.count {
            if bytes[index] == needle[0], Self.matches(bytes, needle, at: index) {
                let after = index + needle.count
                if after == bytes.count || [32, 9, 10, 13, 47, 62].contains(bytes[after]) { count += 1 }
                index = after
            } else {
                index += 1
            }
        }
        return count
    }

    private static func countOccurrences(of literal: String, in bytes: [UInt8]) -> Int {
        let needle = Array(literal.utf8)
        var count = 0
        var index = 0
        while index + needle.count <= bytes.count {
            if bytes[index] == needle[0], matches(bytes, needle, at: index) {
                count += 1
                index += needle.count
            } else {
                index += 1
            }
        }
        return count
    }

    /// `cid:` references, read to the first quote, bracket, parenthesis, whitespace or `&` (an
    /// escaped quote such as `&quot;` ends one too).
    static func contentIDReferences(in bytes: [UInt8]) -> Set<String> {
        let needle = Array("cid:".utf8)
        var references = Set<String>()
        var index = 0
        while index + needle.count <= bytes.count {
            guard bytes[index] == needle[0], matches(bytes, needle, at: index) else { index += 1; continue }
            // `cid:` inside a word (`lucid:`, `.placid:hover`) is no reference.
            if index > 0, isWordByte(bytes[index - 1]) { index += needle.count; continue }
            var end = index + needle.count
            while end < bytes.count, ![34, 39, 41, 62, 60, 32, 9, 10, 13, 38].contains(bytes[end]) { end += 1 }
            let value = String(decoding: bytes[(index + needle.count)..<end], as: UTF8.self)
            let cleaned = (value.removingPercentEncoding ?? value)
                .trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
            if !cleaned.isEmpty { references.insert(cleaned) }
            index = end
        }
        return references
    }

    private static func isWordByte(_ byte: UInt8) -> Bool {
        (97...122).contains(byte) || (48...57).contains(byte) || byte == 95 || byte == 45 || byte >= 0x80
    }

    private static func matches(_ bytes: [UInt8], _ needle: [UInt8], at index: Int) -> Bool {
        for offset in 0..<needle.count where bytes[index + offset] != needle[offset] { return false }
        return true
    }
}

/// Where two versions of a document first differ, to point straight at the divergence.
struct TextDivergence: Equatable, Sendable {
    /// Whether the two are equal once CRLF and lone CR are read as LF (transport changes).
    let equalAfterLineEndingNormalization: Bool
    /// The first differing position, counted in Unicode scalars after that normalization, its
    /// line (1-based), and a short excerpt of each side from just before it.
    let firstDifferenceOffset: Int?
    let firstDifferenceLine: Int?
    let leftExcerpt: String?
    let rightExcerpt: String?

    static let excerptRadius = 80

    init(_ left: String, _ right: String) {
        let lhs = Array(Self.normalizingLineEndings(left).unicodeScalars)
        let rhs = Array(Self.normalizingLineEndings(right).unicodeScalars)
        var index = 0
        var line = 1
        while index < lhs.count, index < rhs.count, lhs[index] == rhs[index] {
            if lhs[index] == "\n" { line += 1 }
            index += 1
        }
        if index == lhs.count, index == rhs.count {
            equalAfterLineEndingNormalization = true
            firstDifferenceOffset = nil
            firstDifferenceLine = nil
            leftExcerpt = nil
            rightExcerpt = nil
            return
        }
        equalAfterLineEndingNormalization = false
        firstDifferenceOffset = index
        firstDifferenceLine = line
        let start = max(0, index - Self.excerptRadius / 2)
        leftExcerpt = Self.excerpt(lhs, from: start)
        rightExcerpt = Self.excerpt(rhs, from: start)
    }

    private static func excerpt(_ scalars: [Unicode.Scalar], from start: Int) -> String {
        guard start < scalars.count else { return "" }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars[start..<min(scalars.count, start + excerptRadius * 2)])
        return String(view)
    }

    static func normalizingLineEndings(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    var jsonObject: [String: Any] {
        var object: [String: Any] = ["equalAfterLineEndingNormalization": equalAfterLineEndingNormalization]
        object["firstDifferenceOffset"] = firstDifferenceOffset
        object["firstDifferenceLine"] = firstDifferenceLine
        object["leftExcerpt"] = leftExcerpt
        object["rightExcerpt"] = rightExcerpt
        return object
    }
}

enum MessageDebugHashing {
    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
