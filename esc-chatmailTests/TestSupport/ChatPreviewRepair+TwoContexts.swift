import CoreData
@testable import esc_chatmail

/// The one-step batch calls the suites use, made the way production makes a batch: derived on
/// a context of its own (`deriveNextBatch` and the two phase functions), then applied on the
/// caller's (`applyDerivation`), which the caller then saves, as the coordinator saves its
/// apply context. On one context the apply step's fetch by ID would return the objects the
/// derive step had registered, and its compare-and-set would always compare a row with
/// itself, so a test would never reach production's.
///
/// Test-only: production has no one-step form (`ChatPreviewRepair.deriveNextBatch`).
extension ChatPreviewRepair {
    func prepareNextBatch(
        in context: NSManagedObjectContext,
        checkpoint: Checkpoint,
        retryAfter retryCursor: RetryCursor?,
        limit: Int = 100
    ) async throws -> Batch {
        let derivation = try await deriveNextBatch(
            in: Self.deriveContext(beside: context),
            checkpoint: checkpoint,
            retryAfter: retryCursor,
            limit: limit
        )
        return try await applyDerivation(derivation, in: context)
    }

    func prepareBatch(
        in context: NSManagedObjectContext,
        after messageID: String?,
        startingAt firstMessageID: String? = nil,
        limit: Int = 100
    ) async throws -> Batch {
        let derivation = try await deriveMainScanBatch(
            in: Self.deriveContext(beside: context),
            after: messageID,
            startingAt: firstMessageID,
            limit: limit
        )
        return try await applyDerivation(derivation, in: context)
    }

    func prepareDeferredRetryBatch(
        in context: NSManagedObjectContext,
        deferredConversations: [DeferredConversation],
        after retryCursor: RetryCursor?,
        limit: Int = 100
    ) async throws -> Batch {
        let derivation = try await deriveDeferredRetryBatch(
            in: Self.deriveContext(beside: context),
            deferredConversations: deferredConversations,
            after: retryCursor,
            limit: limit
        )
        return try await applyDerivation(derivation, in: context)
    }

    /// Reads no HTML, so it is the apply step alone, as in production.
    func prepareLegacyDeferredMigrationBatch(
        in context: NSManagedObjectContext,
        legacyDeferredMessageIDs: [String],
        lookupChunkSize: Int = 500
    ) async throws -> Batch {
        try await applyDerivation(
            Derivation(
                phase: .legacyDeferredMigration,
                legacyDeferredMessageIDs: legacyDeferredMessageIDs,
                legacyLookupChunkSize: lookupChunkSize
            ),
            in: context
        )
    }

    /// A private-queue context on `context`'s store coordinator, as
    /// `CoreDataStack.newBackgroundContext()` makes one. The derive step only reads it.
    private static func deriveContext(beside context: NSManagedObjectContext) -> NSManagedObjectContext {
        let derive = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        derive.persistentStoreCoordinator = context.persistentStoreCoordinator
        derive.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        return derive
    }
}
