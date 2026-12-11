import Foundation

/// A web page shared through Safari's Share ▸ Mail on an iPhone (X-Mailer "iPhone Mail
/// (24B156)"), in the structure Apple Mail wrote for a newspaper column a sender shared on
/// 2026-12-10: the `base` and `meta` Mail puts ahead of the page, the URL-share wrapper, the
/// quoted address line, and Safari's reader copy (`#article`, its `h1.title`, a `picture` with
/// a 600×750 lead image, a caption, then paragraphs). The structure, classes and attributes
/// are the mail's; the site, address, headline, picture and every word of text are made up.
enum SharedLinkFixture {
    static let pageURL = "https://www.example-times.com/2026/12/10/opinion/harbor-bridge-vote.html?emc=edit_nl_20261210&nl=columnist"
    static let imageURL = "https://static.example-times.com/images/2026/12/10/harbor-bridge-articleLarge.jpg?quality=75&auto=avif"
    static let subject = "Opinion | The Harbor Bridge Vote Is Over - The Example Times"
    static let headline = "The Harbor Bridge Vote Is Over"
    static let openingParagraph = "And so, after three years of hearings, the city council finally voted on the harbor bridge, and the result surprised almost everyone who had followed the debate."

    /// The shared page, with `note` (HTML) written above the wrapper where Mail leaves the
    /// cursor.
    static func html(note: String = "", wrapperPrefix: String = "", wrapperSuffix: String = "") -> String {
        let escapedURL = pageURL.replacingOccurrences(of: "&", with: "&amp;")
        let escapedImageURL = imageURL.replacingOccurrences(of: "&", with: "&amp;")
        return """
        <html class="apple-mail-supports-explicit-dark-mode"><head><meta http-equiv="content-type" content="text/html; charset=utf-8"></head><body dir="auto">\(note)<div dir="ltr">\u{FEFF}<base href="\(escapedURL)"><meta http-equiv="content-type" content="text/html; charset=utf-8"><base href="\(escapedURL)">\(wrapperPrefix)<div class="Apple-Mail-URLShareWrapperClass" style="position: relative !important;"><blockquote type="cite" style="border-left-style: none; color: inherit; padding: inherit; margin: inherit;"><div><div class="original-url"><a href="\(escapedURL)">\(escapedURL)</a><br><br></div><div id="article" role="article" class="system exported">
                <!-- This node will contain a number of div.page. -->
            <div class="page"><h1 class="title">\(headline)</h1><div class="metadata singleline"><time datetime="2026-12-10T15:25:33-05:00" class="date">Dec. 10, 2026</time></div><header><div data-testid="imageblock-wrapper"><figure aria-label="media" role="group"><div data-testid="imageContainer-children-Image"><picture><source media="(max-width: 599px) and (min-device-pixel-ratio: 3)" srcset="https://static.example-times.com/images/2026/12/10/harbor-bridge-mobile.jpg?width=1800" data-unique-identifier=""><img alt="The harbor bridge at dusk." src="\(escapedImageURL)" srcset="\(escapedImageURL) 600w" decoding="async" width="600" height="750" data-unique-identifier=""></picture></div><figcaption data-testid="photoviewer-children-ImageCaption"><span><span><span aria-hidden="false">Photo by A. Photographer</span></span></span></figcaption></figure></div></header><section name="articleBody" data-paywall-inert=""><div data-testid="companionColumn-0"><div><p>\(openingParagraph)</p><p>The second paragraph says more about the <a href="https://news.example.org/bridge-hearings/" rel="noopener noreferrer" target="_blank">hearings</a> and what comes next for the harbor.</p></div></div></section><div data-paywall-inert=""><div><p>A. Columnist writes about cities. <a href="https://social.example/columnist" rel="noopener noreferrer" target="_blank">@columnist</a></p></div></div></div></div></div></blockquote></div>\(wrapperSuffix)<br><br><style id="print"></style></div></body></html>
        """
    }
}
