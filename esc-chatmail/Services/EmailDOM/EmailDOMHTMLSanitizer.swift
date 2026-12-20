import Foundation
import SwiftSoup

/// DOM-based first pass for `HTMLSanitizerService`.
///
/// This intentionally covers only dangerous element removal and event-handler
/// attribute stripping. URL, tracking-pixel, and CSS sanitization remain in the
/// existing specialized sanitizers so the rollout can compare one layer at a
/// time.
enum EmailDOMHTMLSanitizer {
    static let dangerousTags = [
        "script", "noscript", "object", "embed", "applet",
        "frame", "frameset", "iframe", "base", "basefont",
        "form", "input", "button", "select", "textarea",
        "option", "optgroup", "fieldset", "legend", "label",
        "meta", "link",
        // Inline SVG is removed as a whole in email HTML. SVG has active
        // subcontent (`foreignObject`, animations, `set`) and URL-bearing
        // reference elements (`use`, `image`, `feImage`) whose safe subset is
        // not needed by the app today, so we do not attempt a partial allowlist.
        "svg", "foreignobject", "animate", "animatemotion", "animatetransform",
        "set", "use", "image", "feimage",
        // SwiftSoup (2.13.5) and WebKit do not read every element's content alike, and
        // what this pass writes is read by WebKit. Three elements are removed whole for
        // that reason alone (measured in WebKit on macOS 27, 2026-12-19):
        // - `math`: SwiftSoup has no rules for foreign content, so to it a `<style>` below
        //   `<math>` holds text, which it writes back as it stands. In MathML `<style>` is
        //   an element like any other: WebKit reads the same bytes as markup, and a
        //   `<meta>` or a `<div>` there ends the MathML and lands in the page. `<svg>` and
        //   `<math>` are the only ways into foreign content, so with both gone no
        //   `<style>` this writes is read as anything but a style sheet.
        // - `xmp` and `noembed`: SwiftSoup reads their content as markup, WebKit as text
        //   up to the element's end tag wherever that is written, in an attribute's value
        //   or a comment too, and SwiftSoup writes both with their `<` and `>` as they
        //   are. What follows that end tag is markup to WebKit.
        // A `<meta http-equiv="refresh">` written either way passed both passes, and the
        // web view asked to go where it said, which both navigation policies allow.
        // `EmailDOMHTMLSanitizerWebKitReadingTests` has a web view read the output, since
        // a second reading by SwiftSoup cannot see any of this.
        "math", "xmp", "noembed"
    ]

    /// `noscript` stays for the reader, whose web views have JavaScript off
    /// (`allowsContentJavaScript`): there WebKit reads its content as markup, as SwiftSoup
    /// does. With JavaScript on it would be text up to its end tag, as `xmp`'s is.
    static let originalReaderActiveMarkupTags = [
        "script", "object", "embed", "applet",
        "frame", "frameset", "iframe", "base", "basefont",
        "input",
        "meta", "link",
        "svg", "foreignobject", "animate", "animatemotion", "animatetransform",
        "set", "use", "image", "feimage",
        "math", "noembed"
    ]

    private static let dangerousTagSet = Set(dangerousTags)
    static let originalReaderUnwrappedTags = [
        "form", "button", "select", "option", "optgroup",
        "fieldset", "legend", "label"
    ]
    /// `xmp` is shown as the text it holds, as it is in a browser, and never written as an
    /// element (see `dangerousTags`).
    static let originalReaderEscapedTextTags = ["textarea", "xmp"]
    private static let dangerousTagsRequiringMarkupEvidence: Set<String> = [
        "foreignobject", "animate", "animatemotion", "animatetransform",
        "set", "use", "image", "feimage"
    ]
    private static let knownHTMLTagSet = dangerousTagSet
        .subtracting(dangerousTagsRequiringMarkupEvidence)
        .union([
            "a", "abbr", "address", "area", "article", "aside", "audio",
            "b", "bdi", "bdo", "blockquote", "body", "br",
            "caption", "center", "cite", "code", "col", "colgroup",
            "data", "datalist", "dd", "del", "details", "dfn", "dialog", "dir", "div", "dl", "dt",
            "em", "figcaption", "figure", "font", "footer",
            "h1", "h2", "h3", "h4", "h5", "h6", "head", "header", "hgroup", "hr", "html",
            "i", "img", "ins", "kbd", "li", "main", "map", "mark", "menu", "meter",
            "nav", "ol", "p", "picture", "pre", "progress",
            "q", "rp", "rt", "ruby", "s", "samp", "section", "small", "source",
            "span", "strike", "strong", "style", "sub", "summary", "sup",
            "table", "tbody", "td", "template", "tfoot", "th", "thead", "time", "title", "tr", "track",
            "u", "ul", "var", "video", "wbr"
        ])

    static func removeDangerousElementsAndEventHandlers(from html: String) throws -> String {
        try removeElementsAndEventHandlers(
            from: html,
            removingTags: dangerousTags,
            unwrappingTags: [],
            escapingTextTags: []
        )
    }

    static func removeOriginalReaderActiveMarkupAndEventHandlers(from html: String) throws -> String {
        try removeElementsAndEventHandlers(
            from: html,
            removingTags: originalReaderActiveMarkupTags,
            unwrappingTags: originalReaderUnwrappedTags,
            escapingTextTags: originalReaderEscapedTextTags
        )
    }

    private static func removeElementsAndEventHandlers(
        from html: String,
        removingTags: [String],
        unwrappingTags: [String],
        escapingTextTags: [String]
    ) throws -> String {
        guard containsLikelyHTMLTag(html) else {
            return html
        }

        let inputIsFragment = !hasDocumentWrapper(html)
        let parseableHTML = normalizeDangerousTagBoundaries(
            in: html,
            tagSet: Set(removingTags).union(unwrappingTags).union(escapingTextTags)
        )
        let document = try EmailDOMFragmentParser.parse(
            parseableHTML,
            inputIsFragment: inputIsFragment
        )

        document.outputSettings().prettyPrint(pretty: false)

        try removeElements(in: document, matching: selector(for: removingTags))
        try replaceElementsWithEscapedText(in: document, matching: selector(for: escapingTextTags))
        try unwrapElements(in: document, matching: selector(for: unwrappingTags))
        try removeEventHandlerAttributes(in: document)

        return try writtenFromTheTree(document, asFragment: inputIsFragment, originalHTML: html)
    }

    /// The document written out from its tree alone, never from the bytes it was parsed from.
    ///
    /// With pretty printing off, SwiftSoup (2.13.5) writes an element it holds to be unchanged
    /// as the bytes it was parsed from, and those bytes are not always that element's
    /// subtree. A change below it does not always mark it
    /// (`EmailDOMQuoteRemover.invalidateSerializedAncestors`): a `<script>` or a
    /// `<meta http-equiv="refresh">` removed from a cell of a table written with no `<tbody>`
    /// was still in that table's output. And the parser moves what is written directly
    /// inside `<table>` out in front of it, so an `<embed>` there is in the table's bytes and
    /// below no element of the table: removed from the tree, it has no ancestor to mark, and
    /// marking the ancestors of every change still left such markup in the output
    /// (`EmailDOMHTMLSanitizerTests` reads generated bodies again). What this pass returns
    /// is given to a web view, so it is written from a copy of the tree, which keeps none of
    /// the parsed bytes (`Node.copy` drops them): what is not in the tree is not in the
    /// output.
    ///
    /// The spelling of the output changes little by this. Reading an element's attributes
    /// for handlers already had SwiftSoup write every element that has one from the tree,
    /// with its ancestors, so only runs of elements with no attribute at all came back as
    /// they were written (`<TR><TD>`, a table with no `<tbody>`).
    private static func writtenFromTheTree(_ document: Document, asFragment: Bool, originalHTML: String) throws -> String {
        guard let tree = document.copy() as? Document else {
            throw TreeCopyFailure()
        }
        tree.outputSettings().prettyPrint(pretty: false)
        if asFragment, let body = tree.body() {
            return try body.html()
        }
        return preserveOriginalDoctypeCasing(in: try tree.outerHtml(), originalHTML: originalHTML)
    }

    /// `Document.copy()` is declared to return `Any`; it returns a document.
    private struct TreeCopyFailure: Error {}

    private static func removeElements(in document: Document, matching selector: String?) throws {
        guard let selector else { return }
        let elements = try document.select(selector)
        try elements.remove()
    }

    private static func unwrapElements(in document: Document, matching selector: String?) throws {
        guard let selector else { return }
        let elements = try document.select(selector)
        try elements.unwrap()
    }

    private static func replaceElementsWithEscapedText(in document: Document, matching selector: String?) throws {
        guard let selector else { return }
        let elements = try document.select(selector)
        for element in elements.array() {
            try element.replaceWith(TextNode(rawTextValue(from: element), element.getBaseUri()))
        }
    }

    private static func rawTextValue(from element: Element) throws -> String {
        HTMLEntityDecoder.decode(try element.html())
    }

    private static func selector(for tags: [String]) -> String? {
        guard !tags.isEmpty else { return nil }
        return tags.joined(separator: ",")
    }

    private static func removeEventHandlerAttributes(in document: Document) throws {
        let elements = try document.select("*")
        for element in elements.array() {
            let eventAttributeNames = element.getAttributes()?.asList()
                .map { $0.getKey() }
                .filter { $0.lowercased().hasPrefix("on") } ?? []

            for attributeName in eventAttributeNames {
                try element.removeAttr(attributeName)
            }
        }
    }

    private static func hasDocumentWrapper(_ html: String) -> Bool {
        containsTagPrefix("<!doctype", in: html) ||
            containsTagPrefix("<html", in: html) ||
            containsTagPrefix("<head", in: html) ||
            containsTagPrefix("<body", in: html)
    }

    private static func containsTagPrefix(_ prefix: String, in html: String) -> Bool {
        var searchStart = html.startIndex

        while let range = html.range(
            of: prefix,
            options: .caseInsensitive,
            range: searchStart..<html.endIndex
        ) {
            let boundaryIndex = range.upperBound
            if boundaryIndex == html.endIndex || !isTagNameCharacter(html[boundaryIndex]) {
                return true
            }
            searchStart = boundaryIndex
        }

        return false
    }

    private static func containsLikelyHTMLTag(_ html: String) -> Bool {
        var index = html.startIndex

        while let tagStart = html[index...].firstIndex(of: "<") {
            let nextIndex = html.index(after: tagStart)
            guard nextIndex < html.endIndex else { return false }

            let firstCharacter = html[nextIndex]
            if firstCharacter.isLetter,
               let tagEnd = tagEndIndex(in: html, from: nextIndex) {
                let tagNameStart = nextIndex
                var tagNameEnd = tagNameStart
                while tagNameEnd < html.endIndex, isTagNameCharacter(html[tagNameEnd]) {
                    tagNameEnd = html.index(after: tagNameEnd)
                }

                let tagName = String(html[tagNameStart..<tagNameEnd]).lowercased()
                if knownHTMLTagSet.contains(tagName) ||
                    tagHasAttributes(in: html, nameEnd: tagNameEnd, tagEnd: tagEnd) ||
                    hasExplicitCloseTag(named: tagName, in: html, after: html.index(after: tagEnd)) {
                    return true
                }
            } else if firstCharacter == "!",
                      html[nextIndex...].lowercased().hasPrefix("!doctype"),
                      tagEndIndex(in: html, from: nextIndex) != nil {
                return true
            }
            if firstCharacter == "/" {
                let nameStart = html.index(after: nextIndex)
                var nameEnd = nameStart
                while nameEnd < html.endIndex, isTagNameCharacter(html[nameEnd]) {
                    nameEnd = html.index(after: nameEnd)
                }

                let tagName = String(html[nameStart..<nameEnd]).lowercased()
                if nameStart < html.endIndex,
                   html[nameStart].isLetter,
                   knownHTMLTagSet.contains(tagName),
                   tagEndIndex(in: html, from: nameEnd) != nil {
                    return true
                }
            }

            index = nextIndex
        }

        return false
    }

    /// SwiftSoup follows HTML parser rules, so invalid self-closing tags like
    /// `<iframe/>` can otherwise consume following sibling content. Close only
    /// targeted tags before parsing so their handling does not eat safe content.
    private static func normalizeDangerousTagBoundaries(
        in html: String,
        tagSet: Set<String>
    ) -> String {
        var output = ""
        var index = html.startIndex

        while let tagStart = html[index...].firstIndex(of: "<") {
            output.append(contentsOf: html[index..<tagStart])

            let afterOpen = html.index(after: tagStart)
            guard afterOpen < html.endIndex else {
                output.append(contentsOf: html[tagStart...])
                return output
            }

            if html[afterOpen] == "!" || html[afterOpen] == "?" || html[afterOpen] == "/" {
                guard let tagEnd = tagEndIndex(in: html, from: afterOpen) else {
                    output.append(contentsOf: html[tagStart...])
                    return output
                }
                output.append(contentsOf: html[tagStart...tagEnd])
                index = html.index(after: tagEnd)
                continue
            }

            let tagNameStart = afterOpen
            var tagNameEnd = tagNameStart
            while tagNameEnd < html.endIndex, isTagNameCharacter(html[tagNameEnd]) {
                tagNameEnd = html.index(after: tagNameEnd)
            }

            let tagName = String(html[tagNameStart..<tagNameEnd]).lowercased()
            guard tagSet.contains(tagName),
                  let tagEnd = tagEndIndex(in: html, from: tagNameEnd) else {
                guard let tagEnd = tagEndIndex(in: html, from: afterOpen) else {
                    output.append(contentsOf: html[tagStart...])
                    return output
                }
                output.append(contentsOf: html[tagStart...tagEnd])
                index = html.index(after: tagEnd)
                continue
            }

            let afterTagEnd = html.index(after: tagEnd)
            let hasExplicitClose = hasExplicitCloseTag(
                named: tagName,
                in: html,
                after: afterTagEnd,
                stoppingAtSameNameOpen: true
            )
            let selfClosingSlash = selfClosingSlashIndex(in: html, before: tagEnd)

            if let selfClosingSlash {
                output.append(contentsOf: html[tagStart..<selfClosingSlash])
                output.append(contentsOf: html[html.index(after: selfClosingSlash)...tagEnd])
                output.append("</\(tagName)>")
            } else if !hasExplicitClose {
                output.append(contentsOf: html[tagStart...tagEnd])
                output.append("</\(tagName)>")
            } else {
                output.append(contentsOf: html[tagStart...tagEnd])
            }

            index = afterTagEnd
        }

        output.append(contentsOf: html[index...])
        return output
    }

    private static func tagEndIndex(in html: String, from startIndex: String.Index) -> String.Index? {
        var index = startIndex
        var quote: Character?

        while index < html.endIndex {
            let character = html[index]
            if let activeQuote = quote {
                if character == activeQuote {
                    quote = nil
                }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == ">" {
                return index
            }

            index = html.index(after: index)
        }

        return nil
    }

    private static func selfClosingSlashIndex(in html: String, before tagEnd: String.Index) -> String.Index? {
        var index = html.index(before: tagEnd)
        while index > html.startIndex, html[index].isWhitespace {
            index = html.index(before: index)
        }
        return html[index] == "/" ? index : nil
    }

    private static func tagHasAttributes(in html: String, nameEnd: String.Index, tagEnd: String.Index) -> Bool {
        var index = nameEnd
        var hasAttributeSeparator = false

        while index < tagEnd {
            if html[index].isWhitespace {
                hasAttributeSeparator = true
                index = html.index(after: index)
                continue
            }

            guard hasAttributeSeparator, html[index] != "/" else {
                return false
            }

            let attributeNameStart = index
            while index < tagEnd, isAttributeNameCharacter(html[index]) {
                index = html.index(after: index)
            }

            guard attributeNameStart < index else {
                return false
            }

            while index < tagEnd, html[index].isWhitespace {
                index = html.index(after: index)
            }

            if index < tagEnd, html[index] == "=" {
                return true
            }

            hasAttributeSeparator = false
        }

        return false
    }

    private static func preserveOriginalDoctypeCasing(in sanitizedHTML: String, originalHTML: String) -> String {
        guard let originalRange = originalHTML.range(of: "<!doctype", options: .caseInsensitive),
              let sanitizedRange = sanitizedHTML.range(of: "<!doctype", options: .caseInsensitive) else {
            return sanitizedHTML
        }

        var restored = sanitizedHTML
        restored.replaceSubrange(sanitizedRange, with: originalHTML[originalRange])
        return restored
    }

    private static func hasExplicitCloseTag(
        named tagName: String,
        in html: String,
        after startIndex: String.Index,
        stoppingAtSameNameOpen: Bool = false
    ) -> Bool {
        var index = startIndex

        while let tagStart = html[index...].firstIndex(of: "<") {
            let afterOpen = html.index(after: tagStart)
            guard afterOpen < html.endIndex else { return false }

            if html[afterOpen...].hasPrefix("!--") {
                guard let commentEnd = html[afterOpen...].range(of: "-->")?.upperBound else {
                    return false
                }
                index = commentEnd
                continue
            }

            if stoppingAtSameNameOpen,
               isOpeningTag(named: tagName, in: html, startingAt: afterOpen) {
                return false
            }

            guard html[afterOpen] == "/" else {
                index = afterOpen
                continue
            }

            let nameStart = html.index(after: afterOpen)
            var nameEnd = nameStart
            while nameEnd < html.endIndex, isTagNameCharacter(html[nameEnd]) {
                nameEnd = html.index(after: nameEnd)
            }

            guard String(html[nameStart..<nameEnd]).caseInsensitiveCompare(tagName) == .orderedSame,
                  let tagEnd = tagEndIndex(in: html, from: nameEnd) else {
                index = nameEnd
                continue
            }

            var closeRemainder = nameEnd
            while closeRemainder < tagEnd, html[closeRemainder].isWhitespace {
                closeRemainder = html.index(after: closeRemainder)
            }

            if closeRemainder == tagEnd {
                return true
            }

            index = html.index(after: tagEnd)
        }

        return false
    }

    private static func isOpeningTag(
        named tagName: String,
        in html: String,
        startingAt nameStart: String.Index
    ) -> Bool {
        guard nameStart < html.endIndex, html[nameStart].isLetter else {
            return false
        }

        var nameEnd = nameStart
        while nameEnd < html.endIndex, isTagNameCharacter(html[nameEnd]) {
            nameEnd = html.index(after: nameEnd)
        }

        guard String(html[nameStart..<nameEnd]).caseInsensitiveCompare(tagName) == .orderedSame,
              tagEndIndex(in: html, from: nameEnd) != nil else {
            return false
        }

        return true
    }

    private static func isTagNameCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "-" || character == ":" || character == "_"
    }

    private static func isAttributeNameCharacter(_ character: Character) -> Bool {
        !character.isWhitespace &&
            character != "/" &&
            character != ">" &&
            character != "=" &&
            character != "\"" &&
            character != "'" &&
            character != "<"
    }
}
