import Foundation
import CoreData

/// A store-backed context that, once, changes the store through another context right after
/// a fetch of one entity has returned: a sibling context's save that lands between a list's
/// listing of its candidates and its read of their rows. Rows the change touches that this
/// context has not registered are then read with their new values. Built like
/// `DeletingAfterFetchContext`, which deletes a row the same way.
///
/// `@unchecked Sendable`: `pendingChange` is guarded by `lock`; Core Data's own state stays on
/// the context's queue, and the change runs on the changing context's queue through
/// `performAndWait`.
final class ChangingAfterFetchContext: NSManagedObjectContext, @unchecked Sendable {
    private let lock = NSLock()
    private var pendingChange: (through: NSManagedObjectContext, change: @Sendable (NSManagedObjectContext) throws -> Void)?
    private let entityName: String

    init(
        entityName: String,
        coordinator: NSPersistentStoreCoordinator,
        concurrencyType: NSManagedObjectContextConcurrencyType = .mainQueueConcurrencyType
    ) {
        self.entityName = entityName
        super.init(concurrencyType: concurrencyType)
        persistentStoreCoordinator = coordinator
        mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
    }

    required init?(coder: NSCoder) {
        fatalError("not supported in tests")
    }

    /// Arms one change, made and saved on `context` (another context on the same store),
    /// after the next fetch of the entity returns.
    func changeAfterNextFetch(
        through context: NSManagedObjectContext,
        _ change: @escaping @Sendable (NSManagedObjectContext) throws -> Void
    ) {
        lock.withLock { pendingChange = (context, change) }
    }

    /// `executeFetchRequest:error:` is `NS_REFINED_FOR_SWIFT`; the generic
    /// `fetch(_:)` overlay calls through to this underscored `__execute(_:)`.
    override func __execute(_ request: NSFetchRequest<NSFetchRequestResult>) throws -> [Any] {
        let result = try super.__execute(request)
        guard request.entityName == entityName else { return result }
        let armed = lock.withLock { () -> (through: NSManagedObjectContext, change: @Sendable (NSManagedObjectContext) throws -> Void)? in
            defer { pendingChange = nil }
            return pendingChange
        }
        if let armed {
            try armed.through.performAndWait {
                try armed.change(armed.through)
                try armed.through.save()
            }
        }
        return result
    }
}
