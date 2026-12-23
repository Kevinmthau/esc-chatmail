import XCTest
@testable import esc_chatmail

final class EmailPreviewPipelineTests: XCTestCase {
    private var contentHandler: HTMLContentHandler!
    private var pipeline: EmailPreviewPipeline!
    private var testMessagesDirectory: URL!
    private var renderedMessageCache: RenderedMessageCache!

    override func setUp() {
        super.setUp()
        testMessagesDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("EmailPreviewPipelineTests-\(UUID().uuidString)", isDirectory: true)
        contentHandler = HTMLContentHandler(messagesDirectory: testMessagesDirectory)
        let htmlLoader = HTMLContentLoader(
            contentHandler: contentHandler,
            sanitizer: .shared,
            recoveryService: NoopHTMLContentRecoverer()
        )
        renderedMessageCache = RenderedMessageCache()
        pipeline = EmailPreviewPipeline(
            previewSourceLoader: EmailPreviewSourceLoader(
                htmlContentLoader: htmlLoader,
                renderedMessageCache: renderedMessageCache
            ),
            htmlContentLoader: htmlLoader,
            renderedMessageCache: renderedMessageCache
        )
    }

    override func tearDown() {
        pipeline = nil
        renderedMessageCache = nil
        contentHandler = nil
        if let testMessagesDirectory {
            try? FileManager.default.removeItem(at: testMessagesDirectory)
        }
        testMessagesDirectory = nil
        super.tearDown()
    }

    func testPreviewHTMLCacheKeyIncludesSourceSignatureAndPreviewMode() {
        let firstSourceKey = EmailPreviewPipeline.makePreviewHTMLCacheKey(
            messageId: "message-id",
            sourceSignature: "sha256:first",
            isDarkMode: false,
            cleanupMode: .none
        )
        let secondSourceKey = EmailPreviewPipeline.makePreviewHTMLCacheKey(
            messageId: "message-id",
            sourceSignature: "sha256:second",
            isDarkMode: false,
            cleanupMode: .none
        )
        let darkModeKey = EmailPreviewPipeline.makePreviewHTMLCacheKey(
            messageId: "message-id",
            sourceSignature: "sha256:first",
            isDarkMode: true,
            cleanupMode: .none
        )
        let cleanupModeKey = EmailPreviewPipeline.makePreviewHTMLCacheKey(
            messageId: "message-id",
            sourceSignature: "sha256:first",
            isDarkMode: false,
            cleanupMode: .quotedOnly
        )

        XCTAssertNotEqual(firstSourceKey, secondSourceKey)
        XCTAssertNotEqual(firstSourceKey, darkModeKey)
        XCTAssertNotEqual(firstSourceKey, cleanupModeKey)
    }

    func testShouldUseTransactionalPreviewCard_forwardedMessage_returnsFalse() {
        XCTAssertFalse(EmailPreviewPipeline.shouldUseTransactionalPreviewCard(isForwardedEmail: true))
    }

    func testShouldUseTransactionalPreviewCard_regularMessage_returnsTrue() {
        XCTAssertTrue(EmailPreviewPipeline.shouldUseTransactionalPreviewCard(isForwardedEmail: false))
    }

    func testNativePreviewCardRoutes_newsletterFlagAttemptsNewsletterWhenClassifierIsConservative() {
        let routes = EmailPreviewPipeline.nativePreviewCardRoutes(
            isNewsletter: true,
            isForwardedEmail: false,
            classificationKind: .personToPerson
        )

        XCTAssertEqual(routes, [.newsletter])
    }

    func testNativePreviewCardRoutes_transactionalClassificationPrecedesNewsletterFlag() {
        let routes = EmailPreviewPipeline.nativePreviewCardRoutes(
            isNewsletter: true,
            isForwardedEmail: false,
            classificationKind: .transactional
        )

        XCTAssertEqual(routes, [.transactional, .newsletter])
    }

    func testNativePreviewCardRoutes_forwardedNewsletterFlagWithoutClassificationFallsThroughToHTML() {
        let routes = EmailPreviewPipeline.nativePreviewCardRoutes(
            isNewsletter: true,
            isForwardedEmail: true,
            classificationKind: .personToPerson
        )

        XCTAssertEqual(routes, [])
    }

    func testNativePreviewCardRoutes_forwardedNewsletterClassificationFallsThroughToHTML() {
        let routes = EmailPreviewPipeline.nativePreviewCardRoutes(
            isNewsletter: false,
            isForwardedEmail: true,
            classificationKind: .newsletter
        )

        XCTAssertEqual(routes, [])
    }

    func testNativePreviewCardRoutes_forwardedTransactionalSkipsTransactionalCard() {
        let routes = EmailPreviewPipeline.nativePreviewCardRoutes(
            isNewsletter: false,
            isForwardedEmail: true,
            classificationKind: .transactional
        )

        XCTAssertEqual(routes, [])
    }

    func testNativePreviewCardRoutes_developerProgramNoticeRoutesTransactionalAheadOfNewsletterVerdict() {
        // Revert-check: dropping `isDeterministicTransactionalNotice` from
        // `EmailPreviewPipeline.nativePreviewCardRoutes` leaves only the
        // newsletter route the classifier's verdict chose.
        let routes = EmailPreviewPipeline.nativePreviewCardRoutes(
            isNewsletter: true,
            isForwardedEmail: false,
            classificationKind: .newsletter,
            isDeterministicTransactionalNotice: true
        )

        XCTAssertEqual(routes, [.transactional, .newsletter])
    }

    func testNativePreviewCardRoutes_developerProgramNoticeRoutesTransactionalForPersonToPersonVerdict() {
        let routes = EmailPreviewPipeline.nativePreviewCardRoutes(
            isNewsletter: false,
            isForwardedEmail: false,
            classificationKind: .personToPerson,
            isDeterministicTransactionalNotice: true
        )

        XCTAssertEqual(routes, [.transactional])
    }

    func testNativePreviewCardRoutes_forwardedDeveloperProgramNoticeFallsThroughToHTML() {
        let routes = EmailPreviewPipeline.nativePreviewCardRoutes(
            isNewsletter: false,
            isForwardedEmail: true,
            classificationKind: .personToPerson,
            isDeterministicTransactionalNotice: true
        )

        XCTAssertEqual(routes, [])
    }

    func testRoutesDeveloperProgramNoticeToTransactionalCard_requiresNoticeAndKeepsConversationalDemotion() {
        // Revert-check: `EmailPreviewPipeline.routesDeveloperProgramNoticeToTransactionalCard`
        // consults the classifier's `replyChainMarkers` / `conversationalGreeting`
        // signals; a forced kind inside the classifier bypassed them, so a
        // developer-support reply about the agreement rendered as an
        // "Apple Developer / Action Required" card.
        let subject = "Updated Apple Developer Program License Agreement Now Available"
        let noticeClassification = EmailPreviewClassification(
            kind: .newsletter,
            newsletterScore: 77,
            transactionalScore: 6,
            signals: [.unsubscribeFooter, .marketingFooter, .manyTables]
        )

        XCTAssertTrue(EmailPreviewPipeline.routesDeveloperProgramNoticeToTransactionalCard(
            senderName: "Apple Developer",
            senderEmail: "developer@insideapple.apple.com",
            subject: subject,
            classification: noticeClassification
        ))
        XCTAssertFalse(EmailPreviewPipeline.routesDeveloperProgramNoticeToTransactionalCard(
            senderName: "Apple Developer",
            senderEmail: "developer@insideapple.apple.com.evil.example",
            subject: subject,
            classification: noticeClassification
        ))
        XCTAssertFalse(EmailPreviewPipeline.routesDeveloperProgramNoticeToTransactionalCard(
            senderName: "Apple Developer",
            senderEmail: "developer@insideapple.apple.com",
            subject: "Hello Developer: October edition",
            classification: noticeClassification
        ))

        for demotion in [EmailPreviewClassificationSignal.replyChainMarkers, .conversationalGreeting] {
            XCTAssertFalse(EmailPreviewPipeline.routesDeveloperProgramNoticeToTransactionalCard(
                senderName: "Developer Programs",
                senderEmail: "devprograms@apple.com",
                subject: subject,
                classification: EmailPreviewClassification(
                    kind: .personToPerson,
                    newsletterScore: 0,
                    transactionalScore: 0,
                    signals: [demotion]
                )
            ), "\(demotion)")
        }
    }

    func testLoadPreview_unflaggedNewsletterWithCalendarLink_isNotAnInviteCard() async throws {
        let preview = try await calendarNewsletter(flagged: false, markerInText: false)
        guard case .newsletter = preview else { return XCTFail("Expected newsletter, got \(preview)") }
    }

    func testLoadPreview_flaggedNewsletterNamingGoogleCalendar_isNotAnInviteCard() async throws {
        let preview = try await calendarNewsletter(flagged: true, markerInText: true)
        guard case .newsletter = preview else { return XCTFail("Expected newsletter, got \(preview)") }
    }

    private func calendarNewsletter(flagged: Bool, markerInText: Bool) async throws -> EmailPreviewRenderModel {
        let id = UUID().uuidString
        defer { contentHandler.deleteHTML(for: id) }
        let text = markerInText ? "Google Calendar product update. Tuesday at 11am." : "Friday Apr 24, 2026 5:30pm"
        let html = """
        <html><body><h1>Spring newsletter</h1><p>\(text)</p>
        <a href="https://calendar.google.com/calendar">Add to calendar</a>
        <p>News and updates from our team.</p><p>Unsubscribe</p></body></html>
        """
        _ = contentHandler.saveHTML(html, for: id)
        let preview = await pipeline.loadPreview(request: EmailPreviewPipelineRequest(
            messageId: id, bodyStorageURI: nil, bodyText: text, cleanedSnippet: nil,
            senderName: "News", senderEmail: "news@example.com", subject: "Spring newsletter",
            isNewsletter: true, isForwardedEmail: false, cleanupMode: .none, isDarkMode: false,
            isLikelyCalendarInvite: flagged))
        return try XCTUnwrap(preview)
    }

    // This pins that real invites retain their card, with or without the new gate.
    func testLoadPreview_flaggedGoogleInvite_isAnInviteCard() async throws {
        let id = UUID().uuidString
        defer { contentHandler.deleteHTML(for: id) }
        let body = "Invitation from Google Calendar\nMeeting\nWhen\nFriday Apr 24, 2026 5:30pm\nGuests\nguest@example.com"
        _ = contentHandler.saveHTML("<html><body><p>Invitation from Google Calendar</p><p>Meeting</p><p>When</p><p>Friday Apr 24, 2026 5:30pm</p></body></html>", for: id)
        let preview = await pipeline.loadPreview(request: EmailPreviewPipelineRequest(
            messageId: id, bodyStorageURI: nil, bodyText: body, cleanedSnippet: nil,
            senderName: "Calendar", senderEmail: "calendar@example.com", subject: "Invitation: Meeting",
            isNewsletter: false, isForwardedEmail: false, cleanupMode: .none, isDarkMode: false,
            isLikelyCalendarInvite: true))
        guard case .calendarInvite = preview else { return XCTFail("Expected invite") }
    }

    func testLoadPreview_buildsNewsletterCardFromCanonicalHTML() async throws {
        let messageId = "preview-pipeline-newsletter-\(UUID().uuidString)"
        defer { contentHandler.deleteHTML(for: messageId) }

        _ = contentHandler.saveHTML(
            """
            <!DOCTYPE html>
            <html>
            <body>
              <p>View in browser</p>
              <h1>Suites are open for spring stays</h1>
              <img src="https://cdn.example.com/suite.jpg" width="640" height="320" alt="Suite">
              <p>Reserve a quiet room overlooking the city garden.</p>
              <a href="https://example.com/reserve">Reserve now</a>
              <p>Manage Preferences</p>
              <p>Unsubscribe</p>
            </body>
            </html>
            """,
            for: messageId
        )

        let loadedPreview = await pipeline.loadPreview(
            request: EmailPreviewPipelineRequest(
                messageId: messageId,
                bodyStorageURI: nil,
                bodyText: "https://tracking.example.com/open\nSuites are open for spring stays",
                cleanedSnippet: nil,
                senderName: "Reservations",
                senderEmail: "newsletter@example.com",
                subject: "Spring stays",
                isNewsletter: true,
                isForwardedEmail: false,
                cleanupMode: .none,
                isDarkMode: false
            )
        )
        let preview = try XCTUnwrap(loadedPreview)

        guard case .newsletter(let model) = preview else {
            XCTFail("Expected newsletter preview, got \(preview)")
            return
        }

        XCTAssertEqual(model.title, "Suites are open for spring stays")
        XCTAssertEqual(model.heroImageURL, "https://cdn.example.com/suite.jpg")
        XCTAssertFalse(model.snippet.contains("https://tracking.example.com/open"))
    }

    func testLoadPreview_buildsTransactionalCardForAppStoreConnectBuildProcessingEmail() async throws {
        let messageId = "preview-pipeline-app-store-connect-\(UUID().uuidString)"
        defer { contentHandler.deleteHTML(for: messageId) }

        let subject = "App Store Connect: Version 1.0 (37) for Stickys has completed processing."
        _ = contentHandler.saveHTML(
            """
            <!DOCTYPE html>
            <html>
            <body>
              <table><tr><td>App Store Connect</td></tr></table>
              <table><tr><td>Dear Kevin Thau,</td></tr></table>
              <table><tr><td>Version 1.0 (37) for Stickys has completed processing.</td></tr></table>
              <table>
                <tr><td>App Name:</td><td>Stickys</td></tr>
                <tr><td>Version Number:</td><td>1.0</td></tr>
                <tr><td>Build Number:</td><td>37</td></tr>
              </table>
              <p>You can now use this build for TestFlight testing or submit it to the App Store.</p>
              <p><a href="https://appstoreconnect.apple.com">View in App Store Connect</a></p>
              <p><a href="https://developer.apple.com/contact">Contact us</a></p>
              <p>Privacy Policy | All rights reserved</p>
            </body>
            </html>
            """,
            for: messageId
        )

        let loadedPreview = await pipeline.loadPreview(
            request: EmailPreviewPipelineRequest(
                messageId: messageId,
                bodyStorageURI: nil,
                bodyText: """
                App Store Connect

                Dear Kevin Thau,

                Version 1.0 (37) for Stickys has completed processing.

                App Name: Stickys
                Version Number: 1.0
                Build Number: 37
                """,
                cleanedSnippet: "Dear Kevin Thau,",
                senderName: nil,
                senderEmail: "no_reply@email.apple.com",
                subject: subject,
                isNewsletter: false,
                isForwardedEmail: false,
                cleanupMode: .none,
                isDarkMode: false
            )
        )
        let preview = try XCTUnwrap(loadedPreview)

        guard case .transactional(let model) = preview else {
            XCTFail("Expected transactional preview, got \(preview)")
            return
        }

        XCTAssertEqual(model.title, subject)
        XCTAssertEqual(model.subtitle, "Stickys • Version 1.0 • Build 37")
        XCTAssertEqual(model.status, "Completed")
        XCTAssertEqual(model.sourceLabel, "App Store Connect")
        XCTAssertEqual(model.sourceDomain, "email.apple.com")
    }

    func testLoadPreview_buildsTransactionalCardForAppStoreConnectBetaApprovalEmail() async throws {
        let messageId = "preview-pipeline-app-store-connect-beta-\(UUID().uuidString)"
        defer { contentHandler.deleteHTML(for: messageId) }

        let subject = "Stickys (ios) has been approved for beta testing."
        _ = contentHandler.saveHTML(
            """
            <!DOCTYPE html>
            <html>
            <body>
              <table><tr><td>App Store Connect</td></tr></table>
              <p>Hello Kevin Thau,</p>
              <p>Build 1.0 (41) of your app has been approved for TestFlight beta testing.</p>
              <table id="details">
                <tr><td>App Name: Stickys</td></tr>
                <tr><td>App Apple ID: 6761548293</td></tr>
                <tr><td>Bundle Version Short String: 1.0</td></tr>
                <tr><td>Build Number: 41</td></tr>
                <tr><td>Platform: iOS</td></tr>
              </table>
              <p>If you haven't already invited testers, go to <a href="https://appstoreconnect.apple.com/apps/6761548293/testflight">build 1.0 (41)</a> in the TestFlight section of App Store Connect.</p>
              <p><a href="https://developer.apple.com/app-store/review/guidelines/">App Store Review Guidelines</a></p>
            </body>
            </html>
            """,
            for: messageId
        )

        let loadedPreview = await pipeline.loadPreview(
            request: EmailPreviewPipelineRequest(
                messageId: messageId,
                bodyStorageURI: nil,
                bodyText: """
                App Store Connect

                Hello Kevin Thau,

                Build 1.0 (41) of your app has been approved for TestFlight beta testing.

                App Name: Stickys
                App Apple ID: 6761548293
                Bundle Version Short String: 1.0
                Build Number: 41
                Platform: iOS
                """,
                cleanedSnippet: "Hello Kevin Thau,",
                senderName: nil,
                senderEmail: "no_reply@email.apple.com",
                subject: subject,
                isNewsletter: false,
                isForwardedEmail: false,
                cleanupMode: .none,
                isDarkMode: false
            )
        )
        let preview = try XCTUnwrap(loadedPreview)

        guard case .transactional(let model) = preview else {
            XCTFail("Expected transactional preview, got \(preview)")
            return
        }

        XCTAssertEqual(model.title, subject)
        XCTAssertEqual(model.subtitle, "Stickys • Version 1.0 • Build 41")
        XCTAssertEqual(model.status, "Approved")
        XCTAssertEqual(model.sourceLabel, "App Store Connect")
        XCTAssertEqual(model.sourceDomain, "email.apple.com")
    }

    func testLoadPreview_buildsTransactionalCardForAppleDeveloperProgramAgreementEmail() async throws {
        // End-to-end: the classifier scores the stored HTML as a newsletter
        // (Apple's unsubscribe footer, five tables), and sync flags the row the
        // same way, yet the pipeline must route the native transactional card
        // instead of the newsletter card or the rendered-HTML snapshot the chat
        // showed as an Apple logo over a blank card.
        // Revert-check: `EmailPreviewPipeline.routesDeveloperProgramNoticeToTransactionalCard`
        // feeding `nativePreviewCardRoutes` is what puts `.transactional` ahead
        // of the newsletter route; without it this returns `.newsletter`.
        let messageId = "preview-pipeline-apple-developer-agreement-\(UUID().uuidString)"
        defer { contentHandler.deleteHTML(for: messageId) }

        let subject = "Updated Apple Developer Program License Agreement Now Available"
        _ = contentHandler.saveHTML(
            """
              <!DOCTYPE html>
              <html>
              <body>
                  <table><tr><td><img src="https://www.apple.com/images/apple-logo.png" width="40" height="40" alt="Apple"></td></tr></table>
                  <table><tr><td><p>The <a href="https://developer.apple.com/support/terms/">Apple Developer Program License Agreement</a> has been updated and is now available. In order to update your existing apps, create new in-app purchases, and submit new apps to the App Store, the Account Holder must review and accept the updated agreement by <a href="https://developer.apple.com/account">sign in to your account</a> on the Apple Developer website.</p></td></tr></table>
                  <table><tr><td><p>If you have any questions, <a href="https://developer.apple.com/contact/">contact us</a>.</p><p>Best regards,<br>Apple Developer Relations</p></td></tr></table>
                  <table><tr><td><p>If you prefer not to receive commercial email from Apple, or if you've changed your email address, please <a href="https://developer.apple.com/account/preferences">update your email preferences</a> or <a href="https://developer.apple.com/unsubscribe">unsubscribe</a>.</p></td></tr></table>
                  <table><tr><td><p>TM and &copy; 2026 Apple Inc. One Apple Park Way, MS 96-DM, Cupertino, CA 95014.</p><p><a href="https://www.apple.com/legal/privacy/">Privacy Policy</a> | <a href="https://appleid.apple.com">My Apple Account</a> | All Rights Reserved</p></td></tr></table>
              </body>
              </html>
            """,
            for: messageId
        )

        let loadedPreview = await pipeline.loadPreview(
            request: EmailPreviewPipelineRequest(
                messageId: messageId,
                bodyStorageURI: nil,
                bodyText: """
                The Apple Developer Program License Agreement has been updated and is now available. In order to update your existing apps, create new in-app purchases, and submit new apps to the App Store, the Account Holder must review and accept the updated agreement by signing in to your account on the Apple Developer website.

                If you have any questions, contact us.

                Best regards,
                Apple Developer Relations
                """,
                cleanedSnippet: "The Apple Developer Program License Agreement has been updated and is now available.",
                senderName: "Apple Developer",
                senderEmail: "developer@insideapple.apple.com",
                subject: subject,
                isNewsletter: true,
                isForwardedEmail: false,
                cleanupMode: .none,
                isDarkMode: false
            )
        )
        let preview = try XCTUnwrap(loadedPreview)

        guard case .transactional(let model) = preview else {
            XCTFail("Expected transactional preview, got \(preview)")
            return
        }

        XCTAssertEqual(model.title, subject)
        XCTAssertEqual(model.subtitle, "Account Holder must review and accept")
        XCTAssertEqual(model.status, "Action Required")
        XCTAssertEqual(model.actionLabel, "sign in to your account")
        XCTAssertEqual(model.sourceLabel, "Apple Developer")
        XCTAssertEqual(model.sourceDomain, "insideapple.apple.com")
    }

    func testNativePreviewCardRoutes_nintendoPurchaseNoticeRoutesTransactionalForPersonToPersonVerdict() {
        // Pins the gate and the route list; that `buildPreview` wires them
        // together is `testLoadPreview_nintendoNoticeWithPersonToPersonVerdict_buildsTransactionalCard`.
        // Revert-check: dropping the sender check from
        // `NintendoPurchasePreviewExtractor.isPurchaseNotice` lets the lookalike through.
        let source = personToPersonNintendoSource(bodyText: NintendoNoticeFixtures.renewalBodyText)

        let routesNotice = EmailPreviewPipeline.routesNintendoPurchaseNoticeToTransactionalCard(
            senderEmail: NintendoNoticeFixtures.senderEmail,
            subject: NintendoNoticeFixtures.renewalSubject,
            previewSource: source
        )
        XCTAssertTrue(routesNotice)
        XCTAssertEqual(
            EmailPreviewPipeline.nativePreviewCardRoutes(
                isNewsletter: false,
                isForwardedEmail: false,
                classificationKind: source.classification.kind,
                isDeterministicTransactionalNotice: routesNotice
            ),
            [.transactional]
        )
        XCTAssertFalse(EmailPreviewPipeline.routesNintendoPurchaseNoticeToTransactionalCard(
            senderEmail: "no-reply@accounts.nintendo.com.example.org",
            subject: NintendoNoticeFixtures.renewalSubject,
            previewSource: source
        ))
    }

    func testLoadPreview_nintendoNoticeWithPersonToPersonVerdict_buildsTransactionalCard() async throws {
        // Revert-check: dropping `routesNintendoPurchaseNoticeToTransactionalCard`
        // from `buildPreview`'s `isDeterministicTransactionalNotice` leaves a
        // person-to-person verdict with no native route, so the chat shows
        // the rendered-HTML snapshot of the notice text.
        let preview = try await loadPreviewForPersonToPersonNintendoSource(
            bodyText: NintendoNoticeFixtures.renewalBodyText,
            senderEmail: NintendoNoticeFixtures.senderEmail,
            subject: NintendoNoticeFixtures.renewalSubject
        )

        guard case .transactional(let model) = preview else {
            XCTFail("Expected transactional preview, got \(preview)")
            return
        }

        XCTAssertEqual(model.status, "Auto-Renewal")
        XCTAssertEqual(model.sourceLabel, "Nintendo")
    }

    func testLoadPreview_nintendoRefundWithPersonToPersonVerdict_keepsHTMLSnapshot() async throws {
        // Revert-check: removing `reportsOtherOutcome` from
        // `NintendoPurchasePreviewExtractor.isPurchaseNotice` routes this refund
        // to the card, which shows it as "Purchased".
        let preview = try await loadPreviewForPersonToPersonNintendoSource(
            bodyText: """
            We have refunded your recent digital purchase from Nintendo.

            Transaction ID: 52724694283
            Price: $49.99
            """,
            senderEmail: "support@nintendo.com",
            subject: "Your transaction with Nintendo"
        )

        guard case .html = preview else {
            XCTFail("Expected HTML preview, got \(preview)")
            return
        }
    }

    func testLoadPreview_buildsTransactionalCardForNintendoAutomaticRenewalEmail() async throws {
        // End-to-end from stored HTML: the chat showed this notice as the
        // rendered-HTML snapshot (two screens of serif body text).
        // HONEST SCOPE: whether the classifier calls this fixture transactional
        // depends on scoring this test does not pin, so on its own it cannot
        // prove the route; `testLoadPreview_nintendoNoticeWithPersonToPersonVerdict_buildsTransactionalCard`
        // does. What it pins is that the
        // stored message reaches the Nintendo card's fields through the real
        // source loader. Revert-check: removing the `NintendoPurchasePreviewExtractor`
        // branch from `TransactionalPreviewBuilder.buildPreview` fails the
        // field assertions whichever route the classifier picks.
        let messageId = "preview-pipeline-nintendo-renewal-\(UUID().uuidString)"
        defer { contentHandler.deleteHTML(for: messageId) }

        _ = contentHandler.saveHTML(
            NintendoNoticeFixtures.html(from: NintendoNoticeFixtures.renewalBodyText),
            for: messageId
        )

        let loadedPreview = await pipeline.loadPreview(
            request: EmailPreviewPipelineRequest(
                messageId: messageId,
                bodyStorageURI: nil,
                bodyText: NintendoNoticeFixtures.renewalBodyText,
                cleanedSnippet: "This is an automatically generated email from Nintendo.",
                senderName: NintendoNoticeFixtures.senderName,
                senderEmail: NintendoNoticeFixtures.senderEmail,
                subject: NintendoNoticeFixtures.renewalSubject,
                isNewsletter: false,
                isForwardedEmail: false,
                cleanupMode: .none,
                isDarkMode: false
            )
        )
        let preview = try XCTUnwrap(loadedPreview)

        guard case .transactional(let model) = preview else {
            XCTFail("Expected transactional preview, got \(preview)")
            return
        }

        XCTAssertEqual(model.title, "Nintendo Switch Online + Expansion Pack")
        XCTAssertEqual(model.subtitle, "Individual 12-month (365-day) membership")
        XCTAssertEqual(model.amount, "$49.99")
        XCTAssertEqual(model.status, "Auto-Renewal")
        XCTAssertEqual(model.detailLine, "Turn off auto-renewal by 10/30/2027 06:58 PDT")
        XCTAssertEqual(model.sourceLabel, "Nintendo")
        XCTAssertEqual(model.sourceDomain, "accounts.nintendo.com")
    }

    func testLoadPreview_longTailRichHTMLReturnsSnapshotHTMLPayload() async throws {
        let messageId = "preview-pipeline-rich-html-fallback-\(UUID().uuidString)"
        defer { contentHandler.deleteHTML(for: messageId) }

        _ = contentHandler.saveHTML(
            """
            <!DOCTYPE html>
            <html>
            <body>
              <table role="presentation" width="100%">
                <tr><td><img src="https://cdn.example.com/hero.jpg" width="640" height="240" alt=""></td></tr>
                <tr><td><h1>Forwarded design proof</h1></td></tr>
                <tr><td><p>This rich HTML does not qualify for a native card.</p></td></tr>
              </table>
            </body>
            </html>
            """,
            for: messageId
        )

        let loadedPreview = await pipeline.loadPreview(
            request: EmailPreviewPipelineRequest(
                messageId: messageId,
                bodyStorageURI: nil,
                bodyText: "Forwarded design proof",
                cleanedSnippet: nil,
                senderName: "Designer",
                senderEmail: "designer@example.com",
                subject: "Fwd: Design proof",
                isNewsletter: false,
                isForwardedEmail: true,
                cleanupMode: .none,
                isDarkMode: false
            )
        )
        let preview = try XCTUnwrap(loadedPreview)

        guard case .html(let payload) = preview else {
            XCTFail("Expected snapshot-backed HTML payload, got \(preview)")
            return
        }

        XCTAssertTrue(payload.html.contains("Forwarded design proof"))
        XCTAssertTrue(payload.previewCacheKey.contains("mode:html-preview"))
    }

    /// The card's HTML is cleaned with the row's sender, so the wrapped HTML kept for one
    /// sender is not another's. The two requests of one sender differ in their snippet, which
    /// the card's own key holds and the wrapped HTML's does not: they share the wrapped HTML,
    /// which a payload shows by its storage identity.
    ///
    /// Revert-check: the `sender:` component of
    /// `EmailPreviewPipeline.wrappedPreviewHTMLVariantKey`.
    func testLoadPreview_wrappedHTML_isKeptForTheSenderItWasCleanedWith() async throws {
        let messageId = "preview-pipeline-wrapped-sender-\(UUID().uuidString)"
        defer { contentHandler.deleteHTML(for: messageId) }
        _ = contentHandler.saveHTML(
            """
            <!DOCTYPE html>
            <html>
            <body>
              <table role="presentation" width="100%">
                <tr><td><img src="https://cdn.example.com/hero.jpg" width="640" height="240" alt=""></td></tr>
                <tr><td><h1>Design proof</h1></td></tr>
                <tr><td><p>This rich HTML does not qualify for a native card.</p></td></tr>
              </table>
            </body>
            </html>
            """,
            for: messageId
        )
        func payload(snippet: String, sender: SignatureSender) async -> HTMLPreviewPayload? {
            let preview = await pipeline.loadPreview(
                request: EmailPreviewPipelineRequest(
                    messageId: messageId,
                    bodyStorageURI: nil,
                    bodyText: "Design proof",
                    cleanedSnippet: snippet,
                    senderName: "Designer",
                    senderEmail: "designer@example.com",
                    subject: "Design proof",
                    isNewsletter: false,
                    isForwardedEmail: false,
                    cleanupMode: .quotedAndSignature,
                    sender: sender,
                    isDarkMode: false
                )
            )
            guard case .html(let payload)? = preview else { return nil }
            return payload
        }
        let designer = SignatureSender(displayName: "Dana Designer", address: "designer@example.com")
        let renamed = SignatureSender(displayName: "Dana Draftsman", address: "designer@example.com")

        let loadedFirst = await payload(snippet: "One", sender: designer)
        let loadedSameSender = await payload(snippet: "Two", sender: designer)
        let loadedOtherSender = await payload(snippet: "Three", sender: renamed)
        let first = try XCTUnwrap(loadedFirst, "Fixture: this body must be shown as an HTML snapshot")
        let sameSender = try XCTUnwrap(loadedSameSender)
        let otherSender = try XCTUnwrap(loadedOtherSender)

        XCTAssertEqual(first.htmlStorageIdentity, sameSender.htmlStorageIdentity, "Fixture: a changed snippet alone shares the wrapped HTML")
        XCTAssertNotEqual(first.htmlStorageIdentity, otherSender.htmlStorageIdentity)
    }

    func testLoadPreview_unusableStoredHTMLFallsBackToPlainTextPreview() async throws {
        let messageId = "preview-pipeline-plain-fallback-\(UUID().uuidString)"
        defer { contentHandler.deleteHTML(for: messageId) }

        _ = contentHandler.saveHTML(
            """
            <html><body><div style="display: none;">Tracking shell</div></body></html>
            """,
            for: messageId
        )

        let loadedPreview = await pipeline.loadPreview(
            request: EmailPreviewPipelineRequest(
                messageId: messageId,
                bodyStorageURI: nil,
                bodyText: "Invoice paid\nhttps://example.com/receipt",
                cleanedSnippet: nil,
                senderName: "Billing",
                senderEmail: "billing@example.com",
                subject: "Invoice paid",
                isNewsletter: false,
                isForwardedEmail: true,
                cleanupMode: .none,
                isDarkMode: false
            )
        )
        let preview = try XCTUnwrap(loadedPreview)

        guard case .html(let payload) = preview else {
            XCTFail("Expected HTML fallback preview, got \(preview)")
            return
        }

        XCTAssertTrue(payload.html.contains("Invoice paid"))
        XCTAssertTrue(payload.html.contains("https://example.com/receipt"))
        XCTAssertTrue(payload.previewCacheKey.contains("plainText:"))
    }

    func testLoadPreview_unusableMessageFileKeepsStorageURIHTMLFallback() async throws {
        let messageId = "preview-pipeline-storage-fallback-\(UUID().uuidString)"
        let storageURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(messageId)-storage.html")
        defer {
            contentHandler.deleteHTML(for: messageId)
            try? FileManager.default.removeItem(at: storageURL)
        }

        _ = contentHandler.saveHTML(
            """
            <html><body><div style="display: none;">Tracking shell</div></body></html>
            """,
            for: messageId
        )
        try """
        <!DOCTYPE html>
        <html>
        <body>
          <h1>Storage preview content</h1>
          <p>Renderable fallback HTML.</p>
        </body>
        </html>
        """.write(to: storageURL, atomically: true, encoding: .utf8)

        let loadedPreview = await pipeline.loadPreview(
            request: EmailPreviewPipelineRequest(
                messageId: messageId,
                bodyStorageURI: storageURL.path,
                bodyText: "https://tracking.example.com/open\nStorage preview content",
                cleanedSnippet: nil,
                senderName: "Sender",
                senderEmail: "sender@example.com",
                subject: "Storage",
                isNewsletter: false,
                isForwardedEmail: true,
                cleanupMode: .none,
                isDarkMode: false
            )
        )
        let preview = try XCTUnwrap(loadedPreview)

        guard case .html(let payload) = preview else {
            XCTFail("Expected storage HTML fallback preview, got \(preview)")
            return
        }

        XCTAssertTrue(payload.html.contains("Storage preview content"))
        XCTAssertFalse(payload.previewCacheKey.contains("plainText:"))
    }

    func testLoadPreview_rejectedMessageFileRefreshesWhenStorageFallbackAppears() async throws {
        let messageId = "preview-pipeline-storage-refresh-\(UUID().uuidString)"
        let storageURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(messageId)-storage.html")
        defer {
            contentHandler.deleteHTML(for: messageId)
            try? FileManager.default.removeItem(at: storageURL)
        }

        _ = contentHandler.saveHTML(
            """
            <html><body><div style="display: none;">Tracking shell</div></body></html>
            """,
            for: messageId
        )

        let request = EmailPreviewPipelineRequest(
            messageId: messageId,
            bodyStorageURI: storageURL.path,
            bodyText: "Plain fallback token",
            cleanedSnippet: nil,
            senderName: "Sender",
            senderEmail: "sender@example.com",
            subject: "Storage",
            isNewsletter: false,
            isForwardedEmail: true,
            cleanupMode: .none,
            isDarkMode: false
        )

        let loadedFirstPreview = await pipeline.loadPreview(request: request)
        let firstPreview = try XCTUnwrap(loadedFirstPreview)
        guard case .html(let firstPayload) = firstPreview else {
            XCTFail("Expected plain fallback HTML preview, got \(firstPreview)")
            return
        }

        XCTAssertTrue(firstPayload.html.contains("Plain fallback token"))
        XCTAssertFalse(firstPayload.html.contains("Storage fallback token"))

        try """
        <!DOCTYPE html>
        <html>
        <body>
          <h1>Storage fallback token</h1>
          <p>Renderable fallback HTML.</p>
        </body>
        </html>
        """.write(to: storageURL, atomically: true, encoding: .utf8)

        let loadedSecondPreview = await pipeline.loadPreview(request: request)
        let secondPreview = try XCTUnwrap(loadedSecondPreview)
        guard case .html(let secondPayload) = secondPreview else {
            XCTFail("Expected storage HTML fallback preview, got \(secondPreview)")
            return
        }

        XCTAssertTrue(secondPayload.html.contains("Storage fallback token"))
        XCTAssertFalse(secondPayload.html.contains("Plain fallback token"))
        XCTAssertFalse(secondPayload.previewCacheKey.contains("plainText:"))
    }

    /// In a dark app the payload carries the appearance of the page its HTML was given, which the
    /// web view takes: light for an email that sets its own colors, dark for one that sets none
    /// and for the app's own page of a plain-text body, whose quotes it styles for both.
    ///
    /// Revert-checks: `isDarkMode: request.isDarkMode` in place of `HTMLPreviewPage.isDark` for
    /// the main payload and for the fallback's, and the `plainTextStylesID` line in
    /// `HTMLPreviewPage.inDarkMode(for:)`.
    func testLoadPreview_darkMode_payloadTakesThePagesAppearance() async throws {
        // With no preview source the pipeline takes its fallback, which loads the HTML itself.
        let fallbackPipeline = EmailPreviewPipeline(
            previewSourceLoader: NoEmailPreviewSourceLoader(),
            htmlContentLoader: HTMLContentLoader(
                contentHandler: contentHandler,
                sanitizer: .shared,
                recoveryService: NoopHTMLContentRecoverer()
            ),
            renderedMessageCache: renderedMessageCache
        )
        func payload(
            html: String?,
            bodyText: String? = nil,
            from pipeline: EmailPreviewPipeline
        ) async throws -> HTMLPreviewPayload {
            let messageId = "preview-pipeline-page-\(UUID().uuidString)"
            defer { contentHandler.deleteHTML(for: messageId) }
            if let html { _ = contentHandler.saveHTML(html, for: messageId) }
            let preview = await pipeline.loadPreview(request: EmailPreviewPipelineRequest(
                messageId: messageId,
                bodyStorageURI: nil,
                bodyText: bodyText,
                cleanedSnippet: nil,
                senderName: "A Sender",
                senderEmail: "sender@example.com",
                subject: "Hello",
                isNewsletter: false,
                isForwardedEmail: true,
                cleanupMode: .none,
                isDarkMode: true
            ))
            var payload: HTMLPreviewPayload?
            if case .html(let value) = preview { payload = value }
            return try XCTUnwrap(payload, "Expected an HTML preview, got \(String(describing: preview))")
        }

        for source in [pipeline!, fallbackPipeline] {
            let authored = try await payload(
                html: "<html><body style=\"color:#111\"><p>Your statement is ready.</p></body></html>",
                from: source
            )
            XCTAssertFalse(authored.isDarkMode)

            let unstyled = try await payload(
                html: "<html><body><p>Your statement is ready.</p></body></html>",
                from: source
            )
            XCTAssertTrue(unstyled.isDarkMode)
        }

        let plain = try await payload(
            html: nil,
            bodyText: "Thanks, got it.\n\nOn Dec 10, 2026, at 8:41 PM, A Sender <sender@example.com> wrote:\n> Your statement is ready.",
            from: pipeline
        )
        XCTAssertTrue(plain.html.contains("esc-plain-text-styles"))
        XCTAssertTrue(plain.isDarkMode)
    }

    /// Revert-check: the `.reservationSummary` step in `EmailPreviewPipeline.buildPreview`.
    func testLoadPreview_reservationRoutedAsCalendarEvent_buildsReservationSummaryCard() async throws {
        let preview = try await loadReservationFixturePreview(isLikelyCalendarInvite: true)

        guard case .reservationSummary(let model) = preview else {
            XCTFail("Expected reservation summary preview, got \(String(describing: preview))")
            return
        }

        XCTAssertEqual(model.title, "Tennis Reservation – with Pro")
        XCTAssertEqual(model.dateTimeLine, "Sunday, Nov 1 • 1:00 – 2:00 PM")
        XCTAssertEqual(model.locationLine, "East Court")
    }

    /// A reservation-shaped mail the row gate did not route as a calendar event (no .ics)
    /// keeps the card the pipeline gave it before.
    ///
    /// Revert-check: the `request.isLikelyCalendarInvite` condition on that step.
    func testLoadPreview_reservationNotRoutedAsCalendarEvent_doesNotBuildReservationCard() async throws {
        let preview = try await loadReservationFixturePreview(isLikelyCalendarInvite: false)

        if case .reservationSummary = preview {
            XCTFail("A row without the calendar-event gate must not get the reservation card")
        }
    }

    /// A BuildingLink package notification reaches its card from stored HTML through the real
    /// source loader, ahead of whatever the classifier says of it: the chat drew these as the
    /// HTML snapshot, a tall card of tiny serif text and app badges.
    ///
    /// Revert-check: the `.buildingNotification` step in `EmailPreviewPipeline.buildPreview`.
    func testLoadPreview_buildingLinkNotification_buildsBuildingNotificationCard() async throws {
        let preview = try await loadBuildingLinkFixturePreview(isForwardedEmail: false)

        guard case .buildingNotification(let model) = preview else {
            XCTFail("Expected building notification preview, got \(String(describing: preview))")
            return
        }

        XCTAssertEqual(model.title, "Amazon")
        XCTAssertEqual(model.status, .delivered)
        XCTAssertEqual(model.comment, "Placed by the service door")
        XCTAssertEqual(model.trackingNumber, "TBA123456789012")
        XCTAssertEqual(model.sourceLabel, "100 Main Street")
        XCTAssertEqual(model.unitLabel, "4,5B")
    }

    /// A forwarded notification is someone's message about it, and keeps the card it had.
    ///
    /// Revert-check: the `!request.isForwardedEmail` condition on that step.
    func testLoadPreview_forwardedBuildingLinkNotification_doesNotBuildBuildingNotificationCard() async throws {
        let preview = try await loadBuildingLinkFixturePreview(isForwardedEmail: true)

        if case .buildingNotification = preview {
            XCTFail("A forwarded notification must not get the building notification card")
        }
    }

    /// A page shared from Safari reaches its link card from stored HTML through the real source
    /// loader, ahead of whatever the classifier says of it: the chat drew it as the HTML
    /// snapshot, the whole article in tiny serif text.
    ///
    /// Revert-check: the `.sharedLink` step in `EmailPreviewPipeline.buildPreview`.
    func testLoadPreview_safariSharedPage_buildsSharedLinkCard() async throws {
        let preview = try await loadSharedLinkFixturePreview(isForwardedEmail: false)

        guard case .sharedLink(let model) = preview else {
            XCTFail("Expected shared link preview, got \(String(describing: preview))")
            return
        }

        XCTAssertEqual(model.title, SharedLinkFixture.headline)
        XCTAssertEqual(model.pageURL, SharedLinkFixture.pageURL)
        XCTAssertEqual(model.imageURL, SharedLinkFixture.imageURL)
        XCTAssertEqual(model.sourceLabel, "example-times.com")
    }

    /// A forwarded share is someone's message about it, and keeps the card it had.
    ///
    /// Revert-check: the `!request.isForwardedEmail` condition on that step.
    func testLoadPreview_forwardedSafariSharedPage_doesNotBuildSharedLinkCard() async throws {
        let preview = try await loadSharedLinkFixturePreview(isForwardedEmail: true)

        if case .sharedLink = preview {
            XCTFail("A forwarded share must not get the shared link card")
        }
    }

    /// A sign-in code email reaches its card from stored HTML through the real source loader: the
    /// chat drew it as the HTML snapshot, and the code was only to be had by opening the email.
    ///
    /// Revert-check: the `.verificationCode` step in `EmailPreviewPipeline.buildPreview`.
    func testLoadPreview_signInCodeEmail_buildsVerificationCodeCard() async throws {
        let preview = await loadVerificationCodeFixturePreview(isForwardedEmail: false)

        guard case .verificationCode(let model) = preview else {
            XCTFail("Expected verification code preview, got \(String(describing: preview))")
            return
        }

        XCTAssertEqual(model.copyText, VerificationCodeFixture.code)
        XCTAssertEqual(model.title, "Sign-in code")
        XCTAssertEqual(model.lifetime, "Works for 10 minutes")
        XCTAssertEqual(model.sourceLabel, VerificationCodeFixture.senderName)
    }

    /// A forwarded code is someone's message about it, and keeps the card it had.
    ///
    /// Revert-check: the `!request.isForwardedEmail` condition on that step.
    func testLoadPreview_forwardedSignInCodeEmail_doesNotBuildVerificationCodeCard() async throws {
        let preview = await loadVerificationCodeFixturePreview(isForwardedEmail: true)

        if case .verificationCode = preview {
            XCTFail("A forwarded code must not get the verification code card")
        }
    }

    /// A message typed in a mail app keeps its preview, whatever it says of a code: the markup that
    /// tells it apart has to survive the stored HTML's way to the builder.
    ///
    /// Revert-check: the `isWrittenInAMailApp` condition in
    /// `VerificationCodePreviewBuilder.buildPreview`.
    func testLoadPreview_codeInAPersonsMessage_doesNotBuildVerificationCodeCard() async throws {
        let words = "Your verification code is 482913. It expires in 10 minutes. Dinner is at 7, bring wine! Anna"
        for html in [
            "<div dir=\"ltr\">\(words)</div>",
            "<html><head></head><body dir=\"auto\">\(words)</body></html>",
            "<html><body style=\"overflow-wrap: break-word; -webkit-nbsp-mode: space; line-break: after-white-space;\">\(words)</body></html>",
            "<html><body><div class=\"WordSection1\"><p class=\"MsoNormal\">\(words)</p></div></body></html>"
        ] {
            let preview = await loadVerificationCodeFixturePreview(isForwardedEmail: false, html: html)
            if case .verificationCode = preview { XCTFail("A card hides what the person wrote: \(html)") }
        }
    }

    private func loadVerificationCodeFixturePreview(
        isForwardedEmail: Bool,
        html: String = VerificationCodeFixture.html
    ) async -> EmailPreviewRenderModel? {
        let messageId = "preview-pipeline-code-\(UUID().uuidString)"
        defer { contentHandler.deleteHTML(for: messageId) }
        _ = contentHandler.saveHTML(html, for: messageId)

        return await pipeline.loadPreview(
            request: EmailPreviewPipelineRequest(
                messageId: messageId,
                bodyStorageURI: nil,
                bodyText: VerificationCodeFixture.plainText,
                cleanedSnippet: nil,
                senderName: VerificationCodeFixture.senderName,
                senderEmail: VerificationCodeFixture.senderEmail,
                subject: VerificationCodeFixture.subject,
                isNewsletter: false,
                isForwardedEmail: isForwardedEmail,
                cleanupMode: .none,
                isDarkMode: true
            )
        )
    }

    private func loadSharedLinkFixturePreview(isForwardedEmail: Bool) async throws -> EmailPreviewRenderModel? {
        let messageId = "preview-pipeline-sharedlink-\(UUID().uuidString)"
        defer { contentHandler.deleteHTML(for: messageId) }
        _ = contentHandler.saveHTML(SharedLinkFixture.html(), for: messageId)

        return await pipeline.loadPreview(
            request: EmailPreviewPipelineRequest(
                messageId: messageId,
                bodyStorageURI: nil,
                bodyText: SharedLinkFixture.pageURL + "\n\n" + SharedLinkFixture.headline + "\n\n" + SharedLinkFixture.openingParagraph,
                cleanedSnippet: nil,
                senderName: "A Sender",
                senderEmail: "sender@example.com",
                subject: SharedLinkFixture.subject,
                isNewsletter: false,
                isForwardedEmail: isForwardedEmail,
                cleanupMode: .none,
                isDarkMode: false
            )
        )
    }

    private func loadBuildingLinkFixturePreview(isForwardedEmail: Bool) async throws -> EmailPreviewRenderModel? {
        let messageId = "preview-pipeline-buildinglink-\(UUID().uuidString)"
        defer { contentHandler.deleteHTML(for: messageId) }
        _ = contentHandler.saveHTML(BuildingLinkNotificationFixture.html(), for: messageId)

        return await pipeline.loadPreview(
            request: EmailPreviewPipelineRequest(
                messageId: messageId,
                bodyStorageURI: nil,
                bodyText: "To: 4,5B, 100 Main Street The following Event has been closed by: Sam Rivera on 12/02/2026 14:35",
                cleanedSnippet: nil,
                senderName: BuildingLinkNotificationFixture.senderName,
                senderEmail: BuildingLinkNotificationFixture.senderEmail,
                subject: BuildingLinkNotificationFixture.amazonSubject,
                isNewsletter: false,
                isForwardedEmail: isForwardedEmail,
                cleanupMode: .none,
                isDarkMode: false
            )
        )
    }

    private func loadReservationFixturePreview(isLikelyCalendarInvite: Bool) async throws -> EmailPreviewRenderModel? {
        let messageId = "preview-pipeline-reservation-\(UUID().uuidString)"
        defer { contentHandler.deleteHTML(for: messageId) }
        _ = contentHandler.saveHTML(ReservationEmailFixture.html, for: messageId)

        return await pipeline.loadPreview(
            request: EmailPreviewPipelineRequest(
                messageId: messageId,
                bodyStorageURI: nil,
                bodyText: ReservationEmailFixture.bodyText,
                cleanedSnippet: nil,
                senderName: ReservationEmailFixture.senderName,
                senderEmail: ReservationEmailFixture.senderEmail,
                subject: ReservationEmailFixture.subject,
                isNewsletter: false,
                isForwardedEmail: false,
                cleanupMode: .none,
                isDarkMode: false,
                isLikelyCalendarInvite: isLikelyCalendarInvite
            )
        )
    }

    private func personToPersonNintendoSource(bodyText: String) -> EmailPreviewSource {
        EmailPreviewSource(
            messageId: "nintendo-route-\(UUID().uuidString)",
            sourceSignature: "sig",
            canonicalHTML: NintendoNoticeFixtures.html(from: bodyText),
            plainText: bodyText,
            extractedText: nil,
            extractedImages: [],
            htmlSummary: EmailPreviewHTMLSummary(
                h1Text: nil,
                h2Text: nil,
                titleText: nil,
                preheaderText: nil,
                actionLinkTexts: []
            ),
            classification: EmailPreviewClassification(
                kind: .personToPerson,
                newsletterScore: 0,
                transactionalScore: 26,
                signals: [.transactionalKeywords, .replyChainMarkers]
            )
        )
    }

    /// Runs the real `buildPreview` over a source whose classifier verdict is
    /// fixed, so the only way to a native card is the deterministic route.
    private func loadPreviewForPersonToPersonNintendoSource(
        bodyText: String,
        senderEmail: String,
        subject: String
    ) async throws -> EmailPreviewRenderModel {
        let source = personToPersonNintendoSource(bodyText: bodyText)
        let htmlLoader = HTMLContentLoader(
            contentHandler: contentHandler,
            sanitizer: .shared,
            recoveryService: NoopHTMLContentRecoverer()
        )
        let pipeline = EmailPreviewPipeline(
            previewSourceLoader: FixedEmailPreviewSourceLoader(source: source),
            htmlContentLoader: htmlLoader,
            renderedMessageCache: renderedMessageCache
        )
        let loadedPreview = await pipeline.loadPreview(
            request: EmailPreviewPipelineRequest(
                messageId: source.messageId,
                bodyStorageURI: nil,
                bodyText: bodyText,
                cleanedSnippet: nil,
                senderName: NintendoNoticeFixtures.senderName,
                senderEmail: senderEmail,
                subject: subject,
                isNewsletter: false,
                isForwardedEmail: false,
                cleanupMode: .none,
                isDarkMode: false
            )
        )
        return try XCTUnwrap(loadedPreview)
    }

    func testLoadPreviewRejectsSourceThatCompletesAfterAccountReopen() async throws {
        let htmlLoader = HTMLContentLoader(
            contentHandler: contentHandler,
            sanitizer: .shared,
            recoveryService: NoopHTMLContentRecoverer()
        )
        let sourceLoader = SuspendedEmailPreviewSourceLoader(
            source: EmailPreviewSource(
                messageId: "shared-message",
                sourceSignature: "old-account-source",
                canonicalHTML: "<html><body>OLD_ACCOUNT_PREVIEW</body></html>",
                plainText: "Old account preview",
                extractedText: "Old account preview",
                extractedImages: [],
                htmlSummary: EmailPreviewHTMLSummary(
                    h1Text: nil,
                    h2Text: nil,
                    titleText: nil,
                    preheaderText: nil,
                    actionLinkTexts: []
                ),
                classification: EmailPreviewClassification(
                    kind: .personToPerson,
                    newsletterScore: 0,
                    transactionalScore: 0,
                    signals: []
                )
            )
        )
        let pipeline = EmailPreviewPipeline(
            previewSourceLoader: sourceLoader,
            htmlContentLoader: htmlLoader,
            renderedMessageCache: renderedMessageCache
        )
        let request = EmailPreviewPipelineRequest(
            messageId: "shared-message",
            bodyStorageURI: nil,
            bodyText: "Old account preview",
            cleanedSnippet: nil,
            senderName: "Old Sender",
            senderEmail: "old@example.com",
            subject: "Old account",
            isNewsletter: false,
            isForwardedEmail: true,
            cleanupMode: .none,
            isDarkMode: false
        )

        let loadTask = Task {
            await pipeline.loadPreview(request: request)
        }
        await sourceLoader.waitUntilStarted()

        contentHandler.closeAccountWork()
        try await contentHandler.deleteAllHTMLFromClosedAccount()
        await renderedMessageCache.closeAccountWorkAndClear()
        try contentHandler.reopenAccountWork()
        await renderedMessageCache.reopenAccountWork()

        await sourceLoader.resume()
        let preview = await loadTask.value

        XCTAssertNil(preview)
        let artifacts = await renderedMessageCache.artifacts(
            messageId: "shared-message",
            sourceSignature: "old-account-source"
        )
        XCTAssertNil(artifacts)
    }
}

private struct NoopHTMLContentRecoverer: HTMLContentRecovering {
    func recoverHTMLContent(messageId: String) async -> String? {
        nil
    }
}

private struct NoEmailPreviewSourceLoader: EmailPreviewSourceLoading {
    func loadPreviewSource(
        messageId: String,
        bodyStorageURI: String?,
        bodyText: String?,
        senderEmail: String?,
        subject: String?,
        allowRecovery: Bool
    ) async -> EmailPreviewSource? {
        nil
    }
}

private struct FixedEmailPreviewSourceLoader: EmailPreviewSourceLoading {
    let source: EmailPreviewSource

    func loadPreviewSource(
        messageId: String,
        bodyStorageURI: String?,
        bodyText: String?,
        senderEmail: String?,
        subject: String?,
        allowRecovery: Bool
    ) async -> EmailPreviewSource? {
        source
    }
}

private actor SuspendedEmailPreviewSourceLoader: EmailPreviewSourceLoading {
    private let source: EmailPreviewSource
    private var didStart = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var shouldRelease = false

    init(source: EmailPreviewSource) {
        self.source = source
    }

    func loadPreviewSource(
        messageId: String,
        bodyStorageURI: String?,
        bodyText: String?,
        senderEmail: String?,
        subject: String?,
        allowRecovery: Bool
    ) async -> EmailPreviewSource? {
        didStart = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }

        if !shouldRelease {
            await withCheckedContinuation { continuation in
                releaseContinuation = continuation
            }
        }
        return source
    }

    func waitUntilStarted() async {
        guard !didStart else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func resume() {
        shouldRelease = true
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}
