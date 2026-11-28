import Foundation

// MARK: - Address-shaped display names

/// Whether a display name reads as an address, for `isEmailAddressShapedDisplayName`. A display
/// name is the sender's, and one shaped like an address is shown and spoken as the sender's name
/// unless it is caught here, so the test reads the name the way a person would, not the way a
/// header parser does. `web/src/identity/addressShapedName.ts` ports it rule for rule, and the
/// golden corpus's `addressShapedDisplayNameCases` pin both platforms.
///
/// The bare-address pattern alone let four shapes through (architecture review 2026-11, found in
/// the accessibility review): `ceo@intranet` (no dot in the domain), `security@chase.cоm` (a
/// Cyrillic о in the last label), `security＠chase.com` (the full-width ＠, U+FF20) and
/// `security @ chase.com` (spaces around the @). So:
///
/// - The name is folded first (`addressShapeFolded`): the full-width ＠ and the small ﹫ (U+FE6B,
///   the only other characters NFKC folds to @) become a spaced @, then NFKC turns full-width
///   letters and digits into ASCII, and format characters (zero-width spaces and joiners, bidi
///   controls) are dropped. The fold is for this test alone; nothing shown or stored is folded.
///   Every question about the @ is asked of Unicode scalars, never of `Character`s: an @ followed
///   by a combining mark or a variation selector is one grapheme that is not "@", and is still
///   drawn as one.
/// - Any `local@domain` with something on both sides of the @ and no space between counts,
///   whatever the domain is: dotless, internationalized, a domain literal, or a last label in
///   another script or a mix of scripts. A confusable last label needs no rule of its own,
///   because no label is required to be ASCII.
/// - With a space on either side of the @, the name counts only where what follows reads as a
///   domain: two or more dot-separated labels of letters, marks, digits and hyphens, in any
///   script, the last of two or more letters (or a punycode `xn--` label). Punctuation and
///   symbols stuck to either end of the domain (a quote, a bracket, `✅`, `。`) are not part of
///   it. So `security @ chase.com` and `Chase “security @ chase.com”` are addresses, and
///   `Jake @ Studs` and `Ann @ Acme` stay names. That is the choice for a real name with an @ in
///   it: a spaced @ before one word is how people write where someone works, and hiding it
///   would drop the name for the address on every such sender. Written with no space
///   (`Ann@Acme`) it is hidden: that is an address's spelling, and the address the name is
///   replaced by is the sender's real one.
/// - ＠ and ﹫ take the spaced rule's dotted domain, which is how a Japanese name is written
///   with its affiliation (`田中＠営業部`, `イベント＠渋谷`): those stay names, and
///   `security＠chase.com` is still caught. `ceo＠intranet` shows as a name; that is accepted.
///
/// Every pass here is linear in the name: the test runs at sync ingest and on the main thread
/// for each conversation row, and an earlier version took 17 s over `@`, 32,000 spaces and `x`.
extension EmailNormalizer {
    /// The two compatibility at signs, the only characters other than @ that NFKC folds to it.
    private static let compatibilityAtSigns: Set<Unicode.Scalar> = ["\u{FF20}", "\u{FE6B}"]

    /// Whether `value` holds an @, ＠ or ﹫, read by scalar: what a name must hold before the
    /// address-shape test is worth folding it for.
    static func mayBeAddressShaped(_ value: String) -> Bool {
        value.unicodeScalars.contains { $0 == "@" || compatibilityAtSigns.contains($0) }
    }

    /// `value` folded for the address-shape test: ＠ and ﹫ spaced into @, then NFKC, less
    /// format characters (`Cf`).
    static func addressShapeFolded(_ value: String) -> String {
        // Collected as an array and made into a string once: `UnicodeScalarView.append(contentsOf:)`
        // costs the whole string so far on each call, which made `"a＠"` repeated 200,000 times
        // take 1.37 s (review P2-2).
        var spacedAtSigns: [Unicode.Scalar] = []
        spacedAtSigns.reserveCapacity(value.unicodeScalars.count)
        for scalar in value.unicodeScalars {
            if compatibilityAtSigns.contains(scalar) {
                spacedAtSigns.append(contentsOf: [" ", "@", " "])
            } else {
                spacedAtSigns.append(scalar)
            }
        }
        let folded = string(from: spacedAtSigns).precomposedStringWithCompatibilityMapping.unicodeScalars
            .filter { $0.properties.generalCategory != .format }
        return string(from: folded)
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

    /// Folded text with each run of whitespace that touches an `@` removed, for comparing a
    /// spaced name with the participant's own address (`isEmailAddressShapedDisplayName(_:forEmail:)`).
    /// One pass over the runs: asked of every whitespace scalar, it read each run again per space.
    static func foldedTextWithoutSpacesAroundAt(_ folded: String) -> String {
        let scalars = Array(folded.unicodeScalars)
        var kept: [Unicode.Scalar] = []
        kept.reserveCapacity(scalars.count)
        var index = 0
        while index < scalars.count {
            guard scalars[index].properties.isWhitespace else {
                kept.append(scalars[index])
                index += 1
                continue
            }
            var runEnd = index
            while runEnd < scalars.count, scalars[runEnd].properties.isWhitespace { runEnd += 1 }
            let touchesAt = (index > 0 && scalars[index - 1] == "@")
                || (runEnd < scalars.count && scalars[runEnd] == "@")
            if !touchesAt {
                kept.append(contentsOf: scalars[index..<runEnd])
            }
            index = runEnd
        }
        return string(from: kept)
    }

    /// `scalars` as a string, made in one pass.
    private static func string<Scalars: Sequence>(from scalars: Scalars) -> String
    where Scalars.Element == Unicode.Scalar {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars)
        return String(view)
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
        if !spaced, let literalEnd = domainLiteralEnd(startingAt: domainStart, in: scalars) {
            // A domain literal (`ops@[192.0.2.1]`), whose brackets end a run anywhere else.
            domainEnd = literalEnd
        } else {
            while domainEnd < scalars.count, isAddressRunScalar(scalars[domainEnd]) { domainEnd += 1 }
            // With a spaced @, punctuation and symbols stuck to the domain are not part of it: a
            // closing quote or bracket, `✅`, `。`, a sentence's full stop. Unspaced, any domain
            // counts, symbols included (`ceo@🏢`, `security@🅲🅷🅰🆂🅴.🅲🅾🅼`): trimmed there, a
            // domain of symbols was left empty and the address shown as the sender's name.
            if spaced {
                while domainStart < domainEnd, isPunctuationOrSymbol(scalars[domainStart]) { domainStart += 1 }
                while domainEnd > domainStart, isPunctuationOrSymbol(scalars[domainEnd - 1]) { domainEnd -= 1 }
            }
        }

        guard localStart < localEnd, domainStart < domainEnd else { return false }
        return !spaced || isHostShaped(Array(scalars[domainStart..<domainEnd]))
    }

    /// The end of a domain literal opened at `start`: the `]` that closes it before the run ends.
    /// The search stops where a run would (whitespace, `@`, another `[`), so it is bounded by the
    /// run: searching to the end of the name for each `@[` was quadratic.
    private static func domainLiteralEnd(startingAt start: Int, in scalars: [Unicode.Scalar]) -> Int? {
        guard start < scalars.count, scalars[start] == "[" else { return nil }
        var index = start + 1
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == "]" { return index > start + 1 ? index + 1 : nil }
            if scalar.properties.isWhitespace || scalar == "@" || scalar == "[" { return nil }
            index += 1
        }
        return nil
    }

    /// What ends a local part or a domain: whitespace, `@` itself, and the punctuation that
    /// brackets, quotes or separates addresses in a name.
    private static let addressRunDelimiters: Set<Unicode.Scalar> = ["@", "<", ">", "(", ")", "[", "]", ",", ";", ":", "\""]

    private static func isAddressRunScalar(_ scalar: Unicode.Scalar) -> Bool {
        !scalar.properties.isWhitespace && !addressRunDelimiters.contains(scalar)
    }

    /// Two or more dot-separated labels of letters, marks, digits and hyphens, the last of two or
    /// more letters and marks or a punycode label: what a spaced @ must be followed by to read as
    /// an address.
    private static func isHostShaped(_ domain: [Unicode.Scalar]) -> Bool {
        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, let last = labels.last, isTopLevelLabel(Array(last)) else {
            return false
        }
        return labels.allSatisfy { label in
            !label.isEmpty && label.allSatisfy { isLetterOrMark($0) || isDecimalDigit($0) || $0 == "-" }
        }
    }

    /// Two or more letters and marks, or a punycode label: `xn--` in either case, then one or
    /// more ASCII letters, digits or hyphens.
    private static func isTopLevelLabel(_ label: [Unicode.Scalar]) -> Bool {
        if label.count > 4,
           String(String.UnicodeScalarView(label.prefix(4))).lowercased() == "xn--" {
            return label.dropFirst(4).allSatisfy { scalar in
                scalar.isASCII && (scalar.properties.isAlphabetic || isDecimalDigit(scalar) || scalar == "-")
            }
        }
        return label.count >= 2 && label.allSatisfy(isLetterOrMark)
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

    private static func isPunctuationOrSymbol(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
             .initialPunctuation, .finalPunctuation, .otherPunctuation,
             .mathSymbol, .currencySymbol, .modifierSymbol, .otherSymbol:
            return true
        default:
            return false
        }
    }

    private static func isDecimalDigit(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.generalCategory == .decimalNumber
    }
}
