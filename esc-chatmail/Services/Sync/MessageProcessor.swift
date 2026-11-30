import Foundation
import CoreData
import CryptoKit

/// `@unchecked Sendable`: all stored state is immutable (`let`) and Sendable, so instances
/// are safe to share across concurrency domains. Kept non-final so tests can subclass and
/// stub `processGmailMessage`; subclasses must likewise only add immutable Sendable state.
class MessageProcessor: @unchecked Sendable {
    /// Bounds raw body bytes retained for the second MIME-tree walk. With the
    /// six-message preparation limit this caps memoized payloads at roughly
    /// 12 MiB while still covering normal large Gmail body parts.
    private static let attachmentFetchMemoMaxSuccessBytes = 2 * 1024 * 1024

    /// How many network fetches the embedded-HTML salvage probe may issue for one message
    /// (`ProbeFetchBudget`): a part the fetch memo answers costs nothing, so the main walk's
    /// fetches are free where the memo kept them (successes up to its 2 MiB, and deterministic
    /// failures), and a larger part the main walk fetched is fetched again and counts. A message
    /// with no HTML and many unnamed text parts made one `attachments.get` per part, serially,
    /// which could hold a sync batch or a background refresh for minutes (architecture review
    /// 2026-11, gap-message-shape-extremes#6). Web's probe (`parse.ts`) counts the same thing; its
    /// memo also holds a rejected fetch, so a failed part is never fetched twice there, where on
    /// iOS a transient failure in the main walk fails the message before the probe runs.
    /// Unmeasured; the review's number.
    static let embeddedHTMLProbeFetchBudget = 8

    private let emailTextProcessor = EmailTextProcessor.self
    private let emailNormalizer = EmailNormalizer.self
    private let previewClassifier = EmailPreviewClassifier()
    private let fetchAttachmentData: @Sendable (_ messageId: String, _ attachmentId: String) async throws -> Data

    init(
        fetchAttachmentData: (@Sendable (_ messageId: String, _ attachmentId: String) async throws -> Data)? = nil
    ) {
        self.fetchAttachmentData = fetchAttachmentData ?? { messageId, attachmentId in
            let apiClient = await SharedGmailAPIClient.client()
            return try await apiClient.getAttachment(messageId: messageId, attachmentId: attachmentId)
        }
    }

    /// - Throws: errors from fetching large body parts (Gmail returns bodies
    ///   >~25KB by attachmentId). A thrown error means the message's content
    ///   could not be fully materialized and it must NOT be persisted as-is —
    ///   callers map it to a blocking per-message failure (or a run abort for
    ///   account-scoped API failures) so the cursor cannot advance past a
    ///   silently body-less message. Deterministic per-part failures (404,
    ///   undecodable response) do not throw: retrying cannot materialize the
    ///   part, so the message persists without it. Failures of the
    ///   best-effort embedded-HTML salvage probe never throw either (except
    ///   account-scoped failures/cancellation) — by then the body verdict is
    ///   already decided.
    func processGmailMessage(
        _ gmailMessage: GmailMessage,
        myAliases: Set<String>,
        sendAsAliases: [SendAsAlias] = []
    ) async throws -> ProcessedMessage? {
        guard let payload = gmailMessage.payload,
              let headers = payload.headers else { return nil }

        var processedMessage = ProcessedMessage()
        processedMessage.id = gmailMessage.id
        processedMessage.gmThreadId = gmailMessage.threadId ?? ""
        processedMessage.snippet = gmailMessage.snippet

        // Process internal date
        if let internalDateStr = gmailMessage.internalDate,
           let internalDateMs = Double(internalDateStr) {
            processedMessage.internalDate = Date(timeIntervalSince1970: internalDateMs / 1000)
        } else {
            processedMessage.internalDate = Date()
        }

        // Process headers
        processedMessage.headers = extractHeaders(
            from: headers,
            myAliases: myAliases,
            sendAsAliases: sendAsAliases,
            isSentMessage: gmailMessage.labelIds?.contains("SENT") == true
        )

        // Process content (may fetch large body parts via API)
        let fetchMemo = AttachmentFetchMemo(
            maxSuccessBytes: Self.attachmentFetchMemoMaxSuccessBytes
        )
        let content = try await extractContent(from: payload, messageId: gmailMessage.id, fetchMemo: fetchMemo)
        // Text derivation reads the whole body several times and none of its
        // steps can be interrupted, so a cancelled run (an expired background
        // task, an account transition) is answered between them: thrown as
        // `CancellationError`, which records no verdict for the message
        // (`MessagePersister.prepareMessage`).
        try Task.checkCancellation()
        processedMessage.htmlBody = content.html
        processedMessage.plainTextBody = resolvedPlainTextBody(
            plainText: content.plainText,
            html: content.html
        )

        // Process labels
        if let labelIds = gmailMessage.labelIds {
            processedMessage.labelIds = labelIds
            processedMessage.isUnread = labelIds.contains("UNREAD")
        }

        // `hasAttachments` counts any attachmentId, a large body's included:
        // it is the bubble's cue to recover HTML for a row with no body.
        // `extractAttachments` leaves body parts out.
        processedMessage.hasAttachments = checkForAttachments(in: payload)
        processedMessage.attachmentInfo = extractAttachments(from: payload)
        if !processedMessage.attachmentInfo.isEmpty {
            processedMessage.hasAttachments = true
        }
        // Ahead of the text derivation: its HTML (`storedHTML`) is the string
        // the preview and the rich-content pre-run are derived from.
        processedMessage.canonicalContent = canonicalContent(
            html: content.html,
            plainText: content.plainText,
            attachmentInfo: processedMessage.attachmentInfo
        )

        try Task.checkCancellation()
        processedMessage.cleanedSnippet = createCleanedSnippet(html: content.html, plainText: content.plainText, snippet: gmailMessage.snippet, isFromMe: processedMessage.headers.isFromMe)

        // One cleanup of the stored HTML gives both the chat preview and the
        // rich-content pre-run (content-pipeline-cpu#2), which used to run the
        // cleanup chain again in `MessagePersister`. Derived from the trimmed
        // string the persister saves and `ChatPreviewRepair` re-derives from,
        // never the untrimmed part, and the pre-run is reused only for the
        // exact string it was computed on. The two derive alike for every
        // golden-corpus input (`IngestCleanupSharingTests`); they differ only
        // where trailing whitespace fell inside an element left open to the
        // end (a plain-text part with a bare `<bob@example.com>`), and there
        // ingest now gives the preview the repair already gave.
        try Task.checkCancellation()
        let classifiesRichContent = MessagePersister.richContentPrerunApplies(to: processedMessage)
        var storedHTMLDerivation: ChatBubbleTextProcessingResult?
        let storedHTML = processedMessage.storedHTML
        func derivedFromStoredHTML() -> ChatBubbleTextProcessingResult {
            if let storedHTMLDerivation {
                return storedHTMLDerivation
            }
            let derived = Self.deriveHTMLChatPreviewAndVerdict(
                from: storedHTML,
                classifiesRichContent: classifiesRichContent
            )
            storedHTMLDerivation = derived
            return derived
        }
        processedMessage.chatPreviewText = createChatPreviewText(
            htmlPreview: { derivedFromStoredHTML().mainText },
            plainText: content.plainText,
            snippet: gmailMessage.snippet,
            isOutgoingForward: processedMessage.headers.isFromMe &&
                ForwardingHeuristics.isForwardedSubject(processedMessage.headers.subject)
        )
        if classifiesRichContent, let storedHTML {
            processedMessage.richContentPrerun = RichContentPrerun(
                html: storedHTML,
                isRich: derivedFromStoredHTML().hasRichContent
            )
        }

        try Task.checkCancellation()
        // Detect if this is a newsletter/promotion
        processedMessage.isNewsletter = isNewsletterOrPromotion(
            labelIds: processedMessage.labelIds,
            headers: processedMessage.headers,
            html: content.html,
            plainText: content.plainText
        )

        return processedMessage
    }

    private func resolvedPlainTextBody(plainText: String?, html: String?) -> String? {
        if let normalizedPlainText = normalizedPlainTextBody(plainText) {
            return normalizedPlainText
        }

        guard let html else { return nil }
        let extracted = TextProcessing.extractPlainText(from: html)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return extracted.isEmpty ? nil : extracted
    }

    private func normalizedPlainTextBody(_ plainText: String?) -> String? {
        guard let plainText else { return nil }

        let normalized = RawEmailSourceSanitizer.extractDisplayText(from: plainText)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return normalized.isEmpty ? nil : normalized
    }

    // MARK: - Newsletter Detection

    /// Signals that indicate an email may be a newsletter or promotion
    enum NewsletterSignal: String, CaseIterable {
        // Gmail categorization
        case gmailPromotions = "gmail_promotions"
        case gmailUpdates = "gmail_updates"
        case gmailForums = "gmail_forums"

        // Headers
        case listUnsubscribe = "list_unsubscribe"
        case listUnsubscribePostOneClick = "list_unsubscribe_post_one_click"
        case listId = "list_id"
        case precedenceBulk = "precedence_bulk"

        // Sender patterns - strong indicators
        case senderNoreply = "sender_noreply"
        case senderNewsletter = "sender_newsletter"
        case senderMarketing = "sender_marketing"

        // Sender patterns - weak indicators
        case senderNotifications = "sender_notifications"
        case senderSupport = "sender_support"

        // Other signals
        case replyToMismatch = "reply_to_mismatch"
        case highRecipientCount = "high_recipient_count"
        case veryHighRecipientCount = "very_high_recipient_count"

        // Subject patterns - strong
        case subjectDiscount = "subject_discount"
        case subjectNewsletter = "subject_newsletter"
        case subjectUrgency = "subject_urgency"

        // Subject patterns - weak
        case subjectPeriodic = "subject_periodic"
    }

    /// Result of newsletter detection with score and triggered signals
    struct NewsletterDetectionResult {
        let isNewsletter: Bool
        let score: Int
        let signals: [NewsletterSignal]

        static let threshold = 50
    }

    /// Calculates newsletter score using weighted signals
    /// Returns true if score >= 50 (threshold)
    private func isNewsletterOrPromotion(
        labelIds: [String],
        headers: ProcessedHeaders,
        html: String?,
        plainText: String?
    ) -> Bool {
        let headerResult = calculateNewsletterScore(labelIds: labelIds, headers: headers)
        if headerResult.isNewsletter {
            return true
        }

        guard let html else {
            return false
        }

        let senderEmail = headers.from.flatMap { emailNormalizer.extractEmail(from: $0) }
        let contentClassification = previewClassifier.classify(
            canonicalHTML: html,
            bodyText: plainText,
            senderEmail: senderEmail,
            subject: headers.subject
        )

        return contentClassification.kind == .newsletter
    }

    /// Calculates newsletter detection score with detailed signal tracking
    func calculateNewsletterScore(labelIds: [String], headers: ProcessedHeaders) -> NewsletterDetectionResult {
        var score = 0
        var signals: [NewsletterSignal] = []

        // Gmail categorization (ML-based, generally accurate)
        if labelIds.contains("CATEGORY_PROMOTIONS") {
            score += 40
            signals.append(.gmailPromotions)
        }
        if labelIds.contains("CATEGORY_UPDATES") {
            score += 30
            signals.append(.gmailUpdates)
        }
        if labelIds.contains("CATEGORY_FORUMS") {
            score += 20
            signals.append(.gmailForums)
        }

        // Mailing list headers
        if headers.listUnsubscribe != nil {
            score += 35
            signals.append(.listUnsubscribe)
        }
        if let listUnsubscribePost = headers.listUnsubscribePost?.lowercased(),
           listUnsubscribePost.contains("list-unsubscribe=one-click") {
            score += 20
            signals.append(.listUnsubscribePostOneClick)
        }
        if headers.listId != nil {
            score += 25
            signals.append(.listId)
        }

        // Precedence header
        if let precedence = headers.precedence?.lowercased(),
           ["bulk", "list", "junk"].contains(precedence) {
            score += 30
            signals.append(.precedenceBulk)
        }

        // Sender patterns - use else-if to only count the strongest matching signal
        // This prevents double-counting when an address like "marketing-notifications@" matches multiple patterns
        if let from = headers.from?.lowercased() {
            // Check patterns in order of specificity/strength (strongest first)
            let newsletterPatterns = ["newsletter@", "marketing@", "promo@", "promotions@"]
            let strongPatterns = ["noreply@", "no-reply@", "donotreply@", "do-not-reply@"]
            let notificationPatterns = ["notifications@", "alerts@", "digest@", "updates@", "news@", "mailer@"]
            let supportPatterns = ["support@", "hello@", "team@", "info@"]

            if newsletterPatterns.contains(where: { from.contains($0) }) {
                // Strongest indicator - explicit newsletter/marketing sender
                score += 35
                signals.append(.senderNewsletter)
            } else if strongPatterns.contains(where: { from.contains($0) }) {
                // Strong indicator - no-reply addresses
                score += 25
                signals.append(.senderNoreply)
            } else if notificationPatterns.contains(where: { from.contains($0) }) {
                // Weak indicator - could be legitimate notifications
                score += 20
                signals.append(.senderNotifications)
            } else if supportPatterns.contains(where: { from.contains($0) }) {
                // Very weak indicator - often legitimate
                score += 5
                signals.append(.senderSupport)
            }
        }

        // Reply-To mismatch (weak signal - many legitimate uses)
        if let from = headers.from?.lowercased(),
           let replyTo = headers.replyTo?.lowercased() {
            let fromEmail = emailNormalizer.extractEmail(from: from)?.lowercased()
            let replyToEmail = emailNormalizer.extractEmail(from: replyTo)?.lowercased()
            if let fromEmail = fromEmail, let replyToEmail = replyToEmail,
               fromEmail != replyToEmail {
                score += 10
                signals.append(.replyToMismatch)
            }
        }

        // Recipient count (higher threshold to reduce false positives)
        let totalRecipients = headers.to.count + headers.cc.count
        if totalRecipients > 50 {
            score += 25
            signals.append(.veryHighRecipientCount)
        } else if totalRecipients > 20 {
            score += 15
            signals.append(.highRecipientCount)
        }

        // Subject patterns
        if let subject = headers.subject?.lowercased() {
            // Strong marketing indicators
            let discountPatterns = ["% off", "sale", "discount"]
            if discountPatterns.contains(where: { subject.contains($0) }) {
                score += 15
                signals.append(.subjectDiscount)
            }

            let newsletterPatterns = ["newsletter", "digest"]
            if newsletterPatterns.contains(where: { subject.contains($0) }) {
                score += 20
                signals.append(.subjectNewsletter)
            }

            let urgencyPatterns = ["unsubscribe", "limited time", "don't miss", "act now", "expires", "special offer"]
            if urgencyPatterns.contains(where: { subject.contains($0) }) {
                score += 20
                signals.append(.subjectUrgency)
            }

            // Weak indicators (could be legitimate recurring updates)
            let periodicPatterns = ["weekly", "monthly"]
            if periodicPatterns.contains(where: { subject.contains($0) }) {
                score += 5
                signals.append(.subjectPeriodic)
            }
        }

        let isNewsletter = score >= NewsletterDetectionResult.threshold

        #if DEBUG
        if !signals.isEmpty {
            Log.debug("Newsletter detection: score=\(score) threshold=\(NewsletterDetectionResult.threshold) isNewsletter=\(isNewsletter) signals=\(signals.map { $0.rawValue })", category: .sync)
        }
        #endif

        return NewsletterDetectionResult(isNewsletter: isNewsletter, score: score, signals: signals)
    }
    
    private func extractHeaders(
        from headers: [MessageHeader],
        myAliases: Set<String>,
        sendAsAliases: [SendAsAlias],
        isSentMessage: Bool
    ) -> ProcessedHeaders {
        var processedHeaders = ProcessedHeaders()

        for header in headers {
            switch header.name.lowercased() {
            case "subject":
                // Subject is unstructured text: safe to decode the whole
                // value (unlike address headers, which are parsed first and
                // decoded per display-name phrase).
                processedHeaders.subject = RFC2047Decoder.decode(header.value)
            case "from":
                processedHeaders.from = header.value
                if let email = emailNormalizer.extractEmail(from: header.value) {
                    processedHeaders.isFromMe = myAliases.contains(normalizedEmail(email))
                }
            case "to":
                processedHeaders.rawToHeader = header.value
                processedHeaders.to = parseEmailAddresses(from: header.value)
            case "cc":
                processedHeaders.rawCcHeader = header.value
                processedHeaders.cc = parseEmailAddresses(from: header.value)
            case "bcc":
                processedHeaders.bcc = parseEmailAddresses(from: header.value)
            case "reply-to":
                processedHeaders.replyTo = header.value
            case "in-reply-to":
                processedHeaders.inReplyTo = header.value
            case "references":
                processedHeaders.references = header.value.split(separator: " ").map(String.init)
            case "message-id":
                processedHeaders.messageId = header.value
            case "list-unsubscribe":
                processedHeaders.listUnsubscribe = header.value
            case "list-unsubscribe-post":
                processedHeaders.listUnsubscribePost = header.value
            case "list-id":
                processedHeaders.listId = header.value
            case "precedence":
                processedHeaders.precedence = header.value
            default:
                break
            }
        }

        let replyFromResolution = ReplyFromAddressResolver(
            sendAsAliases: sendAsAliases
        ).resolve(headers: headers, isSentMessage: isSentMessage)
        processedHeaders.deliveredToAddress = replyFromResolution.deliveredToAddress
        processedHeaders.replyFromAddress = replyFromResolution.replyFromAddress

        return processedHeaders
    }
    
    private func parseEmailAddresses(from headerValue: String) -> [EmailAddress] {
        EmailAddressListParser.mailboxes(from: headerValue)
    }
    
    private func extractContent(
        from part: MessagePart,
        messageId: String,
        fetchMemo: AttachmentFetchMemo
    ) async throws -> (html: String?, plainText: String?) {
        // Every leaf the body takes, a continuation segment's included, is
        // decoded or fetched under `fetchLargeBodyContent`'s contract: a
        // transient failure throws, and only a 404 or an undecodable response
        // leaves that one part out (`MIMEBodyExtractor`).
        func decodedBody(_ part: MessagePart) async throws -> String? {
            if let data = part.body?.data {
                return decodeBody(data, headers: part.headers)
            }

            if let attachmentId = part.body?.attachmentId {
                return try await fetchLargeBodyContent(
                    attachmentId: attachmentId,
                    messageId: messageId,
                    headers: part.headers,
                    fetchMemo: fetchMemo
                )
            }

            return nil
        }

        var extracted = try await MIMEBodyExtractor.extract(from: part, decodedBody: decodedBody)

        // Don't clean HTML content here - preserve original for display
        // The cleaning will be done only when creating snippets

        if extracted.html == nil {
            let probeBudget = ProbeFetchBudget(fetches: Self.embeddedHTMLProbeFetchBudget)
            extracted.html = try await extractEmbeddedHTMLFromTextualBodies(
                from: part,
                messageId: messageId,
                fetchMemo: fetchMemo,
                probeBudget: probeBudget
            )
            if probeBudget.isSpent {
                Log.info(
                    "Embedded-HTML probe stopped at its fetch budget (\(Self.embeddedHTMLProbeFetchBudget)) for message \(Log.hashIdentifier(messageId))",
                    category: .sync
                )
            }
        }

        return (extracted.html, normalizedPlainTextBody(extracted.plainText))
    }

    private func canonicalContent(
        html: String?,
        plainText: String?,
        attachmentInfo: [AttachmentInfo]
    ) -> CanonicalEmailContent? {
        let inlineContentIDs = attachmentInfo.compactMap(\.contentId)
        if html?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            return CanonicalEmailContent(
                html: html,
                plainText: plainText,
                sourceKind: .html,
                sourceLocation: .messageFile,
                inlineAttachmentContentIDs: inlineContentIDs
            )
        }

        if plainText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            return CanonicalEmailContent(
                html: nil,
                plainText: plainText,
                sourceKind: .plainText,
                sourceLocation: .plainText,
                inlineAttachmentContentIDs: inlineContentIDs
            )
        }

        return nil
    }

    /// Best-effort salvage probe for HTML embedded in textual bodies. The
    /// message's body verdict was already decided by the main extraction by
    /// the time this runs, so a failed probe fetch must NOT fail the message —
    /// non-account-scoped errors are swallowed and the probe simply yields
    /// nothing. Only account-scoped API failures and task cancellation
    /// propagate. Once its fetch budget is spent it fetches nothing more, which
    /// is the same deterministic, non-throwing outcome as finding nothing (the
    /// main walk already gave the message its body); candidates that cost no
    /// fetch, inline data and parts the memo holds, are still read.
    ///
    /// A file attachment is never a body, nor is anything inside it, so the
    /// probe neither reads it nor walks into it, as web's probe and the HTML
    /// recovery do not.
    private func extractEmbeddedHTMLFromTextualBodies(
        from part: MessagePart,
        messageId: String,
        fetchMemo: AttachmentFetchMemo,
        probeBudget: ProbeFetchBudget
    ) async throws -> String? {
        guard !MIMEBodyExtractor.isAttachmentContentPart(part) else { return nil }
        var decodedText: String?
        do {
            decodedText = try await decodedTextualBody(
                from: part,
                messageId: messageId,
                fetchMemo: fetchMemo,
                probeBudget: probeBudget
            )
        } catch {
            if let apiError = error as? APIError, apiError.isAccountScopedSyncAbort {
                throw apiError
            }
            if error is CancellationError {
                throw error
            }
            Log.debug("Skipping embedded-HTML probe for message \(messageId): \(error)", category: .sync)
            decodedText = nil
        }
        if let decodedText,
           let extractedHTML = RawEmailSourceSanitizer.extractHTMLText(from: decodedText) {
            let trimmed = extractedHTML.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }

        if let parts = part.parts {
            for subpart in parts {
                if let html = try await extractEmbeddedHTMLFromTextualBodies(
                    from: subpart,
                    messageId: messageId,
                    fetchMemo: fetchMemo,
                    probeBudget: probeBudget
                ) {
                    return html
                }
            }
        }

        return nil
    }

    private func decodedTextualBody(
        from part: MessagePart,
        messageId: String,
        fetchMemo: AttachmentFetchMemo,
        probeBudget: ProbeFetchBudget
    ) async throws -> String? {
        // Only a text or message part, or one with no type, can hold raw source (the filter web's
        // probe and the HTML recovery use).
        guard MIMEBodyExtractor.canHoldEmbeddedRawSource(
            mimeType: MIMEBodyExtractor.resolvedMimeType(for: part)
        ) else { return nil }
        if let data = part.body?.data {
            return decodeBody(data, headers: part.headers)
        }

        // File attachments (PDFs, images, archives) never reach here: they are
        // never message bodies, and downloading one to probe for embedded HTML
        // wastes bandwidth and adds needless failure modes.
        if let attachmentId = part.body?.attachmentId {
            // A part the memo answers costs nothing; any other is a network fetch the probe
            // issues and spends one of the budget.
            guard probeBudget.admitsFetch(of: attachmentId, memo: fetchMemo) else { return nil }
            return try await fetchLargeBodyContent(
                attachmentId: attachmentId,
                messageId: messageId,
                headers: part.headers,
                fetchMemo: fetchMemo
            )
        }

        return nil
    }

    /// The embedded-HTML probe's fetches for one `processGmailMessage` call,
    /// beside its `AttachmentFetchMemo` and as short-lived: a part the memo
    /// already holds costs nothing, any other spends one, and a fetch asked for
    /// once none is left is refused and marks the budget spent, which ends the
    /// probe. Per call, never shared, so `MessageProcessor`'s immutable state
    /// is unchanged. `@unchecked Sendable`: `remaining` and `spent` are read
    /// and written only under `lock`.
    final class ProbeFetchBudget: @unchecked Sendable {
        /// Guards `remaining` and `spent`.
        private let lock = NSLock()
        private var remaining: Int
        private var spent = false

        init(fetches: Int) {
            remaining = max(0, fetches)
        }

        var isSpent: Bool {
            lock.lock()
            defer { lock.unlock() }
            return spent
        }

        func admitsFetch(of attachmentId: String, memo: AttachmentFetchMemo) -> Bool {
            if memo.holdsOutcome(for: attachmentId) { return true }
            lock.lock()
            defer { lock.unlock() }
            guard remaining > 0 else {
                spent = true
                return false
            }
            remaining -= 1
            return true
        }
    }

    /// Per-`processGmailMessage` memo of attachment fetches, keyed by
    /// attachmentId. The main extraction and the embedded-HTML salvage probe
    /// both walk the part tree, so without this the probe re-downloads bytes
    /// the extraction already fetched. Only outcomes a retry cannot change
    /// are memoized: successes, and the deterministic per-part failures that
    /// `fetchLargeBodyContent` maps to nil. Transient failures are never
    /// recorded — the salvage probe swallows them and keeps walking, and a
    /// later part sharing the same attachmentId deserves the real retry the
    /// pre-memo code performed.
    final class AttachmentFetchMemo: @unchecked Sendable {
        private let maxSuccessBytes: Int
        private let lock = NSLock()
        private var outcomes: [String: Result<Data, any Error>] = [:]
        private var cachedSuccessBytes = 0

        init(maxSuccessBytes: Int) {
            self.maxSuccessBytes = max(0, maxSuccessBytes)
        }

        func data(
            for attachmentId: String,
            fetch: @Sendable () async throws -> Data
        ) async throws -> Data {
            try Task.checkCancellation()

            if let memoized = memoizedOutcome(for: attachmentId) {
                return try memoized.get()
            }

            do {
                let data = try await fetch()
                try Task.checkCancellation()
                recordIfAdmitted(
                    .success(data),
                    byteCost: data.count,
                    for: attachmentId
                )
                return data
            } catch {
                try Task.checkCancellation()
                if Self.isDeterministicPerPartFailure(error) {
                    recordIfAdmitted(.failure(error), byteCost: 0, for: attachmentId)
                }
                throw error
            }
        }

        /// Mirrors the failure classes `fetchLargeBodyContent` treats as
        /// deterministic (returns nil for). Divergence is safe: an error
        /// wrongly deemed transient just re-fetches, and a replayed error is
        /// classified identically both times.
        private static func isDeterministicPerPartFailure(_ error: any Error) -> Bool {
            guard let apiError = error as? APIError else { return false }
            switch apiError {
            case .notFound, .invalidData, .decodingError:
                return true
            default:
                return false
            }
        }

        /// Whether a fetch of `attachmentId` would be answered from the memo.
        func holdsOutcome(for attachmentId: String) -> Bool {
            memoizedOutcome(for: attachmentId) != nil
        }

        private func memoizedOutcome(for attachmentId: String) -> Result<Data, any Error>? {
            lock.lock()
            defer { lock.unlock() }
            return outcomes[attachmentId]
        }

        private func recordIfAdmitted(
            _ outcome: Result<Data, any Error>,
            byteCost: Int,
            for attachmentId: String
        ) {
            lock.lock()
            defer { lock.unlock() }

            // Preserve the first stable result when duplicate MIME parts race
            // on the same attachment ID.
            guard outcomes[attachmentId] == nil else { return }

            if case .success = outcome {
                // Returning the fetched bytes does not require retaining them.
                // Once this per-message budget is full, a later MIME-tree walk
                // may refetch the part rather than growing memory without bound.
                guard byteCost <= maxSuccessBytes - cachedSuccessBytes else { return }
                cachedSuccessBytes += byteCost
            }

            outcomes[attachmentId] = outcome
        }
    }

    /// Fetches large body content via the attachment API.
    /// Gmail serves some body parts by attachmentId instead of inline data; where it starts
    /// is not measured here (an outside measurement put it near 3 MB, with a 300 KB body still
    /// inline). The bytes are the sender's own and are read by the part's charset
    /// (`TransferEncodingDecoder.fetchedBodyText`).
    ///
    /// Error contract: deterministic per-part failures return nil — a 404
    /// (attachment gone server-side) or an undecodable response
    /// (invalidData/decodingError) repeats on every fetch, so blocking the
    /// message on them could only end in abandonment; the message still
    /// persists without this part. Every other failure (rate limit, quota,
    /// network, auth) throws: swallowing it here would persist the message
    /// with a silently empty body, count it as a truthful persistence
    /// success, and advance the cursor past content that was never stored —
    /// reconciliation only checks for missing IDs, so nothing would ever
    /// heal it.
    private func fetchLargeBodyContent(
        attachmentId: String,
        messageId: String,
        headers: [MessageHeader]?,
        fetchMemo: AttachmentFetchMemo
    ) async throws -> String? {
        do {
            let attachmentData = try await fetchMemo.data(for: attachmentId) {
                try await self.fetchAttachmentData(messageId, attachmentId)
            }
            return TransferEncodingDecoder.fetchedBodyText(attachmentData, headers: headers)
        } catch let error as APIError {
            switch error {
            case .notFound:
                Log.warning("Large body \(hashed: attachmentId) for message \(hashed: messageId) gone server-side (404); persisting without it", category: .sync)
                return nil
            case .invalidData, .decodingError:
                Log.warning("Large body \(hashed: attachmentId) for message \(hashed: messageId) undecodable (deterministic); persisting without it: \(error: error)", category: .sync)
                return nil
            default:
                Log.warning("Failed to fetch large body \(hashed: attachmentId) for message \(hashed: messageId): \(error: error)", category: .sync)
                throw error
            }
        } catch {
            Log.warning("Failed to fetch large body \(hashed: attachmentId) for message \(hashed: messageId): \(error: error)", category: .sync)
            throw error
        }
    }
    
    /// An inline `body.data` as text (`TransferEncodingDecoder`, which sync, recovery and raw
    /// source share).
    private func decodeBody(_ data: String, headers: [MessageHeader]?) -> String? {
        guard let text = TransferEncodingDecoder.inlineBodyText(data, headers: headers) else {
            Log.debug("Failed to decode Base64", category: .sync)
            return nil
        }
        return text
    }
    
    private func createCleanedSnippet(html: String?, plainText: String?, snippet: String?, isFromMe: Bool) -> String? {
        if let html = html {
            let snippetReadyHTML = prepareHTMLForSnippet(html)
            // First try to remove quoted content for snippets
            let cleanedHTML = EmailTextProcessor.removeQuotedFromHTML(snippetReadyHTML) ?? snippetReadyHTML
            let plainFromHTML = EmailTextProcessor.extractPlainFromHTML(cleanedHTML)
            let result = EmailTextProcessor.createCleanSnippet(from: plainFromHTML, maxLength: Int.max, firstSentenceOnly: false)

            // If quote removal stripped everything, try without HTML quote removal
            if result.isEmpty {
                let plainFromRawHTML = EmailTextProcessor.extractPlainFromHTML(snippetReadyHTML)
                let fallbackResult = EmailTextProcessor.createCleanSnippet(from: plainFromRawHTML, maxLength: Int.max, firstSentenceOnly: false)
                if !fallbackResult.isEmpty {
                    return fallbackResult
                }
            } else {
                return result
            }
        }

        if let plainText = plainText {
            let sanitizedPlainText = RawEmailSourceSanitizer.extractDisplayText(from: plainText)
            let result = EmailTextProcessor.createCleanSnippet(from: sanitizedPlainText, maxLength: Int.max, firstSentenceOnly: false)
            if !result.isEmpty {
                return result
            }
        }

        if let snippet = snippet {
            let sanitizedSnippet = RawEmailSourceSanitizer.extractDisplayText(from: snippet)
            let result = EmailTextProcessor.createCleanSnippet(from: sanitizedSnippet, maxLength: Int.max, firstSentenceOnly: false)
            if !result.isEmpty {
                return result
            }
            // Ultimate fallback: return raw snippet if all cleaning strips it
            return sanitizedSnippet.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return nil
    }

    private func createChatPreviewText(
        htmlPreview: () -> String?,
        plainText: String?,
        snippet: String?,
        isOutgoingForward: Bool = false
    ) -> String? {
        if isOutgoingForward {
            let outgoingForwardPreview = createOutgoingForwardChatPreviewText(
                plainText: plainText,
                snippet: snippet
            )
            if outgoingForwardPreview.handled {
                return outgoingForwardPreview.text
            }
        }

        if let htmlPreview = htmlPreview() {
            return htmlPreview
        }

        if let plainPreview = processedChatPreviewText(
            content: plainText,
            inputKind: .plainText,
            sanitizeRawEmailSource: true
        ) {
            return plainPreview
        }

        return processedChatPreviewText(
            content: snippet,
            inputKind: .plainText,
            sanitizeRawEmailSource: true
        )
    }

    /// Shared by ingest and the versioned repair; never mutates canonical HTML.
    static func deriveHTMLChatPreview(from html: String?) -> String? {
        deriveHTMLChatPreviewAndVerdict(from: html, classifiesRichContent: false).mainText
    }

    /// `deriveHTMLChatPreview` and, with `classifiesRichContent`, the
    /// rich-content classifier's answer over the same cleanup
    /// (`RichContentClassifier.hasGenuineRichContentAfterCleanup`), from one
    /// pass of the cleanup chain. The preview does not depend on whether the
    /// verdict is asked for.
    static func deriveHTMLChatPreviewAndVerdict(
        from html: String?,
        classifiesRichContent: Bool
    ) -> ChatBubbleTextProcessingResult {
        ChatBubbleTextProcessor.htmlCompatibilityFallback(
            from: html,
            classifyRichContent: classifiesRichContent
        )
    }

    private func createOutgoingForwardChatPreviewText(
        plainText: String?,
        snippet: String?
    ) -> (handled: Bool, text: String?) {
        if ForwardingHeuristics.indicatesForwarding(subject: nil, contentCandidates: [plainText]) {
            return (true, processedChatPreviewText(
                content: plainText,
                inputKind: .plainText,
                sanitizeRawEmailSource: true
            ))
        }

        if ForwardingHeuristics.indicatesForwarding(subject: nil, contentCandidates: [snippet]) {
            return (true, processedChatPreviewText(
                content: snippet,
                inputKind: .plainText,
                sanitizeRawEmailSource: true
            ))
        }

        return (false, nil)
    }

    private func processedChatPreviewText(
        content: String?,
        inputKind: ChatBubbleTextInputKind,
        sanitizeRawEmailSource: Bool
    ) -> String? {
        let result: ChatBubbleTextProcessingResult
        switch inputKind {
        case .html:
            result = ChatBubbleTextProcessor.htmlCompatibilityFallback(
                from: content,
                classifyRichContent: false
            )
        case .plainText:
            result = ChatBubbleTextProcessor.plainTextOnlyFallback(
                from: content,
                sanitizeRawEmailSource: sanitizeRawEmailSource
            )
        case .autoDetectHTML:
            result = ChatBubbleTextProcessor.legacyAutoDetectedFallback(
                from: content,
                sanitizeRawEmailSource: sanitizeRawEmailSource,
                classifyRichContent: false
            )
        }
        return result.mainText
    }

    // prepareHTMLForSnippet's three patterns: `<head\b[^>]*>[\s\S]*?</head>`
    // (.caseInsensitive), `<!--[\s\S]*?-->` (no options) and the hidden-element
    // pattern (`HiddenElementRule.snippet`, which documents it and its one
    // difference), each removed with the result its regex gave but
    // read once (`HTMLMarkupScan`): the regexes reread the rest of the text at
    // every start with nothing to close it.
    private static let snippetHeadElementRule = HTMLBlockRule(
        start: "<head\\b",
        close: "</head>",
        readsToTagEnd: true,
        options: [.caseInsensitive]
    )

    private static let snippetHTMLCommentRule = HTMLBlockRule(
        start: "<!--",
        close: "-->",
        readsToTagEnd: false,
        options: []
    )

    /// Prepares HTML for snippet extraction by removing metadata and hidden preheaders
    /// that frequently pollute conversation list previews (e.g., title tags, Outlook comments).
    private func prepareHTMLForSnippet(_ html: String) -> String {
        var cleaned = html

        // Remove HTML head content (title, meta, style, mso settings, etc.)
        cleaned = Self.snippetHeadElementRule?.removingBlocks(from: cleaned) ?? cleaned

        // Remove HTML comments, including Outlook conditional blocks.
        cleaned = Self.snippetHTMLCommentRule?.removingBlocks(from: cleaned) ?? cleaned

        // Remove hidden preheader/style-hiding elements.
        cleaned = HTMLMarkupScan.removingHiddenElements(from: cleaned)

        return cleaned
    }

    private func checkForAttachments(in part: MessagePart) -> Bool {
        if part.body?.attachmentId != nil {
            return true
        }
        
        if let parts = part.parts {
            return parts.contains { checkForAttachments(in: $0) }
        }
        
        return false
    }
    
    private func extractAttachments(from part: MessagePart) -> [AttachmentInfo] {
        var attachments: [AttachmentInfo] = []
        var seenIds: Set<String> = []
        var seenInlineFingerprints: Set<String> = []

        func traverse(_ part: MessagePart) {
            let trimmedFilename = part.filename?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let mimeType = part.mimeType ?? "application/octet-stream"

            // Extract Content-ID header for inline attachments (cid: URLs)
            // Content-ID format is typically: <unique-id@domain.com>
            // We strip the angle brackets for matching against cid: URLs
            let contentId = part.headers?.first(where: { $0.name.lowercased() == "content-id" })?.value
                .trimmingCharacters(in: CharacterSet(charactersIn: "<>"))

            // Only process actual file parts, not multipart containers.
            // Also skip duplicate attachment IDs.
            //
            // A body is not a file. Gmail serves a text part over about 25 KB
            // by attachmentId, as it does a file, and the body walk follows
            // that indirection (`fetchLargeBodyContent`); taken for a file it
            // became an `attachment.html` or `.txt` card that the post-sync
            // sweep downloaded a second time (architecture review
            // gap-message-shape-extremes#3). So a text/html or text/plain part
            // with no filename and no `attachment` disposition is never one,
            // whether or not the walk took it for the body, as on web
            // (`isServerAttachmentPart`, which reads `mimeType` alone where
            // this also reads the Content-Type header). A nameless text/calendar part is
            // still a file (it drives the invite and reservation cards), and
            // `hasAttachments`, which counts any attachmentId, is left as it is.
            if let attachmentId = part.body?.attachmentId,
               !(part.mimeType?.hasPrefix("multipart/") ?? false),
               MIMEBodyExtractor.bodyLeafKind(of: part) == nil,
               !seenIds.contains(attachmentId) {
                seenIds.insert(attachmentId)

                let attachment = AttachmentInfo(
                    id: attachmentId,
                    filename: resolvedAttachmentFilename(from: trimmedFilename, mimeType: mimeType),
                    mimeType: mimeType,
                    size: part.body?.size ?? 0,
                    contentId: contentId,
                    inlineData: nil
                )
                attachments.append(attachment)
            } else if !(part.mimeType?.hasPrefix("multipart/") ?? false),
                      let encodedData = part.body?.data,
                      shouldTreatInlineDataPartAsAttachment(part, trimmedFilename: trimmedFilename, contentId: contentId),
                      let decodedData = TransferEncodingDecoder.gmailBodyBytes(encodedData) {
                let size = part.body?.size ?? decodedData.count
                let inlineFingerprint = "\(part.partId ?? "")|\(trimmedFilename)|\(mimeType)|\(contentId ?? "")|\(size)"
                if !seenInlineFingerprints.contains(inlineFingerprint) {
                    seenInlineFingerprints.insert(inlineFingerprint)

                    // Deterministic ID so re-syncing won't create duplicates
                    // (the update path deduplicates by attachment ID).
                    let fingerprintData = Data(inlineFingerprint.utf8)
                    let hash = SHA256.hash(data: fingerprintData)
                    let hashHex = hash.prefix(16).map { String(format: "%02x", $0) }.joined()
                    let attachment = AttachmentInfo(
                        id: "local_inline_\(hashHex)",
                        filename: resolvedAttachmentFilename(from: trimmedFilename, mimeType: mimeType),
                        mimeType: mimeType,
                        size: size,
                        contentId: contentId,
                        inlineData: decodedData
                    )
                    attachments.append(attachment)
                }
            }

            if let parts = part.parts {
                for subpart in parts {
                    traverse(subpart)
                }
            }
        }

        traverse(part)

        return attachments
    }

    private func shouldTreatInlineDataPartAsAttachment(
        _ part: MessagePart,
        trimmedFilename: String,
        contentId: String?
    ) -> Bool {
        let contentDisposition = part.headers?
            .first(where: { $0.name.lowercased() == "content-disposition" })?
            .value
            .lowercased() ?? ""

        let hasAttachmentDisposition = contentDisposition.contains("attachment")
        let hasInlineDisposition = contentDisposition.contains("inline")
        let isInlineCIDImage = (part.mimeType?.lowercased().hasPrefix("image/") ?? false) && (contentId?.isEmpty == false)

        if hasAttachmentDisposition {
            return true
        }

        if !trimmedFilename.isEmpty {
            return true
        }

        if hasInlineDisposition && contentId?.isEmpty == false {
            return true
        }

        return isInlineCIDImage
    }

    private func resolvedAttachmentFilename(from trimmedFilename: String, mimeType: String) -> String {
        guard !trimmedFilename.isEmpty else {
            let ext = AttachmentPaths.fileExtension(for: mimeType)
            return "attachment.\(ext)"
        }
        return trimmedFilename
    }
}

// MARK: - Data Models

struct ProcessedMessage: Sendable {
    var id: String = ""
    var gmThreadId: String = ""
    var snippet: String?
    var cleanedSnippet: String?
    var chatPreviewText: String?
    var internalDate: Date = Date()
    var headers: ProcessedHeaders = ProcessedHeaders()
    var canonicalContent: CanonicalEmailContent?
    var htmlBody: String?
    var plainTextBody: String?
    var labelIds: [String] = []
    var isUnread: Bool = false
    var isNewsletter: Bool = false
    var hasAttachments: Bool = false
    var attachmentInfo: [AttachmentInfo] = []
    /// The rich-content classifier's answer for `storedHTML`, pre-computed in the
    /// concurrent preparation phase (`MessagePersister.richContentPrerun`). Purely
    /// an optimisation: nil means "not pre-computed", never "not rich", and the
    /// persister then classifies for itself. Stub processors and hand-built
    /// values leave it nil.
    var richContentPrerun: RichContentPrerun?
}

/// The rich-content classifier's answer for one exact HTML string. It carries
/// the string so the answer can only be reused for that string
/// (`MessagePersister.stampRichContentVerdict`).
struct RichContentPrerun: Sendable, Equatable {
    let html: String
    let isRich: Bool
}

extension ProcessedMessage {
    /// The HTML persistence writes for this message: the canonical content's
    /// trimmed HTML, else the raw part. Both persister paths save exactly this
    /// string and the pre-run classifies exactly this string; the raw part alone
    /// differs from it by surrounding whitespace for nearly every message.
    var storedHTML: String? {
        canonicalContent?.html ?? htmlBody
    }
}

extension ProcessedMessage {
    /// One-line conversation-list preview derived from the processed fields.
    /// Mirrors Message.conversationPreviewText via the shared selector so the
    /// conversation-shell seed matches what the persisted message will show.
    var conversationPreviewText: String? {
        MessagePreviewText.conversationPreview(
            isForwarded: MessagePreviewText.isForwardedSubject(headers.subject),
            isNewsletter: isNewsletter,
            subject: headers.subject,
            cleanedSnippet: cleanedSnippet,
            chatPreviewText: chatPreviewText,
            snippet: snippet
        )
    }
}

struct ProcessedHeaders: Sendable {
    var subject: String?
    var from: String?
    var replyTo: String?
    var to: [EmailAddress] = []
    var cc: [EmailAddress] = []
    var rawToHeader: String?
    var rawCcHeader: String?
    var bcc: [EmailAddress] = []
    var deliveredToAddress: String?
    var replyFromAddress: String?
    var isFromMe: Bool = false
    var inReplyTo: String?
    var references: [String] = []
    var messageId: String?
    var listUnsubscribe: String?
    var listUnsubscribePost: String?
    var listId: String?
    var precedence: String?
}

struct EmailAddress: Sendable {
    let email: String
    let displayName: String?
}

struct AttachmentInfo: Sendable {
    let id: String
    let filename: String
    let mimeType: String
    let size: Int
    let contentId: String?
    let inlineData: Data?

    init(
        id: String,
        filename: String,
        mimeType: String,
        size: Int,
        contentId: String?,
        inlineData: Data? = nil
    ) {
        self.id = id
        self.filename = filename
        self.mimeType = mimeType
        self.size = size
        self.contentId = contentId
        self.inlineData = inlineData
    }
}
