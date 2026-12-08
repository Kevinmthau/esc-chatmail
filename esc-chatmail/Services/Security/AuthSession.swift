import CoreData
import Foundation
import GoogleSignIn
import Security
import WebKit
#if canImport(UIKit)
import UIKit
#endif

enum GoogleSignInKeychainPresence: Equatable, Sendable {
    case present
    case absent
    case indeterminate
}

private enum GoogleSignInKeychainProbe {
    /// GoogleSignIn 9 stores its GTMAppAuth session as a generic-password item
    /// with service `auth` and account `OAuth`. Query the raw item's presence
    /// instead of unarchiving it: the SDK's public `hasPreviousSignIn()` drops
    /// keychain and decoding errors into `false`, while either a present item or
    /// an OSStatus failure must remain possibly-live for background scheduling.
    static func currentPresence() -> GoogleSignInKeychainPresence {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: "OAuth",
            kSecAttrService as String: "auth",
            kSecUseDataProtectionKeychain as String: kCFBooleanTrue as Any,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: false
        ]

        switch SecItemCopyMatching(query as CFDictionary, nil) {
        case errSecSuccess:
            return .present
        case errSecItemNotFound:
            return .absent
        default:
            return .indeterminate
        }
    }
}

@MainActor
private final class AuthenticatedGoogleUserBox {
    var user: GIDGoogleUser?
    var restoreOutcome: AuthRestoreOutcome = .retryableFailure
    var didReplaceGoogleSession = false
    var didClearGoogleSession = false
    /// Set where a restore ends retryably with this account's credentials kept.
    var heldFailure: HeldAccount.Failure?
}

private struct InterruptedCleanupResumeResult {
    let outcome: AuthRestoreOutcome
    let shouldSweepBackgroundTasksOnTransitionEnd: Bool
    /// The marker could not be read, so nothing was decided: an account a launch
    /// restore held stays held (`AuthSession.heldAccount`), and its retries go on.
    var keepsExistingHold = false
}

enum AuthRestoreOutcome: Equatable, Sendable {
    case authenticated
    case terminalNoSession
    case retryableFailure

    var isComplete: Bool {
        self != .retryableFailure
    }
}

/// Why `AuthSession.reopenAccountWork(after:)` ended.
///
/// The three refusal causes are **not** interchangeable: they differ in whether
/// retrying can ever succeed and in who else is already handling the failure, so
/// callers must branch on the cause rather than on a bare Boolean.
enum AccountWorkReopenOutcome: Hashable, CaseIterable, Sendable {
    /// Every account-scoped subsystem admits work again.
    case reopened
    /// A reopen step threw — in practice a directory recreation or other file
    /// I/O failure. Nothing is latched, so the identical transition can succeed
    /// on a later attempt.
    case transientFailure
    /// A subsystem refused because work from the closed account is still
    /// outstanding — a drain that already awaited every task it owned did not
    /// clear it (a leaked attachment operation, or an undrained outbound send
    /// reservation). That admission stays closed until the leaked work
    /// unwinds, so repeating this transition is not expected to help. Only
    /// the outbound cause proves no superseding transition exists (the
    /// registry checks transition currency before reporting its latch); the
    /// download cause cannot check, and a sign-out queued mid-reopen behind
    /// it is benign — gate-serialized after, and convergent with, the
    /// restore's credential discard.
    case latchedRefusal
    /// A newer account transition (a queued sign-out) superseded this one. That
    /// transition owns the teardown, including credential cleanup, so this one
    /// must unwind without duplicating its work.
    case supersededByAccountRemoval
}

/// How a session reached `AuthSession.prepareLocalStoreForAuthenticatedAccount`.
enum AuthenticatedAccountEntry: Equatable, Sendable {
    /// The user signed in just now, through Google's sign-in.
    case interactiveSignIn
    /// A launch restored the session of an earlier sign-in.
    case restoredSession
}

struct LocalMailboxStoreInspection: Equatable, Sendable {
    let accountEmails: [String]
    /// A row of an account-scoped entity other than `Account`. Looked for only
    /// when the store has no `Account` row.
    let hasAccountScopedRows: Bool
    /// A body or attachment file on disk. Looked for only when the store has
    /// no `Account` row and no other account-scoped row.
    let hasAccountScopedFiles: Bool

    init(accountEmails: [String], hasAccountScopedRows: Bool, hasAccountScopedFiles: Bool) {
        self.accountEmails = accountEmails
        self.hasAccountScopedRows = hasAccountScopedRows
        self.hasAccountScopedFiles = hasAccountScopedFiles
    }
}

/// Whether another account's files are in the directories a mailbox keeps outside its store.
///
/// It looks in the live directories only. A directory a cleanup has taken out of use is a
/// tombstone beside them until a background task has removed it
/// (`RetiredAccountDirectory`), and a tombstone is deliberately not counted: nothing the
/// next account stores can lead into one, and counting it would make the sign-in that
/// follows a sign-out reset the store a second time.
enum AccountScopedMailboxFileInspector {
    static func hasStoredFiles(fileManager: FileManager = .default) -> Bool {
        guard let appSupportDirectory = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first,
        let cachesDirectory = fileManager.urls(
            for: .cachesDirectory,
            in: .userDomainMask
        ).first else {
            // An indeterminate sandbox layout must never be reported as an
            // accountless empty store.
            return true
        }
        return hasStoredFiles(
            appSupportDirectory: appSupportDirectory,
            cachesDirectory: cachesDirectory,
            uploadDirectory: GmailMultipartSendUpload.defaultDirectory,
            fileManager: fileManager
        )
    }

    static func hasStoredFiles(
        appSupportDirectory: URL,
        cachesDirectory: URL,
        uploadDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) -> Bool {
        var directories = [
            appSupportDirectory.appendingPathComponent(AttachmentPaths.attachmentsFolder, isDirectory: true),
            appSupportDirectory.appendingPathComponent(AttachmentPaths.previewsFolder, isDirectory: true),
            cachesDirectory.appendingPathComponent(AttachmentPaths.legacyAttachmentCacheFolder, isDirectory: true),
            cachesDirectory.appendingPathComponent(EmailPreviewSnapshotCache.directoryName, isDirectory: true)
        ]

        if let uploadDirectory { directories.append(uploadDirectory) }

        for directory in directories {
            do {
                if try !fileManager.contentsOfDirectory(atPath: directory.path).isEmpty {
                    return true
                }
            } catch let error as CocoaError
                where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                continue
            } catch {
                // Permission, protection, and I/O errors do not prove absence.
                Log.warning("Could not inspect account-scoped mailbox files; requiring cleanup", category: .auth)
                return true
            }
        }
        return false
    }
}

private enum ProductionLocalMailboxStoreInspector {
    /// Every non-Account entity in the single-account store belongs to the
    /// mailbox owner. Keep this explicit so a newly added entity must make an
    /// intentional account-boundary decision.
    private static let accountScopedEntityNames = [
        "Attachment",
        "ChatReplyDraft",
        "UnsentComposeDraft",
        "Conversation",
        "ConversationParticipant",
        "Label",
        "PendingAction",
        "OutboundSendMutationRecord",
        "Message",
        "MessageParticipant",
        "Person",
        "AbandonedSyncMessage",
        "SyncCheckpoint"
    ]

    static func inspect() async throws -> LocalMailboxStoreInspection {
        try await CoreDataStack.shared.performBackgroundTask { context in
            // An empty answer here, beside stored files, resets the store and
            // removes the files: it must come from a store that is attached.
            // HONEST SCOPE: no test reaches this inspector (every AuthSession
            // test injects `inspectLocalMailboxStore`), and the flag that
            // `performBackgroundTask` waits for is set only with a store
            // attached outside `destroyAllData`, so nothing pins this line.
            try CoreDataStack.requireAttachedStore(in: context)
            let accountEmails = try context.fetch(Account.fetchRequest()).map(\.email)
            var hasAccountScopedRows = false
            var hasAccountScopedFiles = false

            // Normal established stores have an Account row, so avoid issuing
            // the additional existence queries on the common launch path.
            if accountEmails.isEmpty {
                for entityName in accountScopedEntityNames {
                    let request = NSFetchRequest<NSFetchRequestResult>(entityName: entityName)
                    request.fetchLimit = 1
                    if try context.count(for: request) > 0 {
                        hasAccountScopedRows = true
                        break
                    }
                }
                if !hasAccountScopedRows {
                    hasAccountScopedFiles = try HTMLContentHandler.shared
                        .hasStoredHTMLFiles()
                }
                if !hasAccountScopedRows, !hasAccountScopedFiles {
                    hasAccountScopedFiles = AccountScopedMailboxFileInspector
                        .hasStoredFiles()
                }
            }

            return LocalMailboxStoreInspection(
                accountEmails: accountEmails,
                hasAccountScopedRows: hasAccountScopedRows,
                hasAccountScopedFiles: hasAccountScopedFiles
            )
        }
    }
}

private enum ProductionAttachmentCacheAccountTransition {
    static func closeAdmission() async {
        await AttachmentCacheActor.shared.closeAdmission()
    }

    static func reopenAdmission() async {
        await AttachmentCacheActor.shared.reopenAdmission()
    }
}

private enum ProductionParticipantCacheAccountTransition {
    static func closeAccountWorkAndClear() async {
        // ContactsResolver is itself a Person writer: direct lookups can await
        // avatar storage before saving a contact match. Drain it alongside the
        // two read/result caches before the single-account store is reset.
        await ContactsResolver.shared.closeAccountWorkAndClear()
        await PersonCache.shared.closeAccountWorkAndClear()
        await ProfilePhotoResolver.shared.closeAccountWorkAndClear()
    }

    static func reopenAccountWork() async {
        await PersonCache.shared.reopenAccountWork()
        await ContactsResolver.shared.reopenAccountWork()
        await ProfilePhotoResolver.shared.reopenAccountWork()
    }
}

/// The alias caches `AuthSession` drops with the store: `AliasManager` (the user's own
/// addresses, which every participant hash leaves out) and `SendAsAliasManager` (the
/// send-as addresses). Both are built from the stored `Account` row, so they are
/// invalidated wherever that row goes: in `performDurableLocalCleanup`, right after
/// `resetCoreDataStore`, which every store reset of an account transition goes through
/// (the removal paths and a sign-in over another account's store alike), and once earlier in
/// the body the four removal paths share (`removeAccountState`). The launch-time resets go
/// another way and invalidate nothing (the launch screen's Reset Mailbox, the recovery ladder's
/// `resetStoreAfterLoadFailure`, the fresh-install cleanup's `destroyAndReloadAsync`):
/// each runs before any session is published, in a process whose alias actors have loaded
/// nothing yet, which is why one call site here is enough. Until
/// 2026-11-27 only the removal paths invalidated them, inline, so a sign-in from the
/// reconnect screen as another account published that account with the old one's
/// addresses counted as its own until the first sync's profile fetch (architecture
/// review 2026-11, account-boundary-auth#2, invariant-enforcement#1, di-modularity#3).
/// After the reset, never before it: an unfenced reader
/// (`ParticipantLoader.loadCurrentUserAliases`) can refill the old row's addresses
/// across the managers' await points. A load already suspended in Core Data when this
/// runs is answered by the managers' invalidation epochs, which let it return what it
/// read and cache nothing. An `async` function, so that the default closure that calls
/// it needs its `await` on every compiler (CLAUDE.md, Traps: a bare actor call in a
/// default-argument closure compiles without one and fails the build with one).
private enum ProductionAliasCacheAccountTransition {
    static func invalidate() async {
        await AliasManager.shared.invalidate()
        await SendAsAliasManager.shared.invalidate()
    }
}

/// AuthSession uses @unchecked Sendable because:
/// - All state is @MainActor isolated
/// - ObservableObject pattern requires class semantics with Sendable conformance
/// - GIDSignIn callbacks bridge into MainActor tasks before mutating session state
@MainActor
final class AuthSession: ObservableObject, @unchecked Sendable {
    private struct AccountRemovalRequest: Hashable {
        let epoch: UInt64
    }

    static let shared = AuthSession()
    static let localStoreResetRequiredKey = "auth.localStoreResetRequired.v1"
    static let credentialCleanupRequiredKey = "auth.credentialCleanupRequired.v1"
    /// Set once `persistSessionForBackgroundAccess` has written the account's
    /// address with background-readable access on this install, after which an
    /// unchanged address is no longer rewritten (`needsMarkedCredentialWrite`).
    /// Not account data: it describes the keychain item's accessibility, which
    /// every later write sets the same way.
    nonisolated static let userEmailWrittenForBackgroundAccessKey = "auth.userEmailWrittenForBackgroundAccess.v1"

    @Published var isAuthenticated = false
    @Published var currentUser: GIDGoogleUser?
    @Published var userEmail: String?
    @Published var userName: String?
    @Published var accessToken: String?
    @Published private(set) var requiresReauthentication = false
    /// The account a launch restore kept without publishing a session (`HeldAccount`).
    ///
    /// Set only by `restorePreviousSignIn()`, as it ends, for a failure that kept the
    /// credentials; that same point clears it for any other outcome. A published session
    /// (`publishAuthenticatedSession`), every clearing of the session (`clearAuthState`)
    /// and a sign-out's registration (`registerAccountRemovalRequest`) clear it too. It
    /// never stands beside `isAuthenticated`, and it is not a session: everything gated on
    /// `canAccessMailbox` stays off while an account is held.
    @Published private(set) var heldAccount: HeldAccount?

    var canAccessMailbox: Bool {
        isAuthenticated && !requiresReauthentication
    }

    private let tokenManagerProvider: @MainActor @Sendable () -> TokenManagerProtocol
    private lazy var tokenManager: TokenManagerProtocol = tokenManagerProvider()
    private let keychainService: KeychainServiceProtocol
    private let hasPreviousGoogleSignIn: @MainActor @Sendable () -> Bool
    private let googleSignInKeychainPresence: @Sendable () -> GoogleSignInKeychainPresence
    private let restorePreviousGoogleSignIn: @MainActor @Sendable (
        @escaping (GIDGoogleUser?, Error?) -> Void
    ) -> Void
    private let interactiveGoogleSignIn: @MainActor @Sendable (
        PresentationAnchor,
        String?,
        @escaping @Sendable (GIDSignInResult?, Error?) -> Void
    ) -> Void
    private let signOutGoogleSession: @MainActor @Sendable () -> Void
    private let userDefaults: UserDefaults
    private let clearConversationCaches: @MainActor @Sendable () -> Void
    private let clearParticipantCaches: @Sendable () async -> Void
    private let reopenParticipantCaches: @Sendable () async -> Void
    private let cleanupDownloads: @MainActor @Sendable () async -> Void
    private let reopenDownloads: @MainActor @Sendable () async -> Bool
    private let resetPendingActionRetryState: @MainActor @Sendable () async -> Void
    private let pendingActionAuthenticationDidRecover: @MainActor @Sendable () async -> Void
    private let resetSyncStorageState: @MainActor @Sendable () -> Void
    private let invalidateAccountAliasCaches: @Sendable () async -> Void
    private let cancelBackgroundTaskRequests: @MainActor @Sendable () -> Void
    private let resetCoreDataStore: @Sendable () async throws -> Void
    private let inspectLocalMailboxStore: @Sendable () async throws -> LocalMailboxStoreInspection
    private let deleteAttachmentFiles: @Sendable () async throws -> Void
    private let clearAttachmentCache: @Sendable () async -> Void
    private let cleanupHTMLContent: @MainActor @Sendable () async throws -> Void
    private let reopenHTMLContent: @MainActor @Sendable () async throws -> Void
    private let revokeGoogleToken: @Sendable (String) async throws -> Void
    private let syncRunCoordinator: SyncRunCoordinator
    private let outboundTaskRegistry: OutboundTaskRegistry
    private var nextAccountRemovalEpoch: UInt64 = 0
    private var pendingAccountRemovalRequests: Set<AccountRemovalRequest> = []
    private var isAuthenticationTransitionActive = false
    private var isSignedOutCleanupActive = false
    private var authenticationTransitionWaiters: [AuthenticationTransitionWaiter] = []
    /// Which entry path holds the auth-transition gate, and since when, for the stall report.
    private var authenticationTransitionOwner: (path: AuthenticationTransitionPath, since: ContinuousClock.Instant)?
#if DEBUG
    /// The task that owns the auth-transition gate (`GateHoldRecord.currentTaskKey`), for the
    /// report of a transition started inside one.
    private var authenticationTransitionOwnerTaskKey: Int?
#endif
    /// Reports a transition that has waited for the gate longer than its threshold
    /// (architecture review 2026-11, concurrency-model#2, step 3). It only logs: the gate's
    /// waits stay uncancellable, and no deadline lets one go ahead.
    private let authenticationTransitionStallWatch: GateStallWatch

    init(
        tokenManagerProvider: @escaping @MainActor @Sendable () -> TokenManagerProtocol = { TokenManager.shared },
        keychainService: KeychainServiceProtocol = KeychainService.shared,
        hasPreviousGoogleSignIn: @escaping @MainActor @Sendable () -> Bool = {
            GIDSignIn.sharedInstance.hasPreviousSignIn()
        },
        googleSignInKeychainPresence: @escaping @Sendable () -> GoogleSignInKeychainPresence = {
            GoogleSignInKeychainProbe.currentPresence()
        },
        restorePreviousGoogleSignIn: @escaping @MainActor @Sendable (
            @escaping (GIDGoogleUser?, Error?) -> Void
        ) -> Void = { completion in
            GIDSignIn.sharedInstance.restorePreviousSignIn { user, error in
                completion(user, error)
            }
        },
        interactiveGoogleSignIn: @escaping @MainActor @Sendable (
            PresentationAnchor,
            String?,
            @escaping @Sendable (GIDSignInResult?, Error?) -> Void
        ) -> Void = { viewController, loginHint, completion in
            GIDSignIn.sharedInstance.signIn(
                withPresenting: viewController,
                hint: loginHint,
                additionalScopes: GoogleConfig.additionalScopes,
                completion: completion
            )
        },
        signOutGoogleSession: @escaping @MainActor @Sendable () -> Void = {
            GIDSignIn.sharedInstance.signOut()
        },
        userDefaults: UserDefaults = .standard,
        clearConversationCaches: @escaping @MainActor @Sendable () -> Void = {},
        clearParticipantCaches: @escaping @Sendable () async -> Void = {
            await ProductionParticipantCacheAccountTransition.closeAccountWorkAndClear()
        },
        reopenParticipantCaches: @escaping @Sendable () async -> Void = {
            await ProductionParticipantCacheAccountTransition.reopenAccountWork()
        },
        cleanupDownloads: @escaping @MainActor @Sendable () async -> Void = {
            await AttachmentAccountWorkRegistry.shared.cancelAndAwaitAll()
            await AttachmentDownloader.shared.cancelAndAwaitAllDownloads()
            await ProductionAttachmentCacheAccountTransition.closeAdmission()
        },
        reopenDownloads: @escaping @MainActor @Sendable () async -> Bool = {
            // Full cleanup removes these directories. Recreate them before
            // admitting any same-process imports or downloads for a new login.
            AttachmentPaths.setupDirectories()
            let didReopenAttachmentAdmission = await AuthSession.reopenAttachmentAdmission()
            await ProductionAttachmentCacheAccountTransition.reopenAdmission()
            return didReopenAttachmentAdmission
        },
        resetPendingActionRetryState: @escaping @MainActor @Sendable () async -> Void = {
            PendingActionsManager.shared.resetRetryStateForAccountTransition()
        },
        pendingActionAuthenticationDidRecover: @escaping @MainActor @Sendable () async -> Void = {
            PendingActionsManager.shared.authenticationDidRecover()
        },
        resetSyncStorageState: @escaping @MainActor @Sendable () -> Void = {
            // `SyncEngine.shared` outlives sign-out, so without this the previous account's
            // full-disk backoff and banner carried into the next account. Called beside
            // `resetPendingActionRetryState` on every path, always inside quiescence, after the
            // run boundary has drained (`SyncEngine.resetStorageStateForAccountTransition`).
            SyncEngine.shared.resetStorageStateForAccountTransition()
        },
        invalidateAccountAliasCaches: @escaping @Sendable () async -> Void = {
            await ProductionAliasCacheAccountTransition.invalidate()
        },
        cancelBackgroundTaskRequests: @escaping @MainActor @Sendable () -> Void = {
            // A pending BGTask request re-arms itself at handler entry before
            // the unauthenticated guard runs, so any request that survives a
            // signed-out conclusion wakes the device on the sync cadence
            // forever. Sign-in needs no counterpart: the scene handler re-arms
            // on the next authenticated backgrounding. The Mac submits no
            // BGTask requests (the BGTask layer is iOS-only), so there it has
            // nothing to cancel.
            #if os(iOS)
            BackgroundTaskScheduler.shared.cancelPendingTaskRequests()
            #endif
        },
        resetCoreDataStore: @escaping @Sendable () async throws -> Void = {
            try await CoreDataStack.shared.resetStore()
        },
        inspectLocalMailboxStore: @escaping @Sendable () async throws -> LocalMailboxStoreInspection = {
            try await ProductionLocalMailboxStoreInspector.inspect()
        },
        deleteAttachmentFiles: @escaping @Sendable () async throws -> Void = {
            // The throwing deletion first: on the Mac its tripwire refusal
            // must fail the cleanup before anything else is removed.
            try AuthSession.deleteAttachmentFilesFromDisk()
            await AuthSession.clearMailDerivedCaches()
        },
        clearAttachmentCache: @escaping @Sendable () async -> Void = {
            await AttachmentCacheActor.shared.clearCache(level: .aggressive)
        },
        cleanupHTMLContent: @escaping @MainActor @Sendable () async throws -> Void = {
            var firstError: Error?
            await CacheCoordinator.shared.closeAccountWorkAndAwait()
            HTMLContentHandler.shared.closeAccountWork()
            await ReplyQuotedHTMLResolverRegistry.shared.closeAndDrain()
            do {
                try await HTMLContentHandler.shared.deleteAllHTMLFromClosedAccount()
            } catch {
                firstError = error
            }
            await HTMLContentRecoveryService.shared.closeAccountWorkAndAwait()
            await HTMLContentLoader.shared.closeAccountWorkAndClearCaches()
            ForwardSummaryMemo.closeAccountWorkAndClear()
            MessageBubbleHTMLAnalysisCache.shared.closeAccountWorkAndClear()
            EmailPreviewCardHeightMemo.shared.closeAccountWorkAndClear()
            await EmailPreviewSnapshotRenderer.shared.closeAccountWorkAndAwait()
            do {
                try await EmailPreviewSnapshotCache.shared.closeAccountWorkAndClear()
            } catch {
                firstError = firstError ?? error
            }
            await FullEmailWebViewManager.shared.clearForAccountTransition()
            if let firstError {
                throw firstError
            }
        },
        reopenHTMLContent: @escaping @MainActor @Sendable () async throws -> Void = {
            // Reopen is also used on launch without a preceding cleanup. Retire
            // and drain any save notifications captured before this account was
            // established before advancing the component generations below.
            await CacheCoordinator.shared.closeAccountWorkAndAwait()
            await ReplyQuotedHTMLResolverRegistry.shared.closeAndDrain()
            try HTMLContentHandler.shared.reopenAccountWork()
            ReplyQuotedHTMLResolverRegistry.shared.reopenAccountWork()
            HTMLContentRecoveryService.shared.reopenAccountWork()
            await HTMLContentLoader.shared.reopenAccountWork()
            ForwardSummaryMemo.reopenAccountWork()
            MessageBubbleHTMLAnalysisCache.shared.reopenAccountWork()
            EmailPreviewCardHeightMemo.shared.reopenAccountWork()
            try EmailPreviewSnapshotCache.shared.reopenAccountWork()
            EmailPreviewSnapshotRenderer.shared.reopenAccountWork()
            FullEmailWebViewManager.shared.reopenAccountWork()
            CacheCoordinator.shared.reopenAccountWork()
        },
        syncRunCoordinator: SyncRunCoordinator = .shared,
        outboundTaskRegistry: OutboundTaskRegistry? = nil,
        revokeGoogleToken: @escaping @Sendable (String) async throws -> Void = { token in
            try await AuthSession.revokeGoogleToken(token)
        },
        authenticationTransitionStallWatch: GateStallWatch = .standard
    ) {
        self.tokenManagerProvider = tokenManagerProvider
        self.keychainService = keychainService
        self.hasPreviousGoogleSignIn = hasPreviousGoogleSignIn
        self.googleSignInKeychainPresence = googleSignInKeychainPresence
        self.restorePreviousGoogleSignIn = restorePreviousGoogleSignIn
        self.interactiveGoogleSignIn = interactiveGoogleSignIn
        self.signOutGoogleSession = signOutGoogleSession
        self.userDefaults = userDefaults
        self.clearConversationCaches = clearConversationCaches
        self.clearParticipantCaches = clearParticipantCaches
        self.reopenParticipantCaches = reopenParticipantCaches
        self.cleanupDownloads = cleanupDownloads
        self.reopenDownloads = reopenDownloads
        self.resetPendingActionRetryState = resetPendingActionRetryState
        self.pendingActionAuthenticationDidRecover = pendingActionAuthenticationDidRecover
        self.resetSyncStorageState = resetSyncStorageState
        self.invalidateAccountAliasCaches = invalidateAccountAliasCaches
        self.cancelBackgroundTaskRequests = cancelBackgroundTaskRequests
        self.resetCoreDataStore = resetCoreDataStore
        self.inspectLocalMailboxStore = inspectLocalMailboxStore
        self.deleteAttachmentFiles = deleteAttachmentFiles
        self.clearAttachmentCache = clearAttachmentCache
        self.cleanupHTMLContent = cleanupHTMLContent
        self.reopenHTMLContent = reopenHTMLContent
        self.syncRunCoordinator = syncRunCoordinator
        self.outboundTaskRegistry = outboundTaskRegistry ?? .shared
        self.revokeGoogleToken = revokeGoogleToken
        self.authenticationTransitionStallWatch = authenticationTransitionStallWatch
        // Don't auto-restore on init
        // The app will call restorePreviousSignIn() AFTER fresh install check
    }
    
    var refreshToken: String? {
        currentUser?.refreshToken.tokenString
    }
    
    @discardableResult
    func restorePreviousSignIn() async -> AuthRestoreOutcome {
        await beginAuthenticationTransition(.restorePreviousSignIn)
        var shouldSweepBackgroundTasksOnTransitionEnd = false
        // Whether this restore ends holding the account. Decided as the transition
        // ends, so every return below either holds the account or lets it go, and
        // a retry that is running keeps the hold on screen until it has an answer.
        var heldFailure: HeldAccount.Failure?
        defer {
            concludeLaunchRestoreHold(heldFailure)
            endAuthenticationTransition(
                sweepIfDurablySignedOut: shouldSweepBackgroundTasksOnTransitionEnd
            )
        }

        guard !isAccountRemovalRequested else {
            return .retryableFailure
        }

        // A crash after sign-out was requested can happen before or during the
        // account drains and store/file cleanup. The durable marker wins over
        // SDK restore state and is resumed before any account can be published
        // or background-readable credentials remain available.
        // A marker that cannot be read decides nothing. A held account stays held
        // through it: ending the hold there stopped every retry and put the first-run
        // sign-in screen over intact credentials until the next launch.
        if let result = await resumeInterruptedAccountRemovalIfNeeded() {
            shouldSweepBackgroundTasksOnTransitionEnd =
                result.shouldSweepBackgroundTasksOnTransitionEnd
            if result.keepsExistingHold {
                heldFailure = heldAccount?.failure
            }
            return result.outcome
        }
        if let result = await resumeInterruptedCredentialCleanupIfNeeded() {
            shouldSweepBackgroundTasksOnTransitionEnd =
                result.shouldSweepBackgroundTasksOnTransitionEnd
            if result.keepsExistingHold {
                heldFailure = heldAccount?.failure
            }
            return result.outcome
        }
        if let outcome = resumeDurableSignedOutStateIfNeeded(keepingHoldIfUnreadable: &heldFailure) {
            return outcome
        }
        recordMailboxStartForASessionFromAnEarlierBuild()

        // A retryable launch restore can be followed by a successful interactive
        // sign-in. A later bootstrap join must not close the account work that
        // sign-in just reopened by attempting the SDK restore again.
        if isAuthenticated {
            return .authenticated
        }

        var shouldRejectOrphanedAppCredentials = false
        if !hasPreviousGoogleSignIn() {
            // GoogleSignIn's Boolean probe collapses keychain/unarchive errors
            // into false. An unreadable query must let bootstrap retry. A
            // present item still enters the SDK restore path so an invalid
            // archive can surface the normal terminal error. If the raw SDK
            // item is absent, app-owned credentials cannot restore on their
            // own: reject any orphaned material under the normal quiescence
            // boundary, while keeping a clean install on the fast path.
            switch googleSignInKeychainPresence() {
            case .absent:
                do {
                    guard try hasPersistedBackgroundCredentialMaterial() else {
                        shouldSweepBackgroundTasksOnTransitionEnd = true
                        return .terminalNoSession
                    }
                    shouldRejectOrphanedAppCredentials = true
                } catch {
                    Log.warning(
                        "Could not determine whether orphaned app credentials remain; deferring restore",
                        category: .auth
                    )
                    return .retryableFailure
                }
            case .indeterminate:
                // GoogleSignIn's own item may well be there; a later restore can
                // read it, so an account the app's keychain names is held rather
                // than shown as signed out. With no stored address there is no
                // evidence of an account (a fresh install whose keychain query
                // failed), and the sign-in screen shows as before.
                // An address that cannot be read either decides nothing: an account
                // already held stays held, as through an unreadable marker.
                // HONEST SCOPE: that fallback has no test; the mock keychain's error
                // is one-shot and is spent on the first marker read.
                if currentOrPersistedUserEmail() != nil {
                    heldFailure = .couldNotRestore
                } else {
                    heldFailure = heldAccount?.failure
                }
                return .retryableFailure
            case .present:
                break
            }
        }

        let outboundTransition = outboundTaskRegistry.closeAdmission()
        await syncRunCoordinator.beginQuiescence()
        await outboundTaskRegistry.cancelAndAwaitAll()
        await clearParticipantCaches()
        await cleanupDownloads()
        let restoredUser = AuthenticatedGoogleUserBox()
        if shouldRejectOrphanedAppCredentials {
            restoredUser.didClearGoogleSession = true
            restoredUser.restoreOutcome = clearFailedGoogleSession()
                ? .terminalNoSession
                : .retryableFailure
        } else {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                restorePreviousGoogleSignIn { [weak self] user, error in
                    Task { @MainActor [weak self] in
                        defer { continuation.resume() }

                        if let error {
                            Log.warning("Failed to restore previous sign-in: \(error: error)", category: .auth)
                        }

                        guard let self else { return }
                        guard let user else {
                            if error.map(Self.isCredentialInvalidatingRestoreError) ?? true {
                                restoredUser.didClearGoogleSession = true
                                restoredUser.restoreOutcome = self.clearFailedGoogleSession()
                                    ? .terminalNoSession
                                    : .retryableFailure
                            } else {
                                restoredUser.restoreOutcome = .retryableFailure
                                // Offline, a timeout (`GoogleAuthTransport`'s deadline)
                                // or Google failing: the credentials stay, and so does the
                                // account, held until a restore can reach Google. Any other
                                // error that keeps the credentials (`invalid_client`, a bad
                                // ID token, a keychain write) cannot be mended by asking
                                // again, so it is not held or retried: the sign-in screen
                                // shows, as it did before holding existed.
                                if let error, Self.isConnectivityRestoreError(error) {
                                    restoredUser.heldFailure = .cannotConnect
                                }
                            }
                            return
                        }
                        guard self.hasRequiredGmailScope(user) else {
                            Log.warning("Restored session missing Gmail scope; user must sign in again to grant Gmail access", category: .auth)
                            restoredUser.didClearGoogleSession = true
                            restoredUser.restoreOutcome = self.clearFailedGoogleSession()
                                ? .terminalNoSession
                                : .retryableFailure
                            return
                        }
                        guard !self.isAccountRemovalRequested else {
                            restoredUser.restoreOutcome = .retryableFailure
                            return
                        }

                        do {
                            // A previous account's store must be repaired before
                            // authenticated UI can expose any local rows.
                            try await self.prepareLocalStoreForAuthenticatedAccount(user.profile?.email)
                        } catch {
                            Log.error("Failed to isolate restored account state", category: .auth, error: error)
                            // A sign-out queued while the preparation was suspended owns
                            // the teardown, credentials included: its cleanup's
                            // `CancellationError` arrives here as a failed reset, and
                            // clearing the session as well would race that teardown.
                            guard !self.isAccountRemovalRequested else {
                                restoredUser.restoreOutcome = .retryableFailure
                                return
                            }
                            switch AuthRestorePreparationPolicy.restoreDisposition(afterPreparationFailure: error) {
                            case .retryKeepingCredentials:
                                // Nothing was changed (a marker that could not be read, a
                                // store that could not be inspected), and nothing of this
                                // session was persisted yet: the credentials of the last
                                // launch stay, and the account is held, as for a reopen
                                // that failed, until an attempt can check the mailbox.
                                let stageName = (error as? AuthError)?.localAccountIsolationStage?.rawValue ?? "unclassified"
                                Log.warning(
                                    "Launch restore kept the session: the mailbox could not be checked (\(unredacted: stageName))",
                                    category: .auth
                                )
                                restoredUser.restoreOutcome = .retryableFailure
                                restoredUser.heldFailure = .couldNotRestore
                            case .discardCredentials, .publishSession:
                                // A reset was required or did not finish, or the account
                                // has no address: rejected, as every refusal was before the
                                // stages. A refusal is never answered `.publishSession`; it
                                // would fail closed here with the rest.
                                restoredUser.didClearGoogleSession = true
                                _ = self.clearFailedGoogleSession()
                                restoredUser.restoreOutcome = .retryableFailure
                            }
                            return
                        }
                        guard !self.isAccountRemovalRequested else {
                            restoredUser.restoreOutcome = .retryableFailure
                            return
                        }
                        do {
                            try self.persistSessionForBackgroundAccess(
                                accessToken: user.accessToken.tokenString,
                                expirationDate: user.accessToken.expirationDate ?? Date().addingTimeInterval(3600),
                                email: user.profile?.email
                            )
                        } catch {
                            // Not asked of the policy: the next launch rejects this
                            // session by design either way. A failed write in the
                            // marked transaction leaves its marker, and a failed
                            // removal of the verdict leaves the verdict, which the
                            // next restore signs out on. So the outcome stays a
                            // rejection.
                            Log.error("Failed to persist the restored session's credentials", category: .auth, error: error)
                            restoredUser.didClearGoogleSession = true
                            _ = self.clearFailedGoogleSession()
                            restoredUser.restoreOutcome = .retryableFailure
                            return
                        }

                        // Stage the restored user only after local-store isolation
                        // and credential persistence succeed. Publication happens
                        // after account-scoped admission reopens and quiescence is
                        // released.
                        restoredUser.user = user
                    }
                }
            }
        }

        var didReopenAccountWork = false
        if restoredUser.user != nil {
            await resetPendingActionRetryState()
            resetSyncStorageState()
            let reopenOutcome = await reopenAccountWork(after: outboundTransition)
            // The restore callback already stored the session's address,
            // consumed the signed-out verdict and adopted its token, so every
            // refusal leaves the session live. Only a latched refusal makes this
            // restore its sole owner; the policy explains the other two.
            switch AuthRestoreReopenPolicy.restoreDispositionAfterReopen(reopenOutcome) {
            case .publishSession:
                didReopenAccountWork = true
            case .retryKeepingCredentials:
                restoredUser.restoreOutcome = .retryableFailure
                // A reopen step that failed (`.transientFailure`) can succeed
                // with the same credentials; a superseding sign-out ends the hold
                // in `concludeLaunchRestoreHold`.
                restoredUser.heldFailure = .couldNotRestore
            case .discardCredentials:
                // Runs before endQuiescence(), matching signIn's catch order:
                // the clear mutates account-scoped defaults and published state.
                restoredUser.didClearGoogleSession = true
                restoredUser.restoreOutcome = discardRestoredSessionAfterFailedReopen()
            }
        }
        await syncRunCoordinator.endQuiescence()
        heldFailure = restoredUser.didClearGoogleSession ? nil : restoredUser.heldFailure

        guard let user = restoredUser.user, didReopenAccountWork else {
            if restoredUser.didClearGoogleSession {
                // The first sweep happened when credentials were rejected.
                // Repeat it after the transition's final suspension so a task
                // delivered in between cannot leave its entry re-arm behind.
                cancelBackgroundTaskRequests()
            }
            return restoredUser.restoreOutcome
        }
        publishAuthenticatedSession(user, recordsCompletedSignIn: false)
        await pendingActionAuthenticationDidRecover()
        return .authenticated
    }
    
    @MainActor
    func signIn(presenting viewController: PresentationAnchor, loginHint: String? = nil) async throws {
        await beginAuthenticationTransition(.signIn)
        var shouldSweepBackgroundTasksOnTransitionEnd = false
        defer {
            endAuthenticationTransition(
                sweepIfDurablySignedOut: shouldSweepBackgroundTasksOnTransitionEnd
            )
        }

        guard !isAccountRemovalRequested else {
            throw CancellationError()
        }

        let wasAuthenticated = isAuthenticated
        let outboundTransition = outboundTaskRegistry.closeAdmission()
        await syncRunCoordinator.beginQuiescence()
        await outboundTaskRegistry.cancelAndAwaitAll()
        await clearParticipantCaches()
        await cleanupDownloads()
        var releasedQuiescence = false
        var didResetPendingActionRetryState = false
        let signedInUser = AuthenticatedGoogleUserBox()
        do {
            try await performSignIn(
                presenting: viewController,
                loginHint: loginHint,
                stagedUser: signedInUser
            )
            guard let user = signedInUser.user else {
                throw CancellationError()
            }
            await resetPendingActionRetryState()
            resetSyncStorageState()
            didResetPendingActionRetryState = true
            // Interactive sign-in stays all-or-none for every refusal cause: its
            // catch clears the session it just replaced, so no per-cause
            // disposition is needed here.
            guard await reopenAccountWork(after: outboundTransition) == .reopened else {
                throw CancellationError()
            }
            await syncRunCoordinator.endQuiescence()
            releasedQuiescence = true
            publishAuthenticatedSession(user, recordsCompletedSignIn: true)
            await pendingActionAuthenticationDidRecover()
        } catch {
            if !releasedQuiescence {
                if signedInUser.didReplaceGoogleSession {
                    clearFailedGoogleSession()
                    if !didResetPendingActionRetryState {
                        await resetPendingActionRetryState()
                        resetSyncStorageState()
                    }
                } else if wasAuthenticated {
                    await reopenPreSignInAccountWork(after: outboundTransition)
                }
                await syncRunCoordinator.endQuiescence()
            }
            if signedInUser.didReplaceGoogleSession {
                cancelBackgroundTaskRequests()
            } else {
                shouldSweepBackgroundTasksOnTransitionEnd = true
            }
            throw error
        }
    }

    private func performSignIn(
        presenting viewController: PresentationAnchor,
        loginHint: String?,
        stagedUser: AuthenticatedGoogleUserBox
    ) async throws {
        GIDSignIn.sharedInstance.configuration = GIDConfiguration(clientID: GoogleConfig.clientId)
        let normalizedLoginHint = Self.normalizedLoginHint(loginHint)

        return try await withCheckedThrowingContinuation { continuation in
            interactiveGoogleSignIn(viewController, normalizedLoginHint) { [weak self] result, error in
                if let error = error {
                    continuation.resume(throwing: error)
                    return
                }

                guard let result = result else {
                    continuation.resume(throwing: AuthError.noUser)
                    return
                }

                Task { @MainActor [weak self] in
                    guard let self = self else {
                        continuation.resume(throwing: AuthError.noUser)
                        return
                    }
                    stagedUser.didReplaceGoogleSession = true

                    guard !self.isAccountRemovalRequested else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }

                    guard self.hasRequiredGmailScope(result.user) else {
                        self.clearAuthState()
                        continuation.resume(throwing: AuthError.missingRequiredScopes)
                        return
                    }

                    do {
                        // Hold the account-transition lease while validating
                        // and, when necessary, replacing a previous account's
                        // persistent store. Never publish authenticated UI on
                        // top of mismatched local data.
                        try await self.prepareLocalStoreForAuthenticatedAccount(
                            result.user.profile?.email,
                            entry: .interactiveSignIn
                        )
                        guard !self.isAccountRemovalRequested else {
                            throw CancellationError()
                        }

                        // Store the account's address, consume the signed-out
                        // verdict and adopt the access token in memory; the
                        // tokens themselves stay GoogleSignIn's, in its keychain.
                        try self.persistSessionForBackgroundAccess(
                            accessToken: result.user.accessToken.tokenString,
                            expirationDate: result.user.accessToken.expirationDate ?? Date().addingTimeInterval(3600),
                            email: result.user.profile?.email
                        )

                        // The caller releases quiescence and reopens outbound
                        // admission before publishing authenticated UI.
                        stagedUser.user = result.user
                        continuation.resume()
                    } catch {
                        Log.error("Failed to complete isolated sign-in", category: .auth, error: error)
                        if let authError = error as? AuthError {
                            continuation.resume(throwing: authError)
                        } else {
                            continuation.resume(throwing: AuthError.tokenPersistenceFailed(error))
                        }
                        return
                    }
                }
            }
        }
    }
    
    @MainActor
    @discardableResult
    func signOut() async -> Bool {
        do {
            try persistLocalCleanupRequirement()
        } catch {
            Log.error("Failed to persist the sign-out cleanup prerequisite", category: .auth, error: error)
            return false
        }
        // Record intent before waiting behind another auth transition. Closing
        // outbound admission then deliberately supersedes that transition; its
        // Google callback observes the pending request before it can consume
        // the reset marker or persist a replacement session.
        let removalRequest = registerAccountRemovalRequest()
        outboundTaskRegistry.closeAdmission()
        // Registration makes the durable local-cleanup marker a definitive
        // sign-out verdict. Sweep before the first suspension; all later
        // scheduling gates also reject that verdict until cleanup finishes.
        cancelBackgroundTaskRequests()
        await beginAuthenticationTransition(.signOut)
        defer {
            // A delivered handler can re-arm while the account drains suspend.
            // Sweep once more at the transition boundary after all such awaits.
            cancelBackgroundTaskRequests()
            finishAccountRemovalRequest(removalRequest)
            endAuthenticationTransition()
        }

        // Acquire the exclusive account-transition lease before publishing
        // logged-out UI. A new interactive sign-in therefore cannot start
        // until every old-account writer and this cleanup have finished.
        // The marker is durable before either drain can suspend. It records
        // logout intent without touching the store: admitted sends still own
        // their reconciliation rows until the drain below has completed. A
        // process restart observes the marker and resumes the same ordered
        // drain-before-destruction path.
        await removeAccountState(
            clearingSession: .signedOutFields,
            destructiveCleanup: {
                await self.completeDurableLocalCleanupForAccountRemoval(
                    failureMessage: "Failed to clear Core Data during sign-out",
                    removalRequest: removalRequest
                )
            }
        )
        Log.info("Sign-out cleanup completed", category: .auth)
        return true
    }

    /// Reopens both attachment admission owners and reports whether *both*
    /// accepted.
    ///
    /// Each closure is evaluated exactly once, deliberately without `&&`:
    /// short-circuiting on the first refusal would leave the second owner
    /// latched closed with no matching rollback, and a later transition could
    /// then never tell which half is holding attachments shut.
    static func reopenAttachmentAdmission(
        reopenRegistry: @MainActor @Sendable () async -> Bool = {
            AttachmentAccountWorkRegistry.shared.reopenAdmission()
        },
        reopenDownloader: @MainActor @Sendable () async -> Bool = {
            AttachmentDownloader.shared.reopenAdmission()
        }
    ) async -> Bool {
        let registryDidReopen = await reopenRegistry()
        let downloaderDidReopen = await reopenDownloader()
        return registryDidReopen && downloaderDidReopen
    }

    private nonisolated static func deleteAttachmentFilesFromDisk() throws {
        #if os(macOS)
        // Outside the App Sandbox these folders are the user's own. The thrown
        // refusal fails the durable cleanup, which keeps its reset marker
        // rather than reporting the files gone (docs/mac-app-plan.md, PR C).
        try SandboxTripwire.ensureDestructiveCleanupPermitted(.accountRemovalAttachmentFiles)
        #endif
        let fileManager = FileManager.default

        // Get app support directory
        guard let appSupportURL = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw CocoaError(.fileNoSuchFile)
        }
        try retireAttachmentDirectories(
            appSupportDirectory: appSupportURL,
            cachesDirectory: fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first,
            uploadDirectory: GmailMultipartSendUpload.defaultDirectory,
            fileManager: fileManager
        )
    }

    /// Takes the attachment folders out of use: `Attachments`, `Previews` and the legacy
    /// attachment cache, plus interrupted send uploads. Each is one rename to a tombstone that a background task removes
    /// (`RetiredAccountDirectory`), where this used to unlink every file with the
    /// auth-transition gate held. `reopenDownloads` makes the two folders again.
    ///
    /// Every folder is tried even when one fails, and the first error is thrown at the
    /// end: the durable cleanup then keeps its reset marker, as it did when a removal failed.
    nonisolated static func retireAttachmentDirectories(
        appSupportDirectory: URL,
        cachesDirectory: URL?,
        uploadDirectory: URL? = nil,
        fileManager: FileManager = .default,
        removeTombstone: (URL?) -> Void = RetiredAccountDirectory.removeInBackground
    ) throws {
        var directories = [
            appSupportDirectory.appendingPathComponent(AttachmentPaths.attachmentsFolder, isDirectory: true),
            appSupportDirectory.appendingPathComponent(AttachmentPaths.previewsFolder, isDirectory: true)
        ]
        if let cachesDirectory {
            directories.append(
                cachesDirectory.appendingPathComponent(AttachmentPaths.legacyAttachmentCacheFolder, isDirectory: true)
            )
        }
        if let uploadDirectory { directories.append(uploadDirectory) }
        var firstError: Error?
        for directory in directories {
            do {
                removeTombstone(try RetiredAccountDirectory.takeOutOfUse(directory, fileManager: fileManager))
            } catch {
                firstError = firstError ?? error
            }
        }
        if let firstError {
            throw firstError
        }
    }

    /// Removes what the mailbox left on disk outside the store, the message
    /// bodies and the attachment folders: correspondents' photos
    /// (`Documents/Avatars`, whose file names are made from their addresses),
    /// images downloaded for mail (`Caches/ImageCache`), cached responses of
    /// the app's requests, and what the web views kept of the remote content
    /// in messages. Before 2026-11-16 a sign-out left all four.
    ///
    /// Best effort and never thrown: each is a cache the next account rebuilds,
    /// and none is read as another account's mail. The writers of the avatar
    /// files are drained by `clearParticipantCaches` before this runs. The
    /// image cache has no account fence, so an image load still in flight can
    /// write one file after this returns; its cache expires files by age.
    nonisolated static func clearMailDerivedCaches() async {
        #if os(macOS)
        // Outside the App Sandbox `Documents/Avatars` and the caches folder
        // are the user's own (docs/mac-app-plan.md, PR C).
        guard SandboxTripwire.permitsDestructiveCleanup(.accountRemovalMailDerivedCaches) else {
            return
        }
        #endif
        await AvatarStorage.shared.deleteAllAvatars()
        await EnhancedImageCache.shared.clearAll()
        await GoogleDriveSharedFileMetadataProvider.shared.clearCache()
        URLCache.shared.removeAllCachedResponses()
        await clearWebViewData()
        // Developer Tools' exports (raw messages, debug packages) left by a sheet still open
        // or a share the app was killed under (`MessageDebugExportDirectory`).
        MessageDebugExportDirectory.removeAll()
        #if os(macOS)
        // The vCard last handed to Contacts holds one correspondent's name
        // and address (`ContactsAppLink.writeNewContactCard`).
        try? FileManager.default.removeItem(
            at: FileManager.default.temporaryDirectory
                .appendingPathComponent(ContactsAppLink.newContactCardsFolderName, isDirectory: true)
        )
        #endif
    }

    /// How long the cleanup waits for WebKit to remove the web views' data.
    /// On the iOS 27.0 simulator the removal took a third of a second.
    private static let webViewDataRemovalTimeout: TimeInterval = 5

    /// Every web view uses the default, persistent data store, so remote
    /// images and cookies of the mail that was read stay in it.
    ///
    /// The wait has a bound. WebKit answers from its own processes and
    /// nothing bounds that answer, and the durable cleanup awaits this with
    /// the auth-transition gate held and its reset marker still to hand over:
    /// an answer that never came would leave the sign-out unfinished and
    /// every later sign-in waiting on the gate, which is why
    /// `signOutAndDisconnect` does not await `GIDSignIn.disconnect` either.
    /// The fresh-install cleanup awaits it before the app has started. Past
    /// the bound the cleanup goes on and the removal is left to finish by
    /// itself: what it removes then is a cache.
    private static func clearWebViewData() async {
        let finished = await withSoftTimeout(seconds: webViewDataRemovalTimeout) {
            await removeAllWebViewData()
            return true
        }
        if finished == nil {
            Log.warning(
                "Web view data removal did not finish in time; continuing the cleanup without it",
                category: .auth
            )
        }
    }

    @MainActor
    private static func removeAllWebViewData() async {
        await WKWebsiteDataStore.default().removeData(
            ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
            modifiedSince: .distantPast
        )
    }

    nonisolated static func googleTokenRevocationRequest(for token: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/revoke")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = "token=\(formURLEncodedValue(token))".data(using: .utf8)
        return request
    }

    private nonisolated static func formURLEncodedValue(_ value: String) -> String {
        let hexDigits = Array("0123456789ABCDEF")
        var encoded = ""
        encoded.reserveCapacity(value.utf8.count)

        for byte in value.utf8 {
            switch byte {
            case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2D, 0x2E, 0x5F, 0x7E:
                encoded.append(Character(UnicodeScalar(byte)))
            default:
                encoded.append("%")
                encoded.append(hexDigits[Int(byte >> 4)])
                encoded.append(hexDigits[Int(byte & 0x0F)])
            }
        }

        return encoded
    }

    private nonisolated static func revokeGoogleToken(_ token: String) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 15
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let request = googleTokenRevocationRequest(for: token)

        let (_, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200..<300).contains(httpResponse.statusCode) else {
            throw URLError(.badServerResponse)
        }
    }

    @MainActor
    func signOutAndDisconnect() async throws {
        do {
            try persistLocalCleanupRequirement()
        } catch {
            Log.error("Failed to persist the disconnect cleanup prerequisite", category: .auth, error: error)
            throw AuthError.cleanupPrerequisitePersistenceFailed(error)
        }
        let removalRequest = registerAccountRemovalRequest()
        outboundTaskRegistry.closeAdmission()
        cancelBackgroundTaskRequests()
        await beginAuthenticationTransition(.signOutAndDisconnect)
        defer {
            cancelBackgroundTaskRequests()
            finishAccountRemovalRequest(removalRequest)
            endAuthenticationTransition()
        }

        // Keep admitted sends and their durable ambiguity records intact until
        // every live outbound owner has reconciled and released its reservation.
        var revocationToken: String?
        var disconnectError: Error?
        await removeAccountState(
            clearingSession: .signedOutFields,
            beforeGoogleSignOut: {
                // Capture the old credential before local SDK sign-out clears it. Use
                // a bounded token-based request below instead of GIDSignIn.disconnect:
                // the SDK callback has no finite bound and can mutate global sign-in
                // state after a new account authenticates.
                revocationToken = self.refreshToken ?? self.accessToken
            },
            destructiveCleanup: {
                await self.completeDurableLocalCleanupForAccountRemoval(
                    failureMessage: "Failed to clear Core Data during disconnect",
                    removalRequest: removalRequest
                )
            },
            beforeEndingQuiescence: {
                do {
                    guard let revocationToken, !revocationToken.isEmpty else {
                        throw AuthError.noAccessToken
                    }
                    try await self.revokeGoogleToken(revocationToken)
                    disconnectError = nil
                } catch {
                    disconnectError = error
                }
            }
        )
        Log.info("Disconnect cleanup completed", category: .auth)

        if let disconnectError {
            throw disconnectError
        }
    }

    nonisolated func withFreshToken() async throws -> String {
        // Delegate to TokenManager for centralized token management
        let tokenManager = await MainActor.run { self.tokenManager }
        return try await tokenManager.getCurrentToken()
    }

    nonisolated static func normalizedLoginHint(_ value: String?) -> String? {
        guard let value else { return nil }

        let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedValue.isEmpty ? nil : trimmedValue
    }

    /// Ensures authenticated UI can never be published over another
    /// account's surviving local store. The caller owns the account-transition
    /// lease for this entire operation.
    ///
    /// It also decides where the mailbox starts. A store it resets starts now
    /// (`performDurableLocalCleanup`). A store an interactive sign-in finds
    /// empty starts now as well: the sign-out before it moved the start to the
    /// sign-out, and mail that arrived while signed out is not brought back.
    /// A restored session that finds the store empty moves nothing: its
    /// sign-in already set the start, and the launch after a sign-in whose
    /// first sync saved nothing must not skip the mail in between.
    func prepareLocalStoreForAuthenticatedAccount(
        _ accountEmail: String?,
        entry: AuthenticatedAccountEntry = .restoredSession
    ) async throws {
        guard let normalizedEmail = Self.normalizedLoginHint(accountEmail) else {
            throw AuthError.missingAccountEmail
        }

        let hasCleanupRequirement: Bool
        do {
            hasCleanupRequirement = try hasPersistedLocalCleanupRequirement()
        } catch {
            // A Keychain read failure cannot prove that a crash-durable reset
            // marker is absent. Refuse to publish an account until a later
            // attempt can distinguish "missing" from "temporarily unreadable."
            // Nothing has been changed, so a launch restore keeps its session
            // for that attempt (`AuthRestorePreparationPolicy`).
            throw AuthError.localAccountIsolationFailed(.markerUnreadable, error)
        }
        var resetRequired = hasCleanupRequirement
        var foundEmptyStore = false
        var removesFilesLeftByStoreRecovery = false
        if !resetRequired {
            let storeInspection: LocalMailboxStoreInspection
            do {
                storeInspection = try await inspectLocalMailboxStore()
            } catch {
                throw AuthError.localAccountIsolationFailed(.storeUninspectable, error)
            }

            // This app owns one account-wide store. A matching row is not
            // sufficient if any other Account row survived an older failed
            // teardown, because conversations are not filtered by account.
            // Likewise, an absent Account row is safe only when the rest of the
            // mailbox store and canonical HTML directory are genuinely empty;
            // orphaned rows/files have no account predicate and would otherwise
            // publish under the new login.
            if storeInspection.accountEmails.isEmpty {
                if storeInspection.hasAccountScopedRows {
                    resetRequired = true
                } else if storeInspection.hasAccountScopedFiles {
                    // The one exception: the store this account's mailbox was
                    // in was removed by a recovery reset, not a sign-out
                    // (`StoreRecoveryResetMarker`). The files are this
                    // account's and are removed, but the store is not reset
                    // again and the mailbox start does not move. Anything
                    // short of proof (no marker, an unreadable or different
                    // keychain account, any row) is the full cleanup.
                    if isStoreRecoveryOfAccount(normalizedEmail) {
                        removesFilesLeftByStoreRecovery = true
                    } else {
                        resetRequired = true
                    }
                } else {
                    foundEmptyStore = true
                }
            } else {
                resetRequired = storeInspection.accountEmails.contains {
                    $0.caseInsensitiveCompare(normalizedEmail) != .orderedSame
                }
            }
        }

        if removesFilesLeftByStoreRecovery {
            do {
                try await removeMailboxFilesLeftByStoreRecovery()
            } catch {
                throw AuthError.localAccountIsolationFailed(.recoveryFileRemovalFailed, error)
            }
            recordMailboxStart(movesAtNextSignIn: false)
            return
        }

        guard resetRequired else {
            // Only where the mailbox was emptied on purpose, or by an earlier build that wrote
            // no marker: a store the device lost while signed in (a restore that left the store
            // out of the backup, then a sign-in after the restore could not publish) keeps its
            // start and re-lists up to `initialSyncMaxWindow`. Until 2026-11-28 every
            // interactive sign-in into an empty store moved it, and such a restore kept five
            // minutes of mail (architecture review 2026-11, security-privacy#5's review).
            if foundEmptyStore, entry == .interactiveSignIn, signInMovesMailboxStart {
                restartMailboxStartTime()
            }
            // An empty store says nothing about whose sync defaults are left: after a restore that
            // left the store out, or a ladder reset with no files left, they are the previous
            // session's, and a different account signing in carried that account's deferred
            // missed-message IDs, its missed-message cursor and its last-sync and reconciliation
            // times into its own session (harmless, as the IDs 404 and the windows are bounded,
            // but the other account's identifiers; 532's re-review, P3-3). The keychain still
            // names the previous session's account here (the new one is saved after this gate),
            // and is read only for an empty store, so an ordinary launch reads nothing more.
            if foundEmptyStore, !keychainNamesAccount(normalizedEmail) {
                clearAccountScopedSyncDefaults()
                // What a contact pass owed the previous session's conversations, which this
                // store no longer holds (contacts-person#3's third review, P3).
                ContactUnificationOwedAddresses.forget(in: userDefaults)
            }
            recordMailboxStart(movesAtNextSignIn: false)
            // The gate has decided this store: a marker left by a recovery
            // reset says nothing about any later one.
            StoreRecoveryResetMarker.clear(in: userDefaults)
            return
        }

        // Persist the requirement in Keychain before touching the store. A
        // process crash or reset failure therefore cannot let a later sign-in
        // skip the remaining store/file cleanup.
        do {
            try persistLocalCleanupRequirement()
        } catch {
            throw AuthError.localAccountIsolationFailed(.resetRequired, error)
        }
        do {
            try await performDurableLocalCleanup()
        } catch {
            throw AuthError.localAccountIsolationFailed(.resetFailed, error)
        }
        // The cleanup moved the start for this account; from here a lost store keeps it.
        recordMailboxStart(movesAtNextSignIn: false)
    }

    /// Whether the empty store beside stored files is this account's mailbox
    /// after a recovery reset: the marker is set, and the keychain, which
    /// still holds the previous session's account at this point (the new
    /// session's is saved only after this gate), names `normalizedEmail`. A
    /// keychain that cannot be read is not that proof, and gets the full
    /// cleanup, as before this exception existed. Throwing instead was ruled
    /// out when every failed preparation cleared the failed Google session
    /// (`clearFailedGoogleSession`), which deletes the keychain's account, so
    /// the next attempt would have run the full cleanup anyway, with the user
    /// signed out as well. A restore now keeps the session for a stage that
    /// changed nothing (`AuthRestorePreparationPolicy`), so an unreadable
    /// keychain here could be thrown as one and left to a later attempt; that
    /// has not been decided, and the full cleanup stays.
    private func isStoreRecoveryOfAccount(_ normalizedEmail: String) -> Bool {
        StoreRecoveryResetMarker.isMarked(in: userDefaults) && keychainNamesAccount(normalizedEmail)
    }

    /// Whether the keychain names `normalizedEmail` as its account. A keychain that cannot be
    /// read, or names none, does not.
    private func keychainNamesAccount(_ normalizedEmail: String) -> Bool {
        guard let persisted = try? keychainService.loadString(for: KeychainService.Key.googleUserEmail.rawValue),
              let persistedEmail = Self.normalizedLoginHint(persisted) else {
            return false
        }
        return persistedEmail.caseInsensitiveCompare(normalizedEmail) == .orderedSame
    }

    /// The account cleanup reduced to its files, for the store a recovery
    /// reset removed (`isStoreRecoveryOfAccount`). The bodies and attachments
    /// name rows that no longer exist and are removed before anything is
    /// published, as the full cleanup removes them. Not done: the credential
    /// cleanup, the second store reset (which would remove every backup,
    /// the reset's own included) and the move of the mailbox start, so the
    /// next initial sync lists up to `SyncConfig.initialSyncMaxWindow` from
    /// the start the mailbox already had. No durable marker is written: a
    /// crash here leaves the recovery marker, and the next launch takes this
    /// branch again. A throw here fails the restore
    /// (`LocalAccountIsolationStage.recoveryFileRemovalFailed`), whose catch
    /// clears the failed Google session and with it the keychain's account, so
    /// the next attempt runs the full cleanup: a failure costs what the full cleanup
    /// always cost, never isolation. The account-scoped sync defaults are kept,
    /// as a ladder reset with no files on disk always kept them, and the
    /// initial sync that refills the store does not read the last-sync time.
    private func removeMailboxFilesLeftByStoreRecovery() async throws {
        Log.info("The store was reset by recovery for this account; removing its orphaned mailbox files only", category: .auth)
        try await cleanupHTMLContent()
        try await deleteAttachmentFiles()
        await clearAttachmentCache()
        // A sign-out that arrived while this was suspended owns the teardown.
        guard pendingAccountRemovalRequests.isEmpty else {
            throw CancellationError()
        }
        StoreRecoveryResetMarker.clear(in: userDefaults)
    }

    func currentOrPersistedUserEmail() -> String? {
        if let userEmail {
            return userEmail
        }

        do {
            return try keychainService.loadString(for: KeychainService.Key.googleUserEmail.rawValue)
        } catch let error as KeychainError {
            if case .itemNotFound = error {
                return nil
            }

            Log.error("Failed to load persisted user email", category: .auth, error: error)
            return nil
        } catch {
            Log.error("Failed to load persisted user email", category: .auth, error: error)
            return nil
        }
    }

    /// App-owned credentials support background access only after the Google
    /// SDK session has restored. Presence therefore identifies remnants to
    /// clean, while any non-item-not-found error remains indeterminate. The
    /// two token items are written by no build since 2026-11-28
    /// (`TokenManager.adoptTokens`) and stay here on purpose: an earlier
    /// build's are deleted only once a session is adopted or cleared, and one
    /// that cannot be read must still keep this probe indeterminate.
    private func hasPersistedBackgroundCredentialMaterial() throws -> Bool {
        for key in [
            KeychainService.Key.googleAccessToken,
            .googleRefreshToken,
            .googleUserEmail
        ] {
            do {
                _ = try keychainService.load(for: key.rawValue)
                return true
            } catch KeychainError.itemNotFound {
                continue
            }
        }
        return false
    }

    /// Whether this device has definitively concluded signed out.
    ///
    /// Not equivalent to `currentOrPersistedUserEmail() == nil`, which also
    /// returns nil when the keychain read *fails* and treats an orphaned email
    /// as live without consulting SDK evidence. Positive account-removal intent
    /// is definitive because it is persisted before the in-process request is
    /// registered. Every live/transitioning signal and every unreadable
    /// credential source otherwise fails safe as possibly authenticated.
    ///
    /// The raw SDK-keychain check protects legacy upgrades. GoogleSignIn's
    /// Boolean `hasPreviousSignIn()` suppresses keychain/unarchive errors. A
    /// readable app credential may be an orphan but cannot restore without the
    /// SDK session, while any unreadable app or SDK source remains possibly live.
    func isDurablySignedOut() -> Bool {
        // Registration follows the successful durable marker write without a
        // MainActor suspension, so this is positive sign-out evidence even
        // before the async account drains have cleared published state.
        if isAccountRemovalRequested || isSignedOutCleanupActive {
            return true
        }

        guard !isAuthenticated, currentUser == nil, userEmail == nil else {
            return false
        }

        // Interactive sign-in and restore temporarily have no published or
        // persisted app credentials. Do not infer absence while either is
        // still capable of publishing a session.
        guard !isAuthenticationTransitionActive else {
            return false
        }

        if userDefaults.bool(forKey: Self.localStoreResetRequiredKey)
            || userDefaults.bool(forKey: Self.credentialCleanupRequiredKey) {
            return true
        }

        do {
            if try hasPersistedDurableSignedOutState()
                || hasPersistedLocalCleanupRequirement()
                || hasPersistedCredentialCleanupRequirement() {
                return true
            }
        } catch {
            Log.warning(
                "Treating unreadable account-removal intent as a possibly-live session",
                category: .auth
            )
            return false
        }

        do {
            _ = try hasPersistedBackgroundCredentialMaterial()
        } catch {
            Log.warning(
                "Treating unreadable persisted app credentials as a possibly-live session",
                category: .auth
            )
            return false
        }

        guard !hasPreviousGoogleSignIn() else {
            return false
        }

        switch googleSignInKeychainPresence() {
        case .absent:
            return true
        case .present, .indeterminate:
            return false
        }
    }

    /// Makes a restored or signed-in session the one the app works for: its
    /// address in the keychain, where a launch reads it before any session is
    /// published (`currentOrPersistedUserEmail`, the isolation gate's
    /// recovery check), the durable signed-out verdict consumed, and its
    /// access token adopted by `TokenManager`, in memory only.
    ///
    /// Until 2026-11-28 every restore also wrote both tokens to the app's own
    /// keychain items and rewrote the address, inside the cleanup marker's
    /// transaction: about nine keychain calls on the main actor at every
    /// launch, and a kill between the marker's write and its removal signed
    /// the user out at the next launch (architecture review 2026-11,
    /// `account-boundary-auth#4`). Now the tokens are not written, and the
    /// address is written only where `needsMarkedCredentialWrite` says so, so
    /// an ordinary launch reads the cleanup marker and the address and removes
    /// the verdict, both normally already gone (with `TokenManager`'s
    /// once-a-process deletes of the items earlier builds wrote): no write,
    /// and no transaction for a kill to interrupt.
    func persistSessionForBackgroundAccess(
        accessToken: String,
        expirationDate: Date,
        email: String?
    ) throws {
        if let email, needsMarkedCredentialWrite(email) {
            // This marker turns the two-key write (the address, then the
            // verdict's removal) into a crash-safe transaction. A launch
            // interrupted after a partial write clears the rejected session
            // before considering SDK restore state.
            try persistCredentialCleanupRequirement()
            try persistUserEmailForBackgroundAccess(email)
            // The app-owned sign-out verdict outlives GoogleSignIn keychain errors.
            // Consume it only after the replacement session is fully persisted;
            // if deletion fails, the credential transaction remains marked and the
            // caller rejects this partial sign-in rather than silently disabling BG sync.
            try clearDurableSignedOutState()
            try clearCredentialCleanupRequirement()
            userDefaults.set(true, forKey: Self.userEmailWrittenForBackgroundAccessKey)
        } else {
            // The address is already this session's and no cleanup marker is
            // set, so the verdict's removal is the only write, and one
            // operation needs no marker. It is made every time, never only
            // after reading a verdict: a launch that found the verdict and
            // could not delete the address (`resumeDurableSignedOutStateIfNeeded`,
            // whose `performDurableCredentialCleanup` throws then) leaves both
            // with no marker, and a sign-in as the same account must consume
            // it. A failed removal throws, and the caller rejects the session.
            try clearDurableSignedOutState()
        }
        // Last, after everything that can fail, so a refused session's token
        // is never the one requests are given. The adoption retires the
        // previous credentials' refreshes (`TokenManager`'s epoch).
        tokenManager.adoptTokens(access: accessToken, expirationDate: expirationDate)
    }

    /// Whether `persistSessionForBackgroundAccess` writes the address again,
    /// inside the cleanup marker's transaction, rather than only removing the
    /// verdict. Three things make it, cheapest first:
    ///
    /// - Once an install (`userEmailWrittenForBackgroundAccessKey`): an
    ///   address a build before April 2026 stored with another accessibility
    ///   is readable only while the device is unlocked. Every launch since
    ///   then rewrote it with `afterFirstUnlockThisDeviceOnly` (3ee46556), so
    ///   the first foreground launch healed it, and nothing else would now:
    ///   a locked background launch could not read it, would try the rewrite
    ///   and fail, and the caller would sign the user out.
    /// - A credential-cleanup marker that is set, or cannot be read. Only this
    ///   transaction's end consumes one, and a cleanup that could not delete
    ///   the address leaves one beside it (`clearFailedGoogleSession`, an
    ///   interrupted credential cleanup): left in place, the next launch
    ///   finishes that cleanup and signs this session out.
    /// - A stored address that differs or cannot be read.
    private func needsMarkedCredentialWrite(_ email: String) -> Bool {
        if !userDefaults.bool(forKey: Self.userEmailWrittenForBackgroundAccessKey) {
            return true
        }
        if (try? hasPersistedCredentialCleanupRequirement()) != false {
            return true
        }
        return !persistedUserEmailMatches(email)
    }

    /// Whether the keychain already holds `email` as the session's address.
    /// One that is missing or cannot be read is not, and is written again, as
    /// every restore wrote it before.
    private func persistedUserEmailMatches(_ email: String) -> Bool {
        do {
            return try keychainService.loadString(for: KeychainService.Key.googleUserEmail.rawValue) == email
        } catch KeychainError.itemNotFound {
            return false
        } catch {
            Log.warning("Could not read the stored account address; writing it again", category: .auth)
            return false
        }
    }

    func persistUserEmailForBackgroundAccess(_ email: String?) throws {
        guard let email else {
            return
        }

        try keychainService.saveString(
            email,
            for: KeychainService.Key.googleUserEmail.rawValue,
            withAccess: .afterFirstUnlockThisDeviceOnly
        )
    }

    private func hasRequiredGmailScope(_ user: GIDGoogleUser) -> Bool {
        let grantedScopes = Set(user.grantedScopes ?? [])
        return grantedScopes.contains(GoogleConfig.gmailModifyScope)
    }

    private func publishAuthenticatedSession(
        _ user: GIDGoogleUser,
        recordsCompletedSignIn: Bool
    ) {
        currentUser = user
        userEmail = user.profile?.email
        userName = user.profile?.name
        accessToken = user.accessToken.tokenString
        if recordsCompletedSignIn {
            userDefaults.set(true, forKey: "hasCompletedSignIn")
        }
        requiresReauthentication = false
        heldAccount = nil
        isAuthenticated = true
    }

    func requireReauthentication() {
        guard isAuthenticated else { return }
        requiresReauthentication = true
    }

    private func clearAuthState() {
        currentUser = nil
        userEmail = nil
        userName = nil
        heldAccount = nil
        requiresReauthentication = false
        isAuthenticated = false
        accessToken = nil
    }

    /// Discards a restored session whose account-scoped reopen latched closed.
    ///
    /// A restore stages live credentials before the reopen sequence runs (the
    /// account's address, the consumed verdict, the adopted token), so a
    /// refused reopen leaves them for an account that was never published.
    /// Call this **only** for the disposition
    /// `AuthRestoreReopenPolicy` maps to `.discardCredentials`: the other
    /// refusal causes are either retryable with exactly these credentials or
    /// already owned by a superseding sign-out. The caller runs this while
    /// quiescence is still held and never publishes a session afterwards, so
    /// pending-action recovery must not be signalled.
    func discardRestoredSessionAfterFailedReopen() -> AuthRestoreOutcome {
        Log.error(
            "Failed to reopen account work for a restored session; discarding staged credentials",
            category: .auth
        )
        return clearFailedGoogleSession() ? .terminalNoSession : .retryableFailure
    }

    @discardableResult
    private func clearFailedGoogleSession() -> Bool {
        // Persist both the cleanup transaction and the long-lived signed-out
        // verdict before mutating the SDK session. If the process dies after
        // `signOutGoogleSession()`, launch recovery can still finish the reject.
        var firstError: Error?
        do {
            try persistCredentialCleanupRequirement()
        } catch {
            firstError = error
            userDefaults.set(true, forKey: Self.credentialCleanupRequiredKey)
            Log.error("Failed to persist rejected-session cleanup prerequisite", category: .auth, error: error)
        }
        do {
            try persistDurableSignedOutState()
        } catch {
            firstError = firstError ?? error
            Log.error("Failed to persist durable signed-out state", category: .auth, error: error)
        }

        signOutGoogleSession()
        clearAuthState()
        userDefaults.removeObject(forKey: "hasCompletedSignIn")
        clearAccountScopedSyncDefaults()
        // Every caller concludes signed out with credentials cleared, so any
        // pending BGTask request is the same perpetual no-op wake sign-out
        // disarms. All call sites hold quiescence, and clearAuthState() above
        // dropped the flag the scene arm re-checks in the same MainActor
        // slice as its submits — an in-flight arm either already submitted
        // (swept here) or arms nothing.
        cancelBackgroundTaskRequests()

        do {
            try tokenManager.clearTokens()
        } catch {
            firstError = error
            Log.error("Failed to clear tokens after rejected sign-in", category: .auth, error: error)
        }
        do {
            try keychainService.delete(for: KeychainService.Key.googleUserEmail.rawValue)
        } catch {
            firstError = firstError ?? error
            Log.error("Failed to clear persisted email after rejected sign-in", category: .auth, error: error)
        }

        guard firstError == nil else { return false }
        do {
            try clearCredentialCleanupRequirement()
            return true
        } catch {
            // The marker remains a safe false positive and will retry the
            // already-completed deletes on the next launch.
            Log.error("Failed to clear rejected-session cleanup prerequisite", category: .auth, error: error)
            return false
        }
    }

    /// Ends a launch restore's hold, or holds the account, as the restore ends.
    ///
    /// A failure that kept the credentials holds the account unless a session is
    /// published (an interactive sign-in got there first) or a sign-out has been asked
    /// for, which owns the account from then on. Every other ending lets it go.
    private func concludeLaunchRestoreHold(_ failure: HeldAccount.Failure?) {
        guard let failure, !isAuthenticated, !isAccountRemovalRequested else {
            heldAccount = nil
            return
        }
        // A hold kept through an unreadable marker is rebuilt right after a keychain
        // read failed; the address it already had stays when this read fails too.
        heldAccount = HeldAccount(
            email: currentOrPersistedUserEmail() ?? heldAccount?.email,
            failure: failure
        )
        Log.info(
            "Launch restore held the account (\(failure == .cannotConnect ? "cannot connect" : "could not restore"))",
            category: .auth
        )
    }

    /// Whether a restore error means Google could not be reached, which is what holds the
    /// account and retries the restore. Every other error that is not a revocation keeps
    /// the credentials too, but is neither held nor retried.
    ///
    /// - Any `NSURLErrorDomain` error (offline, a timeout, DNS, TLS, a dropped link).
    /// - AppAuth's network error (`OIDErrorCodeNetworkError` -5), which wraps the
    ///   transport's error, and its server error (`OIDErrorCodeServerError` -6), which
    ///   wraps an HTTP error the endpoint answered without OAuth JSON (a 5xx page, a
    ///   proxy's or captive portal's answer; a 4xx of that kind is counted too).
    /// - Google's token endpoint answering `server_error` (-7) or
    ///   `temporarily_unavailable` (-8).
    /// - Otherwise the error's underlying error, if any, is asked the same, which is
    ///   how a userinfo fetch's transport error (GTMSessionFetcher passes those through)
    ///   is recognized.
    nonisolated static func isConnectivityRestoreError(_ error: Error) -> Bool {
        let error = error as NSError
        switch error.domain {
        case NSURLErrorDomain:
            return true
        case "org.openid.appauth.general" where error.code == -5 || error.code == -6:
            return true
        case "org.openid.appauth.oauth_token" where error.code == -7 || error.code == -8:
            return true
        default:
            guard let underlying = error.userInfo[NSUnderlyingErrorKey] as? Error else {
                return false
            }
            return isConnectivityRestoreError(underlying)
        }
    }

    nonisolated static func isCredentialInvalidatingRestoreError(_ error: Error) -> Bool {
        let error = error as NSError
        return (error.domain == kGIDSignInErrorDomain && error.code == -4)
            || (error.domain == "org.openid.appauth.oauth_token" && error.code == -10)
    }

    /// Reopens every account-scoped subsystem, all-or-none.
    ///
    /// Anything but `.reopened` means no authenticated session may be
    /// published. The distinct refusal cases exist because callers must treat
    /// them differently — see `AuthRestoreReopenPolicy`.
    func reopenAccountWork(after transition: OutboundAccountTransition) async -> AccountWorkReopenOutcome {
        do {
            try await reopenHTMLContent()
        } catch {
            Log.error("Failed to reopen account HTML storage", category: .auth, error: error)
            // Reopening is an all-or-none account boundary. A late failure
            // must close anything the reopen sequence admitted before the
            // transition releases quiescence.
            do {
                try await cleanupHTMLContent()
            } catch {
                Log.error("Failed to roll back partial HTML reopen", category: .auth, error: error)
            }
            return .transientFailure
        }
        await reopenParticipantCaches()
        guard await reopenDownloads() else {
            // A leaked download or file operation kept attachment admission
            // closed. Reopening is all-or-none, so roll back in the same order
            // a superseded transition does rather than publishing a session
            // whose attachment work can never start.
            Log.error("Failed to reopen account download admission", category: .auth)
            await rollBackReopenedAccountWork(after: "refused download reopen")
            return .latchedRefusal
        }
        switch outboundTaskRegistry.reopenAdmission(after: transition) {
        case .reopened:
            return .reopened
        case .supersededByNewerTransition:
            // A newer account transition superseded this one while the async
            // reopen sequence was yielding. Return every component to the
            // closed state so the stale transition cannot expose partial work
            // during the newer teardown.
            await rollBackReopenedAccountWork(after: "stale reopen")
            return .supersededByAccountRemoval
        case .undrainedSends:
            // The transition is still current, but a send reservation survived
            // the cancelAndAwaitAll() drain. No queued sign-out exists to own
            // credential cleanup, so reporting supersession here would be
            // false; this is the same latched shape as a refused download
            // reopen and takes the same all-or-none rollback.
            Log.error("Failed to reopen outbound admission: send reservation never drained", category: .auth)
            await rollBackReopenedAccountWork(after: "refused outbound reopen")
            return .latchedRefusal
        }
    }

    /// Rolls back every subsystem `reopenAccountWork(after:)` already
    /// admitted, in the reverse of reopen order, so a refused transition
    /// cannot expose partial work. Serves only that function's three
    /// full-rollback refusal legs; the `.transientFailure` leg (HTML only)
    /// and `reopenPreSignInAccountWork`'s deliberately partial rollback keep
    /// their own shapes.
    private func rollBackReopenedAccountWork(after failureContext: String) async {
        await cleanupDownloads()
        await clearParticipantCaches()
        do {
            try await cleanupHTMLContent()
        } catch {
            Log.error("Failed to roll back account work after \(unredacted: failureContext)", category: .auth, error: error)
        }
    }

    private func reopenPreSignInAccountWork(after transition: OutboundAccountTransition) async {
        await reopenParticipantCaches()
        if await reopenDownloads() == false {
            // Deliberately NOT all-or-none, unlike reopenAccountWork(after:).
            // This path restores the account that is still published — a failed
            // sign-in never replaced it — and the caller has no way to unpublish
            // it. Refusing outbound admission here would leave a live session
            // permanently unable to send; a latched attachment registry only
            // costs downloads and imports until relaunch. Degrade, don't widen.
            Log.error("Failed to reopen download admission for the pre-sign-in account", category: .auth)
        }
        switch outboundTaskRegistry.reopenAdmission(after: transition) {
        case .reopened:
            break
        case .supersededByNewerTransition:
            // A newer transition superseded this failed sign-in while its
            // Google UI was active. Roll back every stale account-work reopen.
            await cleanupDownloads()
            await clearParticipantCaches()
        case .undrainedSends:
            // Same degrade-don't-widen shape as the refused download reopen
            // above: no newer transition exists whose teardown a rollback
            // would protect, so closing downloads and caches would only strip
            // the still-published session of the capabilities it retains.
            // Sending alone is lost — draining never reopens admission, so
            // the latch holds until the next auth transition's
            // drain-then-reopen cycle or a relaunch, not until the leaked
            // reservation unwinds.
            Log.error("Failed to reopen outbound admission for the pre-sign-in account", category: .auth)
        }
    }

    private func performDurableLocalCleanup(
        removalRequest: AccountRemovalRequest? = nil
    ) async throws {
        // Try every independent cleanup even when one fails, but retain the
        // durable marker until all credential, store, and file work succeeds.
        // This prevents a transient Keychain failure from becoming the sole
        // unretried remnant of an account transition.
        var firstError: Error?
        do {
            try performDurableCredentialCleanup()
        } catch {
            firstError = error
        }
        do {
            try await cleanupHTMLContent()
        } catch {
            firstError = firstError ?? error
        }
        // This is deliberately before the store reset. The close operation
        // invalidates admission and drains suspended Person/photo work, so an
        // old context cannot save into the replacement account's store.
        await clearParticipantCaches()
        do {
            try await resetCoreDataStore()
        } catch {
            firstError = firstError ?? error
        }
        // The alias caches are built from the Account row the reset just removed, and
        // every store reset of an account transition comes through here: the removal
        // paths and a sign-in over another account's store alike (the launch-time
        // resets run before any session, with nothing cached yet). After the reset,
        // never before it (`ProductionAliasCacheAccountTransition`).
        await invalidateAccountAliasCaches()
        do {
            try await deleteAttachmentFiles()
        } catch {
            firstError = firstError ?? error
        }
        await clearAttachmentCache()
        if let firstError {
            throw firstError
        }

        // These defaults are part of the same account-scoped transaction as
        // the store and files. Flush their removal before deleting the durable
        // marker so a crash can never expose a reset store with the previous
        // account's recovery windows or continuation cursor.
        clearAccountScopedSyncDefaults()
        // With the store they describe; never beside a store that is kept.
        ContactUnificationOwedAddresses.forget(in: userDefaults)
        BackgroundSyncStateManager.clearContinuationState(in: userDefaults)
        // The mailbox that started at the old timestamp is gone. Whatever is
        // synced into the empty store next starts here, not at the app's first
        // launch: left in place, the old start let the next sign-in's initial
        // sync list up to `SyncConfig.initialSyncMaxWindow` of the mail this
        // cleanup just removed.
        restartMailboxStartTime()
        // And the next interactive sign-in into this empty store moves it again, to the
        // sign-in (`SyncConfig.mailboxStartsAtNextSignInKey`).
        recordMailboxStart(movesAtNextSignIn: true)
        if let removalRequest {
            // An earlier removal can complete its destructive work while a
            // later removal remains queued. The shared marker belongs to both;
            // only the final pending request may consume it.
            guard pendingAccountRemovalRequests.count == 1,
                  pendingAccountRemovalRequests.contains(removalRequest) else {
                return
            }
        } else {
            // Account preparation or launch recovery does not own an in-process
            // removal request. A removal that arrived while this cleanup was
            // suspended supersedes it and retains the marker for its own turn.
            guard pendingAccountRemovalRequests.isEmpty else {
                throw CancellationError()
            }
        }

        // Hand the transaction from "cleanup still required" to the durable
        // signed-out verdict before consuming the former marker. There is no
        // crash point at which both are absent, and a failed second write keeps
        // launch recovery armed instead of reporting that sign-out never began.
        try persistDurableSignedOutState()
        try clearPersistedCleanupRequirement(
            key: .localStoreResetRequired,
            defaultsKey: Self.localStoreResetRequiredKey
        )
        // The store was reset again, and every backup with it.
        StoreRecoveryResetMarker.clear(in: userDefaults)
    }

    /// How a removal path clears the session's own state at its step of `removeAccountState`.
    private enum AccountRemovalSessionClear {
        /// The six fields, the hold left alone: the sign-outs clear the hold when they register
        /// their removal request (`registerAccountRemovalRequest`), and the interrupted account
        /// removal runs inside the restore, which decides the hold where it ends.
        case signedOutFields
        /// `clearAuthState()`, which clears the hold too: the interrupted credential cleanup.
        case authState
    }

    /// The body every account removal runs, in this order and only here: the two sign-outs
    /// (`signOut`, `signOutAndDisconnect`) and the crash-resume pair
    /// (`resumeInterruptedAccountRemovalIfNeeded`, `resumeInterruptedCredentialCleanupIfNeeded`).
    /// Until 2026-11-29 each wrote it out by hand, and the copies had drifted twice (architecture
    /// review 2026-11, invariant-enforcement#1).
    ///
    /// It takes no gate, registers no removal request, persists no marker and closes no
    /// admission: each entry does those itself, at the point its own rules require (a sign-out
    /// persists its marker and closes admission before its first await, then takes the gate; the
    /// resumes run inside `restorePreviousSignIn`'s ownership, which takes no gate of its own), so
    /// the resumes can call this without waiting on the non-reentrant gate. Each entry also keeps
    /// its sweeps of background requests before and after this, and its own return.
    ///
    /// The four differences between the entries are its parameters, at their exact points:
    /// `clearingSession`; `beforeGoogleSignOut`, which runs synchronously between the drains and
    /// the Google sign-out (the disconnect captures the token to revoke there, before the sign-out
    /// clears it); `destructiveCleanup`, whose answer this returns; and `beforeEndingQuiescence`,
    /// which runs once that answer is known and before quiescence ends (the disconnect revokes the
    /// token there). The closures are the main actor's, like their callers, so calling one switches
    /// no executor: each path suspends exactly where it did when it was written out.
    @discardableResult
    private func removeAccountState(
        clearingSession sessionClear: AccountRemovalSessionClear,
        beforeGoogleSignOut: @MainActor () -> Void = {},
        destructiveCleanup: @MainActor () async -> Bool,
        beforeEndingQuiescence: (@MainActor () async -> Void)? = nil
    ) async -> Bool {
        // Acquire the account-transition boundary and drain every old-account writer before
        // anything is cleared. A durable marker (a sign-out's, or the one a resume found) already
        // records the removal, so a process killed in here resumes the same ordered drain.
        await syncRunCoordinator.beginQuiescence()
        await outboundTaskRegistry.cancelAndAwaitAll()
        await resetPendingActionRetryState()
        resetSyncStorageState()
        await clearParticipantCaches()
        beforeGoogleSignOut()

        // Through the seam, as every path signs Google out: a test's stub must cover this too.
        // Called directly, the SDK would delete the real "auth" keychain item, which in a Mac test
        // host is the installed MushMail's Google session (inferred from the shared keychain
        // group, not measured; architecture review 2026-11, account-boundary-auth#5).
        signOutGoogleSession()
        switch sessionClear {
        case .signedOutFields:
            currentUser = nil
            userEmail = nil
            userName = nil
            isAuthenticated = false
            requiresReauthentication = false
            accessToken = nil
        case .authState:
            clearAuthState()
        }
        // Account-scoped sync state goes before the destructive cleanup and anything after it
        // (the disconnect's revocation can fail): a later sign-in must never inherit this
        // account's sync strikes or its "we synced recently" timestamps.
        clearAccountScopedSyncDefaults()

        // Clear the sign-in flag
        userDefaults.removeObject(forKey: "hasCompletedSignIn")
        BackgroundSyncStateManager.clearContinuationState(in: userDefaults)
        // Disarm pending background sync wakes. This runs after
        // isAuthenticated is false and inside quiescence, so neither the
        // scene handler nor an in-flight background run can re-arm a request
        // behind this sweep: the scene arm re-checks its auth gate in the
        // same MainActor slice as its submits, so it either submitted before
        // this sweep (and is swept here) or observes the dropped flag and
        // arms nothing.
        cancelBackgroundTaskRequests()

        // Clear conversation cache to prevent leaking previous user's data
        clearConversationCaches()
        await invalidateAccountAliasCaches()

        // Clear attachment downloader tracking data
        await cleanupDownloads()

        let cleanupSucceeded = await destructiveCleanup()
        if let beforeEndingQuiescence {
            await beforeEndingQuiescence()
        }
        await syncRunCoordinator.endQuiescence()
        return cleanupSucceeded
    }

    private func performDurableCredentialCleanup() throws {
        var firstError: Error?
        do {
            try tokenManager.clearTokens()
        } catch {
            firstError = error
        }
        do {
            try keychainService.delete(for: KeychainService.Key.googleUserEmail.rawValue)
        } catch {
            firstError = firstError ?? error
        }
        if let firstError {
            throw firstError
        }
        try clearCredentialCleanupRequirement()
    }

    /// Rejects an SDK session that survived a previously completed sign-out.
    /// GoogleSignIn's `signOut()` ignores keychain deletion errors, so the
    /// app-owned verdict must win before automatic SDK restore is attempted.
    private func resumeDurableSignedOutStateIfNeeded(
        keepingHoldIfUnreadable heldFailure: inout HeldAccount.Failure?
    ) -> AuthRestoreOutcome? {
        let isDurablySignedOut: Bool
        do {
            isDurablySignedOut = try hasPersistedDurableSignedOutState()
        } catch {
            Log.warning("Could not read durable signed-out state; deferring restore", category: .auth)
            heldFailure = heldAccount?.failure
            return .retryableFailure
        }
        guard isDurablySignedOut else { return nil }

        signOutGoogleSession()
        clearAuthState()
        userDefaults.removeObject(forKey: "hasCompletedSignIn")
        clearAccountScopedSyncDefaults()
        BackgroundSyncStateManager.clearContinuationState(in: userDefaults)
        cancelBackgroundTaskRequests()

        do {
            try performDurableCredentialCleanup()
            return .terminalNoSession
        } catch {
            Log.error("Failed to clear credentials preserved after sign-out", category: .auth, error: error)
            return .retryableFailure
        }
    }

    /// Completes a sign-out that was interrupted after its durable marker was
    /// written. This runs even when Google has no previous session to restore.
    private func resumeInterruptedAccountRemovalIfNeeded() async -> InterruptedCleanupResumeResult? {
        let cleanupRequired: Bool
        do {
            cleanupRequired = try hasPersistedLocalCleanupRequirement()
        } catch {
            Log.warning("Could not determine whether account cleanup is pending; deferring restore", category: .auth)
            return InterruptedCleanupResumeResult(
                outcome: .retryableFailure,
                shouldSweepBackgroundTasksOnTransitionEnd: false,
                keepsExistingHold: true
            )
        }
        guard cleanupRequired else { return nil }
        do {
            // Migrate interrupted removals created before the durable marker
            // existed before consuming their older cleanup prerequisite.
            try persistDurableSignedOutState()
        } catch {
            Log.warning("Could not persist durable signed-out state; deferring cleanup", category: .auth)
            return InterruptedCleanupResumeResult(
                outcome: .retryableFailure,
                shouldSweepBackgroundTasksOnTransitionEnd: true
            )
        }
        isSignedOutCleanupActive = true
        defer {
            // The early sweep below can race a handler delivered while cleanup
            // suspends. Keep the positive verdict live through one final sweep.
            cancelBackgroundTaskRequests()
            isSignedOutCleanupActive = false
        }

        outboundTaskRegistry.closeAdmission()
        cancelBackgroundTaskRequests()
        let cleanupSucceeded = await removeAccountState(
            clearingSession: .signedOutFields,
            destructiveCleanup: {
                await self.completeDurableLocalCleanupForAccountRemoval(
                    failureMessage: "Failed to resume interrupted account cleanup"
                )
            }
        )
        return InterruptedCleanupResumeResult(
            outcome: cleanupSucceeded ? .terminalNoSession : .retryableFailure,
            shouldSweepBackgroundTasksOnTransitionEnd: false
        )
    }

    /// Completes a credential transaction interrupted during a rejected sign-in
    /// or restore. Unlike full account removal, the isolated local store and
    /// attachment files remain available for a later authenticated retry.
    private func resumeInterruptedCredentialCleanupIfNeeded() async -> InterruptedCleanupResumeResult? {
        let cleanupRequired: Bool
        do {
            cleanupRequired = try hasPersistedCredentialCleanupRequirement()
        } catch {
            Log.warning("Could not determine whether credential cleanup is pending; deferring restore", category: .auth)
            return InterruptedCleanupResumeResult(
                outcome: .retryableFailure,
                shouldSweepBackgroundTasksOnTransitionEnd: false,
                keepsExistingHold: true
            )
        }
        guard cleanupRequired else { return nil }
        do {
            try persistDurableSignedOutState()
        } catch {
            Log.warning("Could not persist durable signed-out state; deferring cleanup", category: .auth)
            return InterruptedCleanupResumeResult(
                outcome: .retryableFailure,
                shouldSweepBackgroundTasksOnTransitionEnd: true
            )
        }
        isSignedOutCleanupActive = true
        defer {
            cancelBackgroundTaskRequests()
            isSignedOutCleanupActive = false
        }

        outboundTaskRegistry.closeAdmission()
        cancelBackgroundTaskRequests()
        let cleanupSucceeded = await removeAccountState(
            clearingSession: .authState,
            destructiveCleanup: {
                // Synchronous, as it was: this closure is the main actor's, like its caller,
                // so calling it switches no executor and nothing in it suspends.
                do {
                    try self.performDurableCredentialCleanup()
                    return true
                } catch {
                    Log.error("Failed to resume interrupted credential cleanup", category: .auth, error: error)
                    return false
                }
            }
        )
        return InterruptedCleanupResumeResult(
            outcome: cleanupSucceeded ? .terminalNoSession : .retryableFailure,
            shouldSweepBackgroundTasksOnTransitionEnd: false
        )
    }

    /// Keychain is the crash-durable source of truth. UserDefaults remains as
    /// a compatibility mirror so installs that entered the pre-fix failure
    /// state still fail closed and retry cleanup.
    private func hasPersistedLocalCleanupRequirement() throws -> Bool {
        try hasPersistedCleanupRequirement(
            key: .localStoreResetRequired,
            defaultsKey: Self.localStoreResetRequiredKey
        )
    }

    private func hasPersistedCredentialCleanupRequirement() throws -> Bool {
        try hasPersistedCleanupRequirement(
            key: .credentialCleanupRequired,
            defaultsKey: Self.credentialCleanupRequiredKey
        )
    }

    private func hasPersistedDurableSignedOutState() throws -> Bool {
        do {
            _ = try keychainService.load(for: KeychainService.Key.durableSignedOut.rawValue)
            return true
        } catch KeychainError.itemNotFound {
            return false
        } catch {
            throw error
        }
    }

    private func hasPersistedCleanupRequirement(
        key: KeychainService.Key,
        defaultsKey: String
    ) throws -> Bool {
        // The defaults mirror is sufficient positive evidence and avoids a
        // protected-data Keychain read during early background launches.
        if userDefaults.bool(forKey: defaultsKey) {
            return true
        }
        do {
            _ = try keychainService.load(for: key.rawValue)
            return true
        } catch KeychainError.itemNotFound {
            return false
        } catch {
            // Unlike KeychainService.exists(), preserve indeterminate OSStatus
            // failures so callers can fail closed without destroying data.
            throw error
        }
    }

    private func persistLocalCleanupRequirement() throws {
        try keychainService.save(
            Data([1]),
            for: KeychainService.Key.localStoreResetRequired.rawValue,
            withAccess: .afterFirstUnlockThisDeviceOnly
        )
        userDefaults.set(true, forKey: Self.localStoreResetRequiredKey)
    }

    private func persistCredentialCleanupRequirement() throws {
        try keychainService.save(
            Data([1]),
            for: KeychainService.Key.credentialCleanupRequired.rawValue,
            withAccess: .afterFirstUnlockThisDeviceOnly
        )
        userDefaults.set(true, forKey: Self.credentialCleanupRequiredKey)
    }

    private func persistDurableSignedOutState() throws {
        try keychainService.save(
            Data([1]),
            for: KeychainService.Key.durableSignedOut.rawValue,
            withAccess: .afterFirstUnlockThisDeviceOnly
        )
    }

    private func clearDurableSignedOutState() throws {
        try keychainService.delete(for: KeychainService.Key.durableSignedOut.rawValue)
    }

    private func clearCredentialCleanupRequirement() throws {
        try clearPersistedCleanupRequirement(
            key: .credentialCleanupRequired,
            defaultsKey: Self.credentialCleanupRequiredKey
        )
    }

    private func clearPersistedCleanupRequirement(
        key: KeychainService.Key,
        defaultsKey: String
    ) throws {
        // Persist removal of the compatibility mirror while Keychain still
        // proves cleanup is pending. If the process dies after this flush but
        // before the final delete, the Keychain marker safely retries cleanup;
        // the inverse order could resurrect a stale defaults marker after a
        // new account or credential set had already been published.
        // synchronize() is a best-effort flush only: on modern iOS it is a
        // no-op returning true, and a false return carries no information
        // worth failing a completed sign-in over — the Keychain marker stays
        // authoritative either way.
        userDefaults.removeObject(forKey: defaultsKey)
        if !userDefaults.synchronize() {
            Log.warning("Defaults mirror flush reported failure; keychain marker remains authoritative", category: .auth)
        }
        do {
            try keychainService.delete(for: key.rawValue)
        } catch {
            // Preserve the compatibility mirror when the authoritative marker
            // could not be cleared. Keychain remains the source of truth even
            // if this best-effort re-flush also fails.
            userDefaults.set(true, forKey: defaultsKey)
            _ = userDefaults.synchronize()
            throw error
        }
    }

    @discardableResult
    private func completeDurableLocalCleanupForAccountRemoval(
        failureMessage: String,
        removalRequest: AccountRemovalRequest? = nil
    ) async -> Bool {
        do {
            try await performDurableLocalCleanup(removalRequest: removalRequest)
            return true
        } catch {
            // Keep localStoreResetRequiredKey set. Interactive sign-in and
            // restore both fail closed until store and attachment cleanup succeed.
            Log.error(LogMessage(unredacted: failureMessage), category: .coreData, error: error)
            return false
        }
    }

    /// Removes every UserDefaults-backed sync signal scoped to the account
    /// being torn down. The failure keys are pre-v3 migration state, but the
    /// two timestamps are live: `lastSuccessfulSyncTime` seeds
    /// `SyncTimeCalculator` for `.historyRecovery` and `.reconciliation`, and
    /// `lastReconciliationTime` gates `shouldSkipLabelReconciliation`. Leaving
    /// either behind lets a new account start — or skip — reconciliation as if
    /// work had already run against a store that has never synced. Clearing
    /// them widens reconciliation's next window, so it is also safe on the
    /// paths that deliberately retain the local store for a same-account
    /// retry. A recovery that then finds no `lastSuccessfulSyncTime` starts at
    /// the newest received row, not at install
    /// (`SyncTimeCalculator.historyRecoveryInstallBranchStartTime`).
    ///
    /// The missed-message cursor goes too. It holds the `after:` query of the
    /// window it was paging and stays valid for a day, so one left behind was
    /// resumed by the next sign-in's first reconciliation, which listed the
    /// old window and fetched every message of it as missing: mail from
    /// before the sign-in, back in a mailbox that was wiped. Dropping it on a
    /// store-preserving path costs the rest of one capped window, which the
    /// next reconciliation lists again from its start.
    ///
    /// So does the record of the account addresses the stored conversations'
    /// hashes were made with (`AppliedAccountAddresses`), which holds the
    /// account's addresses. With none, the next sign-in's first contact pass
    /// gives every conversation that names one of its addresses its hash
    /// again, once; over a retained store that is a few conversations, and it
    /// changes only a hash that was wrong. Not the addresses a contact pass still owes a
    /// repair (`ContactUnificationOwedAddresses`): they describe the stored conversations, so
    /// they go with the store's reset (`performDurableLocalCleanup`) and stay over a store this
    /// is called beside and keeps (`clearFailedGoogleSession`).
    private func clearAccountScopedSyncDefaults() {
        userDefaults.removeObject(forKey: SyncConfig.lastAttemptedHistorySliceKey)
        userDefaults.removeObject(forKey: SyncConfig.consecutiveFailuresKey)
        userDefaults.removeObject(forKey: SyncConfig.persistentFailedIdsKey)
        userDefaults.removeObject(forKey: SyncConfig.lastSuccessfulSyncTimeKey)
        userDefaults.removeObject(forKey: SyncConfig.lastReconciliationTimeKey)
        userDefaults.removeObject(forKey: SyncConfig.missedMessageReconciliationCursorKey)
        userDefaults.removeObject(forKey: SyncConfig.deferredMissedMessageIdsKey)
        userDefaults.removeObject(forKey: SyncConfig.lastAppRefreshOverranKey)
        SendAsAliasRefreshPolicy.forgetAllAccounts(in: userDefaults)
        AppliedAccountAddresses.forget(in: userDefaults)
        BodyDamageRepairQueue.forget(in: userDefaults)
    }

    /// Moves the mailbox's start to now (`SyncConfig.mailboxStartTimestampKey`).
    /// Only for a store that holds no mailbox: moved over a retained one, it
    /// would make a history recovery skip the mail between the old start and
    /// now. So it is called where the store was just wiped or found empty,
    /// never from `clearAccountScopedSyncDefaults`, which also runs on the
    /// paths that keep the store for a same-account retry.
    private func restartMailboxStartTime() {
        userDefaults.set(Date().timeIntervalSince1970, forKey: SyncConfig.mailboxStartTimestampKey)
    }

    /// Whether an interactive sign-in into an empty store moves the start: unless the marker is
    /// `false` (`SyncConfig.mailboxStartsAtNextSignInKey`), absent included, which is a device an
    /// earlier build signed out and keeps today's rule.
    private var signInMovesMailboxStart: Bool {
        (userDefaults.object(forKey: SyncConfig.mailboxStartsAtNextSignInKey) as? Bool) != false
    }

    /// Written, never removed: absent means an earlier build's state.
    private func recordMailboxStart(movesAtNextSignIn: Bool) {
        userDefaults.set(movesAtNextSignIn, forKey: SyncConfig.mailboxStartsAtNextSignInKey)
    }

    /// The upgrade window (532's re-review, P3-2): an install from a build before the marker has
    /// its store left out of backups from its first load on this build, but wrote the marker only
    /// at its first successful preparation, so a backup taken in between and restored met an
    /// absent marker and the sign-in after it kept five minutes of mail. Every launch restores
    /// right after the store has loaded, foreground or a background task's, so here, past the
    /// resumed sign-outs and credential cleanups, a keychain that names an account is a session
    /// this device holds, and its mailbox, if lost, keeps its start. Read only while the marker is
    /// absent, so once on an upgraded install and never on an ordinary launch.
    private func recordMailboxStartForASessionFromAnEarlierBuild() {
        guard userDefaults.object(forKey: SyncConfig.mailboxStartsAtNextSignInKey) == nil,
              let persisted = try? keychainService.loadString(for: KeychainService.Key.googleUserEmail.rawValue),
              Self.normalizedLoginHint(persisted) != nil else {
            return
        }
        recordMailboxStart(movesAtNextSignIn: false)
    }

    private var isAccountRemovalRequested: Bool {
        !pendingAccountRemovalRequests.isEmpty
    }

    private func registerAccountRemovalRequest() -> AccountRemovalRequest {
        // A sign-out owns the account from here: the held screen gives way to the
        // signed-out one at once, and nothing retries the restore behind it.
        heldAccount = nil
        nextAccountRemovalEpoch &+= 1
        let request = AccountRemovalRequest(epoch: nextAccountRemovalEpoch)
        pendingAccountRemovalRequests.insert(request)
        return request
    }

    private func finishAccountRemovalRequest(_ request: AccountRemovalRequest) {
        pendingAccountRemovalRequests.remove(request)
    }

    /// Serializes Google SDK work and account admission transitions before
    /// either operation can advance `OutboundTaskRegistry`'s generation. In
    /// particular, a bootstrap restore retry waits for interactive sign-in to
    /// publish (or fail), then rechecks `isAuthenticated` under this lease.
    ///
    /// A wait that outlasts the stall watch's threshold logs the waiting path and the owning
    /// one, and nothing more: the wait goes on until the owner hands the gate over.
    private func beginAuthenticationTransition(_ path: AuthenticationTransitionPath) async {
#if DEBUG
        let taskKey = GateHoldRecord.currentTaskKey()
        if isAuthenticationTransitionActive,
           let report = Self.nestedTransitionReport(
               path: path,
               ownerPath: authenticationTransitionOwner?.path,
               ownerTaskKey: authenticationTransitionOwnerTaskKey,
               currentTaskKey: taskKey
           ) {
            GateHoldRecord.report(report)
        }
#endif
        guard isAuthenticationTransitionActive else {
            isAuthenticationTransitionActive = true
            authenticationTransitionOwner = (path, authenticationTransitionStallWatch.now())
#if DEBUG
            authenticationTransitionOwnerTaskKey = taskKey
#endif
            return
        }

        let waiterID = UUID()
        let queuedAt = authenticationTransitionStallWatch.now()
        let watch = authenticationTransitionStallWatch.watch { [weak self] in
            await self?.authenticationTransitionStallReport(waiterID: waiterID, path: path, queuedAt: queuedAt)
        }
        await withCheckedContinuation { continuation in
#if DEBUG
            authenticationTransitionWaiters.append(
                AuthenticationTransitionWaiter(id: waiterID, path: path, continuation: continuation, taskKey: taskKey)
            )
#else
            authenticationTransitionWaiters.append(
                AuthenticationTransitionWaiter(id: waiterID, path: path, continuation: continuation)
            )
#endif
        }
        watch.cancel()
    }

    /// Nil once the waiter has been handed the gate. Names paths and durations only.
    private func authenticationTransitionStallReport(
        waiterID: UUID,
        path: AuthenticationTransitionPath,
        queuedAt: ContinuousClock.Instant
    ) -> String? {
        guard authenticationTransitionWaiters.contains(where: { $0.id == waiterID }) else { return nil }
        let watch = authenticationTransitionStallWatch
        let owner = authenticationTransitionOwner.map {
            "\($0.path.rawValue), which has held it \(watch.secondsSince($0.since)) s"
        } ?? "an unknown owner"
        return "Auth transition \(path.rawValue) has waited \(watch.secondsSince(queuedAt)) s for the gate, behind \(owner)"
    }

    private func endAuthenticationTransition(sweepIfDurablySignedOut: Bool = false) {
        guard isAuthenticationTransitionActive else { return }
        guard !authenticationTransitionWaiters.isEmpty else {
            isAuthenticationTransitionActive = false
            authenticationTransitionOwner = nil
#if DEBUG
            authenticationTransitionOwnerTaskKey = nil
#endif
            // Background-task handlers re-arm before their worker can ask for
            // the durable verdict. While a transition owns this lease that
            // verdict deliberately fails safe, so a cancelled sign-in (or a
            // queued restore's terminal fast path) must sweep once the final
            // owner has conclusively returned to signed-out state.
            if sweepIfDurablySignedOut, isDurablySignedOut() {
                cancelBackgroundTaskRequests()
            }
            return
        }

        let nextOwner = authenticationTransitionWaiters.removeFirst()
        authenticationTransitionOwner = (nextOwner.path, authenticationTransitionStallWatch.now())
#if DEBUG
        authenticationTransitionOwnerTaskKey = nextOwner.taskKey
#endif
        nextOwner.continuation.resume()
    }

#if DEBUG
    /// The report of a transition started by the task that owns the gate: the gate has no
    /// reentrancy and its wait cannot be cancelled, so the nested one waits for good, and its
    /// owner with it (`GateHoldRecord`). Nil for any other task, which simply queues.
    nonisolated static func nestedTransitionReport(
        path: AuthenticationTransitionPath,
        ownerPath: AuthenticationTransitionPath?,
        ownerTaskKey: Int?,
        currentTaskKey: Int?
    ) -> String? {
        guard let ownerTaskKey, let currentTaskKey, ownerTaskKey == currentTaskKey else { return nil }
        let owner = ownerPath.map { "the \($0.rawValue) transition" } ?? "a transition"
        return "Gate order: the \(path.rawValue) auth transition was started inside \(owner), by the task that owns the gate, and waits for it for good"
    }
#endif

#if DEBUG
    /// Whether a transition is parked on the auth-transition gate.
    var hasAuthenticationTransitionWaiterForTesting: Bool {
        !authenticationTransitionWaiters.isEmpty
    }

    /// Bounded so a regression fails the calling test's next assertion instead
    /// of hanging the whole suite on an unreachable waiter count. Kept short:
    /// tests may call this several times, and each timed-out call burns the
    /// full bound before the downstream assertions fail.
    func waitUntilAuthenticationTransitionWaiterCountForTesting(_ count: Int) async {
        let deadline = Date().addingTimeInterval(2)
        while authenticationTransitionWaiters.count < count, Date() < deadline {
            await Task.yield()
        }
    }
#endif
}

/// The four entry paths that take the auth-transition gate, which a stall report names.
enum AuthenticationTransitionPath: String, Sendable {
    case restorePreviousSignIn
    case signIn
    case signOut
    case signOutAndDisconnect
}

/// A transition waiting for the auth-transition gate, in FIFO order.
private struct AuthenticationTransitionWaiter {
    let id: UUID
    let path: AuthenticationTransitionPath
    let continuation: CheckedContinuation<Void, Never>
#if DEBUG
    /// The waiting task (`GateHoldRecord.currentTaskKey`), the gate's owner once handed it.
    let taskKey: Int?
#endif
}

enum AuthError: LocalizedError {
    case noUser
    case noAccessToken
    case missingAccountEmail
    /// `prepareLocalStoreForAuthenticatedAccount` refused the account. The stage says
    /// whether anything was changed, which decides what a launch restore does with the
    /// session it restored (`AuthRestorePreparationPolicy`); interactive sign-in clears
    /// it whatever the stage.
    case localAccountIsolationFailed(LocalAccountIsolationStage, Error)
    case cleanupPrerequisitePersistenceFailed(Error)
    case missingRequiredScopes
    case tokenPersistenceFailed(Error)

    var errorDescription: String? {
        switch self {
        case .noUser:
            return "No authenticated user"
        case .noAccessToken:
            return "Failed to get access token"
        case .missingAccountEmail:
            return "The signed-in Google account did not provide an email address"
        case .localAccountIsolationFailed(_, let underlyingError):
            return "Could not safely isolate local mail for this account: \(underlyingError.localizedDescription)"
        case .cleanupPrerequisitePersistenceFailed(let underlyingError):
            return "Could not safely begin account cleanup: \(underlyingError.localizedDescription)"
        case .missingRequiredScopes:
            return "Google sign-in did not grant required Gmail permissions. Please try signing in again."
        case .tokenPersistenceFailed(let underlyingError):
            return "Failed to save authentication tokens: \(underlyingError.localizedDescription)"
        }
    }

    /// The stage a refused account preparation stopped at, nil for every other error.
    var localAccountIsolationStage: LocalAccountIsolationStage? {
        guard case .localAccountIsolationFailed(let stage, _) = self else { return nil }
        return stage
    }
}
