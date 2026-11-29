import Foundation

/// Holds background time while the foreground migrates the store (architecture review
/// 2026-11, coredata-stack#3 step 5): UIKit background time on iOS
/// (`UIKitStoreUpdateBackgroundTimeProvider`), and on the Mac a `ProcessInfo` activity that
/// turns sudden and automatic termination off (`MacStoreUpdateBackgroundTimeProvider`),
/// beside the quit hold, which waits for it as it waits for sends and reply drafts
/// (`AppTerminationWait`). A load in progress cannot be interrupted, so the grant is all
/// there is: a user who leaves the app at the start of a long migration gets the rest of it.
///
/// An expiration ends the grant at once and awaits nothing: Core Data's add has no way to be
/// stopped, and UIKit kills a process that holds an expired grant. What a kill part-way
/// leaves is in `docs/scalability-review.md`'s migration note.
///
/// It only holds and counts. Nothing here touches the store.
@MainActor
final class StoreUpdateBackgroundTime {
    static let shared = StoreUpdateBackgroundTime(provider: PlatformStoreUpdateBackgroundTimeProvider())

    private let provider: any StoreUpdateBackgroundTimeProviding
    private var activeGrants: [UUID: @MainActor () -> Void] = [:]
    private var idleWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    init(provider: any StoreUpdateBackgroundTimeProviding) {
        self.provider = provider
    }

    /// Begins the shared instance's hold; the closure it returns ends it.
    static func begin() -> @MainActor () -> Void {
        shared.begin()
    }

    /// Asks the platform for background time and counts the update as in flight until the
    /// returned closure is called, or the grant expires. The closure may be called more than
    /// once; only the first ends anything.
    func begin() -> @MainActor () -> Void {
        let id = UUID()
        let endPlatformGrant = provider.begin(onExpiration: { [weak self] in
            self?.end(id, expired: true)
        })
        activeGrants[id] = endPlatformGrant
        return { [weak self] in
            self?.end(id, expired: false)
        }
    }

    var isUpdating: Bool {
        !activeGrants.isEmpty
    }

    /// Waits until no update holds time, without touching it. Returns early when the calling
    /// task is cancelled, which is how the quit's deadline ends the wait. Modelled on
    /// `ReplyDraftWriteTracker.waitUntilIdle()`.
    func waitUntilIdle() async {
        guard isUpdating else { return }

        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if !isUpdating || Task.isCancelled {
                    continuation.resume()
                } else {
                    idleWaiters[waiterID] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.idleWaiters.removeValue(forKey: waiterID)?.resume()
            }
        }
    }

    /// Internal (not private) only so tests can tell when a waiter is waiting.
    var idleWaiterCount: Int {
        idleWaiters.count
    }

    private func end(_ id: UUID, expired: Bool) {
        guard let endPlatformGrant = activeGrants.removeValue(forKey: id) else { return }
        if expired {
            Log.warning("Background time for the mailbox update expired before it finished", category: .coreData)
        }
        endPlatformGrant()
        guard activeGrants.isEmpty else { return }
        let waiters = Array(idleWaiters.values)
        idleWaiters.removeAll(keepingCapacity: false)
        waiters.forEach { $0.resume() }
    }
}
