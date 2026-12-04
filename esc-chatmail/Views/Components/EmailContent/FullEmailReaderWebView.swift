import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
import WebKit
import CoreData

/// Dedicated WebView for displaying full original-email HTML.
///
/// Full original emails force the light rendering policy and keep interactive navigation, CID
/// attachment reloads, and guarded pre-rendered WebView adoption isolated from preview WebViews.
struct FullEmailReaderWebView: WebViewRepresentable {
    let htmlContent: String
    let sourceSignature: String?
    var readerWidth: CGFloat = 0
    let message: Message?
    var webViewAdoptionProvider: (any FullEmailWebViewAdopting)? = nil
    var suppressesLinkActivation = false
    /// Invoked after the live WebView confirms a render pass, so the reader can drop its placeholder.
    var onLoadFinished: (() -> Void)?
    var imageRepairCandidates: [String] = []
    var repairBrokenImages: (([String]) async -> ReaderImageRepairResult)? = nil
    /// Invoked when a live navigation fails after starting, so a previously removed placeholder can
    /// be restored instead of leaving a blank WebView exposed.
    var onLoadFailed: (() -> Void)? = nil
    var onAdoptedPrerendered: (() -> Void)?

    func makeWebView(context: Context) -> WKWebView {
        if let message,
           EmailReaderRenderingConfiguration.enablesOffscreenWebViewAdoption,
           let checkout = webViewAdoptionProvider?.checkout(
               messageId: message.id,
               sourceSignature: sourceSignature,
               wrappedHTML: htmlContent,
               message: message,
               width: readerWidth
           ) {
            return adoptPrerendered(checkout, context: context)
        }

        let cidHandler = CIDSchemeHandler(message: message)
        context.coordinator.cidHandler = cidHandler
        let configuration = FullInteractiveEmailWebView.makeConfiguration(cidHandler: cidHandler)
        let webView = LayoutAwareWKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.onLayoutChange = { [weak coordinator = context.coordinator] webView in
            coordinator?.loadContentIfReady(in: webView)
        }
        FullInteractiveEmailWebView.applySettings(to: webView)
        FullInteractiveEmailWebView.applyBackgroundAppearance(to: webView)
        FullEmailReaderAccountBoundaryRegistry.shared.register(
            webView: webView,
            coordinator: context.coordinator
        )
        return webView
    }

    /// Adopts a warmed WebView: repoint its delegate/cid handler at the live coordinator, mark the
    /// already paint-confirmed content as loaded so it never reloads, and tell the reader to drop
    /// its placeholder.
    private func adoptPrerendered(
        _ checkout: FullEmailWebViewManager.Checkout,
        context: Context
    ) -> WKWebView {
        let webView = checkout.webView
        context.coordinator.updateParent(self)
        context.coordinator.cidHandler = checkout.cidHandler
        checkout.cidHandler.message = message
        webView.navigationDelegate = context.coordinator
        webView.onLayoutChange = { [weak coordinator = context.coordinator] webView in
            coordinator?.loadContentIfReady(in: webView)
        }
        FullInteractiveEmailWebView.applyBackgroundAppearance(to: webView)
        context.coordinator.adoptAlreadyLoadedContent(htmlContent, messageId: message?.id)
        FullEmailReaderAccountBoundaryRegistry.shared.register(
            webView: webView,
            coordinator: context.coordinator
        )

        DispatchQueue.main.async { [weak coordinator = context.coordinator] in
            coordinator?.completeAdoptionCallbacksIfActive()
        }
        return webView
    }

    func updateWebView(_ webView: WKWebView, context: Context) {
        (webView as? LayoutAwareWKWebView)?.suppressesPageTaps = suppressesLinkActivation
        context.coordinator.updateParent(self)
        context.coordinator.observeAttachmentAvailabilityChanges(reloading: webView)
        FullInteractiveEmailWebView.applyBackgroundAppearance(to: webView)
        context.coordinator.loadContentIfReady(in: webView)
    }

    static func dismantleWebView(_ webView: WKWebView, coordinator: Coordinator) {
        (webView as? LayoutAwareWKWebView)?.suppressesPageTaps = false
        // An adopted view goes back to the pool by its checkin and by nothing else: one the pool no
        // longer takes is scrubbed, never offered as a live render, which it was not. A view this
        // reader rendered live is offered to the pool, so the next open of the email adopts what
        // the user just saw instead of rendering again.
        let wasRehosted = coordinator.showsAdoptedPrerenderedWebView
            ? coordinator.reclaimPrerenderedWebViewIfNeeded(webView)
            : coordinator.handOverLiveWebViewIfPossible(webView)
        if wasRehosted {
            coordinator.detachAfterSuccessfulCheckin()
        } else {
            coordinator.scrubForAccountBoundary(webView)
        }
        FullEmailReaderAccountBoundaryRegistry.shared.unregister(webView: webView)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    // MARK: - Coordinator

    class Coordinator: NSObject, WKNavigationDelegate {
        typealias LoadReadiness = EmailWebViewLoadCoordination.LoadReadiness

        var parent: FullEmailReaderWebView
        /// Shared load-readiness/reload-signature core; the full reader loads
        /// without a measured height and invalidates its pending paint
        /// confirmation whenever the recorded signature changes.
        private lazy var coordination = EmailWebViewLoadCoordination(
            requiresViewportHeight: false,
            onSignatureChange: { [weak self] in
                self?.resetPaintConfirmationState()
            }
        )
        private var isLoading = false
        private var shouldReloadAfterCurrentLoad = false
        private let imageProber: any FullEmailReaderImageProbing
        private var imageRepairTask: Task<Void, Never>?
        private var imageRepairNeedsRetry = false
        private let paintConfirmer: FullEmailReaderPaintConfirming
        private let readinessProber: (WKWebView, @escaping (Bool) -> Void) -> Void
        private let scheduler: (TimeInterval, @escaping () -> Void) -> Void
        private let linkOpener: @MainActor (URL) -> Void
        private var checkingFirstScreen = false
        private var firstScreenDeadlineArmed = false
        private var paintInterval: AppSignposts.Interval?
        private var paintConfirmationGeneration = 0
        private var isPaintConfirmationInFlight = false
        private var hasConfirmedPaintForCurrentLoad = false
        private var paintConfirmationAttemptCount = 0
        private var attachmentAvailabilityObserver: NSObjectProtocol?
        private weak var observedContext: NSManagedObjectContext?
        private var observedMessageObjectID: NSManagedObjectID?
        private var loadedCIDEntries: [String: String] = [:]
        private var cachedReferencedInlineCIDs: Set<String>?
        private var cachedReferencedInlineCIDsHTML: String?
        private var isInvalidated = false
        private let networkRules: EmailWebContentNetworkRules
        /// A load is deferred until the private-network rule list compiles, and a callback to load
        /// then is registered once (`loadWhenNetworkRulesPermit`).
        private var isAwaitingNetworkRules = false
        /// Set once the rule list is attached to this coordinator's web view, so later updates do
        /// not ask again: `WKWebView.configuration` makes a copy on every read, and `updateWebView`
        /// runs on every SwiftUI update. A view allowed to load without the list (it could not be
        /// compiled) is not marked, so it asks again and takes the list once a retry compiles it.
        private var hasNetworkRulesAttached = false
        /// Holds strong reference to the cid: scheme handler.
        var cidHandler: CIDSchemeHandler?
        /// Set when this coordinator adopted a pre-rendered WebView from `FullEmailWebViewManager`,
        /// so it can be reclaimed (re-hosted for instant re-open) on dismantle.
        private var adoptedPrerenderedMessageId: String?

        init(
            _ parent: FullEmailReaderWebView,
            paintConfirmer: FullEmailReaderPaintConfirming = FullEmailReaderSnapshotPaintConfirmer(),
            imageProber: any FullEmailReaderImageProbing = FullEmailReaderImageProber(),
            scheduler: @escaping (TimeInterval, @escaping () -> Void) -> Void = { delay, action in
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { action() }
            },
            readinessProber: @escaping (WKWebView, @escaping (Bool) -> Void) -> Void = FullEmailReaderFirstScreenReadiness.probe,
            linkOpener: @escaping @MainActor (URL) -> Void = ExternalURLOpener.open,
            networkRules: EmailWebContentNetworkRules? = nil
        ) {
            self.parent = parent
            self.imageProber = imageProber
            self.paintConfirmer = paintConfirmer
            self.scheduler = scheduler
            self.readinessProber = readinessProber
            self.linkOpener = linkOpener
            self.networkRules = networkRules ?? .shared
        }

        deinit {
            stopObservingAttachmentAvailabilityChanges()
        }

        var lastLoadedContent: String {
            coordination.lastLoadedContent
        }

        var lastLoadedReloadSignature: String {
            coordination.lastLoadedReloadSignature
        }

        var needsReload: Bool {
            coordination.needsReload(content: parent.htmlContent, reloadSignature: reloadSignature())
        }

        /// The reader shows a view it adopted from the pool, not one it rendered.
        var showsAdoptedPrerenderedWebView: Bool {
            adoptedPrerenderedMessageId != nil
        }

        var hasAdoptedPrerenderedWebViewForTesting: Bool {
            adoptedPrerenderedMessageId != nil
        }

        var isInvalidatedForAccountTransitionForTesting: Bool {
            isInvalidated
        }

        func updateParent(_ parent: FullEmailReaderWebView) {
            guard !isInvalidated else { return }
            self.parent = parent
            cidHandler?.message = parent.message
        }

        func observeAttachmentAvailabilityChanges(reloading webView: WKWebView) {
            guard !isInvalidated else { return }
            guard let message = parent.message,
                  let context = message.managedObjectContext else {
                stopObservingAttachmentAvailabilityChanges()
                return
            }

            let messageObjectID = message.objectID
            if let observedContext,
               observedContext === context,
               observedMessageObjectID == messageObjectID {
                return
            }

            stopObservingAttachmentAvailabilityChanges()
            observedContext = context
            observedMessageObjectID = messageObjectID
            attachmentAvailabilityObserver = NotificationCenter.default.addObserver(
                forName: .NSManagedObjectContextObjectsDidChange,
                object: context,
                queue: .main
            ) { [weak self, weak webView] notification in
                guard let self, let webView else { return }
                self.reloadIfAttachmentAvailabilityChanged(notification, in: webView)
            }
        }

        private func stopObservingAttachmentAvailabilityChanges() {
            if let attachmentAvailabilityObserver {
                NotificationCenter.default.removeObserver(attachmentAvailabilityObserver)
            }
            attachmentAvailabilityObserver = nil
            observedContext = nil
            observedMessageObjectID = nil
        }

        private func reloadIfAttachmentAvailabilityChanged(_ notification: Notification, in webView: WKWebView) {
            guard notificationMayAffectCurrentMessageAttachments(notification) else {
                return
            }

            guard needsReload else {
                return
            }

            if isLoading {
                shouldReloadAfterCurrentLoad = true
                return
            }

            loadContentIfReady(in: webView)
        }

        private func notificationMayAffectCurrentMessageAttachments(_ notification: Notification) -> Bool {
            guard let messageObjectID = parent.message?.objectID else {
                return false
            }

            for object in changedObjects(in: notification) {
                if object.objectID == messageObjectID {
                    return true
                }

                guard let attachment = object as? Attachment else {
                    continue
                }

                if attachment.message?.objectID == messageObjectID {
                    return true
                }

                if parent.message?.attachments?.contains(where: { $0.objectID == attachment.objectID }) == true {
                    return true
                }
            }

            return false
        }

        private func changedObjects(in notification: Notification) -> [NSManagedObject] {
            [
                NSInsertedObjectsKey,
                NSUpdatedObjectsKey,
                NSDeletedObjectsKey,
                NSRefreshedObjectsKey,
                NSInvalidatedObjectsKey
            ].flatMap { key in
                (notification.userInfo?[key] as? Set<NSManagedObject>) ?? []
            }
        }

        func loadContent(in webView: WKWebView) {
            guard !isInvalidated, !isLoading else { return }
            // A view adopted from the pool that loads other content (a changed source, an
            // attachment that arrived) is no longer the pool's pre-render of its key: the pool
            // drops the entry, the reader keeps the view, as after a WebContent termination, and
            // at its close the view is offered as a live render, which the hand-over checks
            // against the current payload, instead of being checked in under the key of content
            // it no longer shows.
            if let messageId = adoptedPrerenderedMessageId {
                adoptedPrerenderedMessageId = nil
                parent.webViewAdoptionProvider?.discard(messageId: messageId, webView: webView)
            }
            isLoading = true
            shouldReloadAfterCurrentLoad = false
            cidHandler?.beginLoad()
            recordLoadedSignature()
            paintInterval = AppSignposts.begin("FullEmailReaderLoadToPaint")

            let baseURL = FullInteractiveEmailWebView.baseURL(
                message: parent.message,
                senderEmail: nil,
                html: parent.htmlContent
            )
            webView.loadHTMLString(parent.htmlContent, baseURL: baseURL)
        }

        func loadContentIfReady(in webView: WKWebView) {
            guard !isInvalidated else { return }
            if isLoading {
                // The content changed while a load runs (a source the reader read again, an
                // attachment that arrived): replay the latest after that navigation, unless it
                // came back to the content already loading, as `BaseEmailWebView` does. Without
                // it a load that failed left the old content in place until some later update.
                shouldReloadAfterCurrentLoad = needsReload
            }
            let windowPresent = webView.window != nil
            let width = webView.bounds.width
            let height = webView.bounds.height
            // Attached before the first load, the rule list blocks that load's private-network
            // subresources; a view made before it compiled gets it here.
            let networkRulesPermitLoading: Bool
            if hasNetworkRulesAttached {
                networkRulesPermitLoading = true
            } else {
                let controller = webView.configuration.userContentController
                networkRulesPermitLoading = networkRules.attach(to: controller)
                hasNetworkRulesAttached = networkRules.isAttached(to: controller)
            }

            switch loadReadiness(
                windowPresent: windowPresent,
                width: width,
                height: height,
                networkRulesPermitLoading: networkRulesPermitLoading
            ) {
            case .ready:
                loadContent(in: webView)
            case .deferred(let reason):
                if reason == EmailWebViewLoadCoordination.networkRulesPendingReason {
                    loadWhenNetworkRulesPermit(webView)
                }
                logDeferredLoad(
                    reason: reason,
                    windowPresent: windowPresent,
                    width: width,
                    height: height
                )
                return
            }
        }

        func loadReadiness(
            windowPresent: Bool,
            width: CGFloat,
            height: CGFloat,
            networkRulesPermitLoading: Bool
        ) -> LoadReadiness {
            coordination.loadReadiness(
                needsReload: needsReload,
                isLoading: isLoading,
                networkRulesPermitLoading: networkRulesPermitLoading,
                windowPresent: windowPresent,
                width: width,
                height: height
            )
        }

        /// Loads once the rule list has compiled. The callback holds this coordinator and the view
        /// weakly, and an invalidated coordinator loads nothing (`loadContentIfReady`).
        private func loadWhenNetworkRulesPermit(_ webView: WKWebView) {
            guard !isAwaitingNetworkRules else { return }
            isAwaitingNetworkRules = true
            networkRules.notifyWhenLoadingPermitted { [weak self, weak webView] in
                guard let self else { return }
                self.isAwaitingNetworkRules = false
                guard let webView else { return }
                self.loadContentIfReady(in: webView)
            }
        }

        private func logDeferredLoad(
            reason: String,
            windowPresent: Bool,
            width: CGFloat,
            height: CGFloat
        ) {
            guard needsReload || isLoading else {
                return
            }

            Log.diagnostic(
                .htmlPreview,
                level: .debug,
                "FullEmailReaderWebView deferredLoad reason=\(reason) messageId=\(parent.message?.id ?? "nil") windowPresent=\(windowPresent) width=\(String(format: "%.1f", width)) height=\(String(format: "%.1f", height)) needsReload=\(needsReload) isLoading=\(isLoading)",
                category: .ui
            )
        }

        func recordLoadedSignature() {
            guard !isInvalidated else { return }
            loadedCIDEntries = currentCIDEntries()
            coordination.recordLoadedSignature(
                content: parent.htmlContent,
                reloadSignature: reloadSignature(cidEntries: loadedCIDEntries)
            )
        }

        /// Marks an adopted pre-rendered WebView's content as already loaded so `needsReload` is false
        /// and no live paint confirmation occurs at display time. The instance is already painted off-screen.
        func adoptAlreadyLoadedContent(_ html: String, messageId: String?) {
            guard !isInvalidated else { return }
            loadedCIDEntries = currentCIDEntries()
            coordination.adoptAlreadyLoadedContent(
                content: html,
                reloadSignature: reloadSignature(cidEntries: loadedCIDEntries)
            )
            hasConfirmedPaintForCurrentLoad = true
            isLoading = false
            adoptedPrerenderedMessageId = messageId
        }

        /// Returns an adopted pre-rendered WebView to the pool when the reader is dismantled, so a
        /// re-open stays instant. No-op for freshly-created (non-adopted) WebViews. It clears the
        /// adoption marker before the checkin, so after a refused checkin the view reads as not
        /// adopted; `dismantleWebView` therefore decides from `showsAdoptedPrerenderedWebView`
        /// before calling this and never offers such a view as a live one.
        @discardableResult
        func reclaimPrerenderedWebViewIfNeeded(_ webView: WKWebView) -> Bool {
            guard let messageId = adoptedPrerenderedMessageId else {
                return false
            }
            adoptedPrerenderedMessageId = nil
            return parent.webViewAdoptionProvider?.checkin(messageId: messageId, webView: webView) == true
        }

        /// Offers this reader's own web view to the pool as the reader closes
        /// (`FullEmailWebViewAdopting.adoptClosedReaderWebView`). Only a view this reader rendered
        /// live, whose current content's paint was confirmed and which needs no reload (an
        /// attachment that arrived after the load would change its key), and only with the
        /// reader's width, message and source signature known. True when the pool took it: the
        /// caller then detaches this coordinator without scrubbing the view, which is the pool's.
        @discardableResult
        func handOverLiveWebViewIfPossible(_ webView: WKWebView) -> Bool {
            guard !isInvalidated,
                  adoptedPrerenderedMessageId == nil,
                  hasConfirmedPaintForCurrentLoad,
                  imageRepairTask == nil, !imageRepairNeedsRetry, // An adopted view never probes the document again.
                  !isLoading,
                  !needsReload,
                  let layoutAwareWebView = webView as? LayoutAwareWKWebView,
                  let message = parent.message,
                  let sourceSignature = parent.sourceSignature,
                  parent.readerWidth > 1,
                  let cidHandler,
                  let provider = parent.webViewAdoptionProvider else {
                return false
            }
            return provider.adoptClosedReaderWebView(
                messageId: message.id,
                sourceSignature: sourceSignature,
                wrappedHTML: parent.htmlContent,
                message: message,
                width: parent.readerWidth,
                webView: layoutAwareWebView,
                cidHandler: cidHandler
            )
        }

        func completeAdoptionCallbacksIfActive() {
            guard !isInvalidated else { return }
            // A WebContent termination in the turn before this one has given the view back
            // (clearing the marker) and is reloading it: the adopted paint is gone, so the
            // placeholder stays until the reload's own paint confirmation removes it.
            guard adoptedPrerenderedMessageId != nil else { return }
            parent.onAdoptedPrerendered?()
            parent.onLoadFinished?()
        }

        /// Releases the live coordinator's account-owned state while preserving a WebView that the
        /// manager has successfully reclaimed into its bounded off-screen pool.
        func detachAfterSuccessfulCheckin() {
            invalidateCoordinatorState()
        }

        /// Used for both account cleanup and normal destruction of a fresh (non-pooled) reader.
        func scrubForAccountBoundary(_ webView: WKWebView) {
            invalidateCoordinatorState()
            webView.stopLoading()
            webView.navigationDelegate = nil
            if let layoutAwareWebView = webView as? LayoutAwareWKWebView {
                layoutAwareWebView.onLayoutChange = nil
            }
            webView.loadHTMLString("", baseURL: URL(string: "about:blank"))
        }

        private func invalidateCoordinatorState() {
            guard !isInvalidated else { return }
            isInvalidated = true
            stopObservingAttachmentAvailabilityChanges()
            resetPaintConfirmationState()
            isLoading = false
            shouldReloadAfterCurrentLoad = false
            adoptedPrerenderedMessageId = nil
            loadedCIDEntries.removeAll()
            cachedReferencedInlineCIDs = nil
            cachedReferencedInlineCIDsHTML = nil
            cidHandler?.beginLoad()
            cidHandler?.message = nil
            cidHandler = nil
            parent = FullEmailReaderWebView(
                htmlContent: "",
                sourceSignature: nil,
                message: nil,
                webViewAdoptionProvider: nil,
                onLoadFinished: nil,
                onLoadFailed: nil,
                onAdoptedPrerendered: nil
            )
        }

        func recordFinishedLoad() {
            coordination.recordFinishedLoad()
        }

        func resetLoadedSignatureAfterFailure() {
            coordination.resetLoadedSignatureAfterFailure()
        }

        @discardableResult
        func resetLoadedSignatureAfterFailure(for error: Error) -> Bool {
            coordination.resetLoadedSignatureAfterFailure(for: error)
        }

        private func reloadSignature(cidEntries: [String: String]? = nil) -> String {
            "fullReader:\(messageIdentitySignature()):\(sourceSignature()):\(inlineCIDAvailabilitySignature(entries: cidEntries))"
        }

        private func messageIdentitySignature() -> String {
            EmailWebViewLoadCoordination.messageIdentitySignature(messageId: parent.message?.id)
        }

        private func sourceSignature() -> String {
            "source:\(parent.sourceSignature ?? "none")"
        }

        private func inlineCIDAvailabilitySignature(entries captured: [String: String]?) -> String {
            var entries = captured ?? currentCIDEntries()
            for id in cidHandler?.servedContentIDs ?? [] {
                if let loaded = loadedCIDEntries[id], entries[id] != nil { entries[id] = loaded }
            }
            return InlineCIDAttachmentAvailabilityFingerprint.signature(entries: entries, message: parent.message)
        }

        private func currentCIDEntries() -> [String: String] {
            // `InlineCIDAttachmentAvailabilityFingerprint` scans the whole HTML for `cid:`
            // references and stats attachment files on disk, and `needsReload` evaluates
            // this on every SwiftUI update. Cache only the HTML-derived reference scan
            // (it changes solely with the HTML); attachment availability is re-evaluated
            // every call because it can change on disk without the HTML changing, and
            // `needsReload` must observe that.
            let referencedContentIDs: Set<String>
            if let cachedReferencedInlineCIDs, cachedReferencedInlineCIDsHTML == parent.htmlContent {
                referencedContentIDs = cachedReferencedInlineCIDs
            } else {
                referencedContentIDs = InlineCIDAttachmentAvailabilityFingerprint.referencedInlineContentIDs(
                    in: parent.htmlContent
                )
                cachedReferencedInlineCIDs = referencedContentIDs
                cachedReferencedInlineCIDsHTML = parent.htmlContent
            }

            return InlineCIDAttachmentAvailabilityFingerprint.entries(
                referencedContentIDs: referencedContentIDs, message: parent.message
            )
        }

        // MARK: - WKNavigationDelegate

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decideNavigation(type: navigationAction.navigationType, url: navigationAction.request.url, decisionHandler: decisionHandler)
        }

        func decideNavigation(type: WKNavigationType, url: URL?, decisionHandler: (WKNavigationActionPolicy) -> Void) {
            guard !isInvalidated else {
                decisionHandler(.cancel)
                return
            }
            if parent.suppressesLinkActivation && type == .linkActivated {
                decisionHandler(.cancel)
                return
            }
            // The decision logic lives in the shared, unit-tested `FullInteractiveEmailWebView`
            // `navigationDecision` so this live reader and the off-screen warm delegate stay in
            // lockstep. This wrapper only performs the WebKit-side side effects: opening external
            // links and logging blocked private/reserved ones.
            switch FullInteractiveEmailWebView.navigationDecision(
                navigationType: type,
                url: url
            ) {
            case .allow:
                decisionHandler(.allow)
            case .cancel:
                decisionHandler(.cancel)
            case .blockedPrivateNetwork(let url):
                FullInteractiveEmailWebView.logBlockedPrivateNetworkLink(url)
                decisionHandler(.cancel)
            case .openExternally(let url):
                linkOpener(url)
                decisionHandler(.cancel)
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard !isInvalidated else { return }
            isLoading = false
            checkingFirstScreen = false
            paintConfirmationAttemptCount = 0
            recordFinishedLoad()
            probeBrokenImages(in: webView)
            confirmPaintIfNeeded(in: webView)
            if hasConfirmedPaintForCurrentLoad {
                reloadAfterCurrentLoadIfNeeded(in: webView)
            }
        }

        private func probeBrokenImages(in webView: WKWebView) {
            guard !showsAdoptedPrerenderedWebView, webView.window != nil,
                  let repair = parent.repairBrokenImages else { return }
            let candidates = parent.imageRepairCandidates
            guard !candidates.isEmpty, imageRepairTask == nil else { return }
            let generation = paintConfirmationGeneration
            let documentID = UUID().uuidString
            imageRepairTask = Task { @MainActor [weak self, weak webView] in
                guard let self else { return }
                defer {
                    if generation == self.paintConfirmationGeneration {
                        self.imageRepairTask = nil
                    }
                }
                guard let webView, self.canRepairImages(in: webView, generation: generation) else { return }
                let sources = await self.imageProber.brokenSources(in: webView, candidates: candidates, documentID: documentID)
                guard !sources.isEmpty, self.canRepairImages(in: webView, generation: generation) else { return }
                let result = await repair(sources)
                guard self.canRepairImages(in: webView, generation: generation) else { return }
                self.imageRepairNeedsRetry = result.needsRetry
                guard !result.replacements.isEmpty else { return }
                await FullEmailReaderImageProber.apply(result.replacements, in: webView, documentID: documentID)
            }
        }

        #if DEBUG
        func waitForImageRepairForTesting() async {
            await imageRepairTask?.value
        }
        #endif

        private func canRepairImages(in webView: WKWebView, generation: Int) -> Bool {
            !Task.isCancelled && !isInvalidated && generation == paintConfirmationGeneration &&
                webView.window != nil && !needsReload
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            guard !isInvalidated else { return }
            // Commit can precede visible text while web fonts load. Probe readiness before
            // asking for a snapshot, with a bounded fallback for stalled resources.
            checkingFirstScreen = true
            firstScreenDeadlineArmed = true
            let generation = paintConfirmationGeneration
            scheduleFirstScreenCheck(in: webView, generation: generation)
            scheduler(3) { [weak self, weak webView] in
                guard let self, let webView, !self.isInvalidated, self.firstScreenDeadlineArmed,
                      generation == self.paintConfirmationGeneration, !self.shouldReloadAfterCurrentLoad,
                      !self.needsReload else { return }
                self.completePaintGate(in: webView)
            }
        }

        private func canCheckFirstScreen(_ generation: Int) -> Bool {
            !isInvalidated && checkingFirstScreen && generation == paintConfirmationGeneration &&
                !hasConfirmedPaintForCurrentLoad && !shouldReloadAfterCurrentLoad
        }

        private func scheduleFirstScreenCheck(in webView: WKWebView, generation: Int) {
            scheduler(0.15) { [weak self, weak webView] in
                guard let self, let webView, self.canCheckFirstScreen(generation) else { return }
                self.readinessProber(webView) { [weak self, weak webView] ready in
                    guard let self, let webView, self.canCheckFirstScreen(generation) else { return }
                    if ready {
                        // Recheck the signature before a snapshot. Checking it on every poll would
                        // stat CID attachment files on the main thread while an image is pending.
                        guard !self.needsReload else { return }
                        self.confirmPaintIfNeeded(in: webView)
                    } else {
                        self.scheduleFirstScreenCheck(in: webView, generation: generation)
                    }
                }
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            guard !isInvalidated else { return }
            guard !EmailWebViewLoadCoordination.isWebContentProcessTerminationError(error) else { return }
            isLoading = false
            checkingFirstScreen = false
            endPaintInterval()
            let didResetLoad = resetLoadedSignatureAfterFailure(for: error)
            if didResetLoad {
                parent.onLoadFailed?()
            }
            Log.debug("WebView navigation failed: \(error)", category: .ui)
            reloadAfterCurrentLoadIfNeeded(in: webView)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            guard !isInvalidated else { return }
            guard !EmailWebViewLoadCoordination.isWebContentProcessTerminationError(error) else { return }
            isLoading = false
            checkingFirstScreen = false
            endPaintInterval()
            let didResetLoad = resetLoadedSignatureAfterFailure(for: error)
            if didResetLoad {
                parent.onLoadFailed?()
            }
            Log.debug("WebView provisional navigation failed: \(error)", category: .ui)
            reloadAfterCurrentLoadIfNeeded(in: webView)
        }

        /// The web view's WebContent process died (jetsam while the app was suspended, or a page
        /// that crashes WebKit), so the view shows nothing and the recorded signature no longer
        /// describes anything on screen. Implementing this is also what stops WebKit's own reload:
        /// with no handler, a process killed during a load was reloaded by WebKit from the network
        /// at the load's base URL, the sender's `https://<From domain>/`, as an `.other` navigation
        /// the policy allows (measured on the iOS 27.0 simulator, 2026-11-24).
        ///
        /// The reader puts its placeholder back, gives a pooled view back to the pool's records
        /// (`discard`, so the pool never re-hosts or hands out a dead view), and reloads its own
        /// content, never the base URL or anything else from the email, as often as
        /// `admitsReloadAfterWebContentTermination` allows: at most three times for one content and
        /// signature. It reloads the HTML it already holds. After a process termination WebKit
        /// requests inline images again. A reload in the same process may use WebKit's memory
        /// cache. Downloads still go through the account boundary in `AttachmentDownloader`.
        /// A reader scrubbed during an account transition is invalidated and does nothing here.
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard !isInvalidated else { return }
            Log.warning(
                "Full reader WebContent process terminated messageId=\(hashed: parent.message?.id)",
                category: .ui
            )
            if let messageId = adoptedPrerenderedMessageId {
                adoptedPrerenderedMessageId = nil
                parent.webViewAdoptionProvider?.discard(messageId: messageId, webView: webView)
            }
            isLoading = false
            shouldReloadAfterCurrentLoad = false
            parent.onLoadFailed?()
            guard coordination.admitsReloadAfterWebContentTermination(
                content: parent.htmlContent,
                reloadSignature: reloadSignature()
            ) else {
                // The same content has used its reloads. Leave its signature recorded so
                // `updateWebView` does not load it again; only the paint gate is reset, so a late
                // confirmation of the dead document cannot remove the placeholder.
                resetPaintConfirmationState()
                return
            }
            resetLoadedSignatureAfterFailure()
            loadContentIfReady(in: webView)
        }

        private func reloadAfterCurrentLoadIfNeeded(in webView: WKWebView) {
            guard shouldReloadAfterCurrentLoad else {
                return
            }

            shouldReloadAfterCurrentLoad = false
            loadContentIfReady(in: webView)
        }

        private func endPaintInterval() {
            if let paintInterval {
                AppSignposts.end(paintInterval)
                self.paintInterval = nil
            }
        }

        private func resetPaintConfirmationState() {
            endPaintInterval()
            imageRepairNeedsRetry = false
            imageRepairTask?.cancel()
            imageRepairTask = nil
            checkingFirstScreen = false
            firstScreenDeadlineArmed = false
            paintConfirmationGeneration &+= 1
            isPaintConfirmationInFlight = false
            hasConfirmedPaintForCurrentLoad = false
            paintConfirmationAttemptCount = 0
        }

        private func confirmPaintIfNeeded(in webView: WKWebView) {
            guard !hasConfirmedPaintForCurrentLoad, !isPaintConfirmationInFlight else {
                return
            }

            isPaintConfirmationInFlight = true
            paintConfirmationAttemptCount += 1
            let generation = paintConfirmationGeneration
            paintConfirmer.confirmPaint(in: webView) { [weak self] didPaint in
                guard let self, generation == self.paintConfirmationGeneration else {
                    return
                }
                self.isPaintConfirmationInFlight = false

                guard didPaint else {
                    // Retry once after navigation has finished. A second failure uses the completed
                    // navigation as a fallback rather than trapping the user behind a permanent
                    // placeholder.
                    guard self.coordination.hasFinishedLoad else {
                        return
                    }
                    if self.paintConfirmationAttemptCount < 2 {
                        self.confirmPaintIfNeeded(in: webView)
                    } else {
                        Log.warning(
                            "Full reader paint confirmation failed after navigation finished; using finish fallback",
                            category: .ui
                        )
                        self.completePaintGate(in: webView)
                    }
                    return
                }

                self.completePaintGate(in: webView)
            }
        }

        private func completePaintGate(in webView: WKWebView) {
            guard !hasConfirmedPaintForCurrentLoad else {
                return
            }
            guard !needsReload else {
                // What painted is the content as it was when this load began, and the reader has
                // moved on since: the placeholder stays, and the current content loads now. Taken
                // away here, the old content showed until the new load replaced it.
                shouldReloadAfterCurrentLoad = false
                loadContentIfReady(in: webView)
                return
            }

            checkingFirstScreen = false
            firstScreenDeadlineArmed = false
            hasConfirmedPaintForCurrentLoad = true
            endPaintInterval()
            parent.onLoadFinished?()
            reloadAfterCurrentLoadIfNeeded(in: webView)
        }
    }
}

protocol FullEmailReaderImageProbing {
    @MainActor func brokenSources(in webView: WKWebView, candidates: [String], documentID: String) async -> [String]
}

struct FullEmailReaderImageProber: FullEmailReaderImageProbing {
    func brokenSources(in webView: WKWebView, candidates: [String], documentID: String) async -> [String] {
        let result = try? await webView.callAsyncJavaScript("""
            globalThis.escReaderImageDocument = documentID;
            const images = Object.getOwnPropertyDescriptor(Document.prototype, 'images').get.call(document);
            const eligible = new Set(candidates);
            const sources = new Set();
            for (const image of images) {
                if (!image.complete || image.naturalWidth !== 0 || (image.currentSrc && image.currentSrc !== image.src)) continue;
                const src = image.getAttribute('src');
                if (eligible.has(src)) sources.add(src);
                if (sources.size === eligible.size) break;
            }
            return [...sources];
            """, arguments: ["documentID": documentID, "candidates": candidates],
            in: nil, contentWorld: .defaultClient)
        return result as? [String] ?? []
    }

    /// The nonce also identifies the document in WebKit if navigation overtakes a queued script.
    /// The native caller supplies only decoded image data URLs; no sender string is executable.
    @MainActor
    static func apply(_ replacements: [String: String], in webView: WKWebView, documentID: String) async {
        _ = try? await webView.callAsyncJavaScript("""
            if (globalThis.escReaderImageDocument !== documentID) return;
            const images = Object.getOwnPropertyDescriptor(Document.prototype, 'images').get.call(document);
            for (const image of images) {
                const src = image.getAttribute('src');
                if (image.complete && image.naturalWidth === 0 && Object.hasOwn(replacements, src)) {
                    image.src = replacements[src];
                }
            }
            """, arguments: ["replacements": replacements, "documentID": documentID], in: nil, contentWorld: .defaultClient)
    }
}

protocol FullEmailReaderPaintConfirming {
    func confirmPaint(in webView: WKWebView, completion: @escaping (Bool) -> Void)
}

/// Confirms first paint by taking a snapshot.
///
/// The reader requests a snapshot when the first screen is ready, the resource deadline expires,
/// or navigation finishes. The snapshot forces WebKit to rasterize the loaded content.
struct FullEmailReaderSnapshotPaintConfirmer: FullEmailReaderPaintConfirming {
    func confirmPaint(in webView: WKWebView, completion: @escaping (Bool) -> Void) {
        // Give the document one UI runloop turn before forcing its render pass. Snapshot
        // completion remains the readiness signal; the tick itself never reveals the WebView.
        DispatchQueue.main.async { [weak webView] in
            guard let webView else { return }
            webView.layoutIfNeeded()
            webView.takeSnapshot(with: nil) { image, _ in
                DispatchQueue.main.async {
                    completion(image != nil)
                }
            }
        }
    }
}

enum InlineCIDAttachmentAvailabilityFingerprint {
    static func make(html: String, message: Message?) -> String {
        fingerprint(referencedContentIDs: referencedInlineContentIDs(in: html), message: message)
    }

    /// Builds the availability fingerprint for an already-extracted set of referenced
    /// `cid:` content IDs. Split out from `make` so callers can cache the (HTML-only)
    /// reference extraction while still re-evaluating live attachment availability, which
    /// can change on disk (a CID image finishing download) without the HTML changing.
    static func fingerprint(referencedContentIDs: Set<String>, message: Message?) -> String {
        signature(entries: entries(referencedContentIDs: referencedContentIDs, message: message), message: message)
    }

    static func signature(entries: [String: String], message: Message?) -> String {
        guard !entries.isEmpty else { return "cid:none" }
        guard message != nil else { return "cid:message:none" }
        return "cid:\(entries.keys.sorted().compactMap { entries[$0] }.joined(separator: "|"))"
    }

    static func entries(referencedContentIDs: Set<String>, message: Message?) -> [String: String] {
        guard !referencedContentIDs.isEmpty else { return [:] }
        guard let message else { return Dictionary(uniqueKeysWithValues: referencedContentIDs.map { ($0, "\($0)=missing") }) }

        let attachments = message.attachmentsArray.sorted {
            sortKey(for: $0) < sortKey(for: $1)
        }

        let entries = referencedContentIDs.map { contentID -> (String, String) in
            let matches = matchingAttachments(for: contentID, in: attachments)
            guard !matches.isEmpty else {
                return (contentID, "\(contentID)=missing")
            }

            let matchSignatures = matches
                .map(availabilitySignature(for:))
                .joined(separator: ",")
            return (contentID, "\(contentID)=\(matchSignatures)")
        }

        return Dictionary(uniqueKeysWithValues: entries)
    }

    static func referencedInlineContentIDs(in html: String) -> Set<String> {
        countMainThreadScanForTesting()
        return EmailDocument.referencedContentIDs(in: html, terminators: EmailDocument.CIDScanTerminators.cssAndWhitespace)
    }

    private static let mainThreadScanLock = NSLock()
    private static var mainThreadScans = 0

    /// How many whole-HTML `cid:` scans ran on the main thread, for the test that pins an open and
    /// a checkout of a warmed email scanning nothing there.
    static var mainThreadScanCountForTesting: Int {
        mainThreadScanLock.withLock { mainThreadScans }
    }

    private static func countMainThreadScanForTesting() {
        guard Thread.isMainThread else { return }
        mainThreadScanLock.withLock { mainThreadScans += 1 }
    }

    private static func matchingAttachments(for contentID: String, in attachments: [Attachment]) -> [Attachment] {
        let exactMatches = attachments.filter {
            EmailDocument.normalizedContentID($0.contentId) == contentID
        }

        if !exactMatches.isEmpty {
            return exactMatches
        }

        let contentIDWithoutDomain = contentID.components(separatedBy: "@").first ?? contentID
        return attachments.filter {
            guard let attachmentContentID = EmailDocument.normalizedContentID($0.contentId) else {
                return false
            }
            let attachmentIDWithoutDomain = attachmentContentID.components(separatedBy: "@").first ?? attachmentContentID
            return attachmentIDWithoutDomain == contentIDWithoutDomain
        }
    }

    private static func availabilitySignature(for attachment: Attachment) -> String {
        let attachmentIdentity = attachment.id ?? attachment.objectID.uriRepresentation().absoluteString
        let availability: String

        if hasUsableLocalFile(attachment) {
            availability = "available:\(attachment.localURL ?? "")"
        } else if attachment.isReady {
            availability = "readyMissingLocalFile"
        } else {
            availability = "unavailable"
        }

        return "\(attachmentIdentity):\(availability)"
    }

    private static func hasUsableLocalFile(_ attachment: Attachment) -> Bool {
        guard let localURL = attachment.readableLocalURLValue,
              let fileURL = AttachmentPaths.fullURL(for: localURL) else {
            return false
        }

        return FileManager.default.fileExists(atPath: fileURL.path)
    }

    private static func sortKey(for attachment: Attachment) -> String {
        attachment.id ?? attachment.objectID.uriRepresentation().absoluteString
    }
}

/// Read-only first-screen check; zero-sized pending images can acquire dimensions on load.
enum FullEmailReaderFirstScreenReadiness {
    static let script = """
    (() => {
        try {
            const images = Object.getOwnPropertyDescriptor(Document.prototype, 'images').get.call(document);
            const fonts = Object.getOwnPropertyDescriptor(Document.prototype, 'fonts').get.call(document);
            const state = Object.getOwnPropertyDescriptor(Document.prototype, 'readyState').get.call(document);
            if (state === 'loading' || fonts.status !== 'loaded') return false;
            for (const image of images) {
                if (image.complete) continue;
                // An unsized image has a zero-height box. A display:none image has no box at all.
                const box = image.getClientRects()[0];
                if (box && box.bottom >= 0 && box.top <= innerHeight && box.right >= 0 && box.left <= innerWidth) return false;
            }
            return true;
        } catch (_) { return false; }
    })()
    """

    static func probe(_ webView: WKWebView, completion: @escaping (Bool) -> Void) {
        webView.evaluateJavaScript(script) { value, error in
            completion(error == nil && (value as? Bool == true))
        }
    }
}
