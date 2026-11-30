#if os(iOS)
import WebKit
import XCTest
@testable import esc_chatmail

extension XCTestCase {
    /// Renders a preview snapshot through the app's renderer and its scheduler, rendering again
    /// after a failure of WebKit's own processes (`PreviewSnapshotRenderRetry`) until `timeout`
    /// has passed.
    ///
    /// WebKit's content and GPU processes spawn lazily in the test host, and on a loaded CI runner
    /// that spawn is not bounded by any single render's 5 s production budget. PR #115 added a
    /// one-shot warm-up render on the theory that the spawn it forced would leave WebKit warm; the
    /// CI runs for PRs #233 and #236 falsified that: `testRendererKeepsShortPreviewAtDefaultHeight`
    /// failed at 10.3 s and 10.5 s with the warm-up and the assertion render both timing out while
    /// WebKit logged "WebContent process ... took 4.09 seconds to launch" and
    /// `WebProcessProxy::didBecomeUnresponsive`. The GPU process also idle-exits between renders,
    /// so a "warm" render can still pay a relaunch (the next test took 4.1 s in that run).
    ///
    /// The tests that call this assert measured heights, painted pixels and completeness, not the
    /// timeout budget (the timeout → MiniEmailWebView fallback is covered with stub renderers), so
    /// a `.timeout` is retried until a wall-clock deadline instead of failing the test. So is a
    /// `.networkRulesPending`: the renderer waits a bounded time for the private-network rule list
    /// (`EmailWebContentNetworkRules`) and gives up with it, which on a loaded runner is the same
    /// startup race. So is a render whose WebKit process died or failed under it, which is the
    /// rest of that race (`PreviewSnapshotRenderRetry` says which errors are that). Any other error
    /// fails at once, and a renderer that never succeeds still fails when the deadline passes. The
    /// production timeout is unchanged.
    ///
    /// A test of the renderer's own wait for the rule list passes its `renderer` and
    /// `rendersAgainWhileTheListIsPending: false`: retried, a renderer that stopped waiting for
    /// the list would refuse at once and be rendered again until the list was ready, and the test
    /// would pass.
    @MainActor
    func renderRetryingWebKitStartupTimeouts(
        _ request: EmailPreviewSnapshotRequest,
        with renderer: EmailPreviewSnapshotRenderer? = nil,
        rendersAgainWhileTheListIsPending: Bool = true,
        timeout: TimeInterval = 45.0
    ) async throws -> EmailPreviewSnapshotResult {
        // `shared` is main-actor-isolated, which a default argument is not.
        let renderer = renderer ?? EmailPreviewSnapshotRenderer.shared
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            do {
                return try await renderer.render(request: request)
            } catch where Date() < deadline && PreviewSnapshotRenderRetry.rendersAgain(
                after: error,
                whileTheListIsPending: rendersAgainWhileTheListIsPending
            ) {
                continue
            }
        }
    }
}

/// Which failed renders `renderRetryingWebKitStartupTimeouts` renders again: those a loaded
/// runner's WebKit processes cause, never a renderer's verdict or a script's error.
///
/// The render session passes on, unwrapped, the errors of WebKit's two completion handlers
/// (`evaluateJavaScript` for the height, `takeSnapshot`), so an error that is not the renderer's
/// own and not cancellation came from WebKit. Main's CI run for #562 (run 46214420862,
/// 2026-11-29) failed `testRender_brokenImageHiddenByAnAncestor_orWithNoSource_isComplete` at
/// 3 s on such an error: `InvalidTransition { phase: idle, targetPhase: failed(deinit) }`, about a
/// second after the GPU process idle-exited mid-render, with the previous test's WebContent
/// process already gone. The only type of that name in the iOS 27.0 simulator's shared cache is
/// in the system's Gestures framework (`GesturePhaseQueue.InvalidTransition`); CI runs iOS 26,
/// and which handler it came from was not seen. Main's run for #574 (run 46252570491) failed
/// `EmailWebContentPrivateNetworkLoadTests.testSnapshotRenderer_waitsForTheListToCompile` the same
/// way, on ExtensionKit's `Code=18` ("No such process found"): WebKit had logged that error object
/// as "Failed to terminate process", after a WebContent launch of 3.98 s and its GPU process's idle
/// exit. A WebKit JavaScript error is left out: the scripts are the app's, and an exception in one
/// fails the same way every time.
///
/// `whileTheListIsPending` says whether `.networkRulesPending` is rendered again, which only a test
/// of the renderer's wait for the list turns off.
enum PreviewSnapshotRenderRetry {
    static func rendersAgain(after error: Error, whileTheListIsPending: Bool = true) -> Bool {
        switch error {
        case EmailPreviewSnapshotRenderError.timeout:
            return true
        case EmailPreviewSnapshotRenderError.networkRulesPending:
            return whileTheListIsPending
        case EmailPreviewSnapshotRenderError.navigationFailed(let underlying):
            return isWebKitError(underlying, code: .webContentProcessTerminated)
        case is EmailPreviewSnapshotRenderError, is CancellationError:
            return false
        default:
            return !isJavaScriptError(error)
        }
    }

    private static func isWebKitError(_ error: Error, code: WKError.Code) -> Bool {
        let nsError = error as NSError
        return nsError.domain == WKErrorDomain && nsError.code == code.rawValue
    }

    private static func isJavaScriptError(_ error: Error) -> Bool {
        [
            WKError.Code.javaScriptExceptionOccurred,
            .javaScriptResultTypeIsUnsupported,
            .javaScriptInvalidFrameTarget,
            .javaScriptAppBoundDomain
        ].contains { isWebKitError(error, code: $0) }
    }
}
#endif
