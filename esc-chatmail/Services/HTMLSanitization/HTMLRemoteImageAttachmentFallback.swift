import Foundation
#if canImport(UIKit)
import UIKit
#endif

struct HTMLRemoteImageAccountGeneration: Equatable, Sendable {
    fileprivate let value: UInt64
}

/// Bound to the preparation that selected these URLs, including its sender (the cache key's
/// Referer) and account epochs. The open session selects this alongside the rendered body.
struct ReaderImageRepairContext: Equatable, Sendable {
    let candidateURLs: [String]
    let messageId: String
    let senderEmail: String?
    let account: HTMLContentAccountGeneration
    let remoteAccount: HTMLRemoteImageAccountGeneration

    var estimatedSizeBytes: Int {
        candidateURLs.reduce(messageId.utf8.count + (senderEmail?.utf8.count ?? 0)) { $0 + $1.utf8.count }
    }
}

struct ReaderImageRepairResult: Sendable {
    var replacements: [String: String] = [:]
    var needsRetry = false
    static let empty = Self()
}

/// Rewrites a narrow set of remote HTML images to data URLs when the host serves them as
/// downloadable attachments or advertises modern formats (AVIF/WEBP) that WKWebView does not
/// always decode reliably in newsletter previews.
actor HTMLRemoteImageAttachmentFallback {
    typealias RequestExecutor = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    static let shared = HTMLRemoteImageAttachmentFallback()

    struct CachedRewriteResult {
        let html: String
        let hasPendingUpdates: Bool
        let needsWarmup: Bool
        var pendingReaderURLs: [String] = []
    }

    private struct ImageSourceMatch {
        let resolvedURL: String
        let range: NSRange
    }

    private enum DataURLResolutionResult: Sendable {
        case rewritten(String)
        case unchanged
        case transientFailure(String)
    }

    private enum FinalizedDataURLResolutionResult: Sendable {
        case rewritten(String)
        case unchanged
        case transientFailure
    }

    private enum PreviewDataURLResolutionResult: Sendable {
        case rewritten(String)
        case unchanged
        case pending
    }

    private enum CandidateEligibility {
        case attachmentStyle
        case riskyModernFormat
    }

    private struct CostBoundedStringCache: Sendable {
        private var values: [String: String] = [:]
        private var costs: [String: Int] = [:]
        private var usageOrder: [String] = []
        private let maxEntries: Int
        private let maxTotalCost: Int
        private var currentTotalCost = 0

        init(maxEntries: Int, maxTotalCost: Int) {
            precondition(maxEntries > 0, "maxEntries must be positive")
            precondition(maxTotalCost > 0, "maxTotalCost must be positive")

            self.maxEntries = maxEntries
            self.maxTotalCost = maxTotalCost
        }

        mutating func value(forKey key: String) -> String? {
            guard let value = values[key] else { return nil }
            touch(key)
            return value
        }

        mutating func insert(_ value: String, forKey key: String, cost: Int) {
            guard cost > 0, cost <= maxTotalCost else { return }

            if let existingCost = costs[key] {
                currentTotalCost -= existingCost
            }
            values[key] = nil
            costs[key] = nil
            usageOrder.removeAll { $0 == key }

            while !usageOrder.isEmpty && (usageOrder.count >= maxEntries || currentTotalCost + cost > maxTotalCost) {
                evictLeastRecentlyUsed()
            }

            values[key] = value
            costs[key] = cost
            usageOrder.append(key)
            currentTotalCost += cost
        }

        mutating func removeAll() {
            values.removeAll()
            costs.removeAll()
            usageOrder.removeAll()
            currentTotalCost = 0
        }

        private mutating func touch(_ key: String) {
            usageOrder.removeAll { $0 == key }
            usageOrder.append(key)
        }

        private mutating func evictLeastRecentlyUsed() {
            guard let key = usageOrder.first else { return }
            usageOrder.removeFirst()
            if let cost = costs.removeValue(forKey: key) {
                currentTotalCost -= cost
            }
            values.removeValue(forKey: key)
        }
    }

    private static let imageSourceRegex: NSRegularExpression = {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(
            pattern: #"<img\b[^>]*?\bsrc\s*=\s*(['"])([^"']+)\1"#,
            options: [.caseInsensitive]
        )
    }()

    private static let rewritableSourceImageMimeTypes: Set<String> = [
        "image/png",
        "image/jpeg",
        "image/jpg",
        "image/gif",
        "image/webp",
        "image/avif",
        "image/bmp",
        "image/x-icon",
        "image/vnd.microsoft.icon"
    ]

    private static let dynamicNonImageExtensions: Set<String> = [
        "php",
        "asp",
        "aspx",
        "jsp",
        "cgi",
        "do",
        "action"
    ]

    private static let mobileUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148"

    private let requestExecutor: RequestExecutor
    private var rewrittenDataURLCache: CostBoundedStringCache
    private var unchangedURLCache = BoundedSet<String>(maxSize: 500, prunePercentage: 0.2)
    private struct InFlightResolution: Sendable {
        let accountGeneration: UInt64
        let task: Task<FinalizedDataURLResolutionResult, Never>
    }
    private var inFlightResolutions: [String: InFlightResolution] = [:]
    private var acceptsAccountWork = true
    private var accountGeneration: UInt64 = 0
    static let maxCandidatesPerDocument = 6
    /// The most bytes of one image this takes, as fetched and again as the data URL's
    /// payload.
    static let maxInlineBytes = 2 * 1024 * 1024
    /// The longer side, in pixels, of an image this puts in a page. Not the image caches'
    /// 1,440: the page draws this image at the width its HTML gives it, so a tall one
    /// (600 x 4,000) cut to 1,440 on its longer side would be drawn at nearly three times
    /// the pixels it has left. 4,096 keeps such an image whole and bounds the bitmap at
    /// 64 MB.
    static let maxInlinePixelDimension: CGFloat = 4_096
    private let previewEagerResolutionTimeoutNanoseconds: UInt64

    /// - Parameter requestExecutor: the default reads through
    ///   `SSRFGuardingURLSession.boundedData`, so a body past `maxInlineBytes` is given up
    ///   while it arrives and a status that is not a success is refused with none of its
    ///   body kept. `data(for:)` here buffered whatever the sender's host served, and the
    ///   size check ran on the result.
    init(
        requestExecutor: @escaping RequestExecutor = { request in
            try await SSRFGuardingURLSession.boundedData(
                for: request,
                maxBytes: HTMLRemoteImageAttachmentFallback.maxInlineBytes,
                acceptResponse: { response in
                    guard let httpResponse = response as? HTTPURLResponse else {
                        throw RemoteImageFetchError.invalidStatusCode(-1)
                    }
                    guard (200...299).contains(httpResponse.statusCode) else {
                        throw RemoteImageFetchError.invalidStatusCode(httpResponse.statusCode)
                    }
                }
            )
        },
        rewrittenDataURLCacheMaxEntries: Int = 32,
        rewrittenDataURLCacheMaxBytes: Int = 8 * 1024 * 1024,
        previewEagerResolutionTimeout: TimeInterval = 0.3
    ) {
        self.requestExecutor = requestExecutor
        self.rewrittenDataURLCache = CostBoundedStringCache(
            maxEntries: rewrittenDataURLCacheMaxEntries,
            maxTotalCost: rewrittenDataURLCacheMaxBytes
        )
        self.previewEagerResolutionTimeoutNanoseconds = UInt64(max(0, previewEagerResolutionTimeout) * 1_000_000_000)
    }

    func captureAccountGeneration() -> HTMLRemoteImageAccountGeneration? {
        guard acceptsAccountWork else { return nil }
        return HTMLRemoteImageAccountGeneration(value: accountGeneration)
    }

    func cachedInlineAttachmentStyleImages(
        in html: String,
        senderEmail: String?,
        expectedAccountGeneration: HTMLRemoteImageAccountGeneration? = nil
    ) -> CachedRewriteResult {
        cachedImages(
            in: html,
            senderEmail: senderEmail,
            eligibility: .attachmentStyle,
            expectedAccountGeneration: expectedAccountGeneration
        )
    }

    func cachedRiskyModernFormatImages(
        in html: String,
        senderEmail: String?,
        expectedAccountGeneration: HTMLRemoteImageAccountGeneration? = nil
    ) -> CachedRewriteResult {
        cachedImages(
            in: html,
            senderEmail: senderEmail,
            eligibility: .riskyModernFormat,
            expectedAccountGeneration: expectedAccountGeneration
        )
    }

    private func cachedImages(
        in html: String,
        senderEmail: String?,
        eligibility: CandidateEligibility,
        expectedAccountGeneration: HTMLRemoteImageAccountGeneration?
    ) -> CachedRewriteResult {
        guard resolvedAccountGeneration(expectedAccountGeneration) != nil else {
            return CachedRewriteResult(html: html, hasPendingUpdates: false, needsWarmup: false)
        }
        let matches = Self.imageSourceMatches(in: html)
        guard !matches.isEmpty else {
            return CachedRewriteResult(html: html, hasPendingUpdates: false, needsWarmup: false)
        }

        let senderBaseURL = EmailSenderBaseURLResolver.baseURL(from: senderEmail)
        let candidateURLs = eligibleCandidateURLs(from: matches, eligibility: eligibility)
        guard !candidateURLs.isEmpty else {
            return CachedRewriteResult(html: html, hasPendingUpdates: false, needsWarmup: false)
        }

        var rewrittenURLs: [String: String] = [:]
        var pendingReaderURLs: [String] = []
        var hasPendingUpdates = false
        var needsWarmup = false

        for url in candidateURLs {
            let cacheKey = cacheKey(for: url, senderBaseURL: senderBaseURL)

            if let cached = rewrittenDataURLCache.value(forKey: cacheKey) {
                rewrittenURLs[url] = cached
                continue
            }

            if unchangedURLCache.contains(cacheKey) {
                continue
            }

            if eligibility == .riskyModernFormat { pendingReaderURLs.append(url) }
            hasPendingUpdates = true
            if inFlightResolutions[cacheKey] == nil {
                needsWarmup = true
            }
        }

        return CachedRewriteResult(
            html: Self.rewritingHTML(html, matches: matches, replacements: rewrittenURLs),
            hasPendingUpdates: hasPendingUpdates,
            needsWarmup: needsWarmup,
            pendingReaderURLs: pendingReaderURLs
        )
    }

    func previewInlineAttachmentStyleImages(
        in html: String,
        senderEmail: String?,
        expectedAccountGeneration: HTMLRemoteImageAccountGeneration? = nil
    ) async -> CachedRewriteResult {
        guard let generation = resolvedAccountGeneration(expectedAccountGeneration) else {
            return CachedRewriteResult(html: html, hasPendingUpdates: false, needsWarmup: false)
        }
        let matches = Self.imageSourceMatches(in: html)
        guard !matches.isEmpty else {
            return CachedRewriteResult(html: html, hasPendingUpdates: false, needsWarmup: false)
        }

        let senderBaseURL = EmailSenderBaseURLResolver.baseURL(from: senderEmail)
        let candidateURLs = eligibleCandidateURLs(from: matches)
        guard !candidateURLs.isEmpty else {
            return CachedRewriteResult(html: html, hasPendingUpdates: false, needsWarmup: false)
        }

        var rewrittenURLs: [String: String] = [:]
        var hasPendingUpdates = false
        var needsWarmup = false
        var eagerResolutionURLs: [String] = []

        for urlString in candidateURLs {
            let cacheKey = cacheKey(for: urlString, senderBaseURL: senderBaseURL)

            if let cached = rewrittenDataURLCache.value(forKey: cacheKey) {
                rewrittenURLs[urlString] = cached
                continue
            }

            if unchangedURLCache.contains(cacheKey) {
                continue
            }

            guard let url = URL(string: urlString),
                  Self.isHighConfidenceAttachmentImageURL(url) else {
                hasPendingUpdates = true
                if inFlightResolutions[cacheKey] == nil {
                    needsWarmup = true
                }
                continue
            }

            eagerResolutionURLs.append(urlString)
        }

        let eagerResults = await previewResolvedDataURLs(
            for: eagerResolutionURLs,
            senderBaseURL: senderBaseURL,
            timeoutNanoseconds: previewEagerResolutionTimeoutNanoseconds,
            accountGeneration: generation
        )
        guard isCurrentAccountGeneration(generation) else {
            return CachedRewriteResult(html: html, hasPendingUpdates: false, needsWarmup: false)
        }
        for urlString in eagerResolutionURLs {
            switch eagerResults[urlString] ?? .pending {
            case .rewritten(let dataURL):
                rewrittenURLs[urlString] = dataURL
            case .unchanged:
                continue
            case .pending:
                hasPendingUpdates = true
                needsWarmup = true
            }
        }

        return CachedRewriteResult(
            html: Self.rewritingHTML(html, matches: matches, replacements: rewrittenURLs),
            hasPendingUpdates: hasPendingUpdates,
            needsWarmup: needsWarmup
        )
    }

    func inlineAttachmentStyleImages(
        in html: String,
        senderEmail: String?,
        perURLTimeoutNanoseconds: UInt64? = nil,
        expectedAccountGeneration: HTMLRemoteImageAccountGeneration? = nil
    ) async -> String {
        await inlineImages(
            in: html,
            senderEmail: senderEmail,
            perURLTimeoutNanoseconds: perURLTimeoutNanoseconds,
            eligibility: .attachmentStyle,
            expectedAccountGeneration: expectedAccountGeneration
        )
    }

    func resolveBrokenReaderImages(
        _ brokenSources: [String], in context: ReaderImageRepairContext
    ) async -> ReaderImageRepairResult {
        guard let generation = resolvedAccountGeneration(context.remoteAccount) else { return .empty }
        let reported = Set(brokenSources.prefix(Self.maxCandidatesPerDocument))
        let sender = EmailSenderBaseURLResolver.baseURL(from: context.senderEmail)
        return await withTaskGroup(of: (String, FinalizedDataURLResolutionResult).self) { group in
            var result = ReaderImageRepairResult()
            for source in context.candidateURLs.prefix(Self.maxCandidatesPerDocument) where reported.contains(source) {
                guard !Task.isCancelled, let url = URL(string: source),
                      isEligibleCandidate(url, eligibility: .riskyModernFormat) else { continue }
                let key = cacheKey(for: source, senderBaseURL: sender)
                if let cached = rewrittenDataURLCache.value(forKey: key) {
                    result.replacements[source] = cached
                } else if !unchangedURLCache.contains(key),
                          let task = dataURLResolutionTask(for: source, senderBaseURL: sender, cacheKey: key, accountGeneration: generation) {
                    group.addTask { (source, await task.value) }
                }
            }
            for await (source, resolution) in group {
                switch resolution {
                case .rewritten(let replacement):
                    result.replacements[source] = replacement
                case .transientFailure:
                    result.needsRetry = true
                case .unchanged:
                    break
                }
            }
            return isCurrentAccountGeneration(generation) ? result : .empty
        }
    }

    func inlineRiskyModernFormatImages(
        in html: String,
        senderEmail: String?,
        perURLTimeoutNanoseconds: UInt64? = nil,
        expectedAccountGeneration: HTMLRemoteImageAccountGeneration? = nil
    ) async -> String {
        await inlineImages(
            in: html,
            senderEmail: senderEmail,
            perURLTimeoutNanoseconds: perURLTimeoutNanoseconds,
            eligibility: .riskyModernFormat,
            expectedAccountGeneration: expectedAccountGeneration
        )
    }

    private func inlineImages(
        in html: String,
        senderEmail: String?,
        perURLTimeoutNanoseconds: UInt64?,
        eligibility: CandidateEligibility,
        expectedAccountGeneration: HTMLRemoteImageAccountGeneration?
    ) async -> String {
        guard let generation = resolvedAccountGeneration(expectedAccountGeneration) else { return html }
        let matches = Self.imageSourceMatches(in: html)
        guard !matches.isEmpty else { return html }

        let senderBaseURL = EmailSenderBaseURLResolver.baseURL(from: senderEmail)
        let candidateURLs = eligibleCandidateURLs(from: matches, eligibility: eligibility)
        guard !candidateURLs.isEmpty else { return html }

        let rewrittenURLs = await resolveCandidateDataURLs(
            candidateURLs,
            senderBaseURL: senderBaseURL,
            perURLTimeoutNanoseconds: perURLTimeoutNanoseconds,
            accountGeneration: generation
        )

        guard isCurrentAccountGeneration(generation), !rewrittenURLs.isEmpty else { return html }

        return Self.rewritingHTML(html, matches: matches, replacements: rewrittenURLs)
    }

    private func resolveCandidateDataURLs(
        _ candidateURLs: [String],
        senderBaseURL: URL?,
        perURLTimeoutNanoseconds: UInt64?,
        accountGeneration: UInt64
    ) async -> [String: String] {
        await withTaskGroup(of: (String, String?).self) { group in
            for url in candidateURLs {
                if Task.isCancelled { break }
                group.addTask { [self, senderBaseURL] in
                    let dataURL = await self.resolvedDataURL(
                        for: url,
                        senderBaseURL: senderBaseURL,
                        timeoutNanoseconds: perURLTimeoutNanoseconds,
                        accountGeneration: accountGeneration
                    )
                    return (url, dataURL)
                }
            }

            var rewrittenURLs: [String: String] = [:]
            for await (url, dataURL) in group {
                if let dataURL {
                    rewrittenURLs[url] = dataURL
                }
            }
            return rewrittenURLs
        }
    }

    private func previewResolvedDataURLs(
        for urlStrings: [String],
        senderBaseURL: URL?,
        timeoutNanoseconds: UInt64,
        accountGeneration: UInt64
    ) async -> [String: PreviewDataURLResolutionResult] {
        guard !urlStrings.isEmpty else { return [:] }

        return await withTaskGroup(
            of: (String, PreviewDataURLResolutionResult).self,
            returning: [String: PreviewDataURLResolutionResult].self
        ) { group in
            for urlString in urlStrings {
                group.addTask { [self, senderBaseURL] in
                    let result = await previewResolvedDataURL(
                        for: urlString,
                        senderBaseURL: senderBaseURL,
                        timeoutNanoseconds: timeoutNanoseconds,
                        accountGeneration: accountGeneration
                    )
                    return (urlString, result)
                }
            }

            var results: [String: PreviewDataURLResolutionResult] = [:]
            for await (urlString, result) in group {
                results[urlString] = result
            }
            return results
        }
    }

    private func previewResolvedDataURL(
        for urlString: String,
        senderBaseURL: URL?,
        timeoutNanoseconds: UInt64,
        accountGeneration: UInt64
    ) async -> PreviewDataURLResolutionResult {
        guard isCurrentAccountGeneration(accountGeneration) else { return .unchanged }
        let cacheKey = cacheKey(for: urlString, senderBaseURL: senderBaseURL)
        if let cached = rewrittenDataURLCache.value(forKey: cacheKey) {
            return .rewritten(cached)
        }
        if unchangedURLCache.contains(cacheKey) {
            return .unchanged
        }

        guard let task = dataURLResolutionTask(
            for: urlString,
            senderBaseURL: senderBaseURL,
            cacheKey: cacheKey,
            accountGeneration: accountGeneration
        ) else {
            return .unchanged
        }

        return await withCheckedContinuation { continuation in
            let gate = SingleFireContinuationGate<PreviewDataURLResolutionResult>(continuation)

            Task {
                switch await task.value {
                case .rewritten(let dataURL):
                    gate.resume(returning: .rewritten(dataURL))
                case .unchanged:
                    gate.resume(returning: .unchanged)
                case .transientFailure:
                    gate.resume(returning: .pending)
                }
            }

            Task {
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                gate.resume(returning: .pending)
            }
        }
    }

    private func eligibleCandidateURLs(
        from matches: [ImageSourceMatch],
        eligibility: CandidateEligibility = .attachmentStyle
    ) -> [String] {
        var candidates: [String] = []
        var seen = Set<String>()

        for match in matches {
            guard let url = URL(string: match.resolvedURL),
                  isEligibleCandidate(url, eligibility: eligibility),
                  seen.insert(match.resolvedURL).inserted else {
                continue
            }

            candidates.append(match.resolvedURL)
            if candidates.count >= Self.maxCandidatesPerDocument {
                break
            }
        }

        return candidates
    }

    private func resolvedDataURL(
        for urlString: String,
        senderBaseURL: URL?,
        timeoutNanoseconds: UInt64? = nil,
        accountGeneration: UInt64
    ) async -> String? {
        guard isCurrentAccountGeneration(accountGeneration) else { return nil }
        let cacheKey = cacheKey(for: urlString, senderBaseURL: senderBaseURL)
        if let cached = rewrittenDataURLCache.value(forKey: cacheKey) {
            return cached
        }
        if unchangedURLCache.contains(cacheKey) {
            return nil
        }

        guard let task = dataURLResolutionTask(
            for: urlString,
            senderBaseURL: senderBaseURL,
            cacheKey: cacheKey,
            accountGeneration: accountGeneration
        ) else {
            return nil
        }

        if let timeoutNanoseconds {
            return await racedResolvedDataURL(
                task: task,
                timeoutNanoseconds: timeoutNanoseconds
            )
        }

        switch await task.value {
        case .rewritten(let dataURL):
            return dataURL
        case .unchanged, .transientFailure:
            return nil
        }
    }

    private func racedResolvedDataURL(
        task: Task<FinalizedDataURLResolutionResult, Never>,
        timeoutNanoseconds: UInt64
    ) async -> String? {
        await withCheckedContinuation { continuation in
            let gate = SingleFireContinuationGate<String?>(continuation)

            Task {
                switch await task.value {
                case .rewritten(let dataURL):
                    gate.resume(returning: dataURL)
                case .unchanged, .transientFailure:
                    gate.resume(returning: nil)
                }
            }

            Task {
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                gate.resume(returning: nil)
            }
        }
    }

    private func dataURLResolutionTask(
        for urlString: String,
        senderBaseURL: URL?,
        cacheKey: String,
        accountGeneration: UInt64
    ) -> Task<FinalizedDataURLResolutionResult, Never>? {
        guard isCurrentAccountGeneration(accountGeneration) else { return nil }
        if let inFlight = inFlightResolutions[cacheKey],
           inFlight.accountGeneration == accountGeneration {
            return inFlight.task
        }

        guard let url = URL(string: urlString) else {
            unchangedURLCache.insert(cacheKey)
            return nil
        }

        let requestExecutor = self.requestExecutor
        let maxInlineBytes = Self.maxInlineBytes
        let task = Task<FinalizedDataURLResolutionResult, Never> {
            let result = await Self.resolveDataURL(
                for: url,
                senderBaseURL: senderBaseURL,
                requestExecutor: requestExecutor,
                maxInlineBytes: maxInlineBytes
            )
            // The shared fetch retires itself once. A caller resuming late must never
            // remove a newer retry that account teardown still needs to cancel and drain.
            return finalizeResolution(result, cacheKey: cacheKey, accountGeneration: accountGeneration)
        }
        inFlightResolutions[cacheKey] = InFlightResolution(
            accountGeneration: accountGeneration,
            task: task
        )
        return task
    }

    private func finalizeResolution(
        _ result: DataURLResolutionResult,
        cacheKey: String,
        accountGeneration: UInt64
    ) -> FinalizedDataURLResolutionResult {
        guard isCurrentAccountGeneration(accountGeneration) else {
            return .transientFailure
        }
        if inFlightResolutions[cacheKey]?.accountGeneration == accountGeneration {
            inFlightResolutions[cacheKey] = nil
        }

        switch result {
        case .rewritten(let dataURL):
            rewrittenDataURLCache.insert(dataURL, forKey: cacheKey, cost: dataURL.utf8.count)
            unchangedURLCache.remove(cacheKey)
            return .rewritten(dataURL)
        case .unchanged:
            unchangedURLCache.insert(cacheKey)
            return .unchanged
        case .transientFailure(let description):
            Log.debug("Attachment-style remote image fallback failed: \(description)", category: .ui)
            return .transientFailure
        }
    }

    func closeAccountWorkAndAwait() async {
        acceptsAccountWork = false
        accountGeneration &+= 1
        let activeTasks = inFlightResolutions.values.map(\.task)
        inFlightResolutions.removeAll()
        rewrittenDataURLCache.removeAll()
        unchangedURLCache.removeAll()
        activeTasks.forEach { $0.cancel() }
        for task in activeTasks {
            _ = await task.value
        }
    }

    func reopenAccountWork() {
        accountGeneration &+= 1
        acceptsAccountWork = true
    }

    private func isCurrentAccountGeneration(_ generation: UInt64) -> Bool {
        acceptsAccountWork && generation == accountGeneration
    }

    private func resolvedAccountGeneration(
        _ expected: HTMLRemoteImageAccountGeneration?
    ) -> UInt64? {
        guard acceptsAccountWork else { return nil }
        if let expected {
            guard expected.value == accountGeneration else { return nil }
            return expected.value
        }
        return accountGeneration
    }

    private static func resolveDataURL(
        for url: URL,
        senderBaseURL: URL?,
        requestExecutor: @escaping RequestExecutor,
        maxInlineBytes: Int
    ) async -> DataURLResolutionResult {
        do {
            let headResponse = try await execute(
                request(for: url, method: "HEAD", senderBaseURL: senderBaseURL),
                requestExecutor: requestExecutor
            )
            guard shouldInlineImage(from: headResponse.response, originalURL: url) else {
                return .unchanged
            }

            if let contentLength = contentLength(from: headResponse.response),
               contentLength > Int64(maxInlineBytes) {
                return .unchanged
            }

            let getResponse = try await execute(
                request(for: url, method: "GET", senderBaseURL: senderBaseURL),
                requestExecutor: requestExecutor
            )
            // The decode stays in this task, which `closeAccountWorkAndAwait` cancels and
            // awaits, and is not started for a resolution that was cancelled meanwhile.
            try Task.checkCancellation()
            guard let dataURL = makeDataURL(
                from: getResponse.data,
                response: getResponse.response,
                maxInlineBytes: maxInlineBytes
            ) else {
                return .unchanged
            }

            return .rewritten(dataURL)
        } catch is SSRFGuardingURLSession.ResponseTooLarge {
            // An answer about the image, not a failure of the fetch: asking again brings
            // the same body, so it is remembered as unchanged and the page keeps its URL.
            return .unchanged
        } catch is CancellationError {
            return .transientFailure("cancelled for \(Log.redact(url: url))")
        } catch {
            if RemoteImageFailurePolicy.isDefinitive(error) { return .unchanged }
            return .transientFailure("\(Log.redact(url: url)): \(Log.redact(error: error))")
        }
    }

    private static func execute(
        _ request: URLRequest,
        requestExecutor: @escaping RequestExecutor
    ) async throws -> (data: Data, response: HTTPURLResponse) {
        let (data, response) = try await requestExecutor(request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw RemoteImageFetchError.invalidStatusCode(-1)
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            throw RemoteImageFetchError.invalidStatusCode(httpResponse.statusCode)
        }

        return (data, httpResponse)
    }

    private static func request(for url: URL, method: String, senderBaseURL: URL?) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 10.0
        request.setValue(Self.mobileUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("image/png,image/jpeg,image/gif,image/bmp,image/*;q=0.8,*/*;q=0.5", forHTTPHeaderField: "Accept")

        if let senderBaseURL {
            request.setValue(senderBaseURL.absoluteString, forHTTPHeaderField: "Referer")
        }

        if #available(iOS 14.5, *) {
            request.assumesHTTP3Capable = false
        }

        return request
    }

    private static func shouldInlineImage(from response: HTTPURLResponse, originalURL: URL) -> Bool {
        guard let mimeType = response.mimeType?.lowercased(),
              Self.rewritableSourceImageMimeTypes.contains(mimeType) else {
            return false
        }

        let disposition = headerValue("Content-Disposition", from: response)?.lowercased() ?? ""
        if disposition.contains("attachment") {
            return true
        }

        return isRiskyModernImageURL(originalURL) || mimeType == "image/avif" || mimeType == "image/webp"
    }

    /// The image as a PNG or JPEG data URL of at most `maxInlineBytes`, or nil.
    ///
    /// Decoded through `ImageDownsampler`, never `PlatformImage(data:)`: the bytes are a
    /// sender's, and re-encoding an image decodes all of it. An image past the source-pixel
    /// budget is refused undecoded, and one past `maxInlinePixelDimension` is re-encoded at
    /// that size. Internal for `HTMLRemoteImageAttachmentFallbackTests`.
    static func makeDataURL(from data: Data, response: HTTPURLResponse, maxInlineBytes: Int) -> String? {
        guard !data.isEmpty,
              data.count <= maxInlineBytes,
              let mimeType = response.mimeType?.lowercased(),
              Self.rewritableSourceImageMimeTypes.contains(mimeType),
              let image = ImageDownsampler.decode(
                  data: data,
                  maxPixelDimension: maxInlinePixelDimension
              ) else {
            return nil
        }

        if let pngData = image.pngData(), pngData.count <= maxInlineBytes {
            return "data:image/png;base64,\(pngData.base64EncodedString())"
        }

        if let jpegData = image.jpegData(compressionQuality: 0.92), jpegData.count <= maxInlineBytes {
            return "data:image/jpeg;base64,\(jpegData.base64EncodedString())"
        }

        return nil
    }

    private static func contentLength(from response: HTTPURLResponse) -> Int64? {
        if response.expectedContentLength > 0 {
            return response.expectedContentLength
        }

        guard let rawValue = headerValue("Content-Length", from: response),
              let value = Int64(rawValue),
              value > 0 else {
            return nil
        }

        return value
    }

    private static func headerValue(_ name: String, from response: HTTPURLResponse) -> String? {
        for (key, value) in response.allHeaderFields {
            if String(describing: key).caseInsensitiveCompare(name) == .orderedSame {
                return String(describing: value)
            }
        }
        return nil
    }

    private func cacheKey(for urlString: String, senderBaseURL: URL?) -> String {
        let referer = senderBaseURL?.absoluteString ?? "-"
        return "\(referer)|\(urlString)"
    }

    private func isEligibleCandidate(_ url: URL, eligibility: CandidateEligibility) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return false
        }

        // SSRF guard: never fetch URLs from email HTML that target private,
        // loopback, link-local, or reserved addresses. Pairs with the
        // redirect-blocking delegate in SSRFGuardingURLSession so an attacker
        // can't bypass via public-looking host → 302 → internal IP.
        if PrivateNetworkAddressDetector.isPrivateOrReserved(url) {
            return false
        }

        if Self.isRiskyModernImageURL(url) {
            return true
        }

        guard eligibility == .attachmentStyle else {
            return false
        }

        let path = url.path.lowercased()
        let pathExtension = url.pathExtension.lowercased()

        if host.hasSuffix("file.force.com") || path.contains("/file-asset-public/") {
            return true
        }

        if pathExtension.isEmpty {
            return true
        }

        return Self.dynamicNonImageExtensions.contains(pathExtension)
    }

    private static func isRiskyModernImageURL(_ url: URL) -> Bool {
        let pathExtension = url.pathExtension.lowercased()
        if pathExtension == "avif" || pathExtension == "webp" {
            return true
        }

        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let queryItems = components.queryItems else {
            return false
        }

        for item in queryItems {
            guard let value = item.value?.lowercased() else { continue }

            switch item.name.lowercased() {
            case "format":
                if value == "auto" || value == "avif" || value == "webp" {
                    return true
                }
            case "fm":
                if value == "avif" || value == "webp" {
                    return true
                }
            default:
                continue
            }
        }

        return false
    }

    private static func isHighConfidenceAttachmentImageURL(_ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        let path = url.path.lowercased()
        return host.hasSuffix("file.force.com") || path.contains("/file-asset-public/")
    }

    private static func imageSourceMatches(in html: String) -> [ImageSourceMatch] {
        let range = NSRange(html.startIndex..., in: html)
        return imageSourceRegex.matches(in: html, range: range).compactMap { match in
            guard let urlRange = Range(match.range(at: 2), in: html) else {
                return nil
            }

            let resolvedURL = HTMLEntityDecoder.decode(String(html[urlRange]))
            return ImageSourceMatch(
                resolvedURL: resolvedURL,
                range: match.range(at: 2)
            )
        }
    }

    private static func rewritingHTML(
        _ html: String,
        matches: [ImageSourceMatch],
        replacements: [String: String]
    ) -> String {
        var result = html
        for match in matches.reversed() {
            guard let replacement = replacements[match.resolvedURL],
                  let range = Range(match.range, in: result) else {
                continue
            }

            result.replaceSubrange(range, with: replacement)
        }

        return result
    }
}
