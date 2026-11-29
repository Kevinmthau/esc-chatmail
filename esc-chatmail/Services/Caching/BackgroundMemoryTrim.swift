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
/// What a load in flight at the trim does is each cache's own rule, and two of them still store:
/// a parse running at `clearAll` stores its result when it ends (it is still the key's work), and
/// so does an attachment preview's decode, whose generation the clear leaves current. Only the
/// rendered message cache stores nothing begun before it (`memoryPurgeGeneration`). So the
/// suspended process can still hold what was being made at the moment it left the foreground.
///
/// It empties the four caches below and no other: `HTMLContentResultCache`, `HTMLContentHandler`'s cache,
/// `ProfilePhotoResolver`, `PersonCache`, `MessageBubbleHTMLAnalysisCache` and the memory tier of
/// `EmailPreviewSnapshotCache` are left as they are, as are the rendered message cache's preview
/// snapshot records (`RenderedMessageCache.trimForBackground`). The web-view pool is left out on
/// purpose: it releases its idle views at the same notification by itself
/// (`FullEmailWebViewManager.releaseIdleWebViews`), and keeps its prepared payloads (at most four)
/// so that a reopen skips the HTML preparation, which its `clear()` would drop. A ceiling read
/// from `os_proc_available_memory` is not built: nothing has been measured.
struct BackgroundMemoryTrim: Sendable {
    /// Creates no cache: each step asks for its cache when it runs. The trimmer is started at
    /// every iOS launch, a background task's cold launch included, and `EnhancedImageCache.shared`
    /// alone makes `DiskImageCache.shared`, which creates `Caches/ImageCache` and starts its
    /// hourly sweep with an immediate pass over every file, which a sync-only wake never did.
    static let shared = BackgroundMemoryTrim()

    /// In the order they run: the attachment previews and downsampled images, the remote images'
    /// memory tier (their disk tier stays), the parsed emails, and the rendered message artifacts.
    let steps: [@Sendable () async -> Void]

    /// Each cache is asked for by its step as the step runs, the shared one by default (tests pass
    /// their own instances).
    init(
        attachmentCache: @escaping @Sendable () -> AttachmentCacheActor = { .shared },
        imageCache: @escaping @Sendable () -> EnhancedImageCache = { .shared },
        parsedEmails: @escaping @Sendable () -> ParsedEmailProvider = { .shared },
        renderedMessages: @escaping @Sendable () -> RenderedMessageCache = { .shared }
    ) {
        steps = [
            { await attachmentCache().clearCache(level: .aggressive) },
            { await imageCache().clearMemory() },
            { await parsedEmails().clearAll() },
            { await renderedMessages().trimForBackground() }
        ]
    }

    func run() async {
        for step in steps {
            await step()
        }
    }
}
