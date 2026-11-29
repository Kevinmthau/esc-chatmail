import XCTest
@testable import esc_chatmail

/// The log-only watches on the app's hand-rolled gates (architecture review 2026-11,
/// concurrency-model#2, step 3): a wait that outlasts the threshold logs one line naming its
/// holder (and, for the conversation turns and the auth gate, itself), and the wait goes on
/// exactly as before. The conversation turns' and the teardown drain's are here, against a
/// watch that reports at once (`GateStallReportRecorder`); the auth gate's are in
/// `AuthSessionTests`, whose fixtures for holding a sign-in open are its own.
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
            now: { ContinuousClock.now },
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

    /// A wait that ends while the report is being written reports nothing: the watch asks
    /// whether it was cancelled again once `describe` has answered.
    ///
    /// Revert-check: the second `guard !Task.isCancelled` in `GateStallWatch.watch` (the stale
    /// line is reported).
    func testWatch_cancelledWhileDescribing_reportsNothing() async {
        let recorder = GateStallReportRecorder()
        let describing = TestGate()
        let describeMayAnswer = TestGate()

        let watch = recorder.immediateWatch.watch {
            await describing.open()
            await describeMayAnswer.wait()
            return "stale"
        }
        await describing.wait()
        watch.cancel()
        await describeMayAnswer.open()
        await watch.value

        XCTAssertEqual(recorder.reports, [])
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
        // Given time to jump ahead, which a waiter let go by its report would take.
        let ranEarly = await waitUntil(timeout: 0.2) { await waiterRan.value }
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

    /// The non-throwing form reports the same way, and its waiter still waits.
    ///
    /// Revert-check: the `enqueue(…)` watch in `ConversationRollupMutationSerializer.perform`
    /// (nothing is reported); and the previous-task loop removed from its task (the waiter runs
    /// ahead of the holder, which the bounded `waiterRan` check sees).
    func testSerializer_nonThrowingWaiter_isReportedAndStillWaits() async {
        let recorder = GateStallReportRecorder()
        let serializer = ConversationRollupMutationSerializer(stallWatch: recorder.immediateWatch)
        let holderCanFinish = TestGate()
        let holderStarted = TestGate()
        let waiterRan = TestFlag()

        let holder = Task {
            await serializer.perform(conversationKeys: ["chat"]) {
                await holderStarted.open()
                await holderCanFinish.wait()
            }
        }
        await holderStarted.wait()
        let waiter = Task {
            await serializer.perform(conversationKeys: ["chat"]) { () -> Int in
                await waiterRan.set()
                return 7
            }
        }

        let reported = await waitUntil { !recorder.reports.isEmpty }
        XCTAssertTrue(reported)
        let ranEarly = await waitUntil(timeout: 0.2) { await waiterRan.value }
        XCTAssertFalse(ranEarly, "The report leaves the wait as it was")

        await holderCanFinish.open()
        await holder.value
        let value = await waiter.value
        XCTAssertEqual(value, 7)
        let ran = await waiterRan.value
        XCTAssertTrue(ran)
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

    /// Every wrapper hands its caller's site on, so a report names the caller and not the
    /// serializer's own line. Pinned from source for all five, beside the cleanup-sensitive
    /// gate's behavior test above: the sync wrappers need a context and conversation IDs.
    ///
    /// Revert-check: drop `fileID: fileID, line: line` from any one wrapper's call.
    func testSerializerWrappers_forwardTheCallersSite() throws {
        let source = try repositorySource("esc-chatmail/Services/Conversation/ConversationRollupMutationSerializer.swift")
        let wrappers = [
            "performCleanupSensitiveMutation",
            "performThrowingCleanupSensitiveMutation",
            "performThrowingAnchoredSendMutation",
            "performSyncMutation",
            "performThrowingSyncMutation"
        ]
        for wrapper in wrappers {
            let start = try XCTUnwrap(source.range(of: "func \(wrapper)<"), wrapper)
            let rest = source[start.upperBound...]
            let ends = ["\n    func ", "\n    private ", "\n    nonisolated "].compactMap { rest.range(of: $0)?.lowerBound }
            let body = String(rest[..<(ends.min() ?? rest.endIndex)])
            XCTAssertTrue(body.contains("fileID: StaticString = #fileID"), "\(wrapper) takes its caller's file")
            XCTAssertTrue(body.contains("line: UInt = #line"), "\(wrapper) takes its caller's line")
            XCTAssertTrue(body.contains("fileID: fileID"), "\(wrapper) forwards the file")
            XCTAssertTrue(body.contains("line: line"), "\(wrapper) forwards the line")
        }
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
