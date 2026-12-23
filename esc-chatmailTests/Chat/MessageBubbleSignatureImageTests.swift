import XCTest
@testable import esc_chatmail

final class MessageBubbleSignatureImageTests: XCTestCase {
    func testHTMLAnalysisSuppressesCorporateSignatureBadgeImage() {
        let html = """
        <html>
        <body>
          <p>I am waiting for Paul's schedule but tentatively let's set 230pm PDT. We can adjust as needed. Please send invite.</p>
          <p>Thanks,<br>gus</p>
          <table class="signature">
            <tr><td>Gus Yeung<br>Business Development & Customer Engineering<br>Cadence</td></tr>
            <tr><td><img src="cid:fortune-badge-2025" alt="Fortune 100 Best Companies to Work For 2025"></td></tr>
          </table>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "I am waiting for Paul's schedule but tentatively let's set 230pm PDT.",
            subject: "Re: Cadence services for Anodize - introduction",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "fortune-badge-2025",
                    filename: "fortune-100-best-companies-2025.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 82_000,
                    pageCount: 0,
                    width: 520,
                    height: 650
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("fortune-badge-2025"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("fortune-badge-2025"))
    }

    func testHTMLAnalysisSuppressesGeneratedImageInsideExactSignatureClassWithBrandingToken() {
        let html = """
        <html>
        <body>
          <p>Can you take a look?</p>
          <div class="signature logo">
            <img src="cid:image053.png@01DC96AF.8C2488C0" alt="">
          </div>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Can you take a look?",
            subject: "Review",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image053.png@01DC96AF.8C2488C0",
                    filename: "image053.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image053.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image053.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisKeepsRealInlineContentBeforeSignatureBoundary() {
        let html = """
        <html>
        <body>
          <p>Here is the board photo.</p>
          <p><img src="cid:board-photo" alt="Board prototype on table"></p>
          <p>Thanks,<br>Alice</p>
          <div class="gmail_signature"><img src="cid:company-logo" alt="Company logo"></div>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Here is the board photo.",
            subject: "Board photo",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "board-photo",
                    filename: "board-photo.jpg",
                    mimeType: "image/jpeg",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 1_200_000,
                    pageCount: 0,
                    width: 1600,
                    height: 1200
                ),
                MessageBubbleAttachmentSnapshot(
                    contentId: "company-logo",
                    filename: "company-logo.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 24_000,
                    pageCount: 0,
                    width: 320,
                    height: 80
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("board-photo"))
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("board-photo"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("company-logo"))
    }

    func testHTMLAnalysisKeepsGeneratedImageAfterUncorroboratedSignatureClass() {
        let html = """
        <html>
        <body>
          <div class="signature-collection-hero">
            <p>Shop the new Signature Collection.</p>
            <p><img src="cid:image050.png@01DC96AF.8C2488C0" alt="Signature Collection product"></p>
          </div>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Shop the new Signature Collection.",
            subject: "Signature Collection",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image050.png@01DC96AF.8C2488C0",
                    filename: "image050.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image050.png@01dc96af.8c2488c0"))
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("image050.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisKeepsGeneratedImageInsideSignatureCollectionBrandingBlock() {
        let html = """
        <html>
        <body>
          <div class="signature-collection-hero">
            <p>Shop the new Signature Collection logo capsule.</p>
            <p><img src="cid:image051.png@01DC96AF.8C2488C0" alt="Signature Collection banner"></p>
          </div>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Shop the new Signature Collection logo capsule.",
            subject: "Signature Collection",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image051.png@01DC96AF.8C2488C0",
                    filename: "image051.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image051.png@01dc96af.8c2488c0"))
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("image051.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisKeepsGeneratedBodyImageAfterGenericOnPhrase() {
        let html = """
        <html>
        <body>
          <p>Let's review this on Tuesday.</p>
          <p><img src="cid:image001.png@01DC96AF.8C2488C0" alt="Prototype photo"></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Let's review this on Tuesday.",
            subject: "Prototype photo",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image001.png@01DC96AF.8C2488C0",
                    filename: "image001.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 192_520,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image001.png@01dc96af.8c2488c0"))
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("image001.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisKeepsGeneratedBodyImageAfterGenericWrotePhrase() {
        let html = """
        <html>
        <body>
          <p>Here is what I wrote:</p>
          <p><img src="cid:image004.png@01DC96AF.8C2488C0" alt="Whiteboard photo"></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Here is what I wrote:",
            subject: "Whiteboard photo",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image004.png@01DC96AF.8C2488C0",
                    filename: "image004.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 216_512,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image004.png@01dc96af.8c2488c0"))
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("image004.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisKeepsGeneratedBodyImageAfterOnWroteBodyProse() {
        let html = """
        <html>
        <body>
          <p>On the whiteboard, Alice wrote:</p>
          <p><img src="cid:image052.png@01DC96AF.8C2488C0" alt="Whiteboard photo"></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "On the whiteboard, Alice wrote:",
            subject: "Whiteboard photo",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image052.png@01DC96AF.8C2488C0",
                    filename: "image052.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 216_512,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image052.png@01dc96af.8c2488c0"))
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("image052.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisSuppressesGeneratedInlineImageAfterStandaloneWroteAttribution() {
        let html = """
        <html>
        <body>
          <p>Latest reply.</p>
          <p>John wrote:</p>
          <p><img src="cid:image005.png@01DC96AF.8C2488C0" alt="Quoted whiteboard photo"></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Latest reply.",
            subject: "Re: Whiteboard photo",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image005.png@01DC96AF.8C2488C0",
                    filename: "image005.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 218_112,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image005.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image005.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisSuppressesGeneratedInlineImageAfterBoldReplyHeaderSequence() {
        let html = """
        <html>
        <body>
          <p>Latest reply.</p>
          <p><b>From:</b> Alice Example &lt;alice@example.com&gt;</p>
          <p><b>Sent:</b> Monday, January 1, 2026 9:00 AM</p>
          <p><b>To:</b> Bob Example &lt;bob@example.com&gt;</p>
          <p><b>Subject:</b> Re: Whiteboard photo</p>
          <p>Older quoted content.</p>
          <p><img src="cid:image008.png@01DC96AF.8C2488C0" alt="Quoted whiteboard photo"></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Latest reply.",
            subject: "Re: Whiteboard photo",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image008.png@01DC96AF.8C2488C0",
                    filename: "image008.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 218_112,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image008.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image008.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisKeepsGeneratedBodyImageBeforeLaterReplyHeader() {
        let currentReplyDetails = String(
            repeating: "Current reply detail with enough text before the inline image. ",
            count: 60
        )
        let html = """
        <html>
        <body>
          <p>\(currentReplyDetails)</p>
          <p><img src="cid:image009.png@01DC96AF.8C2488C0" alt="Current reply diagram"></p>
          <p><b>From:</b> Alice Example &lt;alice@example.com&gt;</p>
          <p><b>Sent:</b> Monday, January 1, 2026 9:00 AM</p>
          <p><b>To:</b> Bob Example &lt;bob@example.com&gt;</p>
          <p><b>Subject:</b> Re: Whiteboard photo</p>
          <p>Older quoted content.</p>
          <p><img src="cid:image010.png@01DC96AF.8C2488C0" alt="Quoted whiteboard photo"></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Current reply detail with enough text before the inline image.",
            subject: "Re: Whiteboard photo",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image009.png@01DC96AF.8C2488C0",
                    filename: "image009.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 218_112,
                    pageCount: 0,
                    width: 512,
                    height: 512
                ),
                MessageBubbleAttachmentSnapshot(
                    contentId: "image010.png@01DC96AF.8C2488C0",
                    filename: "image010.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 218_112,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image009.png@01dc96af.8c2488c0"))
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("image009.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image010.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisSuppressesCurrentSignatureImageBeforeLaterReplyHeader() {
        let currentReplyDetails = String(
            repeating: "Current reply detail before the signature block. ",
            count: 60
        )
        let html = """
        <html>
        <body>
          <p>\(currentReplyDetails)</p>
          <p>Warmly,</p>
          <p>Katherine</p>
          <p><strong>Katherine Merwin</strong></p>
          <p>Global Membership Manager</p>
          <p><img src="cid:image011.png@01DC96AF.8C2488C0" alt="logo"></p>
          <p><b>From:</b> Alice Example &lt;alice@example.com&gt;</p>
          <p><b>Sent:</b> Monday, January 1, 2026 9:00 AM</p>
          <p><b>To:</b> Bob Example &lt;bob@example.com&gt;</p>
          <p><b>Subject:</b> Re: Whiteboard photo</p>
          <p>Older quoted content.</p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Current reply detail before the signature block.",
            subject: "Re: Whiteboard photo",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image011.png@01DC96AF.8C2488C0",
                    filename: "image011.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 192_520,
                    pageCount: 0,
                    width: 134,
                    height: 53
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image011.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image011.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisKeepsGeneratedBodyImageAfterPlainHeaderLikeText() {
        let html = """
        <html>
        <body>
          <p>From: the prototype table.</p>
          <p>Sent: after the firmware update.</p>
          <p>Subject: board photo for review.</p>
          <p><img src="cid:image002.png@01DC96AF.8C2488C0" alt="Board photo"></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Board photo for review.",
            subject: "Board photo",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image002.png@01DC96AF.8C2488C0",
                    filename: "image002.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 221_184,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image002.png@01dc96af.8c2488c0"))
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("image002.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisKeepsGeneratedBodyImageAfterBoldBodyFromLabel() {
        let html = """
        <html>
        <body>
          <p><b>From:</b> the prototype table.</p>
          <p><strong>Subject:</strong> board photo for review.</p>
          <p><img src="cid:image006.png@01DC96AF.8C2488C0" alt="Board photo"></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Board photo for review.",
            subject: "Board photo",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image006.png@01DC96AF.8C2488C0",
                    filename: "image006.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 221_184,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image006.png@01dc96af.8c2488c0"))
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("image006.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisKeepsGeneratedBodyImageAfterCasualThanksPhrase() {
        let html = """
        <html>
        <body>
          <p>Thanks, here is the image for review.</p>
          <p><img src="cid:image003.png@01DC96AF.8C2488C0" alt="Product photo"></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Thanks, here is the image for review.",
            subject: "Product photo",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image003.png@01DC96AF.8C2488C0",
                    filename: "image003.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image003.png@01dc96af.8c2488c0"))
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("image003.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisKeepsGeneratedEngineeringDiagramAfterCasualThanksPhrase() {
        let html = """
        <html>
        <body>
          <p>Thanks, please review the engineering diagram below.</p>
          <p><img src="cid:image007.png@01DC96AF.8C2488C0" alt="Engineering diagram"></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Thanks, please review the engineering diagram below.",
            subject: "Engineering diagram",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image007.png@01DC96AF.8C2488C0",
                    filename: "image007.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image007.png@01dc96af.8c2488c0"))
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("image007.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisKeepsGeneratedMobileAppScreenshotAfterCasualThanksPhrase() {
        let html = """
        <html>
        <body>
          <p>Thanks, please review the mobile app screenshot below.</p>
          <p><img src="cid:image014.png@01DC96AF.8C2488C0" alt="Mobile app screenshot"></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Thanks, please review the mobile app screenshot below.",
            subject: "Mobile app screenshot",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image014.png@01DC96AF.8C2488C0",
                    filename: "image014.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image014.png@01dc96af.8c2488c0"))
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("image014.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisKeepsGeneratedMobileAppScreenshotAfterStandaloneThanksLine() {
        let html = """
        <html>
        <body>
          <p>Thanks,<br>Please review the mobile app screenshot below.</p>
          <p><img src="cid:image016.png@01DC96AF.8C2488C0" alt="Mobile app screenshot"></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Thanks, please review the mobile app screenshot below.",
            subject: "Mobile app screenshot",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image016.png@01DC96AF.8C2488C0",
                    filename: "image016.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image016.png@01dc96af.8c2488c0"))
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("image016.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisKeepsGeneratedBodyImageWithEmailLikeCIDAfterStandaloneThanksLine() {
        let html = """
        <html>
        <body>
          <p>Thanks,</p>
          <p><img src="cid:image034@example.com" alt="Current reply screenshot"></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Thanks.",
            subject: "Current reply screenshot",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image034@example.com",
                    filename: "image034.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image034@example.com"))
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("image034@example.com"))
    }

    func testHTMLAnalysisKeepsGeneratedBodyImageBeforeLaterContactBodyTextAfterStandaloneThanksLine() {
        let html = """
        <html>
        <body>
          <p>Thanks,</p>
          <p><img src="cid:image043.png@01DC96AF.8C2488C0" alt="Current reply screenshot"></p>
          <p>Please email support@example.com if this still looks off.</p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Thanks. Please email support@example.com if this still looks off.",
            subject: "Current reply screenshot",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image043.png@01DC96AF.8C2488C0",
                    filename: "image043.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image043.png@01dc96af.8c2488c0"))
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("image043.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisSuppressesLogoOnlySignatureAfterStandaloneThanks() {
        let html = """
        <html>
        <body>
          <p>Can you take a look?</p>
          <p>Thanks,<br>Sam</p>
          <p><img src="cid:image013.png@01DC96AF.8C2488C0" alt="Company logo"></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Can you take a look?",
            subject: "Review",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image013.png@01DC96AF.8C2488C0",
                    filename: "image013.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image013.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image013.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisSuppressesGeneratedBadgeBeforeFollowingBrandingSignal() {
        let html = """
        <html>
        <body>
          <p>Can you take a look?</p>
          <p>Thanks,<br>Sam<br><img src="cid:image035.png@01DC96AF.8C2488C0" alt=""><br>Acme logo</p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Can you take a look?",
            subject: "Review",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image035.png@01DC96AF.8C2488C0",
                    filename: "image035.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image035.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image035.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisSuppressesGeneratedBadgeBeforeDistantBrandingSignal() {
        let markupSpacer = String(
            repeating: #"<span style="display:none">&nbsp;</span>"#,
            count: 40
        )
        let html = """
        <html>
        <body>
          <p>Can you take a look?</p>
          <p>Thanks,<br>Sam<br><img src="cid:image041.png@01DC96AF.8C2488C0" alt="">\(markupSpacer)<br>Acme logo</p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Can you take a look?",
            subject: "Review",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image041.png@01DC96AF.8C2488C0",
                    filename: "image041.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image041.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image041.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisKeepsGeneratedBodyFigureBeforeBrandingTextAfterStandaloneThanksLine() {
        let html = """
        <html>
        <body>
          <p>Thanks,</p>
          <p>Figure</p>
          <p><img src="cid:image036.png@01DC96AF.8C2488C0" alt="Cadence chart"></p>
          <p>Cadence chart details</p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Thanks, figure, cadence chart details.",
            subject: "Cadence chart",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image036.png@01DC96AF.8C2488C0",
                    filename: "image036.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image036.png@01dc96af.8c2488c0"))
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("image036.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisKeepsGeneratedBodyImageAfterBrandingBodyTextAfterStandaloneThanksLine() {
        let html = """
        <html>
        <body>
          <p>Thanks,</p>
          <p>Cadence chart below.</p>
          <p><img src="cid:image046.png@01DC96AF.8C2488C0" alt="Cadence chart"></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Thanks. Cadence chart below.",
            subject: "Cadence chart",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image046.png@01DC96AF.8C2488C0",
                    filename: "image046.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image046.png@01dc96af.8c2488c0"))
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("image046.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisSuppressesGeneratedBadgeAfterStandaloneBrandingTextSignature() {
        let html = """
        <html>
        <body>
          <p>Can you take a look?</p>
          <p>Thanks,<br>Sam<br>Acme logo<br><img src="cid:image047.png@01DC96AF.8C2488C0" alt=""></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Can you take a look?",
            subject: "Review",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image047.png@01DC96AF.8C2488C0",
                    filename: "image047.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image047.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image047.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisSuppressesGeneratedBadgeAfterStandaloneContactSignature() {
        let html = """
        <html>
        <body>
          <p>Can you take a look?</p>
          <p>Thanks,<br>Sam</p>
          <p>Mobile +1 555 0100</p>
          <p><img src="cid:image015.png@01DC96AF.8C2488C0" alt=""></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Can you take a look?",
            subject: "Review",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image015.png@01DC96AF.8C2488C0",
                    filename: "image015.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image015.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image015.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisSuppressesGeneratedBadgeAfterLinkedContactSignature() {
        let html = """
        <html>
        <body>
          <p>Can you take a look?</p>
          <p>Thanks,<br>Sam</p>
          <p><a href=mailto:sam@example.com>sam@example.com</a></p>
          <p><img src="cid:image017.png@01DC96AF.8C2488C0" alt=""></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Can you take a look?",
            subject: "Review",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image017.png@01DC96AF.8C2488C0",
                    filename: "image017.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image017.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image017.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisSuppressesGeneratedBadgeAfterSameLineSignOffName() {
        let html = """
        <html>
        <body>
          <p>Can you take a look?</p>
          <p>Thanks, Sam<br><a href="mailto:sam@example.com">sam@example.com</a><br><img src="cid:image029.png@01DC96AF.8C2488C0" alt=""></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Can you take a look?",
            subject: "Review",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image029.png@01DC96AF.8C2488C0",
                    filename: "image029.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image029.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image029.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisSuppressesGeneratedBadgeAfterSameLineSignOffNameWithEntitySpacing() {
        let html = """
        <html>
        <body>
          <p>Can you take a look?</p>
          <p>Thanks,&nbsp;Sam<br><a href="mailto:sam@example.com">sam@example.com</a><br><img src="cid:image038.png@01DC96AF.8C2488C0" alt=""></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Can you take a look?",
            subject: "Review",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image038.png@01DC96AF.8C2488C0",
                    filename: "image038.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image038.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image038.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisSuppressesGeneratedBadgeAfterSameLineSignOffNameWithEntityApostrophe() {
        let html = """
        <html>
        <body>
          <p>Can you take a look?</p>
          <p>Thanks, O&#39;Connor<br><a href="mailto:sam@example.com">sam@example.com</a><br><img src="cid:image039.png@01DC96AF.8C2488C0" alt=""></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Can you take a look?",
            subject: "Review",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image039.png@01DC96AF.8C2488C0",
                    filename: "image039.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image039.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image039.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisSuppressesGeneratedBadgeAfterRichMarkupSignatureSpacer() {
        let markupSpacer = String(
            repeating: #"<tr><td style="padding:0;border:0;color:#555">&nbsp;</td></tr>"#,
            count: 26
        )
        let html = """
        <html>
        <body>
          <p>Can you take a look?</p>
          <table><tbody><tr><td>Thanks,<br>Sam</td></tr>\(markupSpacer)<tr><td><a href="mailto:sam@example.com">sam@example.com</a></td></tr><tr><td><img src="cid:image037.png@01DC96AF.8C2488C0" alt=""></td></tr></tbody></table>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Can you take a look?",
            subject: "Review",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image037.png@01DC96AF.8C2488C0",
                    filename: "image037.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image037.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image037.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisSuppressesGeneratedBadgeAfterRichTextSameLineSignOffName() {
        let html = """
        <html>
        <body>
          <p>Can you take a look?</p>
          <p>Thanks, <span>Sam</span><br><a href="mailto:sam@example.com">sam@example.com</a><br><img src="cid:image031.png@01DC96AF.8C2488C0" alt=""></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Can you take a look?",
            subject: "Review",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image031.png@01DC96AF.8C2488C0",
                    filename: "image031.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image031.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image031.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisSuppressesGeneratedBadgeAfterBoldSameLineSignOffName() {
        let html = """
        <html>
        <body>
          <p>Can you take a look?</p>
          <p><b>Thanks,</b> Sam<br><a href="mailto:sam@example.com">sam@example.com</a><br><img src="cid:image032.png@01DC96AF.8C2488C0" alt=""></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Can you take a look?",
            subject: "Review",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image032.png@01DC96AF.8C2488C0",
                    filename: "image032.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image032.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image032.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisSuppressesGeneratedBadgeAfterSameLineSignOffInitial() {
        let html = """
        <html>
        <body>
          <p>Can you take a look?</p>
          <p>Thanks, J<br><a href="mailto:j@example.com">j@example.com</a><br><img src="cid:image030.png@01DC96AF.8C2488C0" alt=""></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Can you take a look?",
            subject: "Review",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image030.png@01DC96AF.8C2488C0",
                    filename: "image030.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image030.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image030.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisSuppressesGeneratedBadgeAfterBlockedWordSameLineInitial() {
        let html = """
        <html>
        <body>
          <p>Can you take a look?</p>
          <p>Thanks, A<br><a href="mailto:a@example.com">a@example.com</a><br><img src="cid:image040.png@01DC96AF.8C2488C0" alt=""></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Can you take a look?",
            subject: "Review",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image040.png@01DC96AF.8C2488C0",
                    filename: "image040.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image040.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image040.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisSuppressesGeneratedBadgeAfterLaterStandaloneContactSignature() {
        let currentReplyDetails = String(
            repeating: "Current reply detail before the final signature. ",
            count: 40
        )
        let html = """
        <html>
        <body>
          <p>Thanks,</p>
          <p>\(currentReplyDetails)</p>
          <p>Regards,</p>
          <p>Sam Example</p>
          <p><a href="mailto:sam@example.com">sam@example.com</a></p>
          <p><img src="cid:image018.png@01DC96AF.8C2488C0" alt=""></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Current reply detail before the final signature.",
            subject: "Review",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image018.png@01DC96AF.8C2488C0",
                    filename: "image018.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image018.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image018.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisKeepsGeneratedBodyImageBeforeLaterStandaloneContactSignature() {
        let currentReplyDetails = String(
            repeating: "Current reply detail before the real inline image. ",
            count: 8
        )
        let html = """
        <html>
        <body>
          <p>Thanks,</p>
          <p>\(currentReplyDetails)</p>
          <p><img src="cid:image020.png@01DC96AF.8C2488C0" alt="Current reply screenshot"></p>
          <p>Regards,</p>
          <p>Sam Example</p>
          <p><a href="mailto:sam@example.com">sam@example.com</a></p>
          <p><img src="cid:image021.png@01DC96AF.8C2488C0" alt=""></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Current reply detail before the real inline image.",
            subject: "Review",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image020.png@01DC96AF.8C2488C0",
                    filename: "image020.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                ),
                MessageBubbleAttachmentSnapshot(
                    contentId: "image021.png@01DC96AF.8C2488C0",
                    filename: "image021.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image020.png@01dc96af.8c2488c0"))
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("image020.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image021.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisKeepsGeneratedBodyImageAfterEarlyThanksBeforeLaterStandaloneContactSignature() {
        let leadIn = String(
            repeating: "Current reply detail before the inline figure ",
            count: 40
        )
        let html = """
        <html>
        <body>
          <p>\(leadIn)</p>
          <p>Thanks,</p>
          <p>Figure</p>
          <p><img src="cid:image026.png@01DC96AF.8C2488C0" alt="Current reply figure"></p>
          <p>Regards,</p>
          <p>Sam Example</p>
          <p><a href="mailto:sam@example.com">sam@example.com</a></p>
          <p><img src="cid:image027.png@01DC96AF.8C2488C0" alt=""></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Current reply detail before the inline figure.",
            subject: "Review",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image026.png@01DC96AF.8C2488C0",
                    filename: "image026.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                ),
                MessageBubbleAttachmentSnapshot(
                    contentId: "image027.png@01DC96AF.8C2488C0",
                    filename: "image027.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image026.png@01dc96af.8c2488c0"))
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("image026.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image027.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisSuppressesGeneratedBadgeAfterUnsubscribeFooterSignature() {
        let html = """
        <html>
        <body>
          <p>Can you take a look?</p>
          <p>Thanks,<br>Sam</p>
          <p><a href="https://example.com/unsubscribe">Unsubscribe</a></p>
          <p><img src="cid:image019.png@01DC96AF.8C2488C0" alt=""></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Can you take a look?",
            subject: "Review",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image019.png@01DC96AF.8C2488C0",
                    filename: "image019.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image019.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image019.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisSuppressesGeneratedBadgeAfterLongUnsubscribeFooterURL() {
        let token = String(repeating: "abcdef", count: 35)
        let html = """
        <html>
        <body>
          <p>Can you take a look?</p>
          <p>Thanks,<br>Sam</p>
          <p><a href="https://example.com/unsubscribe?token=\(token)&source=signature-footer">Unsubscribe</a></p>
          <p><img src="cid:image042.png@01DC96AF.8C2488C0" alt=""></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Can you take a look?",
            subject: "Review",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image042.png@01DC96AF.8C2488C0",
                    filename: "image042.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image042.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image042.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisSuppressesGeneratedBadgeAfterInlineWrappedSignOff() {
        let html = """
        <html>
        <body>
          <p>Can you take a look?</p>
          <p><span>Thanks,</span><br>Sam<br><a href="mailto:sam@example.com">sam@example.com</a></p>
          <p><img src="cid:image022.png@01DC96AF.8C2488C0" alt=""></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Can you take a look?",
            subject: "Review",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image022.png@01DC96AF.8C2488C0",
                    filename: "image022.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image022.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image022.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisSuppressesGeneratedBadgeWithAbbreviatedRoleBeforeContact() {
        let html = """
        <html>
        <body>
          <p>Can you take a look?</p>
          <p>Thanks,<br>Sam<br>Sr. Director<br><img src="cid:image028.png@01DC96AF.8C2488C0" alt=""><br><a href="mailto:sam@example.com">sam@example.com</a></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Can you take a look?",
            subject: "Review",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image028.png@01DC96AF.8C2488C0",
                    filename: "image028.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image028.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image028.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisSuppressesGeneratedBadgeAfterAbbreviatedRoleSignature() {
        let html = """
        <html>
        <body>
          <p>Can you take a look?</p>
          <p>Thanks,<br>Sam<br>Sr. Director<br><img src="cid:image033.png@01DC96AF.8C2488C0" alt=""></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Can you take a look?",
            subject: "Review",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image033.png@01DC96AF.8C2488C0",
                    filename: "image033.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image033.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image033.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisSuppressesGeneratedBadgeAfterSplitMobileContactSignature() {
        let html = """
        <html>
        <body>
          <p>Can you take a look?</p>
          <p>Thanks,<br>Sam<br>Mobile<br>+1 555 0100</p>
          <p><img src="cid:image023.png@01DC96AF.8C2488C0" alt=""></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Can you take a look?",
            subject: "Review",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image023.png@01DC96AF.8C2488C0",
                    filename: "image023.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image023.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image023.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisSuppressesGeneratedBadgeBeforeFollowingSplitMobileContactSignature() {
        let html = """
        <html>
        <body>
          <p>Can you take a look?</p>
          <p>Thanks,<br>Sam<br><img src="cid:image025.png@01DC96AF.8C2488C0" alt=""><br>Mobile<br>+1 555 0100</p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Can you take a look?",
            subject: "Review",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image025.png@01DC96AF.8C2488C0",
                    filename: "image025.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image025.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image025.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisSuppressesGeneratedBadgeAfterSameLineSignOffBeforeFollowingSplitMobileContact() {
        let html = """
        <html>
        <body>
          <p>Can you take a look?</p>
          <p>Thanks, Sam<br><img src="cid:image044.png@01DC96AF.8C2488C0" alt=""><br>Mobile<br>+1 555 0100</p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Can you take a look?",
            subject: "Review",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image044.png@01DC96AF.8C2488C0",
                    filename: "image044.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image044.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image044.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisKeepsGeneratedBodyImageAfterSameLineSignOffBeforeLaterContactBodyText() {
        let html = """
        <html>
        <body>
          <p>Thanks, Sam<br><img src="cid:image045.png@01DC96AF.8C2488C0" alt="Current reply screenshot"></p>
          <p>Email support@example.com if this still looks off.</p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Thanks, Sam. Email support@example.com if this still looks off.",
            subject: "Current reply screenshot",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image045.png@01DC96AF.8C2488C0",
                    filename: "image045.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image045.png@01dc96af.8c2488c0"))
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("image045.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisKeepsGeneratedUnsubscribeSettingsScreenshotAfterStandaloneThanksLine() {
        let html = """
        <html>
        <body>
          <p>Thanks,<br>Please review the unsubscribe settings screenshot below.</p>
          <p><img src="cid:image024.png@01DC96AF.8C2488C0" alt="Unsubscribe settings screenshot"></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Thanks, please review the unsubscribe settings screenshot below.",
            subject: "Unsubscribe settings screenshot",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image024.png@01DC96AF.8C2488C0",
                    filename: "image024.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image024.png@01dc96af.8c2488c0"))
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("image024.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisKeepsGeneratedLogoMockupAfterCasualThanksPhrase() {
        let html = """
        <html>
        <body>
          <p>Thanks, here is the logo mockup for review.</p>
          <p><img src="cid:image012.png@01DC96AF.8C2488C0" alt="Logo mockup"></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Thanks, here is the logo mockup for review.",
            subject: "Logo mockup",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image012.png@01DC96AF.8C2488C0",
                    filename: "image012.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image012.png@01dc96af.8c2488c0"))
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("image012.png@01dc96af.8c2488c0"))
    }

    // MARK: - DOM structural containment

    // The same generated-named, content-sized image is keep-or-drop purely on
    // whether its DOM ancestor is a signature/quote container — not on its
    // dimensions or filename.

    func testHTMLAnalysisKeepsGeneratedContentImageNotInsideAnyContainer() {
        let html = """
        <html>
        <body>
          <p>Here is the latest mock for review.</p>
          <p><img src="cid:image004.png@01DC96AF.8C2488C0" alt="Latest mock"></p>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Here is the latest mock for review.",
            subject: "Latest mock",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image004.png@01DC96AF.8C2488C0",
                    filename: "image004.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image004.png@01dc96af.8c2488c0"))
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("image004.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisSuppressesGeneratedImageInsideGmailSignatureContainer() {
        let html = """
        <html>
        <body>
          <p>Here is the latest mock for review.</p>
          <div class="gmail_signature">
            <img src="cid:image004.png@01DC96AF.8C2488C0" alt="Latest mock">
          </div>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Here is the latest mock for review.",
            subject: "Latest mock",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image004.png@01DC96AF.8C2488C0",
                    filename: "image004.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image004.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image004.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisSuppressesLargeImageInsideGmailSignatureContainerRegardlessOfDimensions() {
        // A signature image larger than any dimension cap — only structural
        // containment can classify it, which is the whole point of the DOM path.
        let html = """
        <html>
        <body>
          <p>Here is the latest mock for review.</p>
          <div class="gmail_signature">
            <img src="cid:banner-asset" alt="Wide corporate banner">
          </div>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Here is the latest mock for review.",
            subject: "Latest mock",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "banner-asset",
                    filename: "banner.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 320_000,
                    pageCount: 0,
                    width: 1400,
                    height: 1100
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("banner-asset"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("banner-asset"))
    }

    func testHTMLAnalysisKeepsImageReferencedInBodyEvenWhenAlsoInsideQuotedContainer() {
        // The same attachment is shown in the live body AND re-referenced inside
        // a quoted container. Containment must NOT hide it — the body
        // legitimately displays it. (Without the "only inside" exclusivity guard
        // the containment path would wrongly suppress the shared CID.) The
        // blockquote carries no sign-off / "On … wrote:" text, so the
        // text-boundary heuristic does not fire and this isolates the
        // containment decision.
        let html = """
        <html>
        <body>
          <p>Here is the screenshot we discussed.</p>
          <p><img src="cid:shared-shot" alt="Screenshot in body"></p>
          <blockquote type="cite">
            <p><img src="cid:shared-shot" alt="Screenshot quoted"></p>
          </blockquote>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Here is the screenshot we discussed.",
            subject: "Screenshot",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "shared-shot",
                    filename: "screenshot.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("shared-shot"))
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("shared-shot"))
    }

    func testHTMLAnalysisSuppressesGeneratedImageInsideQuotedBlockquote() {
        let html = """
        <html>
        <body>
          <p>See the quoted screenshot.</p>
          <blockquote type="cite">
            <p>On Monday, Alice wrote:</p>
            <p><img src="cid:image004.png@01DC96AF.8C2488C0" alt="Quoted screenshot"></p>
          </blockquote>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "See the quoted screenshot.",
            subject: "Re: Screenshot",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image004.png@01DC96AF.8C2488C0",
                    filename: "image004.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image004.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image004.png@01dc96af.8c2488c0"))
    }

    func testHTMLAnalysisSuppressesQuotedInlineImageWhenWholeMessageIsQuoted() {
        // No meaningful content remains after stripping the quote, so the
        // `removedByHTMLCleanup` path falls back and keeps the image. Structural
        // containment still classifies it as quoted.
        let html = """
        <html>
        <body>
          <blockquote type="cite">
            <p>On Monday, Alice wrote:</p>
            <p><img src="cid:image004.png@01DC96AF.8C2488C0" alt="Quoted screenshot"></p>
          </blockquote>
        </body>
        </html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: nil,
            subject: "Re: Screenshot",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "image004.png@01DC96AF.8C2488C0",
                    filename: "image004.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 214_400,
                    pageCount: 0,
                    width: 512,
                    height: 512
                )
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains("image004.png@01dc96af.8c2488c0"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image004.png@01dc96af.8c2488c0"))
    }

    /// Two sign-offs on adjacent lines ("Thanks,<br>Regards,<br>…") yield two
    /// standalone sign-off ranges: the loop searches again from the end of
    /// the previous match, where `^` in the pattern matches the start of the
    /// supplied range. Only the second sign-off here is corroborated (the
    /// first sees one line too many for the compact-intro rule), so the
    /// signature badge after both is signature-owned and the body figure
    /// before them stays a body image.
    ///
    /// Revert-check: the per-iteration `firstMatch(in:range:)` loop in
    /// `MessageBubbleHTMLAnalysisBuilder.standaloneSignOffRanges`. Replacing
    /// it with one `matches(in:range:)` pass finds only "Thanks," (the `^`
    /// alternative never fires mid-string and "<br>" was consumed), leaves
    /// no corroborated sign-off, and `bodyInlineContentIDs` then reports the
    /// badge as a body image.
    ///
    /// HONEST SCOPE: the `nonDisplayableInlineContentIDs` assertion on the
    /// badge also holds if the DOM signature remover strips the block, so
    /// the `bodyInlineContentIDs` assertions carry the revert check.
    func testHTMLAnalysisAdjacentSignOffsCorroborateSecondSignOffForFollowingBadge() {
        let html = """
        <p>Here is the draft.</p>
        <p><img src="cid:draft-figure" width="600" height="400"></p>
        <div>Thanks,<br>Regards,<br>John<br>Acme<br>Sales</div>
        <p><img src="cid:image001.png@outlook"></p>
        <p>Mobile: +1 555 0100</p>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Here is the draft.",
            subject: "Draft",
            attachmentSnapshots: [
                MessageBubbleAttachmentSnapshot(
                    contentId: "draft-figure",
                    filename: "draft.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 120_000,
                    pageCount: 0,
                    width: 600,
                    height: 400
                ),
                MessageBubbleAttachmentSnapshot(
                    contentId: "image001.png@outlook",
                    filename: "image001.png",
                    mimeType: "image/png",
                    stateRaw: Attachment.State.downloaded.rawValue,
                    localURL: nil,
                    byteSize: 20_000,
                    pageCount: 0,
                    width: 300,
                    height: 300
                )
            ]
        )

        XCTAssertEqual(analysis.referencedInlineContentIDs, ["draft-figure", "image001.png@outlook"])
        XCTAssertTrue(analysis.bodyInlineContentIDs.contains("draft-figure"))
        XCTAssertFalse(analysis.bodyInlineContentIDs.contains("image001.png@outlook"))
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("draft-figure"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image001.png@outlook"))
    }

    /// An Outlook desktop reply whose quote holds an Outlook mobile reply (debug packages
    /// 2026-12-18, names and numbers changed): the broker's wordmark under her sign-off,
    /// between a payment notice and a coverage disclaimer, showed in the chat as an
    /// attachment. Quote removal stopped at the mobile reply's reference container further
    /// down, so the gray header, the quoted reply and the signature above it stayed, the
    /// signature was no longer the message's end, and the notice and disclaimer around the
    /// wordmark read as body prose.
    ///
    /// Revert-check: `EmailDOMQuoteRemover.firstInDocumentOrder` in
    /// `truncateAtStructuralBoundaries`. Asking the reference container first leaves the
    /// wordmark out of `nonDisplayableInlineContentIDs`.
    func testHTMLAnalysis_signatureWordmarkAboveQuotedOutlookMobileReply_isHidden() {
        let wordmark = MessageBubbleAttachmentSnapshot(
            contentId: "image001.png@01DD8EC8.5E2B6AD0",
            filename: "image001.png",
            mimeType: "image/png",
            stateRaw: Attachment.State.downloaded.rawValue,
            localURL: nil,
            byteSize: 95_359,
            pageCount: 0,
            width: 4139,
            height: 571
        )

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: Self.brokerReplyQuotingOutlookMobileReplyHTML,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "The report will tell us if anything is needed.",
            subject: "RE: Inspection",
            attachmentSnapshots: [wordmark]
        )

        XCTAssertEqual(analysis.referencedInlineContentIDs, ["image001.png@01dd8ec8.5e2b6ad0"])
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image001.png@01dd8ec8.5e2b6ad0"))
    }

    /// Outlook for iOS sends its signature's image twice (debug package 2026-12-18, names and
    /// numbers changed): the copy its HTML shows inside `ms-outlook-mobile-signature`, and the
    /// original file under its own name and a Content-ID nothing references, which showed in
    /// the chat as an attachment of every such reply. A photo the HTML does not place either
    /// stays an attachment.
    ///
    /// Revert-check: `MessageBubbleHTMLAnalysisBuilder.unplacedCopiesOfHiddenSignatureImages`.
    func testHTMLAnalysis_unplacedCopyOfOutlookMobileSignatureImage_isHidden() {
        let html = """
        <html><body>
        <div dir="ltr"><p>Did the inspection report come in?</p></div>
        <div id="ms-outlook-mobile-signature">
          <p>Jordan Example</p>
          <p><b>EXAMPLE PARTNERS</b></p>
          <p>313-555-0161</p>
          <p><a href="mailto:jordan@example.test">jordan@example.test</a></p>
          <p><img src="cid:image002.png@01DD832E.AD400090" alt="Black_Circle.png" width="79" height="79"></p>
        </div>
        </body></html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Did the inspection report come in?",
            subject: "Re: Inspection",
            attachmentSnapshots: [
                Self.image(contentID: "image002.png@01DD832E.AD400090", filename: "image002.png"),
                Self.image(contentID: "0C4FB77E-5D9A-4302-BB82-E92C5079F41C", filename: "Black_Circle.png"),
                Self.image(
                    contentID: "f_photo0042", filename: "IMG_0042.jpeg", mimeType: "image/jpeg",
                    byteSize: 2_481_904, width: 4032, height: 3024
                )
            ]
        )

        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image002.png@01dd832e.ad400090"))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("0c4fb77e-5d9a-4302-bb82-e92c5079f41c"))
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("f_photo0042"))
    }

    /// HONEST SCOPE: passes without the copy rule too. It pins how narrow the rule is: an
    /// unplaced image is the hidden one's copy only with the same type, byte count and, where
    /// both are measured, dimensions, so another image that merely shares a byte count stays
    /// an attachment.
    func testHTMLAnalysis_unplacedImageSharingOnlySizeWithSignatureImage_staysShown() {
        let html = """
        <html><body>
        <div dir="ltr"><p>Photos from the visit attached.</p></div>
        <div id="ms-outlook-mobile-signature">
          <p>Jordan Example</p>
          <p>313-555-0161</p>
          <p><img src="cid:image002.png@01DD832E.AD400090" alt="Black_Circle.png" width="79" height="79"></p>
        </div>
        </body></html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Photos from the visit attached.",
            subject: "Visit",
            attachmentSnapshots: [
                Self.image(contentID: "image002.png@01DD832E.AD400090", filename: "image002.png"),
                Self.image(contentID: "other-dimensions", filename: "porch.png", width: 640, height: 480),
                Self.image(contentID: "other-type", filename: "porch.jpeg", mimeType: "image/jpeg")
            ]
        )

        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image002.png@01dd832e.ad400090"))
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("other-dimensions"))
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("other-type"))
    }

    /// A photo the quoted history shows, and the same file attached again on purpose by the
    /// sender, not yet downloaded so its dimensions are unknown: the quoted one is hidden, the
    /// attached one is the sender's and stays. Only a signature's images have their unplaced
    /// copies hidden (review of PR 757).
    ///
    /// Revert-check: `signatureImageIDs` in
    /// `MessageBubbleHTMLAnalysisBuilder.unplacedCopiesOfHiddenSignatureImages`. Matching
    /// against every hidden image instead hides "f_porch_again".
    func testHTMLAnalysis_attachedCopyOfImageHiddenAsQuotedHistory_staysShown() {
        let html = """
        <html><body>
        <div dir="ltr"><p>Here it is again, attached.</p></div>
        <div class="gmail_quote">
          <div class="gmail_attr">On Fri, Dec 18, 2026 at 9:00 AM Alice Example &lt;alice@example.test&gt; wrote:</div>
          <blockquote class="gmail_quote" style="margin:0 0 0 .8ex;border-left:1px #ccc solid;padding-left:1ex">
            <p>The porch:</p>
            <p><img src="cid:ii_porch01" alt="IMG_0042.jpeg" width="604" height="453"></p>
          </blockquote>
        </div>
        </body></html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Here it is again, attached.",
            subject: "Re: Porch",
            attachmentSnapshots: [
                Self.image(
                    contentID: "ii_porch01", filename: "IMG_0042.jpeg", mimeType: "image/jpeg",
                    byteSize: 2_481_904, width: 4032, height: 3024
                ),
                Self.image(
                    contentID: "f_porch_again", filename: "IMG_0042.jpeg", mimeType: "image/jpeg",
                    byteSize: 2_481_904, width: 0, height: 0
                )
            ]
        )

        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("ii_porch01"))
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("f_porch_again"))
    }

    /// Outlook desktop quotes with no container: below its gray header the quote shows an
    /// `image001.png` screenshot, which the signature heuristics also hide there (a generated
    /// name below a reply boundary). The sender attaches the same file again, not yet
    /// downloaded: it is the sender's attachment and stays (third review of PR 757).
    ///
    /// Revert-check: `LikelySignatureInlineImages.beforeReplyOrSignatureWrapper` in
    /// `MessageBubbleHTMLAnalysisBuilder`. Giving the copy rule every image the heuristics
    /// hide (`.all`) hides "f_settings_again".
    func testHTMLAnalysis_attachedCopyOfGeneratedImageQuotedBelowReplyHeader_staysShown() {
        let html = """
        <html><body>
        <div class="WordSection1">
          <p>Here is the screenshot again, attached.</p>
          <p>&nbsp;</p>
          <div style="border:none;border-top:solid #E1E1E1 1.0pt;padding:3.0pt 0in 0in 0in">
            <p><b>From:</b> Avery Example &lt;avery@example.com&gt;<br>
            <b>Sent:</b> Friday, December 18, 2026 7:23 AM<br>
            <b>To:</b> Jordan Example &lt;jordan@example.test&gt;<br>
            <b>Subject:</b> Settings</p>
          </div>
          <p>The settings page looks like this:</p>
          <p><img src="cid:image001.png@01DD8EC8.5E2B6AD0" width="600" height="400"></p>
        </div>
        </body></html>
        """

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Here is the screenshot again, attached.",
            subject: "RE: Settings",
            attachmentSnapshots: [
                Self.image(
                    contentID: "image001.png@01DD8EC8.5E2B6AD0", filename: "image001.png",
                    byteSize: 48_213, width: 600, height: 400
                ),
                Self.image(
                    contentID: "f_settings_again", filename: "settings.png",
                    byteSize: 48_213, width: 0, height: 0
                )
            ]
        )

        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains("image001.png@01dd8ec8.5e2b6ad0"))
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("f_settings_again"))
    }

    // MARK: - Outlook's own reply header above a gray one

    /// The newest quoted email opens with Outlook on the web's header, which is known by its
    /// element's id, and the next with a copy of it ("x_" before each id). Only the oldest opens
    /// with Outlook desktop's gray one.
    private static func outlookThread(above: String, oldest: String? = nil) -> String {
        func header(_ prefix: String, from: String) -> String {
            """
            <hr style="display:inline-block;width:98%"><div id="\(prefix)divRplyFwdMsg" dir="ltr"><font face="Calibri, sans-serif" \
            style="font-size:11pt"><b>From:</b> \(from)<br><b>Sent:</b> Monday, December 21, 2026 9:05 AM<br>\
            <b>To:</b> Terry Park<br><b>Subject:</b> Re: Lease</font><div>&nbsp;</div></div>
            """
        }
        func signature(_ prefix: String, _ name: String, contentID: String) -> String {
            "<div id=\"\(prefix)Signature\"><p>\(name)<br>Managing Director</p><img src=\"cid:\(contentID)\" width=\"300\" height=\"120\"></div>"
        }
        let gray = """
        <div><div style="border:none;border-top:solid #E1E1E1 1.0pt;padding:3.0pt 0in 0in 0in"><p><b>From:</b> Harriet Low \
        &lt;harriet@example.org&gt;<br><b>Sent:</b> Friday, December 18, 2026 4:00 PM<br><b>To:</b> Terry Park<br>\
        <b>Subject:</b> Lease</p></div></div><p>The first draft.</p>
        """
        return """
        <html><body>\(above)\(header("", from: "Carl Costa &lt;carl@example.net&gt;"))<div>Here is the second draft.</div>\
        \(signature("x_", "Carl Costa", contentID: "carl@01DDA001"))\(header("x_", from: "Nina Hart &lt;nina@example.org&gt;"))\
        <div>Any news?</div>\(signature("x_x_", "Nina Hart", contentID: "nina@01DDA002"))\(oldest ?? gray)</body></html>
        """
    }

    private static func outlookThreadAnalysis(_ html: String) -> MessageBubbleHTMLAnalysis {
        MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html, hasHTMLSourceHint: true, isForwardedEmail: false, isLikelyCalendarInvite: false,
            bodyText: nil, cleanedSnippet: "Thank you", subject: "Re: Lease",
            attachmentSnapshots: ["carl@01DDA001", "nina@01DDA002"].map {
                image(contentID: $0, filename: "image.png", byteSize: 48_213, width: 1000, height: 1000)
            }
        )
    }

    /// "Thank you" over three quoted emails showed the signature images of the two newest as
    /// attachments (debug export 2026-12-23, names and numbers changed): the cut was made at the
    /// one gray header, in the oldest.
    ///
    /// Revert-check: `firstOutlookReplyHeader` answering nil in
    /// `EmailDOMQuoteRemover.truncateAtStructuralBoundaries`.
    func testHTMLAnalysis_quotedSignatureImagesAboveADeepGrayHeader_areHidden() {
        let analysis = Self.outlookThreadAnalysis(Self.outlookThread(above: "<div>Thank you</div>"))
        XCTAssertEqual(analysis.nonDisplayableInlineContentIDs, ["carl@01dda001", "nina@01dda002"])
    }

    /// A forward with nothing typed above the header, or a signature alone, has no reply to keep:
    /// cut there, it would show the signature or nothing in place of what was forwarded.
    ///
    /// Revert-check: `hasTypedText(above:in:)` answering true.
    func testRemoveQuotes_outlookHeaderWithNothingTypedAbove_isNoCut() {
        for above in ["", "<div>&nbsp;</div>", "<div id=\"Signature\"><p>Terry Park<br>Broker</p></div>"] {
            let cleaned = EmailDOMQuoteRemover.removeQuotes(from: Self.outlookThread(above: above), mode: .quotedOnly) ?? ""
            XCTAssertTrue(cleaned.contains("Here is the second draft."), above)
            XCTAssertFalse(cleaned.contains("The first draft."), above)
        }
    }

    /// A header of a weaker shape above Outlook's own is still where the quote starts, as it was
    /// before Outlook's id was read.
    ///
    /// Revert-check: returning right after the cut at `firstOutlookReplyHeader`.
    func testRemoveQuotes_strongHeaderAboveOutlooksOwn_isWhereTheQuoteStarts() {
        let strong = """
        <div>Agreed.</div><div><strong>From:</strong> Dee Ray &lt;dee@example.org&gt;</div><div><strong>Sent:</strong> Tuesday</div>\
        <div><strong>To:</strong> Terry Park</div><div><strong>Subject:</strong> Re: Lease</div><div>The newest quoted text.</div>
        """
        for oldest in [nil, ""] {
            let cleaned = EmailDOMQuoteRemover.removeQuotes(
                from: Self.outlookThread(above: strong, oldest: oldest), mode: .quotedOnly
            ) ?? ""
            XCTAssertTrue(cleaned.contains("Agreed."), cleaned)
            XCTAssertFalse(cleaned.contains("The newest quoted text."), cleaned)
        }
    }

    /// Review comment on PR 761: a screenshot in a row above an Exclaimer signature's tables,
    /// in the one layout table, went with them, and an inline image the cleanup removes is
    /// hidden from the bubble.
    /// Revert-check: the `picturesBefore` comparison in
    /// `EmailDOMQuoteRemover.removeExclaimerSignatures`.
    func testHTMLAnalysis_screenshotAboveAnExclaimerSignatureInOneTable_staysShown() {
        let html = ExclaimerSignatureFixture.nestInALayoutTable(
            above: #"<tr><td><img src="cid:image001.png@01DD9A11.4C7E2B30" width="620" height="410"></td></tr>"#
        )

        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: html,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Hi Jordan,",
            subject: "RE: Introduction",
            attachmentSnapshots: [
                Self.image(
                    contentID: "image001.png@01DD9A11.4C7E2B30", filename: "image001.png",
                    byteSize: 184_320, width: 1240, height: 820
                )
            ]
        )

        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains("image001.png@01dd9a11.4c7e2b30"))
    }

    /// The club's crest closed the paragraph of its site, kept the whole signature, and the bubble
    /// drew it above the text (debug package 2026-12-20). It now goes with the signature, so the
    /// bubble hides it. The forwarded reservation below the gray header matters: with the quote
    /// cut short, the position heuristics hid the crest whatever the signature removal did.
    /// Revert-check: `allowingLogosOnTheirOwnLine` in `EmailDOMQuoteRemover.removeSignatureLines`.
    func testHTMLAnalysis_crestClosingAClubSignaturesLastRow_isHidden() throws {
        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: try ClubSignatureFixture.html(),
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Dear Mr. Lee, Thanks for letting us know.",
            subject: "RE: The Harbor Club: Court Reservation Confirmation",
            attachmentSnapshots: [
                Self.image(contentID: ClubSignatureFixture.imageContentID, filename: "image001.png", byteSize: 21_203, width: 333, height: 216)
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains(ClubSignatureFixture.imageContentID.lowercased()))
        XCTAssertTrue(analysis.nonDisplayableInlineContentIDs.contains(ClubSignatureFixture.imageContentID.lowercased()))
    }

    /// The near case: a photo declared at a photo's size in the crest's place is no logo, keeps the
    /// signature, and stays shown.
    /// Revert-check: the size bounds in `EmailDOMQuoteRemover.isSignatureLogo`.
    func testHTMLAnalysis_photoClosingAClubSignaturesLastRow_staysShown() throws {
        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: try ClubSignatureFixture.html(caseID: ClubSignatureFixture.photoCaseID),
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: "Dear Mr. Lee, Thanks for letting us know.",
            subject: "RE: The Harbor Club: Court Reservation Confirmation",
            attachmentSnapshots: [
                Self.image(contentID: ClubSignatureFixture.imageContentID, filename: "image001.png", byteSize: 184_320, width: 1280, height: 854)
            ]
        )

        XCTAssertTrue(analysis.referencedInlineContentIDs.contains(ClubSignatureFixture.imageContentID.lowercased()))
        XCTAssertFalse(analysis.nonDisplayableInlineContentIDs.contains(ClubSignatureFixture.imageContentID.lowercased()))
    }

    private static func image(
        contentID: String,
        filename: String,
        mimeType: String = "image/png",
        byteSize: Int64 = 31_637,
        width: Int16 = 980,
        height: Int16 = 980
    ) -> MessageBubbleAttachmentSnapshot {
        MessageBubbleAttachmentSnapshot(
            contentId: contentID,
            filename: filename,
            mimeType: mimeType,
            stateRaw: Attachment.State.downloaded.rawValue,
            localURL: nil,
            byteSize: byteSize,
            pageCount: 0,
            width: width,
            height: height
        )
    }

    /// The broker's reply as it arrived (debug package 2026-12-18, names and numbers
    /// changed, styles kept where the signature removal reads them): her signature, then
    /// Outlook desktop's gray header, the quoted Outlook mobile reply, and that reply's own
    /// reference container quoting her earlier message with the same wordmark.
    private static let brokerReplyQuotingOutlookMobileReplyHTML = """
    <html><head><style><!--
    p.MsoNormal, li.MsoNormal, div.MsoNormal {margin:0in; font-size:12.0pt; font-family:"Aptos",sans-serif;}
    --></style></head>
    <body lang="EN-US" link="blue" vlink="purple" style="word-wrap:break-word">
    <div class="WordSection1">
    <p class="MsoNormal">The report will tell us if anything is needed, but we haven't received it yet. &nbsp;It may take a few weeks.<o:p></o:p></p>
    <div>
    <p class="MsoNormal" style="line-height:15.0pt"><b><span style="font-size:11.0pt;font-family:Roboto"><o:p>&nbsp;</o:p></span></b></p>
    <p class="MsoNormal" style="line-height:15.0pt"><b><span style="font-size:14.0pt;font-family:&quot;Brush Script MT&quot;">Sincerely,<o:p></o:p></span></b></p>
    <p class="MsoNormal" style="mso-margin-top-alt:auto;margin-bottom:6.0pt"><b><span style="font-size:10.5pt;font-family:&quot;Century Gothic&quot;,sans-serif">Avery Example<br>
    </span></b><span style="font-size:9.0pt;font-family:&quot;Century Gothic&quot;,sans-serif">Senior Account Manager | CA License #0A12345<br>
    Personal Lines<br>
    West Division<br>
    <span style="color:#0070C0">CA Agency License:</span> 0K12345<br>
    100 Example Blvd, #300 South<br>
    Springfield, CA 91300<br>
    Direct: 818-555-0100<br>
    Fax: 818-555-0199<br>
    Email: <a href="mailto:avery@example.com"><span style="color:#467886">avery@example.com</span></a><br>
    <br>
    Bill Pay Online: pay.example.com<o:p></o:p></span></p>
    <p class="MsoNormal" style="mso-margin-top-alt:auto;margin-bottom:6.0pt"><b><span style="font-size:9.0pt;font-family:&quot;Century Gothic&quot;,sans-serif;color:#3399FF">***Changes in premium payments to our customers***<br>
    We may have contacted you in the past when a payment was due. &nbsp;Effective immediately, we will no longer contact our customers when premiums are due. &nbsp;You are responsible for making premium payments before the due date to avoid cancellation of your insurance
     policies.<br>
    </span></b><span style="font-size:9.0pt;font-family:&quot;Century Gothic&quot;,sans-serif"><br>
    </span><img border="0" width="229" height="27" style="width:2.3833in;height:.2833in" id="_x0000_i1039" src="cid:image001.png@01DD8EC8.5E2B6AD0" alt="A black background with a black square

    AI-generated content may be incorrect."><span style="font-size:9.0pt;font-family:&quot;Century Gothic&quot;,sans-serif"><o:p></o:p></span></p>
    <p class="MsoNormal" style="mso-margin-top-alt:auto;margin-bottom:6.0pt;vertical-align:baseline">
    <i><span style="font-size:8.0pt;font-family:&quot;Century Gothic&quot;,sans-serif">Coverage may not be issued, bound, changed, &nbsp;modified, &nbsp;altered, canceled, or terminated without receiving written confirmation thereof from an authorized representative of Example, LLC,
     or applicable insurer. &nbsp;Please contact your Example representative with any questions.
    <o:p></o:p></span></i></p>
    <p class="MsoNormal"><span style="mso-ligatures:standardcontextual"><o:p>&nbsp;</o:p></span></p>
    </div>
    <p class="MsoNormal"><o:p>&nbsp;</o:p></p>
    <div>
    <div style="border:none;border-top:solid #E1E1E1 1.0pt;padding:3.0pt 0in 0in 0in">
    <p class="MsoNormal"><b><span style="font-size:11.0pt;font-family:&quot;Calibri&quot;,sans-serif">From:</span></b><span style="font-size:11.0pt;font-family:&quot;Calibri&quot;,sans-serif"> Jordan Example &lt;jordan@example.test&gt;
    <br>
    <b>Sent:</b> Friday, December 18, 2026 7:23 AM<br>
    <b>To:</b> Avery Example &lt;avery@example.com&gt;<br>
    <b>Subject:</b> Re: Inspection<o:p></o:p></span></p>
    </div>
    </div>
    <p class="MsoNormal"><o:p>&nbsp;</o:p></p>
    <p class="MsoNormal"><span style="font-size:11.0pt;font-family:&quot;Arial&quot;,sans-serif;color:black">Avery, did you receive the report and is there anything you need from me?<o:p></o:p></span></p>
    <div id="ms-outlook-mobile-body-separator-line">
    <p class="MsoNormal"><span><o:p>&nbsp;</o:p></span></p>
    </div>
    <div id="mail-editor-reference-message-container">
    <div class="MsoNormal" align="center"><hr size="2" width="98%" align="center"></div>
    <p class="MsoNormal"><b><span>From: </span></b><span>Avery Example &lt;<a href="mailto:avery@example.com">avery@example.com</a>&gt;<br>
    <b>Date: </b>Thursday, December 3, 2026 at 5:00 PM<br>
    <b>To: </b>Jordan Example &lt;<a href="mailto:jordan@example.test">jordan@example.test</a>&gt;<br>
    <b>Subject: </b>RE: Inspection<o:p></o:p></span></p>
    <div id="mail-editor-reference-message-body">
    <p class="MsoNormal">I will email the report as soon as I receive it.<o:p></o:p></p>
    <p class="MsoNormal"><b><span>Sincerely,</span></b><o:p></o:p></p>
    <p class="MsoNormal"><b><span>Avery Example<br></span></b><span>Senior Account Manager | CA License #0A12345<br>
    Direct: 818-555-0100<br>
    Email: <a href="mailto:avery@example.com">avery@example.com</a></span><o:p></o:p></p>
    <p class="MsoNormal"><img border="0" width="228" height="27" id="Picture_x0020_231093888" src="cid:image001.png@01DD8EC8.5E2B6AD0" alt=""><o:p></o:p></p>
    </div>
    </div>
    </div>
    </body></html>
    """
}
