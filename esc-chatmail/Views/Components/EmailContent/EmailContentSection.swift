import SwiftUI
import CoreData

/// The identity of a card's preview load (`EmailContentSection`): the row's own load inputs
/// (`ChatMessageRowModel.loadSignatureComponents`, worked out when the row was mapped), the rest
/// of what the preview pipeline's request reads off the row (`loadHTML`), as that request reads it,
/// the appearance, and the bubble's revision of the
/// message's HTML source on disk (`MessageBubbleViewModel.sourceRevision`). Built from values
/// the row and the bubble already hold, so the card's body reads no file and hashes nothing
/// (architecture review 2026-11, `web-content-rendering#4` step 3, `chat-transcript-ui#4`): the
/// key it replaced read the file's signature through the HTML boundary's lock and computed five
/// SHA-256s at every body evaluation. The revision starts at 0 and moves only on a change, so the
/// key never changes after the first load for a value that was only not known yet, which would
/// load every card twice.
struct EmailContentSectionLoadKey: Equatable {
    let messageId: String
    let loadSignatureComponents: MessageBubbleLoadSignatureComponents
    let subject: String?
    /// The header's address, which the request sends: the components carry the effective
    /// sender's (`ChatMessageRowModelMapper`), which can be another one.
    let senderEmail: String?
    let isNewsletter: Bool
    let isForwardedEmail: Bool
    let isDarkMode: Bool
    let cleanupMode: HTMLContentCleanupMode
    /// Gates the invite and reservation cards in the pipeline request, so a row whose .ics metadata lands
    /// after mount must reload into it.
    let isLikelyCalendarInvite: Bool
    let sourceRevision: Int
}

/// The identity of a card's background warm of the full original HTML: the message, where its
/// body is stored, and the bubble's source revision, so a recovered or rewritten source warms the
/// new content. The original's render is forced light, so no appearance is in it: one warm serves
/// both.
struct EmailContentSectionWarmKey: Equatable {
    let messageId: String
    let bodyStorageURI: String?
    let sourceRevision: Int
}

/// Container view that routes chat previews by content type.
/// Newsletter and strongly-structured transactional emails render as derived native cards.
/// Other rich HTML renders through a cached snapshot preview, with MiniEmailWebView as failure fallback.
struct EmailContentSection: View {
    let message: ChatMessageRowModel
    let onOpenFullMessage: (EmailReaderOpenSource) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.managedObjectContext) private var viewContext
    @State private var renderedPreview: EmailPreviewRenderModel?
    @State private var renderedKey: EmailContentSectionLoadKey?
    @State private var rememberedHeight: CGFloat?
    private let heightKey: EmailPreviewCardHeightMemo.Key
    @State private var heightGeneration: EmailPreviewCardHeightAccountGeneration?
    @State private var isLoading = true
    @State private var loadGeneration = 0
    @State private var remoteImageFallbackReloadTask: Task<Void, Never>?
    @State private var remoteImageFallbackOriginalWarmTask: Task<Void, Never>?
    @State private var fullEmailOpenPreparationTask: Task<Void, Never>?
    @State private var isPreparingFullEmailOpen = false
    private let originalEmailSourceWarmer: any OriginalEmailSourceWarming
    private let fullEmailOpener: any FullEmailOpening
    /// The bubble's count of changes to the message's HTML source on disk
    /// (`MessageBubbleViewModel.sourceRevision`), which both task keys carry.
    private let sourceRevision: Int
    /// The row's VoiceOver prefix where this section leads the row (`MessageRowAccessibilityPolicy`),
    /// nil where something above it does. Said by the section and not by a modifier around it,
    /// because a verification code's card is two controls and only its first may say it.
    private let accessibilityPrefix: String?
    private let copyText: @MainActor (String) -> Void
    private let loadPreview: @MainActor (EmailPreviewPipelineRequest) async -> EmailPreviewRenderModel?
    private let heightMemo: EmailPreviewCardHeightMemo
    private let snapshotCache: EmailPreviewSnapshotCache
    private let snapshotCacheLookup: EmailPreviewSnapshotView.CacheLookup?
    private let snapshotRenderer: (any EmailPreviewSnapshotRendering)?

    @MainActor
    init(
        message: ChatMessageRowModel,
        onOpenFullMessage: @escaping (EmailReaderOpenSource) -> Void,
        originalEmailSourceWarmer: any OriginalEmailSourceWarming,
        fullEmailOpener: any FullEmailOpening,
        sourceRevision: Int,
        transcriptWidth: CGFloat = 0,
        accessibilityPrefix: String? = nil,
        copyText: @escaping @MainActor (String) -> Void = { PlatformPasteboard.copy($0) },
        heightMemo: EmailPreviewCardHeightMemo? = nil,
        snapshotCache: EmailPreviewSnapshotCache = .shared,
        snapshotCacheLookup: EmailPreviewSnapshotView.CacheLookup? = nil,
        snapshotRenderer: (any EmailPreviewSnapshotRendering)? = nil,
        loadPreview: @escaping @MainActor (EmailPreviewPipelineRequest) async -> EmailPreviewRenderModel? = {
            await EmailPreviewPipeline.shared.loadPreview(request: $0)
        }
    ) {
        let heightMemo = heightMemo ?? .shared
        let key = EmailPreviewCardHeightMemo.Key(messageID: message.id, transcriptWidth: transcriptWidth)
        self.heightKey = key
        self.heightMemo = heightMemo
        self.snapshotCache = snapshotCache
        self.snapshotCacheLookup = snapshotCacheLookup
        self.snapshotRenderer = snapshotRenderer
        self.loadPreview = loadPreview
        self._heightGeneration = State(initialValue: heightMemo.captureAccountGeneration())
        self._rememberedHeight = State(initialValue: heightMemo.height(for: key))
        self.message = message
        self.onOpenFullMessage = onOpenFullMessage
        self.originalEmailSourceWarmer = originalEmailSourceWarmer
        self.fullEmailOpener = fullEmailOpener
        self.sourceRevision = sourceRevision
        self.accessibilityPrefix = accessibilityPrefix
        self.copyText = copyText
    }

    private var loadKey: EmailContentSectionLoadKey {
        Self.makeLoadKey(for: message, isDarkMode: colorScheme == .dark, sourceRevision: sourceRevision)
    }

    private var warmFullEmailKey: EmailContentSectionWarmKey {
        Self.makeWarmKey(for: message, sourceRevision: sourceRevision)
    }

    static func makeLoadKey(
        for message: ChatMessageRowModel,
        isDarkMode: Bool,
        sourceRevision: Int
    ) -> EmailContentSectionLoadKey {
        EmailContentSectionLoadKey(
            messageId: message.id,
            loadSignatureComponents: message.loadSignatureComponents,
            subject: message.subject,
            senderEmail: message.senderEmail,
            isNewsletter: message.isNewsletter,
            isForwardedEmail: message.isForwardedEmail,
            isDarkMode: isDarkMode,
            cleanupMode: message.htmlDisplayCleanupMode,
            isLikelyCalendarInvite: message.isLikelyCalendarInvite,
            sourceRevision: sourceRevision
        )
    }

    static func makeWarmKey(for message: ChatMessageRowModel, sourceRevision: Int) -> EmailContentSectionWarmKey {
        EmailContentSectionWarmKey(
            messageId: message.id,
            bodyStorageURI: message.bodyStorageURI,
            sourceRevision: sourceRevision
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let renderedPreview, renderedKey == loadKey {
                previewView(for: renderedPreview)
                    .background(GeometryReader { geometry in
                        Color.clear.preference(key: EmailPreviewCardHeightPreference.self, value: geometry.size.height)
                    })
            } else if isLoading || renderedKey != loadKey {
                Button {
                    onOpenFullMessage(.debugOrFallback)
                } label: {
                    EmailContentPlaceholder()
                        .frame(height: rememberedHeight ?? 160)
                        .clipped()
                }
                .buttonStyle(.plain)
                .modifier(MessageRowAccessibilityLabel(prefix: accessibilityPrefix))
            } else {
                // Fallback when no HTML content available
                // (EmailContentFallback is already tappable, no extra button needed)
                EmailContentFallback(subject: message.subject) {
                    onOpenFullMessage(.debugOrFallback)
                }
                .modifier(MessageRowAccessibilityLabel(prefix: accessibilityPrefix))
                .background(GeometryReader { geometry in
                    Color.clear.preference(key: EmailPreviewCardHeightPreference.self, value: geometry.size.height)
                })
            }
        }
        .onChange(of: heightKey) { _, key in
            guard let heightGeneration, heightMemo.isAccountGenerationCurrent(heightGeneration) else { return }
            if let height = heightMemo.height(for: key) {
                rememberedHeight = height
            } else if renderedKey == loadKey, let height = rememberedHeight {
                heightMemo.record(height, for: key, generation: heightGeneration)
            }
        }
        .onPreferenceChange(EmailPreviewCardHeightPreference.self) { height in
            if case .html = renderedPreview { return }
            recordSettledHeight(height)
        }
        .task(id: loadKey) {
            let key = loadKey
            let generation = await beginLoad()
            await loadHTML(generation: generation, key: key)
        }
        // Warm the full original-email HTML while the bubble is visible, so tapping can present
        // prepared content immediately. The HTML only: no WebView is built for mail the user has
        // not opened (`FullEmailOpening.warmVisibleRow`). Debounced + capacity-bounded (LRU) inside
        // the manager; auto-cancels when the row scrolls away.
        .task(id: warmFullEmailKey) {
            await warmFullEmailWebViewIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: HTMLContentLoader.remoteImageAttachmentFallbackDidWarmNotification)) { notification in
            reloadIfRemoteImageFallbackWarmed(notification)
        }
        .onDisappear {
            remoteImageFallbackReloadTask?.cancel()
            remoteImageFallbackReloadTask = nil
            remoteImageFallbackOriginalWarmTask?.cancel()
            remoteImageFallbackOriginalWarmTask = nil
            fullEmailOpenPreparationTask?.cancel()
            fullEmailOpenPreparationTask = nil
            isPreparingFullEmailOpen = false
        }
    }

    private func recordSettledHeight(_ height: CGFloat) {
        guard height > 0, let heightGeneration, heightMemo.isAccountGenerationCurrent(heightGeneration) else { return }
        rememberedHeight = height
        heightMemo.record(height, for: heightKey, generation: heightGeneration)
    }

    /// Warms the wrapped full original-email HTML via `FullEmailWebViewManager` so a tap can skip cold
    /// preparation. Debounced so fast scrolling does not do work for rows that immediately leave; the
    /// manager bounds total warmed payloads and de-dupes already-warm content. It builds no WebView:
    /// one would fetch the original's remote images and open pixels for mail the user only scrolled
    /// past (architecture review 2026-11, `security-privacy#3`; `EmailContentSectionWarmSourceTests`).
    private func warmFullEmailWebViewIfNeeded() async {
        guard await Task.sleepUnlessCancelled(nanoseconds: 200_000_000) else {
            return
        }
        guard EmailReaderRenderingConfiguration.enablesPreparedHTMLWarmup else {
            return
        }
        await fullEmailOpener.warmVisibleRow(
            request: Self.originalEmailWarmRequest(for: message),
            message: resolvedMessageForInlineAttachments
        )
    }

    private func beginLoad() async -> Int {
        await MainActor.run {
            loadGeneration &+= 1
            isLoading = true
            return loadGeneration
        }
    }

    private func beginBackgroundReload() async -> Int {
        await MainActor.run {
            loadGeneration &+= 1
            if renderedPreview == nil {
                isLoading = true
            }
            return loadGeneration
        }
    }

    private func loadHTML(generation: Int, key: EmailContentSectionLoadKey) async {
        let renderedPreview = await loadPreview(
            EmailPreviewPipelineRequest(
                messageId: message.id,
                bodyStorageURI: message.bodyStorageURI,
                bodyText: message.bodyText,
                cleanedSnippet: message.cleanedSnippet,
                senderName: message.senderName,
                senderEmail: message.senderEmail,
                subject: message.subject,
                isNewsletter: message.isNewsletter,
                isForwardedEmail: message.isForwardedEmail,
                cleanupMode: message.htmlDisplayCleanupMode,
                sender: message.signatureSender,
                isDarkMode: key.isDarkMode,
                isLikelyCalendarInvite: message.isLikelyCalendarInvite
            )
        )

        guard !Task.isCancelled else {
            return
        }

        if renderedPreview == nil {
            Log.diagnostic(.htmlPreview, "EmailContentSection: No HTML content for message \(message.id)", category: .ui)
        }

        await finishLoad(with: renderedPreview, generation: generation, key: key)
    }

    private func finishLoad(with preview: EmailPreviewRenderModel?, generation: Int, key: EmailContentSectionLoadKey) async {
        await MainActor.run {
            guard generation == loadGeneration, let heightGeneration,
                  heightMemo.isAccountGenerationCurrent(heightGeneration) else {
                return
            }

            renderedKey = key
            renderedPreview = preview
            isLoading = false
        }
    }

    private func reloadIfRemoteImageFallbackWarmed(_ notification: Notification) {
        guard let warmRequest = Self.remoteImageFallbackOriginalWarmRequest(
            for: message,
            notification: notification
        ) else {
            return
        }

        remoteImageFallbackReloadTask?.cancel()
        remoteImageFallbackReloadTask = Task {
            let generation = await beginBackgroundReload()
            await loadHTML(generation: generation, key: loadKey)
        }

        remoteImageFallbackOriginalWarmTask = Self.replacingRemoteImageFallbackOriginalWarmTask(
            remoteImageFallbackOriginalWarmTask,
            request: warmRequest,
            warmer: originalEmailSourceWarmer
        )
    }

    @ViewBuilder
    private func previewView(for renderedPreview: EmailPreviewRenderModel) -> some View {
        if case .verificationCode(let model) = renderedPreview {
            VerificationCodePreviewCard(
                model: model,
                accessibilityPrefix: accessibilityPrefix,
                onOpen: { openPreviewCard(renderedPreview) },
                copyText: copyText
            )
        } else {
            openingCard(for: renderedPreview)
                .modifier(MessageRowAccessibilityLabel(prefix: accessibilityPrefix))
        }
    }

    /// A card that is one button, which opens the original: every card but a verification code's.
    @ViewBuilder
    private func openingCard(for renderedPreview: EmailPreviewRenderModel) -> some View {
        switch renderedPreview {
        case .verificationCode:
            // `previewView(for:)` draws it: it holds two buttons.
            EmptyView()
        case .calendarInvite(let model):
            Button {
                openPreviewCard(renderedPreview)
            } label: {
                CalendarInvitePreviewCard(model: model)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Calendar invite: \(model.title)")
            .accessibilityHint("Opens the full original email")
        case .reservationSummary(let model):
            Button {
                openPreviewCard(renderedPreview)
            } label: {
                ReservationSummaryPreviewCard(model: model)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(ReservationSummaryPreviewCard.accessibilityLabel(for: model))
            .accessibilityHint("Opens the full original email")
        case .newsletter(let model):
            Button {
                openPreviewCard(renderedPreview)
            } label: {
                NewsletterPreviewCard(model: model)
            }
            .buttonStyle(.plain)
            .disabled(isPreparingFullEmailOpen)
            .accessibilityLabel("Email preview: \(model.title)")
            .accessibilityHint("Opens the full original email")
        case .transactional(let model):
            Button {
                openPreviewCard(renderedPreview)
            } label: {
                TransactionalPreviewCard(model: model)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Email preview: \(model.title)")
            .accessibilityHint("Opens the full original email")
        case .netlifyDeploy(let model):
            Button {
                openPreviewCard(renderedPreview)
            } label: {
                NetlifyDeployPreviewCard(model: model)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Netlify deploy preview: \(model.title), \(model.status.displayText)")
            .accessibilityHint("Opens the full original email")
        case .buildingNotification(let model):
            Button {
                openPreviewCard(renderedPreview)
            } label: {
                BuildingNotificationPreviewCard(model: model)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(BuildingNotificationPreviewCard.accessibilityLabel(for: model))
            .accessibilityHint("Opens the full original email")
        case .sharedLink(let model):
            Button {
                openPreviewCard(renderedPreview)
            } label: {
                SharedLinkPreviewCard(model: model)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(SharedLinkPreviewCard.accessibilityLabel(for: model))
            .accessibilityHint("Opens the full original email")
        case .html(let payload):
            Button {
                openPreviewCard(renderedPreview)
            } label: {
                htmlFallbackPreview(payload)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(transactionalPreviewAccessibilityLabel)
            .accessibilityHint("Opens the full original email")
        }
    }

    static func shouldPrepareFullEmailBeforeOpening(_ renderedPreview: EmailPreviewRenderModel) -> Bool {
        switch renderedPreview {
        case .newsletter:
            return true
        case .calendarInvite, .reservationSummary, .transactional, .netlifyDeploy, .buildingNotification, .sharedLink,
             .verificationCode, .html:
            return false
        }
    }

    private func openPreviewCard(_ renderedPreview: EmailPreviewRenderModel) {
        guard Self.shouldPrepareFullEmailBeforeOpening(renderedPreview) else {
            onOpenFullMessage(.previewCard)
            return
        }

        prepareFullEmailThenOpen(source: .previewCard)
    }

    private func prepareFullEmailThenOpen(source: EmailReaderOpenSource) {
        guard !isPreparingFullEmailOpen else {
            return
        }

        isPreparingFullEmailOpen = true
        fullEmailOpenPreparationTask?.cancel()

        let request = Self.originalEmailWarmRequest(for: message)
        let messageForInlineAttachments = resolvedMessageForInlineAttachments
        fullEmailOpenPreparationTask = Task { @MainActor in
            await fullEmailOpener.warm(
                request: request,
                message: messageForInlineAttachments
            )

            guard !Task.isCancelled else {
                isPreparingFullEmailOpen = false
                fullEmailOpenPreparationTask = nil
                return
            }

            isPreparingFullEmailOpen = false
            fullEmailOpenPreparationTask = nil
            onOpenFullMessage(source)
        }
    }

    @ViewBuilder
    private func htmlFallbackPreview(_ payload: HTMLPreviewPayload) -> some View {
        let isDarkMode = payload.isDarkMode
        let messageForInlineAttachments = resolvedMessageForInlineAttachments

        EmailPreviewSnapshotView(
            htmlContent: payload.html,
            previewCacheKey: payload.previewCacheKey,
            isDarkMode: isDarkMode,
            senderEmail: message.senderEmail,
            message: messageForInlineAttachments,
            messageId: message.id,
            derivedValues: payload.derivedValues,
            seedHeight: rememberedHeight,
            onSettledHeight: recordSettledHeight,
            cacheLookup: snapshotCacheLookup,
            cache: snapshotCache,
            renderer: snapshotRenderer
        )
        .allowsHitTesting(false)
        .emailPreviewCardChrome()
    }

    private var transactionalPreviewAccessibilityLabel: String {
        if let subject = message.subject, !subject.isEmpty {
            return "Email preview: \(subject)"
        }

        return "Email preview"
    }

    private var resolvedMessageForInlineAttachments: Message? {
        if let registered = viewContext.registeredObject(for: message.messageObjectID) as? Message,
           !registered.isDeleted {
            return registered
        }

        guard let resolved = try? viewContext.existingObject(with: message.messageObjectID) as? Message,
              !resolved.isDeleted else {
            return nil
        }

        return resolved
    }

    static func originalEmailWarmRequest(for message: ChatMessageRowModel) -> OriginalEmailWarmRequest {
        OriginalEmailWarmRequest(
            messageId: message.id,
            bodyStorageURI: message.bodyStorageURI,
            bodyText: message.bodyText,
            senderEmail: message.senderEmail,
            subject: message.subject
        )
    }

    static func remoteImageFallbackOriginalWarmRequest(
        for message: ChatMessageRowModel,
        notification: Notification
    ) -> OriginalEmailWarmRequest? {
        guard let warmedMessageId = notification.userInfo?[HTMLContentLoader.remoteImageAttachmentFallbackMessageIdUserInfoKey] as? String,
              warmedMessageId == message.id else {
            return nil
        }

        return originalEmailWarmRequest(for: message)
    }

    static func replacingRemoteImageFallbackOriginalWarmTask(
        _ existingTask: Task<Void, Never>?,
        request: OriginalEmailWarmRequest,
        warmer: any OriginalEmailSourceWarming
    ) -> Task<Void, Never> {
        existingTask?.cancel()
        return Task(priority: .utility) {
            await warmer.warmOriginalEmailSource(request: request)
        }
    }
}

private struct EmailPreviewCardHeightPreference: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
