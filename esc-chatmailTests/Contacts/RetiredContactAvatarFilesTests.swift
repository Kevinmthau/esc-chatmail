import XCTest
@testable import esc_chatmail

/// The contact photos earlier builds wrote under `Documents/Avatars` are removed once per
/// install, because nothing reads them since a Contacts lookup stopped writing them
/// (architecture review 2026-11, contacts-person#4).
final class RetiredContactAvatarFilesTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var avatarsDirectory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        suiteName = "RetiredContactAvatarFilesTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        avatarsDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RetiredContactAvatarFilesTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: avatarsDirectory)
        try super.tearDownWithError()
    }

    /// The first launch removes the files; no later launch removes anything.
    // Revert-check: `guard !defaults.bool(forKey: removedKey)` in `removeIfNeeded`
    // (every launch removes the folder again: two removals).
    func testRemoveIfNeeded_removesOnce() async {
        let removals = RemovalCounter()

        await RetiredContactAvatarFiles.removeIfNeeded(defaults: defaults) { await removals.increment() }
        await RetiredContactAvatarFiles.removeIfNeeded(defaults: defaults) { await removals.increment() }

        let count = await removals.count
        XCTAssertEqual(count, 1)
        XCTAssertTrue(defaults.bool(forKey: RetiredContactAvatarFiles.removedKey))
    }

    /// Through the sign-out's own removal, the files are gone.
    func testRemoveIfNeeded_throughTheSignOutsRemoval_removesTheFiles() async {
        let storage = AvatarStorage(avatarsDirectory: avatarsDirectory)
        let saved = await storage.saveAvatar(for: "friend@example.com", imageData: Data([0x01]))
        XCTAssertNotNil(saved, "Precondition: an avatar file from an earlier build")

        await RetiredContactAvatarFiles.removeIfNeeded(defaults: defaults) {
            await storage.deleteAllAvatars()
        }

        let stillStored = await storage.avatarExists(for: "friend@example.com")
        XCTAssertFalse(stillStored)
    }

    /// The launch asks for it from the process services, after their unit-test guard, so
    /// a background task's cold launch removes the files too and a test host never does.
    // Revert-check: the `RetiredContactAvatarFiles.removeIfNeeded()` call in
    // `startProductionProcessServices`.
    func testLaunch_asksForTheRemovalFromTheProcessServices() throws {
        let bootstrap = try repositorySource("esc-chatmail/App/AppStartupBootstrap.swift")
        let function = try XCTUnwrap(bootstrap.range(of: "private func startProductionProcessServices()"))
        let unitTestGuard = try XCTUnwrap(
            bootstrap.range(of: "guard !RuntimeEnvironment.isRunningUnitTests", range: function.upperBound..<bootstrap.endIndex)
        )
        let removal = try XCTUnwrap(bootstrap.range(of: "await RetiredContactAvatarFiles.removeIfNeeded()"))
        XCTAssertLessThan(unitTestGuard.lowerBound, removal.lowerBound)
        let nextFunction = bootstrap.range(of: "private func ", range: function.upperBound..<bootstrap.endIndex)
        XCTAssertLessThan(removal.lowerBound, nextFunction?.lowerBound ?? bootstrap.endIndex)
    }
}

private actor RemovalCounter {
    private(set) var count = 0

    func increment() {
        count += 1
    }
}
