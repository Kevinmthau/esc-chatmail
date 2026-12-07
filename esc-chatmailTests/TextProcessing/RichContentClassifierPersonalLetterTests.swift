import XCTest
@testable import esc_chatmail

/// A named person's cover letter stays a text bubble when the HTML around it is
/// the statement they attached. The tables and images would otherwise clear the
/// signature allowance and the word "invoice" would mark the letter transactional.
final class RichContentClassifierPersonalLetterTests: XCTestCase {
    /// Revert-check: `RichContentClassifier.isPersonalCoverLetter`. Removing that
    /// exit makes the inlined statement's tables classify the letter as rich, and
    /// the one-to-one routing then shows the preview card.
    func testCoverLetterAroundInlinedStatement_isNotRich_andStaysABubble() {
        let html = Self.statementHTML(letter: Self.personalLetter)

        XCTAssertFalse(RichContentClassifier.hasGenuineRichContent(html))
        XCTAssertFalse(RichContentClassifier.hasGenuineRichContentAfterCleanup(html))
        XCTAssertFalse(Self.showsPreviewCard(for: html))
    }

    /// The same statement, addressed to nobody in particular and with no personal
    /// close, is the document. It stays a card.
    func testStatementWithoutPersonalLetter_staysRich() {
        let html = Self.statementHTML(letter: """
        <p>Your monthly statement and invoice are ready.</p>
        <p>Invoice number 12345. Total current due $1,234.00.</p>
        <p>Remit payment through the website.</p>
        """)

        XCTAssertTrue(RichContentClassifier.hasGenuineRichContent(html))
        XCTAssertTrue(Self.showsPreviewCard(for: html))
    }

    func testGenericSalutationAroundStatement_staysRich() {
        let html = Self.statementHTML(letter: """
        <p>Dear Customer,</p>
        <p>Your invoice is attached. Please let us know if you have any questions.</p>
        <p>Thank you</p>
        """)

        XCTAssertTrue(RichContentClassifier.hasGenuineRichContent(html))
    }

    /// Revert-check: `RichContentClassifier.hasPersonalSalutation`. A search for the
    /// greeting anywhere in the text treats "hello Kevin" here as a salutation, the
    /// cover-letter exit returns before `<article>`, and this notice becomes a bubble.
    func testHelloInASentence_doesNotHideTheArticle() {
        let html = """
        <article>
        <p>Dear Customer,</p>
        <p>Say hello Kevin, and please let us know if you have any questions.</p>
        </article>
        """

        XCTAssertTrue(RichContentClassifier.hasGenuineRichContent(html))
    }

    /// Revert-check: "to" in `genericAddressees`. The line really does open with
    /// "hello", and the next word is not a person.
    func testHelloToYourNewAccount_staysRich() {
        let html = """
        <article>
        <p>Hello to your new account.</p>
        <p>Please let us know if you have any questions.</p>
        </article>
        """

        XCTAssertTrue(RichContentClassifier.hasGenuineRichContent(html))
    }

    /// Revert-check: `endOfHiddenElement` in `hasPersonalSalutation`. A style rule
    /// read as a line is "dear kevin", and the reply line then hides the article.
    func testGreetingInsideStyleBlock_doesNotHideTheArticle() {
        let html = """
        <style>
        dear kevin {}
        </style>
        <article>
        <p>Please let us know if you have any questions.</p>
        </article>
        """

        XCTAssertTrue(RichContentClassifier.hasGenuineRichContent(html))
    }

    /// The addressee can sit behind an inline tag or a non-breaking space and still
    /// be the person the line greets. Revert-check: `indexAfterSalutationSeparator`.
    func testGreetingWithInlineMarkup_isNotRich() {
        let bold = Self.statementHTML(letter: """
        <p>Dear <b>Kevin</b>,</p>
        <p>Your invoice is attached. Please let us know if you have any questions.</p>
        """)
        let nbsp = Self.statementHTML(letter: """
        <p>Dear&nbsp;Kevin,</p>
        <p>Your invoice is attached. Please let us know if you have any questions.</p>
        """)

        XCTAssertFalse(RichContentClassifier.hasGenuineRichContent(bold))
        XCTAssertFalse(RichContentClassifier.hasGenuineRichContent(nbsp))
    }

    /// Revert-check: the comma in `indexAfterSalutationSeparator`. "Hi, Kevin" is a
    /// salutation; without the comma it is read as a greeting with no addressee.
    func testCommaAfterGreeting_isNotRich() {
        let html = Self.statementHTML(letter: """
        <p>Hi, Kevin,</p>
        <p>Your invoice is attached. Please let us know if you have any questions.</p>
        """)

        XCTAssertFalse(RichContentClassifier.hasGenuineRichContent(html))
    }

    /// Revert-check: the word boundary in `invitesAPersonalReply`. "if your" contains
    /// "if you", and without the boundary this statement is classified as a letter.
    func testLetUsKnowIfYour_staysRich() {
        let html = Self.statementHTML(letter: """
        <p>Dear Kevin,</p>
        <p>Please let us know if your mailing address has changed.</p>
        """)

        XCTAssertTrue(RichContentClassifier.hasGenuineRichContent(html))
    }

    /// "you'll" is still the word "you". The boundary stops letters, not the apostrophe.
    func testLetMeKnowIfYouWill_isNotRich() {
        let html = Self.statementHTML(letter: """
        <p>Dear Kevin,</p>
        <p>Please let me know if you'll be able to make it.</p>
        """)

        XCTAssertFalse(RichContentClassifier.hasGenuineRichContent(html))
    }

    /// Revert-check: `isContraction` in `isPersonalAddressee`. "it's" is not a person,
    /// and taking it as one hides the article.
    func testContractionAfterGreeting_staysRich() {
        let html = """
        <article>
        <p>Hello, it's your new account.</p>
        <p>Please let us know if you have any questions.</p>
        </article>
        """

        XCTAssertTrue(RichContentClassifier.hasGenuineRichContent(html))
    }

    /// Revert-check: `addresseeRunsIntoASentence`. The word after the greeting is the
    /// start of the sentence, and taking it as a person hides the article.
    func testGreetingThatOpensASentence_staysRich() {
        let brokenLine = """
        <article>
        <p>Hello,<br>We wanted to share your statement.</p>
        <p>Please let us know if you have any questions.</p>
        </article>
        """
        let sameLine = """
        <article>
        <p>Hi, Thanks for your payment.</p>
        <p>Please let us know if you have any questions.</p>
        </article>
        """

        XCTAssertTrue(RichContentClassifier.hasGenuineRichContent(brokenLine))
        XCTAssertTrue(RichContentClassifier.hasGenuineRichContent(sameLine))
    }

    /// A second capitalized word is still the person's name.
    func testTwoWordName_isNotRich() {
        let html = Self.statementHTML(letter: """
        <p>Dear Kevin Thau,</p>
        <p>Your invoice is attached. Please let us know if you have any questions.</p>
        """)

        XCTAssertFalse(RichContentClassifier.hasGenuineRichContent(html))
    }

    /// Revert-check: `endOfVisuallyHiddenElement`. A hidden preview line is not the
    /// letter, and an inner div must not end the skip before "Dear Kevin".
    func testHiddenPreviewGreeting_doesNotHideTheArticle() {
        let displayNone = """
        <article>
        <div style="display: none"><div>Preview</div>Dear Kevin,</div>
        <p>Please let us know if you have any questions.</p>
        </article>
        """
        let preheader = """
        <article>
        <div class="preheader" hidden>Hi, Kevin</div>
        <p>Please let us know if you have any questions.</p>
        </article>
        """

        XCTAssertTrue(RichContentClassifier.hasGenuineRichContent(displayNone))
        XCTAssertTrue(RichContentClassifier.hasGenuineRichContent(preheader))
    }

    /// Revert-check: `removingHiddenRegions` before `invitesAPersonalReply`. The
    /// visible letter does not invite a reply; the phrase is only in hidden text.
    func testReplyPhraseOnlyInHiddenText_staysRich() {
        let html = """
        <article>
        <p>Dear Kevin,</p>
        <div style="display:none">Please let us know if you have any questions.</div>
        <style>let me know if you</style>
        <p>Invoice total $10.</p>
        </article>
        """

        XCTAssertTrue(RichContentClassifier.hasGenuineRichContent(html))
    }

    /// Revert-check: "thanks" in `genericAddressees`. "Hi, Thanks" is not a person,
    /// including when a line break sits before "for".
    func testThanksForYourPayment_staysRich() {
        let html = """
        <article>
        <p>Hi, Thanks<br>for your payment.</p>
        <p>Please let us know if you have any questions.</p>
        </article>
        """

        XCTAssertTrue(RichContentClassifier.hasGenuineRichContent(html))
    }

    /// Revert-check: `removingHiddenRegions` steps past each tag. Advancing one
    /// character and searching for `>` again rereads a run of `<`.
    func testUnclosedAngleBracketsAfterALetter_staysABubble() {
        let html = "<p>Dear Kevin,</p><p>Please let us know if you have any questions.</p>"
            + String(repeating: "<", count: 8000)

        XCTAssertFalse(RichContentClassifier.hasGenuineRichContent(html))
    }

    /// Revert-check: the `opensVisuallyHiddenElement` stop in
    /// `RichContentClassifier.indexAfterSalutationSeparator`. Without it the separator
    /// steps into the hidden span, takes "Kevin" as the addressee, and the cover-letter
    /// exit hides the article.
    func testHiddenAddressee_doesNotHideTheArticle() {
        let html = """
        <article>
        <p>Hi <span style="display:none">Kevin</span></p>
        <p>Please let us know if you have any questions.</p>
        </article>
        """

        XCTAssertTrue(RichContentClassifier.hasGenuineRichContent(html))
    }

    /// The walk starts a new line after each hidden span, and each new line opens with a
    /// greeting. The name's scan used to read on past the span to the lowercase letter at
    /// the very end, once per greeting: quadratic in the sender's text.
    ///
    /// Revert-check: the `opensVisuallyHiddenElement` stop in
    /// `RichContentClassifier.addresseeRunsIntoASentence` (the test then fails its bound).
    ///
    /// HONEST SCOPE: the bound is a time, 2 s, for a loaded runner. On the iOS 27.0
    /// simulator this input takes about 20 ms with the stop and 15 s without it.
    func testGreetingsBetweenHiddenSpans_isLinear() {
        let html = String(repeating: "Hi Kevin <span hidden></span>", count: 4_000) + "x"
        let clock = ContinuousClock()

        let elapsed = clock.measure { _ = RichContentClassifier.hasGenuineRichContent(html) }

        XCTAssertLessThan(elapsed, .seconds(2))
    }

    func testDoNotReplyCoverLetter_staysRich() {
        let html = Self.statementHTML(letter: """
        <p>Dear Kevin,</p>
        <p>Your invoice is attached. Please let us know if you have any questions.</p>
        <p>Please do not reply to this message.</p>
        """)

        XCTAssertTrue(RichContentClassifier.hasGenuineRichContent(html))
    }

    func testNewsletterThatGreetsByName_staysRich() {
        let html = Self.statementHTML(letter: """
        <p>Dear Kevin,</p>
        <p>Please let us know if you have any questions about this month's invoice.</p>
        <p><a href="https://example.com/unsub">Unsubscribe</a></p>
        """)

        XCTAssertTrue(RichContentClassifier.hasGenuineRichContent(html))
    }

    /// A confidentiality `<footer>` used to force a card before the letter was read.
    func testCoverLetterInsideFooterTemplate_isNotRich() {
        let html = """
        <html><body>
        \(Self.personalLetter)
        <footer>
        Notice To Recipient: This e-mail is meant for only the intended recipient.
        For additional policies governing this e-mail, please see the firm site.
        </footer>
        \(Self.statementTables)
        </body></html>
        """

        XCTAssertFalse(RichContentClassifier.hasGenuineRichContent(html))
    }

    func testEmbeddedVideo_staysRichEvenWithCoverLetter() {
        let html = """
        <html><body>
        \(Self.personalLetter)
        <video src="https://example.com/walkthrough.mp4"></video>
        </body></html>
        """

        XCTAssertTrue(RichContentClassifier.hasGenuineRichContent(html))
    }

    /// Gmail's div-wrapped letter names the invoice and links the payment page.
    /// That used to be enough to call it transactional.
    func testDivWrappedCoverLetterThatMentionsInvoice_isNotRich() {
        let padding = String(repeating: "Services rendered through October. ", count: 8)
        let html = """
        <div>Dear Kevin,</div>
        <div>Attached you will find your monthly statement/invoice for services rendered. \(padding)</div>
        <div>You may remit payment via <a href="https://ww2.e-billexpress.com/ebpp/Buchalter/">our website</a>
        or see <a href="https://www.buchalter.com">buchalter.com</a>.</div>
        <div>Please let us know if you have any questions.</div>
        <div>Thank you</div>
        """

        XCTAssertFalse(RichContentClassifier.hasGenuineRichContent(html))
    }

    func testQuestionsLineWithoutAPersonalClose_staysRich() {
        let html = Self.statementHTML(letter: """
        <p>Dear Kevin,</p>
        <p>Your invoice is attached. If you have any questions, please call the billing desk.</p>
        """)

        XCTAssertTrue(RichContentClassifier.hasGenuineRichContent(html))
    }

    private static func showsPreviewCard(for html: String) -> Bool {
        MessageDisplayPolicy.shouldShowHTMLPreview(MessageDisplayInput(
            hasHTMLSource: true,
            isForwardedEmail: false,
            isNewsletter: false,
            hasRichHTMLContent: RichContentClassifier.hasGenuineRichContentAfterCleanup(html),
            isFromMe: false,
            isOneToOneConversation: true,
            subject: "Thau | Buchalter Statement of Account and Invoice [IMAN-BUCHALTER.FID3847546]",
            senderEmail: "mhickman@buchalter.com"
        ))
    }

    private static var personalLetter: String {
        """
        <p>Dear Kevin,</p>
        <p>Attached you will find your monthly statement/invoice for services rendered with Buchalter through the month of October.</p>
        <p>Additional attachment includes instructions you can refer to when paying your invoice. You may remit payment via wire or credit card through our website <a href="https://ww2.e-billexpress.com/ebpp/Buchalter/">https://ww2.e-billexpress.com/ebpp/Buchalter/</a>.</p>
        <p>Please let us know if you have any questions.</p>
        <p>Thank you</p>
        <p>Melissa S. Hickman<br>Legal Assistant<br>T (916) 945-5166<br>
        <a href="mailto:mhickman@buchalter.com">mhickman@buchalter.com</a></p>
        """
    }

    private static var statementTables: String {
        """
        <table><tr>
        <td><img src="cid:bank-logo" alt="California Bank"></td>
        <td><img src="https://www.buchalter.com/banner.png" alt="We've Launched Our New Website"></td>
        </tr></table>
        <table>
        <tr><td>INVOICE</td><td>Invoice number 12345</td></tr>
        <tr><td>TOTAL CURRENT DUE</td><td>$1,234.00</td></tr>
        </table>
        <table>
        <tr><td>Statement of account</td></tr>
        <tr><td>Matter number 999</td><td>Bill amount $100.00</td></tr>
        <tr><td>Four professional services rendered through the month of October for the matters listed on this statement of account.</td></tr>
        </table>
        """
    }

    private static func statementHTML(letter: String) -> String {
        """
        <html><body>
        \(letter)
        \(statementTables)
        <p><a href="https://www.buchalter.com">www.buchalter.com</a></p>
        </body></html>
        """
    }
}
