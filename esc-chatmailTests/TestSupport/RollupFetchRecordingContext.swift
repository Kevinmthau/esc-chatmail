import CoreData

/// A sync context that records the conversation fetches of the sync's two
/// conversation updates, and can make the first of either fail as a store read
/// that fails:
///
/// - a rollup fetch: `Conversation`, `SELF IN` a set of IDs, with the
///   conversations' messages and their labels prefetched
///   (`ConversationRollupUpdater.updateRollupsForModified`);
/// - a name-refresh fetch: `Conversation`, `SELF IN` a set of IDs, with the
///   participants' people prefetched and no labels
///   (`ConversationRollupUpdater.updateDisplayNamesForConversations`).
///
/// A failed fetch is not recorded.
///
/// `@unchecked Sendable`: `lock` guards every counter; Core Data's own state
/// stays on the context's private queue.
final class RollupFetchRecordingContext: NSManagedObjectContext, @unchecked Sendable {
    private enum Kind {
        case rollup
        case nameRefresh
    }

    private let lock = NSLock()
    private var rollupFetches: [[NSManagedObjectID]] = []
    private var nameRefreshFetches: [[NSManagedObjectID]] = []
    private var failedRollupFetches = 0
    private var failedNameRefreshFetches = 0
    private var saves = 0
    /// Whether the first rollup fetch throws.
    private let failsFirstRollupFetch: Bool
    /// Whether the first name-refresh fetch throws.
    private let failsFirstNameRefreshFetch: Bool

    init(
        coordinator: NSPersistentStoreCoordinator,
        failsFirstRollupFetch: Bool = false,
        failsFirstNameRefreshFetch: Bool = false
    ) {
        self.failsFirstRollupFetch = failsFirstRollupFetch
        self.failsFirstNameRefreshFetch = failsFirstNameRefreshFetch
        super.init(concurrencyType: .privateQueueConcurrencyType)
        persistentStoreCoordinator = coordinator
        mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
    }

    required init?(coder: NSCoder) {
        fatalError("not supported in tests")
    }

    func rollupFetchCount(naming conversationID: NSManagedObjectID) -> Int {
        lock.withLock { rollupFetches.filter { $0.contains(conversationID) }.count }
    }

    func nameRefreshFetchCount(naming conversationID: NSManagedObjectID) -> Int {
        lock.withLock { nameRefreshFetches.filter { $0.contains(conversationID) }.count }
    }

    var failedRollupFetchCount: Int { lock.withLock { failedRollupFetches } }

    var failedNameRefreshFetchCount: Int { lock.withLock { failedNameRefreshFetches } }

    /// How many saves went through: the fetch phase's batch saves, the
    /// intermediate flush and the final save.
    var saveCount: Int { lock.withLock { saves } }

    override func save() throws {
        try super.save()
        lock.withLock { saves += 1 }
    }

    private static func kind(of request: NSFetchRequest<NSFetchRequestResult>) -> Kind? {
        guard request.entityName == "Conversation",
              let predicate = request.predicate as? NSComparisonPredicate,
              predicate.predicateOperatorType == .in,
              predicate.rightExpression.constantValue is Set<NSManagedObjectID> else {
            return nil
        }
        let prefetched = request.relationshipKeyPathsForPrefetching ?? []
        if prefetched.contains("messages.labels") {
            return .rollup
        }
        if prefetched.contains("participants.person") {
            return .nameRefresh
        }
        return nil
    }

    /// `executeFetchRequest:error:` is `NS_REFINED_FOR_SWIFT`; the generic
    /// `fetch(_:)` overlay calls through to this underscored `__execute(_:)`.
    override func __execute(_ request: NSFetchRequest<NSFetchRequestResult>) throws -> [Any] {
        guard let kind = Self.kind(of: request),
              let named = (request.predicate as? NSComparisonPredicate)?
                .rightExpression.constantValue as? Set<NSManagedObjectID> else {
            return try super.__execute(request)
        }
        let fails: Bool = lock.withLock {
            switch kind {
            case .rollup:
                guard failsFirstRollupFetch, failedRollupFetches == 0 else { return false }
                failedRollupFetches += 1
            case .nameRefresh:
                guard failsFirstNameRefreshFetch, failedNameRefreshFetches == 0 else { return false }
                failedNameRefreshFetches += 1
            }
            return true
        }
        if fails {
            throw NSError(domain: "RollupFetchRecordingContext", code: 1)
        }
        let result = try super.__execute(request)
        lock.withLock {
            switch kind {
            case .rollup: rollupFetches.append(Array(named))
            case .nameRefresh: nameRefreshFetches.append(Array(named))
            }
        }
        return result
    }
}
