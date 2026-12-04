#if os(iOS)
import XCTest
@testable import esc_chatmail

/// One run of `AttachmentQuickLookModifier`'s iOS `.task(id:)`
/// (`AttachmentQuickLookModifier.presentRequestedQuickLook`), driven with an injected presenter.
///
/// SwiftUI starts that task again each time its view appears, and a full-screen Quick Look makes
/// the chat under it disappear and appear again while Quick Look closes. Calling the run a second
/// time with the same stored state is that restart.
///
/// Fixtures go through a main-queue context from `TestCoreDataStack.makeMainQueueViewContext()`,
/// because `QuickLookPresentation` reads its `Attachment` objects without `perform`.
///
/// HONEST SCOPE: the restart itself is SwiftUI's and UIKit's timing on a device (the chat appears
/// again before `previewControllerDidDismiss`); no test here mounts the view or presents a real
/// Quick Look.
@MainActor
final class AttachmentQuickLookPresentRunTests: XCTestCase {
    /// The stored request and what the injected presenter was asked to show. A class, so the
    /// run's closures share it.
    private final class Probe {
        var request: QuickLookPresentation?
        var presentedIDs: [QuickLookPresentation.ID] = []
    }

    /// Opening an attachment and closing it must not open it again.
    ///
    /// Revert-check: keeping the state after a presented run (the earlier `outcome != .presented`
    /// term of `QuickLookPresentationPolicy.shouldClearAfterPresentAttempt`, or no `clear()` in
    /// `presentRequestedQuickLook` after a presented outcome) makes this fail: the restart
    /// presents the attachment a second time.
    func testPresentRequestedQuickLook_presentedThenTaskRestartsAsChatReappears_presentsOnce() async throws {
        let presentation = try makePresentation()
        let probe = Probe()
        probe.request = presentation

        await run(probe, outcome: .presented)
        XCTAssertNil(probe.request, "A presented request was kept, so the task's restart presents it again")

        await run(probe, outcome: .presented)
        XCTAssertEqual(probe.presentedIDs, [presentation.id])
    }

    func testPresentRequestedQuickLook_noPresenter_clearsRequest() async throws {
        let probe = Probe()
        probe.request = try makePresentation()

        await run(probe, outcome: .noPresenter)

        XCTAssertNil(probe.request)
    }

    /// Revert-check: removing `current == attempted` from
    /// `QuickLookPresentationPolicy.shouldClearAfterPresentAttempt` makes this fail: the replaced
    /// run clears the newer tap's request before its own run can present it.
    func testPresentRequestedQuickLook_replacedByNewerTapWhileWaiting_keepsNewerRequest() async throws {
        let first = try makePresentation()
        let newer = try makePresentation()
        let probe = Probe()
        probe.request = first

        await AttachmentQuickLookModifier.presentRequestedQuickLook(
            current: { probe.request },
            clear: { probe.request = nil },
            present: { attempted in
                probe.presentedIDs.append(attempted.id)
                probe.request = newer
                return .cancelled
            }
        )

        XCTAssertEqual(probe.presentedIDs, [first.id])
        XCTAssertEqual(probe.request?.id, newer.id)
    }

    func testPresentRequestedQuickLook_noRequest_presentsNothing() async {
        let probe = Probe()

        await run(probe, outcome: .presented)

        XCTAssertEqual(probe.presentedIDs, [])
        XCTAssertNil(probe.request)
    }

    private func run(_ probe: Probe, outcome: TopPresentableViewController.Outcome) async {
        await AttachmentQuickLookModifier.presentRequestedQuickLook(
            current: { probe.request },
            clear: { probe.request = nil },
            present: { attempted in
                probe.presentedIDs.append(attempted.id)
                return outcome
            }
        )
    }

    /// A presentation of one downloaded attachment whose file is on disk, removed at teardown.
    private func makePresentation() throws -> QuickLookPresentation {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let message = MessageBuilder()
            .withId("quick-look-run-\(UUID().uuidString)")
            .withAttachments()
            .build(in: context)
        let attachmentID = "quick-look-run-attachment"
        let path = AttachmentPaths.originalPath(
            messageId: message.id,
            attachmentId: attachmentID,
            ext: "pdf"
        )
        let attachment = AttachmentBuilder()
            .withId(attachmentID)
            .withFilename("opened.pdf")
            .withMimeType("application/pdf")
            .withLocalURL(path)
            .downloaded()
            .forMessage(message)
            .build(in: context)

        AttachmentPaths.setupDirectories()
        XCTAssertTrue(AttachmentPaths.saveData(Data("opened".utf8), to: path))
        addTeardownBlock {
            AttachmentPaths.deleteFile(at: path)
        }

        return try XCTUnwrap(
            QuickLookPresentation(attachments: [attachment], selectedAttachment: attachment)
        )
    }
}
#endif
