import Foundation
import Contacts
#if canImport(UIKit)
import UIKit
#endif

/// Owns the app's single deliberate Contacts permission request and reacts to
/// authorization changes from any source (this prompt, the contacts filter
/// toggle, the Settings app), and reacts to a change in Contacts itself for
/// every screen. The open chat and the Participants sheet still also clear the
/// resolver and `PersonCache` on each `CNContactStoreDidChange` themselves,
/// undebounced, until they listen to `.personDisplayInfoDidChange` instead
/// (contacts-person#4's branch moves them).
///
/// Resolution lookups never present the permission dialog themselves
/// (`ContactsResolver.ensureAuthorization` fails fast on `.notDetermined`), so
/// without this owner the prompt would never appear and rows settled on
/// header-derived names would never pick up address-book names or photos after
/// a grant.
///
/// A change in Contacts (`CNContactStoreDidChange`: a card renamed, a photo
/// added, changed or removed, from the app's own contact sheets, the Contacts
/// app or an iCloud sync) clears the same caches and broadcasts the same change,
/// whatever the authorization status, once the posts have settled
/// (`storeChangeSettle`, about half a second, because a sync or an import posts
/// many in a row). Until 2026-11-28 a store change only asked whether the status
/// had changed, so with access already granted nothing cleared the photo
/// resolver's cache (which keeps misses for 24 hours), and with only the list on
/// screen the resolver's cached match of a renamed contact was asked again by
/// every rollup rebuild, which brought the old name back (architecture review
/// 2026-11, contacts-person#5). Becoming active is not a store change: clearing
/// every cache on every foreground would send every row back to Contacts.
///
/// The settle has no maximum wait: posts that keep coming (an import, an iCloud
/// sync) keep deferring the clear to their end, and nothing is lost, since the
/// clear after the last one covers every change before it. The coordinator is
/// made when the list first appears (`requestAccessOnFirstAuthenticatedLaunchIfNeeded`),
/// so a process a background task launched reacts to no change until then; the
/// rollup tracker's own observer, which is also `AliasManager`'s validity bump,
/// is the one that runs there.
///
/// This adopts nothing: the linked addresses and the self set are adopted only
/// in the sync run's cleanup (`ContactLinkedAddressStore.adopt(_:knownAddresses:)`,
/// from what `readIfNeeded` read before the gate), which observes the change on
/// its own; and the rollup tracker's own observer, which
/// is also `AliasManager`'s validity bump on a background launch with no list,
/// stays where it is.
@MainActor
final class ContactsAuthorizationCoordinator {
    static let shared = ContactsAuthorizationCoordinator()

    private let notificationCenter: NotificationCenter
    private let authorizationStatusProvider: () -> CNAuthorizationStatus
    private let requestAccess: () async -> CNAuthorizationStatus
    private let invalidateResolutionCaches: () async -> Void
    private let invalidateCachesAfterStoreChange: () async -> Void
    private let broadcastDisplayInfoChange: () -> Void
    private let storeChangeSettle: @Sendable () async throws -> Void

    private var lastObservedStatusRawValue: Int
    private var hasRequestedThisLaunch = false
    private var observationTokens: [NSObjectProtocol] = []
    /// The store-change reaction waiting for the posts to settle; a later post
    /// cancels it and waits again.
    private(set) var pendingStoreChange: Task<Void, Never>?

    /// All closure parameters are testing seams; production code uses `shared`.
    /// `storeChangeSettle` is the wait after the last `CNContactStoreDidChange`
    /// before the caches are cleared; it must throw when cancelled.
    /// `invalidateCachesAfterStoreChange` is what a settled change clears; a test that
    /// gives only `invalidateResolutionCaches` has both paths call that one.
    init(
        notificationCenter: NotificationCenter = .default,
        authorizationStatusProvider: @escaping () -> CNAuthorizationStatus = {
            CNContactStore.authorizationStatus(for: .contacts)
        },
        requestAccess: (() async -> CNAuthorizationStatus)? = nil,
        invalidateResolutionCaches: (() async -> Void)? = nil,
        invalidateCachesAfterStoreChange: (() async -> Void)? = nil,
        broadcastDisplayInfoChange: (() -> Void)? = nil,
        storeChangeSettle: @escaping @Sendable () async throws -> Void = {
            try await Task.sleep(nanoseconds: 500_000_000)
        }
    ) {
        self.notificationCenter = notificationCenter
        self.authorizationStatusProvider = authorizationStatusProvider
        self.requestAccess = requestAccess ?? {
            await ContactsResolver.shared.requestAccessIfNeeded()
        }
        self.invalidateResolutionCaches = invalidateResolutionCaches ?? {
            // Names, contact matches, and photos were all resolved (and
            // negative-cached — photos for 24h) without permission; drop them
            // so post-grant lookups reach the address book.
            await ContactsResolver.shared.invalidateAllCache()
            await ProfilePhotoResolver.shared.clearCache()
            await PersonCache.shared.clearCache()
        }
        self.invalidateCachesAfterStoreChange = invalidateCachesAfterStoreChange ?? invalidateResolutionCaches ?? {
            // The resolver's matches, not its misses: its own observer moved its
            // generation when the change was posted, so the misses read before it are
            // already no answer, and a second move dropped the ones read since.
            await ContactsResolver.shared.invalidateMatchesAfterStoreChange()
            await ProfilePhotoResolver.shared.clearCache()
            await PersonCache.shared.clearCache()
        }
        self.broadcastDisplayInfoChange = broadcastDisplayInfoChange ?? {
            PersonDisplayInfoChangeNotification.postAllChanged()
        }
        self.storeChangeSettle = storeChangeSettle
        self.lastObservedStatusRawValue = authorizationStatusProvider().rawValue
        startObservingStatusChanges()
    }

    deinit {
        for token in observationTokens {
            notificationCenter.removeObserver(token)
        }
        pendingStoreChange?.cancel()
    }

    /// Presents the Contacts permission dialog once per install, right after
    /// the conversation list first appears. Safe to call on every appear: the
    /// per-launch guard and the `.notDetermined` check make repeats no-ops.
    func requestAccessOnFirstAuthenticatedLaunchIfNeeded() {
        guard !hasRequestedThisLaunch else { return }
        hasRequestedThisLaunch = true
        guard authorizationStatusProvider() == .notDetermined else { return }

        Task { [weak self] in
            guard let self else { return }
            _ = await self.requestAccess()
            await self.handlePotentialStatusChange()
        }
    }

    /// Re-checks authorization and, when it changed since last observed,
    /// invalidates permission-scoped caches and broadcasts a display-info
    /// change so settled rows re-resolve names and photos.
    func handlePotentialStatusChange() async {
        let status = authorizationStatusProvider()
        guard status.rawValue != lastObservedStatusRawValue else { return }
        lastObservedStatusRawValue = status.rawValue

        await invalidateResolutionCaches()
        broadcastDisplayInfoChange()
    }

    /// Schedules the reaction to a change in Contacts, replacing one still
    /// waiting, so a burst of posts clears the caches once.
    func scheduleContactStoreChange() {
        pendingStoreChange?.cancel()
        pendingStoreChange = Task { [weak self, storeChangeSettle] in
            do {
                try await storeChangeSettle()
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.applyContactStoreChange()
        }
    }

    /// Clears what was resolved from Contacts and broadcasts the change, whatever
    /// the status. The resolver's matches are cleared before anything is
    /// broadcast (`invalidateCachesAfterStoreChange` clears them first): a rebuild
    /// asked for between a bump and the clear would cache the old name again.
    private func applyContactStoreChange() async {
        // A grant through another path also arrives as a store change; recording
        // the status here keeps the next foreground from clearing it all again.
        // The resolver moves its own generation for the new status when it next asks.
        lastObservedStatusRawValue = authorizationStatusProvider().rawValue
        await invalidateCachesAfterStoreChange()
        guard !Task.isCancelled else { return }
        broadcastDisplayInfoChange()
    }

    private func startObservingStatusChanges() {
        // A change in Contacts clears the caches whatever the status; grants via
        // other paths (contacts filter toggle, Settings) surface as one too.
        let storeChangeToken = notificationCenter.addObserver(
            forName: .CNContactStoreDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleContactStoreChange()
            }
        }
        observationTokens.append(storeChangeToken)

        // A foreground only asks whether the status changed (a grant or a
        // withdrawal in Settings while the app was away).
        let activeToken = notificationCenter.addObserver(
            forName: PlatformNotificationNames.applicationDidBecomeActive,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.handlePotentialStatusChange()
            }
        }
        observationTokens.append(activeToken)
    }
}
