import XCTest
@testable import esc_chatmail

/// The preview pipeline works out once, off the main actor, what the snapshot path reads off a
/// preview's HTML: the digest its cache key embeds and the layout width its render scales to
/// (architecture review 2026-11, `web-content-rendering#4`, step 3). Built from them, the key is
/// byte-identical and the scale the same, and the card's task identity, evaluated at every body
/// evaluation, hashes nothing on the main actor.
@MainActor
final class EmailPreviewSnapshotDerivedValuesTests: XCTestCase {
    private let html = #"<html><body><table width="600"><tr><td>Newsletter</td></tr></table></body></html>"#

    func testDerivedValues_areWhatTheSnapshotPathComputes() {
        let payload = HTMLPreviewPayload(html: html, previewCacheKey: "preview-key")

        XCTAssertEqual(
            payload.derivedValues.contentFingerprint,
            EmailPreviewSnapshotCacheKey.contentFingerprint(for: html)
        )
        XCTAssertEqual(payload.derivedValues.estimatedLayoutWidth, HTMLPreviewScaleCalculator.estimatedLayoutWidth(from: html))
        XCTAssertEqual(payload.derivedValues.estimatedLayoutWidth, 600)
    }

    /// Revert-check: making `EmailPreviewSnapshotViewModel.cacheKey` hash `htmlContent` whatever
    /// it is given fails this.
    func testCacheKey_fromDerivedValues_isByteIdentical_andHashesNothingOnTheMainThread() {
        let derived = HTMLPreviewDerivedValues(html: html)
        let before = EmailPreviewSnapshotCacheKey.mainThreadComputationCountForTesting

        let key = EmailPreviewSnapshotViewModel.cacheKey(
            previewCacheKey: "preview-key",
            htmlContent: html,
            derivedValues: derived,
            containerWidth: 300,
            isDarkMode: true
        )

        XCTAssertEqual(EmailPreviewSnapshotCacheKey.mainThreadComputationCountForTesting - before, 0)
        XCTAssertEqual(
            key,
            EmailPreviewSnapshotCacheKey.make(
                previewCacheKey: "preview-key",
                renderedHTML: html,
                containerWidth: 300,
                isDarkMode: true
            )
        )

        let withoutDerived = EmailPreviewSnapshotCacheKey.mainThreadComputationCountForTesting
        _ = EmailPreviewSnapshotViewModel.cacheKey(
            previewCacheKey: "preview-key",
            htmlContent: html,
            derivedValues: nil,
            containerWidth: 300,
            isDarkMode: true
        )
        XCTAssertEqual(
            EmailPreviewSnapshotCacheKey.mainThreadComputationCountForTesting - withoutDerived,
            1,
            "Control: without them the key hashes the HTML here"
        )
    }

    /// The render scales by the pipeline's estimate, not by its own pass over the HTML: here the
    /// HTML names no width and the estimate does.
    ///
    /// Revert-check: making `EmailPreviewSnapshotRenderSession.init` ignore `derivedValues` fails
    /// this.
    func testRenderSession_scalesByThePipelinesEstimate() throws {
        let session = try EmailPreviewSnapshotRenderSession(
            request: EmailPreviewSnapshotRequest(
                html: "<html><body><p>No width named</p></body></html>",
                cacheKey: "derived-scale-\(UUID().uuidString)",
                containerWidth: 280,
                isDarkMode: false,
                senderEmail: nil,
                message: nil,
                derivedValues: HTMLPreviewDerivedValues(html: html)
            )
        )

        XCTAssertEqual(
            session.scaleForTesting,
            HTMLPreviewScaleCalculator.previewScale(defaultScale: 0.5, containerWidth: 280, estimatedLayoutWidth: 600)
        )
        XCTAssertNotEqual(session.scaleForTesting, 0.5, "Precondition: the estimate changes the scale")
    }

    /// The card's load hands the pipeline's values on: its cache key is built from them, hashing
    /// nothing on the main thread, and its render request carries them, for the scale.
    ///
    /// Revert-check: dropping `derivedValues:` from the cache key in
    /// `EmailPreviewSnapshotViewModel.loadSnapshot` fails the count; dropping it from the render
    /// request there fails the recorded request (each run alone).
    func testLoadSnapshot_handsTheDerivedValuesToTheKeyAndTheRender() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("EmailPreviewSnapshotDerivedValuesTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let renderer = RecordingDerivedValuesRenderer()
        let viewModel = EmailPreviewSnapshotViewModel(
            cache: EmailPreviewSnapshotCache(cacheDirectory: directory),
            renderer: renderer
        )
        let derived = HTMLPreviewDerivedValues(html: html)
        let before = EmailPreviewSnapshotCacheKey.mainThreadComputationCountForTesting

        await viewModel.loadSnapshot(
            htmlContent: html,
            previewCacheKey: "preview-key",
            isDarkMode: false,
            senderEmail: nil,
            message: nil,
            messageId: "derived-load",
            derivedValues: derived,
            containerWidth: 300
        )

        XCTAssertEqual(EmailPreviewSnapshotCacheKey.mainThreadComputationCountForTesting - before, 0)
        XCTAssertEqual(renderer.requests.map(\.derivedValues), [derived])
    }

    /// The card's view hands its values to the load's task identity and to the load: built from
    /// them, the identity hashes nothing at each body evaluation.
    ///
    /// Revert-check: dropping `derivedValues: derivedValues` from `loadIdentity(for:)`, or from
    /// `snapshotLoadTask(width:)`'s `loadSnapshot` call, in `EmailPreviewSnapshotView` fails this
    /// (each run alone).
    /// HONEST SCOPE: pinned from source. The view's private functions run only inside SwiftUI,
    /// and the key they build is byte-identical either way, so only the main-thread hash would
    /// tell them apart, inside a body evaluation no test drives.
    func testSnapshotView_handsItsDerivedValuesToTheIdentityAndTheLoad() throws {
        let path = "esc-chatmail/Views/Components/EmailContent/EmailPreviewSnapshotView.swift"
        let source = try repositorySource(path)
        for marker in ["private func loadIdentity(for width: CGFloat) -> String {", "private func snapshotLoadTask(width: CGFloat) -> some View {"] {
            let body = try sourceBlockRange(after: marker, open: "{", close: "}", in: source, path: path)
            XCTAssertTrue(source[body].contains("derivedValues: derivedValues"), marker)
        }
    }

    /// The row hands the payload's values to its card.
    ///
    /// Revert-check: dropping `derivedValues: payload.derivedValues` from `EmailContentSection`
    /// fails this.
    func testEmailContentSection_passesThePayloadsDerivedValues() throws {
        let source = try repositorySource("esc-chatmail/Views/Components/EmailContent/EmailContentSection.swift")
        XCTAssertTrue(source.contains("derivedValues: payload.derivedValues"))
    }
}

/// Records each render request and answers with a blank, complete image.
@MainActor
private final class RecordingDerivedValuesRenderer: EmailPreviewSnapshotRendering {
    private(set) var requests: [EmailPreviewSnapshotRequest] = []

    func render(request: EmailPreviewSnapshotRequest) async throws -> EmailPreviewSnapshotResult {
        requests.append(request)
        // A complete render, as a real one of the test's image-free HTML is
        // (`EmailPreviewSnapshotResult.isComplete`): the test is about the key and the values the
        // request carries, not about which tier the cache keeps it in.
        return EmailPreviewSnapshotResult(
            image: PlatformImage(),
            displayHeight: 200,
            pixelScale: 2,
            cacheKey: request.cacheKey,
            isComplete: true
        )
    }
}
