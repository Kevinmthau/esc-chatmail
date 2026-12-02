import Foundation
import CoreData

/// In-memory rollup cache for resolved `ParticipantLoader.ParticipantInfo`,
/// keyed by conversation + current user + participant count and validated by a
/// content token plus a dependency fingerprint (so contact/name changes evict
/// stale entries). Holds an LRU bound and a TTL, and supports upgrading a cached
/// photo-free base rollup with photos on demand.
///
/// Two things keep an entry from holding a name from before a change as current
/// (architecture review 2026-11, gap-change-propagation-pipeline#4). A load stores
/// nothing when its sources were invalidated after the mark it took before it read
/// anything (`cacheParticipantInfo(…since:)`): the fingerprint is taken at the store,
/// after the load's awaited reads, so a load that read the old name and stored after the
/// change's invalidations recorded that name under the new fingerprint. The check and the
/// fingerprint the entry records are one call (`fingerprint(for:ifUnchangedSince:)`),
/// because invalidations come from other threads and one between two calls was not
/// refused. And the token carries the participants' display-name fingerprint the load
/// read (`ConversationSnapshot.participantDisplayNameFingerprint(of:)`), which a lookup
/// that knows the current one passes: the tracker is bumped before the save and by
/// `CacheCoordinator` after it, neither ordered against the view context's merge, so
/// a load could still read the old name after the last bump, and only the merge's
/// own change to the name tells that entry apart.
///
/// An entry keeps no photo's bytes, and still answers a row whose participants have photos
/// (architecture review 2026-11, conversation-list-ui#1). Photos that carry no bytes, or no
/// photos at all, are kept as they are. Photos with their bytes, which is every photo
/// the photo resolver makes, are kept as which address fills each avatar slot and the photo
/// resolver's account generation they were read in (`PhotoSlots`), and each lookup reads them
/// again from that resolver's memory (`ProfilePhotoResolver.cachedPhoto(forEmail:capturedIn:)`).
/// A photo it no longer holds, or a generation closed since, is a miss, and the load that
/// follows reads the photos again. Until 2026-12-02 such an entry kept no photos at all, so a
/// row with a contact photo missed at every appearance and loaded again; keeping the bytes
/// here instead would keep them in up to 600 entries after the photo resolver let them go,
/// after a memory warning and after a sign-out, since entries leave only lazily (9d822c79).
///
/// Extracted from `ParticipantLoader` so the caching policy lives in one focused,
/// independently testable unit. The dependency tracker and the TTL / max-entries
/// limits are injected; the photo upgrade is supplied as a closure by the loader
/// (which still owns photo resolution). `@MainActor`, matching the loader, so the
/// mutable dictionary needs no additional locking.
@MainActor
final class ParticipantRollupCache {
    private struct ParticipantRollupCacheKey: Hashable {
        let conversationObjectID: NSManagedObjectID
        let currentUserEmail: String
        let maxParticipants: Int
    }

    private struct ParticipantRollupCacheToken: Equatable {
        let participantHash: String
        let fallbackDisplayName: String?
        let headerDisplayNamesByEmail: [String: String]?
        /// The participants' display-name fingerprint, as `ConversationSnapshot` records it.
        /// Always set on a stored entry; nil in a lookup that does not know it, which then
        /// matches any.
        let participantDisplayNameFingerprint: String?
    }

    private struct CachedParticipantRollup {
        let token: ParticipantRollupCacheToken
        /// Every address the entry was built from, the ones a capped walk did not resolve
        /// included (a change to any of them evicts it), in the tracker's form, worked out
        /// once at the store for the fingerprint each lookup takes.
        let dependencyEmails: ParticipantRollupDependencyEmails
        let dependencyFingerprint: ParticipantRollupDependencyFingerprint
        let baseInfo: ParticipantLoader.ParticipantInfo
        var photos: CachedPhotos?
        let cachedAt: Date
        var lastAccessedAt: Date

        func isExpired(now: Date, ttl: TimeInterval) -> Bool {
            now.timeIntervalSince(cachedAt) > ttl
        }
    }

    /// An entry's photo rollup, which never holds a photo's bytes (`cacheablePhotos(from:)`).
    private enum CachedPhotos {
        /// Photos that carry no bytes, or none at all: the rollup as it was.
        case kept(ParticipantLoader.ParticipantInfo)
        /// Photos with their bytes, read again from the photo resolver at each lookup.
        case heldByPhotoResolver(PhotoSlots)
    }

    /// Which address fills each avatar slot of an entry's photo rollup, and the photo
    /// resolver's account generation its photos were read in.
    private struct PhotoSlots {
        /// One per avatar slot of the entry's base rollup (`ParticipantInfo.avatarPhotos`, in
        /// the order of its `emails`): the address whose photo filled it, nil where it had none.
        let emails: [String?]
        let generation: ParticipantCacheAccountGenerationToken

        /// The base rollup with these photos read again from `photoResolver`, or nil where any
        /// of them is gone: never the rollup with a photo missing, which a row would draw as
        /// initials and keep, since a hit starts no load.
        func refilled(
            _ baseInfo: ParticipantLoader.ParticipantInfo,
            from photoResolver: ProfilePhotoResolver
        ) -> ParticipantLoader.ParticipantInfo? {
            guard emails.count == baseInfo.emails.count else { return nil }
            var avatarPhotos: [ProfilePhoto?] = []
            avatarPhotos.reserveCapacity(emails.count)
            for email in emails {
                guard let email else {
                    avatarPhotos.append(nil)
                    continue
                }
                guard let photo = photoResolver.cachedPhoto(forEmail: email, capturedIn: generation) else {
                    return nil
                }
                avatarPhotos.append(photo)
            }

            return ParticipantLoader.ParticipantInfo(
                emails: baseInfo.emails,
                displayNames: baseInfo.displayNames,
                photos: avatarPhotos.compactMap { $0 },
                formattedDisplayName: baseInfo.formattedDisplayName,
                totalUniqueParticipants: baseInfo.totalUniqueParticipants,
                avatarDisplayNames: baseInfo.avatarDisplayNames,
                avatarPhotos: avatarPhotos
            )
        }
    }

    private let rollupDependencyTracker: any ParticipantRollupDependencyTracking
    private let participantRollupCacheTTL: TimeInterval
    private let maxParticipantRollupCacheEntries: Int
    /// Where an entry's photos with bytes are read again (`PhotoSlots`): the resolver the
    /// loader reads them from.
    private let photoResolver: ProfilePhotoResolver
    private var participantRollupCache: [ParticipantRollupCacheKey: CachedParticipantRollup] = [:]

    init(
        rollupDependencyTracker: any ParticipantRollupDependencyTracking,
        participantRollupCacheTTL: TimeInterval,
        maxParticipantRollupCacheEntries: Int,
        photoResolver: ProfilePhotoResolver = .shared
    ) {
        self.rollupDependencyTracker = rollupDependencyTracker
        self.participantRollupCacheTTL = participantRollupCacheTTL
        self.maxParticipantRollupCacheEntries = maxParticipantRollupCacheEntries
        self.photoResolver = photoResolver
    }

    /// The mark a load takes before it reads anything, for its `cacheParticipantInfo(…since:)`.
    func dependencyMark() -> ParticipantRollupDependencyMark {
        rollupDependencyTracker.mark()
    }

    func cachedParticipantInfo(
        conversationObjectID: NSManagedObjectID,
        participantHash: String?,
        currentUserEmail: String,
        maxParticipants: Int = 4,
        fallbackDisplayName: String? = nil,
        includePhotos: Bool = true,
        headerDisplayNamesByEmail: [String: String]? = nil,
        participantDisplayNameFingerprint: String? = nil,
        evictOnTokenMismatch: Bool = false
    ) -> ParticipantLoader.ParticipantInfo? {
        guard let token = makeCacheToken(
            participantHash: participantHash,
            sourceEmails: nil,
            fallbackDisplayName: fallbackDisplayName,
            headerDisplayNamesByEmail: headerDisplayNamesByEmail,
            participantDisplayNameFingerprint: participantDisplayNameFingerprint
        ) else {
            return nil
        }

        let cacheKey = makeCacheKey(
            conversationObjectID: conversationObjectID,
            currentUserEmail: currentUserEmail,
            maxParticipants: maxParticipants
        )

        return cachedParticipantInfo(
            for: cacheKey,
            token: token,
            includePhotos: includePhotos,
            evictOnTokenMismatch: evictOnTokenMismatch
        )
    }

    func upgradeCachedBaseParticipantInfoWithPhotos(
        conversationObjectID: NSManagedObjectID,
        participantHash: String?,
        currentUserEmail: String,
        maxParticipants: Int,
        fallbackDisplayName: String?,
        headerDisplayNamesByEmail: [String: String]? = nil,
        participantDisplayNameFingerprint: String? = nil,
        evictOnTokenMismatch: Bool = false,
        upgrade: (ParticipantLoader.ParticipantInfo) async -> ParticipantInfoResolver.PhotoUpgrade
    ) async -> ParticipantLoader.ParticipantInfo? {
        guard let token = makeCacheToken(
            participantHash: participantHash,
            sourceEmails: nil,
            fallbackDisplayName: fallbackDisplayName,
            headerDisplayNamesByEmail: headerDisplayNamesByEmail,
            participantDisplayNameFingerprint: participantDisplayNameFingerprint
        ) else {
            return nil
        }

        let cacheKey = makeCacheKey(
            conversationObjectID: conversationObjectID,
            currentUserEmail: currentUserEmail,
            maxParticipants: maxParticipants
        )

        guard let cachedRollup = cachedParticipantRollup(
            for: cacheKey,
            token: token,
            evictOnTokenMismatch: evictOnTokenMismatch
        ) else {
            return nil
        }

        // Photos read again where the entry has them; where one is gone, read them all anew.
        if let cachedPhotoInfo = photoInfo(of: cachedRollup) {
            return cachedPhotoInfo
        }

        let upgraded = await upgrade(cachedRollup.baseInfo)
        let now = Date()

        // Stored again under the fingerprint the entry was validated with, not a new one: an
        // invalidation during the upgrade then evicts it at the next lookup.
        participantRollupCache[cacheKey] = CachedParticipantRollup(
            token: cachedRollup.token,
            dependencyEmails: cachedRollup.dependencyEmails,
            dependencyFingerprint: cachedRollup.dependencyFingerprint,
            baseInfo: cachedRollup.baseInfo,
            photos: cacheablePhotos(from: upgraded),
            cachedAt: cachedRollup.cachedAt,
            lastAccessedAt: now
        )

        return upgraded.info
    }

    /// Stores a load's result, unless one of its sources was invalidated after `dependencyMark`,
    /// which the load took before it read anything. The caller has its result either way.
    func cacheParticipantInfo(
        conversationObjectID: NSManagedObjectID,
        participantHash: String?,
        currentUserEmail: String,
        maxParticipants: Int,
        fallbackDisplayName: String?,
        sourceEmails: [String],
        headerDisplayNamesByEmail: [String: String] = [:],
        participantDisplayNameFingerprint: String,
        baseInfo: ParticipantLoader.ParticipantInfo,
        fullInfo: ParticipantInfoResolver.PhotoUpgrade?,
        since dependencyMark: ParticipantRollupDependencyMark
    ) {
        // The check and the fingerprint the entry records, in one call: taken apart, an
        // invalidation from another thread between them was not refused, and the entry
        // recorded the fingerprint after it over a read from before it.
        // Normalized once, for the check and for every lookup's fingerprint.
        let dependencyEmails = ParticipantRollupDependencyEmails(sourceEmails)
        guard let dependencyFingerprint = rollupDependencyTracker.fingerprint(
            for: dependencyEmails,
            ifUnchangedSince: dependencyMark
        ) else {
            return
        }

        guard let token = makeCacheToken(
            participantHash: participantHash,
            sourceEmails: sourceEmails,
            fallbackDisplayName: fallbackDisplayName,
            headerDisplayNamesByEmail: headerDisplayNamesByEmail,
            participantDisplayNameFingerprint: participantDisplayNameFingerprint
        ) else {
            return
        }

        let cacheKey = makeCacheKey(
            conversationObjectID: conversationObjectID,
            currentUserEmail: currentUserEmail,
            maxParticipants: maxParticipants
        )
        let now = Date()

        participantRollupCache[cacheKey] = CachedParticipantRollup(
            token: token,
            dependencyEmails: dependencyEmails,
            dependencyFingerprint: dependencyFingerprint,
            baseInfo: baseInfo,
            photos: cacheablePhotos(from: fullInfo),
            cachedAt: now,
            lastAccessedAt: now
        )

        trimParticipantRollupCacheIfNeeded()
    }

    private func cachedParticipantInfo(
        for cacheKey: ParticipantRollupCacheKey,
        token: ParticipantRollupCacheToken,
        includePhotos: Bool,
        evictOnTokenMismatch: Bool
    ) -> ParticipantLoader.ParticipantInfo? {
        guard let entry = cachedParticipantRollup(
            for: cacheKey,
            token: token,
            evictOnTokenMismatch: evictOnTokenMismatch
        ) else {
            return nil
        }

        return includePhotos ? photoInfo(of: entry) : entry.baseInfo
    }

    /// The entry's photo rollup, its photos read again where they carry bytes: nil where it has
    /// none, or one of them is gone (`PhotoSlots.refilled`). A miss here leaves the entry, whose
    /// base rollup still holds; the load that follows upgrades it.
    private func photoInfo(of entry: CachedParticipantRollup) -> ParticipantLoader.ParticipantInfo? {
        switch entry.photos {
        case .kept(let keptInfo):
            return keptInfo
        case .heldByPhotoResolver(let slots):
            return slots.refilled(entry.baseInfo, from: photoResolver)
        case nil:
            return nil
        }
    }

    private func cachedParticipantRollup(
        for cacheKey: ParticipantRollupCacheKey,
        token: ParticipantRollupCacheToken,
        evictOnTokenMismatch: Bool
    ) -> CachedParticipantRollup? {
        guard var entry = participantRollupCache[cacheKey] else {
            return nil
        }

        let now = Date()
        guard !entry.isExpired(now: now, ttl: participantRollupCacheTTL) else {
            participantRollupCache.removeValue(forKey: cacheKey)
            return nil
        }

        guard cacheTokensMatch(entry.token, requestToken: token) else {
            if evictOnTokenMismatch {
                participantRollupCache.removeValue(forKey: cacheKey)
            }
            return nil
        }

        let currentFingerprint = rollupDependencyTracker.fingerprint(for: entry.dependencyEmails)
        guard currentFingerprint == entry.dependencyFingerprint else {
            participantRollupCache.removeValue(forKey: cacheKey)
            return nil
        }

        entry.lastAccessedAt = now
        participantRollupCache[cacheKey] = entry
        return entry
    }

    private func makeCacheKey(
        conversationObjectID: NSManagedObjectID,
        currentUserEmail: String,
        maxParticipants: Int
    ) -> ParticipantRollupCacheKey {
        ParticipantRollupCacheKey(
            conversationObjectID: conversationObjectID,
            currentUserEmail: EmailNormalizer.normalize(currentUserEmail),
            maxParticipants: maxParticipants
        )
    }

    private func makeCacheToken(
        participantHash: String?,
        sourceEmails: [String]?,
        fallbackDisplayName: String?,
        headerDisplayNamesByEmail: [String: String]?,
        participantDisplayNameFingerprint: String?
    ) -> ParticipantRollupCacheToken? {
        let trimmedParticipantHash = participantHash?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveParticipantHash: String?

        if let trimmedParticipantHash, !trimmedParticipantHash.isEmpty {
            effectiveParticipantHash = trimmedParticipantHash
        } else if let sourceEmails {
            let normalizedEmails = sourceEmails
                .map(EmailNormalizer.normalize)
                .filter { !$0.isEmpty }
            effectiveParticipantHash = calculateParticipantHash(from: normalizedEmails)
        } else {
            effectiveParticipantHash = nil
        }

        guard let effectiveParticipantHash, !effectiveParticipantHash.isEmpty else {
            return nil
        }

        return ParticipantRollupCacheToken(
            participantHash: effectiveParticipantHash,
            fallbackDisplayName: fallbackDisplayName,
            headerDisplayNamesByEmail: headerDisplayNamesByEmail.map(Self.cacheHeaderDisplayNamesByEmail),
            participantDisplayNameFingerprint: participantDisplayNameFingerprint
        )
    }

    private func cacheTokensMatch(
        _ cachedToken: ParticipantRollupCacheToken,
        requestToken: ParticipantRollupCacheToken
    ) -> Bool {
        guard cachedToken.participantHash == requestToken.participantHash,
              cachedToken.fallbackDisplayName == requestToken.fallbackDisplayName else {
            return false
        }

        if let requestFingerprint = requestToken.participantDisplayNameFingerprint,
           requestFingerprint != cachedToken.participantDisplayNameFingerprint {
            return false
        }

        guard let requestHeaderDisplayNames = requestToken.headerDisplayNamesByEmail else {
            return true
        }

        return cachedToken.headerDisplayNamesByEmail == requestHeaderDisplayNames
    }

    private static func cacheHeaderDisplayNamesByEmail(_ displayNamesByEmail: [String: String]) -> [String: String] {
        var result: [String: String] = [:]

        for (email, displayName) in displayNamesByEmail {
            let normalizedEmail = EmailNormalizer.normalize(email)
            guard !normalizedEmail.isEmpty,
                  let sanitizedDisplayName = PersonDisplayNameResolver.sanitizedExplicitDisplayName(
                    displayName,
                    forEmail: normalizedEmail
                  ) else {
                continue
            }

            if EmailNormalizer.isBetterDisplayName(
                sanitizedDisplayName,
                than: result[normalizedEmail],
                forEmail: normalizedEmail
            ) {
                result[normalizedEmail] = sanitizedDisplayName
            }
        }

        return result
    }

    /// What an entry keeps of a photo rollup. Raw avatar bytes stay in ProfilePhotoResolver's
    /// bounded cache, never in this dictionary: photos with bytes are kept as the addresses that
    /// fill their slots, and only where they were read from the resolver this cache reads, in a
    /// generation it can check. Photos from anywhere else (an injected `photoLoader`) are kept
    /// nowhere, and such a rollup misses as before.
    private func cacheablePhotos(from upgrade: ParticipantInfoResolver.PhotoUpgrade?) -> CachedPhotos? {
        guard let upgrade else {
            return nil
        }

        let participantInfo = upgrade.info
        if participantInfo.photos.allSatisfy({ $0.imageData == nil }) {
            return .kept(participantInfo)
        }

        guard let generation = upgrade.photoResolverGeneration,
              participantInfo.avatarPhotos.count == participantInfo.emails.count else {
            return nil
        }

        let slotEmails: [String?] = zip(participantInfo.emails, participantInfo.avatarPhotos).map { email, photo in
            photo == nil ? nil : email
        }
        return .heldByPhotoResolver(PhotoSlots(emails: slotEmails, generation: generation))
    }

    private func trimParticipantRollupCacheIfNeeded() {
        guard participantRollupCache.count > maxParticipantRollupCacheEntries else {
            return
        }

        let entriesByAge = participantRollupCache.sorted { lhs, rhs in
            lhs.value.lastAccessedAt < rhs.value.lastAccessedAt
        }
        let overflowCount = participantRollupCache.count - maxParticipantRollupCacheEntries

        for (cacheKey, _) in entriesByAge.prefix(overflowCount) {
            participantRollupCache.removeValue(forKey: cacheKey)
        }
    }
}
