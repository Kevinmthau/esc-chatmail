import XCTest

/// What keeps a `Message.lastViewedAt` stamp unheard and its readers honest, pinned from
/// source because each is something the app must not do anywhere
/// (`MessageLastViewedStampWrite` says why each matters). Comment lines are not read: the
/// notes about these rules name the symbols they forbid.
final class MessageLastViewedStampSourceTests: XCTestCase {
    /// A stamp reaches no context, so a context's copy of a message keeps whatever value it
    /// read. Any code that names the attribute outside its declaration and its writer is a
    /// reader that would see that stale copy, or a second writer. Step 12's eviction pass,
    /// which reads it in its candidate fetch's predicate, is the one reader to add here.
    ///
    /// Revert-check: naming `message.lastViewedAt` in any other app file fails this test.
    func testLastViewedAt_isNamedOnlyByItsDeclarationAndItsWriter() throws {
        let allowed: Set<String> = [
            "esc-chatmail/Services/Models/Message+Extensions.swift",
            "esc-chatmail/Services/Chat/MessageLastViewedStampWrite.swift",
            // Step 12's eviction pass: in its fetch predicates only (`agePredicate`).
            "esc-chatmail/Services/DatabaseMaintenance/ContentEvictionPolicy.swift",
        ]

        let naming = try appFiles { $0.contains("lastViewedAt") }

        XCTAssertEqual(Set(naming), allowed)
    }

    /// The writer's batch update reaches no context only because nothing turns it into a
    /// merge. Two ways could. The writer's result: it asks for a count, so the stamped rows'
    /// IDs never leave the store, and no `mergeChanges(fromRemoteContextSave:into:)` can be
    /// handed them (the app's merges of that kind each merge the IDs of their own batch
    /// delete). And a consumer of every store write: persistent history fetched and merged,
    /// or the coordinator's remote-change notification, which the app does not ask for
    /// (`CoreDataStack`). The Mac records the same history. One file may read history: the
    /// purge reads the timestamps of the transactions it is about to delete
    /// (`PersistentHistoryPurger`, from coredata-stack#5's branch), and never a change.
    ///
    /// Revert-check: `.updatedObjectIDsResultType` in place of `.updatedObjectsCountResultType`
    /// in `MessageLastViewedStampWrite.write`.
    func testNothingTurnsABatchUpdateIntoAMerge() throws {
        let allowedHistoryReaders: Set<String> = [
            "esc-chatmail/Services/DatabaseMaintenance/PersistentHistoryPurger.swift",
        ]
        let historyConsumers = try appFiles { line in
            line.contains("fetchHistory")
                || line.contains("NSPersistentHistoryTransaction")
                || line.contains("NSPersistentStoreRemoteChange")
        }
        let writer = try codeLines(of: "esc-chatmail/Services/Chat/MessageLastViewedStampWrite.swift")

        XCTAssertEqual(Set(historyConsumers).subtracting(allowedHistoryReaders), [])
        XCTAssertTrue(writer.contains { $0.contains(".updatedObjectsCountResultType") })
        XCTAssertFalse(writer.contains { $0.contains("updatedObjectIDsResultType") || $0.contains("fromRemoteContextSave") })
    }

    /// A transcript row notes its message as shown when its view appears. A view's
    /// `onAppear` has no test that runs it; the reader's note does
    /// (`EmailReaderViewModelTests.testResolveRoute_openedMessage_isStampedAsShown`).
    ///
    /// Revert-check: removing the call from the row's `onAppear` in `ChatMessagesView`, or
    /// moving it into the `onDisappear` after it.
    func testTranscriptRows_noteTheirMessageShownAsTheyAppear() throws {
        let transcript = try codeLines(of: "esc-chatmail/Views/Chat/ChatMessagesView.swift")
            .joined(separator: "\n")
        let rowActions = try codeLines(of: "esc-chatmail/Views/Chat/ChatTranscriptRowActions.swift")

        let enclosing = try XCTUnwrap(
            Self.enclosingModifier(of: "rowActions.noteRowShown(message.messageObjectID)", in: transcript),
            "The call is not in a modifier's closure"
        )
        XCTAssertEqual(enclosing, ".onAppear")
        XCTAssertTrue(rowActions.contains { $0.contains("lastViewedStamper.noteShown(messageObjectID)") })
    }

    /// The modifier (`.onAppear`, `.onDisappear`, …) whose trailing closure holds `call`: the
    /// nearest `.name {` before it whose brace is still open where the call is.
    static func enclosingModifier(of call: String, in source: String) -> String? {
        guard let callRange = source.range(of: call) else { return nil }
        let before = source[..<callRange.lowerBound]
        var depth = 0
        var index = before.endIndex
        while index > before.startIndex {
            index = before.index(before: index)
            switch before[index] {
            case "}":
                depth += 1
            case "{":
                if depth == 0 {
                    let head = before[..<index].trimmingCharacters(in: .whitespaces)
                    guard let dot = head.lastIndex(of: ".") else { return nil }
                    let name = String(head[dot...])
                    return name.allSatisfy { $0 == "." || $0.isLetter } ? name : nil
                }
                depth -= 1
            default:
                break
            }
        }
        return nil
    }

    // MARK: - Helpers

    /// The app files with a code line that `matches`, sorted.
    private func appFiles(where matches: (String) -> Bool) throws -> [String] {
        try repositorySwiftFilePaths(under: "esc-chatmail").filter { path in
            try codeLines(of: path).contains(where: matches)
        }
    }

    /// The file's lines that are not comment lines.
    private func codeLines(of path: String) throws -> [String] {
        try repositorySource(path)
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
    }
}
