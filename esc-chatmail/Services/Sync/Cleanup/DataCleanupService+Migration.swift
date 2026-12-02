import Foundation
import CoreData

// MARK: - Participant Hash Repair

// The archive-model migration (`hasDoneArchiveModelMigrationV1`) that stood
// first here is deleted (architecture review 2026-11, invariant-enforcement#6).
// It ran only in `runFullCleanup`, which the first initial sync runs before
// anything is stored, so it latched on an empty store and did nothing; run on
// a populated store it would have archived every chat with no INBOX mail,
// every sent-only chat among them (a send never sets `hasInbox`).

extension DataCleanupService {

    /// Fixes conversations with incorrect participantHashes (e.g., ones that include the user's email)
    /// and merges them with the correct conversation.
    ///
    /// The correct hash is the one the router would give the conversation's
    /// participant rows now: the user's aliases left out, and the addresses a
    /// contact card links counted as one person (`ContactLinkedAddresses`).
    /// So this is also the pass that joins the chats of someone who wrote
    /// from two addresses, once their card lists both
    /// (`unifyConversationsByContactIfNeeded`).
    ///
    /// - Parameter scope: `.activeConversations` for the 6-hour maintenance
    ///   run. `.conversationsNaming` for a change in linked addresses, which
    ///   also covers archived conversations: those take the new hash, so the
    ///   router finds them again, but are never merged, as two archived
    ///   conversations of one participant set never are. It is also the one
    ///   scope in which a conversation a pending send, a saved reply draft or
    ///   a chat-preview retry anchors takes its correct hash in place
    ///   (`givesAnchoredConversationsTheirHash`); its rows, type and messages
    ///   wait for the anchor's release in either scope.
    /// - Returns: `.completed` only when every conversation in scope carries
    ///   its correct hash and was merged where it had to be. Maintenance
    ///   ignores the result; a caller that records the pass as done must not.
    @discardableResult
    func fixAndMergeIncorrectParticipantHashes(
        in context: NSManagedObjectContext,
        scope: ParticipantHashRepairScope = .activeConversations
    ) async -> ParticipantHashRepairOutcome {
        await repairParticipantHashes(in: context, scope: scope, defersMerges: false).outcome
    }

    /// `fixAndMergeIncorrectParticipantHashes`, and with `defersMerges` the merges of the
    /// active conversations that came to share a hash left to the caller
    /// (`ParticipantHashRepair.deferredMerges`), each to be made in a cleanup-sensitive hold
    /// of its own (`mergeConversationsSharingHash`): the contact unification's, whose merges
    /// read every message of both conversations and held the gate every send waits on for all
    /// of them in one save (architecture review 2026-11, contacts-person#3). Every hash, type
    /// and row write is still made and saved here, in the caller's hold. The outcome then
    /// speaks of those writes and of the merges a protected conversation keeps from happening,
    /// never of the deferred ones.
    func repairParticipantHashes(
        in context: NSManagedObjectContext,
        scope: ParticipantHashRepairScope,
        defersMerges: Bool
    ) async -> ParticipantHashRepair {
        let startTime = CFAbsoluteTimeGetCurrent()

        // Use the same alias source as sync-side identity (AliasManager, which
        // includes send-as and self-contact aliases). Recomputing hashes with a
        // narrower alias set than the router uses would make this pass and the
        // router disagree and flip-flop conversations between hashes.
        let myAliases = await identityAliasProvider(context)
        guard !myAliases.isEmpty else { return ParticipantHashRepair(outcome: .incomplete) }
        // The linked addresses are read once, for the same reason: one pass
        // must not hash some conversations with one map and some with another.
        let contactLinks = contactLinkStore.snapshot()

        return await context.perform { [self] () -> ParticipantHashRepair in
            let conversations: [Conversation]
            do {
                let inScope = try fetchConversationsForParticipantHashRepair(scope: scope, in: context)
                conversations = inScope + (try fetchActiveConversationsOnCorrectedHashes(
                    of: inScope,
                    scope: scope,
                    myAliases: myAliases,
                    contactLinks: contactLinks,
                    in: context
                ))
            } catch {
                Log.error(
                    "Failed to fetch conversations for participant hash repair",
                    category: .coreData,
                    error: error
                )
                return ParticipantHashRepair(outcome: .incomplete)
            }

            var mergedCount = 0
            var deletedObjectIDs = [NSManagedObjectID]()
            let pendingSendConversationIds: Set<UUID>
            let pendingActionsByConversationID: [UUID: [PendingAction]]
            let chatPreviewRetryAnchors: ChatPreviewRepair.DeferredRetryAnchors
            do {
                pendingSendConversationIds = try pendingSendConversationIDs(in: context)
                pendingActionsByConversationID = try PendingAction.referencesByConversationID(
                    in: context
                )
                chatPreviewRetryAnchors = try self.chatPreviewRetryAnchors(in: context)
            } catch {
                Log.error(
                    "Failed to fetch protected references before participant hash repair",
                    category: .coreData,
                    error: error
                )
                return ParticipantHashRepair(outcome: .incomplete)
            }

            // Group conversations by their CORRECT participantHash (excluding user's email)
            var byCorrectHash: [String: [Conversation]] = [:]
            var isBlockedByProtectedConversation = false
            var correctHashesOfProtectedActiveConversations = Set<String>()
            // What the rows of the anchored conversations the pass could not
            // finish name, by the hash they hold for an active one, and in all.
            var protectedActiveAddressesByCorrectHash: [String: Set<String>] = [:]
            var unfinishedAddresses = Set<String>()
            var conversationsWithFoldedRows: [Conversation] = []
            // What each conversation's rows name, for the merges a caller makes later.
            var rowAddressesByConversation: [NSManagedObjectID: Set<String>] = [:]
            var deferredMerges: [ParticipantHashRepair.DeferredMerge] = []

            for conv in conversations {
                // List conversations are keyed by their "l|" List-Id hash, not
                // by their participant rows. Recomputing a "p|" hash here would
                // clobber the list key AND merge the list chat into any
                // participant chat sharing the same row set.
                if conv.conversationType == .list { continue }

                // Match routing identity by excluding the user's aliases and
                // Hide-My-Email placeholder participants, and by counting the
                // addresses a contact card links as one person.
                let rowIdentity = participantRowIdentity(
                    of: conv,
                    myAliases: myAliases,
                    contactLinks: contactLinks
                )

                // An in-flight optimistic send can reference this conversation
                // while its message exists only in the view context. Leave the
                // shell's rows, type and messages untouched until
                // reconciliation finishes, and never merge it; deleting its
                // final excluded participant here would make the following
                // empty-conversation sweep delete the send's anchor.
                //
                // A deferred chat-preview retry finds this conversation's rows
                // by its ID, or by its recorded hash once a merge deletes it.
                // Moving its rows or merging it into a different hash strands
                // those rows on the old preview; this pass retries next run.
                let isAnchoredByChatPreviewRetry = chatPreviewRetryAnchors.anchors(conv)
                if pendingSendConversationIds.contains(conv.id) || isAnchoredByChatPreviewRetry {
                    if let rowIdentity {
                        let correctHash = rowIdentity.identity.participantHash
                        // The one write an anchored conversation takes, and
                        // only for a change in linked addresses. The router
                        // hashes with the adopted map from the moment it is
                        // adopted, so an anchor left on the hash of its own
                        // address stops receiving that person's mail, which
                        // opens a second chat beside it, and a saved reply
                        // draft anchors its chat for as long as it is kept,
                        // which can be weeks. The hash is not what the anchor
                        // protects: a send's echo is routed by the router's
                        // hash wherever the optimistic row sits, and a draft
                        // is found by conversation ID.
                        //
                        // A conversation a chat-preview retry anchors takes it
                        // too: the retry finds a conversation that still
                        // exists by its ID. Its old hash can be another
                        // person's under the adopted map (an address that
                        // stood for this person while a card linked the two),
                        // and the router finds a conversation by hash alone,
                        // so kept there it took that person's mail for as long
                        // as the anchor lasted, which is as long as a reply
                        // kept as "Not sent" is kept (architecture review
                        // 2026-11, contacts-person#3's near-miss). What that costs: a
                        // conversation anchored only through the recorded hash
                        // of one a merge deleted leaves that hash, so the
                        // retry finds no rows there, and the rows the merge
                        // brought in keep their previous preview.
                        if scope.givesAnchoredConversationsTheirHash,
                           conv.participantHash != correctHash {
                            conv.participantHash = correctHash
                        }
                        // Nothing else is written, but the pass is not done
                        // for a conversation it would still change: rows to
                        // fold, a type to set, or a hash it could not give.
                        if rowIdentity.needsRepair(of: conv) {
                            isBlockedByProtectedConversation = true
                            unfinishedAddresses.formUnion(rowIdentity.rowAddresses)
                        }
                        // Nor for two anchors that share a hash: neither can
                        // be merged into the other while both are anchored.
                        if conv.archivedAt == nil {
                            if !correctHashesOfProtectedActiveConversations.insert(correctHash).inserted {
                                isBlockedByProtectedConversation = true
                                unfinishedAddresses.formUnion(rowIdentity.rowAddresses)
                                unfinishedAddresses.formUnion(protectedActiveAddressesByCorrectHash[correctHash] ?? [])
                            }
                            protectedActiveAddressesByCorrectHash[correctHash, default: []]
                                .formUnion(rowIdentity.rowAddresses)
                        }
                    }
                    continue
                }

                guard let rowIdentity else { continue }

                for relayRow in rowIdentity.relayRows {
                    // Hash parity is not enough: replies read these rows
                    // directly, so retain no excluded relay recipient.
                    context.delete(relayRow)
                }
                if !rowIdentity.linkedExtraRows.isEmpty {
                    // The same for a person's further addresses: left as rows,
                    // the title and the Participants sheet show that person
                    // once for each. Taken out of the relationship as well as
                    // deleted, because the title is stored again below, before
                    // the save that would drop them from it.
                    for extraRow in rowIdentity.linkedExtraRows {
                        extraRow.conversation = nil
                        context.delete(extraRow)
                    }
                    conversationsWithFoldedRows.append(conv)
                }

                let correctIdentity = rowIdentity.identity
                let correctHash = correctIdentity.participantHash

                // Archived conversations take their correct hash and nothing
                // more: one participant set can have several archived epochs.
                if conv.archivedAt == nil {
                    byCorrectHash[correctHash, default: []].append(conv)
                    rowAddressesByConversation[conv.objectID] = rowIdentity.rowAddresses
                }
                conv.conversationType = correctIdentity.type

                // Update the participantHash if it was wrong
                if conv.participantHash != correctHash {
                    Log.debug("Fixing participantHash for conversation: \(conv.displayName ?? "unknown")", category: .coreData)
                    conv.participantHash = correctHash
                }
            }

            // A protected conversation is excluded from merging, so an active
            // conversation that now shares its hash stays beside it until the
            // protection ends.
            for hash in correctHashesOfProtectedActiveConversations where byCorrectHash[hash] != nil {
                isBlockedByProtectedConversation = true
                unfinishedAddresses.formUnion(protectedActiveAddressesByCorrectHash[hash] ?? [])
            }

            // Merge groups with multiple conversations
            for (hash, group) in byCorrectHash where group.count > 1 {
                if defersMerges {
                    deferredMerges.append(ParticipantHashRepair.DeferredMerge(
                        participantHash: hash,
                        rowAddresses: group.reduce(into: Set<String>()) { addresses, conversation in
                            addresses.formUnion(rowAddressesByConversation[conversation.objectID] ?? [])
                        }
                    ))
                    continue
                }
                Log.debug("Merging \(group.count) conversations with corrected participantHash: \(hash.prefix(16))...", category: .coreData)

                guard let winner = conversationManager.selectWinnerConversation(from: group) else {
                    continue
                }
                let losers = group.filter { $0 != winner }

                for loser in losers {
                    for action in pendingActionsByConversationID[loser.id] ?? [] {
                        action.conversationId = winner.id
                    }
                    conversationManager.mergeConversation(from: loser, into: winner)
                    deletedObjectIDs.append(loser.objectID)
                    context.delete(loser)
                    mergedCount += 1
                }
            }

            let survivorsWithFoldedRows = conversationsWithFoldedRows.filter { !$0.isDeleted }
            if !survivorsWithFoldedRows.isEmpty {
                // The stored title named the person once for each address.
                let myEmail = (try? context.fetch(Account.fetchRequest()).first)?.email ?? ""
                for conversation in survivorsWithFoldedRows {
                    conversationManager.updateConversationDisplayName(for: conversation, myEmail: myEmail)
                }
            }

            if mergedCount > 0 || context.hasChanges {
                guard coreDataStack.saveIfNeeded(
                    context: context,
                    caller: "DataCleanupService.fixAndMergeIncorrectParticipantHashes"
                ) else {
                    context.rollback()
                    Log.warning(
                        "Participant hash repair save failed; skipping deletion merge",
                        category: .coreData
                    )
                    return ParticipantHashRepair(outcome: .incomplete)
                }

                if !deletedObjectIDs.isEmpty {
                    let changes = [NSDeletedObjectsKey: deletedObjectIDs]
                    NSManagedObjectContext.mergeChanges(
                        fromRemoteContextSave: changes,
                        into: [coreDataStack.viewContext]
                    )
                }

                let duration = CFAbsoluteTimeGetCurrent() - startTime
                Log.info("Fixed and merged \(mergedCount) conversations with incorrect participantHashes in \(String(format: "%.3f", duration))s", category: .coreData)
            }
            return ParticipantHashRepair(
                outcome: isBlockedByProtectedConversation
                    ? .blockedByProtectedConversation(unfinishedAddresses: unfinishedAddresses)
                    : .completed,
                deferredMerges: deferredMerges.sorted { $0.participantHash < $1.participantHash },
                hashedWith: ParticipantHashRepair.Hashing(myAliases: myAliases, contactLinks: contactLinks)
            )
        }
    }

    /// What a conversation's participant rows say its identity is, and the
    /// rows that identity leaves out. Internal for the deferred merges, which
    /// ask it again of every conversation on their hash
    /// (`mergeConversationsSharingHash`).
    struct ParticipantRowIdentity {
        let identity: ParticipantSetIdentity
        /// Every address a row names, normalized, the user's own included.
        let rowAddresses: Set<String>
        /// Hide-My-Email relay rows, which are no participant.
        let relayRows: [ConversationParticipant]
        /// Rows for a further address of a person another row already stands
        /// for (`ContactLinkedAddresses`).
        let linkedExtraRows: [ConversationParticipant]

        /// Whether the repair pass would change this conversation.
        func needsRepair(of conversation: Conversation) -> Bool {
            conversation.participantHash != identity.participantHash
                || conversation.conversationType != identity.type
                || !relayRows.isEmpty
                || !linkedExtraRows.isEmpty
        }
    }

    /// Reads a conversation's rows and changes nothing. Nil when no row has a
    /// person, which leaves the conversation without an identity to derive.
    /// Must be called on the conversation's context queue.
    func participantRowIdentity(
        of conversation: Conversation,
        myAliases: Set<String>,
        contactLinks: ContactLinkedAddresses
    ) -> ParticipantRowIdentity? {
        var hasIdentityRow = false
        var relayRows: [ConversationParticipant] = []
        var addressedRows: [(participant: ConversationParticipant, email: String)] = []

        // In display order, so the row kept for a person is the one the title
        // and the avatar already show first.
        for (participant, email) in ConversationParticipantExtractor.displayOrderedParticipants(
            conversation.participants ?? []
        ) {
            guard let person = participant.person else { continue }
            hasIdentityRow = true
            if EmailNormalizer.isHideMyEmailDisplayName(person.displayName) {
                relayRows.append(participant)
                continue
            }
            guard !email.isEmpty else { continue }
            addressedRows.append((participant, email))
        }
        guard hasIdentityRow else { return nil }

        let identity = makeParticipantSetIdentity(
            normalizedEmails: Set(addressedRows.map(\.email)),
            myAliases: myAliases,
            contactLinks: contactLinks
        )
        // `identity.participants` holds one address for each person. A linked
        // address that is not among them belongs to a person whose row is
        // another one. The user's own rows are never among these: a
        // conversation keeps them for the note-to-self case.
        let keptAddresses = Set(identity.participants)
        let linkedExtraRows = addressedRows
            .filter { row in
                !myAliases.contains(row.email)
                    && contactLinks.isLinked(row.email)
                    && !keptAddresses.contains(row.email)
            }
            .map(\.participant)

        return ParticipantRowIdentity(
            identity: identity,
            rowAddresses: Set(addressedRows.map(\.email)),
            relayRows: relayRows,
            linkedExtraRows: linkedExtraRows
        )
    }

    /// The active conversations already on a hash that an active conversation
    /// in a `.conversationsNaming` scope is about to take, which the repair
    /// must read too to merge them: a conversation that names no changed
    /// address is not in that scope. When an address becomes the user's, the
    /// chat whose rows name it beside a person takes the hash of that
    /// person's own chat, which names only the person; read alone, the two
    /// were left active on one hash until the 6-hour pass merged them
    /// (architecture review 2026-11, data-model#6). Each one read here goes
    /// through the repair like the rest, its protections included. Nothing
    /// for `.activeConversations`, which reads every active conversation.
    /// Must be called on `context`'s queue.
    private func fetchActiveConversationsOnCorrectedHashes(
        of inScope: [Conversation],
        scope: ParticipantHashRepairScope,
        myAliases: Set<String>,
        contactLinks: ContactLinkedAddresses,
        in context: NSManagedObjectContext
    ) throws -> [Conversation] {
        guard case .conversationsNaming = scope else { return [] }
        let correctedHashes = Set(inScope.compactMap { conversation -> String? in
            guard conversation.archivedAt == nil,
                  conversation.conversationType != .list,
                  let correctHash = participantRowIdentity(
                      of: conversation,
                      myAliases: myAliases,
                      contactLinks: contactLinks
                  )?.identity.participantHash,
                  correctHash != conversation.participantHash else { return nil }
            return correctHash
        })
        guard !correctedHashes.isEmpty else { return [] }

        let request = Conversation.fetchRequest()
        request.returnsObjectsAsFaults = false
        request.relationshipKeyPathsForPrefetching = ["participants", "participants.person"]
        request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            ConversationPredicates.active,
            NSPredicate(format: "participantHash IN %@", Array(correctedHashes)),
            NSPredicate(format: "NOT (SELF IN %@)", inScope.map(\.objectID)),
        ])
        return try context.fetch(request)
    }

    /// The conversations a participant-hash repair reads, with their rows.
    /// Must be called on `context`'s queue.
    private func fetchConversationsForParticipantHashRepair(
        scope: ParticipantHashRepairScope,
        in context: NSManagedObjectContext
    ) throws -> [Conversation] {
        let request = Conversation.fetchRequest()
        request.returnsObjectsAsFaults = false
        request.relationshipKeyPathsForPrefetching = ["participants", "participants.person"]

        switch scope {
        case .activeConversations:
            request.predicate = ConversationPredicates.active

        case .conversationsNaming(let addresses):
            // `Person.email` is normalized when it is written, but nothing
            // makes older rows so. Find the stored spellings of the addresses
            // by normalizing every stored one, then match those exactly. The
            // list is short: only addresses the store really holds are in it.
            let personRequest = NSFetchRequest<NSDictionary>(entityName: "Person")
            personRequest.resultType = .dictionaryResultType
            personRequest.propertiesToFetch = ["email"]
            personRequest.returnsDistinctResults = true
            let storedSpellings = Set(
                try context.fetch(personRequest)
                    .compactMap { $0["email"] as? String }
                    .filter { addresses.contains(normalizedEmail($0)) }
            )
            guard !storedSpellings.isEmpty else { return [] }

            let participantRequest = NSFetchRequest<ConversationParticipant>(
                entityName: "ConversationParticipant"
            )
            participantRequest.predicate = NSPredicate(
                format: "person.email IN %@",
                Array(storedSpellings)
            )
            let conversationIDs = Set(
                try context.fetch(participantRequest).compactMap { $0.conversation?.objectID }
            )
            guard !conversationIDs.isEmpty else { return [] }
            request.predicate = NSPredicate(format: "SELF IN %@", conversationIDs)
        }

        return try context.fetch(request)
    }

}

// MARK: - RFC 2047 Header Text Repair

extension DataCleanupService {

    /// Declared in the one-shot table (`OneShotMigration.rfc2047HeaderTextRepair`).
    static let rfc2047HeaderTextRepairKey = "hasDecodedRFC2047HeaderTextV1"

    /// One-time repair: earlier builds persisted raw RFC 2047 encoded-words
    /// ("=?utf-8?B?...?=") straight from From/Subject headers into display
    /// fields, which rendered as garbage sender names. Ingestion now decodes
    /// at parse time (EmailNormalizer / MessageProcessor); this pass decodes
    /// what already landed in the store.
    ///
    /// Idempotent: decoding an already-decoded value is a no-op, so interim
    /// saves are safe and the flag is only written after a successful save.
    func decodeRFC2047HeaderTextIfNeeded(in context: NSManagedObjectContext) async {
        await migrationFlags.runIfNeeded(.rfc2047HeaderTextRepair) {
            await decodeRFC2047HeaderText(in: context)
        }
    }

    /// The pass itself: `.completed` only once every read answered and its save returned.
    private func decodeRFC2047HeaderText(in context: NSManagedObjectContext) async -> OneShotMigration.PassOutcome {
        let startTime = CFAbsoluteTimeGetCurrent()
        // "=?" appears in every encoded word; CONTAINS narrows the scan to
        // candidate rows and the decoder verifies the full "=?...?=" shape.
        let encodedWordMarker = "=?"

        // Each read either answers or ends the pass with nothing latched: as
        // `(try? context.fetch(...)) ?? []` a failed read left nothing to change,
        // the save of nothing "succeeded" and the flag latched for good
        // (architecture review 2026-11, invariant-enforcement#6; CLAUDE.md: a
        // failed Core Data read is never "empty").
        let result: (changedPersonEmails: Set<String>, personCount: Int, messageCount: Int, conversationCount: Int)? = await context.perform {
            var changedPersonEmails: Set<String> = []
            var personCount = 0
            var messageCount = 0
            var conversationCount = 0

            let personRequest = Person.fetchRequest()
            personRequest.predicate = NSPredicate(format: "displayName CONTAINS %@", encodedWordMarker)
            personRequest.fetchBatchSize = 100
            let persons: [Person]
            do {
                persons = try context.fetch(personRequest)
            } catch {
                Log.error("RFC 2047 header text repair could not read persons; left for the next cleanup", category: .coreData, error: error)
                return nil
            }
            for person in persons {
                guard let garbled = person.displayName else { continue }
                let decoded = EmailNormalizer.sanitizeDisplayName(garbled)
                guard decoded != garbled else { continue }
                person.displayName = decoded.isEmpty ? nil : decoded
                changedPersonEmails.insert(person.email)
                personCount += 1
            }

            let messageRequest = Message.fetchRequest()
            messageRequest.predicate = NSPredicate(
                format: "senderName CONTAINS %@ OR subject CONTAINS %@",
                encodedWordMarker, encodedWordMarker
            )
            messageRequest.fetchBatchSize = 200
            let messages: [Message]
            do {
                messages = try context.fetch(messageRequest)
            } catch {
                Log.error("RFC 2047 header text repair could not read messages; left for the next cleanup", category: .coreData, error: error)
                return nil
            }
            for message in messages {
                var changed = false
                if let garbled = message.senderName {
                    let decoded = EmailNormalizer.sanitizeDisplayName(garbled)
                    if decoded != garbled {
                        message.senderName = decoded.isEmpty ? nil : decoded
                        changed = true
                    }
                }
                if let garbled = message.subject {
                    let decoded = RFC2047Decoder.decode(garbled)
                    if decoded != garbled {
                        message.subject = decoded
                        changed = true
                    }
                }
                if changed { messageCount += 1 }
            }

            let conversationRequest = Conversation.fetchRequest()
            conversationRequest.predicate = NSPredicate(
                format: "displayName CONTAINS %@ OR snippet CONTAINS %@",
                encodedWordMarker, encodedWordMarker
            )
            conversationRequest.fetchBatchSize = 100
            let conversations: [Conversation]
            do {
                conversations = try context.fetch(conversationRequest)
            } catch {
                Log.error("RFC 2047 header text repair could not read conversations; left for the next cleanup", category: .coreData, error: error)
                return nil
            }
            for conversation in conversations {
                var changed = false
                if let garbled = conversation.displayName {
                    let decoded = RFC2047Decoder.decode(garbled)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if decoded != garbled, !decoded.isEmpty {
                        conversation.displayName = decoded
                        changed = true
                    }
                }
                if let garbled = conversation.snippet {
                    let decoded = RFC2047Decoder.decode(garbled)
                    if decoded != garbled {
                        conversation.snippet = decoded
                        changed = true
                    }
                }
                if changed { conversationCount += 1 }
            }

            return (changedPersonEmails, personCount, messageCount, conversationCount)
        }

        guard let result else {
            // A read failed after an earlier one may have staged decoded values:
            // drop them, as the save-failure branch below does, and leave the flag
            // clear so the next cleanup runs the pass again.
            await context.perform { context.rollback() }
            return .notCompleted
        }

        guard await context.performSaveIfNeeded(caller: "DataCleanupService.decodeRFC2047HeaderText") else {
            // Left staged, the decoded values would be committed by the next
            // save of this context (the cleanup hold in incremental cleanup,
            // the final save in full cleanup) with the flag clear and no cache
            // invalidation; the re-run would then find nothing to decode and
            // never invalidate PersonCache.
            await context.perform { context.rollback() }
            Log.warning("RFC 2047 header text repair save failed; will retry next cleanup", category: .coreData)
            return .notCompleted
        }

        // The flag is latched by `runIfNeeded` from the `.completed` returned below.
        let totalChanged = result.personCount + result.messageCount + result.conversationCount
        if totalChanged > 0 {
            // Cached person rows may still carry garbled names; invalidate
            // them and notify readers so the decoded values publish.
            PersonDisplayInfoChangeNotification.invalidatePersonCacheAndPostLater(
                emails: result.changedPersonEmails
            )

            let duration = CFAbsoluteTimeGetCurrent() - startTime
            Log.info(
                "RFC 2047 header text repair decoded \(result.personCount) person(s), \(result.messageCount) message(s), \(result.conversationCount) conversation(s) in \(String(format: "%.2f", duration))s",
                category: .coreData
            )
        }
        return .completed
    }
}

// MARK: - Address-Shaped Person Name Repair

extension DataCleanupService {

    // Bump whenever `EmailNormalizer.isEmailAddressShapedDisplayName` starts
    // recognizing a new shape, so stores that latched an older pass select
    // the rows it missed. V2: quote-wrapped addresses, Outlook's `'addr'`.
    // V3: dotless and other-script domains, the full-width ＠ and small ﹫,
    // and a spaced @ before a dotted domain
    // (`EmailNormalizer+AddressShapedName.swift`). A bumped key takes the next
    // epoch in the one-shot table (`OneShotMigration.addressShapedPersonNameRepair`).
    static let addressShapedPersonNameRepairKey = "hasRepairedAddressShapedPersonNamesV3"

    /// One-time repair for `Person.displayName` rows that hold an email
    /// address instead of a name. Before `EmailNormalizer.isBetterDisplayName(_:than:forEmail:)`
    /// refused to let an address-shaped name replace a name, a To/Cc header
    /// written as `"jacob.laycock@studs.com" <jacob.laycock@studs.com>` could
    /// overwrite a stored name with the address, and a one-word name ("Jake")
    /// it replaced never came back. Display paths refuse to show such a name,
    /// so the loss shows as an unresolved participant in group titles and the
    /// Participants sheet, and as no name in the Create New Contact fallback.
    /// Ingestion now heals a row when a later header names the person; this
    /// pass recovers a name for the rows nobody names again, from the headers
    /// already stored on that person's messages.
    ///
    /// Recovery is partial by construction: From names come from
    /// `Message.senderName`, but To/Cc names only from `rawToHeader` /
    /// `rawCcHeader`, which exist only on rows persisted since model v6. A row
    /// with no stored header naming the person keeps the address, and the
    /// flag still latches: a re-run cannot find a name the store does not
    /// hold, and the next header that names the person heals it in ingestion.
    ///
    /// Idempotent: a repaired row no longer matches the selection and an
    /// unrecoverable one recovers nothing again, so a re-run writes nothing.
    /// The flag is only written after a successful save. The titles of the
    /// repaired people's conversations, and those that still spell out an
    /// unrecovered row's stored address, are refreshed in the same save, the
    /// way sync refreshes them after `updateKnownParticipantDisplayNames`;
    /// a `hasRefreshedConversationNames` key bump instead would re-derive
    /// every conversation's name on every device.
    func repairAddressShapedPersonDisplayNamesIfNeeded(in context: NSManagedObjectContext) async {
        await migrationFlags.runIfNeeded(.addressShapedPersonNameRepair) {
            await repairAddressShapedPersonDisplayNames(in: context)
        }
    }

    /// The pass itself: `.completed` only once its reads answered and its save returned.
    private func repairAddressShapedPersonDisplayNames(in context: NSManagedObjectContext) async -> OneShotMigration.PassOutcome {
        let startTime = CFAbsoluteTimeGetCurrent()

        let result: (changedPersonEmails: Set<String>, conversationIDs: Set<NSManagedObjectID>, unrecoveredCount: Int)? = await context.perform {
            let request = Person.fetchRequest()
            // "@" narrows the scan to candidate rows; the shape test below is
            // the one `isBetterDisplayName` uses, so "Jake @ Studs" is left
            // alone. The full-width ＠ (U+FF20) and small ﹫ (U+FE6B) are the
            // only characters the shape test folds to "@", and a stored name
            // can hold either. An @ followed by a combining mark is found too:
            // SQLite's CONTAINS compares characters, not graphemes (measured;
            // an in-memory store, evaluating as NSString does, would miss it).
            request.predicate = NSPredicate(
                format: "displayName CONTAINS %@ OR displayName CONTAINS %@ OR displayName CONTAINS %@",
                "@", "\u{FF20}", "\u{FE6B}"
            )
            request.fetchBatchSize = 100
            request.relationshipKeyPathsForPrefetching = [
                "conversationParticipations.conversation"
            ]

            let persons: [Person]
            do {
                persons = try context.fetch(request)
            } catch {
                // An unreadable store is not "no corrupted rows": leave the
                // flag clear so the next cleanup retries.
                Log.error("Address-shaped person name repair fetch failed", category: .coreData, error: error)
                return nil
            }

            // The `forEmail:` form also matches the person's own dotless,
            // internationalized or domain-literal address
            // (`"ops@intranet" <ops@intranet>`), which a header could
            // store as the name but the bare-address pattern misses; the
            // context-free test would leave those rows unrepaired. The
            // recovered-name check below uses the same form so the two
            // agree on what counts as an address.
            let candidates: [(person: Person, email: String, storedName: String)] = persons.compactMap { person in
                let email = EmailNormalizer.normalize(person.email)
                guard let storedName = person.displayName,
                      EmailNormalizer.isEmailAddressShapedDisplayName(storedName, forEmail: email) else {
                    return nil
                }
                return (person, email, storedName)
            }

            // The candidates' message participations, read by a fetch and not
            // through `Person.messageParticipations`, the inverse model 9
            // drops (architecture review 2026-11, data-model#3).
            let participationsByPerson: [NSManagedObjectID: [MessageParticipant]]
            do {
                participationsByPerson = try Self.messageParticipations(
                    of: candidates.map(\.person),
                    prefetchingMessages: true,
                    in: context
                )
            } catch {
                Log.error("Address-shaped person name repair participation fetch failed", category: .coreData, error: error)
                return nil
            }

            var changedPersonEmails: Set<String> = []
            var conversationIDs: Set<NSManagedObjectID> = []
            var unrecoveredCount = 0
            for (person, email, storedName) in candidates {
                guard let recoveredName = Self.recoveredHeaderDisplayName(
                    fromParticipations: participationsByPerson[person.objectID] ?? [],
                    email: email
                ),
                      !EmailNormalizer.isEmailAddressShapedDisplayName(recoveredName, forEmail: email),
                      EmailNormalizer.isBetterDisplayName(recoveredName, than: storedName, forEmail: email) else {
                    unrecoveredCount += 1
                    // The row keeps its name, but a stored title can still
                    // spell it out: titles derived before the shape test
                    // learned a shape (Outlook's `'addr'` before V2) took it
                    // for a real name. Refresh only those, so the walk skips
                    // the conversations of every other unrecovered row.
                    let trimmedStoredName = storedName.trimmingCharacters(in: .whitespacesAndNewlines)
                    for participation in person.conversationParticipations ?? [] {
                        if let conversation = participation.conversation,
                           conversation.displayName?.contains(trimmedStoredName) == true {
                            conversationIDs.insert(conversation.objectID)
                        }
                    }
                    continue
                }

                person.displayName = recoveredName
                changedPersonEmails.insert(email)
                for participation in person.conversationParticipations ?? [] {
                    if let conversationID = participation.conversation?.objectID {
                        conversationIDs.insert(conversationID)
                    }
                }
            }

            return (changedPersonEmails, conversationIDs, unrecoveredCount)
        }

        guard let result else { return .notCompleted }

        // Stored titles were derived from the address-holding rows; refresh
        // them from the repaired names before the one save below.
        guard await conversationManager.updateConversationDisplayNames(
            conversationIDs: result.conversationIDs,
            in: context
        ) else {
            await context.perform { context.rollback() }
            Log.warning("Address-shaped person name repair title refresh failed; will retry next cleanup", category: .coreData)
            return .notCompleted
        }

        guard await context.performSaveIfNeeded(caller: "DataCleanupService.repairAddressShapedPersonDisplayNames") else {
            // Left staged, the repair would be committed by the next save of
            // this context (the cleanup hold retries one at once) with the
            // flag clear and no cache invalidation; the re-run would then
            // find nothing to repair and never invalidate PersonCache.
            await context.perform { context.rollback() }
            Log.warning("Address-shaped person name repair save failed; will retry next cleanup", category: .coreData)
            return .notCompleted
        }

        // The flag is latched by `runIfNeeded` from the `.completed` returned below.
        if !result.changedPersonEmails.isEmpty {
            // Cached person rows still carry the address; invalidate them and
            // notify readers (participant sheets, live titles) so the
            // recovered names publish.
            PersonDisplayInfoChangeNotification.invalidatePersonCacheAndPostLater(
                emails: result.changedPersonEmails
            )
        }

        if !result.changedPersonEmails.isEmpty || result.unrecoveredCount > 0 {
            let duration = CFAbsoluteTimeGetCurrent() - startTime
            Log.info(
                "Address-shaped person name repair recovered \(result.changedPersonEmails.count) person(s), left \(result.unrecoveredCount) without a stored header name, refreshed \(result.conversationIDs.count) conversation title(s) in \(String(format: "%.2f", duration))s",
                category: .coreData
            )
        }
        return .completed
    }

    /// The name the stored headers give `person`, or nil when none names it.
    /// Candidates come from the person's own participation rows: a From row
    /// offers that message's `senderName`, a To/Cc row offers this address's
    /// phrase in the raw recipient header (nil before model v6, so such a row
    /// offers nothing). Bcc has no stored header. Each candidate goes through
    /// `sanitizedExplicitDisplayName`, which rejects placeholders, Hide My
    /// Email labels, raw local parts and address-shaped names. The survivors
    /// are folded newest-first through `isBetterDisplayName`, starting from
    /// nil, so of two equally good names the newer one wins.
    /// `participations` are the person's message participations
    /// (`messageParticipations(of:prefetchingMessages:in:)`). Call on their context's queue.
    private static func recoveredHeaderDisplayName(
        fromParticipations participations: [MessageParticipant],
        email: String
    ) -> String? {
        struct Candidate {
            let name: String
            let date: Date
            let messageID: String
            /// Order the candidates one message offers (a note to self names
            /// its sender in From and To), so the fold does not depend on the
            /// unordered participation set.
            let kindRank: Int
            let headerIndex: Int
        }

        var candidates: [Candidate] = []
        for participation in participations {
            guard let message = participation.message else { continue }

            let headerNames: [String?]
            let kindRank: Int
            switch ParticipantKind(rawValue: participation.kind) {
            case .from:
                // A refetch rewrites senderEmail/senderName without rewiring
                // participant rows, so after a changed From address this row's
                // senderName names someone else.
                guard let senderEmail = message.senderEmail,
                      EmailNormalizer.normalize(senderEmail) == email else { continue }
                headerNames = [message.senderName]
                kindRank = 0
            case .to:
                headerNames = recipientHeaderDisplayNames(forEmail: email, in: message.rawToHeader)
                kindRank = 1
            case .cc:
                headerNames = recipientHeaderDisplayNames(forEmail: email, in: message.rawCcHeader)
                kindRank = 2
            case .bcc, nil:
                continue
            }

            for (headerIndex, headerName) in headerNames.enumerated() {
                guard let name = PersonDisplayNameResolver.sanitizedExplicitDisplayName(
                    headerName,
                    forEmail: email
                ) else { continue }
                candidates.append(Candidate(
                    name: name,
                    date: message.internalDate,
                    messageID: message.id,
                    kindRank: kindRank,
                    headerIndex: headerIndex
                ))
            }
        }

        candidates.sort {
            if $0.date != $1.date { return $0.date > $1.date }
            if $0.messageID != $1.messageID { return $0.messageID > $1.messageID }
            return ($0.kindRank, $0.headerIndex) < ($1.kindRank, $1.headerIndex)
        }

        var winner: String?
        for candidate in candidates
        where EmailNormalizer.isBetterDisplayName(candidate.name, than: winner, forEmail: email) {
            winner = candidate.name
        }
        return winner
    }

    /// Display-name phrases `header` gives `email`, parsed the way ingestion
    /// parses To/Cc (`MessageProcessor.parseEmailAddresses`). Empty when the
    /// header is nil (not stored before model v6) or never names the address.
    private static func recipientHeaderDisplayNames(forEmail email: String, in header: String?) -> [String] {
        guard let header else { return [] }
        return EmailAddressListParser.addressTokens(from: header).compactMap { token -> String? in
            guard let tokenEmail = EmailNormalizer.extractEmail(from: token),
                  EmailNormalizer.normalize(tokenEmail) == email else {
                return nil
            }
            return EmailNormalizer.extractDisplayName(from: token)
        }
    }
}

// MARK: - Quote-Wrapped Display Name Repair

extension DataCleanupService {

    /// Declared in the one-shot table (`OneShotMigration.quoteWrappedDisplayNameRepair`).
    static let quoteWrappedDisplayNameRepairKey = "hasPeeledQuoteWrappedDisplayNamesV1"

    /// One-time repair for `Person.displayName` and `Message.senderName`
    /// values stored with the wrapping quotes Outlook and Exchange put around
    /// a name (`'Jacob Laycock' <…>`), from before
    /// `EmailNormalizer.sanitizeDisplayName` peeled them. Display paths and the
    /// ranking already read such a row as its unquoted form; this pass rewrites
    /// the rows, so readers that show the stored value as is (the full-email
    /// reader, forwarded and reply headers) lose the quotes too, and refreshes
    /// the stored titles of the conversations involved, which spell the
    /// quoted name until their next rollup. The new value is exactly what
    /// ingestion now stores for the same header.
    ///
    /// Idempotent: a peeled row no longer matches, so a re-run writes nothing.
    /// The flag is only written after a successful save. The titles are
    /// refreshed in the same save, the way sync refreshes them after
    /// `updateKnownParticipantDisplayNames`; a `hasRefreshedConversationNames`
    /// key bump instead would re-derive every conversation's name on every
    /// device.
    func peelQuoteWrappedDisplayNamesIfNeeded(in context: NSManagedObjectContext) async {
        await migrationFlags.runIfNeeded(.quoteWrappedDisplayNameRepair) {
            await peelQuoteWrappedDisplayNames(in: context)
        }
    }

    /// The pass itself: `.completed` only once its reads answered and its save returned.
    private func peelQuoteWrappedDisplayNames(in context: NSManagedObjectContext) async -> OneShotMigration.PassOutcome {
        let startTime = CFAbsoluteTimeGetCurrent()

        let result: (changedPersonEmails: Set<String>, conversationIDs: Set<NSManagedObjectID>, messageCount: Int)? = await context.perform {
            // Sanitized values are trimmed, so a wrapped one starts with its
            // opening quote; the peel below decides whether it is wrapped
            // ("'Til Tuesday" is not).
            func startsWithWrappingQuote(_ key: String) -> NSPredicate {
                NSCompoundPredicate(orPredicateWithSubpredicates: EmailNormalizer.wrappingQuoteOpeners.map {
                    NSPredicate(format: "%K BEGINSWITH %@", key, $0)
                })
            }

            let personRequest = Person.fetchRequest()
            personRequest.predicate = startsWithWrappingQuote("displayName")
            personRequest.fetchBatchSize = 100
            personRequest.relationshipKeyPathsForPrefetching = ["conversationParticipations.conversation"]

            let messageRequest = Message.fetchRequest()
            messageRequest.predicate = startsWithWrappingQuote("senderName")
            messageRequest.fetchBatchSize = 200
            messageRequest.relationshipKeyPathsForPrefetching = ["conversation"]

            let persons: [Person]
            let messages: [Message]
            do {
                persons = try context.fetch(personRequest)
                messages = try context.fetch(messageRequest)
            } catch {
                // An unreadable store is not "no quoted rows": leave the flag
                // clear so the next cleanup retries.
                Log.error("Quote-wrapped display name repair fetch failed", category: .coreData, error: error)
                return nil
            }

            var changedPersonEmails: Set<String> = []
            var conversationIDs: Set<NSManagedObjectID> = []
            for person in persons {
                guard let stored = person.displayName,
                      let peeled = Self.peeledDisplayName(stored) else { continue }
                person.displayName = peeled.isEmpty ? nil : peeled
                changedPersonEmails.insert(EmailNormalizer.normalize(person.email))
                for participation in person.conversationParticipations ?? [] {
                    if let conversationID = participation.conversation?.objectID {
                        conversationIDs.insert(conversationID)
                    }
                }
            }

            var messageCount = 0
            for message in messages {
                guard let stored = message.senderName,
                      let peeled = Self.peeledDisplayName(stored) else { continue }
                message.senderName = peeled.isEmpty ? nil : peeled
                messageCount += 1
                if let conversationID = message.conversation?.objectID {
                    conversationIDs.insert(conversationID)
                }
            }

            return (changedPersonEmails, conversationIDs, messageCount)
        }

        guard let result else { return .notCompleted }

        // Stored titles were derived from the quoted names; refresh them from
        // the peeled rows before the one save below.
        guard await conversationManager.updateConversationDisplayNames(
            conversationIDs: result.conversationIDs,
            in: context
        ) else {
            await context.perform { context.rollback() }
            Log.warning("Quote-wrapped display name repair title refresh failed; will retry next cleanup", category: .coreData)
            return .notCompleted
        }

        guard await context.performSaveIfNeeded(caller: "DataCleanupService.peelQuoteWrappedDisplayNames") else {
            // Left staged, the repair would be committed by the next save of
            // this context (the cleanup hold retries one at once) with the
            // flag clear and no cache invalidation; the re-run would then
            // find nothing to peel and never invalidate PersonCache.
            await context.perform { context.rollback() }
            Log.warning("Quote-wrapped display name repair save failed; will retry next cleanup", category: .coreData)
            return .notCompleted
        }

        // The flag is latched by `runIfNeeded` from the `.completed` returned below.
        if !result.changedPersonEmails.isEmpty {
            // Cached person rows still carry the quotes; invalidate them and
            // notify readers (participant sheets, live titles) so the peeled
            // names publish.
            PersonDisplayInfoChangeNotification.invalidatePersonCacheAndPostLater(
                emails: result.changedPersonEmails
            )
        }

        if !result.changedPersonEmails.isEmpty || result.messageCount > 0 {
            let duration = CFAbsoluteTimeGetCurrent() - startTime
            Log.info(
                "Quote-wrapped display name repair peeled \(result.changedPersonEmails.count) person(s), \(result.messageCount) message(s), refreshed \(result.conversationIDs.count) conversation title(s) in \(String(format: "%.2f", duration))s",
                category: .coreData
            )
        }
        return .completed
    }

    /// `stored` with its wrapping quotes peeled, or nil when it has none to
    /// peel (an inner quote, or none at all), so the row is left untouched.
    private static func peeledDisplayName(_ stored: String) -> String? {
        let peeled = EmailNormalizer.strippingWrappingQuotes(stored)
        return peeled == stored.trimmingCharacters(in: .whitespacesAndNewlines) ? nil : peeled
    }
}

// MARK: - Participant-Set Split Migration

extension DataCleanupService {

    // Bump whenever strict participant extraction changes so stores that already
    // completed an older pass are re-evaluated with the corrected identity rule.
    // A bumped key takes the next epoch in the one-shot table
    // (`OneShotMigration.participantSetSplit`).
    static let participantSetSplitMigrationKey = "hasDoneParticipantSetSplitV2"

    /// One-time migration: re-buckets every message into the conversation matching
    /// its strict participant set (From+To+Cc minus the user's aliases). Splits
    /// Gmail threads whose recipients changed mid-thread and folds mis-homed
    /// messages into the existing conversation for their set — the inverse of the
    /// retired gmThreadId merge, matching the strict participant-keyed router.
    ///
    /// Idempotent: interim saves are safe because a re-run skips every message
    /// whose conversation already carries its strict hash. The flag is written
    /// only after the final phase saves successfully.
    ///
    /// - Parameter contactPass: What the contact pass earlier in the same hold did. What it left
    ///   unfinished is owed beside the record, which is written only after the hold; where it
    ///   made no repair, the merge is skipped. The default is a hold with no contact pass,
    ///   whose record is all that is owed: the tests that run the split alone.
    func splitConversationsByParticipantSetIfNeeded(
        in context: NSManagedObjectContext,
        contactPass: ContactUnificationHoldOutcome = .repaired(unfinishedRowAddresses: [])
    ) async {
        await migrationFlags.runIfNeeded(.participantSetSplit) {
            await splitConversationsByParticipantSet(in: context, contactPass: contactPass)
        }
    }

    /// The pass itself: `.completed` only once its final save returned and no protected
    /// anchor kept a conversation from it.
    private func splitConversationsByParticipantSet(
        in context: NSManagedObjectContext,
        contactPass: ContactUnificationHoldOutcome
    ) async -> OneShotMigration.PassOutcome {
        // Aliases are load-bearing for identity hashes: they must match what the
        // router excludes. Without an Account (pre-auth) we cannot compute strict
        // identities — return WITHOUT burning the flag so the next cleanup retries.
        let myAliases = await identityAliasProvider(context)
        guard !myAliases.isEmpty else { return .notCompleted }
        // Linked addresses are part of identity too, and the whole run hashes
        // with the one map the router is using.
        let contactLinks = contactLinkStore.snapshot()

        Log.info("Starting participant-set conversation split migration...", category: .coreData)
        let startTime = CFAbsoluteTimeGetCurrent()

        // Interim rollups run on the background context queue, where the
        // @MainActor AuthSession-backed email source is unavailable — derive
        // the rollup email from the Account row instead.
        let myEmail: String = await context.perform {
            (try? context.fetch(Account.fetchRequest()).first)?.email ?? ""
        }

        // Phase 1: re-home each message whose strict hash differs from its conversation's.
        guard let rehome = await rehomeMessagesByParticipantSet(
            myAliases: myAliases,
            contactLinks: contactLinks,
            myEmail: myEmail,
            in: context
        ) else {
            Log.warning("Participant-set split migration aborted; will retry next cleanup", category: .coreData)
            return .notCompleted
        }
        let touchedIDs = rehome.touchedConversationIDs
        let rowRepairCandidateIDs = rehome.participantRowRepairCandidateIDs

        // Phase 2: sweep emptied shells, collapse duplicate actives, repair stale
        // participant rows, then recompute rollups for everything the re-home touched.
        guard await deleteEmptiedConversations(
            lastDestinationBySource: rehome.lastDestinationBySource,
            in: context
        ) else {
            Log.warning("Participant-set split migration sweep failed; will retry next cleanup", category: .coreData)
            return .notCompleted
        }
        // Its hashes come from the messages it re-homed, and the rows are repaired below, so
        // only a conversation a contact pass still owes is asked about here. With the owed
        // record unreadable, or this hold's contact pass having made no repair, nothing is
        // merged: the 6-hour merge, which asks every conversation, merges what is left once
        // the rows below are repaired.
        let mergedWinnerIDs: Set<NSManagedObjectID>
        switch (contactPass, owedUnificationAddresses.storedAddresses()) {
        case (.notRepaired, _):
            Log.warning("Participant-set duplicate merge skipped: this hold's contact pass made no repair", category: .coreData)
            mergedWinnerIDs = []
        case (.repaired, nil):
            Log.warning("Participant-set duplicate merge skipped: the owed contact addresses are unreadable", category: .coreData)
            mergedWinnerIDs = []
        case (.repaired(let unfinishedThisHold), let owed?):
            guard let merged = await mergeActiveConversationDuplicates(
                in: context,
                rowCheck: .owedConversations(
                    owed: owed.union(unfinishedThisHold),
                    hashedWith: ParticipantHashRepair.Hashing(myAliases: myAliases, contactLinks: contactLinks)
                )
            ) else {
                await context.perform { context.rollback() }
                Log.warning("Participant-set duplicate merge failed; will retry next cleanup", category: .coreData)
                return .notCompleted
            }
            mergedWinnerIDs = merged
        }
        guard await rebuildParticipantRowsForRehomedConversations(
            candidateIDs: rowRepairCandidateIDs.union(mergedWinnerIDs),
            myAliases: myAliases,
            contactLinks: contactLinks,
            in: context
        ) else {
            Log.warning("Participant-set row rebuild failed; will retry next cleanup", category: .coreData)
            return .notCompleted
        }
        guard await conversationManager.updateRollupsForModifiedConversations(
            conversationIDs: touchedIDs,
            in: context
        ) else {
            await context.perform { context.rollback() }
            Log.warning("Participant-set rollup refresh failed; will retry next cleanup", category: .coreData)
            return .notCompleted
        }

        guard await context.performSaveIfNeeded(caller: "DataCleanupService.splitConversationsByParticipantSet") else {
            Log.warning("Participant-set split migration final save failed; will retry next cleanup", category: .coreData)
            return .notCompleted
        }

        guard !rehome.blockedByProtectedConversation else {
            Log.debug(
                "Participant-set split repaired available conversations but left its flag clear for a protected anchor",
                category: .coreData
            )
            return .notCompleted
        }

        // The flag is latched by `runIfNeeded` from the `.completed` returned below.
        let duration = CFAbsoluteTimeGetCurrent() - startTime
        Log.info("Participant-set conversation split migration complete in \(String(format: "%.2f", duration))s (touched \(touchedIDs.count) conversation(s))", category: .coreData)
        return .completed
    }

    struct RehomeResult {
        let touchedConversationIDs: Set<NSManagedObjectID>
        /// Every non-protected conversation with a resident, derivable strict
        /// identity. Unlike `touchedConversationIDs`, this is repopulated on a
        /// retry after Phase 1 already saved its moves, so a failed Phase 2c
        /// save cannot permanently skip participant-row repair.
        let participantRowRepairCandidateIDs: Set<NSManagedObjectID>
        /// Where each source conversation's messages last went, so user state
        /// (pinned/muted) can follow a fully-drained shell to its destination.
        let lastDestinationBySource: [NSManagedObjectID: NSManagedObjectID]
        /// A retained send anchor still needs re-homing after its record
        /// clears, or a chat-preview retry anchor after the retry drops it.
        let blockedByProtectedConversation: Bool
    }

    /// Phase 1: walks all messages in deterministic order and reassigns any whose
    /// strict participant hash differs from its conversation's stored hash.
    /// Returns the objectIDs of every conversation that gained or lost a message,
    /// or nil when the initial fetch fails (caller retries next cleanup).
    private func rehomeMessagesByParticipantSet(
        myAliases: Set<String>,
        contactLinks: ContactLinkedAddresses,
        myEmail: String,
        in context: NSManagedObjectContext
    ) async -> RehomeResult? {
        await context.perform { [self] in
            let request = Message.fetchRequest()
            request.sortDescriptors = [
                NSSortDescriptor(key: "internalDate", ascending: true),
                NSSortDescriptor(key: "id", ascending: true)
            ]
            request.fetchBatchSize = 500
            request.relationshipKeyPathsForPrefetching = [
                "participants", "participants.person", "conversation"
            ]

            let messages: [Message]
            do {
                messages = try context.fetch(request)
            } catch {
                Log.error("Failed to fetch messages for participant-set split migration", category: .coreData, error: error)
                return nil
            }

            var destinationByHash: [String: Conversation] = [:]
            var touchedConversationIDs: Set<NSManagedObjectID> = []
            var participantRowRepairCandidateIDs: Set<NSManagedObjectID> = []
            var lastDestinationBySource: [NSManagedObjectID: NSManagedObjectID] = [:]
            var drainedSourceIDs: Set<NSManagedObjectID> = []
            var createdDestinationIDs: Set<NSManagedObjectID> = []
            var touchedThisBatch: Set<Conversation> = []
            var movedCount = 0
            var processed = 0
            var blockedByProtectedConversation = false

            let outboundSendRecords: [OutboundSendMutationRecord]
            let pendingSendConversationIds: Set<UUID>
            let chatPreviewRetryAnchors: ChatPreviewRepair.DeferredRetryAnchors
            do {
                outboundSendRecords = try context.fetch(OutboundSendMutationRecord.fetchRequest())
                pendingSendConversationIds = try pendingSendConversationIDs(
                    in: context, sendRecords: outboundSendRecords
                )
                chatPreviewRetryAnchors = try self.chatPreviewRetryAnchors(in: context)
            } catch {
                Log.error(
                    "Failed to fetch protected references before participant-set re-home",
                    category: .coreData,
                    error: error
                )
                return nil
            }
            let hasRollbackCapableSend = outboundSendRecords.contains { record in
                record.recordState == .preAdmission || record.recordState == .inFlight
            }
            guard !hasRollbackCapableSend else {
                // A send rollback owns the pending conversation's membership and
                // rollup snapshot while the network request is in flight. This
                // state is brief; retained failed/ambiguous records are instead
                // skipped per-anchor below so they cannot starve mailbox repair.
                Log.debug(
                    "Deferring participant-set split while a rollback-capable send is pending",
                    category: .coreData
                )
                return nil
            }

            for message in messages {
                var processingError: Error?
                autoreleasepool {
                    // Messages without derivable identity (including legacy or
                    // partially imported row-less sends) stay put, keeping their
                    // conversations alive for send reconciliation.
                    guard let identity = message.strictParticipantSetIdentity(
                        myAliases: myAliases,
                        contactLinks: contactLinks
                    ) else {
                        return
                    }
                    let source = message.conversation
                    let currentHash = source?.participantHash?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if currentHash == identity.participantHash {
                        if let source {
                            if pendingSendConversationIds.contains(source.id) {
                                if conversationNeedsParticipantRowRepair(
                                    source,
                                    identity: identity,
                                    myAliases: myAliases,
                                    contactLinks: contactLinks
                                ) {
                                    blockedByProtectedConversation = true
                                }
                            } else {
                                participantRowRepairCandidateIDs.insert(source.objectID)
                            }
                        }
                        return
                    }
                    // List-Id is persisted on the message and remains an
                    // independently authoritative destination key.
                    if let source, identity.type != .list {
                        // Older persistence retained only the first mailbox
                        // from a multi-address From header. Without the raw
                        // header, a missing normal sender is indistinguishable
                        // from a thread-merged row. Move only when the source's
                        // validated rows reduce to the same strict identity.
                        guard let repairedSourceIdentity = validatedConversationIdentity(
                            source,
                            myAliases: myAliases,
                            contactLinks: contactLinks
                        ), repairedSourceIdentity.participantHash == identity.participantHash else {
                            return
                        }
                    }
                    if let source,
                       pendingSendConversationIds.contains(source.id) {
                        blockedByProtectedConversation = true
                        return
                    }
                    // A deferred chat-preview retry re-derives this source's
                    // rows by its ID (or, once merged away, its hash); moving
                    // one to another hash now strands it on the old preview,
                    // because the main scan already passed it. The common path:
                    // a retained send defers the source, its record clears,
                    // and this sync's cleanup runs before the `.syncCompleted`
                    // retry. Leave the flag clear and move it once the retry
                    // has re-derived it and dropped the entry.
                    if let source, chatPreviewRetryAnchors.anchors(source) {
                        blockedByProtectedConversation = true
                        return
                    }

                    do {
                        let destination: Conversation
                        if let cached = destinationByHash[identity.participantHash],
                           !drainedSourceIDs.contains(cached.objectID),
                           !pendingSendConversationIds.contains(cached.id) {
                            destination = cached
                        } else {
                            let lookup = try fetchConversationForRehome(
                                participantHash: identity.participantHash,
                                excluding: drainedSourceIDs,
                                excludingConversationIDs: pendingSendConversationIds,
                                in: context
                            )
                            if let existing = lookup.conversation {
                                destinationByHash[identity.participantHash] = existing
                                destination = existing
                            } else {
                                guard !lookup.hasProtectedCandidate else {
                                    // Creating a parallel same-hash shell would
                                    // permanently split this chat because the
                                    // protected anchor cannot participate in the
                                    // duplicate merge. Retry when its send record
                                    // clears and use the original destination.
                                    blockedByProtectedConversation = true
                                    return
                                }
                                let created = try ConversationFactory.create(
                                    for: makeConversationIdentity(from: identity),
                                    initialLastMessageDate: message.internalDate,
                                    initialSnippet: message.conversationPreviewText,
                                    initialInboxSeed: ConversationInboxSeed(
                                        isInboxArrival: message.hasInboxLabel,
                                        isUnread: message.isUnread,
                                        messageDate: message.internalDate
                                    ),
                                    in: context
                                )
                                // Permanent ID now: temporary IDs recorded in maps and
                                // touched sets would go stale at an interim save.
                                try context.obtainPermanentIDs(for: [created])
                                if let source, let archivedAt = source.archivedAt {
                                    // Rollup intentionally preserves the current
                                    // state for sent-only/latest-outgoing chats. A
                                    // replacement for an archived source must begin
                                    // archived or old sent mail resurfaces.
                                    created.archivedAt = archivedAt
                                    created.hidden = source.hidden
                                }
                                createdDestinationIDs.insert(created.objectID)
                                destinationByHash[identity.participantHash] = created
                                destination = created
                            }
                        }

                        if let previous = source {
                            if createdDestinationIDs.contains(destination.objectID),
                               previous.archivedAt == nil {
                                // Active wins when a newly created destination
                                // combines rows from active and archived sources.
                                destination.archivedAt = nil
                                destination.hidden = false
                            }
                            touchedConversationIDs.insert(previous.objectID)
                            touchedThisBatch.insert(previous)
                            lastDestinationBySource[previous.objectID] = destination.objectID

                            message.conversation = destination

                            // Transfer user state before the next interim save. A
                            // drained stale shell cannot become a later destination,
                            // so the state follows the content that emptied it.
                            if (previous.messages ?? []).isEmpty,
                               !pendingSendConversationIds.contains(previous.id) {
                                destination.pinned = destination.pinned || previous.pinned
                                destination.muted = destination.muted || previous.muted
                                previous.pinned = false
                                previous.muted = false
                                drainedSourceIDs.insert(previous.objectID)
                            }
                        } else {
                            message.conversation = destination
                        }
                        touchedConversationIDs.insert(destination.objectID)
                        participantRowRepairCandidateIDs.insert(destination.objectID)
                        touchedThisBatch.insert(destination)
                        movedCount += 1
                    } catch {
                        processingError = error
                    }
                }

                if let processingError {
                    Log.error(
                        "Participant-set re-home failed while processing message",
                        category: .coreData,
                        error: processingError
                    )
                    context.rollback()
                    return nil
                }

                processed += 1
                if processed % 500 == 0 {
                    if !touchedThisBatch.isEmpty {
                        // Roll up before each interim save so no published row carries
                        // stale unread counts; the final pass recomputes everything.
                        conversationManager.updateConversationRollups(
                            for: touchedThisBatch.filter { !$0.isDeleted },
                            in: context,
                            myEmail: myEmail
                        )
                    }
                    if context.hasChanges {
                        guard coreDataStack.saveIfNeeded(
                            context: context,
                            caller: "DataCleanupService.rehomeMessagesByParticipantSet.interim"
                        ) else {
                            context.rollback()
                            return nil
                        }
                        touchedThisBatch.removeAll()
                    }
                    // Release faulted rows unconditionally: memory grows with
                    // messages READ, not messages moved, so a mostly-correct
                    // store still needs periodic re-faulting.
                    context.refreshAllObjects()
                }
            }

            conversationManager.updateConversationRollups(
                for: touchedThisBatch.filter { !$0.isDeleted },
                in: context,
                myEmail: myEmail
            )
            guard coreDataStack.saveIfNeeded(
                context: context,
                caller: "DataCleanupService.rehomeMessagesByParticipantSet.final"
            ) else {
                context.rollback()
                return nil
            }

            if movedCount > 0 {
                Log.info("Participant-set split re-homed \(movedCount) message(s) across \(touchedConversationIDs.count) conversation(s)", category: .coreData)
            }
            return RehomeResult(
                touchedConversationIDs: touchedConversationIDs,
                participantRowRepairCandidateIDs: participantRowRepairCandidateIDs,
                lastDestinationBySource: lastDestinationBySource,
                blockedByProtectedConversation: blockedByProtectedConversation
            )
        }
    }

    /// Selection-only destination lookup: folds re-homed historical messages into
    /// the most recent epoch for their set (active preferred, else newest
    /// archived). `reactivateArchivedIfNeeded: true` here only widens SELECTION
    /// to archived candidates; nothing un-archives them in this pass — the final
    /// rollup's `applyArchiveState` reactivates only if the folded messages
    /// carry INBOX.
    private func fetchConversationForRehome(
        participantHash: String,
        excluding excludedObjectIDs: Set<NSManagedObjectID>,
        excludingConversationIDs: Set<UUID>,
        in context: NSManagedObjectContext
    ) throws -> (conversation: Conversation?, hasProtectedCandidate: Bool) {
        let request = Conversation.fetchRequest()
        request.predicate = NSPredicate(format: "participantHash == %@", participantHash)
        request.includesPendingChanges = true

        let fetched = try context.fetch(request)
        let viable = fetched.filter { !excludedObjectIDs.contains($0.objectID) }
        let selection = viable.isEmpty ? nil : ConversationRoutingPolicy()
            .selectParticipantHashConversation(
                from: viable,
                reactivateArchivedIfNeeded: true
            )
        guard let selection else { return (nil, false) }
        guard !excludingConversationIDs.contains(selection.id) else {
            return (nil, true)
        }
        return (selection, false)
    }

    /// Phase 2a: deletes conversations the re-home emptied after all message moves
    /// and their interim saves have completed.
    ///
    /// Sweeps store-wide rather than only this run's touched set: a crash between
    /// an interim save and this phase leaves fully-drained shells that a re-run
    /// never touches again (no movers remain), and the generic
    /// `removeEmptyConversations` pass cannot catch them because its predicate
    /// requires zero participant rows. A creation-time grace period protects
    /// freshly created compose shells alongside the pending-send guard.
    private func deleteEmptiedConversations(
        lastDestinationBySource: [NSManagedObjectID: NSManagedObjectID],
        in context: NSManagedObjectContext
    ) async -> Bool {
        let result: (deletedObjectIDs: [NSManagedObjectID], succeeded: Bool) = await context.perform { [self] in
            // Conversations referenced by in-flight optimistic sends must survive
            // even when they look empty here: their optimistic message may be
            // unsaved on the view context and invisible to this background context.
            let pendingSendConversationIds: Set<UUID>
            let pendingActionsByConversationID: [UUID: [PendingAction]]
            do {
                pendingSendConversationIds = try pendingSendConversationIDs(in: context)
                pendingActionsByConversationID = try PendingAction.referencesByConversationID(
                    in: context
                )
            } catch {
                Log.error(
                    "Failed to fetch protected references before emptied-conversation sweep",
                    category: .coreData,
                    error: error
                )
                return ([], false)
            }

            let request = Conversation.fetchRequest()
            request.predicate = NSPredicate(format: "messages.@count == 0")
            let emptyConversations: [Conversation]
            do {
                emptyConversations = try context.fetch(request)
            } catch {
                Log.error(
                    "Failed to fetch emptied conversations for participant-set sweep",
                    category: .coreData,
                    error: error
                )
                return ([], false)
            }
            let creationGrace: TimeInterval = 60 * 60

            var deleted: [NSManagedObjectID] = []
            for conversation in emptyConversations {
                guard !pendingSendConversationIds.contains(conversation.id) else { continue }
                let knownDestinationID = lastDestinationBySource[conversation.objectID]
                if knownDestinationID == nil,
                   let createdAt = conversation.createdAt,
                   Date().timeIntervalSince(createdAt) < creationGrace {
                    continue
                }

                let referencedActions = pendingActionsByConversationID[conversation.id] ?? []
                let knownDestination = knownDestinationID.flatMap {
                    try? context.existingObject(with: $0) as? Conversation
                }
                if !referencedActions.isEmpty {
                    guard let knownDestination, !knownDestination.isDeleted else {
                        // A prior interrupted run may leave no reconstructable
                        // source-to-destination map. Keep its hidden shell so a
                        // still-live queued action is never orphaned as debris.
                        ConversationRollupSnapshot.make(from: []).apply(to: conversation)
                        continue
                    }
                    for action in referencedActions {
                        action.conversationId = knownDestination.id
                    }
                }

                // Never discard conversation-level user state. A fully-drained
                // shell can transfer it only when this run knows where its
                // messages went. After a crash, the retry may see the persisted
                // empty shell but have no source-to-destination map; retain that
                // shell instead of silently losing pin/mute state.
                if conversation.pinned || conversation.muted {
                    guard let destination = knownDestination,
                          !destination.isDeleted else {
                        ConversationRollupSnapshot.make(from: []).apply(to: conversation)
                        continue
                    }
                    destination.pinned = destination.pinned || conversation.pinned
                    destination.muted = destination.muted || conversation.muted
                }

                deleted.append(conversation.objectID)
                context.delete(conversation)
            }

            if !deleted.isEmpty || context.hasChanges {
                guard coreDataStack.saveIfNeeded(
                    context: context,
                    caller: "DataCleanupService.deleteEmptiedConversations"
                ) else {
                    context.rollback()
                    return ([], false)
                }
            }
            return (deleted, true)
        }

        guard result.succeeded else { return false }
        let deletedObjectIDs = result.deletedObjectIDs
        if !deletedObjectIDs.isEmpty {
            NSManagedObjectContext.mergeChanges(
                fromRemoteContextSave: [NSDeletedObjectsKey: deletedObjectIDs],
                into: [coreDataStack.viewContext]
            )
            Log.info("Participant-set split removed \(deletedObjectIDs.count) emptied conversation shell(s)", category: .coreData)
        }
        return true
    }

    /// Phase 2c: conversations that kept their hash through the re-home can still
    /// carry participant rows from their thread-merged past. Replies address the
    /// conversation's participant rows, and the maintenance hash-fix pass
    /// recomputes hashes FROM those rows, so stale rows would send replies to the
    /// wrong people and fight the router. Rebuild rows from message-derived
    /// identity wherever they diverge.
    private func rebuildParticipantRowsForRehomedConversations(
        candidateIDs: Set<NSManagedObjectID>,
        myAliases: Set<String>,
        contactLinks: ContactLinkedAddresses,
        in context: NSManagedObjectContext
    ) async -> Bool {
        await context.perform {
            var rebuiltCount = 0

            for objectID in candidateIDs {
                guard let conversation = try? context.existingObject(with: objectID) as? Conversation,
                      !conversation.isDeleted,
                      let conversationHash = conversation.participantHash else { continue }

                // List conversations share their "l|" hash across messages
                // whose participant sets differ, so no single message defines
                // the expected rows — a rebuild would copy whichever message
                // the unordered relationship yields first. Their rows seed
                // once at creation and stay put.
                if conversation.conversationType == .list { continue }

                // Post re-home, every message with derivable identity in this
                // conversation shares its hash; any of them defines the expected
                // rows (lazy: one identity computation, not one per message).
                guard let identity = (conversation.messages ?? []).lazy
                    .compactMap({
                        $0.strictParticipantSetIdentity(myAliases: myAliases, contactLinks: contactLinks)
                    })
                    .first(where: { $0.participantHash == conversationHash }) else { continue }

                let rowsNeedRepair = !Self.participantRows(
                    of: conversation,
                    standFor: identity,
                    myAliases: myAliases,
                    contactLinks: contactLinks
                )
                let typeNeedsRepair = conversation.conversationType != identity.type
                guard rowsNeedRepair || typeNeedsRepair else { continue }

                if rowsNeedRepair {
                    for row in conversation.participants ?? [] {
                        context.delete(row)
                    }
                    do {
                        for email in identity.participants {
                            let person = try PersonFactory.findOrCreate(
                                email: email,
                                displayName: nil,
                                in: context
                            )
                            _ = try ConversationFactory.createParticipant(
                                person: person,
                                conversation: conversation,
                                role: .normal,
                                in: context
                            )
                        }
                    } catch {
                        Log.error(
                            "Failed to rebuild participant rows after participant-set split",
                            category: .coreData,
                            error: error
                        )
                        context.rollback()
                        return false
                    }
                }
                conversation.conversationType = identity.type
                rebuiltCount += 1
            }

            if rebuiltCount > 0 {
                guard self.coreDataStack.saveIfNeeded(
                    context: context,
                    caller: "DataCleanupService.rebuildParticipantRowsForRehomedConversations"
                ) else {
                    context.rollback()
                    return false
                }
                Log.info("Rebuilt participant rows for \(rebuiltCount) conversation(s) after participant-set split", category: .coreData)
            }
            return true
        }
    }

    private func conversationNeedsParticipantRowRepair(
        _ conversation: Conversation,
        identity: ParticipantSetIdentity,
        myAliases: Set<String>,
        contactLinks: ContactLinkedAddresses
    ) -> Bool {
        // List rows are seeded from list metadata rather than one arbitrary
        // message and are intentionally not rebuilt by Phase 2c.
        guard conversation.conversationType != .list else { return false }
        return !Self.participantRows(
            of: conversation,
            standFor: identity,
            myAliases: myAliases,
            contactLinks: contactLinks
        ) || conversation.conversationType != identity.type
    }

    /// Whether a conversation's participant rows already stand for the people
    /// `identity` names.
    ///
    /// Compared person by person, not address by address: the messages of a
    /// conversation that unifies someone's two addresses
    /// (`ContactLinkedAddresses`) do not all carry the same one, so whichever
    /// message supplied `identity` would otherwise decide the rows, and they
    /// would be rebuilt back and forth from one run to the next. With nothing
    /// linked this is the plain comparison of the two address sets.
    private static func participantRows(
        of conversation: Conversation,
        standFor identity: ParticipantSetIdentity,
        myAliases: Set<String>,
        contactLinks: ContactLinkedAddresses
    ) -> Bool {
        func people(_ addresses: some Sequence<String>) -> Set<String> {
            Set(addresses.map { contactLinks.canonicalAddress(for: $0, excluding: myAliases) })
        }
        let current = (conversation.participants ?? [])
            .compactMap { $0.person }
            .map { normalizedEmail($0.email) }
        return people(identity.participants) == people(current)
    }

    /// Returns the HME/self-filtered identity only when the source rows are
    /// internally consistent with the source's stored hash. This makes legacy
    /// one-From-row stores conservative without rejecting known self/HME repair.
    private func validatedConversationIdentity(
        _ conversation: Conversation,
        myAliases: Set<String>,
        contactLinks: ContactLinkedAddresses
    ) -> ParticipantSetIdentity? {
        let rows = Array(conversation.participants ?? [])
        guard !rows.isEmpty,
              !rows.contains(where: { $0.participantRole == .listAddress }) else {
            return nil
        }

        var rawEmails = Set<String>()
        var withoutHideMyEmail = Set<String>()
        for row in rows {
            guard let person = row.person else { return nil }
            let email = normalizedEmail(person.email)
            guard !email.isEmpty else { return nil }
            rawEmails.insert(email)
            if !EmailNormalizer.isHideMyEmailDisplayName(person.displayName) {
                withoutHideMyEmail.insert(email)
            }
        }

        let rawHash = calculateParticipantHash(from: Array(rawEmails))
        let selfFilteredIdentity = makeParticipantSetIdentity(
            normalizedEmails: rawEmails,
            myAliases: myAliases,
            contactLinks: contactLinks
        )
        let repairedIdentity = makeParticipantSetIdentity(
            normalizedEmails: withoutHideMyEmail,
            myAliases: myAliases,
            contactLinks: contactLinks
        )
        let sourceHash = conversation.participantHash?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard sourceHash == rawHash ||
                sourceHash == selfFilteredIdentity.participantHash ||
                sourceHash == repairedIdentity.participantHash else {
            return nil
        }
        return repairedIdentity
    }
}
