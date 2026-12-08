import Foundation

/// What the redacted debug report does to a message's content: it keeps the message's shape
/// (tags, attributes, CSS, MIME structure, lengths of text runs, Content-IDs not shaped like an
/// address) and removes what says who or what it is about.
///
/// - Text outside markup: letters become `x`/`X`, digits `0`; whitespace, punctuation and
///   character references are kept, so line breaking and layout stay close to the original.
/// - URLs (`href`, `src`, `srcset`, `background`, `action`, `poster`, `url(…)` in CSS) keep
///   their scheme and a file extension, never a host, path, query or fragment; `cid:` and
///   in-document `#` links are kept (they are how inline images and anchors resolve); a `data:`
///   URI keeps its media type and drops its payload.
/// - Email addresses anywhere become `redacted-N@example.invalid`, the same N for the same
///   address within one report.
/// - Header values are kept only for the MIME-structural fields in `structuralHeaderNames`;
///   filenames become `attachment-N.ext`.
///
/// HONEST SCOPE: a redaction rule, not a guarantee. Text drawn inside images, CSS `content:`
/// strings and anything a sender encoded in an unusual way can still carry personal data;
/// the user is warned before any export (`MessageDeveloperToolsSheet`).
///
/// Every scan is a single forward pass (no backtracking regular expressions).
final class MessageDebugRedactor {
    static let redactedValue = "[redacted]"

    /// Header fields whose values describe structure, not people.
    static let structuralHeaderNames: Set<String> = [
        "content-type", "content-transfer-encoding", "content-disposition", "content-id",
        "mime-version", "content-language", "date", "x-mailer", "user-agent", "content-location",
        "content-base", "x-ms-has-attach", "x-ms-tnef-correlator", "content-class"
    ]

    private static let urlAttributes: Set<String> = [
        "href", "src", "background", "action", "poster", "cite", "longdesc", "lowsrc", "dynsrc",
        "formaction", "xlink:href", "data-src", "data-original"
    ]
    private static let textAttributes: Set<String> = [
        "alt", "title", "value", "placeholder", "aria-label", "label", "summary", "content", "abbr",
        "aria-description", "aria-roledescription", "aria-valuetext", "standby", "prompt"
    ]
    /// Attributes whose values describe layout or structure and are kept (URL-shaped values
    /// still go through `redactURL`, addresses through `redactAddresses`). Every other
    /// attribute's value (`data-*`, `ping`, `on*` handlers, a sender's own) is masked as text
    /// unless it looks like a URL, when it is redacted as one.
    private static let structuralAttributes: Set<String> = [
        "class", "id", "width", "height", "align", "valign", "border", "cellpadding",
        "cellspacing", "bgcolor", "color", "dir", "lang", "xml:lang", "type", "rel", "target",
        "role", "colspan", "rowspan", "size", "face", "charset", "http-equiv", "media", "nowrap",
        "span", "start", "frame", "rules", "hspace", "vspace", "scope", "xmlns", "version",
        "name", "for", "tabindex", "hidden", "html", "public", "system", "loading", "decoding", "referrerpolicy",
        "crossorigin", "sizes", "layout", "clear", "leftmargin", "topmargin", "marginwidth",
        "marginheight", "text", "link", "vlink", "alink", "axis", "char", "charoff",
        "compact", "noshade", "reversed", "scrolling", "frameborder", "allowfullscreen",
        "autoplay", "controls", "loop", "muted", "playsinline", "preload", "method", "enctype",
        "accept-charset", "autocomplete", "disabled", "readonly", "required", "checked",
        "selected", "multiple", "maxlength", "minlength", "min", "max", "step", "pattern",
        "cols", "rows", "wrap", "datetime", "headers", "shape", "coords", "usemap", "ismap",
        "viewbox", "fill", "stroke", "stroke-width", "x", "y", "cx", "cy", "r", "rx", "ry",
        "d", "points", "transform", "preserveaspectratio", "xmlns:v", "xmlns:o", "xmlns:w",
        "xmlns:m", "o:gfxdata", "arcsize", "strokecolor", "fillcolor", "inset", "o:allowincell"
    ]
    /// Element names kept as written; any other tag name (text such as `<John Smith>` that
    /// reads as a tag) is masked. Namespaced names (`o:p`, `v:roundrect`) are kept too.
    private static let knownElementNames: Set<String> = [
        "a", "abbr", "address", "area", "article", "aside", "audio", "b", "base", "bdi", "bdo",
        "big", "blink", "blockquote", "body", "br", "button", "canvas", "caption", "center",
        "cite", "code", "col", "colgroup", "data", "dd", "del", "details", "dfn", "dialog",
        "div", "dl", "dt", "em", "embed", "fieldset", "figcaption", "figure", "font", "footer",
        "form", "frame", "frameset", "h1", "h2", "h3", "h4", "h5", "h6", "head", "header",
        "hgroup", "hr", "html", "i", "iframe", "img", "input", "ins", "kbd", "label", "legend",
        "li", "link", "main", "map", "mark", "marquee", "menu", "meta", "meter", "nav", "nobr",
        "noscript", "object", "ol", "optgroup", "option", "output", "p", "param", "picture",
        "pre", "progress", "q", "rp", "rt", "ruby", "s", "samp", "script", "section", "select",
        "small", "source", "span", "strike", "strong", "style", "sub", "summary", "sup", "svg",
        "table", "tbody", "td", "template", "textarea", "tfoot", "th", "thead", "time", "title",
        "tr", "track", "tt", "u", "ul", "var", "video", "wbr", "xml", "doctype", "path", "g",
        "rect", "circle", "ellipse", "line", "polyline", "polygon", "defs", "use", "symbol",
        "lineargradient", "radialgradient", "stop", "clippath", "mask", "pattern", "image",
        "text", "tspan", "foreignobject", "font-face", "bgsound", "acronym", "basefont", "dir",
        "listing", "plaintext", "xmp", "noframes", "noembed", "spacer", "multicol"
    ]

    private static let eventHandlerAttributes: Set<String> = [
        "onclick", "ondblclick", "onload", "onunload", "onbeforeunload", "onerror", "onabort",
        "onmouseover", "onmouseout", "onmousedown", "onmouseup", "onmousemove", "onmouseenter",
        "onmouseleave", "onfocus", "onblur", "onchange", "oninput", "onsubmit", "onreset",
        "onselect", "onkeydown", "onkeyup", "onkeypress", "onresize", "onscroll", "onwheel",
        "oncontextmenu", "ontouchstart", "ontouchend", "ontouchmove", "onpointerdown",
        "onpointerup", "onpointermove", "ondrag", "ondrop", "onanimationend", "ontransitionend",
        "oncopy", "onpaste", "oncut", "onplay", "onpause", "onended"
    ]

    private static let knownNamespacePrefixes: Set<String> = ["o", "v", "w", "m", "x", "st1", "xlink", "xml", "svg"]

    private var addressPlaceholders: [String: String] = [:]
    private var filenamePlaceholders: [String: String] = [:]

    init() {}

    // MARK: - Text

    /// Letters to `x`/`X`, digits to `0`, everything else kept.
    func maskText(_ text: String) -> String {
        var output = String.UnicodeScalarView()
        output.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.unicodeScalars {
            output.append(Self.masked(scalar))
        }
        return String(output)
    }

    private static func masked(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        let properties = scalar.properties
        if properties.numericType != nil { return "0" }
        if properties.isUppercase { return "X" }
        if properties.isAlphabetic { return "x" }
        return scalar
    }

    // MARK: - Addresses

    /// Every `local@domain.tld` in `text` replaced by a stable placeholder. Linear: each `@`
    /// looks at most 64 characters back and 255 forward.
    func redactAddresses(in text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        guard scalars.contains("@") else { return text }
        var output = String.UnicodeScalarView()
        var copiedUpTo = 0
        var index = 0
        while index < scalars.count {
            guard scalars[index] == "@" else { index += 1; continue }
            var start = index
            while start > copiedUpTo, index - start < 64, Self.isLocalPartScalar(scalars[start - 1]) { start -= 1 }
            var end = index + 1
            while end < scalars.count, end - index < 255, Self.isDomainScalar(scalars[end]) { end += 1 }
            // Trailing dots are punctuation, not the domain's.
            while end > index + 1, scalars[end - 1] == "." { end -= 1 }
            let domain = scalars[(index + 1)..<end]
            guard start < index, domain.contains("."), domain.first != "." else {
                index += 1
                continue
            }
            output.append(contentsOf: scalars[copiedUpTo..<start])
            var address = String.UnicodeScalarView()
            address.append(contentsOf: scalars[start..<end])
            output.append(contentsOf: placeholder(forAddress: String(address).lowercased()).unicodeScalars)
            copiedUpTo = end
            index = end
        }
        output.append(contentsOf: scalars[copiedUpTo...])
        return String(output)
    }

    private func placeholder(forAddress address: String) -> String {
        if let existing = addressPlaceholders[address] { return existing }
        let value = "redacted-\(addressPlaceholders.count + 1)@example.invalid"
        addressPlaceholders[address] = value
        return value
    }

    private static func isLocalPartScalar(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.isASCII {
            let value = scalar.value
            return (48...57).contains(value) || (65...90).contains(value) || (97...122).contains(value)
                || "._%+-'".unicodeScalars.contains(scalar)
        }
        return scalar.properties.isAlphabetic
    }

    private static func isDomainScalar(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.isASCII {
            let value = scalar.value
            return (48...57).contains(value) || (65...90).contains(value) || (97...122).contains(value)
                || scalar == "." || scalar == "-"
        }
        return scalar.properties.isAlphabetic
    }

    // MARK: - Filenames and URLs

    /// `attachment-N.ext`, keeping a short extension; the same N for the same name.
    func redactFilename(_ filename: String) -> String {
        if let existing = filenamePlaceholders[filename] { return existing }
        let ext = (filename as NSString).pathExtension
        let keepsExtension = !ext.isEmpty && ext.count <= 8 && ext.unicodeScalars.allSatisfy { $0.isASCII }
        let value = "attachment-\(filenamePlaceholders.count + 1)" + (keepsExtension ? ".\(ext.lowercased())" : "")
        filenamePlaceholders[filename] = value
        return value
    }

    /// A URL with only its scheme and a short file extension kept. The scheme is read only at
    /// the start of the value and only in its RFC 3986 form (`[a-z][a-z0-9+.-]*:`), so a
    /// protocol-relative or relative URL, or text with a URL later in it, never has its start
    /// copied out as a "scheme".
    func redactURL(_ url: String) -> String {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        if trimmed.isEmpty { return url }
        // An in-document anchor is kept so links still resolve, but not an address in it.
        if trimmed.hasPrefix("#") { return redactAddresses(in: url) }
        if lowered.hasPrefix("cid:") {
            // Kept so inline images still resolve in the report, but an address-shaped
            // Content-ID (`part1.x@sender.example`) gets the placeholder it has everywhere.
            return String(trimmed.prefix(4)) + redactContentID(String(trimmed.dropFirst(4)))
        }
        if lowered.hasPrefix("data:") {
            // The media type and whether it is base64; never its parameters or payload.
            let header = lowered.dropFirst(5).prefix { $0 != "," }
            let mediaType = String(header.prefix { $0 != ";" }.filter {
                $0.isASCII && ($0.isLetter || $0.isNumber || "/+.-".contains($0))
            })
            let encoding = header.contains(";base64") ? ";base64" : ""
            return "data:\(mediaType)\(encoding),REDACTED"
        }
        if lowered.hasPrefix("mailto:") { return "mailto:redacted@example.invalid" }
        if lowered.hasPrefix("tel:") || lowered.hasPrefix("sms:") { return String(lowered.prefix(3)) + ":0" }
        let extensionSuffix = Self.pathExtensionSuffix(of: trimmed)
        if lowered.hasPrefix("//") { return "//redacted.invalid/redacted\(extensionSuffix)" }
        if let scheme = Self.leadingScheme(of: lowered) {
            let rest = lowered.dropFirst(scheme.count + 1)
            return rest.hasPrefix("//")
                ? "\(scheme)://redacted.invalid/redacted\(extensionSuffix)"
                : "\(scheme):redacted"
        }
        return "redacted\(extensionSuffix)"
    }

    /// The scheme at the very start of `value` (`https`, `x-app`), or nil.
    private static func leadingScheme(of value: String) -> String? {
        guard let colon = value.firstIndex(of: ":") else { return nil }
        let candidate = value[..<colon]
        guard let first = candidate.first, first.isASCII, first.isLetter, candidate.count <= 32,
              candidate.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+.-".contains($0)) })
        else { return nil }
        return String(candidate)
    }

    private static func pathExtensionSuffix(of url: String) -> String {
        let path = url.prefix { $0 != "?" && $0 != "#" }
        let lastComponent = path.lastIndex(of: "/").map { path[path.index(after: $0)...] } ?? path[...]
        guard let dot = lastComponent.lastIndex(of: ".") else { return "" }
        let ext = lastComponent[lastComponent.index(after: dot)...]
        guard !ext.isEmpty, ext.count <= 5, ext.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return "" }
        return "." + ext.lowercased()
    }

    /// A Content-ID as the redacted report shows it, in headers, the MIME tree, diagnostics and
    /// `cid:` URLs alike: an address-shaped one (`abc@johns-macbook.local`) becomes the same
    /// placeholder its address gets everywhere, so references still match across the report.
    func redactContentID(_ contentID: String) -> String {
        redactAddresses(in: contentID)
    }

    /// `srcset`: each candidate's URL redacted, its descriptor kept.
    func redactSrcset(_ value: String) -> String {
        value.split(separator: ",", omittingEmptySubsequences: false).map { candidate -> String in
            let trimmed = candidate.trimmingCharacters(in: .whitespaces)
            guard let space = trimmed.firstIndex(where: { $0 == " " || $0 == "\t" }) else {
                return redactURL(trimmed)
            }
            return redactURL(String(trimmed[..<space])) + trimmed[space...]
        }.joined(separator: ", ")
    }

    // MARK: - CSS

    /// `url(…)` values redacted and `@import "…"` strings too; everything else kept.
    func redactCSS(_ css: String) -> String {
        let scalars = Array(css.unicodeScalars)
        var output = String.UnicodeScalarView()
        var index = 0
        while index < scalars.count {
            if Self.matchesIgnoringCase(scalars, at: index, "url(") {
                output.append(contentsOf: scalars[index..<(index + 4)])
                // The value ends at its closing quote when quoted (a `)` inside the quotes, as
                // in `data:image/svg+xml,…rgb(0,0,0)…`, is part of it), else at the first `)`.
                var start = index + 4
                while start < scalars.count, scalars[start] == " " || scalars[start] == "\t" { start += 1 }
                var end = start
                var quote = ""
                if start < scalars.count, scalars[start] == "\"" || scalars[start] == "'" {
                    let quoteScalar = scalars[start]
                    quote = String(quoteScalar)
                    end = start + 1
                    while end < scalars.count, scalars[end] != quoteScalar { end += 1 }
                    var inner = String.UnicodeScalarView()
                    inner.append(contentsOf: scalars[(start + 1)..<end])
                    output.append(contentsOf: (quote + redactURL(String(inner)) + quote).unicodeScalars)
                    end = min(end + 1, scalars.count)
                    // Anything between the closing quote and `)` is dropped with the value.
                    while end < scalars.count, scalars[end] != ")" { end += 1 }
                } else {
                    while end < scalars.count, scalars[end] != ")" { end += 1 }
                    var inner = String.UnicodeScalarView()
                    inner.append(contentsOf: scalars[start..<end])
                    let value = String(inner).trimmingCharacters(in: .whitespaces)
                    output.append(contentsOf: redactURL(value).unicodeScalars)
                }
                index = end
                continue
            }
            if scalars[index] == "\"" || scalars[index] == "'" {
                // A quoted CSS string (`image-set("…")`, `progid:…(src='…')`, a font name): a
                // URL in it is redacted as one, any other string kept.
                let quote = scalars[index]
                var end = index + 1
                while end < scalars.count, scalars[end] != quote { end += 1 }
                var inner = String.UnicodeScalarView()
                inner.append(contentsOf: scalars[(index + 1)..<end])
                let value = String(inner)
                output.append(quote)
                output.append(contentsOf: (Self.looksLikeURL(value) ? redactURL(value) : value).unicodeScalars)
                if end < scalars.count { output.append(quote) }
                index = min(end + 1, scalars.count)
                continue
            }
            if Self.matches(scalars, at: index, "/*") {
                // A comment is the sender's text.
                let end = Self.find(scalars, "*/", from: index + 2) ?? scalars.count
                output.append(contentsOf: "/*".unicodeScalars)
                var comment = String.UnicodeScalarView()
                comment.append(contentsOf: scalars[(index + 2)..<end])
                output.append(contentsOf: maskText(String(comment)).unicodeScalars)
                if end < scalars.count { output.append(contentsOf: "*/".unicodeScalars) }
                index = min(end + 2, scalars.count)
                continue
            }
            if Self.matchesIgnoringCase(scalars, at: index, "@import") {
                output.append(contentsOf: scalars[index..<(index + 7)])
                index += 7
                while index < scalars.count, scalars[index] == " " { output.append(scalars[index]); index += 1 }
                if index < scalars.count, scalars[index] == "\"" || scalars[index] == "'" {
                    let quote = scalars[index]
                    var end = index + 1
                    while end < scalars.count, scalars[end] != quote { end += 1 }
                    var inner = String.UnicodeScalarView()
                    inner.append(contentsOf: scalars[(index + 1)..<end])
                    output.append(quote)
                    output.append(contentsOf: redactURL(String(inner)).unicodeScalars)
                    if end < scalars.count { output.append(quote) }
                    index = min(end + 1, scalars.count)
                }
                continue
            }
            output.append(scalars[index])
            index += 1
        }
        return redactAddresses(in: String(output))
    }

    // MARK: - HTML

    /// The HTML with its text masked, URLs and addresses redacted, and markup kept.
    func redactHTML(_ html: String) -> String {
        let scalars = Array(html.unicodeScalars)
        var output = String.UnicodeScalarView()
        output.reserveCapacity(scalars.count)
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == "<" {
                if Self.matches(scalars, at: index, "<!--") {
                    let end = Self.find(scalars, "-->", from: index + 4) ?? scalars.count
                    output.append(contentsOf: "<!--".unicodeScalars)
                    var comment = String.UnicodeScalarView()
                    comment.append(contentsOf: scalars[(index + 4)..<end])
                    output.append(contentsOf: maskText(String(comment)).unicodeScalars)
                    if end < scalars.count { output.append(contentsOf: "-->".unicodeScalars) }
                    index = min(end + 3, scalars.count)
                    continue
                }
                if Self.matches(scalars, at: index, "<![CDATA[") {
                    let end = Self.find(scalars, "]]>", from: index + 9) ?? scalars.count
                    output.append(contentsOf: "<![CDATA[".unicodeScalars)
                    var content = String.UnicodeScalarView()
                    content.append(contentsOf: scalars[(index + 9)..<end])
                    output.append(contentsOf: maskText(String(content)).unicodeScalars)
                    if end < scalars.count { output.append(contentsOf: "]]>".unicodeScalars) }
                    index = min(end + 3, scalars.count)
                    continue
                }
                if index + 1 < scalars.count, Self.startsTag(scalars[index + 1]) {
                    let tagEnd = Self.tagEnd(scalars, from: index)
                    var tag = String.UnicodeScalarView()
                    tag.append(contentsOf: scalars[index..<tagEnd])
                    let (rewritten, name, isClosing) = redactTag(String(tag))
                    output.append(contentsOf: rewritten.unicodeScalars)
                    index = tagEnd
                    if !isClosing, name == "style" || name == "script" {
                        let foundClose = Self.findIgnoringCase(scalars, "</\(name)", from: index)
                        let close = foundClose ?? scalars.count
                        var content = String.UnicodeScalarView()
                        content.append(contentsOf: scalars[index..<close])
                        // An unclosed `<style>` runs to the end, over the body text after it:
                        // that is masked as text, never kept as CSS.
                        let redacted = name == "style" && foundClose != nil
                            ? redactCSS(String(content))
                            : maskText(String(content))
                        output.append(contentsOf: redacted.unicodeScalars)
                        index = close
                    }
                    continue
                }
            }
            if scalar == "&", let entityEnd = Self.characterReferenceEnd(scalars, from: index) {
                var reference = String.UnicodeScalarView()
                reference.append(contentsOf: scalars[index..<entityEnd])
                output.append(contentsOf: Self.maskedCharacterReference(String(reference)).unicodeScalars)
                index = entityEnd
                continue
            }
            output.append(Self.masked(scalar))
            index += 1
        }
        return String(output)
    }

    /// One tag's source rewritten: attribute values redacted by kind. Returns the tag's
    /// lowercased name and whether it is a closing tag.
    private func redactTag(_ tag: String) -> (String, String, Bool) {
        let scalars = Array(tag.unicodeScalars)
        var output = String.UnicodeScalarView()
        var index = 0
        // "<", optional "/", "!" or "?", then the name.
        output.append(scalars[index]); index += 1
        var isClosing = false
        if index < scalars.count, scalars[index] == "/" || scalars[index] == "!" || scalars[index] == "?" {
            isClosing = scalars[index] == "/"
            output.append(scalars[index]); index += 1
        }
        let nameStart = index
        while index < scalars.count, !Self.isTagNameTerminator(scalars[index]) { index += 1 }
        var nameView = String.UnicodeScalarView()
        nameView.append(contentsOf: scalars[nameStart..<index])
        let name = String(nameView).lowercased()
        output.append(contentsOf: shownTagName(String(nameView), lowered: name).unicodeScalars)

        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r" || scalar == "/" || scalar == ">" {
                output.append(scalar)
                index += 1
                continue
            }
            // Attribute name.
            let attributeStart = index
            while index < scalars.count, !Self.isAttributeNameTerminator(scalars[index]) { index += 1 }
            var attributeView = String.UnicodeScalarView()
            attributeView.append(contentsOf: scalars[attributeStart..<index])
            let attribute = String(attributeView).lowercased()
            output.append(contentsOf: shownAttributeName(String(attributeView), lowered: attribute).unicodeScalars)
            if index == attributeStart {
                // A stray character such as a quote: kept masked, and move on.
                output.append(Self.masked(scalars[index]))
                index += 1
                continue
            }
            // Optional whitespace, "=", whitespace, value.
            var lookahead = index
            while lookahead < scalars.count, scalars[lookahead] == " " || scalars[lookahead] == "\t" { lookahead += 1 }
            guard lookahead < scalars.count, scalars[lookahead] == "=" else { continue }
            output.append(contentsOf: scalars[index...lookahead])
            index = lookahead + 1
            while index < scalars.count, scalars[index] == " " || scalars[index] == "\t" {
                output.append(scalars[index]); index += 1
            }
            guard index < scalars.count else { break }
            var quote: Unicode.Scalar?
            if scalars[index] == "\"" || scalars[index] == "'" {
                quote = scalars[index]
                output.append(scalars[index])
                index += 1
            }
            let valueStart = index
            if let quote {
                while index < scalars.count, scalars[index] != quote { index += 1 }
            } else {
                while index < scalars.count, scalars[index] != " ", scalars[index] != "\t",
                      scalars[index] != "\n", scalars[index] != ">" { index += 1 }
            }
            var valueView = String.UnicodeScalarView()
            valueView.append(contentsOf: scalars[valueStart..<index])
            output.append(contentsOf: redactAttributeValue(String(valueView), attribute: attribute).unicodeScalars)
            if quote != nil, index < scalars.count {
                output.append(scalars[index])
                index += 1
            }
        }
        return (String(output), name, isClosing)
    }

    private func redactAttributeValue(_ value: String, attribute: String) -> String {
        if Self.urlAttributes.contains(attribute) { return redactURL(value) }
        if attribute == "srcset" { return redactSrcset(value) }
        if attribute == "style" { return redactCSS(value) }
        if Self.textAttributes.contains(attribute) { return maskText(value) }
        if Self.looksLikeURL(value) { return redactURL(value) }
        // A structural value that holds markup or a line break swallowed text after a missing
        // closing quote (`class="cell>Dear John…`): mask it as the text it is.
        if Self.structuralAttributes.contains(attribute),
           !value.contains(where: { $0 == "<" || $0 == ">" || $0.isNewline }) {
            return redactAddresses(in: value)
        }
        // Anything else (`data-*`, `ping`, `on*` handlers, a sender's own attribute) is text.
        return maskText(value)
    }

    /// A value that names a URL anywhere in it: a scheme, `www.` or a mail or phone link.
    private static func looksLikeURL(_ value: String) -> Bool {
        let lowered = value.lowercased()
        return lowered.contains("://") || lowered.contains("www.") || lowered.contains("mailto:")
            || lowered.hasPrefix("//") || lowered.hasPrefix("tel:") || lowered.hasPrefix("sms:")
    }

    /// An attribute name as the report shows it: a known one as written, any other masked, so
    /// text a sender wrote inside a tag (or that reads as one) is never copied out.
    private func shownAttributeName(_ name: String, lowered: String) -> String {
        if Self.urlAttributes.contains(lowered) || Self.textAttributes.contains(lowered)
            || Self.structuralAttributes.contains(lowered) || lowered == "srcset" || lowered == "style" {
            return name
        }
        // `data-*` and `aria-*` names are markup by their shape, and known event handlers by
        // name; their values are not. Any other word (`only`, `Ontario`) is the sender's text.
        let isPlainASCIIName = lowered.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == ":" || $0 == ".")
        }
        if isPlainASCIIName, lowered.hasPrefix("data-") || lowered.hasPrefix("aria-") {
            return name
        }
        if Self.eventHandlerAttributes.contains(lowered) { return name }
        return maskText(name)
    }

    /// A tag name as the report shows it: a known element or a namespaced one as written,
    /// any other masked.
    private func shownTagName(_ name: String, lowered: String) -> String {
        if Self.knownElementNames.contains(lowered) { return name }
        // Namespaced Office and SVG markup (`o:p`, `v:roundrect`, `w:sdt`); any other prefix is
        // text that reads as a tag (`<Re:Invoice4411>`).
        if let colon = lowered.firstIndex(of: ":"),
           Self.knownNamespacePrefixes.contains(String(lowered[..<colon])),
           lowered.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == ":" || $0 == "-") }) {
            return name
        }
        return maskText(name)
    }

    // MARK: - Headers

    /// A header's value as the redacted report shows it.
    func redactHeaderValue(name: String, value: String) -> String {
        let lowered = name.lowercased()
        guard Self.structuralHeaderNames.contains(lowered) else { return Self.redactedValue }
        if lowered == "content-type" || lowered == "content-disposition" {
            return redactFilenameParameters(in: value)
        }
        if lowered == "content-location" || lowered == "content-base" { return redactURL(value) }
        if lowered == "content-id" { return redactContentID(value) }
        return redactAddresses(in: value)
    }

    /// `name=`, `filename=` and their RFC 2231 forms replaced by a placeholder.
    private func redactFilenameParameters(in value: String) -> String {
        let (primary, parameters) = RawMIMEHeaderParameters.parse(value)
        var rebuilt = primary
        for key in parameters.keys.sorted() {
            let parameterValue = parameters[key] ?? ""
            // Other parameters (`start=<id@host>`, a boundary) keep their value, but never an
            // address or an address-shaped Content-ID in it.
            let shown = (key == "name" || key == "filename") ? redactFilename(parameterValue) : redactContentID(parameterValue)
            rebuilt += "; \(key)=\"\(shown)\""
        }
        return rebuilt
    }

    // MARK: - Scanning helpers

    private static func startsTag(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "/" || scalar == "!" || scalar == "?" || scalar.properties.isAlphabetic
    }

    private static func isTagNameTerminator(_ scalar: Unicode.Scalar) -> Bool {
        scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r" || scalar == "/" || scalar == ">"
    }

    private static func isAttributeNameTerminator(_ scalar: Unicode.Scalar) -> Bool {
        isTagNameTerminator(scalar) || scalar == "=" || scalar == "\"" || scalar == "'"
    }

    /// The index after the tag that starts at `start`: its `>` outside quotes, or the end.
    private static func tagEnd(_ scalars: [Unicode.Scalar], from start: Int) -> Int {
        var quote: Unicode.Scalar?
        var index = start + 1
        while index < scalars.count {
            let scalar = scalars[index]
            if let open = quote {
                if scalar == open { quote = nil }
            } else if scalar == "\"" || scalar == "'" {
                // Quotes only open inside an attribute value (after `=`), as HTML reads them.
                if previousNonSpace(scalars, before: index) == "=" {
                    quote = scalar
                }
            } else if scalar == ">" {
                return index + 1
            }
            index += 1
        }
        return scalars.count
    }

    private static func previousNonSpace(_ scalars: [Unicode.Scalar], before index: Int) -> Unicode.Scalar? {
        var cursor = index - 1
        while cursor >= 0, scalars[cursor] == " " { cursor -= 1 }
        return cursor >= 0 ? scalars[cursor] : nil
    }

    /// Named references kept as written: spacing, markup escapes and punctuation, which say
    /// nothing of the content. Any other named reference stands for a letter and is masked.
    private static let keptNamedReferences: Set<String> = [
        "nbsp", "amp", "lt", "gt", "quot", "apos", "shy", "zwnj", "zwj", "lrm", "rlm", "ensp",
        "emsp", "thinsp", "hairsp", "ndash", "mdash", "hellip", "laquo", "raquo", "lsquo",
        "rsquo", "sbquo", "ldquo", "rdquo", "bdquo", "bull", "middot", "copy", "reg", "trade",
        "deg", "para", "sect", "dagger", "Dagger", "iexcl", "iquest", "brvbar", "times", "divide"
    ]

    /// A character reference as the redacted report shows it. Text written as references
    /// (`&#1055;&#1088;…`, an address spelt `&#106;&#111;…`) is masked like any other text: a
    /// numeric reference to a letter or digit becomes `x`/`X`/`0`, and a named one not in
    /// `keptNamedReferences` becomes `x`/`X`; spacing and punctuation are kept as written.
    static func maskedCharacterReference(_ reference: String) -> String {
        let body = reference.dropFirst().dropLast()
        if body.hasPrefix("#") {
            let digits = body.dropFirst()
            let value: UInt32?
            if digits.first == "x" || digits.first == "X" {
                value = UInt32(digits.dropFirst(), radix: 16)
            } else {
                value = UInt32(digits, radix: 10)
            }
            guard let value, let decoded = Unicode.Scalar(value) else { return "x" }
            let masked = Self.masked(decoded)
            return masked == decoded ? reference : String(masked)
        }
        if keptNamedReferences.contains(String(body)) { return reference }
        return body.first?.isUppercase == true ? "X" : "x"
    }

    /// `&name;`, `&#123;` or `&#x1F;` starting at `start`: the index after its `;`.
    private static func characterReferenceEnd(_ scalars: [Unicode.Scalar], from start: Int) -> Int? {
        var index = start + 1
        while index < scalars.count, index - start <= 32 {
            let scalar = scalars[index]
            if scalar == ";" { return index > start + 1 ? index + 1 : nil }
            guard scalar == "#" || (scalar.isASCII && scalar.properties.isAlphabetic)
                    || (48...57).contains(scalar.value) else { return nil }
            index += 1
        }
        return nil
    }

    private static func matches(_ scalars: [Unicode.Scalar], at index: Int, _ literal: String) -> Bool {
        let needle = Array(literal.unicodeScalars)
        guard index + needle.count <= scalars.count else { return false }
        for offset in 0..<needle.count where scalars[index + offset] != needle[offset] { return false }
        return true
    }

    private static func matchesIgnoringCase(_ scalars: [Unicode.Scalar], at index: Int, _ literal: String) -> Bool {
        let needle = Array(literal.lowercased().unicodeScalars)
        guard index + needle.count <= scalars.count else { return false }
        for offset in 0..<needle.count {
            let scalar = scalars[index + offset]
            let lowered = (65...90).contains(scalar.value) ? Unicode.Scalar(scalar.value + 32)! : scalar
            if lowered != needle[offset] { return false }
        }
        return true
    }

    private static func find(_ scalars: [Unicode.Scalar], _ literal: String, from start: Int) -> Int? {
        var index = start
        while index < scalars.count {
            if matches(scalars, at: index, literal) { return index }
            index += 1
        }
        return nil
    }

    private static func findIgnoringCase(_ scalars: [Unicode.Scalar], _ literal: String, from start: Int) -> Int? {
        var index = start
        while index < scalars.count {
            if matchesIgnoringCase(scalars, at: index, literal) { return index }
            index += 1
        }
        return nil
    }
}
