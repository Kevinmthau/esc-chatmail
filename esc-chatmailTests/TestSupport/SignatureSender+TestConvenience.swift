import Foundation
import CoreData
import SwiftSoup
@testable import esc_chatmail

// Test-only forms of the signature entry points that leave the sender out and pass
// `.unknown`.
//
// In the app every function between a derivation's entry point and a signature decision takes
// a required `sender: SignatureSender`, with no default and no sender-less overload, so a new
// app site that leaves the sender out does not compile (`SignatureSenderThreadingSourceTests`
// pins that). The tests that call the removers with a bare string have no message, and for
// them "no sender" is the truth: they pin what markers and line shape decide. These overloads
// keep those calls as they are written.
//
// Do not use one where the test's result is the reference that ingest, the repair or the
// loader must equal for a row that has a sender: pass that row's sender to both sides
// (`IngestCleanupSharingTests`, `OwnMessageSignOffPreviewTests`, `ChatPreviewRepairTests`).
// And never copy one into the app.

extension EmailDOMQuoteRemover {
    static func removeQuotes(from html: String?, mode: RemovalMode = .quotedAndSignatures) -> String? {
        removeQuotes(from: html, mode: mode, sender: .unknown)
    }

    static func truncateTrailingContactSignature(in document: Document) throws {
        try truncateTrailingContactSignature(in: document, sender: .unknown)
    }
}

extension HTMLQuoteRemover {
    static func removeQuotes(from html: String?, mode: RemovalMode = .quotedAndSignatures) -> String? {
        removeQuotes(from: html, mode: mode, sender: .unknown)
    }
}

extension HTMLCleanupFallback {
    static func cleanedHTML(from html: String, modes: [HTMLQuoteRemover.RemovalMode]) -> Result {
        cleanedHTML(from: html, modes: modes, sender: .unknown)
    }
}

extension PlainTextQuoteRemover {
    static func removeQuotes(from text: String?) -> String? {
        removeQuotes(from: text, sender: .unknown)
    }

    static func extractQuotes(from text: String, removingSignature: Bool = true) -> QuoteExtractionResult {
        extractQuotes(from: text, removingSignature: removingSignature, sender: .unknown)
    }

    static func removeSignature(from text: String) -> String {
        removeSignature(from: text, sender: .unknown)
    }
}

extension PlainTextSignatureRemover {
    static func removeSignature(from text: String) -> String {
        removeSignature(from: text, sender: .unknown)
    }

    static func removeTrailingContactSignature(from text: String) -> String {
        removeTrailingContactSignature(from: text, sender: .unknown)
    }
}

extension TextSnippetCreator {
    static func createSnippet(
        from text: String?,
        maxLength: Int = 5000,
        firstSentenceOnly: Bool = false
    ) -> String {
        createSnippet(from: text, maxLength: maxLength, firstSentenceOnly: firstSentenceOnly, sender: .unknown)
    }
}

extension ChatBubbleTextProcessorOptions {
    init(
        inputKind: ChatBubbleTextInputKind,
        sanitizeRawEmailSource: Bool = true,
        decodeHTMLEntities: Bool = true,
        formatSignOffLineBreaks: Bool = true,
        classifyRichContent: Bool = false
    ) {
        self.init(
            inputKind: inputKind,
            sanitizeRawEmailSource: sanitizeRawEmailSource,
            decodeHTMLEntities: decodeHTMLEntities,
            formatSignOffLineBreaks: formatSignOffLineBreaks,
            classifyRichContent: classifyRichContent,
            sender: .unknown
        )
    }
}

extension ChatBubbleTextProcessor {
    static func cleanedHTMLForProcessing(_ html: String) -> HTMLProcessingCleanupResult {
        cleanedHTMLForProcessing(html, sender: .unknown)
    }

    static func htmlCompatibilityFallback(
        from html: String?,
        classifyRichContent: Bool,
        formatSignOffLineBreaks: Bool = true
    ) -> ChatBubbleTextProcessingResult {
        htmlCompatibilityFallback(
            from: html,
            classifyRichContent: classifyRichContent,
            formatSignOffLineBreaks: formatSignOffLineBreaks,
            sender: .unknown
        )
    }

    static func plainTextOnlyFallback(
        from text: String?,
        sanitizeRawEmailSource: Bool = true,
        decodeHTMLEntities: Bool = true,
        formatSignOffLineBreaks: Bool = true
    ) -> ChatBubbleTextProcessingResult {
        plainTextOnlyFallback(
            from: text,
            sanitizeRawEmailSource: sanitizeRawEmailSource,
            decodeHTMLEntities: decodeHTMLEntities,
            formatSignOffLineBreaks: formatSignOffLineBreaks,
            sender: .unknown
        )
    }
}

extension MessageProcessor {
    static func deriveHTMLCleanedSnippet(from html: String?) -> String? {
        deriveHTMLCleanedSnippet(from: html, sender: .unknown)
    }

    static func deriveHTMLChatPreview(from html: String?) -> String? {
        deriveHTMLChatPreview(from: html, sender: .unknown)
    }

    static func deriveHTMLChatPreviewAndVerdict(
        from html: String?,
        classifiesRichContent: Bool,
        formatsSignOffLineBreaks: Bool = true
    ) -> ChatBubbleTextProcessingResult {
        deriveHTMLChatPreviewAndVerdict(
            from: html,
            classifiesRichContent: classifiesRichContent,
            formatsSignOffLineBreaks: formatsSignOffLineBreaks,
            sender: .unknown
        )
    }
}

extension RichContentClassifier {
    static func hasGenuineRichContentAfterCleanup(_ html: String) -> Bool {
        hasGenuineRichContentAfterCleanup(html, sender: .unknown)
    }
}

extension RichContentVerdictInputs {
    /// Inputs of a row with no sender evidence. A literal compared with a row's own inputs
    /// names that row's sender instead.
    init(messageID: String, isFromMe: Bool, bodyStorageURI: String?, bodyText: String?, snippet: String?) {
        self.init(
            messageID: messageID,
            isFromMe: isFromMe,
            bodyStorageURI: bodyStorageURI,
            bodyText: bodyText,
            snippet: snippet,
            sender: .unknown
        )
    }
}

extension MessageBubbleContentSource {
    static func processMessage(
        messageId: String,
        bodyStorageURI: String? = nil,
        handler: HTMLContentHandler,
        expectedAccountGeneration: HTMLContentAccountGeneration? = nil
    ) -> (plainText: String?, hasRichContent: Bool, quotedParts: [QuotedPart]) {
        processMessage(
            messageId: messageId,
            bodyStorageURI: bodyStorageURI,
            handler: handler,
            expectedAccountGeneration: expectedAccountGeneration,
            sender: .unknown
        )
    }
}

extension MessageBubbleContentRequest {
    /// A request for a row with no sender evidence: every signature decision of its load, and
    /// its cache keys, are `.unknown`'s. A test of what a real row's load does maps the row
    /// (`ChatMessageRowModelMapper`) and asks it for its request.
    init(
        messageID: String,
        bodyText: String?,
        chatPreviewText: String? = nil,
        bodyStorageURI: String?,
        cleanedSnippet: String?,
        snippet: String?,
        subject: String?,
        senderName: String?,
        hasHTMLSource: Bool,
        hasAttachments: Bool,
        isFromMe: Bool,
        isForwardedEmail: Bool,
        isLikelyCalendarInvite: Bool,
        effectiveSenderEmail: String?,
        attachmentSnapshots: [MessageBubbleAttachmentSnapshot],
        storedRichContentVerdict: RichContentVerdict = .unknown,
        messageObjectID: NSManagedObjectID? = nil
    ) {
        self.init(
            messageID: messageID,
            bodyText: bodyText,
            chatPreviewText: chatPreviewText,
            bodyStorageURI: bodyStorageURI,
            cleanedSnippet: cleanedSnippet,
            snippet: snippet,
            subject: subject,
            senderName: senderName,
            hasHTMLSource: hasHTMLSource,
            hasAttachments: hasAttachments,
            isFromMe: isFromMe,
            isForwardedEmail: isForwardedEmail,
            isLikelyCalendarInvite: isLikelyCalendarInvite,
            effectiveSenderEmail: effectiveSenderEmail,
            signatureSender: .unknown,
            attachmentSnapshots: attachmentSnapshots,
            storedRichContentVerdict: storedRichContentVerdict,
            messageObjectID: messageObjectID
        )
    }
}

extension MessageBubbleHTMLAnalysisBuilder {
    static func build(
        canonicalHTML: String?,
        parsedEmail: ParsedEmail? = nil,
        hasHTMLSourceHint: Bool,
        isForwardedEmail: Bool,
        isFromMe: Bool = false,
        isLikelyCalendarInvite: Bool,
        bodyText: String?,
        cleanedSnippet: String?,
        subject: String?,
        attachmentSnapshots: [MessageBubbleAttachmentSnapshot]
    ) -> MessageBubbleHTMLAnalysis {
        build(
            canonicalHTML: canonicalHTML,
            parsedEmail: parsedEmail,
            hasHTMLSourceHint: hasHTMLSourceHint,
            isForwardedEmail: isForwardedEmail,
            isFromMe: isFromMe,
            isLikelyCalendarInvite: isLikelyCalendarInvite,
            bodyText: bodyText,
            cleanedSnippet: cleanedSnippet,
            sender: .unknown,
            subject: subject,
            attachmentSnapshots: attachmentSnapshots
        )
    }

    static func build(
        messageID: String,
        bodyStorageURI: String?,
        hasHTMLSourceHint: Bool,
        isForwardedEmail: Bool,
        isFromMe: Bool = false,
        isLikelyCalendarInvite: Bool,
        bodyText: String?,
        cleanedSnippet: String?,
        subject: String?,
        attachmentSnapshots: [MessageBubbleAttachmentSnapshot],
        handler: HTMLContentHandler
    ) -> MessageBubbleHTMLAnalysis {
        build(
            messageID: messageID,
            bodyStorageURI: bodyStorageURI,
            hasHTMLSourceHint: hasHTMLSourceHint,
            isForwardedEmail: isForwardedEmail,
            isFromMe: isFromMe,
            isLikelyCalendarInvite: isLikelyCalendarInvite,
            bodyText: bodyText,
            cleanedSnippet: cleanedSnippet,
            sender: .unknown,
            subject: subject,
            attachmentSnapshots: attachmentSnapshots,
            handler: handler
        )
    }
}

extension EmailPreviewPipelineRequest {
    init(
        messageId: String,
        bodyStorageURI: String?,
        bodyText: String?,
        cleanedSnippet: String?,
        senderName: String?,
        senderEmail: String?,
        subject: String?,
        isNewsletter: Bool,
        isForwardedEmail: Bool,
        cleanupMode: HTMLContentCleanupMode,
        isDarkMode: Bool,
        isLikelyCalendarInvite: Bool = false
    ) {
        self.init(
            messageId: messageId,
            bodyStorageURI: bodyStorageURI,
            bodyText: bodyText,
            cleanedSnippet: cleanedSnippet,
            senderName: senderName,
            senderEmail: senderEmail,
            subject: subject,
            isNewsletter: isNewsletter,
            isForwardedEmail: isForwardedEmail,
            cleanupMode: cleanupMode,
            sender: .unknown,
            isDarkMode: isDarkMode,
            isLikelyCalendarInvite: isLikelyCalendarInvite
        )
    }
}

extension HTMLContentLoader {
    func loadContent(
        messageId: String,
        bodyStorageURI: String?,
        bodyText: String? = nil,
        senderEmail: String? = nil,
        subject: String? = nil,
        isDarkMode: Bool,
        cleanupMode: HTMLContentCleanupMode = .none,
        displayPurpose: HTMLDisplayPurpose = .preview,
        originalHTMLPreference: OriginalEmailHTMLPreference = .automatic,
        expectedAccountGeneration: HTMLContentAccountGeneration? = nil
    ) async -> HTMLLoadResult {
        await loadContent(
            messageId: messageId,
            bodyStorageURI: bodyStorageURI,
            bodyText: bodyText,
            senderEmail: senderEmail,
            subject: subject,
            isDarkMode: isDarkMode,
            cleanupMode: cleanupMode,
            sender: .unknown,
            displayPurpose: displayPurpose,
            originalHTMLPreference: originalHTMLPreference,
            expectedAccountGeneration: expectedAccountGeneration
        )
    }

    func loadContentWithTimeout(
        messageId: String,
        bodyStorageURI: String?,
        bodyText: String? = nil,
        senderEmail: String? = nil,
        subject: String? = nil,
        isDarkMode: Bool,
        cleanupMode: HTMLContentCleanupMode = .none,
        displayPurpose: HTMLDisplayPurpose = .preview,
        originalHTMLPreference: OriginalEmailHTMLPreference = .automatic,
        timeout: TimeInterval = 5.0,
        expectedAccountGeneration: HTMLContentAccountGeneration? = nil
    ) async -> HTMLLoadResult {
        await loadContentWithTimeout(
            messageId: messageId,
            bodyStorageURI: bodyStorageURI,
            bodyText: bodyText,
            senderEmail: senderEmail,
            subject: subject,
            isDarkMode: isDarkMode,
            cleanupMode: cleanupMode,
            sender: .unknown,
            displayPurpose: displayPurpose,
            originalHTMLPreference: originalHTMLPreference,
            timeout: timeout,
            expectedAccountGeneration: expectedAccountGeneration
        )
    }

    func preparePreviewHTML(
        fromCanonicalHTML canonicalHTML: String,
        messageId: String,
        bodyText: String? = nil,
        senderEmail: String? = nil,
        subject: String? = nil,
        isDarkMode: Bool,
        cleanupMode: HTMLContentCleanupMode = .none,
        expectedAccountGeneration: HTMLContentAccountGeneration? = nil
    ) async -> String? {
        await preparePreviewHTML(
            fromCanonicalHTML: canonicalHTML,
            messageId: messageId,
            bodyText: bodyText,
            senderEmail: senderEmail,
            subject: subject,
            isDarkMode: isDarkMode,
            cleanupMode: cleanupMode,
            sender: .unknown,
            expectedAccountGeneration: expectedAccountGeneration
        )
    }

    func prepareHTMLForDisplay(_ html: String, cleanupMode: HTMLContentCleanupMode) -> String {
        prepareHTMLForDisplay(html, cleanupMode: cleanupMode, sender: .unknown)
    }
}
