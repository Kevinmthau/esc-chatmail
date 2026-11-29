import Foundation
#if canImport(UIKit)
import UIKit
#endif
import WebKit

// `LayoutAwareWKWebView` and the pool's `OffscreenWebViewHost` live in `esc-chatmail/Platform/`,
// because their UIKit and AppKit versions differ.

// MARK: - Shared full-interactive configuration / navigation policy

/// Configuration, settings, and navigation policy for the full original-email WebView.
///
/// Factored out so the live `FullEmailReaderWebView` and the pre-rendered `FullEmailWebViewManager`
/// produce byte-identical renders. If they diverged, a pre-rendered instance would re-layout (and
/// flash) the moment it was adopted into the full-view reader, defeating the point of warming.
enum FullInteractiveEmailWebView {
    /// Builds the `WKWebViewConfiguration` for full original-email rendering.
    ///
    /// The private-network rule list is attached here when it is compiled, so the reader and the
    /// pool get it together and an adopted view renders as a live one would. While it compiles,
    /// the pool pre-renders nothing and the reader's coordinator attaches it before its first load
    /// (`EmailWebContentNetworkRules`).
    @MainActor
    static func makeConfiguration(
        cidHandler: CIDSchemeHandler,
        networkRules: EmailWebContentNetworkRules? = nil
    ) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        (networkRules ?? .shared).attach(to: configuration.userContentController)
        // Register cid: scheme handler for inline attachments.
        configuration.setURLSchemeHandler(cidHandler, forURLScheme: "cid")
        configuration.applyFullReaderMediaAndDataDetectorSettings()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.allowsAirPlayForMediaPlayback = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        return configuration
    }

    /// Applies full-interactive WebView settings: scroll insets, forced-light trait (preserve authored
    /// colors), mobile user agent (trigger responsive media queries), and no minimum font size.
    static func applySettings(to webView: WKWebView) {
        // Match Apple Mail's WebView behavior.
        webView.applyFullReaderScrollInsets()
        // Full original emails force a light trait environment to preserve the author's intended
        // presentation instead of opting the document into app dark mode.
        webView.applyInterfaceStyle(.light)
        // Use mobile user agent to trigger responsive media queries.
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148"
        // Prevent automatic font size adjustment that can break layouts.
        webView.configuration.preferences.minimumFontSize = 0
    }

    /// Applies the opaque/background appearance for the forced-light original-email surface.
    static func applyBackgroundAppearance(to webView: WKWebView) {
        webView.applyInterfaceStyle(.light)
        let theme = HTMLDisplayWrapper.theme(isDarkMode: false, displayPurpose: .original)
        let backgroundColor = PlatformColor(hex: theme.backgroundColorHex) ?? .systemBackground
        webView.applyNativeBackgroundColor(backgroundColor)
    }

    /// Sender-domain base URL so CDN images relying on Referer (e.g. Beehiiv hotlink protection) load.
    static func baseURL(message: Message?, senderEmail: String?) -> URL {
        EmailSenderBaseURLResolver.baseURL(from: message?.senderEmail ?? senderEmail)
            ?? URL(string: "about:blank")!
    }

    // MARK: Navigation policy (pure, shared, unit-testable)

    enum NavigationDecision: Equatable {
        /// Permit the navigation (initial/resource loads, reloads, data-detector taps, form posts).
        case allow
        /// Cancel without side effects (malformed/about:blank URLs, unsupported schemes).
        case cancel
        /// Cancel a link to a private/reserved host. Carries the URL so the caller can log the block;
        /// the decision stays pure (no logging here) and the side effect lives with the caller.
        case blockedPrivateNetwork(URL)
        /// Cancel in-WebView and hand the link to the system browser instead.
        case openExternally(URL)
    }

    private enum ExternalLinkResolution {
        case open(URL)
        case cancel
    }

    private enum AmazonSESTrackingDestination {
        case notTrackingURL
        case destination(URL)
        case blockedDestination
    }

    /// Pure navigation decision for the full-interactive WebView, shared by the live `Coordinator`
    /// (which performs the side effects — opening external URLs, logging blocked links) and the
    /// off-screen `WarmNavigationDelegate` (which has no side effects — it permits the `.allow` cases
    /// and cancels the link-opening and blocked-link cases). Keeping the decision pure lets it be
    /// unit-tested without WebKit. An `.other` or `.reload` navigation to a private host is
    /// refused (`EmailDocumentNavigationGuard`).
    static func navigationDecision(
        navigationType: WKNavigationType,
        url: URL?
    ) -> NavigationDecision {
        // Screen dangerous/unsupported schemes first, for every navigation type, so a
        // javascript:/vbscript:/file: URL can never load — not even disguised as an .other or
        // .reload navigation (e.g. a scripted location change). The document's own initial
        // `loadHTMLString` navigation arrives as .other with an about:/base-URL scheme, which is not
        // screened here, so the initial load still proceeds. Note: "cid" is NOT blocked — it is
        // handled by CIDSchemeHandler.
        if let url {
            if isUnsupportedNavigationURL(url) {
                return .cancel
            }
        }

        // Full original emails are read-only: never submit (or resubmit) a form from email content.
        if navigationType == .formSubmitted || navigationType == .formResubmitted {
            return .cancel
        }

        // Nothing in the app goes back or forward, and every document the reader shows is one the
        // app loaded itself, so a back-forward navigation could only return to a page the app did
        // not load. It is not what WebKit's own reload after a WebContent termination looked like
        // (that arrived as .other at the base URL, and only the termination handlers stop it).
        if navigationType == .backForward {
            return .cancel
        }

        // Allow the initial document load, resource loads, and reloads. This is critical for
        // loadHTMLString with an about:blank/base-URL baseURL, which arrives as .other.
        if navigationType == .other || navigationType == .reload {
            if let url, EmailDocumentNavigationGuard.refusesAutomaticNavigation(to: url) {
                return .blockedPrivateNetwork(url)
            }
            return .allow
        }

        if let url {
            let urlString = url.absoluteString
            // Block obviously malformed URLs.
            if urlString.isEmpty || urlString == "about:blank" {
                return .cancel
            }
        }

        // Handle link clicks.
        if navigationType == .linkActivated, let url {
            let externalURL: URL
            switch externalLinkResolution(for: url) {
            case .open(let resolvedURL):
                externalURL = resolvedURL
            case .cancel:
                return .cancel
            }
            let scheme = externalURL.scheme?.lowercased() ?? ""
            if scheme == "x-apple-data-detectors" {
                return .allow
            }
            if isUnsupportedNavigationURL(externalURL) {
                return .cancel
            }
            if scheme == "http" || scheme == "https",
               PrivateNetworkAddressDetector.isPrivateOrReserved(externalURL) {
                return .blockedPrivateNetwork(externalURL)
            }
            return .openExternally(externalURL)
        }

        return .allow
    }

    /// The one log line for a `.blockedPrivateNetwork` link. It is a side effect of the callers, not
    /// of the pure decision: the WebView reader's coordinator and the plain-text reader's link action
    /// (`View.opensEmailTextLinksWithReaderPolicy()`) both log through it.
    static func logBlockedPrivateNetworkLink(_ url: URL) {
        Log.warning("Blocked private/reserved email link: \(Log.redact(url: url))", category: .ui)
    }

    private static func isUnsupportedNavigationURL(_ url: URL) -> Bool {
        EmailNavigationSchemeScreen.refuses(url)
    }

    private static func externalLinkResolution(for url: URL) -> ExternalLinkResolution {
        switch amazonSESTrackingDestination(from: url) {
        case .notTrackingURL:
            return .open(url)
        case .destination(let destination):
            return .open(destination)
        case .blockedDestination:
            return .cancel
        }
    }

    private static func amazonSESTrackingDestination(from url: URL) -> AmazonSESTrackingDestination {
        guard isAmazonSESTrackingHost(url.host) else {
            return .notTrackingURL
        }

        // Split the percent-encoded path and decode each segment, rather than reading
        // `url.pathComponents`. The destination is one segment with its slashes encoded
        // (`https:%2F%2Fhost%2Fpath`), and `pathComponents` keeps it whole only for a URL Swift
        // parsed itself. For a URL bridged from `NSURL`, which is what
        // `WKNavigationAction.request.url` and the plain-text reader's `NSDataDetector` hand over,
        // it decodes the path before splitting it (measured on the iOS 27.0 simulator). The segment
        // after `L0` then read `https:`, so every real tracking link was blocked as a host-less
        // private link while the tests, which built their URLs with `URL(string:)`, passed.
        let segments = url.path(percentEncoded: true)
            .split(separator: "/")
            .map { $0.removingPercentEncoding }
        guard let trackingMarkerIndex = segments.firstIndex(of: "L0") else {
            return .notTrackingURL
        }

        let destinationIndex = segments.index(after: trackingMarkerIndex)
        guard destinationIndex < segments.endIndex,
              let destinationString = segments[destinationIndex],
              let destination = URL(string: destinationString) else {
            return .blockedDestination
        }

        guard EmailLinkSchemePolicy.allowsAmazonSESDestination(destination) else {
            return .blockedDestination
        }

        return .destination(destination)
    }

    private static func isAmazonSESTrackingHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else {
            return false
        }

        return host == "awstrack.me" || host.hasSuffix(".awstrack.me")
    }
}

enum EmailReaderRenderingConfiguration {
    static var enablesPreparedHTMLWarmup: Bool {
        true
    }

    static var enablesOffscreenWebViewAdoption: Bool {
        FullEmailWebViewAdoptionPolicy.allowsPrerenderedWebViewAdoption
    }
}

// MARK: - Pre-render key

/// Identifies a pre-rendered full-email WebView. A checkout only succeeds when the reader's content
/// matches the warmed content exactly — same source signature, same wrapped HTML, same
/// inline-attachment availability, and same render width — so an adopted instance never has to
/// re-layout.
struct FullEmailWebViewPreRenderKey: Hashable, Sendable {
    let messageId: String
    let sourceSignature: String
    let htmlFingerprint: String
    let cidAvailabilityFingerprint: String
    let widthBucket: Int

    static func make(
        messageId: String,
        sourceSignature: String,
        wrappedHTML: String,
        cidAvailabilityFingerprint: String,
        width: CGFloat
    ) -> FullEmailWebViewPreRenderKey {
        make(
            messageId: messageId,
            sourceSignature: sourceSignature,
            htmlFingerprint: ReaderContentFingerprint.make(wrappedHTML),
            cidAvailabilityFingerprint: cidAvailabilityFingerprint,
            width: width
        )
    }

    /// With the wrapped HTML's fingerprint already computed (`FullEmailOpenPayload.htmlFingerprint`).
    static func make(
        messageId: String,
        sourceSignature: String,
        htmlFingerprint: String,
        cidAvailabilityFingerprint: String,
        width: CGFloat
    ) -> FullEmailWebViewPreRenderKey {
        FullEmailWebViewPreRenderKey(
            messageId: messageId,
            sourceSignature: sourceSignature,
            htmlFingerprint: htmlFingerprint,
            cidAvailabilityFingerprint: cidAvailabilityFingerprint,
            widthBucket: Int(width.rounded())
        )
    }
}

// MARK: - Full-email open payload

struct FullEmailOpenPayload: Equatable, Sendable {
    enum CheckoutAvailability: String, Sendable {
        case ready
        case warming
    }

    let messageId: String
    let sourceSignature: String
    let html: String
    let presentation: OriginalEmailSource.Presentation
    let sourceKind: CanonicalEmailSourceKind
    let sourceLocation: CanonicalEmailSourceLocation
    let hasHTMLSource: Bool
    let checkoutAvailability: CheckoutAvailability
    /// `html`'s `ReaderContentFingerprint` and its referenced `cid:` Content-IDs, which every key,
    /// the checkout and the reader artifact's render signature are built from. A warm passes the
    /// ones it computed off the main actor (`WarmedOriginalEmailHTML`); otherwise they are computed
    /// once here, never again per key.
    let htmlFingerprint: String
    let referencedInlineContentIDs: Set<String>
    /// The message file's signature the warm saw before reading the body
    /// (`WarmedOriginalEmailHTML.messageFileSignature`); nil for any other source or a payload
    /// built from an artifact.
    let messageFileSignature: String?

    init(
        messageId: String,
        sourceSignature: String,
        html: String,
        presentation: OriginalEmailSource.Presentation,
        sourceKind: CanonicalEmailSourceKind,
        sourceLocation: CanonicalEmailSourceLocation,
        hasHTMLSource: Bool,
        checkoutAvailability: CheckoutAvailability,
        htmlFingerprint: String? = nil,
        referencedInlineContentIDs: Set<String>? = nil,
        messageFileSignature: String? = nil
    ) {
        self.messageId = messageId
        self.sourceSignature = sourceSignature
        self.html = html
        self.presentation = presentation
        self.sourceKind = sourceKind
        self.sourceLocation = sourceLocation
        self.hasHTMLSource = hasHTMLSource
        self.checkoutAvailability = checkoutAvailability
        self.htmlFingerprint = htmlFingerprint ?? ReaderContentFingerprint.make(html)
        self.referencedInlineContentIDs = referencedInlineContentIDs
            ?? InlineCIDAttachmentAvailabilityFingerprint.referencedInlineContentIDs(in: html)
        self.messageFileSignature = messageFileSignature
    }

    var originalEmailSource: OriginalEmailSource {
        OriginalEmailSource(
            presentation: presentation,
            html: presentation == .html ? html : nil,
            plainText: nil,
            sourceKind: sourceKind,
            sourceLocation: sourceLocation,
            sourceSignature: sourceSignature,
            hasHTMLSource: hasHTMLSource
        )
    }

    func withCheckoutAvailability(_ checkoutAvailability: CheckoutAvailability) -> FullEmailOpenPayload {
        FullEmailOpenPayload(
            messageId: messageId,
            sourceSignature: sourceSignature,
            html: html,
            presentation: presentation,
            sourceKind: sourceKind,
            sourceLocation: sourceLocation,
            hasHTMLSource: hasHTMLSource,
            checkoutAvailability: checkoutAvailability,
            htmlFingerprint: htmlFingerprint,
            referencedInlineContentIDs: referencedInlineContentIDs,
            messageFileSignature: messageFileSignature
        )
    }

    /// `htmlFingerprint` and `referencedInlineContentIDs` are the artifact body's, when the caller
    /// already has them (a prepared payload for the same content); without them they are worked
    /// out here. `messageFileSignature` is the prepared payload's for the same content, or nil.
    init(
        artifact: EmailReaderArtifact,
        checkoutAvailability: CheckoutAvailability,
        htmlFingerprint: String? = nil,
        referencedInlineContentIDs: Set<String>? = nil,
        messageFileSignature: String? = nil
    ) {
        self.messageId = artifact.messageID
        self.sourceSignature = artifact.sourceSignature
        switch artifact.body {
        case .html(let html):
            self.html = html
        case .plainText:
            self.html = ""
        }
        self.presentation = .html
        self.sourceKind = artifact.sourceKind
        self.sourceLocation = artifact.sourceLocation
        self.hasHTMLSource = artifact.hasHTMLSource
        self.checkoutAvailability = checkoutAvailability
        self.htmlFingerprint = htmlFingerprint ?? ReaderContentFingerprint.make(html)
        self.referencedInlineContentIDs = referencedInlineContentIDs
            ?? InlineCIDAttachmentAvailabilityFingerprint.referencedInlineContentIDs(in: html)
        self.messageFileSignature = messageFileSignature
    }

    func artifact(
        metadata: EmailMetadataSnapshot,
        message: Message?,
        producedAt: Date = Date()
    ) -> EmailReaderArtifact {
        EmailReaderArtifact(
            messageID: messageId,
            sourceSignature: sourceSignature,
            body: .html(html),
            bodyFingerprint: htmlFingerprint,
            metadata: metadata,
            inlineAttachmentAvailabilitySignature: InlineCIDAttachmentAvailabilityFingerprint.fingerprint(
                referencedContentIDs: referencedInlineContentIDs,
                message: message
            ),
            sourceKind: sourceKind,
            sourceLocation: sourceLocation,
            hasHTMLSource: hasHTMLSource,
            producedAt: producedAt
        )
    }
}

enum FullEmailOpenPayloadReuseDecision: Equatable {
    case reusable
    case missingCurrentHTMLSource
    case staleSource(currentSourceSignature: String)
    case wrapperInputsMismatch
}

enum FullEmailWebViewAdoptionPolicy {
    // Legacy opt-in flags. Adoption is now on by default, so these are retained only as no-ops for
    // backward compatibility; nothing reads them.
    static let enableLaunchArgument = "-ESCEnableFullEmailWebViewAdoption"
    static let enableEnvironmentKey = "ESC_ENABLE_FULL_EMAIL_WEBVIEW_ADOPTION"
    static let disableLaunchArgument = "-ESCDisableFullEmailWebViewAdoption"
    static let disableEnvironmentKey = "ESC_DISABLE_FULL_EMAIL_WEBVIEW_ADOPTION"

    // Backward-compatible aliases for the now-no-op enable flags.
    static let launchArgument = enableLaunchArgument
    static let environmentKey = enableEnvironmentKey

    static var allowsPrerenderedWebViewAdoption: Bool {
        isEnabled(
            arguments: ProcessInfo.processInfo.arguments,
            environment: ProcessInfo.processInfo.environment
        )
    }

    static var explicitlyDisablesPrerenderedWebViewAdoption: Bool {
        isExplicitlyDisabled(
            arguments: ProcessInfo.processInfo.arguments,
            environment: ProcessInfo.processInfo.environment
        )
    }

    static func isEnabled(arguments: [String], environment: [String: String]) -> Bool {
        // Adoption is on by default; only the explicit kill switch
        // (`-ESCDisableFullEmailWebViewAdoption` / `ESC_DISABLE_FULL_EMAIL_WEBVIEW_ADOPTION=1`)
        // disables it. The legacy enable flags (`enableLaunchArgument` / `enableEnvironmentKey`) are
        // retained as no-ops for backward compatibility.
        !isExplicitlyDisabled(arguments: arguments, environment: environment)
    }

    static func isExplicitlyDisabled(arguments: [String], environment: [String: String]) -> Bool {
        arguments.contains(disableLaunchArgument) || isEnabledEnvironmentValue(environment[disableEnvironmentKey])
    }

    private static func isEnabledEnvironmentValue(_ value: String?) -> Bool {
        guard let value else {
            return false
        }
        return value == "1"
    }
}

private struct OriginalEmailWarmWrapperInputs: Equatable {
    let bodyTextFingerprint: String
    let senderEmail: String?
    let subject: String?

    init(request: OriginalEmailWarmRequest) {
        self.bodyTextFingerprint = Self.canonicalBodyTextFingerprint(for: request.bodyText)
        self.senderEmail = Self.normalized(request.senderEmail)
        self.subject = Self.normalized(request.subject)
    }

    private static func canonicalBodyTextFingerprint(for text: String?) -> String {
        guard let normalizedText = CanonicalEmailContentLoader.normalizedMeaningfulPlainText(from: text) else {
            return "nil"
        }

        return fingerprint(for: normalizedText)
    }

    private static func fingerprint(for text: String) -> String {
        StableFingerprint.sha256Prefix(text)
    }

    private static func normalized(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return nil
        }
        return text
    }
}

/// Whether a prepared payload may be handed to the reader. There is no key check: the stored key is
/// made from the payload's own source signature and HTML, so a key recomputed from the payload
/// always matched it, and computing it hashed the whole HTML on the main actor at every open
/// (architecture review 2026-11, `web-content-rendering#4`).
enum FullEmailOpenPayloadReuseValidator {
    static func decision(
        entryRequest: OriginalEmailWarmRequest,
        currentRequest: OriginalEmailWarmRequest,
        payload: FullEmailOpenPayload,
        currentSourceSignature: String?
    ) -> FullEmailOpenPayloadReuseDecision {
        if let currentSourceSignature {
            if currentSourceSignature != payload.sourceSignature {
                return .staleSource(currentSourceSignature: currentSourceSignature)
            }
        } else if payload.presentation == .html {
            return .missingCurrentHTMLSource
        }

        // The same raw request has the same wrapper inputs; only a request that differs is
        // normalized (its body text trimmed, folded and hashed) to see whether the difference
        // matters.
        guard entryRequest != currentRequest else {
            return .reusable
        }
        let entryWrapperInputs = OriginalEmailWarmWrapperInputs(request: entryRequest)
        let currentWrapperInputs = OriginalEmailWarmWrapperInputs(request: currentRequest)
        guard entryWrapperInputs == currentWrapperInputs else {
            return .wrapperInputsMismatch
        }

        return .reusable
    }
}

struct FullEmailAccountWorkGeneration: Equatable, Sendable {
    fileprivate let value: UInt64
}

@MainActor
protocol FullEmailOpening: AnyObject {
    func captureAccountWorkGeneration() -> FullEmailAccountWorkGeneration?

    func registerOpenSession(_ session: FullEmailOpenSession)

    func preparedOpenArtifact(
        request: OriginalEmailWarmRequest,
        message: Message?,
        width: CGFloat?
    ) -> EmailReaderPreparedArtifact?

    func prepaintAfterExplicitOpen(
        request: OriginalEmailWarmRequest,
        message: Message,
        artifact: EmailReaderArtifact,
        width: CGFloat
    )

    func prepaintAfterExplicitOpen(
        request: OriginalEmailWarmRequest,
        message: Message,
        artifact: EmailReaderArtifact,
        width: CGFloat,
        expectedAccountGeneration: FullEmailAccountWorkGeneration?
    )

    func warm(request: OriginalEmailWarmRequest, message: Message?, width: CGFloat?) async

    func prewarmOnOpen(message: Message, width: CGFloat?)

    func releaseIdleWebViews()
}

extension FullEmailOpening {
    /// The warm a chat row asks for while it is on screen: the prepared HTML only, never an
    /// off-screen `WKWebView` (architecture review 2026-11, `security-privacy#3`). A web view
    /// loads every remote resource the original names, its open pixels included, because the
    /// original is prepared with `.preferHTML`, which skips the tracking-pixel pass the preview
    /// runs, and the CSP has no `img-src`. Pre-rendered for every rich row that rested on screen
    /// for 200 ms, it told senders that the user had read mail the user only scrolled past.
    /// The pool's web views are the reader's own: the first open of an email renders it live, and
    /// the reader hands that view to the pool as it closes (`adoptClosedReaderWebView`), so a
    /// reopen is still adopted.
    ///
    /// Deliberately an extension method and not a requirement, so no conformer can give it a width.
    func warmVisibleRow(request: OriginalEmailWarmRequest, message: Message?) async {
        await warm(request: request, message: message, width: nil)
    }
}

extension FullEmailOpening {
    func captureAccountWorkGeneration() -> FullEmailAccountWorkGeneration? { nil }

    func registerOpenSession(_ session: FullEmailOpenSession) {}

    func prepaintAfterExplicitOpen(
        request: OriginalEmailWarmRequest,
        message: Message,
        artifact: EmailReaderArtifact,
        width: CGFloat
    ) {}

    func prepaintAfterExplicitOpen(
        request: OriginalEmailWarmRequest,
        message: Message,
        artifact: EmailReaderArtifact,
        width: CGFloat,
        expectedAccountGeneration: FullEmailAccountWorkGeneration?
    ) {
        prepaintAfterExplicitOpen(
            request: request,
            message: message,
            artifact: artifact,
            width: width
        )
    }

    func prewarmOnOpen(message: Message, width: CGFloat?) {}

    func warm(request: OriginalEmailWarmRequest, message: Message?, width: CGFloat?) async {}

    func releaseIdleWebViews() {}
}

@MainActor
protocol FullEmailWebViewAdopting: AnyObject {
    func checkout(
        messageId: String,
        sourceSignature: String?,
        wrappedHTML: String,
        message: Message?,
        width: CGFloat
    ) -> FullEmailWebViewManager.Checkout?

    @discardableResult
    func checkin(messageId: String, webView: WKWebView) -> Bool

    /// Forgets a checked-out web view whose WebContent process terminated, so the pool never
    /// re-hosts it or hands it out as ready again. The reader is the view's navigation delegate
    /// while it holds it, so the pool cannot hear of the termination itself. The entry is matched
    /// by the view's identity; a checked-out entry is dropped with no teardown, because the reader
    /// still shows the view and reloads its own content into it (one still hosted off screen is
    /// torn down as usual). The prepared payload is kept.
    func discard(messageId: String, webView: WKWebView)

    /// Takes the web view of a reader that rendered live, as it closes, so the next open of the
    /// same email adopts it (`FullEmailWebViewManager.adoptClosedReaderWebView`). False when the
    /// pool will not keep it; the reader then scrubs its view as before.
    func adoptClosedReaderWebView(
        messageId: String,
        sourceSignature: String,
        wrappedHTML: String,
        message: Message?,
        width: CGFloat,
        webView: LayoutAwareWKWebView,
        cidHandler: CIDSchemeHandler
    ) -> Bool
}

extension FullEmailWebViewAdopting {
    func adoptClosedReaderWebView(
        messageId: String,
        sourceSignature: String,
        wrappedHTML: String,
        message: Message?,
        width: CGFloat,
        webView: LayoutAwareWKWebView,
        cidHandler: CIDSchemeHandler
    ) -> Bool {
        false
    }
}

// MARK: - Live full-reader account boundary

/// Tracks the on-screen full-reader WebViews that are not necessarily owned by the pre-render pool.
/// Records are weak so normal SwiftUI lifetime remains authoritative; account cleanup uses the
/// registry only to synchronously scrub every still-live reader and then boundedly verify that its
/// old document has been replaced.
@MainActor
final class FullEmailReaderAccountBoundaryRegistry {
    static let shared = FullEmailReaderAccountBoundaryRegistry()

    typealias BlankDocumentAwaiter = @MainActor ([LayoutAwareWKWebView]) async -> Void

    private final class Record {
        weak var webView: LayoutAwareWKWebView?
        weak var coordinator: FullEmailReaderWebView.Coordinator?

        init(webView: LayoutAwareWKWebView, coordinator: FullEmailReaderWebView.Coordinator) {
            self.webView = webView
            self.coordinator = coordinator
        }
    }

    private let blankDocumentAwaiter: BlankDocumentAwaiter
    private var records: [ObjectIdentifier: Record] = [:]
    /// Admission flag only — deliberately short of the full account-generation
    /// participant contract: register() is synchronous MainActor work with no
    /// suspension between the admission check and the write, so there is no
    /// window a generation token would close. A reader scrubbed at
    /// registration is permanently dead, not blank-until-reopen: its
    /// Coordinator latches isInvalidated and SwiftUI reuses it after reopen.
    /// Not reachable through today's UI — a closed pool invalidates every
    /// FullEmailOpenSession at init, so no FullEmailReaderWebView is
    /// constructed while the registry is closed; the guard is defense in
    /// depth for a future consumer of FullEmailReaderWebView that is not
    /// gated by an open session.
    private var acceptsAccountWork = true

    init(blankDocumentAwaiter: BlankDocumentAwaiter? = nil) {
        self.blankDocumentAwaiter = blankDocumentAwaiter ?? { webViews in
            await FullEmailReaderAccountBoundaryRegistry.awaitBlankDocuments(in: webViews)
        }
    }

    func register(
        webView: LayoutAwareWKWebView,
        coordinator: FullEmailReaderWebView.Coordinator
    ) {
        guard acceptsAccountWork else {
            coordinator.scrubForAccountBoundary(webView)
            return
        }
        purgeReleasedRecords()
        records[ObjectIdentifier(webView)] = Record(webView: webView, coordinator: coordinator)
    }

    func unregister(webView: WKWebView) {
        records.removeValue(forKey: ObjectIdentifier(webView))
    }

    func clearForAccountTransition(
        additionallyAwaiting additionalWebViews: [LayoutAwareWKWebView] = []
    ) async {
        acceptsAccountWork = false
        let liveRecords = Array(records.values)
        records.removeAll(keepingCapacity: false)

        var webViewsByID = Dictionary(
            uniqueKeysWithValues: additionalWebViews.map { (ObjectIdentifier($0), $0) }
        )
        for record in liveRecords {
            guard let webView = record.webView else { continue }
            webViewsByID[ObjectIdentifier(webView)] = webView
            if let coordinator = record.coordinator {
                coordinator.scrubForAccountBoundary(webView)
            } else {
                Self.scrubUncoordinated(webView)
            }
        }

        await blankDocumentAwaiter(Array(webViewsByID.values))
    }

    func reopenAccountWork() {
        acceptsAccountWork = true
    }

    private func purgeReleasedRecords() {
        records = records.filter { $0.value.webView != nil }
    }

    private static func scrubUncoordinated(_ webView: LayoutAwareWKWebView) {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.onLayoutChange = nil
        webView.loadHTMLString("", baseURL: URL(string: "about:blank"))
    }

    /// `WKWebView.loadHTMLString` is asynchronous. Account cleanup does not wait indefinitely for a
    /// damaged WebKit process, but it does yield long enough for healthy readers to replace their DOM.
    private static func awaitBlankDocuments(in webViews: [LayoutAwareWKWebView]) async {
        let awaiter = FullEmailBlankDocumentAwaiter(webViews: webViews) { webView, completion in
            webView.evaluateJavaScript("document.body ? document.body.innerHTML : ''") { value, _ in
                completion(value as? String)
            }
        }
        await awaiter.wait()
    }
}

/// Bounded callback coordinator for the account-boundary DOM verification pass.
///
/// WebKit's async `evaluateJavaScript` bridge cannot provide a hard deadline when its completion
/// handler never arrives. This coordinator uses the callback API directly, probes all readers in
/// parallel, and owns the single deadline for the whole pass. Late callbacks hold only a weak
/// reference and are ignored after settlement, so they cannot retain the waiter or restart polling.
@MainActor
final class FullEmailBlankDocumentAwaiter {
    typealias Evaluator = (LayoutAwareWKWebView, @escaping (String?) -> Void) -> Void

    private let evaluator: Evaluator
    private let timeoutNanoseconds: UInt64
    private let retryNanoseconds: UInt64
    private var pendingByID: [ObjectIdentifier: LayoutAwareWKWebView] = [:]
    private var outstandingIDs: Set<ObjectIdentifier> = []
    private var continuation: CheckedContinuation<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var isFinished = false

    init(
        webViews: [LayoutAwareWKWebView],
        timeoutNanoseconds: UInt64 = 1_000_000_000,
        retryNanoseconds: UInt64 = 10_000_000,
        evaluator: @escaping Evaluator
    ) {
        self.timeoutNanoseconds = timeoutNanoseconds
        self.retryNanoseconds = retryNanoseconds
        self.evaluator = evaluator
        for webView in webViews {
            pendingByID[ObjectIdentifier(webView)] = webView
        }
    }

    func wait() async {
        guard !pendingByID.isEmpty, !isFinished else { return }

        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                install(continuation)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.finish()
            }
        }
    }

    private func install(_ continuation: CheckedContinuation<Void, Never>) {
        guard !isFinished else {
            continuation.resume()
            return
        }

        precondition(self.continuation == nil, "A blank-document waiter may only be awaited once")
        self.continuation = continuation
        guard !Task.isCancelled else {
            finish()
            return
        }

        timeoutTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(nanoseconds: timeoutNanoseconds)
            } catch {
                return
            }
            finish()
        }
        probePendingDocuments()
    }

    private func probePendingDocuments() {
        guard !isFinished, outstandingIDs.isEmpty else { return }
        guard !pendingByID.isEmpty else {
            finish()
            return
        }

        let pending = Array(pendingByID)
        outstandingIDs = Set(pending.map(\.key))
        for (id, webView) in pending {
            evaluator(webView) { [weak self] bodyHTML in
                Task { @MainActor [weak self] in
                    self?.didEvaluateDocument(id: id, bodyHTML: bodyHTML)
                }
            }
        }
    }

    private func didEvaluateDocument(id: ObjectIdentifier, bodyHTML: String?) {
        guard !isFinished, outstandingIDs.remove(id) != nil else { return }
        if bodyHTML?.isEmpty == true {
            pendingByID.removeValue(forKey: id)
        }

        guard outstandingIDs.isEmpty else { return }
        guard !pendingByID.isEmpty else {
            finish()
            return
        }

        retryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(nanoseconds: retryNanoseconds)
            } catch {
                return
            }
            retryTask = nil
            probePendingDocuments()
        }
    }

    private func finish() {
        guard !isFinished else { return }
        isFinished = true
        timeoutTask?.cancel()
        retryTask?.cancel()
        timeoutTask = nil
        retryTask = nil
        pendingByID.removeAll(keepingCapacity: false)
        outstandingIDs.removeAll(keepingCapacity: false)

        let continuation = continuation
        self.continuation = nil
        continuation?.resume()
    }
}

// MARK: - Pure LRU bookkeeping

/// WebKit-free LRU bookkeeping for the pre-rendered pool, so eviction order can be unit-tested
/// without instantiating real `WKWebView`s. Tracks message IDs most-recently-used last.
struct FullEmailWebViewPoolBookkeeping: Equatable {
    let capacity: Int
    private(set) var order: [String] = []

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    /// Records access for a message ID (warm or checkout) and returns any message IDs that overflow
    /// the capacity and must be evicted.
    mutating func touch(_ messageId: String) -> [String] {
        order.removeAll { $0 == messageId }
        order.append(messageId)

        var evicted: [String] = []
        while order.count > capacity {
            evicted.append(order.removeFirst())
        }
        return evicted
    }

    mutating func remove(_ messageId: String) {
        order.removeAll { $0 == messageId }
    }

    mutating func removeAll() {
        order.removeAll()
    }
}

struct FullEmailRemoteImageFallbackBookkeeping: Equatable {
    struct WarmContext: Equatable {
        let request: OriginalEmailWarmRequest
        let width: CGFloat?
    }

    private var generations: [String: Int] = [:]
    private var warmContexts: [String: WarmContext] = [:]

    func generation(for messageId: String) -> Int {
        generations[messageId] ?? 0
    }

    func isCurrent(messageId: String, generation: Int) -> Bool {
        self.generation(for: messageId) == generation
    }

    mutating func markFallbackWarmed(messageId: String) {
        generations[messageId, default: 0] &+= 1
    }

    mutating func rememberWarmContext(request: OriginalEmailWarmRequest, width: CGFloat?) {
        warmContexts[request.messageId] = WarmContext(request: request, width: width)
    }

    func warmContext(for messageId: String) -> WarmContext? {
        warmContexts[messageId]
    }

    mutating func removeWarmContext(messageId: String) {
        warmContexts.removeValue(forKey: messageId)
    }

    mutating func removeAllWarmContexts() {
        warmContexts.removeAll()
    }

    /// Keeps every remembered warm request and drops its width, so a fallback re-warm prepares the
    /// payload again and builds no web view (`FullEmailWebViewManager.releaseIdleWebViews`).
    mutating func forgetWarmWidths() {
        warmContexts = warmContexts.mapValues { WarmContext(request: $0.request, width: nil) }
    }
}

struct FullEmailPreparedOpenPayloadBookkeeping: Equatable {
    struct Entry: Equatable {
        var request: OriginalEmailWarmRequest
        var payload: FullEmailOpenPayload
    }

    private var entries: [String: Entry] = [:]

    mutating func store(
        request: OriginalEmailWarmRequest,
        payload: FullEmailOpenPayload
    ) {
        entries[request.messageId] = Entry(
            request: request,
            payload: payload
        )
    }

    func entry(for messageId: String) -> Entry? {
        entries[messageId]
    }

    mutating func remove(_ messageId: String) {
        entries.removeValue(forKey: messageId)
    }

    mutating func removeAll() {
        entries.removeAll()
    }

    var messageIds: Set<String> {
        Set(entries.keys)
    }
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
