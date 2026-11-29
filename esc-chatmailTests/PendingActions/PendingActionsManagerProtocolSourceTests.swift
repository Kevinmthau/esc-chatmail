import XCTest
@testable import esc_chatmail

/// `PendingActionsManagerProtocol`'s `within:` members are required witnesses with no
/// protocol-extension default. The defaults that were there until 2026-11-27 forwarded a
/// missing or mistyped witness to the acquiring overloads, which call `acquireRun`:
/// `MessageActions` calls `within:` while it holds a conversation's turn and sync waits on
/// that turn, so the fallback was a permanent hang that compiled (architecture review
/// 2026-11, invariant-enforcement#2). Now a conformer that forgets one fails to compile,
/// which no runtime test can show; this pins the absence of the defaults from source.
///
/// The acquiring overloads themselves, and `cancelPendingAction(forMessageId:type:)`, were
/// removed on 2026-11-29: nothing in the app called them, and each wrote on the view
/// context under the exclusive run (architecture review 2026-11, concurrency-model#3). The
/// other tests here pin that they stay gone in any form: no `queue` requirement that does
/// not take a staged receipt and the caller's run, no row staged and no view context used
/// in the manager's files, and no run taken or write made in the `within:` witnesses.
final class PendingActionsManagerProtocolSourceTests: XCTestCase {
    private let protocolPath = "esc-chatmail/Services/PendingActions/PendingActionsManagerProtocol.swift"
    private let managerPath = "esc-chatmail/Services/PendingActions/PendingActionsManager.swift"

    // Revert-check: fails if an `extension PendingActionsManagerProtocol` is added back
    // anywhere in the app target, or if either `within:` requirement leaves the protocol.
    func testProtocol_hasNoExtensionDefaults_andRequiresBothWithinWitnesses() throws {
        for path in try repositorySwiftFilePaths(under: "esc-chatmail") {
            let source = try strippedSource(path)
            XCTAssertFalse(
                source.contains("extension PendingActionsManagerProtocol"),
                "\(path): a protocol-extension default turns a missing `within:` witness into the acquiring overload"
            )
        }

        let protocolSource = try strippedSource(protocolPath)
        XCTAssertEqual(
            protocolSource.components(separatedBy: "within syncRun: SyncRun").count - 1,
            2,
            "Both `within:` members are requirements of the protocol"
        )
    }

    /// Every `queue` requirement takes a receipt only `PendingActionEnqueue` makes and the
    /// caller's run, so none can name an action by its fields and insert the row itself,
    /// and none can take a run of its own. The protocol has no cancel either.
    ///
    /// Revert-check: putting back `queueAction(type:messageId:payload:)`,
    /// `queueConversationAction(type:sourceConversationId:messageIds:)` or
    /// `cancelPendingAction(forMessageId:type:)` as a requirement (with its witnesses)
    /// fails it.
    func testProtocol_everyQueueRequirementTakesAStagedReceiptAndTheCallersRun() throws {
        let protocolSource = try strippedSource(protocolPath)
        let queueSignatures = protocolSource
            .components(separatedBy: "func ")
            .dropFirst()
            .filter { $0.hasPrefix("queue") }
            .map { String($0.prefix { $0 != ")" }) }

        XCTAssertEqual(
            queueSignatures.count,
            2,
            "\(protocolPath): the two `within:` members are the protocol's only enqueue"
        )
        for signature in queueSignatures {
            XCTAssertTrue(
                signature.contains("_ action: PendingActionEnqueue.Staged"),
                "\(protocolPath): `func \(signature))` does not take a staged receipt"
            )
            XCTAssertTrue(
                signature.contains("within syncRun: SyncRun"),
                "\(protocolPath): `func \(signature))` does not take the caller's run"
            )
        }
        XCTAssertFalse(
            protocolSource.contains("func cancel"),
            "\(protocolPath): a cancel deleted rows on the view context under the exclusive run"
        )
    }

    /// The manager never inserts a row: `MessageActions` stages it in the save of the
    /// change it describes and tells the manager afterwards. So no file of the manager
    /// stages a row, inserts one, or uses the view context, which is where the removed
    /// enqueues and cancel wrote.
    ///
    /// Revert-check: putting `persistAction` back in `PendingActionsManager.swift` (a
    /// `PendingActionEnqueue.stageMessageAction` on `coreDataStack.viewContext`, then its
    /// save) fails it.
    func testManagerFiles_stageNoRowAndUseNoViewContext() throws {
        var managerFiles: [String] = []
        for path in try repositorySwiftFilePaths(under: "esc-chatmail") {
            let source = try strippedSource(path)
            guard source.contains("actor PendingActionsManager:")
                    || source.contains("extension PendingActionsManager") else {
                continue
            }
            managerFiles.append(path)
            // Word boundaries: `fetchNextPendingAction(context:` is a read, not an insert.
            for forbidden in [#"\bPendingActionEnqueue\.stage"#, #"\bPendingAction\(context:"#, #"\bviewContext\b"#] {
                XCTAssertNil(
                    source.range(of: forbidden, options: .regularExpression),
                    "\(path): the manager's files never write a row (`\(forbidden)`)"
                )
            }
        }
        XCTAssertTrue(
            managerFiles.contains(managerPath),
            "The scan found the manager's own file: \(managerFiles)"
        )
    }

    /// The `within:` witnesses are called under an account-work lease, and inside
    /// `MessageActions` under a conversation's turn, so they never wait for the exclusive
    /// run (a hang with a sync in flight, which waits on that turn) and never write. Each
    /// has one form: an overload beside it would be another way in.
    ///
    /// Revert-check: an `await syncRunCoordinator.waitUntilIdle()` in either witness's
    /// body, or a second `func queueAction(` in `PendingActionsManager.swift`, fails it.
    func testWithinWitnesses_takeNoRunAndWriteNothing() throws {
        let source = try strippedSource(managerPath)
        for name in ["func queueAction(", "func queueConversationAction("] {
            XCTAssertEqual(
                source.components(separatedBy: name).count - 1,
                1,
                "\(managerPath): `\(name)` has one form, the `within:` witness"
            )
            let body = try sourceBlock(after: name, open: "{", close: "}", in: source, path: managerPath)
            for forbidden in [
                "acquireRun", "beginRun", "waitUntilIdle", "acquireAccountWorkLease",
                "save", "PendingActionEnqueue.stage", "viewContext",
            ] {
                XCTAssertFalse(
                    body.contains(forbidden),
                    "\(managerPath): `\(name)` must not use `\(forbidden)`"
                )
            }
            XCTAssertTrue(
                body.contains("isActiveRun("),
                "\(managerPath): `\(name)` checks that its caller still owns its run"
            )
        }
    }

    private func strippedSource(_ path: String) throws -> String {
        try repositorySource(path)
            .components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }
}
