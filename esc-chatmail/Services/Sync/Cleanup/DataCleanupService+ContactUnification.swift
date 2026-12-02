import Foundation
import CoreData

// MARK: - One Chat Per Contact

extension DataCleanupService {

    /// Makes a person who writes from two addresses one chat, when their
    /// contact card lists both (`ContactLinkedAddresses`).
    ///
    /// New mail is routed that way by `makeParticipantSetIdentity`. This pass
    /// is for what is already stored: it adopts the linked addresses Contacts
    /// give now and, when they differ from the ones last applied, gives every
    /// conversation that names a changed address its new hash and merges the
    /// active ones that came to share one.
    ///
    /// It runs first in a sync run's cleanup (after an incremental sync has
    /// saved its mail, and before the first initial sync routes any), and that
    /// position is the point of it. The run owns the store, so nothing is
    /// routing mail; the cleanup-sensitive gate is held, so no optimistic send
    /// is hashing; and every later pass of the hold hashes with the map adopted
    /// here. Adopting anywhere else lets something hash with the new map
    /// before the stored conversations carry its hashes, and that mail opens a
    /// second chat.
    ///
    /// What was applied is kept as the map itself and not as a flag
    /// (`ContactLinkedAddressStore.appliedToConversations`), because the pass
    /// needs to know which addresses changed: it reads only the conversations
    /// that name one. It is recorded once the pass's merges have been made
    /// (`finishContactUnification`). A fetch or save that failed, or aliases
    /// not yet known, leave it as it was; an anchored conversation the pass
    /// could not finish, or a merge it could not make, leaves as it was only
    /// the components of changed addresses those conversations touch, so the
    /// next sync's cleanup tries them again; the same pass run twice changes
    /// nothing the second time.
    ///
    /// Meanwhile new mail is already routed by the adopted map, so a
    /// conversation left on its old hash loses its mail to a second chat.
    /// That is why a conversation a pending send or a saved reply draft
    /// anchors still takes its new hash here, in place: a draft can anchor
    /// its chat for weeks. Only its rows and the merge with the chat that
    /// came to share its hash wait for the anchor's release. A conversation a
    /// chat-preview retry anchors takes its new hash in place too, since the
    /// retry finds it by its ID: kept on its old hash until the retry had run,
    /// it took the mail of whoever that hash stood for under the new map,
    /// another person where a card had linked one of their addresses to this
    /// one, for as long as a reply kept as "Not sent" held the retry back
    /// (architecture review 2026-11, contacts-person#3's near-miss).
    ///
    /// Unlinking is half of what linking is. When a card stops listing an
    /// address, mail from it opens a chat of its own again, but the messages
    /// already in the shared chat stay there: this pass moves conversations,
    /// not messages.
    ///
    /// The same read adopts the user's own addresses Contacts add
    /// (`ContactLinkedAddressStore.selfAddressesSnapshot`), which every hash
    /// leaves out, and the same pass brings the stored conversations onto them:
    /// a conversation that names an address that came into or left the set is
    /// given the hash the router now makes (`SelfAddressChange`). The set was
    /// read live before; the first pass after that brings every conversation
    /// naming an address either rule took as the user's onto the new one.
    ///
    /// The account's own addresses are the rest of the set every hash leaves
    /// out, and the same pass brings the stored conversations onto them when
    /// Gmail adds or removes a send-as address (`AccountAddressChange`, against
    /// `AppliedAccountAddresses`). The router hashes with a new send-as list
    /// from the run that fetched it, so without this an archived chat whose
    /// rows name an address that became the user's kept its old hash, and new
    /// mail from that person opened a chat beside it. They are recorded by
    /// address, so a pass an anchored conversation kept from finishing records
    /// all but the addresses that conversation names, or nothing where the
    /// next pass would then not reach it (`AccountAddressChange.addressesApplied`).
    ///
    /// What Contacts say is read before the cleanup-sensitive gate is taken
    /// (`readContactsForUnification`), and only adopted here, first in the hold:
    /// the walk of the address book (on a process's first run and after a
    /// change in Contacts) held up every send and draft save waiting on the gate
    /// until 2026-11-28 (architecture review 2026-11, contacts-person#3). Every
    /// run adopts and repairs, an app refresh's included: skipping the pass there
    /// would store mail from an address just added to the user's own card as
    /// someone else's for good, since nothing repairs a stored `isFromMe`; with
    /// no change in Contacts the read is one authorization check and no card.
    ///
    /// The merges are not made here (architecture review 2026-11,
    /// contacts-person#3): each conversation merge read every message of both
    /// conversations, and every one of a pass was made in this hold, which every
    /// send and draft save waits on. The repair here makes every hash, type and
    /// row write, which must be atomic with the adoption, and hands back the
    /// merges, which `finishContactUnification` makes after the caller's hold has
    /// ended, a hold each, before it records what was applied. A pass that could
    /// not finish part of the changed addresses (a send anchoring a chat, a
    /// merge cancelled or failed) records the rest as applied, by component
    /// (`ContactLinkedAddresses.partiallyApplied`), so the next sync reads only
    /// the conversations of what is left.
    ///
    /// - Parameter prepared: What `readContactsForUnification` read before the
    ///   hold; nil when the account's addresses could not be read.
    /// - Returns: What is left to do once the caller's hold has ended, for
    ///   `finishContactUnification`; nil when nothing had changed or the
    ///   account's addresses could not be read.
    func unifyConversationsByContactIfNeeded(
        in context: NSManagedObjectContext,
        prepared: ContactUnificationRead?
    ) async -> ContactUnificationFollowUp? {
        guard let prepared else {
            // A failed read is not "no account addresses": deciding, or
            // recording, a self set for none would drop this account's record.
            return nil
        }
        let known = prepared.knownAddresses
        // What the router has hashed with until now, read before the adoption:
        // after a switch of accounts it is not the applied set.
        let routedBefore = contactLinkStore.selfAddressesSnapshot(forKnown: known)
        let links = contactLinkStore.adopt(prepared.contacts, knownAddresses: known)
        let applied = contactLinkStore.appliedToConversations()
        let selfAddresses = contactLinkStore.selfAddressesSnapshot(forKnown: known)
        // With no account addresses (no Account row yet) there is no self set
        // to decide or record; the links are still applied.
        let selfChange = known.isEmpty ? SelfAddressChange.none : SelfAddressChange(
            applied: contactLinkStore.appliedSelfAddresses(forKnown: known),
            routedBefore: routedBefore,
            current: selfAddresses,
            knownAddresses: known,
            legacyOfLastRead: contactLinkStore.legacySelfAddressesOfLastRead()
        )
        let recordedAccountAddresses = known.isEmpty ? nil : appliedAccountAddresses.addresses(forKnown: known)
        let accountContactSelfSets = [
            selfAddresses,
            routedBefore,
            contactLinkStore.appliedSelfAddresses(forKnown: known),
        ].compactMap { $0 }
        let accountChange = known.isEmpty ? AccountAddressChange.none : AccountAddressChange(
            applied: recordedAccountAddresses,
            current: known,
            contactSelfSets: accountContactSelfSets
        )
        // The steady state, and the whole pass without Contacts access: a few
        // comparisons, and no conversation read.
        // What an earlier pass could not finish is read again whatever changed since.
        let owed = owedUnificationAddresses.addresses()
        guard links != applied || selfChange.needsPass || accountChange.needsPass || !owed.isEmpty else {
            return nil
        }

        let changedAddresses = links.addressesLinkedDifferently(from: applied)
            .union(selfChange.changedAddresses)
            .union(accountChange.changedAddresses)
            .union(owed)
        let repair = await repairParticipantHashes(
            in: context,
            scope: .conversationsNaming(changedAddresses),
            defersMerges: true
        )
        return ContactUnificationFollowUp(
            links: links,
            appliedBefore: applied,
            knownAddresses: known,
            selfAddresses: selfAddresses,
            recordsSelfAddresses: selfChange.isRecordable,
            accountChangeNeedsPass: accountChange.needsPass,
            recordedAccountAddresses: recordedAccountAddresses,
            accountContactSelfSets: accountContactSelfSets,
            changedAddressCount: changedAddresses.count,
            repair: repair
        )
    }

    /// What a unification pass's adoption left to do once the caller's
    /// cleanup-sensitive hold has ended (`finishContactUnification`).
    struct ContactUnificationFollowUp: Sendable {
        let links: ContactLinkedAddresses
        /// The map the stored conversations carried before the pass.
        let appliedBefore: ContactLinkedAddresses
        let knownAddresses: Set<String>
        let selfAddresses: Set<String>
        let recordsSelfAddresses: Bool
        let accountChangeNeedsPass: Bool
        let recordedAccountAddresses: Set<String>?
        let accountContactSelfSets: [Set<String>]
        let changedAddressCount: Int
        /// The hash, type and row writes the hold made and saved, and the merges left.
        let repair: ParticipantHashRepair

        /// What the rows of the conversations the hold left unfinished name, normalized: the
        /// anchored ones and those of the merges left. `finishContactUnification` records them
        /// owed only after the hold, so a pass later in the same hold that must know what is
        /// owed (the participant-set split's duplicate merge) adds these to the record: a
        /// chat-preview retry's anchor can be released while the hold runs.
        var unfinishedRowAddresses: Set<String> {
            var addresses = repair.deferredMerges.reduce(into: Set<String>()) { $0.formUnion($1.rowAddresses) }
            if case .blockedByProtectedConversation(let anchored) = repair.outcome {
                addresses.formUnion(anchored)
            }
            return addresses
        }
    }

    /// What a contact unification pass earlier in the same hold tells the participant-set
    /// split's duplicate merge (`splitConversationsByParticipantSetIfNeeded`), which runs before
    /// the pass's finish has recorded anything.
    enum ContactUnificationHoldOutcome: Sendable, Equatable {
        /// The pass's repair committed, or it had nothing to repair: the stored hashes are the
        /// ones it adopted, but for the conversations whose rows name these addresses, which its
        /// finish records owed only after the hold.
        case repaired(unfinishedRowAddresses: Set<String>)
        /// The pass made no repair: the account's addresses could not be read, or its repair
        /// committed nothing. A pass an earlier process ended between its hold and its finish
        /// left hashes no owed record names, which only a repair of this hold brings back in
        /// line, so the merge cannot tell which conversations a contact pass still owes
        /// (contacts-person#3's fourth review, probe 9).
        case notRepaired

        /// - Parameters:
        ///   - read: What the pass was handed (`readContactsForUnification`); nil when the
        ///     account's addresses could not be read, and the pass did nothing.
        ///   - followUp: What the pass returned; nil, with a read, when it had nothing to do.
        init(read: ContactUnificationRead?, followUp: ContactUnificationFollowUp?) {
            guard read != nil else {
                self = .notRepaired
                return
            }
            guard let followUp else {
                self = .repaired(unfinishedRowAddresses: [])
                return
            }
            if followUp.repair.outcome == .incomplete {
                self = .notRepaired
            } else {
                self = .repaired(unfinishedRowAddresses: followUp.unfinishedRowAddresses)
            }
        }
    }

    /// Makes the merges a unification pass left (`ContactUnificationFollowUp`),
    /// each in a cleanup-sensitive hold of its own (`mergeConversationsSharingHash`),
    /// then records what the pass applied. Call it after the hold the pass ran in
    /// has ended, never inside one: each merge takes the gate. A cancelled caller
    /// stops between two merges, and what is left stays unapplied.
    ///
    /// What is recorded follows what was finished. Everything: the adopted map,
    /// the self set and the account's addresses, as before. Part of it (an
    /// anchored conversation, a merge that was blocked, failed or not made): the
    /// adopted map for every component of changed addresses the unfinished
    /// conversations do not touch (`ContactLinkedAddresses.partiallyApplied`), the
    /// account's addresses but those they name
    /// (`AccountAddressChange.addressesApplied`), and no self set. Nothing, when
    /// the repair's hold could not commit.
    func finishContactUnification(
        _ followUp: ContactUnificationFollowUp?,
        in context: NSManagedObjectContext
    ) async {
        guard let followUp else { return }
        var unfinishedAddresses: Set<String>
        var isFinished: Bool
        switch followUp.repair.outcome {
        case .incomplete:
            Log.warning(
                "Contact-linked addresses could not be applied to conversations; will retry next cleanup",
                category: .coreData
            )
            return
        case .completed:
            unfinishedAddresses = []
            isFinished = true
        case .blockedByProtectedConversation(let addresses):
            unfinishedAddresses = addresses
            isFinished = false
        }

        for merge in followUp.repair.deferredMerges {
            // Between two holds: the merges not made leave their components unapplied.
            guard !Task.isCancelled, let hashing = followUp.repair.hashedWith else {
                unfinishedAddresses.formUnion(merge.rowAddresses)
                isFinished = false
                continue
            }
            switch await mergeConversationsSharingHash(merge, hashedWith: hashing, in: context) {
            case .merged:
                break
            case .blockedByProtectedConversation(let addresses):
                unfinishedAddresses.formUnion(addresses.union(merge.rowAddresses))
                isFinished = false
            case .failed:
                unfinishedAddresses.formUnion(merge.rowAddresses)
                isFinished = false
            }
        }

        let known = followUp.knownAddresses
        // Read into every later pass's scope until a pass finishes them: the unfinished
        // conversations' addresses and every address of a component kept as it was.
        owedUnificationAddresses.record(
            isFinished
                ? []
                : unfinishedAddresses.union(
                    followUp.links.addressesOfComponents(from: followUp.appliedBefore, touching: unfinishedAddresses)
                )
        )
        if isFinished {
            contactLinkStore.markAppliedToConversations(followUp.links)
            if followUp.recordsSelfAddresses {
                contactLinkStore.markSelfAddressesApplied(followUp.selfAddresses, knownAddresses: known)
            }
            if followUp.accountChangeNeedsPass {
                appliedAccountAddresses.markApplied(known)
            }
            Log.info(
                "Applied contact-linked addresses to conversations (\(followUp.changedAddressCount) changed address(es))",
                category: .coreData
            )
            return
        }

        let partiallyApplied = ContactLinkedAddresses.partiallyApplied(
            adopted: followUp.links,
            previouslyApplied: followUp.appliedBefore,
            unfinished: unfinishedAddresses
        )
        if partiallyApplied != followUp.appliedBefore {
            contactLinkStore.markAppliedToConversations(partiallyApplied)
        }
        // The account's addresses are recorded by address, so the rest of
        // them can be: left unrecorded, the first pass of an account (every
        // one of its addresses in scope) ran again at every sync for as
        // long as a draft anchored a conversation it could not finish.
        if followUp.accountChangeNeedsPass,
           let advanced = AccountAddressChange.addressesApplied(
               recorded: followUp.recordedAccountAddresses,
               current: known,
               unfinished: unfinishedAddresses,
               contactSelfSets: followUp.accountContactSelfSets
           ) {
            appliedAccountAddresses.markApplied(advanced)
        }
        Log.debug(
            "Contact-linked addresses applied except to conversations a pass could not finish; will retry next cleanup",
            category: .coreData
        )
    }

    /// What the pass adopts, read before the cleanup-sensitive gate is taken: the
    /// account's addresses and what Contacts say (`ContactLinkedAddressStore.readIfNeeded`,
    /// which adopts nothing).
    struct ContactUnificationRead: Sendable {
        let knownAddresses: Set<String>
        let contacts: ContactLinkedAddressStore.ContactsRead?
    }

    /// Reads what `unifyConversationsByContactIfNeeded(in:prepared:)` adopts, before
    /// the caller takes the cleanup-sensitive gate. Nil when the account's addresses
    /// could not be read.
    ///
    /// - Parameter knownAddresses: The account's addresses, when the caller
    ///   has them before the `Account` row is saved (the initial sync); nil
    ///   reads them from the row.
    func readContactsForUnification(
        in context: NSManagedObjectContext,
        knownAddresses: Set<String>? = nil
    ) async -> ContactUnificationRead? {
        let known: Set<String>
        if let knownAddresses {
            known = Set(knownAddresses.map(EmailNormalizer.normalize).filter { !$0.isEmpty })
        } else if let stored = await accountAddresses(in: context) {
            known = stored
        } else {
            return nil
        }
        return ContactUnificationRead(
            knownAddresses: known,
            contacts: contactLinkStore.readIfNeeded(knownAddresses: known)
        )
    }

    /// Runs the adoption pass (`unifyConversationsByContactIfNeeded`) before a
    /// sync run routes its mail, so the mail is stored with what Contacts say
    /// now. Without it the first run after the self set was first adopted
    /// here (an upgrade, a new install, a sign-in to another account) stored
    /// its mail with nothing from Contacts, since the pass in the run's
    /// cleanup comes after the run's mail: mail the user sent from an address
    /// their card adds was stored as someone else's, for good, because nothing
    /// repairs a stored `isFromMe`.
    ///
    /// The same guarantees as the pass in the cleanup: the caller's run owns
    /// the store, and the cleanup-sensitive gate is held here, so nothing
    /// routes or sends between the adoption and the repair. On a context of
    /// its own, never the run's: only the run's save points save that one.
    ///
    /// Announces the end of a cleanup only when it repaired something: in
    /// steady state it is a few comparisons, and the run's own cleanup
    /// announces at its end beside `.syncCompleted`.
    func adoptContactsBeforeRouting(knownAddresses: Set<String>? = nil) async {
        let context = coreDataStack.newBackgroundContext()
        // Before the gate: the walk of the address book holds up no send.
        let prepared = await readContactsForUnification(in: context, knownAddresses: knownAddresses)
        let followUp = await conversationMutationSerializer.performCleanupSensitiveMutation {
            [self] () async -> ContactUnificationFollowUp? in
            let followUp = await unifyConversationsByContactIfNeeded(in: context, prepared: prepared)
            _ = await context.performSaveIfNeeded(caller: "DataCleanupService.adoptContactsBeforeRouting")
            return followUp
        }
        // Outside the hold: each merge takes one of its own. Before the run routes mail.
        await finishContactUnification(followUp, in: context)
        if followUp != nil {
            announceCleanupFinished()
        }
    }

    /// The account's address and its send-as addresses, normalized, read from
    /// the stored `Account` row: what the user's own addresses Contacts add
    /// are decided for. Empty without a row; nil when the read failed, which
    /// is never "none".
    func accountAddresses(in context: NSManagedObjectContext) async -> Set<String>? {
        await context.perform {
            let request = Account.fetchRequest()
            request.fetchLimit = 1
            let rows: [Account]
            do {
                rows = try context.fetch(request)
            } catch {
                Log.error("Failed to read the account's addresses for the self set", category: .coreData, error: error)
                return nil
            }
            guard let account = rows.first else { return [] }
            return Set(([account.email] + account.aliasesArray)
                .map(EmailNormalizer.normalize)
                .filter { !$0.isEmpty })
        }
    }

    /// Which stored conversations a change in the user's own addresses moves.
    struct SelfAddressChange: Equatable {
        /// The addresses whose conversations are given their hash again: every
        /// conversation with a participant row for one of them.
        let changedAddresses: Set<String>
        /// Whether the pass has anything to do for the self set.
        let needsPass: Bool
        /// Whether the current set may be recorded as applied once the pass
        /// completes.
        let isRecordable: Bool

        /// Nothing to do for the self set.
        static let none = SelfAddressChange(changedAddresses: [], needsPass: false, isRecordable: false)

        private init(changedAddresses: Set<String>, needsPass: Bool, isRecordable: Bool) {
            self.changedAddresses = changedAddresses
            self.needsPass = needsPass
            self.isRecordable = isRecordable
        }

        /// - Parameters:
        ///   - applied: The set this account's stored conversations were last
        ///     brought in line with, or nil when none was recorded for it.
        ///   - routedBefore: The set the router hashed with until this pass
        ///     adopted `current`. After a switch of accounts it differs from
        ///     `applied`, and the conversations stored since were hashed with it.
        ///   - current: The adopted set, which the router hashes with now.
        ///   - knownAddresses: The account's address and send-as addresses.
        ///   - legacyOfLastRead: What the rule before the adopted set took as
        ///     the user's, from this process's read; nil when nothing was read.
        ///     Until a set is first recorded, the conversations were hashed
        ///     with that one (or with less, on an install that never ran it),
        ///     so every address either set names is in scope; giving a
        ///     conversation the hash it already has changes nothing. With no
        ///     read and no recorded set there is nothing to record.
        init(
            applied: Set<String>?,
            routedBefore: Set<String>,
            current: Set<String>,
            knownAddresses known: Set<String>,
            legacyOfLastRead: Set<String>?
        ) {
            var changed = routedBefore.symmetricDifference(current)
            var forced = false
            if let applied {
                changed.formUnion(applied.symmetricDifference(current))
                isRecordable = true
            } else if let legacyOfLastRead {
                changed.formUnion(legacyOfLastRead.union(current))
                forced = true
                isRecordable = true
            } else {
                isRecordable = false
            }
            // A note-to-self chat is keyed on the first of the user's addresses
            // in sorted order (`makeParticipantSetIdentity`), and its one row is
            // that address, which need not be one that changed: an address
            // added that sorts first moves the key, and the chat holding the
            // old key names only the old one.
            let keyNow = Self.noteToSelfKey(known: known, contactAddresses: current)
            // The old rule's key only until a set is recorded: after that the
            // stored conversations carry the applied set's, and the old rule's,
            // kept in memory for the process, would put a key in scope at every
            // pass for good.
            let earlierKeys = [applied ?? legacyOfLastRead, routedBefore]
                .compactMap { $0 }
                .compactMap { Self.noteToSelfKey(known: known, contactAddresses: $0) }
            if let keyNow, earlierKeys.contains(where: { $0 != keyNow }) {
                changed.insert(keyNow)
                changed.formUnion(earlierKeys)
            }
            changedAddresses = changed
            needsPass = forced || !changed.isEmpty
        }

        private static func noteToSelfKey(known: Set<String>, contactAddresses: Set<String>) -> String? {
            known.union(contactAddresses).sorted().first
        }
    }

    /// Which stored conversations a change in the account's own addresses
    /// moves: an address Gmail lists as a send-as address now, or no longer.
    ///
    /// A conversation that names an address that came into the set is given
    /// the hash the router now makes, archived ones included, and active ones
    /// that come to share a hash are merged. One that names an address that
    /// left it is given its new hash too, and moves no message: as with an
    /// unlinked address, mail from it opens a chat of its own again. A
    /// conversation stored while an address was the user's has no row for it,
    /// so it is not reached when the address leaves the set.
    struct AccountAddressChange: Equatable {
        /// The addresses whose conversations are given their hash again: every
        /// conversation with a participant row for one of them.
        let changedAddresses: Set<String>

        /// Whether the pass has anything to do for the account's addresses,
        /// and so whether `current` is recorded once it completes.
        var needsPass: Bool { !changedAddresses.isEmpty }

        /// Nothing to do for the account's addresses.
        static let none = AccountAddressChange(changedAddresses: [])

        private init(changedAddresses: Set<String>) {
            self.changedAddresses = changedAddresses
        }

        /// - Parameters:
        ///   - applied: The account addresses this account's stored
        ///     conversations were last brought in line with
        ///     (`AppliedAccountAddresses`), or nil when none was recorded for
        ///     it. Until one is, any of the current addresses may have been
        ///     one the account did not have yet when a conversation naming it
        ///     was stored (the record is new, and a sign-out removes it), so
        ///     every one is in scope once: normally only the note-to-self
        ///     chat has a row for one of them, and giving a conversation the
        ///     hash it already has changes nothing.
        ///   - current: The account's address and send-as addresses now.
        ///   - contactSelfSets: The user's own addresses Contacts add: as
        ///     adopted now, as routed before this pass, and as last applied.
        ///     With the account's they make the note-to-self key.
        init(applied: Set<String>?, current: Set<String>, contactSelfSets: [Set<String>]) {
            let contactSets = contactSelfSets.isEmpty ? [[]] : contactSelfSets
            guard let applied else {
                changedAddresses = current.union(
                    contactSets.compactMap { Self.noteToSelfKey(known: current, contactAddresses: $0) }
                )
                return
            }
            var changed = applied.symmetricDifference(current)
            // A note-to-self chat is keyed on the first of the user's addresses
            // in sorted order (`makeParticipantSetIdentity`), and its one row is
            // that address, which need not be one that changed: a send-as
            // address added that sorts first moves the key, and the chat holding
            // the old key names only the old one. Both keys are in scope only
            // where the key moved: where it stayed, the note-to-self chat keeps
            // its hash, and a conversation that becomes one (its rows name only
            // an address that became the user's) is in scope through that
            // address, with the chat it merges into read beside it
            // (`fetchActiveConversationsOnCorrectedHashes`).
            for contactAddresses in contactSets {
                let keyBefore = Self.noteToSelfKey(known: applied, contactAddresses: contactAddresses)
                let keyNow = Self.noteToSelfKey(known: current, contactAddresses: contactAddresses)
                guard keyBefore != keyNow else { continue }
                if let keyBefore { changed.insert(keyBefore) }
                if let keyNow { changed.insert(keyNow) }
            }
            changedAddresses = changed
        }

        /// What a pass that could not finish the anchored conversations whose
        /// rows name `unfinished` may record as applied, or nil to leave the
        /// record as it was.
        ///
        /// It is the current addresses, except that each address one of those
        /// conversations names keeps what was recorded for it, so the next pass
        /// takes up the changed addresses they name. That holds only where the
        /// next pass's scope still reaches every unfinished conversation this
        /// pass's scope did, which it reads off the addresses: each one this
        /// pass reached through an address of its rows. A note-to-self chat is
        /// the case it does not: it is in scope because the key moved, and its
        /// one row is the old key, an address both sets hold, so withholding
        /// its rows leaves the record equal to the current set, and no later
        /// pass moved the chat once its anchor was gone, active or archived
        /// (architecture review 2026-11, data-model#6's re-review). There
        /// nothing is recorded, and the next pass has this one's scope again.
        ///
        /// - Parameters:
        ///   - recorded: What was recorded for this account before the pass,
        ///     or nil when nothing was.
        ///   - current: The account's address and send-as addresses now.
        ///   - unfinished: The addresses the unfinished conversations' rows
        ///     name (`ParticipantHashRepairOutcome.blockedByProtectedConversation`).
        ///   - contactSelfSets: The sets the pass's own scope was made with.
        static func addressesApplied(
            recorded: Set<String>?,
            current: Set<String>,
            unfinished: Set<String>,
            contactSelfSets: [Set<String>]
        ) -> Set<String>? {
            let owed = unfinished.intersection(
                AccountAddressChange(applied: recorded, current: current, contactSelfSets: contactSelfSets)
                    .changedAddresses
            )
            let advanced = current.subtracting(unfinished).union((recorded ?? []).intersection(unfinished))
            // As the next pass reads it: a record sharing no address with the
            // account's is none (`AppliedAccountAddresses.addresses(forKnown:)`).
            let nextScope = AccountAddressChange(
                applied: advanced.isDisjoint(with: current) ? nil : advanced,
                current: current,
                contactSelfSets: contactSelfSets
            ).changedAddresses
            guard owed.isSubset(of: nextScope) else { return nil }
            return advanced
        }

        private static func noteToSelfKey(known: Set<String>, contactAddresses: Set<String>) -> String? {
            known.union(contactAddresses).sorted().first
        }
    }
}
