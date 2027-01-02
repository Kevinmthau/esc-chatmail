import XCTest
@testable import esc_chatmail

/// Two firms' Outlook templates that stood whole in the bubble with no sign-off above them (reported
/// 2026-12-30, build 863; names and numbers changed), and the mail that looks like them and is none.
final class FirmTemplateSignatureTests: XCTestCase {

    private static let jeffrey = SignatureSender(displayName: "\"Palmer, Jeffrey\"", address: "jeffrey.palmer@example.com")
    private static let sandy = SignatureSender(displayName: "Sandy1 Lin(林小明_Example)", address: "sandy1_lin@example.com")
    private static let jane = SignatureSender(displayName: "Jane Smith", address: "jane@example.com")
    private static let don = SignatureSender(displayName: "Don Smith", address: "don@example.com")
    private static let harbor = SignatureSender(displayName: "Harbor Dental", address: "office@harbordental.example.com")
    private static let dashes = String(repeating: "-", count: 46)
    private static let logo = #"<a href="https://www.example.com/"><img src="cid:logo" width="90" height="30"></a>"#

    private static let bank = [
        "Jeff Palmer, CFA", "Senior Vice President", "Private Client Manager", "",
        "Bank of Example Private Bank", "One Example Park, Floor 47", "New York, NY 10036",
        "T: 212-555-0127 | M: 917.555.0177 | F: 704.555.0165", "jeffrey.palmer@example.com", "",
        "Office of Supervisory Jurisdiction", "Example Lynch, Pierce, Rowe & Smith Incorporated",
        "NY5-529-04-10, 300 Example Road, Melville, NY 11747", "T: 212-555-0176"
    ]
    private static let taipei = [
        "林小明 | Sandy Lin", dashes, "Tel: +886.2.5555.9001 EXT:35002", "DID: +886.2.5555.5002",
        "Taiwan M: +886.955.555.002", "5F, No. 76, Example St.,Beitou District, Taipei City, Taiwan 112",
        "台北巿北投區範例街76號", "www.example.com"
    ]
    /// The same template as another of the firm's people fills it in (reported 2027-01-01, build 866;
    /// names and numbers changed): the country's code with no "+", "(MVPN)" after the extension, and the
    /// address on two rows with no country.
    private static let taipeiOnTwoRows = [
        "林小明 | Sandy Lin", dashes, "T: 886.2.5555.9001 EXT:35002 (MVPN)", "M: 886.955.55.5002",
        "No. 76, Example St.,", "Beitou District, Taipei City 112", "台北巿北投區範例街76號", "www.example.com"
    ]
    private static let disclaimer = "This message, and any attachments, is for the intended recipient(s) only, may contain "
        + "information that is privileged, confidential and/or proprietary. If you are not the intended recipient, please "
        + "delete this message."

    // MARK: - The two reports

    /// Revert-check: `EmailDOMQuoteRemover.firmTemplate` answering nil for the HTML, and
    /// `FirmTemplateSignature.ending` for the text; and `firmPattern` without its small words. For the
    /// template on two address rows: `taiwanStreetPattern` or `taiwanDistrictPattern` answering nothing,
    /// and `phonePattern` asking for the "+" before the country's code or refusing "(MVPN)".
    func testBothTemplates_inEveryLayout_endTheMessageAboveTheName() {
        for (sender, template, last) in [
            (Self.jeffrey, Self.bank, "Happy New Year!"), (Self.sandy, Self.taipei, "Happy New Year to you too."),
            (Self.sandy, Self.taipeiOnTwoRows, "Happy New Year to you too.")
        ] {
            let rows = ["Hi Kevin,", last, ""] + template
            let escaped = template.map { $0.replacingOccurrences(of: "&", with: "&amp;") }.joined(separator: "<br>")
            let linked = html(rows)
                .replacingOccurrences(of: ">jeffrey.palmer@example.com<", with: #"><a href="mailto:jeffrey.palmer@example.com">jeffrey.palmer@example.com</a><"#)
                .replacingOccurrences(of: ">www.example.com<", with: #"><a href="http://www.example.com/tw/">www.example.com</a><"#)
            for body in [
                html(rows), linked, "<p>Hi Kevin,</p><p>\(last)</p><p>\(escaped)</p>", "<div>Hi Kevin,<br>\(last)<br><br>\(escaped)</div>",
                // Word gives the house number between Chinese words a span of its own.
                "<p>Hi Kevin,</p><p>\(last)</p><p>" + escaped.replacingOccurrences(of: "範例街76號", with: "範例街<span>76</span>號") + "</p>",
                html(rows) + "<hr><p>\(Self.disclaimer)</p>",
                // Outlook marks where its signature starts with an anchor that goes nowhere.
                html(rows).replacingOccurrences(of: ">\(template[0])<", with: "><a name=\"_MailAutoSig\">\(template[0])</a><")
            ] {
                XCTAssertEqual(derived(body, sender, isHTML: true), Derived("Hi Kevin, " + last), body)
            }
            let quoted = ["", "From: Kevin <kevin@example.org>", "Sent: Tuesday, December 29, 2026 9:00 AM", "To: Example", "Subject: Hello", "", "Hello."]
            // Outlook writes a link's target after its text.
            let targets = rows.map { row in
                row.contains("@") ? "\(row)<mailto:\(row)>" : row.hasPrefix("www.") ? "\(row) <http://\(row)/>" : row
            }
            for text in [rows, targets, rows + ["", Self.disclaimer], rows + quoted] {
                XCTAssertEqual(derived(text.joined(separator: "\r\n"), sender, isHTML: false), Derived("Hi Kevin, " + last))
            }
            // Gmail and Apple Mail write a first line straight into the body.
            let bare = "<div dir=\"ltr\">\(last)" + template.map { "<div>\($0.isEmpty ? "<br>" : $0.replacingOccurrences(of: "&", with: "&amp;"))</div>" }.joined() + "</div>"
            XCTAssertEqual(derived(bare, sender, isHTML: true), Derived(last))
        }
        // In plain text the logo is a marker, and goes with the rows below it.
        let marked = ["Happy New Year to you too.", "", "[cid:image001.png@01DC7A5D.2F3B4C10]"] + Self.taipei
        XCTAssertEqual(derived(marked.joined(separator: "\n"), Self.sandy, isHTML: false), Derived("Happy New Year to you too."))
    }

    /// Revert-check: `signsUnderSignOff` answering false where it answers true, `isSignOff` without "BR",
    /// and for the last the test for the logo's marker.
    func testTemplateUnderASignOff_keepsTheNameTheMessageIsSignedWith() {
        for (sender, template) in [(Self.jeffrey, Self.bank), (Self.sandy, Self.taipei), (Self.sandy, Self.taipeiOnTwoRows)] {
            for closing in ["Best regards,", "BR,"] {
                let rows = ["The forms are attached.", closing, ""] + template
                let kept = Derived("The forms are attached. \(closing) \(template[0])")
                XCTAssertEqual(derived(html(rows), sender, isHTML: true), kept)
                XCTAssertEqual(derived(rows.joined(separator: "\n"), sender, isHTML: false), kept)
            }
        }
        let marked = ["The quotation is attached.", "Best regards,", "[cid:image001.png@01DC7A5D.2F3B4C10]"] + Self.taipei
        XCTAssertEqual(match(marked, Self.sandy)?.firstRow, 4)
        XCTAssertEqual(derived(marked.joined(separator: "\n"), Self.sandy, isHTML: false), Derived(marked.prefix(4).joined(separator: " ")))
    }

    /// What stands above a template ends the text once the template is gone, and the passes would take it
    /// for a signature of its own: a sentence that opens with a footer's words, a colleague's card, a
    /// link under a sign-off. So they are not asked again, and each reads as it did above the template.
    ///
    /// Revert-check: for plain text, `ending(of:sender:)`'s caller deriving the text above the template
    /// again; for HTML, `tookFirmTemplate` false, and for the last message `start(_:of:)` comparing the
    /// comma that sign-off formatting writes.
    func testMessageAboveATemplate_isNotReadAgain() {
        let answers = ["On 12/29/2026 9:00 AM, Kevin wrote:", "> Can we meet on Tuesday?", "Yes, 10 AM", "> Should I bring the forms?", "Please do.", ""]
        for (rows, kept) in [
            (["Hi Kevin,", "", "The forms are on their way. Sent via FedEx this morning.", "", "Thanks,", "Jeff", ""], nil),
            (["Hi Kevin,", "", "We are hosting a small lunch. Join us on Thursday, January 8 at noon.", ""], nil),
            (["Please call my assistant.", "", "Ann Lee", "Client Associate", "Tel: 212-555-0142", "ann.lee@example.com, 9 to 5 weekdays", ""], nil),
            (["The forms are ready to sign.", "", "Thanks,", "Jeff", "", "Upload the forms here https://portal.example.com/upload", ""], nil),
            (["Both files are up.", "", "Thanks,", "Jeff", "", "https://docs.example.com/plan", "https://docs.example.com/budget", ""], nil),
            // In plain text a marker with words beside it is no logo.
            (["Hi Kevin,", "", "[cid:image002.png@01DC7A5D.2F3B4C10] This is the new sample. Please confirm by Friday.", ""], nil),
            (answers, "Yes, 10 AM > Should I bring the forms? Please do.")
        ] as [([String], String?)] {
            let message = kept ?? rows.filter { !$0.isEmpty }.joined(separator: " ")
            for (sender, template) in [(Self.jeffrey, Self.bank), (Self.sandy, Self.taipei), (Self.sandy, Self.taipeiOnTwoRows)] {
                XCTAssertEqual(derived((rows + template).joined(separator: "\n"), sender, isHTML: false), Derived(message))
                if kept == nil { XCTAssertEqual(derived(html(rows + template), sender, isHTML: true), Derived(message)) }
            }
        }
        let closed = derived(html(["Please see the attached. Thanks", ""] + Self.bank), Self.jeffrey, isHTML: true)
        XCTAssertEqual(closed?.bubble, "Please see the attached. Thanks,")
        XCTAssertEqual(closed?.list, "Please see the attached. Thanks")
    }

    /// Where the passes start above the name, over a typed closing, the block is theirs: they hide the
    /// logo there too, one with no link, and the text reads the same either way.
    ///
    /// Revert-check: what `scans(changing: false)` answers left unasked in `truncateTrailingContactSignature`.
    func testLogoUnderATypedClosing_goesAsThePassesTakeIt() throws {
        let sender = SignatureSender(displayName: "Sandy Lin(林小明)", address: "sandy.lin@example.com")
        let body = html(["Hi Kevin,", "See you then.", "Best regards,", "Sandy", "", #"<img width="140" height="42" src="cid:image001.png@01DC7A5D.2F3B4C10">"#,
                         "Sandy Lin | 林小明", Self.dashes, "T: +886.2.5555.9001", "F: +886.2.5555.9002", "M: +886.955.555.002"])
        XCTAssertFalse(try XCTUnwrap(EmailDOMQuoteRemover.removeQuotes(from: body, sender: sender)).contains("<img"))
        XCTAssertEqual(derived(body, sender, isHTML: true), Derived("Hi Kevin, See you then. Best regards, Sandy"))
    }

    /// The answer is the passes' own or a shorter start of it, so what they hide stays hidden: a title
    /// typed under the name, in a thread that repeats the signature.
    ///
    /// Revert-check: `start(_:of:)` in `ChatBubbleTextProcessor` answering its first text.
    func testHTMLAnswer_showsNoRowThePassesHide() {
        let signed = ["Best regards,", "Jeff Palmer", "Senior Vice President", "Example Bank", ""] + Self.bank
        let header = "<b>From:</b> Kevin &lt;kevin@example.org&gt;<br><b>Sent:</b> Monday, December 28, 2026 9:00 AM<br><b>To:</b> Example<br><b>Subject:</b> Hello"
        let thread = ["Got it, thank you.", ""] + signed + ["<span>\(header)</span>", "The forms are attached.", ""] + signed
        XCTAssertEqual(derived(html(thread), Self.jeffrey, isHTML: true), Derived("Got it, thank you. Best regards, Jeff Palmer"))
    }

    /// Over a template the passes take whole, the text ends in what its author typed, which may begin as
    /// the template does.
    ///
    /// Revert-check: the comparison with `above` in `PlainTextEnding.removed(from:)`, and for the last
    /// `above` read from the 80 lines over the template alone.
    func testNameTypedAboveATemplateThePassesTakeWhole_stays() {
        let whole = ["Jeffrey Palmer", "Managing Director", "Example Bank", "NY5-529-04-10, 300 Example Road, Melville, NY 11747",
                     "T: 212-555-0127", "jeffrey.palmer@example.com"]
        let long = "The forms are attached, and the originals will follow by mail on Monday or Tuesday."
        for rows in [
            ["It is attached.", "", "Thanks,", "Jeff", ""], [long, "", "Thanks,", "Jeff", ""], [long, "", "Thanks,", "Jeffrey Palmer", ""],
            [long, "", "Please see Exhibit J", "", "-- "], ["It is attached.", "", "Thanks,", "Jeff"] + Array(repeating: "", count: 90)
        ] {
            let kept = rows.filter { !$0.isEmpty && $0 != "-- " }.joined(separator: " ")
            XCTAssertEqual(derived((rows + whole).joined(separator: "\n"), Self.jeffrey, isHTML: false), Derived(kept))
        }
    }

    /// The template is taken off the passes' own answer, wherever they cut its end.
    ///
    /// Revert-check: each condition of `PlainTextEnding.removed(from:)`.
    func testPlainTextEnding_isTakenOffWhatThePassesMadeOfIt() throws {
        let ending = try XCTUnwrap(FirmTemplateSignature.ending(of: "See you then.\n\n" + Self.taipei.joined(separator: "\n"), sender: Self.sandy))
        XCTAssertEqual(ending.removed(from: "See you then. " + Self.taipei.joined(separator: " ")), "See you then.")
        XCTAssertEqual(ending.removed(from: "See you\nthen.\n\n林小明 | Sandy Lin"), "See you\nthen.")
        for answer in ["See you then.", "See you then. 林小明 | Sandy Lin and more", "See you then. " + Self.taipei.joined(separator: " ") + " and more",
                       "林小明 | Sandy Lin", "See you 林小明"] {
            XCTAssertEqual(ending.removed(from: answer), answer)
        }
        let signed = try XCTUnwrap(FirmTemplateSignature.ending(of: "Regards,\n" + Self.taipei.joined(separator: "\n"), sender: Self.sandy))
        for answer in ["Regards, " + Self.taipei.joined(separator: " "), "Regards, 林小明 | Sandy Lin"] {
            XCTAssertEqual(signed.removed(from: answer), "Regards, 林小明 | Sandy Lin")
        }
    }

    /// The logo goes with the template it belongs to: it links to the site the template names, or to a
    /// page of it where it is as wide as a wordmark. No other picture goes, a product's with a link to its
    /// page among them, and nor does an element that holds the message too.
    ///
    /// Revert-check: `removeTemplateLogo` doing nothing for the first two, and without each test of its
    /// two guards for one of the others.
    func testPictureAboveTheName_goesOnlyWhereItIsTheLogo() throws {
        func picture(_ target: String, _ size: String = #"width="90" height="30""#) -> String { "<a href=\"\(target)\"><img src=\"cid:kept\" \(size)></a>" }
        for (picture, goes) in [
            (Self.logo, true), (picture("https://example.com/en/index.html"), true), (picture("https://www.brand.example.org/"), false),
            (picture("https://www.example.com/", #"width="111" height="72""#), true), (picture("https://www.example.com/products/lamp", #"width="100" height="100""#), false),
            (picture("https://www.example.com/", #"width="800" height="600""#), false), (#"<img src="cid:stamp" width="90" height="30">"#, false),
            (Self.logo + Self.logo, false)
        ] {
            let body = html(["Happy New Year to you too.", "", picture] + Self.taipei)
            let cleaned = try XCTUnwrap(EmailDOMQuoteRemover.removeQuotes(from: body, sender: Self.sandy))
            XCTAssertEqual(cleaned.contains("<img"), !goes, picture)
            XCTAssertFalse(cleaned.contains("Sandy Lin"), picture)
        }
        let oneBlock = "<div>Happy New Year to you too.<br><br>" + Self.logo + "<br>" + Self.taipei.joined(separator: "<br>") + "</div>"
        XCTAssertEqual(derived(oneBlock, Self.sandy, isHTML: true), Derived("Happy New Year to you too."))
    }

    /// The logo goes too where it has a paragraph of its own and a blank line opens the paragraph the
    /// rows are in, as Outlook writes the template for a sender who parted the two. The rows take their
    /// paragraph with them, that blank line included, so the line above the name is of an element that
    /// is out of the body and still holds the template's text: read as text beside the logo, it kept the
    /// logo under a message whose signature was gone (code review of PR 776, 2027-01-01). A picture
    /// that is not the logo still stays there, and so does a logo above the message's own words.
    ///
    /// Revert-check: without `removeTemplateLogo`'s guard on a line whose element has no parent, the
    /// first body keeps its logo; with that function's text guard passing a line over (`continue`) in
    /// place of ending the search, which removes the first one's logo as well, the third loses its own.
    func testLogoInAParagraphOfItsOwn_overRowsWhoseParagraphOpensWithABlankLine_goes() throws {
        let rows = "<br>" + Self.taipeiOnTwoRows.joined(separator: "<br>")
        for (paragraphs, goes) in [
            (["Happy New Year to you too.", "", Self.logo, rows], true),
            (["Happy New Year to you too.", "", #"<img src="cid:stamp" width="90" height="30">"#, rows], false),
            ([Self.logo, "Happy New Year to you too.", rows], false)
        ] {
            let body = html(paragraphs)
            let cleaned = try XCTUnwrap(EmailDOMQuoteRemover.removeQuotes(from: body, sender: Self.sandy))
            XCTAssertEqual(cleaned.contains("<img"), !goes, body)
            XCTAssertFalse(cleaned.contains("Sandy Lin"), body)
            XCTAssertEqual(derived(body, Self.sandy, isHTML: true), Derived("Happy New Year to you too."), body)
        }
    }

    /// The message as it was reported (2027-01-01, build 866; names and numbers changed): a reply from
    /// Outlook whose template is one paragraph of line breaks that opens with the firm's logo, under a
    /// picture the author pasted and over Outlook's quoted header, with the same template below that.
    /// The template goes with its logo, and the picture stays: it is what the message is about.
    ///
    /// Revert-check: `taiwanStreetPattern` or `taiwanDistrictPattern` answering nothing, and `phonePattern`
    /// asking for the "+" before the country's code or refusing "(MVPN)"; each leaves the whole block.
    func testReportedReply_templateInOneParagraphUnderAPicture_goesAndThePictureStays() throws {
        let sender = SignatureSender(displayName: "Eric Chen(陳志明_Example)", address: "eric_chen@example.com")
        func paragraph(_ content: String) -> String { "<p class=\"MsoNormal\"><span lang=\"EN-US\">\(content)<o:p></o:p></span></p>" }
        let template = """
            <p class="MsoNormal" style="mso-margin-top-alt:auto;mso-margin-bottom-alt:auto"><span lang="EN-US"><a href="http://www.example.com/">\
            <span style="color:#171717;text-decoration:none"><img border="0" width="115" height="20" style="width:1.1979in;height:.2083in" \
            id="Picture_x0020_1" src="cid:image001.png@01DC7A5D.2F3B4C10"></span></a></span><span lang="EN-US" style="font-size:9.0pt;color:#666666"><br>
            </span><b><span lang="EN-US" style="font-size:8.0pt;color:#3C2814"><br>
            </span></b><b><span style="font-size:9.0pt;color:#3C2814">陳志明</span></b><b><span style="font-size:9.0pt;color:#3C2814">
            </span></b><b><span lang="EN-US" style="font-size:9.0pt;color:#548DD4">|&nbsp;
            </span></b><b><span lang="EN-US" style="font-size:9.0pt;color:#3C2814">Eric Chen</span></b><b><span lang="EN-US" style="font-size:9.0pt;color:#548DD4">&nbsp;
            </span></b><span lang="EN-US" style="font-size:9.0pt;color:#3B2515"><br>
            </span><span lang="EN-US" style="font-size:9.0pt;color:#548DD4">\(Self.dashes)</span><span lang="EN-US" style="font-size:9.0pt;color:#3C2814"><br>
            </span><span lang="EN-US" style="font-size:7.5pt;color:#3C2814">T: 886.2.5555.9001 EXT:35002 (MVPN)
            <br>
            M: 886.955.55.5002<br>
            No. 76, Example St.,<br>
            Beitou District, Taipei City 112<br>
            </span><span style="font-size:7.5pt;color:#3C2814">台北巿北投區範例街</span><span lang="EN-US" style="font-size:7.5pt;color:#3C2814">76</span>\
            <span style="font-size:7.5pt;color:#3C2814">號</span><span lang="EN-US" style="font-size:7.5pt;color:#3C2814"><br>
            </span><u><span lang="EN-US" style="font-size:9.0pt;color:#548DD4"><a href="http://www.example.com">www.example.com</a></span></u>\
            <span lang="EN-US" style="font-size:7.5pt;color:#3C2814"><o:p></o:p></span></p>
            """
        let header = "<div><div style=\"border:none;border-top:solid #E1E1E1 1.0pt;padding:3.0pt 0cm 0cm 0cm\"><p class=\"MsoNormal\"><b><span lang=\"EN-US\">From:</span></b>"
            + "<span lang=\"EN-US\"> Eric Chen(</span><span>陳志明</span><span lang=\"EN-US\">_Example) &lt;eric_chen@example.com&gt; <br><b>Sent:</b> Monday, December 28, 2026 9:05 AM<br>"
            + "<b>To:</b> Kevin &lt;kevin@example.org&gt;<br><b>Subject:</b> RE: Weekly<o:p></o:p></span></p></div></div>"
        let message = ["Hi Kevin,", "Both options end on the same day, as the three circles below show.", "I will update the plan by Tuesday Taipei time, thanks."]
        let body = "<html><body lang=\"ZH-TW\"><div class=\"WordSection1\">" + message.map(paragraph).joined() + paragraph("&nbsp;")
            + paragraph("<img border=\"0\" width=\"1117\" height=\"629\" id=\"_x0000_i1027\" src=\"cid:image002.png@01DC7A5D.2F3B4C10\">")
            + "<div>" + paragraph("&nbsp;") + template + "</div>" + paragraph("&nbsp;") + header
            + paragraph("&nbsp;") + paragraph("Here is the first draft.") + paragraph("&nbsp;") + template + "</div></body></html>"
        XCTAssertEqual(derived(body, sender, isHTML: true), Derived(message.joined(separator: " ")))
        let cleaned = try XCTUnwrap(EmailDOMQuoteRemover.removeQuotes(from: body, sender: sender))
        XCTAssertTrue(cleaned.contains("cid:image002.png"))
        XCTAssertFalse(cleaned.contains("cid:image001.png"))
        XCTAssertFalse(cleaned.contains("Eric Chen"))

        // The text part of the same message: a marker for each picture, and a link's target after its text.
        let text = message + ["", "[cid:image002.png@01DC7A5D.2F3B4C10]", "", "[cid:image001.png@01DC7A5D.2F3B4C10]<http://www.example.com/>", "",
                              "陳志明 |  Eric Chen", Self.dashes, "T: 886.2.5555.9001 EXT:35002 (MVPN)", "M: 886.955.55.5002", "No. 76, Example St.,",
                              "Beitou District, Taipei City 112", "台北巿北投區範例街76號", "www.example.com<http://www.example.com>", "",
                              "From: Eric Chen(陳志明_Example) <eric_chen@example.com>", "Sent: Monday, December 28, 2026 9:05 AM", "To: Kevin <kevin@example.org>",
                              "Subject: RE: Weekly", "", "Here is the first draft."]
        XCTAssertEqual(
            derived(text.joined(separator: "\r\n"), sender, isHTML: false), Derived(message.joined(separator: " ") + " [cid:image002.png@01DC7A5D.2F3B4C10]")
        )
    }

    // MARK: - What makes a block a template

    /// Whatever is typed in a template, on a row of its own or beside a row of the template's, the block is
    /// none, and the passes decide as they always did.
    ///
    /// Revert-check: `kind(of:linkTargets:sender:)` answering a title for a row it does not know, a second
    /// site in the one template and any in the other, and each pattern of a row without its `^` or its `$`.
    /// For the road and the district: either taken without the other in `match`; `taiwanStreetPattern`
    /// taking any words after the house number, a road that opens with no capital, or read without regard
    /// to case; `taiwanDistrictPattern` taking any words before the district, or the district or its city
    /// alone; and `phonePattern` taking any word in brackets after a number, "MVPN" without them, a
    /// country's code of one or two digits with no "+", or one of three with no mark after it.
    func testTypedRowAnywhereInATemplate_leavesTheBlock() {
        let typed = [
            "Not attending", "Vegetarian meal", "Plus one: Bob Jones", "Moved to Monday morning", "Closed Monday", "Approved",
            "Appointment: Dr. Lee, January 5, 10 AM", "Order 4821 - 12 Elm Street", "訂單4821號", "請送到公司", "Friday, January 5", "$450.00",
            "Driver: Bob Jones, 212-555-0143", "Bob Jones | 212-555-0143", "President | Bob Jones", "Bob Jones, CFA", "bob@example.com",
            "Email: bob@example.com", "Home: 212-555-0143", "Cell: 917-555-0199", "212-555-0142", "Emergency line: 212-555-1234",
            "https://docs.example.com/plan", "Pay online: https://pay.example.com/inv/4821", "WO26-0412, 12 Elm Street, Sonoma, CA 95476",
            "PO12-482-10-26, 12 Elm Street, Sonoma, CA 95476", "12 Oak Street", "Example Hall, Room 204", "Sonoma, CA 95476", "Kids Menu",
            "Appointment Cancelled", "Sales", "Treasurer", "M: Monday", "P.S. Bring ID", "Sent from my iPhone", Self.dashes,
            "C: 917-555-0199", "www.example.org", "One Example Plaza, Suite 400", "CA12-4821-10, 12 Elm Street, Sonoma, CA 95476",
            "Encl. Operating Agreement for Harbor View LLC", "Approved for Harbor View LLC", "P.S. Ask for Ann Lee of Example Bank",
            // A road with no district under it, a district with no road over it, and a number with a note of its own.
            "No. 12, Example Rd.,", "Xinyi District, Taipei City 110", "T: 886.2.5555.9001 (home)", "M: 886.955.55.5002 MVPN",
            // Under a label, two dates with an hour, hours, and figures that are no number; and a country's code run into the area's.
            "M: 4.1.2027 14.00", "M: 12.5.2027 14.00", "M: 9-5 10-12", "T: 1 2 34 56", "T: 88625.5555.9001 EXT:35002 (MVPN)"
        ]
        for (sender, template) in [(Self.jeffrey, Self.bank), (Self.sandy, Self.taipei), (Self.sandy, Self.taipeiOnTwoRows)] {
            XCTAssertEqual(match(["See you then."] + template, sender)?.firstRow, 1)
            for row in typed {
                for position in 1...template.count {
                    var rows = template
                    rows.insert(row, at: position)
                    XCTAssertNil(match(["See you then."] + rows, sender), "\(row) at \(position)")
                }
            }
            for position in template.indices {
                for typed in [template[position] + " until Friday", "until Friday " + template[position]] {
                    var rows = template
                    rows[position] = typed
                    XCTAssertNil(match(["See you then."] + rows, sender), typed)
                }
            }
        }
        // Where a road stands over its district, each has to be one: a line that only opens as a road does,
        // or only closes as a district does, is the author's. Each rule of the two is broken once by itself:
        // the road's word, its capital, and the city after the district.
        for (position, typed) in [
            (4, "No. 5, bring your passport to"), (4, "No. 5, Bring your passport"), (4, "No. 76, example st.,"), (4, "No. 76, example St.,"),
            (4, "Gate 2, No. 76, Example St.,"), (5, "Meet us in Beitou District, Taipei City"), (5, "Beitou District on Friday"),
            (5, "Beitou District"), (5, "Taipei City 112")
        ] {
            var rows = Self.taipeiOnTwoRows
            rows[position] = typed
            XCTAssertNil(match(["See you then."] + rows, Self.sandy), typed)
        }
    }

    /// Revert-check: each condition of `template(headedBy:sender:kinds:)`, but for the one that refuses
    /// dashes in the bank's, which the test above fails; a street or a district among the kinds the bank's
    /// takes; and the test in `match` that a street stands over a district and a district under a street.
    func testBlockThatLacksAMark_isNoTemplate() {
        func bank(without dropped: String...) -> [String] {
            ["See you then."] + Self.bank.filter { row in !dropped.contains(where: row.contains) }
        }
        XCTAssertNotNil(match(bank(without: "Floor 47", "10036", "Private Client"), Self.jeffrey))
        for dropped in ["NY5-529", "@example.com", "Vice President"] {
            XCTAssertNil(match(bank(without: dropped, "Private Client"), Self.jeffrey), dropped)
        }
        XCTAssertNil(match(bank(without: "T: "), Self.jeffrey))

        func taipei(without dropped: String...) -> [String] {
            ["See you then."] + Self.taipei.filter { row in !dropped.contains(where: row.contains) }
        }
        XCTAssertNotNil(match(taipei(without: "Tel", "76"), Self.sandy))
        XCTAssertNil(match(taipei(without: "Tel", "DID"), Self.sandy))
        XCTAssertNil(match(taipei(without: "----"), Self.sandy))
        XCTAssertNil(match(["See you then."] + Self.taipei + ["Senior Vice President"], Self.sandy))
        // The other template's rows, and the other one's name.
        let sandys = Self.bank.dropFirst().map { $0.replacingOccurrences(of: "jeffrey.palmer", with: "sandy1_lin") }
        XCTAssertNotNil(match(["See you then.", "Sandy Lin"] + sandys, Self.sandy))
        XCTAssertNil(match(["See you then.", "林小明 | Sandy Lin"] + sandys, Self.sandy))
        XCTAssertNil(match(["See you then.", "Sandy Lin"] + Self.taipei.dropFirst(), Self.sandy))
        XCTAssertNil(match(["See you then."] + Self.bank + [Self.taipei[5]], Self.jeffrey))

        // The address on two rows is a row of the one template, and only as the pair.
        func onTwoRows(without dropped: String...) -> [String] {
            ["See you then."] + Self.taipeiOnTwoRows.filter { row in !dropped.contains(where: row.contains) }
        }
        XCTAssertNotNil(match(onTwoRows(without: "No. 76", "Beitou District", "www."), Self.sandy))
        for dropped in ["No. 76", "Beitou District", "----", "T: ", "M: "] {
            XCTAssertNil(match(onTwoRows(without: dropped), Self.sandy), dropped)
        }
        XCTAssertNil(match(["See you then."] + Self.bank + Self.taipeiOnTwoRows[4...5], Self.jeffrey))
    }

    /// Only the sender's own name heads a template. A relative's, a namesake's or a colleague's does
    /// not, and neither does a row that says more than the name.
    ///
    /// Revert-check: each condition of `SignatureSender.isTemplateName(_:)` but the length it reads.
    func testTemplateName_isTheSendersOwnAndNothingElse() {
        for (row, header) in [
            ("Jeff Palmer, CFA", "Palmer, Jeffrey"), ("Jeffrey A. Palmer", "Palmer, Jeffrey"), ("JEFF PALMER, CFA®, CFP", "Palmer, Jeffrey"),
            ("Jeffrey Palmer", "Jeffrey Palmer"), ("Sandy Lin", "Sandy1 Lin"), ("Sandy Lin", "Sandy1 Lin(林小明_Example)")
        ] {
            XCTAssertTrue(SignatureSender(displayName: header, address: nil).isTemplateName(row), row)
        }
        for (row, header) in [
            ("Christina Lee", "Chris Lee"), ("Jeffrey Palmer", "Jeff Palmer"), ("Bob Palmer", "Palmer, Jeffrey"), ("Je Palmer", "Palmer, Jeffrey"), ("Jeffre Palmer", "Palmer, Jeffrey"),
            ("Mary Lee", "Mary-Jane Lee"), ("Jeff Parker", "Palmer, Jeffrey"), ("Jeff Palmer, Declined", "Palmer, Jeffrey"),
            ("Jeff Palmer | Director", "Palmer, Jeffrey"), ("Jeff Palmer - Approved", "Palmer, Jeffrey"), ("Dear Jeff Palmer", "Palmer, Jeffrey"),
            ("Jeff", "Palmer, Jeffrey"), ("Palmer", "Palmer, Jeffrey"), ("Jeff Palmer", "Jeffrey"), ("Jeff Palmer 2", "Palmer, Jeffrey")
        ] {
            XCTAssertFalse(SignatureSender(displayName: header, address: nil).isTemplateName(row), "\(row) from \(header)")
        }
    }

    /// Revert-check: `isNameInTwoScripts` answering for any words beside the name, and `otherScriptPattern`
    /// taking a Latin word.
    func testNameInTwoScripts_holdsBothOfTheHeadersNames() {
        for row in ["林小明 | Sandy Lin", "林小明|Sandy Lin", "林小明｜Sandy Lin", "Sandy Lin | 林小明"] {
            XCTAssertTrue(Self.sandy.isNameInTwoScripts(row), row)
        }
        for (row, header) in [
            ("王大文 | Sandy Lin", "Sandy1 Lin(林小明_Example)"), ("同意 林小明 | Sandy Lin", "Sandy1 Lin(林小明_Example)"),
            ("Example | Sandy Lin", "Sandy1 Lin(林小明_Example)"), ("林小明 | Sandy Lin | Declined", "Sandy1 Lin(林小明_Example)"),
            ("林小明 | Sandy Lin", "Sandy1 Lin"), ("Treasurer | Jane Smith", "Jane Smith (Treasurer)"), ("林小明", "Sandy1 Lin(林小明_Example)")
        ] {
            XCTAssertFalse(SignatureSender(displayName: header, address: nil).isNameInTwoScripts(row), row)
        }
    }

    /// Two headers that differ in their brackets alone read a row differently, so no cache may take one
    /// for the other.
    ///
    /// Revert-check: `namesInOtherScripts` left out of `cacheKeyComponent`.
    func testNamesInOtherScripts_areInEqualityAndTheCacheKey() {
        let plain = SignatureSender(displayName: "Sandy Lin", address: "sandy@example.com")
        let named = SignatureSender(displayName: "Sandy Lin(林小明_Example)", address: "sandy@example.com")
        XCTAssertEqual(named.namesInOtherScripts, ["林小明"])
        XCTAssertNotEqual(plain, named)
        XCTAssertNotEqual(plain.cacheKeyComponent, named.cacheKeyComponent)
        XCTAssertEqual(plain, SignatureSender(displayName: "Sandy Lin (Example)", address: "sandy@example.com"))
        // No name, no evidence: the sender is still unknown.
        XCTAssertEqual(SignatureSender(displayName: "Sandy (林小明)", address: nil), .unknown)
    }

    /// The rows stay where the message points at them, however its lines are wrapped and whatever closes
    /// it, where another person's record stands above, and where nothing does. An ordinary line that
    /// shares a word with those keeps nothing, and neither does a road or a district that ends the
    /// message: each is a row only with the other, and there it is where someone will be.
    ///
    /// Revert-check: each test of `signsUnderSignOff` and `isContactRow`, each line of the message asked by
    /// its last 320 characters, and for the first of the last two `visibleLines(above:in:)` answering the
    /// lines that `signatureLines` holds. For the road and the district that end a message: `isContactRow`
    /// answering for those two kinds as it does for a phone's. For the colleague's number with no "+":
    /// `phonePattern` asking for the "+" before the country's code.
    func testMessageThatKeepsTheRowsBelowIt_leavesTheBlock() {
        func unchanged(_ count: Int) -> String { String(repeating: "The fee schedule has not changed. ", count: count) }
        for above in [
            ["Our new address is below."], ["My cell is below."], ["Contact info below."], ["My number in the U.S. is below."], ["Here are my details"],
            ["Please send it here. Thanks!"], ["Please mail the check to this address."], ["Please return the forms to my office. Happy New Year!"],
            ["My number has changed.", "Thanks,"], ["The address is in my signature."], ["My new address and direct number are below.", "", "Thanks,", "Jeff"],
            ["The transfer cleared. Please send the original documents to the", "address below."], ["We have moved. Our address is below.", "Please update your records."],
            ["You can reach me at the numbers below."], ["My new address is below."] + Array(repeating: "The fee schedule has not changed.", count: 10),
            ["Please note that my new address and direct number are below. " + unchanged(12)], [unchanged(500)],
            ["The address for the original signed forms, along with a copy of your driver's license and a voided check, is below."],
            ["The address of our St. Louis office is below."], ["Please find below the address for the forms."], ["My e-mail is below."], ["My direct dial is below."],
            ["You can reach me using the details below."], ["If you have questions, please contact me with the information below."], ["My contact details are as follows."],
            ["Please mail the forms to the following address."], ["Please send it to our New York office."], ["Please note my new e-mail address."],
            ["I have a new phone number."], ["Please note the change of address."], ["Our office has moved."], ["Please see signature for my numbers."], ["My number is"],
            ["Please update your records."], ["My cell number is in my signature line."],
            ["The new signatory:"], ["樣品請寄到以下地址。", "謝謝！"], ["我的聯絡方式請見下方。"], ["我的連絡方式如下。"], ["樣品請寄至 公司 ，謝謝。"],
            ["這是我的新電話。"], ["請參考簽名檔。"], ["即日起新的聯絡窗口為林小明，請惠存。"], ["這是我的聯絡信箱，請惠存。"], ["新年後我們的地址會更改，請更新。"],
            ["Bob Jones", "Director", "bob@example.com"], ["王大文 | David Wang", "Tel: +886.2.5555.9002", "DID: +886.2.5555.5003"],
            // A colleague's number as the second report's people write it is another person's row as well.
            ["王大文 | David Wang", "T: 886.2.5555.9002 EXT:35003 (MVPN)"],
            ["Hi Kevin,", "[cid:image002.png@01DC7A5D.2F3B4C10] My number has changed."], ["\u{200E}"], ["", ""], []
        ] {
            XCTAssertNil(match(above + Self.bank, Self.jeffrey), "\(above)")
            XCTAssertNil(match(above + Self.taipei, Self.sandy), "\(above)")
            XCTAssertNil(match(above + Self.taipeiOnTwoRows, Self.sandy), "\(above)")
        }
        for above in [
            ["Call my office with any questions."], ["Here is the report you asked for."], ["Please send me the signed copy."], ["Call my cell, 917-555-0199, if you are late."],
            ["Happy New Year from all of us at the office!"], ["I will send the wire information tomorrow. See my answers below."], ["請打電話給我。"],
            ["Here is the link.", "https://docs.example.com/plan"], ["Here is the link.", "www.example.org/plan"], ["Thanks,"], ["See below."],
            ["We have moved the call to Friday."], ["The signature page is attached. Please see signature card."], ["Please sign the change of address form."],
            ["Her title is still", "Managing Director"], ["The buyer is still", "Example Bank"], ["See you then.", Self.dashes], [unchanged(400)]
        ] {
            XCTAssertNotNil(match(above + Self.bank, Self.jeffrey), "\(above)")
        }
        // A road or a district that ends the message, or the one over the other: under it the block goes,
        // as it did before either was a row of the one template.
        for above in [
            ["I will be at the show all day on Friday. You will find me in", "Xinyi District, Taipei City"],
            ["The dinner on Friday is in", "Financial District, New York City"], ["The driver will wait for you in front of", "No. 12, Zhongshan Rd."],
            ["The dinner on Friday is at", "No. 12, Zhongshan Rd.,", "Xinyi District, Taipei City 110"]
        ] {
            XCTAssertNotNil(match(above + Self.bank, Self.jeffrey), "\(above)")
            XCTAssertNotNil(match(above + Self.taipei, Self.sandy), "\(above)")
            XCTAssertNotNil(match(above + Self.taipeiOnTwoRows, Self.sandy), "\(above)")
        }
        let place = ["Hi Kevin,", "I will be at the show all day on Friday.", "Xinyi District, Taipei City", ""]
        for (sender, template) in [(Self.jeffrey, Self.bank), (Self.sandy, Self.taipei), (Self.sandy, Self.taipeiOnTwoRows)] {
            let kept = Derived("Hi Kevin, I will be at the show all day on Friday. Xinyi District, Taipei City")
            XCTAssertEqual(derived(html(place + template), sender, isHTML: true), kept)
            XCTAssertEqual(derived((place + template).joined(separator: "\n"), sender, isHTML: false), kept)
        }
        // Text outside any paragraph, above the rows and below them.
        let rows = Self.bank.map { "<div>\($0.isEmpty ? "<br>" : $0)</div>" }.joined()
        for body in ["<div>My new number is below.<div>Thanks,</div>\(rows)</div>", "<div><div>See you then.</div>\(rows)Bring your passport.</div>"] {
            XCTAssertEqual(derived(body, Self.jeffrey, isHTML: true)?.bubble?.contains("T: 212-555-0127"), true, body)
        }
    }

    /// Revert-check: `linkTargets` read in none of the places `kind(of:linkTargets:sender:)` and `match` do,
    /// and answered empty by `firmTemplate` and by `plainTextRow`.
    func testRowThatLinksSomewhereElse_leavesTheBlock() {
        let rows = ["See you then."] + Self.bank
        func index(of row: String) throws -> Int { try XCTUnwrap(rows.firstIndex(of: row)) }
        for (row, target, goes) in [
            ("jeffrey.palmer@example.com", "mailto:jeffrey.palmer@example.com", true), ("T: 212-555-0176", "tel:+12125550176", true),
            ("jeffrey.palmer@example.com", "mailto:bob@example.com", false), ("T: 212-555-0176", "https://pay.example.com/inv/4821", false),
            ("Bank of Example Private Bank", "https://docs.example.com/plan", false), ("Jeff Palmer, CFA", "https://docs.example.com/plan", false)
        ] {
            XCTAssertEqual(try match(rows, Self.jeffrey, links: [index(of: row): target]) != nil, goes, "\(row) to \(target)")
        }
        for (target, goes) in [("https://example.com/tw/", true), ("https://pay.example.com/inv/4821", false), ("www" + String(repeating: " ", count: 20_000) + "x", false)] {
            XCTAssertEqual(match(["See you then."] + Self.taipei, Self.sandy, links: [Self.taipei.count: target]) != nil, goes, String(target.prefix(40)))
        }
        // A road or a district that is a link is a place the author is sending, and a number's link dials it.
        for (row, target, goes) in [(3, "tel:+886255559001", true), (5, "https://maps.example.com/?q=1", false), (6, "https://maps.example.com/?q=1", false)] {
            XCTAssertEqual(match(["See you then."] + Self.taipeiOnTwoRows, Self.sandy, links: [row: target]) != nil, goes, "\(Self.taipeiOnTwoRows[row - 1]) to \(target)")
        }
        let linked = html(rows).replacingOccurrences(
            of: ">Bank of Example Private Bank<", with: #"><a href="https://docs.example.com/plan">Bank of Example Private Bank</a><"#
        )
        let text = rows.map { $0 == "Bank of Example Private Bank" ? $0 + " <https://docs.example.com/plan>" : $0 }.joined(separator: "\n")
        for (body, isHTML) in [(linked, true), (text, false)] {
            XCTAssertEqual(derived(body, Self.jeffrey, isHTML: isHTML)?.bubble?.contains("T: 212-555-0127"), true, body)
        }
    }

    /// Revert-check: the ancestors asked for in `firmTemplate`, and for the picture
    /// `removeSignatureLines`, which takes no picture among the rows.
    func testTemplateInATableOrAListOrAroundAPicture_stays() {
        let table = "<table>" + Self.bank.map { "<tr><td>\($0)</td></tr>" }.joined() + "</table>"
        let list = "<ul>" + Self.bank.map { "<li>\($0)</li>" }.joined() + "</ul>"
        var around = Self.bank
        around.insert(#"<img src="cid:photo" width="800" height="600">"#, at: 4)
        for body in ["<p>See you then.</p>" + table, "<p>See you then.</p>" + list, html(["See you then."] + around)] {
            XCTAssertEqual(derived(body, Self.jeffrey, isHTML: true)?.bubble?.contains("One Example Park, Floor 47"), true, body)
        }
    }

    /// The rows are read from the last one up, and no further than a template reaches, however many
    /// there are, blank ones too, and however long. The line above the template may be any length, and
    /// say again and again what the message is searched for.
    ///
    /// Revert-check: `maximumRowCount` for the first, `maximumLineCount` for the second,
    /// `maximumRowUTF16Count` for the third, and for the last two `rowText` left out of what
    /// `isTrailingSignatureContactLine` is asked, and `pointingPattern` taking the full stop of "st." in
    /// two ways.
    func testRowsPastATemplatesLength_areNotRead() {
        var asked = 0
        XCTAssertNil(FirmTemplateSignature.match(endingAt: 2_000, sender: Self.jeffrey, row: { _ in
            asked += 1
            return FirmTemplateSignature.Row(text: "T: 212-555-0176", linkTargets: [])
        }, above: { _ in [] }))
        XCTAssertLessThan(asked, 30)
        XCTAssertNil(match(["See you then."] + Self.bank.prefix(4) + Array(repeating: "", count: 80) + Self.bank.dropFirst(4), Self.jeffrey))
        let long = "T: 212-555-0127 | M: 917.555.0177" + String(repeating: " ", count: 200) + "| F: 704.555.0165"
        XCTAssertNil(match(["See you then."] + Self.bank + [long], Self.jeffrey))
        let start = Date()
        XCTAssertNotNil(match(["T 212" + String(repeating: " ", count: 10_000) + "555 / 0142"] + Self.bank, Self.jeffrey))
        XCTAssertNotNil(match([String(repeating: "address, st. 1 st. 2 st. 3 st. 4 st. 5 st. 6 st. 7 ", count: 40) + "Thanks."] + Self.bank, Self.jeffrey))
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }

    /// HONEST SCOPE: the first line of `match` says so at once, and its other conditions do without it.
    func testTemplateWithNoSender_stays() {
        XCTAssertNil(match(["See you then."] + Self.bank, .unknown))
        XCTAssertNil(match(["See you then."] + Self.taipei, .unknown))
    }

    // MARK: - Mail that is no template

    /// Emails from the two code reviews of PR 773 that found text removed, or a signature kept, by passes
    /// that had been taught these templates' rows and names. Each reads as it did before.
    ///
    /// HONEST SCOPE: no revert of this change fails these two tests. They fail when a pass is widened to
    /// take what is in them: a row with a figure or an address under the sender's name, a relative's or a
    /// namesake's name, a label before a bar.
    func testHTMLMailThatLooksLikeATemplate_readsAsBefore() {
        for (sender, rows, kept) in [
            (Self.harbor, ["Your visit is booked.", "Harbor Dental", Self.dashes, "Appointment: Dr. Lee, January 5, 10 AM", "12 Oak Street", "212-555-0142"], nil),
            (Self.harbor, ["Your invoice is ready.", "Harbor Dental", Self.dashes, "Pay online: https://pay.example.com/inv/4821", "12 Oak Street", "212-555-0142"], nil),
            (Self.harbor, ["Here is the menu.", "Harbor Dental", Self.dashes, "Roast chicken", "Garden salad", "Lemon tart", "Sparkling water", "Cheese board", "Fruit platter", "12 Oak Street", "212-555-0142"], nil),
            (Self.sandy, ["附件是報價單。", "林小明 | Sandy Lin", Self.dashes, "訂單4821號", "Tel: +886.2.5555.9001", "DID: +886.2.5555.5002"], nil),
            (Self.sandy, ["Here is my RSVP.", "Sandy Lin", "Not attending", "+886.2.5555.9001", "sandy1_lin@example.com"], nil),
            (Self.don, ["My wife can take you on Friday.", "Donna Smith", "Registered Nurse", "212-555-0143", "donna@example.com"], nil),
            (Self.jane, ["Please ship the samples to", "Bob Jones", "One Example Park, Floor 47", "New York, NY 10036", "212-555-0142"], nil),
            (Self.jane, ["Please book the room.", "Guest | Jane Smith", "Email | jane@example.com", "Phone | 212-555-0142"], nil),
            (Self.jane, ["Sure, you can send it here.", "Jane Smith", "One Example Plaza, Suite 400", "New York, NY 10036", "212-555-0142"], nil),
            (Self.jane, ["Sure, here are my numbers.", "Jane Smith", "DID: 212-555-0143", "Cell: 212-555-0142", "Office: 212-555-0144"], nil),
            (Self.jeffrey, ["Here is my RSVP.", "Jeff Palmer", "Not attending", "212-555-0142", "jeffrey.palmer@example.com"], nil),
            (Self.jeffrey, ["We will all be there.", "Jeff Palmer | jeffrey.palmer@example.com", "Bob Jones | bob@example.com", "Ann Lee | ann@example.com"], nil),
            (Self.jane, ["Let's meet Tuesday.", "Example Hall, Room 204", "Sonoma, CA 95476", "", "Jane Smith", "Director", "212-555-0142", "jane@example.com"],
             "Let's meet Tuesday. Example Hall, Room 204"),
            (Self.jane, ["The lease is attached.", "Thanks,", "Jane Smith", "Example Realty LLC", "100 Example Street, Suite 500", "New York, NY 10001"],
             "The lease is attached. Thanks, Jane Smith"),
            (Self.jeffrey, ["Thanks!", "https://example.com/doc/123", "", "Jeff Palmer, CFA", "Senior Vice President", "T: 212-555-0127", "jeffrey.palmer@example.com"],
             "Thanks! https://example.com/doc/123 Jeff Palmer, CFA"),
            (Self.jeffrey, ["Please find the signed form here:", "", "Jeff Palmer, CFA", "Wealth Planning", "Example Bank", "T: 212-555-0127", "jeffrey.palmer@example.com"],
             "Please find the signed form here: Jeff Palmer, CFA"),
            (Self.jeffrey, ["", "Jeff Palmer, CFA", "Wealth Planning", "Example Bank", "T: 212-555-0127", "jeffrey.palmer@example.com"], "Jeff Palmer, CFA"),
            (Self.harbor, ["We have moved.", "Harbor Dental", #"<a href="https://maps.example.com/?q=1">One Example Plaza, Suite 400</a>"#, "New York, NY 10036", "212-555-0142"],
             "We have moved. Harbor Dental One Example Plaza, Suite 400 New York, NY 10036 212-555-0142"),
            (Self.jane, ["Bob has the file.", "Best regards,", "Jane Smith", "US M: 212-555-0142", "Bob Jones", "Research Fellow", "bob@example.com", "212-555-0143"], nil),
            (Self.sandy, ["This was meant for my namesake.", "Sandy Lin", "Product Planning", "Tel: +886.2.5555.9001 EXT:35002", "Email: sandy2_lin@example.com"], nil)
        ] as [(SignatureSender, [String], String?)] {
            XCTAssertEqual(derived(html(rows), sender, isHTML: true)?.bubble, kept ?? rows.filter { !$0.isEmpty }.joined(separator: " "))
        }
    }

    func testPlainTextMailThatLooksLikeATemplate_readsAsBefore() {
        for (sender, rows, kept) in [
            (Self.jane, ["Here is my information for the trip.", "", "Jane Smith", "Phone: 212-555-0142", "Email: jane@example.com", "Emergency contact: Bob Jones", "Phone: 212-555-0143"], nil),
            (Self.jane, ["Yes, count me in for Saturday.", "", "Jane Smith", "Plus one: Bob Jones", "Vegetarian meal", "Phone: 212-555-0142", "Email: jane@example.com"], nil),
            (Self.jane, ["Here are my numbers.", "", "Jane Smith", "Cell: 212-555-0142", "Home: 212-555-0143", "Email: jane@example.com"], nil),
            (Self.jane, ["Here is my reply for the dinner.", "", "Jane Smith, Declined", "Phone: 212-555-0142", "Email: jane@example.com"], nil),
            (Self.harbor, ["Please keep these numbers handy.", "", "Harbor Dental", "Emergency line: 212-555-1234", "Customer service line: 212-555-5678"], nil),
            (Self.don, ["My wife can take you on Friday.", "", "Donna Smith, RN", "Pediatric Nurse, Harbor Clinic", "Cell: 212-555-0143", "", "Don Smith", "don@example.com"], nil),
            (Self.harbor, ["Hi Kevin,", "", "Harbor Dental - Appointment Cancelled", Self.dashes, "To rebook, call or write to us.", "Phone: 212-555-0142", "Email: office@harbordental.example.com"],
             "Hi Kevin, Harbor Dental - Appointment Cancelled"),
            (Self.jane, ["Please add me to the dinner list.", "", "Jane Smith", "Vegetarian meal", "", "Jane Smith", "Director", "Example Corp", "Tel: 212-555-0142", "Email: jane@example.com"],
             "Please add me to the dinner list. Jane Smith Vegetarian meal")
        ] as [(SignatureSender, [String], String?)] {
            XCTAssertEqual(
                derived(rows.joined(separator: "\n"), sender, isHTML: false)?.bubble, kept ?? rows.filter { !$0.isEmpty }.joined(separator: " ")
            )
        }
    }

    // MARK: - Helpers

    /// What the bubble and the conversation list show, each on one line.
    private struct Derived: Equatable {
        let bubble: String?
        let list: String?

        init(_ both: String) { (bubble, list) = (both, both) }

        init(_ result: ChatBubbleTextProcessingResult) {
            bubble = result.mainText?.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            list = result.listLine
        }
    }

    private func derived(_ body: String, _ sender: SignatureSender, isHTML: Bool) -> Derived? {
        Derived(isHTML
            ? ChatBubbleTextProcessor.htmlCompatibilityFallback(from: body, classifyRichContent: false, sender: sender)
            : ChatBubbleTextProcessor.plainTextOnlyFallback(from: body, sender: sender))
    }

    private func html(_ rows: [String]) -> String {
        #"<html><body><div class="WordSection1">"# + rows.map { row in
            "<p class=\"MsoNormal\">\(row.isEmpty ? "&nbsp;" : row.hasPrefix("<") ? row : row.replacingOccurrences(of: "&", with: "&amp;"))</p>"
        }.joined() + "</div></body></html>"
    }

    private func match(_ rows: [String], _ sender: SignatureSender, links: [Int: String] = [:]) -> FirmTemplateSignature.Match? {
        FirmTemplateSignature.match(endingAt: rows.count - 1, sender: sender, row: {
            FirmTemplateSignature.Row(text: rows[$0], linkTargets: links[$0].map { [$0] } ?? [])
        }, above: { rows[..<$0].reversed() })
    }
}
