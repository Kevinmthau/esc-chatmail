import Foundation
import SwiftSoup

enum HTMLDisplayPurpose: String, CaseIterable, Sendable {
    case preview
    case original
}

/// How `HTMLDisplayWrapper` injects its `<head>` styles into a document that already has structure.
enum HTMLHeadInjectionSerialization: Sendable {
    /// Parse + re-serialize with SwiftSoup, falling back to string insertion (legacy behavior).
    case domPreferred
    /// Skip SwiftSoup entirely and insert the injected head via cheap string surgery, falling back
    /// to the partial-document template when no insertion point is found. Used on the full-reader
    /// open path, where a SwiftSoup `parse` per open is unnecessary work (50–200ms on large
    /// newsletters) for a document we only need to splice a `<head>` block into.
    case stringOnly
}

/// Wraps HTML content for display in WebView with proper styling and security
/// Designed to match Apple Mail's rendering behavior as closely as possible
struct HTMLDisplayWrapper {
    /// The one Content-Security-Policy every wrapped email carries, for both wrapper templates
    /// (architecture review 2026-11, `web-content-rendering#5`: two copies of it had to be kept
    /// equal by hand). It forbids scripts, plugins, frames, external style sheets, form posts and a
    /// `<base>`. It says nothing about images, fonts or media, deliberately: what the CSP may change
    /// there (an `img-src`, `default-src 'none'`, `upgrade-insecure-requests`) changes which images
    /// an email shows, which is the image-consent decision, not made yet. Loopback and LAN hosts are
    /// kept out by WebKit's rule list instead (`EmailWebContentNetworkRuleSource`), which a CSP
    /// cannot do: it has no way to name a private address range.
    static let contentSecurityPolicy = "script-src 'none'; object-src 'none'; frame-src 'none'; style-src 'unsafe-inline'; form-action 'none'; base-uri 'none';"

    static let contentSecurityPolicyMetaTag = #"<meta http-equiv="Content-Security-Policy" content="\#(contentSecurityPolicy)">"#

    /// The reader's text for an email that sets none on its root: this platform's by default.
    let originalFallbackTypography: OriginalEmailFallbackTypography

    init(originalFallbackTypography: OriginalEmailFallbackTypography = .current) {
        self.originalFallbackTypography = originalFallbackTypography
    }

    static let minimumFixedLayoutViewportWidth = 376
    static let maximumResponsiveLayoutViewportWidth = 480
    static let maximumFixedLayoutViewportWidth = 900

    /// Fallback colors for the wrapper-owned surface.
    ///
    /// These colors should not be treated as an instruction to rewrite authored
    /// email colors. They are the background/text defaults used when the email
    /// leaves parts of the document unstyled.
    struct Theme: Equatable, Sendable {
        let backgroundColorHex: String
        let textColorHex: String
    }

    /// Returns the wrapper fallback theme for a display purpose.
    ///
    /// Preview rendering follows the app appearance so chat cards remain readable
    /// in dark mode, except for an email that sets colors of its own, which is wrapped with the
    /// light theme there too (`HTMLPreviewPage`). Original-email rendering deliberately returns the light theme
    /// for both system appearances to preserve authored colors and layout intent.
    static func theme(
        isDarkMode: Bool,
        displayPurpose: HTMLDisplayPurpose
    ) -> Theme {
        switch (displayPurpose, isDarkMode) {
        case (.preview, false):
            return Theme(backgroundColorHex: "#f2f2f7", textColorHex: "#000000")
        case (.preview, true):
            return Theme(backgroundColorHex: "#1c1c1e", textColorHex: "#ffffff")
        case (.original, false):
            return Theme(backgroundColorHex: "#ffffff", textColorHex: "#000000")
        case (.original, true):
            // Full-message rendering should preserve authored colors instead of forcing
            // the document onto a dark surface that many emails were never designed for.
            return Theme(backgroundColorHex: "#ffffff", textColorHex: "#000000")
        }
    }

    /// Wraps HTML content with full HTML document structure and styling
    /// Note: HTML should already be sanitized by HTMLSanitizerService.sanitize() before calling this
    func wrapHTMLForDisplay(
        _ html: String,
        isDarkMode: Bool,
        displayPurpose: HTMLDisplayPurpose = .preview,
        headSerialization: HTMLHeadInjectionSerialization = .domPreferred,
        fallbackTypographyWhenUnset: Bool = false
    ) -> String {
        // Content is pre-sanitized by HTMLSanitizerService, so we just wrap it
        let sanitized = html
        // Nil where the app's appearance decides nothing: a light app, and the full reader, which
        // is light in both.
        let darkModePage = isDarkMode && displayPurpose == .preview
            ? HTMLPreviewPage.inDarkMode(for: sanitized)
            : nil
        let theme = Self.theme(isDarkMode: isDarkMode && darkModePage != .light, displayPurpose: displayPurpose)
        // On every light page: a preview's in either appearance, and the reader's.
        let keepsEmailPage = (darkModePage ?? .light) == .light && HTMLPreviewPage.setsPageBackground(sanitized)
        let fallbackTypographyCSS = originalFallbackTypographyCSSIfNeeded(
            for: sanitized,
            displayPurpose: displayPurpose,
            fallbackTypographyWhenUnset: fallbackTypographyWhenUnset
        )

        // Check if HTML already has a complete document structure
        let hasDoctype = html.lowercased().contains("<!doctype")
        let hasHtmlTag = html.lowercased().contains("<html")

        // If the email already has a full HTML structure, inject our styles minimally
        if hasDoctype || hasHtmlTag {
            return wrapExistingDocument(
                sanitized,
                darkModePage: darkModePage,
                keepsEmailPage: keepsEmailPage,
                theme: theme,
                displayPurpose: displayPurpose,
                fallbackTypographyCSS: fallbackTypographyCSS,
                headSerialization: headSerialization
            )
        }

        // For partial HTML (no document structure), wrap with our template
        return wrapPartialHTML(
            sanitized,
            darkModePage: darkModePage,
            keepsEmailPage: keepsEmailPage,
            theme: theme,
            displayPurpose: displayPurpose,
            fallbackTypographyCSS: fallbackTypographyCSS
        )
    }

    /// Wraps HTML that already has document structure - inject styles without breaking existing layout
    private func wrapExistingDocument(
        _ html: String,
        darkModePage: HTMLPreviewPage?,
        keepsEmailPage: Bool,
        theme: Theme,
        displayPurpose: HTMLDisplayPurpose,
        fallbackTypographyCSS: String,
        headSerialization: HTMLHeadInjectionSerialization = .domPreferred
    ) -> String {
        // Inject our viewport meta, CSP, and minimal styles into the existing document
        // This preserves the email's original <style> tags and media queries

        let originalColorSchemeHead = colorSchemeHead(for: displayPurpose)
        let originalColorSchemeCSS = colorSchemeCSS(for: displayPurpose)
        let viewportMetaTag = viewportMetaTag(for: displayPurpose, html: html)

        let injectedHead = """
        \(darkModePage == .light ? HTMLPreviewPage.lightPageMarker : "")
        \(viewportMetaTag)
        \(originalColorSchemeHead)
        \(Self.contentSecurityPolicyMetaTag)
        <style id="esc-mail-styles">
            /* Minimal resets - don't override email's own styles */
            html {
                -webkit-text-size-adjust: 100%;
                \(rootBackgroundCSS(for: darkModePage, keepsEmailPage: keepsEmailPage, html: html, displayPurpose: displayPurpose, theme: theme))
                \(originalColorSchemeCSS)
            }
            body {
                margin: 0;
                padding: 8px;
                \(keepsEmailPage ? "" : "background-color: \(theme.backgroundColorHex);")
                /* Text that cannot fit its line breaks at the edge, as Apple Mail's does and
                   the partial template's already did. Without it one unbreakable run set the
                   page's width: a newsletter's 1,460 non-breaking spaces (2026-12-07,
                   `HTMLDisplayWrapperOverflowWrapTests`) made a 402-point iPhone page 1,647
                   points wide, and the reader showed its column in the left two fifths. Text
                   that fits is unchanged. */
                overflow-wrap: break-word;
                \(fallbackTypographyCSS)
            }
            /* Only constrain images that would overflow */
            img {
                max-width: 100%;
            }
            \(imageHeightRuleCSS(for: displayPurpose))
            /* Allow tables to shrink but don't force width */
            table {
                max-width: 100%;
            }
            \(linkCSS(for: displayPurpose))
            \(darkModeCSS(for: darkModePage, textColor: theme.textColorHex))
        </style>
        """

        // The full-reader open path opts out of the SwiftSoup parse/serialize round-trip and splices
        // the head in by string surgery instead; the DOM path stays the default for previews and any
        // caller that wants normalized output.
        if headSerialization == .domPreferred,
           let wrapped = wrapExistingDocumentWithDOM(
               html,
               injectedHead: injectedHead
           ) {
            return wrapped
        }

        if var result = injectHeadByStringSurgery(into: html, injectedHead: injectedHead) {
            // Ensure we have a proper doctype
            if !result.lowercased().contains("<!doctype") {
                result = "<!DOCTYPE html>\n" + result
            }
            return result
        }

        // No <head>/<html> insertion point was found. On the string-only path, render the document
        // body inside our partial template so the viewport/CSP/styles are still applied instead of
        // returning raw, unstyled HTML.
        if headSerialization == .stringOnly {
            return wrapPartialHTML(
                html,
                darkModePage: darkModePage,
                keepsEmailPage: keepsEmailPage,
                theme: theme,
                displayPurpose: displayPurpose,
                fallbackTypographyCSS: fallbackTypographyCSS
            )
        }

        // Legacy fallback: keep the original markup, just guarantee a doctype.
        var result = html
        if !result.lowercased().contains("<!doctype") {
            result = "<!DOCTYPE html>\n" + result
        }
        return result
    }

    /// Inserts `injectedHead` into an existing document via string surgery, returning the modified
    /// HTML when an insertion point was found and `nil` otherwise (so callers can choose a fallback).
    private func injectHeadByStringSurgery(into html: String, injectedHead: String) -> String? {
        var result = html

        if let headRange = openingTagRange(named: "head", in: result) {
            result.insert(contentsOf: "\n" + injectedHead + "\n", at: headRange.upperBound)
            return result
        }

        if let htmlRange = openingTagRange(named: "html", in: result) {
            result.insert(contentsOf: "\n<head>\n" + injectedHead + "\n</head>\n", at: htmlRange.upperBound)
            return result
        }

        return nil
    }

    /// The first `<tagName …>` start tag, outside comments and raw-text elements. Also finds the
    /// preview's `<body>` (`HTMLPreviewBodyFloor`).
    func openingTagRange(named tagName: String, in html: String) -> Range<String.Index>? {
        var index = html.startIndex

        while let tagStart = html[index...].firstIndex(of: "<") {
            let afterOpen = html.index(after: tagStart)
            guard afterOpen < html.endIndex else {
                return nil
            }

            if html[afterOpen...].hasPrefix("!--") {
                guard let commentEnd = html[afterOpen...].range(of: "-->")?.upperBound else {
                    return nil
                }
                index = commentEnd
                continue
            }

            if html[afterOpen] == "!" || html[afterOpen] == "?" || html[afterOpen] == "/" {
                guard let tagEnd = tagEndIndex(in: html, from: afterOpen) else {
                    return nil
                }
                index = html.index(after: tagEnd)
                continue
            }

            guard html[afterOpen].isLetter else {
                index = afterOpen
                continue
            }

            var nameEnd = afterOpen
            while nameEnd < html.endIndex, isTagNameCharacter(html[nameEnd]) {
                nameEnd = html.index(after: nameEnd)
            }

            guard let tagEnd = tagEndIndex(in: html, from: nameEnd) else {
                return nil
            }

            let name = String(html[afterOpen..<nameEnd]).lowercased()
            let range = tagStart..<html.index(after: tagEnd)
            if name == tagName.lowercased() {
                return range
            }

            if isRawTextElement(name),
               let afterClosingTag = indexAfterClosingRawTextElement(named: name, in: html, after: range.upperBound) {
                index = afterClosingTag
            } else {
                index = range.upperBound
            }
        }

        return nil
    }

    private func tagEndIndex(in html: String, from startIndex: String.Index) -> String.Index? {
        var index = startIndex
        var quote: Character?

        while index < html.endIndex {
            let character = html[index]
            if let currentQuote = quote {
                if character == currentQuote {
                    quote = nil
                }
                index = html.index(after: index)
                continue
            }

            if character == "\"" || character == "'" {
                quote = character
            } else if character == ">" {
                return index
            }
            index = html.index(after: index)
        }

        return nil
    }

    private func indexAfterClosingRawTextElement(
        named tagName: String,
        in html: String,
        after startIndex: String.Index
    ) -> String.Index? {
        var index = startIndex
        let closingPrefix = "</\(tagName)"

        while let range = html.range(
            of: closingPrefix,
            options: .caseInsensitive,
            range: index..<html.endIndex
        ) {
            let nameEnd = range.upperBound
            if nameEnd < html.endIndex, isTagNameCharacter(html[nameEnd]) {
                index = nameEnd
                continue
            }

            guard let tagEnd = tagEndIndex(in: html, from: nameEnd) else {
                return nil
            }
            return html.index(after: tagEnd)
        }

        return nil
    }

    private func isRawTextElement(_ tagName: String) -> Bool {
        tagName == "script" || tagName == "style" || tagName == "textarea" || tagName == "title"
    }

    private func isTagNameCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "-" || character == ":" || character == "_"
    }

    private func wrapExistingDocumentWithDOM(
        _ html: String,
        injectedHead: String
    ) -> String? {
        do {
            // Refused for nesting too deep to parse safely
            // (`EmailDOMParseAdmission`); the caller then wraps the string.
            let document = try EmailDOMParseAdmission.parseDocument(html)
            document.outputSettings().prettyPrint(pretty: false)

            let head = try existingOrInsertedHead(in: document)
            try head.prepend("\n" + injectedHead + "\n")

            var result = normalizeSerializedHeadHTML(try document.outerHtml())
            result = preserveOriginalDoctypeCasing(in: result, originalHTML: html)
            if !result.lowercased().contains("<!doctype") {
                result = "<!DOCTYPE html>\n" + result
            }
            return result
        } catch {
            return nil
        }
    }

    private func existingOrInsertedHead(in document: Document) throws -> Element {
        if let head = document.head() {
            return head
        }

        if let htmlElement = try document.select("html").first() {
            return try htmlElement.prependElement("head")
        }

        return try document.prependElement("head")
    }

    private func normalizeSerializedHeadHTML(_ html: String) -> String {
        html.replacingOccurrences(
            of: #"<meta\b([^>]*)\s/>"#,
            with: #"<meta$1>"#,
            options: .regularExpression
        )
    }

    private func preserveOriginalDoctypeCasing(in wrappedHTML: String, originalHTML: String) -> String {
        guard let originalRange = originalHTML.range(of: "<!doctype", options: .caseInsensitive),
              let wrappedRange = wrappedHTML.range(of: "<!doctype", options: .caseInsensitive) else {
            return wrappedHTML
        }

        var restored = wrappedHTML
        restored.replaceSubrange(wrappedRange, with: originalHTML[originalRange])
        return restored
    }

    /// Wraps partial HTML (no document structure) with our full template
    private func wrapPartialHTML(
        _ html: String,
        darkModePage: HTMLPreviewPage?,
        keepsEmailPage: Bool,
        theme: Theme,
        displayPurpose: HTMLDisplayPurpose,
        fallbackTypographyCSS: String
    ) -> String {
        let originalColorSchemeHead = colorSchemeHead(for: displayPurpose)
        let originalColorSchemeCSS = colorSchemeCSS(for: displayPurpose)
        let viewportMetaTag = viewportMetaTag(for: displayPurpose, html: html)

        return """
        <!DOCTYPE html>
        <html>
        <head>
            <meta charset="UTF-8">
            \(darkModePage == .light ? HTMLPreviewPage.lightPageMarker : "")
            \(viewportMetaTag)
            \(originalColorSchemeHead)
            \(Self.contentSecurityPolicyMetaTag)
            <style>
                * {
                    box-sizing: border-box;
                }
                html {
                    -webkit-text-size-adjust: 100%;
                    \(rootBackgroundCSS(for: darkModePage, keepsEmailPage: keepsEmailPage, html: html, displayPurpose: displayPurpose, theme: theme))
                    \(originalColorSchemeCSS)
                }
                body {
                    \(keepsEmailPage ? "" : "color: \(theme.textColorHex);")
                    \(keepsEmailPage ? "" : "background-color: \(theme.backgroundColorHex);")
                    padding: 8px;
                    margin: 0;
                    word-wrap: break-word;
                    \(fallbackTypographyCSS)
                }
                /* Constrain images without breaking layout */
                img {
                    max-width: 100%;
                    border: 0;
                }
                \(imageHeightRuleCSS(for: displayPurpose))
                /* Allow tables to shrink but preserve intentional widths */
                table {
                    max-width: 100%;
                    border-collapse: collapse;
                }
                \(linkCSS(for: displayPurpose))
                /* Text wrapping */
                div, td, th, p {
                    overflow-wrap: break-word;
                    word-break: break-word;
                }
                td, th {
                    vertical-align: top;
                }
                \(darkModeCSS(for: darkModePage, textColor: theme.textColorHex))
            </style>
        </head>
        <body>
            \(html)
        </body>
        </html>
        """
    }

    private func originalFallbackTypographyCSSIfNeeded(
        for html: String,
        displayPurpose: HTMLDisplayPurpose,
        fallbackTypographyWhenUnset: Bool
    ) -> String {
        guard shouldApplyOriginalFallbackTypography(
            to: html,
            displayPurpose: displayPurpose,
            fallbackTypographyWhenUnset: fallbackTypographyWhenUnset
        ) else {
            return ""
        }

        // Fragment-style emails often omit any font declaration and rely on the mail client's
        // default body typography. Match Apple Mail more closely here instead of falling back
        // to WKWebView's default serif font, at the platform's body size
        // (`OriginalEmailFallbackTypography`).
        return originalFallbackTypography.bodyDeclarations
    }

    private func shouldApplyOriginalFallbackTypography(
        to html: String,
        displayPurpose: HTMLDisplayPurpose,
        fallbackTypographyWhenUnset: Bool
    ) -> Bool {
        // Chat previews leave the flag off. The reader always asks, and the Forward card does
        // too: its note is drawn under the sheet's system text, and WebKit's serif default
        // does not match it.
        guard displayPurpose == .original || fallbackTypographyWhenUnset else {
            return false
        }

        return !documentDefinesOriginalTypography(in: html)
    }

    private func documentDefinesOriginalTypography(in html: String) -> Bool {
        RootTypographyDetector.containsAuthoredTypography(in: html)
    }

    private func colorSchemeHead(for displayPurpose: HTMLDisplayPurpose) -> String {
        guard displayPurpose == .original else {
            return ""
        }

        return """
        <meta name="color-scheme" content="light">
        <meta name="supported-color-schemes" content="light">
        """
    }

    private func colorSchemeCSS(for displayPurpose: HTMLDisplayPurpose) -> String {
        guard displayPurpose == .original else {
            return ""
        }

        return "color-scheme: light;"
    }

    private func viewportMetaTag(for displayPurpose: HTMLDisplayPurpose, html: String) -> String {
        switch displayPurpose {
        case .preview:
            return #"<meta name="viewport" content="width=device-width, initial-scale=1.0, shrink-to-fit=no, user-scalable=yes">"#
        case .original:
            // Some marketing emails still rely on WebKit's initial shrink-to-fit behavior for
            // legacy fixed-width sections that intentionally do not stack on mobile.
            if let fixedWidth = EmailLayoutDetector.originalFixedLayoutViewportWidth(in: html) {
                return #"<meta name="viewport" content="width=\#(fixedWidth), user-scalable=yes">"#
            }
            return #"<meta name="viewport" content="width=device-width, initial-scale=1.0, user-scalable=yes">"#
        }
    }

    private func linkCSS(for displayPurpose: HTMLDisplayPurpose) -> String {
        guard displayPurpose == .preview else {
            return ""
        }

        return """
        /* Preview cards should inherit surrounding text styling. */
        a {
            color: inherit;
            text-decoration: inherit;
        }
        """
    }

    /// Keep overflowing images proportional while preserving TicketSource's dimensioned layout
    /// spacers. `:where` keeps the original rule at `img` specificity so authored CSS still wins.
    private func imageHeightRuleCSS(for displayPurpose: HTMLDisplayPurpose) -> String {
        let selector: String
        switch displayPurpose {
        case .preview:
            selector = "img"
        case .original:
            selector = #"img:not(:where([src*="/images/blank.png" i][alt="blank" i][width][height]))"#
        }

        return """
        \(selector) {
            height: auto;
        }
        """
    }

    /// The root's own background. Left out where the email gives its page one (`keepsEmailPage`),
    /// and in dark mode for any email that sets colors: the body's then fills the whole card or
    /// screen, as it does in a browser, and not only as far as a short email reaches. An email
    /// authored dark would otherwise end in a band of the light page.
    ///
    /// `keepsEmailPage` leaves the body's background out too, and the partial template's text
    /// color. A rule of ours beats a `bgcolor` or `text` attribute, and one for `body` covers a
    /// background on `html` and stops a color set there: `<body bgcolor="#000000" text="#ffffff">`
    /// was white text on the light page, and black on black with the background alone left out.
    ///
    /// A preview whose page is a picture keeps it: the body's background would move to the canvas,
    /// which the preview's scaling does not shrink, and the picture was twice its size.
    ///
    /// On the dark page it beats the email's own rules: that email sets no color, and an old CSS
    /// reset that clears `html` and `body` left its light text on the white behind a snapshot.
    private func rootBackgroundCSS(
        for darkModePage: HTMLPreviewPage?,
        keepsEmailPage: Bool,
        html: String,
        displayPurpose: HTMLDisplayPurpose,
        theme: Theme
    ) -> String {
        if keepsEmailPage, displayPurpose == .preview, HTMLPreviewPage.paintsPageWithAPicture(html) {
            return "background-color: \(theme.backgroundColorHex);"
        }
        switch darkModePage {
        case .light, .darkWithOwnStyles:
            return ""
        case .dark:
            return "background-color: \(theme.backgroundColorHex) !important;"
        case nil:
            return keepsEmailPage ? "" : "background-color: \(theme.backgroundColorHex);"
        }
    }

    /// The text color of a preview in dark mode (`HTMLPreviewPage`).
    private func darkModeCSS(for darkModePage: HTMLPreviewPage?, textColor: String) -> String {
        // A default the email's own rules beat, for text in any element or in none. Tables in a
        // document with no doctype do not inherit the body's color by themselves.
        let inheritedText = """
        body {
            color: \(textColor);
        }
        table {
            color: inherit;
        }
        """
        switch darkModePage {
        case .dark:
            // Only for an email that sets no color anywhere: this beats a color set on an
            // element's parent, which it would inherit, and one set by a class.
            return """
            \(inheritedText)
            /* Dark mode: only override text color if not already specified */
            p:not([style*="color"]),
            span:not([style*="color"]),
            div:not([style*="color"]),
            td:not([style*="color"]),
            th:not([style*="color"]),
            li:not([style*="color"]) {
                color: \(textColor);
            }
            """
        case .darkWithOwnStyles:
            return inheritedText
        case .light, nil:
            return ""
        }
    }
}
