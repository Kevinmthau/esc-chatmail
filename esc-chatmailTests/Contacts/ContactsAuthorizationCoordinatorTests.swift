import XCTest
import Contacts
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif
@testable import esc_chatmail

@MainActor
final class ContactsAuthorizationCoordinatorTests: XCTestCase {
    func testStatusChangeInvalidatesCachesAndBroadcastsOnce() async {
        let status = StatusBox(.notDetermined)
        let invalidations = InvocationCounter()
        let broadcasts = InvocationCounter()
        let coordinator = makeCoordinator(
            status: status,
            invalidations: invalidations,
            broadcasts: broadcasts
        )

        // Same status as construction time: nothing to do.
        await coordinator.handlePotentialStatusChange()
        XCTAssertEqual(invalidations.count, 0)
        XCTAssertEqual(broadcasts.count, 0)

        status.set(.authorized)
        await coordinator.handlePotentialStatusChange()
        XCTAssertEqual(invalidations.count, 1)
        XCTAssertEqual(broadcasts.count, 1)

        // Unchanged status must not re-invalidate.
        await coordinator.handlePotentialStatusChange()
        XCTAssertEqual(invalidations.count, 1)
        XCTAssertEqual(broadcasts.count, 1)
    }

    func testForegroundNotificationTriggersStatusCheck() async {
        let center = NotificationCenter()
        let status = StatusBox(.notDetermined)
        let broadcasts = InvocationCounter()
        let coordinator = makeCoordinator(
            notificationCenter: center,
            status: status,
            broadcasts: broadcasts
        )
        // Grant happens outside the app (Settings), observed on next foreground.
        status.set(.authorized)

        #if os(iOS)
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        #elseif os(macOS)
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        #endif

        await waitUntil { broadcasts.count == 1 }
        _ = coordinator
    }

    func testContactStoreChangeNotificationTriggersStatusCheck() async {
        let center = NotificationCenter()
        let status = StatusBox(.notDetermined)
        let broadcasts = InvocationCounter()
        let coordinator = makeCoordinator(
            notificationCenter: center,
            status: status,
            broadcasts: broadcasts
        )
        status.set(.authorized)

        center.post(name: .CNContactStoreDidChange, object: nil)

        await waitUntil { broadcasts.count == 1 }
        _ = coordinator
    }

    /// A change in Contacts with access already granted, posted five times in a row
    /// as a sync or an import does: the caches are cleared once, after the posts
    /// settle, and only then is the change broadcast. Until 2026-11-28 a store
    /// change only asked whether the status had changed, so this cleared nothing:
    /// the photo resolver kept a photo the user just added missing for 24 hours,
    /// and the list's rollups asked the resolver's cached match of a renamed
    /// contact again (architecture review 2026-11, contacts-person#5).
    // Revert-check: the store-change observer calling `scheduleContactStoreChange()`
    // (calling `handlePotentialStatusChange()` instead, as before, the status is
    // unchanged and nothing is cleared or broadcast), and `pendingStoreChange?.cancel()`
    // in it (each post clears and broadcasts: five of each).
    func testContactStoreChange_statusUnchanged_aBurstClearsOnceThenBroadcasts() async {
        let center = NotificationCenter()
        let status = StatusBox(.authorized)
        let events = EventLog()
        let coordinator = ContactsAuthorizationCoordinator(
            notificationCenter: center,
            authorizationStatusProvider: { status.status },
            requestAccess: { .authorized },
            invalidateResolutionCaches: { events.append("invalidate") },
            broadcastDisplayInfoChange: { events.append("broadcast") },
            storeChangeSettle: { try await Task.sleep(nanoseconds: 100_000_000) }
        )

        for _ in 0..<5 {
            center.post(name: .CNContactStoreDidChange, object: nil)
        }

        await waitUntil { events.entries.contains("broadcast") }
        await coordinator.pendingStoreChange?.value
        XCTAssertEqual(events.entries, ["invalidate", "broadcast"])
    }

    /// Becoming active only asks whether the status changed: with it unchanged
    /// nothing is cleared, or every foreground would send every row back to
    /// Contacts (architecture review 2026-11, contacts-person#5).
    // Revert-check: the foreground observer calling `handlePotentialStatusChange()`
    // (scheduling the store-change reaction there clears and broadcasts within the
    // settle).
    func testForeground_statusUnchanged_clearsNothing() async throws {
        let center = NotificationCenter()
        let status = StatusBox(.authorized)
        let events = EventLog()
        let coordinator = ContactsAuthorizationCoordinator(
            notificationCenter: center,
            authorizationStatusProvider: { status.status },
            requestAccess: { .authorized },
            invalidateResolutionCaches: { events.append("invalidate") },
            broadcastDisplayInfoChange: { events.append("broadcast") },
            storeChangeSettle: { try await Task.sleep(nanoseconds: 50_000_000) }
        )

        #if os(iOS)
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        #elseif os(macOS)
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        #endif

        // Several times the settle, for a reaction that was (wrongly) scheduled.
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(events.entries, [])
        _ = coordinator
    }

    /// A grant through another path arrives as a store change, which clears and
    /// broadcasts; it also records the status, so the next foreground does not
    /// clear everything a second time.
    // Revert-check: `lastObservedStatusRawValue = …` in `applyContactStoreChange`
    // (the status check that follows sees a change and clears again).
    func testContactStoreChange_recordsTheStatus_soTheStatusCheckClearsNothingMore() async {
        let center = NotificationCenter()
        let status = StatusBox(.notDetermined)
        let invalidations = InvocationCounter()
        let broadcasts = InvocationCounter()
        let coordinator = makeCoordinator(
            notificationCenter: center,
            status: status,
            invalidations: invalidations,
            broadcasts: broadcasts
        )
        status.set(.authorized)

        center.post(name: .CNContactStoreDidChange, object: nil)
        await waitUntil { broadcasts.count == 1 }
        await coordinator.pendingStoreChange?.value

        await coordinator.handlePotentialStatusChange()
        XCTAssertEqual(invalidations.count, 1)
        XCTAssertEqual(broadcasts.count, 1)
    }

    /// No view reacts to a change in Contacts itself: the coordinator clears the caches
    /// once the posts settle and then broadcasts, and the open chat and the Participants
    /// sheet refresh on that broadcast. Each of them cleared the resolver and `PersonCache`
    /// on every post, undebounced, until 2026-11-28 (architecture review 2026-11,
    /// contacts-person#4 and #5).
    // Revert-check: putting back `ChatMessagesView`'s or `ParticipantsListView`'s
    // `.onReceive(… .CNContactStoreDidChange)`.
    func testNoViewObservesAContactsChange() throws {
        // The Mac's own views and presenters are under Platform.
        let views = try repositorySwiftFilePaths(under: "esc-chatmail/Views")
            + repositorySwiftFilePaths(under: "esc-chatmail/Platform")
        XCTAssertFalse(views.isEmpty)
        for path in views {
            let code = try repositorySource(path)
                .components(separatedBy: "\n")
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                .joined(separator: "\n")
            XCTAssertFalse(code.contains(".CNContactStoreDidChange"), path)
        }
    }

    /// A settled change in Contacts clears through its own closure, which keeps the
    /// resolver's misses and generation (its observer already moved the generation); a
    /// status change still clears everything.
    // Revert-check: `await invalidateCachesAfterStoreChange()` in `applyContactStoreChange`
    // (calling `invalidateResolutionCaches()` there, the store change clears everything).
    func testContactStoreChange_clearsThroughItsOwnClosure_andAStatusChangeThroughTheFullOne() async {
        let center = NotificationCenter()
        let status = StatusBox(.authorized)
        let events = EventLog()
        let coordinator = ContactsAuthorizationCoordinator(
            notificationCenter: center,
            authorizationStatusProvider: { status.status },
            requestAccess: { .authorized },
            invalidateResolutionCaches: { events.append("full") },
            invalidateCachesAfterStoreChange: { events.append("matches") },
            broadcastDisplayInfoChange: { events.append("broadcast") },
            storeChangeSettle: { try await Task.sleep(nanoseconds: 50_000_000) }
        )

        center.post(name: .CNContactStoreDidChange, object: nil)
        await waitUntil { events.entries.contains("broadcast") }
        await coordinator.pendingStoreChange?.value
        XCTAssertEqual(events.entries, ["matches", "broadcast"])

        status.set(.denied)
        await coordinator.handlePotentialStatusChange()
        XCTAssertEqual(events.entries, ["matches", "broadcast", "full", "broadcast"])
    }

    func testRequestAccessOnFirstAuthenticatedLaunchRequestsOncePerLaunch() async {
        let status = StatusBox(.notDetermined)
        let requests = InvocationCounter()
        let broadcasts = InvocationCounter()
        let coordinator = makeCoordinator(
            status: status,
            requests: requests,
            broadcasts: broadcasts
        )

        coordinator.requestAccessOnFirstAuthenticatedLaunchIfNeeded()
        coordinator.requestAccessOnFirstAuthenticatedLaunchIfNeeded()

        await waitUntil { requests.count == 1 }
        // The grant flows through the same status-change handling as any other path.
        await waitUntil { broadcasts.count == 1 }
        XCTAssertEqual(requests.count, 1)
    }

    func testRequestAccessSkippedWhenStatusAlreadyDetermined() async {
        let status = StatusBox(.authorized)
        let requests = InvocationCounter()
        let coordinator = makeCoordinator(status: status, requests: requests)

        coordinator.requestAccessOnFirstAuthenticatedLaunchIfNeeded()

        // Give any (incorrect) request task a beat to run before asserting.
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(requests.count, 0)
        _ = coordinator
    }

    // MARK: - Fixture

    private func makeCoordinator(
        notificationCenter: NotificationCenter = NotificationCenter(),
        status: StatusBox,
        requests: InvocationCounter = InvocationCounter(),
        invalidations: InvocationCounter = InvocationCounter(),
        broadcasts: InvocationCounter = InvocationCounter()
    ) -> ContactsAuthorizationCoordinator {
        ContactsAuthorizationCoordinator(
            notificationCenter: notificationCenter,
            authorizationStatusProvider: { status.status },
            requestAccess: {
                requests.increment()
                status.set(.authorized)
                return .authorized
            },
            invalidateResolutionCaches: { invalidations.increment() },
            broadcastDisplayInfoChange: { broadcasts.increment() },
            storeChangeSettle: { try await Task.sleep(nanoseconds: 50_000_000) }
        )
    }

    /// Polls `condition` until it holds or `timeout` elapses. The condition is
    /// checked before the deadline on every pass, so a main-thread stall longer
    /// than the timeout cannot fail a condition that came true during the stall.
    private func waitUntil(
        timeout: TimeInterval = 2.0,
        condition: @escaping @MainActor () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for condition", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}

private final class StatusBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _status: CNAuthorizationStatus

    init(_ status: CNAuthorizationStatus) {
        _status = status
    }

    var status: CNAuthorizationStatus {
        lock.withLock { _status }
    }

    func set(_ status: CNAuthorizationStatus) {
        lock.withLock { _status = status }
    }
}

/// The order of the coordinator's calls, from any task; `lock` guards the entries.
private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _entries: [String] = []

    var entries: [String] {
        lock.withLock { _entries }
    }

    func append(_ entry: String) {
        lock.withLock { _entries.append(entry) }
    }
}

private final class InvocationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0

    var count: Int {
        lock.withLock { _count }
    }

    func increment() {
        lock.withLock { _count += 1 }
    }
}
