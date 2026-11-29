#if os(iOS)
import XCTest
import CoreData
@testable import esc_chatmail

/// The content eviction pass (`ContentEvictionPass`) over a SQLite test store, with its bodies
/// in a Messages directory of the test's own and its attachments under UUID names in the
/// shared `Attachments` and `Previews` folders, which every suite that downloads uses
/// (`AttachmentPaths` has no injected root). iOS only: on the Mac those folders are the
/// installed app's container.
///
/// Every pass here is built by the test, with Gmail's time fixed, its grace already over
/// unless a test says otherwise, and nothing on screen.
final class ContentEvictionPassTests: XCTestCase {
    private var stack: TestCoreDataStack!
    private var context: NSManagedObjectContext!
    private var messagesDirectory: URL!
    private var handler: HTMLContentHandler!
    private var attachmentFiles: AttachmentCacheActor!
    private var defaultsSuiteName: String!
    private var defaults: UserDefaults!
    private var attachmentPaths: [String] = []

    private let now = Date()

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack(storeKind: .sqlite)
        context = stack.newBackgroundContext()
        messagesDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ContentEvictionPassTests-\(UUID().uuidString)", isDirectory: true)
        handler = HTMLContentHandler(messagesDirectory: messagesDirectory)
        attachmentFiles = AttachmentCacheActor()
        defaultsSuiteName = "ContentEvictionPassTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuiteName)
        // The grace is over: the anchor is long before the cutoff.
        defaults.set(now.addingTimeInterval(-400 * 86_400).timeIntervalSince1970, forKey: ContentEvictionGraceAnchor.key)
        AttachmentPaths.setupDirectories()
    }

    override func tearDown() {
        for path in attachmentPaths {
            AttachmentPaths.deleteFile(at: path)
        }
        attachmentPaths = []
        try? FileManager.default.removeItem(at: messagesDirectory)
        defaults.removePersistentDomain(forName: defaultsSuiteName)
        defaults = nil
        attachmentFiles = nil
        handler = nil
        context = nil
        stack = nil
        super.tearDown()
    }

    // MARK: - What is removed

    /// An old received message no one has opened loses its body and its photo's original; the
    /// photo's preview stays, and both markers are set in the store.
    ///
    /// Revert-check: the `evictOriginals` or `evictBodies` call in `ContentEvictionPass`
    /// (either file then stays), or a `mark` call (its marker stays NO).
    func testRun_oldUnopenedMail_removesTheBodyAndTheOriginal_keepsThePreview_andMarksBoth() async throws {
        let fixture = try makeMessage(daysOld: 200)

        let outcome = await makePass().runReporting(in: context)

        XCTAssertEqual(outcome.result, .done)
        XCTAssertEqual(outcome.report, ContentEvictionPass.Report(evictedOriginals: 1, evictedBodies: 1))
        XCTAssertFalse(exists(fixture.bodyURL))
        XCTAssertFalse(exists(fixture.originalURL))
        XCTAssertTrue(exists(fixture.previewURL), "The preview is what the bubble draws")
        let markers = try storedMarkers(fixture)
        XCTAssertTrue(markers.bodyEvicted)
        XCTAssertTrue(markers.originalEvicted)
        XCTAssertNotNil(markers.bodyStorageURI, "The body's location is kept, so it reads as one to fetch again")
    }

    /// Mail older than the age that no one has opened since the writer has run, but was
    /// received recently, keeps everything: the age is the received date's too.
    ///
    /// Revert-check: the `internalDate` term of `ContentEvictionPolicy.agePredicate`.
    func testRun_nilStampOnRecentMail_keepsEverything() async throws {
        let fixture = try makeMessage(daysOld: 30)

        let outcome = await makePass().runReporting(in: context)

        XCTAssertEqual(outcome.report, ContentEvictionPass.Report())
        XCTAssertTrue(exists(fixture.bodyURL))
        XCTAssertTrue(exists(fixture.originalURL))
    }

    /// Old mail the user opened within the age keeps everything.
    ///
    /// Revert-check: the `lastViewedAt` term of `ContentEvictionPolicy.agePredicate`.
    func testRun_oldMailViewedWithinTheAge_keepsEverything() async throws {
        let fixture = try makeMessage(daysOld: 200, viewedDaysAgo: 10)

        let outcome = await makePass().runReporting(in: context)

        XCTAssertEqual(outcome.report, ContentEvictionPass.Report())
        XCTAssertTrue(exists(fixture.bodyURL))
        XCTAssertTrue(exists(fixture.originalURL))
    }

    /// Old mail last opened before the age is removed like mail never opened.
    ///
    /// Revert-check: `lastViewedAt < cutoff` in `ContentEvictionPolicy.agePredicate` read as
    /// `lastViewedAt == nil` alone.
    func testRun_oldMailViewedBeforeTheAge_isRemoved() async throws {
        let fixture = try makeMessage(daysOld: 300, viewedDaysAgo: 120)

        let outcome = await makePass().runReporting(in: context)

        XCTAssertEqual(outcome.report, ContentEvictionPass.Report(evictedOriginals: 1, evictedBodies: 1))
        XCTAssertFalse(exists(fixture.bodyURL))
    }

    // MARK: - Grace and Gmail's time

    /// Inside the grace nothing is removed, and the step is done for the day.
    ///
    /// Revert-check: the `graceHasEnded` guard in `ContentEvictionPass.runReporting`.
    func testRun_withinTheGrace_removesNothing_andIsDone() async throws {
        defaults.set(now.addingTimeInterval(-89 * 86_400).timeIntervalSince1970, forKey: ContentEvictionGraceAnchor.key)
        let fixture = try makeMessage(daysOld: 200)

        let outcome = await makePass().runReporting(in: context)

        XCTAssertEqual(outcome.result, .done)
        XCTAssertEqual(outcome.report, ContentEvictionPass.Report())
        XCTAssertTrue(exists(fixture.bodyURL))
        XCTAssertTrue(exists(fixture.originalURL))
    }

    /// Once the grace is over the same mail is removed: the other side of the grace.
    ///
    /// Revert-check: `ContentEvictionPolicy.graceInterval` made longer than 91 days.
    func testRun_justPastTheGrace_removes() async throws {
        defaults.set(now.addingTimeInterval(-91 * 86_400).timeIntervalSince1970, forKey: ContentEvictionGraceAnchor.key)
        let fixture = try makeMessage(daysOld: 200)

        let outcome = await makePass().runReporting(in: context)

        XCTAssertEqual(outcome.report, ContentEvictionPass.Report(evictedOriginals: 1, evictedBodies: 1))
        XCTAssertFalse(exists(fixture.bodyURL))
    }

    /// The first run on a device records its time as the anchor and removes nothing; a later
    /// run, at another time, does not move the anchor.
    ///
    /// Revert-check: `ContentEvictionGraceAnchor.anchor(recordingIfAbsent:)` writing `now` every
    /// time.
    func testRun_firstRun_recordsTheAnchorOnce_andRemovesNothing() async throws {
        defaults.removeObject(forKey: ContentEvictionGraceAnchor.key)
        let fixture = try makeMessage(daysOld: 200)

        let first = await makePass().runReporting(in: context)
        let later = now.addingTimeInterval(3 * 86_400)
        _ = await makePass(knownNow: { later }).runReporting(in: context)

        XCTAssertEqual(first.result, .done)
        XCTAssertTrue(exists(fixture.bodyURL))
        XCTAssertEqual(
            defaults.double(forKey: ContentEvictionGraceAnchor.key),
            now.timeIntervalSince1970,
            accuracy: 0.001
        )
    }

    /// With Gmail's time not known in this process (a device clock set ahead past the estimate's
    /// plausible skew records none) nothing is removed and no anchor is written.
    ///
    /// Revert-check: the `knownNow()` guard in `ContentEvictionPass.runReporting`.
    func testRun_gmailTimeNotKnown_removesNothing_andStops() async throws {
        defaults.removeObject(forKey: ContentEvictionGraceAnchor.key)
        let fixture = try makeMessage(daysOld: 200)

        let outcome = await makePass(knownNow: { nil }).runReporting(in: context)

        XCTAssertEqual(outcome.result, .stopped)
        XCTAssertTrue(exists(fixture.bodyURL))
        XCTAssertNil(defaults.object(forKey: ContentEvictionGraceAnchor.key))
    }

    // MARK: - What is never removed

    /// An attachment the user added (`local_`) exists only on this device and is never removed,
    /// whatever its age.
    ///
    /// HONEST SCOPE: three checks hold this, and removing any one alone leaves the other two:
    /// the `localURL BEGINSWITH` term of `ContentEvictionPolicy.attachmentCandidatePredicate`,
    /// `isRedownloadable` in `admitsAttachment` (`ContentEvictionPolicyTests`) and in
    /// `AttachmentCacheActor.evictOriginals` (`testEvictOriginals_localPath_isLeft`).
    func testRun_localOriginal_isNeverTouched() async throws {
        let fixture = try makeMessage(daysOld: 200, attachmentPrefix: "local_")

        let outcome = await makePass().runReporting(in: context)

        XCTAssertEqual(outcome.report.evictedOriginals, 0)
        XCTAssertTrue(exists(fixture.originalURL))
        XCTAssertFalse(try storedMarkers(fixture).originalEvicted)
    }

    /// A body is removed only where the bubble does not read it at mount: a stored preview and
    /// a verdict known under the current epoch.
    ///
    /// Revert-check: the `richContentVerdict` term of `ContentEvictionPolicy.bodyCandidatePredicate`
    /// (the unknown verdict's body goes), or `hasMeaningfulPreview` in
    /// `ContentEvictionPass.fetchBodyCandidates` (the blank preview's). The predicate's
    /// `chatPreviewText` term only narrows the fetch: the in-memory check would refuse a nil
    /// preview without it.
    func testRun_noStoredPreviewOrUnknownVerdict_keepsTheBody() async throws {
        let noPreview = try makeMessage(daysOld: 200, chatPreview: nil, attachment: false)
        let blankPreview = try makeMessage(daysOld: 200, chatPreview: "  \n", attachment: false)
        let unknownVerdict = try makeMessage(daysOld: 200, verdict: .unknown, attachment: false)

        let outcome = await makePass().runReporting(in: context)

        XCTAssertEqual(outcome.report, ContentEvictionPass.Report())
        for fixture in [noPreview, blankPreview, unknownVerdict] {
            XCTAssertTrue(exists(fixture.bodyURL))
            XCTAssertFalse(try storedMarkers(fixture).bodyEvicted)
        }
    }

    /// An image whose preview is as large as its original (a clone of it, or a copy of its
    /// bytes) keeps both, and an image of 1,600 px or less, whose preview is its own bytes, is
    /// no candidate at all.
    ///
    /// Revert-check: `previewSize < originalSize` in `AttachmentCacheActor.evictOriginals`
    /// (the first), or the `width > %d OR height > %d` term of
    /// `ContentEvictionPolicy.attachmentCandidatePredicate` (the second, whose preview here is
    /// smaller so only the dimensions keep it).
    func testRun_clonePairOrSmallImage_keepsBothFiles() async throws {
        let clonePair = try makeMessage(daysOld: 200, bodyAndPreviewText: false, previewBytes: 4_000)
        let smallImage = try makeMessage(daysOld: 200, bodyAndPreviewText: false, width: 1_600, height: 1_200)

        let outcome = await makePass().runReporting(in: context)

        XCTAssertEqual(outcome.report.evictedOriginals, 0)
        for fixture in [clonePair, smallImage] {
            XCTAssertTrue(exists(fixture.originalURL))
            XCTAssertTrue(exists(fixture.previewURL))
            XCTAssertFalse(try storedMarkers(fixture).originalEvicted)
        }
    }

    // MARK: - Races

    /// A stamp that lands after a body candidate was read (the writer's lease runs beside the
    /// maintenance run) keeps the body: the re-check asks the store again.
    ///
    /// Revert-check: the `stillEligible` filter in `ContentEvictionPass.evictBodies`.
    func testRun_stampWrittenAfterTheBodyFetch_keepsTheBody() async throws {
        let fixture = try makeMessage(daysOld: 200, attachment: false)

        let outcome = await makePass(afterDecision: stampHook(fixture)).runReporting(in: context)

        XCTAssertEqual(outcome.report, ContentEvictionPass.Report())
        XCTAssertTrue(exists(fixture.bodyURL))
    }

    /// The same for an attachment original.
    ///
    /// Revert-check: the `stillEligible` filter in `ContentEvictionPass.evictOriginals`.
    func testRun_stampWrittenAfterTheAttachmentFetch_keepsTheOriginal() async throws {
        let fixture = try makeMessage(daysOld: 200, bodyAndPreviewText: false)

        let outcome = await makePass(afterDecision: stampHook(fixture)).runReporting(in: context)

        XCTAssertEqual(outcome.report, ContentEvictionPass.Report())
        XCTAssertTrue(exists(fixture.originalURL))
    }

    /// Stamps `fixture`'s message as `MessageLastViewedStampWrite` does, by a batch update
    /// against the store.
    private func stampHook(_ fixture: Fixture) -> @Sendable () async -> Void {
        let stack = self.stack!
        let messageObjectID = fixture.messageObjectID
        let stampedAt = now
        return {
            let writer = stack.newBackgroundContext()
            try? await writer.perform {
                let update = NSBatchUpdateRequest(entityName: "Message")
                update.predicate = NSPredicate(format: "SELF == %@", messageObjectID)
                update.propertiesToUpdate = ["lastViewedAt": stampedAt]
                _ = try writer.execute(update)
            }
        }
    }

    /// A file written after the pass decided (a recovery saving the body again, a download) is
    /// left, and its row is not marked.
    ///
    /// Revert-check: `modified <= decidedAt` in `HTMLContentHandler.removeEvictedBodyFile` and
    /// in `AttachmentCacheActor.evictOriginals`.
    func testRun_filesWrittenAfterTheDecision_areKeptAndUnmarked() async throws {
        let fixture = try makeMessage(daysOld: 200)
        let later = Date().addingTimeInterval(60)
        let urls = [fixture.bodyURL, fixture.originalURL]

        let outcome = await makePass(afterDecision: {
            for url in urls {
                try? FileManager.default.setAttributes([.modificationDate: later], ofItemAtPath: url.path)
            }
        }).runReporting(in: context)

        XCTAssertEqual(outcome.report, ContentEvictionPass.Report())
        XCTAssertTrue(exists(fixture.bodyURL))
        XCTAssertTrue(exists(fixture.originalURL))
        let markers = try storedMarkers(fixture)
        XCTAssertFalse(markers.bodyEvicted)
        XCTAssertFalse(markers.originalEvicted)
    }

    /// Files gone with their markers unset (a kill between the unlink and the save) are marked
    /// by the next run: the state converges.
    ///
    /// Revert-check: the `fileExists` branch that reports a missing file as gone, in
    /// `HTMLContentHandler.removeEvictedBodyFile` and `AttachmentCacheActor.evictOriginals`.
    func testRun_filesAlreadyGoneWithNoMarker_areMarked() async throws {
        let fixture = try makeMessage(daysOld: 200)
        try FileManager.default.removeItem(at: fixture.bodyURL)
        try FileManager.default.removeItem(at: fixture.originalURL)

        let outcome = await makePass().runReporting(in: context)

        XCTAssertEqual(outcome.report, ContentEvictionPass.Report(evictedOriginals: 1, evictedBodies: 1))
        let markers = try storedMarkers(fixture)
        XCTAssertTrue(markers.bodyEvicted)
        XCTAssertTrue(markers.originalEvicted)
    }

    /// A cancellation during a chunk lets that chunk finish and mark what it removed, and
    /// starts no other.
    ///
    /// Revert-check: the `Task.isCancelled` guard at the top of each pass's loop in
    /// `ContentEvictionPass` (the second message's files go too).
    func testRun_cancelledDuringTheFirstChunk_finishesIt_andStartsNoOther() async throws {
        let first = try makeMessage(daysOld: 300, bodyAndPreviewText: true, attachment: false)
        let second = try makeMessage(daysOld: 200, bodyAndPreviewText: true, attachment: false)
        let pass = makePass(chunkSize: 1, afterDecision: {
            withUnsafeCurrentTask { $0?.cancel() }
        })
        let context = self.context!

        let outcome = await Task { await pass.runReporting(in: context) }.value

        XCTAssertEqual(outcome.result, .stopped)
        XCTAssertEqual(outcome.report.evictedBodies, 1)
        XCTAssertFalse(exists(first.bodyURL), "The oldest goes first")
        XCTAssertTrue(try storedMarkers(first).bodyEvicted)
        XCTAssertTrue(exists(second.bodyURL))
    }

    /// The HTML boundary closed and reopened after the pass took its generation (a sign-out and
    /// a sign-in) leaves the body: a stale generation removes nothing.
    ///
    /// Revert-check: `expectedGeneration` in `HTMLContentHandler.evictBodies` (passed as nil).
    func testRun_htmlBoundaryClosedAndReopenedMeanwhile_keepsTheBody() async throws {
        let fixture = try makeMessage(daysOld: 200, attachment: false)
        let handler = self.handler!

        let outcome = await makePass(afterDecision: {
            handler.closeAccountWork()
            try? handler.reopenAccountWork()
        }).runReporting(in: context)

        XCTAssertEqual(outcome.result, .stopped)
        XCTAssertTrue(exists(fixture.bodyURL))
        XCTAssertFalse(try storedMarkers(fixture).bodyEvicted)
    }

    /// Attachment work closed and reopened after the pass took its generation leaves the
    /// original.
    ///
    /// Revert-check: the `isAccountGenerationCurrent` guard in
    /// `AttachmentCacheActor.evictOriginals`.
    func testRun_attachmentWorkClosedAndReopenedMeanwhile_keepsTheOriginal() async throws {
        let fixture = try makeMessage(daysOld: 200, bodyAndPreviewText: false)
        let attachmentFiles = self.attachmentFiles!

        let outcome = await makePass(afterDecision: {
            await attachmentFiles.closeAdmission()
            await attachmentFiles.reopenAdmission()
        }).runReporting(in: context)

        XCTAssertEqual(outcome.result, .stopped)
        XCTAssertTrue(exists(fixture.originalURL))
        XCTAssertFalse(try storedMarkers(fixture).originalEvicted)
    }

    /// The actor itself refuses a `local_` original, whatever a caller hands it.
    ///
    /// Revert-check: `AttachmentPaths.isRedownloadable` in `AttachmentCacheActor.evictOriginals`.
    func testEvictOriginals_localPath_isLeft() async throws {
        let token = UUID().uuidString
        let originalPath = "\(AttachmentPaths.attachmentsFolder)/local_\(token).jpg"
        let previewPath = "\(AttachmentPaths.previewsFolder)/local_\(token).jpg"
        attachmentPaths += [originalPath, previewPath]
        let originalURL = try XCTUnwrap(AttachmentPaths.fullURL(for: originalPath))
        try Data(repeating: 1, count: 4_000).write(to: originalURL)
        try Data(repeating: 2, count: 1_000).write(to: XCTUnwrap(AttachmentPaths.fullURL(for: previewPath)))
        let fixture = try makeMessage(daysOld: 200, attachment: false)
        let captured = await attachmentFiles.captureAccountGeneration()
        let generation = try XCTUnwrap(captured)

        let gone = await attachmentFiles.evictOriginals(
            [AttachmentCacheActor.EvictableOriginal(
                objectID: fixture.messageObjectID,
                originalPath: originalPath,
                previewPath: previewPath
            )],
            decidedAt: Date().addingTimeInterval(60),
            expectedAccountGeneration: generation
        )

        XCTAssertEqual(gone, [])
        XCTAssertTrue(exists(originalURL))
    }

    /// A context whose coordinator has no store answers a fetch with nothing: the pass stops
    /// rather than read that as nothing to remove.
    ///
    /// Revert-check: `CoreDataStack.requireAttachedStore` in either candidate fetch
    /// (`ContentEvictionPass.fetchAttachmentCandidates`, `fetchBodyCandidates`).
    func testRun_storeNotAttached_stops() async throws {
        let detached = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        detached.persistentStoreCoordinator = NSPersistentStoreCoordinator(
            managedObjectModel: stack.persistentContainer.managedObjectModel
        )
        let now = self.now
        let cutoff = now

        let outcome = await makePass().runReporting(in: detached)

        XCTAssertEqual(outcome.result, .stopped)
        let refused = await detached.perform { () -> (attachments: Bool, bodies: Bool) in
            let attachments = try? ContentEvictionPass.fetchAttachmentCandidates(
                in: detached, cutoff: cutoff, now: now, startingAt: nil,
                onScreen: .init(), skipped: [], limit: 1
            )
            let bodies = try? ContentEvictionPass.fetchBodyCandidates(
                in: detached, cutoff: cutoff, now: now, startingAt: nil,
                onScreen: .init(), skipped: [], limit: 1
            )
            return (attachments == nil, bodies == nil)
        }
        XCTAssertTrue(refused.attachments, "The attachment fetch read a storeless context as empty")
        XCTAssertTrue(refused.bodies, "The body fetch read a storeless context as empty")
    }

    // MARK: - Exclusions

    /// The messages of a conversation a send record or a stored draft names, of the open chat,
    /// a live pending action's target, a file Quick Look shows and a message whose attachment
    /// is downloading all keep their files, beside one that has none of these and is removed.
    ///
    /// Revert-check: any one term of `ContentEvictionExclusions.read`, or the
    /// `heldFilePaths` checks in `ContentEvictionPass.fetchAttachmentCandidates`.
    func testRun_excludedMessages_keepTheirFiles() async throws {
        let control = try makeMessage(daysOld: 200)
        let sendRecord = try makeMessage(daysOld: 200)
        let draft = try makeMessage(daysOld: 200)
        let openChat = try makeMessage(daysOld: 200)
        let pendingAction = try makeMessage(daysOld: 200)
        let quickLook = try makeMessage(daysOld: 200)
        let downloading = try makeMessage(daysOld: 200)
        let context = self.context!
        let now = self.now
        try context.performAndWait {
            let record = OutboundSendMutationRecord(context: context)
            record.id = "optimistic-\(UUID().uuidString)"
            record.createdAt = now
            record.conversationId = sendRecord.conversationID
            let stored = ChatReplyDraft(context: context)
            stored.conversationId = draft.conversationID
            stored.data = Data("{}".utf8)
            _ = PendingActionBuilder().markAsRead().forMessage(pendingAction.messageId).build(in: context)
            try context.save()
        }
        let onScreen = ContentEvictionExclusions.OnScreen(
            conversationObjectIDs: [openChat.conversationObjectID],
            downloadingMessageIDs: [downloading.messageId],
            quickLookPaths: [quickLook.previewPath]
        )

        let outcome = await makePass(onScreen: onScreen).runReporting(in: context)

        XCTAssertFalse(exists(control.bodyURL))
        XCTAssertFalse(exists(control.originalURL))
        for (name, fixture) in [
            ("send record", sendRecord), ("draft", draft), ("open chat", openChat),
            ("pending action", pendingAction), ("downloading", downloading)
        ] {
            XCTAssertTrue(exists(fixture.bodyURL), "\(name): body removed")
            XCTAssertTrue(exists(fixture.originalURL), "\(name): original removed")
        }
        XCTAssertTrue(exists(quickLook.originalURL), "Quick Look: original removed")
        XCTAssertEqual(outcome.report.evictedOriginals, 1)
    }

    // MARK: - Pacing

    /// A run whose time is spent leaves the rest for the next run, which finishes it.
    ///
    /// Revert-check: the `passDurationBudget` check at the end of either pass's loop in
    /// `ContentEvictionPass` (the first run removes both of that kind).
    func testRun_budgetSpent_isMoreToDo_andTheNextRunFinishes() async throws {
        let first = try makeMessage(daysOld: 300)
        let second = try makeMessage(daysOld: 200)
        let pass = makePass(passDurationBudget: .zero, chunkSize: 1)

        let firstRun = await pass.runReporting(in: context)
        let secondRun = await pass.runReporting(in: context)
        let thirdRun = await pass.runReporting(in: context)

        XCTAssertEqual(firstRun.result, .moreToDo)
        XCTAssertEqual(firstRun.report, ContentEvictionPass.Report(evictedOriginals: 1, evictedBodies: 1))
        XCTAssertFalse(exists(first.bodyURL))
        XCTAssertFalse(exists(first.originalURL))
        XCTAssertEqual(secondRun.report, ContentEvictionPass.Report(evictedOriginals: 1, evictedBodies: 1))
        XCTAssertFalse(exists(second.bodyURL))
        XCTAssertFalse(exists(second.originalURL))
        XCTAssertEqual(thirdRun.result, .done)
    }

    /// A run resumes where the last one stopped: a row older than its cursor is not read again
    /// until the pass has found nothing more.
    ///
    /// Revert-check: the `startingAt` term of `ContentEvictionPolicy.bodyCandidatePredicate`
    /// (the second run takes the older row first).
    func testRun_resumesAtItsCursor() async throws {
        _ = try makeMessage(daysOld: 300, attachment: false)
        let newer = try makeMessage(daysOld: 200, attachment: false)
        let pass = makePass(passDurationBudget: .zero, chunkSize: 1)
        _ = await pass.runReporting(in: context)
        // A row older than the cursor that becomes a candidate after the first run.
        let older = try makeMessage(daysOld: 400, attachment: false)

        let second = await pass.runReporting(in: context)

        XCTAssertEqual(second.report.evictedBodies, 1)
        XCTAssertFalse(exists(newer.bodyURL), "The run went on from its cursor")
        XCTAssertTrue(exists(older.bodyURL), "Behind the cursor until the pass has found nothing more")
    }

    /// A pass that finds nothing more forgets its cursor, so the next run reads from the oldest
    /// message again and reaches a row a draft held when the pass went past it.
    ///
    /// Revert-check: the `cursor.clear` call where each pass of `ContentEvictionPass` is
    /// exhausted (the held row is never reached again).
    func testRun_exhausted_forgetsItsCursor_soARowLeftBehindIsFoundLater() async throws {
        let held = try makeMessage(daysOld: 300, attachment: false)
        let other = try makeMessage(daysOld: 200, attachment: false)
        let context = self.context!
        let draftID: NSManagedObjectID = try context.performAndWait {
            let draft = ChatReplyDraft(context: context)
            draft.conversationId = held.conversationID
            draft.data = Data("{}".utf8)
            try context.save()
            return draft.objectID
        }
        let pass = makePass()

        let first = await pass.runReporting(in: context)
        try context.performAndWait {
            context.delete(try context.existingObject(with: draftID))
            try context.save()
        }
        let second = await pass.runReporting(in: context)

        XCTAssertEqual(first.result, .done)
        XCTAssertFalse(exists(other.bodyURL))
        XCTAssertFalse(exists(held.bodyURL), "Reached once the draft is gone")
        XCTAssertEqual(second.report.evictedBodies, 1)
    }

    // MARK: - Helpers

    private struct Fixture {
        let messageObjectID: NSManagedObjectID
        let attachmentObjectID: NSManagedObjectID?
        let conversationObjectID: NSManagedObjectID
        let conversationID: UUID
        let messageId: String
        let bodyURL: URL
        let originalURL: URL
        let previewURL: URL
        let previewPath: String
    }

    private struct StoredMarkers {
        let bodyEvicted: Bool
        let originalEvicted: Bool
        let bodyStorageURI: String?
    }

    private func makePass(
        knownNow: (@Sendable () -> Date?)? = nil,
        onScreen: ContentEvictionExclusions.OnScreen = ContentEvictionExclusions.OnScreen(),
        passDurationBudget: Duration = .seconds(30),
        chunkSize: Int = ContentEvictionPolicy.chunkSize,
        afterDecision: @escaping @Sendable () async -> Void = {}
    ) -> ContentEvictionPass {
        let fixedNow = now
        return ContentEvictionPass(
            htmlContentHandler: handler,
            attachmentFiles: attachmentFiles,
            knownNow: knownNow ?? { fixedNow },
            defaults: defaults,
            onScreen: { onScreen },
            passDurationBudget: passDurationBudget,
            chunkSize: chunkSize,
            afterDecision: afterDecision
        )
    }

    /// A received message with a body file, a stored preview and a known verdict, in a
    /// conversation of its own, with one downloaded photo of 3,000 × 2,000 px whose original is
    /// larger than its preview, unless told otherwise.
    private func makeMessage(
        daysOld: Int,
        viewedDaysAgo: Int? = nil,
        chatPreview: String? = "See you then",
        verdict: RichContentVerdict = .notRich,
        bodyAndPreviewText: Bool = true,
        attachment: Bool = true,
        attachmentPrefix: String = "remote_",
        width: Int16 = 3_000,
        height: Int16 = 2_000,
        previewBytes: Int = 1_000
    ) throws -> Fixture {
        let messageId = "evict-\(UUID().uuidString)"
        let bodyURL = messagesDirectory.appendingPathComponent("\(messageId).html")
        try FileManager.default.createDirectory(at: messagesDirectory, withIntermediateDirectories: true)
        try Data("<p>See you then</p>".utf8).write(to: bodyURL)

        let token = UUID().uuidString
        let attachmentId = "att-\(token)"
        let originalPath = attachmentPrefix == "local_"
            ? "\(AttachmentPaths.attachmentsFolder)/local_\(token).jpg"
            : AttachmentPaths.originalPath(messageId: messageId, attachmentId: attachmentId, ext: "jpg")
        let previewPath = attachmentPrefix == "local_"
            ? "\(AttachmentPaths.previewsFolder)/local_\(token).jpg"
            : AttachmentPaths.previewPath(messageId: messageId, attachmentId: attachmentId)
        let originalURL = try XCTUnwrap(AttachmentPaths.fullURL(for: originalPath))
        let previewURL = try XCTUnwrap(AttachmentPaths.fullURL(for: previewPath))
        if attachment {
            try Data(repeating: 1, count: 4_000).write(to: originalURL)
            try Data(repeating: 2, count: previewBytes).write(to: previewURL)
            attachmentPaths += [originalPath, previewPath]
        }

        let internalDate = now.addingTimeInterval(-Double(daysOld) * 86_400)
        let viewedAt = viewedDaysAgo.map { now.addingTimeInterval(-Double($0) * 86_400) }
        let ids: (NSManagedObjectID, NSManagedObjectID?, NSManagedObjectID, UUID) = try context.performAndWait {
            let conversation = ConversationBuilder().build(in: context)
            let message = MessageBuilder()
                .withId(messageId)
                .withDate(internalDate)
                .inConversation(conversation)
                .build(in: context)
            message.lastViewedAt = viewedAt
            if bodyAndPreviewText {
                message.bodyStorageURI = bodyURL.absoluteString
                message.chatPreviewText = chatPreview
                message.storedRichContentVerdict = verdict
            }
            var attachmentRow: Attachment?
            if attachment {
                attachmentRow = AttachmentBuilder()
                    .withId(attachmentPrefix == "local_" ? "local_\(token)" : attachmentId)
                    .asImage(width: width, height: height)
                    .withMimeType("image/jpeg")
                    .downloaded()
                    .withLocalURL(originalPath)
                    .withPreviewURL(previewPath)
                    .forMessage(message)
                    .build(in: context)
            }
            try context.save()
            return (message.objectID, attachmentRow?.objectID, conversation.objectID, conversation.id)
        }
        return Fixture(
            messageObjectID: ids.0,
            attachmentObjectID: ids.1,
            conversationObjectID: ids.2,
            conversationID: ids.3,
            messageId: messageId,
            bodyURL: bodyURL,
            originalURL: originalURL,
            previewURL: previewURL,
            previewPath: previewPath
        )
    }

    /// The markers as the store holds them, read on a context of its own.
    private func storedMarkers(_ fixture: Fixture) throws -> StoredMarkers {
        let reader = stack.newBackgroundContext()
        return try reader.performAndWait {
            let message = try XCTUnwrap(try reader.existingObject(with: fixture.messageObjectID) as? Message)
            var originalEvicted = false
            if let attachmentObjectID = fixture.attachmentObjectID {
                let attachment = try XCTUnwrap(try reader.existingObject(with: attachmentObjectID) as? Attachment)
                originalEvicted = attachment.originalEvicted
            }
            return StoredMarkers(
                bodyEvicted: message.bodyEvicted,
                originalEvicted: originalEvicted,
                bodyStorageURI: message.bodyStorageURI
            )
        }
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }
}
#endif
