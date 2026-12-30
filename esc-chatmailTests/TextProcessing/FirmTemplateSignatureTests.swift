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
        "Example Bank Private Bank", "One Example Park, Floor 47", "New York, NY 10036",
        "T: 212-555-0127 | M: 917.555.0177 | F: 704.555.0165", "jeffrey.palmer@example.com", "",
        "Office of Supervisory Jurisdiction", "Example Lynch, Pierce, Rowe & Smith Incorporated",
        "NY5-529-04-10, 300 Example Road, Melville, NY 11747", "T: 212-555-0176"
    ]
    private static let taipei = [
        "林小明 | Sandy Lin", dashes, "Tel: +886.2.5555.9001 EXT:35002", "DID: +886.2.5555.5002",
        "Taiwan M: +886.955.555.002", "5F, No. 76, Example St.,Beitou District, Taipei City, Taiwan 112",
        "台北巿北投區範例街76號", "www.example.com"
    ]
    private static let disclaimer = "This message, and any attachments, is for the intended recipient(s) only, may contain "
        + "information that is privileged, confidential and/or proprietary. If you are not the intended recipient, please "
        + "delete this message."

    // MARK: - The two reports

    /// Revert-check: `removeFirmTemplate` answering false for the HTML, and `FirmTemplateSignature.ending`
    /// answering nil for the text.
    func testBothTemplates_inEveryLayout_endTheMessageAboveTheName() {
        for (sender, template, last) in [(Self.jeffrey, Self.bank, "Happy New Year!"), (Self.sandy, Self.taipei, "Happy New Year to you too.")] {
            let rows = ["Hi Kevin,", last, ""] + template
            let escaped = template.map { $0.replacingOccurrences(of: "&", with: "&amp;") }.joined(separator: "<br>")
            let linked = html(rows)
                .replacingOccurrences(of: ">jeffrey.palmer@example.com<", with: #"><a href="mailto:jeffrey.palmer@example.com">jeffrey.palmer@example.com</a><"#)
                .replacingOccurrences(of: ">www.example.com<", with: #"><a href="http://www.example.com/tw/">www.example.com</a><"#)
            for body in [
                html(rows), linked, "<p>Hi Kevin,</p><p>\(last)</p><p>\(escaped)</p>", "<div>Hi Kevin,<br>\(last)<br><br>\(escaped)</div>",
                // Word gives the house number between Chinese words a span of its own.
                "<p>Hi Kevin,</p><p>\(last)</p><p>" + escaped.replacingOccurrences(of: "範例街76號", with: "範例街<span>76</span>號") + "</p>",
                html(rows) + "<hr><p>\(Self.disclaimer)</p>"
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

    /// Revert-check: `signsUnderSignOff` answering false where it answers true, and for the last its test
    /// for the logo's marker.
    func testTemplateUnderASignOff_keepsTheNameTheMessageIsSignedWith() {
        for (sender, template) in [(Self.jeffrey, Self.bank), (Self.sandy, Self.taipei)] {
            let rows = ["The forms are attached.", "Best regards,", ""] + template
            let kept = Derived("The forms are attached. Best regards, " + template[0])
            XCTAssertEqual(derived(html(rows), sender, isHTML: true), kept)
            XCTAssertEqual(derived(rows.joined(separator: "\n"), sender, isHTML: false), kept)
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
    /// again; for HTML, `tookFirmTemplate` false.
    func testMessageAboveATemplate_isNotReadAgain() {
        let answers = ["On 12/29/2026 9:00 AM, Kevin wrote:", "> Can we meet on Tuesday?", "Yes, 10 AM", "> Should I bring the forms?", "Please do.", ""]
        for (rows, kept) in [
            (["Hi Kevin,", "", "The forms are on their way. Sent via FedEx this morning.", "", "Thanks,", "Jeff", ""], nil),
            (["Hi Kevin,", "", "We are hosting a small lunch. Join us on Thursday, January 8 at noon.", ""], nil),
            (["Please call my assistant.", "", "Ann Lee", "Client Associate", "Tel: 212-555-0142", "ann.lee@example.com, 9 to 5 weekdays", ""], nil),
            (["The forms are ready to sign.", "", "Thanks,", "Jeff", "", "Upload the forms here https://portal.example.com/upload", ""], nil),
            (["Both files are up.", "", "Thanks,", "Jeff", "", "https://docs.example.com/plan", "https://docs.example.com/budget", ""], nil),
            (answers, "Yes, 10 AM > Should I bring the forms? Please do.")
        ] as [([String], String?)] {
            let message = kept ?? rows.filter { !$0.isEmpty }.joined(separator: " ")
            XCTAssertEqual(derived((rows + Self.bank).joined(separator: "\n"), Self.jeffrey, isHTML: false), Derived(message))
            if kept == nil { XCTAssertEqual(derived(html(rows + Self.bank), Self.jeffrey, isHTML: true), Derived(message)) }
        }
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
    /// Revert-check: the comparison with `above` in `PlainTextEnding.removed(from:)`.
    func testNameTypedAboveATemplateThePassesTakeWhole_stays() {
        let whole = ["Jeffrey Palmer", "Managing Director", "Example Bank", "NY5-529-04-10, 300 Example Road, Melville, NY 11747",
                     "T: 212-555-0127", "jeffrey.palmer@example.com"]
        let long = "The forms are attached, and the originals will follow by mail on Monday or Tuesday."
        for rows in [
            ["It is attached.", "", "Thanks,", "Jeff", ""], [long, "", "Thanks,", "Jeff", ""], [long, "", "Thanks,", "Jeffrey Palmer", ""],
            [long, "", "Please see Exhibit J", "", "-- "]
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
        for answer in ["See you then.", "See you then. 林小明 | Sandy Lin and more", "林小明 | Sandy Lin", "See you 林小明"] {
            XCTAssertEqual(ending.removed(from: answer), answer)
        }
        let signed = try XCTUnwrap(FirmTemplateSignature.ending(of: "Regards,\n" + Self.taipei.joined(separator: "\n"), sender: Self.sandy))
        for answer in ["Regards, " + Self.taipei.joined(separator: " "), "Regards, 林小明 | Sandy Lin"] {
            XCTAssertEqual(signed.removed(from: answer), "Regards, 林小明 | Sandy Lin")
        }
    }

    /// The logo goes with the template it belongs to: it links to the site the template names. No other
    /// picture goes, and nor does an element that holds the message too.
    ///
    /// Revert-check: `removeTemplateLogo` doing nothing for the first two, and without each test of its
    /// two guards for one of the others.
    func testPictureAboveTheName_goesOnlyWhereItIsTheLogo() throws {
        func picture(_ target: String, _ size: String = #"width="90" height="30""#) -> String { "<a href=\"\(target)\"><img src=\"cid:kept\" \(size)></a>" }
        for (picture, goes) in [
            (Self.logo, true), (picture("https://example.com/en/index.html"), true), (picture("https://www.brand.example.org/"), false),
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

    // MARK: - What makes a block a template

    /// Whatever is typed in a template, wherever in it, the block is none, and the passes decide as
    /// they always did.
    ///
    /// Revert-check: `kind(of:linkTargets:sender:)` answering a title for a row it does not know.
    func testTypedRowAnywhereInATemplate_leavesTheBlock() {
        let typed = [
            "Not attending", "Vegetarian meal", "Plus one: Bob Jones", "Moved to Monday morning", "Closed Monday", "Approved",
            "Appointment: Dr. Lee, January 5, 10 AM", "Order 4821 - 12 Elm Street", "訂單4821號", "請送到公司", "Friday, January 5", "$450.00",
            "Driver: Bob Jones, 212-555-0143", "Bob Jones | 212-555-0143", "President | Bob Jones", "Bob Jones, CFA", "bob@example.com",
            "Email: bob@example.com", "Home: 212-555-0143", "Cell: 917-555-0199", "212-555-0142", "Emergency line: 212-555-1234",
            "https://docs.example.com/plan", "Pay online: https://pay.example.com/inv/4821", "WO26-0412, 12 Elm Street, Sonoma, CA 95476",
            "PO12-482-10-26, 12 Elm Street, Sonoma, CA 95476", "12 Oak Street", "Example Hall, Room 204", "Sonoma, CA 95476", "Kids Menu",
            "Appointment Cancelled", "Sales", "Treasurer", "M: Monday", "P.S. Bring ID", "Sent from my iPhone", Self.dashes
        ]
        for (sender, template) in [(Self.jeffrey, Self.bank), (Self.sandy, Self.taipei)] {
            XCTAssertEqual(match(["See you then."] + template, sender)?.firstRow, 1)
            for row in typed {
                for position in 1...template.count {
                    var rows = template
                    rows.insert(row, at: position)
                    XCTAssertNil(match(["See you then."] + rows, sender), "\(row) at \(position)")
                }
            }
        }
    }

    /// Revert-check: each condition of `template(headedBy:sender:kinds:)`, but for the one that refuses
    /// dashes in the bank's, which the test above fails.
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
    /// shares a word with those keeps nothing.
    ///
    /// Revert-check: each test of `signsUnderSignOff` and `isContactRow`, `messageLineCount` at 6, and for
    /// the last two `visibleLines(above:in:)` answering the lines that `signatureLines` holds.
    func testMessageThatKeepsTheRowsBelowIt_leavesTheBlock() {
        for above in [
            ["Our new address is below."], ["My cell is below."], ["Contact info below."], ["My number in the U.S. is below."], ["Here are my details"],
            ["Please send it here. Thanks!"], ["Please mail the check to this address."], ["Please return the forms to my office. Happy New Year!"],
            ["My number has changed.", "Thanks,"], ["The address is in my signature."], ["My new address and direct number are below.", "", "Thanks,", "Jeff"],
            ["The transfer cleared. Please send the original documents to the", "address below."], ["We have moved. Our address is below.", "Please update your records."],
            ["You can reach me at the numbers below."], ["My new address is below."] + Array(repeating: "The fee schedule has not changed.", count: 10),
            ["The new signatory:"], ["樣品請寄到以下地址。", "謝謝！"], ["我的聯絡方式請見下方。"], ["Bob Jones", "Director", "bob@example.com"],
            ["王大文 | David Wang", "Tel: +886.2.5555.9002", "DID: +886.2.5555.5003"], ["", ""], []
        ] {
            XCTAssertNil(match(above + Self.bank, Self.jeffrey), "\(above)")
            XCTAssertNil(match(above + Self.taipei, Self.sandy), "\(above)")
        }
        for above in [
            ["Call my office with any questions."], ["Here is the report you asked for."], ["Please send me the signed copy."], ["Call my cell, 917-555-0199, if you are late."],
            ["Happy New Year from all of us at the office!"], ["I will send the wire information tomorrow. See my answers below."], ["請打電話給我。"],
            ["Here is the link.", "https://docs.example.com/plan"], ["Thanks,"]
        ] {
            XCTAssertNotNil(match(above + Self.bank, Self.jeffrey), "\(above)")
        }
        // Text outside any paragraph, above the rows and below them.
        let rows = Self.bank.map { "<div>\($0.isEmpty ? "<br>" : $0)</div>" }.joined()
        for body in ["<div>My new number is below.<div>Thanks,</div>\(rows)</div>", "<div><div>See you then.</div>\(rows)Bring your passport.</div>"] {
            XCTAssertEqual(derived(body, Self.jeffrey, isHTML: true)?.bubble?.contains("T: 212-555-0127"), true, body)
        }
    }

    /// Revert-check: `linkTargets` read in none of the places `kind(of:linkTargets:sender:)` and `match` do.
    func testRowThatLinksSomewhereElse_leavesTheBlock() {
        let rows = ["See you then."] + Self.bank
        func index(of row: String) throws -> Int { try XCTUnwrap(rows.firstIndex(of: row)) }
        for (row, target, goes) in [
            ("jeffrey.palmer@example.com", "mailto:jeffrey.palmer@example.com", true), ("T: 212-555-0176", "tel:+12125550176", true),
            ("jeffrey.palmer@example.com", "mailto:bob@example.com", false), ("T: 212-555-0176", "https://pay.example.com/inv/4821", false),
            ("Example Bank Private Bank", "https://docs.example.com/plan", false), ("Jeff Palmer, CFA", "https://docs.example.com/plan", false)
        ] {
            XCTAssertEqual(try match(rows, Self.jeffrey, links: [index(of: row): target]) != nil, goes, "\(row) to \(target)")
        }
        for (target, goes) in [("https://example.com/tw/", true), ("https://pay.example.com/inv/4821", false), ("www" + String(repeating: " ", count: 20_000) + "x", false)] {
            XCTAssertEqual(match(["See you then."] + Self.taipei, Self.sandy, links: [Self.taipei.count: target]) != nil, goes, String(target.prefix(40)))
        }
    }

    /// Revert-check: the ancestors asked for in `removeFirmTemplate`, and for the picture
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
    /// there are, blank ones too, and however long. The line above the template may be any length.
    ///
    /// Revert-check: `maximumRowCount` for the first, `maximumLineCount` for the second,
    /// `maximumRowUTF16Count` for the third, and for the last `rowText` left out of what
    /// `isTrailingSignatureContactLine` is asked.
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
