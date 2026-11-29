import XCTest
@testable import esc_chatmail

/// Where the foreground's launch preparation asks `ForegroundStoreLoadPolicy`, pinned from
/// source: `prepareProductionAppPersistence` runs the real fresh-install check and the shared
/// stack, which no hosted test may run. The policy, the floor and the lease are run by
/// `ForegroundStoreUpdateTests`.
final class ForegroundStoreLoadSourceTests: XCTestCase {
    // Revert-check: moving the `ForegroundStoreLoadPolicy.plan(` call below the container's
    // first touch, or below the retry's reload, in `prepareProductionAppPersistence` (a
    // migration then starts before the floor is asked); and the refusal's `return false`
    // (the refused store is then opened anyway).
    func testPreparation_asksThePlanBeforeItTouchesOrReloadsTheStore() throws {
        let body = try preparationBody()

        let plan = try XCTUnwrap(body.range(of: "ForegroundStoreLoadPolicy.plan("), body)
        let retry = try XCTUnwrap(body.range(of: "CoreDataStack.shared.retryLoadAfterFailure()"), body)
        let touch = try XCTUnwrap(body.range(of: "_ = CoreDataStack.shared.persistentContainer"), body)
        XCTAssertLessThan(plan.lowerBound, retry.lowerBound)
        XCTAssertLessThan(plan.lowerBound, touch.lowerBound)

        let refusal = try XCTUnwrap(body.range(of: "case .refuseForSpace(let refusal):"), body)
        let refusalEnd = try XCTUnwrap(body.range(of: "case .load(let loadMigrates):", range: refusal.upperBound..<body.endIndex))
        let refusalArm = body[refusal.upperBound..<refusalEnd.lowerBound]
        XCTAssertTrue(refusalArm.contains("AppLoadingModel.shared.showStoreLoadFailure(refusal)"), String(refusalArm))
        XCTAssertTrue(refusalArm.contains("return false"), String(refusalArm))
    }

    // Revert-check: taking background time outside `if migrates {`, or dropping
    // `endBackgroundTime?()` from the `defer` in `prepareProductionAppPersistence` (the grant
    // then outlives the load, which UIKit answers at expiry by killing the process).
    func testPreparation_holdsBackgroundTimeOnlyWhileAMigrationRuns_andEndsItWhateverHappens() throws {
        let body = try preparationBody()

        let migrates = try XCTUnwrap(body.range(of: "if migrates {"), body)
        let begin = try XCTUnwrap(body.range(of: "StoreUpdateBackgroundTime.begin()"), body)
        let elseBranch = try XCTUnwrap(body.range(of: "} else {", range: migrates.upperBound..<body.endIndex))
        XCTAssertLessThan(migrates.lowerBound, begin.lowerBound)
        XCTAssertLessThan(begin.lowerBound, elseBranch.lowerBound)
        let deferBlock = try XCTUnwrap(body.range(of: "defer {", range: elseBranch.upperBound..<body.endIndex))
        let deferEnd = try XCTUnwrap(body.range(of: "}", range: deferBlock.upperBound..<body.endIndex))
        let deferred = body[deferBlock.upperBound..<deferEnd.lowerBound]
        XCTAssertTrue(deferred.contains("endBackgroundTime?()"), String(deferred))
        XCTAssertTrue(deferred.contains("AppLoadingModel.shared.setUpdatingStore(false)"), String(deferred))
    }

    /// `prepareProductionAppPersistence`'s body, comment lines left out.
    private func preparationBody() throws -> String {
        let source = try repositorySource("esc-chatmail/App/AppStartupBootstrap.swift")
            .components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        let start = try XCTUnwrap(source.range(of: "private func prepareProductionAppPersistence() async -> Bool {"))
        let end = try XCTUnwrap(source.range(of: "\n}\n", range: start.upperBound..<source.endIndex))
        return String(source[start.upperBound..<end.lowerBound])
    }
}
