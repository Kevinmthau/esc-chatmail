import Foundation

/// The two transfers of received attachments that may run at a time (`AttachmentDownloader`;
/// architecture review 2026-11, attachments-storage-disk#2). Each chat view starts a download
/// as its attachment appears, so opening a chat of forty photos started forty transfers sharing
/// one link, each still under its own deadline, and on a slow link all of them could time out
/// where two at a time would each have finished.
///
/// A transfer waits for a slot by its priority: `asked`, a person asking for the attachment (a
/// tap on Quick Look, Retry, a forward, the Mac's Open or Save, the reader's `cid:` loads),
/// before `shown`, a view drawing it. Asked waits are served oldest first and shown waits newest
/// first. A shown wait seen again moves to the newest position. A wait asked for
/// again with `asked` while it is queued as `shown` is moved forward (`promote`).
///
/// A wait ends when its task is cancelled: `acquire` then throws `CancellationError` and holds
/// no slot. That is how a sign-out's drain (`AttachmentDownloader.cancelAndAwaitAllDownloads`)
/// ends the queued downloads it cancels; a wait that did not end would hold the drain, and the
/// auth-transition gate with it. The caller holds a slot only around the transfer itself and
/// gives it back on every path: never across a wait for another download of the same
/// attachment, or across the synthesized-inline recovery, which teardown also drains.
actor AttachmentDownloadSlots {
    enum Priority: Sendable {
        /// A person asked for this attachment.
        case asked
        /// A view is drawing this attachment.
        case shown
    }

    private struct Waiter {
        let ticket: UUID
        var priority: Priority
        let continuation: CheckedContinuation<Void, Error>
    }

    /// How many transfers run at once in the app.
    static let defaultCapacity = 2

    /// How many transfers run at once here, which a transfer's deadline shares the link by.
    nonisolated let capacity: Int
    private var inUse = 0
    private var waiters: [Waiter] = []
    /// The tickets `reserveTicket` gave out whose wait has not reached `acquire` yet, each with
    /// whether `promote` asked for it meanwhile: that wait is served as `asked`. An entry lives
    /// from its reservation to its `acquire`, which the caller asks for at once, so a promote
    /// that comes after the wait ended (granted, withdrawn or drained) finds nothing and is
    /// dropped. Until 2026-11-29 a promote that found no wait kept its ticket in a set for good,
    /// whichever side of the wait it came on.
    private var reservedTickets: [UUID: Bool] = [:]
    /// Runs at the start of `promote`, where a test widens the window; nil in the app, which then
    /// leaves the actor nowhere in `promote`.
    private let beforePromote: (@Sendable () async -> Void)?

    init(capacity: Int = defaultCapacity, beforePromote: (@Sendable () async -> Void)? = nil) {
        self.capacity = max(1, capacity)
        self.beforePromote = beforePromote
    }

    /// A ticket for the wait the caller asks for next with `acquire`, to be published to whoever
    /// may promote it meanwhile.
    func reserveTicket() -> UUID {
        let ticket = UUID()
        reservedTickets[ticket] = false
        return ticket
    }

    /// Returns holding a slot, which the caller gives back with `release()`, or throws
    /// `CancellationError` holding none. Ends `ticket`'s reservation, whichever it does.
    func acquire(_ priority: Priority, ticket: UUID = UUID()) async throws {
        let wasPromoted = reservedTickets.removeValue(forKey: ticket) ?? false
        let priority: Priority = wasPromoted ? .asked : priority
        try Task.checkCancellation()
        if inUse < capacity, waiters.isEmpty {
            inUse += 1
            return
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                // Runs synchronously on this actor, so the cancellation hop below can only
                // arrive after the waiter is installed. A cancellation from before is seen here.
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiters.append(Waiter(ticket: ticket, priority: priority, continuation: continuation))
            }
        } onCancel: {
            Task { await self.withdraw(ticket) }
        }
    }

    /// Gives a slot back. A waiting transfer takes it at once, the first `asked` one before any
    /// `shown` one.
    func release() {
        let next = waiters.firstIndex { $0.priority == .asked } ?? waiters.indices.last
        guard let next else {
            inUse = max(0, inUse - 1)
            return
        }
        waiters.remove(at: next).continuation.resume()
    }

    /// Makes a queued shown wait the most recently seen; asked and ended waits stay put.
    func touch(_ ticket: UUID) {
        guard let index = waiters.firstIndex(where: { $0.ticket == ticket && $0.priority == .shown }) else { return }
        waiters.append(waiters.remove(at: index))
    }

    /// Moves a queued `shown` wait up to `asked`: a person asked for an attachment a view had
    /// already queued.
    func promote(_ ticket: UUID) async {
        if let beforePromote {
            await beforePromote()
        }
        if let index = waiters.firstIndex(where: { $0.ticket == ticket }) {
            waiters[index].priority = .asked
        } else if reservedTickets[ticket] != nil {
            // Reserved and not queued yet: its wait, when it comes, is served as `asked`.
            reservedTickets[ticket] = true
        }
        // Otherwise its wait has ended: nothing is left to move forward.
    }

    /// How many reservations have not reached `acquire`, for tests.
    func reservationCount() -> Int {
        reservedTickets.count
    }

    /// How many waits are queued as `asked`, for tests.
    func askedWaiting() -> Int {
        waiters.filter { $0.priority == .asked }.count
    }

    /// How many transfers hold a slot and how many wait, for tests.
    func occupancy() -> (inUse: Int, waiting: Int) {
        (inUse, waiters.count)
    }

    private func withdraw(_ ticket: UUID) {
        // A ticket no longer queued was given its slot first: its caller holds it and gives it
        // back as any holder does.
        guard let index = waiters.firstIndex(where: { $0.ticket == ticket }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}
