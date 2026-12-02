import Foundation
#if canImport(UIKit)
import UIKit
#endif
import WebKit

// MARK: - Shared full-interactive configuration / navigation policy

/// Configuration, settings, and navigation policy for the full original-email WebView.
///
/// The one definition of the settings the live `FullEmailReaderWebView` is made with and of its
/// navigation policy, which `FullEmailWebViewManager`'s off-screen navigation delegate also asks.
/// The pool renders nothing of its own: its views are readers' views, handed over as a reader
/// closes and adopted by the next reader of the same email.
enum FullInteractiveEmailWebView {
    /// Builds the `WKWebViewConfiguration` for full original-email rendering.
    ///
    /// The private-network rule list is attached here when it is compiled. While it compiles, the
    /// reader's coordinator attaches it before its first load (`EmailWebContentNetworkRules`), and
    /// the pool, which keeps only readers' views, hands out none made without it once it is ready.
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

    /// Sender-domain base URL so CDN images relying on Referer (e.g. Beehiiv hotlink protection) load,
    /// over http for a document that loads anything over http (`EmailSenderBaseURLResolver.documentBaseURL`).
    /// Scans `html`: asked once per load, never per update.
    static func baseURL(message: Message?, senderEmail: String?, html: String) -> URL {
        EmailSenderBaseURLResolver.documentBaseURL(from: message?.senderEmail ?? senderEmail, html: html)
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
        Log.warning("Blocked private/reserved email link: \(url: url)", category: .ui)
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
