#if os(iOS)
import WebKit
import XCTest
@testable import esc_chatmail

/// Which failed real renders the snapshot suites render again (`PreviewSnapshotRenderRetry`):
/// WebKit's startup and process failures, which a loaded CI runner causes, and never a verdict
/// of the renderer's or an error of the app's scripts, which a retry would only delay until the
/// deadline.
///
/// Revert-check: dropping the `navigationFailed` case, or the `default` branch's `true`, fails
/// the first test; returning true for every error fails the second.
final class PreviewSnapshotRenderRetryTests: XCTestCase {
    /// A stand-in for what main's CI received from WebKit on 2026-11-29 (run 46214420862):
    /// a Swift error of no WebKit domain.
    private struct InvalidTransition: Error {}

    func testRendersAgain_afterAWebKitStartupOrProcessFailure() {
        XCTAssertTrue(PreviewSnapshotRenderRetry.rendersAgain(after: EmailPreviewSnapshotRenderError.timeout))
        XCTAssertTrue(PreviewSnapshotRenderRetry.rendersAgain(after: EmailPreviewSnapshotRenderError.networkRulesPending))
        XCTAssertTrue(PreviewSnapshotRenderRetry.rendersAgain(
            after: EmailPreviewSnapshotRenderError.navigationFailed(WKError(.webContentProcessTerminated))
        ))
        XCTAssertTrue(PreviewSnapshotRenderRetry.rendersAgain(after: InvalidTransition()))
        XCTAssertTrue(PreviewSnapshotRenderRetry.rendersAgain(after: WKError(.unknown)))
    }

    func testFailsAtOnce_onTheRenderersVerdictCancellationOrAScriptError() {
        XCTAssertFalse(PreviewSnapshotRenderRetry.rendersAgain(after: EmailPreviewSnapshotRenderError.invalidWidth))
        XCTAssertFalse(PreviewSnapshotRenderRetry.rendersAgain(after: EmailPreviewSnapshotRenderError.snapshotUnavailable))
        XCTAssertFalse(PreviewSnapshotRenderRetry.rendersAgain(
            after: EmailPreviewSnapshotRenderError.navigationFailed(URLError(.cannotFindHost))
        ))
        XCTAssertFalse(PreviewSnapshotRenderRetry.rendersAgain(after: CancellationError()))
        XCTAssertFalse(PreviewSnapshotRenderRetry.rendersAgain(after: WKError(.javaScriptExceptionOccurred)))
        XCTAssertFalse(PreviewSnapshotRenderRetry.rendersAgain(after: WKError(.javaScriptResultTypeIsUnsupported)))
    }

    /// A test of the renderer's wait for the rule list renders again after WebKit's failures, and
    /// never after `networkRulesPending`, the refusal it exists to catch.
    ///
    /// Revert-check: `networkRulesPending` answering true whatever `whileTheListIsPending` says
    /// fails the first assertion; dropping the `default` branch's `true` fails the third.
    func testWhileTheListIsPendingFalse_failsAtOnceOnlyOnTheListsRefusal() {
        XCTAssertFalse(PreviewSnapshotRenderRetry.rendersAgain(
            after: EmailPreviewSnapshotRenderError.networkRulesPending,
            whileTheListIsPending: false
        ))
        XCTAssertTrue(PreviewSnapshotRenderRetry.rendersAgain(
            after: EmailPreviewSnapshotRenderError.timeout,
            whileTheListIsPending: false
        ))
        XCTAssertTrue(PreviewSnapshotRenderRetry.rendersAgain(
            after: NSError(domain: "com.apple.extensionKit.errorDomain", code: 18),
            whileTheListIsPending: false
        ))
        XCTAssertTrue(PreviewSnapshotRenderRetry.rendersAgain(
            after: EmailPreviewSnapshotRenderError.navigationFailed(WKError(.webContentProcessTerminated)),
            whileTheListIsPending: false
        ))
    }
}
#endif
