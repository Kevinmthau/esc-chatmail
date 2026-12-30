import XCTest
@testable import esc_chatmail

/// Source pins for how the sender reaches a signature decision in the app.
///
/// The compiler makes every app site pass a sender, because no function on the way takes a
/// default. It cannot say the argument is the right one: a site that holds a message's sender
/// and passes `.unknown` compiles, and decides by shape alone while its siblings decide with
/// the sender. So the sites that pass `.unknown`, and the sites that build a sender, are
/// counted here file by file, each with the reason it was let through.
///
/// HONEST SCOPE: these read source text. They cannot tell a sender built from the wrong fields
/// on a line that already builds one, and a pin on a function's name is void for a function
/// added under another name; the sites' behaviour is for tests that run them.
final class SignatureSenderThreadingSourceTests: XCTestCase {
    private static let senderType = "SignatureSender"
    private static let senderFile = "esc-chatmail/Services/TextProcessing/SignatureSender.swift"

    /// The app's source lines that are code, with the file each is in. A line that is only a
    /// comment says nothing about what the app passes.
    private func appCodeLines() throws -> [(path: String, line: String)] {
        try repositorySwiftFilePaths(under: "esc-chatmail").flatMap { path in
            try repositorySource(path)
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.hasPrefix("//") }
                .map { (path: path, line: $0) }
        }
    }

    private func matches(_ pattern: String, in line: String) -> Bool {
        line.range(of: pattern, options: .regularExpression) != nil
    }

    // MARK: - No default, no optional

    /// A default on a sender parameter or field is the hazard the required argument exists
    /// to remove: the site that forgets it still compiles. An optional is the same default
    /// spelled `nil`.
    /// Revert-check: add `sender: SignatureSender = .unknown` to any app function, or make a
    /// stored `sender` optional.
    func testAppSources_declareNoSenderWithADefaultOrAsAnOptional() throws {
        let type = Self.senderType
        let forbidden = [
            #":\s*"# + type + #"\s*="#,
            type + #"\s*[?!]"#,
            #"Optional<\s*"# + type,
        ]
        let offenders = try appCodeLines().filter { entry in
            forbidden.contains { matches($0, in: entry.line) }
        }
        XCTAssertEqual(offenders.map { "\($0.path)|\($0.line)" }, [])
    }

    // MARK: - Every function on the way takes the sender

    /// The functions between a derivation's entry point and a signature decision, by file.
    /// Each declaration of each name must take `sender: SignatureSender`, so there is no
    /// overload that leaves it out, and each name must still be declared where it is listed,
    /// so a rename does not empty the pin.
    private static let senderTakingFunctions: [String: [String]] = [
        "esc-chatmail/Services/EmailDOM/EmailDOMQuoteRemover.swift": ["removeQuotes"],
        "esc-chatmail/Services/EmailDOM/EmailDOMQuoteRemover+Signatures.swift": ["truncateTrailingContactSignature"],
        "esc-chatmail/Services/TextProcessing/HTMLQuoteRemover.swift": ["removeQuotes"],
        "esc-chatmail/Services/TextProcessing/HTMLCleanupFallback.swift": ["cleanedHTML"],
        "esc-chatmail/Services/TextProcessing/PlainTextQuoteRemover.swift": ["removeQuotes", "extractQuotes", "removeSignature"],
        "esc-chatmail/Services/TextProcessing/PlainTextSignatureRemover.swift": ["removeSignature", "removeTrailingContactSignature"],
        "esc-chatmail/Services/TextProcessing/TextSnippetCreator.swift": ["createSnippet"],
        "esc-chatmail/Services/TextProcessing/EmailTextProcessor.swift": ["createCleanSnippet"],
        "esc-chatmail/Services/TextProcessing/ChatBubbleTextProcessor.swift": [
            "htmlCompatibilityFallback", "plainTextOnlyFallback", "legacyAutoDetectedFallback", "processHTML", "processPlainText",
        ],
        "esc-chatmail/Services/TextProcessing/ChatBubbleTextProcessor+HTMLTextExtraction.swift": [
            "extractPlainTextFromHTML", "cleanedHTMLForProcessing",
        ],
        "esc-chatmail/Services/TextProcessing/RichContentClassifier.swift": ["hasGenuineRichContentAfterCleanup"],
        "esc-chatmail/Services/Sync/MessageProcessor.swift": [
            "deriveHTMLCleanedSnippet", "deriveHTMLChatPreview", "deriveHTMLChatPreviewAndVerdict", "derivePlainText",
            "createChatPreviewText", "createOutgoingForwardChatPreviewText",
        ],
        "esc-chatmail/Services/Chat/MessageBubbleContentSource.swift": ["processMessage", "bodyTextFallback"],
        "esc-chatmail/Services/Chat/MessageBubbleHTMLAnalysisBuilder.swift": [
            "build", "cleanedHTMLForAttachmentFiltering", "extractNonDisplayableInlineContentIDs",
        ],
        "esc-chatmail/Services/ConversationList/ChatPreviewRepair.swift": ["backfilledPreview"],
        "esc-chatmail/Services/HTMLContent/HTMLContentLoader.swift": [
            "loadContent", "loadContentWithTimeout", "preparePreviewHTML", "cachedOrPreparedHTMLResult",
            "cacheableOrPreparedHTMLResult",
        ],
        "esc-chatmail/Services/HTMLContent/HTMLContentLoader+SourcePreparation.swift": ["wrappedHTMLIfMeaningful"],
        "esc-chatmail/Services/HTMLContent/HTMLContentLoader+PlainTextHTML.swift": ["prepareHTMLForDisplay"],
        "esc-chatmail/Services/HTMLContent/HTMLContentLoader+CacheKeys.swift": ["cacheVariantKey"],
    ]

    /// The parameter list of each `func name(` in `source`, from its opening parenthesis to
    /// the one that closes it.
    private func parameterLists(ofFunctionsNamed name: String, in source: String) -> [String] {
        var lists: [String] = []
        var searchStart = source.startIndex
        while let declaration = source.range(of: "func \(name)(", range: searchStart..<source.endIndex) {
            var depth = 0
            var end = declaration.upperBound
            var index = source.index(before: declaration.upperBound)
            while index < source.endIndex {
                if source[index] == "(" { depth += 1 }
                if source[index] == ")" {
                    depth -= 1
                    if depth == 0 {
                        end = source.index(after: index)
                        break
                    }
                }
                index = source.index(after: index)
            }
            lists.append(String(source[declaration.upperBound..<end]))
            searchStart = end
        }
        return lists
    }

    /// Revert-check: remove `sender: SignatureSender` from any listed function, or add a
    /// second declaration of one that does not take it.
    func testListedFunctions_eachDeclarationTakesTheSender() throws {
        for (path, names) in Self.senderTakingFunctions.sorted(by: { $0.key < $1.key }) {
            let source = try repositorySource(path)
            for name in names {
                let lists = parameterLists(ofFunctionsNamed: name, in: source)
                XCTAssertFalse(lists.isEmpty, "\(path) no longer declares \(name): update the list")
                for list in lists {
                    XCTAssertTrue(
                        list.contains("sender: \(Self.senderType)"),
                        "\(path): \(name)(\(list.prefix(120)) takes no sender"
                    )
                }
            }
        }
    }

    /// Wherever the app declares a `removeQuotes`, it takes the sender: the three funnels
    /// every cleanup meets in, and any a later change adds beside them.
    /// Revert-check: add `static func removeQuotes(from html: String?) -> String?` anywhere
    /// in the app.
    func testAppSources_declareNoRemoveQuotesWithoutASender() throws {
        var declarationCount = 0
        for path in try repositorySwiftFilePaths(under: "esc-chatmail") {
            for list in parameterLists(ofFunctionsNamed: "removeQuotes", in: try repositorySource(path)) {
                declarationCount += 1
                XCTAssertTrue(list.contains("sender: \(Self.senderType)"), "\(path): removeQuotes(\(list.prefix(120))")
            }
        }
        XCTAssertEqual(declarationCount, 3, "EmailDOMQuoteRemover, HTMLQuoteRemover and PlainTextQuoteRemover")
    }

    // MARK: - The sites that pass no sender

    /// Each app file that passes `.unknown` for a sender, with how many of its lines do, and
    /// why each may: read the site before adding to a count. A site that has a message's
    /// header name and address passes them (`SignatureSender.of`), never `.unknown`.
    private static let reviewedUnknownSenderSites: [String: Int] = [
        // The user's own body, for own rows only: the user's text takes no sender.
        "esc-chatmail/Services/Chat/LegacyOutgoingBodyTextFallback.swift": 1,
        // The reply quote's two preparers: `QuotedMessage` cannot say the original was the
        // user's own, and what they return is sent.
        "esc-chatmail/Services/Compose/MimeBuilder/MimeBuilder+Reply.swift": 2,
        // The scan by shape alone: asked first where it would start, and run where the scan with
        // the sender removed nothing. What goes with a sender always includes what goes without.
        "esc-chatmail/Services/EmailDOM/EmailDOMQuoteRemover+Signatures.swift": 2,
        // The same rule for a whole body: a cleanup the sender emptied is asked again without one.
        "esc-chatmail/Services/TextProcessing/HTMLCleanupFallback.swift": 1,
        // The reader's plain-text page folds quotes and removes no signature.
        "esc-chatmail/Services/HTMLContent/HTMLContentLoader+PlainTextHTML.swift": 1,
        // The original reader's cache keys and its preparation: its cleanup mode is `.none`.
        "esc-chatmail/Services/HTMLContent/HTMLContentLoader.swift": 3,
        // The reader's fallback load, with `cleanupMode: .none`.
        "esc-chatmail/Services/HTMLContent/OriginalEmailSourceLoader.swift": 1,
        // `compactListText`, asked with a stored string alone: there is no header to read, and it
        // gets what the plain-text scorer removes by shape.
        "esc-chatmail/Services/Models/Message+Extensions.swift": 1,
        // The invite's note, from stored text alone, memoized under a key with no sender.
        "esc-chatmail/Services/Preview/CalendarInviteNoteExtractor.swift": 1,
        // The optimistic row's list line: the text the user has just typed.
        "esc-chatmail/Services/Send/GmailSendService+OffMainOptimisticGraph.swift": 1,
        "esc-chatmail/Services/Send/GmailSendService+OptimisticUpdates.swift": 1,
        // The quoted-history projection for the repeated-signature rule, and the list line's text
        // without its quotes: `removingSignature` is false, so no signature decision is made. And
        // a body whose text the sender emptied, derived again without one.
        "esc-chatmail/Services/TextProcessing/ChatBubbleTextProcessor.swift": 3,
        // The forwarded row's lead-in and the forwarded body's snippet: the parser is given
        // text alone, the forwarded body's sender is not this message's, and the memo's key
        // holds no sender.
        "esc-chatmail/Services/TextProcessing/ForwardedMessageDisplayParser.swift": 2,
    ]

    /// Revert-check: pass `sender: .unknown` at any app site that is not counted above (the
    /// repair's `derivedText`, say, in place of `message.signatureSender`).
    func testAppLinesThatPassAnUnknownSender_areTheReviewedOnes() throws {
        let patterns = [#"[Ss]ender:\s*\.unknown\b"#, Self.senderType + #"\.unknown\b"#]
        var found: [String: Int] = [:]
        for entry in try appCodeLines() where entry.path != Self.senderFile {
            if patterns.contains(where: { matches($0, in: entry.line) }) {
                found[entry.path, default: 0] += 1
            }
        }
        XCTAssertEqual(found, Self.reviewedUnknownSenderSites, "Read each site that passes no sender before counting it here")
    }

    /// Each app file that builds a sender, with how many of its lines do. All three read a
    /// message's own header name, header address and own flag: the stored row, the bubble's
    /// row model (whose `senderName` and `senderEmail` are the row's header fields, never the
    /// From participant's Person), and the header at ingest.
    private static let reviewedSenderSources: [String: Int] = [
        "esc-chatmail/Services/Chat/ChatMessageRowModel.swift": 1,
        "esc-chatmail/Services/Models/Message+Extensions.swift": 1,
        "esc-chatmail/Services/Sync/MessageProcessor.swift": 1,
    ]

    /// Revert-check: build a `SignatureSender` at any other app site (from
    /// `effectiveSenderEmail` in the bubble loader, say).
    func testAppLinesThatBuildASender_areTheReviewedOnes() throws {
        let pattern = Self.senderType + #"(\.of)?\("#
        var found: [String: Int] = [:]
        for entry in try appCodeLines() where entry.path != Self.senderFile && matches(pattern, in: entry.line) {
            found[entry.path, default: 0] += 1
        }
        XCTAssertEqual(found, Self.reviewedSenderSources, "A sender is built from a message's own header fields, in one place for each holder")
    }
}
