import Foundation

/// A utility for managing async tasks in ViewModels.
///
/// Handles the common pattern of cancelling previous tasks before starting new ones,
/// preventing orphaned tasks during rapid state changes.
///
/// Usage:
/// ```swift
/// @MainActor
/// final class MyViewModel: ObservableObject {
///     private let taskManager = ViewModelTaskManager()
///
///     func load() {
///         taskManager.run("load") { [weak self] in
///             await self?.performLoad()
///         }
///     }
///
///     func cleanup() {
///         taskManager.cancelAll()
///     }
/// }
/// ```
@MainActor
final class ViewModelTaskManager {
    private struct ManagedTask {
        let id: UUID
        let task: Task<Void, Never>
    }

    private var tasks: [String: ManagedTask] = [:]

#if DEBUG
    var taskCleanupAttemptObserver: ((String) -> Void)?

    /// Lets tests join the worker instead of polling side effects at a higher
    /// priority. Awaiting its value also waits for managed-task cleanup.
    func waitForCompletion(of key: String) async {
        let task = tasks[key]?.task
        await task?.value
    }
#endif

    /// Runs an async operation, cancelling any existing task with the same key.
    ///
    /// - Parameters:
    ///   - key: Unique identifier for this task type
    ///   - priority: Task priority (default: nil, inherits from current context)
    ///   - operation: The async operation to perform
    func run(_ key: String, priority: TaskPriority? = nil, operation: @escaping () async -> Void) {
        tasks[key]?.task.cancel()

        let taskID = UUID()
        let task = Task(priority: priority) { [weak self] in
            await operation()
            await MainActor.run {
                self?.clearTaskIfCurrent(key: key, id: taskID)
            }
        }
        tasks[key] = ManagedTask(id: taskID, task: task)
    }

    /// Runs a detached async operation, cancelling any existing task with the same key.
    ///
    /// Use this for operations that should run without inheriting the current actor context.
    ///
    /// - Parameters:
    ///   - key: Unique identifier for this task type
    ///   - operation: The async operation to perform
    func runDetached(_ key: String, operation: @Sendable @escaping () async -> Void) {
        tasks[key]?.task.cancel()

        let taskID = UUID()
        weak let weakSelf = self
        let task = Task.detached {
            await operation()
            await MainActor.run {
                weakSelf?.clearTaskIfCurrent(key: key, id: taskID)
            }
        }
        tasks[key] = ManagedTask(id: taskID, task: task)
    }

    /// The task running under `key`, for a caller that waits for it. A caller that must stop
    /// when it is cancelled waits through `awaitValueUnlessCancelled`, never a bare
    /// `await task.value`, which waits for the task to end whatever happens to its caller.
    func task(for key: String) -> Task<Void, Never>? {
        tasks[key]?.task
    }

    /// Whether a task with this key is scheduled or running: set by `run` and
    /// `runDetached`, cleared once its operation has returned or it was cancelled
    /// through `cancel` or `cancelAll`. A task `run` replaced is cancelled and
    /// leaves the key to its replacement.
    func hasTask(_ key: String) -> Bool {
        tasks[key] != nil
    }

    /// Cancels the task with the specified key.
    ///
    /// - Parameter key: The task key to cancel
    func cancel(_ key: String) {
        tasks[key]?.task.cancel()
        tasks[key] = nil
    }

    /// Cancels all managed tasks.
    ///
    /// Call this in view/ViewModel cleanup (e.g., onDisappear, deinit).
    func cancelAll(except preservedKeys: Set<String> = []) {
        let keysToCancel = tasks.keys.filter { !preservedKeys.contains($0) }
        for key in keysToCancel {
            tasks[key]?.task.cancel()
            tasks[key] = nil
        }
    }

    private func clearTaskIfCurrent(key: String, id: UUID) {
#if DEBUG
        taskCleanupAttemptObserver?(key)
#endif

        guard tasks[key]?.id == id else {
            return
        }

        tasks.removeValue(forKey: key)
    }
}
