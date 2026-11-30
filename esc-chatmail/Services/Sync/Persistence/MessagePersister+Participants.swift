import Foundation
import CoreData

// MARK: - Participant Handling

extension MessagePersister {

    /// Saves all participants for a message.
    /// Returns an array of participant emails for avatar prefetching.
    nonisolated func saveParticipants(
        for processedMessage: ProcessedMessage,
        message: Message,
        in context: NSManagedObjectContext
    ) -> [String] {
        var participantEmails: [String] = []

        if let from = processedMessage.headers.from {
            saveParticipant(from: from, kind: .from, for: message, in: context)
            if let email = EmailNormalizer.extractEmail(from: from) {
                participantEmails.append(EmailNormalizer.normalize(email))
            }
        }
        for recipient in processedMessage.headers.to {
            if EmailNormalizer.isHideMyEmailDisplayName(recipient.displayName) {
                continue
            }
            saveParticipant(recipient, kind: .to, for: message, in: context)
            participantEmails.append(EmailNormalizer.normalize(recipient.email))
        }
        for recipient in processedMessage.headers.cc {
            if EmailNormalizer.isHideMyEmailDisplayName(recipient.displayName) {
                continue
            }
            saveParticipant(recipient, kind: .cc, for: message, in: context)
            participantEmails.append(EmailNormalizer.normalize(recipient.email))
        }
        for recipient in processedMessage.headers.bcc {
            if EmailNormalizer.isHideMyEmailDisplayName(recipient.displayName) {
                continue
            }
            saveParticipant(recipient, kind: .bcc, for: message, in: context)
            participantEmails.append(EmailNormalizer.normalize(recipient.email))
        }

        return participantEmails
    }

    /// Saves a parsed To, Cc or Bcc recipient, its address and name passed
    /// as they were parsed and never joined into a header again
    /// (`MessageParticipantFactory.create(email:displayName:…)` says why).
    nonisolated func saveParticipant(
        _ recipient: EmailAddress,
        kind: ParticipantKind,
        for message: Message,
        in context: NSManagedObjectContext
    ) {
        do {
            _ = try MessageParticipantFactory.create(
                email: recipient.email,
                displayName: recipient.displayName,
                kind: kind,
                for: message,
                in: context
            )
        } catch {
            Log.error(
                "Failed to create participant for message \(hashed: message.id)",
                category: .coreData,
                error: error
            )
        }
    }

    /// Saves a single participant using MessageParticipantFactory.
    nonisolated func saveParticipant(
        from headerValue: String,
        kind: ParticipantKind,
        for message: Message,
        in context: NSManagedObjectContext
    ) {
        do {
            _ = try MessageParticipantFactory.create(
                from: headerValue,
                kind: kind,
                for: message,
                in: context
            )
        } catch {
            Log.error("Failed to create participant for message \(hashed: message.id): \(error: error)", category: .coreData)
        }
    }

    /// Enriches existing participant Person records with better display names from refreshed headers.
    /// Existing messages are updated without recreating MessageParticipant rows, so this keeps
    /// conversation titles aligned with the latest `From` / recipient header names.
    nonisolated func updateKnownParticipantDisplayNames(
        from headers: ProcessedHeaders,
        in context: NSManagedObjectContext
    ) -> (emails: [String], conversationIDs: Set<NSManagedObjectID>) {
        var invalidatedEmails = Set<String>()
        var invalidatedConversationIDs = Set<NSManagedObjectID>()

        func update(email rawEmail: String, displayName rawDisplayName: String?) {
            let displayName = rawDisplayName?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let displayName,
                  !displayName.isEmpty,
                  !EmailNormalizer.isHideMyEmailDisplayName(displayName) else {
                return
            }

            let email = EmailNormalizer.normalize(rawEmail)
            guard !email.isEmpty else { return }

            // Cache-aware lookup: shares the context's Person cache with the
            // batch prefetch in saveMessages, avoiding a per-email fetch here.
            guard let person = PersonFactory.lookup(email: email, in: context),
                  EmailNormalizer.isBetterDisplayName(displayName, than: person.displayName, forEmail: email),
                  person.displayName != displayName else {
                return
            }

            person.displayName = displayName
            invalidatedEmails.insert(email)
            for participation in person.conversationParticipations ?? [] {
                if let conversationID = participation.conversation?.objectID {
                    invalidatedConversationIDs.insert(conversationID)
                }
            }
        }

        if let from = headers.from,
           let email = EmailNormalizer.extractEmail(from: from) {
            update(
                email: email,
                displayName: EmailNormalizer.extractDisplayName(from: from)
            )
        }

        for recipient in headers.to + headers.cc + headers.bcc {
            update(email: recipient.email, displayName: recipient.displayName)
        }

        return (Array(invalidatedEmails), invalidatedConversationIDs)
    }
}
