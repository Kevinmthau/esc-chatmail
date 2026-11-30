import Foundation

/// Protocol for types that perform periodic cleanup
protocol PeriodicCleanupHandler: AnyObject, Sendable {
    /// Performs cleanup operation
    func performCleanup() async
}

/// Encapsulates a periodic cleanup task pattern used by disk caches.
/// Handles the Task lifecycle including sleep, cleanup invocation, and cancellation.
///
/// Usage in an actor:
/// ```
/// actor MyCache: PeriodicCleanupHandler {
///     private let cleanupTask = PeriodicCleanupTask()
///
///     private init() {
///         Task { await cleanupTask.start(handler: self, interval: .hours(1)) }
///     }
///
///     func performCleanup() async {
///         // Cleanup logic
///     }
/// }
/// ```
///
/// `@unchecked Sendable`: `task`, `handler` and `generation` are read and written under `lock`,
/// so `start` may be called again, which cancels the task it replaces, and `cancel` from
/// anywhere. Until 2026-11-29 none was locked, which held only while `start` was called once,
/// before anything else touched the object, and `cancel` only from `deinit` (architecture review
/// 2026-11, concurrency-model#6). The cleanup `Task` reads `handler` through the lock, and only
/// while the start that made it is the current one (`handler(forLoopStartedAs:)`): a replaced
/// loop that had just woken from its sleep when the next `start` cancelled it would otherwise
/// run one cleanup against the new handler. It never reads `task`.
final class PeriodicCleanupTask: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private weak var handler: (any PeriodicCleanupHandler)?
    /// Moves at every `start` and `cancel`, so a loop can tell it was replaced.
    private var generation: UInt64 = 0

    /// Common cleanup intervals
    enum Interval {
        case minutes(_ minutes: Int)
        case hours(_ hours: Int)

        var nanoseconds: UInt64 {
            switch self {
            case .minutes(let m):
                return UInt64(m) * 60 * 1_000_000_000
            case .hours(let h):
                return UInt64(h) * 60 * 60 * 1_000_000_000
            }
        }
    }

    init() {}

    /// Starts the periodic cleanup task, cancelling the one an earlier call started.
    /// - Parameters:
    ///   - handler: The handler that performs cleanup
    ///   - interval: The interval between cleanup operations
    ///   - runImmediately: Whether to run cleanup immediately before starting the periodic loop
    /// - Returns: The task started, for a test to watch.
    @discardableResult
    func start(
        handler: any PeriodicCleanupHandler,
        interval: Interval,
        runImmediately: Bool = true
    ) -> Task<Void, Never> {
        let (started, replaced): (Task<Void, Never>, Task<Void, Never>?) = lock.withLock {
            let replaced = task
            generation &+= 1
            let startedAs = generation
            // Written before the task is made, which reads it.
            self.handler = handler
            let started = Task { [weak self] in
                // Optional initial cleanup
                if runImmediately {
                    await handler.performCleanup()
                }

                // Periodic cleanup loop
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(nanoseconds: interval.nanoseconds)
                        await self?.handler(forLoopStartedAs: startedAs)?.performCleanup()
                    } catch {
                        // Task was cancelled
                        break
                    }
                }
            }
            task = started
            return (started, replaced)
        }
        replaced?.cancel()
        return started
    }

    /// Cancels the periodic cleanup task
    func cancel() {
        let cancelled: Task<Void, Never>? = lock.withLock {
            let cancelled = task
            generation &+= 1
            task = nil
            handler = nil
            return cancelled
        }
        cancelled?.cancel()
    }

    /// The handler, for the loop the start numbered `generation` made, while that start is the
    /// current one; nil once a later `start` or a `cancel` has replaced it. Internal for tests.
    func handler(forLoopStartedAs generation: UInt64) -> (any PeriodicCleanupHandler)? {
        lock.withLock { self.generation == generation ? handler : nil }
    }

    /// The number of the current start, for tests.
    var currentGeneration: UInt64 {
        lock.withLock { generation }
    }

    deinit {
        cancel()
    }
}
