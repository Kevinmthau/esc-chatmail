import CoreData
import XCTest
@testable import esc_chatmail

/// `Log.redact(error:)` prints the chain under an error, not only its top wrapper, and keeps
/// every string payload out of it (architecture review 2026-11, observability-errors#4).
final class RedactedErrorChainTests: XCTestCase {

    /// A failing sync save reaches the engine as `CoreDataError.saveFailed`, and was logged as
    /// `esc_chatmail.CoreDataError#2`. Now the wrapper's case, Core Data's code and its detailed
    /// validation codes, with the validation's value (an address here) nowhere.
    ///
    /// Revert-check: putting back `"\(nsError.domain)#\(nsError.code)"` of the top error in
    /// `Log.redact(error:)` (in place of `RedactedErrorChain.describe`) fails this test.
    func testRedact_aSaveFailure_printsItsChainAndNoValue() {
        let validation = NSError(domain: NSCocoaErrorDomain, code: 1570, userInfo: [
            NSValidationValueErrorKey: "person@example.com",
            NSValidationKeyErrorKey: "email",
            NSLocalizedDescriptionKey: "person@example.com is not a valid email"
        ])
        let save = NSError(domain: NSCocoaErrorDomain, code: 1560, userInfo: [
            NSDetailedErrorsKey: [validation, validation]
        ])

        let redacted = Log.redact(error: CoreDataError.saveFailed(save))

        XCTAssertEqual(redacted, "CoreDataError.saveFailed <- NSCocoaErrorDomain#1560 [2 detailed: NSCocoaErrorDomain#1570]")
        XCTAssertFalse(redacted.contains("example.com"))
        XCTAssertFalse(redacted.contains("#2"))
    }

    /// A store load kept on disk logs Cocoa 256 with the SQLite code and POSIX cause under it.
    ///
    /// Revert-check: dropping the `NSSQLiteErrorDomain` read, or the `NSUnderlyingErrorKey` link,
    /// from `RedactedErrorChain.describe(nsError:)` fails this test.
    func testRedact_aStoreLoadFailure_printsTheSQLiteCodeAndTheUnderlyingError() {
        let posix = NSError(domain: NSPOSIXErrorDomain, code: 28)
        let load = NSError(domain: NSCocoaErrorDomain, code: 256, userInfo: [
            "NSSQLiteErrorDomain": NSNumber(value: 13),
            NSUnderlyingErrorKey: posix,
            NSFilePathErrorKey: "/Users/person/Library/Containers/x/Data/Library/store.sqlite"
        ])

        let redacted = Log.redact(error: PersistentStoreLoadError.unavailable(load))

        XCTAssertEqual(
            redacted,
            "PersistentStoreLoadError.unavailable <- NSCocoaErrorDomain#256 sqlite=13 <- NSPOSIXErrorDomain#28"
        )
        XCTAssertFalse(redacted.contains("/Users"))
    }

    /// The API's cases keep their numeric payloads and drop their string ones, which can hold
    /// Gmail's message or a body's prefix.
    ///
    /// Revert-check: printing `String(describing:)` of an `APIError` in
    /// `RedactedErrorChain.describe(_:)` fails this test (the invalidData address).
    func testRedact_APIError_keepsNumbersAndDropsStrings() {
        XCTAssertEqual(Log.redact(error: APIError.serverError(503)), "APIError.serverError(503)")
        XCTAssertEqual(Log.redact(error: APIError.rateLimited(retryAfter: 30)), "APIError.rateLimited(retryAfter: 30.0)")
        XCTAssertEqual(Log.redact(error: APIError.rateLimited(retryAfter: nil)), "APIError.rateLimited(retryAfter: nil)")
        let invalid = Log.redact(error: APIError.invalidData("Gmail API 400: person@example.com is unknown"))
        XCTAssertEqual(invalid, "APIError.invalidData")
        XCTAssertEqual(
            Log.redact(error: APIError.networkError(URLError(.timedOut))),
            "APIError.networkError <- NSURLErrorDomain#-1001"
        )
        XCTAssertEqual(
            Log.redact(error: AuthError.localAccountIsolationFailed(.resetFailed, CancellationError())),
            "AuthError.localAccountIsolationFailed(resetFailed) <- Swift.CancellationError#1"
        )
    }

    /// A chain longer than the limit ends with `...` after `maximumLinks` links.
    ///
    /// Revert-check: dropping the `steps < maximumLinks` bound from `RedactedErrorChain.describe`
    /// fails this test (13 links, no `...`).
    func testRedact_aChainLongerThanTheLimit_endsAfterTheLimit() {
        var chain = NSError(domain: "Deep", code: 0)
        for code in 1...12 {
            chain = NSError(domain: "Deep", code: code, userInfo: [NSUnderlyingErrorKey: chain])
        }

        let redacted = Log.redact(error: chain)

        XCTAssertEqual(redacted.components(separatedBy: " <- ").count, RedactedErrorChain.maximumLinks + 1)
        XCTAssertTrue(redacted.hasSuffix(" <- ..."))
    }

    /// An error that is its own underlying error ends at once, as one link.
    ///
    /// Revert-check: dropping the identity check from `RedactedErrorChain.describe` fails this
    /// test: the walk runs to the limit and ends with `...`.
    func testRedact_anErrorThatIsItsOwnCause_isOneLink() {
        let redacted = Log.redact(error: SelfCausedError())

        XCTAssertFalse(redacted.contains("<-"), redacted)
    }

    /// The bridged code `Log` appended after the redaction repeated an NSError's code and gave a
    /// Swift wrapper's case tag; the chain carries every code now.
    ///
    /// HONEST SCOPE: from source. `Log` writes to `os_log`, which a test cannot read back, so
    /// this pins the line's absence; restoring the suffix fails it.
    func testLog_appendsNoBridgedCodeAfterTheRedaction() throws {
        let source = try repositorySource("esc-chatmail/Services/Logging/Log.swift")
        XCTAssertFalse(source.contains("(code: \\("), "Log.swift appends a bridged code again")
    }

    /// The chain is for logging only: it gives the app's errors no `CustomNSError` conformance,
    /// whose `NSUnderlyingErrorKey` would let `isPreTransmissionError` and `isOutOfSpace` read
    /// through an `APIError` (a duplicate-send hazard and a false full-disk backoff).
    ///
    /// Revert-check: giving `APIError` a `CustomNSError` conformance whose `errorUserInfo` carries
    /// `.networkError`'s error as `NSUnderlyingErrorKey` fails this test.
    func testClassifiers_stillDoNotReadThroughAnAPIError() {
        XCTAssertFalse(ConnectionErrorDetector.isPreTransmissionError(
            APIError.networkError(URLError(.cannotConnectToHost))
        ))
        XCTAssertFalse(StorageErrorClassifier.isOutOfSpace(
            APIError.networkError(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)))
        ))
    }

    /// A failed save names each failure's entity, its validation key and its code, read on the
    /// context's queue, and never the value.
    ///
    /// Revert-check: dropping the entity or the key from
    /// `CoreDataStack.saveFailureDescriptions` fails this test.
    func testSaveFailureDescriptions_nameTheEntityAndTheKeyButNotTheValue() throws {
        let stack = TestCoreDataStack()
        let context = stack.newBackgroundContext()
        let lines: [String] = context.performAndWait {
            let message = MessageBuilder().withId("m-validation").build(in: context)
            let validation = NSError(domain: NSCocoaErrorDomain, code: 1570, userInfo: [
                NSValidationObjectErrorKey: message,
                NSValidationKeyErrorKey: "senderEmail",
                NSValidationValueErrorKey: "person@example.com"
            ])
            let save = NSError(domain: NSCocoaErrorDomain, code: 1560, userInfo: [
                NSDetailedErrorsKey: Array(repeating: validation, count: CoreDataStack.maximumLoggedSaveFailures + 2)
            ])
            return CoreDataStack.saveFailureDescriptions(save)
        }

        XCTAssertEqual(lines.first, "entity Message, key senderEmail, NSCocoaErrorDomain#1570")
        XCTAssertEqual(lines.count, CoreDataStack.maximumLoggedSaveFailures + 1)
        XCTAssertEqual(lines.last, "2 more failures")
        XCTAssertFalse(lines.joined().contains("example.com"))
    }

    /// A token refresh AppAuth refused for its ID token's time (-15) is what a clock set off by
    /// hand looks like; it was logged as the wrapper's ordinal with AppAuth's code gone. A send's
    /// two wrappers keep what they wrap too.
    ///
    /// Revert-check: dropping the `TokenManagerError` case from `RedactedErrorChain.describeLink`
    /// prints `esc_chatmail.TokenManagerError#1` and fails this test (Swift numbers the cases
    /// with a payload first); dropping the
    /// `GmailMessageSendError` case fails it as well.
    func testRedact_tokenAndSendWrappers_printTheirCaseAndWhatTheyWrap() {
        let appAuth = NSError(domain: "org.openid.appauth.general", code: -15, userInfo: [
            NSLocalizedDescriptionKey: "Issued at time is more than 600 seconds before or after the current time"
        ])
        XCTAssertEqual(
            Log.redact(error: TokenManagerError.refreshedIDTokenRefused(appAuth)),
            "TokenManagerError.refreshedIDTokenRefused <- org.openid.appauth.general#-15"
        )
        XCTAssertEqual(
            Log.redact(error: TokenManagerError.refreshFailed(URLError(.notConnectedToInternet))),
            "TokenManagerError.refreshFailed <- NSURLErrorDomain#-1009"
        )
        XCTAssertEqual(Log.redact(error: TokenManagerError.invalidCredentials), "TokenManagerError.invalidCredentials")
        XCTAssertEqual(
            Log.redact(error: GmailMessageSendError.ambiguousDelivery(APIError.timeout)),
            "GmailMessageSendError.ambiguousDelivery <- APIError.timeout"
        )
        XCTAssertEqual(
            Log.redact(error: GmailMessageSendError.transmissionNotStarted(CancellationError())),
            "GmailMessageSendError.transmissionNotStarted <- Swift.CancellationError#1"
        )
    }

    /// An app enum the chain does not list prints as its bridged ordinal, and what it wraps is
    /// not printed: CLAUDE.md says so, and this keeps that sentence true.
    ///
    /// HONEST SCOPE: pins today's behaviour of an unlisted wrapper; it guards nothing a revert
    /// could remove, and fails if `AccountPersisterError` is given a case in the chain.
    func testRedact_anUnlistedAppEnum_printsItsOrdinalAndNothingUnderIt() {
        let redacted = Log.redact(error: AccountPersisterError.fetchFailed(URLError(.timedOut)))

        XCTAssertTrue(redacted.hasPrefix("esc_chatmail.AccountPersisterError#"), redacted)
        XCTAssertFalse(redacted.contains("<-"), redacted)
    }

    /// The wiring of the logs this change added, which no test reaches at run time: a save that
    /// fails through `saveAsync` logs what it names, and the attachment and history paths log
    /// the status of a 4xx where they throw it.
    ///
    /// HONEST SCOPE: from source. Revert-check: deleting `Self.logSaveFailure(error)` from
    /// `CoreDataStack.saveAsync`, or either path's `logClientErrorStatus` or
    /// `classifyAndLog403` call, fails this test.
    func testErrorLogWiring_isInPlace() throws {
        let save = try repositorySource("esc-chatmail/Services/CoreData/CoreDataSaveOperations.swift")
        XCTAssertNotNil(save.range(
            of: #"Self\.logSaveFailure\(error\)\s*\n\s*continuation\.resume\(throwing: CoreDataError\.saveFailed\(error\)\)"#,
            options: .regularExpression
        ))
        for path in [
            "esc-chatmail/Services/API/GmailAPIClient.swift",
            "esc-chatmail/Services/API/GmailAPIClient+Attachments.swift",
            "esc-chatmail/Services/API/GmailAPIClient+History.swift"
        ] {
            let source = try repositorySource(path)
            XCTAssertTrue(source.contains("throw self.classifyAndLog403(from: data)"), path)
            XCTAssertTrue(source.contains("self.logClientErrorStatus(statusCode)"), path)
            XCTAssertFalse(source.contains("throw self.classify403(from: data)"), path)
        }
    }
}

/// An error whose bridged user info names itself as its underlying error.
private final class SelfCausedError: Error, CustomNSError {
    var errorUserInfo: [String: Any] { [NSUnderlyingErrorKey: self] }
}
