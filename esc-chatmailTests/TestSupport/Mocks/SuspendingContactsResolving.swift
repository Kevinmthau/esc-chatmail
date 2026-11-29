import Foundation
@testable import esc_chatmail

/// An address book that knows nobody, and holds its first lookup until the test releases it
/// (`releaseFirstLookup`), answering every later one at once. A participant load is then
/// parked after its read of the participants and before its store, and a second load can run
/// to its end meanwhile. `waitUntilFirstLookupStarts` returns once the first lookup is held.
actor SuspendingContactsResolving: ContactsResolving {
    private var firstLookupStarted = false
    private var firstLookupReleased = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var lookupCount = 0

    func ensureAuthorization() async throws {}

    func lookup(email: String) async -> ContactMatch? {
        lookupCount += 1
        guard lookupCount == 1 else { return nil }

        firstLookupStarted = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
        if !firstLookupReleased {
            await withCheckedContinuation { continuation in
                releaseWaiters.append(continuation)
            }
        }
        return nil
    }

    func prewarm(emails: [String]) async {}

    func waitUntilFirstLookupStarts() async {
        guard !firstLookupStarted else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func releaseFirstLookup() {
        firstLookupReleased = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}
