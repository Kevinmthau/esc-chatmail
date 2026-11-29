import Foundation

/// The account's addresses, its own and its send-as ones, that the stored
/// conversations' participant hashes were last brought in line with
/// (`DataCleanupService.unifyConversationsByContactIfNeeded`).
///
/// Every hash leaves the user's own addresses out, so a send-as address added
/// in Gmail changes the hash of every conversation that has a participant row
/// for it: mail stored with it before it was the user's. The router hashes
/// with the new list from the run that fetched it, and this record is how the
/// cleanup knows which conversations were hashed with the old one. Until
/// 2026-11-29 nothing recorded it: an archived chat naming a new send-as
/// address kept its old hash for good, so new mail from that person never
/// brought it back, and an active one stayed split from the chat new mail
/// opened until the 6-hour pass, which reads active conversations only,
/// merged them (architecture review 2026-11, data-model#6).
///
/// It holds the account's addresses, so it is account data: a sign-out
/// removes it (`AuthSession.clearAccountScopedSyncDefaults`, through
/// `forget(in:)`), and a record that shares no address with the account
/// asking is no record. It is read from its defaults at every call and kept
/// nowhere else, so that removal is the whole of it.
struct AppliedAccountAddresses: Sendable {
    static let defaultsKey = "conversationHashes.appliedAccountAddresses.v1"

    /// Under hosted unit tests the shared record is inert (`inert`), so a
    /// suite that does not pass a record of its own repairs exactly as before
    /// the record existed, and a Mac test host, whose standard defaults are
    /// the installed MushMail's, never writes them.
    static let shared: AppliedAccountAddresses = RuntimeEnvironment.isRunningUnitTests
        ? .inert
        : AppliedAccountAddresses(defaults: .standard)

    /// A record that answers that every account's addresses were applied, and
    /// writes nothing.
    static let inert = AppliedAccountAddresses(storage: nil)

    // UserDefaults is thread-safe; `nonisolated(unsafe)` for the same reason
    // as `DataCleanupService.migrationFlags`.
    nonisolated(unsafe) private let defaults: UserDefaults?

    /// - Parameter defaults: Where the record is kept. Tests pass a suite of
    ///   their own.
    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    private init(storage: UserDefaults?) {
        self.defaults = storage
    }

    /// The addresses recorded for an account with these `knownAddresses`,
    /// normalized; nil when none was recorded or the record shares none of
    /// them, which is another account's. The inert record answers
    /// `knownAddresses` themselves.
    func addresses(forKnown knownAddresses: Set<String>) -> Set<String>? {
        let known = Self.normalized(knownAddresses)
        guard let defaults else { return known }
        guard let stored = defaults.stringArray(forKey: Self.defaultsKey) else { return nil }
        let recorded = Self.normalized(stored)
        guard !recorded.isDisjoint(with: known) else { return nil }
        return recorded
    }

    /// Records that every stored conversation carries the hashes of these
    /// account addresses. Only for the cleanup pass, once its repair completed.
    func markApplied(_ knownAddresses: Set<String>) {
        defaults?.set(Self.normalized(knownAddresses).sorted(), forKey: Self.defaultsKey)
    }

    /// Removes the record from `defaults`: the account's addresses go with its
    /// sign-out.
    static func forget(in defaults: UserDefaults) {
        defaults.removeObject(forKey: defaultsKey)
    }

    private static func normalized(_ addresses: some Sequence<String>) -> Set<String> {
        Set(addresses.map(EmailNormalizer.normalize).filter { !$0.isEmpty })
    }
}
