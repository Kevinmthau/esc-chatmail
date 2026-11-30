import Foundation

/// A log-only watch on a wait at one of the app's hand-rolled gates (architecture review
/// 2026-11, concurrency-model#2, step 3): the conversation turns and the cleanup-sensitive gate
/// (`ConversationRollupMutationSerializer`), account teardown's drain of the run boundary
/// (`SyncRunCoordinator.beginQuiescence`) and the auth-transition gate (`AuthSession`).
///
/// Each is a queue of continuations whose ordering rules live in comments, with no deadline:
/// a future change that takes two of them in the wrong order, or leaks a lease or a turn, waits
/// for good, and nothing said who held what. A wait that has lasted `threshold` now logs one
/// warning naming the holder and the waiter.
///
/// It only reports. It never resumes, cancels or ends a wait, and nothing it does reaches the
/// gate: the gates' exclusion is what keeps a sign-out's destructive cleanup from running while
/// old-account work still writes, and a send's creation wholly before or after a cleanup's
/// snapshot, so a deadline that went ahead would break them. A report names call sites, run and
/// lease kinds and transition paths, which the app made, and durations: never a key, an
/// address or an identifier.
///
/// A report is what the gate's books said when it was made, nothing more: a holder whose work
/// has finished but whose task has not yet run again to release the gate (a background-priority
/// task the scheduler starves) is still named as holding it. That is a report's error only,
/// never the gate's order. Durations are measured on a monotonic clock, as the threshold is.
struct GateStallWatch: Sendable {
    /// How long a wait goes unreported.
    let threshold: TimeInterval
    /// Waits out the threshold. Injected so a test need not wait it out; it is cancelled when
    /// the wait ends first.
    let sleep: @Sendable (TimeInterval) async throws -> Void
    /// The monotonic time durations are measured on, as the threshold's sleep is.
    let now: @Sendable () -> ContinuousClock.Instant
    /// Where a report goes: one warning line in the app.
    let report: @Sendable (String) -> Void

    static let standard = GateStallWatch(
        threshold: 5,
        sleep: { seconds in try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) },
        now: { ContinuousClock.now },
        report: { message in Log.warning(message, category: .performance) }
    )

    /// `standard` with a minute's threshold, for a call parked for the exclusive run boundary
    /// (`SyncRunCoordinator`), where waits of several seconds are routine.
    static let parkedRun = GateStallWatch(
        threshold: 60,
        sleep: standard.sleep,
        now: standard.now,
        report: standard.report
    )

    /// Watches one wait. `describe` is asked once the threshold has passed, and answers the
    /// report, or nil where the wait has ended meanwhile. Cancel the returned task when the
    /// wait ends; it only ever reports.
    func watch(_ describe: @escaping @Sendable () async -> String?) -> Task<Void, Never> {
        let sleep = self.sleep
        let threshold = self.threshold
        let report = self.report
        return Task.detached(priority: .utility) {
            do {
                try await sleep(threshold)
            } catch {
                return
            }
            guard !Task.isCancelled, let message = await describe() else { return }
            // Asked again: a wait that ended while `describe` ran reports nothing stale.
            guard !Task.isCancelled else { return }
            report(message)
        }
    }

    /// Seconds since `instant`, rounded to a tenth, for a report.
    func secondsSince(_ instant: ContinuousClock.Instant) -> String {
        let elapsed = now() - instant
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        return String(format: "%.1f", max(0, seconds))
    }
}
