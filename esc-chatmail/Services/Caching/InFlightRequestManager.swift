import Foundation

/// Manages in-flight async requests to prevent duplicate operations for the same key.
/// When multiple callers request the same key simultaneously, they all receive the result
/// from a single operation instead of triggering duplicate work.
actor InFlightRequestManager<Key: Hashable & Sendable, Value: Sendable> {

    // MARK: - Properties

    private var inFlightRequests: [Key: Task<Value?, Never>] = [:]

    /// Number of calls that joined an already in-flight task instead of
    /// starting their own operation. Lets tests observe that a concurrent
    /// caller actually deduplicated rather than racing the first caller's
    /// completion.
    private(set) var joinedExistingCount = 0

    // MARK: - Public API

    /// Executes an operation with deduplication.
    /// If a request for the same key is already in progress, waits for and returns that result.
    /// Otherwise, starts a new operation.
    ///
    /// - Parameters:
    ///   - key: The unique identifier for this request
    ///   - operation: The async operation to perform if no request is in flight
    /// - Returns: The result of the operation (may be nil)
    func deduplicated(
        key: Key,
        operation: @escaping @Sendable () async -> Value?
    ) async -> Value? {
        // If there's already a request in flight, wait for it
        if let existingTask = inFlightRequests[key] {
            joinedExistingCount += 1
            return await existingTask.value
        }

        // Start a new request
        let task = Task<Value?, Never> {
            await operation()
        }

        inFlightRequests[key] = task

        let result = await task.value

        // Clean up
        inFlightRequests[key] = nil

        return result
    }

    /// Checks if a request is currently in progress for the given key
    func isInFlight(_ key: Key) -> Bool {
        inFlightRequests[key] != nil
    }

    /// Returns the number of requests currently in flight
    func inFlightCount() -> Int {
        inFlightRequests.count
    }
}
