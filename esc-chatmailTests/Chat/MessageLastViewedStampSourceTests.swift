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
        ]

        let naming = try appFiles { $0.contains("lastViewedAt") }

        XCTAssertEqual(Set(naming), allowed)
    }

    /// The writer's batch update reaches no context only because nothing turns its result
    /// into a merge: not the writer (it asks for a count, not the updated IDs), and nothing
    /// that consumes persistent history or the coordinator's remote-change notification,
    /// which the app does not ask for (`CoreDataStack`). The Mac records the same history;
    /// `PersistentHistoryPurger` only deletes it.
    ///
    /// Revert-check: `.updatedObjectIDsResultType` in place of `.updatedObjectsCountResultType`
    /// in `MessageLastViewedStampWrite.write`.
    func testNothingTurnsABatchUpdateIntoAMerge() throws {
        let consumers = try appFiles { line in
            line.contains("mergeChanges(fromRemoteContextSave")
                || line.contains("updatedObjectIDsResultType")
                || line.contains("fetchHistory")
                || line.contains("NSPersistentHistoryTransaction")
                || line.contains("NSPersistentStoreRemoteChange")
        }
        let writer = try codeLines(of: "esc-chatmail/Services/Chat/MessageLastViewedStampWrite.swift")

        XCTAssertEqual(consumers, [])
        XCTAssertTrue(writer.contains { $0.contains(".updatedObjectsCountResultType") })
    }

    /// A transcript row notes its message as shown when its view appears. A view's
    /// `onAppear` has no test that runs it; the reader's note does
    /// (`EmailReaderViewModelTests.testResolveRoute_openedMessage_isStampedAsShown`).
    ///
    /// Revert-check: removing the call from the row's `onAppear` in `ChatMessagesView`.
    func testTranscriptRows_noteTheirMessageShownAsTheyAppear() throws {
        let transcript = try codeLines(of: "esc-chatmail/Views/Chat/ChatMessagesView.swift")
        let rowActions = try codeLines(of: "esc-chatmail/Views/Chat/ChatTranscriptRowActions.swift")

        XCTAssertTrue(transcript.contains { $0.contains("rowActions.noteRowShown(message.messageObjectID)") })
        XCTAssertTrue(rowActions.contains { $0.contains("lastViewedStamper.noteShown(messageObjectID)") })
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
