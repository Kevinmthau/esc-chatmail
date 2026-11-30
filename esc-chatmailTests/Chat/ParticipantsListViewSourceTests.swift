import XCTest
@testable import esc_chatmail

/// Pins, from the source text, that the sheet a mailing list's header opens draws its
/// senders as they are resolved (`ParticipantsListView.updateFromMessageSenders`).
///
/// A list with hundreds of senders opened a sheet that stayed empty until the last of them
/// had been asked of Contacts. `ParticipantLoader.resolveSenders` hands the senders over a
/// batch at a time now, and `ParticipantsListPolicy.sendersToDraw` says which rows to draw,
/// and both are run by tests of their own. But the sheet is what passes the one to the
/// other, and with that argument gone every one of those tests still passed and the sheet
/// was empty again.
///
/// HONEST SCOPE: this reads the view's text, because the rows are the view's private state
/// and a test host is told nothing of what a SwiftUI list draws. It cannot tell that a row
/// appears: `ParticipantLoaderTests` runs the hand-over and
/// `FullEmailEntryPointPresentationTests` the rule. Nothing has been seen in the app.
final class ParticipantsListViewSourceTests: XCTestCase {
    /// Revert-check: deleting the `onProgress:` argument from the `resolveSenders` call in
    /// `ParticipantsListView.updateFromMessageSenders` makes this fail, and so does
    /// assigning `sendersSoFar.map { Self.senderItem($0) }` there with no
    /// `ParticipantsListPolicy.sendersToDraw`, which cuts a list being resolved again back
    /// to its first batch.
    /// The sheet hears a change of names on the main queue, where its `@State` changes: the
    /// post can come from a background executor. And it resolves again only where
    /// `ParticipantsListPolicy.refreshes` says so, not for every name a sync writes
    /// (architecture review 2026-11, contacts-person#4).
    // Revert-check: the `.receive(on: DispatchQueue.main)` on the sheet's
    // `.personDisplayInfoDidChange` publisher, and its `ParticipantsListPolicy.refreshes`
    // guard.
    func testSheet_hearsANameChangeOnMain_andOnlyForItsAddresses() throws {
        let view = try repositorySource("esc-chatmail/Views/Chat/ParticipantsListView.swift")
        let observer = try XCTUnwrap(view.range(of: "NotificationCenter.default.publisher(for: .personDisplayInfoDidChange)"))
        let tail = view[observer.upperBound...].prefix(400)
        XCTAssertTrue(tail.contains(".receive(on: DispatchQueue.main)"), String(tail))
        XCTAssertTrue(tail.contains("guard ParticipantsListPolicy.refreshes("), String(tail))
    }

    func testSendersSheet_sendersResolvedSoFar_areDrawnAsThePolicySays() throws {
        let load = try sendersLoad()
        let progress = try XCTUnwrap(
            load.firstIndex(of: "onProgress: { sendersSoFar in"),
            "The sheet no longer takes the senders resolved so far"
        )

        XCTAssertEqual(Array(load[(progress + 2)...].prefix(7)), [
            "cachedOtherParticipants = ParticipantsListPolicy.sendersToDraw(",
            "resolvedSoFar: sendersSoFar.map { Self.senderItem($0) },",
            "shown: cachedOtherParticipants,",
            "id: { $0.id },",
            "normalizedAddress: { EmailNormalizer.normalize($0.email) }",
            ")",
            "}"
        ])
    }

    /// A load that was cancelled (the sheet closed, or resolving again after a change in
    /// Contacts) still finishes the batch it is in and hands it over. The rows on screen
    /// are the next load's by then, so it draws nothing: not the batch, and not its result,
    /// which is short.
    ///
    /// Revert-check: deleting either `guard !Task.isCancelled else { return }` from
    /// `ParticipantsListView.updateFromMessageSenders` makes this fail: the one that opens
    /// the `onProgress` closure, or the one after the `resolveSenders` call.
    func testSendersSheet_cancelledLoad_drawsNeitherABatchNorItsResult() throws {
        let load = try sendersLoad()
        let progress = try XCTUnwrap(load.firstIndex(of: "onProgress: { sendersSoFar in"))
        let result = try XCTUnwrap(
            load.firstIndex(of: "cachedOtherParticipants = resolvedSenders.map { Self.senderItem($0) }"),
            "The sheet no longer draws the result of the load"
        )

        XCTAssertEqual(load[progress + 1], "guard !Task.isCancelled else { return }")
        XCTAssertEqual(load[result - 1], "guard !Task.isCancelled else { return }")
        XCTAssertGreaterThan(result, progress)
    }

    /// A group's sheet draws its participants as they are resolved too, by the same rule, and
    /// a cancelled load draws no batch (architecture review 2026-11,
    /// gap-message-shape-extremes#2).
    ///
    /// Revert-check: deleting the `onProgress:` argument from the
    /// `resolveParticipants(inConversation:…)` call in
    /// `ParticipantsListView.updateFromParticipantRows`, or its `guard !Task.isCancelled`.
    func testParticipantsSheet_participantsResolvedSoFar_areDrawnAsThePolicySays() throws {
        let load = try functionLines("private func updateFromParticipantRows() async {")
        let progress = try XCTUnwrap(
            load.firstIndex(of: "onProgress: { participantsSoFar in"),
            "The group sheet no longer takes the participants resolved so far"
        )

        XCTAssertEqual(Array(load[(progress + 1)...].prefix(8)), [
            "guard !Task.isCancelled else { return }",
            "cachedOtherParticipants = ParticipantsListPolicy.sendersToDraw(",
            "resolvedSoFar: participantItems(participantsSoFar),",
            "shown: cachedOtherParticipants,",
            "id: { $0.id },",
            "normalizedAddress: { EmailNormalizer.normalize($0.email) }",
            ")",
            "}"
        ])
    }

    /// Where two of a group's rows share a normalized address, the sheet shows the one the
    /// display order puts first, so the spelling and stored name it shows are the same on every
    /// load (`ConversationParticipantExtractor.participantsInDisplayOrder`, whose order
    /// `ConversationParticipantDisplayOrderTests` runs).
    ///
    /// Revert-check: iterating `participants`, the set, in place of
    /// `ConversationParticipantExtractor.displayOrderedParticipants(participants)` in
    /// `ParticipantsListView.updateFromParticipantRows`.
    func testParticipantsSheet_storedPersonForAnAddress_isPickedInDisplayOrder() throws {
        let load = try functionLines("private func updateFromParticipantRows() async {")

        XCTAssertTrue(load.contains(
            "for (participant, normalizedEmail) in ConversationParticipantExtractor.displayOrderedParticipants(participants) {"
        ))
    }

    /// The lines of the function the `signature` line opens, trimmed, without its comment lines
    /// and its empty ones.
    private func functionLines(_ signature: String) throws -> [String] {
        let code = try repositorySource("esc-chatmail/Views/Chat/ParticipantsListView.swift")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("//") }
        let function = try XCTUnwrap(code.firstIndex(of: signature), "ParticipantsListView no longer has \(signature)")
        let nextFunction = try XCTUnwrap(code[(function + 1)...].firstIndex { $0.contains("func ") })
        return Array(code[(function + 1)..<nextFunction])
    }

    /// The lines of `updateFromMessageSenders`, trimmed, without its comment lines and its
    /// empty ones.
    private func sendersLoad() throws -> [String] {
        let code = try repositorySource("esc-chatmail/Views/Chat/ParticipantsListView.swift")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("//") }
        let function = try XCTUnwrap(
            code.firstIndex(of: "private func updateFromMessageSenders() async {"),
            "ParticipantsListView no longer has updateFromMessageSenders"
        )
        let nextFunction = try XCTUnwrap(code[(function + 1)...].firstIndex { $0.contains("func ") })
        return Array(code[(function + 1)..<nextFunction])
    }
}
