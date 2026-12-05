import Foundation

struct EmailPreviewClassifier {
    var extractPlainText: @Sendable (String) -> String = { TextProcessing.extractPlainText(from: $0) }
    func classify(
        canonicalHTML: String,
        bodyText: String?,
        extractedText: String? = nil,
        senderEmail: String?,
        subject: String? = nil,
        includeTestFlightAvailabilitySignal: Bool = true
    ) -> EmailPreviewClassification {
        classify(
            parsedEmail: nil,
            canonicalHTML: canonicalHTML,
            bodyText: bodyText,
            extractedText: extractedText,
            senderEmail: senderEmail,
            subject: subject,
            includeTestFlightAvailabilitySignal: includeTestFlightAvailabilitySignal
        )
    }

    func classify(
        parsedEmail: ParsedEmail?,
        canonicalHTML: String,
        bodyText: String?,
        extractedText: String? = nil,
        senderEmail: String?,
        subject: String? = nil,
        includeTestFlightAvailabilitySignal: Bool = true
    ) -> EmailPreviewClassification {
        let lowercasedHTML = canonicalHTML.lowercased()
        let previewText = normalizedBodyText(bodyText)
            ?? normalizedOptionalText(extractedText)
            ?? normalizedOptionalText(parsedEmail?.previewPlainText)
            ?? normalizedText(extractPlainText(canonicalHTML))
        let lowercasedText = previewText.lowercased()
        let metrics = parsedEmail?.canonicalHTML == canonicalHTML
            ? HTMLMetrics(metrics: parsedEmail?.htmlMetrics)
            : HTMLMetrics(html: lowercasedHTML)
        let lowercasedSubject = subject?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        let lowercasedSender = senderEmail?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""

        var newsletterScore = 0
        var transactionalScore = 0
        var signals: [EmailPreviewClassificationSignal] = []

        func addSignal(_ signal: EmailPreviewClassificationSignal) {
            if !signals.contains(signal) {
                signals.append(signal)
            }
        }

        if containsAny(newsletterFooterPatterns, in: lowercasedHTML) || containsAny(newsletterFooterPatterns, in: lowercasedText) {
            newsletterScore += 45
            addSignal(.unsubscribeFooter)
        }

        if containsAny(managePreferencePatterns, in: lowercasedHTML) || containsAny(managePreferencePatterns, in: lowercasedText) {
            newsletterScore += 20
            addSignal(.managePreferences)
        }

        if containsAny(viewInBrowserPatterns, in: lowercasedHTML) || containsAny(viewInBrowserPatterns, in: lowercasedText) {
            newsletterScore += 18
            addSignal(.viewInBrowser)
        }

        if containsAny(marketingFooterPatterns, in: lowercasedHTML) || containsAny(marketingFooterPatterns, in: lowercasedText) {
            newsletterScore += 12
            addSignal(.marketingFooter)
        }

        if canonicalHTML.count >= 16_000 {
            newsletterScore += 12
            addSignal(.largeHTMLBody)
        }

        if metrics.imageCount >= 4 {
            newsletterScore += 10
            addSignal(.manyImages)
        }

        if metrics.tableCount >= 4 {
            newsletterScore += 10
            addSignal(.manyTables)
        }

        if metrics.linkCount >= 10 {
            newsletterScore += 15
            addSignal(.manyLinks)
        }

        if containsAny(newsletterSenderPatterns, in: lowercasedSender) {
            newsletterScore += 18
            addSignal(.senderNewsletter)
        }

        if containsAny(digestSubjectPatterns, in: lowercasedSubject) {
            newsletterScore += 10
            addSignal(.subjectDigest)
        }

        if containsAny(callToActionPatterns, in: lowercasedHTML) || containsAny(callToActionPatterns, in: lowercasedText) {
            newsletterScore += 8
            addSignal(.callToActionLanguage)
        }

        if containsAny(transactionalPatterns, in: lowercasedHTML) || containsAny(transactionalPatterns, in: lowercasedText) {
            transactionalScore += 32
            addSignal(.transactionalKeywords)
        }

        if isAppStoreConnectBuildNotification(
            senderEmail: senderEmail,
            subject: lowercasedSubject,
            html: lowercasedHTML,
            text: lowercasedText
        ) || (includeTestFlightAvailabilitySignal && isTestFlightAvailabilityNotification(
            senderEmail: senderEmail,
            subject: lowercasedSubject,
            html: lowercasedHTML,
            text: lowercasedText
        )) {
            transactionalScore += 20
            addSignal(.transactionalKeywords)
        }

        if containsAny(noReplySenderPatterns, in: lowercasedSender) {
            transactionalScore += 12
            addSignal(.senderNoReply)
        }

        if containsAny(transactionalNoReplyLanguagePatterns, in: lowercasedHTML) ||
            containsAny(transactionalNoReplyLanguagePatterns, in: lowercasedText) {
            transactionalScore += 8
            addSignal(.noReplyLanguage)
        }

        if metrics.tableCount >= 1 && metrics.linkCount >= 1 {
            transactionalScore += 6
        }

        let hasReplyChainMarkers = containsAny(replyChainPatterns, in: lowercasedText)
        if hasReplyChainMarkers {
            newsletterScore -= 20
            transactionalScore -= 10
            addSignal(.replyChainMarkers)
        }

        let hasConversationalGreeting = containsAny(conversationalGreetingPatterns, in: lowercasedText)
        let hasPersonalSignOff = containsAny(personalSignOffPatterns, in: lowercasedText)
        let looksConversational = metrics.linkCount < 4 && metrics.tableCount <= 1 && (hasReplyChainMarkers || (hasConversationalGreeting && hasPersonalSignOff))

        if looksConversational {
            newsletterScore -= 18
            transactionalScore -= 8
            if hasConversationalGreeting {
                addSignal(.conversationalGreeting)
            }
        }

        newsletterScore = max(newsletterScore, 0)
        transactionalScore = max(transactionalScore, 0)

        let kind: EmailPreviewKind
        if newsletterScore >= 55 && newsletterScore >= transactionalScore + 10 {
            kind = .newsletter
        } else if transactionalScore >= 30 {
            kind = .transactional
        } else {
            kind = .personToPerson
        }

        return EmailPreviewClassification(
            kind: kind,
            newsletterScore: newsletterScore,
            transactionalScore: transactionalScore,
            signals: signals
        )
    }

    private func normalizedBodyText(_ bodyText: String?) -> String? {
        guard let bodyText else { return nil }
        return normalizedText(RawEmailSourceSanitizer.extractDisplayText(from: bodyText))
    }

    private func normalizedText(_ text: String) -> String {
        HTMLEntityDecoder.decode(text)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func normalizedOptionalText(_ text: String?) -> String? {
        guard let text else { return nil }
        let normalized = normalizedText(text)
        return normalized.isEmpty ? nil : normalized
    }

    private func containsAny(_ patterns: [String], in text: String) -> Bool {
        patterns.contains { ClassifierNeedleSearch.contains($0, in: text) }
    }

    private func isAppStoreConnectBuildNotification(
        senderEmail: String?,
        subject: String,
        html: String,
        text: String
    ) -> Bool {
        let isAppleSender = AppStoreNotificationPreviewExtractor.isAppleDeveloperSender(
            senderEmail: senderEmail,
            sourceDomain: nil
        )
        guard isAppleSender else { return false }
        let mentionsAppStoreConnect =
            ClassifierNeedleSearch.contains("app store connect", in: subject) ||
            ClassifierNeedleSearch.contains("app store connect", in: text) ||
            ClassifierNeedleSearch.contains("app store connect", in: html) ||
            ClassifierNeedleSearch.contains("testflight", in: subject) ||
            ClassifierNeedleSearch.contains("testflight", in: text) ||
            ClassifierNeedleSearch.contains("testflight", in: html)
        let hasBuildLifecycleSignal =
            ClassifierNeedleSearch.contains("has completed processing", in: subject) ||
            ClassifierNeedleSearch.contains("has completed processing", in: text) ||
            ClassifierNeedleSearch.contains("has completed processing", in: html) ||
            ClassifierNeedleSearch.contains("build has completed processing", in: subject) ||
            ClassifierNeedleSearch.contains("build has completed processing", in: text) ||
            ClassifierNeedleSearch.contains("build has completed processing", in: html) ||
            ClassifierNeedleSearch.contains("approved for beta testing", in: subject) ||
            ClassifierNeedleSearch.contains("approved for beta testing", in: text) ||
            ClassifierNeedleSearch.contains("approved for beta testing", in: html) ||
            ClassifierNeedleSearch.contains("approved for testflight beta testing", in: subject) ||
            ClassifierNeedleSearch.contains("approved for testflight beta testing", in: text) ||
            ClassifierNeedleSearch.contains("approved for testflight beta testing", in: html) ||
            ((ClassifierNeedleSearch.contains("version number", in: text) || ClassifierNeedleSearch.contains("version number", in: html)) &&
             (ClassifierNeedleSearch.contains("build number", in: text) || ClassifierNeedleSearch.contains("build number", in: html)))

        return isAppleSender && mentionsAppStoreConnect && hasBuildLifecycleSignal
    }

    private func isTestFlightAvailabilityNotification(
        senderEmail: String?,
        subject: String,
        html: String,
        text: String
    ) -> Bool {
        let isAppleSender = AppStoreNotificationPreviewExtractor.isAppleDeveloperSender(
            senderEmail: senderEmail,
            sourceDomain: nil
        )
        guard isAppleSender else { return false }
        let lowercasedSender = senderEmail?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        let mentionsTestFlight =
            ClassifierNeedleSearch.contains("testflight", in: lowercasedSender) ||
            ClassifierNeedleSearch.contains("testflight", in: subject) ||
            ClassifierNeedleSearch.contains("testflight", in: text) ||
            ClassifierNeedleSearch.contains("testflight", in: html)
        let hasAvailabilitySignal =
            ClassifierNeedleSearch.contains("is now available to test", in: subject) ||
            ClassifierNeedleSearch.contains("is now available to test", in: text) ||
            ClassifierNeedleSearch.contains("is now available to test", in: html) ||
            ClassifierNeedleSearch.contains("is ready to test", in: text) ||
            ClassifierNeedleSearch.contains("is ready to test", in: html)

        return isAppleSender && mentionsTestFlight && hasAvailabilitySignal
    }
}

private struct HTMLMetrics {
    let imageCount: Int
    let tableCount: Int
    let linkCount: Int

    init(metrics: EmailDocumentHTMLMetrics?) {
        imageCount = metrics?.imageCount ?? 0
        tableCount = metrics?.tableCount ?? 0
        linkCount = metrics?.linkCount ?? 0
    }

    init(html: String) {
        imageCount = HTMLMetrics.countOccurrences(of: "<img", in: html)
        tableCount = HTMLMetrics.countOccurrences(of: "<table", in: html)
        linkCount = HTMLMetrics.countOccurrences(of: "<a ", in: html)
    }

    private static func countOccurrences(of token: String, in text: String) -> Int {
        guard !token.isEmpty else { return 0 }
        return text.components(separatedBy: token).count - 1
    }
}

private let newsletterFooterPatterns = [
    "unsubscribe",
    "manage subscriptions",
    "manage your subscription",
    "email preferences",
    "update your preferences"
]

private let managePreferencePatterns = [
    "manage preferences",
    "manage subscription",
    "manage subscriptions",
    "subscription preferences"
]

private let viewInBrowserPatterns = [
    "view in browser",
    "view online",
    "open in browser",
    "read this online"
]

private let marketingFooterPatterns = [
    "privacy policy",
    "all rights reserved",
    "why did i get this email",
    "mailing address",
    "follow us"
]

private let newsletterSenderPatterns = [
    "newsletter@",
    "news@",
    "digest@",
    "brief@",
    "marketing@",
    "promotions@",
    "updates@"
]

private let noReplySenderPatterns = [
    "noreply@",
    "no-reply@",
    "no_reply@",
    "donotreply@",
    "do-not-reply@",
    "notifications@",
    "alerts@"
]

private let digestSubjectPatterns = [
    "newsletter",
    "digest",
    "brief",
    "edition",
    "daily",
    "weekly"
]

private let callToActionPatterns = [
    "read more",
    "learn more",
    "shop now",
    "view more",
    "see more",
    "continue reading"
]

private let transactionalPatterns = [
    "receipt",
    "invoice",
    "reservation number",
    "reservation has been canceled",
    "reservation has been cancelled",
    "reservation confirmation",
    "reservation cancellation",
    "reservation canceled",
    "reservation cancelled",
    "order confirmation",
    "order confirmed",
    "tracking number",
    "statement",
    "statement is ready",
    "password reset",
    "security alert",
    "security notice",
    "verify your",
    "confirm your",
    "one-time passcode",
    "one time passcode",
    "billing",
    "account activity",
    "account number ending",
    "account ending in",
    "service message",
    "you paid",
    "paid you",
    "money credited",
    "credited to your",
    "payment received",
    "payment sent",
    "payment completed",
    "transfer completed",
    "transfer confirmation",
    "deposit declined",
    "deposit confirmation",
    "deposit completed",
    "daily deposit limit",
    "mobile check deposit",
    "has completed processing",
    "build has completed processing",
    "transaction details",
    "transaction id",
    "payment method",
    "see transaction"
]

private let transactionalNoReplyLanguagePatterns = [
    "do not reply",
    "don't reply",
    "do not respond",
    "don't respond",
    "please do not reply",
    "please do not respond"
]

private let replyChainPatterns = [
    "\non ",
    " wrote:",
    "from:",
    "sent from my iphone",
    "sent from my ipad"
]

private let conversationalGreetingPatterns = [
    "hi ",
    "hello ",
    "hey ",
    "good morning",
    "good afternoon"
]

private let personalSignOffPatterns = [
    "\nthanks",
    "\nthank you",
    "\nbest",
    "\ncheers",
    "\nregards"
]
