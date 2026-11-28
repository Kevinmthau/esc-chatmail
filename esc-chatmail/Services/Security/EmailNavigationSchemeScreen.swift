import Foundation

/// The URL schemes no email web view navigates to, for any navigation type: script URLs and local
/// files. Shared by the reader's policy (`FullInteractiveEmailWebView.navigationDecision`) and the
/// previews' (`EmailPreviewNavigationPolicy`). `cid:` is not refused: `CIDSchemeHandler` serves it.
enum EmailNavigationSchemeScreen {
    static let refusedSchemes: Set<String> = ["javascript", "vbscript", "file"]

    static func refuses(_ url: URL) -> Bool {
        refusedSchemes.contains(url.scheme?.lowercased() ?? "")
    }
}
