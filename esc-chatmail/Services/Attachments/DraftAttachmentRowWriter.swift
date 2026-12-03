import CoreData
import Foundation
import SwiftUI

/// Stores a chat composer's finished files as rows off the main actor, and leases the files the
/// composer holds (architecture review 2026-11, concurrency-model#3 (D)).
///
/// Why: until 2026-12-02 an imported file was a row inserted in the view context and never saved
/// by its import, so the first draft save after it, and a send of it, both saved the view
/// context on the main actor, and beside a commit of 20,000 messages such a save waited for that
/// commit's write transaction: up to 1.3 s for a send's graph, 986 ms for a draft save (S2 store,
/// iOS 27.0 simulator). Stored here as its file is finalized, the row leaves the view context
/// with nothing unsaved, so the draft save goes through the writer (`ReplyDraftSaveRoutePolicy`)
/// and so can a reply that sends it (`OptimisticSendWriteRoutePolicy`). Compose sheets keep their
/// importers' view-context rows: they pass no writer.
///
/// What it changes is when a row becomes durable: at finalization, with no owner (no message,
/// no draft), until the next draft save makes it the draft's or a send's graph the message's.
/// Nothing a user sees changes, after a kill either: a file finalized and in no draft yet was not
/// in the reopened composer before (its row was unsaved) and is not now (no composer loads a row
/// with no owner). Three things keep that so:
/// - The lease. An ownerless row is what the daily row sweep deletes
///   (`DatabaseMaintenanceService.deleteOrphanedAttachments`, `AttachmentPredicates.orphaned`),
///   and its files then go with the orphaned-file sweep, unless a lease names it
///   (`ComposeAttachmentLeaseRegistry`, which both sweeps ask). This writer leases a row before
///   its save, and the composer's every app-made file whenever its list changes
///   (`ChatComposerState.attachments`), so a row handed to another composer (a chat opened
///   again, a reply that came back) is leased there before the one that gave it can let it go.
///   The lease is in memory and ends when this writer is deallocated, which its composer and an
///   import in flight both hold off. After a kill nothing leases the row, and the next daily
///   cleanup takes it and its files: that is the reclaimer, and nothing new was needed for it.
/// - The account boundary. A write is made only from an import's operation, which
///   `AttachmentAccountWorkRegistry` registers and account teardown cancels and drains
///   (`AuthSession`'s `cleanupDownloads`) before it resets the store and takes the files out of
///   use; the operation awaits the write, and its generation is asked before the write and
///   again after it, so a write's result never reaches a composer once teardown has begun.
/// - Nothing duplicated or left behind. A placeholder the store already has is updated, never
///   joined by a second row with its `id`; a row written for a placeholder the user removed
///   during the write, or for an import teardown cancelled, is deleted again in the view context
///   (which a kill before its save leaves to the row sweep, unleased). A write that throws saved
///   nothing, and the file is finalized in place as before.
///
/// The writer is a leaf (`ViewContextMergingWriter`): nothing inside it waits for the cleanup
/// gate, a conversation's turn, the run boundary or a lease. No gate is needed around it: a send
/// is refused while files are importing (`ChatComposerState.beginSending`), and a draft save
/// leaves out a file until its finalization has reached the composer
/// (`ChatViewModel.finalizedComposerAttachments`).
@MainActor
final class DraftAttachmentRowWriter {
    private let sessionID = UUID()
    private let leases: ComposeAttachmentLeaseRegistry
    /// Runs on the writer's queue just before a row is saved. Nil in the app: tests tell which
    /// thread saved, and hold the save while the main actor runs.
    private let willSave: (@Sendable (NSManagedObjectContext) -> Void)?

    /// Nonisolated, so a default argument can make one (`ChatComposerState.init`): it only
    /// stores its arguments.
    nonisolated init(
        leases: ComposeAttachmentLeaseRegistry = .shared,
        willSave: (@Sendable (NSManagedObjectContext) -> Void)? = nil
    ) {
        self.leases = leases
        self.willSave = willSave
    }

    deinit {
        leases.release(sessionID: sessionID)
    }

    /// Leases every file of the app's among `attachments` (`local_`), adding to what this writer
    /// leases already: a composer calls it with its whole list each time the list changes.
    func lease(_ attachments: [Attachment]) {
        for attachment in attachments where !attachment.isDeleted && attachment.managedObjectContext != nil {
            guard let attachmentID = attachment.attachmentId, attachmentID.hasPrefix("local_") else { continue }
            leases.protect(
                sessionID: sessionID,
                attachmentID: attachmentID,
                filePaths: Set([attachment.localURL, attachment.previewURL].compactMap { $0 })
            )
        }
    }

    /// Finalizes a file of `attachments` through the writer where the route allows it
    /// (`DraftAttachmentFinalizationRoutePolicy`): the row is stored, then, in one main-actor turn
    /// after its save has reached the view context, put in the place of the placeholder named
    /// `placeholderID`, or appended where there is none.
    ///
    /// - Returns: nil where nothing was written (the route is the view context's, or the write
    ///   threw and saved nothing): the caller finalizes the file as before. True where the
    ///   stored row is in the list. False where the generation has closed or the placeholder
    ///   has left the list: the row written for it is deleted again in the view context, and
    ///   the caller cleans up as when its own finalization finds that.
    func finalize(
        _ values: DraftAttachmentRowValues,
        placeholderID: String?,
        in attachments: Binding<[Attachment]>,
        viewContext: NSManagedObjectContext,
        generation: AttachmentAccountWorkGeneration
    ) async -> Bool? {
        guard generation.isActive else { return false }
        let placeholder: Attachment?
        if let placeholderID {
            guard let shown = attachments.wrappedValue.first(where: { $0.id == placeholderID }) else { return false }
            placeholder = shown
        } else {
            placeholder = nil
        }
        let route = DraftAttachmentFinalizationRoutePolicy.route(
            for: DraftAttachmentPlaceholderState.of(placeholder, in: viewContext)
        )
        guard case .offMainWriter(let storedPlaceholderID) = route else { return nil }

        let stored: Attachment
        do {
            stored = try await store(values, updating: storedPlaceholderID, in: viewContext)
        } catch {
            Log.error("Failed to store a draft attachment off the main actor", category: .attachment, error: error)
            return nil
        }

        // The write's save has reached the view context; the rest is this one turn.
        let index = placeholder.flatMap { placeholder in
            attachments.wrappedValue.firstIndex { $0 === placeholder }
        }
        guard generation.isActive, placeholder == nil || index != nil else {
            if stored !== placeholder, !stored.isDeleted {
                viewContext.delete(stored)
            }
            return false
        }
        if let index, let placeholder {
            if stored !== placeholder {
                attachments.wrappedValue[index] = stored
                // An unsaved insert: deleted, it leaves no object for the view context to save,
                // which the next draft save's and send's routes read
                // (`NSManagedObjectContext.hasUnsavedObjectChanges`; `hasChanges` stays true).
                viewContext.delete(placeholder)
                viewContext.processPendingChanges()
            }
        } else {
            attachments.wrappedValue.append(stored)
        }
        return true
    }

    /// Leases the row, then stores it through `ViewContextMergingWriter`: inserted, or the
    /// stored placeholder `storedRowID` updated. Answers the view context's copy, which the
    /// writer's merge has given it by then. Throws, having saved nothing, where the write
    /// fails, the stored placeholder included where another context has deleted it.
    func store(
        _ values: DraftAttachmentRowValues,
        updating storedRowID: NSManagedObjectID?,
        in viewContext: NSManagedObjectContext
    ) async throws -> Attachment {
        // Before the save: a row with no owner and no lease is the row sweep's.
        leases.protect(sessionID: sessionID, attachmentID: values.id, filePaths: values.filePaths)
        let willSave = self.willSave
        let objectID = try await ViewContextMergingWriter(viewContext: viewContext).write { context in
            let row: Attachment
            if let storedRowID {
                guard let existing = try context.existingObject(with: storedRowID) as? Attachment else {
                    throw DraftAttachmentRowWriteError.storedPlaceholderMissing
                }
                row = existing
            } else {
                row = Attachment(context: context)
            }
            values.apply(to: row)
            if row.objectID.isTemporaryID {
                try context.obtainPermanentIDs(for: [row])
            }
            willSave?(context)
            return row.objectID
        }
        guard let attachment = try viewContext.existingObject(with: objectID) as? Attachment else {
            throw DraftAttachmentRowWriteError.storedPlaceholderMissing
        }
        return attachment
    }
}
