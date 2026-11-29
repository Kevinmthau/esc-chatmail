import XCTest
@testable import esc_chatmail

@MainActor
final class ForegroundSyncCoordinatorTests: XCTestCase {
    // Revert-check: fails if either `guard authSession.canAccessMailbox` reverts
    // to `isAuthenticated` — the one in start(reason:triggerImmediateSync:)
    // (start would return true) or the one in
    // requestSyncIfNeeded(reason:force:remainingImmediateFollowUps:), which the
    // three trigger calls below all funnel through. A session holding a revoked
    // token would keep issuing sync requests that can only fail.
    func testReauthenticationRequirementBlocksEveryForegroundSyncEntryPoint() async {
        let syncEngine = MockForegroundSyncEngine()
        let authSession = MockForegroundSyncAuthSession(isAuthenticated: true)
        authSession.requiresReauthentication = true
        let coordinator = ForegroundSyncCoordinator(
            syncEngine: syncEngine,
            authSession: authSession,
            periodicInterval: 3_600,
            minimumSyncGap: 0
        )
        defer { coordinator.stop(reason: "testCleanup") }

        XCTAssertFalse(
            coordinator.start(reason: "reauthenticationRequired", triggerImmediateSync: true)
        )
        coordinator.triggerSync(reason: "racingImmediateRequest", force: true)
        await coordinator.performUserInitiatedSync(reason: "pullToRefresh")
        try? await coordinator.performIncrementalSync()
        await Task.yield()

        XCTAssertEqual(syncEngine.triggerIncrementalSyncIfPossibleCalls, 0)
    }

    // Revert-check (combined): fails only when BOTH canAccessMailbox guards —
    // scheduleImmediateFollowUp's (reached FIRST on the completion path) and
    // requestSyncIfNeeded's — revert to `isAuthenticated`; each alone is
    // masked by the other, because whichever survives still kills the
    // continuation before dead credentials re-trigger a sync.
    // HONEST SCOPE: no single-hunk revert fails this test; it pins the pair.
    func testReauthenticationRequirementSuppressesActiveSessionContinuation() async {
        let syncEngine = MockForegroundSyncEngine()
        let authSession = MockForegroundSyncAuthSession(isAuthenticated: true)
        let coordinator = ForegroundSyncCoordinator(
            syncEngine: syncEngine,
            authSession: authSession,
            periodicInterval: 3_600,
            minimumSyncGap: 0
        )
        defer { coordinator.stop(reason: "testCleanup") }

        let initialSyncStarted = expectation(description: "initial sync")
        syncEngine.onTriggerIncrementalSyncIfPossible = {
            initialSyncStarted.fulfill()
            return .started
        }
        XCTAssertTrue(coordinator.start(reason: "active", triggerImmediateSync: true))
        await fulfillment(of: [initialSyncStarted], timeout: 1.0)

        authSession.requiresReauthentication = true
        syncEngine.completeRequest(at: 0, hasDurableContinuation: true)
        try? await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(syncEngine.triggerIncrementalSyncIfPossibleCalls, 1)
    }

    func testStart_triggerImmediateSync_runsOnFreshStart() async {
        let syncEngine = MockForegroundSyncEngine()
        let authSession = MockForegroundSyncAuthSession(isAuthenticated: true)
        let coordinator = ForegroundSyncCoordinator(
            syncEngine: syncEngine,
            authSession: authSession,
            periodicInterval: 3_600,
            minimumSyncGap: 90
        )

        defer { coordinator.stop(reason: "testCleanup") }

        let syncExpectation = expectation(description: "initial sync")
        syncEngine.onTriggerIncrementalSyncIfPossible = {
            syncExpectation.fulfill()
            return .started
        }

        coordinator.start(reason: "appInitialized", triggerImmediateSync: true)

        await fulfillment(of: [syncExpectation], timeout: 1.0)
        XCTAssertEqual(syncEngine.triggerIncrementalSyncIfPossibleCalls, 1)
    }

    func testStart_triggerImmediateSyncDefersUntilAccountTransitionBoundaryReopens() async {
        let syncEngine = MockForegroundSyncEngine()
        let authSession = MockForegroundSyncAuthSession(isAuthenticated: true)
        let coordinator = ForegroundSyncCoordinator(
            syncEngine: syncEngine,
            authSession: authSession,
            periodicInterval: 3_600,
            minimumSyncGap: 90
        )
        defer { coordinator.stop(reason: "testCleanup") }

        let boundaryWaitStarted = expectation(description: "waiting for account transition")
        let deferredSyncStarted = expectation(description: "deferred sync started")
        let boundary = AsyncGate()
        syncEngine.requestResults = [.alreadyInProgress, .started]
        syncEngine.onWaitForCurrentSyncToComplete = {
            boundaryWaitStarted.fulfill()
            await boundary.wait()
        }
        syncEngine.onTriggerIncrementalSyncIfPossible = {
            let result = syncEngine.requestResults.removeFirst()
            if result == .started {
                deferredSyncStarted.fulfill()
            }
            return result
        }

        coordinator.start(reason: "authBecameAuthenticated", triggerImmediateSync: true)

        await fulfillment(of: [boundaryWaitStarted], timeout: 1.0)
        XCTAssertEqual(syncEngine.triggerIncrementalSyncIfPossibleCalls, 1)

        await boundary.open()
        await fulfillment(of: [deferredSyncStarted], timeout: 1.0)
        XCTAssertEqual(syncEngine.triggerIncrementalSyncIfPossibleCalls, 2)
    }

    func testCompletedHistorySliceNeedingFollowUpStartsImmediateContinuation() async {
        let syncEngine = MockForegroundSyncEngine()
        let authSession = MockForegroundSyncAuthSession(isAuthenticated: true)
        let coordinator = ForegroundSyncCoordinator(
            syncEngine: syncEngine,
            authSession: authSession,
            periodicInterval: 3_600,
            minimumSyncGap: 3_600,
            maxImmediateFollowUpRuns: 2
        )
        defer { coordinator.stop(reason: "testCleanup") }

        let firstSliceStarted = expectation(description: "first history slice")
        let continuationStarted = expectation(description: "history continuation")
        syncEngine.onTriggerIncrementalSyncIfPossible = {
            if syncEngine.triggerIncrementalSyncIfPossibleCalls == 1 {
                firstSliceStarted.fulfill()
            } else if syncEngine.triggerIncrementalSyncIfPossibleCalls == 2 {
                continuationStarted.fulfill()
            }
            return .started
        }

        coordinator.start(reason: "appInitialized", triggerImmediateSync: true)
        await fulfillment(of: [firstSliceStarted], timeout: 1.0)
        XCTAssertEqual(syncEngine.triggerIncrementalSyncIfPossibleCalls, 1)

        syncEngine.completeRequest(at: 0, hasDurableContinuation: true)

        await fulfillment(of: [continuationStarted], timeout: 1.0)
        XCTAssertEqual(
            syncEngine.triggerIncrementalSyncIfPossibleCalls,
            2,
            "The durable next-page checkpoint should be consumed without waiting for the periodic timer"
        )

        syncEngine.completeRequest(at: 1, hasDurableContinuation: false)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(syncEngine.triggerIncrementalSyncIfPossibleCalls, 2)
    }

    // Revert-check: the Bool `ForegroundSyncCoordinator.scheduleImmediateFollowUp`
    // returns, which the completion hands back to the engine. The engine
    // leaves the 6-hour store maintenance to the last run of a chain
    // (`SyncEngine.triggerIncrementalSyncIfPossible`): answer true where no
    // continuation was queued (the limit, here) and the last run of a long
    // chain of history slices never runs the maintenance; answer false
    // where one was and the maintenance takes the exclusive run ahead of the
    // continuation, which then waits for every store-wide pass.
    func testCompletion_answersWhetherAContinuationWasQueued() async {
        let syncEngine = MockForegroundSyncEngine()
        let authSession = MockForegroundSyncAuthSession(isAuthenticated: true)
        let coordinator = ForegroundSyncCoordinator(
            syncEngine: syncEngine,
            authSession: authSession,
            periodicInterval: 3_600,
            minimumSyncGap: 3_600,
            maxImmediateFollowUpRuns: 1
        )
        defer { coordinator.stop(reason: "testCleanup") }

        let firstSliceStarted = expectation(description: "first history slice")
        let continuationStarted = expectation(description: "history continuation")
        syncEngine.onTriggerIncrementalSyncIfPossible = {
            switch syncEngine.triggerIncrementalSyncIfPossibleCalls {
            case 1: firstSliceStarted.fulfill()
            case 2: continuationStarted.fulfill()
            default: break
            }
            return .started
        }
        coordinator.start(reason: "appInitialized", triggerImmediateSync: true)
        await fulfillment(of: [firstSliceStarted], timeout: 1.0)

        XCTAssertTrue(
            syncEngine.completeRequest(at: 0, hasDurableContinuation: true),
            "A continuation was queued: the run boundary is left to it"
        )
        await fulfillment(of: [continuationStarted], timeout: 1.0)

        XCTAssertFalse(
            syncEngine.completeRequest(at: 1, hasDurableContinuation: true),
            "The limit is reached and nothing was queued: this run is the last of its chain"
        )
        XCTAssertFalse(
            syncEngine.completeRequest(at: 1, hasDurableContinuation: false),
            "A run that needs no follow-up queues none"
        )
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(syncEngine.triggerIncrementalSyncIfPossibleCalls, 2)
    }

    func testImmediateHistoryContinuationStopsAfterDefaultThreeFollowUps() async {
        let syncEngine = MockForegroundSyncEngine()
        let authSession = MockForegroundSyncAuthSession(isAuthenticated: true)
        let coordinator = ForegroundSyncCoordinator(
            syncEngine: syncEngine,
            authSession: authSession,
            periodicInterval: 3_600,
            minimumSyncGap: 3_600
        )
        defer { coordinator.stop(reason: "testCleanup") }

        let firstSliceStarted = expectation(description: "first history slice")
        let secondSliceStarted = expectation(description: "second history slice")
        let thirdSliceStarted = expectation(description: "third history slice")
        let fourthSliceStarted = expectation(description: "fourth history slice")
        syncEngine.onTriggerIncrementalSyncIfPossible = {
            switch syncEngine.triggerIncrementalSyncIfPossibleCalls {
            case 1: firstSliceStarted.fulfill()
            case 2: secondSliceStarted.fulfill()
            case 3: thirdSliceStarted.fulfill()
            case 4: fourthSliceStarted.fulfill()
            default: break
            }
            return .started
        }

        coordinator.start(reason: "appInitialized", triggerImmediateSync: true)
        await fulfillment(of: [firstSliceStarted], timeout: 1.0)

        syncEngine.completeRequest(at: 0, hasDurableContinuation: true)
        await fulfillment(of: [secondSliceStarted], timeout: 1.0)

        syncEngine.completeRequest(at: 1, hasDurableContinuation: true)
        await fulfillment(of: [thirdSliceStarted], timeout: 1.0)

        syncEngine.completeRequest(at: 2, hasDurableContinuation: true)
        await fulfillment(of: [fourthSliceStarted], timeout: 1.0)

        syncEngine.completeRequest(at: 3, hasDurableContinuation: true)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(
            syncEngine.triggerIncrementalSyncIfPossibleCalls,
            4,
            "A chain of continuations must fall back to the periodic loop instead of spinning forever"
        )
    }

    func testPostSendSyncForcesRequestInsideMinimumGap() async {
        let syncEngine = MockForegroundSyncEngine()
        let authSession = MockForegroundSyncAuthSession(isAuthenticated: true)
        let coordinator = ForegroundSyncCoordinator(
            syncEngine: syncEngine,
            authSession: authSession,
            periodicInterval: 3_600,
            minimumSyncGap: 3_600
        )
        defer { coordinator.stop(reason: "testCleanup") }

        let initialSyncStarted = expectation(description: "initial sync")
        let postSendSyncStarted = expectation(description: "post-send sync")
        syncEngine.onTriggerIncrementalSyncIfPossible = {
            switch syncEngine.triggerIncrementalSyncIfPossibleCalls {
            case 1: initialSyncStarted.fulfill()
            case 2: postSendSyncStarted.fulfill()
            default: break
            }
            return .started
        }

        coordinator.start(reason: "appInitialized", triggerImmediateSync: true)
        await fulfillment(of: [initialSyncStarted], timeout: 1.0)

        try? await coordinator.performIncrementalSync()

        await fulfillment(of: [postSendSyncStarted], timeout: 1.0)
        XCTAssertEqual(syncEngine.triggerIncrementalSyncIfPossibleCalls, 2)
    }

    func testStart_triggerImmediateSyncWhileLoopRunning_isThrottled() async {
        let syncEngine = MockForegroundSyncEngine()
        let authSession = MockForegroundSyncAuthSession(isAuthenticated: true)
        let coordinator = ForegroundSyncCoordinator(
            syncEngine: syncEngine,
            authSession: authSession,
            periodicInterval: 3_600,
            minimumSyncGap: 90
        )

        defer { coordinator.stop(reason: "testCleanup") }

        let firstSyncExpectation = expectation(description: "first sync")
        syncEngine.onTriggerIncrementalSyncIfPossible = {
            firstSyncExpectation.fulfill()
            return .started
        }

        coordinator.start(reason: "appInitialized", triggerImmediateSync: true)
        await fulfillment(of: [firstSyncExpectation], timeout: 1.0)

        syncEngine.onTriggerIncrementalSyncIfPossible = nil
        coordinator.start(reason: "sceneActive", triggerImmediateSync: true)

        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(syncEngine.triggerIncrementalSyncIfPossibleCalls, 1)
    }

    /// The throttle measures on the monotonic clock alone, so a wall clock set back cannot hold
    /// every unforced request off for as long as it went back (architecture review 2026-11,
    /// gap-wall-clock-time#3; the Mac's session runs across activations, so its poll froze).
    ///
    /// Revert-check: reading the real clock (`Date()`, as before, or `ContinuousClock.now`) in
    /// place of the injected `monotonicNow` in
    /// `ForegroundSyncCoordinator.isThrottlingUnforcedRequests` fails this test: the injected
    /// clock passes the gap while the real one has not.
    func testThrottle_followsTheMonotonicClockAlone() async {
        let syncEngine = MockForegroundSyncEngine()
        let authSession = MockForegroundSyncAuthSession(isAuthenticated: true)
        var instant = ContinuousClock.now
        let coordinator = ForegroundSyncCoordinator(
            syncEngine: syncEngine,
            authSession: authSession,
            periodicInterval: 3_600,
            minimumSyncGap: 30,
            monotonicNow: { instant }
        )
        defer { coordinator.stop(reason: "testCleanup") }
        XCTAssertFalse(coordinator.isThrottlingUnforcedRequests, "Nothing started yet")

        try? await coordinator.performIncrementalSync()
        XCTAssertEqual(syncEngine.triggerIncrementalSyncIfPossibleCalls, 1)
        XCTAssertTrue(coordinator.isThrottlingUnforcedRequests)

        instant = instant.advanced(by: .seconds(29))
        XCTAssertTrue(coordinator.isThrottlingUnforcedRequests)

        instant = instant.advanced(by: .seconds(2))
        XCTAssertFalse(coordinator.isThrottlingUnforcedRequests, "31 s have passed on the monotonic clock")
    }

    func testStart_triggerImmediateSyncAfterStop_runsAgain() async {
        let syncEngine = MockForegroundSyncEngine()
        let authSession = MockForegroundSyncAuthSession(isAuthenticated: true)
        let coordinator = ForegroundSyncCoordinator(
            syncEngine: syncEngine,
            authSession: authSession,
            periodicInterval: 3_600,
            minimumSyncGap: 90
        )

        let firstSyncExpectation = expectation(description: "first sync")
        syncEngine.onTriggerIncrementalSyncIfPossible = {
            firstSyncExpectation.fulfill()
            return .started
        }

        coordinator.start(reason: "appInitialized", triggerImmediateSync: true)
        await fulfillment(of: [firstSyncExpectation], timeout: 1.0)

        coordinator.stop(reason: "sceneBackground")

        let secondSyncExpectation = expectation(description: "second sync")
        syncEngine.onTriggerIncrementalSyncIfPossible = {
            secondSyncExpectation.fulfill()
            return .started
        }

        coordinator.start(reason: "sceneActive", triggerImmediateSync: true)
        await fulfillment(of: [secondSyncExpectation], timeout: 1.0)
        XCTAssertEqual(syncEngine.triggerIncrementalSyncIfPossibleCalls, 2)

        coordinator.stop(reason: "testCleanup")
    }

    func testTriggerSyncAfterCurrent_waitsForRealSyncCompletionBoundaryBeforeRunningForcedSync() async {
        let syncEngine = MockForegroundSyncEngine()
        let authSession = MockForegroundSyncAuthSession(isAuthenticated: true)
        let coordinator = ForegroundSyncCoordinator(
            syncEngine: syncEngine,
            authSession: authSession,
            periodicInterval: 3_600,
            minimumSyncGap: 90
        )

        defer { coordinator.stop(reason: "testCleanup") }

        let deferredSyncStarted = expectation(description: "deferred sync started")
        let syncCanFinish = AsyncGate()

        syncEngine.onWaitForCurrentSyncToComplete = {
            await syncCanFinish.wait()
        }
        syncEngine.onTriggerIncrementalSyncIfPossible = {
            deferredSyncStarted.fulfill()
            return .started
        }

        coordinator.triggerSyncAfterCurrent(reason: "appInitializedPostPendingActions", force: true)

        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(syncEngine.waitForCurrentSyncToCompleteCalls, 1)
        XCTAssertEqual(syncEngine.triggerIncrementalSyncIfPossibleCalls, 0)

        await syncCanFinish.open()

        await fulfillment(of: [deferredSyncStarted], timeout: 1.0)
        XCTAssertEqual(syncEngine.triggerIncrementalSyncIfPossibleCalls, 1)
    }

    func testTriggerSyncAfterCurrent_retriesWhenAtomicStartStillReportsInProgress() async {
        let syncEngine = MockForegroundSyncEngine()
        let authSession = MockForegroundSyncAuthSession(isAuthenticated: true)
        let coordinator = ForegroundSyncCoordinator(
            syncEngine: syncEngine,
            authSession: authSession,
            periodicInterval: 3_600,
            minimumSyncGap: 90
        )

        defer { coordinator.stop(reason: "testCleanup") }

        let deferredSyncStarted = expectation(description: "deferred sync started")
        syncEngine.requestResults = [.alreadyInProgress, .started]
        syncEngine.onTriggerIncrementalSyncIfPossible = {
            let result = syncEngine.requestResults.removeFirst()
            if result == .started {
                deferredSyncStarted.fulfill()
            }
            return result
        }

        coordinator.triggerSyncAfterCurrent(reason: "appInitializedPostPendingActions", force: true)

        await fulfillment(of: [deferredSyncStarted], timeout: 1.0)
        XCTAssertEqual(syncEngine.waitForCurrentSyncToCompleteCalls, 2)
        XCTAssertEqual(syncEngine.triggerIncrementalSyncIfPossibleCalls, 2)
    }

    /// A request queued behind the current run that replaces a forced one keeps its force. A
    /// sent reply's sync (`performIncrementalSync`) queues forced behind a run; a plain request
    /// heard during that run (the periodic tick, the path's return) replaced it, and once the run
    /// had ended the minimum gap throttled the replacement to nothing, so the reply's echo waited
    /// for the next tick. A request queued after the forced one has run is plain again.
    ///
    /// Revert-check: `force || (deferredSyncTask != nil && deferredSyncForce)` in the private
    /// `triggerSyncAfterCurrent` replaced by `force` (the queued request is throttled and never
    /// asks the engine); and its `deferredSyncTask != nil` term dropped (the later plain request
    /// takes the force of one that has already run, and asks a third time).
    func testTriggerSyncAfterCurrent_aPlainRequestReplacingAForcedOne_staysForced() async {
        let syncEngine = MockForegroundSyncEngine()
        let authSession = MockForegroundSyncAuthSession(isAuthenticated: true)
        let instant = ContinuousClock.now
        let coordinator = ForegroundSyncCoordinator(
            syncEngine: syncEngine,
            authSession: authSession,
            periodicInterval: 3_600,
            minimumSyncGap: 30,
            monotonicNow: { instant }
        )
        defer { coordinator.stop(reason: "testCleanup") }
        // A sync started a moment ago, so a plain request is throttled from here on.
        try? await coordinator.performIncrementalSync()
        XCTAssertTrue(coordinator.isThrottlingUnforcedRequests)

        let runCanEnd = AsyncGate()
        syncEngine.onWaitForCurrentSyncToComplete = { await runCanEnd.wait() }
        let queuedRequestAsked = expectation(description: "the queued request asks the engine")
        // A later ask is counted below, not fulfilled again: an over-fulfilled expectation
        // raises and takes the test host down.
        queuedRequestAsked.assertForOverFulfill = false
        syncEngine.onTriggerIncrementalSyncIfPossible = {
            queuedRequestAsked.fulfill()
            return .started
        }

        coordinator.triggerSyncAfterCurrent(reason: "postSendAfterCurrent", force: true)
        coordinator.triggerSyncAfterCurrent(reason: "networkPathBecameUsableAfterCurrent", force: false)
        await runCanEnd.open()

        await fulfillment(of: [queuedRequestAsked], timeout: 1.0)
        XCTAssertEqual(syncEngine.triggerIncrementalSyncIfPossibleCalls, 2)

        // Once it has run, a plain request queued after it is plain, and throttled: it waits
        // for the boundary and then asks the engine nothing.
        coordinator.triggerSyncAfterCurrent(reason: "foregroundPeriodicAfterCurrent", force: false)
        let laterRequestWaited = await waitUntil { syncEngine.waitForCurrentSyncToCompleteCalls == 2 }
        XCTAssertTrue(laterRequestWaited)
        let laterRequestAsked = await waitUntil(timeout: 0.3) { syncEngine.triggerIncrementalSyncIfPossibleCalls > 2 }
        XCTAssertFalse(laterRequestAsked, "A plain request inside the gap starts nothing")
    }

    /// A plain request that replaces a queued continuation keeps the continuation's budget,
    /// not a fresh one: with its own, a chain that had spent its immediate continuations got
    /// a whole new set.
    ///
    /// Revert-check: `min(remainingImmediateFollowUps, deferredSyncRemainingFollowUps)` in the
    /// private `triggerSyncAfterCurrent` replaced by `remainingImmediateFollowUps` (the queued
    /// request's completion queues another continuation).
    func testTriggerSyncAfterCurrent_replacingAQueuedContinuation_keepsItsSpentBudget() async {
        let syncEngine = MockForegroundSyncEngine()
        let authSession = MockForegroundSyncAuthSession(isAuthenticated: true)
        let coordinator = ForegroundSyncCoordinator(
            syncEngine: syncEngine,
            authSession: authSession,
            periodicInterval: 3_600,
            minimumSyncGap: 0,
            maxImmediateFollowUpRuns: 1
        )
        defer { coordinator.stop(reason: "testCleanup") }
        let runCanEnd = AsyncGate()
        syncEngine.onWaitForCurrentSyncToComplete = { await runCanEnd.wait() }
        syncEngine.requestResults = [.started, .alreadyInProgress, .started]

        coordinator.start(reason: "sceneBecameActive", triggerImmediateSync: true)
        let firstRunStarted = await waitUntil { syncEngine.triggerIncrementalSyncIfPossibleCalls == 1 }
        XCTAssertTrue(firstRunStarted)
        // The run staged a continuation: the chain's one continuation is spent on it, and it
        // finds another run holding the boundary, so it queues behind it.
        XCTAssertTrue(syncEngine.completeRequest(at: 0, hasDurableContinuation: true))
        let continuationQueued = await waitUntil { syncEngine.waitForCurrentSyncToCompleteCalls == 1 }
        XCTAssertTrue(continuationQueued)

        coordinator.triggerSyncAfterCurrent(reason: "networkPathBecameUsableAfterCurrent", force: false)
        await runCanEnd.open()
        let queuedRequestAsked = await waitUntil { syncEngine.triggerIncrementalSyncIfPossibleCalls == 3 }
        XCTAssertTrue(queuedRequestAsked)

        XCTAssertFalse(
            syncEngine.completeRequest(at: 2, hasDurableContinuation: true),
            "The chain had spent its continuations; the replacement queues none"
        )
    }

    /// A trigger heard in the same turn the session stops starts nothing. The trigger is heard
    /// while the session runs, but `triggerSync` asks in a task of its own, which ran after
    /// `stop()` and asked the engine anyway: on iOS, a sync started after the scene went to the
    /// background.
    ///
    /// Revert-check: the `sessionStopCount == stopsWhenHeard` guard at the start of
    /// `triggerSync`'s task (the engine is asked once after the stop).
    func testTriggerSync_heardInTheTurnTheSessionStops_startsNothing() async {
        let syncEngine = MockForegroundSyncEngine()
        let authSession = MockForegroundSyncAuthSession(isAuthenticated: true)
        let coordinator = ForegroundSyncCoordinator(
            syncEngine: syncEngine,
            authSession: authSession,
            periodicInterval: 3_600,
            minimumSyncGap: 0
        )
        defer { coordinator.stop(reason: "testCleanup") }
        XCTAssertTrue(coordinator.start(reason: "sceneBecameActive", triggerImmediateSync: false))

        coordinator.triggerSync(reason: "foregroundPeriodic")
        coordinator.stop(reason: "sceneDidEnterBackground")

        let askedAfterTheStop = await waitUntil(timeout: 0.5) { syncEngine.triggerIncrementalSyncIfPossibleCalls > 0 }
        XCTAssertFalse(askedAfterTheStop, "No sync starts after the session stopped")

        // A session started again asks as before.
        XCTAssertTrue(coordinator.start(reason: "sceneBecameActive", triggerImmediateSync: true))
        let askedOnTheNewStart = await waitUntil { syncEngine.triggerIncrementalSyncIfPossibleCalls == 1 }
        XCTAssertTrue(askedOnTheNewStart)
    }

    /// A trigger whose session stops while the engine answers "already in progress" queues
    /// nothing behind the run: the queued request would start a sync after the stop.
    ///
    /// Revert-check: the `self.sessionStopCount == stopsWhenHeard` term before
    /// `triggerSyncAfterCurrent` in `triggerSync`'s task (a request is queued and waits for the
    /// boundary).
    func testTriggerSync_sessionStoppingWhileTheEngineAnswers_queuesNothing() async {
        let syncEngine = MockForegroundSyncEngine()
        let authSession = MockForegroundSyncAuthSession(isAuthenticated: true)
        let coordinator = ForegroundSyncCoordinator(
            syncEngine: syncEngine,
            authSession: authSession,
            periodicInterval: 3_600,
            minimumSyncGap: 0
        )
        defer { coordinator.stop(reason: "testCleanup") }
        XCTAssertTrue(coordinator.start(reason: "sceneBecameActive", triggerImmediateSync: false))
        let engineCanAnswer = AsyncGate()
        syncEngine.onTriggerIncrementalSyncIfPossible = {
            await engineCanAnswer.wait()
            return .alreadyInProgress
        }

        coordinator.triggerSync(reason: "foregroundPeriodic")
        let asked = await waitUntil { syncEngine.triggerIncrementalSyncIfPossibleCalls == 1 }
        XCTAssertTrue(asked)
        coordinator.stop(reason: "sceneDidEnterBackground")
        await engineCanAnswer.open()

        let queuedBehindTheRun = await waitUntil(timeout: 0.5) { syncEngine.waitForCurrentSyncToCompleteCalls > 0 }
        XCTAssertFalse(queuedBehindTheRun, "Nothing is queued behind the run after the stop")
        XCTAssertEqual(syncEngine.triggerIncrementalSyncIfPossibleCalls, 1)
    }

    /// A trigger heard while no session runs still asks, as before: the exhausted-messages
    /// banner's Retry is one, and the fix is only for a trigger a stop has overtaken.
    ///
    /// Revert-check: the guard comparing stop counts replaced by `guard self.periodicTask != nil`.
    func testTriggerSync_heardWhileNoSessionRuns_stillAsks() async {
        let syncEngine = MockForegroundSyncEngine()
        let authSession = MockForegroundSyncAuthSession(isAuthenticated: true)
        let coordinator = ForegroundSyncCoordinator(
            syncEngine: syncEngine,
            authSession: authSession,
            periodicInterval: 3_600,
            minimumSyncGap: 0
        )
        defer { coordinator.stop(reason: "testCleanup") }

        coordinator.triggerSync(reason: "exhaustedMessagesRetry", force: true)

        let asked = await waitUntil { syncEngine.triggerIncrementalSyncIfPossibleCalls == 1 }
        XCTAssertTrue(asked)
    }

    func testPerformUserInitiatedSync_waitsForStartedRefreshToComplete() async {
        let syncEngine = MockForegroundSyncEngine()
        let authSession = MockForegroundSyncAuthSession(isAuthenticated: true)
        let coordinator = ForegroundSyncCoordinator(
            syncEngine: syncEngine,
            authSession: authSession,
            periodicInterval: 3_600,
            minimumSyncGap: 90
        )

        defer { coordinator.stop(reason: "testCleanup") }

        let syncCanFinish = AsyncGate()
        let refreshCompletion = AsyncFlag()
        syncEngine.onWaitForCurrentSyncToComplete = {
            await syncCanFinish.wait()
        }
        syncEngine.onTriggerIncrementalSyncIfPossible = {
            return .started
        }

        let refreshTask = Task {
            await coordinator.performUserInitiatedSync(reason: "pullToRefresh")
            await refreshCompletion.set()
        }

        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(syncEngine.waitForCurrentSyncToCompleteCalls, 1)
        XCTAssertEqual(syncEngine.triggerIncrementalSyncIfPossibleCalls, 1)
        let completedBeforeSyncFinished = await refreshCompletion.get()
        XCTAssertFalse(completedBeforeSyncFinished)

        await syncCanFinish.open()
        await refreshTask.value

        let completedAfterSyncFinished = await refreshCompletion.get()
        XCTAssertTrue(completedAfterSyncFinished)
    }

    func testPerformUserInitiatedSync_waitsForActiveRunThenForcesRefresh() async {
        let syncEngine = MockForegroundSyncEngine()
        let authSession = MockForegroundSyncAuthSession(isAuthenticated: true)
        let coordinator = ForegroundSyncCoordinator(
            syncEngine: syncEngine,
            authSession: authSession,
            periodicInterval: 3_600,
            minimumSyncGap: 90
        )

        defer { coordinator.stop(reason: "testCleanup") }

        let forcedRefreshStarted = expectation(description: "forced refresh started")
        let syncCanFinish = AsyncGate()
        syncEngine.requestResults = [.alreadyInProgress, .started]
        syncEngine.onWaitForCurrentSyncToComplete = {
            await syncCanFinish.wait()
        }
        syncEngine.onTriggerIncrementalSyncIfPossible = {
            let result = syncEngine.requestResults.removeFirst()
            if result == .started {
                forcedRefreshStarted.fulfill()
            }
            return result
        }

        let refreshTask = Task {
            await coordinator.performUserInitiatedSync(reason: "pullToRefresh")
        }

        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(syncEngine.waitForCurrentSyncToCompleteCalls, 1)
        XCTAssertEqual(syncEngine.triggerIncrementalSyncIfPossibleCalls, 1)

        await syncCanFinish.open()
        await fulfillment(of: [forcedRefreshStarted], timeout: 1.0)
        await refreshTask.value

        XCTAssertEqual(syncEngine.waitForCurrentSyncToCompleteCalls, 2)
        XCTAssertEqual(syncEngine.triggerIncrementalSyncIfPossibleCalls, 2)
    }
}

// MockForegroundSyncEngine moved to TestSupport/Mocks so the
// conversation-list launch repair suites can share it.

extension ForegroundSyncCoordinatorTests {
    fileprivate func waitUntil(
        timeout: TimeInterval = 1,
        pollIntervalNanoseconds: UInt64 = 5_000_000,
        condition: () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
        return condition()
    }
}

@MainActor
private final class MockForegroundSyncAuthSession: ForegroundSyncAuthenticationProviding {
    var isAuthenticated: Bool
    var requiresReauthentication = false

    var canAccessMailbox: Bool {
        isAuthenticated && !requiresReauthentication
    }

    init(isAuthenticated: Bool) {
        self.isAuthenticated = isAuthenticated
    }
}

private actor AsyncGate {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func open() {
        guard !isOpen else { return }
        isOpen = true
        let pendingContinuations = continuations
        continuations.removeAll()
        pendingContinuations.forEach { $0.resume() }
    }
}

private actor AsyncFlag {
    private var value = false

    func get() -> Bool {
        value
    }

    func set() {
        value = true
    }
}
