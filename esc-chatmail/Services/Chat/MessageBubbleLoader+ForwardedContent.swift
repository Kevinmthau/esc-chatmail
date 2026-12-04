import Foundation
import CoreData

private extension ForwardedMessageDisplayContent {
    var hasForwardedHeaderFields: Bool {
        senderDisplayName != nil ||
        senderEmail != nil ||
        subject != nil ||
        timestampText != nil ||
        recipientSummary != nil
    }

    func replacingLeadInText(with leadInText: String?) -> ForwardedMessageDisplayContent {
        ForwardedMessageDisplayContent(
            leadInText: leadInText,
            senderDisplayName: senderDisplayName,
            senderEmail: senderEmail,
            subject: subject,
            timestampText: timestampText,
            recipientSummary: recipientSummary,
            previewSnippet: previewSnippet
        )
    }

    func supplementingMissingHeaderFields(
        from fallback: ForwardedMessageDisplayContent
    ) -> ForwardedMessageDisplayContent {
        ForwardedMessageDisplayContent(
            leadInText: leadInText,
            senderDisplayName: senderDisplayName ?? fallback.senderDisplayName,
            senderEmail: senderEmail ?? fallback.senderEmail,
            subject: subject ?? fallback.subject,
            timestampText: timestampText ?? fallback.timestampText,
            recipientSummary: recipientSummary ?? fallback.recipientSummary,
            previewSnippet: previewSnippet
        )
    }
}

/// Memoizes only the row's forward summary, equal to recomputing the shared rule. It is
/// not a bubble-text cache. Object IDs scope entries to their persistent store; all text and
/// date-formatting inputs are checked before reuse. Account teardown clears the entries and
/// fences in-flight producers so prior-account content cannot return after reopening.
enum ForwardedRowSummary {
#if DEBUG
    static let didParse = Notification.Name("ForwardedRowSummary.didParse")
#endif

    static func parse(
        isFromMe: Bool, chatPreviewText: String?, bodyText: String?,
        cleanedSnippet: String?, snippet: String?, environment: ForwardDateDetectionEnvironment = .init()
    ) -> ForwardedMessageDisplayContent? {
        if let chatPreviewText, !chatPreviewText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let fallbackContent = firstForwardedDisplayContent(
                from: [bodyText, cleanedSnippet, snippet], environment: environment
            )

            guard let chatPreviewContent = ForwardedMessageDisplayParser.parseForward(from: chatPreviewText, environment: environment) else {
                return fallbackContent?.replacingLeadInText(
                    with: leadInTextForUnparsedChatPreview(chatPreviewText, isFromMe: isFromMe, candidates: [bodyText, cleanedSnippet, snippet])
                )
            }

            guard !chatPreviewContent.hasForwardedHeaderFields,
                  let fallbackContent else {
                return chatPreviewContent
            }

            return chatPreviewContent.supplementingMissingHeaderFields(from: fallbackContent)
        }

        return firstForwardedDisplayContent(
            from: [bodyText, cleanedSnippet, snippet], environment: environment
        )
    }

    private static func leadInTextForUnparsedChatPreview(
        _ chatPreviewText: String, isFromMe: Bool, candidates: [String?]
    ) -> String? {
        guard isFromMe else {
            return chatPreviewText
        }

        return isForwardedBodyEcho(
            chatPreviewText,
            in: candidates
        ) ? nil : chatPreviewText
    }

    private static func isForwardedBodyEcho(
        _ text: String,
        in candidates: [String?]
    ) -> Bool {
        guard let normalizedText = comparableForwardText(text),
              normalizedText.count >= 24,
              normalizedText.split(separator: " ").count >= 4 else {
            return false
        }

        return candidates.contains { candidate in
            guard let forwardedBlock = forwardedBlock(afterMarkerIn: candidate),
                  let normalizedBlock = comparableForwardText(forwardedBlock) else {
                return false
            }

            return normalizedBlock.contains(normalizedText)
        }
    }

    private static func forwardedBlock(afterMarkerIn text: String?) -> String? {
        guard let text, !text.isEmpty,
              let markerPattern = Self.forwardMarkerPattern else {
            return nil
        }

        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        guard let match = markerPattern.firstMatch(
            in: normalized,
            range: NSRange(normalized.startIndex..., in: normalized)
        ),
              let range = Range(match.range, in: normalized) else {
            return nil
        }

        return String(normalized[range.upperBound...])
    }

    private static func comparableForwardText(_ text: String) -> String? {
        let normalized = HTMLEntityDecoder.decode(text)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .lowercased()

        return normalized.isEmpty ? nil : normalized
    }

    private static let forwardMarkerPattern: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"(?i)(?:Begin forwarded message:|-{2,}[ \t]*Forwarded message\b(?:[ \t]*-{2,})?)"#,
            options: []
        )
    }()

    private static func firstForwardedDisplayContent(
        from texts: [String?], environment: ForwardDateDetectionEnvironment
    ) -> ForwardedMessageDisplayContent? {
        for text in texts {
            if let content = ForwardedMessageDisplayParser.parseForward(from: text, environment: environment) {
                return content
            }
        }

        return nil
    }
}


extension MessageBubbleLoader {
    func forwardedDisplayContent(from request: MessageBubbleContentRequest, memo: ForwardSummaryMemo? = nil) -> ForwardedMessageDisplayContent? {
        (memo ?? forwardMemo).value(
            objectID: request.messageObjectID, isForwardedEmail: request.isForwardedEmail,
            isFromMe: request.isFromMe, chatPreviewText: request.chatPreviewText,
            bodyText: request.bodyText, cleanedSnippet: request.cleanedSnippet,
            snippet: request.snippet, computeOnMiss: true
        )
    }
}
