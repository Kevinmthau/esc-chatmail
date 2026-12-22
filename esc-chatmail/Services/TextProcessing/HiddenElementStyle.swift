import Foundation

/// Whether an element's own `style` keeps what it holds from the eye, for
/// `HiddenElementRule.meaningfulContentRules`.
///
/// The style is read by its declarations, the last of a property's counting, as a browser
/// reads it: a font name in quotes before `visibility:hidden` changes nothing, and neither
/// `backface-visibility:hidden` nor `opacity:0.8` hides anything. As a pattern over the
/// tag's text, which ended a value at the first quote of either kind, the first was missed
/// and the other two read as hidden (code review of PR 765).
///
/// Not `font-size:0` or `line-height:0`, which table templates put on visible wrappers.
/// `mso-hide:all` counts, as it does in `HiddenElementRule.snippet` and `EmailDocument`,
/// though only Outlook reads it.
enum HiddenElementStyle {
    static func hides(element: String, style: String) -> Bool {
        let declarations = declarations(in: style)
        guard !declarations.isEmpty else { return false }

        return declarations["display"] == "none" ||
            declarations["visibility"] == "hidden" ||
            declarations["mso-hide"] == "all" ||
            declarations["opacity"].map(isZeroOpacity) == true ||
            clipsToNoHeight(element: element, declarations: declarations)
    }

    /// The preheader hidden by `max-height:0;overflow:hidden` alone. Each part is needed, as
    /// WebKit drew them (macOS 27.3, 2026-12-22): without `overflow:hidden` the text is drawn
    /// below the box; a table, its rows and cells, and an inline `span` or `a` draw their text
    /// whatever their height; a percentage of a height nobody set is no height; and padding
    /// (`height:0;padding-bottom:50%`, which holds a picture's shape) or a minimum height is
    /// room the text is drawn in. Reading visible text as hidden opens the whole email as plain
    /// text, so what is doubtful here is visible.
    private static func clipsToNoHeight(element: String, declarations: [String: String]) -> Bool {
        let display = declarations["display"] ?? (blockElements.contains(element.lowercased()) ? "block" : "inline")
        return (display == "block" || display == "inline-block") &&
            declarations["overflow-y"] == "hidden" &&
            ["height", "max-height"].contains { declarations[$0].map(isZeroLength) == true } &&
            !["padding", "padding-top", "padding-bottom", "min-height"].contains {
                declarations[$0]?.split(whereSeparator: \.isWhitespace).contains { !isZeroLength(String($0)) } == true
            }
    }

    private static let blockElements: Set<String> = [
        "article", "aside", "blockquote", "center", "div", "footer", "h1", "h2", "h3", "h4", "h5", "h6",
        "header", "main", "nav", "p", "section"
    ]

    private static let readProperties: Set<String> = [
        "display", "visibility", "mso-hide", "opacity", "overflow", "overflow-y", "height", "max-height",
        "min-height", "padding", "padding-top", "padding-bottom"
    ]

    /// The declarations `hides` asks about, in lowercase, without their `!important`, which a
    /// later declaration of the property needs too to replace one that has it. `overflow` sets
    /// `overflow-y`, so whichever of the two comes last counts.
    private static func declarations(in style: String) -> [String: String] {
        var values: [String: String] = [:]
        var important: Set<String> = []
        for declaration in style.lowercased().utf8.split(separator: UInt8(ascii: ";")) {
            guard let colon = declaration.firstIndex(of: UInt8(ascii: ":")) else { continue }
            let name = trimmed(declaration[..<colon])
            guard readProperties.contains(name) else { continue }
            let property = name == "overflow" ? "overflow-y" : name

            let parts = declaration[declaration.index(after: colon)...]
                .split(separator: UInt8(ascii: "!"), maxSplits: 1, omittingEmptySubsequences: false)
            let isImportant = parts.count == 2 && trimmed(parts[1]) == "important"
            guard isImportant || !important.contains(property) else { continue }
            if isImportant { important.insert(property) }
            values[property] = trimmed(parts[0])
        }
        return values
    }

    private static func trimmed(_ text: Substring.UTF8View) -> String {
        Substring(text).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isZeroOpacity(_ value: String) -> Bool {
        Double(value.hasSuffix("%") ? String(value.dropLast()) : value) == 0
    }

    /// `0`, `0px`, `0.0em`; never a percentage.
    private static func isZeroLength(_ value: String) -> Bool {
        let number = value.prefix { ("0"..."9").contains($0) || $0 == "." }
        return Double(number) == 0 && value[number.endIndex...].allSatisfy { ("a"..."z").contains($0) }
    }
}
