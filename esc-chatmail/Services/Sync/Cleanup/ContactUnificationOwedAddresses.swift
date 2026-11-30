import Foundation

/// The addresses whose conversations a contact unification pass could not finish
/// (`DataCleanupService.finishContactUnification`): a conversation a pending send or a saved
/// reply draft anchors, a merge blocked, failed or cancelled. Every later pass reads their
/// conversations beside the changed addresses until one finishes them.
///
/// What a pass applied is recorded by what changed (the link map by component, the account's
/// addresses by address), and that alone lost work two ways (architecture review 2026-11,
/// contacts-person#3, its review). A merge whose second conversation names no changed address
/// was reached only through a hash the first pass had already corrected, so after a cancelled
/// finish no later pass read it again; and a component left unapplied kept its old groups while
/// its conversations already carried the new hashes, so a card put back as it was made the next
/// pass see no change at all. The owed addresses are read into the scope whatever changed.
///
/// It holds addresses of the mailbox's conversations, so it goes with the store: the reset of an
/// account transition removes it (`AuthSession.performDurableLocalCleanup`, through
/// `forget(in:)`), as does a sign-in that finds an empty store the keychain does not name
/// (`prepareLocalStoreForAuthenticatedAccount`), and a session cleared over a store it keeps
/// (`clearFailedGoogleSession`) keeps it. It is read from its defaults at every call and kept nowhere else.
///
/// A merge that fails every time stays owed for good, and its addresses' conversations are read
/// again at every pass, the run's cleanup and the one before routing alike: the cost of a pass
/// that cannot finish, as for an anchor a reply draft keeps for weeks.
struct ContactUnificationOwedAddresses: Sendable {
    static let defaultsKey = "conversationHashes.contactUnificationOwedAddresses.v1"

    /// Under hosted unit tests the shared record is inert (`inert`): nothing owed, nothing
    /// written, so a suite that passes no record of its own repairs as before the record
    /// existed, and a Mac test host never writes the installed MushMail's defaults.
    static let shared: ContactUnificationOwedAddresses = RuntimeEnvironment.isRunningUnitTests
        ? .inert
        : ContactUnificationOwedAddresses(defaults: .standard)

    /// A record that owes nothing and writes nothing.
    static let inert = ContactUnificationOwedAddresses(storage: nil)

    // UserDefaults is thread-safe; `nonisolated(unsafe)` for the same reason as
    // `AppliedAccountAddresses`.
    nonisolated(unsafe) private let defaults: UserDefaults?

    /// - Parameter defaults: Where the record is kept. Tests pass a suite of their own.
    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    private init(storage: UserDefaults?) {
        self.defaults = storage
    }

    /// The owed addresses, normalized; empty when nothing is owed or the record cannot be
    /// read (`storedAddresses()`).
    func addresses() -> Set<String> {
        storedAddresses() ?? []
    }

    /// The owed addresses, normalized, or nil where a value is stored that is not a list of
    /// addresses: for a reader to which nothing owed and an unreadable record are not the same
    /// answer (the participant-set split's duplicate merge, which skips the merge then).
    func storedAddresses() -> Set<String>? {
        guard let defaults, let stored = defaults.object(forKey: Self.defaultsKey) else { return [] }
        guard let addresses = stored as? [String] else { return nil }
        return Self.normalized(addresses)
    }

    /// Replaces what is owed with `addresses`; empty removes the record.
    func record(_ addresses: Set<String>) {
        let normalized = Self.normalized(addresses)
        if normalized.isEmpty {
            defaults?.removeObject(forKey: Self.defaultsKey)
        } else {
            defaults?.set(normalized.sorted(), forKey: Self.defaultsKey)
        }
    }

    /// Removes the record from `defaults`: the mailbox's addresses go with its sign-out.
    static func forget(in defaults: UserDefaults) {
        defaults.removeObject(forKey: defaultsKey)
    }

    private static func normalized(_ addresses: some Sequence<String>) -> Set<String> {
        Set(addresses.map(EmailNormalizer.normalize).filter { !$0.isEmpty })
    }
}
