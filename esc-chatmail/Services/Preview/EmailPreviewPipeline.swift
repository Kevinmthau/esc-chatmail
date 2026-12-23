import CryptoKit
import Foundation

struct EmailPreviewPipelineRequest: Sendable {
    let messageId: String
    let bodyStorageURI: String?
    let bodyText: String?
    let cleanedSnippet: String?
    let senderName: String?
    let senderEmail: String?
    let subject: String?
    let isNewsletter: Bool
    let isForwardedEmail: Bool
    let cleanupMode: HTMLContentCleanupMode
    /// Who sent the row, for the cleanup `cleanupMode` asks of the card's HTML: built from
    /// the row model's header name, header address and own flag
    /// (`ChatMessageRowModel.signatureSender`). `senderName` and `senderEmail` above stay
    /// what the native cards and the classifier read; they carry no own flag, and an own
    /// row is `.unknown` here.
    let sender: SignatureSender
    let isDarkMode: Bool
    /// The row's `Message.isLikelyCalendarInvite`. Gates the invite and reservation summary cards, so
    /// a late calendar attachment reloads the card with the new flag.
    var isLikelyCalendarInvite: Bool = false
}

enum NativePreviewCardRoute: Equatable, Sendable {
    case newsletter
    case transactional
}

struct HTMLPreviewPayload: Equatable, Sendable {
    // Copies retain this identity and the immutable HTML; independently built payloads do not.
    // The cache can therefore recognize sharing without comparing the HTML contents.
    private final class StorageIdentity: Sendable {}
    private let storageIdentity = StorageIdentity()
    var htmlStorageIdentity: ObjectIdentifier { ObjectIdentifier(storageIdentity) }
    let html: String
    let previewCacheKey: String
    /// The appearance of the page in `html` (`HTMLPreviewPage.isDark`), which the web view that
    /// loads it takes: light in a dark app for an email that sets its own colors.
    let isDarkMode: Bool
    /// What the snapshot view and its render read off `html`, computed where the payload is made,
    /// off the main actor (`EmailPreviewPipeline.loadPreview`), instead of at every body evaluation
    /// of the card and every render (architecture review 2026-11, `web-content-rendering#4`).
    let derivedValues: HTMLPreviewDerivedValues

    init(html: String, previewCacheKey: String, isDarkMode: Bool = false) {
        self.isDarkMode = isDarkMode
        self.html = html
        self.previewCacheKey = previewCacheKey
        self.derivedValues = HTMLPreviewDerivedValues(html: html)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.html == rhs.html && lhs.previewCacheKey == rhs.previewCacheKey &&
            lhs.isDarkMode == rhs.isDarkMode && lhs.derivedValues == rhs.derivedValues
    }
}

/// The values of a preview's HTML that the snapshot path needs and that cost a pass over the whole
/// HTML: the content digest in its cache key (`EmailPreviewSnapshotCacheKey.contentFingerprint`,
/// so a key made from it is byte-identical to one made from the HTML) and the layout width the
/// render scales to (`HTMLPreviewScaleCalculator.estimatedLayoutWidth`, nil when the HTML names
/// none).
struct HTMLPreviewDerivedValues: Equatable, Sendable {
    let contentFingerprint: String
    let estimatedLayoutWidth: CGFloat?

    init(html: String) {
        self.contentFingerprint = EmailPreviewSnapshotCacheKey.contentFingerprint(for: html)
        self.estimatedLayoutWidth = HTMLPreviewScaleCalculator.estimatedLayoutWidth(from: html)
    }
}

enum EmailPreviewRenderModel: Equatable, Sendable {
    case calendarInvite(CalendarInvitePreviewModel)
    case reservationSummary(ReservationSummaryPreviewModel)
    case newsletter(NewsletterPreviewModel)
    case transactional(TransactionalPreviewModel)
    case netlifyDeploy(NetlifyDeployPreviewModel)
    case buildingNotification(BuildingNotificationPreviewModel)
    case sharedLink(SharedLinkPreviewModel)
    case verificationCode(VerificationCodePreviewModel)
    case html(HTMLPreviewPayload)
}

final class EmailPreviewPipeline: @unchecked Sendable {
    static let shared = EmailPreviewPipeline()

    private let previewSourceLoader: any EmailPreviewSourceLoading
    private let htmlContentLoader: HTMLContentLoader
    private let calendarInvitePreviewBuilder: CalendarInvitePreviewBuilder
    private let reservationSummaryPreviewBuilder: ReservationSummaryPreviewBuilder
    private let newsletterPreviewBuilder: NewsletterPreviewBuilder
    private let transactionalPreviewBuilder: TransactionalPreviewBuilder
    private let netlifyDeployPreviewBuilder: NetlifyDeployPreviewBuilder
    private let buildingLinkNotificationPreviewBuilder: BuildingLinkNotificationPreviewBuilder
    private let sharedLinkPreviewBuilder: SharedLinkPreviewBuilder
    private let verificationCodePreviewBuilder: VerificationCodePreviewBuilder
    private let renderedMessageCache: RenderedMessageCache
    /// Told when a fallback preview is about to be loaded, for tests that count them.
    private let fallbackWillLoad: @Sendable () -> Void

    private struct AccountGenerations: Sendable {
        let html: HTMLContentAccountGeneration
        let rendered: RenderedMessageCacheAccountGeneration
    }

    init(
        previewSourceLoader: any EmailPreviewSourceLoading = EmailPreviewSourceLoader.shared,
        htmlContentLoader: HTMLContentLoader = .shared,
        calendarInvitePreviewBuilder: CalendarInvitePreviewBuilder = CalendarInvitePreviewBuilder(),
        reservationSummaryPreviewBuilder: ReservationSummaryPreviewBuilder = ReservationSummaryPreviewBuilder(),
        newsletterPreviewBuilder: NewsletterPreviewBuilder = NewsletterPreviewBuilder(),
        transactionalPreviewBuilder: TransactionalPreviewBuilder = TransactionalPreviewBuilder(),
        netlifyDeployPreviewBuilder: NetlifyDeployPreviewBuilder = NetlifyDeployPreviewBuilder(),
        buildingLinkNotificationPreviewBuilder: BuildingLinkNotificationPreviewBuilder = BuildingLinkNotificationPreviewBuilder(),
        sharedLinkPreviewBuilder: SharedLinkPreviewBuilder = SharedLinkPreviewBuilder(),
        verificationCodePreviewBuilder: VerificationCodePreviewBuilder = VerificationCodePreviewBuilder(),
        renderedMessageCache: RenderedMessageCache = .shared,
        fallbackWillLoad: @escaping @Sendable () -> Void = {}
    ) {
        self.previewSourceLoader = previewSourceLoader
        self.htmlContentLoader = htmlContentLoader
        self.calendarInvitePreviewBuilder = calendarInvitePreviewBuilder
        self.reservationSummaryPreviewBuilder = reservationSummaryPreviewBuilder
        self.newsletterPreviewBuilder = newsletterPreviewBuilder
        self.transactionalPreviewBuilder = transactionalPreviewBuilder
        self.netlifyDeployPreviewBuilder = netlifyDeployPreviewBuilder
        self.buildingLinkNotificationPreviewBuilder = buildingLinkNotificationPreviewBuilder
        self.sharedLinkPreviewBuilder = sharedLinkPreviewBuilder
        self.verificationCodePreviewBuilder = verificationCodePreviewBuilder
        self.renderedMessageCache = renderedMessageCache
        self.fallbackWillLoad = fallbackWillLoad
    }

    func loadPreview(request: EmailPreviewPipelineRequest) async -> EmailPreviewRenderModel? {
        guard let accountGenerations = await captureAccountGenerations() else {
            return nil
        }
        guard let previewSource = await previewSourceLoader.loadPreviewSource(
            messageId: request.messageId,
            bodyStorageURI: request.bodyStorageURI,
            bodyText: request.bodyText,
            senderEmail: request.senderEmail,
            subject: request.subject,
            allowRecovery: true,
            expectedHTMLAccountGeneration: accountGenerations.html,
            expectedRenderedAccountGeneration: accountGenerations.rendered
        ),
              previewSource.canonicalHTML != nil,
              await accountGenerationsAreCurrent(accountGenerations) else {
            // A cancelled load (its row left the screen, or its load key changed) is answered
            // nil by the cache, which is no lack of a source: the fallback would be a whole
            // preview prepare for a card nobody shows (architecture review 2026-11,
            // chat-transcript-ui#5).
            guard !Task.isCancelled else { return nil }
            if let fallbackPreview = await loadFallbackHTMLPreview(
                request: request,
                accountGenerations: accountGenerations
            ) {
                return fallbackPreview
            }

            Log.diagnostic(
                .htmlPreview,
                level: .info,
                "EmailPreviewPipeline message \(request.messageId): no HTML preview source",
                category: .ui
            )
            return nil
        }

        // A load cancelled while its source loaded (its producer finished within the grace, so
        // the source is stored) goes no further: the render-model stage is, for an `.html` card,
        // a whole preview prepare with eager image resolution, for a card nobody shows.
        guard !Task.isCancelled else { return nil }
        let preview = await renderedMessageCache.previewRenderModel(
            messageId: request.messageId,
            sourceSignature: previewSource.sourceSignature,
            variantKey: previewRenderVariantKey(for: request),
            expectedAccountGeneration: accountGenerations.rendered
        ) {
            await self.buildPreview(
                previewSource: previewSource,
                request: request,
                accountGenerations: accountGenerations
            )
        }
        guard await accountGenerationsAreCurrent(accountGenerations) else {
            return nil
        }
        return preview
    }

    private func buildPreview(
        previewSource: EmailPreviewSource,
        request: EmailPreviewPipelineRequest,
        accountGenerations: AccountGenerations
    ) async -> EmailPreviewRenderModel? {
        guard let canonicalHTML = previewSource.canonicalHTML else {
            return await loadFallbackHTMLPreview(
                request: request,
                accountGenerations: accountGenerations
            )
        }

        let classification = previewSource.classification
        Log.diagnostic(
            .htmlPreview,
            level: .info,
            "EmailPreviewPipeline message \(request.messageId): sourceKind=\(previewSource.sourceKind.rawValue) \(classification.diagnosticSummary)",
            category: .ui
        )

        if !request.isForwardedEmail,
           request.isLikelyCalendarInvite,
           let model = calendarInvitePreviewBuilder.buildPreview(
            canonicalHTML: canonicalHTML,
            bodyText: previewSource.plainText,
            cleanedSnippet: request.cleanedSnippet,
            senderName: request.senderName,
            senderEmail: request.senderEmail,
            subject: request.subject
           ) {
            return .calendarInvite(model)
        }

        // The row's stored body text, not `previewSource.plainText`: the row gate parsed
        // that same text, so the two agree (`ReservationSummaryPreviewBuilder`).
        if !request.isForwardedEmail,
           request.isLikelyCalendarInvite,
           let model = reservationSummaryPreviewBuilder.buildPreview(
            canonicalHTML: canonicalHTML,
            bodyText: request.bodyText,
            senderName: request.senderName,
            senderEmail: request.senderEmail,
            subject: request.subject
           ) {
            return .reservationSummary(model)
        }

        if !request.isForwardedEmail,
           let model = netlifyDeployPreviewBuilder.buildPreview(
            canonicalHTML: canonicalHTML,
            senderEmail: request.senderEmail,
            subject: request.subject
           ) {
            return .netlifyDeploy(model)
        }

        // An apartment building's BuildingLink notification ("You have an Amazon delivery."):
        // decided on the mail's own structure, ahead of the classifier, as the deploy card is.
        if !request.isForwardedEmail,
           let model = buildingLinkNotificationPreviewBuilder.buildPreview(
            canonicalHTML: canonicalHTML,
            plainText: previewSource.plainText,
            extractedText: previewSource.extractedText,
            senderName: request.senderName,
            subject: request.subject
           ) {
            return .buildingNotification(model)
        }

        // A web page shared from Safari (Share ▸ Mail): the page's picture, title and opening
        // lines as a link card, where the snapshot drew the whole article in tiny serif text.
        // Decided on the mail's own structure, ahead of the classifier, as the cards above are.
        if !request.isForwardedEmail,
           let model = sharedLinkPreviewBuilder.buildPreview(
            canonicalHTML: canonicalHTML,
            subject: request.subject
           ) {
            return .sharedLink(model)
        }

        // A sign-in or verification code: the code over a Copy button, so it is used without
        // opening the email. Decided on the mail's own words, ahead of the classifier, as the
        // cards above are.
        if !request.isForwardedEmail,
           let model = verificationCodePreviewBuilder.buildPreview(
            canonicalHTML: canonicalHTML,
            plainText: previewSource.plainText,
            extractedText: previewSource.extractedText,
            senderName: request.senderName,
            senderEmail: request.senderEmail,
            subject: request.subject
           ) {
            return .verificationCode(model)
        }

        for route in Self.nativePreviewCardRoutes(
            isNewsletter: request.isNewsletter,
            isForwardedEmail: request.isForwardedEmail,
            classificationKind: classification.kind,
            isDeterministicTransactionalNotice: Self.routesDeveloperProgramNoticeToTransactionalCard(
                senderName: request.senderName,
                senderEmail: request.senderEmail,
                subject: request.subject,
                classification: classification
            ) || Self.routesNintendoPurchaseNoticeToTransactionalCard(
                senderEmail: request.senderEmail,
                subject: request.subject,
                previewSource: previewSource
            )
        ) {
            switch route {
            case .newsletter:
                if let model = newsletterPreviewBuilder.buildPreview(
                    source: previewSource,
                    cleanedSnippet: request.cleanedSnippet,
                    senderName: request.senderName,
                    senderEmail: request.senderEmail,
                    subject: request.subject
                ) {
                    return .newsletter(model)
                }

                Log.diagnostic(
                    .htmlPreview,
                    level: .info,
                    "EmailPreviewPipeline newsletter fallback for message \(request.messageId): preview model unavailable",
                    category: .ui
                )
            case .transactional:
                if let model = transactionalPreviewBuilder.buildPreview(
                    source: previewSource,
                    cleanedSnippet: request.cleanedSnippet,
                    senderName: request.senderName,
                    senderEmail: request.senderEmail,
                    subject: request.subject
                ) {
                    return .transactional(model)
                }

                Log.diagnostic(
                    .htmlPreview,
                    level: .info,
                    "EmailPreviewPipeline transactional fallback for message \(request.messageId): preview model unavailable",
                    category: .ui
                )
            }
        }

        guard let payload = await renderedMessageCache.wrappedPreviewHTML(
            messageId: request.messageId,
            sourceSignature: previewSource.sourceSignature,
            variantKey: wrappedPreviewHTMLVariantKey(
                request: request,
                previewSource: previewSource
            ),
            expectedAccountGeneration: accountGenerations.rendered,
            producer: {
            guard let previewHTML = await self.htmlContentLoader.preparePreviewHTML(
                fromCanonicalHTML: canonicalHTML,
                messageId: request.messageId,
                bodyText: previewSource.plainText,
                senderEmail: request.senderEmail,
                subject: request.subject,
                isDarkMode: request.isDarkMode,
                cleanupMode: request.cleanupMode,
                sender: request.sender,
                expectedAccountGeneration: accountGenerations.html
            ) else {
                return nil
            }

            return HTMLPreviewPayload(
                html: previewHTML,
                previewCacheKey: Self.makePreviewHTMLCacheKey(
                    messageId: request.messageId,
                    sourceSignature: previewSource.sourceSignature,
                    isDarkMode: request.isDarkMode,
                    cleanupMode: request.cleanupMode
                ),
                isDarkMode: HTMLPreviewPage.isDark(previewHTML, inDarkMode: request.isDarkMode)
            )
        }) else {
            // As in `loadPreview`: a cancelled render-model producer's nil is no lack of HTML, and
            // the fallback would prepare the preview again for nobody.
            guard !Task.isCancelled else { return nil }
            return await loadFallbackHTMLPreview(
                request: request,
                accountGenerations: accountGenerations
            )
        }

        guard await accountGenerationsAreCurrent(accountGenerations) else {
            return nil
        }
        return .html(payload)
    }

    static func makePreviewHTMLCacheKey(
        messageId: String,
        sourceSignature: String,
        isDarkMode: Bool,
        cleanupMode: HTMLContentCleanupMode
    ) -> String {
        "\(messageId)|\(sourceSignature)|mode:html-preview|dark:\(isDarkMode)|cleanup:\(cleanupMode.rawValue)"
    }

    static func shouldUseTransactionalPreviewCard(isForwardedEmail: Bool) -> Bool {
        !isForwardedEmail
    }

    /// Apple's Developer Program agreement notices never classify transactional:
    /// they ship with Apple's unsubscribe / email-preferences footer, which the
    /// scorer reads as a newsletter, and the chat showed the rendered-HTML
    /// snapshot (an Apple logo over a blank card). The notice is decided here,
    /// beside the other deterministic card routes, rather than as a classifier
    /// override: the classifier also feeds `MessageProcessor`'s newsletter flag
    /// and the render-quality evaluator, which a card-routing verdict must not
    /// tilt. A human thread from an Apple address about the agreement keeps
    /// the classifier's conversational demotion, which a forced kind bypassed.
    static func routesDeveloperProgramNoticeToTransactionalCard(
        senderName: String?,
        senderEmail: String?,
        subject: String?,
        classification: EmailPreviewClassification
    ) -> Bool {
        guard AppStoreNotificationPreviewExtractor.isDeveloperProgramAgreementNotice(
            senderName: senderName,
            senderEmail: senderEmail,
            sourceDomain: nil,
            subject: subject ?? ""
        ) else {
            return false
        }

        return !classification.signals.contains(.replyChainMarkers) &&
            !classification.signals.contains(.conversationalGreeting)
    }

    /// Nintendo purchase receipts and Switch Online renewal notices rendered as
    /// the HTML snapshot: two screens of plain label/value text per message.
    /// Like the Apple notice they are decided here rather than by forcing the
    /// classifier's kind, so `MessageProcessor`'s newsletter flag and the
    /// render-quality evaluator keep the classifier's own verdict. The gate is
    /// `NintendoPurchasePreviewExtractor.isPurchaseNotice` over the same text
    /// the builder reads, so a routed message always gets its card.
    static func routesNintendoPurchaseNoticeToTransactionalCard(
        senderEmail: String?,
        subject: String?,
        previewSource: EmailPreviewSource
    ) -> Bool {
        NintendoPurchasePreviewExtractor.isPurchaseNotice(
            senderEmail: senderEmail,
            subject: subject,
            noticeText: NintendoPurchasePreviewExtractor.noticeText(
                plainText: previewSource.plainText,
                extractedText: previewSource.extractedText,
                canonicalHTML: previewSource.canonicalHTML
            )
        )
    }

    /// `isDeterministicTransactionalNotice` routes the transactional card ahead
    /// of the classifier's verdict (see `routesDeveloperProgramNoticeToTransactionalCard`
    /// and `routesNintendoPurchaseNoticeToTransactionalCard`); the builder still
    /// has to produce a model, and the newsletter route stays behind it as the
    /// fallback the verdict would have chosen.
    static func nativePreviewCardRoutes(
        isNewsletter: Bool,
        isForwardedEmail: Bool,
        classificationKind: EmailPreviewKind,
        isDeterministicTransactionalNotice: Bool = false
    ) -> [NativePreviewCardRoute] {
        var routes: [NativePreviewCardRoute] = []

        if classificationKind == .transactional || isDeterministicTransactionalNotice,
           shouldUseTransactionalPreviewCard(isForwardedEmail: isForwardedEmail) {
            routes.append(.transactional)
        }

        if !isForwardedEmail,
           classificationKind == .newsletter || isNewsletter {
            routes.append(.newsletter)
        }

        return routes
    }

    private func loadFallbackHTMLPreview(
        request: EmailPreviewPipelineRequest,
        accountGenerations: AccountGenerations
    ) async -> EmailPreviewRenderModel? {
        fallbackWillLoad()
        let fallback = await htmlContentLoader.loadContentWithTimeout(
            messageId: request.messageId,
            bodyStorageURI: request.bodyStorageURI,
            bodyText: request.bodyText,
            senderEmail: request.senderEmail,
            subject: request.subject,
            isDarkMode: request.isDarkMode,
            cleanupMode: request.cleanupMode,
            sender: request.sender,
            displayPurpose: .preview,
            timeout: 5.0,
            expectedAccountGeneration: accountGenerations.html
        )

        guard fallback.presentation == .html,
              let html = fallback.html,
              await accountGenerationsAreCurrent(accountGenerations) else {
            return nil
        }

        Log.diagnostic(
            .htmlPreview,
            level: .info,
            "EmailPreviewPipeline message \(request.messageId): using fallback preview source=\(fallback.source)",
            category: .ui
        )

        return .html(
            HTMLPreviewPayload(
                html: html,
                previewCacheKey: Self.makePreviewHTMLCacheKey(
                    messageId: request.messageId,
                    sourceSignature: fallback.sourceSignature ?? "plainText:unknown",
                    isDarkMode: request.isDarkMode,
                    cleanupMode: request.cleanupMode
                ),
                isDarkMode: HTMLPreviewPage.isDark(html, inDarkMode: request.isDarkMode)
            )
        )
    }

    private func captureAccountGenerations() async -> AccountGenerations? {
        guard let html = htmlContentLoader.captureAccountGeneration(),
              let rendered = await renderedMessageCache.captureAccountGeneration() else {
            return nil
        }
        return AccountGenerations(html: html, rendered: rendered)
    }

    private func accountGenerationsAreCurrent(_ generations: AccountGenerations) async -> Bool {
        guard htmlContentLoader.isAccountGenerationCurrent(generations.html) else {
            return false
        }
        return await renderedMessageCache.isAccountGenerationCurrent(generations.rendered)
    }

    private func previewRenderVariantKey(for request: EmailPreviewPipelineRequest) -> RenderedMessageVariantKey {
        RenderedMessageVariantKey([
            "preview-render-v2",
            "body:\(Self.fingerprint(for: request.bodyText))",
            "storage:\(Self.storageFallbackIdentity(for: request.bodyStorageURI))",
            "snippet:\(Self.fingerprint(for: request.cleanedSnippet))",
            "senderName:\(Self.fingerprint(for: request.senderName))",
            "senderEmail:\(Self.fingerprint(for: request.senderEmail))",
            "subject:\(Self.fingerprint(for: request.subject))",
            "newsletter:\(request.isNewsletter)",
            "forwarded:\(request.isForwardedEmail)",
            "calendar:\(request.isLikelyCalendarInvite)",
            "cleanup:\(request.cleanupMode.rawValue)",
            "dark:\(request.isDarkMode)"
        ].joined(separator: "|"))
    }

    private func wrappedPreviewHTMLVariantKey(
        request: EmailPreviewPipelineRequest,
        previewSource: EmailPreviewSource
    ) -> RenderedMessageVariantKey {
        RenderedMessageVariantKey([
            "wrapped-preview-html-v1",
            "body:\(Self.fingerprint(for: previewSource.plainText))",
            "senderEmail:\(Self.fingerprint(for: request.senderEmail))",
            // The cleanup's sender: the address above is not the name, and not the own flag.
            "sender:\(request.sender.cacheKeyComponent)",
            "subject:\(Self.fingerprint(for: request.subject))",
            "cleanup:\(request.cleanupMode.rawValue)",
            "dark:\(request.isDarkMode)"
        ].joined(separator: "|"))
    }

    private static func fingerprint(for text: String?) -> String {
        guard let text = text?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return "nil"
        }

        return SHA256.hash(data: Data(text.utf8))
            .prefix(8)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private static func storageFallbackIdentity(for bodyStorageURI: String?) -> String {
        guard let bodyStorageURI = bodyStorageURI?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !bodyStorageURI.isEmpty else {
            return "nil"
        }

        let uriFingerprint = fingerprint(for: bodyStorageURI)
        guard let url = StorageURIResolver.resolve(bodyStorageURI) else {
            return "uri:\(uriFingerprint)|unresolved"
        }

        guard FileManager.default.fileExists(atPath: url.path) else {
            return "uri:\(uriFingerprint)|missing"
        }

        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let timestamp = values.contentModificationDate?.timeIntervalSince1970,
              let fileSize = values.fileSize else {
            return "uri:\(uriFingerprint)|file:unknown"
        }

        return "uri:\(uriFingerprint)|file:\(timestamp)|\(fileSize)"
    }
}
