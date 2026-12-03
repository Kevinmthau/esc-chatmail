import CoreData
import SwiftUI
import XCTest
@testable import esc_chatmail

/// A chat composer's finished files stored as rows off the main actor (architecture review
/// 2026-11, concurrency-model#3 (D)): `DraftAttachmentRowWriter`, its route
/// (`DraftAttachmentFinalizationRoutePolicy`), the leases that keep an ownerless row from the
/// daily sweeps while a composer holds it, the reclaim of one nobody holds, and the document
/// importer finishing a file through it.
///
/// The view contexts are main-queue ones that do not merge by themselves: what they have of a
/// write came from the writer's own merge. The sweep tests use a SQLite store, which the row
/// sweep's batch delete needs.
///
/// HONEST SCOPE: the writer's save is held on its queue (`LockedDraftWriteSeam`) to stand for a
/// save that waits for another context's commit; nothing here times the main thread. The photo
/// import's glue (`AttachmentPicker.appendFinishedPhoto`) is not run: a test cannot make a
/// `PhotosPickerItem`. It calls `finalize` with no placeholder, which is run here. Nothing here
/// reaches `DraftAttachmentRowWriteError.savedRowNotFound`: no test could make a row the writer
/// has just saved and merged vanish before the view context looks it up.
@MainActor
final class DraftAttachmentRowWriterTests: XCTestCase {
    // MARK: - Route

    /// Revert-check: answering `.offMainWriter(updating: nil)` for `.storedUnchanged` in
    /// `DraftAttachmentFinalizationRoutePolicy.route(for:)` fails the third assertion (a second
    /// row with the placeholder's `id`), and answering the writer for `.other` the fourth.
    func testRoute_eachPlaceholderState() {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let stored = AttachmentBuilder().withId("local_\(UUID().uuidString)").build(in: context)
        try? context.save()

        XCTAssertEqual(DraftAttachmentFinalizationRoutePolicy.route(for: .none), .offMainWriter(updating: nil))
        XCTAssertEqual(DraftAttachmentFinalizationRoutePolicy.route(for: .unsavedInsert), .offMainWriter(updating: nil))
        XCTAssertEqual(
            DraftAttachmentFinalizationRoutePolicy.route(for: .storedUnchanged(stored.objectID)),
            .offMainWriter(updating: stored.objectID)
        )
        XCTAssertEqual(DraftAttachmentFinalizationRoutePolicy.route(for: .other), .viewContext)
    }

    /// The placeholder is read as the view context holds it: unsaved, stored and untouched, or
    /// anything else.
    ///
    /// Revert-check: dropping `!placeholder.hasChanges` from `DraftAttachmentPlaceholderState.of`
    /// fails the fourth assertion.
    func testPlaceholderState_isReadFromTheViewContext() throws {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let other = stack.makeMainQueueViewContext()

        XCTAssertEqual(DraftAttachmentPlaceholderState.of(nil, in: context), .none)
        let inserted = AttachmentBuilder().withId("local_\(UUID().uuidString)").build(in: context)
        XCTAssertEqual(DraftAttachmentPlaceholderState.of(inserted, in: context), .unsavedInsert)
        try context.save()
        XCTAssertEqual(DraftAttachmentPlaceholderState.of(inserted, in: context), .storedUnchanged(inserted.objectID))
        inserted.filename = "renamed.pdf"
        XCTAssertEqual(DraftAttachmentPlaceholderState.of(inserted, in: context), .other, "A change not saved")
        XCTAssertEqual(DraftAttachmentPlaceholderState.of(inserted, in: other), .other, "Another context's")
        context.rollback()
        context.delete(inserted)
        XCTAssertEqual(DraftAttachmentPlaceholderState.of(inserted, in: context), .other, "Deleted")
    }

    // MARK: - Off the main thread

    /// The row is saved on the writer's queue, never the main thread, and reaches the view
    /// context before the call returns, which then has nothing unsaved.
    ///
    /// Revert-check: making `DraftAttachmentRowWriter.store` insert the row in the view context,
    /// unsaved, as every import did before (no `ViewContextMergingWriter`), never reaches the
    /// writer's hook: the attempt count is 0.
    func testStore_savesOffTheMainThread_andLeavesTheViewContextClean() async throws {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let seam = LockedDraftWriteSeam()
        let writer = DraftAttachmentRowWriter(leases: ComposeAttachmentLeaseRegistry(), willSave: seam.hook)
        let values = Self.values()

        let stored = try await writer.store(values, updating: nil, in: context)

        XCTAssertEqual(seam.attemptCount, 1, "The row was not written through the writer")
        XCTAssertEqual(seam.mainThreadAttemptCount, 0, "The row was saved on the main thread")
        XCTAssertFalse(context.hasChanges)
        XCTAssertFalse(stored.objectID.isTemporaryID)
        XCTAssertTrue(stored.managedObjectContext === context)
        XCTAssertEqual(try Self.storedRows(id: values.id, in: stack), [Self.summary(values)])
    }

    // MARK: - Leases and the reclaimer

    /// A row stored with no owner survives the daily row sweep while its writer lives, and its
    /// files the orphaned-file sweep's removal past the hour of grace; once the writer is gone,
    /// the sweep deletes the row and then its files: nothing is left for good.
    ///
    /// Revert-check: dropping `leases.protect` from `DraftAttachmentRowWriter.store` fails the
    /// first assertion of the row (the sweep deletes the composer's file), and dropping
    /// `leases.release` from its `deinit` fails the reclaim's.
    func testStoredRow_isLeasedWhileItsWriterLives_thenReclaimedWithItsFiles() async throws {
        let stack = TestCoreDataStack(storeKind: .sqlite)
        let context = stack.makeMainQueueViewContext()
        let leases = ComposeAttachmentLeaseRegistry()
        var writer: DraftAttachmentRowWriter? = DraftAttachmentRowWriter(leases: leases)
        let values = Self.values()
        let paths = try writeFiles(of: values)
        let stored = try await XCTUnwrap(writer).store(values, updating: nil, in: context)
        let storedID = stored.objectID

        XCTAssertFalse(try sweepRows(in: stack, leases: leases).contains(storedID), "The sweep deleted a composer's file")
        XCTAssertEqual(try Self.storedRows(id: values.id, in: stack).count, 1)
        try sweepFiles(paths, leases: leases)
        for path in paths {
            XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(AttachmentPaths.fullURL(for: path)).path))
        }

        // Declared, then set: Swift 6.4 asks for a `weak let` where a weak variable is only
        // initialized, which CI's Swift 6.3 may not take.
        weak var released: DraftAttachmentRowWriter?
        released = writer
        writer = nil
        XCTAssertNil(released, "Positive control: the writer is gone")

        XCTAssertTrue(try sweepRows(in: stack, leases: leases).contains(storedID), "The ownerless row was left for good")
        XCTAssertEqual(try Self.storedRows(id: values.id, in: stack).count, 0)
        try sweepFiles(paths, leases: leases)
        for path in paths {
            XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(AttachmentPaths.fullURL(for: path)).path))
        }
    }

    /// A composer handed a row another composer stored (a chat opened again, a reply that came
    /// back) leases it itself, so the row stays leased once the giver is gone.
    ///
    /// Revert-check: dropping `attachmentRowWriter.lease(attachments)` from the `didSet` of
    /// `ChatComposerState.attachments` fails this (the sweep deletes the row).
    func testComposerHandedARow_leasesIt_beforeTheGiverLetsItGo() async throws {
        let stack = TestCoreDataStack(storeKind: .sqlite)
        let context = stack.makeMainQueueViewContext()
        let leases = ComposeAttachmentLeaseRegistry()
        var giver: DraftAttachmentRowWriter? = DraftAttachmentRowWriter(leases: leases)
        let stored = try await XCTUnwrap(giver).store(Self.values(), updating: nil, in: context)
        let receiver = ChatComposerState(attachmentRowWriter: DraftAttachmentRowWriter(leases: leases))

        receiver.attachments = [stored]
        weak var released: DraftAttachmentRowWriter?
        released = giver
        giver = nil
        XCTAssertNil(released, "Positive control: the giver's writer is gone")

        XCTAssertFalse(try sweepRows(in: stack, leases: leases).contains(stored.objectID))
        XCTAssertEqual(receiver.attachments, [stored])
    }

    // MARK: - Finalizing a file of the composer

    /// The document import's placeholder, never saved, is replaced by the stored row with its
    /// `id`, and deleted unsaved: the view context is left with no object to save, so the draft
    /// save after it can be written off the main actor too
    /// (`testReplyDraftSave_afterADocumentImportThroughTheWriter_isSavedOffMain`).
    ///
    /// Revert-check: dropping `viewContext.delete(placeholder)` from
    /// `DraftAttachmentRowWriter.finalize` leaves the placeholder inserted: the view context
    /// has an object to save.
    func testFinalize_unsavedPlaceholder_isReplacedByTheStoredRow() async throws {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let composer = ComposerList()
        let writer = DraftAttachmentRowWriter(leases: ComposeAttachmentLeaseRegistry())
        let values = Self.values()
        let placeholder = Self.placeholder(id: values.id, in: context)
        composer.attachments = [placeholder]

        let finalized = await writer.finalize(
            values,
            placeholderID: values.id,
            in: composer.binding,
            viewContext: context,
            generation: AttachmentAccountWorkGeneration()
        )

        XCTAssertEqual(finalized, true)
        let shown = try XCTUnwrap(composer.attachments.first)
        XCTAssertEqual(composer.attachments.count, 1)
        XCTAssertFalse(shown === placeholder)
        XCTAssertEqual(shown.id, values.id)
        XCTAssertEqual(shown.localURL, values.localURL)
        XCTAssertFalse(shown.objectID.isTemporaryID)
        XCTAssertFalse(context.hasUnsavedObjectChanges, "The placeholder was left inserted")
        XCTAssertEqual(try Self.storedRows(id: values.id, in: stack), [Self.summary(values)])
    }

    /// A placeholder an unrelated save of the view context already stored is updated in place:
    /// the composer keeps the same row, and the store never holds two rows with its `id`.
    ///
    /// Revert-check: answering `.offMainWriter(updating: nil)` for `.storedUnchanged` in
    /// `DraftAttachmentFinalizationRoutePolicy.route(for:)` stores a second row with the `id`.
    func testFinalize_placeholderAlreadyStored_isUpdatedInPlace() async throws {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let composer = ComposerList()
        let writer = DraftAttachmentRowWriter(leases: ComposeAttachmentLeaseRegistry())
        let values = Self.values()
        let placeholder = Self.placeholder(id: values.id, in: context)
        try context.save()
        composer.attachments = [placeholder]

        let finalized = await writer.finalize(
            values,
            placeholderID: values.id,
            in: composer.binding,
            viewContext: context,
            generation: AttachmentAccountWorkGeneration()
        )

        XCTAssertEqual(finalized, true)
        XCTAssertTrue(composer.attachments.first === placeholder)
        XCTAssertEqual(placeholder.localURL, values.localURL, "The merge did not reach the composer's row")
        XCTAssertFalse(context.hasChanges)
        XCTAssertEqual(try Self.storedRows(id: values.id, in: stack), [Self.summary(values)])
    }

    /// A placeholder the user removed while its row was written (the strip's X, which deletes
    /// it in the view context, `ChatReplyBar.removeAttachment`): the row written for it is
    /// deleted again, and the next save of the view context leaves no row with its `id`.
    ///
    /// Revert-check: dropping `viewContext.delete(stored)` from
    /// `DraftAttachmentRowWriter.finalize` leaves the written row stored, ownerless.
    func testFinalize_placeholderRemovedDuringTheWrite_leavesNoRow() async throws {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let composer = ComposerList()
        let seam = LockedDraftWriteSeam()
        addTeardownBlock { seam.releaseHeldSave() }
        let writer = DraftAttachmentRowWriter(leases: ComposeAttachmentLeaseRegistry(), willSave: seam.hook)
        let values = Self.values()
        let placeholder = Self.placeholder(id: values.id, in: context)
        composer.attachments = [placeholder]
        seam.holdSave(attempt: 1)

        let finalize = Task {
            await writer.finalize(
                values,
                placeholderID: values.id,
                in: composer.binding,
                viewContext: context,
                generation: AttachmentAccountWorkGeneration()
            )
        }
        await waitUntil { seam.isHoldingSave }
        composer.attachments.removeAll { $0 === placeholder }
        context.delete(placeholder)
        seam.releaseHeldSave()
        let finalized = await finalize.value

        XCTAssertEqual(finalized, false)
        XCTAssertTrue(composer.attachments.isEmpty)
        try context.save()
        XCTAssertEqual(try Self.storedRows(id: values.id, in: stack), [])
    }

    /// Account teardown drains the write: the import's operation, which teardown cancels and
    /// awaits (`AttachmentAccountWorkRegistry.cancelAndAwaitAll`, from `AuthSession`'s
    /// `cleanupDownloads`), is still running while the row is written, and once teardown has
    /// begun the row reaches no composer and is deleted again in the view context.
    ///
    /// Revert-check: dropping `generation.isActive` from the guard after the write in
    /// `DraftAttachmentRowWriter.finalize` puts the stored row in the composer during teardown.
    ///
    /// HONEST SCOPE: the wait itself is the registry's drain, which this change does not touch;
    /// no mutation of the writer makes teardown pass the held write. What it shows is that the
    /// write runs inside a drained operation.
    func testFinalize_teardownDuringTheWrite_waitsForIt_andTheRowReachesNoComposer() async throws {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let composer = ComposerList()
        let seam = LockedDraftWriteSeam()
        addTeardownBlock { seam.releaseHeldSave() }
        let writer = DraftAttachmentRowWriter(leases: ComposeAttachmentLeaseRegistry(), willSave: seam.hook)
        let registry = AttachmentAccountWorkRegistry()
        let values = Self.values()
        let placeholder = Self.placeholder(id: values.id, in: context)
        composer.attachments = [placeholder]
        seam.holdSave(attempt: 1)
        let outcome = Outcome()

        let operation = try XCTUnwrap(registry.startOperation { generation in
            outcome.generation = generation
            outcome.finalized = await writer.finalize(
                values,
                placeholderID: values.id,
                in: composer.binding,
                viewContext: context,
                generation: generation
            )
        })
        await waitUntil { seam.isHoldingSave }
        let teardown = Task { await registry.cancelAndAwaitAll() }
        let drainedDuringTheWrite = await becomesTrue(within: 0.25) { registry.activeOperationCount == 0 }

        XCTAssertFalse(drainedDuringTheWrite, "Teardown went past a write still in flight")
        await waitUntilTeardownCancelled(outcome)
        seam.releaseHeldSave()
        await teardown.value
        await operation.value

        XCTAssertEqual(outcome.finalized, false)
        XCTAssertEqual(composer.attachments.count, 1)
        XCTAssertTrue(composer.attachments.first === placeholder, "The written row reached the composer during teardown")
        context.delete(placeholder)
        try context.save()
        XCTAssertEqual(try Self.storedRows(id: values.id, in: stack), [])
    }

    /// A photo, which shows no row until its file is written: the stored row is appended.
    ///
    /// Revert-check: dropping `attachments.wrappedValue.append(stored)` from
    /// `DraftAttachmentRowWriter.finalize` leaves the composer without the photo.
    func testFinalize_photoWithNoPlaceholder_isAppendedAsAStoredRow() async throws {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let composer = ComposerList()
        let writer = DraftAttachmentRowWriter(leases: ComposeAttachmentLeaseRegistry())
        let values = Self.values()

        let finalized = await writer.finalize(
            values,
            placeholderID: nil,
            in: composer.binding,
            viewContext: context,
            generation: AttachmentAccountWorkGeneration()
        )

        XCTAssertEqual(finalized, true)
        XCTAssertEqual(composer.attachments.map(\.id), [values.id])
        XCTAssertFalse(try XCTUnwrap(composer.attachments.first).objectID.isTemporaryID)
        XCTAssertFalse(context.hasUnsavedObjectChanges)
        XCTAssertEqual(try Self.storedRows(id: values.id, in: stack), [Self.summary(values)])
    }

    /// A photo whose import teardown cancelled during the write: it reaches no composer, and the
    /// row written for it is deleted again.
    ///
    /// Revert-check: dropping `viewContext.delete(stored)` from `DraftAttachmentRowWriter.finalize`
    /// leaves the photo's row stored with no owner.
    func testFinalize_photoCancelledDuringTheWrite_leavesNoRow() async throws {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let composer = ComposerList()
        let seam = LockedDraftWriteSeam()
        addTeardownBlock { seam.releaseHeldSave() }
        let writer = DraftAttachmentRowWriter(leases: ComposeAttachmentLeaseRegistry(), willSave: seam.hook)
        let registry = AttachmentAccountWorkRegistry()
        let values = Self.values()
        seam.holdSave(attempt: 1)
        let outcome = Outcome()

        let operation = try XCTUnwrap(registry.startOperation { generation in
            outcome.generation = generation
            outcome.finalized = await writer.finalize(
                values,
                placeholderID: nil,
                in: composer.binding,
                viewContext: context,
                generation: generation
            )
        })
        await waitUntil { seam.isHoldingSave }
        let teardown = Task { await registry.cancelAndAwaitAll() }
        await waitUntilTeardownCancelled(outcome)
        seam.releaseHeldSave()
        await teardown.value
        await operation.value

        XCTAssertEqual(outcome.finalized, false)
        XCTAssertTrue(composer.attachments.isEmpty)
        try context.save()
        XCTAssertEqual(try Self.storedRows(id: values.id, in: stack), [])
    }

    /// A placeholder an unrelated save of the view context stored after the route was read (as
    /// an unsaved insert): the write finds it by its `id` and updates it, so the store never holds
    /// two rows with that `id`.
    ///
    /// Revert-check: inserting a new row in `DraftAttachmentRowWriter.store` without the lookup
    /// by `id` leaves two stored rows with it.
    func testStore_aRowWithItsIDAlreadyStored_isUpdated_neverDuplicated() async throws {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let writer = DraftAttachmentRowWriter(leases: ComposeAttachmentLeaseRegistry())
        let values = Self.values()
        let placeholder = Self.placeholder(id: values.id, in: context)
        try context.save()

        let stored = try await writer.store(values, updating: nil, in: context)

        XCTAssertTrue(stored === placeholder, "The write made a row of its own")
        XCTAssertEqual(try Self.storedRows(id: values.id, in: stack), [Self.summary(values)])
    }

    /// A stored placeholder whose import teardown cancelled during the write: its row then names
    /// the files the import's clean-up removes, so it leaves the composer in the turn that learns
    /// of the cancellation, and is deleted, before any draft save could take it.
    ///
    /// Revert-check: dropping `attachments.wrappedValue.remove(at: index)` from
    /// `DraftAttachmentRowWriter.finalize` leaves the finished placeholder in the composer.
    func testFinalize_storedPlaceholderCancelledDuringTheWrite_leavesTheComposerInThatTurn() async throws {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let composer = ComposerList()
        let seam = LockedDraftWriteSeam()
        addTeardownBlock { seam.releaseHeldSave() }
        let writer = DraftAttachmentRowWriter(leases: ComposeAttachmentLeaseRegistry(), willSave: seam.hook)
        let registry = AttachmentAccountWorkRegistry()
        let values = Self.values()
        let placeholder = Self.placeholder(id: values.id, in: context)
        try context.save()
        composer.attachments = [placeholder]
        seam.holdSave(attempt: 1)
        let outcome = Outcome()

        let operation = try XCTUnwrap(registry.startOperation { generation in
            outcome.generation = generation
            outcome.finalized = await writer.finalize(
                values,
                placeholderID: values.id,
                in: composer.binding,
                viewContext: context,
                generation: generation
            )
            outcome.composerAfter = composer.attachments.count
        })
        await waitUntil { seam.isHoldingSave }
        XCTAssertTrue(writer.isFinalizing(placeholder), "Precondition: a composer's saves leave it out meanwhile")
        let teardown = Task { await registry.cancelAndAwaitAll() }
        await waitUntilTeardownCancelled(outcome)
        seam.releaseHeldSave()
        await teardown.value
        await operation.value

        XCTAssertEqual(outcome.finalized, false)
        XCTAssertEqual(outcome.composerAfter, 0, "The finished placeholder stayed in the composer")
        XCTAssertFalse(writer.isFinalizing(placeholder))
        XCTAssertTrue(placeholder.isDeleted)
        try context.save()
        XCTAssertEqual(try Self.storedRows(id: values.id, in: stack), [])
    }

    // MARK: - The document importer

    /// A real file dropped on a chat is finished through the composer's writer: the composer
    /// shows a stored row, saved off the main thread, with the view context left clean.
    ///
    /// Revert-check: dropping the `rowWriter` branch from
    /// `DocumentAttachmentImporter.finalizePlaceholder` finishes the placeholder in place: the
    /// writer is never reached and the row is an unsaved insert.
    func testDocumentImporter_withAWriter_finishesTheFileAsAStoredRow() async throws {
        let stack = TestCoreDataStack()
        let context = stack.makeMainQueueViewContext()
        let composer = ComposerList()
        let seam = LockedDraftWriteSeam()
        let writer = DraftAttachmentRowWriter(leases: ComposeAttachmentLeaseRegistry(), willSave: seam.hook)
        let registry = AttachmentAccountWorkRegistry()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DraftAttachmentRowWriterTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Dropped.pdf")
        try Data("%PDF-1.4 not really".utf8).write(to: url)
        var operations: [Task<Void, Never>?] = []

        DocumentAttachmentImporter(
            attachments: composer.binding,
            viewContext: context,
            onProcessingChanged: { _ in },
            onOperationChanged: { operations.append($0) },
            onImportFailures: { XCTFail("Import failed: \($0)") },
            registry: registry,
            securityScope: .ifOffered,
            rowWriter: writer
        )
        .importDocuments(at: [url])
        let operation = try XCTUnwrap(operations.first ?? nil)
        await operation.value

        let attachment = try XCTUnwrap(composer.attachments.first)
        defer {
            AttachmentPaths.deleteFile(at: attachment.localURL)
            AttachmentPaths.deleteFile(at: attachment.previewURL)
        }
        XCTAssertEqual(composer.attachments.count, 1)
        XCTAssertEqual(seam.attemptCount, 1, "The file was not finished through the writer")
        XCTAssertEqual(seam.mainThreadAttemptCount, 0)
        XCTAssertFalse(attachment.isInserted)
        XCTAssertFalse(attachment.objectID.isTemporaryID)
        XCTAssertFalse(context.hasUnsavedObjectChanges)
        XCTAssertEqual(attachment.filename, "Dropped.pdf")
        XCTAssertEqual(attachment.byteSize, 19)
        let saved = try XCTUnwrap(AttachmentPaths.fullURL(for: attachment.localURL))
        XCTAssertEqual(try Data(contentsOf: saved), Data("%PDF-1.4 not really".utf8))
        let id = try XCTUnwrap(attachment.id)
        XCTAssertEqual(try Self.storedRows(id: id, in: stack).count, 1)
    }

    // MARK: - Helpers

    /// A composer's list, as `ChatComposerState.attachments` is to the importers: a binding.
    @MainActor
    private final class ComposerList {
        var attachments: [Attachment] = []

        var binding: Binding<[Attachment]> {
            Binding(get: { self.attachments }, set: { self.attachments = $0 })
        }
    }

    @MainActor
    private final class Outcome {
        var finalized: Bool?
        var composerAfter: Int?
        /// The operation's own generation, which teardown cancels (`waitUntilTeardownCancelled`).
        var generation: AttachmentAccountWorkGeneration?
    }

    /// A stored row as the store holds it, read on a context of its own.
    private struct RowSummary: Equatable {
        let filename: String
        let mimeType: String
        let byteSize: Int64
        let localURL: String?
        let previewURL: String?
        let width: Int16
        let height: Int16
        let pageCount: Int16
        let stateRaw: String
        let hasOwner: Bool
    }

    private static func values(id: String = "local_\(UUID().uuidString)") -> DraftAttachmentRowValues {
        DraftAttachmentRowValues(
            id: id,
            filename: "Photo.jpg",
            mimeType: "image/jpeg",
            byteSize: 5,
            localURL: AttachmentPaths.originalPath(idOrUUID: id, ext: "jpg"),
            previewURL: AttachmentPaths.previewPath(idOrUUID: id),
            width: 640,
            height: 480,
            pageCount: 0
        )
    }

    private static func summary(_ values: DraftAttachmentRowValues) -> RowSummary {
        RowSummary(
            filename: values.filename,
            mimeType: values.mimeType,
            byteSize: values.byteSize,
            localURL: values.localURL,
            previewURL: values.previewURL,
            width: values.width,
            height: values.height,
            pageCount: values.pageCount,
            stateRaw: Attachment.State.queued.rawValue,
            hasOwner: false
        )
    }

    /// The document import's placeholder: its `id`, its source name and type, `queued`.
    private static func placeholder(id: String, in context: NSManagedObjectContext) -> Attachment {
        let attachment = Attachment(context: context)
        attachment.id = id
        attachment.filename = "Photo.heic"
        attachment.mimeType = "image/heic"
        attachment.stateRaw = Attachment.State.queued.rawValue
        return attachment
    }

    private static func storedRows(id: String, in stack: TestCoreDataStack) throws -> [RowSummary] {
        let context = stack.newBackgroundContext()
        return try context.performAndWait {
            let request = Attachment.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", id)
            return try context.fetch(request).map { row in
                RowSummary(
                    filename: row.filename,
                    mimeType: row.mimeType,
                    byteSize: row.byteSize,
                    localURL: row.localURL,
                    previewURL: row.previewURL,
                    width: row.width,
                    height: row.height,
                    pageCount: row.pageCount,
                    stateRaw: row.stateRaw,
                    hasOwner: row.message != nil || row.replyDraft != nil || row.composeDraft != nil
                )
            }
        }
    }

    /// The daily row sweep's delete, on a context of its own: the IDs it deleted.
    private func sweepRows(in stack: TestCoreDataStack, leases: ComposeAttachmentLeaseRegistry) throws -> [NSManagedObjectID] {
        let context = stack.newBackgroundContext()
        return try context.performAndWait {
            try DatabaseMaintenanceService.deleteOrphanedAttachments(in: context, leases: leases)
        }
    }

    /// The orphaned-file sweep's removal step for each of `paths`, which it reaches for a file
    /// no stored row names past the hour of grace.
    private func sweepFiles(_ paths: [String], leases: ComposeAttachmentLeaseRegistry) throws {
        for path in paths {
            let url = try XCTUnwrap(AttachmentPaths.fullURL(for: path))
            AttachmentDownloader.removeOrphanedFile(at: url, relativePath: path, leases: leases)
        }
    }

    /// The row's files, written as an import writes them, removed when the test ends.
    private func writeFiles(of values: DraftAttachmentRowValues) throws -> [String] {
        AttachmentPaths.setupDirectories()
        let paths = Array(values.filePaths)
        for path in paths {
            XCTAssertTrue(AttachmentPaths.saveData(Data("bytes".utf8), to: path))
            addTeardownBlock { AttachmentPaths.deleteFile(at: path) }
        }
        return paths
    }

    /// Whether `condition` becomes true within `duration`, without failing when it does not:
    /// for what must not happen while a save is held.
    private func becomesTrue(
        within duration: TimeInterval,
        pollIntervalNanoseconds: UInt64 = 10_000_000,
        condition: @escaping () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(duration)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
        return await condition()
    }

    /// Waits until teardown has cancelled the operation's own generation, before a test releases
    /// the held save. The writer reads `generation.isActive` after its save, so a save released
    /// once teardown's task is merely created, before it has run, finishes as an ordinary write
    /// and the test sees no cancellation: wait on an operation's own cancellation, never on
    /// starting teardown (`AttachmentAccountWorkRegistry.cancelAndAwaitAll`). Released at once,
    /// `testFinalize_photoCancelledDuringTheWrite_leavesNoRow` failed on CI on 2026-12-03
    /// (PR 670's first run: finalized, its row stored).
    private func waitUntilTeardownCancelled(
        _ outcome: Outcome,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await waitUntil(file: file, line: line) { outcome.generation?.isActive == false }
    }

    private func waitUntil(
        timeout: TimeInterval = 5.0,
        pollIntervalNanoseconds: UInt64 = 10_000_000,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @escaping () async -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while await !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for condition", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
    }
}
