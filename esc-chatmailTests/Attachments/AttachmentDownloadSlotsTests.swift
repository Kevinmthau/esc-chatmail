import XCTest
@testable import esc_chatmail

/// `AttachmentDownloadSlots` and `AttachmentTransferDeadline`: two transfers at a time, a
/// person's request first, a wait that ends when its task is cancelled, and a deadline scaled to
/// the attachment's size that cancels the transfer when it passes.
final class AttachmentDownloadSlotsTests: XCTestCase {

    // MARK: - Slots

    /// Two transfers hold slots at once; a third waits until one is given back, and then holds it.
    ///
    /// Revert-check: the `inUse < capacity` admission in `AttachmentDownloadSlots.acquire` (the
    /// third holds a slot at once).
    func testAcquire_twoAtATime_theThirdWaitsUntilOneIsGivenBack() async throws {
        let slots = AttachmentDownloadSlots(capacity: 2)
        try await slots.acquire(.shown)
        try await slots.acquire(.shown)

        let third = Task { try await slots.acquire(.shown) }
        try await waitUntil { await slots.occupancy() == (2, 1) }
        await slots.release()
        try await third.value

        let occupancy = await slots.occupancy()
        XCTAssertEqual(occupancy.inUse, 2)
        XCTAssertEqual(occupancy.waiting, 0)
    }

    /// A slot given back goes to the first `asked` wait before an earlier `shown` one, and a
    /// `shown` wait asked for again (`promote`) is served as `asked`, in its place.
    ///
    /// Revert-check, one at a time: the `asked` search in `AttachmentDownloadSlots.release` (the
    /// earlier `shown` wait is served first), and the priority write in `promote` (the promoted
    /// wait is served after the later `asked` one).
    func testRelease_servesAnAskedWaitFirst_andAPromotedOneInItsPlace() async throws {
        let slots = AttachmentDownloadSlots(capacity: 1)
        try await slots.acquire(.asked)
        let order = ServedOrder()
        let promotedTicket = UUID()

        let promoted = Task { try await slots.acquire(.shown, ticket: promotedTicket); await order.append("promoted") }
        try await waitUntil { await slots.occupancy().waiting == 1 }
        let shown = Task { try await slots.acquire(.shown); await order.append("shown") }
        try await waitUntil { await slots.occupancy().waiting == 2 }
        let asked = Task { try await slots.acquire(.asked); await order.append("asked") }
        try await waitUntil { await slots.occupancy().waiting == 3 }
        await slots.promote(promotedTicket)

        for _ in 0..<3 {
            // Counted before the release: a waiter resumed by it can append before a count read
            // after it.
            let served = await order.count
            await slots.release()
            try await waitUntil { await order.count == served + 1 }
        }
        _ = try await (promoted.value, shown.value, asked.value)

        let served = await order.names
        XCTAssertEqual(served, ["promoted", "asked", "shown"])
    }

    func testRelease_servesTheNewestShownWaitFirst_afterEveryAskedOne() async throws {
        let slots = AttachmentDownloadSlots(capacity: 1)
        try await slots.acquire(.shown)
        let order = ServedOrder()
        var tasks: [Task<Void, Error>] = []
        for (index, name) in ["A", "B", "C", "D"].enumerated() {
            tasks.append(Task { try await slots.acquire(name == "D" ? .asked : .shown); await order.append(name) })
            try await waitUntil { await slots.occupancy().waiting == index + 1 }
        }
        for index in 0..<4 {
            await slots.release()
            try await waitUntil { await order.count == index + 1 }
        }
        for task in tasks { try await task.value }
        let names = await order.names
        XCTAssertEqual(names, ["D", "C", "B", "A"])
    }

    func testTouch_movesAQueuedShownWaitToTheNewest_andLeavesAnAskedWaitInPlace() async throws {
        let slots = AttachmentDownloadSlots(capacity: 1)
        try await slots.acquire(.shown)
        let order = ServedOrder()
        let tickets = (0..<4).map { _ in UUID() }
        var tasks: [Task<Void, Error>] = []
        for index in 0..<4 {
            tasks.append(Task { try await slots.acquire(index < 2 ? .shown : .asked, ticket: tickets[index]); await order.append(String(index)) })
            try await waitUntil { await slots.occupancy().waiting == index + 1 }
        }
        await slots.touch(tickets[0])
        await slots.touch(tickets[2])
        for index in 0..<4 {
            await slots.release()
            try await waitUntil { await order.count == index + 1 }
        }
        for task in tasks { try await task.value }
        let names = await order.names
        XCTAssertEqual(names, ["2", "3", "0", "1"])
    }

    /// A wait whose task is cancelled ends at once with `CancellationError` and holds no slot.
    ///
    /// Revert-check: the cancellation handler's `withdraw` in `AttachmentDownloadSlots.acquire`
    /// (the wait never ends; the test fails at its bound rather than hanging).
    func testAcquire_cancelledWhileWaiting_throwsAndHoldsNoSlot() async throws {
        let slots = AttachmentDownloadSlots(capacity: 1)
        try await slots.acquire(.shown)
        let waiting = Task { try await slots.acquire(.asked) }
        try await waitUntil { await slots.occupancy().waiting == 1 }

        waiting.cancel()
        let outcome = await withSoftTimeout(seconds: 5) { await waiting.result }

        let result = try XCTUnwrap(outcome, "the cancelled wait did not end")
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        let occupancy = await slots.occupancy()
        XCTAssertEqual(occupancy.inUse, 1)
        XCTAssertEqual(occupancy.waiting, 0)
        await slots.release()
        let afterRelease = await slots.occupancy()
        XCTAssertEqual(afterRelease.inUse, 0)
    }

    /// A promote that reaches the slots before the wait it names is kept with the ticket's
    /// reservation, and that wait, when it comes, is queued as `asked`.
    ///
    /// Revert-check: the `reservedTickets[ticket] = true` in `AttachmentDownloadSlots.promote`
    /// (the wait is queued as `shown`).
    func testPromote_beforeItsWaitArrives_queuesTheWaitAsAsked() async throws {
        let slots = AttachmentDownloadSlots(capacity: 1)
        try await slots.acquire(.shown)
        let ticket = await slots.reserveTicket()

        await slots.promote(ticket)
        let promoted = Task { try await slots.acquire(.shown, ticket: ticket) }
        try await waitUntil { await slots.occupancy().waiting == 1 }

        let askedWaiting = await slots.askedWaiting()
        XCTAssertEqual(askedWaiting, 1)
        let reservations = await slots.reservationCount()
        XCTAssertEqual(reservations, 0, "The wait ended its reservation")
        await slots.release()
        try await promoted.value
    }

    /// A promote that comes after its wait ended, granted at once or withdrawn, leaves nothing
    /// behind: its ticket's reservation ended with the wait.
    ///
    /// Revert-check: `AttachmentDownloadSlots.promote` keeping a ticket it finds no wait for,
    /// reserved or not, as its `promotedTickets` set did (two entries are left).
    func testPromote_afterItsWaitEnded_leavesNoReservation() async throws {
        let slots = AttachmentDownloadSlots(capacity: 1)
        let granted = await slots.reserveTicket()
        try await slots.acquire(.shown, ticket: granted)
        await slots.promote(granted)

        let withdrawn = await slots.reserveTicket()
        let waiting = Task { try await slots.acquire(.shown, ticket: withdrawn) }
        try await waitUntil { await slots.occupancy().waiting == 1 }
        waiting.cancel()
        _ = await waiting.result
        await slots.promote(withdrawn)

        let reservations = await slots.reservationCount()
        XCTAssertEqual(reservations, 0)
        let askedWaiting = await slots.askedWaiting()
        XCTAssertEqual(askedWaiting, 0)
    }

    // MARK: - Deadline

    /// A minute plus the response's time at a slot's share of a 16 KB/s link, 8 KB/s with the
    /// two slots, and never more than the session's cap, which a size that was not reported gets.
    /// A 5 MB attachment, which two transfers sharing a 200 kbit/s link need about 575 s for,
    /// gets more than that.
    ///
    /// Revert-check, one at a time: `AttachmentTransferDeadline.seconds(forByteSize:)` answering
    /// the cap for every size (the one-megabyte case), and its share not divided by the transfers
    /// (the one-megabyte and five-megabyte cases).
    func testDeadline_scalesWithSize_atASlotsShareOfTheLink_underTheSessionsCap() {
        let cap = NetworkConfig.attachmentTransferResourceTimeout
        XCTAssertEqual(AttachmentTransferDeadline.seconds(forByteSize: 0), cap)
        XCTAssertEqual(AttachmentTransferDeadline.seconds(forByteSize: -1), cap)
        XCTAssertEqual(AttachmentTransferDeadline.seconds(forByteSize: 1_048_576), 60 + 1.4 * 128, accuracy: 0.001)
        XCTAssertGreaterThan(AttachmentTransferDeadline.seconds(forByteSize: 5_000_000), 575)
        XCTAssertEqual(AttachmentTransferDeadline.seconds(forByteSize: 100_000_000), cap)
    }

    /// A transfer still running at its deadline is cancelled and the run throws
    /// `APIError.timeout`, at once, and a file it hands back late is removed.
    ///
    /// Revert-check, one at a time: the deadline child in `AttachmentTransferDeadline.run` (the
    /// run waits for the transfer), and the late file's removal there (the file stays).
    func testRun_pastTheDeadline_throwsATimeout_andRemovesALateFile() async throws {
        let late = FileManager.default.temporaryDirectory.appendingPathComponent("late-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: late) }
        let clock = ContinuousClock()

        var thrown: Error?
        let elapsed = await clock.measure {
            do {
                _ = try await AttachmentTransferDeadline.run(seconds: 0.05) {
                    // Ignores cancellation, as a transfer finishing its last write might.
                    usleep(300_000)
                    try Data("late".utf8).write(to: late)
                    return late
                }
            } catch {
                thrown = error
            }
        }

        guard case .timeout? = thrown as? APIError else {
            return XCTFail("expected APIError.timeout, got \(String(describing: thrown))")
        }
        XCTAssertLessThan(elapsed, .seconds(2))
        XCTAssertFalse(FileManager.default.fileExists(atPath: late.path))
    }

    /// A caller cancelled while the transfer finishes its last write, which no cancellation
    /// stops (the decode checks for none), ends with `CancellationError`, and the file that write
    /// handed back is removed.
    ///
    /// Revert-check: draining the other child and removing its file on the failure path of
    /// `AttachmentTransferDeadline.run` (the file stays).
    func testRun_callerCancelledDuringTheLastWrite_removesTheFileItHandsBack() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("tail-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        let started = AsyncFlag()
        let run = Task {
            try await AttachmentTransferDeadline.run(seconds: 60) {
                await started.set()
                // Ignores cancellation, as the decode at the end of a transfer does.
                usleep(300_000)
                try Data("decoded".utf8).write(to: file)
                return file
            }
        }
        try await waitUntil { await started.isSet }
        run.cancel()

        let outcome = await withSoftTimeout(seconds: 5) { await run.result }

        let result = try XCTUnwrap(outcome, "the cancelled run did not end")
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    /// A deadline that is not finite is none, and never traps converting to nanoseconds.
    ///
    /// HONEST SCOPE: the revert of the `isFinite` guard in `AttachmentTransferDeadline.run` was
    /// not run: it traps the test host, which takes the rest of the run with it.
    func testRun_infiniteDeadline_runsTheTransfer() async throws {
        let file = URL(fileURLWithPath: "/dev/null")

        let returned = try await AttachmentTransferDeadline.run(seconds: .infinity) { file }

        XCTAssertEqual(returned, file)
    }

    /// A caller cancelled during the transfer (a sign-out's drain) ends it at once: the transfer
    /// is a child task.
    ///
    /// Revert-check: the transfer run as an unstructured `Task` in `AttachmentTransferDeadline.run`
    /// (the run waits out the transfer's sleep).
    func testRun_callerCancelled_endsTheTransferAtOnce() async throws {
        let started = AsyncFlag()
        let run = Task {
            try await AttachmentTransferDeadline.run(seconds: 60) {
                await started.set()
                try await Task.sleep(nanoseconds: 30_000_000_000)
                return URL(fileURLWithPath: "/dev/null")
            }
        }
        try await waitUntil { await started.isSet }
        run.cancel()

        let outcome = await withSoftTimeout(seconds: 5) { await run.result }

        let result = try XCTUnwrap(outcome, "the cancelled run did not end")
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
    }

    // MARK: - Helpers

    private func waitUntil(
        timeout: TimeInterval = 5,
        pollIntervalNanoseconds: UInt64 = 5_000_000,
        _ condition: @escaping () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) {
            if Date() > deadline {
                XCTFail("condition not met within \(timeout) s")
                return
            }
            try await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
    }
}

private actor ServedOrder {
    private(set) var names: [String] = []
    var count: Int { names.count }
    func append(_ name: String) { names.append(name) }
}

private actor AsyncFlag {
    private(set) var isSet = false
    func set() { isSet = true }
}
