import Foundation
import CoreData
import CoreGraphics
import Combine
import SwiftUI

@MainActor
final class ChatMessagesCoordinator: ObservableObject {
    enum InitialPresentationAnchor: Equatable {
        case top
        case bottom
    }

    private enum TaskKey {
        static let bottomAnchor = "bottomAnchor"
        static let initialBottomAnchor = "initialBottomAnchor"
        static let initialGeometryCheck = "initialGeometryCheck"
        static let latestWindow = "latestWindow"
        static func optimisticReplyPublication(_ messageObjectID: NSManagedObjectID) -> String {
            "optimisticReplyPublication.\(messageObjectID.uriRepresentation().absoluteString)"
        }
        static func replyAdmissionStabilization(_ messageObjectID: NSManagedObjectID) -> String {
            "replyAdmissionStabilization.\(messageObjectID.uriRepresentation().absoluteString)"
        }
        static let postRevealGeometryCheck = "postRevealGeometryCheck"
        static let compensatedShiftSettle = "compensatedShiftSettle"
        static let scrollTakeoverRelease = "scrollTakeoverRelease"
        static let pastContentEndCorrection = "pastContentEndCorrection"
        static let initialRevealWatchdog = "initialRevealWatchdog"
        static let postRevealAudit = "postRevealAudit"
    }

    private enum InitialRevealState: Equatable {
        case waitingForRows
        case pending(InitialPass)
        case ready(wasEmptyConversation: Bool)

        var isReady: Bool {
            if case .ready = self {
                return true
            }
            return false
        }
    }

    /// How the transcript came to be revealed: each way `initialRevealState`
    /// becomes `.ready`, reported through `onInitialReveal` once it has
    /// (architecture review 2026-11, chat-transcript-ui#3). The reveal rests on
    /// how the lazy stack realizes rows and where `scrollTo` lands, which the
    /// hidden pass infers from geometry; only `.confirmed` is the pass seeing
    /// the newest row realized and the bottom anchor on screen. The pass's
    /// other ends here are the bounded ways out of a pass that did not, and the
    /// last two are reveals with no pass. A pass that ends without a reveal
    /// reports nothing: one the chat's leaving the screen abandons
    /// (`handleDisappear` puts the state back to `.waitingForRows`), so counted
    /// as chat opens these reports leave out the opens a reader backed out of.
    enum InitialRevealOutcome: Equatable {
        /// The hidden pass saw the bottom anchor on screen, the newest row's
        /// view in the hierarchy, through its stabilization.
        /// `realizationNudges` is how many out-and-back nudges it took to get
        /// the newest row realized (`ChatTranscriptRealizationPolicy`): 0 is the
        /// lazy stack realizing the tail at the content end by itself, and more
        /// is a runtime that left it unrealized and was rescued.
        case confirmed(realizationNudges: Int)
        /// The pass's wall-clock deadline passed at a geometry report
        /// (`initialAnchorRevealTimeLimit`).
        case timeLimitReached
        /// The probes' retry budget ran out (`maximumInitialScrollAttempts`)
        /// with the anchor off screen or parked past the content end, or with
        /// the newest row never realized, which nudges and then plain probes
        /// spend the budget on.
        case attemptsExhausted
        /// The deadline passed with no geometry report to reveal at, and the
        /// pass's watchdog revealed it (`armInitialRevealWatchdog`).
        case watchdog
        /// The reader moved the transcript during the pass, which reveals it
        /// at once (`handleUserScrollInteraction`).
        case userScroll
        /// The conversation had no messages, so there was nothing to anchor.
        /// A first message restarts a hidden pass, which reports again.
        case emptyConversation
        /// A top-anchored presentation, which reveals its rows without a
        /// pass (`InitialPresentationAnchor.top`).
        case revealedAtTop
    }

    private enum InitialRevealPhase: Equatable {
        case awaitingGeometry
        case checkingAfterScroll
        case confirmingVisibility
        case validatingVisibility
    }

    /// Everything one hidden initial-anchor pass owns. It exists only inside
    /// `InitialRevealState.pending`: `performInitialScroll` is the one place
    /// a pass starts, with every field at its initial value, and leaving
    /// `.pending` by any route (a reveal, a user scroll, a disappear) drops
    /// all of it at once. Kept as stored properties of the coordinator, each
    /// field has to be reset by hand wherever a pass starts or ends, and one
    /// missed at any of those sites carries a pass's observation into the
    /// next.
    private struct InitialPass: Equatable {
        /// Probe scrolls charged against `maximumInitialScrollAttempts`.
        var scrollAttempts = 0
        var phase: InitialRevealPhase = .awaitingGeometry
        /// Wall-clock deadline for the pass, set when it starts. Consulted by
        /// every offscreen geometry report, and by the pass's watchdog when
        /// no report has revealed the pass within
        /// `initialRevealWatchdogGrace` of it.
        let startedAt: TimeInterval
        let revealDeadline: TimeInterval
        /// When `handleBottomAnchorGeometryUpdate` last ran during this pass,
        /// for the watchdog's log line: it tells a geometry signal that went
        /// quiet from one that kept reporting without revealing. Part of the
        /// pass, so the line never cites a report from an earlier pass or
        /// appearance as this pass's last one.
        var lastGeometryReportAt: TimeInterval?
        /// Whether any geometry update has carried a laid-out bottom-anchor
        /// frame this reveal pass. Until then, "anchor offscreen" only means
        /// "the lazy trailing anchor has not been realized", so it must not
        /// consume the bounded retry budget — and a wall-clock fallback
        /// without it means the geometry signal never proved itself, so no
        /// bottom-follow is armed.
        var hasObservedBottomAnchorGeometry = false
        /// Growth latch: every geometry event overwrites the tracked
        /// content/viewport values at the top of
        /// `handleBottomAnchorGeometryUpdate` — including events the
        /// `.checkingAfterScroll` and `.confirmingVisibility` phases then
        /// swallow. The pass spends most of its time inside those phases
        /// (checking is entered synchronously on each probe, the between
        /// state lasts about one frame), so without a latch the swallowed
        /// events would permanently consume their growth deltas and the
        /// growth-aware budget reset would almost never see production
        /// growth. The latch records the swallowed observation for the next
        /// probe. The post-reveal follow has its own, carried by
        /// `PostRevealBottomFollowState.checkingAfterScroll`.
        var didObserveGrowthDuringRecheck = false
        /// A report during this reveal pass read as parked past the content
        /// end (`isTrackedContentParkedPastEnd`). Parked reports take the
        /// offscreen path and charge the retry budget, but they are measured
        /// geometry, not the untrustworthy signal the attempts-exhausted
        /// fallback otherwise assumes, so that fallback still arms
        /// bottom-follow after one.
        var didObserveParkedPastEnd = false
        /// Nudges the pass has issued, against
        /// `maximumRealizationNudgesPerInitialPass`; also decides how each
        /// is logged (`ChatTranscriptRealizationPolicy.nudgeLog`).
        var realizationNudgesIssued = 0

        init(startedAt: TimeInterval, revealDeadline: TimeInterval) {
            self.startedAt = startedAt
            self.revealDeadline = revealDeadline
        }
    }

    /// A live post-reveal bottom follow: when it was armed and when it
    /// expires. Every active case of `PostRevealBottomFollowState` carries
    /// one, so a follow cannot be armed without an arm time, and a new
    /// follow never inherits the arm time of the one it replaces (keeping an
    /// expired follow's arm time capped every slide at a lifetime that had
    /// already run out).
    private struct BottomFollow {
        /// Bounds deadline sliding via
        /// `maximumPostRevealBottomFollowLifetime`.
        let armedAt: TimeInterval
        var deadline: TimeInterval
    }

    private enum PostRevealBottomFollowState {
        case inactive
        case following(BottomFollow)
        /// A follow scroll whose validation task is in flight
        /// (`TaskKey.postRevealGeometryCheck`). The task and
        /// `didObserveGrowth` belong to this case alone: leaving it cancels
        /// the task (the state's `didSet`) and drops the latch, so neither
        /// can outlive the scroll it describes.
        ///
        /// `didObserveGrowth` is the follow's growth latch. The in-flight
        /// validation matches on the exact deadline to detect staleness, so
        /// growth reported while it waits cannot slide the deadline; it is
        /// latched here for the validation to consume instead of being
        /// discarded with the event (see `InitialPass.didObserveGrowthDuringRecheck`
        /// for why a swallowed event's growth is otherwise lost).
        case checkingAfterScroll(BottomFollow, scrollAttempts: Int, didObserveGrowth: Bool)
        case waitingForGrowth(BottomFollow)

        var isCheckingAfterScroll: Bool {
            if case .checkingAfterScroll = self {
                return true
            }
            return false
        }
    }

    private struct OptimisticReplyPublicationAttempt {
        let id: UUID
        let task: Task<Bool, Never>
    }

    /// A transcript shift the view is animating to compensate inset growth
    /// (`handleCompensatedInsetGrowth`), during which the bottom follow holds.
    private struct CompensatedShiftHold {
        let until: TimeInterval
        /// Some overlapping shift began with the bottom anchor visible, so the
        /// shift is planned to end at the new bottom. Mid-shift layout (the
        /// lazy stack re-estimating a row by a couple of points) can still
        /// leave it short; the settle check corrects that.
        let startedAtBottom: Bool
        var didObserveGrowth: Bool
        /// False for the short hold that covers the settle check's own
        /// animated anchor (`holdThroughSettleAnchor`): its settle does not
        /// anchor again.
        var anchorsAtSettle = true
    }

    private static let maximumInitialScrollAttempts = 2
    /// Realization nudges one hidden pass may issue
    /// (`ChatTranscriptRealizationPolicy`). Growth resets the retry budget,
    /// and a nudge's own re-estimation can read as growth, so the budget
    /// alone would let a tail that never reports realized (a row whose
    /// `onAppear` never fires) nudge until the time limit. Past the cap the
    /// probes fall back to the plain bottom-anchor scroll and the budget
    /// ends the pass as before.
    private static let maximumRealizationNudgesPerInitialPass = 3
    private static let maximumPostRevealScrollAttempts = 2
    private static let postRevealBottomFollowGracePeriod: TimeInterval = 3.0
    private static let geometryChangeTolerance: CGFloat = 0.5
    /// Bottom follow armed when a compensated shift settles at the bottom,
    /// whether or not it started there. During the shift the anchor sat
    /// offscreen, so the view turned off latest-insertion following; a message
    /// that arrived then is appended when the anchor becomes visible again,
    /// usually as the shift ends, and this follow absorbs it. It is an
    /// ordinary post-reveal follow: growth slides it like any other (3s
    /// grace, 30s lifetime), and a user scroll cancels it.
    private static let compensatedShiftSettleFollowGracePeriod: TimeInterval = 1.0
    /// Frame or two after the settle anchor's animation before its hold ends.
    private static let settleAnchorHoldSlack: TimeInterval = 0.1
    /// Hard wall-clock bound on the hidden initial-anchor pass. The retry
    /// budget resets whenever content legitimately grows (async bubble loads),
    /// so an event count alone no longer terminates the pass; this deadline
    /// does, revealing the transcript rather than holding the spinner.
    private static let initialAnchorRevealTimeLimit: TimeInterval = 3.0
    /// Absolute cap on how far growth can keep sliding the post-reveal
    /// bottom-follow deadline past its arm time. Sliding exists so bubbles
    /// that finish resizing late still re-anchor; without a cap, a layout
    /// whose measured height never converges (an oscillating web bubble, a
    /// retrying remote image) would keep the follow — and its corrective
    /// scroll bursts — alive indefinitely.
    private static let maximumPostRevealBottomFollowLifetime: TimeInterval = 30.0
    /// How far the content's bottom edge may sit above the viewport's bottom
    /// edge before the transcript counts as parked past its end
    /// (`isTrackedContentParkedPastEnd`). A transcript anchored at the bottom
    /// measured its content end 0.3-1pt *below* the viewport bottom in the
    /// simulator (never parked), so the value is headroom for a landing a few
    /// points short: a two-step keyboard's return shift lands ~3pt off
    /// (`ChatTranscriptOffsetShifter`), direction unrecorded.
    private static let pastContentEndTolerance: CGFloat = 8
    /// Corrections of a parked transcript before one lands and the geometry
    /// reports it back in range. Bounds a geometry signal that keeps reading
    /// as parked, which would otherwise scroll on every quiet beat.
    private static let maximumConsecutivePastContentEndCorrections = 2
    /// How long after an automatic reveal `schedulePostRevealAudit` looks
    /// at the transcript once more. Well past the past-end correction's quiet
    /// beat (`UIConfig.initialScrollDelay`), so a park still standing then is
    /// one the correction did not, or could not, fix.
    private static let postRevealAuditDelay: TimeInterval = 1.0
    /// How long past the reveal time limit the watchdog waits before it
    /// reveals a still-pending pass itself. A working geometry signal
    /// evaluates the deadline within a re-probe or two of it (each takes
    /// `UIConfig.initialScrollDelay`), so the grace leaves the deadline to
    /// that signal and the watchdog acts only when it has gone quiet.
    private static let initialRevealWatchdogGrace: TimeInterval = 1.0

    /// `Task.sleep`, the default for `sleep` and `watchdogSleep`. A
    /// `nonisolated` function rather than a stored closure: the initializers'
    /// default-argument expressions evaluate outside the main actor, where a
    /// main-actor-isolated static property cannot be referenced (a compile
    /// error under this project's language mode, not a warning).
    nonisolated static func systemSleep(_ nanoseconds: UInt64) async {
        try? await Task.sleep(nanoseconds: nanoseconds)
    }

    struct BottomAnchorStep: Equatable {
        /// What the view scrolls to for this step.
        enum Kind: Equatable {
            /// `scrollTo(bottomID, anchor: .bottom)`: the trailing 1pt anchor
            /// at the viewport bottom.
            case bottomAnchor
            /// The hidden pass's realization nudge: a real offset change away
            /// from the content end (`ChatTranscriptRealizationPolicy`), which
            /// the coordinator follows with a `.bottomAnchor` step one frame
            /// later. Issued only while the transcript is hidden.
            case realizationNudge
        }

        let delay: TimeInterval
        let animated: Bool
        let logMessage: String
        var kind: Kind = .bottomAnchor
    }

    struct PostSendAnchorIntent: Equatable {
        fileprivate let userScrollInteractionRevision: UInt
        /// Set only by `beginLocalReplySend`, which registers the send as in
        /// flight until `endLocalReplySend`.
        fileprivate let localReplySendID: UUID?
    }

    typealias BottomAnchorAction = @MainActor (BottomAnchorStep) -> Void
    typealias SenderGroupingLoader = ([String]) async -> [String: String]
    typealias LatestWindowLoader = (Int?) async -> Void
    typealias MessageVisibilityEnsurer = (NSManagedObjectID) async -> Bool
    typealias MessagePublicationCheck = (NSManagedObjectID) -> Bool
    typealias Sleep = (UInt64) async -> Void
    typealias Now = () -> TimeInterval

    @Published private(set) var isReadyToShow = false
    /// True while readiness came from revealing an empty conversation — the
    /// one ready state `handleMessageCountChange` restarts a hidden reveal
    /// from when messages arrive. The view must not treat it as a terminal
    /// reveal (releasing the initial-anchor hold on a re-publish against it
    /// would strip the restarted pass of its onAppear protection).
    var isRevealRestartableFromEmpty: Bool {
        initialRevealState == .ready(wasEmptyConversation: true)
    }
    @Published private(set) var contactRefreshToken = 0
    @Published private(set) var senderGroupingKeysByEmail: [String: String] = [:]
    @Published private(set) var initialAnchorGeometryCheckID = UUID()
    @Published private(set) var isUserScrollTakeoverActive = false

    private let loadLatestWindowIfNeeded: LatestWindowLoader
    private let ensureVisibleMessage: MessageVisibilityEnsurer
    /// Whether a row is already in the published window, so the post-send
    /// anchor can scroll without waiting for layout of a row it just loaded.
    private let isMessagePublished: MessagePublicationCheck
    private let markConversationAsReadIfNeeded: () -> Void
    /// Marks the arrivals it is handed read where they are unread INBOX messages, and returns
    /// those it marked: the ones `announceArrivals` is told of.
    private let markUnreadInboxMessagesAsReadIfNeeded: ([NSManagedObjectID]) -> [NSManagedObjectID]
    /// Announces, to VoiceOver, the arrivals the chat has just marked read
    /// (`ChatAnnouncer.announceArrivals`; architecture review 2026-11,
    /// gap-accessibility-architecture#2). Told the IDs in the turn they are marked.
    private let announceArrivals: ([NSManagedObjectID]) -> Void
    /// Speaks the chat's announcements (queued, so none cuts another off).
    private let announcer: ChatAnnouncer
    private let initializeReplyingTo: (Message?) -> Void
    private let updateReplyingToIfNewSubject: (Message?) -> Void
    private let loadResolvedDisplayName: () -> Void
    private let prefetchSenderContacts: ([String]) -> Void
    private let cancelPrefetch: () -> Void
    private let loadSenderGroupingKeys: SenderGroupingLoader
    private let sleep: Sleep
    /// Sleeps for the reveal watchdog and the post-reveal audit, the two
    /// long timers. Kept apart from `sleep`, which paces the short re-probes:
    /// tests script those through `sleep` call by call, and a long timer
    /// sharing it would consume and reorder their calls.
    private let watchdogSleep: Sleep
    private let now: Now
    private let pinsContentEndWhileHidden: Bool
    private let initialPresentationAnchor: InitialPresentationAnchor
    /// Told how each reveal happened, right after `isReadyToShow` became
    /// true for it (`InitialRevealOutcome`). Once per reveal: an empty
    /// conversation's reveal and the pass a first message restarts are two.
    /// The hosted reveal test reads it; the app signposts the separate metrics callback.
    private let onInitialReveal: @MainActor (InitialRevealOutcome) -> Void
    private let onInitialRevealMetrics: @MainActor (InitialRevealOutcome, Int) -> Void
    private let taskManager = ViewModelTaskManager()
    /// The one writer of `isReadyToShow`: the transcript is revealed exactly
    /// while this is `.ready`. The hidden pass's own state lives inside
    /// `.pending` (`InitialPass`).
    private var initialRevealState: InitialRevealState = .waitingForRows {
        didSet {
            // Assigned only on a change: `isReadyToShow` is published, and
            // the pass rewrites this state on every geometry report.
            let isReady = initialRevealState.isReady
            if isReadyToShow != isReady {
                isReadyToShow = isReady
            }
        }
    }
    private var isTrackedBottomAnchorVisible = false
    /// The newest displayed row's view is in the transcript hierarchy, as of
    /// the latest geometry update (`VirtualScrollState.isNewestVisibleRowRealized`).
    /// The hidden pass confirms only with it: anchor geometry that reads
    /// correct over an unrealized tail is the blank open
    /// (`ChatTranscriptRealizationPolicy`).
    private var isTrackedNewestRowRealized = false
    private var trackedContentMinY: CGFloat?
    private var trackedContentHeight: CGFloat?
    private var trackedViewportHeight: CGFloat?
    /// The viewport's width as of the latest geometry update, beside its height: a change of
    /// either is a resize (`ChatTranscriptResizeFollowPolicy`). Nil before the first report.
    private var trackedViewportWidth: CGFloat?
    /// Whether the transcript showed its latest window as of the latest geometry update. A
    /// follow armed by a change of text size or a resize asks it: at the end of a historical
    /// window the anchor reads as on screen, and a follow there would chase each page that
    /// loads below the reader down through history.
    private var isTrackedShowingLatestWindow = true
    /// The text size of the latest geometry update. A report under another
    /// size is the first under the new one, and the reading before it is the
    /// one `ChatTranscriptTextSizeFollowPolicy` decides from. Nil before the
    /// first report.
    private var trackedTextSize: DynamicTypeSize?
    /// The reader's finger is on the transcript, as of the latest geometry
    /// update (the view re-reports geometry when its drag state changes).
    private var isTrackedUserScrollInteractionActive = false
    /// The scroll view itself is in a user-driven phase (tracking, interacting
    /// or decelerating). That covers what the transcript's 2pt drag gesture
    /// misses: trackpad and mouse-wheel scrolling, and a finger resting before
    /// it moves. Reported only where `ChatTranscriptOffsetShifter` observes
    /// scroll phases (iOS 26+); below that the drag flag stands alone.
    private var isTrackedScrollPhaseUserDriven = false
    private var consecutivePastContentEndCorrections = 0
    /// The shortest tracked content height seen parked during the current
    /// parked stretch: lowered when a correction fires and whenever a parked
    /// report restarts the count. A parked report with content shorter than
    /// this restarts the count of `maximumConsecutivePastContentEndCorrections`:
    /// the content changed under the correction, so it is not the stuck
    /// signal the bound exists for. The suspected case (not observed on
    /// device) is the lazy stack re-measuring rows a correction realized,
    /// with real heights under the estimates its scroll was planned with,
    /// which moves the content end up past a landing that was right when
    /// made. Any other new low (a spacer or bubble shrinking) restarts it
    /// too, which is harmless. The restart itself records the new low: a low
    /// that only ever shows up between corrections (reported, then
    /// re-estimated back up before the quiet beat fires) would otherwise read
    /// as new on every swing and restart the count forever. Each restart
    /// therefore needs a height below every height this stretch has seen,
    /// and `frame(minHeight:)` floors the content at the viewport height, so
    /// restarts are finite.
    private var smallestParkedContentHeight: CGFloat?
    /// The correction bound was reached and logged for the current parked
    /// stretch; logged once, since every later geometry report re-reaches it.
    private var didLogPastContentEndCorrectionBound = false
    /// The post-reveal bottom follow. Assign the next state and nothing
    /// else: the arm time and the growth latch travel in the cases, and the
    /// validation task is cancelled here.
    private var postRevealBottomFollowState: PostRevealBottomFollowState = .inactive {
        didSet {
            // The validation task belongs to `.checkingAfterScroll`
            // (`requestPostRevealBottomScroll` starts it on entry, and a
            // retry replaces it under the same key), so it is cancelled on
            // the way out, here, for every exit at once. That is tidiness
            // more than protection: a validation that outlives its scroll
            // finds the state changed and returns, and no coordinator test
            // fails without this. What must not outlive the case is the
            // growth latch, which would let a phantom observation buy the
            // next follow a scroll, and it cannot: the case carries it.
            if oldValue.isCheckingAfterScroll && !postRevealBottomFollowState.isCheckingAfterScroll {
                taskManager.cancel(TaskKey.postRevealGeometryCheck)
            }
        }
    }
    private var compensatedShiftHold: CompensatedShiftHold?
    private var hasCapturedInitialUnreadSnapshot = false
    private var isVisible = false
    private var userScrollInteractionRevision: UInt = 0
    private var optimisticReplyPublicationAttempts: [
        NSManagedObjectID: OptimisticReplyPublicationAttempt
    ] = [:]
    /// Local reply sends between `beginLocalReplySend` and
    /// `endLocalReplySend`. That spans the whole of `sendReply`, local MIME
    /// and attachment preflight included, so being in flight alone must not
    /// silence count-change scrolls (`isCountChangeOwnedByLocalReplySend`).
    private var localReplySendsInFlight = Set<UUID>()
    /// The subset of `localReplySendsInFlight` whose optimistic-publication
    /// anchor has not finished yet: the short stretch from the tap to the
    /// send's one scroll, during which that anchor owns every count-change
    /// scroll (it targets the bottom anchor, so it also covers anything else
    /// that lands meanwhile).
    private var localReplySendsAwaitingPublication = Set<UUID>()
    /// When the latest post-send animated scroll finishes. The admission step
    /// waits it out rather than snapping over a slide still in flight. The slide
    /// that takes a send's waiting scroll's place for a sent reply's echo records
    /// it as well (`handleSentReplyEchoContentPublished`).
    private var postSendAnimatedScrollSettlesAt: TimeInterval = 0
    private var pendingAutoReadMessageIDsByEventID: [UUID: [NSManagedObjectID]] = [:]
    /// Successive layouts can coalesce before SwiftUI reports their geometry. Only the
    /// newest layout can confirm that these arrivals have reached the visible bottom.
    private var pendingArrivalLayoutID: UUID?
    private var pendingArrivalMessageIDs: [NSManagedObjectID] = []

    /// A count can change before the asynchronous latest-window reload publishes its rows.
    private struct CountChangeScroll {
        let messageCount: Int
        let stabilizeForComposer: Bool
        /// The scroll a sent reply's echo parks when sync swaps it in
        /// (`handleSentReplyEchoSwap`), not an arrival's. Deliberately no default: the echo's
        /// publication in its bubble takes what an arrival's slide records from an arrival's
        /// waiting scroll and never from this one (`scheduleCountChangeScroll`).
        let isSentReplyEchoSwaps: Bool
    }
    private var countScrollAwaitingArrivalRefresh: CountChangeScroll?
    private var countScrollRevision: UInt = 0

    /// Whether a scroll's task is inside a load of the latest window now. Written by that
    /// task around each load (`scheduleBottomAnchor`) and read by the scroll that takes its
    /// place, both on the main actor.
    private final class WindowLoadMark {
        var isInFlight = false
    }

    /// The scroll last scheduled under `TaskKey.bottomAnchor`, and the two things it does
    /// besides reaching the bottom. The scrolls `scrollToBottom` schedules (an arrival's, a
    /// send's, the keyboard's, the field's, and the one that answers a sent reply's echo
    /// published in its bubble) all run under that one key, so one scheduled while another
    /// waits cancels it (`ViewModelTaskManager.run`), and the echo's takes these over from
    /// the one it cancels (`handleSentReplyEchoContentPublished`).
    private struct WaitingBottomScroll {
        let task: Task<Void, Never>
        /// The scroll loads the latest window before its steps and before each of them, and a
        /// load cancelled under it publishes nothing and hands on no merge that was left to
        /// it (`VirtualScrollState.loadLatestWindow`, `finishCancelledWindowLoad`).
        let reloadsLatestWindow: Bool
        let knownTotalCount: Int?
        /// The scroll's own gate. One it has closed loads nothing more: it returns at its next
        /// check, unless it is inside a load, which publishes all the same.
        let isCurrent: @MainActor () -> Bool
        let windowLoad: WindowLoadMark
        /// What the scroll's slide records as it is made (an arrival's `arrivalSlideSettlesAt`,
        /// a send's `postSendAnimatedScrollSettlesAt`), for the slide of a scroll that takes
        /// its place. Nil for a scroll whose slide records nothing, and for the one a sent
        /// reply's echo parks: its own slide records as an arrival's does, and it hands
        /// nothing on (`scheduleCountChangeScroll`). The scroll records its own slide itself,
        /// in its step closure; a slide made in its place after that is recorded once more,
        /// which moves the time the first was to settle at to the second's.
        let recordSlide: (@MainActor () -> Void)?
    }
    /// Nothing clears this, on purpose: it is believed only while its task is still the one
    /// the manager holds under the key (`waitingBottomScroll`), which a scroll that ended, one
    /// a drag or the chat's leaving the screen cancelled and one a later scroll replaced are
    /// not. A flag beside the key would have to be put back at each of those sites.
    private var lastScheduledBottomScroll: WaitingBottomScroll?

    /// The scroll that holds `TaskKey.bottomAnchor` now. One past its last ask for the window
    /// still reads as one that would have loaded while its gate is open: in its last step's
    /// yield, or returned and holding the key for one more hop (`ViewModelTaskManager.run`).
    /// The scroll in its place then asks more than was owed, and each ask is the guarded one
    /// (`VirtualScrollState.loadLatestWindowIfNeeded`).
    private var waitingBottomScroll: WaitingBottomScroll? {
        guard let scheduled = lastScheduledBottomScroll,
              taskManager.task(for: TaskKey.bottomAnchor) == scheduled.task else {
            return nil
        }
        return scheduled
    }

    /// An arrival published during our slide shares its landing. Starting another
    /// animation near the end can briefly scroll back toward history. The slide that takes an
    /// arrival's waiting scroll's place for a sent reply's echo counts as ours too
    /// (`handleSentReplyEchoContentPublished`); one that takes the place of the scroll the
    /// echo's own swap parked does not.
    private var arrivalSlideSettlesAt: TimeInterval = 0
    private var isProgrammaticScrollAnimating = false
    private var arrivalLandingAfterAnimation: (revision: UInt, step: BottomAnchorStep, stabilizeForComposer: Bool)?

    /// Arrivals laid out at the bottom of the latest window while nobody could be looking at
    /// the chat (`ChatView.isChatActiveAndUncovered` false: the Mac's window behind another
    /// app, the iPhone's scene not active, a sheet over the chat), in the order they came, each
    /// once. Kept until the chat is one someone can look at again, which marks them if the
    /// reader is still at its bottom and forgets them either way
    /// (`handleChatActiveAndUncoveredChange`). They were dropped before 2026-12-01, so mail
    /// that came in behind another app stayed unread after the user came back and read it
    /// (Kevin, 2026-12-01).
    ///
    /// Only these are marked on a return, never the conversation's unread mail whole: a chat
    /// the user marked unread on purpose stays unread through a switch to another app.
    private var arrivalsShownWithNobodyLooking: [NSManagedObjectID] = []

    init(
        scrollState: VirtualScrollState,
        viewModel: ChatViewModel,
        chatDependencies: ChatDependencies,
        initialPresentationAnchor: InitialPresentationAnchor,
        pinsContentEndWhileHidden: Bool,
        announcer: ChatAnnouncer? = nil,
        sleep: @escaping Sleep = ChatMessagesCoordinator.systemSleep,
        now: @escaping Now = { ProcessInfo.processInfo.systemUptime },
        watchdogSleep: @escaping Sleep = ChatMessagesCoordinator.systemSleep,
        onInitialReveal: @escaping @MainActor (InitialRevealOutcome) -> Void = { _ in },
        onInitialRevealMetrics: @escaping @MainActor (InitialRevealOutcome, Int) -> Void = { _, _ in }
    ) {
        self.loadLatestWindowIfNeeded = { knownTotalCount in
            await scrollState.loadLatestWindowIfNeeded(knownTotalCount: knownTotalCount)
        }
        self.ensureVisibleMessage = { messageObjectID in
            await scrollState.ensureVisibleMessage(messageObjectID)
        }
        self.isMessagePublished = { messageObjectID in
            scrollState.visibleMessages.contains { $0.objectID == messageObjectID }
        }
        self.markConversationAsReadIfNeeded = {
            viewModel.markConversationAsReadIfNeeded()
        }
        self.markUnreadInboxMessagesAsReadIfNeeded = { messageObjectIDs in
            viewModel.markUnreadInboxMessagesAsReadIfNeeded(messageObjectIDs: messageObjectIDs)
        }
        // Nil for the app's own: VoiceOver's (a default argument cannot make one, since it is
        // evaluated off the main actor).
        let announcer = announcer ?? ChatAnnouncer()
        // The announcement is built from the published rows' values in this turn, the turn
        // the arrivals are marked, never from a store read or a later task.
        self.announceArrivals = { messageObjectIDs in
            let marked = Set(messageObjectIDs)
            announcer.announceArrivals(scrollState.visibleMessages.filter { marked.contains($0.objectID) })
        }
        self.announcer = announcer
        self.initializeReplyingTo = { lastMessage in
            viewModel.initializeReplyingTo(lastMessage: lastMessage)
        }
        self.updateReplyingToIfNewSubject = { lastMessage in
            viewModel.updateReplyingToIfNewSubject(lastMessage: lastMessage)
        }
        self.loadResolvedDisplayName = {
            viewModel.loadResolvedDisplayName()
        }
        self.prefetchSenderContacts = { senderEmails in
            viewModel.prefetchSenderContacts(senderEmails: senderEmails)
        }
        self.cancelPrefetch = {
            viewModel.cancelPrefetch()
        }
        self.loadSenderGroupingKeys = { senderEmails in
            await chatDependencies.contacts.participantLoader.senderGroupingKeys(for: senderEmails)
        }
        self.sleep = sleep
        self.watchdogSleep = watchdogSleep
        self.now = now
        self.pinsContentEndWhileHidden = pinsContentEndWhileHidden
        self.initialPresentationAnchor = initialPresentationAnchor
        self.onInitialReveal = onInitialReveal
        self.onInitialRevealMetrics = onInitialRevealMetrics
    }

    init(
        initialPresentationAnchor: InitialPresentationAnchor = .bottom,
        pinsContentEndWhileHidden: Bool,
        loadLatestWindowIfNeeded: @escaping LatestWindowLoader,
        markConversationAsReadIfNeeded: @escaping () -> Void,
        markUnreadInboxMessagesAsReadIfNeeded: @escaping ([NSManagedObjectID]) -> Void = { _ in },
        // The IDs the mark marked, of those it was handed; nil for all of them. A test that
        // needs the app's answer (only unread INBOX messages, never the echo of a reply) gives
        // a subset here.
        markedUnreadInboxMessageIDs: (([NSManagedObjectID]) -> [NSManagedObjectID])? = nil,
        announceArrivals: @escaping ([NSManagedObjectID]) -> Void = { _ in },
        announcer: ChatAnnouncer? = nil,
        initializeReplyingTo: @escaping (Message?) -> Void,
        updateReplyingToIfNewSubject: @escaping (Message?) -> Void,
        loadResolvedDisplayName: @escaping () -> Void,
        prefetchSenderContacts: @escaping ([String]) -> Void,
        cancelPrefetch: @escaping () -> Void,
        loadSenderGroupingKeys: @escaping SenderGroupingLoader,
        sleep: @escaping Sleep,
        now: @escaping Now = { ProcessInfo.processInfo.systemUptime },
        ensureVisibleMessage: @escaping MessageVisibilityEnsurer = { _ in true },
        isMessagePublished: @escaping MessagePublicationCheck = { _ in false },
        watchdogSleep: @escaping Sleep = ChatMessagesCoordinator.systemSleep,
        onInitialReveal: @escaping @MainActor (InitialRevealOutcome) -> Void = { _ in },
        onInitialRevealMetrics: @escaping @MainActor (InitialRevealOutcome, Int) -> Void = { _, _ in }
    ) {
        self.loadLatestWindowIfNeeded = loadLatestWindowIfNeeded
        self.ensureVisibleMessage = ensureVisibleMessage
        self.isMessagePublished = isMessagePublished
        self.markConversationAsReadIfNeeded = markConversationAsReadIfNeeded
        self.markUnreadInboxMessagesAsReadIfNeeded = { messageObjectIDs in
            markUnreadInboxMessagesAsReadIfNeeded(messageObjectIDs)
            return markedUnreadInboxMessageIDs?(messageObjectIDs) ?? messageObjectIDs
        }
        self.announceArrivals = announceArrivals
        // Nil for one that speaks nothing.
        self.announcer = announcer ?? ChatAnnouncer(post: { _ in })
        self.initializeReplyingTo = initializeReplyingTo
        self.updateReplyingToIfNewSubject = updateReplyingToIfNewSubject
        self.loadResolvedDisplayName = loadResolvedDisplayName
        self.prefetchSenderContacts = prefetchSenderContacts
        self.cancelPrefetch = cancelPrefetch
        self.loadSenderGroupingKeys = loadSenderGroupingKeys
        self.sleep = sleep
        self.watchdogSleep = watchdogSleep
        self.now = now
        self.pinsContentEndWhileHidden = pinsContentEndWhileHidden
        self.initialPresentationAnchor = initialPresentationAnchor
        self.onInitialReveal = onInitialReveal
        self.onInitialRevealMetrics = onInitialRevealMetrics
    }

    func handleAppear(
        messageCount: Int,
        lastMessage: Message?,
        visibleMessages: [ChatMessageRowModel],
        senderGroupingMessages: [ChatMessageRowModel],
        totalMessageCount: Int,
        isInitialWindowLoaded: Bool,
        scrollAction: @escaping BottomAnchorAction
    ) {
        isVisible = true
        if !hasCapturedInitialUnreadSnapshot {
            hasCapturedInitialUnreadSnapshot = true
            markConversationAsReadIfNeeded()
        }
        initializeReplyingTo(lastMessage)

        startInitialAnchorIfPossible(
            messageCount: messageCount,
            visibleMessages: visibleMessages,
            totalMessageCount: totalMessageCount,
            isInitialWindowLoaded: isInitialWindowLoaded,
            reason: "appear",
            scrollAction: scrollAction
        )

        loadResolvedDisplayName()
        prefetchVisibleContent(from: visibleMessages)
        refreshSenderGroupingKeys(using: senderGroupingMessages)
    }

    func handleInitialWindowLoaded(
        messageCount: Int,
        visibleMessages: [ChatMessageRowModel],
        senderGroupingMessages: [ChatMessageRowModel],
        totalMessageCount: Int,
        scrollAction: @escaping BottomAnchorAction
    ) {
        Log.diagnostic(
            .chatView,
            level: .info,
            "ChatView initial window loaded messages=\(messageCount) visible=\(visibleMessages.count) total=\(totalMessageCount)",
            category: .ui
        )
        startInitialAnchorIfPossible(
            messageCount: messageCount,
            visibleMessages: visibleMessages,
            totalMessageCount: totalMessageCount,
            isInitialWindowLoaded: true,
            reason: "initial-window-loaded",
            scrollAction: scrollAction
        )
        prefetchVisibleContent(from: visibleMessages)
        refreshSenderGroupingKeys(using: senderGroupingMessages)
    }

    func handleDisappear() {
        isVisible = false
        isProgrammaticScrollAnimating = false
        postRevealBottomFollowState = .inactive
        compensatedShiftHold = nil
        if isUserScrollTakeoverActive {
            isUserScrollTakeoverActive = false
        }
        isTrackedUserScrollInteractionActive = false
        isTrackedScrollPhaseUserDriven = false
        consecutivePastContentEndCorrections = 0
        smallestParkedContentHeight = nil
        didLogPastContentEndCorrectionBound = false
        discardPendingArrivals()
        arrivalsShownWithNobodyLooking.removeAll()
        optimisticReplyPublicationAttempts.values.forEach { $0.task.cancel() }
        optimisticReplyPublicationAttempts.removeAll()
        localReplySendsInFlight.removeAll()
        localReplySendsAwaitingPublication.removeAll()
        postSendAnimatedScrollSettlesAt = 0
        taskManager.cancelAll()
        cancelPrefetch()
        if !isReadyToShow {
            // A pass still pending ends here, and its `InitialPass` with it;
            // the next appear starts a fresh one.
            initialRevealState = .waitingForRows
        }
    }

    func handleDisplayedMessagesChange(
        oldIDs: [NSManagedObjectID],
        newIDs: [NSManagedObjectID],
        visibleMessages: [ChatMessageRowModel],
        senderGroupingMessages: [ChatMessageRowModel],
        messageCount: Int,
        totalMessageCount: Int,
        isInitialWindowLoaded: Bool,
        scrollAction: @escaping BottomAnchorAction
    ) {
        startInitialAnchorIfPossible(
            messageCount: messageCount,
            visibleMessages: visibleMessages,
            totalMessageCount: totalMessageCount,
            isInitialWindowLoaded: isInitialWindowLoaded,
            reason: "displayed-messages-change",
            scrollAction: scrollAction
        )

        if oldIDs != newIDs {
            prefetchVisibleContent(from: visibleMessages)
            refreshSenderGroupingKeys(using: senderGroupingMessages)
        }
    }

    /// The first of an arrival's three steps to being marked read: mail came into the chat with
    /// the transcript resting at the bottom of its latest window. The second
    /// (`handleRefreshedInsertedMessageEvent`) is the window publishing it, and the third
    /// (`handleLatestWindowLayout`) the layout that shows it.
    ///
    /// Whether anyone can be looking at the chat is asked once, at the third: an arrival that
    /// comes while nobody is (`ChatView.isChatActiveAndUncovered`) is carried through the first
    /// two like any other and held at the third, where it used to be dropped here. So the order
    /// in which the layout and the chat's return to the front reach this coordinator does not
    /// matter: a layout made after the return marks the arrival, and one made before it holds
    /// the arrival for the return (`handleChatActiveAndUncoveredChange`).
    func handleInsertedVisibleMessageEvent(
        _ event: VirtualScrollInsertedMessageEvent,
        isShowingLatestWindow: Bool,
        isBottomAnchorVisible: Bool
    ) {
        guard !event.messageIDs.isEmpty,
              isReadyToShow,
              isVisible,
              isShowingLatestWindow,
              isBottomAnchorVisible else {
            return
        }

        pendingAutoReadMessageIDsByEventID[event.id] = event.messageIDs
    }

    func handleRefreshedInsertedMessageEvent(
        _ refresh: VirtualScrollInsertedMessageRefresh,
        currentLayoutID: UUID,
        scrollAction: @escaping BottomAnchorAction
    ) {
        guard refresh.layoutID == currentLayoutID else { return }
        let registeredIDs = pendingAutoReadMessageIDsByEventID.removeValue(forKey: refresh.eventID) ?? []
        guard isReadyToShow, isVisible, !refresh.publishedLatestWindowIDs.isEmpty else {
            discardPendingArrivals()
            return
        }
        if pendingArrivalLayoutID != refresh.layoutID {
            // A backdated insertion can publish a new layout without contributing a read.
            // Carry forward only already-eligible IDs that the new latest window still shows.
            pendingArrivalMessageIDs.removeAll { !refresh.publishedLatestWindowIDs.contains($0) }
        }
        let eligibleIDs = Set(refresh.messageIDsInLatestWindow)
        pendingArrivalMessageIDs.append(contentsOf: registeredIDs.filter(eligibleIDs.contains))
        pendingArrivalLayoutID = pendingArrivalMessageIDs.isEmpty ? nil : refresh.layoutID

        if pendingAutoReadMessageIDsByEventID.isEmpty, let request = countScrollAwaitingArrivalRefresh {
            countScrollAwaitingArrivalRefresh = nil
            scheduleCountChangeScroll(request, windowAlreadyPublished: true, scrollAction: scrollAction)
        }
    }

    func hasPendingArrivals(for layoutID: UUID) -> Bool {
        pendingArrivalLayoutID == layoutID
    }

    private func discardPendingArrivals() {
        countScrollRevision &+= 1
        countScrollAwaitingArrivalRefresh = nil
        arrivalSlideSettlesAt = 0
        arrivalLandingAfterAnimation = nil
        pendingAutoReadMessageIDsByEventID.removeAll()
        pendingArrivalLayoutID = nil
        pendingArrivalMessageIDs.removeAll()
    }

    /// A lazy anchor may have no frame yet or be outside the viewport partway through
    /// the count-change scroll. Only its visible landing confirms a read. A reader taking
    /// over the scroll discards the pending arrivals before a later landing can mark them.
    func handleLatestWindowLayout(
        layoutID: UUID,
        hasBottomAnchorGeometry: Bool,
        isChatActiveAndUncovered: Bool,
        isShowingLatestWindow: Bool,
        isBottomAnchorVisible: Bool
    ) {
        guard hasPendingArrivals(for: layoutID), hasBottomAnchorGeometry else { return }
        guard isReadyToShow, isVisible, isShowingLatestWindow else {
            discardPendingArrivals()
            return
        }
        guard isBottomAnchorVisible else { return }

        var seenMessageIDs = Set<NSManagedObjectID>()
        let verifiedMessageIDs = pendingArrivalMessageIDs.filter { seenMessageIDs.insert($0).inserted }
        pendingArrivalLayoutID = nil
        pendingArrivalMessageIDs.removeAll()
        guard isChatActiveAndUncovered else {
            // Shown at the chat's bottom with nobody looking: not marked now, and not dropped
            // either. The return to the chat marks them (`handleChatActiveAndUncoveredChange`).
            let alreadyHeld = Set(arrivalsShownWithNobodyLooking)
            arrivalsShownWithNobodyLooking.append(
                contentsOf: verifiedMessageIDs.filter { !alreadyHeld.contains($0) }
            )
            return
        }
        markArrivalsReadAndAnnounce(verifiedMessageIDs)
    }

    /// `ChatView.isChatActiveAndUncovered` changed. When it turns true, someone can look at
    /// the chat again: the Mac's window came forward, the iPhone's scene became active, or
    /// whatever covered the chat closed. The arrivals laid out at its bottom while nobody could
    /// (`arrivalsShownWithNobodyLooking`) are marked read then, and announced as the arrivals
    /// of one layout are, if the transcript still rests at the bottom of its latest window; a
    /// reader who comes back to it scrolled away has not been shown them, and they stay unread
    /// as an arrival that comes while the reader is scrolled away does. Either way they are
    /// forgotten here: this is asked once per return, not again at a later scroll.
    ///
    /// Nothing else is marked. Marking the conversation's unread mail whole here, as the
    /// chat's first appearance does, would undo a Mark as Unread the user chose for the open
    /// chat every time they switched apps (Kevin's decision to mark on return, 2026-12-01; the
    /// limit to these arrivals is this change's own).
    func handleChatActiveAndUncoveredChange(
        isChatActiveAndUncovered: Bool,
        isShowingLatestWindow: Bool,
        isBottomAnchorVisible: Bool
    ) {
        guard isChatActiveAndUncovered else { return }
        let heldMessageIDs = arrivalsShownWithNobodyLooking
        arrivalsShownWithNobodyLooking.removeAll()
        guard !heldMessageIDs.isEmpty,
              isReadyToShow,
              isVisible,
              isShowingLatestWindow,
              isBottomAnchorVisible else {
            return
        }
        markArrivalsReadAndAnnounce(heldMessageIDs)
    }

    /// Marks `messageIDs` read where they are unread INBOX messages and announces those it
    /// marked: what the mark marked, in the turn it was marked, as one announcement, so a
    /// VoiceOver user hears of the mail Gmail is about to be told they read (architecture
    /// review 2026-11, gap-accessibility-architecture#2). The mark answers only unread INBOX
    /// messages, so the user's own echo, an arrival already read and one not in the INBOX are
    /// not announced.
    private func markArrivalsReadAndAnnounce(_ messageIDs: [NSManagedObjectID]) {
        let markedMessageIDs = markUnreadInboxMessagesAsReadIfNeeded(messageIDs)
        if !markedMessageIDs.isEmpty {
            announceArrivals(markedMessageIDs)
        }
    }

    /// The user's own rows' send statuses changed between two passes of the transcript
    /// (`ChatTranscriptAnnouncementPolicy.ownSendStatuses`): announces each reply that left
    /// `.sending` for Not sent, Delivery unknown or Send failed, while someone can be looking
    /// at this chat. Send outcomes themselves are the send path's; this only speaks what the
    /// rows already show.
    func handleOwnSendStatusesChange(
        old: [ChatMessageDisplayIdentity: MessageSendStatusPresentation],
        new: [ChatMessageDisplayIdentity: MessageSendStatusPresentation],
        isChatActiveAndUncovered: Bool
    ) {
        guard isReadyToShow, isVisible, isChatActiveAndUncovered else { return }
        announcer.announceSendOutcomes(old: old, new: new)
    }

    /// Advances the initial reveal only from actual bottom-anchor geometry.
    ///
    /// Call this whenever the bottom anchor first lays out or its frame/viewport changes.
    /// A visible anchor starts a delayed confirmation. The content is revealed only if
    /// the anchor remains visible through that delay. If late layout moves the anchor
    /// offscreen, up to two nonanimated scrolls are requested. The content is revealed
    /// as a fallback after both attempts so a bad geometry signal cannot block the chat.
    /// A transcript parked past its content end counts as offscreen for the reveal,
    /// and after the reveal it is scrolled back once the geometry is quiet
    /// (`isTrackedContentParkedPastEnd`).
    func handleBottomAnchorGeometryUpdate(
        isBottomAnchorVisible: Bool,
        // Deliberately no default: "offscreen" with a never-laid-out anchor
        // frame must not charge the initial retry budget, so every caller
        // decides this explicitly. (Tests use a defaulted overload in their
        // own target.)
        hasBottomAnchorGeometry: Bool,
        // Deliberately no default either: whether the newest row's view is
        // in the hierarchy is the one signal that tells a filled viewport
        // from a lazy stack that left its tail unrealized
        // (`ChatTranscriptRealizationPolicy`), so every caller decides it.
        // (Tests use a defaulted overload in their own target.)
        isNewestRowRealized: Bool,
        isUserScrollInteractionActive: Bool = false,
        contentMinY: CGFloat? = nil,
        contentHeight: CGFloat? = nil,
        viewportHeight: CGFloat? = nil,
        viewportWidth: CGFloat? = nil,
        // Deliberately no default, as the text size: whether the window is the latest is
        // one of the terms of both follows a geometry report can arm (`isTrackedShowingLatestWindow`).
        // (Tests use a defaulted overload in their own target.)
        isShowingLatestWindow: Bool,
        // Deliberately no default: the first report under a new text size is
        // known by its size alone (`ChatTranscriptTextSizeFollowPolicy`).
        // (Tests use a defaulted overload in their own target.)
        textSize: DynamicTypeSize,
        scrollAction: @escaping BottomAnchorAction
    ) {
        let previousContentMinY = trackedContentMinY
        let previousContentHeight = trackedContentHeight
        let previousViewportHeight = trackedViewportHeight
        let previousViewportWidth = trackedViewportWidth
        let wasBottomAnchorVisible = isTrackedBottomAnchorVisible
        let isFirstReportUnderNewTextSize = trackedTextSize.map { $0 != textSize } ?? false
        trackedTextSize = textSize
        // Before any branch below, the ones that return early included: a
        // report an armed follow or a compensated shift swallows is still a
        // report this pass received.
        updatePendingInitialPass { pass in
            pass.lastGeometryReportAt = now()
            if hasBottomAnchorGeometry {
                pass.hasObservedBottomAnchorGeometry = true
            }
        }
        isTrackedBottomAnchorVisible = isBottomAnchorVisible
        isTrackedNewestRowRealized = isNewestRowRealized
        if let contentMinY {
            trackedContentMinY = contentMinY
        }
        if let contentHeight {
            trackedContentHeight = contentHeight
        }
        if let viewportHeight {
            trackedViewportHeight = viewportHeight
        }
        if let viewportWidth {
            trackedViewportWidth = viewportWidth
        }
        isTrackedShowingLatestWindow = isShowingLatestWindow
        isTrackedUserScrollInteractionActive = isUserScrollInteractionActive
        // After every branch below, including the ones that complete the
        // reveal: a fallback reveal can land on a parked transcript.
        defer { updatePastContentEndCorrection(scrollAction: scrollAction) }
        updateUserScrollTakeoverRelease(
            isBottomAnchorVisible: isBottomAnchorVisible,
            isUserScrollInteractionActive: isUserScrollInteractionActive
        )

        let contentHeightIncreased: Bool
        if let previousContentHeight, let contentHeight {
            contentHeightIncreased =
                contentHeight > previousContentHeight + Self.geometryChangeTolerance
        } else {
            contentHeightIncreased = false
        }

        // A resize (a Mac window made shorter or narrower, a sidebar dragged, an iPhone
        // turned) is layout, never a scroll: on a rotation the content's origin moves with the
        // safe area, which read as a scroll into history would cancel the follow the resize
        // needs (`ChatTranscriptResizeFollowPolicy`). Not while the reader is scrolling: in a
        // user-driven scroll phase (a trackpad or a wheel, which sets no takeover) or with a
        // finger on the transcript, the report is read as it always was, so a scroll into
        // history that lands in a resize's report still cancels a live follow. Until the
        // review of e5541d78 every resize report was read as layout, and a tiling shortcut
        // mid-scroll pulled the reader back to the bottom.
        let viewportSizeChanged = ChatTranscriptResizeFollowPolicy.viewportSizeChanged(
            previousWidth: previousViewportWidth,
            previousHeight: previousViewportHeight,
            width: viewportWidth,
            height: viewportHeight,
            tolerance: Self.geometryChangeTolerance
        )
        let readsResizeAsLayout = viewportSizeChanged
            && !isTrackedScrollPhaseUserDriven
            && !isUserScrollInteractionActive

        // The content frame moves down when the offset moves toward older messages,
        // while a pure height increase leaves its origin unchanged.
        let contentMovedTowardHistory: Bool
        if readsResizeAsLayout {
            contentMovedTowardHistory = false
        } else if let previousContentMinY, let contentMinY {
            contentMovedTowardHistory =
                contentMinY > previousContentMinY + Self.geometryChangeTolerance
        } else {
            contentMovedTowardHistory = false
        }

        if contentMovedTowardHistory || isUserScrollInteractionActive {
            discardPendingArrivals()
        }

        let viewportHeightDecreased: Bool
        if let previousViewportHeight, let viewportHeight {
            viewportHeightDecreased =
                viewportHeight < previousViewportHeight - Self.geometryChangeTolerance
        } else {
            viewportHeightDecreased = false
        }

        // A fixed grace abandoned bubbles that finished resizing more than the
        // grace period after reveal, stranding the viewport just above the
        // last message. Growth observed while the follow is alive therefore
        // slides the deadline; a quiet gap longer than the grace still
        // expires it, and user scrolling cancels it outright, so following
        // stays bounded. Not slid in .checkingAfterScroll: the in-flight
        // validation task matches on the exact deadline to detect staleness.
        let didObserveGrowth = contentHeightIncreased || viewportHeightDecreased
        // A follow answers a resize as growth, whatever the content did: a narrower viewport
        // whose reflow did not grow the content, or whose origin moved, still leaves the
        // end below the viewport. Only the follow reads it; the hidden pass keeps its own
        // growth, which resets its retry budget.
        let didObserveFollowGrowth = didObserveGrowth || readsResizeAsLayout

        // Before the follow below reads its state, so this very report, which
        // usually carries the growth, is the first the new follow answers.
        if isFirstReportUnderNewTextSize {
            armBottomFollowForTextSizeChangeIfDue(
                wasBottomAnchorVisible: wasBottomAnchorVisible,
                isUserScrollInteractionActive: isUserScrollInteractionActive
            )
        }
        // Before the compensated-shift check too, so a resize during a shift leaves the
        // anchor to the hold's settle check, follow armed.
        if viewportSizeChanged {
            armBottomFollowForResizeIfDue(
                wasBottomAnchorVisible: wasBottomAnchorVisible,
                isUserScrollInteractionActive: isUserScrollInteractionActive
            )
        }

        if isHoldingForCompensatedShift {
            if didObserveFollowGrowth {
                compensatedShiftHold?.didObserveGrowth = true
            }
            // The view is animating the transcript to the new bottom itself;
            // the spacer growth, and the lazy stack re-estimating heights as
            // the shift realizes rows, arrive here with the anchor briefly
            // offscreen. Answering them with the follow's unanimated jump
            // replaced the shift in the most common flow (open a chat, tap the
            // field within the follow window). The settle check re-anchors if
            // the shift did not end at the bottom.
            if isPostRevealBottomFollowArmed {
                return
            }
        }

        // The reader is scrolling: a user-driven scroll phase (a trackpad, a wheel, a fling)
        // or a finger on the transcript. With the anchor off screen that ends a follow
        // whatever this report's own delta: each report is compared with the one before it,
        // so a slow drift of half a point a report never read as a scroll into history, and
        // the follow it should have ended stayed armed, then scrolled back to the bottom at
        // the next growth, its check's retry or a later resize (the review of bd8b8de8,
        // measured by probe; the check's retry was so on main already).
        let isReaderScrolling = isTrackedScrollPhaseUserDriven || isUserScrollInteractionActive

        switch postRevealBottomFollowState {
        case .following(let follow):
            guard now() < follow.deadline else {
                postRevealBottomFollowState = .inactive
                return
            }
            let slidFollow = didObserveFollowGrowth
                ? slidPostRevealFollow(extending: follow)
                : follow
            guard !isBottomAnchorVisible else {
                if slidFollow.deadline != follow.deadline {
                    postRevealBottomFollowState = .following(slidFollow)
                }
                return
            }

            if contentMovedTowardHistory || isReaderScrolling {
                cancelPostRevealBottomFollowForNonLayoutScroll(
                    contentMovedTowardHistory: contentMovedTowardHistory,
                    isReaderScrolling: isReaderScrolling
                )
                return
            }
            guard didObserveFollowGrowth else { return }

            requestPostRevealBottomScroll(
                slidFollow,
                scrollAttempts: 1,
                scrollAction: scrollAction
            )
            return
        case .checkingAfterScroll(let follow, let scrollAttempts, let didLatchGrowth):
            guard now() < follow.deadline else {
                postRevealBottomFollowState = .inactive
                return
            }
            if isBottomAnchorVisible {
                // Leaving .checkingAfterScroll cancels its validation task,
                // so sliding here cannot break the task's deadline-equality
                // staleness check.
                postRevealBottomFollowState = .following(
                    didObserveFollowGrowth || didLatchGrowth
                        ? slidPostRevealFollow(extending: follow)
                        : follow
                )
                return
            }
            guard !contentMovedTowardHistory, !isReaderScrolling else {
                cancelPostRevealBottomFollowForNonLayoutScroll(
                    contentMovedTowardHistory: contentMovedTowardHistory,
                    isReaderScrolling: isReaderScrolling
                )
                return
            }
            // The in-flight validation matches on the exact deadline, so the
            // slide cannot happen here; latch the growth for the validation
            // to consume instead of discarding it with this event.
            if didObserveFollowGrowth {
                postRevealBottomFollowState = .checkingAfterScroll(
                    follow,
                    scrollAttempts: scrollAttempts,
                    didObserveGrowth: true
                )
            }
            return
        case .waitingForGrowth(let follow):
            guard now() < follow.deadline else {
                postRevealBottomFollowState = .inactive
                return
            }
            let slidFollow = didObserveFollowGrowth
                ? slidPostRevealFollow(extending: follow)
                : follow
            if isBottomAnchorVisible {
                postRevealBottomFollowState = .following(slidFollow)
                return
            }
            if contentMovedTowardHistory || isReaderScrolling {
                cancelPostRevealBottomFollowForNonLayoutScroll(
                    contentMovedTowardHistory: contentMovedTowardHistory,
                    isReaderScrolling: isReaderScrolling
                )
                return
            }
            if didObserveFollowGrowth {
                requestPostRevealBottomScroll(
                    slidFollow,
                    scrollAttempts: 1,
                    scrollAction: scrollAction
                )
                return
            }
            return
        case .inactive:
            break
        }

        guard case .pending(let pass) = initialRevealState else { return }
        // Only the phase is read from this copy: the writes below go through
        // `updatePendingInitialPass`, and none of them changes it.
        let phase = pass.phase

        if isTrackedContentParkedPastEnd {
            updatePendingInitialPass { $0.didObserveParkedPastEnd = true }
        }

        // The 1pt anchor intersecting the viewport is not enough: parked far
        // enough past the content end it sits near the top of the viewport
        // with every bubble above it, and confirming that would reveal a blank
        // transcript until the reader's first touch (the suspected cause of
        // "the chat opens blank until I scroll"). Take the offscreen path and
        // scroll again instead.
        if isBottomAnchorVisible && !isTrackedContentParkedPastEnd {
            if phase == .validatingVisibility {
                if isNewestRowRealized {
                    completeInitialReveal(
                        outcome: .confirmed(realizationNudges: pass.realizationNudgesIssued)
                    )
                    return
                }
                // The anchor reads at the content end, yet the newest row's
                // view is not in the hierarchy: the lazy stack left the tail
                // unrealized at the offset the end pin jumped it to, and
                // confirming would reveal a blank transcript with no warning
                // (`ChatTranscriptRealizationPolicy`). Probe with a real
                // offset change instead; `scrollTo` to the pinned end moves
                // nothing.
                continueInitialPass(
                    didObserveGrowth: didObserveGrowth,
                    probeKind: .realizationNudge,
                    scrollAction: scrollAction
                )
                return
            }
            guard phase != .confirmingVisibility else {
                // Growth landing mid-confirmation is swallowed here after the
                // tracker overwrite consumed its delta; latch it, or the
                // offscreen probes that follow (the growth pushed the anchor
                // off) would charge the budget as if nothing grew.
                if didObserveGrowth {
                    updatePendingInitialPass { $0.didObserveGrowthDuringRecheck = true }
                }
                return
            }
            // The confirmation-entry event can itself carry growth (a bubble
            // resolving in the same layout pass that landed the anchor);
            // latch it like the sibling seams — a confirmed reveal drops
            // the latch with the pass, and a failed confirmation needs it to
            // keep the budget growth-aware.
            if didObserveGrowth {
                updatePendingInitialPass { $0.didObserveGrowthDuringRecheck = true }
            }
            // Realization is not required to start confirming: the newest
            // row's `onAppear` can land a frame after the geometry report
            // that first shows the anchor, and the wake-up reads the latest
            // value (`beginInitialVisibilityConfirmation`).
            beginInitialVisibilityConfirmation(scrollAction: scrollAction)
            return
        }

        continueInitialPass(
            didObserveGrowth: didObserveGrowth,
            // An offscreen anchor with the newest row in the hierarchy is the
            // growth case (bubbles above pushed the anchor off; `scrollTo`
            // lands on the realized anchor). Without the newest row's view the
            // anchor is unrealized or at the end of an unfilled rect, where
            // `scrollTo` to the pinned end is a no-op; the probe must move the
            // offset for real (`ChatTranscriptRealizationPolicy`).
            probeKind: ChatTranscriptRealizationPolicy.probeKind(
                isNewestRowRealized: isNewestRowRealized
            ),
            scrollAction: scrollAction
        )
    }

    /// The hidden pass's next step after a report that did not present the
    /// tail (anchor offscreen or parked, or the newest row not realized at
    /// the content end): reveal at the time limit or once the retry budget
    /// is spent, otherwise issue a probe scroll of `probeKind` and schedule
    /// the re-probe that follows it.
    ///
    /// Reads the pass from `initialRevealState`, and does nothing outside
    /// one. A report that lands while a probe's re-check is still pending
    /// (the pass's phase is `.checkingAfterScroll`) only latches its growth.
    private func continueInitialPass(
        didObserveGrowth: Bool,
        probeKind requestedProbeKind: BottomAnchorStep.Kind,
        scrollAction: @escaping BottomAnchorAction
    ) {
        // A working copy: an exit that changed it writes it back in one
        // assignment, and the two that end the pass drop it.
        guard case .pending(var pass) = initialRevealState else { return }
        let probeKind: BottomAnchorStep.Kind
        if requestedProbeKind == .realizationNudge,
           pass.realizationNudgesIssued >= Self.maximumRealizationNudgesPerInitialPass {
            // Three real round trips that did not realize the tail: more
            // will not. Let the plain probes and the budget end the pass.
            probeKind = .bottomAnchor
        } else {
            probeKind = requestedProbeKind
        }
        guard pass.phase != .checkingAfterScroll else {
            // This event's tracker overwrite above already consumed its
            // growth delta; latch the observation so the next probe still
            // treats the pass as growing.
            if didObserveGrowth {
                pass.didObserveGrowthDuringRecheck = true
                initialRevealState = .pending(pass)
            }
            return
        }

        // The bounded retry budget alone cannot terminate the pass any more
        // (growth resets it below), so a wall-clock deadline does. Growth
        // observed during the pass proves the geometry signal works, which is
        // what justifies arming bottom-follow on this fallback — unlike the
        // attempts-exhausted fallback, whose steady offscreen reports mean
        // the signal cannot be trusted to drive further scrolls.
        if now() >= pass.revealDeadline {
            completeInitialReveal(
                outcome: .timeLimitReached,
                armsBottomFollowAfterFallback: pass.hasObservedBottomAnchorGeometry,
                fallbackReason: "time limit reached"
            )
            return
        }

        // Content growth (a bubble's async placeholder-to-content swap, the
        // reply bar inset arriving, a window publish) is exactly what the
        // retry exists to absorb — it must not consume the budget. A broken
        // geometry signal produces offscreen reports without height deltas,
        // so the bounded fallback still terminates that case.
        var chargedAttempts = pass.scrollAttempts
        if didObserveGrowth || pass.didObserveGrowthDuringRecheck {
            chargedAttempts = 0
        }
        pass.didObserveGrowthDuringRecheck = false

        // "Offscreen" before the lazy trailing anchor has ever laid out only
        // means "not realized yet"; keep scrolling (a nudge realizes it, and
        // the bottom-anchor scroll's registration can land) but leave the
        // budget untouched until real geometry exists.
        if pass.hasObservedBottomAnchorGeometry {
            guard chargedAttempts < Self.maximumInitialScrollAttempts else {
                // The past-end correction lands a parked transcript on its end
                // right after this reveal; the follow then absorbs the async
                // bubble growth that comes next
                // (`InitialPass.didObserveParkedPastEnd`).
                completeInitialReveal(
                    outcome: .attemptsExhausted,
                    armsBottomFollowAfterFallback: pass.didObserveParkedPastEnd,
                    fallbackReason: "attempts exhausted"
                )
                return
            }
        }

        let nextAttempt = pass.hasObservedBottomAnchorGeometry
            ? chargedAttempts + 1
            : chargedAttempts
        pass.scrollAttempts = nextAttempt
        pass.phase = .checkingAfterScroll
        var nudgeLog: ChatTranscriptRealizationPolicy.NudgeLog?
        if probeKind == .realizationNudge {
            pass.realizationNudgesIssued += 1
            nudgeLog = ChatTranscriptRealizationPolicy.nudgeLog(
                nudgesIssued: pass.realizationNudgesIssued
            )
        }
        initialRevealState = .pending(pass)
        switch nudgeLog {
        case .diagnostic:
            // The usual path where it was measured, so not a warning
            // (`ChatTranscriptRealizationPolicy.nudgeLog`).
            Log.diagnostic(
                .chatView,
                level: .info,
                "ChatView initial anchor: newest row not realized at the content end; nudging the transcript; \(trackedGeometryDescription)",
                category: .ui
            )
        case .warning:
            // Always logged, like the fallback reveals: the field signal that
            // one nudge did not realize the tail on this open.
            Log.warning(
                "ChatView initial anchor: newest row still not realized after a nudge; nudging the transcript again; \(unredacted: trackedGeometryDescription)",
                category: .ui
            )
        case nil:
            break
        }
        taskManager.run(TaskKey.initialGeometryCheck) { [weak self, sleep] in
            guard !Task.isCancelled else { return }
            if probeKind == .realizationNudge {
                // The nudge moved the view off the end; bring it back one
                // frame later, once the scroll view has applied the nudge.
                // Two scrolls in one update coalesce into the last, which
                // would be the no-op the nudge exists to avoid.
                await sleep(UInt64(UIConfig.postSendLayoutCommitDelay * 1_000_000_000))
                guard !Task.isCancelled,
                      self?.isInitialProbePending(attempt: nextAttempt) == true else {
                    return
                }
                scrollAction(
                    BottomAnchorStep(
                        delay: 0,
                        animated: false,
                        logMessage: "ChatView realization nudge return -> bottom anchor"
                    )
                )
            }
            // Pace the re-probe like the sibling rechecks in this file: a
            // bare Task.yield() sampled the first, possibly unconverged
            // layout pass of a lazy scroll-to-tail and burned the budget
            // within a couple of commits.
            let recheckDelay = probeKind == .realizationNudge
                ? 2 * UIConfig.postSendLayoutCommitDelay
                : UIConfig.initialScrollDelay
            await sleep(UInt64(recheckDelay * 1_000_000_000))
            guard !Task.isCancelled,
                  let self,
                  self.isInitialProbePending(attempt: nextAttempt) else {
                return
            }
            self.updatePendingInitialPass { $0.phase = .awaitingGeometry }
            self.initialAnchorGeometryCheckID = UUID()
        }
        switch probeKind {
        case .bottomAnchor:
            scrollAction(
                BottomAnchorStep(
                    delay: 0,
                    animated: false,
                    logMessage: nextAttempt <= 1
                        ? "ChatView initial layout scroll -> bottom anchor"
                        : "ChatView initial layout retry -> bottom anchor"
                )
            )
        case .realizationNudge:
            scrollAction(
                BottomAnchorStep(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView initial layout nudge -> second-newest row",
                    kind: .realizationNudge
                )
            )
        }
    }

    /// Whether the pass is still waiting on the re-check of probe `attempt`.
    private func isInitialProbePending(attempt: Int) -> Bool {
        guard case .pending(let pass) = initialRevealState,
              pass.phase == .checkingAfterScroll else {
            return false
        }
        return pass.scrollAttempts == attempt
    }

    /// Changes the pending pass in place, and does nothing outside one: what
    /// a pass records has no meaning once it has ended.
    private func updatePendingInitialPass(_ update: (inout InitialPass) -> Void) {
        guard case .pending(var pass) = initialRevealState else { return }
        update(&pass)
        initialRevealState = .pending(pass)
    }

    /// Holds the post-reveal/post-send bottom follow while the view animates
    /// the transcript to compensate inset growth (`ChatBottomInsetPolicy`),
    /// then re-checks once the shift has settled.
    ///
    /// Without the hold, an armed follow saw the spacer's growth with the
    /// bottom anchor briefly offscreen and answered with an unanimated jump
    /// to the bottom over the smooth shift. Absorbing exactly the spacer's
    /// height was not enough: the lazy stack re-estimates row heights as the
    /// shift realizes rows (+2pt, then +136pt in the simulator), and each
    /// re-estimate read as layout growth.
    func handleCompensatedInsetGrowth(
        settlingIn settleDuration: TimeInterval,
        scrollAction: @escaping BottomAnchorAction
    ) {
        // Any hold still present has not had its settle check (the check
        // clears it), even if its time is up while the main actor is busy
        // with the end of the shift; merge rather than lose its correction.
        let currentHold = compensatedShiftHold
        let until = max(currentHold?.until ?? 0, now() + settleDuration)
        compensatedShiftHold = CompensatedShiftHold(
            until: until,
            startedAtBottom: (currentHold?.startedAtBottom ?? false) || isTrackedBottomAnchorVisible,
            didObserveGrowth: currentHold?.didObserveGrowth ?? false
        )
        if case .checkingAfterScroll(let follow, _, _) = postRevealBottomFollowState {
            // A follow scroll's validation must not fire mid-shift either;
            // the settle check below takes over its job. Leaving the case
            // cancels the validation and drops its growth latch.
            postRevealBottomFollowState = .following(follow)
        }

        let remaining = max(0, until - now())
        taskManager.run(TaskKey.compensatedShiftSettle) { [weak self, sleep] in
            await sleep(UInt64(remaining * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.finishCompensatedShiftHold(scrollAction: scrollAction)
        }
    }

    private var isHoldingForCompensatedShift: Bool {
        guard let compensatedShiftHold else { return false }
        return now() < compensatedShiftHold.until
    }

    private var isPostRevealBottomFollowArmed: Bool {
        if case .inactive = postRevealBottomFollowState {
            return false
        }
        return true
    }

    private var isCompensatedShiftFromBottomInFlight: Bool {
        isHoldingForCompensatedShift && compensatedShiftHold?.startedAtBottom == true
    }

    private func finishCompensatedShiftHold(scrollAction: @escaping BottomAnchorAction) {
        guard let hold = compensatedShiftHold else { return }
        compensatedShiftHold = nil
        // The shift's last geometry update can arrive while the hold still
        // stands, which defers the past-end correction; nothing else would
        // re-evaluate a transcript left parked at rest.
        defer { updatePastContentEndCorrection(scrollAction: scrollAction) }

        if isTrackedBottomAnchorVisible {
            // Ended at the bottom (including a shift from elsewhere, such as
            // the keyboard re-showing mid-return after a send).
            armCompensatedShiftSettleFollowIfIdle()
            return
        }

        if hold.startedAtBottom && hold.anchorsAtSettle {
            // A shift that started at the bottom must end there, follow or
            // not: the at-bottom keyboard skip relied on it, and an anchor
            // left offscreen also stopped the transcript following new
            // messages while the reader composed. Takeover does not block it:
            // the reader was at the bottom when the shift began, and any
            // scroll since cleared the hold. Animated, and held through its
            // animation with the follow armed, because the gap can be a whole
            // message that arrived mid-shift: an unanimated anchor, or a
            // follow answering the next re-estimate mid-animation, snapped
            // ~180pt in one frame in the simulator.
            scrollAction(
                BottomAnchorStep(
                    delay: 0,
                    animated: true,
                    logMessage: "ChatView compensated shift settle -> bottom anchor"
                )
            )
            armCompensatedShiftSettleFollowIfIdle()
            holdThroughSettleAnchor(scrollAction: scrollAction)
            return
        }

        // Growth during the shift that left the anchor offscreen at the end
        // (a bubble finishing its load mid-shift) is exactly what a live
        // follow exists to absorb.
        switch postRevealBottomFollowState {
        case .following(let follow), .waitingForGrowth(let follow):
            // Sliding an expired deadline would revive the follow, and a slide
            // past the follow's lifetime cap lands in the past.
            let slidFollow = now() < follow.deadline
                ? slidPostRevealFollow(extending: follow)
                : follow
            if hold.didObserveGrowth && now() < slidFollow.deadline {
                requestPostRevealBottomScroll(
                    slidFollow,
                    scrollAttempts: 1,
                    scrollAction: scrollAction
                )
            } else if now() >= slidFollow.deadline {
                postRevealBottomFollowState = .inactive
            }
        case .checkingAfterScroll, .inactive:
            break
        }
    }

    private func holdThroughSettleAnchor(scrollAction: @escaping BottomAnchorAction) {
        let duration = UIConfig.scrollAnimationDuration + Self.settleAnchorHoldSlack
        compensatedShiftHold = CompensatedShiftHold(
            until: now() + duration,
            startedAtBottom: true,
            didObserveGrowth: false,
            anchorsAtSettle: false
        )
        taskManager.run(TaskKey.compensatedShiftSettle) { [weak self, sleep] in
            await sleep(UInt64(duration * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.finishCompensatedShiftHold(scrollAction: scrollAction)
        }
    }

    private func armCompensatedShiftSettleFollowIfIdle() {
        let deadline = now() + Self.compensatedShiftSettleFollowGracePeriod
        switch postRevealBottomFollowState {
        case .following(let current) where current.deadline >= deadline,
             .waitingForGrowth(let current) where current.deadline >= deadline:
            // A live follow that already outlasts this one keeps its own
            // deadline and arm time.
            return
        case .checkingAfterScroll:
            // A follow scroll's validation is in flight and owns the anchor.
            return
        case .inactive, .following, .waitingForGrowth:
            // Arm fresh, including over an expired follow the view never
            // retired: keeping its old arm time capped every slide at a
            // lifetime that had already run out, so the follow was dead on
            // its first growth event.
            postRevealBottomFollowState = .following(
                BottomFollow(armedAt: now(), deadline: deadline)
            )
        }
    }

    /// The reader started moving the transcript by some means other than the
    /// transcript's drag gesture (trackpad, mouse wheel, an interactive
    /// dismissal's pan): a pending compensated-shift settle check must not
    /// pull them back to the bottom.
    func handleUserScrollPhaseBegan() {
        discardPendingArrivals()
        compensatedShiftHold = nil
        taskManager.cancel(TaskKey.compensatedShiftSettle)
    }

    /// The scroll view entered or left a user-driven scroll phase
    /// (`ChatTranscriptOffsetShifter`, iOS 26+). Kept apart from
    /// `handleUserScrollPhaseBegan`, which the drag path also calls: below iOS
    /// 26 nothing would report the phase ending. Leaving the phase re-runs the
    /// past-end check, because a transcript still parked when the reader lets
    /// go gets no further geometry update to re-arm it.
    func handleUserScrollPhaseChange(
        isUserDriven: Bool,
        scrollAction: @escaping BottomAnchorAction
    ) {
        isTrackedScrollPhaseUserDriven = isUserDriven
        updatePastContentEndCorrection(scrollAction: scrollAction)
    }

    /// Stops initial auto-anchoring and post-reveal bottom following once the user
    /// takes control of the scroll view.
    func handleUserScrollInteraction() {
        userScrollInteractionRevision &+= 1
        // Assigned only on a change: it is published, the chat session forwards every publish
        // to the transcript's body, and this runs at the start of every drag.
        if !isUserScrollTakeoverActive {
            isUserScrollTakeoverActive = true
        }
        taskManager.cancel(TaskKey.scrollTakeoverRelease)
        handleUserScrollPhaseBegan()
        let wasFollowingPostRevealBottom: Bool
        switch postRevealBottomFollowState {
        case .following, .checkingAfterScroll, .waitingForGrowth:
            wasFollowingPostRevealBottom = true
        case .inactive:
            wasFollowingPostRevealBottom = false
        }
        // Also cancels the follow's validation task, if one is in flight.
        postRevealBottomFollowState = .inactive
        taskManager.cancel(TaskKey.bottomAnchor)
        taskManager.cancel(TaskKey.initialBottomAnchor)
        taskManager.cancel(TaskKey.initialGeometryCheck)
        taskManager.cancel(TaskKey.latestWindow)
        taskManager.cancel(TaskKey.pastContentEndCorrection)
        taskManager.cancel(TaskKey.initialRevealWatchdog)

        guard case .pending(let pass) = initialRevealState else {
            if wasFollowingPostRevealBottom {
                Log.diagnostic(
                    .chatView,
                    level: .info,
                    "ChatView post-reveal bottom follow cancelled by user scroll",
                    category: .ui
                )
            }
            return
        }

        // Ends the pass (its deadline and latches go with it) and reveals.
        initialRevealState = .ready(wasEmptyConversation: false)
        Log.diagnostic(
            .chatView,
            level: .info,
            "ChatView initial anchor cancelled by user scroll",
            category: .ui
        )
        reportInitialReveal(.userScroll, nudges: pass.realizationNudgesIssued)
    }

    func handleMessageCountChange(
        oldCount: Int,
        newCount: Int,
        lastMessage: Message?,
        visibleMessages: [ChatMessageRowModel],
        totalMessageCount: Int,
        stabilizeBottomAnchor: Bool,
        isInitialWindowLoaded: Bool,
        isShowingLatestWindow: Bool,
        isBottomAnchorVisible: Bool,
        scrollAction: @escaping BottomAnchorAction
    ) {
        if oldCount == 0 && newCount > 0 {
            updateReplyingToIfNewSubject(lastMessage)
            if hasStartedInitialAnchor && !initialAnchorWasForEmptyConversation {
                if initialPresentationAnchor == .bottom && isInitialWindowLoaded {
                    requestLatestWindowIfNeeded(knownTotalCount: newCount)
                }
                Log.diagnostic(
                    .chatView,
                    level: .info,
                    "ChatView empty-to-loaded count change handled after initial presentation started messages=\(newCount)",
                    category: .ui
                )
            } else {
                // Re-hides the transcript: `isReadyToShow` follows the state.
                initialRevealState = .waitingForRows
                // The restarted reveal owns anchoring; an armed bottom follow
                // would intercept every geometry update before the pending
                // reveal machine could run. Every follow deactivation also
                // drops the growth latch and cancels its validation task
                // (`postRevealBottomFollowState`), so a phantom observation
                // cannot buy the next follow a scroll.
                postRevealBottomFollowState = .inactive
                if initialPresentationAnchor == .bottom && isInitialWindowLoaded {
                    requestLatestWindowIfNeeded(knownTotalCount: newCount)
                }
                startInitialAnchorIfPossible(
                    messageCount: newCount,
                    visibleMessages: visibleMessages,
                    totalMessageCount: max(totalMessageCount, newCount),
                    isInitialWindowLoaded: isInitialWindowLoaded,
                    reason: "message-count-change",
                    scrollAction: scrollAction
                )
                Log.diagnostic(
                    .chatView,
                    level: .info,
                    "ChatView empty-to-loaded count change uses initial anchoring messages=\(newCount) initialWindowLoaded=\(isInitialWindowLoaded)",
                    category: .ui
                )
            }
        } else if !isInitialWindowLoaded {
            if newCount > oldCount {
                Log.diagnostic(
                    .chatView,
                    level: .info,
                    "ChatView deferring message-count presentation until initial window loads old=\(oldCount) new=\(newCount)",
                    category: .ui
                )
            }
        } else if !isReadyToShow && newCount > 0 {
            if initialPresentationAnchor == .bottom && newCount > oldCount {
                requestLatestWindowIfNeeded(knownTotalCount: newCount)
            }
            startInitialAnchorIfPossible(
                messageCount: newCount,
                visibleMessages: visibleMessages,
                totalMessageCount: max(totalMessageCount, newCount),
                isInitialWindowLoaded: isInitialWindowLoaded,
                reason: "message-count-change",
                scrollAction: scrollAction
            )
            Log.diagnostic(
                .chatView,
                level: .info,
                "ChatView handling count-change before initial reveal completes messages=\(newCount)",
                category: .ui
            )
        } else if isReadyToShow && newCount > oldCount && isShowingLatestWindow {
            updateReplyingToIfNewSubject(lastMessage)
            if isCountChangeOwnedByLocalReplySend(lastMessage: lastMessage) {
                // The optimistic-publication anchor owns this send's scroll
                // (`handleReplyOptimisticMessagePersisted`). The count bump
                // from the optimistic save usually reaches here first;
                // scrolling too started a second, competing animation under
                // the same task key — whichever won, the motion differed send
                // to send. A message from sync arriving later in the send
                // (during attachment preflight) is not the send's own bump and
                // scrolls normally below.
                Log.diagnostic(
                    .chatView,
                    level: .info,
                    "ChatView count change during local send; deferring to post-send anchor messages=\(newCount)",
                    category: .ui
                )
            } else if !isUserScrollTakeoverActive && !isTrackedScrollPhaseUserDriven {
                let request = CountChangeScroll(
                    messageCount: newCount,
                    stabilizeForComposer: stabilizeBottomAnchor,
                    isSentReplyEchoSwaps: false
                )
                if !pendingAutoReadMessageIDsByEventID.isEmpty {
                    // A count-first merge owns a latest-window reload. Wait for its
                    // publication so the slide targets its new end and does no second load.
                    countScrollRevision &+= 1
                    countScrollAwaitingArrivalRefresh = request
                } else if isBottomAnchorVisible {
                    scheduleCountChangeScroll(
                        request, windowAlreadyPublished: pendingArrivalLayoutID != nil, scrollAction: scrollAction
                    )
                }
            }
        }

        loadResolvedDisplayName()
    }

    private func scheduleCountChangeScroll(
        _ request: CountChangeScroll,
        windowAlreadyPublished: Bool,
        scrollAction: @escaping BottomAnchorAction
    ) {
        arrivalLandingAfterAnimation = nil
        let revision = countScrollRevision
        let sharesArrivalSlide = pendingArrivalLayoutID != nil && arrivalSlideSettlesAt > 0
            && (isProgrammaticScrollAnimating || now() < arrivalSlideSettlesAt)
        let recordArrivalSlide: @MainActor () -> Void = { [weak self] in
            guard let self, self.pendingArrivalLayoutID != nil else { return }
            self.arrivalSlideSettlesAt = self.now() + UIConfig.scrollAnimationDuration
        }
        // What the slide of a scroll that takes this one's place records in its stead
        // (`WaitingBottomScroll.recordSlide`), also where this one leaves its own slide to
        // one under way: the slide made in its place is a slide of its own. Nothing from the
        // scroll a sent reply's echo parks: where the copy is the reply's size that slide is
        // over no distance, after which the scroll view can go on calling a slide under way
        // (`handleSentReplyEchoContentPublished`), and a slide recorded then drops every later
        // arrival's slide for as long as it does (`sharesArrivalSlide`). That scroll's own
        // slide records as it always did; the publication's slide in its place does not.
        let recordSlideOwed: (@MainActor () -> Void)? =
            request.isSentReplyEchoSwaps ? nil : recordArrivalSlide
        scrollToBottom(
            messageCount: request.messageCount,
            delay: UIConfig.contentChangeScrollDelay,
            includeStabilizationStep: request.stabilizeForComposer || pendingArrivalLayoutID != nil,
            knownTotalCount: request.messageCount,
            reloadLatestWindow: !windowAlreadyPublished,
            isCurrent: { [weak self] in self?.countScrollRevision == revision },
            recordSlide: recordSlideOwed
        ) { [weak self] step in
            // A short landing still owes the arrival its correction. The composer's
            // existing stabilization also runs when the animated slide already marked it.
            guard let self else { return }
            if step.animated {
                guard !sharesArrivalSlide else { return }
                recordArrivalSlide()
            } else if !request.stabilizeForComposer && self.pendingArrivalLayoutID == nil {
                return
            } else if self.pendingArrivalLayoutID != nil, self.isProgrammaticScrollAnimating {
                // The native scroll can retarget the appended rows and outlast the
                // scheduled correction. A scrollTo issued mid-animation is swallowed.
                self.arrivalLandingAfterAnimation = (revision, step, request.stabilizeForComposer)
                return
            }
            scrollAction(step)
        }
    }

    func handleProgrammaticScrollPhaseChange(isAnimating: Bool, scrollAction: BottomAnchorAction) {
        isProgrammaticScrollAnimating = isAnimating
        guard !isAnimating else { return }
        if pendingArrivalLayoutID == nil { arrivalSlideSettlesAt = 0 }
        guard let landing = arrivalLandingAfterAnimation else { return }
        arrivalLandingAfterAnimation = nil
        guard landing.revision == countScrollRevision,
              pendingArrivalLayoutID != nil || landing.stabilizeForComposer else { return }
        scrollAction(landing.step)
    }

    /// Whether a count increase is the user's own just-sent reply, whose
    /// scroll belongs to the optimistic-publication anchor.
    ///
    /// Only while a local send is in flight, and then in two cases:
    /// - its publication anchor has not finished: the bump is almost always
    ///   the send's own (a reload path can raise the count before the window
    ///   publishes the row, so `lastMessage` may still be the previous one),
    ///   and anything else that lands is covered by that anchor's scroll;
    /// - the newest message is a local optimistic send: the bump reached here
    ///   after the anchor had already scrolled.
    /// Anything else — another party's message arriving during a slow
    /// attachment preflight — keeps the animated count-change scroll: the
    /// post-send follow may have expired by then, and admission's correction
    /// is a single unanimated snap.
    private func isCountChangeOwnedByLocalReplySend(lastMessage: Message?) -> Bool {
        guard !localReplySendsInFlight.isEmpty else { return false }
        if !localReplySendsAwaitingPublication.isEmpty {
            return true
        }
        guard let lastMessage else { return false }
        return OutboundSendDeliveryState.localOptimisticMessageID(for: lastMessage) != nil
    }

    private func updateUserScrollTakeoverRelease(
        isBottomAnchorVisible: Bool,
        isUserScrollInteractionActive: Bool
    ) {
        guard isUserScrollTakeoverActive else { return }
        guard isBottomAnchorVisible && !isUserScrollInteractionActive else {
            taskManager.cancel(TaskKey.scrollTakeoverRelease)
            return
        }

        taskManager.run(TaskKey.scrollTakeoverRelease) { [weak self, sleep] in
            await sleep(UInt64(UIConfig.initialScrollDelay * 1_000_000_000))
            guard !Task.isCancelled,
                  let self,
                  self.isUserScrollTakeoverActive,
                  self.isTrackedBottomAnchorVisible else {
                return
            }
            self.isUserScrollTakeoverActive = false
        }
    }

    /// - Parameter isInsetGrowthCompensated: whether the view shifts the
    ///   transcript by this change's inset growth in the same update
    ///   (`ChatBottomInsetPolicy.compensatesGrowth`). Deliberately no
    ///   default, like `hasBottomAnchorGeometry`: every caller must decide
    ///   it. (Tests use a defaulted overload in their own target.)
    func handleKeyboardHeightChange(
        oldHeight: CGFloat,
        newHeight: CGFloat,
        messageCount: Int,
        isInitialWindowLoaded: Bool,
        isInsetGrowthCompensated: Bool,
        scrollAction: @escaping BottomAnchorAction
    ) {
        guard isInitialWindowLoaded, isReadyToShow else {
            Log.diagnostic(
                .chatView,
                level: .info,
                "ChatView skipping keyboard bottom anchor before initial reveal loaded=\(isInitialWindowLoaded) ready=\(isReadyToShow)",
                category: .ui
            )
            return
        }
        // Takeover still suppresses the scroll-to-bottom (never yank a reader
        // out of history). Keeping what they were reading above the keyboard
        // is the view's inset-growth shift, which runs regardless of takeover.
        guard !isUserScrollTakeoverActive else {
            Log.diagnostic(
                .chatView,
                level: .info,
                "ChatView skipping keyboard bottom anchor during user scroll takeover compensated=\(isInsetGrowthCompensated)",
                category: .ui
            )
            return
        }
        // At the bottom the view's shift is planned to land on the new bottom
        // (and its settle check corrects a short landing); a scroll-to-bottom
        // here would start a second animated scroll toward the same point
        // ~50ms into it. Off the bottom without a takeover
        // (a stranded reveal, late bubble growth after the follow expired) the
        // scroll-to-bottom still runs, so replying keeps showing the latest
        // message as it did before the shift existed.
        // Mid-shift the unanimated spacer growth has already pushed the anchor
        // offscreen, so a keyboard publishing its height in two steps also
        // counts a shift that started at the bottom.
        if isInsetGrowthCompensated && newHeight > oldHeight &&
            (isTrackedBottomAnchorVisible || isCompensatedShiftFromBottomInFlight) {
            Log.diagnostic(
                .chatView,
                level: .info,
                "ChatView skipping keyboard bottom anchor: inset growth compensated at the bottom",
                category: .ui
            )
            return
        }

        if newHeight > 0 || (oldHeight > 0 && newHeight == 0) {
            scrollToBottom(
                messageCount: messageCount,
                delay: UIConfig.contentChangeScrollDelay,
                scrollAction: scrollAction
            )
        }
    }

    func handleTextFieldFocusChange(
        isFocused: Bool,
        messageCount: Int,
        isInitialWindowLoaded: Bool,
        scrollAction: @escaping BottomAnchorAction
    ) {
        guard isInitialWindowLoaded, isReadyToShow else {
            Log.diagnostic(
                .chatView,
                level: .info,
                "ChatView skipping focus bottom anchor before initial reveal loaded=\(isInitialWindowLoaded) ready=\(isReadyToShow)",
                category: .ui
            )
            return
        }
        guard !isUserScrollTakeoverActive else {
            Log.diagnostic(
                .chatView,
                level: .info,
                "ChatView skipping focus bottom anchor during user scroll takeover",
                category: .ui
            )
            return
        }

        if !isFocused {
            scrollToBottom(
                messageCount: messageCount,
                delay: UIConfig.initialScrollDelay,
                scrollAction: scrollAction
            )
        }
    }

    /// Captures which user-scroll interactions predate an explicit local send.
    ///
    /// Existing takeover must not suppress presenting the user's own reply. A
    /// newer interaction suppresses only the optional bottom anchor while the
    /// exact-row publication still completes.
    func capturePostSendAnchorIntent() -> PostSendAnchorIntent {
        PostSendAnchorIntent(
            userScrollInteractionRevision: userScrollInteractionRevision,
            localReplySendID: nil
        )
    }

    /// `capturePostSendAnchorIntent` for a reply this chat is about to send,
    /// which also registers the send as in flight: until `endLocalReplySend`,
    /// the send's own count bump defers to the post-send anchor
    /// (`isCountChangeOwnedByLocalReplySend`). The view calls
    /// it before `sendReply` (whose optimistic save bumps the count) and must
    /// pair it with `endLocalReplySend` on every exit; disappearing clears it.
    func beginLocalReplySend() -> PostSendAnchorIntent {
        countScrollRevision &+= 1
        countScrollAwaitingArrivalRefresh = nil
        arrivalSlideSettlesAt = 0
        arrivalLandingAfterAnimation = nil
        let localReplySendID = UUID()
        localReplySendsInFlight.insert(localReplySendID)
        localReplySendsAwaitingPublication.insert(localReplySendID)
        return PostSendAnchorIntent(
            userScrollInteractionRevision: userScrollInteractionRevision,
            localReplySendID: localReplySendID
        )
    }

    /// Ends a send `beginLocalReplySend` registered, whatever its outcome.
    func endLocalReplySend(_ anchorIntent: PostSendAnchorIntent) {
        guard let localReplySendID = anchorIntent.localReplySendID else { return }
        localReplySendsInFlight.remove(localReplySendID)
        localReplySendsAwaitingPublication.remove(localReplySendID)
    }

    func handleReplyOptimisticMessagePersisted(
        targetMessageID: NSManagedObjectID,
        anchorIntent: PostSendAnchorIntent,
        messageCount: Int,
        totalMessageCount: Int,
        isInitialWindowLoaded: Bool,
        scrollAction: @escaping BottomAnchorAction
    ) {
        guard isVisible else {
            Log.diagnostic(
                .chatView,
                level: .info,
                "ChatView skipping optimistic reply publication visible=\(isVisible) loaded=\(isInitialWindowLoaded) messages=\(messageCount) total=\(totalMessageCount)",
                category: .ui
            )
            return
        }

        Log.diagnostic(
            .chatView,
            level: .info,
            "ChatView optimistic reply publication requested messages=\(messageCount) total=\(totalMessageCount)",
            category: .ui
        )
        optimisticReplyPublicationAttempts[targetMessageID]?.task.cancel()
        // The tail-append fast path (`VirtualScrollState+TailAppend`) has
        // usually published the row in the optimistic save's own turn. That is
        // not proof SwiftUI has laid it out: the hops between here and the
        // scroll are main-actor jobs, which can drain before the run-loop pass
        // that commits the update, and a scroll resolved against the old
        // layout slides to the old bottom, then the follow snaps it the rest
        // of the way. Such a row waits one frame
        // (`UIConfig.postSendLayoutCommitDelay`), not the 50ms a row this
        // task still has to load waits.
        let wasAlreadyPublished = isMessagePublished(targetMessageID)
        let localReplySendID = anchorIntent.localReplySendID
        let publicationAttemptID = UUID()
        let publicationTask = Task { [ensureVisibleMessage] in
            guard !Task.isCancelled else { return false }
            let didPublishTarget = await ensureVisibleMessage(targetMessageID)
            return !Task.isCancelled && didPublishTarget
        }
        optimisticReplyPublicationAttempts[targetMessageID] = .init(
            id: publicationAttemptID,
            task: publicationTask
        )
        // Admission consumes this task even after it completes so it never
        // mistakes a successful publication for a reason to reload latest.
        taskManager.run(
            TaskKey.optimisticReplyPublication(targetMessageID)
        ) { [weak self, publicationTask] in
            let didPublishTarget = await publicationTask.value
            guard let self else { return }
            // On every exit, whether or not it scrolls: from here on the send's
            // own count bump is recognised by its optimistic row
            // (`isCountChangeOwnedByLocalReplySend`), and nothing else may be
            // silenced for the rest of a long preflight.
            defer {
                if let localReplySendID {
                    self.localReplySendsAwaitingPublication.remove(localReplySendID)
                }
            }
            guard !Task.isCancelled, self.isVisible else { return }
            guard didPublishTarget else {
                Log.diagnostic(
                    .chatView,
                    level: .warning,
                    "ChatView optimistic reply was not published; skipping bottom anchor",
                    category: .ui
                )
                return
            }
            guard isInitialWindowLoaded else {
                Log.diagnostic(
                    .chatView,
                    level: .info,
                    "ChatView optimistic reply published before initial window completed; skipping bottom anchor",
                    category: .ui
                )
                return
            }
            guard self.userScrollInteractionRevision ==
                    anchorIntent.userScrollInteractionRevision else {
                Log.diagnostic(
                    .chatView,
                    level: .info,
                    "ChatView optimistic reply published after newer user scroll; preserving takeover",
                    category: .ui
                )
                return
            }

            // The send's one scroll: animated, one frame after a row that was
            // already in the window (only a row this task had to load waits
            // `contentChangeScrollDelay` for its layout). There is no
            // stabilization step any more: the follow armed below corrects
            // growth the slide could not see (a bubble resolving its content
            // late), and a second, unanimated scroll 200ms later only snapped
            // a transcript that was already at the bottom.
            // Also what the slide of a scroll that takes this one's place records in its
            // stead (`WaitingBottomScroll.recordSlide`), so admission still waits that slide
            // out.
            let recordPostSendSlide: @MainActor () -> Void = { [weak self] in
                guard let self else { return }
                self.postSendAnimatedScrollSettlesAt =
                    self.now() + UIConfig.scrollAnimationDuration
            }
            self.scrollToBottom(
                messageCount: max(1, max(messageCount, totalMessageCount)),
                delay: wasAlreadyPublished
                    ? UIConfig.postSendLayoutCommitDelay
                    : UIConfig.contentChangeScrollDelay,
                reloadLatestWindow: false,
                recordSlide: recordPostSendSlide
            ) { step in
                if step.animated {
                    recordPostSendSlide()
                }
                scrollAction(step)
            }
            // Keep following bounded layout growth while local preflight is
            // still running. Admission refreshes this grace period once more.
            if self.isReadyToShow {
                self.armPostSendBottomFollow()
            }
        }
    }

    /// Reconfirms exact-row publication after local preflight reaches the
    /// durable Gmail-admission boundary, then performs one non-animated
    /// correction for layout or sync-echo growth that happened during preflight
    /// — only when the bottom anchor is not already on screen. At the bottom
    /// the correction had nothing to do, and when admission came within ~50ms
    /// of publication it landed mid-slide and snapped the rest of it.
    func handleReplySendAdmitted(
        targetMessageID: NSManagedObjectID,
        anchorIntent: PostSendAnchorIntent,
        messageCount: Int,
        totalMessageCount: Int,
        isInitialWindowLoaded: Bool,
        scrollAction: @escaping BottomAnchorAction
    ) {
        let effectiveMessageCount = max(messageCount, totalMessageCount)
        let initialPublicationAttempt = optimisticReplyPublicationAttempts[
            targetMessageID
        ]
        guard isVisible else {
            Log.diagnostic(
                .chatView,
                level: .info,
                "ChatView skipping reply-admission publication because the chat is not visible",
                category: .ui
            )
            return
        }

        // Admission is the final exact-row safety net. Delay first so the
        // optimistic path keeps priority, then join any in-flight publication
        // before retrying. VirtualScrollState must never reconcile the same
        // explicit row concurrently from these two send phases.
        taskManager.run(
            TaskKey.replyAdmissionStabilization(targetMessageID)
        ) { [weak self, ensureVisibleMessage, sleep] in
            guard let self else { return }
            defer {
                if let initialPublicationAttempt {
                    self.clearOptimisticReplyPublicationAttempt(
                        for: targetMessageID,
                        id: initialPublicationAttempt.id
                    )
                }
            }
            let step = BottomAnchorStep(
                delay: max(UIConfig.initialScrollDelay, UIConfig.scrollAnimationDuration),
                animated: false,
                logMessage: "ChatView reply-admission stabilization -> bottom anchor"
            )
            await sleep(UInt64(step.delay * 1_000_000_000))
            guard !Task.isCancelled, self.isVisible else {
                return
            }

            let didPublishTarget: Bool
            if let initialPublicationAttempt,
               await initialPublicationAttempt.task.value {
                didPublishTarget = true
            } else {
                guard !Task.isCancelled, self.isVisible else { return }
                didPublishTarget = await ensureVisibleMessage(targetMessageID)
            }
            guard !Task.isCancelled, self.isVisible else { return }
            guard didPublishTarget else {
                Log.diagnostic(
                    .chatView,
                    level: .warning,
                    "ChatView reply-admission fallback could not publish the optimistic row",
                    category: .ui
                )
                return
            }
            guard isInitialWindowLoaded,
                  self.isReadyToShow,
                  effectiveMessageCount > 0,
                  self.userScrollInteractionRevision ==
                    anchorIntent.userScrollInteractionRevision else {
                Log.diagnostic(
                    .chatView,
                    level: .info,
                    "ChatView published reply at admission without optional stabilization",
                    category: .ui
                )
                return
            }
            // Let a post-send slide still in flight finish first: its anchor
            // reads offscreen until it lands, which must not buy a snap.
            let remainingSlide = self.postSendAnimatedScrollSettlesAt - self.now()
            if remainingSlide > 0 {
                await sleep(UInt64(remainingSlide * 1_000_000_000))
                guard !Task.isCancelled, self.isVisible,
                      self.userScrollInteractionRevision ==
                        anchorIntent.userScrollInteractionRevision else {
                    return
                }
            }
            if self.isTrackedBottomAnchorVisible {
                Log.diagnostic(
                    .chatView,
                    level: .info,
                    "ChatView reply admission found bottom anchor visible; no stabilization scroll",
                    category: .ui
                )
            } else {
                scrollAction(step)
            }
            self.armPostSendBottomFollow()
        }
    }

    func handleReplySendFailed(targetMessageID: NSManagedObjectID) {
        optimisticReplyPublicationAttempts[targetMessageID]?.task.cancel()
        optimisticReplyPublicationAttempts.removeValue(forKey: targetMessageID)
        taskManager.cancel(TaskKey.optimisticReplyPublication(targetMessageID))
        taskManager.cancel(TaskKey.replyAdmissionStabilization(targetMessageID))
    }

    private func clearOptimisticReplyPublicationAttempt(
        for messageObjectID: NSManagedObjectID,
        id: UUID
    ) {
        guard optimisticReplyPublicationAttempts[messageObjectID]?.id == id else {
            return
        }
        optimisticReplyPublicationAttempts.removeValue(forKey: messageObjectID)
    }

    private func armPostSendBottomFollow() {
        // The sent row can keep changing height as bubble content resolves and
        // the sync echo rewrites it. A fresh bounded follow corrects that late
        // growth while a real user scroll still cancels the behavior. Fresh
        // also means over a follow scroll still being validated: replacing
        // that case cancels the validation and drops its growth latch.
        armFreshPostRevealBottomFollow()
    }

    /// A report that is the first under a new text size, from a reader at
    /// rest at the bottom of a revealed transcript, arms a fresh follow
    /// (`ChatTranscriptTextSizeFollowPolicy`), which answers the growth the
    /// new size brings as it answers a bubble's late load. Its state is the
    /// follow's own case, like every follow's.
    private func armBottomFollowForTextSizeChangeIfDue(
        wasBottomAnchorVisible: Bool,
        isUserScrollInteractionActive: Bool
    ) {
        guard ChatTranscriptTextSizeFollowPolicy.armsFollow(
            wasBottomAnchorVisible: wasBottomAnchorVisible,
            isTranscriptRevealed: isReadyToShow,
            isChatVisible: isVisible,
            isShowingLatestWindow: isTrackedShowingLatestWindow,
            isUserScrollTakeoverActive: isUserScrollTakeoverActive,
            isUserScrollInteractionActive: isUserScrollInteractionActive,
            isScrollPhaseUserDriven: isTrackedScrollPhaseUserDriven
        ) else {
            return
        }
        armFreshPostRevealBottomFollow()
        Log.diagnostic(
            .chatView,
            level: .info,
            "ChatView text size changed at the bottom -> fresh bottom follow",
            category: .ui
        )
    }

    private func armBottomFollowForResizeIfDue(
        wasBottomAnchorVisible: Bool,
        isUserScrollInteractionActive: Bool
    ) {
        // An armed follow whose deadline has passed since the last report was keeping the
        // reader at the bottom, and nothing cancelled it (a scroll away cancels a follow), so
        // the reader counts as there whatever the last report read: a window dragged past a
        // follow's 30 s cap, whose last report had the anchor pushed off by the drag, is
        // followed on. A live follow is refused by the policy's own term.
        guard ChatTranscriptResizeFollowPolicy.armsFollow(
            wasBottomAnchorVisible: wasBottomAnchorVisible || isPostRevealBottomFollowArmed,
            isTranscriptRevealed: isReadyToShow,
            isChatVisible: isVisible,
            isShowingLatestWindow: isTrackedShowingLatestWindow,
            isFollowLive: isPostRevealBottomFollowLive,
            isUserScrollTakeoverActive: isUserScrollTakeoverActive,
            isUserScrollInteractionActive: isUserScrollInteractionActive,
            isScrollPhaseUserDriven: isTrackedScrollPhaseUserDriven
        ) else {
            return
        }
        armFreshPostRevealBottomFollow()
        Log.diagnostic(
            .chatView,
            level: .info,
            "ChatView viewport resized at the bottom -> fresh bottom follow",
            category: .ui
        )
    }

    /// Sync is replacing a reply the user sent with Gmail's copy of it
    /// (`VirtualScrollState.sentReplyEchoSwaps`), heard in the turn of the merge that brings
    /// it, before the reload that lays the copy out where the reply was. A reader at rest at
    /// the bottom (`ChatTranscriptEchoSwapFollowPolicy`, which says why) gets two things, so a
    /// copy laid out taller than the reply is answered whenever it lands, not only within the
    /// send's own follow:
    /// - one scroll to the bottom once the layout that shows the copy is published, the
    ///   scroll an arrival's count change waits for (`countScrollAwaitingArrivalRefresh`,
    ///   run by `handleRefreshedInsertedMessageEvent`). It reads no geometry report, which is
    ///   why it is there: on CI's iOS 26.5 the report carrying the copy's growth never reached
    ///   the follow below (no follow scroll, cancel or give-up was logged, and the transcript
    ///   ended 484 points above its end), where on iOS 27.0 it does;
    /// - a fresh follow, over a follow still live as the send's is
    ///   (`armPostSendBottomFollow`), which answers growth a later report carries.
    ///
    /// Neither answers a copy whose bubble publishes it after that scroll has run where no
    /// report carries the growth: the bubble keeps the sent text until its load of the copy
    /// ends. `handleSentReplyEchoContentPublished` does.
    ///
    /// - Parameters:
    ///   - messageCount: the transcript's message count, which the scroll takes as an
    ///     arrival's does (the swap leaves it where it was).
    ///   - stabilizeBottomAnchor: the keyboard or the field is up, so the scroll is followed
    ///     by a correction, as an arrival's is.
    func handleSentReplyEchoSwap(messageCount: Int, stabilizeBottomAnchor: Bool) {
        guard ChatTranscriptEchoSwapFollowPolicy.armsFollow(
            wasBottomAnchorVisible: isTrackedBottomAnchorVisible,
            isTranscriptRevealed: isReadyToShow,
            isChatVisible: isVisible,
            isShowingLatestWindow: isTrackedShowingLatestWindow,
            isUserScrollTakeoverActive: isUserScrollTakeoverActive,
            isUserScrollInteractionActive: isTrackedUserScrollInteractionActive,
            isScrollPhaseUserDriven: isTrackedScrollPhaseUserDriven
        ) else {
            Log.diagnostic(
                .chatView,
                level: .info,
                "ChatView sent reply replaced by its sync echo -> no follow revealed=\(isReadyToShow) visible=\(isVisible) latest=\(isTrackedShowingLatestWindow) takeover=\(isUserScrollTakeoverActive) finger=\(isTrackedUserScrollInteractionActive) userPhase=\(isTrackedScrollPhaseUserDriven) \(trackedGeometryDescription)",
                category: .ui
            )
            return
        }
        armFreshPostRevealBottomFollow()
        // Parked even while another reply of this chat waits for its publication anchor
        // (`localReplySendsAwaitingPublication`), on purpose. Both scrolls go to the bottom, so
        // at worst one runs during the other's slide and the motion differs. Without this one,
        // a taller echo laid out after that anchor's scroll is left to the follow alone, which
        // misses the growth on iOS 26.5, and the reader stays above the end (review of PR 749).
        if messageCount > 0 {
            // Replaces a scroll an earlier change was waiting to make: both go to the bottom.
            countScrollRevision &+= 1
            countScrollAwaitingArrivalRefresh = CountChangeScroll(
                messageCount: messageCount,
                stabilizeForComposer: stabilizeBottomAnchor,
                isSentReplyEchoSwaps: true
            )
        }
        Log.diagnostic(
            .chatView,
            level: .info,
            "ChatView sent reply replaced by its sync echo at the bottom -> fresh bottom follow and a scroll once its layout is published \(trackedGeometryDescription)",
            category: .ui
        )
    }

    /// A bubble has published Gmail's copy of a reply over the reply it showed
    /// (`MessageBubbleViewModel.loadIfNeeded`'s `onPublishedOverAnotherMessage`, by way of
    /// `ChatTranscriptRowActions.sentReplyEchoContentPublications`), heard in the turn it is
    /// published, so before the row is laid out again. The bubble keeps the sent text through
    /// its load of the copy, so this, and not the layout the swap publishes, is when a copy
    /// laid out taller than the reply grows the content, as long after the swap as the load
    /// took.
    ///
    /// A reader at rest at the bottom is then slid to the content's end once the copy is laid
    /// out, and corrected after the slide as an arrival is under the keyboard, on the swap's
    /// own terms (`ChatTranscriptEchoSwapFollowPolicy`). They are read here, in the turn of
    /// the publication: not carried from the swap, since the reader may have moved since, and
    /// not read again when the slide is due, since where a report carries the copy's growth
    /// it has by then pushed the anchor off screen. Like the scroll the swap parks it reads no
    /// geometry report. That one runs `UIConfig.contentChangeScrollDelay` after the swap's
    /// layout is published, and a load that ended later than that left the copy's growth to
    /// the follow alone, which on CI's iOS 26.5 never hears of it: the mounted taller-echo
    /// test ended 484 points above the content's end in two CI runs (2026-12-20 on main,
    /// 2027-01-01 on PR 776), each with that one scroll logged and the transcript where it
    /// was, and in the first the growth sampled a second after the echo's save. It takes the
    /// place of that scroll where it has not run yet (one task key), and is a second scroll
    /// to the place the transcript already rests at where the copy is no taller than the
    /// reply.
    ///
    /// The key is the one `scrollToBottom` schedules every scroll under, so this one also
    /// takes the place of an arrival's scroll, a send's, the keyboard's or the field's where
    /// one still holds it, and a scroll replaced is cancelled without a word
    /// (`ViewModelTaskManager.run`; this scroll's review, 2027-01-01). The scroll replaced was
    /// going to the bottom too, and this one's correction comes no sooner than the last of
    /// its steps would have, so those steps are not owed again. Two things it does besides
    /// its steps are, and this scroll takes them over (`WaitingBottomScroll`):
    /// - the latest window's load, from a scroll scheduled to load it that would still have
    ///   loaded: one whose gate is open, and one inside a load now, whatever its gate. A load
    ///   cancelled under it publishes nothing, and a merge that landed during the load had
    ///   been left to it, so the message the count rose for stayed unpublished and this
    ///   scroll slid to the old window's end. It is asked for as that scroll asked, with its
    ///   count, before this scroll's steps and before each of the two, which can be more asks
    ///   than that scroll still owed, and each is the guarded one
    ///   (`VirtualScrollState.loadLatestWindowIfNeeded`). From no other scroll: not one that
    ///   loads no window, and not one that closed its gate outside a load, which would have
    ///   asked for nothing more. Its gate closes for another scroll on its way (a count that
    ///   came before its layout, the swap's park, a send), where a load started in its place
    ///   could only take the place of the merge's own (`handleMessageCountChange`, "A
    ///   count-first merge owns a latest-window reload"), and a drag cancels the one in its
    ///   place with nothing published. And it closes where `discardPendingArrivals` ends the
    ///   scroll with its task left under the key (a wheel or trackpad phase, content moved
    ///   toward history, a layout with nothing of the arrival's to show), where nothing is
    ///   owed.
    /// - what its slide records: an arrival's `arrivalSlideSettlesAt`, so an arrival
    ///   published during this slide shares it and starts no second one over it, and a send's
    ///   `postSendAnimatedScrollSettlesAt`, so admission waits this slide out and does not
    ///   snap over it. From whatever such scroll holds the key, also one that closed its gate
    ///   or is past its slide: an arrival's record is written only while an arrival waits at
    ///   the bottom to be confirmed there, which a slide made then is for. Never from the
    ///   scroll the swap parks (`scheduleCountChangeScroll` says why).
    /// The gate stays this scroll's own (`countScrollRevision`, as an arrival's) for every
    /// load and step, also over a send's, the keyboard's or the field's scroll, which have
    /// none: each bump of it is a reader taking the transcript over, a chat no longer shown,
    /// a layout that is not the latest window's or that comes before the reveal, or another
    /// scroll to the bottom on its way under the same key, and a scroll with no gate would
    /// go on loading the latest window under a reader who has scrolled into history. Nor is
    /// an arrival's way with its steps taken over: its slide left to one under way (the next
    /// paragraph), its correction held for the end of a slide the scroll view calls under
    /// way. What one of the other scrolls loses when another of them takes its place is as
    /// it was before this scroll, and is not taken up here.
    ///
    /// It is not an arrival's scroll (`scheduleCountChangeScroll`), which leaves its slide to
    /// one already under way for an arrival not yet confirmed at the bottom. The copy is such
    /// an arrival until a geometry report confirms it, a copy the size of the reply changes
    /// no geometry, and the slide under way is the swap's own, toward the end the content had
    /// before it grew. The scroll view can also call that slide under way long after it is
    /// over: one made over no distance left the scroll phase at `.animating` until the next
    /// scroll (iOS 27.3 simulator, 2027-01-01, five seconds in the mounted test). Sent as an
    /// arrival's, this scroll was dropped there and the mounted test stayed 484 points short.
    ///
    /// No follow is armed here: the swap's is a fresh one, and arming another over it would
    /// end a check of its scroll in flight.
    ///
    /// - Parameter messageCount: the transcript's message count, as the swap's scroll takes
    ///   it.
    func handleSentReplyEchoContentPublished(
        messageCount: Int,
        scrollAction: @escaping BottomAnchorAction
    ) {
        guard messageCount > 0,
              ChatTranscriptEchoSwapFollowPolicy.armsFollow(
                wasBottomAnchorVisible: isTrackedBottomAnchorVisible,
                isTranscriptRevealed: isReadyToShow,
                isChatVisible: isVisible,
                isShowingLatestWindow: isTrackedShowingLatestWindow,
                isUserScrollTakeoverActive: isUserScrollTakeoverActive,
                isUserScrollInteractionActive: isTrackedUserScrollInteractionActive,
                isScrollPhaseUserDriven: isTrackedScrollPhaseUserDriven
              ) else {
            Log.diagnostic(
                .chatView,
                level: .info,
                "ChatView sync echo's content published in its bubble -> no scroll revealed=\(isReadyToShow) visible=\(isVisible) latest=\(isTrackedShowingLatestWindow) takeover=\(isUserScrollTakeoverActive) finger=\(isTrackedUserScrollInteractionActive) userPhase=\(isTrackedScrollPhaseUserDriven) \(trackedGeometryDescription)",
                category: .ui
            )
            return
        }
        // A reader who takes the transcript over before a step runs ends it, as they end an
        // arrival's (`discardPendingArrivals`, `handleUserScrollInteraction`).
        let revision = countScrollRevision
        // Read before `scrollToBottom` puts this scroll in the waiting one's place.
        let replaced = waitingBottomScroll
        let takesOverWindowLoad: Bool
        if let replaced, replaced.reloadsLatestWindow {
            takesOverWindowLoad = replaced.isCurrent() || replaced.windowLoad.isInFlight
        } else {
            takesOverWindowLoad = false
        }
        let recordReplacedScrollsSlide: (@MainActor () -> Void)? = replaced?.recordSlide
        scrollToBottom(
            messageCount: messageCount,
            delay: UIConfig.contentChangeScrollDelay,
            includeStabilizationStep: true,
            knownTotalCount: takesOverWindowLoad ? replaced?.knownTotalCount : messageCount,
            reloadLatestWindow: takesOverWindowLoad,
            isCurrent: { [weak self] in self?.countScrollRevision == revision },
            // Handed on in turn, to another copy's scroll that takes this one's place.
            recordSlide: recordReplacedScrollsSlide
        ) { step in
            if step.animated {
                recordReplacedScrollsSlide?()
            }
            scrollAction(step)
        }
        Log.diagnostic(
            .chatView,
            level: .info,
            "ChatView sync echo's content published in its bubble at the bottom -> a scroll once it is laid out \(trackedGeometryDescription) takesOverWindowLoad=\(takesOverWindowLoad) takesOverSlideRecord=\(recordReplacedScrollsSlide != nil)",
            category: .ui
        )
    }

    /// A post-reveal follow is armed and its deadline has not passed. One whose deadline has
    /// passed is ended by the next report that reaches it, which answers nothing, so a resize
    /// arriving then arms a fresh follow instead.
    private var isPostRevealBottomFollowLive: Bool {
        let follow: BottomFollow
        switch postRevealBottomFollowState {
        case .inactive:
            return false
        case .following(let armed), .waitingForGrowth(let armed):
            follow = armed
        case .checkingAfterScroll(let armed, _, _):
            follow = armed
        }
        return now() < follow.deadline
    }

    /// A new post-reveal follow with its own arm time and the full grace,
    /// over whatever follow was live: an old arm time would cap every slide
    /// at a lifetime that may already have run out.
    private func armFreshPostRevealBottomFollow() {
        let armedAt = now()
        postRevealBottomFollowState = .following(
            BottomFollow(
                armedAt: armedAt,
                deadline: armedAt + Self.postRevealBottomFollowGracePeriod
            )
        )
    }

#if DEBUG
    /// Lets tests join the scheduled bottom-anchor scroll (a count change's or
    /// a send's) before asserting that no other scroll landed, instead of
    /// waiting a scheduler-dependent number of yields.
    func waitForBottomAnchorScrollCompletion() async {
        await taskManager.waitForCompletion(of: TaskKey.bottomAnchor)
    }

    /// Lets tests join a send's optimistic-publication anchor, including the
    /// exits that skip its scroll.
    func waitForOptimisticReplyPublicationCompletion(
        targetMessageID: NSManagedObjectID
    ) async {
        await taskManager.waitForCompletion(
            of: TaskKey.optimisticReplyPublication(targetMessageID)
        )
    }

    /// Lets tests join a send's admission step before asserting it did not
    /// scroll.
    func waitForReplyAdmissionCompletion(targetMessageID: NSManagedObjectID) async {
        await taskManager.waitForCompletion(
            of: TaskKey.replyAdmissionStabilization(targetMessageID)
        )
    }
#endif

    func handlePersonDisplayInfoDidChange(senderGroupingMessages: [ChatMessageRowModel]) {
        contactRefreshToken &+= 1
        loadResolvedDisplayName()
        refreshSenderGroupingKeys(using: senderGroupingMessages)
    }

    func senderRunKey(
        for message: ChatMessageRowModel?,
        isEffectivelyOneToOneConversation: Bool
    ) -> String? {
        guard let message else { return nil }
        guard !message.isFromMe else { return "me" }
        guard let senderEmail = senderEmail(for: message) else { return "email:" }

        let normalizedEmail = EmailNormalizer.normalize(senderEmail)
        if isEffectivelyOneToOneConversation {
            return senderGroupingKeysByEmail[normalizedEmail] ?? "email:\(normalizedEmail)"
        }

        return "email:\(normalizedEmail)"
    }

    private func prefetchVisibleContent(from visibleMessages: [ChatMessageRowModel]) {
        let config = VirtualScrollConfiguration.default
        let prefetchLimit = config.visibleItemCount + config.bufferSize
        let recentMessages = visibleMessages.suffix(prefetchLimit)
        let senderEmails = recentMessages.compactMap(\.senderEmail)

        prefetchSenderContacts(senderEmails)
    }

    private func refreshSenderGroupingKeys(using visibleMessages: [ChatMessageRowModel]) {
        var uniqueSenderEmails: [String] = []
        var seenEmails = Set<String>()
        for message in visibleMessages {
            guard let email = senderEmail(for: message) else { continue }
            let normalizedEmail = EmailNormalizer.normalize(email)
            guard !normalizedEmail.isEmpty,
                  seenEmails.insert(normalizedEmail).inserted else {
                continue
            }
            uniqueSenderEmails.append(email)
        }

        taskManager.run("senderGrouping") { [loadSenderGroupingKeys] in
            let groupingKeys = await loadSenderGroupingKeys(uniqueSenderEmails)
            guard !Task.isCancelled else { return }
            // This runs on every displayed-ID change, a send and its echo
            // included, and usually resolves the same keys. Assigning anyway
            // published objectWillChange, which the chat session forwards, so
            // every realized bubble re-evaluated its body for nothing.
            if self.senderGroupingKeysByEmail != groupingKeys {
                self.senderGroupingKeysByEmail = groupingKeys
            }
        }
    }

    private func senderEmail(for message: ChatMessageRowModel) -> String? {
        if let senderEmail = message.senderGroupingKeyInput?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !senderEmail.isEmpty {
            return senderEmail
        }

        return nil
    }

    private func startInitialAnchorIfPossible(
        messageCount: Int,
        visibleMessages: [ChatMessageRowModel],
        totalMessageCount: Int,
        isInitialWindowLoaded: Bool,
        reason: String,
        scrollAction: @escaping BottomAnchorAction
    ) {
        guard !isReadyToShow else { return }

        let anchorMessageCount = max(messageCount, totalMessageCount)

        guard anchorMessageCount > 0 else {
            initialRevealState = .ready(wasEmptyConversation: true)
            Log.diagnostic(
                .chatView,
                level: .info,
                "ChatView initial anchor skipped for empty conversation reason=\(reason)",
                category: .ui
            )
            reportInitialReveal(.emptyConversation, nudges: 0)
            return
        }

        guard isInitialWindowLoaded else {
            Log.diagnostic(
                .chatView,
                level: .info,
                "ChatView initial anchor deferred until virtual window loads reason=\(reason) messages=\(messageCount) visible=\(visibleMessages.count) total=\(totalMessageCount)",
                category: .ui
            )
            return
        }

        guard !visibleMessages.isEmpty else {
            Log.diagnostic(
                .chatView,
                level: .info,
                "ChatView initial anchor waiting for visible rows reason=\(reason) messages=\(messageCount) total=\(totalMessageCount)",
                category: .ui
            )
            return
        }

        if initialPresentationAnchor == .top {
            initialRevealState = .ready(wasEmptyConversation: false)
            Log.diagnostic(
                .chatView,
                level: .info,
                "ChatView initial rows revealed at top reason=\(reason) messages=\(anchorMessageCount)",
                category: .ui
            )
            reportInitialReveal(.revealedAtTop, nudges: 0)
            return
        }

        performInitialScroll(
            messageCount: anchorMessageCount,
            reason: reason,
            scrollAction: scrollAction
        )
    }

    private func performInitialScroll(
        messageCount: Int,
        reason: String,
        scrollAction: @escaping BottomAnchorAction
    ) {
        guard !hasStartedInitialAnchor else {
            Log.diagnostic(
                .chatView,
                level: .info,
                "ChatView initial anchor already scheduled reason=\(reason) messages=\(messageCount)",
                category: .ui
            )
            return
        }

        // The one place a pass starts. Everything it records begins at its
        // initial value because it begins in a new `InitialPass`.
        let startedAt = now()
        let revealDeadline = startedAt + Self.initialAnchorRevealTimeLimit
        initialRevealState = .pending(InitialPass(startedAt: startedAt, revealDeadline: revealDeadline))
        initialAnchorGeometryCheckID = UUID()
        Log.diagnostic(
            .chatView,
            level: .info,
            "ChatView initial anchor awaiting layout reason=\(reason) messages=\(messageCount)",
            category: .ui
        )
        armInitialRevealWatchdog(deadline: revealDeadline, scrollAction: scrollAction)
        if messageCount > 1 {
            taskManager.run(TaskKey.initialBottomAnchor) { [loadLatestWindowIfNeeded] in
                await loadLatestWindowIfNeeded(nil)
            }
        }
    }

    /// Reveals a pass still pending `initialRevealWatchdogGrace` after its
    /// time limit, when no geometry report has evaluated the deadline.
    ///
    /// The deadline is otherwise read only inside
    /// `handleBottomAnchorGeometryUpdate`, which the view calls from geometry
    /// and `initialAnchorGeometryCheckID` changes. Every pending phase keeps
    /// those coming (each re-probe task ends in a check-ID bump), so a pass
    /// still pending after the grace means the reports stopped, as when
    /// SwiftUI drops a chat-open update's third and later geometry reports;
    /// the check-ID re-read ending each pending phase covers them. Without
    /// the watchdog a stopped signal would leave the transcript hidden behind
    /// the spinner until the reader drags it out. Waking before the deadline
    /// (`now()` is `systemUptime`, which stops while the device sleeps; the
    /// sleep's clock need not) re-arms once for the time left, then leaves
    /// anything still short to the next geometry report rather than
    /// re-sleeping in a loop a test's immediate sleep would spin.
    private func armInitialRevealWatchdog(
        deadline: TimeInterval,
        scrollAction: @escaping BottomAnchorAction
    ) {
        let waitNanoseconds = UInt64(
            (Self.initialAnchorRevealTimeLimit + Self.initialRevealWatchdogGrace) * 1_000_000_000
        )
        taskManager.run(TaskKey.initialRevealWatchdog) { [weak self, watchdogSleep] in
            await watchdogSleep(waitNanoseconds)
            guard !Task.isCancelled, let self else { return }
            let remaining = deadline - self.now()
            if remaining > 0 {
                await watchdogSleep(UInt64(remaining * 1_000_000_000))
            }
            guard !Task.isCancelled,
                  case .pending(let pass) = self.initialRevealState,
                  // A restarted pass armed its own deadline and watchdog.
                  pass.revealDeadline == deadline,
                  self.now() >= deadline else {
                return
            }
            let lastReport = pass.lastGeometryReportAt.map {
                String(format: "%.2fs ago", self.now() - $0)
            } ?? "never"
            self.completeInitialReveal(
                outcome: .watchdog,
                armsBottomFollowAfterFallback: pass.hasObservedBottomAnchorGeometry,
                fallbackReason: "time limit passed with no geometry report revealing it (watchdog; last report \(lastReport))"
            )
            // The geometry handler's deferred check never ran for this reveal.
            self.updatePastContentEndCorrection(scrollAction: scrollAction)
        }
    }

    private var hasStartedInitialAnchor: Bool {
        initialRevealState != .waitingForRows
    }

    private var initialAnchorWasForEmptyConversation: Bool {
        initialRevealState == .ready(wasEmptyConversation: true)
    }

    private func beginInitialVisibilityConfirmation(
        scrollAction: @escaping BottomAnchorAction
    ) {
        guard case .pending(var pass) = initialRevealState else { return }
        pass.phase = .confirmingVisibility
        initialRevealState = .pending(pass)
        let scrollAttempts = pass.scrollAttempts
        let confirmationDelay = pinsContentEndWhileHidden
            ? max(2 * UIConfig.postSendLayoutCommitDelay,
                  pass.startedAt + UIConfig.initialRevealMinimumHiddenTime - now())
            : UIConfig.initialScrollDelay
        taskManager.run(TaskKey.initialGeometryCheck) { [weak self, sleep] in
            await sleep(UInt64(confirmationDelay * 1_000_000_000))
            guard !Task.isCancelled,
                  let self,
                  case .pending(let currentPass) = self.initialRevealState,
                  currentPass.phase == .confirmingVisibility,
                  currentPass.scrollAttempts == scrollAttempts,
                  self.isTrackedBottomAnchorVisible,
                  // Defensive: a parked report normally reaches the pending
                  // branch, which leaves .confirmingVisibility before this
                  // wakes. This covers one that bypasses it (an armed follow
                  // returning early during a restarted pass).
                  !self.isTrackedContentParkedPastEnd else {
                return
            }
            guard self.isTrackedNewestRowRealized else {
                // The anchor stayed at the content end through the
                // confirmation delay, but the newest row's view never
                // entered the hierarchy: the lazy stack left the tail
                // unrealized, and validating would reveal a blank transcript
                // (`ChatTranscriptRealizationPolicy`). Probe with a real
                // offset change; the re-probe it schedules re-confirms.
                self.continueInitialPass(
                    didObserveGrowth: false,
                    probeKind: .realizationNudge,
                    scrollAction: scrollAction
                )
                return
            }
            self.updatePendingInitialPass { $0.phase = .validatingVisibility }
            self.initialAnchorGeometryCheckID = UUID()
        }
    }

    /// The view's newest displayed row entered the hierarchy (its
    /// `onAppear`). While the hidden pass is pending, re-probe at once so a
    /// confirmation waiting on realization does not wait for the next
    /// geometry change as well. The report this triggers carries the new
    /// `isNewestRowRealized`; a pass mid re-check only latches it.
    func handleNewestRowRealized() {
        guard case .pending = initialRevealState else { return }
        initialAnchorGeometryCheckID = UUID()
    }

    /// Scrolls to the bottom anchor for `follow` and starts the validation
    /// of that scroll.
    ///
    /// - Parameter carriedGrowthLatch: growth latched during the scroll this
    ///   one retries, which that scroll's validation did not consume. False
    ///   for a follow's first scroll.
    private func requestPostRevealBottomScroll(
        _ follow: BottomFollow,
        scrollAttempts: Int,
        carriedGrowthLatch: Bool = false,
        scrollAction: @escaping BottomAnchorAction
    ) {
        guard now() < follow.deadline else {
            postRevealBottomFollowState = .inactive
            return
        }

        postRevealBottomFollowState = .checkingAfterScroll(
            follow,
            scrollAttempts: scrollAttempts,
            didObserveGrowth: carriedGrowthLatch
        )
        let deadline = follow.deadline
        taskManager.run(TaskKey.postRevealGeometryCheck) { [weak self, sleep] in
            await sleep(UInt64(UIConfig.initialScrollDelay * 1_000_000_000))
            guard !Task.isCancelled,
                  let self,
                  case .checkingAfterScroll(let currentFollow, let currentAttempts, _) =
                    self.postRevealBottomFollowState,
                  currentFollow.deadline == deadline,
                  currentAttempts == scrollAttempts else {
                return
            }
            self.validatePostRevealBottomScroll(scrollAction: scrollAction)
        }
        scrollAction(
            BottomAnchorStep(
                delay: 0,
                animated: false,
                logMessage: scrollAttempts == 1
                    ? "ChatView post-reveal layout scroll -> bottom anchor"
                    : "ChatView post-reveal layout retry -> bottom anchor"
            )
        )
    }

    private func cancelPostRevealBottomFollowForNonLayoutScroll(
        contentMovedTowardHistory: Bool,
        isReaderScrolling: Bool
    ) {
        postRevealBottomFollowState = .inactive
        Log.diagnostic(
            .chatView,
            level: .info,
            "ChatView post-reveal bottom follow cancelled by non-layout scroll towardHistory=\(contentMovedTowardHistory) readerScrolling=\(isReaderScrolling) \(trackedGeometryDescription)",
            category: .ui
        )
    }

    /// Runs from the validation task of the follow scroll in flight, which
    /// has just matched the state it reads here. Every exit either leaves
    /// `.checkingAfterScroll` (that cancels the task this is running in,
    /// which has nothing left to do) or retries with a task of its own.
    private func validatePostRevealBottomScroll(scrollAction: @escaping BottomAnchorAction) {
        guard case .checkingAfterScroll(let follow, let scrollAttempts, let didLatchGrowth) =
                postRevealBottomFollowState else {
            return
        }
        guard now() < follow.deadline else {
            postRevealBottomFollowState = .inactive
            return
        }
        guard !isTrackedBottomAnchorVisible else {
            postRevealBottomFollowState = .following(
                didLatchGrowth
                    ? slidPostRevealFollow(extending: follow)
                    : follow
            )
            return
        }
        guard scrollAttempts < Self.maximumPostRevealScrollAttempts else {
            // Growth swallowed while this scroll's validation was in flight
            // means the anchor target moved under it; parking in
            // .waitingForGrowth would strand the viewport by exactly that
            // delta, because the delta was already consumed and no later
            // event will re-report it. Spend the latch on one more corrective
            // cycle instead.
            if didLatchGrowth {
                requestPostRevealBottomScroll(
                    slidPostRevealFollow(extending: follow),
                    scrollAttempts: 1,
                    scrollAction: scrollAction
                )
                return
            }
            postRevealBottomFollowState = .waitingForGrowth(follow)
            Log.diagnostic(
                .chatView,
                level: .info,
                "ChatView post-reveal follow scrolls left the anchor off screen -> waiting for growth \(trackedGeometryDescription)",
                category: .ui
            )
            return
        }

        // The retry keeps a latch this validation did not spend, as the
        // attempts-exhausted branch above is the one that consumes it.
        requestPostRevealBottomScroll(
            follow,
            scrollAttempts: scrollAttempts + 1,
            carriedGrowthLatch: didLatchGrowth,
            scrollAction: scrollAction
        )
    }

    /// Extends a live post-reveal follow's deadline for freshly observed
    /// growth, clamped to an absolute lifetime from the follow's arm time so
    /// a never-converging layout cannot keep the follow alive forever.
    private func slidPostRevealFollow(extending follow: BottomFollow) -> BottomFollow {
        var slidFollow = follow
        slidFollow.deadline = min(
            max(follow.deadline, now() + Self.postRevealBottomFollowGracePeriod),
            follow.armedAt + Self.maximumPostRevealBottomFollowLifetime
        )
        return slidFollow
    }

    /// The transcript is scrolled past its content end: the content's bottom
    /// edge sits above the viewport's bottom edge, so the space between them
    /// is empty. A transcript shorter than the viewport never reads as parked,
    /// because the view floors the content to the viewport height.
    ///
    /// Why it is tracked ("the chat opens blank until I scroll"). This is the
    /// most plausible mechanism for that report, not an observed one: the
    /// device-side cause was never reproduced. The scroll view does not clamp
    /// an offset past the end while at rest (simulator probe: an offset forced
    /// 400pt past the end stayed there, and `proxy.scrollTo(bottomID, anchor:
    /// .bottom)` from it landed exactly on the end). Before this check, the
    /// reveal gate and the bottom follow read only whether the 1pt anchor
    /// intersects the viewport. Parked `d` points past the end, the anchor
    /// sits `d` points above the viewport bottom, and the newest bubble sits
    /// the trailing spacer (the composer's height) plus 17pt above the anchor.
    /// From `d` of about viewport height - spacer - 17pt up to a full
    /// viewport, the anchor still intersects while every bubble is above the
    /// top edge: a blank transcript the gate confirmed. Parks of a viewport or
    /// more hide the anchor too, and after the reveal nothing corrected those
    /// either, because the follow answers only growth. The ordinary content
    /// shrinks tried in the simulator (tail rows collapsing, window slides and
    /// replacements) all clamped. So this checks the resulting geometry rather
    /// than any one cause.
    private var isTrackedContentParkedPastEnd: Bool {
        guard let trackedContentMinY,
              let trackedContentHeight,
              let trackedViewportHeight,
              trackedContentHeight > 0,
              trackedViewportHeight > 0 else {
            return false
        }
        return trackedContentMinY + trackedContentHeight <
            trackedViewportHeight - Self.pastContentEndTolerance
    }

    /// Scrolls a revealed transcript parked past its content end back to it,
    /// as the reader's next touch would (`isTrackedContentParkedPastEnd`).
    ///
    /// Every geometry update re-arms the check, so it fires only after the
    /// geometry has been quiet for a beat. A rubber-band bounce, an animated
    /// shift, or a spacer animating with the keyboard settles first and is
    /// never fought. It is not a jump into history, so user-scroll takeover
    /// does not block it. A finger on the transcript does, and so does a
    /// user-driven scroll phase (`isTrackedScrollPhaseUserDriven`).
    private func updatePastContentEndCorrection(scrollAction: @escaping BottomAnchorAction) {
        guard isTrackedContentParkedPastEnd else {
            consecutivePastContentEndCorrections = 0
            smallestParkedContentHeight = nil
            didLogPastContentEndCorrectionBound = false
            taskManager.cancel(TaskKey.pastContentEndCorrection)
            return
        }
        guard canCorrectPastContentEnd else {
            taskManager.cancel(TaskKey.pastContentEndCorrection)
            return
        }
        // A correction lands on the content end, and the next report reads
        // in range and resets the count. If the landing realizes rows shorter
        // than estimated (suspected, not observed), the same layout pass
        // moves the end up again and that report already reads parked; the
        // count alone would then run out while each correction still made
        // progress (`smallestParkedContentHeight`).
        if let smallestParkedContentHeight,
           let trackedContentHeight,
           trackedContentHeight < smallestParkedContentHeight - Self.geometryChangeTolerance {
            consecutivePastContentEndCorrections = 0
            didLogPastContentEndCorrectionBound = false
            // The restart records the low itself; see
            // `smallestParkedContentHeight` for why a low the correction
            // never fires at must not stay "new".
            self.smallestParkedContentHeight = trackedContentHeight
        }
        guard consecutivePastContentEndCorrections <
                Self.maximumConsecutivePastContentEndCorrections else {
            if !didLogPastContentEndCorrectionBound {
                didLogPastContentEndCorrectionBound = true
                // Always logged; see `completeInitialReveal`.
                Log.warning(
                    "ChatView parked past content end; correction bound reached; \(unredacted: trackedGeometryDescription)",
                    category: .ui
                )
            }
            return
        }
        let maximumCorrections = Self.maximumConsecutivePastContentEndCorrections
        taskManager.run(TaskKey.pastContentEndCorrection) { [weak self, sleep] in
            await sleep(UInt64(UIConfig.initialScrollDelay * 1_000_000_000))
            guard !Task.isCancelled,
                  let self,
                  self.isTrackedContentParkedPastEnd,
                  self.canCorrectPastContentEnd,
                  // A compensated shift owns the scroll until it settles; its
                  // settle re-runs this check (`finishCompensatedShiftHold`).
                  !self.isHoldingForCompensatedShift else {
                return
            }
            self.consecutivePastContentEndCorrections += 1
            if let trackedContentHeight = self.trackedContentHeight {
                self.smallestParkedContentHeight = min(
                    self.smallestParkedContentHeight ?? trackedContentHeight,
                    trackedContentHeight
                )
            }
            // Always logged; see `completeInitialReveal`.
            Log.warning(
                "ChatView parked past content end; correcting (\(self.consecutivePastContentEndCorrections) of \(maximumCorrections)); \(unredacted: self.trackedGeometryDescription)",
                category: .ui
            )
            scrollAction(
                BottomAnchorStep(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView parked past content end -> bottom anchor"
                )
            )
        }
    }

    /// Before the reveal the pending reveal machine owns scrolling (and
    /// treats a parked transcript as offscreen).
    private var canCorrectPastContentEnd: Bool {
        guard case .ready = initialRevealState else { return false }
        return isVisible &&
            !isTrackedUserScrollInteractionActive &&
            !isTrackedScrollPhaseUserDriven
    }

    private var trackedGeometryDescription: String {
        func describe(_ value: CGFloat?) -> String {
            value.map { String(format: "%.1f", $0) } ?? "nil"
        }
        let contentMaxY = trackedContentMinY.flatMap { minY in
            trackedContentHeight.map { minY + $0 }
        }
        return "anchorVisible=\(isTrackedBottomAnchorVisible) newestRowRealized=\(isTrackedNewestRowRealized) contentMaxY=\(describe(contentMaxY)) contentHeight=\(describe(trackedContentHeight)) viewportHeight=\(describe(trackedViewportHeight))"
    }

    /// Ends the hidden pass with a reveal.
    ///
    /// - Parameter outcome: how the pass ended: `.confirmed(…)`, or one of its
    ///   bounded fallbacks (`.timeLimitReached`, `.attemptsExhausted`,
    ///   `.watchdog`). Reported through `onInitialReveal` once the reveal is
    ///   published.
    /// - Parameter fallbackReason: why an unconfirmed reveal happened, for its
    ///   log line.
    private func completeInitialReveal(
        outcome: InitialRevealOutcome,
        armsBottomFollowAfterFallback: Bool = false,
        fallbackReason: String? = nil
    ) {
        guard case .pending(let pass) = initialRevealState else { return }

        let wasVisiblyConfirmed: Bool
        if case .confirmed = outcome {
            wasVisiblyConfirmed = true
        } else {
            wasVisiblyConfirmed = false
        }
        let armsBottomFollow = wasVisiblyConfirmed || armsBottomFollowAfterFallback
        if armsBottomFollow {
            let armedAt = now()
            postRevealBottomFollowState = .following(
                BottomFollow(
                    armedAt: armedAt,
                    deadline: armedAt + Self.postRevealBottomFollowGracePeriod
                )
            )
        } else {
            postRevealBottomFollowState = .inactive
        }
        taskManager.cancel(TaskKey.initialRevealWatchdog)
        // Last, so `isReadyToShow` is published once the follow is in place.
        // Ends the pass: its deadline and latches go with it.
        initialRevealState = .ready(wasEmptyConversation: false)
        if wasVisiblyConfirmed {
            Log.diagnostic(
                .chatView,
                level: .info,
                "ChatView initial anchor remained visible through stabilization; \(trackedGeometryDescription)",
                category: .ui
            )
        } else {
            let reason = fallbackReason ?? "fallback"
            let logMessage = armsBottomFollowAfterFallback
                ? "ChatView initial anchor \(reason); revealing with bottom follow"
                : "ChatView initial anchor \(reason); revealing fallback"
            // Always logged, not `Log.diagnostic`: the chat-view diagnostics
            // exist only in Debug builds launched from Xcode with
            // ESC_LOG_DIAGNOSTICS set, and the intermittent "chat opens blank
            // until I scroll" report never reproduced under them. A warning
            // persists in the device log, so the next blank open can be read
            // back afterwards. Geometry only; no message content.
            Log.warning("\(unredacted: logMessage); \(unredacted: trackedGeometryDescription)", category: .ui)
        }
        schedulePostRevealAudit()
        reportInitialReveal(outcome, nudges: pass.realizationNudgesIssued)
    }

    private func reportInitialReveal(_ outcome: InitialRevealOutcome, nudges: Int) {
        onInitialReveal(outcome)
        onInitialRevealMetrics(outcome, nudges)
    }

    /// Looks at the transcript once more `postRevealAuditDelay` after an
    /// automatic reveal and logs a warning if it still sits parked past its
    /// content end (`isTrackedContentParkedPastEnd`) while the correction
    /// could have run, with the correction's state. By then the past-end
    /// correction should have landed it, so the line means it was used up or
    /// its scroll did not land. A park the correction is deliberately holding
    /// for (a finger or user-driven scroll phase on the transcript, or a
    /// compensated shift still settling) is expected and logged at info only,
    /// so a reader rubber-banding the end does not write the warning the
    /// blank-open report is read by. Diagnostics only: it changes no state.
    ///
    /// Together with the reveal, correction and realization-nudge warnings,
    /// it splits the next device report of a blank open: a reveal or
    /// correction warning names a scroll position problem, a nudge warning
    /// names a lazy stack that left the tail unrealized through a first
    /// nudge (`ChatTranscriptRealizationPolicy.nudgeLog`: one nudge is the
    /// usual path and is a diagnostic only). No warning at all means the last
    /// geometry the coordinator received read as correct, with the newest
    /// row in the hierarchy, while nothing showed, which points at drawing
    /// rather than position or realization, unless geometry deliveries
    /// stopped (then the tracked values are stale; the watchdog's line says
    /// when the last report came).
    private func schedulePostRevealAudit() {
        let delay = Self.postRevealAuditDelay
        taskManager.run(TaskKey.postRevealAudit) { [weak self, watchdogSleep] in
            await watchdogSleep(UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled,
                  let self,
                  case .ready = self.initialRevealState,
                  self.isVisible,
                  self.isTrackedContentParkedPastEnd else {
                return
            }
            let message = "ChatView still parked past content end \(delay)s after reveal; corrections=\(self.consecutivePastContentEndCorrections) takeover=\(self.isUserScrollTakeoverActive) fingerDown=\(self.isTrackedUserScrollInteractionActive) scrollPhaseUserDriven=\(self.isTrackedScrollPhaseUserDriven) shiftHold=\(self.isHoldingForCompensatedShift); \(self.trackedGeometryDescription)"
            if self.canCorrectPastContentEnd && !self.isHoldingForCompensatedShift {
                Log.warning(LogMessage(unredacted: message), category: .ui)
            } else {
                Log.info(message, category: .ui)
            }
        }
    }

    private func requestLatestWindowIfNeeded(knownTotalCount: Int?) {
        taskManager.run(TaskKey.latestWindow) { [loadLatestWindowIfNeeded] in
            await loadLatestWindowIfNeeded(knownTotalCount)
        }
    }

    /// Every scroll scheduled here runs under the one key `TaskKey.bottomAnchor` (an
    /// arrival's, a send's, the keyboard's, the field's, and the one for a sent reply's echo
    /// published in its bubble), so one scheduled while another waits takes its place, and
    /// the one replaced is cancelled with nothing of it carried over.
    /// `handleSentReplyEchoContentPublished` alone takes over what the scroll it replaces
    /// owed, from the record kept here.
    ///
    /// - Parameter recordSlide: what this scroll's slide records as it is made, for the slide
    ///   of a scroll that takes its place (`WaitingBottomScroll.recordSlide`). It is not
    ///   called from here: the caller's `scrollAction` records its own slide. A new caller
    ///   whose slide does something besides scrolling hands it on here as well.
    private func scrollToBottom(
        messageCount: Int,
        delay: TimeInterval,
        includeStabilizationStep: Bool = false,
        knownTotalCount: Int? = nil,
        reloadLatestWindow: Bool = true,
        isCurrent: @escaping @MainActor () -> Bool = { true },
        recordSlide: (@MainActor () -> Void)? = nil,
        scrollAction: @escaping BottomAnchorAction
    ) {
        guard messageCount > 0 else { return }

        var steps = [
            BottomAnchorStep(
                delay: delay,
                animated: true,
                logMessage: "ChatView animated scroll -> bottom anchor"
            )
        ]

        if includeStabilizationStep {
            steps.append(
                BottomAnchorStep(
                    delay: max(UIConfig.initialScrollDelay, UIConfig.scrollAnimationDuration),
                    animated: false,
                    logMessage: "ChatView stabilization scroll after content change -> bottom anchor"
                )
            )
        }

        let windowLoad = WindowLoadMark()
        scheduleBottomAnchor(
            taskKey: TaskKey.bottomAnchor,
            knownTotalCount: knownTotalCount,
            reloadLatestWindow: reloadLatestWindow,
            windowLoad: windowLoad,
            steps: steps,
            isCurrent: isCurrent,
            scrollAction: scrollAction
        )
        // The task cannot have started: it runs on the main actor, which this call holds.
        if let task = taskManager.task(for: TaskKey.bottomAnchor) {
            lastScheduledBottomScroll = WaitingBottomScroll(
                task: task,
                reloadsLatestWindow: reloadLatestWindow,
                knownTotalCount: knownTotalCount,
                isCurrent: isCurrent,
                windowLoad: windowLoad,
                recordSlide: recordSlide
            )
        }
    }

    /// - Parameter windowLoad: marked while this scroll is inside a load of the latest
    ///   window, for a scroll that takes its place then (`WaitingBottomScroll`).
    private func scheduleBottomAnchor(
        taskKey: String,
        knownTotalCount: Int? = nil,
        reloadLatestWindow: Bool = true,
        windowLoad: WindowLoadMark,
        steps: [BottomAnchorStep],
        isCurrent: @escaping @MainActor () -> Bool = { true },
        scrollAction: @escaping BottomAnchorAction
    ) {
        taskManager.run(taskKey) { [loadLatestWindowIfNeeded, sleep] in
            guard !Task.isCancelled, isCurrent() else { return }
            if reloadLatestWindow {
                windowLoad.isInFlight = true
                await loadLatestWindowIfNeeded(knownTotalCount)
                windowLoad.isInFlight = false
            }
            guard !Task.isCancelled, isCurrent() else { return }

            for step in steps {
                if step.delay > 0 {
                    await sleep(UInt64(step.delay * 1_000_000_000))
                }
                guard !Task.isCancelled, isCurrent() else { return }
                if reloadLatestWindow {
                    windowLoad.isInFlight = true
                    await loadLatestWindowIfNeeded(knownTotalCount)
                    windowLoad.isInFlight = false
                    guard !Task.isCancelled, isCurrent() else { return }
                }
                await Task.yield()
                guard !Task.isCancelled, isCurrent() else { return }

                scrollAction(step)
            }
        }
    }
}
