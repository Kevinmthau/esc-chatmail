import Foundation

/// The sender's site, `https://<From domain>/`, as the base URL of an email's document (for the
/// `Referer` some image hosts require) and of the remote-image fallback's requests.
///
/// A document is loaded at `documentBaseURL(from:html:)`, which is the same site over plain http
/// when the email loads anything over http. Measured on macOS 27.2 (2026-12-02, a `WKWebView` in a
/// throwaway command-line probe against a local http server): an `http://` image in a document
/// `loadHTMLString` loaded at an `https://` base was never requested, over http or upgraded to
/// https, and its `naturalWidth` stayed 0, while the same document at an `http://`, nil or
/// `about:blank` base loaded it. The same on the iOS 27.0 simulator, in a throwaway hosted test:
/// nothing requested at the https base, the image loaded at the base `documentBaseURL` picked.
/// Until then an email's `http://` images were broken in the
/// reader, the preview and the snapshot whenever its sender had a usable domain: the Mac reader
/// drew WebKit's broken-image box for a Gmail signature's logo (seen in the app, 2026-12-02).
enum EmailSenderBaseURLResolver {
    /// Nil for no usable domain, and for any domain `PrivateNetworkAddressDetector` refuses (an IP
    /// literal, a `.local` or single-label name, `localhost`, every spelling the detector reads as
    /// one of those): the document then loads at `about:blank`. A sender chooses its From, and a
    /// private base let it defeat the meta-refresh guard, which had to exempt the document's own
    /// base host for the document to load at all, so a refresh to `http://127.0.0.1:8080/` from
    /// `a@127.0.0.1` was let through (architecture review 2026-11, `security-privacy#2`). A private
    /// base gives no useful `Referer`, and a relative URL resolved against it is refused by the
    /// web content rules anyway. It also mended a sender whose domain is a non-canonical private
    /// spelling (`a@127.0.0.1.`), whose own document load the guard refused once WebKit had
    /// canonicalized the host, so that email never rendered.
    static func baseURL(from senderEmail: String?) -> URL? {
        guard let senderEmail,
              let atIndex = senderEmail.lastIndex(of: "@") else {
            return nil
        }

        let domain = senderEmail[senderEmail.index(after: atIndex)...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        guard !domain.isEmpty,
              domain.contains("."),
              !domain.contains(" "),
              !domain.contains("/"),
              !domain.contains("@") else {
            return nil
        }

        guard let url = URL(string: "https://\(domain)/"),
              !PrivateNetworkAddressDetector.isPrivateOrReserved(url) else {
            return nil
        }
        return url
    }

    /// The base URL an email's document is loaded at (`loadHTMLString`): `baseURL(from:)`, and
    /// the same host over http when `html` loads a subresource over http
    /// (`EmailInsecureSubresourceScan`), so that WebKit does not drop it as mixed content. Nil
    /// where `baseURL(from:)` is nil, and the caller loads at `about:blank`.
    ///
    /// The https base is kept for every other email: some image hosts check the `Referer` (the
    /// base URL was introduced for Beehiiv's hotlink protection), and nothing measured says they
    /// take an http one. Under an http base an https image still loads, with the http origin as
    /// its `Referer`.
    ///
    /// Scans the whole HTML: call it where the document is loaded, never per SwiftUI update or
    /// for a warmed view's checkout.
    static func documentBaseURL(from senderEmail: String?, html: String) -> URL? {
        guard let secureBase = baseURL(from: senderEmail) else {
            return nil
        }
        guard EmailInsecureSubresourceScan.referencesInsecureSubresource(in: html),
              var components = URLComponents(url: secureBase, resolvingAgainstBaseURL: false) else {
            return secureBase
        }
        components.scheme = "http"
        return components.url ?? secureBase
    }
}
