import Foundation

/// Removes padding while preserving joiners between visible non-ASCII scalars.
enum ZeroWidthJoinerPolicy {
    static func keepsJoiner(previous: Unicode.Scalar?, next: Unicode.Scalar?) -> Bool {
        func visibleNonASCII(_ scalar: Unicode.Scalar?) -> Bool {
            guard let scalar else { return false }
            return scalar.value > 0x7F && !scalar.properties.isWhitespace && !scalar.properties.isDefaultIgnorableCodePoint
        }
        return visibleNonASCII(previous) && visibleNonASCII(next)
    }

    static func clean(
        _ text: String,
        preceding: Unicode.Scalar? = nil,
        following: Unicode.Scalar? = nil
    ) -> String {
        let scalars = text.unicodeScalars
        guard scalars.contains(where: { scalar in
            switch scalar.value {
            case 0x200B, 0x200C, 0x200D, 0xFEFF: return true
            default: return false
            }
        }) else { return text }
        var result = String.UnicodeScalarView()
        var previous = preceding
        var index = scalars.startIndex
        while index < scalars.endIndex {
            let scalar = scalars[index]
            let nextIndex = scalars.index(after: index)
            let keep: Bool
            switch scalar.value {
            case 0x200B, 0xFEFF: keep = false
            case 0x200C, 0x200D:
                let next = nextIndex < scalars.endIndex ? scalars[nextIndex] : following
                keep = keepsJoiner(previous: previous, next: next)
            default: keep = true
            }
            if keep {
                result.append(scalar)
                if !scalar.properties.isVariationSelector { previous = scalar }
            }
            index = nextIndex
        }
        return String(result)
    }
}
