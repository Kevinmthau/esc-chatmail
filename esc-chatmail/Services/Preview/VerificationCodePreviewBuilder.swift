import Foundation

/// Builds the summary card for an email that delivers a sign-in or verification code ("Your
/// sign-in code is 482913."): the code, with a button that copies it.
///
/// The chat drew these as the HTML snapshot or as a text bubble, and using the code took opening
/// the email and selecting the digits (Kevin, 2026-12-16).
///
/// Self-gating, like `NetlifyDeployPreviewBuilder`: nil for anything `VerificationCodeReader`
/// does not read as one code, so the pipeline asks it ahead of the classifier's routes. The
/// card adds no link, and a tap outside the code opens the original, as on every card. A reply or a
/// forward is a conversation about a code, not the code's delivery, and so is a message a person
/// wrote (`isWrittenInAMailApp`).
struct VerificationCodePreviewBuilder {
    /// Above this the HTML is not parsed to look for a code (`isCodeMail`). Templates run to tens
    /// of kilobytes.
    private static let maximumHTMLBytes = 200_000

    func buildPreview(
        canonicalHTML: String,
        plainText: String?,
        extractedText: String?,
        senderName: String?,
        senderEmail: String?,
        subject: String?
    ) -> VerificationCodePreviewModel? {
        guard !PreviewTextUtilities.isReplyOrForwardSubject(PreviewTextUtilities.normalizedComparableText(subject)),
              !Self.isWrittenInAMailApp(canonicalHTML) else {
            return nil
        }

        // The HTML's text is what the email shows; the plain part stands in only where the HTML
        // names no code. Two parts that give different codes are no answer.
        let plain = VerificationCodeReader.reading(subject: subject, text: plainText)
        let reading: VerificationCodeReader.Reading
        switch VerificationCodeReader.finding(subject: subject, text: extractedText) {
        case .unclear:
            return nil
        case .none:
            guard let plain else { return nil }
            reading = plain
        case .code(let shown):
            if let plain,
               VerificationCodeReader.pasteForm(of: shown.code) != VerificationCodeReader.pasteForm(of: plain.code) {
                return nil
            }
            reading = shown
        }

        return VerificationCodePreviewModel(
            title: reading.title,
            code: reading.code,
            copyText: VerificationCodeReader.pasteForm(of: reading.code),
            lifetime: reading.lifetime ?? plain?.lifetime,
            sourceLabel: Self.sourceLabel(senderName: senderName, senderEmail: senderEmail)
        )
    }

    /// Whether the HTML's own text delivers a code, whatever its subject. The rich content rule
    /// asks it (`RichContentClassifier.hasGenuineRichContent`), so a short code email, which the
    /// rule's counts read as a letter, still reaches its card. It reads the text the card reads
    /// (`EmailPreviewDOMQuery.plainText`).
    ///
    /// - Parameter approximateText: the HTML with its tags out, which the rule already has.
    ///   Only HTML whose text could hold a code is parsed.
    static func isCodeMail(html: String, approximateText: String) -> Bool {
        guard html.utf8.count <= maximumHTMLBytes,
              VerificationCodeReader.mayHoldCode(approximateText),
              !isWrittenInAMailApp(html),
              let text = EmailPreviewDOMQuery(html: html)?.plainText() else {
            return false
        }
        return VerificationCodeReader.reading(subject: nil, text: text) != nil
    }

    /// Whether the HTML is what a mail app writes around a message typed in it, which no template
    /// has: Gmail's and Apple Mail's `dir` wrappers, and the classes and styles of Outlook, Yahoo
    /// and others. The words alone cannot tell: "Your verification code is 482913. It expires in
    /// 10 minutes. Dinner is at 7, bring wine!" reads as automated to its last sentence, and the
    /// card would hide that one.
    static func isWrittenInAMailApp(_ html: String) -> Bool {
        if matches(mailAppMarkup, in: html) { return true }
        // A template written for both directions has a `dir` too, on its tables or around them.
        return matches(mailAppWrapper, in: html) && html.range(of: "<table", options: .caseInsensitive) == nil
    }

    private static let mailAppWrapper = regex(
        #"<div\b[^<>]{0,300}?\sdir\s?=\s?["']?(?:ltr|auto)\b|<body\b[^<>]{0,300}?\sdir\s?=\s?["']?auto\b"#
    )
    private static let mailAppMarkup = regex(
        #"<[a-z]{1,10}\b[^<>]{0,300}?\s(?:class|id|name)\s?=\s?["']?(?:[\w-]{1,40} ){0,4}?"#
            + #"(?:gmail_(?:default|signature|quote|attr)|Mso(?:Normal|PlainText)|WordSection\d|elementToProof|divRplyFwdMsg"#
            + #"|yahoo-style-wrap|protonmail_|moz-(?:signature|cite-prefix)|AppleMailSignature|Apple-interchange-newline|messageBodySection)"#
            + #"|line-break:\s?after-white-space"#
    )

    private static func regex(_ pattern: String) -> NSRegularExpression? {
        let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        assert(expression != nil, "Invalid pattern: \(pattern)")
        return expression
    }

    private static func matches(_ regex: NSRegularExpression?, in text: String) -> Bool {
        regex?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func sourceLabel(senderName: String?, senderEmail: String?) -> String? {
        PersonDisplayNameResolver.sanitizedExplicitDisplayName(senderName, forEmail: senderEmail ?? "")
            ?? PreviewTextUtilities.normalizedSourceDomain(from: senderEmail)
    }
}
