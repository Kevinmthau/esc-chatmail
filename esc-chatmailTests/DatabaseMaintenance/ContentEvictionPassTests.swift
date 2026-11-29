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

    /// The anchor is written with the later of the two clocks. A device 25 days behind Gmail at
    /// the first run (inside the estimate's 30-day plausibility) and put right later still has
    /// its whole grace ahead of it 65 days on, and removes nothing; anchored with the earlier
    /// clock, the grace ended then.
    ///
    /// Revert-check: `recordingIfAbsent: time.latest` in `ContentEvictionPass.runReporting`
    /// (written with `time.conservative`, the second run removes both files).
    func testRun_deviceClockBehindAtTheFirstRun_anchorsAtGmailsTime() async throws {
        defaults.removeObject(forKey: ContentEvictionGraceAnchor.key)
        let fixture = try makeMessage(daysOld: 200)
        let gmailNow = now
        let deviceBehind = now.addingTimeInterval(-25 * 86_400)

        let first = await makePass(gmailTime: {
            ContentEvictionPass.GmailTime(conservative: deviceBehind, latest: gmailNow)
        }).runReporting(in: context)
        let putRight = now.addingTimeInterval(65 * 86_400 + 3_600)
        let second = await makePass(knownNow: { putRight }).runReporting(in: context)

        XCTAssertEqual(first.result, .done)
        XCTAssertEqual(
            defaults.double(forKey: ContentEvictionGraceAnchor.key),
            gmailNow.timeIntervalSince1970,
            accuracy: 0.001
        )
        XCTAssertEqual(second.result, .done)
        XCTAssertEqual(second.report, ContentEvictionPass.Report())
        XCTAssertTrue(exists(fixture.bodyURL))
        XCTAssertTrue(exists(fixture.originalURL))
    }

    /// The cutoff is measured back from the earlier of the two clocks. With the device's clock
    /// 25 days ahead of Gmail's, mail 80 days old by Gmail's time keeps its files; measured from
    /// the later clock it was 105 days old and went. Mail 200 days old goes either way.
    ///
    /// Revert-check: `let now = time.conservative` in `ContentEvictionPass.runReporting`
    /// (written `time.latest`, the 80-day-old message's files go).
    func testRun_deviceClockAhead_measuresTheCutoffFromGmailsTime() async throws {
        let recent = try makeMessage(daysOld: 80)
        let old = try makeMessage(daysOld: 200)
        let gmailNow = now
        let deviceAhead = now.addingTimeInterval(25 * 86_400)

        let outcome = await makePass(gmailTime: {
            ContentEvictionPass.GmailTime(conservative: gmailNow, latest: deviceAhead)
        }).runReporting(in: context)

        XCTAssertTrue(exists(recent.bodyURL))
        XCTAssertTrue(exists(recent.originalURL))
        XCTAssertFalse(exists(old.bodyURL))
        XCTAssertEqual(outcome.report, ContentEvictionPass.Report(evictedOriginals: 1, evictedBodies: 1))
    }

    /// The grace's end is measured against the earlier of the two clocks too. Ten days before
    /// it ends by Gmail's time, with the device's clock 25 days ahead, nothing is removed.
    ///
    /// Revert-check: `let now = time.conservative` in `ContentEvictionPass.runReporting`
    /// (written `time.latest`, the grace reads as ended and both files go).
    func testRun_deviceClockAhead_measuresTheGracesEndFromGmailsTime() async throws {
        defaults.set(now.addingTimeInterval(-80 * 86_400).timeIntervalSince1970, forKey: ContentEvictionGraceAnchor.key)
        let fixture = try makeMessage(daysOld: 200)
        let gmailNow = now
        let deviceAhead = now.addingTimeInterval(25 * 86_400)

        let outcome = await makePass(gmailTime: {
            ContentEvictionPass.GmailTime(conservative: gmailNow, latest: deviceAhead)
        }).runReporting(in: context)

        XCTAssertEqual(outcome.result, .done)
        XCTAssertEqual(outcome.report, ContentEvictionPass.Report())
        XCTAssertTrue(exists(fixture.bodyURL))
        XCTAssertTrue(exists(fixture.originalURL))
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
        // Gmail's time far enough ahead that the cutoff is past `later`: the file written after
        // the decision is still older than the cutoff, so only the decision check keeps it.
        let farAhead = now.addingTimeInterval(200 * 86_400)

        let outcome = await makePass(knownNow: { farAhead }, afterDecision: {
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

    /// A message whose date is past the age but whose files are new (stored again lately: taken
    /// out of Trash, put back) keeps them until the files themselves are older than the cutoff.
    ///
    /// Revert-check, one at a time: the `modified < writtenBefore` comparison in
    /// `HTMLContentHandler.removeEvictedBodyFile` (the body goes) and in
    /// `AttachmentCacheActor.evictOriginals` (the original goes).
    func testRun_oldMessageWhoseFilesAreNew_keepsThem() async throws {
        let restored = try makeMessage(daysOld: 200)
        let recently = now.addingTimeInterval(-3 * 86_400)
        for url in [restored.bodyURL, restored.originalURL, restored.previewURL] {
            try FileManager.default.setAttributes([.modificationDate: recently], ofItemAtPath: url.path)
        }
        let control = try makeMessage(daysOld: 200)

        let outcome = await makePass().runReporting(in: context)

        XCTAssertTrue(exists(restored.bodyURL))
        XCTAssertTrue(exists(restored.originalURL))
        XCTAssertFalse(exists(control.bodyURL))
        XCTAssertFalse(exists(control.originalURL))
        XCTAssertEqual(outcome.report, ContentEvictionPass.Report(evictedOriginals: 1, evictedBodies: 1))
        let markers = try storedMarkers(restored)
        XCTAssertFalse(markers.bodyEvicted)
        XCTAssertFalse(markers.originalEvicted)
    }

    /// A cancellation that comes during a chunk's reads (a sign-out's drain, a background
    /// task's expiry) removes nothing of that chunk and starts no other.
    ///
    /// Revert-check: the `Task.isCancelled` guard before the attachment pass's unlinks in
    /// `ContentEvictionPass.evictOriginals` (the first original goes; the body pass's guard has
    /// a test of its own below).
    ///
    /// HONEST SCOPE: the guard at the top of each pass's loop, which a cancellation arriving
    /// between chunks meets first, is not reached here: there is no seam between a chunk's
    /// marks and the next chunk's fetch, and without it the next chunk's guard before its
    /// unlinks still stops it.
    func testRun_cancelledDuringAChunksReads_removesNothingOfIt() async throws {
        let first = try makeMessage(daysOld: 300)
        let second = try makeMessage(daysOld: 200)
        let pass = makePass(chunkSize: 1, afterDecision: {
            withUnsafeCurrentTask { $0?.cancel() }
        })
        let context = self.context!

        let outcome = await Task { await pass.runReporting(in: context) }.value

        XCTAssertEqual(outcome.result, .stopped)
        XCTAssertEqual(outcome.report, ContentEvictionPass.Report())
        XCTAssertTrue(exists(first.originalURL))
        XCTAssertTrue(exists(first.bodyURL))
        XCTAssertTrue(exists(second.bodyURL))
        let markers = try storedMarkers(first)
        XCTAssertFalse(markers.bodyEvicted)
        XCTAssertFalse(markers.originalEvicted)
    }

    /// A cancellation during the body pass's reads, after the attachment pass removed what it
    /// could, removes no body: the body pass has a guard of its own.
    ///
    /// Revert-check: the `Task.isCancelled` guard before the body pass's unlinks in
    /// `ContentEvictionPass.evictBodies`.
    func testRun_cancelledDuringTheBodyPassReads_removesNoBody() async throws {
        let fixture = try makeMessage(daysOld: 200, attachment: false)
        let pass = makePass(afterDecision: {
            withUnsafeCurrentTask { $0?.cancel() }
        })
        let context = self.context!

        let outcome = await Task { await pass.runReporting(in: context) }.value

        XCTAssertEqual(outcome.result, .stopped)
        XCTAssertTrue(exists(fixture.bodyURL))
        XCTAssertFalse(try storedMarkers(fixture).bodyEvicted)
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
            writtenBefore: Date().addingTimeInterval(60),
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
    /// Revert-check, one at a time: in `ContentEvictionExclusions.read`, a send record's
    /// `conversationId`, a draft's `conversationId`, the on-screen conversations, the live
    /// pending-action targets and the downloading messages; or the `heldFilePaths` checks in
    /// `ContentEvictionPass.fetchAttachmentCandidates`. Each fixture is held by one of them
    /// alone. A send record's `id`, `remoteCommittedMessageId` and `conversationURI` have tests
    /// of their own below.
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

    /// A send record that names the message by its own ID (the optimistic row), by the echo's
    /// ID, or names its conversation by URI alone keeps that message's files. Each fixture is
    /// held by that one term only: the record names nothing else of it.
    ///
    /// Revert-check, one at a time: the record's `id`, `remoteCommittedMessageId` and
    /// `conversationURI` reads in `ContentEvictionExclusions.read` (that one fixture's files go).
    func testRun_sendRecordNamingTheMessageOrConversationOneWay_keepsItsFiles() async throws {
        let control = try makeMessage(daysOld: 200)
        let byID = try makeMessage(daysOld: 200)
        let byEcho = try makeMessage(daysOld: 200)
        let byURI = try makeMessage(daysOld: 200)
        let context = self.context!
        let now = self.now
        try context.performAndWait {
            let optimistic = OutboundSendMutationRecord(context: context)
            optimistic.id = byID.messageId
            optimistic.createdAt = now
            let echoed = OutboundSendMutationRecord(context: context)
            echoed.id = "optimistic-\(UUID().uuidString)"
            echoed.createdAt = now
            echoed.remoteCommittedMessageId = byEcho.messageId
            let anchored = OutboundSendMutationRecord(context: context)
            anchored.id = "optimistic-\(UUID().uuidString)"
            anchored.createdAt = now
            anchored.conversationURI = byURI.conversationObjectID.uriRepresentation().absoluteString
            try context.save()
        }

        let outcome = await makePass().runReporting(in: context)

        XCTAssertFalse(exists(control.bodyURL))
        XCTAssertFalse(exists(control.originalURL))
        for (name, fixture) in [("by its ID", byID), ("by the echo's ID", byEcho), ("by URI", byURI)] {
            XCTAssertTrue(exists(fixture.bodyURL), "\(name): body removed")
            XCTAssertTrue(exists(fixture.originalURL), "\(name): original removed")
        }
        XCTAssertEqual(outcome.report, ContentEvictionPass.Report(evictedOriginals: 1, evictedBodies: 1))
    }

    /// The user's own sent mail keeps its body and its attachments, whatever its age: the pass
    /// takes received mail only.
    ///
    /// Revert-check, one at a time: `isFromMe == NO` in
    /// `ContentEvictionPolicy.bodyCandidatePredicate` (the body goes) and `message.isFromMe ==
    /// NO` in `attachmentCandidatePredicate` (the original goes).
    func testRun_ownSentMessage_keepsItsFiles() async throws {
        let control = try makeMessage(daysOld: 200)
        let sent = try makeMessage(daysOld: 200, isFromMe: true)

        let outcome = await makePass().runReporting(in: context)

        XCTAssertFalse(exists(control.bodyURL))
        XCTAssertTrue(exists(sent.bodyURL))
        XCTAssertTrue(exists(sent.originalURL))
        XCTAssertEqual(outcome.report, ContentEvictionPass.Report(evictedOriginals: 1, evictedBodies: 1))
    }

    /// A message the user changed within `ContentEvictionPolicy.localModificationShield` (a
    /// read state or a label not yet sent to Gmail) keeps its files; one changed before the
    /// shield is removed like any other.
    ///
    /// Revert-check: `ContentEvictionPolicy.localModificationPredicate` (answered true for every
    /// row, the fresh one's files go; answered `localModifiedAt == nil`, the older one's stay).
    func testRun_freshLocalModification_keepsItsFiles_anOlderOneDoesNot() async throws {
        let fresh = try makeMessage(daysOld: 200, localModifiedAt: now.addingTimeInterval(-5 * 60))
        let older = try makeMessage(
            daysOld: 200,
            localModifiedAt: now.addingTimeInterval(-ContentEvictionPolicy.localModificationShield - 60)
        )

        let outcome = await makePass().runReporting(in: context)

        XCTAssertTrue(exists(fresh.bodyURL))
        XCTAssertTrue(exists(fresh.originalURL))
        XCTAssertFalse(exists(older.bodyURL))
        XCTAssertFalse(exists(older.originalURL))
        XCTAssertEqual(outcome.report, ContentEvictionPass.Report(evictedOriginals: 1, evictedBodies: 1))
    }

    /// A synthesized inline part (`local_inline_`), stored under a message-scoped `remote_`
    /// name like any received attachment, keeps its original: it comes back only by fetching
    /// its whole message, whose failure marks the row failed.
    ///
    /// Revert-check: `NOT (id BEGINSWITH "local_")` in
    /// `ContentEvictionPolicy.attachmentCandidatePredicate`.
    func testRun_synthesizedInlinePart_keepsItsOriginal() async throws {
        let inline = try makeMessage(daysOld: 200, remoteAttachmentID: "local_inline_\(UUID().uuidString)")

        let outcome = await makePass().runReporting(in: context)

        XCTAssertTrue(exists(inline.originalURL))
        XCTAssertEqual(outcome.report.evictedOriginals, 0)
    }

    /// A message with an inline image (an attachment with a Content-ID) keeps its body: the
    /// bubble's HTML analysis reads it to decide which inline images it hides and which it
    /// draws small, and an empty analysis draws them otherwise for good. Its original is
    /// removed as any other's: the analysis does not read originals.
    ///
    /// Revert-check: the Content-ID term of `ContentEvictionPolicy.bubbleReadsTheBody` (the
    /// body goes).
    func testRun_messageWithAnInlineImage_keepsItsBody() async throws {
        let inline = try makeMessage(daysOld: 200, attachmentContentID: "<photo@example.com>")

        let outcome = await makePass().runReporting(in: context)

        XCTAssertTrue(exists(inline.bodyURL))
        XCTAssertFalse(exists(inline.originalURL))
        XCTAssertEqual(outcome.report, ContentEvictionPass.Report(evictedOriginals: 1, evictedBodies: 0))
        XCTAssertFalse(try storedMarkers(inline).bodyEvicted)
    }

    /// A likely calendar invite keeps its body: the bubble's invite card is built from it, and
    /// without it the card is not drawn and its `.ics` shows as an attachment.
    ///
    /// Revert-check: the `isLikelyCalendarInvite` term of
    /// `ContentEvictionPolicy.bubbleReadsTheBody` (the body goes).
    func testRun_likelyCalendarInvite_keepsItsBody() async throws {
        let invite = try makeMessage(
            daysOld: 200,
            attachment: false,
            subject: "Invitation: Board sync @ Mon May 5, 2026 9:00am - 9:30am (EDT)",
            bodyText: "Invitation from Google Calendar\nBoard sync\nWhen\nMonday May 5, 2026 • 9:00am – 9:30am"
        )
        let control = try makeMessage(daysOld: 200, attachment: false)

        let outcome = await makePass().runReporting(in: context)

        XCTAssertTrue(exists(invite.bodyURL))
        XCTAssertFalse(exists(control.bodyURL))
        XCTAssertEqual(outcome.report.evictedBodies, 1)
    }

    // MARK: - Pacing

    /// The body pass stops asking whether a chunk's bubbles read their bodies once its time is
    /// spent, and the chunk ends before the first row it did not ask about: with no time at
    /// all, a chunk of ten takes one row a run, and the cursor leaves the others to the next.
    ///
    /// Revert-check: the deadline `break` in `ContentEvictionPass.messagesWhoseBubbleReadsTheBody`
    /// (the first run takes all three bodies).
    func testRun_budgetSpentWhileAskingAboutBubbles_endsTheChunkThere() async throws {
        let first = try makeMessage(daysOld: 300, attachment: false)
        let second = try makeMessage(daysOld: 250, attachment: false)
        let third = try makeMessage(daysOld: 200, attachment: false)
        let pass = makePass(passDurationBudget: .zero, chunkSize: 10)

        let firstRun = await pass.runReporting(in: context)

        XCTAssertEqual(firstRun.result, .moreToDo)
        XCTAssertEqual(firstRun.report.evictedBodies, 1)
        XCTAssertFalse(exists(first.bodyURL))
        XCTAssertTrue(exists(second.bodyURL))
        XCTAssertTrue(exists(third.bodyURL))

        _ = await pass.runReporting(in: context)
        _ = await pass.runReporting(in: context)
        XCTAssertFalse(exists(second.bodyURL))
        XCTAssertFalse(exists(third.bodyURL))
    }

    /// A body whose text is 50,000 characters of month words with no time, which the invite
    /// date pattern takes 55 s to search (iOS 27.0 simulator), is decided on in well under a
    /// second: the pass asks `mayBeLikelyCalendarInvite`, which has no such pattern.
    ///
    /// Revert-check: `mayBeLikelyCalendarInvite` replaced by `isLikelyCalendarInvite` in
    /// `ContentEvictionPolicy.bubbleReadsTheBody` (the run takes about a minute).
    ///
    /// HONEST SCOPE: the bound is a time, at about fifty times the cost measured with the
    /// superset; a much slower machine could fail it without a regression.
    func testRun_bodyTextFullOfMonthWords_isDecidedOnWithoutTheDatePattern() async throws {
        let fixture = try makeMessage(
            daysOld: 200,
            attachment: false,
            bodyText: String(repeating: "may ", count: 12_500)
        )
        let clock = ContinuousClock()

        var outcome: (result: StoreHygieneStep.Result, report: ContentEvictionPass.Report)?
        let elapsed = await clock.measure {
            outcome = await makePass().runReporting(in: context)
        }

        XCTAssertLessThan(elapsed, .seconds(2))
        XCTAssertEqual(outcome?.report.evictedBodies, 1)
        XCTAssertFalse(exists(fixture.bodyURL))
    }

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

    /// `knownNow` is both of `GmailTime`'s readings; `gmailTime`, where given, the two apart.
    private func makePass(
        knownNow: (@Sendable () -> Date?)? = nil,
        gmailTime: (@Sendable () -> ContentEvictionPass.GmailTime?)? = nil,
        onScreen: ContentEvictionExclusions.OnScreen = ContentEvictionExclusions.OnScreen(),
        passDurationBudget: Duration = .seconds(30),
        chunkSize: Int = ContentEvictionPolicy.chunkSize,
        afterDecision: @escaping @Sendable () async -> Void = {}
    ) -> ContentEvictionPass {
        let fixedNow = now
        let read = knownNow ?? { fixedNow }
        return ContentEvictionPass(
            htmlContentHandler: handler,
            attachmentFiles: attachmentFiles,
            knownNow: gmailTime ?? { read().map { ContentEvictionPass.GmailTime(conservative: $0, latest: $0) } },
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
        previewBytes: Int = 1_000,
        isFromMe: Bool = false,
        localModifiedAt: Date? = nil,
        remoteAttachmentID: String? = nil,
        attachmentContentID: String? = nil,
        subject: String? = nil,
        bodyText: String? = nil
    ) throws -> Fixture {
        let messageId = "evict-\(UUID().uuidString)"
        let bodyURL = messagesDirectory.appendingPathComponent("\(messageId).html")
        try FileManager.default.createDirectory(at: messagesDirectory, withIntermediateDirectories: true)
        try Data("<p>See you then</p>".utf8).write(to: bodyURL)

        let token = UUID().uuidString
        let attachmentId = remoteAttachmentID ?? "att-\(token)"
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
        // The files are dated with the message, as files written when it arrived are: the pass
        // keeps a file newer than its cutoff whatever the message's date.
        var fileURLs = [bodyURL]
        if attachment { fileURLs += [originalURL, previewURL] }
        for url in fileURLs {
            try FileManager.default.setAttributes([.modificationDate: internalDate], ofItemAtPath: url.path)
        }
        let viewedAt = viewedDaysAgo.map { now.addingTimeInterval(-Double($0) * 86_400) }
        let ids: (NSManagedObjectID, NSManagedObjectID?, NSManagedObjectID, UUID) = try context.performAndWait {
            let conversation = ConversationBuilder().build(in: context)
            let message = MessageBuilder()
                .withId(messageId)
                .withDate(internalDate)
                .inConversation(conversation)
                .build(in: context)
            message.lastViewedAt = viewedAt
            message.isFromMe = isFromMe
            message.localModifiedAt = localModifiedAt
            if let subject { message.subject = subject }
            if let bodyText { message.bodyText = bodyText }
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
                attachmentRow?.contentId = attachmentContentID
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
