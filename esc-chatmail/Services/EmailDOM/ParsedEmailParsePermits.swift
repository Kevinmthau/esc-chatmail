import Foundation

/// How many `ParsedEmailProvider` parses run at once, and which waits next: the newest
/// (architecture review 2026-11, caching-memory#4, chat-transcript-ui#5). Newest first because
/// the parses waiting longest are mostly for rows a reader has already scrolled past. It is no
/// strict order of what is on screen: as a chat opens, rows the list realizes after the first
/// visible ones are served before them, which delays those by the parses queued after them, at
/// most a screen's worth. Each parse is a whole SwiftSoup document of a sender's HTML, so the
/// limit also bounds how many such trees are in memory at once, which the provider's actor
/// bounded at one before.
///
/// A waiter whose task is cancelled leaves the queue and is answered `false`, holding nothing;
/// a holder must `release()` exactly once after an answer of `true`.
///
/// `@unchecked Sendable`: `lock` guards `available`, `waiters` and `nextWaiterID`, and every
/// continuation is resumed outside it.
final class ParsedEmailParsePermits: @unchecked Sendable {
    private struct Waiter {
        let id: UInt64
        let continuation: CheckedContinuation<Bool, Never>
    }

    private let lock = NSLock()
    private var available: Int
    private var waiters: [Waiter] = []
    private var nextWaiterID: UInt64 = 0

    init(count: Int) {
        available = max(1, count)
    }

    /// Waits for a permit. True when one is held, false when the task was cancelled first.
    func acquire() async -> Bool {
        let id = lock.withLock { () -> UInt64 in
            nextWaiterID &+= 1
            return nextWaiterID
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(returning: false)
                } else if available > 0 {
                    available -= 1
                    lock.unlock()
                    continuation.resume(returning: true)
                } else {
                    waiters.append(Waiter(id: id, continuation: continuation))
                    lock.unlock()
                }
            }
        } onCancel: {
            lock.lock()
            guard let index = waiters.firstIndex(where: { $0.id == id }) else {
                lock.unlock()
                return
            }
            let waiter = waiters.remove(at: index)
            lock.unlock()
            waiter.continuation.resume(returning: false)
        }
    }

    /// Gives a permit back, to the newest waiter if there is one.
    func release() {
        lock.lock()
        guard let newest = waiters.popLast() else {
            available += 1
            lock.unlock()
            return
        }
        lock.unlock()
        newest.continuation.resume(returning: true)
    }

#if DEBUG
    var debugWaiterCount: Int {
        lock.withLock { waiters.count }
    }

    var debugAvailableCount: Int {
        lock.withLock { available }
    }
#endif
}
