import CoreData
import os
import XCTest
@testable import esc_chatmail

/// Every fixture, save, and assertion goes through the suite's `viewContext`, a
/// main-queue context from `TestCoreDataStack.makeMainQueueViewContext()`,
/// never `stack.viewContext`, which is private-queue. These `@MainActor` test
/// bodies build, save, refresh, and read managed objects on that context
/// directly, which is on-queue only for a main-queue context. The chat preview
/// repair itself works in background contexts, which stay private-queue; the
/// coordinator's `storage.viewContext` gets the suite's context too. See that
/// helper for what the private-queue shape races.
///
/// HONEST SCOPE: no test here can reproduce that race on demand. With
/// `-com.apple.CoreData.ConcurrencyDebug 1` the old shape traps and this shape
/// runs clean.
@MainActor
final class ChatPreviewRepairTests: XCTestCase {
    private var stack: TestCoreDataStack!
    private var viewContext: NSManagedObjectContext!
    private var flags: InMemoryMigrationFlagStore!
    private var handler: HTMLContentHandler!
    private var directory: URL!
    private var syncWaiter: MockForegroundSyncEngine!
    /// The device state the suite's coordinators see; unconstrained unless a test sets it.
    private let deviceState = LaunchPassDeviceStateStub()
    private var accountWork: SyncRunCoordinator!
    private let html = "<div>Keep this reply.</div><div class=\"gmail_signature\">Best,<br>Alex<br>Manager<br>alex@example.com</div>"

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack(storeKind: .sqlite)
        viewContext = stack.makeMainQueueViewContext()
        flags = InMemoryMigrationFlagStore()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        handler = HTMLContentHandler(messagesDirectory: directory)
        syncWaiter = MockForegroundSyncEngine()
        accountWork = SyncRunCoordinator()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        handler = nil
        accountWork = nil
        syncWaiter = nil
        flags = nil
        viewContext = nil
        stack = nil
        super.tearDown()
    }

    // Revert-check: received-only eligibility, derivation from local HTML only,
    // non-empty assignment, and limited ID-ordered batches. Rows without local
    // HTML are scanned (recovery stores HTML under the message ID alone) but
    // derive nothing, so their saved preview survives.
    func testBatchesRepairReceivedHTMLAndPreserveOtherMessages() async throws {
        let received = try message("001")
        received.isUnread = true
        let outgoing = try message("002")
        outgoing.isFromMe = true
        outgoing.subject = "Fwd: Original message"
        let plain = try message("003", storedHTML: false)
        let missing = try message("004", storedHTML: false)
        missing.bodyStorageURI = directory.appendingPathComponent("missing.html").absoluteString
        let last = try message("005")
        try viewContext.save()

        let repair = ChatPreviewRepair(htmlContentHandler: handler)
        let background = stack.newBackgroundContext()
        let first = try await repair.prepareBatch(in: background, after: nil, limit: 1)
        XCTAssertEqual(first.lastMessageID, "001")
        XCTAssertEqual(first.changedMessageIDs, ["001"])
        XCTAssertTrue(stack.saveIfNeeded(context: background))
        let second = try await repair.prepareBatch(in: background, after: first.lastMessageID, limit: 2)
        XCTAssertEqual(second.lastMessageID, "004")
        XCTAssertTrue(second.changedMessageIDs.isEmpty, "Neither row has local HTML to derive from")
        XCTAssertTrue(stack.saveIfNeeded(context: background))
        let third = try await repair.prepareBatch(in: background, after: second.lastMessageID, limit: 2)
        XCTAssertEqual(third.lastMessageID, "005")
        XCTAssertEqual(third.changedMessageIDs, ["005"])
        XCTAssertTrue(stack.saveIfNeeded(context: background))
        let drained = try await repair.prepareBatch(in: background, after: third.lastMessageID, limit: 2)
        XCTAssertTrue(drained.didDrain)

        viewContext.refreshAllObjects()
        XCTAssertEqual(received.chatPreviewText, "Keep this reply.\n\nBest,\n\nAlex")
        XCTAssertEqual(last.chatPreviewText, received.chatPreviewText)
        XCTAssertTrue(received.isUnread)
        XCTAssertEqual(handler.loadHTML(for: "001"), html)
        for preserved in [outgoing, plain, missing] {
            XCTAssertEqual(preserved.chatPreviewText, "Old preview")
        }
    }

    /// A row an earlier launch died deriving three times is passed over: it keeps
    /// its stored preview, the rows around it are derived, and the pass completes.
    /// Revert-check: the `rowQuarantine?.isQuarantined` guard in
    /// `ChatPreviewRepair.applyDerivedPreview` (the row is then derived), and
    /// `beginRow`/`endRow` around the derivation (no mark is written).
    func testCoordinatorRepair_rowAnEarlierLaunchDiedOnThreeTimes_keepsItsPreviewAndThePassCompletes() async throws {
        let before = try message("001")
        let poisoned = try message("002")
        let after = try message("003")
        try viewContext.save()
        let passKey = ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey
        flags.setString("002\n002", forKey: LaunchPassRowQuarantine.deathsKey(forPassKey: passKey))
        flags.setString("an-earlier-launch|002", forKey: LaunchPassRowQuarantine.inFlightKey(forPassKey: passKey))
        // The second pass has nothing to do here.
        flags.set(true, forKey: ConversationLaunchRepairCoordinator.blankChatPreviewBackfillMigrationKey)

        let repair = coordinator()
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()

        XCTAssertTrue(flags.bool(forKey: passKey))
        viewContext.refreshAllObjects()
        XCTAssertEqual(poisoned.chatPreviewText, "Old preview")
        XCTAssertEqual(before.chatPreviewText, "Keep this reply.\n\nBest,\n\nAlex")
        XCTAssertEqual(after.chatPreviewText, before.chatPreviewText)
        XCTAssertEqual(flags.string(forKey: LaunchPassRowQuarantine.quarantineKey(forPassKey: passKey)), "002")
        XCTAssertNil(flags.string(forKey: LaunchPassRowQuarantine.inFlightKey(forPassKey: passKey)))
        XCTAssertGreaterThanOrEqual(
            flags.stringWriteCount(forKey: LaunchPassRowQuarantine.inFlightKey(forPassKey: passKey)), 6,
            "This test's own mark, its clearing, then each derived row marked and cleared"
        )
        withExtendedLifetime(repair) {}
    }

    // Revert-check: CacheVersioning.chatPreviewDerivationVersion schedules F12
    // through the existing coordinator after the prior repair completed;
    // EmailDOMQuoteRemover's link evidence changes only the saved preview.
    func testF12VersionRepairsLabeledContactsWithoutChangingCanonicalHTML() async throws {
        let received = try message("001")
        let f12HTML = """
        <p>Keep this reply.</p><p>Best,</p><p>Jane Doe</p>
        <p><a href="mailto:jane@example.test">Email me</a></p>
        <p><a href="tel:+14155551212">Call the office</a></p>
        """
        let canonicalURL = try XCTUnwrap(handler.saveHTML(f12HTML, for: "001"))
        received.bodyStorageURI = canonicalURL.absoluteString
        let canonicalData = try Data(contentsOf: canonicalURL)
        try viewContext.save()
        flags.set(true, forKey: "chatPreviewRepair.2026-09-09-signature-cleanup-v1")

        let repair = coordinator()
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()
        XCTAssertTrue(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        viewContext.refreshAllObjects()

        XCTAssertEqual(received.chatPreviewText, "Keep this reply.\n\nBest,\n\nJane Doe")
        XCTAssertEqual(received.bodyStorageURI, canonicalURL.absoluteString)
        XCTAssertEqual(handler.loadHTML(for: "001"), f12HTML)
        XCTAssertEqual(try Data(contentsOf: canonicalURL), canonicalData)
        let previousWaits = syncWaiter.waitForCurrentSyncToCompleteCalls
        repair.repairPersistedChatPreviews()
        XCTAssertEqual(syncWaiter.waitForCurrentSyncToCompleteCalls, previousWaits)
        withExtendedLifetime(repair) {}
    }

    // Revert-check: CacheVersioning.chatPreviewDerivationVersion "2026-09-17-signature-front-core-v1"
    // re-derives a preview the previous version already completed; the Front wrapper fix changes
    // only the saved preview, never the canonical HTML bytes.
    func testFrontCoreVersionRepairsVendorWrapperPreviewWithoutChangingCanonicalHTML() async throws {
        let received = try message("001")
        let canonicalURL = try XCTUnwrap(handler.saveHTML(FrontSignatureFixture.html, for: "001"))
        received.bodyStorageURI = canonicalURL.absoluteString
        received.chatPreviewText = FrontSignatureFixture.leakedChatText
        let canonicalData = try Data(contentsOf: canonicalURL)
        try viewContext.save()
        flags.set(true, forKey: "chatPreviewRepair.2026-09-10-repeated-signature-v1")

        let repair = coordinator()
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()
        XCTAssertTrue(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        viewContext.refreshAllObjects()

        XCTAssertEqual(received.chatPreviewText, FrontSignatureFixture.expectedChatText)
        XCTAssertEqual(handler.loadHTML(for: "001"), FrontSignatureFixture.html)
        XCTAssertEqual(try Data(contentsOf: canonicalURL), canonicalData)
        withExtendedLifetime(repair) {}
    }

    // Revert-check: CacheVersioning.chatPreviewDerivationVersion "2026-10-27-signature-qualified-mobile-v1"
    // re-derives a preview the front-core version already completed; the qualified-mobile and MVPN
    // contact rows change only the saved preview, never the canonical HTML bytes.
    func testRepairPersistedChatPreviews_qualifiedMobileVersion_rederivesLeakedPreviewWithoutChangingCanonicalHTML() async throws {
        let received = try message("001")
        let canonicalURL = try XCTUnwrap(handler.saveHTML(try QualifiedMobileSignatureFixture.html(), for: "001"))
        received.bodyStorageURI = canonicalURL.absoluteString
        received.chatPreviewText = try QualifiedMobileSignatureFixture.leakedChatText()
        let canonicalData = try Data(contentsOf: canonicalURL)
        try viewContext.save()
        flags.set(true, forKey: "chatPreviewRepair.2026-09-17-signature-front-core-v1")

        let repair = coordinator()
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()
        XCTAssertTrue(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        viewContext.refreshAllObjects()

        XCTAssertEqual(received.chatPreviewText, try QualifiedMobileSignatureFixture.expectedChatText())
        XCTAssertEqual(handler.loadHTML(for: "001"), try QualifiedMobileSignatureFixture.html())
        XCTAssertEqual(try Data(contentsOf: canonicalURL), canonicalData)
        withExtendedLifetime(repair) {}
    }

    // Revert-check: CacheVersioning.chatPreviewDerivationVersion "2026-10-27-signature-mvpn-inline-v1"
    // re-derives a preview the qualified-mobile version already completed; the inline MVPN split
    // changes only the saved preview, never the canonical HTML bytes.
    func testRepairPersistedChatPreviews_mvpnInlineVersion_rederivesLeakedPreviewWithoutChangingCanonicalHTML() async throws {
        let received = try message("001")
        let mvpnHTML = """
        <p>Please see the attached schedule.</p><p>Best regards,</p><p>Wei Lin</p>\
        <p>Example Precision Inc.</p><p>Tel: +886-2-5555-0188 Ext. 321 MVPN 6688</p>\
        <p>Email: <a href="mailto:wei.lin@example.test">wei.lin@example.test</a></p>
        """
        let canonicalURL = try XCTUnwrap(handler.saveHTML(mvpnHTML, for: "001"))
        received.bodyStorageURI = canonicalURL.absoluteString
        received.chatPreviewText = "Please see the attached schedule.\n\nBest regards,\n\nWei Lin\n\nExample Precision Inc." +
            "\n\nTel: +886-2-5555-0188 Ext. 321 MVPN 6688\n\nEmail: wei.lin@example.test"
        let canonicalData = try Data(contentsOf: canonicalURL)
        try viewContext.save()
        flags.set(true, forKey: "chatPreviewRepair.2026-10-27-signature-qualified-mobile-v1")

        let repair = coordinator()
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()
        XCTAssertTrue(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        viewContext.refreshAllObjects()

        XCTAssertEqual(received.chatPreviewText, "Please see the attached schedule.\n\nBest regards,\n\nWei Lin")
        XCTAssertEqual(handler.loadHTML(for: "001"), mvpnHTML)
        XCTAssertEqual(try Data(contentsOf: canonicalURL), canonicalData)
        withExtendedLifetime(repair) {}
    }

    // Revert-check: CacheVersioning.chatPreviewDerivationVersion "2026-11-17-trailing-legal-disclaimer-v1"
    // re-derives a preview the MVPN version already completed; the trailing disclaimer pass
    // changes only the saved preview, never the canonical HTML bytes.
    func testRepairPersistedChatPreviews_trailingLegalDisclaimerVersion_rederivesLeakedPreviewWithoutChangingCanonicalHTML() async throws {
        let received = try message("001")
        let disclaimer = "This communication is confidential and intended solely for the use of the addressee(s). " +
            "If you are not an addressee, please notify the sender and delete this message."
        let disclaimerHTML = "<p>Please find the summary attached.</p><p>Thanks</p><p>Robin</p><p>\(disclaimer)</p>"
        let canonicalURL = try XCTUnwrap(handler.saveHTML(disclaimerHTML, for: "001"))
        received.bodyStorageURI = canonicalURL.absoluteString
        received.chatPreviewText = "Please find the summary attached.\n\nThanks\nRobin\n\n" + disclaimer
        let canonicalData = try Data(contentsOf: canonicalURL)
        try viewContext.save()
        flags.set(true, forKey: "chatPreviewRepair.2026-10-27-signature-mvpn-inline-v1")

        let repair = coordinator()
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()
        XCTAssertTrue(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        viewContext.refreshAllObjects()

        XCTAssertEqual(received.chatPreviewText, "Please find the summary attached.\n\nThanks\n\nRobin")
        XCTAssertEqual(handler.loadHTML(for: "001"), disclaimerHTML)
        XCTAssertEqual(try Data(contentsOf: canonicalURL), canonicalData)
        withExtendedLifetime(repair) {}
    }

    // Revert-check: CacheVersioning.chatPreviewDerivationVersion "2026-12-19-exclaimer-signature-v1"
    // re-derives a preview and a list line the capitals-signature version already completed;
    // the Exclaimer rule and the snippet's hidden-element rule change only the saved text,
    // never the canonical HTML bytes.
    func testRepairPersistedChatPreviews_exclaimerSignatureVersion_rederivesLeakedPreviewAndSnippetWithoutChangingCanonicalHTML() async throws {
        let received = try message("001")
        let canonicalURL = try XCTUnwrap(handler.saveHTML(ExclaimerSignatureFixture.html, for: "001"))
        received.bodyStorageURI = canonicalURL.absoluteString
        received.chatPreviewText = ExclaimerSignatureFixture.leakedChatText
        received.cleanedSnippet = ExclaimerSignatureFixture.leakedSnippet
        let canonicalData = try Data(contentsOf: canonicalURL)
        try viewContext.save()
        flags.set(true, forKey: "chatPreviewRepair.2026-12-18-capitals-signature-review-v3")

        let repair = coordinator()
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()
        XCTAssertTrue(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        viewContext.refreshAllObjects()

        XCTAssertEqual(received.chatPreviewText, ExclaimerSignatureFixture.expectedChatText)
        XCTAssertEqual(received.cleanedSnippet, ExclaimerSignatureFixture.expectedSnippet)
        XCTAssertEqual(handler.loadHTML(for: "001"), ExclaimerSignatureFixture.html)
        XCTAssertEqual(try Data(contentsOf: canonicalURL), canonicalData)
        withExtendedLifetime(repair) {}
    }

    // Revert-check: CacheVersioning.chatPreviewDerivationVersion "2026-12-20-exclaimer-nest-v1"
    // re-derives a preview the Exclaimer version already completed: under that version a
    // layout table holding the signature's tables went whole, and a one-word sentence in
    // another of its rows with it. Only the saved text changes, never the canonical HTML bytes.
    func testRepairPersistedChatPreviews_exclaimerNestVersion_rederivesPreviewThatLostATypedCell() async throws {
        let received = try message("001")
        let html = ExclaimerSignatureFixture.nestInALayoutTable(below: "<tr><td>confirmed.</td></tr>")
        let canonicalURL = try XCTUnwrap(handler.saveHTML(html, for: "001"))
        received.bodyStorageURI = canonicalURL.absoluteString
        received.chatPreviewText = "Hi Jordan,"
        let canonicalData = try Data(contentsOf: canonicalURL)
        try viewContext.save()
        flags.set(true, forKey: "chatPreviewRepair.2026-12-19-exclaimer-signature-v1")

        let repair = coordinator()
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()
        XCTAssertTrue(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        viewContext.refreshAllObjects()

        let preview = try XCTUnwrap(received.chatPreviewText)
        XCTAssertTrue(preview.hasPrefix("Hi Jordan,"), preview)
        XCTAssertTrue(preview.hasSuffix("confirmed."), preview)
        XCTAssertEqual(try Data(contentsOf: canonicalURL), canonicalData)
        withExtendedLifetime(repair) {}
    }

    // Revert-check: CacheVersioning.chatPreviewDerivationVersion "2026-12-23-signature-sender-v1"
    // re-derives a row the hidden-attribute version already completed: under that version the
    // signature stayed, because its title is in no list. `sender: message.signatureSender` in
    // `derivedText(for:generation:)`, given `.unknown`, leaves it there too.
    func testRepairPersistedChatPreviews_signatureSenderVersion_rederivesPreviewAndListLine() async throws {
        let received = try message("001")
        received.setValue("Jane Smith", forKey: "senderName")
        received.setValue("jane@acme.example.com", forKey: "senderEmail")
        let html = "<div>The courier comes on Thursday.</div><div>Jane Smith</div>"
            + "<div>Research Fellow, Dept. of Physics</div><div>jane@acme.example.com</div><div>555-123-4567</div>"
        received.bodyStorageURI = try XCTUnwrap(handler.saveHTML(html, for: "001")).absoluteString
        received.chatPreviewText = "The courier comes on Thursday.\n\nJane Smith\nResearch Fellow, Dept. of Physics"
        received.cleanedSnippet = "The courier comes on Thursday. Jane Smith Research Fellow, Dept. of Physics"
        try viewContext.save()
        flags.set(true, forKey: "chatPreviewRepair.2026-12-22-hidden-attribute-v1")

        let repair = coordinator()
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()
        XCTAssertTrue(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        viewContext.refreshAllObjects()

        XCTAssertEqual(received.chatPreviewText, "The courier comes on Thursday.")
        XCTAssertEqual(received.cleanedSnippet, "The courier comes on Thursday.")
        withExtendedLifetime(repair) {}
    }

    // Revert-check: CacheVersioning.chatPreviewDerivationVersion, from "2026-12-22-hidden-attribute-v1" on,
    // re-derives a preview the signature-logo version already completed: under that version a
    // reply laid out in an `aria-hidden` table read as empty once cleaned, and kept its quote.
    func testRepairPersistedChatPreviews_hiddenAttributeVersion_rederivesPreviewThatKeptAQuote() async throws {
        let received = try message("001")
        let html = """
        <table role="presentation" aria-hidden="true"><tbody><tr><td>
        <p>The courier comes on Thursday morning.</p>
        <div class="gmail_quote"><p>When does the courier come?</p></div>
        </td></tr></tbody></table>
        """
        received.bodyStorageURI = try XCTUnwrap(handler.saveHTML(html, for: "001")).absoluteString
        received.chatPreviewText = "The courier comes on Thursday morning.\n\nWhen does the courier come?"
        try viewContext.save()
        flags.set(true, forKey: "chatPreviewRepair.2026-12-21-signature-logo-v1")

        let repair = coordinator()
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()
        XCTAssertTrue(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        viewContext.refreshAllObjects()

        XCTAssertEqual(received.chatPreviewText, "The courier comes on Thursday morning.")
        XCTAssertEqual(handler.loadHTML(for: "001"), html)
        withExtendedLifetime(repair) {}
    }

    // Revert-check: CacheVersioning.chatPreviewDerivationVersion, from "2026-12-21-signature-logo-v1" on,
    // re-derives a preview the Exclaimer-nest version already completed: under that version the
    // club's signature, with its name and promotion between the sign-off's name and the contact
    // rows and its crest in the site's paragraph, stayed whole. Only the saved text changes, never
    // the canonical HTML bytes.
    func testRepairPersistedChatPreviews_signatureLogoVersion_rederivesPreviewThatKeptAClubSignature() async throws {
        let received = try message("001")
        let html = try ClubSignatureFixture.html()
        let canonicalURL = try XCTUnwrap(handler.saveHTML(html, for: "001"))
        received.bodyStorageURI = canonicalURL.absoluteString
        received.chatPreviewText = try ClubSignatureFixture.leakedChatText()
        let canonicalData = try Data(contentsOf: canonicalURL)
        try viewContext.save()
        flags.set(true, forKey: "chatPreviewRepair.2026-12-20-exclaimer-nest-v1")

        let repair = coordinator()
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()
        XCTAssertTrue(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        viewContext.refreshAllObjects()

        XCTAssertEqual(received.chatPreviewText, try ClubSignatureFixture.expectedChatText())
        let snippet = try XCTUnwrap(received.cleanedSnippet)
        XCTAssertFalse(snippet.contains("Harbor Club"), snippet)
        XCTAssertEqual(handler.loadHTML(for: "001"), html)
        XCTAssertEqual(try Data(contentsOf: canonicalURL), canonicalData)
        withExtendedLifetime(repair) {}
    }

    func testRepeatedFooterVersionRepairsPreviouslyCompletedPreviewWithoutChangingSource() async throws {
        let received = try message("001")
        let source = RepeatedCorporateSignatureFixture.html()
        let canonicalURL = try XCTUnwrap(handler.saveHTML(source, for: "001"))
        received.bodyStorageURI = canonicalURL.absoluteString
        received.chatPreviewText = RepeatedCorporateSignatureFixture.plainText(includeHistory: false)
        let canonicalData = try Data(contentsOf: canonicalURL)
        try viewContext.save()
        flags.set(true, forKey: "chatPreviewRepair.2026-09-10-signature-contact-links-v1")

        let repair = coordinator()
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()
        viewContext.refreshAllObjects()

        XCTAssertTrue(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        XCTAssertEqual(received.chatPreviewText, RepeatedCorporateSignatureFixture.expectedChatText)
        XCTAssertEqual(received.bodyStorageURI, canonicalURL.absoluteString)
        XCTAssertEqual(try Data(contentsOf: canonicalURL), canonicalData)
        withExtendedLifetime(repair) {}
    }

    // Revert-check: pending mutations preserve their conversation without stopping unrelated repairs.
    func testPendingSendDefersWithoutSkippingProtectedMessage() async throws {
        _ = try message("001")
        let protected = try message("002")
        let unrelated = try message("003")
        let record = viewContext.insertTestObject(OutboundSendMutationRecord.self)
        record.id = "pending-send"
        record.createdAt = Date()
        record.conversationId = protected.conversation?.id
        try viewContext.save()
        let repair = ChatPreviewRepair(htmlContentHandler: handler)
        let background = stack.newBackgroundContext()
        let first = try await repair.prepareBatch(in: background, after: nil)
        let protectedConversationID = try XCTUnwrap(protected.conversation?.id)
        XCTAssertEqual(first.deferredConversations.map(\.id), [protectedConversationID])
        XCTAssertFalse(first.didDrain)
        XCTAssertEqual(first.lastMessageID, "003")
        XCTAssertEqual(first.changedMessageIDs, ["001", "003"])
        XCTAssertTrue(stack.saveIfNeeded(context: background))
        viewContext.refreshAllObjects()
        XCTAssertEqual(protected.chatPreviewText, "Old preview")
        XCTAssertEqual(unrelated.chatPreviewText, "Keep this reply.\n\nBest,\n\nAlex")
        viewContext.delete(record)
        try viewContext.save()

        let resumed = try await repair.prepareDeferredRetryBatch(
            in: stack.newBackgroundContext(),
            deferredConversations: first.deferredConversations,
            after: nil
        )
        XCTAssertEqual(resumed.retriedConversationIDs, [protectedConversationID])
        XCTAssertEqual(resumed.changedMessageIDs, ["002"])
        XCTAssertTrue(resumed.didDrain)
    }

    // Revert-check: `ChatPreviewRepair.retryScope` re-reading the pending set
    // (`.pending`) keeps a still-pending conversation deferred without deriving
    // its rows; a deferred conversation that no longer exists and left no
    // participant hash (`.gone`) leaves the list through `Checkpoint.advanced`.
    func testDeferredRetry_stillPendingConversationStaysDeferredAndVanishedConversationIsDropped() async throws {
        let protected = try message("002")
        let protectedConversationID = try XCTUnwrap(protected.conversation?.id)
        let record = viewContext.insertTestObject(OutboundSendMutationRecord.self)
        record.id = "retained-failed-send"
        record.createdAt = Date()
        record.conversationId = protectedConversationID
        try viewContext.save()

        let vanished = ChatPreviewRepair.DeferredConversation(id: UUID())
        let deferred = [
            ChatPreviewRepair.DeferredConversation(id: protectedConversationID),
            vanished
        ]
        let repair = ChatPreviewRepair(htmlContentHandler: handler)
        let batch = try await repair.prepareDeferredRetryBatch(
            in: stack.newBackgroundContext(),
            deferredConversations: deferred,
            after: nil
        )
        XCTAssertEqual(batch.phase, .deferredRetry)
        XCTAssertEqual(batch.retriedConversationIDs, [vanished.id])
        XCTAssertTrue(batch.changedMessageIDs.isEmpty)
        XCTAssertTrue(batch.didDrain)

        let checkpoint = ChatPreviewRepair.Checkpoint(
            deferredConversations: deferred,
            isMainScanComplete: true
        ).advanced(by: batch)
        XCTAssertEqual(checkpoint.deferredConversations.map(\.id), [protectedConversationID])
        XCTAssertFalse(checkpoint.isComplete)
        viewContext.refreshAllObjects()
        XCTAssertEqual(protected.chatPreviewText, "Old preview")
    }

    // Revert-check: the participant-hash branch of `ChatPreviewRepair.retryScope`.
    // A duplicate merge deletes a cleared deferred conversation and moves its
    // rows into a survivor with the same hash; without the branch the entry
    // reads as `.gone` and drops with the moved row still on the old preview.
    // The pending survivor case pins that the branch still honors pending sends.
    func testDeferredRetry_conversationMergedAway_rederivesSurvivorRowsThroughParticipantHash() async throws {
        let survivor = ConversationBuilder().withParticipantHash("p|alex@example.com").build(in: viewContext)
        let moved = MessageBuilder().withId("001").inConversation(survivor).build(in: viewContext)
        moved.chatPreviewText = "Old preview"
        moved.bodyStorageURI = try XCTUnwrap(handler.saveHTML(html, for: "001")).absoluteString
        let record = viewContext.insertTestObject(OutboundSendMutationRecord.self)
        record.id = "survivor-send"
        record.createdAt = Date()
        record.conversationId = survivor.id
        try viewContext.save()

        let mergedAway = ChatPreviewRepair.DeferredConversation(id: UUID(), participantHash: "p|alex@example.com")
        let repair = ChatPreviewRepair(htmlContentHandler: handler)
        let whileSurvivorPending = try await repair.prepareDeferredRetryBatch(
            in: stack.newBackgroundContext(),
            deferredConversations: [mergedAway],
            after: nil
        )
        XCTAssertTrue(whileSurvivorPending.retriedConversationIDs.isEmpty, "A pending survivor keeps the entry deferred")
        XCTAssertTrue(whileSurvivorPending.changedMessageIDs.isEmpty)

        viewContext.delete(record)
        try viewContext.save()
        let background = stack.newBackgroundContext()
        let cleared = try await repair.prepareDeferredRetryBatch(
            in: background,
            deferredConversations: [mergedAway],
            after: nil
        )
        XCTAssertEqual(cleared.retriedConversationIDs, [mergedAway.id])
        XCTAssertEqual(cleared.changedMessageIDs, ["001"])
        XCTAssertTrue(stack.saveIfNeeded(context: background))
        viewContext.refreshAllObjects()
        XCTAssertEqual(moved.chatPreviewText, "Keep this reply.\n\nBest,\n\nAlex")
    }

    // Revert-check: `prepareDeferredRetryBatch` counting only derived rows
    // against `limit`, and resuming inside a cleared conversation through
    // `RetryCursor.afterMessageID`. Charging the `.pending` conversation
    // against the derivation budget leaves room for only "007"; finishing a
    // conversation after one batch regardless of `messages.count < budget`
    // drops "009" un-derived. The pending conversation's fixed ID sorts it
    // first, so the sweep always meets it before the cleared one.
    func testDeferredRetry_stillPendingConversationsDoNotCountAgainstLimit_resumesInsideClearedConversation() async throws {
        let retained = ConversationBuilder()
            .withId(try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001")))
            .build(in: viewContext)
        for index in 1...6 {
            let id = String(format: "%03d", index)
            let pending = MessageBuilder().withId(id).inConversation(retained).build(in: viewContext)
            pending.chatPreviewText = "Old preview"
            pending.bodyStorageURI = try XCTUnwrap(handler.saveHTML(html, for: id)).absoluteString
        }
        let cleared = ConversationBuilder()
            .withId(try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000002")))
            .build(in: viewContext)
        for id in ["007", "008", "009"] {
            let row = MessageBuilder().withId(id).inConversation(cleared).build(in: viewContext)
            row.chatPreviewText = "Old preview"
            row.bodyStorageURI = try XCTUnwrap(handler.saveHTML(html, for: id)).absoluteString
        }
        let record = viewContext.insertTestObject(OutboundSendMutationRecord.self)
        record.id = "retained-failed-send"
        record.createdAt = Date()
        record.conversationId = retained.id
        try viewContext.save()

        let repair = ChatPreviewRepair(htmlContentHandler: handler)
        let deferred = [
            ChatPreviewRepair.DeferredConversation(id: retained.id),
            ChatPreviewRepair.DeferredConversation(id: cleared.id)
        ]
        let first = try await repair.prepareDeferredRetryBatch(
            in: stack.newBackgroundContext(),
            deferredConversations: deferred,
            after: nil,
            limit: 2
        )
        XCTAssertTrue(first.retriedConversationIDs.isEmpty)
        XCTAssertEqual(first.changedMessageIDs, ["007", "008"])
        XCTAssertEqual(
            first.retryCursor,
            ChatPreviewRepair.RetryCursor(conversationKey: cleared.id.uuidString, afterMessageID: "008")
        )
        XCTAssertFalse(first.didDrain)

        let second = try await repair.prepareDeferredRetryBatch(
            in: stack.newBackgroundContext(),
            deferredConversations: deferred,
            after: first.retryCursor,
            limit: 2
        )
        XCTAssertEqual(second.retriedConversationIDs, [cleared.id])
        XCTAssertEqual(second.changedMessageIDs, ["009"])
        XCTAssertTrue(second.didDrain)

        let checkpoint = ChatPreviewRepair.Checkpoint(deferredConversations: deferred, isMainScanComplete: true)
            .advanced(by: first)
            .advanced(by: second)
        XCTAssertEqual(checkpoint.deferredConversations.map(\.id), [retained.id])
    }

    // Revert-check: the `next != previous` guard in
    // `persistChatPreviewCheckpoint`. Without it every sync completion rewrites the
    // whole deferred list while a send stays retained, even though the retry
    // sweep changed nothing.
    func testCoordinator_retainedSendRetryChangesNothing_doesNotRewriteCheckpoint() async throws {
        _ = try message("001")
        let protected = try message("002")
        let record = viewContext.insertTestObject(OutboundSendMutationRecord.self)
        record.id = "retained-failed-send"
        record.createdAt = Date()
        record.conversationId = protected.conversation?.id
        try viewContext.save()

        let repair = coordinator()
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()
        let key = ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey
        let afterFirstRun = flags.string(forKey: key)
        XCTAssertEqual(
            ChatPreviewRepair.Checkpoint.decode(afterFirstRun).deferredConversations.map(\.id),
            [try XCTUnwrap(protected.conversation?.id)]
        )
        let writesAfterFirstRun = flags.stringWriteCount(forKey: key)

        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()
        XCTAssertEqual(flags.stringWriteCount(forKey: key), writesAfterFirstRun)
        XCTAssertEqual(flags.string(forKey: key), afterFirstRun)
        viewContext.refreshAllObjects()
        XCTAssertEqual(protected.chatPreviewText, "Old preview")
        withExtendedLifetime(repair) {}
    }

    // Revert-check: `Checkpoint.advanced(by:)` marking the main scan complete
    // and keeping deferred conversations. The old resume-at-first-deferred cursor
    // rescanned every later row on every run while a retained send existed,
    // which overwrites the sentinel preview below on the second run.
    func testCoordinator_retainedSend_completesMainScanThenRetriesOnlyDeferredRows() async throws {
        _ = try message("001")
        let protected = try message("002")
        let unrelated = try message("003")
        let record = viewContext.insertTestObject(OutboundSendMutationRecord.self)
        record.id = "retained-delivery-unknown-send"
        record.createdAt = Date()
        record.conversationId = protected.conversation?.id
        try viewContext.save()

        let repair = coordinator()
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()
        let afterFirstRun = ChatPreviewRepair.Checkpoint.decode(
            flags.string(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey)
        )
        XCTAssertTrue(afterFirstRun.isMainScanComplete, "A retained send must not keep the main scan open")
        XCTAssertEqual(afterFirstRun.deferredConversations.map(\.id), [try XCTUnwrap(protected.conversation?.id)])
        XCTAssertNil(afterFirstRun.afterMessageID)
        XCTAssertNil(afterFirstRun.resumeAtMessageID)
        XCTAssertFalse(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))

        // A sentinel only a rescan would overwrite: 003 was already derived.
        viewContext.refreshAllObjects()
        unrelated.chatPreviewText = "Sentinel"
        try viewContext.save()

        // Sync completion re-runs the pass while the send is still retained.
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()
        viewContext.refreshAllObjects()
        XCTAssertEqual(unrelated.chatPreviewText, "Sentinel", "Later runs must retry only the deferred rows")
        XCTAssertEqual(protected.chatPreviewText, "Old preview")
        XCTAssertEqual(
            ChatPreviewRepair.Checkpoint.decode(
                flags.string(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey)
            ),
            afterFirstRun
        )

        // Once the record clears, the deferred row is derived and the pass latches.
        viewContext.delete(record)
        try viewContext.save()
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()
        viewContext.refreshAllObjects()
        XCTAssertEqual(protected.chatPreviewText, "Keep this reply.\n\nBest,\n\nAlex")
        XCTAssertEqual(unrelated.chatPreviewText, "Sentinel")
        XCTAssertTrue(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        XCTAssertNil(flags.string(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey))
        withExtendedLifetime(repair) {}
    }

    // Revert-check: the legacy branch of `Checkpoint.advanced(by:)` and the
    // tolerant `Checkpoint.init(from:)`. A checkpoint written by the previous
    // build (scan cursor plus a first-deferred boundary, no deferred list)
    // finishes its scan, rescans from the boundary exactly once to learn which
    // rows were skipped, and then settles into deferred-only retries.
    func testCoordinator_legacyCheckpoint_rescansFromBoundaryOnceThenDefersByConversation() async throws {
        let beforeBoundary = try message("001")
        let protected = try message("002")
        let rescannedFromBoundary = try message("003")
        let afterCursor = try message("004")
        let record = viewContext.insertTestObject(OutboundSendMutationRecord.self)
        record.id = "retained-failed-send"
        record.createdAt = Date()
        record.conversationId = protected.conversation?.id
        try viewContext.save()
        flags.setString(
            #"{"afterMessageID":"003","firstDeferredMessageID":"002"}"#,
            forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey
        )

        let repair = coordinator()
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()
        viewContext.refreshAllObjects()

        let checkpoint = ChatPreviewRepair.Checkpoint.decode(
            flags.string(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey)
        )
        XCTAssertTrue(checkpoint.isMainScanComplete)
        XCTAssertNil(checkpoint.firstDeferredMessageID, "The legacy boundary is consumed by one rescan")
        XCTAssertEqual(checkpoint.deferredConversations.map(\.id), [try XCTUnwrap(protected.conversation?.id)])
        XCTAssertEqual(beforeBoundary.chatPreviewText, "Old preview", "Rows before the legacy boundary are not rescanned")
        XCTAssertEqual(protected.chatPreviewText, "Old preview")
        XCTAssertEqual(rescannedFromBoundary.chatPreviewText, "Keep this reply.\n\nBest,\n\nAlex")
        XCTAssertEqual(afterCursor.chatPreviewText, "Keep this reply.\n\nBest,\n\nAlex")
        XCTAssertFalse(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        withExtendedLifetime(repair) {}
    }

    // Revert-check: deferred records must not starve later IDs or be lost when a sweep drains.
    func testCoordinatorRepairsUnrelatedRowsThenRetriesDeferredConversation() async throws {
        _ = try message("001")
        let protected = try message("002")
        let unrelated = try message("003")
        let record = viewContext.insertTestObject(OutboundSendMutationRecord.self)
        record.id = "retained-ambiguous-send"
        record.createdAt = Date()
        record.conversationId = protected.conversation?.id
        try viewContext.save()
        let repair = coordinator()
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()
        XCTAssertEqual(
            ChatPreviewRepair.Checkpoint.decode(flags.string(
                forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey
            )).deferredConversations.map(\.id),
            [try XCTUnwrap(protected.conversation?.id)]
        )
        viewContext.refreshAllObjects()
        XCTAssertEqual(protected.chatPreviewText, "Old preview")
        XCTAssertEqual(unrelated.chatPreviewText, "Keep this reply.\n\nBest,\n\nAlex")
        XCTAssertFalse(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        viewContext.delete(record)
        try viewContext.save()
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()
        XCTAssertTrue(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        viewContext.refreshAllObjects()
        XCTAssertEqual(protected.chatPreviewText, "Keep this reply.\n\nBest,\n\nAlex")
        withExtendedLifetime(repair) {}
    }

    // Revert-check: `Checkpoint.normalized` keeping one entry per
    // conversation. A retained send in a long conversation used to persist
    // one message ID per deferred row, re-encoded after every main-scan batch;
    // the 60 deferred rows below are interleaved with 60 unrelated ones, so
    // every 25-row batch defers some, and without the dedupe the checkpoint
    // carries one entry per batch that deferred them.
    func testCoordinator_longDeferredConversation_persistsOneBoundedEntry() async throws {
        let retained = ConversationBuilder().build(in: viewContext)
        for index in 1...60 {
            let id = String(format: "%03d", index * 2)
            let row = MessageBuilder().withId(id).inConversation(retained).build(in: viewContext)
            row.chatPreviewText = "Old preview"
            _ = try message(String(format: "%03d", index * 2 + 1))
        }
        let record = viewContext.insertTestObject(OutboundSendMutationRecord.self)
        record.id = "retained-failed-send"
        record.createdAt = Date()
        record.conversationId = retained.id
        try viewContext.save()

        let repair = coordinator()
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()

        let key = ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey
        let stored = try XCTUnwrap(flags.string(forKey: key))
        let checkpoint = ChatPreviewRepair.Checkpoint.decode(stored)
        XCTAssertTrue(checkpoint.isMainScanComplete)
        XCTAssertEqual(checkpoint.deferredConversations.map(\.id), [retained.id])
        XCTAssertFalse(stored.contains("deferredMessageIDs"), "No per-row message IDs are persisted")
        XCTAssertLessThan(stored.utf8.count, 200, "The checkpoint stays a few keys plus one entry")
        withExtendedLifetime(repair) {}
    }

    // Revert-check: the `legacyDeferredMessageIDs` branch of
    // `ChatPreviewRepair.prepareNextBatch` (and `Checkpoint.advanced`'s
    // `.legacyDeferredMigration` case). A checkpoint written by the per-row
    // build keeps its deferred rows: each maps to its current conversation,
    // the cleared one is re-derived, the pending one stays deferred, and the
    // per-row key is never written back. Without the branch the legacy list
    // is never consumed, so "003" keeps its old preview.
    func testCoordinator_perMessageLegacyCheckpoint_migratesToConversationsAndRederivesClearedRows() async throws {
        let protected = try message("002")
        let cleared = try message("003")
        let untouched = try message("004")
        let record = viewContext.insertTestObject(OutboundSendMutationRecord.self)
        record.id = "retained-failed-send"
        record.createdAt = Date()
        record.conversationId = protected.conversation?.id
        try viewContext.save()
        let key = ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey
        flags.setString(#"{"deferredMessageIDs":["002","003","999"],"isMainScanComplete":true}"#, forKey: key)

        let repair = coordinator()
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()
        viewContext.refreshAllObjects()

        let stored = try XCTUnwrap(flags.string(forKey: key))
        let checkpoint = ChatPreviewRepair.Checkpoint.decode(stored)
        XCTAssertTrue(checkpoint.legacyDeferredMessageIDs.isEmpty)
        XCTAssertFalse(stored.contains("deferredMessageIDs"))
        XCTAssertTrue(checkpoint.isMainScanComplete)
        XCTAssertEqual(checkpoint.deferredConversations.map(\.id), [try XCTUnwrap(protected.conversation?.id)])
        XCTAssertEqual(protected.chatPreviewText, "Old preview")
        XCTAssertEqual(cleared.chatPreviewText, "Keep this reply.\n\nBest,\n\nAlex")
        XCTAssertEqual(untouched.chatPreviewText, "Old preview", "Only deferred conversations are retried")
        XCTAssertFalse(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        withExtendedLifetime(repair) {}
    }

    // Revert-check: the `messages.count < budget` finish test in
    // `prepareDeferredRetryBatch`. A cleared conversation larger than one
    // 25-row batch is re-derived across batches in one run before it leaves
    // the list; finishing it after its first batch strands rows 026-030.
    func testCoordinator_clearedConversationLargerThanBatch_rederivesEveryRowThenLatches() async throws {
        let conversation = ConversationBuilder().build(in: viewContext)
        var rows: [Message] = []
        for index in 1...30 {
            let id = String(format: "%03d", index)
            let row = MessageBuilder().withId(id).inConversation(conversation).build(in: viewContext)
            row.chatPreviewText = "Old preview"
            row.bodyStorageURI = try XCTUnwrap(handler.saveHTML(html, for: id)).absoluteString
            rows.append(row)
        }
        try viewContext.save()
        flags.setString(
            ChatPreviewRepair.Checkpoint(
                deferredConversations: [ChatPreviewRepair.DeferredConversation(conversation)],
                isMainScanComplete: true
            ).encoded,
            forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey
        )

        let repair = coordinator()
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()
        viewContext.refreshAllObjects()

        for row in rows {
            XCTAssertEqual(row.chatPreviewText, "Keep this reply.\n\nBest,\n\nAlex", "Row \(row.id)")
        }
        XCTAssertTrue(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        XCTAssertNil(flags.string(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey))
        withExtendedLifetime(repair) {}
    }

    // Revert-check: the `chatPreviewRetryAnchors.anchors(source)` guard in
    // `DataCleanupService.rehomeMessagesByParticipantSet`. Without it the
    // split, which this sync's cleanup runs before the `.syncCompleted` retry,
    // moves the mis-homed row out of the deferred conversation; the retry then
    // re-derives only the row left behind, drops the entry, and the moved row
    // keeps "Old preview" for good.
    // HONEST SCOPE: the other half of the fix, `persistChatPreviewCheckpoint`
    // writing inside the cleanup-sensitive hold rather than after it, is not
    // exercised: this test cannot run a split between the hold and a later
    // write.
    func testDeferredConversation_participantSetSplitWaitsForRetry_movedRowIsRederived() async throws {
        let bob = "bob@example.com"
        let relay = "relay@icloud.com"
        // Legacy shape: the stored hash and rows still count a Hide My Email
        // relay, so the split re-homes the identity-bearing row to `p|bob`.
        let deferred = ConversationBuilder()
            .withParticipantHash(calculateParticipantHash(from: [bob, relay]))
            .visible()
            .build(in: viewContext)
        addConversationParticipant(email: bob, to: deferred)
        addConversationParticipant(email: relay, displayName: "Hide My Email", to: deferred)
        let misHomed = try identityRow("001", from: bob, in: deferred)
        // No participant rows: the split leaves it, so the conversation survives.
        let resident = MessageBuilder().withId("002").inConversation(deferred).build(in: viewContext)
        resident.chatPreviewText = "Old preview"
        resident.bodyStorageURI = try XCTUnwrap(handler.saveHTML(html, for: "002")).absoluteString
        let record = viewContext.insertTestObject(OutboundSendMutationRecord.self)
        record.id = "retained-not-sent"
        record.createdAt = Date()
        record.conversationId = deferred.id
        try viewContext.save()

        let repair = coordinator()
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()
        XCTAssertEqual(
            ChatPreviewRepair.Checkpoint.decode(
                flags.string(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey)
            ).deferredConversations.map(\.id),
            [deferred.id]
        )

        // The record clears (discard, or the echo consuming it) and the next
        // sync's cleanup runs the split before the retry.
        viewContext.delete(record)
        try viewContext.save()
        let cleanup = cleanupService()
        await cleanup.splitConversationsByParticipantSetIfNeeded(in: stack.newBackgroundContext())
        viewContext.refreshAllObjects()
        XCTAssertEqual(misHomed.conversation?.id, deferred.id, "The split must wait for the retry")
        XCTAssertFalse(flags.bool(forKey: DataCleanupService.participantSetSplitMigrationKey))

        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()
        await cleanup.splitConversationsByParticipantSetIfNeeded(in: stack.newBackgroundContext())

        viewContext.refreshAllObjects()
        XCTAssertEqual(misHomed.conversation?.participantHash, calculateParticipantHash(from: [bob]))
        XCTAssertEqual(misHomed.chatPreviewText, "Keep this reply.\n\nBest,\n\nAlex")
        XCTAssertEqual(resident.chatPreviewText, "Keep this reply.\n\nBest,\n\nAlex")
        XCTAssertTrue(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        XCTAssertTrue(flags.bool(forKey: DataCleanupService.participantSetSplitMigrationKey))
        withExtendedLifetime(repair) {}
    }

    // Revert-check: the `chatPreviewRetryAnchors.anchors(conv)` skip in
    // `DataCleanupService.fixAndMergeIncorrectParticipantHashes`. Without it
    // maintenance corrects the deferred conversation's hash and merges it into
    // the larger canonical chat; the retry then looks for it through its
    // recorded, now-stale hash, finds nothing, and drops the entry with the
    // moved row still on "Old preview".
    func testDeferredConversation_hashCorrectingMergeWaitsForRetry_mergedRowIsRederived() async throws {
        let alex = "alex@example.com"
        let relay = "relay@icloud.com"
        let canonical = ConversationBuilder()
            .withParticipantHash(calculateParticipantHash(from: [alex]))
            .visible()
            .build(in: viewContext)
        addConversationParticipant(email: alex, to: canonical)
        // More rows than the legacy chat, so the canonical one wins the merge.
        for id in ["010", "011"] {
            _ = MessageBuilder().withId(id).inConversation(canonical).build(in: viewContext)
        }
        let legacy = ConversationBuilder()
            .withParticipantHash(calculateParticipantHash(from: [alex, relay]))
            .visible()
            .build(in: viewContext)
        addConversationParticipant(email: alex, to: legacy)
        addConversationParticipant(email: relay, displayName: "Hide My Email", to: legacy)
        // Captured now: a reverted skip merges the row away, and faulting the
        // deleted object afterwards would crash rather than fail.
        let legacyID = legacy.id
        let legacyRow = MessageBuilder().withId("001").inConversation(legacy).build(in: viewContext)
        legacyRow.chatPreviewText = "Old preview"
        legacyRow.bodyStorageURI = try XCTUnwrap(handler.saveHTML(html, for: "001")).absoluteString
        let record = viewContext.insertTestObject(OutboundSendMutationRecord.self)
        record.id = "retained-not-sent"
        record.createdAt = Date()
        record.conversationId = legacyID
        try viewContext.save()

        let repair = coordinator()
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()

        viewContext.delete(record)
        try viewContext.save()
        let cleanup = cleanupService()
        await cleanup.fixAndMergeIncorrectParticipantHashes(in: stack.newBackgroundContext())
        viewContext.refreshAllObjects()
        XCTAssertEqual(legacyRow.conversation?.id, legacyID, "The merge must wait for the retry")

        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()
        await cleanup.fixAndMergeIncorrectParticipantHashes(in: stack.newBackgroundContext())

        viewContext.refreshAllObjects()
        XCTAssertEqual(legacyRow.conversation?.id, canonical.id)
        XCTAssertEqual(legacyRow.chatPreviewText, "Keep this reply.\n\nBest,\n\nAlex")
        XCTAssertTrue(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        withExtendedLifetime(repair) {}
    }

    // MARK: - Derived with no gate held, applied under it (content-pipeline-cpu#3)

    // Revert-check: running `deriveChatPreviewBatch` inside `performThrowingCleanupSensitiveMutation` in `runChatPreviewPass` (the derivation under the gate, as before 2026-11-29) holds the send's mutation behind the parked derivation; an empty pending set in `applyMainScan` in place of its own read rewrites the row the send now anchors.
    func testCoordinatorDerivesWithNoGateHeld_andASendThatLandsMeanwhileDefersItsConversation() async throws {
        let row = try message("001")
        try viewContext.save()
        let conversationID = try XCTUnwrap(row.conversation?.id)
        let serializer = ConversationRollupMutationSerializer()
        let probe = MidBatchProbe()
        let send = PendingSendRecorder(stack: stack)
        let repair = coordinator(serializer: serializer)
        repair.chatPreviewRepairDidDeriveRow = { probe.didDeriveRow($0) }

        repair.repairPersistedChatPreviews()
        await waitUntil { probe.derivedMessageIDs.count == 1 }
        // The derivation is parked on its row. A cleanup-sensitive mutation, here
        // what an optimistic send's creation writes, must not wait for it.
        let mutation = Task {
            await serializer.performCleanupSensitiveMutation { send.record(conversationID: conversationID) }
        }
        let landed = await waitBriefly { send.didRecord }
        probe.resumeBatch()
        await mutation.value
        await repair.waitForChatPreviewRepairCompletion()

        XCTAssertTrue(landed, "The send's mutation waited for the derivation")
        viewContext.refreshAllObjects()
        XCTAssertEqual(row.chatPreviewText, "Old preview", "The row of a conversation a send now anchors was rewritten")
        let checkpoint = ChatPreviewRepair.Checkpoint.decode(
            flags.string(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey)
        )
        XCTAssertEqual(checkpoint.deferredConversations.map(\.id), [conversationID])
        XCTAssertFalse(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        withExtendedLifetime(repair) {}
    }

    // Revert-check: dropping `message.chatPreviewText == row.seenPreview` from `ChatPreviewRepair.write` overwrites the preview ingest wrote while the batch was derived.
    func testCoordinatorApply_keepsAPreviewWrittenWhileTheBatchWasDerived() async throws {
        let row = try message("001")
        try viewContext.save()
        let probe = MidBatchProbe()
        let repair = coordinator()
        repair.chatPreviewRepairDidDeriveRow = { probe.didDeriveRow($0) }

        repair.repairPersistedChatPreviews()
        await waitUntil { probe.derivedMessageIDs.count == 1 }
        // What a sync's refetch of the row writes, with no gate, while the
        // derivation holds the preview it read.
        row.chatPreviewText = "Written by ingest"
        try viewContext.save()
        probe.resumeBatch()
        await repair.waitForChatPreviewRepairCompletion()

        viewContext.refreshAllObjects()
        XCTAssertEqual(row.chatPreviewText, "Written by ingest")
        XCTAssertTrue(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        withExtendedLifetime(repair) {}
    }

    // MARK: - The cleaned snippet and the list line (2026-12-18)

    // Revert-check: `MessageProcessor.deriveHTMLCleanedSnippet` in `ChatPreviewRepair.derivedText`, or the
    // `writesSnippet` write in `ChatPreviewRepair.write`: the snippets stay as ingest stored them.
    func testBatch_rederivesTheCleanedSnippetFromTheSameHTML_andKeepsItWithoutLocalHTML() async throws {
        let stale = try message("001")
        stale.cleanedSnippet = "Keep this reply. Best, Alex Manager alex@example.com"
        let currentPreview = try message("002")
        // Derived with the row's own sender, as the repair derives it.
        currentPreview.chatPreviewText = try XCTUnwrap(
            MessageProcessor.deriveHTMLChatPreview(from: html, sender: currentPreview.signatureSender)
        )
        currentPreview.cleanedSnippet = "Old snippet"
        let noHTML = try message("003", storedHTML: false)
        noHTML.cleanedSnippet = "Old snippet"
        try viewContext.save()

        let background = stack.newBackgroundContext()
        let batch = try await ChatPreviewRepair(htmlContentHandler: handler).prepareBatch(in: background, after: nil)
        XCTAssertTrue(stack.saveIfNeeded(context: background))

        XCTAssertEqual(batch.changedMessageIDs, ["001", "002"])
        viewContext.refreshAllObjects()
        let derived = try XCTUnwrap(MessageProcessor.deriveHTMLCleanedSnippet(from: html, sender: stale.signatureSender))
        XCTAssertEqual(derived, "Keep this reply. Best, Alex")
        XCTAssertEqual(stale.cleanedSnippet, derived)
        XCTAssertEqual(currentPreview.cleanedSnippet, derived, "A row whose preview is current still gets its snippet")
        XCTAssertEqual(noHTML.cleanedSnippet, "Old snippet")
        XCTAssertEqual(noHTML.chatPreviewText, "Old preview")
    }

    // Revert-check: dropping `message.cleanedSnippet == row.seenCleanedSnippet` from `ChatPreviewRepair.write` overwrites the snippet ingest wrote while the batch was derived.
    func testCoordinatorApply_snippetWrittenDuringDerivation_isKept() async throws {
        let row = try message("001")
        row.cleanedSnippet = "Old snippet"
        try viewContext.save()
        let probe = MidBatchProbe()
        let repair = coordinator()
        repair.chatPreviewRepairDidDeriveRow = { probe.didDeriveRow($0) }

        repair.repairPersistedChatPreviews()
        await waitUntil { probe.derivedMessageIDs.count == 1 }
        row.cleanedSnippet = "Written by ingest"
        try viewContext.save()
        probe.resumeBatch()
        await repair.waitForChatPreviewRepairCompletion()

        viewContext.refreshAllObjects()
        XCTAssertEqual(row.cleanedSnippet, "Written by ingest")
        XCTAssertEqual(
            row.chatPreviewText,
            MessageProcessor.deriveHTMLChatPreview(from: html, sender: row.signatureSender),
            "The preview is set on its own"
        )
        XCTAssertTrue(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        withExtendedLifetime(repair) {}
    }

    // The conversation list shows `Conversation.snippet`, which only a rollup sets, so a row's new
    // snippet reached the list only with the conversation's next message.
    // Revert-check: the `listLineConversationIDs` insert in `ChatPreviewRepair.write` (no line
    // moves); `message.conversationPreviewText == line` in `ListLine.init` (a line a send wrote is
    // replaced). The older row's conversation keeps its newer row's line by the rollup's own rule.
    func testCoordinatorRepair_listLine_followsTheNewestRewrittenRowOnly() async throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let newest = try message("001")
        newest.internalDate = date
        newest.cleanedSnippet = "Old snippet"
        let newestConversation = try XCTUnwrap(newest.conversation)
        newestConversation.snippet = "Old snippet"

        let older = try message("002")
        older.internalDate = date.addingTimeInterval(-60)
        older.cleanedSnippet = "Old snippet"
        let olderConversation = try XCTUnwrap(older.conversation)
        olderConversation.snippet = "Old snippet"
        // Newer, with the same text and no local HTML: the line is its, and the repair leaves it.
        let newerRow = MessageBuilder().withId("009").withDate(date).inConversation(olderConversation).build(in: viewContext)
        newerRow.cleanedSnippet = "Old snippet"

        let sent = try message("003")
        sent.internalDate = date
        sent.cleanedSnippet = "Old snippet"
        let sentConversation = try XCTUnwrap(sent.conversation)
        sentConversation.snippet = "Written by a send"
        try viewContext.save()

        let repair = coordinator()
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()

        viewContext.refreshAllObjects()
        XCTAssertEqual(newest.cleanedSnippet, "Keep this reply. Best, Alex")
        XCTAssertEqual(newestConversation.snippet, "Keep this reply. Best, Alex")
        XCTAssertEqual(olderConversation.snippet, "Old snippet")
        XCTAssertEqual(sentConversation.snippet, "Written by a send")
        withExtendedLifetime(repair) {}
    }

    // The list line is a rollup's, so it is written in the conversation's turn, as a sync's rollup
    // is, never by the apply step on its own under the cleanup-sensitive hold, which shares no key
    // with a turn (code review of PR 758: a sync rollup of a newer message saved between the step's
    // read and its save was overwritten with the older row's text). The batch's save waits for the
    // turn, line and rows together.
    // Revert-check: `rollUpListLinesAndSave` called from `saveChatPreviewBatch` without
    // `performThrowingConversationMutation` (the batch saves, line and all, while another
    // mutation holds the turn).
    // HONEST SCOPE: the revert is seen only if its save has run within the 300 ms the test gives it
    // after the batch's rows were applied; with the turn taken, the assertions hold however long.
    func testCoordinatorRepair_listLineRollup_waitsForTheConversationsTurn() async throws {
        let row = try message("001")
        row.cleanedSnippet = "Old snippet"
        let conversation = try XCTUnwrap(row.conversation)
        conversation.snippet = "Old snippet"
        try viewContext.save()
        let serializer = ConversationRollupMutationSerializer()
        let conversationID = conversation.objectID
        let holderStarted = TestFlag()
        let holderRelease = ChatPreviewRepairGate()
        let holder = Task {
            await serializer.performConversationMutation(conversationIDs: [conversationID]) {
                holderStarted.set()
                await holderRelease.wait()
            }
        }
        await waitUntil { holderStarted.isSet }
        let applied = DerivedRowLog()
        let repair = coordinator(serializer: serializer)
        repair.chatPreviewRepairDidApplyRow = { applied.append($0) }

        repair.repairPersistedChatPreviews()
        await waitUntil { applied.messageIDs == ["001"] }
        try await Task.sleep(nanoseconds: 300_000_000)
        viewContext.refreshAllObjects()
        XCTAssertEqual(row.cleanedSnippet, "Old snippet", "The batch saved while another mutation held the conversation's turn")
        XCTAssertEqual(conversation.snippet, "Old snippet", "The line moved while another mutation held the conversation's turn")

        await holderRelease.open()
        await holder.value
        await repair.waitForChatPreviewRepairCompletion()
        viewContext.refreshAllObjects()
        XCTAssertEqual(row.cleanedSnippet, "Keep this reply. Best, Alex")
        XCTAssertEqual(conversation.snippet, "Keep this reply. Best, Alex")
        withExtendedLifetime(repair) {}
    }

    // A sync can save the conversation's line between the batch's read and its turn (here, the
    // old text again, as a rollup after a label change on the same row writes it). The rollup
    // in the turn reads the store as it is then, so its line is the one saved.
    // Revert-check: the refresh of the context's objects in
    // `ConversationLaunchRepairCoordinator.rollUpListLinesAndSave` (the store-trump save keeps
    // the sync's line).
    func testCoordinatorRepair_lineASyncSavesBeforeTheTurn_isRolledUpAgain() async throws {
        let row = try message("001")
        row.cleanedSnippet = "Old snippet"
        let conversation = try XCTUnwrap(row.conversation)
        conversation.snippet = "Old snippet"
        try viewContext.save()
        let serializer = ConversationRollupMutationSerializer()
        let conversationID = conversation.objectID
        let holderStarted = TestFlag()
        let holderRelease = ChatPreviewRepairGate()
        let holder = Task {
            await serializer.performConversationMutation(conversationIDs: [conversationID]) {
                holderStarted.set()
                await holderRelease.wait()
            }
        }
        await waitUntil { holderStarted.isSet }
        let applied = DerivedRowLog()
        let repair = coordinator(serializer: serializer)
        repair.chatPreviewRepairDidApplyRow = { applied.append($0) }

        repair.repairPersistedChatPreviews()
        await waitUntil { applied.messageIDs == ["001"] }
        let sync = stack.newBackgroundContext()
        try await sync.perform {
            let stored = try XCTUnwrap(try sync.existingObject(with: conversationID) as? Conversation)
            stored.snippet = "Written by a sync"
            try sync.save()
        }
        await holderRelease.open()
        await holder.value
        await repair.waitForChatPreviewRepairCompletion()

        viewContext.refreshAllObjects()
        XCTAssertEqual(row.cleanedSnippet, "Keep this reply. Best, Alex")
        XCTAssertEqual(conversation.snippet, "Keep this reply. Best, Alex")
        withExtendedLifetime(repair) {}
    }

    // A preview or snippet a sync saves on a row between the batch's read and its turn wins over
    // the batch's older derivation, as the batch's compare-and-set would have had it: the refresh
    // before the rollup keeps the batch's change and moves the snapshot the save checks against.
    // Revert-check: the loop that puts back what the store holds since the batch's read, in
    // `ConversationLaunchRepairCoordinator.rollUpListLinesAndSave` (the row takes the batch's text).
    func testCoordinatorRepair_rowTextASyncSavesBeforeTheTurn_isKept() async throws {
        let row = try message("001")
        row.cleanedSnippet = "Old snippet"
        let conversation = try XCTUnwrap(row.conversation)
        conversation.snippet = "Old snippet"
        try viewContext.save()
        let rowID = row.objectID
        let serializer = ConversationRollupMutationSerializer()
        let conversationID = conversation.objectID
        let holderStarted = TestFlag()
        let holderRelease = ChatPreviewRepairGate()
        let holder = Task {
            await serializer.performConversationMutation(conversationIDs: [conversationID]) {
                holderStarted.set()
                await holderRelease.wait()
            }
        }
        await waitUntil { holderStarted.isSet }
        let applied = DerivedRowLog()
        let repair = coordinator(serializer: serializer)
        repair.chatPreviewRepairDidApplyRow = { applied.append($0) }

        repair.repairPersistedChatPreviews()
        await waitUntil { applied.messageIDs == ["001"] }
        let sync = stack.newBackgroundContext()
        try await sync.perform {
            let stored = try XCTUnwrap(try sync.existingObject(with: rowID) as? Message)
            stored.cleanedSnippet = "Written by ingest"
            stored.chatPreviewText = "Written by ingest"
            try sync.save()
        }
        await holderRelease.open()
        await holder.value
        await repair.waitForChatPreviewRepairCompletion()

        viewContext.refreshAllObjects()
        XCTAssertEqual(row.cleanedSnippet, "Written by ingest")
        XCTAssertEqual(row.chatPreviewText, "Written by ingest")
        XCTAssertEqual(conversation.snippet, "Written by ingest")
        withExtendedLifetime(repair) {}
    }

    // `cancel()` stops a batch waiting for a conversation's turn before its save, as it stops the
    // batch's apply: nothing is saved and no checkpoint moves.
    // Revert-check: `performConversationMutation` in place of `performThrowingConversationMutation`
    // in `ConversationLaunchRepairCoordinator.saveChatPreviewBatch` (its operation runs in a task of
    // its own, and the cancelled batch saves once the turn comes free).
    // HONEST SCOPE: the revert is seen only if the batch has queued for the turn within the 300 ms
    // the test gives it after its rows were applied; a cancellation that lands before then is
    // stopped by the check before the save either way.
    func testCoordinatorCancel_whileTheBatchWaitsForATurn_savesNothing() async throws {
        let row = try message("001")
        row.cleanedSnippet = "Old snippet"
        let conversation = try XCTUnwrap(row.conversation)
        conversation.snippet = "Old snippet"
        try viewContext.save()
        let serializer = ConversationRollupMutationSerializer()
        let conversationID = conversation.objectID
        let holderStarted = TestFlag()
        let holderRelease = ChatPreviewRepairGate()
        let holder = Task {
            await serializer.performConversationMutation(conversationIDs: [conversationID]) {
                holderStarted.set()
                await holderRelease.wait()
            }
        }
        await waitUntil { holderStarted.isSet }
        let applied = DerivedRowLog()
        let repair = coordinator(serializer: serializer)
        repair.chatPreviewRepairDidApplyRow = { applied.append($0) }

        repair.repairPersistedChatPreviews()
        // `cancel()` drops the worker from the coordinator's task manager, so the join handle is
        // taken first.
        let worker = Task { await repair.waitForChatPreviewRepairCompletion() }
        await waitUntil { applied.messageIDs == ["001"] }
        try await Task.sleep(nanoseconds: 300_000_000)
        repair.cancel()
        await holderRelease.open()
        await holder.value
        await worker.value

        viewContext.refreshAllObjects()
        XCTAssertEqual(row.cleanedSnippet, "Old snippet")
        XCTAssertEqual(conversation.snippet, "Old snippet")
        XCTAssertNil(flags.string(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey))
        XCTAssertFalse(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        withExtendedLifetime(repair) {}
    }

    // The rows and the list line are one save, so nothing can leave the line behind its row: a
    // launch that ended between two saves, or a second save that failed, left it on the old text
    // for good, because the batch's checkpoint was persisted and its rewritten rows derive nothing
    // again (code review of PR 758).
    // Revert-check: the line rolled up after the hold in a save of its own, as
    // `ConversationLaunchRepairCoordinator` did at a24e6e537 (with every save after the first
    // failing, the row is rewritten and the line is not).
    func testCoordinatorRepair_listLine_isSavedWithItsRow() async throws {
        let row = try message("001")
        row.cleanedSnippet = "Old snippet"
        let conversation = try XCTUnwrap(row.conversation)
        conversation.snippet = "Old snippet"
        try viewContext.save()
        let seam = LockedSaveSeam(stack: stack)
        seam.failSaves(fromAttempt: 2)
        let repair = coordinator(saveSeam: seam)

        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()

        viewContext.refreshAllObjects()
        XCTAssertEqual(row.cleanedSnippet, "Keep this reply. Best, Alex", "Precondition: the batch saved")
        XCTAssertEqual(conversation.snippet, "Keep this reply. Best, Alex")
        withExtendedLifetime(repair) {}
    }

    // A preview the blank backfill fills is a row's list text where the row has no cleaned snippet
    // (`Message.conversationPreviewText` takes it before Gmail's snippet), so that pass notes a
    // list line too.
    // Revert-check: the `listLineConversationIDs` insert in `ChatPreviewRepair.write` (the line
    // stays Gmail's snippet).
    func testCoordinatorBlankBackfill_listLine_followsTheFilledPreview() async throws {
        let sent = try blankMessage("001", storedHTML: false)
        sent.isFromMe = true
        sent.bodyText = "Sent body text."
        sent.snippet = "Gmail's snippet"
        let conversation = try XCTUnwrap(sent.conversation)
        conversation.snippet = "Gmail's snippet"
        try viewContext.save()
        let repair = coordinator()

        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()

        viewContext.refreshAllObjects()
        XCTAssertNotNil(sent.chatPreviewText, "Precondition: the backfill filled the preview")
        XCTAssertNotEqual(conversation.snippet, "Gmail's snippet")
        XCTAssertEqual(conversation.snippet, sent.conversationPreviewText)
        withExtendedLifetime(repair) {}
    }

    // Revert-check: the `isAccountGenerationCurrent` guard in `ChatPreviewRepair.derivedRow` advances the checkpoint past the row whose read the closed boundary refused.
    func testCoordinatorRepair_htmlBoundaryClosedMidBatch_advancesNothing_andDerivesOnceReopened() async throws {
        let rows = try ["001", "002"].map { try message($0) }
        try viewContext.save()
        let probe = MidBatchProbe()
        let repair = coordinator()
        repair.chatPreviewRepairDidDeriveRow = { probe.didDeriveRow($0) }

        repair.repairPersistedChatPreviews()
        await waitUntil { probe.derivedMessageIDs.count == 1 }
        // The boundary closes between the batch's two reads, as a sign-out's
        // teardown or a failed reopen closes it.
        handler.closeAccountWork()
        probe.resumeBatch()
        await repair.waitForChatPreviewRepairCompletion()

        viewContext.refreshAllObjects()
        XCTAssertEqual(rows.map(\.chatPreviewText), ["Old preview", "Old preview"])
        XCTAssertNil(flags.string(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey))
        XCTAssertFalse(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))

        try handler.reopenAccountWork()
        repair.chatPreviewRepairDidDeriveRow = nil
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()
        viewContext.refreshAllObjects()
        XCTAssertEqual(rows.map(\.chatPreviewText), ["Keep this reply.\n\nBest,\n\nAlex", "Keep this reply.\n\nBest,\n\nAlex"])
        XCTAssertTrue(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        withExtendedLifetime(repair) {}
    }

    // Revert-check: dropping `row.wasDeferred ||` from the deferral in `ChatPreviewRepair.applyMainScan` passes the row the derive step skipped for a send that cleared before the apply: the scan moves past it, nothing defers it, and it keeps its old preview for good while the pass latches.
    func testCoordinatorMainScan_aSendThatClearsWhileTheBatchIsDerived_stillHasItsRowRepaired() async throws {
        let pendingRow = try message("001")
        let other = try message("002")
        try viewContext.save()
        let conversationID = try XCTUnwrap(pendingRow.conversation?.id)
        let send = PendingSendRecorder(stack: stack)
        send.record(conversationID: conversationID)
        XCTAssertTrue(send.didRecord, "Precondition: the send is pending")
        let probe = MidBatchProbe()
        let repair = coordinator()
        repair.chatPreviewRepairDidDeriveRow = { probe.didDeriveRow($0) }

        repair.repairPersistedChatPreviews()
        // "001" was deferred without a derivation; the batch is parked on "002".
        await waitUntil { probe.derivedMessageIDs.count == 1 }
        XCTAssertEqual(probe.derivedMessageIDs, ["002"])
        send.clear(conversationID: conversationID)
        probe.resumeBatch()
        await repair.waitForChatPreviewRepairCompletion()

        // The apply step deferred "001"'s conversation, and the retry sweep that
        // followed the scan, with the send gone, derived it.
        viewContext.refreshAllObjects()
        XCTAssertEqual(pendingRow.chatPreviewText, "Keep this reply.\n\nBest,\n\nAlex")
        XCTAssertEqual(other.chatPreviewText, "Keep this reply.\n\nBest,\n\nAlex")
        XCTAssertTrue(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        withExtendedLifetime(repair) {}
    }

    // Revert-check: an empty pending set in place of the read in `ChatPreviewRepair.applyDeferredRetry` rewrites the row of the conversation a send anchors since the batch was derived, and drops its entry from the deferred list.
    func testCoordinatorRetry_aSendThatLandsWhileTheBatchIsDerived_leavesTheConversationDeferred() async throws {
        let row = try message("001")
        try viewContext.save()
        let conversation = try XCTUnwrap(row.conversation)
        let conversationID = conversation.id
        flags.setString(
            ChatPreviewRepair.Checkpoint(
                deferredConversations: [ChatPreviewRepair.DeferredConversation(conversation)],
                isMainScanComplete: true
            ).encoded,
            forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey
        )
        let send = PendingSendRecorder(stack: stack)
        let probe = MidBatchProbe()
        let repair = coordinator()
        repair.chatPreviewRepairDidDeriveRow = { probe.didDeriveRow($0) }

        repair.repairPersistedChatPreviews()
        // The retry sweep found no send and derived the row; it is parked there.
        await waitUntil { probe.derivedMessageIDs.count == 1 }
        send.record(conversationID: conversationID)
        XCTAssertTrue(send.didRecord, "Precondition: the send landed")
        probe.resumeBatch()
        await repair.waitForChatPreviewRepairCompletion()

        viewContext.refreshAllObjects()
        XCTAssertEqual(row.chatPreviewText, "Old preview", "The row of a conversation a send now anchors was rewritten")
        let checkpoint = ChatPreviewRepair.Checkpoint.decode(
            flags.string(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey)
        )
        XCTAssertEqual(checkpoint.deferredConversations.map(\.id), [conversationID])
        XCTAssertFalse(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        withExtendedLifetime(repair) {}
    }

    // Revert-check: dropping the check of the row's current conversation from the `.rows` case of `ChatPreviewRepair.applyDeferredRetry` rewrites a row that moved into a conversation a send anchors while the batch was derived.
    func testCoordinatorRetry_aRowMovedIntoAPendingConversationWhileDerived_isNotRewritten() async throws {
        let row = try message("001")
        let pendingHome = try message("900")
        try viewContext.save()
        let retried = try XCTUnwrap(row.conversation)
        let pendingConversation = try XCTUnwrap(pendingHome.conversation)
        flags.setString(
            ChatPreviewRepair.Checkpoint(
                deferredConversations: [ChatPreviewRepair.DeferredConversation(retried)],
                isMainScanComplete: true
            ).encoded,
            forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey
        )
        let send = PendingSendRecorder(stack: stack)
        send.record(conversationID: pendingConversation.id)
        let probe = MidBatchProbe()
        let repair = coordinator()
        repair.chatPreviewRepairDidDeriveRow = { probe.didDeriveRow($0) }

        repair.repairPersistedChatPreviews()
        await waitUntil { probe.derivedMessageIDs.count == 1 }
        // What a sync's re-home does: the row now belongs to the pending conversation.
        row.conversation = pendingConversation
        try viewContext.save()
        probe.resumeBatch()
        await repair.waitForChatPreviewRepairCompletion()

        viewContext.refreshAllObjects()
        XCTAssertEqual(row.chatPreviewText, "Old preview", "A row of a conversation a send anchors was rewritten")
        let checkpoint = ChatPreviewRepair.Checkpoint.decode(
            flags.string(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey)
        )
        XCTAssertEqual(checkpoint.deferredConversations.map(\.id), [retried.id], "The entry stays deferred")
        withExtendedLifetime(repair) {}
    }

    /// Polls `condition` for up to `seconds`; true once it holds. For a positive the test
    /// must see before it releases something that would make it true anyway.
    private func waitBriefly(
        seconds: TimeInterval = 10,
        _ condition: @escaping @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { return false }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return true
    }

    // MARK: - A batch refused once a transition starts (concurrency-model#2)

    // Revert-check: `await accountWorkCoordinator.isActiveRun(lease)` in place of `batchMayWrite(lease, for: request)` at the start of `applyAndSaveChatPreviewBatch` applies the batch that was queued on the gate when the transition began (its save is still refused, by the check before it).
    // HONEST SCOPE: the derive step runs before the gate and is not what this pins; a
    // transition that lands between a lease and its derivation is refused by the derive
    // step's own check, which no test here reaches. The repair's lease is taken and its
    // apply queued on the gate within the 300 ms the test gives it after its sync wait; the
    // precondition below fails, rather than passing for the wrong reason, if it was not.
    func testCoordinatorBatchQueuedOnTheGate_whenATransitionBegins_appliesNothingAndLetsItFinish() async throws {
        let row = try message("001")
        try viewContext.save()
        let serializer = ConversationRollupMutationSerializer()
        let holderStarted = TestFlag()
        let holderRelease = ChatPreviewRepairGate()
        let holder = Task {
            await serializer.performCleanupSensitiveMutation {
                holderStarted.set()
                await holderRelease.wait()
            }
        }
        await waitUntil { holderStarted.isSet }
        let applied = DerivedRowLog()
        let repair = coordinator(serializer: serializer)
        repair.chatPreviewRepairDidApplyRow = { applied.append($0) }

        repair.repairPersistedChatPreviews()
        await waitUntil { self.syncWaiter.waitForCurrentSyncToCompleteCalls == 1 }
        try await Task.sleep(nanoseconds: 300_000_000)
        let quiesced = TestFlag()
        let accountWork: SyncRunCoordinator = self.accountWork
        let quiescence = Task {
            await accountWork.beginQuiescence()
            quiesced.set()
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(quiesced.isSet, "Precondition: the repair's lease is held, its apply queued on the gate")

        await holderRelease.open()
        await holder.value
        await waitUntil { quiesced.isSet }
        await quiescence.value
        await repair.waitForChatPreviewRepairCompletion()
        await accountWork.endQuiescence()

        XCTAssertEqual(applied.messageIDs, [], "The queued batch applied rows after the transition began")
        viewContext.refreshAllObjects()
        XCTAssertEqual(row.chatPreviewText, "Old preview")
        XCTAssertNil(flags.string(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey))
        XCTAssertFalse(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        withExtendedLifetime(repair) {}
    }

    // Revert-check: `await accountWorkCoordinator.isActiveRun(lease)` in place of `batchMayWrite(lease, for: request)` before the save in `applyAndSaveChatPreviewBatch` saves and checkpoints the batch the transition overtook.
    func testCoordinatorBatch_transitionBetweenItsApplyAndItsSave_savesNothing_andARerunRepairs() async throws {
        let row = try message("001")
        try viewContext.save()
        // Parks the apply step after its row, inside the gate, before the save.
        let probe = MidBatchProbe()
        let repair = coordinator()
        repair.chatPreviewRepairDidApplyRow = { probe.didDeriveRow($0) }

        repair.repairPersistedChatPreviews()
        await waitUntil { probe.derivedMessageIDs.count == 1 }
        let quiesced = TestFlag()
        let accountWork: SyncRunCoordinator = self.accountWork
        let quiescence = Task {
            await accountWork.beginQuiescence()
            quiesced.set()
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(quiesced.isSet, "Precondition: quiescence waits for the batch's lease")

        probe.resumeBatch()
        await waitUntil { quiesced.isSet }
        await quiescence.value
        await repair.waitForChatPreviewRepairCompletion()
        await accountWork.endQuiescence()

        viewContext.refreshAllObjects()
        XCTAssertEqual(row.chatPreviewText, "Old preview", "The batch saved after the transition began")
        XCTAssertNil(flags.string(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey))
        XCTAssertFalse(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))

        // Nothing was advanced, so the next run (the next account's) repairs the row.
        repair.chatPreviewRepairDidApplyRow = nil
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()
        viewContext.refreshAllObjects()
        XCTAssertEqual(row.chatPreviewText, "Keep this reply.\n\nBest,\n\nAlex")
        XCTAssertTrue(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        withExtendedLifetime(repair) {}
    }

    // MARK: - Stopped under Low Power Mode or heat (startup-lifecycle#5)

    // Revert-check: dropping `!stopsForDeviceState(.mailboxWalk)` from the guard in `runChatPreviewPass` runs both passes under Low Power Mode.
    func testCoordinatorRepair_lowPowerMode_stopsBeforeAnyLease_latchesNothing_andResumesOnceItIsOff() async throws {
        let row = try message("001")
        try viewContext.save()
        deviceState.setLowPowerMode(true)
        let repair = coordinator()

        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()

        XCTAssertGreaterThan(deviceState.askCount, 0, "Precondition: the pass asked")
        viewContext.refreshAllObjects()
        XCTAssertEqual(row.chatPreviewText, "Old preview")
        XCTAssertNil(flags.string(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey))
        XCTAssertFalse(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        XCTAssertFalse(flags.bool(forKey: ConversationLaunchRepairCoordinator.blankChatPreviewBackfillMigrationKey))

        deviceState.setLowPowerMode(false)
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()
        viewContext.refreshAllObjects()
        XCTAssertEqual(row.chatPreviewText, "Keep this reply.\n\nBest,\n\nAlex")
        XCTAssertTrue(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        withExtendedLifetime(repair) {}
    }

    // Revert-check: empty derivations never replace a non-empty saved preview.
    func testEmptyHTMLPreservesSavedPreview() async throws {
        let empty = try message("001")
        empty.bodyStorageURI = try XCTUnwrap(handler.saveHTML("<div></div>", for: "001")).absoluteString
        try viewContext.save()
        let background = stack.newBackgroundContext()
        let batch = try await ChatPreviewRepair(htmlContentHandler: handler).prepareBatch(in: background, after: nil)
        XCTAssertTrue(batch.changedMessageIDs.isEmpty)
        XCTAssertEqual(batch.lastMessageID, "001")
        XCTAssertEqual(empty.chatPreviewText, "Old preview")
    }

    // Revert-check: checkpoints are only persisted after a successful save; failed work stays rerunnable.
    func testFailedSaveDoesNotAdvanceCursorAndNextCoordinatorResumes() async throws {
        let received = try message("001")
        try viewContext.save()
        // The save is made off the main actor, so the failing seam is a locked
        // type rather than a closure of this suite, which would be the main actor's.
        let failingSave = LockedSaveSeam(stack: stack)
        failingSave.failSaves(fromAttempt: 1)
        let failing = coordinator(saveSeam: failingSave)
        failing.repairPersistedChatPreviews()
        await failing.waitForChatPreviewRepairCompletion()
        XCTAssertGreaterThan(failingSave.attemptCount, 0)
        viewContext.refreshAllObjects()
        XCTAssertEqual(received.chatPreviewText, "Old preview")
        XCTAssertNil(flags.string(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey))
        XCTAssertFalse(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))

        let resumed = coordinator()
        resumed.repairPersistedChatPreviews()
        await resumed.waitForChatPreviewRepairCompletion()
        XCTAssertTrue(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        viewContext.refreshAllObjects()
        XCTAssertEqual(received.chatPreviewText, "Keep this reply.\n\nBest,\n\nAlex")
        XCTAssertNil(flags.string(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey))
        withExtendedLifetime((failing, resumed)) {}
    }

    // Revert-check: `storage.saveIfNeeded(context)` for `saveOffMainActor` at the batch's save in `applyAndSaveChatPreviewBatch` fails the main-thread count; moving `persistChatPreviewCheckpoint` out of the gate, to after `performThrowingCleanupSensitiveMutation` returns in `runChatPreviewPass`, has the mutation queued behind the batch read no checkpoint.
    // HONEST SCOPE: under that second revert the queued mutation and the coordinator's write
    // after the gate race, so the failure is not guaranteed; it failed in 13 of 13 runs on the
    // iOS 27.0 simulator. With the checkpoint written inside the gate there is no race.
    func testBatchSave_isOffMain_andItsCheckpointIsWrittenBeforeTheGateIsReleased() async throws {
        // One row more than a batch, so the first batch leaves a checkpoint.
        for index in 1...(ConversationLaunchRepairCoordinator.chatPreviewRepairBatchSize + 1) {
            _ = try message(String(format: "%03d", index))
        }
        try viewContext.save()
        let serializer = ConversationRollupMutationSerializer()
        let seam = LockedSaveSeam(stack: stack)
        let probe = CheckpointOrderProbe(
            flags: flags,
            serializer: serializer,
            key: ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey
        )
        seam.setBeforeSave { probe.observeFirstSave() }
        let repair = coordinator(saveSeam: seam, serializer: serializer)

        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()
        await waitUntil { probe.queuedMutationReading != nil }

        XCTAssertEqual(seam.mainThreadAttemptCount, 0, "A batch was saved on the main thread")
        XCTAssertEqual(probe.saveReading, .some(nil), "A checkpoint was written before the first batch's save")
        XCTAssertNotNil(
            probe.queuedMutationReading.flatMap { $0 },
            "The mutation queued behind the first batch ran before that batch's checkpoint was written"
        )
        XCTAssertTrue(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        withExtendedLifetime(repair) {}
    }

    // Revert-check: a persisted cursor survives coordinator recreation and completed versions are skipped.
    func testSavedCursorResumesAndCompletedVersionDoesNotRunAgain() async throws {
        let alreadyProcessed = try message("001")
        let next = try message("002")
        try viewContext.save()
        flags.setString(ChatPreviewRepair.Checkpoint(afterMessageID: "001").encoded,
                        forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey)
        let repair = coordinator()
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()
        XCTAssertTrue(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        viewContext.refreshAllObjects()
        XCTAssertEqual(alreadyProcessed.chatPreviewText, "Old preview")
        XCTAssertEqual(next.chatPreviewText, "Keep this reply.\n\nBest,\n\nAlex")
        let previousWaits = syncWaiter.waitForCurrentSyncToCompleteCalls
        coordinator().repairPersistedChatPreviews()
        XCTAssertEqual(syncWaiter.waitForCurrentSyncToCompleteCalls, previousWaits)
        withExtendedLifetime(repair) {}
    }

    // Revert-check: a sync-idle signal cannot be lost before the repair starts waiting.
    func testRepairContinuesWhenSyncGateOpensBeforeWaitStarts() async throws {
        let received = try message("001")
        try viewContext.save()
        let gate = ChatPreviewRepairGate()
        syncWaiter.onWaitForCurrentSyncToComplete = { await gate.wait() }
        let repair = coordinator()

        await gate.open()
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()
        XCTAssertTrue(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        viewContext.refreshAllObjects()
        XCTAssertEqual(received.chatPreviewText, "Keep this reply.\n\nBest,\n\nAlex")

        withExtendedLifetime(repair) {}
    }

    // Revert-check: a request captured before account teardown cannot acquire a lease in the next account.
    func testAccountTransitionWhileWaitingDoesNotWriteOrMarkCompletion() async throws {
        let received = try message("001")
        try viewContext.save()
        let gate = ChatPreviewRepairGate()
        syncWaiter.onWaitForCurrentSyncToComplete = { await gate.wait() }
        let repair = coordinator()
        repair.repairPersistedChatPreviews()
        await waitUntil { self.syncWaiter.waitForCurrentSyncToCompleteCalls == 1 }
        await accountWork.beginQuiescence()
        await accountWork.endQuiescence()
        await gate.open()
        // Join the original worker before checking account isolation so the
        // later retry cannot hide an unsafe write or completion marker.
        await repair.waitForChatPreviewRepairCompletion()
        viewContext.refreshAllObjects()
        XCTAssertEqual(received.chatPreviewText, "Old preview")
        XCTAssertFalse(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        syncWaiter.onWaitForCurrentSyncToComplete = nil
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()
        XCTAssertTrue(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        viewContext.refreshAllObjects()
        XCTAssertEqual(received.chatPreviewText, "Keep this reply.\n\nBest,\n\nAlex")
        withExtendedLifetime(repair) {}
    }

    // Revert-check: `ChatPreviewRepair.backfilledPreview` — the forwarded-subject
    // guard, the received-without-HTML guard, and the outgoing body preference.
    // Each stored preview must equal the text the bubble already displayed, and
    // the bubble must not change after the backfill.
    func testBlankBackfillStoresTheTextTheBubbleAlreadyShows() async throws {
        let receivedIDOnlyHTML = try blankMessage("001", storedHTML: true, setsBodyStorageURI: false)
        let receivedWithoutHTML = try blankMessage("002", storedHTML: false)
        receivedWithoutHTML.bodyText = "Plain received body."
        let sentWithHTML = try blankMessage("003")
        sentWithHTML.isFromMe = true
        let sentWithoutHTML = try blankMessage("004", storedHTML: false)
        sentWithoutHTML.isFromMe = true
        sentWithoutHTML.bodyText = "Sent body text.\n\nThanks,\nMe"
        let sentRicherBody = try blankMessage("005", storedHTML: false)
        sentRicherBody.isFromMe = true
        sentRicherBody.bodyStorageURI = try XCTUnwrap(
            handler.saveHTML("<div>Short</div>", for: "005")
        ).absoluteString
        sentRicherBody.bodyText = "Short and then a much longer tail that the HTML lost."
        let forwarded = try blankMessage("006")
        forwarded.subject = "Fwd: Quarterly numbers"
        let whitespacePreview = try blankMessage("007")
        whitespacePreview.chatPreviewText = " \n "
        let newsletterFallbackBody = try blankMessage("008")
        newsletterFallbackBody.bodyText = """
        View in Browser
        https://example.com/view

        Unsubscribe
        https://example.com/unsubscribe
        """
        let trustedTransactionalSender = try blankMessage("009")
        trustedTransactionalSender.senderEmail = "noreply@members.ebay.com"
        try viewContext.save()

        let allFixtures = [
            receivedIDOnlyHTML, receivedWithoutHTML, sentWithHTML, sentWithoutHTML,
            sentRicherBody, forwarded, whitespacePreview, newsletterFallbackBody,
            trustedTransactionalSender
        ]
        var bubbleTextBefore: [String: String?] = [:]
        for message in allFixtures {
            bubbleTextBefore[message.id] = await bubbleText(for: message)
        }

        try await drainBackfill()
        viewContext.refreshAllObjects()

        // Filled: the stored preview is exactly what the bubble showed.
        for message in [receivedIDOnlyHTML, sentWithHTML, sentWithoutHTML, whitespacePreview] {
            let before = try XCTUnwrap(bubbleTextBefore[message.id] ?? nil, "Fixture \(message.id) had no bubble text")
            XCTAssertEqual(message.chatPreviewText, before, "Backfilled preview for \(message.id)")
        }
        // Revert-check: the richer-body comparison in `backfilledPreview`. The
        // loader no longer runs it, so this row is the one case where the
        // backfill stores something BETTER than the bubble showed — the fuller
        // authored body that nothing can recover once a preview is stored.
        XCTAssertEqual(
            sentRicherBody.chatPreviewText,
            "Short and then a much longer tail that the HTML lost.",
            "The backfill must migrate the richer authored body"
        )
        XCTAssertEqual(bubbleTextBefore[sentRicherBody.id] ?? nil, "Short", "Precondition: the loader alone derives only the HTML text")

        // Skipped: the loader still owns these rows.
        XCTAssertNil(receivedWithoutHTML.chatPreviewText, "Received rows without local HTML can still recover over the network")
        XCTAssertNil(forwarded.chatPreviewText, "A stored preview would replace the forwarded lead-in")
        XCTAssertNil(
            newsletterFallbackBody.chatPreviewText,
            "A newsletter-fallback body can still be replaced by recovered HTML"
        )
        XCTAssertNil(
            trustedTransactionalSender.chatPreviewText,
            "Trusted transactional senders can still recover HTML"
        )

        // The bubble is unchanged for every row, except the richer-body row,
        // whose bubble improves to the migrated text.
        for message in allFixtures where message.id != sentRicherBody.id {
            let after = await bubbleText(for: message)
            XCTAssertEqual(after, bubbleTextBefore[message.id] ?? nil, "Bubble text changed for \(message.id)")
        }
        let richerAfter = await bubbleText(for: sentRicherBody)
        XCTAssertEqual(richerAfter, "Short and then a much longer tail that the HTML lost.")
    }

    // Revert-check: `.receivedHTMLRederivation` must select every received row,
    // not just `bodyStorageURI` ones. Recovery stores HTML under the message ID
    // alone, and the backfill persists those rows' previews — so a derivation
    // change that skipped them would strand them on the old derivation forever.
    func testRederivationReachesReceivedRowsWithHTMLStoredByMessageIDOnly() async throws {
        let idOnlyHTML = try message("001", storedHTML: false)
        _ = try XCTUnwrap(handler.saveHTML(html, for: "001"))
        let plainTextOnly = try message("002", storedHTML: false)
        try viewContext.save()

        let background = stack.newBackgroundContext()
        let batch = try await ChatPreviewRepair(htmlContentHandler: handler).prepareBatch(in: background, after: nil)
        XCTAssertEqual(batch.changedMessageIDs, ["001"])
        XCTAssertTrue(stack.saveIfNeeded(context: background))

        viewContext.refreshAllObjects()
        XCTAssertEqual(idOnlyHTML.chatPreviewText, "Keep this reply.\n\nBest,\n\nAlex")
        XCTAssertEqual(plainTextOnly.chatPreviewText, "Old preview", "No local HTML derives nothing")
    }

    // Revert-check: the per-pass loop in `repairPersistedChatPreviews` — a pass
    // that stops early must not block the next one. A retained failed send
    // defers its conversation indefinitely, so gating the backfill on the
    // re-derivation pass completing would strand every blank row.
    func testCoordinatorBackfillCompletesWhileRederivationDefers() async throws {
        let deferredByPendingSend = try message("001")
        let record = viewContext.insertTestObject(OutboundSendMutationRecord.self)
        record.id = "pending-send"
        record.createdAt = Date()
        record.conversationId = deferredByPendingSend.conversation?.id
        let blankSent = try blankMessage("002", storedHTML: false)
        blankSent.isFromMe = true
        blankSent.bodyText = "Sent body text."
        try viewContext.save()

        let repair = coordinator()
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()

        viewContext.refreshAllObjects()
        XCTAssertFalse(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        XCTAssertTrue(flags.bool(forKey: ConversationLaunchRepairCoordinator.blankChatPreviewBackfillMigrationKey))
        XCTAssertEqual(deferredByPendingSend.chatPreviewText, "Old preview")
        XCTAssertEqual(blankSent.chatPreviewText, "Sent body text.")
        withExtendedLifetime(repair) {}
    }

    // Revert-check: the backfill runs under the same pending-send deferral as
    // the re-derivation pass, so an in-flight send's conversation is untouched
    // and the pass stays incomplete until the record clears.
    func testBlankBackfillDefersPendingSendConversations() async throws {
        let blank = try blankMessage("001", storedHTML: false)
        blank.isFromMe = true
        blank.bodyText = "Sent body text."
        let record = viewContext.insertTestObject(OutboundSendMutationRecord.self)
        record.id = "pending-send"
        record.createdAt = Date()
        record.conversationId = blank.conversation?.id
        try viewContext.save()

        let repair = coordinator()
        repair.repairPersistedChatPreviews()
        await repair.waitForChatPreviewRepairCompletion()

        viewContext.refreshAllObjects()
        XCTAssertNil(blank.chatPreviewText)
        XCTAssertFalse(flags.bool(forKey: ConversationLaunchRepairCoordinator.blankChatPreviewBackfillMigrationKey))
        withExtendedLifetime(repair) {}
    }

    // Revert-check: `cancellation.check()` in the row loop of
    // `ChatPreviewRepair.deriveMainScanBatch`, and the `withTaskCancellationHandler`
    // in `ChatPreviewRepair.performBatch` that sets the flag it reads. A
    // `Task.checkCancellation()` in that loop never throws (`context.perform`
    // runs its block with no current task), so the batch derives "002" and
    // "003" under the caller's lease and returns.
    func testPrepareBatch_cancellationLandsMidBatch_stopsDerivingFurtherRows() async throws {
        for id in ["001", "002", "003"] { _ = try message(id) }
        try viewContext.save()
        let probe = MidBatchProbe()
        let repair = makeRepair(parkingOn: probe)
        let background = stack.newBackgroundContext()

        let task = Task { try await repair.prepareBatch(in: background, after: nil, limit: 3) }
        await cancelAfterFirstDerivedRow(task, parkedOn: probe)

        await assertThrowsCancellation(task)
        XCTAssertEqual(probe.derivedMessageIDs, ["001"])
        let rewritten = await rewrittenMessageIDs(in: background)
        // The derive step writes nothing, and the apply step never runs for a
        // cancelled derivation, so not even the row derived first is rewritten.
        XCTAssertEqual(rewritten, [], "A batch cancelled while it derived wrote a row")
    }

    // Revert-check: `cancellation.check()` in the row loop of
    // `ChatPreviewRepair.deriveDeferredRetryBatch`. The conversation is the
    // only deferred one, so nothing but that row check can stop the batch
    // before it derives "002" and "003".
    func testDeferredRetry_cancellationLandsMidBatch_stopsDerivingFurtherRows() async throws {
        let cleared = ConversationBuilder().build(in: viewContext)
        for id in ["001", "002", "003"] { try storedRow(id, in: cleared) }
        try viewContext.save()
        let probe = MidBatchProbe()
        let repair = makeRepair(parkingOn: probe)
        let background = stack.newBackgroundContext()
        let deferred = [ChatPreviewRepair.DeferredConversation(id: cleared.id)]

        let task = Task {
            try await repair.prepareDeferredRetryBatch(in: background, deferredConversations: deferred, after: nil)
        }
        await cancelAfterFirstDerivedRow(task, parkedOn: probe)

        await assertThrowsCancellation(task)
        XCTAssertEqual(probe.derivedMessageIDs, ["001"])
        let rewritten = await rewrittenMessageIDs(in: background)
        // The derive step writes nothing, and the apply step never runs for a
        // cancelled derivation, so not even the row derived first is rewritten.
        XCTAssertEqual(rewritten, [], "A batch cancelled while it derived wrote a row")
    }

    // Revert-check: the per-conversation `cancellation.check()` in
    // `ChatPreviewRepair.prepareDeferredRetryBatch`. The conversation after
    // the cancellation is gone, so it has no row for the row check to stop
    // at: without the per-conversation check the sweep examines it and
    // returns a drained batch. The fixed IDs order the cleared conversation
    // first.
    func testDeferredRetry_cancellationLandsBetweenConversations_stopsExaminingLaterConversations() async throws {
        let cleared = ConversationBuilder()
            .withId(try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001")))
            .build(in: viewContext)
        try storedRow("001", in: cleared)
        try viewContext.save()
        let vanished = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000002"))
        let probe = MidBatchProbe()
        let repair = makeRepair(parkingOn: probe)
        let background = stack.newBackgroundContext()
        let deferred = [
            ChatPreviewRepair.DeferredConversation(id: cleared.id),
            ChatPreviewRepair.DeferredConversation(id: vanished)
        ]

        let task = Task {
            try await repair.prepareDeferredRetryBatch(in: background, deferredConversations: deferred, after: nil)
        }
        await cancelAfterFirstDerivedRow(task, parkedOn: probe)

        await assertThrowsCancellation(task)
        XCTAssertEqual(probe.derivedMessageIDs, ["001"])
    }

    // Revert-check: the entry `cancellation.check()` in
    // `ChatPreviewRepair.performBatch` (main scan: no row is left after
    // "001", so there is no row check to stop the batch and it returns
    // drained), and `prepareLegacyDeferredMigrationBatch` running through
    // `performBatch` at all.
    // HONEST SCOPE: the legacy migration's per-chunk check is not pinned on
    // its own. No seam fires between lookup chunks, and the entry check stops
    // an already-cancelled caller before the first chunk.
    func testPrepareBatch_callerAlreadyCancelled_throwsWithoutRunning() async throws {
        _ = try message("001")
        try viewContext.save()
        let repair = ChatPreviewRepair(htmlContentHandler: handler)
        let background = stack.newBackgroundContext()

        await assertThrowsCancellation(Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await repair.prepareBatch(in: background, after: "001")
        })
        await assertThrowsCancellation(Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await repair.prepareLegacyDeferredMigrationBatch(
                in: background,
                legacyDeferredMessageIDs: ["001"]
            )
        })
    }

    // Revert-check: the cancellation handler in `ChatPreviewRepair.performBatch`
    // (`cancellation.cancel()` in its `onCancel`). The derive step runs on the
    // context's queue, where `Task.isCancelled` is always false, so without it
    // the batch derives "002" and "003" after `cancel()`.
    // HONEST SCOPE: since the derive step left the gate (content-pipeline-cpu#3),
    // the throwing gate's part (`performThrowingCleanupSensitiveMutation` in
    // `runChatPreviewPass`, which lets `cancel()` reach an apply step) is not
    // pinned here: the coordinator's `Task.isCancelled` guards stop a cancelled
    // batch before its apply either way. Nor is the `catch is CancellationError`
    // in `deriveChatPreviewBatch`: without it the generic catch returns nil the
    // same way and differs only by logging an error, which no test can observe.
    func testCoordinatorCancel_landsMidBatch_stopsDerivingAndSavesNothing() async throws {
        let rows = try ["001", "002", "003"].map { try message($0) }
        try viewContext.save()
        let probe = MidBatchProbe()
        let repair = coordinator()
        repair.chatPreviewRepairDidDeriveRow = { probe.didDeriveRow($0) }

        repair.repairPersistedChatPreviews()
        // `cancel()` drops the worker from the coordinator's task manager, so
        // the join handle is taken first: this task reads the worker on its
        // first main-actor turn, which the wait below yields to before any
        // row can be derived.
        let worker = Task { await repair.waitForChatPreviewRepairCompletion() }
        await waitUntil { probe.derivedMessageIDs.count == 1 }
        repair.cancel()
        probe.resumeBatch()
        await worker.value

        XCTAssertEqual(probe.derivedMessageIDs, ["001"])
        viewContext.refreshAllObjects()
        XCTAssertEqual(rows.map(\.chatPreviewText), ["Old preview", "Old preview", "Old preview"])
        XCTAssertNil(flags.string(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey))
        XCTAssertFalse(flags.bool(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairMigrationKey))
        withExtendedLifetime(repair) {}
    }

    private func makeRepair(parkingOn probe: MidBatchProbe) -> ChatPreviewRepair {
        var repair = ChatPreviewRepair(htmlContentHandler: handler)
        repair.didDeriveRow = { probe.didDeriveRow($0) }
        return repair
    }

    /// Cancels `task` while its batch is parked on `probe` after its first
    /// derived row, then lets the batch run on. `Task.cancel()` runs the
    /// task's cancellation handlers before it returns, so the batch resumes
    /// with the cancellation already delivered.
    private func cancelAfterFirstDerivedRow<Value>(
        _ task: Task<Value, Error>,
        parkedOn probe: MidBatchProbe
    ) async {
        await waitUntil { probe.derivedMessageIDs.count == 1 }
        task.cancel()
        probe.resumeBatch()
    }

    private func assertThrowsCancellation<Value>(
        _ task: Task<Value, Error>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await task.value
            XCTFail("A cancelled batch must throw instead of returning", file: file, line: line)
        } catch {
            XCTAssertTrue(error is CancellationError, "Unexpected error: \(error)", file: file, line: line)
        }
    }

    /// The rows a batch had rewritten in `context` when it stopped.
    private func rewrittenMessageIDs(in context: NSManagedObjectContext) async -> [String] {
        await context.perform {
            context.updatedObjects.compactMap { ($0 as? Message)?.id }.sorted()
        }
    }

    private func storedRow(_ id: String, in conversation: Conversation) throws {
        let row = MessageBuilder().withId(id).inConversation(conversation).build(in: viewContext)
        row.chatPreviewText = "Old preview"
        row.bodyStorageURI = try XCTUnwrap(handler.saveHTML(html, for: id)).absoluteString
    }

    private func drainBackfill() async throws {
        let repair = ChatPreviewRepair(htmlContentHandler: handler, pass: .blankPreviewBackfill)
        let background = stack.newBackgroundContext()
        var cursor: String?
        while true {
            let batch = try await repair.prepareBatch(in: background, after: cursor)
            XCTAssertTrue(stack.saveIfNeeded(context: background))
            if batch.didDrain { return }
            cursor = batch.lastMessageID
        }
    }

    private func bubbleText(for message: Message) async -> String? {
        let recovery = NoHTMLRecoverer()
        let loader = MessageBubbleLoader(
            contactsResolver: NoContactsResolver(),
            htmlContentHandler: handler,
            htmlContentLoader: HTMLContentLoader(contentHandler: handler, recoveryService: recovery),
            htmlContentRecoveryService: recovery,
            htmlAnalysisCache: MessageBubbleHTMLAnalysisCache(),
            renderedMessageCache: RenderedMessageCache()
        )
        let request = ChatMessageRowModelMapper.map(message).makeContentRequest()
        return await loader.loadContent(from: request).fullTextContent
    }

    private func blankMessage(
        _ id: String,
        storedHTML: Bool = true,
        setsBodyStorageURI: Bool = true
    ) throws -> Message {
        let message = try self.message(id, storedHTML: false)
        message.chatPreviewText = nil
        if storedHTML {
            let url = try XCTUnwrap(handler.saveHTML(html, for: id))
            if setsBodyStorageURI {
                message.bodyStorageURI = url.absoluteString
            }
        }
        return message
    }

    private func message(_ id: String, storedHTML: Bool = true) throws -> Message {
        let conversation = ConversationBuilder().build(in: viewContext)
        let message = MessageBuilder().withId(id).inConversation(conversation).build(in: viewContext)
        message.chatPreviewText = "Old preview"
        if storedHTML { message.bodyStorageURI = try XCTUnwrap(handler.saveHTML(html, for: id)).absoluteString }
        return message
    }

    /// A received row whose From/To participant rows give it a strict
    /// identity, so the participant-set split can re-home it.
    private func identityRow(_ id: String, from sender: String, in conversation: Conversation) throws -> Message {
        let message = MessageBuilder()
            .withId(id)
            .withSender(email: sender)
            .inConversation(conversation)
            .build(in: viewContext)
        _ = try MessageParticipantFactory.create(from: sender, kind: .from, for: message, in: viewContext)
        _ = try MessageParticipantFactory.create(from: "me@example.com", kind: .to, for: message, in: viewContext)
        message.chatPreviewText = "Old preview"
        message.bodyStorageURI = try XCTUnwrap(handler.saveHTML(html, for: id)).absoluteString
        return message
    }

    private func addConversationParticipant(email: String, displayName: String? = nil, to conversation: Conversation) {
        let participant = viewContext.insertTestObject(ConversationParticipant.self)
        participant.id = UUID()
        participant.role = ParticipantRole.normal.rawValue
        participant.person = PersonBuilder().withEmail(email).withDisplayName(displayName).build(in: viewContext)
        participant.conversation = conversation
    }

    /// Shares the suite's flag store, where the coordinator persists the
    /// checkpoints the cleanup passes read.
    private func cleanupService() -> DataCleanupService {
        DataCleanupService(
            coreDataStack: CoreDataStack(persistentContainerForTesting: stack.persistentContainer),
            conversationManager: ConversationManager(currentUserEmail: { "me@example.com" }),
            conversationMutationSerializer: ConversationRollupMutationSerializer(),
            migrationFlags: flags,
            identityAliasProvider: { _ in ["me@example.com"] }
        )
    }

    /// - Parameters:
    ///   - saveSeam: The passes' saves, which are made off the main actor; nil saves
    ///     through the stack.
    ///   - serializer: The cleanup-sensitive gate; nil for one of the coordinator's own.
    private func coordinator(
        saveSeam: LockedSaveSeam? = nil,
        serializer: ConversationRollupMutationSerializer? = nil
    ) -> ConversationLaunchRepairCoordinator {
        let stack = self.stack!
        return ConversationLaunchRepairCoordinator(
            storage: StorageDependencies(
                viewContext: viewContext,
                makeBackgroundContext: { stack.newBackgroundContext() },
                saveIfNeeded: (saveSeam ?? LockedSaveSeam(stack: stack)).makeSave(),
                migrationFlags: flags,
                personCache: Dependencies.shared.personCache,
                profilePhotoResolver: Dependencies.shared.profilePhotoResolver
            ),
            conversationManager: ConversationManager(currentUserEmail: { "me@example.com" }),
            syncWaiter: syncWaiter,
            notificationCenter: NotificationCenter(),
            conversationMutationSerializer: serializer ?? ConversationRollupMutationSerializer(),
            accountWorkCoordinator: accountWork,
            htmlContentHandler: handler,
            // Inherit the test's priority: see repairTaskPriority's doc.
            repairTaskPriority: nil,
            deviceIsConstrained: { [deviceState] in deviceState.isConstrained($0) }
        )
    }

    private func waitUntil(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @escaping @MainActor () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(60)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertTrue(condition(), "Repair did not reach the expected state", file: file, line: line)
    }
}

/// Remembers sync becoming idle so a worker arriving after `open()` cannot miss it.
private actor ChatPreviewRepairGate {
    private var isOpen = false
    private var continuations: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuations.append($0) }
    }

    func open() {
        guard !isOpen else { return }
        isOpen = true
        let pending = continuations
        continuations.removeAll()
        pending.forEach { $0.resume() }
    }
}

/// Parks a batch on its context's queue after the first row it derives, so a
/// test can cancel the calling task at a known point inside the batch.
private final class MidBatchProbe: Sendable {
    private let messageIDs = OSAllocatedUnfairLock(initialState: [String]())
    private let resume = DispatchSemaphore(value: 0)

    var derivedMessageIDs: [String] {
        messageIDs.withLock { $0 }
    }

    /// `ChatPreviewRepair.didDeriveRow`; runs on the context's queue.
    func didDeriveRow(_ messageID: String) {
        let isFirstRow = messageIDs.withLock { messageIDs in
            messageIDs.append(messageID)
            return messageIDs.count == 1
        }
        // Bounded, so a failing test cannot park the context's queue forever.
        if isFirstRow {
            _ = resume.wait(timeout: .now() + 60)
        }
    }

    func resumeBatch() {
        resume.signal()
    }
}

private struct NoHTMLRecoverer: HTMLContentRecovering {
    func recoverHTMLContent(messageId: String) async -> String? { nil }
}

private final class NoContactsResolver: ContactsResolving, @unchecked Sendable {
    func ensureAuthorization() async throws {}
    func lookup(email: String) async -> ContactMatch? { nil }
    func prewarm(emails: [String]) async {}
}

/// Reads the chat-preview checkpoint as the first batch saves, then again from a
/// cleanup-sensitive mutation queued behind that batch while it saves, which runs as soon as
/// the batch releases the gate.
///
/// `@unchecked Sendable`: the readings are written and read under `lock`; `flags` is the
/// suite's locked store and `serializer` an actor.
private final class CheckpointOrderProbe: @unchecked Sendable {
    private let flags: InMemoryMigrationFlagStore
    private let serializer: ConversationRollupMutationSerializer
    private let key: String
    private let lock = NSLock()
    private var hasObservedSave = false
    private var atSave: String??
    private var atQueuedMutation: String??

    init(flags: InMemoryMigrationFlagStore, serializer: ConversationRollupMutationSerializer, key: String) {
        self.flags = flags
        self.serializer = serializer
        self.key = key
    }

    /// The checkpoint at the first save: `.some(nil)` when there was none, nil before it.
    var saveReading: String?? {
        lock.lock()
        defer { lock.unlock() }
        return atSave
    }

    /// The checkpoint the queued mutation read, in the same form.
    var queuedMutationReading: String?? {
        lock.lock()
        defer { lock.unlock() }
        return atQueuedMutation
    }

    /// Called on the saving thread, before each save. The first one is held until the
    /// mutation is queued behind the batch, whose gate is held for the whole save.
    func observeFirstSave() {
        lock.lock()
        let isFirst = !hasObservedSave
        hasObservedSave = true
        lock.unlock()
        guard isFirst else { return }

        let reading = flags.string(forKey: key)
        lock.lock()
        atSave = .some(reading)
        lock.unlock()
        let enqueued = DispatchSemaphore(value: 0)
        Task {
            await self.serializer.performCleanupSensitiveMutation(onEnqueued: { enqueued.signal() }) {
                self.recordQueuedMutationReading()
            }
        }
        _ = enqueued.wait(timeout: .now() + LockedSaveSeam.holdTimeout)
    }

    private func recordQueuedMutationReading() {
        let reading = flags.string(forKey: key)
        lock.lock()
        atQueuedMutation = .some(reading)
        lock.unlock()
    }
}

/// Writes an `OutboundSendMutationRecord` for a conversation, as an optimistic send's
/// creation does inside the cleanup-sensitive gate.
///
/// `@unchecked Sendable`: `stack` saves on its contexts' own queues, and `recorded` is read
/// and written under `lock`.
private final class PendingSendRecorder: @unchecked Sendable {
    private let stack: TestCoreDataStack
    private let lock = NSLock()
    private var recorded = false

    init(stack: TestCoreDataStack) {
        self.stack = stack
    }

    var didRecord: Bool {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func record(conversationID: UUID) {
        let context = stack.newBackgroundContext()
        context.performAndWait {
            let record = context.insertTestObject(OutboundSendMutationRecord.self)
            record.id = "pending-send-\(conversationID.uuidString)"
            record.createdAt = Date()
            record.conversationId = conversationID
        }
        let saved = stack.saveIfNeeded(context: context)
        lock.lock()
        recorded = saved
        lock.unlock()
    }

    /// Deletes the conversation's records, as a send's conclusion does.
    func clear(conversationID: UUID) {
        let context = stack.newBackgroundContext()
        context.performAndWait {
            let request = OutboundSendMutationRecord.fetchRequest()
            request.predicate = NSPredicate(format: "conversationId == %@", conversationID as CVarArg)
            for record in (try? context.fetch(request)) ?? [] {
                context.delete(record)
            }
        }
        _ = stack.saveIfNeeded(context: context)
    }
}

/// A flag set once, from any thread.
private final class TestFlag: Sendable {
    private let value = OSAllocatedUnfairLock(initialState: false)

    var isSet: Bool {
        value.withLock { $0 }
    }

    func set() {
        value.withLock { $0 = true }
    }
}

/// The rows a batch derived or applied, through `chatPreviewRepairDidDeriveRow` or
/// `chatPreviewRepairDidApplyRow`, without parking any.
private final class DerivedRowLog: Sendable {
    private let ids = OSAllocatedUnfairLock(initialState: [String]())

    var messageIDs: [String] {
        ids.withLock { $0 }
    }

    func append(_ messageID: String) {
        ids.withLock { $0.append(messageID) }
    }
}
