import XCTest
@testable import esc_chatmail

final class VerificationCodePreviewBuilderTests: XCTestCase {
    private let builder = VerificationCodePreviewBuilder()
    private let shownText = EmailPreviewDOMQuery(html: VerificationCodeFixture.html)?.plainText()

    func testBuildPreview_signInCodeEmail_readsCodeLifetimeAndSender() throws {
        let model = try XCTUnwrap(build(extractedText: shownText))

        XCTAssertEqual(model, VerificationCodePreviewModel(
            title: "Sign-in code",
            code: VerificationCodeFixture.code,
            copyText: VerificationCodeFixture.code,
            lifetime: "Works for 10 minutes",
            sourceLabel: VerificationCodeFixture.senderName
        ))
    }

    /// Revert-check: `case .none` in `VerificationCodePreviewBuilder.buildPreview`.
    func testBuildPreview_htmlWithoutTheCode_usesThePlainPart() {
        XCTAssertEqual(build(extractedText: "Your code is in the picture.")?.code, VerificationCodeFixture.code)
    }

    /// The two parts of one email giving different codes is no answer.
    ///
    /// Revert-check: the `pasteForm` comparison in `VerificationCodePreviewBuilder.buildPreview`.
    func testBuildPreview_partsThatDisagree_buildNothing() {
        XCTAssertNil(build(
            plainText: VerificationCodeFixture.plainText.replacingOccurrences(of: VerificationCodeFixture.code, with: "771305"),
            extractedText: shownText
        ))
    }

    /// The plain part stands in only for HTML that names no code. HTML that names two, or one it
    /// does not deliver, or that is too long to read, shows the reader something the card would
    /// hide.
    ///
    /// Revert-check: `case .unclear` falling to the plain part in
    /// `VerificationCodePreviewBuilder.buildPreview`.
    func testBuildPreview_htmlThatIsUnclear_isNotOverruledByThePlainPart() {
        let code = VerificationCodeFixture.code
        for shown in [
            "Your sign-in code is \(code). Your sign-in code is 771305. Each works for 10 minutes.",
            "Your sign-in code is 771305. Your sign-in code is 880416. Each works for 10 minutes.",
            "Got it, thanks!\nOn Dec 16, 2026, Example wrote:\nYour sign-in code is \(code).",
            "Your sign-in code is 771305. It works for 10 minutes. " + String(repeating: "More of the story. ", count: 700)
        ] {
            XCTAssertNil(build(extractedText: shown), String(shown.prefix(80)))
        }
    }

    /// A plain part that cannot be read, as one full of tracking links, leaves the code the HTML
    /// shows.
    func testBuildPreview_plainPartTooLongToRead_usesTheHTML() {
        let long = VerificationCodeFixture.plainText + String(repeating: " https://example.com/track", count: 700)
        XCTAssertEqual(build(plainText: long, extractedText: shownText)?.code, VerificationCodeFixture.code)
    }

    /// Revert-check: the `isReplyOrForwardSubject` guard.
    func testBuildPreview_replyOrForward_buildsNothing() {
        XCTAssertNil(build(extractedText: shownText, subject: "Re: \(VerificationCodeFixture.subject)"))
        XCTAssertNil(build(extractedText: shownText, subject: "Fwd: \(VerificationCodeFixture.subject)"))
    }

    func testBuildPreview_noSenderName_labelsWithTheDomain() {
        XCTAssertEqual(build(extractedText: shownText, senderName: nil)?.sourceLabel, "mail.example.com")
    }

    // MARK: - A person's message

    /// What each mail app writes around the same message. It says how long the code works, so its
    /// words pass for automated mail's, and the card would hide the dinner.
    ///
    /// Revert-check: `isWrittenInAMailApp` in `isCodeMail`, and in `buildPreview`.
    func testMessageWrittenInAMailApp_isNoCodeMail() {
        let words = "Your verification code is 482913. It expires in 10 minutes. Dinner is at 7, bring wine! Anna"
        let messages = [
            "Gmail": "<div dir=\"ltr\">\(words)</div>",
            "Gmail on a phone": "<div dir=\"auto\">\(words)</div>",
            "Gmail with a signature": "<div dir=\"ltr\"><div class=\"gmail_default\" style=\"color:#222\">\(words)</div>"
                + "<table><tr><td>Anna Example</td></tr></table></div>",
            "Apple Mail on a phone": "<html><head></head><body dir=\"auto\">\(words)</body></html>",
            "Apple Mail": "<html><body style=\"overflow-wrap: break-word; -webkit-nbsp-mode: space; line-break: after-white-space;\">\(words)</body></html>",
            "Outlook": "<html><body><div class=\"WordSection1\"><p class=\"MsoNormal\">\(words)</p></div></body></html>",
            "Outlook on the web": "<html><body><div class=\"elementToProof\" style=\"font-size:12pt\">\(words)</div></body></html>"
        ]
        for (app, html) in messages {
            XCTAssertFalse(RichContentClassifier.hasGenuineRichContentAfterCleanup(html), app)
            XCTAssertNil(build(
                canonicalHTML: html,
                plainText: words,
                extractedText: EmailPreviewDOMQuery(html: html)?.plainText(),
                subject: "Tonight"
            ), app)
        }
    }

    /// One message for each marker, so that none can go without a test noticing.
    ///
    /// Revert-check: any name in `mailAppMarkup`.
    func testIsWrittenInAMailApp_knowsEachMarker() {
        for marker in [
            "class=\"gmail_default\"", "class=\"gmail_signature\"", "class=\"gmail_quote\"", "class=\"gmail_attr\"",
            "class=\"MsoNormal\"", "class=\"MsoPlainText\"", "class=\"WordSection1\"", "class=\"elementToProof\"",
            "id=\"divRplyFwdMsg\"", "class=\"ydp1 yahoo-style-wrap\"", "class=\"protonmail_signature_block\"",
            "class=\"moz-signature\"", "class=\"moz-cite-prefix\"", "id=\"AppleMailSignature\"",
            "class=\"Apple-interchange-newline\"", "name=\"messageBodySection\"", "style=\"line-break: after-white-space;\""
        ] {
            XCTAssertTrue(VerificationCodePreviewBuilder.isWrittenInAMailApp("<table></table><div \(marker)>Hello</div>"), marker)
        }
        for template in ["class=\"button\"", "class=\"mso-hide\"", "id=\"signature\"", "style=\"line-break:auto\""] {
            XCTAssertFalse(VerificationCodePreviewBuilder.isWrittenInAMailApp("<table></table><div \(template)>Hello</div>"), template)
        }
    }

    /// A template for both directions names one as well.
    func testTemplateWithADirection_isCodeMail() {
        let html = "<html dir=\"ltr\"><body dir=\"ltr\"><div dir=\"ltr\"><table dir=\"ltr\"><tr><td>"
            + "Your verification code is 482913. It expires in 10 minutes.</td></tr></table></div></body></html>"
        XCTAssertFalse(VerificationCodePreviewBuilder.isWrittenInAMailApp(html))
        XCTAssertTrue(RichContentClassifier.hasGenuineRichContentAfterCleanup(html))
    }

    func testIsWrittenInAMailApp_repeatedInput_isLinear() {
        for unit in ["<div ", "<div a", "<div class=\"a ", "<div class=\"a b c d ", "<body dir", "line-break:", "class=\"", "<a class="] {
            let start = Date()
            _ = VerificationCodePreviewBuilder.isWrittenInAMailApp(String(repeating: unit, count: 200_000 / unit.utf8.count))
            XCTAssertLessThan(Date().timeIntervalSince(start), 1, unit)
        }
    }

    // MARK: - Routing to a card

    /// A code email that says little reads as a letter by the classifier's counts, and stayed a
    /// text bubble with nothing to copy from. "Just reply to this email" made one a cover letter.
    ///
    /// Revert-check: the `VerificationCodePreviewBuilder.isCodeMail` step in
    /// `RichContentClassifier.hasGenuineRichContent`.
    func testClassifier_shortCodeEmail_isRich() {
        XCTAssertTrue(RichContentClassifier.hasGenuineRichContentAfterCleanup(
            "<html><body><p>Your verification code is <b>482913</b>.</p><p>It expires in 10 minutes.</p></body></html>"
        ))
        XCTAssertTrue(RichContentClassifier.hasGenuineRichContentAfterCleanup(
            "<html><body><p>Hi Kevin,</p><p>Your sign-in code is:</p><p>482913</p><p>It works for 10 minutes.</p>"
                + "<p>If you have any questions, just reply to this email.</p></body></html>"
        ))
        XCTAssertTrue(RichContentClassifier.hasGenuineRichContentAfterCleanup(VerificationCodeFixture.html))
        // "didn&#x27;t", as a React template writes it, with no other notice.
        XCTAssertTrue(RichContentClassifier.hasGenuineRichContentAfterCleanup(
            "<html><body><p>Your login code is 482913.</p><p>If you didn&#x27;t request it, ignore this.</p></body></html>"
        ))
    }

    /// A person passing on a code keeps their bubble: the card would hide what else they wrote.
    func testClassifier_personPassingOnACode_staysABubble() {
        for body in [
            "Hey, the verification code they sent is 482913, see you at 7",
            "The gate code is 4471. Call me when you get in."
        ] {
            XCTAssertFalse(
                RichContentClassifier.hasGenuineRichContentAfterCleanup("<html><body><div dir=\"ltr\">\(body)</div></body></html>"),
                body
            )
        }
    }

    private func build(
        canonicalHTML: String = VerificationCodeFixture.html,
        plainText: String? = VerificationCodeFixture.plainText,
        extractedText: String?,
        senderName: String? = VerificationCodeFixture.senderName,
        subject: String = VerificationCodeFixture.subject
    ) -> VerificationCodePreviewModel? {
        builder.buildPreview(
            canonicalHTML: canonicalHTML,
            plainText: plainText,
            extractedText: extractedText,
            senderName: senderName,
            senderEmail: VerificationCodeFixture.senderEmail,
            subject: subject
        )
    }
}
