import Foundation

enum PersonDisplayNameResolver {
    private static let unknownSenderName = "Unknown Sender"
    private static let unknownContactName = "Unknown Contact"

    // Compiled once, with no options: every per-call site passed only
    // `.regularExpression`, so these stay case-sensitive. They run per
    // conversation row body on the main thread.
    private static let unknownContactsCountRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: #"^\d+\s+unknown contacts?$"#)
    }()

    private static let overflowCountSuffixRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: #"\s*\+\d+\s*$"#)
    }()

    private static func matches(_ regex: NSRegularExpression?, _ text: String) -> Bool {
        guard let regex else { return false }
        let range = NSRange(location: 0, length: text.utf16.count)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }

    static func isRealDisplayName(_ displayName: String?, forEmail email: String) -> Bool {
        sanitizedRealDisplayName(displayName, forEmail: email) != nil
    }

    static func sanitizedRealDisplayName(_ displayName: String?, forEmail email: String) -> String? {
        guard let candidate = normalizedCandidate(displayName) else { return nil }
        guard !EmailNormalizer.isAddressDerivedDisplayName(candidate, forEmail: email) else {
            return nil
        }
        return candidate
    }

    static func sanitizedExplicitDisplayName(_ displayName: String?, forEmail email: String) -> String? {
        guard let candidate = normalizedCandidate(displayName) else { return nil }
        guard !isRawEmailLocalPart(candidate, forEmail: email) else { return nil }
        return candidate
    }

    static func fallbackSenderName() -> String {
        unknownSenderName
    }

    static func fallbackConversationName() -> String {
        unknownContactName
    }

    /// The addresses joined, in participant display order: ascending by
    /// normalized address, compared with `String`'s own `<`
    /// (`ConversationParticipantExtractor.participantsInDisplayOrder`). A
    /// locale-aware compare of the addresses as written gave another order
    /// than the avatar stack beside the title: `a.z@gmail.com` (normalized
    /// `az@gmail.com`) came before `ab@gmail.com` here and after it there.
    static func fallbackConversationName(participantEmails: [String]) -> String {
        var seenKeys = Set<String>()
        var keyed: [(key: String, email: String)] = []
        for email in participantEmails {
            let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = EmailNormalizer.normalize(trimmed)
            guard !key.isEmpty, seenKeys.insert(key).inserted else { continue }
            keyed.append((key: key, email: trimmed))
        }
        guard !keyed.isEmpty else { return unknownContactName }
        // Keys are unique, so the order has no ties.
        let unique = keyed.sorted { $0.key < $1.key }.map(\.email)
        let maxVisible = 3
        guard unique.count > maxVisible else {
            return unique.joined(separator: ", ")
        }
        let visible = unique.prefix(maxVisible).joined(separator: ", ")
        return "\(visible) +\(unique.count - maxVisible)"
    }

    static func senderDisplayName(
        email: String,
        contactDisplayName: String?,
        headerDisplayName: String?,
        storedDisplayName: String?
    ) -> String {
        if let contactDisplayName = sanitizedExplicitDisplayName(contactDisplayName, forEmail: email) {
            return contactDisplayName
        }
        if let headerDisplayName = sanitizedExplicitDisplayName(headerDisplayName, forEmail: email) {
            return headerDisplayName
        }
        if let storedDisplayName = sanitizedRealDisplayName(storedDisplayName, forEmail: email) {
            return storedDisplayName
        }
        return fallbackSenderName()
    }

    static func participantDisplayName(
        email: String,
        contactDisplayName: String?,
        headerDisplayName: String?,
        storedDisplayName: String?
    ) -> (name: String, isReal: Bool) {
        if let contactDisplayName = sanitizedExplicitDisplayName(contactDisplayName, forEmail: email) {
            return (contactDisplayName, true)
        }
        if let headerDisplayName = sanitizedExplicitDisplayName(headerDisplayName, forEmail: email) {
            return (headerDisplayName, true)
        }
        if let storedDisplayName = sanitizedRealDisplayName(storedDisplayName, forEmail: email) {
            return (storedDisplayName, true)
        }
        return (fallbackConversationName(), false)
    }

    static func conversationDisplayName(
        realNames: [String],
        totalParticipantCount: Int,
        fallback: String?,
        participantEmails: [String]
    ) -> String {
        let names = uniqueNames(realNames)
        if names.isEmpty {
            // Keeps an otherwise-clean existing title instead of downgrading
            // it to joined addresses when the group heuristic is the only
            // objection (writers pass the stored title as the fallback).
            return displayFallbackConversationName(
                hint: fallback,
                participantEmails: participantEmails
            )
        }

        let baseName = DisplayNameFormatter.formatGroupNames(names)
        let unresolvedCount = max(totalParticipantCount - names.count, 0)
        guard unresolvedCount > 0 else { return baseName }
        return "\(baseName) +\(unresolvedCount)"
    }

    static func rowDisplayName(
        realNames: [String],
        totalParticipantCount: Int,
        fallback: String?,
        participantEmails: [String]
    ) -> String {
        let names = uniqueNames(realNames)
        if names.isEmpty {
            return displayFallbackConversationName(
                hint: fallback,
                participantEmails: participantEmails
            )
        }

        return DisplayNameFormatter.formatForRow(
            names: names,
            totalCount: totalParticipantCount,
            fallback: nil
        )
    }

    /// Fallback title when no real names resolve — used by row/header display
    /// and, via `conversationDisplayName`, by the rollup writers. Prefers a
    /// stored hint over raw joined addresses even when the group heuristic
    /// can't prove the hint is name-derived — a clean non-address string
    /// always reads better than "a@x.com, b@y.com". Writers pass the
    /// already-stored title as the hint, so at worst they keep a title that
    /// was already persisted; a literal address join fails
    /// `normalizedCandidate`, so addresses are never upgraded into a title.
    ///
    /// Every row's body asks this, on the main thread, so it costs what the participant set
    /// and the title cost, not their product: the title is normalized once and tested against
    /// the set of the participants' address-derived forms (architecture review 2026-11,
    /// gap-message-shape-extremes#2), and it does not run the group heuristic of
    /// `sanitizedConversationDisplayNameHint`, whose answer it never depended on: a hint that
    /// is not address-derived is returned whether or not that heuristic accepts it.
    static func displayFallbackConversationName(
        hint: String?,
        participantEmails: [String]
    ) -> String {
        if let candidate = normalizedCandidate(hint),
           !EmailNormalizer.isAddressDerivedDisplayName(
               candidate,
               amongForms: EmailNormalizer.addressDerivedDisplayNameForms(of: participantEmails)
           ) {
            return candidate
        }

        return fallbackConversationName(participantEmails: participantEmails)
    }

    static func sanitizedConversationDisplayNameHint(
        _ displayName: String?,
        participantEmails: [String]
    ) -> String? {
        guard let candidate = normalizedCandidate(displayName) else { return nil }
        let addressForms = EmailNormalizer.addressDerivedDisplayNameForms(of: participantEmails)
        guard !EmailNormalizer.isAddressDerivedDisplayName(candidate, amongForms: addressForms) else {
            return nil
        }
        guard !isLikelyAddressDerivedGroupName(candidate, addressForms: addressForms) else {
            return nil
        }
        return candidate
    }

    /// Wrapping quotes are peeled as `EmailNormalizer.sanitizeDisplayName`
    /// peels them from headers: `Person.displayName` and `Message.senderName`
    /// rows stored before it did hold Outlook's `'Jacob Laycock'`, which
    /// titles, the Participants sheet and bubble sender names showed with its
    /// quotes, and the quotes kept the address-derived test from seeing it.
    /// The bidi controls `sanitizeDisplayName` strips from new names are
    /// stripped here too, for the rows stored before it did.
    private static func normalizedCandidate(_ displayName: String?) -> String? {
        guard let displayName else { return nil }
        let normalized = RegexSanitizer.replace(
            in: EmailNormalizer.strippingWrappingQuotes(
                EmailNormalizer.strippingBidiControls(displayName)
                    .replacingOccurrences(of: "\"", with: "")
            ),
            regex: RegexSanitizer.whitespaceRunRegex,
            with: " "
        )

        guard !normalized.isEmpty,
              !isPlaceholderDisplayName(normalized),
              !EmailNormalizer.isHideMyEmailDisplayName(normalized),
              !EmailNormalizer.isEmailAddressShapedDisplayName(normalized) else {
            return nil
        }

        return normalized
    }

    private static func isPlaceholderDisplayName(_ value: String) -> Bool {
        let lowercased = value.lowercased()
        return placeholderDisplayNames.contains(lowercased)
            || matches(unknownContactsCountRegex, lowercased)
    }

    private static func isRawEmailLocalPart(_ displayName: String, forEmail email: String) -> Bool {
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let localPart: String
        if let atIndex = trimmedEmail.firstIndex(of: "@") {
            localPart = String(trimmedEmail[..<atIndex])
        } else {
            localPart = trimmedEmail
        }

        let separatorCharacters = CharacterSet(charactersIn: "._-+")
        let localPartUsesAddressSeparators = localPart.rangeOfCharacter(from: separatorCharacters) != nil
        if displayName == localPart {
            return !isLikelyBrandLocalPart(localPart, forEmail: trimmedEmail)
        }
        return localPartUsesAddressSeparators && displayName.caseInsensitiveCompare(localPart) == .orderedSame
    }

    private static func isLikelyBrandLocalPart(_ localPart: String, forEmail email: String) -> Bool {
        let scalars = Array(localPart.unicodeScalars)
        guard !scalars.isEmpty,
              scalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) else {
            return false
        }

        var sawLetter = false
        var sawDigitAfterLetter = false
        for scalar in scalars {
            if CharacterSet.letters.contains(scalar) {
                if sawDigitAfterLetter {
                    return true
                }
                sawLetter = true
            } else if CharacterSet.decimalDigits.contains(scalar), sawLetter {
                sawDigitAfterLetter = true
            }
        }

        if localPartMatchesDomainBrand(localPart, forEmail: email) {
            return true
        }

        return false
    }

    private static func localPartMatchesDomainBrand(_ localPart: String, forEmail email: String) -> Bool {
        guard let atIndex = email.firstIndex(of: "@") else { return false }
        let domain = email[email.index(after: atIndex)...].lowercased()
        let domainLabels = domain.split(separator: ".")
        guard domainLabels.count > 1 else { return false }

        let localPartKey = localPart.lowercased()
        guard let organizationLabel = organizationLabel(in: domainLabels) else { return false }
        return organizationLabel == localPartKey
    }

    private static func organizationLabel(in domainLabels: [Substring]) -> Substring? {
        let suffixLabelCount = publicSuffixLabelCount(for: domainLabels)
        let organizationLabelIndex = domainLabels.count - suffixLabelCount - 1
        guard organizationLabelIndex >= 0 else { return nil }
        return domainLabels[organizationLabelIndex]
    }

    private static func publicSuffixLabelCount(for domainLabels: [Substring]) -> Int {
        guard let topLevelLabel = domainLabels.last,
              topLevelLabel.count == 2,
              let secondLevelLabel = domainLabels.dropLast().last,
              let publicSuffixTLDs = knownCountryCodeSecondLevelPublicSuffixTLDs[String(secondLevelLabel)],
              publicSuffixTLDs.contains(String(topLevelLabel)) else {
            return 1
        }

        return 2
    }

    /// `addressForms` is `EmailNormalizer.addressDerivedDisplayNameForms(of:)` of the
    /// participants' addresses, empty for none.
    private static func isLikelyAddressDerivedGroupName(
        _ displayName: String,
        addressForms: Set<String>
    ) -> Bool {
        guard !addressForms.isEmpty else { return false }

        // A "+N" overflow suffix only comes from the real-names formatters:
        // address-joined fallbacks always contain "@" and never survive
        // normalizedCandidate. Trust such titles as name-derived — otherwise
        // every "Daisy +4" whose members use firstname@domain gets rejected.
        let overflowStripped = RegexSanitizer.replace(in: displayName, regex: overflowCountSuffixRegex, with: "")
        if overflowStripped != displayName {
            return false
        }

        let segments = displayName
            .replacingOccurrences(of: "&", with: ",")
            .replacingOccurrences(of: " and ", with: ",", options: .caseInsensitive)
            .components(separatedBy: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard !segments.isEmpty else { return false }

        // Only whole segments that equal an address-derived form (raw local
        // part or formatted email) count. Full names that merely share a first
        // name with a local part ("Daisy Wong" vs daisy@…) are real names.
        return segments.allSatisfy { segment in
            EmailNormalizer.isAddressDerivedDisplayName(segment, amongForms: addressForms)
        }
    }

    private static func uniqueNames(_ names: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []

        for name in names {
            guard let normalized = normalizedCandidate(name) else { continue }
            let key = normalized.lowercased()
            guard seen.insert(key).inserted else { continue }
            result.append(normalized)
        }

        return result
    }

    private static let placeholderDisplayNames: Set<String> = [
        "no participants",
        "unknown",
        "unknown contact",
        "unknown contacts",
        "unknown sender"
    ]

    // Exact ICANN public suffix pairs for the generic ccTLD labels this resolver recognizes.
    // Broad label-only matching misclassifies registrable pairs like com.ch and com.se.
    private static let knownCountryCodeSecondLevelPublicSuffixTLDs: [String: Set<String>] = [
        "ac": [
            "ae", "at", "bd", "be", "bw", "ci", "cn", "cr", "cy", "eg", "fj", "gn", "id", "il",
            "im", "in", "ir", "jp", "ke", "kr", "lk", "ls", "ma", "me", "ml", "mu", "mw", "mz",
            "ni", "nz", "pa", "pk", "pr", "rs", "rw", "se", "sz", "th", "tj", "tz", "ug", "uk",
            "vn", "za", "zm", "zw"
        ],
        "asn": [
            "au", "lv"
        ],
        "co": [
            "ae", "ag", "am", "ao", "at", "az", "bb", "bd", "bi", "bj", "bw", "bz", "ci", "cl",
            "cm", "cr", "dm", "gg", "gl", "gy", "hu", "id", "il", "im", "in", "io", "ir", "it",
            "je", "jp", "ke", "kr", "lc", "ls", "ma", "me", "mg", "mu", "mw", "mz", "na", "ni",
            "nz", "om", "pn", "rs", "rw", "ss", "st", "sz", "th", "tj", "tm", "tt", "tz", "ug",
            "uk", "us", "uz", "ve", "vi", "za", "zm", "zw"
        ],
        "com": [
            "ac", "af", "ag", "ai", "al", "am", "ar", "au", "aw", "az", "ba", "bb", "bd", "bh",
            "bi", "bj", "bm", "bn", "bo", "br", "bs", "bt", "by", "bz", "ci", "cm", "cn", "co",
            "cu", "cv", "cw", "cy", "dm", "do", "dz", "ec", "ee", "eg", "es", "et", "fj", "fm",
            "fr", "ge", "gh", "gi", "gl", "gn", "gp", "gr", "gt", "gu", "gy", "hk", "hn", "hr",
            "ht", "im", "in", "io", "iq", "jo", "kg", "kh", "ki", "km", "kp", "kw", "ky", "kz",
            "la", "lb", "lc", "lk", "lr", "lv", "ly", "mg", "mk", "ml", "mo", "ms", "mt", "mu",
            "mv", "mw", "mx", "my", "na", "nf", "ng", "ni", "nr", "om", "pa", "pe", "pf", "ph",
            "pk", "pl", "pr", "ps", "pt", "py", "qa", "re", "ro", "sa", "sb", "sc", "sd", "sg",
            "sh", "sl", "sn", "so", "ss", "st", "sv", "sy", "tj", "tm", "tn", "to", "tr", "tt",
            "tw", "ua", "ug", "uy", "uz", "vc", "ve", "vi", "vn", "vu", "ws", "ye", "zm"
        ],
        "ed": [
            "ao", "ci", "cr", "jp"
        ],
        "edu": [
            "ac", "af", "al", "ao", "ar", "au", "az", "ba", "bb", "bd", "bh", "bi", "bj", "bm",
            "bn", "bo", "br", "bs", "bt", "bz", "ci", "cn", "co", "cu", "cv", "cw", "dm", "do",
            "dz", "ec", "ee", "eg", "es", "et", "fj", "fm", "gd", "ge", "gh", "gi", "gl", "gn",
            "gp", "gr", "gt", "gu", "gy", "hk", "hn", "ht", "in", "io", "iq", "it", "jo", "kg",
            "kh", "ki", "km", "kn", "kp", "kw", "ky", "kz", "la", "lb", "lc", "lk", "lr", "ls",
            "lv", "ly", "me", "mg", "mk", "ml", "mn", "mo", "ms", "mt", "mv", "mw", "mx", "my",
            "mz", "ng", "ni", "nr", "om", "pa", "pe", "pf", "ph", "pk", "pl", "pn", "pr", "ps",
            "pt", "py", "qa", "rs", "sa", "sb", "sc", "sd", "sg", "sl", "sn", "so", "ss", "st",
            "sv", "sy", "tj", "tm", "to", "tr", "tt", "tw", "ua", "ug", "uy", "vc", "ve", "vg",
            "vn", "vu", "ws", "ye", "za", "zm"
        ],
        "firm": [
            "ht", "in", "nf", "ro", "ve"
        ],
        "gen": [
            "in", "nz", "tr"
        ],
        "go": [
            "ci", "cr", "id", "it", "jp", "ke", "kr", "th", "tj", "tz", "ug"
        ],
        "gob": [
            "ar", "bo", "cl", "cu", "do", "ec", "es", "gt", "hn", "mx", "ni", "pa", "pe", "pk",
            "sv", "ve"
        ],
        "gov": [
            "ac", "ae", "af", "al", "ao", "ar", "as", "au", "az", "ba", "bb", "bd", "bf", "bh",
            "bm", "bn", "br", "bs", "bt", "bw", "by", "bz", "cd", "cl", "cm", "cn", "co", "cx",
            "cy", "cz", "dm", "do", "dz", "ec", "ee", "eg", "et", "fj", "gd", "ge", "gh", "gi",
            "gn", "gr", "gu", "gy", "hk", "ie", "il", "in", "io", "iq", "ir", "it", "jo", "kg",
            "kh", "ki", "km", "kn", "kp", "kw", "kz", "la", "lb", "lc", "lk", "lr", "ls", "lt",
            "lv", "ly", "ma", "me", "mg", "mk", "ml", "mn", "mo", "mr", "ms", "mu", "mv", "mw",
            "my", "mz", "na", "ng", "nr", "om", "ph", "pk", "pl", "pn", "pr", "ps", "pt", "pw",
            "py", "qa", "rs", "rw", "sa", "sb", "sc", "sd", "sg", "sh", "sl", "so", "ss", "sx",
            "sy", "tj", "tl", "tm", "tn", "to", "tr", "tt", "tw", "ua", "ug", "uk", "vc", "ve",
            "vn", "ws", "ye", "za", "zm", "zw"
        ],
        "govt": [
            "nz"
        ],
        "id": [
            "au", "bd", "cv", "fj", "ir", "lv", "ly", "us", "vn"
        ],
        "ind": [
            "br", "gt", "in", "kw", "tn"
        ],
        "ltd": [
            "cy", "gi", "lk", "uk"
        ],
        "me": [
            "eg", "in", "it", "ke", "kr", "so", "ss", "tz", "uk", "us"
        ],
        "ne": [
            "jp", "ke", "kr", "tz", "ug", "us"
        ],
        "net": [
            "ac", "ae", "af", "ag", "ai", "al", "am", "ar", "au", "az", "ba", "bb", "bd", "bh",
            "bj", "bm", "bn", "bo", "br", "bs", "bt", "bw", "bz", "ci", "cm", "cn", "co", "cu",
            "cv", "cw", "cy", "dm", "do", "dz", "ec", "eg", "et", "fj", "fm", "ge", "gg", "gh",
            "gl", "gn", "gp", "gr", "gt", "gu", "gy", "hk", "hn", "ht", "id", "il", "im", "in",
            "io", "iq", "ir", "je", "jo", "kg", "kh", "ki", "kn", "kw", "ky", "kz", "la", "lb",
            "lc", "lk", "lr", "ls", "lv", "ly", "ma", "me", "mk", "ml", "mo", "ms", "mt", "mu",
            "mv", "mw", "mx", "my", "mz", "na", "nf", "ng", "ni", "nr", "nz", "om", "pa", "pe",
            "ph", "pk", "pl", "pn", "pr", "ps", "pt", "py", "qa", "rw", "sa", "sb", "sc", "sd",
            "sg", "sh", "sl", "so", "ss", "st", "sy", "th", "tj", "tm", "tn", "to", "tr", "tt",
            "tw", "ua", "uk", "uy", "uz", "vc", "ve", "vi", "vn", "vu", "ws", "ye", "za", "zm"
        ],
        "or": [
            "at", "bi", "ci", "cr", "id", "it", "jp", "ke", "kr", "mu", "th", "tz", "ug", "us"
        ],
        "org": [
            "ac", "ae", "af", "ag", "ai", "al", "am", "ao", "ar", "au", "az", "ba", "bb", "bd",
            "bh", "bi", "bj", "bm", "bn", "bo", "br", "bs", "bt", "bw", "bz", "ci", "cn", "co",
            "cu", "cv", "cw", "cy", "dm", "do", "dz", "ec", "ee", "eg", "es", "et", "fj", "fm",
            "ge", "gg", "gh", "gi", "gl", "gn", "gp", "gr", "gt", "gu", "gy", "hk", "hn", "ht",
            "hu", "il", "im", "in", "io", "iq", "ir", "je", "jo", "kg", "kh", "ki", "km", "kn",
            "kp", "kw", "ky", "kz", "la", "lb", "lc", "lk", "lr", "ls", "lv", "ly", "ma", "me",
            "mg", "mk", "ml", "mn", "mo", "ms", "mt", "mu", "mv", "mw", "mx", "my", "mz", "na",
            "ng", "ni", "nr", "nz", "om", "pa", "pe", "pf", "ph", "pk", "pl", "pn", "pr", "ps",
            "pt", "py", "qa", "ro", "rs", "rw", "sa", "sb", "sc", "sd", "se", "sg", "sh", "sk",
            "sl", "sn", "so", "ss", "st", "sv", "sy", "sz", "tj", "tm", "tn", "to", "tr", "tt",
            "tw", "ua", "ug", "uk", "uy", "uz", "vc", "ve", "vi", "vn", "vu", "ws", "ye", "za",
            "zm", "zw"
        ],
        "plc": [
            "ly", "uk"
        ],
        "sch": [
            "ae", "bd", "id", "ir", "jo", "lk", "ly", "ng", "qa", "sa", "ss", "zm"
        ],
        "school": [
            "ge", "nz", "za"
        ]
    ]
}
