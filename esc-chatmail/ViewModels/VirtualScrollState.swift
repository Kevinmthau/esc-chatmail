import SwiftUI
import CoreData
import Combine
import os

// `NSManagedObjectID` is the cross-context token Core Data intends us to pass
// between queues, so this payload is safe to move across task boundaries.
struct VirtualScrollMessagePage: @unchecked Sendable {
    let messageIDs: [NSManagedObjectID]
    let totalCount: Int
    let fetchErrorDescription: String?
    /// The conversation's permanent objectID, where the load had it or
    /// looked it up. The scroll state keeps it, so its later page loads ask
    /// for the messages by it without looking the conversation up again.
    let conversationObjectID: NSManagedObjectID?
    /// The row just above the page's range and the row just below it, read in
    /// the same query as `messageIDs` (one row more on each side) where the
    /// dataset has them; nil otherwise, and from any loader that does not
    /// read them. Kept apart from `messageIDs`, which the window loads and
    /// preloads check against the range's exact count and against the window
    /// for overlap. The window keeps them (`MessageWindow.previousNeighborID`)
    /// so the transcript's grouping reads those rows by ID, not by an OFFSET
    /// fetch on the main thread.
    let previousNeighborID: NSManagedObjectID?
    let nextNeighborID: NSManagedObjectID?

    init(
        messageIDs: [NSManagedObjectID],
        totalCount: Int,
        fetchErrorDescription: String? = nil,
        conversationObjectID: NSManagedObjectID? = nil,
        previousNeighborID: NSManagedObjectID? = nil,
        nextNeighborID: NSManagedObjectID? = nil
    ) {
        self.messageIDs = messageIDs
        self.totalCount = totalCount
        self.fetchErrorDescription = fetchErrorDescription
        self.conversationObjectID = conversationObjectID
        self.previousNeighborID = previousNeighborID
        self.nextNeighborID = nextNeighborID
    }

    /// The range a page load fetches for `range`: one row more on each side
    /// where there is one (no row above index 0), so the same query reads the
    /// page's neighbours. An empty range (a count-only load) fetches nothing.
    static func neighborFetchRange(for range: Range<Int>) -> Range<Int> {
        guard !range.isEmpty else { return range }
        return max(0, range.lowerBound - 1)..<(range.upperBound + 1)
    }

    /// Splits what a load fetched over `neighborFetchRange(for: range)` into
    /// the page's rows and its neighbours. The row above is the first fetched
    /// where the range does not start at 0; the row below is whatever was
    /// fetched past the range's count, which the dataset's end leaves out.
    /// A dataset that shrank under the load yields fewer rows than the range,
    /// as an unwidened fetch would, and the callers' exact-count checks
    /// refuse it as before.
    static func splittingNeighbors<Element>(
        _ fetched: [Element],
        requestedRange range: Range<Int>
    ) -> (previous: Element?, rows: [Element], next: Element?) {
        guard !range.isEmpty else { return (nil, fetched, nil) }
        var rows = fetched[...]
        var previous: Element?
        if range.lowerBound > 0, let first = rows.first {
            previous = first
            rows = rows.dropFirst()
        }
        var next: Element?
        if rows.count > range.count, let last = rows.last {
            next = last
            rows = rows.dropLast()
        }
        return (previous, Array(rows), next)
    }
}

struct VirtualScrollInsertedMessageEvent: Equatable {
    let id: UUID
    let messageIDs: [NSManagedObjectID]
}

struct VirtualScrollInsertedMessageRefresh: Equatable {
    let eventID: UUID
    let layoutID: UUID
    let messageIDsInLatestWindow: [NSManagedObjectID]
    let publishedLatestWindowIDs: Set<NSManagedObjectID>
}

// MARK: - Virtual Scroll State

/// Windowed data source for the chat transcript. Split as Type+Facet files;
/// this base file owns the stored state, the `WindowLoadLifecycle` machine
/// and its transition terminals, the position/hold API, and
/// `cleanup()`/`resume()`. The facets:
/// - `VirtualScrollState+InitialLoad.swift` — first-window materialization,
///   retry, and the initial publish.
/// - `VirtualScrollState+WindowLoading.swift` — latest-window follow,
///   explicit-message visibility, generic window loads, and preload
///   pagination.
/// - `VirtualScrollState+Reconciliation.swift` — dataset reconciliation
///   scheduling, post-sync validation, and clamped historical reloads.
/// - `VirtualScrollState+ChangeObservation.swift` — viewContext change
///   observation and inserted/refreshed/deleted message classification.
/// - `VirtualScrollState+RowCache.swift` — row-model cache, absolute-index
///   resolution, and the static page loaders.
/// - `VirtualScrollState+TailAppend.swift` — the in-place append of rows
///   that sort after a latest-following window (the user's own just-sent rows
///   and sync arrivals), published in the turn of the change that inserted them.
/// Members shared across facets are internal (Swift `private` is
/// file-scoped); `private` marks state used only in this file.
@MainActor
final class VirtualScrollState: ObservableObject {
    enum InitialLoadPhase: Equatable {
        case loading
        case loaded
        case empty
        case failed
    }

    enum InitialWindowPosition {
        case beginning
        case end
    }

    /// Loads one page of a chat's message IDs. `conversationObjectID` is the
    /// conversation's permanent objectID once a load has resolved it, and
    /// nil for a chat's first load: a loader hands it on to
    /// `loadMessagePage`, which then does not look the conversation up.
    typealias MessagePageLoader = (
        _ conversationId: String,
        _ range: Range<Int>,
        _ conversationObjectID: NSManagedObjectID?,
        _ context: NSManagedObjectContext
    ) async -> VirtualScrollMessagePage

    typealias RowMemoWarmer = ([NSManagedObjectID], NSManagedObjectContext, ForwardSummaryMemo) async -> Void

    struct InitialWindowLoad {
        let range: Range<Int>
        let page: VirtualScrollMessagePage
        let messages: [ChatMessageRowModel]
    }

    struct LoadedWindowBounds {
        let startIndex: Int
        let totalCount: Int
        let generation: UInt
    }

    struct UncachedRefreshAssessment {
        var orderedDatasetDidChange = false
        var needsCountReconciliation = false
    }

    enum WindowLoadIntent: Equatable {
        case latest(requiredFollowIntentRevision: UInt?)
        case range(Range<Int>)
    }

    /// Lifecycle of the single in-flight load. One value instead of the
    /// previously independent `isLoadingMore` flag and
    /// `currentWindowLoadIntent` optional, whose illegal combination — not
    /// loading, intent still set — silently wedged every automatic
    /// reconciliation until the chat closed (the `finishWindowLoadFailure`
    /// bug pinned by
    /// `testWindowLoadFailure_doesNotWedgeAutomaticReconciliation`). The enum
    /// makes that state unrepresentable: an intent exists only while its load
    /// does. `windowLoadGeneration` stays a separate monotonic token because
    /// stale completions compare captured generations after the lifecycle has
    /// already moved on.
    enum WindowLoadLifecycle: Equatable {
        /// No load in flight; automatic reconciliation may run.
        case idle
        /// `loadInitialMessages` is materializing the first window. There is
        /// no window intent to replay, and reconciliation must wait.
        case loadingInitialWindow
        /// A window load owns the user's current scroll intent.
        case loadingWindow(intent: WindowLoadIntent)
    }

    enum InitialLoadAttemptFailure: Error {
        case cancelled
        case pageFetchFailed(description: String, reportedTotalCount: Int?)
        case rowFetchFailed(description: String, reportedTotalCount: Int)
        case datasetChanged(reportedTotalCount: Int?)
        case inconsistentWindow(
            totalCount: Int,
            requestedIDCount: Int,
            resolvedRowCount: Int
        )

        var reportedTotalCount: Int? {
            switch self {
            case .cancelled:
                return nil
            case .pageFetchFailed(_, let reportedTotalCount):
                return reportedTotalCount
            case .rowFetchFailed(_, let reportedTotalCount):
                return reportedTotalCount
            case .datasetChanged(let reportedTotalCount):
                return reportedTotalCount
            case .inconsistentWindow(let totalCount, _, _):
                return totalCount
            }
        }

        var userFacingReason: String {
            "Messages couldn’t be loaded. Please try again."
        }

        var diagnosticDescription: String {
            switch self {
            case .cancelled:
                return "cancelled"
            case .pageFetchFailed(let description, let reportedTotalCount):
                return "page fetch failed total=\(reportedTotalCount.map(String.init) ?? "unknown") error=\(description)"
            case .rowFetchFailed(let description, let reportedTotalCount):
                return "row fetch failed total=\(reportedTotalCount) error=\(description)"
            case .datasetChanged(let reportedTotalCount):
                return "message dataset changed total=\(reportedTotalCount.map(String.init) ?? "unknown")"
            case .inconsistentWindow(
                let totalCount,
                let requestedIDCount,
                let resolvedRowCount
            ):
                return "inconsistent window total=\(totalCount) ids=\(requestedIDCount) rows=\(resolvedRowCount)"
            }
        }
    }

    @Published var visibleMessages: [ChatMessageRowModel] = [] {
        didSet {
            // The publish decides which transcript views persist: rows keep
            // their `ForEach` identity across it (`ChatTranscriptIdentityPolicy`),
            // so realization recorded under an identity that is still
            // published still describes a view in the hierarchy, and one
            // that is not would remount, and re-appear, if it came back.
            let rows = ChatTranscriptIdentityPolicy.rows(for: visibleMessages)
            newestVisibleRowIdentity = rows.last?.id
            realizedRowIdentities.formIntersection(Set(rows.map(\.id)))
        }
    }
    @Published var totalMessageCount = 0
    var scrollPosition: Int = 0
    var isLoadingMore: Bool { windowLoadLifecycle != .idle }
    @Published var initialLoadPhase: InitialLoadPhase = .loading
    @Published var initialLoadFailureReason: String?
    @Published var latestWindowLayoutID = UUID()

    var isInitialLoadComplete: Bool {
        initialLoadPhase == .loaded || initialLoadPhase == .empty
    }

    let insertedVisibleMessageEvents = PassthroughSubject<VirtualScrollInsertedMessageEvent, Never>()
    let refreshedInsertedMessageEvents = PassthroughSubject<VirtualScrollInsertedMessageRefresh, Never>()
    /// Sent in the turn of a change in which sync replaces a reply of the user's in this
    /// window with Gmail's copy of it (`replacesSentReplyWithItsEcho`), so before the reload
    /// that publishes the copy where the reply was. The copy can be laid out taller than the
    /// reply, and the coordinator arms a bottom follow from this for a reader at rest at the
    /// bottom (`ChatMessagesCoordinator.handleSentReplyEchoSwap`;
    /// `ChatTranscriptEchoSwapFollowPolicy` says why it cannot wait for the reload's own
    /// publish).
    let sentReplyEchoSwaps = PassthroughSubject<Void, Never>()

    let configuration: VirtualScrollConfiguration
    let initialWindowPosition: InitialWindowPosition
    var messageWindow: MessageWindow?
    let conversationId: String
    let viewContext: NSManagedObjectContext
    let makeBackgroundContext: () -> NSManagedObjectContext
    let forwardMemo = ForwardSummaryMemo.current
    let rowMemoWarmer: RowMemoWarmer
    let pageLoader: MessagePageLoader

    // Cache only lightweight row snapshots for the current window. Background
    // contexts fetch IDs, and the UI never stores `Message` instances here.
    var resolvedRowsByID: [NSManagedObjectID: ChatMessageRowModel] = [:]
    var resolvedRowsByAbsoluteIndex: [Int: ChatMessageRowModel] = [:]
    var viewContextChangesCancellable: AnyCancellable?
    var viewContextMergeCancellable: AnyCancellable?
    var storeSaveCancellable: AnyCancellable?
    let storeSaveCount = OSAllocatedUnfairLock(initialState: UInt64(0))
    /// Gmail message ID to optimistic message ID, for sends whose record another context's
    /// save of this store deleted while naming the Gmail message the send became
    /// (`sendEchoIDs(ofRecordsDeletedIn:)`): the record sync matched the echo by, which the
    /// echo's own save deletes. Written on the saving context's queue at its will-save, so
    /// before that save's merge can reach `handleViewContextChange`; read on the main actor
    /// by `learnOutboundSendIdentityAliases`, for a deleted row whose record the merge's
    /// change does not carry.
    ///
    /// This chat's own, not account-scoped shared state and no account-boundary participant:
    /// it lives and dies with this `VirtualScrollState`, as `storeSaveCount` and the alias
    /// table below do, and is written only by saves of this state's own store while the chat
    /// observes (`storeWillSaveCancellable`, which `cleanup()` ends). IDs only (Gmail's
    /// message ID and the app's own UUID, never logged), at most
    /// `maxOutboundSendIdentityAliases` pairs (`keepConsumedSendEchoIDs`). Kept across
    /// `cleanup()`, like the alias table: a pair is true of its send whatever became of the
    /// save, and nothing acts on one but a change that inserts a row of the user's own with
    /// that Gmail ID while it finds the window's row with that UUID deleted.
    let consumedSendEchoIDs = OSAllocatedUnfairLock(initialState: [String: String]())
    var storeWillSaveCancellable: AnyCancellable?
    var lastValidatedStoreSaveCount: UInt64?
    var viewContextChangeGeneration: UInt64 = 0
    /// Saved deletions Core Data still reports among this context's pending deletions.
    /// IDs only, bounded to the context's deleted objects and dropped when observation stops.
    var committedMergedDeletionIDs: Set<NSManagedObjectID> = []
    /// Gmail message ID to optimistic message ID for sync echoes whose
    /// Message-ID Gmail replaced, learned from the change that swapped them
    /// (`learnOutboundSendIdentityAliases`, `OutboundSendEchoIdentityPairing`)
    /// and handed to every row mapping, so the echo keeps the optimistic
    /// bubble's view. Kept for the transcript's life, across `cleanup()`, like
    /// the views it keeps stable; IDs only, at most
    /// `maxOutboundSendIdentityAliases`.
    var outboundSendIdentityAliases: [String: String] = [:]
    static let maxOutboundSendIdentityAliases = 256
    /// The window's optimistic rows whose store rows `unreportedOptimisticRowDeletions` has
    /// found gone, for as long as the window still holds them: until the reload their change
    /// asked for replaces it (`setMessageWindow` keeps only the new window's). Such a row
    /// keeps its cached row model, so every republish of the window from the cache before
    /// that reload still shows it, and this record is what keeps a later change in that gap
    /// from finding it gone a second time, which would take it off the count and pair it with
    /// an echo again. IDs only.
    var unreportedOptimisticDeletionIDsAwaitingReload: Set<NSManagedObjectID> = []
    var syncCompletedCancellable: AnyCancellable?
    var cachedConversationObjectID: NSManagedObjectID?
    var pendingInsertedMessageEvents: [VirtualScrollInsertedMessageEvent] = []
    /// The user's own optimistic rows the latest tail append published
    /// (`publishTailAppend`): the only rows the transcript gives an
    /// entrance animation (`ChatRowEntranceEffect`), so initial loads,
    /// pagination, and sync inserts (appended in place or reloaded) appear
    /// without one. Read when a row's view
    /// is first created; `setMessageWindow` clears it on the next window
    /// publication, so a row the lazy stack re-creates after scrolling away
    /// and back does not animate in again.
    var localSendAppendedMessageIDs: Set<NSManagedObjectID> = []
    /// Transcript `ForEach` identities (`ChatTranscriptIdentityPolicy.Row.id`)
    /// of rows whose views are in the hierarchy (`markRowRealized`, from each
    /// row's `onAppear`). The hidden anchor pass reads
    /// `isNewestVisibleRowRealized` from it: anchor geometry that reads
    /// correct over a lazy stack that left the tail unrealized was the blank
    /// open (`ChatTranscriptRealizationPolicy`). Keyed by the view identity,
    /// not the object ID, because realization is a fact about the view: sync
    /// replacing the user's optimistic reply with its echo swaps the object
    /// ID under one persisting view, with no `onAppear`
    /// (`ChatMessageDisplayIdentity`). Pruned to the published rows on every
    /// `visibleMessages` publish, and a row's `onDisappear` removes it
    /// (`markRowUnrealized`): the record is the view's current placement,
    /// not that it was placed once. Rows do move under the cover: below
    /// iOS 18 the hidden pass anchors size changes at the top
    /// (`ChatTranscriptScrollAnchorPolicy`), so a bubble growing above the
    /// tail pushes the newest row off the viewport, and the jump back can
    /// leave it unrealized; a stale "realized" there would confirm the blank
    /// open this record exists to prevent. The nudge itself moves the newest
    /// row out and back, so its return re-records it from the row's own
    /// `onAppear`, which is an idempotent insert. Cleared by `cleanup()`,
    /// after which the rows remount. Not published; a row's `onAppear` and
    /// `onDisappear` must not re-render the transcript. It also decides how
    /// many rows a scroll-driven replace keeps (`VirtualScrollWindowPolicy`):
    /// the realized rows running on from the position's rows are kept, so a
    /// tall viewport keeps its on-screen rows, which is a second reason the
    /// record must follow the view out.
    var realizedRowIdentities: Set<ChatMessageDisplayIdentity> = []
    /// Identity of the newest published row, computed once per publish for
    /// `isNewestVisibleRowRealized`, which the view reads on every layout.
    private(set) var newestVisibleRowIdentity: ChatMessageDisplayIdentity?
    private var followsLatestInsertions = true
    var followIntentRevision: UInt = 0
    /// While the coordinator's initial bottom-anchor pass is still positioning
    /// the hidden transcript, row `onAppear` events describe the hidden
    /// pre-reveal layout, not user scrolling: top-anchored on iOS 17, pinned
    /// to the content end from iOS 18 (`ChatTranscriptScrollAnchorPolicy`),
    /// and never user intent at either end. Honoring them moved
    /// `scrollPosition` off the parked window head (the ±2 movement guard in
    /// `markIndexVisible` only covers head..head+2, while `bufferSize` and
    /// `preloadThreshold` reach further), which requested uncovered older
    /// ranges and previous-page preloads that prepended rows and shifted the
    /// viewport mid-anchor — the same cascade the head-parking in
    /// `loadLatestWindow` guards against. Armed by `publishInitialWindow` for
    /// end-anchored windows; the view releases it via `endInitialAnchorHold()`
    /// once the coordinator reveals the transcript.
    var isInitialAnchorHoldActive = false
    /// While the chat view animates a programmatic inset shift (the transcript
    /// scrolling with the keyboard, `ChatTranscriptOffsetShifter`), row
    /// `onAppear` positions are held and replayed once it settles. Honoring
    /// them mid-animation replaced the window as rows appeared, and a
    /// replacement drops rows above the viewport; an in-flight programmatic
    /// scroll does not re-anchor on that, so the newly exposed rows slid the
    /// window again and one keyboard show walked a far-up reader ~24 messages
    /// forward (simulator: 9 of 15 runs). See `holdWindowForProgrammaticScroll`.
    var isProgrammaticScrollHoldActive = false
    var heldVisibleIndex: Int?
    /// A held position whose replay would add rows above the window, kept
    /// until the reader next scrolls (`handleUserScrollInteractionBegan`).
    /// Prepending at rest is not re-anchored: after a keyboard-hide shift it
    /// moved the content under a reader near the window top by a row or more.
    var deferredLeadingReplayIndex: Int?
    let programmaticScrollHoldTaskKey = "programmaticScrollHold"

    // Task tracking to prevent orphaned tasks during rapid scrolling
    let taskManager = ViewModelTaskManager()
    let datasetReconcileTaskKey = "reconcileWindowAfterDatasetMutation"
    let postSyncValidationTaskKey = "validateWindowAfterSync"
    let unclassifiedRefreshCountTaskKey = "reconcileUnclassifiedRefreshCount"
    let appendedArrivalCountCheckTaskKey = "checkCountAfterAppendedArrival"
    let maximumAutomaticInitialLoadRetryCount = 1
    let maximumAutomaticPostSyncValidationRetryCount = 1
    let maximumExplicitMessageVisibilityRetryCount = 1
    let initialLoadRetryDelayNanoseconds: UInt64 = 100_000_000
    var initialLoadSignpostInterval: ChatViewPerformanceSignposts.Interval?
    var windowLoadGeneration: UInt = 0
    var messageDatasetGeneration: UInt = 0
    var postSyncValidationRetryCount = 0
    var needsDatasetReconciliationAfterCurrentLoad = false
    var needsUnclassifiedRefreshCountReconciliation = false
    var needsPostSyncDatasetReconciliation = false
    var windowLoadLifecycle: WindowLoadLifecycle = .idle
    var currentWindowLoadIntent: WindowLoadIntent? {
        if case .loadingWindow(let intent) = windowLoadLifecycle { return intent }
        return nil
    }

    init(
        conversationId: String,
        configuration: VirtualScrollConfiguration = .default,
        initialWindowPosition: InitialWindowPosition = .beginning
    ) {
        self.conversationId = conversationId
        self.configuration = configuration
        self.initialWindowPosition = initialWindowPosition
        self.viewContext = CoreDataStack.shared.viewContext
        self.makeBackgroundContext = { CoreDataStack.shared.newBackgroundContext() }
        self.rowMemoWarmer = VirtualScrollState.warmRowMemos
        self.pageLoader = VirtualScrollState.loadMessagePage
        startObservingViewContextChanges()
        loadInitialMessages()
    }

    init(
        conversationId: String,
        configuration: VirtualScrollConfiguration = .default,
        initialWindowPosition: InitialWindowPosition = .beginning,
        viewContext: NSManagedObjectContext,
        makeBackgroundContext: @escaping () -> NSManagedObjectContext,
        pageLoader: @escaping MessagePageLoader = VirtualScrollState.loadMessagePage,
        rowMemoWarmer: @escaping RowMemoWarmer = VirtualScrollState.warmRowMemos,
        autoLoad: Bool = true
    ) {
        self.conversationId = conversationId
        self.configuration = configuration
        self.initialWindowPosition = initialWindowPosition
        self.viewContext = viewContext
        self.makeBackgroundContext = makeBackgroundContext
        self.rowMemoWarmer = rowMemoWarmer
        self.pageLoader = pageLoader
        startObservingViewContextChanges()

        if autoLoad {
            loadInitialMessages()
        }
    }

    /// Notifies the scroll state that a message at the given index is now visible.
    /// Called from onAppear for each message in the LazyVStack.
    func markIndexVisible(_ index: Int) {
        // Pre-reveal onAppear reflects the hidden layout, not user intent;
        // see `isInitialAnchorHoldActive`.
        guard !isInitialAnchorHoldActive else { return }
        if isProgrammaticScrollHoldActive {
            heldVisibleIndex = index
            return
        }

        // Skip small position changes to avoid excessive updates during scroll
        // This prevents 10+ calls per scroll when each visible message fires onAppear
        guard abs(index - scrollPosition) > 2 else { return }

        // A position the reader scrolled to supersedes a deferred replay. Only
        // one that moves the window: a nearby onAppear that the guard above
        // ignores must not drop the replay without loading anything.
        deferredLeadingReplayIndex = nil

        scrollPosition = index
        updateVisibleMessages()
        preloadIfNeeded()
    }

    /// Records that the row's view entered the transcript hierarchy. Called
    /// from each row's `onAppear` with the row's `ForEach` identity,
    /// including during the hidden anchor pass, which `markIndexVisible`
    /// ignores; realization is not a position.
    func markRowRealized(_ rowID: ChatMessageDisplayIdentity) {
        realizedRowIdentities.insert(rowID)
    }

    /// Records that the row's view left the transcript hierarchy. Called from
    /// each row's `onDisappear`, so `isNewestVisibleRowRealized` reads the
    /// view's current placement; a row that never appeared is a no-op.
    func markRowUnrealized(_ rowID: ChatMessageDisplayIdentity) {
        realizedRowIdentities.remove(rowID)
    }

    /// Whether the newest published row's view is in the hierarchy. False
    /// with no rows, and false for a newest row that was published but not
    /// realized by the lazy stack (`ChatTranscriptRealizationPolicy`).
    var isNewestVisibleRowRealized: Bool {
        guard let newestVisibleRowIdentity else { return false }
        return realizedRowIdentities.contains(newestVisibleRowIdentity)
    }

    /// Holds `markIndexVisible` for `duration` while the view animates a
    /// programmatic inset shift, then replays the latest held position
    /// (`isProgrammaticScrollHoldActive`). Re-arming restarts the hold with the
    /// new duration: a later shift supersedes the earlier scroll.
    func holdWindowForProgrammaticScroll(settlingIn duration: TimeInterval) {
        isProgrammaticScrollHoldActive = true
        deferredLeadingReplayIndex = nil
        taskManager.run(programmaticScrollHoldTaskKey) { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, duration) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.releaseProgrammaticScrollHold(isUserScrolling: false)
        }
    }

    /// The reader started moving the transcript: end a programmatic-scroll
    /// hold early, or run a replay deferred at rest, now that SwiftUI
    /// re-anchors window changes against the moving content.
    func handleUserScrollInteractionBegan() {
        if isProgrammaticScrollHoldActive {
            taskManager.cancel(programmaticScrollHoldTaskKey)
            releaseProgrammaticScrollHold(isUserScrolling: true)
        } else if let index = deferredLeadingReplayIndex {
            deferredLeadingReplayIndex = nil
            replayHeldVisibleIndex(index, isUserScrolling: true)
        }
    }

    private func releaseProgrammaticScrollHold(isUserScrolling: Bool) {
        guard isProgrammaticScrollHoldActive else { return }
        isProgrammaticScrollHoldActive = false
        guard let index = heldVisibleIndex else { return }
        heldVisibleIndex = nil
        replayHeldVisibleIndex(index, isUserScrolling: isUserScrolling)
    }

    private func replayHeldVisibleIndex(_ index: Int, isUserScrolling: Bool) {
        // A window replaced meanwhile (a jump to the latest window after a
        // send) makes the held position meaningless; replaying it would pull
        // the window back toward the old range.
        guard let window = messageWindow,
              window.contains(index: index),
              !isInitialAnchorHoldActive,
              abs(index - scrollPosition) > 2 else { return }

        // The rows the load below would ask for, from the same definition
        // (`VirtualScrollWindowPolicy`): a replay whose rows start above the
        // window would prepend. Today their start is above the window exactly
        // when the position's own rows' start is (the rows kept beyond those
        // are the window's), so no test can tell this from the position's
        // rows; it keeps the check from drifting from the load.
        let requestedStartIndex = requestedWindowRows(forPosition: index).startIndex
        if requestedStartIndex < window.startIndex && !isUserScrolling {
            deferredLeadingReplayIndex = index
            return
        }

        scrollPosition = index
        // Extend rather than replace: the shift exposed a few rows at one
        // edge, and dropping the rows on the far side (above the viewport for
        // a keyboard show) moves the content under the reader even at rest.
        // An extension already leaves `bufferSize` rows of slack, so a
        // concurrent edge preload would only race it.
        if !updateVisibleMessages(extendsWindowOnOverlap: true) {
            preloadIfNeeded()
        }
    }

    /// Releases the initial-anchor hold on `markIndexVisible`; called by the
    /// view once the coordinator publishes `isReadyToShow` (a confirmed or
    /// fallback reveal, or a user-scroll takeover). `scrollPosition` stays
    /// parked at the window head until a genuine post-reveal position change.
    func endInitialAnchorHold() {
        isInitialAnchorHoldActive = false
    }

    /// Re-arms the initial-anchor hold for a restarted hidden reveal. The
    /// coordinator's empty-to-loaded restart re-hides the transcript and
    /// re-runs the anchor pass over rows published by `loadLatestWindow`,
    /// which parks `scrollPosition` at the window head but does not arm the
    /// hold itself — only `publishInitialWindow` does — so the view arms it
    /// when `isReadyToShow` drops back to false. No-op for beginning-anchored
    /// windows, which reveal at the top without an anchor pass.
    func beginInitialAnchorHold() {
        guard initialWindowPosition == .end else { return }
        isInitialAnchorHoldActive = true
    }

    var visibleRangeStartIndex: Int {
        messageWindow?.startIndex ?? 0
    }

    var isShowingLatestWindow: Bool {
        guard let messageWindow else { return false }
        return messageWindow.endIndex >= totalMessageCount ||
            !pendingInsertedMessageEvents.isEmpty
    }

    func setFollowsLatestInsertions(_ followsLatestInsertions: Bool) {
        guard self.followsLatestInsertions != followsLatestInsertions else { return }
        self.followsLatestInsertions = followsLatestInsertions
        followIntentRevision &+= 1

        if followsLatestInsertions {
            preloadNext()
        }
    }

    func shouldFollowLatestWindow(_ window: MessageWindow) -> Bool {
        followsLatestInsertions &&
            (window.endIndex >= totalMessageCount ||
                !pendingInsertedMessageEvents.isEmpty)
    }

    func isCurrentFollowIntent(_ requiredRevision: UInt?) -> Bool {
        guard let requiredRevision else { return true }
        return followsLatestInsertions && followIntentRevision == requiredRevision
    }

    func isCurrentWindow(_ window: MessageWindow) -> Bool {
        guard let currentWindow = messageWindow else { return false }
        return currentWindow.startIndex == window.startIndex &&
            currentWindow.endIndex == window.endIndex &&
            currentWindow.messageIDs == window.messageIDs
    }

    func canRestoreCapturedWindow(_ window: MessageWindow) -> Bool {
        guard windowLoadLifecycle == .idle else { return false }
        return isCurrentWindow(window)
    }

    func canStartAutomaticReconciliation(_ window: MessageWindow) -> Bool {
        guard isCurrentWindow(window) else { return false }
        switch windowLoadLifecycle {
        case .idle:
            return true
        case .loadingInitialWindow:
            return false
        case .loadingWindow(.latest(let requiredFollowIntentRevision)):
            return requiredFollowIntentRevision != nil
        case .loadingWindow(.range):
            return false
        }
    }

    var hasPendingInsertedMessagesInConversation: Bool {
        guard let conversationUUID = UUID(uuidString: conversationId) else { return false }

        return viewContext.insertedObjects.contains { object in
            guard let message = object as? Message else { return false }
            return message.conversation?.id == conversationUUID
        }
    }

    var hasUnsavedMessageChangesInConversation: Bool {
        let pending = viewContext.insertedObjects.union(viewContext.updatedObjects).union(viewContext.deletedObjects)
        return pending.contains { object in
            guard let message = object as? Message else { return false }
            // Core Data can leave a deletion from an already-committed merge in deletedObjects.
            // Its store row is gone; it is not a local pending deletion that needs the view context.
            if message.isDeleted && committedMergedDeletionIDs.contains(message.objectID) { return false }
            return belongsToCurrentConversation(message)
        }
    }

    func absoluteIndex(forVisibleIndex index: Int) -> Int? {
        guard index >= 0, index < visibleMessages.count else {
            return nil
        }

        return visibleRangeStartIndex + index
    }

    func finishWindowLoadFailure(operation: String, description: String) {
        if visibleMessages.isEmpty && initialLoadPhase == .loading {
            initialLoadFailureReason = "Messages couldn’t be loaded. Please try again."
            initialLoadPhase = .failed
        }
        Log.diagnostic(
            .chatView,
            level: .error,
            "VirtualScroll \(operation) failed conv=\(conversationId) error=\(description); preserving current window",
            category: .ui
        )
        // The deferred hand-off reads the failed load's intent to replay a
        // queued .latest/.range load, so it must run before the lifecycle
        // ends. Either way the lifecycle ends here: an intent outliving its
        // load is the reconciliation wedge the lifecycle enum exists to make
        // unrepresentable. Callers reach this terminal only for the current
        // generation.
        scheduleDeferredDatasetReconciliationIfNeeded()
        windowLoadLifecycle = .idle
        scheduleUnclassifiedRefreshCountReconciliationIfNeeded()
        schedulePostSyncDatasetReconciliationIfNeeded()
    }

    func logPreloadFailure(direction: String, description: String) {
        Log.diagnostic(
            .chatView,
            level: .error,
            "VirtualScroll \(direction) preload failed conv=\(conversationId) error=\(description); preserving current window",
            category: .ui
        )
    }

    func updateAvailabilityPhaseAfterWindowLoad(
        page: VirtualScrollMessagePage,
        messages: [ChatMessageRowModel]
    ) {
        if !messages.isEmpty {
            if initialLoadPhase == .loading && initialWindowPosition == .end {
                // This publication is resolving the initial phase, so it is
                // the reveal's transcript: it inherits the initial publish's
                // duty to arm the onAppear hold. The superseded initial
                // publish that would have armed it is dropped, and the view's
                // true-to-false isReadyToShow seam cannot fire on a first
                // open — without this arm, the hidden anchor pass runs over
                // unheld rows and the pre-reveal prepend cascade returns.
                isInitialAnchorHoldActive = true
            }
            initialLoadFailureReason = nil
            initialLoadPhase = .loaded
        } else if page.totalCount == 0 {
            initialLoadFailureReason = nil
            initialLoadPhase = .empty
        }
    }

    func expectedMessageIDCount(
        in range: Range<Int>,
        totalCount: Int
    ) -> Int {
        max(0, min(range.upperBound, totalCount) - range.lowerBound)
    }

    func beginWindowLoad(intent: WindowLoadIntent) -> UInt {
        windowLoadGeneration &+= 1
        windowLoadLifecycle = .loadingWindow(intent: intent)
        return windowLoadGeneration
    }

    func finishCancelledWindowLoad(generation: UInt) {
        guard generation == windowLoadGeneration else { return }
        windowLoadLifecycle = .idle
    }

    /// Cancels all pending tasks when the scroll state is no longer needed
    func cleanup() {
        finishInitialLoadSignpost(outcome: "cancelled")
        windowLoadGeneration &+= 1
        taskManager.cancelAll()
        isProgrammaticScrollHoldActive = false
        heldVisibleIndex = nil
        deferredLeadingReplayIndex = nil
        realizedRowIdentities.removeAll()
        windowLoadLifecycle = .idle
        needsDatasetReconciliationAfterCurrentLoad = false
        needsUnclassifiedRefreshCountReconciliation = false
        needsPostSyncDatasetReconciliation = false
        lastValidatedStoreSaveCount = nil
        storeSaveCancellable?.cancel()
        storeSaveCancellable = nil
        storeWillSaveCancellable?.cancel()
        storeWillSaveCancellable = nil
        viewContextChangesCancellable?.cancel()
        viewContextChangesCancellable = nil
        viewContextMergeCancellable?.cancel()
        viewContextMergeCancellable = nil
        committedMergedDeletionIDs.removeAll()
        syncCompletedCancellable?.cancel()
        syncCompletedCancellable = nil
        discardRowCacheNothingObserved()
    }

    /// Drops every cached row and the index memo. Nothing evicts a cached row while the chat
    /// is off screen (a full-screen Quick Look, a push: `cleanup()` stops the change
    /// observation), so none cached then is trusted afterwards: an attachment that finished
    /// downloading or a send state that changed meanwhile would come back as the old row model
    /// wherever a load reuses cached rows. A scroll slide reuses them
    /// (`resolveRowsReusingCacheThrowing`) and can supersede the full re-map `resume()`
    /// schedules, which the slide's reuse then skipped. Called twice: by `cleanup()`, so a load
    /// that lands before `resume()` (a row's `onAppear` before the chat's) re-maps, and by
    /// `resume()` before the observation restarts, because the cache refills while the chat is
    /// off screen (any `row(atAbsoluteIndex:)` or `rowForGrouping`, a body pass's included) and
    /// what it refilled then was never observed either. The published rows stay on screen; the
    /// first load after it re-maps every row it publishes.
    ///
    /// It also drops `unreportedOptimisticDeletionIDsAwaitingReload`, which guards only rows
    /// still cached: with no cached row a gone row is no candidate to be found again
    /// (`unreportedOptimisticRowDeletions` asks for one), and a reload that `cleanup()`
    /// cancelled must not leave the record standing until the next window is set (second
    /// review of PR 748).
    private func discardRowCacheNothingObserved() {
        resolvedRowsByID.removeAll()
        resolvedRowsByAbsoluteIndex.removeAll()
        unreportedOptimisticDeletionIDsAwaitingReload.removeAll()
    }

    /// Restores observation and any interrupted initial load when the chat reappears.
    func resume() {
        let wasInactive = viewContextChangesCancellable == nil
        if wasInactive {
            lastValidatedStoreSaveCount = nil
            discardRowCacheNothingObserved()
        }
        startObservingViewContextChanges()
        guard wasInactive else { return }

        if initialLoadPhase == .loading {
            loadInitialMessages()
        } else if initialLoadPhase == .loaded || initialLoadPhase == .empty {
            taskManager.run("resumeWindow") { [weak self] in
                await self?.reconcileWindowAfterResume()
            }
        }
    }

    private func reconcileWindowAfterResume() async {
        guard initialLoadPhase == .loaded else {
            await loadLatestWindow()
            return
        }
        guard let messageWindow else {
            _ = await loadLatestWindow()
            return
        }
        guard canRestoreCapturedWindow(messageWindow) else { return }
        if shouldFollowLatestWindow(messageWindow) {
            let requiredFollowIntentRevision = followIntentRevision
            let didLoadLatest = await loadLatestWindow(
                requiredFollowIntentRevision: requiredFollowIntentRevision
            )
            if didLoadLatest || isCurrentFollowIntent(requiredFollowIntentRevision) {
                return
            }
        }

        guard canRestoreCapturedWindow(messageWindow) else { return }
        await reloadHistoricalWindowClamped(
            messageWindow,
            preferPendingConversationMessages: hasPendingInsertedMessagesInConversation
        )
    }

    func finishInitialLoadSignpost(outcome: String) {
        guard let interval = initialLoadSignpostInterval else { return }
        ChatViewPerformanceSignposts.endInitialLoad(
            interval,
            conversationID: conversationId,
            outcome: outcome,
            visibleRowCount: visibleMessages.count,
            totalCount: totalMessageCount
        )
        initialLoadSignpostInterval = nil
    }

}
