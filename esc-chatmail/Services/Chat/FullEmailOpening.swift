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

    func prepaintAfterExplicitOpen(
        request: OriginalEmailWarmRequest,
        message: Message,
        artifact: EmailReaderArtifact,
        width: CGFloat
    )

    func prepaintAfterExplicitOpen(
        request: OriginalEmailWarmRequest,
        message: Message,
        artifact: EmailReaderArtifact,
        width: CGFloat,
        expectedAccountGeneration: FullEmailAccountWorkGeneration?
    )

    func warm(request: OriginalEmailWarmRequest, message: Message?, width: CGFloat?) async

    func prewarmOnOpen(message: Message, width: CGFloat?)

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
    /// Deliberately an extension method and not a requirement, so no conformer can give it a width.
    func warmVisibleRow(request: OriginalEmailWarmRequest, message: Message?) async {
        await warm(request: request, message: message, width: nil)
    }
}

extension FullEmailOpening {
    func captureAccountWorkGeneration() -> FullEmailAccountWorkGeneration? { nil }

    func registerOpenSession(_ session: FullEmailOpenSession) {}

    func prepaintAfterExplicitOpen(
        request: OriginalEmailWarmRequest,
        message: Message,
        artifact: EmailReaderArtifact,
        width: CGFloat
    ) {}

    func prepaintAfterExplicitOpen(
        request: OriginalEmailWarmRequest,
        message: Message,
        artifact: EmailReaderArtifact,
        width: CGFloat,
        expectedAccountGeneration: FullEmailAccountWorkGeneration?
    ) {
        prepaintAfterExplicitOpen(
            request: request,
            message: message,
            artifact: artifact,
            width: width
        )
    }

    func prewarmOnOpen(message: Message, width: CGFloat?) {}

    func warm(request: OriginalEmailWarmRequest, message: Message?, width: CGFloat?) async {}

    func releaseIdleWebViews() {}
}
