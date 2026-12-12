import Foundation
import SwiftSoup

/// Builds the summary card for a web page shared through Safari's Share ▸ Mail: the page's
/// picture, title, opening lines and site, as a messaging app draws a shared link.
///
/// Apple Mail writes such a share as the page's address over the page itself, inside one
/// wrapper:
///
///     <div class="Apple-Mail-URLShareWrapperClass">
///       <blockquote type="cite">
///         <div class="original-url"><a href="https://…">https://…</a></div>
///         <div id="article" class="system exported">   (the reader's copy, when Safari has one)
///           <h1 class="title">…</h1> … <img src="https://…"> … <p>…</p>
///
/// and the chat drew it as the HTML snapshot: the address, then the whole article in tiny
/// serif text (a Thomas Friedman column a sender's father shared, 2026-12-11). The card reads
/// that structure and fetches nothing: the title, picture and paragraph are the ones the
/// sender's own mail carries, and a page whose copy has no reader view still gets a card from
/// what it states of itself (`og:` and `description` metadata) and from the mail's subject,
/// which Safari fills with the page's title.
///
/// Self-gating, like `NetlifyDeployPreviewBuilder`: nil for anything but one shared page, so
/// the pipeline asks it ahead of the classifier's routes. The HTML is scanned once for the
/// wrapper's class before it is parsed. Refused: a reply or forward subject, a wrapper inside
/// quoted history (a reply quoting a share is a conversation about it), more than one wrapper,
/// and an address that is not an absolute http(s) URL. A tap opens the original, as on every
/// card: the mail holds the article as it was shared, which the page itself may not show a
/// reader without a subscription, and its first line is the link.
struct SharedLinkPreviewBuilder {
    /// The class Apple Mail gives a shared page's wrapper.
    static let wrapperClass = "Apple-Mail-URLShareWrapperClass"

    /// A paragraph shorter than this is a byline, a date or a caption, not the article's
    /// opening.
    private static let minimumExcerptLength = 40
    private static let maximumExcerptLength = 280
    private static let maximumNoteLength = 600

    func buildPreview(canonicalHTML: String, subject: String?) -> SharedLinkPreviewModel? {
        guard !PreviewTextUtilities.isReplyOrForwardSubject(PreviewTextUtilities.normalizedComparableText(subject)),
              let document = Self.parsedDocumentIfShared(canonicalHTML) else {
            return nil
        }
        return try? model(from: document, subject: subject)
    }

    /// Whether the HTML is one shared page, by the same structure the card reads (one
    /// wrapper, outside quoted history, with a web address), whatever its subject. The rich
    /// content rule asks it (`RichContentClassifier.hasGenuineRichContent`), so a share of a
    /// plain page, which the rule's counts read as a letter, still reaches its card instead of
    /// a text bubble holding the whole article.
    static func isSharedPage(_ html: String) -> Bool {
        guard let document = parsedDocumentIfShared(html) else { return false }
        return (try? sharedPage(in: document)) != nil
    }

    /// The parsed HTML, only where one scan finds the wrapper's class first: everything else
    /// the pipeline and the classifier ask about is answered without a parse.
    private static func parsedDocumentIfShared(_ html: String) -> Document? {
        guard html.range(of: wrapperClass, options: .caseInsensitive) != nil else { return nil }
        return try? EmailDOMParseAdmission.parseDocument(html)
    }

    /// The share's one wrapper and its page's address, or nil where the mail is not one shared
    /// page.
    private static func sharedPage(in document: Document) throws -> (wrapper: Element, pageURL: URL, host: String)? {
        let wrappers = try document.getElementsByClass(Self.wrapperClass)
        guard wrappers.size() == 1,
              let wrapper = wrappers.first(),
              !Self.isInsideQuotedHistory(wrapper),
              let pageURL = try Self.pageURL(in: wrapper),
              let host = pageURL.host, !host.isEmpty else {
            return nil
        }
        return (wrapper, pageURL, host)
    }

    private func model(from document: Document, subject: String?) throws -> SharedLinkPreviewModel? {
        guard let page = try Self.sharedPage(in: document) else {
            return nil
        }
        let wrapper = page.wrapper
        let pageURL = page.pageURL
        let host = page.host

        let article = try wrapper.select("#article").first()
        let sourceLabel = try Self.metaContent(in: document, properties: ["og:site_name"])
            ?? Self.displayHost(host)
        let title = try Self.title(article: article, wrapper: wrapper, document: document, subject: subject)
            ?? sourceLabel

        return SharedLinkPreviewModel(
            title: title,
            pageURL: pageURL.absoluteString,
            sourceLabel: sourceLabel,
            excerpt: try Self.excerpt(article: article, wrapper: wrapper, document: document),
            imageURL: try Self.imageURL(article: article, wrapper: wrapper, document: document, pageURL: pageURL),
            note: Self.note(in: document, outside: wrapper)
        )
    }

    // MARK: - The share's structure

    /// A wrapper inside a quote is history the sender is answering, not a page they shared.
    /// The share's own `blockquote` is inside its wrapper, so only the wrapper's ancestors are
    /// asked.
    private static func isInsideQuotedHistory(_ wrapper: Element) -> Bool {
        var ancestor = wrapper.parent()
        while let element = ancestor {
            if element.tagNameNormal() == "blockquote" {
                return true
            }
            let className = ((try? element.className()) ?? "").lowercased()
            if className.contains("quote") || className.contains("appleoriginalcontents") {
                return true
            }
            ancestor = element.parent()
        }
        return false
    }

    /// The address on the share's first line, else the `base` Mail writes ahead of the
    /// page, else the wrapper's first link.
    private static func pageURL(in wrapper: Element) throws -> URL? {
        let candidates = [
            try wrapper.select(".original-url a[href]").first()?.attr("href"),
            try wrapper.ownerDocument()?.select("base[href]").first()?.attr("href"),
            try wrapper.select("a[href]").first()?.attr("href")
        ]
        for candidate in candidates {
            if let url = absoluteWebURL(candidate) {
                return url
            }
        }
        return nil
    }

    private static func absoluteWebURL(_ raw: String?, relativeTo base: URL? = nil) -> URL? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              let url = URL(string: raw, relativeTo: base)?.absoluteURL,
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return url
    }

    private static func displayHost(_ host: String) -> String {
        let lowercased = host.lowercased()
        return lowercased.hasPrefix("www.") ? String(lowercased.dropFirst(4)) : lowercased
    }

    // MARK: - The page's fields

    private static func title(article: Element?, wrapper: Element, document: Document, subject: String?) throws -> String? {
        if let article, let title = oneLine(try article.select("h1.title").first()?.text()) {
            return title
        }
        if let title = try metaContent(in: document, properties: ["og:title", "twitter:title"]) {
            return title
        }
        if let title = oneLine(try (article ?? wrapper).select("h1").first()?.text()) {
            return title
        }
        return oneLine(subject)
    }

    private static func excerpt(article: Element?, wrapper: Element, document: Document) throws -> String? {
        if let article, let paragraph = try firstSubstantialParagraph(in: article) {
            return paragraph
        }
        if let description = try metaContent(
            in: document,
            properties: ["og:description", "twitter:description", "description"]
        ) {
            return capped(description, to: maximumExcerptLength)
        }
        return try firstSubstantialParagraph(in: wrapper)
    }

    private static func firstSubstantialParagraph(in element: Element) throws -> String? {
        for paragraph in try element.select("p").array() {
            guard let text = oneLine(try paragraph.text()), text.count >= minimumExcerptLength else {
                continue
            }
            return capped(text, to: maximumExcerptLength)
        }
        return nil
    }

    /// The page's stated picture, else the first picture of its article (or, with no reader
    /// copy, of the wrapper) that is not a pixel. A relative address is the page's.
    private static func imageURL(article: Element?, wrapper: Element, document: Document, pageURL: URL) throws -> String? {
        if let stated = try metaContent(in: document, properties: ["og:image", "og:image:url", "twitter:image"]),
           let url = absoluteWebURL(stated, relativeTo: pageURL) {
            return url.absoluteString
        }
        for image in try (article ?? wrapper).select("img[src]").array() {
            if isTinyImage(image) {
                continue
            }
            if let url = absoluteWebURL(try image.attr("src"), relativeTo: pageURL) {
                return url.absoluteString
            }
        }
        return nil
    }

    private static func isTinyImage(_ image: Element) -> Bool {
        let width = Int((try? image.attr("width")) ?? "")
        let height = Int((try? image.attr("height")) ?? "")
        if let width, width < 48 { return true }
        if let height, height < 48 { return true }
        return false
    }

    /// The first non-empty `content` of a `meta` naming one of `properties` in its `property`
    /// or `name`, in the order given.
    private static func metaContent(in document: Document, properties: [String]) throws -> String? {
        let metas = try document.select("meta[content]").array()
        guard !metas.isEmpty else { return nil }
        for property in properties {
            for meta in metas {
                let key = ((try? meta.attr("property")).flatMap { $0.isEmpty ? nil : $0 }
                    ?? (try? meta.attr("name")) ?? "").lowercased()
                guard key == property, let content = oneLine(try meta.attr("content")) else {
                    continue
                }
                return content
            }
        }
        return nil
    }

    // MARK: - The sender's note

    /// What the sender wrote outside the shared page (Mail puts the cursor above it), without
    /// a "Sent from my iPhone" line. Nil where there is nothing else.
    private static func note(in document: Document, outside wrapper: Element) -> String? {
        let text = EmailDOMTextExtractor.paragraphAwareText(from: document) { element in
            element === wrapper || ["head", "style", "script", "title"].contains(element.tagNameNormal())
        }
        let lines = text
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\u{200B}", with: "")
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.lowercased().hasPrefix("sent from my ") }
        let note = lines
            .joined(separator: "\n")
            .replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return note.isEmpty ? nil : capped(note, to: maximumNoteLength)
    }

    // MARK: - Text

    /// The text on one line, its whitespace collapsed; nil where nothing is left.
    private static func oneLine(_ text: String?) -> String? {
        guard let text else { return nil }
        let collapsed = text
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        return collapsed.isEmpty ? nil : collapsed
    }

    private static func capped(_ text: String, to length: Int) -> String {
        guard text.count > length else { return text }
        let prefix = text.prefix(length)
        let cut = prefix.lastIndex(where: { $0.isWhitespace }) ?? prefix.endIndex
        return String(prefix[..<cut]).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }
}
