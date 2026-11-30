import XCTest
@testable import esc_chatmail

/// The whole outcome matrix of a failed send, every combination of its five
/// inputs (architecture review 2026-11, outbound-and-actions#6). The table is
/// written out rather than computed, so it states CLAUDE.md's outcome rules
/// independently of the policy it checks. `ComposeSendOrchestratorTests`
/// drives the orchestrator's single catch through the same rows end to end.
final class OutboundSendFailurePolicyTests: XCTestCase {
    private typealias Policy = OutboundSendFailurePolicy

    /// After the barrier, nothing but the error's class matters: no
    /// disposition or relay flag can roll an admitted send back, which would
    /// give the composer back a message Gmail may have, nor retain an
    /// ambiguous one as "Not sent", whose Edit and resend could send it twice.
    ///
    /// Revert-check: the `if transmissionAdmitted` branch of
    /// `OutboundSendFailurePolicy.outcome` (taken out, an admitted ambiguous
    /// send rolls back).
    func testOutcome_afterTheBarrier_dependsOnTheErrorClassAlone() {
        let expected: [(Policy.ErrorClass, Policy.Outcome)] = [
            (.ambiguousDelivery, .recordDeliveryUnknown),
            (.cancellation, .recordDeliveryUnknown),
            (.definiteFailure, .retainAsNotSent(.rejectedAfterAdmission))
        ]
        for (errorClass, outcome) in expected {
            for flags in Self.everyDispositionAndFlags {
                XCTAssertEqual(
                    Policy.outcome(
                        for: errorClass,
                        transmissionAdmitted: true,
                        disposition: flags.disposition,
                        teardownRequested: flags.teardown,
                        backgroundTimeExpiredWithoutTeardown: flags.expired
                    ),
                    outcome,
                    "\(errorClass) after the barrier, \(flags)"
                )
            }
        }
    }

    /// Before the barrier, every row: disposition × teardown × expiry for each
    /// error class.
    ///
    /// Revert-check: the `.cancellation` arm's expiry condition (dropping
    /// `backgroundTimeExpiredWithoutTeardown` retains a teardown's
    /// cancellation) and the `.definiteFailure` arm's `!teardownRequested`
    /// (dropped, a failure during teardown is retained in an account being
    /// wiped).
    func testOutcome_beforeTheBarrier_everyRow() {
        typealias Row = (Policy.ErrorClass, PreTransmissionFailureDisposition, Bool, Bool, Policy.Outcome)
        let rows: [Row] = [
            // An ambiguous error before the barrier always rolls back.
            (.ambiguousDelivery, .rollBackToComposer, false, false, .rollBack),
            (.ambiguousDelivery, .rollBackToComposer, false, true, .rollBack),
            (.ambiguousDelivery, .rollBackToComposer, true, false, .rollBack),
            (.ambiguousDelivery, .rollBackToComposer, true, true, .rollBack),
            (.ambiguousDelivery, .retainAsNotSent, false, false, .rollBack),
            (.ambiguousDelivery, .retainAsNotSent, false, true, .rollBack),
            (.ambiguousDelivery, .retainAsNotSent, true, false, .rollBack),
            (.ambiguousDelivery, .retainAsNotSent, true, true, .rollBack),
            // A cancellation is retained only by a retaining request whose
            // background time expired with no teardown.
            (.cancellation, .rollBackToComposer, false, false, .rollBack),
            (.cancellation, .rollBackToComposer, false, true, .rollBack),
            (.cancellation, .rollBackToComposer, true, false, .rollBack),
            (.cancellation, .rollBackToComposer, true, true, .rollBack),
            (.cancellation, .retainAsNotSent, false, false, .rollBack),
            (.cancellation, .retainAsNotSent, false, true, .retainAsNotSent(.backgroundTimeExpiredBeforeTransmission)),
            (.cancellation, .retainAsNotSent, true, false, .rollBack),
            (.cancellation, .retainAsNotSent, true, true, .retainAsNotSent(.backgroundTimeExpiredBeforeTransmission)),
            // Any other failure is retained by a retaining request unless a
            // teardown was asked for.
            (.definiteFailure, .rollBackToComposer, false, false, .rollBack),
            (.definiteFailure, .rollBackToComposer, false, true, .rollBack),
            (.definiteFailure, .rollBackToComposer, true, false, .rollBack),
            (.definiteFailure, .rollBackToComposer, true, true, .rollBack),
            (.definiteFailure, .retainAsNotSent, false, false, .retainAsNotSent(.failedBeforeTransmission)),
            (.definiteFailure, .retainAsNotSent, false, true, .retainAsNotSent(.failedBeforeTransmission)),
            (.definiteFailure, .retainAsNotSent, true, false, .rollBack),
            (.definiteFailure, .retainAsNotSent, true, true, .rollBack)
        ]
        XCTAssertEqual(rows.count, 3 * Self.everyDispositionAndFlags.count, "Every combination is a row")
        for (errorClass, disposition, teardown, expired, outcome) in rows {
            XCTAssertEqual(
                Policy.outcome(
                    for: errorClass,
                    transmissionAdmitted: false,
                    disposition: disposition,
                    teardownRequested: teardown,
                    backgroundTimeExpiredWithoutTeardown: expired
                ),
                outcome,
                "\(errorClass) before the barrier, \(disposition), teardown \(teardown), expired \(expired)"
            )
        }
    }

    /// The classes are matched in the order the three catch arms matched
    /// them: an ambiguous `SendError` first, then a cancellation, then
    /// anything else, a non-ambiguous `SendError` included.
    ///
    /// Revert-check: the `case .ambiguousDelivery = sendError` test in
    /// `ErrorClass.init` (made unconditional, every `SendError` is ambiguous and a
    /// post-barrier rejection is recorded as "Delivery unknown").
    func testErrorClass_matchesTheOrderOfTheCatchArms() {
        for admitted in [false, true] {
            XCTAssertEqual(Policy.ErrorClass(GmailSendService.SendError.ambiguousDelivery("timeout"), transmissionAdmitted: admitted), .ambiguousDelivery)
            XCTAssertEqual(Policy.ErrorClass(CancellationError(), transmissionAdmitted: admitted), .cancellation)
            XCTAssertEqual(Policy.ErrorClass(GmailSendService.SendError.apiError("400"), transmissionAdmitted: admitted), .definiteFailure)
            XCTAssertEqual(Policy.ErrorClass(GmailSendService.SendError.authenticationFailed, transmissionAdmitted: admitted), .definiteFailure)
            XCTAssertEqual(Policy.ErrorClass(URLError(.notConnectedToInternet), transmissionAdmitted: admitted), .definiteFailure)
        }
    }

    /// An error a send service let through unclassified is classified after the barrier as
    /// the send service would have, and left definite before it: a raw timeout after the
    /// barrier is "Delivery unknown", and before it the request's disposition decides, so an
    /// offline chat reply stays "Not sent" rather than rolling back.
    ///
    /// Revert-check: the `transmissionAdmitted` branch of `OutboundSendFailurePolicy.ErrorClass.init`
    /// (dropped, every row after the barrier reads definite and a raw timeout is kept as
    /// "Not sent").
    func testErrorClass_unclassifiedErrors_areReadAfterTheBarrierOnly() {
        let mayHaveCommitted: [Error] = [
            APIError.timeout,
            APIError.serverError(503),
            URLError(.timedOut),
            URLError(.networkConnectionLost),
            GmailMessageSendError.ambiguousDelivery(URLError(.timedOut))
        ]
        let notCommitted: [Error] = [
            APIError.authenticationError,
            APIError.rateLimited(retryAfter: nil),
            URLError(.notConnectedToInternet),
            GmailMessageSendError.transmissionNotStarted(URLError(.cannotFindHost)),
            GmailAPIClient.RetryCancelledBeforeRetransmission(lastFailure: APIError.rateLimited(retryAfter: nil))
        ]
        for error in mayHaveCommitted {
            XCTAssertEqual(Policy.ErrorClass(error, transmissionAdmitted: true), .ambiguousDelivery, "\(error)")
            XCTAssertEqual(Policy.ErrorClass(error, transmissionAdmitted: false), .definiteFailure, "\(error) before the barrier")
        }
        for error in notCommitted {
            XCTAssertEqual(Policy.ErrorClass(error, transmissionAdmitted: true), .definiteFailure, "\(error)")
            XCTAssertEqual(Policy.ErrorClass(error, transmissionAdmitted: false), .definiteFailure, "\(error) before the barrier")
        }
    }

    private struct Flags: CustomStringConvertible {
        let disposition: PreTransmissionFailureDisposition
        let teardown: Bool
        let expired: Bool
        var description: String { "\(disposition), teardown \(teardown), expired \(expired)" }
    }

    private static let everyDispositionAndFlags: [Flags] = [
        PreTransmissionFailureDisposition.rollBackToComposer, .retainAsNotSent
    ].flatMap { disposition in
        [false, true].flatMap { teardown in
            [false, true].map { expired in
                Flags(disposition: disposition, teardown: teardown, expired: expired)
            }
        }
    }
}
