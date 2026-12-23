import Foundation

/// Whether an element's own `style` keeps what it holds from the eye, for
/// `HiddenElementRule.meaningfulContentRules`.
///
/// The style is read by its declarations, the last valid one of a property counting, as a browser
/// reads it: a font name in quotes before `visibility:hidden` changes nothing, and neither
/// `backface-visibility:hidden` nor `opacity:0.8` hides anything. As a pattern over the
/// tag's text, which ended a value at the first quote of either kind, the first was missed
/// and the other two read as hidden (code review of PR 765). A comment is no part of a value,
/// and a declaration a browser cannot read replaces nothing (`display:none;display:`).
///
/// Not `font-size:0` or `line-height:0`, which table templates put on visible wrappers.
/// `mso-hide:all` counts for the meaningful-content check, though only Outlook reads it. A
/// caller that asks what the eye sees leaves it out (`Declarations.drawnByWebKit`).
enum HiddenElementStyle {
    /// The hiding declarations a caller counts. Each reader of a style keeps its own list; what
    /// they share is how a declaration is read.
    struct Declarations: OptionSet, Sendable {
        let rawValue: Int
        static let noDisplay = Declarations(rawValue: 1 << 0)
        static let notVisible = Declarations(rawValue: 1 << 1)
        static let outlookHidden = Declarations(rawValue: 1 << 2)
        static let noOpacity = Declarations(rawValue: 1 << 3)
        static let noHeight = Declarations(rawValue: 1 << 4)

        static let all: Declarations = [.noDisplay, .notVisible, .outlookHidden, .noOpacity, .noHeight]
        /// What keeps text from the eye in every client this app's reader is one of. Outlook for
        /// Windows alone reads `mso-hide`: a message written twice, in an `mso-hide:all` wrapper
        /// and in a conditional comment for Outlook, is drawn from the wrapper everywhere else.
        static let drawnByWebKit: Declarations = [.noDisplay, .notVisible, .noOpacity, .noHeight]
    }

    static func hides(element: String, style: String, counting counted: Declarations = .all) -> Bool {
        let declarations = declarations(in: style)
        guard !declarations.isEmpty else { return false }

        return (counted.contains(.noDisplay) && declarations["display"] == "none") ||
            (counted.contains(.notVisible) && declarations["visibility"] == "hidden") ||
            (counted.contains(.outlookHidden) && declarations["mso-hide"] == "all") ||
            // An element with no box of its own has no opacity: WebKit draws its text.
            (counted.contains(.noOpacity) &&
                declarations["opacity"].map(isZeroOpacity) == true && declarations["display"] != "contents") ||
            (counted.contains(.noHeight) &&
                clipsToNoHeight(element: element.lowercased(), declarations: declarations))
    }

    /// The preheader hidden by `max-height:0;overflow:hidden` alone. Each part is needed, as
    /// WebKit drew them (macOS 27.3, 2026-12-22): without `overflow:hidden` the text is drawn
    /// below the box; a table, its rows and cells, and an inline `span` or `a` draw their text
    /// whatever their height; a percentage of a height nobody set is no height; and padding above
    /// or below (`height:0;padding-bottom:50%`, which holds a picture's shape) or a minimum
    /// height is room the text is drawn in. Reading visible text as hidden opens the whole email
    /// as plain text, so what is doubtful here is visible.
    private static func clipsToNoHeight(element: String, declarations: [String: String]) -> Bool {
        displayThatClips(element: element, declarations: declarations) &&
            declarations["overflow-y"] == "hidden" &&
            ["height", "max-height"].contains { declarations[$0].map(isZeroLength) == true } &&
            ["padding-top", "padding-bottom", "min-height"].allSatisfy { declarations[$0].map(isZeroLength) ?? true }
    }

    private static func displayThatClips(element: String, declarations: [String: String]) -> Bool {
        if let display = declarations["display"], display != "inline" {
            return clippingDisplays.contains(display)
        }
        if declarations["display"] == nil, blockElements.contains(element) { return true }
        // An inline element taken out of the line is a block.
        return inlineElements.contains(element) &&
            (["left", "right"].contains(declarations["float"]) || ["absolute", "fixed"].contains(declarations["position"]))
    }

    private static let blockElements: Set<String> = [
        "address", "article", "aside", "blockquote", "center", "dd", "div", "dl", "dt", "figcaption", "figure", "footer",
        "form", "h1", "h2", "h3", "h4", "h5", "h6", "header", "li", "main", "nav", "ol", "p", "pre", "section", "ul"
    ]
    private static let inlineElements: Set<String> = ["a", "b", "em", "font", "i", "small", "span", "strong", "u"]

    private static let clippingDisplays: Set<String> = [
        "block", "inline-block", "flex", "inline-flex", "grid", "inline-grid", "flow-root", "list-item"
    ]

    // MARK: - Declarations

    private static let globalKeywords: Set<String> = ["inherit", "initial", "unset", "revert", "revert-layer"]
    private static let displayKeywords = clippingDisplays.union(globalKeywords).union([
        "none", "inline", "contents", "flow", "ruby", "ruby-text", "math", "table", "inline-table", "table-row", "table-cell",
        "table-row-group", "table-header-group", "table-footer-group", "table-column", "table-column-group", "table-caption",
        "-webkit-box", "-webkit-inline-box", "-webkit-flex", "-webkit-inline-flex", "-webkit-grid", "-webkit-inline-grid"
    ])
    private static let visibilityKeywords = globalKeywords.union(["visible", "hidden", "collapse"])
    private static let overflowKeywords = globalKeywords.union(["visible", "hidden", "clip", "scroll", "auto", "overlay"])
    private static let floatKeywords = globalKeywords.union(["left", "right", "none", "inline-start", "inline-end"])
    private static let positionKeywords = globalKeywords.union(["static", "relative", "absolute", "fixed", "sticky", "-webkit-sticky"])
    private static let sizeKeywords = globalKeywords.union([
        "auto", "none", "min-content", "max-content", "fit-content", "stretch", "intrinsic", "min-intrinsic",
        "-webkit-fill-available", "-webkit-min-content", "-webkit-max-content", "-webkit-fit-content"
    ])
    private static let lengthUnits: Set<String> = [
        "", "%", "px", "pt", "pc", "in", "cm", "mm", "q", "em", "rem", "ex", "rex", "ch", "rch", "cap", "rcap", "ic", "ric",
        "lh", "rlh", "vw", "vh", "vi", "vb", "vmin", "vmax", "svw", "svh", "lvw", "lvh", "dvw", "dvh",
        "cqw", "cqh", "cqi", "cqb", "cqmin", "cqmax"
    ]

    /// The declarations `hides` asks about, in lowercase, without their `!important`, which a
    /// later declaration of the property needs too to replace one that has it. The shorthands
    /// `overflow` and `padding` set the parts asked about, so whichever comes last counts.
    private static func declarations(in style: String) -> [String: String] {
        var values: [String: String] = [:]
        var important: Set<String> = []
        for declaration in withoutComments(style.lowercased()).utf8.split(separator: UInt8(ascii: ";")) {
            guard let colon = declaration.firstIndex(of: UInt8(ascii: ":")) else { continue }
            let parts = declaration[declaration.index(after: colon)...]
                .split(separator: UInt8(ascii: "!"), maxSplits: 1, omittingEmptySubsequences: false)
            let isImportant = parts.count == 2
            guard !isImportant || trimmed(parts[1]) == "important" else { continue }

            for (property, value) in longhands(of: trimmed(declaration[..<colon]), value: trimmed(parts[0])) {
                guard isImportant || !important.contains(property) else { continue }
                if isImportant { important.insert(property) }
                values[property] = value
            }
        }
        return values
    }

    /// The properties a declaration sets, of those `hides` asks about; none where a browser
    /// would drop it. A value that is computed (`calc(…)`, `var(…)`) is kept as written, which
    /// hides nothing.
    private static func longhands(of name: String, value: String) -> [(String, String)] {
        let isComputed = value.contains("(")
        func words() -> [String] { value.split(whereSeparator: \.isWhitespace).map(String.init) }
        func keywords(_ known: Set<String>, atMost count: Int = 1) -> [(String, String)] {
            let words = words()
            return isComputed || ((1...count).contains(words.count) && words.allSatisfy(known.contains)) ? [(name, value)] : []
        }

        switch name {
        case "display": return keywords(displayKeywords, atMost: 3)
        case "visibility": return keywords(visibilityKeywords)
        case "float": return keywords(floatKeywords)
        case "position": return keywords(positionKeywords)
        case "mso-hide": return [(name, value)]
        case "opacity": return isComputed || globalKeywords.contains(value) || opacity(value) != nil ? [(name, value)] : []
        case "overflow-y": return keywords(overflowKeywords)
        case "overflow":
            // Of two values the second is `overflow-y`.
            return keywords(overflowKeywords, atMost: 2).map { ("overflow-y", isComputed ? $0.1 : words().last ?? $0.1) }
        case "height", "max-height", "min-height", "padding-top", "padding-bottom":
            return isComputed || isSize(value) ? [(name, value)] : []
        case "padding":
            if isComputed { return [("padding-top", value), ("padding-bottom", value)] }
            let sides = words()
            guard (1...4).contains(sides.count), sides.allSatisfy(isSize) else { return [] }
            return [("padding-top", sides[0]), ("padding-bottom", sides.count > 2 ? sides[2] : sides[0])]
        default: return []
        }
    }

    /// `style` with a space for each comment; one that is not closed takes the rest.
    private static func withoutComments(_ style: String) -> String {
        guard style.contains("/*") else { return style }
        var result = ""
        var rest = style[...]
        while let start = rest.range(of: "/*", options: .literal) {
            result += rest[..<start.lowerBound] + " "
            guard let end = rest.range(of: "*/", options: .literal, range: start.upperBound..<rest.endIndex) else { return result }
            rest = rest[end.upperBound...]
        }
        return result + rest
    }

    private static func trimmed(_ text: Substring.UTF8View) -> String {
        Substring(text).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Values

    private static func opacity(_ value: String) -> Double? {
        Double(value.hasSuffix("%") ? String(value.dropLast()) : value)
    }

    private static func isZeroOpacity(_ value: String) -> Bool {
        opacity(value) == 0
    }

    /// A size a browser reads; a negative height or padding is none.
    private static func isSize(_ value: String) -> Bool {
        sizeKeywords.contains(value) || length(value).map { $0.number >= 0 } == true
    }

    /// `0`, `0px`, `0.0em`; never a percentage.
    private static func isZeroLength(_ value: String) -> Bool {
        length(value).map { $0.number == 0 && $0.unit != "%" } == true
    }

    private static func length(_ value: String) -> (number: Double, unit: String)? {
        let digits = value.prefix { ("0"..."9").contains($0) || ".+-".contains($0) }
        let unit = String(value[digits.endIndex...])
        guard let number = Double(digits), lengthUnits.contains(unit) else { return nil }
        return (number, unit)
    }
}
