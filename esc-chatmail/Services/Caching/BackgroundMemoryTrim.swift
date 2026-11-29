import Foundation

/// What the app's entry into the background empties on iOS (architecture review 2026-11,
/// caching-memory#5, step 3), run by `BackgroundMemoryTrimmer`. A suspended process kept every
/// in-memory cache it had filled, and a background task's wake in that process started on top of
/// them.
///
/// Each step removes stored entries and nothing else, as a memory warning does: a load in flight
/// still answers its caller, and no account generation moves (`AttachmentCacheActor` keeps its
/// generation on any clear, `ParsedEmailProvider.clearAll` leaves the generation alone, and
/// `RenderedMessageCache.trimForBackground` keeps work in flight). The trim is no participant of
/// the account boundary and stands in for no drain, so nothing in an account transition calls it,
/// and no step may be one of the close methods, which advance the generation and cancel work
/// (`ParsedEmailProvider.closeAccountWorkAndClear`, `RenderedMessageCache.closeAccountWorkAndClear`).
///
/// The web-view pool is left out on purpose: it releases its idle views at the same notification
/// by itself (`FullEmailWebViewManager.releaseIdleWebViews`), and keeps its prepared payloads so
/// that a reopen skips the HTML preparation, which its `clear()` would drop. A ceiling read from
/// `os_proc_available_memory` is not built: nothing has been measured.
struct BackgroundMemoryTrim: Sendable {
    static let shared = BackgroundMemoryTrim(
        attachmentCache: .shared,
        imageCache: .shared,
        parsedEmails: .shared,
        renderedMessages: .shared
    )

    /// In the order they run: the attachment previews and downsampled images, the remote images'
    /// memory tier (their disk tier stays), the parsed emails, and the rendered message artifacts.
    let steps: [@Sendable () async -> Void]

    init(
        attachmentCache: AttachmentCacheActor,
        imageCache: EnhancedImageCache,
        parsedEmails: ParsedEmailProvider,
        renderedMessages: RenderedMessageCache
    ) {
        steps = [
            { await attachmentCache.clearCache(level: .aggressive) },
            { await imageCache.clearMemory() },
            { await parsedEmails.clearAll() },
            { await renderedMessages.trimForBackground() }
        ]
    }

    func run() async {
        for step in steps {
            await step()
        }
    }
}
