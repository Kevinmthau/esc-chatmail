import WebKit

/// The navigation policy of the two non-interactive preview web views: the preview
/// (`BaseEmailWebView`) and the snapshot render (`EmailPreviewSnapshotRenderSession`)
/// (architecture review 2026-11, `web-content-rendering#6`). They wrote the same rule inline twice,
/// without the scheme screen the reader runs first. A preview loads its own document and nothing
/// else: only an `.other` or `.reload` navigation, never one to a refused scheme
/// (`EmailNavigationSchemeScreen`) whatever its type, and never an `.other` or `.reload` one to a
/// private host (`EmailDocumentNavigationGuard`: a meta refresh, which the rule list does not
/// stop because it names no `document` type). A link the user taps, a form, a back or forward
/// navigation are all cancelled: a preview opens nothing (its card opens the reader).
///
/// The gap was inert while markup strips `meta`, `iframe`, `script` and `form` and the CSP forbids
/// scripts, frames and form actions; the screen keeps a `javascript:` or `file:` navigation from
/// ever loading in a preview if one of those stops holding. It must never take on the reader's
/// permissive tail (`FullInteractiveEmailWebView.navigationDecision`'s final allow, data-detector
/// taps, opening links externally).
enum EmailPreviewNavigationPolicy {
    static func allows(navigationType: WKNavigationType, url: URL?) -> Bool {
        if let url, EmailNavigationSchemeScreen.refuses(url) {
            return false
        }
        guard navigationType == .other || navigationType == .reload else {
            return false
        }
        return !EmailDocumentNavigationGuard.refusesAutomaticNavigation(to: url)
    }
}
