import XCTest
import CoreData
@testable import esc_chatmail

/// The rules of the content eviction pass that need no store (`ContentEvictionPolicy`,
/// `ContentEvictionGraceAnchor`), and where its step sits among the store-hygiene steps.
final class ContentEvictionPolicyTests: XCTestCase {
    /// The body predicate's verdict term matches exactly the two values that read as known
    /// under the current epoch, and none under the next one, so an epoch bump cannot leave it
    /// matching stale verdicts.
    ///
    /// Revert-check: `knownVerdictValues` written out as `[8, 9]` (or any fixed pair) fails the
    /// next-epoch half.
    func testKnownVerdictValues_areExactlyTheCurrentEpochsTwoKnownValues() {
        let epoch = CacheVersioning.richContentVerdictEpoch
        let known = Set(ContentEvictionPolicy.knownVerdictValues())
        let decodedKnown = Set((Int16(0)...Int16(64)).filter {
            RichContentVerdict(storedValue: $0) != .unknown
        })

        XCTAssertEqual(known, decodedKnown)
        XCTAssertEqual(known.count, 2)
        let nextEpoch = Set(ContentEvictionPolicy.knownVerdictValues(epoch: epoch + 1))
        XCTAssertTrue(known.isDisjoint(with: nextEpoch))
        XCTAssertTrue(nextEpoch.allSatisfy { RichContentVerdict(storedValue: $0, epoch: epoch + 1) != .unknown })
    }

    /// The store predicate's path prefix is the redownloadable rule's own spelling: a path it
    /// matches passes `isRedownloadable`, and a `local_` path or one outside `Attachments` does
    /// not match it.
    ///
    /// Revert-check: `AttachmentPaths.redownloadableOriginalPathPrefix` built from anything but
    /// `attachmentsFolder` and the remote prefix.
    func testRedownloadablePrefix_isNarrowerThanTheRule_neverWider() {
        let prefix = AttachmentPaths.redownloadableOriginalPathPrefix
        let matching = "\(prefix)abc_def.jpg"
        let local = "\(AttachmentPaths.attachmentsFolder)/local_abc.jpg"
        let preview = "\(AttachmentPaths.previewsFolder)/remote_abc.jpg"

        XCTAssertTrue(AttachmentPaths.isRedownloadable(matching))
        XCTAssertFalse(local.hasPrefix(prefix))
        XCTAssertFalse(preview.hasPrefix(prefix))
        XCTAssertFalse(AttachmentPaths.isRedownloadable(local))
    }

    /// A transparent logo's view reads its original, a path the rule refuses is refused, and so
    /// is a legacy ID-only path, whatever the predicate let through.
    ///
    /// Revert-check: any guard in `ContentEvictionPolicy.admitsAttachment`.
    func testAdmitsAttachment_refusesALogoALocalPathAndALegacyPath() {
        let original = AttachmentPaths.originalPath(messageId: "m1", attachmentId: "a1", ext: "jpg")
        let preview = AttachmentPaths.previewPath(messageId: "m1", attachmentId: "a1")
        func admits(_ originalPath: String, _ previewPath: String, _ mimeType: String) -> Bool {
            ContentEvictionPolicy.admitsAttachment(
                originalPath: originalPath, previewPath: previewPath,
                messageId: "m1", attachmentId: "a1",
                width: 3_000, height: 2_000, mimeType: mimeType
            )
        }

        XCTAssertTrue(admits(original, preview, "image/jpeg"))
        XCTAssertFalse(admits(original, preview, "image/png"), "A transparent logo's view reads its original")
        XCTAssertFalse(admits("\(AttachmentPaths.attachmentsFolder)/local_x.jpg", preview, "image/jpeg"))
        XCTAssertFalse(admits(AttachmentPaths.originalPath(idOrUUID: "remote_a1", ext: "jpg"), preview, "image/jpeg"))
        XCTAssertFalse(admits(original, AttachmentPaths.previewPath(idOrUUID: "a1"), "image/jpeg"))
    }

    /// The grace ends exactly `graceInterval` after the anchor.
    ///
    /// Revert-check: `>=` in `ContentEvictionGraceAnchor.graceHasEnded` read as `>` fails the
    /// boundary.
    /// The pass's clock reading from an estimate: the earlier of the device's time and Gmail's
    /// is the one the cutoff and the grace are measured against, the later the one the anchor
    /// is written with, whichever clock is ahead; nil while no Gmail time is recorded.
    ///
    /// Revert-check, one at a time: in `ContentEvictionPass.gmailTime`, `min` written `max`
    /// (or the two fields swapped), and `stampDate` replaced by the device's time.
    ///
    /// HONEST SCOPE: `gmailTimeIfKnown`, the app's closure over `ServerClockEstimate.shared` and
    /// `Date()`, is not run here: the shared estimate is the process's, fed by every response.
    func testGmailTime_isTheEarlierClockForTheCutoff_andTheLaterForTheAnchor() {
        let server = Date(timeIntervalSince1970: 1_800_000_000)
        for device in [server.addingTimeInterval(25 * 86_400), server.addingTimeInterval(-10 * 86_400)] {
            let estimate = ServerClockEstimate(deviceNow: { device }, elapsed: { .zero })
            XCTAssertNil(ContentEvictionPass.gmailTime(estimate: estimate, deviceNow: device))
            estimate.record(serverDate: server)

            let time = ContentEvictionPass.gmailTime(estimate: estimate, deviceNow: device)

            XCTAssertEqual(time?.conservative, min(device, server))
            XCTAssertEqual(time?.latest, max(device, server))
        }
    }

    /// `mayBeLikelyCalendarInvite`, which the pass asks in place of `isLikelyCalendarInvite`,
    /// answers true for each way a message is a likely invite, and for an invite's subject and
    /// structure with no date the pattern would find; a message with none of the signals is not.
    ///
    /// Revert-check, one at a time: the calendar-attachment term, the Google Calendar marker
    /// term and the subject-and-structure term of `Message.mayBeLikelyCalendarInvite`.
    func testMayBeLikelyCalendarInvite_isTrueWhereverIsLikelyCalendarInviteIs() throws {
        let stack = TestCoreDataStack()
        let context = stack.newBackgroundContext()
        try context.performAndWait {
            func message(subject: String, body: String, calendarFile: Bool = false) -> Message {
                let message = MessageBuilder()
                    .withId("maybe-invite-\(UUID().uuidString)")
                    .withSubject(subject)
                    .withSnippet("")
                    .withBody(body)
                    .build(in: context)
                if calendarFile {
                    _ = AttachmentBuilder()
                        .withId("ics-\(UUID().uuidString)")
                        .withFilename("invite.ics")
                        .withMimeType("text/calendar")
                        .forMessage(message)
                        .build(in: context)
                }
                return message
            }
            let marker = message(subject: "Board sync", body: "Invitation from Google Calendar\nBoard sync")
            let calendarFile = message(subject: "Invitation: Board sync", body: "See you", calendarFile: true)
            let subjectStructureAndDate = message(
                subject: "Invitation: Board sync",
                body: "Board sync\nWhen\nMonday May 5, 2026 9:00am - 9:30am\nWhere\nRoom 4"
            )
            let subjectAndStructureOnly = message(subject: "Invitation: Board sync", body: "Board sync\nWhen\nsoon\nWhere\nRoom 4")
            let plain = message(subject: "Lunch?", body: "Are you free on Monday?")
            try context.save()

            for (name, invite) in [("marker", marker), ("calendar file", calendarFile), ("subject, structure, date", subjectStructureAndDate)] {
                XCTAssertTrue(invite.isLikelyCalendarInvite, "\(name): the fixture is no invite")
                XCTAssertTrue(invite.mayBeLikelyCalendarInvite, name)
            }
            XCTAssertFalse(subjectAndStructureOnly.isLikelyCalendarInvite)
            XCTAssertTrue(subjectAndStructureOnly.mayBeLikelyCalendarInvite)
            XCTAssertFalse(plain.isLikelyCalendarInvite)
            XCTAssertFalse(plain.mayBeLikelyCalendarInvite)
        }
    }

    func testGraceHasEnded_onBothSidesOfTheInterval() {
        let anchor = Date(timeIntervalSince1970: 1_800_000_000)
        let end = anchor.addingTimeInterval(ContentEvictionPolicy.graceInterval)

        XCTAssertFalse(ContentEvictionGraceAnchor.graceHasEnded(anchor: anchor, now: end.addingTimeInterval(-1)))
        XCTAssertTrue(ContentEvictionGraceAnchor.graceHasEnded(anchor: anchor, now: end))
        XCTAssertEqual(ContentEvictionPolicy.graceInterval, 90 * 86_400)
    }

    /// The anchor is written once and never moved.
    ///
    /// Revert-check: `ContentEvictionGraceAnchor.anchor(recordingIfAbsent:)` without its stored
    /// read.
    func testGraceAnchor_isWrittenOnce() throws {
        let suite = "ContentEvictionPolicyTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let anchor = ContentEvictionGraceAnchor(defaults: defaults)
        let first = Date(timeIntervalSince1970: 1_800_000_000)

        XCTAssertEqual(anchor.anchor(recordingIfAbsent: first), first)
        XCTAssertEqual(anchor.anchor(recordingIfAbsent: first.addingTimeInterval(86_400)), first)
        XCTAssertEqual(anchor.anchor(recordingIfAbsent: first.addingTimeInterval(-86_400)), first)
    }

    /// The step runs after the history purge when a pass is given, and is left out when none
    /// is, which is the default under unit tests.
    ///
    /// Revert-check: the `if let contentEviction` block in
    /// `DataCleanupService.storeHygieneSteps()`, or `ContentEvictionPass.app` without its
    /// unit-test nil.
    func testStoreHygieneSteps_evictionFollowsThePurge_andIsOutUnderUnitTestsByDefault() {
        let suite = "ContentEvictionPolicyTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let pass = ContentEvictionPass(defaults: defaults)

        let withPass = DataCleanupService(maintenanceScheduleDefaults: defaults, contentEviction: pass)
        let byDefault = DataCleanupService(maintenanceScheduleDefaults: defaults)

        XCTAssertEqual(withPass.storeHygieneSteps().map(\.job), [.historyPurge, .contentEviction])
        XCTAssertEqual(byDefault.storeHygieneSteps().map(\.job), [.historyPurge])
        XCTAssertNil(ContentEvictionPass.app)
    }
}
