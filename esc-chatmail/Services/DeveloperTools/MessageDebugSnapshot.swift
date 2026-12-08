import Foundation

/// Everything Developer Tools gathered about one message, as values: what the provider
/// delivered (`raw`), what sync stored (`stored…`), what the reader renders (`rendered…`), the
/// row's own facts, and the environment. Made by `MessageDebugInspector`; turned into files by
/// `MessageDebugPackageBuilder`. Holds no token, credential or account identifier.
struct MessageDebugSnapshot: Sendable {
    let gmailMessageID: String
    let capturedAt: Date

    /// The original RFC 822 bytes, or nil where the fetch failed (`rawFetchError`).
    let raw: RawEmailMessage?
    let rawFetchError: String?

    /// The body sync stored (the message's body file or its storage URI), before any display
    /// processing, and where it was read from (`CanonicalEmailSourceLocation`).
    let storedHTML: String?
    let storedPlainText: String?
    let storedSourceKind: String?
    let storedSourceLocation: String?

    /// The document the full-email reader hands `WKWebView.loadHTMLString`, and the base URL it
    /// loads it at (`FullInteractiveEmailWebView.baseURL`). `renderedPresentation` is `html` or
    /// `nativePlainText` (the reader draws the plain text natively, no web view).
    let renderedHTML: String?
    let renderedBaseURL: String?
    let renderedPresentation: String?
    let renderedSourceKind: String?
    let renderedSourceLocation: String?

    let store: MessageDebugStoreFacts?
    let environment: [String: String]
    /// PNG of the message as the app draws it, where one could be taken.
    let screenshotPNG: Data?
    /// Steps that failed while gathering (a read, a render), in order.
    let gatheringErrors: [String]
}

/// What the message's row says, read on its context. Addresses, names and the subject are not
/// kept here; the raw headers carry them in a full report and the redaction removes them.
struct MessageDebugStoreFacts: Sendable {
    struct AttachmentFacts: Sendable {
        let filename: String
        let mimeType: String
        let state: String
        let byteSize: Int64
        let contentID: String?
        let gmailPartID: String?
        let hasLocalFile: Bool
        let originalEvicted: Bool
    }

    let internalDate: Date
    let isFromMe: Bool
    let isNewsletter: Bool
    let hasAttachments: Bool
    let bodyEvicted: Bool
    let hasBodyStorageURI: Bool
    let richContentVerdict: Int16
    let systemLabels: [String]
    let attachments: [AttachmentFacts]
}
