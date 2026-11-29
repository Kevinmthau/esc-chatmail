import CoreData
import SQLite3
import XCTest
@testable import esc_chatmail

/// Model 9 drops the inverse `Person.messageParticipations` (architecture
/// review 2026-11, data-model#3, sync-persist-path#1, coredata-stack#4 and the
/// model-9 half of gap-message-shape-extremes#5): for the user's own Person it
/// was every message of the mailbox, and setting a participant's person read
/// all of it into the writing context. It also adds two attributes for the
/// attachments-disk line's eviction pass, which nothing writes yet:
/// `Message.lastViewedAt` and `Attachment.originalEvicted`. A v8 store must
/// migrate to it lightweight and keep every row: each participant still names
/// its person, several participants still name one person, every migrated
/// message reads `lastViewedAt` nil, and every migrated attachment reads
/// `originalEvicted` NO in the store itself, with every index model 9
/// declares in place and none of model 8's lost.
///
/// `Label.messages` keeps its inverse, on purpose: Core Data stores a to-many
/// relationship with no inverse as a one-to-many (the model compiler says so:
/// "no object can be in multiple destinations"), so `Message.labels` without it
/// would let a label belong to one message only, and a v8 store migrated to a
/// model 9 without it raised an uncaught `NSInternalInconsistencyException`
/// ("Unsupported relationship migration: A to-one's inverse to-many source
/// must be a to-many"), a launch crash (throwaway probe, iOS 27.0 simulator,
/// 2026-11-28). The label hub needs the denormalized flags instead, which
/// this model does not carry.
///
/// Model 9's migration from 8, measured on the S2 scale store: an
/// `ADD COLUMN` on `ZMESSAGE` and on `ZATTACHMENT`, an `UPDATE` that writes
/// `originalEvicted`'s default into every attachment row, and a copy of
/// `ZPERSON` alone, about 0.23 s (0.29 s with 60,000 attachment rows added);
/// `ZMESSAGEPARTICIPANT` is not rebuilt. That is the iOS 27.0 simulator. On
/// CI's iOS 26 runtime `ZATTACHMENT` is rebuilt too: a store iOS 26 makes from
/// a model carries, beside each single-column ascending fetch index
/// (`Z_Person_byEmailIndex`), an index of its own on that column named after
/// it (`Z_Person_email`), which a rebuilt table does not get back, and the
/// migration took `ZATTACHMENT`'s two and `ZPERSON`'s one (CI run 46230698783,
/// 2026-11-29). The test logs which tables a run rebuilt (`V9-MIGRATION`,
/// from the tables' root pages), because indexes cannot show it for
/// `ZMESSAGE`. So the store's Person rows are checked whole: their names and
/// avatars, and the conversation participant that names one, as well as the
/// message participants.
///
/// Revert-check: none in the app's code, since the mapping is Core Data's
/// inferred one. Measured by changing model 9 instead: with
/// `Person.displayName` and `Person.avatarURL` made transient, the migrated
/// Person reads nil for both. HONEST SCOPE: nothing in a model change breaks
/// what the participant assertions guard (that the copy of `ZPERSON` keeps
/// every primary key the participant tables name); they are asserted because
/// a table copy is where that would go wrong. And with `Attachment.originalEvicted`
/// optional with no default in model 9, the migrated attachment holds NULL and
/// matches no `originalEvicted == NO`.
@MainActor
final class InverselessSelfEdgeV9MigrationTests: XCTestCase {
    func testCurrentModel_dropsOnlyThePersonInverse_andDeclaresLastViewedAt() throws {
        let model = CoreDataStack.shared.persistentContainer.managedObjectModel
        XCTAssertNil(model.entitiesByName["Person"]?.relationshipsByName["messageParticipations"])
        let person = try XCTUnwrap(model.entitiesByName["MessageParticipant"]?.relationshipsByName["person"])
        XCTAssertNil(person.inverseRelationship)
        XCTAssertFalse(person.isToMany)
        // Kept: without it a label could belong to one message only (see the
        // type's comment), which the migration below would show, one label
        // being on two messages there.
        XCTAssertNotNil(model.entitiesByName["Message"]?.relationshipsByName["labels"]?.inverseRelationship)
        let lastViewedAt = try XCTUnwrap(model.entitiesByName["Message"]?.attributesByName["lastViewedAt"])
        XCTAssertEqual(lastViewedAt.attributeType, .dateAttributeType)
        XCTAssertTrue(lastViewedAt.isOptional)
        XCTAssertNil(lastViewedAt.defaultValue)
    }

    /// As `Message.bodyEvicted` in model 8: not optional, default NO, so a
    /// `originalEvicted == NO` filter needs no `== nil` disjunct.
    func testCurrentModel_declaresAttachmentOriginalEvicted_notOptionalDefaultNo() throws {
        let model = CoreDataStack.shared.persistentContainer.managedObjectModel
        let attribute = try XCTUnwrap(model.entitiesByName["Attachment"]?.attributesByName["originalEvicted"])
        XCTAssertEqual(attribute.attributeType, .booleanAttributeType)
        XCTAssertFalse(attribute.isOptional)
        XCTAssertEqual(attribute.defaultValue as? Bool, false)
    }

    func testV8SQLiteStore_lightweightMigratesToV9_keepsEveryParticipantsPersonAndEveryLabel() throws {
        let currentModel = CoreDataStack.shared.persistentContainer.managedObjectModel
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("InverselessSelfEdgeV9Migration-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storeURL = directory.appendingPathComponent("ESCChatmail.sqlite")

        // Both model versions name the same managed-object subclasses. Only
        // entity-name insertion and KVC are safe while the historical model
        // is alive.
        try autoreleasepool {
            let previousModel = try loadModel(named: "ESCChatmail 8")
            XCTAssertNotNil(previousModel.entitiesByName["Person"]?.relationshipsByName["messageParticipations"])
            XCTAssertNil(previousModel.entitiesByName["Attachment"]?.attributesByName["originalEvicted"])
            let container = try open(model: previousModel, at: storeURL, migratesAutomatically: false)
            try writeV8Store(in: container.viewContext)
            try removeStores(from: container)
        }
        let v8Indexes = try indexNames(inStoreAt: storeURL)
        let v8RootPages = try tableRootPages(inStoreAt: storeURL)

        try autoreleasepool {
            let container = try open(model: currentModel, at: storeURL, migratesAutomatically: true)
            let context = container.viewContext

            let messages = try context.fetch(NSFetchRequest<Message>(entityName: "Message"))
            XCTAssertEqual(Set(messages.map(\.id)), ["v8-first", "v8-second"])
            for message in messages {
                XCTAssertEqual(Set((message.labels ?? []).map(\.id)), ["INBOX", "UNREAD"], message.id)
                let participants = Set((message.participants ?? []).map { "\($0.kind):\($0.person?.email ?? "nil")" })
                XCTAssertEqual(participants, ["from:alice@example.com", "to:me@example.com"], message.id)
            }

            // Evaluated by SQLite: every migrated row holds no date.
            let neverViewed = NSFetchRequest<Message>(entityName: "Message")
            neverViewed.predicate = NSPredicate(format: "lastViewedAt == nil")
            XCTAssertEqual(try context.count(for: neverViewed), 2)

            // The copied Person table keeps its values, and the conversation
            // participant still names Alice through her kept inverse.
            let aliceRequest = NSFetchRequest<Person>(entityName: "Person")
            aliceRequest.predicate = NSPredicate(format: "email == %@", "alice@example.com")
            let alice = try XCTUnwrap(try context.fetch(aliceRequest).first)
            XCTAssertEqual(alice.displayName, "Alice Smith")
            XCTAssertEqual(alice.avatarURL, "https://example.com/alice.png")
            let conversationParticipants = try context.fetch(
                NSFetchRequest<ConversationParticipant>(entityName: "ConversationParticipant")
            )
            XCTAssertEqual(conversationParticipants.count, 1)
            let conversationParticipant = try XCTUnwrap(conversationParticipants.first)
            XCTAssertEqual(conversationParticipant.person?.objectID, alice.objectID)
            XCTAssertEqual(conversationParticipant.conversation?.objectID, messages.first?.conversation?.objectID)
            XCTAssertEqual(alice.conversationParticipations?.count, 1)

            // The user's Person is still named by both messages' rows, found
            // by a fetch now that the inverse is gone.
            let mine = NSFetchRequest<MessageParticipant>(entityName: "MessageParticipant")
            mine.predicate = NSPredicate(format: "person.email == %@", "me@example.com")
            XCTAssertEqual(try context.count(for: mine), 2)
            let inbox = NSFetchRequest<Label>(entityName: "Label")
            inbox.predicate = NSPredicate(format: "id == %@", "INBOX")
            XCTAssertEqual(try XCTUnwrap(try context.fetch(inbox).first).messages?.count, 2)

            // Evaluated by SQLite, not in memory: a column added with no
            // default would hold NULL in the migrated row, which reads as
            // false here but matches no `== NO`.
            let attachments = try context.fetch(NSFetchRequest<Attachment>(entityName: "Attachment"))
            XCTAssertEqual(attachments.map(\.filename), ["v8-photo.jpg"])
            XCTAssertEqual(attachments.first?.originalEvicted, false)
            let notEvicted = NSFetchRequest<Attachment>(entityName: "Attachment")
            notEvicted.predicate = NSPredicate(format: "originalEvicted == NO")
            XCTAssertEqual(try context.count(for: notEvicted), 1)

            let viewed = try XCTUnwrap(messages.first { $0.id == "v8-first" })
            viewed.lastViewedAt = Date(timeIntervalSince1970: 1_800_000_000)
            // A row made under model 9 takes the default too.
            let added = try XCTUnwrap(
                NSEntityDescription.insertNewObject(forEntityName: "Attachment", into: context) as? Attachment
            )
            added.filename = "v9-photo.jpg"
            added.mimeType = "image/jpeg"
            added.message = viewed
            XCTAssertFalse(added.originalEvicted)
            try context.save()
            XCTAssertEqual(try context.count(for: notEvicted), 2)

            // The lookups the per-column indexes an OS drops would have served
            // still search an index after the migration, on every runtime CI
            // runs: a Person by address, as `PersonCache` and the factory spell
            // it, and the attachment paths a file removal asks about.
            context.reset()
            let plans = try SQLiteQueryPlanRecorder.record {
                let byEmail = NSFetchRequest<Person>(entityName: "Person")
                byEmail.predicate = NSPredicate(format: "email == %@", "alice@example.com")
                XCTAssertEqual(try context.fetch(byEmail).count, 1)
                _ = try DeletedRowFileReclamation.referencedAttachmentPaths(
                    among: ["attachments/v9/a.pdf", "previews/v9/a.jpg"],
                    in: context
                )
            }
            let personPlan = try XCTUnwrap(plans.first { $0.reads("ZPERSON") && $0.sql.contains("ZEMAIL =") }, "\(plans)")
            XCTAssertEqual(personPlan.scans(of: "ZPERSON"), [], "\(personPlan)")
            XCTAssertFalse(personPlan.indexes(on: "ZPERSON").isEmpty, "\(personPlan)")
            let pathPlan = try XCTUnwrap(plans.first { $0.reads("ZATTACHMENT") && $0.sql.contains("ZLOCALURL IN") }, "\(plans)")
            XCTAssertEqual(pathPlan.scans(of: "ZATTACHMENT"), [], "\(pathPlan)")
            XCTAssertFalse(pathPlan.indexes(on: "ZATTACHMENT").isEmpty, "\(pathPlan)")
            try removeStores(from: container)
        }

        // Never an equality of the two sets: an OS can add per-column indexes
        // of its own beside a declared one, which a rebuilt table does not get
        // back (iOS 26). What must hold is that every declared index survives
        // and nothing but such a twin goes. Checked by changing the readings:
        // a declared index removed from the migrated set fails both checks,
        // iOS 26's three twins added to model 8's set pass, and an undeclared
        // index added there fails the second. No line of the app reverts it:
        // the mapping is Core Data's inferred one.
        let v9Indexes = try indexNames(inStoreAt: storeURL)
        let rebuilt = try tableRootPages(inStoreAt: storeURL)
            .filter { table, rootPage in v8RootPages[table] != rootPage }
            .keys.sorted()
        let report = Self.indexChangeReport(before: v8Indexes, after: v9Indexes, rebuiltTables: rebuilt)
        print("V9-MIGRATION \(report)")
        let declared = Self.declaredIndexes(in: currentModel)
        for (table, names) in declared {
            XCTAssertTrue(
                names.isSubset(of: v9Indexes[table, default: []]),
                "\(table) lost a declared index: \(names.subtracting(v9Indexes[table, default: []]).sorted()). \(report)"
            )
        }
        let twins = Self.perColumnTwins(of: currentModel)
        for (table, names) in v8Indexes {
            let dropped = names.subtracting(v9Indexes[table, default: []])
            XCTAssertTrue(
                dropped.isSubset(of: twins[table, default: []]),
                "\(table) lost an index that is not an OS's per-column twin of a declared one: \(dropped.subtracting(twins[table, default: []]).sorted()). \(report)"
            )
        }

        let reopened = try open(model: currentModel, at: storeURL, migratesAutomatically: false)
        let viewed = NSFetchRequest<Message>(entityName: "Message")
        viewed.predicate = NSPredicate(format: "lastViewedAt != nil")
        XCTAssertEqual(try reopened.viewContext.fetch(viewed).map(\.id), ["v8-first"])
        try removeStores(from: reopened)
    }

    // MARK: - Helpers

    /// Two messages of one conversation, from Alice to the user, each labeled
    /// INBOX and UNREAD: one Person and one Label on two messages each. Alice
    /// has a name and an avatar and is the conversation's participant, and the
    /// first message has a photo attached.
    private func writeV8Store(in context: NSManagedObjectContext) throws {
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        let conversation = NSEntityDescription.insertNewObject(forEntityName: "Conversation", into: context)
        conversation.setValue(UUID(), forKey: "id")
        conversation.setValue("v8-key", forKey: "keyHash")
        conversation.setValue(ConversationType.oneToOne.rawValue, forKey: "type")

        var labels: [NSManagedObject] = []
        for id in ["INBOX", "UNREAD"] {
            let label = NSEntityDescription.insertNewObject(forEntityName: "Label", into: context)
            label.setValue(id, forKey: "id")
            label.setValue(id, forKey: "name")
            labels.append(label)
        }
        var persons: [String: NSManagedObject] = [:]
        for email in ["alice@example.com", "me@example.com"] {
            let person = NSEntityDescription.insertNewObject(forEntityName: "Person", into: context)
            person.setValue(UUID(), forKey: "id")
            person.setValue(email, forKey: "email")
            persons[email] = person
        }
        persons["alice@example.com"]?.setValue("Alice Smith", forKey: "displayName")
        persons["alice@example.com"]?.setValue("https://example.com/alice.png", forKey: "avatarURL")
        let conversationParticipant = NSEntityDescription.insertNewObject(
            forEntityName: "ConversationParticipant",
            into: context
        )
        conversationParticipant.setValue(UUID(), forKey: "id")
        conversationParticipant.setValue(ParticipantRole.normal.rawValue, forKey: "role")
        conversationParticipant.setValue(persons["alice@example.com"], forKey: "person")
        conversationParticipant.setValue(conversation, forKey: "conversation")

        for id in ["v8-first", "v8-second"] {
            let message = NSEntityDescription.insertNewObject(forEntityName: "Message", into: context)
            message.setValue(id, forKey: "id")
            message.setValue("v8-thread", forKey: "gmThreadId")
            message.setValue(date, forKey: "internalDate")
            message.setValue(true, forKey: "isUnread")
            message.setValue(conversation, forKey: "conversation")
            message.setValue(Set(labels), forKey: "labels")
            for (kind, email) in [("from", "alice@example.com"), ("to", "me@example.com")] {
                let participant = NSEntityDescription.insertNewObject(forEntityName: "MessageParticipant", into: context)
                participant.setValue(UUID(), forKey: "id")
                participant.setValue(kind, forKey: "kind")
                participant.setValue(persons[email], forKey: "person")
                participant.setValue(message, forKey: "message")
            }
            if id == "v8-first" {
                let attachment = NSEntityDescription.insertNewObject(forEntityName: "Attachment", into: context)
                attachment.setValue("v8-attachment", forKey: "id")
                attachment.setValue("v8-photo.jpg", forKey: "filename")
                attachment.setValue("image/jpeg", forKey: "mimeType")
                attachment.setValue(message, forKey: "message")
            }
        }
        try context.save()
    }

    /// The indexes `model` declares, as SQLite names them, by table: each
    /// entity's fetch indexes (`Z_<Entity>_<index>`) and uniqueness constraints
    /// (`Z_<Entity>_UNIQUE_<attributes>`). Relationship indexes
    /// (`Z<ENTITY>_Z<RELATIONSHIP>_INDEX`) are Core Data's own; the test's
    /// second check covers them, since a migration may drop nothing but a
    /// per-column twin (`perColumnTwins`).
    private static func declaredIndexes(in model: NSManagedObjectModel) -> [String: Set<String>] {
        var declared: [String: Set<String>] = [:]
        for entity in model.entities {
            guard let name = entity.name else { continue }
            let table = "Z" + name.uppercased()
            for index in entity.indexes {
                declared[table, default: []].insert("Z_\(name)_\(index.name)")
            }
            for constraint in entity.uniquenessConstraints {
                let attributes = constraint.compactMap { $0 as? String }
                guard !attributes.isEmpty else { continue }
                declared[table, default: []].insert("Z_\(name)_UNIQUE_\(attributes.joined(separator: "_"))")
            }
        }
        return declared
    }

    /// The name an OS gives a per-column index of its own beside a declared
    /// single-column fetch index (`Z_Person_email` beside
    /// `Z_Person_byEmailIndex`, seen on iOS 26): the only kind of index a
    /// migration may drop, since the declared one serves the same lookups.
    private static func perColumnTwins(of model: NSManagedObjectModel) -> [String: Set<String>] {
        var twins: [String: Set<String>] = [:]
        for entity in model.entities {
            guard let name = entity.name else { continue }
            for index in entity.indexes where index.elements.count == 1 {
                guard let property = index.elements.first?.propertyName else { continue }
                twins["Z" + name.uppercased(), default: []].insert("Z_\(name)_\(property)")
            }
        }
        return twins
    }

    /// Which index names each table gained and lost, and which tables were
    /// rebuilt, for the log and every failure message.
    private static func indexChangeReport(
        before: [String: Set<String>],
        after: [String: Set<String>],
        rebuiltTables: [String]
    ) -> String {
        var gained: [String] = []
        var lost: [String] = []
        for table in Set(before.keys).union(after.keys).sorted() {
            gained += after[table, default: []].subtracting(before[table, default: []]).sorted()
            lost += before[table, default: []].subtracting(after[table, default: []]).sorted()
        }
        return "rebuilt tables: \(rebuiltTables); indexes gained: \(gained); indexes lost: \(lost)"
    }

    /// Each table's root page, from `sqlite_master`: a table a migration copies
    /// into a new one gets a new root page, and one it alters in place keeps its.
    private func tableRootPages(inStoreAt storeURL: URL) throws -> [String: Int64] {
        var handle: OpaquePointer?
        let opened = sqlite3_open_v2(storeURL.path, &handle, SQLITE_OPEN_READONLY, nil)
        defer { sqlite3_close(handle) }
        guard opened == SQLITE_OK, let handle else {
            throw SQLiteOpenFailure(code: opened)
        }
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(
            handle,
            "SELECT name, rootpage FROM sqlite_master WHERE type = 'table' AND name LIKE 'Z%'",
            -1,
            &statement,
            nil
        )
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(prepared, SQLITE_OK, String(cString: sqlite3_errmsg(handle)))
        var rootPages: [String: Int64] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let name = sqlite3_column_text(statement, 0) else { continue }
            rootPages[String(cString: name)] = sqlite3_column_int64(statement, 1)
        }
        return rootPages
    }

    /// Every index SQLite holds in the store, by table, read from
    /// `sqlite_master` with the store detached from any coordinator.
    private func indexNames(inStoreAt storeURL: URL) throws -> [String: Set<String>] {
        var handle: OpaquePointer?
        let opened = sqlite3_open_v2(storeURL.path, &handle, SQLITE_OPEN_READONLY, nil)
        defer { sqlite3_close(handle) }
        guard opened == SQLITE_OK, let handle else {
            throw SQLiteOpenFailure(code: opened)
        }
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(
            handle,
            "SELECT tbl_name, name FROM sqlite_master WHERE type = 'index'",
            -1,
            &statement,
            nil
        )
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(prepared, SQLITE_OK, String(cString: sqlite3_errmsg(handle)))
        var indexes: [String: Set<String>] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let table = sqlite3_column_text(statement, 0), let name = sqlite3_column_text(statement, 1) else {
                continue
            }
            indexes[String(cString: table), default: []].insert(String(cString: name))
        }
        return indexes
    }

    private struct SQLiteOpenFailure: Error {
        let code: Int32
    }

    private func loadModel(named name: String) throws -> NSManagedObjectModel {
        let bundles = [Bundle(for: CoreDataStack.self), Bundle.main]
        let modelDirectory = try XCTUnwrap(bundles.lazy.compactMap {
            $0.url(forResource: "ESCChatmail", withExtension: "momd")
        }.first)
        return try XCTUnwrap(NSManagedObjectModel(
            contentsOf: modelDirectory.appendingPathComponent(name).appendingPathExtension("mom")
        ))
    }

    private func open(
        model: NSManagedObjectModel,
        at storeURL: URL,
        migratesAutomatically: Bool
    ) throws -> NSPersistentContainer {
        let container = NSPersistentContainer(name: "InverselessSelfEdgeV9Migration", managedObjectModel: model)
        let description = NSPersistentStoreDescription(url: storeURL)
        description.type = NSSQLiteStoreType
        description.shouldAddStoreAsynchronously = false
        description.shouldMigrateStoreAutomatically = migratesAutomatically
        description.shouldInferMappingModelAutomatically = migratesAutomatically
        description.setOption(true as NSNumber, forKey: NSPersistentHistoryTrackingKey)
        container.persistentStoreDescriptions = [description]

        var loadError: Error?
        container.loadPersistentStores { _, error in loadError = error }
        if let loadError { throw loadError }
        return container
    }

    private func removeStores(from container: NSPersistentContainer) throws {
        for store in container.persistentStoreCoordinator.persistentStores {
            try container.persistentStoreCoordinator.remove(store)
        }
    }
}
