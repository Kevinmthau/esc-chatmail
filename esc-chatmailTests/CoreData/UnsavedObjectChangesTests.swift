import CoreData
import XCTest
@testable import esc_chatmail

/// `NSManagedObjectContext.hasUnsavedObjectChanges`, which the off-main write routes read for the
/// view context in place of `hasChanges` (architecture review 2026-11, concurrency-model#3 (D)):
/// an object inserted and deleted before any save leaves `hasChanges` true with nothing to save,
/// and a chat composer's document import does that to its placeholder
/// (`DraftAttachmentRowWriter.finalize`).
@MainActor
final class UnsavedObjectChangesTests: XCTestCase {
    /// Revert-check: making `hasUnsavedObjectChanges` answer `hasChanges` fails the second
    /// assertion.
    func testInsertThenDeleteUnsaved_leavesHasChangesTrue_butNoObjectToSave() {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let placeholder = Attachment(context: context)
        placeholder.id = "local_\(UUID().uuidString)"
        XCTAssertTrue(context.hasUnsavedObjectChanges, "Positive control: an insert is one")

        context.delete(placeholder)
        context.processPendingChanges()

        // Core Data's: if this ever reads false, the helper is no longer needed.
        XCTAssertTrue(context.hasChanges, "Measured 2026-12-02 on iOS 27.0: still true")
        XCTAssertFalse(context.hasUnsavedObjectChanges)
    }

    /// What a save would write still counts: a change of a stored row, and a deletion merged in
    /// from another context's save while the context holds the row (the routes' documented
    /// limit, which reading the sets leaves as it was).
    ///
    /// Revert-check: dropping `!deletedObjects.isEmpty` from `hasUnsavedObjectChanges` fails the
    /// last assertion.
    func testAChangeAndAMergedDeletion_stillCount() throws {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let row = AttachmentBuilder().withId("local_\(UUID().uuidString)").build(in: context)
        try context.save()
        XCTAssertFalse(context.hasUnsavedObjectChanges)

        row.filename = "renamed.pdf"
        XCTAssertTrue(context.hasUnsavedObjectChanges, "A change of a stored row")
        context.rollback()
        XCTAssertFalse(context.hasUnsavedObjectChanges)

        let other = stack.newBackgroundContext()
        let objectID = row.objectID
        let saved = SavedNotification()
        let observer = NotificationCenter.default.addObserver(
            forName: .NSManagedObjectContextDidSave,
            object: other,
            queue: nil
        ) { saved.record($0) }
        defer { NotificationCenter.default.removeObserver(observer) }
        try other.performAndWait {
            other.delete(try other.existingObject(with: objectID))
            try other.save()
        }
        context.mergeChanges(fromContextDidSave: try XCTUnwrap(saved.notification))

        XCTAssertTrue(context.hasUnsavedObjectChanges, "A merged deletion of a row the context holds")
        withExtendedLifetime(row) {}
    }
}

/// The other context's did-save notification, posted on its queue and read after its
/// `performAndWait` has returned. `@unchecked Sendable`: `lock` guards it.
private final class SavedNotification: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Notification?

    var notification: Notification? {
        lock.withLock { stored }
    }

    func record(_ notification: Notification) {
        lock.withLock { stored = notification }
    }
}
