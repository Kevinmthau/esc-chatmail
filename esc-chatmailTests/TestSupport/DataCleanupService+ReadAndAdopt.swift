import CoreData
@testable import esc_chatmail

/// The unification pass's read, adoption and finish at once, for tests. It is here, in the test
/// target, and not in the app's: it reads Contacts under whatever the caller holds, and
/// every production run reads before it takes the cleanup-sensitive gate
/// (`readContactsForUnification`) and adopts in it (architecture review 2026-11,
/// contacts-person#3).
extension DataCleanupService {
    /// - Parameter knownAddresses: The account's addresses, when the caller has them before
    ///   the `Account` row is saved (the initial sync); nil reads them from the row.
    @discardableResult
    func unifyConversationsByContactIfNeeded(
        in context: NSManagedObjectContext,
        knownAddresses: Set<String>? = nil
    ) async -> Bool {
        let prepared = await readContactsForUnification(in: context, knownAddresses: knownAddresses)
        let followUp = await unifyConversationsByContactIfNeeded(in: context, prepared: prepared)
        // As a run does after its hold: the merges, a hold each, then the record.
        await finishContactUnification(followUp, in: context)
        return followUp != nil
    }
}
