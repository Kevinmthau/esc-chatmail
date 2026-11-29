import Foundation

/// Removes, once per install, the contact photos earlier builds wrote under
/// `Documents/Avatars`. Until 2026-11-28 a Contacts match's photo was written there and
/// named in `Person.avatarURL`, and the file was shown before Contacts was asked. Nothing
/// reads or writes either now (architecture review 2026-11, contacts-person#4), so the
/// files are dead weight that a long-lived sign-in would never shed: a sign-out removes
/// the folder (`AuthSession.clearMailDerivedCaches`), and nothing else would.
///
/// It removes the folder through the sign-out's own removal (`AvatarStorage`'s
/// `removeAvatarsDirectory`, which does not make the folder again) behind the Mac tripwire,
/// and records that it is done only once the folder is gone, so a removal that failed is
/// tried again at the next launch: outside the App Sandbox, `Documents/Avatars` is the user's
/// own folder. The `Person.avatarURL` values stay: a write over every Person row would be
/// a store-wide save for nothing, since nothing reads the field. Removing the attribute
/// belongs in a later model version.
enum RetiredContactAvatarFiles {
    /// Set once the folder has been removed; never cleared, not even by a sign-out,
    /// because what it records is about the install.
    static let removedKey = "retiredContactAvatarFilesRemoved.v1"

    /// Removes the folder unless an earlier launch did. Run off the main actor, waited for
    /// by nothing.
    ///
    /// - Parameter removeAvatarFiles: Removes the folder and answers whether it is gone.
    static func removeIfNeeded(
        defaults: UserDefaults = .standard,
        removeAvatarFiles: () async -> Bool = RetiredContactAvatarFiles.removeStoredAvatarFiles
    ) async {
        #if os(macOS)
        // Outside the App Sandbox `Documents/Avatars` is the user's own (docs/mac-app-plan.md, PR C).
        guard SandboxTripwire.permitsDestructiveCleanup(.retiredContactAvatarFiles) else {
            return
        }
        #endif
        guard !defaults.bool(forKey: removedKey) else { return }
        guard await removeAvatarFiles() else {
            Log.warning("Could not remove the retired contact avatar files; trying again at the next launch", category: .general)
            return
        }
        defaults.set(true, forKey: removedKey)
    }

    /// Removes `Documents/Avatars` and answers whether it is gone.
    static func removeStoredAvatarFiles() async -> Bool {
        await AvatarStorage.shared.removeAvatarsDirectory()
    }
}
