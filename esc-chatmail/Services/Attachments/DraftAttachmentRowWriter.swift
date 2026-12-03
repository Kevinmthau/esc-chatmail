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
///   joined by a second row with its `id` (but for `store`'s HONEST SCOPE); a row written for a placeholder the user removed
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
    /// The `id`s of the files `finalize` is writing, until it has asked the generation again
    /// after the write (`isFinalizing`).
    private var finalizingIDs: Set<String> = []
#if DEBUG
    /// Runs on the writer's queue just before a row is saved. Nil in the app: tests tell which
    /// thread saved, and hold the save while the main actor runs.
    var willSave: (@Sendable (NSManagedObjectContext) -> Void)?
#else
    private let willSave: (@Sendable (NSManagedObjectContext) -> Void)?
#endif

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

    /// Whether `finalize` is writing this file's row and has not yet decided where it goes. A
    /// composer's draft saves and hand-over leave such a file out
    /// (`ChatViewModel.finalizedComposerAttachments`): a placeholder the store already has is
    /// updated in place, and the app's automatic merge gives the composer's copy its finished
    /// values in a main-queue block of its own, before `finalize` resumes, so a save between the
    /// two saw a finished file that a cancelled import then removes, and the draft kept a file
    /// with no bytes (review of concurrency-model#3 (D)).
    func isFinalizing(_ attachment: Attachment) -> Bool {
        attachment.id.map(finalizingIDs.contains) ?? false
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
    ///   has left the list, or the saved row cannot be found: the row written is deleted again
    ///   in the view context (a stored placeholder taken out of the list in the same turn, since
    ///   it names the files the caller's clean-up then removes), and the caller cleans up as
    ///   when its own finalization finds that.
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

        // Until the generation is asked again below, in the turn that decides where the row goes.
        finalizingIDs.insert(values.id)
        defer { finalizingIDs.remove(values.id) }
        let stored: Attachment
        do {
            stored = try await store(values, updating: storedPlaceholderID, in: viewContext)
        } catch DraftAttachmentRowWriteError.savedRowNotFound {
            // Saved: finishing it in place too would make a second row with its `id`. The row
            // has no owner and is leased, so the sweep takes it once this writer is gone.
            Log.error("A draft attachment stored off the main actor was not found after its save", category: .attachment)
            return false
        } catch {
            Log.error("Failed to store a draft attachment off the main actor", category: .attachment, error: error)
            return nil
        }

        // The write's save has reached the view context; the rest is this one turn.
        let index = placeholder.flatMap { placeholder in
            attachments.wrappedValue.firstIndex { $0 === placeholder }
        }
        guard generation.isActive, placeholder == nil || index != nil else {
            if let index, stored === placeholder {
                // The stored placeholder now names the files the caller's clean-up removes: it
                // leaves the composer in this turn, before any save can take it into a draft.
                attachments.wrappedValue.remove(at: index)
            }
            if !stored.isDeleted {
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

    /// Leases the row, then stores it through `ViewContextMergingWriter`: the stored placeholder
    /// `storedRowID` updated, or else a row with the `id` the store already has (a placeholder an
    /// unrelated save of the view context stored since the route was read) updated, or else a
    /// new row. Answers the view context's copy, which the writer's merge has given it by then.
    /// Throws, having saved nothing, where the write fails, the stored placeholder included
    /// where another context has deleted it; throws `savedRowNotFound`, having saved, where the
    /// view context cannot find the row saved.
    ///
    /// HONEST SCOPE: a save of the view context that stores the placeholder between the write's
    /// lookup and its own save still leaves two rows with the `id` until the view context's next
    /// save, which deletes the placeholder (`finalize` deletes it unsaved); after a kill both
    /// have no owner, and the sweep takes them.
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
                let request = Attachment.fetchRequest()
                request.predicate = NSPredicate(format: "id == %@", values.id)
                request.fetchLimit = 1
                row = try context.fetch(request).first ?? Attachment(context: context)
            }
            values.apply(to: row)
            if row.objectID.isTemporaryID {
                try context.obtainPermanentIDs(for: [row])
            }
            willSave?(context)
            return row.objectID
        }
        guard let attachment = try? viewContext.existingObject(with: objectID) as? Attachment else {
            throw DraftAttachmentRowWriteError.savedRowNotFound
        }
        return attachment
    }
}
