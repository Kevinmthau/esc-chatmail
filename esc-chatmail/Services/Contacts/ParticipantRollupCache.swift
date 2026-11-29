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
        /// included (a change to any of them evicts it), in the tracker's form
        /// (`ParticipantRollupDependencyTracker.normalizedUniqueEmails(from:)`), worked out
        /// once at the store for the fingerprint each lookup takes.
        let normalizedSourceEmails: [String]
        let dependencyFingerprint: ParticipantRollupDependencyFingerprint
        let baseInfo: ParticipantLoader.ParticipantInfo
        var photoInfo: ParticipantLoader.ParticipantInfo?
        let cachedAt: Date
        var lastAccessedAt: Date

        func isExpired(now: Date, ttl: TimeInterval) -> Bool {
            now.timeIntervalSince(cachedAt) > ttl
        }

        func participantInfo(includePhotos: Bool) -> ParticipantLoader.ParticipantInfo? {
            includePhotos ? photoInfo : baseInfo
        }
    }

    private let rollupDependencyTracker: any ParticipantRollupDependencyTracking
    private let participantRollupCacheTTL: TimeInterval
    private let maxParticipantRollupCacheEntries: Int
    private var participantRollupCache: [ParticipantRollupCacheKey: CachedParticipantRollup] = [:]

    init(
        rollupDependencyTracker: any ParticipantRollupDependencyTracking,
        participantRollupCacheTTL: TimeInterval,
        maxParticipantRollupCacheEntries: Int
    ) {
        self.rollupDependencyTracker = rollupDependencyTracker
        self.participantRollupCacheTTL = participantRollupCacheTTL
        self.maxParticipantRollupCacheEntries = maxParticipantRollupCacheEntries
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
        upgrade: (ParticipantLoader.ParticipantInfo) async -> ParticipantLoader.ParticipantInfo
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

        if let photoInfo = cachedRollup.photoInfo {
            return photoInfo
        }

        let upgradedInfo = await upgrade(cachedRollup.baseInfo)
        let now = Date()

        // Stored again under the fingerprint the entry was validated with, not a new one: an
        // invalidation during the upgrade then evicts it at the next lookup.
        participantRollupCache[cacheKey] = CachedParticipantRollup(
            token: cachedRollup.token,
            normalizedSourceEmails: cachedRollup.normalizedSourceEmails,
            dependencyFingerprint: cachedRollup.dependencyFingerprint,
            baseInfo: cachedRollup.baseInfo,
            photoInfo: cacheablePhotoInfo(from: upgradedInfo),
            cachedAt: cachedRollup.cachedAt,
            lastAccessedAt: now
        )

        return upgradedInfo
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
        fullInfo: ParticipantLoader.ParticipantInfo?,
        since dependencyMark: ParticipantRollupDependencyMark
    ) {
        // The check and the fingerprint the entry records, in one call: taken apart, an
        // invalidation from another thread between them was not refused, and the entry
        // recorded the fingerprint after it over a read from before it.
        guard let dependencyFingerprint = rollupDependencyTracker.fingerprint(
            for: sourceEmails,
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
            normalizedSourceEmails: ParticipantRollupDependencyTracker.normalizedUniqueEmails(from: sourceEmails),
            dependencyFingerprint: dependencyFingerprint,
            baseInfo: baseInfo,
            photoInfo: cacheablePhotoInfo(from: fullInfo),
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
        cachedParticipantRollup(
            for: cacheKey,
            token: token,
            evictOnTokenMismatch: evictOnTokenMismatch
        )?.participantInfo(includePhotos: includePhotos)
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

        let currentFingerprint = rollupDependencyTracker.fingerprint(
            forNormalizedUniqueEmails: entry.normalizedSourceEmails
        )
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

    private func cacheablePhotoInfo(from participantInfo: ParticipantLoader.ParticipantInfo?) -> ParticipantLoader.ParticipantInfo? {
        guard let participantInfo else {
            return nil
        }

        // Keep raw avatar bytes in ProfilePhotoResolver's bounded cache, not this rollup dictionary.
        guard participantInfo.photos.allSatisfy({ $0.imageData == nil }) else {
            return nil
        }

        return participantInfo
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
