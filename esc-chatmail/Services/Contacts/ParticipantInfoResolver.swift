import Foundation

/// Resolves participant emails into display-ready records and a fully assembled
/// `ParticipantLoader.ParticipantInfo` — deduplicating by address-book contact,
/// choosing the best display name per email, and loading avatar photo slots — and
/// produces the stable sender grouping keys used for chat-bubble run collapsing.
///
/// Extracted from `ParticipantLoader` so the contact/name/photo resolution lives
/// in one focused, independently testable unit, separate from the loader's
/// orchestration and caching. Owns the contacts/person/photo collaborators plus
/// the optional name-prefetch / cached-name / photo-loader overrides; `@MainActor`
/// to match the loader.
@MainActor
final class ParticipantInfoResolver {
    private let personCache: PersonCache
    private let photoResolver: ProfilePhotoResolver
    private let contactsResolver: any ContactsResolving
    private let prefetchDisplayNames: (@Sendable ([String]) async -> Void)?
    private let cachedDisplayNameProvider: (@Sendable (String) async -> String?)?
    private let photoLoader: (@Sendable ([String]) async -> [ProfilePhoto])?

    init(
        personCache: PersonCache,
        photoResolver: ProfilePhotoResolver,
        contactsResolver: any ContactsResolving,
        prefetchDisplayNames: (@Sendable ([String]) async -> Void)?,
        cachedDisplayNameProvider: (@Sendable (String) async -> String?)?,
        photoLoader: (@Sendable ([String]) async -> [ProfilePhoto])?
    ) {
        self.personCache = personCache
        self.photoResolver = photoResolver
        self.contactsResolver = contactsResolver
        self.prefetchDisplayNames = prefetchDisplayNames
        self.cachedDisplayNameProvider = cachedDisplayNameProvider
        self.photoLoader = photoLoader
    }

    /// Resolves stable sender grouping keys for chat bubble run collapsing.
    /// Emails that map to the same contact identifier share one grouping key.
    func senderGroupingKeys(for emails: [String]) async -> [String: String] {
        guard !emails.isEmpty else { return [:] }

        var uniqueNormalizedEmails: [String] = []
        var seenEmails = Set<String>()

        for email in emails {
            let normalizedEmail = EmailNormalizer.normalize(email)
            guard !normalizedEmail.isEmpty,
                  !seenEmails.contains(normalizedEmail) else { continue }

            seenEmails.insert(normalizedEmail)
            uniqueNormalizedEmails.append(normalizedEmail)
        }

        var groupingKeys: [String: String] = [:]
        for normalizedEmail in uniqueNormalizedEmails {
            if let contactIdentifier = await contactsResolver.lookup(email: normalizedEmail)?.contactIdentifier,
               !contactIdentifier.isEmpty {
                groupingKeys[normalizedEmail] = "contact:\(contactIdentifier)"
            } else {
                groupingKeys[normalizedEmail] = "email:\(normalizedEmail)"
            }
        }

        return groupingKeys
    }

    /// Resolves display-ready participant records, deduplicating emails that belong to
    /// the same address book contact.
    func resolveParticipants(for emails: [String]) async -> [ParticipantLoader.ResolvedParticipant] {
        await resolveParticipants(
            for: emails,
            storedDisplayNamesByEmail: [:],
            headerDisplayNamesByEmail: [:]
        )
    }

    func resolveParticipants(
        for emails: [String],
        storedDisplayNamesByEmail: [String: String],
        headerDisplayNamesByEmail: [String: String]
    ) async -> [ParticipantLoader.ResolvedParticipant] {
        await walkParticipants(
            emails,
            storedDisplayNamesByEmail: storedDisplayNamesByEmail,
            headerDisplayNamesByEmail: headerDisplayNamesByEmail,
            until: { _, _ in false }
        ).resolved
    }

    /// Resolves `emails` in order, one Contacts lookup each, deduplicating by contact, until
    /// `isComplete` says the participants resolved so far (and how many have a real name) are
    /// enough. `walkedCount` is how many of `emails` were taken, the skipped ones included.
    /// It never stops for cancellation: a rollup's result is kept.
    private func walkParticipants(
        _ emails: [String],
        storedDisplayNamesByEmail: [String: String],
        headerDisplayNamesByEmail: [String: String],
        until isComplete: (_ resolved: [ParticipantLoader.ResolvedParticipant], _ realNameCount: Int) -> Bool
    ) async -> (resolved: [ParticipantLoader.ResolvedParticipant], walkedCount: Int) {
        guard !emails.isEmpty else { return ([], 0) }

        await prefetchNamesIfNeeded(for: emails)

        var resolvedParticipants: [ParticipantLoader.ResolvedParticipant] = []
        var seenParticipantKeys = Set<String>()
        var realNameCount = 0
        var walkedCount = 0

        for email in emails {
            if isComplete(resolvedParticipants, realNameCount) { break }
            walkedCount += 1

            let normalizedEmail = EmailNormalizer.normalize(email)
            guard !normalizedEmail.isEmpty else { continue }

            let match = await contactsResolver.lookup(email: email)
            let participantKey = Self.participantKey(
                contactIdentifier: match?.contactIdentifier,
                normalizedEmail: normalizedEmail
            )

            guard seenParticipantKeys.insert(participantKey).inserted else { continue }

            let resolvedDisplayName = await resolveDisplayName(
                for: email,
                match: match,
                storedDisplayName: storedDisplayNamesByEmail[normalizedEmail],
                headerDisplayName: headerDisplayNamesByEmail[normalizedEmail]
            )
            if resolvedDisplayName.isReal {
                realNameCount += 1
            }
            resolvedParticipants.append(
                ParticipantLoader.ResolvedParticipant(
                    email: email,
                    displayName: resolvedDisplayName.name,
                    isRealDisplayName: resolvedDisplayName.isReal,
                    contactIdentifier: match?.contactIdentifier
                )
            )
        }

        return (resolvedParticipants, walkedCount)
    }

    /// What makes two addresses one participant: the address-book contact that lists both,
    /// or else the address itself.
    static func participantKey(contactIdentifier: String?, normalizedEmail: String) -> String {
        if let contactIdentifier, !contactIdentifier.isEmpty {
            return "contact:\(contactIdentifier)"
        }
        return "email:\(normalizedEmail)"
    }

    /// `resolveParticipants(for:storedDisplayNamesByEmail:headerDisplayNamesByEmail:)` for a
    /// list that can be long, handed over as it grows. The addresses are resolved
    /// `batchSize` at a time, and after each batch but the last `onProgress` is given
    /// everyone resolved so far, in the order of `emails`. The return value is everyone.
    ///
    /// For the Participants sheets: the one a mailing list's header opens, which lists every
    /// address that has written to the list, and a group's, which lists its participants.
    /// Each address is asked of Contacts, one after another (`ContactsResolver.lookup` is an
    /// actor's), so a list with hundreds of senders, or a group with hundreds of To and Cc
    /// addresses, opened a sheet that stayed empty until the last of them was answered. The
    /// whole list takes as long as it did; its first rows no longer wait for its last.
    ///
    /// An address of a contact that an earlier batch already listed is left out, as it is
    /// inside one batch.
    ///
    /// Once the calling task is cancelled no further batch is started, and what was
    /// resolved is returned: only the caller knows the list is no longer wanted. So this is
    /// not for a result that is kept, such as a row's rollup.
    func resolveParticipants(
        for emails: [String],
        storedDisplayNamesByEmail: [String: String],
        headerDisplayNamesByEmail: [String: String],
        inBatchesOf batchSize: Int,
        onProgress: ([ParticipantLoader.ResolvedParticipant]) -> Void
    ) async -> [ParticipantLoader.ResolvedParticipant] {
        let batchSize = max(batchSize, 1)
        var resolvedParticipants: [ParticipantLoader.ResolvedParticipant] = []
        var seenParticipantKeys = Set<String>()
        var batchStart = emails.startIndex

        while batchStart < emails.endIndex, !Task.isCancelled {
            let batchEnd = min(batchStart + batchSize, emails.endIndex)
            let batch = await resolveParticipants(
                for: Array(emails[batchStart..<batchEnd]),
                storedDisplayNamesByEmail: storedDisplayNamesByEmail,
                headerDisplayNamesByEmail: headerDisplayNamesByEmail
            )
            batchStart = batchEnd

            for participant in batch {
                let participantKey = Self.participantKey(
                    contactIdentifier: participant.contactIdentifier,
                    normalizedEmail: EmailNormalizer.normalize(participant.email)
                )
                if seenParticipantKeys.insert(participantKey).inserted {
                    resolvedParticipants.append(participant)
                }
            }

            // The last batch is the return value.
            if batchStart < emails.endIndex {
                onProgress(resolvedParticipants)
            }
        }

        return resolvedParticipants
    }

    /// The most addresses a rollup of a group larger than this asks Contacts about. A group
    /// within it is resolved whole, as before; see `buildParticipantInfo`.
    nonisolated static let rollupWalkLimit = 25

    /// A conversation's rollup: its first `maxParticipants` participants for the avatars, the
    /// first `maxParticipants` real names for the title, and how many people it has.
    ///
    /// A group of up to `rollupWalkLimit` addresses is resolved whole. A larger one is walked
    /// in `emails`' order (`ConversationParticipantExtractor.participantsInDisplayOrder`) only
    /// until `maxParticipants` people with `maxParticipants` real names are resolved, and never
    /// past `rollupWalkLimit` addresses; its count is the people walked plus the addresses not
    /// walked. Resolved whole, a group of hundreds of To and Cc addresses made one Contacts
    /// lookup after another for each of them to draw four avatars, while its row and its chat
    /// showed the stored title (architecture review 2026-11, gap-message-shape-extremes#2).
    ///
    /// A walked address of a contact already resolved counts once, where the walk passes it:
    /// it is taken, so it is not among the addresses not walked.
    ///
    /// HONEST SCOPE, a large group's rollup is approximate in three ways:
    /// - An address not walked that belongs to a contact already counted is counted again, so
    ///   the count can be a little high, and a group of more than `rollupWalkLimit` addresses
    ///   that all belong to one contact counts more than one person.
    /// - Where most of the walked addresses belong to one contact, the avatars and the names
    ///   shrink with the count: 35 addresses whose first 25 are on one card draw one avatar
    ///   and title the row "Card +10".
    /// - A real name past the `rollupWalkLimit`th address is not read: a group of 49 whose only
    ///   names are its 24th, 25th and 30th is titled "Name024, Name025 +47", where the whole
    ///   resolve titled it "Name024, Name025, Name030 +46".
    /// Nothing here stops for cancellation, which would cache a short rollup.
    func buildParticipantInfo(
        emails: [String],
        storedDisplayNamesByEmail: [String: String],
        headerDisplayNamesByEmail: [String: String],
        fallbackDisplayName: String?,
        maxParticipants: Int,
        includePhotos: Bool
    ) async -> ParticipantLoader.ParticipantInfo {
        let resolvedParticipants: [ParticipantLoader.ResolvedParticipant]
        let unwalkedAddressCount: Int
        if emails.count > Self.rollupWalkLimit {
            let walk = await walkParticipants(
                Array(emails.prefix(Self.rollupWalkLimit)),
                storedDisplayNamesByEmail: storedDisplayNamesByEmail,
                headerDisplayNamesByEmail: headerDisplayNamesByEmail,
                // Every name is a resolved participant's, so this is also `maxParticipants`
                // people resolved.
                until: { _, realNameCount in realNameCount >= maxParticipants }
            )
            resolvedParticipants = walk.resolved
            unwalkedAddressCount = emails.count - walk.walkedCount
        } else {
            resolvedParticipants = await resolveParticipants(
                for: emails,
                storedDisplayNamesByEmail: storedDisplayNamesByEmail,
                headerDisplayNamesByEmail: headerDisplayNamesByEmail
            )
            unwalkedAddressCount = 0
        }
        let totalUniqueParticipants = resolvedParticipants.count + unwalkedAddressCount
        let topParticipants = Array(resolvedParticipants.prefix(maxParticipants))
        let displayNames = Array(resolvedParticipants.compactMap { participant in
            participant.isRealDisplayName ? participant.displayName : nil
        }.prefix(maxParticipants))
        let topParticipantEmails = topParticipants.map(\.email)
        let avatarDisplayNames = topParticipants.map(\.displayName)
        let formattedName = PersonDisplayNameResolver.rowDisplayName(
            realNames: displayNames,
            totalParticipantCount: totalUniqueParticipants,
            fallback: fallbackDisplayName,
            participantEmails: emails
        )
        let avatarPhotos = includePhotos ? await loadPhotoSlots(for: topParticipantEmails).photos : []
        let photos = avatarPhotos.compactMap { $0 }

        return ParticipantLoader.ParticipantInfo(
            emails: topParticipantEmails,
            displayNames: displayNames,
            photos: photos,
            formattedDisplayName: formattedName,
            totalUniqueParticipants: totalUniqueParticipants,
            avatarDisplayNames: avatarDisplayNames,
            avatarPhotos: avatarPhotos
        )
    }

    /// A rollup with its photos, and the photo resolver's account generation they were read in,
    /// which the rollup cache keeps to read them there again instead of keeping their bytes
    /// (`ParticipantRollupCache`). The generation is nil where they were not read from the
    /// photo resolver (an injected `photoLoader`) or it was closed.
    struct PhotoUpgrade {
        let info: ParticipantLoader.ParticipantInfo
        let photoResolverGeneration: ParticipantCacheAccountGenerationToken?
    }

    func upgradeParticipantInfoWithPhotos(_ baseInfo: ParticipantLoader.ParticipantInfo) async -> PhotoUpgrade {
        guard !baseInfo.emails.isEmpty else {
            return PhotoUpgrade(info: baseInfo, photoResolverGeneration: nil)
        }
        let photoSlots = await loadPhotoSlots(for: baseInfo.emails)

        return PhotoUpgrade(
            info: ParticipantLoader.ParticipantInfo(
                emails: baseInfo.emails,
                displayNames: baseInfo.displayNames,
                photos: photoSlots.photos.compactMap { $0 },
                formattedDisplayName: baseInfo.formattedDisplayName,
                totalUniqueParticipants: baseInfo.totalUniqueParticipants,
                avatarDisplayNames: baseInfo.avatarDisplayNames,
                avatarPhotos: photoSlots.photos
            ),
            photoResolverGeneration: photoSlots.generation
        )
    }

    private func prefetchNamesIfNeeded(for emails: [String]) async {
        if let prefetchDisplayNames {
            await prefetchDisplayNames(emails)
            return
        }

        // Prefetch all emails - the cache will filter internally
        await personCache.prefetch(emails: emails)
    }

    private func resolveDisplayName(
        for email: String,
        match: ContactMatch?,
        storedDisplayName: String?,
        headerDisplayName: String?
    ) async -> (name: String, isReal: Bool) {
        let resolvedFromSnapshot = PersonDisplayNameResolver.participantDisplayName(
            email: email,
            contactDisplayName: match?.displayName,
            headerDisplayName: headerDisplayName,
            storedDisplayName: storedDisplayName
        )
        if resolvedFromSnapshot.isReal {
            return resolvedFromSnapshot
        }

        let cachedName: String?
        if let cachedDisplayNameProvider {
            cachedName = await cachedDisplayNameProvider(email)
        } else {
            cachedName = await personCache.getCachedDisplayName(for: email)
        }

        let resolvedFromCache = PersonDisplayNameResolver.participantDisplayName(
            email: email,
            contactDisplayName: nil,
            headerDisplayName: nil,
            storedDisplayName: cachedName
        )
        if resolvedFromCache.isReal {
            return resolvedFromCache
        }

        return resolvedFromSnapshot
    }

    /// One photo per address of `emails`, nil where it has none, and the photo resolver's
    /// generation they were read in (nil from an injected `photoLoader`).
    private func loadPhotoSlots(
        for emails: [String]
    ) async -> (photos: [ProfilePhoto?], generation: ParticipantCacheAccountGenerationToken?) {
        if let photoLoader {
            let loadedPhotos = await photoLoader(emails)
            let photos = emails.indices.map { index in
                index < loadedPhotos.count ? loadedPhotos[index] : nil
            }
            return (photos, nil)
        }

        let photoResults = await photoResolver.resolvePhotos(for: emails)
        let photos = emails.map { email in
            photoResults.photos[EmailNormalizer.normalize(email)]
        }
        return (photos, photoResults.generation)
    }
}
