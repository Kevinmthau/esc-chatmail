import XCTest
@testable import esc_chatmail

/// Which emails deliver a code, and which code (`VerificationCodeReader`). A wrong code is
/// pasted without reading the email, so most of these are emails that must give none.
///
/// HONEST SCOPE: the wordings but the first are written from how such emails commonly read, not
/// captured from the senders they resemble.
final class VerificationCodeReaderTests: XCTestCase {
    // MARK: - Codes

    /// How senders commonly lay these out: a heading, a sentence, the code on its own line, a
    /// notice. Written from memory of the wording, not captured.
    func testReading_commonLayouts_giveTheirCode() {
        let cases: [(text: String, code: String)] = [
            ("A sign in attempt requires further verification.\nDevice: Chrome on macOS\nVerification code: 482913\n"
                + "If you did not attempt to sign in to your account, your password may be compromised.", "482913"),
            ("The verification code you need to access your account is:\n482913\n"
                + "If you did not request this code, someone else may be trying to access it.", "482913"),
            ("We received your request for a single-use code.\nYour single-use code is: 4829137\nDon't share it with anyone.", "4829137"),
            ("To verify your email address, enter this code:\n482913\nThis code will expire 10 minutes after this email was sent.", "482913"),
            ("Your Example verification code\n482913\nThis code can only be used once. It expires in 15 minutes.", "482913"),
            ("Login with your one-time code\n482913\nIf you didn't try to login, you can safely ignore this email.", "482913"),
            ("Here's your one-time code to sign in: 48291377\nIt will expire in 30 minutes. We'll never call to ask for it.", "48291377"),
            ("To authenticate, please use the following One Time Password (OTP):\n482913\n"
                + "Do not share this OTP with anyone. Customer service will never ask you for it. We hope to see you again soon.", "482913"),
            ("Press the button to sign in, or enter a code instead: 482913. It expires in 5 minutes. Sign in safely.", "482913"),
            ("Your one-time passcode is 482913 for your purchase of $42.10 at Example. It expires in 10 minutes.", "482913")
        ]
        for (text, code) in cases {
            XCTAssertEqual(read(subject: nil, text)?.code, code, text)
        }
    }

    /// The line under a code can name it too.
    ///
    /// Revert-check: the step for the line after the code in `announcement(above:in:)`.
    func testReading_codeNamedByTheLineUnderIt_isRead() {
        XCTAssertEqual(read(subject: nil, "Example\n482913\nThis verification code expires in 10 minutes.")?.code, "482913")
        XCTAssertEqual(read(subject: nil, "Example\n482913\nis your login code. It works for 10 minutes.")?.code, "482913")
    }

    /// Revert-check: the standalone-line step in `VerificationCodeReader.candidates`.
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
            ("482913 is your code to verify your account. It expires in 10 minutes.", "482913", "Verification code"),
            ("Your verification code is (482913)! It expires in 10 minutes.", "482913", "Verification code"),
            ("Use 482913 to sign in. Your one-time passcode expires in 15 minutes.", "482913", "One-time code"),
            ("Your one-time password (OTP) is 48291376. Valid for 3 mins.", "48291376", "One-time password"),
            ("Your authentication code for the account ending in 4471 is 482913. Never share it.", "482913", "Authentication code"),
            ("Enter this verification code: 482 913. It expires in 10 minutes.", "482 913", "Verification code"),
            ("Enter this code to sign in: 482913. It expires in 10 minutes.", "482913", "Sign-in code"),
            ("Use code 482913 to sign in. It expires in 10 minutes.", "482913", "Sign-in code"),
            ("Your one\u{2011}time passcode is 4829\u{2011}1377. Expires in 10 minutes", "4829-1377", "One-time code"),
            ("Your verification code is 482913. It expires in 10 minutes.\nAccount 48291376", "482913", "Verification code"),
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
    /// Revert-check: the `lettersOnlyCode` branch in `standaloneCodes`, and `hasSuffix(":")` in
    /// `announcement(above:in:)`.
    func testReading_lettersOnlyLine_isACodeOnlyUnderItsAnnouncement() {
        let notice = "It expires in 10 minutes."
        XCTAssertEqual(read(subject: nil, "Your login code is:\nBKRTQ\n\(notice)")?.code, "BKRTQ")
        XCTAssertNil(read(subject: nil, "Use your login code.\nVERIFY\n\(notice)"))
    }

    /// A subject can give the code, or say what the email is for. It announces no line of the
    /// body: the lone number there can be the end of an address.
    func testReading_subject_givesACodeButAnnouncesNoLine() {
        XCTAssertEqual(read(subject: "482913 is your verification code", "This code expires in 10 minutes.")?.code, "482913")
        XCTAssertEqual(read(subject: "Your Example sign-in code", "Example\nEnter this code:\n482913\nThanks")?.code, "482913")
        XCTAssertNil(read(subject: "Your Example sign-in code", "Example\nSee the picture above.\n94107"))
    }

    /// A subject names the sender and the topic as it names a code.
    ///
    /// Revert-checks: the first `guard` in `candidates`' `add`, `isSeparated` for a subject, and
    /// `isInBody` in `isDelivered`.
    func testReading_subjectThatOnlyMentionsACode_givesNone() {
        let body = "Use the button below to log in. It works for 10 minutes."
        XCTAssertNil(read(subject: "Your login code - Base44", body))
        XCTAssertNil(read(subject: "Your security code: 2026", body))
        XCTAssertNil(read(subject: "Security code 4471 changes", body))
        XCTAssertNil(read(subject: "New security code: 4471", "The pool gate was repaired. Please latch it behind you."))
        // And takes nothing from the body's own.
        let given = "Your verification code is 482913. It expires in 10 minutes."
        for subject in ["Your verification code - NVIDIA", "Your verification code - Base44", "Your verification code: 23andMe"] {
            XCTAssertEqual(read(subject: subject, given)?.code, "482913", subject)
        }
    }

    /// A sender's name with a digit in it is no second code.
    func testReading_nameWithADigit_isNoSecondCode() {
        for name in ["Auth0", "23andMe"] {
            let text = "\(name)\nYour verification code is:\n482913\nExpires in 10 minutes"
            XCTAssertEqual(read(subject: "Your \(name) verification code", text)?.code, "482913", name)
        }
    }

    func testLifetime_isWhatTheEmailSays() {
        func lifetime(_ sentence: String) -> String? {
            read(subject: nil, "Your verification code is 482913. Do not share it. \(sentence)")?.lifetime
        }

        XCTAssertEqual(lifetime("This code will expire in 1 hour."), "Works for 1 hour")
        XCTAssertEqual(lifetime("It is valid for ten minutes."), "Works for 10 minutes")
        XCTAssertNil(lifetime("It expires soon."))
        // Someone else's time: the card said the code worked as long.
        XCTAssertNil(lifetime("Our support team works 24 hours a day."))
        XCTAssertNil(lifetime("Magic links expire in 24 hours."))
        XCTAssertNil(lifetime("Active sessions end after 12 hours."))
        XCTAssertEqual(lifetime("This link is valid for 24 hours. The code expires in 10 minutes."), "Works for 10 minutes")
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
    /// Revert-check: `pasteForm` as what tells two codes apart in `VerificationCodeReader.candidates`.
    func testReading_codesThatDifferInAKeptHyphen_giveNone() {
        XCTAssertNil(read(subject: nil, "Your verification code is AB1-DEF. Your verification code is AB1DEF. Do not share them."))
        XCTAssertEqual(read(subject: nil, "Your verification code is 482-913. Enter the code 482913. Do not share it.")?.code, "482-913")
    }

    /// Revert-checks: `meeting`, and `saysHowLong` and `disownsARequest` in `isDelivered`.
    func testReading_mailThatDeliversNoCode_givesNone() {
        let cases: [(name: String, subject: String?, text: String)] = [
            ("a friend's message", nil, "Hey, the code is 4471, see you at 7"),
            ("a friend passing on a code", "Netflix", "They sent the verification code 482913, try that"),
            ("a booking", "Your reservation is confirmed",
             "Confirmation code: HM4K29XT\nCheck-in Friday. Log in to verify your details. Free cancellation, valid for 48 hours."),
            ("an offer", "20% off everything", "Use code SAVE2026 at checkout. Log in to redeem. Expires in 24 hours."),
            ("a meeting", "Weekly sync",
             "Join Zoom Meeting\nMeeting ID: 123 456 789\nPasscode: 246810\nDo not share this one-time passcode"),
            ("a meeting's own one-time code", nil,
             "Join Zoom Meeting\nYour one-time passcode is 246810. It expires in 10 minutes."),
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

    /// A code of another kind has "code" in its name too. The emails are about money, parcels and
    /// offers, with the security footer such mail carries.
    ///
    /// Revert-checks: `plainNames` taking any word before "code"; the `bookingOrOffer` and
    /// `purchase` conditions in `isDelivered`, and its `isDigitsOrHyphenated`.
    func testReading_otherKindsOfCode_giveNone() {
        for text in [
            "Enter your one-time use code SAVE2026 at checkout for 20% off your first order.",
            "20% off your next purchase\nYour single-use code: A7K2P9QX\nExpires in 24 hours.",
            "You're in! Your code: SAVE2026. Valid for 24 hours. Log in to start.",
            "Amount $42.10\nAuthorization code: 048291\nIf you did not make this purchase, log in to your account.",
            "Order number 12\nAuthorization code: 048291\nNever share your security code with anyone.",
            "You sent 250 to J Smith\nSort code: 20-45-67\nNever share your one-time passcode with anyone.",
            "Your wire was sent.\nSWIFT code: CHASUS33\nWe will never ask for your security code.",
            "You will get verification codes from short code 72975. Never share your verification code with anyone.",
            "Your transfer was returned. Reason code: 48291. Log in to see why. If this wasn't you, contact us.",
            "Booking number: 4482.913.771\nPIN code: 4829\nCheck-in Friday. Never share your verification code.",
            "Confirmation code: HM4K29XT\nNever share your verification code with anyone.",
            "Your confirmation code is HM4K29. If you did not request this change, log in to your account.",
            "Your code is 482913. Log in to see your receipt. It works for 24 hours.",
            "We changed your address. Confirmation code: 482913. If you didn't request this change, log in to your account.",
            "Take $10 off. Your single-use code: A7K2P9QX. Expires in 24 hours.",
            "Your order is ready.\nPickup code: 482913\nSign in to see it. Didn't request this? Contact us.",
            "Your document is ready. Access code: 48291\nSign in to view. This link expires in 48 hours."
        ] {
            XCTAssertNil(read(subject: nil, text), text)
        }
    }

    /// A link's own value is not for typing, and neither is what stands beside a code's name by
    /// chance.
    ///
    /// Revert-checks: `webAddress` in `normalized`; `useCodeToSignIn` taking letters;
    /// `namesSomethingElse`; `noAnnouncement` in `announces`; in `announcement(above:in:)`,
    /// `labelOfSomethingElse`, `isSentence`, and `announces` for `announcesWhatFollows`.
    func testReading_valuesNothingCallsACode_giveNone() {
        for text in [
            "Verify your email with the button below, or paste this link:\nhttps://example.com/verify?code=48291377\n"
                + "This link expires in 24 hours. If you didn't request this, ignore it.",
            "Click to sign in: https://example.com/login/otp:482913\nIf you didn't request this, ignore it.",
            "Starting in May, apps must use OAuth2 to sign in. Never share your security code.",
            "Your verification code expires at: 1430\nEnter it on the sign-in page. Never share your verification code.",
            "Didn't get your verification code? Text HELP to: 48291\nIt expires in 10 minutes.",
            "Your verification code for order: 48291\nIt expires in 10 minutes.",
            "Here's the login code for user: kevin123\nIt expires in 10 minutes.",
            "48291377\nYour verification code is shown in the app. It expires in 10 minutes.",
            "We sent a verification code to the phone number ending in:\n4471\nIt expires in 10 minutes.",
            "Never share your verification code.\n94107\nIt expires in 10 minutes.",
            "Enter your verification code for the card ending\n4471\nIt expires in 10 minutes.",
            "Enter your verification code on the sign-in page.\nCase\n48291377\nIt expires in 10 minutes.",
            "Enter your verification code on the sign-in page.\nIt expires in 10 minutes.\nAustin TX\n78701",
            "This verification code expires in 10 minutes.\n78701"
        ] {
            XCTAssertNil(read(subject: nil, text), text)
        }
    }

    /// A code the rules cannot read to its end is none of it: the card copied "Tr4x". Where the
    /// email announced it, no number further down stands in for it.
    ///
    /// Revert-checks: `runEnd` in `openingCode`; `isCutFromAPassword`; `furtherGroup`;
    /// `continuesAnEarlierRun`; `return nil` for an `.unreadable` announcement in `candidates`.
    func testReading_codeThatCannotBeReadWhole_givesNone() {
        let notice = " It expires in 10 minutes."
        for text in [
            "Your one-time password is: Tr4x!9Qz" + notice,
            "Your one-time password is aB3d#9kQ2." + notice,
            "Your one-time password is: Kx7mPq2!" + notice,
            "Your one-time password is: *Kx7mPq2" + notice,
            "Your one-time password is: Kx7mPq2-\n" + notice,
            "(Kx7mPq2) is your one-time password." + notice,
            "Your one-time password:\nKX7MPQ2*\n" + notice,
            "Your verification code is A1B2 C3D4." + notice,
            "Your verification code is 4829 XKTP." + notice,
            "Your verification code is a1b2 c3d4." + notice,
            "Your verification code is 4829 - 1377." + notice,
            "Your verification code:\n4829\n1377\n" + notice,
            "Your verification code:\n4\n8\n2\n9\n-\n1\n3\n7\n7\n" + notice,
            "Your verification code is 123 456 789." + notice,
            "Your verification code is 4829\u{B7}1377." + notice,
            "123 456 789 is your verification code." + notice,
            "12 34 56 78 is your verification code." + notice,
            "Your verification code 482913 has expired." + notice,
            "Your verification code is BKRTQ." + notice + "\nYour verification code:\n2026",
            "Your verification code is BKRTQX9ZW.\nEnter the code on the page.\n94107\n" + notice,
            "Your verification code:\nAB12CD34E\n94107\n" + notice,
            "Your verification code\n2026\n" + notice
        ] {
            XCTAssertNil(read(subject: nil, text), text)
        }
    }

    /// An announced code that cannot be read is unclear, not absent: absent, the email's plain part
    /// is asked, and may hold the footer's number alone.
    ///
    /// Revert-check: `return nil` for an `.unreadable` line in `candidates`.
    func testFinding_unreadableCodeUnderItsHeading_isUnclear() {
        XCTAssertEqual(
            VerificationCodeReader.finding(subject: nil, text: "Your verification code:\nAB12CD34E\n94107\nIt expires in 10 minutes."),
            .unclear
        )
    }

    /// The card replaces the bubble, so a person's message would lose all but the code. None of
    /// these says what only automated mail says.
    ///
    /// Where they do say it, the markup tells them apart (`isWrittenInAMailApp`,
    /// `VerificationCodePreviewBuilderTests`).
    ///
    /// Revert-checks: `shareWarning` counted without `ownStrongName`, an instruction counted as a
    /// notice, and `personalWords`, in `isDelivered`.
    func testReading_personPassingOnACode_givesNone() {
        for text in [
            "Hi! Use the login code 4829 on the keypad, then the alarm. The dog needs a walk at 5. Thanks, Anna",
            "Thanks for feeding the cat! Enter the security code 4829 to get in, the keys are under the mat.",
            "Here's the verification code: 482913, don't share it with anyone. Are we still on for Friday?",
            "Your login code is 482913, it expires in 10 minutes. I can bring dessert on Friday.",
            "Your verification code is 482913. It expires in 10 minutes. Dinner is at 7, bring wine! Mum"
        ] {
            XCTAssertNil(read(subject: nil, text), text)
        }
        XCTAssertNil(read(
            subject: "Netflix code",
            "Here you go, and bring the keys please.\nFrom: Example <a@example.com>\nSent: Tuesday, December 16, 2026 7:44 AM\n"
                + "To: Anna\nSubject: Your code\nYour verification code is 482913. It expires in 10 minutes."
        ))
    }

    /// The sender writes the text, so no step may be worse than linear in it: each input repeats
    /// something a pattern could start over on, at the longest text each entry reads. The slowest
    /// takes a few hundredths of a second; one lookup in the whole text at each match took 0.6 s.
    ///
    /// HONEST SCOPE: the bound catches a step that hangs, not that one.
    func testFinding_repeatedInput_isLinear() {
        for unit in [
            "code ", "your code ", "your code for ", "your code is ", "code: 1", "1 ", "A\n", "1234\n", "your code:\n1234\n",
            "use ", "A1-", "is your ", "use 12345 to sign ", "482913 is your code ", "your code is 482913 ", "code 482913 ", "works ", "works for 1", "didn't ", "http://", "From:\n", "didn&#39;t "
        ] {
            let start = Date()
            let text = String(repeating: unit, count: VerificationCodeReader.maximumTextBytes / unit.utf8.count)
            _ = VerificationCodeReader.finding(subject: nil, text: text)
            _ = VerificationCodeReader.mayHoldCode(String(repeating: unit, count: 200_000 / unit.utf8.count))
            XCTAssertLessThan(Date().timeIntervalSince(start), 1, unit)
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
