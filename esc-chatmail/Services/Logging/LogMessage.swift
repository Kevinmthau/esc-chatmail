import Foundation

/// The text of a warning or an error, which a Release build keeps in the unified
/// log (architecture review 2026-11, security-privacy#4, stage 2).
///
/// `Log.warning`, `Log.error`, `ScopedLogger.warning` and `ScopedLogger.error`
/// take this, not a `String`, so what a persisted line may hold is decided by
/// the compiler at every call: a literal, a number, a `Bool`, a value of a
/// `LogSafe` type, or a value under a label that says how it is reduced
/// (`hashed:`, `email:`, `address:`, `url:`, `error:`). Anything else is an
/// error at the call, a raw `String` included, unless it is passed through the
/// one escape, `unredacted:`, which `LogRedactionTests` fingerprints. Until
/// 2026-11-29 the rule was a convention checked by a source scan, which a call
/// shape or a variable name it did not know got past.
///
/// It renders as it interpolates and keeps only the finished text: a message
/// that read a managed object's property inside `perform` has read it there,
/// and nothing is evaluated later off its queue. The entry points still take
/// it as an autoclosure, so a line below the configured level builds nothing
/// (`LogLazyEvaluationTests`).
struct LogMessage: ExpressibleByStringInterpolation, Sendable {
    let rendered: String

    init(stringLiteral value: String) {
        rendered = value
    }

    init(stringInterpolation: StringInterpolation) {
        rendered = stringInterpolation.rendered
    }

    /// A finished `String` the caller vouches for. The one way a plain string
    /// reaches a persisted line, fingerprinted by `LogRedactionTests`.
    init(unredacted value: String) {
        rendered = value
    }

    struct StringInterpolation: StringInterpolationProtocol {
        fileprivate var rendered = ""

        init(literalCapacity: Int, interpolationCount: Int) {
            rendered.reserveCapacity(literalCapacity + interpolationCount * 8)
        }

        mutating func appendLiteral(_ literal: String) {
            rendered += literal
        }

        // MARK: Values that are safe as they are

        mutating func appendInterpolation<T: BinaryInteger>(_ value: T) {
            rendered += String(value)
        }

        mutating func appendInterpolation<T: BinaryFloatingPoint & LosslessStringConvertible>(_ value: T) {
            rendered += String(value)
        }

        mutating func appendInterpolation(_ value: Bool) {
            rendered += value ? "true" : "false"
        }

        mutating func appendInterpolation(_ value: some LogSafe) {
            rendered += value.logDescription
        }

        mutating func appendInterpolation(_ value: (some LogSafe)?) {
            rendered += value?.logDescription ?? "nil"
        }

        // MARK: Values reduced by a label

        /// A provider identifier (a Gmail message, thread or attachment ID, a
        /// file name made from one): `Log.hashIdentifier`.
        mutating func appendInterpolation(hashed value: String?) {
            rendered += Log.hashIdentifier(value)
        }

        /// `Log.redact(email:)`.
        mutating func appendInterpolation(email value: String?) {
            rendered += Log.redact(email: value)
        }

        /// `Log.redact(address:)`: a whole header value.
        mutating func appendInterpolation(address value: String?) {
            rendered += Log.redact(address: value)
        }

        /// `Log.redact(url:)`.
        mutating func appendInterpolation(url value: URL?) {
            rendered += Log.redact(url: value)
        }

        /// `Log.redact(url:)` of a string.
        mutating func appendInterpolation(url value: String?) {
            rendered += Log.redact(url: value)
        }

        /// `Log.redact(error:)`: the error's chain of types, domains and codes.
        mutating func appendInterpolation(error value: Error?) {
            rendered += Log.redact(error: value)
        }

        /// A value the caller vouches for: an app-made name, a fixed word, text
        /// already reduced. The escape `LogRedactionTests` fingerprints.
        mutating func appendInterpolation(unredacted value: String) {
            rendered += value
        }
    }
}

/// A type whose description may go into a persisted log line as it is: one
/// whose every value the app defines (an enum of fixed cases, a UUID the app
/// made, a number with a unit). Never a type that can hold the user's mail,
/// an address, a name, a URL or an identifier Gmail assigned.
protocol LogSafe {
    var logDescription: String { get }
}

extension LogSafe where Self: RawRepresentable, RawValue == String {
    var logDescription: String { rawValue }
}

extension UUID: LogSafe {
    var logDescription: String { uuidString }
}
