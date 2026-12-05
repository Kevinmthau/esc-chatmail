import Foundation

struct GoogleConfig {
    // Read configuration from Info.plist (which uses xcconfig values)
    private static let bundle = Bundle.main

    /// Error thrown when required configuration is missing
    enum ConfigurationError: LocalizedError {
        case missingKey(String)

        var errorDescription: String? {
            switch self {
            case .missingKey(let key):
                return """
                    Missing configuration for \(key).
                    Please ensure Debug.xcconfig and Release.xcconfig are properly linked in Xcode.
                    See esc-chatmail/Configuration/Config.xcconfig.template for setup instructions.
                    """
            }
        }
    }

    private static func optionalConfig(_ key: String) -> String? {
        guard let value = bundle.object(forInfoDictionaryKey: key) as? String,
              !value.isEmpty,
              !value.contains("$") else {
            return nil
        }
        return value
    }

    private static func requiredConfig(_ key: String) -> String {
        guard let value = optionalConfig(key) else {
            #if DEBUG
            fatalError(ConfigurationError.missingKey(key).localizedDescription)
            #else
            Log.error("Missing required configuration: \(unredacted: key)", category: .auth)
            return ""
            #endif
        }
        return value
    }

    /// Indicates whether all required Google configuration is present
    static var isConfigured: Bool {
        return optionalConfig("GOOGLE_CLIENT_ID") != nil &&
               optionalConfig("GOOGLE_API_KEY") != nil &&
               optionalConfig("GOOGLE_PROJECT_NUMBER") != nil &&
               optionalConfig("GOOGLE_PROJECT_ID") != nil &&
               optionalConfig("GOOGLE_REDIRECT_URI") != nil
    }

    /// Returns a list of missing configuration keys (for error display)
    static var missingKeys: [String] {
        var missing: [String] = []
        if optionalConfig("GOOGLE_CLIENT_ID") == nil { missing.append("GOOGLE_CLIENT_ID") }
        if optionalConfig("GOOGLE_API_KEY") == nil { missing.append("GOOGLE_API_KEY") }
        if optionalConfig("GOOGLE_PROJECT_NUMBER") == nil { missing.append("GOOGLE_PROJECT_NUMBER") }
        if optionalConfig("GOOGLE_PROJECT_ID") == nil { missing.append("GOOGLE_PROJECT_ID") }
        if optionalConfig("GOOGLE_REDIRECT_URI") == nil { missing.append("GOOGLE_REDIRECT_URI") }
        return missing
    }

    static let clientId: String = requiredConfig("GOOGLE_CLIENT_ID")
    static let apiKey: String = requiredConfig("GOOGLE_API_KEY")
    static let projectNumber: String = requiredConfig("GOOGLE_PROJECT_NUMBER")
    static let projectId: String = requiredConfig("GOOGLE_PROJECT_ID")
    static let redirectURI: String = requiredConfig("GOOGLE_REDIRECT_URI")

    /// Base OIDC scopes granted during sign-in.
    static let baseScopes = [
        "openid",
        "email",
        "profile"
    ]

    /// Gmail API scope required for sync and message actions.
    static let gmailModifyScope = "https://www.googleapis.com/auth/gmail.modify"

    /// Scopes requested in addition to base profile scopes.
    static let additionalScopes = [gmailModifyScope]

    /// Full scope set tracked in token metadata.
    static let scopes = baseScopes + additionalScopes
}

// MARK: - Sync Configuration
struct SyncConfig {
    /// Number of messages to process in each batch during sync
    static let messageBatchSize = 50

    /// Maximum messages to fetch per API call
    static let maxMessagesPerRequest = 500
    static let pagedListingPageSize = 100

    /// Maximum history records requested from Gmail per page.
    static let maxHistoryResultsPerRequest = 500

    /// Maximum history pages retained in memory for one foreground slice.
    /// At Gmail's 500-record page limit this preserves the old ~5,000-record
    /// bound while model-v3 checkpoints carry larger backlogs across runs.
    static let maxHistoryPagesPerForegroundSlice = 10

    /// App refresh launches have a much shorter execution window than
    /// processing tasks. Keep their model-v3 slice aligned with the retired
    /// background writer's three-page budget so a continuation can commit
    /// before expiration.
    static let maxHistoryPagesPerAppRefreshSlice = 3

    /// The slice of an app refresh that follows one that expired or ran long
    /// (`AppRefreshSlicePolicy`). A truncated slice stages its continuation
    /// token, so a backlog drains over several refreshes instead of one
    /// refresh replaying it.
    static let maxHistoryPagesPerShortenedAppRefreshSlice = 1
    /// Whether the last app refresh expired or ran long, so the next one
    /// takes the shortened slice (`AppRefreshSlicePolicy`). Account-scoped:
    /// `AuthSession.clearAccountScopedSyncDefaults` removes it.
    static let lastAppRefreshOverranKey = "lastAppRefreshOverran"

    /// Keep each short-refresh page at Gmail's ordinary 100-record scale.
    static let maxHistoryResultsPerAppRefreshRequest = 100

    /// Processing tasks can use the full foreground-sized model-v3 slice.
    static let maxHistoryPagesPerProcessingSlice = maxHistoryPagesPerForegroundSlice
    static let maxHistoryResultsPerProcessingRequest = maxHistoryResultsPerRequest

    /// Maximum concurrent message fetch requests to prevent resource exhaustion
    static let maxConcurrentMessageFetches = 15

    /// Maximum concurrent message *processing* operations (HTML/text extraction,
    /// classification, large-body fetches). Processing is largely CPU-bound, so this
    /// is capped near the core count to parallelize without thrashing. Persistence of
    /// the processed result remains serialized to preserve conversation-routing order.
    static let maxConcurrentMessageProcessing = max(2, min(ProcessInfo.processInfo.activeProcessorCount, 6))

    /// Text and HTML body bytes past which a message is prepared on its own,
    /// one such message at a time (`MessagePersister.prepareMessagesConcurrently`).
    /// Unmeasured: chosen so ordinary newsletters (tens to a few hundred KB)
    /// never wait, while a batch of multi-megabyte bodies is not derived six at once.
    static let oversizedPreparationBodyBytes = 1_048_576

    /// Delay before retrying failed message fetches (in seconds)
    static let retryDelaySeconds: UInt64 = 1_000_000_000

    /// Timeout for individual message fetch operations (in seconds)
    static let messageFetchTimeout: TimeInterval = 15.0

    /// Timeout for batch operations (in seconds)
    static let batchOperationTimeout: TimeInterval = 60.0

    /// Maximum number of consecutive sync failures before advancing historyId anyway
    /// This prevents sync from getting permanently stuck on unfetchable messages
    static let maxConsecutiveSyncFailures = 3

    /// The least time between two strikes toward `maxConsecutiveSyncFailures` on
    /// the incremental slice path (`SyncFailureStrikePolicy`): three strikes span
    /// ten minutes at least. A failing run sooner than this after the last strike
    /// holds the cursor and spends none, so one chain of back-to-back runs during
    /// a burst of 429s or 5xx no longer abandons its IDs (architecture review
    /// 2026-11, sync-engine#2). Unmeasured: the review's "about 5-10 min".
    static let minimumSyncFailureStrikeSpacing: TimeInterval = 300

    /// Maximum number of retry attempts for an abandoned message before giving up on it
    static let maxAbandonedMessageRetries = 5

    /// Maximum number of abandoned messages drained (one attempt each) per incremental sync
    static let maxAbandonedMessagesPerSync = 50

    /// Most stored messages with a damaged body fetched again per incremental sync
    /// (`BodyDamageRepairQueue`, one attempt each). Small: a foreground sync runs every
    /// minute, and the queue waits on nothing.
    static let maxBodyDamageRepairsPerSync = 10

    /// UserDefaults key for the stored messages whose bodies show a wrong charset decode,
    /// queued by the launch scan for a refetch (`BodyDamageRepairQueue`, JSON). Account data:
    /// removed by `AuthSession.clearAccountScopedSyncDefaults`.
    static let bodyDamageRepairQueueKey = "bodyDamageRepairQueue"

    /// Base drain backoff after an abandoned message's first failed retry (15 minutes)
    static let abandonedRetryBackoffBase: TimeInterval = 900

    /// Ceiling on the drain backoff between abandoned-message retries (12 hours)
    static let abandonedRetryBackoffCap: TimeInterval = 43_200

    /// How long ago a message must have been abandoned for the conversation
    /// list to count it as not downloaded once it has failed in the drain,
    /// for any reason (`AbandonedSyncMessage.undownloadablePredicate(now:)`):
    /// three days. The age is measured from `abandonedAt`, not from the
    /// drain's first failure, so a row the drain first tries more than three
    /// days after it was abandoned (an app not opened meanwhile) counts after
    /// one failed attempt, a transient one included. A transient failure
    /// spends no retry, so a message that always answers 5xx or times out
    /// never becomes exhausted; this is what brings it to the user
    /// (architecture review 2026-11, sync-persist-path#6). Unmeasured.
    static let abandonedMessageStalledAge: TimeInterval = 3 * 86_400

    /// UserDefaults key for tracking consecutive sync failures
    static let consecutiveFailuresKey = "syncConsecutiveFailures"

    /// UserDefaults key for tracking failed message IDs across syncs
    static let persistentFailedIdsKey = "syncPersistentFailedIds"

    /// UserDefaults key for tracking last successful sync time
    static let lastSuccessfulSyncTimeKey = "lastSuccessfulSyncTime"

    /// UserDefaults key for tracking last label reconciliation time
    static let lastReconciliationTimeKey = "lastReconciliationTime"

    /// UserDefaults key marking that legacy AbandonedSyncMessage retryCounts were reset.
    /// Before the retry drain existed, retryCount counted re-abandonments; the drain
    /// counts actual retry attempts, so legacy values must not consume its budget.
    static let abandonedRetryCountResetKey = "abandonedRetryCountReset"

    /// UserDefaults key for resuming bounded missed-message reconciliation windows
    static let missedMessageReconciliationCursorKey = "missedMessageReconciliationCursor"

    /// UserDefaults key for the missed-message IDs a later sync is to fetch,
    /// with each one's failed attempts (JSON): those an app refresh's check
    /// found and left for a sync with a larger budget
    /// (`SyncReconciliation.deferMissedMessageFetches`), and those a sync
    /// failed to fetch or store (`settleMissedMessageFetches`). Account
    /// data: removed by `AuthSession.clearAccountScopedSyncDefaults`.
    static let deferredMissedMessageIdsKey = "deferredMissedMessageIds"
    /// The history slice a run last started fetching (`HistorySliceAttemptMarker`).
    /// Account data, removed in `AuthSession.clearAccountScopedSyncDefaults`.
    static let lastAttemptedHistorySliceKey = "lastAttemptedHistorySlice"

    /// The most deferred missed-message IDs kept; the newest are kept. One
    /// check finds at most `maxReconciliationMessages`. An ID dropped here
    /// is found again only by a check whose window still holds it, which
    /// after its sync is none.
    static let maxDeferredMissedMessageIds = 2 * maxReconciliationMessages

    /// How many counted failures to fetch or store one deferred missed
    /// message drop it, as `maxAbandonedMessageRetries` bounds the drain.
    static let maxDeferredMissedMessageFetchAttempts = 5

    /// The least time between two failures of a deferred missed message that
    /// both count toward `maxDeferredMissedMessageFetchAttempts`, the drain's
    /// first backoff: five counted failures span an hour at least.
    static let deferredMissedMessageFailureSpacing: TimeInterval = abandonedRetryBackoffBase

    /// The oldest an interrupted initial sync's or history recovery's listing
    /// may be and still resume at its next page (`PagedSyncProgress`). Its
    /// cursor is the watermark taken before its first page, and a resumed
    /// listing leaves the mail that arrived since to the history from that
    /// watermark. Gmail keeps history for about a week and documents no
    /// floor, so a listing older than this lists again from its first page.
    static let pagedSyncResumeMaxAge: TimeInterval = 3 * 24 * 60 * 60

    /// UserDefaults key for the moment the local mailbox began: no sync lists
    /// mail from before it (less a clock-drift buffer). The stored name is the
    /// key's first meaning, the app's first launch, which `FreshInstallHandler`
    /// still writes. `AuthSession` moves it to now whenever it wipes the local
    /// mailbox and whenever an interactive sign-in lands on an empty store that
    /// was emptied on purpose (`mailboxStartsAtNextSignInKey`), so a sign-out
    /// followed by a sign-in starts from the sign-in and brings no earlier mail
    /// back (Kevin, 2026-11-16), while a store lost to a restore or a recovery
    /// reset keeps its start.
    static let mailboxStartTimestampKey = "installTimestamp"

    /// Whether an interactive sign-in that finds the store empty moves the mailbox's start to
    /// now (`AuthSession.prepareLocalStoreForAuthenticatedAccount`). Three states, each read
    /// apart: `true`, written where a mailbox is emptied on purpose (a sign-out's or an account
    /// reset's `performDurableLocalCleanup`, a fresh install's `setupNewInstallation`), and
    /// absent, a device an earlier build signed out, both move it; `false`, written at every
    /// successful preparation and at the launch restore of an install upgraded from a build
    /// before this key while the keychain names an account
    /// (`AuthSession.recordMailboxStartForASessionFromAnEarlierBuild`), keeps it. So a mailbox the device lost while signed in (a restore
    /// from a backup that leaves the store out, a recovery reset) keeps its start and re-lists up
    /// to `initialSyncMaxWindow`. Never removed by `clearAccountScopedSyncDefaults` or
    /// `clearFailedGoogleSession`.
    static let mailboxStartsAtNextSignInKey = "mailboxStartsAtNextSignIn"

    /// Interval between forced label reconciliations even when history is empty (in seconds)
    /// Running reconciliation hourly ensures label drift is caught even without history changes
    static let reconciliationInterval: TimeInterval = 3600 // 1 hour

    /// Minimum interval between label reconciliations when history DID report
    /// changes (in seconds). Label reconciliation costs one list call plus one
    /// metadata GET per recent message (up to ~100 at 10-way concurrency), so
    /// running it on every push-triggered sync dominates steady-state quota
    /// usage and feeds 429s. Label drift repair tolerates this latency.
    static let labelReconciliationTTL: TimeInterval = 20 * 60 // 20 minutes

    // MARK: - Time Buffer Constants

    /// Buffer subtracted from timestamps to ensure we don't miss messages due to clock drift (5 minutes)
    static let timestampBufferSeconds: TimeInterval = 300

    /// Larger buffer for recovery operations where we want extra safety margin (10 minutes)
    static let recoveryBufferSeconds: TimeInterval = 600

    /// Maximum age for local modifications before server updates are allowed (30 minutes)
    /// Prevents indefinite blocking of server sync while protecting recent local changes
    static let maxLocalModificationAge: TimeInterval = 1800

    /// Maximum reconciliation window to prevent excessive API calls (24 hours)
    static let maxReconciliationWindow: TimeInterval = 86400

    /// Number of recent messages to request per reconciliation page
    static let reconciliationPageSize = 100

    /// Minimum number of recent messages to inspect during reconciliation
    static let minimumReconciliationMessages = 100

    /// Maximum number of recent messages to inspect during reconciliation
    static let maxReconciliationMessages = 500

    /// Fallback window when no sync history exists - initial sync (30 days)
    static let initialSyncFallbackWindow: TimeInterval = 30 * 24 * 60 * 60

    /// Furthest back any initial sync lists (30 days). A sign-in's window is
    /// minutes long, because the mailbox start moves to the sign-in
    /// (`mailboxStartTimestampKey`); this cap only binds a re-initial sync
    /// that no sign-in preceded (a store reset, a missing cursor), which
    /// would otherwise re-list and full-fetch every message since the
    /// mailbox began in one run.
    static let initialSyncMaxWindow: TimeInterval = 30 * 24 * 60 * 60

    /// Fallback window for history recovery sync (7 days)
    static let recoveryFallbackWindow: TimeInterval = 7 * 24 * 60 * 60
}

// MARK: - Core Data Configuration
struct CoreDataConfig {
    /// Number of items to fetch per batch for UI lists
    static let fetchBatchSize = 30

    /// Maximum retry attempts for store loading
    static let maxLoadAttempts = 3

    /// Delay between store load retries (in seconds)
    static let retryDelay: TimeInterval = 2.0
}

// MARK: - Network Configuration
struct NetworkConfig {
    /// Request timeout interval (in seconds)
    static let requestTimeout: TimeInterval = 30.0

    /// Resource timeout interval (in seconds)
    static let resourceTimeout: TimeInterval = 60.0

    /// Whole-request cap for messages.send only (`GmailAPIClient.createSendSession`).
    /// A send is one request carrying every attachment: about 1.37 times their
    /// bytes since the body is the MIME itself, streamed from a file
    /// (`GmailMultipartSendUpload`; 1.83 as the base64-in-JSON body before). 300 s
    /// covers the 25 MB attachment budget (`DraftAttachmentImport.maximumTotalBytes`)
    /// above about 1.0 Mbit/s of
    /// uplink and three or four photos above about 0.5 Mbit/s. It is per
    /// attempt: with a retry (a 401, a 429 or a pre-transmission failure) a
    /// send, and the sign-out that drains it, can take about 420 s
    /// (`GmailAPIClient.createSendSession`).
    static let sendResourceTimeout: TimeInterval = 300.0

    /// The idle timer of a received attachment's transfer (`GmailAPIClient.transferSession`):
    /// how long it may go with no byte arriving before it fails.
    static let attachmentTransferIdleTimeout: TimeInterval = 60.0

    /// The whole-transfer cap of a received attachment (`GmailAPIClient.transferSession`), in
    /// place of the read session's 60 s, which no attachment of more than about 5 MB could meet
    /// on a 1 Mbit/s link. 20 minutes moves about 25 MB of response at 200 kbit/s. It stays
    /// under the orphan sweep's grace period (`AttachmentDownloader.orphanSweepRecentFileGracePeriod`,
    /// one hour), so a transfer's staging files are never swept while it runs. It is the outer
    /// bound: each transfer also has a deadline scaled to its size, never longer than this
    /// (`AttachmentTransferDeadline`).
    static let attachmentTransferResourceTimeout: TimeInterval = 20 * 60

    /// Maximum retry attempts for API requests
    static let maxRetries = 3

    /// Initial retry delay (in seconds)
    static let initialRetryDelay: TimeInterval = 1.0

    /// Maximum retry delay cap (in seconds)
    static let maxRetryDelay: TimeInterval = 30.0

    /// Maximum total time for all retry attempts (circuit breaker)
    /// Prevents indefinite waiting on repeated failures
    static let maxTotalRetryTime: TimeInterval = 120.0

    /// Maximum allowed Retry-After header value (in seconds)
    /// Prevents honoring excessively long server-requested delays
    static let maxRetryAfterSeconds: TimeInterval = 60.0

    /// Longest a send worker waits, strictly before its transmission barrier,
    /// for an unsatisfied network path to come back (in seconds). The send
    /// session fails fast instead of waiting for connectivity, so without
    /// this a Wi-Fi-to-cellular handoff or a gap between stations ended as
    /// "Not sent". Short enough that a ComposeView send, whose sheet keeps
    /// its spinner until admission, gives the content back in reasonable
    /// time when the device stays offline.
    static let sendConnectivityWaitTimeout: TimeInterval = 30.0
}

// MARK: - UI Configuration
struct UIConfig {
    /// Delay for initial scroll after view appears (in seconds)
    static let initialRevealMinimumHiddenTime: TimeInterval = 0.15
    static let initialScrollDelay: TimeInterval = 0.15

    /// Delay for scroll after content changes (in seconds)
    static let contentChangeScrollDelay: TimeInterval = 0.05

    /// Delay before the post-send scroll when the sent row was already
    /// published in the window (in seconds). One 60Hz frame: a timed wait, not
    /// a zero one, so the main run loop passes the commit that lays the new
    /// row out before `scrollTo` resolves the bottom anchor. Chained
    /// main-actor jobs alone can drain ahead of that commit.
    static let postSendLayoutCommitDelay: TimeInterval = 1.0 / 60.0

    /// Duration of scroll animations (in seconds)
    static let scrollAnimationDuration: TimeInterval = 0.2
}

// MARK: - Cache Configuration
struct CacheConfig {
    /// Maximum items in profile photo cache
    static let photoCacheSize = 500

    /// Maximum items in HTML content cache
    static let htmlCacheSize = 1000

    /// Time-to-live for cached profile photos (24 hours)
    static let photoCacheTTL: TimeInterval = 86400

    /// Time-to-live for disk image cache (7 days)
    static let diskImageCacheTTL: TimeInterval = 604800

    /// Maximum disk cache size in bytes (100 MB)
    static let maxDiskCacheSize: Int = 100 * 1024 * 1024

    /// Maximum memory cache size for thumbnails in bytes (50 MB)
    static let maxThumbnailCacheSize: Int = 50 * 1024 * 1024

    /// Maximum memory cache size for full images in bytes (100 MB)
    static let maxFullImageCacheSize: Int = 100 * 1024 * 1024
}

// MARK: - Attachment Configuration
struct AttachmentConfig {
    /// Maximum byte size for signature images (10 KB)
    static let signatureImageMaxBytes: Int64 = 10 * 1024

    /// Maximum dimension for signature images (100 pixels)
    static let signatureImageMaxDimension: Int16 = 100
}

// MARK: - Cleanup Intervals
/// Centralized cleanup intervals for periodic maintenance tasks
struct APIEndpoints {
    static let baseURL = "https://gmail.googleapis.com/gmail/v1"
    
    static func profile() -> String {
        "\(baseURL)/users/me/profile"
    }
    
    static func labels() -> String {
        "\(baseURL)/users/me/labels"
    }
    
    static func messages() -> String {
        "\(baseURL)/users/me/messages"
    }
    
    static func message(id: String) -> String {
        "\(baseURL)/users/me/messages/\(id)"
    }
    
    static func modifyMessage(id: String) -> String {
        "\(baseURL)/users/me/messages/\(id)/modify"
    }
    
    static func batchModify() -> String {
        "\(baseURL)/users/me/messages/batchModify"
    }
    
    static func history() -> String {
        "\(baseURL)/users/me/history"
    }
    
    static func sendAs() -> String {
        "\(baseURL)/users/me/settings/sendAs"
    }
    
    static func attachment(messageId: String, attachmentId: String) -> String {
        "\(baseURL)/users/me/messages/\(messageId)/attachments/\(attachmentId)"
    }

    /// messages.send's media upload endpoint (`GmailAPIClient.sendMessage(mimeData:…)`).
    static let uploadBaseURL = "https://gmail.googleapis.com/upload/gmail/v1"

    static func sendMessageUpload() -> String {
        "\(uploadBaseURL)/users/me/messages/send"
    }
}
