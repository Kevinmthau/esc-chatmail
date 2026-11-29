import XCTest
@testable import esc_chatmail

final class EmailNormalizerTests: XCTestCase {

    // MARK: - normalize Tests

    func testNormalize_gmailWithDots_removesDots() {
        let result = EmailNormalizer.normalize("first.last@gmail.com")
        XCTAssertEqual(result, "firstlast@gmail.com")
    }

    func testNormalize_gmailWithMultipleDots_removesAllDots() {
        let result = EmailNormalizer.normalize("first.middle.last@gmail.com")
        XCTAssertEqual(result, "firstmiddlelast@gmail.com")
    }

    func testNormalize_gmailWithPlusAddressing_removesPlusSuffix() {
        let result = EmailNormalizer.normalize("user+tag@gmail.com")
        XCTAssertEqual(result, "user@gmail.com")
    }

    func testNormalize_gmailWithDotsAndPlus_removesBoth() {
        let result = EmailNormalizer.normalize("first.last+newsletter@gmail.com")
        XCTAssertEqual(result, "firstlast@gmail.com")
    }

    func testNormalize_googlemail_convertsToGmail() {
        let result = EmailNormalizer.normalize("user@googlemail.com")
        XCTAssertEqual(result, "user@gmail.com")
    }

    func testNormalize_googlemailWithDotsAndPlus_normalizesCompletely() {
        let result = EmailNormalizer.normalize("first.last+tag@googlemail.com")
        XCTAssertEqual(result, "firstlast@gmail.com")
    }

    func testNormalize_nonGmailAddress_preservesDots() {
        let result = EmailNormalizer.normalize("first.last@example.com")
        XCTAssertEqual(result, "first.last@example.com")
    }

    func testNormalize_nonGmailAddress_preservesPlusAddressing() {
        let result = EmailNormalizer.normalize("user+tag@outlook.com")
        XCTAssertEqual(result, "user+tag@outlook.com")
    }

    func testNormalize_uppercaseEmail_lowercases() {
        let result = EmailNormalizer.normalize("User@GMAIL.COM")
        XCTAssertEqual(result, "user@gmail.com")
    }

    func testNormalize_whitespace_trimsWhitespace() {
        let result = EmailNormalizer.normalize("  user@gmail.com  ")
        XCTAssertEqual(result, "user@gmail.com")
    }

    func testNormalize_noAtSymbol_returnsLowercasedTrimmed() {
        let result = EmailNormalizer.normalize("  INVALID  ")
        XCTAssertEqual(result, "invalid")
    }

    func testNormalize_emptyString_returnsEmpty() {
        let result = EmailNormalizer.normalize("")
        XCTAssertEqual(result, "")
    }

    // MARK: - isGmailAddress Tests

    func testIsGmailAddress_gmail_returnsTrue() {
        XCTAssertTrue(EmailNormalizer.isGmailAddress("user@gmail.com"))
    }

    func testIsGmailAddress_googlemail_returnsTrue() {
        XCTAssertTrue(EmailNormalizer.isGmailAddress("user@googlemail.com"))
    }

    func testIsGmailAddress_gmailUppercase_returnsTrue() {
        XCTAssertTrue(EmailNormalizer.isGmailAddress("user@GMAIL.COM"))
    }

    func testIsGmailAddress_otherDomain_returnsFalse() {
        XCTAssertFalse(EmailNormalizer.isGmailAddress("user@outlook.com"))
    }

    func testIsGmailAddress_gmailSubdomain_returnsFalse() {
        XCTAssertFalse(EmailNormalizer.isGmailAddress("user@mail.gmail.com"))
    }

    // MARK: - extractEmail Tests

    func testExtractEmail_nameAngleBrackets_extractsEmail() {
        let result = EmailNormalizer.extractEmail(from: "John Smith <john@example.com>")
        XCTAssertEqual(result, "john@example.com")
    }

    func testExtractEmail_unbalancedAngleBracketInDisplayName_extractsOnlyAddress() {
        // Revert-check: unquoted display-name brackets must not become part of
        // the address capture, or it returns "3 Jerry <tom@x.com".
        let result = EmailNormalizer.extractEmail(from: "Tom <3 Jerry <tom@x.com>")
        XCTAssertEqual(result, "tom@x.com")
    }

    func testExtractEmail_quotedLocalPartWithAngleBrackets_preservesAddress() {
        let emails = [
            #""a<b"@example.com"#,
            #""a>b"@example.com"#,
            #""a<b>c"@example.com"#,
            #""a@<b>"@example.com"#,
            #""a\"<b"@example.com"#,
            #""a\\<b"@example.com"#,
            #""a\<b\>"@example.com"#
        ]

        for email in emails {
            XCTAssertEqual(EmailNormalizer.extractEmail(from: "Display <\(email)>"), email)
            XCTAssertEqual(EmailNormalizer.extractEmail(from: "Tom <3 Jerry <\(email)>"), email)
        }
    }

    func testExtractEmail_quotedNameAngleBrackets_extractsEmail() {
        let result = EmailNormalizer.extractEmail(from: "\"Smith, John\" <john@example.com>")
        XCTAssertEqual(result, "john@example.com")
    }

    func testExtractEmail_plainEmail_returnsEmail() {
        let result = EmailNormalizer.extractEmail(from: "john@example.com")
        XCTAssertEqual(result, "john@example.com")
    }

    func testExtractEmail_bareEmailWithApostrophe_returnsFullEmail() {
        let result = EmailNormalizer.extractEmail(from: "o'connor@example.com")
        XCTAssertEqual(result, "o'connor@example.com")
    }

    func testExtractEmail_bareEmailWithDotAtomSpecials_returnsFullEmail() {
        let result = EmailNormalizer.extractEmail(from: "customer/department=shipping@example.com")
        XCTAssertEqual(result, "customer/department=shipping@example.com")

        let percentResult = EmailNormalizer.extractEmail(from: "user%dept@example.com")
        XCTAssertEqual(percentResult, "user%dept@example.com")
    }

    func testExtractEmail_unsupportedBareLocalPartDoesNotReturnPartialEmail() {
        XCTAssertNil(EmailNormalizer.extractEmail(from: #"o\connor@example.com"#))
        XCTAssertNil(EmailNormalizer.extractEmail(from: "o:connor@example.com"))
    }

    func testExtractEmail_plainEmailWithWhitespace_trimmed() {
        let result = EmailNormalizer.extractEmail(from: "  john@example.com  ")
        XCTAssertEqual(result, "john@example.com")
    }

    func testExtractEmail_commentDisplayName_extractsBareEmail() {
        let result = EmailNormalizer.extractEmail(from: "john@example.com (John Smith)")
        XCTAssertEqual(result, "john@example.com")
    }

    func testExtractEmail_leadingDisplayNameWithoutBrackets_extractsBareEmail() {
        let result = EmailNormalizer.extractEmail(from: "John Smith john@example.com")
        XCTAssertEqual(result, "john@example.com")
    }

    func testExtractEmail_noEmail_returnsNil() {
        let result = EmailNormalizer.extractEmail(from: "John Smith")
        XCTAssertNil(result)
    }

    func testExtractEmail_emptyString_returnsNil() {
        let result = EmailNormalizer.extractEmail(from: "")
        XCTAssertNil(result)
    }

    // MARK: - extractAllEmails Tests

    func testExtractAllEmails_singleEmail_returnsArray() {
        let result = EmailNormalizer.extractAllEmails(from: "john@example.com")
        XCTAssertEqual(result, ["john@example.com"])
    }

    func testExtractAllEmails_multipleEmails_returnsAll() {
        let result = EmailNormalizer.extractAllEmails(from: "john@example.com, jane@example.com")
        XCTAssertEqual(result, ["john@example.com", "jane@example.com"])
    }

    func testExtractAllEmails_mixedFormats_extractsAll() {
        let result = EmailNormalizer.extractAllEmails(from: "John <john@example.com>, jane@example.com")
        XCTAssertEqual(result, ["john@example.com", "jane@example.com"])
    }

    func testExtractAllEmails_commentDisplayName_extractsBareEmail() {
        let result = EmailNormalizer.extractAllEmails(from: "john@example.com (John Smith)")
        XCTAssertEqual(result, ["john@example.com"])
    }

    func testExtractAllEmails_emptyString_returnsEmpty() {
        let result = EmailNormalizer.extractAllEmails(from: "")
        XCTAssertEqual(result, [])
    }

    func testExtractAllEmails_noEmails_returnsEmpty() {
        let result = EmailNormalizer.extractAllEmails(from: "John, Jane")
        XCTAssertEqual(result, [])
    }

    // MARK: - extractDisplayName Tests

    func testExtractDisplayName_nameAngleBrackets_extractsName() {
        let result = EmailNormalizer.extractDisplayName(from: "John Smith <john@example.com>")
        XCTAssertEqual(result, "John Smith")
    }

    func testExtractDisplayName_quotedName_extractsWithoutQuotes() {
        let result = EmailNormalizer.extractDisplayName(from: "\"Smith, John\" <john@example.com>")
        XCTAssertEqual(result, "Smith, John")
    }

    func testExtractDisplayName_plainEmail_returnsNil() {
        let result = EmailNormalizer.extractDisplayName(from: "john@example.com")
        XCTAssertNil(result)
    }

    func testExtractDisplayName_emptyNameBeforeBracket_returnsNil() {
        let result = EmailNormalizer.extractDisplayName(from: "<john@example.com>")
        XCTAssertNil(result)
    }

    func testExtractDisplayName_commentDisplayName_extractsComment() {
        let result = EmailNormalizer.extractDisplayName(from: "john@example.com (John Smith)")
        XCTAssertEqual(result, "John Smith")
    }

    func testExtractDisplayName_leadingDisplayNameWithoutBrackets_extractsName() {
        let result = EmailNormalizer.extractDisplayName(from: "John Smith john@example.com")
        XCTAssertEqual(result, "John Smith")
    }

    // MARK: - extractDisplayName RFC 2047 Tests (issue #149)

    func testExtractDisplayName_rfc2047Base64Name_decodes() {
        let result = EmailNormalizer.extractDisplayName(
            from: "=?utf-8?B?SsO2cmcgTcO8bGxlcg==?= <jorg@example.com>"
        )
        XCTAssertEqual(result, "Jörg Müller")
    }

    func testExtractDisplayName_rfc2047QEncodedName_decodes() {
        let result = EmailNormalizer.extractDisplayName(
            from: "=?utf-8?q?Jos=C3=A9_Garc=C3=ADa?= <jose@example.com>"
        )
        XCTAssertEqual(result, "José García")
    }

    func testExtractDisplayName_quotedRFC2047Name_decodesAndUnquotes() {
        let result = EmailNormalizer.extractDisplayName(
            from: "\"=?utf-8?Q?Costco_Wholesale?=\" <news@costco.example.com>"
        )
        XCTAssertEqual(result, "Costco Wholesale")
    }

    func testExtractDisplayName_rfc2047NameDecodingToQuotedPhrase_stripsDecodedQuotes() {
        // "=?utf-8?B?IkFjbWUsIEluYyI=?=" decodes to "\"Acme, Inc\"" — the
        // quotes only appear after decoding and must still be stripped.
        let result = EmailNormalizer.extractDisplayName(
            from: "=?utf-8?B?IkFjbWUsIEluYyI=?= <hello@acme.example.com>"
        )
        XCTAssertEqual(result, "Acme, Inc")
    }

    func testExtractDisplayName_multiWordRFC2047Name_decodesAcrossWords() {
        // Multibyte character split across adjacent encoded words.
        let result = EmailNormalizer.extractDisplayName(
            from: "=?UTF-8?B?ww==?= =?UTF-8?B?iW1pbGll?= <emilie@example.com>"
        )
        XCTAssertEqual(result, "Émilie")
    }

    func testExtractDisplayName_malformedRFC2047Name_keptVerbatim() {
        let result = EmailNormalizer.extractDisplayName(
            from: "=?utf-8?B?!!!notbase64!!!?= <x@example.com>"
        )
        XCTAssertEqual(result, "=?utf-8?B?!!!notbase64!!!?=")
    }

    func testExtractDisplayName_rfc2047CommentName_decodes() {
        let result = EmailNormalizer.extractDisplayName(
            from: "jose@example.com (=?utf-8?B?Sm9zw6k=?=)"
        )
        XCTAssertEqual(result, "José")
    }

    // MARK: - extractDisplayName: Outlook quote-wrapped names

    /// Outlook and Exchange wrap a recipient's name in single quotes, bare or
    /// inside the quoted string, and sanitizing kept them, so titles showed
    /// `'Jacob Laycock'`. Each header form the extractor parses is covered.
    ///
    /// Revert-check: removing the `strippingWrappingQuotes` call in
    /// `EmailNormalizer.sanitizeDisplayName(_:)` fails this test.
    func testExtractDisplayName_outlookQuoteWrappedName_peelsQuotes() {
        let email = "jacob.laycock@studs.com"
        let headers = [
            "'Jacob Laycock' <\(email)>",
            "\"'Jacob Laycock'\" <\(email)>",
            "\"\u{2018}Jacob Laycock\u{2019}\" <\(email)>",
            "\u{201C}Jacob Laycock\u{201D} <\(email)>",
            "\"' Jacob Laycock '\" <\(email)>",
            "\(email) ('Jacob Laycock')",
            "'Jacob Laycock' \(email)"
        ]
        for header in headers {
            XCTAssertEqual(EmailNormalizer.extractDisplayName(from: header), "Jacob Laycock", header)
        }
        XCTAssertEqual(
            EmailNormalizer.extractDisplayName(from: "\"'\(email)'\" <\(email)>"),
            email,
            "Outlook's nameless recipient yields the bare address"
        )
        XCTAssertNil(EmailNormalizer.extractDisplayName(from: "\"''\" <\(email)>"), "Only quotes is no name")
        XCTAssertEqual(
            EmailNormalizer.extractDisplayName(from: "'Patrick O'Brien' <pobrien@example.com>"),
            "Patrick O'Brien",
            "An apostrophe inside a wrapped name stays"
        )
    }

    /// A name that becomes quote-wrapped only once decoded is peeled too:
    /// decoding runs before quote-stripping.
    ///
    /// Revert-check: peeling before `RFC2047Decoder.decode` in
    /// `EmailNormalizer.sanitizeDisplayName(_:)` fails this test, and so does
    /// removing its `strippingWrappingQuotes` call.
    func testExtractDisplayName_rfc2047NameDecodingToSingleQuotedName_peelsDecodedQuotes() {
        let email = "jacob.laycock@studs.com"
        for header in ["=?utf-8?B?J0phY29iIExheWNvY2sn?= <\(email)>", "=?utf-8?Q?=27Jacob_Laycock=27?= <\(email)>"] {
            XCTAssertEqual(EmailNormalizer.extractDisplayName(from: header), "Jacob Laycock", header)
        }
    }

    /// HONEST SCOPE: passes without the fix too. It fails if the peel
    /// over-matches: a quote inside a name, or one that does not wrap the
    /// whole name (Google Groups' relay form), is part of the name.
    func testExtractDisplayName_quoteNotWrappingWholeName_isKept() {
        let cases = [
            "Patrick O'Brien <pobrien@example.com>": "Patrick O'Brien",
            "'Til Tuesday <band@example.com>": "'Til Tuesday",
            "\"'Jacob Laycock' via Studs Team\" <studs-team@googlegroups.com>": "'Jacob Laycock' via Studs Team"
        ]
        for (header, expected) in cases {
            XCTAssertEqual(EmailNormalizer.extractDisplayName(from: header), expected, header)
        }
    }

    // MARK: - formatAsDisplayName Tests

    func testFormatAsDisplayName_dotSeparated_formatsAsTitleCase() {
        let result = EmailNormalizer.formatAsDisplayName(email: "firstname.lastname@gmail.com")
        XCTAssertEqual(result, "Firstname Lastname")
    }

    func testFormatAsDisplayName_underscoreSeparated_formatsAsTitleCase() {
        let result = EmailNormalizer.formatAsDisplayName(email: "john_doe@example.com")
        XCTAssertEqual(result, "John Doe")
    }

    func testFormatAsDisplayName_hyphenSeparated_formatsAsTitleCase() {
        let result = EmailNormalizer.formatAsDisplayName(email: "mary-jane@example.com")
        XCTAssertEqual(result, "Mary Jane")
    }

    func testFormatAsDisplayName_singleWord_capitalized() {
        let result = EmailNormalizer.formatAsDisplayName(email: "admin@example.com")
        XCTAssertEqual(result, "Admin")
    }

    func testFormatAsDisplayName_mixedCase_normalizes() {
        let result = EmailNormalizer.formatAsDisplayName(email: "JOHN.DOE@example.com")
        XCTAssertEqual(result, "John Doe")
    }

    func testFormatAsDisplayName_noAtSymbol_formatsUsername() {
        let result = EmailNormalizer.formatAsDisplayName(email: "john.doe")
        XCTAssertEqual(result, "John Doe")
    }

    // MARK: - isBetterDisplayName Tests

    func testIsBetterDisplayName_moreNameParts_isTrue() {
        let result = EmailNormalizer.isBetterDisplayName("John Smith", than: "John")
        XCTAssertTrue(result)
    }

    func testIsBetterDisplayName_fewerNameParts_isFalse() {
        let result = EmailNormalizer.isBetterDisplayName("John", than: "John Smith")
        XCTAssertFalse(result)
    }

    func testIsBetterDisplayName_samePartsButLonger_isTrue() {
        let result = EmailNormalizer.isBetterDisplayName("Jonathan Smith", than: "John Smith")
        XCTAssertTrue(result)
    }

    func testIsBetterDisplayName_samePartsButShorter_isFalse() {
        let result = EmailNormalizer.isBetterDisplayName("John Smith", than: "Jonathan Smith")
        XCTAssertFalse(result)
    }

    func testIsBetterDisplayName_sameLengthSameParts_isFalse() {
        let result = EmailNormalizer.isBetterDisplayName("John Doe", than: "Jane Doe")
        XCTAssertFalse(result)
    }

    func testIsBetterDisplayName_newIsNil_isFalse() {
        let result = EmailNormalizer.isBetterDisplayName(nil, than: "John")
        XCTAssertFalse(result)
    }

    func testIsBetterDisplayName_newIsEmpty_isFalse() {
        let result = EmailNormalizer.isBetterDisplayName("", than: "John")
        XCTAssertFalse(result)
    }

    func testIsBetterDisplayName_existingIsNil_isTrue() {
        let result = EmailNormalizer.isBetterDisplayName("John", than: nil)
        XCTAssertTrue(result)
    }

    func testIsBetterDisplayName_existingIsEmpty_isTrue() {
        let result = EmailNormalizer.isBetterDisplayName("John", than: "")
        XCTAssertTrue(result)
    }

    func testIsBetterDisplayName_bothNil_isFalse() {
        let result = EmailNormalizer.isBetterDisplayName(nil, than: nil)
        XCTAssertFalse(result)
    }

    func testIsBetterDisplayName_forEmail_replacesSinglePartAddressDerivedName() {
        let result = EmailNormalizer.isBetterDisplayName("Kevin", than: "Kmthau", forEmail: "kmthau@example.com")
        XCTAssertTrue(result)
    }

    func testIsBetterDisplayName_forEmail_preservesMoreCompleteAddressDerivedName() {
        let result = EmailNormalizer.isBetterDisplayName("John", than: "John Doe", forEmail: "john.doe@example.com")
        XCTAssertFalse(result)
    }

    func testIsBetterDisplayName_forEmail_prefersIntentionalHeaderCasing() {
        let result = EmailNormalizer.isBetterDisplayName("BONBONWHIMS", than: "Bonbonwhims", forEmail: "bonbonwhims@example.com")
        XCTAssertTrue(result)
    }

    func testIsBetterDisplayName_forEmail_decodedNameReplacesPersistedEncodedWordGarbage() {
        // A garbled raw encoded-word persisted by an earlier build must lose
        // to any decoded candidate — even a "shorter" single-part one.
        let result = EmailNormalizer.isBetterDisplayName(
            "José",
            than: "=?utf-8?B?Sm9zw6k=?=",
            forEmail: "jose@example.com"
        )
        XCTAssertTrue(result)
    }

    func testIsBetterDisplayName_forEmail_encodedWordNeverReplacesCleanName() {
        let result = EmailNormalizer.isBetterDisplayName(
            "=?utf-8?B?Sm9zw6k=?=",
            than: "José",
            forEmail: "jose@example.com"
        )
        XCTAssertFalse(result)
    }

    // MARK: - isBetterDisplayName: address-shaped names

    /// A To/Cc header written as `"jacob.laycock@studs.com" <jacob.laycock@studs.com>`
    /// splits into more comparison parts than the address-derived "Jacob Laycock",
    /// which is how it used to take the stored name.
    ///
    /// Revert-check: removing the `isEmailAddressShapedDisplayName` guard in
    /// `EmailNormalizer.isBetterDisplayName(_:than:forEmail:)` fails this test.
    func testIsBetterDisplayName_forEmail_addressShapedNameNeverReplacesAddressDerivedName() {
        let result = EmailNormalizer.isBetterDisplayName(
            "jacob.laycock@studs.com",
            than: "Jacob Laycock",
            forEmail: "jacob.laycock@studs.com"
        )
        XCTAssertFalse(result)
    }

    /// Revert-check: removing the `isEmailAddressShapedDisplayName` guard in
    /// `EmailNormalizer.isBetterDisplayName(_:than:forEmail:)` fails this test
    /// (the longer address beat a one-word name of the same part count).
    func testIsBetterDisplayName_forEmail_addressShapedNameNeverReplacesOneWordName() {
        let result = EmailNormalizer.isBetterDisplayName(
            "jacob.laycock@studs.com",
            than: "Jake",
            forEmail: "jacob.laycock@studs.com"
        )
        XCTAssertFalse(result)
    }

    /// The other half of the rule, and what heals a row that already holds the
    /// address: the next header that names the person replaces it.
    ///
    /// Revert-check: removing the `isEmailAddressShapedDisplayName` guard in
    /// `EmailNormalizer.isBetterDisplayName(_:than:forEmail:)` fails this test
    /// (a one-word name shorter than the address never won it back).
    func testIsBetterDisplayName_forEmail_nameReplacesAddressShapedName() {
        let result = EmailNormalizer.isBetterDisplayName(
            "Jake",
            than: "jacob.laycock@studs.com",
            forEmail: "jacob.laycock@studs.com"
        )
        XCTAssertTrue(result)
    }

    /// The stored name must not depend on which header was processed last.
    ///
    /// Revert-check: removing the `isEmailAddressShapedDisplayName` guard in
    /// `EmailNormalizer.isBetterDisplayName(_:than:forEmail:)` fails this test
    /// (From-then-Cc order ended on the address).
    func testIsBetterDisplayName_forEmail_headerOrderDoesNotFlipNameToAddress() {
        let email = "jacob.laycock@studs.com"
        func fold(_ candidates: [String]) -> String? {
            candidates.reduce(nil) { stored, candidate in
                EmailNormalizer.isBetterDisplayName(candidate, than: stored, forEmail: email) ? candidate : stored
            }
        }

        XCTAssertEqual(fold(["Jacob Laycock", email]), "Jacob Laycock", "From header, then an address-shaped Cc name")
        XCTAssertEqual(fold([email, "Jacob Laycock"]), "Jacob Laycock", "Address-shaped To name, then a From header")
    }

    /// HONEST SCOPE: passes without the fix too. It pins what the guard leaves
    /// alone: an address-shaped name still fills an empty slot, so a Person
    /// named only by such a header is stored exactly as before.
    func testIsBetterDisplayName_forEmail_addressShapedNameStillFillsEmptyName() {
        XCTAssertTrue(EmailNormalizer.isBetterDisplayName(
            "jacob.laycock@studs.com",
            than: nil,
            forEmail: "jacob.laycock@studs.com"
        ))
    }

    /// The encoded-word guard runs first: a raw encoded-word on screen is worse
    /// than an address, so a decoded address-shaped candidate still replaces it.
    ///
    /// Revert-check: moving the `isEmailAddressShapedDisplayName` guard above the
    /// `RFC2047Decoder.containsEncodedWord` guard in
    /// `EmailNormalizer.isBetterDisplayName(_:than:forEmail:)` fails this test.
    func testIsBetterDisplayName_forEmail_addressShapedNameStillReplacesEncodedWordGarbage() {
        let result = EmailNormalizer.isBetterDisplayName(
            "jose@example.com",
            than: "=?utf-8?B?Sm9zw6k=?=",
            forEmail: "jose@example.com"
        )
        XCTAssertTrue(result)
    }

    func testIsEmailAddressShapedDisplayName_addressesAndNames() {
        XCTAssertTrue(EmailNormalizer.isEmailAddressShapedDisplayName("jacob.laycock@studs.com"))
        XCTAssertTrue(EmailNormalizer.isEmailAddressShapedDisplayName("Jacob (jacob.laycock@studs.com)"))
        XCTAssertFalse(EmailNormalizer.isEmailAddressShapedDisplayName("Jacob Laycock"))
        XCTAssertFalse(EmailNormalizer.isEmailAddressShapedDisplayName("@jacob"))
        XCTAssertFalse(EmailNormalizer.isEmailAddressShapedDisplayName("Jacob @ Studs"))
    }

    /// The bare pattern needs a dotted domain ending in an ASCII label, so a
    /// dotless, internationalized or domain-literal address used to count only
    /// where it was the participant's own. Any `local@domain` written with no
    /// space counts now, another participant's included: `ceo@intranet` was
    /// shown as a sender's name (architecture review 2026-11, found in the
    /// accessibility review).
    ///
    /// Revert-check: dropping `foldedTextHasAddressShape` from
    /// `EmailNormalizer.embedsBareOrBracketedAddress` fails this test.
    func testIsEmailAddressShapedDisplayName_dotlessInternationalizedOrLiteralAddress_isRecognizedOnItsOwn() {
        for address in ["ops@intranet", "jose@correo.españa", "ops@[192.0.2.1]", "security@chase.c\u{043E}m"] {
            XCTAssertTrue(EmailNormalizer.isEmailAddressShapedDisplayName(address), address)
            XCTAssertTrue(EmailNormalizer.isEmailAddressShapedDisplayName(address, forEmail: "admin@intranet"), address)
        }
        XCTAssertFalse(EmailNormalizer.isEmailAddressShapedDisplayName("Ops", forEmail: "ops@intranet"))
    }

    /// The full-width ＠ (U+FF20) and the small ﹫ (U+FE6B) fold to @, and so
    /// do full-width letters to ASCII, before the test; a zero-width space is
    /// dropped.
    ///
    /// Revert-check: dropping `precomposedStringWithCompatibilityMapping` from
    /// `EmailNormalizer.addressShapeFolded` fails this test.
    func testIsEmailAddressShapedDisplayName_compatibilityForms_areFoldedFirst() {
        for name in [
            "security\u{FF20}chase.com",
            "security\u{FE6B}chase.com",
            "\u{FF53}\u{FF45}\u{FF43}\u{FF20}\u{FF43}\u{FF48}\u{FF41}\u{FF53}\u{FF45}\u{FF0E}\u{FF43}\u{FF4F}\u{FF4D}"
        ] {
            XCTAssertTrue(EmailNormalizer.isEmailAddressShapedDisplayName(name), name)
        }
    }

    /// Revert-check: removing the `generalCategory != .format` filter in
    /// `EmailNormalizer.addressShapeFolded` fails this test (the zero-width
    /// space breaks the spaced domain's first label).
    func testIsEmailAddressShapedDisplayName_formatCharacters_areDroppedFirst() {
        XCTAssertTrue(EmailNormalizer.isEmailAddressShapedDisplayName("security @ chase\u{200B}.com"))
    }

    /// A spaced @ counts only before a dotted domain whose last label is two
    /// or more letters, in any script: so `security @ chase.com` is an
    /// address and `Jacob @ Studs` stays a name, by choice.
    ///
    /// Revert-check: making `EmailNormalizer.hasAddressShape` return false
    /// for a spaced @ fails this test; dropping its `isHostShaped` check fails
    /// it too (`Jacob @ Studs` is then hidden).
    func testIsEmailAddressShapedDisplayName_spacedAt_countsOnlyBeforeADottedDomain() {
        for name in ["security @ chase.com", "security@ chase.com", "security @chase.com", "security @ chase.c\u{043E}m", "Sales  @  mail.acme.co.uk"] {
            XCTAssertTrue(EmailNormalizer.isEmailAddressShapedDisplayName(name), name)
        }
        for name in ["Jacob @ Studs", "Ann @ Acme", "Bob @ 3.30pm", "Ann @ .com", "Tom (@tom)"] {
            XCTAssertFalse(EmailNormalizer.isEmailAddressShapedDisplayName(name), name)
        }
    }

    /// An @ followed by a combining mark or a variation selector is one grapheme that is not
    /// "@", and it is still drawn as an @ (review P1-1).
    ///
    /// Revert-check: asking `folded.contains("@")` (by `Character`) in place of
    /// `folded.unicodeScalars.contains("@")` in `EmailNormalizer.embedsBareOrBracketedAddress`
    /// fails this test.
    func testIsEmailAddressShapedDisplayName_atFollowedByAMark_isAskedByScalar() {
        for name in ["security@\u{034F}chase.com", "security@\u{FE0F}chase.com"] {
            XCTAssertFalse(name.contains("@"), "Precondition: no @ grapheme in \(name.unicodeScalars.map { $0.value })")
            XCTAssertTrue(EmailNormalizer.isEmailAddressShapedDisplayName(name))
            XCTAssertTrue(EmailNormalizer.isEmailAddressShapedDisplayName(name, forEmail: "attacker@example.net"))
        }
        // Here the @ is its own grapheme until the fold drops the zero-width space, which leaves
        // the mark right after it.
        let afterAFormatCharacter = "security@\u{200B}\u{0301}chase.com"
        XCTAssertFalse(
            EmailNormalizer.addressShapeFolded(afterAFormatCharacter).contains("@"),
            "Precondition: no @ grapheme once folded"
        )
        XCTAssertTrue(EmailNormalizer.isEmailAddressShapedDisplayName(afterAFormatCharacter))
    }

    /// Punctuation and symbols stuck to either end of a spaced domain are not part of it
    /// (review P2-4).
    ///
    /// Revert-check: removing the two `isPunctuationOrSymbol` trims in
    /// `EmailNormalizer.hasAddressShape` fails this test.
    func testIsEmailAddressShapedDisplayName_punctuationStuckToASpacedDomain_isNotPartOfIt() {
        for name in [
            "Chase \u{201C}security @ chase.com\u{201D}", "\u{2039}security @ chase.com\u{203A}",
            "\u{300C}security @ chase.com\u{300D}", "security @ chase.com\u{2705}", "security @ chase.com\u{3002}"
        ] {
            XCTAssertTrue(EmailNormalizer.isEmailAddressShapedDisplayName(name), name)
        }
    }

    /// ＠ and ﹫ take the spaced rule's dotted domain, so a Japanese name written with its
    /// affiliation stays a name and `security＠chase.com` is still caught (review P2-5).
    ///
    /// Revert-check: folding ＠ to an unspaced @ in `EmailNormalizer.addressShapeFolded` fails
    /// this test.
    func testIsEmailAddressShapedDisplayName_fullWidthAt_takesTheDottedDomain() {
        for name in ["田中＠営業部", "イベント＠渋谷", "ceo＠intranet", "ceo\u{FE6B}intranet"] {
            XCTAssertFalse(EmailNormalizer.isEmailAddressShapedDisplayName(name), name)
        }
        XCTAssertTrue(EmailNormalizer.isEmailAddressShapedDisplayName("security＠chase.com"))
        XCTAssertTrue(EmailNormalizer.isEmailAddressShapedDisplayName("ops＠intranet", forEmail: "ops@intranet"))
    }

    /// Revert-check: removing the punycode branch of `EmailNormalizer.isTopLevelLabel` fails
    /// this test (review P3-11).
    func testIsEmailAddressShapedDisplayName_spacedAtBeforeAPunycodeLastLabel_isAnAddress() {
        XCTAssertTrue(EmailNormalizer.isEmailAddressShapedDisplayName("security @ example.xn--p1ai"))
        XCTAssertTrue(EmailNormalizer.isEmailAddressShapedDisplayName("security @ example.XN--P1AI"))
        XCTAssertFalse(EmailNormalizer.isEmailAddressShapedDisplayName("security @ example.xn--\u{E9}1"))
    }

    /// The test runs at sync ingest and per conversation row on the main thread, and the
    /// spacing pass read each whitespace run again for every space in it: `@`, 32,000 spaces
    /// and `x` took 17 s (review P2-3). A bound in time, generous for a loaded runner: the
    /// linear passes take milliseconds.
    ///
    /// Revert-check: asking whether each whitespace scalar's run touches an @ (the old
    /// `isWhitespaceRunTouchingAt`) in `EmailNormalizer.foldedTextWithoutSpacesAroundAt` fails
    /// this test, and so does searching to the end of the name for each `@[` in
    /// `EmailNormalizer.domainLiteralEnd`.
    func testIsEmailAddressShapedDisplayName_longRunsOfSpacesOrBrackets_areLinear() {
        let spaces = "@" + String(repeating: " ", count: 32_000) + "x"
        var start = Date()
        _ = EmailNormalizer.isEmailAddressShapedDisplayName(spaces, forEmail: "a@b.com")
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.0, "Spaces")

        let brackets = String(repeating: "@[", count: 50_000)
        start = Date()
        _ = EmailNormalizer.isEmailAddressShapedDisplayName(brackets)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.0, "Brackets")
    }

    /// Building the folded name and the spacing pass's result with
    /// `String.UnicodeScalarView.append(contentsOf:)` cost the whole string so far on each call
    /// (review round 3, P2-2: `"a＠"` repeated 200,000 times took 1.37 s with -O, 5.2 s in Debug).
    /// Each test times one input at n and at 4n units and asks how much longer the larger took:
    /// about 4 when the test is linear, about 16 when it is quadratic, and the bound is 8. A ratio
    /// and not a time, so it holds on a slower or busier machine than this one. n is sized so the
    /// small run takes well over the clock's noise in Debug (about 70 ms and 50 ms on the iOS 27.0
    /// simulator on an Apple-silicon Mac).
    ///
    /// Revert-check: appending `" @ ".unicodeScalars` to a `String.UnicodeScalarView` for each ＠
    /// in `EmailNormalizer.addressShapeFolded` fails this test.
    func testIsEmailAddressShapedDisplayName_manyFullWidthAtSigns_isLinear() {
        let ratio = Self.growthRatio(n: 50_000) { count in
            String(repeating: "a\u{FF20}", count: count)
        } answer: { name in
            _ = EmailNormalizer.isEmailAddressShapedDisplayName(name)
        }
        XCTAssertLessThan(ratio, 8, "4n full-width at signs took \(ratio) times as long as n")
    }

    /// Revert-check: appending each kept run with `kept.append(contentsOf:)` to a
    /// `String.UnicodeScalarView` in `EmailNormalizer.foldedTextWithoutSpacesAroundAt` fails this
    /// test.
    func testIsEmailAddressShapedDisplayName_manyShortRunsOfSpaces_isLinear() {
        let ratio = Self.growthRatio(n: 80_000) { count in
            "@" + String(repeating: "a ", count: count)
        } answer: { name in
            _ = EmailNormalizer.isEmailAddressShapedDisplayName(name, forEmail: "a@b.com")
        }
        XCTAssertLessThan(ratio, 8, "4n short runs of spaces took \(ratio) times as long as n")
    }

    /// How much longer `answer` takes over `input(4 * n)` than over `input(n)`. Each is the
    /// fastest of three runs, after one run of the small input to warm up, so a stall on a loaded
    /// runner is counted at most once and is then outrun.
    private static func growthRatio(
        n: Int,
        input: (Int) -> String,
        answer: (String) -> Void
    ) -> Double {
        let small = input(n)
        let large = input(4 * n)
        answer(small)
        let smallSeconds = fastestSeconds(ofRuns: 3) { answer(small) }
        let largeSeconds = fastestSeconds(ofRuns: 3) { answer(large) }
        print("growthRatio n=\(n): \(smallSeconds) s, 4n: \(largeSeconds) s")
        return largeSeconds / smallSeconds
    }

    /// The fastest of `runs` timings of `body`, on the monotonic clock.
    private static func fastestSeconds(ofRuns runs: Int, _ body: () -> Void) -> TimeInterval {
        var fastest = TimeInterval.infinity
        for _ in 0..<runs {
            let start = ProcessInfo.processInfo.systemUptime
            body()
            fastest = min(fastest, ProcessInfo.processInfo.systemUptime - start)
        }
        return fastest
    }

    /// A display name is stored and shown as it is written: the bidi embeddings, overrides and
    /// isolates are stripped when it is sanitized, so `security\u{202E}moc.esahc@\u{202C}`, drawn
    /// as `security@chase.com`, is stored as `securitymoc.esahc@` (review P1-2).
    ///
    /// Revert-check: dropping `strippingBidiControls` from `EmailNormalizer.sanitizeDisplayName`
    /// fails this test.
    func testSanitizeDisplayName_stripsBidiControls_andKeepsDirectionMarks() {
        XCTAssertEqual(EmailNormalizer.sanitizeDisplayName("security\u{202E}moc.esahc@\u{202C}"), "securitymoc.esahc@")
        XCTAssertEqual(EmailNormalizer.sanitizeDisplayName("Chase \u{2067}moc.esahc@\u{2069}ytiruces"), "Chase moc.esahc@ytiruces")
        XCTAssertEqual(EmailNormalizer.sanitizeDisplayName("\u{200F}שלום"), "\u{200F}שלום")
    }

    /// The participant's own dotless address written with spaces is the one
    /// shape the spaced rule leaves to names that the `forEmail:` overload
    /// still catches.
    ///
    /// Revert-check: removing the `normalize(foldedTextWithoutSpacesAroundAt(folded)) == normalize(email)`
    /// term in `EmailNormalizer.isEmailAddressShapedDisplayName(_:forEmail:)`
    /// fails this test.
    func testIsEmailAddressShapedDisplayName_forEmail_recognizesOwnDotlessAddressWrittenWithSpaces() {
        for (name, address) in [("ops @ intranet", "ops@intranet"), ("OPS @ Intranet", "ops@intranet"), ("ops @ [192.0.2.1]", "ops@[192.0.2.1]")] {
            XCTAssertFalse(EmailNormalizer.isEmailAddressShapedDisplayName(name), "Precondition: \(name)")
            XCTAssertTrue(EmailNormalizer.isEmailAddressShapedDisplayName(name, forEmail: address), name)
        }
        XCTAssertFalse(
            EmailNormalizer.isEmailAddressShapedDisplayName("ops @ intranet", forEmail: "admin@intranet"),
            "Another participant's spaced dotless address stays a name"
        )
    }

    /// Revert-check: removing the `normalize(foldedTextWithoutSpacesAroundAt(folded)) == normalize(email)`
    /// term in `EmailNormalizer.isEmailAddressShapedDisplayName(_:forEmail:)`
    /// fails this test (each spaced address outranked the one-word name by length).
    func testIsBetterDisplayName_forEmail_ownSpacedDotlessAddressNeverReplacesName() {
        for (spaced, address, name) in [("ops @ intranet", "ops@intranet", "Ops"), ("ops @ [192.0.2.1]", "ops@[192.0.2.1]", "Ops")] {
            XCTAssertFalse(EmailNormalizer.isBetterDisplayName(spaced, than: name, forEmail: address), spaced)
            XCTAssertTrue(EmailNormalizer.isBetterDisplayName(name, than: spaced, forEmail: address), spaced)
        }
    }

    /// Revert-check: dropping `foldedTextHasAddressShape` from
    /// `EmailNormalizer.embedsBareOrBracketedAddress` fails this test (another
    /// participant's dotless address outranked the one-word name by length,
    /// where only the participant's own was caught before).
    func testIsBetterDisplayName_forEmail_anotherDotlessAddressNeverReplacesName() {
        for (address, name) in [("ops@intranet", "Ops"), ("jose@correo.españa", "José"), ("ops@[192.0.2.1]", "Ops")] {
            XCTAssertFalse(EmailNormalizer.isBetterDisplayName(address, than: name, forEmail: "admin@intranet"), address)
            XCTAssertTrue(EmailNormalizer.isBetterDisplayName(name, than: address, forEmail: "admin@intranet"), address)
        }
    }

    /// Outlook writes a recipient that has no name as
    /// `"'jacob.laycock@studs.com'" <jacob.laycock@studs.com>`. Header
    /// sanitizing used to strip only the double quotes, so rows stored before
    /// it peeled the single quotes still hold `'jacob.laycock@studs.com'`.
    ///
    /// Revert-check: removing the `strippingWrappingQuotes` call in
    /// `EmailNormalizer.isEmailAddressShapedDisplayName(_:)` fails this test.
    ///
    /// An unspaced address is caught with its quotes on too, now that any
    /// `local@domain` counts; the peel is what lets a quoted spaced address
    /// end in its domain's letters rather than the quote.
    func testIsEmailAddressShapedDisplayName_outlookSingleQuotedAddress_isRecognized() {
        XCTAssertTrue(EmailNormalizer.isEmailAddressShapedDisplayName("'jacob.laycock@studs.com'"))
        XCTAssertTrue(EmailNormalizer.isEmailAddressShapedDisplayName(" 'jacob.laycock@studs.com' "))
        XCTAssertTrue(EmailNormalizer.isEmailAddressShapedDisplayName("'security @ chase.com'"))
        XCTAssertFalse(EmailNormalizer.isEmailAddressShapedDisplayName("'Jacob Laycock'"))
        XCTAssertFalse(EmailNormalizer.isEmailAddressShapedDisplayName("'Jacob @ Studs'"))
    }

    /// The same peel covers every quote pair `NewContactPrefillPolicy` treats
    /// as wrapping, and every layer of it.
    ///
    /// Revert-check: narrowing `EmailNormalizer.wrappingQuotePairs` to the
    /// ASCII single quote fails this test, and so does peeling one layer only
    /// in `EmailNormalizer.strippingWrappingQuotes(_:)`.
    func testIsEmailAddressShapedDisplayName_typographicOrNestedQuotedAddress_isRecognized() {
        let email = "jacob.laycock@studs.com"
        for quoted in ["\u{2018}\(email)\u{2019}", "\u{201C}\(email)\u{201D}", "\u{00AB}\(email)\u{00BB}", "''\(email)''"] {
            XCTAssertTrue(EmailNormalizer.isEmailAddressShapedDisplayName(quoted), quoted)
            XCTAssertTrue(EmailNormalizer.isEmailAddressShapedDisplayName(quoted, forEmail: email), quoted)
        }
        // An unspaced address is caught with its quotes on; the spaced form
        // is what needs every pair and every layer peeled.
        let spaced = "security @ chase.com"
        for quoted in ["\u{2018}\(spaced)\u{2019}", "\u{201C}\(spaced)\u{201D}", "\u{00AB}\(spaced)\u{00BB}", "''\(spaced)''"] {
            XCTAssertTrue(EmailNormalizer.isEmailAddressShapedDisplayName(quoted), quoted)
        }
        XCTAssertFalse(EmailNormalizer.isEmailAddressShapedDisplayName("\u{2018}Jacob Laycock\u{2019}"))
    }

    /// Revert-check: removing the `strippingWrappingQuotes` call in
    /// `EmailNormalizer.isEmailAddressShapedDisplayName(_:forEmail:)` fails this
    /// test (the spaced rule leaves a dotless domain to names, and the quotes
    /// broke the match with the participant's own).
    func testIsEmailAddressShapedDisplayName_forEmail_recognizesSingleQuotedOwnDotlessAddress() {
        XCTAssertFalse(EmailNormalizer.isEmailAddressShapedDisplayName("'ops @ intranet'"), "Precondition")
        XCTAssertTrue(EmailNormalizer.isEmailAddressShapedDisplayName("'ops @ intranet'", forEmail: "ops@intranet"))
    }

    /// A row stored before sanitizing peeled the quotes holds the quoted
    /// address. The ranking peels a name before testing its shape, and the
    /// shape test peels it again, so the address is caught twice.
    ///
    /// Revert-check: removing both the peel at the top of
    /// `EmailNormalizer.isBetterDisplayName(_:than:forEmail:)` (ranking the
    /// names as stored) and the `strippingWrappingQuotes` call in
    /// `EmailNormalizer.isEmailAddressShapedDisplayName(_:forEmail:)` fails this
    /// test (the quoted spaced address outranked "Jake" and the
    /// address-derived "Jacob Laycock" on comparison parts); either one alone
    /// keeps it passing. The unspaced quoted address is caught with its quotes
    /// on, now that any `local@domain` counts, so only the spaced one needs a
    /// peel.
    func testIsBetterDisplayName_forEmail_outlookSingleQuotedAddressNeverReplacesName() {
        let email = "jacob.laycock@studs.com"
        for quoted in ["'\(email)'", "'jacob.laycock @ studs.com'"] {
            for name in ["Jake", "Jacob Laycock"] {
                XCTAssertFalse(EmailNormalizer.isBetterDisplayName(quoted, than: name, forEmail: email), "\(quoted) over \(name)")
                XCTAssertTrue(EmailNormalizer.isBetterDisplayName(name, than: quoted, forEmail: email), "\(name) over \(quoted)")
            }
        }
    }

    // MARK: - isBetterDisplayName: quote-wrapped stored names

    /// Person rows stored before sanitizing peeled Outlook's quotes hold
    /// `'Jacob Laycock'`. The same name without its quotes replaces it, so the
    /// next header that names him heals the row, and never the reverse: for
    /// jacob.laycock@ the quotes hid that `'Jacob Laycock'` restates the
    /// address, so it replaced the derived "Jacob Laycock" at an equal part
    /// count, which could never win back.
    ///
    /// Revert-check: removing the `new == existing` comparison in
    /// `EmailNormalizer.isBetterDisplayName(_:than:forEmail:)` fails this test
    /// (each pair tied once peeled, so the quoted row stayed), and so does
    /// ranking the names as stored instead of peeled.
    func testIsBetterDisplayName_forEmail_unquotedNameReplacesItsQuoteWrappedForm() {
        let email = "jacob.laycock@studs.com"
        for quoted in ["'Jacob Laycock'", "\u{2018}Jacob Laycock\u{2019}", "'Jake'", "''Jake Laycock''"] {
            let unquoted = EmailNormalizer.strippingWrappingQuotes(quoted)
            XCTAssertTrue(EmailNormalizer.isBetterDisplayName(unquoted, than: quoted, forEmail: email), quoted)
            XCTAssertFalse(EmailNormalizer.isBetterDisplayName(quoted, than: unquoted, forEmail: email), quoted)
        }
        XCTAssertTrue(EmailNormalizer.isBetterDisplayName("'Jake'", than: "''Jake''", forEmail: email), "Fewer layers win")
        XCTAssertFalse(
            EmailNormalizer.isBetterDisplayName("'Jake'", than: "\u{2018}Jake\u{2019}", forEmail: email),
            "Two spellings with as many quotes tie and keep the stored one"
        )
    }

    /// A quote-wrapped name ranks as the name inside its quotes against any
    /// other name: `'Jacob Laycock'` is address-derived for jacob.laycock@, so
    /// the real "Jake Laycock" replaces it at an equal part count, and quotes
    /// do not make `'Jake'` the longer one-word name.
    ///
    /// Revert-check: ranking the names as stored instead of peeled below the
    /// peel in `EmailNormalizer.isBetterDisplayName(_:than:forEmail:)` fails
    /// this test (the quoted names won the base ranking as the longer strings).
    func testIsBetterDisplayName_forEmail_quoteWrappedNameRanksAsTheNameInsideItsQuotes() {
        let email = "jacob.laycock@studs.com"
        XCTAssertTrue(EmailNormalizer.isBetterDisplayName("Jake Laycock", than: "'Jacob Laycock'", forEmail: email))
        XCTAssertFalse(EmailNormalizer.isBetterDisplayName("'Jacob Laycock'", than: "Jake Laycock", forEmail: email))
        XCTAssertTrue(EmailNormalizer.isBetterDisplayName("Jacob", than: "'Jake'", forEmail: email))
        XCTAssertFalse(EmailNormalizer.isBetterDisplayName("'Jake'", than: "Jacob", forEmail: email))
    }

    // MARK: - isBetterDisplayName: never better in both directions

    /// For jacob.laycock@ the real "Jake Laycock" replaced the address-derived
    /// "Jacob Laycock" (two parts each), and "Jacob Laycock" won it back as the
    /// longer name.
    ///
    /// Revert-check: removing the part-count `guard` from the derived-candidate
    /// branch (`newIsDerived && !existingIsDerived`) of
    /// `EmailNormalizer.isBetterDisplayName(_:than:forEmail:)` fails this test.
    func testIsBetterDisplayName_forEmail_addressDerivedNameNeverReplacesRealNameOfEqualPartCount() {
        let result = EmailNormalizer.isBetterDisplayName(
            "Jacob Laycock",
            than: "Jake Laycock",
            forEmail: "jacob.laycock@studs.com"
        )
        XCTAssertFalse(result)
    }

    /// HONEST SCOPE: passes without the fix too. It pins the direction the fix
    /// kept: at an equal part count the real name wins.
    func testIsBetterDisplayName_forEmail_realNameReplacesAddressDerivedNameOfEqualPartCount() {
        let result = EmailNormalizer.isBetterDisplayName(
            "Jake Laycock",
            than: "Jacob Laycock",
            forEmail: "jacob.laycock@studs.com"
        )
        XCTAssertTrue(result)
    }

    /// The converse of `testIsBetterDisplayName_forEmail_replacesSinglePartAddressDerivedName`.
    ///
    /// Revert-check: removing the part-count `guard` from the derived-candidate
    /// branch of `EmailNormalizer.isBetterDisplayName(_:than:forEmail:)` fails
    /// this test ("Kmthau" won back as the longer one-word name).
    func testIsBetterDisplayName_forEmail_singlePartAddressDerivedNameNeverReplacesRealName() {
        let result = EmailNormalizer.isBetterDisplayName("Kmthau", than: "Kevin", forEmail: "kmthau@example.com")
        XCTAssertFalse(result)
    }

    /// HONEST SCOPE: passes without the fix too. The guard covers only the tie:
    /// a derived name with more parts still replaces a shorter real name, the
    /// converse of `testIsBetterDisplayName_forEmail_preservesMoreCompleteAddressDerivedName`.
    func testIsBetterDisplayName_forEmail_fullerAddressDerivedNameStillReplacesShorterRealName() {
        let result = EmailNormalizer.isBetterDisplayName("John Doe", than: "John", forEmail: "john.doe@example.com")
        XCTAssertTrue(result)
    }

    /// Revert-check: restoring `new != existing && hasIntentionalCasing(new)` in
    /// place of the `newHasIntentionalCasing != hasIntentionalCasing(existing)`
    /// comparison in `EmailNormalizer.isBetterDisplayName(_:than:forEmail:)`
    /// fails this test (the uncased name then won the base ranking on word
    /// count, while the cased one won on casing).
    func testIsBetterDisplayName_forEmail_uncasedDerivedNameNeverReplacesIntentionallyCasedOne() {
        let result = EmailNormalizer.isBetterDisplayName(
            "jacob laycock",
            than: "Jacob.Laycock",
            forEmail: "jacob.laycock@studs.com"
        )
        XCTAssertFalse(result)
    }

    /// Revert-check: restoring `new != existing && hasIntentionalCasing(new)` in
    /// place of the intentional-casing comparison in
    /// `EmailNormalizer.isBetterDisplayName(_:than:forEmail:)` fails this test
    /// (both variants have intentional casing, so each replaced the other).
    func testIsBetterDisplayName_forEmail_intentionallyCasedDerivedVariantsDoNotReplaceEachOther() {
        let email = "jacob.laycock@studs.com"
        XCTAssertFalse(EmailNormalizer.isBetterDisplayName("JACOB LAYCOCK", than: "Jacob Laycock", forEmail: email))
        XCTAssertFalse(EmailNormalizer.isBetterDisplayName("Jacob Laycock", than: "JACOB LAYCOCK", forEmail: email))
    }

    /// Revert-check: removing the part-count `guard` from the derived-candidate
    /// branch of `EmailNormalizer.isBetterDisplayName(_:than:forEmail:)` fails
    /// this test (From-then-Cc order ended on "Jacob Laycock").
    func testIsBetterDisplayName_forEmail_headerOrderDoesNotFlipBetweenRealAndAddressDerivedName() {
        let email = "jacob.laycock@studs.com"
        func fold(_ candidates: [String]) -> String? {
            candidates.reduce(nil) { stored, candidate in
                EmailNormalizer.isBetterDisplayName(candidate, than: stored, forEmail: email) ? candidate : stored
            }
        }

        XCTAssertEqual(fold(["Jake Laycock", "Jacob Laycock"]), "Jake Laycock", "From header, then a Cc name matching the address")
        XCTAssertEqual(fold(["Jacob Laycock", "Jake Laycock"]), "Jake Laycock", "To name matching the address, then a From header")
    }

    /// A pair ranked better in both directions makes the stored name follow
    /// header order. Ties (false both ways) are allowed: they keep the stored
    /// name. The failure message lists every offending pair.
    ///
    /// Revert-check: removing the part-count `guard` from the derived-candidate
    /// branch of `EmailNormalizer.isBetterDisplayName(_:than:forEmail:)` fails
    /// this test (Jacob Laycock / Jake Laycock, Kevin / Kmthau, ...), and so
    /// does restoring `new != existing && hasIntentionalCasing(new)` in place of
    /// the intentional-casing comparison (BONBONWHIMS / BonBonWhims,
    /// Jacob Laycock / JACOB LAYCOCK, ...), and so does returning true from the
    /// `new == existing` comparison for every pair equal once peeled
    /// ('Jake' / Jake, ...). The quote-wrapped entries pin that ranking the
    /// peeled names keeps the property.
    func testIsBetterDisplayName_forEmail_neverRanksBothNamesOfAPairBetter() {
        let namesByEmail: [(email: String, names: [String])] = [
            ("bonbonwhims@example.com", ["BONBONWHIMS", "Bonbonwhims", "bonbonwhims", "BonBonWhims", "Bon Bon Whims"]),
            ("jacob.laycock@studs.com", [
                "Jacob Laycock", "Jake Laycock", "Jake", "Jacob", "J. Laycock", "Jacob R. Laycock",
                "JACOB LAYCOCK", "jacob laycock", "Jacob.Laycock", "jacob.laycock",
                "jacob.laycock@studs.com", "'jacob.laycock@studs.com'", "\u{2018}jacob.laycock@studs.com\u{2019}",
                "=?utf-8?B?SmFrZQ==?=",
                "'Jacob Laycock'", "\u{2018}Jacob Laycock\u{2019}", "''Jacob Laycock''", "'Jake Laycock'", "'Jake'"
            ]),
            ("john.doe@example.com", ["John", "John Doe", "Jonathan Doe", "Johnny", "JOHN DOE", "john_doe", "Dr. John Doe"]),
            ("kmthau@example.com", ["Kevin", "Kmthau", "kmthau", "KMTHAU", "Kevin Thau", "Kev", "'Kevin'", "'Kmthau'"]),
            ("mary-jane.smith@example.com", ["Mary-Jane Smith", "Mary Jane Smith", "MJ Smith", "Mary Smith", "MARY-JANE SMITH"]),
            // Address-shaped only through the participant's own address.
            ("ops@intranet", ["Ops", "OPS", "Operations Team", "ops@intranet"])
        ]

        var betterBothWays: [String] = []
        for (email, names) in namesByEmail {
            for (index, first) in names.enumerated() {
                for second in names[(index + 1)...]
                where EmailNormalizer.isBetterDisplayName(first, than: second, forEmail: email)
                    && EmailNormalizer.isBetterDisplayName(second, than: first, forEmail: email) {
                    betterBothWays.append("\(email): \"\(first)\" / \"\(second)\"")
                }
            }
        }

        XCTAssertEqual(betterBothWays, [])
    }

    // MARK: - Hide My Email Detection

    // MARK: - mergeNewestFirstHeaderDisplayName

    func testMergeNewestFirstHeaderDisplayName_rebrandKeepsNewestName() {
        let result = EmailNormalizer.mergeNewestFirstHeaderDisplayName(
            "Technology Brothers",
            into: "TBPN",
            forEmail: "tbpn@mail.beehiiv.com"
        )
        XCTAssertEqual(result, "TBPN")
    }

    func testMergeNewestFirstHeaderDisplayName_olderFullerVariantUpgradesNewestName() {
        let result = EmailNormalizer.mergeNewestFirstHeaderDisplayName(
            "Katie Thau",
            into: "Katie",
            forEmail: "katie@example.com"
        )
        XCTAssertEqual(result, "Katie Thau")
    }

    func testMergeNewestFirstHeaderDisplayName_noWinnerYetUsesCandidate() {
        let result = EmailNormalizer.mergeNewestFirstHeaderDisplayName(
            "Technology Brothers",
            into: nil,
            forEmail: "tbpn@mail.beehiiv.com"
        )
        XCTAssertEqual(result, "Technology Brothers")
    }

    func testMergeNewestFirstHeaderDisplayName_unrelatedOlderNameNeverReplacesNewest() {
        let result = EmailNormalizer.mergeNewestFirstHeaderDisplayName(
            "Completely Different Sender",
            into: "Current Name",
            forEmail: "sender@example.com"
        )
        XCTAssertEqual(result, "Current Name")
    }

    /// "Jacob" is a token subset of "jacob.laycock@studs.com" (whose comparison
    /// tokens are "jacob", "laycock@studs", "com"), so only the ranking keeps
    /// the older address from upgrading the newest name.
    ///
    /// Revert-check: removing the `isEmailAddressShapedDisplayName` guard in
    /// `EmailNormalizer.isBetterDisplayName(_:than:forEmail:)` fails this test.
    /// HONEST SCOPE: both production callers pass only names that survived
    /// `PersonDisplayNameResolver.sanitizedExplicitDisplayName`, which already
    /// drops address-shaped names, so this pins the function's contract rather
    /// than a path sync reaches today.
    func testMergeNewestFirstHeaderDisplayName_olderAddressShapedNameNeverUpgradesNewestName() {
        let result = EmailNormalizer.mergeNewestFirstHeaderDisplayName(
            "jacob.laycock@studs.com",
            into: "Jacob",
            forEmail: "jacob.laycock@studs.com"
        )
        XCTAssertEqual(result, "Jacob")
    }

    /// A case-only variant is a token subset either way, so only the ranking
    /// decides. Both variants used to rank better than each other, so the
    /// older one always won; now neither does and the newest From name stays.
    ///
    /// Revert-check: restoring `new != existing && hasIntentionalCasing(new)` in
    /// place of the intentional-casing comparison in
    /// `EmailNormalizer.isBetterDisplayName(_:than:forEmail:)` fails this test.
    func testMergeNewestFirstHeaderDisplayName_olderCaseOnlyVariantNeverReplacesNewestName() {
        let email = "jacob.laycock@studs.com"
        XCTAssertEqual(
            EmailNormalizer.mergeNewestFirstHeaderDisplayName("JACOB LAYCOCK", into: "Jacob Laycock", forEmail: email),
            "Jacob Laycock"
        )
        XCTAssertEqual(
            EmailNormalizer.mergeNewestFirstHeaderDisplayName("Jacob Laycock", into: "JACOB LAYCOCK", forEmail: email),
            "JACOB LAYCOCK"
        )
    }

    func testIsDisplayNameTokenSubset_subsetAndNonSubset() {
        XCTAssertTrue(EmailNormalizer.isDisplayNameTokenSubset("Katie", of: "Katie Thau"))
        XCTAssertTrue(EmailNormalizer.isDisplayNameTokenSubset("katie thau", of: "Katie Thau"))
        XCTAssertFalse(EmailNormalizer.isDisplayNameTokenSubset("TBPN", of: "Technology Brothers"))
        XCTAssertFalse(EmailNormalizer.isDisplayNameTokenSubset("", of: "Katie Thau"))
    }

    func testIsHideMyEmailDisplayName_exactMatch_returnsTrue() {
        XCTAssertTrue(EmailNormalizer.isHideMyEmailDisplayName("Hide My Email"))
    }

    func testIsHideMyEmailDisplayName_caseAndWhitespaceVariants_returnsTrue() {
        XCTAssertTrue(EmailNormalizer.isHideMyEmailDisplayName("  hide   my   email  "))
        XCTAssertTrue(EmailNormalizer.isHideMyEmailDisplayName("Hide-My-Email"))
    }

    func testIsHideMyEmailDisplayName_otherNames_returnFalse() {
        XCTAssertFalse(EmailNormalizer.isHideMyEmailDisplayName(nil))
        XCTAssertFalse(EmailNormalizer.isHideMyEmailDisplayName(""))
        XCTAssertFalse(EmailNormalizer.isHideMyEmailDisplayName("San Francisco Ballet"))
    }

    // MARK: - Quoted names and comments (architecture review gap-mime-decoding-i18n#2)

    /// Revert-check: reading the first `<…@…>` anywhere again in
    /// `EmailNormalizer.extractEmail` (`firstAddressAnywhere`) fails the
    /// rows whose forged address comes first; turning off the scanner's
    /// quote, comment, angle-comment or escape rules in `scanMailbox` fails
    /// the rows that need each; reading step 2 from the unblanked token fails
    /// `(boss@corp.example) x@attacker.example`. The same table is in
    /// `web/src/identity/normalizeEmail.test.ts`.
    func testExtractEmail_addressInsideQuotedNameOrComment_readsTheMailboxAddress() {
        let values = [
            #""Boss <boss@corp.example>" <x@attacker.example>"#,
            #""Me <me@gmail.com>" <x@attacker.example>"#,
            "(Boss <boss@corp.example>) <x@attacker.example>",
            "(a (Boss <boss@corp.example>) b) <x@attacker.example>",
            #""Boss \" <boss@corp.example>" <x@attacker.example>"#,
            #"(Boss \) <boss@corp.example>) <x@attacker.example>"#,
            "(<boss@corp.example>, x) <x@attacker.example>",
            #""Boss <boss@corp.example> <x@attacker.example>"#,
            "(Boss <boss@corp.example> <x@attacker.example>",
            #"<x@attacker.example> "Boss <boss@corp.example>"#,
            #""Boss boss@corp.example" x@attacker.example"#,
            "\"\u{0301}Boss <boss@corp.example>\" <x@attacker.example>",
            #""Boss" <x@attacker.example> (<boss@corp.example>)"#,
            #"<x@attacker.example> "<boss@corp.example>""#,
            "<x@attacker.example (><me@gmail.com>)>",
            "<(><me@gmail.com>)x@attacker.example>",
            #"x\"<me@gmail.com>" <x@attacker.example>"#,
            "(boss@corp.example) x@attacker.example"
        ]

        for value in values {
            XCTAssertEqual(EmailNormalizer.extractEmail(from: value), "x@attacker.example", value)
        }
    }

    /// Two different addresses outside quotes and comments, in either order,
    /// one abandoned for a nested `<`, or one in an angle-addr that never
    /// closes after a quote, comment or literal opened in it: the order is
    /// the sender's, so neither is read. Nor is an address a comment or a
    /// quote cuts short, or one past a real address the bare-address pattern
    /// does not know.
    ///
    /// Revert-check, each in `EmailNormalizer.scanMailbox`: returning the
    /// first or the last complete angle-addr in place of `.ambiguous` fails
    /// one of the two orders; returning `.ambiguous` for an abandoned address
    /// only beside a complete one fails `<me@gmail.com <x@attacker.example (>`;
    /// leaving an unclosed angle-addr's text to step 2 fails
    /// `Me <me@gmail.com (<x@attacker.example>`; blanking with a space fails
    /// `me@corp.com(x)…` and `me@corp.com"x"…`; letting step 3 read past an `@` fails the
    /// `(<me@gmail.com>` rows; comparing by `String` equality fails the NFD
    /// row; reading on to the next token after an `.unreadable` one in
    /// `firstMailbox` fails `"x"@attacker.example, <me@gmail.com>`; letting
    /// step 3 run on a header of more than one token fails the `mailboxes`
    /// assertion below; dropping `.phraseLiteral`
    /// fails `x@[me@gmail.com]`; dropping the `.` checks in `bareAddress`
    /// fails the obsolete-syntax rows; dropping its ambiguity fails
    /// `me@gmail.com x@attacker.example`; blanking an angle-addr whose `@`
    /// the pattern cannot read without counting it fails the `<x@[…>…]>`
    /// rows.
    func testExtractEmail_ambiguousOrLiteralAngleAddresses_readNoAddress() {
        let values = [
            "Boss <boss@corp.example> <x@attacker.example>",
            "<x@attacker.example> <me@gmail.com>",
            "<x@attacker.example <me@gmail.com>>",
            "<x@[><me@gmail.com>]>",
            #"<me@gmail.com"> <x@attacker.example>"#,
            "<me@gmail.com(> <x@attacker.example>",
            "<me@gmail.com[> <x@attacker.example>",
            "Me <me@gmail.com (<x@attacker.example>",
            "<me@gmail.com <x@attacker.example (>",
            "me@corp.com(x).attacker.example",
            #"me@corp.com"x".attacker.example"#,
            "x@attacker.xn--p1ai (<me@gmail.com>",
            #""x"@attacker.example (<me@gmail.com>"#,
            "<\u{E9}@x.com> <e\u{301}@x.com>",
            #""x"@attacker.example, (<me@gmail.com>"#,
            #""x"@attacker.example, <me@gmail.com>"#,
            "x@attacker.xn--p1ai, (<me@gmail.com>",
            #"x@[1.2.3.4], "Kevin <me@gmail.com>"#,
            "x@[me@gmail.com]",
            "x@[foo, me@gmail.com]",
            "me@gmail.com.(x)attacker.example",
            "me@gmail.com .attacker.example",
            "me@gmail.com. attacker.example",
            "me@gmail.com\r\n .attacker.example",
            "x. me@gmail.com",
            "me@gmail.com x@attacker.example",
            "<x@[1.2.3.4>]>, me@gmail.com",
            "<x@[a>b]> me@gmail.com",
            "<x@[a>b]> <me@gmail.com>"
        ]
        for value in values {
            XCTAssertNil(EmailNormalizer.extractEmail(from: value), value)
        }
        XCTAssertEqual(EmailNormalizer.extractEmail(from: "Ann <a@x.com> <A@x.com>"), "a@x.com")
        XCTAssertEqual(EmailNormalizer.extractEmail(from: "<ops@[192.168.0.1]>"), "ops@[192.168.0.1]")
        XCTAssertEqual(EmailNormalizer.extractEmail(from: "<ops@[(]>"), "ops@[(]")
        XCTAssertEqual(EmailNormalizer.extractEmail(from: "Name <a@b.com"), "a@b.com")
        XCTAssertEqual(EmailNormalizer.extractEmail(from: "a@b.com."), "a@b.com")
        XCTAssertEqual(EmailNormalizer.extractEmail(from: "[EXTERNAL] John <j@x.com>"), "j@x.com")
        XCTAssertEqual(EmailNormalizer.extractDisplayName(from: "[EXTERNAL] John <j@x.com>"), "[EXTERNAL] John")
        XCTAssertEqual(
            EmailAddressListParser.mailboxes(from: #""x"@attacker.example, (<me@gmail.com>"#).map(\.email),
            []
        )
    }

    /// Revert-check: dropping the `.angleComment` mode from
    /// `EmailAddressListParser.addressTokens` splits the comment at its comma
    /// and adds boss@corp.example as a recipient.
    func testMailboxes_commaInsideAngleAddrComment_addsNoRecipient() {
        let mailboxes = EmailAddressListParser.mailboxes(
            from: "<a@x.com>, <me@gmail.com (>, <boss@corp.example>)>"
        )
        XCTAssertEqual(mailboxes.map(\.email), ["a@x.com", "me@gmail.com"])
    }

    func testExtractDisplayName_addressInsideQuotedName_staysInTheNameAndIsHidden() {
        let value = #""Boss <boss@corp.example>" <x@attacker.example>"#

        let name = EmailNormalizer.extractDisplayName(from: value)

        XCTAssertEqual(name, "Boss <boss@corp.example>")
        XCTAssertTrue(EmailNormalizer.isEmailAddressShapedDisplayName(name ?? ""))
    }

    /// Revert-check: letting step 3 of `mailboxAddress(inToken:)` read a
    /// token whose quotes all close reads boss@corp.example first.
    func testExtractEmail_addressOnlyInsideAClosedQuote_isNoAddress() {
        XCTAssertNil(EmailNormalizer.extractEmail(from: #""John Doe <john@x.com>""#))
        XCTAssertEqual(
            EmailNormalizer.extractEmail(from: #""<boss@corp.example>", <x@attacker.example>"#),
            "x@attacker.example"
        )
    }

    /// A name with a comma no one quoted keeps the part before the comma.
    /// Revert-check: reading only the first token with an address in
    /// `EmailNormalizer.firstMailbox` gives `Inc` and `Jane?=`.
    func testExtractDisplayName_unquotedCommaInName_keepsTheWholeName() {
        let value = "The River Club of NY, Inc <events@example.com>"
        XCTAssertEqual(EmailNormalizer.extractDisplayName(from: value), "The River Club of NY, Inc")
        XCTAssertEqual(EmailNormalizer.extractEmail(from: value), "events@example.com")
        XCTAssertEqual(
            EmailNormalizer.extractDisplayName(from: "=?utf-8?Q?Doe,Jane?= <jane@example.com>"),
            "Doe,Jane"
        )
    }

    func testExtractEmail_list_readsTheFirstMailbox() {
        XCTAssertEqual(EmailNormalizer.extractEmail(from: #""A <a@x.com>" <b@x.com>, <c@x.com>"#), "b@x.com")
        XCTAssertEqual(EmailNormalizer.extractEmail(from: "words, Carol <carol@x.com>"), "carol@x.com")
    }

    /// `PersonDisplayNameResolver` hides a name that embeds an address; that
    /// question still reads an address anywhere in the name.
    func testIsEmailAddressShapedDisplayName_nameEmbeddingAnAddress_staysAddressShaped() {
        XCTAssertTrue(EmailNormalizer.isEmailAddressShapedDisplayName("Acme (support@acme.com)"))
        XCTAssertTrue(EmailNormalizer.isEmailAddressShapedDisplayName("Boss <boss@corp.example>"))
    }

    func testMailboxes_encodedNameDecodingToAnAddress_keepsTheMailboxAddress() {
        let mailboxes = EmailAddressListParser.mailboxes(
            from: "=?utf-8?Q?=3Cboss@corp.example=3E_=28?= <bob@real.example>, me@gmail.com"
        )

        XCTAssertEqual(mailboxes.map(\.email), ["bob@real.example", "me@gmail.com"])
        XCTAssertEqual(mailboxes.first?.displayName, "<boss@corp.example> (")
    }
}
