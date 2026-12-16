import Foundation
#if canImport(UIKit)
import UIKit
#endif
import WebKit

struct EmailPreviewSnapshotRequest {
    let html: String
    let cacheKey: String
    let containerWidth: CGFloat
    let isDarkMode: Bool
    let senderEmail: String?
    let message: Message?
    /// The pipeline's values of `html` (`HTMLPreviewDerivedValues`); nil works them out here, on
    /// the main actor, as before.
    var derivedValues: HTMLPreviewDerivedValues? = nil
}

struct EmailPreviewSnapshotResult {
    let image: PlatformImage
    let displayHeight: CGFloat
    let pixelScale: CGFloat
    let cacheKey: String
    /// Every image in the capture loaded or could not load at any later render (blocked on
    /// purpose, or not http(s)), and every `cid:` image in the capture was supplied or will never
    /// be (`HTMLPreviewSnapshotImageOutcome`). An incomplete
    /// snapshot is shown like any other and is never a failure, which would swap the card for a
    /// live web view; it is only not kept on disk (`EmailPreviewSnapshotCache.store`), so a later
    /// view, after images can load, renders it again (architecture review 2026-11,
    /// `web-content-rendering#3`).
    let isComplete: Bool
}

struct EmailPreviewSnapshotRenderAccountGeneration: Equatable, Sendable {
    fileprivate let value: UInt64
}

enum EmailPreviewSnapshotRenderError: Error {
    case invalidWidth
    case navigationFailed(Error)
    case timeout
    case snapshotUnavailable
    /// The private-network rule list was still compiling when the render's bounded wait for it
    /// ended, so no session was built (`EmailWebContentNetworkRules`).
    case networkRulesPending
}

enum EmailPreviewSnapshotAppearance {
    /// Snapshot previews follow the preview policy, not the original-email policy:
    /// render against the appearance of the page the HTML was wrapped with
    /// (`HTMLPreviewPayload.isDarkMode`) so cached images match chat UI.
    static func userInterfaceStyle(isDarkMode: Bool) -> PlatformInterfaceStyle {
        isDarkMode ? .dark : .light
    }

    /// Snapshot previews use the same wrapper theme as live preview WebViews.
    static func theme(isDarkMode: Bool) -> HTMLDisplayWrapper.Theme {
        HTMLDisplayWrapper.theme(isDarkMode: isDarkMode, displayPurpose: .preview)
    }
}

@MainActor
protocol EmailPreviewSnapshotRendering: AnyObject {
    func render(request: EmailPreviewSnapshotRequest) async throws -> EmailPreviewSnapshotResult

    func render(
        request: EmailPreviewSnapshotRequest,
        expectedAccountGeneration: EmailPreviewSnapshotRenderAccountGeneration?
    ) async throws -> EmailPreviewSnapshotResult

    func captureAccountGeneration() -> EmailPreviewSnapshotRenderAccountGeneration?
    func isAccountGenerationCurrent(_ generation: EmailPreviewSnapshotRenderAccountGeneration) -> Bool
}

extension EmailPreviewSnapshotRendering {
    func render(
        request: EmailPreviewSnapshotRequest,
        expectedAccountGeneration: EmailPreviewSnapshotRenderAccountGeneration?
    ) async throws -> EmailPreviewSnapshotResult {
        guard expectedAccountGeneration == nil else {
            throw CancellationError()
        }
        return try await render(request: request)
    }

    func captureAccountGeneration() -> EmailPreviewSnapshotRenderAccountGeneration? {
        nil
    }

    func isAccountGenerationCurrent(_ generation: EmailPreviewSnapshotRenderAccountGeneration) -> Bool {
        false
    }
}

@MainActor
protocol EmailPreviewSnapshotRenderScheduling: AnyObject {
    func render(
        request: EmailPreviewSnapshotRequest,
        operation: @escaping @MainActor () async throws -> EmailPreviewSnapshotResult
    ) async throws -> EmailPreviewSnapshotResult

    func render(
        request: EmailPreviewSnapshotRequest,
        expectedAccountGeneration: EmailPreviewSnapshotRenderAccountGeneration?,
        operation: @escaping @MainActor () async throws -> EmailPreviewSnapshotResult
    ) async throws -> EmailPreviewSnapshotResult

    func captureAccountGeneration() -> EmailPreviewSnapshotRenderAccountGeneration?
    func isAccountGenerationCurrent(_ generation: EmailPreviewSnapshotRenderAccountGeneration) -> Bool
    func closeAccountWorkAndAwait() async
    func reopenAccountWork()
}

@MainActor
final class EmailPreviewSnapshotRenderScheduler: EmailPreviewSnapshotRenderScheduling {
    static let shared = EmailPreviewSnapshotRenderScheduler(maxConcurrentRenders: 2)

    private final class ScheduledRender {
        let id = UUID()
        let request: EmailPreviewSnapshotRequest
        let accountGeneration: EmailPreviewSnapshotRenderAccountGeneration
        let operation: @MainActor () async throws -> EmailPreviewSnapshotResult
        var continuations: [UUID: CheckedContinuation<EmailPreviewSnapshotResult, Error>] = [:]
        var isRunning = false
        var task: Task<Void, Never>?

        init(
            request: EmailPreviewSnapshotRequest,
            accountGeneration: EmailPreviewSnapshotRenderAccountGeneration,
            operation: @escaping @MainActor () async throws -> EmailPreviewSnapshotResult
        ) {
            self.request = request
            self.accountGeneration = accountGeneration
            self.operation = operation
        }
    }

    private let maxConcurrentRenders: Int
    private var runningCount = 0
    private var queue: [ScheduledRender] = []
    private var inFlightByCacheKey: [String: ScheduledRender] = [:]
    private var allWorkByID: [UUID: ScheduledRender] = [:]
    private var pendingWaiterIDs: Set<UUID> = []
    private var cancelledPendingWaiterIDs: Set<UUID> = []
    private var acceptsAccountWork = true
    private var accountGeneration: UInt64 = 0

    init(maxConcurrentRenders: Int) {
        self.maxConcurrentRenders = max(1, maxConcurrentRenders)
    }

    func render(
        request: EmailPreviewSnapshotRequest,
        operation: @escaping @MainActor () async throws -> EmailPreviewSnapshotResult
    ) async throws -> EmailPreviewSnapshotResult {
        guard let generation = captureAccountGeneration() else {
            throw CancellationError()
        }
        return try await render(
            request: request,
            expectedAccountGeneration: generation,
            operation: operation
        )
    }

    func render(
        request: EmailPreviewSnapshotRequest,
        expectedAccountGeneration: EmailPreviewSnapshotRenderAccountGeneration?,
        operation: @escaping @MainActor () async throws -> EmailPreviewSnapshotResult
    ) async throws -> EmailPreviewSnapshotResult {
        try Task.checkCancellation()
        guard let generation = expectedAccountGeneration ?? captureAccountGeneration(),
              isAccountGenerationCurrent(generation) else {
            throw CancellationError()
        }

        let waiterID = UUID()
        let cacheKey = request.cacheKey
        pendingWaiterIDs.insert(waiterID)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                enqueue(
                    request: request,
                    accountGeneration: generation,
                    operation: operation,
                    waiterID: waiterID,
                    continuation: continuation
                )
            }
        } onCancel: {
            Task { @MainActor [weak self, cacheKey] in
                self?.cancelWaiter(id: waiterID, cacheKey: cacheKey)
            }
        }
    }

    private func enqueue(
        request: EmailPreviewSnapshotRequest,
        accountGeneration: EmailPreviewSnapshotRenderAccountGeneration,
        operation: @escaping @MainActor () async throws -> EmailPreviewSnapshotResult,
        waiterID: UUID,
        continuation: CheckedContinuation<EmailPreviewSnapshotResult, Error>
    ) {
        pendingWaiterIDs.remove(waiterID)

        let wasCancelledBeforeEnqueue = cancelledPendingWaiterIDs.remove(waiterID) != nil
        guard !Task.isCancelled,
              !wasCancelledBeforeEnqueue,
              isAccountGenerationCurrent(accountGeneration) else {
            continuation.resume(throwing: CancellationError())
            return
        }

        if let existing = inFlightByCacheKey[request.cacheKey] {
            guard existing.accountGeneration == accountGeneration else {
                continuation.resume(throwing: CancellationError())
                return
            }
            existing.continuations[waiterID] = continuation
            return
        }

        let work = ScheduledRender(
            request: request,
            accountGeneration: accountGeneration,
            operation: operation
        )
        work.continuations[waiterID] = continuation
        inFlightByCacheKey[request.cacheKey] = work
        allWorkByID[work.id] = work
        queue.append(work)
        startAvailableWork()
    }

    private func startAvailableWork() {
        while acceptsAccountWork, runningCount < maxConcurrentRenders, !queue.isEmpty {
            let work = queue.removeFirst()
            guard !work.continuations.isEmpty,
                  isAccountGenerationCurrent(work.accountGeneration) else {
                cancelContinuations(for: work)
                removeInFlightReference(for: work)
                allWorkByID.removeValue(forKey: work.id)
                continue
            }

            work.isRunning = true
            runningCount += 1
            work.task = Task { @MainActor [weak self, work] in
                let result: Result<EmailPreviewSnapshotResult, Error>
                do {
                    try Task.checkCancellation()
                    let value = try await work.operation()
                    try Task.checkCancellation()
                    result = .success(value)
                } catch {
                    result = .failure(error)
                }

                self?.finish(work, result: result)
            }
        }
    }

    private func cancelWaiter(id waiterID: UUID, cacheKey: String) {
        if pendingWaiterIDs.remove(waiterID) != nil {
            cancelledPendingWaiterIDs.insert(waiterID)
            return
        }

        guard let work = inFlightByCacheKey[cacheKey],
              let continuation = work.continuations.removeValue(forKey: waiterID) else {
            return
        }

        continuation.resume(throwing: CancellationError())

        guard work.continuations.isEmpty else {
            return
        }

        if work.isRunning {
            removeInFlightReference(for: work)
            work.task?.cancel()
        } else {
            queue.removeAll { $0.id == work.id }
            removeInFlightReference(for: work)
            allWorkByID.removeValue(forKey: work.id)
        }
    }

    private func finish(
        _ work: ScheduledRender,
        result: Result<EmailPreviewSnapshotResult, Error>
    ) {
        guard work.isRunning else {
            return
        }

        work.isRunning = false
        runningCount = max(0, runningCount - 1)
        removeInFlightReference(for: work)
        allWorkByID.removeValue(forKey: work.id)

        let continuations = Array(work.continuations.values)
        work.continuations.removeAll()
        for continuation in continuations {
            continuation.resume(with: result)
        }

        startAvailableWork()
    }

    func captureAccountGeneration() -> EmailPreviewSnapshotRenderAccountGeneration? {
        guard acceptsAccountWork else { return nil }
        return EmailPreviewSnapshotRenderAccountGeneration(value: accountGeneration)
    }

    func isAccountGenerationCurrent(_ generation: EmailPreviewSnapshotRenderAccountGeneration) -> Bool {
        acceptsAccountWork && generation.value == accountGeneration
    }

    func closeAccountWorkAndAwait() async {
        acceptsAccountWork = false
        accountGeneration &+= 1

        let work = Array(allWorkByID.values)
        queue.removeAll()
        inFlightByCacheKey.removeAll()
        pendingWaiterIDs.removeAll()
        cancelledPendingWaiterIDs.removeAll()
        for item in work {
            cancelContinuations(for: item)
            item.task?.cancel()
            if !item.isRunning {
                allWorkByID.removeValue(forKey: item.id)
            }
        }
        for task in work.compactMap(\.task) {
            await task.value
        }
        allWorkByID.removeAll()
        runningCount = 0
    }

    func reopenAccountWork() {
        // A leaked render keeps snapshot rendering closed until relaunch. That
        // degrades previews rather than crossing the account boundary, so the
        // refusal stays non-fatal — but it must not be invisible.
        guard allWorkByID.isEmpty, runningCount == 0 else {
            Log.error(
                "Refusing to reopen preview snapshot rendering while closed-account renders remain",
                category: .ui
            )
            return
        }
        accountGeneration &+= 1
        acceptsAccountWork = true
    }

    private func cancelContinuations(for work: ScheduledRender) {
        let continuations = Array(work.continuations.values)
        work.continuations.removeAll()
        for continuation in continuations {
            continuation.resume(throwing: CancellationError())
        }
    }

    private func removeInFlightReference(for work: ScheduledRender) {
        let cacheKey = work.request.cacheKey
        if inFlightByCacheKey[cacheKey]?.id == work.id {
            inFlightByCacheKey.removeValue(forKey: cacheKey)
        }
    }
}

@MainActor
final class EmailPreviewSnapshotRenderer: EmailPreviewSnapshotRendering {
    static let shared = EmailPreviewSnapshotRenderer()

    private let scheduler: any EmailPreviewSnapshotRenderScheduling
    private let pool: EmailPreviewSnapshotWebViewPool
    private let networkRules: EmailWebContentNetworkRules
    /// How long a render waits for the private-network rule list before it gives up with
    /// `networkRulesPending`. The list compiles in milliseconds at launch; this bounds a render's
    /// wait, which the scheduler's close awaits, should a compile not answer.
    private let networkRulesWaitNanoseconds: UInt64

    init(
        scheduler: (any EmailPreviewSnapshotRenderScheduling)? = nil,
        pool: EmailPreviewSnapshotWebViewPool? = nil,
        networkRules: EmailWebContentNetworkRules? = nil,
        networkRulesWaitNanoseconds: UInt64 = 5_000_000_000
    ) {
        self.scheduler = scheduler ?? EmailPreviewSnapshotRenderScheduler.shared
        self.pool = pool ?? EmailPreviewSnapshotWebViewPool()
        self.networkRules = networkRules ?? .shared
        self.networkRulesWaitNanoseconds = networkRulesWaitNanoseconds
    }

    func render(request: EmailPreviewSnapshotRequest) async throws -> EmailPreviewSnapshotResult {
        guard let generation = captureAccountGeneration() else {
            throw CancellationError()
        }
        return try await render(request: request, expectedAccountGeneration: generation)
    }

    func render(
        request: EmailPreviewSnapshotRequest,
        expectedAccountGeneration: EmailPreviewSnapshotRenderAccountGeneration?
    ) async throws -> EmailPreviewSnapshotResult {
        try Task.checkCancellation()
        let networkRules = networkRules
        let pool = pool
        let networkRulesWaitNanoseconds = networkRulesWaitNanoseconds
        return try await scheduler.render(
            request: request,
            expectedAccountGeneration: expectedAccountGeneration
        ) {
            try Task.checkCancellation()
            // Bounded and cancellation-aware: the scheduler's account-transition close cancels
            // and awaits this operation, and must not wait on WebKit's compile.
            guard await networkRules.waitUntilLoadingPermitted(
                timeoutNanoseconds: networkRulesWaitNanoseconds
            ) else {
                try Task.checkCancellation()
                throw EmailPreviewSnapshotRenderError.networkRulesPending
            }
            try Task.checkCancellation()
            let source = request.html
            let markedHTML = await Task.detached(priority: .userInitiated) {
                EmailPreviewSnapshotLazyImageMarker.mark(source)
            }.value
            try Task.checkCancellation()
            // The rule provider can begin a retry while the HTML copy is built off-actor.
            guard await networkRules.waitUntilLoadingPermitted(timeoutNanoseconds: networkRulesWaitNanoseconds) else {
                try Task.checkCancellation()
                throw EmailPreviewSnapshotRenderError.networkRulesPending
            }
            try Task.checkCancellation()
            let session = try EmailPreviewSnapshotRenderSession(
                request: request,
                networkRules: networkRules,
                snapshotHTML: markedHTML,
                pool: pool
            )
            return try await withTaskCancellationHandler {
                try await session.render()
            } onCancel: {
                Task { @MainActor in
                    session.cancel()
                }
            }
        }
    }

    func captureAccountGeneration() -> EmailPreviewSnapshotRenderAccountGeneration? {
        scheduler.captureAccountGeneration()
    }

    func isAccountGenerationCurrent(_ generation: EmailPreviewSnapshotRenderAccountGeneration) -> Bool {
        scheduler.isAccountGenerationCurrent(generation)
    }

    func closeAccountWorkAndAwait() async {
        await scheduler.closeAccountWorkAndAwait()
        pool.removeAll()
    }

    func releaseIdleWebViews() {
        pool.removeAll()
    }

    func reopenAccountWork() {
        scheduler.reopenAccountWork()
    }
}

/// Internal, not private, only so a test can end a render with a WebContent termination.
enum EmailPreviewSnapshotSettlePolicy {
    /// The clamp makes another reading moot, but its wait is the only window for a sender's
    /// lazy image; a pending zero-height image is invisible to the outcome probe.
    static func needsSecondReading(firstHeight: CGFloat, hasWorkInFlight: Bool) -> Bool {
        firstHeight < HTMLPreviewSizing.maximumPreviewHeight || hasWorkInFlight
    }

    static let pendingVisibleImagesScript = HTMLPreviewSnapshotPendingImageScript.script(
        captureWidth: "window.innerWidth", captureHeight: "window.innerHeight"
    )

    static let workInFlightScript = workInFlightScript(pendingImages: pendingVisibleImagesScript)

    static func workInFlightScript(pendingImages: String) -> String {
        "(\(pendingImages)) || document.getAnimations().some(animation => animation.playState === 'running')"
    }
}

@MainActor
final class EmailPreviewSnapshotRenderSession: NSObject, WKNavigationDelegate {
    private let request: EmailPreviewSnapshotRequest
    /// Never in a window, so no input can reach it; `makeNonInteractive()` keeps it display-only
    /// anyway, as every non-interactive web view in the app is.
    private let webView: LayoutAwareWKWebView
    private let cidHandler: CIDSchemeHandler
    private let pool: EmailPreviewSnapshotWebViewPool
    private let poolEntry: EmailPreviewSnapshotWebViewPool.Entry
    private var navigation: WKNavigation?
    private var processTerminated = false
    private var startInterval: AppSignposts.Interval?
    private var continuation: CheckedContinuation<EmailPreviewSnapshotResult, Error>?
    private var timeoutTask: Task<Void, Never>?
    private var settleTask: Task<Void, Never>?
    private var didComplete = false
    private let scale: CGFloat
    private let settleSleep: (UInt64) async throws -> Void
    private let snapshotHTML: String

    var scaleForTesting: CGFloat {
        scale
    }

    init(
        request: EmailPreviewSnapshotRequest,
        networkRules: EmailWebContentNetworkRules? = nil,
        snapshotHTML: String? = nil,
        pool: EmailPreviewSnapshotWebViewPool? = nil,
        cidHandlerOverride: CIDSchemeHandler? = nil,
        settleSleep: @escaping (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }
    ) throws {
        guard request.containerWidth > 1 else {
            throw EmailPreviewSnapshotRenderError.invalidWidth
        }

        let interval = AppSignposts.begin("EmailPreviewSnapshotRenderStart")
        self.request = request
        self.settleSleep = settleSleep
        self.snapshotHTML = snapshotHTML ?? request.html
        // The width estimate is three regex passes over the whole HTML; the pipeline made it off
        // the main actor where it built the payload.
        let estimatedLayoutWidth = request.derivedValues.map(\.estimatedLayoutWidth)
            ?? HTMLPreviewScaleCalculator.estimatedLayoutWidth(from: request.html)
        self.scale = HTMLPreviewScaleCalculator.previewScale(
            defaultScale: 0.5,
            containerWidth: request.containerWidth,
            estimatedLayoutWidth: estimatedLayoutWidth
        )

        let pool = pool ?? EmailPreviewSnapshotWebViewPool()
        let entry: EmailPreviewSnapshotWebViewPool.Entry
        do {
            entry = try pool.checkout(
                networkRules: networkRules ?? .shared,
                frame: CGRect(x: 0, y: 0, width: request.containerWidth,
                              height: HTMLPreviewSizing.maximumPreviewHeight)
            )
        } catch {
            AppSignposts.end(interval)
            throw error
        }
        self.startInterval = interval
        self.pool = pool
        self.poolEntry = entry
        self.webView = entry.webView
        let cidHandler = cidHandlerOverride ?? CIDSchemeHandler(message: request.message)
        self.cidHandler = cidHandler
        entry.forwarder.setHandler(cidHandler)

        super.init()

        webView.navigationDelegate = self
        applyBackgroundAppearance()
    }

    deinit {
        if let startInterval { AppSignposts.end(startInterval) }
    }

    func render() async throws -> EmailPreviewSnapshotResult {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<EmailPreviewSnapshotResult, Error>) in
            guard !didComplete else {
                continuation.resume(throwing: CancellationError())
                return
            }

            self.continuation = continuation
            startTimeout()

            let htmlToLoad = HTMLPreviewScalingWrapper.wrap(snapshotHTML, scale: scale)
            let baseURL = EmailSenderBaseURLResolver.documentBaseURL(
                from: request.message?.senderEmail ?? request.senderEmail,
                html: htmlToLoad
            ) ?? URL(string: "about:blank")

            navigation = webView.loadHTMLString(htmlToLoad, baseURL: baseURL)
            endStartInterval()
        }
    }

    func cancel() {
        finish(.failure(CancellationError()))
    }

    private func startTimeout() {
        timeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 5_000_000_000)
            } catch {
                return
            }
            self?.finish(.failure(EmailPreviewSnapshotRenderError.timeout))
        }
    }

    private func applyBackgroundAppearance() {
        // The traits of the page the HTML was wrapped with (`HTMLPreviewPage.isDark`), not the
        // app's: an email that sets colors is on a light page in a dark app.
        webView.applyInterfaceStyle(EmailPreviewSnapshotAppearance.userInterfaceStyle(
            isDarkMode: request.isDarkMode
        ))
        let theme = EmailPreviewSnapshotAppearance.theme(isDarkMode: request.isDarkMode)
        let color = PlatformColor(hex: theme.backgroundColorHex) ?? .systemBackground
        webView.applyNativeBackgroundColor(color)
        #if canImport(UIKit)
        // That made the view see-through, and the native color behind it is in no snapshot: a page
        // left with no background of its own (`HTMLDisplayWrapper.rootBackgroundCSS`) was captured
        // as clear, and the card drew its dark text over the dark card.
        webView.isOpaque = true
        #endif
    }

    private func finish(_ result: Result<EmailPreviewSnapshotResult, Error>) {
        guard !didComplete else {
            return
        }

        didComplete = true
        endStartInterval()
        timeoutTask?.cancel()
        settleTask?.cancel()
        settleTask = nil
        webView.stopLoading()
        webView.navigationDelegate = nil
        cidHandler.message = nil
        poolEntry.forwarder.setHandler(nil)
        webView.loadHTMLString("", baseURL: URL(string: "about:blank"))
        pool.checkin(poolEntry, discard: processTerminated)
        continuation?.resume(with: result)
        continuation = nil
    }

    private func endStartInterval() {
        if let startInterval {
            AppSignposts.end(startInterval)
            self.startInterval = nil
        }
    }

    private func finishAfterLoadSettles() async {
        do {
            while await hasPendingVisibleImages() {
                try await settleSleep(100_000_000)
                try Task.checkCancellation()
                guard !didComplete else { return }
            }
            try await settleSleep(250_000_000)
            try Task.checkCancellation()
            guard !didComplete else { return }

            let firstHeight = try await measureRenderedHeight()
            let hasWorkInFlight = firstHeight >= HTMLPreviewSizing.maximumPreviewHeight
                ? await hasSettleWorkInFlight() : true
            let secondHeight: CGFloat
            if EmailPreviewSnapshotSettlePolicy.needsSecondReading(
                firstHeight: firstHeight, hasWorkInFlight: hasWorkInFlight
            ) {
                try await settleSleep(750_000_000)
                try Task.checkCancellation()
                guard !didComplete else { return }
                secondHeight = try await measureRenderedHeight()
            } else {
                try Task.checkCancellation()
                guard !didComplete else { return }
                secondHeight = firstHeight
            }
            guard !didComplete else { return }

            let measuredHeight = max(
                HTMLPreviewSizing.defaultPreviewHeight,
                max(firstHeight, secondHeight)
            )
            let displayHeight = HTMLPreviewSizing.clampedHeight(measuredHeight)

            webView.frame = CGRect(
                x: 0,
                y: 0,
                width: request.containerWidth,
                height: displayHeight
            )
            webView.layoutIfNeeded()
            guard !didComplete else { return }

            // No wait for images: `didFinish` already waited for the ones the page loads eagerly,
            // and a longer wait would only delay a card whose images will not come.
            let imageOutcome = await readImageOutcome(displayHeight: displayHeight)
            guard !didComplete else { return }

            let image = try await snapshot(displayHeight: displayHeight)
            guard !didComplete else { return }

            guard image.size.width > 0, image.size.height > 0 else {
                finish(.failure(EmailPreviewSnapshotRenderError.snapshotUnavailable))
                return
            }

            finish(
                .success(
                    EmailPreviewSnapshotResult(
                        image: image,
                        displayHeight: displayHeight,
                        pixelScale: image.scale,
                        cacheKey: request.cacheKey,
                        isComplete: imageOutcome?.isComplete(
                            unavailableContentIDs: cidHandler.unavailableContentIDs
                        ) ?? false
                    )
                )
            )
        } catch {
            finish(.failure(error))
        }
    }

    private var capturePendingImagesScript: String {
        HTMLPreviewSnapshotPendingImageScript.script(
            captureWidth: String(Int(request.containerWidth.rounded())),
            captureHeight: String(Int(HTMLPreviewSizing.maximumPreviewHeight))
        )
    }

    private func hasPendingVisibleImages() async -> Bool {
        await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(capturePendingImagesScript) { result, error in
                continuation.resume(returning: error == nil ? (result as? Bool ?? true) : true)
            }
        }
    }

    private func hasSettleWorkInFlight() async -> Bool {
        await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(EmailPreviewSnapshotSettlePolicy.workInFlightScript(pendingImages: capturePendingImagesScript)) { result, error in
                continuation.resume(returning: error == nil ? (result as? Bool ?? true) : true)
            }
        }
    }

    /// The images in the capture; nil when the probe fails, which reads as incomplete, so a render
    /// whose outcome cannot be read is not stored.
    private func readImageOutcome(displayHeight: CGFloat) async -> HTMLPreviewSnapshotImageOutcome? {
        let script = HTMLPreviewSnapshotImageOutcomeScript.script(
            captureWidth: request.containerWidth,
            captureHeight: displayHeight
        )
        return await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(script) { result, error in
                guard error == nil else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: HTMLPreviewSnapshotImageOutcome(scriptResult: result))
            }
        }
    }

    private func measureRenderedHeight() async throws -> CGFloat {
        let script = HTMLPreviewSnapshotHeightMeasurementScript.script(scale: scale)
        return try await withCheckedThrowingContinuation { continuation in
            webView.evaluateJavaScript(script) { result, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }

                let height = CGFloat((result as? NSNumber)?.doubleValue ?? 0)
                continuation.resume(returning: height)
            }
        }
    }

    private func snapshot(displayHeight: CGFloat) async throws -> PlatformImage {
        try await withCheckedThrowingContinuation { continuation in
            let configuration = WKSnapshotConfiguration()
            configuration.rect = CGRect(
                x: 0,
                y: 0,
                width: request.containerWidth,
                height: displayHeight
            )

            webView.takeSnapshot(with: configuration) { image, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }

                guard let image else {
                    continuation.resume(throwing: EmailPreviewSnapshotRenderError.snapshotUnavailable)
                    return
                }

                continuation.resume(returning: image)
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard navigation === self.navigation else { return }
        settleTask?.cancel()
        settleTask = Task { [weak self] in
            await self?.finishAfterLoadSettles()
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard navigation === self.navigation else { return }
        finish(.failure(EmailPreviewSnapshotRenderError.navigationFailed(error)))
    }

    /// The render's WebContent process died, so nothing it could snapshot remains: the render
    /// fails at once rather than at its 5 s timeout, and the preview's retry takes it from there.
    /// Implementing this also stops WebKit's own reload of the dead view, which for a load still in
    /// progress fetched its base URL, the sender's site, from the network (measured on the iOS 27.0
    /// simulator; see `FullEmailReaderWebView.Coordinator`).
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        processTerminated = true
        finish(.failure(EmailPreviewSnapshotRenderError.navigationFailed(WKError(.webContentProcessTerminated))))
    }

    var isAwaitingRenderForTesting: Bool {
        continuation != nil
    }

    var navigationForTesting: WKNavigation? { navigation }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard navigation === self.navigation else { return }
        finish(.failure(EmailPreviewSnapshotRenderError.navigationFailed(error)))
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        let allows = EmailPreviewNavigationPolicy.allows(
            navigationType: navigationAction.navigationType,
            url: navigationAction.request.url
        )
        decisionHandler(allows ? .allow : .cancel)
    }
}
