import XCTest
@testable import esc_chatmail

/// The log-only watches on the app's hand-rolled gates (architecture review 2026-11,
/// concurrency-model#2, step 3): a wait that outlasts the threshold logs one line naming its
/// holder and itself, and the wait goes on exactly as before. Each gate's own suite of
/// assertions is here, against a watch that reports at once (`GateStallReportRecorder`).
///
/// HONEST SCOPE: nothing here waits out the app's five seconds, and what the log line looks
/// like in Console was not read.
final class GateStallWatchTests: XCTestCase {

    // MARK: - The watch

    /// Revert-check: `threshold: 5` in `GateStallWatch.standard` changed.
    func testStandardWatch_reportsAfterFiveSeconds() {
        XCTAssertEqual(GateStallWatch.standard.threshold, 5)
    }

    /// A watch reports once, and not at all once it is cancelled or its wait has ended.
    ///
    /// Revert-check: the `guard !Task.isCancelled` in `GateStallWatch.watch` (the cancelled
    /// watch reports).
    func testWatch_reportsOnce_andNotWhenCancelledOrOver() async {
        let recorder = GateStallReportRecorder()
        let gate = TestGate()
        let held = GateStallWatch(
            threshold: 0,
            sleep: { _ in await gate.wait() },
            now: { Date() },
            report: recorder.immediateWatch.report
        )

        await recorder.immediateWatch.watch { "waited" }.value
        await recorder.immediateWatch.watch { nil }.value
        let cancelled = held.watch { "cancelled" }
        cancelled.cancel()
        await gate.open()
        await cancelled.value

        XCTAssertEqual(recorder.reports, ["waited"])
    }

    // MARK: - Conversation turns

    /// A mutation waiting behind another reports both call sites, and still waits: its
    /// operation runs only once the holder has finished, and returns as it would have.
    ///
    /// Revert-check: the `enqueue(…)` watch in `ConversationRollupMutationSerializer.performThrowing`
    /// (nothing is reported); and a watch that cancelled the wait would fail the
    /// `waiterRan` assertion.
    func testSerializer_waiterBehindAHolder_isReportedAndStillWaits() async throws {
        let recorder = GateStallReportRecorder()
        let serializer = ConversationRollupMutationSerializer(stallWatch: recorder.immediateWatch)
        let holderCanFinish = TestGate()
        let holderStarted = TestGate()
        let waiterRan = TestFlag()

        let holder = Task {
            try await serializer.performThrowing(conversationKeys: ["key-7f3a"]) {
                await holderStarted.open()
                await holderCanFinish.wait()
            }
        }
        await holderStarted.wait()
        let waiter = Task {
            try await serializer.performThrowing(conversationKeys: ["key-7f3a"]) {
                await waiterRan.set()
                return 42
            }
        }

        let reported = await waitUntil { !recorder.reports.isEmpty }
        XCTAssertTrue(reported)
        let ranEarly = await waiterRan.value
        XCTAssertFalse(ranEarly, "The report leaves the wait as it was")
        let report = try XCTUnwrap(recorder.reports.first)
        XCTAssertTrue(report.hasPrefix("Conversation mutation at esc_chatmailTests/GateStallWatchTests.swift:"), report)
        XCTAssertTrue(report.contains("behind esc_chatmailTests/GateStallWatchTests.swift:"), report)
        XCTAssertFalse(report.contains("key-7f3a"), "A report names no key")

        await holderCanFinish.open()
        try await holder.value
        let value = try await waiter.value
        XCTAssertEqual(value, 42)
        let ran = await waiterRan.value
        XCTAssertTrue(ran)
        XCTAssertEqual(recorder.reports.count, 1)
    }

    /// The non-throwing form reports the same way.
    ///
    /// Revert-check: the `enqueue(…)` watch in `ConversationRollupMutationSerializer.perform`.
    func testSerializer_nonThrowingWaiter_isReportedAndStillWaits() async {
        let recorder = GateStallReportRecorder()
        let serializer = ConversationRollupMutationSerializer(stallWatch: recorder.immediateWatch)
        let holderCanFinish = TestGate()
        let holderStarted = TestGate()

        let holder = Task {
            await serializer.perform(conversationKeys: ["chat"]) {
                await holderStarted.open()
                await holderCanFinish.wait()
            }
        }
        await holderStarted.wait()
        let waiter = Task {
            await serializer.perform(conversationKeys: ["chat"]) { 7 }
        }

        let reported = await waitUntil { !recorder.reports.isEmpty }
        XCTAssertTrue(reported)
        await holderCanFinish.open()
        await holder.value
        let value = await waiter.value
        XCTAssertEqual(value, 7)
    }

    /// The cleanup-sensitive gate names the call site that asked for it, not the serializer's
    /// own file: the wrappers forward the caller's `fileID:` and `line:`.
    ///
    /// Revert-check: drop `fileID: fileID, line: line` from
    /// `performThrowingCleanupSensitiveMutation`'s call (the report names
    /// `ConversationRollupMutationSerializer.swift`).
    func testSerializer_cleanupSensitiveGate_namesTheCallersSite() async throws {
        let recorder = GateStallReportRecorder()
        let serializer = ConversationRollupMutationSerializer(stallWatch: recorder.immediateWatch)
        let holderCanFinish = TestGate()
        let holderStarted = TestGate()

        let holder = Task {
            try await serializer.performThrowingCleanupSensitiveMutation {
                await holderStarted.open()
                await holderCanFinish.wait()
            }
        }
        await holderStarted.wait()
        let waiter = Task {
            try await serializer.performThrowingCleanupSensitiveMutation { }
        }

        let reported = await waitUntil { !recorder.reports.isEmpty }
        XCTAssertTrue(reported)
        let report = recorder.reports.first ?? ""
        XCTAssertFalse(report.contains("ConversationRollupMutationSerializer.swift"), report)
        XCTAssertTrue(report.contains("GateStallWatchTests.swift"), report)
        await holderCanFinish.open()
        try await holder.value
        try await waiter.value
    }

    // MARK: - Account teardown's drain

    /// A teardown waiting for a lease reports the lease's kind, and still waits: it returns only
    /// once the lease is released.
    ///
    /// Revert-check: the watch in `SyncRunCoordinator.beginQuiescence` (nothing is reported); a
    /// watch that ended the drain would fail the `drained` assertion.
    func testQuiescence_waitingForALease_isReportedAndStillWaits() async throws {
        let recorder = GateStallReportRecorder()
        let coordinator = SyncRunCoordinator(stallWatch: recorder.immediateWatch)
        let madeRequest = await coordinator.makeAccountWorkRequest()
        let request = try XCTUnwrap(madeRequest)
        let grantedLease = await coordinator.acquireAccountWorkLease(kind: .pendingActions, for: request)
        let lease = try XCTUnwrap(grantedLease)
        let drained = TestFlag()

        let teardown = Task {
            await coordinator.beginQuiescence()
            await drained.set()
        }

        let reported = await waitUntil { !recorder.reports.isEmpty }
        XCTAssertTrue(reported)
        let isDrained = await drained.value
        XCTAssertFalse(isDrained, "The drain waits for the lease, report or not")
        let report = recorder.reports.first ?? ""
        XCTAssertTrue(report.hasPrefix("Account transition has waited"), report)
        XCTAssertTrue(report.contains("1 pendingActions lease(s)"), report)

        await coordinator.endRun(lease)
        await teardown.value
        let drainedAfterRelease = await drained.value
        XCTAssertTrue(drainedAfterRelease)
        await coordinator.endQuiescence()
    }

    /// The exclusive run is named too.
    ///
    /// Revert-check: the `if let activeRun` arm of `SyncRunCoordinator.drainStallReport`.
    func testQuiescence_waitingForTheRun_namesItsKind() async throws {
        let recorder = GateStallReportRecorder()
        let coordinator = SyncRunCoordinator(stallWatch: recorder.immediateWatch)
        let begunRun = await coordinator.beginRun(kind: .maintenance)
        let run = try XCTUnwrap(begunRun)

        let teardown = Task { await coordinator.beginQuiescence() }

        let reported = await waitUntil { !recorder.reports.isEmpty }
        XCTAssertTrue(reported)
        XCTAssertTrue((recorder.reports.first ?? "").contains("the maintenance run"), recorder.reports.first ?? "")

        await coordinator.endRun(run)
        await teardown.value
        await coordinator.endQuiescence()
    }

    // MARK: - Helpers

    private func waitUntil(
        timeout: TimeInterval = 2,
        pollIntervalNanoseconds: UInt64 = 5_000_000,
        condition: () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
        return await condition()
    }
}

private actor TestGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        guard !isOpen else { return }
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

private actor TestFlag {
    private(set) var value = false

    func set() {
        value = true
    }
}
