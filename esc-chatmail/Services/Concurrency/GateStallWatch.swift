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
    /// A line made before the threshold, at a level below the report's, for a wait that is
    /// routine at that length but worth a note (`parkedRun`). Nil for the others.
    let earlyNote: EarlyNote?

    /// A note's threshold, which is below the report's, and where it goes.
    struct EarlyNote: Sendable {
        let threshold: TimeInterval
        let report: @Sendable (String) -> Void
    }

    init(
        threshold: TimeInterval,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void,
        now: @escaping @Sendable () -> ContinuousClock.Instant,
        report: @escaping @Sendable (String) -> Void,
        earlyNote: EarlyNote? = nil
    ) {
        self.threshold = threshold
        self.sleep = sleep
        self.now = now
        self.report = report
        self.earlyNote = earlyNote
    }

    static let standard = GateStallWatch(
        threshold: 5,
        sleep: { seconds in try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) },
        now: { ContinuousClock.now },
        report: { message in Log.warning(LogMessage(unredacted: message), category: .performance) }
    )

    /// For a call parked for the exclusive run boundary (`SyncRunCoordinator`): a line at info
    /// after a minute, a warning after five. Waits of seconds there are routine, and of minutes
    /// too behind a long sync (`ForegroundSyncCoordinator`'s user-initiated sync waits out the
    /// run it started: a catch-up after days away, a rate-limited ladder, a recovery, a slow
    /// link), which the run's own over-budget warning names (`SyncRunDurationPolicy`). Five
    /// minutes is past every budget but processing's.
    static let parkedRun = GateStallWatch(
        threshold: 300,
        sleep: standard.sleep,
        now: standard.now,
        report: standard.report,
        earlyNote: EarlyNote(threshold: 60, report: { message in Log.info(message, category: .performance) })
    )

    /// Watches one wait. `describe` is asked once the threshold has passed, and answers the
    /// report, or nil where the wait has ended meanwhile. Cancel the returned task when the
    /// wait ends; it only ever reports.
    func watch(_ describe: @escaping @Sendable () async -> String?) -> Task<Void, Never> {
        let sleep = self.sleep
        let threshold = self.threshold
        let report = self.report
        let earlyNote = self.earlyNote
        return Task.detached(priority: .utility) {
            var waited: TimeInterval = 0
            if let earlyNote, earlyNote.threshold < threshold {
                do {
                    try await sleep(earlyNote.threshold)
                } catch {
                    return
                }
                guard !Task.isCancelled, let message = await describe() else { return }
                guard !Task.isCancelled else { return }
                earlyNote.report(message)
                waited = earlyNote.threshold
            }
            do {
                try await sleep(threshold - waited)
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
