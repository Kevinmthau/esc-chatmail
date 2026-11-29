import Foundation

/// How one firing of a deferrable maintenance activity ended.
enum DeferrableActivityOutcome: Equatable {
    /// The handler ran to its end. Its own answer is `success`.
    case finished(success: Bool)
    /// The system asked for the activity back while it ran: the handler was cancelled, has
    /// returned, and did not finish its work. Report `.deferred`, keep the due date, and let
    /// the system start it again.
    case deferred
}

/// Runs one firing of a deferrable maintenance activity (architecture review 2026-11,
/// mac-platform#4): starts its handler in a task of its own, asks `shouldDefer` every
/// `pollInterval` while the handler runs, cancels it the first time the answer is yes, and
/// answers only after the handler has returned, so the caller completes the activity once.
/// Until 2026-11-29 the Mac's `BackgroundActivityTaskRegistry` asked `shouldDefer` once,
/// before the handler started, and a daily cleanup the system wanted back ran to its end.
///
/// A handler that finishes its work although a deferral was asked for (it answers `true`)
/// is `.finished`: its work is done, and running it again would only repeat it. A
/// maintenance handler that is cancelled returns `false` between its steps.
///
/// Platform-neutral, so the default test plan runs it on iOS and CI; only the Mac's
/// registry uses it, with `NSBackgroundActivityScheduler.shouldDefer`.
struct DeferrableActivityRunner: Sendable {
    /// How often a running handler is checked. Unmeasured: the daily cleanup and
    /// analyze run for seconds to minutes.
    static let defaultPollInterval: Duration = .seconds(10)

    var pollInterval: Duration = Self.defaultPollInterval
    /// The wait between two checks; tests pass a short one.
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    /// On the main actor, as the registry is: the handler, the checks and the answer.
    @MainActor
    func run(
        handler: @escaping () async -> Bool,
        shouldDefer: @escaping @MainActor () -> Bool
    ) async -> DeferrableActivityOutcome {
        let state = DeferralState()
        let work = Task { @MainActor in
            await handler()
        }
        let pollInterval = self.pollInterval
        let sleep = self.sleep
        let watcher = Task { @MainActor in
            while !Task.isCancelled {
                do {
                    try await sleep(pollInterval)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                if shouldDefer() {
                    state.requestDeferral()
                    work.cancel()
                    return
                }
            }
        }
        let success = await work.value
        watcher.cancel()
        await watcher.value
        return state.wasDeferralRequested && !success ? .deferred : .finished(success: success)
    }
}

/// Whether the watcher asked for a deferral. Written and read on the main actor only.
@MainActor
private final class DeferralState {
    private(set) var wasDeferralRequested = false

    func requestDeferral() {
        wasDeferralRequested = true
    }
}
