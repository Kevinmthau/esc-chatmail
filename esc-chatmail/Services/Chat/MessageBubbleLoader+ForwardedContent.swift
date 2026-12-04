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
    private final class Entry {
        let fingerprint: Int
        let environment: ForwardDateDetectionEnvironment
        let content: ForwardedMessageDisplayContent?
        init(fingerprint: Int, environment: ForwardDateDetectionEnvironment, content: ForwardedMessageDisplayContent?) {
            self.fingerprint = fingerprint
            self.environment = environment
            self.content = content
        }
    }
    private static let cache: NSCache<NSManagedObjectID, Entry> = {
        let cache = NSCache<NSManagedObjectID, Entry>()
        cache.countLimit = 512
        return cache
    }()
    @TaskLocal static var accountWorkGeneration: UInt64?
    private static let lock = NSLock()
    private static var generation: UInt64 = 0
    private static var acceptsAccountWork = true

    static func captureAccountGeneration() -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        return acceptsAccountWork ? generation : nil
    }

    static func closeAccountWorkAndClear() {
        lock.lock()
        acceptsAccountWork = false
        generation &+= 1
        cache.removeAllObjects()
        lock.unlock()
    }

    static func reopenAccountWork() {
        lock.lock()
        generation &+= 1
        cache.removeAllObjects()
        acceptsAccountWork = true
        lock.unlock()
    }
#if DEBUG
    static let didParse = Notification.Name("ForwardedRowSummary.didParse")
    static func containsCachedEntry(for objectID: NSManagedObjectID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return cache.object(forKey: objectID) != nil
    }
#endif

    static func value(
        objectID: NSManagedObjectID?, isForwardedEmail: Bool, isFromMe: Bool,
        chatPreviewText: String?, bodyText: String?, cleanedSnippet: String?, snippet: String?,
        computeOnMiss: Bool, expectedGeneration: UInt64? = nil
    ) -> ForwardedMessageDisplayContent? {
        guard isForwardedEmail,
              let token = expectedGeneration ?? captureAccountGeneration() else { return nil }
        let environment = ForwardDateDetectionEnvironment()
        var hasher = Hasher()
        hasher.combine(isFromMe)
        hasher.combineTranscriptText(chatPreviewText)
        hasher.combineTranscriptText(bodyText)
        hasher.combineTranscriptText(cleanedSnippet)
        hasher.combineTranscriptText(snippet)
        let fingerprint = hasher.finalize()
        lock.lock()
        guard acceptsAccountWork, generation == token else {
            lock.unlock()
            return nil
        }
        if let objectID, let entry = cache.object(forKey: objectID),
           entry.fingerprint == fingerprint, entry.environment == environment {
            lock.unlock()
            return entry.content
        }
        lock.unlock()
        guard computeOnMiss else { return nil }
#if DEBUG
        NotificationCenter.default.post(name: didParse, object: objectID)
#endif
        let content = parse(isFromMe: isFromMe, chatPreviewText: chatPreviewText,
                            bodyText: bodyText, cleanedSnippet: cleanedSnippet, snippet: snippet)
        lock.lock()
        defer { lock.unlock() }
        guard acceptsAccountWork, generation == token else { return nil }
        if let objectID {
            cache.setObject(Entry(fingerprint: fingerprint, environment: environment, content: content), forKey: objectID)
        }
        return content
    }

    static func parse(
        isFromMe: Bool, chatPreviewText: String?, bodyText: String?,
        cleanedSnippet: String?, snippet: String?
    ) -> ForwardedMessageDisplayContent? {
        if let chatPreviewText, !chatPreviewText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let fallbackContent = firstForwardedDisplayContent(
                from: [bodyText, cleanedSnippet, snippet]
            )

            guard let chatPreviewContent = ForwardedMessageDisplayParser.parseForward(from: chatPreviewText) else {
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
            from: [bodyText, cleanedSnippet, snippet]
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
        from texts: [String?]
    ) -> ForwardedMessageDisplayContent? {
        for text in texts {
            if let content = ForwardedMessageDisplayParser.parseForward(from: text) {
                return content
            }
        }

        return nil
    }
}


extension MessageBubbleLoader {
    func forwardedDisplayContent(from request: MessageBubbleContentRequest, expectedGeneration: UInt64? = nil) -> ForwardedMessageDisplayContent? {
        ForwardedRowSummary.value(
            objectID: request.messageObjectID, isForwardedEmail: request.isForwardedEmail,
            isFromMe: request.isFromMe, chatPreviewText: request.chatPreviewText,
            bodyText: request.bodyText, cleanedSnippet: request.cleanedSnippet,
            snippet: request.snippet, computeOnMiss: true, expectedGeneration: expectedGeneration
        )
    }
}
