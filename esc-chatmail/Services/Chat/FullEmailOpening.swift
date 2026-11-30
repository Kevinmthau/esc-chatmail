import Foundation
#if canImport(UIKit)
import UIKit
#endif
import WebKit

@MainActor
protocol FullEmailOpening: AnyObject {
    func captureAccountWorkGeneration() -> FullEmailAccountWorkGeneration?

    func registerOpenSession(_ session: FullEmailOpenSession)

    func preparedOpenArtifact(
        request: OriginalEmailWarmRequest,
        message: Message?,
        width: CGFloat?
    ) -> EmailReaderPreparedArtifact?

    func warm(request: OriginalEmailWarmRequest, message: Message?) async

    func prewarmOnOpen(message: Message)

    func releaseIdleWebViews()
}

extension FullEmailOpening {
    /// The warm a chat row asks for while it is on screen: the prepared HTML only, never an
    /// off-screen `WKWebView` (architecture review 2026-11, `security-privacy#3`). A web view
    /// loads every remote resource the original names, its open pixels included, because the
    /// original is prepared with `.preferHTML`, which skips the tracking-pixel pass the preview
    /// runs, and the CSP has no `img-src`. Pre-rendered for every rich row that rested on screen
    /// for 200 ms, it told senders that the user had read mail the user only scrolled past.
    /// The pool's web views are the reader's own: the first open of an email renders it live, and
    /// the reader hands that view to the pool as it closes (`adoptClosedReaderWebView`), so a
    /// reopen is still adopted.
    ///
    /// No warm builds a web view since `web-content-rendering#6`'s step 3 took the width out of
    /// `warm` (and the explicit-open prepaint with it); this keeps the row's call site naming
    /// what it asks for.
    func warmVisibleRow(request: OriginalEmailWarmRequest, message: Message?) async {
        await warm(request: request, message: message)
    }
}

extension FullEmailOpening {
    func captureAccountWorkGeneration() -> FullEmailAccountWorkGeneration? { nil }

    func registerOpenSession(_ session: FullEmailOpenSession) {}

    func prewarmOnOpen(message: Message) {}

    func warm(request: OriginalEmailWarmRequest, message: Message?) async {}

    func releaseIdleWebViews() {}
}
