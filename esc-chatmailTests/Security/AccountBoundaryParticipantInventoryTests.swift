import XCTest

/// Every account-boundary participant, enumerated from the app's source and mapped to the route
/// by which `AuthSession` closes it and the route by which it reopens it (architecture review
/// 2026-11, invariant-enforcement#3).
///
/// A participant is a type declaring `func reopenAccountWork…` or `func reopenAdmission…`
/// (CLAUDE.md, "Account-generation boundary"). The scan reads every file under `esc-chatmail/`
/// and counts them itself, so no number kept by hand can drift. Each must have a row in
/// `table`, written as the steps from `AuthSession` to the participant: a reviewed root (the
/// four removal paths' one body `removeAccountState` and the destructive cleanup
/// `performDurableLocalCleanup` for a close, the all-or-none `reopenAccountWork(after:)` for a
/// reopen), then `AuthSession.init`'s injectable closures and the fan-outs below them
/// (`HTMLContentLoader.closeAccountWorkAndClearCaches()` and its `reopenAccountWork()`,
/// `FullEmailWebViewManager`'s, `EmailPreviewSnapshotRenderer`'s), to a call on the participant.
/// Each step's call must stand, as code compiled into every build (under no `#if`), in that
/// step's body or closure, and must invoke the next step, the last one the participant's own
/// close (for the send registry, its drain) or reopen. A step through one of `AuthSession.init`'s
/// closures also needs the closure stored under its own name and `AuthSession.shared` built with
/// the defaults; a call on a property needs no local binding of that name in the step's body,
/// and the property's owner's `shared` built with its defaults. Types are named in full
/// (`Outer.Inner`), so a nested type of a participant's name is a participant of its own, and two
/// types of one name fail. A participant with no row fails with where to wire it; a row whose
/// type no longer declares either fails too, and so does an exempt row whose type declares them a
/// different number of times. Unwired, a participant never closes, and the next account reads the
/// previous one's data.
///
/// HONEST SCOPE: a source scan sees names and text, not what runs.
/// - It proves a call stands in the step's body, not that it executes: a call behind an early
///   return, in a branch never taken or in a `Task` nobody awaits passes. Nor does it see order
///   or draining (that a close cancels and awaits its work before the store goes): the
///   participants' own boundary suites and `AuthSessionTests` pin those.
/// - That every removal path runs `removeAccountState` and the destructive cleanup, and every
///   publish runs `reopenAccountWork(after:)` first, is `AuthSessionTests`' to show
///   (`testRemovalPaths_runOneBodyInOneOrder_insideQuiescence` and the reopen tests), not this
///   scan's: it starts from those three bodies.
/// - Only types declaring those two names are found. Account-scoped state that closes under
///   other names (`SyncRunCoordinator`'s quiescence, the pending-action queue's
///   `resetPendingActionRetryState`, `resetSyncStorageState`, the alias managers'
///   `invalidate`, `TokenManager`'s own epoch, `FullEmailOpenSession`'s
///   `invalidateForAccountTransition()`, which only `FullEmailWebViewManager` calls) is outside
///   it, and so is the send registry's `closeAdmission()`, which each entry path calls before its
///   first await: its route here checks the drain.
/// - The table maps types, not instances. `Dependencies.makeOutboundReplyContextBuilder()` builds
///   an `HTMLContentLoader` of its own. The reply resolver registry drains its private result
///   cache during account cleanup. A property is checked by its declarations' text and its owner's `shared`
///   initializer, not by what it holds at run time.
/// - Swift is read by a small lexer that blanks comments, string text and `#/…/#` regex
///   literals. A shape it does not know (a bare `/…/` regex literal, which this Swift 5 target
///   does not enable) could hide code;
///   `testParticipantScan_comparedWithALineSearch_findsTheSameDeclarations` cross-checks the
///   declarations.
final class AccountBoundaryParticipantInventoryTests: XCTestCase {
    // MARK: - The reviewed table

    /// Where a step's call stands.
    private enum Scope: Equatable, CustomStringConvertible {
        /// The body of the function of `type`, in `path`, whose declaration line starts with
        /// `signature` (modifiers included).
        case body(path: String, type: String, signature: String)
        /// The default value, a closure, of that function's parameter `label`.
        case parameterDefault(path: String, type: String, signature: String, label: String)

        var path: String {
            switch self {
            case let .body(path, _, _), let .parameterDefault(path, _, _, _): return path
            }
        }

        var type: String {
            switch self {
            case let .body(_, type, _), let .parameterDefault(_, type, _, _): return type
            }
        }

        var signature: String {
            switch self {
            case let .body(_, _, signature), let .parameterDefault(_, _, signature, _): return signature
            }
        }

        var description: String {
            switch self {
            case let .body(path, type, signature):
                return "the body of \(type)'s `\(signature)…` (\(path))"
            case let .parameterDefault(path, type, signature, label):
                return "the default closure of `\(label):` in \(type)'s `\(signature)…` (\(path))"
            }
        }
    }

    /// One step of a route: `call`, written as it stands in `scope`.
    private struct Hop {
        let scope: Scope
        let call: String
        /// Where the call's receiver is a property: its declarations in the scope's type, each
        /// naming the property, one naming the type the call reaches.
        let receiver: [String]

        init(_ scope: Scope, _ call: String, receiver: [String] = []) {
            self.scope = scope
            self.call = call
            self.receiver = receiver
        }
    }

    private enum Role {
        case participant(close: [Hop], reopen: [Hop])
        /// Declares one of the names, `declarations` times, but holds no account work of its own.
        case notAParticipant(reason: String, declarations: Int)
    }

    private struct Row {
        let type: String
        let role: Role
    }

    private static let authSession = "esc-chatmail/Services/Security/AuthSession.swift"
    private static let loader = "esc-chatmail/Services/HTMLContent/HTMLContentLoader.swift"
    private static let readerPool = "esc-chatmail/Services/Chat/FullEmailWebViewManager.swift"
    private static let snapshotRenderer = "esc-chatmail/Services/Preview/EmailPreviewSnapshotRenderer.swift"

    /// The four removal paths' one body (PR 632): the two sign-outs and the crash-resume pair.
    private static let removalBody = Scope.body(
        path: authSession, type: "AuthSession", signature: "private func removeAccountState("
    )
    /// The destructive cleanup each removal runs, and a sign-in over another account's store.
    private static let durableCleanup = Scope.body(
        path: authSession, type: "AuthSession", signature: "private func performDurableLocalCleanup("
    )
    /// The all-or-none reopen every published session goes through.
    private static let reopenAll = Scope.body(
        path: authSession,
        type: "AuthSession",
        signature: "func reopenAccountWork(after transition: OutboundAccountTransition)"
    )
    private static let closeRoots = [removalBody, durableCleanup]
    private static let reopenRoots = [reopenAll]

    /// One of `AuthSession.init`'s injectable closures.
    private static func initClosure(_ label: String) -> Scope {
        .parameterDefault(path: authSession, type: "AuthSession", signature: "init(", label: label)
    }

    private static func closedWithHTMLContent(_ call: String) -> [Hop] {
        [Hop(durableCleanup, "try await cleanupHTMLContent()"), Hop(initClosure("cleanupHTMLContent"), call)]
    }

    private static func reopenedWithHTMLContent(_ call: String) -> [Hop] {
        [Hop(reopenAll, "try await reopenHTMLContent()"), Hop(initClosure("reopenHTMLContent"), call)]
    }

    private static func closedWithDownloads(_ call: String) -> [Hop] {
        [Hop(removalBody, "await cleanupDownloads()"), Hop(initClosure("cleanupDownloads"), call)]
    }

    private static func reopenedWithDownloads(_ call: String) -> [Hop] {
        [Hop(reopenAll, "await reopenDownloads()"), Hop(initClosure("reopenDownloads"), call)]
    }

    private static let participantCachesClosed = [
        Hop(removalBody, "await clearParticipantCaches()"),
        Hop(
            initClosure("clearParticipantCaches"),
            "await ProductionParticipantCacheAccountTransition.closeAccountWorkAndClear()"
        ),
    ]
    private static let participantCachesReopened = [
        Hop(reopenAll, "await reopenParticipantCaches()"),
        Hop(
            initClosure("reopenParticipantCaches"),
            "await ProductionParticipantCacheAccountTransition.reopenAccountWork()"
        ),
    ]

    private static func closedWithParticipantCaches(_ call: String) -> [Hop] {
        participantCachesClosed + [
            Hop(
                .body(
                    path: authSession,
                    type: "ProductionParticipantCacheAccountTransition",
                    signature: "static func closeAccountWorkAndClear("
                ),
                call
            ),
        ]
    }

    private static func reopenedWithParticipantCaches(_ call: String) -> [Hop] {
        participantCachesReopened + [
            Hop(
                .body(
                    path: authSession,
                    type: "ProductionParticipantCacheAccountTransition",
                    signature: "static func reopenAccountWork("
                ),
                call
            ),
        ]
    }

    /// Through `AuthSession.reopenAttachmentAdmission`, which asks both attachment owners once
    /// each, to its parameter `label`'s default.
    private static func reopenedWithAttachmentAdmission(_ label: String, _ call: String) -> [Hop] {
        let signature = "static func reopenAttachmentAdmission("
        return reopenedWithDownloads("await AuthSession.reopenAttachmentAdmission()") + [
            Hop(.body(path: authSession, type: "AuthSession", signature: signature), "await \(label)()"),
            Hop(
                .parameterDefault(path: authSession, type: "AuthSession", signature: signature, label: label),
                call
            ),
        ]
    }

    private static func closedByLoader(_ call: String, receiver: [String] = []) -> [Hop] {
        closedWithHTMLContent("await HTMLContentLoader.shared.closeAccountWorkAndClearCaches()") + [
            Hop(
                .body(path: loader, type: "HTMLContentLoader", signature: "func closeAccountWorkAndClearCaches("),
                call,
                receiver: receiver
            ),
        ]
    }

    private static func reopenedByLoader(_ call: String, receiver: [String] = []) -> [Hop] {
        reopenedWithHTMLContent("await HTMLContentLoader.shared.reopenAccountWork()") + [
            Hop(
                .body(path: loader, type: "HTMLContentLoader", signature: "func reopenAccountWork("),
                call,
                receiver: receiver
            ),
        ]
    }

    private static let loaderResultCache = ["private let resultCache = HTMLContentResultCache()"]
    private static let loaderRemoteImageFallback = [
        "let remoteImageAttachmentFallback: HTMLRemoteImageAttachmentFallback",
        "remoteImageAttachmentFallback: HTMLRemoteImageAttachmentFallback = .shared",
    ]
    private static let rendererScheduler = [
        "private let scheduler: any EmailPreviewSnapshotRenderScheduling",
        "self.scheduler = scheduler ?? EmailPreviewSnapshotRenderScheduler.shared",
    ]
    private static let outboundRegistry = [
        "private let outboundTaskRegistry: OutboundTaskRegistry",
        "self.outboundTaskRegistry = outboundTaskRegistry ?? .shared",
    ]

    /// The reviewed map, one row per type the scan finds. A new participant adds its row here
    /// once it is wired; the failure for a missing row says where.
    private static let table: [Row] = [
        // AuthSession.init's HTML closures.
        Row(type: "CacheCoordinator", role: .participant(
            close: closedWithHTMLContent("await CacheCoordinator.shared.closeAccountWorkAndAwait()"),
            reopen: reopenedWithHTMLContent("CacheCoordinator.shared.reopenAccountWork()")
        )),
        Row(type: "HTMLContentHandler", role: .participant(
            close: closedWithHTMLContent("HTMLContentHandler.shared.closeAccountWork()"),
            reopen: reopenedWithHTMLContent("try HTMLContentHandler.shared.reopenAccountWork()")
        )),
        Row(type: "HTMLContentRecoveryService", role: .participant(
            close: closedWithHTMLContent("await HTMLContentRecoveryService.shared.closeAccountWorkAndAwait()"),
            reopen: reopenedWithHTMLContent("HTMLContentRecoveryService.shared.reopenAccountWork()")
        )),
        Row(type: "HTMLContentLoader", role: .participant(
            close: closedWithHTMLContent("await HTMLContentLoader.shared.closeAccountWorkAndClearCaches()"),
            reopen: reopenedWithHTMLContent("await HTMLContentLoader.shared.reopenAccountWork()")
        )),
        Row(type: "ReplyQuotedHTMLResolverRegistry", role: .participant(
            close: closedWithHTMLContent("await ReplyQuotedHTMLResolverRegistry.shared.closeAndDrain()"),
            reopen: reopenedWithHTMLContent("ReplyQuotedHTMLResolverRegistry.shared.reopenAccountWork()")
        )),
        Row(type: "ForwardSummaryMemo", role: .participant(
            close: closedWithHTMLContent("ForwardSummaryMemo.closeAccountWorkAndClear()"),
            reopen: reopenedWithHTMLContent("ForwardSummaryMemo.reopenAccountWork()")
        )),
        Row(type: "EmailPreviewCardHeightMemo", role: .participant(
            close: closedWithHTMLContent("EmailPreviewCardHeightMemo.shared.closeAccountWorkAndClear()"),
            reopen: reopenedWithHTMLContent("EmailPreviewCardHeightMemo.shared.reopenAccountWork()")
        )),
        Row(type: "MessageBubbleHTMLAnalysisCache", role: .participant(
            close: closedWithHTMLContent("MessageBubbleHTMLAnalysisCache.shared.closeAccountWorkAndClear()"),
            reopen: reopenedWithHTMLContent("MessageBubbleHTMLAnalysisCache.shared.reopenAccountWork()")
        )),
        Row(type: "EmailPreviewSnapshotRenderer", role: .participant(
            close: closedWithHTMLContent("await EmailPreviewSnapshotRenderer.shared.closeAccountWorkAndAwait()"),
            reopen: reopenedWithHTMLContent("EmailPreviewSnapshotRenderer.shared.reopenAccountWork()")
        )),
        Row(type: "EmailPreviewSnapshotCache", role: .participant(
            close: closedWithHTMLContent("try await EmailPreviewSnapshotCache.shared.closeAccountWorkAndClear()"),
            reopen: reopenedWithHTMLContent("try EmailPreviewSnapshotCache.shared.reopenAccountWork()")
        )),
        Row(type: "FullEmailWebViewManager", role: .participant(
            close: closedWithHTMLContent("await FullEmailWebViewManager.shared.clearForAccountTransition()"),
            reopen: reopenedWithHTMLContent("FullEmailWebViewManager.shared.reopenAccountWork()")
        )),

        // HTMLContentLoader's fan-out.
        Row(type: "HTMLRemoteImageAttachmentFallback", role: .participant(
            close: closedByLoader(
                "await remoteImageAttachmentFallback.closeAccountWorkAndAwait()",
                receiver: loaderRemoteImageFallback
            ),
            reopen: reopenedByLoader(
                "await remoteImageAttachmentFallback.reopenAccountWork()",
                receiver: loaderRemoteImageFallback
            )
        )),
        Row(type: "HTMLContentResultCache", role: .participant(
            close: closedByLoader("resultCache.closeAccountWorkAndClear()", receiver: loaderResultCache),
            reopen: reopenedByLoader("resultCache.reopenAccountWork()", receiver: loaderResultCache)
        )),
        Row(type: "RenderedMessageCache", role: .participant(
            close: closedByLoader("await RenderedMessageCache.shared.closeAccountWorkAndClear()"),
            reopen: reopenedByLoader("await RenderedMessageCache.shared.reopenAccountWork()")
        )),
        Row(type: "ParsedEmailProvider", role: .participant(
            close: closedByLoader("await ParsedEmailProvider.shared.closeAccountWorkAndClear()"),
            reopen: reopenedByLoader("await ParsedEmailProvider.shared.reopenAccountWork()")
        )),

        // The reader pool's process-wide registry, which only the pool closes and reopens.
        Row(type: "FullEmailReaderAccountBoundaryRegistry", role: .participant(
            close: closedWithHTMLContent("await FullEmailWebViewManager.shared.clearForAccountTransition()") + [
                Hop(
                    .body(path: readerPool, type: "FullEmailWebViewManager", signature: "func clearForAccountTransition("),
                    "await FullEmailReaderAccountBoundaryRegistry.shared.clearForAccountTransition("
                ),
            ],
            reopen: reopenedWithHTMLContent("FullEmailWebViewManager.shared.reopenAccountWork()") + [
                Hop(
                    .body(path: readerPool, type: "FullEmailWebViewManager", signature: "func reopenAccountWork("),
                    "FullEmailReaderAccountBoundaryRegistry.shared.reopenAccountWork()"
                ),
            ]
        )),

        // The snapshot renderer's scheduler, which holds the renders a close cancels and awaits.
        Row(type: "EmailPreviewSnapshotRenderScheduler", role: .participant(
            close: closedWithHTMLContent("await EmailPreviewSnapshotRenderer.shared.closeAccountWorkAndAwait()") + [
                Hop(
                    .body(
                        path: snapshotRenderer,
                        type: "EmailPreviewSnapshotRenderer",
                        signature: "func closeAccountWorkAndAwait("
                    ),
                    "await scheduler.closeAccountWorkAndAwait()",
                    receiver: rendererScheduler
                ),
            ],
            reopen: reopenedWithHTMLContent("EmailPreviewSnapshotRenderer.shared.reopenAccountWork()") + [
                Hop(
                    .body(path: snapshotRenderer, type: "EmailPreviewSnapshotRenderer", signature: "func reopenAccountWork("),
                    "scheduler.reopenAccountWork()",
                    receiver: rendererScheduler
                ),
            ]
        )),
        Row(type: "EmailPreviewSnapshotRenderScheduling", role: .notAParticipant(
            reason: "A protocol's requirement: its app conformer, EmailPreviewSnapshotRenderScheduler, has its own row.",
            declarations: 1
        )),

        // AuthSession.init's participant-cache closures, through their forwarder.
        Row(type: "ProductionParticipantCacheAccountTransition", role: .participant(
            close: participantCachesClosed,
            reopen: participantCachesReopened
        )),
        Row(type: "ContactsResolver", role: .participant(
            close: closedWithParticipantCaches("await ContactsResolver.shared.closeAccountWorkAndClear()"),
            reopen: reopenedWithParticipantCaches("await ContactsResolver.shared.reopenAccountWork()")
        )),
        Row(type: "PersonCache", role: .participant(
            close: closedWithParticipantCaches("await PersonCache.shared.closeAccountWorkAndClear()"),
            reopen: reopenedWithParticipantCaches("await PersonCache.shared.reopenAccountWork()")
        )),
        Row(type: "ProfilePhotoResolver", role: .participant(
            close: closedWithParticipantCaches("await ProfilePhotoResolver.shared.closeAccountWorkAndClear()"),
            reopen: reopenedWithParticipantCaches("await ProfilePhotoResolver.shared.reopenAccountWork()")
        )),

        // AuthSession.init's download closures.
        Row(type: "AttachmentAccountWorkRegistry", role: .participant(
            close: closedWithDownloads("await AttachmentAccountWorkRegistry.shared.cancelAndAwaitAll()"),
            reopen: reopenedWithAttachmentAdmission(
                "reopenRegistry",
                "AttachmentAccountWorkRegistry.shared.reopenAdmission()"
            )
        )),
        Row(type: "AttachmentDownloader", role: .participant(
            close: closedWithDownloads("await AttachmentDownloader.shared.cancelAndAwaitAllDownloads()"),
            reopen: reopenedWithAttachmentAdmission(
                "reopenDownloader",
                "AttachmentDownloader.shared.reopenAdmission()"
            )
        )),
        Row(type: "ProductionAttachmentCacheAccountTransition", role: .participant(
            close: closedWithDownloads("await ProductionAttachmentCacheAccountTransition.closeAdmission()"),
            reopen: reopenedWithDownloads("await ProductionAttachmentCacheAccountTransition.reopenAdmission()")
        )),
        Row(type: "AttachmentCacheActor", role: .participant(
            close: closedWithDownloads("await ProductionAttachmentCacheAccountTransition.closeAdmission()") + [
                Hop(
                    .body(
                        path: authSession,
                        type: "ProductionAttachmentCacheAccountTransition",
                        signature: "static func closeAdmission("
                    ),
                    "await AttachmentCacheActor.shared.closeAdmission()"
                ),
            ],
            reopen: reopenedWithDownloads("await ProductionAttachmentCacheAccountTransition.reopenAdmission()") + [
                Hop(
                    .body(
                        path: authSession,
                        type: "ProductionAttachmentCacheAccountTransition",
                        signature: "static func reopenAdmission("
                    ),
                    "await AttachmentCacheActor.shared.reopenAdmission()"
                ),
            ]
        )),

        // Sends: AuthSession's own registry, drained in the removal body and reopened last. Each
        // entry path closes its admission (`closeAdmission()`) before that, which this scan does
        // not check.
        Row(type: "OutboundTaskRegistry", role: .participant(
            close: [Hop(removalBody, "await outboundTaskRegistry.cancelAndAwaitAll()", receiver: outboundRegistry)],
            reopen: [
                Hop(reopenAll, "outboundTaskRegistry.reopenAdmission(after: transition)", receiver: outboundRegistry),
            ]
        )),

        Row(type: "AuthSession", role: .notAParticipant(
            reason: "The orchestrator: its reopenAccountWork(after:) is the reopen root every route here starts from.",
            declarations: 1
        )),
    ]

    // MARK: - Tests

    /// Revert-check: deleting `await ProfilePhotoResolver.shared.closeAccountWorkAndClear()` from
    /// `ProductionParticipantCacheAccountTransition.closeAccountWorkAndClear()` (AuthSession.swift)
    /// fails this test on ProfilePhotoResolver's close route, and so does wrapping that call in
    /// `#if DEBUG`; adding a type with a `func reopenAccountWork()` and no row to any app file
    /// fails it with the message saying where to wire it. So do storing `reopenParticipantCaches`
    /// as `self.clearParticipantCaches` in `AuthSession.init`, a `let resultCache` shadowing the
    /// property in `HTMLContentLoader.closeAccountWorkAndClearCaches()`, and a type named
    /// `PersonCache` nested in another type's extension with a `func reopenAccountWork()`.
    func testParticipants_scannedFromSource_eachHaveAReviewedRouteToTheirCloseAndReopen() throws {
        let files = SourceFiles(read: { try self.repositorySource($0) })
        let participants = try Self.participants(in: try repositorySwiftFilePaths(under: "esc-chatmail"), files: files)
        XCTAssertFalse(participants.isEmpty, "The scan found no participant at all")

        var failures: [String] = []
        var rows: [String: Row] = [:]
        for row in Self.table {
            if rows.updateValue(row, forKey: row.type) != nil {
                failures.append("Two rows for \(row.type)")
            }
        }
        for (name, declarations) in participants.sorted(by: { $0.key < $1.key }) {
            guard let row = rows[name] else {
                failures.append(Self.missingRowMessage(name, declarations))
                continue
            }
            let typeFiles = try Set(declarations.map(\.path)).sorted().filter {
                try files.scanned($0).declaresType(named: name)
            }
            if typeFiles.count > 1 {
                failures.append("Two types are named \(name) (\(typeFiles.joined(separator: ", "))): name them apart")
            }
            if case let .notAParticipant(_, expected) = row.role, declarations.count != expected {
                failures.append(
                    "\(name) is exempt for \(expected) declaration(s) and now has \(declarations.count): "
                        + "review the new one, and give it a route"
                )
            }
            guard case let .participant(close, reopen) = row.role else { continue }
            failures += Self.check(close, closing: true, participant: name, declarations: declarations, files: files)
            failures += Self.check(reopen, closing: false, participant: name, declarations: declarations, files: files)
        }
        for row in Self.table where participants[row.type] == nil {
            failures.append(
                "The row for \(row.type) names a type that no longer declares func reopenAccountWork "
                    + "or func reopenAdmission in esc-chatmail/: remove the row, or its type's new name"
            )
        }

        for failure in failures {
            XCTFail(failure)
        }
    }

    /// The lexer behind the scan blanks comments and strings; if it ever blanked code, a
    /// participant could hide from the test above. This compares it with a plain line search
    /// (CLAUDE.md's grep, comment lines left out).
    ///
    /// Revert-check (the scan's own lexer): leaving capital letters out of
    /// `SourceMask.isIdentifierByte` fails this test: the lexer then reads `func reopen`, and
    /// finds none of the declarations a line search finds.
    func testParticipantScan_comparedWithALineSearch_findsTheSameDeclarations() throws {
        let files = SourceFiles(read: { try self.repositorySource($0) })
        let paths = try repositorySwiftFilePaths(under: "esc-chatmail")
        let lexed = try Self.participants(in: paths, files: files).values
            .flatMap { $0 }
            .map { "\($0.path):\($0.line)" }

        var searched: [String] = []
        for path in paths {
            let text = try repositorySource(path)
            guard text.contains("reopenAccountWork") || text.contains("reopenAdmission") else { continue }
            for (index, line) in text.components(separatedBy: "\n").enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("//"), !trimmed.hasPrefix("/*"), !trimmed.hasPrefix("*") else { continue }
                // A trailing comment is not code (a `//` inside a string on such a line would cut
                // it short, which can only fail this test, never pass it).
                let code = trimmed.range(of: "//").map { String(trimmed[..<$0.lowerBound]) } ?? trimmed
                if code.range(of: #"\bfunc\s+`?(reopenAccountWork|reopenAdmission)"#, options: .regularExpression) != nil {
                    searched.append("\(path):\(index + 1)")
                }
            }
        }

        XCTAssertFalse(searched.isEmpty, "The line search found no declaration at all")
        XCTAssertEqual(lexed.sorted(), searched.sorted(), "The lexed scan and a line search disagree")
    }

    /// Revert-check (the scan's own lexer): treating `"` as code in `SourceMask.code` (no string
    /// mode) fails this test.
    func testSourceMask_sampleOfCommentsStringsAndRegex_blanksTheirTextAndKeepsCodeAndOffsets() throws {
        let source = #"""
        let a = "x { y" // close() {
        /* outer /* inner */ still } */ let b = #"raw " { "#
        let c = "\(f("}")) {" + d.close()
        let e = """
            { multi " line
            """
        let g = "\"" + h.reopen()
        let r = #/a"{b/# ; i.close()
        """#
        let file = try ScannedFile(path: "sample.swift", text: source)
        let masked = String(decoding: file.code, as: UTF8.self)

        XCTAssertEqual(file.code.count, source.utf8.count)
        XCTAssertEqual(
            file.code.indices.filter { file.code[$0] == UInt8(ascii: "\n") },
            Array(source.utf8).indices.filter { Array(source.utf8)[$0] == UInt8(ascii: "\n") },
            "Newlines stay where they were, so line numbers are the file's"
        )
        XCTAssertFalse(masked.contains("{") || masked.contains("}"), "Every brace here is in a string or a comment: \(masked)")
        for word in ["outer", "inner", "still", "raw", "multi", "line", "close() {", "f("] {
            XCTAssertFalse(masked.contains(word), "\(word) is comment or string text: \(masked)")
        }
        for code in ["let a = ", "let b = ", "let c = ", "d.close()", "let e = ", "let g = ", "h.reopen()", "i.close()"] {
            XCTAssertTrue(masked.contains(code), "\(code) is code: \(masked)")
        }
    }

    // MARK: - Checking a route

    private static func missingRowMessage(_ name: String, _ declarations: [Declaration]) -> String {
        let sites = declarations.map { "`func \($0.name)` (\($0.path):\($0.line))" }.joined(separator: ", ")
        var closures: [String] = []
        for row in table {
            guard case let .participant(close, reopen) = row.role else { continue }
            for hop in close + reopen {
                if case let .parameterDefault(_, "AuthSession", "init(", label) = hop.scope, !closures.contains(label) {
                    closures.append(label)
                }
            }
        }
        return "\(name) declares \(sites) and has no row in AccountBoundaryParticipantInventoryTests.table. "
            + "Close and reopen it from AuthSession: in one of AuthSession.init's closures "
            + "(the routes here use \(closures.joined(separator: ", "))), "
            + "in AuthSession.reopenAccountWork(after:), or in HTMLContentLoader's fan-out "
            + "(closeAccountWorkAndClearCaches() and reopenAccountWork()); then add its row naming each step "
            + "(docs/contracts/account-boundary.md). Unwired, it never closes and the next account reads this one's data. "
            + "A type that declares the name but holds no account work takes a .notAParticipant row saying why."
    }

    /// The failures of one route, `closing` or reopening `participant`; none when it holds.
    private static func check(
        _ route: [Hop],
        closing: Bool,
        participant: String,
        declarations: [Declaration],
        files: SourceFiles
    ) -> [String] {
        let direction = closing ? "close" : "reopen"
        let label = "\(participant)'s \(direction) route"
        guard let first = route.first else { return ["\(label) has no step"] }
        let roots = closing ? closeRoots : reopenRoots
        guard roots.contains(first.scope) else {
            return ["\(label) starts in \(first.scope), which is not one of its roots: \(roots.map(\.description))"]
        }
        for (index, hop) in route.enumerated() {
            let step = "\(label), step \(index + 1) (`\(hop.call)` in \(hop.scope))"
            let located: LocatedScope
            do {
                located = try files.locate(hop.scope)
            } catch {
                return ["\(step): \(error)"]
            }
            let occurrences = located.file.occurrences(of: hop.call, in: located.range)
            guard let firstOccurrence = occurrences.first else {
                return ["\(step): the call is not in that code, comments and strings aside"]
            }
            // A call under `#if DEBUG` or `#if os(iOS)` is missing from every build without that
            // condition, which then never closes or reopens the participant.
            guard occurrences.contains(where: { located.file.compilationCondition(at: $0) == nil }) else {
                let condition = located.file.compilationCondition(at: firstOccurrence) ?? ""
                return ["\(step): the call is compiled only under \(condition), so a build without it never makes it"]
            }
            let next = index + 1 < route.count ? route[index + 1].scope : nil
            if let failure = linkFailure(hop, located: located, next: next, participant: participant, files: files) {
                return ["\(step): \(failure)"]
            }
        }
        // The last call must be the participant's own close or reopen.
        guard let last = route.last, let method = invocation(in: last.call)?.method else {
            return ["\(label): cannot read its last call"]
        }
        if closing {
            // The names today's participants close by; a new one is added here on review.
            let closes = ["close", "cancelAndAwait", "clearForAccountTransition"]
            guard closes.contains(where: { method.hasPrefix($0) }) else {
                return ["\(label) ends in \(method), which is none of the closes \(closes)"]
            }
        } else {
            guard declarations.contains(where: { $0.name == method }) else {
                return ["\(label) ends in \(method), not one of the reopens \(participant) declares"]
            }
        }
        do {
            guard try files.declares(participant, method: method, declarations: declarations) else {
                return ["\(label) ends in \(method), which \(participant) does not declare"]
            }
        } catch {
            return ["\(label): \(error)"]
        }
        return []
    }

    /// Why `hop`'s call does not invoke `next` (or, last, the participant); nil when it does.
    private static func linkFailure(
        _ hop: Hop,
        located: LocatedScope,
        next: Scope?,
        participant: String,
        files: SourceFiles
    ) -> String? {
        guard let invocation = invocation(in: hop.call) else { return "cannot read the call" }
        if case let .parameterDefault(_, type, signature, label)? = next {
            guard invocation.receiver == nil || invocation.receiver == "self" else {
                return "calls \(invocation.method) on \(invocation.receiver ?? ""), not the closure `\(label)`"
            }
            guard invocation.method == label, type == hop.scope.type, next?.path == hop.scope.path else {
                return "does not call the closure `\(label)` of \(type)"
            }
            // Only `AuthSession.init`'s closures are stored; any other function's closure
            // parameter is seen only in that function's own body.
            guard signature == "init(" else {
                if hop.scope != .body(path: hop.scope.path, type: type, signature: signature) {
                    return "`\(label)` is a parameter of `\(signature)…`, called from outside its body"
                }
                return nil
            }
            // A stored closure is the default only where `init` stores the parameter under its
            // own name and production's instance takes the defaults.
            do {
                let initializer = try files.locate(.body(path: hop.scope.path, type: type, signature: signature))
                guard initializer.file.contains("self.\(label) = \(label)\n", in: initializer.range) else {
                    return "`init` does not store its parameter `\(label)` as `self.\(label)`"
                }
            } catch {
                return "\(error)"
            }
            return sharedInstanceFailure(of: type, located: located)
        }
        let target = next?.type ?? participant
        if let next {
            guard invocation.method == functionName(next.signature) else {
                return "calls \(invocation.method), not `\(next.signature)…`"
            }
        }
        switch receiverType(invocation.receiver, hop: hop, located: located, target: target) {
        case let .success(type) where type == target:
            return nil
        case let .success(type):
            return "reaches \(type), not \(target)"
        case let .failure(failure):
            return failure.message
        }
    }

    private struct LinkFailure: Error {
        let message: String
    }

    /// The type a call's receiver is: `X` or `X.shared` is X; `self` is the scope's own type; a
    /// property is the type its declarations (`hop.receiver`, read in the scope's type) name.
    private static func receiverType(
        _ receiver: String?,
        hop: Hop,
        located: LocatedScope,
        target: String
    ) -> Result<String, LinkFailure> {
        guard var receiver, receiver != "self" else { return .success(hop.scope.type) }
        if receiver.hasPrefix("self.") {
            receiver.removeFirst("self.".count)
        }
        if receiver.hasSuffix(".shared") {
            receiver.removeLast(".shared".count)
        }
        if receiver.first?.isUppercase == true {
            return .success(receiver)
        }
        guard !hop.receiver.isEmpty else {
            return .failure(LinkFailure(message: "its receiver `\(receiver)` is a property: name its declarations"))
        }
        guard !located.file.bindsLocal(receiver, in: located.range) else {
            return .failure(LinkFailure(message: "a local `\(receiver)` in that code shadows the property"))
        }
        if let failure = sharedInstanceFailure(of: hop.scope.type, located: located) {
            return .failure(LinkFailure(message: failure))
        }
        for declaration in hop.receiver {
            guard located.file.contains(declaration, in: located.typeRange) else {
                return .failure(LinkFailure(message: "`\(declaration)` is not in \(hop.scope.type)"))
            }
            guard containsWord(receiver, in: declaration) else {
                return .failure(LinkFailure(message: "`\(declaration)` does not declare `\(receiver)`"))
            }
        }
        guard hop.receiver.contains(where: { containsWord(target, in: $0) }) else {
            return .failure(LinkFailure(message: "no declaration of `\(receiver)` names \(target)"))
        }
        return .success(target)
    }

    /// Why production's instance of `type`, `shared`, might not hold the defaults the route
    /// reads; nil when it is built with none of its arguments.
    private static func sharedInstanceFailure(of type: String, located: LocatedScope) -> String? {
        located.file.contains("static let shared = \(type)()\n", in: located.typeRange)
            ? nil
            : "\(type).shared is not built with its defaults (`static let shared = \(type)()`), which the route reads"
    }

    /// The method a call invokes and what it invokes it on: `await A.shared.f(x)` is
    /// (`A.shared`, `f`), `await g()` is (nil, `g`).
    private static func invocation(in call: String) -> (receiver: String?, method: String)? {
        guard let paren = call.firstIndex(of: "("),
              let callee = call[..<paren].split(separator: " ").last.map(String.init),
              !callee.isEmpty else {
            return nil
        }
        guard let dot = callee.lastIndex(of: ".") else { return (nil, callee) }
        return (String(callee[..<dot]), String(callee[callee.index(after: dot)...]))
    }

    /// `func f(` and `static func f<T>(` are `f`; `init(` is `init`.
    private static func functionName(_ signature: String) -> String {
        let words = signature.split(separator: " ")
        let declared = words.firstIndex(of: "func").map { words.index(after: $0) } ?? words.startIndex
        guard declared < words.endIndex else { return signature }
        return String(words[declared].prefix { $0.isLetter || $0.isNumber || $0 == "_" })
    }

    private static func containsWord(_ word: String, in text: String) -> Bool {
        var searchStart = text.startIndex
        while let found = text.range(of: word, range: searchStart..<text.endIndex) {
            let before = found.lowerBound == text.startIndex ? nil : text[text.index(before: found.lowerBound)]
            let after = found.upperBound == text.endIndex ? nil : text[found.upperBound]
            if !(before.map(isIdentifierCharacter) ?? false), !(after.map(isIdentifierCharacter) ?? false) {
                return true
            }
            searchStart = found.upperBound
        }
        return false
    }

    private static func isIdentifierCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_"
    }

    // MARK: - The scan

    private struct Declaration {
        let name: String
        let path: String
        let line: Int
    }

    /// Every type under `paths` declaring `func reopenAccountWork…` or `func reopenAdmission…`,
    /// with its declarations. Code at file scope is named `<file scope>`.
    private static func participants(in paths: [String], files: SourceFiles) throws -> [String: [Declaration]] {
        var found: [String: [Declaration]] = [:]
        for path in paths {
            let text = try files.text(path)
            guard text.contains("reopenAccountWork") || text.contains("reopenAdmission") else { continue }
            let file = try files.scanned(path)
            for (offset, name) in file.functionDeclarations()
            where name.hasPrefix("reopenAccountWork") || name.hasPrefix("reopenAdmission") {
                let type = file.qualifiedTypeName(containing: offset) ?? "<file scope>"
                found[type, default: []].append(Declaration(name: name, path: path, line: file.line(of: offset)))
            }
        }
        return found
    }

    private struct LocatedScope {
        let file: ScannedFile
        /// The body's or the closure's inside.
        let range: Range<Int>
        /// The inside of the type the scope is in.
        let typeRange: Range<Int>
    }

    private struct ScopeError: Error, CustomStringConvertible {
        let description: String
    }

    /// The app's files, read once each, scanned on demand.
    private final class SourceFiles {
        private let read: (String) throws -> String
        private var texts: [String: String] = [:]
        private var scannedFiles: [String: ScannedFile] = [:]

        init(read: @escaping (String) throws -> String) {
            self.read = read
        }

        func text(_ path: String) throws -> String {
            if let text = texts[path] { return text }
            let text = try read(path)
            texts[path] = text
            return text
        }

        func scanned(_ path: String) throws -> ScannedFile {
            if let file = scannedFiles[path] { return file }
            let file = try ScannedFile(path: path, text: try text(path))
            scannedFiles[path] = file
            return file
        }

        func locate(_ scope: Scope) throws -> LocatedScope {
            let file = try scanned(scope.path)
            let starts = file.lineStarts(beginning: scope.signature).filter {
                file.qualifiedTypeName(containing: $0) == scope.type
            }
            guard starts.count == 1, let start = starts.first, let type = file.innermostType(containing: start) else {
                throw ScopeError(description: "\(starts.count) declarations of `\(scope.signature)…` directly in \(scope.type), not one")
            }
            let typeRange = (type.open + 1)..<type.close
            switch scope {
            case .body:
                guard let body = file.functionBody(declaredAt: start) else {
                    throw ScopeError(description: "`\(scope.signature)…` has no body")
                }
                return LocatedScope(file: file, range: body, typeRange: typeRange)
            case let .parameterDefault(_, _, _, label):
                guard let closure = file.parameterDefaultClosure(declaredAt: start, label: label) else {
                    throw ScopeError(description: "`\(scope.signature)…` has no parameter `\(label):` whose default is a closure")
                }
                return LocatedScope(file: file, range: closure, typeRange: typeRange)
            }
        }

        /// Whether `type` declares `func method`, in the files of its declarations or of an
        /// `extension` of it.
        func declares(_ type: String, method: String, declarations: [Declaration]) throws -> Bool {
            let declaringPaths = declarations.map(\.path)
            if try declaringPaths.contains(where: { try declares(type, method: method, in: $0) }) {
                return true
            }
            // Only then the files with an extension of it, each app file's text searched once.
            for path in texts.keys.sorted()
            where !declaringPaths.contains(path) && texts[path]?.contains("extension \(type)") == true {
                if try declares(type, method: method, in: path) {
                    return true
                }
            }
            return false
        }

        private func declares(_ type: String, method: String, in path: String) throws -> Bool {
            let file = try scanned(path)
            return file.functionDeclarations().contains {
                $0.name == method && file.qualifiedTypeName(containing: $0.offset) == type
            }
        }
    }

    // MARK: - Reading Swift

    private struct DeclaredType {
        /// As written after its keyword: `Inner`, or an extension's `Outer.Inner`.
        let name: String
        let isExtension: Bool
        /// The offsets of its body's braces.
        let open: Int
        let close: Int
    }

    private struct Token {
        let text: String
        let offset: Int
        let isIdentifier: Bool
    }

    /// A Swift file as code: comments and string text blanked (`SourceMask`), its brackets
    /// matched, its types and extensions found.
    private struct ScannedFile {
        let path: String
        let code: [UInt8]
        private let closers: [Int: Int]
        private let tokens: [Token]
        private let types: [DeclaredType]
        private let lineStartOffsets: [Int]
        /// Every `#if` … `#endif` block: its `#if` line, and the offsets it spans.
        private let conditionalBlocks: [(condition: String, range: Range<Int>)]

        init(path: String, text: String) throws {
            let code = SourceMask.mask(Array(text.utf8))
            let closers = try Self.matchedBrackets(code, path: path)
            let tokens = Self.tokens(code)
            self.path = path
            self.code = code
            self.closers = closers
            self.tokens = tokens
            let lineStartOffsets = [0] + code.indices.filter { code[$0] == SourceMask.newline }.map { $0 + 1 }
            self.lineStartOffsets = lineStartOffsets
            types = Self.declaredTypes(tokens, closers: closers)
            conditionalBlocks = Self.conditionalBlocks(code, lineStartOffsets: lineStartOffsets)
        }

        func line(of offset: Int) -> Int {
            var low = 0
            var high = lineStartOffsets.count - 1
            while low < high {
                let middle = (low + high + 1) / 2
                if lineStartOffsets[middle] <= offset { low = middle } else { high = middle - 1 }
            }
            return low + 1
        }

        func innermostType(containing offset: Int) -> DeclaredType? {
            types.filter { $0.open < offset && offset < $0.close }.max { $0.open < $1.open }
        }

        /// The full name of the innermost type holding `offset`: `Outer.Inner` for a type nested
        /// in `Outer` or in an extension of it.
        func qualifiedTypeName(containing offset: Int) -> String? {
            innermostType(containing: offset).map(qualifiedName(of:))
        }

        /// Whether this file declares (not extends) the type named `qualifiedName`.
        func declaresType(named qualifiedName: String) -> Bool {
            types.contains { !$0.isExtension && self.qualifiedName(of: $0) == qualifiedName }
        }

        private func qualifiedName(of type: DeclaredType) -> String {
            let enclosing = types
                .filter { $0.open < type.open && type.close < $0.close }
                .sorted { $0.open < $1.open }
                .map(\.name)
            return (enclosing + [type.name]).joined(separator: ".")
        }

        /// Whether `range` binds a local constant or variable named `name`.
        func bindsLocal(_ name: String, in range: Range<Int>) -> Bool {
            ["let ", "var "].contains { keyword in
                occurrences(of: keyword + name, in: range).contains { offset in
                    let after = offset + keyword.utf8.count + name.utf8.count
                    return after >= code.count || !SourceMask.isIdentifierByte(code[after])
                }
            }
        }

        /// `func name` declarations, by the offset of `func`.
        func functionDeclarations() -> [(offset: Int, name: String)] {
            tokens.indices.dropLast().compactMap { index in
                let next = tokens[index + 1]
                guard tokens[index].text == "func", next.isIdentifier else { return nil }
                return (offset: tokens[index].offset, name: next.text)
            }
        }

        /// The offsets at which a line's code, after its indentation, begins with `prefix`.
        func lineStarts(beginning prefix: String) -> [Int] {
            let prefixBytes = Array(prefix.utf8)
            return lineStartOffsets.compactMap { start in
                var offset = start
                while offset < code.count, code[offset] == SourceMask.space || code[offset] == UInt8(ascii: "\t") {
                    offset += 1
                }
                return hasBytes(prefixBytes, at: offset) ? offset : nil
            }
        }

        /// The offsets in `range` at which `text` stands as code of its own: not the tail of a
        /// longer name or of a member access (`myresultCache.…`, `other.resultCache.…`).
        func occurrences(of text: String, in range: Range<Int>) -> [Int] {
            let needle = Array(text.utf8)
            guard !needle.isEmpty, range.count >= needle.count else { return [] }
            return (range.lowerBound...(range.upperBound - needle.count)).filter { offset in
                guard hasBytes(needle, at: offset) else { return false }
                guard offset > 0 else { return true }
                let before = code[offset - 1]
                return !SourceMask.isIdentifierByte(before) && before != UInt8(ascii: ".")
            }
        }

        func contains(_ text: String, in range: Range<Int>) -> Bool {
            !occurrences(of: text, in: range).isEmpty
        }

        /// The `#if` line of the innermost conditional-compilation block holding `offset`, nil
        /// where the code is compiled into every build.
        func compilationCondition(at offset: Int) -> String? {
            conditionalBlocks
                .filter { $0.range.contains(offset) }
                .max { $0.range.lowerBound < $1.range.lowerBound }?
                .condition
        }

        /// The inside of the body of the function declared at `offset`: the braces after its
        /// parameter list, with nothing that starts another declaration between.
        func functionBody(declaredAt offset: Int) -> Range<Int>? {
            guard let parameters = firstIndex(of: UInt8(ascii: "("), from: offset),
                  let parametersEnd = closers[parameters] else {
                return nil
            }
            var index = parametersEnd + 1
            while index < code.count, code[index] != UInt8(ascii: "{") {
                if code[index] == UInt8(ascii: "}") || code[index] == UInt8(ascii: "=") { return nil }
                index += 1
            }
            guard index < code.count, let close = closers[index] else { return nil }
            let between = String(decoding: code[(parametersEnd + 1)..<index], as: UTF8.self)
            let words = between.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "_") })
            guard !words.contains(where: { ["func", "var", "let", "init", "case", "subscript"].contains($0) }) else {
                return nil
            }
            return (index + 1)..<close
        }

        /// The inside of the closure that is the default of the parameter `label` of the
        /// function declared at `offset`.
        func parameterDefaultClosure(declaredAt offset: Int, label: String) -> Range<Int>? {
            guard let parameters = firstIndex(of: UInt8(ascii: "("), from: offset),
                  let parametersEnd = closers[parameters] else {
                return nil
            }
            for parameter in topLevelPieces(of: (parameters + 1)..<parametersEnd, separatedBy: UInt8(ascii: ",")) {
                guard firstIdentifier(in: parameter) == label else { continue }
                let assignment = topLevelPieces(of: parameter, separatedBy: UInt8(ascii: "="))
                guard assignment.count == 2, var index = assignment.last?.lowerBound else { return nil }
                while index < parameter.upperBound, SourceMask.isWhitespace(code[index]) {
                    index += 1
                }
                guard index < parameter.upperBound, code[index] == UInt8(ascii: "{"), let close = closers[index] else {
                    return nil
                }
                return (index + 1)..<close
            }
            return nil
        }

        private func topLevelPieces(of range: Range<Int>, separatedBy separator: UInt8) -> [Range<Int>] {
            var pieces: [Range<Int>] = []
            var pieceStart = range.lowerBound
            var index = range.lowerBound
            while index < range.upperBound {
                if let close = closers[index] {
                    index = close + 1
                    continue
                }
                if code[index] == separator {
                    pieces.append(pieceStart..<index)
                    pieceStart = index + 1
                }
                index += 1
            }
            pieces.append(pieceStart..<range.upperBound)
            return pieces
        }

        private func firstIdentifier(in range: Range<Int>) -> String? {
            // The tokens are in offset order: find the first at the range's start by halving.
            var low = 0
            var high = tokens.count
            while low < high {
                let middle = (low + high) / 2
                if tokens[middle].offset < range.lowerBound { low = middle + 1 } else { high = middle }
            }
            return tokens[low...].prefix { $0.offset < range.upperBound }.first { $0.isIdentifier }?.text
        }

        private func firstIndex(of byte: UInt8, from offset: Int) -> Int? {
            code[offset...].firstIndex(of: byte)
        }

        private func hasBytes(_ bytes: [UInt8], at offset: Int) -> Bool {
            guard offset + bytes.count <= code.count else { return false }
            for (index, byte) in bytes.enumerated() where code[offset + index] != byte {
                return false
            }
            return true
        }

        private static func conditionalBlocks(
            _ code: [UInt8],
            lineStartOffsets: [Int]
        ) -> [(condition: String, range: Range<Int>)] {
            // Each arm of an `#if` is a block of its own, named by its line (and an `#else` or
            // `#elseif` arm also by its `#if`'s).
            var open: [(ifLine: String, condition: String, start: Int)] = []
            var blocks: [(condition: String, range: Range<Int>)] = []
            for (index, start) in lineStartOffsets.enumerated() {
                let end = index + 1 < lineStartOffsets.count ? lineStartOffsets[index + 1] : code.count
                let line = String(decoding: code[start..<end], as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if line.hasPrefix("#if") {
                    open.append((line, "`\(line)`", start))
                } else if line.hasPrefix("#else") || line.hasPrefix("#elseif"), let arm = open.popLast() {
                    blocks.append((arm.condition, arm.start..<start))
                    open.append((arm.ifLine, "`\(line)` of `\(arm.ifLine)`", start))
                } else if line.hasPrefix("#endif"), let arm = open.popLast() {
                    blocks.append((arm.condition, arm.start..<end))
                }
            }
            return blocks
        }

        private static func matchedBrackets(_ code: [UInt8], path: String) throws -> [Int: Int] {
            let pairs: [UInt8: UInt8] = [
                UInt8(ascii: ")"): UInt8(ascii: "("),
                UInt8(ascii: "]"): UInt8(ascii: "["),
                UInt8(ascii: "}"): UInt8(ascii: "{"),
            ]
            var open: [(byte: UInt8, offset: Int)] = []
            var closers: [Int: Int] = [:]
            for (offset, byte) in code.enumerated() {
                if pairs.values.contains(byte) {
                    open.append((byte, offset))
                } else if let opener = pairs[byte] {
                    guard let last = open.popLast(), last.byte == opener else {
                        throw ScopeError(description: "\(path): unbalanced brackets at offset \(offset)")
                    }
                    closers[last.offset] = offset
                }
            }
            guard open.isEmpty else {
                throw ScopeError(description: "\(path): \(open.count) brackets never closed")
            }
            return closers
        }

        private static func tokens(_ code: [UInt8]) -> [Token] {
            var tokens: [Token] = []
            var index = 0
            while index < code.count {
                let byte = code[index]
                if SourceMask.isWhitespace(byte) {
                    index += 1
                } else if byte == UInt8(ascii: "`"),
                          let end = code[(index + 1)...].firstIndex(of: UInt8(ascii: "`")) {
                    // A backticked name (``func `reopenAccountWork`()``) is the name inside.
                    let text = String(decoding: code[(index + 1)..<end], as: UTF8.self)
                    tokens.append(Token(text: text, offset: index, isIdentifier: !text.isEmpty))
                    index = end + 1
                } else if SourceMask.isIdentifierByte(byte) {
                    let start = index
                    while index < code.count, SourceMask.isIdentifierByte(code[index]) {
                        index += 1
                    }
                    let text = String(decoding: code[start..<index], as: UTF8.self)
                    tokens.append(Token(text: text, offset: start, isIdentifier: !text.first!.isNumber))
                } else {
                    tokens.append(Token(text: String(UnicodeScalar(byte)), offset: index, isIdentifier: false))
                    index += 1
                }
            }
            return tokens
        }

        private static let typeKeywords: Set<String> = ["class", "actor", "struct", "enum", "protocol", "extension"]
        /// Words after `class` that make it a member's modifier, not a type's keyword.
        private static let notTypeNames: Set<String> = [
            "func", "var", "let", "subscript", "init", "deinit", "override", "final", "private",
            "fileprivate", "internal", "public", "open", "static", "case", "where", "in",
        ]

        private static func declaredTypes(_ tokens: [Token], closers: [Int: Int]) -> [DeclaredType] {
            var types: [DeclaredType] = []
            for index in tokens.indices.dropLast() {
                guard typeKeywords.contains(tokens[index].text),
                      index == 0 || tokens[index - 1].text != ".",
                      tokens[index + 1].isIdentifier,
                      !notTypeNames.contains(tokens[index + 1].text) else {
                    continue
                }
                var name = tokens[index + 1].text
                var cursor = index + 2
                while cursor + 1 < tokens.count, tokens[cursor].text == ".", tokens[cursor + 1].isIdentifier {
                    name += "." + tokens[cursor + 1].text
                    cursor += 2
                }
                while cursor < tokens.count, !["{", "}", ";"].contains(tokens[cursor].text),
                      !notTypeNames.contains(tokens[cursor].text) || tokens[cursor].text == "where" {
                    if let close = closers[tokens[cursor].offset], tokens[cursor].text != "{" {
                        cursor = tokens.firstIndex { $0.offset > close } ?? tokens.count
                        continue
                    }
                    cursor += 1
                }
                guard cursor < tokens.count, tokens[cursor].text == "{",
                      let close = closers[tokens[cursor].offset] else {
                    continue
                }
                types.append(DeclaredType(
                    name: name,
                    isExtension: tokens[index].text == "extension",
                    open: tokens[cursor].offset,
                    close: close
                ))
            }
            return types
        }
    }

    /// Blanks a Swift file's comments and the text of its string literals (delimiters kept,
    /// interpolations blanked with their string) to spaces, keeping every newline, so that
    /// what is left is code at the file's own offsets.
    private struct SourceMask {
        static let newline = UInt8(ascii: "\n")
        static let space = UInt8(ascii: " ")
        private static let slash = UInt8(ascii: "/")
        private static let star = UInt8(ascii: "*")
        private static let quote = UInt8(ascii: "\"")
        private static let hash = UInt8(ascii: "#")
        private static let backslash = UInt8(ascii: "\\")
        private static let openParenthesis = UInt8(ascii: "(")
        private static let closeParenthesis = UInt8(ascii: ")")

        private let bytes: [UInt8]
        private var output: [UInt8]
        private var index = 0

        static func mask(_ bytes: [UInt8]) -> [UInt8] {
            var mask = SourceMask(bytes: bytes, output: bytes)
            mask.code(endingAtParenthesis: false, blanking: false)
            return mask.output
        }

        static func isWhitespace(_ byte: UInt8) -> Bool {
            byte == space || byte == newline || byte == UInt8(ascii: "\t") || byte == UInt8(ascii: "\r")
        }

        static func isIdentifierByte(_ byte: UInt8) -> Bool {
            (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
                || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
                || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
                || byte == UInt8(ascii: "_") || byte == UInt8(ascii: "$") || byte >= 0x80
        }

        private init(bytes: [UInt8], output: [UInt8]) {
            self.bytes = bytes
            self.output = output
        }

        private func byte(at offset: Int) -> UInt8? {
            offset < bytes.count ? bytes[offset] : nil
        }

        private mutating func blank(_ offset: Int) {
            if offset < bytes.count, bytes[offset] != Self.newline {
                output[offset] = Self.space
            }
        }

        /// Code to the end of the file or, inside an interpolation, to the `)` that ends it,
        /// which is left for the caller. `blanking` blanks it too, as part of its string.
        private mutating func code(endingAtParenthesis: Bool, blanking: Bool) {
            var depth = 0
            while index < bytes.count {
                let current = bytes[index]
                if current == Self.slash, byte(at: index + 1) == Self.slash {
                    while index < bytes.count, bytes[index] != Self.newline {
                        blank(index)
                        index += 1
                    }
                    continue
                }
                if current == Self.slash, byte(at: index + 1) == Self.star {
                    blockComment()
                    continue
                }
                if current == Self.quote || current == Self.hash {
                    var hashes = 0
                    while byte(at: index + hashes) == Self.hash {
                        hashes += 1
                    }
                    if byte(at: index + hashes) == Self.quote {
                        string(hashes: hashes, blankingDelimiters: blanking)
                        continue
                    }
                    if hashes > 0, byte(at: index + hashes) == Self.slash {
                        regexLiteral(hashes: hashes, blankingDelimiters: blanking)
                        continue
                    }
                }
                if endingAtParenthesis {
                    if current == Self.openParenthesis {
                        depth += 1
                    } else if current == Self.closeParenthesis {
                        if depth == 0 { return }
                        depth -= 1
                    }
                }
                if blanking { blank(index) }
                index += 1
            }
        }

        /// A block comment, nested ones included.
        private mutating func blockComment() {
            var depth = 0
            while index < bytes.count {
                if bytes[index] == Self.slash, byte(at: index + 1) == Self.star {
                    depth += 1
                    blank(index)
                    blank(index + 1)
                    index += 2
                } else if bytes[index] == Self.star, byte(at: index + 1) == Self.slash {
                    depth -= 1
                    blank(index)
                    blank(index + 1)
                    index += 2
                    if depth == 0 { return }
                } else {
                    blank(index)
                    index += 1
                }
            }
        }

        /// A string literal at `index`: `hashes` `#`s, then `"` or `"""`.
        private mutating func string(hashes: Int, blankingDelimiters: Bool) {
            let isMultiline = byte(at: index + hashes + 1) == Self.quote && byte(at: index + hashes + 2) == Self.quote
            let quotes = isMultiline ? 3 : 1
            for offset in index..<(index + hashes + quotes) where blankingDelimiters {
                blank(offset)
            }
            index += hashes + quotes
            while index < bytes.count {
                if isDelimiter(quotes: quotes, hashes: hashes, at: index) {
                    for offset in index..<(index + quotes + hashes) where blankingDelimiters {
                        blank(offset)
                    }
                    index += quotes + hashes
                    return
                }
                if bytes[index] == Self.backslash, (0..<hashes).allSatisfy({ byte(at: index + 1 + $0) == Self.hash }) {
                    let escaped = index + 1 + hashes
                    for offset in index...escaped {
                        blank(offset)
                    }
                    index = escaped + 1
                    if byte(at: escaped) == Self.openParenthesis {
                        code(endingAtParenthesis: true, blanking: true)
                        blank(index)
                        index += 1
                    }
                    continue
                }
                blank(index)
                index += 1
            }
        }

        /// An extended regex literal at `index`: `hashes` `#`s and `/`, to `/` and as many `#`s.
        private mutating func regexLiteral(hashes: Int, blankingDelimiters: Bool) {
            let delimiterLength = hashes + 1
            for offset in index..<(index + delimiterLength) where blankingDelimiters {
                blank(offset)
            }
            index += delimiterLength
            while index < bytes.count {
                if bytes[index] == Self.slash, (0..<hashes).allSatisfy({ byte(at: index + 1 + $0) == Self.hash }) {
                    for offset in index..<(index + delimiterLength) where blankingDelimiters {
                        blank(offset)
                    }
                    index += delimiterLength
                    return
                }
                blank(index)
                index += 1
            }
        }

        private func isDelimiter(quotes: Int, hashes: Int, at offset: Int) -> Bool {
            (0..<quotes).allSatisfy { byte(at: offset + $0) == Self.quote }
                && (0..<hashes).allSatisfy { byte(at: offset + quotes + $0) == Self.hash }
        }
    }
}
