import Foundation

// MARK: - Address-shaped display names

/// Whether a display name reads as an address, for `isEmailAddressShapedDisplayName`. A display
/// name is the sender's, and one shaped like an address is shown and spoken as the sender's name
/// unless it is caught here, so the test reads the name the way a person would, not the way a
/// header parser does. `web/src/identity/normalizeEmail.ts` ports it rule for rule, and the
/// golden corpus's `addressShapedDisplayNameCases` pin both platforms.
///
/// The bare-address pattern alone let four shapes through (architecture review 2026-11, found in
/// the accessibility review): `ceo@intranet` (no dot in the domain), `security@chase.cоm` (a
/// Cyrillic о in the last label), `security＠chase.com` (the full-width ＠, U+FF20) and
/// `security @ chase.com` (spaces around the @). So:
///
/// - The name is folded first (`addressShapeFolded`): NFKC, which turns ＠ and the small ﹫
///   (U+FE6B, the only other character that folds to @) into @ and full-width letters and
///   digits into ASCII, and format characters (zero-width spaces and joiners, bidi marks) are
///   dropped. The fold is for this test alone; nothing shown or stored is folded.
/// - Any `local@domain` with something on both sides of the @ and no space between counts,
///   whatever the domain is: dotless, internationalized, a domain literal, or a last label in
///   another script or a mix of scripts. A confusable last label needs no rule of its own,
///   because no label is required to be ASCII.
/// - With a space on either side of the @, the name counts only where what follows reads as a
///   domain: two or more dot-separated labels of letters, digits and hyphens, in any script,
///   the last of two or more letters. So `security @ chase.com` and `security @ chase.cоm` are
///   addresses, and `Jake @ Studs` and `Ann @ Acme` stay names. That is the choice for a real
///   name with an @ in it: a spaced @ before one word is how people write where someone works,
///   and hiding it would drop the name for the address on every such sender. Written with no
///   space (`Ann@Acme`) it is hidden: that is an address's spelling, and the address the name
///   is replaced by is the sender's real one.
extension EmailNormalizer {
    /// `value` folded for the address-shape test: NFKC, less format characters (`Cf`).
    static func addressShapeFolded(_ value: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in value.precomposedStringWithCompatibilityMapping.unicodeScalars
        where scalar.properties.generalCategory != .format {
            scalars.append(scalar)
        }
        return String(scalars)
    }

    /// Whether folded text holds an `@` with a local part before it and a domain after it, by the
    /// rules above.
    static func foldedTextHasAddressShape(_ folded: String) -> Bool {
        let scalars = Array(folded.unicodeScalars)
        for index in scalars.indices where scalars[index] == "@" {
            if hasAddressShape(around: index, in: scalars) { return true }
        }
        return false
    }

    /// Folded text with the whitespace around each `@` removed, for comparing a spaced name with
    /// the participant's own address (`isEmailAddressShapedDisplayName(_:forEmail:)`).
    static func foldedTextWithoutSpacesAroundAt(_ folded: String) -> String {
        let scalars = Array(folded.unicodeScalars)
        var kept = String.UnicodeScalarView()
        for (index, scalar) in scalars.enumerated() {
            if scalar.properties.isWhitespace,
               isWhitespaceRunTouchingAt(at: index, in: scalars) {
                continue
            }
            kept.append(scalar)
        }
        return String(kept)
    }

    /// Whether the `@` at `index` has a local part before it and a domain after it.
    private static func hasAddressShape(around index: Int, in scalars: [Unicode.Scalar]) -> Bool {
        var spaced = false

        var localEnd = index
        if localEnd > 0, scalars[localEnd - 1].properties.isWhitespace {
            spaced = true
            while localEnd > 0, scalars[localEnd - 1].properties.isWhitespace { localEnd -= 1 }
        }
        var localStart = localEnd
        while localStart > 0, isAddressRunScalar(scalars[localStart - 1]) { localStart -= 1 }

        var domainStart = index + 1
        if domainStart < scalars.count, scalars[domainStart].properties.isWhitespace {
            spaced = true
            while domainStart < scalars.count, scalars[domainStart].properties.isWhitespace { domainStart += 1 }
        }
        var domainEnd = domainStart
        if !spaced, domainStart < scalars.count, scalars[domainStart] == "[",
           let close = scalars[(domainStart + 1)...].firstIndex(of: "]"), close > domainStart + 1 {
            // A domain literal (`ops@[192.0.2.1]`), whose brackets end a run anywhere else.
            domainEnd = close + 1
        } else {
            while domainEnd < scalars.count, isAddressRunScalar(scalars[domainEnd]) { domainEnd += 1 }
            while domainEnd > domainStart, trailingDomainPunctuation.contains(scalars[domainEnd - 1]) { domainEnd -= 1 }
        }

        guard localStart < localEnd, domainStart < domainEnd else { return false }
        return !spaced || isHostShaped(Array(scalars[domainStart..<domainEnd]))
    }

    /// What ends a local part or a domain: whitespace, `@` itself, and the punctuation that
    /// brackets, quotes or separates addresses in a name.
    private static let addressRunDelimiters: Set<Unicode.Scalar> = ["@", "<", ">", "(", ")", "[", "]", ",", ";", ":", "\""]

    /// Sentence punctuation left off the end of a domain (`write to ops@intranet.`).
    private static let trailingDomainPunctuation: Set<Unicode.Scalar> = [".", "!", "?"]

    private static func isAddressRunScalar(_ scalar: Unicode.Scalar) -> Bool {
        !scalar.properties.isWhitespace && !addressRunDelimiters.contains(scalar)
    }

    /// Two or more dot-separated labels of letters, marks, digits and hyphens, the last of two or
    /// more letters and marks: what a spaced @ must be followed by to read as an address.
    private static func isHostShaped(_ domain: [Unicode.Scalar]) -> Bool {
        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, let last = labels.last, last.count >= 2,
              last.allSatisfy(isLetterOrMark) else {
            return false
        }
        return labels.allSatisfy { label in
            !label.isEmpty && label.allSatisfy { isLetterOrMark($0) || isDecimalDigit($0) || $0 == "-" }
        }
    }

    private static func isLetterOrMark(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .nonspacingMark, .spacingMark, .enclosingMark:
            return true
        default:
            return false
        }
    }

    private static func isDecimalDigit(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.generalCategory == .decimalNumber
    }

    /// Whether the whitespace at `index` belongs to a run that touches an `@`.
    private static func isWhitespaceRunTouchingAt(at index: Int, in scalars: [Unicode.Scalar]) -> Bool {
        var before = index
        while before > 0, scalars[before - 1].properties.isWhitespace { before -= 1 }
        var after = index
        while after < scalars.count, scalars[after].properties.isWhitespace { after += 1 }
        return (before > 0 && scalars[before - 1] == "@") || (after < scalars.count && scalars[after] == "@")
    }
}
