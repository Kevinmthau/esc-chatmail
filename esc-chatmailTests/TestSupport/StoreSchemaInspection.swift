import CoreData
import SQLite3
import XCTest

/// What SQLite holds in a store file, read with the store detached from every coordinator,
/// for the model migration tests (`InverselessSelfEdgeV9MigrationTests`,
/// `SystemLabelFlagsV10MigrationTests`): its indexes and each table's root page, the
/// indexes a model declares, and the check that a migration kept them.
enum StoreSchemaInspection {
    /// Asserts what a migration must do to a store's indexes: every index `model` declares is
    /// there after it, and nothing went but an OS's per-column twin of a declared one.
    ///
    /// Never an equality of the two sets: an OS can add per-column indexes of its own beside a
    /// declared one, which a rebuilt table does not get back (iOS 26, CI run 46230698783).
    /// Checked by changing the readings: a declared index removed from the migrated set fails
    /// both checks, iOS 26's three twins added to model 8's set pass, and an undeclared index
    /// added there fails the second. No line of the app reverts it: the mapping is Core Data's
    /// inferred one.
    static func assertMigrationKeptIndexes(
        declaredBy model: NSManagedObjectModel,
        before: [String: Set<String>],
        after: [String: Set<String>],
        report: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for (table, names) in declaredIndexes(in: model) {
            XCTAssertTrue(
                names.isSubset(of: after[table, default: []]),
                "\(table) lost a declared index: \(names.subtracting(after[table, default: []]).sorted()). \(report)",
                file: file,
                line: line
            )
        }
        let twins = perColumnTwins(of: model)
        for (table, names) in before {
            let dropped = names.subtracting(after[table, default: []])
            XCTAssertTrue(
                dropped.isSubset(of: twins[table, default: []]),
                "\(table) lost an index that is not an OS's per-column twin of a declared one: \(dropped.subtracting(twins[table, default: []]).sorted()). \(report)",
                file: file,
                line: line
            )
        }
    }

    /// The tables of the first reading whose root page changed by the second: the ones a
    /// migration copied into a new table, where one it altered in place keeps its page. A table
    /// the migration made is not among them.
    static func rebuiltTables(before: [String: Int64], after: [String: Int64]) -> [String] {
        after.filter { table, rootPage in before[table].map { $0 != rootPage } ?? false }.keys.sorted()
    }

    /// The indexes `model` declares, as SQLite names them, by table: each
    /// entity's fetch indexes (`Z_<Entity>_<index>`) and uniqueness constraints
    /// (`Z_<Entity>_UNIQUE_<attributes>`). Relationship indexes
    /// (`Z<ENTITY>_Z<RELATIONSHIP>_INDEX`) are Core Data's own;
    /// `assertMigrationKeptIndexes`' second check covers them, since a
    /// migration may drop nothing but a per-column twin (`perColumnTwins`).
    static func declaredIndexes(in model: NSManagedObjectModel) -> [String: Set<String>] {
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
    static func perColumnTwins(of model: NSManagedObjectModel) -> [String: Set<String>] {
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
    static func indexChangeReport(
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
    static func tableRootPages(inStoreAt storeURL: URL) throws -> [String: Int64] {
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
    static func indexNames(inStoreAt storeURL: URL) throws -> [String: Set<String>] {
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

    /// How many rows `table` holds. `table` is a name the test spells, never input.
    static func rowCount(ofTable table: String, inStoreAt storeURL: URL) throws -> Int {
        var handle: OpaquePointer?
        let opened = sqlite3_open_v2(storeURL.path, &handle, SQLITE_OPEN_READONLY, nil)
        defer { sqlite3_close(handle) }
        guard opened == SQLITE_OK, let handle else {
            throw SQLiteOpenFailure(code: opened)
        }
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM \"\(table)\"", -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        guard prepared == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW else {
            throw SQLiteOpenFailure(code: prepared)
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    struct SQLiteOpenFailure: Error {
        let code: Int32
    }
}
