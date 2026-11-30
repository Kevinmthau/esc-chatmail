import Foundation
#if canImport(UIKit)
import UIKit
#endif
import WebKit

// `LayoutAwareWKWebView` and the pool's `OffscreenWebViewHost` live in `esc-chatmail/Platform/`,
// because their UIKit and AppKit versions differ.
//
// This file holds the pool (`FullEmailWebViewManager`), the generation token only it may issue and
// its private navigation delegate. The types that once shared it each have a file of their own in
// this directory (architecture review 2026-11, web-content-rendering#6, step 3):
// `FullInteractiveEmailWebView`, `EmailReaderRenderingConfiguration`,
// `FullEmailWebViewAdoptionPolicy`, `FullEmailWebViewPreRenderKey`, `FullEmailOpenPayload`,
// `FullEmailOpenPayloadReuseDecision`, `FullEmailOpenPayloadReuseValidator`, the `FullEmailOpening`
// and `FullEmailWebViewAdopting` protocols, `FullEmailReaderAccountBoundaryRegistry`,
// `FullEmailBlankDocumentAwaiter` and the three bookkeeping structs.

struct FullEmailAccountWorkGeneration: Equatable, Sendable {
    fileprivate let value: UInt64
}

// MARK: - Manager

/// Prepares full original-email HTML while chat bubbles are visible (and when a bubble is tapped),
/// then hands that HTML to the reader so the open can skip cold sanitization/wrapping.
///
/// Prepared HTML warming always runs. A visible row warms the HTML only (`warmVisibleRow`, which
/// passes no width), so nothing loads the original's remote resources for mail the user has not
/// opened. The pool's web views are the reader's own: a reader that rendered an email live hands its
/// painted view over as it closes (`adoptClosedReaderWebView`), and a reader that adopted one checks
/// it back in, so a reopen is adopted and no open renders a second copy off screen.
/// `prepaintAfterExplicitOpen` and a `warm` given a width can still render one, but since
/// `web-content-rendering#2`'s step 4 nothing in the app asks for that. Adoption is on by default
/// and governed by
/// `FullEmailWebViewAdoptionPolicy`, whose only switch is the kill switch
/// (`-ESCDisableFullEmailWebViewAdoption` / `ESC_DISABLE_FULL_EMAIL_WEBVIEW_ADOPTION=1`).
@MainActor
final class FullEmailWebViewManager: FullEmailOpening, FullEmailWebViewAdopting {
    static let shared = FullEmailWebViewManager()

    struct Checkout {
        let webView: LayoutAwareWKWebView
        let cidHandler: CIDSchemeHandler
    }

    private final class Entry {
        let key: FullEmailWebViewPreRenderKey
        var request: OriginalEmailWarmRequest
        var payload: FullEmailOpenPayload
        let webView: LayoutAwareWKWebView
        let cidHandler: CIDSchemeHandler
        let delegate: WarmNavigationDelegate
        var didFinishInitialLoad = false
        /// True while the instance is displayed in the reader. It stays tracked so checkin can find
        /// it, but warming and checkout skip it.
        var isCheckedOut = false
        /// The view's WebContent process died, so it shows nothing. A terminated entry is never
        /// ready again: a snapshot that completes after the death does not mark it finished, and
        /// checkin drops it rather than re-hosting it.
        var isTerminated = false
        /// The private-network rule list was attached when the view was made. One made while the
        /// list could not be compiled loaded without it, and is not handed out once the list is
        /// ready (`isUsable`).
        var hasNetworkRules = false

        init(
            key: FullEmailWebViewPreRenderKey,
            request: OriginalEmailWarmRequest,
            payload: FullEmailOpenPayload,
            webView: LayoutAwareWKWebView,
            cidHandler: CIDSchemeHandler,
            delegate: WarmNavigationDelegate
        ) {
            self.key = key
            self.request = request
            self.payload = payload
            self.webView = webView
            self.cidHandler = cidHandler
            self.delegate = delegate
        }
    }

    private let capacity: Int
    private let loader: OriginalEmailSourceLoader
    /// The private-network rule list every pooled view is made with. The pool makes no view while
    /// it compiles, so it never hands out a view warmed without it (`canMakeEntryWithNetworkRules`).
    private let networkRules: EmailWebContentNetworkRules
    /// Held for the manager's lifetime: its `deinit` ends the observation.
    private let memoryPressureEventSource: MemoryPressureEventSource
    /// Held for the manager's lifetime, as `memoryPressureEventSource` is.
    private let backgroundEventSource: AppBackgroundEventSource
    /// Bumped by every `releaseIdleWebViews`. A warm that was suspended across a release builds
    /// no web view when it resumes (its payload is still stored), or a chat closed during the
    /// warm, or the app backgrounded, would get a view the release was meant to free.
    private var idleReleaseGeneration: UInt64 = 0
    /// Set from the app's entry into the background until it is about to return (iOS only;
    /// `AppBackgroundEventSource`). While it is set no web view is built, by a warm or a prepaint:
    /// the release frees the pool as the app leaves, and a reader left open behind it, or an open's
    /// prewarm that resumes then, would otherwise build an off-screen view in the background and
    /// load the email's remote resources there. Not set for a launch straight into the background,
    /// in which nothing opens a reader.
    private var isAppInBackground = false
    private let host = OffscreenWebViewHost()
    private var entries: [String: Entry] = [:]
    private var preparedPayloads = FullEmailPreparedOpenPayloadBookkeeping()
    private var bookkeeping: FullEmailWebViewPoolBookkeeping
    private var remoteImageFallbackBookkeeping = FullEmailRemoteImageFallbackBookkeeping()
    private var remoteImageFallbackMessages: [String: Message] = [:]
    private var acceptsAccountWork = true
    private var accountGeneration: UInt64 = 0
    private var activeWarmOperations: Set<UUID> = []
    private var warmDrainWaiters: [CheckedContinuation<Void, Never>] = []
    private var prewarmTasks: [UUID: Task<Void, Never>] = [:]
    private var openSessions: [ObjectIdentifier: WeakOpenSession] = [:]

    private final class WeakOpenSession {
        weak var value: FullEmailOpenSession?

        init(_ value: FullEmailOpenSession) {
            self.value = value
        }
    }

    /// `memoryPressureEventSource` is a seam for tests, which give it their own notification center:
    /// a memory warning posted to the default center would clear every shared cache in the test host.
    init(
        capacity: Int = 4,
        loader: OriginalEmailSourceLoader = .shared,
        memoryPressureEventSource: MemoryPressureEventSource = MemoryPressureEventSource(),
        backgroundEventSource: AppBackgroundEventSource = AppBackgroundEventSource(),
        networkRules: EmailWebContentNetworkRules? = nil
    ) {
        self.capacity = max(1, capacity)
        self.loader = loader
        self.networkRules = networkRules ?? .shared
        self.bookkeeping = FullEmailWebViewPoolBookkeeping(capacity: capacity)
        self.memoryPressureEventSource = memoryPressureEventSource
        self.backgroundEventSource = backgroundEventSource

        // Low memory drops every idle pre-rendered WebView and prepared payload (`clear()` keeps a
        // checked-out reader). The source delivers UIKit's memory warning on iOS and a dispatch
        // memory-pressure event on the Mac, which has no memory-warning notification, so the Mac
        // pool is released too. Delivery is already on the main actor, so `clear()` runs in the
        // callback rather than one task hop later.
        memoryPressureEventSource.start { [weak self] in
            self?.clear()
        }

        // Backgrounded on iOS, the pool holds up to four off-screen web views and their WebContent
        // processes for nothing; the prepared payloads stay, so a reopen still skips preparation.
        backgroundEventSource.start(
            onBackground: { [weak self] in
                self?.isAppInBackground = true
                self?.releaseIdleWebViews()
            },
            onForeground: { [weak self] in
                self?.isAppInBackground = false
            }
        )

        NotificationCenter.default.addObserver(
            forName: HTMLContentLoader.remoteImageAttachmentFallbackDidWarmNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard let messageId = notification.userInfo?[HTMLContentLoader.remoteImageAttachmentFallbackMessageIdUserInfoKey] as? String else {
                return
            }
            Task { @MainActor in
                await self?.handleRemoteImageFallbackDidWarm(messageId: messageId)
            }
        }
    }

    // MARK: Warming

    func captureAccountWorkGeneration() -> FullEmailAccountWorkGeneration? {
        guard acceptsAccountWork else { return nil }
        return FullEmailAccountWorkGeneration(value: accountGeneration)
    }

    func registerOpenSession(_ session: FullEmailOpenSession) {
        openSessions = openSessions.filter { $0.value.value != nil }
        guard acceptsAccountWork else {
            _ = session.invalidateForAccountTransition()
            return
        }
        openSessions[ObjectIdentifier(session)] = WeakOpenSession(session)
    }

    /// Resolves the locally-available wrapped original HTML (no network recovery) and keeps a prepared
    /// payload ready for the reader. Given a width, and unless the adoption kill switch is set
    /// (`FullEmailWebViewAdoptionPolicy.isEnabled` is false), also pre-renders an off-screen WebView.
    /// No caller in the app passes a width now: a visible row calls `warmVisibleRow`, which passes
    /// none, because a WebView fetches every remote resource of the original (its open pixels
    /// included: the original is not run through the preview's tracking-pixel pass, and the CSP has
    /// no `img-src`), and an open's prewarm passes none either, because the reader renders the
    /// email live and hands its view to the pool (`adoptClosedReaderWebView`). A width remembered
    /// for the remote-image fallback's re-warm comes from an earlier warm, so it is nil too, and the
    /// hand-over records none. Cheap to call repeatedly: it no-ops when up-to-date state is already
    /// warm.
    func warm(request: OriginalEmailWarmRequest, message: Message?, width: CGFloat?) async {
        guard acceptsAccountWork else { return }
        let warmOperationID = UUID()
        let generation = accountGeneration
        let releaseGeneration = idleReleaseGeneration
        activeWarmOperations.insert(warmOperationID)
        defer { finishWarmOperation(warmOperationID) }

        let remoteImageFallbackGeneration = remoteImageFallbackBookkeeping.generation(for: request.messageId)
        rememberRemoteImageFallbackWarmContext(request: request, message: message, width: width)

        guard let warmed = await loader.warmOriginalEmailSource(
            messageId: request.messageId,
            bodyStorageURI: request.bodyStorageURI,
            bodyText: request.bodyText,
            senderEmail: request.senderEmail,
            subject: request.subject
        ), isCurrentAccountGeneration(generation) else {
            if remoteImageFallbackBookkeeping.isCurrent(
                messageId: request.messageId,
                generation: remoteImageFallbackGeneration
            ),
               preparedPayloads.entry(for: request.messageId) == nil,
               entries[request.messageId] == nil {
                forgetRemoteImageFallbackWarmContext(messageId: request.messageId)
            }
            return
        }

        guard !Task.isCancelled else {
            if remoteImageFallbackBookkeeping.isCurrent(
                messageId: request.messageId,
                generation: remoteImageFallbackGeneration
            ),
               preparedPayloads.entry(for: request.messageId) == nil,
               entries[request.messageId] == nil {
                forgetRemoteImageFallbackWarmContext(messageId: request.messageId)
            }
            return
        }
        guard isCurrentAccountGeneration(generation) else {
            return
        }
        guard remoteImageFallbackBookkeeping.isCurrent(
            messageId: request.messageId,
            generation: remoteImageFallbackGeneration
        ) else {
            return
        }

        let payload = makePayload(
            request: request,
            warmed: warmed,
            checkoutAvailability: .warming
        )
        preparedPayloads.store(
            request: request,
            payload: payload
        )
        applyEvictions(bookkeeping.touch(request.messageId))

        guard EmailReaderRenderingConfiguration.enablesOffscreenWebViewAdoption,
              let width,
              width > 1,
              releaseGeneration == idleReleaseGeneration,
              !isAppInBackground else {
            return
        }

        let key = makePreRenderKey(payload: payload, message: message, width: width)

        // Already warm (or warming) for this exact content + width: keep it hot and return.
        if let existing = entries[request.messageId], existing.key == key, !existing.isCheckedOut,
           isUsable(existing) {
            existing.request = request
            existing.payload = payload
            applyEvictions(bookkeeping.touch(request.messageId))
            return
        }

        // Replace any stale (different content/width) instance for this message.
        if let stale = entries[request.messageId], !stale.isCheckedOut {
            teardown(stale)
            entries.removeValue(forKey: request.messageId)
        } else if entries[request.messageId]?.isCheckedOut == true {
            // A live instance is on screen; don't disturb it. The reader reloads on content change.
            return
        }

        guard canMakeEntryWithNetworkRules(messageId: request.messageId) else {
            return
        }
        let entry = makeEntry(
            key: key,
            request: request,
            payload: payload,
            message: message,
            senderEmail: request.senderEmail,
            width: width,
            html: warmed.html
        )
        entries[request.messageId] = entry
        applyEvictions(bookkeeping.touch(request.messageId))
    }

    /// Starts or promotes a matching full-interactive WebView for checkout. A new prepaint cannot
    /// help the current open because the reader only attempts checkout once, but it can make later
    /// opens instant. No app code calls it with a width since the reader hands its own view to the
    /// pool (`adoptClosedReaderWebView`): an open that also prepainted rendered every email twice.
    func prepaintAfterExplicitOpen(
        request: OriginalEmailWarmRequest,
        message: Message,
        artifact: EmailReaderArtifact,
        width: CGFloat
    ) {
        guard let generation = captureAccountWorkGeneration() else { return }
        prepaintAfterExplicitOpen(
            request: request,
            message: message,
            artifact: artifact,
            width: width,
            expectedAccountGeneration: generation
        )
    }

    func prepaintAfterExplicitOpen(
        request: OriginalEmailWarmRequest,
        message: Message,
        artifact: EmailReaderArtifact,
        width: CGFloat,
        expectedAccountGeneration: FullEmailAccountWorkGeneration?
    ) {
        guard let expectedAccountGeneration,
              isCurrentAccountGeneration(expectedAccountGeneration.value) else {
            return
        }
        guard case .html(let html) = artifact.body else {
            return
        }

        guard width > 1,
              !isAppInBackground,
              request.messageId == message.id,
              artifact.messageID == request.messageId,
              EmailReaderRenderingConfiguration.enablesOffscreenWebViewAdoption else {
            return
        }

        // The reader shows the message's view: there is nothing to prepaint, and nothing to work
        // out for it. Before, the payload below was built first, hashing and scanning the whole
        // HTML on the main actor at every open of an adopted view, and thrown away here.
        if entries[request.messageId]?.isCheckedOut == true {
            return
        }

        let payload = prepaintPayload(for: artifact, html: html)
        let key = makePreRenderKey(payload: payload, message: message, width: width)
        if let existing = entries[request.messageId] {
            guard !existing.isCheckedOut else {
                return
            }

            if existing.key == key, isUsable(existing) {
                let availability: FullEmailOpenPayload.CheckoutAvailability = existing.didFinishInitialLoad
                    ? .ready
                    : .warming
                let updatedPayload = payload.withCheckoutAvailability(availability)
                preparedPayloads.store(
                    request: request,
                    payload: updatedPayload
                )
                existing.request = request
                existing.payload = updatedPayload
                applyEvictions(bookkeeping.touch(request.messageId))
                return
            }

            teardown(existing)
            entries.removeValue(forKey: request.messageId)
        }

        let warmingPayload = payload.withCheckoutAvailability(.warming)
        preparedPayloads.store(
            request: request,
            payload: warmingPayload
        )
        guard canMakeEntryWithNetworkRules(messageId: request.messageId) else {
            applyEvictions(bookkeeping.touch(request.messageId))
            return
        }
        let entry = makeEntry(
            key: key,
            request: request,
            payload: warmingPayload,
            message: message,
            senderEmail: request.senderEmail,
            width: width,
            html: html
        )
        entries[request.messageId] = entry
        applyEvictions(bookkeeping.touch(request.messageId))
    }

    /// Fire-and-forget warm for a message that is about to be opened (e.g. on tap). This prepares the
    /// wrapped original HTML for a later open without blocking synchronous UI code.
    func prewarmOnOpen(message: Message, width: CGFloat?) {
        guard acceptsAccountWork else { return }
        let generation = accountGeneration
        let taskID = UUID()
        let request = OriginalEmailWarmRequest(
            messageId: message.id,
            bodyStorageURI: message.bodyStorageURI,
            bodyText: message.bodyText,
            senderEmail: message.senderEmail,
            subject: message.subject
        )
        // A release while the warm is suspended (the chat closed, the app left) means the prepaint
        // after it must build nothing. The warm's own view-building step checks the same
        // generation; the prepaint did not, and built the released view anyway.
        let releaseGeneration = idleReleaseGeneration
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.prewarmTasks.removeValue(forKey: taskID) }
            guard self.isCurrentAccountGeneration(generation) else { return }
            await self.warm(request: request, message: message, width: width)
            guard self.isCurrentAccountGeneration(generation),
                  releaseGeneration == self.idleReleaseGeneration else { return }
            guard let prepared = self.preparedOpenArtifact(
                request: request,
                message: message,
                width: width
            ) else {
                return
            }
            self.prepaintAfterExplicitOpen(
                request: request,
                message: message,
                artifact: prepared.artifact,
                width: width ?? 0
            )
        }
        prewarmTasks[taskID] = task
    }

    // MARK: Checkout / checkin

    /// Returns the prepared wrapped original-email HTML that the full reader can display immediately,
    /// provided it still matches the current local source, inline CID availability, and target width.
    func preparedOpenArtifact(
        request: OriginalEmailWarmRequest,
        message: Message?,
        width: CGFloat?
    ) -> EmailReaderPreparedArtifact? {
        guard acceptsAccountWork else { return nil }
        guard let preparedEntry = preparedPayloads.entry(for: request.messageId) else {
            logOpenPayloadMiss(
                messageId: request.messageId,
                reason: "not_warmed"
            )
            return nil
        }

        let currentSourceSignature = currentSourceSignature(for: preparedEntry.payload, request: request)

        switch FullEmailOpenPayloadReuseValidator.decision(
            entryRequest: preparedEntry.request,
            currentRequest: request,
            payload: preparedEntry.payload,
            currentSourceSignature: currentSourceSignature
        ) {
        case .reusable:
            let availability = checkoutAvailability(
                for: request.messageId,
                payload: preparedEntry.payload,
                message: message,
                width: width
            )
            OriginalEmailTelemetry.log(
                event: "open_payload_hit",
                messageId: request.messageId,
                detail: [
                    "checkoutAvailability=\(availability.rawValue)",
                    "webViewAdoption=\(EmailReaderRenderingConfiguration.enablesOffscreenWebViewAdoption ? "enabled" : "disabled")"
                ].joined(separator: " ")
            )
            let metadata = message.map(EmailMetadataSnapshot.init(message:)) ?? EmailMetadataSnapshot(request: request)
            let artifact = preparedEntry.payload.artifact(
                metadata: metadata,
                message: message
            )
            return EmailReaderPreparedArtifact(
                artifact: artifact,
                checkoutAvailability: availability
            )
        case .staleSource(let currentSourceSignature):
            logOpenPayloadMiss(
                messageId: request.messageId,
                reason: "stale_source",
                detail: "currentSourceSignature=\(currentSourceSignature)"
            )
            invalidate(messageId: request.messageId)
            return nil
        case .missingCurrentHTMLSource:
            logOpenPayloadMiss(messageId: request.messageId, reason: "missing_current_html_source")
            invalidate(messageId: request.messageId)
            return nil
        case .wrapperInputsMismatch:
            logOpenPayloadMiss(messageId: request.messageId, reason: "wrapper_input_mismatch")
            invalidate(messageId: request.messageId)
            return nil
        }
    }

    /// The body's source signature now, for the prepared payload's reuse check. Reading it reads
    /// and hashes the whole body on the main actor (`currentHTMLSourceSignature`), so where the warm
    /// read the message file and that file's signature (a stat) is still the one the warm saw, the
    /// payload's own source signature is the answer (architecture review 2026-11,
    /// `web-content-rendering#4`). Any other signature, or none, means today's content check, and
    /// never reuse on its own: the content check decides.
    private func currentSourceSignature(
        for payload: FullEmailOpenPayload,
        request: OriginalEmailWarmRequest
    ) -> String? {
        if let warmedFileSignature = payload.messageFileSignature,
           payload.sourceLocation == .messageFile,
           loader.currentMessageFileSignature(messageId: request.messageId) == warmedFileSignature {
            return payload.sourceSignature
        }
        return loader.currentHTMLSourceSignature(
            messageId: request.messageId,
            bodyStorageURI: request.bodyStorageURI
        )
    }

    /// Returns a fully-painted pre-rendered WebView for the reader to display instantly, or `nil` if
    /// none matches the reader's exact content/width yet (then the reader uses the live render path).
    func checkout(
        messageId: String,
        sourceSignature: String?,
        wrappedHTML: String,
        message: Message?,
        width: CGFloat
    ) -> Checkout? {
        guard acceptsAccountWork else { return nil }
        guard canCheckoutActiveWebView(messageId: messageId) else {
            logCheckoutMiss(messageId: messageId, reason: "adoption_disabled")
            return nil
        }

        guard width > 1 else {
            logCheckoutMiss(messageId: messageId, reason: "missing_width")
            return nil
        }

        guard let sourceSignature else {
            logCheckoutMiss(messageId: messageId, reason: "missing_source_signature")
            return nil
        }

        guard let entry = entries[messageId] else {
            logCheckoutMiss(messageId: messageId, reason: "not_warmed")
            return nil
        }
        // The entry's key was made from its payload's tokens, so a reader showing the payload's
        // own HTML (the same string, compared in place of hashing it again on the main actor) has
        // the same fingerprint, and its key differs only where the source, the `cid:` availability
        // or the width does.
        guard entry.payload.html == wrappedHTML else {
            logCheckoutMiss(messageId: messageId, reason: "key_mismatch")
            return nil
        }
        let key = makePreRenderKey(
            messageId: messageId,
            sourceSignature: sourceSignature,
            payload: entry.payload,
            message: message,
            width: width
        )
        guard entry.key == key else {
            logCheckoutMiss(messageId: messageId, reason: "key_mismatch")
            return nil
        }
        guard isUsable(entry) else {
            logCheckoutMiss(messageId: messageId, reason: "network_rules_missing")
            if !entry.isCheckedOut {
                entries.removeValue(forKey: messageId)
                teardown(entry)
            }
            return nil
        }
        guard entry.didFinishInitialLoad else {
            logCheckoutMiss(messageId: messageId, reason: "still_warming")
            return nil
        }
        guard !entry.isCheckedOut else {
            logCheckoutMiss(messageId: messageId, reason: "checked_out")
            return nil
        }

        entry.isCheckedOut = true
        entry.cidHandler.message = message
        host.remove(entry.webView)
        applyEvictions(bookkeeping.touch(messageId))

        Log.diagnostic(
            .htmlPreview,
            level: .info,
            "FullEmailWebViewManager webview_checkout_hit message=\(messageId)",
            category: .ui
        )
        return Checkout(webView: entry.webView, cidHandler: entry.cidHandler)
    }

    /// Reclaims a previously checked-out WebView when the reader is dismissed, re-hosting it off-screen
    /// so a re-open is instant. Discards it if the pool no longer tracks it (evicted while displayed).
    func checkin(messageId: String, webView: WKWebView) -> Bool {
        guard acceptsAccountWork,
              let entry = entries[messageId],
              entry.webView === webView else {
            return false
        }
        guard !entry.isTerminated else {
            // A dead view is never re-hosted. Returning false has the reader scrub it as a reader
            // of its own (`scrubForAccountBoundary`), so it is dropped here with no teardown.
            entries.removeValue(forKey: messageId)
            return false
        }

        entry.isCheckedOut = false
        entry.cidHandler.message = nil
        entry.webView.navigationDelegate = entry.delegate
        entry.webView.onLayoutChange = nil
        entry.webView.resetScrollPosition()
        host.host(entry.webView, width: CGFloat(entry.key.widthBucket))
        applyEvictions(bookkeeping.touch(messageId))
        return entries[messageId] === entry
    }

    func discard(messageId: String, webView: WKWebView) {
        guard let entry = entries[messageId], entry.webView === webView else {
            return
        }
        entry.isTerminated = true
        entry.didFinishInitialLoad = false
        // The LRU slot stays: it is the prepared payload's too, which is kept.
        entries.removeValue(forKey: messageId)
        // Only a checked-out entry reaches here from the reader, and the reader keeps that view.
        // One still hosted off screen is the pool's alone to release.
        if !entry.isCheckedOut {
            teardown(entry)
        }
    }

    /// Keeps the web view of a reader that rendered an email live and has closed, so the next
    /// open of that email adopts it instead of rendering it again (architecture review 2026-11,
    /// `web-content-rendering#2`, step 4). Before, the open itself pre-rendered a second copy off
    /// screen while the live reader showed the first (`prepaintAfterExplicitOpen`, at each width the
    /// reader was laid out at): two renders, and two loads of every remote resource, for each
    /// open. The view the user saw is the pooled view now, so the adopted
    /// render is the live one by construction.
    ///
    /// The pool takes it only as it would have made it: for the message's current prepared
    /// payload (same source signature and the same wrapped HTML, which is what the next open's
    /// `preparedOpenArtifact` hands the reader, so its checkout key matches), with adoption on,
    /// account work open, and no checked-out entry for the message. An idle entry for the message
    /// is replaced. The reader's coordinator asks only for a view whose current content has been
    /// confirmed painted and needs no reload (`FullEmailReaderWebView.Coordinator`). The view gets
    /// the pool's own delegate, so a WebContent termination off screen drops it as for any pooled
    /// view, and it is torn down, released and scrubbed like one. A view the private-network rule
    /// list is not on is refused once the list is ready, as the pool would never hand one out
    /// (`isUsable`), and the entry records whether it is on (`Entry.hasNetworkRules`), as one the
    /// pool made does. Nothing is kept while the app is in the background on iOS
    /// (`isAppInBackground`): the background releases every idle view (`releaseIdleWebViews`), and
    /// a reader closed after it would otherwise leave one, with its WebContent process, for the
    /// whole suspension.
    ///
    /// No width is recorded for the remote-image fallback's re-warm, so a fallback for the message
    /// drops the kept view and prepares the payload again without building one
    /// (`handleRemoteImageFallbackDidWarm`); the next open renders live and hands its view over
    /// again. A recorded width would render the email again off
    /// screen, which fetches its remote images, open pixels included, while nobody looks at it:
    /// the reason no warm passes a width.
    func adoptClosedReaderWebView(
        messageId: String,
        sourceSignature: String,
        wrappedHTML: String,
        message: Message?,
        width: CGFloat,
        webView: LayoutAwareWKWebView,
        cidHandler: CIDSchemeHandler
    ) -> Bool {
        guard acceptsAccountWork,
              !isAppInBackground,
              EmailReaderRenderingConfiguration.enablesOffscreenWebViewAdoption,
              width > 1,
              let prepared = preparedPayloads.entry(for: messageId),
              prepared.payload.presentation == .html,
              prepared.payload.sourceSignature == sourceSignature,
              prepared.payload.html == wrappedHTML else {
            return false
        }
        let hasNetworkRules = networkRules.isAttached(to: webView.configuration.userContentController)
        guard hasNetworkRules || networkRules.state != .ready else {
            return false
        }
        if let existing = entries[messageId] {
            guard !existing.isCheckedOut else { return false }
            teardown(existing)
            entries.removeValue(forKey: messageId)
        }

        // From the prepared payload the guard above matched (same source signature and HTML), so
        // the key uses the fingerprint the warm worked out off the main actor and is the one the
        // next open's checkout builds.
        let key = makePreRenderKey(payload: prepared.payload, message: message, width: width)
        let delegate = WarmNavigationDelegate()
        let entry = Entry(
            key: key,
            request: prepared.request,
            payload: prepared.payload,
            webView: webView,
            cidHandler: cidHandler,
            delegate: delegate
        )
        entry.didFinishInitialLoad = true
        entry.hasNetworkRules = hasNetworkRules
        delegate.onFinish = { [weak self, weak entry] in
            self?.finalizeWarm(entry)
        }
        delegate.onTerminate = { [weak self, weak entry] in
            self?.handleWarmWebContentTermination(entry)
        }
        webView.navigationDelegate = delegate
        webView.onLayoutChange = nil
        cidHandler.message = nil
        webView.resetScrollPosition()
        host.host(webView, width: CGFloat(key.widthBucket))
        entries[messageId] = entry
        applyEvictions(bookkeeping.touch(messageId))
        return entries[messageId] === entry
    }

    // MARK: Invalidation

    func invalidate(messageId: String) {
        forgetRemoteImageFallbackWarmContext(messageId: messageId)
        preparedPayloads.remove(messageId)
        removeEntry(messageId: messageId)
    }

    /// Tears down every pooled web view the reader does not hold (architecture review 2026-11,
    /// `web-content-rendering#2`): called when the app enters the background on iOS
    /// (`AppBackgroundEventSource`) and when a chat leaves the screen (`ChatView`). Unlike
    /// `clear()`, the prepared payloads and their LRU slots stay, so a reopen still skips the
    /// HTML preparation and only renders live. The remembered warm widths are forgotten, or the
    /// remote-image fallback's re-warm would build the released view again, in the background
    /// too. A checked-out entry is the reader's and stays, and is re-hosted at its checkin as
    /// usual.
    func releaseIdleWebViews() {
        idleReleaseGeneration &+= 1
        for entry in entries.values where !entry.isCheckedOut {
            teardown(entry)
        }
        entries = entries.filter { $0.value.isCheckedOut }
        remoteImageFallbackBookkeeping.forgetWarmWidths()
    }

    func clear() {
        for entry in entries.values where !entry.isCheckedOut {
            teardown(entry)
        }
        entries = entries.filter { $0.value.isCheckedOut }
        preparedPayloads.removeAll()
        bookkeeping.removeAll()
        remoteImageFallbackBookkeeping.removeAllWarmContexts()
        remoteImageFallbackMessages.removeAll()
        for messageId in entries.keys {
            _ = bookkeeping.touch(messageId)
        }
    }

    /// Account transitions may discard even a currently checked-out reader:
    /// retaining it would keep the previous account's full HTML document alive
    /// after durable local cleanup has completed.
    func clearForAccountTransition() async {
        acceptsAccountWork = false
        accountGeneration &+= 1
        let tasks = Array(prewarmTasks.values)
        tasks.forEach { $0.cancel() }
        let sessions = openSessions.values.compactMap(\.value)
        openSessions.removeAll(keepingCapacity: false)
        let sessionSourceTasks = sessions.flatMap { $0.invalidateForAccountTransition() }
        let entryWebViews = entries.values.map(\.webView)

        for entry in entries.values {
            scrubForAccountTransition(entry)
        }
        entries.removeAll()
        preparedPayloads.removeAll()
        bookkeeping.removeAll()
        remoteImageFallbackBookkeeping.removeAllWarmContexts()
        remoteImageFallbackMessages.removeAll()

        await FullEmailReaderAccountBoundaryRegistry.shared.clearForAccountTransition(
            additionallyAwaiting: entryWebViews
        )

        for task in tasks {
            await task.value
        }
        _ = await withSoftTimeout(seconds: 1.0) {
            for task in sessionSourceTasks {
                _ = await task.value
            }
        }
        if !activeWarmOperations.isEmpty {
            await withCheckedContinuation { continuation in
                warmDrainWaiters.append(continuation)
            }
        }
        prewarmTasks.removeAll()
    }

    func reopenAccountWork() {
        // Reopen the process-wide reader registry before the pool's own guard.
        // If a leaked warm operation keeps the pool closed, registerOpenSession
        // already invalidates every newly created FullEmailOpenSession, so full
        // email stays unusable either way until relaunch — but the registry
        // must not stay latched with it: a closed registry would silently
        // scrub any future reader not gated by an open session, and this
        // manager is the registry's sole close/reopen owner (AuthSession
        // reaches the registry only through here), so nothing else could ever
        // reopen it.
        FullEmailReaderAccountBoundaryRegistry.shared.reopenAccountWork()
        guard activeWarmOperations.isEmpty else {
            Log.error(
                "Refusing to reopen the full-email pool while closed-account warm operations remain",
                category: .ui
            )
            return
        }
        accountGeneration &+= 1
        acceptsAccountWork = true
    }

    private func handleRemoteImageFallbackDidWarm(messageId: String) async {
        guard acceptsAccountWork else { return }
        let generation = accountGeneration
        remoteImageFallbackBookkeeping.markFallbackWarmed(messageId: messageId)
        let warmContext = remoteImageFallbackBookkeeping.warmContext(for: messageId)
        preparedPayloads.remove(messageId)
        removeEntry(messageId: messageId)
        await loader.invalidateWarmedOriginalEmailSource(messageId: messageId)
        guard isCurrentAccountGeneration(generation) else { return }

        guard let warmContext else {
            return
        }

        guard remoteImageFallbackBookkeeping.warmContext(for: messageId) == warmContext else {
            return
        }
        let message = remoteImageFallbackMessages[messageId]
        await warm(
            request: warmContext.request,
            message: message,
            width: warmContext.width
        )
    }

    // MARK: - Internals

    /// Keys are made from the payload's tokens and never from its HTML: hashing and `cid:`
    /// scanning the whole HTML ran on the main actor at each warm, open and checkout
    /// (architecture review 2026-11, `web-content-rendering#4`). Only the `cid:` availability is
    /// read here, from the view context's attachments, as before.
    /// A prepaint's payload for `artifact`. Where the prepared payload is for the same content
    /// (same source signature and the same HTML bytes, `ReaderContentFingerprint.hasSameUTF8`: for
    /// an artifact the prepared payload made, the same storage, compared at once), it takes that
    /// payload's fingerprint and `cid:` set,
    /// which the warm worked out off the main actor, and for a body read from the message file the
    /// file signature the warm took before its read: the payload the prepaint stores replaces the
    /// prepared one, and without it every re-open of the email ran the full content check again.
    /// Otherwise they are worked out here, once, and the payload carries no file signature.
    private func prepaintPayload(for artifact: EmailReaderArtifact, html: String) -> FullEmailOpenPayload {
        if let prepared = preparedPayloads.entry(for: artifact.messageID)?.payload,
           prepared.presentation == .html,
           prepared.sourceSignature == artifact.sourceSignature,
           ReaderContentFingerprint.hasSameUTF8(prepared.html, html) {
            return FullEmailOpenPayload(
                artifact: artifact,
                checkoutAvailability: .warming,
                htmlFingerprint: prepared.htmlFingerprint,
                referencedInlineContentIDs: prepared.referencedInlineContentIDs,
                messageFileSignature: prepared.sourceLocation == .messageFile
                    && artifact.sourceLocation == .messageFile
                    ? prepared.messageFileSignature
                    : nil
            )
        }
        return FullEmailOpenPayload(artifact: artifact, checkoutAvailability: .warming)
    }

    private func makePreRenderKey(
        messageId: String? = nil,
        sourceSignature: String? = nil,
        payload: FullEmailOpenPayload,
        message: Message?,
        width: CGFloat
    ) -> FullEmailWebViewPreRenderKey {
        let cidFingerprint = InlineCIDAttachmentAvailabilityFingerprint.fingerprint(
            referencedContentIDs: payload.referencedInlineContentIDs,
            message: message
        )
        return FullEmailWebViewPreRenderKey.make(
            messageId: messageId ?? payload.messageId,
            sourceSignature: sourceSignature ?? payload.sourceSignature,
            htmlFingerprint: payload.htmlFingerprint,
            cidAvailabilityFingerprint: cidFingerprint,
            width: width
        )
    }

    private func makePayload(
        request: OriginalEmailWarmRequest,
        warmed: WarmedOriginalEmailHTML,
        checkoutAvailability: FullEmailOpenPayload.CheckoutAvailability
    ) -> FullEmailOpenPayload {
        FullEmailOpenPayload(
            messageId: request.messageId,
            sourceSignature: warmed.sourceSignature,
            html: warmed.html,
            presentation: .html,
            sourceKind: warmed.sourceKind,
            sourceLocation: warmed.sourceLocation,
            hasHTMLSource: warmed.hasHTMLSource,
            checkoutAvailability: checkoutAvailability,
            htmlFingerprint: warmed.htmlFingerprint,
            referencedInlineContentIDs: warmed.referencedInlineContentIDs,
            messageFileSignature: warmed.messageFileSignature
        )
    }

    private func checkoutAvailability(
        for messageId: String,
        payload: FullEmailOpenPayload,
        message: Message?,
        width: CGFloat?
    ) -> FullEmailOpenPayload.CheckoutAvailability {
        guard let width,
              width > 1,
              canCheckoutActiveWebView(messageId: messageId),
              let entry = entries[messageId],
              isUsable(entry),
              entry.key == makePreRenderKey(payload: payload, message: message, width: width) else {
            return .warming
        }

        return entry.didFinishInitialLoad ? .ready : .warming
    }

    private func makeEntry(
        key: FullEmailWebViewPreRenderKey,
        request: OriginalEmailWarmRequest,
        payload: FullEmailOpenPayload,
        message: Message?,
        senderEmail: String?,
        width: CGFloat,
        html: String
    ) -> Entry {
        let cidHandler = CIDSchemeHandler(message: message)
        let configuration = FullInteractiveEmailWebView.makeConfiguration(
            cidHandler: cidHandler,
            networkRules: networkRules
        )
        let webView = LayoutAwareWKWebView(
            frame: CGRect(x: 0, y: 0, width: width, height: host.preferredHeight()),
            configuration: configuration
        )
        FullInteractiveEmailWebView.applySettings(to: webView)
        FullInteractiveEmailWebView.applyBackgroundAppearance(to: webView)

        let delegate = WarmNavigationDelegate()
        webView.navigationDelegate = delegate
        let entry = Entry(
            key: key,
            request: request,
            payload: payload,
            webView: webView,
            cidHandler: cidHandler,
            delegate: delegate
        )
        entry.hasNetworkRules = networkRules.isAttached(to: configuration.userContentController)
        delegate.onFinish = { [weak self, weak entry] in
            self?.finalizeWarm(entry)
        }
        delegate.onTerminate = { [weak self, weak entry] in
            self?.handleWarmWebContentTermination(entry)
        }

        host.host(webView, width: width)
        webView.loadHTMLString(
            html,
            baseURL: FullInteractiveEmailWebView.baseURL(message: message, senderEmail: senderEmail)
        )
        return entry
    }

    /// Whether the pool may make a view now: not while the private-network rule list compiles.
    /// A view made then would load its email with nothing refusing loopback and LAN hosts, and a
    /// reader that adopted it would show it as it is. The payload is kept; the next warm or
    /// prepaint of the message makes the view. Nothing waits for the list here: an await inside a
    /// warm's counted operation would hold a sign-out's drain on WebKit.
    private func canMakeEntryWithNetworkRules(messageId: String) -> Bool {
        guard networkRules.permitsLoading else {
            networkRules.prepare()
            Log.diagnostic(
                .htmlPreview,
                level: .info,
                "FullEmailWebViewManager prerender_skipped message=\(Log.hashIdentifier(messageId)) reason=network_rules_pending",
                category: .ui
            )
            return false
        }
        return true
    }

    /// A view may be handed out unless it was made without the private-network rule list and the
    /// list is ready now: the review's rule is to never adopt a pooled view warmed without it. While
    /// the list stays unavailable, a view made without it is as good as any other.
    private func isUsable(_ entry: Entry) -> Bool {
        entry.hasNetworkRules || networkRules.state != .ready
    }

    private func canCheckoutActiveWebView(messageId: String) -> Bool {
        EmailReaderRenderingConfiguration.enablesOffscreenWebViewAdoption && entries[messageId] != nil
    }

    /// Marks a warmed instance ready only after forcing a render pass. `WKNavigationDelegate.didFinish`
    /// fires on load completion, not paint completion; taking a snapshot guarantees the content has
    /// actually been rasterized, so adopting it into the on-screen reader composites an already-painted
    /// view with no first-paint flash. Snapshot errors are non-fatal — the content still loaded.
    private func finalizeWarm(_ entry: Entry?) {
        guard let entry, !entry.didFinishInitialLoad, !entry.isTerminated else {
            return
        }

        let bounds = entry.webView.bounds
        guard bounds.width > 1, bounds.height > 1 else {
            entry.didFinishInitialLoad = true
            return
        }

        entry.webView.layoutIfNeeded()
        let configuration = WKSnapshotConfiguration()
        configuration.rect = bounds
        entry.webView.takeSnapshot(with: configuration) { [weak entry] _, _ in
            // A snapshot error is non-fatal for a live view, but one the process died under is not
            // a paint: a terminated entry stays not ready.
            guard let entry, !entry.isTerminated else { return }
            entry.didFinishInitialLoad = true
        }
    }

    /// A pooled view's WebContent process died while the pool's own delegate held it (warming, or
    /// warm and idle off screen). The entry is dropped so it is never handed out as ready, and so a
    /// warm that never finished cannot block the next warm of that message, which keeps a same-key
    /// entry. Nothing is warmed again here: a warm is new account work, made only by a caller that
    /// captured the account generation (`warm`, `prepaintAfterExplicitOpen`). A row's warm builds
    /// no web view (`warmVisibleRow`), so a pooled view that died comes back only at the message's
    /// next open. The prepared payload and its LRU slot are kept.
    ///
    /// A checked-out entry is the reader's, which is then the view's delegate and drops it through
    /// `discard`; one marked here only because it was checked out at the time is dropped by
    /// `checkin`.
    private func handleWarmWebContentTermination(_ entry: Entry?) {
        guard let entry else { return }
        entry.isTerminated = true
        entry.didFinishInitialLoad = false
        let messageId = entry.key.messageId
        Log.warning(
            "Pooled full-email WebContent process terminated messageId=\(Log.hashIdentifier(messageId)) checkedOut=\(entry.isCheckedOut)",
            category: .ui
        )
        guard entries[messageId] === entry, !entry.isCheckedOut else {
            return
        }
        entries.removeValue(forKey: messageId)
        teardown(entry)
    }

    private func applyEvictions(_ evicted: [String]) {
        for messageId in evicted {
            preparedPayloads.remove(messageId)
            forgetRemoteImageFallbackWarmContext(messageId: messageId)
            guard let entry = entries.removeValue(forKey: messageId) else {
                continue
            }
            // A checked-out instance is owned by the reader; just drop our reference (it will be
            // discarded on checkin since we no longer track it).
            if !entry.isCheckedOut {
                teardown(entry)
            }
        }
    }

    @discardableResult
    private func removeEntry(messageId: String) -> Entry? {
        bookkeeping.remove(messageId)
        guard let entry = entries.removeValue(forKey: messageId) else {
            return nil
        }
        if !entry.isCheckedOut {
            teardown(entry)
        }
        return entry
    }

    /// Ordinary teardown deliberately skips the blank-document navigation: it
    /// only ever releases pool-owned, non-checked-out entries, where the pool
    /// holds the last strong reference and the WebView deallocates with its
    /// content. Account transitions route through scrubForAccountTransition,
    /// which alone pays the blank-load.
    private func teardown(_ entry: Entry) {
        // Fail closed if a future caller breaks the non-checked-out contract:
        // a checked-out entry may be externally retained, so releasing it
        // without the blank-load would leave its DOM resident.
        guard !entry.isCheckedOut else {
            scrubForAccountTransition(entry)
            return
        }
        prepareForTeardown(entry)
        host.remove(entry.webView)
    }

    /// A checked-out reader may still retain this WKWebView after the pool
    /// drops its entry. Replace the old account's live DOM immediately so a
    /// later SwiftUI dismantle/checkin cannot leave that content resident.
    private func scrubForAccountTransition(_ entry: Entry) {
        prepareForTeardown(entry)
        entry.webView.loadHTMLString("", baseURL: URL(string: "about:blank"))
        host.remove(entry.webView)
    }

    private func prepareForTeardown(_ entry: Entry) {
        entry.webView.stopLoading()
        entry.webView.navigationDelegate = nil
        entry.webView.onLayoutChange = nil
        entry.cidHandler.message = nil
    }

    private func rememberRemoteImageFallbackWarmContext(
        request: OriginalEmailWarmRequest,
        message: Message?,
        width: CGFloat?
    ) {
        remoteImageFallbackBookkeeping.rememberWarmContext(request: request, width: width)
        if let message {
            remoteImageFallbackMessages[request.messageId] = message
        } else {
            remoteImageFallbackMessages.removeValue(forKey: request.messageId)
        }
    }

    private func forgetRemoteImageFallbackWarmContext(messageId: String) {
        remoteImageFallbackBookkeeping.removeWarmContext(messageId: messageId)
        remoteImageFallbackMessages.removeValue(forKey: messageId)
    }

    private func logOpenPayloadMiss(
        messageId: String,
        reason: String,
        detail: String? = nil
    ) {
        OriginalEmailTelemetry.log(
            event: "open_payload_miss",
            messageId: messageId,
            detail: [detail, "reason=\(reason)"].compactMap { $0 }.joined(separator: " ")
        )
    }

    private func logCheckoutMiss(messageId: String, reason: String) {
        Log.diagnostic(
            .htmlPreview,
            level: .info,
            "FullEmailWebViewManager webview_checkout_miss message=\(messageId) reason=\(reason)",
            category: .ui
        )
    }

    private func isCurrentAccountGeneration(_ generation: UInt64) -> Bool {
        acceptsAccountWork && generation == accountGeneration
    }

    private func finishWarmOperation(_ id: UUID) {
        activeWarmOperations.remove(id)
        guard activeWarmOperations.isEmpty, !warmDrainWaiters.isEmpty else {
            return
        }
        let waiters = warmDrainWaiters
        warmDrainWaiters.removeAll(keepingCapacity: false)
        waiters.forEach { $0.resume() }
    }

    // Test seams.
    var trackedMessageIdsForTesting: Set<String> {
        Set(entries.keys).union(preparedPayloads.messageIds)
    }

    func hasPreparedPayloadForTesting(messageId: String) -> Bool {
        preparedPayloads.entry(for: messageId) != nil
    }

    func hasRemoteImageFallbackWarmContextForTesting(messageId: String) -> Bool {
        remoteImageFallbackBookkeeping.warmContext(for: messageId) != nil
    }

    func isWarmedForTesting(messageId: String) -> Bool {
        entries[messageId]?.didFinishInitialLoad == true
    }

    func hasPrerenderedWebViewEntryForTesting(messageId: String) -> Bool {
        entries[messageId] != nil
    }

    func webViewForTesting(messageId: String) -> LayoutAwareWKWebView? {
        entries[messageId]?.webView
    }

    func markInitialLoadFinishedForTesting(messageId: String) {
        entries[messageId]?.didFinishInitialLoad = true
    }

    var acceptsAccountWorkForTesting: Bool {
        acceptsAccountWork
    }

    var activeWarmOperationCountForTesting: Int {
        activeWarmOperations.count
    }

    func beginWarmOperationForTesting() -> UUID {
        let id = UUID()
        activeWarmOperations.insert(id)
        return id
    }

    func finishWarmOperationForTesting(_ id: UUID) {
        finishWarmOperation(id)
    }

    /// Awaits every `prewarmOnOpen` task in flight.
    func waitForPrewarmTasksForTesting() async {
        for task in Array(prewarmTasks.values) {
            await task.value
        }
    }
}

// MARK: - Warm navigation delegate

/// Minimal navigation delegate used while a WebView is pre-rendering off-screen. It only needs to
/// allow the initial load and report first paint; link handling is the live coordinator's job once
/// the instance is adopted (the off-screen instance is non-interactive).
@MainActor
private final class WarmNavigationDelegate: NSObject, WKNavigationDelegate {
    var onFinish: (() -> Void)?
    var onTerminate: (() -> Void)?

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        onFinish?()
    }

    /// Implementing this is what keeps WebKit from reloading a dead view by itself, which for a
    /// load still in progress fetched its base URL, the sender's site, from the network (measured
    /// on the iOS 27.0 simulator; see `FullEmailReaderWebView.Coordinator`). The pool drops the
    /// entry and reloads nothing.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        onTerminate?()
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        switch FullInteractiveEmailWebView.navigationDecision(
            navigationType: navigationAction.navigationType,
            url: navigationAction.request.url
        ) {
        case .allow:
            decisionHandler(.allow)
        case .cancel, .blockedPrivateNetwork, .openExternally:
            decisionHandler(.cancel)
        }
    }
}
