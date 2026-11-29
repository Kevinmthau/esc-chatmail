import Foundation

/// Runs `BackgroundMemoryTrim` each time the app enters the background (architecture review
/// 2026-11, caching-memory#5). iOS only, by its event source: on the Mac `AppBackgroundEventSource`
/// delivers nothing, because a Mac app in the background is still on screen and its session and
/// open chat keep running. Started once, from `App.init`, outside the unit-test host.
///
/// The steps run one after another, and each one waits for the step before it. A step is skipped
/// once the app has started back to the foreground (or entered the background again, which starts
/// a trim of its own): the system can suspend the process part-way, and a trim left to finish at
/// the next resume would empty the caches the returning screens are filling.
///
/// The skip is checked between steps, not inside one. The attachment step's
/// `clearCache(level: .aggressive)` awaits three caches in turn, and `AttachmentCacheActor` takes
/// other calls during those awaits, so a preview a returning screen stores after the foreground
/// has arrived can still be cleared by that step: the cost is one more decode of that preview,
/// accepted. And no background time is asked of iOS around the trim (no
/// `beginBackgroundTask`): it is milliseconds of work inside the seconds iOS gives after
/// `didEnterBackground`, and where the system suspends a trim before it ends, the steps it had
/// not begun are skipped at the resume by design.
@MainActor
final class BackgroundMemoryTrimmer {
    static let shared = BackgroundMemoryTrimmer()

    private let eventSource: AppBackgroundEventSource
    private let steps: [@Sendable () async -> Void]
    /// Advanced at each entry into the background and each return to the foreground. A trim runs
    /// its next step only while it is still the one its entry made.
    private var lifecycleEpoch: UInt64 = 0
    /// The latest trim's task, which tests await.
    private(set) var latestTrim: Task<Void, Never>?

    init(
        eventSource: AppBackgroundEventSource = AppBackgroundEventSource(),
        steps: [@Sendable () async -> Void] = BackgroundMemoryTrim.shared.steps
    ) {
        self.eventSource = eventSource
        self.steps = steps
    }

    func start() {
        eventSource.start(
            onBackground: { [weak self] in
                self?.trimForBackground()
            },
            onForeground: { [weak self] in
                self?.appWillEnterForeground()
            }
        )
    }

    func trimForBackground() {
        lifecycleEpoch &+= 1
        let epoch = lifecycleEpoch
        let steps = steps
        latestTrim = Task { @MainActor in
            for step in steps {
                guard self.lifecycleEpoch == epoch else { return }
                await step()
            }
        }
    }

    func appWillEnterForeground() {
        lifecycleEpoch &+= 1
    }
}
