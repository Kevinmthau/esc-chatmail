import Foundation
import CoreData

/// Facade for conversation management operations.
/// Delegates to specialized components for focused responsibilities:
/// - ConversationCreationSerializer: Thread-safe conversation creation
/// - ConversationRollupUpdater: Rollup calculations (lastMessageDate, snippet, hasInbox)
/// - ConversationMerger: Duplicate detection and merging
final class ConversationManager: Sendable {
    private let rollupUpdater: ConversationRollupUpdater
    private let merger: ConversationMerger
    private let findOrCreateConversationHandler: @Sendable (
        ConversationIdentity,
        Date?,
        String?,
        ConversationInboxSeed?,
        Bool,
        NSManagedObjectContext
    ) async throws -> NSManagedObjectID
    private let currentUserEmail: @MainActor @Sendable () -> String
    private let contactLinks: @Sendable () -> ContactLinkedAddresses

    init(
        rollupUpdater: ConversationRollupUpdater = ConversationRollupUpdater(),
        merger: ConversationMerger = ConversationMerger(),
        findOrCreateConversationHandler: @escaping @Sendable (
            ConversationIdentity,
            Date?,
            String?,
            ConversationInboxSeed?,
            Bool,
            NSManagedObjectContext
        ) async throws -> NSManagedObjectID = { identity, initialLastMessageDate, initialSnippet, initialInboxSeed, reactivateArchivedIfNeeded, context in
            try await ConversationCreationSerializer.shared.findOrCreateConversationObjectID(
                for: identity,
                initialLastMessageDate: initialLastMessageDate,
                initialSnippet: initialSnippet,
                initialInboxSeed: initialInboxSeed,
                reactivateArchivedIfNeeded: reactivateArchivedIfNeeded,
                in: context
            )
        },
        currentUserEmail: @escaping @MainActor @Sendable () -> String = {
            AuthSession.shared.userEmail ?? ""
        },
        contactLinks: @escaping @Sendable () -> ContactLinkedAddresses = {
            ContactLinkedAddressStore.shared.snapshot()
        }
    ) {
        self.rollupUpdater = rollupUpdater
        self.merger = merger
        self.findOrCreateConversationHandler = findOrCreateConversationHandler
        self.currentUserEmail = currentUserEmail
        self.contactLinks = contactLinks
    }

    /// Whether the user's own address is known now. With none (no session restored, as in a
    /// background task's process), a name derived here leaves no address out as the user's
    /// own, so a note-to-self chat would be titled with the user's address.
    @MainActor
    var knowsCurrentUserEmail: Bool {
        !currentUserEmail().isEmpty
    }

    // MARK: - Conversation Creation

    /// Finds a conversation for the given participants, or creates a new one.
    ///
    /// Archive-aware lookup is owned by `ConversationRoutingPolicy`: active
    /// conversations are always eligible, while archived conversations are only
    /// reused when the caller's message should reactivate them.
    ///
    /// Note: This method is serialized per participantHash to prevent duplicate conversations.
    /// - Parameters:
    ///   - identity: The conversation identity containing participants and type
    ///   - initialLastMessageDate: Optional date to set as lastMessageDate when creating a new conversation (prevents UI flash where conversation appears at bottom before moving to top)
    ///   - initialSnippet: Optional row preview to seed when creating a new conversation (prevents a "No messages" flash until the message and its rollup persist)
    ///   - initialInboxSeed: Optional inbox indicators to seed when creating a new conversation (prevents the published row from missing its unread dot until the first rollup save)
    ///   - context: The Core Data context to use
    func findOrCreateConversationObjectID(
        for identity: ConversationIdentity,
        initialLastMessageDate: Date? = nil,
        initialSnippet: String? = nil,
        initialInboxSeed: ConversationInboxSeed? = nil,
        reactivateArchivedIfNeeded: Bool = true,
        in context: NSManagedObjectContext
    ) async throws -> NSManagedObjectID {
        try await findOrCreateConversationHandler(
            identity,
            initialLastMessageDate,
            initialSnippet,
            initialInboxSeed,
            reactivateArchivedIfNeeded,
            context
        )
    }

    /// Delegates to PersonFactory for consistent person creation.
    /// - Throws: CoreDataError.entityCreationFailed if entity creation fails
    func findOrCreatePerson(
        email: String,
        displayName: String?,
        in context: NSManagedObjectContext
    ) throws -> Person {
        try PersonFactory.findOrCreate(email: email, displayName: displayName, in: context)
    }

    // MARK: - Rollup Updates (delegated to ConversationRollupUpdater)

    /// Updates rollup data for a conversation. Must be called from within the conversation's context queue.
    func updateConversationRollups(for conversation: Conversation, myEmail: String) {
        rollupUpdater.updateRollups(for: conversation, myEmail: myEmail)
    }

    /// `updateConversationRollups(for:myEmail:)` for several conversations of
    /// `context`, reading the account's own addresses once for all of them.
    /// Must be called from within `context`'s queue.
    func updateConversationRollups(
        for conversations: some Sequence<Conversation>,
        in context: NSManagedObjectContext,
        myEmail: String
    ) {
        rollupUpdater.updateRollups(for: conversations, in: context, myEmail: myEmail)
    }

    /// Stores one conversation's display name again from its participant rows,
    /// touching no rollup field. Must be called from within the conversation's
    /// context queue; for a pass that has just changed the rows and holds its
    /// own save.
    func updateConversationDisplayName(for conversation: Conversation, myEmail: String) {
        rollupUpdater.updateDisplayNameOnly(for: conversation, myEmail: myEmail)
    }

    /// Refreshes stored display names for selected conversations without touching rollup fields.
    /// - Returns: false when the conversation fetch failed.
    @MainActor
    @discardableResult
    func updateConversationDisplayNames(
        conversationIDs: Set<NSManagedObjectID>,
        in context: NSManagedObjectContext
    ) async -> Bool {
        await rollupUpdater.updateDisplayNamesForConversations(
            conversationIDs: conversationIDs,
            in: context,
            myEmail: currentUserEmail()
        )
    }

    /// Re-derives identifier-derived list conversation titles without touching
    /// rollup fields. Returns nil when the candidate scan failed (see
    /// `ConversationRollupUpdater.repairIdentifierDerivedListConversationTitles`).
    @MainActor
    func repairIdentifierDerivedListConversationTitles(
        in context: NSManagedObjectContext
    ) async -> Int? {
        await rollupUpdater.repairIdentifierDerivedListConversationTitles(
            in: context,
            myEmail: currentUserEmail()
        )
    }

    /// Records a title source on every list conversation stored before model
    /// 12, and puts back the List-Id title of one stuck on a single sender's
    /// name. Returns nil when the scan failed (see
    /// `ConversationRollupUpdater.classifyListConversationTitleSources`).
    @MainActor
    func classifyListConversationTitleSources(
        in context: NSManagedObjectContext
    ) async -> Int? {
        await rollupUpdater.classifyListConversationTitleSources(
            in: context,
            myEmail: currentUserEmail()
        )
    }

    /// Updates rollups for ALL conversations - expensive O(n*m) operation.
    @MainActor
    func updateAllConversationRollups(in context: NSManagedObjectContext) async {
        await rollupUpdater.updateAllRollups(
            in: context,
            myEmail: currentUserEmail()
        )
    }

    /// Updates rollups only for conversations that were modified.
    @MainActor
    @discardableResult
    func updateRollupsForModifiedConversations(
        conversationIDs: Set<NSManagedObjectID>,
        in context: NSManagedObjectContext
    ) async -> Bool {
        await rollupUpdater.updateRollupsForModified(
            conversationIDs: conversationIDs,
            in: context,
            myEmail: currentUserEmail()
        )
    }

    /// The rollup snapshot alone, without the title
    /// (`ConversationRollupUpdater.applyRollupSnapshots(toConversationsWithIDs:in:)`),
    /// for a caller that holds the conversations' turns and saves `context` itself
    /// (the chat-preview repair's list lines). Call on `context`'s queue.
    func applyRollupSnapshots(
        toConversationsWithIDs conversationIDs: Set<NSManagedObjectID>,
        in context: NSManagedObjectContext
    ) {
        rollupUpdater.applyRollupSnapshots(toConversationsWithIDs: conversationIDs, in: context)
    }

    /// Updates rollups for conversations by keyHash.
    @MainActor
    func updateRollupsForConversations(
        keyHashes: Set<String>,
        in context: NSManagedObjectContext
    ) async {
        await rollupUpdater.updateRollupsForConversations(
            keyHashes: keyHashes,
            in: context,
            myEmail: currentUserEmail()
        )
    }

    /// Repairs active conversations that have a date but no preview text: one
    /// bounded batch from `offset` (`ConversationRollupUpdater.repairMissingConversationPreviews`).
    @MainActor
    func repairMissingConversationPreviews(
        in context: NSManagedObjectContext,
        startingAt offset: Int = 0
    ) async -> ConversationPreviewRepairResult {
        await rollupUpdater.repairMissingConversationPreviews(in: context, startingAt: offset)
    }

    /// Archives stranded conversation shells that have a date but no messages,
    /// leaving alone anything created or active within the grace period.
    @MainActor
    func archiveMessagelessConversations(
        in context: NSManagedObjectContext,
        excludingConversationIDs: Set<UUID> = []
    ) async -> Int {
        await rollupUpdater.archiveMessagelessConversations(
            in: context,
            olderThan: Date(timeIntervalSinceNow: -ConversationRollupUpdater.messagelessConversationGracePeriod),
            excludingConversationIDs: excludingConversationIDs
        )
    }

    // MARK: - Duplicate Management (delegated to ConversationMerger)

    /// Removes duplicate conversations by keyHash.
    func removeDuplicateConversations(in context: NSManagedObjectContext) async {
        await merger.removeDuplicateConversations(in: context)
    }

    /// Selects the winner conversation from a group of duplicates.
    /// Returns nil if group is empty (logs error instead of crashing).
    func selectWinnerConversation(
        from group: [Conversation],
        messageCount: ((Conversation) -> Int)? = nil
    ) -> Conversation? {
        if let messageCount {
            return merger.selectWinner(from: group, messageCount: messageCount)
        }
        return merger.selectWinner(from: group)
    }

    /// Merges messages and data from loser into winner.
    func mergeConversation(from loser: Conversation, into winner: Conversation) {
        merger.merge(from: loser, into: winner)
    }

    /// Merges duplicate ACTIVE conversations with same participantHash.
    /// `loadExcluded` is required, as it is on the merger: see
    /// `ConversationMerger.mergeActiveConversationDuplicates`.
    @discardableResult
    func mergeActiveConversationDuplicates(
        in context: NSManagedObjectContext,
        loadExcluded: @escaping @Sendable (NSManagedObjectContext) throws -> (Conversation) -> Bool
    ) async -> Set<NSManagedObjectID>? {
        await merger.mergeActiveConversationDuplicates(in: context, loadExcluded: loadExcluded)
    }

    // MARK: - Conversation Identity

    /// Creates a participant-set conversation identity from message headers
    /// (From+To+Cc minus the user's aliases, the addresses one contact card
    /// links counted as one person).
    func createConversationIdentity(
        from headers: ProcessedHeaders,
        myAliases: Set<String>
    ) -> ConversationIdentity {
        // Every From mailbox, read by the parser that read To and Cc, and
        // the parsed To and Cc themselves: never a header rebuilt from them
        // (`makeConversationIdentity(participants:…)` says why). BCC is
        // intentionally excluded.
        let from = headers.from.map(EmailAddressListParser.mailboxes(from:)) ?? []
        return makeConversationIdentity(
            participants: from + headers.to + headers.cc,
            rawListId: headers.listId,
            myAliases: myAliases,
            contactLinks: contactLinks()
        )
    }
}
