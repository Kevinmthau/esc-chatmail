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
