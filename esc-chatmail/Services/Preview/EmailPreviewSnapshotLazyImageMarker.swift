import Foundation

/// A snapshot-only copy. Insert the first loading attribute so sender-supplied eager attributes
/// cannot override it. Scan bytes once, preserving all other content and skipping raw-text tags.
enum EmailPreviewSnapshotLazyImageMarker {
    static func mark(_ html: String) -> String {
        let bytes = Array(html.utf8)
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        var cursor = 0
        var copied = 0
        var rawTag: [UInt8]?
        func lower(_ byte: UInt8) -> UInt8 { (65...90).contains(byte) ? byte + 32 : byte }
        func matches(_ value: [UInt8], at start: Int) -> Bool {
            guard start + value.count <= bytes.count else { return false }
            return value.indices.allSatisfy { lower(bytes[start + $0]) == value[$0] }
        }
        func boundary(_ byte: UInt8) -> Bool {
            byte == 62 || byte == 47 || byte == 32 || byte == 9 || byte == 10 || byte == 13 || byte == 12
        }
        while cursor < bytes.count {
            guard bytes[cursor] == 60 else { cursor += 1; continue }
            if matches([60, 33, 45, 45], at: cursor), rawTag == nil {
                cursor += 4
                while cursor + 2 < bytes.count && !matches([45, 45, 62], at: cursor) { cursor += 1 }
                cursor = min(bytes.count, cursor + 3)
                continue
            }
            let closing = cursor + 1 < bytes.count && bytes[cursor + 1] == 47
            let nameStart = cursor + (closing ? 2 : 1)
            var end = nameStart
            while end < bytes.count && ((65...90).contains(bytes[end]) || (97...122).contains(bytes[end]) || (48...57).contains(bytes[end])) { end += 1 }
            guard end > nameStart, end < bytes.count, boundary(bytes[end]) else { cursor += 1; continue }
            let name = bytes[nameStart..<end].map(lower)
            if let raw = rawTag {
                guard closing && name == raw else { cursor += 1; continue }
                rawTag = nil
            } else if !closing {
                if name == [105, 109, 103] {
                    output.append(contentsOf: bytes[copied..<end])
                    output.append(contentsOf: " loading=\"lazy\"".utf8)
                    copied = end
                } else if name == Array("plaintext".utf8) {
                    break // HTML treats the rest of the document as text.
                } else if ["script", "style", "textarea", "title", "xmp", "iframe", "noembed", "noframes"]
                    .contains(where: { name.elementsEqual($0.utf8) }) {
                    rawTag = name
                }
            }
            var quote: UInt8 = 0
            cursor = end
            while cursor < bytes.count {
                let byte = bytes[cursor]
                if quote != 0 { if byte == quote { quote = 0 } }
                else if byte == 34 || byte == 39 { quote = byte }
                else if byte == 62 { cursor += 1; break }
                cursor += 1
            }
        }
        output.append(contentsOf: bytes[copied...])
        return String(decoding: output, as: UTF8.self)
    }
}
