import SwiftUI
import Contacts

struct ParticipantsListView: View {
    let conversation: Conversation
    let onCreateNewContact: (NewContactPrefillPolicy.Prefill) -> Void
    let onAddToExistingContact: (String) -> Void
    let onEditContact: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    private let participantLoader: ParticipantLoader
    private let currentUserEmail: String

    /// Cached list of other participants to avoid recomputation on every render.
    @State private var cachedOtherParticipants: [ParticipantListItem] = []
    @State private var contactRefreshGeneration = 0

    @MainActor
    init(
        conversation: Conversation,
        chatDependencies: ChatDependencies,
        onCreateNewContact: @escaping (NewContactPrefillPolicy.Prefill) -> Void,
        onAddToExistingContact: @escaping (String) -> Void,
        onEditContact: @escaping (String) -> Void
    ) {
        self.conversation = conversation
        self.onCreateNewContact = onCreateNewContact
        self.onAddToExistingContact = onAddToExistingContact
        self.onEditContact = onEditContact
        self.participantLoader = chatDependencies.contacts.participantLoader
        self.currentUserEmail = chatDependencies.session.authSession.userEmail ?? ""
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(cachedOtherParticipants) { participant in
                    ParticipantRow(
                        displayName: participant.displayName,
                        email: participant.email,
                        isExistingContact: participant.isExistingContact,
                        contactIdentifier: participant.contactIdentifier,
                        onCreateNewContact: {
                            onCreateNewContact(participant.newContactPrefill)
                        },
                        onAddToExistingContact: {
                            onAddToExistingContact(participant.email)
                        },
                        onEditContact: { identifier in
                            onEditContact(identifier)
                        }
                    )
                }
            }
            .navigationTitle(ParticipantsListPolicy.title(for: listing))
            .inlineNavigationTitle()
            .toolbar {
                // A sheet's placement, not `.trailingBarEdge`: a Mac sheet draws no toolbar
                // item placed there, which left this sheet with no way to close it.
                ToolbarItem(placement: .sheetTrailingBarEdge) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
            // On the Mac that Done is the sheet's default button, which Return presses;
            // this makes Escape close the sheet too, as it does the reader's.
            .macSheetClosesOnEscape()
            .task(id: contactRefreshGeneration) {
                await updateOtherParticipants()
            }
            // A change in Contacts reaches the sheet as the coordinator's broadcast, once
            // it has cleared the resolver's and the photo resolver's caches
            // (`ContactsAuthorizationCoordinator`); the sheet clears nothing itself
            // (architecture review 2026-11, contacts-person#4 and #5). On the main queue:
            // the post can come from a background executor (the resolver's
            // `invalidateCache(for:)`, a sync's name write), and `@State` changes on main.
            .onReceive(
                NotificationCenter.default.publisher(for: .personDisplayInfoDidChange)
                    .receive(on: DispatchQueue.main)
            ) { notification in
                guard ParticipantsListPolicy.refreshes(
                    changedEmails: PersonDisplayInfoChangeNotification.emails(from: notification),
                    shownEmails: Set(cachedOtherParticipants.map { EmailNormalizer.normalize($0.email) })
                ) else { return }
                contactRefreshGeneration &+= 1
            }
        }
    }

    /// Whose rows the sheet lists: the conversation's participants, or for a mailing list the
    /// people who have written to it (`ParticipantsListPolicy`).
    private var listing: ParticipantsListPolicy.Listing {
        ParticipantsListPolicy.listing(conversationType: conversation.conversationType)
    }

    /// Computes the list of other participants (non-current-user).
    /// Uses email normalization to properly match participants.
    @MainActor
    private func updateOtherParticipants() async {
        switch listing {
        case .participants:
            await updateFromParticipantRows()
        case .senders:
            await updateFromMessageSenders()
        }
    }

    @MainActor
    private func updateFromParticipantRows() async {
        guard let participants = conversation.participants else {
            cachedOtherParticipants = []
            return
        }

        // Value copies of each participant's Person, taken before the resolve suspends: a sync can
        // delete a Person while the sheet resolves or stays open, and a row needs only the email
        // and the stored name. Where two rows share a normalized address, the one the display
        // order puts first stands for it, so its spelling and stored name are the same on every
        // load, as the title's and the avatars' are: the set's own order changes between loads.
        var storedPersonsByNormalizedEmail: [String: (email: String, displayName: String?)] = [:]
        for (participant, normalizedEmail) in ConversationParticipantExtractor.displayOrderedParticipants(participants) {
            guard let person = participant.person,
                  !normalizedEmail.isEmpty,
                  storedPersonsByNormalizedEmail[normalizedEmail] == nil else {
                continue
            }

            storedPersonsByNormalizedEmail[normalizedEmail] = (person.email, person.displayName)
        }

        // A row for each resolved participant a stored Person names.
        let storedPersons = storedPersonsByNormalizedEmail
        let participantItems = { (resolved: [ParticipantLoader.ResolvedParticipant]) -> [ParticipantListItem] in
            resolved.compactMap { participant in
                guard let person = storedPersons[EmailNormalizer.normalize(participant.email)] else {
                    return nil
                }

                return ParticipantListItem(
                    displayName: participant.displayName,
                    email: person.email,
                    isExistingContact: participant.contactIdentifier != nil,
                    contactIdentifier: participant.contactIdentifier,
                    newContactPrefill: NewContactPrefillPolicy.prefill(
                        for: participant,
                        storedDisplayName: person.displayName
                    )
                )
            }
        }

        // Resolve from the snapshot the chat header uses (its alias-aware participant list plus
        // the conversation's header and stored names), so a sender the header names is not
        // "Unknown Contact" here and the user's own send-as aliases are not listed.
        let resolvedParticipants: [ParticipantLoader.ResolvedParticipant]
        if let context = conversation.managedObjectContext {
            resolvedParticipants = await participantLoader.resolveParticipants(
                inConversation: conversation.objectID,
                context: context,
                currentUserEmail: currentUserEmail,
                onProgress: { participantsSoFar in
                    // A group with hundreds of participants is resolved a batch at a time, as
                    // a list's senders are, in the same ascending order of address, and drawn
                    // by the same rule. A load that was cancelled draws nothing: the rows on
                    // screen are the next load's.
                    guard !Task.isCancelled else { return }
                    cachedOtherParticipants = ParticipantsListPolicy.sendersToDraw(
                        resolvedSoFar: participantItems(participantsSoFar),
                        shown: cachedOtherParticipants,
                        id: { $0.id },
                        normalizedAddress: { EmailNormalizer.normalize($0.email) }
                    )
                }
            )
        } else {
            resolvedParticipants = await participantLoader.resolveParticipants(
                for: participantLoader.extractNonMeParticipants(
                    from: conversation,
                    currentUserEmail: currentUserEmail
                )
            )
        }
        guard !Task.isCancelled else { return }

        cachedOtherParticipants = participantItems(resolvedParticipants)
    }

    /// A mailing list's rows: the senders of its received messages. They are read from the
    /// messages, so there is no participant row to match a sender against and no stored Person
    /// name to prefill a new contact from; the row's own name is its From header's.
    @MainActor
    private func updateFromMessageSenders() async {
        // The senders are fetched, and a conversation no longer in a context has no messages
        // to fetch them from.
        guard let context = conversation.managedObjectContext else {
            cachedOtherParticipants = []
            return
        }

        let resolvedSenders = await participantLoader.resolveSenders(
            inConversation: conversation.objectID,
            context: context,
            currentUserEmail: currentUserEmail,
            onProgress: { sendersSoFar in
                // A list with hundreds of senders is resolved a batch at a time, and its
                // first rows are drawn without waiting for its last. A load that was
                // cancelled draws nothing: the rows on screen are the next load's.
                guard !Task.isCancelled else { return }
                cachedOtherParticipants = ParticipantsListPolicy.sendersToDraw(
                    resolvedSoFar: sendersSoFar.map { Self.senderItem($0) },
                    shown: cachedOtherParticipants,
                    id: { $0.id },
                    normalizedAddress: { EmailNormalizer.normalize($0.email) }
                )
            }
        )
        guard !Task.isCancelled else { return }

        cachedOtherParticipants = resolvedSenders.map { Self.senderItem($0) }
    }

    private static func senderItem(_ sender: ParticipantLoader.ResolvedParticipant) -> ParticipantListItem {
        ParticipantListItem(
            displayName: sender.displayName,
            email: sender.email,
            isExistingContact: sender.contactIdentifier != nil,
            contactIdentifier: sender.contactIdentifier,
            newContactPrefill: NewContactPrefillPolicy.prefill(
                for: sender,
                storedDisplayName: nil
            )
        )
    }
}

private struct ParticipantListItem: Identifiable {
    let displayName: String
    let email: String
    let isExistingContact: Bool
    let contactIdentifier: String?
    let newContactPrefill: NewContactPrefillPolicy.Prefill

    var id: String {
        if let contactIdentifier, !contactIdentifier.isEmpty {
            return "contact:\(contactIdentifier)"
        }

        return "email:\(EmailNormalizer.normalize(email))"
    }
}
