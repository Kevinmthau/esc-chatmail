import CoreData

/// The trace a wrong charset decode leaves in a stored body (architecture review 2026-11,
/// gap-mime-decoding-i18n#5): U+FFFD, which a lossy UTF-8 read puts in place of each byte it
/// cannot read, and ESC, which an ISO-2022-JP part read as UTF-8 keeps (its bytes are 7-bit, so
/// they read as valid UTF-8 with the escape sequences in them). Bodies are stored decoded, with
/// no charset or decoder version beside them, so these marks are the only way to find what an
/// earlier decoder got wrong; the repair refetches those rows (`BodyDamageRepairQueue`).
///
/// A mark does not prove damage: a sender can write U+FFFD, and a body Gmail serves with it
/// comes back the same. Such a row is refetched once for each `decoderVersion` and then left.
enum BodyDamage {
    /// The decoders the stored bodies are measured against. Bump it with a decoder change that
    /// should repair stored bodies again: a new version rescans the mailbox once
    /// (`ConversationLaunchRepairCoordinator.bodyDamageScanMigrationKey`). 1: the charset reads of
    /// 2026-11-28 and 2026-11-29 (`BodyCharsetDecoder` for fetched bodies and raw-source inner
    /// parts).
    static let decoderVersion = 1

    static let replacementCharacter = "\u{FFFD}"
    static let escape = "\u{1B}"

    static func isDamaged(_ text: String?) -> Bool {
        guard let text else { return false }
        return text.contains(replacementCharacter) || text.contains(escape)
    }

    /// Rows whose `bodyText` or `cleanedSnippet` holds a mark. `CONTAINS` with no options is a
    /// plain substring match on SQLite, which a control character and U+FFFD pass through
    /// unchanged (`BodyDamageScanTests` runs it on a SQLite store).
    static let storePredicate = NSCompoundPredicate(orPredicateWithSubpredicates: [
        NSPredicate(format: "bodyText CONTAINS %@", replacementCharacter),
        NSPredicate(format: "bodyText CONTAINS %@", escape),
        NSPredicate(format: "cleanedSnippet CONTAINS %@", replacementCharacter),
        NSPredicate(format: "cleanedSnippet CONTAINS %@", escape)
    ])
}
