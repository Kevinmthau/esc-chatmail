import XCTest
import CoreData
@testable import esc_chatmail

#if DEBUG
/// The DEBUG record of what a task holds at the hand-rolled gates (architecture review 2026-11,
/// invariant-enforcement#2, step 4): each of the three orders that hang is reported, through an
/// injected reporter, and the orders the app uses are not. The record only reports, so a test of
/// a violating order that cannot hang (the gate free, the boundary idle) runs to its end.
///
/// The reporter is process-wide; a test keeps only the reports that name the order it asks
/// about, because a task an earlier test left can report into it.
///
/// HONEST SCOPE: a transition nested inside a transition waits for good, so that order is pinned
/// through its decision (`AuthSession.nestedTransitionReport`) and from source, not by nesting one.
final class GateHoldRecordTests: XCTestCase {
    private var collected: GateOrderReports!
    private var restoreReporter: (@Sendable () -> Void)?

    override func setUp() {
        super.setUp()
        let collected = GateOrderReports()
        self.collected = collected
        restoreReporter = GateHoldRecord.replaceReporter { collected.append($0) }
    }

    override func tearDown() {
        restoreReporter?()
        restoreReporter = nil
        collected = nil
        super.tearDown()
    }

    // MARK: - A conversation's turn, then the gate

    /// Revert-check: the `recordOrder(asking:…)` call in
    /// `ConversationRollupMutationSerializer.perform`, or its `holdsConversationTurn` binding
    /// around the operation, reports nothing.
    func testTurnHolderAskingForTheCleanupGate_isReported() async throws {
        let serializer = ConversationRollupMutationSerializer()
        let (stack, conversationID) = try makeConversationObjectID()
        defer { withExtendedLifetime(stack) {} }

        await serializer.performConversationMutation(conversationIDs: [conversationID]) {
            await serializer.performCleanupSensitiveMutation { }
        }

        let reports = collected.reports(containing: "the cleanup-sensitive gate was asked for")
        XCTAssertEqual(reports.count, 1, "\(collected.all)")
        XCTAssertTrue(reports.first?.contains("GateHoldRecordTests.swift") ?? false, "Names the caller's site")
    }

    /// The throwing turn is recorded too.
    ///
    /// Revert-check: the `holdsConversationTurn` binding in
    /// `ConversationRollupMutationSerializer.performThrowing` reports nothing.
    func testThrowingTurnHolderAskingForTheCleanupGate_isReported() async throws {
        let serializer = ConversationRollupMutationSerializer()
        let (stack, conversationID) = try makeConversationObjectID()
        defer { withExtendedLifetime(stack) {} }

        try await serializer.performThrowingAnchoredSendMutation(conversationIDs: [conversationID]) {
            try await serializer.performThrowingCleanupSensitiveMutation { }
        }

        XCTAssertEqual(collected.reports(containing: "the cleanup-sensitive gate was asked for").count, 1, "\(collected.all)")
    }

    /// The send's order, the gate and then the conversations' turns, is not reported; nor are a
    /// turn and the gate asked for one after the other.
    ///
    /// Revert-check: `ConversationRollupMutationSerializer.recordOrder(asking:…)` reporting every
    /// request for the gate (its `GateHoldRecord.holdsConversationTurn` condition dropped)
    /// reports the requests made with nothing held.
    func testGateThenTurn_andTurnAfterTheGate_areNotReported() async throws {
        let serializer = ConversationRollupMutationSerializer()
        let (stack, conversationID) = try makeConversationObjectID()
        defer { withExtendedLifetime(stack) {} }

        try await serializer.performThrowingCleanupSensitiveMutation {
            try await serializer.performThrowingAnchoredSendMutation(conversationIDs: [conversationID]) { }
        }
        await serializer.performConversationMutation(conversationIDs: [conversationID]) { }
        await serializer.performCleanupSensitiveMutation { }

        XCTAssertEqual(collected.reports(containing: "Gate order:"), [])
    }

    // MARK: - A lease, then the run boundary

    /// Revert-check: the `recordBoundaryAskedForByALeaseHolder` call in
    /// `SyncRunCoordinator.acquireRun` reports nothing.
    func testLeaseHolderAskingForTheRunBoundary_isReported() async throws {
        let coordinator = SyncRunCoordinator()
        let madeRequest = await coordinator.makeAccountWorkRequest()
        let request = try XCTUnwrap(madeRequest)
        let grantedLease = await coordinator.acquireAccountWorkLease(kind: .pendingActions, for: request)
        let lease = try XCTUnwrap(grantedLease)

        let acquired = await coordinator.acquireRun(kind: .maintenance, for: request)
        let run = try XCTUnwrap(acquired, "The boundary was idle: nothing waited")
        // Ended before the idle wait, which would otherwise wait for this test's own run.
        await coordinator.endRun(run)
        await coordinator.waitUntilIdle()

        let reports = collected.reports(containing: "lease")
        XCTAssertEqual(reports.count, 2, "\(collected.all)")
        XCTAssertTrue(reports.first?.contains("acquireRun was asked for by the holder of a pendingActions lease") ?? false, "\(reports)")
        XCTAssertTrue(reports.last?.contains("waitUntilIdle was asked for") ?? false, "\(reports)")
        await coordinator.endRun(lease)
    }

    /// A lease released before the run is asked for, and a lease another task holds, are not
    /// reported: only the holder's own task waiting for the boundary is the hang.
    ///
    /// Revert-check: `GateHoldRecord.currentTaskKey` answering one key for every task reports
    /// the other task's request. HONEST SCOPE: `endRun`'s clearing of `leaseHolderTaskKeys` is
    /// kept tidy, not pinned: a released lease is no longer in `accountWorkLeases`, which the
    /// report also asks.
    func testRunAskedForAfterTheLease_orByAnotherTask_isNotReported() async throws {
        let coordinator = SyncRunCoordinator()
        let madeRequest = await coordinator.makeAccountWorkRequest()
        let request = try XCTUnwrap(madeRequest)
        let grantedLease = await coordinator.acquireAccountWorkLease(kind: .pendingActions, for: request)
        let lease = try XCTUnwrap(grantedLease)
        await coordinator.endRun(lease)

        let acquired = await coordinator.acquireRun(kind: .maintenance, for: request)
        let run = try XCTUnwrap(acquired)
        await coordinator.endRun(run)

        let heldLease = await coordinator.acquireAccountWorkLease(kind: .pendingActions, for: request)
        let otherTaskRun = await Task { await coordinator.acquireRun(kind: .maintenance, for: request) }.value
        if let otherTaskRun { await coordinator.endRun(otherTaskRun) }
        if let heldLease { await coordinator.endRun(heldLease) }

        XCTAssertEqual(collected.reports(containing: "Gate order:"), [])
    }

    // MARK: - A transition inside a transition

    /// The owner's own task asking for the gate it holds is the hang; any other task only
    /// queues.
    ///
    /// Revert-check: comparing nothing in `AuthSession.nestedTransitionReport` (a report for
    /// every task) fails the second assertion.
    func testNestedTransitionReport_onlyForTheOwnersTask() {
        let report = AuthSession.nestedTransitionReport(
            path: .signOut,
            ownerPath: .restorePreviousSignIn,
            ownerTaskKey: 7,
            currentTaskKey: 7
        )
        XCTAssertEqual(
            report,
            "Gate order: the signOut auth transition was started inside the restorePreviousSignIn transition, by the task that owns the gate, and waits for it for good"
        )
        XCTAssertNil(AuthSession.nestedTransitionReport(
            path: .signOut,
            ownerPath: .restorePreviousSignIn,
            ownerTaskKey: 7,
            currentTaskKey: 8
        ))
        XCTAssertNil(AuthSession.nestedTransitionReport(
            path: .signOut,
            ownerPath: nil,
            ownerTaskKey: nil,
            currentTaskKey: 8
        ))
    }

    /// The gate asks before it parks, and records its owner's task at each grant: at the free
    /// gate and at the hand-over.
    ///
    /// Revert-check: dropping any of the three from `AuthSession.beginAuthenticationTransition`
    /// and `endAuthenticationTransition` fails this.
    func testAuthTransitionGate_asksBeforeParking_andRecordsEachOwner() throws {
        let source = try repositorySource("esc-chatmail/Services/Security/AuthSession.swift")
        let begin = try XCTUnwrap(source.range(of: "private func beginAuthenticationTransition("))
        let beginBody = String(source[begin.upperBound...].prefix(2_000))
        let ask = try XCTUnwrap(beginBody.range(of: "Self.nestedTransitionReport("))
        let park = try XCTUnwrap(beginBody.range(of: "await withCheckedContinuation"))
        XCTAssertLessThan(ask.lowerBound, park.lowerBound, "Asked before the wait")
        XCTAssertTrue(beginBody.contains("authenticationTransitionOwnerTaskKey = taskKey"), "The free gate's owner")
        let end = try XCTUnwrap(source.range(of: "private func endAuthenticationTransition("))
        let endBody = String(source[end.upperBound...].prefix(1_500))
        XCTAssertTrue(endBody.contains("authenticationTransitionOwnerTaskKey = nextOwner.taskKey"), "The hand-over's owner")
    }

    // MARK: - Helpers

    private func makeConversationObjectID() throws -> (TestCoreDataStack, NSManagedObjectID) {
        let stack = TestCoreDataStack()
        let context = stack.newBackgroundContext()
        let objectID = try context.performAndWait {
            let conversation = ConversationBuilder().visible().build(in: context)
            try context.obtainPermanentIDs(for: [conversation])
            return conversation.objectID
        }
        return (stack, objectID)
    }
}

/// The reports a test's reporter was handed. The lock guards `stored`.
private final class GateOrderReports: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []

    func append(_ report: String) {
        lock.lock()
        stored.append(report)
        lock.unlock()
    }

    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func reports(containing text: String) -> [String] {
        all.filter { $0.contains(text) }
    }
}
#endif
