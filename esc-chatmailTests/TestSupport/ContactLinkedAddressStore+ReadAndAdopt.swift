import Foundation
@testable import esc_chatmail

/// The read and the adoption at once, for tests. It is here, in the test target, and not in
/// the app's: it reads Contacts under whatever the caller holds, and every production run
/// reads before it takes the cleanup-sensitive gate and adopts in it
/// (`DataCleanupService.readContactsForUnification`, then
/// `unifyConversationsByContactIfNeeded(in:prepared:)`; architecture review 2026-11,
/// contacts-person#3).
extension ContactLinkedAddressStore {
    @discardableResult
    func refreshIfNeeded(knownAddresses: some Sequence<String> = [String]()) -> ContactLinkedAddresses {
        let known = Array(knownAddresses)
        return adopt(readIfNeeded(knownAddresses: known), knownAddresses: known)
    }
}
