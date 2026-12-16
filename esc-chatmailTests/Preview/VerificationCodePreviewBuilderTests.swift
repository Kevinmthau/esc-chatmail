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

    /// Revert-check: `?? plain` in `VerificationCodePreviewBuilder.buildPreview`.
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

    /// Revert-check: the `isReplyOrForwardSubject` guard.
    func testBuildPreview_replyOrForward_buildsNothing() {
        XCTAssertNil(build(extractedText: shownText, subject: "Re: \(VerificationCodeFixture.subject)"))
        XCTAssertNil(build(extractedText: shownText, subject: "Fwd: \(VerificationCodeFixture.subject)"))
    }

    func testBuildPreview_noSenderName_labelsWithTheDomain() {
        XCTAssertEqual(build(extractedText: shownText, senderName: nil)?.sourceLabel, "mail.example.com")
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
        plainText: String? = VerificationCodeFixture.plainText,
        extractedText: String?,
        senderName: String? = VerificationCodeFixture.senderName,
        subject: String = VerificationCodeFixture.subject
    ) -> VerificationCodePreviewModel? {
        builder.buildPreview(
            plainText: plainText,
            extractedText: extractedText,
            senderName: senderName,
            senderEmail: VerificationCodeFixture.senderEmail,
            subject: subject
        )
    }
}
