import CoreData
import XCTest
@testable import esc_chatmail

@MainActor
final class AttachmentPartIDMigrationTests: XCTestCase {
    func testPopulatedV10StorePreservesAttachmentFilesAndIdentity() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("ESCChatmail.sqlite")
        let attachmentCount = 6_000
        let messageID = ScaleStoreSeeder.messageID(at: 0)
        let token = UUID().uuidString
        let original = AttachmentPaths.originalPath(messageId: messageID, attachmentId: token, ext: "pdf")
        let preview = AttachmentPaths.previewPath(messageId: messageID, attachmentId: token)
        AttachmentPaths.setupDirectories()
        XCTAssertTrue(AttachmentPaths.saveData(Data("original".utf8), to: original))
        XCTAssertTrue(AttachmentPaths.saveData(Data("preview".utf8), to: preview))
        defer {
            AttachmentPaths.deleteFile(at: original)
            AttachmentPaths.deleteFile(at: preview)
        }

        let v10Hashes = try autoreleasepool {
            let directory = try XCTUnwrap(Bundle.main.url(forResource: "ESCChatmail", withExtension: "momd"))
            let model = try XCTUnwrap(NSManagedObjectModel(contentsOf: directory.appendingPathComponent("ESCChatmail 10.mom")))
            XCTAssertNil(model.entitiesByName["Attachment"]?.attributesByName["gmailPartID"])
            XCTAssertNil(model.entitiesByName["Attachment"]?.attributesByName["gmailPartOrdinal"])
            let container = NSPersistentContainer(name: "HistoricalMailbox", managedObjectModel: model)
            let coordinator = container.persistentStoreCoordinator
            let store = try coordinator.addPersistentStore(type: .sqlite, at: url, options: [NSPersistentHistoryTrackingKey: true])
            let context = container.newBackgroundContext()
            try ScaleStoreSeeder.seed(.s1, in: context)
            // Reproduce the flag-based store an existing v10 installation has already opened.
            _ = try SystemLabelFlagConversion.convertIfNeeded(storeAt: url, in: coordinator)
            try context.performAndWait {
                let request = NSFetchRequest<Message>(entityName: "Message")
                request.fetchLimit = attachmentCount
                request.sortDescriptors = [NSSortDescriptor(key: "id", ascending: true)]
                for (i, message) in try context.fetch(request).enumerated() {
                    let row = context.insertTestObject(Attachment.self)
                    row.id = i == 0 ? token : "token-\(i)"
                    row.filename = "report.pdf"
                    row.mimeType = "application/pdf"
                    row.message = message
                    if i == 0 {
                        XCTAssertEqual(message.id, messageID)
                        row.localURL = original
                        row.previewURL = preview
                        row.state = .downloaded
                    }
                }
                try context.save()
                context.reset()
            }
            try coordinator.remove(store)
            return model.entityVersionHashesByName
        }

        let oldHeader = try NSPersistentStoreCoordinator.metadataForPersistentStore(ofType: NSSQLiteStoreType, at: url)
        let identifier = try XCTUnwrap(oldHeader[NSStoreUUIDKey] as? String)
        let before = try StoreSchemaInspection.indexNames(inStoreAt: url)
        let oldPages = try StoreSchemaInspection.tableRootPages(inStoreAt: url)
        let fileSize = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let container = TestCoreDataStack.makeUnloadedSQLiteContainer(storeURL: url)
        container.persistentStoreDescriptions[0].setOption(true as NSNumber, forKey: NSPersistentHistoryTrackingKey)
        let stack = CoreDataStack(unloadedPersistentContainerForTesting: container)
        let start = Date()
        _ = stack.persistentContainer
        try await stack.waitForStoreToLoad(timeout: 30)
        let elapsed = Date().timeIntervalSince(start)
        let store = try XCTUnwrap(container.persistentStoreCoordinator.persistentStores.first)
        XCTAssertEqual(store.identifier, identifier)
        let context = container.viewContext
        let request = NSFetchRequest<Attachment>(entityName: "Attachment")
        request.predicate = NSPredicate(format: "gmailPartID == nil AND gmailPartOrdinal == nil")
        XCTAssertEqual(try context.count(for: request), attachmentCount)
        XCTAssertEqual(try context.count(for: Message.fetchRequest()), ScaleStoreShape.s1.messageCount)
        request.predicate = NSPredicate(format: "id == %@", token)
        let row = try XCTUnwrap(context.fetch(request).first)
        XCTAssertEqual(row.message?.id, messageID)
        XCTAssertEqual(row.readableLocalURLValue, original)
        XCTAssertEqual(row.readablePreviewURLValue, preview)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(AttachmentPaths.fullURL(for: row.readableLocalURLValue))), Data("original".utf8))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(AttachmentPaths.fullURL(for: row.readablePreviewURLValue))), Data("preview".utf8))
        row.recordGmailPosition(.init(partID: "1.2", ordinal: 0))
        try context.save()
        context.reset()
        let saved = try XCTUnwrap(context.fetch(request).first)
        XCTAssertEqual(saved.gmailPartID, "1.2")
        XCTAssertEqual(saved.gmailPartOrdinal?.intValue, 0)
        try container.persistentStoreCoordinator.remove(store)

        let after = try StoreSchemaInspection.indexNames(inStoreAt: url)
        let rebuilt = StoreSchemaInspection.rebuiltTables(before: oldPages, after: try StoreSchemaInspection.tableRootPages(inStoreAt: url))
        let report = StoreSchemaInspection.indexChangeReport(before: before, after: after, rebuiltTables: rebuilt)
        StoreSchemaInspection.assertMigrationKeptIndexes(declaredBy: container.managedObjectModel, before: before, after: after, report: report)
        print("ATTACHMENT-PART-MIGRATION v10 \(fileSize) bytes, \(ScaleStoreShape.s1.messageCount) messages, \(attachmentCount) attachments, store load \(Int(elapsed * 1000)) ms; \(report)")
        let currentOrdinal = try XCTUnwrap(StoreModelCompatibility.currentModelOrdinal())
        XCTAssertGreaterThanOrEqual(currentOrdinal, 11)
        XCTAssertEqual(StoreMigrationPreflight.verdict(
            forStoreAt: url, currentModelVersionHashes: v10Hashes, currentModelOrdinal: 10, unfinishedUpdate: { _ in false }
        ), .newer(storeOrdinal: currentOrdinal, storeIdentifier: identifier))
    }
}
