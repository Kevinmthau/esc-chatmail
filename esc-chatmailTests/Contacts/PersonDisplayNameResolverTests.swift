import XCTest
@testable import esc_chatmail

final class PersonDisplayNameResolverTests: XCTestCase {
    /// A name shaped like an address is shown and spoken as the sender's name
    /// unless the shape test catches it. These four got past the bare-address
    /// pattern (architecture review 2026-11, found in the accessibility review):
    /// a dotless domain, a Cyrillic letter in the last label, the full-width ＠
    /// and spaces around the @. The sender's real address is what shows instead.
    /// A spaced @ before one word stays a name, by choice.
    ///
    /// Revert-check: dropping `foldedTextHasAddressShape` from
    /// `EmailNormalizer.embedsBareOrBracketedAddress` fails this test.
    func testSanitizedDisplayNames_namesShapedLikeAddresses_returnNil() {
        let email = "attacker@example.net"
        for name in ["ceo@intranet", "security@chase.c\u{043E}m", "security\u{FF20}chase.com", "security @ chase.com"] {
            XCTAssertNil(PersonDisplayNameResolver.sanitizedExplicitDisplayName(name, forEmail: email), name)
            XCTAssertNil(PersonDisplayNameResolver.sanitizedRealDisplayName(name, forEmail: email), name)
        }
        XCTAssertEqual(PersonDisplayNameResolver.sanitizedExplicitDisplayName("Ann @ Acme", forEmail: email), "Ann @ Acme")
    }

    /// A name stored before sanitizing stripped the bidi controls is shown without them, in
    /// the order it is written (review P1-2).
    ///
    /// Revert-check: dropping `strippingBidiControls` from
    /// `PersonDisplayNameResolver.normalizedCandidate(_:)` fails this test.
    func testSanitizedDisplayNames_storedNameWithBidiControls_isShownWithoutThem() {
        let email = "jake@studs.com"
        let stored = "\u{202B}Jake Laycock\u{202C}"
        XCTAssertEqual(PersonDisplayNameResolver.sanitizedExplicitDisplayName(stored, forEmail: email), "Jake Laycock")
    }

    /// Outlook's `"'addr'" <addr>` leaves the address wrapped in single quotes,
    /// which the resolver used to show as the person's name.
    ///
    /// HONEST SCOPE: the resolver peels the quotes itself
    /// (`PersonDisplayNameResolver.normalizedCandidate(_:)`) before it asks
    /// the shape test, and any unspaced `local@domain` is caught with its
    /// quotes on, so removing the `strippingWrappingQuotes` call in
    /// `EmailNormalizer.isEmailAddressShapedDisplayName(_:)` keeps this
    /// passing. `EmailNormalizerTests` pins that call.
    func testSanitizedDisplayNames_outlookSingleQuotedAddress_returnNil() {
        let email = "jacob.laycock@studs.com"
        XCTAssertNil(PersonDisplayNameResolver.sanitizedExplicitDisplayName("'\(email)'", forEmail: email))
        XCTAssertNil(PersonDisplayNameResolver.sanitizedRealDisplayName("'\(email)'", forEmail: email))
    }

    /// `Person.displayName` and `Message.senderName` rows stored before header
    /// sanitizing peeled Outlook's quotes hold `'Jake Laycock'`, which titles,
    /// the Participants sheet and bubble sender names showed with its quotes.
    ///
    /// Revert-check: removing the `strippingWrappingQuotes` call in
    /// `PersonDisplayNameResolver.normalizedCandidate(_:)` fails this test.
    func testSanitizedDisplayNames_storedOutlookQuoteWrappedName_peelQuotes() {
        let email = "jake@studs.com"
        for stored in ["'Jake Laycock'", "\u{2018}Jake Laycock\u{2019}", "\u{201C}Jake Laycock\u{201D}", "\"'Jake  Laycock'\""] {
            XCTAssertEqual(PersonDisplayNameResolver.sanitizedExplicitDisplayName(stored, forEmail: email), "Jake Laycock", stored)
            XCTAssertEqual(PersonDisplayNameResolver.sanitizedRealDisplayName(stored, forEmail: email), "Jake Laycock", stored)
        }
        XCTAssertNil(PersonDisplayNameResolver.sanitizedExplicitDisplayName("''", forEmail: email), "Only quotes is no name")
    }

    /// The quotes hid that `'Jacob Laycock'` restates jacob.laycock@'s address,
    /// so the resolver showed it where it rejects the plain "Jacob Laycock" as
    /// possibly synthesized from the local part. It now reads the same as the
    /// unquoted name: an explicit header name, never a real stored name.
    ///
    /// Revert-check: removing the `strippingWrappingQuotes` call in
    /// `PersonDisplayNameResolver.normalizedCandidate(_:)` fails this test.
    func testSanitizedRealDisplayName_storedQuoteWrappedAddressDerivedName_isRejectedLikeItsUnquotedForm() {
        let email = "jacob.laycock@studs.com"
        XCTAssertNil(PersonDisplayNameResolver.sanitizedRealDisplayName("Jacob Laycock", forEmail: email), "Precondition")
        XCTAssertNil(PersonDisplayNameResolver.sanitizedRealDisplayName("'Jacob Laycock'", forEmail: email))
        XCTAssertEqual(
            PersonDisplayNameResolver.sanitizedExplicitDisplayName("'Jacob Laycock'", forEmail: email),
            "Jacob Laycock"
        )
    }

    /// A stored quoted name and the same name from a newer header are one
    /// name in a title, not two.
    ///
    /// Revert-check: removing the `strippingWrappingQuotes` call in
    /// `PersonDisplayNameResolver.normalizedCandidate(_:)` fails this test.
    func testConversationDisplayName_quotedAndUnquotedSpellingsOfOneName_countOnce() {
        let emails = ["jake@studs.com", "alice@example.com"]
        let expected = PersonDisplayNameResolver.conversationDisplayName(
            realNames: ["Jake Laycock", "Alice Smith"],
            totalParticipantCount: 2,
            fallback: nil,
            participantEmails: emails
        )

        let title = PersonDisplayNameResolver.conversationDisplayName(
            realNames: ["'Jake Laycock'", "Jake Laycock", "Alice Smith"],
            totalParticipantCount: 2,
            fallback: nil,
            participantEmails: emails
        )

        XCTAssertEqual(title, expected)
        XCTAssertFalse(title.contains("'"), title)
    }

    func testSanitizedExplicitDisplayName_preservesAllLetterBrandMatchingDomain() {
        let result = PersonDisplayNameResolver.sanitizedExplicitDisplayName(
            "github",
            forEmail: "github@github.com"
        )

        XCTAssertEqual(result, "github")
    }

    func testSanitizedExplicitDisplayName_preservesBrandMatchingOrganizationLabel() {
        let result = PersonDisplayNameResolver.sanitizedExplicitDisplayName(
            "github",
            forEmail: "github@updates.github.com"
        )

        XCTAssertEqual(result, "github")
    }

    func testSanitizedExplicitDisplayName_preservesBrandMatchingOrganizationLabelUnderMultiLabelPublicSuffix() {
        let emails = [
            "github@updates.github.co.uk",
            "github@updates.github.com.au",
            "github@updates.github.co.nz",
            "github@updates.github.co.jp",
            "github@updates.github.com.br",
            "github@updates.github.com.in",
            "github@updates.github.co.za"
        ]

        for email in emails {
            XCTAssertEqual(
                PersonDisplayNameResolver.sanitizedExplicitDisplayName(
                    "github",
                    forEmail: email
                ),
                "github",
                email
            )
        }
    }

    func testSanitizedExplicitDisplayName_omitsPlainRawLocalPartWithoutBrandSignal() {
        XCTAssertNil(PersonDisplayNameResolver.sanitizedExplicitDisplayName(
            "john",
            forEmail: "john@example.com"
        ))
        XCTAssertNil(PersonDisplayNameResolver.sanitizedExplicitDisplayName(
            "noreply",
            forEmail: "noreply@example.com"
        ))
    }

    func testSanitizedExplicitDisplayName_omitsRoleLocalPartMirroredBySubdomain() {
        XCTAssertNil(PersonDisplayNameResolver.sanitizedExplicitDisplayName(
            "noreply",
            forEmail: "noreply@noreply.example.com"
        ))
        XCTAssertNil(PersonDisplayNameResolver.sanitizedExplicitDisplayName(
            "support",
            forEmail: "support@support.company.com"
        ))
    }

    func testSanitizedExplicitDisplayName_omitsRoleLocalPartMirroredBySubdomainUnderMultiLabelPublicSuffix() {
        XCTAssertNil(PersonDisplayNameResolver.sanitizedExplicitDisplayName(
            "noreply",
            forEmail: "noreply@noreply.example.co.uk"
        ))
        XCTAssertNil(PersonDisplayNameResolver.sanitizedExplicitDisplayName(
            "support",
            forEmail: "support@support.company.com.au"
        ))
    }

    func testSanitizedExplicitDisplayName_omitsMirroredLocalPartWhenSecondLevelLabelIsRegistrable() {
        XCTAssertNil(PersonDisplayNameResolver.sanitizedExplicitDisplayName(
            "brand",
            forEmail: "brand@updates.brand.com.ch"
        ))
        XCTAssertNil(PersonDisplayNameResolver.sanitizedExplicitDisplayName(
            "brand",
            forEmail: "brand@updates.brand.com.se"
        ))
    }

    func testSenderDisplayName_usesExplicitAllLetterBrandMatchingEmailLocalPart() {
        let result = PersonDisplayNameResolver.senderDisplayName(
            email: "github@github.com",
            contactDisplayName: nil,
            headerDisplayName: "github",
            storedDisplayName: nil
        )

        XCTAssertEqual(result, "github")
    }

    func testParticipantDisplayName_marksExplicitAllLetterBrandAsReal() {
        let result = PersonDisplayNameResolver.participantDisplayName(
            email: "github@github.com",
            contactDisplayName: nil,
            headerDisplayName: "github",
            storedDisplayName: nil
        )

        XCTAssertEqual(result.name, "github")
        XCTAssertTrue(result.isReal)
    }

    func testFallbackConversationName_emptyArrayReturnsUnknownContact() {
        XCTAssertEqual(
            PersonDisplayNameResolver.fallbackConversationName(participantEmails: []),
            "Unknown Contact"
        )
    }

    func testFallbackConversationName_whitespaceOnlyReturnsUnknownContact() {
        XCTAssertEqual(
            PersonDisplayNameResolver.fallbackConversationName(participantEmails: ["", "   ", "\n"]),
            "Unknown Contact"
        )
    }

    func testFallbackConversationName_singleEmailReturnsEmailVerbatim() {
        XCTAssertEqual(
            PersonDisplayNameResolver.fallbackConversationName(participantEmails: ["alice@example.com"]),
            "alice@example.com"
        )
    }

    func testFallbackConversationName_dedupesMixedCaseDuplicatesPreservingFirstSeen() {
        let result = PersonDisplayNameResolver.fallbackConversationName(
            participantEmails: ["Bob@Example.com", "bob@example.com", "BOB@example.com"]
        )

        XCTAssertEqual(result, "Bob@Example.com")
    }

    func testFallbackConversationName_sortsCaseInsensitively() {
        let result = PersonDisplayNameResolver.fallbackConversationName(
            participantEmails: ["Bob@example.com", "alice@example.com"]
        )

        XCTAssertEqual(result, "alice@example.com, Bob@example.com")
    }

    /// The joined addresses follow participant display order (normalized
    /// address), the order of the avatar stack beside the title.
    ///
    /// Revert-check: the sort by normalized key in
    /// `PersonDisplayNameResolver.fallbackConversationName(participantEmails:)`.
    /// Sorted by a locale-aware compare of the addresses as written,
    /// `a.z@gmail.com` comes first.
    func testFallbackConversationName_addressesDifferingInNormalizedOrder_followsNormalizedAddress() {
        let expected = "ab@gmail.com, a.z@gmail.com, Bob@Example.com"

        XCTAssertEqual(
            PersonDisplayNameResolver.fallbackConversationName(
                participantEmails: ["a.z@gmail.com", "Bob@Example.com", "ab@gmail.com"]
            ),
            expected
        )
        XCTAssertEqual(
            PersonDisplayNameResolver.fallbackConversationName(
                participantEmails: ["Bob@Example.com", "ab@gmail.com", "a.z@gmail.com"]
            ),
            expected
        )
    }

    func testFallbackConversationName_capsAtThreeWithOverflowIndicator() {
        let result = PersonDisplayNameResolver.fallbackConversationName(
            participantEmails: [
                "e@example.com",
                "d@example.com",
                "c@example.com",
                "b@example.com",
                "a@example.com"
            ]
        )

        XCTAssertEqual(result, "a@example.com, b@example.com, c@example.com +2")
    }

    func testFallbackConversationName_collapsesGmailDotAliasesAsDuplicates() {
        let result = PersonDisplayNameResolver.fallbackConversationName(
            participantEmails: ["john.doe@gmail.com", "johndoe@gmail.com"]
        )

        XCTAssertEqual(result, "john.doe@gmail.com")
    }

    func testConversationDisplayName_ignoresCountedUnknownContactsFallback() {
        let result = PersonDisplayNameResolver.conversationDisplayName(
            realNames: [],
            totalParticipantCount: 2,
            fallback: "2 Unknown Contacts",
            participantEmails: ["bob@example.com", "alice@example.com"]
        )

        XCTAssertEqual(result, "alice@example.com, bob@example.com")
    }

    func testSanitizedConversationDisplayNameHint_rejectsSingularCountedUnknownContactFallback() {
        let result = PersonDisplayNameResolver.sanitizedConversationDisplayNameHint(
            "1 Unknown Contact",
            participantEmails: ["alice@example.com"]
        )

        XCTAssertNil(result)
    }

    // MARK: - Group-title heuristic narrowing

    func testSanitizedConversationDisplayNameHint_trustsOverflowSuffixedGroupTitles() {
        // "Daisy +4" only comes from the real-names formatters; rejecting it
        // because daisy@… shares the first name forces raw addresses onto the row.
        let result = PersonDisplayNameResolver.sanitizedConversationDisplayNameHint(
            "Daisy +4",
            participantEmails: [
                "ally@cv-partners.com",
                "victoria@cv-partners.com",
                "daisy@cv-partners.com",
                "steven@cv-partners.com"
            ]
        )

        XCTAssertEqual(result, "Daisy +4")
    }

    func testSanitizedConversationDisplayNameHint_keepsFullNamesThatShareFirstNamesWithLocalParts() {
        let result = PersonDisplayNameResolver.sanitizedConversationDisplayNameHint(
            "Ally Cheung, Daisy Wong",
            participantEmails: ["ally@cv-partners.com", "daisy@cv-partners.com"]
        )

        XCTAssertEqual(result, "Ally Cheung, Daisy Wong")
    }

    func testSanitizedConversationDisplayNameHint_rejectsTitlesBuiltEntirelyFromLocalParts() {
        let result = PersonDisplayNameResolver.sanitizedConversationDisplayNameHint(
            "Ally & Daisy",
            participantEmails: ["ally@cv-partners.com", "daisy@cv-partners.com"]
        )

        XCTAssertNil(result)
    }

    func testSanitizedConversationDisplayNameHint_keepsMixedRealAndDerivedSegments() {
        // One real full name among derived segments is name evidence; only
        // all-derived titles get rejected.
        let result = PersonDisplayNameResolver.sanitizedConversationDisplayNameHint(
            "Ally, Daisy Wong",
            participantEmails: ["ally@cv-partners.com", "daisy@cv-partners.com"]
        )

        XCTAssertEqual(result, "Ally, Daisy Wong")
    }

    // MARK: - Display fallback preference

    func testDisplayFallbackConversationName_prefersHeuristicRejectedHintOverRawAddresses() {
        // "Ally & Daisy" fails the strict group heuristic (indistinguishable
        // from local-part joins) but still reads better than joined addresses.
        let result = PersonDisplayNameResolver.displayFallbackConversationName(
            hint: "Ally & Daisy",
            participantEmails: ["ally@cv-partners.com", "daisy@cv-partners.com"]
        )

        XCTAssertEqual(result, "Ally & Daisy")
    }

    func testDisplayFallbackConversationName_fallsBackToAddressesForAddressDerivedHint() {
        let result = PersonDisplayNameResolver.displayFallbackConversationName(
            hint: "ally",
            participantEmails: ["ally@cv-partners.com", "daisy@cv-partners.com"]
        )

        XCTAssertEqual(result, "ally@cv-partners.com, daisy@cv-partners.com")
    }

    func testDisplayFallbackConversationName_fallsBackToAddressesForPlaceholderHint() {
        let result = PersonDisplayNameResolver.displayFallbackConversationName(
            hint: "2 Unknown Contacts",
            participantEmails: ["bob@example.com", "alice@example.com"]
        )

        XCTAssertEqual(result, "alice@example.com, bob@example.com")
    }

    func testConversationDisplayName_keepsCleanStoredTitleWhenNoRealNamesResolve() {
        // Writer path: a stored title whose only sin is the group-coincidence
        // heuristic must not be downgraded to joined addresses.
        let result = PersonDisplayNameResolver.conversationDisplayName(
            realNames: [],
            totalParticipantCount: 2,
            fallback: "Ally & Daisy",
            participantEmails: ["ally@cv-partners.com", "daisy@cv-partners.com"]
        )

        XCTAssertEqual(result, "Ally & Daisy")
    }

    // MARK: - Address-derived forms (gap-message-shape-extremes#2)

    /// Asked of a whole participant set through its forms, a name is address-derived exactly
    /// where asking each address apart says so: the row's fallback title and the hint checks
    /// normalize the name once now, and must answer as the per-address loops did. The corpus
    /// has a name that only an address's local part makes (`ßtraße`) and one that only its
    /// formatted name makes (`Sstraße`, from `formatAsDisplayName`'s capitalized `ß`).
    ///
    /// Revert-check: either `forms.insert` in
    /// `EmailNormalizer.addressDerivedDisplayNameForms(of:)` (the local part's or the
    /// formatted name's).
    func testAddressDerivedForms_answerAsAskingEachAddressApart() {
        let emailSets: [[String]] = [
            [],
            ["jacob.laycock@example.com"],
            ["jacob.laycock@example.com", "daisy_wong@corp.example", "ops@intranet"],
            ["  Mixed.Case+tag@Gmail.com ", "first-last@x.example", "noatsign"],
            ["ßtraße@example.de", "\"quoted\"@example.com"]
        ]
        let candidates: [String?] = [
            nil, "", "   ", "Jacob Laycock", "jacob.laycock", "JACOB_LAYCOCK", "Jacob",
            "Daisy Wong", "daisy_wong", "ops", "Ops", "\"ops\"", "ops@intranet",
            "Mixed Case+tag", "mixed.case+tag", "First Last", "first-last", "noatsign",
            "ßtraße", "Sstraße", "Quoted", "quoted", "Someone Else", "Ally & Daisy"
        ]

        for emails in emailSets {
            let forms = EmailNormalizer.addressDerivedDisplayNameForms(of: emails)
            for candidate in candidates {
                XCTAssertEqual(
                    EmailNormalizer.isAddressDerivedDisplayName(candidate, amongForms: forms),
                    emails.contains { EmailNormalizer.isAddressDerivedDisplayName(candidate, forEmail: $0) },
                    "\(String(describing: candidate)) among \(emails)"
                )
            }
        }
        // The corpus reaches both forms on their own.
        XCTAssertTrue(EmailNormalizer.isAddressDerivedDisplayName("ßtraße", forEmail: "ßtraße@example.de"))
        XCTAssertTrue(EmailNormalizer.isAddressDerivedDisplayName("Sstraße", forEmail: "ßtraße@example.de"))
        XCTAssertNotEqual(
            EmailNormalizer.formatAsDisplayName(email: "ßtraße@example.de").lowercased(),
            "ßtraße"
        )
    }
}
