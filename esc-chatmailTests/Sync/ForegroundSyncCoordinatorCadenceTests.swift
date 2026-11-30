import XCTest
@testable import esc_chatmail

/// The foreground loop's adaptive interval (`SyncCadencePolicy` in `ForegroundSyncCoordinator`;
/// architecture review 2026-11, background-energy#4 step 2). The tick is called by hand on a
/// clock of the test's own. The base interval is the loop's period, an hour here so that the loop
/// never ticks by itself, except in the one test that runs it; the app's is a minute.
@MainActor
final class ForegroundSyncCoordinatorCadenceTests: XCTestCase {
    private let base = Duration.seconds(3_600)
    private var syncEngine: MockForegroundSyncEngine!
    private var clock: ManualMonotonicClock!
    private var conditions: SyncCadencePolicy.Conditions!
    private var coordinator: ForegroundSyncCoordinator!

    override func setUp() async throws {
        try await super.setUp()
        syncEngine = MockForegroundSyncEngine()
        clock = ManualMonotonicClock()
        conditions = .unconstrainedInFront
        conditions.isInFront = false
    }

    override func tearDown() async throws {
        coordinator?.stop(reason: "testCleanup")
        coordinator = nil
        conditions = nil
        clock = nil
        syncEngine = nil
        try await super.tearDown()
    }

    /// Not in front, each quiet run doubles the wait: a tick before it asks nothing, and the tick
    /// that reaches it asks.
    ///
    /// Revert-check: `self.triggerSync(reason: "foregroundPeriodic")` in place of
    /// `periodicTickElapsed`'s `guard isDue` fails this, and so does dropping the
    /// `quietRunStreak + 1` of `noteCompletedRun`.
    func testTick_notInFront_waitsTheDoubledIntervalAfterQuietRuns() async {
        let coordinator = makeCoordinator()
        await startWithFirstRun(coordinator)

        syncEngine.completeRequest(at: 0, hasDurableContinuation: false, foundNothing: true)
        XCTAssertEqual(coordinator.quietRunStreak, 1)
        await tick(coordinator, after: base)
        XCTAssertEqual(syncEngine.triggerIncrementalSyncIfPossibleCalls, 1, "Two ticks after one quiet run")
        await tick(coordinator, after: base)
        await waitForCalls(2)

        syncEngine.completeRequest(at: 1, hasDurableContinuation: false, foundNothing: true)
        await tick(coordinator, after: base * 3)
        XCTAssertEqual(syncEngine.triggerIncrementalSyncIfPossibleCalls, 2, "Four ticks after two")
        await tick(coordinator, after: base)
        await waitForCalls(3)
    }

    /// A run that found anything brings the loop back to the base interval.
    ///
    /// Revert-check: dropping `quietRunStreak = 0` from `noteCompletedRun`'s else branch fails
    /// this.
    func testRunThatFoundSomething_bringsTheIntervalBack() async {
        let coordinator = makeCoordinator()
        await startWithFirstRun(coordinator)
        syncEngine.completeRequest(at: 0, hasDurableContinuation: false, foundNothing: true)

        syncEngine.completeRequest(at: 0, hasDurableContinuation: false, foundNothing: false)
        XCTAssertEqual(coordinator.quietRunStreak, 0)
        await tick(coordinator, after: base)

        await waitForCalls(2)
    }

    /// A forced request (here a sent reply's sync) brings the loop back to the base interval.
    ///
    /// HONEST SCOPE: this pins the window before the forced run's own completion. That run, if
    /// quiet and not in front, counts once more when it completes, so the next periodic sync
    /// after it comes two intervals later, not one.
    ///
    /// Revert-check: dropping `if force { quietRunStreak = 0 }` in `requestSyncIfNeeded` fails
    /// this.
    func testForcedRequest_bringsTheIntervalBack() async throws {
        let coordinator = makeCoordinator()
        await startWithFirstRun(coordinator)
        syncEngine.completeRequest(at: 0, hasDurableContinuation: false, foundNothing: true)
        XCTAssertEqual(coordinator.quietRunStreak, 1)

        try await coordinator.performIncrementalSync()
        XCTAssertEqual(syncEngine.triggerIncrementalSyncIfPossibleCalls, 2)
        XCTAssertEqual(coordinator.quietRunStreak, 0)
        await tick(coordinator, after: base)

        await waitForCalls(3)
    }

    /// A stop and a start each bring it back: the next session, the next account's included,
    /// starts at the base interval, and so does a return to the front, which starts the session
    /// again.
    ///
    /// Revert-check: dropping `quietRunStreak = 0` from `stop(reason:)` fails the first half,
    /// and from `start(reason:triggerImmediateSync:)` the second.
    func testStopAndStart_bringTheIntervalBack() async {
        let coordinator = makeCoordinator()
        await startWithFirstRun(coordinator)
        syncEngine.completeRequest(at: 0, hasDurableContinuation: false, foundNothing: true)

        coordinator.stop(reason: "accountTransition")
        XCTAssertEqual(coordinator.quietRunStreak, 0)

        XCTAssertTrue(coordinator.start(reason: "authBecameAuthenticated", triggerImmediateSync: false))
        syncEngine.completeRequest(at: 0, hasDurableContinuation: false, foundNothing: true)
        // The last line counted nothing: that run was asked for before the stop.
        coordinator.triggerSync(reason: "networkPathBecameUsable")
        await waitForCalls(2)
        syncEngine.completeRequest(at: 1, hasDurableContinuation: false, foundNothing: true)
        XCTAssertEqual(coordinator.quietRunStreak, 1)

        XCTAssertFalse(coordinator.start(reason: "applicationDidBecomeActive", triggerImmediateSync: false))
        XCTAssertEqual(coordinator.quietRunStreak, 0)
    }

    /// A run asked for before the session last stopped counts for nothing in the session after.
    ///
    /// Revert-check: dropping `guard sessionStopCount == stopsWhenRequested` from
    /// `noteCompletedRun` fails this.
    func testRunAskedForBeforeAStop_countsForNothingAfterIt() async {
        let coordinator = makeCoordinator()
        await startWithFirstRun(coordinator)
        coordinator.stop(reason: "sceneBackground")
        XCTAssertTrue(coordinator.start(reason: "sceneActive", triggerImmediateSync: false))

        syncEngine.completeRequest(at: 0, hasDurableContinuation: false, foundNothing: true)

        XCTAssertEqual(coordinator.quietRunStreak, 0)
    }

    /// In front, every tick asks, whatever the streak and however recent the last run: the
    /// cadence the app had, with the minimum gap (here none) deciding. The streak here was
    /// earned out of front.
    func testTick_inFront_asksAtEveryTick() async {
        let coordinator = makeCoordinator()
        await startWithFirstRun(coordinator)
        for _ in 0..<4 {
            syncEngine.completeRequest(at: 0, hasDurableContinuation: false, foundNothing: true)
        }
        XCTAssertEqual(coordinator.quietRunStreak, SyncCadencePolicy.maximumCountedQuietRuns)
        conditions.isInFront = true

        await tick(coordinator, after: .seconds(1))

        await waitForCalls(2)
    }

    /// Quiet runs in front are not counted, so the first periodic sync after the app leaves the
    /// front comes one interval after the last, the start of the ramp Kevin chose, not at its cap.
    ///
    /// Revert-check: counting a quiet run whatever `cadenceConditions().isInFront` says in
    /// `noteCompletedRun` fails this.
    func testQuietRunsInFront_areNotCounted_soLeavingTheFrontStartsTheRamp() async {
        conditions.isInFront = true
        let coordinator = makeCoordinator()
        await startWithFirstRun(coordinator)
        for _ in 0..<4 {
            syncEngine.completeRequest(at: 0, hasDurableContinuation: false, foundNothing: true)
        }
        XCTAssertEqual(coordinator.quietRunStreak, 0)
        syncEngine.completeRequest(at: 0, hasDurableContinuation: false, foundNothing: false)
        XCTAssertEqual(coordinator.quietRunStreak, 0, "A run that found something still resets it")

        conditions.isInFront = false
        await tick(coordinator, after: base)

        await waitForCalls(2)
    }

    /// In front but constrained (here Low Data Mode), every other tick.
    func testTick_inFrontButConstrained_asksAtEveryOtherTick() async {
        conditions.isInFront = true
        conditions.isLowDataMode = true
        let coordinator = makeCoordinator()
        await startWithFirstRun(coordinator)

        await tick(coordinator, after: base)
        XCTAssertEqual(syncEngine.triggerIncrementalSyncIfPossibleCalls, 1)
        await tick(coordinator, after: base)

        await waitForCalls(2)
    }

    /// The conditions are read at each tick: coming to the front shortens a long wait at the next
    /// tick, with nothing observed.
    func testTick_readsTheConditionsEachTime() async {
        let coordinator = makeCoordinator()
        await startWithFirstRun(coordinator)
        for _ in 0..<4 {
            syncEngine.completeRequest(at: 0, hasDurableContinuation: false, foundNothing: true)
        }

        await tick(coordinator, after: base * 2)
        XCTAssertEqual(syncEngine.triggerIncrementalSyncIfPossibleCalls, 1, "Five ticks not in front")
        conditions.isInFront = true
        await tick(coordinator, after: .zero)

        await waitForCalls(2)
    }

    /// The real loop asks the policy at each tick and never stops: with the clock held still
    /// after a quiet run, its ticks ask nothing, and once the app is in front the next tick asks.
    ///
    /// Revert-check: the loop calling `self.triggerSync(reason: "foregroundPeriodic")` in place
    /// of `self.periodicTickElapsed()` in `startPeriodicLoopIfNeeded` fails this.
    func testLoop_asksThePolicyAtEachTick() async throws {
        let coordinator = makeCoordinator(periodicInterval: 0.05)
        await startWithFirstRun(coordinator)
        syncEngine.completeRequest(at: 0, hasDurableContinuation: false, foundNothing: true)

        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(syncEngine.triggerIncrementalSyncIfPossibleCalls, 1, "Eight ticks, none due")
        conditions.isInFront = true

        await waitForCalls(2)
    }

    // MARK: - Helpers

    private func makeCoordinator(periodicInterval: TimeInterval = 3_600) -> ForegroundSyncCoordinator {
        let coordinator = ForegroundSyncCoordinator(
            syncEngine: syncEngine,
            authSession: SignedInSession(),
            networkPath: NetworkMonitorService(manualStatus: nil),
            periodicInterval: periodicInterval,
            minimumSyncGap: 0,
            monotonicNow: { [clock] in clock!.now },
            cadenceConditions: { [unowned self] in self.conditions }
        )
        self.coordinator = coordinator
        return coordinator
    }

    /// Starts the session, whose first sync is the run every test measures from.
    private func startWithFirstRun(_ coordinator: ForegroundSyncCoordinator) async {
        XCTAssertTrue(coordinator.start(reason: "test", triggerImmediateSync: true))
        await waitForCalls(1)
    }

    /// Moves the clock on and ticks once, then gives a request the tick may have made time to
    /// reach the engine.
    private func tick(_ coordinator: ForegroundSyncCoordinator, after elapsed: Duration) async {
        clock.advance(by: elapsed)
        coordinator.periodicTickElapsed()
        try? await Task.sleep(nanoseconds: 50_000_000)
    }

    private func waitForCalls(
        _ count: Int,
        timeout: TimeInterval = 2,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while syncEngine.triggerIncrementalSyncIfPossibleCalls < count {
            guard Date() < deadline else {
                XCTFail(
                    "Expected \(count) sync requests, saw \(syncEngine.triggerIncrementalSyncIfPossibleCalls)",
                    file: file,
                    line: line
                )
                return
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(syncEngine.triggerIncrementalSyncIfPossibleCalls, count, file: file, line: line)
    }
}

/// A session that can always reach the mailbox.
@MainActor
private final class SignedInSession: ForegroundSyncAuthenticationProviding {
    var canAccessMailbox: Bool { true }
}

/// A monotonic clock the test moves by hand.
@MainActor
private final class ManualMonotonicClock {
    private(set) var now = ContinuousClock.now

    func advance(by duration: Duration) {
        now += duration
    }
}
