import XCTest
@testable import esc_chatmail

/// `LogMessage`, the type of a persisted log line's text (architecture review 2026-11,
/// security-privacy#4, stage 2). What it refuses is the compiler's to check: a raw `String`
/// interpolated into a warning does not build. These pin what it renders and that the entry
/// points take it.
final class LogMessageTests: XCTestCase {
    /// Each label renders exactly what its `Log.redact`/`Log.hashIdentifier` helper does.
    ///
    /// Revert-check: `LogMessage.StringInterpolation.appendInterpolation(hashed:)` (rendering
    /// the value raw fails the first assertion).
    func testLabels_renderAsTheirHelpers() {
        let id = "18c2f0a9e1b4d7aa"
        let address = "Jane Doe <jane.doe@example.com>"
        let url = URL(string: "https://mail.example.com/path?q=secret")!
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)

        XCTAssertEqual(LogMessage("m=\(hashed: id)").rendered, "m=\(Log.hashIdentifier(id))")
        XCTAssertFalse(LogMessage("m=\(hashed: id)").rendered.contains(id))
        XCTAssertEqual(LogMessage("\(email: "jane.doe@example.com")").rendered, Log.redact(email: "jane.doe@example.com"))
        XCTAssertEqual(LogMessage("\(address: address)").rendered, Log.redact(address: address))
        XCTAssertEqual(LogMessage("\(url: url)").rendered, Log.redact(url: url))
        XCTAssertEqual(LogMessage("\(url: url.absoluteString)").rendered, Log.redact(url: url.absoluteString))
        XCTAssertEqual(LogMessage("\(error: error)").rendered, Log.redact(error: error))
        XCTAssertEqual(LogMessage("\(hashed: nil)").rendered, Log.hashIdentifier(nil))
    }

    /// Numbers, Bool and `LogSafe` values render as they are; literals pass through.
    func testSafeValues_renderAsThemselves() {
        let uuid = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!
        let count = 42
        let seconds = 1.5
        let message: LogMessage = "n=\(count) t=\(seconds) ok=\(true) id=\(uuid) none=\(Optional<UUID>.none)"
        XCTAssertEqual(message.rendered, "n=42 t=1.5 ok=true id=\(uuid.uuidString) none=nil")
        XCTAssertEqual(LogMessage(stringLiteral: "plain").rendered, "plain")
        XCTAssertEqual(LogMessage(unredacted: "vouched").rendered, "vouched")
        XCTAssertEqual(LogMessage("a \(unredacted: "b") c").rendered, "a b c")
    }

    /// The four persisted entry points take a `LogMessage` autoclosure, and the interpolation
    /// has no unlabeled overload a `String`, a `Substring` or an arbitrary value could reach.
    ///
    /// Revert-check: add an unlabeled `appendInterpolation<T>(_ value: T)` to
    /// `LogMessage.StringInterpolation`, which every value would reach, and this fails.
    ///
    /// HONEST SCOPE: putting an entry point back to `@autoclosure () -> String` does not get
    /// this far: the labels at its call sites no longer build. The pin is for a change of an
    /// entry point and its call sites together.
    func testEntryPoints_takeALogMessage_andNoUnlabeledStringInterpolation() throws {
        let log = try repositorySource("esc-chatmail/Services/Logging/Log.swift")
        let scoped = try repositorySource("esc-chatmail/Services/Logging/ScopedLogger.swift")
        let message = try repositorySource("esc-chatmail/Services/Logging/LogMessage.swift")

        for name in ["warning", "error"] {
            XCTAssertTrue(
                log.contains("static func \(name)(\n        _ message: @autoclosure () -> LogMessage,"),
                "Log.\(name) takes a LogMessage"
            )
            XCTAssertTrue(
                scoped.contains("func \(name)(_ message: @autoclosure () -> LogMessage,"),
                "ScopedLogger.\(name) takes a LogMessage"
            )
        }
        let unlabeled = message.components(separatedBy: "\n").filter {
            $0.contains("mutating func appendInterpolation(_ ") || $0.contains("mutating func appendInterpolation<")
        }
        XCTAssertEqual(unlabeled.map { $0.trimmingCharacters(in: .whitespaces) }, [
            "mutating func appendInterpolation<T: BinaryInteger>(_ value: T) {",
            "mutating func appendInterpolation<T: BinaryFloatingPoint & LosslessStringConvertible>(_ value: T) {",
            "mutating func appendInterpolation(_ value: Bool) {",
            "mutating func appendInterpolation(_ value: some LogSafe) {",
            "mutating func appendInterpolation(_ value: (some LogSafe)?) {"
        ])
        let conformances = try repositorySwiftFilePaths(under: "esc-chatmail").flatMap { path in
            try repositorySource(path).components(separatedBy: "\n")
                .filter { $0.hasPrefix("extension ") && $0.contains(": LogSafe") }
                .map { "\(path)|\($0)" }
        }
        XCTAssertEqual(
            conformances,
            ["esc-chatmail/Services/Logging/LogMessage.swift|extension UUID: LogSafe {"],
            "A new LogSafe type holds no mail, address, name, URL or Gmail identifier: read it, then add it here"
        )
    }
}
