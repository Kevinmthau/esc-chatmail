import Foundation

// MARK: - Scoped Logger

/// A logger scoped to a specific category for cleaner usage within a class
struct ScopedLogger {
    let category: LogCategory

    func debug(_ message: @autoclosure () -> String, file: String = #file, line: Int = #line) {
        Log.debug(message(), category: category, file: file, line: line)
    }

    func info(_ message: @autoclosure () -> String, file: String = #file, line: Int = #line) {
        Log.info(message(), category: category, file: file, line: line)
    }

    func warning(_ message: @autoclosure () -> LogMessage, file: String = #file, line: Int = #line) {
        Log.warning(message(), category: category, file: file, line: line)
    }

    func error(_ message: @autoclosure () -> LogMessage, error: Error? = nil, file: String = #file, line: Int = #line) {
        Log.error(message(), category: category, error: error, file: file, line: line)
    }
}

extension LogCategory {
    /// Get a scoped logger for this category
    var logger: ScopedLogger {
        ScopedLogger(category: self)
    }
}
