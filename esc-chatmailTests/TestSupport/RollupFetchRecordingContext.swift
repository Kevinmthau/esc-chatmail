import CoreData

/// A sync context that records the conversation walks of the sync's two
/// conversation updates, and can make the first one that names a given
/// conversation fail as a store read that fails. A walk is a `Conversation`
/// fetch, `SELF IN` a set of IDs, with the conversations' messages
/// prefetched: the rollup's (`ConversationRollupUpdater.updateRollupsForModified`)
/// and the name refresh's (`updateDisplayNamesForConversations`) of a
/// conversation small enough to walk.
///
/// Until model 10 the rollup's fetch also prefetched the messages' labels and
/// the name refresh's did not, which is how this told them apart. Since the
/// system labels are flags neither prefetches labels, and the two requests are
/// the same, so a test tells them apart by the conversation: a rollup claims
/// the conversation's name refresh with it, so a conversation that is only
/// renamed is walked by the name refresh alone.
///
/// A failed fetch is not recorded.
///
/// `@unchecked Sendable`: `lock` guards every counter; Core Data's own state
/// stays on the context's private queue.
final class RollupFetchRecordingContext: NSManagedObjectContext, @unchecked Sendable {
    private let lock = NSLock()
    private var walks: [[NSManagedObjectID]] = []
    private var failedWalks = 0
    private var saves = 0
    /// The conversation whose first walk throws.
    private let failingConversationID: NSManagedObjectID?

    init(
        coordinator: NSPersistentStoreCoordinator,
        failsFirstWalkNaming failingConversationID: NSManagedObjectID? = nil
    ) {
        self.failingConversationID = failingConversationID
        super.init(concurrencyType: .privateQueueConcurrencyType)
        persistentStoreCoordinator = coordinator
        mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
    }

    required init?(coder: NSCoder) {
        fatalError("not supported in tests")
    }

    func walkCount(naming conversationID: NSManagedObjectID) -> Int {
        lock.withLock { walks.filter { $0.contains(conversationID) }.count }
    }

    var failedWalkCount: Int { lock.withLock { failedWalks } }

    /// How many saves went through: the fetch phase's batch saves, the
    /// intermediate flush and the final save.
    var saveCount: Int { lock.withLock { saves } }

    override func save() throws {
        try super.save()
        lock.withLock { saves += 1 }
    }

    private static func walkedConversationIDs(of request: NSFetchRequest<NSFetchRequestResult>) -> Set<NSManagedObjectID>? {
        guard request.entityName == "Conversation",
              let predicate = request.predicate as? NSComparisonPredicate,
              predicate.predicateOperatorType == .in,
              let named = predicate.rightExpression.constantValue as? Set<NSManagedObjectID>,
              (request.relationshipKeyPathsForPrefetching ?? []).contains("messages") else {
            return nil
        }
        return named
    }

    /// `executeFetchRequest:error:` is `NS_REFINED_FOR_SWIFT`; the generic
    /// `fetch(_:)` overlay calls through to this underscored `__execute(_:)`.
    override func __execute(_ request: NSFetchRequest<NSFetchRequestResult>) throws -> [Any] {
        guard let named = Self.walkedConversationIDs(of: request) else {
            return try super.__execute(request)
        }
        let fails: Bool = lock.withLock {
            guard let failingConversationID, named.contains(failingConversationID), failedWalks == 0 else {
                return false
            }
            failedWalks += 1
            return true
        }
        if fails {
            throw NSError(domain: "RollupFetchRecordingContext", code: 1)
        }
        let result = try super.__execute(request)
        lock.withLock { walks.append(Array(named)) }
        return result
    }
}
