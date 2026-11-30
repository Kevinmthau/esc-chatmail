import CoreData
import SQLite3
import XCTest
@testable import esc_chatmail

/// Model 10 holds Gmail's system labels as flags on `Message` (`SystemLabel`;
/// architecture review 2026-11, sync-persist-path#1, data-model#3), and a
/// store from model 9, whose system labels are `Label` rows joined to their
/// messages, is converted by its load (`SystemLabelFlagConversion`, called
/// from `CoreDataStack`) before anything reads it.
///
/// A v9 store must migrate lightweight (an `ADD COLUMN` per flag, nothing
/// written into the rows) and come out of the load with every flag the joins
/// said, `isUnread` as it was (UNREAD's join is the stale one),
/// no system `Label` row and no system join, and its user labels joined as
/// before. The conversion can be run again: on a converted store it changes
/// nothing, and on one a kill left part done it sets only the flags still
/// NO. A conversion that fails detaches the store and latches a load error a
/// retry can clear.
///
/// HONEST SCOPE: the v9 store is written with model 9's own model, with
/// entity-name insertion and KVC, as `InverselessSelfEdgeV9MigrationTests`
/// writes its v8 store. A kill part-way through a real load has not been
/// tried; the resumed conversion is a store the test leaves part done.
@MainActor
final class SystemLabelFlagsV10MigrationTests: XCTestCase {
    private var directoriesToRemove: [URL] = []

    override func tearDown() {
        for directory in directoriesToRemove {
            try? FileManager.default.removeItem(at: directory)
        }
        directoriesToRemove = []
        super.tearDown()
    }

    /// Optional with no default: a non-optional column with a default is
    /// added by a migration that writes it into every message row, once a
    /// column (`SystemLabel` has the measurement), and NULL reads as NO.
    func testCurrentModel_declaresTheSixFlags_optionalWithNoDefault() throws {
        let model = CoreDataStack.shared.persistentContainer.managedObjectModel
        let message = try XCTUnwrap(model.entitiesByName["Message"])
        for label in SystemLabel.allCases {
            let attribute = try XCTUnwrap(message.attributesByName[label.attributeName], label.rawValue)
            XCTAssertEqual(attribute.attributeType, .booleanAttributeType, label.rawValue)
            XCTAssertTrue(attribute.isOptional, label.rawValue)
            XCTAssertNil(attribute.defaultValue, label.rawValue)
        }
        // Kept: a many-to-many needs it (`InverselessSelfEdgeV9MigrationTests`).
        XCTAssertNotNil(message.relationshipsByName["labels"]?.inverseRelationship)
    }

    /// Revert-check: the `convertSystemLabelsBeforeAnyRead` call in
    /// `CoreDataStack.startClaimedStoreLoad`. Without it the store loads with
    /// every flag NO and its system rows and joins in place.
    func testV9Store_loadedThroughTheStack_migratesAndConvertsSystemLabelsToFlags() async throws {
        let storeURL = try makeV9Store()

        let stack = CoreDataStack(
            unloadedPersistentContainerForTesting: makeContainer(storeURL: storeURL)
        )
        let container = stack.persistentContainer
        try await stack.waitForStoreToLoad(timeout: 10)
        let context = container.newBackgroundContext()

        try await context.perform {
            let messages = try context.fetch(NSFetchRequest<Message>(entityName: "Message"))
            let byID = Dictionary(uniqueKeysWithValues: messages.map { ($0.id, $0) })
            XCTAssertEqual(Set(byID.keys), ["inbox-unread", "sent", "spam-starred", "read-locally", "unlabelled"])

            let inbox = try XCTUnwrap(byID["inbox-unread"])
            XCTAssertTrue(inbox.hasInboxLabel)
            XCTAssertTrue(inbox.isUnread)
            XCTAssertEqual(inbox.storedLabelIDs, ["INBOX", "UNREAD", "Label_7"])
            XCTAssertEqual(Set((inbox.labels ?? []).map(\.id)), ["Label_7"])

            let sent = try XCTUnwrap(byID["sent"])
            XCTAssertEqual(sent.systemLabelIDs, ["SENT"])

            let spam = try XCTUnwrap(byID["spam-starred"])
            XCTAssertEqual(spam.systemLabelIDs, ["SPAM", "STARRED"])

            // UNREAD's join survived a mark-read, which sets `isUnread` alone.
            let readLocally = try XCTUnwrap(byID["read-locally"])
            XCTAssertTrue(readLocally.hasInboxLabel)
            XCTAssertFalse(readLocally.isUnread)
            XCTAssertEqual(readLocally.storedLabelIDs, ["INBOX"])

            XCTAssertEqual(try XCTUnwrap(byID["unlabelled"]).storedLabelIDs, [])

            // Only the user label has a row, and it keeps its one member.
            let labels = try context.fetch(NSFetchRequest<Label>(entityName: "Label"))
            XCTAssertEqual(labels.map(\.id), ["Label_7"])
            XCTAssertEqual(labels.first?.messages?.map(\.id), ["inbox-unread"])

            // Evaluated by SQLite: the flags are in the store, not in memory,
            // and a flag never set is NULL, which "not in Spam, Trash or
            // Drafts" must still match.
            // Revert-check: `== nil OR` in `SystemLabel.predicate(present:)`.
            // Without it the visible set is empty: no message here has a
            // Trash or Drafts flag set, so each of those is NULL.
            let inInbox = NSFetchRequest<Message>(entityName: "Message")
            inInbox.predicate = SystemLabel.inbox.predicate()
            XCTAssertEqual(Set(try context.fetch(inInbox).map(\.id)), ["inbox-unread", "read-locally"])
            let visible = NSFetchRequest<Message>(entityName: "Message")
            visible.predicate = MessagePredicates.notInExcludedMailbox
            XCTAssertEqual(
                Set(try context.fetch(visible).map(\.id)),
                ["inbox-unread", "sent", "read-locally", "unlabelled"]
            )
        }
    }

    /// Model 10's unsent-draft entity (`UnsentComposeDraft`) is added with nothing
    /// renumbered: the migration makes its table and the attachments' key to it, and the
    /// label join table keeps its name, its rows and its root page. Core Data numbers
    /// entities by name, so a new entity named before others renumbers them: named
    /// `ComposeDraft`, it made `Z_7MESSAGES` `Z_8MESSAGES`, and the migration copied every
    /// join row into it.
    ///
    /// Revert-check: name the entity `ComposeDraft` again in model 10 (`Z_7MESSAGES` is gone).
    func testV9Store_migrates_addingTheDraftTable_andRenumberingNoEntity() async throws {
        let storeURL = try makeV9Store()
        let tablesBefore = try tableNames(inStoreAt: storeURL)
        XCTAssertTrue(tablesBefore.contains("Z_7MESSAGES"), "Positive control: model 9's label join table")

        let stack = CoreDataStack(
            unloadedPersistentContainerForTesting: makeContainer(storeURL: storeURL)
        )
        let container = stack.persistentContainer
        try await stack.waitForStoreToLoad(timeout: 10)
        for store in container.persistentStoreCoordinator.persistentStores {
            try container.persistentStoreCoordinator.remove(store)
        }

        let tablesAfter = try tableNames(inStoreAt: storeURL)
        XCTAssertEqual(tablesAfter.subtracting(tablesBefore), ["ZUNSENTCOMPOSEDRAFT"])
        XCTAssertTrue(tablesAfter.contains("Z_7MESSAGES"), "The label join table keeps its name")
    }

    private func tableNames(inStoreAt storeURL: URL) throws -> Set<String> {
        var handle: OpaquePointer?
        let opened = sqlite3_open_v2(storeURL.path, &handle, SQLITE_OPEN_READONLY, nil)
        defer { sqlite3_close(handle) }
        guard opened == SQLITE_OK, let handle else {
            throw NSError(domain: "SystemLabelFlagsV10MigrationTests", code: Int(opened))
        }
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(
            handle,
            "SELECT name FROM sqlite_master WHERE type = 'table' AND name LIKE 'Z%'",
            -1,
            &statement,
            nil
        )
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(prepared, SQLITE_OK)
        var names: Set<String> = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let name = sqlite3_column_text(statement, 0) else { continue }
            names.insert(String(cString: name))
        }
        return names
    }

    /// Revert-check: the `systemRows` check in
    /// `SystemLabelFlagConversion.convertIfNeeded`. Without it a converted
    /// store is asked for each label's members again at every load, and the
    /// outcome names each label with 0.
    func testConversion_onAConvertedStore_changesNothing() async throws {
        let storeURL = try makeV9Store()
        let stack = CoreDataStack(
            unloadedPersistentContainerForTesting: makeContainer(storeURL: storeURL)
        )
        let coordinator = stack.persistentContainer.persistentStoreCoordinator
        try await stack.waitForStoreToLoad(timeout: 10)

        let again = try SystemLabelFlagConversion.convertIfNeeded(storeAt: storeURL, in: coordinator)

        XCTAssertEqual(again, SystemLabelFlagConversion.Outcome())
        XCTAssertFalse(again.convertedAnything)
    }

    /// A load killed after some flags were set and before the rows went: the
    /// next conversion sets only the flags still NO, and then removes the rows.
    ///
    /// Revert-check: `label.predicate(present: false)` in
    /// `SystemLabelFlagConversion.setFlag`. Without it the message whose INBOX
    /// flag was already set is counted again: 2, not 1.
    func testConversion_resumedPartWay_setsOnlyTheFlagsStillNo() async throws {
        let storeURL = try makeV9Store()
        let stack = CoreDataStack(
            unloadedPersistentContainerForTesting: makeContainer(storeURL: storeURL),
            convertSystemLabels: { _, _ in SystemLabelFlagConversion.Outcome() }
        )
        let container = stack.persistentContainer
        try await stack.waitForStoreToLoad(timeout: 10)
        let setUp = container.newBackgroundContext()
        try await setUp.perform {
            let request = NSFetchRequest<Message>(entityName: "Message")
            request.predicate = MessagePredicates.id("read-locally")
            try XCTUnwrap(try setUp.fetch(request).first).hasInboxLabel = true
            try setUp.save()
        }

        let outcome = try SystemLabelFlagConversion.convertIfNeeded(
            storeAt: storeURL,
            in: container.persistentStoreCoordinator
        )

        XCTAssertEqual(outcome.flaggedMessageCounts[.inbox], 1)
        XCTAssertEqual(outcome.flaggedMessageCounts[.sent], 1)
        XCTAssertEqual(outcome.flaggedMessageCounts[.spam], 1)
        XCTAssertEqual(outcome.flaggedMessageCounts[.starred], 1)
        XCTAssertEqual(outcome.flaggedMessageCounts[.trash], 0)
        // INBOX, UNREAD, SENT, STARRED, SPAM, IMPORTANT and CATEGORY_PERSONAL.
        XCTAssertEqual(outcome.removedLabelRowCount, 7)
        let check = container.newBackgroundContext()
        try await check.perform {
            let inInbox = NSFetchRequest<Message>(entityName: "Message")
            inInbox.predicate = SystemLabel.inbox.predicate()
            XCTAssertEqual(try check.count(for: inInbox), 2)
            let systemRows = NSFetchRequest<Label>(entityName: "Label")
            systemRows.predicate = NSPredicate(format: "id IN %@", SystemLabel.reservedIDs)
            XCTAssertEqual(try check.count(for: systemRows), 0)
        }
    }

    /// A conversion that fails leaves the store detached and the failure
    /// latched as one a retry may clear; the retry converts it.
    ///
    /// Revert-check: `coordinator.remove(store)` in
    /// `CoreDataStack.convertSystemLabelsBeforeAnyRead`. Without it the store
    /// stays attached behind the latched error, and the retry, which reloads
    /// only a detached store, never runs.
    func testLoad_conversionFails_detachesTheStore_andARetryConvertsIt() async throws {
        let storeURL = try makeV9Store()
        let failures = FailureBudget(count: 1)
        let stack = CoreDataStack(
            unloadedPersistentContainerForTesting: makeContainer(storeURL: storeURL),
            convertSystemLabels: { url, coordinator in
                if failures.spend() {
                    throw NSError(domain: NSSQLiteErrorDomain, code: 10)
                }
                return try SystemLabelFlagConversion.convertIfNeeded(storeAt: url, in: coordinator)
            }
        )
        let container = stack.persistentContainer

        do {
            try await stack.waitForStoreToLoad(timeout: 10)
            XCTFail("The load should have failed")
        } catch CoreDataError.storeLoadFailed(let error) {
            guard case PersistentStoreLoadError.unavailable = error else {
                return XCTFail("Expected a retryable load error, got \(error)")
            }
            XCTAssertFalse(CoreDataStack.isDeterministicLoadFailure(error))
        }
        XCTAssertTrue(container.persistentStoreCoordinator.persistentStores.isEmpty)

        stack.retryLoadAfterFailure()
        try await stack.waitForStoreToLoad(timeout: 10)

        let context = container.newBackgroundContext()
        try await context.perform {
            let inInbox = NSFetchRequest<Message>(entityName: "Message")
            inInbox.predicate = SystemLabel.inbox.predicate()
            XCTAssertEqual(try context.count(for: inInbox), 2)
        }
    }

    // MARK: - Helpers

    /// The production store's options that matter here: history tracking,
    /// which the batch requests write to, and without which a store opened
    /// with it before is opened read-only.
    private func makeContainer(storeURL: URL) -> NSPersistentContainer {
        let container = TestCoreDataStack.makeUnloadedSQLiteContainer(storeURL: storeURL)
        container.persistentStoreDescriptions[0].setOption(true as NSNumber, forKey: NSPersistentHistoryTrackingKey)
        return container
    }

    /// `@unchecked Sendable`: `remaining` is guarded by `lock`.
    private final class FailureBudget: @unchecked Sendable {
        private let lock = NSLock()
        private var remaining: Int

        init(count: Int) {
            remaining = count
        }

        /// True while failures are left, spending one.
        func spend() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard remaining > 0 else { return false }
            remaining -= 1
            return true
        }
    }

    /// A model 9 store: the system labels and one user label as `Label` rows,
    /// joined to five messages as model 9's writers joined them.
    private func makeV9Store() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TestCoreDataStack-SystemLabelFlagsV10-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directoriesToRemove.append(directory)
        let storeURL = directory.appendingPathComponent("ESCChatmail.sqlite")

        // Both model versions name the same managed-object subclasses. Only
        // entity-name insertion and KVC are safe while the historical model
        // is alive.
        try autoreleasepool {
            let previousModel = try loadModel(named: "ESCChatmail 9")
            XCTAssertNil(previousModel.entitiesByName["Message"]?.attributesByName["hasInboxLabel"])
            let container = try open(model: previousModel, at: storeURL)
            let context = container.viewContext
            var labels: [String: NSManagedObject] = [:]
            for id in ["INBOX", "UNREAD", "SENT", "STARRED", "SPAM", "IMPORTANT", "CATEGORY_PERSONAL", "Label_7"] {
                let label = NSEntityDescription.insertNewObject(forEntityName: "Label", into: context)
                label.setValue(id, forKey: "id")
                label.setValue(id, forKey: "name")
                labels[id] = label
            }
            func message(_ id: String, labels labelIDs: [String], isUnread: Bool = false, isFromMe: Bool = false) {
                let message = NSEntityDescription.insertNewObject(forEntityName: "Message", into: context)
                message.setValue(id, forKey: "id")
                message.setValue("thread-\(id)", forKey: "gmThreadId")
                message.setValue(Date(timeIntervalSince1970: 1_800_000_000), forKey: "internalDate")
                message.setValue(isUnread, forKey: "isUnread")
                message.setValue(isFromMe, forKey: "isFromMe")
                message.setValue(Set(labelIDs.compactMap { labels[$0] }), forKey: "labels")
            }
            message("inbox-unread", labels: ["INBOX", "UNREAD", "IMPORTANT", "CATEGORY_PERSONAL", "Label_7"], isUnread: true)
            message("sent", labels: ["SENT"], isFromMe: true)
            message("spam-starred", labels: ["SPAM", "STARRED"])
            message("read-locally", labels: ["INBOX", "UNREAD"], isUnread: false)
            message("unlabelled", labels: [])
            try context.save()
            for store in container.persistentStoreCoordinator.persistentStores {
                try container.persistentStoreCoordinator.remove(store)
            }
        }
        return storeURL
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

    private func open(model: NSManagedObjectModel, at storeURL: URL) throws -> NSPersistentContainer {
        let container = NSPersistentContainer(name: "SystemLabelFlagsV10Migration", managedObjectModel: model)
        let description = NSPersistentStoreDescription(url: storeURL)
        description.type = NSSQLiteStoreType
        description.shouldAddStoreAsynchronously = false
        description.shouldMigrateStoreAutomatically = false
        description.shouldInferMappingModelAutomatically = false
        description.setOption(true as NSNumber, forKey: NSPersistentHistoryTrackingKey)
        container.persistentStoreDescriptions = [description]
        var loadError: Error?
        container.loadPersistentStores { _, error in loadError = error }
        if let loadError { throw loadError }
        return container
    }
}
