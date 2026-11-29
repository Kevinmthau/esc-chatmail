import CoreData
import Foundation

/// A `StorageDependencies.saveIfNeeded` for code that calls it off the main actor
/// (`ConversationLaunchRepairCoordinator.saveOffMainActor`): it counts saves and the ones made
/// on the main thread, can fail them, can run a hook just before one (every save's, or the
/// next one's alone), and can hold one until the test lets it go.
///
/// Built in a type with no actor isolation, never as a closure in a `@MainActor` suite: such a
/// closure is the main actor's, and the code under test calls it off it.
///
/// `@unchecked Sendable`: every access to the mutable state takes `lock`; `stack` is immutable
/// and saves on the context's own queue; the semaphore is thread-safe.
final class LockedSaveSeam: @unchecked Sendable {
    /// How long a held save waits for `releaseHeldSave()` before it goes on by itself, so a
    /// save made on the main thread (a reverted fix) stalls the test rather than hanging it.
    static let holdTimeout: TimeInterval = 10

    private let stack: TestCoreDataStack
    private let lock = NSLock()
    private let release = DispatchSemaphore(value: 0)
    private var attempts = 0
    private var mainThreadAttempts = 0
    private var firstFailingAttempt: Int?
    private var failsEverySave = false
    private var heldAttempt: Int?
    private var holding = false
    private var beforeSave: (@Sendable () -> Void)?
    private var beforeNextSave: (@Sendable () -> Void)?

    init(stack: TestCoreDataStack) {
        self.stack = stack
    }

    var attemptCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return attempts
    }

    var mainThreadAttemptCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return mainThreadAttempts
    }

    /// True while the held save waits for `releaseHeldSave()`.
    var isHoldingSave: Bool {
        lock.lock()
        defer { lock.unlock() }
        return holding
    }

    /// Every save from the `attempt`th on (counted from 1) fails without saving.
    func failSaves(fromAttempt attempt: Int) {
        lock.lock()
        firstFailingAttempt = attempt
        lock.unlock()
    }

    /// While `fails` holds, every save fails without saving.
    func setFailsSaves(_ fails: Bool) {
        lock.lock()
        failsEverySave = fails
        lock.unlock()
    }

    /// The `attempt`th save (counted from 1) waits for `releaseHeldSave()` before it saves.
    func holdSave(attempt: Int) {
        lock.lock()
        heldAttempt = attempt
        lock.unlock()
    }

    func releaseHeldSave() {
        release.signal()
    }

    /// Runs on the saving thread before each save, after it is counted.
    func setBeforeSave(_ hook: (@Sendable () -> Void)?) {
        lock.lock()
        beforeSave = hook
        lock.unlock()
    }

    /// Runs on the saving thread before the next save alone, after `setBeforeSave`'s hook.
    func runBeforeNextSave(_ hook: @escaping @Sendable () -> Void) {
        lock.lock()
        beforeNextSave = hook
        lock.unlock()
    }

    func makeSave() -> (NSManagedObjectContext) -> Bool {
        { [self] context in save(context) }
    }

    private func save(_ context: NSManagedObjectContext) -> Bool {
        lock.lock()
        attempts += 1
        let attempt = attempts
        if Thread.isMainThread {
            mainThreadAttempts += 1
        }
        let fails = failsEverySave || (firstFailingAttempt.map { attempt >= $0 } ?? false)
        let holds = heldAttempt == attempt
        if holds {
            holding = true
        }
        let hook = beforeSave
        let nextHook = beforeNextSave
        beforeNextSave = nil
        lock.unlock()

        hook?()
        nextHook?()
        if holds {
            _ = release.wait(timeout: .now() + Self.holdTimeout)
            lock.lock()
            holding = false
            lock.unlock()
        }
        return fails ? false : stack.saveIfNeeded(context: context)
    }
}
