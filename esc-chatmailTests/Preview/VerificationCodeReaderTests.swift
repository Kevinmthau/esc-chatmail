import XCTest
@testable import esc_chatmail

/// Which emails deliver a code, and which code (`VerificationCodeReader`). A wrong code is
/// pasted without reading the email, so most of these are emails that must give none.
///
/// HONEST SCOPE: the wordings but the first are written from how such emails commonly read, not
/// captured from the senders they resemble.
final class VerificationCodeReaderTests: XCTestCase {
    // MARK: - Codes

    /// Revert-check: the standalone-line step in `VerificationCodeReader.codes`.
    func testReading_codeOnItsOwnLineUnderItsSentence_isRead() {
        let reading = read(
            subject: nil,
            "Example\n\nYour sign-in code is:\n\n482913\n\nEnter it on the sign-in page. It works for 10 minutes."
        )

        XCTAssertEqual(reading, .init(code: "482913", title: "Sign-in code", lifetime: "Works for 10 minutes"))
    }

    func testReading_sentencesThatNameTheirCode_giveIt() {
        let cases: [(text: String, code: String, title: String)] = [
            ("Your verification code is 482913. It expires in 5 minutes.", "482913", "Verification code"),
            ("Your security code: 7713. Don't share it with anyone.", "7713", "Security code"),
            ("482913 is your login code. Do not share it.", "482913", "Login code"),
            ("Use 482913 to sign in. Your one-time passcode expires in 15 minutes.", "482913", "One-time code"),
            ("Your one-time password (OTP) is 48291376. Valid for 3 mins.", "48291376", "One-time password"),
            ("Your authentication code for the account ending in 4471 is 482913. Never share it.", "482913", "Authentication code"),
            ("Enter this verification code: 482 913", "482 913", "Verification code"),
            ("Your login code is R2D3F. If you didn't request it, ignore this email.", "R2D3F", "Login code")
        ]

        for (text, code, title) in cases {
            let reading = read(subject: nil, text)
            XCTAssertEqual(reading?.code, code, text)
            XCTAssertEqual(reading?.title, title, text)
        }
    }

    /// A plain "code" counts with a disclaimer or a lifetime beside signing in or verifying.
    func testReading_plainCodeWithSignInWords_isRead() {
        let reading = read(
            subject: nil,
            "Confirm your email address\nYour confirmation code is below. Enter it in your browser.\nHVJ-4NN\n"
                + "If you didn't request this email, there's nothing to worry about."
        )

        XCTAssertEqual(reading?.code, "HVJ-4NN")
        XCTAssertEqual(reading?.title, "Verification code")
    }

    /// One box per character: a cell each (spaces between) or a line each.
    ///
    /// Revert-check: the single-character run in `standaloneCodes`, and `ungroupedIfBoxed`.
    func testReading_oneCharacterPerBox_isOneCode() {
        XCTAssertEqual(read(subject: nil, "Your verification code\n4 8 2 9 1 3\nExpires in 10 minutes")?.code, "482913")
        XCTAssertEqual(read(subject: nil, "Your verification code\n4\n8\n2\n9\n1\n3\nExpires in 10 minutes")?.code, "482913")
    }

    /// Letters alone are a code only right under the line that announces one.
    ///
    /// Revert-check: the `lettersOnlyCode` branch in `standaloneCodes`, and its `hasSuffix(":")`.
    func testReading_lettersOnlyLine_isACodeOnlyUnderItsAnnouncement() {
        let notice = "It expires in 10 minutes."
        XCTAssertEqual(read(subject: nil, "Your login code is:\nBKRTQ\n\(notice)")?.code, "BKRTQ")
        XCTAssertNil(read(subject: nil, "Use your login code.\nVERIFY\n\(notice)"))
    }

    func testReading_codeNamedOnlyByTheSubject_isRead() {
        XCTAssertEqual(read(subject: "Your Example sign-in code", "Example\n482913\nThanks")?.code, "482913")
        XCTAssertEqual(read(subject: "482913 is your verification code", "Thanks for signing up.")?.code, "482913")
    }

    func testLifetime_isWhatTheEmailSays() {
        func lifetime(_ sentence: String) -> String? {
            read(subject: nil, "Your verification code is 482913. Do not share it. \(sentence)")?.lifetime
        }

        XCTAssertEqual(lifetime("This code will expire in 1 hour."), "Works for 1 hour")
        XCTAssertEqual(lifetime("It is valid for ten minutes."), "Works for 10 minutes")
        XCTAssertNil(lifetime("It expires soon."))
    }

    // MARK: - Not codes

    /// Two codes that differ leave no answer; the same one twice, grouped or not, is one.
    ///
    /// Revert-check: `found.count == 1` in `VerificationCodeReader.finding`.
    func testReading_twoDifferentCodes_giveNone() {
        XCTAssertNil(read(subject: nil, "Your verification code is 482913. Your verification code is 771305. Do not share them."))
        XCTAssertEqual(
            read(subject: "Your verification code is 482913", "Your code:\n482 913\nExpires in 10 minutes")?.code,
            "482913"
        )
    }

    /// Two spellings that would be pasted differently are two codes: a hyphen in a code with
    /// letters is part of it (`pasteForm`).
    ///
    /// Revert-check: `pasteForm` as what tells two codes apart in `VerificationCodeReader.codes`.
    func testReading_codesThatDifferInAKeptHyphen_giveNone() {
        XCTAssertNil(read(subject: nil, "Your verification code is AB1-DEF. Your verification code is AB1DEF. Do not share them."))
        XCTAssertEqual(read(subject: nil, "Your verification code is 482-913. Enter the code 482913. Do not share it.")?.code, "482-913")
    }

    /// Revert-checks: the `bookingOrOffer`, `meeting` and `noun` exclusions, the
    /// `hasAutomatedNotice` conditions in `isCodeMail`, and `boundedToken`'s bounds.
    func testReading_mailThatDeliversNoCode_givesNone() {
        let cases: [(name: String, subject: String?, text: String)] = [
            ("a friend's message", nil, "Hey, the code is 4471, see you at 7"),
            ("a friend passing on a code", "Netflix", "They sent the verification code 482913, try that"),
            ("a booking", "Your reservation is confirmed",
             "Confirmation code: HM4K29XT\nCheck-in Friday. Log in to verify your details. Free cancellation, valid for 48 hours."),
            ("an offer", "20% off everything", "Use code SAVE2026 at checkout. Log in to redeem. Expires in 24 hours."),
            ("a meeting", "Weekly sync",
             "Join Zoom Meeting\nMeeting ID: 123 456 789\nPasscode: 246810\nDo not share this one-time passcode"),
            ("a ZIP code", nil, "Verify your address to sign in. ZIP code: 10001. This link expires in 10 minutes."),
            ("a phone number", nil, "Trouble with your security code? Do not share it. Call about the code: 555-1234"),
            ("a longer number", nil, "Your verification code was used. Do not share it. Order code 123456789012"),
            ("an amount and a year", nil, "Never share your security code.\n$4,829.13\n© 2026 Example"),
            ("a quoted email", nil, "Got it, thanks!\nOn Dec 16, 2026, Example wrote:\nYour sign-in code is 482913. It works for 10 minutes."),
            ("an alert with no code", "Security alert", "We will never ask for your verification code. If this wasn't you, reset your password.")
        ]

        for (name, subject, text) in cases {
            XCTAssertNil(read(subject: subject, text), name)
        }
    }

    /// Revert-check: the `maximumTextBytes` guard in `VerificationCodeReader.finding`.
    func testReading_longText_isNotRead() {
        let code = "Your sign-in code is 482913. It works for 10 minutes. "
        XCTAssertNotNil(read(subject: nil, code))
        XCTAssertNil(read(subject: nil, code + String(repeating: "More of the story. ", count: 700)))
    }

    // MARK: - The pasted form

    func testPasteForm_dropsOnlyWhatGroupsTheCode() {
        XCTAssertEqual(VerificationCodeReader.pasteForm(of: "482913"), "482913")
        XCTAssertEqual(VerificationCodeReader.pasteForm(of: "482 913"), "482913")
        XCTAssertEqual(VerificationCodeReader.pasteForm(of: "482-913"), "482913")
        XCTAssertEqual(VerificationCodeReader.pasteForm(of: "HVJ-4NN"), "HVJ-4NN")
    }

    private func read(subject: String?, _ text: String) -> VerificationCodeReader.Reading? {
        VerificationCodeReader.reading(subject: subject, text: text)
    }
}
