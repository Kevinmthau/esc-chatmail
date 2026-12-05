#if os(iOS)
import UIKit
#endif
import WebKit
import XCTest
@testable import esc_chatmail

/// `FullEmailWebViewManager.releaseIdleWebViews` (architecture review 2026-11,
/// `web-content-rendering#2`): the pooled web views the reader does not hold are torn down when a
/// chat leaves the screen and when the app enters the background on iOS, their prepared payloads
/// stay, and nothing builds a released view again behind the release's back. Its pooled views are
/// handed over by a reader as it closes (`FullEmailWebViewPoolFixture`), the one way the app makes
/// them.
@MainActor
final class FullEmailWebViewManagerIdleReleaseTests: XCTestCase {
    func testHandedOverView_idleDelayPasses_isReleasedAndPayloadKept() async throws {
        let fixture = FullEmailWebViewPoolFixture(idleSleep: { true })
        defer { fixture.remove() }
        let prepared = try await fixture.prepare(html: simpleHTML(title: "Idle"))
        let view = try await fixture.handOver(prepared)
        await fixture.manager.waitForIdleReleaseForTesting()
        XCTAssertNil(view.superview)
        XCTAssertTrue(fixture.manager.hasPreparedPayloadForTesting(messageId: prepared.messageId))
    }

    func testCheckin_afterAReopen_restartsTheIdleDelay() async throws {
        let fixture = FullEmailWebViewPoolFixture(idleSleep: { true })
        defer { fixture.remove() }
        let prepared = try await fixture.prepare(html: simpleHTML(title: "Reopen"))
        let view = try await fixture.handOver(prepared)
        XCTAssertNotNil(fixture.checkout(prepared))
        await fixture.manager.waitForIdleReleaseForTesting()
        XCTAssertTrue(fixture.manager.hasPrerenderedWebViewEntryForTesting(messageId: prepared.messageId))
        XCTAssertTrue(fixture.manager.checkin(messageId: prepared.messageId, webView: view))
        await fixture.manager.waitForIdleReleaseForTesting()
        XCTAssertFalse(fixture.manager.hasPrerenderedWebViewEntryForTesting(messageId: prepared.messageId))
    }

    func testClearForAccountTransition_pendingIdleRelease_isCancelledAndAwaited() async throws {
        let entered = expectation(description: "idle sleep entered")
        let state = IdleSleepState()
        let fixture = FullEmailWebViewPoolFixture(idleSleep: {
            entered.fulfill()
            let result = await Task.sleepUnlessCancelled(nanoseconds: 120_000_000_000)
            await state.finish()
            return result
        })
        defer { fixture.remove(); fixture.manager.reopenAccountWork() }
        let prepared = try await fixture.prepare(html: simpleHTML(title: "Account"))
        try await fixture.handOver(prepared)
        await fulfillment(of: [entered], timeout: 5)
        await fixture.manager.clearForAccountTransition()
        let finished = await state.finished
        XCTAssertTrue(finished, "Account transition awaits the cancelled sleep")
        XCTAssertFalse(fixture.manager.hasPreparedPayloadForTesting(messageId: prepared.messageId))
    }

    func testAccountTransition_drainsRescheduledAndClearedIdleSleeps() async throws {
        try await assertAccountTransitionDrainsIdleSleeps(clearPool: true)
    }

    func testAccountTransition_drainsRescheduledAndReleasedIdleSleeps() async throws {
        try await assertAccountTransitionDrainsIdleSleeps(clearPool: false)
    }

    private func assertAccountTransitionDrainsIdleSleeps(clearPool: Bool) async throws {
        let firstEntered = expectation(description: "first idle sleep entered")
        let secondEntered = expectation(description: "second idle sleep entered")
        let gate = HeldIdleSleeps(firstEntered: firstEntered, secondEntered: secondEntered)
        let fixture = FullEmailWebViewPoolFixture(idleSleep: { await gate.sleep() })
        defer { fixture.remove(); fixture.manager.reopenAccountWork() }
        let prepared = try await fixture.prepare(html: simpleHTML(title: "Drain"))
        let view = try await fixture.handOver(prepared)
        await fulfillment(of: [firstEntered], timeout: 5)
        XCTAssertNotNil(fixture.checkout(prepared))
        XCTAssertTrue(fixture.manager.checkin(messageId: prepared.messageId, webView: view))
        await fulfillment(of: [secondEntered], timeout: 5)
        if clearPool {
            fixture.manager.clear()
        } else {
            fixture.manager.releaseIdleWebViews()
        }

        let earlyCompletion = expectation(description: "transition must wait for held sleeps")
        let partialCompletion = expectation(description: "transition must wait for both sleeps")
        earlyCompletion.isInverted = true
        partialCompletion.isInverted = true
        let watch = EarlyCompletionWatch()
        let transition = Task { @MainActor in
            await fixture.manager.clearForAccountTransition()
            if watch.phase == 0 { earlyCompletion.fulfill() }
            if watch.phase == 1 { partialCompletion.fulfill() }
        }
        await fulfillment(of: [earlyCompletion], timeout: 0.3)
        watch.phase = 1
        await gate.releaseOne(last: !clearPool)
        await fulfillment(of: [partialCompletion], timeout: 0.3)
        watch.phase = 2
        await gate.releaseAll()
        await transition.value
        let completed = await gate.completedCount
        XCTAssertEqual(completed, 2)
    }

    /// Idle views go, payloads stay, and a remote-image fallback post afterwards prepares the
    /// payload again and builds no view. The pooled view is one a reader handed over as it closed,
    /// the only way the app makes one.
    ///
    /// Revert-check: removing `releaseIdleWebViews`' teardown loop leaves the released view in the
    /// off-screen window with its delegate, and fails this (the entry is dropped either way, so
    /// only the view itself shows it).
    /// HONEST SCOPE: no warm can build a view since `web-content-rendering#6`'s step 3 took the
    /// width out of `warm`, so the absence after the post guards that structure, and it is read
    /// over a bounded window (`absenceWindowNanoseconds`). The two tests of a warm or a prewarm
    /// suspended across a release, and of a background build, went with the width: there is no
    /// build left for them to stop.
    func testReleaseIdleWebViews_keepsPayloads_andAFallbackPostRebuildsNoView() async throws {
        let fixture = FullEmailWebViewPoolFixture()
        defer { fixture.remove() }
        let prepared = try await fixture.prepare(html: simpleHTML(title: "Idle release"))
        let pooledView = try await fixture.handOver(prepared)
        let manager = fixture.manager
        let messageId = prepared.messageId
        XCTAssertNotNil(pooledView.superview, "Precondition: the pooled view is in the off-screen window")
        XCTAssertNotNil(pooledView.navigationDelegate, "Precondition: the pool's delegate is set")

        manager.releaseIdleWebViews()

        XCTAssertFalse(manager.hasPrerenderedWebViewEntryForTesting(messageId: messageId))
        XCTAssertNil(pooledView.superview, "The released view is torn down")
        XCTAssertNil(pooledView.navigationDelegate, "The released view is torn down")
        XCTAssertTrue(manager.hasPreparedPayloadForTesting(messageId: messageId))
        XCTAssertTrue(manager.hasRemoteImageFallbackWarmContextForTesting(messageId: messageId))

        postRemoteImageFallback(messageId: messageId)
        try await Task.sleep(nanoseconds: absenceWindowNanoseconds)
        await waitUntil { manager.activeWarmOperationCountForTesting == 0 }
        XCTAssertFalse(manager.hasPrerenderedWebViewEntryForTesting(messageId: messageId))
        XCTAssertTrue(manager.hasPreparedPayloadForTesting(messageId: messageId), "The re-warm still prepares the payload")
    }

    #if os(iOS)
    /// The background notification, from the source the manager was given, releases idle views.
    /// The notification goes to a center of the test's own: posted to the default one it would
    /// reach every observer in the test host.
    ///
    /// Revert-check: removing `backgroundEventSource.start` from `FullEmailWebViewManager.init`
    /// fails this.
    func testEnteringTheBackground_releasesIdleViews() async throws {
        let center = NotificationCenter()
        let fixture = FullEmailWebViewPoolFixture(
            backgroundEventSource: AppBackgroundEventSource(notificationCenter: center)
        )
        defer { fixture.remove() }
        let prepared = try await fixture.prepare(html: simpleHTML(title: "Background"))
        try await fixture.handOver(prepared)
        XCTAssertTrue(fixture.manager.hasPrerenderedWebViewEntryForTesting(messageId: prepared.messageId), "Precondition")

        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)

        XCTAssertFalse(fixture.manager.hasPrerenderedWebViewEntryForTesting(messageId: prepared.messageId))
        XCTAssertTrue(fixture.manager.hasPreparedPayloadForTesting(messageId: prepared.messageId))
    }
    #endif

    /// A chat that leaves the screen releases the pool, through the chat's own dependencies.
    ///
    /// Revert-check: removing the `releaseIdleWebViews()` call from `ChatView`'s `onDisappear`
    /// fails this.
    func testChatView_releasesIdleViewsWhenItDisappears() throws {
        let path = "esc-chatmail/Views/Chat/ChatView.swift"
        let source = try repositorySource(path)
        // Every `onDisappear` block, read to its closing brace, so the call is found wherever in
        // the block it moves and only inside one.
        var blocks: [String] = []
        var searchStart = source.startIndex
        while let marker = source.range(of: ".onDisappear {", range: searchStart..<source.endIndex) {
            let tail = String(source[marker.lowerBound...])
            let body = try sourceBlockRange(after: ".onDisappear {", open: "{", close: "}", in: tail, path: path)
            blocks.append(String(tail[body]))
            searchStart = marker.upperBound
        }
        XCTAssertFalse(blocks.isEmpty, "\(path) no longer has an `.onDisappear` block")
        XCTAssertTrue(blocks.contains { $0.contains("chatDependencies.fullEmailOpener.releaseIdleWebViews()") })
    }

    // MARK: - Fixtures

    private let absenceWindowNanoseconds: UInt64 = 1_000_000_000

    private func postRemoteImageFallback(messageId: String) {
        NotificationCenter.default.post(
            name: HTMLContentLoader.remoteImageAttachmentFallbackDidWarmNotification,
            object: nil,
            userInfo: [HTMLContentLoader.remoteImageAttachmentFallbackMessageIdUserInfoKey: messageId]
        )
    }

    private func simpleHTML(title: String) -> String {
        "<!DOCTYPE html><html><body><h1>\(title)</h1><p>Prepared full email content.</p></body></html>"
    }

    private func waitUntil(
        timeout: TimeInterval = 5.0,
        pollIntervalNanoseconds: UInt64 = 10_000_000,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @escaping () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for condition", file: file, line: line)
                return
            }
            if pollIntervalNanoseconds == 0 {
                await Task.yield()
            } else {
                try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
            }
        }
    }
}


private actor IdleSleepState {
    private(set) var finished = false
    func finish() { finished = true }
}

private actor HeldIdleSleeps {
    private let firstEntered: XCTestExpectation
    private let secondEntered: XCTestExpectation
    private var continuations: [CheckedContinuation<Bool, Never>] = []
    private(set) var completedCount = 0

    init(firstEntered: XCTestExpectation, secondEntered: XCTestExpectation) {
        self.firstEntered = firstEntered
        self.secondEntered = secondEntered
    }

    func sleep() async -> Bool {
        let result = await withCheckedContinuation { continuation in
            continuations.append(continuation)
            (continuations.count == 1 ? firstEntered : secondEntered).fulfill()
        }
        completedCount += 1
        return result
    }

    func releaseOne(last: Bool) {
        let continuation = last ? continuations.removeLast() : continuations.removeFirst()
        continuation.resume(returning: false)
    }

    func releaseAll() {
        let pending = continuations
        continuations.removeAll()
        pending.forEach { $0.resume(returning: false) }
    }
}

@MainActor
private final class EarlyCompletionWatch {
    var phase = 0
}
