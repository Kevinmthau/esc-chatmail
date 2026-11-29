import Foundation

/// Builds the Forward sheet's preview of the forwarded email: the stored HTML and the
/// appearance asked for in, the wrapped HTML out. It runs in a detached task
/// (`ComposeViewModel.updateForwardedPreviewHTML`), so it is `@Sendable` and takes values only.
typealias ForwardedPreviewBuilder = @Sendable (_ html: String, _ isDarkMode: Bool) -> String

/// What the Forward sheet shows of the forwarded email (architecture review 2026-11,
/// content-pipeline-cpu#6).
enum ForwardedPreviewState: Equatable {
    /// No stored HTML: the forwarded text, in the 160-point box.
    case plainText
    /// The HTML preview is being built off the main actor: a placeholder as tall as the
    /// preview (240 points). Never the plain-text box, which would show the forwarded text
    /// and then change height when the preview arrived.
    case preparing
    /// The wrapped HTML and the appearance it was built for, which the web view is given in
    /// place of the environment's: drawn with the environment's while the old appearance's
    /// HTML is still shown, WebKit reloads twice, the first time on the wrong background.
    case html(String, isDarkMode: Bool)
}
