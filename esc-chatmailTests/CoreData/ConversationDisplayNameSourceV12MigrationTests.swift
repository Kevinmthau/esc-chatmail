import CoreData
import XCTest
@testable import esc_chatmail

/// Model 12 adds the optional `Conversation.displayNameSource`
/// (`ConversationDisplayNameSource`): a lightweight migration that keeps
/// every conversation's title and List-Id, leaves the new column nil (the
/// per-launch list-title pass classifies those rows), and loses no declared
/// index.
@MainActor
final class ConversationDisplayNameSourceV12MigrationTests: XCTestCase {
    func testV11StoreMigratesWithTitlesKeptAndSourceNil() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("ESCChatmail.sqlite")
        let stuckID = UUID()
        let personalID = UUID()

        try autoreleasepool {
            let momd = try XCTUnwrap(Bundle.main.url(forResource: "ESCChatmail", withExtension: "momd"))
            let model = try XCTUnwrap(NSManagedObjectModel(contentsOf: momd.appendingPathComponent("ESCChatmail 11.mom")))
            XCTAssertNil(model.entitiesByName["Conversation"]?.attributesByName["displayNameSource"])
            let container = NSPersistentContainer(name: "HistoricalMailbox", managedObjectModel: model)
            let coordinator = container.persistentStoreCoordinator
            let store = try coordinator.addPersistentStore(type: .sqlite, at: url, options: [NSPersistentHistoryTrackingKey: true])
            // Reproduce the flag-based store an existing installation has already opened.
            _ = try SystemLabelFlagConversion.convertIfNeeded(storeAt: url, in: coordinator)
            let context = container.newBackgroundContext()
            try context.performAndWait {
                let list = NSEntityDescription.insertNewObject(forEntityName: "Conversation", into: context)
                list.setValue(stuckID, forKey: "id")
                list.setValue("l|offers", forKey: "keyHash")
                list.setValue(ConversationType.list.rawValue, forKey: "type")
                list.setValue("offers.anodize.com", forKey: "listId")
                list.setValue("Paul Baumgart", forKey: "displayName")
                let personal = NSEntityDescription.insertNewObject(forEntityName: "Conversation", into: context)
                personal.setValue(personalID, forKey: "id")
                personal.setValue("p|alice", forKey: "keyHash")
                personal.setValue(ConversationType.oneToOne.rawValue, forKey: "type")
                personal.setValue("Alice", forKey: "displayName")
                try context.save()
                context.reset()
            }
            try coordinator.remove(store)
        }

        let before = try StoreSchemaInspection.indexNames(inStoreAt: url)
        let oldPages = try StoreSchemaInspection.tableRootPages(inStoreAt: url)
        let container = TestCoreDataStack.makeUnloadedSQLiteContainer(storeURL: url)
        container.persistentStoreDescriptions[0].setOption(true as NSNumber, forKey: NSPersistentHistoryTrackingKey)
        let stack = CoreDataStack(unloadedPersistentContainerForTesting: container)
        _ = stack.persistentContainer
        try await stack.waitForStoreToLoad(timeout: 30)
        let store = try XCTUnwrap(container.persistentStoreCoordinator.persistentStores.first)

        let context = container.viewContext
        let request = Conversation.fetchRequest()
        request.predicate = NSPredicate(format: "displayNameSource == nil")
        XCTAssertEqual(try context.count(for: request), 2, "every migrated row starts unclassified")
        request.predicate = NSPredicate(format: "id == %@", stuckID as CVarArg)
        let list = try XCTUnwrap(context.fetch(request).first)
        XCTAssertEqual(list.displayName, "Paul Baumgart")
        XCTAssertEqual(list.listId, "offers.anodize.com")
        XCTAssertNil(list.listTitleSource)
        list.listTitleSource = .listId
        try context.save()
        context.reset()
        XCTAssertEqual(try XCTUnwrap(context.fetch(request).first).listTitleSource, .listId)
        try container.persistentStoreCoordinator.remove(store)

        let after = try StoreSchemaInspection.indexNames(inStoreAt: url)
        let rebuilt = StoreSchemaInspection.rebuiltTables(before: oldPages, after: try StoreSchemaInspection.tableRootPages(inStoreAt: url))
        let report = StoreSchemaInspection.indexChangeReport(before: before, after: after, rebuiltTables: rebuilt)
        StoreSchemaInspection.assertMigrationKeptIndexes(declaredBy: container.managedObjectModel, before: before, after: after, report: report)
        print("V12-MIGRATION \(report)")
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(StoreModelCompatibility.currentModelOrdinal()), 12)
    }
}
