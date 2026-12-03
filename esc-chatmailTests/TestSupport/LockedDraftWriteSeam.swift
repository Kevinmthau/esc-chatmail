import CoreData
import Foundation

/// The hook a write made through `ViewContextMergingWriter` runs just before it saves (a draft
/// save's, `ChatViewModel.offMainReplyDraftWillSave`; a composer file's,
/// `DraftAttachmentRowWriter`'s `willSave`; an optimistic graph's,
/// `GmailSendService.offMainGraphWillSave`): it counts those saves and the ones made on the main
/// thread, and can hold one until the test lets it go. A held save waits at most
/// `holdTimeout`, so a reverted fix stalls a test rather than hanging it.
///
/// Built in a type with no actor isolation, never as a closure in the `@MainActor` suite: such
/// a closure is the main actor's, and the writer calls it off it (as `LockedSaveSeam`).
///
/// `@unchecked Sendable`: every access to the mutable state takes `lock`; the semaphore is
/// thread-safe.
final class LockedDraftWriteSeam: @unchecked Sendable {
    static let holdTimeout: TimeInterval = 10

    private let lock = NSLock()
    private let release = DispatchSemaphore(value: 0)
    private var attempts = 0
    private var mainThreadAttempts = 0
    private var heldAttempt: Int?
    private var holding = false

    var attemptCount: Int {
        lock.withLock { attempts }
    }

    var mainThreadAttemptCount: Int {
        lock.withLock { mainThreadAttempts }
    }

    /// True while the held save waits for `releaseHeldSave()`.
    var isHoldingSave: Bool {
        lock.withLock { holding }
    }

    /// The `attempt`th save (counted from 1) waits for `releaseHeldSave()` before it saves.
    func holdSave(attempt: Int) {
        lock.withLock { heldAttempt = attempt }
    }

    func releaseHeldSave() {
        lock.withLock {
            guard holding else { return }
            release.signal()
        }
    }

    var hook: @Sendable (NSManagedObjectContext) -> Void {
        { [self] _ in willSave() }
    }

    private func willSave() {
        let holds: Bool = lock.withLock {
            attempts += 1
            if Thread.isMainThread {
                mainThreadAttempts += 1
            }
            let holds = heldAttempt == attempts
            if holds {
                holding = true
            }
            return holds
        }
        guard holds else { return }
        _ = release.wait(timeout: .now() + Self.holdTimeout)
        lock.withLock { holding = false }
    }
}
