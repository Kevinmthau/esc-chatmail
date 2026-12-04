import CoreData

/// The base listing can name 100 messages. Read just the fields used to nominate
/// them, then overlay mutations that have not reached the orchestrator's save.
struct LabelReconciliationRow {
    let id: String
    let objectID: NSManagedObjectID
    let internalDate: Date
    let localModifiedAt: Date?
    let hasInboxLabel: Bool
    let isUnread: Bool

    private init(_ message: Message) {
        id = message.id
        objectID = message.objectID
        internalDate = message.internalDate
        localModifiedAt = message.localModifiedAt
        hasInboxLabel = message.hasInboxLabel
        isUnread = message.isUnread
    }

    private init(_ row: NSDictionary) throws {
        guard let id = row["id"] as? String, let oid = row["objectID"] as? NSManagedObjectID,
              let date = row["internalDate"] as? Date,
              let unread = row["isUnread"] as? NSNumber else {
            throw CocoaError(.coderReadCorrupt)
        }
        self.id = id
        objectID = oid
        internalDate = date
        localModifiedAt = row["localModifiedAt"] as? Date
        // The model stores this scalar as optional. Its managed accessor reads nil as false.
        hasInboxLabel = (row["hasInboxLabel"] as? NSNumber)?.boolValue ?? false
        isUnread = unread.boolValue
    }

    static func fetch(ids: [String], in context: NSManagedObjectContext) throws -> [Self] {
        try CoreDataStack.requireAttachedStore(in: context)
        guard !ids.isEmpty else { return [] }
        let objectID = NSExpressionDescription()
        objectID.name = "objectID"
        objectID.expression = NSExpression.expressionForEvaluatedObject()
        objectID.expressionResultType = .objectIDAttributeType
        let request = NSFetchRequest<NSDictionary>(entityName: "Message")
        request.resultType = .dictionaryResultType
        request.includesPendingChanges = false
        request.propertiesToFetch = [objectID, "id", "internalDate", "localModifiedAt", "hasInboxLabel", "isUnread"]
        request.predicate = MessagePredicates.ids(ids)
        let stored = try context.fetch(request).map(Self.init)
        guard context.hasChanges else { return stored }
        let changed = context.insertedObjects.union(context.updatedObjects).union(context.deletedObjects)
        let changedMessages = changed.compactMap { $0 as? Message }
        let changedIDs = Set(changedMessages.map(\.objectID))
        let requested = Set(ids)
        return stored.filter { !changedIDs.contains($0.objectID) } + changedMessages.compactMap { message in
            !message.isDeleted && requested.contains(message.id) ? Self(message) : nil
        }
    }
}
