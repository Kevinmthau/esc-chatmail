import Foundation

/// Decides whether an email's HTML is genuine rich content (newsletters,
/// receipts, transactional templates) that should render as an HTML preview,
/// rather than a personal message whose signature cruft merely looks rich.
/// A person writing "Dear Kevin, attached is your invoice — let us know if
/// you have any questions" stays a bubble: the statement around that letter
/// is the document, not the message.
enum RichContentClassifier {
    /// Runs the chat-bubble HTML cleanup chain first so quoted history and
    /// signatures do not count toward the classification.
    static func hasGenuineRichContentAfterCleanup(_ html: String) -> Bool {
        let cleanup = ChatBubbleTextProcessor.cleanedHTMLForProcessing(html)
        return hasGenuineRichContent(cleanup.html)
    }

    /// Determines if HTML contains genuine rich content (newsletters, receipts) vs personal email signature cruft
    /// Personal emails can have elaborate signatures (logo + headshot + 6-8 social icons + layout tables)
    /// Newsletters and marketing emails have many elements AND substantial text content
    static func hasGenuineRichContent(_ html: String) -> Bool {
        // Apple Mail injects "apple-rich-link" previews (tables, role="button", inline images) for regular
        // person-to-person emails that contain a URL. Treat those blocks as non-rich to avoid routing
        // personal messages into the HTML preview path.
        let htmlForAnalysis = stripAppleRichLinkPreviews(from: html)
        let lowercased = htmlForAnalysis.lowercased()

        // Always rich: video/iframe/embed/object (inline PDFs, videos, embedded content)
        if ClassifierNeedleSearch.contains(in: lowercased, "<video") || ClassifierNeedleSearch.contains(in: lowercased, "<iframe") ||
           ClassifierNeedleSearch.contains(in: lowercased, "<object") || ClassifierNeedleSearch.contains(in: lowercased, "<embed") {
            return true
        }

        // Count elements to distinguish signature cruft from actual rich content
        // Single-pass counting for better performance
        let (imgCount, tableCount, cidCount, linkCount) = countHTMLElements(htmlForAnalysis)

        // Newsletter indicators that imply rich content even when there are few images/tables.
        // Computed early so simple div-wrapped content can still detect transactional/newsletter patterns.
        let hasNewsletterIndicators = ClassifierNeedleSearch.contains(in: lowercased, "unsubscribe") ||
                                       ClassifierNeedleSearch.contains(in: lowercased, "view in browser") ||
                                       ClassifierNeedleSearch.contains(in: lowercased, "email preferences") ||
                                       ClassifierNeedleSearch.contains(in: lowercased, "privacy policy") ||
                                       ClassifierNeedleSearch.contains(in: lowercased, "manage preferences") ||
                                       ClassifierNeedleSearch.contains(in: lowercased, "update your preferences")

        // A named person's cover letter stays a bubble even when the firm's statement
        // is inlined as tables and images, and even when a confidentiality block is a
        // `<footer>`. A generic salutation, a do-not-reply notice, and a newsletter
        // footer do not take this exit. Checked before the semantic-tag rule so that
        // footer does not force the card.
        let textContent = approximateTextContent(from: htmlForAnalysis)
        if !hasNewsletterIndicators && isPersonalCoverLetter(textContent) {
            return false
        }

        // Always rich: semantic HTML5 elements indicating structured content
        if ClassifierNeedleSearch.contains(in: lowercased, "<article") || ClassifierNeedleSearch.contains(in: lowercased, "<section") ||
           ClassifierNeedleSearch.contains(in: lowercased, "<header") || ClassifierNeedleSearch.contains(in: lowercased, "<footer") ||
           ClassifierNeedleSearch.contains(in: lowercased, "<nav") {
            return true
        }

        // Early exit for simple div-wrapped text (common Gmail mobile format).
        // Most one-to-one personal emails should stay as chat bubbles even when long.
        // Only treat simple div content as rich when we detect explicit transactional/marketing signals.
        if imgCount == 0 && tableCount == 0 && cidCount == 0 && isSimpleDivWrappedText(htmlForAnalysis, lowercased: lowercased) {
            return isLikelyTransactionalOrMarketingContent(
                lowercasedHTML: lowercased,
                textContent: textContent,
                linkCount: linkCount,
                hasNewsletterIndicators: hasNewsletterIndicators
            )
        }

        // Check for CSS background images (often used in marketing emails)
        let hasBackgroundImages = ClassifierNeedleSearch.contains(in: lowercased, "background-image") ||
                                   ClassifierNeedleSearch.contains(in: lowercased, "background:url") ||
                                   ClassifierNeedleSearch.contains(in: lowercased, "background: url")

        // Check for button/CTA elements (common in marketing emails)
        let hasButtonElements = ClassifierNeedleSearch.contains(in: lowercased, "class=\"button") ||
                                 ClassifierNeedleSearch.contains(in: lowercased, "class='button") ||
                                 ClassifierNeedleSearch.contains(in: lowercased, "role=\"button") ||
                                 ClassifierNeedleSearch.contains(in: lowercased, "class=\"btn") ||
                                 ClassifierNeedleSearch.contains(in: lowercased, "class=\"cta")

        let hasTransactionalSignals = isLikelyTransactionalOrMarketingContent(
            lowercasedHTML: lowercased,
            textContent: textContent,
            linkCount: linkCount,
            hasNewsletterIndicators: hasNewsletterIndicators
        )

        // Professional signatures (real estate agents, etc.) can have:
        // - 1 company logo + 1 headshot + 6-8 social icons = up to 10 images
        // - 3-4 layout tables for contact info formatting
        // - Multiple CID references for inline images
        // Increased thresholds to accommodate elaborate professional signatures
        let isLikelySignatureOnly = imgCount <= 10 && tableCount <= 5 && cidCount <= 10 &&
                                    !hasBackgroundImages && !hasButtonElements

        // If it looks like just signature elements, don't flag as rich
        if isLikelySignatureOnly {
            // Newsletters can be mostly text with a footer - treat as rich to preserve formatting
            if hasNewsletterIndicators && textContent.count > 200 {
                return true
            }

            // But check link density - newsletters often have many links
            // If >15 links, it's likely a newsletter regardless of other indicators
            if linkCount > 15 {
                return true
            }

            // Transactional emails (e.g., security alerts) often use a small number of tables
            // with substantial text content. Treat these as rich to preserve formatting.
            if tableCount >= 2 && textContent.count > 200 {
                return true
            }

            // Some bank/financial notifications use a single dense table template.
            // Classify these as rich when transactional cues are explicit.
            if tableCount >= 1 && hasTransactionalSignals {
                return true
            }

            return false
        }

        // For content above signature thresholds, check if it's genuinely rich content
        // or just an elaborate signature with little actual message text
        let totalElements = imgCount + tableCount + cidCount

        // Newsletters have substantial text content relative to elements
        // Signatures have many elements but relatively little text
        // Use ratio: if less than 50 chars per element, likely signature-heavy
        let charsPerElement = totalElements > 0 ? textContent.count / totalElements : textContent.count

        // If there's very little text relative to the number of elements, it's likely just signature
        if charsPerElement < 50 && textContent.count < 500 {
            // Table-heavy transactional templates (bill approvals, account notices) often have
            // dense structure and concise copy; keep them in HTML preview when explicit CTA
            // or transactional/newsletter signals are present.
            if tableCount >= 6 && (hasButtonElements || hasNewsletterIndicators || hasTransactionalSignals) {
                return true
            }

            // Exception: high link density with reasonable text suggests newsletter
            if linkCount > 15 && textContent.count > 300 {
                return true
            }
            return false
        }

        // If it has newsletter indicators and many elements, it's rich content
        if hasNewsletterIndicators && totalElements > 5 {
            return true
        }

        // Background images or button elements with substantial content = rich
        if (hasBackgroundImages || hasButtonElements) && textContent.count > 300 {
            return true
        }

        // Otherwise, use a lightweight weighted score to decide
        var score = 0

        // Structural complexity
        score += min(imgCount * 2, 20)
        score += min(tableCount * 3, 30)
        score += min(linkCount, 20)
        if cidCount > 0 { score += 5 }

        // Marketing/newsletter signals
        if hasBackgroundImages { score += 15 }
        if hasButtonElements { score += 10 }
        if hasNewsletterIndicators { score += 25 }

        // Text presence (avoid image-only promos)
        if textContent.count > 200 { score += 10 }
        if textContent.count > 500 { score += 10 }

        // Penalize signature-heavy layouts
        if charsPerElement < 40 && textContent.count < 400 { score -= 10 }

        return score >= 40
    }

    /// A named person wrote a short letter and the rich layout is the document they
    /// attached. "Dear Kevin" plus an invitation to reply is that letter. "Dear
    /// Customer", "Hi team", and a do-not-reply notice are the document itself.
    ///
    /// The greeting's addressee is the first word after it. Cleanup may already
    /// have removed "Thank you" with the signature, so the sign-off is not required.
    private static func isPersonalCoverLetter(_ text: String) -> Bool {
        let lowercased = text.lowercased()
        guard hasPersonalGreeting(in: lowercased),
              invitesAPersonalReply(lowercased),
              !isAutomatedNotice(lowercased) else {
            return false
        }
        return true
    }

    private static let personalGreetingPrefixes = [
        "dear ",
        "hi ",
        "hello ",
        "hey ",
        "good morning ",
        "good afternoon "
    ]

    /// The word after the greeting when it addresses nobody in particular.
    private static let genericAddressees: Set<String> = [
        "all", "client", "clients", "colleague", "colleagues", "customer", "customers",
        "everybody", "everyone", "folks", "friend", "friends", "guest", "guests", "guys",
        "homeowner", "madam", "member", "members", "neighbor", "neighbour", "resident",
        "sir", "subscriber", "team", "there", "user", "users", "valued"
    ]

    private static func hasPersonalGreeting(in lowercased: String) -> Bool {
        for prefix in personalGreetingPrefixes {
            var search = lowercased.startIndex..<lowercased.endIndex
            while let found = lowercased.range(of: prefix, range: search) {
                let startsWord = found.lowerBound == lowercased.startIndex
                    || !lowercased[lowercased.index(before: found.lowerBound)].isLetter
                if startsWord {
                    let rest = lowercased[found.upperBound...]
                    let nameEnd = rest.firstIndex { !($0.isLetter || $0 == "'" || $0 == "-") } ?? rest.endIndex
                    let name = String(rest[..<nameEnd])
                    if name.count >= 2 && !genericAddressees.contains(name) {
                        return true
                    }
                }
                search = found.upperBound..<lowercased.endIndex
            }
        }
        return false
    }

    /// The close a person writes. A mail-merged statement's "if you have any
    /// questions, please call" does not match, and stays a card.
    private static func invitesAPersonalReply(_ lowercased: String) -> Bool {
        let phrases = [
            "let me know if you",
            "let us know if you"
        ]
        return phrases.contains { ClassifierNeedleSearch.contains(in: lowercased, $0) }
    }

    private static func isAutomatedNotice(_ lowercased: String) -> Bool {
        let phrases = [
            "do not reply",
            "don't reply",
            "do not respond",
            "don't respond",
            "please do not reply",
            "please do not respond",
            "noreply",
            "no-reply",
            "automated message",
            "automatically generated",
            "this message was sent automatically"
        ]
        return phrases.contains { ClassifierNeedleSearch.contains(in: lowercased, $0) }
    }

    /// Heuristic for transactional/marketing content that should stay in HTML preview mode.
    /// Personal long-form messages should remain bubbles unless we see explicit cues.
    private static func isLikelyTransactionalOrMarketingContent(
        lowercasedHTML: String,
        textContent: String,
        linkCount: Int,
        hasNewsletterIndicators: Bool
    ) -> Bool {
        guard textContent.count > 200 else { return false }

        if hasNewsletterIndicators {
            return true
        }

        let lowercasedText = textContent.lowercased()
        let transactionalPatterns = [
            "security alert",
            "new sign-in",
            "new signin",
            "if this wasn't you",
            "if this was not you",
            "review activity",
            "verify your",
            "confirm your",
            "password reset",
            "reset your password",
            "one-time passcode",
            "one time passcode",
            "statement is ready",
            "account activity",
            "account number ending",
            "account ending in",
            "service message",
            "invoice",
            "receipt",
            "order confirmation",
            "tracking number",
            "payment receipt",
            "deposit declined",
            "daily deposit limit",
            "mobile check deposit"
        ]

        var transactionalHitCount = 0
        for pattern in transactionalPatterns where ClassifierNeedleSearch.contains(in: lowercasedText, pattern) || ClassifierNeedleSearch.contains(in: lowercasedHTML, pattern) {
            transactionalHitCount += 1
        }

        let hasNoReplyLanguage = ClassifierNeedleSearch.contains(in: lowercasedText, "do not reply") ||
                                 ClassifierNeedleSearch.contains(in: lowercasedText, "don't reply") ||
                                 ClassifierNeedleSearch.contains(in: lowercasedText, "do not respond") ||
                                 ClassifierNeedleSearch.contains(in: lowercasedText, "don't respond") ||
                                 ClassifierNeedleSearch.contains(in: lowercasedText, "noreply") ||
                                 ClassifierNeedleSearch.contains(in: lowercasedText, "no-reply")
        if hasNoReplyLanguage {
            transactionalHitCount += 1
        }

        // High link density in simple wrappers is usually promotional/newsletter content.
        if linkCount >= 6 {
            return true
        }

        if linkCount >= 2 && transactionalHitCount >= 1 {
            return true
        }

        if transactionalHitCount >= 2 {
            return true
        }

        // Very long account-notification style emails with at least one strong signal.
        return transactionalHitCount >= 1 && textContent.count > 700
    }

    /// Strips Apple Mail "rich link" preview blocks from HTML so we don't treat them as newsletter/marketing content.
    ///
    /// Apple Mail inserts a `<div class="apple-rich-link" ...>` container with nested tables/links and `role="button"`.
    /// This is common in personal messages that include a URL and should not trigger HTML preview cards.
    ///
    /// One pass over the original text (architecture review 2026-11, content-pipeline-cpu#1). For
    /// each marker, the nearest `<div` before it since the last removed block is the block's
    /// opening, and the block runs to its matching `</div>` (`findMatchingClosingDiv`); the kept
    /// text is joined once at the end. Until 2026-11-28 each block was removed from the string in
    /// place and the search resumed in what was left, and that loop was super-linear twice over:
    /// each removal moved the rest of the text (12,000 blocks of 816 KB took 6.5 s), and after a
    /// removal a marker's backward search ran on into the text before it, so a marker in plain
    /// text after a run of `<div>…</div>` blocks removed them one by one, every one of them,
    /// rescanning the text between at each.
    ///
    /// Its answer is the old one wherever each marker's block opens after the previous removal,
    /// as every block Apple Mail writes does, and where no `<div` comes before the first marker
    /// it stops, as the old loop did. It differs only on malformed input: a marker whose nearest
    /// `<div` closed before it is in no block, and is passed over rather than taking that `<div`
    /// with it, as is a marker after a removal with no `<div` of its own since. The verdict epoch
    /// was bumped for it (`CacheVersioning.richContentVerdictEpoch`, 5).
    static func stripAppleRichLinkPreviews(from html: String) -> String {
        if ClassifierNeedleSearch.asciiFoldedBytesLackMarker("apple-rich-lin", in: html) {
            return html
        }
        var kept: [Substring] = []
        var keptStart = html.startIndex
        // No later marker's block can open before here: everything earlier was removed, or was
        // searched for a `<div` and found none that holds a marker.
        var floor = html.startIndex
        var searchStart = html.startIndex
        // A `<div` was found before `floor` (removed, or closed before a marker), so a marker
        // with no `<div` since then is in no block of its own and is passed over.
        var passedADiv = false

        while searchStart < html.endIndex,
              let marker = html.range(
                of: "apple-rich-link",
                options: .caseInsensitive,
                range: searchStart..<html.endIndex
              ) {
            guard let divStart = html.range(
                of: "<div",
                options: [.caseInsensitive, .backwards],
                range: floor..<marker.lowerBound
            )?.lowerBound else {
                // No `<div` anywhere before the first marker ends the pass, as it always did.
                guard passedADiv else { break }
                floor = marker.lowerBound
                searchStart = marker.upperBound
                continue
            }
            guard let blockEnd = findMatchingClosingDiv(in: html, from: divStart) else {
                break
            }
            passedADiv = true
            if blockEnd > marker.lowerBound {
                kept.append(html[keptStart..<divStart])
                keptStart = blockEnd
                floor = blockEnd
                searchStart = blockEnd
            } else {
                // The nearest `<div` closed before the marker, so the marker is not in a block's
                // opening tag, where Apple Mail writes it (nothing comes between its `<div` and
                // its class). It is text, or the attribute of another element, and is passed
                // over: the old loop removed that `<div` and searched again, until every block
                // before such a marker was gone, an outer wrapper of the whole email included.
                // No `<div` between that one and the marker opens a block, and none can start
                // inside the marker, so the next marker's search starts at this one.
                floor = marker.lowerBound
                searchStart = marker.upperBound
            }
        }

        guard !kept.isEmpty else { return html }
        kept.append(html[keptStart...])
        return kept.joined()
    }

    /// Finds the end index (exclusive) of the closing `</div>` that matches the opening `<div` at `start`.
    /// Uses a lightweight depth counter so nested `<div>` elements inside the block are handled correctly.
    ///
    /// Each search's hit is kept while it is still ahead of the walk: the
    /// close tag found from the first `<div` is the one found from every `<div`
    /// before it, and searching for it again from each (thousands of `<div`
    /// in one attribute value ahead of one `</div`) was quadratic, 16 s at
    /// 40 KB on every received message's pre-run.
    private static func findMatchingClosingDiv(in html: String, from start: String.Index) -> String.Index? {
        var depth = 0
        var searchIndex = start
        var knownOpen: Range<String.Index>??
        var knownClose: Range<String.Index>??

        func next(_ needle: String, known: inout Range<String.Index>??) -> Range<String.Index>? {
            if let found = known, found.map({ $0.lowerBound >= searchIndex }) ?? true {
                return found
            }
            let found = html.range(of: needle, options: .caseInsensitive, range: searchIndex..<html.endIndex)
            known = .some(found)
            return found
        }

        while searchIndex < html.endIndex {
            let nextOpen = next("<div", known: &knownOpen)
            let nextClose = next("</div", known: &knownClose)

            switch (nextOpen, nextClose) {
            case let (open?, close?):
                if open.lowerBound < close.lowerBound {
                    depth += 1
                    searchIndex = open.upperBound
                } else {
                    depth -= 1
                    guard let closeTagEnd = html[close.lowerBound...].firstIndex(of: ">") else { return nil }
                    let afterClose = html.index(after: closeTagEnd)
                    searchIndex = afterClose
                    if depth == 0 {
                        return afterClose
                    }
                }
            case let (open?, nil):
                depth += 1
                searchIndex = open.upperBound
            case let (nil, close?):
                depth -= 1
                guard let closeTagEnd = html[close.lowerBound...].firstIndex(of: ">") else { return nil }
                let afterClose = html.index(after: closeTagEnd)
                searchIndex = afterClose
                if depth == 0 {
                    return afterClose
                }
            case (nil, nil):
                return nil
            }
        }

        return nil
    }

    // Compiled once, with no options: the per-call replacements passed only
    // `.regularExpression`, so these stay case-sensitive. Templates are the
    // same literal " " / "" strings (no `$` or `\`). Whitespace runs collapse
    // through the shared `RegexSanitizer.whitespaceRunRegex`.
    private static let htmlTagRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: "<[^>]+>")
    }()

    private static let simpleFormattingTagRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: "</?(?:div|span|br|p|a|b|i|strong|em|font|blockquote)[^>]*>")
    }()

    /// Both tag regexes end every match at a `>`, so they run up to the text's
    /// last `>` (`HTMLMarkupScan.replacingTagsEndingAtTagEnd`), with the same
    /// result: over the whole text they read to its end from every `<` after
    /// that `>`, and 30,000 unclosed `<div style="a` held a received
    /// message's verdict for 87 s.
    private static func approximateTextContent(from html: String) -> String {
        RegexSanitizer.replace(
            in: replacingTags(in: html, regex: htmlTagRegex, with: " "),
            regex: RegexSanitizer.whitespaceRunRegex,
            with: " "
        )
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func replacingTags(in html: String, regex: NSRegularExpression?, with template: String) -> String {
        guard let regex else { return html }
        return HTMLMarkupScan.replacingTagsEndingAtTagEnd(in: html, regex: regex, with: template)
    }

    /// Counts HTML elements using efficient substring search
    /// Returns (imgCount, tableCount, cidCount, linkCount)
    private static func countHTMLElements(_ html: String) -> (Int, Int, Int, Int) {
        let imgCount = countOccurrences(of: "<img", in: html)
        let tableCount = countOccurrences(of: "<table", in: html)
        let cidCount = countOccurrences(of: "cid:", in: html)
        // Count <a> tags - need to check for both "<a " and "<a>" patterns
        let linkCountSpace = countOccurrences(of: "<a ", in: html)
        let linkCountDirect = countOccurrences(of: "<a>", in: html)

        return (imgCount, tableCount, cidCount, linkCountSpace + linkCountDirect)
    }

    /// Counts case-insensitive occurrences of a substring
    private static func countOccurrences(of substring: String, in string: String) -> Int {
        if let byteCount = ClassifierNeedleSearch.asciiBoundedCaseInsensitiveCount(of: substring, in: string) {
            return byteCount
        }
        var count = 0
        var searchRange = string.startIndex..<string.endIndex

        while let foundRange = string.range(of: substring, options: .caseInsensitive, range: searchRange) {
            count += 1
            searchRange = foundRange.upperBound..<string.endIndex
        }

        return count
    }

    /// Detects simple div-wrapped text (Gmail mobile format) that should display as plain text
    /// Example: <div dir="auto">Line 1</div><div dir="auto"><br></div><div dir="auto">Line 2</div>
    /// - Parameters:
    ///   - html: The original HTML string (used for regex replacement)
    ///   - lowercased: Pre-lowercased version of the HTML for efficient contains() checks
    private static func isSimpleDivWrappedText(_ html: String, lowercased: String) -> Bool {

        // Must have divs (the wrapper pattern we're detecting)
        guard ClassifierNeedleSearch.contains(in: lowercased, "<div") else { return false }

        // Rich content indicators that disqualify simple text
        let richIndicators = [
            "<table", "<img", "<video", "<iframe", "<object", "<embed",
            "<article", "<section", "<header", "<footer", "<nav",
            "<style", "background-image", "background:url", "background: url",
            "class=\"button", "class=\"btn", "class=\"cta", "role=\"button"
        ]

        for indicator in richIndicators {
            if ClassifierNeedleSearch.contains(in: lowercased, indicator) {
                return false
            }
        }

        // Check if content is predominantly simple div/span wrappers
        // Strip simple formatting tags and count what HTML tags remain
        let afterSimpleStrip = replacingTags(in: html, regex: simpleFormattingTagRegex, with: "")

        // Count remaining HTML tags (complex tags that weren't stripped)
        let remainingTagCount = afterSimpleStrip.components(separatedBy: "<").count - 1
        return remainingTagCount == 0
    }
}

// Byte misses are only decisive for the verified ASCII needles. Foundation confirms hits.
enum ClassifierNeedleSearch {
    // Reviewed lowercased classifier needles. Other strings always use Foundation.
    static let verifiedContainsNeedles: Set<String> = [

    // EmailPreviewClassifier lists
    "unsubscribe", "manage subscriptions", "manage your subscription", "email preferences", "update your preferences",
    "manage preferences", "manage subscription", "subscription preferences",
    "view in browser", "view online", "open in browser", "read this online",
    "privacy policy", "all rights reserved", "why did i get this email", "mailing address", "follow us",
    "newsletter@", "news@", "digest@", "brief@", "marketing@", "promotions@", "updates@",
    "noreply@", "no-reply@", "no_reply@", "donotreply@", "do-not-reply@", "notifications@", "alerts@",
    "newsletter", "digest", "brief", "edition", "daily", "weekly",
    "read more", "learn more", "shop now", "view more", "see more", "continue reading",
    "receipt", "invoice", "reservation number", "reservation has been canceled", "reservation has been cancelled",
    "reservation confirmation", "reservation cancellation", "reservation canceled", "reservation cancelled",
    "order confirmation", "order confirmed", "tracking number", "statement", "statement is ready", "password reset",
    "security alert", "security notice", "verify your", "confirm your", "one-time passcode", "one time passcode",
    "billing", "account activity", "account number ending", "account ending in", "service message", "you paid",
    "paid you", "money credited", "credited to your", "payment received", "payment sent", "payment completed",
    "transfer completed", "transfer confirmation", "deposit declined", "deposit confirmation", "deposit completed",
    "daily deposit limit", "mobile check deposit", "has completed processing", "build has completed processing",
    "transaction details", "transaction id", "payment method", "see transaction",
    "do not reply", "don't reply", "do not respond", "don't respond", "please do not reply", "please do not respond",
    "\non ", " wrote:", "from:", "sent from my iphone", "sent from my ipad",
    "hi ", "hello ", "hey ", "good morning", "good afternoon",
    "\nthanks", "\nthank you", "\nbest", "\ncheers", "\nregards",
    "app store connect", "testflight", "approved for beta testing", "approved for testflight beta testing",
    "version number", "build number", "is now available to test", "is ready to test",
    // RichContentClassifier lists
    "<video", "<iframe", "<object", "<embed", "<article", "<section", "<header", "<footer", "<nav",
    "background-image", "background:url", "background: url", "class=\"button", "class='button", "role=\"button",
    "class=\"btn", "class=\"cta", "security alert", "new sign-in", "new signin", "if this wasn't you",
    "if this was not you", "review activity", "reset your password", "payment receipt", "noreply", "no-reply",
    "<div", "<table", "<img", "<style",

    ]
    static let verifiedCountNeedles: Set<String> = ["<img", "<table", "cid:", "<a ", "<a>"]

    static func contains(_ needle: String, in haystack: String, confirming: (String, String) -> Bool = { $0.contains($1) }) -> Bool {
        guard verifiedContainsNeedles.contains(needle) else { return confirming(haystack, needle) }
        let byteHit: Bool? = haystack.utf8.withContiguousStorageIfAvailable { hay -> Bool in
            needle.utf8.withContiguousStorageIfAvailable { nd -> Bool in
                guard nd.count > 0 else { return true }
                guard hay.count >= nd.count, let h = hay.baseAddress, let n = nd.baseAddress else { return false }
                return memmem(h, hay.count, n, nd.count) != nil
            } ?? true
        }
        if byteHit == false { return false }
        return confirming(haystack, needle)
    }

    static func contains(in haystack: String, _ needle: String) -> Bool {
        contains(needle, in: haystack)
    }

    @inline(__always) static func asciiLower(_ b: UInt8) -> UInt8 {
        (b >= 0x41 && b <= 0x5A) ? b | 0x20 : b
    }

    /// The number of non-overlapping ASCII-case-insensitive byte occurrences of an ASCII
    /// needle, or nil when any occurrence has a non-ASCII byte right before or after it
    /// (today's loop decides those), or when the haystack has no contiguous UTF-8.
    static func asciiBoundedCaseInsensitiveCount(of needle: String, in haystack: String) -> Int? {
        let folded = Array(needle.utf8).map(asciiLower)
        guard verifiedCountNeedles.contains(needle) else { return nil }
        let result: Int?? = haystack.utf8.withContiguousStorageIfAvailable { hay -> Int? in
            let n = folded.count
            guard hay.count >= n else { return 0 }
            var count = 0
            var i = 0
            let last = hay.count - n
            let first = folded[0]
            while i <= last {
                if asciiLower(hay[i]) != first { i += 1; continue }
                var j = 1
                while j < n && asciiLower(hay[i + j]) == folded[j] { j += 1 }
                if j == n {
                    if i > 0 && hay[i - 1] >= 0x80 { return nil }
                    if i + n < hay.count && hay[i + n] >= 0x80 { return nil }
                    count += 1
                    i += n
                } else {
                    i += 1
                }
            }
            return count
        }
        switch result {
        case .some(.some(let c)): return c
        default: return nil
        }
    }

    /// True only when the haystack's contiguous UTF-8, ASCII-case-folded, has no occurrence
    /// of the (ASCII) marker at all.
    static func asciiFoldedBytesLackMarker(_ marker: String, in haystack: String) -> Bool {
        let folded = Array(marker.utf8).map(asciiLower)
        guard marker == "apple-rich-lin" else { return false }
        let r: Bool? = haystack.utf8.withContiguousStorageIfAvailable { hay -> Bool in
            let n = folded.count
            guard hay.count >= n else { return true }
            var i = 0
            let last = hay.count - n
            while i <= last {
                if asciiLower(hay[i]) == folded[0] {
                    var j = 1
                    while j < n && asciiLower(hay[i + j]) == folded[j] { j += 1 }
                    if j == n { return false }
                }
                i += 1
            }
            return true
        }
        return r ?? false
    }
}
