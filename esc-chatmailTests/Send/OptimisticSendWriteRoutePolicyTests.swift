import XCTest
@testable import esc_chatmail

/// Which context an optimistic send's graph is written through (architecture review 2026-11,
/// concurrency-model#3 step 3, Part B). Where the inputs are read is pinned in
/// `GmailSendServiceOffMainGraphTests`.
final class OptimisticSendWriteRoutePolicyTests: XCTestCase {
    /// Revert-check: making `OptimisticSendWriteRoutePolicy.route(for:)` answer `.viewContext`
    /// fails this.
    func testRoute_textOnlyToAStoredConversation_withNothingUnsaved_isTheWriter() {
        XCTAssertEqual(route(), .offMainWriter)
    }

    /// Any of them alone keeps today's path.
    ///
    /// Revert-check: dropping any one term from `OptimisticSendWriteRoutePolicy.route(for:)`
    /// fails the assertion that names it.
    func testRoute_isTheViewContext_forEachThingAPrivateContextCannotSee() {
        XCTAssertEqual(route(viewContextHasChanges: true), .viewContext, "viewContextHasChanges")
        XCTAssertEqual(route(attachmentCount: 1), .viewContext, "attachmentCount")
        XCTAssertEqual(route(anchorIsUnsaved: true), .viewContext, "anchorIsUnsaved")
    }

    /// A compose send that hands its stored draft over keeps the view context, though it
    /// qualifies for the writer in every other term: only that path deletes the draft in the
    /// graph's save and writes it back on a rollback to the composer.
    ///
    /// Revert-check: drop `!inputs.carriesComposeDraft` from
    /// `OptimisticSendWriteRoutePolicy.route(for:)` (the writer).
    func testRoute_composeSendHandingItsDraftOver_isTheViewContext() {
        XCTAssertEqual(route(carriesComposeDraft: true), .viewContext)
    }

    private func route(
        viewContextHasChanges: Bool = false,
        attachmentCount: Int = 0,
        anchorIsUnsaved: Bool = false,
        carriesComposeDraft: Bool = false
    ) -> OptimisticSendWriteRoute {
        OptimisticSendWriteRoutePolicy.route(for: OptimisticSendWriteRouteInputs(
            viewContextHasChanges: viewContextHasChanges,
            attachmentCount: attachmentCount,
            anchorIsUnsaved: anchorIsUnsaved,
            carriesComposeDraft: carriesComposeDraft
        ))
    }
}
