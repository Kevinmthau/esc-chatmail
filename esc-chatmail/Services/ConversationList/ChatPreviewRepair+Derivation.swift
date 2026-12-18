import Foundation

extension ChatPreviewRepair {
    /// One batch read and derived with no cleanup-sensitive gate held, for
    /// `applyDerivation(_:in:)` to write under it (architecture review 2026-11,
    /// content-pipeline-cpu#3). Until 2026-11-29 a batch read every row's HTML
    /// and derived its preview inside the gate that optimistic sends and draft
    /// saves wait on. The derivation carries values only, never managed
    /// objects: the apply step runs on a context of its own, which reads the
    /// rows as the store has them when it takes the gate.
    struct Derivation: Sendable {
        /// A row the derive step read.
        struct Row: Sendable, Equatable {
            let messageID: String
            /// The row's `chatPreviewText` as the derive step read it. The apply
            /// step writes only where the row still holds it, so a preview ingest
            /// wrote meanwhile is never overwritten.
            let seenPreview: String?
            /// The preview to store: non-blank and different from `seenPreview`.
            /// Nil where the row keeps its own (no local HTML, an empty or
            /// unchanged derivation, a quarantined row, a deferred row).
            let derivedPreview: String?
            /// Main scan: the row's conversation had a pending send when the derive
            /// step read it, so it was not derived and its conversation is deferred.
            let wasDeferred: Bool
            /// The row's `cleanedSnippet` as the derive step read it, the snippet's
            /// `seenPreview`: the apply step writes it only where the row still holds it.
            var seenCleanedSnippet: String?
            /// The snippet to store (`MessageProcessor.deriveHTMLCleanedSnippet`), non-blank
            /// and different from `seenCleanedSnippet`. Only the re-derivation pass derives
            /// one; nil wherever `derivedPreview` would be nil for want of a derivation, and
            /// where the snippet is unchanged.
            var derivedCleanedSnippet: String?
        }

        /// A deferred conversation the retry sweep examined, in sweep order.
        struct RetryEntry: Sendable {
            enum Outcome: Sendable {
                /// The conversation, or a survivor of its hash, had a pending send.
                case pending
                /// Nothing left to find.
                case gone
                /// The rows read, in ID order. `finished` when the scope had no row
                /// beyond them; otherwise the batch's budget ran out inside it.
                case rows([Row], finished: Bool)
            }

            let entry: DeferredConversation
            let outcome: Outcome
        }

        var phase: Batch.Phase
        /// Main scan: the scan cursor this slice started after.
        var afterMessageID: String?
        /// Main scan: the rows of the slice, in ID order.
        var rows: [Row] = []
        /// Main scan: no rows remain after the cursor. Deferred retry: there was
        /// no deferred conversation left after the retry cursor.
        var didDrain = false
        /// Deferred retry: the in-run cursor this batch started from.
        var retryCursor: RetryCursor?
        var retryEntries: [RetryEntry] = []
        /// Deferred retry: the sort key of the last deferred conversation, which
        /// the batch is done with once its cursor reaches it.
        var lastRetryKey: String?
        /// Legacy migration: the per-message IDs to map, which the apply step does
        /// (it reads no HTML).
        var legacyDeferredMessageIDs: [String] = []
        var legacyLookupChunkSize = 500
    }

    enum RepairError: Error {
        /// HTML storage refused the reads (the account boundary was closed or
        /// replaced), so no row's preview could be derived from its file. The batch
        /// must not advance the checkpoint: rows left on their old preview would be
        /// passed for good.
        case htmlStorageClosed
    }
}
