import Foundation

/// The page a preview draws an email on while the app is dark.
///
/// An email that sets no colors takes the app's dark page and light text. One that sets any was
/// designed on a white page, and is drawn on a light one, as the full reader draws every email:
/// a dark page cannot keep its text readable. Until 2026-12-16 every preview took the dark page,
/// with white forced onto each paragraph, cell and `div` whose own `style` named no color. That
/// beat a color set on `<body>` or by a class, so the text of an email with a white card was white
/// on white (a sign-in email showed a blank where its code was), and an email that set dark text
/// and no background was dark on dark.
///
/// The email's own dark styles are the one exception: where they set the whole page's text and
/// background, they are used, on the dark page, with nothing forced over them.
///
/// Decided in one place, `HTMLDisplayWrapper`, from the HTML it wraps. The page it chose is
/// written into the HTML (`lightPageMarker`), because the web view that loads it has to be given
/// the same appearance (`isDark(_:inDarkMode:)`): a dark one applies an email's
/// `prefers-color-scheme: dark` rules, which on a light page can be light text alone.
enum HTMLPreviewPage: Equatable, Sendable {
    /// The app's dark page, and light text on everything: the email sets no colors.
    case dark
    /// The app's dark page under the email's own dark styles.
    case darkWithOwnStyles
    /// The light page the email was designed on.
    case light

    static func inDarkMode(for html: String) -> HTMLPreviewPage {
        // The app's own rendering of a plain-text body styles its quotes for both appearances.
        if html.range(of: plainTextStylesID) != nil { return .dark }
        guard setsTextColor(html) || setsBackground(html) else { return .dark }
        return bringsDarkStyles(html) ? .darkWithOwnStyles : .light
    }

    /// Whether the email gives a light page its background: on the `<body>` or `<html>` tag, or in
    /// a rule for either. The wrapper then adds none of its own, in the light app and in the reader
    /// as well.
    static func setsPageBackground(_ html: String) -> Bool {
        matches(pageBackgroundTag, in: html)
            || (matches(pageBackgroundRule, in: html) && matches(pageBackgroundRule, in: withoutBlocksForOtherPages(html)))
    }

    /// Whether the page's background holds a picture or a gradient.
    static func paintsPageWithAPicture(_ html: String) -> Bool {
        matches(pagePictureTag, in: html) || matches(pagePictureRule, in: html)
    }

    // MARK: - The page wrapped HTML was given

    /// The first thing `HTMLDisplayWrapper` writes into the head of a preview asked for in dark
    /// mode and drawn on the light page.
    static let lightPageMarker = #"<meta name="esc-preview-page" content="light">"#

    /// How far into the HTML the marker is looked for: past a doctype, the `<html>` tag and a
    /// comment ahead of the head, and no further, so that asking costs nothing for a long email.
    private static let markerSearchBytes = 16_384

    /// The appearance to give the web view that loads a wrapped preview.
    static func isDark(_ wrappedHTML: String, inDarkMode: Bool) -> Bool {
        guard inDarkMode else { return false }
        return Data(wrappedHTML.utf8.prefix(markerSearchBytes)).range(of: Data(lightPageMarker.utf8)) == nil
    }

    // MARK: - What the email sets

    private static let plainTextStylesID = "esc-plain-text-styles"

    /// A value that names a color (or an image), not one that takes what is already there.
    private static let value = #"\s{0,8}(?!(?:inherit|initial|unset|revert|transparent|currentcolor|none)\b)[#a-z]"#

    /// The same for a background, whose color may follow its other parts: "none repeat scroll 0 0
    /// #fff".
    private static let backgroundValue = #"\s{0,8}(?:"# + backgroundPart + #"[\s/]{1,8}){0,10}(?!"# + backgroundPart + #"(?![\w-]))[#a-z]"#
    private static let backgroundPart = #"(?:inherit|initial|unset|revert|transparent|currentcolor|none|repeat-x|repeat-y|repeat|no-repeat"#
        + #"|scroll|fixed|local|center|top|left|right|bottom|\d{1,4}(?:px|em|%)?)"#

    /// `color:` and not `border-color:`; `background:`, `background-color:` and `background-image:`.
    private static let textDeclaration = regex(#"(?<![\w-])color\s{0,8}:"# + value)
    private static let backgroundDeclaration = regex(#"(?<![\w-])background(?:-color|-image)?\s{0,8}:"# + backgroundValue)
    /// `<font color=…>`, `<body text=…>`. Old markup may leave the `#` off.
    private static let textAttribute = regex(#"\s(?:text|color)\s{0,8}=\s{0,8}["']?\s{0,8}[#a-z0-9]"#)
    private static let bgcolorAttribute = #"\sbgcolor\s{0,8}=\s{0,8}["']?\s{0,8}(?!transparent\b)[#a-z0-9]"#
    /// `<table bgcolor=…>`, and `<td background="paper.gif">`.
    private static let backgroundAttribute = regex(bgcolorAttribute + #"|\sbackground\s{0,8}=\s{0,8}["']?\s{0,8}[a-z0-9./]"#)
    /// The scan stops at the next tag, so a run of unclosed ones costs each its own length.
    private static let pageBackgroundTag = regex(
        #"<(?:body|html)\b[^<>]{0,2000}?(?:"# + bgcolorAttribute + #"|(?<![\w-])background(?:-color)?\s{0,8}:"# + pageBackgroundValue + ")"
    )
    /// Not a clear one, `rgba(0, 0, 0, 0)`: it leaves the page with no background.
    private static let pageBackgroundValue = #"(?!\s{0,8}rgba\((?:[^(),]{1,12},){3}\s{0,4}0(?:\.0{1,4})?\s{0,4}\))"# + backgroundValue

    private static func setsTextColor(_ html: String) -> Bool {
        matches(textDeclaration, in: html) || matches(textAttribute, in: html)
    }

    private static func setsBackground(_ html: String) -> Bool {
        matches(backgroundDeclaration, in: html) || matches(backgroundAttribute, in: html)
    }

    /// A rule for `body`, `html` or `:root` itself, alone or in a list of selectors (`body p` is none),
    /// that sets the page's text color, or its background. The repeats are bounded, so a run of
    /// either word costs a fixed amount each.
    private static let pageTextRule = regex(pageRule + #"(?<![\w-])color\s{0,8}:"# + value)
    private static let pageBackgroundRule = regex(pageRule + #"(?<![\w-])background(?:-color)?\s{0,8}:"# + pageBackgroundValue)
    /// The steps up to the brace give nothing back (`+`): none can hold the character after it, and
    /// "body," repeated cost three times as much with every shorter step tried.
    private static let pageRule = #"(?<![\w.#-])(?:body|html|:root)(?:[.#:\[][^\s{},]{0,60}+)?\s{0,8}+(?:,[^{}]{0,200}+)?\{[^{}]{0,1000}?"#

    private static let pagePictureTag = regex(
        #"<body\b[^<>]{0,2000}?(?:\sbackground\s{0,8}=\s{0,8}["']?\s{0,8}[a-z0-9./]|(?<![\w-])background(?:-image)?\s{0,8}:[^;<>]{0,200}?(?:url|gradient)\()"#
    )
    private static let pagePictureRule = regex(
        pageRule + #"(?<![\w-])background(?:-image)?\s{0,8}:[^;{}]{0,200}?(?:url|gradient)\("#
    )

    /// Whether one `@media (prefers-color-scheme: dark)` block sets the page's own background and
    /// text color. Many templates carry the block to swap a logo or recolor one button: the rest
    /// of such an email keeps its light colors, which the dark page would make unreadable. An
    /// email whose dark design hangs on classes alone is not told from those, and is drawn light.
    ///
    /// One forward pass: each search starts past the block or the words the last one read, and
    /// looks a bounded way ahead for the brace that opens a block. `<source media="(prefers-…)">`
    /// opens none. A query with a further condition ("and (min-width: 600px)") is not counted: it
    /// may not hold at the preview's width, and the light page reads right whether it does or not.
    private static func bringsDarkStyles(_ html: String) -> Bool {
        var searchStart = html.startIndex
        while let words = html.range(
            of: "prefers-color-scheme",
            options: .caseInsensitive,
            range: searchStart..<html.endIndex
        ) {
            let bytes = html.utf8[words.upperBound...]
            guard let stop = bytes.prefix(200).firstIndex(where: { openingOrMarkup.contains($0) }),
                  bytes[stop] == UInt8(ascii: "{") else {
                searchStart = words.upperBound
                continue
            }
            let end = blockEnd(from: stop, in: html)
            let block = String(html[stop..<end])
            if html[words.upperBound..<stop].filter({ !$0.isWhitespace }).lowercased() == ":dark)",
               opensAPlainQuery(html[..<words.lowerBound]),
               matches(pageTextRule, in: block), matches(pageBackgroundRule, in: block) {
                return true
            }
            searchStart = end
        }
        return false
    }

    /// Whether nothing but a screen is asked for between `@media` and the words: a width may come
    /// ahead of them as well.
    private static func opensAPlainQuery(_ head: Substring) -> Bool {
        let near = head.suffix(80).lowercased()
        guard let media = near.range(of: "@media", options: .backwards) else { return false }
        return ["(", "screenand(", "onlyscreenand(", "alland("]
            .contains(near[media.upperBound...].filter { !$0.isWhitespace })
    }

    private static let openingOrMarkup: Set<UInt8> = [
        UInt8(ascii: "{"), UInt8(ascii: "<"), UInt8(ascii: ">"), UInt8(ascii: "\"")
    ]

    /// Past the brace that closes the one at `start`, or where none does, the end of its style sheet
    /// or of the HTML.
    private static func blockEnd(from start: String.Index, in html: String) -> String.Index {
        let bytes = html.utf8
        var depth = 0
        var index = start
        while index < bytes.endIndex {
            if bytes[index] == UInt8(ascii: "{") { depth += 1 }
            if bytes[index] == UInt8(ascii: "}") {
                depth -= 1
                if depth == 0 { return bytes.index(after: index) }
            }
            if bytes[index] == UInt8(ascii: "<"),
               bytes[index...].prefix(7).elementsEqual("</style".utf8, by: { $0 | 0x20 == $1 | 0x20 }) {
                return index
            }
            index = bytes.index(after: index)
        }
        return bytes.endIndex
    }

    private static let mediaBlock = regex(#"@media([^{<>"]{0,200}+)\{"#)

    /// The HTML without the `@media` blocks that a light page on a screen does not apply: the dark
    /// ones and print's. Where only one of those sets a background, the page has none here, and
    /// the wrapper's stays. One pass: a block inside one already left out is not looked at.
    private static func withoutBlocksForOtherPages(_ html: String) -> String {
        var kept = ""
        var keptEnd = html.startIndex
        for match in mediaBlock?.matches(in: html, range: NSRange(html.startIndex..., in: html)) ?? [] {
            guard let opening = Range(match.range, in: html), opening.lowerBound >= keptEnd,
                  let queries = Range(match.range(at: 1), in: html),
                  html[queries].split(separator: ",", omittingEmptySubsequences: false).allSatisfy(isForAnotherPage) else { continue }
            kept += html[keptEnd..<opening.lowerBound]
            keptEnd = blockEnd(from: html.utf8.index(before: opening.upperBound), in: html)
        }
        return kept + html[keptEnd...]
    }

    private static func isForAnotherPage(_ query: Substring) -> Bool {
        let query = query.filter { !$0.isWhitespace }.lowercased()
        return query.hasPrefix("print") || query.hasPrefix("onlyprint")
            || (query.contains("(prefers-color-scheme:dark)") && !query.contains("not"))
    }

    private static func regex(_ pattern: String) -> NSRegularExpression? {
        let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        assert(expression != nil, "Invalid pattern: \(pattern)")
        return expression
    }

    private static func matches(_ regex: NSRegularExpression?, in text: String) -> Bool {
        regex?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
}
