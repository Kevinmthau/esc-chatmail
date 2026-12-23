import XCTest

extension XCTestCase {

    /// Keeps the calling thread busy until `condition` holds or `timeout`
    /// elapses, and returns whether it held. Called on the main thread from
    /// a `@MainActor` test, nothing queued for the main actor runs
    /// meanwhile: that is how a test shows that some work finishes without
    /// the main actor's help, as it must while a screen is laying out.
    ///
    /// Not a way to wait in general. `condition` must be safe to read from
    /// this thread while other threads change what it reads.
    func holdThisThread(until condition: () -> Bool, timeout: TimeInterval = 5.0) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return false }
            usleep(2_000)
        }
        return true
    }

    /// Polls `condition` until it holds or `timeout` elapses, and returns whether it held:
    /// the shared wait for a suite that cannot await the task of the work it waits for.
    ///
    /// The condition is asked first, then once more after the deadline. A loop that tested
    /// the deadline before the condition, with no last check, failed a condition that
    /// already held whenever a stalled runner woke the test after its deadline; the private
    /// copies of this loop had that fault fixed in 33 places at once (2026-10-20), and one
    /// written since had it again. The condition runs on the caller's actor (`isolation`),
    /// as it did in each suite's private copy, so a `@MainActor` test reads main-actor state
    /// in it directly.
    ///
    /// The default bound is generous on purpose: a passing test returns as soon as the
    /// condition holds, and CI's runners stall for seconds at a time. Pass a shorter
    /// `timeout` only where the bound itself is what the test asserts.
    ///
    /// Assert the answer, with what was waited for: `XCTAssertTrue(held, "the cache stored…")`.
    func pollUntil(
        timeout: TimeInterval = 30,
        pollIntervalNanoseconds: UInt64 = 5_000_000,
        isolation: isolated (any Actor)? = #isolation,
        _ condition: () async throws -> Bool
    ) async rethrows -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try await condition() { return true }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
        return try await condition()
    }

    /// Waits for an async operation to complete within a timeout.
    /// - Parameters:
    ///   - timeout: Maximum time to wait (default: 5 seconds)
    ///   - description: Description for the expectation
    ///   - operation: The async operation to execute
    func waitForAsync(
        timeout: TimeInterval = 5.0,
        description: String = "Async operation",
        _ operation: @escaping () async throws -> Void
    ) rethrows {
        let expectation = expectation(description: description)

        Task {
            do {
                try await operation()
                expectation.fulfill()
            } catch {
                XCTFail("Async operation failed with error: \(error)")
                expectation.fulfill()
            }
        }

        wait(for: [expectation], timeout: timeout)
    }

    /// Waits for an async operation that returns a value.
    /// - Parameters:
    ///   - timeout: Maximum time to wait (default: 5 seconds)
    ///   - description: Description for the expectation
    ///   - operation: The async operation to execute
    /// - Returns: The result of the async operation
    func waitForAsyncResult<T>(
        timeout: TimeInterval = 5.0,
        description: String = "Async operation",
        _ operation: @escaping () async throws -> T
    ) throws -> T {
        let expectation = expectation(description: description)
        var result: Result<T, Error>?

        Task {
            do {
                let value = try await operation()
                result = .success(value)
            } catch {
                result = .failure(error)
            }
            expectation.fulfill()
        }

        wait(for: [expectation], timeout: timeout)

        switch result {
        case .success(let value):
            return value
        case .failure(let error):
            throw error
        case .none:
            throw XCTestError(.timeoutWhileWaiting)
        }
    }

    /// Asserts that an async operation throws an error of a specific type.
    /// - Parameters:
    ///   - errorType: The expected error type
    ///   - timeout: Maximum time to wait (default: 5 seconds)
    ///   - message: Optional failure message
    ///   - operation: The async operation expected to throw
    func assertAsyncThrows<E: Error>(
        _ errorType: E.Type,
        timeout: TimeInterval = 5.0,
        message: String = "",
        _ operation: @escaping () async throws -> Void
    ) {
        let expectation = expectation(description: "Expected error of type \(errorType)")

        Task {
            do {
                try await operation()
                XCTFail("Expected error of type \(errorType) but operation succeeded. \(message)")
            } catch {
                XCTAssertTrue(error is E, "Expected error of type \(errorType) but got \(type(of: error)). \(message)")
            }
            expectation.fulfill()
        }

        wait(for: [expectation], timeout: timeout)
    }

    /// Measures an async operation using XCTest performance metrics.
    /// Keeps the call sites concise for service-level async benchmarks.
    ///
    /// The operation is `@MainActor`: the measured paths (list open, chat
    /// thread open, bubble and HTML loading) are main-actor paths in
    /// production, and their `NSManagedObjectContext` is the main-queue view
    /// context, which only the main actor may touch directly. A non-isolated
    /// operation ran on a cooperative thread, so every context access inside
    /// it was off-queue. `wait(for:)` below spins the main run loop, which
    /// drains the main actor, so the measured task still runs to completion.
    func measureAsync(
        metrics: [XCTMetric],
        options: XCTMeasureOptions,
        timeout: TimeInterval = 10.0,
        _ operation: @escaping @MainActor () async throws -> Void
    ) {
        measure(metrics: metrics, options: options) {
            let expectation = expectation(description: "Measured async operation")
            var operationError: Error?

            Task { @MainActor in
                do {
                    try await operation()
                } catch {
                    operationError = error
                }
                expectation.fulfill()
            }

            wait(for: [expectation], timeout: timeout)

            if let operationError {
                XCTFail("Measured async operation failed with error: \(operationError)")
            }
        }
    }
}
