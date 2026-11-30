import XCTest
@testable import esc_chatmail

final class LogRedactionTests: XCTestCase {

    // MARK: - redact(email:)

    func testRedactEmail_standard_keepsFirstCharAndDomain() {
        XCTAssertEqual(Log.redact(email: "jane.doe@example.com"), "j***@example.com")
    }

    func testRedactEmail_singleCharLocal_masksEntireLocalPart() {
        XCTAssertEqual(Log.redact(email: "a@example.com"), "***@example.com")
    }

    func testRedactEmail_emptyLocalPart_masksLocalPart() {
        XCTAssertEqual(Log.redact(email: "@example.com"), "***@example.com")
    }

    func testRedactEmail_doesNotLeakLocalPartBeyondFirstChar() {
        let redacted = Log.redact(email: "supersecretuser@example.com")
        XCTAssertFalse(redacted.contains("supersecretuser"))
        XCTAssertFalse(redacted.contains("upersecret"))
        XCTAssertTrue(redacted.hasPrefix("s***@"))
    }

    func testRedactEmail_nonEmailValue_isFullyMasked() {
        XCTAssertEqual(Log.redact(email: "not-an-email"), "<redacted>")
    }

    func testRedactEmail_nilAndEmpty_returnNonePlaceholder() {
        XCTAssertEqual(Log.redact(email: nil), "<none>")
        XCTAssertEqual(Log.redact(email: ""), "<none>")
    }

    // MARK: - redact(address:)

    func testRedactAddress_headerWithDisplayName_dropsNameAndRedactsEmail() {
        let redacted = Log.redact(address: "Jane Doe <jane@example.com>")
        XCTAssertEqual(redacted, "j***@example.com")
        XCTAssertFalse(redacted.contains("Jane"))
        XCTAssertFalse(redacted.contains("Doe"))
    }

    func testRedactAddress_bareEmail_isRedacted() {
        XCTAssertEqual(Log.redact(address: "jane@example.com"), "j***@example.com")
    }

    /// RFC 5322 allows a comment inside the angle-addr, and the address
    /// parser leaves it out of the address (`EmailNormalizer.scanMailbox`),
    /// so this is redacted as the address alone. An angle-addr whose comment
    /// never closes has no address, and is masked whole. Either way no part
    /// of the name is logged.
    func testRedactAddress_commentInsideAngleAddr_logsNoPartOfTheName() {
        let cases = [
            ("Jane <jane@example.com (Jane Doe)>", "j***@example.com"),
            ("Jane <jane@example.com (Jane Doe>", "<redacted>")
        ]
        for (header, expected) in cases {
            let redacted = Log.redact(address: header)

            XCTAssertEqual(redacted, expected, header)
            XCTAssertFalse(redacted.contains("Jane"), header)
            XCTAssertFalse(redacted.contains("Doe"), header)
        }
    }

    func testRedactAddress_noParseableEmail_isFullyMasked() {
        XCTAssertEqual(Log.redact(address: "unknown"), "<redacted>")
    }

    func testRedactAddress_nilAndEmpty_returnNonePlaceholder() {
        XCTAssertEqual(Log.redact(address: nil), "<none>")
        XCTAssertEqual(Log.redact(address: ""), "<none>")
    }

    // MARK: - redact(url:)

    func testRedactURL_stripsPathQueryAndFragment() {
        let url = URL(string: "https://example.com/reset?token=secret#frag")!
        let redacted = Log.redact(url: url)
        XCTAssertEqual(redacted, "https://example.com/...")
        XCTAssertFalse(redacted.contains("token"))
        XCTAssertFalse(redacted.contains("secret"))
    }

    func testRedactURL_hostOnly_keepsSchemeAndHost() {
        XCTAssertEqual(Log.redact(url: URL(string: "https://example.com")!), "https://example.com")
    }

    func testRedactURL_trailingSlashOnly_treatedAsNoDetail() {
        XCTAssertEqual(Log.redact(url: URL(string: "https://example.com/")!), "https://example.com")
    }

    func testRedactURL_queryWithoutPath_marksDetail() {
        XCTAssertEqual(Log.redact(url: URL(string: "https://example.com?token=secret")!), "https://example.com/...")
    }

    func testRedactURL_fileURL_dropsPathThatMayEncodePII() {
        let url = URL(string: "file:///var/mobile/Containers/Avatars/amFuZUBleGFtcGxlLmNvbQ.jpg")!
        let redacted = Log.redact(url: url)
        XCTAssertEqual(redacted, "file:...")
        XCTAssertFalse(redacted.contains("Avatars"))
        XCTAssertFalse(redacted.contains("amFuZUB"))
    }

    func testRedactURL_nilURL_returnsNonePlaceholder() {
        let url: URL? = nil
        XCTAssertEqual(Log.redact(url: url), "<none>")
    }

    // MARK: - redact(url:) String overload

    func testRedactURLString_validURL_isRedacted() {
        XCTAssertEqual(Log.redact(url: "https://example.com/path?q=1"), "https://example.com/...")
    }

    func testRedactURLString_nilAndEmpty_returnNonePlaceholder() {
        XCTAssertEqual(Log.redact(url: String?.none), "<none>")
        XCTAssertEqual(Log.redact(url: ""), "<none>")
    }

    // MARK: - hashIdentifier(_:)

    func testHashIdentifierIsStableAndDoesNotExposeRawValue() {
        let rawID = "gmail-message-id-123456789"

        let firstHash = Log.hashIdentifier(rawID)
        let secondHash = Log.hashIdentifier(rawID)

        XCTAssertEqual(firstHash, secondHash)
        XCTAssertEqual(firstHash.count, 16)
        XCTAssertFalse(firstHash.contains(rawID))
        XCTAssertNotEqual(firstHash, rawID)
    }

    // MARK: - redact(error:)

    func testRedactErrorOmitsLocalizedDescription() {
        let error = NSError(
            domain: "SensitiveDomain",
            code: 42,
            userInfo: [NSLocalizedDescriptionKey: "token=secret@example.com"]
        )

        let redacted = Log.redact(error: error)

        XCTAssertEqual(redacted, "SensitiveDomain#42")
        XCTAssertFalse(redacted.contains("secret@example.com"))
        XCTAssertFalse(redacted.contains("token="))
    }

    // MARK: - Static production log guard

    func testProductionLogsDoNotAddRawSensitiveInterpolationPatterns() throws {
        // Revert-check: this file lives at esc-chatmailTests/Logging/, so the repo
        // root is three directories up. Two hops land on esc-chatmailTests/, and
        // appending "esc-chatmail" there does not exist — the enumerator then
        // yields nothing and this guard passes without reading app sources.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let productionRoot = repoRoot.appendingPathComponent("esc-chatmail", isDirectory: true)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: productionRoot.path),
            "App sources must exist at \(productionRoot.path)"
        )
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: productionRoot
                    .appendingPathComponent("Services/Sync/AccountPersister.swift")
                    .path
            ),
            "Scan root must be the app target, not esc-chatmailTests/"
        )

        var findings = Set<String>()
        var scannedSwiftFiles = 0
        let enumerator = try XCTUnwrap(
            FileManager.default.enumerator(
                at: productionRoot,
                includingPropertiesForKeys: nil
            )
        )

        for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
            scannedSwiftFiles += 1
            let contents = try String(contentsOf: fileURL, encoding: .utf8)
            let relativePath = fileURL.path.replacingOccurrences(
                of: repoRoot.path + "/",
                with: ""
            )

            // Warnings and errors are `LogMessage`s, which the compiler checks
            // (`testUnredactedLogSites_areTheReviewedOnes`); the scan reads the levels that
            // still take a `String`.
            for statement in Self.logStatements(in: contents) where !Self.takesLogMessage(statement) {
                guard Self.containsSensitiveRawLogInterpolation(statement) else { continue }
                findings.insert("\(relativePath)|\(statement)")
            }
        }

        XCTAssertGreaterThan(
            scannedSwiftFiles,
            100,
            "Expected to scan app Swift sources; scanned \(scannedSwiftFiles) files at \(productionRoot.path)"
        )

        let allowlist = Self.legacyRawSensitiveLogFingerprints
        let unexpected = findings.subtracting(allowlist)
        let stale = allowlist.subtracting(findings)
        var mismatch: [String] = []
        if !unexpected.isEmpty {
            mismatch.append(
                "New raw sensitive log interpolation(s) must use Log.redact(...) or Log.hashIdentifier(...):\n"
                    + unexpected.sorted().joined(separator: "\n")
            )
        }
        if !stale.isEmpty {
            mismatch.append(
                "Stale fingerprint(s) no longer match production sources and must be removed:\n"
                    + stale.sorted().joined(separator: "\n")
            )
        }
        XCTAssertTrue(mismatch.isEmpty, mismatch.joined(separator: "\n\n"))
    }

    /// Every line of the app that passes a value through `unredacted:`, the one escape from
    /// `LogMessage`'s labels (architecture review 2026-11, security-privacy#4), whether in a
    /// log call or not: a `LogMessage(unredacted: …)` built ahead of the call is a line here
    /// too. Each value is one the app makes: a call site's name, a fixed word, an enum's raw
    /// value, a count, geometry, or text already reduced (a summary of counts, a redacted error
    /// code). None is mail, an address, a name, a URL or an identifier Gmail assigned. A new
    /// `unredacted:` is a failure here until it is read and added; a removed one is a stale
    /// entry. Lines are counted, not collected in a set, so a second copy of a reviewed line
    /// is a new entry.
    ///
    /// Revert-check: put `MessageProcessor`'s large-body warning back on
    /// `\(unredacted: attachmentId)` and this fails, naming it.
    func testUnredactedLogSites_areTheReviewedOnes() throws {
        var found: [String] = []
        for path in try repositorySwiftFilePaths(under: "esc-chatmail")
            where path != "esc-chatmail/Services/Logging/LogMessage.swift" {
            for line in try repositorySource(path).components(separatedBy: "\n") where line.contains("unredacted:") {
                found.append("\(path)|\(line.trimmingCharacters(in: .whitespaces))")
            }
        }
        var unexpected = found.sorted()
        var stale: [String] = []
        for entry in Self.reviewedUnredactedLogSites.sorted() {
            if let index = unexpected.firstIndex(of: entry) {
                unexpected.remove(at: index)
            } else {
                stale.append(entry)
            }
        }
        XCTAssertEqual(unexpected, [], "Read each new unredacted: value before adding it here")
        XCTAssertEqual(stale, [], "Remove the entries no longer in the app")
    }

    private static let reviewedUnredactedLogSites: [String] = [
        "esc-chatmail/App/AppStartupBootstrap.swift|\"Background launch left the store closed (\\(unredacted: reason.rawValue)): store model \\(unredacted: storeOrdinal.map { String($0) } ?? \"unstamped\"), this build's \\(unredacted: StoreModelCompatibility.currentModelOrdinal().map { String($0) } ?? \"unknown\")\",",
        "esc-chatmail/App/esc_chatmailApp.swift|\"Launch initialization took \\(unredacted: SyncTimingRecorder.formatDuration(duration))\\(unredacted: SyncRunDurationPolicy.overBudgetSuffix(.launch))\",",
        "esc-chatmail/Platform/BackgroundActivityTaskRegistry.swift|Log.warning(\"Cannot schedule unknown background activity: \\(unredacted: identifier)\", category: .background)",
        "esc-chatmail/Services/API/GmailAPIClient.swift|Log.error(\"\\(unredacted: behavior.logContext) failed (attempt \\(attempt)/\\(allowedAttempts)): \\(error: error)\", category: .api)",
        "esc-chatmail/Services/Background/BackgroundRunJournal.swift|\"Background task \\(unredacted: task) ended \\(unredacted: outcome.rawValue)\\(unredacted: expired ? \" (expired)\" : \"\") after \\(seconds)s\",",
        "esc-chatmail/Services/Background/BackgroundTaskExpiryReport.swift|Log.warning(LogMessage(unredacted: message), category: .background)",
        "esc-chatmail/Services/Background/BackgroundTaskRegistry.swift|Log.error(\"Failed to schedule task: \\(unredacted: identifier)\", category: .background, error: error)",
        "esc-chatmail/Services/Background/BackgroundTaskRegistry.swift|Log.error(\"Unexpected task type for appRefresh: \\(unredacted: String(describing: type(of: task)))\", category: .background)",
        "esc-chatmail/Services/Background/BackgroundTaskRegistry.swift|Log.error(\"Unexpected task type for processing: \\(unredacted: String(describing: type(of: task)))\", category: .background)",
        "esc-chatmail/Services/Background/BackgroundTaskRegistry.swift|Log.warning(\"Cannot schedule unknown task: \\(unredacted: identifier)\", category: .background)",
        "esc-chatmail/Services/Background/BackgroundTaskRegistry.swift|Log.warning(\"No handler for task: \\(unredacted: identifier)\", category: .background)",
        "esc-chatmail/Services/Concurrency/GateHoldRecord.swift|Log.warning(LogMessage(unredacted: message), category: .performance)",
        "esc-chatmail/Services/Concurrency/GateStallWatch.swift|report: { message in Log.warning(LogMessage(unredacted: message), category: .performance) }",
        "esc-chatmail/Services/Config/Constants.swift|Log.error(\"Missing required configuration: \\(unredacted: key)\", category: .auth)",
        "esc-chatmail/Services/Contacts/ContactsResolver.swift|Log.warning(\"Contacts authorization failed for \\(unredacted: operation): \\(error: error)\", category: .general)",
        "esc-chatmail/Services/CoreData/CoreDataSaveOperations.swift|Log.error(\"Core Data save error in \\(unredacted: caller): \\(error: error)\", category: .coreData)",
        "esc-chatmail/Services/CoreData/CoreDataSaveOperations.swift|Log.error(\"Core Data save error in \\(unredacted: caller): \\(error: error)\", category: .coreData)",
        "esc-chatmail/Services/CoreData/CoreDataSaveOperations.swift|Log.error(\"Core Data save failed: \\(unredacted: line)\", category: .coreData)",
        "esc-chatmail/Services/CoreData/CoreDataStack+Background.swift|Log.error(\"Background operation failed in \\(unredacted: caller)\", category: .coreData, error: error)",
        "esc-chatmail/Services/CoreData/CoreDataStack+Background.swift|Log.error(\"Store not loaded in \\(unredacted: caller)\", category: .coreData, error: error)",
        "esc-chatmail/Services/CoreData/NSManagedObjectContext+Perform.swift|Log.error(\"Core Data save failed in \\(unredacted: caller)\", category: .coreData, error: error)",
        "esc-chatmail/Services/CoreData/NSManagedObjectContext+Perform.swift|Log.error(\"Failed to save: \\(unredacted: operation)\", category: category, error: error)",
        "esc-chatmail/Services/DatabaseMaintenance/DatabaseMaintenanceService+SQLite.swift|Log.error(LogMessage(unredacted: failureMessage), category: .coreData, error: error)",
        "esc-chatmail/Services/DatabaseMaintenance/DatabaseMaintenanceService.swift|Log.warning(LogMessage(unredacted: summary.text), category: .coreData)",
        "esc-chatmail/Services/DatabaseMaintenance/StoreMaintenanceCoordinator.swift|\"Store maintenance took \\(unredacted: SyncTimingRecorder.formatDuration(duration))\\(unredacted: SyncRunDurationPolicy.overBudgetSuffix(.maintenance))\",",
        "esc-chatmail/Services/HTMLContent/HTMLContentRecoveryService.swift|Log.warning(\"Failed to recover HTML for \\(hashed: messageId): \\(unredacted: errorCode)\", category: .ui)",
        "esc-chatmail/Services/Observability/DiagnosticsRecordStore.swift|\"Could not keep a MetricKit \\(unredacted: kind.rawValue) record: \\(error: error)\",",
        "esc-chatmail/Services/Observability/DiagnosticsRecordStore.swift|\"MetricKit \\(unredacted: kind.rawValue) payload of \\(projected.count) bytes exceeds the store's cap; not kept\",",
        "esc-chatmail/Services/Observability/DiagnosticsRecordStore.swift|Log.warning(\"MetricKit \\(unredacted: kind.rawValue) payload had nothing to keep\", category: .performance)",
        "esc-chatmail/Services/Observability/MetricKitDiagnosticsRecorder.swift|Log.warning(\"MetricKit delivered \\(payloads.count) diagnostic payload(s): \\(unredacted: summary)\", category: .performance)",
        "esc-chatmail/Services/PendingActions/MessageActions.swift|Log.error(\"Failed to load messages to \\(unredacted: mutation.operation)\", category: .coreData, error: error)",
        "esc-chatmail/Services/PendingActions/MessageActions.swift|Log.error(\"Failed to read a label to \\(unredacted: mutation.operation)\", category: .coreData, error: error)",
        "esc-chatmail/Services/PendingActions/MessageActions.swift|Log.error(\"Not doing \\(unredacted: operation): an object has no stored row\", category: .message)",
        "esc-chatmail/Services/PendingActions/MessageActions.swift|Log.error(\"Not doing \\(unredacted: operation): the view context could not be saved first\", category: .message)",
        "esc-chatmail/Services/PendingActions/MessageActions.swift|Log.error(\"Not queuing \\(unredacted: actionType.rawValue): local save failed\", category: .message)",
        "esc-chatmail/Services/PendingActions/MessageActions.swift|Log.error(\"Not queuing \\(unredacted: mutation.operation): nothing was saved\", category: .message)",
        "esc-chatmail/Services/PendingActions/MessageActions.swift|Log.warning(\"No messages to \\(unredacted: mutation.operation)\", category: .message)",
        "esc-chatmail/Services/PendingActions/PendingActionProcessor.swift|Log.error(\"Failed to update action status to '\\(unredacted: status)'\", category: .sync, error: error)",
        "esc-chatmail/Services/PendingActions/PendingActionProcessor.swift|Log.warning(\"PendingAction not found for status update to '\\(unredacted: status)'\", category: .sync)",
        "esc-chatmail/Services/Security/AuthSession.swift|\"Launch restore kept the session: the mailbox could not be checked (\\(unredacted: stageName))\",",
        "esc-chatmail/Services/Security/AuthSession.swift|Log.error(\"Failed to roll back account work after \\(unredacted: failureContext)\", category: .auth, error: error)",
        "esc-chatmail/Services/Security/AuthSession.swift|Log.error(LogMessage(unredacted: failureMessage), category: .coreData, error: error)",
        "esc-chatmail/Services/Security/MacUnitTestHostGuard.swift|\"Mac test host: refusing to run tests. \\(unredacted: reason) Run them with DESTINATION='platform=macOS' ./Scripts/codex-test.sh.\",",
        "esc-chatmail/Services/Security/RetiredAccountDirectory.swift|\"Could not rename \\(unredacted: directory.lastPathComponent) out of use; emptying it in place: \\(error: error)\",",
        "esc-chatmail/Services/Security/RetiredAccountDirectory.swift|Log.error(\"Refusing to remove \\(unredacted: tombstone.lastPathComponent): not a tombstone\", category: .auth)",
        "esc-chatmail/Services/Security/SandboxEvidence.swift|Log.warning(\"Sandbox evidence disagrees: \\(unredacted: disagreement).\", category: .general)",
        "esc-chatmail/Services/Security/SandboxTripwire.swift|\"Sandbox tripwire: \\(unredacted: operation.rawValue) refused to delete files. This process is not signed into an App Sandbox (entitlement \\(unredacted: String(describing: evidence.entitlement)), \\(unredacted: SandboxTripwirePolicy.containerIdentifierEnvironmentKey) \\(unredacted: evidence.environment[SandboxTripwirePolicy.containerIdentifierEnvironmentKey] == nil ? \"absent\" : \"set\")), so its Documents and Application Support folders are the user's own. Nothing was deleted.\",",
        "esc-chatmail/Services/Sync/DataCleanupService.swift|Log.error(\"Cleanup hold save failed in \\(unredacted: caller); rolling back\", category: .coreData, error: error)",
        "esc-chatmail/Services/Sync/Phases/ReconciliationPhase.swift|log.warning(\"\\(unredacted: message)\")",
        "esc-chatmail/Services/Sync/SyncEngine.swift|log.error(\"\\(unredacted: syncType) sync failed\", error: error)",
        "esc-chatmail/Services/Sync/SyncEngine.swift|log.error(\"\\(unredacted: syncType) sync stopped: not enough storage\", error: error)",
        "esc-chatmail/Services/Sync/SyncHelpers.swift|Log.warning(LogMessage(unredacted: line + SyncRunDurationPolicy.overBudgetSuffix(budget)), category: .sync)",
        "esc-chatmail/Services/Utilities/BackupExclusion.swift|\"Could not \\(unredacted: excluded ? \"exclude\" : \"include\") \\(hashed: url.lastPathComponent) \\(unredacted: excluded ? \"from\" : \"in\") backups: \\(error: error)\",",
        "esc-chatmail/Views/Chat/ChatMessagesCoordinator.swift|\"ChatView initial anchor: newest row still not realized after a nudge; nudging the transcript again; \\(unredacted: trackedGeometryDescription)\",",
        "esc-chatmail/Views/Chat/ChatMessagesCoordinator.swift|\"ChatView parked past content end; correcting (\\(self.consecutivePastContentEndCorrections) of \\(maximumCorrections)); \\(unredacted: self.trackedGeometryDescription)\",",
        "esc-chatmail/Views/Chat/ChatMessagesCoordinator.swift|\"ChatView parked past content end; correction bound reached; \\(unredacted: trackedGeometryDescription)\",",
        "esc-chatmail/Views/Chat/ChatMessagesCoordinator.swift|Log.warning(\"\\(unredacted: logMessage); \\(unredacted: trackedGeometryDescription)\", category: .ui)",
        "esc-chatmail/Views/Chat/ChatMessagesCoordinator.swift|Log.warning(LogMessage(unredacted: message), category: .ui)"
    ]

    /// The file operations' warnings name a file only by its hash (`hashed:`), and say
    /// why through the error's redacted chain (`error:`) (architecture review 2026-11,
    /// security-privacy#4): an avatar's file name is base64 of an address, and an
    /// attachment's is its Gmail ID. A raw `\(path)` no longer compiles in a warning; this
    /// keeps the two files off `unredacted:` for a name too.
    ///
    /// Revert-check: put `FileSystemErrorHandler.createDirectory(atPath:)`'s warning back
    /// on `\(unredacted: path)` and this fails.
    func testFileOperationWarnings_nameFilesOnlyByHash() throws {
        let files = [
            "esc-chatmail/Services/ErrorHandling/FileSystemErrorHandler.swift",
            "esc-chatmail/Services/Utilities/BackupExclusion.swift"
        ]
        var warnings = 0
        for path in files {
            let source = try repositorySource(path)
            for statement in Self.logStatements(in: source) where statement.hasPrefix("Log.warning(") {
                warnings += 1
                for value in Self.interpolationContents(in: statement) {
                    let allowed = value.hasPrefix("hashed:")
                        || value == "error: error"
                        || value.hasPrefix("unredacted: excluded ?")
                    XCTAssertTrue(allowed, "\(path): \\(\(value)) in \(statement)")
                }
            }
        }
        XCTAssertEqual(warnings, 9, "Every warning of the two files was read")
    }

    /// Revert-check: fails if `logStatements` reads one line at a time again (the value on
    /// the second line is never seen), if `opensLogCall` goes back to `Log.` alone (the
    /// `ScopedLogger` call is never seen), if the `id` / `message.id` rule is dropped, or if
    /// a hashed interpolation exempts its whole statement again.
    func testScan_readsCallsThatSpanLines_scopedLoggers_andMessageIDs() {
        let source = """
        Log.warning(
            "Full-message recovery did not contain synthesized inline attachment \\(requestedAttachmentId)",
            category: .attachment
        )
        self.log.error("Duplicate Message id \\(id) in local DB")
        log.warning("Failed to process message: \\(message.id)")
        Log.warning("Attempted to commit unknown transaction \\(transaction.id)", category: .sync)
        Log.error(
            "Failed to create attachment for message \\(Log.hashIdentifier(message.id))",
            category: .coreData,
            error: error
        )
        Log.warning("Body fetch failed for message \\(Log.hashIdentifier(gmailMessage.id)): \\(error)", category: .sync)
        let unrelated = (messageId)
        """

        let statements = Self.logStatements(in: source)
        XCTAssertEqual(statements.count, 6, "\(statements)")
        XCTAssertEqual(
            statements[0],
            "Log.warning( \"Full-message recovery did not contain synthesized inline attachment \\(requestedAttachmentId)\", category: .attachment )"
        )

        let flagged = statements.filter(Self.containsSensitiveRawLogInterpolation)
        XCTAssertEqual(flagged.count, 4, "\(flagged)")
        XCTAssertTrue(flagged.contains { $0.contains("requestedAttachmentId") })
        XCTAssertTrue(flagged.contains { $0.contains("Duplicate Message id") })
        XCTAssertTrue(flagged.contains { $0.contains("Failed to process message") })
        // A hashed ID is not a finding, and neither is a transaction's own UUID; a raw error
        // beside a hashed ID still is.
        XCTAssertFalse(flagged.contains { $0.contains("Failed to create attachment") })
        XCTAssertFalse(flagged.contains { $0.contains("transaction.id") })
        XCTAssertTrue(flagged.contains { $0.contains("Body fetch failed") })
    }

    /// Every `Log.…(` and `log.…(` call in a file, each as one line: a call that spans
    /// lines is joined with single spaces, from the line that opens it to the line that
    /// closes its parentheses. The scan used to read one line at a time and only lines
    /// holding `Log.`, so a value interpolated on the line after `Log.warning(`, or any
    /// call through a `ScopedLogger` (`log.error(…)`, `self.log.…`), was never seen
    /// (architecture review 2026-11, security-privacy#4).
    ///
    /// Revert-check: `testScan_readsCallsThatSpanLines_scopedLoggers_andMessageIDs` fails
    /// if this goes back to lines, or `containsSensitiveRawLogInterpolation` to `Log.` alone.
    private static func logStatements(in contents: String) -> [String] {
        let lines = contents.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var statements: [String] = []
        var index = 0
        while index < lines.count {
            guard Self.opensLogCall(lines[index]) else {
                index += 1
                continue
            }
            var parts: [String] = []
            var depth = 0
            var opened = false
            var end = index
            while end < lines.count {
                let line = lines[end]
                parts.append(line.trimmingCharacters(in: .whitespacesAndNewlines))
                for character in line {
                    if character == "(" {
                        depth += 1
                        opened = true
                    } else if character == ")" {
                        depth -= 1
                    }
                }
                if opened && depth <= 0 { break }
                end += 1
            }
            statements.append(parts.joined(separator: " "))
            index = end + 1
        }
        return statements
    }

    /// A warning or an error, whose message is a `LogMessage`.
    private static func takesLogMessage(_ statement: String) -> Bool {
        statement.range(
            of: #"^(Log|log|self\.log)\.(warning|error)\("#,
            options: .regularExpression
        ) != nil
    }

    private static func opensLogCall(_ line: String) -> Bool {
        line.range(
            of: #"(^|[^A-Za-z0-9_.])(Log|log|self\.log)\.(debug|info|warning|error|diagnostic)\("#,
            options: .regularExpression
        ) != nil
    }

    private static func containsSensitiveRawLogInterpolation(_ line: String) -> Bool {
        guard Self.opensLogCall(line) else { return false }

        if line.contains("localizedDescription") {
            return true
        }

        let sensitiveIdentifiers = [
            "messageid",
            "threadid",
            "attachmentid",
            "sender",
            "recipient",
            "email",
            "token",
            "url"
        ]

        return interpolationContents(in: line).contains { interpolation in
            let value = interpolation.trimmingCharacters(in: .whitespacesAndNewlines)
            // A redacted or hashed value is exempt on its own, never the whole call: the
            // guard used to exempt the statement, so one hashed ID beside a raw `\(error)`
            // silenced the error (PR 494 review).
            if value.contains("Log.redact(") || value.contains("Log.hashIdentifier(") {
                return false
            }
            let lowercasedValue = value.lowercased()
            if lowercasedValue.hasSuffix(".count") {
                return false
            }

            if ["error", "apierror", "urlerror", "nserror"].contains(value) {
                return true
            }
            // A Gmail message ID under the names the persister and reconciliation give it
            // (`\(id)`, `\(message.id)`, `\(processedMessage.id)`), which the substring list
            // below misses. Not every `.id`: a transaction's or a conversation's is a UUID
            // the app made.
            if lowercasedValue == "id" || lowercasedValue.hasSuffix("message.id") {
                return true
            }

            return sensitiveIdentifiers.contains { lowercasedValue.contains($0) }
        }
    }

    private static func interpolationContents(in line: String) -> [String] {
        var values: [String] = []
        var searchIndex = line.startIndex

        while let openingRange = line.range(of: "\\(", range: searchIndex..<line.endIndex) {
            var depth = 1
            var currentIndex = openingRange.upperBound
            var closingIndex: String.Index?

            while currentIndex < line.endIndex {
                let character = line[currentIndex]
                if character == "(" {
                    depth += 1
                } else if character == ")" {
                    depth -= 1
                    if depth == 0 {
                        closingIndex = currentIndex
                        break
                    }
                }
                currentIndex = line.index(after: currentIndex)
            }

            guard let closingIndex else { break }
            values.append(String(line[openingRange.upperBound..<closingIndex]))
            searchIndex = line.index(after: closingIndex)
        }

        return values
    }

    /// The raw interpolations that predate the scan, one fingerprint per call as
    /// `logStatements` renders it (a call that spans lines is joined with single spaces).
    /// Fixing one removes its entry; a stale entry fails the test, so the list cannot
    /// drift. Only debug, info and diagnostic calls are here, which a Release build drops:
    /// since 2026-11-29 a warning or an error is a `LogMessage` (security-privacy#4's stage
    /// 2), and its raw values had to be hashed, reduced or vouched for to compile.
    private static let legacyRawSensitiveLogFingerprints: Set<String> = [
        "esc-chatmail/Services/Attachments/AttachmentDownloader.swift|Log.debug(\"Download already in progress for attachment: \\(attachmentId)\", category: .attachment)",
        "esc-chatmail/Services/Attachments/AttachmentDownloader.swift|Log.debug(\"Skipping download for local attachment: \\(attachmentId)\", category: .attachment)",
        "esc-chatmail/Services/Attachments/CIDSchemeHandler.swift|Log.debug(\"CIDSchemeHandler: Empty Content-ID from URL: \\(url)\", category: .ui)",
        "esc-chatmail/Services/Attachments/CIDSchemeHandler.swift|Log.debug(\"CIDSchemeHandler: On-demand fetch failed for attachment \\(attachmentId): \\(error.localizedDescription)\", category: .ui)",
        "esc-chatmail/Services/Caching/AttachmentCacheActor.swift|Log.debug(\"Skipping downsample for \\(attachmentId): invalid target size \\(targetSize)\", category: .attachment)",
        "esc-chatmail/Services/Caching/DiskImageCache.swift|Log.debug(\"Failed to read cache file attributes: \\(fileURL.lastPathComponent)\", category: .general)",
        "esc-chatmail/Services/Caching/RenderedMessageCache.swift|Log.diagnostic( .htmlPreview, level: .debug, \"RenderedMessageCache event=invalidated message=\\(key.messageId) sourceSignature=\\(key.sourceSignature) reason=\\(reason.rawValue)\", category: .ui )",
        "esc-chatmail/Services/Chat/FullEmailOpenSession.swift|Log.diagnostic( .htmlPreview, level: .info, \"FullEmailOpenSession loaded message \\(loadedMessageId) sourceKind=\\(source.sourceKind.rawValue) sourceLocation=\\(source.sourceLocation.rawValue) presentation=\\(source.presentation.rawValue) hasHTML=\\(source.html != nil)\", category: .ui )",
        "esc-chatmail/Services/Chat/FullEmailOpenSession.swift|Log.diagnostic(.htmlPreview, level: .info, \"FullEmailOpenSession loading message \\(loadedMessageId)\", category: .ui)",
        "esc-chatmail/Services/Chat/FullEmailReaderCoordinator.swift|Log.info(\"Opening full message for \\(message.id)\", category: .ui)",
        "esc-chatmail/Services/Chat/FullEmailWebViewManager.swift|Log.diagnostic( .htmlPreview, level: .info, \"FullEmailWebViewManager webview_checkout_hit message=\\(messageId)\", category: .ui )",
        "esc-chatmail/Services/Chat/FullEmailWebViewManager.swift|Log.diagnostic( .htmlPreview, level: .info, \"FullEmailWebViewManager webview_checkout_miss message=\\(messageId) reason=\\(reason)\", category: .ui )",
        "esc-chatmail/Services/Compose/ComposeSendOrchestrator.swift|Log.info( \"Skipping Gmail send for already committed optimistic message \\(optimisticMessageID)\", category: .message )",
        "esc-chatmail/Services/Compose/ComposeSendOrchestrator.swift|Log.info(\"Background send completed after cancellation for optimistic message \\(optimisticMessageID)\", category: .message)",
        "esc-chatmail/Services/Compose/ComposeSendOrchestrator.swift|Log.info(\"Background send outcome was ambiguous for optimistic message \\(optimisticMessageID)\", category: .message)",
        "esc-chatmail/Services/Conversation/ConversationRollupUpdater.swift|Log.diagnostic( .conversationRollups, \"Conversation \\(conversation.id): All participants: \\(allParticipantEmails)\", category: .conversation )",
        "esc-chatmail/Services/Conversation/ConversationRollupUpdater.swift|Log.diagnostic( .conversationRollups, \"Excluding Hide My Email relay participant: \\(person.email)\", category: .conversation )",
        "esc-chatmail/Services/Conversation/ConversationRollupUpdater.swift|Log.diagnostic( .conversationRollups, \"Including unresolved participant placeholder for: \\(email)\", category: .conversation )",
        "esc-chatmail/Services/Conversation/ConversationRollupUpdater.swift|Log.diagnostic( .conversationRollups, \"My email: \\(myEmail) (normalized: \\(normalizedMyEmail))\", category: .conversation )",
        "esc-chatmail/Services/Conversation/ConversationRollupUpdater.swift|Log.diagnostic(.conversationRollups, \"Excluding self: \\(email)\", category: .conversation)",
        "esc-chatmail/Services/CoreData/CoreDataRecoveryHandler.swift|Log.info(\"Created backup before store reset: \\(backupURL.path)\", category: .coreData)",
        "esc-chatmail/Services/CoreData/CoreDataSaveOperations.swift|Log.debug(\"  - Detail: \\(detailedError.localizedDescription)\", category: .coreData)",
        "esc-chatmail/Services/EmailDOM/ParsedEmail.swift|Log.diagnostic( .htmlPreview, level: .debug, \"ParsedEmailProvider event=parse-failure message=\\(key.messageId) sourceSignature=\\(key.sourceSignature) duration=\\(String(format: \"%.3f\", duration))s failures=\\(parseFailureCount)\", category: .ui )",
        "esc-chatmail/Services/ErrorHandling/FileSystemErrorHandler.swift|Log.debug(\"Failed to get file size for \\(url.lastPathComponent)\", category: category)",
        "esc-chatmail/Services/ErrorHandling/FileSystemErrorHandler.swift|Log.debug(\"Failed to list contents of \\(url.lastPathComponent)\", category: category)",
        "esc-chatmail/Services/HTMLContent/CanonicalEmailContentLoader.swift|Log.diagnostic( .htmlPreview, level: .info, \"CanonicalEmailContentLoader message \\(messageId): no canonical content\", category: .ui )",
        "esc-chatmail/Services/HTMLContent/CanonicalEmailContentLoader.swift|Log.diagnostic( .htmlPreview, level: .info, \"CanonicalEmailContentLoader message \\(messageId): sourceKind=\\(content.sourceKind.rawValue) sourceLocation=\\(content.sourceLocation.rawValue) hasHTML=\\(content.hasHTMLSource)\", category: .ui )",
        "esc-chatmail/Services/HTMLContent/HTMLContentHandler.swift|Log.debug(\"Failed to read creation date for \\(fileURL.lastPathComponent)\", category: .general)",
        "esc-chatmail/Services/HTMLContent/HTMLContentLoader+SourcePreparation.swift|Log.debug( \"Warmed attachment-style remote image fallback for message \\(messageId)\", category: .ui )",
        "esc-chatmail/Services/HTMLContent/HTMLContentLoader+SourcePreparation.swift|Log.debug( \"wrappedHTMLIfMeaningful: original quality fallback for \\(messageId): \\(evaluation.summary)\", category: .ui )",
        "esc-chatmail/Services/HTMLContent/HTMLContentLoader+SourcePreparation.swift|Log.debug(\"wrappedHTMLIfMeaningful: original preferHTML content not meaningful for \\(messageId) (len=\\(safeHTML.count))\", category: .ui)",
        "esc-chatmail/Services/HTMLContent/HTMLContentLoader+SourcePreparation.swift|Log.debug(\"wrappedHTMLIfMeaningful: sanitized HTML not meaningful for \\(messageId) (len=\\(sanitizedHTML.count))\", category: .ui)",
        "esc-chatmail/Services/HTMLContent/HTMLContentLoader+SourcePreparation.swift|Log.debug(\"wrappedHTMLIfMeaningful: wrapped HTML not meaningful for \\(messageId) (len=\\(wrapped.count))\", category: .ui)",
        "esc-chatmail/Services/HTMLContent/HTMLContentLoader+SourcePreparation.swift|Log.debug(\"wrappedHTMLIfMeaningful: wrapped original preferHTML not meaningful for \\(messageId) (len=\\(wrapped.count))\", category: .ui)",
        "esc-chatmail/Services/HTMLContent/HTMLContentLoader.swift|Log.debug(\"loadContent: All HTML methods failed for \\(messageId), falling back to plain text (bodyText=\\(bodyText?.count ?? 0) chars)\", category: .ui)",
        "esc-chatmail/Services/HTMLContent/HTMLContentLoader.swift|Log.debug(\"loadContent: Method 1 (messageId file) rejected by wrappedHTMLIfMeaningful for \\(messageId) (htmlLen=\\(html.count))\", category: .ui)",
        "esc-chatmail/Services/HTMLContent/HTMLContentLoader.swift|Log.debug(\"loadContent: Method 2 (storageURI) rejected by wrappedHTMLIfMeaningful for \\(messageId) (htmlLen=\\(html.count))\", category: .ui)",
        "esc-chatmail/Services/HTMLContent/HTMLContentLoader.swift|Log.debug(\"loadContent: Method 3 (rawSourceHTML) rejected by wrappedHTMLIfMeaningful for \\(messageId) (htmlLen=\\(html.count))\", category: .ui)",
        "esc-chatmail/Services/HTMLContent/HTMLContentRecoveryService.swift|Log.debug(\"No HTML body found for message \\(messageId)\", category: .ui)",
        "esc-chatmail/Services/HTMLContent/HTMLContentRecoveryService.swift|Log.info(\"Recovered HTML content for message \\(messageId)\", category: .ui)",
        "esc-chatmail/Services/HTMLContent/OriginalEmailSourceLoader.swift|Log.diagnostic( .htmlPreview, level: .info, \"OriginalEmailSourceLoader message \\(messageId): HTML source existed but could not be prepared; not falling back to plain text\", category: .ui )",
        "esc-chatmail/Services/HTMLContent/OriginalEmailSourceLoader.swift|Log.diagnostic( .htmlPreview, level: .info, \"OriginalEmailSourceLoader message \\(messageId): HTML source existed but could not be prepared; using plain text fallback\", category: .ui )",
        "esc-chatmail/Services/HTMLContent/OriginalEmailSourceLoader.swift|Log.diagnostic( .htmlPreview, level: .info, \"OriginalEmailSourceLoader message \\(messageId): no source\", category: .ui )",
        "esc-chatmail/Services/HTMLContent/OriginalEmailSourceLoader.swift|Log.diagnostic( .htmlPreview, level: .info, \"OriginalEmailSourceLoader message \\(messageId): sourceKind=\\(source.sourceKind.rawValue) sourceLocation=\\(source.sourceLocation.rawValue) presentation=\\(source.presentation.rawValue)\", category: .ui )",
        "esc-chatmail/Services/PendingActions/ActionExecutor.swift|Log.diagnostic(.pendingActions, \"Executed archive for message: \\(messageId)\", category: .sync)",
        "esc-chatmail/Services/PendingActions/ActionExecutor.swift|Log.diagnostic(.pendingActions, \"Executed markRead for message: \\(messageId)\", category: .sync)",
        "esc-chatmail/Services/PendingActions/ActionExecutor.swift|Log.diagnostic(.pendingActions, \"Executed markUnread for message: \\(messageId)\", category: .sync)",
        "esc-chatmail/Services/PendingActions/ActionExecutor.swift|Log.diagnostic(.pendingActions, \"Executed star for message: \\(messageId)\", category: .sync)",
        "esc-chatmail/Services/PendingActions/ActionExecutor.swift|Log.diagnostic(.pendingActions, \"Executed unstar for message: \\(messageId)\", category: .sync)",
        "esc-chatmail/Services/PendingActions/PendingActionProcessor.swift|Log.diagnostic( .pendingActions, level: .info, \"Processed action: \\(type.rawValue) for message: \\(messageId ?? \"N/A\")\", category: .sync )",
        "esc-chatmail/Services/Preview/EmailPreviewPipeline.swift|Log.diagnostic( .htmlPreview, level: .info, \"EmailPreviewPipeline message \\(request.messageId): no HTML preview source\", category: .ui )",
        "esc-chatmail/Services/Preview/EmailPreviewPipeline.swift|Log.diagnostic( .htmlPreview, level: .info, \"EmailPreviewPipeline message \\(request.messageId): sourceKind=\\(previewSource.sourceKind.rawValue) \\(classification.diagnosticSummary)\", category: .ui )",
        "esc-chatmail/Services/Preview/EmailPreviewPipeline.swift|Log.diagnostic( .htmlPreview, level: .info, \"EmailPreviewPipeline message \\(request.messageId): using fallback preview source=\\(fallback.source)\", category: .ui )",
        "esc-chatmail/Services/Preview/EmailPreviewPipeline.swift|Log.diagnostic( .htmlPreview, level: .info, \"EmailPreviewPipeline newsletter fallback for message \\(request.messageId): preview model unavailable\", category: .ui )",
        "esc-chatmail/Services/Preview/EmailPreviewPipeline.swift|Log.diagnostic( .htmlPreview, level: .info, \"EmailPreviewPipeline transactional fallback for message \\(request.messageId): preview model unavailable\", category: .ui )",
        "esc-chatmail/Services/Preview/EmailPreviewSourceLoader.swift|Log.diagnostic( .htmlPreview, level: .info, \"EmailPreviewSourceLoader message \\(messageId): sourceKind=\\(canonicalContent.sourceKind.rawValue) sourceLocation=\\(canonicalContent.sourceLocation.rawValue)\", category: .ui )",
        "esc-chatmail/Services/Send/GmailSendService+OptimisticUpdates.swift|Log.info( \"Remote send mutation already consumed before API success for \\(optimisticMessageID)\", category: .message )",
        "esc-chatmail/Services/Send/GmailSendService+OptimisticUpdates.swift|Log.info( \"Retaining remote committed anchored send \\(optimisticMessageID) for sync routing\", category: .message )",
        "esc-chatmail/Services/Send/GmailSendService+OptimisticUpdates.swift|Log.info( \"Retaining remote committed list send \\(optimisticMessageID) until a reusable list conversation resolves\", category: .message )",
        "esc-chatmail/Services/Send/GmailSendService+OptimisticUpdates.swift|Log.info( \"Retaining remote committed send \\(optimisticMessageID) until its existing conversation route resolves\", category: .message )",
        "esc-chatmail/Services/Sync/HistoryProcessor.swift|Log.debug( \"Skipping \\(excludedMailboxLabel.lowercased()): \\(added.message.id)\", category: .sync )",
        "esc-chatmail/Services/Sync/HistoryProcessor.swift|Log.debug(\"Will fetch: \\(added.message.id)\", category: .sync)",
        "esc-chatmail/Services/Sync/LabelOperationProcessor.swift|Log.debug(\"Found local message \\(messageId), applying label removal\", category: .sync)",
        "esc-chatmail/Services/Sync/LabelOperationProcessor.swift|Log.debug(\"Message \\(messageId) not found locally - skipping\", category: .sync)",
        "esc-chatmail/Services/Sync/LabelOperationProcessor.swift|Log.debug(\"Removed label '\\(labelId)' from message \\(messageId)\", category: .sync)",
        "esc-chatmail/Services/Sync/LabelOperationProcessor.swift|Log.debug(\"Skipping server label \\(operation) for message \\(messageId) - local changes pending\", category: .sync)",
        "esc-chatmail/Services/Sync/MessagePersister.swift|Log.debug(\"Skipping \\(label.lowercased()) message: \\(id)\", category: .sync)",
        "esc-chatmail/Services/Sync/MessageProcessor.swift|Log.debug(\"Skipping embedded-HTML probe for message \\(messageId): \\(error)\", category: .sync)",
        "esc-chatmail/Services/Sync/Persistence/MessagePersister+Updates.swift|Log.debug( \"Preserving local mailbox state for message \\(processedMessage.id) while pending action exists\", category: .sync )",
        "esc-chatmail/Services/Sync/Persistence/MessagePersister+Updates.swift|Log.debug( \"Preserving local outgoing body text for message \\(processedMessage.id) over snippet-only sync body\", category: .sync )",
        "esc-chatmail/Services/Sync/Persistence/MessagePersister+Updates.swift|Log.debug(\"Updated existing message: \\(processedMessage.id)\", category: .sync)",
        "esc-chatmail/Services/Sync/SyncReconciliation.swift|log.debug(\"Label reconciliation: no mismatches (checked \\(recentMessageIds.count - stats.notInLocalDB) local messages)\")",
        "esc-chatmail/Services/Sync/SyncReconciliation.swift|log.debug(\"Message \\(messageId) was deleted from Gmail, skipping reconciliation\")",
        "esc-chatmail/Services/TextProcessing/EmailTextProcessor.swift|Log.debug(\"Failed to create attributed string from HTML: \\(error)\", category: .message)",
        "esc-chatmail/Views/Components/EmailContent/BaseEmailWebView.swift|Log.debug(\"WebView navigation failed: \\(error)\", category: .ui)",
        "esc-chatmail/Views/Components/EmailContent/BaseEmailWebView.swift|Log.debug(\"WebView preview height measurement failed: \\(error)\", category: .ui)",
        "esc-chatmail/Views/Components/EmailContent/BaseEmailWebView.swift|Log.debug(\"WebView provisional navigation failed: \\(error)\", category: .ui)",
        "esc-chatmail/Views/Components/EmailContent/EmailContentSection.swift|Log.diagnostic(.htmlPreview, \"EmailContentSection: No HTML content for message \\(message.id)\", category: .ui)",
        "esc-chatmail/Views/Components/EmailContent/FullEmailReaderWebView.swift|Log.debug(\"WebView navigation failed: \\(error)\", category: .ui)",
        "esc-chatmail/Views/Components/EmailContent/FullEmailReaderWebView.swift|Log.debug(\"WebView provisional navigation failed: \\(error)\", category: .ui)",
    ]
}
