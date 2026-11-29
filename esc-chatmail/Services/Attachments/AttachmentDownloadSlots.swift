import Foundation

/// The two transfers of received attachments that may run at a time (`AttachmentDownloader`;
/// architecture review 2026-11, attachments-storage-disk#2). Each chat view starts a download
/// as its attachment appears, so opening a chat of forty photos started forty transfers sharing
/// one link, each still under its own deadline, and on a slow link all of them could time out
/// where two at a time would each have finished.
///
/// A transfer waits for a slot by its priority: `asked`, a person asking for the attachment (a
/// tap on Quick Look, Retry, a forward, the Mac's Open or Save, the reader's `cid:` loads),
/// before `shown`, a view drawing it, and first come first served within each. A wait asked for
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

    private let capacity: Int
    private var inUse = 0
    private var waiters: [Waiter] = []
    /// Tickets asked to move forward before their wait reached this actor: the wait, when it
    /// comes, is served as `asked`.
    private var promotedTickets: Set<UUID> = []
    /// Runs at the start of `promote`; a test widens the window there with it.
    private let beforePromote: @Sendable () async -> Void

    init(capacity: Int = defaultCapacity, beforePromote: @escaping @Sendable () async -> Void = {}) {
        self.capacity = max(1, capacity)
        self.beforePromote = beforePromote
    }

    /// Returns holding a slot, which the caller gives back with `release()`, or throws
    /// `CancellationError` holding none.
    func acquire(_ priority: Priority, ticket: UUID = UUID()) async throws {
        let priority: Priority = promotedTickets.remove(ticket) == nil ? priority : .asked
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
        let next = waiters.firstIndex { $0.priority == .asked } ?? waiters.indices.first
        guard let next else {
            inUse = max(0, inUse - 1)
            return
        }
        waiters.remove(at: next).continuation.resume()
    }

    /// Moves a queued `shown` wait up to `asked`: a person asked for an attachment a view had
    /// already queued.
    func promote(_ ticket: UUID) async {
        await beforePromote()
        guard let index = waiters.firstIndex(where: { $0.ticket == ticket }) else {
            // Not queued yet: its wait, when it comes, is served as `asked`.
            promotedTickets.insert(ticket)
            return
        }
        waiters[index].priority = .asked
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
