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

    /// A chat reply whose attachments are all stored rows (its composer stored each file's row
    /// as the file's import finished, `DraftAttachmentRowWriter`) goes to the writer
    /// (architecture review 2026-11, concurrency-model#3 (D)).
    ///
    /// Revert-check: putting back `inputs.attachmentCount == 0` alone in
    /// `OptimisticSendWriteRoutePolicy.route(for:)` (no `isChatReply && attachmentsAreStoredRows`
    /// disjunct) fails this.
    func testRoute_chatReplyWhoseAttachmentsAreStoredRows_isTheWriter() {
        XCTAssertEqual(route(attachmentCount: 2, isChatReply: true, attachmentsAreStoredRows: true), .offMainWriter)
        XCTAssertEqual(route(isChatReply: true), .offMainWriter, "A chat reply with no attachment")
    }

    /// Attachments go to the writer only on a chat reply, and only as stored rows: each term of
    /// the disjunct alone keeps the view context, as does any other doubt beside it.
    ///
    /// Revert-check: dropping `inputs.isChatReply &&` from the disjunct in
    /// `OptimisticSendWriteRoutePolicy.route(for:)` fails the first assertion, and dropping
    /// `&& inputs.attachmentsAreStoredRows` the second.
    func testRoute_attachments_needAChatReplyAndStoredRows() {
        XCTAssertEqual(
            route(attachmentCount: 1, isChatReply: false, attachmentsAreStoredRows: true),
            .viewContext,
            "isChatReply: a compose sheet's or a forward's attachments"
        )
        XCTAssertEqual(
            route(attachmentCount: 1, isChatReply: true, attachmentsAreStoredRows: false),
            .viewContext,
            "attachmentsAreStoredRows: a row the store does not have"
        )
        XCTAssertEqual(
            route(viewContextHasChanges: true, attachmentCount: 1, isChatReply: true, attachmentsAreStoredRows: true),
            .viewContext,
            "viewContextHasChanges beside stored attachments"
        )
        XCTAssertEqual(
            route(attachmentCount: 1, isChatReply: true, attachmentsAreStoredRows: true, anchorIsUnsaved: true),
            .viewContext,
            "anchorIsUnsaved beside stored attachments"
        )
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
        isChatReply: Bool = false,
        attachmentsAreStoredRows: Bool = true,
        anchorIsUnsaved: Bool = false,
        carriesComposeDraft: Bool = false
    ) -> OptimisticSendWriteRoute {
        OptimisticSendWriteRoutePolicy.route(for: OptimisticSendWriteRouteInputs(
            viewContextHasChanges: viewContextHasChanges,
            attachmentCount: attachmentCount,
            isChatReply: isChatReply,
            attachmentsAreStoredRows: attachmentsAreStoredRows,
            anchorIsUnsaved: anchorIsUnsaved,
            carriesComposeDraft: carriesComposeDraft
        ))
    }
}
