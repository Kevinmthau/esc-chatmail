import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

struct EmailPreviewSnapshotView: View {
    let htmlContent: String
    let previewCacheKey: String
    let isDarkMode: Bool
    let senderEmail: String?
    let message: Message?
    let messageId: String?
    /// The pipeline's values of `htmlContent` (`HTMLPreviewPayload.derivedValues`). With them the
    /// card's task identity, evaluated at every body evaluation, hashes nothing; without them it
    /// hashes the whole HTML on the main actor each time, as before.
    let derivedValues: HTMLPreviewDerivedValues?
    private let onSettledHeight: (CGFloat) -> Void

    @StateObject private var viewModel: EmailPreviewSnapshotViewModel

    typealias CacheLookup = @MainActor (String, EmailPreviewSnapshotCacheAccountGeneration) async -> EmailPreviewSnapshotCacheEntry?

    init(
        htmlContent: String,
        previewCacheKey: String,
        isDarkMode: Bool,
        senderEmail: String?,
        message: Message?,
        messageId: String? = nil,
        derivedValues: HTMLPreviewDerivedValues? = nil,
        seedHeight: CGFloat? = nil,
        onSettledHeight: @escaping (CGFloat) -> Void = { _ in },
        cacheLookup: CacheLookup? = nil,
        cache: EmailPreviewSnapshotCache = .shared,
        renderer: (any EmailPreviewSnapshotRendering)? = nil
    ) {
        self.htmlContent = htmlContent
        self.previewCacheKey = previewCacheKey
        self.isDarkMode = isDarkMode
        self.senderEmail = senderEmail
        self.message = message
        self.messageId = messageId
        self.derivedValues = derivedValues
        self.onSettledHeight = onSettledHeight
        self._viewModel = StateObject(
            wrappedValue: EmailPreviewSnapshotViewModel(cache: cache, renderer: renderer, seedHeight: seedHeight, cacheLookup: cacheLookup)
        )
    }

    var body: some View {
        contentView
            .onChange(of: viewModel.completedCacheKey) { _, key in
                if key != nil { onSettledHeight(viewModel.displayHeight) }
            }
    }

    @ViewBuilder
    private var contentView: some View {
        if viewModel.didFail {
            MiniEmailWebView(
                htmlContent: htmlContent,
                previewCacheKey: previewCacheKey,
                isDarkMode: isDarkMode,
                senderEmail: senderEmail,
                message: message,
                derivedValues: derivedValues,
                seedHeight: viewModel.displayHeight,
                onSettledHeight: onSettledHeight
            )
            .background {
                GeometryReader { geometry in
                    snapshotLoadTask(width: geometry.size.width)
                }
            }
        } else {
            GeometryReader { geometry in
                content(width: geometry.size.width)
                    .background(snapshotLoadTask(width: geometry.size.width))
            }
            .frame(height: viewModel.displayHeight)
        }
    }

    private func snapshotLoadTask(width: CGFloat) -> some View {
        let effectiveWidth = width > 1 ? width : viewModel.lastContainerWidth
        return Color.clear
            .task(id: loadTaskIdentity(for: effectiveWidth)) {
                await viewModel.loadSnapshot(
                    htmlContent: htmlContent,
                    previewCacheKey: previewCacheKey,
                    isDarkMode: isDarkMode,
                    senderEmail: senderEmail,
                    message: message,
                    messageId: messageId,
                    derivedValues: derivedValues,
                    containerWidth: effectiveWidth
                )
            }
    }

    @ViewBuilder
    private func content(width: CGFloat) -> some View {
        if let snapshotImage = viewModel.snapshotImage {
            Image(platformImage: snapshotImage)
                .resizable()
                .interpolation(.medium)
                .scaledToFill()
                .frame(width: max(width, 1), height: viewModel.displayHeight)
                .clipped()
        } else {
            loadingPreview
        }
    }

    private var loadingPreview: some View {
        ZStack {
            Rectangle()
                .fill(isDarkMode ? Color.systemGray6 : Color.secondarySystemBackground)
            ProgressView()
                .controlSize(.small)
        }
        // The page's appearance, as the fill is chosen by: in a dark app a light card would
        // otherwise follow a dark placeholder.
        .environment(\.colorScheme, isDarkMode ? .dark : .light)
    }

    private func loadIdentity(for width: CGFloat) -> String {
        guard width > 1 else {
            return "pending-width"
        }

        return EmailPreviewSnapshotViewModel.cacheKey(
            previewCacheKey: previewCacheKey,
            htmlContent: htmlContent,
            derivedValues: derivedValues,
            containerWidth: width,
            isDarkMode: isDarkMode
        )
    }

    private func loadTaskIdentity(for width: CGFloat) -> String {
        let identity = loadIdentity(for: width)
        guard viewModel.didFail else {
            return identity
        }
        return "\(identity)|retry:\(viewModel.retryGeneration)"
    }
}

@MainActor
final class EmailPreviewSnapshotViewModel: ObservableObject {
    @Published private(set) var snapshotImage: PlatformImage?
    @Published private(set) var displayHeight: CGFloat = HTMLPreviewSizing.defaultPreviewHeight
    @Published private(set) var completedCacheKey: String?
    @Published private(set) var lastContainerWidth: CGFloat = 0
    @Published private(set) var didFail = false
    @Published private(set) var retryGeneration = 0

    private var seedHeight: CGFloat?
    private let cache: EmailPreviewSnapshotCache
    private let cacheLookup: EmailPreviewSnapshotView.CacheLookup?
    private let renderer: (any EmailPreviewSnapshotRendering)?
    private let retryBackoff: TimeInterval
    private let maximumAutomaticRetryAttempts: Int
    private var loadGeneration = 0
    private var activeRequest: ActiveRequest?
    private var failedAttemptsByCacheKey: [String: FailedAttempt] = [:]
    private var retryTasksByCacheKey: [String: Task<Void, Never>] = [:]
    private var accountGenerationAnchor: EmailPreviewSnapshotCacheAccountGeneration?

    private struct ActiveRequest {
        let generation: Int
        let cacheKey: String
    }

    private struct FailedAttempt {
        let count: Int
        let nextRetryAt: Date
    }

    private struct AccountGenerations {
        let snapshotCache: EmailPreviewSnapshotCacheAccountGeneration
        let renderedMessageCache: RenderedMessageCacheAccountGeneration
        let snapshotRenderer: EmailPreviewSnapshotRenderAccountGeneration?
    }

    init(
        cache: EmailPreviewSnapshotCache = .shared,
        renderer: (any EmailPreviewSnapshotRendering)? = nil,
        retryBackoff: TimeInterval = 1.0,
        maximumAutomaticRetryAttempts: Int = 1,
        seedHeight: CGFloat? = nil,
        cacheLookup: EmailPreviewSnapshotView.CacheLookup? = nil
    ) {
        self.seedHeight = seedHeight
        self.cacheLookup = cacheLookup
        self.displayHeight = seedHeight ?? HTMLPreviewSizing.defaultPreviewHeight
        self.cache = cache
        self.renderer = renderer
        self.retryBackoff = retryBackoff
        self.maximumAutomaticRetryAttempts = maximumAutomaticRetryAttempts
    }

    @MainActor
    func loadSnapshot(
        htmlContent: String,
        previewCacheKey: String,
        isDarkMode: Bool,
        senderEmail: String?,
        message: Message?,
        messageId: String?,
        derivedValues: HTMLPreviewDerivedValues? = nil,
        containerWidth: CGFloat
    ) async {
        guard containerWidth > 1 else {
            return
        }
        let diagnosticMessageId = messageId ?? message?.id

        let cacheKey = Self.cacheKey(
            previewCacheKey: previewCacheKey,
            htmlContent: htmlContent,
            derivedValues: derivedValues,
            containerWidth: containerWidth,
            isDarkMode: isDarkMode
        )

        let resolvedRenderer = renderer ?? EmailPreviewSnapshotRenderer.shared
        guard let accountGenerations = await captureAccountGenerations(
            renderer: resolvedRenderer,
            requiresRendererGeneration: renderer == nil
        ) else {
            return
        }
        guard acceptsAccountGeneration(accountGenerations.snapshotCache) else {
            return
        }

        let generation = beginRequest(cacheKey: cacheKey, containerWidth: containerWidth)

        guard completedCacheKey != cacheKey || didFail else {
            return
        }

        guard await isActive(
            generation: generation,
            cacheKey: cacheKey,
            accountGenerations: accountGenerations,
            renderer: resolvedRenderer
        ) else {
            return
        }

        let isRetryingFailedKey = failedAttemptsByCacheKey[cacheKey] != nil
        if isRetryingFailedKey {
            didFail = true
        } else {
            snapshotImage = nil
            didFail = false
            displayHeight = seedHeight ?? displayHeight
        }

        let cached: EmailPreviewSnapshotCacheEntry?
        if let cacheLookup {
            cached = await cacheLookup(cacheKey, accountGenerations.snapshotCache)
        } else {
            cached = await cache.load(for: cacheKey, expectedAccountGeneration: accountGenerations.snapshotCache)
        }
        if let cached {
            guard await isActive(
                generation: generation,
                cacheKey: cacheKey,
                accountGenerations: accountGenerations,
                renderer: resolvedRenderer
            ) else {
                return
            }

            if let image = PlatformImage(data: cached.imageData) {
                EmailPreviewSnapshotDiagnostics.logCacheHit(
                    cacheKey: cacheKey,
                    messageId: diagnosticMessageId
                )
                guard await isActive(
                    generation: generation,
                    cacheKey: cacheKey,
                    accountGenerations: accountGenerations,
                    renderer: resolvedRenderer
                ) else {
                    return
                }
                await recordSnapshotMetadata(
                    cached,
                    previewCacheKey: previewCacheKey,
                    snapshotCacheKey: cacheKey,
                    messageId: diagnosticMessageId,
                    expectedAccountGeneration: accountGenerations.renderedMessageCache
                )
                guard await isActive(
                    generation: generation,
                    cacheKey: cacheKey,
                    accountGenerations: accountGenerations,
                    renderer: resolvedRenderer
                ) else {
                    return
                }
                snapshotImage = image
                displayHeight = HTMLPreviewSizing.clampedHeight(cached.displayHeight)
                seedHeight = displayHeight
                completedCacheKey = cacheKey
                clearFailedAttempt(for: cacheKey)
                return
            }

            EmailPreviewSnapshotDiagnostics.logCacheMiss(
                cacheKey: cacheKey,
                messageId: diagnosticMessageId,
                reason: "invalid-image-data"
            )
        } else {
            guard await isActive(
                generation: generation,
                cacheKey: cacheKey,
                accountGenerations: accountGenerations,
                renderer: resolvedRenderer
            ) else {
                return
            }

            EmailPreviewSnapshotDiagnostics.logCacheMiss(
                cacheKey: cacheKey,
                messageId: diagnosticMessageId,
                reason: "not-found"
            )
        }

        guard shouldAttemptRender(cacheKey: cacheKey) else {
            return
        }

        let renderStart = CFAbsoluteTimeGetCurrent()
        do {
            let result = try await resolvedRenderer.render(
                request: EmailPreviewSnapshotRequest(
                    html: htmlContent,
                    cacheKey: cacheKey,
                    containerWidth: containerWidth,
                    isDarkMode: isDarkMode,
                    senderEmail: senderEmail,
                    message: message,
                    derivedValues: derivedValues
                ),
                expectedAccountGeneration: accountGenerations.snapshotRenderer
            )

            guard result.cacheKey == cacheKey,
                  await isActive(
                    generation: generation,
                    cacheKey: cacheKey,
                    accountGenerations: accountGenerations,
                    renderer: resolvedRenderer
                  ) else {
                return
            }

            // An incomplete snapshot is shown all the same; the cache keeps it in memory only.
            let cached = await cache.store(
                image: result.image,
                displayHeight: result.displayHeight,
                pixelScale: result.pixelScale,
                isComplete: result.isComplete,
                for: result.cacheKey,
                expectedAccountGeneration: accountGenerations.snapshotCache
            )

            guard await isActive(
                generation: generation,
                cacheKey: cacheKey,
                accountGenerations: accountGenerations,
                renderer: resolvedRenderer
            ) else {
                return
            }

            EmailPreviewSnapshotDiagnostics.logRenderSuccess(
                cacheKey: result.cacheKey,
                messageId: diagnosticMessageId,
                duration: CFAbsoluteTimeGetCurrent() - renderStart,
                displayHeight: result.displayHeight,
                storedTier: EmailPreviewSnapshotStoredTier(stored: cached != nil, isComplete: result.isComplete),
                isComplete: result.isComplete
            )
            if let cached {
                guard await isActive(
                    generation: generation,
                    cacheKey: cacheKey,
                    accountGenerations: accountGenerations,
                    renderer: resolvedRenderer
                ) else {
                    return
                }
                await recordSnapshotMetadata(
                    cached,
                    previewCacheKey: previewCacheKey,
                    snapshotCacheKey: result.cacheKey,
                    messageId: diagnosticMessageId,
                    expectedAccountGeneration: accountGenerations.renderedMessageCache
                )
                guard await isActive(
                    generation: generation,
                    cacheKey: cacheKey,
                    accountGenerations: accountGenerations,
                    renderer: resolvedRenderer
                ) else {
                    return
                }
            }
            snapshotImage = result.image
            displayHeight = HTMLPreviewSizing.clampedHeight(result.displayHeight)
            seedHeight = displayHeight
            completedCacheKey = cacheKey
            clearFailedAttempt(for: cacheKey)
        } catch is CancellationError {
            return
        } catch {
            guard await isActive(
                generation: generation,
                cacheKey: cacheKey,
                accountGenerations: accountGenerations,
                renderer: resolvedRenderer
            ) else {
                return
            }

            EmailPreviewSnapshotDiagnostics.logRenderFailure(
                cacheKey: cacheKey,
                messageId: diagnosticMessageId,
                duration: CFAbsoluteTimeGetCurrent() - renderStart,
                error: error
            )
            EmailPreviewSnapshotDiagnostics.logMiniEmailWebViewFallback(
                cacheKey: cacheKey,
                messageId: diagnosticMessageId
            )
            didFail = true
            recordFailedAttempt(for: cacheKey)
        }
    }

    /// The snapshot's cache key, from the pipeline's digest of the HTML where there is one
    /// (byte-identical to the key made from the HTML), so neither the card's task identity nor a
    /// load hashes the whole HTML on the main actor.
    nonisolated static func cacheKey(
        previewCacheKey: String,
        htmlContent: String,
        derivedValues: HTMLPreviewDerivedValues?,
        containerWidth: CGFloat,
        isDarkMode: Bool
    ) -> String {
        EmailPreviewSnapshotCacheKey.make(
            previewCacheKey: previewCacheKey,
            renderedHTMLFingerprint: derivedValues?.contentFingerprint
                ?? EmailPreviewSnapshotCacheKey.contentFingerprint(for: htmlContent),
            containerWidth: containerWidth,
            isDarkMode: isDarkMode
        )
    }

    private func beginRequest(cacheKey: String, containerWidth: CGFloat) -> Int {
        loadGeneration &+= 1
        let generation = loadGeneration
        activeRequest = ActiveRequest(generation: generation, cacheKey: cacheKey)
        lastContainerWidth = containerWidth
        return generation
    }

    private func isActive(generation: Int, cacheKey: String) -> Bool {
        guard !Task.isCancelled,
              activeRequest?.generation == generation,
              activeRequest?.cacheKey == cacheKey else {
            return false
        }
        return true
    }

    private func captureAccountGenerations(
        renderer: any EmailPreviewSnapshotRendering,
        requiresRendererGeneration: Bool
    ) async -> AccountGenerations? {
        guard let snapshotCache = await cache.captureAccountGeneration(),
              let renderedMessageCache = await RenderedMessageCache.shared.captureAccountGeneration() else {
            return nil
        }
        let snapshotRenderer = renderer.captureAccountGeneration()
        guard !requiresRendererGeneration || snapshotRenderer != nil else {
            return nil
        }
        let generations = AccountGenerations(
            snapshotCache: snapshotCache,
            renderedMessageCache: renderedMessageCache,
            snapshotRenderer: snapshotRenderer
        )
        guard await accountGenerationsAreCurrent(generations, renderer: renderer) else {
            return nil
        }
        return generations
    }

    private func isActive(
        generation: Int,
        cacheKey: String,
        accountGenerations: AccountGenerations,
        renderer: any EmailPreviewSnapshotRendering
    ) async -> Bool {
        guard isActive(generation: generation, cacheKey: cacheKey) else {
            return false
        }
        return await accountGenerationsAreCurrent(accountGenerations, renderer: renderer)
    }

    private func accountGenerationsAreCurrent(
        _ generations: AccountGenerations,
        renderer: any EmailPreviewSnapshotRendering
    ) async -> Bool {
        let cacheIsCurrent = await cache.isAccountGenerationCurrent(generations.snapshotCache)
        let renderedCacheIsCurrent = await RenderedMessageCache.shared.isAccountGenerationCurrent(
            generations.renderedMessageCache
        )
        guard cacheIsCurrent, renderedCacheIsCurrent else {
            revokeAccountWork()
            return false
        }
        if let snapshotRenderer = generations.snapshotRenderer {
            guard renderer.isAccountGenerationCurrent(snapshotRenderer) else {
                revokeAccountWork()
                return false
            }
        }
        return true
    }

    private func acceptsAccountGeneration(
        _ generation: EmailPreviewSnapshotCacheAccountGeneration
    ) -> Bool {
        if let accountGenerationAnchor {
            guard accountGenerationAnchor == generation else {
                revokeAccountWork()
                return false
            }
        } else {
            accountGenerationAnchor = generation
        }
        return true
    }

    private func revokeAccountWork() {
        loadGeneration &+= 1
        activeRequest = nil
        snapshotImage = nil
        seedHeight = nil
        displayHeight = HTMLPreviewSizing.defaultPreviewHeight
        completedCacheKey = nil
        lastContainerWidth = 0
        didFail = false
        failedAttemptsByCacheKey.removeAll()
        retryTasksByCacheKey.values.forEach { $0.cancel() }
        retryTasksByCacheKey.removeAll()
    }

    private func shouldAttemptRender(cacheKey: String) -> Bool {
        guard let failedAttempt = failedAttemptsByCacheKey[cacheKey] else {
            return true
        }
        return Date() >= failedAttempt.nextRetryAt
    }

    private func recordFailedAttempt(for cacheKey: String) {
        let previousCount = failedAttemptsByCacheKey[cacheKey]?.count ?? 0
        let count = previousCount + 1
        let delay = retryDelay(failureCount: count)
        failedAttemptsByCacheKey[cacheKey] = FailedAttempt(
            count: count,
            nextRetryAt: Date().addingTimeInterval(delay)
        )

        guard count <= maximumAutomaticRetryAttempts else {
            cancelRetry(for: cacheKey)
            return
        }

        scheduleRetry(cacheKey: cacheKey, failureCount: count, delay: delay)
    }

    private func clearFailedAttempt(for cacheKey: String) {
        failedAttemptsByCacheKey[cacheKey] = nil
        didFail = false
        cancelRetry(for: cacheKey)
    }

    private func retryDelay(failureCount: Int) -> TimeInterval {
        let multiplier = pow(2.0, Double(max(0, failureCount - 1)))
        return min(30.0, max(0.05, retryBackoff * multiplier))
    }

    private func scheduleRetry(cacheKey: String, failureCount: Int, delay: TimeInterval) {
        cancelRetry(for: cacheKey)
        retryTasksByCacheKey[cacheKey] = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            } catch {
                return
            }

            self?.triggerRetry(cacheKey: cacheKey, failureCount: failureCount)
        }
    }

    private func triggerRetry(cacheKey: String, failureCount: Int) {
        retryTasksByCacheKey[cacheKey] = nil
        guard didFail,
              activeRequest?.cacheKey == cacheKey,
              failedAttemptsByCacheKey[cacheKey]?.count == failureCount else {
            return
        }
        retryGeneration &+= 1
    }

    private func cancelRetry(for cacheKey: String) {
        retryTasksByCacheKey[cacheKey]?.cancel()
        retryTasksByCacheKey[cacheKey] = nil
    }

    private func recordSnapshotMetadata(
        _ entry: EmailPreviewSnapshotCacheEntry,
        previewCacheKey: String,
        snapshotCacheKey: String,
        messageId: String?,
        expectedAccountGeneration: RenderedMessageCacheAccountGeneration
    ) async {
        guard let messageId,
              let sourceSignature = Self.sourceSignature(
                fromPreviewCacheKey: previewCacheKey,
                messageId: messageId
              ) else {
            return
        }

        await RenderedMessageCache.shared.recordSnapshotMetadata(
            RenderedMessageSnapshotMetadata(
                snapshotCacheKey: snapshotCacheKey,
                displayHeight: Double(entry.displayHeight),
                pixelScale: Double(entry.pixelScale),
                createdAt: entry.createdAt
            ),
            messageId: messageId,
            sourceSignature: sourceSignature,
            variantKey: RenderedMessageVariantKey("snapshot:\(snapshotCacheKey)"),
            expectedAccountGeneration: expectedAccountGeneration
        )
    }

    private static func sourceSignature(
        fromPreviewCacheKey previewCacheKey: String,
        messageId: String
    ) -> String? {
        let prefix = "\(messageId)|"
        guard previewCacheKey.hasPrefix(prefix) else {
            return nil
        }

        let remainder = previewCacheKey.dropFirst(prefix.count)
        guard let modeRange = remainder.range(of: "|mode:") else {
            return nil
        }

        let sourceSignature = remainder[..<modeRange.lowerBound]
        return sourceSignature.isEmpty ? nil : String(sourceSignature)
    }
}
