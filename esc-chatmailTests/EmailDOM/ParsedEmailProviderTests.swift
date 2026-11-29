import XCTest
@testable import esc_chatmail

final class ParsedEmailProviderTests: XCTestCase {
    func testProviderParsesSameSourceSignatureOnceForMultipleDerivedValues() async throws {
        let provider = ParsedEmailProvider()
        let html = """
        <html>
        <body>
          <h1>Weekly update</h1>
          <p>Hello world.</p>
          <img src="cid:Hero-Image">
          <table><tr><td><a href="https://example.com">Open</a></td></tr></table>
        </body>
        </html>
        """

        let first = await provider.parsedEmail(
            messageId: "message-1",
            sourceSignature: "sha256:first",
            canonicalHTML: html
        )
        let parsed = try XCTUnwrap(first)

        XCTAssertEqual(parsed.plainText, "Weekly update\n\nHello world.\n\nOpen")
        XCTAssertEqual(parsed.previewPlainText, "Weekly update\n\nHello world.\n\nOpen")
        XCTAssertEqual(parsed.referencedInlineContentIDs, ["hero-image"])
        XCTAssertEqual(parsed.htmlMetrics.imageCount, 1)
        XCTAssertEqual(parsed.htmlMetrics.tableCount, 1)
        XCTAssertEqual(parsed.htmlMetrics.linkCount, 1)
        XCTAssertEqual(parsed.htmlSummary.h1Text, "Weekly update")
        XCTAssertNil(parsed.renderQuality)
        XCTAssertNil(parsed.previewImages)

        let second = await provider.parsedEmail(
            messageId: "message-1",
            sourceSignature: "sha256:first",
            canonicalHTML: html
        )

        let unwrappedSecond = try XCTUnwrap(second)
        XCTAssertEqual(parsed, unwrappedSecond)
        let parseAttemptCount = await provider.debugParseAttemptCount()
        XCTAssertEqual(parseAttemptCount, 1)
    }

    func testProviderDefersPreviewImagesUntilRequested() async throws {
        let provider = ParsedEmailProvider()
        let html = """
        <html>
        <body>
          <h1>Preview source</h1>
          <img src="https://cdn.example.com/hero.jpg" width="640" height="320" alt="Hero artwork">
          <p>Story after the hero image.</p>
        </body>
        </html>
        """

        let previewCandidate = await provider.parsedEmail(
            messageId: "message-1",
            sourceSignature: "sha256:images",
            canonicalHTML: html
        )
        let previewParsed = try XCTUnwrap(previewCandidate)
        XCTAssertNil(previewParsed.previewImages)

        let imageCandidate = await provider.parsedEmail(
            messageId: "message-1",
            sourceSignature: "sha256:images",
            canonicalHTML: html,
            includeRenderQuality: false,
            includePreviewImages: true
        )
        let imageParsed = try XCTUnwrap(imageCandidate)

        XCTAssertEqual(imageParsed.previewImages?.count, 1)
        XCTAssertEqual(imageParsed.previewImages?.first?.sourceURL, "https://cdn.example.com/hero.jpg")
        XCTAssertEqual(imageParsed.previewImages?.first?.width, 640)
        XCTAssertEqual(imageParsed.previewImages?.first?.height, 320)
        XCTAssertEqual(imageParsed.previewImages?.first?.descriptor, "hero artwork")
        XCTAssertEqual(imageParsed.previewImages, EmailPreviewImageExtractor().extractImages(from: html))
        XCTAssertNil(imageParsed.renderQuality)
        // The upgrade extracts the images from the stored HTML and keeps the other facts: no
        // second document parse (Revert-check: the images-only branch of
        // `ParsedEmailProvider.startParse`, without which this reads 2).
        XCTAssertEqual(imageParsed.plainText, previewParsed.plainText)
        let parseAttemptCountAfterUpgrade = await provider.debugParseAttemptCount()
        XCTAssertEqual(parseAttemptCountAfterUpgrade, 1)

        _ = await provider.parsedEmail(
            messageId: "message-1",
            sourceSignature: "sha256:images",
            canonicalHTML: html,
            includeRenderQuality: false,
            includePreviewImages: true
        )
        let parseAttemptCountAfterImageCacheHit = await provider.debugParseAttemptCount()
        XCTAssertEqual(parseAttemptCountAfterImageCacheHit, 1)
    }

    func testProviderDefersRenderQualityUntilRequested() async throws {
        let provider = ParsedEmailProvider()
        let html = """
        <html>
        <body>
          <p>Visible statement ready.</p>
          <div style="opacity:0!important">Hidden preview copy.</div>
        </body>
        </html>
        """

        let previewCandidate = await provider.parsedEmail(
            messageId: "message-1",
            sourceSignature: "sha256:deferred",
            canonicalHTML: html
        )
        let previewParsed = try XCTUnwrap(previewCandidate)
        XCTAssertNil(previewParsed.renderQuality)

        let qualityCandidate = await provider.parsedEmail(
            messageId: "message-1",
            sourceSignature: "sha256:deferred",
            canonicalHTML: html,
            includeRenderQuality: true
        )
        let qualityParsed = try XCTUnwrap(qualityCandidate)
        XCTAssertNotNil(qualityParsed.renderQuality)
    }

    func testProviderInvalidatesMessageEntryWhenSourceSignatureChanges() async throws {
        let provider = ParsedEmailProvider()
        let html = "<p>Hello world.</p>"

        let first = await provider.parsedEmail(
            messageId: "message-1",
            sourceSignature: "sha256:first",
            canonicalHTML: html
        )
        XCTAssertNotNil(first)

        let second = await provider.parsedEmail(
            messageId: "message-1",
            sourceSignature: "sha256:second",
            canonicalHTML: html
        )
        XCTAssertNotNil(second)
        let unwrappedFirst = try XCTUnwrap(first)
        let unwrappedSecond = try XCTUnwrap(second)
        XCTAssertNotEqual(unwrappedFirst, unwrappedSecond)
        let cachedCount = await provider.debugCachedCount()
        let parseAttemptCountAfterSecondSignature = await provider.debugParseAttemptCount()
        XCTAssertEqual(cachedCount, 1)
        XCTAssertEqual(parseAttemptCountAfterSecondSignature, 2)

        let reloadedFirst = await provider.parsedEmail(
            messageId: "message-1",
            sourceSignature: "sha256:first",
            canonicalHTML: html
        )
        XCTAssertNotNil(reloadedFirst)
        let parseAttemptCountAfterReload = await provider.debugParseAttemptCount()
        XCTAssertEqual(parseAttemptCountAfterReload, 3)
    }

    func testProviderParseFailureReturnsNilAndRecordsFailure() async {
        struct ParserFailure: Error {}

        let provider = ParsedEmailProvider(parser: { _ in
            throw ParserFailure()
        })

        let parsed = await provider.parsedEmail(
            messageId: "message-1",
            sourceSignature: "sha256:broken",
            canonicalHTML: "<p>Broken</p>"
        )

        XCTAssertNil(parsed)
        let parseAttemptCount = await provider.debugParseAttemptCount()
        let parseFailureCount = await provider.debugParseFailureCount()
        XCTAssertEqual(parseAttemptCount, 1)
        XCTAssertEqual(parseFailureCount, 1)
    }

    func testProviderRejectsStaleGenerationAfterCloseAndReopen() async throws {
        let provider = ParsedEmailProvider()
        let capturedGeneration = await provider.captureAccountGeneration()
        let oldGeneration = try XCTUnwrap(capturedGeneration)

        let oldParsed = await provider.parsedEmail(
            messageId: "shared-message",
            sourceSignature: "old-account-source",
            canonicalHTML: "<p>Old account content</p>",
            expectedAccountGeneration: oldGeneration
        )
        XCTAssertNotNil(oldParsed)

        await provider.closeAccountWorkAndClear()
        await provider.reopenAccountWork()

        let staleParsed = await provider.parsedEmail(
            messageId: "shared-message",
            sourceSignature: "old-account-late-source",
            canonicalHTML: "<p>Old account late content</p>",
            expectedAccountGeneration: oldGeneration
        )
        XCTAssertNil(staleParsed)
        let cachedCountAfterStaleAttempt = await provider.debugCachedCount()
        XCTAssertEqual(cachedCountAfterStaleAttempt, 0)

        let capturedFreshGeneration = await provider.captureAccountGeneration()
        let freshGeneration = try XCTUnwrap(capturedFreshGeneration)
        let freshParsed = await provider.parsedEmail(
            messageId: "shared-message",
            sourceSignature: "fresh-account-source",
            canonicalHTML: "<p>Fresh account content</p>",
            expectedAccountGeneration: freshGeneration
        )
        XCTAssertNotNil(freshParsed)
    }

    func testRenderQualityEvaluatorMatchesFallbackPathWithParsedEmail() throws {
        let html = """
        <!DOCTYPE html>
        <html>
        <head>
          <style>.primaryCTA { display: none; }</style>
        </head>
        <body>
          <table width="100%"><tr><td align="center"><img src="https://example.com/logo.png"></td></tr></table>
          <table width="100%"><tr><td height="64">&nbsp;</td></tr></table>
          <table width="100%"><tr><td>Please verify your login in the mobile app.</td></tr></table>
          <table class="primaryCTA" width="100%"><tr><td><a href="https://example.com/verify">Verify now</a></td></tr></table>
          <table width="100%"><tr><td>Security Center | Privacy Policy</td></tr></table>
        </body>
        </html>
        """
        let plainText = """
        Example Bank security alert

        Verify your login to continue.
        Use this verification code: 482913
        https://example.com/verify
        """
        let evaluator = EmailRenderQualityEvaluator()
        let parsed = try XCTUnwrap(try ParsedEmail.parse(
            messageId: "message-1",
            sourceSignature: "sha256:quality",
            canonicalHTML: html,
            includeRenderQuality: true
        ))
        XCTAssertNotNil(parsed.renderQuality)

        let fallbackPath = evaluator.evaluate(
            html: html,
            plainText: plainText,
            senderEmail: "security@examplebank.com",
            subject: "Verify your login"
        )
        let parsedPath = evaluator.evaluate(
            parsedEmail: parsed,
            html: html,
            plainText: plainText,
            senderEmail: "security@examplebank.com",
            subject: "Verify your login"
        )

        XCTAssertEqual(parsedPath.presentation, fallbackPath.presentation)
        XCTAssertEqual(parsedPath.fallbackText, fallbackPath.fallbackText)
        XCTAssertEqual(parsedPath.summary, fallbackPath.summary)
    }

    func testBubbleAnalysisUsesParsedEmailInlineContentIDsWithoutChangingBehavior() throws {
        let html = """
        <html>
        <body>
          <picture>
            <source srcset="cid:hero-image 1x, cid:hero-image-2x 2x">
            <img src="cid:fallback-image" alt="Hero image">
          </picture>
        </body>
        </html>
        """
        let parsed = try XCTUnwrap(try ParsedEmail.parse(
            messageId: "message-1",
            sourceSignature: "sha256:inline",
            canonicalHTML: html
        ))

        let parsedAnalysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            parsedEmail: parsed,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: nil,
            subject: nil,
            attachmentSnapshots: []
        )
        let fallbackAnalysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: nil,
            subject: nil,
            attachmentSnapshots: []
        )

        XCTAssertEqual(parsedAnalysis, fallbackAnalysis)
        XCTAssertEqual(parsedAnalysis.referencedInlineContentIDs, [
            "fallback-image",
            "hero-image",
            "hero-image-2x"
        ])
    }

    func testPreviewClassifierMatchesFallbackPathWithParsedEmail() throws {
        let html = """
        <!DOCTYPE html>
        <html>
        <body>
            <p><a href="https://example.com/view">View in browser</a></p>
            <table><tr><td><img src="https://cdn.example.com/hero.jpg"></td></tr></table>
            <table><tr><td><img src="https://cdn.example.com/chart-1.jpg"></td></tr></table>
            <table><tr><td><img src="https://cdn.example.com/chart-2.jpg"></td></tr></table>
            <table><tr><td><img src="https://cdn.example.com/chart-3.jpg"></td></tr></table>
            <p><a href="https://example.com/story-1">Story one</a></p>
            <p><a href="https://example.com/story-2">Story two</a></p>
            <p><a href="https://example.com/story-3">Story three</a></p>
            <p><a href="https://example.com/story-4">Story four</a></p>
            <p><a href="https://example.com/story-5">Story five</a></p>
            <p><a href="https://example.com/story-6">Story six</a></p>
            <p><a href="https://example.com/story-7">Story seven</a></p>
            <p><a href="https://example.com/story-8">Story eight</a></p>
            <p><a href="https://example.com/story-9">Story nine</a></p>
            <p><a href="https://example.com/story-10">Story ten</a></p>
            <p><a href="https://example.com/story-11">Story eleven</a></p>
            <p>Manage preferences or unsubscribe at any time.</p>
        </body>
        </html>
        """
        let parsed = try XCTUnwrap(try ParsedEmail.parse(
            messageId: "message-1",
            sourceSignature: "sha256:classifier",
            canonicalHTML: html
        ))
        let classifier = EmailPreviewClassifier()

        let fallbackPath = classifier.classify(
            canonicalHTML: html,
            bodyText: nil,
            senderEmail: "newsletter@morningbrew.com",
            subject: "Daily Brief"
        )
        let parsedPath = classifier.classify(
            parsedEmail: parsed,
            canonicalHTML: html,
            bodyText: nil,
            senderEmail: "newsletter@morningbrew.com",
            subject: "Daily Brief"
        )

        XCTAssertEqual(parsedPath, fallbackPath)
        XCTAssertEqual(parsedPath.kind, .newsletter)
    }
}
