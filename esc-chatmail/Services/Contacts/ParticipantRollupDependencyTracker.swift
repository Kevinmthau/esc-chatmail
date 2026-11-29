import Foundation
import Contacts

protocol ParticipantRollupDependencyTracking: AnyObject {
    func fingerprint(for emails: [String]) -> ParticipantRollupDependencyFingerprint
    /// `fingerprint(for:)` of addresses already in the tracker's form, which a cache works out
    /// once when it stores an entry (`ParticipantRollupDependencyEmails`): a lookup asks for
    /// the fingerprint of every address of the conversation, so normalizing them at each one
    /// cost a large group's row that many normalizations at every evaluation of its body
    /// (architecture review 2026-11, gap-message-shape-extremes#2).
    func fingerprint(for emails: ParticipantRollupDependencyEmails) -> ParticipantRollupDependencyFingerprint
    /// A point in the tracker's history, taken before a load reads anything, for
    /// `fingerprint(for:ifUnchangedSince:)` to answer at the load's store.
    func mark() -> ParticipantRollupDependencyMark
    /// The fingerprint of `emails` now, or nil when any of them, or everything, was invalidated
    /// after `mark` was taken, or the Contacts authorization changed since. A rollup cache
    /// stores nothing on nil: what the load read may be from before the change, and a
    /// fingerprint taken at the store would record it as current (architecture review 2026-11,
    /// gap-change-propagation-pipeline#4).
    ///
    /// The check and the fingerprint are one critical section, and must stay one. Invalidations
    /// come from other threads (`PersonCache`, `ContactsResolver`, the tracker's own
    /// `CNContactStoreDidChange` observer, which runs on the posting thread): asked as two
    /// calls, one landing between them was not refused, and the entry recorded the fingerprint
    /// after it over a read from before it, trusted until the next invalidation or the TTL.
    func fingerprint(
        for emails: ParticipantRollupDependencyEmails,
        ifUnchangedSince mark: ParticipantRollupDependencyMark
    ) -> ParticipantRollupDependencyFingerprint?
    func invalidate(email: String)
    func invalidateAll()
}

/// Addresses in the form the tracker keys them by: normalized, blanks dropped, each once,
/// sorted. `init(_:)` is the only way to make one, so a fingerprint asked for these cannot be
/// handed addresses in any other form, which no invalidation would reach.
struct ParticipantRollupDependencyEmails: Equatable, Sendable {
    let values: [String]

    init(_ emails: [String]) {
        var seenEmails = Set<String>()
        var normalizedEmails: [String] = []

        for email in emails {
            let normalizedEmail = EmailNormalizer.normalize(email)
            guard !normalizedEmail.isEmpty,
                  seenEmails.insert(normalizedEmail).inserted else {
                continue
            }

            normalizedEmails.append(normalizedEmail)
        }

        values = normalizedEmails.sorted()
    }
}

struct ParticipantRollupDependencyFingerprint: Equatable, Sendable {
    let globalGeneration: UInt64
    let emailGenerations: [String: UInt64]
    let contactsAuthorizationStatusRawValue: Int
}

/// What `ParticipantRollupDependencyTracking.mark()` returns: the generation every later
/// invalidation is stamped at or above, and the Contacts authorization then.
struct ParticipantRollupDependencyMark: Equatable, Sendable {
    let generation: UInt64
    let contactsAuthorizationStatusRawValue: Int
}

final class ParticipantRollupDependencyTracker: ParticipantRollupDependencyTracking, @unchecked Sendable {
    static let shared = ParticipantRollupDependencyTracker()

    private let lock = NSLock()
    private let notificationCenter: NotificationCenter
    private var contactsDidChangeObserver: NSObjectProtocol?
    private var nextGeneration: UInt64 = 1
    private var globalGeneration: UInt64 = 0
    private var emailGenerations: [String: UInt64] = [:]

    init(notificationCenter: NotificationCenter = .default) {
        self.notificationCenter = notificationCenter
        self.contactsDidChangeObserver = notificationCenter.addObserver(
            forName: .CNContactStoreDidChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.invalidateAll()
        }
    }

    deinit {
        if let contactsDidChangeObserver {
            notificationCenter.removeObserver(contactsDidChangeObserver)
        }
    }

    func fingerprint(for emails: [String]) -> ParticipantRollupDependencyFingerprint {
        fingerprint(for: ParticipantRollupDependencyEmails(emails))
    }

    func fingerprint(for emails: ParticipantRollupDependencyEmails) -> ParticipantRollupDependencyFingerprint {
        let contactsAuthorizationStatusRawValue = CNContactStore.authorizationStatus(for: .contacts).rawValue

        lock.lock()
        defer { lock.unlock() }

        return lockedFingerprint(
            of: emails.values,
            contactsAuthorizationStatusRawValue: contactsAuthorizationStatusRawValue
        )
    }

    func mark() -> ParticipantRollupDependencyMark {
        let contactsAuthorizationStatusRawValue = CNContactStore.authorizationStatus(for: .contacts).rawValue

        lock.lock()
        defer { lock.unlock() }

        // Every invalidation stamps `nextGeneration` and then moves it on, so one made after
        // this point is stamped at or above it, and none made before it is.
        return ParticipantRollupDependencyMark(
            generation: nextGeneration,
            contactsAuthorizationStatusRawValue: contactsAuthorizationStatusRawValue
        )
    }

    func fingerprint(
        for emails: ParticipantRollupDependencyEmails,
        ifUnchangedSince mark: ParticipantRollupDependencyMark
    ) -> ParticipantRollupDependencyFingerprint? {
        let normalizedEmails = emails.values
        // Read once, for the check and the fingerprint alike: a change after this read moves the
        // status a lookup reads, which then no longer matches the entry's.
        let contactsAuthorizationStatusRawValue = CNContactStore.authorizationStatus(for: .contacts).rawValue
        guard contactsAuthorizationStatusRawValue == mark.contactsAuthorizationStatusRawValue else {
            return nil
        }

        lock.lock()
        defer { lock.unlock() }

        // `invalidateAll` clears the per-email stamps, so the global one answers for them.
        guard globalGeneration < mark.generation,
              !normalizedEmails.contains(where: { (emailGenerations[$0] ?? 0) >= mark.generation }) else {
            return nil
        }
        return lockedFingerprint(
            of: normalizedEmails,
            contactsAuthorizationStatusRawValue: contactsAuthorizationStatusRawValue
        )
    }

    func invalidate(email: String) {
        let normalizedEmail = EmailNormalizer.normalize(email)
        guard !normalizedEmail.isEmpty else {
            invalidateAll()
            return
        }

        lock.lock()
        emailGenerations[normalizedEmail] = nextGeneration
        nextGeneration &+= 1
        lock.unlock()
    }

    func invalidateAll() {
        lock.lock()
        globalGeneration = nextGeneration
        nextGeneration &+= 1
        emailGenerations.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    /// Called with `lock` held.
    private func lockedFingerprint(
        of normalizedEmails: [String],
        contactsAuthorizationStatusRawValue: Int
    ) -> ParticipantRollupDependencyFingerprint {
        var versions: [String: UInt64] = [:]
        versions.reserveCapacity(normalizedEmails.count)

        for email in normalizedEmails {
            versions[email] = emailGenerations[email] ?? 0
        }

        return ParticipantRollupDependencyFingerprint(
            globalGeneration: globalGeneration,
            emailGenerations: versions,
            contactsAuthorizationStatusRawValue: contactsAuthorizationStatusRawValue
        )
    }
}
