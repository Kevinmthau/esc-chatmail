import XCTest
@testable import esc_chatmail

/// Every background handler prepares persistence through the background entry
/// (`AppStartupBootstrap.preparePersistenceForBackgroundTask`, or `prepareForBackgroundSync`
/// on top of it), which leaves a store that would migrate closed for the foreground, and
/// what decides that reads nothing of the stack. Pinned from source: the production
/// defaults are the shared bootstrap and the app's own store, which no hosted test may run.
final class BackgroundLaunchEntrySourceTests: XCTestCase {
    // Revert-check: a background handler's default calling
    // `AppStartupBootstrap.shared.preparePersistenceIfNeeded()` again (the maintenance
    // tasks' did until this change), or any other file of the app calling it.
    func testBackgroundHandlers_neverPreparePersistenceDirectly() throws {
        // The single-attempt preparation is the bootstrap's own: the background entry joins
        // it, and the foreground reaches it through `preparePersistenceUntilReady()`.
        for path in try repositorySwiftFilePaths(under: "esc-chatmail")
        where path != "esc-chatmail/App/AppStartupBootstrap.swift" {
            XCTAssertFalse(try code(path).contains("preparePersistenceIfNeeded("), path)
        }
        var backgroundPaths = try repositorySwiftFilePaths(under: "esc-chatmail/Services/Background")
        backgroundPaths.append("esc-chatmail/Services/DatabaseMaintenance/DatabaseMaintenanceService.swift")
        for path in backgroundPaths {
            XCTAssertFalse(try code(path).contains("restoreAuthenticationIfNeeded("), path)
        }

        let sync = try code("esc-chatmail/Services/Background/BackgroundSyncManager.swift")
        XCTAssertTrue(sync.contains("await AppStartupBootstrap.shared.prepareForBackgroundSync()"))
        let maintenance = try code("esc-chatmail/Services/DatabaseMaintenance/DatabaseMaintenanceService.swift")
        XCTAssertTrue(maintenance.contains("await AppStartupBootstrap.shared.preparePersistenceForBackgroundTask()"))
        // The launch passes' task restores no session either (its directory is checked above).
        let launchRepair = try code("esc-chatmail/Services/Background/LaunchRepairBackgroundTask.swift")
        XCTAssertTrue(launchRepair.contains("await AppStartupBootstrap.shared.preparePersistenceForBackgroundTask()"))
    }

    // Revert-check: `prepareForBackgroundSync` going back to
    // `restoreAuthenticationIfNeeded()` alone, which prepares persistence with no admission.
    func testBackgroundSync_asksTheBackgroundEntryBeforeTheRestore() throws {
        let bootstrap = try code("esc-chatmail/App/AppStartupBootstrap.swift")
        let function = try XCTUnwrap(bootstrap.range(of: "func prepareForBackgroundSync() async -> BackgroundLaunchReadiness"))
        let rest = bootstrap[function.upperBound...]
        let entry = try XCTUnwrap(rest.range(of: "await preparePersistenceForBackgroundTask()"))
        let restore = try XCTUnwrap(rest.range(of: "await restoreAuthenticationIfNeeded()"))
        XCTAssertLessThan(entry.lowerBound, restore.lowerBound)
    }

    /// The decline is decided from the store's header and the record alone, so it creates
    /// no container, claims no load and waits on nothing (`BackgroundLaunchEntryTests` runs
    /// it on a real stack).
    ///
    /// Revert-check: the production admission or the preflight reaching for the shared
    /// stack (its container, its load, its readiness wait) or loading a model of its own.
    func testAdmission_readsNothingOfTheStack() throws {
        for path in [
            "esc-chatmail/App/BackgroundStoreAdmission.swift",
            "esc-chatmail/Services/CoreData/StoreMigrationPreflight.swift",
            "esc-chatmail/Services/CoreData/StoreLoadFailureRecord.swift"
        ] {
            let source = try code(path)
            for forbidden in [
                "CoreDataStack.shared", "persistentContainer", "waitForStoreToLoad", "loadPersistentStores",
                "retryLoadAfterFailure", "NSManagedObjectModel(", "NSPersistentContainer("
            ] {
                XCTAssertFalse(source.contains(forbidden), "\(path) uses \(forbidden)")
            }
        }
        let admission = try code("esc-chatmail/App/BackgroundStoreAdmission.swift")
        XCTAssertTrue(admission.contains("CoreDataStack.defaultStoreURL"), "The URL is read without creating the container")
    }

    /// The source with its comment lines removed.
    private func code(_ path: String) throws -> String {
        try repositorySource(path)
            .components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }
}
